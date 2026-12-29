#!/bin/bash
# CLASS B DIAGNOSIS: record the guest's kernel module bases EVERY BOOT, so a wedge becomes readable.
#
# THE PROBLEM THIS SOLVES. Class B (findings/issues.md, guest-stability P1) is a Windows MP spin: on
# specimen 2, three vCPUs sat at guest RIP fffff800038bfcfe / fffff800038bfd00 with per-vCPU RSP
# IDENTICAL across three dumps spanning nine minutes, exiting on EXIT_REASON_PAUSE_INSTRUCTION. The
# defect is therefore in Windows kernel code - and we cannot say WHICH code, because:
#   * Xen prints no guest code bytes and no guest stack for an HVM domain, so the dump gives a raw
#     RIP and nothing else;
#   * Windows KASLR randomises the module bases every boot, so an offset resolved against ANOTHER
#     boot's ntoskrnl is meaningless;
#   * and the guest is wedged, so nothing can be run inside it to ask after the fact.
# The information needed to resolve that RIP exists only DURING the boot that later wedges, and
# nobody was recording it. That is the whole reason specimen 2's function is unknown.
#
# So record it up front. This arms a guest so that every boot appends its module table - kernel
# drivers AND user-mode images - and `--snapshot` takes one NOW for the boot still running, which
# is what a user-mode crash needs: our own EXEs may not have loaded when the onstart task fired.
# Originally kernel-only -
# module name, base address, size - to a file on the PERSISTENT volume, before anything can wedge.
# Any later capture then resolves: module + RVA, and the RVA can be matched against that build's
# symbols offline (tools/resolve-guest-rip.py does the arithmetic).
#
# WHY psapi AND NOT WMI. Win32_SystemDriver and driverquery give paths and states but NOT base
# addresses, which is the one field that matters here. EnumDeviceDrivers + GetDeviceDriverBaseNameA
# (psapi) return exactly the base/name pairs for every loaded kernel module, from user mode, and are
# documented API rather than an undocumented NtQuerySystemInformation class.
#
# WHERE IT WRITES, and why not C:. The Q: volume is the guest's PRIVATE volume and PERSISTS across
# the reboots and re-primes that wipe C: on these testbeds; a record of the boot that wedges is
# worthless if it dies with that boot. (Same reason the install-reboot audit writes there.)
#
# THIS IS RIG DIAGNOSTIC ARMING, NOT A PRODUCT CHANGE. It is pushed and scheduled by the harness on
# a testbed guest; nothing here is added to the MSI or to the shipped guest scripts, because users
# do not need it and shipping a diagnostic to make a diagnosis on our own rig would be a behaviour
# change nobody asked for.
#
# Usage:  VM=win10-xyz mgmt/harness/arm-module-bases.sh          # arm it (idempotent)
#         VM=win10-xyz mgmt/harness/arm-module-bases.sh --dump   # pull what has been recorded
set -uo pipefail
cd "$(git rev-parse --show-toplevel)" || exit 2

VM="${VM:?set VM}"
MODE="${1:-arm}"
OUT="${OUT:-/home/user/rel/modbases-$(date -u +%Y%m%dT%H%M%SZ)}"
mkdir -p "$OUT"
# EVERY LINE DECLARES A LEVEL, and the failures declare it EXPLICITLY. This emitted no severity at
# all, so sweep-gate could not judge one line of it: 40 of the 141 undeclared lines that made the
# gate refuse the whole campaign (run 38994277148) came from here, through summary.log and through
# matrix's capture of this script's stdout.
#
# A DEFAULT OF [INFO] ALONE WOULD HAVE BEEN A SILENCER (Jev 0.74). This script reports its own
# failures as bare text - "VOID: $VM is not answering qrexec", "FAIL: could not land the recorder",
# "FAIL: the recorder wrote NOTHING on this boot" - and a blanket default would have handed the
# error gate eight real failure lines marked informational. So the prefixes are read here and the
# level follows the line.
#
# W, NOT E: matrix.sh:1163 checks this script's exit code, records "NOT armed", and deliberately
# grades nothing on it ("records evidence, grades nothing"). W still surfaces in sweep-gate - which
# is the point, because losing the recorder silently is what left an earlier specimen unresolvable -
# while matching that recorded decision. Jev: WARNING 0.70 over ERROR 0.17 and INFO 0.13.
say(){ case "$*" in
         "[ERROR]"*|"[WARN]"*|"[WARNING]"*|"[INFO]"*|"[DEBUG]"*) _m="$*" ;;
         FAIL:*|VOID:*|"NOTHING RECORDED"*) _m="[WARN] $*" ;;
         *) _m="[INFO] $*" ;;
       esac
       echo "[$(date -u +%H:%M:%S)] $_m" | tee -a "$OUT/summary.log"; }

