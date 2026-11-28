#!/usr/bin/env bash
# bridge-end-proof.sh - do a SIGN-OUT and a GUEST SHUTDOWN end the notification bridge without an ERROR?
#
#   mgmt/harness/bridge-end-proof.sh <release-iso> <subject> <os>
#       e.g. <iso> win11r-bend win11r: subject is a churn guest quick-upgrade.sh recreates from <os>-qwt
#   env: BEP_OUT=<dir> evidence root (default $HOME/qwt-bridge-end/<UTC>)
#
# WHY THIS SHAPE. The bridge-end series (agent f9b403b, notifhost 522f507d) makes every bridge end that cannot
# forward one agent ERROR and a shutdown (owner 2026-11-28: «if bridge cannot forward, it shold emit an error and
# shut down, then we go for normal guest toasts indeed»). Two ordinary ends must stay QUIET: a sign-out and a
# guest shutdown. Both end the bridge WHILE the guest goes down, so the lines that grade them are written DURING
# the end - a sweep taken before the shutdown cannot see them, and one taken over qrexec afterwards has no guest
# to ask. So the logs are read AFTER EACH HALT, on the host, from the log volume quick-upgrade.sh bound LogDir to
# (LogSafeFlush=1, mgmt/harness/logvol-bind.ps1), and each end is scoped by BYTES: the guest's own LogDir file
# sizes read just before the action, never a guest timestamp.
#
#   1. quick-upgrade.sh <iso> <subject> <os>: the package under test, verified; LogDir on the log volume.
#   2. SIGN-OUT: wait for the bridge the agent adopted ("NOTIFBRIDGE ready (pid P"), record the sizes, `logoff`
#      the session that bridge runs in, wait for pid P to go, then shut the guest down with no session.
#      Halted -> pull the volume -> grade the window.
#   3. SHUTDOWN: start it again, wait for the session and a newly adopted bridge, record the sizes, shut down
#      with the session live. Halted -> pull -> grade.
#   4. The offline sweep (tools/log-sweep.py analyze, collect-failure.sh's invocation) over the last pull.
#
# GRADE, per window (agent gui-agent*.log and bridge.log past the recorded sizes; a file new since then whole):
#   FAIL        any agent line declared E that names QGANOTIF or NOTIFBRIDGE, or any bridge.log [ERROR] line -
#               each is printed. An ordinary end must not say "cannot forward".
#   INCOMPLETE  no agent line names the bridge pid P (the end was not observed, so nothing about it is proved),
#               the volume path is missing, a log file the guest listed is missing from the pull or shorter than
#               it was before the action, no bridge.log is there at all, or (sign-out) pid P was still running
#               180 s after the logoff. Missing data is never a pass.
#   PASS        P's end observed, no such ERROR.
# Exit: 0 both windows PASS and the sweep clean; 1 a FAIL or sweep findings (and only a measured upgrade FAIL or a
# guest that ignored its shutdown, rc 1 of either); 4 INCOMPLETE, including their rc 2-4 (the rig's or unknown);
# 2 usage / lock / a subject that is already up at the start (refused untouched).
# A run that reaches its last pull leaves the subject HALTED (it forwards nothing to dom0 from there). A FAIL or
# INCOMPLETE before that - a failed upgrade, a guest that would not halt, missing data - leaves it RUNNING as
# evidence, said in a [WARN] line. Either way LogDir still names the volume: it is a churn guest, recreated by the
# next quick-upgrade run, and is not reused for anything else.
#
# Evidence: $BEP_OUT (outside the repo; internal never enters it).
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"; cd "$ROOT" || exit 2

ISO="${1:?usage: bridge-end-proof.sh <release-iso> <subject> <os>}"
SUBJ="${2:?usage: bridge-end-proof.sh <release-iso> <subject> <os> - name the churn guest; there is no default target}"
OS="${3:?usage: bridge-end-proof.sh <release-iso> <subject> <os> - name the OS family (its golden is <os>-qwt)}"
[ -f "$ISO" ] || { echo "FAIL  no release ISO at '$ISO'" >&2; exit 2; }
OUT="${BEP_OUT:-$HOME/qwt-bridge-end/$(date -u +%m%d-%H%M%S)}"; mkdir -p "$OUT" || exit 2
R="$OUT/results.log"; : > "$R"
log(){ echo "$(date -u +%T)Z bep[$SUBJ]: $*" | tee -a "$R" >&2; }   # stderr: $(...) captures only a pid or a verdict

