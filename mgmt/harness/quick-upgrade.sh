#!/bin/bash
# quick-upgrade.sh - FAST package validation via an in-place MSI MajorUpgrade over a QWT-carrying
# golden, delivered the way the field gets it: the RELEASE ISO presented as a CD at boot, and
# install.cmd run FROM THE DISC. Use for one-off "does this package upgrade cleanly" checks; the
# full acceptance protocol still installs clean from win{10,11}-base (mgmt/harness/matrix.sh).
#
#   quick-upgrade.sh <release-iso-or-setup-tree> [subject] [os]
#     <release-iso-or-setup-tree>  qwt-improved-setup.iso (the published artifact), or a setup
#                                  tree with install.cmd + MANIFEST.json + msi/installer.msi at
#                                  its root - a tree is wrapped into an ISO here with the same
#                                  packaging/make-iso.sh CI uses, so the guest still sees a disc
#     [subject]                    churn guest to build (default: <os>-up); RECREATED every run
#     [os]                         win10 | win11 (default: win11)
#   env: RELEASE_COMMIT=<sha>  pin Gate-0 (default: the MANIFEST's own driver_repo_commit)
#        DEADLINE=<s>          install-phase budget (default 1500)
#        SKEW_CLOCK_HOURS=<n>  TEST INJECTION: push the guest clock n hours back right before
#                              the launch, to exercise the installer's clock refusal. 0 = off.
#        QU_OUT=<dir>          evidence root (default $HOME/qwt-quick-upgrade)
#
# WHY THIS IS NOT prime-run.sh ANY MORE (2026-09-06, proven on the rig). The first version of
# this script called prime-run.sh with <os>-qwt as the base. prime-run's install mechanism is
# the ONE-SHOT QubesPrime SYSTEM hook that fires install.cmd on the FIRST LOGON of a PRISTINE
# guest. A golden that was itself built by prime-run has already consumed that hook, so a clone
# of it never re-fires it: install.cmd never ran, the clone kept the golden's binaries, and
# "upgrading" a 4.3.17 golden with a 4.3.18 package left gui-agent = 77c4d69 (the golden's) with
# the install RESULT logging package_version 4.3.17. prime-run is for PRISTINE bases only; it
# cannot upgrade anything.
#
# THE ONE RULE (matrix.sh header): our code enters a guest ONLY from the release package. The
# banned pattern is push_payload (qtest push a tree + run install.cmd from the pushed copy). The
# sanctioned OVER-EXISTING channel - matrix.sh's upgrade/reinstall cells - is the release ISO as
# a CD at boot (qvm-start --cdrom=win-idd-mgmt:<loop>) and <CD>:\install.cmd over qrexec. That
# is exactly what this script does, with the same Gate-0 on the disc (tools/assert-payload.sh),
# the same locate-by-content + provenance check on the disc AS THE GUEST SEES IT, and the same
# run marker so nothing from the golden's own install can be graded as this run's.
#
# THE ORDERING RULE (why the golden is N-1). A MajorUpgrade fires only when the package's
# ProductVersion is STRICTLY GREATER than the installed one. If it is not, install.cmd falls to
# uninstall-first, which is PV-disk gated and REFUSED on a PV-booted guest - i.e. not an upgrade
# and not quick. So an equal-or-older package is refused here, before any guest is touched.
# Refresh the golden whenever the dev line bumps: mgmt/harness/seal-qwt-golden.sh <os> <N-1 tree>.
#
# THE TWO BOOTS. findings/install.md: after an in-place MajorUpgrade the FIRST boot runs on the
# emulated disk and xenvbd re-binds on the SECOND; the running gui-agent.exe swap may also pend
# to a reboot. Grading after one boot grades a half-settled guest, so this script performs two
# real cold boots (shutdown -> start, never a live restart) before it reads anything.
#
# VERIFY = the upgrade actually took, judged on the guest AFTER the second boot, never on a log:
#   1. installed C:\Program Files\Qubes Tools\bin\gui-agent.exe sha256 == the disc's
#      reference/gui-agent.exe (full 64 hex, hashed on the guest NOW), and != the entry hash;
#   2. exactly ONE QWT product registered and its DisplayVersion core == package_version core
#      (a lingering second product means the MajorUpgrade did not remove the old one);
#   3. the installer's own RESULT (sliced after this run's marker): ok:true,
#      upgrade_mode:in-place-msi-major-upgrade, installed_gui_agent_sha256 == the reference;
#   4. gui-agent.exe is running.
#   5. no console/Terminal window mapped since boot (console-window-check.sh) - a window nobody
#      asked for is ours or the harness's, never the user's.
# Any miss is a loud FAIL with the subject LEFT RUNNING as evidence (H3.5).
#
# Exits: 0 = upgraded and verified; 1 = TERMINAL/FAIL (verify failed, guest died, clone/boot
# failure - guest left as evidence); 2 = DEADLINE; 3 = REFUSED preconditions (nothing touched).
set -uo pipefail
HERE="$(cd "$(dirname "$0")/../.." && pwd)"; cd "$HERE" || exit 1

# --stage-to-c: run install.cmd from a COPY on C: instead of from the disc. It is the single
# variable of mgmt/harness/stall-ab.sh, which tests the ranked stall hypothesis (Jev 2026-09-22,
# `medium-pulled-from-reader` 0.56): that the installer's own medium is pulled from under it while
# the PV storage path is replaced. The disc stays attached in both arms - only WHO READS IT changes.
#
# --user-install: run install.cmd the way a person does - without /auto, autologon left alone - and
# grade what the installer does only on that path when the run skipped the GUI agent's restart
# because a reboot is pending: it tells dom0 that the qube shuts down and to start it again, then
# powers the guest off. Without this flag every launch here passes /auto, and nothing executes that.
STAGE_TO_C=0
USER_INSTALL=0
_args=(); for _a in "$@"; do case "$_a" in --stage-to-c) STAGE_TO_C=1 ;; --user-install) USER_INSTALL=1 ;; *) _args+=("$_a") ;; esac; done
set -- ${_args+"${_args[@]}"}
PKG="${1:?[ERROR] usage: quick-upgrade.sh <release-iso-or-setup-tree> [subject] [os] [--stage-to-c] [--user-install]}"
OS="${3:?[ERROR] usage: $0 <iso> <subject> <win10|win11> - name the OS family; it selects the golden and there is no default target}"
SUBJECT="${2:-$OS-up}"
GOLDEN="$OS-qwt"
HOLDER=win-idd-mgmt
DEADLINE="${DEADLINE:-1500}"
GLOG='C:\qwt-improved-install.log'
AGENT_PATH='C:\Program Files\Qubes Tools\bin\gui-agent.exe'
# $OS only names the golden ($OS-qwt) and the default subject ($OS-up). The real gate is
# downstream and is strictly stronger than a name whitelist: the golden must EXIST, be
# Halted, and pass golden.sh verify. The old `win10|win11` whitelist therefore blocked
# perfectly good goldens for no safety gain - measured 2026-09-20, when it refused
# win11de-qwt (the sealed German 25H2 golden, which verifies intact) and so left the one
# environment a registered field report must be re-tested on with no upgrade path at all.
case "$OS" in win[0-9]*) ;; *) echo "[ERROR] FATAL: os must look like win<version> (got '$OS'); the golden \"$OS-qwt\" must exist and pass its seal check"; exit 3 ;; esac

# SOURCED HERE, NOT AT THE LOGVOL BLOCK BELOW: OUT is scoped to attempt_id and gated, so the
# primitives must be loaded before the assignment rather than fifty lines after it.
source mgmt/harness/primitives.sh   # the six sealed primitives: clock_correct, fresh_cell_log, toolstack_accept, ...
OUT="${QU_OUT:-$HOME/qwt-quick-upgrade}/$SUBJECT-$(attempt_id)"
# THE GATE, NOT DECORATION. The outdir above is scoped to attempt_id rather than a fresh clock
# read, so a continuation of the same run lands in the SAME directory and is REUSED, while one
# left by a previous run carries a different ATTEMPT-<id> marker and is REFUSED in one line.
# Owner: "we may reuse from what is continuation of a campaign. we should NEVER contaminate
# with previous one." Under the old $(date -u) default the dir was always brand new, so a gate
# there could never fire - it would have been decoration.
attempt_dir "$OUT" || exit 2
R="$OUT/quick-upgrade.log"; : > "$R"
# EVERY LINE DECLARES ITS LEVEL. MEASURED 2026-10-16: sweep-gate reported
# `lines=65 with_declared_level=6 without=59 third_party=0` on this log - it could judge 9% of its
# input, said so in prose ("that is the gap, named"), and exited 0 anyway. The two halves locked
# each other: the gate stays advisory until its coverage is credible, and coverage was 9% because
# this narration carried no tag. Guessing a level from the words is not the fix - blog_level
# refuses vocabulary for good reason - so the EMITTER declares, which is the owner's standing rule.
# A caller that already passes a level keeps it; everything else is INFO, because narration is.
# THE LEVEL TOKEN MAY BE INDENTED. This tested "$*" at position zero, and the house style for a
# sub-step is `log "  [WARN] ..."` with two leading spaces - which misses every pattern below and
# gets stamped "[INFO]   [WARN] ...", declaring TWO levels on one line with INFO first. The gate's
# own output showed it: `quick-upgrade[<VM>]: [INFO] [WARN] t+100s no qrexec for 65s`. Nothing was
# hidden - the gate matches a [WARN] token wherever it sits - but this project's severity doctrine
# reads the level the WRITER declared (DOM0LOUDNEVERFIRES), and a line declaring both has none.
log(){ _lv="$*"; _lv="${_lv#"${_lv%%[![:space:]]*}"}"
       case "$_lv" in
         "[ERROR]"*|"[WARN]"*|"[WARNING]"*|"[INFO]"*|"[DEBUG]"*) _m="$*" ;;
         *) _m="[INFO] $*" ;;
       esac
       echo "$(date -u +%H:%M:%S) quick-upgrade[$SUBJECT]: $_m" | tee -a "$R"; }
# THE ZONE, ONCE, FIRST - see matrix.sh's say(): a reader subtracting a guest-local file name from
# this UTC stamp gets the guest's offset as a finding (AUTOPLAYTOASTTIMESTHESHELL, 2026-10-19).
_clk_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ); _clk_loc=$(date +%:z)
log "clock: stamps here are UTC ($_clk_utc; host local is UTC$_clk_loc); guest log stamps and file names are guest-local - convert before comparing"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); log "PASS  $*"; }
no(){ FAIL=$((FAIL+1)); log "[ERROR] FAIL  $*"; }

# --- lifecycle: per-guest lock + orphan-free teardown (run-lib.sh, same as prime-run) -------
source mgmt/harness/vmlock.sh
source mgmt/harness/run-lib.sh
# Who hands the log stick back (logvol_hand_back): this run when it takes the lock itself; a caller already holding
# the subject's lock reads the stick after us and hands it back at its own exit.
QU_OWNS_LOCK=1; [ "${QWT_VMLOCK_HELD:-}" = "$SUBJECT" ] && QU_OWNS_LOCK=0
QU_BOUND=0
vm_lock "$SUBJECT"
job_init quick-upgrade
job_on_abort(){
  mkdir -p mgmt/fixtures
  printf '{"vm":"%s","aborted_utc":"%s","via":"%s","note":"killed mid-upgrade - CONTAMINATED, never grade or reuse; re-run quick-upgrade to recreate from the golden"}\n' \
      "$SUBJECT" "$(date -u +%FT%TZ)" "$1" > "mgmt/fixtures/$SUBJECT.aborted"
  log "ABORTED ($1): $SUBJECT is CONTAMINATED - marker mgmt/fixtures/$SUBJECT.aborted written; best-effort shutdown"
  toolstack_accept "$SUBJECT" >/dev/null 2>&1
}
# Wait primitives with failure modes (w_state/w_alive/w_session/w_halt/w_screen) - REUSED, not
# rewritten. They call ./tools/qtest relative to the repo root, which is the cwd here.
source mgmt/harness/e2e-wait.sh
source mgmt/harness/lifecycle-lib.sh   # ctl_start/ctl_stop: the notepad check (f) opens is closed by its recorded identity
source mgmt/harness/window-grade-lib.sh # grade_mapped_window: the same window check the campaign runs
# THE SECONDARY LOG VOLUME (PLAN-acceptance-optimization section 3). Its purpose is the WEDGE: when
# the guest hangs, qrexec is dead and nothing can be asked of it, QWT's own per-module logs are on a
# volume this qube reads with mtools - guest running, wedged or halted, nothing detached. Until this
# wiring the library existed and NO harness called it, so a wedged cell still lost its logs.
source mgmt/harness/logvol-lib.sh
source mgmt/harness/wedge-gates-lib.sh   # wedge_collect: a guest that will not halt is read live before qvm-kill
source mgmt/harness/shutdown-lib.sh      # qwt_shutdown: the leftover subject's re-asking ACPI shutdown
LOGVOL_IMG=""

