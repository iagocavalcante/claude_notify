defmodule ClaudeNotify.RouterBodyReader do
  @moduledoc false

  def read_body(conn, opts) do
    case Plug.Conn.read_body(conn, Keyword.put(opts, :length, 1_048_576)) do
      {:ok, body, conn} ->
        {:ok, body, Plug.Conn.put_private(conn, :raw_body, body)}

      {:more, _, _} ->
        raise Plug.Parsers.RequestTooLargeError
    end
  end
end
