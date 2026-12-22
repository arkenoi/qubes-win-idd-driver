# qwt-report-death.ps1 - the ONE death reporter (docs/ADR-supervision.md 3): every unexpected death of a
# Qubes Windows Tools component, detected from the SYSTEM'S OWN RECORDS, reported to dom0 as an ACTION
# notification through the error-notify route, every death counted, none hidden by de-duplication.
#
# HOW IT IS RUN. The installer (Register-QwtDeathReporter) registers the SYSTEM task QwtDeathReporter with an
# EventTrigger whose XPath subscription covers, filtered to OUR components:
#   Application  1000 / 1001 (Application Error / Windows Error Reporting: a crash), .NET Runtime 1026
#                (an unhandled managed exception), and ids 4001-4004 of our source "Qubes Windows Tools"
#                (a supervisor's child exited unasked - the one death Windows cannot see; 4011-4014, the same
#                children ended by the system with their session, are recorded there and not subscribed),
#                and its 4021 / 4022 (not deaths: a degraded qrexec agent - QwtDeathDegradedIds below)
#   System       7031 / 7034 / 7023 / 7024 (Service Control Manager: a service of ours ended)
#   TaskScheduler/Operational  201 with a non-zero result other than 0x8007050B (an instance of ours the
#                shutdown reaped - QwtShutdownResultCodes below), 203 (a task of ours failed to launch) and
#                329 (Task Scheduler killed an instance of ours for exceeding its execution time limit - the
#                ONE record that says so: the 201 the same kill writes carries the reaped code above)
# The task hands this script ONLY the record's channel and EventRecordID (ValueQueries); the event is read
# back here with Get-WinEvent, so no event text ever travels through a command line.
#
# WHAT ONE DEATH IS. One death leaves several records: a crash is a 1000, then a 1001, then (for a service)
# a 7031; a managed crash is a 1026 then a 1000; a helper crash is our 4002 and the Task Scheduler's 201.
# A death is identified by (executable, pid) when the record carries a pid (1000, 4001-4004); a record that
# carries none attaches to the newest death of the same executable within QwtDeathWindowSec. Records that
# can only be a NEW death (7023/7024: an error exit; 203: a launch failure; 201 of a script task; 1026, the
# first record of a managed crash, whose 1000 then adopts its pid) always open one - with ONE exception
# (2026-10-07, docs/ADR-supervision.md 5): the GUI agent watchdog service ENDS ITSELF when the agent it started
# died, with its own service-specific code (QGA_SVC_EXIT_AGENT_DIED), so that the SCM's recovery restarts it;
# its 7024 with that code, and the 7031/7034 the SCM writes for that end, are records OF THE AGENT'S DEATH (the
# 4001) and join it - one notification per death - and open a death of their own only when no agent death is
# there to join. The per-boot ledger
# that holds this is keyed by the route's per-boot token (the volatile registry key qwt-notify-error.ps1
# and the agent share), so a reboot starts the count at 1.
#
# THE NOTIFICATION. Each NEW death is sent as component <machine id>, id death-<n> (n = this boot's death
# count), severity ACTION: a distinct id per death, so the route's once-per-(component, id)-per-boot rule
# cannot hide a second death; the route's cap of 8 per boot still bounds a crash storm. Past the cap - and
# whatever the route decides - every death is logged at ERROR here first, in qwt-deaths.log. The text has
# the ONE shape every sender uses (qwt-notify-error.ps1, the agent's notifyerr.h; rz39):
#   header   "<Human name> crashed / exited unexpectedly / ended by Windows / stopped answering / service stopped
#            with an error / task failed ..." - a short title, human names only, no codes, no file names, no counts
#   line 1   the effect and the action, short (owner 2026-11-17, "short and precise, no need for long sentences
#            and detailed explanations"): what restarts it or that nothing does, what is withheld meanwhile, what
#            the user can do
#   [line 2] only the update pass's own recorded error ("Pass error: ..."), a fact no table holds
#   last     the technical line: executable, pid, code WITH ITS MEANING in brackets, run time, "death n this
#            boot", the build that produced it (the route reads it from the installed gui-agent.exe - never a
#            timestamp, the guest clock is ~3 h off until a boot task corrects it), and ONE pointer: this log by
#            name, whose DEATH line carries the rest (the WER folder by prefix, the program's own log, the event
#            log and id) under "detail:". The meaning comes from the table of the code's SOURCE: the process
#            table for a crash's exception or a supervisor's exit code (plus the codes an executable documents),
#            the Windows-error table for the SCM's 7023, no table for a service-specific 7024 (the service
#            defines it), the task-result table for 201/203, and NO code at all for 329 (its record carries none
#            and the event itself is the cause). Never the process table for the others ("ended by
#            TerminateProcess" for a task result was rz39 defect 3).
# No window titles, no user data: every name in the text comes from the tables below, every number is
# parsed and re-rendered, the WER folder is named by its prefix (its hash would trip the route's redaction
# and tells a human nothing), and a .NET exception type the route would refuse is left out.
#
# Windows PowerShell 5.1 (no ternary, no ??, no && chains). Offline suite: tools/tests/death-reporter-test.ps1
# (identity, count, parsing), under pwsh on Linux; it dot-sources this file with $script:QwtDeathLibraryOnly = $true
# and the hooks below replaced.
param(
    [string]$Channel = '',
    [long]$RecordId = 0,
    [string]$EventXmlFile = '',     # the event's XML from a file instead of the log (offline use, tests)
    [switch]$CatchUp                # the boot pass: report the deaths whose notification never went out
)

