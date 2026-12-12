defmodule ClaudeNotify.EventInbox do
  @moduledoc """
  Bounded, ordered admission for terminal events. Persist critical work before
  accepting it. Tool progress can be collapsed under pressure. Each session
  has one worker at a time, while unrelated sessions can run concurrently.
  """
  use GenServer
  require Logger

  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  def enqueue(server \\ __MODULE__, params), do: GenServer.call(server, {:enqueue, params})

  @impl true
  def init(opts) do
    path =
      Keyword.get_lazy(opts, :path, fn ->
        Application.get_env(
          :claude_notify,
          :event_store_path,
          Path.join(System.user_home!(), ".claude_notify/events.dat")
        )
      end)

    {pending, done} = load(path)

    state = %{
      path: path,
      pending: pending,
      done: done,
      running: %{},
      blocked: MapSet.new(),
      limit: Keyword.fetch!(opts, :limit),
      handler: Keyword.get(opts, :handler, &ClaudeNotify.EventHandler.handle_event/1)
    }

    send(self(), :pump)
    {:ok, state}
  end

  @impl true
  def handle_call({:enqueue, params}, _, state) do
    key = key(params)
    session = params["session_id"]
    progress = params["event"] == "tool_use"
    critical = params["event"] in ["notification", "stop", "session_end"]
    busy = length(state.pending) >= state.limit

    cond do
      key in state.done or Enum.any?(state.pending, &(&1.key == key)) ->
        {:reply, :ok, state}

      busy and progress ->
        {:reply, :ok, state}

      (busy and not critical) or length(state.pending) >= state.limit * 4 ->
        {:reply, {:error, :queue_overloaded}, state}

      true ->
        event = %{params: params, key: key, session: session, attempts: 0}
        next = %{state | pending: state.pending ++ [event]}

        if progress or persist(next) == :ok do
          {:reply, :ok, pump(next)}
        else
          {:reply, {:error, :queue_overloaded}, state}
        end
    end
  end

  @impl true
  def handle_info(:pump, state), do: {:noreply, pump(state)}

  def handle_info({:resume, session}, state),
    do: {:noreply, pump(%{state | blocked: MapSet.delete(state.blocked, session)})}

  def handle_info({:DOWN, ref, :process, _, reason}, state) do
    {event, running} = Map.pop!(state.running, ref)
    state = %{state | running: running}

    cond do
      reason == :normal ->
        pending = List.delete(state.pending, event)
        done = Enum.take([event.key | state.done], 2048)
        next = %{state | pending: pending, done: done}
        if event.params["event"] != "tool_use", do: :ok = persist(next)
        {:noreply, pump(next)}

      true ->
        Logger.warning("EventInbox: event processing interrupted, retrying in session order")
        updated = %{event | attempts: min(6, event.attempts + 1)}
        pending = Enum.map(state.pending, fn old -> if old == event, do: updated, else: old end)

        Process.send_after(
          self(),
          {:resume, event.session},
          1000 * Integer.pow(2, event.attempts)
        )

        {:noreply,
         pump(%{state | pending: pending, blocked: MapSet.put(state.blocked, event.session)})}
    end
  end

  defp pump(state) do
    occupied =
      Enum.reduce(state.running, state.blocked, fn {_, event}, set ->
        MapSet.put(set, event.session)
      end)

    event = Enum.find(state.pending, &(not MapSet.member?(occupied, &1.session)))

    if event && map_size(state.running) < state.limit do
      if ClaudeNotify.SessionStore.ready?() do
        start_worker(state, event)
      else
        Process.send_after(self(), :pump, 5_000)
        state
      end
    else
      state
    end
  end

  defp start_worker(state, event) do
    handler = state.handler
    parent = self()

    case Task.Supervisor.start_child(ClaudeNotify.EventTaskSupervisor, fn ->
           receive do
             {^parent, :run} -> handler.(event.params)
           after
             5_000 -> exit(:admission_timeout)
           end
         end) do
      {:ok, pid} ->
        ref = Process.monitor(pid)
        send(pid, {parent, :run})
        pump(%{state | running: Map.put(state.running, ref, event)})

      _ ->
        Process.send_after(self(), :pump, 100)
        state
    end
  end

  defp key(%{"event_id" => id} = p) when is_binary(id) do
    :crypto.hash(:sha256, :erlang.term_to_binary({p["engine"], p["session_id"], p["event"], id}))
  end

  defp key(_), do: :crypto.strong_rand_bytes(32)

  defp persist(%{path: nil}), do: :ok

  defp persist(%{path: path} = state) do
    pending = Enum.reject(state.pending, &(&1.params["event"] == "tool_use"))
    data = :erlang.term_to_binary({1, pending, state.done})
    tmp = path <> ".tmp"

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(tmp, "", [:binary]),
         :ok <- File.chmod(tmp, 0o600),
         :ok <- File.write(tmp, data, [:sync]),
         do: File.rename(tmp, path)
  end

  defp load(nil), do: {[], []}

  defp load(path) do
    case File.read(path) do
      {:error, :enoent} ->
        {[], []}

      {:ok, bytes} ->
        {1, pending, done} = :erlang.binary_to_term(bytes, [:safe])
        {pending, done}

      _ ->
        raise "Unable to read the durable event inbox"
    end
  end
end