source mgmt/harness/vmlock.sh
vm_lock "$VM"
trap 'vm_unlock "$VM"' EXIT
source mgmt/harness/e2e-wait.sh
w_alive "$VM" || { say "VOID: $VM is not answering qrexec"; exit 2; }

INC="${QTEST_INCOMING:-C:\\Users\\user\\Documents\\QubesIncoming\\$(hostname)}"

if [ "$MODE" = --dump ]; then
  # Pull the record. Printed as-is; resolution is done here, not in the guest.
  gq(){ QTEST_VM=$VM timeout -k 5 "${2:-180}" ./tools/qtest run "$1" 2>/dev/null | tr -d '\r'; }
  gq 'cmd /c type "Q:\Qubes Logs\module-bases.txt" 2>nul || type "C:\module-bases.txt" 2>nul' 300 > "$OUT/module-bases.txt"
  n=$(grep -ac 'MODBASE' "$OUT/module-bases.txt" 2>/dev/null || echo 0)
  say "pulled $n module records -> $OUT/module-bases.txt"
  [ "$n" = 0 ] && { say "NOTHING RECORDED. Either the guest was never armed, or it has not rebooted"
                    say "since arming. Missing data fails: do not resolve a RIP against this file."; exit 1; }
  say "resolve a captured RIP with:  tools/resolve-guest-rip.py $OUT/module-bases.txt 0xfffff800038bfcfe"
  exit 0
fi

cat > "$OUT/record-module-bases.ps1" <<'PS1'
# Append this boot's module table - KERNEL drivers and USER-MODE images - to the persistent
# volume. Runs as SYSTEM at boot.
$ErrorActionPreference = 'SilentlyContinue'
Add-Type -Language CSharp @'
using System; using System.Text; using System.Runtime.InteropServices;
public static class Drv {
  [DllImport("psapi.dll", SetLastError=true)]
  public static extern bool EnumDeviceDrivers(IntPtr[] image, uint cb, out uint needed);
  [DllImport("psapi.dll", SetLastError=true, CharSet=CharSet.Ansi)]
  public static extern int GetDeviceDriverBaseNameA(IntPtr image, StringBuilder name, int size);
}
'@
# Two-call pattern: ask for the size, then fill. A fixed-size guess would silently TRUNCATE the
# table, and a truncated table is worse than none - it would resolve a RIP to the wrong module.
[uint32]$need = 0
[void][Drv]::EnumDeviceDrivers(@(), 0, [ref]$need)
$count = [int]($need / [IntPtr]::Size)
if ($count -le 0) { return }
$arr = New-Object IntPtr[] $count
if (-not [Drv]::EnumDeviceDrivers($arr, $need, [ref]$need)) { return }

