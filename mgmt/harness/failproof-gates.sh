#!/bin/bash
# FAIL-PROOF harness for the ShouldAcceptWindow SAFEGUARD CLAUSES, via FI_GATE_OFF.
#
# WHAT THIS REPLACES. SG2's proof (2026-08-31) removed the Mode-2 gate on a branch and built a
# second binary. That works, but it costs a CI round trip per clause with ~19 clauses left, and it
# leaves a sceptic room to ask whether the red came from the gate removal or from some other
# difference between two builds. `FiGateOff()` makes each clause a registry bit on ONE artifact,
# so both sides of every proof differ by exactly that value.
#
# THE SPECIFICITY CONTROL IS FREE HERE. P5 grades four cells in one pass, and each bit should move
# exactly ONE of them. So an armed run does not merely show "a red appeared" - it shows the red
# appeared in the targeted cell WHILE THE OTHER THREE STAYED GREEN. That is the property that
# makes a red attributable, and it is what convinced me SG2's diag build had not simply broken the
# agent generally. A bit that reddens more than its own cell is reported as NOT PROVEN: it means
# the bypass is broader than the clause it claims to bypass.
#
#   bits                     cell  check earned
#   MODE1|MODE2      0x3     SG4   or-fullscreen-never-mapped   (companion: SG2)
#   MODE2            0x2     SG2   borderless-fullscreen-gated  - ALREADY EARNED, not re-run
#   START|NOCARD     0x14    SG9   start-presented              - NOT proven here, by the owner's call (see the prove list)
#   FI_DROP_CAPTIONED 0x20   SG3   windowed-fullscreen-allowed
#
# Combinations, not single bits, because two of these properties are defended IN DEPTH - see the
# comment on prove(). FI_GATE_SHELLOVERLAY (0x8) and FI_DROP_SHELLSURFACE (0x40) are not here:
# their cells live in rnd-shell-surfaces.sh, which must be audited for the rule-16 query pattern
# before its verdicts are trusted.
#
#   mgmt/harness/failproof-gates.sh <vm> [outdir]
set -uo pipefail
cd /home/user/qubes-win-idd-driver
require_scripts(){ local m=""; for s in "$@"; do [ -f "$s" ] || m="$m $s"; done
  [ -z "$m" ] || { echo "FATAL: missing:$m" >&2; exit 2; }; }
require_scripts mgmt/harness/p5-run.sh

VM="${1:?usage: $0 <vm> [outdir]}"
source mgmt/harness/vmlock.sh; vm_lock "$VM"   # one harness per guest; see vmlock.sh
OUT="${2:-$HOME/qwt-accept/20260830-acceptance-4.3.16/FAILPROOF-gates-$VM}"
# A contaminated subject is refused BEFORE any work: this script's default output dir carries no
# run-id, so a second attempt would otherwise append to the first attempt's artefacts and be read
# back as one run. Pass a fresh outdir to run again.
declare -F attempt_dir >/dev/null 2>&1 || . "$(dirname "${BASH_SOURCE[0]}")/primitives.sh"
attempt_dir "$OUT" || exit 1