grun(){ QTEST_VM=$SUBJECT timeout -k 5 "${2:-60}" ./tools/qtest run "$1" 2>/dev/null | tr -d '\r'; }
vercore(){ printf '%s' "$1" | grep -oE '^[0-9]+\.[0-9]+\.[0-9]+' | head -1; }
ver_gt(){ [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -1)" = "$1" ] && [ "$1" != "$2" ]; }
# ONE QUBE, ASKED BY NAME. This was
#   qvm-ls --raw-data --fields NAME,STATE | awk -F'|' -v v="$1" '$1==v{print $2}'
# which lists EVERY qube - firing an admin call at each one, including dom0 and this qube - in order
# to read the state of the single qube it was handed, and it is called four times per run. Owner,
# 2026-10-09: "you again run admin.vm.tag.List to dom0 and self despite you promised me never to do
# it". admin.vm.CurrentState addresses exactly the named qube, which is what tools/qtest state uses.
# An unreadable or absent qube gives '', the same as before.
qstate_of(){ QTEST_VM="$1" ./tools/qtest state 2>/dev/null \
               | command grep -ao 'power_state=[A-Za-z]*' | head -1 | cut -d= -f2; }

# The release loop is set up HERE and torn down HERE. It must never be deleted while a guest
# may still hold the CD: the CD is a start-time attach and drops at the guest's first shutdown,
# so the loop is released only once the subject has halted at least once after the CD boot.
LOOP=""; LOOP_MINE=0; CD_BOOTED=0; HALTED_SINCE_CD=0
release_loop(){
  [ "$LOOP_MINE" = 1 ] && [ -n "$LOOP" ] || return 0
  if [ "$CD_BOOTED" = 1 ] && [ "$HALTED_SINCE_CD" = 0 ]; then
    log "  release loop /dev/$LOOP LEFT IN PLACE - the subject may still hold the CD (it has not halted since the CD boot)"
    log "  free it once the guest is down:  udisksctl loop-delete -b /dev/$LOOP"
    return 0
  fi
  udisksctl loop-delete -b "/dev/$LOOP" >/dev/null 2>&1 && log "  release loop /dev/$LOOP deleted" \
    || log "  [WARN] could not delete /dev/$LOOP - free it by hand: udisksctl loop-delete -b /dev/$LOOP"
}
finish(){ # $1=rc $2=message  - every exit goes through here and says which exit it took
  local rc=$1; shift
  local _gate_override=0 _gate_why=""
  # Pull the log volume on EVERY exit, pass or fail. Host-side, nothing detached, so it works with
  # the guest still running or wedged - which is the whole point: the wedge is the case to catch.
  if [ -n "${LOGVOL_IMG:-}" ]; then
    logvol_pull "$LOGVOL_IMG" "$OUT/logvol" >>"$OUT/logvol-pull.out" 2>&1 \
      && log "log volume pulled -> $OUT/logvol" \
      || log "[WARN] log volume could not be pulled from $LOGVOL_IMG: $(tail -1 "$OUT/logvol-pull.out" 2>/dev/null | cut -c1-140)"
  fi
  release_loop
  # AFTER THE PULL (matrix's order: a hand-back first would send the last lines to Q:). PASS and REFUSED only: a
  # subject that failed keeps the stick as evidence and is never reused.
  if [ "$QU_OWNS_LOCK" = 1 ] && [ "$QU_BOUND" = 1 ] && { [ "$rc" = 0 ] || [ "$rc" = 3 ]; }; then
    logvol_hand_back "$SUBJECT" log 2>>"$OUT/logvol-hand-back.out"
  fi
  # HARDWIRED ERROR SWEEP over this run's own log. Every error-shaped line is either declared in
  # mgmt/harness/error-ledger.txt with a reason, or this says so and the run is not clean
  # (owner, 2026-10-14: "HARDWIRE ERROR LOG SWEEP").
  #
  # IT RUNS BEFORE THIS CALL'S OWN VERDICT LINE IS WRITTEN. It used to run after, so a FAILING run
  # handed the gate its own "[ERROR] <why it failed>" and the gate reported it as an unexplained
  # error - one failure, two findings, the second of them false. Nothing is lost by the order: the
  # verdict line is still in the file for every later reader, it is simply not swept by the pass
  # that exists to find errors the harness did NOT already grade.
  # THE GUEST'S OWN LOGS ARE IN SCOPE, and they are where the PRODUCT's errors are. This swept
  # "$R" alone - the harness's own bash output - so the short cycle, which is the sanctioned path
  # for every fix on this project, could not see a defect the product wrote down.
  # MEASURED 2026-10-26 on win11r-dsm: this harness reported "11 passed, 0 failed" and
  # "sweep-gate: no undeclared error-shaped line in this run's log" on a run whose gui-agent log
  # carried `E QGADESLICEDOWN ... DesliceBrokerDown=1` and a dom0 ACTION notification. The only
  # reason that defect was found is that the pulled log volume was read BY HAND afterwards.
  # Running the gate over that same tree: 107 inputs, rc=1, unaccounted=3 risen=0 accounted=2 -
  # the two de-slice lines plus one `CaptureThread: main loop slow`. So it catches it, and the
  # noise floor it adds is three items, not a wall.
  # matrix.sh has done this at the campaign level since the first version of its block, whose
  # comment already named this harness: "No release-grading harness calls log-sweep.sh either
  # (measured: 0 references in matrix.sh, quick-upgrade.sh and wu-e2e.sh)". The campaign half was
  # fixed; this half was left, and the short cycle is the one that runs on every fix.
  # ONE PULL, NOT TWO, which is decided rather than preferred. This harness pulls the volume twice
  # - $OUT/logvol-live during the install wait, and $OUT/logvol in finish() - and sweep-gate dedupes
  # by RESOLVED path, so two pulls are two real files and every guest line would be counted twice.
  # Measured on campaign rel-40243956400-r2, that doubling inflated `risen` with rises that did not
  # exist (findings/issues.md SWEEPCOUNTSEVERYGUESTLOGTWICE). The finish() pull is the one kept: it
  # is the last one taken, so it is the only one that holds the end of the run.
  _swg=()
  [ -s "$R" ] && _swg+=("$R")
  if [ -d "$OUT/logvol" ]; then
    mapfile -t -O "${#_swg[@]}" _swg < <(find "$OUT/logvol" -type f \
      \( -name '*.log' -o -name '*.out' -o -name '*.cur' -o -name '*.tail' \) \
      -size -8M -size +0 2>/dev/null)
  fi
  # A VERDICT ABOUT THIS RUN MUST BE SCOPED TO THIS RUN, and until now this call passed only a file
  # list while its sibling at matrix.sh:3660 passed --build and --since. The campaign half was fixed
  # on 2026-10-24 with its own measurement (503 lines predating their own cell's window across eight
  # cells of run 40037710497); this half - the path that runs on EVERY fix on this project - was left.
  # MEASURED 2026-10-30, run 41138837627 over the 303fb40c package: this cell exited rc=3 on
  # `QpsRead: [N] client is disconnected` x31 <== ROSE from x17 and `QpsReaderThread: [N] read failed`
  # x32 <== ROSE from x16, and stopped a P1 fix's guest acceptance from running. Per file: this run's
  # upgrade boot wrote 14/14, which is what all four prior runs of this same shape read (40976966595,
  # 40407378739 twice, 40364796167); the other 17/18 came from qubesdb-daemon-20261030-222404, a boot
  # whose SIBLING log this very gate named `gui-agent 4.3.35.795 (superseded by 4.3.39.1187)` and put
  # in its prior-build exclusion. It arrived inside the image - the golden's own re-seal boot, 2 h 21
  # min before this run started - and it escaped the version-based exclusion because qubesdb-daemon's
  # LogInit prints module, uptime, user and pid and NO version, so the attributor has no version to
  # bill it with and only a clock could reach it. That residual is recorded, not coded around
  # (Jev record_and_leave 0.75): the window is what covers a version-less module here.
  # NOTHING BECOMES SILENTLY CLEAN. sweep-gate.sh prints what the window dropped as a figure for
  # exactly this reason - a wrong --since shows up there as an implausible count, not as a pass.
  # THE STAMP COMES FROM attempt_id, NOT FROM $RUN_ID. attempt_id mints YYYYMMDDTHHMMSSZ-<pid> in
  # UTC and `export RUN_ID`s it - but every caller invokes it as $(attempt_id), and an export inside
  # a command substitution never reaches the parent, which is why that function keeps a $$-keyed
  # memo file at all. Reading $RUN_ID here left it EMPTY and the guard below silently omitted the
  # flag: measured on run 41138837627 at 23:44:05Z, where the gate printed no PRIOR-RUN line in
  # either form and the counts stayed x31/x32. Calling attempt_id reads the memo every subshell
  # shares, which is the same value $OUT is named after.
  _sg_since=$(attempt_id | sed -E \
    's/^([0-9]{4})([0-9]{2})([0-9]{2})T([0-9]{2})([0-9]{2})([0-9]{2})Z-[0-9]+$/\1-\2-\3T\4:\5:\6Z/')
  # A shape the sed does not match omits the flag rather than passing the gate garbage;
  # ${PV:+} covers an early refusal reaching finish() before PV is read (it is assigned in the main
  # shell below, so finish - a function of that same shell - sees it on every non-early exit).
  case "$_sg_since" in [0-9][0-9][0-9][0-9]-??-??T??:??:??Z) ;; *) _sg_since= ;; esac
  if [ "${#_swg[@]}" -gt 0 ] && [ -x tools/sweep-gate.sh ]; then
    log "sweep-gate: ${#_swg[@]} input(s) - this run's log plus the guest's own logs from $OUT/logvol"
    # shellcheck disable=SC2086
    if bash tools/sweep-gate.sh ${PV:+--build "$PV"} ${_sg_since:+--since "$_sg_since"} "${_swg[@]}" >>"$OUT/sweep-gate.out" 2>&1; then
      log "sweep-gate: no undeclared error-shaped line in this run's log or the guest's"
    else
      grep -a '^  ' "$OUT/sweep-gate.out" | tail -8 | while IFS= read -r l; do log "  $l"; done
      # IT GATES NOW. It used to print the findings and say, in a comment, "REPORTS, DOES NOT GATE
      # - yet", so the short cycle - the sanctioned path for every fix on this project - could carry
      # an unexplained declared error in its own log and still exit 0. Owner, 2026-10-16: "the sweep
      # gate SHOULD be fixed." The decision is sweep_gate_rc (mgmt/harness/run-lib.sh), which reads
      # the gate's STRUCTURED line rather than the shape of its messages, treats the blind case -
      # a gate that judged only part of the run - as a finding too, and discounts this harness's own
      # graded verdicts so a failing run is not counted twice.
      # TWO DIFFERENT FACTS, TWO DIFFERENT SENTENCES. rc 2 means the gate never printed a verdict,
      # so it did not judge this run at all; rc 1 means it judged and found something. Both must
      # move the cell's rc - the first especially, since it used to read as "clean" - but a reader
      # who is told "FINDINGS" when the gate actually crashed goes looking for findings that do not
      # exist.
      sweep_gate_rc "$OUT/sweep-gate.out"; _sg_rc=$?
      # THE OVERRIDE TAKES ITS OWN EXIT CODE, AND IT IS NOT 3. 3 is REFUSED - about twenty sites in
      # this file that all mean THE CELL NEVER RAN (no golden, the golden is not Halted or failed its
      # seal, a bad disc, Gate-0 failed, another subject still Running, a package not newer than the
      # golden). This branch is the OPPOSITE fact: it fires only where rc was already 0, so the
      # upgrade installed and every one of this cell's own checks passed, and the sweep then found
      # something in the log. Sharing 3 made those two indistinguishable to any caller that reads an
      # exit code, and four of the six callers duly reported a cell that PASSED as "REFUSED by
      # quick-upgrade (preconditions)", "FATAL: upgrade did not complete", "the updater was never
      # reached" and a FAIL verdict that truncated the campaign to its first cell - the same class of
      # harm the measurement at the top of this function records, where this code stopped a P1 fix's
      # guest acceptance from running.
      # 4 = THE CELL RAN AND PASSED, AND THIS RUN'S LOG IS NOT CLEAN. Both arms take it: to a caller
      # deciding whether its subject is usable they are one fact - the install is good - and which of
      # the two it was stays in the log line, in $_gate_why below and in sweep-gate.out, where the
      # reader who cares is already looking. One code per fact, read in a `case`, is the idiom
      # everywhere else in this harness (log-sweep.sh:222-224, stability-e2e.sh:92-93 and :111-112).
      case "$_sg_rc" in
        0) log "sweep-gate: the only error-shaped lines are this run's own graded verdicts" ;;
        2) log "[ERROR] SWEEP-GATE DID NOT JUDGE this run - it exited without a verdict line; see $OUT/sweep-gate.out"
           [ "$rc" = 0 ] && { rc=4; _gate_override=1; _gate_why="did not judge this run - it exited without a verdict line"; } ;;
        *) log "[ERROR] SWEEP-GATE FINDINGS in this run's log or the guest's own logs - see $OUT/sweep-gate.out"
           [ "$rc" = 0 ] && { rc=4; _gate_override=1; _gate_why="found findings in this run's own log"; } ;;
      esac
    fi
  fi
  # EVERY exit of this harness goes through here, so this one line decides whether a sweep can see
  # that the cell ended badly. rc is the fact; the level is what makes it readable by an instrument.
  #
  # AND WHEN THE GATE OVERRIDES THE rc IT MUST OVERRIDE THE WORDS. The caller's text is fixed before
  # this function runs the sweep - `finish 0 "OK: ..."` - so a clean upgrade the gate then failed
  # printed `[ERROR] OK: win11-nfy upgraded 4.3.35.795 -> 4.3.36.980 ... and verified`: a level and
  # a noun that contradict each other, and the noun is what a reader believes. The cell's own
  # verdict is kept, as the subordinate clause it now is.
  # AND THE WORDS NAME WHICH OF THE TWO IT WAS. This line said "found findings" for both arms, so a
  # run whose gate CRASHED told its reader to go looking for findings that were never printed - the
  # mistake the case above explicitly refuses to make in its log lines, made again one layer up.
  [ "$_gate_override" = 1 ] && set -- "NOT OK: the sweep gate $_gate_why. The cell's own checks said: $*"
  log "$([ "$rc" = 0 ] || printf '[ERROR] ')$*"
  # A cell that failed says so with a LEVEL, because "summary: 3 passed, 2 failed" and
  # "summary: 5 passed, 0 failed" are the same shape and opposite facts - only this line, which
  # knows $FAIL, can tell a sweep which one it is.
  # AND IT KEYS ON rc AS WELL AS $FAIL. A run the sweep gate failed has rc 3 and may have 0 failed
  # checks, so keying on $FAIL alone printed "0 failed" over a non-zero exit - the same shape and
  # the opposite fact, which is the defect this very line exists to prevent.
  sev=""; { [ "${FAIL:-0}" -gt 0 ] || [ "$rc" != 0 ]; } && sev="[ERROR] "
  log "${sev}summary: $PASS passed, $FAIL failed, rc=$rc; evidence in $OUT"
  exit "$rc"
}

# =============================================================================================
# 0. THE PACKAGE -> A DISC, gated (Gate-0) before any guest is touched
# =============================================================================================
ISO=""
if [ -f "$PKG" ]; then
  ISO="$PKG"
  log "package: ISO $ISO"
elif [ -d "$PKG" ]; then
  for f in install.cmd MANIFEST.json SHA256SUMS.txt msi/installer.msi; do
    [ -f "$PKG/$f" ] || finish 3 "REFUSED: setup tree '$PKG' has no $f - not a release setup tree"
  done
  # A tree is wrapped with the SAME script CI uses for the published qwt-improved-iso artifact,
  # so the guest sees the same disc shape (autorun.inf staged into a copy, sums untouched). The
  # ISO lands in the evidence dir: the loop device backs it for the whole run, so it must not be
  # a temp file that disappears.
  tv=$(python3 -c "import json;print(json.load(open('$PKG/MANIFEST.json')).get('package_version',''))" 2>/dev/null)
  ISO="$OUT/qwt-improved-setup-${tv:-unknown}.iso"
  log "package: setup tree $PKG -> wrapping into $ISO (packaging/make-iso.sh, as CI does)"
  ./packaging/make-iso.sh "$PKG" "$ISO" >"$OUT/make-iso.out" 2>&1 \
    || finish 3 "REFUSED: make-iso failed - $( { command grep -m2 -iE '^FATAL|error|cannot|no space|failed' "$OUT/make-iso.out" || tail -3 "$OUT/make-iso.out"; } | tr '\n' ' ')"
else
  finish 3 "REFUSED: '$PKG' is neither an ISO file nor a setup tree"
fi
[ -s "$ISO" ] || finish 3 "REFUSED: $ISO is missing or empty"

# Loop-set up read-only via udisksctl (root-free on this rig; findings/install.md) and require
# the backing file to be the intended one and not "(deleted)", or the guest reads a stale disc.
dev=$(udisksctl loop-setup -r -f "$ISO" 2>&1 | grep -o '/dev/loop[0-9]*' | head -1)
[ -n "$dev" ] || finish 3 "REFUSED: udisksctl loop-setup failed for $ISO"
LOOP=${dev#/dev/}; LOOP_MINE=1
backing=$(losetup -l 2>/dev/null | awk -v d="/dev/$LOOP" '$1==d{print $6}')
[ -n "$backing" ] || finish 3 "REFUSED: /dev/$LOOP is not an active loop device"
case "$backing" in *'(deleted)'*) finish 3 "REFUSED: /dev/$LOOP backing file is DELETED";; esac
log "release ISO on /dev/$LOOP backed by $backing"

# GATE-0 ON THE DISC ITSELF: mount locally, assert-payload (sums + provenance commit + installer
# bytes), read the package facts FROM THE DISC (never from a tree that may differ), unmount.
mnt=$(udisksctl mount --block-device "/dev/$LOOP" 2>/dev/null | sed -n 's/^Mounted .* at //p' | sed 's/\.$//')
[ -n "$mnt" ] || mnt=$(findmnt -no TARGET "/dev/$LOOP" 2>/dev/null | head -1)
[ -n "$mnt" ] || finish 3 "REFUSED: could not mount /dev/$LOOP to verify the disc"
if [ -z "${RELEASE_COMMIT:-}" ]; then
  RELEASE_COMMIT=$(python3 -c "import json;print((json.load(open('$mnt/MANIFEST.json')).get('source') or {}).get('driver_repo_commit') or '')" 2>/dev/null)
  [ -n "$RELEASE_COMMIT" ] && log "RELEASE_COMMIT from the disc MANIFEST: ${RELEASE_COMMIT:0:12} (self-consistency; pass RELEASE_COMMIT=<sha> to pin externally)" \
                           || log "[WARN] RELEASE_COMMIT unset and the MANIFEST names no commit - gating against HEAD"
