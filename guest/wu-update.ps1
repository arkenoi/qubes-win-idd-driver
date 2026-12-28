# qubes.WindowsUpdate rpc handler (QWT-NG): dom0-DRIVEN update, Linux-updater style.
#
# Mirrors the qubes-vm-update agent contract (core-admin-linux vmupdate/qube_connection.py):
#   - progress = bare float lines 0..100 on STDERR (dom0 parses float(line); 100.0 ends progress,
#     later stderr lines are shown as messages)
#   - exit 0 = success, exit 100 = no updates, anything else = error
#   - stdout = logs
#
# The actual work runs in the QubesWindowsUpdateRun SYSTEM scheduled task (registered by
# install-updater-agent.ps1) - rpc handlers run unelevated and DISM needs admin, while the
# SYSTEM-task path is proven. This handler is just the protocol shim: baseline the status file,
# kick the task, tail update-status.json (rewritten at every phase by qubes-windows-update.ps1),
# and translate phases into the float protocol. Bounded: never blocks dom0 forever.
#
# -Task selects which on-demand task to drive. The rpc service passes nothing (full pass);
# vmupdate-shim.ps1 passes QubesWindowsUpdateDownload when dom0 asked for --download-only, so a
# download-only request can never install - that decision stays with dom0.
param([string]$Task = 'QubesWindowsUpdateRun')
$ErrorActionPreference = 'SilentlyContinue'
$Status = 'C:\ProgramData\Qubes\update-status.json'
$qtRootForAl = $env:QUBES_TOOLS; if (-not $qtRootForAl) { $qtRootForAl = 'C:\Program Files\Qubes Tools' }
$Err    = [Console]::Error

# INVARIANT CULTURE IS LOAD-BEARING, do not simplify this back to `"{0:0.0}" -f $p`.
#
# PowerShell's -f operator formats with CurrentCulture, and in a custom numeric format string the
# "." is not a literal - it is the decimal-separator PLACEHOLDER, substituted with
# NumberFormatInfo.NumberDecimalSeparator. On a German guest that is a comma, so this emitted
# "0,0" / "75,0". dom0 parses progress with float(line) (qube_connection.py::_collect_stderr), and
# float("75,0") raises - so EVERY progress line, starting with the very first, was unparseable and
# fell through to being displayed as a message instead. A real user runs a German edition.
#
# Only formatting that crosses the dom0 protocol needs this; log text does not.
function Prog([double]$p) {
    if ($p -gt $script:LastP) {
        $script:LastP = $p
        $Err.WriteLine([string]::Format([Globalization.CultureInfo]::InvariantCulture, '{0:0.0}', $p))
    }
}
$script:LastP = -1

# dom0 shows any stderr line that is NOT a number as a message, interleaved with the progress
# bar (qube_connection.py::_collect_stderr), so the operator can see WHICH update is running
# rather than a bare percentage.
#
# CAREFUL: dom0 tries float(line) and then float(line.split()[-1]), so a message ENDING in a
# number is silently swallowed as a progress value - "downloading KB5120708 184.5" would be
# read as 184.5 %. Every message here must therefore end in a non-numeric word.
# De-duplicate against EVERY message already sent, not just the previous one. The status file is
# polled every 3 s and two different messages can be live at once ("found N update(s)" is
# re-derived on every poll while "installing <file>" comes from the phase), so a last-value-only
# check let them alternate forever: found / installing / found / installing ... - which is
# exactly the repetition seen in the first GUI run.
$script:SentMsgs = @{}
function Msg([string]$m) {
    if ($m -and -not $script:SentMsgs.ContainsKey($m)) {
        $script:SentMsgs[$m] = $true
        $Err.WriteLine($m)
    }
}