mkdir -p "$OUT"
QTEST_BIN="${QTEST_BIN:-./tools/qtest}"       # overridable ONLY so the degraded-guest paths are provable off-rig
P5_RUNNER="${P5_RUNNER:-mgmt/harness/p5-run.sh}"
q(){ QTEST_VM=$VM timeout -k 8 "${T:-300}" "$QTEST_BIN" "$@" 2>/dev/null; }
r(){ q run "$1" | tr -d '\r' | grep -avE '^(Microsoft Windows \[Version|\(c\) Microsoft|C:\\)'; }
psrun(){ local b; b=$(python3 -c "
import base64,sys; print(base64.b64encode(sys.stdin.read().encode('utf-16-le')).decode(), end='')" <<< "$1")
  r "cmd /c powershell -NoProfile -EncodedCommand $b"; }
log(){ echo "$(date -u +%H:%M:%S) gates[$VM]: $*" | tee -a "$OUT/failproof.log"; }
V="$OUT/verdicts.tsv"; EV=$(basename "$OUT"); rc=0
KEY='HKLM:\SOFTWARE\Invisible Things Lab\Qubes Tools\gui-agent'
source mgmt/harness/lifecycle-lib.sh   # agent_restart_ps / agent_restart_grade: the agent restarts through its service, proven by log turnover

# LIVENESS BOUND (2026-09-04). The prove cycles repeat arm + agent-restart, and that cycling can
# degrade the guest's qrexec/session (measured in the P5 preflight at 0x3 -> 0x14 -> 0x20: by
# 0x20 the guest stopped answering and the sequence stalled >12 min with no verdict until an
# external watchdog killed it). A guest that stops answering mid-sequence is a GRADED outcome -
# INVALID-INSTRUMENT, the failproof is not takeable this run - never a condition to out-wait:
# without this bound three 28-minute cycles would grind against a dead guest until the step
# timeout killed the run with NO verdicts.tsv at all (rule 14's worst shape). Nothing here
# weakens the responsive path: an ALIVE guest still runs every armed->RED->cleared->green flip.
alive(){ grep -qa LIVE <<< "$(T=30 q run 'cmd /c echo LIVE')"; }

guest_gone(){  # <context> <check-column> - one bounded clear attempt, the verdict row, and OUT (exit 3)
  log "guest gone - one bounded FaultGateOff=0 clear attempt, then the verdict"
  T=120 set_gate 0 >/dev/null 2>&1 || true   # 120: set_gate may now poll up to 45 s for the agent PID
  log "-> INVALID-INSTRUMENT: guest unresponsive during the fault-toggle sequence ($1)."
  log "   The repeated arm+agent-restart cycle degraded the session; a dead guest is a graded"
  log "   outcome, never a wait state. Failproof not takeable this run - the affected checks'"
  log "   PASS rows stay PASS-UNPROVEN (P5-7). The subject may be left with FaultGateOff armed"
  log "   and MUST be restored before it re-enters service."
  printf 'GATES\t%s\tINVALID-INSTRUMENT\tguest unresponsive during the fault-toggle sequence (arm+agent-restart degraded the session; %s); failproof not takeable this run\t%s\n' \
    "${2:-sequence}" "$1" "$EV" >> "$V"
  exit 3
}

require_alive(){  # <context> <check-column> - 3 bounded probes, then the graded exit
  local i; for i in 1 2 3; do
    alive && return 0
    log "  liveness probe $i/3: guest did not answer ($1)"
    sleep 5
  done
  guest_gone "$1" "${2:-sequence}"
}

# ---------------------------------------------------------------- the running binary must have the bits
# `gateoff=` in the startup banner exists only in a build carrying FiGateOff. An older fault build
# would silently ignore FaultGateOff and every armed run would come back green - which would look
# like "the gates all hold" and would in fact be "the bypass was never in force".
require_alive "at sequence entry, before the banner check" gates-entry
# p5 GRADES WINDOWS, so every restart in this script waits for the agent to be SERVING, not
# merely alive (lifecycle-lib.sh -> restart-gui-agent.ps1 -WaitServing). 0 is the default
# everywhere else; only a caller that needs windows pays for the wait.
export AGENT_RESTART_WAIT_SERVING="${AGENT_RESTART_WAIT_SERVING:-120}"
agent_restart_push || { log "FATAL: guest/restart-gui-agent.ps1 could not be pushed and proven on $VM - no agent restart is possible without it"; exit 2; }
log "=== confirm the RUNNING agent understands FI_GATE_OFF ==="
BAN=$(psrun '$d=(Get-ItemProperty "HKLM:\SOFTWARE\Invisible Things Lab\Qubes Tools\").LogDir
$f=Get-ChildItem $d -Filter gui-agent-*.log | Sort LastWriteTime -Desc | Select -First 1
$l=Get-Content $f.FullName | Select-String -SimpleMatch "QGAFAULT-INIT build" | Select -Last 1
$p=Get-Process gui-agent -EA SilentlyContinue
Write-Output ("BANNER " + $l.Line)
Write-Output ("RUNSHA " + (Get-FileHash $p.Path -Algorithm SHA256).Hash.ToLower())')
echo "$BAN" | grep -aE 'BANNER|RUNSHA' | cut -c1-200 | sed 's/^/  /' | tee -a "$OUT/failproof.log"
echo "$BAN" | grep -qa 'gateoff=' || {
  log "REFUSING: the running agent's QGAFAULT-INIT banner has no 'gateoff=' field, so this build"
  log "  predates FiGateOff. Every armed run would come back green for the wrong reason."
  exit 2; }
log "  gate-capable build CONFIRMED running"

# THE AGENT IS RESTARTED THROUGH THE SERVICE THAT OWNS IT, AND THE TURNOVER IS PROVEN (owner
# 2026-10-07; same shape as gate-preflight.sh's set_bits and failproof-faultinject.sh's
# restart_agent - all three call guest/restart-gui-agent.ps1 through mgmt/harness/lifecycle-lib.sh,
# do not let them drift). History: this used to be `Start-Service; Start-Sleep 25` (audit
# 2026-09-08: a timer, not a fact), then `Stop-Service; Get-Process gui-agent | Stop-Process -Force;
# Start-Service` with a poll for a pid not seen before. That kill BY NAME raced the watchdog's own
# relaunch of the agent it owns; the survivor was adopted and p5 graded cells under the PREVIOUS
# gate bits - which this file then excused with an "old one survived Stop-Process" INVALID branch
# instead of fixing. Now the helper stops the QubesGuiWatchdog service (since 2026-10-03 its stop
# ends the agent IT started, by handle), starts it, and proves a NEW INIT RECORD in the agent log
# (one file per module per day, so a restart produces no new FILE) with a live pid; a missing proof
# is RESTART INVALID-INSTRUMENT and set_gate_checked grades it. The
# registry write rides the same round trip, before the restart; the GATEOFF readback after it.
# Nothing is killed, nothing is found by name. The window-map witness is p5-run.sh's own control poll.
set_gate(){  # <hex-or-0>
  psrun "$(agent_restart_ps "New-Item -Path '$KEY' -Force | Out-Null
Set-ItemProperty -Path '$KEY' -Name FaultGateOff -Value $1 -Type DWord" \
    "Write-Output ('GATEOFF ' + (Get-ItemProperty '$KEY').FaultGateOff)")" \
    | grep -aE 'GATEOFF|SVCSTOP|OLDLOG|WDSTART|AGENTPID|OLDALIVE|NEWLOG|RESTART'
}

watchdog_failed(){  # <context> <check-column> - the watchdog is not Running after Start-Service:
                    # the toggle never restarted the agent, so p5 would grade a leftover state.
                    # INVALID-INSTRUMENT (exit 3), never a silent proceed.
  log "watchdog did not start - one bounded FaultGateOff=0 clear attempt, then the verdict"
  T=120 set_gate 0 >/dev/null 2>&1 || true
  log "-> INVALID-INSTRUMENT: QubesGuiWatchdog not Running after Start-Service ($1)."
  log "   The agent was never restarted under the requested bits, so any cell would grade a"
  log "   leftover state, not the bit. Failproof not takeable this run."
  printf 'GATES\t%s\tINVALID-INSTRUMENT\tQubesGuiWatchdog not Running after Start-Service (%s); failproof not takeable this run\t%s\n' \
    "${2:-sequence}" "$1" "$EV" >> "$V"
  exit 3
}

# The GATEOFF echo must ROUND-TRIP or the toggle is graded, never assumed. Called only at top
# level (never in a pipe/substitution) so guest_gone's exit actually terminates the script.
set_gate_checked(){  # <hex-or-0> <context> <check-column>
  local out; out=$(set_gate "$1")
  if ! echo "$out" | grep -qa GATEOFF; then
    log "  no GATEOFF echo from the guest ($2)"
    require_alive "$2" "$3"
    out=$(set_gate "$1")   # answered liveness - one bounded retry, then grade
    echo "$out" | grep -qa GATEOFF || \
      guest_gone "$2: guest answers liveness but the FaultGateOff write never round-trips" "$3"
  fi
  echo "$out" | sed 's/^/  /'
  echo "$out" | grep -qa 'WDSTART Running' || \
    watchdog_failed "$2: $(echo "$out" | grep -a WDSTART | head -1)" "$3"
  # THE SERVICE RESTART MUST HAVE PRODUCED A NEW AGENT - an init record written after the service
  # start, by a live pid, with the old agent gone (guest/restart-gui-agent.ps1 RESTART ok). Anything
  # less - no new init inside the bound, the old agent surviving the service stop, the service not reaching
  # Stopped - means FaultGateOff=$1 was never applied to a fresh process: p5 would grade cells the
  # toggle never reached and this script would report "armed went red / did not go red" for a
  # measurement of the old state. INVALID-INSTRUMENT, never an anomaly line and a guess.
  local why
  if ! why=$(agent_restart_grade "$out"); then
    log "-> INVALID-INSTRUMENT: the service restart did not produce a new agent ($2): $why"
    log "   FaultGateOff=$1 was never applied to a fresh process. Anything graded from here would"
    log "   describe the previous state."
    T=120 set_gate 0 >/dev/null 2>&1 || true   # bounded clear so the subject is not left armed
    printf 'GATES\t%s\tINVALID-INSTRUMENT\tthe service restart did not produce a new agent (%s: %s); the toggle never took\t%s\n' \
      "${3:-sequence}" "$2" "$why" "$EV" >> "$V"
    exit 3
  fi
  # ALIVE IS NOT SERVING, AND p5 GRADES WINDOWS. 'serving=awaiting' means the agent started and
  # dom0's gui-daemon has not attached, so it can map nothing - and p5 then writes an empty
  # verdicts.tsv, which p5() reports as NORESULT, which fails the SG4 baseline, which aborts the
  # run with "SG4 is not green at baseline, so no later red is attributable". MEASURED 2026-10-16 on
  # win11-nfy: the whole 89-minute suite aborted in 63 seconds and not one line named the cause.
  # The helper now waits for 'connected' (AGENT_RESTART_WAIT_SERVING, set at the top of this
  # script), so reaching here without it is a real, named instrument failure rather than a silence.
  local _sv
  _sv=$(echo "$out" | grep -aoE 'serving=[a-z-]+' | tail -1 | cut -d= -f2)
  if [ "${_sv:-none}" != connected ]; then
    log "-> INVALID-INSTRUMENT: the agent restarted but never reached serving=connected ($2): serving='${_sv:-none}'"
    log "   p5 grades WINDOWS, and an agent dom0's gui-daemon has not attached to maps none - its"
    log "   suite would write no verdicts and this run would abort on an empty baseline instead."
    echo "$out" | grep -a 'SERVINGWAIT' | sed 's/^/   /'
    T=120 set_gate 0 >/dev/null 2>&1 || true   # bounded clear so the subject is not left armed
    printf 'GATES\t%s\tINVALID-INSTRUMENT\tthe restarted agent never reached serving=connected (%s: serving=%s); p5 grades windows and would see none\t%s\n' \
      "${3:-sequence}" "$2" "${_sv:-none}" "$EV" >> "$V"
    exit 3
  fi
}

# P5 takes the same per-VM lock; QWT_VMLOCK_HELD is already exported, so it passes through.
p5(){  # <tag> -> "SG4=<v> SG3=<v> SG9=<v>" | NORESULT | PRECONDITION
  rm -rf "$OUT/$1"
  local prc=0
  bash "$P5_RUNNER" "$VM" "$OUT/$1" > "$OUT/$1.out" 2>&1 || prc=$?
  # p5's OWN rc was discarded here, and rc 2 is its code for "precondition not established, nothing
  # was run" - which arrived as an empty verdicts.tsv, became NORESULT, and was reported by the
  # baseline loop as "SG4 is not green at baseline": the cell blamed for a condition p5 had already
  # diagnosed BY NAME in $OUT/$1.out. An inherited failure still needs its own cause.
  [ "$prc" = 2 ] && { echo "PRECONDITION"; return; }
  local f="$OUT/$1/verdicts.tsv"
  [ -s "$f" ] || { echo "NORESULT"; return; }   # rule 14
  awk -F'\t' '{v[$1]=$3} END{printf "SG4=%s SG3=%s SG9=%s", v["SG4"], v["SG3"], v["SG9"]}' "$f"
}

# rule 14 refined: an empty suite is DATA only while the guest still answers. NORESULT from a
# guest that no longer answers liveness is the degraded-session case - grade it and stop.
noresult_check(){  # <suite-result> <context> <check-column>
  # PRECONDITION is p5 refusing to grade at all (its exit 2). It has already named the cause in its
  # own log, so this is an INSTRUMENT row carrying that fact - never a cell verdict, and never a
  # fall-through to "not green at baseline", which would describe the wrong thing entirely.
  if [ "$1" = PRECONDITION ]; then
    log "-> INVALID-INSTRUMENT: p5 refused to grade ($2): its precondition was not established."
    log "   p5 names the cause in $OUT/<tag>.out. Nothing was measured, so no cell has a verdict"
    log "   to read and no red or green from this run would be attributable to anything."
    T=120 set_gate 0 >/dev/null 2>&1 || true   # bounded clear so the subject is not left armed
    printf 'GATES\t%s\tINVALID-INSTRUMENT\tp5 refused to grade: its precondition was not established (%s); nothing was measured\t%s\n' \
      "${3:-sequence}" "$2" "$EV" >> "$V"
    exit 3
  fi
  [ "$1" = NORESULT ] || return 0
  alive && return 0
  guest_gone "$2: the p5 suite produced no verdicts and the guest no longer answers" "$3"
}
green(){ case "$1" in PASS|PASS-UNPROVEN) return 0;; *) return 1;; esac; }
field(){ echo "$1" | grep -ao "$2=[A-Za-z-]*" | cut -d= -f2; }

