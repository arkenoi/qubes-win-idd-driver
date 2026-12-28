#!/bin/bash
# RELEASE ACCEPTANCE - one command from a green CI run to a recorded acceptance verdict.
#
# WHY THIS IS A SCRIPT. Every step below has been done by hand at least once, and the hand-run is
# where the mistakes came from: acceptance run against a different package than the one verified;
# a stale setup tree downloaded from the `build` workflow (overlay only) instead of
# `release-package`; a partial check accepted as full acceptance and a release cut on it (4.3.19,
# which the owner flagged). Mechanising it removes the chances to get those wrong.
#
# IT DOES NOT CUT THE RELEASE. It produces the acceptance record that tools/cut-release.sh
# REQUIRES; cutting stays a separate, deliberate act.
#
# Usage:
#   tools/release-acceptance.sh --run <release-package-run-id> [--cells "..."] [--features "<test> ..."] [--skip-features]
#
# The run id must be a `release-package` workflow run: that is the only workflow that produces a
# full installable setup tree. `build` produces an overlay and is NOT a release package.
. "$(dirname "$0")/../mgmt/harness/shutdown-lib.sh"
# ACCEPTCANCELORPHAN, root-caused 2026-10-21: this script NEVER sourced run-lib.sh and never called
# job_init, so it had NO teardown trap at all - while its own comment above asserted that
# "run-lib.sh already tears down its descendant tree on SIGTERM". A SIGTERM to this leader therefore
# exited the driver and left matrix.sh running, holding the rig; observed on three separate cancels,
# the surviving pid read from /proc each time. vmlock.sh's documented contract is to cancel a job by
# TERMing the leader, which only works if the leader tears down.
# job_init installs the TERM/INT/HUP/EXIT traps and takes no lock; _rl_teardown kills the descendant
# tree by explicit pid (never a pattern, never a process-group sweep - both have cost this project a
# live cell), and vm_unlock is a no-op unless this process is the recorded lock owner.
# RA-TEARDOWN-A  (to the B marker: extracted and driven by tools/tests/accept-cancel-selftest.sh;
# neither marker names the other)
# $0-RELATIVE, not cwd-relative: this block sits ABOVE the `cd` to the repo root, so a bare
# `source mgmt/harness/run-lib.sh` would resolve against whatever directory the caller happened to
# be in - the same defect as prime-run.sh's evidence guard, fixed earlier today. A failure to load
# is fatal: a driver with no teardown is what ACCEPTCANCELORPHAN is.
. "$(dirname "$0")/../mgmt/harness/run-lib.sh" || {
  echo "FATAL: cannot load run-lib.sh - without it a cancel leaves the campaign running" >&2; exit 2; }
job_init "release-acceptance"
# RA-TEARDOWN-B
set -uo pipefail
cd "$(git rev-parse --show-toplevel)" || exit 2

RUN=""; SKIP_FEATURES=0
# The canonical full campaign, and it must be a SUPERSET of what tools/cut-release.sh requires:
#   win10-clean win10-appvm win11-clean win11-reinstall win11-upgrade win11-appvm
# This default used to omit win11-reinstall and win11-upgrade, so a campaign could report "51 passed,
# 0 failed" and be PARTIAL - which is exactly what happened on 2026-09-10: acceptance came back CLEAN
# and cut-release refused with "PARTIAL MATRIX - these cells did not run: win11-reinstall,
# win11-upgrade". The gate caught it; this default should not have needed catching.
# Not a list anyone should silently shrink (memory: full-acceptance-before-release-is-a-GATE).
CELLS_DEFAULT="win10-clean win10-reinstall win10-upgrade win10-appvm win11-clean win11-reinstall win11-upgrade win11-appvm"
CELLS="$CELLS_DEFAULT"
G10="${G10:?set G10 to the Win10 entry image - there is no default target}"
G11="${G11:?set G11 to the Win11 entry image - there is no default target}"
# The BASE goldens the campaign clones its cells from. matrix.sh requires them - it used to
# default them to win10-base/win11-base and the owner retired every default target ("wrong 99% of
# runs"), so the runner has to name them too rather than silently re-introduce the default one
# level up. Measured 2026-09-25: without this the campaign died in one second with
# "matrix.sh: line 1628: B10: set B10 to the Win10 base golden".
B10="${B10:?set B10 to the Win10 base golden - there is no default target}"
B11="${B11:?set B11 to the Win11 base golden - there is no default target}"
# The feature tests quick-upgrade a sealed golden <F11>-qwt. This was hard-coded OS_FAMILY=win11 and so kept naming win11-qwt after the
# Win11 goldens moved to the retail image (win11r-*): on 2026-10-02 both feature tests died in seconds on "no golden win11-qwt" while
# the campaign had passed 96/96. Named like every other target here - no default.
F11="${F11:-}"

while [ $# -gt 0 ]; do
  case "$1" in
    --run) RUN="${2:-}"; shift 2 ;;
    --cells) CELLS="${2:-}"; shift 2 ;;
    --features) FEATURES_ONLY="${2:-}"; shift 2 ;;
    --skip-features) SKIP_FEATURES=1; shift ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done
[ -n "$RUN" ] || { echo "ERROR: --run <release-package-run-id> is required" >&2; exit 2; }
# --features "<test> ...": run only these feature tests - a per-module re-run (docs/ADR-acceptance.md section 7). Every name must be
# a line of tools/release-feature-tests.txt: a misspelt one would run nothing and read as a filter that matched.
for _f in ${FEATURES_ONLY:-}; do
  grep -qx -- "$_f" tools/release-feature-tests.txt || { echo "ERROR: --features names '$_f', which tools/release-feature-tests.txt does not list" >&2; exit 2; }
done