fi
RELEASE_REF="${RELEASE_COMMIT:-HEAD}"
RELEASE_SHA=$(git rev-parse "$RELEASE_REF" 2>/dev/null)
[ -n "$RELEASE_SHA" ] || { udisksctl unmount --block-device "/dev/$LOOP" >/dev/null 2>&1; finish 3 "REFUSED: cannot resolve RELEASE_COMMIT='$RELEASE_REF' in this repo"; }
if ./tools/assert-payload.sh "$mnt" "$RELEASE_REF" >"$OUT/iso-gate0.out" 2>&1; then
  log "Gate-0 (disc): $(tail -1 "$OUT/iso-gate0.out")"
else
  tail -3 "$OUT/iso-gate0.out" | sed 's/^/    /' | tee -a "$R"
  udisksctl unmount --block-device "/dev/$LOOP" >/dev/null 2>&1
  finish 3 "REFUSED: Gate-0 FAILED on the disc at /dev/$LOOP"
fi
PV=$(python3 -c "import json;print(json.load(open('$mnt/MANIFEST.json'))['package_version'])" 2>/dev/null)
PVCORE=$(vercore "$PV")
[ -n "$PVCORE" ] || { udisksctl unmount --block-device "/dev/$LOOP" >/dev/null 2>&1; finish 3 "REFUSED: disc MANIFEST has no parsable package_version (got '$PV')"; }
# The reference agent binary and its manifest hash must both exist and AGREE (matrix.sh's
# ASHA/MSHA rule): the hash check below is the whole point, and an empty expectation would
# match any build.
[ -s "$mnt/reference/gui-agent.exe" ] || { udisksctl unmount --block-device "/dev/$LOOP" >/dev/null 2>&1; finish 3 "REFUSED: disc has no reference/gui-agent.exe - the agent-hash verify would be vacuous"; }
ASHA=$(sha256sum "$mnt/reference/gui-agent.exe" | cut -d' ' -f1)
MSHA=$(python3 -c "import json;print((json.load(open('$mnt/MANIFEST.json')).get('reference_binaries') or {}).get('gui-agent.exe',''))" 2>/dev/null | tr 'A-F' 'a-f')
[ -n "$ASHA" ] && [ "$ASHA" = "$MSHA" ] || { udisksctl unmount --block-device "/dev/$LOOP" >/dev/null 2>&1; finish 3 "REFUSED: reference/gui-agent.exe sha ($ASHA) disagrees with MANIFEST reference_binaries ($MSHA)"; }
cp "$mnt/MANIFEST.json" "$OUT/MANIFEST.json" 2>/dev/null
udisksctl unmount --block-device "/dev/$LOOP" >/dev/null 2>&1
findmnt -no TARGET "/dev/$LOOP" >/dev/null 2>&1 && log "  [WARN] /dev/$LOOP still mounted locally after unmount - the attach is read-only, but investigate"
log "package: version $PV (core $PVCORE), agent ${ASHA:0:12}, commit ${RELEASE_SHA:0:12}"

# =============================================================================================
# 1. THE GOLDEN: exists, Halted, sealed and untouched, and strictly OLDER than the package
# =============================================================================================
gstate=$(qstate_of "$GOLDEN")
if [ -z "$gstate" ]; then
  log "golden '$GOLDEN' does not exist. Build it once from the N-1 RELEASE setup tree with:"
  log "  mgmt/harness/seal-qwt-golden.sh $OS <release-N-1-setup-dir>"
  finish 3 "REFUSED: no golden $GOLDEN"
fi
[ "$gstate" = Halted ] || finish 3 "REFUSED: golden '$GOLDEN' is $gstate, must be Halted (it is a clone source, never run it)"
./mgmt/golden.sh verify "$GOLDEN" >"$OUT/golden-verify.out" 2>&1 \
  || { tail -3 "$OUT/golden-verify.out" | sed 's/^/    /' | tee -a "$R"; finish 3 "REFUSED: $GOLDEN failed its seal check (golden.sh verify) - rebuild/re-seal it"; }
log "golden $GOLDEN: $(tail -1 "$OUT/golden-verify.out")"
goldver=$(python3 -c "import json;print(json.load(open('mgmt/fixtures/$GOLDEN.json')).get('sealed_version',''))" 2>/dev/null)
GOLDCORE=$(vercore "$goldver")
if [ -n "$GOLDCORE" ]; then
  ver_gt "$PVCORE" "$GOLDCORE" \
    || finish 3 "REFUSED: package $PVCORE is not strictly newer than golden $GOLDEN's sealed $GOLDCORE - install.cmd would take uninstall-first (PV-disk gated, refused on a PV-booted guest), not a MajorUpgrade. Use a newer package, or re-seal an older golden."
  log "ordering: package $PVCORE > golden $GOLDCORE - in-place MajorUpgrade expected"
else
  log "[WARN] mgmt/fixtures/$GOLDEN.json records no sealed_version - ordering unchecked; the entry-version probe below is the only guard"
fi

# H3.6 - one Windows guest at a time. The SUBJECT is excluded: it is about to be killed and
# recreated, so a leftover from a previous run must not block this one. Everything else refuses.
running=$(qvm-ls --raw-data --fields NAME,STATE 2>/dev/null \
          | awk -F'|' -v me="$SUBJECT" '$2!="Halted" && $1!=me && $1 ~ /^(win(10|11)|prime-)/ {print $1}' | tr '\n' ' ')
[ -z "${running// /}" ] || finish 3 "REFUSED: these are not Halted: $running"

# =============================================================================================
# 2. THE SUBJECT: self-clean, then create -> TAG -> clone volumes (prime-run's order: a single
#    qvm-clone copies volumes before the tag exists and tag-based policy refuses the call)
# =============================================================================================
sstate=$(qstate_of "$SUBJECT")
if [ -n "$sstate" ]; then
  if [ "$sstate" != Halted ]; then
    # A RUNNING LEFTOVER IS SHUT DOWN, NEVER KILLED. Its volumes are about to be replaced, but every
    # qvm-kill needs the owner's approval, so one that does not halt is refused and left running.
    # qwt_shutdown re-asks: a leftover is often a guest just booted, the state in which a single ACPI
    # request goes unanswered (shutdown-lib.sh). A caller that settles its subject first never gets here.
    log "leftover $SUBJECT is $sstate - requesting its shutdown (it is being discarded, not reused)"
    qwt_shutdown "$SUBJECT" 600 2>&1 | sed -u 's/^/    /' | tee -a "$R"
    _qs_rc=${PIPESTATUS[0]}
    [ "$_qs_rc" = 0 ] \
      || finish 3 "REFUSED: leftover $SUBJECT is not halted (qwt_shutdown rc=$_qs_rc, its reason is above) - a qvm-kill needs the owner's approval, so it is left as it is"
  fi
  qvm-remove -f "$SUBJECT" >/dev/null 2>&1 || finish 1 "TERMINAL: could not remove leftover $SUBJECT"
  log "leftover $SUBJECT removed"
fi
log "recreating $SUBJECT from $GOLDEN"
# THE GOLDEN'S CLASS AND DEFAULT USER, not a fixed StandaloneVM. The class decides the updater's whole path (the dom0-driven proxied
# path runs only on a TemplateVM) and the default user decides whom every rpc runs as; a field reporter's environment is defined by
# both (mgmt/reporters/gweck.json: TemplateVM, default user not 'user'). Measured 2026-10-02: a subject recreated from the TemplateVM
# golden win11de-qwt came out a StandaloneVM with default_user=user, and env-assert refused it - correctly - as not GWeck's environment.
gclass=$(qvm-ls --raw-data --fields class "$GOLDEN" 2>/dev/null)
case "$gclass" in StandaloneVM|TemplateVM) ;; *) finish 1 "TERMINAL: golden $GOLDEN has class '$gclass' - only StandaloneVM or TemplateVM goldens can be recreated here" ;; esac
qvm-create --class "$gclass" --label red --property virt_mode=hvm --property kernel='' "$SUBJECT" \
  || finish 1 "TERMINAL: could not create $SUBJECT ($gclass)"
qvm-tags "$SUBJECT" add win-idd-testbed || finish 1 "TERMINAL: could not tag $SUBJECT"
# A SHORT-CYCLE SUBJECT, said at creation, so rig-cleanup.sh reclaims it even as a TemplateVM, which it otherwise protects
# by class (27 such templates piled up by 2026-12-12). A subject that becomes a KEEPER (owner data, a specimen) must lose
# it at once: `qvm-tags <vm> del win-idd-subject` - win11de-off1 was made here and now holds the owner's sign-in.
qvm-tags "$SUBJECT" add win-idd-subject || finish 1 "TERMINAL: could not tag $SUBJECT as a subject"
qvm-features "$SUBJECT" os Windows
# TIMEZONE. Without it libvirt's clock offset defaults to utc, so the emulated RTC holds TRUE UTC
# while Windows (RealTimeIsUniversal unset, as every image here is) reads it as LOCAL - and the
# guest computes a UTC behind real UTC by its own timezone offset. Measured 2026-09-25: the German
# subject sat 2 h behind, the CI-minted xenvif catalog was therefore not-yet-valid (0x800B0101),
# and drvinst blocked for 25 minutes. The golden it was cloned from had timezone=localtime all
# along; this create path copied the VOLUMES and not the features, so the subject differed from
# its own golden in exactly the variable that decides the failure.
# SET `timezone=localtime` AT CREATE TIME, BEFORE THE GUEST EVER BOOTS. Xen reads this at DOMAIN
# CREATION and puts dom0's LOCAL time on the emulated clock; absent, it defaults to true UTC. dom0
# sets it by itself for any Windows qube - but only once the GUEST has reported os+qrexec, which
# cannot happen before the first install, so a qube created without it spends its whole install on a
# true-UTC clock and then has the clock change under it one boot later. That transition is the
# ENTIRE source of clock_boot_correction_s = 10800: one boot reading a UTC clock through dom0's
# zone (3 h behind), the next reading a dom0-local clock through a convention latched from the
# first (3 h ahead). Setting it here removes the window instead of converging out of it - the clock
# holds dom0 local on every boot, Windows reads it as local on every boot (its default; we declare
# nothing), and the guest's zone is dom0's on every boot. Nothing to settle.
# This is also what a user's qube ends up with, so it is the configuration to test, not a shortcut.
qvm-features "$SUBJECT" timezone localtime >/dev/null 2>&1 || true
python3 - "$GOLDEN" "$SUBJECT" <<'PY' || finish 1 "TERMINAL: could not copy the golden's features to $SUBJECT"
import sys, qubesadmin
app = qubesadmin.Qubes(); src = app.domains[sys.argv[1]]; dst = app.domains[sys.argv[2]]
for f in ('gui', 'qrexec', 'stubdom-qrexec', 'vmexec', 'audio-model', 'no-monitor-layout', 'rpc-clipboard', 'gui-emulated'):
    if f in src.features:
        dst.features[f] = src.features[f]
# NO FULLSCREEN ON A TEST SUBJECT. dom0's gui-allow-fullscreen is the one fullscreen setting since the guest's
# service.gui-fullscreen was retired (owner 2026-12-18 "merge two settings"): a borderless screen-sized window now
# asks dom0, and the owner's GuiVM default allows it. '' reads as False per qube (qvm_start_daemon bool()), so dom0
# turns the request into a maximize and the owner's screen is never taken over by a subject.
dst.features['gui-allow-fullscreen'] = ''
# DOM0'S MONITOR LAYOUT ON A TEST SUBJECT, as qwt-ng sets for users (ADR-display point 6): the golden carries Qubes'
# default True (no layout sent), copied above; '' is false and makes dom0 send qubes.SetMonitorLayout at GUI connect.
dst.features['no-monitor-layout'] = ''
PY
for p in memory:8192 maxmem:8192 vcpus:4 qrexec_timeout:600; do qvm-prefs "$SUBJECT" "${p%%:*}" "${p##*:}"; done
# default_user always has a value (Qubes defaults it to 'user'), so an EMPTY read is a failed call, not "no user" - missing data fails.
gduser=$(qvm-prefs "$GOLDEN" default_user 2>/dev/null)
[ -n "$gduser" ] || finish 1 "TERMINAL: could not read default_user of $GOLDEN (an empty read is a failed call - the property always has a value)"
qvm-prefs "$SUBJECT" default_user "$gduser" || finish 1 "TERMINAL: could not copy default_user '$gduser' to $SUBJECT"
log "subject $SUBJECT: class $gclass, default_user $gduser (from $GOLDEN)"
qvm-prefs "$SUBJECT" netvm '' 2>/dev/null
cerr=$(python3 - "$GOLDEN" "$SUBJECT" 2>&1 <<'PY'
import sys, qubesadmin
app = qubesadmin.Qubes(); src = app.domains[sys.argv[1]]; dst = app.domains[sys.argv[2]]
for v in ('root', 'private'):
    dst.volumes[v].clone(src.volumes[v])
PY
) || finish 1 "TERMINAL: volume clone failed: $(echo "$cerr" | tail -1 | cut -c1-200)"
log "cloned $GOLDEN -> $SUBJECT"
rm -f "mgmt/fixtures/$SUBJECT.aborted" "mgmt/fixtures/$SUBJECT.json"

# =============================================================================================
# 3. BOOT WITH THE DISC (start-time attach - the rig's proven ISO path; live block attach gets
#    "empty response from qubesd" here, see matrix.sh boot_with_release_iso)
# =============================================================================================
# Attach the log volume BEFORE the first start: --required assignments are satisfied at domain
# creation, so a volume added afterwards is invisible to this boot.
LOGVOL_IMG=$(logvol_image "$SUBJECT")
if logvol_create "$LOGVOL_IMG" "$SUBJECT" >>"$OUT/logvol-setup.out" 2>&1 \
   && logvol_attach "$SUBJECT" "$LOGVOL_IMG" "$OUT/manifest.json" >>"$OUT/logvol-setup.out" 2>&1; then
  log "log volume attached: $LOGVOL_IMG (read it with logvol_pull even if the guest wedges)"
else
  # HARD, and LOGVOL_IMG is NOT blanked - blanking it turns a device failure into the harness
  # later reporting "no log volume was attached for this cell", which is how three investigations
  # were aimed at the bind while the real fault was elsewhere. Enforced by lint L29.
  log "[ERROR] log volume could NOT be attached - refusing to run a subject whose wedge would be unreadable: $(tail -1 "$OUT/logvol-setup.out" 2>/dev/null | cut -c1-140)"
  exit 2
fi
log "booting $SUBJECT with the release ISO as CD (qvm-start --cdrom=$HOLDER:$LOOP)"
timeout -k 10 150 qvm-start "$SUBJECT" --cdrom="$HOLDER:$LOOP" >"$OUT/cdboot.out" 2>&1 & disown
# A START THAT FAILED IS NOT A DARK BOOT. Measured 2026-09-20: qvm-start returned
# "libxenlight failed to create new domain" into cdboot.out immediately, and because nothing
# read that file the session watcher below went on reporting "dark #1 ... dark #2 ... screen=
# NOWINDOW" for 190 s and would have burned its full 900 s deadline before saying anything
# useful. The error was sitting in the harness's own evidence directory the whole time.
# Surface it the moment it appears; the domain is not coming up and waiting cannot help.
for _i in 1 2 3 4 5 6 7 8 9 10; do
  sleep 2
  if grep -qiE 'Start failed|failed to create new domain|Domain .* already (running|exists)' "$OUT/cdboot.out" 2>/dev/null; then
    sed 's/^/    /' "$OUT/cdboot.out" | head -5 | tee -a "$R"
    finish 1 "TERMINAL: qvm-start refused to create the domain - this is a HOST-side failure, not a dark boot (see $OUT/cdboot.out)"
  fi
  [ "$(qstate_of "$SUBJECT")" = Halted ] || break   # it came up; hand over to the session watcher