# ---------------------------------------------------------------- the cells must be able to GRADE
# SG4 and SG2 turn on the agent's two fullscreen deny lines, both LogDebug (main.c:9611, :9636), so
# at the shipped LogLevel 3 this suite measured nothing: on 2026-11-01 (win11-acc, agent pid 3716)
# both cells graded INVALID-VACUOUS, the baseline loop below refused to attribute anything, and SG3
# - whose product fix had ALREADY landed - was never reached. Held HERE, before the first
# set_gate_checked, because perf.c:341 reads the feature at Init and the value takes only at the
# agent's next start; that restart is the one set_gate_checked performs. Restored at EXIT by the
# helper, to exactly the value this subject had, so the guest does not leave the suite changed.
# CALLED AT TOP LEVEL, NEVER INSIDE $( ) OR A PIPELINE: both are subshells, so the EXIT trap and
# the saved previous value would be installed and then thrown away while the qvm-features WRITE
# still landed - the subject would keep service.gui-agent-debug=1 with nothing left to restore it.
log "=== DEBUG precondition: holding service.gui-agent-debug on $VM ==="
agent_debug_hold "$VM" || {
  log "REFUSING: could not hold service.gui-agent-debug on $VM. SG4's and SG2's discriminators are"
  log "  LogDebug, so every cell would grade INVALID-VACUOUS and no red here would mean anything."
  printf 'GATES\tgates-entry\tINVALID-INSTRUMENT\tcould not hold service.gui-agent-debug on the subject; SG4/SG2 discriminators are LogDebug and would never be written\t%s\n' \
    "$EV" >> "$V"
  exit 3; }
