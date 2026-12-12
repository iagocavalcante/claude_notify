defmodule ClaudeNotify.Delivery do
  @moduledoc """
  Outgoing assistant replies. The queue and transcript cursor share the session
  snapshot. Acknowledgements advance only one part and install its reply route.
  """
  alias ClaudeNotify.{MessageFormatter, SessionStore, Telegram}

  def new(session, text) do
    parts = text |> MessageFormatter.agent_response_html(session.engine) |> Telegram.html_chunk()

    %{
      id: Base.url_encode64(:crypto.strong_rand_bytes(12)),
      session_id: session.id,
      turn: session.prompt_count,
      reply_to: session[:prompt_message_id],
      parts: parts,
      status: :pending,
      attempts: 0,
      created: System.system_time(:second)
    }
  end

  def dispatch(session_id) do
    if Application.get_env(:claude_notify, :async_delivery, true) do
      Task.Supervisor.start_child(ClaudeNotify.Background, fn -> drain(session_id) end)
    else
      drain(session_id)
    end
  end

  def drain(session_id) do
    case GenServer.call(SessionStore, {:claim_delivery, session_id}) do
      {:ok, item} ->
        outcome = deliver(item)
        GenServer.call(SessionStore, {:finish_delivery, item.id, outcome})
        if match?({:sent, _}, outcome), do: drain(session_id)

      :empty ->
        :ok
    end
  end

  defp deliver(item) do
    case Telegram.send_part(hd(item.parts), item.reply_to) do
      {:ok, %{"result" => %{"message_id" => mid}}} when is_integer(mid) ->
        {:sent, mid}

      {:error, {429, %{"parameters" => %{"retry_after" => seconds}}}} when is_integer(seconds) ->
        {:retry, min(3600, max(1, seconds))}

      {:error, {code, _}} when code in [408, 429] or code in 500..599 ->
        {:retry, Integer.pow(2, item.attempts)}

      {:error, {code, _}} when is_integer(code) ->
        :failed

      _ ->
        :uncertain
    end
  rescue
    _ -> :uncertain
  end

  def finish(item, {:sent, _mid}) do
    case tl(item.parts) do
      [] -> %{item | status: :delivered, parts: []}
      remaining -> %{item | status: :pending, attempts: 0, parts: remaining, reply_to: nil}
    end
  end

  def finish(%{attempts: attempts} = item, {:retry, delay}) when attempts < 4 do
    %{item | status: {:retry, System.system_time(:second) + delay}, attempts: attempts + 1}
  end

  def finish(item, {:retry, _}), do: finish(item, :failed)
  def finish(item, reason), do: %{item | status: reason}

  def status(%{status: {:retry, _}}), do: :retry
  def status(item), do: item.status
end