done
CD_BOOTED=1
sleep 8
w_session "$SUBJECT" 900 "cdboot" "$OUT" log
case $? in
  1) finish 1 "TERMINAL: clone reached a terminal state before any session (see $OUT/cdboot*.png; start log $OUT/cdboot.out)" ;;
  2) finish 2 "DEADLINE: clone gave no session within 900 s (start log $OUT/cdboot.out)" ;;
esac

# Point QWT's logs at the volume now that a session exists. Done AFTER the session rather than at
# attach time because the binder runs in the guest.
if [ -n "$LOGVOL_IMG" ]; then
  if logvol_bind_guest "$SUBJECT" "$SUBJECT" >>"$OUT/logvol-bind.out" 2>&1; then
    QU_BOUND=1
    log "QWT logs bound to the log volume"
  else
    # HARD: a bind that failed means the modules keep writing to C:, which dies with the guest.
    log "[ERROR] log-volume bind FAILED (see $OUT/logvol-bind.out) - the guest would log to C: and a wedge would lose it"
    exit 2
  fi
fi

# The installer mirrors every log line, and its RESULT, to <LogDir> - which the binder above just
# pointed at this volume, so the host can read the install with mtools while the guest answers
# nothing. The file is append-only and the binder copied the guest's old log dir onto it, so it may
# already hold an older install's RESULT. Scope by BYTES, never by a guest timestamp.
MIRROR_NAME='qwt-improved-install.log'
MIRROR_PRE=0
if [ -n "${LOGVOL_IMG:-}" ] && logvol_pull "$LOGVOL_IMG" "$OUT/logvol-pre" >>"$OUT/logvol-pre.out" 2>&1; then
  MIRROR_PRE=$(find "$OUT/logvol-pre/files" -type f -name "$MIRROR_NAME" -printf '%s\n' 2>/dev/null | sort -rn | head -1)
  MIRROR_PRE=${MIRROR_PRE:-0}
fi
log "installer log mirror: $MIRROR_NAME, $MIRROR_PRE pre-existing byte(s) on the volume are NOT this run's"

# EXPERIMENT ARM, default OFF. EXP_STAGE_PV_ONLY=1 makes the installer stage xenvif and xencons
# into the driver store without /install, leaving the bind to the cold boots below. It answers one
# question and no other: does a guest whose stage skipped those installs come up with them bound.
# The IddCx node is root-enumerated and is deliberately NOT part of this arm - no boot creates a
# node with no hardware to discover, so including it would only confound the result.
# A knob that cannot be set must FAIL the run: a mislabelled arm is worse than no arm.
if [ "${EXP_STAGE_PV_ONLY:-0}" = 1 ]; then
  _k=$(QTEST_VM=$SUBJECT timeout -k 5 90 ./tools/qtest run \
        "powershell -NoProfile -Command \"New-ItemProperty -Path 'HKLM:\\SOFTWARE\\Invisible Things Lab\\Qubes Tools' -Name ExpStagePvDriversOnly -Value 1 -PropertyType DWord -Force | Out-Null; 'KNOBSET'\"" \
        2>/dev/null | tr -d '\r')
  case "$_k" in
    *KNOBSET*) log "EXPERIMENT ARM: ExpStagePvDriversOnly=1 - xenvif/xencons STAGED ONLY, the cold boots must bind them" ;;
    *)         log "[ERROR] EXP_STAGE_PV_ONLY=1 was asked for but the knob could not be set - refusing to run an arm that would be recorded as the wrong one"; exit 2 ;;
  esac
fi

# CLOCK, BEFORE ANYTHING IS INSTALLED. Windows with RealTimeIsUniversal unset reads the hardware
# clock as LOCAL time, so guest_UTC = RTC_content - guest_TZ_offset. What the RTC holds depends on
# the qube's `timezone` feature, and the branches have opposite signs (both measured 2026-09-25):
# localtime -> RTC is dom0 local -> dom0_off - guest_off; UNSET -> RTC is true UTC -> -guest_off.
# Only the UNSET branch puts a guest BEHIND real UTC, which is what makes a CI-minted catalog
# not-yet-valid. Measured that day on the German 25H2 subject (guest +2, feature unset): 2 h
# behind, the xenvif catalog rejected as NOT YET VALID (setupapi.dev.log, 0x800B0101), drvinst at
# 0.125 s of CPU until this harness's 1500 s deadline fired.
#
# THE ROOT CAUSE WAS THIS SCRIPT: the create path above set only `os Windows` and cloned the
# VOLUMES, so the subject never inherited the golden's timezone=localtime and differed from its
# own golden in exactly the variable that decides the failure. That is fixed at the create path;
# this sync stays as the belt, because a right clock is cheap to assert and a wrong one costs 25
# silent minutes. An earlier version of this comment stated the UNSET branch as the whole
# mechanism, which is wrong - a guest with timezone=localtime is AHEAD and cannot trip it.
# It stayed invisible for six weeks because the English images pin TimeZone=UTC, where guest_off
# is 0 and no branch can put the guest behind its own certificates.
#
# qtest synctime has existed since 2026-08-11 with "call this after every VM start" in its own
# comment and had NO callers. This is the caller. The installer now also refuses a package its
# clock says is not yet valid, so a skew here fails fast and named instead of hanging - but the
# harness should not be handing it a broken clock in the first place.
if _cc=$(clock_correct "$SUBJECT" 120 2>&1); then
  log "guest clock verified before install: $(printf '%s' "$_cc" | tr '\n' ' ')"
else
  log "[WARN] $(printf '%s' "$_cc" | tr '\n' ' ') - a driver catalog may be refused as not-yet-valid"
fi

