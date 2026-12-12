#!/usr/bin/env bash
# Claude Code Notification / Codex PermissionRequest hook.

source "$(dirname "$0")/claude-notify-common.sh"

INPUT=$(cat)

SESSION_ID="${CLAUDE_SESSION_ID:-unknown}"
TERM_SID="${TERM_SESSION_ID:-unknown}"
TTY_PATH="$(resolve_terminal_tty "$(payload_cwd "$INPUT")")"
[ "$TTY_PATH" = "unknown" ] && exit 0

GIT_DIFF="$(terminal_diff)"

# Build payload using python3 - pass shell vars as argv to avoid injection
PAYLOAD=$(printf '%s' "$INPUT" | python3 -c '
import json, sys, time, uuid
d = json.load(sys.stdin)
message = d.get("message", "")
if not message and d.get("hook_event_name") == "PermissionRequest":
    tool_name = d.get("tool_name", "action")
    tool_input = d.get("tool_input") or {}
    detail = tool_input.get("description") if isinstance(tool_input, dict) else None
    if not detail and isinstance(tool_input, dict):
        detail = tool_input.get("command")
    if not detail:
        detail = json.dumps(tool_input, ensure_ascii=False)
    message = f"Allow {tool_name}?"
    if detail and detail != "{}":
        message += f"\n\n{detail}"
out = {
    "event": "notification",
    "turn_id": d.get("turn_id") or None,
    "event_id": d.get("event_id") or d.get("hook_event_id") or str(uuid.uuid4()),
    "observed_at": int(time.time() * 1000),
    "engine": sys.argv[6],
    "session_id": d.get("session_id", sys.argv[1]),
    "message": message,
    "notification_type": d.get("notification_type", ""),
    "term_session_id": sys.argv[2],
    "tty_path": sys.argv[3],
    "tmux_pane": sys.argv[7],
    "tmux_socket": sys.argv[8],
    "working_dir": d.get("cwd", sys.argv[4]),
    "transcript_path": d.get("transcript_path", ""),
    "git_diff": sys.argv[5]
}
print(json.dumps(out))
' "$SESSION_ID" "$TERM_SID" "$TTY_PATH" "$PWD" "$GIT_DIFF" "${CLAUDE_NOTIFY_ENGINE:-claude}" "$(tmux_pane_id)" "$(tmux_socket_path)" 2>/dev/null)

post_event_payload "$PAYLOAD"

exit 0
