defmodule ClaudeNotify.WorkspaceView do
  @moduledoc "Read-only workspace queries shared by Telegram and the local dashboard."
  alias ClaudeNotify.{JobStore, SessionStore, ProjectScope, PreviewManager}

  def sessions, do: SessionStore.terminal_sessions()
  def jobs, do: JobStore.list()
  def previews, do: PreviewManager.list()

  def list("sessions") do
    sessions()
    |> Enum.map(fn {id, s} ->
      %{
        id: public_id(id),
        project: ProjectScope.display_name(s),
        engine: s[:engine],
        status: s[:status],
        turns: s[:prompt_count] || 0,
        activity: s[:last_activity],
        delivery: s[:delivery],
        attention: attention?(s)
      }
    end)
    |> Enum.sort_by(&{not &1.attention, &1.project, -(&1.activity || 0), &1.id})
  end

  def list("jobs") do
    jobs()
    |> Enum.map(fn j ->
      %{
        id: j.id,
        project: j.project,
        status: j.status,
        engine: j.engine,
        activity: j.updated_at,
        attention: j.status in [:awaiting_input, :failed]
      }
    end)
    |> Enum.sort_by(&{&1.status not in [:running, :queued, :awaiting_input], -&1.id})
  end

  def list("previews") do
    previews()
    |> Enum.map(fn p ->
      %{
        id: p.id,
        project: p.project,
        job: p.job_id,
        status: p.status,
        provider: p.provider,
        access: p.access,
        expires: p.expires_at,
        attention: p.status == :cleanup_pending,
        url: safe_url(p)
      }
    end)
  end

  def detail(public_id) do
    Enum.find_value(sessions(), fn {id, s} ->
      if public_id(id) == public_id do
        %{
          turns:
            Enum.map(Map.get(s, :turns, []), &Map.take(&1, [:number, :answer, :at, :delivery])),
          progress:
            s
            |> ClaudeNotify.TerminalOutput.history()
            |> Enum.filter(&(&1.role == :assistant))
            |> Enum.take(-20)
            |> Enum.reject(fn item ->
              Enum.any?(Map.get(s, :turns, []), &(&1.answer == item.text))
            end)
            |> Enum.map(&Map.take(&1, [:text, :at]))
        }
      end
    end)
  end

  def attention?(s),
    do: s[:status] == :waiting_input or s[:delivery] in [:failed, :uncertain, :retry]

  defp public_id(id) do
    :crypto.hash(:sha256, id) |> Base.url_encode64(padding: false) |> binary_part(0, 16)
  end

  defp safe_url(%{status: :active, url: url}) when is_binary(url) do
    case URI.parse(url) do
      %{scheme: "https", host: host, userinfo: nil, query: nil, fragment: nil, path: path}
      when is_binary(host) and path in [nil, "/"] ->
        url

      _ ->
        nil
    end
  end

  defp safe_url(_), do: nil
end
