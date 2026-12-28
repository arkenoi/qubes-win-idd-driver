#!/bin/bash
# campaign-preflight.sh - EVERY REASON NOT TO START A CAMPAIGN, in one place that can be tested.
#
#   mgmt/harness/campaign-preflight.sh <release-package-run-id>
#
# Exit: 0 clear to launch · 11 the rig is busy · 12 the entry images are wrong · 13 the package or
#       the product is wrong · 14 CI is not green for the package's commit · 2 usage.
#
# WHY THIS IS A TRACKED FILE. It is the one thing standing between a mistake and FOUR HOURS of
# exclusive rig time - plus the operator's screen, which the visual cells take over - so every refusal
# is here, reviewed, and seen to fire once by hand before it is trusted (CLAUDE.md).
#
# EVERY EXTERNAL IS OVERRIDABLE (gh, qvm-check, the golden tool, the CI reader), so a refusal can be
# driven against stubs and the REAL code path runs; nothing stubs this script itself.
set -uo pipefail
cd "$(git rev-parse --show-toplevel 2>/dev/null || echo .)" || exit 2

# --probe-primitives <vm>: EXERCISE THE SEALED PRIMITIVES AGAINST A REAL TAGGED GUEST, and report
# what each one measured. Jev called this a missing measurement at 0.67 on the step-9 review: the six
# primitives were proven to parse and to resolve their callers, and not one had been run against a
# guest. A primitive that has never answered about a real guest is a reason not to start a campaign,
# which is what this file is for.
# WHAT IT MUTATES: it BOOTS the subject if it is halted, and clock_correct then syncs that guest's
# clock - which is the primitive's own job, and what every cell entry path does. Nothing is shut
# down, killed, detached or reinstalled, and the subject is left running for the caller to use.
if [ "${1:-}" = --probe-primitives ]; then
    PROBE_VM="${2:?usage: $0 --probe-primitives <vm>}"
    # shellcheck source=/dev/null
    . mgmt/harness/primitives.sh
    . mgmt/harness/vmlock.sh 2>/dev/null || true
    command -v vm_lock >/dev/null 2>&1 && vm_lock "$PROBE_VM"
    _pf_rc=0
    # SCOPED TO THE ATTEMPT. This defaulted to a FIXED path, so every probe run wrote over the
    # last and no reader could tell which run an artefact belonged to - the Step 10 defect, live,
    # in the one script whose job is to prove the primitives work.
    _pf_out="${PROBE_OUT:-scratchpad/primitive-probe/$(attempt_id)}"
    echo "--- probing the sealed primitives against $PROBE_VM (out: $_pf_out)"
    # Single-VM query by name: a bare qvm-ls fires denied admin calls into the owner's dom0 journal.
    _pf_state=$(qvm-ls --raw-data --fields NAME,STATE "$PROBE_VM" 2>/dev/null \
                | awk -F'|' -v n="$PROBE_VM" '$1==n{print $2}')
    [ -n "$_pf_state" ] || { echo "REFUSE: $PROBE_VM does not exist" >&2; exit 11; }
    attempt_dir "$_pf_out" || return 1
    if [ "$_pf_state" != Running ]; then
        # A halted subject is BOOTED: clock_correct and package_identity read the guest, so a
        # primitive exercised only against a halted domain has not been exercised at all. Start and
        # wait are the committed pair from quick-upgrade.sh, not a hand-rolled loop.
        echo "  $PROBE_VM is $_pf_state - booting it so the probe runs against a live guest"
        # shellcheck source=/dev/null
        . mgmt/harness/e2e-wait.sh
        _pf_log(){ echo "  $*"; }
        timeout -k 10 150 qvm-start "$PROBE_VM" >"$_pf_out/start.out" 2>&1 & disown
        sleep 8
        w_session "$PROBE_VM" 900 "probe" "$_pf_out" _pf_log || {
            echo "REFUSE: $PROBE_VM reached no session in 900 s - the probe measures nothing. See $_pf_out" >&2
            exit 11; }
    fi

    if _cc=$(clock_correct "$PROBE_VM" 120 2>&1); then
        printf '  clock_correct   MEASURED  %s\n' "$(printf '%s' "$_cc" | tr '\n' ' ')"
    else
        printf '  clock_correct   FAILED    %s\n' "$(printf '%s' "$_cc" | tr '\n' ' ')"; _pf_rc=1
    fi

    # fresh_cell_log is the one every other collection path now goes through, so it is the one that
    # most needs to have answered about a real guest once.
    _pf_since=$(date -u -d '30 minutes ago' '+%Y-%m-%dT%H:%M:%SZ')
    if _cell=$(fresh_cell_log "$PROBE_VM" "$_pf_out" "$_pf_since" none "primitive probe"); then
        printf '  fresh_cell_log  COMPLETE  %s\n' "$_cell"
    else
        printf '  fresh_cell_log  rc=%s (gaps are named in the manifest) %s\n' "$?" "${_cell:-no directory}"
        [ -n "${_cell:-}" ] || _pf_rc=1
    fi
    if [ -n "${_cell:-}" ]; then
        printf '  package         %s\n' "$(sed -n '1p' "$_cell/cell.txt" 2>/dev/null)"
        printf '  manifest        %s\n' "$([ -s "$_cell/package/manifest.json" ] && echo present || echo ABSENT)"

        # The step-15 order, against a live guest: the package is already collected ABOVE, so the
        # ACPI request comes LAST and the gate reads what both recorded. A guest whose logs hold no
        # qrexec-wrapper record yields 'none', which step 15 allows; 'unrecorded' is the refusal.
        printf '  qrexec_last_packet        %s\n' "$(qrexec_last_packet "$PROBE_VM" "$_cell")"
        if _ue=$(unusable_evidence "$PROBE_VM" "$_cell" 2>&1); then
            printf '  unusable_evidence  OPEN   %s\n' "$_ue"
        else
            printf '  unusable_evidence  REFUSED (no verdict may be emitted) %s\n' "$_ue"
        fi
        # Asking ACPI also hands the subject back halted instead of left running by a probe.
        # package_identity, the sixth primitive and the only one never exercised. A setup root is
        # OPTIONAL because the match branch needs a tree whose reference binary IS the guest's
        # build; the MISMATCH branch - the one step 9 asks to be seen failing - needs only a
        # reference that differs, which is what a deliberately-wrong tree provides.
        if [ -n "${3:-}" ]; then
            if _pi=$(package_identity "$PROBE_VM" "$3" 2>&1); then
                printf '  package_identity   MATCH   %s\n' "$_pi"
            else
                printf '  package_identity   rc=%s (1=mismatch, 2=unchecked)\n' "$?"
                printf '%s\n' "$_pi" | sed 's/^/      /'
            fi
        else
            echo "  package_identity   SKIPPED - no setup root given (pass one as the 3rd argument)"
        fi

        printf '  toolstack_accept          %s\n' "$(toolstack_accept "$PROBE_VM" acpi 2>&1)"
        if _ue=$(unusable_evidence "$PROBE_VM" "$_cell" 2>&1); then
            printf '  unusable_evidence  OPEN   %s\n' "$_ue"
        else
            printf '  unusable_evidence  still REFUSED %s\n' "$_ue"
        fi
    fi
    exit "$_pf_rc"