# /tmp IS RAM ON THIS QUBE - a 1 GB tmpfs on a 4 GB machine - and a full one gets the acceptance run
# OOM-killed mid-campaign. That is not hypothetical: this runner was killed twice that way, once
# after the campaign had already passed. So it puts its own temporary files on real disk and refuses
# to start when the RAM-backed /tmp is too full to survive a run, instead of dying an hour in.
export TMPDIR="${TMPDIR:-$HOME/tmp}"
mkdir -p "$TMPDIR"
case "$TMPDIR" in
  /tmp|/tmp/*) echo "ERROR: TMPDIR is under /tmp, which is RAM here. Point it at real disk." >&2; exit 2 ;;
esac
_tmpfree=$(df -Pm /tmp 2>/dev/null | awk 'NR==2{print $4}')
if [ -n "$_tmpfree" ] && [ "$_tmpfree" -lt 200 ]; then
  echo "ERROR: only ${_tmpfree} MB free on /tmp (a RAM-backed tmpfs). A run needs headroom there" >&2
  echo "       even with TMPDIR elsewhere; clear it first - this is what OOM-killed earlier runs." >&2
  exit 2
fi

WORK="${WORK:-$HOME/qwt-accept/rel-$RUN}"
mkdir -p "$WORK/dl"
LOG="$WORK/release-acceptance.log"
# SPACE FIRST, WITHOUT ASKING. Owner 2026-12-16: «clean up the space (and do it before every acceptance without asking)».
# Re-downloadable bulk only (tools/purge-run-bulk.sh: never a wedge core, a loop-backed file or a kept tree), then the
# floor a wedge core needs (fetch-wedge-core.sh: guest RAM + 1 GiB; ACC_FREE_GIB, default 10). Short = no run: a freeze
# in the campaign would be refused its core.
tools/purge-run-bulk.sh --apply --keep "$WORK" >"$WORK/purge.out" 2>&1
_free_gib=$(df -Pk "$HOME" | awk 'NR==2 {printf "%d", $4/1048576}')
[ "$_free_gib" -ge "${ACC_FREE_GIB:-10}" ] \
  || { echo "ERROR: $_free_gib GiB free on $HOME after the purge ($WORK/purge.out), under the ${ACC_FREE_GIB:-10} GiB one wedge core needs" >&2; exit 2; }
# EVERY LINE DECLARES A LEVEL. This logger emitted none, so sweep-gate could not judge a single line
# of the run's top-level narration - including its own FAIL verdicts. The level follows the prefix
# this script already writes, so the words it has used for years keep their meaning:
#   FATAL:/FAIL      -> E   the run failed, and that is the verdict line a reader looks for
#   INSTRUMENT/WARNING -> W  the suite could not measure the product, or the rig is not settled
#   everything else  -> I
# A blanket [INFO] would have marked its own FAIL lines informational; on this instrument that is a
# silencer (Jev 0.74 on the same shape in arm-module-bases.sh).
#
# matrix.sh:2568 already excludes "[ERROR]/[WARN] FAIL " lines from the unaccounted tally as "this
# campaign's own graded verdicts, already in the tally above", so declaring them does not make a
# failing run fail twice - which on this project is a P1.
say(){ case "$*" in
         "[ERROR]"*|"[WARN]"*|"[WARNING]"*|"[INFO]"*|"[DEBUG]"*) _m="$*" ;;
         FATAL:*|FAIL*)            _m="[ERROR] $*" ;;
         INSTRUMENT*|WARNING:*)    _m="[WARN] $*" ;;
         *)                        _m="[INFO] $*" ;;
       esac
       echo "[$(date -u +%H:%M:%S)] $_m" | tee -a "$LOG"; }
# THE ZONE, ONCE, FIRST - see matrix.sh's say(). This driver's log and the matrix's were measured
# three hours apart for events seconds apart (CAMPAIGNLOGTZSPLIT); the line says which clock.
_clk_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ); _clk_loc=$(date +%:z)
say "clock: stamps here are UTC ($_clk_utc; host local is UTC$_clk_loc); guest log stamps and file names are guest-local - convert before comparing"
# ---- THE RUN AS ONE JSON DOCUMENT --------------------------------------------------------------
# Owner, 2026-11-10: "i think acceptance should produce clear jsons, not ambiguous text output".
# What this run is doing and how it ended used to exist only as the prose above and below, and
# the operator read it by pattern - a quiet stdout was taken for a stall while seven cells passed,
# and a footer's "failed" for product failures. $WORK/acceptance.json is rewritten whole at every
# phase change and at every exit of this script:
#   state running|ended, pid, phase, result (complete | incomplete-or-failed), exit_code,
#   stopped{at,why}, the package identity, cells_planned, matrix{exit_code, result = the matrix's
#   own matrix-result.json}, features{skipped, tests[name, exit_code, out, ledger]},
#   acceptance_recorded, gate_scope, receipt = the coverage receipt this run wrote (per-suite
#   class, and for a matrix cell the failing checks' text), and files{} naming where the rest is.
# The matrix result and the receipt are embedded only once THIS run has produced them: both paths
# can hold an earlier run's file. Nothing here grades anything - every field is a fact this script
# already had; the prose lines are unchanged.
# A FEATURE TEST'S CLASS IS IN receipt.classes AND NOWHERE ELSE. tools/coverage-receipt.py takes it
# from the suite's own ledger because an exit code cannot carry it (two inverted conventions, its
# main() says where), so classing by exit code here as well would give one question two answers.
# "running" IS A CLAIM ABOUT THE LAST WRITE (written_utc), NOT ABOUT NOW. Every `exit` in this file
# below the banner rewrites the file as ended first, and a TERM/INT/HUP does it through run-lib.sh's
# job_on_abort hook. A SIGKILL or an OOM kill cannot: "running" with no process `pid` alive is a
# driver that died without writing.
ACC_JSON="$WORK/acceptance.json"; ACC_T0=$(date -u +%Y-%m-%dT%H:%M:%SZ)
ACC_PHASE=preflight; ACC_FEATS=""; ACC_RECORDED=""; ACC_SCOPE=""; ACC_MATRIX_DONE=0; ACC_RECEIPT_WRITTEN=0
_acc_json(){ # <running|ended> [exit code] [stopped-at] [why] -> $WORK/acceptance.json, whole and atomically; always returns 0
  python3 - "$ACC_JSON" "$1" "${2:-}" "${3:-}" "${4:-}" "$ACC_PHASE" "$ACC_T0" "${RUN:-}" "${PV:-}" "${HEAD:-}" "${ACCEPT_ATTEMPT:-}" \
            "${CELLS:-}" "${MATRIX_RC:-}" "${CAMP:-}" "${SKIP_FEATURES:-0}" "$ACC_FEATS" "$ACC_RECORDED" "${COVFILE:-}" "$ACC_SCOPE" \
            "$WORK" "$ACC_MATRIX_DONE" "$ACC_RECEIPT_WRITTEN" "$$" "${BUILDTAG:-}" <<'PYACC' 2>>"$LOG"
import json, os, sys, time
(out, state, rc, stop_at, why, phase, t0, run, pv, head, attempt, cells, mrc, camp, skip, feats, recorded, cov, scope,
 work, matrix_done, receipt_written, pid, build) = sys.argv[1:25]
mres = os.path.join(camp, "matrix", "matrix-result.json") if camp else ""
docs = {}
for key, path, wanted in (("matrix", mres, matrix_done == "1"), ("receipt", cov, receipt_written == "1")):
    try:
        docs[key] = json.load(open(path, encoding="utf-8")) if (wanted and path) else None
    except (OSError, ValueError):
        docs[key] = None
tests = []
for rec in feats.splitlines():
    name, frc, ledger = (rec.split("|") + ["", ""])[:3]
    if name:
        tests.append({"name": name, "exit_code": int(frc), "out": os.path.join(work, name + ".out"), "ledger": ledger or None})
ended = state == "ended"
doc = {"schema": 1, "state": state, "pid": int(pid), "phase": phase,
       "result": ("complete" if rc == "0" else "incomplete-or-failed") if ended else None,
       "exit_code": int(rc) if rc else None, "stopped": {"at": stop_at, "why": why} if stop_at else None,
       "attempt": attempt or None, "package_run": run or None, "build": build or None, "package_version": pv or None,
       "built_from": head or None,
       "started_utc": t0, "written_utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
       "cells_planned": cells.split(),
       "matrix": {"exit_code": int(mrc) if mrc else None, "result": docs["matrix"]},
       "features": {"skipped": skip == "1", "tests": tests},
       "acceptance_recorded": {"yes": True, "no": False}.get(recorded), "gate_scope": scope or None,
       "receipt": docs["receipt"],
       "files": {"log": os.path.join(work, "release-acceptance.log"), "matrix_result": mres or None,
                 "matrix_rows": os.path.join(camp, "matrix", "checks.jsonl") if camp else None,
                 "matrix_stdout": os.path.join(camp, "full.out") if camp else None, "receipt": cov or None}}
with open(out + ".tmp", "w", encoding="utf-8") as f:
    json.dump(doc, f, indent=1)
    f.write("\n")
os.replace(out + ".tmp", out)
PYACC
  return 0
}
die(){ say "FATAL: $*"; _acc_json ended 1 fatal "$*"; exit 1; }

# REFUSE TO START UNDER A STRAY HARNESS PROCESS. An orphaned prime-run kept driving win10-acc after
# its parents were killed on 2026-09-10 - restarting the guest under a new run, so state readings
# fought a process that was believed gone, and the next cell refused with "these are not Halted".
# run-lib.sh tears down its descendant tree on SIGTERM - THIS SCRIPT NOW USES IT (see job_init below;
# until 2026-10-21 it did not, which is ACCEPTCANCELORPHAN); that orphan followed a kill -9, which
# skips traps by definition. So this does not paper over a library defect - it stops the CONSEQUENCE,
# which is a second driver on the rig that nothing else would notice.
_stray=$(pgrep -af "[m]gmt/harness/(matrix|prime-run|quick-upgrade)\.sh" 2>/dev/null | head -5)
if [ -n "$_stray" ]; then
  echo "ERROR: a harness job is already running - refusing to start a second driver on the rig:" >&2
  printf '  %s\n' "$_stray" >&2
  echo "       If it is an orphan, kill it with SIGTERM (not -9, which skips its teardown traps)." >&2
  exit 2
fi

say "=== release acceptance for run $RUN (work: $WORK) ==="
# FROM HERE THE FILE IS THIS RUN'S, and not before: until the refusal above has passed, a file at
# this path may belong to a driver that is still running, and a second one must not write over it.
_acc_json running
# A CANCEL IS AN ENDING TOO. run-lib.sh calls job_on_abort on TERM/INT/HUP before it tears the tree
# down; without this the file would say "running" for ever after an operator's stop.
job_on_abort(){ _acc_json ended "" cancelled "$1"; }

# ---- 1. the run must be a GREEN release-package run -------------------------------------------
# Checked rather than assumed: downloading artifacts from a partially-failed run yields a package
# whose missing half only shows up as a puzzling acceptance failure hours later.
WF=$(gh run view "$RUN" --json workflowName --jq .workflowName 2>/dev/null)
CONCL=$(gh run view "$RUN" --json conclusion --jq .conclusion 2>/dev/null)
HEAD=$(gh run view "$RUN" --json headSha --jq .headSha 2>/dev/null)
say "run $RUN: workflow='$WF' conclusion='$CONCL' head=${HEAD:0:12}"
case "$WF" in
  *release-package*|*Release*) ;;
  *) die "run $RUN is workflow '$WF', not release-package - only that workflow builds a full setup tree ('build' is an overlay)" ;;
esac
[ "$CONCL" = success ] || die "run $RUN concluded '$CONCL' - acceptance runs only against a green release build"

# ---- 1b. THE BUILD TAG: the identity of what this run accepts ------------------------------------
# Owner, 2026-11-11: «we are not accepting "head", we accept a precise build». tools/build-tag.sh
# verifies the run on its own terms (release-package, success, QGA_FAULT_INJECTION=0 in the run's
# build log, head on origin/main, the agent's version at that head) and creates
# build-<version>.<run number> LOCALLY, idempotently - never pushed. Every receipt below is named by
# it and merged per module, so a harness or documentation commit between two runs no longer splits
# one build's coverage across two files (docs/ADR-acceptance.md section 7). `git rev-parse HEAD`
# appears here exactly once, as the harness's own provenance on each verdict - never as a name - and
# it is read NOW, at the start: the checkout that launched the run is the one that ran it, and a
# commit landing while the run is in flight (allowed: it invalidates nothing) must not be recorded
# as the harness of verdicts it never produced.
BUILDTAG=$(tools/build-tag.sh create "$RUN" 2>>"$LOG") \
  || die "run $RUN has no build tag: tools/build-tag.sh refused (see $LOG) - nothing is accepted without the identity of what it is"
HARNESS=$(git rev-parse HEAD 2>/dev/null)
# THE SUITES RUN FROM THE RIG CHECKOUT, WHATEVER TREE LAUNCHED THIS: matrix.sh and the feature tests
# `cd /home/user/qubes-win-idd-driver`. 4.3.47.1494 (2026-11-25) was launched from a worktree at 05b6b089
# while that checkout sat at 55986efd - every suite ran the older code, template-update read its stale
# seal record, and the receipt would have named 05b6b089 as the harness. One tree, or no run.
RIG_HEAD=$(git -C /home/user/qubes-win-idd-driver rev-parse HEAD 2>/dev/null)
[ "$RIG_HEAD" = "$HARNESS" ] \
  || die "harness ${HARNESS:0:12} launched this run, but its suites cd into /home/user/qubes-win-idd-driver at ${RIG_HEAD:0:12} - bring that checkout to ${HARNESS:0:12} first"
say "build: $BUILDTAG (commit ${HEAD:0:12}); harness ${HARNESS:0:12}"

# ---- 2. artifacts ------------------------------------------------------------------------------
if [ ! -d "$WORK/dl/qwt-improved-setup" ]; then
  say "downloading qwt-improved-setup"
  gh run download "$RUN" -n qwt-improved-setup -D "$WORK/dl/qwt-improved-setup" >/dev/null 2>&1 \
    || die "could not download qwt-improved-setup from run $RUN"
fi
if [ ! -f "$WORK/dl/qwt-improved-iso/qwt-improved-setup.iso" ]; then
  say "downloading qwt-improved-iso"
  gh run download "$RUN" -n qwt-improved-iso -D "$WORK/dl/qwt-improved-iso" >/dev/null 2>&1 \
    || die "could not download qwt-improved-iso from run $RUN"
fi
SETUP="$WORK/dl/qwt-improved-setup"
ISO="$WORK/dl/qwt-improved-iso/qwt-improved-setup.iso"
PV=$(python3 -c "import json;print(json.load(open('$SETUP/MANIFEST.json'))['package_version'])" 2>/dev/null) \
  || die "no readable MANIFEST.json in the setup tree"
say "package: $PV"

# ---- 3. the package must verify BEFORE any guest is touched ------------------------------------
# A campaign against a package that fails its own identity check measures nothing, and it costs
# hours to find out the slow way.
say "--- verifying the release package"
if bash tools/verify-release-package.sh --tree "$SETUP" --commit "$HEAD" >>"$LOG" 2>&1; then
  say "PASS  release package verified"
else
  die "verify-release-package.sh FAILED - see $LOG. Nothing below would be meaningful."
fi
# ---- 3b. the sweep knows every log line this tree emits - the census, at minute 0 ---------------
# The supervision-gate feature test runs this same census, but only after the whole matrix:
# rel-45608968441-c spent 2.5 h before it refused on lines a minute-0 run names at once.
say "--- census: has the log sweep been told about every log line this tree emits?"
if _census=$(bash mgmt/harness/sweep-census.sh 2>&1); then
  say "PASS  $(printf '%s\n' "$_census" | tail -1)"
else
  printf '%s\n' "$_census" >>"$LOG"
  die "census REFUSED - the sweep would meet log lines it was never told about (named in $LOG); the supervision-gate test would fail this run hours from now. $(printf '%s\n' "$_census" | grep -m3 -E 'UNACCOUNTED|UNREADABLE|FAIL' | tr '\n' ' ' | cut -c1-400)"
fi

# ---- 4. the campaign ---------------------------------------------------------------------------
# ---- 4b. ENTRY FIXTURES EXIST - checked BEFORE the campaign, not discovered by a cell 55 min in.
# 2026-09-17: a pool prune (protocol RED, 92% used) removed win10-iqi/win11-iqi, the previous-ours
# 4.3.17 entry images the upgrade cells reclone from; win10-clean and win10-reinstall then ran for
# 55 min before WIN10-upgrade died with "clone attempt 1 FAILED: KeyError: 'win10-iqi'" and the
# campaign was PARTIAL by construction. A missing fixture is an infrastructure fact knowable at
# minute 0, so it is refused here, with the rebuild command, and nothing is graded on its absence.
for _c in $CELLS; do
  case "$_c" in
    win10-upgrade|win10-seeded) _g="$G10"; _b=win10-base ;;
    win11-upgrade|win11-seeded) _g="$G11"; _b=win11r-base ;;
    *) continue ;;
  esac
  if ! qvm-check "$_g" >/dev/null 2>&1; then
    die "cell $_c needs entry fixture '$_g' and it does NOT EXIST on the rig. Rebuild it from the sealed base with the PREVIOUS release's setup tree (4.3.17: gh release download v4.3.17-agent45e788d -p qwt-improved-setup.iso, extract), e.g.: mgmt/harness/prime-run.sh $_b $_g ours --payload <that tree> ; or pass G10=/G11= naming an existing previous-ours fixture. Refusing to start a campaign that is PARTIAL by construction."
  fi
  [ -f "mgmt/fixtures/$_g.json" ] || say "WARNING: $_g exists but has no fixture record mgmt/fixtures/$_g.json - matrix.sh's custody gate may refuse it"
done

# ---- 4c. THE APPVM CELLS' TEMPLATES EXIST, same rule, found the same way.
# An appvm cell derives an AppVM from a TEMPLATE and restores the campaign's 'installed' park into
# it; it cannot create the template. Neither win10-tpl nor win11-tpl has ever existed on this rig,
# and the cell's halt guard read an absent VM's EMPTY state as "not Halted": run 9's two appvm cells
# each waited 420 s and failed as "template would not halt", four of that campaign's eleven
# failures, for a fixture that was simply never built. Refused here, in one call per cell, with the
# command that builds it.
for _c in $CELLS; do
  case "$_c" in
    win10-appvm) _t=win10-tpl; _s=tpl10 ;;
    win11-appvm) _t=win11-tpl; _s=tpl11 ;;
    *) continue ;;
  esac
  qvm-check "$_t" >/dev/null 2>&1 || \
    die "cell $_c needs TEMPLATE '$_t' and it does NOT EXIST on the rig. Build it: mgmt/harness/rebuild-rig.sh --only $_s (that step is build_template from the matching -iqi fixture, which must exist first). The cell derives an AppVM from this template and cannot create it; refusing to start a campaign that is PARTIAL by construction."
done

if [ "$SKIP_FEATURES" -eq 0 ]; then
  [ -n "$F11" ] || die "set F11 to the Win11 golden family for the feature tests (they quick-upgrade the sealed golden <F11>-qwt) - there is no default target"
  qvm-check "$F11-qwt" >/dev/null 2>&1 || die "the feature tests need the sealed golden '$F11-qwt' and it does NOT EXIST on the rig. Seal it from the PREVIOUS release's setup tree: mgmt/harness/seal-qwt-golden.sh $F11 <N-1 setup tree>; refusing to start a run whose feature tests cannot run."
fi
say "--- matrix campaign: $CELLS"
CAMP="$WORK/campaign"
mkdir -p "$CAMP"
# THE OTHER HALF OF A DEFECT WHOSE FIRST HALF I SHIPPED AND CALLED DONE. matrix.sh stamps the
# artefacts an attempt inherits under $CAMP/matrix; the files THIS script appends to are one level
# up and were left out. MEASURED 2026-10-22: $CAMP/full.out ended the night carrying BOTH
# `=== MATRIX: 1 passed, 1 failed - ABORTED on a log-device failure ===` from the attempt that died
# at 21:50 AND `=== MATRIX: 44 passed, 2 failed - ABORTED on a log path that broke mid-cell ===`
# from the 22:12 one, with nothing between them - and full.out is the file `matrix rc=` points a
# reader at, so it is the one opened FIRST.
# full.out is ROTATED, not stamped: it is the file a reader opens first, and one file holding two
# attempts' output reads as one run. Rotating gives this attempt a file of its own while KEEPING the
# previous attempt's - for an aborted attempt that output is its only record. (Until 2026-11-11
# there was a second reason: record-acceptance.sh globbed $CAMP/*.out and required ONE
# '=== MATRIX ... ===' footer per file. It reads the campaign's JSON now and no *.out at all.)
# The append-only logs beside it just take a boundary: they are read, not parsed.
_ra_rotate_inherited(){ # <attempt-id> <file> -> moves it aside so this attempt starts clean
  local id="${1:?_ra_rotate_inherited <id> <file>}" f="${2:?}"
  [ -f "$f" ] || return 0
  mv -f "$f" "$f.attempt-$id" && printf 'rotated %s -> %s.attempt-%s\n' "$f" "$f" "$id"
}
_ra_stamp_inherited(){ # <attempt-id> <path>... -> boundary into each existing path
  local id="${1:?_ra_stamp_inherited <id> <path>...}"; shift
  local f n=0
  for f in "$@"; do
    [ -f "$f" ] || continue
    printf '=== ATTEMPT BOUNDARY: every line below belongs to attempt %s ===\n' "$id" >> "$f" || continue
    n=$((n+1))
  done
  printf 'inherited-files-stamped=%d attempt=%s\n' "$n" "$id"
}
# AND THE FEATURE TESTS' OWN ARTEFACT TREES, which is the THIRD instance of this defect. The two
# above cover the files THIS script writes; a feature test's $WORK/<tag>.d is written by the suite
# and was never rotated or stamped, so an attempt inherited the previous one's artefacts whole.
# MEASURED on rel-40037710497: template-update.d/wu-e2e/run.log held TWO attempts - the first ended
# `DONE: rounds=3 fails=1`, the retry `rounds=3 fails=0` - and template-update-test.sh reads `DONE:`
# with `tail -1` (the retry's) while scanning wu-e2e's failure patterns over the WHOLE file, so it
# quoted a 02:55:50 line from the superseded attempt and returned
#   VERDICT FAIL: a round failed for a reason other than the judge
# for a run whose every round had passed. That FAIL is in the 09:25:14 record of this very script,
# and it would have blocked the cut on a green feature test.
# ROTATED, not stamped, and for the same reason full.out is: these trees are PARSED by their suites
# (DONE lines, JUDGE verdicts, round counters), and a separator inside a parsed file does not help a
# consumer that greps the whole of it. Rotating gives this attempt an empty tree while KEEPING the
# previous attempt's as its only record. Fixing it HERE fixes every feature test at once - no suite
# needs its own marker, and `rm -f "$CAMP"/feature-*.json` below already applies this principle to
# the result files.
_ra_rotate_inherited_dir(){ # <attempt-id> <dir> -> moves it aside so this attempt starts empty
  local id="${1:?_ra_rotate_inherited_dir <id> <dir>}" d="${2:?}"
  [ -d "$d" ] || return 0
  mv -f "$d" "$d.attempt-$id" && printf 'rotated %s -> %s.attempt-%s\n' "$d" "$d" "$id"
}
# THE ATTEMPT ID IS attempt_id, NOT A THIRD CLOCK READ. This was the last of three independent
# `date -u` derivations; matrix.sh dropped its own earlier today, and since this script exports
# MATRIX_ATTEMPT below, a date-only string here OVERRODE matrix's attempt_id and put two
# differently-shaped ids in one campaign. attempt_id memoises per main-shell pid, so both layers
# now read the same string. shutdown-lib.sh loads primitives.sh with `|| true`, so a silent load
# failure would leave this empty and stamp every artefact with no id at all - refuse instead.
declare -F attempt_id >/dev/null 2>&1 \
  || { echo "FATAL: primitives.sh did not load - no attempt id, so artefacts cannot be scoped" >&2
       _acc_json ended 2 fatal "primitives.sh did not load - no attempt id"; exit 2; }
ACCEPT_ATTEMPT="${ACCEPT_ATTEMPT:-$(attempt_id)}"
_ra_rotate_inherited "$ACCEPT_ATTEMPT" "$CAMP/full.out" >/dev/null
for _d in "$WORK"/*.d; do _ra_rotate_inherited_dir "$ACCEPT_ATTEMPT" "$_d" >/dev/null; done
# shellcheck disable=SC2086
_ra_stamp_inherited "$ACCEPT_ATTEMPT" "$LOG" "$CAMP/runner.log" $WORK/*.out >/dev/null
# ONE attempt id across both layers, so a reader joining a campaign log to a cell artefact is
# matching the same string rather than two clocks.
export MATRIX_ATTEMPT="$ACCEPT_ATTEMPT"
# AND THE SAME ID AS RUN_ID, WHICH IS WHAT CROSSES A PROCESS BOUNDARY. attempt_id memoises in
# ${TMPDIR}/qwt-attempt-$$.id keyed on the MAIN SHELL pid, so a child script computes its OWN
# id: measured, a leader and its child one second apart returned ...43 and ...54. Every gate
# built on attempt_id (attempt_dir, attempt_check, complete_once, fresh_cell_log's cell-<id>)
# would therefore read a campaign's own continuation as a FOREIGN attempt and refuse it - the
# inverse of the rule. attempt_id returns an inherited RUN_ID first, so exporting it here makes
# the whole child tree one attempt: a continuation REUSES, a previous campaign is REFUSED.
# MATRIX_ATTEMPT stays as the explicit transport it has always been; this generalises it.
export RUN_ID="$ACCEPT_ATTEMPT"
# AND THE MATRIX'S RESULT FILE, for the reason full.out is rotated: step 4b below reads
# matrix-result.json to learn whether the matrix completed, and a matrix that dies before its first
# write would otherwise be read through the file an earlier run left in the same directory.
_ra_rotate_inherited "$ACCEPT_ATTEMPT" "$CAMP/matrix/matrix-result.json" >/dev/null
# AND THE LOGVOL SMOKE'S OWN DIRECTORIES, the fourth instance: the smoke refuses an output dir that holds another
# attempt (primitives.sh attempt_dir), so on 2026-11-28 the relaunch after an aborted attempt on the same package run
# died at second 0 - "contaminated subject: .../logvol-smoke-refutation holds attempt 20261128T214535Z-2814164".
for _d in "$CAMP/logvol-smoke-refutation" "$CAMP/logvol-smoke-bind"; do _ra_rotate_inherited_dir "$ACCEPT_ATTEMPT" "$_d" >/dev/null; done
_ra_stamp_inherited "$ACCEPT_ATTEMPT" "$CAMP/logvol-smoke.log" >/dev/null
# AND THE TWO MATRIX DIRECTORIES, the fifth and sixth: matrix.sh runs attempt_dir on MATRIX_OUT too, so the relaunch
# after the 2026-11-29 cell-smoke FAIL would have died the same way at smoke-win11-clean (it holds ATTEMPT-20261128T220348Z-2826652).
# Rotated only when they hold ANOTHER attempt's marker: ACCEPT_ATTEMPT=<same id> resumes the matrix, whose completed
# cells complete_once skips, and an unconditional move would throw that resume away.
for _d in "$CAMP/smoke-win11-clean" "$CAMP/matrix"; do
  for _m in "$_d"/ATTEMPT-*; do   # attempt_dir's own test, marker by marker
    if [ -e "$_m" ] && [ "${_m##*/ATTEMPT-}" != "$ACCEPT_ATTEMPT" ]; then
      _ra_rotate_inherited_dir "$ACCEPT_ATTEMPT" "$_d" >/dev/null; break
    fi
  done