source mgmt/harness/shutdown-lib.sh
source mgmt/harness/vmlock.sh; vm_lock "$SUBJ" || { echo "FAIL  the rig lock for $SUBJ is held by a live job" >&2; exit 2; }
source mgmt/harness/logvol-lib.sh
source mgmt/harness/e2e-wait.sh   # w_session, w_screen, w_state
# A SUBJECT THAT IS UP IS A PREVIOUS RUN'S SPECIMEN (left running as evidence, below): quick-upgrade.sh would qvm-kill
# it as a leftover, and every qvm-kill needs the owner. Refused before anything touches it; absent or Halted is fine.
st0=$(w_state "$SUBJ")
case "$st0" in
  ''|Halted) ;;
  *) echo "REFUSED  $SUBJ is $st0 - a previous run's specimen? Read it, then shut it down with qwt_shutdown (quick-upgrade.sh would qvm-kill it)" >&2; exit 2 ;;
esac
# A FAILED OR INCOMPLETE RUN LEAVES THE SUBJECT RUNNING AS EVIDENCE (quick-upgrade.sh's rule, H3.5): its state
# is what a reader needs, and a shutdown would rewrite it. The subject is shut down here only on a PASS or once the
# last pull is in (COLLECTED=1) - politely, never a kill (a kill needs the owner). A signal is never a pass: it
# exits 4 (INCOMPLETE), not the last command's 0.
COLLECTED=0
_teardown(){ local rc=${1:-$?}; trap - EXIT INT TERM
  if [ "$(w_state "$SUBJ")" = Running ]; then
    if [ "$rc" = 0 ] || [ "$COLLECTED" = 1 ]; then
      log "stopping the subject on exit (qwt_shutdown: it asks and polls, it never kills)"
      qwt_shutdown "$SUBJ" 900 >/dev/null 2>&1
    else
      log "[WARN] $SUBJ LEFT RUNNING as evidence (exit $rc) - it may still forward toasts to dom0; shut it down with qwt_shutdown once read"
    fi
  fi
  exit "$rc"; }
trap _teardown EXIT
trap '_teardown 4' INT TERM

q(){ QTEST_VM="$SUBJ" timeout -k 5 "${QT_T:-90}" ./tools/qtest "$@" 2>/dev/null | tr -d '\r'; }
LDKEY="HKLM:\\SOFTWARE\\Invisible Things Lab\\Qubes Tools"

bep_sizes(){ # $1=file <- LD|<LogDir> and SZ|<name>|<bytes> for every *.log in LogDir, as the guest sees them now
  q ps "\$d=(Get-ItemProperty -LiteralPath '$LDKEY').LogDir; 'LD|'+\$d; Get-ChildItem -LiteralPath \$d -File -Filter *.log | ForEach-Object { 'SZ|'+\$_.Name+'|'+\$_.Length }; 'END|ok'" > "$1"
  grep -q '^END|ok' "$1" && grep -q '^LD|.' "$1"
}

bep_ready(){ # $1=deadline_s $2=pid to skip (the previous bridge) -> echoes the adopted, running bridge pid; rc 1 halted, 2 deadline
  local d=$((SECONDS+$1)) o p
  while [ $SECONDS -lt $d ]; do
    [ "$(w_state "$SUBJ")" = Halted ] && { log "  ready wait: the guest is Halted"; return 1; }
    o=$(q ps "\$d=(Get-ItemProperty -LiteralPath '$LDKEY').LogDir; \$f=Get-ChildItem -LiteralPath \$d -File -Filter 'gui-agent*.log' | Sort-Object LastWriteTime | Select-Object -Last 1; if (\$f) { \$m=Select-String -LiteralPath \$f.FullName -Pattern 'NOTIFBRIDGE ready \(pid (\d+)' | Select-Object -Last 1; if (\$m) { 'RDY|'+\$m.Matches[0].Groups[1].Value } }; Get-Process -Name notifhost -EA SilentlyContinue | ForEach-Object { 'NH|'+\$_.Id+'|'+\$_.SessionId }; 'END|ok'")
    p=$(printf '%s\n' "$o" | sed -n 's/^RDY|\([0-9]*\)$/\1/p' | tail -1)
    if [ -n "$p" ] && [ "$p" != "${2:-}" ] && printf '%s\n' "$o" | grep -q "^NH|$p|"; then
      log "  ready wait: the agent adopted bridge pid $p and it is running (session $(printf '%s\n' "$o" | sed -n "s/^NH|$p|//p"))"
      echo "$p"; return 0
    fi
    sleep 10
  done
  log "  ready wait: DEADLINE ${1}s - no adopted, running bridge"; return 2
}