fi

# --run-promoted <vm> [outdir]: RUN THE PROMOTED CHECKS AGAINST A LIVE GUEST.
# mgmt/harness/promoted-checks.sh needs a booted guest with a session and NOTHING COULD LAUNCH IT:
# it was a standalone entry point with no caller, which is why a syntax error sat in it from
# 2026-10-07 to 2026-10-27 (an apostrophe inside a psrun payload - bash would not even load the
# file) and nothing noticed. A committed launcher is the durable half of that fix; the reworded
# comment is only the half that makes it parse.
# WHAT IT MUTATES: boots the subject if it is halted, then hands it to promoted-checks.sh, which
# takes the same per-guest lock and passes straight through (vmlock is re-entrant within one job via
# QWT_VMLOCK_HELD). The subject is left RUNNING - nothing here halts, kills or detaches it.
if [ "${1:-}" = --run-promoted ]; then
    RP_VM="${2:?usage: $0 --run-promoted <vm> [outdir]}"
    RP_OUT="${3:-scratchpad/promoted-$RP_VM-$(date -u +%Y%m%dT%H%M%SZ)}"
    # shellcheck source=/dev/null
    . mgmt/harness/vmlock.sh 2>/dev/null || true
    command -v vm_lock >/dev/null 2>&1 && vm_lock "$RP_VM"
    # Single-VM query by name: a bare qvm-ls fires denied admin calls into the owner's dom0 journal.
    RP_STATE=$(qvm-ls --raw-data --fields NAME,STATE "$RP_VM" 2>/dev/null \
               | awk -F'|' -v n="$RP_VM" '$1==n{print $2}')
    [ -n "$RP_STATE" ] || { echo "REFUSE: $RP_VM does not exist" >&2; exit 11; }
    mkdir -p "$RP_OUT"
    echo "--- promoted checks against $RP_VM (out: $RP_OUT)"
    if [ "$RP_STATE" != Running ]; then
        echo "  $RP_VM is $RP_STATE - booting it; every check below reads the live guest"
        # shellcheck source=/dev/null
        . mgmt/harness/e2e-wait.sh
        _rp_log(){ echo "  $*"; }
        timeout -k 10 150 qvm-start "$RP_VM" >"$RP_OUT/start.out" 2>&1 & disown
        sleep 8
        w_session "$RP_VM" 900 "promoted" "$RP_OUT" _rp_log || {
            echo "REFUSE: $RP_VM reached no session in 900 s - the checks would measure nothing. See $RP_OUT" >&2
            exit 11; }
    fi
    # exec keeps this pid, so the vmlock sentinel (tail --pid=<leader>) stays valid across it.
    exec bash mgmt/harness/promoted-checks.sh "$RP_VM" "$RP_OUT"
