#!/bin/bash
# build-tiny11sc.sh - "tiny11 serviceable core": a stripped Windows 11 install ISO, built on Linux
# from the stock Microsoft ISO, that
#   (a) is updated by our dom0-driven updater like any other Windows qube, and
#   (b) can add back from the command line everything it removed (C:\Windows\tiny11sc\tiny11sc.cmd).
#
# Usage: build-tiny11sc.sh <stock-win11.iso> [out.iso]
#        build-tiny11sc.sh <setup-tree-dir> <out.iso>   the unpacked install media, sources/install.wim OR
#                                                       sources/install.esd inside (qwt-ng's fetch.sh: the Media Creation
#                                                       Tool catalog's ESD). The tree is used IN PLACE and consumed:
#                                                       the source image is deleted right after the edition is
#                                                       exported; ~12 GiB from an empty disk for the catalog ESD.
#   EDITION="Windows 11 Pro"   the image to keep (its name stays exact: answer files select by it)
#   WORK=<dir>                 scratch (default: next to the output); needs ~3x the source ISO
#   KEEP_WORK=1                keep the scratch tree
#   FLAVOR=sc|core             sc (default): everything below. core (owner 2026-12-12: «minimal core», «non-updateable
#                              and should be marked as such»): sc PLUS the component store cut offline to what keeps the
#                              installed OS running, and Windows Update off (reg/install-SYSTEM-core.reg). A core image
#                              can never take an update or add a component back, so it carries no add-back tool; qwt-ng
#                              marks the qube skip-update and installs QWT /noupdates.
#   DEFENDER=drop|keep         drop (default, owner 2026-11-21): Defender's services are disabled in the image
#                              before first boot (reg/install-*-defender.reg), its tasks and default definitions
#                              go at install. keep (owner 2026-12-11, "both"): Defender stays as Windows ships it;
#                              QWT's install.cmd /nodefender can switch it off later.
# Needs: 7z (ISO input only), wimlib-imagex, hivexregedit + hivexget (hivex), xorriso. No root, no Windows.
#
# HOW THIS DIFFERS FROM tiny11maker / tiny11Coremaker, and why. Core cuts WinSxS and Windows
# Update out of the image, so it can neither take an update nor add a component back. Here the
# offline step touches ONLY what the servicing stack does not own:
#   - one edition, so the ISO carries no other SKU;
#   - Edge, EdgeCore, the Evergreen WebView2 runtime and EdgeUpdate - not CBS components, and
#     one 870 MB payload hard-linked three times, so it is all of them or nothing (measured on
#     26300.9457); the inbox CBS WebView package is left alone;
#   - NOT Windows\System32\Recovery\Winre.wim: it is not a component and WinRE is useless in a qube, but
#     the 24H2 Setup extracts it from the install image to build its SafeOS, and without it fails at
#     "Windows 11 installation has failed" (measured 2026-12-12, setuperr.log: "Cannot extract file
#     \Windows\System32\Recovery\winre.wim from D:\Sources\Install.swm. Error 0x80070003"). strip.ps1
#     deletes it from the installed system instead;
#   - registry: Defender, Smart App Control, telemetry services and Edge's updater off; consumer
#     content, Copilot, Recall, widgets, OneDrive-at-logon off; Setup's TPM/SecureBoot checks off;
#   - SetupComplete.cmd + strip.ps1 + restore.ps1 into the image.
# Everything that IS a component - Features on Demand, optional features, provisioned apps - is
# removed at install time by strip.ps1 through DISM on the running OS (SetupComplete, as SYSTEM,
# before the first logon), and recorded in C:\Windows\tiny11sc\removed.json for restore.ps1.
# Nothing ever deletes a file that WinSxS owns, which is exactly what makes core unserviceable.
set -Eeuo pipefail