# ENTRY PRECONDITIONS, asserted on the SAME signals the verify uses (experimenter 5b), so that
# "it changed" is decidable afterwards. Missing data fails - never reads as "absent".
qwt_probe(){ # -> "QWTPRODUCTS=<n> QWTVERS=<v1,v2>" (MSI product registrations, the installer's
  # own upgrade-vs-clean signal; the ITL Version key is NOT that signal - matrix.sh qwt_products)
  local a out
  for a in 1 2 3 4 5; do
    out=$(grun "powershell -NoProfile -Command \"\$v=@(); foreach(\$k in @('HKLM:\\SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\*','HKLM:\\SOFTWARE\\WOW6432Node\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\*')){foreach(\$p in Get-ItemProperty \$k -ErrorAction SilentlyContinue){if(\$p.DisplayName -like '*Qubes Windows Tools*'){\$v+=[string]\$p.DisplayVersion}}}; Write-Host ('QWTPRODUCTS='+\$v.Count+' QWTVERS='+(\$v -join ','))\"" 60 \
          | grep -aoE 'QWTPRODUCTS=[0-9]+ QWTVERS=[0-9.,]*' | tail -1)
    [ -n "$out" ] && { echo "$out"; return 0; }
    [ "$a" -lt 5 ] && sleep 15
  done
  return 1
}
agent_sha(){ # -> installed gui-agent.exe sha256 (lowercase, 64 hex), hashed ON THE GUEST now
  local a out
  for a in 1 2 3; do
    out=$(grun "cmd /c certutil -hashfile \"$AGENT_PATH\" SHA256" 60 | tr -d ' ' | grep -aoiE '^[0-9a-f]{64}$' | head -1 | tr 'A-F' 'a-f')
    [ -n "$out" ] && { echo "$out"; return 0; }
    [ "$a" -lt 3 ] && sleep 10
  done
  return 1
}
entry=$(qwt_probe) || finish 1 "TERMINAL: INVALID-INSTRUMENT - could not read the QWT product registrations at entry"
ENTRY_N=${entry#QWTPRODUCTS=}; ENTRY_N=${ENTRY_N%% *}; ENTRY_VERS=${entry#*QWTVERS=}
[ "$ENTRY_N" -ge 1 ] 2>/dev/null || finish 1 "TERMINAL: INVALID-PRECONDITION - $SUBJECT carries NO installed QWT (QWTPRODUCTS=$ENTRY_N); $GOLDEN is not a QWT golden"
ENTRY_SHA=$(agent_sha) || finish 1 "TERMINAL: INVALID-INSTRUMENT - could not hash $AGENT_PATH at entry"
log "entry: QWT products=$ENTRY_N versions=$ENTRY_VERS agent=${ENTRY_SHA:0:12}"
# The exact defect this rewrite exists for: with the old prime-run path the "upgraded" guest kept
# the golden's binary. If the golden ALREADY carries the package's agent, nothing this run does
# can be told apart from doing nothing - refuse rather than report a vacuous PASS.
[ "$ENTRY_SHA" != "$ASHA" ] || finish 3 "REFUSED: INVALID-PRECONDITION - $GOLDEN already carries the package's gui-agent (${ASHA:0:12}); an upgrade from it would be unmeasurable"
for v in ${ENTRY_VERS//,/ }; do
  ver_gt "$PVCORE" "$(vercore "$v")" || finish 3 "REFUSED: INVALID-PRECONDITION - entry carries QWT $v, not strictly older than package $PVCORE (would be uninstall-first, not an upgrade)"
done

# LOCATE THE DISC BY CONTENT, never by an assumed letter, and check its provenance AS THE GUEST
# SEES IT - a plausible stale medium has voided a cell before (matrix.sh locate_release_disc).
RELDISC=
for a in 1 2 3 4 5 6; do
  sleep 5
  d=$(grun 'cmd /c for %d in (D E F G H I J K L M N) do @if exist %d:\install.cmd if exist %d:\MANIFEST.json echo RELDISC=%d:' 60 \
      | grep -ao 'RELDISC=[D-N]:' | head -1 | cut -d= -f2)
  [ -n "$d" ] && { RELDISC=$d; break; }
done
[ -n "$RELDISC" ] || finish 1 "TERMINAL: no drive carries install.cmd + MANIFEST.json - the CD did not reach the guest (start log: $OUT/cdboot.out)"
got=$(grun "cmd /c type $RELDISC\\MANIFEST.json" 60 | grep -a 'driver_repo_commit' | grep -ao '[0-9a-f]\{40\}' | head -1)
[ "${got:0:12}" = "${RELEASE_SHA:0:12}" ] || finish 1 "TERMINAL: disc at $RELDISC was built from '${got:-unreadable}', expected ${RELEASE_SHA:0:12} - refusing to install from it"
ok "release disc verified at $RELDISC (driver_repo_commit ${got:0:12})"

if [ "$STAGE_TO_C" = 1 ]; then
  # The tree goes to C: and install.cmd is run from THERE. Asserted, not assumed: a partial copy
  # would make this arm fail for a reason that has nothing to do with the hypothesis.
  grun "cmd /c rmdir /s /q C:\\qwtstage 2>nul & mkdir C:\\qwtstage & xcopy /e /i /y $RELDISC\\* C:\\qwtstage\\" 300 >/dev/null
  _n=$(grun 'cmd /c dir /s /b C:\qwtstage | find /c ":"' 60 | grep -ao '[0-9]\+' | tail -1)
  _have=$(grun 'cmd /c if exist C:\qwtstage\install.cmd echo STAGED' 60 | grep -ao STAGED | head -1)
  [ "$_have" = STAGED ] || finish 1 "TERMINAL: --stage-to-c copied no install.cmd to C:\qwtstage (files seen: ${_n:-0})"
  log "staged to C:\qwtstage (${_n:-?} files) - install.cmd will run from C:, the disc stays attached but unread"
  RELDISC='C:\qwtstage'
fi

# =============================================================================================
# 4. INSTALL FROM THE DISC, and wait for it with three exits
# =============================================================================================
# RUN MARKER, not deletion: the guest log cannot be reliably deleted (boot tasks append to it),
# so a unique marker is appended and ONLY what follows it is graded (matrix.sh run_install).
E2E_MARK="E2EMARK-$(date -u +%Y%m%d%H%M%S)-$$"
grun "cmd /c echo $E2E_MARK >> $GLOG & del /f /q C:\\qwt-install.log 2>nul & echo MARKED" 60 >/dev/null
# SELF-MATCH-SAFE: `qtest run` echoes the prompt line WITH THE COMMAND ON IT, and that line
# contains both PRESENT and ABSENT - a bare `grep | head -1` reads PRESENT off the echo every
# time and can never fail. Strip the echo first, then take the guest's own answer.
seen=$(grun "cmd /c findstr /c:\"$E2E_MARK\" $GLOG >nul 2>&1 && echo PRESENT || echo ABSENT" 60 | _shell_echo_strip | grep -ao 'PRESENT\|ABSENT' | tail -1)
# RETRY WHILE THE GUEST IS EXECUTING. A silent guest is not a dead one: on 2026-09-14 this line
# got 'no answer' and killed the run as TERMINAL while the guest measured cpu_time +66935 / 20 s -
# busy, mid-upgrade - and that took BOTH feature tests down with it (crop-before-map then reported
# "no gui-agent log" against a guest whose upgrade had been abandoned). Same defect as the install
# watcher's 300 s rule, fixed in eef3c5b: a timeout is not a failure until cpu_time is FLAT.
if [ "$seen" != PRESENT ]; then
  for _mtry in 1 2 3 4 5 6; do
    if w_cpu_moving "$SUBJECT" 15; then
      say "  run marker: no answer yet, but the guest IS EXECUTING (cpu_time moving) - retry $_mtry/6"
    else
      say "  run marker: no answer and cpu_time FLAT - the guest is not executing"
      break
    fi
    grun "cmd /c echo $E2E_MARK >> $GLOG & echo MARKED" 60 >/dev/null
    seen=$(grun "cmd /c findstr /c:\"$E2E_MARK\" $GLOG >nul 2>&1 && echo PRESENT || echo ABSENT" 60 | _shell_echo_strip | grep -ao 'PRESENT\|ABSENT' | tail -1)
    [ "$seen" = PRESENT ] && { say "  run marker: written on retry $_mtry"; break; }
  done
fi
[ "$seen" = PRESENT ] || finish 1 "TERMINAL: could not write the run marker into $GLOG (got '${seen:-no answer}') - this run could not be told apart from the golden's own install"
# Seed the LOCAL cumulative tail with the marker: the installer emits ~120 lines, so the marker
# scrolls out of every 15-line sample and would never reach the tail on its own - the slice
# below then finds nothing and the RESULT exit is unreachable (measured twice in matrix.sh).
echo "$E2E_MARK" >> "$OUT/install.tail"
log "run marker $E2E_MARK"
# No /reboot: the installer then ends with "No reboot from here" and THIS script owns both cold
# boots (deterministic, and the RESULT trailer is on disk before anything restarts).
# ARM THE MODULE-BASE RECORDER FIRST. Measured 2026-09-22: this harness stalled mid-install
# (qrexec dead 358 s, two vCPUs spinning), dom0's debug-keys capture DID produce guest RIPs - and
# they were UNRESOLVABLE, because Windows re-randomises module bases every boot and no table had
# been recorded for THAT boot. matrix.sh has armed this before every install since 2026-09-10;
# this harness never did, and it is where the stall actually recurs. A raw RIP nobody can resolve
# is the same as no capture at all.
# THE ENTRY CONFIGURATION, captured before the install touches anything. A machine-built matrix
# over all 35 surviving run logs could not tell the stalled run from the 33 clean ones - every
# recorded field was constant (Jev: corpus_can_discriminate 0.08, necessary_candidate=
# nothing-in-this-corpus 0.85, what_to_record=guest-config-snapshot 1.00). Without this, the next
# occurrence is as incomparable as the last one. Non-fatal: a snapshot that fails is logged, not
# treated as a reason to abandon the run.
# STALL_REPRO=1 marks a pass whose purpose is to reproduce a recorded failure. Such a pass is
# gated: if the candidate differs from the reference on a dimension the reference actually
# recorded, it is ABORTED rather than spent (owner, 2026-09-22 - 49 attempts were spent without
# anyone checking). The gate also records how faithful the pass can claim to be at all.
if [ "${STALL_REPRO:-0}" = 1 ]; then
  if ./mgmt/harness/stall-repro-gate.sh "$SUBJECT" "$OUT" "${STALL_REF:-mgmt/reference/stall-20260922.json}" "${STALL_REPRO_INVOKED_BY:-a bare quick-upgrade, not through any feature test}" \
       "$(printf '{"golden":"%s","entry_qwt":"%s","entry_agent":"%s","package":"%s","read_from":"%s","cd_boot":true,"subject":"%s"}' \
          "$GOLDEN" "${ENTRY_VERS:-unknown}" "${ENTRY_SHA:0:12}" "${PV:-unknown}" "$RELDISC" "$SUBJECT")" >>"$OUT/stall-gate.log" 2>&1; then
    log "stall-repro gate: PASS MAY RUN - $(cat "$OUT/REPRO-FIDELITY.txt" 2>/dev/null)"
  else
    grc=$?
    log "[WARN] stall-repro gate REFUSED (rc=$grc): $(tail -2 "$OUT/stall-gate.log" | tr '\n' ' ')"
    finish 3 "REFUSED: this pass is not the reference situation - correct it instead of spending the run (see $OUT/stall-gate.log)"
  fi
fi

./tools/guest-config-snapshot.sh "$SUBJECT" "$OUT" entry >>"$OUT/snapshot.log" 2>&1 \
  && log "entry guest-config snapshot: $OUT/guest-config-entry.txt" \
  || log "[WARN] entry guest-config snapshot failed - see $OUT/snapshot.log (the run continues)"

if VM="$SUBJECT" OUT="$OUT/modbases" ./mgmt/harness/arm-module-bases.sh >>"$OUT/armlog.txt" 2>&1; then
  log "module-base recorder armed BEFORE the install (a stall's RIP will resolve to driver+offset)"
else
  log "[WARN] module-base recorder NOT armed - a stall here would leave a raw, unresolvable RIP"
fi
# THIS LINE USED TO LIE. It printed "install.cmd launched" unconditionally, so a run where the
# guest stopped answering DURING the launch call read as a run where the installer was working -
# which is exactly how the 2026-09-22 stall was mis-framed all day as a PV-driver-replacement hang,
# and how 16 A/B runs and 33 aging cycles came to test a premise the evidence never supported.
# The launch call's own outcome is now stated, because "the call returned" and "the call timed out"
# are different facts about different failures.
# ---- DELIBERATE CLOCK SKEW (test injection, OFF by default) -------------------------------
# SKEW_CLOCK_HOURS=<n> pushes the guest's clock n hours BACKWARDS immediately before the launch,
# to exercise the installer's refusal path on purpose. It exists because the sync above means the
# healthy path will never reach that refusal again: a guard that is only ever run on the good path
# is a guard nobody has seen work (Jev, 2026-09-25: deploy the clock gate, but
# "build-and-deploy-but-force-the-refusal", 0.92).
#
# It is an INJECTION and it is switchable, per the experimenter rule: 0/unset runs the control.
# The guest's own clock is read before and after, so the injection is timestamped by the same
# clock the code under test consults - a previous campaign was voided by an injection timestamped
# on the wrong clock and fired before the code under test even started.
if [ "${SKEW_CLOCK_HOURS:-0}" != "0" ]; then
  _before=$(grun "powershell -NoProfile -Command \"[DateTime]::UtcNow.ToString('o')\"" 60 | tr -d '\r' | grep -aoE '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.]+Z?' | tail -1)
  grun "powershell -NoProfile -Command \"Set-Date (Get-Date).AddHours(-${SKEW_CLOCK_HOURS})\"" 60 >/dev/null
  _after=$(grun "powershell -NoProfile -Command \"[DateTime]::UtcNow.ToString('o')\"" 60 | tr -d '\r' | grep -aoE '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.]+Z?' | tail -1)
  if [ -z "$_before" ] || [ -z "$_after" ] || [ "$_before" = "$_after" ]; then
    finish 3 "REFUSED: SKEW_CLOCK_HOURS=$SKEW_CLOCK_HOURS was requested but the guest clock did not move (before='$_before' after='$_after') - the cell would have measured the HEALTHY path and called it the skewed one"
  fi
  log "INJECTED clock skew -${SKEW_CLOCK_HOURS}h: guest UTC $_before -> $_after (this cell tests the REFUSAL path)"
  echo "SKEW_INJECTED hours=$SKEW_CLOCK_HOURS before=$_before after=$_after" > "$OUT/clock-skew-injection.txt"
fi

# ---- THE LAUNCH, HARDENED (2026-09-26) -------------------------------------------------------
# A fire-and-forget `start /min` should return in well under a second. On 2026-09-26 it did not:
# the guest wedged DURING the call, the call timed out at 60 s, and this harness's own words were
# "NOTHING about whether the installer ran is inferable from here" - so a full cycle bought no
# information at all, against a fault that is known to be INTERMITTENT and has been open for weeks.
#
# It IS inferable. $E2E_MARK was appended to $GLOG immediately before this point, so "did
# install.cmd start" is exactly "does $GLOG carry installer lines AFTER that marker". This block
# therefore launches, and if the CALL does not return it waits (bounded by STALL_SECS) for qrexec
# to answer again, ASKS the installer's own log, and relaunches only when the answer is a measured
# no. A guest that never answers again is left to the watch loop below, which captures the
# specimen - that path is deliberately unchanged.
#
# Jev, 2026-09-26, on what to do after the wedge: harden-the-launch-path 0.74, ahead of
# retry-unchanged-fresh-clone 0.15 and retry-at-2-vcpus 0.06 (changing the guest's vCPU count was
# separately judged to CONFOUND the acceptance, 0.72).
# ONE relaunch, not three. The relaunch branch fired for the first time on 2026-09-26 and was WRONG:
# it hit a healthy installer's mutex, the installer refused the second instance, and the deploy FAILED
# because of the recovery meant to save it. A recovery that can damage the thing it recovers gets one
# chance, after two independent confirmations, not three attempts.
LAUNCH_TRIES=${LAUNCH_TRIES:-2}

# Pure text predicate so it can be driven offline, both ways, without a guest:
# tools/tests/launch-determination-selftest.sh. Marker on $1, log body on stdin.
log_has_progress_after(){ [ "$(sed -n "/$1/,\$p" | grep -acE '^[0-9]{4}-[0-9]{2}-[0-9]{2}|^=== RESULT ===')" -gt 0 ]; }
# The lines after the LAST occurrence of this run's marker in a file (nothing if it never occurs).
# Byte-wise (LC_ALL=C): the German guest's log is not UTF-8.
after_last_mark(){ LC_ALL=C awk -v m="$E2E_MARK" 'index($0, m) { buf = ""; seen = 1; next } seen { buf = buf $0 "\n" } END { printf "%s", buf }' "$1"; }

# 0 = the installer is running; 1 = it is not; 2 = cannot tell (guest not answering)
installer_started(){
  w_alive "$SUBJECT" || return 2
  # THE MUTEX IS THE AUTHORITATIVE ANSWER, AND IT IS CHECKED FIRST. The installer holds
  # Global\QwtImprovedSetup for its whole run INCLUDING its startup, before it has written a single
  # line past the marker. Checking only the log therefore returned "not started" during that window,
  # and the relaunch below then hit the mutex; the installer refused the second instance, wrote
  # RESULT ok:false, and the deploy FAILED - caused by the very recovery meant to save one. Measured
  # 2026-09-26 on win11de-led6: 8 passed, 1 failed, with the installed agent hash nevertheless
  # matching the package. An empty or unreadable answer falls through to the log check rather than
  # being read as "not running", because that is the mistake this whole block exists to stop making.
  local held
  held=$(grun "powershell -NoProfile -Command \"try{[void][System.Threading.Mutex]::OpenExisting('Global\\QwtImprovedSetup');'MUTEXHELD'}catch{'MUTEXFREE'}\"" 60 | grep -aoE 'MUTEXHELD|MUTEXFREE' | head -1)
  if [ "$held" = MUTEXHELD ]; then
    log "  the installer holds Global\\QwtImprovedSetup - it IS running"
    return 0
  fi
  # A PROCESS IS ALSO EVIDENCE, and the mutex alone is not enough: the installer may not have created
  # it yet at the instant we look, which is the same race in a different place. Jev rated the
  # mutex-only fix `harness_fix_sufficient` **0.38**, so all three signals must agree before this
  # function will say "not running".
  local proc
  proc=$(grun "powershell -NoProfile -Command \"if(Get-Process msiexec,powershell,cmd -ErrorAction SilentlyContinue | Where-Object { \$_.Path -and \$_.Path -notmatch 'run-in-session' } ){'PROCBUSY'}else{'PROCIDLE'}\"" 60 | grep -aoE 'PROCBUSY|PROCIDLE' | head -1)
  if [ "$proc" = PROCBUSY ]; then
    log "  an installer-capable process is running - treating the installer as RUNNING"
    return 0
  fi
  local body
  body=$(grun "cmd /c powershell -NoProfile -Command \"if(Test-Path '$GLOG'){Get-Content '$GLOG' -Tail 400}\"" 90)
  printf '%s\n' "$body" | log_has_progress_after "$E2E_MARK" && return 0
  # NOT STARTED is only returned when ALL THREE say so: no mutex, no installer-capable process, and
  # no log progress past this run's marker. An unreadable probe leaves at least one of them silent,
  # and the caller confirms a second time 30 s later before acting on it.
  if [ -z "$proc" ]; then
    log "  the process probe returned nothing - cannot tell, not calling this 'not started'"
    return 2
  fi
  return 1
}

if [ "$USER_INSTALL" = 1 ]; then _iargs="'/noautologon'"; _ishow='without /auto'; else _iargs="'/auto','/autologon:qubes'"; _ishow='/auto'; fi
_lrc=1; _att=0
while [ "$_att" -lt "$LAUNCH_TRIES" ]; do
  _att=$(( _att + 1 ))
  _lt0=$(date +%s)
  # NO INHERITED HANDLES (2026-09-27). Without this, install.cmd inherits this call's stdout pipe, so the
  # launch's qrexec-wrapper stays alive for the WHOLE install - a live vchan that exists only on this rig
  # (a user double-clicks the installer) and that the installer's own service stop then tears down
  # mid-install. `cmd /c start ... <nul >nul` (d3fe180) did NOT prevent it: `start` passes every
  # inheritable handle whatever the redirection, and the call still died at the stop on win11de-v3/-v4
  # (rc=255 after 51-55 s). Start-Process goes through ShellExecute, which inherits no handles, so the
  # call returns as soon as the launch is done.
  grun "powershell -NoProfile -Command \"Start-Process -WindowStyle Minimized -FilePath '$RELDISC\\install.cmd' -ArgumentList $_iargs\"" 60 >/dev/null
  _lrc=$?
  _lel=$(( $(date +%s) - _lt0 ))
  if [ "$_lrc" = 0 ]; then
    log "install.cmd $_ishow launch call RETURNED in ${_lel}s from $RELDISC (attempt $_att/$LAUNCH_TRIES) - the guest was answering when it did (deadline ${DEADLINE}s, stall ${STALL_SECS}s)"
    break
  fi
  log "install.cmd $_ishow launch call DID NOT RETURN (rc=$_lrc after ${_lel}s, attempt $_att/$LAUNCH_TRIES) from $RELDISC - the guest stopped answering DURING the launch; determining whether it ran anyway"
  _w0=$(date +%s); _verdict=2
  while [ $(( $(date +%s) - _w0 )) -lt "$STALL_SECS" ]; do
    installer_started; _verdict=$?
    [ "$_verdict" != 2 ] && break
    sleep 20
  done
  case "$_verdict" in
    0) log "  DETERMINED: the installer IS running - $GLOG carries lines past $E2E_MARK. The CALL timed out; the install did not. Proceeding to the watch loop."
       _lrc=0; break ;;
    1) # CONFIRM IT TWICE, 30 s APART, before touching anything. A single negative observation is
       # what produced the wrong relaunch; the installer's own startup window is seconds wide.
       log "  the installer appears absent - confirming again in 30 s before any relaunch"
       sleep 30
       installer_started; _second=$?
       if [ "$_second" != 1 ]; then
         log "  DETERMINED on the second look: the installer IS running (or unreadable) - NOT relaunching"
         _lrc=0; break
       fi
       log "  DETERMINED TWICE: the installer did NOT start (no mutex, no installer process, no lines past $E2E_MARK) - relaunching once" ;;
    *) log "  qrexec did not answer within ${STALL_SECS}s - this is the stall, not a launch failure; handing to the watch loop, which captures the specimen"
       break ;;
  esac
done

