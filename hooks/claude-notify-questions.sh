#!/usr/bin/env bash
# Only answer interactive AskUserQuestion requests. Silence leaves Claude's UI in control.
source "$(dirname "$0")/claude-notify-common.sh"
input=$(cat)
[ -n "${CLAUDE_NOTIFY_WEBHOOK_SECRET:-}" ] || exit 0
[ "$(resolve_terminal_tty "")" != unknown ] || exit 0
printf '%s' "$input" | python3 -c '
import hashlib, hmac, http.client, json, os, sys, time
d = json.load(sys.stdin)
if d.get("hook_event_name") != "PermissionRequest" or d.get("tool_name") != "AskUserQuestion":
    sys.exit()
tool = d["tool_input"]
body = json.dumps({"session_id": d["session_id"], "questions": tool["questions"]}).encode()
ts = str(int(time.time()))
sig = hmac.new(os.environ["CLAUDE_NOTIFY_WEBHOOK_SECRET"].encode(),
               ts.encode() + b"./api/questions." + body, hashlib.sha256).hexdigest()
conn = http.client.HTTPConnection("127.0.0.1", 4040, timeout=940)
conn.request("POST", "/api/questions", body, {"Content-Type": "application/json",
    "X-Claude-Notify-Timestamp": ts, "X-Claude-Notify-Signature": "sha256=" + sig})
response = conn.getresponse()
if response.status == 200:
    answers = json.load(response)
    if set(answers) == {q["question"] for q in tool["questions"]}:
        print(json.dumps({"hookSpecificOutput": {"hookEventName": "PermissionRequest",
            "decision": {"behavior": "allow", "updatedInput": dict(tool, answers=answers)}}}))
' 2>/dev/null
exit 0