SRC="${1:?usage: $0 <stock-win11.iso> [out.iso]}"
HERE="$(cd "$(dirname "$0")" && pwd)"
EDITION="${EDITION:-Windows 11 Pro}"
DEFENDER="${DEFENDER:-drop}"
FLAVOR="${FLAVOR:-sc}"
case "$FLAVOR" in sc|core) ;; *) echo "FLAVOR must be sc or core, not '$FLAVOR'" >&2; exit 1 ;; esac
case "$DEFENDER" in drop|keep) ;; *) echo "DEFENDER must be drop or keep, not '$DEFENDER'" >&2; exit 1 ;; esac
# The registry files merged into the install image; Defender's halves only when it is dropped.
SYS_REGS=("$HERE/reg/install-SYSTEM.reg"); SW_REGS=("$HERE/reg/install-SOFTWARE.reg")
if [ "$DEFENDER" = drop ]; then SYS_REGS+=("$HERE/reg/install-SYSTEM-defender.reg"); SW_REGS+=("$HERE/reg/install-SOFTWARE-defender.reg"); fi
[ "$FLAVOR" = sc ] || SYS_REGS+=("$HERE/reg/install-SYSTEM-core.reg")
TREE_MODE=0; [ -d "$SRC" ] && TREE_MODE=1
TOOLS="wimlib-imagex hivexregedit hivexget xorriso sha256sum"; [ "$TREE_MODE" = 1 ] || TOOLS="7z $TOOLS"
for t in $TOOLS; do
    command -v "$t" >/dev/null || { echo "need $t (Debian/Ubuntu: p7zip-full wimtools libhivex-bin libwin-hivex-perl xorriso; Fedora: p7zip-plugins wimlib-utils hivex perl-hivex xorriso)" >&2; exit 1; }
done
[ -f "$SRC" ] || [ "$TREE_MODE" = 1 ] || { echo "no such ISO or directory: $SRC" >&2; exit 1; }
[ "$TREE_MODE" = 0 ] || [ -n "${2:-}" ] || { echo "a setup tree needs an explicit out.iso" >&2; exit 1; }

# Output name carries the build number read from the image, e.g. Tiny11SC_26300.9457_English_x64.iso.
OUT="${2:-}"
WORK="${WORK:-$(dirname "${OUT:-$SRC}")/.tiny11sc-work}"
log() { printf '%s %s\n' "$(date -u +%H:%M:%S)" "$*"; }

if [ "$TREE_MODE" = 1 ]; then
    # In place: the tree and the source are ALREADY on this filesystem, so this covers only what the build adds
    # after this line. Measured 2026-12-12 (catalog ESD 4.68 GB = 4.36 GiB, 26100.4349, sc with Winre.wim kept,
    # through qwt-ng/fetch.sh with its copy-out on the same disk): 8.49 GiB free here, 1.88 GiB at the minimum =
    # 6.6 GiB added, 1.52x the source (core: 5.3 GiB, 1.21x). 5.32 GiB were already used before this line (download +
    # tree; measured on the core run: 14283936 kB free at launch, 8704800 kB here), so
    # 1.65x here (7.2 GiB) plus that is what qwt-ng's media_room asks for up front (13 GiB) - keep the two in step.
    src_bytes=0; for f in "$SRC"/sources/install.wim "$SRC"/sources/install.esd; do [ -f "$f" ] && src_bytes=$(stat -c%s "$f"); done
    need_kb=$(( src_bytes / 1024 * 33 / 20 ))
else
    src_bytes=$(stat -c%s "$SRC"); need_kb=$(( src_bytes / 1024 * 3 ))
fi
free_kb=$(df -Pk "$(dirname "$WORK")" | awk 'NR==2{print $4}')
[ "$free_kb" -ge "$need_kb" ] || { echo "NOT ENOUGH DISK: need ~$(( need_kb / 1048576 )) GiB free at $(dirname "$WORK"), have $(( free_kb / 1048576 )) GiB" >&2; exit 1; }