# Exits: RESULT (trailer after the marker) | HALTED (guest rebooted itself) | RECOVERY (terminal)
# | STALLED (no new log lines for STALL_SECS while alive, OR qrexec unanswering for STALL_SECS)
# | DEADLINE.
# There is deliberately NO "QUIET" exit (audit 2026-09-08, finding at the old line 373). It used
# to read "qrexec gone + CPU < 15 for 3 reads" as "the install finished" and went straight into
# the cold boots. That state is indistinguishable from an installer parked on a modal inside
# msiexec (driver-trust prompt, a reboot prompt that slipped the suppressor, a PnP dialog): CPU
# idle, qrexec down, nobody clicking - Install-QwtImproved.ps1 documents exactly that case
# (27.9 min idle on a 'Windows Security' prompt). Rebooting there is the mid-install restart the
# installer spends hundreds of lines avoiding, the post-boot grading then blames the instrument
# (no RESULT trailer -> INVALID-INSTRUMENT) and the dialog - the evidence - is gone. Measured on
# this rig (11/11 upgrade runs, 2026-09-06..08): qrexec drops for ~60 s while the MSI replaces
# the agent and COMES BACK on its own, and the RESULT trailer is then read over it - so the
# positive-evidence exit is the real completion path and QUIET never fired. CPU is now logged
# only; a guest that stays unreachable for STALL_SECS is a STALL with the guest LEFT RUNNING.
phase=""; t0=$(date +%s); last=-1; lastchange=$t0; lastalive=$t0; quiet=0; shots=0
# Was there ever an agent to lose? Without this the unreachable branch cannot tell a lost channel
# from one that never existed.
qrexec_ever=0
# This run's bytes in the installer's mirrored log, and when they last grew. Reported at the stall,
# never a suppressor of it.
MIRROR_SEEN=0; MIRROR_GREW=$t0
while :; do
  sleep 20
  el=$(( $(date +%s) - t0 ))
  st=$(w_state "$SUBJECT")
  if [ "$st" = Halted ]; then log "  t+${el}s guest HALTED (rebooted itself)"; phase=HALTED; break; fi
  # ONE PROBE FOR THE WHOLE POLL. This is a `while :; do sleep 20` loop, so the bounded form
  # abandoned one qrexec request every 20 s for the life of the wait, and the guest reports each
  # abandonment as InitVchan: QGAVCHANFAIL. Same shape as the install wait in e2e-wait.sh: start
  # once, poll, and re-start only once the previous call has ENDED.
  if [ -z "${_qu_pid:-}" ]; then _qu_out=$(mktemp); _qu_pid=$(w_alive_start "$SUBJECT" "$_qu_out"); fi
  w_alive_poll "$_qu_pid" "$_qu_out"; _qu_rc=$?
  if [ "$_qu_rc" = 1 ]; then rm -f "$_qu_out"; _qu_out=$(mktemp); _qu_pid=$(w_alive_start "$SUBJECT" "$_qu_out"); fi
  if [ "$_qu_rc" = 0 ]; then
    rm -f "$_qu_out"; _qu_pid=""
    # Latch before any break/continue below: those exits are the genuine losses of reachability.
    qrexec_ever=1
    quiet=0; lastalive=$(date +%s)
    n=$(grun "cmd /c powershell -NoProfile -Command \"if(Test-Path '$GLOG'){(Get-Content '$GLOG').Count}else{0}\"" 90 | grep -aE '^[0-9]+$' | head -1)
    n=${n:-0}
    if [ "$n" -ne "$last" ]; then
      last=$n; lastchange=$(date +%s)
      grun "cmd /c powershell -NoProfile -Command \"if(Test-Path '$GLOG'){Get-Content '$GLOG' -Tail 15}\"" 60 \
        | grep -aE '^[0-9]{4}-[0-9]{2}-[0-9]{2}|^=== RESULT ===|^E2EMARK-' >> "$OUT/install.tail" || true
      awk '!seen[$0]++' "$OUT/install.tail" > "$OUT/install.log.tmp" && mv -f "$OUT/install.log.tmp" "$OUT/install.log"
      log "  t+${el}s $n log lines | $(tail -1 "$OUT/install.log" 2>/dev/null | cut -c1-110)"
      # AFTER THE LAST MARKER, NOT THE FIRST (2026-09-27). install.tail is seeded with $E2E_MARK as a
      # local header, and each poll appends the guest log's last 15 lines - which on the first poll still
      # hold the golden's OWN earlier lines, ending in its old RESULT, and then the guest's copy of the
      # marker. Sliced from the FIRST marker (the header), that old RESULT counted as this run's: on
      # win11de-v7 the harness declared the install done at t+20s on a trailer dated 2026-09-16 and
      # rebooted the guest mid-install. The old launch hid it (its call hung ~55 s, so the first window
      # was already all new lines); the Start-Process launch returns in 3 s. The guest's marker is the
      # LAST occurrence, and any window holding old lines holds it too. Checked on v5/v6/v7 evidence:
      # 1/1/0 RESULTs found (the v7 one was the stale trailer).
      if after_last_mark "$OUT/install.log" | grep -qa '^=== RESULT === {'; then phase=RESULT; break; fi
    elif [ $(( $(date +%s) - lastchange )) -ge "$STALL_SECS" ]; then
      # A QUIET LOG IS NOT A DEAD GUEST. Gating is sound on THIS branch and only here: it runs
      # under w_alive, so the guest ANSWERS qrexec and "executing" genuinely means working - a
      # spin-wedged guest answers nothing (see the unreachable branch below, which must NOT gate).
      # Without this, a long silent MSI phase is reported as a wedge. DEADLINE still bounds the
      # loop, so resetting the stall clock cannot hang here.
      cs=$(w_cpu_state "$SUBJECT" 20)
      case "${cs%% *}" in
        FLAT)
          log "  STALLED - $n log lines unchanged for ${STALL_SECS}s AND cpu_time FLAT over the sample, guest alive, screen=$(w_screen "$SUBJECT" stall "$OUT")"
          phase=STALLED; break ;;
        MOVING)
          log "  t+${el}s $n log lines unchanged for ${STALL_SECS}s, qrexec answers and cpu_time ADVANCED ${cs#* } - working, not stalled; clock reset"
          lastchange=$(date +%s) ;;
        *)
          # Not a measurement. Must not manufacture a stall, must not be logged as one either.
          log "  t+${el}s $n log lines unchanged for ${STALL_SECS}s; qrexec answers but cpu_time UNREADABLE - not proven stopped, so not called a stall; clock reset"
          lastchange=$(date +%s) ;;
      esac
    fi
    grun "cmd /c powershell -NoProfile -Command \"if(Test-Path C:\\qwt-install.log){Get-Content C:\\qwt-install.log -Tail 40}\"" 90 > "$OUT/msi.log.new" || true
    [ -s "$OUT/msi.log.new" ] && mv -f "$OUT/msi.log.new" "$OUT/msi.log" || rm -f "$OUT/msi.log.new"
  else
    # NULL-separated stats stream: newline the separators or values run together (3 -> "31").
    cpu=$(printf '' | timeout 10 qrexec-client-vm "$SUBJECT" admin.vm.Stats 2>/dev/null | tr '\0' '\n' \
          | awk '/^cpu_usage_raw$/{getline v; if(v+0>m)m=v+0; n++} END{if(n==0)print 9999; else print m}')
    if [ "${cpu:-9999}" -lt 15 ] 2>/dev/null; then quiet=$((quiet+1)); else quiet=0; fi
    unreach=$(( $(date +%s) - lastalive ))
    # cpu/quiet are LOGGING AIDS ONLY - never an exit (see the block comment above the loop).
    # READ THE LOG VOLUME. qrexec being down is EXACTLY the case the secondary volume exists for:
    # mtools reads it on the host with the guest running, wedged or Halted, nothing detached and
    # nothing asked of the guest. This used to log "cause UNKNOWN - this sampler cannot see why" on
    # every sample of the MSI's silent window - four such lines in one upgrade - while the volume
    # holding the answer was already attached by this very script (owner, 2026-10-14: "you were
    # supposed to put logs on readable external volume"). A sampler that says UNKNOWN while the
    # answer is on a volume it attached is not reporting, it is guessing.
    lastknown=""
    if [ -n "${LOGVOL_IMG:-}" ]; then
      if logvol_pull "$LOGVOL_IMG" "$OUT/logvol-live" >>"$OUT/logvol-live.out" 2>&1; then
        # ---- QREXECGAPWITNESS-BEGIN  (driven by tools/tests/qrexec-gap-witness-selftest.sh)
        # NEWEST-FIRST UNTIL A LINE IS FOUND - not "the newest file, or nothing".
        # MEASURED 2026-10-22 on win11de-uc: the volume read FINE (logvol_pull recovered 120 files
        # and returned 0; it only fails at zero files), but the single newest *.log was one the MSI
        # had just created and not yet written to, so `grep -a .` yielded nothing, $lastknown went
        # empty, and the ERROR branch below announced "the log volume could not be read (no volume
        # attached, or mtools found nothing)" about a volume that had just handed over 120 files.
        # That false line then failed this run's own sweep gate - rc=3 over an install that had
        # verified 11 of 11 checks. A freshly created, still-empty log is the NORMAL state while the
        # MSI restarts our services, so the answer is the first non-empty line among the newest few.
        # Bounded at 10 files so a poll never walks a volume with 150 logs on it.
        lastknown=$(find "$OUT/logvol-live/files" -type f -name '*.log' -printf '%T@ %p\n' 2>/dev/null \
                    | sort -rn | head -10 | cut -d' ' -f2- \
                    | while IFS= read -r lf; do
                        ln=$(grep -a . "$lf" 2>/dev/null | tail -1)
                        [ -n "$ln" ] && { printf '%s' "$ln"; break; }
                      done | cut -c1-110 | tr -d '[]')
        # ---- QREXECGAPWITNESS-END
        # ---- MIRRORWITNESS-BEGIN
        # The installer's own log, read host-side. The reachable branch fetches it over qrexec, and
        # ADR-boot 2 holds qrexec closed for exactly the device work it describes, so there that fetch
        # returns only the run marker. Bytes past MIRROR_PRE are this run's. Reports only - it does
        # not end the wait.
        _mf=$(find "$OUT/logvol-live/files" -type f -name "$MIRROR_NAME" -printf '%s %p\n' 2>/dev/null | sort -rn | head -1)
        if [ -n "$_mf" ]; then
          _mine=$(( ${_mf%% *} - MIRROR_PRE )); [ "$_mine" -lt 0 ] && _mine=0
          if [ "$_mine" -gt "$MIRROR_SEEN" ]; then MIRROR_SEEN=$_mine; MIRROR_GREW=$(date +%s); fi
          tail -c "+$(( MIRROR_PRE + 1 ))" "${_mf#* }" > "$OUT/install-mirror.log" 2>/dev/null || : > "$OUT/install-mirror.log"
        fi
        # ---- MIRRORWITNESS-END
      fi
    fi
    if [ -n "$lastknown" ]; then
      # TWO LINES, AND THE COVERED CASE IS NOT ERROR-SHAPED. This was one [WARN] carrying the guest's
      # last log line, and it could not be dispositioned by anything (SWEEPWARNUNLEDGERABLE): the
      # durations defeated the gate's number rule, the embedded guest line differs every run, and
      # `cut -c1-110` shifted with the duration digits so even the same guest line truncated
      # differently. A blocking gate plus an unledgerable message fails every clean run for ever.
      #
      # IT IS ALSO NOT A WARNING. This branch is reached only when the volume read SUCCEEDED, i.e.
      # qrexec is down during the MSI's own silent window - which this script's own stall comment
      # below calls expected - AND we are holding the answer. The failing case is the ERROR branch
      # two lines down, and the real detector for a guest that is actually gone is the stall clock
      # at STALL_SECS, which is untouched. Nothing is demoted that can fail.
      #
      # AND THE PAYLOAD CANNOT FORGE A LEVEL: `tr -d '[]'` above strips the brackets, and every
      # alternative in the gate's LEVELS regex needs a literal ']'. Without that, a guest whose last
      # log line was an ERROR made THIS line declare an error that was the guest's, as the harness's.
      log "  t+${el}s no qrexec for ${unreach}s; the guest's own log is readable host-side, so this silence is covered | cpu=${cpu} quiet=$quiet"
      log "  qrexec-gap witness (log VOLUME, host-side, guest untouched): ${lastknown}"
    else
      log "  [ERROR] t+${el}s no qrexec for ${unreach}s - and the log volume could not be read either (no volume attached, or mtools found nothing): THAT is the gap, not the silence | cpu=${cpu} quiet=$quiet"
    fi
    # The stall clock for an unreachable guest runs from the last qrexec ANSWER, not from the
    # last log-line change, so it cannot fire on the MSI's ~60 s silent window (STALL_SECS is
    # 300 by default); the same rule w_install applies for matrix.sh. A guest that answers
    # nothing for that long is left RUNNING as evidence - the modal, if that is what it is, is
    # still on its screen and its msiexec log tail is still in $OUT/msi.log.
    if [ "$unreach" -ge "$STALL_SECS" ]; then
      sc=$(w_screen "$SUBJECT" "unreachable-stall" "$OUT")
      # RECOVERY first: that screen is terminal however much CPU the guest burns behind it.
      [ "$sc" = RECOVERY ] && { log "  RECOVERY screen after ${unreach}s unreachable"; phase=RECOVERY; break; }
      # This branch must not call the ADR-boot 2 qrexec hold a wedge: through the device work an
      # unanswering agent is the designed state, and a guest that powered off left as HALTED above.
      # cpu_time is DOMAIN-WIDE and decides nothing in either direction - a low total can be two
      # vCPUs pegged while two sit at exactly zero. Per-vCPU deltas, VMX exit reasons and latched
      # vectors come from tools/wedge-vmcs.py over the bundle the failure branch captures.
      # Nothing here suppresses the stall: the mirror reports, the clock still fires at STALL_SECS.
      cs=$(w_cpu_state "$SUBJECT" 20)
      _mgrow=$(( $(date +%s) - MIRROR_GREW ))
      log "  ${unreach}s with no qrexec answer. Strong conjuncts: agent_ever=$qrexec_ever screen=$sc installer_bytes_this_run=$MIRROR_SEEN last_wrote=${_mgrow}s ago"
      log "  cpu_time over the sample: $cs - a DOMAIN-WIDE number, recorded as SHAPE only. It cannot decide a wedge in either direction: a low total can be two vCPUs pegged while two sit at exactly zero (measured 2026-10-29). Run tools/wedge-vmcs.py over the forensics bundle for the per-vCPU deltas and the exit reasons."
      if [ -s "$OUT/install-mirror.log" ]; then
        log "  the installer's own last line for THIS run (log VOLUME, host-side, guest untouched): $(grep -a . "$OUT/install-mirror.log" | tail -1 | cut -c1-140 | tr -d '[]')"
        if grep -qa '^=== RESULT === {' "$OUT/install-mirror.log"; then
          # Already reported: not an exit, but it changes which failure this is.
          log "  AND IT ALREADY REPORTED: $(grep -a '^=== RESULT === {' "$OUT/install-mirror.log" | tail -1 | cut -c1-200 | tr -d '[]')"
          log "  so the install CONCLUDED and the agent still did not come back: read that RESULT's svc_qrexec_* fields first. This is not an install that failed to run."
        fi
      fi
      if [ "$qrexec_ever" != 1 ]; then
        # No agent ever answered: nothing was lost, so this is a launch/install failure.
        log "  the agent NEVER answered in this run, so 'unreachable' is VACUOUS - there was no channel to lose. Treating this as a LAUNCH/INSTALL failure, not a wedge; no specimen captured. Read $OUT/install-mirror.log and $OUT/logvol-live first"
      else
        # The one state that earns a capture: answered, then stopped, and still Running.
        log "  REACHABILITY LOST: the agent answered earlier in this run and then stopped, and the guest is still Running. That is the failure state, and it is the only one this branch captures."
        log "  capturing the specimen automatically (dom0 forensics, then a memory image)"
        timeout 300 qrexec-client-vm dom0 "local.WinWedgeForensics+$SUBJECT" </dev/null \
          > "$OUT/forensics.tar" 2>"$OUT/forensics.err" \
          && log "    forensics -> $OUT/forensics.tar" \
          || log "    [WARN] dom0 forensics capture failed - see $OUT/forensics.err"
        if bash mgmt/harness/fetch-wedge-core.sh "$SUBJECT" "$OUT/guest.core" >>"$OUT/core.log" 2>&1; then
          log "    memory image -> $OUT/guest.core"
          log "    name the code: tools/core-module-list.py $OUT/guest.core --contains 0x<rip>"
        else
          log "    memory image NOT taken (see $OUT/core.log) - the forensics above still stand"
        fi
      fi
      phase=STALLED; break
    fi
  fi
  if [ $(( el / 60 )) -gt "$shots" ]; then
    shots=$(( el / 60 ))
    sc=$(w_screen "$SUBJECT" "install-t$el" "$OUT")
    [ "$sc" = RECOVERY ] && { log "  TERMINAL - recovery screen ($OUT/install-t$el.png)"; phase=RECOVERY; break; }
  fi
  [ "$el" -ge "$DEADLINE" ] && { phase=DEADLINE; break; }
done
case "$phase" in
  RESULT)   log "install wrote its RESULT trailer at t+${el}s" ;;
  HALTED)   log "guest halted during the install - its log is read after the boots below" ;;
  RECOVERY) finish 1 "TERMINAL: guest went to the recovery screen during the install - LEFT AS IS (evidence in $OUT)" ;;
  STALLED)  finish 1 "TERMINAL: install STALLED (no progress or no qrexec answer for ${STALL_SECS}s) - guest LEFT RUNNING as evidence ($OUT); NOT rebooted: a parked modal would look exactly like this" ;;
  DEADLINE) finish 2 "DEADLINE: ${DEADLINE}s with no install conclusion - guest LEFT RUNNING as evidence ($OUT)" ;;
esac