fi
PKG="${1:-}"
[ -n "$PKG" ] || { echo "usage: $0 <release-package-run-id>" >&2; exit 2; }

GH_BIN="${GH_BIN:-gh}"
GOLDEN_SH="${GOLDEN_SH:-mgmt/golden.sh}"
QVM_CHECK="${QVM_CHECK:-qvm-check}"
CI_STATE="${CI_STATE:-python3 tools/ci-state.py}"
GOLDENS_DIR="${GOLDENS_DIR:-mgmt/goldens}"
FIXTURES_DIR="${FIXTURES_DIR:-mgmt/fixtures}"
# The fix under test must be IN the package. Named rather than assumed, so a campaign cannot be run
# against a build that predates the thing it is meant to prove.
# EVERY FIX THIS CAMPAIGN IS MEANT TO PROVE, as <file>:<marker> pairs. One pair was enough while one
# fix was under test; a campaign that tests a package missing the P1 fix would report a clean run for
# a build that cannot have fixed it, which is the shape of a receipt for work nobody did. Add a pair
# when a campaign is the receipt for a new fix.
# 2026-10-24: the two new pairs are the fixes the NEXT campaign is the receipt for, added under this
# paragraph's own rule. AND THE PATH MATTERS: this check reads `git show $PKGSHA:<file>` out of THIS
# repo, and `agent/` is a SUBMODULE - a gitlink, not a tree - so no marker inside agent/ can ever
# resolve here. The first attempt named agent/gui-agent/wgcbroker_ipc.h and the suite caught it as
# "does not carry CropWinValid" against a commit that does. Most product fixes live in that
# submodule, so until this check can follow a gitlink, a fix there has to be named through a
# parent-repo file that moves with it - here the broker, which writes the same flag.
# CropWinValid is the ABI 28 flag whose absence made the de-slice crop warning
# fire on three win11 cells of run 40037710497 (findings/issues.md DESLICECROPFALLSBACKONWIN11 is OPEN
# until a campaign measures it on a build that HAS it - so a package without it cannot be that
# receipt). cut_predecessor is the ingestion-time sweep exclusion: without it the campaign's own
# verdict is computed over the predecessor's lines, which is what voided run 40037710497's.
FIX_MARKERS="${FIX_MARKERS:-guest/qwt-report-death.ps1:Test-QwtDeathMarkIsThisBoot tools/notifhost/notifhost.cpp:NotifyDeferDrain tools/wgcbroker/wgcbroker.cpp:CropWinValid tools/log-sweep.py:cut_predecessor}"
ENTRY_GOLDENS="${ENTRY_GOLDENS:-win10-base win11r-base win11r-qwt}"
ENTRY_FIXTURES="${ENTRY_FIXTURES:-win10-iqi:win10-base win11-iqi:win11r-base}"
SUBJECTS="${SUBJECTS:-win11r-lt win10-clean win11-clean win10-appvm win11-appvm win10-acc win11-acc}"
# THE DRIFT SET IS DERIVED, NOT TYPED. It was the hand-written five-entry list
# "agent guest packaging driver tools/notifhost" until 2026-10-25, and release-package.yml's own
# `paths:` trigger carried NINETEEN. Measured against the artifact of package 40232828458, not
# against the workflow: it ships bin/wgcbroker.exe and tools/qubesdb-read.exe, whose sources are
# tools/wgcbroker/ and tools/qubesdb-read/ - and NEITHER was in the list, so this check could log
# "no product drift since" with a stale shipped binary. This same file already named
# tools/wgcbroker/wgcbroker.cpp in FIX_MARKERS twelve lines up, so the two lists disagreed with
# each other inside one file.
# The authoritative set is "the paths whose change obliges a new package", which is exactly what
# release-package.yml's trigger declares and is already maintained there. Deriving it means the
# next path added to the build cannot silently fall outside the gate.
# IF DERIVATION FAILS, THIS DIES. An empty or partial list makes the drift check INERT while still
# printing "no product drift since" - a worse outcome than refusing, and the class that has cost
# this project repeatedly (a predicate fed a constant at its call site is inert).
_RPYML=".github/workflows/release-package.yml"
if [ -z "${PRODUCT_PATHS:-}" ]; then
    PRODUCT_PATHS=$(python3 - "$_RPYML" <<'PY'
import re, sys
try:
    src = open(sys.argv[1]).read()
except OSError as e:
    sys.exit("cannot read %s: %s" % (sys.argv[1], e))
m = re.search(r"\n\s*paths:\s*\n((?:[ \t]*(?:#.*|-\s*'[^']+')[ \t]*\n)+)", src)
if not m:
    sys.exit("no 'paths:' block in %s" % sys.argv[1])
ps = [p[:-3] if p.endswith("/**") else p for p in re.findall(r"-\s*'([^']+)'", m.group(1))]
if len(ps) < 5:
    sys.exit("only %d path(s) parsed from %s - refusing a drift set that small" % (len(ps), sys.argv[1]))
print(" ".join(sorted(set(ps))))
PY
    ) || die 13 "could not derive PRODUCT_PATHS from $_RPYML - the reason is the python line on stderr just above. The drift check would be INERT, so this campaign stops here instead"
    [ -n "$PRODUCT_PATHS" ] || die 13 "derived an EMPTY PRODUCT_PATHS from $_RPYML - refusing to run a campaign whose drift check cannot fail"