rm -rf "$WORK"; mkdir -p "$WORK"/{hives,boothive,stage}
cleanup() { [ "${KEEP_WORK:-0}" = 1 ] || rm -rf "$WORK"; }
trap cleanup EXIT
# errexit stops the build at the first failing command; say which, or a failure inside a $( ) leaves no line at all.
trap 'echo "build-tiny11sc: FAILED at line $LINENO: $BASH_COMMAND" >&2' ERR

if [ "$TREE_MODE" = 1 ]; then
    ISO="$SRC"; log "setup tree $SRC (used in place)"
    # Not `ls a b | head`: ls exits 2 for the one that is absent, and errexit + pipefail end the build there, silently.
    SRCWIM=""; for f in "$ISO"/sources/install.wim "$ISO"/sources/install.esd; do [ -f "$f" ] && { SRCWIM=$f; break; }; done
    [ -n "$SRCWIM" ] || { echo "no sources/install.wim or install.esd in $SRC" >&2; exit 1; }
    mv "$SRCWIM" "$WORK/src-${SRCWIM##*/}"; SRCWIM="$WORK/src-${SRCWIM##*/}"
else
    ISO="$WORK/iso"; mkdir -p "$ISO"
    log "extracting $(basename "$SRC")"
    7z x -y -o"$ISO" "$SRC" >/dev/null
    SRCWIM="$ISO/sources/install.wim"
    [ -f "$SRCWIM" ] || { echo "no sources/install.wim in the ISO (an install.esd source is not handled)" >&2; exit 1; }
    mv "$SRCWIM" "$WORK/src-install.wim"
    SRCWIM="$WORK/src-install.wim"
fi
chmod -R u+w "$ISO"

# ---- the edition, by exact name -------------------------------------------------------------
# Read the info into files, then parse: `wimlib-imagex info | awk '...; exit'` ends awk early, wimlib-imagex takes
# SIGPIPE on a long (multi-edition ESD) listing, and errexit + pipefail end the build there with no message.
wimlib-imagex info "$SRCWIM" > "$WORK/src-info.txt"
IDX=$(awk -v want="$EDITION" '
    /^Index:/ {i=$2} /^Name:/ {sub(/^Name:[ \t]+/,""); if ($0==want) {print i; exit}}' "$WORK/src-info.txt")
[ -n "$IDX" ] || { echo "no image named '$EDITION' in the install image:" >&2; grep '^Name:' "$WORK/src-info.txt" >&2; exit 1; }
wimlib-imagex info "$SRCWIM" "$IDX" > "$WORK/src-info-idx.txt"
BUILD=$(awk '/^Build:/{b=$2} /^Service Pack Build:/{s=$4} END{print b"."s}' "$WORK/src-info-idx.txt")
LANGTAG=$(awk '/^Default Language:/{print $3; exit}' "$WORK/src-info-idx.txt")
log "edition '$EDITION' is index $IDX, build $BUILD, $LANGTAG"
case "$LANGTAG" in en-US) LNAME=English ;; en-GB) LNAME=EnglishInternational ;; de-DE) LNAME=German ;; *) LNAME="$LANGTAG" ;; esac
OUT="${OUT:-$(dirname "$SRC")/Tiny11SC_${BUILD}_${LNAME}_x64.iso}"

WIM="$WORK/work.wim"
# The source listing first: the WinSxS/servicing comparison below needs it after the source is gone.
wimlib-imagex dir "$SRCWIM" "$IDX" > "$WORK/src.lst"
SRC_SHA=$( [ "$TREE_MODE" = 1 ] && sha256sum "$SRCWIM" | cut -d' ' -f1 || sha256sum "$SRC" | cut -d' ' -f1 )
if [ "${SRCWIM##*.}" = esd ]; then
    # An ESD is LZMS solid, which Setup reads but which cannot be split and is over 4 GiB for Pro: LZX, as below.
    wimlib-imagex export "$SRCWIM" "$IDX" "$WIM" --compress=LZX >/dev/null
