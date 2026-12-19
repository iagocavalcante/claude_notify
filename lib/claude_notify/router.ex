defmodule ClaudeNotify.Router do
  use Plug.Router

  require Logger

  plug(Plug.Logger, log: :debug)
  plug(:match)

  plug(Plug.Parsers,
    parsers: [:json],
    json_decoder: Jason,
    body_reader: {ClaudeNotify.RouterBodyReader, :read_body, []}
  )

  plug(:dispatch)

  get("/", do: ClaudeNotify.Web.asset(conn, "index.html"))
  get("/app.css", do: ClaudeNotify.Web.asset(conn, "app.css"))
  get("/app.js", do: ClaudeNotify.Web.asset(conn, "app.js"))
  get("/api/v1/*path", do: ClaudeNotify.Web.api(conn, path))
  get("/ready", do: ClaudeNotify.Web.ready?(conn))

  get "/health" do
    send_resp(conn, 200, Jason.encode!(%{status: "ok"}))
  end

  post "/api/questions" do
    with :ok <- ClaudeNotify.EventAuth.verify(conn, :questions),
         {:ok, answers} <- ClaudeNotify.Questions.ask(conn.body_params) do
      send_resp(conn, 200, Jason.encode!(answers))
    else
      :dismissed -> send_resp(conn, 204, "")
      {:error, reason} -> context_error_response(conn, reason)
    end
  end

  post "/api/context" do
    params = conn.body_params

    with :ok <- ClaudeNotify.EventAuth.verify(conn, :context),
         :ok <- validate_context_payload(params) do
      context =
        case ClaudeNotify.StartupContext.fetch(params) do
          {:ok, text} ->
            text

          {:error, reason} ->
            Logger.warning("Router: startup context unavailable: #{inspect(reason)}")
            ""
        end

      conn
      |> put_resp_content_type("text/plain")
      |> send_resp(200, context)
    else
      {:error, reason} -> context_error_response(conn, reason)
    end
  end

  post "/api/events" do
    params = conn.body_params

    with :ok <- ClaudeNotify.EventAuth.verify(conn),
         :ok <- validate_payload(params),
         :ok <- enqueue_event(params) do
      send_resp(conn, 202, Jason.encode!(%{status: "accepted"}))
    else
      {:error, :missing_timestamp} ->
        send_resp(conn, 401, Jason.encode!(%{error: "missing timestamp header"}))

      {:error, :missing_signature} ->
        send_resp(conn, 401, Jason.encode!(%{error: "missing signature header"}))

      {:error, :invalid_signature} ->
        send_resp(conn, 401, Jason.encode!(%{error: "invalid signature"}))

      {:error, :invalid_timestamp} ->
        send_resp(conn, 400, Jason.encode!(%{error: "invalid timestamp header"}))

      {:error, :invalid_signature_format} ->
        send_resp(conn, 400, Jason.encode!(%{error: "invalid signature header format"}))

      {:error, :timestamp_out_of_range} ->
        send_resp(conn, 403, Jason.encode!(%{error: "request timestamp out of range"}))

      {:error, :replay} ->
        send_resp(conn, 403, Jason.encode!(%{error: "replayed request"}))

      {:error, :webhook_secret_not_configured} ->
        Logger.error("Router: webhook secret is not configured")
        send_resp(conn, 503, Jason.encode!(%{error: "webhook auth not configured"}))

      {:error, :missing_raw_body} ->
        send_resp(conn, 400, Jason.encode!(%{error: "missing request body"}))

      {:error, :missing_event_or_session_id} ->
        send_resp(conn, 400, Jason.encode!(%{error: "missing event or session_id"}))

      {:error, :queue_overloaded} ->
        send_resp(conn, 503, Jason.encode!(%{error: "event queue overloaded"}))

      {:error, reason} ->
        Logger.warning("Router: failed to process event request: #{inspect(reason)}")
        send_resp(conn, 400, Jason.encode!(%{error: "invalid request"}))
    end
  end

  match _ do
    send_resp(conn, 404, Jason.encode!(%{error: "not found"}))
  end

  defp validate_payload(%{"event" => event, "session_id" => id} = params)
       when event in ~w(prompt session_start session_end notification tool_use stop) and
              is_binary(id) and byte_size(id) in 1..256 do
    fields =
      ~w(working_dir prompt message transcript_path tool_name tool_input tool_output stop_reason
      assistant_response git_diff term_session_id tmux_pane tmux_socket tty_path source notification_type)

    if String.trim(id) != "" and params["engine"] in [nil, "claude", "codex"] and
         Enum.all?(fields, &(is_nil(params[&1]) or is_binary(params[&1]))) and
         Enum.all?(
           ~w(turn_id event_id),
           &(is_nil(params[&1]) or (is_binary(params[&1]) and byte_size(params[&1]) in 1..256))
         ) do
      :ok
    else
      {:error, :invalid_payload}
    end
  end

  defp validate_payload(_), do: {:error, :missing_event_or_session_id}

  defp validate_context_payload(%{
         "_request" => "startup_context",
         "session_id" => session_id,
         "working_dir" => working_dir,
         "engine" => engine
       })
       when is_binary(session_id) and session_id != "" and is_binary(working_dir) and
              working_dir != "" and engine in ["claude", "codex"],
       do: :ok

  defp validate_context_payload(_), do: {:error, :invalid_context_payload}

  defp context_error_response(conn, reason)
       when reason in [:missing_timestamp, :missing_signature] do
    send_resp(conn, 401, Jason.encode!(%{error: to_string(reason)}))
  end

  defp context_error_response(conn, reason)
       when reason in [
              :invalid_timestamp,
              :invalid_signature_format,
              :missing_raw_body,
              :invalid_context_payload
            ] do
    send_resp(conn, 400, Jason.encode!(%{error: to_string(reason)}))
  end

  defp context_error_response(conn, reason)
       when reason in [:invalid_signature, :timestamp_out_of_range, :replay] do
    send_resp(conn, 403, Jason.encode!(%{error: to_string(reason)}))
  end

  defp context_error_response(conn, :webhook_secret_not_configured) do
    send_resp(conn, 503, Jason.encode!(%{error: "webhook auth not configured"}))
  end

  defp context_error_response(conn, _reason) do
    send_resp(conn, 400, Jason.encode!(%{error: "invalid request"}))
  end

  defp enqueue_event(params) do
    if ClaudeNotify.SessionStore.ready?() do
      ClaudeNotify.EventInbox.enqueue(params)
    else
      {:error, :queue_overloaded}
    end
  catch
    :exit, _ -> {:error, :queue_overloaded}
  end
end