done
_ra_stamp_inherited "$ACCEPT_ATTEMPT" "$CAMP/smoke-win11-clean.log" >/dev/null
ACC_PHASE=logvol-smoke; _acc_json running

# ---- 3c. THE BIND IS SMOKE-TESTED BEFORE THE EIGHT CELLS THAT COST HOURS ------------------------
# Campaign 40134888669 aborted 11 minutes in, on its first cell, because the guest could not see the
# log volume - after spending 10 of those minutes installing. The preparation gates written
# afterwards (campaign-preflight.sh 2b) check everything AROUND that bind and not one of them checks
# the bind. Owner: "and why we did not smoke test the bind". So it runs here, on a clone of the QWT
# golden, and it costs ~6 minutes against a campaign of hours.
#
# BOTH ARMS, EVERY RUN, and the refutation arm goes FIRST. With nothing attached the bind MUST
# refuse; if it answers ok there, then its receipt is not about the volume and a PASS of the other
# arm means nothing - a gate whose instrument is not checked each time is the decoration this
# project keeps paying for. 3 minutes buys that, and it is also the cheaper arm to fail on.
# A non-PASS STOPS THE CAMPAIGN HERE: the artefacts go to $CAMP/logvol-smoke-*/ (and not to a *.out
# in $CAMP: until 2026-11-11 record-acceptance.sh globbed those; it reads the campaign's JSON now).
# RASMOKE-A  (to the B marker: extracted and EXECUTED by
# tools/tests/accept-logvol-smoke-selftest.sh; neither marker names the other)
# AND THERE IS NO KNOB. Asked whether a LOGVOL_SMOKE=0 escape was acceptable, Jev answered 0.50 -
# no endorsement either way - and this project's rule is to ask before adding a guard knob at all.
# Six minutes against a campaign of hours does not need an off switch, and the one thing an off
# switch guarantees is that the run which most needed the gate is the run that skipped it.
for _arm in --no-attach ""; do
  _tag=$([ -n "$_arm" ] && echo refutation || echo bind)
  say "logvol smoke ($_tag arm): can a guest SEE the log volume, and does evidence reach the image?"
  # shellcheck disable=SC2086
  LOGVOL_SMOKE_OUT="$CAMP/logvol-smoke-$_tag" \
    ./tools/smoke/logvol-smoke.sh $_arm >>"$CAMP/logvol-smoke.log" 2>&1
  _src=$?
  # ITS VERDICT ROW, NOT THE LOG'S LAST LINE: the smoke's EXIT cleanup prints teardown lines after the
  # verdict (the cell smoke below had the same misquote). The out dir is per attempt (attempt_dir).
  _svd=$(command grep -av '^PASS' "$CAMP/logvol-smoke-$_tag/verdict.tsv" 2>/dev/null | tail -1 | tr '\t' ' ' | cut -c1-300)
  [ -n "$_svd" ] || _svd="no verdict row; the log's last line: $(tail -1 "$CAMP/logvol-smoke.log")"
  case "$_src" in
    0) say "logvol smoke ($_tag arm) PASS - $(tail -2 "$CAMP/logvol-smoke-$_tag/verdict.tsv" 2>/dev/null | tr '\t\n' '  ')" ;;
    2) die "logvol smoke ($_tag arm) could not measure (INVALID-RIG, rc=2): $_svd. The rig, not the bind - and a campaign is not started on a rig that cannot clone and boot a golden." ;;
    *) die "logvol smoke ($_tag arm) FAILED (rc=$_src): $_svd. This is campaign 40134888669 caught in minutes instead of after an install - fix the volume path before spending the cells." ;;
  esac