fi
# NOT FINISHED IS NOT RED (ci-state says CI 2). A package that built while another workflow was still
# compiling used to kill the run; an unfinished gate is worth waiting for, a red one never is.
CI_WAIT_SECONDS="${CI_WAIT_SECONDS:-3600}"
CI_POLL_SECONDS="${CI_POLL_SECONDS:-60}"

log(){ printf '%s %s\n' "$(date -u '+%H:%M:%S')" "$*"; }
die(){ local rc=$1; shift; log "[ERROR] STOP: $*"; exit "$rc"; }

# ---- 1. the entry images ------------------------------------------------------------------------
for g in $ENTRY_GOLDENS; do
    "$GOLDEN_SH" verify "$g" >/dev/null 2>&1 || die 12 "golden $g does not verify"
    log "golden $g verifies"
done
# A FIXTURE MUST TRACE TO THE SEAL THAT IS ACTUALLY ON THE RIG. Six seals for ABSENT images once made
# this rig look like it had goldens it did not, so the fixture's recorded base seal is compared with
# the golden's live one rather than merely existing.
for fx in $ENTRY_FIXTURES; do
    v=${fx%%:*}; b=${fx##*:}
    [ -f "$FIXTURES_DIR/$v.json" ] || die 12 "no fixture record for $v"
    [ -f "$GOLDENS_DIR/$b.json" ] || die 12 "no golden record for $b"
    fb=$(python3 -c "import json,sys;d=json.load(open(sys.argv[1]));print(d.get('base',''),d.get('base_sealed_utc',''))" "$FIXTURES_DIR/$v.json") || die 12 "fixture $v is unreadable"
    gb=$(python3 -c "import json,sys;print(json.load(open(sys.argv[1])).get('sealed_utc',''))" "$GOLDENS_DIR/$b.json") || die 12 "golden $b is unreadable"
    [ "$fb" = "$b $gb" ] || die 12 "fixture $v was built from '$fb', but $b is sealed '$gb'"
    log "fixture $v traces to the live $b seal ($gb)"
done

# ---- 2. the rig is free ------------------------------------------------------------------------
# BY NAME, NEVER AN ENUMERATION: qvm-ls fires admin.vm.property.Get at every qube, this one included.
for v in $SUBJECTS; do
    if "$QVM_CHECK" --running "$v" >/dev/null 2>&1; then
        die 11 "$v is RUNNING - a campaign never starts beside a running subject"
    fi
done
log "no subject guest is running"

# ---- 2b. THE RIG CAN ACTUALLY HOST IT ----------------------------------------------------------
# WHY THIS SECTION EXISTS, and it is the whole reason the owner asked for it. Campaign 40134888669
# ABORTED 11 minutes in, on its FIRST cell, with `log-volume bind FAILED
# reason=no_volume_labelled_DIAG_with_LOGVOL.TAG`. Nothing above would have caught it: the goldens
# verified, the fixtures traced, no subject was running, the package was right and CI was green. The
# preparation was what was wrong, and preparation had no gate at all. Owner 2026-10-25: "all
# preparation and preflight gates should be mecahnized too. goldens and loopbacks availability should
# be mechanically ensured as well" and "also free disk space required for campaign".
# Exit 15 is "the rig cannot host this campaign" - distinct from 11 (busy) and 12 (entry images),
# because the operator's next action is different: free space, restore a tool, clear a claim.
MTOOLS_BINS="${MTOOLS_BINS:-mcopy mdir minfo mformat}"
POOL_NAME="${POOL_NAME:-vm-pool}"
POOL_FLOOR_GB="${POOL_FLOOR_GB:-60}"
# THE RIG'S SAFE THRESHOLD, and it is a REFUSAL here, not a warning. 60 is matrix.sh's per-CELL
# floor - enough to start one cell - and matrix.sh additionally warned below 90 while starting
# anyway, which is how campaign 40134888669 began with 73 GB and was told "tight to finish". Owner
# 2026-10-25: "our safe threshold is 90% thin pool and it is unmet". So a campaign does not start
# below it. (Jev preferred measured-peak-first and rated raise-to-90 at 0.01 - on the evidence it
# had, which was a threshold nobody had measured. This is the rig's owner stating the policy for his
# own pool, which is not the same question, and the measured-peak gate below still applies on top.)
POOL_SAFE_GB="${POOL_SAFE_GB:-90}"
SPACE_RECORD="${SPACE_RECORD:-mgmt/campaign-space.json}"
LOGVOL_DIR="${LOGVOL_DIR:-$HOME/win-iso/logvol}"   # the same default logvol-lib carries
BLOCKCLAIM_LIB="${BLOCKCLAIM_LIB:-mgmt/harness/blockclaim-lib.sh}"
# The pool read is its own external BECAUSE THE SUITE HAS TO DRIVE THE REFUSAL: a check that cannot
# be made to fail is decoration, and qubesadmin cannot be stubbed from a test. Prints GB free, or
# nothing when it cannot tell - and "cannot tell" is a refusal, never an assumption.
POOL_FREE_CMD="${POOL_FREE_CMD:-}"
# The metadata read is its own external for the same reason. Prints "<usage bytes> <size bytes>", or
# nothing when it cannot tell.
POOL_META_CMD="${POOL_META_CMD:-}"

# (a) THE TOOLS THAT READ THE EVIDENCE. mtools lives in ~/bin and is LOST ON EVERY MGMT REBOOT
# (findings: rpm2cpio recovery) - and without it the log volume cannot be read at all, which is the
# one instrument that survives a wedge. A campaign that discovers this in hour three has wasted it.
for _b in $MTOOLS_BINS; do
    command -v "$_b" >/dev/null 2>&1 || die 15 "$_b is not on PATH - mtools is lost on every mgmt reboot and the log volume is unreadable without it (restore with rpm2cpio into ~/bin)"
done
command -v udisksctl >/dev/null 2>&1 || die 15 "udisksctl is not on PATH - images cannot be put on loop devices without it"
log "evidence tools present: $MTOOLS_BINS udisksctl"

# (b) THE LOG VOLUME DIRECTORY AND EVERY EXISTING IMAGE. An image that exists must be a volume this
# harness made: label DIAG + LOGVOL.TAG, read with mtools and no guest. A corrupt or foreign image is
# refused here rather than by a bind nine minutes into a cell.
[ -d "$LOGVOL_DIR" ] || die 15 "no log-volume directory at $LOGVOL_DIR"
[ -w "$LOGVOL_DIR" ] || die 15 "log-volume directory $LOGVOL_DIR is not writable"
_imgs=0; _bad=""
for _v in $SUBJECTS; do
    _img="$LOGVOL_DIR/logs-$_v.img"
    [ -s "$_img" ] || continue          # absent is fine: logvol_create makes it for the cell
    _imgs=$((_imgs+1))
    if ! MTOOLS_SKIP_CHECK=1 mdir -i "$_img" :: 2>/dev/null | grep -qi 'LOGVOL'; then
        _bad="$_bad $_v"
    fi
done
[ -z "$_bad" ] || die 15 "these existing log volumes carry no LOGVOL.TAG and are not volumes this harness made:$_bad (delete them or re-create with logvol_create)"
log "log volumes: $LOGVOL_DIR writable, $_imgs existing image(s), each carrying LOGVOL.TAG"

# (c) NO STALE BLOCK CLAIM. A persistent `assign --required` naming a transient loop number makes a
# guest unstartable with nothing but `internal error: libxenlight failed to create new domain`, and
# the predicate is the BACKING FILE, not the presence of a loop node (blockclaim-lib's own lesson).
# The sweep is the committed code; this only refuses when it cannot leave the guest startable.
if [ -r "$BLOCKCLAIM_LIB" ]; then
    # shellcheck disable=SC1091
    . "$BLOCKCLAIM_LIB"
    _stuck=""
    for _v in $SUBJECTS; do
        "$QVM_CHECK" "$_v" >/dev/null 2>&1 || continue      # a subject that does not exist yet has no claims
        claim_sweep_stale "$_v" >/dev/null 2>&1 || _stuck="$_stuck $_v"
    done
    [ -z "$_stuck" ] || die 15 "stale block claims remain on:$_stuck - these guests cannot be created until they are dropped (mgmt/harness/blockclaim-lib.sh claim_drop_loop)"
    log "no stale block claim on any subject"
else
    die 15 "$BLOCKCLAIM_LIB is missing - stale loop claims cannot be checked, and one makes a guest unstartable"
fi

# (d) FREE SPACE, AND THE FLOOR IS MEASURED OR IT IS NOT CLAIMED. Jev: measured-peak-first 0.91 -
# refusing to assert a number nobody measured. Campaign 40134888669 started with 73 GB and the
# harness only WARNED ("warn below 90 - enough to start, tight to finish"); that 90 was a threshold,
# not an observation. So: always refuse below the committed per-cell floor (matrix.sh refuses there
# anyway, and finding it out at minute 0 is the point), and refuse below a measured campaign PEAK
# only once one exists in $SPACE_RECORD. Until then the campaign-level requirement is UNVERIFIED and
# says so, rather than inventing a bound.
if [ -n "$POOL_FREE_CMD" ]; then
    _free=$($POOL_FREE_CMD 2>/dev/null | tr -dc '0-9')
else
    _free=$(python3 - "$POOL_NAME" <<'PYPOOL' 2>/dev/null
import sys
try:
    import qubesadmin
    p = qubesadmin.Qubes().pools[sys.argv[1]]
    d = p.usage_details
    print(int((int(d['data_size']) - int(d['data_usage'])) / (1024**3)))
except Exception:
    print("")
PYPOOL
)
fi
[ -n "$_free" ] || die 15 "the free space on pool '$POOL_NAME' could not be read - a campaign is not started blind on space"
[ "$_free" -ge "$POOL_FLOOR_GB" ] || die 15 "only ${_free} GB free on $POOL_NAME, the per-cell floor is ${POOL_FLOOR_GB} GB - matrix.sh would refuse the first cell"
[ "$_free" -ge "$POOL_SAFE_GB" ] || die 15 "only ${_free} GB free on $POOL_NAME and the rig's SAFE THRESHOLD is ${POOL_SAFE_GB} GB - reclaim first (mgmt/harness/rig-cleanup.sh lists every leftover subject and removes them with --go); a pool that fills mid-campaign invalidates every cell, not just the one that filled it"
_peak=""
[ -s "$SPACE_RECORD" ] && _peak=$(python3 -c "import json,sys
try:
    d=json.load(open(sys.argv[1]))
    v=d.get('peak_used_gb')
    print(int(v) if v is not None else '')
except Exception: print('')" "$SPACE_RECORD" 2>/dev/null)
# A PEAK OF ZERO IS NOT A MEASUREMENT. An attempt that aborts before any cell draws space leaves
# start_free_gb == min_free_gb and therefore peak_used_gb 0 - which is exactly what attempt
# 1024-2333 left behind. Read as a number that gate passes trivially AND logs "above the MEASURED
# campaign peak of 0 GB", turning an aborted run into a reassurance nobody measured. Zero means the
# record exists but carries no draw, so it is UNVERIFIED, same as no record at all.
[ -z "$_peak" ] || [ "$_peak" -gt 0 ] || _peak=""
if [ -n "$_peak" ]; then
    [ "$_free" -ge "$_peak" ] || die 15 "only ${_free} GB free on $POOL_NAME and a measured campaign peak is ${_peak} GB ($SPACE_RECORD) - this campaign would run out"
    log "space: ${_free} GB free on $POOL_NAME, above the MEASURED campaign peak of ${_peak} GB"
else
    log "space: ${_free} GB free on $POOL_NAME, above the per-cell floor of ${POOL_FLOOR_GB} GB - the campaign-level requirement is UNVERIFIED (no peak recorded in $SPACE_RECORD yet; the matrix records one as it runs)"
fi
# AND THE METADATA, WHICH FREE DATA SPACE SAYS NOTHING ABOUT. lvm creates no thin volume - and every
# qube start creates them - once the pool's free metadata is under min(25%, 4 MiB) of its size,
# however much data space is left. That line is lvm's own rule, so it is a refusal here. How much
# metadata a campaign draws is not recorded anywhere, so no earlier bound is claimed: the level and
# the line are logged and the margin is UNVERIFIED.
if [ -n "$POOL_META_CMD" ]; then
    _meta=$($POOL_META_CMD 2>/dev/null)
else
    _meta=$(python3 - "$POOL_NAME" <<'PYMETA' 2>/dev/null
import sys
try:
    import qubesadmin
    d = qubesadmin.Qubes().pools[sys.argv[1]].usage_details
    print(int(d['metadata_usage']), int(d['metadata_size']))
except Exception:
    print("")
PYMETA
)
fi
read -r _mused _msize _ <<<"$_meta"
[[ "${_mused:-}" =~ ^[0-9]+$ && "${_msize:-}" =~ ^[1-9][0-9]*$ ]] \
    || die 15 "the metadata usage of pool '$POOL_NAME' could not be read - a campaign is not started blind on space"
_mline=$(( _msize - (_msize / 4 < 4194304 ? _msize / 4 : 4194304) ))
_mpct=$(awk -v u="$_mused" -v s="$_msize" 'BEGIN{printf "%.2f", 100*u/s}')
_lpct=$(awk -v u="$_mline" -v s="$_msize" 'BEGIN{printf "%.2f", 100*u/s}')
[ "$_mused" -lt "$_mline" ] || die 15 "pool '$POOL_NAME' metadata is ${_mpct}% of $(( _msize / 1048576 )) MiB, at or above lvm's refusal line of ${_lpct}% - lvm creates no thin volume past it and every qube start needs one; reclaim (mgmt/harness/rig-cleanup.sh lists every leftover subject) or extend the pool's metadata in dom0"
log "metadata: ${_mpct}% of $(( _msize / 1048576 )) MiB on $POOL_NAME, under lvm's refusal line of ${_lpct}% - whether a campaign's draw fits is UNVERIFIED (no campaign records its metadata draw)"

# (e) THE UPDATES PROXY REACHES WINDOWS UPDATE. A netvm-less guest has exactly one route to Windows
# Update - qubes.UpdatesProxy, a symlink to 127.0.0.1:8082 in THIS qube - and nothing restarts it.
# It was found dead on 2026-09-20 having been down for two days with its symlink and config still in
# place, which is the state in which every update pass fails on network and every failure reads as a
# guest defect. The check lived in ONE suite (wu-e2e.sh) in full and in another (template-update-
# test.sh) as a listen-only test that passes over a proxy reaching nothing, so a campaign could
# enter with no proof of egress at all. It is one primitive now and the campaign asserts it here,
# before any cell runs, so every suite inherits it instead of each one owning a copy.
#
# SOURCED HERE AND NOT RELIED ON FROM ABOVE: this file's existing `. mgmt/harness/primitives.sh` is
# inside the --probe-primitives branch, so on the normal path the primitive is not defined and this
# call would have been a 127 wearing a network failure's message. primitives.sh defines no `log` or
# `die`, which are this file's own two functions, so sourcing it here collides with nothing.
# shellcheck source=/dev/null
. mgmt/harness/primitives.sh
updates_proxy_ok || die 16 "the updates proxy cannot carry this campaign (updates_proxy_ok rc=$?, last http=${UPDATES_PROXY_HTTP:-no answer}) - every update cell would fail on network and the failures would read as guest defects"

# ---- 3. ONE PRODUCT, and the fix is IN the package ---------------------------------------------
con=$("$GH_BIN" run view "$PKG" --json conclusion -q .conclusion 2>/dev/null)
[ "$con" = success ] || die 13 "release-package $PKG concluded '${con:-<unreadable>}'"
PKGSHA=$("$GH_BIN" run view "$PKG" --json headSha -q .headSha 2>/dev/null)
[ -n "$PKGSHA" ] || die 13 "could not read the commit behind package $PKG"
git merge-base --is-ancestor "$PKGSHA" HEAD 2>/dev/null || die 13 "${PKGSHA:0:8} is not an ancestor of HEAD"
# THE CHECKOUT MUST BE THE COMMIT IT NAMES, SUBMODULES INCLUDED. The harness and the recorders read files from this
# tree; on 2026-12-12 agent/ sat at 4.3.49's commit under a 4.3.50 HEAD and the acceptance record said 4.3.49.
# `git submodule status` marks a checked-out commit that differs from the gitlink with +, an uninitialised one with -,
# a conflict with U.
_subs=$(git submodule status 2>&1) || die 13 "git submodule status failed: $_subs"
_bad=$(printf '%s\n' "$_subs" | grep -E '^[-+U]')
[ -z "$_bad" ] || die 13 "the checkout's submodules are not the commits HEAD pins - run git submodule update: $(printf '%s' "$_bad" | tr '\n' ' ')"
# shellcheck disable=SC2086
drift=$(git diff --name-only "$PKGSHA"..HEAD -- $PRODUCT_PATHS 2>/dev/null)
[ -z "$drift" ] || die 13 "the product changed since the package was built: $(printf '%s' "$drift" | tr '\n' ' ')"
for _fm in $FIX_MARKERS; do
    _ff=${_fm%%:*}; _mk=${_fm#*:}
    # NOT grep. This shell's `grep` can be ugrep, which treats a large .cpp as binary and SKIPS it -
    # so the gate said "8fe8828a does not carry NotifyDeferDrain" about a commit that carries it
    # twice, and `command grep` on the same input said present. A gate whose verdict depends on
    # which grep is installed is not a gate; python3 is already a hard dependency of every check
    # above and reads the stream the same way everywhere.
    git show "$PKGSHA:$_ff" 2>/dev/null \
        | python3 -c 'import sys; sys.exit(0 if sys.argv[1].encode() in sys.stdin.buffer.read() else 1)' "$_mk" \
        || die 13 "${PKGSHA:0:8} does not carry '"'"'$_mk'"'"' in $_ff - wrong package for this campaign"
    log "package carries '$_mk' in $_ff"
done
log "package $PKG built from ${PKGSHA:0:8}, carries every fix under test, no product drift since"

# ---- 4. CI green for THAT commit, from its own runs --------------------------------------------
# ci-state refuses an inherited green for a required gate, so "green" here means a run against this
# very commit - not an ancestor's, which is how a required gate was once satisfied for 15 hours.
waited=0
while :; do
    _ci=$($CI_STATE "$PKGSHA" 2>&1 | tail -1)
    case "$_ci" in
        "CI 0"*) log "CI green for ${PKGSHA:0:8}"; break ;;
        "CI 2"*)
            [ "$waited" -lt "$CI_WAIT_SECONDS" ] || die 14 "CI has not finished for ${PKGSHA:0:8} after ${waited}s"
            log "CI still running for ${PKGSHA:0:8} - waiting"
            sleep "$CI_POLL_SECONDS"; waited=$((waited + CI_POLL_SECONDS)) ;;
        *) die 14 "CI is not green for ${PKGSHA:0:8}: $_ci" ;;
    esac
