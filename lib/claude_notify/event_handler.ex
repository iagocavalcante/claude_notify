defmodule ClaudeNotify.EventHandler do
  require Logger

  @session_opt_keys ~w(tty_path tmux_pane tmux_socket term_session_id transcript_path engine turn_id)
  @failure_reasons ~w(error crash failed)

  alias ClaudeNotify.{
    SessionStore,
    MessageFormatter,
    Telegram,
    ActivityTracker,
    TaskTracker,
    TerminalOutput,
    TranscriptReader,
    Dashboard,
    ProjectScope,
    MemoryCapture,
    Continuity
  }

  def handle_event(%{"session_id" => id, "event" => event} = params)
      when event in ["stop", "tool_use", "notification"] do
    incoming = params["turn_id"]

    case SessionStore.get_session(id) do
      %{turn_id: turn} when is_binary(turn) and is_binary(incoming) and turn != incoming -> :ok
      _ -> process_event(params)
    end
  end

  def handle_event(params), do: process_event(params)

  defp process_event(%{"event" => "prompt"} = params) do
    if TerminalOutput.task_notification?(params), do: :ok, else: handle_prompt(params)
  end

  defp process_event(%{"event" => "notification"} = params) do
    if TerminalOutput.idle_notification?(params) or ClaudeNotify.Questions.handling?(params),
      do: :ok,
      else: handle_notification(params)
  end

  defp process_event(%{"event" => "session_start"} = params) do
    session_id = params["session_id"]
    working_dir = params["working_dir"] || "unknown"

    opts =
      params
      |> Map.take(@session_opt_keys)
      |> attach_project_scope(session_id, working_dir)
      |> sanitize_opts()

    update_session_tty(session_id, working_dir, opts)
    SessionStore.update_status(session_id, :idle, %{session_source: params["source"]})
    checkpoint_transcript(session_id, params["transcript_path"])
    MemoryCapture.terminal(params, SessionStore.get_session(session_id))
    Dashboard.refresh()
    :ok
  end

  defp process_event(%{"event" => "stop"} = params) do
    session_id = params["session_id"]
    ClaudeNotify.Questions.dismiss(session_id)
    stop_reason = params["stop_reason"] || "unknown"
    working_dir = params["working_dir"] || "unknown"
    git_diff = params["git_diff"]
    transcript_path = params["transcript_path"]

    opts =
      params
      |> Map.take(@session_opt_keys)
      |> attach_project_scope(session_id, working_dir)
      |> sanitize_opts()

    # A Stop hook can be the first event observed after this service restarts.
    # Seed/update the terminal metadata so the now-idle session remains listed.
    {_, session_before_stop} = update_session_tty(session_id, working_dir, opts)
    turn = session_before_stop.prompt_count

    ActivityTracker.end_session(session_id)
    TaskTracker.end_session(session_id)

    # React 👍 or 😱 based on stop reason
    react_on_stop(session_id, stop_reason)

    {assistant_response, delivered_messages} =
      drain_transcript(
        session_id,
        transcript_path,
        {:stop, nonempty(params["assistant_response"])},
        turn
      )

    params
    |> Map.put("assistant_response", assistant_response || "")
    |> MemoryCapture.terminal(session_before_stop)

    Continuity.terminal(session_before_stop, :turn_stop)

    with {:idle, session} <- SessionStore.stop_turn(session_id, turn, stop_reason) do
      maybe_send_diff(git_diff, session_id)

      if delivered_messages == [] and stop_reason in @failure_reasons do
        message = MessageFormatter.session_stopped_compact(session)
        notify_and_register(message, session_id)
      end
    end

    Dashboard.refresh()
  end

  defp process_event(%{"event" => "session_end"} = params) do
    session_id = params["session_id"]
    session = SessionStore.get_session(session_id)
    MemoryCapture.terminal(params, session)
    Continuity.terminal(session, :session_end)
    ClaudeNotify.Questions.dismiss(session_id)
    SessionStore.remove_session(session_id)
    ActivityTracker.end_session(session_id)
    TaskTracker.end_session(session_id)
    Dashboard.refresh()
    :ok
  end

  defp process_event(%{"event" => "tool_use"} = params) do
    session_id = params["session_id"]
    tool_name = params["tool_name"] || "unknown"
    if tool_name == "AskUserQuestion", do: ClaudeNotify.Questions.dismiss(session_id)
    tool_input = params["tool_input"] || ""
    working_dir = params["working_dir"] || "unknown"

    opts =
      params
      |> Map.take(@session_opt_keys)
      |> attach_project_scope(session_id, working_dir)
      |> sanitize_opts()

    update_session_tty(session_id, working_dir, opts)
    SessionStore.update_status(session_id, :active, %{last_tool: tool_name})
    MemoryCapture.terminal(params, SessionStore.get_session(session_id))
    drain_transcript(session_id, params["transcript_path"])

    if TerminalOutput.verbose?() do
      maybe_react_tool(session_id)
      track_tool(session_id, tool_name, tool_input)
    end

    :ok
  end

  defp process_event(params) do
    Logger.warning("Unknown event: #{inspect(params["event"])}")
    {:error, :unknown_event}
  end

  defp handle_prompt(params) do
    session_id = params["session_id"]
    prompt = params["prompt"] || ""
    working_dir = params["working_dir"] || "unknown"

    opts =
      params
      |> Map.take(@session_opt_keys)
      |> attach_project_scope(session_id, working_dir)
      |> sanitize_opts()

    {action, session} = SessionStore.register_prompt(session_id, prompt, working_dir, opts)
    checkpoint_transcript(session_id, params["transcript_path"])
    MemoryCapture.terminal(params, session)

    if action == :new_session and TerminalOutput.verbose?() do
      notify_and_register(MessageFormatter.session_started_compact(session), session_id)
    end

    Dashboard.refresh()
    send_prompt_echo(session_id, prompt)
  end

  defp track_tool(session_id, tool_name, tool_input) do
    maybe_send_structural_card(tool_name, tool_input, session_id)

    detail = extract_tool_detail(tool_name, tool_input)
    project = session_id |> SessionStore.get_session() |> ProjectScope.display_name()

    ActivityTracker.track_tool(session_id, %{
      project: project,
      tool_name: tool_name,
      tool_detail: detail
    })
  end

  defp handle_notification(params) do
    session_id = params["session_id"]

    questions =
      if params["engine"] != "codex" and params["message"] == "Claude needs your permission" do
        params["transcript_path"]
        |> resolve_transcript_path(session_id)
        |> TranscriptReader.pending_questions(session_id)
      else
        []
      end

    {message, buttons} = question_content(questions, params["message"] || "", session_id)
    working_dir = params["working_dir"] || "unknown"
    git_diff = params["git_diff"]

    opts =
      params
      |> Map.take(@session_opt_keys)
      |> attach_project_scope(session_id, working_dir)
      |> sanitize_opts()

    update_session_tty(session_id, working_dir, opts)
    MemoryCapture.terminal(params, SessionStore.get_session(session_id))
    drain_transcript(session_id, params["transcript_path"])

    ActivityTracker.pause_session(session_id)
    SessionStore.update_status(session_id, :waiting_input)
    SessionStore.append_history(session_id, :question, message)

    maybe_send_diff(git_diff, session_id)

    engine = session_engine(session_id)
    truncated? = questions == [] and MessageFormatter.notification_truncated?(message)

    text =
      if truncated?,
        do: MessageFormatter.notification_question(message, session_id, engine),
        else: MessageFormatter.notification_question_full(message, session_id, engine)

    buttons =
      if truncated?,
        do: [["📄 See more", "more:#{session_id}"] | buttons],
        else: buttons

    notification_result =
      notify_with_buttons_and_register(text, buttons, session_id,
        full_text:
          if(truncated?,
            do: MessageFormatter.notification_question_full(message, session_id, engine)
          )
      )

    case notification_result do
      {:ok, message_id} ->
        SessionStore.update_status(session_id, :waiting_input, %{
          pending_question_message_id: message_id
        })

      _other ->
        :ok
    end

    Dashboard.refresh()
  end

  # -- Private helpers --

  defp question_content([], message, id) do
    case parse_numbered_options(message) do
      [] -> {message, notification_buttons(id)}
      options -> {message, multi_choice_buttons(id, options)}
    end
  end

  defp question_content(questions, _, id) do
    single? = length(questions) == 1 and hd(questions)["multiSelect"] in [false, nil]

    message =
      Enum.map_join(questions, "\n\n", fn question ->
        choices =
          question["options"]
          |> Enum.with_index(1)
          |> Enum.map_join("\n", fn {option, n} ->
            prefix = if single?, do: "#{n}. ", else: "• "

            case option["description"] do
              text when is_binary(text) and text != "" ->
                prefix <> option["label"] <> " — " <> text

              _ ->
                prefix <> option["label"]
            end
          end)

        question["question"] <> "\n" <> choices
      end)

    if single? do
      {message, multi_choice_buttons(id, numbered_labels(hd(questions)))}
    else
      {message <> "\n\nSelect answers in Claude Code.", [["Esc", "#{id}:escape"]]}
    end
  end

  defp numbered_labels(question) do
    question["options"]
    |> Enum.with_index(1)
    |> Enum.map(fn {option, n} -> {to_string(n), option["label"]} end)
  end

  defp notification_buttons(session_id) do
    [
      ["Yes", "#{session_id}:yes"],
      ["Yes (don't ask)", "#{session_id}:yes_dont_ask"],
      ["No", "#{session_id}:no"],
      ["Esc", "#{session_id}:escape"]
    ]
  end

  defp multi_choice_buttons(session_id, options) do
    option_buttons =
      Enum.map(options, fn {num, label} ->
        short_label = String.slice(label, 0, 40)
        ["#{num}. #{short_label}", "#{session_id}:opt_#{num}"]
      end)

    option_buttons ++ [["Esc", "#{session_id}:escape"]]
  end

  # Public (but undocumented) so ClaudeNotify.TelegramPoller's
  # ClaudeNotify.ReplyInterpreter wiring can parse a session's stored
  # question text the same way this module does when the notification first
  # arrived, without duplicating the regex.
  @doc false
  def parse_numbered_options(message) when is_binary(message) do
    message
    |> String.split("\n")
    |> Enum.flat_map(fn line ->
      case Regex.run(~r/^\s*(\d+)\.\s+(.+)$/, String.trim(line)) do
        [_, num, text] -> [{num, String.trim(text)}]
        _ -> []
      end
    end)
  end

  def parse_numbered_options(_), do: []

  defp maybe_send_diff(nil, _session_id), do: :ok
  defp maybe_send_diff("", _session_id), do: :ok

  defp maybe_send_diff(git_diff, session_id) when is_binary(git_diff) do
    if TerminalOutput.diffs?() do
      case MessageFormatter.diff_summary(git_diff) do
        nil -> :ok
        message -> notify_and_register(message, session_id)
      end
    end
  end

  defp update_session_tty(session_id, working_dir, opts) do
    SessionStore.update_session_metadata(session_id, working_dir, opts)
  end

  defp sanitize_opts(%{"transcript_path" => path} = opts) do
    Map.put(opts, "transcript_path", ClaudeNotify.PathSafety.sanitize_transcript_path(path))
  end

  defp sanitize_opts(opts), do: opts

  defp notify_and_register(message, session_id) do
    case Telegram.send_message_with_retry(message) do
      {:ok, %{"result" => %{"message_id" => mid}}} ->
        SessionStore.register_message(mid, session_id)
        :ok

      {:ok, _} ->
        :ok

      {:error, reason} ->
        Logger.warning("Telegram send failed: #{inspect(reason)}", session_id: session_id)
        {:error, reason}
    end
  end

  defp notify_with_buttons_and_register(text, buttons, session_id, opts) do
    case Telegram.send_with_buttons_retry(text, buttons) do
      {:ok, %{"result" => %{"message_id" => mid}}} ->
        SessionStore.register_message(mid, session_id)

        case Keyword.get(opts, :full_text) do
          full when is_binary(full) -> SessionStore.register_notification_text(mid, full)
          _ -> :ok
        end

        {:ok, mid}

      {:ok, _} ->
        :ok

      {:error, reason} ->
        Logger.warning("Telegram send_with_buttons failed: #{inspect(reason)}",
          session_id: session_id
        )

        {:error, reason}
    end
  end

  defp attach_project_scope(opts, session_id, working_dir) do
    case SessionStore.get_session(session_id) do
      %{working_dir: ^working_dir, project_scope: scope} when not is_nil(scope) ->
        Map.put(opts, "project_scope", scope)

      _session ->
        case ProjectScope.resolve(working_dir) do
          {:ok, scope} -> Map.put(opts, "project_scope", scope)
          {:error, _reason} -> opts
        end
    end
  end

  defp send_prompt_echo(session_id, prompt) when is_binary(prompt) and prompt != "" do
    case SessionStore.claim_telegram_prompt(session_id, prompt) do
      {:ok, mid} ->
        Telegram.set_message_reaction(mid, "👀")
        :ok

      :none ->
        message = MessageFormatter.prompt_echo(prompt)

        case Telegram.send_message_with_retry(message) do
          {:ok, %{"result" => %{"message_id" => mid}}} ->
            SessionStore.register_message(mid, session_id)
            SessionStore.set_prompt_message_id(session_id, mid)
            Telegram.set_message_reaction(mid, "👀")
            :ok

          _ ->
            :ok
        end
    end
  end

  defp send_prompt_echo(_session_id, _prompt), do: :ok

  defp maybe_react_tool(session_id) do
    case SessionStore.get_prompt_message_id(session_id) do
      nil -> :ok
      mid -> Telegram.set_message_reaction(mid, "🔥")
    end
  end

  defp react_on_stop(session_id, stop_reason) do
    case SessionStore.get_prompt_message_id(session_id) do
      nil ->
        :ok

      mid ->
        emoji = if stop_reason in @failure_reasons, do: "😱", else: "👍"
        Telegram.set_message_reaction(mid, emoji)
    end
  end

  defp resolve_transcript_path(path, _session_id) when is_binary(path) and path != "" do
    ClaudeNotify.PathSafety.sanitize_transcript_path(path)
  end

  defp resolve_transcript_path(_, session_id) do
    case SessionStore.get_session(session_id) do
      %{transcript_path: path} when is_binary(path) and path != "" ->
        ClaudeNotify.PathSafety.sanitize_transcript_path(path)

      _ ->
        nil
    end
  end

  defp checkpoint_transcript(session_id, transcript_path) do
    case resolve_transcript_path(transcript_path, session_id) do
      nil ->
        :ok

      path ->
        case TranscriptReader.position(path) do
          {:ok, cursor} -> SessionStore.checkpoint_transcript(session_id, path, cursor)
          :error -> :ok
        end
    end
  end

  defp drain_transcript(session_id, transcript_path, phase \\ :progress, turn \\ nil) do
    path = resolve_transcript_path(transcript_path, session_id)
    session = SessionStore.get_session(session_id) || %{}
    cursor = if session[:transcript_cursor_path] == path, do: session[:transcript_cursor]

    {entries, checkpoint} =
      case TranscriptReader.entries_since(path, cursor) do
        {:ok, entries, next_cursor} -> {entries, {path, next_cursor}}
        :error -> {[], nil}
      end

    {response, accepted} =
      SessionStore.stage(session_id, turn || session[:prompt_count], checkpoint, entries, phase)

    if accepted != [], do: ClaudeNotify.Delivery.dispatch(session_id)
    {response, accepted}
  end

  defp nonempty(text) when is_binary(text) do
    case String.trim(text) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp nonempty(_text), do: nil

  defp session_engine(session_id) do
    case SessionStore.get_session(session_id) do
      %{engine: engine} when engine in ["claude", "codex"] -> engine
      _ -> "claude"
    end
  end

  # -- Structural tool cards --

  defp maybe_send_structural_card("Skill", tool_input, session_id) do
    skill_name = extract_json_value(tool_input, "skill") || "unknown"
    args = extract_json_value(tool_input, "args")
    message = MessageFormatter.skill_card(skill_name, args)
    notify_and_register(message, session_id)
  end

  defp maybe_send_structural_card("Task", tool_input, session_id) do
    # Only send card if it's an agent delegation (has subagent_type)
    agent_type = extract_json_value(tool_input, "subagent_type")

    if agent_type do
      description = extract_json_value(tool_input, "description")
      message = MessageFormatter.agent_delegation_card(agent_type, description)
      notify_and_register(message, session_id)
    end
  end

  defp maybe_send_structural_card("EnterPlanMode", _tool_input, session_id) do
    message = MessageFormatter.plan_mode_card(:enter)
    notify_and_register(message, session_id)
  end

  defp maybe_send_structural_card("ExitPlanMode", _tool_input, session_id) do
    message = MessageFormatter.plan_mode_card(:exit)
    notify_and_register(message, session_id)
  end

  defp maybe_send_structural_card("TaskCreate", tool_input, session_id) do
    subject = extract_json_value(tool_input, "subject") || "Unknown task"
    TaskTracker.track_create(session_id, %{subject: subject})
  end

  defp maybe_send_structural_card("TaskUpdate", tool_input, session_id) do
    subject = extract_json_value(tool_input, "subject")
    status = extract_json_value(tool_input, "status")

    if subject && status do
      TaskTracker.track_update(session_id, %{subject: subject, status: status})
    end
  end

  defp maybe_send_structural_card(_tool_name, _tool_input, _session_id), do: :ok

  # -- Tool detail extraction --

  defp extract_tool_detail(tool_name, tool_input) when tool_name in ["Read", "Write", "Edit"] do
    extract_json_value(tool_input, "file_path") || truncate_input(tool_input)
  end

  defp extract_tool_detail("Bash", tool_input) do
    extract_json_value(tool_input, "command") || truncate_input(tool_input)
  end

  defp extract_tool_detail("Glob", tool_input) do
    extract_json_value(tool_input, "pattern") || truncate_input(tool_input)
  end

  defp extract_tool_detail("Grep", tool_input) do
    extract_json_value(tool_input, "pattern") || truncate_input(tool_input)
  end

  defp extract_tool_detail("Task", tool_input) do
    desc = extract_json_value(tool_input, "description") || ""
    agent = extract_json_value(tool_input, "subagent_type") || ""
    if agent != "", do: "#{agent}: #{desc}", else: desc
  end

  defp extract_tool_detail(_, tool_input), do: truncate_input(tool_input)

  defp extract_json_value(input, field) when is_binary(input) do
    case Jason.decode(input) do
      {:ok, map} when is_map(map) -> Map.get(map, field)
      _ -> nil
    end
  end

  defp extract_json_value(_, _), do: nil

  defp truncate_input(input) when is_binary(input), do: String.slice(input, 0, 100)
  defp truncate_input(input), do: to_string(input) |> String.slice(0, 100)
end