done
# RASMOKE-B

# ---- 3d. THE CELL SMOKE: the matrix's own win11-clean cell, alone, before the full matrix ---------
# The bind smoke above boots an INSTALLED golden with one stick. What it cannot reach is the clean
# cell's path: a fresh install under the priming sticks, its first PV-bound boot, the bind, and the
# boundary halt. So the matrix runs that one cell first, through the identical code (a second copy of
# the cell's logic would drift from the cell), into its own directory, and a non-PASS stops the
# campaign before the other cells are spent. The full matrix below runs every cell as before, so the
# record and the receipt still come from one complete matrix. A run whose cells are only this one
# skips it: its matrix IS the smoke.
if [[ " $CELLS " == *" win11-clean "* ]] && [ "$(wc -w <<<"$CELLS")" -gt 1 ]; then
  ACC_PHASE=cell-smoke; _acc_json running
  say "cell smoke: win11-clean alone (fresh install, priming sticks, first PV boot, bind, boundary halt) before the full matrix"
  _csl=$(wc -l 2>/dev/null < "$CAMP/smoke-win11-clean.log" || echo 0)
  MATRIX_WORK="$WORK" RELEASE_SETUP="$SETUP" RELEASE_ISO="$ISO" RELEASE_COMMIT="$HEAD" \
    CELLS="win11-clean" G10="$G10" G11="$G11" B10="$B10" B11="$B11" MATRIX_OUT="$CAMP/smoke-win11-clean" \
    POOL_SPACE_RUN="$ACCEPT_ATTEMPT" \
    ./mgmt/harness/matrix.sh >>"$CAMP/smoke-win11-clean.log" 2>&1
  _csrc=$?
  # THE MATRIX'S OWN VERDICT, NOT ITS LAST LINE. The last line is whatever the exit trap printed after
  # the verdict: acceptance 47458565156's first smoke died on the log-path proof, and this message
  # quoted the trap's restore WARN instead, which was then registered as the defect. The log is
  # appended across attempts, so only this run's lines (after _csl) are read.
  if [ "$_csrc" != 0 ]; then
    _csv=$(tail -n +"$((_csl + 1))" "$CAMP/smoke-win11-clean.log" | command grep -a -m1 'FATAL: ')
    _csm=$(tail -n +"$((_csl + 1))" "$CAMP/smoke-win11-clean.log" | command grep -a '=== MATRIX: ' | tail -1)
    die "cell smoke FAILED (matrix rc=$_csrc): ${_csm:-the matrix printed no === MATRIX: summary} ${_csv:+- first FATAL: $_csv}. The clean cell's path is broken; the full matrix would spend hours to find the same. Artefacts: $CAMP/smoke-win11-clean"
  fi
  say "cell smoke PASS - $(tail -1 "$CAMP/smoke-win11-clean.log")"