# --- hooks (script scope; a test may set them before dot-sourcing) -----------------------------
if ($null -eq $script:QwtDeathLibraryOnly) { $script:QwtDeathLibraryOnly = $false }
if (-not $script:QwtDeathHelper) { $script:QwtDeathHelper = Join-Path $PSScriptRoot 'qwt-notify-error.ps1' }
if (-not $script:QwtDeathStateDir) {
    if ($env:ProgramData) { $script:QwtDeathStateDir = Join-Path $env:ProgramData 'Qubes\notify-errors' }
    else { $script:QwtDeathStateDir = '/tmp/qwt-notify-errors' }
}
if (-not $script:QwtDeathLogDir) { $script:QwtDeathLogDir = $null }   # $null = resolve LogDir from the registry
# The watermark is STATE, not a log, so it lives in <ProgramData>\Qubes (docs/ADR-logging.md, Decision 2026-11-01,
# item 5); $null = beside qwt-deaths.log, which is where it stays where there is no ProgramData (the offline suites).
if (-not $script:QwtDeathWatermarkDir) {
    if ($env:ProgramData) { $script:QwtDeathWatermarkDir = Join-Path $env:ProgramData 'Qubes' } else { $script:QwtDeathWatermarkDir = $null }
}
if (-not $script:QwtDeathWindowSec) { $script:QwtDeathWindowSec = 600 }
if (-not $script:QwtDeathAdoptSec) { $script:QwtDeathAdoptSec = 30 }
# OUR INSTALL DIRECTORY - where a crash record's faulting path must be for the crash to be ours. Resolved like the installer's
# Get-QwtBinDir (the registry's InstallDir), else from where this script lives (<install dir>\bin), else the default. A hard-coded
# default alone would refuse every crash of ours on an install in any other directory - a hidden death.
function Resolve-QwtDeathInstallDir {
    param([string]$RegistryDir, [string]$ScriptRoot)
    $dir = $null
    if ($RegistryDir) { $dir = $RegistryDir }
    elseif ($ScriptRoot) { $dir = ($ScriptRoot.TrimEnd('\', '/') -replace '[\\/][^\\/]+$', '') }   # the folder above bin, either separator
    if (-not $dir) { $dir = 'C:\Program Files\Qubes Tools' }
    return ($dir.TrimEnd('\') + '\')
}
function Get-QwtDeathRegistryInstallDir {
    foreach ($k in 'HKLM:\SOFTWARE\Invisible Things Lab\Qubes Tools', 'HKLM:\SOFTWARE\WOW6432Node\Invisible Things Lab\Qubes Tools') {
        try { $v = (Get-ItemProperty -LiteralPath $k -Name 'InstallDir' -ErrorAction SilentlyContinue).InstallDir; if ($v) { return [string]$v } } catch { }
    }
    return $null
}
if (-not $script:QwtDeathInstallDir) { $script:QwtDeathInstallDir = Resolve-QwtDeathInstallDir (Get-QwtDeathRegistryInstallDir) $PSScriptRoot }
# THE SCM'S RECOVERY SETTINGS of a service of ours, from the registry (what guest/health-check.ps1 reads): whether a restart is
# armed, after how long, and whether it also applies to an exit with an error (FailureActionsOnNonCrashFailures - without it the
# SCM restarts a service only after a crash). The text says what Windows will do, from this; $null = unreadable, and then it
# says "only if its recovery is armed" rather than guessing. A test replaces the probe.
if (-not $script:QwtDeathRecoveryProbe) {
    $script:QwtDeathRecoveryProbe = {
        param([string]$Key)
        if (-not $Key) { return $null }
        $k = "HKLM:\SYSTEM\CurrentControlSet\Services\$Key"
        if (-not (Test-Path -LiteralPath $k)) { return $null }
        $r = @{ restart = $false; delayMs = 0; onError = $false }
        $fa = (Get-ItemProperty -LiteralPath $k -Name 'FailureActions' -ErrorAction SilentlyContinue).FailureActions
        if ($fa -and $fa.Count -ge 20) {
            $n = [int][BitConverter]::ToUInt32($fa, 12)
            $off = [int][BitConverter]::ToUInt32($fa, 16)
            if ($n -gt 0 -and ($off + 8) -le $fa.Count -and [BitConverter]::ToUInt32($fa, $off) -eq 1) {   # SC_ACTION_RESTART first
                $r.restart = $true
                $r.delayMs = [int][BitConverter]::ToUInt32($fa, $off + 4)
            }
        }
        $flag = (Get-ItemProperty -LiteralPath $k -Name 'FailureActionsOnNonCrashFailures' -ErrorAction SilentlyContinue).FailureActionsOnNonCrashFailures
        if ($null -ne $flag) { $r.onError = ([int]$flag -eq 1) }
        return $r
    }
}

# --- the tables: what is OURS (kept in step with Register-QwtDeathReporter's subscription by
#     tools/tests/death-reporter-xpath-selftest.py) ------------------------------------------------
# executable -> component name for the route (its MACHINE ID: <= 24 chars of [a-z0-9-], the route's name rule)
$script:QwtDeathExes = @{
    'gui-agent.exe' = 'gui-agent'; 'gui-watchdog.exe' = 'gui-watchdog'; 'qubesdb-daemon.exe' = 'qubesdb-daemon'
    'qubesdb-cmd.exe' = 'qubesdb-cmd'; 'qrexec-agent.exe' = 'qrexec-agent'; 'qrexec-client-vm.exe' = 'qrexec-client-vm'
    'qrexec-wrapper.exe' = 'qrexec-wrapper'; 'network-setup.exe' = 'network-setup'; 'advertise-tools.exe' = 'advertise-tools'
    'clipboard-copy.exe' = 'clipboard-copy'; 'clipboard-paste.exe' = 'clipboard-paste'; 'file-receiver.exe' = 'file-receiver'
    'file-sender.exe' = 'file-sender'; 'get-image-rgba.exe' = 'get-image-rgba'; 'open-in-vm.exe' = 'open-in-vm'
    'open-url.exe' = 'open-url'; 'set-gui-mode.exe' = 'set-gui-mode'; 'vm-file-editor.exe' = 'vm-file-editor'
    'wait-for-logon.exe' = 'wait-for-logon'; 'relocate-dir.exe' = 'relocate-dir'; 'autologon.exe' = 'autologon'
    'wgcbroker.exe' = 'wgcbroker'; 'notifhost.exe' = 'notifhost'; 'etwproxy.exe' = 'etwproxy'
    'bind-dirs.exe' = 'bind-dirs'; 'qubesdb-read.exe' = 'qubesdb-read'
    'qubes-updates-relay.exe' = 'updates-relay'; 'qwtng-netsetup.exe' = 'qwtng-netsetup'
}
# executable -> its HUMAN NAME, what the header says ("The GUI agent crashed"); the agent's Event Log records
# (include/deathevent.h) and its own notifications (notifytexts.h) use the same names
$script:QwtDeathHuman = @{
    'gui-agent.exe' = 'GUI agent'; 'gui-watchdog.exe' = 'GUI agent watchdog'; 'qubesdb-daemon.exe' = 'QubesDB daemon'
    'qubesdb-cmd.exe' = 'QubesDB command tool'; 'qrexec-agent.exe' = 'Qubes RPC agent'; 'qrexec-client-vm.exe' = 'Qubes RPC client'
    'qrexec-wrapper.exe' = 'Qubes RPC command wrapper'; 'network-setup.exe' = 'network setup tool'; 'advertise-tools.exe' = 'tools advertiser'
    'clipboard-copy.exe' = 'clipboard copy tool'; 'clipboard-paste.exe' = 'clipboard paste tool'; 'file-receiver.exe' = 'file receiver'
    'file-sender.exe' = 'file sender'; 'get-image-rgba.exe' = 'icon exporter'; 'open-in-vm.exe' = 'open-in-VM handler'
    'open-url.exe' = 'URL opener'; 'set-gui-mode.exe' = 'GUI mode switch'; 'vm-file-editor.exe' = 'file editor handler'
    'wait-for-logon.exe' = 'logon waiter'; 'relocate-dir.exe' = 'directory relocator'; 'autologon.exe' = 'autologon tool'
    'wgcbroker.exe' = 'notification and menu capture helper'; 'notifhost.exe' = 'notification bridge'; 'etwproxy.exe' = 'ETW signal proxy'
    'bind-dirs.exe' = 'bind-dirs tool'; 'qubesdb-read.exe' = 'QubesDB reader'
    'qubes-updates-relay.exe' = 'updates relay'; 'qwtng-netsetup.exe' = 'PV NIC address applier'
}
# WHAT HAPPENS NEXT when one of ours dies, by executable - the supervisors' measured behaviour (watchdog.c, main.c,
# etwproxy.c); a service's answer comes from the SCM's recovery settings (below), a one-shot tool's is "nothing"
# (2026-10-07, docs/ADR-supervision.md 4-5: nothing of ours relaunches anything; Windows does, or nothing does)
# TERSE BY RULE (owner 2026-11-17 "short and precise, no need for long sentences and detailed explanations"; 2026-10-10 "too
# much prose"; 2026-10-09 "way too many words"): the effect and the action only, in a system message's style. What the lines
# used to explain, kept here: the watchdog service ends itself with QGA_SVC_EXIT_AGENT_DIED so the SCM's recovery restarts
# it after 5 s, then 15 s, then 60 s, and the restarted service launches a new agent; this qube's windows are gone from
# dom0 until then. Task Scheduler's restart-on-failure for the helpers retries only a launch that failed (measured
# 2026-11-13: a helper that ran and exited is not restarted, whatever its code) and the GUI agent relaunches nothing
# (docs/ADR-supervision.md 4-5), so a helper that died stays down until the GUI agent next starts - a qube restart, or
# the watchdog's restart of a dead agent - and the "up to three times" these lines promised never happened. The ETW proxy is relaunched only by the next GUI agent start, and
# toasts still reach dom0 through the bridge's two other sources meanwhile. The updates relay served an update pass
# whose network path is gone with it.
$script:QwtDeathNextByExe = @{
    'gui-agent.exe' = 'Restarts automatically. If the windows do not reopen, restart the qube.'
    'wgcbroker.exe' = 'Menus, modern apps and notifications do not reach dom0. Restart the qube.'
    'notifhost.exe' = 'Notifications show as plain windows. Restart the qube.'
    'etwproxy.exe' = 'Notifications still reach dom0.'
    'qubes-updates-relay.exe' = 'The running update pass fails.'
}
# the ETW signal proxy's rights failures (its exit codes 5 and 9): the agent parks it for the boot - a rights problem a
# relaunch cannot fix - and notifications still reach dom0 through the bridge's other two sources
$script:QwtDeathEtwParked = 'Not restarted this boot. Notifications still reach dom0.'
# A CHILD WINDOWS ENDED WITH ITS SESSION (exit 0x40010004, DBG_TERMINATE_PROCESS; the process table names the code). During a
# shutdown it is not a death and is suppressed (ConvertFrom-QwtDeathEvent; owner 2026-10-10 "suppress only on shutdown"). Outside
# one it is still a counted, escalated death, but the family's header and line 1 are false for it - "exited unexpectedly", and a Task
# Scheduler restart into a session that is going away. So it has its own: the header
# follows the agent's own record of this end (deathevent.h 4011-4014, "was ended by Windows when the session was torn down"), cut to
# the 60-character budget the route's suite holds every header to ('ended by Windows' is 16 characters; the longest human name leaves
# 19), and line 1 promises only what the next sign-in does - the watchdog service launches the agent at logon, the agent launches its
# helpers - never a restart into the ending session. notifytexts.h has no row for this event: its rows are the agent's own faults.
$script:QwtDeathSessionEndCode = [uint32]0x40010004L
$script:QwtDeathSessionEndWhat = 'ended by Windows'
# Line 1 says only what the next sign-in does (the header already says Windows ended it - owner 2026-10-10: a line that
# restates the header is prose): the watchdog service launches the agent at logon, the agent launches its helpers.
$script:QwtDeathNextSessionEnd = @{
    'gui-agent.exe' = 'Starts again at the next sign-in.'
    'wgcbroker.exe' = 'Starts again at the next sign-in.'
    'notifhost.exe' = 'Starts again at the next sign-in.'
    'etwproxy.exe'  = 'Starts again at the next sign-in.'
}
$script:QwtDeathNextSessionEndOther = 'Its step did not complete.'
# THE WATCHDOG SERVICE'S OWN EXIT CODES (agent/include/qga-exitcodes.h QGA_SVC_EXIT_*): the service ends itself for the SCM's
# recovery. 0x20514710 = the agent it started died (its 7024 is a record of the agent's 4001 death); 0x20514711 = the agent could
# not be launched at all (nothing ran: a death of the watchdog's own, the launch failure).
$script:QwtDeathWatchdogAgentDied = [uint32]0x20514710L
$script:QwtDeathWatchdogLaunchFailed = [uint32]0x20514711L
$script:QwtDeathWatchdogCodes = @{
    [uint32]0x20514710L = 'its GUI agent died'
    [uint32]0x20514711L = 'its GUI agent could not start'
}
# one-shot programs: the RPC handlers dom0 invokes, and the setup/boot-time tools
$script:QwtDeathRpcExes = @('clipboard-copy.exe', 'clipboard-paste.exe', 'file-receiver.exe', 'file-sender.exe', 'get-image-rgba.exe',
                            'open-in-vm.exe', 'open-url.exe', 'vm-file-editor.exe', 'set-gui-mode.exe', 'qrexec-client-vm.exe',
                            'qrexec-wrapper.exe', 'qubesdb-cmd.exe', 'qubesdb-read.exe')
$script:QwtDeathNextRpc = 'The request failed. Repeat it from dom0.'
$script:QwtDeathNextOneShot = 'Its step did not complete.'
# where each supervised child's own evidence is (the technical line), beyond this log and the event record
$script:QwtDeathLogHints = @{
    'gui-agent.exe' = 'the gui-agent and watchdog logs in {0}'
    'wgcbroker.exe' = 'gui-agent log lines QGABROKEREXIT and QGABROKERDIED in {0}'
    'notifhost.exe' = 'bridge.log in {0}'
    'etwproxy.exe' = 'etw-proxy.log and gui-agent log line ETWPROXYSUP in {0}'
}
$script:QwtDeathLogHintHung = 'gui-agent log lines QGABROKERHUNG and QGABROKERDIED in {0}'
# OUR MANAGED executables (compiled on the guest from C#): the only ones a .NET Runtime 1026 can be ours for - a 1026 carries no path,
# so a foreign .NET program that shares one of our generic names (autologon.exe, bind-dirs.exe ...) must not count
$script:QwtDeathManagedExes = @('qubes-updates-relay.exe', 'qwtng-netsetup.exe')
# service DISPLAY name (what the SCM's param1 carries) -> executable
$script:QwtDeathServices = @{
    'QubesDB daemon' = 'qubesdb-daemon.exe'; 'Qubes RPC agent' = 'qrexec-agent.exe'
    'Qubes GUI agent watchdog' = 'gui-watchdog.exe'; 'Qubes PV NIC address applier' = 'qwtng-netsetup.exe'
}
# service DISPLAY name -> its service key (the recovery settings live under it)
$script:QwtDeathServiceKeys = @{
    'QubesDB daemon' = 'QdbDaemon'; 'Qubes RPC agent' = 'QrexecAgent'
    'Qubes GUI agent watchdog' = 'QubesGuiWatchdog'; 'Qubes PV NIC address applier' = 'QwtngNetSetup'
}
# what a service's absence means (line 1, after what Windows does)
$script:QwtDeathServiceImpact = @{
    'qrexec-agent.exe' = 'dom0 cannot reach the qube until then'
    'qubesdb-daemon.exe' = 'Qubes RPC cannot run until then'
    'gui-watchdog.exe' = 'the GUI agent is unsupervised until then'
    'qwtng-netsetup.exe' = 'a new PV NIC gets no address until then'
}
# tasks whose action IS a helper of ours (its 201 is another record of the helper's death)
$script:QwtDeathHelperTasks = @{ '\Qubes-WgcBroker' = 'wgcbroker.exe'; '\Qubes-NotifBridge' = 'notifhost.exe' }
# tasks whose action is a script of ours (a non-zero 201 or a 203 is a death of its own)
$script:QwtDeathScriptTasks = @('\QubesPvNic', '\QubesPvNicRearm', '\QubesNetworkReapply', '\QubesQuietDesktopGuard',
                                '\QubesAutologonGuard', '\QubesWindowsUpdateScan', '\QubesWindowsUpdateRun',
                                '\QubesWindowsUpdateDownload', '\QwtImprovedSetup', '\QubesUpdatesRelay', '\QubesWindowsUpdateHint',
                                '\QubesAppVmIdentity')
# each script task's MACHINE ID (the route component, in the same style as the executables'), its HUMAN NAME, and what its
# failure means (line 1) - from the tasks' own registrations (their <Description>), cut to the consequence (owner
# 2026-10-10). What the lines used to carry: QubesPvNic's log is <LogDir>\pvnic-boot.ps1-<yyyyMMdd>.log and names the step, and a
# failure can also be a previous session's shutdown re-arm of the unplug latch not completing; QubesPvNicRearm fails only
# when a registry write returned an error (a run the shutdown itself ENDED is not reported - result 267014 is ignored for
# every task - and the next boot judges that from the re-arm stamp); the autologon guard's miss shows after an update or
# a sign-out, as a sign-in screen seamless mode cannot show; the setup task's own log says where it stopped.
$script:QwtDeathTaskNames = @{
    '\QubesPvNic'                 = @{ id = 'pvnic';           human = 'PV NIC setup task';             impact = 'The network may stay unconfigured.' }
    '\QubesPvNicRearm'            = @{ id = 'pvnic-rearm';     human = 'PV NIC re-arm task';            impact = 'The next boot''s PV NIC binding is at risk.' }
    '\QubesNetworkReapply'        = @{ id = 'network-reapply'; human = 'network re-apply task';         impact = 'The new interface has no network configuration.' }
    '\QubesQuietDesktopGuard'     = @{ id = 'quiet-desktop';   human = 'quiet-desktop guard task';      impact = 'Windows may show its consumer nags this boot.' }
    '\QubesAppVmIdentity'         = @{ id = 'appvm-identity';  human = 'AppVM identity task';           impact = 'This AppVM may show its template''s machine identifiers.' }
    '\QubesAutologonGuard'        = @{ id = 'autologon-guard'; human = 'autologon guard task';          impact = 'After a sign-out the qube may stop at the sign-in screen.' }
    '\QubesWindowsUpdateScan'     = @{ id = 'update-scan';     human = 'Windows Update scan task';      impact = 'dom0 gets no fresh update count.'; action = 'scan'; scheduled = $true }
    '\QubesWindowsUpdateRun'      = @{ id = 'update-run';      human = 'Windows Update install task';   impact = 'The dom0 update run fails.'; action = 'full' }
    '\QubesWindowsUpdateDownload' = @{ id = 'update-download'; human = 'Windows Update download task';  impact = 'The dom0 update run fails.'; action = 'download' }
    '\QwtImprovedSetup'           = @{ id = 'qwt-setup';       human = 'Qubes Tools setup task';        impact = 'The install may be unfinished.' }
    '\QubesWindowsUpdateHint'     = @{ id = 'update-hint';     human = 'Windows Update hint task';      impact = 'dom0 is not told what Windows found for the template.' }
    '\QubesUpdatesRelay'          = @{ id = 'updates-relay';   human = 'template updates relay';        impact = 'winget and Windows Update on this template have no proxy until the next update pass starts the relay.' }
}
# THE UPDATE PASS'S OWN REASON (findings/issues.md WUSCANTASKFAILSANDLOGSNOTHING; GWeck's post 175, docs/GWECK-STATUS.md 28(f)).
# An update pass that ends on an error it caught exits 1 - Task Scheduler's 0x80070001, which names no cause - after writing the
# reason to its status file in the same second: qubes-windows-update.ps1's main catch publishes phase 'error' in its finally,
# and the transport-loss path writes 'scan-failed'. His 4.3.37/.38 scan task failed with 0x80070001 on every boot and the
# reason never reached him or us. It is used only when the status was written by THIS run: the -Action the dying task registers
# (the rows above; install-updater-agent.ps1 registers Scan 'scan', Run 'full', Download 'download'), that phase, a non-empty
# error, and a stamp at most QwtDeathUpdateStatusSec before the record and a few seconds after it. The file is one for every pass:
# a pass that died without saving (the trap) leaves an earlier pass's status, and a refusal it could not record exits 1 over the
# HOLDER's status - neither says anything about this failure, and the generic cause stands.
$script:QwtDeathUpdateStatusFile = 'C:\ProgramData\Qubes\update-status.json'
$script:QwtDeathUpdateStatusSec = 120
function Get-QwtDeathUpdateReason {
    param([Parameter(Mandatory)]$Death)
    try {
        if (-not ($Death.task -and $script:QwtDeathTaskNames.ContainsKey($Death.task))) { return $null }
        $want = "$($script:QwtDeathTaskNames[$Death.task].action)"
        if (-not $want) { return $null }
        $st = Get-Content -LiteralPath $script:QwtDeathUpdateStatusFile -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        $names = @($st.PSObject.Properties.Name)
        if (-not ($names -contains 'action' -and $names -contains 'phase' -and $names -contains 'error' -and $names -contains 'ts')) { return $null }
        if ("$($st.action)" -ne $want) { return $null }
        if ("$($st.phase)" -notin @('error', 'scan-failed')) { return $null }
        $err = ("$($st.error)" -replace '\s+', ' ').Trim()
        if (-not $err) { return $null }
        # The stamp is (Get-Date).ToString('s'): local, no zone. pwsh 7's ConvertFrom-Json hands it back as a DateTime, Windows
        # PowerShell 5.1 leaves it a string - so both go through 's', as the updater and wu-update.ps1 read it (prevTs, Format-Ts).
        $tsText = "$($st.ts)"
        if ($st.ts -is [datetime]) { $tsText = $st.ts.ToString('s') }
        $ts = [datetime]::MinValue
        if (-not [datetime]::TryParseExact($tsText, 'yyyy-MM-ddTHH:mm:ss', [Globalization.CultureInfo]::InvariantCulture,
                                           [Globalization.DateTimeStyles]::AssumeLocal, [ref]$ts)) { return $null }
        # Not wu-update.ps1's "since this run started": that handler started the pass and knows when. Task Scheduler's record
        # names no start, and the error status is written in the pass's finally, seconds before the exit the record reports.
        $age = ([datetime]$Death.time).ToUniversalTime() - $ts.ToUniversalTime()
        if ($age.TotalSeconds -lt -5 -or $age.TotalSeconds -gt $script:QwtDeathUpdateStatusSec) { return $null }
        if ($err.Length -gt 160) { $err = $err.Substring(0, 157) + '...' }
        $cause = "Pass error: $err"
        # the route refuses a whole notification whose text it would redact: a reason it would refuse must not silence the death
        if ((Get-Command Get-QwtNotifyRedactReason -ErrorAction SilentlyContinue) -and (Get-QwtNotifyRedactReason $cause)) { return $null }
        return $cause
    } catch {
        return $null
    }
}
# our own source: event id -> the supervisor that wrote it (include/deathevent.h)
$script:QwtDeathSupervisorIds = @{ 4001 = 'the GUI agent watchdog'; 4002 = 'the GUI agent'; 4003 = 'the GUI agent'; 4004 = 'the GUI agent' }
# OUR SOURCE'S TWO DEGRADED STATES (docs/ADR-qrexec.md 3, points 1 and 2; winutils include/log.h): not deaths. Each is
# written ONCE PER BOOT by the process that met it, and sent to dom0 as an ACTION notice whose line 1 is the owner's words
# (2026-11-28). Any program may write under this source, so nothing in the record reaches the notice unchecked: the writer
# must be one this table names, and the detail must have that writer's own shape - ASCII digits, and one of the two
# pipes the writers serve (core-agent qrexec-agent.h TRIGGER_PIPE_NAME, qubesdb.h QDB_DAEMON_LOCAL_PATH) - or it is
# left out. A record forged with a named writer still takes that writer's notice for the boot. The notice id is
# CONSTANT and the component is the writer, so the route's once-per-(component, id)-per-boot rule absorbs a second record
# of one writer in a boot; the writer's once-per-process fallback (its per-boot key could not be made) can still give
# one notice per writer - for 4022, at most one each from the qrexec agent and the QubesDB daemon.
$script:QwtDeathDegradedIds = @{
    4021 = @{ id = 'calls-untracked'; writers = @('qrexec-agent'); what = 'call table is full'
              next = 'Calls are stuck and no longer tracked, and the qube should be restarted.'
              detail = '^(?<v>[0-9]{1,4} of [0-9]{1,4} slots in use)$' }
    4022 = @{ id = 'call-refused'; writers = @('qrexec-agent', 'qubesdb-daemon'); what = 'refused a call'
              next = 'The qube is out of memory and refused a call made inside it.'
              detail = '^pipe \\\\\.\\pipe\\(?<p>qrexec_trigger|qubesdb\.sock): (?<v>no (memory|thread) for the client''s handshake)$' }
}

# --- the code tables, ONE PER SOURCE (the meaning of a code depends on who reports it) --------------
$script:QwtDeathCodeTables = @{
    # a process exit or exception code: a crash record's exception, a supervisor's exit code
    process = @{
        [uint32]0xC0000005L = 'an access violation'
        [uint32]0xC0000409L = 'stack buffer overrun or fast-fail'
        [uint32]0xC0000374L = 'heap corruption'
        [uint32]0xC00000FDL = 'a stack overflow'
        [uint32]0xC0000017L = 'out of memory'
        [uint32]0xC000001DL = 'an illegal instruction'
        [uint32]0xC0000094L = 'an integer divide by zero'
        [uint32]0xC0000096L = 'a privileged instruction'
        [uint32]0xC0000008L = 'an invalid handle'
        [uint32]0xC0000420L = 'an assertion failure'
        [uint32]0xE06D7363L = 'an unhandled C++ exception'
        [uint32]0xE0434352L = 'an unhandled .NET exception'
        [uint32]0xC000013AL = 'Ctrl-C or console closed'
        [uint32]0xC0000142L = 'a DLL failed to initialize'
        [uint32]0xC0000135L = 'a DLL was not found'
        [uint32]0 = 'a clean exit'   # the header already says it was unasked ("exited unexpectedly")
        [uint32]1 = 'killed, or its own failure exit'   # 1 is what TerminateProcess imposes, and a program's own failure exit
        # 0x40010004 DBG_TERMINATE_PROCESS: what Windows imposes on every process of a session it tears down (sign-out, shutdown) -
        # the commonest exit code at shutdown, and one no program returns for itself. The agent records such an end under 4011-4014
        # since cd73a56; a 4001-4004 that an older binary wrote, which -CatchUp replays on an upgraded guest, must still name it.
        # the "not by a fault of its own" the meaning used to add is reassurance (owner 2026-10-10); the header says who ended it
        [uint32]0x40010004L = 'session teardown'
    }
    # a Windows error the Service Control Manager reports (event 7023: the service ended with this error)
    win32 = @{
        [uint32]2 = 'a file was not found'; [uint32]3 = 'a path was not found'; [uint32]5 = 'access denied'
        [uint32]6 = 'an invalid handle'; [uint32]8 = 'not enough memory'; [uint32]32 = 'a sharing violation'
        [uint32]87 = 'an invalid parameter'
        [uint32]1053 = 'the service did not respond in time'
        [uint32]1056 = 'an instance of the service is already running'; [uint32]1058 = 'the service is disabled'
        [uint32]1060 = 'the service does not exist'; [uint32]1062 = 'the service has not been started'
        [uint32]1067 = 'the process terminated unexpectedly'; [uint32]1068 = 'a service it depends on failed to start'
        [uint32]1069 = 'the service could not log on'; [uint32]1115 = 'a system shutdown is in progress'
        [uint32]1450 = 'Xen grant table exhausted; only a reboot clears it'
        [uint32]1460 = 'the operation timed out'; [uint32]1722 = 'the RPC server is unavailable'
        [uint32]10054 = 'the connection was reset by the peer'
    }
    # a Task Scheduler result (events 201/203): HRESULTs, the scheduler's own codes, a script task's own exit code
    task = @{
        [uint32]0x80070002L = 'the file was not found'; [uint32]0x80070005L = 'access denied'
        [uint32]0x80070420L = 'an instance of the task is already running'
        [uint32]0x800710E0L = 'the operator or administrator refused the request'
        [uint32]0x80070569L = 'the account is not granted this logon type'
        [uint32]0x8007052EL = 'the account could not log on'
        [uint32]0x8007010BL = 'the working directory is invalid'
        [uint32]0x41301 = 'the task is currently running'; [uint32]0x41303 = 'the task has not yet run'
        [uint32]0x41306 = 'the last run was ended by Task Scheduler'
        [uint32]1 = 'script failure or unhandled error'
    }
}
# HRESULT_FROM_WIN32(1): event 201 records a script's exit code 1 as 0x80070001, so it means what code 1 means. Its Win32
# text, 'incorrect function', is what every scan-task notice on the reporter's 4.3.37/.38 said, and it named no cause at all.
$script:QwtDeathCodeTables['task'][[uint32]0x80070001L] = $script:QwtDeathCodeTables['task'][[uint32]1]
# exit codes an executable of ours documents (the process table's per-executable refinement)
$script:QwtDeathExeCodes = @{
    'notifhost.exe' = @{ [uint32]2 = 'notification access denied'
                         [uint32]3 = 'listener start threw' }
    'etwproxy.exe'  = @{ [uint32]5 = 'trace access was denied'
                         [uint32]7 = 'the trace consumer could not be opened'
                         [uint32]8 = 'its pipe could not be created'
                         [uint32]9 = 'run under an account that is not SYSTEM' }
}

# --- the route (qwt-notify-error.ps1, shipped next to this file) -------------------------------
if (-not (Get-Command Send-QwtError -ErrorAction SilentlyContinue)) {
    if (Test-Path -LiteralPath $script:QwtDeathHelper) { . $script:QwtDeathHelper }
}
# the technical line's shape is the route's (Format-QwtNotifyTechLine); without the route nothing is notified, but the
# log line is still formed - the same shape, so the two cannot drift
if (-not (Get-Command Format-QwtNotifyTechLine -ErrorAction SilentlyContinue)) {
    function Format-QwtNotifyTechLine {
        param([string]$Subject, [long]$ProcessId = 0, [string]$Code = '', [string]$Ran = '', [string]$Count = '', [string]$Evidence)
        $t = $Subject
        if ($ProcessId -gt 0) { $t += " pid $ProcessId" }
        if ($Code) { $t += "; $Code" }
        if ($Ran) { $t += "; ran $Ran" }
        if ($Count) { $t += "; $Count" }
        # the route resolves the installed build (Get-QwtNotifyBuild); without the route none is known, and the line says so
        return "$t; build unknown; log: $Evidence"
    }
}

# --- our own log: ERROR for every death, before anything else --------------------------------
function Get-QwtDeathLogDir {
    if ($script:QwtDeathLogDir) { return $script:QwtDeathLogDir }   # a test hook, or a previous call, already decided
    # THE ONE RULE, ASKED, NOT COPIED (docs/ADR-logging.md 1): log.ps1's Get-QwtLogDir, installed beside this script, which
    # asks windows-utils' LogGetDirectory - log.c's LogResolveDir: the configured LogDir, else Q:\Qubes Logs (made when
    # missing), else <SystemDrive>\Qubes Logs. The system drive is for a qube with no private volume (owner 2026-11-28:
    # «the fallback to C: exists not for qubes without log dir but for qubes without private volume»). This used to be the
    # reporter's own copy - LogDir, else %ProgramData%\Qubes - and then LogDir, else Q:\Qubes Logs with no last step.
    # A child scope, the way the scripts that need only the directory ask it (guest/wu-*.ps1); the scripts that log
    # through log.ps1 dot-source it whole. Its functions do not land in this script.
    # NO ANSWER IS AN ERROR, NEVER A FALLBACK: there is no rule of this script's own behind log.ps1's. A log.ps1 missing
    # from bin is a PACKAGING FAILURE - Register-QwtDeathReporter copies it there from the payload - and one that throws or
    # answers none is as broken. Each is said at ERROR on stderr, and kept as the reason Write-QwtDeathLog gives for every
    # line this run then loses, so the copy of that line in the Application log (event 4031) names it too.
    $dir = $null
    $why = $null
    $sink = Join-Path (Split-Path -Parent $script:QwtDeathHelper) 'log.ps1'   # bin, beside the route ($PSScriptRoot is $null in a function)
    if (-not (Test-Path -LiteralPath $sink -PathType Leaf)) {
        $why = "log.ps1 is MISSING from $(Split-Path -Parent $sink) - a packaging failure: the installer copies it there, beside this script"
    } else {
        try { $dir = [string](& { param($p) . $p; Get-QwtLogDir } $sink) } catch { $why = "log.ps1 ($sink) threw when asked: $($_.Exception.Message)" }
        if (-not $why -and -not $dir) { $why = "log.ps1 ($sink) answered no directory" }
    }
    if ($why) {
        $script:QwtDeathLogDirWhy = "no log directory, ERROR: $why"
        try { [Console]::Error.WriteLine("qwt-report-death: ERROR no log directory - $why") } catch { }
        return $null
    }
    # ITS NOTE TOO (docs/ADR-logging.md 1): '' when LogDir held, else every step that failed and where the log goes - the
    # line Write-QwtDeathLog puts first. log.ps1 leaves it in $global:QwtLogDirNote, the answer it documents for that.
    $script:QwtDeathLogDirNote = [string](Get-Variable -Name QwtLogDirNote -Scope Global -ValueOnly -ErrorAction SilentlyContinue)
    $script:QwtDeathLogDir = $dir
    return $dir
}
# A RECORD'S STRINGS ARE ANY PROGRAM'S TEXT (owner 2026-11-28: "sanitize writer names"). Three rules, each in one place:
# - A name matched against one of this file's tables is carried as the TABLE's own string, picked by an exact comparison:
#   printable ASCII only, then OrdinalIgnoreCase. Never by -contains / -in / -eq: those compare linguistically, where a soft
#   hyphen or a zero-width character weighs nothing, so 'qrexec-ag<U+00AD>ent' -contains-matches 'qrexec-agent'.
# - A record field rendered into a notice passes a case-sensitive (-cmatch) gate of explicit ASCII classes ending in \z:
#   -match ignores case, and then [A-Za-z] takes U+212A KELVIN SIGN for 'k'; \d takes any script's digits.
# - Every line Write-QwtDeathLog writes is printable ASCII: ConvertTo-QwtDeathPrintable writes every other UTF-16 code
#   unit as \uXXXX and bounds the length. The notices are not escaped: their own text (an updater's localized error) is
#   no record's, and the route measures what it is given.
function Get-QwtDeathTableName {
    param([string]$Name, [object[]]$Names)
    if (-not $Name -or $Name -cnotmatch '^[\x20-\x7E]{1,260}\z') { return $null }   # \z: '$' also matches before a final LF
    foreach ($n in $Names) { if ([string]::Equals([string]$n, $Name, [StringComparison]::OrdinalIgnoreCase)) { return [string]$n } }
    return $null
}
# -Hash escapes '#' too. The bound counts output characters, and an escape is never split, so a text may end up to 5 over;
# a text that is cut then gains its '...(+n chars)' trailer, 12 more plus the digits of n (13 to 22).
function ConvertTo-QwtDeathPrintable {
    param([string]$Text, [int]$Max = 4000, [switch]$Hash)
    if (-not $Text) { return '' }
    if ($Text.Length -le $Max -and $Text -cmatch '^[\x20-\x7E]*\z' -and -not ($Hash -and $Text.Contains('#'))) { return $Text }
    $sb = New-Object System.Text.StringBuilder
    $i = 0
    while ($i -lt $Text.Length -and $sb.Length -lt $Max) {
        $c = [int]$Text[$i]
        if ($c -ge 0x20 -and $c -le 0x7E -and -not ($Hash -and $c -eq 0x23)) { [void]$sb.Append($Text[$i]) } else { [void]$sb.AppendFormat('\u{0:x4}', $c) }
        $i++
    }
    if ($i -lt $Text.Length) { [void]$sb.AppendFormat('...(+{0} chars)', $Text.Length - $i) }
    return $sb.ToString()
}
# A record's free text for a log line (a foreign name, a detail, an exception message that quotes the record): printable
# ASCII as it is, except '#', escaped like everything else - record text must not be able to spell the 'DEATH #n NEW' and
# 'DEATH #n notified' lines Test-QwtDeathLoggedRecord reads back, which it matches anywhere in a line.
function Format-QwtDeathForeign {
    param([string]$Text, [int]$Max = 64)
    return (ConvertTo-QwtDeathPrintable $Text $Max -Hash)
}
# A writer our source's degraded records do not name: never its text, only its length and first 16 UTF-16 code units.
function Format-QwtDeathCodePoints {
    param([string]$Text)
    $cps = @(); foreach ($ch in ([string]$Text).ToCharArray() | Select-Object -First 16) { $cps += ('U+{0:X4}' -f [int]$ch) }
    return "length $(([string]$Text).Length): $($cps -join ' ')"
}
function Write-QwtDeathLog {
    param([string]$Level, [string]$Message)
    $Message = ConvertTo-QwtDeathPrintable $Message
    $ts = [DateTime]::UtcNow.ToString('yyyy-MM-dd HH:mm:ss')
    $line = '{0} [{1}] {2}' -f $ts, $Level, $Message
    try { Write-Host $line } catch { }
    # ERROR lines also go to dom0 through the qube's PV console, before the file write so a directory that cannot be
    # written does not hold them back: log.ps1's QwtConsoleLine, beside this script, called in a child scope as
    # Get-QwtDeathLogDir asks it. Nothing in it may throw out of the logger.
    if ($Level -eq 'ERROR') {
        try {
            $sink = Join-Path (Split-Path -Parent $script:QwtDeathHelper) 'log.ps1'
            if (Test-Path -LiteralPath $sink) { & { param($p, $l) . $p; QwtConsoleLine 'qwt-report-death' $l } $sink $line }
        } catch { }
    }
    # ONE DESTINATION, the one rule's (Get-QwtDeathLogDir), created when it is missing. There was a second one,
    # %ProgramData%\Qubes, for a line the first directory refused - a second rule. A folder that cannot be made or
    # written, or no directory at all, leaves the line in Windows' own record of the death only, and the stderr line
    # below says so.
    $dir = Get-QwtDeathLogDir
    if (-not $dir) {
        $why = $script:QwtDeathLogDirWhy   # what log.ps1 did not do - Get-QwtDeathLogDir keeps it on every path that returns none
    } else {
        try {
            # -ErrorAction Stop: without it the failure is non-terminating and the append throws
            # instead, which still reaches the catch but makes the reason unreadable.
            if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force -ErrorAction Stop | Out-Null }
            $file = Join-Path $dir 'qwt-deaths.log'
            # THE FIRST LINE NAMES THE STEP THAT FAILED (docs/ADR-logging.md 1). When log.ps1 answered with a fallback, the
            # first line this run writes here is its note, under the marker log.c and log.ps1 write it with and at their
            # WARN, once per run as log.ps1 writes it once per process. Marked written before the append: a note that
            # cannot be appended fails this line too, and the next line is not held back by a second try.
            if ($script:QwtDeathLogDirNote -and -not $script:QwtDeathLogDirNoted) {
                $script:QwtDeathLogDirNoted = $true
                $note = '{0} [WARN] QWTLOGDIRFALLBACK {1}' -f $ts, (ConvertTo-QwtDeathPrintable $script:QwtDeathLogDirNote)
                [IO.File]::AppendAllText($file, $note + "`r`n", [Text.Encoding]::UTF8)
            }
            [IO.File]::AppendAllText($file, $line + "`r`n", [Text.Encoding]::UTF8)
            return
        } catch { $why = "$dir could not be written: $($_.Exception.Message)" }
    }
    # The only remaining exit, and it says the line was LOST rather than dropping it in silence. stderr alone reaches
    # nobody: the SYSTEM task's action has no redirection and Task Scheduler discards both streams. So the line also goes
    # to the Application log, under the source the installer registers (Register-QwtEventSource), as event 4031 - outside
    # every id the reporter subscribes to (4001-4004, 4021-4022), so it is never read back as a death and a reporter that
    # cannot write its log cannot launch itself.
    $lost = "qwt-report-death: line LOST ($why): $line"
    try { [Console]::Error.WriteLine($lost) } catch { }
    try { [Diagnostics.EventLog]::WriteEntry('Qubes Windows Tools', $lost, [Diagnostics.EventLogEntryType]::Error, 4031) } catch { }
}

# --- parsing helpers -----------------------------------------------------------------------------
# "0x1a2c", "1460", "3221226505", "-1073741819", "%%1460", "1460 (0x5b4)" -> [uint32], or $null. The
# RADIX IS THE CALLER'S: the crash record's code/pid/start fields are hex without a prefix ("c0000409",
# but also "40000015"), so those callers pass -Hex; the SCM's and Task Scheduler's fields are decimal.
function ConvertTo-QwtDeathUInt32 {
    param([string]$Text, [switch]$Hex)
    if (-not $Text) { return $null }
    $t = ($Text.Trim() -replace '^%+', '')
    if ($t -match '^0[xX]([0-9A-Fa-f]{1,8})\b') { try { return [uint32]([Convert]::ToUInt32($Matches[1], 16)) } catch { return $null } }
    if ($Hex) {
        if ($t -match '^([0-9A-Fa-f]{1,8})\b') { try { return [uint32]([Convert]::ToUInt32($Matches[1], 16)) } catch { return $null } }
        return $null
    }
    if ($t -match '^(-?\d{1,10})\b') {
        try {
            $v = [long]$Matches[1]
            if ($v -lt 0) { $v += 4294967296 }
            if ($v -ge 0 -and $v -le 4294967295) { return [uint32]$v }
        } catch { }
        return $null
    }
    return $null
}
# an exception code (NTSTATUS error severity, or a customer-bit exception such as 0xE06D7363): a crash, whoever reports the number
function Test-QwtDeathExceptionCode {
    param($Code)
    if ($null -eq $Code) { return $false }
    return (([uint32]$Code -band [uint32]0xC0000000L) -eq [uint32]0xC0000000L)
}
# the meaning of a code FROM ITS SOURCE'S TABLE: process (with the executable's own codes first), win32, service (none of ours:
# the service defines it), task (a crash code in a task result is the program's exit status, said as such)
function Get-QwtDeathCodeMeaning {
    param($Code, [string]$Source = 'process', [string]$Exe = '')
    if ($null -eq $Code) { return '' }
    $c = [uint32]$Code
    if ($Source -eq 'service') { return '' }
    if ($Source -eq 'process' -and $Exe -and $script:QwtDeathExeCodes.ContainsKey($Exe) -and $script:QwtDeathExeCodes[$Exe].ContainsKey($c)) { return $script:QwtDeathExeCodes[$Exe][$c] }
    $table = $script:QwtDeathCodeTables[$Source]
    if ($Source -eq 'task' -and (Test-QwtDeathExceptionCode $c)) {
        $m = $script:QwtDeathCodeTables['process'][$c]
        if ($m) { return "program crashed: $m" }
        return 'program crashed'
    }
    if ($null -eq $table) { return '' }
    $m = $table[$c]
    if ($m) { return $m }
    return ''
}
# "<kind> <code>[ (<meaning>)]": hex (0x%08X) for a large code, decimal for a small one; "<kind> unknown" for none. With
# -Source, the meaning from that SOURCE's table follows in brackets, its leading article dropped - the code and its meaning in
# one place, the technical line (owner 2026-11-17, "short and precise"). A code the table does not know gets no meaning, never
# a guess; the event record has the detail.
function Format-QwtDeathCode {
    param($Code, [string]$Kind = 'code', [string]$Source = '', [string]$Exe = '')
    if ($null -eq $Code) { return "$Kind unknown" }
    $c = [uint32]$Code
    $txt = $null
    if ($c -ge 0x10000) { $txt = ('0x{0:X8}' -f $c) } else { $txt = "$c" }
    $m = ''
    if ($Source) { $m = "$(Get-QwtDeathCodeMeaning $Code $Source $Exe)" -replace '^(an?|the) ', '' }
    if ($m) { return "$Kind $txt ($m)" }
    return "$Kind $txt"
}
function Format-QwtDeathRun {
    param($Ms)
    if ($null -eq $Ms) { return '' }
    $ts = [TimeSpan]::FromMilliseconds([double]$Ms)
    return ('{0}:{1:00}:{2:00}' -f [int][Math]::Floor($ts.TotalHours), $ts.Minutes, $ts.Seconds)
}
# --- was this task instance ENDED, and was it ended because the system was going down? ----------
#
# Task Scheduler logs event 111 (InstanceId) when it TERMINATES a running instance, and the
# accompanying 201 then carries whatever the killed process left behind - a non-zero code that
# looks exactly like a failure. Measured 2026-10-07 on a faithful reproduction of the reporter's
# case: \QubesWindowsUpdateScan 201 ResultCode 2147943691 (0x8007050B) at 20:35:38 with a 111 for
# the same instance {2f1ee488-...} at the same second, because the guest was shut down while the
# scan was running. dom0 was told "The Windows Update scan task failed" about a scan that was
# working and was stopped.
#
# 267014 is already ignored for every task on exactly this principle - "a stop that was asked for,
# not a death" - and the PV NIC re-arm note says the same. But 111 MUST NOT be ignored blindly:
# Task Scheduler also raises it when a task exceeds its ExecutionTimeLimit, and with the scan's
# budget now at PT2H (it was PT20M, which was measured to be too short for a first scan after
# servicing) hitting that limit means a genuine two-hour hang. Ignoring that would conceal a real
# failure, which is not a fix.
#
# So the discriminator is WHY it was ended, taken from the guest's own records: a system-shutdown
# record close after the termination means the stop was asked for. Anything else is reported.
# Both probes are indirected through script variables so the offline test can drive both arms.
# EVERY EVENT READ GOES THROUGH HERE, and nothing here formats a message. Get-WinEvent formats each
# record it returns, and on Win10 (PowerShell 5.1) the SCM's 7024 after our own service-specific
# stop carries an insert Windows cannot resolve (%%<code>): the record comes back with an error, and
# under -ErrorAction Stop the whole read fails (WIN10EVTPARAMINSERT). The reporter only needs each
# record's XML, its RecordId and its Id. Newest first, as Get-WinEvent returns them; a read that
# matches nothing is an empty array; a channel that cannot be read throws. The offline suite fakes it.
$script:QwtDeathReadEvents = {
    param([string]$LogName, [string]$XPath = '*', [int]$Max = 0)
    $q = New-Object System.Diagnostics.Eventing.Reader.EventLogQuery($LogName, [System.Diagnostics.Eventing.Reader.PathType]::LogName, $XPath)
    $q.ReverseDirection = $true
    $rd = New-Object System.Diagnostics.Eventing.Reader.EventLogReader($q)
    try {
        $out = New-Object System.Collections.ArrayList
        while ($true) {
            $e = $rd.ReadEvent()
            if ($null -eq $e) { break }
            [void]$out.Add($e)
            if ($Max -gt 0 -and $out.Count -ge $Max) { break }
        }
        return $out.ToArray()
    } finally { $rd.Dispose() }
}
$script:QwtTaskEndedProbe = {
    param([string]$instanceId)
    if (-not $instanceId) { return $false }
    try {
        $x = "*[System[EventID=111]][EventData[Data[@Name='InstanceId']='$instanceId']]"
        return (@(& $script:QwtDeathReadEvents 'Microsoft-Windows-TaskScheduler/Operational' $x 1).Count -gt 0)
    } catch { return $false }
}
# WAS THIS INSTANCE KILLED FOR OVERRUNNING? The 329 of that kill, by instance.
# A time-limit kill writes BOTH a 329 and a 201 whose ResultCode is 2147943691. The live
# subscription takes only the 329 (the 201 Select excludes that code since 0262ce2a), but the
# catch-up pass replays EVERY record above its watermark and reads both - so without this the one
# kill would open two deaths, which is the double the owner grades P1.
# TaskInstanceId, NOT InstanceId: 329 names the field TaskInstanceId and 111 names it InstanceId,
# read off the provider manifest on win11r 26300. Mixing them up would make this probe answer
# $false forever, exactly as QwtTaskEndedProbe once did.
# Fails CLOSED here on purpose, unlike QwtShutdownNearProbe: an unreadable log returns $false, so
# the 201 is still reported. Missing data never buys silence.
$script:QwtTaskTimedOutProbe = {
    param([string]$instanceId)
    if (-not $instanceId) { return $false }
    try {
        $x = "*[System[EventID=329]][EventData[Data[@Name='TaskInstanceId']='$instanceId']]"
        return (@(& $script:QwtDeathReadEvents 'Microsoft-Windows-TaskScheduler/Operational' $x 1).Count -gt 0)
    } catch { return $false }
}
# A shutdown was under way at $at. Kernel-General 109 is the kernel's own "the system is shutting
# down"; User32 1074 records who asked for it; EventLog 6006 is the log service stopping.
# THREE ANSWERS, not two: $true (a shutdown record is near), $false (the log was read and holds none
# near) and $null (the log could not be read, so nothing is known). "No events were found" is a read
# that found nothing - an answer - told apart by its error id, which does not change with the guest's
# language. Test-QwtTaskEndedByShutdown takes [bool] of the answer, so no answer still reads as "not a
# shutdown" there (the instance is reported); the session-end rule in ConvertFrom-QwtDeathEvent reports
# on no answer as well. Missing data never buys silence.
# IS THE SYSTEM GOING DOWN? ASK THE SYSTEM. Not the event log, not a clock, not a window.
#
# This probe was wrong three times, and every time for the same reason: it tried to INFER a system
# state by correlating records. (1) It compared Get-WinEvent's LOCAL TimeCreated against a UTC $at,
# so on a dom0-local guest the difference was the zone offset - 10798 s against a [-30,180] window.
# (2) It took the 20 newest records and hoped the right one was among them. (3) With both of those
# fixed it still missed the measured case, because the window looked back 30 s while the shutdown
# record precedes the kill by minutes - on win10-clean a User32 1074 at 22:55:53 and the kills at
# 22:59:37/38, a gap of 224 s - and two tasks reaped by a shutdown were reported to the user as
# FAILED on a clean install. Widening the window would only have moved the number.
#
# SM_SHUTTINGDOWN IS THE STATE ITSELF. GetSystemMetrics(0x2000) is the kernel answering "is a
# shutdown in progress", with no timestamps, no record ids, no log retention and no clock involved -
# so none of the three defects above can recur in it. The reporter is RUNNING when this matters:
# on win10-clean it reported those deaths at 22:59:35/36, one second before the kills it was asked
# about, and it was itself reaped moments later. guest/pvnic-selfprime.ps1 already relies on this
# same metric for the same reason: "the process cannot choose its exit code once it is killed, so
# it has to notice first".
#
# THREE ANSWERS, as before: $true (a shutdown is under way), $false (it is not), $null (the call
# could not be made, so nothing is known). Callers take [bool] of the answer, so $null still reads
# as "not a shutdown" and the instance is reported. Missing data never buys silence.
if (-not ("QwtSd" -as [type])) {
    try {
        Add-Type -Namespace Qwt -Name Sd -MemberDefinition @'
[System.Runtime.InteropServices.DllImport("user32.dll")]
public static extern int GetSystemMetrics(int nIndex);
'@ -ErrorAction Stop
    } catch { }
}
# The OS call is behind a script variable for the same reason the other probes are: so the offline
# suite can drive the PROBE'S OWN BODY while stubbing only the thing that cannot run off Windows.
# Stubbing the probe instead is what let three defects live inside it untested.
$script:QwtShuttingDownMetric = { try { return [Qwt.Sd]::GetSystemMetrics(0x2000) } catch { return $null } }
# THE CROSS-BOOT MARK IS GONE TOO. A mark dropped while the metric was set, and consumed by the
# next start, existed for exactly one reader: the pass that read the previous boot's backlog. That
# pass no longer reports, so the mark could only ever excuse a record from a boot that is over -
# the overreach itself. It is DELETED rather than left wired to a constant: a predicate fed a
# constant at its call site is inert, and this project has filed that defect four times.
# One source of live shutdown evidence remains, and it is a kernel state read.
# AND THE CASE THE LIVE METRIC CANNOT SEE AT ALL. The reporter is EVENT-TRIGGERED, and Task
# Scheduler refuses to launch an action while the system is going down - this file documents that
# two hundred lines below, with the measurement. So for the deaths that matter most, the reporter
# is NOT ALIVE during the shutdown: it reads them from the backlog on the next boot, when
# SM_SHUTTINGDOWN is 0 and no mark was ever written because nothing of ours was running to write
# one. MEASURED on win10-clean, acceptance run 38815268798:
#     23:32:40 DEATH #1 NEW .../201#285: The PV NIC setup task failed
#     23:32:41 catch-up: record 285 was never reported (ITS TRIGGER COULD NOT RUN) - reported now
# Three tasks reaped by a shutdown, all reported to the user on the following boot. An earlier fix
# of mine rested on the live metric and was structurally unable to help here; the live case I had
# measured - the reporter reporting one second before being reaped - was the exception.
#
# THAT INFERENCE IS GONE, AND SO IS THE NEED FOR IT. It read the record's own PRESENCE in the
# backlog as proof that a shutdown had reaped it - "this record is here because the reporter could
# not be launched, and only a shutdown refuses the launch". Owner, 2026-10-16: reading the previous
# boot's backlog at all is "misleading and overreaching". Invoke-QwtDeathCatchUp now stops at the
# boot boundary, so no record this process could not witness ever reaches a judgement, and the only
# shutdown evidence left is the one that needs no inference: the live kernel state, plus a Task
# Scheduler result code that NAMES the reap.
$script:QwtShutdownNearProbe = {
    param([datetime]$at)   # kept for the caller's signature; a system state needs no instant
    $v = & $script:QwtShuttingDownMetric
    if ($null -eq $v) { return $null }        # no answer, never silence
    if ($v -ne 0) { return $true }
    return $false
}
# THE QREXEC AGENT'S OWN EXIT CODE (core-agent qrexec-agent.h QREXEC_SVC_EXIT_PIPE_RECOVERY, the contract): its one self-end per
# boot after its trigger pipe failed, for the SCM to restart it. The agent told that failure through its own notice, so this
# 7024, and the 7031/7034 the SCM writes for the same end, are no death: reporting them would tell the user twice.
$script:QwtDeathQrexecPipeRecovery = [uint32]0x20514720L
# Is there such a 7024 of service $display within QwtQrexecRecoverySec of $at? Only a record read says yes: a failed read is
# $false, and the 7031/7034 is reported - missing data must not buy silence.
# MEASURED (win10, 2026-11-28, the watchdog's service-specific stop 0x20514710 under the same recovery config): the SCM
# writes the 7024 first and the 7031 next, the same TimeCreated to the tick. 2 s is shorter than the 5 s restart, so a
# death of the restarted agent can never fall inside it; QwtDeathAdoptSec (30 s) could.
$script:QwtQrexecRecoverySec = 2
$script:QwtQrexecRecoveryNearProbe = {
    param([string]$display, [datetime]$at)
    try {
        $u = $at.ToUniversalTime()
        $from = $u.AddSeconds(-$script:QwtQrexecRecoverySec).ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
        $to = $u.AddSeconds($script:QwtQrexecRecoverySec).ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
        $x = ("*[System[Provider[@Name='Service Control Manager'] and EventID=7024 and TimeCreated[@SystemTime>='$from' and " +
              "@SystemTime<='$to']]][EventData[Data[@Name='param1']='$display']]")
        foreach ($e in @(& $script:QwtDeathReadEvents 'System' $x 8)) {
            $code = $null
            foreach ($d in ([xml]$e.ToXml()).GetElementsByTagName('Data')) {
                if ($d.GetAttribute('Name') -eq 'param2') { $code = ConvertTo-QwtDeathUInt32 "$($d.InnerText)" }
            }
            if ($null -ne $code -and $code -eq $script:QwtDeathQrexecPipeRecovery) { return $true }
        }
    } catch { }
    return $false
}
# TASK SCHEDULER RESULT CODES THAT NAME THE SHUTDOWN AS THE CAUSE. These are not inferred from an
# absence - they are Task Scheduler stating why it could not run or finish the action:
#   0x8007045B  win32 1115 ERROR_SHUTDOWN_IN_PROGRESS - the action could not be launched because the
#               system is shutting down. Recorded as event 203, and unambiguous on its own.
#   0x8007050B  win32 1291 - what a task instance killed by the shutdown leaves as its result. Seen
#               on THREE unrelated tasks in the SAME SECOND (QubesPvNic, QwtModuleBases,
#               QwtDeathReporter at 2026-10-08 00:20:17.9), which is the shutdown reaping them.
#   0xC000013A  STATUS_CONTROL_C_EXIT (3221225786) - what a CONSOLE process leaves when the
#               shutdown sends it CTRL_SHUTDOWN_EVENT and it does not handle it. MEASURED on
#               win10-reinstall, acceptance run 38787325142: \QubesWindowsUpdateScan ended
#               0xC000013A and the user was told "The Windows Update scan task failed". It is the
#               same event as the 0x8007050B pair on win10-clean wearing a different number, and it
#               was on no list. Listing it suppresses NOTHING by itself - the caller still requires
#               a shutdown record in the SAME BOOT SESSION - so a real Ctrl-C crash with no
#               shutdown around it is still reported.
$script:QwtShutdownResultCodes = @('0x8007045b', '0x8007050b', '0xc000013a', '2147943515', '2147943691', '3221225786')

# RESULTS THAT A TASK USES TO SAY SOMETHING OTHER THAN "I FAILED. Owner, 2026-10-08: user-facing
# error lines are top priority. A task's exit code is the only thing Task Scheduler records, so a
# script with a richer contract than pass/fail has nowhere else to put it - and this reporter turned
# every non-zero into "The <name> task failed" for the user.
# guest/ensure-autologon.ps1 says so in its own comment: "EXIT CODE IS A CONTRACT: 0 = autologon
# will happen on the next boot, 2 = it will NOT and the qube would come back unreachable, 3 = it
# could not be VERIFIED (the LSA probe itself failed; no positive finding either way)" - and "3 is
# deliberately not 2". The updater already honours that distinction; the user was not told it. So 3
# is not a death. 2 IS, and stays one: a qube that cannot log itself back in is exactly what the
# user must hear about.
# Keyed by task and by exact result, with the reason the user would otherwise have been given
# wrongly. Nothing is added here without the task's own documented contract to point at.
# The same idea for EXECUTABLES, keyed by image name and exact exit code.
# notifhost.exe 4 = QTB_EXIT_ALREADY_RUNNING (tools/notifhost/qtb_shared.h): a second instance found
# the singleton held and said so. FIELD-REPORTED by GWeck on 4.3.35 (forum 42717 post 175, with a
# screenshot): four of the notifications flooding his VM start were this, as exit code 0, because 0
# used to cover the singleton case as well as a real finish. The agent adopts code 4 now and does
# not report it, and this covers a record written by an older binary on an upgraded guest.
$script:QwtDeathExeBenignResults = @{
    'notifhost.exe' = @{
        '4' = 'another instance already holds the singleton'
    }
}

$script:QwtDeathTaskBenignResults = @{
    '\QubesAutologonGuard' = @{
        '3' = 'autologon could not be VERIFIED - ensure-autologon.ps1 could not query the LSA secret, which is no finding either way (its exit code 3 is deliberately not 2); the installer records it and a real failure to arm is exit 2'
    }
    # The relay is permanent on a template (ADR-updater 12.4 point 3) and its task has NO execution time limit (PT0S), so no
    # 329 timeout kill exists for it: an instance Task Scheduler ENDED was ended on request - the installer's schtasks /end
    # before it replaces the exe, or an operator's - and 2147943691 is what that reap leaves (measured win11-acc 2026-10-30,
    # the 329 note above). A shutdown is the 111 rule; exit 0 off a template is the class gate by design. A crash is the
    # exe's own Application Error 1000, and every other non-zero result is still a death.
    '\QubesUpdatesRelay' = @{
        '2147943691' = 'the relay was ENDED by Task Scheduler on request (schtasks /end) - its task has no execution time limit, so nothing else ends it; a stop that was asked for, not a death'
    }
}

function Test-QwtTaskEndedByShutdown {
    param([string]$instanceId, [datetime]$at, [string]$code = '')

    # EVENT 111 IS NOT AVAILABLE EVERYWHERE, and requiring it made this whole path dead code.
    # MEASURED 2026-10-08 on win11r-logvol: ZERO event 111 records in the entire collected corpus,
    # so QwtTaskEndedProbe could never return true, every shutdown-terminated task was reported as a
    # death, and the owner was told "The PV NIC setup task failed" for a task whose own log shows it
    # had finished its work five seconds earlier ("no netvm, nothing to apply", correct for this
    # guest). The suppression now rests on TWO POSITIVE detections - never on an absence:
    #   a) the result code names the shutdown (the list above), or event 111 says the instance was
    #      terminated; AND
    #   b) QwtShutdownNearProbe finds a shutdown record at that instant (Kernel-General 109,
    #      User32 1074 or EventLog 6006).
    # ERROR_SHUTDOWN_IN_PROGRESS is accepted on its own, because it IS the statement of cause: Task
    # Scheduler is saying the action never started because the system was going down.
    $c = ("$code").Trim().ToLowerInvariant()
    if ($c -and ($c -eq '0x8007045b' -or $c -eq '2147943515')) { return 'shutdown' }

    $endedByEvent = [bool](& $script:QwtTaskEndedProbe $instanceId)
    $codeSaysShutdown = $c -and ($script:QwtShutdownResultCodes -contains $c)
    if (-not $endedByEvent -and -not $codeSaysShutdown) { return 'not-ended' }
    $near = & $script:QwtShutdownNearProbe $at
    if ([bool]$near) {
        # The backlog bound that used to sit here is gone with the backlog read itself: event 111 is
        # ALSO raised when a task exceeds its ExecutionTimeLimit - a genuine hang this reporter
        # exists to surface - so a record nobody witnessed needed its result code to name the reap
        # before it could be excused. Nothing from another boot is judged now, and $near is true
        # only while the kernel itself says the system is going down.
        return 'shutdown'
    }
    return 'ended-not-shutdown'
}

function Get-QwtDeathNodeText {
    param([xml]$Doc, [string]$Name)
    $n = $Doc.GetElementsByTagName($Name)
    if ($n.Count -gt 0) { return "$($n[0].InnerText)" }
    return ''
}

# The record's own TimeCreated as a UTC DateTime, or $null when it carries none that parses. One parse for the classifier
# and for the catch-up's already-reported check, so both name a record by the same instant.
function Get-QwtDeathRecordTime {
    param([Parameter(Mandatory)][xml]$Doc)
    $tc = $Doc.GetElementsByTagName('TimeCreated')
    if ($tc.Count -eq 0) { return $null }
    # ONE FRAME IN THIS FILE, pinned where the instant is BUILT. AdjustToUniversal only converts
    # when the text carries a zone: a SystemTime without the trailing Z parses to
    # Kind=Unspecified, and the consumers then disagree about what that means - QwtShutdownNearProbe
    # reads Unspecified as UTC, while ConvertTo-QwtDeathEpoch's ToUniversalTime() reads it as LOCAL
    # and shifts the dedup key by the host's offset. Windows always writes the Z, so this is not a
    # measured failure; it is the shape that produced the measured one (a local instant meeting a
    # UTC one in a subtraction), and it costs one line to make unreachable.
    try {
        $t = [DateTime]::Parse("$($tc[0].GetAttribute('SystemTime'))", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal)
        if ($t.Kind -ne [DateTimeKind]::Utc) { $t = [DateTime]::SpecifyKind($t, [DateTimeKind]::Utc) }
        return $t
    } catch { return $null }
}

# --- the event -> a death record, or $null when the record is not one of ours --------------------
# Returns [ordered]@{ ours; ignore; reason; kind; origin; time; created; exe; component; pid; code; ranMs; anchor; label; evidence;
#                     detail; rec; eventId; hung; clrType; task; taskName; svcKey; svcCount; svcDelay; svcAction }
function ConvertFrom-QwtDeathEvent {
    param([Parameter(Mandatory)][string]$XmlText)
    $doc = [xml]$XmlText
    $provider = ''
    $pn = $doc.GetElementsByTagName('Provider')
    if ($pn.Count -gt 0) { $provider = "$($pn[0].GetAttribute('Name'))" }
    $eventId = [int](Get-QwtDeathNodeText $doc 'EventID')
    $channel = Get-QwtDeathNodeText $doc 'Channel'
    $recordId = Get-QwtDeathNodeText $doc 'EventRecordID'
    $time = [DateTime]::UtcNow
    $timeKnown = $false   # a record with no usable TimeCreated cannot be placed against a shutdown (the session-end rule below)
    $created = ''         # nor named apart from another boot's record at the same id (Test-QwtDeathLoggedRecord)
    $t0 = Get-QwtDeathRecordTime $doc
    if ($null -ne $t0) {
        $time = $t0; $timeKnown = $true
        try { $created = "$($t0.ToFileTimeUtc())" } catch { }   # an instant before 1601 has no FILETIME: no identity, never a throw
    }
    $positional = New-Object System.Collections.ArrayList
    $named = @{}
    foreach ($d in $doc.GetElementsByTagName('Data')) {
        $nm = "$($d.GetAttribute('Name'))"
        if ($nm) { $named[$nm] = "$($d.InnerText)" } else { [void]$positional.Add("$($d.InnerText)") }
    }
    $pos = { param($i) if ($i -lt $positional.Count) { return "$($positional[$i])" } else { return '' } }

    $r = [ordered]@{ ours = $false; ignore = $false; reason = ''; kind = ''; origin = "$channel/$eventId#$recordId"; time = $time
                     channel = $channel; recordId = $recordId   # carried so a notified record can advance the watermark
                     created = $created   # the record's TimeCreated as FileTimeUtc: with channel and id, WHICH record
                     exe = ''; component = ''; pid = $null; code = $null; ranMs = $null
                     anchor = 'enrich'; label = ''; evidence = ''; detail = ''; rec = ''; eventId = $eventId
                     hung = $false; clrType = ''; task = ''; taskName = ''; svcKey = ''; svcCount = ''; svcDelay = ''; svcAction = ''
                     joinExe = ''; joinWindowSec = 0 }   # a record of ANOTHER executable's death (the watchdog's exit after the agent's)

    # OWNERSHIP: the executable must be one of ours; for 1000 the faulting-application PATH, when the
    # record carries one, must be under our install directory (a foreign gui-agent.exe is not ours).
    $owned = {
        param([string]$exe, [string]$path)
        $e = "$exe"   # never folded first: U+212A KELVIN SIGN lowercases to 'k', ahead of the exact match
        if (-not (Get-QwtDeathTableName $e @($script:QwtDeathExes.Keys))) { return $false }
        if ($path) {
            # the same rule for the folder: an exact match, or printable ASCII equal ignoring case - the same on 5.1 and 7
            $dir = "$script:QwtDeathInstallDir"
            $head = ''; if ($path.Length -ge $dir.Length) { $head = $path.Substring(0, $dir.Length) }
            if (-not ([string]::Equals($head, $dir, [StringComparison]::Ordinal) -or (Get-QwtDeathTableName $head @($dir)))) { return $false }
        }
        return $true
    }

    switch ($provider) {
        'Application Error' {
            if ($eventId -ne 1000) { $r.reason = "Application Error $eventId is not a crash record"; return $r }
            $exe = & $pos 0; $path = & $pos 10
            if (-not (& $owned $exe $path)) { $r.reason = "faulting application '$(Format-QwtDeathForeign $exe)' ($(Format-QwtDeathForeign $path 260)) is not ours"; return $r }
            $r.ours = $true; $r.kind = 'crash'; $r.rec = 'crash'; $r.exe = [string](Get-QwtDeathTableName $exe @($script:QwtDeathExes.Keys)); $r.component = $script:QwtDeathExes[$r.exe]
            $r.pid = ConvertTo-QwtDeathUInt32 (& $pos 8) -Hex
            $r.code = ConvertTo-QwtDeathUInt32 (& $pos 6) -Hex
            $r.anchor = 'pid'
            $start = & $pos 9
            if ($start -match '^(0x)?([0-9A-Fa-f]{1,16})$') {
                try { $ft = [DateTime]::FromFileTimeUtc([Convert]::ToInt64($Matches[2], 16)); $ms = ($time - $ft).TotalMilliseconds; if ($ms -ge 0 -and $ms -lt 3.2e10) { $r.ranMs = [long]$ms } } catch { }
            }
            $r.detail = "faulting module $(Format-QwtDeathForeign (& $pos 3) 260) at offset $(Format-QwtDeathForeign (& $pos 7) 32)"
            $r.label = "$($r.exe) crashed"
            return $r
        }
        'Windows Error Reporting' {
            if ($eventId -ne 1001) { $r.reason = "Windows Error Reporting $eventId is not a report record"; return $r }
            $exe = & $pos 5
            if (-not (& $owned $exe '')) { $r.reason = "report for '$(Format-QwtDeathForeign $exe)' is not ours"; return $r }
            $r.ours = $true; $r.kind = 'wer'; $r.rec = 'wer'; $r.exe = [string](Get-QwtDeathTableName $exe @($script:QwtDeathExes.Keys)); $r.component = $script:QwtDeathExes[$r.exe]
            $r.code = ConvertTo-QwtDeathUInt32 (& $pos 11) -Hex
            # JOINS, NEVER OPENS: a 1001 carries no path, so it cannot prove the executable is OURS (a foreign autologon.exe's 1000 is
            # refused by its path - its 1001 must not then open a death of ours), and a 1001 alone is a report, e.g. a hang, not a death.
            $r.anchor = 'join-only'
            foreach ($p in $positional) { if ($p -match '\\WER\\Report(Queue|Archive)\\') { $r.evidence = Format-QwtDeathForeign $p.Trim() 520; break } }
            # the WER event name is system text (APPCRASH, BEX64, AppHangB1 ...): rendered only if it is shaped so
            $werEvent = & $pos 2
            if ($werEvent -cnotmatch '^[A-Za-z0-9]{1,24}\z') { $werEvent = 'a report' }
            $r.detail = "WER event $werEvent"
            $r.label = "$($r.exe): Windows Error Reporting recorded $werEvent"
            return $r
        }
        '.NET Runtime' {
            if ($eventId -ne 1026) { $r.reason = ".NET Runtime $eventId is not an unhandled-exception record"; return $r }
            $text = & $pos 0
            $exe = ''
            if ($text -match '(?m)^Application:\s*(\S+)') { $exe = $Matches[1] }
            if (-not (& $owned $exe '') -or -not (Get-QwtDeathTableName $exe $script:QwtDeathManagedExes)) { $r.reason = "managed application '$(Format-QwtDeathForeign $exe)' is not ours"; return $r }
            $r.ours = $true; $r.kind = 'clr'; $r.rec = 'clr'; $r.exe = [string](Get-QwtDeathTableName $exe @($script:QwtDeathExes.Keys)); $r.component = $script:QwtDeathExes[$r.exe]
            $r.anchor = 'nopid-adoptable'
            $type = ''
            if ($text -cmatch '(?m)^(?i:Exception Info:)\s*([A-Za-z0-9_.`+]+)') { $type = $Matches[1] }   # the class case-sensitive: U+212A is no 'k'
            $r.clrType = $type
            $r.detail = "exception type $type"
            $r.label = "$($r.exe) died of an unhandled .NET exception"
            if ($type) { $r.label += " ($type)" }
            return $r
        }
        'Qubes Windows Tools' {
            if ($script:QwtDeathDegradedIds.ContainsKey($eventId)) {
                # %1 text, %2 the writer's module name, %3 its pid, %4 detail (winutils LogAppEventFirstInBoot)
                $d = $script:QwtDeathDegradedIds[$eventId]
                $writer = & $pos 1
                $mod = Get-QwtDeathTableName $writer $d.writers   # the table's string from here on, never the record's
                if (-not $mod) { $r.reason = "event $eventId of our source names a writer that does not write it ($(Format-QwtDeathCodePoints $writer))"; return $r }
                $r.ours = $true; $r.kind = 'degraded'; $r.rec = 'degraded'; $r.exe = "$mod.exe"; $r.component = $mod
                $r.pid = ConvertTo-QwtDeathUInt32 (& $pos 2)
                $r.anchor = 'none'
                $m = [regex]::Match((& $pos 3), $d.detail)
                if ($m.Success) {
                    $r.detail = $m.Groups['v'].Value
                    if ($m.Groups['p'].Success) { $r.detail = "pipe $($m.Groups['p'].Value), $($r.detail)" }
                }
                $r.label = "$($script:QwtDeathHuman[$r.exe]) $($d.what)"
                return $r
            }
            if (-not $script:QwtDeathSupervisorIds.ContainsKey($eventId)) { $r.reason = "event $eventId of our source is not a death record"; return $r }
            $exe = & $pos 1
            if (-not (& $owned $exe '')) { $r.reason = "supervised child '$(Format-QwtDeathForeign $exe)' is not in the table"; return $r }
            $r.ours = $true; $r.kind = 'supervisor'; $r.rec = 'supervisor'; $r.exe = [string](Get-QwtDeathTableName $exe @($script:QwtDeathExes.Keys)); $r.component = $script:QwtDeathExes[$r.exe]
            $r.pid = ConvertTo-QwtDeathUInt32 (& $pos 2)
            # the exit-code field: a number, "unknown" (an exit nobody observed), or "hung" - the child was still running but
            # stopped answering and its supervisor ended it (include/deathevent.h DEATHEVENT_EXIT_HUNG); a hang is rendered as a hang
            $codeText = & $pos 3
            if ($codeText -eq 'hung') { $r.hung = $true }
            if ($codeText -notin 'hung', 'unknown') { $r.code = ConvertTo-QwtDeathUInt32 $codeText }
            $ran = & $pos 4
            if ($ran -cmatch '^[0-9]{1,12}\z') { $r.ranMs = [long]$ran }
            $r.anchor = 'pid'
            $r.detail = Format-QwtDeathForeign (& $pos 5) 1024
            if ($r.hung) { $r.label = "$($r.exe) stopped answering (a hang) and was ended by $($script:QwtDeathSupervisorIds[$eventId])" }
            else { $r.label = "$($r.exe) exited without being asked to" }
            # SUPPRESSED ON SHUTDOWN ONLY (owner 2026-10-10, over Jev's keep-the-escalation: "suppress only on shutdown"). A 4001-4004
            # carrying 0x40010004 is Windows ending the child with its session - a record an older binary wrote (the agent writes such
            # an end under 4011-4014 since cd73a56), replayed by -CatchUp on an upgraded guest. During a shutdown it is not a death:
            # the question is the one Test-QwtTaskEndedByShutdown asks of a task (QwtShutdownNearProbe: Kernel-General 109, User32 1074
            # or EventLog 6006 within -30..180 s of the record), and only a positive yes suppresses. No answer - the System log
            # unreadable, no usable timestamp on the record - reports: missing data buys no silence. A session end with no shutdown
            # near it is reported with its own text (Format-QwtDeathNotice, QwtDeathSessionEnd*); any other code during a shutdown is
            # the death it always was. Measured 2026-10-10 on win10-acc: five such records, every one at a shutdown - all five silent.
            if ($null -ne $r.code -and [uint32]$r.code -eq $script:QwtDeathSessionEndCode) {
                $near = $null
                if ($timeKnown) { try { $near = & $script:QwtShutdownNearProbe $time } catch { $near = $null } }
                if ($near -is [bool] -and $near) {
                    $r.ours = $false; $r.ignore = $true
                    $r.reason = "$($r.exe) pid $($r.pid) was ended by Windows with its session (exit code 0x40010004) during a shutdown - a session end the shutdown caused, not a death"
                } elseif (-not ($near -is [bool])) {
                    $r.detail = ("$($r.detail) the shutdown probe could not answer (the System log unreadable, or no usable timestamp on the record), so this session end is reported rather than suppressed").Trim()
                }
            }
            return $r
        }
        'Service Control Manager' {
            if ($eventId -notin 7031, 7034, 7023, 7024) { $r.reason = "Service Control Manager $eventId is not a service-death record"; return $r }
            $display = "$($named['param1'])"
            $svc = Get-QwtDeathTableName $display @($script:QwtDeathServices.Keys)
            if (-not $svc) { $r.reason = "service '$(Format-QwtDeathForeign $display)' is not ours"; return $r }
            $display = $svc   # the table's string from here on
            # A SERVICE THE SHUTDOWN STOPPED IS NOT A FAILING SERVICE (owner 2026-10-10: the toast surface
            # is reduced to things that require attention, and "if we shut down the guest, none of its
            # components should complain about the fact"). At every shutdown the SCM stops these
            # services and 7023/7024 carry whatever code the stop produced; this class had NO shutdown
            # test at all, which Jev scored the worst remaining source of toast noise (0.79) and this
            # narrowing at 0.93. Only a POSITIVE yes from the probe suppresses: no answer reports, as
            # everywhere else in this file, because missing data must not buy silence.
            if ($timeKnown) {
                $nearSd = $null
                try { $nearSd = & $script:QwtShutdownNearProbe $time } catch { $nearSd = $null }
                if ($nearSd -is [bool] -and $nearSd) {
                    $r.ours = $false; $r.ignore = $true
                    $r.reason = "service '$display' stopped during a shutdown - the stop the shutdown asked for, not a failure"
                    return $r
                }
            }
            $r.ours = $true; $r.kind = 'service'; $r.exe = $script:QwtDeathServices[$display]; $r.component = $script:QwtDeathExes[$r.exe]
            $r.svcKey = "$($script:QwtDeathServiceKeys[$display])"
            if ($eventId -in 7023, 7024) { $r.rec = 'scm-error' } else { $r.rec = 'scm-unexpected' }
            # the SCM's own fields are rendered only through a number or a known phrase, never verbatim
            $count = "$($named['param2'])"
            if ($count -cnotmatch '^[0-9]{1,6}\z') { $count = '?' }
            $delay = "$($named['param3'])"
            if ($delay -cnotmatch '^[0-9]{1,9}\z') { $delay = '?' }
            $action = "$($named['param4'])"
            if ($action -cnotmatch '^[A-Za-z ]{1,40}\z') { $action = 'the configured action' }
            $r.svcCount = $count; $r.svcDelay = $delay; $r.svcAction = $action
            switch ($eventId) {
                7023 { $r.code = ConvertTo-QwtDeathUInt32 "$($named['param2'])"; $r.anchor = 'nopid'
                       $r.label = "service '$display' ($($r.exe)) ended with a Windows error" }
                7024 { $r.code = ConvertTo-QwtDeathUInt32 "$($named['param2'])"; $r.anchor = 'nopid'
                       $r.label = "service '$display' ($($r.exe)) ended with a service-specific error" }
                7031 { $r.anchor = 'enrich'
                       $r.label = "service '$display' ($($r.exe)) stopped unexpectedly (failure $count); recovery: $action in $delay ms" }
                7034 { $r.anchor = 'enrich'
                       $r.label = "service '$display' ($($r.exe)) stopped unexpectedly (failure $count); no recovery action is configured" }
            }
            # THE WATCHDOG'S OWN FAILURE EXIT IS A RECORD OF THE AGENT'S DEATH (docs/ADR-supervision.md 5): it ends itself with
            # QGA_SVC_EXIT_AGENT_DIED after writing the agent's 4001, so that the SCM's recovery restarts it. Its 7024 with that
            # code JOINS the newest GUI agent death (and opens a death of the watchdog's own only when there is none to join -
            # the 4001 was never written); the 7031/7034 the SCM writes for that end join the same agent death, inside the
            # short adopt window, without opening one. A launch failure (QGA_SVC_EXIT_LAUNCH_FAILED) is the watchdog's own death.
            if ($r.exe -eq 'qrexec-agent.exe') {
                if ($eventId -eq 7024 -and $null -ne $r.code -and [uint32]$r.code -eq $script:QwtDeathQrexecPipeRecovery) {
                    $r.ours = $false; $r.ignore = $true
                    $r.reason = "service '$display' ended itself after its trigger pipe failed (service error $($r.code)) - handled by the agent's own notice path"
                    return $r
                }
                if ($eventId -in 7031, 7034 -and $timeKnown -and (& $script:QwtQrexecRecoveryNearProbe "$($named['param1'])" $time)) {
                    $r.ours = $false; $r.ignore = $true
                    $r.reason = "service '$display' stopped at its own pipe-recovery exit (its 7024 carries $($script:QwtDeathQrexecPipeRecovery)) - handled by the agent's own notice path"
                    return $r
                }
            }
            if ($r.exe -eq 'gui-watchdog.exe') {
                if ($eventId -eq 7024 -and $null -ne $r.code -and [uint32]$r.code -eq $script:QwtDeathWatchdogAgentDied) {
                    $r.anchor = 'enrich'; $r.rec = 'scm-agentdied'; $r.joinExe = 'gui-agent.exe'
                    $r.label = "service '$display' ($($r.exe)) ended itself after the GUI agent died (service error $($r.code)) - a record of the agent's death"
                } elseif ($eventId -eq 7024 -and $null -ne $r.code -and [uint32]$r.code -eq $script:QwtDeathWatchdogLaunchFailed) {
                    $r.label = "service '$display' ($($r.exe)) could not start the GUI agent (service error $($r.code))"
                } elseif ($eventId -in 7031, 7034) {
                    $r.joinExe = 'gui-agent.exe'; $r.joinWindowSec = [int]$script:QwtDeathAdoptSec
                }
            }
            return $r
        }
        'Microsoft-Windows-TaskScheduler' {
            if ($eventId -notin 201, 203, 329) { $r.reason = "TaskScheduler $eventId is not a task-failure record"; return $r }
            $task = "$($named['TaskName'])"
            # 329 carries NO ResultCode - its EventData is TaskName + TaskInstanceId and nothing else
            # (read off the provider's own manifest on win11r 26300: Get-WinEvent -ListProvider
            # Microsoft-Windows-TaskScheduler, event 329 v0). ConvertTo-QwtDeathUInt32 of an absent
            # field yields $null, which is what every consumer below already handles.
            $code = ConvertTo-QwtDeathUInt32 "$($named['ResultCode'])"
            $known = Get-QwtDeathTableName $task (@($script:QwtDeathHelperTasks.Keys) + @($script:QwtDeathScriptTasks))
            if (-not $known) { $r.reason = "task '$(Format-QwtDeathForeign $task)' is not ours"; return $r }
            $task = $known   # the table's string from here on
            $r.taskName = $task.TrimStart('\')
            if ($script:QwtDeathHelperTasks.ContainsKey($task)) {
                # JOINS, NEVER OPENS: the agent supervises its helpers and writes 4002/4003 (pid, exit code) for every exit it did not
                # ask for; the task's 201 is a second record of that death. When the agent itself ends the task (schtasks /delete ends a
                # running instance), there is no 4002/4003 and the 201 is not a death.
                $r.exe = $script:QwtDeathHelperTasks[$task]; $r.component = $script:QwtDeathExes[$r.exe]; $r.anchor = 'join-only'
            } elseif ($task -in $script:QwtDeathScriptTasks) {
                $r.exe = ("task:" + $task.TrimStart('\')).ToLowerInvariant(); $r.task = $task; $r.anchor = 'nopid'
                $r.component = "$($script:QwtDeathTaskNames[$task].id)"
                if (-not $r.component) { $r.component = ($task.TrimStart('\').ToLowerInvariant() -replace '[^a-z0-9-]', '') }
            }
            # A HANG OF OURS, STATED BY TASK SCHEDULER ITSELF, AND THE ONE RECORD THAT CAN SAY SO.
            # The 201 this same kill also writes carries ResultCode 2147943691 / LastTaskResult
            # 267014 - byte for byte what a `schtasks /end` reap leaves (MEASURED win11-acc
            # 2026-10-30, three arms) - so the result code cannot discriminate and the 201 Select
            # excludes that code to keep the shutdown reap from launching this reporter into a
            # refusal. 329 is what separates them: the time-limit kill raises it and the reap does
            # not (the reap raises 330+111 and no 329). So this arm is the ONLY route by which a
            # genuinely hung task of ours reaches the user, and it needs no shutdown test at all -
            # unlike a result code, which is whatever the killed process left behind, 329 IS Task
            # Scheduler's statement of cause. [[SCANHANGINVISIBLEATTHESUBSCRIPTION]]
            if ($eventId -eq 329) {
                $r.ours = $true; $r.kind = 'tasktimeout'; $r.rec = 'task-timeout'
                # anchor is NOT set here: it was already set above - 'join-only' for a helper task,
                # whose own death the agent reports as 4002/4003, and 'nopid' for a script task.
                if ($script:QwtDeathHelperTasks.ContainsKey($task)) { $r.label = "$($r.exe) (task $($r.taskName)) was terminated for exceeding its execution time limit" }
                else { $r.label = "task $($r.taskName) was terminated for exceeding its execution time limit" }
                return $r
            }
            if ($eventId -eq 201) {
                if ($null -eq $code -or $code -eq 0) { $r.reason = "task '$task' ended with result 0"; return $r }
                if ($code -eq 267014) { $r.ignore = $true; $r.reason = "task '$task' was ENDED by Task Scheduler (0x41306) - a stop that was asked for, not a death"; return $r }
                # THE 329 OF THE SAME KILL IS THE RECORD OF IT, and it is subscribed now. This 201
                # carries only what the stopped process left behind; the 329 carries Task
                # Scheduler's statement of cause, and the arm above reports it. Keyed on the SAME
                # TaskInstanceId, so it can silence no other instance's failure, and asked ONLY for
                # 2147943691 - the code arm (c) leaves (MEASURED win11-acc 2026-10-30) - so no other
                # result is touched. This is the catch-up's path: the live subscription never sees
                # this 201 at all. [[SCANHANGINVISIBLEATTHESUBSCRIPTION]]
                if ($code -eq 2147943691 -and (& $script:QwtTaskTimedOutProbe "$($named['TaskInstanceId'])")) {
                    $r.ignore = $true
                    $r.reason = ("task '$task' instance $(Format-QwtDeathForeign $named['TaskInstanceId']) was terminated for exceeding its " +
                                 'execution time limit - event 329 is the record of that kill and is reported on its ' +
                                 "own; this 201's result code $code is what the stopped process left behind")
                    return $r
                }
                # A RESULT THE TASK USES TO MEAN SOMETHING ELSE. Only exact codes a task's own
                # documented contract defines as not-a-failure; anything else, including every other
                # code from the same task, is still a death.
                $benign = $script:QwtDeathTaskBenignResults[$task]
                if ($benign -and $benign.ContainsKey("$code")) {
                    $r.ignore = $true
                    $r.reason = "task '$task' ended with result $code, which is not a failure: $($benign["$code"])"
                    return $r
                }
                # A terminated instance whose termination the system's own shutdown explains is the
                # same thing one step removed: the code in the 201 is whatever the killed process
                # left, not a verdict on it. An instance ended for ANY OTHER reason - its execution
                # time limit, a hard terminate - is still reported, loudly.
                $ended = Test-QwtTaskEndedByShutdown "$($named['TaskInstanceId'])" $time $code
                if ($ended -eq 'shutdown') {
                    $r.ignore = $true
                    $r.reason = ("task '$task' instance $(Format-QwtDeathForeign $named['TaskInstanceId']) was ENDED by Task Scheduler (event 111) " +
                                 "while the system was shutting down - a stop that was asked for, not a death; its result " +
                                 "code $code is what the stopped process left behind")
                    return $r
                }
                if ($ended -eq 'ended-not-shutdown') {
                    $r.detail = ("Task Scheduler ENDED this instance (event 111) and no system shutdown explains it, so it " +
                                 'hit its execution time limit or was terminated deliberately - reported rather than ignored.')
                }
                $r.ours = $true; $r.kind = 'task'; $r.rec = 'task-result'; $r.code = $code
                if ($script:QwtDeathHelperTasks.ContainsKey($task)) { $r.label = "$($r.exe) (task $($r.taskName)) ended with a non-zero result" }
                else { $r.label = "task $($r.taskName) ended with a non-zero result" }
            } else {
                # A LAUNCH WINDOWS REFUSED BECAUSE IT IS SHUTTING DOWN IS NOT A FAILING TASK. Measured
                # 2026-10-10: Task Scheduler refused \QwtDeathReporter four times in one capture with
                # Error Value 2147943515 = 0x8007045B = Win32 1115 ERROR_SHUTDOWN_IN_PROGRESS, once per
                # shutdown. A task that was never launched did not fail and nothing of ours died in
                # it, so the refusal needs no toast on its own account (Jev: narrow 0.93). Any OTHER
                # reason a launch fails still reports - that is a task that cannot run when nothing
                # is going down.
                # IT NO LONGER CLAIMS THE CATCH-UP COVERS IT. That sentence was true while the boot
                # pass replayed the previous boot's backlog; it stops at the boot boundary now, so
                # the honest statement is the narrow one: a launch that did not happen is not a death.
                if ($code -eq 2147943515) {
                    $r.ignore = $true
                    $r.reason = "task $($r.taskName) was not launched: a system shutdown is in progress (0x8007045B) - a launch that did not happen is not a death"
                    return $r
                }
                $r.ours = $true; $r.kind = 'launchfail'; $r.rec = 'task-launch'; $r.code = $code; $r.anchor = 'nopid'
                $r.label = "task $($r.taskName) could not start its action"
            }
            return $r
        }
        default { $r.reason = "provider '$(Format-QwtDeathForeign $provider)' event $eventId is not in the subscription"; return $r }
    }
}

# --- the per-boot ledger: which death is this? -----------------------------------------------------
function Read-QwtDeathLedger {
    param([long]$Boot)
    $path = Join-Path $script:QwtDeathStateDir 'deaths.ledger'
    $deaths = New-Object System.Collections.ArrayList
    # NO LEDGER BUT A BACKUP: a replace moved the old ledger aside and then failed (Set-QwtDeathFileReplaced, 1177). The
    # backup is read: it is the last ledger this reporter ACTED ON. The temporary file is not: it holds the death whose
    # write failed, and the ledger is written BEFORE the DEATH line and the notice (Invoke-QwtDeathReportOne), so that death
    # was never logged or sent. Counted from the temporary file, the next record of that death would join it and come
    # back 'enriched' - recorded, watermark stepped, not sent - as if the user had been told. A .bak beside a ledger is
    # normal (every replace leaves one).
    if (-not (Test-Path -LiteralPath $path) -and (Test-Path -LiteralPath "$path.bak")) { $path = "$path.bak" }
    if (-not (Test-Path -LiteralPath $path)) { return ,$deaths }   # the comma keeps an empty list a list
    $lines = @([IO.File]::ReadAllLines($path))
    if ($lines.Count -eq 0 -or $lines[0] -ne "boot=$Boot") { return ,$deaths }   # another boot's ledger: start afresh
    foreach ($l in $lines) {
        $f = $l -split '\|'
        if ($f.Count -ge 7 -and $f[0] -eq 'D') {
            $p = $null
            if ($f[4] -match '^\d+$') { $p = [uint32]$f[4] }
            $recs = ''
            if ($f.Count -ge 8) { $recs = $f[7] }
            [void]$deaths.Add([pscustomobject]@{ n = [int]$f[1]; t = [long]$f[2]; exe = $f[3]; pid = $p; kind = $f[5]; origin = $f[6]; recs = $recs })
        }
    }
    return ,$deaths
}
function Write-QwtDeathLedger {
    param([long]$Boot, $Deaths, [string]$Append)
    $path = Join-Path $script:QwtDeathStateDir 'deaths.ledger'
    if (-not (Test-Path -LiteralPath $script:QwtDeathStateDir)) { New-Item -ItemType Directory -Path $script:QwtDeathStateDir -Force | Out-Null }
    $out = New-Object System.Collections.ArrayList
    [void]$out.Add("boot=$Boot")
    foreach ($d in $Deaths) {
        $p = ''
        if ($null -ne $d.pid) { $p = "$($d.pid)" }
        [void]$out.Add(('D|{0}|{1}|{2}|{3}|{4}|{5}|{6}' -f $d.n, $d.t, $d.exe, $p, $d.kind, $d.origin, $d.recs))
    }
    if ($Append) { [void]$out.Add($Append) }
    # REPLACED, NEVER REWRITTEN IN PLACE. WriteAllText truncates first, so a reporter ended inside it (its PT5M limit, a
    # shutdown) left the ledger empty or cut short: the count started again below it, and the next death took a number
    # the route had already sent this boot - suppressed:duplicate, a death nobody heard of. A finished temporary file put
    # in place in one step (Set-QwtDeathFileReplaced) leaves either the old ledger or the new one.
    $tmp = "$path.tmp"
    [IO.File]::WriteAllText($tmp, (($out -join "`n") + "`n"), [Text.Encoding]::ASCII)
    Set-QwtDeathFileReplaced -Temp $tmp -Path $path
}
# ONE STEP, NOT Move-Item -Force. Move-Item onto an existing file deletes the target and then moves the temporary file,
# so a process ended between the two leaves NO file (measured: 1 of 250 SIGKILLs of a ledger-rewriting loop left the
# ledger gone, which reads as a fresh ledger - the same restart of the count). File.Replace is one ReplaceFileW on
# Windows (renames on .NET on Linux); it needs the target to exist, so the first write is a File.Move. Throws on failure.
# WITH A BACKUP NAME, "<path>.bak": ReplaceFileW without one can fail with 1176 (ERROR_UNABLE_TO_MOVE_REPLACEMENT) and
# leave the replaced file gone and the replacement under its own name. With one, 1176 leaves both under their own names
# and 1177 leaves the old file as <path>.bak and the new one as the temporary file - the old content always has a name.
# Read-QwtDeathLedger reads the backup when the ledger is missing. The watermark's reader does not, on purpose: its
# backup is one step behind, and the record of that step, when only the watermark marks it handled - one that joined a
# death already told ('enriched') or was held by the per-boot cap - would be read again by the next boot's catch-up as
# NEW and shown. A watermark lost this way reads as a fresh install instead: that catch-up pass reports nothing and
# starts from the end of each channel - a loss, not a double.
function Set-QwtDeathFileReplaced {
    param([Parameter(Mandatory)][string]$Temp, [Parameter(Mandatory)][string]$Path)
    if ([IO.File]::Exists($Path)) { [IO.File]::Replace($Temp, $Path, "$Path.bak") } else { [IO.File]::Move($Temp, $Path) }
}
function ConvertTo-QwtDeathEpoch { param([DateTime]$T) return [long](($T.ToUniversalTime() - [DateTime]::new(1970, 1, 1, 0, 0, 0, [DateTimeKind]::Utc)).TotalSeconds) }

# Decides NEW vs. another record of a counted death; returns @{ new; number }. THROWS when the ledger cannot be written
# (Write-QwtDeathLedger): the caller's catch then ends the reporter ('reporter failed', exit 1) before the DEATH line.
function Register-QwtDeath {
    param([Parameter(Mandatory)]$Death, [Parameter(Mandatory)][long]$Boot)
    $deaths = Read-QwtDeathLedger -Boot $Boot
    $t = ConvertTo-QwtDeathEpoch $Death.time
    $w = [long]$script:QwtDeathWindowSec
    $match = $null
    $sameExe = @($deaths | Where-Object { $_.exe -eq $Death.exe -and [Math]::Abs($_.t - $t) -le $w } | Sort-Object t -Descending)
    # A CROSS-EXECUTABLE JOIN (the watchdog service's records after the agent's death): the candidates are the OTHER
    # executable's deaths - inside its own window when one is given - and, when none of them lacks this record's type, the
    # record falls back to its own executable's deaths, like any other (a genuine watchdog death opens its own).
    if ($Death.joinExe) {
        $jw = $w
        if ($Death.joinWindowSec -gt 0) { $jw = [long]$Death.joinWindowSec }
        $joined = @($deaths | Where-Object { $_.exe -eq $Death.joinExe -and [Math]::Abs($_.t - $t) -le $jw } | Sort-Object t -Descending)
        if (@($joined | Where-Object { @($_.recs -split ',') -notcontains $Death.rec }).Count -gt 0) { $sameExe = $joined }
    }
    switch ($Death.anchor) {
        'pid' {
            $match = @($sameExe | Where-Object { $null -ne $_.pid -and $_.pid -eq $Death.pid }) | Select-Object -First 1
            if ($match -and @($match.recs -split ',') -contains $Death.rec) { $match = $null }
            if (-not $match) {
                # a managed crash: the 1026 came first with no pid; its 1000 carries the pid - adopt it
                $adopt = @($sameExe | Where-Object { $null -eq $_.pid -and $_.kind -eq 'clr' -and [Math]::Abs($_.t - $t) -le $script:QwtDeathAdoptSec }) | Select-Object -First 1
                if ($adopt) { $adopt.pid = $Death.pid; $match = $adopt }
            }
        }
        # ONE RECORD OF EACH TYPE PER DEATH: a pid-less record (a 1001, a 7031/7034, a helper task's 201) joins the newest death of
        # its executable that does not hold a record of its type yet. A second 7031 inside the window is a SECOND death - a service
        # that keeps exiting without a crash record leaves nothing but 7031s, and the SCM restarts it at 5 s, 15 s and 60 s (measured
        # offline 2026-10-03: three such deaths in 80 s were one notification before this rule).
        'enrich' { $match = @($sameExe | Where-Object { @($_.recs -split ',') -notcontains $Death.rec }) | Select-Object -First 1 }
        'join-only' {
            $match = @($sameExe | Where-Object { @($_.recs -split ',') -notcontains $Death.rec }) | Select-Object -First 1
            if (-not $match) { return @{ new = $false; number = 0; joined = $false } }   # nothing to join: not a death on its own
        }
        default { $match = $null }   # nopid, nopid-adoptable: always a new death
    }
    if ($match) {
        if (@($match.recs -split ',') -notcontains $Death.rec) { $match.recs = "$($match.recs),$($Death.rec)" }
        Write-QwtDeathLedger -Boot $Boot -Deaths $deaths -Append ('E|{0}|{1}|{2}' -f $match.n, $t, $Death.origin)
        return @{ new = $false; number = [int]$match.n; joined = $true }
    }
    $n = $deaths.Count + 1
    $kind = $Death.kind
    if ($Death.anchor -eq 'nopid-adoptable') { $kind = 'clr' }
    [void]$deaths.Add([pscustomobject]@{ n = $n; t = $t; exe = $Death.exe; pid = $Death.pid; kind = $kind; origin = $Death.origin; recs = $Death.rec })
    Write-QwtDeathLedger -Boot $Boot -Deaths $deaths -Append ''
    return @{ new = $true; number = $n; joined = $false }
}

# --- the text ----------------------------------------------------------------------------------------
# the human name of what died: the executable's, or the task's; a service record says "... service"
function Get-QwtDeathHuman {
    param([Parameter(Mandatory)]$Death)
    if ($Death.task -and $script:QwtDeathTaskNames.ContainsKey($Death.task)) { return "$($script:QwtDeathTaskNames[$Death.task].human)" }
    $h = "$($script:QwtDeathHuman[$Death.exe])"
    if (-not $h) { $h = $Death.exe }
    if ($Death.kind -eq 'service') { $h += ' service' }
    return $h
}
function Get-QwtDeathServiceKeyForExe {
    param([string]$Exe)
    foreach ($d in $script:QwtDeathServices.Keys) { if ($script:QwtDeathServices[$d] -eq $Exe) { return "$($script:QwtDeathServiceKeys[$d])" } }
    return ''
}
function Get-QwtDeathServiceRecovery {
    param([string]$Key)
    try { return (& $script:QwtDeathRecoveryProbe $Key) } catch { return $null }
}
# what Windows does for a service of ours that died: from its recovery settings; an error exit needs the non-crash flag as well
# unreadable settings get no guess; "in N s" is the FIRST restart delay (the SCM's later ones differ); an error exit is
# restarted only with FailureActionsOnNonCrashFailures set - without it the recovery is armed for crashes alone
function Format-QwtDeathRecovery {
    param($Rec, [bool]$ErrorExit)
    if ($null -eq $Rec) { return 'Restarts only if its recovery is armed, else restart the qube' }
    $armed = $Rec.restart -and ((-not $ErrorExit) -or $Rec.onError)
    if ($armed) {
        $d = [Math]::Round([double]$Rec.delayMs / 1000.0, 1)
        return "Restarts in $d s"
    }
    if ($ErrorExit -and $Rec.restart) { return 'Not restarted after an error exit: restart the qube' }
    return 'Not restarted: restart the qube'
}
# "N s" / "N ms" from the SCM's delay field, or the phrase when the field was not a number
function Format-QwtDeathDelay {
    param([string]$DelayMs)
    if ($DelayMs -notmatch '^\d+$') { return 'the configured delay' }
    $v = [long]$DelayMs
    if ($v % 1000 -eq 0) { return "$($v / 1000) s" }
    return "$v ms"
}
# line 1 for a crash or an unasked exit: what happens next, by executable (and the ETW proxy's parked codes)
function Get-QwtDeathNext {
    param([Parameter(Mandatory)]$Death, [switch]$SessionEnd)
    $exe = $Death.exe
    if ($SessionEnd) {
        # Windows ended it with its session: what the next sign-in does, and nothing about a restart into the ending session
        if ($script:QwtDeathNextSessionEnd.ContainsKey($exe)) { return "$($script:QwtDeathNextSessionEnd[$exe])" }
        return $script:QwtDeathNextSessionEndOther
    }
    if ($exe -eq 'etwproxy.exe' -and $null -ne $Death.code -and (([uint32]$Death.code) -eq 5 -or ([uint32]$Death.code) -eq 9)) { return $script:QwtDeathEtwParked }
    if ($script:QwtDeathNextByExe.ContainsKey($exe)) { return "$($script:QwtDeathNextByExe[$exe])" }
    if ($script:QwtDeathServices.Values -contains $exe) {
        $rec = Get-QwtDeathServiceRecovery (Get-QwtDeathServiceKeyForExe $exe)
        return ((Format-QwtDeathRecovery $rec $false) + '; ' + $script:QwtDeathServiceImpact[$exe] + '.')
    }
    if ($exe -in $script:QwtDeathRpcExes) { return $script:QwtDeathNextRpc }
    return $script:QwtDeathNextOneShot
}
# the whole notification for one death: header / line 1 / [the update pass's own error] / technical line (qwt-notify-error.ps1's
# shape), plus Detail - the other places the record's detail lives (the WER folder prefix, the program's own log, the event log
# and id) - for the deaths-log line ONLY. The notification points at ONE log, this one, by name (owner 2026-10-10, "too much
# prose": the list named three files when the reader needs the one that has the detail), and the log's DEATH line carries the
# rest. A code's meaning stands beside the code in the technical line (owner 2026-11-17, "short and precise").
function Format-QwtDeathNotice {
    param([Parameter(Mandatory)]$Death, [Parameter(Mandatory)][int]$Number)
    $human = Get-QwtDeathHuman $Death
    $logDir = Get-QwtDeathLogDir
    # NO DIRECTORY (log.ps1 missing from bin, throwing, or answering none - Get-QwtDeathLogDir said which on stderr): the
    # notice says so where the directory stands, never a blank.
    if (-not $logDir) { $logDir = '<the log directory: unknown, log.ps1 did not answer>' }
    $what = ''; $next = ''; $cause = ''; $codeText = ''; $detail = ''; $subject = $Death.exe
    $ran = Format-QwtDeathRun $Death.ranMs
    $procId = 0
    if ($null -ne $Death.pid) { $procId = [long]$Death.pid }
    switch ($Death.kind) {
        'crash' {
            $what = 'crashed'
            $next = Get-QwtDeathNext $Death
            $codeText = Format-QwtDeathCode $Death.code 'exception' 'process' $Death.exe
            $detail = "WER folder AppCrash_$($Death.exe)_*; Application log event 1000"
        }
        'wer' {
            $what = 'crashed'
            $next = Get-QwtDeathNext $Death
            $codeText = Format-QwtDeathCode $Death.code 'exception' 'process' $Death.exe
            $detail = "WER folder AppCrash_$($Death.exe)_*; Application log event 1001"
        }
        'clr' {
            $what = 'crashed'
            $next = Get-QwtDeathNext $Death
            # the exception type is system text: rendered only when the route would accept it (a type named like a secret would
            # make the route refuse the whole notification - a silent death), else left to the event record
            $type = "$($Death.clrType)"
            if ($type -and (Get-Command Get-QwtNotifyRedactReason -ErrorAction SilentlyContinue) -and (Get-QwtNotifyRedactReason $type)) { $type = '' }
            if ($type) { $codeText = ".NET exception $type" }
            else { $codeText = '.NET exception, type in the event record' }
            $detail = 'Application log, .NET Runtime event 1026'
        }
        'supervisor' {
            $hint = "$($script:QwtDeathLogHints[$Death.exe])"
            # Windows ended it with its session: its own header and line 1 (QwtDeathSessionEnd* above), the cause from the table
            $sysEnd = ($null -ne $Death.code -and [uint32]$Death.code -eq $script:QwtDeathSessionEndCode)
            if ($Death.hung) {
                # a hang, not a crash: the agent ended it after it stopped answering, so there is no exit code of its own
                $what = 'stopped answering'
                $codeText = "hung, ended by $($script:QwtDeathSupervisorIds[$Death.eventId])"
                $hint = $script:QwtDeathLogHintHung
            } elseif ($null -eq $Death.code) {
                # 'disappeared': found gone by its supervisor, with no exit observed
                $what = 'disappeared'
                $codeText = 'exit code unknown'
            } elseif ($script:QwtDeathExeBenignResults[$Death.exe] -and
                      $script:QwtDeathExeBenignResults[$Death.exe].ContainsKey("$($Death.code)")) {
                # An exit the component uses to say something other than "I died".
                $what = 'is already running'
                $codeText = "exit code $($Death.code) ($($script:QwtDeathExeBenignResults[$Death.exe]["$($Death.code)"]))"
            } elseif ($sysEnd) {
                $what = $script:QwtDeathSessionEndWhat
                $codeText = Format-QwtDeathCode $Death.code 'exit code' 'process' $Death.exe
            } elseif (Test-QwtDeathExceptionCode $Death.code) {
                $what = 'crashed'
                $codeText = Format-QwtDeathCode $Death.code 'exception' 'process' $Death.exe
            } else {
                $what = 'exited unexpectedly'
                $codeText = Format-QwtDeathCode $Death.code 'exit code' 'process' $Death.exe
            }
            $next = Get-QwtDeathNext $Death -SessionEnd:$sysEnd
            if (-not $hint) { $hint = "the program's log in {0}" }
            $detail = "$($hint -f $logDir); Application log, Qubes Windows Tools event $($Death.eventId)"
        }
        'service' {
            $impact = "$($script:QwtDeathServiceImpact[$Death.exe])"
            if (-not $impact) { $impact = 'its work stops until then' }
            switch ($Death.eventId) {
                7023 {
                    $what = 'stopped with an error'
                    $codeText = Format-QwtDeathCode $Death.code 'Windows error' 'win32' $Death.exe
                    $next = (Format-QwtDeathRecovery (Get-QwtDeathServiceRecovery $Death.svcKey) $true) + "; $impact."
                }
                7024 {
                    $what = 'stopped with an error'
                    # a code the service itself defines, not a Windows error: no table of ours, its log has the meaning - except
                    # the GUI agent watchdog's own exit codes
                    $codeText = Format-QwtDeathCode $Death.code 'service error'
                    if ($Death.exe -eq 'gui-watchdog.exe' -and $null -ne $Death.code -and $script:QwtDeathWatchdogCodes.ContainsKey([uint32]$Death.code)) {
                        $codeText += " ($($script:QwtDeathWatchdogCodes[[uint32]$Death.code]))"
                    }
                    $next = (Format-QwtDeathRecovery (Get-QwtDeathServiceRecovery $Death.svcKey) $true) + "; $impact."
                }
                7031 {
                    # the SCM's 7031: the service process ended without a stop request, counted in its reset period
                    $what = 'stopped unexpectedly'
                    $codeText = "failure $($Death.svcCount) in the reset period"
                    if ($Death.svcAction -eq 'Restart the service') { $next = "Restarts in $(Format-QwtDeathDelay $Death.svcDelay); $impact." }
                    else { $next = "Recovery action ($($Death.svcAction)) in $(Format-QwtDeathDelay $Death.svcDelay); $impact." }
                }
                7034 {
                    # the SCM's 7034: the service process ended without a stop request, counted in its reset period
                    $what = 'stopped unexpectedly'
                    $codeText = "failure $($Death.svcCount) in the reset period"
                    # no recovery action is configured for this service
                    $next = "Not restarted: restart the qube; $impact."
                }
            }
            $subject = "$($Death.exe) (service $($Death.svcKey))"
            $detail = "System log, Service Control Manager event $($Death.eventId)"
        }
        'task' {
            if ($Death.task) {
                $what = 'failed'
                $next = "$($script:QwtDeathTaskNames[$Death.task].impact)"
                $subject = "task $($Death.taskName)"
            } else {
                $what = 'task ended with an error'   # a helper's 201: another record of the helper's death (never notified on its own)
                $next = Get-QwtDeathNext $Death
                $subject = "$($Death.exe) (task $($Death.taskName))"
            }
            $codeText = Format-QwtDeathCode $Death.code 'result' 'task' ''
            $detail = 'Task Scheduler history (TaskScheduler/Operational) event 201'
            if ($Death.task -and $script:QwtDeathTaskNames.ContainsKey($Death.task) -and
                "$($script:QwtDeathTaskNames[$Death.task].action)") {
                $passReason = Get-QwtDeathUpdateReason $Death
                if ($passReason) { $cause = $passReason }
                $detail = "update-status.json in C:\ProgramData\Qubes and the updater's log qubes-windows-update.ps1-<yyyyMMdd>.log in $logDir; $detail"
            }
        }
        'tasktimeout' {
            # 329. Mirrors the 'task' arm's two shapes (a script task of ours has a human name and an
            # impact line; a helper task's record is the agent's own helper death wearing a task
            # number), so a helper never indexes QwtDeathTaskNames with an unset key - that
            # StrictMode throw is how a clock reason once reached the user as stage=unknown. The
            # helper branch is LIVE, not defensive: a helper's 329 carries anchor 'join-only', so
            # it opens no death, but a join inside QwtDeathWindowSec formats this notice with the
            # AGAIN tag.
            if ($Death.task) {
                $next = "$($script:QwtDeathTaskNames[$Death.task].impact)"
                $subject = "task $($Death.taskName)"
            } else {
                $next = Get-QwtDeathNext $Death
                $subject = "$($Death.exe) (task $($Death.taskName))"
            }
            # 'ran too long' and not 'was stopped for running too long': the header stays a short title.
            # The stop is in the technical line.
            $what = 'ran too long'
            # No code: the record carries none, and the cause is the event itself rather than
            # anything the killed process left behind.
            $codeText = 'stopped by Task Scheduler at its time limit'
            $detail = 'Task Scheduler history (TaskScheduler/Operational) event 329'
        }
        'launchfail' {
            $what = 'could not start'
            # nothing ran, so the task left no log of its own: the result code is the whole record
            $next = "Nothing ran. $($script:QwtDeathTaskNames[$Death.task].impact)"
            $subject = "task $($Death.taskName)"
            $codeText = Format-QwtDeathCode $Death.code 'result' 'task' ''
            $detail = 'Task Scheduler history (TaskScheduler/Operational) event 203'
        }
    }
    # a short title: the human name, capitalised, and what happened - no article (owner 2026-11-17). Formed before the
    # log-first line, so an empty name must not throw: that would lose the log line and the notice together.
    $header = "$human $what".Trim()
    if ($header) { $header = $header.Substring(0, 1).ToUpperInvariant() + $header.Substring(1) }
    # THE TECHNICAL LINE: the facts and ONE pointer - this log by name, which holds the whole record (its DEATH line carries
    # $detail); the route adds the build. The same line goes to the log, so the two cannot drift. Naming the file, not the
    # directory, also keeps the text under the route's byte limit whatever LogDir is - the over-length fallback that cut a long
    # LogDir out of the pointer had nothing left to cut.
    $tech = Format-QwtNotifyTechLine -Subject $subject -ProcessId $procId -Code $codeText -Ran $ran -Count "death $Number this boot" -Evidence 'qwt-deaths.log'
    return @{ Component = $Death.component; Header = $header; Next = $next; Cause = $cause; Tech = $tech; Detail = $detail }
}

# --- the whole thing for one record: log at ERROR, count, notify ----------------------------------
# Returns the route's status for a new death, 'enriched' for another record of a counted one,
# 'not-ours' / 'ignored' otherwise.
# ONE RECORD AT A TIME ACROSS PROCESSES (owner: "make sure nothing is lost, but no doubles"). The catch-up
# task and a live QwtDeathReporter instance run at once (the Queue policy serialises only the reporter's own instances).
# Unlocked, two things broke: Register-QwtDeath's ledger (count + 1, then a plain write) gave two deaths one number, and
# the route's per-boot marker on that id then sent the second as suppressed:duplicate - a death nobody heard of; and two
# processes handling one record both passed the already-reported check before either wrote its notified line - a
# double. So one record's whole handling - the already-reported check, the number, the DEATH line, the send, the
# notified line and that record's watermark step - runs under one Global\ mutex (the shape of
# Global\QubesWindowsUpdate), and so does the catch-up's end-of-pass watermark write (Invoke-QwtDeathCatchUp).
# THE NAME IS NOT PROTECTED. Global\ puts both tasks' processes on one name, and ANY process in the guest can create or
# hold that name too: the privilege check on Global\ names covers file mappings and symbolic links, not mutexes. A
# process that holds it makes every death record wait 60 s and then be refused, so no death notice goes out while it
# holds it; one that creates it shut to SYSTEM makes every open fail, the same refusal. Each is an ERROR line below.
# THE WAIT IS BOUNDED AND ITS END IS A HARD FAILURE. The holder does one record's work: files, the registry, the event
# log, and the route's hand-off to notifhost - a Start-Process that does not wait - or, on the gated and failed paths,
# its message box (WTSSendMessage, not waiting). NO CALL UNDER IT IS NOT LOCAL. The one that was - the route's
# notify-errors gate, read from qubesdb once per process inside Send-QwtError (qdb_open/qdb_read, no bound of their
# own) - is read BEFORE the lock by Invoke-QwtDeathReport, and only after a line that names the record (THE GATE LINE),
# so a read that never returns leaves its record with a line, not with none (fdf7fbfe read it before the lock with no
# line first; its audit F1). Such a read holds its own process to the PT5M limit and never the lock; its record has no
# number and no notified line, so its next reader tells it once. The route caches the answer per process, so its own
# call under the lock is local. The lock held for 60 s therefore means a wedged holder or a foreign one. Refusing at
# once instead would turn every overlap into a lost record. Not free in time, or
# not openable, is logged at ERROR and THROWN as a TimeoutException, never skipped:
#   - the live trigger logs 'reporter failed', leaves the record for the catch-up pass (Add-QwtDeathPending) and exits 1;
#     this boot's pass handles it when the refusal came before that pass ran. After it, or in a boot shorter than its
#     PT90S, the next boot's pass names it at ERROR and does not report it - only Application 4001-4004 cross a boot,
#     told a boot late by its pre-boot pass (never in an AppVM, whose log is its template's again);
#   - the catch-up's scan stops that channel's mark before the record (the same next-boot outcome, for it and for the
#     channel's later records);
#   - the catch-up's pre-boot pass stops there and holds the channel's mark below the record, so the next boot reads it
#     and the records after it again.
# The reporter's own tasks are not in QwtDeathTaskNames, so their failed result is no notice; the ERROR line is the trace.
# ABANDONED IS NOT REFUSED. A holder ended at its PT5M limit or by a shutdown while this process waits hands the mutex
# over abandoned (Microsoft: the next acquirer of a system-wide mutex whose holder was terminated). The waiter owns it
# then, and the already-reported check under it still runs, so going on loses nothing. The dead holder's own record has
# its DEATH line and no notified line, so its next reader tells it under a new number (pid reuse): once when the
# holder ended before notifhost was started (in the gate read, say), TWICE when it ended between that Start-Process and
# its notified line - milliseconds wide, and the one double this design keeps. Logged at ERROR, and the work goes on.
$script:QwtDeathLockName = 'Global\QubesQwtDeathReporter'
$script:QwtDeathLockWaitMs = 60000
function Enter-QwtDeathLock {
    # Returns the held mutex for Exit-QwtDeathLock, or logs ERROR and throws a TimeoutException. $What names the work.
    param([Parameter(Mandatory)][string]$What)
    try { $m = New-Object System.Threading.Mutex($false, $script:QwtDeathLockName) }
    catch {
        Write-QwtDeathLog 'ERROR' "the reporter lock $($script:QwtDeathLockName) could not be opened ($(Format-QwtDeathForeign $_.Exception.Message 1024)) - $What is NOT done now"
        throw (New-Object System.TimeoutException 'reporter lock not opened')
    }
    $held = $false
    try { $held = $m.WaitOne($script:QwtDeathLockWaitMs) }
    catch [System.Threading.AbandonedMutexException] {
        $held = $true   # .NET hands the mutex over with the exception
        Write-QwtDeathLog 'ERROR' "the reporter lock $($script:QwtDeathLockName) was ABANDONED - its holder ended without releasing it, perhaps between a send and its notified line; this process owns it now and goes on with $What"
    }
    if (-not $held) {
        $m.Dispose()
        Write-QwtDeathLog 'ERROR' "the reporter lock $($script:QwtDeathLockName) was not free within $($script:QwtDeathLockWaitMs) ms - its holder is wedged, or another process holds the name; $What is NOT done now"
        throw (New-Object System.TimeoutException 'reporter lock not taken')
    }
    return $m
}
function Exit-QwtDeathLock {
    param([Parameter(Mandatory)]$Mutex)
    try { $Mutex.ReleaseMutex() } catch { }
    $Mutex.Dispose()
}
function Invoke-QwtDeathReport {
    param([Parameter(Mandatory)][string]$XmlText, [switch]$FromCatchUp)
    # THE GATE LINE (the header above the lock): the first record of ours in a process names itself, then the route's
    # gate is read, outside the lock. The parse is local and is done again under the lock, which decides everything;
    # one that throws here reads no gate, and throws again there as it always did. The route is tested first: it defines
    # $script:QwtNotifyGate, and without it that variable does not exist (a strict-mode caller would throw on it).
    if ((Get-Command Get-QwtNotifyErrorsGate -ErrorAction SilentlyContinue) -and $null -eq $script:QwtNotifyGate) {
        $pre = $null
        try { $pre = ConvertFrom-QwtDeathEvent -XmlText $XmlText } catch { }
        if ($pre -and $pre.ours) {
            Write-QwtDeathLog 'INFO' "$($pre.origin) is ours: reading the notify-errors gate from qubesdb before the reporter lock; its line under the lock follows"
            $null = Get-QwtNotifyErrorsGate
        }
    }
    $m = Enter-QwtDeathLock -What 'this record'
    try { return (Invoke-QwtDeathReportOne -XmlText $XmlText -FromCatchUp:$FromCatchUp) }
    finally { Exit-QwtDeathLock -Mutex $m }
}
function Invoke-QwtDeathReportOne {
    param([Parameter(Mandatory)][string]$XmlText, [switch]$FromCatchUp)
    $ev = ConvertFrom-QwtDeathEvent -XmlText $XmlText
    if (-not $ev.ours) {
        if ($ev.ignore) { Write-QwtDeathLog 'INFO' "$($ev.origin) ignored: $($ev.reason)"; return 'ignored' }
        Write-QwtDeathLog 'INFO' "$($ev.origin) not ours: $($ev.reason)"
        return 'not-ours'
    }
    # A DEGRADED STATE IS NOT A DEATH (QwtDeathDegradedIds): no death number, no ledger, no join, and none of the 'death n
    # this boot' count. Logged first, then sent under its constant id. ONLY ITS OWN TRIGGER SENDS IT, which fires for a
    # record as it is written. The catch-up judges a record without the live context, and in an AppVM the log, the
    # watermark and the route's markers on C: are its template's at every boot. Both states belong to the boot that met
    # them, and a restart is what point 1 asks for.
    # NOT RECORDED IN THE WATERMARK: the watermark exists for a death across a shutdown, which these are not. (A write of
    # it also used to stamp this boot over the previous boot's marks; only the catch-up's pass claims a boot now -
    # Write-QwtDeathWatermark -ClaimBoot.)
    # AHEAD OF THE ALREADY-REPORTED CHECK BELOW: that check knows deaths only. A degraded record is never put in the
    # notified set nor written as a DEATH line, so there it could only match another boot's death at the same record id -
    # an AppVM's Application log restarts from its template's at every boot, so its ids repeat. A second record of one
    # writer in a boot is the route's per-boot marker's to answer.
    if ($ev.kind -eq 'degraded') {
        if ($FromCatchUp) {
            Write-QwtDeathLog 'INFO' "$($ev.origin) is a degraded-state record - not sent by the catch-up, which cannot tell the boot that wrote it"
            return 'not-a-death'
        }
        $d = $script:QwtDeathDegradedIds[[int]$ev.eventId]
        $header = $ev.label.Substring(0, 1).ToUpperInvariant() + $ev.label.Substring(1)
        $code = "Application log event $($ev.eventId)"
        if ($ev.detail) { $code += ", $($ev.detail)" }
        $tech = Format-QwtNotifyTechLine -Subject $ev.exe -ProcessId $ev.pid -Code $code -Count 'first this boot' -Evidence 'qwt-deaths.log'
        Write-QwtDeathLog 'ERROR' "DEGRADED $($ev.origin): $header | $($d.next) | $tech"
        if (-not (Get-Command Send-QwtError -ErrorAction SilentlyContinue)) {
            Write-QwtDeathLog 'ERROR' "DEGRADED $($ev.origin) NOT notified: qwt-notify-error.ps1 is missing beside this script"
            return 'failed:transport'
        }
        # not 'notified to dom0 as': the harness counts that phrase as one death row
        $st = Send-QwtError -Component $ev.component -Id $d.id -Severity ACTION -Header $header -Next $d.next -Tech $tech
        if ($st -eq 'send') { Write-QwtDeathLog 'INFO' "DEGRADED $($ev.origin): dom0 notice $($ev.component).$($d.id) handed to notifhost" }
        elseif ($st -eq 'suppressed:duplicate') { Write-QwtDeathLog 'INFO' "DEGRADED $($ev.origin) not sent: the route already took $($ev.component).$($d.id) this boot" }
        else { Write-QwtDeathLog 'ERROR' "DEGRADED $($ev.origin) NOT notified: route status $st" }
        return $st
    }
    # ALREADY REPORTED? ASKED HERE, WHERE BOTH PATHS PASS (2026-10-29). These two predicates were
    # called from the catch-up ONLY, so they stopped the order they were written for - live first,
    # catch-up second, measured 2026-10-24 - and left the mirror order wide open. It fired five
    # days later in rel-40817518835 supervision-gate L8: the catch-up reported Application record
    # 293 at 08:58:49 and the live event-triggered pass reported the SAME record at 08:58:54,
    # dom0_death_rows=2 for one real death (L8W: broker_deaths=1 death_events=1). A double is P1 by
    # standing rule. The live path asks Register-QwtDeath, whose ledger is keyed on a volatile
    # per-boot token and the death identity - never on (channel, recordId) - so a record the
    # catch-up sent seconds earlier is still "new" to it.
    # ASKED BEFORE Register-QwtDeath, not after: registering a duplicate would consume a death
    # number and spend one of the 8-per-boot cap on a death the user was already told about.
    # ORDER IS THE CHEAP KEYED CHECK FIRST, the log scan only as the backstop for the case the
    # keyed one cannot cover (a shutdown that kills the process between the send and the persist).
    # That is the order the catch-up already used at :1589/:1591 and it is kept exactly.
    # Both fail OPEN - unreadable means report again - because a death the user is never told
    # about is the failure the catch-up exists to prevent (Jev re_report_direction 0.18).
    # recordId comes off the XML as TEXT (Get-QwtDeathNodeText), and both predicates take [long],
    # so an empty or non-numeric id must not reach them - it would throw inside the coercion, from
    # a guard whose whole contract is that it never costs a death its notification.
    $dupChecked = $false
    try {
        if ($ev.channel -and $ev.recordId) {
            $rid = [long]$ev.recordId
            $seen = $null
            try { $seen = Read-QwtDeathWatermark } catch { $seen = $null }
            $dupChecked = $true
            if ((Test-QwtDeathAlreadyNotified -Channel $ev.channel -RecordId $rid -Marks $seen) -or
                (Test-QwtDeathLoggedRecord    -Channel $ev.channel -RecordId $rid -Created $ev.created)) {
                Write-QwtDeathLog 'INFO' "$($ev.origin) $($ev.channel) record $rid was already reported - not notified again"
                return 'already-reported'
            }
        }
    } catch {
        # Fail OPEN, and say so: the death goes on to be reported. Silence here would turn a broken
        # guard into a dropped death, which is the one outcome this whole path exists to prevent.
        Write-QwtDeathLog 'WARN' "$($ev.origin) already-reported check failed ($($_.Exception.Message)) - reporting anyway"
    }
    if (-not $dupChecked) {
        Write-QwtDeathLog 'WARN' "$($ev.origin) has no usable channel/record id - the already-reported check could not run"
    }
    $boot = $null
    if (Get-Command Get-QwtNotifyBootStamp -ErrorAction SilentlyContinue) { $boot = Get-QwtNotifyBootStamp }
    if ($null -eq $boot) {
        # No boot identity: the death cannot be counted and the route will refuse. Still an ERROR here.
        # No token means the route could not be asked for one - qwt-notify-error.ps1 absent, or its
        # volatile key unreadable - so this death is neither counted against the cap nor notified.
        # Windows' own event log still holds the record.
        Write-QwtDeathLog 'ERROR' "DEATH $($ev.origin) $($ev.label) NOT notified: no per-boot token"
        return 'failed:transport'
    }
    $reg = Register-QwtDeath -Death $ev -Boot $boot
    if (-not $reg.new -and $reg.number -eq 0) {
        Write-QwtDeathLog 'INFO' "$($ev.origin) $($ev.label) - a $($ev.rec) record joins a death another record reported, and no death of $($ev.exe) in the last $($script:QwtDeathWindowSec) s lacks one: not a death on its own"
        return 'not-a-death'
    }
    $notice = Format-QwtDeathNotice -Death $ev -Number $reg.number
    $tag = 'AGAIN'
    if ($reg.new) { $tag = 'NEW' }
    # the notification carries ONE pointer (this log); the log's own line carries the rest of the record's places
    $more = "$($notice.Detail)"
    if ($ev.evidence) { $more += "; evidence $($ev.evidence)" }
    if ($ev.detail) { $more += "; $($ev.detail)" }
    Write-QwtDeathLog 'ERROR' "DEATH #$($reg.number) $tag $($ev.origin): $($notice.Header) | $($ev.label) | $($notice.Cause) | $($notice.Tech) | detail: $more"
    # DOM0 HEARS ONLY ABOUT WHAT DOM0 ASKED FOR (owner 2026-11-19: "updater should fail loud to dom0 only if update was
    # initiated by dom0. otherwise qube may be genuinely non-updateable and no dom0 bubbles should complain about the fact";
    # ADR-updater section 19). The scan task is started by its own triggers only - boot and interval - and never by dom0,
    # which starts QubesWindowsUpdateRun/Download through wu-update.ps1 and reads their result on its own call. So a scan
    # death stays here: logged above, recorded so the catch-up does not re-read it, and not sent.
    if ($ev.task -and $script:QwtDeathTaskNames.ContainsKey($ev.task) -and $script:QwtDeathTaskNames[$ev.task].scheduled) {
        Write-QwtDeathLog 'INFO' "DEATH #$($reg.number) not notified: the $($script:QwtDeathTaskNames[$ev.task].human) runs on its own schedule and dom0 did not ask for it"
        [void](Step-QwtDeathWatermark -Channel $ev.channel -RecordId $ev.recordId)
        return 'quiet:scheduled'
    }
    if (-not $reg.new) {
        # handled: it joined a death already reported. Record it, or the next boot calls it NEW.
        [void](Step-QwtDeathWatermark -Channel $ev.channel -RecordId $ev.recordId)
        return 'enriched'
    }
    if (-not (Get-Command Send-QwtError -ErrorAction SilentlyContinue)) {
        # A packaging gap in the reporting path, not a guest condition: the route ships beside this script, and
        # here it is not next to it.
    Write-QwtDeathLog 'ERROR' "DEATH #$($reg.number) NOT notified: qwt-notify-error.ps1 is missing beside this script"
        return 'failed:transport'
    }
    $id = 'death-' + $reg.number
    $st = Send-QwtError -Component $notice.Component -Id $id -Severity ACTION -Header $notice.Header -Next $notice.Next -Cause $notice.Cause -Tech $notice.Tech
    # The line names the record it told (Test-QwtDeathLoggedRecord reads exactly this): channel/event#id and its TimeCreated.
    $created = 'unknown'; if ($ev.created) { $created = $ev.created }
    if ($st -eq 'send') { Write-QwtDeathLog 'INFO' "DEATH #$($reg.number) notified to dom0 as $($notice.Component).$id for $($ev.origin) created $created" }
    elseif ($st -eq 'suppressed:cap') { # The cap bounds a crash storm; past it every further death is still logged here, just not sent.
    Write-QwtDeathLog 'ERROR' "DEATH #$($reg.number) NOT notified: the limit of 8 per boot is reached" }
    else { Write-QwtDeathLog 'ERROR' "DEATH #$($reg.number) NOT notified: route status $st" }
    # RECORD EVERY OUTCOME THE USER HAS ALREADY LIVED THROUGH, not just a successful send. A record
    # that came back 'enriched' joined a death someone was already told about, and one suppressed by
    # the per-boot cap was a deliberate silence - but the per-boot ledger is keyed on a VOLATILE
    # token and is empty after a reboot, so the catch-up would re-read either of them, call it NEW,
    # and put a fresh toast in front of the user for a death already handled. 'failed:transport' is
    # deliberately NOT recorded: that death never reached dom0. In THIS boot nothing sends it again - the
    # route has shown it as its window and holds its id for the boot (its marker is written before its
    # transport). The next boot's pass reads only Application 4001-4004 from before that boot, and those
    # it sends again; every other kind it does not read (owner 2026-10-16).
    if ($st -ne 'failed:transport') { [void](Step-QwtDeathWatermark -Channel $ev.channel -RecordId $ev.recordId) }
    return $st
}

# --- the catch-up pass: a death at SHUTDOWN still reaches dom0 ---------------------------------------
#
# MEASURED 2026-10-07 (the lifecycle retest, win11r-gz): this task is EVENT-TRIGGERED, and Task Scheduler refuses to
# launch an action while the system is going down - "Task Scheduler failed to launch action powershell.exe in instance
# ... of task \QwtDeathReporter. Additional Data: Error Value: 2147943515", which is ERROR_SHUTDOWN_IN_PROGRESS, once
# per shutdown in a five-cycle run. So a component that died during a shutdown was recorded by Windows and LOGGED by
# its supervisor, and its dom0 notification was silently dropped - the one moment the chain is needed most, because a
# shutdown is exactly when the agent's lifecycle is under stress.
#
# The fix is not to make the trigger survive shutdown (it cannot): it is to come back for it. A second task carries a
# BOOT trigger (PT90S) that runs this pass, which keeps a WATERMARK - the newest record id seen per channel, kept
# beside the marker store, per channel and monotonic. WHAT IT READS NOW: the records a live report of this boot failed
# on (Add-QwtDeathPending); Application 4001-4004 above the previous boot's mark (the one kind that crosses a boot);
# and, only on a second pass in the same boot, every record above this boot's marks. The first pass of every boot
# finds the watermark another boot's and records the end of each channel without judging the records before it (the
# previous boot's backlog, owner 2026-10-16), as a fresh install with no watermark does.
function Get-QwtDeathWatermarkPath {
    # <ProgramData>\Qubes, beside the route's marker store, which this reporter already writes as SYSTEM.
    $dir = $script:QwtDeathWatermarkDir
    if (-not $dir) { $dir = Get-QwtDeathLogDir }
    if (-not $dir) { return $null }
    try { if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null } } catch { return $null }
    return (Join-Path $dir 'qwt-death-watermark.json')
}
# THE WATERMARK AN EARLIER BUILD KEPT in the log directory, beside qwt-deaths.log. Before the first read or write in a
# process: if the new file is absent and the old one exists it is MOVED (one rename); if the move fails the old one is
# READ where it is, and deleted after the next successful write of the new one - an upgrade never re-reports the deaths
# the old watermark already covers. Returns the path to read.
$script:QwtDeathWatermarkMigrated = $false
$script:QwtDeathWatermarkOld = $null    # the old file, while it is the one to read (its move failed)
function Get-QwtDeathWatermarkReadPath {
    $p = Get-QwtDeathWatermarkPath
    if (-not $p) { return $null }
    if (-not $script:QwtDeathWatermarkMigrated) {
        $script:QwtDeathWatermarkMigrated = $true
        $ld = Get-QwtDeathLogDir
        if ($ld) {
            $old = Join-Path $ld 'qwt-death-watermark.json'
            if ($old -ne $p -and -not (Test-Path -LiteralPath $p) -and (Test-Path -LiteralPath $old)) {
                try { Move-Item -LiteralPath $old -Destination $p -ErrorAction Stop }
                catch {
                    # The reporter and the boot catch-up are separate tasks, so both can reach this move on the first
                    # boot: the one that loses finds the old file gone and the migrated one in place, and reads THAT -
                    # pointing it at the vanished old path would read an empty watermark and write it over the moved one.
                    if (Test-Path -LiteralPath $old) {
                        $script:QwtDeathWatermarkOld = $old
                        Write-QwtDeathLog 'WARN' "the watermark could not be moved from $old to $p ($($_.Exception.Message)) - read there until the next write"
                    } elseif (-not (Test-Path -LiteralPath $p)) {
                        Write-QwtDeathLog 'WARN' "the watermark could not be moved from $old to $p ($($_.Exception.Message)) and neither file is there now - this pass starts without one"
                    }
                }
            }
        }
    }
    if ($script:QwtDeathWatermarkOld) { return $script:QwtDeathWatermarkOld }
    return $p
}
function Read-QwtDeathWatermark {
    $p = Get-QwtDeathWatermarkReadPath
    if (-not $p -or -not (Test-Path -LiteralPath $p)) { return @{} }
    try {
        $o = Get-Content -LiteralPath $p -Raw -ErrorAction Stop | ConvertFrom-Json
        $h = @{}
        foreach ($n in $o.PSObject.Properties.Name) {
            # A 'notified/<channel>' entry is a LIST of record ids the live path has already sent;
            # casting it to [long] like a mark would destroy it (and throw on more than one id).
            if ($n -like "$($script:QwtDeathNotifiedKey)/*") { $h[$n] = @($o.$n | ForEach-Object { [long]$_ }) }
            else { $h[$n] = [long]$o.$n }
        }
        return $h
    } catch {
        Write-QwtDeathLog 'WARN' "the watermark could not be read ($($_.Exception.Message)), this pass only sets a new watermark"
        return $null          # NOT @{}: an unreadable watermark must not look like a fresh install; the caller then
                              # reports nothing and starts from the end of each channel
    }
}
function Write-QwtDeathWatermark {
    param([Parameter(Mandatory)][hashtable]$Marks, [switch]$ClaimBoot)
    [void](Get-QwtDeathWatermarkReadPath)   # the move above happens before a first WRITE too
    $p = Get-QwtDeathWatermarkPath
    if (-not $p) { return $false }
    try {
        # STAMP THE BOOT THIS MARK BELONGS TO. The file is on disk and therefore survives a reboot,
        # which is what let the catch-up read the PREVIOUS boot's backlog; the token is the volatile
        # registry key qwt-notify-error.ps1 mints per boot, so a watermark from another boot is
        # recognisable without a clock or a log. See Invoke-QwtDeathCatchUp.
        # ONLY A WRITER THAT MADE EVERY CHANNEL MARK THIS BOOT'S CLAIMS IT (-ClaimBoot): the catch-up's own pass. Any other
        # write keeps the boot the file already names, or none. The live path's Step-QwtDeathWatermark adds a record to
        # the notified set and touches no mark, and it used to stamp the running boot as well: a live report before this
        # boot's pass (PT90S - QubesAutologonGuard's PT30S, say) left the previous boot's marks claiming THIS boot, so the
        # pass did not re-seed and read the previous boot's whole backlog, records the live path had ignored judged
        # without their context among them.
        if ($ClaimBoot -and (Get-Command Get-QwtNotifyBootStamp -ErrorAction SilentlyContinue)) {
            $bt = Get-QwtNotifyBootStamp
            if ($null -ne $bt) { $Marks[$script:QwtDeathBootKey] = [long]$bt }
        }
        $tmp = "$p.tmp"
        ($Marks | ConvertTo-Json -Compress) | Set-Content -LiteralPath $tmp -Encoding UTF8 -ErrorAction Stop
        Set-QwtDeathFileReplaced -Temp $tmp -Path $p   # replace in one step, never a half-written file or none
        if ($script:QwtDeathWatermarkOld) {
            Remove-Item -LiteralPath $script:QwtDeathWatermarkOld -Force -ErrorAction SilentlyContinue
            $script:QwtDeathWatermarkOld = $null
        }
        return $true
    } catch {
        Write-QwtDeathLog 'WARN' "the watermark could not be written ($($_.Exception.Message)) - the next boot's pass may re-report an Application 4001-4004 only this file records as handled"
        return $false
    }
}
# ADVANCE THE MARK FOR ONE RECORD, which the LIVE path never did. MEASURED on win10-reinstall,
# acceptance run 38787325142: TaskScheduler record 345 was notified at 20:04:59, the guest rebooted,
# and the boot catch-up re-read from a mark that predated it and notified the user AGAIN at 20:09:51
# - the same record, both lines announcing themselves as NEW. A double notification is P1 here.
# Write-QwtDeathWatermark had exactly one caller, inside the catch-up pass, so the watermark's own
# promise - "per channel and monotonic, so a record is never reported twice" - held only for records
# the catch-up reported. The per-boot ledger cannot cover this: it is keyed on a VOLATILE registry
# token and resets every boot by design, which is right for "death N this boot" and useless across
# one. Monotonic: a mark never moves backwards, so an out-of-order or re-delivered record cannot
# rewind it and uncover records already seen.
# IT RECORDS THE RECORD, NOT A NEW HIGH-WATER MARK. Moving the channel's mark up to this record
# would claim the live path had SCANNED everything below it, and it has not: the live subscription
# only ever sees the events it is subscribed to. A death of ours sitting just below - one that
# arrived while this process was not running - would then be skipped by the catch-up and the user
# would never be told. A silently dropped death is the defect this whole route exists to prevent,
# so the notified ids are kept exactly, as a set ABOVE the mark, and the catch-up skips them. The
# catch-up prunes them when its own mark passes them, so the set stays small by construction.
# AND IT CLAIMS NO BOOT: the file keeps the boot it names (Write-QwtDeathWatermark without -ClaimBoot), because the
# channel marks beside the set are still the pass's that wrote them.
$script:QwtDeathNotifiedKey = 'notified'
$script:QwtDeathBootKey = 'boot'        # the per-boot token of the catch-up pass that wrote the marks
function Step-QwtDeathWatermark {
    param([Parameter(Mandatory)][string]$Channel, [Parameter(Mandatory)][string]$RecordId)
    if (-not $Channel -or $RecordId -notmatch '^\d+$') { return $false }
    $rid = [long]$RecordId
    $marks = Read-QwtDeathWatermark
    if ($null -eq $marks) { return $false }   # unreadable: the catch-up's own fresh-start rule owns that case
    if ($marks.ContainsKey($Channel) -and [long]$marks[$Channel] -ge $rid) { return $true }   # the mark already covers it
    $key = "$($script:QwtDeathNotifiedKey)/$Channel"
    $seen = @()
    if ($marks.ContainsKey($key)) { $seen = @($marks[$key]) }
    if ($seen -contains $rid) { return $true }
    $marks[$key] = @($seen + $rid | Sort-Object -Unique)
    return (Write-QwtDeathWatermark -Marks $marks)
}
function Test-QwtDeathMarkIsThisBoot {
    # Does this watermark belong to the boot that is running? The watermark file is on disk and
    # survives a reboot; the per-boot token is a VOLATILE registry value the kernel drops at
    # shutdown, so comparing the two answers the question with no clock and no log - which matters
    # because this guest's clock is corrected mid-boot and any timestamp comparison across a boot
    # is unsound here by measurement.
    param($Marks)
    if ($null -eq $Marks) { return $false }
    $now = $null
    if (Get-Command Get-QwtNotifyBootStamp -ErrorAction SilentlyContinue) { $now = Get-QwtNotifyBootStamp }
    # NO TOKEN IS NOT THIS BOOT. Without a boot identity nothing can show a record belongs to the
    # running boot, and an unprovable claim does not become a notification.
    if ($null -eq $now) { return $false }
    if (-not $Marks.ContainsKey($script:QwtDeathBootKey)) { return $false }
    try { return ([long]$Marks[$script:QwtDeathBootKey] -eq [long]$now) } catch { return $false }
}
function Test-QwtDeathAlreadyNotified {
    param([Parameter(Mandatory)][string]$Channel, [Parameter(Mandatory)][long]$RecordId, $Marks)
    if ($null -eq $Marks) { return $false }
    $key = "$($script:QwtDeathNotifiedKey)/$Channel"
    if (-not $Marks.ContainsKey($key)) { return $false }
    return (@($Marks[$key]) -contains $RecordId)
}

function Test-QwtDeathLoggedRecord {
    # Has THIS channel+record already been written up as a death in our own log? The notified-set in
    # the watermark cannot answer that across a shutdown: the live path notifies and then the machine
    # goes down before Write-QwtDeathWatermark persists the id, so the next boot has no record of it.
    # MEASURED 2026-10-24 on win11r-sup: the catch-up exemption re-reported a death the live reporter
    # had already sent - DEATH lines went 2 -> 4 for ONE injected death, dom0_loud_failures=2 - and a
    # double is P1 by standing rule.
    # THE LOG IS THE DURABLE MARKER: the notified line is appended right after the route accepted the notice, so a
    # record that reached the user is named in the log whatever the shutdown did to the watermark. Read-only, best
    # effort: a log we cannot read returns $false, which re-reports rather than drops - the safe direction for a death.
    # WRITTEN UP IS NOT TOLD. MEASURED 2026-10-24: the live reporter wrote `DEATH #1 NEW ...` 7 s after the kill and the
    # shutdown ended it before it could notify; a predicate keyed on the NEW line told the catch-up to skip it, and the
    # death reached the user from neither path. Only a notified line tells.
    # A RECORD ID IS NOT A RECORD, AND A DEATH NUMBER IS NO JOIN (DEATHRECORDIDREPEATSINAPPVM). An AppVM's Application log
    # is its template's again at every boot, so ids repeat, while this log on the private volume keeps every boot's
    # lines; and the death number restarts every boot. So the notified line names the record itself -
    # `DEATH #<n> notified to dom0 as <tag> for <channel>/<event>#<rid> created <FileTimeUtc>`, TimeCreated being an
    # identity, not a freshness comparison - and TOLD means exactly that a whole line naming THIS record exists. A
    # notified line without `for ... created` (written before this rule) names no record: the death is reported again -
    # the safe direction, at most one double, never a drop.
    param([Parameter(Mandatory)][string]$Channel, [Parameter(Mandatory)][long]$RecordId, [string]$Created = '')
    if ($Created -cnotmatch '^[0-9]{1,20}\z') { return $false }
    try {
        # THE DIRECTORY Write-QwtDeathLog APPENDS TO (Get-QwtDeathLogDir) - not $global:qwtLogPath, which is the shared
        # PS sink's own file; reading the wrong variable made this predicate answer $false everywhere, including in its
        # own test - AND %ProgramData%\Qubes, READ ONLY: an earlier build wrote there when LogDir was unset or refused a
        # line, and a record told there is still told.
        $dirs = @(Get-QwtDeathLogDir)
        if ($env:ProgramData) { $pd = Join-Path $env:ProgramData 'Qubes'; if ($dirs -notcontains $pd) { $dirs += $pd } }
        if (-not $dirs -or $dirs.Count -eq 0) { return $false }
        foreach ($dir in $dirs) {
          if (-not $dir -or -not (Test-Path -LiteralPath $dir)) { continue }
          foreach ($f in Get-ChildItem -LiteralPath $dir -Filter 'qwt-*death*.log' -ErrorAction SilentlyContinue) {
            $lines = @(Get-Content -LiteralPath $f.FullName -ErrorAction SilentlyContinue)
            # The WHOLE line, case-sensitive: Write-QwtDeathLog's '<yyyy-MM-dd HH:mm:ss> [INFO] ' and then the message, so
            # text inside another line cannot spell it. The time is any run without a space: ':' in that format is the
            # culture's time separator, and a guest whose culture writes 10.00.07 must still find its own lines.
            $told = '^[0-9]{4}-[0-9]{2}-[0-9]{2} [^ ]+ \[INFO\] DEATH #[0-9]+ notified to dom0 as .+ for ' +
                    [regex]::Escape($Channel) + '/[0-9]+#' + $RecordId + ' created ' + $Created + '\z'
            foreach ($ln in $lines) { if ([regex]::IsMatch($ln, $told)) { return $true } }
          }
        }
    } catch { }
    return $false
}

# A LIVE REPORT THAT FAILED IS LEFT FOR THE PASS. Every boot's pass seeds (the watermark is another boot's - only the
# pass claims a boot, Write-QwtDeathWatermark -ClaimBoot), so it marks the end of each channel and judges none of the
# records before it: a record of THIS boot that the live trigger launched the reporter for and that the reporter failed
# on was told nowhere, in this boot or the next. Before 933f9986 a live report early in the boot had stamped the boot,
# the pass read on from the previous boot's marks - the previous boot's backlog the owner refused on 2026-10-16 - and
# with them this boot's records: the only re-read in the boot a failed live report had, and 933f9986 took it away
# without naming it (audit finding #7).
# SO THE LIVE BRANCH NAMES THE RECORD IT FAILED ON, and the pass handles exactly those: records the trigger launched the
# reporter for in this boot - no boundary to find in a channel, nothing from before this boot read. One empty file per
# record, <boot token>.<record id>.<channel, escaped>, in the state directory beside the per-boot ledger, written
# WITHOUT the reporter lock (a refused lock is one of the failures it carries); a second write of one name is the same
# file. Only main's catch writes one - a live handling that THREW: the lock refused, the record unreadable, the ledger
# not written. A handling that RETURNED leaves no entry, 'failed:transport' included: the route has shown that death as
# its window and holds its id for the boot (its marker is written before its transport), so the same id sent again here
# would be suppressed - a resend under a fresh id is not this pass's.
# Never throws; an entry it cannot leave is said at ERROR, and that record is then handled by nothing.
function Get-QwtDeathPendingDir { return (Join-Path $script:QwtDeathStateDir 'death-pending') }
function Add-QwtDeathPending {
    param([Parameter(Mandatory)][string]$Channel, [Parameter(Mandatory)][long]$RecordId)
    $boot = $null
    if (Get-Command Get-QwtNotifyBootStamp -ErrorAction SilentlyContinue) { $boot = Get-QwtNotifyBootStamp }
    if ($null -eq $boot) {
        Write-QwtDeathLog 'ERROR' "$Channel record $RecordId is NOT left for the catch-up pass: there is no per-boot token to name its boot with"
        return
    }
    try {
        $dir = Get-QwtDeathPendingDir
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force -ErrorAction Stop | Out-Null }
        [IO.File]::WriteAllText((Join-Path $dir ('{0}.{1}.{2}' -f [long]$boot, $RecordId, [Uri]::EscapeDataString($Channel))), '')
        Write-QwtDeathLog 'INFO' "$Channel record $RecordId is left for the catch-up pass: this boot's pass handles it if it has not run yet, else the next boot's names it"
    } catch {
        Write-QwtDeathLog 'ERROR' "$Channel record $RecordId is NOT left for the catch-up pass ($(Format-QwtDeathForeign $_.Exception.Message 1024)) - nothing handles it again"
    }
}
# The pass's one way to take an entry away. One it cannot remove stays, and a later pass reads it again: said at WARN.
function Remove-QwtDeathPendingEntry {
    param([Parameter(Mandatory)][IO.FileInfo]$Entry)
    try { Remove-Item -LiteralPath $Entry.FullName -Force -ErrorAction Stop }
    catch { Write-QwtDeathLog 'WARN' "catch-up: the entry $(Format-QwtDeathForeign $Entry.Name 256) could not be removed ($(Format-QwtDeathForeign $_.Exception.Message 1024)) - a later pass reads it again" }
}

function Invoke-QwtDeathCatchUp {
    # Returns @{ reported = n; scanned = n; channels = @{...} }. Never throws: a catch-up that fails must not keep the
    # boot's other work from running, and it says so at ERROR.
    $r = @{ reported = 0; scanned = 0; channels = @{} }
    $marks = Read-QwtDeathWatermark
    $fresh = ($null -eq $marks)
    if ($fresh) { $marks = @{} }
    # THE PREVIOUS BOOT'S BACKLOG IS NOT READ. Owner, 2026-10-16: reporting it "is misleading and
    # overreaching". A record from before this boot describes a machine state that no longer exists
    # - the component it names has since been restarted by the boot that is running now - so a toast
    # about it tells the user about a condition they cannot act on and that may well be gone.
    #
    # It also removes the reason the shutdown excuse existed. Task Scheduler refuses to launch an
    # action while the system is going down, so the kills it performs at shutdown were only ever
    # visible to THIS pass; the pass had to guess, from its own existence, that a record it could
    # not have witnessed was a shutdown reap rather than a death - and that guess is what put "The
    # PV NIC setup task failed" in front of the user for tasks Windows had simply stopped. Nothing
    # from another boot is read now, so there is nothing to excuse and no guess to make.
    #
    # The boundary is the per-boot token (volatile registry, minted by qwt-notify-error.ps1 and
    # dropped by the kernel at shutdown), NOT a clock or a log: this guest's clock is corrected
    # mid-boot, so any timestamp comparison across a boot is unsound here by measurement.
    $seed = ($fresh -or -not (Test-QwtDeathMarkIsThisBoot $marks))
    $next = @{}
    # THE PASS CLAIMS THIS BOOT ONLY FOR MARKS IT MADE THIS BOOT'S (Write-QwtDeathWatermark -ClaimBoot). Two marks a seeding
    # pass writes are still the previous boot's: a channel it could not read keeps its old mark, and the Application mark
    # held below an earlier boot's record the lock refused. Claimed, a second pass in this boot would read on from them.
    $claim = $true
    # FIRST, THE RECORDS A LIVE REPORT OF THIS BOOT FAILED ON (Add-QwtDeathPending), seeding or not: they are this boot's by
    # their token, so they are handled as the live path handles them (not -FromCatchUp, which is for a record whose boot
    # is not known). A handling that returns removes the entry; one that throws keeps it, and nothing reads it again in this
    # boot - the next boot's pass names it. An entry of another boot is named at ERROR and removed, and is not reported:
    # a record from before this boot is not this boot's news (owner 2026-10-16); Application 4001-4004 keep their own rule
    # below. $handled keeps the scan and the pre-boot pass below from handing one of them over a second time.
    $handled = @{}
    $pendingBoot = $null
    if (Get-Command Get-QwtNotifyBootStamp -ErrorAction SilentlyContinue) { $pendingBoot = Get-QwtNotifyBootStamp }
    $pendingDir = Get-QwtDeathPendingDir
    $pending = @()
    if (Test-Path -LiteralPath $pendingDir) {
        try { $pending = @(Get-ChildItem -LiteralPath $pendingDir -File -ErrorAction Stop | Sort-Object Name) }
        catch { Write-QwtDeathLog 'ERROR' "catch-up: $pendingDir could not be listed ($(Format-QwtDeathForeign $_.Exception.Message 1024)) - no record a live report of this boot failed on is handled" }
    }
    if ($pending.Count -gt 0 -and $null -eq $pendingBoot) {
        Write-QwtDeathLog 'ERROR' "catch-up: $($pending.Count) record(s) a live report failed on are NOT handled: there is no per-boot token, so their boot cannot be told"
        $pending = @()
    }
    foreach ($pf in $pending) {
        $part = $pf.Name.Split([char]'.', 3)
        if ($part.Count -ne 3 -or $part[0] -cnotmatch '^-?[0-9]{1,20}\z' -or $part[1] -cnotmatch '^[0-9]{1,20}\z') {
            Write-QwtDeathLog 'WARN' "catch-up: $(Format-QwtDeathForeign $pf.Name 256) in $pendingDir is not a record a live report left - removed"
            Remove-QwtDeathPendingEntry -Entry $pf
            continue
        }
        $prid = [long]$part[1]
        $pch = [Uri]::UnescapeDataString($part[2])
        if ([long]$part[0] -ne [long]$pendingBoot) {
            Write-QwtDeathLog 'ERROR' "catch-up: $pch record $prid, which a live report failed on in an earlier boot, was never handled there - this pass does not hand it over: a record from before this boot is not this boot's news (only our own Application 4001-4004 cross a boot, read by the pre-boot pass below)"
            Remove-QwtDeathPendingEntry -Entry $pf
            continue
        }
        $r.scanned++
        try {
            $pe = @(& $script:QwtDeathReadEvents $pch "*[System[EventRecordID=$prid]]" 1)
            if ($pe.Count -eq 0) { throw "$pch holds no record $prid" }
            $verdict = Invoke-QwtDeathReport -XmlText $pe[0].ToXml()
            $handled["$pch/$prid"] = $true
            Remove-QwtDeathPendingEntry -Entry $pf
            Write-QwtDeathLog 'INFO' "catch-up: $pch record $prid, which a live report of this boot failed on, is handled now ($verdict)"
            if ($verdict -notin @('not-ours', 'ignored', 'not-a-death', 'already-reported', 'quiet:scheduled')) { $r.reported++ }
        } catch [System.TimeoutException] {
            # REFUSED BY THE LOCK (Enter-QwtDeathLock logged why), as the pre-boot pass below stops on it: the next file would
            # wait as long and be refused as well, so this costs the pass one wait against its PT5M, not one per file.
            Write-QwtDeathLog 'ERROR' "catch-up: $pch record $prid, which a live report of this boot failed on, was NOT handled - the reporter lock refused it; it and the files after it are left, and nothing reads them again in this boot"
            break
        } catch {
            Write-QwtDeathLog 'ERROR' "catch-up: $pch record $prid, which a live report of this boot failed on, could not be handled now either ($(Format-QwtDeathForeign $_.Exception.Message 1024)) - nothing reads it again in this boot"
        }
    }
    foreach ($ch in @('Application', 'System', 'Microsoft-Windows-TaskScheduler/Operational')) {
        $from = if ($marks.ContainsKey($ch) -and -not $seed) { [long]$marks[$ch] } else { -1 }
        $newest = $from
        $held = $null       # the pre-boot pass's hold below a record the lock refused
        try {
            # THE WATERMARK IS THE BOUND, NOT A COUNT. This read was `-MaxEvents 400`, which takes
            # the NEWEST 400 records - so if more than 400 arrived since the mark, the oldest of
            # them were never examined while $newest still jumped to the newest of the 400 and the
            # mark moved past them. Those records are then skipped FOREVER: a death of ours in that
            # gap is never reported and the user is never told. Same trap as the shutdown probe's
            # old `-MaxEvents 20`, and the silent direction is the dangerous one here.
            # Asking for EventRecordID > the mark returns exactly the unseen records, however many
            # that is; on a fresh run there is no mark, and the pass only records the end of each
            # channel rather than reporting the machine's whole history, so one record is enough.
            if ($from -lt 0) { $evs = @(& $script:QwtDeathReadEvents $ch '*' 1) }
            else { $evs = @(& $script:QwtDeathReadEvents $ch "*[System[EventRecordID>$from]]") }
        } catch {
            Write-QwtDeathLog 'WARN' "catch-up: $ch could not be read ($($_.Exception.Message))"
            if ($marks.ContainsKey($ch)) { $next[$ch] = $marks[$ch]; if ($seed) { $claim = $false } }
            continue
        }
        # THE MARK ONLY MOVES PAST RECORDS THAT WERE ACTUALLY HANDLED. It used to advance for every
        # record seen, including one whose processing THREW - the failure was logged at WARN and the
        # mark moved past it anyway, so that record was never looked at again and a death inside it
        # was lost in silence. Now a record that cannot be read stops this channel's mark where it
        # is: the pass says so, and the next boot tries again. A channel that stalls is loud and
        # recoverable; a death dropped quietly is neither.
        foreach ($e in ($evs | Sort-Object RecordId)) {
            $rid = [long]$e.RecordId
            if ($from -lt 0) { if ($rid -gt $newest) { $newest = $rid }; continue }   # first run: the end only
            if ($rid -le $from) { continue }                       # already seen
            if ($handled.ContainsKey("$ch/$rid")) { $newest = $rid; continue }   # handled above, as a live report left it
            # and the live path may already have notified this exact record, in this or an earlier
            # boot - that is what kept record 345 from being sent to the user twice.
            if (Test-QwtDeathAlreadyNotified -Channel $ch -RecordId $rid -Marks $marks) { $newest = $rid; continue }
            $r.scanned++
            try {
                # Invoke-QwtDeathReport decides itself whether a record is one of ours ('not-ours' / 'ignored') and
                # dedupes per boot, so the catch-up hands it every new record and counts what it accepted. The
                # subscription's XPath is not available here - this is a scan, and the classifier is the same one.
                $verdict = Invoke-QwtDeathReport -XmlText $e.ToXml() -FromCatchUp
                if ($verdict -notin @('not-ours', 'ignored', 'not-a-death', 'already-reported', 'quiet:scheduled')) {
                    Write-QwtDeathLog 'INFO' "catch-up: $ch record $rid was never reported (its trigger could not run) - reported now ($verdict)"
                    $r.reported++
                }
                $newest = $rid      # handled: the mark may pass it
            } catch {
                Write-QwtDeathLog 'WARN' "catch-up: $ch record $rid could not be read ($(Format-QwtDeathForeign $_.Exception.Message 1024)) - this channel's watermark stays at $newest; past it the next boot's pass reads only Application 4001-4004"
                break               # do NOT advance past a record we could not read
            }
        }
        # OUR OWN DEATH RECORDS CROSS THE BOOT BOUNDARY. Everything above keeps the 2026-10-16
        # refusal exactly as it was; this is a narrow second pass for Application 4001-4004 only.
        #
        # WHY THEY ARE DIFFERENT. What that decision removed was a GUESS: the pass had to infer,
        # from its own existence, that a record it could not have witnessed was a shutdown reap
        # rather than a death, and that inference put "The PV NIC setup task failed" in front of
        # users for tasks Windows had merely stopped. A 4001-4004 needs no inference - our own agent
        # or watchdog wrote it, naming the executable, its pid and how long it ran, and saying it
        # exited WITHOUT BEING ASKED TO. The TaskScheduler 201/203 records, where the guess actually
        # lived, stay refused, and so does every other Application record.
        #
        # MEASURED 2026-10-23 on win11r-sup (4.3.37+agent.354a79af8f01), the case this exists for:
        # the de-slice broker was ended at 23:29:09.275 and the machine shut down 4.5 s later. The
        # agent recorded the death (4002, "wgcbroker.exe, PID 7784 ... exited without being asked
        # to"), the reporter's trigger could not run because Task Scheduler refuses actions during a
        # shutdown, and at the next boot this pass re-seeded and reported nothing:
        #     dom0_death_rows = 0 - THE DEATH REACHED DOM0 NEVER.
        # An earlier injection the same evening happened to have the live reporter win the race, so
        # delivery depended on a race it usually loses. Owner, on this: "it should had been on
        # stick. And seen on the next boot" / "The supervisor discipline was here to HANDLE that,
        # not to break it." Jev: exempt-our-death-ids 0.92.
        #
        # THE BOUND IS THE STORED EventRecordID, not a clock (this guest's clock is corrected
        # mid-boot, so cross-boot timestamps are unsound here) and not the per-boot token. An id is
        # what the channel itself counts. IT CAN STILL BE WRONG IN ONE WAY: a cleared or rolled-over
        # channel starts again from a lower id, and then the stored mark is meaningless. So the pass
        # refuses to claim a backlog when the channel's newest id is BELOW the mark it remembers -
        # Jev rated the unguarded id only 0.38 as a cross-reboot bound, and this is that guard.
        if ($seed -and $ch -eq 'Application' -and $marks.ContainsKey($ch)) {
            $prev = [long]$marks[$ch]
            if ($newest -ge 0 -and $newest -lt $prev) {
                Write-QwtDeathLog 'WARN' "catch-up: $ch newest record $newest is BELOW the remembered mark $prev - the channel was cleared or rolled over, so no backlog is claimed"
            } elseif ($prev -ge 0) {
                try {
                    $ours = @(& $script:QwtDeathReadEvents $ch (
                        "*[System[EventRecordID>$prev and (EventID=4001 or EventID=4002 or EventID=4003 or EventID=4004)]]"))
                } catch { $ours = @() }
                foreach ($e in ($ours | Sort-Object RecordId)) {
                    $rid = [long]$e.RecordId
                    if ($handled.ContainsKey("$ch/$rid")) { continue }   # this boot's, handled above as a live report left it
                    if (Test-QwtDeathAlreadyNotified -Channel $ch -RecordId $rid -Marks $marks) { continue }
                    # AND the log, because a shutdown can stop the notified-set from ever being written
                    $created = ''
                    try { $t1 = Get-QwtDeathRecordTime ([xml]$e.ToXml()); if ($null -ne $t1) { $created = "$($t1.ToFileTimeUtc())" } } catch { }
                    if (Test-QwtDeathLoggedRecord -Channel $ch -RecordId $rid -Created $created) {
                        Write-QwtDeathLog 'INFO' "catch-up: $ch record $rid was already written up in this log - not reported again"
                        continue
                    }
                    $r.scanned++
                    try {
                        $verdict = Invoke-QwtDeathReport -XmlText $e.ToXml() -FromCatchUp
                        if ($verdict -notin @('not-ours', 'ignored', 'not-a-death', 'already-reported', 'quiet:scheduled')) {
                            Write-QwtDeathLog 'INFO' "catch-up: $ch record $rid is OUR death record from before this boot (its trigger could not run - a shutdown refuses them) - reported now ($verdict)"
                            $r.reported++
                        }
                    } catch [System.TimeoutException] {
                        # REFUSED BY THE LOCK (Enter-QwtDeathLock logged why): never a mark past it. The channel's
                        # mark is held below this record, so the next boot's pass reads it and every later one again.
                        $held = $rid - 1
                        Write-QwtDeathLog 'ERROR' "catch-up: $ch record $rid (ours, pre-boot) was NOT handled - the reporter lock refused it; this channel's mark stays at $held and the next boot reads it again"
                        break
                    } catch {
                        Write-QwtDeathLog 'WARN' "catch-up: $ch record $rid (ours, pre-boot) could not be read ($(Format-QwtDeathForeign $_.Exception.Message 1024))"
                    }
                }
            }
        }
        if ($null -ne $held -and $held -lt $newest) { $newest = $held; $claim = $false }
        if ($newest -ge 0) { $next[$ch] = $newest }
        $r.channels[$ch] = @{ from = $from; to = $newest }
    }
    # THE WRITE IS UNDER THE REPORTER LOCK, OVER THE FILE AS IT IS NOW. $marks was read at pass start, and a live
    # instance may have stepped a record into the notified set since; for 'enriched', 'quiet:scheduled' and a capped,
    # gated or rejected record that id is its only trace (no notified line is written but for a send), so writing
    # $next as built would drop it and the next boot would tell that record again - a double. So the file is re-read
    # under the lock, and the notified set written is the UNION of both reads. Refused, nothing is written (ERROR):
    # the marks stay where they were, so the next pass reads from the earlier ones, and what this pass handled is
    # answered there by its notified id or line - a record handled twice is asked twice, never told twice.
    $lk = $null
    try { $lk = Enter-QwtDeathLock -What "the catch-up's watermark write" }
    catch { Write-QwtDeathLog 'ERROR' "catch-up: the watermark is NOT written this pass - the next pass reads from the earlier marks" }
    if ($null -ne $lk) {
        try {
            $now = Read-QwtDeathWatermark
            if ($null -eq $now) { $now = @{} }
            # PRUNE: once this pass's mark covers a notified id, the set no longer needs it. Carrying the
            # rest forward is what keeps a live-notified record suppressed across the next boot.
            $ids = @{}
            foreach ($src in @($marks, $now)) {
                foreach ($k in @($src.Keys)) {
                    if ($k -notlike "$($script:QwtDeathNotifiedKey)/*") { continue }
                    if (-not $ids.ContainsKey($k)) { $ids[$k] = @() }
                    $ids[$k] += @($src[$k])
                }
            }
            foreach ($k in @($ids.Keys)) {
                $chan = $k.Substring($script:QwtDeathNotifiedKey.Length + 1)
                $mark = if ($next.ContainsKey($chan)) { [long]$next[$chan] } else { -1 }
                $keep = @(@($ids[$k]) | ForEach-Object { [long]$_ } | Where-Object { $_ -gt $mark } | Sort-Object -Unique)
                if ($keep.Count -gt 0) { $next[$k] = $keep }
            }
            [void](Write-QwtDeathWatermark -Marks $next -ClaimBoot:$claim)
        } finally { Exit-QwtDeathLock -Mutex $lk }
    }
    $left = ''
    if ($handled.Count -gt 0) { $left = " - beyond the $($handled.Count) record(s) a live report of this boot failed on, handled first" }
    if ($fresh) {
        Write-QwtDeathLog 'INFO' ("catch-up: no watermark yet - this pass recorded the end of each channel and reported nothing " +
                                  "(a fresh install does not replay the machine's history)$left")
    } elseif ($seed) {
        Write-QwtDeathLog 'INFO' ("catch-up: the watermark is from another boot - the end of each channel is recorded and " +
                                  "nothing is reported; a record from before this boot is not this boot's news$left")
    } else {
        Write-QwtDeathLog 'INFO' "catch-up: $($r.scanned) new record(s) since the last pass, $($r.reported) death(s) reported"
    }
    return $r
}

# --- main: the task's action ------------------------------------------------------------------------
if (-not $script:QwtDeathLibraryOnly) {
    $exitCode = 0
    try {
        $xmlText = $null
        if ($CatchUp) {
            # the boot pass (see Invoke-QwtDeathCatchUp): no record on the command line, nothing to read back
            [void](Invoke-QwtDeathCatchUp)
        } elseif ($EventXmlFile) {
            $xmlText = [IO.File]::ReadAllText($EventXmlFile)
        } elseif ($Channel -and $RecordId -gt 0) {
            $e = @(& $script:QwtDeathReadEvents $Channel "*[System[EventRecordID=$RecordId]]" 1)
            if ($e.Count -eq 0) { throw "$Channel holds no record $RecordId" }
            $xmlText = $e[0].ToXml()
        } else {
            Write-QwtDeathLog 'ERROR' 'usage: -Channel <log> -RecordId <n> (the task''s ValueQueries), -EventXmlFile <file>, or -CatchUp (the boot pass)'
            $exitCode = 2
        }
        if ($xmlText) { [void](Invoke-QwtDeathReport -XmlText $xmlText) }
    } catch {
        Write-QwtDeathLog 'ERROR' "reporter failed on $Channel record $RecordId : $(Format-QwtDeathForeign $_.Exception.Message 1024)"
        if ($Channel -and $RecordId -gt 0) { Add-QwtDeathPending -Channel $Channel -RecordId $RecordId }   # the pass handles it
        $exitCode = 1
    }
    exit $exitCode
}