else
    wimlib-imagex export "$SRCWIM" "$IDX" "$WIM" >/dev/null   # same compression: a copy, not a recompress
fi
[ "$TREE_MODE" = 0 ] || rm -f "$SRCWIM"

# ---- registry, offline ---------------------------------------------------------------------
log "registry: extracting hives"
wimlib-imagex extract "$WIM" 1 /Windows/System32/config/SYSTEM /Windows/System32/config/SOFTWARE \
    /Users/Default/NTUSER.DAT --dest-dir="$WORK/hives" --no-acls >/dev/null
# Record every service Start value install-SYSTEM.reg is about to change, from the hive itself,
# so restore.ps1 writes back what THIS build shipped and never a guess.
: > "$WORK/stage/services.orig"
for s in $(cat "${SYS_REGS[@]}" | grep -oE 'Services\\[A-Za-z0-9_]+\]' | sed 's/Services\\//; s/\]//' | sort -u); do
    v=$(hivexget "$WORK/hives/SYSTEM" "ControlSet001\\Services\\$s" Start 2>/dev/null || true)
    [ -n "$v" ] || continue
    case "$s" in DiagTrack|dmwappushservice) g=telemetry ;; edgeupdate*) continue ;; *) g=defender ;; esac
    printf '%s %s %s\r\n' "$g" "$s" "$v" >> "$WORK/stage/services.orig"
done
log "recorded original start values: $(wc -l < "$WORK/stage/services.orig") services"
merge() {   # merge <hive> <prefix> <regfile> - hivexregedit exits 0 on success only
    hivexregedit --merge --prefix "$2" "$1" "$3" || { echo "hivexregedit failed on $3" >&2; exit 1; }
}
cp "$WORK/hives/SYSTEM" "$WORK/hives/SYSTEM.orig"
for r in "${SYS_REGS[@]}"; do merge "$WORK/hives/SYSTEM"   'HKEY_LOCAL_MACHINE\SYSTEM'   "$r"; done
for r in "${SW_REGS[@]}";  do merge "$WORK/hives/SOFTWARE" 'HKEY_LOCAL_MACHINE\SOFTWARE' "$r"; done
merge "$WORK/hives/NTUSER.DAT" 'HKEY_CURRENT_USER'           "$HERE/reg/install-DEFAULT.reg"
# Read back, so a merge that "succeeded" without writing is caught here and not at first boot.
chk() { local got; got=$(hivexget "$1" "$2" "$3" 2>/dev/null || true)
        [ "$got" = "$4" ] || { echo "registry check FAILED: $2\\$3 = '$got', want '$4'" >&2; exit 1; }; }
if [ "$DEFENDER" = drop ]; then
    chk "$WORK/hives/SYSTEM"   'ControlSet001\Services\WinDefend' Start '4'
    chk "$WORK/hives/SYSTEM"   'ControlSet001\Services\WdFilter'  Start '4'
else
    # Kept: Defender's start values must be exactly the source image's.
    for s in WinDefend WdFilter WdBoot WdNisSvc SecurityHealthService; do
        a=$(hivexget "$WORK/hives/SYSTEM.orig" "ControlSet001\\Services\\$s" Start 2>/dev/null || echo absent)
        b=$(hivexget "$WORK/hives/SYSTEM" "ControlSet001\\Services\\$s" Start 2>/dev/null || echo absent)
        [ "$a" = "$b" ] || { echo "registry check FAILED: DEFENDER=keep but $s Start '$a' -> '$b'" >&2; exit 1; }
    done