# ---- WU-OUTCOME-BEGIN   (tools/tests/wu-update-render-test.ps1 extracts this region by these markers)
# Judge the OUTCOME of a finished pass, not its phase: `done` only means the pass ran to the end.
# Results are grouped per KB by qubes-windows-update.ps1 ({kb, ok, state, files} or
# {kb, ok, files, reason}); every row here came through ConvertFrom-Json, so it is a
# PSCustomObject whose property list IS its key list (the OrderedDictionary trap of b996dc8 is on
# the writer's side only).
#
# ok=false is NOT "failed". The writer records four ok=false shapes, and only the last is a failure:
#   state=deferred        the one-staged-package-per-CBS-session rule left this KB for the NEXT pass
#                         (the pass commits a reboot; the boot scan re-reports it). Its explanation
#                         is files.why. Measured 2026-09-16 on win11de-gwt (German 25H2, 4.3.29):
#                         this row was rendered "FAILED KB5129195: DISM rejected every package file"
#                         + exit 1 while DISM was never handed the file - the code read $row.reason
#                         (absent on this shape) and fell to a hard-coded fallback, so dom0 showed a
#                         healthy Patch Tuesday as a DISM failure. Every guest more than one reboot
#                         behind produces such a row on its first pass.
#   reason='deferred: ..' the same rule applied to the Windows-Update-native fallback (no state key)
#   severity=info or      informational (not installable on this guest by this path); still COUNTED to dom0
#   state=informational   unless this pass verified it has no route (ADR-updater section 2 points 2 and 5)
#   anything else         a real failure. Its reason is the row's own record - $row.reason, or per
#                         file files.why / files.error / files.rc - never a cause invented here.
function Get-RowWhy($row) {
    if ("$($row.reason)" -ne '') { return "$($row.reason)" }
    # files is a list for multi-file KBs and a single object where the writer had one row (as in
    # the captured status: "files": { "rc": "deferred", "why": ... }); @() answers both.
    $whys = @()
    foreach ($f in @($row.files)) {
        if ($null -eq $f) { continue }
        if     ("$($f.why)" -ne '')    { $whys += "$($f.why)" }
        elseif ("$($f.error)" -ne '')  { $whys += "$($f.error)" }
        elseif ("$($f.reason)" -ne '') { $whys += "$($f.reason)" }
        elseif ("$($f.rc)" -ne '')     { $whys += "$($f.file) rc=$($f.rc)" }   # glued: never a bare trailing number
    }
    $whys = @($whys | Select-Object -Unique)
    if ($whys.Count) { return ($whys -join '; ') }
    return 'no reason recorded'
}
function Get-Outcome($st) {
    $ok = @(); $deferred = @(); $info = @(); $failed = @()
    foreach ($r in @($st.result)) {
        # per-KB rows only; tolerate the older flat (per-file) shape by skipping what has no kb
        if ($null -eq $r -or -not (@($r.PSObject.Properties.Name) -contains 'kb')) { continue }
        if ($r.ok) { $ok += $r; continue }
        if ($r.state -eq 'deferred' -or "$($r.reason)" -like 'deferred:*') { $deferred += $r; continue }   # GUARD:deferred
        if ($r.severity -eq 'info' -or $r.state -eq 'informational') { $info += $r; continue }              # GUARD:info
        $failed += $r
    }
    return [pscustomobject]@{ ok = $ok; deferred = $deferred; info = $info; failed = $failed }
}
# The outcome is written in two parts around the reboot block: what this pass did (head), then the
# reboot notice, then what failed (tail, which decides the exit code). After 100.0 every stderr line
# is shown by dom0 as a message, and a line must never END in a bare number (see Msg).
# A row is STAGED when its own state says so (DISM 3010: written to the image, applied at the next boot); an ok row with
# no state under a pending reboot is the older writer shape and reads as staged too. Every other ok row INSTALLED. One
# predicate for the head lines and the summary line, so they cannot disagree. Until 2026-11-01 a pending reboot made every
# ok row "staged" - MSRT and the Defender signatures, installed and verified by effect, were reported as staged.
function Test-RowStaged($row, [bool]$rebootNeeded) {
    $s = "$($row.state)"
    return (($s -eq 'staged') -or ($rebootNeeded -and $s -eq ''))
}
function Write-OutcomeHead($o, [bool]$rebootNeeded) {
    # WORD IT HONESTLY. DISM 3010 means the package is STAGED and applies during the next boot - it
    # is not proof that it landed. Measured 2026-08-13 on the 24H2 template: kb5121003.msu returned
    # 3010, the qube rebooted, and the build did NOT move because the boot-time servicing failed
    # with 0x80070490. The scan after the boot re-offers such an update, so the truth arrives
    # either way - but this line must not claim more than it knows.
    if ($o.ok.Count) {
        $staged = @($o.ok | Where-Object { Test-RowStaged $_ $rebootNeeded })
        $inst   = @($o.ok | Where-Object { -not (Test-RowStaged $_ $rebootNeeded) })
        if ($inst.Count)   { $Err.WriteLine('installed: ' + (@($inst | ForEach-Object { $_.kb }) -join ', ')) }
        if ($staged.Count) { $Err.WriteLine('staged (completes at restart): ' + (@($staged | ForEach-Object { $_.kb }) -join ', ')) }
    }
    foreach ($r in $o.deferred) { $Err.WriteLine("deferred $($r.kb): " + ((Get-RowWhy $r) -replace '^deferred:\s*', '')) }
    if ($o.deferred.Count) { $Err.WriteLine('run this update again after the restart to install what was deferred') }
    foreach ($r in $o.info) { $Err.WriteLine("informational $($r.kb): " + (Get-RowWhy $r)) }
}
function Write-OutcomeTail($o) {
    if (-not $o.failed.Count) { return 0 }
    foreach ($r in $o.failed) {
        $why = Get-RowWhy $r   # GUARD:rowwhy
        $Err.WriteLine("FAILED $($r.kb): $why")
    }
    $Err.WriteLine('see C:\ProgramData\Qubes\update-status.json on the qube for details')
    return 1
}
# ---- WU-OUTCOME-END

