#!/bin/bash
# permission-night-gate.sh - Claude Code hook for PreToolUse (matcher "Bash") and PermissionRequest
# (matcher "*"). Between 01:00 and 06:00 local (ask-operator-gate.sh's night) nobody is at the keyboard.
# In that window:
#   PreToolUse: a Bash command that is routine rig work (below) gets "allow"; any other command gets no
#     decision here and takes the normal path. A deny or exit 2 from any other hook, and the settings
#     deny and ask rules, still win over it.
#   PermissionRequest: no dialog is left waiting. Routine rig work is allowed; anything else is DENIED
#     with the reason, which reaches Claude at once so the call can be rewritten.
# Outside the window it decides nothing. Every night decision is one line in scratchpad/permission-night.log.
#
# A chained Bash command with a command substitution is matched against the ask rules as ONE string:
# `git push ...; X=$(...); gh workflow run ... -f x` matches the force-push rule "git push * -f*".
#
# Routine = every segment of the command is one of:
#   qvm-kill/-shutdown/-pause/-unpause on a qube that is not a sealed golden (mgmt/goldens/<name>.json);
#     never --all/-a, --exclude, --wait; dom0 policy admits these calls only for the rig's tagged qubes;
#   source mgmt/harness/shutdown-lib.sh, qwt_shutdown <vm> [s]; kill -TERM|-0 <pid>... (never 0 or 1);
#   rm of explicit absolute paths under ~/qwt-accept, ~/qwt-quick-upgrade, ~/tmp, /tmp/claude-1000 or
#     a scratchpad - never the directory itself, a glob, or ..;
#   mgmt/harness/rig-cleanup.sh, the one way a qube is removed for space: it derives the protected set
#     (goldens, entry fixtures, templates, running guests), which a name check here cannot. Its --go
#     only with --keep: it does not read the rig lock, so a live campaign's checkpoints and subjects,
#     Halted between cells, are on its leftover list;
#   tools/qtest shot|state|ps|kill on a non-golden; timeout <duration> <one of these>; and the read-only qvm-check,
#     qvm-ls, cd, echo, printf, date, true, sleep, head, tail, wc, grep, cut, tr, cat, ls, df, du, stat.
# No $ (but $?), no command substitution, heredoc or redirection except to /dev/null and 2>&1;
# sys-net and sys-firewall are never routine.
set -u
ROOT="${CLAUDE_PROJECT_DIR:-/home/user/qubes-win-idd-driver}"
in=$(cat)
h=$(date +%-H)
{ [ "$h" -ge 1 ] && [ "$h" -lt 6 ]; } || exit 0

ev=$(jq -r '.hook_event_name // ""' <<<"$in" 2>/dev/null)
tool=$(jq -r '.tool_name // ""' <<<"$in" 2>/dev/null)
cmd=$(jq -r '.tool_input.command // ""' <<<"$in" 2>/dev/null)

pn_golden(){ [ -e "$ROOT/mgmt/goldens/$1.json" ]; }

pn_routine(){   # <one command segment> - 0 when it is routine rig work
  local -a w; local a i p
  read -ra w <<<"$1"
  [ "${#w[@]}" -gt 0 ] || return 0
  for i in "${!w[@]}"; do w[$i]=${w[$i]//[\"\']/}; done
  case ${w[0]} in
    timeout)
      i=1
      while :; do
        case ${w[$i]:-} in
          -k|-s|--kill-after|--signal) i=$((i+2)) ;;
          --foreground|--preserve-status|-v|--verbose|-k?*|-s?*|--kill-after=*|--signal=*) i=$((i+1)) ;;
          *) break ;;
        esac
      done
      case ${w[$i]:-} in [0-9]*) ;; *) return 1 ;; esac
      [ $((i+1)) -lt "${#w[@]}" ] || return 1
      pn_routine "${w[*]:$((i+1))}"; return ;;
    QTEST_VM=*)
      pn_golden "${w[0]#QTEST_VM=}" && return 1
      case ${w[1]:-} in tools/qtest|./tools/qtest|*/tools/qtest) ;; *) return 1 ;; esac
      case ${w[2]:-} in shot|state|ps|kill) ;; *) return 1 ;; esac ;;
    tools/qtest|./tools/qtest|*/tools/qtest)
      case ${w[1]:-} in shot|state|ps|kill) ;; *) return 1 ;; esac ;;
    qvm-kill|qvm-shutdown|qvm-pause|qvm-unpause)
      for a in "${w[@]:1}"; do
        case $a in --all|-a|--wait|--exclude*) return 1 ;; -*) ;; *) pn_golden "$a" && return 1 ;; esac
      done ;;
    qvm-check|qvm-ls|cd|echo|printf|date|true|sleep|head|tail|wc|grep|cut|tr|cat|ls|df|du|stat) ;;
    source|.) case ${w[1]:-} in mgmt/harness/shutdown-lib.sh|*/mgmt/harness/shutdown-lib.sh) ;; *) return 1 ;; esac ;;
    qwt_shutdown) [ -n "${w[1]:-}" ] || return 1; pn_golden "${w[1]}" && return 1 ;;
    kill)
      for a in "${w[@]:1}"; do case $a in -TERM|-15|-SIGTERM|-0) ;; 0|1|*[!0-9]*|'') return 1 ;; esac; done ;;
    rm)
      p=0
      for a in "${w[@]:1}"; do
        case $a in
          -r|-f|-R|-rf|-fr|-Rf|-fR|-v|--) ;;
          *..*|*'*'*|*'?'*|*'['*) return 1 ;;
          /home/user/qwt-accept/[A-Za-z0-9_-]*|/home/user/qwt-quick-upgrade/[A-Za-z0-9_-]*|/home/user/tmp/[A-Za-z0-9_-]*) p=1 ;;
          /tmp/claude-1000/[A-Za-z0-9_-]*|/home/user/qubes-win-idd-driver/scratchpad/[A-Za-z0-9_-]*|/home/user/wt-*/scratchpad/[A-Za-z0-9_-]*) p=1 ;;
          *) return 1 ;;
        esac
      done
      [ "$p" = 1 ] || return 1 ;;
    mgmt/harness/rig-cleanup.sh|./mgmt/harness/rig-cleanup.sh|*/mgmt/harness/rig-cleanup.sh)
      case " ${w[*]:1} " in *" --go "*) case " ${w[*]:1} " in *" --keep "*) ;; *) return 1 ;; esac ;; esac ;;
    *) return 1 ;;
  esac
  return 0
}