fi
chk "$WORK/hives/SYSTEM"   'ControlSet001\Control\CI\Policy' VerifiedAndReputablePolicyState '0'
chk "$WORK/hives/SOFTWARE" 'Microsoft\Windows\CurrentVersion\OOBE' BypassNRO '1'
chk "$WORK/hives/SOFTWARE" 'Microsoft\Windows\CurrentVersion\ReserveManager' ShippedWithReserves '0'
chk "$WORK/hives/SOFTWARE" 'Policies\Microsoft\Windows\CloudContent' DisableWindowsConsumerFeatures '1'
! hivexget "$WORK/hives/SYSTEM" 'ControlSet001\Services\edgeupdate' >/dev/null 2>&1 || { echo "registry check FAILED: edgeupdate service still present" >&2; exit 1; }
! hivexget "$WORK/hives/NTUSER.DAT" 'Software\Microsoft\Windows\CurrentVersion\Run' OneDriveSetup >/dev/null 2>&1 || { echo "registry check FAILED: OneDriveSetup still runs at logon" >&2; exit 1; }
# Windows Update must be exactly as shipped: the updater drives it, and a self-updating
# StandaloneVM turns Windows' own updating back on (ADR-updater section 17).
# Core: Windows Update off as reg/install-SYSTEM-core.reg says, and nothing else of the update path touched.
for s in wuauserv UsoSvc WaaSMedicSvc BITS DoSvc CryptSvc TrustedInstaller Schedule; do
    a=$(hivexget "$WORK/hives/SYSTEM.orig" "ControlSet001\\Services\\$s" Start 2>/dev/null || echo absent)
    b=$(hivexget "$WORK/hives/SYSTEM" "ControlSet001\\Services\\$s" Start 2>/dev/null || echo absent)
    want=$a
    if [ "$FLAVOR" = core ]; then case $s in wuauserv) want=4 ;; UsoSvc|WaaSMedicSvc) want=absent ;; esac; fi
    [ "$a" != absent ] && [ "$b" = "$want" ] || { echo "registry check FAILED ($FLAVOR): $s Start '$a' -> '$b', want '$want'" >&2; exit 1; }
done
rm -f "$WORK/hives/SYSTEM.orig"