qu_keep_msi_log(){
  # PRESERVE THE MSI VERBOSE LOG, WHOLE. The installer already runs msiexec with /l*v! to
  # C:\qwt-install.log; this harness kept only a 40-line TAIL, so no run here contains a single
  # DIFXAPP line - measured 2026-09-22 across 18 runs. That turned a comparison against matrix's
  # upgrade cells (where the DIFx "uninstall phase required a reboot" warning appears in 2 of 2)
  # into MISSING DATA rather than a difference. Same fetch matrix.sh uses: encoded (escaped quotes
  # inside -Command fail silently) and boundary-marked, so a truncated transfer is detectable and
  # "no log" is distinguishable from broken quoting.
  local _msips _b64
  _msips=$(printf '%s\n' \
    "\$ErrorActionPreference='Stop'" \
    "if (Test-Path 'C:/qwt-install.log') {" \
    "  Write-Host 'MSIB64BEGIN'" \
    "  Write-Host ([Convert]::ToBase64String([IO.File]::ReadAllBytes('C:/qwt-install.log')))" \
    "  Write-Host 'MSIB64END'" \
    "} else { Write-Host 'MSIB64ABSENT' }")
  _b64=$(printf '%s' "$_msips" | python3 -c "import sys,base64;print(base64.b64encode(sys.stdin.read().encode('utf-16-le')).decode())")
  QTEST_VM=$SUBJECT timeout -k 5 300 ./tools/qtest run \
      "powershell -NoProfile -ExecutionPolicy Bypass -EncodedCommand $_b64" \
      2>/dev/null | tr -d '\r\0' > "$OUT/msi-b64.tmp"
  if grep -qa MSIB64END "$OUT/msi-b64.tmp" 2>/dev/null \
     && sed -n '/MSIB64BEGIN/,/MSIB64END/p' "$OUT/msi-b64.tmp" | grep -av 'MSIB64' | tr -d '\n' \
        | base64 -d > "$OUT/msi-verbose.log" 2>/dev/null \
     && [ -s "$OUT/msi-verbose.log" ]; then
    rm -f "$OUT/msi-b64.tmp"
    log "MSI verbose log preserved ($(wc -c <"$OUT/msi-verbose.log") bytes, $(grep -ac DIFXAPP "$OUT/msi-verbose.log") DIFXAPP lines)"
    if grep -qa "uninstall phase of this upgrade required a reboot" "$OUT/msi-verbose.log"; then
      log "  DIFx: the uninstall phase REQUIRED A REBOOT and the install phase continued anyway"
    fi
  elif grep -qa MSIB64ABSENT "$OUT/msi-b64.tmp" 2>/dev/null; then
    rm -f "$OUT/msi-b64.tmp"
    log "no MSI verbose log on the guest (C:\\qwt-install.log absent) - the guest ANSWERED, so this is not a transport failure"
  else
    log "[WARN] could not fetch the MSI verbose log - kept $OUT/msi-b64.tmp for inspection"
  fi
}
# Only when the install actually concluded with a RESULT is there a complete log to keep. On the user
# path the installer powers the guest off 2 s after its RESULT, so the log is kept after cold boot #2.
if [ "$phase" = RESULT ] && [ "$USER_INSTALL" != 1 ]; then qu_keep_msi_log; fi

# =============================================================================================
# 5. TWO REAL COLD BOOTS - boot #1 runs on the emulated disk, boot #2 re-binds xenvbd
#    (findings/install.md); a pending file swap also lands on #1. Never a live restart.
# =============================================================================================
dom0_sends_park(){ # $1=vm $2=label - the notification record, pulled while the guest is still up
  local out rc
  [ "${W_SKIP_DOM0_SENDS:-0}" = 1 ] && return 0
  [ -x tools/dom0-sends.sh ] || return 0
  out=$(mktemp "${TMPDIR:-/tmp}/dom0-sends-park.XXXXXX")
  timeout 300 bash tools/dom0-sends.sh "$1" "$2-$(date -u +%H%M%S)" --no-start > "$out" 2>&1
  rc=$?
  while IFS= read -r l; do log "  $l"; done < "$out"
  rm -f "$out"
  [ "$rc" = 0 ] || log "  [WARN] DOM0SENDSUNREAD $1: no record of what dom0 was told on this boot (rc=$rc)"
  return 0
}

# THE COLD-BOOT HALT MUST NOT ABORT OUR OWN SERVICE STARTS. qu_coldboot 2 halts the guest moments
# after cold boot #1's session comes up, while SCM may still be starting our automatic services.
# MEASURED 2026-11-11 (build 4.3.41.1270, supervision gate, win11r-sup), one guest's System log: the
# OS started 21:35:07.5, the session was seen 21:35:34, the halt began 21:35:42.4 (1074), and SCM
# logged 7000 "The QwtngNetSetup service failed to start ... did not respond to the start or control
# request in a timely fashion" at 21:35:44.2 - inside the shutdown, with no 7009. A start the halt
# aborted, which the sweep then counted as our error (Jev: line_class shutdown_aborted_pending_start
# 0.83, remedy harness_settle_wait 0.86). So the halt after a fresh boot first waits while a start of
# ours is still to come: an automatic service of ours that is Start Pending, or Stopped with 1077
# (ERROR_SERVICE_NEVER_STARTED - SCM has not tried it yet this boot). "Ours" is the sweep's own
# definition, $OurSvcRx in log-sweep-collect.ps1, read from there so the two cannot drift. A service
# that ran and stopped is not waited for - no halt can abort it, and the sweep grades its own events
# (7023/7024/7031/7034). Settled is said at INFO; no answer and the deadline are [WARN] lines this
# run's sweep-gate grades, and the halt goes ahead either way.
qu_ours_settled(){ # $1=vm $2=deadline seconds -> 0 settled, 1 a [WARN] line says why not
  local vm=$1 dl=$2 t0 rx ps st e pend other
  rx=$(sed -n "s/^\$OurSvcRx = '\(.*\)'\$/\1/p" mgmt/harness/log-sweep-collect.ps1 | head -1)
  if [ -z "$rx" ]; then
    log "  [WARN] QUSVCRX: no \$OurSvcRx line in mgmt/harness/log-sweep-collect.ps1 - the halt cannot wait for our services"
    return 1
  fi
  ps=$(cat <<'PSEOF'
$rx = '__RX__'
$b = @(Get-CimInstance Win32_Service -Filter "StartMode='Auto'" | Where-Object { ($_.Name -match $rx -or $_.DisplayName -match $rx) -and $_.State -ne 'Running' } | ForEach-Object { '{0}:{1}:{2}' -f $_.Name, ($_.State -replace ' ', '_'), $_.ExitCode })
Write-Host ('SVC=' + $(if ($b.Count) { $b -join ',' } else { 'ALLRUNNING' }))
PSEOF
)
  ps=${ps//__RX__/"$rx"}
  t0=$(date +%s)
  for _ in $(seq 1 $((dl / 5 + 1))); do
    st=$(g_probe "$vm" SVC "$ps" 60)
    [ -n "$st" ] || { log "  [WARN] QUSVCNOANSWER: $vm did not answer the service query before the cold-boot halt - halting without knowing"; return 1; }
    pend=""; other=""
    [ "$st" = ALLRUNNING ] || for e in ${st//,/ }; do
      case "$e" in *:Start_Pending:*|*:Stopped:1077) pend="$pend $e" ;; *) other="$other $e" ;; esac
    done
    if [ -z "$pend" ]; then
      log "  our automatic services: no start pending $(( $(date +%s) - t0 )) s after the session${other:+ (not Running, not waited for:$other)}"
      return 0
    fi
    [ $(( $(date +%s) - t0 )) -ge "$dl" ] && break
    sleep 5
  done
  log "  [WARN] QUSVCPENDING: after $(( $(date +%s) - t0 )) s a start of ours is still to come:$pend - halting anyway"
  return 1
}

qu_coldboot(){ # $1=n
  local n=$1
  if [ "$(w_state "$SUBJECT")" != Halted ]; then
    # PULL WHAT dom0 WAS TOLD before the guest goes down - the record lives on the guest's private
    # volume and this side had none of it, which is how the owner ended up reading toasts aloud
    # (2026-10-10). Never boots a guest; an unreadable record is said under its own tag.
    dom0_sends_park "$SUBJECT" "boot$n"
    # Only the halt that follows a boot of OURS: after the install (n=1) a service the upgrade just
    # registered is Stopped/1077 until the reboot by design, and waiting for it would be wrong.
    [ "$n" -ge 2 ] && qu_ours_settled "$SUBJECT" 240
    # Nor inside the boot guard's run (shutdown-lib.sh): run 1's boot2 halt came 48.5 s into a boot.
    [ "$n" -ge 2 ] && qwt_boot_guard_wait "$SUBJECT" 2>&1 | while IFS= read -r _gl; do log "  $_gl"; done
    toolstack_accept "$SUBJECT" >/dev/null 2>&1
    if ! w_halt "$SUBJECT" 420 "boot$n-halt" log; then
      # THE LIVE STATE IS READ BEFORE THE KILL, never after: the kill is the end of the only specimen
      # (owner 2026-11-20, win11r-sup killed with no console read: «it was your only chance to
      # reliably read its state»). wedge_collect is the settle path's collector: log volume, qrexec
      # probe, PV console diag, framebuffer, vcpu samples. Its rc changes nothing here.
      log "  [WARN] QUWEDGE $SUBJECT ignored ACPI shutdown for 420 s - reading it live before the kill -> $OUT/boot$n-wedge"
      wedge_collect "$SUBJECT" "$OUT/boot$n-wedge" >"$OUT/boot$n-wedge.log" 2>&1
      log "  wedge_collect rc=$? qrexec=$(cat "$OUT/boot$n-wedge/qrexec" 2>/dev/null) console-diag-rc=$(cat "$OUT/boot$n-wedge/console-diag-rc" 2>/dev/null) screen=$(cat "$OUT/boot$n-wedge/screen" 2>/dev/null) - killing as the last resort"
      qvm-kill "$SUBJECT" >/dev/null 2>&1
      w_halt "$SUBJECT" 120 "boot$n-kill" log >/dev/null 2>&1 || finish 1 "TERMINAL: $SUBJECT would not halt for cold boot #$n"
    fi
  fi
  HALTED_SINCE_CD=1
  # Fire-and-poll (qvm-start blocks until qrexec connects, which on a dead guest is silence for
  # the whole qrexec_timeout). No --cdrom: the disc is done with.
  timeout -k 10 150 qvm-start "$SUBJECT" >"$OUT/boot$n.out" 2>&1 & disown
  sleep 8
  w_session "$SUBJECT" 900 "boot$n" "$OUT" log
  case $? in
    1) finish 1 "TERMINAL: cold boot #$n reached a terminal state (BRICKED after upgrade?) - LEFT AS IS, see $OUT/boot$n*.png" ;;
    2) finish 2 "DEADLINE: cold boot #$n gave no session in 900 s - guest LEFT AS IS ($OUT)" ;;
  esac
  log "cold boot #$n: session up"
}
# The user path's installer powers the guest off itself; this waits for that and asks nothing of the guest.
SELF_HALTED=0
[ "$USER_INSTALL" = 1 ] && w_halt "$SUBJECT" 120 "user-path self-poweroff" log && SELF_HALTED=1
qu_coldboot 1
qu_coldboot 2
if [ "$USER_INSTALL" = 1 ]; then qu_keep_msi_log; fi

# THE EXPERIMENT'S MEASUREMENT, taken after the boots that were supposed to do the binding.
# Printed whichever arm ran, so the control run records the same fields and the two are comparable.
#
# THE TWO HALVES ARE NOT EQUALLY STRONG, and the log must not blur them (Jev 2026-10-29 scored the
# first version of this readout 0.24/0.30 for doing exactly that).
#
# xencons is the CLEAN probe. The MSI does not contain it at all - 0 occurrences of 'xencons' in a
# full real msiexec log - so in the staged-only arm NOTHING installs it live. A bound XENCONS node
# after the boots is therefore the blocker's own question answered: a boot brought up a device whose
# install never ran.
#
# xenvif is the WEAK probe. msiexec's DIFxApp PnP-installs the MSI's own xenvif inside msiexec
# ("Installing INF file '...xenvif.inf' (Plug and Play)"), and the arm does not defer that. So an
# XENVIF node exists in both arms and its presence shows nothing; at most this measures whether a
# boot UPGRADES an already-bound node from the store. Version decides which: the MSI ships
# xenvif.sys 9.1.0.0, our xenbits build is DriverVer 9.1.0.998.
#
# The adapter name is NOT the discriminator and is printed as context only. A Realtek reading can be
# produced by the per-boot unplug latch (xen.sys consumes Services\XEN\Unplug\NICS delete-on-read
# and vetoes without a VIF subkey; first appearance fails problem 14) with the correct xenvif bound.
_pvps="\$ErrorActionPreference='SilentlyContinue'; \$all = @(Get-PnpDevice); 'PVTOTAL {0}' -f \$all.Count; \$drv = @{}; foreach (\$sd in (Get-CimInstance Win32_PnPSignedDriver)) { if (\$sd.DeviceID) { \$drv[\$sd.DeviceID.ToUpper()] = \$sd.DriverVersion } }; foreach (\$d in (\$all | Where-Object { \$_.InstanceId -match 'XENBUS|XENVIF|XENCONS|XENIFACE|VEN_5853|DEV_VIF|DEV_CONS|DEV_IFACE' })) { \$v = (Get-PnpDeviceProperty -InstanceId \$d.InstanceId -KeyName 'DEVPKEY_Device_DriverVersion').Data; if (-not \$v) { \$v = \$drv[\$d.InstanceId.ToUpper()] }; if (-not \$v) { \$v = '-' }; \$pc = (Get-PnpDeviceProperty -InstanceId \$d.InstanceId -KeyName 'DEVPKEY_Device_ProblemCode').Data; if (\$null -eq \$pc) { \$pc = '-' }; 'PVDEV {0} prob={1} ver={2} {3} {4}' -f \$d.Status, \$pc, \$v, \$d.Class, \$d.InstanceId }; \$na = @(Get-NetAdapter); 'PVNETTOTAL {0}' -f \$na.Count; foreach (\$a in \$na) { 'PVNET {0} | {1}' -f \$a.Status, \$a.InterfaceDescription }"
_pv=$(QTEST_VM=$SUBJECT timeout -k 5 120 ./tools/qtest run "powershell -NoProfile -Command \"$_pvps\"" 2>/dev/null | tr -d '\r' | grep -aE '^(PVDEV|PVNET|PVTOTAL|PVNETTOTAL) ' || true)
# THE INSTALLER'S OWN RESULT, sliced after THIS run's marker, from the FULL guest log - fetched here,
# ahead of the two readings below that need it and of section 6, which grades it. Not from the live
# mirror: a user-path install powers the guest off right after its notice, and the mirror ends before
# the RESULT line.
grun "cmd /c type \"$GLOG\"" 120 | _shell_echo_strip > "$OUT/final.log"
if grep -qa "$E2E_MARK" "$OUT/final.log"; then sed -n "/$E2E_MARK/,\$p" "$OUT/final.log" > "$OUT/final.cur"; else : > "$OUT/final.cur"; fi
# WHICH ARM ACTUALLY RAN, from the installer's own RESULT and not from what we asked for.
_want=${EXP_STAGE_PV_ONLY:-0}
_got=$(grep -ao '"exp_stage_pv_only"[: ]*[a-z]*' "$OUT/final.cur" 2>/dev/null | tail -1 | grep -o '[a-z]*$')
case "${_want}:${_got}" in
  1:true|0:false) log "arm confirmed by the installer's RESULT: exp_stage_pv_only=$_got" ;;
  *:'')           log "[WARN] the RESULT did not carry exp_stage_pv_only - the arm is UNCONFIRMED (asked for $_want)" ;;
  *)              log "[ERROR] ARM MISMATCH: asked for EXP_STAGE_PV_ONLY=$_want, the installer recorded exp_stage_pv_only=$_got - this run is NOT the arm it is labelled, do not read the rows below as that arm" ;;
esac

log "PV device state after both cold boots (arm: EXP_STAGE_PV_ONLY=${EXP_STAGE_PV_ONLY:-0}):"
if [ -n "$_pv" ]; then
  printf '%s\n' "$_pv" > "$OUT/pv-devices-after-boots.txt"
  while IFS= read -r _r; do log "    $_r"; done <<EOFPV