log "  service.gui-agent-debug: was '${_LC_DEBUG_WAS:-unset}', now '$(qvm-features "$VM" service.gui-agent-debug 2>/dev/null)'"

# ---------------------------------------------------------------- baseline, everything gated
log "=== BASELINE: FaultGateOff=0, all safeguards in force ==="
set_gate_checked 0 "clearing the gate for baseline" baseline
BASE=$(p5 baseline)
log "  baseline: $BASE"
noresult_check "$BASE" "baseline" baseline
for c in SG4 SG3 SG9; do   # SG2 retired with service.gui-fullscreen (p5-run.sh P5-4)
  green "$(field "$BASE" $c)" || { log "ABORTING: $c is not green at baseline, so no later red is attributable."
    printf 'GATES\tbaseline\tINVALID-INSTRUMENT\t%s not green at baseline: %s\t%s\n' "$c" "$BASE" "$EV" >> "$V"; exit 1; }
done
log "  all three cells green with every safeguard in force"

# ---------------------------------------------------------------- one bit at a time
prove(){  # <bitname> <hex> <cell> <check> [cells allowed to move too]
  # The 5th argument exists because some properties are defended IN DEPTH and a single bit
  # cannot isolate them. Measured 2026-08-31: FI_GATE_START alone left `start-not-presented`
  # green because the genuine-open gate rejected the surface independently, and FI_GATE_MODE1
  # alone left SG4 green because the Mode-2 gate caught the probe. Clearing two clauses at once
  # is then the only way to falsify the property - but it necessarily moves the companion cell
  # as well, so that cell must be declared here rather than silently tolerated. Cells NOT
  # declared must still stay green: that is what keeps the red attributable.
  local name="$1" bit="$2" cell="$3" chk="$4"; shift 4
  local allowed=" $* "
  log "=== $name ($bit) -> expect $cell to go RED, the other two to stay green ==="
  set_gate_checked "$bit" "arming $name" "$chk"
  local A; A=$(p5 "armed-$name")
  log "  armed: $A"
  noresult_check "$A" "armed run of $name ($bit)" "$chk"
  local tgt others_ok=yes o
  tgt=$(field "$A" "$cell")
  for o in SG4 SG3 SG9; do
    [ "$o" = "$cell" ] && continue
    green "$(field "$A" $o)" && continue
    case "$allowed" in
      *" $o "*) log "  NOTE: $o also moved ($(field "$A" $o)) - DECLARED as a companion of this bit" ;;
      *) others_ok=no; log "  NOTE: $o also moved ($(field "$A" $o)) - UNDECLARED, so the bypass is broader than this clause" ;;
    esac
  done
  set_gate_checked 0 "clearing $name after the armed run" "$chk"
  local B; B=$(p5 "restored-$name")
  log "  restored: $B"
  noresult_check "$B" "restored run of $name" "$chk"
  local back; back=$(field "$B" "$cell")

  if [ "$tgt" = FAIL ] && [ "$others_ok" = yes ] && green "$back"; then
    log "  -> PROOF EARNED: $chk"
    printf 'GATES\t%s\tPASS\tSEEN TO FAIL 2026-08-31 via %s on ONE artifact: %s went FAIL with the bit set and %s again with it cleared, while the other three cells stayed green (armed: %s). Only a registry value changed between the two runs\t%s\n' \
      "$chk" "$name" "$cell" "$back" "$A" "$EV" >> "$V"
  elif [ "$tgt" = FAIL ] && [ "$others_ok" != yes ]; then
    log "  -> NOT PROVEN: $cell went red but so did another cell. A bypass that moves more than its"
    log "     own clause does not show THIS check detects THIS defect."
    printf 'GATES\t%s\tPASS-UNPROVEN\t%s went FAIL but the bypass was not specific (armed: %s)\t%s\n' "$chk" "$cell" "$A" "$EV" >> "$V"; rc=1
  elif ! green "$back"; then
    log "  -> INVALID-INSTRUMENT: $cell did not come back green after clearing the bit. The subject"
    log "     is dirty and the red cannot be attributed to the bypass."
    printf 'GATES\t%s\tINVALID-INSTRUMENT\t%s stayed %s after clearing the bit\t%s\n' "$chk" "$cell" "$back" "$EV" >> "$V"; rc=1
  else
    log "  -> NOT RED: setting $name did not make $cell fail (got '$tgt'). Either the bit is not"
    log "     wired to that clause, or the cell cannot detect the defect - a finding about the CHECK."
    printf 'GATES\t%s\tPASS-UNPROVEN\tsetting %s did not turn %s red (got %s)\t%s\n' "$chk" "$name" "$cell" "${tgt:-NONE}" "$EV" >> "$V"; rc=1
  fi
}

# MODE1 and MODE2 alone are NOT run any more: both were measured 2026-08-31 leaving their cell
# green because a second clause defends the same property. The combinations below are what
# actually falsify each property, with the companion cell declared.
#
# START (SG9) IS NOT PROVEN HERE. What is asserted about Start is that the Windows key does not open it
# by default and that it may be enabled - owner, 2026-11-11: «investing any effort into "fully
# suppressing it" is plain misdirection». The armed run could not have earned it either: the agent maps
# Start override-redirect, which the dom0 window list SG9 counts never holds, and the cell's deny count
# reached the guest cut to its first word by pushrun's argument join. SG9 still runs as a cell.
prove FI_GATE_MODE1_2     0x3  SG4 or-fullscreen-never-mapped
prove FI_DROP_CAPTIONED   0x20 SG3 windowed-fullscreen-allowed

log "=== clearing FaultGateOff and leaving the subject with every safeguard in force ==="
set_gate_checked 0 "final clear - the subject must not leave this script armed" gates-final-clear
log "=== finished rc=$rc ==="
log "REMINDER: the RELEASE binary must be restored before this subject is used for anything else."
exit $rc