# ---- files, offline: nothing here is owned by WinSxS ----------------------------------------
log "image: deleting Edge/EdgeCore/EdgeWebView/EdgeUpdate, adding tiny11sc ($FLAVOR)"
for f in strip.ps1 restore.ps1; do cp "$HERE/guest/$f" "$WORK/stage/$f"; done
# cmd.exe wants CRLF; the repo stores LF.
for f in SetupComplete.cmd tiny11sc.cmd; do sed 's/\r*$/\r/' "$HERE/guest/$f" > "$WORK/stage/$f"; done
# The add-back tool restores from the component store; core keeps none to restore from.
ADDBACK=(/Windows/tiny11sc/restore.ps1 /Windows/tiny11sc/tiny11sc.cmd)
[ "$FLAVOR" = sc ] || ADDBACK=()
{
    echo "tiny11sc built $(date -u +%Y-%m-%dT%H:%M:%SZ) from $(basename "$SRC") (sha256 $SRC_SHA)"
    echo "edition: $EDITION, build $BUILD"
    echo "flavor: $FLAVOR"
    # strip.ps1 reads this line: with keep it leaves Defender's tasks and default definitions alone.
    echo "defender: $DEFENDER"
    echo "repo: $(git -C "$HERE" rev-parse --short HEAD 2>/dev/null || echo unknown)"
} | sed 's/$/\r/' > "$WORK/stage/BUILD.txt"
cat > "$WORK/update.cmds" <<EOF
delete --force --recursive '/Program Files (x86)/Microsoft/Edge'
delete --force --recursive '/Program Files (x86)/Microsoft/EdgeCore'
delete --force --recursive '/Program Files (x86)/Microsoft/EdgeWebView'
delete --force --recursive '/Program Files (x86)/Microsoft/EdgeUpdate'
add '$WORK/hives/SYSTEM' '/Windows/System32/config/SYSTEM'
add '$WORK/hives/SOFTWARE' '/Windows/System32/config/SOFTWARE'
add '$WORK/hives/NTUSER.DAT' '/Users/Default/NTUSER.DAT'
add '$WORK/stage/SetupComplete.cmd' '/Windows/Setup/Scripts/SetupComplete.cmd'
add '$WORK/stage/strip.ps1' '/Windows/tiny11sc/strip.ps1'
add '$WORK/stage/restore.ps1' '/Windows/tiny11sc/restore.ps1'
add '$WORK/stage/tiny11sc.cmd' '/Windows/tiny11sc/tiny11sc.cmd'
add '$WORK/stage/services.orig' '/Windows/tiny11sc/services.orig'
add '$WORK/stage/BUILD.txt' '/Windows/tiny11sc/BUILD.txt'
EOF
if [ "$FLAVOR" = core ]; then
    grep -vF -e "/Windows/tiny11sc/restore.ps1'" -e "/Windows/tiny11sc/tiny11sc.cmd'" "$WORK/update.cmds" > "$WORK/update.tmp"
    mv "$WORK/update.tmp" "$WORK/update.cmds"
    # The component store cut. A payload directory under WinSxS whose files the installed OS uses is hard-linked
    # into System32 and the rest, and a WIM stores a stream once whatever names it, so deleting the WinSxS name
    # loses nothing the running OS reads; what goes is the payload ONLY the store holds - superseded and staged
    # components, the repair source. Kept: every entry that is not a component directory (Manifests, Catalogs,
    # FileMaps, Fusion, InstallTemp ...), the servicing stack, and every Win32 side-by-side assembly (public key
    # 6595b64144ccf1df or 1fc8b3b9a1e18e3b: common controls 6, GDI+, the VC80/VC90 runtimes - they live ONLY in
    # WinSxS). Which components a running core needs was taken as a FACT from tiny11 core's published keep-list.
    awk -F/ -v q="'" 'NF==4 && $2=="Windows" && $3=="WinSxS" && $4 ~ /^(amd64|x86|wow64|msil|arm64)_/ {
        n=tolower($4)
        if (n ~ /_(6595b64144ccf1df|1fc8b3b9a1e18e3b)_/) next
        if (n ~ /^[a-z0-9]+_microsoft-windows-(servicingstack|s\.\.[a-z-]*stack)/ || n ~ /servicing-stack_/) next
        print "delete --force --recursive " q "/Windows/WinSxS/" $4 q }' "$WORK/src.lst" > "$WORK/winsxs-cut.cmds"
    cut=$(wc -l < "$WORK/winsxs-cut.cmds")
    [ "$cut" -gt 1000 ] || { echo "core: only $cut component directories to cut - the source listing is not what it should be" >&2; exit 1; }
    log "core: cutting $cut component payload directories out of WinSxS"
    cat "$WORK/winsxs-cut.cmds" >> "$WORK/update.cmds"
fi
wimlib-imagex update "$WIM" 1 < "$WORK/update.cmds" >/dev/null
wimlib-imagex info "$WIM" 1 --image-property DISPLAYDESCRIPTION="$EDITION, $([ "$FLAVOR" = sc ] && echo "tiny11 serviceable core (tiny11sc)" || echo "tiny11 minimal core, NOT updatable (tiny11sc core)") $BUILD" >/dev/null

# LZX, NOT LZMS/solid. Measured 2026-11-21 on 26300.9457: Pro alone is 4.68 GB even solid, over
# ISO9660's 4 GiB file limit; a solid WIM cannot be split, and the rig's xorriso writes no UDF.
# So the layout build-unattended-iso.sh already proved on the rig: LZX, split into .swm, which
# Setup reads natively and still selects by image name. The export drops the deleted payload.
log "image: writing the final WIM"
FINAL="$WORK/final.wim"
wimlib-imagex export "$WIM" 1 "$FINAL" >/dev/null
rm -f "$WIM"

# ---- read the result back -------------------------------------------------------------------
log "image: verifying the result"
wimlib-imagex dir "$FINAL" 1 > "$WORK/final.lst"
for p in '/Program Files (x86)/Microsoft/Edge' '/Program Files (x86)/Microsoft/EdgeCore' \
         '/Program Files (x86)/Microsoft/EdgeWebView' '/Program Files (x86)/Microsoft/EdgeUpdate'; do
    ! grep -qxF "$p" "$WORK/final.lst" || { echo "check FAILED: $p is still in the image" >&2; exit 1; }