routine=0
if [ "$tool" = Bash ] && [ -n "$cmd" ]; then
  c=$cmd
  c=${c//2>&1/ }; c=${c//&>\/dev\/null/ }; c=${c//2>\/dev\/null/ }; c=${c//>\/dev\/null/ }; c=${c//\$\?/ }
  case $c in
    *'`'*|*'$'*|*'<'*|*'>'*|*sys-net*|*sys-firewall*) ;;
    *)
      routine=1
      while IFS= read -r seg; do
        pn_routine "$seg" || { routine=0; break; }
      done < <(printf '%s\n' "$c" | sed -E 's/(\|\||&&|;|\||&)/\n/g')
      ;;
  esac
fi

stamp=$(date -u +%FT%TZ)
short=$(printf '%s' "$cmd" | tr '\n' ' ' | cut -c1-300)
if [ "$ev" = PreToolUse ]; then
  [ "$routine" = 1 ] || exit 0
  printf '%s %s %s %s\n' "$stamp" pre-allow "$tool" "$short" >>"$ROOT/scratchpad/permission-night.log" 2>/dev/null
  printf '%s\n' '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"allow","permissionDecisionReason":"NIGHT (01:00-06:00 local): routine rig work, allowed by tools/hooks/permission-night-gate.sh"}}'
  exit 0
fi
if [ "$routine" = 1 ]; then
  printf '%s %s %s %s\n' "$stamp" allow "$tool" "$short" >>"$ROOT/scratchpad/permission-night.log" 2>/dev/null
  printf '%s\n' '{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow"}}}'
else
  printf '%s %s %s %s\n' "$stamp" deny "$tool" "$short" >>"$ROOT/scratchpad/permission-night.log" 2>/dev/null
  # A REFUSAL IS NEVER A STOP. Owner 2026-12-18, after a night parked on a refused curl while `Bash(curl *)` (no body, no
  # POST/PUT) was allowed all along: «EVERY. FUCKING. NIGHT. YOU FIND ANOTHER FUCKING CREATIVE EXCUSES». This message
  # used to end "Anything else waits for the morning" - an instruction to stop. It now names the rules that DO allow the
  # refused program, so the next attempt is the allowed form, never a command handed to the owner.
  prog=$(printf '%s' "$cmd" | sed -E 's/^[[:space:]]*(timeout[[:space:]]+[0-9]+[smh]?[[:space:]]+)?//; s/[[:space:]].*//; s|.*/||')
  rules=$(for f in "$HOME/.claude/settings.json" "$ROOT/.claude/settings.json" "$ROOT/.claude/settings.local.json"; do
            [ -r "$f" ] && jq -r --arg p "Bash($prog" '(.permissions.allow[]? | select(startswith($p)) | "allow " + .),
              (.permissions.ask[]? | select(startswith($p)) | "ask " + .)' "$f" 2>/dev/null; done | sort -u | head -20 | tr '\n' ';')
  tail=" THIS REFUSAL IS NEVER A REASON TO STOP OR TO HAND THE COMMAND TO THE OWNER (owner 2026-12-18): do it in a form the rules allow, or with another tool. Rules for ${prog:-this program}: ${rules:-none - use another program or tool}. Only a dom0/sudo/qrexec-policy act is the owner's."
  printf '%s\n' '{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"deny","message":"NIGHT (01:00-06:00 local): nobody is at the keyboard, so this permission dialog was denied instead of left waiting until morning. A chained command with $(...) is matched against the ask rules as one string (a later -f reads as git push -f): split it into single commands, which the permission rules already allow. Routine rig work is allowed when every part of the command is one: qvm-kill/-shutdown (no --wait)/-pause/-unpause on a non-golden testbed qube, qwt_shutdown, kill -TERM <pid>, rm of explicit absolute paths under ~/qwt-accept, ~/qwt-quick-upgrade, ~/tmp, /tmp/claude-1000 or a scratchpad (no glob), mgmt/harness/rig-cleanup.sh (the only way to remove a qube for space; --go only with a --keep that names every checkpoint and subject of a live campaign), tools/qtest shot/state/ps/kill, optionally behind timeout <s>."}}}' | jq -c --arg t "$tail" '.hookSpecificOutput.decision.message += $t'
fi
exit 0