# ---- WU-HOLDER-BEGIN   (tools/tests/wu-dead-pass-test.ps1 loads this region ahead of WU-POLL)
# The writer's own last phases (qubes-windows-update.ps1): done/error end a pass, scan-failed and
# skipped-* end it before any work. A task that is not Running while its status shows any of these
# simply finished; anything else is a pass that stopped writing.
function Test-TerminalPhase($phase) {
    return ("$phase" -in 'done', 'error', 'scan-failed' -or "$phase" -like 'skipped-*')
}
# The writer's ts is an invariant ISO string; pwsh 7's ConvertFrom-Json (tests, and any future host)
# hands it back as a DateTime, which would otherwise print culture-formatted.
function Format-Ts($t) { if ($t -is [datetime]) { return $t.ToString('s') }; return "$t" }
# A LIVE UPDATE PASS OWNS THE UPDATER, and this handler must neither start dom0's pass on top of it nor clean up after it.
# Measured 2026-10-02 on GWeck's environment (rz31, TemplateVM, right after a requested restart): the boot-triggered scheduled scan
# held the updater; dom0's Run pass refused (its console-only message reached nobody), this handler read "no status of ours" as a
# dead pass, and Remove-DeadPassLeftovers reset the proxy and killed every relay - the LIVE scan's - whose search then failed
# 0x8024402F.
# LIVENESS IS THE UPDATER'S OWN LOCK. The named mutex Global\QubesWindowsUpdate exists exactly while some updater process holds a
# handle to it - every pass creates it at start and keeps it to its exit, finally included - and the kernel destroys it when the
# last holder dies. TryOpenExisting asks whether it exists WITHOUT acquiring it (acquiring an abandoned one would launder the very
# state the updater refuses to start on), and a caller the mutex's DACL keeps out still learns that it exists. Not the status's
# owner_pid: a pid can be reused (Jev review 2026-10-02), and polling processes is a process-list query every 3 s - the IPI-sending
# pattern the owner had removed (2026-10-02 audit).
function Test-UpdaterBusy {
    $m = $null
    try {
        return [System.Threading.Mutex]::TryOpenExisting('Global\QubesWindowsUpdate', [ref]$m)
    } catch [System.UnauthorizedAccessException] {
        return $true    # it exists - only its DACL keeps this caller out
    } catch {
        return $false
    } finally {
        if ($m) { $m.Dispose() }   # never keep a handle: holding one would keep a dead holder's mutex alive
    }
}
# Who holds it, for dom0's message only - the status is the holder's own account; liveness never rests on it.
function Format-HolderNow {
    $h = $null
    try { $h = Get-Content -LiteralPath $Status -Raw -EA SilentlyContinue | ConvertFrom-Json } catch { $h = $null }
    if ($h -and $h.phase -and -not (Test-TerminalPhase $h.phase)) { return "a '$($h.action)' pass (pid $($h.owner_pid), started $(Format-Ts $h.owner_pid_start), at phase $($h.phase))" }
    return 'another Qubes update operation (it holds the updater lock)'
}
# Waits while the updater is busy, telling dom0 what it is waiting for. It ends when the lock is gone - observable - or at the
# handler's overall 2 h bound, which is reported as such and never treated as a release.
$script:HolderDeadline = (Get-Date).AddHours(2)
function Wait-NoLiveHolder {
    while ($true) {
        if (-not (Test-UpdaterBusy)) { return $true }   # GUARD:holderwait
        Msg ('waiting for another Qubes update operation to finish first: ' + (Format-HolderNow))
        if ((Get-Date) -ge $script:HolderDeadline) { return $false }
        Start-Sleep -Seconds 3
    }
}
# The updater's early refusals (state unknown, mutex abandoned, mutex held) end its process before it owns the status file; each
# also leaves this record next to it (qubes-windows-update.ps1 Write-Refusal) - never in the status, which belongs to the holder.
# Only a record written for THIS run counts: the status's own freshness rule, and never a scheduled scan's.
$Refusal = Join-Path (Split-Path -Parent $Status) 'update-refusal.json'
function Get-FreshRefusal {
    $raw = Get-Content -LiteralPath $Refusal -Raw -EA SilentlyContinue
    if (-not $raw) { return $null }
    $r = $null
    try { $r = $raw | ConvertFrom-Json } catch { return $null }
    if (-not $r -or -not $r.ts -or "$($r.action)" -eq 'scan') { return $null }
    $stamp = [datetime]::MinValue
    if (-not [datetime]::TryParseExact((Format-Ts $r.ts), 'yyyy-MM-ddTHH:mm:ss', [Globalization.CultureInfo]::InvariantCulture,
            [Globalization.DateTimeStyles]::None, [ref]$stamp)) { return $null }
    if ($stamp -lt $script:StartedAt) { return $null }
    return $r
}
# Starts dom0's pass. Only ever called once no live pass holds the updater, so clearing the status cannot hit a live one.
function Start-RunTask {
    $script:StartedAt = (Get-Date).AddSeconds(-2)   # 2 s of slack for clock granularity
    # KEEP A CUT-OFF PASS'S RECORD. A status left at a NON-terminal phase now (the updater lock is free, so its owner is gone) is the
    # record of a pass that was cut off, and the pass about to start reads it in its start gate (qubes-windows-update.ps1
    # WU-PREVPASS-GATE) to apply the owner's D3 decision: refuse once + request a restart when it was cut off in this boot. Deleting
    # it here - as this kick always did, "baseline: never read a stale run" - left that gate blind on exactly the dom0 path: measured
    # 2026-10-02 on GWeck's environment (rz33), a dom0 update in the same boot ran straight over a pass cut off a minute earlier. The
    # tail below does not need the deletion: it already ignores any status older than this run (StartedAt) and any scan's.
    $prev = $null
    try { $prev = Get-Content -LiteralPath $Status -Raw -EA Stop | ConvertFrom-Json } catch { $prev = $null }
    if (-not $prev -or -not $prev.phase -or (Test-TerminalPhase $prev.phase)) {   # GUARD:keepcutoff
        Remove-Item -LiteralPath $Status -Force -EA SilentlyContinue    # a finished (or unreadable) status: baseline, never read a stale run
    } else {
        # The kept record must stay OLDER than this run, or the tail would take it for this run's status: StartedAt has 2 s of slack,
        # so move it past the record's own ts when the record is that recent (Jev review 2026-10-02).
        $kt = [datetime]::MinValue
        if ([datetime]::TryParseExact((Format-Ts $prev.ts), 'yyyy-MM-ddTHH:mm:ss', [Globalization.CultureInfo]::InvariantCulture,
                [Globalization.DateTimeStyles]::None, [ref]$kt) -and $kt -ge $script:StartedAt) { $script:StartedAt = $kt.AddSeconds(1) }
    }
    Remove-Item -LiteralPath $Refusal -Force -EA SilentlyContinue   # ...nor an earlier refusal
    & schtasks /run /tn $Task 2>&1 | Out-Null
    return $LASTEXITCODE
}
# ---- WU-HOLDER-END

# If an update run is already in flight, attach to it instead of clobbering its status file.
# FRESHNESS GUARD. Deleting the status file is not enough on its own: other tasks write the same
# file, and one of them finishing can hand us a `done` that belongs to a different operation.
#
# SCOPE CORRECTED 2026-08-14. This guard does NOT prevent the 2026-08-13 collision it was written
# for (the 6-hourly scan firing mid-install and reporting a `done` with an empty result). Two
# reasons: that collision is now prevented at the WRITER, by the Global\QubesWindowsUpdate mutex a
# scan takes with waitMs=0 before any Save (qubes-windows-update.ps1); and a timestamp test could
# never have caught it anyway, because a scan running mid-install stamps a FRESH ts and passes.
# What this guard genuinely protects is the ATTACH path below, which deliberately skips the
# Remove-Item baseline when the task is already Running - there, a status left on disk by an
# EARLIER operation (e.g. the 03:00 scheduled scan) is still readable on the first poll.
# The `action -eq 'scan'` test further down is what covers the fresh-but-foreign case.
$script:StartedAt = (Get-Date).AddSeconds(-2)   # 2 s of slack for clock granularity

