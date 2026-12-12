defmodule ClaudeNotify.MemoryJournal do
  @moduledoc """
  A bounded SQLite redo log for raw memory. A snapshot stores its last
  sequence number, so a crash between rename and pruning is harmless.
  The derived search database is deliberately separate.
  """
  alias Exqlite.Sqlite3

  def open(path) do
    file = path <> ".sqlite3"

    with :ok <- File.mkdir_p(Path.dirname(file)),
         {:ok, db} <- Sqlite3.open(file) do
      case init(db, file) do
        :ok ->
          {:ok, db}

        error ->
          Sqlite3.close(db)
          error
      end
    end
  end

  defp init(db, file) do
    with :ok <- File.chmod(file, 0o600),
         :ok <- Sqlite3.execute(db, "PRAGMA synchronous=FULL"),
         do:
           Sqlite3.execute(
             db,
             "CREATE TABLE IF NOT EXISTS memory_log(seq INTEGER PRIMARY KEY, entry BLOB NOT NULL)"
           )
  end

  def append(db, seq, entry) do
    statement(
      db,
      "INSERT INTO memory_log(seq, entry) VALUES (?,?)",
      [seq, {:blob, :erlang.term_to_binary(entry)}],
      fn stmt ->
        case Sqlite3.step(db, stmt) do
          :done -> :ok
          other -> other
        end
      end
    )
  end

  def since(db, seq) do
    statement(
      db,
      "SELECT seq, entry FROM memory_log WHERE seq > ? ORDER BY seq",
      [seq],
      &Sqlite3.fetch_all(db, &1)
    )
  end

  def checkpoint(db), do: Sqlite3.execute(db, "DELETE FROM memory_log")
  def close(db), do: Sqlite3.close(db)

  defp statement(db, sql, params, fun) do
    with {:ok, stmt} <- Sqlite3.prepare(db, sql) do
      try do
        with :ok <- Sqlite3.bind(stmt, params), do: fun.(stmt)
      after
        Sqlite3.release(db, stmt)
      end
    end
  end
end