done

# ---- 5. THE SWEEP ALREADY KNOWS EVERY LOG LINE THIS PACKAGE ADDS -------------------------------
# Owner, 2026-11-07: "on ANY change, update the sweep data so the sweep is going to pass. wasting a
# run on discovery that it would not is extremely stupid. So do xerj plus jev on this wired as part
# of preflight. How many times you failed to pre-account new lines?" EIGHT recorded occasions, listed
# in tools/sweep-preaccount.py's header, every one the same shape: our own change emits a line,
# nothing tells the baseline, and a run is spent discovering it - once as 13 unclassified signatures
# that failed a cell, once as a declaration orphaned by a level change that then failed three cells.
# The sweep's own `baseline-init` learns signatures FROM a run, which is discovery by construction
# and cannot help before that run exists. This asks the question statically, off the diff.
#
# THE AGENT IS A SUBMODULE AND NEEDS ITS OWN RANGE. A diff taken in the parent shows the gitlink and
# not one line of the tree that writes most of these lines - found while validating the checker, by
# running it and getting a reassuring zero. The agent sha is DERIVED from the stamped parent commit
# (`<sha>:agent`), so the two ranges can never disagree about which product version is meant.
PREACCOUNT="${PREACCOUNT:-python3 tools/sweep-preaccount.py}"
SWEEP_BASELINE="${SWEEP_BASELINE:-mgmt/harness/log-sweep-baseline.json}"
_pa_base=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("preaccounted_at") or "")' \
           "$SWEEP_BASELINE" 2>/dev/null)