fi

ACC_PHASE=matrix; _acc_json running
say "matrix: while it runs its state is $CAMP/matrix/matrix-result.json (the cell running, counts by class) and its verdicts are rows in $CAMP/matrix/checks.jsonl"
# The campaign's stdout lands in $CAMP/full.out FOR A READER (acceptance.json names it as
# files.matrix_stdout). The record, the receipt and the stop below do not parse it: until 2026-11-11
# record-acceptance.sh globbed $CAMP/*.out and required the '=== MATRIX: n passed, n failed ==='
# footer in each; all three now come from $CAMP/matrix/matrix-result.json and checks.jsonl.
# matrix.sh takes its own output dir from MATRIX_OUT, not OUT.
MATRIX_WORK="$WORK" RELEASE_SETUP="$SETUP" RELEASE_ISO="$ISO" RELEASE_COMMIT="$HEAD" \
  CELLS="$CELLS" G10="$G10" G11="$G11" B10="$B10" B11="$B11" MATRIX_OUT="$CAMP/matrix" \
  POOL_SPACE_RUN="$ACCEPT_ATTEMPT" MATRIX_CALLER=release-acceptance \
  ./mgmt/harness/matrix.sh 2>&1 | tee -a "$CAMP/full.out" >>"$CAMP/runner.log"
MRC=${PIPESTATUS[0]}
# MRC goes on to carry this whole script's exit code (a failed feature test sets it to 1), so the
# matrix's own is kept apart for acceptance.json.
MATRIX_RC=$MRC; ACC_MATRIX_DONE=1; _acc_json running
say "matrix rc=$MRC (detail: $CAMP/full.out, artefacts: $CAMP/matrix)"

# ---- 4b. ABORT ON A FATAL, which this script did not do ----------------------------------------
# MEASURED 2026-10-22: mgmt/harness/matrix.sh FATALed and printed
#   "=== MATRIX: 75 passed, 6 failed - ABORTED on a log path that broke mid-cell ==="
# after a guest wedged in WIN11-upgrade, and the next statement here was the feature tests. They
# ran on a rig whose subject had just been hard-killed, win11-appvm never ran at all, and the
# operator had to stop the run by hand. MRC was read and then never consulted.
# An ABORTED matrix is FATAL and stops everything above it, and a product-FAIL cell aborts the matrix
# (its loop's end): no feature test runs on a campaign whose record already refuses the cut.
. "$(dirname "$0")/../mgmt/harness/wedge-gates-lib.sh" || {
  say "FAIL  cannot load wedge-gates-lib.sh - the fatal gate is the thing that stops a wedged run"
  _acc_json ended 2 fatal "cannot load wedge-gates-lib.sh"; exit 2; }
# A HELD SPECIMEN STOPS THE CAMPAIGN BEFORE ANYTHING ELSE IS ATTEMPTED. Checked here as well as
# in settle_rig, because the rig is occupied from that moment and nothing downstream can run.
if [ -s "$CAMP/specimen-held" ]; then
  _sv=$(tr -d '\r\n' < "$CAMP/specimen-held")
  say "[ERROR] STOP: $_sv is HELD (class=$(tr -d '\r\n' < "$CAMP/specimen-class" 2>/dev/null)) - its antecedent was not captured"
  say "         The hold ENDS deliberately, not by timeout: read the stick, then release it with"
  say "           source mgmt/harness/wedge-gates-lib.sh; wedge_release $_sv $(tr -d '\r\n' < "$CAMP/specimen-record" 2>/dev/null) '<why it is safe to end>'"
  say "         Until then this guest holds the rig, which is the intended trade: the specimen is the"
  say "         only copy of the state, and the campaign can be re-run."
  say "[ERROR] it holds the rig deliberately: a destroyed specimen cannot be retried, so the campaign"
  say "[ERROR] stops here rather than letting every later cell be refused with 'these are not Halted'."
  say "[ERROR] record: $(tr -d '\r\n' < "$CAMP/specimen-record" 2>/dev/null)"
  say "[ERROR] to resume the rig once it has been examined: qvm-remove -f $_sv (it is contaminated and"
  say "[ERROR] must be redeployed from its golden in any case)."
  _acc_json ended 1 specimen-held "$_sv is held as a specimen (record: $(tr -d '\r\n' < "$CAMP/specimen-record" 2>/dev/null))"
  exit 1
fi
# DID THE MATRIX COMPLETE - READ FROM ITS RESULT FILE, THROUGH THE ONE READER. NO TEXT IS MATCHED.
# Owner, 2026-11-11: "we were intended to stop grepping and make json parser instead, grep is
# unreliable". This stop was `grep -qaE '=== MATRIX: .* ABORTED'` over the matrix's captured stdout:
# one phrase. The matrix now states the fact as fields (matrix-result.json: state, finished,
# abort_line, complete), written by its exit trap on every exit path, and tools/acceptance_json.py
# reads them: exit 0 complete, 1 not complete, 2 no readable result. "Not complete" is every way of
# not finishing - an abort line, an exit before the footer, a result still saying "running" because
# the process died without its trap - and a MISSING file (this script moved any inherited one aside
# above) means the matrix died before it could write one. That is WIDER than the grep was,
# deliberately. MEASURED on rel-42584568371 (2026-11-09): the matrix exited 1 at 10:16:33 on
# assert_sole_guest's refusal ("another Windows guest is up - win10-acc"), with no footer and no
# ABORTED line, and this script ran feature tests until 11:00 on a campaign that could not be
# recorded.
# ANY non-zero stops: a reader that failed has not said "complete". The grep is gone and nothing
# stands behind the result file - it decides alone (Jev 2026-11-11 witness_removed_acceptable 0.65).
_mx_desc=$(python3 tools/acceptance_json.py matrix-complete "$CAMP" 2>>"$LOG"); _mx_rc=$?
if [ "$_mx_rc" -ne 0 ]; then
  case "$_mx_rc" in
    1) _mx_word="its result file says so" ;;
    2) _mx_word="it left no readable result file" ;;
    *) _mx_word="the reader failed, rc=$_mx_rc" ;;
  esac
  say "[ERROR] STOP: the matrix did not complete ($_mx_word) - ${_mx_desc:-the reader printed nothing, see $LOG}"
  say "[ERROR] the matrix did not finish, so the feature tests, the remainder suites and the receipt"
  say "[ERROR] are NOT run: they would execute against a rig the matrix did not finish with."
  for _wgc in "$CAMP"/matrix/wedge-*/class.txt; do
    [ -s "$_wgc" ] || continue
    say "[ERROR]   wedge record present: $(dirname "$_wgc") class=$(tr -d '\r\n' < "$_wgc")"
  done
  python3 tools/campaign-state.py "$CAMP" 2>&1 | tail -30 | tee -a "$LOG" >/dev/null
  _acc_json ended 1 matrix-incomplete "$_mx_word - $_mx_desc"
  exit 1
fi

