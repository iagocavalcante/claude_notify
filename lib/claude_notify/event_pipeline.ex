defmodule ClaudeNotify.EventPipeline do
  @moduledoc "Stop old event workers before recovering their durable inbox."
  use Supervisor

  def start_link(limit), do: Supervisor.start_link(__MODULE__, limit)

  @impl true
  def init(limit) do
    children = [
      {Task.Supervisor, name: ClaudeNotify.EventTaskSupervisor, max_children: limit},
      {ClaudeNotify.EventInbox, limit: limit}
    ]

    Supervisor.init(children, strategy: :one_for_all)
  end
end