$running = (Get-ScheduledTask -TaskName $Task -EA SilentlyContinue).State -eq 'Running'
if (-not $running) {
    # ANOTHER PASS MAY OWN THE UPDATER RIGHT NOW - the boot-triggered or 6-hourly scheduled scan, typically. Wait for it instead of
    # starting dom0's pass on top of it (it would refuse) or deleting its status (WU-HOLDER).
    if (-not (Wait-NoLiveHolder)) {
        $Err.WriteLine('update NOT started: ' + (Format-HolderNow) + ' still owns the updater after 2 hours; nothing was changed')
        exit 1
    }
    $rc = Start-RunTask
    if ($rc -ne 0) { $Err.WriteLine("cannot start $Task (rc=$rc) - is the updater agent installed?"); exit 1 }
}
Write-Output "qubes.WindowsUpdate: driving $Task (attach=$running)"
Prog 0

# ---- WU-POLL-BEGIN   (tools/tests/wu-dead-pass-test.ps1 extracts this region by these markers)
# Tail the status file. 2h hard bound (a full 5GB cumulative fetch+DISM fits well inside).
#
# DEAD-PASS DETECTION, on EVERY poll. Measured 2026-09-17 on the German 25H2 template: the Task
# Scheduler ended the QubesWindowsUpdateRun instance 90 s into a pass (LastTaskResult 0x41306),
# the pass process died hard (its finally never ran, the relay kept serving for hours),
# update-status.json froze at phase=scan, and this loop tailed the corpse for its whole 2 h bound
# before telling dom0 `update did not complete (last phase: scan)`. The task check that existed
# sat at the BOTTOM of the loop body, behind four `continue`s (no file yet, unparseable, stale
# ts, foreign scan) - a poll that took any of them never reached it. The verdict now comes
# first, needs no status of ours to be taken, and names the task's own result code.
$deadline = (Get-Date).AddHours(2)
$st = $null            # the last status that belongs to OUR pass (passed the guards below)
$script:Seen = $null   # the last status parsed from disk, ours or not - named in the DIED line
$script:Polls = 0
$script:Rekicks = 0   # dom0's pass restarted after a mutex-held refusal (WU-HOLDER), at most 3 times
$script:TaskUnreadableSaid = $false
# LastTaskResult (Get-ScheduledTaskInfo) is the scheduler's own HRESULT for the last instance.
function Get-TaskResultMeaning([uint32]$r) {
    switch ($r) {
        0       { return 'exited normally' }
        0x41301 { return 'still running' }
        0x41302 { return 'task is disabled' }
        0x41303 { return 'has not yet run' }
        0x41306 { return 'terminated by the scheduler on request - its ExecutionTimeLimit, or somebody''s schtasks /end or Stop-ScheduledTask' }
        0x41325 { return 'queued' }
        default { return 'unmapped code' }
    }
}
# What a killed pass leaves behind, in step with qubes-windows-update.ps1's Remove-Proxy: since ADR-updater §18 the proxy
# configuration stays on the template, so the one leftover is the relay - REPORTED, never killed (docs/ADR-updater.md 12.4).
# Who LISTENS on 127.0.0.1:8082: the owning pid, 0 when nobody does, -1 when the table cannot be read (UNKNOWN IS NOT ZERO). Found by
# the PORT, identified by its PID, never by a process name. A free port is an ObjectNotFound error from Get-NetTCPConnection; any other
# error is unknown. Mirror of Get-RelayPortOwner in qubes-windows-update.ps1 and install-updater-agent.ps1; keep the three in step.
function Get-RelayPortOwner {
    $ev = @()
    try { $l = @(Get-NetTCPConnection -LocalPort 8082 -State Listen -ErrorAction SilentlyContinue -ErrorVariable ev) } catch { return -1 }
    if ($l.Count -gt 0) { return [int]$l[0].OwningProcess }
    foreach ($e in $ev) { if ("$($e.CategoryInfo.Category)" -ne 'ObjectNotFound') { return -1 } }
    return 0
}
# The template's permanent relay, when $owner (the port's LISTEN owner) is it: the record relay.cs WritePermanentRecord writes in
# the volatile RelayThisBoot key, checked by pid AND start time. Mirrors qubes-windows-update.ps1 Get-PermanentRelay, which this
# handler cannot load; keep the two in step.
function Get-PermanentRelay([int]$owner) {
    if ($owner -le 0) { return $false }
    $v = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Qubes\UpdatesProxy\RelayThisBoot' -EA SilentlyContinue
    if (-not $v -or "$($v.Relay)" -notmatch '^(\d+)@(\d+)$' -or [int]$Matches[1] -ne $owner) { return $false }
    $ticks = $Matches[2]
    $p = Get-Process -Id $owner -EA SilentlyContinue
    if (-not $p) { return $false }
    try { return ("$($p.StartTime.ToUniversalTime().Ticks)" -eq $ticks) } catch { return $false }
}
# The anomaly line for a listener on 8082 that is not the recorded permanent relay: its pid, name and parent, all read BY PID. It
# is not this handler's to stop.
function Format-RelaySurvivor([int]$owner) {
    $parent = 'unknown'; $name = 'unknown'
    try {
        $wp = Get-CimInstance Win32_Process -Filter "ProcessId = $owner" -EA SilentlyContinue
        if ($wp) { $parent = "$($wp.ParentProcessId)"; $name = "$($wp.Name)" }
    } catch { }
    return ('relay pid ' + $owner + ' (' + $name + ', parent pid ' + $parent + ') listens on 127.0.0.1:8082 and is NOT the recorded permanent relay - NOT killed (nothing is killed by name, ADR-updater 12.4) - ANOMALY: find out what started it')
}
function Remove-DeadPassLeftovers {
    # NEVER UNDER A LIVE PASS (WU-HOLDER): the proxy settings and the relay then belong to it. Measured 2026-10-02: this teardown
    # killed the boot scan's relay mid-search, and that search failed 0x8024402F.
    if (Test-UpdaterBusy) {   # GUARD:holdercleanup
        $Err.WriteLine('leftovers NOT touched: ' + (Format-HolderNow) + ' owns the updater right now, and the proxy and the relay are its own')
        return
    }
    # The proxy CONFIGURATION stays (ADR-updater §18, owner 2026-11-18), and so does the RELAY: on a template it is permanent,
    # started by its own task, and a dead pass leaves no relay of its own behind (ADR-updater 12.4 points 3 and 5).
    $done = @(); $failed = @()
    # THE RELAY IS NOT KILLED - not by name, not at all (ADR-updater 12.4). Until 2026-10-03 this killed every process named
    # qubes-updates-relay, a LIVE scan's among them (measured 2026-10-02). The recorded permanent relay on 127.0.0.1:8082 is the
    # designed state; a free port or any other listener is reported as an anomaly - neither is this handler's to change.
    $relayOwner = Get-RelayPortOwner
    if ($relayOwner -lt 0) { $failed += 'cannot read who listens on 127.0.0.1:8082 (Get-NetTCPConnection failed) - whether the relay serves is UNKNOWN' }
    elseif ($relayOwner -eq 0) {
        # A FREE PORT IS AN ANOMALY ONLY ON A TEMPLATE: the relay refuses to listen on any other class (ADR-updater 12.4 point 4),
        # so there it is the designed state and saying "CHECK the qube" would be a false alarm. The class is qubesdb's /type, read
        # through qubesdb-client.dll - an inline mirror of guest/qubesdb-read.ps1's Get-QubesDbValue, as this file runs installed
        # and alone. 5e2e4ff8 called bin\qubesdb-read.exe, which the guest does not ship (measured win11de-upa, build-4.3.47.1515),
        # so every class read came back unread and the false alarm stayed; the qubesdb-cmd CLI's reads are broken (optind).
        # A class that cannot be read is reported as unread, never assumed.
        $cls = $null
        try {
            if (-not ('QwtWuUpdQdb' -as [type])) {
                Add-Type @'
using System; using System.Runtime.InteropServices;
public static class QwtWuUpdQdb {
    [DllImport("qubesdb-client.dll", CallingConvention=CallingConvention.Cdecl)]
    public static extern IntPtr qdb_open(IntPtr vmname);
    [DllImport("qubesdb-client.dll", CallingConvention=CallingConvention.Cdecl, CharSet=CharSet.Ansi)]
    public static extern IntPtr qdb_read(IntPtr h, string path, out uint value_len);
    [DllImport("qubesdb-client.dll", CallingConvention=CallingConvention.Cdecl)]
    public static extern void qdb_close(IntPtr h);
}
'@
            }
            $qh = [QwtWuUpdQdb]::qdb_open([IntPtr]::Zero)
            if ($qh -ne [IntPtr]::Zero) {
                try {
                    $qlen = [uint32]0
                    $qp = [QwtWuUpdQdb]::qdb_read($qh, '/type', [ref]$qlen)
                    if ($qp -ne [IntPtr]::Zero) { $cls = [Runtime.InteropServices.Marshal]::PtrToStringAnsi($qp, [int]$qlen).Trim() }
                } finally { [QwtWuUpdQdb]::qdb_close($qh) }
            }
        } catch { $cls = $null }
        if ($cls -and $cls -ne 'TemplateVM') { $done += ("nothing listens on 127.0.0.1:8082 - this $cls runs no relay (only a template does)") }
        else { $failed += ('nothing listens on 127.0.0.1:8082 - the template relay (task QubesUpdatesRelay) is not running; the next pass starts its task' + $(if (-not $cls) { ' (the qube class could not be read)' } else { '' })) }
    }
    elseif (Get-PermanentRelay $relayOwner) { $done += ('the permanent relay pid ' + $relayOwner + ' serves 127.0.0.1:8082 (its record) - left running') }
    else { $failed += (Format-RelaySurvivor $relayOwner) }
    # never end in a bare number (see Msg): the summary closes with a word
    if ($failed.Count) { $Err.WriteLine('leftovers: ' + (($done + $failed) -join '; ') + ' - CHECK the qube') }
    else { $Err.WriteLine('leftovers: ' + ($done -join '; ') + ' - the proxy configuration stays (ADR-updater 18)') }
}
while ((Get-Date) -lt $deadline) {
    Start-Sleep -Seconds 3
    $script:Polls++
    # 1. the task, read BEFORE the status: a pass that ends between the two reads has already
    #    written its final status, so this order can never show "not Running" against a terminal
    #    status still to come. A task that cannot be read is not evidence of anything - say so
    #    once, loudly, and keep tailing rather than invent a verdict.
    $tk = Get-ScheduledTask -TaskName $Task -EA SilentlyContinue   # NOT $task: PowerShell names are case-insensitive, that is $Task
    $tstate = "$($tk.State)"
    if (-not $tk -and -not $script:TaskUnreadableSaid) {
        $script:TaskUnreadableSaid = $true
        $Err.WriteLine("WUDEADPASSBLIND: cannot read task $Task (Get-ScheduledTask returned nothing) - a dead pass cannot be detected on this qube")
    }
    # 2. the status: absent, unparseable, stale or foreign leaves $cur empty - never a skipped verdict
    $cur = $null
    $raw = Get-Content -LiteralPath $Status -Raw -EA SilentlyContinue   # empty: not written yet, or mid-rewrite
    if ($raw) { try { $cur = $raw | ConvertFrom-Json } catch { $cur = $null } }
    if ($cur) { $script:Seen = $cur }
    # belongs to an older operation - keep waiting for ours
    #
    # $stamp MUST start as a real DateTime. It used to be $null, and that guard NEVER FIRED once:
    # PowerShell converts a [ref] variable's CURRENT value to the ByRef parameter type during
    # overload resolution, and $null has no conversion to the non-nullable value type DateTime, so
    # the call raised MethodException "Cannot find an overload for TryParse and the argument
    # count: 2". $ErrorActionPreference='SilentlyContinue' (line 19) made that a SILENT
    # statement-terminating error: the whole `if` was abandoned, `continue` never ran, and one
    # exception per poll (~2400 over a 2 h tail) piled into $Error unseen.
    # Measured 2026-08-14 (guest/wu-guard-check.ps1): init=$null -> throws, errors=1, a status
    # stamped 2020 is ACCEPTED; init=[datetime]::MinValue -> the same status is correctly dropped
    # and a fresh one still accepted. Culture-independent - it fails identically on en-US.
    #
    # TryParseExact against the invariant Gregorian shape the writer emits
    # (qubes-windows-update.ps1:81 uses ToString('s'), measured calendar-invariant), so this guard
    # cannot silently become calendar-sensitive if that format is ever changed.
    if ($cur -and $cur.ts) {
        $stamp = [datetime]::MinValue
        if ([datetime]::TryParseExact($cur.ts, 'yyyy-MM-ddTHH:mm:ss',
                [Globalization.CultureInfo]::InvariantCulture,
                [Globalization.DateTimeStyles]::None, [ref]$stamp) -and $stamp -lt $script:StartedAt) { $cur = $null }
    }
    # A SCAN's status never belongs to a dom0-driven run. This is what actually closes the
    # wrong-operation class: the timestamp test cannot, because any foreign writer stamps a FRESH
    # ts by construction and so passes it. A scan reports availability and never a result, so its
    # `done` would be read below as "finished, nothing to do" -> Prog 100 -> exit 100.
    if ($cur -and $cur.action -eq 'scan') { $cur = $null }
    if ($cur) { $st = $cur }
    # 3. the verdict. One poll of grace after the kick: schtasks /run returns before the instance
    #    exists, so the first poll may legitimately see Ready. From the second poll on, a task
    #    that is not Running while our status is not terminal is a pass that stopped writing.
    if ($tk -and $tstate -ne 'Running' -and $script:Polls -gt 1 -and -not (Test-TerminalPhase $st.phase)) {   # GUARD:deadpass
        # A REFUSAL IS NOT A DEATH (WU-HOLDER). The pass stood down before it owned anything and recorded why - so no DIED line, and
        # above all no leftover teardown: what is on the machine belongs to whoever does own the updater.
        $ref = Get-FreshRefusal   # GUARD:refusal
        if ($ref) {
            if ("$($ref.reason)" -eq 'mutex-held' -and $script:Rekicks -lt 3) {
                $script:Rekicks++
                Msg "dom0's update pass found another Qubes update operation running and stood down without changing anything - it starts again as soon as that one ends"
                if (-not (Wait-NoLiveHolder)) { $Err.WriteLine('update NOT started: ' + (Format-HolderNow) + ' still owns the updater after 2 hours; nothing was changed'); exit 1 }
                $rc = Start-RunTask
                if ($rc -ne 0) { $Err.WriteLine("cannot start $Task (rc=$rc) - is the updater agent installed?"); exit 1 }
                $script:Polls = 0; $st = $null; $script:Seen = $null
                continue
            }
            $Err.WriteLine('update refused by the qube: ' + "$($ref.message)")
            exit 1
        }
        $info = Get-ScheduledTaskInfo -TaskName $Task -EA SilentlyContinue
        $code = [uint32]0   # HRESULTs above 0x7FFFFFFF arrive as negative Int32 on some builds: mask, never truncate
        try { $code = [uint32]([int64]$info.LastTaskResult -band 0xFFFFFFFF) } catch { $code = [uint32]0 }
        $what = 'no status was written at all'
        if ($st) {
            $what = "status stale since $(Format-Ts $st.ts) at phase $($st.phase)"
            if ($st.error) { $what += " (its last error: $($st.error))" }   # e.g. killed while diagnosing a failure
        }
        elseif ($script:Seen) { $what = "the only status on disk is from an earlier operation (action $($script:Seen.action), ts $(Format-Ts $script:Seen.ts), phase $($script:Seen.phase))" }
        $Err.WriteLine([string]::Format([Globalization.CultureInfo]::InvariantCulture,
            'update pass DIED: task {0} is {1}, last result 0x{2:X} ({3}), {4}', $Task, $tstate, $code, (Get-TaskResultMeaning $code), $what))
        Remove-DeadPassLeftovers
        exit 1
    }
    if (-not $cur) { continue }
    # A cut-off earlier pass this one proceeded past (qubes-windows-update.ps1 WU-PREVPASS-GATE) - dom0 is told, once.
    if ($st.recovered) { Msg ("note: " + $st.recovered) }
    # Announce WHICH updates as soon as the scan knows, independent of phase: the tail polls
    # every 3 s and a short-lived phase can pass between two polls unseen. Msg de-duplicates.
    if ($st.available -and @($st.available).Count -gt 0) {
        # What Windows OFFERED, by KB - the list's own length, never another field's number. Until 2026-11-01 this printed
        # `count`, a definitions-narrowed figure, over a list of every offer ("found 7 update(s): <8 KBs>"). What dom0 is
        # TOLD is the summary line at the end, from `count`, which the pass sets where it reports (Report-Availability).
        Msg ("offered " + @($st.available).Count + " update(s): " + (@($st.available | ForEach-Object { $_.kb }) -join ', '))
    }

    switch ($st.phase) {
        'init'         { Prog 1 }
        'init-compile' { Prog 1 }
        'init-qubesdb' { Prog 1 }
        'ensure-proxy' { Prog 1; Msg 'opening the Qubes updates proxy' }
        'scan'         { Prog 3; Msg 'scanning Windows Update' }
        'resolve'      { Prog 6 }
        'download'     {
            $p = 10; if ($st.downloading -and $st.downloading.pct) { $p = 10 + 0.6 * [double]$st.downloading.pct }; Prog $p
            if ($st.downloading) { Msg ("downloading " + $st.downloading.kb + " (" + $st.downloading.total_mb + " MB)") }
        }
        'install'      {
            # stderr ONLY. dom0 renders stderr lines as live messages AND displays collected
            # stdout, so writing the same text to both makes every line appear twice in the
            # updater output - which is exactly what it did.
            Prog 75
            if ($st.installing) { Msg ("installing " + $st.installing.file) }
        }
        'purge'        { Prog 90; Msg 'removing what Windows keeps to go back (Windows.old, superseded components)' }
        'purge-owed'   { Prog 2; Msg 'first removing what the last update left to go back (Windows.old, superseded components)' }
        'done'         { break }
        'error'        { break }
    }
    # done/error are rendered below; scan-failed and skipped-* fall to the default branch there
    # ("update did not complete"), exactly as they did when the old bottom check caught them.
    if (Test-TerminalPhase $st.phase) { break }
}
# ---- WU-POLL-END

