defmodule ClaudeNotify.Application do
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    ClaudeNotify.Web.ensure_token()
    port = Application.get_env(:claude_notify, :port, 4040)
    max_event_concurrency = Application.get_env(:claude_notify, :max_event_concurrency, 8)

    children =
      [
        {Task.Supervisor, name: ClaudeNotify.Background},
        {ClaudeNotify.ProjectScope,
         async: Application.get_env(:claude_notify, :start_job_reconciler, true)},
        {Registry, keys: :unique, name: ClaudeNotify.QuestionRegistry},
        ClaudeNotify.ReplayCache,
        ClaudeNotify.MemoryStore,
        ClaudeNotify.HandoffStore,
        ClaudeNotify.MemoryPages,
        ClaudeNotify.SessionStore,
        ClaudeNotify.ActivityTracker,
        ClaudeNotify.TaskTracker,
        ClaudeNotify.Dashboard,
        ClaudeNotify.JobStore,
        ClaudeNotify.ConversationStore,
        ClaudeNotify.WorkspaceStore,
        ClaudeNotify.PreviewManager
      ] ++
        keep_awake_child() ++
        [
          ClaudeNotify.JobTranscript,
          ClaudeNotify.JobSupervisor
        ] ++
        reconciler_child() ++
        [
          ClaudeNotify.JobSupervisor.Dispatcher,
          {Task.Supervisor, name: ClaudeNotify.VoiceTaskSupervisor, max_children: 1},
          {ClaudeNotify.EventPipeline, max_event_concurrency},
          {Bandit, plug: ClaudeNotify.Router, ip: {127, 0, 0, 1}, port: port}
        ] ++ poller_child()

    opts = [strategy: :one_for_one, name: ClaudeNotify.Supervisor]
    Supervisor.start_link(children, opts)
  end

  defp poller_child do
    if Application.get_env(:claude_notify, :start_poller, true) do
      [ClaudeNotify.TelegramPoller]
    else
      []
    end
  end

  defp keep_awake_child do
    if Application.get_env(:claude_notify, :keep_awake_while_working, true) do
      [ClaudeNotify.KeepAwake]
    else
      []
    end
  end

  defp reconciler_child do
    if Application.get_env(:claude_notify, :start_job_reconciler, true) do
      [ClaudeNotify.JobReconciler]
    else
      []
    end
  end
end