done
for p in /Windows/Setup/Scripts/SetupComplete.cmd /Windows/tiny11sc/strip.ps1 "${ADDBACK[@]}" /Windows/tiny11sc/services.orig \
         /Windows/System32/Recovery/Winre.wim \
         /Windows/System32/wuaueng.dll /Windows/System32/wuapi.dll /Windows/System32/Dism.exe /Windows/System32/expand.exe \
         /Windows/System32/WindowsPowerShell/v1.0/powershell.exe /Windows/Microsoft.NET/Framework64/v4.0.30319/csc.exe; do
    grep -qixF "$p" "$WORK/final.lst" || { echo "check FAILED: $p missing from the image" >&2; exit 1; }
done
if [ "$FLAVOR" = core ]; then   # the cut happened, and what it keeps is there
    for p in /Windows/tiny11sc/restore.ps1 /Windows/tiny11sc/tiny11sc.cmd; do
        ! grep -qixF "$p" "$WORK/final.lst" || { echo "check FAILED (core): $p is in the image" >&2; exit 1; }
    done
    for d in Manifests Catalogs FileMaps; do
        grep -qixF "/Windows/WinSxS/$d" "$WORK/final.lst" || { echo "check FAILED (core): WinSxS/$d missing" >&2; exit 1; }
    done
    grep -qiE '^/Windows/WinSxS/amd64_microsoft-windows-servicingstack_[^/]*$' "$WORK/final.lst" \
        || { echo "check FAILED (core): no servicing stack in WinSxS" >&2; exit 1; }
    grep -qiE '^/Windows/WinSxS/amd64_microsoft\.windows\.common-controls_6595b64144ccf1df_6\.[^/]*$' "$WORK/final.lst" \
        || { echo "check FAILED (core): no common controls 6 in WinSxS" >&2; exit 1; }
    # A count, not a search for leftovers: `delete --force` ignores a path it does not find, and an empty
    # pattern list finds nothing either way. The top level must have lost exactly the directories cut.
    top() { awk -F/ 'NF==4 && $2=="Windows" && $3=="WinSxS"' "$1" | wc -l; }
    t0=$(top "$WORK/src.lst"); t1=$(top "$WORK/final.lst")
    [ "$t1" -eq $(( t0 - cut )) ] || { echo "check FAILED (core): WinSxS has $t1 entries, want $t0 - $cut" >&2; exit 1; }
    log "  core: WinSxS $t0 -> $t1 entries; servicing stack, store metadata and side-by-side assemblies kept"
fi
# The component store is the shipped one: the same entry list under WinSxS (sc only) and servicing.
for d in /Windows/WinSxS/ /Windows/servicing/; do
    [ "$FLAVOR" = core ] && [ "$d" = /Windows/WinSxS/ ] && continue
    a=$(grep -c "^${d}" "$WORK/src.lst"); b=$(grep -c "^${d}" "$WORK/final.lst")
    cmp -s <(grep "^${d}" "$WORK/src.lst") <(grep "^${d}" "$WORK/final.lst") \
        || { echo "check FAILED: $d differs from the source image ($a -> $b entries)" >&2; exit 1; }
    log "  $d unchanged ($b entries)"
done
rm -f "$SRCWIM"   # gone already in tree mode

WSZ=$(stat -c%s "$FINAL")
if [ "$WSZ" -lt 4294967296 ]; then
    mv "$FINAL" "$ISO/sources/install.wim"