bep_gone(){ # $1=pid $2=deadline_s -> rc 0 gone, 1 halted, 2 deadline (the pid still runs)
  local d=$((SECONDS+$2)) o
  while [ $SECONDS -lt $d ]; do
    [ "$(w_state "$SUBJ")" = Halted ] && { log "  gone wait: the guest is Halted"; return 1; }
    o=$(q ps "if (Get-Process -Id $1 -EA SilentlyContinue) { 'P|ALIVE' } else { 'P|GONE' }; 'END|ok'")
    printf '%s\n' "$o" | grep -q '^P|GONE' && { log "  gone wait: bridge pid $1 has exited"; return 0; }
    sleep 5
  done
  log "  gone wait: DEADLINE ${2}s - bridge pid $1 still runs"; return 2
}

bep_halted(){ # $1=n $2=qwt_shutdown rc $3=its output $4=when -> 0 halted; else logs, returns the exit (1 measured, 4 not)
  [ "$2" = 0 ] && return 0
  local why; why=$(tail -1 "$3" | cut -c1-160)
  # Only rc 1 is measured: the same session ignored the request. 2 (it rebooted meanwhile), 3 (unknown) and 4 (the rig
  # could not be read) say nothing about this product's end: INCOMPLETE, never a FAIL.
  if [ "$2" = 1 ]; then log "FAIL the guest did not halt $4 (shutdown $1, qwt_shutdown rc=1: $why) - left as evidence"; return 1; fi
  log "INCOMPLETE the halt $4 was not measured (shutdown $1, qwt_shutdown rc=$2: $why) - left as evidence"; return 4
}