if (-not $st) { $Err.WriteLine('no status produced - update task never started'); exit 1 }
switch ($st.phase) {
    'done' {
        Prog 100
        # ADR-updater 20: the pass ended with the rollback purge; its result is its own line, never the updates' outcome.
        if ($st.PSObject.Properties.Name -contains 'purge_owed' -and $st.purge_owed) { $Err.WriteLine("rollback purge owed by the last update: $($st.purge_owed)") }
        if ($st.PSObject.Properties.Name -contains 'purge' -and $st.purge) { $Err.WriteLine("rollback purge: $($st.purge)") }
        if (@($st.available).Count -eq 0 -and -not $st.result) { Write-Output 'no updates available'; exit 100 }   # nothing OFFERED - `count` is what dom0 was told, which can be 0 with offers present (verified not installable)

        # A KB whose every .msu failed is a failed update and dom0 must hear about it, otherwise
        # this repeats the defect found in QWT's VMExec handler - reporting success regardless.
        # A deferred or informational row is NOT that (see the WU-OUTCOME region): the pass exits 0
        # and the staged reboot + boot scan carry the remainder.
        # After 100.0 every stderr line is shown as a message, so the outcome goes THERE - on
        # stdout it would only reach the log view, and the operator asked to see which updates
        # were installed.
        $outcome = Get-Outcome $st
        Write-OutcomeHead $outcome ([bool]$st.reboot_needed)
        if ($st.reboot_needed) {
            # An update that needs a reboot is not finished until it gets one, so the pass
            # commits it - for templates AND standalones alike (user direction 2026-08-13:
            # "we commit reboot if needed at the end of update ... it is user guided action
            # anyway, so no safeguard needed"). dom0 cannot do it for us: its restart machinery
            # is entirely template -> AppVM, and there is no restart-required marker a
            # StandaloneVM could carry.
            #
            # It also has to be a REBOOT, not a shutdown: Windows completes pending servicing
            # during BOOT. On a template, that boot is what commits the change to the template
            # root - shut down with the operation pending and it would instead replay inside
            # each AppVM's copy-on-write layer at every start and be discarded at every
            # shutdown, so the update would never land at all.
            #
            # Delayed 60 s so this rpc returns its result to dom0 first, and CHECKED: the first
            # version used Start-Process ... -EA SilentlyContinue, which scheduled nothing and said
            # nothing - the qube never rebooted, and the silenced error made it look like it had.
            # Until 2026-12-15 the delay was shutdown.exe's own /t 60, whose countdown is the
            # "you are about to be signed out" window; it is now the task below (no window).
            # NOTE what actually happens on Qubes: templates/libvirt/xen.xml sets
            # <on_reboot>destroy</on_reboot>, so a guest-initiated reboot DESTROYS the domain -
            # a qube can never restart itself, it can only end up halted. Measured: the qube sat
            # Halted for 4+ minutes after this call. Windows completes the pending servicing at
            # its NEXT boot, which is exactly what a template needs, so the outcome is right -
            # but the message must say "shutting down", not "rebooting", or it is a lie.
            # A qube that comes back to a sign-in screen is unreachable: with no interactive
            # session, qrexec service calls have nobody to run as, so dom0 cannot update it, run
            # apps in it, or read it. Windows servicing rewrites Winlogon values, so autologon
            # must be re-asserted HERE, before the reboot we are about to cause.
            $al = Join-Path $qtRootForAl 'qubes-rpc-services\ensure-autologon.ps1'
            $autologonOk = $true
            if (Test-Path $al) {
                foreach ($l in @(& $al 2>&1)) { if ($l -match '^(SET|WARN)') { $Err.WriteLine("autologon: $l") } }
                if ($LASTEXITCODE -eq 2) { $autologonOk = $false }
                elseif ($LASTEXITCODE -eq 3) {
                    # Exit 3 = the LSA probe itself failed; no finding either way. Rebooting is the
                    # deliberate choice - a probe fault must not withhold every dom0-driven update of
                    # an armed guest (ensure-autologon.ps1's contract) - but the choice is STATED, not
                    # implied by treating 3 like 0: if this qube does come back at a sign-in screen,
                    # this is the line that says autologon was never actually verified before the
                    # reboot, so the probe (not the password) is what gets diagnosed.
                    $Err.WriteLine('autologon UNVERIFIED (the LSA probe failed - see the autologon: WARN lines above) - rebooting anyway; a probe fault is not evidence the password is gone')
                }
            }
            if (-not $autologonOk) {
                # Rebooting now would leave the qube at a sign-in screen, where qrexec has nobody
                # to run as: no updates, no apps, no diagnostics until somebody logs in by hand.
                # A staged update is a smaller problem than an unreachable qube, so we stop here
                # and say so. The update completes at the next boot the operator chooses.
                $Err.WriteLine('NOT rebooting: autologon is not configured, so this qube would come back at a sign-in screen and be unreachable over qrexec')
                $Err.WriteLine('restart it yourself when convenient - the update completes during that boot')
                Write-Output 'reboot withheld: autologon not guaranteed'
                exit 0
            }
            # NO COUNTDOWN WINDOW (owner 2026-12-15: «we do not need "you are about to be signed out" window for dom0-driven
            # updates»). `shutdown.exe /r /t 60` showed the signed-in user exactly that; `/t 0` shows nothing. The 60 s that
            # let this rpc return to dom0 first are a one-shot SYSTEM task's sleep instead - a sleep, not a trigger time,
            # because the guest's wall clock moves by up to an hour under a pass (qubes-windows-update.ps1 WU-PASS-CLOCK) and a
            # trigger time could fire at once, under this very call. A task, not a child: a process this rpc starts dies with
            # its qrexec channel. The restart is issued FIRST and the task deletes itself after it (deleting a task may end
            # its running instance - unmeasured - so nothing that matters comes after the delete); a task left behind has
            # no trigger and is re-registered with -Force by the next pass. Principal and settings as purge-rollback.ps1's
            # task, measured working on 26300. /f IS EXPLICIT: Microsoft's shutdown page - "If the timeout period is greater
            # than 0, the /f parameter is implied" - so /t 60 forced apps closed and /t 0 alone would not; an unsaved
            # document would then hold the restart at "this app is preventing restart" instead of servicing completing.
            $rsTask = 'QubesUpdateRestart'
            $rsCmd = "ping -n 61 127.0.0.1 >nul & " +
                     "`"$env:windir\System32\shutdown.exe`" /r /f /t 0 /c `"Qubes: completing Windows update servicing`" & " +
                     "schtasks.exe /Delete /TN $rsTask /F >nul"
            $rsOk = $false; $rsWhy = ''
            try {
                $rsPr = New-ScheduledTaskPrincipal -UserId 'S-1-5-18' -LogonType ServiceAccount -RunLevel Highest
                $rsSt = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
                Register-ScheduledTask -TaskName $rsTask -Action (New-ScheduledTaskAction -Execute $env:ComSpec -Argument "/c $rsCmd") `
                    -Principal $rsPr -Settings $rsSt -Force -ErrorAction Stop | Out-Null
                Start-ScheduledTask -TaskName $rsTask -ErrorAction Stop
                $rsOk = ((Get-ScheduledTask -TaskName $rsTask -ErrorAction Stop).State -eq 'Running')
                if (-not $rsOk) { $rsWhy = 'the task is not running' }
            } catch { $rsWhy = $_.Exception.Message }
            if ($rsOk) {
                $Err.WriteLine('updates installed - this qube shuts down in 60 seconds; start it again and the update finishes during boot')
            } else {
                $Err.WriteLine("updates installed - RESTART REQUIRED, but scheduling it failed ($rsWhy) - restart this qube yourself")
            }
        }
        if ((Write-OutcomeTail $outcome) -ne 0) { exit 1 }
        # The last line dom0 collects: what Windows offered, what this pass did with it, and the number dom0 was told (`count`
        # is set where the pass reports over qubes.NotifyUpdates, so it IS that report). The verified-not-installable set is
        # named. Ends in a word, not a bare number (the WU-OUTCOME header's rule).
        $stg = @($outcome.ok | Where-Object { Test-RowStaged $_ ([bool]$st.reboot_needed) }).Count
        $unr = @($st.unroutable | Where-Object { $_ })
        $line = ('updates: ' + @($st.available).Count + ' offered; ' + ($outcome.ok.Count - $stg) + ' installed, ' + $stg + ' staged, ' +
                 $outcome.deferred.Count + ' deferred, ' + $outcome.info.Count + ' informational; dom0 is told ' + [int]$st.count + ' update(s) remain')
        if ($unr.Count) { $line += ' (not counted: ' + ($unr -join ', ') + ' - verified not installable from this guest)' }
        if ([int]$st.definitions_offered -gt 0) { $line += '; Defender definition updates are never counted' }
        # A PARTIAL SCAN MAKES THAT NUMBER A LOWER BOUND, and nothing said so. The pass records
        # St.scan_partial - the relay's give-up count at scan time, qubes-windows-update.ps1's own
        # guard on a scan that could only partly load the offer list - and NO reader in this tree read
        # it: not this script, not tools/, not the harness. So a scan that lost fetches printed its
        # count exactly like a complete one, and the operator had no way to tell an empty guest from an
        # unreachable catalogue. The report itself cannot carry the caveat: qubes.NotifyUpdates takes a
        # bare integer and that protocol is dom0's, not ours to change - so the admission goes where it
        # is read, on the line dom0 collects.
        $partial = 0
        if ((@($st.PSObject.Properties.Name) -contains 'scan_partial') -and $null -ne $st.scan_partial) { $partial = [int]$st.scan_partial }
        if ($partial -gt 0) { $line += ' (AT LEAST that many: the scan could not fully load the offer list - ' + $partial + ' fetch(es) given up on - so offers may be missing)' }
        Write-Output $line
        exit 0
    }
    'error' { Prog 100; $Err.WriteLine("update failed: " + $st.error); exit 1 }
    # A StandaloneVM without internet has no update source: nothing to update, as a Linux StandaloneVM without a netvm - never
    # an error (owner 2026-12-14). A StandaloneVM WITH internet runs the full pass and ends 'done' or 'error' above.
    'skipped-standalone' { Prog 100; Write-Output 'no updates available (StandaloneVM without internet: no update source)'; exit 100 }
    default { Prog 100; $Err.WriteLine("update did not complete (last phase: " + $st.phase + ")"); exit 1 }
}