[ -n "$_pa_base" ] || die 13 "$SWEEP_BASELINE carries no preaccounted_at, so nothing can say which product version it accounts for - stamp it: tools/sweep-preaccount.py record --baseline $SWEEP_BASELINE --at <sha>"
$PREACCOUNT check --baseline "$SWEEP_BASELINE" --since "$_pa_base" --head "$PKGSHA" \
    || die 13 "the sweep has not been told about every log line this package adds (parent tree) - the lines are named above"
# `git rev-parse <sha>:agent` PRINTS THE UNRESOLVED STRING ON STDOUT and exits 128, so a -n test on
# what it printed is not a resolution test - it passes happily with git's own error text sitting in
# the variable as the "sha". Found by this file's suite: the clear case stayed GREEN against a
# baseline stamped 000...0, which resolves to nothing. --verify --quiet prints nothing and exits 1.
_pa_abase=$(git rev-parse --verify --quiet "$_pa_base:agent")
_pa_ahead=$(git rev-parse --verify --quiet "$PKGSHA:agent")
{ [ -n "$_pa_abase" ] && [ -n "$_pa_ahead" ]; } \
    || die 13 "could not resolve the agent submodule sha at ${_pa_base:0:8} or ${PKGSHA:0:8} - the tree that writes most of our log lines cannot be checked, and an unchecked tree is not a clean one"