bep_window(){ # $1=pull dir $2=sizes file $3=basename regex -> the bytes each matching file gained since the sizes
  local ld rel dir f n off
  ld=$(sed -n 's/^LD|//p' "$2" | head -1)
  rel=$(printf '%s' "$ld" | sed 's/^[A-Za-z]://; s#\\#/#g; s#^/##')
  dir="$1/files/$rel"
  [ -d "$dir" ] || { echo "BEP-MISSING the volume holds no $rel" >&2; return 1; }
  # A WINDOW NOT FULLY ON THE HOST IS NOT A CLEAN WINDOW. logvol_pull keeps a partial copy and returns 0, and a file
  # shorter than its recorded size yields an empty tail: each file the guest listed before the action, and at least
  # one file at all, must be in the pull at no less than that size - or the window is unreadable (INCOMPLETE).
  local listed=0 seen=0 sz
  while IFS='|' read -r tag n off; do
    [ "$tag" = SZ ] || continue
    printf '%s' "$n" | grep -qE "$3" || continue
    listed=$((listed+1))
    [ -f "$dir/$n" ] || { echo "BEP-MISSING $n was $off bytes before the action and is not in the pull" >&2; return 1; }
    sz=$(stat -c %s "$dir/$n")
    [ "$sz" -ge "$off" ] || { echo "BEP-SHORT $n is $sz bytes in the pull, $off before the action (a partial copy, or rotated)" >&2; return 1; }
  done < "$2"
  for f in "$dir"/*; do
    n=$(basename "$f"); printf '%s' "$n" | grep -qE "$3" || continue
    seen=$((seen+1))
    off=$(awk -F'|' -v n="$n" '$1=="SZ" && $2==n {print $3}' "$2" | head -1)
    tail -c +$(( ${off:-0} + 1 )) "$f"
  done
  [ "$seen" -gt 0 ] || { echo "BEP-MISSING no file matching $3 in the pull ($listed listed before the action)" >&2; return 1; }
}

bep_grade(){ # $1=label $2=pull dir $3=sizes file $4=bridge pid -> PASS | FAIL | INCOMPLETE on stdout
  local a="$OUT/$1-agent.txt" b="$OUT/$1-bridge.txt" ea eb wit
  bep_window "$2" "$3" '^gui-agent.*\.log$' > "$a" 2>>"$R" || { log "  $1: INCOMPLETE - the agent log window could not be read"; echo INCOMPLETE; return; }
  bep_window "$2" "$3" '^bridge\.log$' > "$b" 2>>"$R" || { log "  $1: INCOMPLETE - the bridge log window could not be read"; echo INCOMPLETE; return; }
  ea=$(tr -d '\r' < "$a" | grep -aE '^\[[0-9.]+-[0-9]+(:[0-9]+)?-E\]' | grep -aE 'QGANOTIF|NOTIFBRIDGE')
  eb=$(tr -d '\r' < "$b" | grep -aF '[ERROR]')
  wit=$(tr -d '\r' < "$a" | grep -aE "pid $4([^0-9]|$)")
  log "  $1: agent window $(wc -l < "$a") line(s), bridge window $(wc -l < "$b") line(s); lines naming pid $4: $(printf '%s' "$wit" | grep -c .)"
  printf '%s\n' "$wit" | grep . | cut -c1-220 | sed 's/^/      > /' | tee -a "$R" >&2
  if [ -n "$ea$eb" ]; then
    log "  $1: FAIL - an ordinary end logged a bridge ERROR:"
    printf '%s\n%s\n' "$ea" "$eb" | grep . | cut -c1-240 | sed 's/^/      ! /' | tee -a "$R" >&2
    echo FAIL; return
  fi
  [ -n "$wit" ] || { log "  $1: INCOMPLETE - no agent line names bridge pid $4, so its end was not observed"; echo INCOMPLETE; return; }
  echo PASS
}

# ---- 1. the package under test ------------------------------------------------------------------------------
log "start iso=$(sha256sum "$ISO" | cut -c1-12) os=$OS out=$OUT"
QU_OUT="$OUT/qu" mgmt/harness/quick-upgrade.sh "$ISO" "$SUBJ" "$OS" > "$OUT/upgrade.out" 2>&1; qu=$?
if [ "$qu" != 0 ]; then
  # Only its rc 1 is a measured FAIL of the package. 2 (a deadline, the log volume not attached or bound) and 3 (refused:
  # no golden, another guest up) are the rig's, and say nothing about the product: INCOMPLETE.
  why=$(grep -aE '^(FAIL|TERMINAL|DEADLINE|REFUSED)' "$OUT/upgrade.out" | tail -1 | cut -c1-200)
  if [ "$qu" = 1 ]; then log "FAIL the upgrade did not verify (rc 1): $why - nothing is graded on it"; exit 1; fi
  log "INCOMPLETE the upgrade did not run to a verdict (rc $qu, the rig's): $why - nothing is graded on it"; exit 4
fi
log "upgraded and verified; LogDir is on the log volume"
LOGVOL_IMG=$(logvol_image "$SUBJ")

# ---- 2. SIGN-OUT, then a shutdown with no session -----------------------------------------------------------
P1=$(bep_ready 300 "") || { log "INCOMPLETE no adopted bridge to end"; exit 4; }
bep_sizes "$OUT/sizes-logoff.txt" || { log "INCOMPLETE the LogDir sizes could not be read before the sign-out"; exit 4; }
SID=$(q ps "(Get-Process -Id $P1).SessionId" | grep -oE '^[0-9]+' | head -1)
[ -n "$SID" ] || { log "INCOMPLETE the session of bridge pid $P1 could not be read"; exit 4; }
log "pre-sign-out screen: $(w_screen "$SUBJ" pre-logoff "$OUT")"
log "SIGN-OUT: logoff $SID (bridge pid $P1 runs there)"
q run "logoff $SID" > "$OUT/logoff.out"; LOGOFF_RC=$?
log "  logoff: exit code $LOGOFF_RC, output: $(tr '\n' ' ' < "$OUT/logoff.out" | cut -c1-160)"
bep_gone "$P1" 180; GONE1=$?
log "post-sign-out screen: $(w_screen "$SUBJ" post-logoff "$OUT")"
qwt_shutdown "$SUBJ" 900 > "$OUT/shutdown-1.out" 2>&1; s=$?
bep_halted 1 "$s" "$OUT/shutdown-1.out" "after the sign-out" || exit $?
logvol_pull "$LOGVOL_IMG" "$OUT/pull-logoff" >> "$OUT/pull.out" 2>&1 || { log "INCOMPLETE the volume could not be read after the halt"; exit 4; }
V_LOGOFF=$(bep_grade logoff "$OUT/pull-logoff" "$OUT/sizes-logoff.txt" "$P1")
# A SIGN-OUT THAT DID NOT END THE BRIDGE PROVES NOTHING ABOUT A SIGN-OUT: the window then runs on to the halt, so the end
# it grades is the shutdown's. Not a PASS; a FAIL stands (its ERROR lines are printed above), the rest is INCOMPLETE.
if [ "$GONE1" != 0 ] && [ "$V_LOGOFF" != FAIL ]; then
  log "  logoff: INCOMPLETE - the sign-out did not end bridge pid $P1 ($([ "$GONE1" = 2 ] && echo "it still ran 180 s later" || echo "the guest halted first")); the window graded the shutdown's end"
  V_LOGOFF=INCOMPLETE
fi

# ---- 3. SHUTDOWN with the session live -----------------------------------------------------------------------
qvm-start "$SUBJ" > "$OUT/start-2.out" 2>&1
w_session "$SUBJ" 900 boot2 "$OUT" log; s=$?
[ "$s" = 0 ] || { log "INCOMPLETE no session after the restart (w_session rc=$s)"; exit 4; }
P2=$(bep_ready 300 "$P1") || { log "INCOMPLETE no adopted bridge after the restart"; exit 4; }
bep_sizes "$OUT/sizes-shutdown.txt" || { log "INCOMPLETE the LogDir sizes could not be read before the shutdown"; exit 4; }
log "pre-shutdown screen: $(w_screen "$SUBJ" pre-shutdown "$OUT")"
log "SHUTDOWN with the session live (bridge pid $P2)"
qwt_shutdown "$SUBJ" 900 > "$OUT/shutdown-2.out" 2>&1; s=$?
bep_halted 2 "$s" "$OUT/shutdown-2.out" "with the session live" || exit $?
logvol_pull "$LOGVOL_IMG" "$OUT/pull-shutdown" >> "$OUT/pull.out" 2>&1 || { log "INCOMPLETE the volume could not be read after the halt"; exit 4; }
COLLECTED=1   # the last pull is in: from here the exit trap may shut the subject down whatever the verdict
V_SHUT=$(bep_grade shutdown "$OUT/pull-shutdown" "$OUT/sizes-shutdown.txt" "$P2")

# ---- 4. the error log, read from the halted guest's volume ----------------------------------------------------
mkdir -p "$OUT/sweep-offline"
python3 tools/log-sweep.py analyze "$OUT/pull-shutdown/files" --baseline "${LOGSWEEP_BASELINE:-mgmt/harness/log-sweep-baseline.json}" \
    --out "$OUT/sweep-offline/report.json" --summary "$OUT/sweep-offline/summary.txt" --label "$SUBJ-logvol" \
    --workdir "$OUT/sweep-offline/work" > "$OUT/sweep-offline/analyze.out" 2>&1; SW=$?
SWS=$(python3 -c "import json,sys; print(json.load(open(sys.argv[1])).get('status',''))" "$OUT/sweep-offline/report.json" 2>/dev/null)
[ -n "$SWS" ] || { SWS="no-report"; SW=4; }
log "offline sweep of the volume: rc=$SW status=$SWS ($OUT/sweep-offline/summary.txt)"

log "RESULT sign-out=$V_LOGOFF shutdown=$V_SHUT sweep=$SWS"
case "$V_LOGOFF $V_SHUT" in
  *FAIL*) exit 1 ;;
  *INCOMPLETE*) exit 4 ;;
esac
case "$SW" in 0) exit 0 ;; 1) exit 1 ;; *) exit 4 ;; esac