else
    wimlib-imagex split "$FINAL" "$ISO/sources/install.swm" 3500 >/dev/null 2>"$WORK/split.log" \
        || { cat "$WORK/split.log" >&2; exit 1; }
    # verify's stderr is only "no integrity information" warnings when it passes; kept for a failure.
    wimlib-imagex verify "$ISO/sources/install.swm" --ref="$ISO/sources/install*.swm" >/dev/null 2>"$WORK/verify.log" \
        || { cat "$WORK/verify.log" >&2; exit 1; }
    rm -f "$FINAL"
fi
log "install image: $(( WSZ / 1048576 )) MiB as $(cd "$ISO/sources" && ls install* | tr '\n' ' ')"

# ---- boot.wim: Setup (index 2) takes Qubes HVMs without a TPM or Secure Boot ----------------
log "boot.wim: LabConfig bypass in Setup's SYSTEM hive"
wimlib-imagex extract "$ISO/sources/boot.wim" 2 /Windows/System32/config/SYSTEM --dest-dir="$WORK/boothive" --no-acls >/dev/null
merge "$WORK/boothive/SYSTEM" 'HKEY_LOCAL_MACHINE\SYSTEM' "$HERE/reg/boot-SYSTEM.reg"
chk "$WORK/boothive/SYSTEM" 'Setup\LabConfig' BypassTPMCheck '1'
echo "add '$WORK/boothive/SYSTEM' '/Windows/System32/config/SYSTEM'" | wimlib-imagex update "$ISO/sources/boot.wim" 2 --rebuild >/dev/null

# ---- the ISO: the layout build-unattended-iso.sh proved on the rig --------------------------
# strict ISO9660 (uppercase PVD names - CDBOOT finds BOOTMGR there) + Joliet long names (Setup
# reads that tree), El Torito BIOS + UEFI, -d for extensionless names. Read that script's NOTE.
log "writing $OUT"
VOL="TINY11SC_${BUILD%%.*}"
xorriso -as mkisofs -iso-level 3 -J -joliet-long -D -N -d \
    -V "$VOL" \
    -b boot/etfsboot.com -no-emul-boot -boot-load-size 8 \
    -eltorito-alt-boot -e efi/microsoft/boot/efisys.bin -no-emul-boot \
    -o "$OUT" "$ISO" 2>"$WORK/xorriso.log" || { cat "$WORK/xorriso.log" >&2; exit 1; }
DELTA="${OUT%.iso}.vendor-delta.txt"
{
    echo "media: $(basename "$OUT")   sha256 $(sha256sum "$OUT" | cut -d' ' -f1)"
    echo "built from: $(basename "$SRC")   sha256 $SRC_SHA"
    echo "edition kept: $EDITION (source index $IDX), build $BUILD; repo $(git -C "$HERE" rev-parse --short HEAD 2>/dev/null || echo unknown)"
    echo
    echo "install image: one edition (LZX, split into .swm when over 4 GiB). Inside it:"
    sed -n 's/^delete --force \(--recursive \)\{0,1\}/  DELETED /p' "$WORK/update.cmds"
    echo "  ADDED   /Windows/Setup/Scripts/SetupComplete.cmd, /Windows/tiny11sc/* (strip, restore, services.orig, BUILD.txt)"
    echo "  REGISTRY merged: mgmt/tiny11sc/reg/install-{SYSTEM,SOFTWARE,DEFAULT}.reg"
    if [ "$DEFENDER" = drop ]; then echo "  DEFENDER dropped: mgmt/tiny11sc/reg/install-{SYSTEM,SOFTWARE}-defender.reg merged"
    else echo "  DEFENDER kept as shipped (DEFENDER=keep)"; fi
    echo "boot.wim index 2: mgmt/tiny11sc/reg/boot-SYSTEM.reg (LabConfig)"
    echo "At install time strip.ps1 removes capabilities, features and provisioned apps through DISM;"
    echo "C:\\Windows\\tiny11sc\\removed.json lists them and tiny11sc.cmd adds any back."
} > "$DELTA"
log "done: $OUT ($(( $(stat -c%s "$OUT") / 1048576 )) MiB); delta in $DELTA"
