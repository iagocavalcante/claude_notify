#!/usr/bin/env bash

HOOKS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="$HOOKS_DIR/../.env"
if [ -f "$ENV_FILE" ]; then
  set -a
  source "$ENV_FILE"
  set +a
fi

# A working-tree diff can include unrelated edits. Only collect it on opt-in.
terminal_diff() {
  case "${CLAUDE_NOTIFY_TERMINAL_DIFFS:-}" in
    1|true|yes|on) ;;
    *) return 0 ;;
  esac

  git rev-parse --is-inside-work-tree >/dev/null 2>&1 || return 0
  git diff --stat 2>/dev/null | head -20
  printf '\n'
  git diff 2>/dev/null | head -200
}

post_event_payload() {
  local payload="$1"
  [ -n "$payload" ] && [ -n "${CLAUDE_NOTIFY_WEBHOOK_SECRET:-}" ] || return 0
  # Sign each attempt independently. Keep the original event_id across retries.
  printf '%s' "$payload" | python3 -c '
import hashlib, hmac, json, os, sys, time, http.client
key = os.environ["CLAUDE_NOTIFY_WEBHOOK_SECRET"].encode()
event = json.load(sys.stdin)
deadline = time.monotonic() + 3
for attempt in range(3):
    remaining = deadline - time.monotonic()
    if remaining < 0.1:
        break
    body = json.dumps(dict(event, attempt=attempt), separators=(",", ":")).encode()
    now = str(int(time.time()))
    signature = hmac.new(key, now.encode() + b"." + body, hashlib.sha256).hexdigest()
    conn = http.client.HTTPConnection("127.0.0.1", 4040, timeout=min(remaining, 1.5))
    try:
        conn.request("POST", "/api/events", body, {
            "Content-Type": "application/json",
            "X-Claude-Notify-Timestamp": now,
            "X-Claude-Notify-Signature": "sha256=" + signature})
        if conn.getresponse().status not in (408, 429, 500, 502, 503, 504):
            break
    except (OSError, http.client.HTTPException):
        pass
    finally:
        conn.close()
    time.sleep(min(0.1 * 2 ** attempt, max(0, deadline - time.monotonic())))
' >/dev/null 2>&1
}

# Fetches startup context on the one lifecycle path where stdout is consumed
# by the coding agent. The extra request marker makes this signed body distinct
# from the asynchronous session_start event posted immediately afterwards.
fetch_startup_context() {
  local event_payload="$1"
  local secret="${CLAUDE_NOTIFY_WEBHOOK_SECRET:-}"
  local payload timestamp signature

  if [ -z "$event_payload" ] || [ -z "$secret" ]; then
    return 0
  fi

  payload="$(printf '%s' "$event_payload" | python3 -c '
import json, sys
payload = json.load(sys.stdin)
payload["_request"] = "startup_context"
print(json.dumps(payload, separators=(",", ":")))
' 2>/dev/null)"

  if [ -z "$payload" ]; then
    return 0
  fi

  timestamp="$(date +%s)"
  signature="$(python3 -c '
import hashlib, hmac, sys
secret = sys.argv[1].encode()
timestamp = sys.argv[2]
body = sys.argv[3]
message = f"{timestamp}./api/context.{body}".encode()
print(hmac.new(secret, message, hashlib.sha256).hexdigest())
' "$secret" "$timestamp" "$payload")"

  if [ -z "$signature" ]; then
    return 0
  fi

  curl -fsS -X POST http://localhost:4040/api/context \
    -H "Content-Type: application/json" \
    -H "X-Claude-Notify-Timestamp: $timestamp" \
    -H "X-Claude-Notify-Signature: sha256=$signature" \
    -d "$payload" \
    --connect-timeout 1 \
    --max-time 2 \
    2>/dev/null || true
}

# Claude can invoke hooks from wrapper processes, so PPID is not always the
# process directly attached to Terminal.app. Walk up the process tree until a
# real macOS terminal TTY is found. Headless `claude -p` jobs return "unknown"
# and must not be registered as interactive terminal sessions.
resolve_terminal_tty() {
  local pid="$PPID"
  local tty_dev parent_pid

  for _ in 1 2 3 4 5 6 7 8; do
    tty_dev="$(ps -o tty= -p "$pid" 2>/dev/null | tr -d ' ')"
    if [[ "$tty_dev" =~ ^ttys[0-9]+$ ]]; then
      printf '/dev/%s\n' "$tty_dev"
      return 0
    fi

    parent_pid="$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')"
    if ! [[ "$parent_pid" =~ ^[0-9]+$ ]] || [ "$parent_pid" -le 1 ]; then
      break
    fi
    pid="$parent_pid"
  done

  resolve_codex_tui_tty "$1"
}

# Codex (daemon_auto_start) runs the agent, and therefore its hooks, inside the
# app-server daemon, which has no terminal ancestor. Locate the interactive
# `codex` TUI attached to a Terminal TTY whose working directory matches the
# hook payload's cwd. Ambiguous (0 or 2+ matches) means "unknown" so a wrong
# terminal never receives keystrokes.
# ponytail: cwd match only; two Codex TUIs in the same directory stay unknown.
resolve_codex_tui_tty() {
  local cwd="$1" pid tty_dev proc_cwd found=""

  if [ "${CLAUDE_NOTIFY_ENGINE:-claude}" != "codex" ] || [ -z "$cwd" ]; then
    printf 'unknown\n'
    return 0
  fi

  for pid in $(pgrep -f 'bin/codex' 2>/dev/null); do
    tty_dev="$(ps -o tty= -p "$pid" 2>/dev/null | tr -d ' ')"
    [[ "$tty_dev" =~ ^ttys[0-9]+$ ]] || continue
    case "$(ps -o args= -p "$pid" 2>/dev/null)" in
      *" exec "*|*" app-server"*|*" mcp"*|*" login"*) continue ;;
    esac
    proc_cwd="$(lsof -a -p "$pid" -d cwd -Fn 2>/dev/null | sed -n 's/^n//p')"
    [ "$proc_cwd" = "$cwd" ] || continue
    if [ -n "$found" ] && [ "$found" != "/dev/$tty_dev" ]; then
      printf 'unknown\n'
      return 0
    fi
    found="/dev/$tty_dev"
  done

  printf '%s\n' "${found:-unknown}"
}

# tmux pane id (e.g. %3) and server socket path, so the server can drive the
# session with `tmux send-keys` even while the screen is locked. Empty outside tmux.
tmux_pane_id() {
  printf '%s' "${TMUX_PANE:-}"
}

tmux_socket_path() {
  [ -n "${TMUX:-}" ] && printf '%s' "${TMUX%%,*}"
}

# cwd from the hook's stdin JSON, for resolve_terminal_tty's Codex fallback.
payload_cwd() {
  printf '%s' "$1" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("cwd",""))' 2>/dev/null
}
