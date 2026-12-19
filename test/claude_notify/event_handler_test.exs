defmodule ClaudeNotify.EventHandlerTest do
  use ExUnit.Case, async: false

  alias ClaudeNotify.{EventHandler, MemoryStore, ProjectRegistry, ProjectScope, SessionStore}

  setup context do
    SessionStore.clear()
    MemoryStore.clear()
    previous_options = Req.default_options()
    test_pid = self()

    Req.default_options(
      plug: fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        message_id = System.unique_integer([:positive])
        send(test_pid, {Path.basename(conn.request_path), Jason.decode!(body), message_id})
        Req.Test.json(conn, %{ok: true, result: %{message_id: message_id}})
      end
    )

    on_exit(fn -> Req.default_options(previous_options) end)

    for key <- [:terminal_verbose, :terminal_diffs], context[key] do
      previous = Application.get_env(:claude_notify, key, false)
      Application.put_env(:claude_notify, key, true)
      on_exit(fn -> Application.put_env(:claude_notify, key, previous) end)
    end

    :ok
  end

  test "generic permission notices show only the current session's unanswered Claude questions" do
    path = "/tmp/questions-#{System.unique_integer([:positive])}.jsonl"
    on_exit(fn -> File.rm(path) end)

    event = %{
      "event" => "notification",
      "session_id" => "ask",
      "engine" => "claude",
      "message" => "Claude needs your permission",
      "transcript_path" => path,
      "tty_path" => "/dev/ttys001"
    }

    question = %{
      question: "Which fix?",
      multiSelect: false,
      options: [%{label: "Small", description: "Only this file"}, %{label: "Large"}]
    }

    write = fn questions ->
      tool = %{type: "tool_use", name: "AskUserQuestion", input: %{questions: questions}}

      entry = %{
        type: "assistant",
        sessionId: "ask",
        message: %{role: "assistant", content: [tool]}
      }

      File.write!(path, Jason.encode!(entry) <> "\n")
    end

    write.([question])
    assert [] == ClaudeNotify.TranscriptReader.pending_questions(path, "another")
    EventHandler.handle_event(event)
    assert_received {"sendMessage", %{"text" => text, "reply_markup" => markup}, _}
    assert text =~ "Which fix"
    assert text =~ "Only this file"

    assert List.flatten(markup["inline_keyboard"]) |> Enum.map(& &1["callback_data"]) ==
             ~w(ask:opt_1 ask:opt_2 ask:escape)

    for questions <- [
          [question, %{question | question: "Which branch?"}],
          [%{question | multiSelect: true}]
        ] do
      write.(questions)
      EventHandler.handle_event(event)
      assert_received {"sendMessage", %{"text" => text, "reply_markup" => markup}, _}
      assert text =~ "Small"
      assert text =~ "Large"
      if length(questions) == 2, do: assert(text =~ "Which branch")
      assert [[%{"callback_data" => "ask:escape"}]] = markup["inline_keyboard"]
    end

    File.write!(path, Jason.encode!(%{type: "user", sessionId: "ask"}) <> "\n", [:append])
    EventHandler.handle_event(event)
    assert_received {"sendMessage", %{"text" => text}, _}
    assert text =~ "Claude needs your permission"
  end

  test "idle reminders do not create questions or replace a pending permission" do
    session_id = "idle"
    SessionStore.register_prompt(session_id, "run tests", "/tmp/project")
    SessionStore.register_stop(session_id, "end_turn")
    event = %{"session_id" => session_id, "event" => "notification"}

    EventHandler.handle_event(Map.put(event, "message", "Claude is waiting for your input"))
    assert SessionStore.get_session(session_id).status == :idle
    refute_received {"sendMessage", _, _}

    EventHandler.handle_event(
      Map.merge(event, %{
        "notification_type" => "permission_prompt",
        "message" => "Allow tests?",
        "git_diff" => "unrelated edit"
      })
    )

    assert_received {"sendMessage", %{"text" => text, "reply_markup" => _}, mid}
    assert text =~ "Allow tests"
    refute text =~ "unrelated edit"

    EventHandler.handle_event(
      Map.merge(event, %{
        "notification_type" => "idle_prompt",
        "message" => "Waiting"
      })
    )

    assert %{status: :waiting_input, pending_question_message_id: ^mid} =
             SessionStore.get_session(session_id)

    assert [%{role: :user}, %{role: :question, text: "Allow tests?"}] =
             SessionStore.history(session_id)

    refute_received {"sendMessage", _, _}
  end

  test "background task envelopes never become prompts or consume the next Telegram reply" do
    event = %{"event" => "prompt", "session_id" => "task", "working_dir" => "/tmp/project"}
    SessionStore.register_prompt("task", "start", "/tmp/project")
    SessionStore.mark_telegram_prompt("task", "continue", 52)

    body =
      "  <task-notification>\n<task-id>job</task-id>\n<summary>" <> String.duplicate("x", 500)

    EventHandler.handle_event(Map.put(event, "prompt", String.slice(body, 0, 500)))
    assert %{prompt_count: 1, prompt_message_id: 52} = SessionStore.get_session("task")
    assert [%{role: :user, text: "start"}] = SessionStore.history("task")
    refute_received {"sendMessage", _, _}

    EventHandler.handle_event(Map.put(event, "prompt", "continue"))
    assert_received {"setMessageReaction", %{"message_id" => 52}, _}
    refute_received {"sendMessage", _, _}

    EventHandler.handle_event(Map.put(event, "prompt", "Explain <task-notification>"))
    assert_received {"sendMessage", %{"text" => text}, _}
    assert text =~ "Explain"
  end

  test "a turn delivers one final reply despite progress, a diff and a repeated Stop" do
    path = Path.join("/tmp", "quiet-#{System.unique_integer([:positive])}.jsonl")
    File.write!(path, "")
    on_exit(fn -> File.rm(path) end)
    event = %{"session_id" => "quiet", "working_dir" => "/tmp/project", "transcript_path" => path}
    EventHandler.handle_event(Map.merge(event, %{"event" => "prompt", "prompt" => "check"}))
    assert_received {"sendMessage", %{"text" => prompt}, mid}
    assert prompt =~ "check"

    append_assistant(path, "Inspecting the change")
    EventHandler.handle_event(Map.merge(event, %{"event" => "tool_use", "tool_name" => "Skill"}))
    refute ClaudeNotify.ActivityTracker.get_state("quiet")
    refute_received {"sendMessage", _, _}

    append_assistant(path, "Checking the result")
    append_assistant(path, "Draft answer")

    stop =
      Map.merge(event, %{
        "event" => "stop",
        "assistant_response" => "All done",
        "git_diff" => "unrelated edit"
      })

    EventHandler.handle_event(stop)
    EventHandler.handle_event(stop)

    assert_received {"sendMessage",
                     %{
                       "text" => "🤖 <b>Claude Code</b>\nAll done",
                       "reply_parameters" => %{"message_id" => ^mid}
                     }, reply_id}

    assert SessionStore.lookup_session_by_message(reply_id) == "quiet"

    assert Enum.map(SessionStore.history("quiet"), & &1.text) ==
             ["check", "Inspecting the change", "Checking the result", "Draft answer", "All done"]

    assert SessionStore.get_session("quiet").transcript_cursor == File.stat!(path).size
    refute_received {"sendMessage", _, _}
  end

  test "a silent normal stop stays silent, but a failure is reported" do
    event = %{"event" => "stop", "session_id" => "silent"}
    EventHandler.handle_event(event)
    refute_received {"sendMessage", _, _}
    EventHandler.handle_event(Map.put(event, "stop_reason", "error"))
    assert_received {"sendMessage", %{"text" => text}, _}
    assert text =~ "error"
  end

  @tag terminal_verbose: true
  test "live updates are opt-in and Stop does not repeat a streamed answer" do
    path = Path.join("/tmp", "live-#{System.unique_integer([:positive])}.jsonl")
    File.write!(path, "")
    on_exit(fn -> File.rm(path) end)
    event = %{"session_id" => "live", "working_dir" => "/tmp/project", "transcript_path" => path}
    EventHandler.handle_event(Map.put(event, "event", "session_start"))
    append_assistant(path, "Checking")
    append_assistant(path, "Done")
    EventHandler.handle_event(Map.merge(event, %{"event" => "tool_use", "tool_name" => "Read"}))
    assert_received {"sendMessage", %{"text" => "🤖 <b>Claude Code</b>\nChecking"}, _}
    assert_received {"sendMessage", %{"text" => "🤖 <b>Claude Code</b>\nDone"}, _}

    EventHandler.handle_event(
      Map.merge(event, %{"event" => "stop", "assistant_response" => "Done"})
    )

    refute_received {"sendMessage", _, _}
  end

  defp append_assistant(path, text) do
    line = Jason.encode!(%{"message" => %{"role" => "assistant", "content" => text}})
    File.write!(path, line <> "\n", [:append])
  end

  test "session_start lists a new session as idle before its first prompt" do
    assert :ok =
             EventHandler.handle_event(%{
               "event" => "session_start",
               "session_id" => "fresh-sess",
               "working_dir" => "/tmp/project",
               "source" => "startup",
               "tty_path" => "/dev/ttys009"
             })

    session = SessionStore.get_session("fresh-sess")
    assert session.status == :idle
    assert session.prompt_count == 0
    assert session.working_dir == "/tmp/project"
    assert session.tty_path == "/dev/ttys009"
  end

  test "session_start stores tmux pane and socket" do
    assert :ok =
             EventHandler.handle_event(%{
               "event" => "session_start",
               "session_id" => "tmux-sess",
               "working_dir" => "/tmp/project",
               "source" => "startup",
               "tty_path" => "/dev/ttys009",
               "tmux_pane" => "%7",
               "tmux_socket" => "/tmp/tmux-501/default"
             })

    session = SessionStore.get_session("tmux-sess")
    assert session.tmux_pane == "%7"
    assert session.tmux_socket == "/tmp/tmux-501/default"
  end

  test "session_start stores the canonical project scope for a nested cwd" do
    tmp = Path.join(System.tmp_dir!(), "event_scope_#{System.unique_integer([:positive])}")
    repo = Path.join(tmp, "canonical-project")
    nested = Path.join([repo, "apps", "web"])
    File.mkdir_p!(nested)
    {_, 0} = System.cmd("git", ["init", "--quiet", repo])

    registry =
      ProjectRegistry.load(
        projects: [%{name: "stable-name", path: repo}],
        workspace_roots: [],
        config_path: Path.join(tmp, "missing.json")
      )

    previous_registry = ProjectScope.registry()
    :ok = ProjectScope.reload(registry)

    on_exit(fn ->
      ProjectScope.reload(previous_registry)
      File.rm_rf!(tmp)
    end)

    assert :ok =
             EventHandler.handle_event(%{
               "event" => "session_start",
               "engine" => "claude",
               "session_id" => "scoped-terminal",
               "working_dir" => nested,
               "source" => "startup",
               "tty_path" => "/dev/ttys012"
             })

    session = SessionStore.get_session("scoped-terminal")
    assert session.project_scope.name == "stable-name"
    assert session.project_scope.repo_root != session.project_scope.cwd
    assert String.starts_with?(session.project_scope.id, "project_")

    assert [observation] = MemoryStore.list(project_id: session.project_scope.id)
    assert observation.kind == :session_start
    assert observation.session_id == "scoped-terminal"
  end

  test "Codex lifecycle events register an interactive Codex terminal" do
    assert :ok =
             EventHandler.handle_event(%{
               "event" => "session_start",
               "engine" => "codex",
               "session_id" => "codex-sess",
               "working_dir" => "/tmp/project",
               "source" => "startup",
               "tty_path" => "/dev/ttys010"
             })

    EventHandler.handle_event(%{
      "event" => "prompt",
      "engine" => "codex",
      "session_id" => "codex-sess",
      "prompt" => "fix the tests",
      "working_dir" => "/tmp/project",
      "tty_path" => "/dev/ttys010"
    })

    session = SessionStore.get_session("codex-sess")
    assert session.engine == "codex"
    assert session.status == :active
    assert session.prompt_count == 1
    assert session.tty_path == "/dev/ttys010"
  end

  test "Codex Stop uses the assistant response included by the hook" do
    SessionStore.register_prompt("codex-stop", "hello", "/tmp/project", %{
      "engine" => "codex",
      "tty_path" => "/dev/ttys011"
    })

    EventHandler.handle_event(%{
      "event" => "stop",
      "engine" => "codex",
      "session_id" => "codex-stop",
      "working_dir" => "/tmp/project",
      "tty_path" => "/dev/ttys011",
      "assistant_response" => "Done from Codex"
    })

    assert SessionStore.get_session("codex-stop").status == :idle
    assert SessionStore.get_session("codex-stop").engine == "codex"
  end

  test "handle_event with prompt event registers session" do
    params = %{
      "event" => "prompt",
      "session_id" => "test-sess",
      "prompt" => "hello world",
      "working_dir" => "/tmp/test"
    }

    EventHandler.handle_event(params)

    session = SessionStore.get_session("test-sess")
    assert session != nil
    assert session.prompt_count == 1
  end

  test "handle_event with stop event keeps session idle" do
    SessionStore.register_prompt("test-sess", "hello", "/tmp/test")

    params = %{
      "event" => "stop",
      "session_id" => "test-sess",
      "stop_reason" => "user_quit"
    }

    EventHandler.handle_event(params)

    assert SessionStore.get_session("test-sess").status == :idle
  end

  test "stop for an untracked session still registers the session" do
    params = %{
      "event" => "stop",
      "session_id" => "unknown-sess",
      "stop_reason" => "user_quit",
      "working_dir" => "/tmp/project"
    }

    assert :ok = EventHandler.handle_event(params)
    assert SessionStore.get_session("unknown-sess").status == :idle
    refute_received {"sendMessage", _, _}
  end

  test "session_end removes an idle session" do
    SessionStore.register_prompt("closed-sess", "hello", "/tmp/project")
    SessionStore.register_stop("closed-sess", "end_turn")

    assert SessionStore.get_session("closed-sess").status == :idle

    assert :ok =
             EventHandler.handle_event(%{"event" => "session_end", "session_id" => "closed-sess"})

    assert SessionStore.get_session("closed-sess") == nil
  end

  test "handle_event with unknown event returns error" do
    result = EventHandler.handle_event(%{"event" => "unknown_event"})
    assert result == {:error, :unknown_event}
  end

  @tag terminal_verbose: true
  test "verbose tool_use tracks via ActivityTracker" do
    SessionStore.register_prompt("test-sess", "hello", "/tmp/test")

    EventHandler.handle_event(%{
      "event" => "tool_use",
      "session_id" => "test-sess",
      "working_dir" => "/tmp/test",
      "tool_name" => "Read",
      "tool_input" => ~s({"file_path":"lib/foo.ex"}),
      "tool_output" => ""
    })

    session = SessionStore.get_session("test-sess")
    assert session.prompt_count == 1
    assert %{action_count: 1} = ClaudeNotify.ActivityTracker.get_state("test-sess")
    ClaudeNotify.ActivityTracker.end_session("test-sess")
  end

  test "notification event updates session status to waiting_input" do
    SessionStore.register_prompt("test-sess", "hello", "/tmp/test")

    EventHandler.handle_event(%{
      "event" => "notification",
      "session_id" => "test-sess",
      "working_dir" => "/tmp/test",
      "message" => "Allow bash?",
      "git_diff" => " 1 file changed\n-old\n+new"
    })

    session = SessionStore.get_session("test-sess")
    assert session.status == :waiting_input
  end

  test "notification with empty git_diff skips diff message" do
    SessionStore.register_prompt("test-sess", "hello", "/tmp/test")

    EventHandler.handle_event(%{
      "event" => "notification",
      "session_id" => "test-sess",
      "working_dir" => "/tmp/test",
      "message" => "Allow bash?",
      "git_diff" => ""
    })

    session = SessionStore.get_session("test-sess")
    assert session.status == :waiting_input
  end

  test "prompt event sends prompt echo message" do
    params = %{
      "event" => "prompt",
      "session_id" => "echo-sess",
      "prompt" => "Add error handling",
      "working_dir" => "/tmp/test"
    }

    EventHandler.handle_event(params)

    session = SessionStore.get_session("echo-sess")
    assert session != nil
    assert session.prompt_count == 1
  end

  test "subsequent prompt events also send prompt echo" do
    SessionStore.register_prompt("echo-sess", "first", "/tmp/test")

    params = %{
      "event" => "prompt",
      "session_id" => "echo-sess",
      "prompt" => "second prompt",
      "working_dir" => "/tmp/test"
    }

    EventHandler.handle_event(params)

    session = SessionStore.get_session("echo-sess")
    assert session.prompt_count == 2
  end

  test "Telegram-authored prompt keeps its inbound message as the reply target" do
    SessionStore.register_prompt("telegram-sess", "first", "/tmp/test", %{
      "tty_path" => "/dev/ttys013"
    })

    SessionStore.mark_telegram_prompt("telegram-sess", "continue", 501)

    EventHandler.handle_event(%{
      "event" => "prompt",
      "session_id" => "telegram-sess",
      "prompt" => "continue",
      "working_dir" => "/tmp/test",
      "tty_path" => "/dev/ttys013"
    })

    session = SessionStore.get_session("telegram-sess")
    assert session.prompt_message_id == 501
    refute Map.has_key?(session, :pending_telegram_prompt)
  end

  test "tool hooks stream newly appended assistant commentary into session history" do
    transcript_path =
      Path.join("/tmp", "stream_transcript_#{System.unique_integer([:positive])}.jsonl")

    File.write!(transcript_path, "")

    EventHandler.handle_event(%{
      "event" => "prompt",
      "session_id" => "stream-sess",
      "prompt" => "inspect the issue",
      "working_dir" => "/tmp/test",
      "transcript_path" => transcript_path
    })

    assistant_msg =
      Jason.encode!(%{
        "type" => "response_item",
        "payload" => %{
          "type" => "message",
          "role" => "assistant",
          "content" => [%{"type" => "output_text", "text" => "I found the failing path."}]
        }
      })

    File.write!(transcript_path, assistant_msg <> "\n", [:append])

    EventHandler.handle_event(%{
      "event" => "tool_use",
      "engine" => "codex",
      "session_id" => "stream-sess",
      "working_dir" => "/tmp/test",
      "transcript_path" => transcript_path,
      "tool_name" => "Read",
      "tool_input" => ~s({"file_path":"lib/foo.ex"}),
      "tool_output" => ""
    })

    assert Enum.any?(SessionStore.history("stream-sess"), fn entry ->
             entry.role == :assistant and entry.text == "I found the failing path."
           end)

    assert_received {"sendMessage", %{"text" => prompt}, _}
    assert prompt =~ "inspect the issue"
    refute_received {"sendMessage", _, _}

    EventHandler.handle_event(%{
      "event" => "stop",
      "session_id" => "stream-sess",
      "assistant_response" => "I found the failing path."
    })

    assert_received {"sendMessage", %{"text" => "🤖 <b>Codex</b>\nI found the failing path."}, _}
    refute_received {"sendMessage", _, _}

    File.rm(transcript_path)
  end

  test "stop event reads transcript and sends Claude response" do
    transcript_path =
      Path.join("/tmp", "test_transcript_#{System.unique_integer([:positive])}.jsonl")

    assistant_msg =
      Jason.encode!(%{
        "message" => %{
          "role" => "assistant",
          "content" => [%{"type" => "text", "text" => "I added the error handling."}]
        }
      })

    File.write!(transcript_path, assistant_msg <> "\n")

    # Register session with transcript_path
    SessionStore.register_prompt("transcript-sess", "hello", "/tmp/test")

    SessionStore.update_session_metadata("transcript-sess", "/tmp/test", %{
      "transcript_path" => transcript_path
    })

    params = %{
      "event" => "stop",
      "session_id" => "transcript-sess",
      "stop_reason" => "end_turn",
      "working_dir" => "/tmp/test",
      "transcript_path" => transcript_path
    }

    EventHandler.handle_event(params)
    assert SessionStore.get_session("transcript-sess").status == :idle

    assert_received {"sendMessage",
                     %{"text" => "🤖 <b>Claude Code</b>\nI added the error handling."}, _}

    File.rm(transcript_path)
  end

  test "full turn flow: prompt echo → tool tracking → claude response → session idle" do
    transcript_path = Path.join("/tmp", "flow_test_#{System.unique_integer([:positive])}.jsonl")

    assistant_msg =
      Jason.encode!(%{
        "message" => %{
          "role" => "assistant",
          "content" => [%{"type" => "text", "text" => "Done! I added error handling."}]
        }
      })

    File.write!(transcript_path, assistant_msg <> "\n")

    # 1. Prompt
    EventHandler.handle_event(%{
      "event" => "prompt",
      "session_id" => "flow-sess",
      "prompt" => "Add error handling",
      "working_dir" => "/tmp/test"
    })

    session = SessionStore.get_session("flow-sess")
    assert session.prompt_count == 1

    # 2. Tool use
    EventHandler.handle_event(%{
      "event" => "tool_use",
      "session_id" => "flow-sess",
      "working_dir" => "/tmp/test",
      "tool_name" => "Edit",
      "tool_input" => ~s({"file_path":"lib/auth.ex"}),
      "tool_output" => ""
    })

    session = SessionStore.get_session("flow-sess")
    assert session.status == :active

    # 3. Store transcript path (simulating tool hook sending it)
    SessionStore.update_session_metadata("flow-sess", "/tmp/test", %{
      "transcript_path" => transcript_path
    })

    # 4. Stop — should read transcript and send Claude's response
    EventHandler.handle_event(%{
      "event" => "stop",
      "session_id" => "flow-sess",
      "stop_reason" => "end_turn",
      "working_dir" => "/tmp/test",
      "transcript_path" => transcript_path
    })

    # The terminal remains selectable for the next turn.
    assert SessionStore.get_session("flow-sess").status == :idle

    File.rm(transcript_path)
  end

  @tag terminal_verbose: true
  test "verbose Skill tool_use sends skill card message" do
    SessionStore.register_prompt("skill-sess", "hello", "/tmp/test")

    EventHandler.handle_event(%{
      "event" => "tool_use",
      "session_id" => "skill-sess",
      "working_dir" => "/tmp/test",
      "tool_name" => "Skill",
      "tool_input" => ~s({"skill":"brainstorming","args":""}),
      "tool_output" => ""
    })

    session = SessionStore.get_session("skill-sess")
    assert session.status == :active
    assert_received {"sendMessage", %{"text" => text}, _}
    assert text =~ "brainstorming"
    ClaudeNotify.ActivityTracker.end_session("skill-sess")
  end

  @tag terminal_verbose: true
  test "verbose Task tool_use with subagent_type sends agent delegation card" do
    SessionStore.register_prompt("agent-sess", "hello", "/tmp/test")

    EventHandler.handle_event(%{
      "event" => "tool_use",
      "session_id" => "agent-sess",
      "working_dir" => "/tmp/test",
      "tool_name" => "Task",
      "tool_input" => ~s({"subagent_type":"Explore","description":"Find auth files"}),
      "tool_output" => ""
    })

    session = SessionStore.get_session("agent-sess")
    assert session.status == :active
    assert_received {"sendMessage", %{"text" => text}, _}
    assert text =~ "Explore"
    ClaudeNotify.ActivityTracker.end_session("agent-sess")
  end

  @tag terminal_verbose: true
  test "verbose EnterPlanMode tool_use sends plan mode card" do
    SessionStore.register_prompt("plan-sess", "hello", "/tmp/test")

    EventHandler.handle_event(%{
      "event" => "tool_use",
      "session_id" => "plan-sess",
      "working_dir" => "/tmp/test",
      "tool_name" => "EnterPlanMode",
      "tool_input" => "{}",
      "tool_output" => ""
    })

    session = SessionStore.get_session("plan-sess")
    assert session.status == :active
    assert_received {"sendMessage", %{"text" => text}, _}
    assert text =~ "Entering plan mode"
    ClaudeNotify.ActivityTracker.end_session("plan-sess")
  end

  test "regular tools do not send rich card messages" do
    SessionStore.register_prompt("regular-sess", "hello", "/tmp/test")

    EventHandler.handle_event(%{
      "event" => "tool_use",
      "session_id" => "regular-sess",
      "working_dir" => "/tmp/test",
      "tool_name" => "Read",
      "tool_input" => ~s({"file_path":"lib/foo.ex"}),
      "tool_output" => ""
    })

    session = SessionStore.get_session("regular-sess")
    assert session.status == :active
    refute_received {"sendMessage", _, _}
  end

  @tag terminal_diffs: true
  test "stop event sends an opted-in diff" do
    SessionStore.register_prompt("test-sess", "hello", "/tmp/test")

    EventHandler.handle_event(%{
      "event" => "stop",
      "session_id" => "test-sess",
      "stop_reason" => "user_quit",
      "working_dir" => "/tmp/test",
      "git_diff" => " 1 file changed\n-old\n+new"
    })

    assert SessionStore.get_session("test-sess").status == :idle
    assert_received {"sendMessage", %{"text" => text}, _}
    assert text =~ "1 file changed"
    refute_received {"sendMessage", _, _}
  end

  test "prompt event attempts to set 👀 reaction" do
    params = %{
      "event" => "prompt",
      "session_id" => "reaction-sess",
      "prompt" => "Fix the bug",
      "working_dir" => "/tmp/test"
    }

    EventHandler.handle_event(params)
    session = SessionStore.get_session("reaction-sess")
    assert session != nil
  end

  @tag terminal_verbose: true
  test "verbose tool_use sends a 🔥 reaction when prompt_message_id exists" do
    SessionStore.register_prompt("react-tool-sess", "hello", "/tmp/test")
    SessionStore.set_prompt_message_id("react-tool-sess", 99)

    EventHandler.handle_event(%{
      "event" => "tool_use",
      "session_id" => "react-tool-sess",
      "working_dir" => "/tmp/test",
      "tool_name" => "Read",
      "tool_input" => ~s({"file_path":"lib/foo.ex"}),
      "tool_output" => ""
    })

    session = SessionStore.get_session("react-tool-sess")
    assert session.status == :active
    assert_received {"setMessageReaction", %{"reaction" => [%{"emoji" => "🔥"}]}, _}
    ClaudeNotify.ActivityTracker.end_session("react-tool-sess")
  end

  test "stop event attempts 👍 reaction on normal stop" do
    SessionStore.register_prompt("react-stop-sess", "hello", "/tmp/test")
    SessionStore.set_prompt_message_id("react-stop-sess", 88)

    EventHandler.handle_event(%{
      "event" => "stop",
      "session_id" => "react-stop-sess",
      "stop_reason" => "end_turn",
      "working_dir" => "/tmp/test"
    })

    assert SessionStore.get_session("react-stop-sess").status == :idle
  end
end