# ---- 5. the feature tests this release is about ------------------------------------------------
# These are NOT a substitute for the campaign; they are the per-feature evidence a campaign cell
# does not cover. Each drives its own throwaway subject over quick-upgrade.
# NO STALE FEATURE RESULTS: $CAMP is per release-package run, so a re-run of the same run would otherwise find an earlier attempt's
# feature-*.json and record THEM - a skipped or failed feature test inheriting an old pass (Jev review 2026-10-02). Cleared first, always.
# (feature-*.out is what these results were until 2026-11-11; nothing reads one any more, and one left beside the JSON would mislead.)
rm -f "$CAMP"/feature-*.json "$CAMP"/feature-*.out
if [ "$SKIP_FEATURES" -eq 0 ]; then
  # SETTLE THE RIG FIRST. The campaign's appvm cells leave their AppVM RUNNING, and quick-upgrade
  # refuses to start while any other Windows guest is up ("REFUSED: these are not Halted") - the
  # serial-rig rule, working correctly. Without this the feature tests died 7 s after a 45-minute
  # campaign, reporting a harness collision as a feature failure. Shut them down and WAIT.
  # ...and BEFORE EACH feature test too: the feature tests leave their own subjects running (notify-errors-guest-test leaves
  # win11-nfy up for crop-before-map, by design), and on rz35 (2026-10-02) template-update's quick-upgrade was refused in 4 s by
  # "these are not Halted: win11-nfy" - a harness collision recorded as a feature failure.
  settle_rig(){ # $1 what the guests are being settled for
    say "settling the rig before $1"
    for vm in $(qvm-ls --raw-data --fields NAME,STATE 2>/dev/null | awk -F'|' '$1 ~ /^win1/ && $2!="Halted"{print $1}'); do
      say "  shutting down $vm (left running)"
      # A KILL IS THE LAST THING THAT EVER SEES THE LIVE STATE, so it is gated on a record.
      # MEASURED 2026-10-22: this line killed win11-acc at 600s having captured NOTHING - no screen,
      # no vcpu samples, no VMCS - and the resulting specimen has no resolvable RIP. It also could
      # not tell a wedge from a look-alike: win11-acc's qrexec answered rc=0 minutes later and it
      # halted cleanly, while win11-upgrade's guest in the same campaign never answered again.
      # So: classify first (host-side, deterministic), record, and only then kill - and if the
      # record is incomplete, leave the guest UP as the specimen rather than destroy it.
      # THE ACPI RETURN CODE IS THE STRONGEST INDICATOR WE HAVE, and this line used to throw it
      # away. `if ! qwt_shutdown` collapses four measured meanings - halted / no effect on the same
      # session / the guest rebooted / could not tell - into one boolean, on every guest, on the
      # exact path where a wedge is decided. Owner 2026-10-22: "can we RELIABLY detect 'ACPI is not
      # responding'? it is the main one". So: sample the host-side session identity first, keep the
      # rc, and hand both to the one mapping in wedge-gates-lib.sh.
      _x0=$(_wg_xid "$vm")
      qwt_shutdown "$vm" 600; _src=$?
      if [ "$_src" -ne 0 ]; then
        _wgd="$CAMP/matrix/wedge-$vm-$(date -u +%H%M%S)"
        say "[WARN]   $vm did not halt in 600s (qwt_shutdown rc=$_src) - classifying before anything kills it -> $_wgd"
        if wedge_collect "$vm" "$_wgd" >>"$LOG" 2>&1; then
          wedge_stage1 "$_wgd"
          # THE EXPENSIVE DUMP, ONLY WHEN IT WOULD MEAN SOMETHING. Two 300s-bounded hypervisor
          # captures per guest would otherwise be paid in this loop for every guest that did not
          # halt, to produce data that is now best-effort and labels the shape only. So: take it
          # when the cheap half says this is a wedge candidate, then re-run the pure stage 1 over
          # the richer record to pick the shape up.
          if [ "$(wedge_disposition "$WG_CLASS")" = undecided ]; then
            say "[WARN]   $vm is a wedge candidate - taking the hypervisor dump for the shape"
            wedge_collect_dump "$vm" "$_wgd" >>"$LOG" 2>&1 || true
            wedge_stage1 "$_wgd"
          fi
          # The ask ALREADY HAPPENED above, so stage 2 records that observation rather than asking
          # again - one ACPI ask per guest, and the one the rig was going to make anyway.
          # 600 is the deadline THIS path asked with, above - not WG_ACPI_BOUND. The record cites
          # what was measured (Jev 2026-10-22: the two bounds disagreeing was the one unhandled
          # confound in the whole predicate).
          wedge_acpi_record "$_wgd" "$_src" "$_x0" "$vm" 600 >>"$LOG" 2>&1
          if [ "$(wedge_disposition "$WG_CLASS")" = undecided ]; then
            wedge_stage2 "$_wgd"
            say "[WARN]   $vm ACPI=$(tr -d '\r\n' < "$_wgd/acpi-result" 2>/dev/null) -> $WG_CLASS"
          fi
          printf '%s\n' "$WG_CLASS" > "$_wgd/class.txt"; printf '%s\n' "$WG_WHY" > "$_wgd/why.txt"
          say "[WARN]   $vm classified $WG_CLASS - $WG_WHY"
          # SECONDARY EVALUATOR, REFERENCE ONLY. The class above is the verdict and is already
          # recorded; this asks Jev which KNOWN MECHANISM the record supports, and what single
          # capture would separate the rest. It cannot change the class, and a missing network
          # leaves a note rather than a gap.
          wedge_gates_jev "$_wgd" "$WG_CLASS" >>"$LOG" 2>&1 || true
          printf 'JEV (secondary evaluator, supplementary - the class above is the verdict):\n%s\n' "$WG_JEV" >> "$_wgd/jev.txt"
          say "[INFO]   Jev (reference only): $(printf '%s' "$WG_JEV" | tr '\n' ' ' | cut -c1-200)"
        else
          say "[WARN]   could not collect a record for $vm - killing it anyway would destroy the only state there is"
        fi
        # ONE SHOT, AND THE CAMPAIGN STOPS. A preserved specimen OCCUPIES THE RIG: every later cell
        # and every feature test would be refused with "these are not Halted", one after another,
        # which is a confusing cascade rather than a verdict - the same shape of defect as letting
        # the feature tests run after an aborted matrix. So the runner records WHICH guest is held
        # and stops deliberately at the next check, instead of continuing into refusals.
        if ! wedge_may_kill "$_wgd" "${WG_CLASS:-}" >>"$LOG" 2>&1; then
          say "[ERROR]  HOLDING $vm (class=${WG_CLASS:-unclassified}) - the ANTECEDENT was not captured"
          say "           A guest is held for exactly one reason now: another chance to read the stick,"
          say "           which answers what it did right before. The register dump does not hold it."
          printf '%s' "$WG_LINES" | sed 's/^/           /' | tee -a "$LOG" >/dev/null
          printf '%s\n' "$vm" > "$CAMP/specimen-held"
          printf '%s\n' "${WG_CLASS:-unclassified}" > "$CAMP/specimen-class"
          printf '%s\n' "$_wgd" > "$CAMP/specimen-record"
          MRC=1
          continue
        fi
        # Reached ONLY through wedge_may_kill above, which is a positive allowlist: the class is
        # one there is nothing left to preserve about (it answered ACPI, or it is already gone).
        say "[WARN]   kill permitted for $vm (class=${WG_CLASS:-unclassified}); the next clone from its volume may be dirty"
        timeout 60 qvm-kill "$vm" >/dev/null 2>&1
      fi
    done
    for i in $(seq 1 40); do
      busy=$(qvm-ls --raw-data --fields NAME,STATE 2>/dev/null | awk -F'|' '$1 ~ /^win1/ && $2!="Halted"{print $1}' | tr '\n' ' ')
      [ -z "$busy" ] && break
      [ "$i" = 1 ] && say "  waiting for: $busy"
      sleep 15
    done
    busy=$(qvm-ls --raw-data --fields NAME,STATE 2>/dev/null | awk -F'|' '$1 ~ /^win1/ && $2!="Halted"{print $1}' | tr '\n' ' ')
    [ -z "$busy" ] || say "WARNING: still not Halted after 10 min: $busy - $1 will likely be refused"
  }
  ACC_PHASE=features; _acc_json running
  settle_rig "the feature tests"

  # the list is shared with tools/acceptance-record-check.py, which requires every one of these in the record
  for t in $(grep -v -e '^#' -e '^[[:space:]]*$' tools/release-feature-tests.txt); do
    case " ${FEATURES_ONLY:-$t} " in *" $t "*) ;; *) say "--- feature test: $t - not in --features, not run"; continue ;; esac
    say "--- feature test: $t"
    ACC_PHASE="feature:$t"; _acc_json running
    [ "$t" = crop-before-map ] || settle_rig "feature test $t"   # crop-before-map rides the notify test's running subject
    case "$t" in
      notify-errors-guest-test)
        VM=win11-nfy PKG="$SETUP" OS_FAMILY="$F11" LOG="$WORK/$t.log" \
          ./mgmt/harness/notify-errors-guest-test.sh >>"$WORK/$t.out" 2>&1
        rc=$? ;;
      crop-before-map)
        # Rides the guest the notify test just left installed with the release - ONLY while it is Running.
        # Build-4.3.45.1357 a3: notify-errors left win11-nfy Transient (hung at its reboot-2 shutdown) and
        # this suite then asked that guest for its LogLevel 1 s later, an instrument-fail that named the
        # wrong cause; and a qrexec call to a guest that cannot answer queues in dom0.
        _nst=$(qvm-ls --raw-data --fields state win11-nfy 2>/dev/null)   # e2e-wait.sh w_state's form: this one qube only
        if [ "$_nst" = Running ]; then
          VM=win11-nfy LOG="$WORK/$t.log" ./mgmt/harness/crop-before-map.sh >>"$WORK/$t.out" 2>&1
          rc=$?
        else
          echo "[$(date +%H:%M:%S)] FAIL  its subject win11-nfy is '${_nst:-absent}' after notify-errors-guest-test, not Running - nothing was asked of it" >>"$WORK/$t.out"
          rc=2
        fi ;;
      updater-component)
        # THE UPDATER'S QUICK GATES, over GWeck's sealed German 25H2 TemplateVM. Minutes, guest-side,
        # no dom0 photography. It asserts what template-update never did - that the relay was BUILT,
        # vouched, listening on 8082 with parent=, served by the pass, and that a COUNT reached dom0
        # - so a relay that was never compiled is named here instead of surfacing an hour later as
        # an update-outcome symptom (fa5b416a, 2026-10-19: a bare `{ }` made the compile dead code,
        # and the silence was attributed to four other causes in turn). Same gates run again as
        # template-update's own preflight; one implementation in mgmt/harness/updater-gates-lib.sh.
        VM=win11de-uc PKG="$SETUP" FAMILY=win11dn REPORTER=gweck LOG="$WORK/$t.log" OUT="$WORK/$t.d" \
          ./mgmt/harness/updater-component-test.sh >>"$WORK/$t.out" 2>&1
        rc=$? ;;
      template-update)
        # THE UPDATER ON THE ONE CLASS IT SERVES. The proxied updater runs on TemplateVMs only, and until 2026-10-02 no release had
        # ever run an update pass on one - every update run was on StandaloneVM subjects (phase=skipped-standalone), which is how
        # GWeck's first-contact failure shipped in every release from 4.3.30 on. Owner: "the point of updater test is that it is
        # templateVM!" The subject is upgraded over the reporter's sealed German 25H2 TemplateVM golden and env-asserted as his.
        VM=win11de-tup PKG="$SETUP" FAMILY=win11dn REPORTER=gweck LOG="$WORK/$t.log" OUT="$WORK/$t.d" \
          ./mgmt/harness/template-update-test.sh >>"$WORK/$t.out" 2>&1
        rc=$? ;;
      supervision-gate)
        # THE ADR'S OWN RELEASE GATE, which until 2026-10-23 nothing ran.
        # docs/ADR-supervision.md has a section headed "Still owed on a guest (the release gate, win11
        # cell)" listing five items. mgmt/harness/supervision-e2e.sh existed, had a 17/0 offline
        # selftest, and was in NO list - not here, not in matrix.sh - so none of those five had ever
        # been measured in a campaign, and three of them had no runner anywhere (audited by content:
        # that harness mentioned no death-1, DEATH #1, 7023, 7031, 1460, wevtutil, QwtDeathReporter,
        # QwtEventSource, WaitForQdb or 4001). L9 was added for items 1 and 5.
        # ONLY THE COVERING CELLS RUN HERE: L1 deploy, L9 the install's supervision receipts (items 1
        # and 5), L2 the clean boot/shutdown negative control (item 4), L8 a death during a shutdown
        # reported EXACTLY once (item 2). Not the whole 10-cell routine - L3/L6/L7/L7C answer other
        # questions, and L4 restarts the agent on purpose, which must never run inside a release
        # campaign (it takes the toast bridge down with it).
        # L8 IS BACK IN THIS LIST, AND MY REASON FOR REMOVING IT WAS WRONG. RETRACTED 2026-10-23.
        # I took L8 out claiming its clause conflicted with 95cd3faa (the catch-up not reading the
        # previous boot's backlog), on the strength of a FAIL that said "a death WAS recorded and
        # nobody was told". That FAIL came from MY counter being blind: the cell globbed
        # `qwt-report-death*.log` while the reporter writes `qwt-deaths.log`, so deaths_before and
        # deaths_after were always 0. The guest's own log says the opposite -
        #     18:01:00 DEATH #1 NEW Application/4002#339 ... wgcbroker.exe exited without being asked to
        #     18:01:01 DEATH #1 notified to dom0 as wgcbroker.death-1
        # - the death WAS reported. There is no conflict with 95cd3faa to resolve, and no product P1
        # was filed on it. The glob is fixed in all four consumers.
        # WHAT L8 NOW ALSO ASSERTS, because this is where the real defects were: that ONE broker
        # death produces exactly ONE dom0 row. It produced two (wgcbroker.death-1 AND
        # gui-agent.deslice-down), which is the double the owner saw, and the cell now counts both
        # from the writers' own logs. Its window is swept too (cell L8W) - it never was, and
        # "if the sweep was not run, it is same as no sweep".
        # STILL NOT COVERED, and recorded in the ADR rather than implied: item 3 (a forced WaitForQdb
        # timeout and the SCM restart) and item 2's forced-crash-while-up death-1/death-2 numbering.
        # --build: the sweep inside this gate upgrades a golden in L1, so without the package
        # version the analyzer bills the GOLDEN's errors to the candidate and leaves
        # candidate_build_absent unevaluated. matrix.sh has passed it since 2026-10-23; this gate
        # grades the same product and must carry the same dispositions.
        ./mgmt/harness/supervision-e2e.sh --iso "$ISO" --subject "$F11-sup" --golden "$F11-qwt" \
          ${PV:+--build "$PV"} --cells "L1 L9 L2 L8" >>"$WORK/$t.out" 2>&1
        rc=$? ;;
      uac-on)
        # THE ONE SUBJECT WITH UAC ON. The reporter runs with it on and every other subject here has it off, so the
        # fixes that only a split token triggers - the bridge's leftovers, the handoff file's delete, the elevated
        # sender - had no check that could fail. Over his sealed German 25H2 golden, env-asserted as his.
        VM=win11de-uac PKG="$SETUP" FAMILY=win11dn REPORTER=gweck LOG="$WORK/$t.log" OUT="$WORK/$t.d" \
          ./mgmt/harness/uac-on-test.sh >>"$WORK/$t.out" 2>&1
        rc=$? ;;
      *)
        # A listed test with no arm would otherwise inherit rc from the PREVIOUS test - a stale PASS (tools/check-cell-coverage.sh
        # also refuses such a list at commit time).
        say "no runner arm for feature test '$t' - tools/release-feature-tests.txt names it"; rc=2 ;;
    esac
    # AN INSTRUMENT FAILURE IS NOT A PRODUCT FAILURE, AND MUST NOT BE READ AS ONE. Every feature
    # test here exits 2 when it could not measure the product at all; this loop used to print FAIL
    # for any nonzero rc, so the 4.3.36 gate recorded crop-before-map (a suite that could not pass
    # at the shipped LogLevel) and template-update (env-assert on a subject nothing could build)
    # as DEFECTS OF THE PRODUCT. Jev, asked what would most change a verdict on the fix for the
    # first of those: gate-classifies-instrument-as-product 0.99.
    # WHAT DOES NOT CHANGE: the run still fails and the acceptance is still NOT recorded, so
    # nothing ships on an instrument failure. A suite that measured nothing has not cleared the
    # product, and treating "could not measure" as a pass is the one outcome worse than either.
    # Each feature test's exit travels into the coverage receipt (step 7), where 2 is INSTRUMENT (uncovered)
    # and any other non-zero is a product failure (covered, result fail) - tools/coverage-receipt.py.
    FEATRCS="${FEATRCS:-} --feature $t=$rc"
    # AND THE DECLARED CLASS TRAVELS WITH IT, or the receipt infers class from the exit code alone.
    # Measured in campaign 42400226595: supervision-gate had BREACHES 0 and 5 of 6 cells PASS, and its
    # one failing row was `SW FAIL ... status=DATA` - missing data, which verdict-lib.sh:11 calls
    # INVALID-INSTRUMENT, never FAIL. The receipt saw a non-zero exit and recorded a PRODUCT regression.
    # A suite that writes verdicts.tsv declares its own class there; coverage-receipt.py reads it and may
    # never turn a non-zero exit into a pass. Two anchors, because the arms differ and neither is a path
    # this script invents: the arms that pass OUT="$WORK/$t.d" have the ledger right there, and a suite
    # that picks its own evidence dir PRINTS it. No ledger -> no flag -> unchanged behaviour.
    tled=""
    [ -s "$WORK/$t.d/verdicts.tsv" ] && tled="$WORK/$t.d/verdicts.tsv"
    if [ -z "$tled" ]; then
      tdir=$(grep -aoE 'evidence in [^ ]+' "$WORK/$t.out" 2>/dev/null | tail -1 | sed 's/^evidence in //')
      [ -n "$tdir" ] && [ -s "$tdir/verdicts.tsv" ] && tled="$tdir/verdicts.tsv"
    fi
    [ -n "$tled" ] && FEATLEDGERS="${FEATLEDGERS:-} --feature-ledger $t=$tled"
    ACC_FEATS="${ACC_FEATS}${t}|${rc}|${tled}"$'\n'; _acc_json running
    # THE POINTER MUST NAME A FILE THAT EXISTS. Both lines below said "see $WORK/$t.log", but only the
    # arms that pass LOG= write one (notify, crop-before-map, updater-component, template-update);
    # EVERY arm redirects into "$WORK/$t.out", and supervision-gate - the arm whose failures are the
    # ones most likely to be read - passes no LOG at all. MEASURED 2026-11-07 in the campaign at
    # a3dfdd79a00a: the feature-test failure line sent its reader to a path that has never existed on
    # any run. Name the .out, which is always there, and add the .log only when it is.
    tsee="$WORK/$t.out"; [ -s "$WORK/$t.log" ] && tsee="$tsee and $WORK/$t.log"
    if [ $rc -eq 0 ]; then say "PASS  $t"
    elif [ $rc -eq 2 ]; then say "INSTRUMENT  $t (rc=2 - the suite could not measure the product; this is NOT a product defect, and the run still fails: see $tsee)"; MRC=1
    else say "FAIL  $t (rc=$rc, see $tsee)"; MRC=1; fi
    # A FEATURE TEST IS PART OF THE RECORDED VERDICT, AND IT SAYS SO AS JSON. record-acceptance.sh derives the record from
    # the campaign directory, so the feature tests used to be invisible to it (rz30 recorded CLEAN with both never run).
    # Each leaves $CAMP/feature-<test>.json there - its exit code and its ledger, as fields - and
    # tools/acceptance-record-check.py requires feature-<test> among the recorded cells. Until 2026-11-11 this was a
    # synthetic PROSE file, a "cells:" line and a fake "=== MATRIX: 1 passed, 0 failed ===" footer, written here only so the
    # recorder could grep it back: two of our own scripts exchanging a verdict as text. Any non-zero exit makes the group
    # not clean, which is what makes the gate refuse the ISO; whether it was the product or the instrument is the
    # coverage receipt's to say, from the ledger.
    # A result that cannot be written fails the run: the record would lack the test and read PARTIAL.
    python3 tools/acceptance_json.py feature-result "$CAMP" "$t" "$rc" --ledger "$tled" --out "$WORK/$t.out" \
        --attempt "${ACCEPT_ATTEMPT:-}" >>"$LOG" 2>&1 \
      || { say "FAIL  could not write $CAMP/feature-$t.json (see $LOG) - the record will not show this test"; MRC=1; }
    # A PRODUCT-FAIL STOPS THE ACCEPTANCE HERE, as it stops the matrix: the record refuses the cut.
    if [ $rc -ne 0 ] && [ $rc -ne 2 ]; then
      say "[ERROR] STOP: feature test $t is a product-FAIL - the record refuses this cut, so no later test is run"
      _acc_json ended 1 product-fail "feature test $t rc=$rc"
      exit 1
    fi
  done
  # The chain's next step (tools/gate-remainder.sh) refuses beside any running Windows guest, and the last
  # feature test may leave its subject up: run 47349702602 handed over with win11de-uac Running (uac-on).
  settle_rig "the chain's next step"
