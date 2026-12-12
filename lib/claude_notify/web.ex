defmodule ClaudeNotify.Web do
  @moduledoc "Local, read-only web surface. Never reuse the hook key for browser access."
  import Plug.Conn
  alias ClaudeNotify.{WorkspaceView, ProjectScope, SessionStore}

  @assets %{"index.html" => "text/html", "app.css" => "text/css", "app.js" => "text/javascript"}

  def ensure_token do
    unless Application.get_env(:claude_notify, :web_token) do
      path = Path.join(System.user_home!(), ".claude_notify/dashboard.token")
      File.mkdir_p!(Path.dirname(path))
      File.chmod!(Path.dirname(path), 0o700)

      case File.open(path, [:write, :exclusive]) do
        {:ok, file} ->
          File.chmod!(path, 0o600)
          IO.binwrite(file, Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false))
          File.close(file)

        {:error, :eexist} ->
          :ok

        _ ->
          raise "Unable to initialize local dashboard key"
      end

      File.chmod!(path, 0o600)
      Application.put_env(:claude_notify, :web_token, String.trim(File.read!(path)))
    end
  end

  def ready?(conn) do
    if SessionStore.ready?() and Process.whereis(ClaudeNotify.EventInbox) != nil do
      json(conn, 200, %{status: "ready", catalog: ProjectScope.status()})
    else
      json(conn, 503, %{status: "degraded"})
    end
  catch
    :exit, _ -> json(conn, 503, %{status: "degraded"})
  end

  def asset(conn, name) do
    path = Application.app_dir(:claude_notify, "priv/dashboard/" <> name)
    conn |> secure() |> put_resp_content_type(Map.fetch!(@assets, name)) |> send_file(200, path)
  end

  def api(conn, path) do
    conn = conn |> secure() |> fetch_query_params()

    if authorized?(conn) do
      case path do
        [kind] when kind in ["sessions", "jobs", "previews"] ->
          page = number(conn.query_params["page"], 1, 100_000)
          limit = number(conn.query_params["limit"], 40, 100)
          rows = WorkspaceView.list(kind)

          conditional(conn, %{
            items: Enum.slice(rows, (page - 1) * limit, limit),
            page: page,
            total: length(rows),
            limit: limit,
            catalog: ProjectScope.status(),
            ready: SessionStore.ready?()
          })

        ["sessions", id] ->
          case WorkspaceView.detail(id) do
            nil -> json(conn, 404, %{error: "unknown session"})
            data -> conditional(conn, data)
          end

        _ ->
          json(conn, 404, %{error: "not found"})
      end
    else
      json(conn, 401, %{error: "unauthorized"})
    end
  catch
    :exit, _ -> json(conn, 503, %{error: "unavailable"})
  end

  defp authorized?(conn) do
    with {127, 0, 0, 1} <- conn.remote_ip,
         ["Bearer " <> supplied] <- get_req_header(conn, "authorization"),
         secret when is_binary(secret) and byte_size(secret) >= 32 <-
           Application.get_env(:claude_notify, :web_token) do
      Plug.Crypto.secure_compare(supplied, secret)
    else
      _ -> false
    end
  end

  defp number(value, fallback, cap) do
    case Integer.parse(to_string(value)) do
      {n, ""} when n > 0 -> min(n, cap)
      _ -> fallback
    end
  end

  defp conditional(conn, data) do
    hash = :crypto.hash(:sha256, Jason.encode!(data)) |> Base.url_encode64(padding: false)
    etag = ~s("#{hash}")
    conn = put_resp_header(conn, "etag", etag)

    if get_req_header(conn, "if-none-match") == [etag] do
      send_resp(conn, 304, "")
    else
      json(
        conn,
        200,
        Map.merge(data, %{revision: hash, generated_at: System.system_time(:second)})
      )
    end
  end

  defp secure(conn) do
    conn
    |> put_resp_header("cache-control", "private, no-store")
    |> put_resp_header("x-content-type-options", "nosniff")
    |> put_resp_header("referrer-policy", "no-referrer")
    |> put_resp_header(
      "content-security-policy",
      "default-src 'self'; frame-ancestors 'none'; object-src 'none'; base-uri 'none'; form-action 'none'"
    )
  end

  defp json(conn, code, data),
    do: conn |> put_resp_content_type("application/json") |> send_resp(code, Jason.encode!(data))
end