$PREACCOUNT check --baseline "$SWEEP_BASELINE" --since "$_pa_abase" --head "$_pa_ahead" \
            --repo agent --path-prefix agent/ \
    || die 13 "the sweep has not been told about every log line this package adds (agent submodule) - the lines are named above"
# CORE-AGENT IS THE OTHER SUBMODULE AND WAS NOT CHECKED AT ALL UNTIL 2026-11-07. Two legs covered
# the parent and agent/, and neither can see inside it: c766a4f degraded two qrexec-wrapper lines to
# Info and both legs reported a clean zero. Derived from the stamped parent commit exactly as the
# agent leg is, so the three ranges can never disagree about which product version is meant.
_pa_cbase=$(git rev-parse --verify --quiet "$_pa_base:core-agent")
_pa_chead=$(git rev-parse --verify --quiet "$PKGSHA:core-agent")
{ [ -n "$_pa_cbase" ] && [ -n "$_pa_chead" ]; } \
    || die 13 "could not resolve the core-agent submodule sha at ${_pa_base:0:8} or ${PKGSHA:0:8} - an unchecked tree is not a clean one"
$PREACCOUNT check --baseline "$SWEEP_BASELINE" --since "$_pa_cbase" --head "$_pa_chead" \
            --repo core-agent --path-prefix core-agent/ \
    || die 13 "the sweep has not been told about every log line this package adds (core-agent submodule) - the lines are named above"
log "every log line this package adds is accounted for in $SWEEP_BASELINE"

log "PREFLIGHT CLEAR: package $PKG, commit ${PKGSHA:0:8}"
exit 0
