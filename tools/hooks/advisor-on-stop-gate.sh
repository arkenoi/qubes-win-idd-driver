#!/bin/bash
# advisor-on-stop-gate.sh - Claude Code Stop hook.
#
# THE RULE (owner, 2026-11-28): «on any stop, ask advisor for second opinion.» On 2026-11-28 my own readiness gate
# blocked an ordered 04:00 launch at 04:45; I parked it as an owner question and made no advisor call from 03:45 to
# 09:47, when the first one told me the block was a false input of mine. A turn may end only after an advisor call
# that came after the last user-side message (the owner's, or a notification that started the turn).
#
# It reads the transcript - tool calls I made, not prose I wrote. STOP_HOOK_ACTIVE is NOT an exit here: that would let
# the second stop through with no advisor call. It cannot loop - the condition is one advisor call away.
_hook_json=$(cat 2>/dev/null || true)
_tp=$(printf '%s' "$_hook_json" | sed -n 's/.*"transcript_path"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
[ -n "$_tp" ] && [ -r "$_tp" ] || exit 0
_seen=$(python3 -I - "$_tp" <<'PYADV'
import json, sys
called = False
for line in open(sys.argv[1], encoding='utf-8', errors='replace'):
    try: rec = json.loads(line)
    except Exception: continue
    content = (rec.get('message') or {}).get('content')
    if rec.get('type') == 'user' and not rec.get('isMeta'):
        if isinstance(content, str) or any(isinstance(c, dict) and c.get('type') == 'text' for c in content or []):
            called = False
    elif rec.get('type') == 'assistant':
        if any(isinstance(c, dict) and c.get('name') == 'advisor' for c in content or []):
            called = True
print('yes' if called else 'no')
PYADV
)
[ "$_seen" = no ] || exit 0
echo "BLOCKED by tools/hooks/advisor-on-stop-gate.sh: no advisor call since the last message. Owner 2026-11-28: «on any stop, ask advisor for second opinion.» Call advisor now, act on what it says, then stop." >&2
exit 2