else
  say "feature tests SKIPPED by --skip-features (say so in any report: this is not a full run)"
fi

# ---- 6. record ----------------------------------------------------------------------------------
# The verdict is DERIVED by record-acceptance.sh from what the campaign wrote as JSON (the matrix's
# result and rows, each feature test's result), never passed in and never read off a log line.
say "--- recording the acceptance verdict against the ISO"
ACC_PHASE=record; _acc_json running
if bash tools/record-acceptance.sh --iso "$ISO" --campaign "$CAMP" >>"$LOG" 2>&1; then
  say "PASS  acceptance recorded"; ACC_RECORDED=yes
else
  say "FAIL  acceptance NOT recorded - tools/cut-release.sh will refuse this ISO, which is correct"
  MRC=1; ACC_RECORDED=no
fi
ACC_PHASE=receipt; _acc_json running

# ---- 7. the coverage receipt ---------------------------------------------------------------------
# WHAT THIS RUN ACTUALLY COVERED, written where the release-cut gate reads it (docs/ADR-acceptance.md
# section 4). DERIVED by tools/coverage-receipt.py from the matrix's own verdict ROWS (checks.jsonl, read
# through tools/acceptance_json.py - no log line), never from the intended cell list (this block used to
# name every cell in $CELLS whatever happened - a receipt is a record, not an intention). PRODUCT-FAIL
# and INSTRUMENT-FAIL are told apart (PLAN-acceptance-optimization section 6): a cell whose failing rows
# are all class INVALID and a feature test exiting 2 could not MEASURE the product - they are listed
# under instrument_fail and left OUT of `suites`, so the gate below (and the release-cut hook, which
# re-runs the same check) refuses the cut until they are re-run; a cell with a FAIL row - the product -
# is covered (it ran and measured) with result=fail, and the acceptance RECORD refuses the cut (Jev
# 2026-10-13: covered-with-fail-flag 0.94).
# THE RECEIPT IS NAMED BY THE BUILD TAG, and this run's verdicts MERGE into it per module through
# tools/coverage-receipt.py's one rule (docs/ADR-acceptance.md section 7). Until 2026-11-11 the name
# was `git rev-parse HEAD` read HERE, at the end of a multi-hour run - the harness checkout, not the
# build - and the range ended at HEAD. Owner: «we are not accepting "head", we accept a precise
# build». The harness sha read at step 1b is passed only as --harness: the provenance of each verdict,
# which the merge rule reads to let an instrument fix take effect and to refuse a no-change re-run from
# turning a product-fail green. The range is the PACKAGE's: the newest release tag before the BUILD
# commit, to the build commit - the same range tools/cut-release.sh and tools/hooks/release-cut-gate.sh compute.
COVFILE="scratchpad/gate-coverage-$BUILDTAG.json"
mkdir -p scratchpad
GSBASE=$(git describe --tags --abbrev=0 --match 'v[0-9]*' "$HEAD^" 2>/dev/null || git rev-list --max-parents=0 "$HEAD" 2>/dev/null)
GSRANGE="${GSBASE:-?}..$HEAD"
{
  # package-verify is rc 0 here by construction: step 3 dies on any other outcome before a guest is touched.
  # shellcheck disable=SC2086  # FEATRCS and FEATLEDGERS are lists of --feature/--feature-ledger words
  if python3 tools/coverage-receipt.py --out "$COVFILE" --build "$BUILDTAG" --campaign "$CAMP" --cells "$CELLS" ${FEATRCS:-} ${FEATLEDGERS:-} \
       --package-verify-rc 0 --package-run "$RUN" --built-from "$HEAD" --range "$GSRANGE" \
       --harness "$HARNESS" --run "$CAMP" --attempt "${ACCEPT_ATTEMPT:-}" >>"$LOG" 2>&1; then
    say "coverage receipt: $COVFILE - $(python3 -c "import json,sys;r=json.load(open(sys.argv[1]));print('covered %d, product_fail %s, instrument_fail %s, not_run %s' % (len(r['suites']), r['product_fail'] or '-', r['instrument_fail'] or '-', r['not_run'] or '-'))" "$COVFILE")"
    ACC_RECEIPT_WRITTEN=1
  else
    say "FAIL  coverage receipt could not be written (see $LOG) - no receipt, no cut"; MRC=1
  fi
  if [ -f tools/gate-scope.py ] && [ -s "$COVFILE" ]; then
    if [ -n "$GSBASE" ] && python3 tools/gate-scope.py check "$COVFILE" "$GSRANGE" >>"$LOG" 2>&1; then
      say "PASS  gate scope: this run covers what the diff requires"; ACC_SCOPE=pass
    else
      # THIS SCRIPT'S EXIT CODE GRADES WHAT THIS SCRIPT RAN. On a FULL plan the receipt it just wrote
      # can never satisfy gate-scope by itself: six of the required suites belong to tools/gate-remainder,
      # which the chain runs NEXT (its step 3) and merges into this same receipt. MEASURED 2026-10-30,
      # 10-31 and 11-01: every full run ended this step with "FAIL gate scope" + exit 1 over 6 clean
      # cells and 5 passing feature tests, and the chain's final exit carried that 1 - a green full run
      # could not end green. So: a required suite of OUR OWN repertoire (package-verify, a cell in
      # $CELLS, a feature test) missing from the receipt is a FAIL here - it ran here or nowhere; one
      # outside it is named and left to the remainder, and the cut still refuses until that has run.
      _mine=$(python3 - "$COVFILE" "$GSRANGE" "$CELLS" <<'PYSCOPE' 2>>"$LOG"
import json, subprocess, sys
cov, rng, cells = sys.argv[1], sys.argv[2], sys.argv[3].split()
req = json.loads(subprocess.run([sys.executable, 'tools/gate-scope.py', 'required', rng, '--json'],
                                capture_output=True, text=True, check=True).stdout)
have = set(json.load(open(cov, encoding='utf-8')).get('suites') or [])
feats = [l.strip() for l in open('tools/release-feature-tests.txt', encoding='utf-8')
         if l.strip() and not l.startswith('#')]
mine = {'package-verify'} | set(cells) | set(feats)
missing = set(req['suites']) - have
print('MINE ' + ' '.join(sorted(missing & mine)))
print('THEIRS ' + ' '.join(sorted(missing - mine)))
print('REQ %d HAVE %d' % (len(req['suites']), len(have & set(req['suites']))))
PYSCOPE
)
      _mm=$(printf '%s\n' "$_mine" | sed -n 's/^MINE //p'); _mt=$(printf '%s\n' "$_mine" | sed -n 's/^THEIRS //p')
      _mn=$(printf '%s\n' "$_mine" | sed -n 's/^REQ //p')
      if [ -z "$_mine" ]; then
        say "FAIL  gate scope: the check refused and the split could not be computed (see $LOG) - the release-cut gate will refuse the cut"; MRC=1
        ACC_SCOPE=refused-split-unknown
      elif [ -n "${_mm// /}" ]; then
        say "FAIL  gate scope: required suites of THIS run's own repertoire are not in the receipt: $_mm (see $LOG) - the release-cut gate will refuse the cut"; MRC=1
        ACC_SCOPE="refused-own-suites-missing:$_mm"
      else
        ACC_SCOPE="own-part-covered-rest-left-to-remainder:$_mt"
        say "gate scope: this run covers its part - required ${_mn%% HAVE *}, in the receipt ${_mn##* }; left to tools/gate-remainder (the chain's next step):$( [ -n "${_mt// /}" ] && echo " $_mt" || echo " nothing it names") - the cut refuses until that has run and merged"
      fi
    fi
  fi
}

say "=== release acceptance for $PV: $( [ $MRC -eq 0 ] && echo COMPLETE || echo INCOMPLETE/FAILED ) ==="
say "setup: $SETUP"
say "iso:   $ISO"
ACC_PHASE=done; _acc_json ended "$MRC"
say "json:  $ACC_JSON (this run as fields: result, the matrix, each feature test, the receipt)"
exit $MRC