$dir = 'Q:\Qubes Logs'
if (-not (Test-Path $dir)) { $dir = $env:SystemDrive + '\' }
$path = Join-Path $dir 'module-bases.txt'

$boot = (Get-CimInstance Win32_OperatingSystem).LastBootUpTime.ToUniversalTime().ToString('o')
$lines = New-Object System.Collections.Generic.List[string]
foreach ($p in $arr) {
  $sb = New-Object System.Text.StringBuilder 260
  if ([Drv]::GetDeviceDriverBaseNameA($p, $sb, $sb.Capacity) -gt 0) {
    $lines.Add(("MODBASE boot={0} base=0x{1} name={2}" -f $boot, $p.ToString('x16'), $sb.ToString()))
  }
}

# USER-MODE BASES TOO. EnumDeviceDrivers answers for the KERNEL ONLY, so every base above is
# 0xfffff..., and on 2026-10-14 that left the thing we most needed to name unnameable: qrexec-agent
# took an access violation at 0x00007FFFF52E54A8 - a user-mode address - and 330 recorded bases
# could not resolve it (findings QREXECAGENTAV). A recorder blind to the half of the address space
# our own services run in is not a RIP recorder.
#
# WHY A BOOT SNAPSHOT IS ENOUGH FOR A LATER CRASH: Windows randomises a shared image's load address
# once per BOOT, not per process, so ntdll, kernelbase and our own EXEs sit at the same base in
# every process of this boot - including ones started afterwards, such as the qrexec-wrapper spawned
# per call. Deduplicating on (name, base) therefore collapses the DLLs every process shares into one
# record each, and the table stays small without losing anything.
#
# THESE RECORDS CARRY size=, which the kernel ones cannot: containment can be PROVEN for them
# instead of assumed from "the highest base below the RIP". Kernel lines keep their exact old
# format, byte for byte, so every existing reader and every archived file still parses.
$seen = New-Object 'System.Collections.Generic.HashSet[string]'
$umode = 0; $uskip = 0; $utrunc = 0
$UCAP = 6000
foreach ($proc in Get-Process) {
  $mods = $null
  # A 32-bit process read from 64-bit PowerShell, and any protected process, throws here. That is
  # expected and counted - never silently dropped, because a module we could not read is a module
  # whose RIPs will not resolve.
  try { $mods = $proc.Modules } catch { $uskip++; continue }
  if ($null -eq $mods) { $uskip++; continue }
  foreach ($m in $mods) {
    if ($lines.Count -ge ($count + $UCAP)) { $utrunc++; continue }
    $b = $m.BaseAddress.ToString('x16')
    if (-not $seen.Add(($m.ModuleName + '|' + $b))) { continue }
    $lines.Add(("MODBASE boot={0} base=0x{1} size=0x{2} space=user name={3}" -f `
                $boot, $b, ([int]$m.ModuleMemorySize).ToString('x'), $m.ModuleName))
    $umode++
  }
}
# A TRUNCATED TABLE IS WORSE THAN NONE - it resolves a RIP to the wrong module - so saying so is
# part of the record, exactly as the kernel two-call pattern above refuses to guess a size.
if ($utrunc -gt 0) {
  $lines.Add("=== MODBASE-TRUNCATED boot=$boot user-mode records dropped after ${UCAP}: $utrunc. Do NOT resolve a user-mode RIP against this boot.")
}
$lines.Insert(0, "=== BOOT $boot host=$env:COMPUTERNAME recorded=$([datetime]::UtcNow.ToString('o')) modules=$count usermode=$umode procskipped=$uskip")
# APPEND, never overwrite: the record of an earlier boot is exactly what is needed if a LATER boot
# is the one that wedges and cannot be asked anything.
Add-Content -LiteralPath $path -Value $lines -Encoding ASCII
# AND THE SAME BLOCK INTO THE LOG DIRECTORY (log.c's rule: the registry LogDir), which on a bound guest is
# the secondary log volume - an image file the host reads with mtools while the guest is wedged or Halted.
# Q: alone is readable only by booting the specimen: build-4.3.45.1357's notify-errors hang (win11-nfy,
# boot 04:56:11Z) had its table only on Q:, and resolving its RIPs took a SPECIMEN_BOOT.
$logDir = $null
try { $logDir = (Get-ItemProperty 'HKLM:\SOFTWARE\Invisible Things Lab\Qubes Tools' -Name LogDir -ErrorAction Stop).LogDir } catch { }
if ($logDir -and (Test-Path -LiteralPath $logDir) -and
    ([IO.Path]::GetFullPath($logDir).TrimEnd('\') -ne [IO.Path]::GetFullPath($dir).TrimEnd('\'))) {
  Add-Content -LiteralPath (Join-Path $logDir 'module-bases.txt') -Value $lines -Encoding ASCII
}
PS1

# LAND THE RECORDER WITHOUT NEEDING A LOGGED-ON SESSION.
#
# `qtest push` is qvm-copy-to-vm, and the Qubes file agent runs inside the USER SESSION - it drops
# into that profile's QubesIncoming. The acceptance cells arm this the moment the guest answers
# qrexec after an install, which is BEFORE autologon has produced a session, so the copy simply
# fails. Measured 2026-09-12 on WIN11-clean: "FAIL: could not push the recorder", cell unarmed -
# the exact state that makes a later wedge's RIP unresolvable, in the campaign where a wedge was
# the thing being hunted. qubes.VMShell runs as SYSTEM and needs no session, so the transfer goes
# over it (base64 on the wire: the payload is ~2.5 KB, far inside cmd's 8191-char line limit) and
# the file copy is kept only as a fallback.
#
# Park it somewhere that survives: QubesIncoming is under the user profile and is not a durable
# home for something that must run before a session exists.
DIAGDIR='C:\Qubes Tools\diag'
DEST="$DIAGDIR\\record-module-bases.ps1"
_landed(){
  QTEST_VM=$VM timeout -k 5 120 ./tools/qtest run "cmd /c if exist \"$DEST\" echo LANDEDOK" 2>/dev/null \
    | tr -d '\r' | grep -ac LANDEDOK
}
B64=$(base64 -w0 "$OUT/record-module-bases.ps1")
QTEST_VM=$VM timeout -k 5 120 ./tools/qtest run \
  "cmd /c md \"$DIAGDIR\" 2>nul & exit /b 0" >/dev/null 2>&1
QTEST_VM=$VM timeout -k 5 240 ./tools/qtest run \
  "powershell -NoProfile -ExecutionPolicy Bypass -Command \"[IO.File]::WriteAllBytes('$DEST',[Convert]::FromBase64String('$B64'))\"" >/dev/null 2>&1
if [ "$(_landed)" = 0 ]; then
  say "[WARN] VMShell transfer did not land the recorder - falling back to qvm-copy-to-vm (needs a session)"
  QTEST_VM=$VM timeout -k 5 90 ./tools/qtest push "$OUT/record-module-bases.ps1" >/dev/null 2>&1 \
    && QTEST_VM=$VM timeout -k 5 240 ./tools/qtest run \
         "cmd /c copy /y \"$INC\\record-module-bases.ps1\" \"$DEST\"" >/dev/null 2>&1
  if [ "$(_landed)" = 0 ]; then
    say "FAIL: could not land the recorder in the guest (neither VMShell nor Filecopy)"; exit 2
  fi
fi

armed=$(QTEST_VM=$VM timeout -k 5 240 ./tools/qtest run \
  "schtasks /create /tn QwtModuleBases /ru SYSTEM /sc onstart /rl HIGHEST /f /tr \"powershell -NoProfile -ExecutionPolicy Bypass -File \\\"C:\\Qubes Tools\\diag\\record-module-bases.ps1\\\"\"" 2>"$OUT/arm-schtasks.err" | tr -d '\r')
# KEEP THE REASON. This capture ended `2>/dev/null`, so a schtasks that FAILED reported why to a
# discarded stream and this line printed "<no output>" - the SAME text it prints when the call
# succeeded and its output was lost in flight. Those are different events and the log could not
# tell them apart. Measured on run 39225775322: this printed "schtasks: <no output>" at 09:54:19
# while the guest logged, in the same second, `VchanSendMessage: vchan already closed with 2
# byte(s) of output data still to send`. I could not reproduce the loss afterwards (20/20 short
# calls returned their output, and this schtasks line run verbatim returned its SUCCESS message
# with stderr empty), so which of the two happened in the campaign is still unsettled - and that
# is exactly the question a discarded stderr makes unanswerable.
_arm_err=$(tr -d '\r' < "$OUT/arm-schtasks.err" 2>/dev/null | tr '\n' ' ' | cut -c1-200)
if [ -n "${armed:-}" ]; then
  say "schtasks: $(printf '%s' "$armed" | tr -d '[]')"
elif [ -n "$_arm_err" ]; then
  say "schtasks: no stdout, and it said: $_arm_err"
else
  say "schtasks: <no output on either stream> - the call produced nothing, or its output was lost in flight (see $OUT/arm-schtasks.err)"
fi

# RUN IT NOW TOO, so this boot is recorded rather than only future ones - and so the arming is
# PROVEN to work rather than assumed. A task that was created but silently cannot run is exactly the
# kind of "armed" that turns out to be absent when it is finally needed.
# KEEP THE ERROR. This ran with >/dev/null 2>&1, so when the recorder wrote nothing the harness
# could only say "wrote NOTHING (found=none)" with no reason - measured 2026-09-22 in WIN11-reinstall,
# where arming SUCCEEDED before the install and FAILED on the post-install re-arm. A discarded error
# is how a fixable instrument failure becomes a mystery.
# ARM_DEFECT=firstrun-noop makes the first run write nothing, so the retry below can be SEEN to
# rescue an arming rather than assumed to. A check that has never been watched working is decoration.
_recorder_run(){
  if [ "${ARM_DEFECT:-}" = firstrun-noop ] && [ "${1:-}" = first ]; then
    QTEST_VM=$VM timeout -k 5 60 ./tools/qtest run "cmd /c exit 0" 2>&1 | tr -d '\r'
    return
  fi
  QTEST_VM=$VM timeout -k 5 300 ./tools/qtest run \
    "powershell -NoProfile -ExecutionPolicy Bypass -File \"C:\\Qubes Tools\\diag\\record-module-bases.ps1\"" 2>&1 | tr -d '\r'
}
# --snapshot: TAKE A TABLE NOW, FOR THE BOOT THAT IS STILL RUNNING.
#
# The onstart task fires before our own services have all started, so an EXE of ours can be missing
# from the boot record - while the address that needs resolving comes from a crash minutes or hours
# later. Windows fixes a shared image's load address per BOOT, not per process, so a snapshot taken
# AFTER the crash carries the same bases the crashing process had, provided the guest has not
# rebooted since. That is the case the 2026-10-14 access violation was in: the guest was still up,
# and nothing could be asked of it for user-mode bases because this mode did not exist.
#
# It APPENDS. The boot record is not cleared: the earlier table is the fallback if this guest is the
# one that wedges next, and clearing it to make a tidier file would throw that away.
if [ "$MODE" = --snapshot ]; then
  say "snapshot: running the recorder on $VM now; the table is APPENDED to, never cleared"
  _snap=$(_recorder_run now)
  [ -n "$_snap" ] && say "  recorder said: $(printf '%s' "$_snap" | tail -2 | tr '\n' ' ' | cut -c1-140)"
  QTEST_VM=$VM timeout -k 5 300 ./tools/qtest run \
    'cmd /c type "Q:\Qubes Logs\module-bases.txt" 2>nul || type "C:\module-bases.txt" 2>nul' 2>/dev/null \
    | tr -d '\r' > "$OUT/module-bases.txt"
  _nk=$(grep -ac 'MODBASE boot=[^ ]* base=0x[0-9a-f]* name=' "$OUT/module-bases.txt" 2>/dev/null) || _nk=0
  _nu=$(grep -ac 'space=user' "$OUT/module-bases.txt" 2>/dev/null) || _nu=0
  say "pulled $_nk kernel + $_nu user-mode record(s) -> $OUT/module-bases.txt"
  # MISSING DATA FAILS. A snapshot with no user-mode records is the blind spot this mode exists to
  # close, so it is reported as a failure rather than filed as a table.
  if [ "${_nu:-0}" -eq 0 ]; then
    say "FAIL: no user-mode records. Either the guest carries an older recorder (re-arm it), or the"
    say "  enumeration was refused. A user-mode RIP cannot be resolved against this file."
    exit 1
  fi
  # NAME THE BOOT THIS SNAPSHOT BELONGS TO. Bases are fixed per boot, so a snapshot can only
  # explain an address captured in the SAME boot - and if the guest rebooted between the crash and
  # the snapshot, the table is correct and the answer would still be wrong. The resolver keys every
  # record by boot and refuses to mix them, but the operator has to be able to SEE which boot this
  # is in order to compare it with the capture.
  _snapboot=$(grep -a '^MODBASE ' "$OUT/module-bases.txt" | sed -E 's/.*boot=([^ ]+).*/\1/' | sort -u | tail -1)
  _nboots=$(grep -a '^MODBASE ' "$OUT/module-bases.txt" | sed -E 's/.*boot=([^ ]+).*/\1/' | sort -u | grep -ac . || true)
  say "snapshot belongs to boot $_snapboot (${_nboots:-?} boot(s) in this file)"
  say "  it can only explain an address captured in THAT boot; if the guest rebooted since the"
  say "  capture, the bases are right and the attribution would still be wrong."
  say "resolve a user-mode RIP with:  tools/resolve-guest-rip.py $OUT/module-bases.txt --boot $_snapboot 0x00007ffff52e54a8"
  exit 0
fi

# CLEAR THE TABLE FIRST, AND PROVE IT IS GONE. Measured 2026-09-22: with the first run replaced by
# a no-op (ARM_DEFECT=firstrun-noop), the arming still reported "ARMED AND PROVEN: 1293 records" -
# because the check only asks whether a table EXISTS, and a table written by an earlier arming on
# the same boot satisfies it. "Records written on this boot" was never verified. A check that
# passes on someone else's data is not a check.
QTEST_VM=$VM timeout -k 5 120 ./tools/qtest run \
  'cmd /c del /f /q "Q:\Qubes Logs\module-bases.txt" & del /f /q "C:\module-bases.txt" & exit /b 0' >/dev/null 2>&1
_gone=$(QTEST_VM=$VM timeout -k 5 120 ./tools/qtest run \
  'cmd /c if exist "Q:\Qubes Logs\module-bases.txt" (echo STILL-THERE) else (if exist "C:\module-bases.txt" (echo STILL-THERE) else (echo GONE))' 2>/dev/null \
  | tr -d '\r' | grep -aoE 'STILL-THERE|GONE' | tail -1)
if [ "${_gone:-}" != GONE ]; then
  say "FAIL: could not clear the previous module table (got '${_gone:-no answer}') - any count below would be"
  say "  someone else's data, so this arming cannot be proven and is not claimed."
  exit 2
fi

runout=$(_recorder_run first)
printf '%s\n' "$runout" > "$OUT/recorder-run.out"

_count(){
  QTEST_VM=$VM timeout -k 5 240 ./tools/qtest run \
    'cmd /c find /c "MODBASE" "Q:\Qubes Logs\module-bases.txt" 2>nul || find /c "MODBASE" "C:\module-bases.txt" 2>nul' 2>/dev/null \
    | tr -d '\r' | grep -aoE '[0-9]+$' | tail -1
}
check=$(_count)
# RETRY ONCE. Measured 2026-09-22 in WIN11-reinstall: arming succeeded BEFORE an install and wrote
# nothing on the re-arm immediately after it, at t+0s from the session coming back - and the same
# arming succeeds on a settled guest and on a freshly booted one. A guest that has just finished
# replacing its own PV drivers is the least settled it ever is, so one transient must not leave the
# cell unarmed; and if the retry also writes nothing, the recorder's own output now says why.
if [ -z "${check:-}" ] || [ "${check:-0}" -eq 0 ] 2>/dev/null; then
  say "[WARN] first run wrote nothing - settling 15s and retrying once (a guest that just replaced its PV stack is not settled)"
  sleep 15
  runout2=$(_recorder_run retry)
  printf '%s\n' "$runout2" >> "$OUT/recorder-run.out"
  check=$(_count)
  [ -n "${check:-}" ] && [ "${check:-0}" -gt 0 ] 2>/dev/null && say "the retry rescued the arming: $check records"
fi
if [ -n "${check:-}" ] && [ "$check" -gt 0 ] 2>/dev/null; then
  say "ARMED AND PROVEN: $check module records written on this boot."
  # PULL IT NOW, NOT LATER. The table is written INSIDE the guest and --dump retrieves it over
  # qrexec - which is exactly what is dead when a wedge happens. Specimen 2 (2026-09-22) was armed,
  # wedged, and its RIPs were STILL unresolvable for this reason: the data existed where nobody
  # could reach it. A host-side copy taken while the guest is healthy is the whole point.
  # THE PULL RETRIES, FOR THE SAME REASON THE ARMING ABOVE DOES. The arming got a retry-once in
  # 2026-09 because "a guest that has just finished replacing its own PV drivers is the least settled
  # it ever is"; the PULL, eleven seconds behind it in the same window, got none - and that is the
  # half that failed. MEASURED 2026-10-19, release 4.3.37 acceptance, WIN10-upgrade cell:
  #   20:46:15  ARMED AND PROVEN: 230 module records  /  HOST COPY TAKEN: 230 records   (before the upgrade)
  #   20:49:58  ARMED AND PROVEN: 169 module records written on this boot                (the re-arm after it)
  #   20:49:59  FAIL: the table is on the guest but the HOST COPY IS EMPTY
  # The guest-side table was there - the collected copy of that guest's own file holds 508 MODBASE
  # records - and the pull one second later returned 221 bytes containing nothing but cmd's banner and
  # the echoed command line. `2>nul` discarded the reason, so the cell failed with no diagnosis at all.
  # The redirect now goes to a file that is KEPT, and a second attempt follows a short settle.
  host=0
  for _attempt in 1 2; do
    QTEST_VM=$VM timeout -k 5 300 ./tools/qtest run \
      'cmd /c type "Q:\Qubes Logs\module-bases.txt" || type "C:\module-bases.txt"' \
      2> "$OUT/module-bases-pull$_attempt.err" \
      | tr -d '\r' > "$OUT/module-bases.txt"
    # NOT `grep -c || echo 0`: grep -c PRINTS 0 and EXITS 1 when it matches nothing, so the `||` fired
    # too and $host became the two lines "0\n0" - which is how this cell really died, with
    # `arm-module-bases.sh: line 228: [: 0\n0: integer expected` in the campaign log just before the
    # FAIL. The count is taken with the exit status discarded instead.
    host=$(grep -ac 'MODBASE' "$OUT/module-bases.txt" 2>/dev/null; true)
    case "$host" in (''|*[!0-9]*) host=0 ;; esac
    [ "$host" -gt 0 ] && break
    [ "$_attempt" = 2 ] && break
    say "[WARN] the host copy came back with no records - settling 10s and pulling once more"
    say "  what came back (${_attempt}): $(head -c 160 "$OUT/module-bases.txt" | tr -d '\n' | tr -s ' ')"
    say "  stderr: $(head -c 160 "$OUT/module-bases-pull$_attempt.err" | tr -d '\n' | tr -s ' ')"
    sleep 10
  done
  if [ "${host:-0}" -gt 0 ]; then
    say "HOST COPY TAKEN: $host records in $OUT/module-bases.txt - a wedge is resolvable even with qrexec dead"
  else
    say "FAIL: the table is on the guest but the HOST COPY IS EMPTY - a wedge would be unresolvable again."
    say "  Treat this guest as NOT armed; the copy, not the arming, is what survives the failure."
    # SAY WHY, now that the reason is kept instead of sent to nul. Two attempts were made; both are shown.
    for _a in 1 2; do
      [ -s "$OUT/module-bases-pull$_a.err" ] && say "  pull $_a stderr: $(head -c 200 "$OUT/module-bases-pull$_a.err" | tr -d '\n' | tr -s ' ')"
    done
    say "  pull returned $(wc -c < "$OUT/module-bases.txt" 2>/dev/null || echo 0) byte(s), 0 MODBASE records:"
    head -6 "$OUT/module-bases.txt" 2>/dev/null | sed 's/^/    /'
    exit 1
  fi
  say "  Resolve a captured RIP with: tools/resolve-guest-rip.py $OUT/module-bases.txt 0x<rip>"
else
  say "FAIL: the recorder wrote NOTHING on this boot (found=${check:-none})."
  say "  what the recorder itself said (kept now, instead of discarded):"
  printf '%s\n' "$runout" | grep -viE '^(Microsoft Windows|\(c\) Microsoft|$)' | head -12 | sed 's/^/    /' | tee -a "$OUT/summary.log"
  say "  full output: $OUT/recorder-run.out"
  say "  Do not treat this guest as armed. An 'armed' guest whose recorder does not run is the exact"
  say "  failure that left specimen 2 unresolvable - the whole point is that the data must exist"
  say "  BEFORE the wedge, and it does not."
  exit 1
fi