$_pv
EOFPV
  # State the two readings separately, strongest first, so a later reader cannot merge them.
  # WHICH DRIVER IS BOUND, never merely whether a device is there. The expected version comes from
  # THIS run's own RESULT (idd_bound = <maj>.<min>.<pt>.<build>; the PV drivers ship as 9.1.0.<build>).
  _bld=$(grep -ao '"idd_bound"[: ]*"[0-9.]*"' "$OUT/final.cur" 2>/dev/null | tail -1 | grep -o '[0-9.]*"$' | tr -d '"')
  _want_ver=""; case "$_bld" in *.*.*.*) _want_ver="9.1.0.${_bld##*.}" ;; esac
  if [ -n "$_want_ver" ]; then log "  the package under test ships PV drivers as $_want_ver (from idd_bound=$_bld)"
  else log "  [WARN] could not derive the package's PV driver version from idd_bound - the rows below cannot be graded"; fi

  for _d in CONS VIF; do
    _row=$(printf '%s\n' "$_pv" | grep -ai "^PVDEV .*DEV_${_d}" | head -1)
    _gotv=$(printf '%s' "$_row" | grep -o 'ver=[0-9.]*' | cut -d= -f2)
    if [ -z "$_row" ]; then
      log "  XEN${_d} ABSENT after both boots"
    elif [ -z "$_want_ver" ] || [ -z "$_gotv" ]; then
      log "  XEN${_d} present, version UNGRADED (got '${_gotv:-none}') - $_row"
    elif [ "$_gotv" = "$_want_ver" ]; then
      log "  XEN${_d} BOUND ON THIS PACKAGE'S DRIVER ($_gotv)"
    else
      log "  XEN${_d} still on $_gotv, NOT this package's $_want_ver - the staged driver did not bind"
    fi
  done

  # AND SAY WHAT THIS SUBJECT CAN AND CANNOT SETTLE. A subject upgraded from a QWT golden arrives
  # with these devices already bound, so no reading here answers "does a boot bring up a device
  # whose install never ran" - only "did a boot REPLACE an already-bound driver from the store".
  # The first question needs a from-scratch install on a BASE golden.
  log "  SCOPE: this subject is an upgrade over a QWT golden - the devices pre-exist the run, so these"
  log "         rows can only show whether a STAGED driver replaced one, never whether a boot created one."
elif [ "${EXP_STAGE_PV_ONLY:-0}" = 1 ]; then
  # Only an error in the arm that exists to take this reading. On a control run a silent readout
  # is an inconclusive instrument, not a failed install, and must not redden every cycle.
  log "  [ERROR] no PV device rows came back - this run measures NOTHING about the arm it was started for"
else
  log "  no PV device rows came back - readout inconclusive (not a verdict on the install)"
fi

# =============================================================================================
# 6. VERIFY - on the guest, after the second boot. Missing data fails.
# =============================================================================================
# The CD is a start-time attach and dropped at boot #1's shutdown; the detach verb is exercised
# best-effort like matrix.sh detach_release_iso (block `list` is policy-refused, so it cannot be
# checked - a refusal here is harmless and says so).
qvm-device block detach "$SUBJECT" "$HOLDER:$LOOP" >/dev/null 2>&1 \
  && log "release ISO detached" || log "release ISO detach refused/no-op (the start-time attach dropped at the first shutdown)"

# (a) installer's own RESULT - final.cur, fetched before the PV readout above
j=$(grep -a '^=== RESULT === {' "$OUT/final.cur" | tail -1)
if [ -z "$j" ]; then
  no "no installer RESULT trailer after the run marker - INVALID-INSTRUMENT (the install never concluded, or the log was not readable)"
else
  log "RESULT: $(echo "$j" | cut -c1-300)"
  # ok AND THE ERROR-CLASS DETAIL FLAGS, through the one shared checker. '"ok":true' alone graded a
  # guest with a failed IDD activation, a failed xenvif upgrade or a dead gui-agent GREEN: the
  # installer records those in detail.* (idd_failed, pv_xenvif='failed rc=N', gui_restored='FAILED:
  # ...') and nothing here read them (audit 2026-09-16, the systemic finding). EVERY trailer after
  # the run marker is judged, not only the last - on the two-stage path the last one is stage-2's
  # but a stage-1 flag would otherwise be invisible. The flag list lives in result-flags.py only.
  rf=$(grep -a '^=== RESULT === {' "$OUT/final.cur" | python3 "$HERE/mgmt/harness/result-flags.py" - 2>&1); rrc=$?
  case $rrc in
    0) ok "installer RESULT: ok:true and no error-class detail flags ($(echo "$rf" | grep -c '^\[') trailer(s) judged)" ;;
    1) no "installer RESULT is NOT green - $(echo "$rf" | tail -1)" ;;
    2) # The trailer exists but its JSON does not parse. Mandated carve-out (2026-09-16): a
       # missing/unparseable RESULT keeps today's grading - the field greps below - and says so.
       log "result-flags.py could NOT judge the RESULT ($(echo "$rf" | tail -1)) - grading ok by the field grep as before"
       echo "$j" | grep -qa '"ok":true' && ok "installer reports ok:true (field grep; flags NOT judged)" || no "installer reports ok:false - $(echo "$j" | grep -ao '"error":"[^"]*"' | head -1)" ;;
    *) no "result-flags.py failed (rc=$rrc: $(echo "$rf" | tail -1)) - INVALID-INSTRUMENT, the RESULT was not judged" ;;
  esac
  um=$(echo "$j" | grep -ao '"upgrade_mode":"[^"]*"' | head -1 | cut -d'"' -f4)
  [ "$um" = in-place-msi-major-upgrade ] && ok "installer branch = $um" || no "installer branch = '${um:-none}', expected in-place-msi-major-upgrade (INVALID-PRECONDITION if uninstall-first/reinstall)"
  if [ "$USER_INSTALL" = 1 ]; then
    # With a reboot pending the person's guest has no display path; this notice is all that tells them.
    rn=$(grep -a 'dom0 notification installer\.restart-to-finish:' "$OUT/final.cur" | tail -1 | tr -d '\r')
    gr=$(echo "$j" | grep -ao '"gui_restored":"[^"]*"' | head -1 | cut -d'"' -f4)
    case "$rn" in
      *'restart-to-finish: send') ok "user-path install: the restart notice was sent to dom0 (gui_restored '$gr')" ;;
      '') no "user-path install: this run's installer log has no restart-notice line (gui_restored '${gr:-none}') - the notice never ran" ;;
      *) no "user-path install: the restart notice was NOT sent - ${rn##*restart-to-finish: }" ;;
    esac
    # A person's install.cmd opens the setup window, which starts the installer; RESULT detail.frontend is the
    # installer's own record of that (the window and the console otherwise leave the same log).
    fe=$(echo "$j" | grep -ao '"frontend":"[^"]*"' | head -1 | cut -d'"' -f4)
    [ "$fe" = window ] && ok "user-path install: the setup window started the installer (RESULT frontend=window)" \
      || no "user-path install: the setup window did NOT start the installer (RESULT frontend='${fe:-absent}')"
    po=$(grep -ac 'powering off in 2 s: this run was started by hand' "$OUT/final.cur")
    if [ "$SELF_HALTED" = 1 ] && [ "$po" -gt 0 ]; then
      ok "user-path install: the guest powered itself off after the notice"
    else
      no "user-path install: the guest did not power itself off after the notice (halted by itself: $SELF_HALTED, power-off lines in this run's log: $po)"
    fi
  fi
  rpv=$(echo "$j" | grep -ao '"package_version":"[^"]*"' | head -1 | cut -d'"' -f4)
  if [ -n "$rpv" ]; then
    [ "$(vercore "$rpv")" = "$PVCORE" ] && ok "RESULT package_version $rpv is the package under test" \
      || no "RESULT package_version is '$rpv', expected $PVCORE - the installer that ran was NOT this package's"
  else
    log "  (RESULT carries no package_version field - version judged by DisplayVersion below)"
  fi
  echo "$j" | grep -qa "\"installed_gui_agent_sha256\":\"$ASHA\"" && ok "RESULT installed_gui_agent_sha256 == reference ${ASHA:0:12}" \
    || no "RESULT installed_gui_agent_sha256 != reference ${ASHA:0:12} ($(echo "$j" | grep -ao '"installed_gui_agent_sha256":"[^"]*"' | head -1))"
fi

# (b) THE LOAD-BEARING CHECK: the binary on disk NOW (after two boots) is the package's
now_sha=$(agent_sha)
if [ -z "$now_sha" ]; then
  no "could not hash $AGENT_PATH after the upgrade - INVALID-INSTRUMENT (agent missing?)"
elif [ "$now_sha" = "$ASHA" ]; then
  ok "installed gui-agent.exe == package reference/gui-agent.exe ($ASHA)"
else
  no "installed gui-agent.exe is $now_sha, package reference is $ASHA - WRONGBUILD (entry was $ENTRY_SHA$([ "$now_sha" = "$ENTRY_SHA" ] && echo ' - UNCHANGED, the install did not deliver the agent'))"
fi

# (c) DisplayVersion bumped, and the old product is gone
after=$(qwt_probe)
if [ -z "$after" ]; then
  no "could not read the QWT product registrations after the upgrade - INVALID-INSTRUMENT"
else
  AFTER_N=${after#QWTPRODUCTS=}; AFTER_N=${AFTER_N%% *}; AFTER_VERS=${after#*QWTVERS=}
  log "after: QWT products=$AFTER_N versions=$AFTER_VERS (entry: $ENTRY_N / $ENTRY_VERS)"
  [ "$AFTER_N" = 1 ] && ok "exactly one QWT product registered" || no "$AFTER_N QWT products registered after a MajorUpgrade (old product not removed, or none)"
  [ "$(vercore "$AFTER_VERS")" = "$PVCORE" ] && ok "DisplayVersion $AFTER_VERS == package $PVCORE" || no "DisplayVersion is '$AFTER_VERS', expected $PVCORE (entry was $ENTRY_VERS)"
fi

# (d) the upgraded agent is actually running (installed-but-dead is the classic silent failure)
if grun 'cmd /c tasklist /fi "imagename eq gui-agent.exe" /nh' 60 | _shell_echo_strip | grep -qa 'gui-agent\.exe'; then
  ok "gui-agent.exe is running"
else
  no "gui-agent.exe is NOT running after boot #2"
fi

# (e) NO WINDOW NOBODY ASKED FOR (2026-09-30). The toast bridge put a blank Windows Terminal window on
# every Win11 boot for four weeks and no check here could see it; seen to FAIL on the release that
# carried it (36652188404) and to pass on the fix, same recipe (console-window-check.sh header).
# THIS SCRIPT STARTS A CONSOLE ITSELF: it runs <DISC>\install.cmd through Start-Process, and on
# Windows 11 25H2 cmd.exe is hosted by Windows Terminal, so that window is legitimately mapped and
# the check's premise ("no one opened a console") does not hold here. Declared, never inferred, and
# still narrow: exactly one is tolerated and it is reported either way.
cw=$("$HERE/mgmt/harness/console-window-check.sh" "$SUBJECT" --allow-installer-console 2>&1); cwrc=$?
case $cwrc in
  0) ok "$cw" ;;
  1) no "a console/Terminal window was mapped on this boot - $cw" ;;
  *) no "console-window check could not judge - INVALID-INSTRUMENT: $cw" ;;
esac

# (f) THE MISSION: A GUEST WINDOW REACHES dom0 AS PIXELS (2026-10-28). Until today this script took
# ONE ungraded `qtest shot` here and threw the result away - and it never opened a window, so on a
# seamless guest the capture was an EMPTY DESKTOP by construction (burst-quiet-ab.sh:42: nothing
# open maps no window at all) and no verdict could ever have come from it. Owner, after the run
# that passed 10/11 with no pixels: "but the smoke test never opened a window". This is the same
# check the campaign runs - window-grade-lib.sh, shared with matrix.sh's grade_appvm_window.
# An instrument failure FAILS here (missing data fails): the point of this check is that a silent
# nothing stops being a pass.
grade_mapped_window "$SUBJECT" "$OUT/window"; wrc=$?
log "  notepad: $WG_CTLSTOP_OUT"
case "$WG_CTLSTOP_RC" in
  0) ;;
  3) no "the control window's pid is a DIFFERENT process now ($WG_CTLSTOP_OUT) - ours was never stopped and may still be mapped" ;;
  4) no "the control window did NOT close ($WG_CTLSTOP_OUT) - it stays on the guest desktop" ;;
  *) no "INVALID-CTLSTOP  could not establish whether the control window closed ($WG_CTLSTOP_OUT)" ;;
esac
case "$wrc" in
  0) ok "a guest window reached dom0 as PIXELS: $WG_W window(s) mapped, none fullscreen-sized" ;;
  1) no "a FULLSCREEN-SIZED window was mapped" ;;
  2) no "INVALID-INSTRUMENT: the guest shows $WG_GUEST notepad window(s) but the dom0 capture returned none on six tries (the agent still has a GUI client: gui=${WG_GUI:-unread})" ;;
  *) no "notepad opened but dom0 got NO window (guest-side notepad windows: ${WG_GUEST:-unreadable}, gui=${WG_GUI:-unread})" ;;
esac
grun 'cmd /c powershell -NoProfile -Command "if(Test-Path C:\qwt-install.log){Get-Content C:\qwt-install.log -Tail 60}"' 90 > "$OUT/msi-final.log" 2>/dev/null

# POST-RUN LIVENESS (2026-09-27). This script graded a run PASS 9/9 while the guest stalled seconds
# after its last check: the guest's own logs stop in the middle of these checks' qrexec calls and
# nothing was written for 8 h. A verdict issued before the guest is shown to be still alive is not a
# verdict, so the guest must still answer qrexec a minute after the last check.
sleep 60
live=0
for attempt in 1 2; do
  if grep -qa PONG <<< "$(grun 'cmd /c echo PONG' 45)"; then live=1; break; fi
  sleep 15
done
if [ "$live" = 1 ]; then
  ok "post-run liveness: the guest still answers qrexec 60 s after the last check"
else
  no "post-run liveness: the guest STOPPED ANSWERING after the last check - left running as evidence"
fi

if [ "$FAIL" -eq 0 ]; then
  # Fixture receipt (golden.sh fixture re-checks the base's seal later), same shape prime-run writes.
  mkdir -p mgmt/fixtures
  python3 - "$SUBJECT" "$GOLDEN" "$OUT" "$PV" "$ASHA" > "mgmt/fixtures/$SUBJECT.json" <<'PY'
import json, os, subprocess, sys
vm, base, out, pv, asha = sys.argv[1:6]
seal = f"mgmt/goldens/{base}.json"
print(json.dumps({
    "vm": vm, "base": base,
    "base_sealed_utc": json.load(open(seal))["sealed_utc"] if os.path.exists(seal) else None,
    "job": "quick-upgrade", "flags": [], "package_version": pv, "gui_agent_sha256": asha,
    "evidence": os.path.basename(out),
    "built_utc": subprocess.run(["date", "-u", "+%Y-%m-%dT%H:%M:%SZ"], capture_output=True, text=True).stdout.strip(),
}, indent=2, sort_keys=True))
PY
  finish 0 "OK: $SUBJECT upgraded $ENTRY_VERS -> $PV from the release disc and verified (agent ${ASHA:0:12}); guest left RUNNING, fixture record mgmt/fixtures/$SUBJECT.json"
fi
finish 1 "FAIL: the upgrade did NOT verify ($FAIL check(s) failed) - $SUBJECT LEFT RUNNING as evidence; read $OUT/quick-upgrade.log, final.cur, msi-final.log and the PNGs"
