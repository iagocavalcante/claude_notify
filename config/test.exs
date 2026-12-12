import Config

config :logger, level: :warning

config :claude_notify,
  web_token: String.duplicate("test", 10),
  async_delivery: false,
  event_store_path: nil,
  port: 0,
  telegram_base_url: "http://localhost:9999",
  telegram_bot_token: "test-token",
  telegram_chat_id: "test-chat-id",
  webhook_secret: "test-webhook-secret",
  webhook_max_skew_seconds: 300,
  max_event_concurrency: 20,
  workspace_roots: [],
  job_store_path: Path.join(System.tmp_dir!(), "notify-test-jobs-#{System.pid()}.dat"),
  session_store_path: nil,
  memory_store_path: nil,
  handoff_store_path: nil,
  conversation_store_path: nil,
  workspace_store_path: nil,
  memory_pages_root: nil,
  preview_store_path: nil,
  keep_awake_while_working: false,
  keep_awake_while_idle: false,
  start_poller: false,
  start_job_reconciler: false,
  typesafe_api_key: nil
