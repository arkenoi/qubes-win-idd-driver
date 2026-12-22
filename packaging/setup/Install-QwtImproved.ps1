<#
.SYNOPSIS
    Install QWT-NG 4.3 (Qubes Windows Tools rebuilt from upstream 4.2.2 sources with the
    improved GUI agent) onto a clean Windows guest, or over a guest that already has QWT
    installed.

.DESCRIPTION
    This is a FULL install, not an overlay: it runs the real QWT installer.msi produced by
    the `qwt-full` CI workflow, which contains our gui-agent.exe / gui-watchdog.exe and
    every other component bit-identical to the shipped ITL 4.2.2 MSI.

    Two stages, because our binaries are TEST-SIGNED and Windows must be rebooted after
    `bcdedit /set testsigning on` before it will load them:

      stage 1  copy payload to disk, verify hashes, trust the signing certificates,
               seed the gui-agent registry defaults, enable testsigning, reboot
      stage 2  verify testsigning is active, decide the upgrade mode for any previously
               installed QWT (in place for older/equal, remove-first ONLY for a genuine
               downgrade - see the branch at 'IN-PLACE MSI MAJOR UPGRADE'), install
               vc_redist, run msiexec with QWTNG_SERIALSTART=1 (the MSI registers QWT's
               services but does NOT start them), start QdbDaemon and observe it RUNNING and
               READY (the device work reads the live qubesdb) while QrexecAgent stays HELD
               (Start-QwtServicesSerially, docs/ADR-boot.md 1), do the device work with no
               qrexec service open - xenvif/xencons, the IddCx display driver installed AND
               ACTIVATED, the overlays, the PV NIC priming latch, the shipping state - THEN
               start QrexecAgent, observed RUNNING (Start-HeldQrexecAgent, docs/ADR-boot.md 2;
               on the -Auto -RebootAtEnd path only right before the power-off, to tell dom0
               gui=1/gui-emulated=0 and nothing else - Start-QrexecAgentForGuiOnlyAdvertise),
               deploy the Windows Update agent
               (no device work; after the release), reboot

    The stage is DETECTED, not remembered: if testsigning is not active in the current
    boot we are in stage 1, otherwise stage 2. Re-running the script is safe.

    WHY THE UNINSTALL-FIRST PATH EXISTS AT ALL (measured 2026-08-06, FINDINGS.md). It is
    NOT the normal upgrade path - since the 4.3.0 version bump an older or equal QWT is an
    in-place MajorUpgrade/reinstall and nothing is removed, because removal reverts the boot
    disk toward emulated IDE and can bugcheck 0x7B. Uninstall-first survives only for an
    installed version STRICTLY NEWER than this package. What it was built for: on a guest that
    already had QWT, msiexec returned 3010 "success" and every component updated EXCEPT
    gui-agent.exe, which kept the pre-existing build - verified across a reboot, so it is
    not deferred file replacement. It is the Windows Installer file-versioning rule: an
    existing file whose version is >= the incoming one is not overwritten, and our
    binaries carry no increasing FILEVERSION. Removing the old product and deleting the
    leftover binaries makes the versioning rule inapplicable; REINSTALLMODE=amus on the
    install command line is the second, independent belt.

.PARAMETER Auto
    Reboot automatically at the end of each stage and resume via RunOnce. Without it the
    script stops and tells you to reboot and re-run.

.PARAMETER AcceptPvDiskUpgrade
    Proceed with removing an existing QWT even though the C: boot disk is on the Xen PV
    disk path (xenvbd, boot-start). Without it the script refuses: uninstalling stock QWT
    reverts the boot disk toward emulated IDE, which Windows has by then demoted from
    boot-start, so the intermediate reboot the removal needs can bugcheck 0x7B
    INACCESSIBLE BOOT DEVICE. Read the UPGRADING FROM STOCK QWT section of README.txt
    (including the recovery recipe) before passing this.

.PARAMETER NoIddDriver
    Do NOT activate the Qubes IddCx display driver; leave the guest on the emulated Basic
    Display Adapter. IDD activation is ON BY DEFAULT (it is the point of this package -
    arbitrary resolutions that follow the dom0 window, no oversized BDA snapping) and is
    non-fatal: if it fails the install still succeeds on the BDA.

.PARAMETER InstallIddDriver
    Deprecated no-op (IDD is default-on). Kept so old command lines and /idd still parse.
    Also install and ACTIVATE the Qubes IddCx display driver: the package is staged with
    pnputil, the root-enumerated device (root\qubesidd; root\iddsampledriver on a guest
    installed before 4.3.31) is created with devcon,
    and once it binds the emulated VGA adapter (PCI display class CC_0300) is DISABLED,
    so the desktop comes up on the IDD after the final reboot. The gui-agent installed
    by this same stage publishes the mode list to HKLM\SOFTWARE\QubesIDD\Modes at
    runtime. Recovery: re-enable the VGA adapter (its InstanceId is in the result JSON)
    and reboot - see README.txt. Default: off.

.PARAMETER NoMoveUsers
Omit MoveUsers, leaving C:\Users on the root volume. Recovery use only.

.PARAMETER NoPvDisk
Omit the Xen PV disk drivers (xenvbd). Leaves the guest on emulated IDE. Diagnostic use only.

.PARAMETER NoPvNetwork
    Drop PvDriversNetwork from ADDLOCAL. See the NETWORKING caveat in README.txt.

.PARAMETER ResumeAfterUninstall
    INTERNAL. Set only by the boot-resume task this script arms for itself when removing
    the previously installed QWT demanded a reboot. It makes the resumed run skip the
    detect/uninstall phase and go straight to the install phase.

.PARAMETER WorkDir
    Where the payload is copied to before installing. Default C:\qwt-improved-setup.

.OUTPUTS
    Human-readable progress, plus a machine-readable trailer:
        === RESULT === {json}
    Exit codes: 0 = this stage completed, 10 = stage completed and another boot is required
    before re-running, anything else = failure.
    On the -Auto (unattended) path the process POWERS THE GUEST OFF at each transition rather
    than rebooting it (see Emit-ResultThenPowerOff for why): a Qubes HVM is on_reboot=destroy /
    on_poweroff=destroy, so the qube goes Halted and the CALLER starts it again to continue
    (stage 1 -> stage 2) or to reach the finished state (-RebootAtEnd). The interactive path
    (no -Auto) exits 10 and asks the operator to restart manually, except at the end of an upgrade
    that leaves the guest with no display path: there dom0 is told that the qube shuts down and to
    start it again, and the guest powers off.
#>
[CmdletBinding()]
param(
    [switch]$Auto,
    # Power the guest off at the END of the install as well (the name is kept for the /reboot
    # switch's back-compat; on the -Auto path a "reboot" is realised as a power-off - see
    # Emit-ResultThenPowerOff). OFF by default: the install costs ONE guest power-off (the
    # testsigning transition between the two stages) and the PV drivers hand over from their
    # emulated counterparts at the qube's next start, exactly as stock QWT leaves it. A second
    # power-off means the caller has to start the qube one more time to reach the finished state;
    # with -RebootAtEnd off, stage 2 instead leaves the guest running (qrexec answers in that
    # boot; the PV handover completes on the following start).
    [switch]$RebootAtEnd,
    # IDD activation is default-on: the IddCx driver is the display point of this package
    # (arbitrary resolutions following the dom0 window, no Basic-Display-Adapter snapping).
    # -NoIddDriver (/noidd) leaves the guest on the emulated BDA - a reduced configuration,
    # not a broken one, and the supported escape hatch when the IDD misbehaves on a given
    # host. -InstallIddDriver is a harmless no-op kept so /idd still parses.
    [switch]$NoIddDriver,
    [switch]$InstallIddDriver,
    [switch]$NoPvNetwork,

    # INERT since 2026-08-15. It used to override the PV-boot-disk gate; that gate is now a
    # hard refusal because the failure was reproduced and could not be recovered from inside
    # the guest (see the refusal message in stage 2). Still accepted so existing command lines
    # and scripts do not break - it just warns and changes nothing.
    [switch]$AcceptPvDiskUpgrade,

    # Skip the app hardware-acceleration pre-tweak (disable-hw-accel.ps1): HKLM policies
    # that make Chrome/Edge/Brave/Firefox/Slack and (per-user) Office render in software.
    # On a GPU-less guest the GPU path is emulation at best and a common source of
    # rendering artifacts and capture-hostile repaint storms, so the tweak is ON by
    # default; this exists for guests where the admin manages those policies themselves.
    [switch]$NoAppTweaks,

    # Skip the Windows Update agent (install-updater-agent.ps1). It is ON by default because
    # dom0 owns updates in this model: the guest reports availability, dom0 installs, and
    # Windows' own auto-update is turned off. Use this only where updates are managed some
    # other way - a guest without it will neither report updates nor answer the Update GUI.
    [switch]$NoUpdaterAgent,

    # /nodefender (owner 2026-12-11). Switches Microsoft Defender's real-time protection off - policy
    # keys plus the preference, Defender's scheduled scans disabled - and VERIFIES it by effect
    # (Get-MpComputerStatus). Under Tamper Protection Windows ignores both while reporting success
    # (Learn, "Tamper protection overview"), so the install REFUSES before it changes anything and
    # names the switch to turn off. A guest whose Defender is not running (tiny11sc) has nothing to do.
    [switch]$DisableDefender,

    # PRIVACY OPT-INS (owner 2026-12-13). Every install switches DiagTrack (telemetry) off and blocks Start's and Search's
    # outbound network (Set-QwtPrivacyDefaults); these give each back. /telemetry keeps DiagTrack as Windows has it.
    # /startmenuweb leaves Start and Search their network and their web results (Bing). /disablestartmenu switches the
    # Start menu off and publishes no dom0 Start entry. /inputpanel keeps the touch keyboard, handwriting and voice typing,
    # which every install otherwise switches off (keys come from dom0; owner 2026-12-13: «no guest-specific input methods»).
    [switch]$KeepTelemetry,
    [switch]$StartMenuWeb,
    [switch]$DisableStartMenu,
    [switch]$KeepInputPanel,
    # An opt-in is recorded and holds across later installs that do not repeat it (Set-QwtPrivacyDefaults). /defaultprivacy
    # clears the record first, so only the switches given on THIS run apply. The setup window always passes it: its boxes
    # start from the record, and what is ticked when you press Install is the whole choice.
    [switch]$ClearPrivacyChoices,

    # Escape hatch only. PV disk is ON by default because stock QWT installs it by default
    # and emulated IDE is markedly slower; use this only to isolate a suspected xenvbd fault.
    [switch]$NoPvDisk,

    # Escape hatch. MoveUsers is ON by default (stock does it, and the private volume is where
    # user data belongs); this exists only to recover a guest that fails to boot after it.
    [switch]$NoMoveUsers,
    [switch]$ResumeAfterUninstall,

    # AUTOLOGON. A Qubes Windows guest that stops at a sign-in screen is unreachable (no qrexec
    # session) and, in seamless mode, invisible (the sign-in screen is not displayed). The
    # installer therefore arms autologon: pass the account password here for an unattended
    # install, or let it prompt. -NoAutologon opts out and says what that costs.
    [string]$AutologonPassword,
    # INTERNAL - set by install.cmd, never by a user. The password arrives in the environment
    # variable QWT_AUTOLOGON_PW of THIS process instead of on the command line: an argv token of a
    # long-lived powershell.exe is readable by any local process (Win32_Process.CommandLine,
    # process-creation auditing), which is exactly what set-autologon.ps1 stores it as an LSA secret
    # to avoid. The variable is read once, at script start, and scrubbed from the environment before
    # any child process (certutil, msiexec, ...) could inherit it.
    [switch]$AutologonPasswordFromEnv,
    [string]$AutologonUser,
    [switch]$NoAutologon,

    [string]$WorkDir = 'C:\qwt-improved-setup'
)

$ErrorActionPreference = 'Stop'
# Version 1.0 deliberately: 2.0 turns "read a property that is absent" into a terminating
# error, and this script reads optional registry values and optional manifest keys on a
# machine we cannot debug interactively.
Set-StrictMode -Version 1.0

$script:LogFile = 'C:\qwt-improved-install.log'
$script:Result  = [ordered]@{
    stage        = 'unknown'
    ok           = $false
    reboot_needed = $false
    error        = $null
    detail       = [ordered]@{}
}
# Which front end started this run: Setup-Gui.ps1 sets QWT_FRONTEND=window for the engine it starts; anything
# else (install.cmd's console path, /auto, the stage-2 task) is the console. Read once and scrubbed, so no child
# inherits it. It is the only witness of the window: both paths otherwise write the same log.
$script:Result.detail.frontend = if ("$([Environment]::GetEnvironmentVariable('QWT_FRONTEND'))" -eq 'window') { 'window' } else { 'console' }
[Environment]::SetEnvironmentVariable('QWT_FRONTEND', $null)
# Whether -AutologonPassword was given on THIS command line. Read here, at script scope, because
# inside a function $PSBoundParameters is that function's own, and because an unbound [string]
# parameter is '' - not $null - so the value alone cannot tell "passed empty" from "not passed"
# (the stage-1 prompt was gated on $null and therefore never ran; an unattended run silently
# tried '' labelled 'parameter').
$script:AutologonPasswordBound = $PSBoundParameters.ContainsKey('AutologonPassword')
# The environment channel (install.cmd -> here, see -AutologonPasswordFromEnv). Read and SCRUBBED
# here, before anything else runs: the first native child this script spawns would otherwise
# inherit the variable. An empty channel is recorded, not guessed at, and Fails in main (Fail is
# not defined yet at this point in the file): install.cmd sets the variable whenever it passes the
# switch, so "switch given, variable absent" is a broken hand-off, and treating it as an empty
# password would arm the wrong credential silently.
$script:AutologonEnvChannelEmpty = $false
if ($AutologonPasswordFromEnv) {
    $envPw = [Environment]::GetEnvironmentVariable('QWT_AUTOLOGON_PW')
    [Environment]::SetEnvironmentVariable('QWT_AUTOLOGON_PW', $null)
    if ($null -eq $envPw) { $script:AutologonEnvChannelEmpty = $true }
    else { $AutologonPassword = $envPw; $script:AutologonPasswordBound = $true }
    $envPw = $null
}
$script:AutologonArmFailed = $null
# A refused or failed Windows Update agent deploy (UPDATER-DEPLOY): the record Get-UpdaterDeployFailureRecord builds, read at
# the end of stage 2 (UPDATER-DEPLOY-VERDICT) to say it in plain words and notify dom0. $null = deployed, skipped or not shipped.
$script:UpdaterDeployFailure = $null
# Binaries the leftover sweep moved aside for the MSI, and whether that MSI then completed.
# A Fail between the two restores them - see Restore-SweptBinaries.
$script:SweptAside = @()
$script:MsiInstallCompleted = $false
# The update tasks a stage disabled before msiexec, re-enabled by Fail on the failure path.
# INITIALISED HERE FOR THE SAME REASON AS $script:TzOverridden BELOW, AND ITS ABSENCE DESTROYED A
# DIAGNOSIS. Set-StrictMode -Version 1.0 (line 175) makes reading an unwritten variable a
# TERMINATING error, and the only assignment is at the top of the update-task step - which a
# pre-flight refusal never reaches. So Fail's own `if ($script:UpdTasksDisabled)` THREW inside the
# failure path, and the installer reported its crash instead of the refusal that caused it.
# MEASURED 2026-10-25, campaign 40225365779 cell WIN10-clean: a clean, correct, fully explained
# clock refusal ("REFUSING to install pv-drivers\xencons-signer.cer ... 31 min in this guest's
# future") was overwritten by
#     [FATAL] The variable '$script:UpdTasksDisabled' cannot be retrieved because it has not been set.
#     at Fail, line 349 / at Assert-Stage1Preflight, line 5804
# and === RESULT === went out as {"stage":"unknown","error":"The variable ..."}. The true reason
# survived ONLY as clock_skew_refusal:true inside detail{}, which nothing reads. That is why
# "installer rc=1 left no trace" was recorded as an open question for three weeks: the error path
# was destroying its own message. An empty array is the correct initial value - the failure path
# then simply has nothing to re-enable, which is exactly true before the step has run.
$script:UpdTasksDisabled = @()
# Set when the late zone step REPLACES a zone the guest was already holding - read at the end of
# stage 2 to notify dom0. Initialised here because Set-StrictMode makes an unwritten variable throw.
$script:TzOverridden = $false
$script:AutoRuns = 0
$script:GuiQuiesced = $false
$script:GuiQuiesceHeld = $false
# Set by Start-QwtServicesSerially when it leaves QubesGuiWatchdog unstarted after msiexec (the stage quiesces
# the GUI agent right after; a service about to be stopped is not started). The GUI-QUIESCE block reads it and
# records the held watchdog as quiesced; it stays stopped until the qube's next start.
$script:GuiWatchdogHeld = $false
# THE QREXEC HOLD (docs/ADR-boot.md 2). Set by Start-QwtServicesSerially when it leaves QrexecAgent unstarted after msiexec, so the
# stage's device work runs with no qrexec service open (no call from dom0 can land in it); released by Start-HeldQrexecAgent at the
# QREXEC-RELEASE site after the last device-work step and by every exit path after msiexec that does not power off (Fail, the main
# catch, a refused power-off), and on -Auto -RebootAtEnd right before the power-off (Start-QrexecAgentForGuiOnlyAdvertise). Emit-Result refuses to write a RESULT silently while it is still held (svc_qrexec_never_started).
$script:QrexecAgentHeld = $false
$script:QrexecAgentHeldAt = $null
$script:QrexecAgentReleased = $false
# A `qwt-ng create` stage 2 (docs/ADR-boot.md 2 rule 5a): $null until Test-QwtNgCreateInFlight first decides it, then latched.
$script:QwtNgCreateInFlight = $null
# Set by stage 2's detection when no QWT was installed before this run (and it is not the resume after an uninstall): the only
# case in which dom0 has never been told 'gui' and holds no 'qrexec' feature for this qube - so the case the gui-only advertise
# before the -RebootAtEnd power-off exists for (Start-QrexecAgentForGuiOnlyAdvertise). Unknown reads as "not clean".
$script:CleanQwtInstall = $false

# THE SECOND LOG SINK (owner 2026-10-29). The primary log above is read by the harness OVER QREXEC
# (mgmt/harness/quick-upgrade.sh:834) - but ADR-boot 2 deliberately holds QrexecAgent closed for
# exactly the device work this log describes, so on the run that matters the pull returns a file
# holding nothing but the run marker (measured 2026-10-29, win11de-stall-20261029T113519Z-3316365,
# and read as "the install never ran" - an inference drawn from an instrument our own design had
# switched off).
# So every line ALSO goes to a second file under the configured QWT log directory (LogDir at the
# root key). On a harness cell the binder has pointed that at the secondary log volume, which the
# host reads with mtools while the guest is wedged, dead or killed - no qrexec and no cooperation
# from the guest at all (mgmt/harness/logvol-lib.sh, layers L1-L3). On a production install the
# value is the ordinary Qubes Tools log directory, so the step log lands beside every other
# module's log instead of alone at the root of C:.
# WRITE-THROUGH, PER LINE, deliberately: the guests this exists for are KILLED, not shut down, so a
# buffered tail is a lost tail. FileOptions.WriteThrough is what LogSafeFlush=1 gives the native
# modules (FILE_FLAG_WRITE_THROUGH) - fastfat completes the data and the directory entry at the
# device before the write returns. Add-Content does not do this.
# THE DIRECTORY IS RESOLVED LAZILY AND THE LATCH IS ON SUCCESS ONLY, MEASURED 2026-10-30.
# It used to latch on the FIRST ATTEMPT, and that cost the mirror every run where the root key was
# not already there - which is EVERY CLEAN INSTALL, because this installer creates LogDir itself
# ("seeded gui-agent registry defaults ... LogDir=Q:\Qubes Logs - was unset") about half a minute
# in, long after the first line is written. Counted on the log volume the host reads without
# qrexec, over the two releases built since the mirror shipped (rel-40911442205, rel-40976966595):
#     win10-clean, win11-clean                NO mirror   (4 of 4)
#     win10/11-reinstall, win10/11-upgrade    mirror      (8 of 8)
# The primary C: log was complete in all twelve, so nothing about the install differed - only
# whether HKLM...\Qubes Tools\LogDir happened to exist at line 1. A guest whose log volume is not
# mounted yet fails the same way, and so does any first install on a guest that never had QWT.
# The ONE-SHOT property the latch was for is kept, and it is about SUCCESS: msiexec rewrites the
# key as it upgrades, so once a directory has been resolved the key is never read again and the
# mirror does not follow it somewhere else halfway through the run.
# The lines written before LogDir exists are NOT replayed, deliberately: they are the opening
# banner, the elevation check and the argument parsing, and resolution succeeds at line 16 of 210
# - 35 lines before msiexec and long before the qrexec hold that is the only reason this sink
# exists. The mirror carries the whole window it was built to carry, and the primary log on C:
# keeps the opening for any guest that can be reached at all.
$script:MirrorLog      = $null
$script:MirrorResolved = $false

# EXPERIMENT KNOB, default ABSENT = today's behaviour, nothing reads it unless it is set.
# DWORD ExpStagePvDriversOnly=1 at the root key stages xenvif and xencons into the driver store
# with /add-driver and WITHOUT /install, leaving the bind to the next boot. Both are bus-enumerated
# children of xenbus, so the boot path binds them; the IddCx node is root-enumerated and is NOT
# covered by this knob, because no boot creates a node that has no hardware to discover.
# It exists to take one measurement: does a guest whose stage skipped the installs come up with
# xenvif and xencons working after one boot.
$script:StagePvOnly = $null

function Get-PvStageOnly {
    if ($null -ne $script:StagePvOnly) { return $script:StagePvOnly }
    $v = $false
    try {
        $v = [bool]((Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Invisible Things Lab\Qubes Tools' -Name 'ExpStagePvDriversOnly' -ErrorAction Stop).ExpStagePvDriversOnly)
    } catch { $v = $false }
    $script:StagePvOnly = $v
    if ($v) { Write-Log 'ExpStagePvDriversOnly=1: xenvif and xencons will be STAGED ONLY (/add-driver, no /install); the next boot binds them' 'WARN' }
    return $v
}

# XENCONSINPUTDEADLOCK. Upstream xencons_tty opens the monitor's pipe twice, read-only and
# write-only; the monitor copies every input byte to every connection with a blocking write
# inside its lock, the write-only connection is never read, and after ~1 KB typed in one login
# the console takes no more input (measured 1026-1034 bytes, Win10 and Win11). qubes-console-tty
# is the same tty.c with one overlapped read/write connection (patches/xencons-tty-one-connection
# .patch). The monitor runs whatever Parameters\default\Executable names, and the xencons INF
# rewrites that value to upstream's tty on every driver install - so this runs AFTER pnputil.
# The monitor reads the value once, when its service starts, hence the stop/start. A value that
# names a missing file means NO console at all (the monitor's CreateProcess fails and it never
# retries), so the value is written only once the copy has succeeded, and the file goes to
# System32 beside upstream's tty: xencons outlives a QWT uninstall, and so must the file it runs.
function Set-ConsoleTty([string]$PvDir) {
    $src = Join-Path $PvDir 'qubes-console-tty.exe'
    if (-not (Test-Path -LiteralPath $src)) {
        Write-Log 'pv-drivers/qubes-console-tty.exe not in the payload - the console keeps upstream xencons_tty (no input after ~1 KB per login)' 'WARN'
        return 'not shipped'
    }
    $svcKey = 'HKLM:\SYSTEM\CurrentControlSet\Services\xencons_monitor'
    if (-not (Test-Path -LiteralPath $svcKey)) {
        Write-Log 'xencons_monitor is not registered (no device bound yet) - the console keeps upstream xencons_tty until the next install' 'WARN'
        return 'deferred: monitor not registered'
    }
    $dst = Join-Path $env:SystemRoot 'System32\qubes-console-tty.exe'
    $state = 'failed: stop'
    try {
        # Stopping the monitor ends the running tty, which is what holds an older copy of $dst open.
        Stop-Service -Name xencons_monitor -Force -ErrorAction Stop
        $state = 'failed: copy'
        Copy-Item -LiteralPath $src -Destination $dst -Force -ErrorAction Stop
        $state = 'failed: registry'
        $key = Join-Path $svcKey 'Parameters\default'
        if (-not (Test-Path -LiteralPath $key)) { New-Item -Path $key -Force -ErrorAction Stop | Out-Null }
        New-ItemProperty -LiteralPath $key -Name 'Executable' -PropertyType String -Value ('"{0}"' -f $dst) -Force -ErrorAction Stop | Out-Null
        $state = 'ours'
    } catch {
        Write-Log "console tty: $state ($_) - the monitor keeps the tty it had" 'WARN'
    } finally {
        try { Start-Service -Name xencons_monitor -ErrorAction Stop } catch {
            Write-Log "console tty: xencons_monitor did not start ($_) - the next boot starts it" 'WARN'
            if ($state -eq 'ours') { $state = 'ours: monitor start failed' }
        }
    }
    if ($state -eq 'ours') { Write-Log "console tty: xencons_monitor now runs $dst (one pipe connection)" }
    return $state
}

function Resolve-MirrorLog {
    # Resolved ONCE PER SUCCESS, then cached - see the note at $script:MirrorLog. A failed attempt
    # returns with the state untouched so the next line tries again; only an opened file latches.
    $candidate = $null
    try {
        $dir = (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Invisible Things Lab\Qubes Tools' -Name 'LogDir' -ErrorAction Stop).LogDir
        if (-not $dir) { return }
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force -ErrorAction Stop | Out-Null }
        $candidate = Join-Path $dir 'qwt-improved-install.log'
    } catch { return }
    if (-not $candidate) { return }
    $script:MirrorLog      = $candidate
    $script:MirrorResolved = $true
    # The volume outlives the run and this opens in Append mode, so without a banner two runs are
    # one undelimited file. Safe to call: MirrorResolved is already $true, so this does not recurse.
    Write-MirrorLine ('=== INSTALL-LOG MIRROR === pid={0} primary={1} opened={2}' -f $PID, $script:LogFile, (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'))
}

function Write-MirrorLine {
    param([string]$Line)
    if (-not $script:MirrorResolved) { Resolve-MirrorLog }
    if (-not $script:MirrorLog) { return }
    # Never throws, and never disables itself after a failure: one busy write must not cost the rest
    # of the run's log, which is the only reason this sink exists.
    try {
        $fs = New-Object System.IO.FileStream($script:MirrorLog, [System.IO.FileMode]::Append, [System.IO.FileAccess]::Write, [System.IO.FileShare]::ReadWrite, 4096, [System.IO.FileOptions]::WriteThrough)
        try {
            $b = [Text.Encoding]::UTF8.GetBytes($Line + "`r`n")
            $fs.Write($b, 0, $b.Length)
        } finally { $fs.Dispose() }
    } catch { }
}

function Write-Log {
    param([string]$Message, [string]$Level = 'INFO')
    $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    Write-Host $line
    try { Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8 } catch { }
    Write-MirrorLine $line
    # ERROR and FATAL also go to dom0 through the qube's PV console: log.ps1's QwtConsoleLine, shipped beside this script,
    # called in a child scope so none of its names land here. Nothing in it may throw out of the logger.
    if ($Level -eq 'ERROR' -or $Level -eq 'FATAL') {
        try {
            $sink = Join-Path $PSScriptRoot 'log.ps1'
            if (Test-Path -LiteralPath $sink) { & { param($p, $l) . $p; QwtConsoleLine 'qwt-improved-install' $l } $sink $line }
        } catch { }
    }
}

# THE SETUP WINDOW'S PROGRESS FEED (Setup-Gui.ps1). One INFO line `STEP <id>` at the start of each phase a user would
# recognise; the window follows this log and maps the id to its own title and explanation. An id, never prose: the
# window must not depend on the wording of any other line, and the id carries no locale. Ids in use (Setup-Gui.ps1
# $Steps is the other half of this list): stage1 stage2 verify copy preflight defender certs testsigning autologon
# stage1-done settle uninstall msi services blackout pvnet idd tweaks desktop updater finish.
function Write-QwtStep {
    param([Parameter(Mandatory)][string]$Id)
    Write-Log "STEP $Id"
}

# ---- UPDATER-DEPLOY-RECORD-BEGIN  (tools/tests/wu-deploy-loud-test.ps1 extracts this function by marker)
# A refused or failed updater deploy, as the user and dom0 are told about it (UPDATER-DEPLOY and UPDATER-DEPLOY-VERDICT in
# Invoke-Stage2). The deploy script's message starts with its code (QWTUPD...); the cause and the remedy are TEMPLATED per code -
# the notification route refuses text read from the system (docs/DESIGN-error-notify.md 8), and the full message is in this log.
function Get-UpdaterDeployFailureRecord {
    param([Parameter(Mandatory)][string]$Message)
    $code = 'DEPLOY-FAILED'
    if ($Message -match '^(QWT[A-Z]+)') { $code = $Matches[1] }
    # Short on purpose: the remedy is the notice's line 1 and the cause is this log's, so each stands alone; header + line 1 +
    # the technical line must stay under the route's 600 bytes (tools/tests/wu-deploy-loud-test.ps1 measures the sent text).
    $rerun = 'then run install.cmd /updatesonly from the install medium.'
    switch ($code) {
        'QWTUPDMUTEXHELD'       { $cause = 'an update pass of the previous updater was running when the installer reached the updater (QWTUPDMUTEXHELD)'
                                  $remedy = "Let the running update pass finish or end it (schtasks /end /tn QubesWindowsUpdateRun), $rerun" }
        'QWTUPDSCANWAITEXPIRED' { $cause = 'the previous updater''s update scan did not finish within its own time limit (QWTUPDSCANWAITEXPIRED)'
                                  $remedy = "End the running update scan (schtasks /end /tn QubesWindowsUpdateScan), $rerun" }
        'QWTUPDMUTEXABANDONED'  { $cause = 'a previous update pass was interrupted and what it was doing is unknown (QWTUPDMUTEXABANDONED)'
                                  $remedy = "Restart this qube (Windows settles pending servicing during boot), $rerun" }
        'QWTUPDSTATEUNKNOWN'    { $cause = 'a previous update pass was interrupted in this boot and what it was doing is unknown (QWTUPDSTATEUNKNOWN)'
                                  $remedy = "Restart this qube (Windows settles pending servicing during boot), $rerun" }
        'QWTRELAYBUSY'          { $cause = 'another process holds the updater''s relay port 127.0.0.1:8082 (QWTRELAYBUSY)'
                                  $remedy = "Find out what listens on 127.0.0.1:8082 and stop it, $rerun" }
        default                 { $cause = 'the updater deploy script failed; the reason is in C:\qwt-improved-install.log'
                                  $remedy = "Read C:\qwt-improved-install.log for the reason and fix it, $rerun" }
    }
    return [ordered]@{ code = $code; reason = $Message; cause = $cause; remedy = $remedy }
}
# ---- UPDATER-DEPLOY-RECORD-END

function Warn-DisplayBlackout {
    # THE INSTALLER IS ABOUT TO DELETE ITS OWN WINDOW.
    #
    # Forum 42717 post 160 (Starbyte, 2026-09-16). Our documented interactive flow is TWO stages
    # with a reboot between them ("install.cmd  two stages, you reboot between them"), so after
    # stage 1 the guest comes back UP IN SEAMLESS MODE - the MSI registers and starts
    # QubesGuiWatchdog. Stage 2 then stops that agent on purpose, because it has to install
    # xenvif/xencons, create the IDD device and disable the adapter the desktop is running on.
    # In seamless mode stopping the agent removes EVERY guest window from dom0 - including this
    # console. So the user is told to run a step that blinds them the instant they run it.
    #
    # He waited "a few minutes", guessed, rebooted, ran it again, got the same blackout, and
    # concluded he might be half-installed. He was not: he was watching the documented flow work.
    # Jev rated warn-before-blackout the single highest-value fix here at 0.90 (against
    # make-/auto-the-default 0.08 and docs-only 0.02).
    #
    # The warning is printed AND logged BEFORE the stop (the console dies with the agent, the log
    # does not), then held on screen long enough to be read.
    param([int]$HoldSeconds = 12)
    Write-QwtStep 'blackout'
    $bar = '=' * 72
    foreach ($l in @(
        '',
        $bar,
        '  THE SCREEN IS ABOUT TO GO DARK. THIS IS EXPECTED - DO NOT INTERRUPT.',
        $bar,
        '  The Qubes GUI agent is being stopped so the installer can replace its files and',
        '  finish the display/PV driver work. While it is stopped this qube shows NO windows',
        '  in dom0 - including this installer window. Nothing has crashed.',
        '',
        '  DO NOT reboot the qube, and DO NOT run the installer again. It is still working.',
        '  This window does not come back. The qube shows windows again at its next start.',
        '  Setup finishes by itself; run by hand, dom0 then tells you the qube shuts down.',
        '',
        "  Progress is written to: $($script:LogFile)",
        '  Read it from dom0 at any time - it survives the blackout.',
        $bar,
        '')) { Write-Log $l }
    if ($HoldSeconds -gt 0) {
        Write-Log "  (continuing in $HoldSeconds seconds)"
        Start-Sleep -Seconds $HoldSeconds
    }
}

function Test-QwtNgCreateInFlight {
    # A `qwt-ng create` STAGE 2 KEEPS QrexecAgent HELD TO ITS POWER-OFF (docs/ADR-boot.md 2 rule 5a). True when this run is
    # -Auto, testsigning is active (stage 2), create's marker C:\qwt-ng-create-pending.txt exists and its QWTSETUP stick shows
    # a volume - the facts Send-ResultToAnswerStick powers off on. Decided at the first call made while the agent is held and
    # latched, so the release site, Fail, the main catch and the RESULT writer agree even after the report deletes the marker.
    if ($null -ne $script:QwtNgCreateInFlight) { return $script:QwtNgCreateInFlight }
    $v = $false
    try {
        if ($Auto -and (Test-Path -LiteralPath 'C:\qwt-ng-create-pending.txt') -and (Test-TestSigningActive)) {
            $v = $null -ne (Get-Volume -FileSystemLabel 'QWTSETUP' -ErrorAction SilentlyContinue | Where-Object { $_.DriveLetter } | Select-Object -First 1)
        }
    } catch { $v = $false }
    $script:QwtNgCreateInFlight = $v
    $script:Result.detail.qwtng_create_in_flight = $v
    if ($v -and $script:QrexecAgentHeld -and -not $script:QrexecAgentReleased) { Write-Log 'qwt-ng create stage 2: QrexecAgent stays held to the answer-stick power-off (docs/ADR-boot.md 2 rule 5a) - dom0 gets qrexec at the next start' }
    return $v
}

# ---- EMIT-RESULT-BEGIN
function Emit-Result {
    param([int]$ExitCode)
    # THE LAST BELT OF THE QREXEC HOLD (docs/ADR-boot.md 2). This writer ends a path that does NOT power off (the power-off path has
    # its own writer, Emit-ResultThenPowerOff), so QrexecAgent still held here means no exit path started it: said in the RESULT
    # itself, error-class for result-flags.py, never silently - a guest with no qrexec must never be graded green. A qwt-ng
    # create stage 2 is the exception: Send-ResultToAnswerStick below powers it off, and starts the agent if it cannot (rule 5a).
    if ($script:QrexecAgentHeld -and -not $script:QrexecAgentReleased -and -not (Test-QwtNgCreateInFlight)) {
        $script:Result.detail.svc_qrexec_start = 'NEVER-STARTED: QrexecAgent was held through the device work and no exit path started it before this RESULT'
        $script:Result.detail.svc_qrexec_never_started = $true
        Write-Log $script:Result.detail.svc_qrexec_start 'ERROR'
    }
    $json = $script:Result | ConvertTo-Json -Depth 6 -Compress
    Write-Host '=== RESULT ==='
    Write-Host $json
    try { Add-Content -LiteralPath $script:LogFile -Value "=== RESULT === $json" -Encoding UTF8 } catch { }
    Write-MirrorLine "=== RESULT === $json"
    if ($Auto -and $ExitCode -ne 10) { Send-ResultToAnswerStick -ExitCode $ExitCode }
    exit $ExitCode
}
# ---- EMIT-RESULT-END

# STAGE 2'S OUTCOME, OK OR FAILED, REACHES qwt-ng's ANSWER STICK, SO dom0 NEVER POLLS OVER QREXEC. `qwt-ng create`
# (packaging/dom0/qwt-ng) learns of a stage-1 failure from the marker payload\setup.cmd writes onto its QWTSETUP stick.
# FAILED (findings/issues.md QWTNGSTAGE2SILENTFAIL): stage 2 runs from the -Auto resume task, not setup.cmd, and a failure
# there leaves no QWT and so no qrexec - dom0 waited out its whole deadline (180 min) with nothing said. So qwt-result.txt
# carries the exit code. OK (findings/issues.md QWTNGINSTALLFREEZE): create used to learn of the finished install by a
# qrexec call every 20 s; each ends in a vchan close, a grant unmap, and Xen then waits on the stub domain's QEMU to
# invalidate its map cache - the call 2 of 2 kept freeze specimens sat in (vCPU0 pause_flags=4 at grant_table_op from
# qrexec-wrapper) and never returned. So qwt-done.txt says done; create shut the qube down right after that answer anyway.
# Either way this log goes onto the stick and the guest powers off; dom0's "Halted + marker" exit reads it. Only in a
# stage-2 boot (testsigning active) with the stick: no stick (every harness path), or stage 1, changes nothing.
function Send-ResultToAnswerStick {
    param([int]$ExitCode)
    $what = if ($ExitCode -eq 0) { 'finished' } else { "failed (exit $ExitCode)" }
    $level = if ($ExitCode -eq 0) { 'INFO' } else { 'ERROR' }
    $poweringOff = $false
    try {
        if (-not (Test-TestSigningActive)) { return }   # stage 1: payload\setup.cmd reports install.cmd's exit itself
        $vol = Get-Volume -FileSystemLabel 'QWTSETUP' -ErrorAction SilentlyContinue | Where-Object { $_.DriveLetter } | Select-Object -First 1
        if (-not $vol) {
            # Silent in every boot without a stick (all harness paths, and `qwt-ng upgrade`). A create in flight -
            # payload\setup.cmd left C:\qwt-ng-create-pending.txt and no report has removed it - must have one: say so,
            # or dom0 learns of this stage 2 only at its deadline (GitHub issue 12: a partitionless stick got no volume).
            if (Test-Path -LiteralPath 'C:\qwt-ng-create-pending.txt') {
                Write-Log "stage 2 $($what), but no QWTSETUP answer stick volume is visible: qwt-ng create cannot learn of it before its deadline" 'ERROR'
            }
            return
        }
        $stick = "$($vol.DriveLetter):\"
        Write-Log "stage 2 $($what): reporting it on the answer stick $stick and powering off, so dom0 reads it without qrexec" $level
        Copy-Item -LiteralPath $script:LogFile -Destination (Join-Path $stick 'qwt-install.log') -Force -ErrorAction SilentlyContinue
        if ($ExitCode -eq 0) { Set-Content -LiteralPath (Join-Path $stick 'qwt-done.txt') -Value '0' -Encoding ASCII -ErrorAction Stop }
        else { Set-Content -LiteralPath (Join-Path $stick 'qwt-result.txt') -Value "$ExitCode" -Encoding ASCII -ErrorAction Stop }
        Remove-Item -LiteralPath 'C:\qwt-ng-create-pending.txt' -Force -ErrorAction SilentlyContinue   # reported: create owes nothing more
        $global:LASTEXITCODE = $null
        try { & shutdown.exe /s /f /t 2 /c "Qubes Windows Tools setup $what" 2>&1 | Out-Null } catch { }
        if ($LASTEXITCODE -ne 0) { Write-Log "shutdown.exe /s /f was refused (rc '$LASTEXITCODE'): dom0 sees that stage 2 $what only at its deadline" 'ERROR' }
        else { $poweringOff = $true }
    } catch {
        try { Write-Log "could not report on the answer stick that stage 2 $($what): $($_.Exception.Message)" 'ERROR' } catch { }
    } finally {
        # A create stage 2 that kept QrexecAgent held for this power-off (docs/ADR-boot.md 2 rule 5a) and is NOT powering off -
        # no volume after all, a failed write, a refused shutdown - KEEPS IT HELD: this boot runs on the emulated disk, and a
        # full start here let dom0's GetAppmenus land in it 1 s later, ngk1's trigger (win11-fi4, 2026-12-17). The qube's next
        # start brings qrexec, as it does after a stage that powered off (win11-fi2, win11-fi3). Jev: stay held 0.91. After
        # the RESULT: this log records it, the RESULT cannot. (An OK stage already started it for the gui-only advertise.)
        if (-not $poweringOff -and $script:QrexecAgentHeld -and -not $script:QrexecAgentReleased -and $script:QwtNgCreateInFlight) {
            try { Write-Log "qwt-ng create stage 2 did not power off after its answer-stick report: QrexecAgent STAYS HELD in this boot (emulated disk, docs/ADR-boot.md 2 rule 5a) - qrexec answers from the qube's next start" 'ERROR' } catch { }
        }
    }
}

# ---- FAIL-PATH-BEGIN
function Fail {
    param([string]$Message)
    Write-Log $Message 'FATAL'
    $script:Result.ok = $false
    $script:Result.error = $Message
    # A Fail is a TERMINAL state, so it must leave nothing armed to run again and nothing half
    # torn down. Best-effort each, never masking the original failure:
    #  - the -Auto resume task: left armed it would re-run the failed install on every boot;
    #  - the -Auto run counter: this cycle is over, a deliberate retry starts fresh;
    #  - the old gui binaries the sweep moved aside: if msiexec never completed, the OLD product is
    #    still registered but its gui-agent.exe/gui-watchdog.exe were gone - a guest with qrexec and
    #    no GUI at all, and nothing said so. Put them back and restart the watchdog;
    #  - the update tasks this stage disabled before msiexec (UPDTASKPRESTOP): the updater deploy
    #    re-enables them at the end of a SUCCESSFUL stage, so only the failure path needs this. A
    #    guest left with updates switched off reports nothing to dom0 and looks healthy doing it,
    #    which is the same class of silent damage as the GUI-less guest above.
    try { Clear-BootResume } catch { }
    try { Reset-AutoRunCounter } catch { }
    try { Restore-SweptBinaries } catch { }
    #  - the SCM recovery a Suspend-QubesServiceRecovery disarmed before a deliberate stop: only the end of a stage
    #    re-arms it (Set-QubesServiceRecovery), so a Fail between the two left the service with NO relauncher - the
    #    restore Resume-QubesServiceRecovery was written for and nothing called (Mythos audit 2026-12-06, :4079).
    #    It runs LAST, just before the RESULT: after the failure path's serial start and held-agent start below, for
    #    the reason Set- is armed after the start (an armed SCM restarting a failed service behind those waits).
    if ($script:UpdTasksDisabled) {
        $prev = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        foreach ($t in $script:UpdTasksDisabled) {
            try {
                $null = & schtasks /change /tn $t /enable 2>&1
                if ($LASTEXITCODE -eq 0) { Write-Log "update task re-enabled on the failure path: $t" }
                else { Write-Log "could not re-enable $t - do it by hand (schtasks /change /tn $t /enable)" 'WARN' }
            } catch { }
        }
        $ErrorActionPreference = $prev
    }
    # A FAIL AFTER msiexec STARTS QWT'S SERVICES FIRST, BEFORE THE RESULT IS WRITTEN (Jev review 2026-10-04, 0.67): the MSI no
    # longer starts them (QWTNG_SERIALSTART), and the RESULT is what the harness grades - so the start, or its failure, must be IN
    # it. The POST-MSI-ORDER finally covers a throw; this covers Fail, whose exit would otherwise write the RESULT first.
    if ($script:MsiInstallCompleted -and -not $script:SerialStartDone -and (Get-Command Start-QwtServicesSerially -ErrorAction SilentlyContinue)) {
        Write-Log 'the stage ends early after msiexec - starting QWT''s services first (the MSI no longer does)' 'ERROR'
        try { Start-QwtServicesSerially } catch { Write-Log "the serialized start on the failure path failed too: $($_.Exception.Message)" 'ERROR' }
        $script:SerialStartDone = $true
    }
    # THE HELD QrexecAgent TOO (docs/ADR-boot.md 2): a Fail during the device work ends a stage that does not power off, so the held
    # service is started here, observed, BEFORE the RESULT - the start or its failure is in it. Nothing held = nothing done (a Fail
    # before msiexec, an agent the MSI had started, a QdbDaemon failure the serialized start already reported).
    # A qwt-ng create stage 2 powers off through the answer stick after this RESULT instead (docs/ADR-boot.md 2 rule 5a):
    # held, and gui=1 not sent for an install that failed; if it cannot power off it STAYS held (Send-ResultToAnswerStick).
    if (Get-Command Start-HeldQrexecAgent -ErrorAction SilentlyContinue) {
        if ($script:QrexecAgentHeld -and -not $script:QrexecAgentReleased -and (Test-QwtNgCreateInFlight)) {
            $script:Result.detail.svc_qrexec_start = 'held-to-power-off: qwt-ng create reports this failure on the answer stick'
        } else {
            try { [void](Start-HeldQrexecAgent -Site 'fail-path') } catch { Write-Log "the qrexec release on the failure path failed too: $($_.Exception.Message)" 'ERROR' }
        }
    }
    try { Resume-QubesServiceRecovery } catch { }   # after the starts above (see the duties list)
    Emit-Result 1
}
# ---- FAIL-PATH-END

# ---------------------------------------------------------------------------- elevation
function Assert-Elevated {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $pr = New-Object Security.Principal.WindowsPrincipal($id)
    if (-not $pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        Fail 'not running elevated - right-click install.cmd and "Run as administrator"'
    }
}

# ------------------------------------------------------------------- payload verification
# A payload that cannot be verified is not installed. SHA256SUMS.txt is produced by
# packaging/make-setup.ps1 in CI and covers every file in the tree.
function Test-Payload {
    param([Parameter(Mandatory)][string]$Root)

    $sums = Join-Path $Root 'SHA256SUMS.txt'
    if (-not (Test-Path -LiteralPath $sums)) {
        Fail "SHA256SUMS.txt missing in $Root - refusing to install an unverified payload"
    }
    $lines = @(Get-Content -LiteralPath $sums | Where-Object { $_.Trim() -ne '' })
    if ($lines.Count -lt 5) {
        Fail "SHA256SUMS.txt lists only $($lines.Count) files - implausible, treating as corrupt"
    }

    $bad = @()
    $seen = @{}
    foreach ($l in $lines) {
        # -match (not -notmatch): $Matches is only guaranteed populated on the TRUE branch
        # of -match, and this loop depends on the captures.
        if (-not ($l -match '^([0-9a-fA-F]{64})\s+(.+)$')) { Fail "malformed SHA256SUMS.txt line: $l" }
        $want = $Matches[1].ToLowerInvariant()
        $rel  = $Matches[2].Trim()
        $seen[$rel] = $true
        $p = Join-Path $Root ($rel -replace '/', '\')
        if (-not (Test-Path -LiteralPath $p)) { $bad += "MISSING  $rel"; continue }
        $have = (Get-FileHash -LiteralPath $p -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($have -ne $want) { $bad += "MISMATCH $rel (got $have, want $want)" }
    }
    if ($bad.Count -gt 0) {
        Fail ("payload verification FAILED:`n  " + ($bad -join "`n  "))
    }
    # The manifest must actually cover the thing we are about to run, or the check above
    # proved nothing about it.
    foreach ($required in 'msi/installer.msi', 'msi/vc_redist.x64.exe') {
        if (-not $seen.ContainsKey($required)) {
            Fail "SHA256SUMS.txt does not cover $required - verification is meaningless"
        }
    }
    Write-Log "payload verified: $($lines.Count) files match SHA256SUMS.txt"
    return $lines.Count
}

# ------------------------------------------------------------------------------- staging
function Copy-Payload {
    param([Parameter(Mandatory)][string]$Source, [Parameter(Mandatory)][string]$Dest)

    if ((Resolve-Path -LiteralPath $Source).Path.TrimEnd('\') -ieq $Dest.TrimEnd('\')) {
        Write-Log "already running from $Dest - no copy needed"
        return
    }
    Write-Log "copying payload $Source -> $Dest"
    if (Test-Path -LiteralPath $Dest) { Remove-Item -LiteralPath $Dest -Recurse -Force }
    New-Item -ItemType Directory -Force -Path $Dest | Out-Null
    Copy-Item -Path (Join-Path $Source '*') -Destination $Dest -Recurse -Force
    # Files copied off a CD keep the read-only attribute, which breaks nothing here but
    # makes a later re-run unable to replace them.
    Get-ChildItem -LiteralPath $Dest -Recurse -File | ForEach-Object {
        if ($_.IsReadOnly) { $_.IsReadOnly = $false }
    }
}

# -------------------------------------------------------------------------- boot state
function Test-TestSigningActive {
    # SystemStartOptions reflects the CURRENT boot; `bcdedit` reflects the NEXT one. Only
    # the former tells us whether the kernel will load our test-signed binaries right now.
    $v = (Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control' `
                           -Name SystemStartOptions -ErrorAction SilentlyContinue).SystemStartOptions
    return ($v -and $v -match 'TESTSIGNING')
}

# ---- SVC-STOP-BEGIN  (tools/tests/procown-sites-test.ps1 extracts this function by marker)
function Stop-ServiceProcess {
    # Stop a Windows service through the SCM and wait for the service's OWN process to exit: the pid
    # the SCM reports for it (Win32_Service.ProcessId), read BEFORE the stop - it is 0 once the service
    # is Stopped - and held by HANDLE from then on. THE OWNER'S RULE (2026-10-03, docs/ADR-updater.md
    # 12.4): a component touches only processes it started or owns, by handle; nothing is ever killed
    # or adopted by process NAME. The SCM is the owner here and its pid is the identity, so that pid is
    # the only process this function waits on and - with -TerminateSurvivor - the only one it may end.
    # A process that merely carries the service's exe name is the callers' business: counted and
    # reported, never touched. A stopped SERVICE and a dead PROCESS are different facts (the SCM reports
    # Stopped while the image is still being torn down); 'gone' is the one the callers may build on.
    param([Parameter(Mandatory)][string]$Name, [int]$TimeoutSec = 20, [switch]$TerminateSurvivor)
    $r = [ordered]@{ present = $false; pid = 0; stopped = $false; gone = $true; survivor = $null; detail = 'absent' }
    $s = Get-Service -Name $Name -ErrorAction SilentlyContinue
    if (-not $s) { return $r }
    $r.present = $true
    $svcPid = 0
    try { $svcPid = [int](Get-CimInstance Win32_Service -Filter "Name='$Name'" -ErrorAction SilentlyContinue).ProcessId } catch { $svcPid = 0 }   # GUARD:svcpid
    $proc = $null
    if ($svcPid -gt 0) { $proc = Get-Process -Id $svcPid -ErrorAction SilentlyContinue }
    $r.pid = $svcPid
    if ($s.Status -ne 'Stopped') {
        try { Stop-Service -Name $Name -Force -ErrorAction Stop } catch { Write-Log "Stop-Service $Name threw: $($_.Exception.Message)" 'WARN' }
        # The SCM state, not a fixed sleep - and then the process, below, because this state is not it.
        try { $s.WaitForStatus('Stopped', [TimeSpan]::FromSeconds($TimeoutSec)) } catch { }
    }
    $s = Get-Service -Name $Name -ErrorAction SilentlyContinue
    $r.stopped = (-not $s) -or ($s.Status -eq 'Stopped')
    if ($proc) {
        $exited = $false
        try { $exited = $proc.WaitForExit($TimeoutSec * 1000) } catch { $exited = [bool]$proc.HasExited }
        if (-not $exited) {
            $r.gone = $false
            $r.survivor = $proc
            if ($TerminateSurvivor) {
                Write-Log "$Name service process (pid $svcPid, the pid the SCM reported for it) is still running $TimeoutSec s after the stop - terminating THAT pid" 'WARN'
                try { $proc.Kill() } catch { Write-Log "  could not terminate pid ${svcPid}: $($_.Exception.Message)" 'WARN' }
                try { $exited = $proc.WaitForExit(5000) } catch { $exited = [bool]$proc.HasExited }
                $r.gone = $exited
                if ($exited) { $r.survivor = $null }
            }
        }
    }
    $r.detail = ('service=' + $(if ($r.stopped) { 'Stopped' } else { 'NOT stopped' }) + " pid=$svcPid process=" +
                 $(if ($svcPid -eq 0) { 'none (the SCM reported no pid)' } elseif ($r.gone) { 'gone' } else { 'STILL RUNNING' }))
    return $r
}
# ---- SVC-STOP-END

function Disable-XenbusMonitor {
    # -FatalIfSurvives: the call sites that are about to run msiexec pass it. A monitor process
    # that outlives the kill answers the reboot request the PV driver install files and restarts
    # the guest mid-MSI (Automatic Repair / headless, reproduced 5/5 - see below). Continuing
    # past a survivor into msiexec on a WARN was doing exactly that with a log line attached; an
    # install can be retried, a bricked guest cannot.
    param([string]$Why = '', [switch]$FatalIfSurvives)
    # The xenbus_monitor service (xenbus/src/monitor/monitor.c PromptForReboot) pops a modal
    # Yes/No - "... needs to restart the system to complete installation" - whenever a PV
    # driver install wants a reboot. It hangs an unattended install, and on a seamless guest
    # the user may not even be able to act on it (forum 42717 post 33).
    #
    # Until 4.3.6 the answer was AutoReboot=1 (silent reboot instead of the prompt). The
    # 2026-08-25 review showed why that cannot ship: xenvbd re-files its reboot request at
    # EVERY AppVM boot (a volatile root forgets the PnP configure that would satisfy it), so
    # the inherited AutoReboot=1 became the field's AppVM reboot loop - and the 4.3.6
    # AutoReboot=0 alone left the request answered by a modal csrss "Xen" prompt on every
    # AppVM boot, with the monitor wedged STOP_PENDING behind it.
    #
    # Nothing in the unattended QWT flow needs the monitor at all: this installer performs its
    # own power-off at the right moments (the stage-1 transition, and the final install power-off
    # under -RebootAtEnd - see Emit-ResultThenPowerOff), so the service is stopped and DISABLED -
    # no prompt, no surprise reboot. The
    # per-boot payload (pvnic-selfprime) re-asserts this on every boot as the belt for driver
    # package upgrades that re-register the service. AutoReboot=0 stays written as the second
    # belt in case something re-enables the service anyway.
    & reg.exe add 'HKLM\SYSTEM\CurrentControlSet\Services\xenbus_monitor\Parameters' `
        /v AutoReboot /t REG_DWORD /d 0 /f /reg:64 | Out-Null
    # AND REMOVE THE PENDING REQUEST. Disabling the service and setting AutoReboot=0 leaves the
    # trigger itself in place: HKLM\...\xenbus_monitor\Request\<driver>\Reboot=1, written by a PV
    # driver install, is what the monitor answers with its modal prompt. Anything that re-enables
    # or reinstalls the service - the MSI does exactly that mid-install - then finds a request
    # waiting and asks. With no request there is nothing to ask about, whoever starts the service.
    # (The suppressor loop clears this every second DURING msiexec; doing it here covers every
    # other call site too: stage 1, the uninstall, and the post-install re-assert.)
    # Delete it through the registry API, checking first, rather than shelling out.
    # reg.exe delete FAILS on a key that is not there ("unable to find the specified registry
    # key"), writing to stderr and exiting non-zero - which in this script became a TERMINATING
    # error and aborted stage 2 on any guest with NO pending request, i.e. the normal case
    # (measured 2026-08-28: "[FATAL] at Disable-XenbusMonitor ... line 341", both chains).
    # Absence is the desired state, so it must not even look like an error. OpenBaseKey with
    # Registry64 keeps the same 64-bit view the reg.exe calls here ask for with /reg:64.
    try {
        $hklm64 = [Microsoft.Win32.RegistryKey]::OpenBaseKey('LocalMachine', 'Registry64')
        $svcKey = $hklm64.OpenSubKey('SYSTEM\CurrentControlSet\Services\xenbus_monitor', $true)
        if ($svcKey) {
            if ($svcKey.GetSubKeyNames() -contains 'Request') {
                $svcKey.DeleteSubKeyTree('Request')
                Write-Log 'cleared a pending PV reboot request (xenbus_monitor\Request)'
            }
            $svcKey.Close()
        }
        $hklm64.Close()
    } catch {
        # Never fatal: not clearing the request costs a prompt, failing here costs the install.
        Write-Log "could not clear xenbus_monitor\Request: $($_.Exception.Message) (continuing)" 'WARN'
    }
    # ---- XBM-STOP-BEGIN  (tools/tests/procown-sites-test.ps1 extracts this block by marker)
    $svc = Get-Service xenbus_monitor -ErrorAction SilentlyContinue
    if ($svc) {
        & sc.exe config xenbus_monitor start= disabled 2>&1 | Out-Null
        # STOP IT THROUGH ITS OWNER AND WAIT FOR ITS PROCESS - this is what actually keeps guests out
        # of Automatic Repair. A monitor process that outlives the stop answers the reboot request the
        # PV driver install files during msiexec and restarts the guest mid-install - Windows event
        # 1074, "xenbus_monitor_9_1_0_0.exe has initiated the restart ... Operating System: Recovery
        # (Planned)" - leaving a guest that boots to Automatic Repair or runs headless with no qrexec
        # (measured 2026-08-28, reproduced 5/5). A stopped SERVICE and a dead PROCESS are different
        # facts, and only the second one is safe to start msiexec on: the SCM reports Stopped while the
        # process is still exiting, so the wait is on the process the SCM NAMED FOR THE SERVICE
        # (Win32_Service.ProcessId, read before the stop), by handle. If that process survives the
        # bound it is terminated - THAT pid, the SCM's own, and nothing else. The by-name kill that
        # stood here until 2026-10-03 (`Get-Process xenbus_monitor* | Stop-Process`, then taskkill /T
        # on every match) ended any process with that name, which is a decision about something this
        # installer did not start and cannot identify (owner's rule, docs/ADR-updater.md 12.4).
        $xbmStop = Stop-ServiceProcess -Name 'xenbus_monitor' -TimeoutSec 10 -TerminateSurvivor
        Write-Log "xenbus_monitor: $($xbmStop.detail)"
    }
    # GUARD:xbmbyname
    # VERIFY BY COUNTING, because a survivor here is the difference between an install and a brick.
    # A monitor process the SCM does not own - the shape measured 2026-08-28: a Disabled/Stopped
    # service (a previous install disabled it) with a monitor process still in memory from before -
    # is found by name, REPORTED with its pid and NOT killed. With -FatalIfSurvives the installer
    # refuses to start msiexec under it (an install can be retried, a bricked guest cannot); the
    # per-boot enforcement in pvnic-selfprime's payload keeps the service from starting again, so a
    # reboot clears the state.
    $alive = @(Get-Process -Name 'xenbus_monitor*' -ErrorAction SilentlyContinue)
    if ($alive.Count) {
        $who = (($alive | ForEach-Object { "$($_.Name)($($_.Id))" }) -join ', ')
        $script:Result.detail.xenbus_monitor_survivors = @($alive | ForEach-Object { $_.Id })
        if ($FatalIfSurvives) {
            Fail ("xenbus_monitor STILL RUNNING after the service stop: $who - not the pid the SCM reported for the " +
                  'service, so not a process this installer owns, and it is NOT killed. REFUSING to start msiexec under ' +
                  'it: that process answers the reboot request the PV driver install files and restarts the guest ' +
                  'mid-install (Automatic Repair / headless, reproduced 5/5). Reboot the guest (the per-boot enforcement ' +
                  "keeps the service off) and re-run. [$Why]")
        }
        Write-Log ("xenbus_monitor STILL RUNNING after the service stop: $who - not owned by the SCM, NOT killed; " +
                   'it can restart the guest during the install') 'WARN'
    }
    # ---- XBM-STOP-END
    $state = if ($svc) { "was $($svc.StartType)/$($svc.Status)" } else { 'service not present yet' }
    $reason = if ($Why) { " [$Why]" } else { '' }
    Write-Log "xenbus_monitor disabled, AutoReboot=0 ($state)$reason"
    $script:Result.detail.xenbus_monitor = 'disabled'
    return $true
}

$script:TaskName = 'QwtImprovedSetup'

# The qrexec agent's per-boot key (core-agent qrexec-agent.h QREXEC_HELLO_BOOT_KEY): an agent hello that finds it already
# made is not the boot's first, so a trigger-pipe failure during an install warns and recovers instead of powering the
# qube off. Volatile, native view, Boot = this boot's mark written only by whoever made the key. Made at every stage
# entry and again before every QrexecAgent start; a failure is one ERROR line and the stage goes on.
function New-QrexecHelloBootKey {
    param([Parameter(Mandatory)][string]$Site)
    # THE PARENT PERSISTENT, ONLY THE LEAF VOLATILE. RegCreateKeyEx creates every missing key of a path with the options
    # it is given, so one volatile create of the full path on a clean guest - no Qubes Tools key yet - made
    # 'Invisible Things Lab' and 'Qubes Tools' volatile: the MSI then wrote QWT's whole configuration into keys that
    # vanish at the next restart, and every clean install of build-4.3.48.1657 ended in Windows recovery.
    try {
        $hklm = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
        $parent = $hklm.CreateSubKey($script:InstallResumeKey)
        if ($null -eq $parent) { throw 'CreateSubKey of the Qubes Tools key returned no key' }
        try {
            $key = $parent.CreateSubKey('QrexecHelloThisBoot', [Microsoft.Win32.RegistryKeyPermissionCheck]::ReadWriteSubTree, [Microsoft.Win32.RegistryOptions]::Volatile)
        } finally { $parent.Close() }
        if ($null -eq $key) { throw 'CreateSubKey returned no key' }
        try {
            if ($null -eq $key.GetValue('Boot', $null)) {
                $key.SetValue('Boot', [DateTime]::UtcNow.ToFileTimeUtc(), [Microsoft.Win32.RegistryValueKind]::QWord)
            }
        } finally { $key.Close() }
    } catch {
        Write-Log "qrexec per-boot key not made ($Site): $($_.Exception.Message) - an agent start in this stage counts as the boot's first, and a trigger-pipe failure there powers the qube off" 'ERROR'
    }
}

# Set while a stage resumes after a reboot (core-agent QREXEC_INSTALL_RESUME_VALUE): the resumed boot's first agent hello
# reads it as not at boot and deletes it. Native view, under the agent's configuration key.
$script:InstallResumeKey   = 'SOFTWARE\Invisible Things Lab\Qubes Tools'
$script:InstallResumeValue = 'QrexecInstallResume'
# The progress window of a resumed stage (owner 2026-12-14: «it should still show the progress, even if there are no
# controls»). The stage runs as SYSTEM in session 0, where no window can open, so the sign-in that follows the restart
# starts Setup-Gui.ps1 -Watch, which only reads the install log. Armed with the resume task and removed with it.
$script:ProgressRunKey   = 'SOFTWARE\Microsoft\Windows\CurrentVersion\Run'
$script:ProgressRunValue = 'QubesToolsSetupProgress'

function Set-BootResume {
    param([Parameter(Mandatory)][string]$ScriptPath, [string[]]$ExtraArgs = @())
    # A scheduled ONSTART task running as SYSTEM, NOT HKLM\...\RunOnce: RunOnce entries
    # execute with the logged-on user's FILTERED token under UAC, so the resumed stage
    # would not be elevated and every step here needs elevation.
    if ($ScriptPath -match '\s') {
        Fail "-Auto needs a space-free payload path for the resume task; got '$ScriptPath' (pass -WorkDir C:\something-without-spaces)"
    }
    $argline = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $ScriptPath) + $ExtraArgs
    $cmd = 'powershell.exe ' + ($argline -join ' ')
    # /DELAY 0000:30 is THE FLOOR, not the readiness wait. ONSTART fires when the Task Scheduler
    # service starts - inside the auto-start wave, before Winmgmt and the Storage provider answer
    # and before an upgrade's still-registered QubesGuiWatchdog has started - so a small fixed
    # delay stays for SCM/WMI to be usable. Everything that actually varies from boot to boot is
    # waited on BY NAME at stage-2 entry and again before msiexec (Wait-PnpSettled =
    # CMP_WaitNoPendingInstallEvents, Wait-WindowsInstallerIdle = the Global\_MSIExecute mutex,
    # plus the bounded 1618 retry). Until those existed this was 0001:00 as a stand-in for them;
    # with them in place the extra 30 s were dead time on EVERY install reboot (two reboots on an
    # uninstall-first upgrade). mmmm:ss is the form schtasks documents for ONSTART; a rejected
    # value Fails loudly below (rc check + /Query proof), it cannot arm nothing silently.
    # Same native-stderr trap as Clear-BootResume: schtasks can warn on stderr (e.g.
    # overwriting an existing task with /F) and that would terminate under
    # ErrorActionPreference='Stop'. Judge the EXIT CODE, never the stream.
    # $LASTEXITCODE is cleared FIRST: when the stderr record throws, PS 5.1 has not yet assigned the
    # exit code, so the catch left the PREVIOUS native command's 0 (bcdedit's, here) in place and a
    # failed /Create passed as armed - the -Auto path then rebooted with nothing to run stage 2.
    # $null reads as failure below.
    $global:LASTEXITCODE = $null
    try { & schtasks.exe /Create /TN $script:TaskName /SC ONSTART /DELAY 0000:30 `
                   /RU SYSTEM /RL HIGHEST /F /TR $cmd *>&1 | Out-Null } catch { }
    if ($LASTEXITCODE -ne 0) { Fail "schtasks /Create failed (rc '$LASTEXITCODE') - cannot arm the post-reboot resume" }
    # And PROVE the task exists - the reboot that follows depends on nothing else.
    $global:LASTEXITCODE = $null
    try { & schtasks.exe /Query /TN $script:TaskName *>&1 | Out-Null } catch { }
    if ($LASTEXITCODE -ne 0) { Fail "schtasks /Create reported success but '$script:TaskName' does not exist (query rc '$LASTEXITCODE') - cannot arm the post-reboot resume" }
    try {
        $hklm = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
        $cfg = $hklm.CreateSubKey($script:InstallResumeKey)
        try { $cfg.SetValue($script:InstallResumeValue, 1, [Microsoft.Win32.RegistryValueKind]::DWord) } finally { $cfg.Close() }
    } catch {
        Write-Log "install-resume marker not set: $($_.Exception.Message) - the resumed boot's first agent start counts as at boot, and a trigger-pipe failure there powers the qube off" 'ERROR'
    }
    # The window is a view: failing to arm it is said, never fatal. conhost --headless: no console flashes at sign-in.
    $gui = Join-Path (Split-Path -Parent $ScriptPath) 'Setup-Gui.ps1'
    if (Test-Path -LiteralPath $gui) {
        $line = "`"$env:SystemRoot\System32\conhost.exe`" --headless powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$gui`" -Root `"$(Split-Path -Parent $ScriptPath)`" -Watch"
        try {
            $hklm = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
            $run = $hklm.CreateSubKey($script:ProgressRunKey)
            try { $run.SetValue($script:ProgressRunValue, $line, [Microsoft.Win32.RegistryValueKind]::String) } finally { $run.Close() }
            Write-Log "progress window armed for the next sign-in: $line"
        } catch { Write-Log "progress window not armed for the next sign-in: $($_.Exception.Message)" 'WARN' }
    } else { Write-Log "progress window not armed: no $gui" 'WARN' }
    # The scheduler's own record of whether this task ran at the next boot (201/203 in
    # Microsoft-Windows-TaskScheduler/Operational) exists only while that channel is on, and client
    # Windows ships it off. Register-QwtDeathReporter turns it on in STAGE 2 - after the boot this
    # task must fire in - so on a clean install the boot that matters kept no record, and
    # STAGE2RESUMETASKSILENTLYDOESNOTFIRE could not be read. A diagnostic: a failure is said, never fatal.
    $global:LASTEXITCODE = $null
    try { & wevtutil.exe set-log Microsoft-Windows-TaskScheduler/Operational /enabled:true *>&1 | Out-Null } catch { }
    $taskLog = if ($LASTEXITCODE -eq 0) { 'on' } else { "NOT on (wevtutil rc '$LASTEXITCODE') - the next boot keeps no record of whether it ran" }
    Write-Log "boot resume armed as SYSTEM task '$script:TaskName': $cmd; task scheduler history $taskLog" $(if ($LASTEXITCODE -eq 0) { 'INFO' } else { 'WARN' })
}

function Clear-BootResume {
    # schtasks writes "ERROR: The system cannot find the file specified." to STDERR when
    # the task does not exist - and under $ErrorActionPreference='Stop' PowerShell turns
    # a native command's stderr into a TERMINATING error. So this no-op aborted the whole
    # install whenever stage 2 ran without a prior -Auto stage 1 (measured 2026-08-06 on a
    # fresh guest whose boot ISO had already enabled testsigning). Same trap as the
    # pnp-revert setup script hit earlier; swallow it explicitly.
    try { & schtasks.exe /Delete /TN $script:TaskName /F *>&1 | Out-Null } catch { }
    $global:LASTEXITCODE = 0
    try {
        $hklm = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
        $cfg = $hklm.OpenSubKey($script:InstallResumeKey, $true)
        if ($cfg) { try { $cfg.DeleteValue($script:InstallResumeValue, $false) } finally { $cfg.Close() } }
    } catch { Write-Log "install-resume marker not cleared: $($_.Exception.Message)" 'WARN' }
    try {
        $hklm = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
        $run = $hklm.OpenSubKey($script:ProgressRunKey, $true)
        if ($run) { try { $run.DeleteValue($script:ProgressRunValue, $false) } finally { $run.Close() } }
    } catch { Write-Log "progress window's sign-in entry not cleared: $($_.Exception.Message)" 'WARN' }
}

# --------------------------------------------------------------- gui-agent registry seed
# ---- RECOVERY-SUSPEND-BEGIN  (tools/tests/procown-sites-test.ps1 extracts this region by marker)
# THE VERDICT ON A RECOVERY CHANGE IS THE READBACK, NEVER sc.exe's EXIT CODE (docs/ADR-updater.md 3,
# "verify by effect, never by exit code"). An exit code cannot tell you the SCM will not restart a service;
# only the configuration can. $null means the configuration could not be READ - missing data, never
# mistaken for "no actions configured".
function Read-QubesServiceRecovery {
    # THE REGISTRY, NOT sc.exe's TEXT - guest/health-check.ps1's parse (SVC-RECOVERY-CHECK). FailureActions is the raw
    # SERVICE_FAILURE_ACTIONS the SCM consumes (dwResetPeriod at 0; cActions at 12; the actions' offset at 16; SC_ACTION
    # {Type, Delay} pairs), and `sc qfailure` localizes its action words: on German Windows the 'RESTART -- Delay =' match
    # found nothing, so stored win11de-tup installs recorded 'reset=86400 actions=none' for armed services, the disarm
    # readback passed vacuously, and Resume-'s readback could never see an action - svc_recovery_rearm_failed on every
    # Fail there (Mythos re-audit 2026-12-06, :1036). Layout read on win11r-up QdbDaemon the same day:
    # 80510100 00000000 00000000 03000000 14000000 01000000 88130000 ... = 86400 s, 3 x RESTART 5000/15000/60000.
    # $null = the service key does not exist or cannot be read; no FailureActions value = no actions.
    param([Parameter(Mandatory)][string]$Name)
    $svcKey = "HKLM:\SYSTEM\CurrentControlSet\Services\$Name"
    try { if (-not (Test-Path -LiteralPath $svcKey)) { return $null } } catch { return $null }
    $fa = $null
    try { $fa = (Get-ItemProperty -LiteralPath $svcKey -Name 'FailureActions' -ErrorAction Stop).FailureActions } catch { $fa = $null }
    $reset = 0; $acts = @()
    if ($fa -and $fa.Count -ge 20) {
        $reset = [BitConverter]::ToUInt32($fa, 0)
        $cActions = [int][BitConverter]::ToUInt32($fa, 12)
        $off = [int][BitConverter]::ToUInt32($fa, 16)
        for ($i = 0; $i -lt $cActions -and ($off + 8 * $i + 8) -le $fa.Count; $i++) {
            $aType = [BitConverter]::ToUInt32($fa, $off + 8 * $i)
            $aDelay = [BitConverter]::ToUInt32($fa, $off + 8 * $i + 4)
            $word = switch ($aType) { 1 { 'restart' } 2 { 'reboot' } 3 { 'run process' } default { $null } }   # 0 = SC_ACTION_NONE
            if ($word) { $acts += "$word/$aDelay" }
        }
    }
    return @{ reset = "$reset"; actions = $acts }
}

function Suspend-QubesServiceRecovery {
    # DISARM THE RELAUNCHER BEFORE ENDING ITS TARGET (the owner's rule, 2026-10-07: "if you terminate something
    # that relaunches you need to make sure it STOPS relaunching beforehand"; docs/ADR-supervision.md 5).
    #
    # The SCM is a relauncher. Every service of ours carries recovery actions (Set-QubesServiceRecovery below:
    # restart after 5 s, 15 s, 60 s, with FailureActionsOnNonCrashFailures so they fire when a service ENDS WITH
    # AN ERROR and not only on a crash) - and on a reinstall or an upgrade they were armed by the PREVIOUS
    # install and are armed while this stage runs. Measured 2026-10-06 on WIN10-reinstall: this stage stopped
    # QdbDaemon cleanly, and ~5 s later it was running again, behind the serialized start this stage promises;
    # the MSI was innocent (its own verbose log: "Skipping action: StartServices (condition is false)", and not
    # one ServiceStart/ServiceDelete op in the whole log), and of the three services stopped the same way only
    # QdbDaemon came back - the one whose worker returns an error on a requested stop
    # (winutils/src/service.c, a patch until the 2026-11-07 assimilation, now exempts a requested stop, which is the other half of
    # this fix). Jev: root cause 0.99, this fix shape 0.89.
    #
    # So: before a DELIBERATE stop of one of our services, its recovery is read, RECORDED and disarmed; the
    # re-arm is Set-QubesServiceRecovery at the end of the stage (it writes the standard config for all three,
    # whatever was there before), and Resume-QubesServiceRecovery restores the recorded config on the paths that
    # do not reach it. A disarm that fails is an ERROR-class detail the harness grades - never a silent continue,
    # because the stop that follows would then race a restart exactly as before.
    param([Parameter(Mandatory)][string]$Name)
    # EXISTENCE IS PROBED FIRST AND ON ITS OWN, not inferred from the failure-configuration read.
    # `sc query <name>` answers 1060 (ERROR_SERVICE_DOES_NOT_EXIST) for a name the SCM does not know,
    # and that is the only question being asked here; a service that EXISTS but whose FAILURE
    # configuration cannot be read is a different case and must keep taking the ERROR path below.
    #
    # WHY THIS BRANCH EXISTS. On a CLEAN install our services are created later by the MSI, so the
    # disarm ran against a name the SCM does not know: both sc.exe writes answered 1060, the readback
    # was $null, and the function set svc_recovery_disarm_failed - which result-flags.py grades as
    # error-class, so the installer's RESULT read non-green on EVERY clean cell. Measured 2026-10-08
    # on WIN10-clean and WIN11-clean of the 4.3.36 release gate:
    #   svc_recovery_disarm_failed=QubesGuiWatchdog: still=unreadable (sc failure=1060 failureflag=1060)
    # A service that does not exist cannot be restarted behind this stage, so there is nothing to
    # disarm and that is not a failed disarm.
    #
    # THE ABSENCE IS STILL REPORTED. svc_recovery_absent is informational, and a service that SHOULD
    # exist by the end of the stage is caught by Set-QubesServiceRecovery's arming, whose
    # service_recovery detail IS error-class in result-flags.py. Nothing is hidden, and NOTHING is
    # recorded in $script:RecoverySuspended, so Resume- never restores onto a name that may still be
    # absent.
    $exrc = 0
    try { & sc.exe query $Name 2>&1 | Out-Null; $exrc = $LASTEXITCODE } catch { $exrc = -1 }
    if ($exrc -eq 1060) {
        Write-Log "recovery disarm for ${Name}: the service is not installed on this system (sc query rc=1060), so the SCM has nothing to restart behind this stage - nothing to disarm"
        $script:RecoveryAbsent[$Name] = $true
        $script:Result.detail.svc_recovery_absent = (($script:RecoveryAbsent.Keys | Sort-Object) -join ' ')
        return $true
    }

    # The first reading, through Read-QubesServiceRecovery (the registry, locale-free - see there): this parsed sc's
    # localized text and recorded 'actions=none' for an armed service on German Windows.
    $before = 'unreadable'
    try {
        $r0 = Read-QubesServiceRecovery $Name
        if ($null -ne $r0) { $before = "reset=$($r0.reset) actions=$(if ($r0.actions.Count) { $r0.actions -join '/' } else { 'none' })" }
    } catch { $before = "error: $($_.Exception.Message)" }
    # Reaching here means `sc query` found the service, so an unreadable configuration is NOT absence: it
    # stays missing data and keeps the ERROR path below.
    # '""' IS A LITERAL TWO-QUOTE TOKEN, and the reason this function never worked. Windows PowerShell 5.1 -
    # what runs on the guest - DROPS a bare "" when calling a native executable, so sc.exe received
    # `failure <svc> reset= 0 actions=` with nothing after it and answered 1639, ERROR_INVALID_COMMAND_LINE.
    # Measured on the rig 2026-10-07: the disarm had therefore NEVER run, in any build, and the detail key
    # that said so was unclassified in the checker until the same day, so the install read green.
    & sc.exe failure $Name reset= 0 actions= '""' 2>&1 | Out-Null
    $rc1 = $LASTEXITCODE
    & sc.exe failureflag $Name 0 2>&1 | Out-Null
    $rc2 = $LASTEXITCODE
    # IDEMPOTENT, AND THE RECORD IS THE FIRST READING. Measured 2026-10-07 on win11r-gz: `$h = $h + @{k=v}` THROWS
    # "Item has already been added" when the key is already there, and Stop-QwtRuntime runs from three sites, so the
    # second suspend of QubesGuiWatchdog ended stage 2 with that exception and the install delivered nothing. Keeping
    # the FIRST reading matters just as much: a second `sc qfailure` reads the DISARMED state, so overwriting would
    # make the re-arm restore "no actions" - the very configuration the arming exists to prevent.
    if (-not $script:RecoverySuspended.ContainsKey($Name)) { $script:RecoverySuspended[$Name] = $before }
    # AND THE VERDICT IS THE READBACK, not $rc1/$rc2 - an exit code of 0 from a command that wrote nothing
    # would read exactly like success. The codes stay in the message as evidence.
    $after = Read-QubesServiceRecovery $Name
    if ($null -ne $after -and $after.actions.Count -eq 0) {
        Write-Log "recovery disarmed for $Name before this stage stops it (was: $before; now reads no actions); the SCM cannot restart it behind us"
        $script:Result.detail.svc_recovery_suspended = (($script:RecoverySuspended.GetEnumerator() | ForEach-Object { "$($_.Key)[$($_.Value)]" }) -join ' ')
        return $true
    }
    $still = $(if ($null -eq $after) { 'unreadable' } else { ($after.actions -join '/') })
    Write-Log "could not disarm recovery for ${Name}: it STILL reads '$still' (sc failure=$rc1 failureflag=$rc2) - the SCM may restart it while this stage has it stopped" 'ERROR'
    $script:Result.detail.svc_recovery_disarm_failed = "${Name}: still=$still (sc failure=$rc1 failureflag=$rc2)"
    return $false
}

function Resume-QubesServiceRecovery {
    # Restore what Suspend-QubesServiceRecovery recorded, for the paths that do not reach
    # Set-QubesServiceRecovery. A service whose prior config could not be read is armed with the standard
    # configuration rather than left bare - a guest must never leave this installer with no recovery at all.
    param([string]$Name)
    $names = if ($Name) { @($Name) } else { @($script:RecoverySuspended.Keys) }
    foreach ($n in $names) {
        if (-not $script:RecoverySuspended.ContainsKey($n)) { continue }
        $prior = $script:RecoverySuspended[$n]
        # A RECORDED SERVICE MAY BE GONE BY NOW: msiexec /x on the uninstall-first branch removes QubesGuiWatchdog after
        # Stop-QwtRuntime recorded it, and pvnic-selfprime deletes QwtngNetSetup to recreate it. Arming a name that does
        # not exist reads back 'unreadable' and would set svc_recovery_rearm_failed (error-class) on a run that failed
        # for another reason - the wrong cause (Mythos re-audit 2026-12-06). Absent is Suspend-'s absent, not a failure.
        $exrc = 0
        try { & sc.exe query $n 2>&1 | Out-Null; $exrc = $LASTEXITCODE } catch { $exrc = -1 }
        if ($exrc -eq 1060) {
            Write-Log "recovery re-arm for ${n}: the service is no longer installed (sc query rc=1060; prior: $prior) - nothing to restore"
            $script:RecoveryAbsent[$n] = $true
            $script:Result.detail.svc_recovery_absent = (($script:RecoveryAbsent.Keys | Sort-Object) -join ' ')
            [void]$script:RecoverySuspended.Remove($n)
            continue
        }
        $m = [regex]::Match([string]$prior, 'reset=(\d+) actions=(.+)$')
        if ($m.Success -and $m.Groups[2].Value -ne 'none') {
            & sc.exe failure $n reset= $m.Groups[1].Value actions= $m.Groups[2].Value 2>&1 | Out-Null
        } else {
            & sc.exe failure $n reset= 86400 actions= restart/5000/restart/15000/restart/60000 2>&1 | Out-Null
        }
        & sc.exe failureflag $n 1 2>&1 | Out-Null
        # READ BACK HERE TOO. This call was never checked at all, and a silent failure here is worse than a
        # silent failure in the disarm: the guest leaves the installer with NO recovery for a service of ours
        # while the log says "re-armed".
        $now = Read-QubesServiceRecovery $n
        if ($null -ne $now -and $now.actions.Count -gt 0) {
            Write-Log "recovery re-armed for $n (now: $($now.actions -join '/'); prior: $prior)"
        } else {
            $st = $(if ($null -eq $now) { 'unreadable' } else { 'NO actions' })
            Write-Log "could not re-arm recovery for ${n}: it reads '$st' (prior: $prior) - this service would be left with no SCM recovery" 'ERROR'
            $script:Result.detail.svc_recovery_rearm_failed = "${n}: $st (prior: $prior)"
        }
        [void]$script:RecoverySuspended.Remove($n)
    }
}
# ---- RECOVERY-SUSPEND-END

# ---- SVC-RECOVERY-BEGIN
function Set-QubesServiceRecovery {
    # SELF-HEALING FOR THE CONTROL CHANNEL (2026-09-06, measured).
    #
    # A primed guest intermittently came up with NO qrexec: Windows fully booted, xencons
    # serving a console login, the domain Running - and qtest, the gui-agent log and the event
    # log all unreachable, because every one of them rides qrexec. A plain restart cured it in
    # 25 s, so nothing was corrupt; the service simply had not started on that boot.
    #
    # The reason it stayed dead is visible in the service's own configuration as the MSI leaves
    # it:
    #     SERVICE_NAME: QrexecAgent
    #       START_TYPE   : 2  AUTO_START
    #       ERROR_CONTROL: 0  IGNORE
    #       DEPENDENCIES : QdbDaemon
    #       RESET_PERIOD : 0          <- sc qfailure: NO failure actions at all
    # No recovery actions, and ERROR_CONTROL=IGNORE, so a transient start failure - or a failure
    # of its QdbDaemon dependency, which the post-install reboot makes far more likely - is
    # simply accepted and never retried. The guest is then permanently unreachable until a human
    # reboots it, which for a Windows qube means its control channel is gone with no diagnosis.
    #
    # Give the services ordinary Windows recovery: restart after 5 s, 15 s, then every 60 s,
    # with the counter reset daily. FAILURE_ACTIONS_FLAG=1 is what makes the actions apply when
    # the service exits with an error rather than only when it crashes - without it a failed
    # START is still not retried, which is exactly the case that bit us.
    # Outcome per service goes into Result.detail as well as the log: a WARN in the text log alone
    # let a guest ship with the stock no-recovery configuration under ok:true, graded by the harness
    # identically to a correctly armed one.
    #
    # EVERY SERVICE OF OURS (docs/ADR-supervision.md 4, 2026-10-03): the three the MSI registers -
    # QdbDaemon, QrexecAgent and QubesGuiWatchdog, the service that keeps the GUI agent alive, which
    # until then was the one service of ours with no recovery at all. The fourth, QwtngNetSetup, is
    # not the MSI's: pvnic-selfprime.ps1 creates it later in this stage and arms it where it is
    # created (its NETSETUP-RECOVERY region); health-check.ps1 2b asserts all four.
    $recov = [ordered]@{}
    foreach ($svc in 'QdbDaemon', 'QrexecAgent', 'QubesGuiWatchdog') {
        try {
            & sc.exe failure $svc reset= 86400 actions= restart/5000/restart/15000/restart/60000 | Out-Null
            $rc1 = $LASTEXITCODE
            & sc.exe failureflag $svc 1 | Out-Null
            $rc2 = $LASTEXITCODE
            if ($rc1 -eq 0 -and $rc2 -eq 0) {
                Write-Log "service recovery armed for $svc (restart 5s/15s/60s, flag on)"
                $recov[$svc] = 'armed'
                # Armed now: a later failure path's Resume-QubesServiceRecovery must not restore the pre-stop reading over it.
                [void]$script:RecoverySuspended.Remove($svc)
            } else {
                # Not fatal: the install is still good, the guest just keeps the old
                # no-recovery behaviour. Say so at WARN rather than failing the install.
                Write-Log "could not arm service recovery for ${svc}: sc failure=$rc1 failureflag=$rc2" 'WARN'
                $recov[$svc] = "failed: sc failure=$rc1 failureflag=$rc2"
            }
        } catch {
            Write-Log "could not arm service recovery for ${svc}: $_" 'WARN'
            $recov[$svc] = "error: $($_.Exception.Message)"
        }
    }
    $script:Result.detail.service_recovery = $recov
}
# ---- SVC-RECOVERY-END

# ---- SVC-SERIAL-START-BEGIN
# ONE SERVICE AT A TIME AFTER MSIEXEC, AND THE QREXEC SERVICE LAST (docs/ADR-boot.md 1 and 2; owner-approved 2026-10-04).
#
# THE DEFECT THIS REMOVES. The guest stall - qrexec dead, the guest frozen, the domain Running - is QEMU
# in the stub domain no longer completing the guest's I/O requests: Xen holds a vCPU with pause_flags=4
# (VPF_blocked_in_xen) waiting for the device model, and it strikes in a FRESH domain's first minutes
# under CONCENTRATED guest activity (findings/wedge.md, measured 2026-10-04). In stage 2 of a clean
# install the install log stopped 4 s after msiexec returned ("QWT_INSTALL_OK rc=3010", "cleared a
# pending PV reboot request" were its last lines) - the instant the MSI's StartServices action had
# started QdbDaemon, QrexecAgent and QubesGuiWatchdog TOGETHER: three services each opening its own
# vchan and xenstore connections to dom0 at once (and the GUI agent granting its framebuffer), while
# the harness's first qrexec call landed and this installer went on into its device work. The SCM's own
# sequencing serializes nothing that reaches Xen: each service reports RUNNING before its worker thread
# does the vchan work (windows-utils SvcMainLoop), so Wait="yes" in the MSI waits for nothing real.
#
# THE RULE (Jev 0.93 on the practice, 0.99 on this shape for the product): in a fresh domain's first
# minutes, SERIALIZE AND PACE everything that reaches QEMU/Xen - one thing at a time, each step started
# when the previous one's completion is OBSERVED, never everything at once.
#
# THE WINDOW (docs/ADR-boot.md 2, owner 2026-10-04; Jev 0.95 for this shape, 0.91 "removes the window
# for every caller"). Every qrexec call INTO the guest makes the guest map the caller's vchan ring and
# unmap it at close (the service side is the vchan client), and each of those is a synchronous round
# trip to QEMU in the stub domain: Xen 4.19's p2m_remove_entry requests a device-model mapcache
# invalidate for every page the guest removes from its physmap, and QEMU 9.0.2's invalidate handler runs
# bdrv_drain_all first. The guest's own outgoing calls and the agent's control channel only GRANT pages.
# Four recorded stage-2 freezes (#3, #5, #6, E18) are each a call into the guest that landed between the
# moment QWT's services came up after msiexec and the stage's power-off - the window in which this stage
# installs drivers, creates the IDD device, disables the emulated VGA and arms the PV NIC latch. Before
# 168f72c (2026-09-08) the stage-2 agent usually gave up after 60 s waiting for QubesDB, so that window
# ran with no qrexec service at all; the stall rate rose after it. ADR-boot 1 declined to hold qrexec
# back for the stage; on this mechanism the owner chose it: the qrexec SERVICE opens only after the
# device work. QdbDaemon still comes up first and ready - the device work reads the qube class from the
# live qubesdb (the PV NIC priming latch) - and QrexecAgent is HELD here and started by
# Start-HeldQrexecAgent once the last device-work step is done.
#
# HOW. The MSI is built from the pinned WiX with packaging/patch-installer-serialize-services.ps1
# applied (qwt-full.yml): its StartServices action is conditioned on the public property
# QWTNG_SERIALSTART. Stage 2 passes QWTNG_SERIALSTART=1, so Windows Installer registers the services
# (InstallServices, auto-start, same dependencies) and leaves them STOPPED; then this installer starts
# them itself, in dependency order, through the SCM:
#   QdbDaemon        Start-Service, observe RUNNING, then observe READY: the local database answers the
#                    qube's own /name (the VM-side store is empty until dom0's daemon has connected over
#                    the vchan and pushed it - a readable /name is the whole path, pipe + vchan + dom0,
#                    observed from inside with the client DLL the MSI just installed into System32);
#   QrexecAgent      HELD - not started here (svc_serial_start: held-for-device-work). Start-HeldQrexecAgent
#                    starts it - Start-Service, observe RUNNING, the same code (no cheap in-guest observable
#                    of the daemon handshake exists: the agent writes nothing the guest can read until
#                    advertise-tools runs AFTER a user logon, and the vchan server's xenstore node would need
#                    xencontrol.dll) - at the QREXEC-RELEASE site after the last device-work step of the stage,
#                    and on every exit path after msiexec that does not power off (Fail, the main catch, a
#                    refused power-off). On the -Auto -RebootAtEnd path it stays held through the release site
#                    and is started only right before the power-off, so advertise-tools tells dom0 gui=1 /
#                    gui-emulated=0 and nothing else (Start-QrexecAgentForGuiOnlyAdvertise; svc_qrexec_start,
#                    gui_only_advertise). One the MSI had
#                    started anyway (svc_msi_started) is observed running like any other, never stopped to be
#                    held. A RESULT written on a non-power-off path with it still held is an error of its own
#                    (Emit-Result: svc_qrexec_never_started).
#   QubesGuiWatchdog HELD - not started at all. The very next thing this stage does is stop it for the
#                    rest of the stage (GUI-QUIESCE: no capture agent during the display surgery), so
#                    the MSI-era start was a start, a framebuffer grant, a broker launch and a stop
#                    within seconds - pure churn at the most fragile moment. It is NOT started again in
#                    this boot (a restarted agent maps no windows - gui_restored 'skipped: next start');
#                    the next start brings it up with its auto-start type.
# Each wait is OBSERVED and bounded only as a FAILURE DETECTOR: a service that never reaches RUNNING or
# never becomes ready is an ERROR with a flag the harness grades (svc_serial_start_failed), the services
# after it are NOT attempted (their dependency failed; asking the SCM would only start more things), and
# the stage continues into a defined, reported state - never a silent continue, never a fixed sleep.
# Recovery (Set-QubesServiceRecovery) is armed AFTER this on purpose: an armed SCM restarting a failed
# service behind these waits would be unobserved activity and would turn a loud failure into a flap.
# The contract is checked at both ends: Assert-MsiSerialStartContract refuses to run an MSI whose
# StartServices row does not carry the condition (a package where the patch did not ship is refused,
# not silently un-paced), and Assert-NoServiceStartedByMsi records, after msiexec, any service it
# started anyway (svc_msi_started, error-class).
$script:MsiSerialStartProperty = 'QWTNG_SERIALSTART'
# The services the MSI registers with ServiceControl Start="install" (CoreComponents.wxs, GuiComponents.wxs
# of the pinned WiX), in dependency order: QrexecAgent declares ServiceDependency QdbDaemon, QubesGuiWatchdog
# declares QrexecAgent. QdbDaemon itself depends on xenagent (xeniface's agent), which the SCM starts for it.
$script:QwtMsiServices = @('QdbDaemon', 'QrexecAgent', 'QubesGuiWatchdog')
# What Suspend-QubesServiceRecovery disarmed, and what it was: the re-arm's source and the RESULT's record.
$script:RecoverySuspended = @{}
# Services that were ABSENT when their recovery disarm was attempted. Recorded, not fatal: a clean
# install creates our services later, so absence there is expected - but it must stay VISIBLE, or a
# service that should exist and does not would read green.
$script:RecoveryAbsent = @{}

function Read-QwtQubesDbValue {
    # One qubesdb read, OUT OF THIS PROCESS: tools\qubesdb-read.exe from this setup tree (release-package
    # always builds it, make-setup hashes it into SHA256SUMS) loads System32\qubesdb-client.dll, reads, and
    # exits. $null = unreadable (no daemon, no pipe, dom0 not connected yet, key absent) - that is the
    # NOT-READY answer, never an error.
    # NEVER IN-PROCESS AGAIN. This read used to [DllImport] qubesdb-client.dll into the installer itself, and
    # that DLL is a file of the MSI's Core feature: once the QdbDaemon readiness probe had run, the installer
    # held it mapped, so the ADDLOCAL-only retry (REINSTALLMODE=amus, every file replaced) had the Restart
    # Manager close the holder - the installer. Measured 2026-11-26, WIN10-reinstall on win10-acc: RestartManager
    # 10002 "Shutting down ... 'Windows PowerShell'" at 00:52:06, the installer gone mid-retry, no RESULT,
    # QrexecAgent still held, the cell an "install STALLED". The per-boot priming block's QdbPrime still loads the
    # DLL in-process; it runs after the last msiexec of the stage.
    param([Parameter(Mandatory)][string]$Path)
    $exe = Join-Path $PSScriptRoot 'tools\qubesdb-read.exe'
    if (-not (Test-Path -LiteralPath $exe)) { Fail "setup tree has no $exe - a release package always carries it; the installer reads qubesdb only through it" }
    # LOCAL 'Continue': under this script's 'Stop', Windows PowerShell 5.1 turns a native command's stderr line
    # into a TERMINATING error even with 2>$null - and qubesdb-read writes one on every not-ready exit (DLL
    # missing, daemon down, key absent), so callers got a throw instead of $null (the stage-1 clock WARN).
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $out = & $exe $Path 2>$null; $rc = $LASTEXITCODE } finally { $ErrorActionPreference = $prevEap }
    if ($rc -ne 0) { return $null }   # 1 = key absent, >=2 = DLL/daemon not there yet
    return (@($out) -join "`n")
}

# Readiness, where it is cheaply observable. A service without an entry is ready when the SCM says RUNNING.
$script:QwtServiceReadiness = @{
    'QdbDaemon' = @{ what = '/name readable from the local qubesdb (dom0 connected and synced)'; probe = { $null -ne (Read-QwtQubesDbValue '/name') } }
}

function New-QwtMsiInstallerObject { return (New-Object -ComObject WindowsInstaller.Installer) }
function Invoke-QwtComMember {
    # WindowsInstaller.Installer exposes no type information PowerShell can bind to, so its members are
    # reached by reflection - the same idiom as Get-PackagePvDiskDriverVersion. One function so the
    # offline test can drive the contract check against a scripted database.
    param([Parameter(Mandatory)]$Object, [Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string]$Kind, [object[]]$Arguments = $null)
    return $Object.GetType().InvokeMember($Name, $Kind, $null, $Object, $Arguments)
}

function Get-QwtMsiStartServicesCondition {
    # The Condition column of the MSI's own InstallExecuteSequence row for StartServices, read from the
    # database the installer is about to run - not from a manifest claim about it. Throws when the
    # database cannot be read (missing data is not "no condition"); $null when the row is absent.
    param([Parameter(Mandatory)][string]$MsiPath)
    $wi = New-QwtMsiInstallerObject
    $db = Invoke-QwtComMember $wi 'OpenDatabase' 'InvokeMethod' @($MsiPath, 0)
    $view = Invoke-QwtComMember $db 'OpenView' 'InvokeMethod' @("SELECT ``Condition`` FROM ``InstallExecuteSequence`` WHERE ``Action``='StartServices'")
    [void](Invoke-QwtComMember $view 'Execute' 'InvokeMethod' $null)
    $rec = Invoke-QwtComMember $view 'Fetch' 'InvokeMethod' $null
    if (-not $rec) { return $null }
    return [string](Invoke-QwtComMember $rec 'StringData' 'GetProperty' @(1))
}

function Assert-MsiSerialStartContract {
    # REFUSE AN MSI THAT WOULD START THE SERVICES ITSELF. The whole pacing of stage 2 rests on the MSI
    # honouring QWTNG_SERIALSTART; a package built without the WiX patch (a packaging regression, a
    # hand-built MSI, a stale pin) would silently bring the simultaneous start back under a new version
    # number, and the RESULT would read like a paced install. So the MSI is asked, before it runs.
    param([Parameter(Mandatory)][string]$MsiPath)
    $cond = $null
    $why = ''
    try {
        $cond = Get-QwtMsiStartServicesCondition -MsiPath $MsiPath
        if ($null -eq $cond) { $why = 'the InstallExecuteSequence table has no StartServices row' }
        elseif ($cond -notmatch [regex]::Escape($script:MsiSerialStartProperty)) { $why = "its StartServices condition is '$cond', which does not mention $script:MsiSerialStartProperty" }
    } catch {
        # Missing data FAILS: an unreadable database is not evidence that the condition is there.
        $why = "the MSI database could not be read ($($_.Exception.Message))"
    }
    if ($why -eq '') {
        Write-Log "MSI contract: StartServices is conditioned ('$cond') - Windows Installer will leave the services stopped for the serialized start"
        $script:Result.detail.msi_startservices_condition = $cond
        return $true
    }
    $script:Result.detail.msi_startservices_condition = "REFUSED: $why"
    $msg = ("REFUSING to run msiexec: this MSI would start QWT's services inside Windows Installer, all at once - $why. " +
            'The serialized start (docs/ADR-boot.md 1) needs the pinned WiX patched by packaging/patch-installer-serialize-services.ps1 ' +
            '(qwt-full.yml); this package was built without it, or the MSI is not the one this installer ships with.')
    Fail $msg
}

function Assert-NoServiceStartedByMsi {
    # THE CONTRACT, OBSERVED AT THE OTHER END, AND THE ACTOR NAMED FROM EVIDENCE (2026-10-07).
    #
    # Right after msiexec none of the three may be running: this installer stopped any pre-existing instance
    # before msiexec (vchan_prestop / Stop-QwtRuntime, each with the service's recovery DISARMED first) and
    # asked the MSI not to start them. One found running means the pacing this stage promises did not hold.
    #
    # WHAT THIS USED TO SAY, AND WHY IT WAS A DEFECT: the message asserted "the MSI started them itself".
    # Measured on WIN10-reinstall 2026-10-06, that was false - the MSI's own verbose log said "Skipping
    # action: StartServices (condition is false)" and carried no ServiceStart, ServiceControl or ServiceDelete
    # op at all. The actual starter was the SCM, whose recovery actions (armed by the PREVIOUS install) fired
    # on a requested stop that reported an error. A wrong accusation in an error-class flag cost a day of
    # looking at packaging, so the actor is now READ rather than asserted: the MSI's own StartServices outcome
    # from the verbose log it already writes, the service's recovery state, and the SCM's own records
    # (7023/7024 for the error exit, then 7036 for the start) with their times. Where the evidence does not
    # name an actor the flag says so instead of naming one.
    $started = @()
    foreach ($svc in $script:QwtMsiServices) {
        $s = Get-Service -Name $svc -ErrorAction SilentlyContinue
        if ($s -and $s.Status -ne 'Stopped') { $started += "$svc=$($s.Status)" }
    }
    if ($started.Count -gt 0) {
    # WHO. The MSI first: its log is definitive about its own action, and it is already on disk.
    $msiVerdict = 'the MSI log could not be read'
    try {
        if ($script:MsiVerboseLog -and (Test-Path -LiteralPath $script:MsiVerboseLog)) {
            $msiText = Get-Content -LiteralPath $script:MsiVerboseLog -ErrorAction Stop | Out-String
            $skipped = $msiText -match 'Skipping action:\s*StartServices'
            $startOps = [regex]::Matches($msiText, 'Executing op: Service(Control|Start)').Count
            $msiVerdict = if ($skipped -and $startOps -eq 0) { 'the MSI did NOT start them (StartServices skipped on its condition, no service-start op)' }
                          elseif ($startOps -gt 0) { "the MSI ran $startOps service-start op(s) - the condition did not hold" }
                          else { 'the MSI log names no StartServices outcome' }
        }
    } catch { $msiVerdict = "the MSI log could not be read: $($_.Exception.Message)" }
    # Then the SCM's own records for each service found running: the error exit that armed a restart, and the start.
    $scm = @()
    foreach ($entry in $started) {
        $svc = ($entry -split '=')[0]
        $rec = @()
        # The SCM names a service by its DISPLAY name, in the message and as the record's first field. On Win10
        # a 7024 after our own service-specific stop cannot be formatted: the record comes back with a
        # placeholder message and a bare EventLogException beside it, so only that error is tolerated, by type.
        $disp = "$((Get-Service -Name $svc -ErrorAction SilentlyContinue).DisplayName)"
        if (-not $disp) { $disp = $svc }
        try {
            $everr = $null
            $all = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; Id = 7023, 7024, 7031, 7034, 7036; StartTime = (Get-Date).AddMinutes(-15) } -ErrorAction SilentlyContinue -ErrorVariable everr)
            foreach ($x in @($everr)) {
                if ($x.FullyQualifiedErrorId -like 'NoMatchingEventsFound*') { continue }
                if ($all.Count -gt 0 -and $x.Exception.GetType() -eq [System.Diagnostics.Eventing.Reader.EventLogException]) { continue }
                throw $x.Exception
            }
            $ev = $all | Where-Object { "$($_.Message)" -like "*$disp*" -or "$(@($_.Properties)[0].Value)" -eq $disp } | Sort-Object TimeCreated
            foreach ($e in $ev) { $rec += "$($e.Id)@$($e.TimeCreated.ToString('HH:mm:ss'))" }
        } catch { $rec += 'System log unreadable' }
        $recov = 'recovery unknown'
        try {
            $q = (& sc.exe qfailure $svc 2>&1 | Out-String)
            if ($LASTEXITCODE -eq 0) {
                $acts = ([regex]::Matches($q, '(RESTART|RUN PROCESS|REBOOT)\s*--\s*Delay')).Count
                $recov = if ($acts -gt 0) { "recovery ARMED ($acts action(s))" } else { 'recovery not armed' }
            }
        } catch { }
        $scm += "${svc}: $recov; records: $(if ($rec) { $rec -join ',' } else { 'none in the last 15 min' })"
    }
    $actor = if ($msiVerdict -like 'the MSI did NOT*' -and ($scm -join ' ') -match '7023|7024|7031|7034') {
                 'the SCM restarted it on its recovery actions after an error exit'
             } elseif ($msiVerdict -like 'the MSI ran*') { 'the MSI' }
             else { 'NOT NAMED by the evidence here' }
    Write-Log ("after msiexec: " + ($started -join ', ') + " - running although $script:MsiSerialStartProperty=1 was passed, so the " +
               "serialized start did NOT hold on this guest (svc_msi_started). Started by: $actor. Evidence: $msiVerdict; " +
               ($scm -join ' | ')) 'ERROR'
    $script:Result.detail.svc_msi_started = ($started -join ',')
    $script:Result.detail.svc_msi_started_actor = $actor
    $script:Result.detail.svc_msi_started_evidence = ($msiVerdict + '; ' + ($scm -join ' | '))
    } else {
        Write-Log 'after msiexec: none of the QWT services is running - Windows Installer left the start to this installer, as asked'
    }
}

function Wait-QwtServiceReady {
    # A condition wait, not a pause: it returns the instant the probe answers, and the deadline is a
    # failure detector (ready=$false), never a timer anything builds on. The sampling interval is the
    # only sleep in this region.
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][scriptblock]$Probe, [int]$TimeoutSec = 120)
    $t0 = Get-Date
    $n = 0
    while ($true) {
        $n++
        $ok = $false
        try { $ok = [bool](& $Probe) } catch { $ok = $false }
        $el = [math]::Round(((Get-Date) - $t0).TotalSeconds, 1)
        if ($ok) { return [ordered]@{ ready = $true; secs = $el; probes = $n } }
        if ($el -ge $TimeoutSec) { return [ordered]@{ ready = $false; secs = $el; probes = $n } }
        Start-Sleep -Milliseconds 250
    }
}

function Start-QwtServiceObserved {
    # ONE service through the SCM: Start-Service, observe RUNNING (the service's own report, not the cmdlet's
    # return), then observe READY where the readiness table has a probe. Shared by the serialized start after
    # msiexec and by the QrexecAgent release after the device work, so the two observe identically. Never a
    # fixed pause: the only sleep is the probe's sampling interval in Wait-QwtServiceReady. Returns ok (started
    # and observed, or already running) and the note the RESULT narrative records.
    param([Parameter(Mandatory)][string]$Name, [int]$RunningTimeoutSec = 60, [int]$ReadyTimeoutSec = 120, [string]$Tag = 'serial start')
    $s = Get-Service -Name $Name -ErrorAction SilentlyContinue
    if (-not $s) {
        Write-Log "${Tag}: $Name is not registered - the MSI did not install it (feature missing?)" 'ERROR'
        return [ordered]@{ ok = $false; note = 'ABSENT' }
    }
    $t0 = Get-Date
    $note = ''
    if ($s.Status -eq 'Running') {
        $note = 'already-running'
        Write-Log "${Tag}: $Name already running (started earlier in this stage) - observed, not restarted"
    } else {
        Write-Log "${Tag}: starting $Name (status was $($s.Status))"
        if ($Name -eq 'QrexecAgent') { New-QrexecHelloBootKey -Site $Tag }
        try {
            Start-Service -Name $Name -ErrorAction Stop
        } catch {
            Write-Log "${Tag}: $Name did not start - $($_.Exception.Message)" 'ERROR'
            return [ordered]@{ ok = $false; note = "FAILED: $($_.Exception.Message)" }
        }
        # OBSERVE RUNNING through the SCM - the service's own report, not the cmdlet's return.
        $running = $false
        try { (Get-Service -Name $Name -ErrorAction Stop).WaitForStatus('Running', [TimeSpan]::FromSeconds($RunningTimeoutSec)); $running = $true } catch { $running = $false }
        $elRun = [math]::Round(((Get-Date) - $t0).TotalSeconds, 1)
        if (-not $running) {
            $st = (Get-Service -Name $Name -ErrorAction SilentlyContinue).Status
            Write-Log "${Tag}: $Name did not reach RUNNING within $RunningTimeoutSec s (status $st)" 'ERROR'
            return [ordered]@{ ok = $false; note = "TIMEOUT: not RUNNING after ${elRun}s (status $st)" }
        }
        $note = "started running=${elRun}s"
        Write-Log "${Tag}: $Name RUNNING after ${elRun}s"
    }
    if ($script:QwtServiceReadiness.ContainsKey($Name)) {
        $rd = $script:QwtServiceReadiness[$Name]
        $w = Wait-QwtServiceReady -Name $Name -Probe $rd.probe -TimeoutSec $ReadyTimeoutSec
        if ($w.ready) {
            $note += " ready=$($w.secs)s"
            Write-Log "${Tag}: $Name ready after $($w.secs)s ($($rd.what); $($w.probes) probe(s))"
        } else {
            Write-Log "${Tag}: $Name is RUNNING but not ready after $($w.secs)s - $($rd.what) never held; the next service is not started on top of it" 'ERROR'
            return [ordered]@{ ok = $false; note = "$note ready=TIMEOUT $($w.secs)s" }
        }
    }
    return [ordered]@{ ok = $true; note = $note }
}

function Start-QwtServicesSerially {
    # See the region header. -AfterRetry: the ADDLOCAL-only retry path calls this a second time; its
    # record goes to svc_serial_start_after_retry so the first call's survives.
    param([switch]$AfterRetry, [int]$RunningTimeoutSec = 60, [int]$ReadyTimeoutSec = 120)
    $narr = [ordered]@{}
    $failedSvc = ''
    $tAll = Get-Date
    foreach ($svc in $script:QwtMsiServices) {
        if ($svc -eq $script:GuiWatchdogSvc) {
            # HELD, not started - see the header. Recorded as held; the quiesce block reads the flag.
            $script:GuiWatchdogHeld = $true
            $narr[$svc] = 'held-for-quiesce'
            Write-Log "serial start: $svc HELD - not started; the stage quiesces the GUI agent next, and the qube's next start brings it up"
            continue
        }
        if ($failedSvc -ne '') {
            $narr[$svc] = "not-attempted ($failedSvc failed)"
            Write-Log "serial start: $svc NOT attempted - $failedSvc, which it depends on, failed" 'ERROR'
            continue
        }
        $s = Get-Service -Name $svc -ErrorAction SilentlyContinue
        if ($svc -eq 'QrexecAgent' -and $s -and $s.Status -ne 'Running') {
            # HELD until the stage's device work is done (docs/ADR-boot.md 2) - see the header. Start-HeldQrexecAgent starts it
            # at the QREXEC-RELEASE site and on every exit path that does not power off. The hold's clock starts at the FIRST hold
            # (the ADDLOCAL-only retry holds it a second time). One already running is observed below like any other.
            if (-not $script:QrexecAgentHeld) { $script:QrexecAgentHeldAt = Get-Date }; $script:QrexecAgentHeld = $true; $narr[$svc] = 'held-for-device-work'
            Write-Log "serial start: $svc HELD - not started; the device work of this stage runs with no qrexec service open, then Start-HeldQrexecAgent starts it (a power-off leaves it to the next boot's auto-start)"
            continue
        }
        $r = Start-QwtServiceObserved -Name $svc -RunningTimeoutSec $RunningTimeoutSec -ReadyTimeoutSec $ReadyTimeoutSec
        $narr[$svc] = $r.note
        if (-not $r.ok) { $failedSvc = $svc }
    }
    $total = [math]::Round(((Get-Date) - $tAll).TotalSeconds, 1)
    $record = (($narr.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join '; ')
    if ($AfterRetry) {
        $script:Result.detail.svc_serial_start_after_retry = $record
        $script:Result.detail.svc_serial_start_after_retry_secs = $total
    } else {
        $script:Result.detail.svc_serial_start = $record
        $script:Result.detail.svc_serial_start_secs = $total
    }
    if ($failedSvc -ne '') { $script:Result.detail.svc_serial_start_failed = $true }
    Write-Log "serial start done in ${total}s: $record"
}

function Start-HeldQrexecAgent {
    # THE RELEASE OF THE HOLD (docs/ADR-boot.md 2). Called at the QREXEC-RELEASE site once the stage's device work is done,
    # and by every exit path after msiexec that does not power off - Fail, the main catch, a refused power-off - so no such
    # path leaves the guest running with no qrexec service - except a qwt-ng create stage 2 whose stick report cannot power
    # off: that boot runs on the emulated disk, so it stays held there (docs/ADR-boot.md 2 rule 5a). Idempotent and site-stamped: the first caller starts the service,
    # observed RUNNING exactly as the serialized start observes (Start-QwtServiceObserved), and the RESULT records which site
    # did it and how long the hold lasted (svc_qrexec_start, svc_qrexec_held_secs); later callers find it released. Nothing
    # held = nothing to do: an agent the MSI had started, one not attempted after a QdbDaemon failure, a path before msiexec -
    # those states are already in svc_serial_start / svc_msi_started.
    param([Parameter(Mandatory)][string]$Site, [int]$RunningTimeoutSec = 60)
    if (-not $script:QrexecAgentHeld -or $script:QrexecAgentReleased) { return $false }
    $script:QrexecAgentReleased = $true
    $held = [math]::Round(((Get-Date) - $script:QrexecAgentHeldAt).TotalSeconds, 1)
    Write-Log "qrexec release ($Site): starting QrexecAgent now - held ${held}s since the serialized start, through the stage's device work"
    $r = Start-QwtServiceObserved -Name 'QrexecAgent' -RunningTimeoutSec $RunningTimeoutSec -Tag "qrexec release ($Site)"
    $script:Result.detail.svc_qrexec_start = "${Site}: $($r.note)"
    $script:Result.detail.svc_qrexec_held_secs = $held
    if (-not $r.ok) {
        $script:Result.detail.svc_qrexec_start_failed = $true
        Write-Log "qrexec release ($Site): QrexecAgent did NOT start ($($r.note)) - this guest has NO qrexec until it is rebooted (svc_qrexec_start_failed)" 'ERROR'
    }
    return [bool]$r.ok
}

function Skip-HeldQrexecAgentForPowerOff {
    # THE RELEASE SITE LEAVES THE HOLD IN PLACE ON -Auto -RebootAtEnd (docs/ADR-boot.md 2): the stage still deploys the updater
    # agent and grades itself, and none of that needs dom0 to reach the guest. The service starts only right before the
    # power-off, for the gui-only advertise (Start-QrexecAgentForGuiOnlyAdvertise), which overwrites this record. NOT marked
    # released, so that start - or Fail, the main catch - still finds it held.
    if (-not $script:QrexecAgentHeld -or $script:QrexecAgentReleased) { return }
    $held = [math]::Round(((Get-Date) - $script:QrexecAgentHeldAt).TotalSeconds, 1)
    Write-Log "QrexecAgent still held at the release site (-Auto -RebootAtEnd, or a qwt-ng create): it starts right before the power-off, for the gui-only advertise (held ${held}s)"
    $script:Result.detail.svc_qrexec_start = "held-past-release: starts right before the power-off (held ${held}s)"
    $script:Result.detail.svc_qrexec_held_secs = $held
}

function Start-QrexecAgentForGuiOnlyAdvertise {
    # GUI ONLY, RIGHT BEFORE THE -Auto -RebootAtEnd POWER-OFF (docs/ADR-boot.md 2 rule 5, WIN11CLEANSHUTDOWNSPIN). Left unstarted,
    # dom0 has neither 'gui' nor 'gui-emulated' at the next spawn, so the next boot - our gui-agent's first - also gets a
    # stub-domain viewer, killed the moment our agent's vchan opens (qvm_start_daemon.py:783-789, :748-754); a stub QEMU display
    # write on that closed vchan ends the device model, and with it USB and ACPI power-off. So: a VOLATILE marker (gone at
    # shutdown, so the next boot advertises in full), then the held QrexecAgent, whose advertise-tools sees the marker and tells
    # dom0 gui=1 / gui-emulated=0 and NOT qrexec - qrexec=1 would fire dom0's template-postinstall into a guest that is about to
    # power off. No call INTO the guest can land meanwhile: dom0 has no qrexec feature for it, so its calls fail at once instead
    # of queueing (qrexec-daemon opens its socket only at the agent's hello; measured on the rig as 30-33 s poll spacing in
    # three clean primes, not the 65 s a queued 45 s probe would give). The guest cannot see dom0 APPLY the request; it
    # sees advertise-tools hand it to the local agent (Result 0). Whether dom0 holds it is read dom0-side before the next start.
    # CLEAN INSTALLS ONLY. After an earlier QWT, dom0 already holds 'gui' from that QWT's boots and ignores the request, and it
    # may hold 'qrexec' - then calls DO queue and would land at this start, seconds before the power-off. There the old rule
    # stands: held to the next boot.
    param([int]$ResultTimeoutSec = 120)
    if (-not $script:QrexecAgentHeld -or $script:QrexecAgentReleased) { return }
    if (-not $script:CleanQwtInstall) {
        $script:Result.detail.gui_only_advertise = 'skipped: QWT was installed before this run - dom0 was told gui by its earlier boots; QrexecAgent stays held to the next boot'
        Write-Log 'gui-only advertise skipped: QWT was installed before this run, so dom0 already holds gui from its earlier boots - QrexecAgent stays held, the auto-start service comes up on the next boot'
        return
    }
    $sub = 'SOFTWARE\Invisible Things Lab\Qubes Tools\AdvertiseGuiOnly'
    $key = $null; $why = 'CreateSubKey returned no key'
    try {
        # Registry64: advertise-tools is x64 and opens the native view (KEY_WOW64_64KEY), as qwt-notify-error.ps1's boot key.
        $hklm = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
        # Deleted first: CreateSubKey returns an EXISTING key as it is, and a non-volatile one would make every later boot gui-only.
        $hklm.DeleteSubKeyTree($sub, $false)
        $key = $hklm.CreateSubKey($sub, [Microsoft.Win32.RegistryKeyPermissionCheck]::ReadWriteSubTree, [Microsoft.Win32.RegistryOptions]::Volatile)
    } catch { $key = $null; $why = $_.Exception.Message }
    if ($null -eq $key) {
        $script:Result.detail.gui_only_advertise = "marker-failed: $why"
        $script:Result.detail.gui_only_advertise_failed = $true
        Write-Log "gui-only advertise: the volatile marker could not be created ($why) - QrexecAgent stays held, dom0 is not told gui=1, and the next boot gets a stub-domain viewer" 'ERROR'
        return
    }
    $t0 = Get-Date
    if (-not (Start-HeldQrexecAgent -Site 'gui-only-before-power-off')) {
        $script:Result.detail.gui_only_advertise = 'not-attempted: QrexecAgent did not start'
        $script:Result.detail.gui_only_advertise_failed = $true
        Write-Log 'gui-only advertise: QrexecAgent did not start, so dom0 is not told gui=1 - the next boot gets a stub-domain viewer' 'ERROR'
        return
    }
    $rc = $null
    while ($null -eq $rc -and ((Get-Date) - $t0).TotalSeconds -lt $ResultTimeoutSec) {
        Start-Sleep -Milliseconds 250
        try { $rc = $key.GetValue('Result', $null) } catch { $rc = $null }
    }
    $secs = [math]::Round(((Get-Date) - $t0).TotalSeconds, 1)
    if ($null -eq $rc) {
        # The marker STAYS: advertise-tools may still read it, and without it it would advertise qrexec into this boot.
        $script:Result.detail.gui_only_advertise = "TIMEOUT: advertise-tools recorded no result in ${secs}s"
        $script:Result.detail.gui_only_advertise_failed = $true
        Write-Log "gui-only advertise: no result from advertise-tools within ${secs}s - dom0 may not hold gui=1, and the next boot would then get a stub-domain viewer" 'ERROR'
        return
    }
    try { $hklm.DeleteSubKeyTree($sub, $false) } catch { }   # read: a later advertise in this boot (a refused power-off) is a full one
    if ([int]$rc -eq 0) {
        $script:Result.detail.gui_only_advertise = "handed-to-agent rc=0 in ${secs}s"
        Write-Log "gui-only advertise: qubes.NotifyTools handed to the agent in ${secs}s (gui=1 gui-emulated=0, no qrexec) - the next boot starts with no stub-domain viewer"
    } else {
        $script:Result.detail.gui_only_advertise = "FAILED rc=$rc in ${secs}s"
        $script:Result.detail.gui_only_advertise_failed = $true
        Write-Log "gui-only advertise FAILED (advertise-tools rc=$rc, see its log) - dom0 is not told gui=1, the next boot gets a stub-domain viewer" 'ERROR'
    }
}
# ---- SVC-SERIAL-START-END

# ---- DEATH-REPORTER-BEGIN  (tools/tests/death-reporter-xpath-selftest.py extracts this region by marker)
# OUR EVENT LOG SOURCE (docs/ADR-supervision.md 2). The supervisors - the QubesGuiWatchdog service for
# gui-agent.exe, the agent for its de-slice broker, notification bridge and ETW proxy - write ONE
# Application-log event under it when a child exits without being asked to (agent include/deathevent.h,
# ids 4001-4004: the one death Windows cannot record by itself). The message file is the .NET
# Framework's EventLogMessages.dll: every message id in it renders as "%1", so the first insertion
# string IS the text and no message DLL of ours is needed. Chosen over eventcreate.exe's message table
# (ids 1-1000 only) because it covers every id and is an OS component on every Windows 10/11 - the same
# Framework64\v4.0.30319 directory whose csc.exe the updater and the PV NIC applier already compile with -
# and it is what New-EventLog / EventLog.CreateEventSource register, i.e. what the QubesPvNic and
# QubesNetSetup sources in pvnic-selfprime.ps1 use today. Written with reg.exe like the gui-agent
# defaults (idempotent under /f; New-EventLog throws on an existing source). TypesSupported=7 =
# error|warning|information.
function Register-QwtEventSource {
    $key = 'HKLM\SYSTEM\CurrentControlSet\Services\EventLog\Application\Qubes Windows Tools'
    $dll = $script:QwtEventMessageDll
    try {
        $dllPath = [Environment]::ExpandEnvironmentVariables($dll)
        if (-not (Test-Path -LiteralPath $dllPath)) {
            Write-Log "event source NOT registered: message file $dllPath is absent (the .NET Framework 4 is an OS component on Windows 10/11; this image is not one we support)" 'WARN'
            $script:Result.detail.event_source = "failed: message file absent ($dllPath)"
            return
        }
        & reg.exe add $key /v EventMessageFile /t REG_EXPAND_SZ /d $dll /f | Out-Null
        $rc1 = $LASTEXITCODE
        & reg.exe add $key /v TypesSupported /t REG_DWORD /d 7 /f | Out-Null
        $rc2 = $LASTEXITCODE
        if ($rc1 -eq 0 -and $rc2 -eq 0) {
            Write-Log "event source 'Qubes Windows Tools' registered in the Application log (message file $dll)"
            $script:Result.detail.event_source = 'registered'
        } else {
            Write-Log "could not register the event source 'Qubes Windows Tools': reg add EventMessageFile=$rc1 TypesSupported=$rc2 - the supervisors' death events will show as 'description not found' (non-fatal)" 'WARN'
            $script:Result.detail.event_source = "failed: reg add rc=$rc1/$rc2"
        }
    } catch {
        Write-Log "could not register the event source 'Qubes Windows Tools': $($_.Exception.Message) (non-fatal)" 'WARN'
        $script:Result.detail.event_source = "error: $($_.Exception.Message)"
    }
}

# ONE EVENT-TRIGGERED REPORTER (docs/ADR-supervision.md 3): a SYSTEM task whose trigger is an XPath
# subscription over the system's own records of a death of ours, and whose action is the shipped
# qwt-report-death.ps1 - it reads the event back by (channel, record id), decides whether it is a NEW
# death or another record of one already counted this boot, and sends the ACTION notification through
# the error-notify route (qwt-notify-error.ps1: gate, redaction, the per-boot cap of 8). Only the
# record's CHANNEL and EventRecordID travel on the command line (Task Scheduler ValueQueries), never
# event text: a faulting application's name is attacker-shaped data and must not land in an argument
# string. Queue, not IgnoreNew: a second death while the first is being reported must not be dropped.
#
# The subscription, as data - tools/tests/death-reporter-xpath-selftest.py evaluates every Select below
# against sample events (ours and not ours, each id), so keep each Select on ONE line:
#   Application  1000 (Application Error) and 1001 (Windows Error Reporting) whose faulting application
#                is one of OUR executables - "Data='x'" matches any insertion string, which is the only
#                positional form the Event Log XPath subset guarantees for classic events; .NET Runtime
#                1026 unfiltered (its one Data field is free text and that subset has no contains(); the
#                script filters it); ids 4001-4004 of our own source - the explicit set, not the provider
#                alone: 4011-4014 (the same children ended by the system with their session, deathevent.h)
#                are recorded there and are not deaths, and a provider-only Select launched this task for
#                them, during the shutdown that wrote them, where Task Scheduler refuses the launch (203,
#                ERROR_SHUTDOWN_IN_PROGRESS) - one Error record per shutdown (measured 2026-10-10, win10-acc);
#                and, in a Select of their own, 4021 and 4022 of our source (winutils log.h): the first full
#                qrexec connection table in a boot and the first client a pipe server drops for want of
#                memory or a thread - not deaths, two ACTION notices (docs/ADR-qrexec.md 3, points 1 and 2)
#   System       7031/7034/7023/7024 (Service Control Manager) for OUR four services, by DISPLAY name,
#                which is what param1 carries (English only: Package.en-us.wxl is the MSI's one locale)
#   TaskScheduler/Operational  201 with a non-zero ResultCode other than 2147943691, and 203, for OUR
#                tasks - never for the reporter itself, so a failing reporter cannot trigger itself.
#                2147943691 (0x8007050B) is what an instance of OUR OWN task leaves when the shutdown reaps
#                it: each of the four 2026-10-08/10 shutdown refusals of this task followed such a 201 of
#                \QubesPvNic or \QubesPvNicRearm by 43-781 ms. The reporter ignores that record on its own
#                (QwtShutdownResultCodes); 267014 (ended on request) never launched it either.
#                THIS EXCLUSION NOW SILENCES A REAL HANG, and the sentence that said otherwise is deleted.
#                It read: "the boot catch-up pass still reads every record ... an instance ended with that
#                result OUTSIDE a shutdown is reported by the catch-up pass at the next boot rather than at
#                once." True when 0262ce2a wrote it (2026-10-10), false six days later: Invoke-QwtDeathCatchUp
#                stops at the BOOT BOUNDARY (owner 2026-10-16 - reading the previous boot's backlog is
#                "misleading and overreaching"), so no record from a boot that is over is ever judged, and a
#                hang killed mid-boot is written long after the catch-up has run. The same correction was
#                applied to the sibling 203 comment in qwt-report-death.ps1 ("IT NO LONGER CLAIMS THE
#                CATCH-UP COVERS IT") and missed here.
#                WHAT IT COSTS: MEASURED on win11-acc 2026-10-30, three arms to completion, an
#                ExecutionTimeLimit kill of our scan leaves EXACTLY what the shutdown reap leaves - 201 with
#                ResultCode 2147943691, LastTaskResult 267014 - so this Select cannot tell them apart and
#                eats both. The genuine hang is reported NOWHERE. The arms differ only in a SEPARATE record
#                (329 for the time limit; 330+111 for the reap), which one Select over one record cannot see.
#                FIXED BY SUBSCRIBING TO 329 BELOW, not by letting 2147943691 back through - that would
#                restore the refused-launch 203 per shutdown this exclusion exists to remove, and
#                mgmt/harness/log-sweep-collect.ps1 collects it (Ids 201/203/329, $OurTaskRx matches
#                QwtDeathReporter). 329's EventData is TaskName + TaskInstanceId and no ResultCode, read off
#                the provider manifest on win11r 26300 (Get-WinEvent -ListProvider
#                Microsoft-Windows-TaskScheduler), so the Select can scope to OUR tasks exactly as 203 does.
#                MEASURED ON A REAL KILL, win11r-thold 2026-10-31 (live329-20261031-124147Z): 329 raised with
#                EventData [TaskName, TaskInstanceId] only, selected by this shape at +76 s, 330=0 and 111=0,
#                its paired 201 carrying 2147943691 / LastTaskResult 267014 - and the whole subscription,
#                third Select and all, registered rc=0.
#                AND THE PAIR IS DEDUPLICATED, or one hang would be two deaths: the reporter ignores a 201
#                carrying this code when a 329 exists for the SAME TaskInstanceId (GUARD:timeoutdup). This
#                Select never sees that 201, but the boot catch-up replays every record it finds.
#                The string form '2147943691', not a numeric literal: the same shape as the TaskName
#                comparison, which the four refusals prove this evaluator matches.
# Microsoft-Windows-TaskScheduler/Operational is DISABLED by default on client Windows (Task Scheduler's
# "Enable All Tasks History"); it is enabled here, or 201/203/329 would never be written at all.
function Register-QwtDeathReporter {
    param([Parameter(Mandatory)][string]$Root)
    $reporterTask = 'QwtDeathReporter'
    $catchUpTask = 'QwtDeathCatchUp'
    $sched = $null
    $quiesced = @()   # our tasks that 2b disabled; the finally reads each one's state back
    try {
        # 1. the reporter and the route helper it dot-sources, in bin: the setup payload does not survive.
        #    Checked here; copied at 2b, once nothing of ours is running them.
        New-Item -ItemType Directory -Force -Path $script:DefaultBinDir | Out-Null
        foreach ($f in 'qwt-report-death.ps1', 'qwt-notify-error.ps1') {
            if (-not (Test-Path -LiteralPath (Join-Path $Root $f))) { throw "$f is not in the payload" }
        }
        # ...and the PowerShell log sink the scripts of ours in bin dot-source (docs/ADR-logging.md): the PV NIC
        # payload and the reboot-cause recorder. Their own installers place it before they write those scripts.
        # The reporter resolves its log directory through it (Get-QwtLogDir); its absence - or a copy that throws,
        # under this script's Stop - is said here and does not fail the reporter's registration (the enclosing catch
        # would leave the whole route unregistered): the reporter then keeps no log file and says so for each line on
        # stderr and in the Application log, event 4031 of 'Qubes Windows Tools' (the source Register-QwtEventSource makes).
        $sinkSrc = Join-Path $Root 'log.ps1'
        if (Test-Path -LiteralPath $sinkSrc) {
            try { Copy-Item -LiteralPath $sinkSrc -Destination (Join-Path $script:DefaultBinDir 'log.ps1') -Force }
            catch { Write-Log "log.ps1 could not be copied into bin ($($_.Exception.Message)) - bin gets no log sink from the death reporter step" 'WARN' }
        }
        else { Write-Log 'log.ps1 is not in the payload - bin gets no log sink from the death reporter step' 'WARN' }
        $reporter = Join-Path $script:DefaultBinDir 'qwt-report-death.ps1'

        # 2. the channel 201/203 are written to
        $global:LASTEXITCODE = $null
        & wevtutil.exe set-log Microsoft-Windows-TaskScheduler/Operational /enabled:true 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "wevtutil could not enable Microsoft-Windows-TaskScheduler/Operational (rc '$LASTEXITCODE')" }

        # 2b. NOTHING OF OURS MAY BE RUNNING THE SCRIPT WHILE IT IS REPLACED. MEASURED 2026-11-11, acceptance of
        #     build-4.3.41.1266, cell win11-reinstall: the copy of qwt-report-death.ps1 failed at 15:08:17 "being used
        #     by another process", and this boot's \QwtDeathCatchUp pass (BootTrigger, PT90S) completed at
        #     15:08:20.611 with no other task of ours in between - its powershell was opening the script as the copy
        #     wrote it. Nothing was registered (death_reporter=failed), so from that install on a death of ours
        #     reached the guest log only, never dom0. Any install within minutes of a boot can meet that pass, and
        #     any death of ours can start \QwtDeathReporter on the same script.
        #     The shape UPDTASKPRESTOP handles for the update tasks - our installer, our tasks - with one difference:
        #     these are DISABLED and waited for, never /end-ed. An instance of the reporter may be telling dom0
        #     about a real death, and ending it would drop that notice with nothing in this boot to send it again;
        #     a run lasts seconds. /disable keeps a new one from starting (an event, or a boot pass whose delay has
        #     not run out); the Task Scheduler's own NUMERIC state - never schtasks' localised prose, the
        #     run-in-session.ps1 lesson - says when the running one is done. TASK_STATE_DISABLED (1) is "disabled,
        #     and no instances of the task are queued or running": the one state the copy may follow. Not reached
        #     in 60 s is a failed registration, said as one - never a copy tried anyway, never a retry.
        $sched = New-Object -ComObject Schedule.Service
        $sched.Connect()
        foreach ($t in @($reporterTask, $catchUpTask)) {
            try { $tk = $sched.GetFolder('\').GetTask($t) }
            catch {
                $ex = $_.Exception; if ($ex.InnerException) { $ex = $ex.InnerException }
                # 0x80070002 is the one answer that means "not registered": a clean install has neither task yet
                if ($ex.HResult -eq -2147024894) { Write-Log "death reporter: $t is not registered yet - nothing of it can be running"; continue }
                throw "the Task Scheduler could not read $t ($($ex.Message)) - its script cannot be replaced safely"
            }
            $prevEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
            try { $global:LASTEXITCODE = $null; $null = & schtasks.exe /change /tn $t /disable 2>&1; $rcDis = $LASTEXITCODE }
            finally { $ErrorActionPreference = $prevEap }
            if ($rcDis -ne 0) { throw "schtasks /change /tn $t /disable rc '$rcDis' - its script cannot be replaced safely" }
            $quiesced += $t
            $t0 = Get-Date
            while ($tk.State -ne 1 -and ((Get-Date) - $t0).TotalSeconds -lt 60) { Start-Sleep -Milliseconds 250 }
            $el = [math]::Round(((Get-Date) - $t0).TotalSeconds, 1)
            if ($tk.State -ne 1) { throw "$t still has an instance running or queued ${el}s after /disable (task state $($tk.State)) - its script cannot be replaced" }
            Write-Log "death reporter: $t disabled; no instance running or queued after ${el}s"
        }
        foreach ($f in 'qwt-report-death.ps1', 'qwt-notify-error.ps1') {
            Copy-Item -LiteralPath (Join-Path $Root $f) -Destination (Join-Path $script:DefaultBinDir $f) -Force
        }

        # 3. the subscription. The executables are what packaging/make-setup.ps1 ships into bin (the
        #    MSI's own, the user-session helpers, the fork qrexec binaries) plus the two compiled on the
        #    guest (qubes-updates-relay.exe, qwtng-netsetup.exe). cat.exe (the posix shim) is left out:
        #    a generic name would attribute a foreign crash to us. qwt-report-death.ps1 carries the same
        #    list as its component table; the xpath selftest holds the two together.
        $ourExes = @('gui-agent.exe', 'gui-watchdog.exe', 'qubesdb-daemon.exe', 'qubesdb-cmd.exe', 'qrexec-agent.exe',
                     'qrexec-client-vm.exe', 'qrexec-wrapper.exe', 'network-setup.exe', 'advertise-tools.exe',
                     'clipboard-copy.exe', 'clipboard-paste.exe', 'file-receiver.exe', 'file-sender.exe',
                     'get-image-rgba.exe', 'open-in-vm.exe', 'open-url.exe', 'set-gui-mode.exe', 'vm-file-editor.exe',
                     'wait-for-logon.exe', 'relocate-dir.exe', 'autologon.exe',
                     'wgcbroker.exe', 'notifhost.exe', 'etwproxy.exe', 'bind-dirs.exe', 'qubesdb-read.exe',
                     'qubes-updates-relay.exe', 'qwtng-netsetup.exe')
        $ourServices = @('QubesDB daemon', 'Qubes RPC agent', 'Qubes GUI agent watchdog', 'Qubes PV NIC address applier')
        $ourTasks = @('\Qubes-WgcBroker', '\Qubes-NotifBridge', '\QubesPvNic', '\QubesPvNicRearm', '\QubesNetworkReapply',
                      '\QubesQuietDesktopGuard', '\QubesAutologonGuard', '\QubesWindowsUpdateScan', '\QubesWindowsUpdateRun',
                      '\QubesWindowsUpdateDownload', '\QwtImprovedSetup', '\QubesUpdatesRelay', '\QubesWindowsUpdateHint',
                      '\QubesAppVmIdentity')
        # Neither the reporter NOR its catch-up is in that list: a reporter that fails must not trigger itself, and the
        # catch-up's own 201/203 would do exactly that through the other task (2026-10-07).
        # TASK SCHEDULER REJECTS A SELECT WHOSE OR-LIST IS TOO LONG: "ERROR: The specified query is invalid." Measured 2026-10-04 on
        # win11-acc (schtasks /create, this XML shape): one EventData list of 22 executables registers, 24 does not - and the single
        # list of all 28 failed this registration on every install of the rz39 gate (death_reporter=failed). So the executables are
        # split into two lists, each well inside the limit, and every crash id gets one Select per list. The xpath selftest holds each
        # Select to at most 16 terms (knob onelist puts the single list back and must fail).
        $exeHalf = [int][math]::Ceiling($ourExes.Count / 2)
        $exeOrA = ($ourExes[0..($exeHalf - 1)] | ForEach-Object { "Data='$_'" }) -join ' or '
        $exeOrB = ($ourExes[$exeHalf..($ourExes.Count - 1)] | ForEach-Object { "Data='$_'" }) -join ' or '
        $svcOr  = ($ourServices | ForEach-Object { "Data[@Name='param1']='$_'" }) -join ' or '
        $taskOr = ($ourTasks | ForEach-Object { "Data[@Name='TaskName']='$_'" }) -join ' or '
        $tsPath = 'Microsoft-Windows-TaskScheduler/Operational'
        $sub = @(
            '<QueryList>',
            '<Query Id="0" Path="Application">',
            "<Select Path=`"Application`">*[System[Provider[@Name='Application Error'] and EventID=1000] and EventData[$exeOrA]]</Select>",
            "<Select Path=`"Application`">*[System[Provider[@Name='Application Error'] and EventID=1000] and EventData[$exeOrB]]</Select>",
            "<Select Path=`"Application`">*[System[Provider[@Name='Windows Error Reporting'] and EventID=1001] and EventData[$exeOrA]]</Select>",
            "<Select Path=`"Application`">*[System[Provider[@Name='Windows Error Reporting'] and EventID=1001] and EventData[$exeOrB]]</Select>",
            "<Select Path=`"Application`">*[System[Provider[@Name='.NET Runtime'] and EventID=1026]]</Select>",
            "<Select Path=`"Application`">*[System[Provider[@Name='Qubes Windows Tools'] and (EventID=4001 or EventID=4002 or EventID=4003 or EventID=4004)]]</Select>",
            "<Select Path=`"Application`">*[System[Provider[@Name='Qubes Windows Tools'] and (EventID=4021 or EventID=4022)]]</Select>",
            '</Query>',
            '<Query Id="1" Path="System">',
            "<Select Path=`"System`">*[System[Provider[@Name='Service Control Manager'] and (EventID=7031 or EventID=7034 or EventID=7023 or EventID=7024)] and EventData[$svcOr]]</Select>",
            '</Query>',
            "<Query Id=`"2`" Path=`"$tsPath`">",
            "<Select Path=`"$tsPath`">*[System[Provider[@Name='Microsoft-Windows-TaskScheduler'] and EventID=201] and EventData[Data[@Name='ResultCode']!=0 and Data[@Name='ResultCode']!='2147943691' and ($taskOr)]]</Select>",
            "<Select Path=`"$tsPath`">*[System[Provider[@Name='Microsoft-Windows-TaskScheduler'] and EventID=203] and EventData[$taskOr]]</Select>",
            # 329 - "terminated ... due to exceeding the time allocated for execution". The ONE record that
            # separates a genuine hang of ours from the shutdown reap, which the 201 above cannot (both leave
            # ResultCode 2147943691). Scoping by TaskName is possible because 329's EventData IS TaskName +
            # TaskInstanceId, read off the provider's own manifest on win11r 26300 rather than assumed, so this
            # cannot fire for a foreign task. No ResultCode term: the record has none, and needs none - the event
            # is itself the statement of cause. The reap raises 330+111 and no 329, so this adds no shutdown-time
            # launch and the refused-launch 203 that 0262ce2a removed stays removed.
            "<Select Path=`"$tsPath`">*[System[Provider[@Name='Microsoft-Windows-TaskScheduler'] and EventID=329] and EventData[$taskOr]]</Select>",
            '</Query>',
            '</QueryList>'
        ) -join ''
        $arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $reporter + '" -Channel "$(Channel)" -RecordId $(RecordId)'
        $xml = (Get-Content -LiteralPath (Join-Path $PSScriptRoot 'Install-QwtImproved.death-reporter.xml') -Raw).TrimEnd("`r","`n").Replace('@@SUBSCRIPTION@@', "$([Security.SecurityElement]::Escape($sub))").Replace('@@ARGUMENTS@@', "$([Security.SecurityElement]::Escape($arguments))")
        $f = Join-Path $env:TEMP 'qwt-death-reporter.xml'
        [IO.File]::WriteAllText($f, $xml, [Text.Encoding]::Unicode)
        # Cleared first: a swallowed stderr throw leaves the PREVIOUS native command's exit code in
        # $LASTEXITCODE (the schtasks lesson in Clear-BootResume); $null reads as failure below.
        $global:LASTEXITCODE = $null
        try { $out = & schtasks.exe /create /tn $reporterTask /xml "$f" /f 2>&1 } catch { $out = "$_" }
        $rc = $LASTEXITCODE
        Remove-Item $f -ErrorAction SilentlyContinue
        if ($rc -ne 0) { throw "schtasks /create rc '$rc': $(($out -join ' ').Trim())" }
        $global:LASTEXITCODE = $null
        try { & schtasks.exe /query /tn $reporterTask *>&1 | Out-Null } catch { }
        if ($LASTEXITCODE -ne 0) { throw "schtasks /create reported success but '$reporterTask' does not exist (query rc '$LASTEXITCODE')" }
        Write-Log "death reporter registered: task $reporterTask (event-triggered, SYSTEM, queued) -> $reporter; $($ourExes.Count) executables, $($ourServices.Count) services, $($ourTasks.Count) tasks subscribed"

        # THE CATCH-UP PASS, AS A SECOND TRIGGER FOR THE SAME REPORTER (2026-10-07). Task Scheduler refuses to launch an
        # action while the system is going down (measured on the lifecycle retest: Error Value 2147943515 =
        # ERROR_SHUTDOWN_IN_PROGRESS, once per shutdown on \QwtDeathReporter), so a death DURING a shutdown is recorded
        # by Windows, logged by its supervisor, and its dom0 notification silently dropped. It cannot be fixed by making
        # the trigger survive - it is fixed by coming back for it at the next boot.
        #
        # A SEPARATE TASK, not a second trigger on the reporter's own: Task Scheduler substitutes ValueQueries only for
        # an event trigger, so a BootTrigger on that task would run its action with the literal text "$(Channel)". Still
        # ONE reporter and one route (ADR-supervision 3) - one script, one notification path, a second way in.
        $cuArgs ='-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $reporter + '" -CatchUp'
        $cuXml = (Get-Content -LiteralPath (Join-Path $PSScriptRoot 'Install-QwtImproved.death-catchup.xml') -Raw).TrimEnd("`r","`n").Replace('@@ARGUMENTS@@', "$([Security.SecurityElement]::Escape($cuArgs))")
        $cuF = Join-Path $env:TEMP 'qwt-death-catchup.xml'
        [IO.File]::WriteAllText($cuF, $cuXml, [Text.Encoding]::Unicode)
        $global:LASTEXITCODE = $null
        try { $cuOut = & schtasks.exe /create /tn $catchUpTask /xml "$cuF" /f 2>&1 } catch { $cuOut = "$_" }
        if ($LASTEXITCODE -ne 0) {
            Write-Log "could not register $catchUpTask (rc '$LASTEXITCODE'): $cuOut - a death during a shutdown would go unreported" 'ERROR'
            $script:Result.detail.death_catchup = "failed: rc=$LASTEXITCODE"
        } else {
            Write-Log "death catch-up registered: task $catchUpTask (boot, SYSTEM, PT90S) -> $reporter -CatchUp"
            $script:Result.detail.death_catchup = 'registered'
        }
        Remove-Item -LiteralPath $cuF -Force -ErrorAction SilentlyContinue
        $script:Result.detail.death_reporter = 'registered'
    } catch {
        Write-Log "death reporter NOT registered: $($_.Exception.Message) - a death of our components stays in the guest logs only, nothing reaches dom0 (non-fatal)" 'WARN'
        $script:Result.detail.death_reporter = "failed: $($_.Exception.Message)"
    } finally {
        # NEVER LEAVE THE REPORTER SWITCHED OFF. Read back from the Task Scheduler, not from this function's own
        # bookkeeping: every task 2b disabled must be enabled now - by its /create /f above, or, where that did not
        # happen (a failed copy, a failed registration), on its previous definition.
        foreach ($t in $quiesced) {
            $on = $false
            try { $on = [bool]$sched.GetFolder('\').GetTask($t).Enabled } catch { $on = $false }
            if ($on) { Write-Log "death reporter: $t read back enabled after the copy"; continue }
            $prevEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
            try { $global:LASTEXITCODE = $null; $null = & schtasks.exe /change /tn $t /enable 2>&1; $rcEn = $LASTEXITCODE }
            finally { $ErrorActionPreference = $prevEap }
            if ($rcEn -eq 0) { Write-Log "death reporter: $t was disabled for the copy and not registered again - enabled back on its previous definition" 'WARN'; continue }
            Write-Log "death reporter: $t was disabled for the copy and could NOT be enabled again (schtasks rc '$rcEn') - it stays off until the next install" 'ERROR'
            if ($t -eq $reporterTask) { $script:Result.detail.death_reporter = "failed: $t is not enabled after the copy (schtasks /change /enable rc '$rcEn')" }
            else { $script:Result.detail.death_catchup = "failed: $t is not enabled after the copy (schtasks /change /enable rc '$rcEn')" }
        }
    }
}
# ---- DEATH-REPORTER-END

function Set-GuiAgentRegistryDefaults {
    # The MSI only seeds these when its AppSearch does NOT already find them (conditions
    # NOT GUI_SEAMLESS_SET / NOT GUI_CURSOR_SET / NOT LOG_DIR_SET), so writing them first
    # makes ours win. /reg:64 because the MSI's RegLocator is 64-bit; a WOW-redirected
    # write would simply be invisible to it.
    # Called twice: in stage 1, and again in stage 2 AFTER a previous QWT is uninstalled -
    # that uninstall takes this key with it, which would otherwise hand the decision back
    # to the MSI's own defaults.
    $regPath = 'HKLM\Software\Invisible Things Lab\Qubes Tools'
    $seed = @(
        @('SeamlessMode',  'REG_DWORD', '1'),
        # DisableCursor=1, i.e. DO blank the guest's software cursor. 24a1ded seeded 0 with
        # no stated reason and that produces a DOUBLE CURSOR: dom0 always draws the X cursor
        # over the guest window, and with 0 the guest ALSO composites its own cursor into the
        # framebuffer we capture, so the user sees two. Reported on Win11 2026-08-07.
        # The name reads backwards: gui-agent's HideCursors() returns early unless
        # g_DisableCursor is set (util.c:213), so 1 = hide the guest cursor = correct. This is
        # also the agent's own built-in default (util.c:36) and the stock MSI's default.
        # It matters more now that /idd is on by default: the IddCx driver implements NO
        # hardware cursor path at all (zero cursor code in Driver.cpp), so the guest cursor
        # can only ever arrive as pixels baked into the frame.
        @('DisableCursor', 'REG_DWORD', '1')
        # LogDir is seeded ONLY WHEN IT IS NOT ALREADY DEFINED - the block after this loop does
        # that, which is why it is not in this /f list. The seed exists for DETERMINISM: two MSI
        # components race to write LogDir ([INSTALL_DIR]log vs "Q:\Qubes Logs") under one
        # identical condition (NOT LOG_DIR_SET), so without a value present first the winner
        # is arbitrary - and if Q:\ wins while Q: does not exist, every gui-agent log silently
        # vanishes. ANY value present closes that race, because LOG_DIR_SET is then true. So
        # forcing was never what made it deterministic; HAVING a value is.
        # The private image is the correct destination when we are the ones choosing (user data
        # belongs on the private volume, not root - same reason MoveUsers exists), and
        # PvDriversDisk + MoveUsers guarantee Q: is present.
    )
    foreach ($s in $seed) {
        & reg.exe add $regPath /v $s[0] /t $s[1] /d $s[2] /f /reg:64 | Out-Null
        if ($LASTEXITCODE -ne 0) { Fail "reg add failed for $($s[0])" }
    }
    # LogDir: DEFINE IT IF NOBODY HAS, AND NEVER OVERWRITE WHAT SOMEBODY DID.
    # This used to be in the /f list above, and that is a second writer of one value, which is a
    # race whoever wins. MEASURED 2026-10-19 on win11de-tup: the harness pointed LogDir at its log
    # volume, 28 qrexec-wrapper logs landed there over 50 s, this function then forced the value
    # back at 05:02:00 and from 05:02:05 every module logged to Q: again - the volume sat mounted
    # and writable with nothing being sent to it, and the harness's evidence for a wedged guest was
    # silently lost on every install cell for weeks.
    # DETERMINISM IS UNCHANGED, which is the only thing the force was for: the MSI's two racing
    # components are both conditioned on NOT LOG_DIR_SET, so a value BEING PRESENT is what silences
    # them, not a value being ours. Absent -> we define it, exactly as before. Present -> it is
    # already deterministic and it is not ours to change.
    # AN UNINSTALL TAKES THIS KEY WITH IT (stage 2), so after one the value is absent and this seeds
    # again - the previous behaviour, and the reason this is called twice.
    # AND A VALUE THE MSI ITSELF COULD HAVE CHOSEN IS NOT "SOMEBODY'S CHOICE". Seeding only when
    # ABSENT was graded a regression for real users at 0.79: on an upgrade the value a previous
    # MSI race picked - [INSTALL_DIR]log, i.e. a path under the install directory on the ROOT
    # volume - would be kept for ever, so a guest already logging to root would silently stop being
    # migrated onto the private volume, which is the other thing the old force did. So the test is
    # "did anyone DELIBERATELY set this", and the two values the MSI could have produced do not
    # count: absent, or a root-volume path under our own install directory, both seed.
    # Anything else - an operator's path, or a staging log volume - is left exactly as it is.
    $logDirSet = $null
    try { $logDirSet = (Get-ItemProperty -Path 'HKLM:\Software\Invisible Things Lab\Qubes Tools' -Name 'LogDir' -ErrorAction Stop).LogDir } catch { $logDirSet = $null }
    $logDirIsOurs = $false
    if (-not [string]::IsNullOrWhiteSpace([string]$logDirSet)) {
        # the MSI's own alternative is [INSTALL_DIR]log; match it by shape, case-insensitively, and
        # only under the QWT install directory - never a bare 'contains log'.
        $qwtDir = 'C:\Program Files\Qubes Tools'
        try { if ($InstallDir) { $qwtDir = [string]$InstallDir } } catch { }
        $cand = ([string]$logDirSet).TrimEnd('\')
        $mine = (Join-Path $qwtDir 'log').TrimEnd('\')
        if ($cand -ieq $mine) { $logDirIsOurs = $true }
    }
    if ([string]::IsNullOrWhiteSpace([string]$logDirSet) -or $logDirIsOurs) {
        & reg.exe add $regPath /v 'LogDir' /t 'REG_SZ' /d 'Q:\Qubes Logs' /f /reg:64 | Out-Null
        if ($LASTEXITCODE -ne 0) { Fail 'reg add failed for LogDir' }
        Write-Log ('seeded gui-agent registry defaults (SeamlessMode=1, DisableCursor=1, LogDir=Q:\Qubes Logs - ' + $(if ($logDirIsOurs) { 'migrated from the MSI-chooseable path ' + $logDirSet } else { 'was unset' }) + ')')
    } else {
        Write-Log ('seeded gui-agent registry defaults (SeamlessMode=1, DisableCursor=1); LogDir left as already defined: ' + $logDirSet)
    }
}

# ------------------------------------------------------- pre-existing QWT: detect/remove
# Files this package delivers into the QWT bin directory and that Windows Installer will
# refuse to overwrite if a same-or-newer-versioned copy is already there. Kept in sync
# with MANIFEST.json -> reference_binaries at run time; this is the fallback list.
$script:OurBinaries    = @('gui-agent.exe', 'gui-watchdog.exe')
$script:DefaultBinDir  = 'C:\Program Files\Qubes Tools\bin'
# The message file our Event Log source renders with (Register-QwtEventSource): REG_EXPAND_SZ as
# written, expanded only for the existence check. A script-scope value so the offline test can point
# it at a file that exists on Linux.
$script:QwtEventMessageDll = '%SystemRoot%\Microsoft.NET\Framework64\v4.0.30319\EventLogMessages.dll'
$script:GuiWatchdogSvc = 'QubesGuiWatchdog'
# Set true only on the same-ProductVersion in-place reinstall path (see the upgrade block); a
# fresh install never enters that block, so default it here rather than rely on StrictMode 1.0.
$script:SameVersionReinstall = $false

function Get-QwtBinDir {
    foreach ($k in 'HKLM:\SOFTWARE\Invisible Things Lab\Qubes Tools',
                   'HKLM:\SOFTWARE\WOW6432Node\Invisible Things Lab\Qubes Tools') {
        $p = Get-ItemProperty -LiteralPath $k -ErrorAction SilentlyContinue
        if (-not $p) { continue }
        if ($p.PSObject.Properties.Name -contains 'GuiAgentPath' -and $p.GuiAgentPath) {
            return (Split-Path -Parent $p.GuiAgentPath)
        }
        if ($p.PSObject.Properties.Name -contains 'InstallDir' -and $p.InstallDir) {
            return (Join-Path $p.InstallDir 'bin')
        }
    }
    return $script:DefaultBinDir
}

function Get-InstalledQwt {
    # The Uninstall hive, deliberately NOT Win32_Product: enumerating that WMI class makes
    # Windows Installer reconfigure every registered product - minutes of work and it can
    # itself rewrite the very files this function exists to get rid of.
    $roots = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall'
    )
    $found = @()
    $seen  = @{}
    foreach ($root in $roots) {
        foreach ($k in @(Get-ChildItem -LiteralPath $root -ErrorAction SilentlyContinue)) {
            $p = Get-ItemProperty -LiteralPath $k.PSPath -ErrorAction SilentlyContinue
            if (-not $p) { continue }
            if ($p.PSObject.Properties.Name -notcontains 'DisplayName') { continue }
            $name = [string]$p.DisplayName
            # "Qubes Windows Tools" is the shipped ProductName. Match loosely enough to
            # catch a renamed rebuild, tightly enough not to hit "Qubes Tools Driver..."
            # style third-party entries - there are none on a Windows guest.
            if ($name -notmatch '^Qubes\s+(Windows\s+)?Tools') { continue }
            $code = [string]$k.PSChildName
            if ($seen.ContainsKey($code)) { continue }
            $seen[$code] = $true
            $ver = ''
            if ($p.PSObject.Properties.Name -contains 'DisplayVersion') { $ver = [string]$p.DisplayVersion }
            $found += [pscustomobject]@{
                DisplayName = $name
                Version     = $ver
                ProductCode = $code
                IsMsi       = ($code -match '^\{[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}\}$')
                RegKey      = [string]$k.PSPath
            }
        }
    }
    return $found
}

function Set-QwtRuntimeAffinity {
    # THE OLD VERSION'S TEARDOWN RUNS ON CPU 0. Stock xenbus's bucket lock wedges when two users of one bucket
    # run on two CPUs, and the guest dispatches every user channel on CPU 0; a process of the INSTALLED version
    # that closes its channel on another CPU while it is being stopped is that second user. Two upgrade freezes
    # of that kind came in or right after this teardown (5679: in a channel close while the old processes
    # stopped; 6021: at the new agent's first open, the bucket's lock word already set). The installed version
    # may predate qrexec-agent's own pin (4.3.29, the German golden's, does), and no released version pins
    # gui-agent or qubesdb-daemon, so the new installer - the only code that runs while they go - confines them
    # first. Nothing is stopped or killed here, and nothing by name:
    # the services by their SCM pid, and their direct children (qrexec-wrapper calls, the watchdog's agent).
    param([string]$Site)
    try { [Diagnostics.Process]::EnterDebugMode() } catch { }   # an elevated admin needs SeDebugPrivilege for a SYSTEM service
    $roots = @()
    foreach ($svc in 'QrexecAgent', 'QdbDaemon', $script:GuiWatchdogSvc) {
        $sp = (Get-CimInstance Win32_Service -Filter "Name='$svc'" -ErrorAction SilentlyContinue).ProcessId
        if ($sp) { $roots += [int]$sp }
    }
    $ids = @($roots)
    if ($roots.Count) {
        $ids += @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue |
                  Where-Object { $roots -contains [int]$_.ParentProcessId } | ForEach-Object { [int]$_.ProcessId })
    }
    $done = @(); $gone = @(); $failed = @()
    foreach ($id in ($ids | Select-Object -Unique)) {
        try {
            $p = Get-Process -Id $id -ErrorAction Stop
            $before = [int64]$p.ProcessorAffinity
            $p.ProcessorAffinity = [IntPtr]1
            $p.Refresh()
            $done += ('{0}/{1} 0x{2:x}->0x{3:x}' -f $p.ProcessName, $id, $before, [int64]$p.ProcessorAffinity)
        } catch {
            # A child listed above (a qrexec-wrapper call) can end before it is reached. A process that no
            # longer exists holds no channel, so it is not one left unconfined.
            $msg = $_.Exception.Message
            if (Get-Process -Id $id -ErrorAction SilentlyContinue) { $failed += "$id ($msg)" } else { $gone += $id }
        }
    }
    $line = "CPUPIN ($Site): " + $(if ($done.Count) { $done -join ', ' } else { 'no running Qubes service process' })
    if ($gone.Count) { $line += '; exited before the pin: ' + ($gone -join ', ') }
    Write-Log $line
    if ($failed.Count) { Write-Log ("CPUPIN ($Site): could NOT confine " + ($failed -join '; ')) 'WARN' }
}

function Request-GuiAgentExit {
    # Graceful exit of gui-agent.exe: take the process handles FIRST, then signal Global\QGA_SHUTDOWN
    # (a fatal exit request the agent honours by dropping its framebuffer grants), then WAIT ON THE
    # HANDLES - a fixed 5 s sleep was both too long for the sub-second normal exit and unable to
    # say whether the agent had actually gone. Returns the processes still alive afterwards.
    # CALL ONLY AFTER THE WATCHDOG SERVICE IS STOPPED: gui-watchdog.exe holds the agent's handle and
    # relaunches it the instant it exits (watchdog.c WatchdogThread, backoff only on quick deaths),
    # so signalled under a live watchdog the graceful exit produced a fresh agent - which then
    # re-granted the framebuffer and was the one force-killed, grants held. The opposite of the point.
    param([int]$WaitMs = 5000)
    $agents = @(Get-Process -Name 'gui-agent' -ErrorAction SilentlyContinue)
    if ($agents.Count -eq 0) { return @() }
    try {
        $ev = [System.Threading.EventWaitHandle]::OpenExisting('Global\QGA_SHUTDOWN')
        [void]$ev.Set()
        $ev.Close()
        Write-Log "signalled Global\QGA_SHUTDOWN - waiting up to $WaitMs ms for $($agents.Count) gui-agent.exe to exit"
    } catch {
        Write-Log 'Global\QGA_SHUTDOWN not open (agent not listening, or no access) - no graceful exit possible'
        return $agents
    }
    $left = @()
    foreach ($a in $agents) {
        $gone = $false
        try { $gone = $a.WaitForExit($WaitMs) } catch { $gone = $false }
        if ($gone) { Write-Log "  gui-agent.exe (pid $($a.Id)) exited gracefully" }
        else { Write-Log "  gui-agent.exe (pid $($a.Id)) did NOT exit within $WaitMs ms of QGA_SHUTDOWN" 'WARN'; $left += $a }
    }
    return $left
}

# ---- QWT-RUNTIME-STOP-BEGIN  (tools/tests/procown-sites-test.ps1 extracts this function by marker)
function Stop-QwtUpdateTasks {
    # THE INSTALLED VERSION'S UPDATE TASKS ARE ENDED BEFORE ANY OF ITS RUNTIME IS STOPPED, and again before msiexec. MEASURED
    # 2026-12-13 (precheck run 3, upgrade from 4.3.29): this block ran only at pre-msiexec, 3 s AFTER QrexecAgent was stopped;
    # the old boot scan had started meanwhile, reached its proxy step at 20:39:31 and started a relay at 20:39:32 whose
    # qubes.UpdatesProxy calls failed against the stopped agent (12 "open agent pipe failed" lines) and which then held
    # 127.0.0.1:8082 through the updater deploy (QWTRELAYBUSY, the qube kept no updater). STEP stage2 was at 20:38:35, 56 s before
    # that scan's record; Disable-QwtDefender and Set-QwtPrivacyDefaults then took 29 s. So stage 2 calls this first, before them (Jev 0.85), and pre-msiexec calls it again: idempotent - /end on a task with no
    # instance and /disable on a disabled task both return 0 - and the deploy and the Fail path re-enable what it disabled.
    param([string]$Site, [switch]$Record)
    # ---- UPDTASKPRESTOP-BEGIN  (region markers; its offline suite was deleted 2026-11-26 when QubesUpdatesRelay joined the list)
    # OUR INSTALLER, OUR TASKS - SO WE END THEM OURSELVES. The block above quiesces our SERVICES
    # before msiexec for exactly this reason ("the Restart Manager will tear it down in bulk"), and
    # our scheduled tasks were left out of it. MEASURED, campaign 3 cell win11-reinstall 2026-10-22:
    # the MSI's Restart Manager opened a session at 04:01:35.590 and reported every file-holding
    # application shut down at 04:01:36.256; \QubesWindowsUpdateScan's powershell died at
    # 04:01:35.747 inside that window with 0xC000013A STATUS_CONTROL_C_EXIT, the death reporter
    # correctly called that an unexplained stop, and THE USER WAS TOLD "The Windows Update scan task
    # failed" about a scan our own install had just stopped. dom0_loud_failures=2 against a max of 0.
    # A task WE end reports 267014 / 0x41306 instead, which qwt-report-death.ps1 already ignores as
    # "a stop that was asked for, not a death" - so this needs no change in the reporter, and it is
    # the declaration the inference would have had to reconstruct.
    # /disable does NOT stop an instance already running - and a running instance is precisely this
    # case - so a running pass is waited for (below, since 2026-12-16; until then it was /end-ed
    # first). /disable keeps a new one from starting while the MSI holds our files. Both are re-enabled by the updater deploy at the end of this stage, and by
    # the Fail path, so a failed install never leaves updates switched off.
    # schtasks, not the ScheduledTasks cmdlets: the same reason install-updater-agent.ps1 gives -
    # the cmdlet set is not present on every guest this runs on, and /change is spelled the same
    # everywhere. An absent task is not a failure here (a clean install has none yet).
    $script:UpdTaskPrestop = [ordered]@{}
    $script:UpdTasksDisabled = @()
    # QubesUpdatesRelay too: on a template the permanent relay (ADR-updater 12.4 point 3) runs from boot with windows-utils.dll
    # and qubesdb-client.dll loaded - both MSI-installed - so the Restart Manager would reap it the same way. The updater deploy
    # registers and starts it again; the Fail path re-enables it with the others.
    foreach ($t in @('QubesWindowsUpdateScan', 'QubesWindowsUpdateRun', 'QubesWindowsUpdateDownload', 'QubesUpdatesRelay', 'QubesWindowsUpdateHint')) {
        # ASK WHETHER THE TASK IS THERE, because without that answer the two failures below are the
        # same failure. Until 2026-11-08 `absent` was written whenever /end and /disable BOTH failed,
        # and that is two opposite facts in one word: a clean install with no task yet (benign, and
        # what the comment above promises), or a task that IS there and that we ended nothing of and
        # disabled nothing of - which is the residual of UPGRADEREAPREPORTEDASDEATH. In that second
        # case an instance may still be running, msiexec's Restart Manager reaps it moments later
        # with 0xC000013A (STATUS_CONTROL_C_EXIT, measured 2026-10-22 at 04:01:35.747), that code is
        # NOT excluded in the death reporter, and the user is told "The Windows Update scan task
        # failed" about a scan our own installer stopped. It was invisible because the log line for
        # it read exactly like a clean install.
        # EXIT CODES ONLY, NEVER schtasks' PROSE. This runs on a German guest, where /query prints
        # localised field names and a localised Status value, so matching "Running" would match
        # nothing there and make the loud state unreachable on the one environment that reported
        # this. rc=0 from /query means the task exists, and that is the whole question.
        # RESET PER TASK. $ended and $disabled were assigned only inside the try, so a throw left
        # the PREVIOUS task's values standing and this task was graded on them.
        # A RUNNING UPDATE PASS IS SETTLED, NOT ENDED. MEASURED 2026-12-16, quick-upgrade of win11r-up to 4.3.50.1841: the
        # boot scan started at 02:56:06, this call ended it the same second, the task finished with 0x8007050B (not the
        # 267014 a clean /end gives, which the reporter ignores), and dom0 was told "The Windows Update scan task failed"
        # (update-scan.death-1) about a scan our own upgrade stopped. Owner: «settle it properly instead of ugly kill».
        # So, as the death reporter's tasks are quiesced above (2b): /disable first, so no new pass starts, then wait on
        # the Task Scheduler's NUMERIC state until it is 1 - TASK_STATE_DISABLED, "no instances queued or running" -
        # for the pass to finish by itself. QubesUpdatesRelay is the exception: on a template it runs from boot and
        # never finishes, so it is ended as before. A pass not finished in 30 min is ended then, and said as a WARN.
        $exists = $false; $ended = $false; $disabled = $false
        $prev = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            $null = & schtasks /query /tn $t 2>&1
            $exists = ($LASTEXITCODE -eq 0)
            if ($t -eq 'QubesUpdatesRelay') {
                $null = & schtasks /end /tn $t 2>&1
                $ended = ($LASTEXITCODE -eq 0)
            }
            $null = & schtasks /change /tn $t /disable 2>&1
            $disabled = ($LASTEXITCODE -eq 0)
            if ($exists -and $disabled -and $t -ne 'QubesUpdatesRelay') {
                $tk = $null
                try { $sch = New-Object -ComObject Schedule.Service; $sch.Connect(); $tk = $sch.GetFolder('\').GetTask($t) }
                catch { Write-Log "${Site}: $t - the Task Scheduler could not read its state ($($_.Exception.Message)) - ending it instead" 'WARN' }
                if ($tk) {
                    $t0 = Get-Date
                    if ($tk.State -ne 1) { Write-Log "${Site}: $t has a pass running (task state $($tk.State)) - waiting for it to finish, not ending it" }
                    while ($tk.State -ne 1 -and ((Get-Date) - $t0).TotalMinutes -lt 30) { Start-Sleep -Milliseconds 500 }
                    $el = [math]::Round(((Get-Date) - $t0).TotalSeconds, 1)
                    if ($tk.State -eq 1) {
                        $ended = $true
                        if ($el -ge 1) { Write-Log "${Site}: $t's pass finished by itself after ${el}s" }
                    } else {
                        Write-Log "${Site}: $t's pass still running after ${el}s (task state $($tk.State)) - ending it" 'WARN'
                    }
                }
                if (-not $ended) {
                    $null = & schtasks /end /tn $t 2>&1
                    $ended = ($LASTEXITCODE -eq 0)
                }
            }
        } finally { $ErrorActionPreference = $prev }
        if ($disabled) { $script:UpdTasksDisabled += $t }
        $script:UpdTaskPrestop[$t] = if ($ended -and $disabled) { 'ended+disabled' }
                                     elseif ($disabled)        { 'disabled' }
                                     elseif ($ended)           { 'ended' }
                                     elseif ($exists)          { 'present-but-unstopped' }
                                     else                      { 'absent' }
        if ($script:UpdTaskPrestop[$t] -eq 'present-but-unstopped') {
            Write-Log "${Site}: $t EXISTS and neither /end nor /disable succeeded - if an instance is running, the Restart Manager will reap it and dom0 will be told the scan failed" 'WARN'
        }
    }
    $states = (($script:UpdTaskPrestop.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ' ')
    # Only the pre-msiexec call records upd_task_prestop: it is the state msiexec runs against, and the harness grades that key.
    if ($Record) { $script:Result.detail.upd_task_prestop = $states }
    Write-Log "${Site}: update tasks $states"
    # ---- UPDTASKPRESTOP-END
}

function Stop-QwtRuntime {
    # ORDER: the watchdog SERVICE first - through the SCM, waiting for the service's own process (its
    # SCM-reported pid, by handle) - then the graceful agent exit request, then a COUNT of what is left.
    # The service stop is synchronous (STOPPED is reported only once the respawn loop has exited and,
    # since 2026-10-03, only once the watchdog has stopped the agent IT started - watchdog.c
    # StopOwnAgent), so after it nothing relaunches the agent and QGA_SHUTDOWN can do what it is for -
    # the agent drops the framebuffer grants itself instead of leaving them held by a killed process.
    # The old order (signal, sleep 5 s, then stop the service) had the watchdog respawn the agent within
    # a second of its graceful exit and force-killed the respawn.
    # NOTHING IS KILLED BY NAME (owner's rule 2026-10-03, docs/ADR-updater.md 12.4). Until then the
    # survivors - "a watchdog process outside SCM control, or an agent that ignored QGA_SHUTDOWN" - were
    # Get-Process -Name'd and Stop-Process'ed here: any process with that name, i.e. something this
    # installer did not start. A survivor is now REPORTED with its pid (log + gui_runtime_survivors, an
    # error-class detail the harness grades) and left alone; the leftover sweep that follows renames the
    # binaries, which Windows allows on an open image. The graceful request stays: on an upgrade the
    # INSTALLED watchdog predates the stop-own-child change and leaves its agent running when its service
    # stops, and QGA_SHUTDOWN is the agent's own documented stop interface - a request, not a kill.
    # DISARM THE SCM BEFORE STOPPING THE WATCHDOG (R1, 2026-10-07). Since the supervision change the watchdog
    # service deliberately ENDS ITSELF with a failure code when the agent it started dies, so that the SCM's
    # recovery restarts it and a new agent is launched. That is exactly what must NOT happen while this
    # installer has the GUI quiesced: an agent coming back mid-stage holds the files the MSI is about to
    # replace and re-grants framebuffers under the device work. Set-QubesServiceRecovery re-arms it at the end
    # of the stage.
    [void](Suspend-QubesServiceRecovery -Name $script:GuiWatchdogSvc)   # GUARD:wdstopdisarm
    Set-QwtRuntimeAffinity -Site 'before the runtime stop'   # every process of the installed version, before any of it goes
    $wdStop = Stop-ServiceProcess -Name $script:GuiWatchdogSvc -TimeoutSec 20
    if ($wdStop.present) { Write-Log "service $script:GuiWatchdogSvc`: $($wdStop.detail)" }
    else { Write-Log "service $script:GuiWatchdogSvc not installed" }

    [void](Request-GuiAgentExit -WaitMs 5000)

    # GUARD:runtimebyname
    $left = @()
    foreach ($proc in 'gui-agent', 'gui-watchdog') {
        foreach ($pr in @(Get-Process -Name $proc -ErrorAction SilentlyContinue)) { $left += "$proc/$($pr.Id)" }
    }
    if ($left.Count -gt 0) {
        $script:Result.detail.gui_runtime_survivors = ($left -join ',')
        Write-Log ("still running after the service stop and the exit request: " + ($left -join ', ') +
                   ' - not started by this installer, NOT killed; the sweep renames the binaries around it') 'WARN'
    }
}
# ---- QWT-RUNTIME-STOP-END

function Remove-QwtLeftovers {
    param([Parameter(Mandatory)][string]$BinDir, [Parameter(Mandatory)][string[]]$Files)
    # MEASURED 2026-08-06: `msiexec /x` of the old QWT leaves gui-agent.exe on disk. A file
    # left behind is exactly what the installer's file-versioning rule then refuses to
    # overwrite, so removal here is what makes the reinstall deliver our binary.
    # MOVED ASIDE, not deleted. This sweep runs BEFORE vc_redist and msiexec on every path,
    # including the in-place upgrade of a working guest, and every Fail on that stretch (1618,
    # 1603, the trust-dialog hang) used to leave the OLD product registered with its
    # gui-agent.exe/gui-watchdog.exe gone - qrexec answering, no GUI, and the FATAL line only said
    # "msiexec failed with N". Renaming gets the name out of the installer's way just as well
    # (Windows Installer keys on the file NAME) and is allowed on an open image, so it also covers
    # the locked case in one motion. Fail restores from the list (Restore-SweptBinaries); a completed
    # msiexec deletes the aside copies (Remove-SweptAside).
    $deleted = @(); $stuck = @(); $absent = @()
    foreach ($f in $Files) {
        $p = Join-Path $BinDir $f
        if (-not (Test-Path -LiteralPath $p)) { $absent += $f; continue }
        $side = "$p.qwt-prev"
        $moved = $false
        for ($i = 1; $i -le 5; $i++) {
            try {
                if (Test-Path -LiteralPath $side) { Remove-Item -LiteralPath $side -Force -ErrorAction Stop }
                Rename-Item -LiteralPath $p -NewName (Split-Path -Leaf $side) -Force -ErrorAction Stop
                $moved = $true; break
            } catch { Start-Sleep -Seconds 2 }
        }
        if ($moved) {
            $script:SweptAside += [pscustomobject]@{ Path = $p; Aside = $side }
            $deleted += $f
        } else {
            Write-Log "could not move $f aside - the install may not replace it" 'WARN'
            $stuck += $f
        }
    }
    Write-Log ("leftover sweep in {0}: moved aside [{1}] absent [{2}] stuck [{3}]" -f `
        $BinDir, ($deleted -join ' '), ($absent -join ' '), ($stuck -join ' '))
    return [ordered]@{ removed = $deleted; absent = $absent; stuck = $stuck }
}

function Restore-SweptBinaries {
    # Called from Fail. Only meaningful while the MSI has NOT completed: after that the new product
    # owns the files and the aside copies are just leftovers (Remove-SweptAside removes them).
    if ($script:MsiInstallCompleted -or $script:SweptAside.Count -eq 0) { return }
    $back = @(); $lost = @()
    foreach ($e in $script:SweptAside) {
        try {
            if ((Test-Path -LiteralPath $e.Aside) -and -not (Test-Path -LiteralPath $e.Path)) {
                Move-Item -LiteralPath $e.Aside -Destination $e.Path -Force -ErrorAction Stop
                $back += (Split-Path -Leaf $e.Path)
            }
        } catch { $lost += "$(Split-Path -Leaf $e.Path): $($_.Exception.Message)" }
    }
    $script:SweptAside = @()
    $script:Result.detail.swept_binaries_restored = $back
    if ($lost.Count) { $script:Result.detail.swept_binaries_lost = $lost }
    if ($back.Count) {
        Write-Log ("msiexec did not complete - the previous gui binaries were put back: " + ($back -join ' ')) 'WARN'
        try {
            if (Get-Service -Name $script:GuiWatchdogSvc -ErrorAction SilentlyContinue) {
                Start-Service -Name $script:GuiWatchdogSvc -ErrorAction Stop
                Write-Log "restarted $script:GuiWatchdogSvc on the restored binaries"
            }
        } catch { Write-Log "could not restart $($script:GuiWatchdogSvc): $($_.Exception.Message)" 'WARN' }
    }
    if ($lost.Count) { Write-Log ("previous gui binaries NOT restored: " + ($lost -join '; ')) 'ERROR' }
}

function Remove-SweptAside {
    foreach ($e in $script:SweptAside) {
        try { if (Test-Path -LiteralPath $e.Aside) { Remove-Item -LiteralPath $e.Aside -Force -ErrorAction Stop } }
        catch { Write-Log "could not remove $($e.Aside): $($_.Exception.Message) (harmless leftover)" 'WARN' }
    }
    $script:SweptAside = @()
}

function Get-InstalledPvDiskDriverVersion {
    # File version of the RUNNING PV disk driver, which is what an upgrade would replace.
    # TEST HOOK: QUBES_FAKE_INSTALLED_PVDISK_VERSION overrides it, so the downgrade refusal can
    # be SEEN to fire - our package and stock carry the SAME xenvbd, so a real downgrade cannot
    # be produced from the artifacts we have. Dead code unless the variable is set.
    $fake = [Environment]::GetEnvironmentVariable('QUBES_FAKE_INSTALLED_PVDISK_VERSION')
    if ($fake) {
        Write-Log "QUBES_FAKE_INSTALLED_PVDISK_VERSION=$fake - pretending that is the installed PV disk driver" 'WARN'
        return $fake
    }
    foreach ($p in "$env:WINDIR\System32\drivers\xenvbd.sys", "$env:WINDIR\System32\drivers\xen\xenvbd.sys") {
        if (Test-Path -LiteralPath $p) {
            try { return (Get-Item -LiteralPath $p).VersionInfo.FileVersion } catch { }
        }
    }
    return $null
}

function Get-PackagePvDiskDriverVersion {
    # The version of xenvbd.sys INSIDE our MSI, read from the MSI's own File table - no
    # extraction, no guessing, and it stays correct when the payload changes.
    param([Parameter(Mandatory)][string]$MsiPath)
    try {
        $wi = New-Object -ComObject WindowsInstaller.Installer
        $db = $wi.GetType().InvokeMember('OpenDatabase', 'InvokeMethod', $null, $wi, @($MsiPath, 0))
        $view = $db.GetType().InvokeMember('OpenView', 'InvokeMethod', $null, $db,
                    @("SELECT FileName, Version FROM File"))
        # [void]: InvokeMember returns a value, and an unassigned return goes straight to the
        # pipeline - which made this function emit @($null, '9.1.0.0') instead of a version
        # string, and the [version] cast then failed. Caught on the guest, 2026-08-15.
        [void]$view.GetType().InvokeMember('Execute', 'InvokeMethod', $null, $view, $null)
        while ($true) {
            $rec = $view.GetType().InvokeMember('Fetch', 'InvokeMethod', $null, $view, $null)
            if (-not $rec) { break }
            $name = $rec.GetType().InvokeMember('StringData', 'GetProperty', $null, $rec, 1)
            $ver  = $rec.GetType().InvokeMember('StringData', 'GetProperty', $null, $rec, 2)
            # FileName is "SHORTNAME|longname" when a short name exists.
            if ($name -match 'xenvbd\.sys') { return $ver }
        }
    } catch {
        Write-Log "could not read the PV disk driver version from the MSI: $($_.Exception.Message)" 'WARN'
    }
    return $null
}

function Test-BootDiskOnPvPath {
    # TRUE when the C: boot disk is already served by the Xen PV disk path: the disk
    # reports BusType SCSI (xenvbd is a StorPort miniport; emulated IDE reports ATA) AND
    # the xenvbd service is registered boot-start (Start=0). That is the state in which
    # removing the installed QWT is dangerous - the uninstall reverts the boot disk toward
    # emulated IDE, which Windows has by then demoted from boot-start, and the intermediate
    # reboot can bugcheck 0x7B INACCESSIBLE BOOT DEVICE (reported in the field by a user
    # upgrading over stock QWT).
    #
    # HONESTY: this detection has NOT been validated against a live reproduction - that
    # needs stock QWT with the PV disk active on a test guest, which has not been run yet.
    # It is a conservative gate on a plausible-and-reported failure mode, not a proven
    # check.
    # TRI-STATE: $true / $false / $null = UNKNOWN. A probe error used to return $false, and $false
    # is the one value that lets the uninstall-first branch remove the PV disk driver - so a Storage
    # provider not answering 30 s into a boot-resume run (or any transient) would have unlocked the
    # 0x7B path on a PV-booted guest and the domain is destroyed at the bugcheck. Only an explicit
    # "not SCSI" / "xenvbd not boot-start" is $false; the in-place paths never consult the gate, so
    # UNKNOWN blocks nothing but the operation the gate exists for.
    # RETRIED, because the -Auto resume task now fires 30 s after boot (Set-BootResume) and the
    # Storage cmdlets ride a WMI provider that may not answer yet that early: a single failed probe
    # on the boot-resume run would turn the whole run's record (and the uninstall-first gate) into
    # UNKNOWN for what is a transient. Three tries, 5 s apart; a probe that fails all three stays
    # UNKNOWN, as before.
    for ($try = 1; $try -le 3; $try++) {
        try {
            $disk = Get-Partition -DriveLetter C -ErrorAction Stop | Get-Disk -ErrorAction Stop
            if (-not $disk -or [string]$disk.BusType -ne 'SCSI') { return $false }
            $svc = Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Services\xenvbd' `
                                    -ErrorAction SilentlyContinue
            if (-not $svc) { return $false }   # no xenvbd service at all: not on the PV path
            return ($svc.PSObject.Properties.Name -contains 'Start' -and $svc.Start -eq 0)
        } catch {
            $probeErr = $_.Exception.Message
            if ($try -lt 3) {
                Write-Log "PV boot-disk probe failed ($probeErr) - retrying in 5 s (attempt $try of 3)" 'WARN'
                Start-Sleep -Seconds 5
                continue
            }
            Write-Log "PV boot-disk probe failed 3 times ($probeErr) - result UNKNOWN (treated as 'may be on the PV path' where it matters)" 'WARN'
            return $null
        }
    }
    return $null
}

function Uninstall-ExistingQwt {
    param([Parameter(Mandatory)][object[]]$Products)
    # Returns $true if any uninstall demanded a reboot (rc 3010).
    $rebootNeeded = $false
    $rcs = [ordered]@{}
    foreach ($p in $Products) {
        if (-not $p.IsMsi) {
            Write-Log "'$($p.DisplayName)' key $($p.ProductCode) is not an MSI product code - not removing it" 'WARN'
            continue
        }
        $log = 'C:\qwt-uninstall.log'
        Write-Log "uninstalling '$($p.DisplayName)' $($p.Version) $($p.ProductCode) (verbose log: $log)"
        # /l*v+ appends: with more than one registered product the second msiexec would
        # otherwise truncate the log of the first, which is the one that usually explains
        # a failure.
        $proc = Start-Process msiexec.exe -Wait -PassThru -ArgumentList @(
                '/x', $p.ProductCode, '/qn', '/norestart',
                # '!' FLUSHES each line to disk instead of buffering. Without it a mid-install
                # restart loses the buffered tail - which is exactly the part that says what was
                # happening when the guest went down, and no MSI log from a failing run has ever
                # been recovered here (FINDINGS 2026-08-29, dossier gaps). Slower, and worth it.
            'REBOOT=ReallySuppress', '/l*v+!', "`"$log`""
        )
        $rc = $proc.ExitCode
        $rcs[$p.ProductCode] = $rc
        # 0    removed
        # 3010 removed, reboot required to finish deleting in-use files
        # 1605 not actually installed (a stale Uninstall key) - the state we wanted anyway
        if ($rc -notin 0, 3010, 1605) {
            Fail "msiexec /x $($p.ProductCode) failed with $rc - see $log"
        }
        Write-Log "uninstall rc=$rc"
        if ($rc -eq 3010) { $rebootNeeded = $true }
    }
    $script:Result.detail.uninstall_rc = $rcs
    return $rebootNeeded
}

# --------------------------------------------------- carrying the switches across the reboot
# The install is two stages with a reboot between them. Under -Auto the resume task carries the
# chosen switches on its own command line, but a MANUAL install carried NOTHING: stage 2 started
# from defaults, and since the IddCx driver is activated BY DEFAULT, `install.cmd /noidd` followed
# by a manual reboot installed and activated the IDD anyway - the exact opposite of the request,
# with no warning. (Stage 1's own closing message even tells the user to re-run the script bare.)
#
# So stage 1 records its switches and stage 2 restores any the caller did not pass explicitly.
# An explicit argument always wins, so changing your mind at stage 2 still works. The file lives
# beside the install log on C: - never in the payload directory, which may be a CD or an ISO.
$script:StageFlagFile = 'C:\qwt-improved-stage1.json'
$script:CarriedFlags  = @('NoIddDriver','NoPvNetwork','NoPvDisk','NoMoveUsers',
                          'AcceptPvDiskUpgrade','NoAppTweaks','NoUpdaterAgent','RebootAtEnd','DisableDefender',
                          'KeepTelemetry','StartMenuWeb','DisableStartMenu','KeepInputPanel','ClearPrivacyChoices')

function Get-StageFlagRecord {
    # The flag file as a hashtable, or an empty one. Shared by the switch carry and the -Auto run
    # counter so neither overwrites the other's keys.
    $rec = @{}
    if (-not (Test-Path -LiteralPath $script:StageFlagFile)) { return $rec }
    try {
        $saved = Get-Content -LiteralPath $script:StageFlagFile -Raw | ConvertFrom-Json
        foreach ($p in @($saved.PSObject.Properties)) { $rec[$p.Name] = $p.Value }
    } catch { }
    return $rec
}

function Step-AutoRunCounter {
    # -AUTO RUNS ARE COUNTED, so an unattended cycle that never reaches a terminal state is
    # caught instead of repeating for the life of the guest. Two loop shapes were possible with
    # nothing counting: stage 1 re-detected on every boot when testsigning never became active
    # (bcdedit wrote an entry the boot manager did not boot) - re-arm, reboot, forever; and a
    # stage 2 cut short on every boot (a survivor rebooting the guest mid-MSI) re-run by the still
    # armed task, forever. The counter lives in the stage-flag file, which already crosses the
    # reboot; Fail resets it (a Fail IS terminal) and the success tail deletes the file.
    $rec = Get-StageFlagRecord
    $n = 0
    if ($rec.ContainsKey('auto_runs')) { try { $n = [int]$rec['auto_runs'] } catch { $n = 0 } }
    $n++
    $rec['auto_runs'] = $n
    try { ($rec | ConvertTo-Json -Compress) | Set-Content -LiteralPath $script:StageFlagFile -Encoding ASCII }
    catch { Write-Log "could not record the -Auto run count ($($_.Exception.Message))" 'WARN' }
    $script:AutoRuns = $n
    Write-Log "-Auto run $n of this install cycle"
    return $n
}

function Reset-AutoRunCounter {
    $rec = Get-StageFlagRecord
    if (-not $rec.ContainsKey('auto_runs')) { return }
    $rec.Remove('auto_runs')
    try { ($rec | ConvertTo-Json -Compress) | Set-Content -LiteralPath $script:StageFlagFile -Encoding ASCII } catch { }
}

function Save-StageFlags {
    $set = @{}
    foreach ($n in $script:CarriedFlags) {
        $v = Get-Variable -Name $n -Scope Script -ValueOnly -EA SilentlyContinue
        if ($v) { $set[$n] = $true }
    }
    # Keep the -Auto run counter the file may already carry - this write used to replace the file.
    $prev = Get-StageFlagRecord
    if ($prev.ContainsKey('auto_runs')) { $set['auto_runs'] = $prev['auto_runs'] }
    # STAMPED with the package the switches were given to. Restore-StageFlags applies them only to
    # that package: the file used to be removed on stage-2 success alone, so `/nonet /nodisk` given
    # to package A that then hit the PV refusal was restored weeks later into a bare run of package B
    # - a guest on emulated NIC and IDE that the user believed was a default install.
    $set['package_version'] = "$($script:Result.detail.package_version)"
    try {
        ($set | ConvertTo-Json -Compress) | Set-Content -LiteralPath $script:StageFlagFile -Encoding ASCII
        $flagNames = @($set.Keys | Where-Object { $_ -notin 'auto_runs', 'package_version' } | Sort-Object)
        $names = if ($flagNames.Count) { $flagNames -join ' ' } else { '(none)' }
        Write-Log "stage-2 switches recorded in $($script:StageFlagFile): $names"
    } catch {
        # WARN, not INFO: on the manual path this is the loss of every switch the user gave (an
        # /noidd run then activates the IDD), and an INFO line is not how that gets noticed.
        Write-Log "could not record stage-2 switches ($($_.Exception.Message)) - a manual stage 2 will use DEFAULTS; pass the switches again on the stage-2 command line" 'WARN'
    }
}

function Restore-StageFlags {
    param([hashtable]$Bound)
    if (-not (Test-Path -LiteralPath $script:StageFlagFile)) { return }
    try { $saved = Get-Content -LiteralPath $script:StageFlagFile -Raw | ConvertFrom-Json }
    catch { Write-Log 'stage-1 switch file is unreadable - stage 2 continues with what was passed'; return }
    # Only a record stamped with THIS package applies (see Save-StageFlags). A record without a
    # stamp, or stamped with another package, is a leftover from an earlier install cycle: its
    # switches are dropped from the file (the -Auto run counter it may carry is kept - that belongs
    # to this cycle) and stage 2 continues with what was passed.
    $carried = @($script:CarriedFlags | Where-Object { ($saved.PSObject.Properties.Name -contains $_) -and $saved.$_ })
    if ($carried.Count) {
        $stamp = ''
        if ($saved.PSObject.Properties.Name -contains 'package_version') { $stamp = "$($saved.package_version)" }
        $ours = "$($script:Result.detail.package_version)"
        if (-not $stamp -or $stamp -ne $ours) {
            Write-Log ("stale stage-1 switch record ignored: it was written for package '$stamp', this is '$ours' " +
                       "(switches dropped: " + ($carried -join ' ') + ')') 'WARN'
            $rec = Get-StageFlagRecord
            foreach ($n in $script:CarriedFlags) { $rec.Remove($n) }
            $rec.Remove('package_version')
            try { ($rec | ConvertTo-Json -Compress) | Set-Content -LiteralPath $script:StageFlagFile -Encoding ASCII } catch { }
            return
        }
    }
    $restored = @()
    foreach ($n in $script:CarriedFlags) {
        if ($Bound.ContainsKey($n)) { continue }        # explicit argument wins over the record
        if (($saved.PSObject.Properties.Name -contains $n) -and $saved.$n) {
            Set-Variable -Name $n -Value ([switch]$true) -Scope Script
            $restored += $n
        }
    }
    if ($restored.Count) { Write-Log ('stage-1 switches restored for stage 2: ' + ($restored -join ' ')) }
}

# ------------------------------------------------------------------------------- stage 1
function Invoke-Stage1 {
    param([Parameter(Mandatory)][string]$Root)

    $script:Result.stage = 'stage1-prepare'
    New-QrexecHelloBootKey -Site 'stage 1 entry'

    $self = Join-Path $Root 'Install-QwtImproved.ps1'
    if ($Auto) {
        # A SECOND -Auto run that still finds itself in stage 1 is the loop, not a retry: stage 1
        # ran, enabled testsigning for the next boot, rebooted, and this boot does not have it. The
        # old code re-ran bcdedit (rc 0 again), re-armed the task and rebooted - identically, on
        # every boot, with a fresh 'STAGE 1 COMPLETE' block each time and nothing ever reporting it.
        if ($script:AutoRuns -ge 2) {
            $diag = @()
            try { $diag += @(& bcdedit.exe /enum '{current}' 2>&1 | ForEach-Object { "$_" }) } catch { }
            $sso = (Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control' -Name SystemStartOptions -ErrorAction SilentlyContinue).SystemStartOptions
            Fail ("testsigning was enabled for the next boot by the previous -Auto run, but this boot does " +
                  "not have it (SystemStartOptions='$sso'). bcdedit wrote an entry other than the one the " +
                  'boot manager booted, or the option was reverted between the write and the boot (Secure ' +
                  'Boot / policy / a BCD rollback). NOT re-arming: that would reboot forever. (If an earlier ' +
                  'unattended install was interrupted and never finished, this count is stale - this failure ' +
                  'resets it, so simply start install.cmd /auto again.) ' +
                  "bcdedit /enum {current}: " + (($diag | Where-Object { $_.Trim() }) -join ' | '))
        }
        # ARM THE RESUME TASK FIRST - before bcdedit, before the autologon prompt, before anything
        # that takes time. The task used to be armed LAST, after an up-to-120 s password prompt: a
        # reboot from elsewhere in that window (the xenbus_monitor survivor warned about above, a
        # dom0 qvm-shutdown, a pending Windows Update restart) came back with testsigning ACTIVE, no
        # task, and no RESULT - an idle desktop with no QWT that the unattended caller cannot read.
        # Armed now, the same premature reboot simply re-runs the script, which re-DETECTS its stage
        # and converges. The switches are carried on the task command line (explicit args win over the
        # stage-flag record in stage 2). Stage 2 retires the task when it reaches a terminal state.
        # The carried switches ARE the list (one source: the uninstall-first resume below forwarded a hand-kept copy that
        # had fallen behind it, without -DisableDefender).
        $extra = @($script:CarriedFlags | Where-Object { (Get-Variable -Name $_ -Scope Script).Value } | ForEach-Object { "-$_" })
        $extra += '-Auto'
        Set-BootResume -ScriptPath $self -ExtraArgs $extra
    }

    # Earliest possible point: a guest that ALREADY has PV drivers can raise the
    # xenbus_monitor reboot prompt during stage 1's uninstall of a previous QWT, long before
    # stage 2 runs. A stopped, disabled monitor cannot prompt (and cannot silently reboot
    # mid-uninstall either); stage 1 performs its own power-off when it is actually time.
    # -FatalIfSurvives: a monitor that outlives this stop can prompt or silently reboot mid-uninstall,
    # and stage 1 used to WARN and carry on into exactly that. (audit 2026-09-16 #21)
    Disable-XenbusMonitor -Why 'stage 1: before uninstall of a previous QWT' -FatalIfSurvives | Out-Null

    # --- certificates -------------------------------------------------------------
    # Root  : makes the self-signed publisher chain valid.
    # TrustedPublisher : stops the "install this device software?" trust prompt, which
    #                    nobody is there to click during an unattended msiexec /qn.
    Write-QwtStep 'certs'
    [void](Import-PayloadCerts -Root $Root -Why 'stage 1')

    Set-GuiAgentRegistryDefaults

    # --- testsigning ----------------------------------------------------------------
    Write-QwtStep 'testsigning'
    & bcdedit.exe /set testsigning on | Out-Null
    if ($LASTEXITCODE -ne 0) { Fail 'bcdedit /set testsigning on failed (Secure Boot enabled?)' }
    Write-Log 'testsigning enabled for the NEXT boot'

    # --- FAST STARTUP OFF, ASSERTED - do not take Windows' default behaviour on trust -------
    # The stage transition below is a POWER OFF, and the whole point of it is that the guest comes
    # back as a FRESH BOOT so the Xen PV bus binds. Fast Startup (hiberboot) defeats exactly that:
    # `shutdown /s` with it enabled is a HYBRID shutdown - the kernel session is hibernated and the
    # next start RESUMES instead of booting, so the PV bus would be no more bound than before and
    # this transition would silently buy nothing. Client Windows ships with it ON.
    #
    # Windows is documented to force a full shutdown when servicing or driver installs are pending,
    # which is probably why we have not been bitten. That is exactly the kind of default we do not
    # get to rely on: we control this guest, so we SET it and then CHECK it, rather than inheriting
    # whatever the OS felt like doing. (powercfg /h off also runs later in pvnic-selfprime.ps1, but
    # that is the PV-NIC latch path and it has not necessarily run by the time stage 1 gets here.)
    & powercfg.exe /hibernate off 2>&1 | Out-Null
    $hiberboot = 1
    try {
        $pk = 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Power'
        $hv = Get-ItemProperty -LiteralPath $pk -Name HiberbootEnabled -ErrorAction SilentlyContinue
        if ($null -ne $hv) { $hiberboot = [int]$hv.HiberbootEnabled }
        # powercfg alone does not always clear the policy value; make it explicit and re-read.
        if ($hiberboot -ne 0) {
            Set-ItemProperty -LiteralPath $pk -Name HiberbootEnabled -Value 0 -Type DWord -ErrorAction Stop
            $hv = Get-ItemProperty -LiteralPath $pk -Name HiberbootEnabled -ErrorAction SilentlyContinue
            if ($null -ne $hv) { $hiberboot = [int]$hv.HiberbootEnabled }
        }
    } catch {
        Fail ("could not disable Fast Startup (hiberboot): $($_.Exception.Message). The stage " +
              'transition powers the guest off expecting a fresh boot; with hiberboot enabled the ' +
              'next start would RESUME instead and the Xen PV bus would not bind.')
    }
    $script:Result.detail.hiberboot = $hiberboot
    if ($hiberboot -ne 0) {
        Fail ("Fast Startup (HiberbootEnabled=$hiberboot) is still enabled after disabling it. " +
              'Refusing to continue: the power-off transition below would hibernate rather than ' +
              'shut down, the next start would resume, and the Xen PV bus would not bind.')
    }
    Write-Log 'Fast Startup (hiberboot) disabled and verified - the power-off transition gets a real boot'

    # --- autologon: the qube must be able to come back by itself ------------------------
    # Armed here with the password in hand (never carried across the reboot on the task command
    # line); stage 2 verifies it, and arms it itself when it is the first stage to run - see
    # Invoke-AutologonArming.
    Write-QwtStep 'autologon'
    [void](Invoke-AutologonArming -Root $Root)
    # Nothing is installed yet, so a password that was given and refused stops here, loudly, rather
    # than rebooting into a sign-in screen and a stage 2 that no longer has the password.
    if ($script:AutologonArmFailed) { Fail $script:AutologonArmFailed }

    $script:Result.ok = $true
    $script:Result.reboot_needed = $true
    $script:Result.detail.next = 'reboot, then stage 2 installs QWT'

    # Record the switches for stage 2 on BOTH paths. -Auto also passes them on the resume task's
    # command line (belt and braces, and those win because they arrive as explicit arguments);
    # the manual path has nothing else, and used to silently lose them.
    Save-StageFlags
    Write-QwtStep 'stage1-done'

    if ($Auto) {
        # The resume task was armed as the first act of this stage.
        Write-Log 'STAGE 1 COMPLETE - powering off in 2 s; start the qube again and the install resumes automatically'
        Emit-ResultThenPowerOff 10
    }
    Write-Log 'STAGE 1 COMPLETE'
    Write-Log "Now REBOOT, then run again elevated:  $self"
    Write-Log 'The switches you gave stage 1 are remembered - running it bare above is correct. Passing a switch again overrides the remembered one.'
    Emit-Result 10
}

function Invoke-AutologonArming {
    # Returns $true when autologon ended up ARMED AND VERIFIED by set-autologon.ps1.
    #
    # Called from stage 1 (the normal place: the password is in hand and the guest must come back
    # from the install's own reboot) AND from stage 2 when its verification finds autologon unarmed.
    # It used to be stage-1-only, with the reasoning "the password cannot cross the reboot". True
    # for the task-resumed run - but on a guest that arrives with testsigning already on, or on an
    # upgrade, stage 2 is the ONLY stage that runs, and `install.cmd /auto /autologon:PW` there
    # accepted the password, used it for nothing, and reported ok=true with a WARN. A guest whose
    # account has a password then came back at the sign-in screen: unreachable over qrexec and
    # blank in seamless mode - the state autologon is enforced to prevent.
    #
    # A Windows guest that stops at the sign-in screen is not merely inconvenient, it is GONE:
    # qrexec service calls have no session to run in, so dom0 cannot run apps in it, update it or
    # read it - and in seamless mode the sign-in screen is not displayed either, so the qube
    # window is simply empty (measured 2026-08-28: autologon off -> 0 windows mapped in dom0;
    # two field reports of exactly this). Owner decision 2026-08-28: enforce autologon.
    #
    # We cannot arm it without the account's password, so the order is: what the caller gave us,
    # then an interactive prompt, then an EMPTY password (which is correct for the many guests
    # that have no password at all - set-autologon.ps1 validates with LogonUser before writing,
    # so a wrong guess is refused rather than stranding the guest). Skipping is always reported.
    param([Parameter(Mandatory)][string]$Root)
    $armed = $false
    if ($NoAutologon) {
        Write-Log 'autologon SKIPPED (/noautologon) - if this account needs a password, the qube will'
        Write-Log '  come back at the sign-in screen, unreachable over qrexec and blank in dom0' 'WARN'
        $script:Result.detail.autologon = 'skipped'
    } else {
        $setal = Join-Path $Root 'set-autologon.ps1'
        if (Test-Path -LiteralPath $setal) {
            $alUser = $AutologonUser
            if (-not $alUser) {
                $cs = (Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue).UserName
                if ($cs) { $alUser = $cs.Split('\')[-1] }
            }
            # NO SESSION DEPENDENCY. Win32_ComputerSystem.UserName is the INTERACTIVE user, which is
            # $null under the SYSTEM stage task the unattended install actually runs as - so this
            # used to decide 'not armed' silently, on a guest where autologon is the lockout defence.
            # The account Windows will autologon is what the registry says it is; read that, and if
            # nothing resolves, that is a FAILURE to arm, said loudly (stage 1 already Fails on
            # $script:AutologonArmFailed), with -AutologonUser as the override. (audit 2026-09-16 #8)
            if (-not $alUser) {
                $wl = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon' -ErrorAction SilentlyContinue
                if ($wl -and $wl.DefaultUserName) { $alUser = "$($wl.DefaultUserName)".Split('\')[-1]; Write-Log "autologon account resolved from Winlogon\DefaultUserName: '$alUser' (no interactive session to read)" }
            }
            if (-not $alUser) {
                $script:AutologonArmFailed = ('cannot resolve the account to arm autologon for: no interactive user (SYSTEM context) and no ' +
                                              'Winlogon\DefaultUserName - pass -AutologonUser; a guest without autologon comes back invisible in dom0')
                Write-Log $script:AutologonArmFailed 'ERROR'
            }
            # "Was it passed" is a fact about the command line, not the value: an unbound [string]
            # parameter is '' and the old `$null -eq` test never saw the difference, so the prompt
            # below never ran and '' was tried under the label 'parameter'.
            $alPass = $null
            $alSource = 'parameter'
            if ($script:AutologonPasswordBound) { $alPass = $AutologonPassword }
            if ($null -eq $alPass) {
                $canPrompt = $false
                try { $canPrompt = [Environment]::UserInteractive -and -not [Console]::IsInputRedirected } catch { $canPrompt = $false }
                if ($canPrompt) {
                    Write-Host ''
                    Write-Host "  Qubes needs this guest to log in by itself, or the qube comes back unusable:"
                    Write-Host "  no qrexec session, and nothing displayed in dom0 at all."
                    Write-Host "  Enter the Windows password for '$alUser' (blank = the account has none;"
                    Write-Host "  Esc or 2 minutes of silence = skip and arrange autologon yourself):"
                    Write-Host -NoNewline '  password: '
                    # BOUNDED, not Read-Host. An install is routinely launched minimised or from a
                    # script, where a console exists but nobody is watching it - and a Read-Host
                    # there hangs the whole installation for ever. Read keys with a deadline
                    # instead: no answer in 2 minutes means carry on without one.
                    try {
                        $sb = New-Object System.Text.StringBuilder
                        $deadline = (Get-Date).AddSeconds(120)
                        $answered = $false
                        while ((Get-Date) -lt $deadline) {
                            if ([Console]::KeyAvailable) {
                                $k = [Console]::ReadKey($true)
                                if ($k.Key -eq 'Enter')  { $answered = $true; break }
                                if ($k.Key -eq 'Escape') { break }
                                if ($k.Key -eq 'Backspace') {
                                    if ($sb.Length -gt 0) { $sb.Length--; Write-Host -NoNewline "`b `b" }
                                    continue
                                }
                                [void]$sb.Append($k.KeyChar)
                                Write-Host -NoNewline '*'
                            } else {
                                Start-Sleep -Milliseconds 100
                            }
                        }
                        Write-Host ''
                        if ($answered) { $alPass = $sb.ToString(); $alSource = 'prompt' }
                        else { Write-Log 'no password typed (skipped or timed out) - trying an empty one' }
                    } catch {
                        Write-Log "could not read a password from the console: $($_.Exception.Message)"
                        $alPass = $null
                    }
                }
                if ($null -eq $alPass) { $alPass = ''; $alSource = 'empty-password-guess' }
            }
            Write-Log "arming autologon for '$alUser' (password from: $alSource)"
            try {
                $alOut = & $setal -User $alUser -Password $alPass 2>&1
                foreach ($l in @($alOut | Select-Object -Last 8)) { Write-Log "  $l" }
                $tr = @($alOut) | Where-Object { $_ -match '=== RESULT === armed=(\d)' } | Select-Object -Last 1
                if ($tr -match 'armed=1') {
                    $armed = $true
                    $script:Result.detail.autologon = 'armed'
                    Write-Log 'autologon armed and verified - this qube can come back on its own'
                } else {
                    $reason = if ($tr -match 'reason=([a-z-]+)') { $Matches[1] } else { 'unknown' }
                    $code = if ($tr -match 'win32=(\d+)') { ", win32 $($Matches[1])" } else { '' }
                    $script:Result.detail.autologon = "not-armed:$reason"
                    Write-Log "autologon NOT armed ($reason$code; the FAIL and cause lines above say why). Arm it with" 'WARN'
                    Write-Log '  guest\set-autologon.ps1 -Password ... (the Windows password, not a PIN), or the qube will' 'WARN'
                    Write-Log '  come back at a sign-in screen that dom0 does not display in seamless mode.' 'WARN'
                }
            } catch {
                Write-Log "autologon arming failed: $($_.Exception.Message) (non-fatal)" 'WARN'
                $script:Result.detail.autologon = "error: $($_.Exception.Message)"
            } finally {
                $alPass = $null
            }
        } else {
            Write-Log 'set-autologon.ps1 not in payload - autologon not armed' 'WARN'
            $script:Result.detail.autologon = 'not in payload'
        }
    }
    # A password that was PASSED and had no effect is not a WARN: the caller asked for an
    # unattended guest that comes back by itself and is getting one that may not. Recorded here,
    # acted on (Fail) by stage 2's tail once everything else is in place.
    if ($script:AutologonPasswordBound -and -not $NoAutologon -and -not $armed) {
        $script:AutologonArmFailed = "autologon was requested with -AutologonPassword but could not be armed ($($script:Result.detail.autologon))"
    }
    return $armed
}

# ---- POWEROFF-BEGIN
function Emit-ResultThenPowerOff {
    param([int]$ExitCode)
    $json = $script:Result | ConvertTo-Json -Depth 6 -Compress
    Write-Host '=== RESULT ==='
    Write-Host $json
    try { Add-Content -LiteralPath $script:LogFile -Value "=== RESULT === $json" -Encoding UTF8 } catch { }
    Write-MirrorLine "=== RESULT === $json"
    # Callers: every -Auto stage transition, and the end of a run started by hand that left the guest
    # with no display path (RESTART-TO-FINISH-NOTIFY). Nobody is watching a countdown on either, so a
    # 15 s dialog would be pure dead wait. The RESULT is already flushed to the log above, so go down
    # near-immediately; a 2 s margin just lets this process exit cleanly before the machine does.
    #
    # POWER OFF, NOT REBOOT - and this is load-bearing for DETERMINISM, not a style choice.
    # A Qubes HVM is configured `on_reboot=destroy` / `on_poweroff=destroy` (core-admin's
    # templates/libvirt/xen.xml), so a guest-initiated restart is SUPPOSED to leave the qube
    # Halted and let the caller start a fresh domain (that is where the PV bus binds on a base
    # that installed the PV drivers this boot). But `shutdown /r` does not reliably reach the
    # toolstack: on this guest, at the inter-stage reboot, the PV drivers are installed-but-not-
    # yet-bound and the reset arrives over the emulated ACPI/CF9 path, which the device model can
    # consume as an IN-PLACE machine reset WITHOUT signalling Xen. Measured across 14 win11 clean
    # installs, `/r` destroyed the domain 8 times (correct) and warm-reset it in place 6 times
    # (the leak) - and one of those warm resets stranded the guest with the emulated VGA already
    # gone, the PV bus never rebound, and no qrexec. `shutdown /s` has no in-device-model
    # equivalent: a poweroff request always terminates the domain (device-model shutdown ->
    # SHUTDOWN_poweroff -> on_poweroff=destroy), so the qube goes Halted EVERY time and the next
    # start is ALWAYS a fresh domain with the PV bus binding cleanly. The caller already has to
    # handle the Halt - it is the dominant outcome even with /r - so this removes the branch, it
    # does not add a requirement (prime-run restarts on Halt; qvm-create-windows-qube starts the
    # qube after the tools installer; an interactive Qubes user starts it from the Qube Manager).
    #
    # JUDGED, not fired and forgotten. shutdown.exe returns non-zero without acting - 1190 (a
    # shutdown is already scheduled), 1115/5 (denied during a shutdown transition) - and the exit
    # below would then leave the unattended flow at 'power-off promised, power-off not coming':
    # RESULT ok=true reboot_needed=true flushed, the resume task armed for a boot nobody triggers,
    # install.cmd gone. A failed request is a FAILURE the caller must see. Stderr is captured (a
    # native stderr line is a terminating error under ErrorActionPreference=Stop) and the exit
    # code is cleared first so a stale one is never judged (see Set-BootResume).
    # /f (force): close applications without warning. On -Auto this is an unattended install in session 0
    # on a freshly-imaged guest - there is no user work to lose and nothing that legitimately needs
    # to veto the transition, but a stuck app or a "you have unsaved work" prompt CAN block a
    # /s without /f indefinitely, which would strand the install exactly as a refused shutdown does.
    # On a run started by hand the guest has no display path by then, so such a prompt could not be
    # answered at all; work left unsaved in an open app is lost, as nothing can reach it before the
    # next start either.
    # NO FLUSH-AND-SETTLE HERE, AND THAT IS DELIBERATE (reverted 2026-09-10).
    # A flush + disk-settle wait used to sit at this point, added 2026-09-09 for a measured
    # "shutting down with writes in flight produces an unclean shutdown" (idle clean 3/3, loaded
    # UNCLEAN 3/3, both routes). THAT MEASUREMENT IS VOID: its probe read Kernel-Power 41/6008 over
    # a 20-minute unscoped look-back with no timestamps, 2 minutes after a hard-kill injection that
    # writes exactly one 41 and one 6008 - and all six loaded rounds printed exactly those two ids,
    # never four, so no round ever logged a marker of its own. Re-measured with each round scoped to
    # the guest's own clock: 0/6 loaded unclean across two load shapes, idle 0/6. It also could not
    # have been the mechanism claimed - a write xenvbd has ACKED cannot be lost while dom0 lives.
    #
    # It is removed rather than merely disarmed because it is a SUSPECT in the defect that IS real:
    # this transition runs on the EMULATED IDE disk (no PV driver at stage 1; xenvbd binds only at
    # the next start), and the captured install stall is guest vCPUs blocked in wait_for_io while
    # QEMU's main loop sits in a long synchronous operation - which a forced flush is exactly the
    # shape of. So the "cheap insurance" was insurance against nothing, bought in the one place it
    # could plausibly cost something. See findings/issues.md, guest-stability, Class A.

    $global:LASTEXITCODE = $null
    try { & shutdown.exe /s /f /t 2 /c 'Qubes Windows Tools setup' 2>&1 | Out-Null } catch { }
    if ($LASTEXITCODE -ne 0) {
        $msg = ("shutdown.exe /s /f was REFUSED (rc '$LASTEXITCODE') - the guest is NOT powering off on its own. " +
                'Another shutdown may already be scheduled, or the request was denied. The resume task ' +
                'stays armed: starting this qube again resumes the install; until then it is stalled.')
        Write-Log $msg 'FATAL'
        $script:Result.ok = $false
        $script:Result.error = $msg
        $script:Result.detail.shutdown_rc = $LASTEXITCODE
        # THIS GUEST STAYS UP, so the hold on QrexecAgent ends here (docs/ADR-boot.md 2): the skip before this power-off left it
        # stopped on the promise of a next boot that is not coming. Started and observed before the second trailer, so it is in it.
        [void](Start-HeldQrexecAgent -Site 'power-off-refused')
        # Second RESULT trailer on purpose: a consumer reading the LAST trailer sees the failure.
        Emit-Result 1
    }
    exit $ExitCode
}
# ---- POWEROFF-END

# --------------------------------------------------------------------- IDD device lookup
function Get-IddPnpDevices {
    param([Parameter(Mandatory)][string[]]$HardwareId)
    # ALL nodes carrying the hardware id. Win32_PnPEntity rather than Get-PnpDevice:
    # ConfigManagerErrorCode is a first-class property there, and the bind poll is exactly a
    # wait for it to reach 0.
    # $HardwareId is a LIST since 4.3.31: the IDD's hardware id was rebranded to
    # root\qubesidd, and a guest installed before 4.3.31 keeps its node on the legacy
    # root\iddsampledriver id (the shipped INF declares BOTH, so one package serves either).
    # "Does this guest have an IDD node?" must ask about the family, never about one id - by
    # one id an upgraded guest reads as having none, and the caller then creates a SECOND node
    # beside the live one.
    return @(Get-CimInstance Win32_PnPEntity -ErrorAction SilentlyContinue |
        Where-Object { $_.HardwareID -and (@($_.HardwareID) | Where-Object { $HardwareId -contains $_ }) })
}

function Get-IddPnpDevice {
    param([Parameter(Mandatory)][string[]]$HardwareId, [string]$InstanceId = '')
    # With -InstanceId: THAT node, or nothing. Without it, the first node by hardware id - which
    # is arbitrary when two exist, and two DO exist on a re-run over a broken node whose removal
    # was deferred to the reboot: the bind wait then watched the old dead node while the new one
    # was healthy, and the fail branch tore both down. The create path passes the instance id it
    # created; the reuse path passes the healthy one it found.
    $all = Get-IddPnpDevices -HardwareId $HardwareId
    if ($InstanceId) { return ($all | Where-Object { $_.PNPDeviceID -eq $InstanceId } | Select-Object -First 1) }
    return ($all | Select-Object -First 1)
}

# ------------------------------------------------------- readiness waits before msiexec
# The -Auto resume task is ONSTART +30 s: a timer, not a readiness signal. On a slow first boot
# of a clone the machine is still in post-boot servicing (CBS finishing a pending operation) or
# Windows Installer is mid-reconfiguration when it fires, and msiexec then returns 1618 - which was a
# Fail, inside a SYSTEM task nobody watches, with the resume task already gone. These two waits
# turn the timer into the concrete conditions the /DELAY comment names; the delay stays as the
# floor for Task Scheduler itself (30 s, see Set-BootResume). Called at stage-2 entry, so the
# uninstall-first msiexec /x and vc_redist are covered too, and again right before msiexec /i.
function Wait-PnpSettled {
    param([int]$TimeoutSec = 300)
    # CMP_WaitNoPendingInstallEvents blocks until PnP has no device installs in flight - exactly
    # "PnP settled". 0 = WAIT_OBJECT_0, 0x102 = WAIT_TIMEOUT.
    try {
        if (-not ('QwtCfgMgr' -as [type])) {
            Add-Type @'
using System; using System.Runtime.InteropServices;
public static class QwtCfgMgr {
    [DllImport("cfgmgr32.dll")] public static extern uint CMP_WaitNoPendingInstallEvents(uint dwTimeout);
}
'@
        }
        $rc = [QwtCfgMgr]::CMP_WaitNoPendingInstallEvents([uint32]($TimeoutSec * 1000))
        if ($rc -eq 0) { Write-Log 'PnP: no pending device installs'; return $true }
        Write-Log "PnP still has pending device installs after $TimeoutSec s (rc $rc) - continuing anyway" 'WARN'
        $script:Result.detail.pnp_settle = "timeout rc=$rc"
        return $false
    } catch {
        Write-Log "could not wait for PnP to settle: $($_.Exception.Message) - continuing without that check" 'WARN'
        $script:Result.detail.pnp_settle = "unavailable: $($_.Exception.Message)"
        return $false
    }
}

# ---- QWT-GATE-BEGIN (pure classifier; tools/tests/private-disk-gate-selftest.sh extracts this block verbatim) ----
function Classify-PrivateDiskState {
    # THE STOCK PRECONDITION, MADE EXPLICIT. The MSI's deferred PreparePrivateImg runs upstream's
    # 8-line prepare-private-img.ps1: ONE cold `Get-Disk -Number 1`, and only if that disk's
    # FriendlyName is 'XENSRC PVDISK' or 'QEMU HARDDISK' AND its PartitionStyle is RAW does it
    # Initialize-Disk + New-Volume -DriveLetter Q. Otherwise it does NOTHING, prints nothing, and
    # the action is Return="ignore" (Package.wxs:74) so msiexec reports success regardless. Measured
    # 2026-09-16: 4 of 28 clean Win10 installs finished with no Q: that way, 3 of them graded ok:true.
    # The stock script also cannot tell the private disk from the VOLATILE one - both are RAW and
    # both are 'QEMU HARDDISK' on the emulated path the action runs on - so a volatile disk at #1
    # would be formatted as Q: and every user profile lost at the next reboot, with Q: present and
    # every check green. That has never been observed; it is a consequence of the same defect.
    #
    # This function decides, from a disk table, whether launching msiexec is SAFE. It selects and
    # formats NOTHING. It returns one of:
    #   READY-Q-PRESENT     Q: already exists (upgrade/reinstall); the stock action correctly no-ops
    #   READY               disk #1 is the private disk, RAW, correctly named - stock will succeed
    #   READY-SERIAL-UNKNOWN #1 is RAW + correctly named but its serial matches neither list, so the
    #                       volatile cross-check cannot be applied; stock's precondition holds, so
    #                       proceed - and LOG the serial, because a production QEMU may name them
    #                       differently and refusing here would be a false red of our own making
    #   NOT-READY           no disk #1 yet, or #1 is held by something else and the private disk is
    #                       not enumerated at all - WAIT (an arrival can still fix this)
    #   MISNUMBERED         the private disk IS enumerated, RAW, at some other number - waiting
    #                       cannot renumber it; refuse, and the table is the evidence
    #   VOLATILE-AT-1       the volatile disk holds #1 - stock would format the EPHEMERAL disk as Q:
    #   NONRAW-AT-1         the private disk holds #1 but is not RAW and Q: does not exist - stock
    #                       would skip; waiting cannot change a partition style
    #   WRONGNAME-AT-1      the private disk holds #1, RAW, but with a name stock would not match
    #
    # DISK IDENTITY, and why it is by SERIAL and not by -Number or by size: Qubes attaches the three
    # volumes in a fixed order (root, private, volatile). QEMU's emulated IDE serials encode that
    # order as QM00001/QM00002/QM00003, and the PV path exposes it as serial 0000/0001/0002 (Target
    # 0/1/2). Both forms were MEASURED by DISKPROBE across every clean and upgrade run on record
    # (emulated: private = 'QEMU HARDDISK' sn QM00002; PV: 'XENSRC PVDISK' sn 0001). A selector keyed
    # on the PV form alone (bd1af0f) was reverted because the install runs on the EMULATED path
    # where those identifiers do not exist; keying on size was rejected because private-volume size
    # is a per-qube setting (2 GiB default, 20 GiB on this rig). The serial lists are parameters so
    # the assumption is visible and overridable, not buried.
    param(
        [object[]]$Disks,
        [bool]$QPresent,
        [string[]]$StockNames      = @('XENSRC PVDISK', 'QEMU HARDDISK'),
        [string[]]$PrivateSerials  = @('QM00002', '0001'),
        [string[]]$VolatileSerials = @('QM00003', '0002')
    )
    # Every return carries 'priv' (possibly $null) so a caller under Set-StrictMode 2+ never touches a
    # missing key (review 2026-09-16, C6).
    if ($QPresent) { return @{ state = 'READY-Q-PRESENT'; why = 'Q: already exists (upgrade/reinstall) - nothing to prepare'; priv = $null } }
    $Disks = @($Disks)
    $d1 = @($Disks | Where-Object { [int]$_.Number -eq 1 }) | Select-Object -First 1
    # A disk with no Number yet is not "elsewhere", it is not enumerated - wait for it, do not refuse.
    # Ordered by Number so a duplicate serial (two views of one backing disk) resolves deterministically (B3).
    $privRawElsewhere = @($Disks | Where-Object {
        $null -ne $_.Number -and [int]$_.Number -ne 1 -and $PrivateSerials -contains "$($_.SerialNumber)".Trim() -and "$($_.PartitionStyle)" -eq 'RAW' } | Sort-Object { [int]$_.Number })
    if ($null -eq $d1) {
        if ($privRawElsewhere.Count -gt 0) {
            # Review A1: this return used to carry no 'priv', so the wrapper REFUSED the one shape the
            # register names as facet (a) - "disk #1 absent at the instant" with the private already there.
            $p = $privRawElsewhere[0]
            return @{ state = 'MISNUMBERED'; why = "no disk #1, and the private disk (sn '$($p.SerialNumber)') is RAW at #$($p.Number) - the wrapper prepares it there"; disk1 = $null; priv = $p }
        }
        return @{ state = 'NOT-READY'; why = 'no disk #1 enumerated yet'; priv = $null }
    }
    $sn     = "$($d1.SerialNumber)".Trim()
    $nameOk = $StockNames -contains "$($d1.FriendlyName)"
    $raw    = ("$($d1.PartitionStyle)" -eq 'RAW')
    # 'priv' = the RAW private disk WE can prepare, whenever the table proves which one it is. The
    # caller creates Q: on it itself (Initialize-Disk + New-Volume, exactly stock's two calls) BEFORE
    # msiexec, so stock's positional action becomes a no-op in every state below - the clean install
    # then looks to the MSI exactly like the upgrade path, which works. That is what makes the 14%
    # case INSTALL instead of merely refuse: the wrapper never depends on stock's cold `-Number 1`.
    if ($VolatileSerials -contains $sn) {
        $p = if ($privRawElsewhere.Count -gt 0) { $privRawElsewhere[0] } else { $null }
        if ($null -eq $p) {
            # Review A2: with the private not enumerated yet this used to refuse at once. Now that the
            # wrapper prepares by serial, a volatile at #1 is only a defect if the private never appears -
            # the same reasoning that makes "stick at #1, private not enumerated" a bounded WAIT.
            return @{ state = 'NOT-READY'; why = "disk #1 is the VOLATILE disk (sn '$sn') and the private disk is not enumerated yet - waiting for it (nothing will be formatted at #1)"; disk1 = $d1; priv = $null }
        }
        return @{ state = 'VOLATILE-AT-1'; why = "disk #1 is the VOLATILE disk (sn '$sn', $([math]::Round($d1.Size/1GB,1))GB, $($d1.PartitionStyle)); the private disk (sn '$($p.SerialNumber)') is RAW at #$($p.Number) and the wrapper prepares it THERE - #1 is never touched"; disk1 = $d1; priv = $p }
    }
    if ($PrivateSerials -contains $sn) {
        if ($nameOk -and $raw) { return @{ state = 'READY'; why = "disk #1 is the private disk (sn '$sn'), RAW, named '$($d1.FriendlyName)'"; disk1 = $d1; priv = $d1 } }
        if (-not $raw) { return @{ state = 'NONRAW-AT-1'; why = "disk #1 is the private disk (sn '$sn') but PartitionStyle=$($d1.PartitionStyle), not RAW, and Q: does not exist - a partition table we did not put there; refusing to format it (if it carries the 'Qubes Private Image' volume under another letter, Set-Partition -NewDriveLetter Q is the recovery)"; disk1 = $d1; priv = $null } }
        return @{ state = 'WRONGNAME-AT-1'; why = "disk #1 is the private disk (sn '$sn'), RAW, but named '$($d1.FriendlyName)' - identity is by serial, so the wrapper prepares it"; disk1 = $d1; priv = $d1 }
    }
    # #1 is something else: a prime stick ('QEMU QEMU HARDDISK'), the root, or an unknown serial scheme.
    if ($privRawElsewhere.Count -gt 0) {
        $p = $privRawElsewhere[0]
        return @{ state = 'MISNUMBERED'; why = "disk #1 is '$($d1.FriendlyName)' sn '$sn' ($($d1.PartitionStyle)), while the private disk (sn '$($p.SerialNumber)') is RAW at #$($p.Number) - the wrapper prepares it there"; disk1 = $d1; priv = $p }
    }
    if ($nameOk -and $raw) {
        # ONLY when the scheme is genuinely unknown for the WHOLE table. Review 2026-09-16 (A2): with
        # root QM00001 at #0, an extra RAW 'QEMU HARDDISK' with an unlisted serial at #1, and the
        # private disk not yet enumerated, this branch returned READY-SERIAL-UNKNOWN and msiexec
        # would have formatted the extra disk as Q: - the exact wrong-disk outcome the header says
        # this prevents. If ANY disk in the table carries a known private/volatile/root serial, the
        # scheme is known, #1 is an interloper, and the right answer is to WAIT for the private disk.
        $knownSerials = @($PrivateSerials) + @($VolatileSerials) + @('QM00001', '0000')
        $schemeKnown = @($Disks | Where-Object { $knownSerials -contains "$($_.SerialNumber)".Trim() }).Count -gt 0
        if ($schemeKnown) {
            return @{ state = 'NOT-READY'; why = "disk #1 is RAW and named '$($d1.FriendlyName)' but its serial '$sn' is unlisted while sibling disks use the known scheme - an interloper at #1; waiting for the private disk to enumerate"; disk1 = $d1; priv = $null }
        }
        # The stock action is DROPPED from the MSI build (packaging/patch-installer-drop-prepareprivateimg.ps1),
        # so on an unrecognised serial scheme the wrapper does exactly what stock did: prepare disk #1 when it
        # is RAW and stock-named. No better than stock there (the volatile cross-check cannot apply), no worse,
        # and the serial is logged so the scheme can be added.
        return @{ state = 'READY-SERIAL-UNKNOWN'; why = "disk #1 is RAW and named '$($d1.FriendlyName)' and NO disk in the table matches a known serial scheme - preparing #1 as stock would have; volatile cross-check NOT applied; record serial '$sn'"; disk1 = $d1; priv = $d1 }
    }
    return @{ state = 'NOT-READY'; why = "disk #1 is '$($d1.FriendlyName)' sn '$sn' ($($d1.PartitionStyle)) and the private disk is not enumerated yet"; disk1 = $d1; priv = $null }
}
# ---- QWT-GATE-END ----

function Wait-PrivateDiskReady {
    # EVENT-DRIVEN, NOT A TIMER, WITH A BOUNDED BACKSTOP - and it never proceeds on hope. Before
    # msiexec is allowed to run, the disk table must satisfy the stock precondition above. It waits
    # ONLY for the one state a wait can fix (NOT-READY: the private disk has not been enumerated
    # yet), wakes on MSFT_StorageEvent - the Storage Management Provider's own change notification,
    # i.e. the exact layer Get-Disk reads, so its firing means the view the stock script queries has
    # changed - re-checks the ACTUAL condition after every wake (an event is a wake-up, not an
    # answer), and Fails loudly with the full table at the deadline. Every other non-READY state is
    # refused IMMEDIATELY with the table: waiting cannot renumber a disk or change a partition style,
    # and the table at that instant is precisely the evidence four failures never produced.
    #
    # Check-first, then subscribe: an arrival event never fires for a disk that is already there.
    # Subscription failure degrades to a bounded poll and SAYS SO; it never becomes a silent skip.
    param([int]$TimeoutSec = 120)
    $t0 = Get-Date; $events = 0; $src = 'QwtStorageEvent'; $subscribed = $false; $checks = 0
    $dump = {
        param($tag, $disks)
        foreach ($d in @($disks | Sort-Object Number)) {
            # IsOffline / IsReadOnly / OperationalStatus too (review C5): an Initialize-Disk that fails on an
            # offline or read-only disk must be explicable from the table, not a mystery.
            Write-Log ("DISKGATE[{0}]: #{1} '{2}' {3}GB style={4} bus={5} sn='{6}' offline={7} ro={8} op={9} loc='{10}'" -f $tag,
                       $d.Number, $d.FriendlyName, [math]::Round($d.Size/1GB, 1), $d.PartitionStyle, $d.BusType, $d.SerialNumber,
                       $d.IsOffline, $d.IsReadOnly, $d.OperationalStatus, $d.Location)
        }
        # AutomationNull arriving through param() becomes a literal $null, and @($null).Count is 1 -
        # so the old `@($disks).Count -eq 0` could never fire on the live path (review 2026-09-16).
        if ($null -eq $disks -or @($disks).Count -eq 0) { Write-Log "DISKGATE[$tag]: Get-Disk returned NO disks" }
    }
    $snap = {
        try { Update-HostStorageCache -ErrorAction SilentlyContinue } catch { }
        @(Get-Disk -ErrorAction SilentlyContinue)
    }
    try {
        # Q: ALREADY THERE = nothing to gate, and no disk table to fetch. Every upgrade and reinstall
        # takes this exit; the Get-Disk + cache refresh below costs ~4 s on this rig's guests, so
        # asking the cheap question first keeps the short-cycle path as fast as it was.
        if (Test-Path -LiteralPath 'Q:\') {
            Write-Log 'private-disk gate: Q: already present (upgrade/reinstall) - the stock action will correctly no-op; gate skipped'
            $script:Result.detail.private_disk_gate = 'READY-Q-PRESENT t=0s checks=0 events=0'
            return $true
        }
        # First look BEFORE subscribing. If it is already fine, no subscription is ever made.
        $disks = & $snap; $checks++
        $c = Classify-PrivateDiskState -Disks $disks -QPresent $false
        if ($c.state -notlike 'READY*' -and $c.state -eq 'NOT-READY') {
            try {
                Register-CimIndicationEvent -Namespace 'root/Microsoft/Windows/Storage' -ClassName 'MSFT_StorageEvent' `
                    -SourceIdentifier $src -ErrorAction Stop | Out-Null
                $subscribed = $true
                Write-Log 'private-disk gate: not ready - subscribed to MSFT_StorageEvent (event-driven; a 5 s re-check is the backstop)'
            } catch {
                Write-Log "private-disk gate: could not subscribe to MSFT_StorageEvent ($($_.Exception.Message)) - falling back to a bounded 5 s poll, which is a POLL and is logged as one" 'WARN'
            }
        }
        while ($true) {
            $el = [int]((Get-Date) - $t0).TotalSeconds
            # PREPARE IT OURSELVES whenever the table proves which disk is the private one. Asserting
            # the precondition only helps when the trigger is "not enumerated yet"; when something
            # else holds #1 (a prime stick, the root, the volatile) no wait makes stock's `-Number 1`
            # right, and even on the READY path stock re-reads the table ~6 s later in another
            # process. Creating Q: here - the same two calls stock makes, on the disk identified by
            # serial - makes stock's action a no-op in every one of those states, exactly as it is on
            # the upgrade path. NONRAW refuses (data we did not put there); unknown scheme leaves it
            # to stock. Owner 2026-09-16: "why is the most important issue NOT solved?" - this is why.
            if ($c.priv -and $c.state -in @('READY', 'READY-SERIAL-UNKNOWN', 'MISNUMBERED', 'VOLATILE-AT-1', 'WRONGNAME-AT-1')) {
                & $dump "prepare-$($c.state)" $disks
                $p = $c.priv
                $pSn = "$($p.SerialNumber)".Trim()
                Write-Log "private-disk gate: $($c.state) after ${el}s - preparing Q: on disk #$($p.Number) (sn '$pSn', $([math]::Round($p.Size/1GB,1))GB, RAW) ourselves, before msiexec"
                $touched = $false   # set only once Initialize-Disk has been ISSUED on a re-verified disk; the cleanup below keys on it
                try {
                    # RE-ASSERT AT THE INSTANT OF THE WRITE (review B2). Everything below binds by -Number, and
                    # $p came from a snapshot; disk numbers of present disks do not shift, but a Clear-Disk on a
                    # wrong number would be unrecoverable, so the identity is read again from the live table and
                    # the write refuses on any mismatch. Also bring the disk online/writable first: a SAN policy
                    # can leave a non-boot disk offline and Initialize-Disk then throws 'disk is offline' (C5).
                    $now = Get-Disk -Number $p.Number -ErrorAction Stop
                    $nowSn = "$($now.SerialNumber)".Trim()
                    if ($nowSn -ne $pSn -or "$($now.PartitionStyle)" -ne 'RAW') {
                        throw "disk #$($p.Number) changed under us: now sn '$nowSn' style $($now.PartitionStyle), expected sn '$pSn' RAW - not writing"
                    }
                    if ($now.IsOffline)  { Set-Disk -Number $p.Number -IsOffline $false -ErrorAction Stop; Write-Log "  disk #$($p.Number) brought online" }
                    if ($now.IsReadOnly) { Set-Disk -Number $p.Number -IsReadOnly $false -ErrorAction Stop; Write-Log "  disk #$($p.Number) made writable" }
                    $touched = $true
                    Initialize-Disk -Number $p.Number -PartitionStyle GPT -PassThru -ErrorAction Stop | Out-Null
                    $vol = New-Volume -DiskNumber $p.Number -DriveLetter Q -FriendlyName 'Qubes Private Image' -FileSystem NTFS -ErrorAction Stop
                    # VERIFY, WITH A BOUNDED RE-CHECK (review C4): a read-back that lags the SMP by a moment must not
                    # turn a GOOD prepare into a Fail - and since the cleanup below can Clear-Disk, into a wipe.
                    $onDisk = $null
                    for ($vtry = 0; $vtry -lt 4; $vtry++) {
                        $onDisk = try { [int](Get-Partition -DriveLetter Q -ErrorAction Stop).DiskNumber } catch { $null }
                        if ((Test-Path -LiteralPath 'Q:\') -and $null -ne $onDisk -and $onDisk -eq [int]$p.Number) { break }
                        Start-Sleep -Seconds 2
                    }
                    if (-not (Test-Path -LiteralPath 'Q:\') -or $null -eq $onDisk -or $onDisk -ne [int]$p.Number) {
                        throw "Q: is $(if (Test-Path -LiteralPath 'Q:\') { "present but on disk #$onDisk" } else { 'absent' }) after New-Volume on disk #$($p.Number) (re-checked 4x over 6 s)"
                    }
                    Write-Log "private-disk gate: Q: created on disk #$($p.Number) ($([math]::Round($vol.Size/1GB,2))GB $($vol.FileSystemType)); the MSI carries no private-image action any more (dropped at build time)"
                    # An unrecognised serial scheme means the volatile cross-check could not be applied - the one
                    # BLIND format the wrapper can perform. It is stock parity, but it must be VISIBLE to the grader
                    # (review B1): the WARN prefix is what result-flags.py and the final ok= write key on.
                    $gatePrefix = if ($c.state -eq 'READY-SERIAL-UNKNOWN') { 'WARN PREPARED-' } else { 'PREPARED-' }
                    $script:Result.detail.private_disk_gate = "${gatePrefix}$($c.state) disk=$($p.Number) sn=$pSn t=${el}s checks=$checks events=$events"
                    $script:Result.detail.private_disk_prepared_by = 'wrapper'
                    if ($c.state -eq 'READY-SERIAL-UNKNOWN') { Write-Log "private-disk gate: prepared disk #1 on an UNRECOGNISED serial scheme (sn '$pSn') - the volatile cross-check could not be applied; add this scheme to the serial lists" 'WARN' }
                    return $true
                } catch {
                    $why = $_.Exception.Message
                    # LEAVE IT RECOVERABLE - but only touch what we touched. If Initialize-Disk was issued and
                    # New-Volume did not complete, the disk is GPT with no volume and the next attempt would refuse
                    # it as NONRAW-AT-1. Return it to RAW, best effort, ONLY if (a) we issued the write on the
                    # re-verified disk ($touched) and (b) Q: did not land on it. A failure before $touched - the
                    # re-assert, Set-Disk - leaves the disk exactly as found. The Fail keeps the original reason.
                    $restored = 'not attempted (nothing was written)'
                    if ($touched) {
                        try {
                            $qOn = try { [int](Get-Partition -DriveLetter Q -ErrorAction Stop).DiskNumber } catch { $null }
                            if ($null -eq $qOn -or $qOn -ne [int]$p.Number) {
                                $again = Get-Disk -Number $p.Number -ErrorAction Stop
                                if ("$($again.SerialNumber)".Trim() -ne $pSn) { throw "disk #$($p.Number) is now sn '$($again.SerialNumber)', not '$pSn' - NOT clearing it" }
                                Clear-Disk -Number $p.Number -RemoveData -RemoveOEM -Confirm:$false -ErrorAction Stop
                                $restored = "disk #$($p.Number) (sn '$pSn') returned to RAW"
                            } else { $restored = "Q: is on disk #$qOn - left as is" }
                        } catch { $restored = "could not return disk #$($p.Number) to RAW: $($_.Exception.Message)" }
                    }
                    Write-Log "private-disk gate: prepare failed ($why); cleanup: $restored" 'ERROR'
                    if ($NoMoveUsers) {
                        # Recovery mode tolerates an absent private image (the post-msiexec check does too); a failed
                        # prepare there is a flagged WARN, not a refusal, consistent with the other -NoMoveUsers
                        # degradations (review C3). The flag still turns the final ok= false.
                        Write-Log "private-disk gate: -NoMoveUsers is recovery mode - PROCEEDING without Q: after the failed prepare" 'WARN'
                        $script:Result.detail.private_disk_gate = "WARN PREPARE-FAILED-$($c.state) (NoMoveUsers) disk=$($p.Number) t=${el}s: $why; cleanup: $restored"
                        return $false
                    }
                    $script:Result.detail.private_disk_gate = "FAIL PREPARE-$($c.state) disk=$($p.Number) t=${el}s: $why; cleanup: $restored"
                    Fail ("private-disk gate: could not create Q: on the private disk #$($p.Number) (sn '$pSn'): $why. " +
                          "Cleanup: $restored. Refusing to run msiexec into a guest whose private volume cannot be prepared. The DISKGATE lines above are the table.")
                }
            }
            if ($c.state -like 'READY*') {
                & $dump 'ready' $disks
                Write-Log "private-disk gate: $($c.state) after ${el}s ($checks check(s), $events storage event(s)) - $($c.why)" $(if ($c.state -eq 'READY-SERIAL-UNKNOWN') { 'WARN' } else { 'INFO' })
                $script:Result.detail.private_disk_gate = "$($c.state) t=${el}s checks=$checks events=$events"
                return $true
            }
            if ($c.state -ne 'NOT-READY') {
                & $dump $c.state $disks
                # -NoMoveUsers is documented "recovery use only" - the mode for a guest whose disk state
                # is already odd, and the post-msiexec Q: check deliberately tolerates an absent private
                # image there. Refusing here would take recovery mode away exactly when it is needed
                # (review 2026-09-16, B1). VOLATILE-AT-1 still refuses: an ephemeral Q: with
                # LogDir=Q:\Qubes Logs is a defect whether or not profiles land on it.
                if ($NoMoveUsers -and $c.state -ne 'VOLATILE-AT-1') {
                    Write-Log ("private-disk gate: $($c.state) ($($c.why)) - PROCEEDING because -NoMoveUsers is recovery mode; " +
                               'the stock action may silently skip and Q: may be absent afterwards, which that mode tolerates') 'WARN'
                    $script:Result.detail.private_disk_gate = "WARN $($c.state) (NoMoveUsers) t=${el}s checks=$checks events=$events"
                    return $false
                }
                $script:Result.detail.private_disk_gate = "FAIL $($c.state) t=${el}s checks=$checks events=$events"
                Fail ("private-disk gate: REFUSING to run msiexec - $($c.state): $($c.why). The stock PreparePrivateImg " +
                      "would have $(if ($c.state -eq 'VOLATILE-AT-1') { 'formatted the VOLATILE disk as Q: and lost every profile at the next reboot' } else { 'silently done nothing and the install would have graded ok:true with no Q:' }). " +
                      'The DISKGATE lines above are the disk table a few seconds BEFORE the action would have read it, from this process - ' +
                      'the closest evidence yet, not the decision instant itself.')
            }
            if ($el -ge $TimeoutSec) {
                & $dump 'deadline' $disks
                if ($NoMoveUsers) {
                    Write-Log "private-disk gate: private disk not ready after ${TimeoutSec}s - PROCEEDING because -NoMoveUsers is recovery mode" 'WARN'
                    $script:Result.detail.private_disk_gate = "WARN NOT-READY-deadline (NoMoveUsers) t=${el}s checks=$checks events=$events"
                    return $false
                }
                $script:Result.detail.private_disk_gate = "FAIL NOT-READY t=${el}s checks=$checks events=$events"
                Fail ("private-disk gate: the private disk never became RAW disk #1 within ${TimeoutSec}s ($($c.why); $checks checks, $events storage events). " +
                      'A guest that cannot present its private volume in that time is not one to install onto. The DISKGATE lines above are the table at the deadline.')
            }
            if ($subscribed) {
                $ev = Wait-Event -SourceIdentifier $src -Timeout 5
                if ($null -ne $ev) {
                    $events++
                    Get-Event -SourceIdentifier $src -ErrorAction SilentlyContinue | Remove-Event -ErrorAction SilentlyContinue
                }
            } else {
                Start-Sleep -Seconds 5
            }
            $disks = & $snap; $checks++
            $c = Classify-PrivateDiskState -Disks $disks -QPresent (Test-Path -LiteralPath 'Q:\')
        }
    } finally {
        if ($subscribed) {
            Unregister-Event -SourceIdentifier $src -ErrorAction SilentlyContinue
            Get-Event -SourceIdentifier $src -ErrorAction SilentlyContinue | Remove-Event -ErrorAction SilentlyContinue
        }
    }
}

function Wait-WindowsInstallerIdle {
    param([int]$TimeoutSec = 600)
    # msiexec holds Global\_MSIExecute for the duration of an install; while it can be opened,
    # another installation is in progress and ours would return 1618.
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    $waited = $false
    while ($true) {
        $busy = $false
        try {
            $mx = [System.Threading.Mutex]::OpenExisting('Global\_MSIExecute')
            $mx.Close()
            $busy = $true
        } catch { $busy = $false }   # cannot be opened = not held = idle (or no access, treated as idle)
        if (-not $busy) { break }
        if (-not $waited) { Write-Log 'another Windows Installer operation is in progress (Global\_MSIExecute held) - waiting for it' 'WARN'; $waited = $true }
        if ((Get-Date) -ge $deadline) {
            Write-Log "Windows Installer still busy after $TimeoutSec s" 'WARN'
            return $false
        }
        Start-Sleep -Seconds 5
    }
    if ($waited) { Write-Log 'Windows Installer is idle now' }
    return $true
}

function Get-QwtFeatureStates {
    # Windows Installer's own record of each feature's state for an installed product:
    # INSTALLSTATE_LOCAL = 3, ABSENT = 2, UNKNOWN = -1 (product/feature not known). This is the
    # outcome, as opposed to the ADDLOCAL we asked for.
    param([Parameter(Mandatory)][string]$ProductCode, [Parameter(Mandatory)][string[]]$Features)
    $states = [ordered]@{}
    $wi = New-Object -ComObject WindowsInstaller.Installer
    foreach ($f in $Features) {
        $states[$f] = [int]$wi.GetType().InvokeMember('FeatureState', 'GetProperty', $null, $wi, @($ProductCode, $f))
    }
    return $states
}

# ------------------------------------------------------------- MSI feature table (ADDLOCAL)
# THE SINGLE SOURCE for which MSI features this installer requests and which switch omits each.
# Stage 2 builds ADDLOCAL from it, and packaging/make-setup.ps1 reads this very assignment (by
# AST, at package build time) to generate MANIFEST.json installs.msi_features - so the shipped,
# hash-verified manifest cannot say anything other than what the code does. It did once: the
# manifest was a hand-written list that kept claiming PvDriversDisk and MoveUsers were never
# installed for weeks after both became default, misdirecting a 0x7B / profile-on-root triage
# from the package's own record. A row here with no such switch means the feature is always on.
# Keep every row a constant literal: make-setup.ps1 evaluates it with SafeGetValue and fails the
# build on anything else, rather than shipping a manifest it could not derive.
$script:MsiFeatureTable = @(
    @{ Feature = 'PvDriversCore';    OptOut = '' },
    @{ Feature = 'Core';             OptOut = '' },
    @{ Feature = 'Gui';              OptOut = '' },
    @{ Feature = 'PvDriversNetwork'; OptOut = 'NoPvNetwork' },
    @{ Feature = 'PvDriversDisk';    OptOut = 'NoPvDisk' },
    @{ Feature = 'MoveUsers';        OptOut = 'NoMoveUsers' }
)

# APP EXECUTION ALIASES THAT MoveUsers TURNED INTO DIRECTORIES - repaired by guest/repair-aliases.ps1 (its header has the
# defect and the measurement), from the payload, on every install and upgrade. The same script is what
# `qwt-ng repair-aliases <qube>` runs once in an AppVM made before its template was upgraded. Its lines are logged as
# data; its exit code (0 all rewritten, 1 not) sets the level.
function Repair-QwtAppExecAliases {
    param([Parameter(Mandatory)][string]$Root)
    $s = Join-Path $Root 'repair-aliases.ps1'
    if (-not (Test-Path -LiteralPath $s)) { Write-Log 'app execution aliases: repair-aliases.ps1 is not in the payload - not repaired' 'WARN'; return }
    $out = @(); $global:LASTEXITCODE = $null
    try { $out = @(& powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $s 2>&1); $rc = $LASTEXITCODE } catch { $rc = $null; $out = @("$($_.Exception.Message)") }
    $level = 'WARN'; if ($rc -eq 0) { $level = 'INFO' }
    foreach ($l in $out) { Write-Log "app execution aliases: $l" $level }
    if ($rc -ne 0) { Write-Log "app execution aliases: repair-aliases.ps1 exit code '$rc'" 'WARN' }
}

# WINGET FOR SYSTEM. Owner 2026-12-16, of `qvm-run -u SYSTEM <vm> 'for /d %i in (...WindowsApps\...) do "%i\winget.exe" ...'`:
# «thats fucking ugly as fuck. fix the path instead». `winget` is an app execution alias, a file in each user's
# %LOCALAPPDATA%\Microsoft\WindowsApps; SYSTEM has none, so dom0's `qvm-run -u SYSTEM` (admin rights, which
# `--scope machine` needs on winget 1.9) could reach winget only by the versioned package folder. So a winget.cmd in
# its own folder goes on the machine Path: an account with the alias runs the alias, SYSTEM runs App Installer's
# winget.exe from its newest x64 folder - the same image path ADR-updater 18 point 7's relay identifies winget by.
# Services read the machine Path at boot, so `qvm-run -u SYSTEM <vm> 'winget ...'` works from the next start.
# On a TemplateVM the relay serves this SYSTEM winget by ADR-updater 18 point 7's LocalSystem clause: SYSTEM has no
# App Installer registration, so its winget carries no package identity.
$script:WingetShimDir = 'C:\Program Files\Qubes Tools\path'
function Install-QwtSystemWinget {
    $shim = @(
        '@echo off',
        'rem Qubes Windows Tools: winget for every account, SYSTEM included (dom0: qvm-run -u SYSTEM <vm> "winget ...").',
        'if exist "%LOCALAPPDATA%\Microsoft\WindowsApps\winget.exe" (',
        '  "%LOCALAPPDATA%\Microsoft\WindowsApps\winget.exe" %*',
        '  exit /b',
        ')',
        'set "QWT_WINGET="',
        'for /f "delims=" %%i in (''dir /b /ad /o:d "%ProgramFiles%\WindowsApps\Microsoft.DesktopAppInstaller_*_x64__8wekyb3d8bbwe" 2^>nul'') do if exist "%ProgramFiles%\WindowsApps\%%i\winget.exe" set "QWT_WINGET=%ProgramFiles%\WindowsApps\%%i\winget.exe"',
        'if not defined QWT_WINGET (',
        '  echo winget: App Installer ^(Microsoft.DesktopAppInstaller^) is not installed in this Windows 1>&2',
        '  exit /b 9009',
        ')',
        '"%QWT_WINGET%" %*'
    ) -join "`r`n"
    try {
        New-Item -ItemType Directory -Force -Path $script:WingetShimDir | Out-Null
        [IO.File]::WriteAllText((Join-Path $script:WingetShimDir 'winget.cmd'), $shim + "`r`n", [Text.Encoding]::ASCII)
        $k = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey('SYSTEM\CurrentControlSet\Control\Session Manager\Environment', $true)
        try {
            $cur = [string]$k.GetValue('Path', '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
            $parts = @($cur -split ';' | Where-Object { $_ -ne '' })
            if ($parts | Where-Object { $_.TrimEnd('\') -ieq $script:WingetShimDir }) {
                Write-Log "winget for SYSTEM: $script:WingetShimDir\winget.cmd written; the folder is already on the machine Path"
            } else {
                $k.SetValue('Path', (($parts + $script:WingetShimDir) -join ';'), [Microsoft.Win32.RegistryValueKind]::ExpandString)
                Write-Log "winget for SYSTEM: $script:WingetShimDir\winget.cmd written and the folder added to the machine Path (services see it from the next boot)"
            }
        } finally { $k.Close() }
    } catch { Write-Log "winget for SYSTEM: not set up ($($_.Exception.Message)) - dom0's qvm-run -u SYSTEM must name winget.exe by its package folder" 'WARN' }
}

# ------------------------------------------------------------------------------- stage 2
function Invoke-Stage2 {
    param([Parameter(Mandatory)][string]$Root)

    $script:Result.stage = 'stage2-install'
    New-QrexecHelloBootKey -Site 'stage 2 entry'

    # READ THE EXPERIMENT KNOB BEFORE msiexec, not at its use site. msiexec rewrites the root key
    # as it upgrades - the same reason the log mirror resolves its path once and caches it - so a
    # value read after it may be gone. Get-PvStageOnly caches, so the later calls see this answer.
    [void](Get-PvStageOnly)
    $script:Result.detail.exp_stage_pv_only = $script:StagePvOnly

    # The -Auto resume task is retired at a TERMINAL state - the success tail, Fail, or the main
    # catch - not here. Retiring it as stage 2's first act meant any interruption of stage 2 (a dom0
    # shutdown, the harness rescue, a mid-install restart by a xenbus_monitor survivor, or a hard
    # Fail 30 s into boot) was final and unreported: testsigning on, the old QWT possibly already
    # gone, no QWT installed, no task, nothing running on the next boot. Kept armed, an interrupted
    # -Auto stage 2 is re-run by the next boot (stage 2 is idempotent by design), and the -Auto run
    # counter in main bounds how often that can happen.
    # A MANUAL run (no -Auto) is the user overriding the automatic cycle, so a task some earlier
    # -Auto cycle left behind is cleared here as before.
    if (-not $Auto) { Clear-BootResume }
    Write-QwtStep 'settle'

    # READINESS BEFORE THE FIRST INSTALLER RUNS, not only before msiexec /i. The resume task fires
    # 30 s after boot (Set-BootResume); vc_redist.x64.exe (a Burn bundle driving MSIs) and the
    # uninstall-first msiexec /x both run BEFORE the pre-msiexec waits further down, and at T+30 s a
    # device install still in flight or a busy Windows Installer is precisely what the old 60 s
    # blanket delay (now 30 s, since the named waits below carry the boot-variable part) hoped to
    # timer was guessing at. Both return at once when the condition already holds, so a manual
    # stage 2 pays nothing here.
    # A TIMED-OUT SETTLE IS A FAILED PRECONDITION, not a WARN. PnP still installing devices five
    # minutes into a boot is itself a broken-guest signal, and msiexec would then install the PV
    # drivers onto an unsettled PnP stack. 'unavailable' (the cfgmgr32 P/Invoke could not load) is
    # left as the logged WARN it was: refusing every install on a compile hiccup would be a false
    # red of our own. (audit 2026-09-16 #6; both callers used to [void] this result)
    if (-not (Wait-PnpSettled -TimeoutSec 300) -and "$($script:Result.detail.pnp_settle)" -like 'timeout*') {
        Fail 'PnP still had device installs in flight after 300 s - refusing to run msiexec onto an unsettled PnP stack; a guest busy that long before the install is not one to install onto'
    }
    # Ten minutes of a held Global\_MSIExecute is not a transient; starting msiexec into it yields
    # 1603/1618 and, on the uninstall/vc_redist paths that have no retry, a Fail that clears the
    # resume task. Refuse here, with the reason, instead of proceeding into that. (audit #6)
    if (-not (Wait-WindowsInstallerIdle -TimeoutSec 600)) {
        Fail 'another Windows Installer operation held Global\_MSIExecute for 600 s - refusing to start msiexec into a busy installer; this is not a transient'
    }

    # Certs again: stage 1 may have run from the CD in a previous boot, and re-adding is
    # idempotent. Cheap insurance against a half-prepared machine - and NOT optional: on a guest
    # that arrives with testsigning already on, stage 2 is the ONLY stage that runs, so this is
    # the single point at which the driver publishers become trusted before msiexec installs
    # them. That is the path the 2026-08-29 hang was found on.
    Write-QwtStep 'certs'
    [void](Import-PayloadCerts -Root $Root -Why 'stage 2, before msiexec')

    # KEYBOARD LAYOUTS AND APP TWEAKS RUN HERE, before the GUI agent stops (owner 2026-12-15: «keeps more steps
    # visible»). Neither needs the MSI's files or the device work: the layouts go into System32 and HKLM, the tweaks are
    # policies (disable-hw-accel.ps1 reads nothing of the Tools; its hive guard waits up to 120 s for an autologon in
    # flight); on an upgrade the agent stops right below (in-place branch), so the setup window shows these finishing.
    # The session lock does NOT move: disable-session-lock.ps1 reads SeamlessMode under the Qubes Tools key, which a
    # fresh install has only after the MSI - before it the script would take the qube for fullscreen and leave UAC on
    # the secure desktop the agent cannot show.
    # --- generated keyboard layouts ------------------------------------------------------
    # Owner 2026-12-14: «you need to map them all». The 131 XKB variants with no Windows layout within 8 letter keys have
    # one generated (tools/kbdmap/gen-kbdlayout-dll.py; each built and checked key by key against XKB on CI): the DLLs and
    # their layouts.tsv sit in kbdlayouts\ beside this script. Each DLL goes into System32 and its KLID under
    # Control\Keyboard Layouts (Layout File, Layout Text, Layout Id) - the gui-agent's map names these KLIDs (class G) and
    # loads one when dom0 switches to that variant. A DLL already there with the same bytes is left alone; one that cannot
    # be overwritten (a session has the layout loaded) is renamed aside - NTFS renames a mapped image - and the new one
    # copied in; the aside copy goes at the next install. A Layout Id that a layout other than ours already uses is
    # refused before anything is written: two layouts on one id would load the wrong one. Any failure fails the install.
    Write-QwtStep 'kbdlayouts'
    $kbdDir = Join-Path $Root 'kbdlayouts'
    $kbdTsv = Join-Path $kbdDir 'layouts.tsv'
    if (-not (Test-Path -LiteralPath $kbdTsv)) { Fail "the generated keyboard layouts are not in the payload ($kbdTsv). Not continuing." }
    $kbdRows = @(Get-Content -LiteralPath $kbdTsv -Encoding UTF8 | Where-Object { $_ -and -not $_.StartsWith('#') } |
        ForEach-Object { $f = $_ -split "`t"; [pscustomobject]@{ Klid = $f[2]; LayoutId = $f[3]; File = $f[4]; Text = $f[5] } })
    $kbdRoot = 'HKLM:\SYSTEM\CurrentControlSet\Control\Keyboard Layouts'
    $kbdOurs = @{}; foreach ($r in $kbdRows) { $kbdOurs[$r.Klid.ToUpperInvariant()] = $r.LayoutId.ToLowerInvariant() }
    foreach ($key in Get-ChildItem -LiteralPath $kbdRoot) {
        $id = [string](Get-ItemProperty -LiteralPath $key.PSPath -Name 'Layout Id' -ErrorAction SilentlyContinue).'Layout Id'
        if ($id -and -not $kbdOurs.ContainsKey($key.PSChildName.ToUpperInvariant()) -and $kbdOurs.Values -contains $id.ToLowerInvariant()) {
            Fail "keyboard layout $($key.PSChildName) already uses Layout Id $id, which a generated layout needs. Not continuing."
        }
    }
    $sys32 = [Environment]::GetFolderPath('System')
    Get-ChildItem -LiteralPath $sys32 -Filter 'kbdq*.dll.old-*' -ErrorAction SilentlyContinue | ForEach-Object {
        try { Remove-Item -LiteralPath $_.FullName -Force -ErrorAction Stop } catch { Write-Log "keyboard layouts: $($_.Exception.Message) - an aside copy still in use stays until the next install" }
    }
    $kbdCopied = 0
    foreach ($r in $kbdRows) {
        $src = Join-Path $kbdDir $r.File; $dst = Join-Path $sys32 $r.File
        if (-not (Test-Path -LiteralPath $src)) { Fail "keyboard layout $($r.File) is in layouts.tsv but not in the payload. Not continuing." }
        if (-not ((Test-Path -LiteralPath $dst) -and (Get-FileHash -LiteralPath $dst).Hash -eq (Get-FileHash -LiteralPath $src).Hash)) {
            try { Copy-Item -LiteralPath $src -Destination $dst -Force -ErrorAction Stop }
            catch {
                $aside = $dst + '.old-' + [DateTime]::UtcNow.ToString('yyyyMMddHHmmss', [Globalization.CultureInfo]::InvariantCulture)
                try { Move-Item -LiteralPath $dst -Destination $aside -ErrorAction Stop; Copy-Item -LiteralPath $src -Destination $dst -Force -ErrorAction Stop }
                catch { Fail "keyboard layout $($r.File): could not replace $dst ($($_.Exception.Message)). Not continuing." }
            }
            $kbdCopied++
        }
        $k = Join-Path $kbdRoot $r.Klid
        try {
            New-Item -Path $k -Force -ErrorAction Stop | Out-Null
            Set-ItemProperty -LiteralPath $k -Name 'Layout File' -Value $r.File -ErrorAction Stop
            Set-ItemProperty -LiteralPath $k -Name 'Layout Text' -Value $r.Text -ErrorAction Stop
            Set-ItemProperty -LiteralPath $k -Name 'Layout Id' -Value $r.LayoutId -ErrorAction Stop
        } catch { Fail "keyboard layout $($r.Klid): could not register it ($($_.Exception.Message)). Not continuing." }
    }
    Write-Log "generated keyboard layouts: $($kbdRows.Count) registered, $kbdCopied DLLs copied into $sys32"
    $script:Result.detail.kbdlayouts = "$($kbdRows.Count) registered, $kbdCopied copied"

    # --- app hardware-acceleration pre-tweak (default ON, /noapptweaks skips) -----------
    # Before the QWT install proper (see above): the policies are
    # order-independent (they apply to software installed later), and a failure here must
    # never fail the QWT install - it is an optimization, not a dependency.
    Write-QwtStep 'tweaks'
    if ($NoAppTweaks) {
        Write-Log 'app HW-accel pre-tweak SKIPPED (/noapptweaks)'
        $script:Result.detail.app_hwaccel = 'skipped'
    } else {
        $tweak = Join-Path $Root 'disable-hw-accel.ps1'
        if (Test-Path -LiteralPath $tweak) {
            Write-Log 'applying app HW-accel pre-tweak (disable-hw-accel.ps1; /noapptweaks to skip)'
            try {
                $tw = & $tweak 2>&1
                foreach ($l in @($tw | Select-Object -Last 3)) { Write-Log "  $l" }
                $trailer = @($tw) | Where-Object { $_ -match '=== RESULT === changed=(\d+) failed=(\d+)' } | Select-Object -Last 1
                if ($trailer -match 'changed=(\d+) failed=(\d+)') {
                    $script:Result.detail.app_hwaccel = "changed=$($Matches[1]) failed=$($Matches[2])"
                    if ([int]$Matches[2] -gt 0) {
                        # THE HIVE GUARD SPEAKS THROUGH THIS TRAILER (audit #2, fixed in b473ba4): failed>0 now also
                        # means "the autologon user's hive never appeared / the account did not resolve / a hive was
                        # left locked" - i.e. the FIRST LOGON WAS STILL IN FLIGHT or a profile is damaged, which is
                        # exactly the temp-profile / no-shell outcome. That is an ERROR-CLASS flag the final ok=
                        # write consults, not a WARN. A plain HKLM policy-write failure (Set-Reg) is still the WARN
                        # it was; the two are told apart by the script's own FAIL/SKIP lines, not by the count.
                        $guardLines = @($tw | Where-Object { "$_" -match '^(FAIL|SKIP)\s' -and "$_" -match 'loaded hive|resolve to a SID|PROFILE LEFT LOCKED|NOT loaded' })
                        if ($guardLines.Count -gt 0) {
                            foreach ($gl in $guardLines) { Write-Log "  app HW-accel: $gl" 'ERROR' }
                            $script:Result.detail.app_hwaccel_failed = $true
                        } else {
                            Write-Log "app HW-accel pre-tweak: $($Matches[2]) writes failed (non-fatal)" 'WARN'
                        }
                    }
                } else {
                    $script:Result.detail.app_hwaccel = 'ran, no result trailer'
                }
            } catch {
                Write-Log "app HW-accel pre-tweak failed: $($_.Exception.Message) (non-fatal)" 'WARN'
                $script:Result.detail.app_hwaccel = "error: $($_.Exception.Message)"
            }
        } else {
            Write-Log 'disable-hw-accel.ps1 not in payload - pre-tweak unavailable' 'WARN'
            $script:Result.detail.app_hwaccel = 'not in payload'
        }
    }


    # --- remove any previously installed QWT ----------------------------------------
    # Rationale in the file header. Without this the MSI reports success while silently
    # keeping the old gui-agent.exe (measured 2026-08-06).
    $binDir = Get-QwtBinDir
    $deliver = @($script:OurBinaries)
    $mfPath = Join-Path $Root 'MANIFEST.json'
    if (Test-Path -LiteralPath $mfPath) {
        $mfj = Get-Content -LiteralPath $mfPath -Raw | ConvertFrom-Json
        if ($mfj.PSObject.Properties.Name -contains 'reference_binaries' -and $mfj.reference_binaries) {
            $names = @($mfj.reference_binaries.PSObject.Properties.Name)
            if ($names.Count -gt 0) { $deliver = $names }
        }
    }
    $script:Result.detail.bin_dir = $binDir
    $script:Result.detail.leftovers_targeted = $deliver

    # Probe once per stage-2 run and always record it, so the trailer says which disk
    # path the upgrade decision below was made on.
    $pvBoot = Test-BootDiskOnPvPath
    $script:Result.detail.pv_boot_disk = if ($null -eq $pvBoot) { 'UNKNOWN' } else { $pvBoot }
    Write-Log "PV boot-disk probe: C: on the PV path = $($script:Result.detail.pv_boot_disk)"

    if ($ResumeAfterUninstall) {
        # Resumed by the boot task armed below: the previous QWT is already gone, so the
        # detect/uninstall phase is skipped and this run goes straight to the install.
        Write-Log 'resumed after the uninstall reboot - skipping detection, proceeding to install'
        $script:Result.detail.existing_qwt = 'removed before the reboot this run resumed from'
    } else {
        $existing = @(Get-InstalledQwt)
        $script:Result.detail.existing_qwt = @($existing | ForEach-Object {
            '{0} {1} {2}' -f $_.DisplayName, $_.Version, $_.ProductCode })
        if ($existing.Count -eq 0) {
            $script:CleanQwtInstall = $true
            Write-Log 'no previously installed Qubes Windows Tools found - clean install path'
        } else {
            foreach ($e in $existing) {
                Write-Log "found existing QWT: '$($e.DisplayName)' $($e.Version) $($e.ProductCode)"
            }

            # IN-PLACE MSI MAJOR UPGRADE - the normal path since the 4.3.0 version bump.
            # The rebuilt MSI shares stock's UpgradeCode ({14BCB82F-...}) and carries a
            # HIGHER ProductVersion, and the WiX package declares <MajorUpgrade>, so
            # installing it over any OLDER QWT lets Windows Installer replace the old
            # product inside one transaction: no separate uninstall, no intermediate
            # reboot, and the PV disk driver is upgraded rather than ripped out - which
            # removes the 0x7B INACCESSIBLE BOOT DEVICE window entirely (reproduced
            # 2026-08-10: the uninstall-first flow bricked a PV-booted guest; under Qubes
            # the bugcheck destroys the domain, so there is no in-guest recovery).
            # The uninstall-first flow below survives ONLY for the cases a major upgrade
            # cannot handle: an installed version equal to or newer than ours.
            # In-place is safe for installed <= ours: a strictly-older version is a MajorUpgrade,
            # and an EQUAL version is a same-version reinstall/repair (msiexec /i REINSTALL=ALL).
            # Neither uninstalls anything, so neither can revert the boot disk toward emulated IDE
            # - the 0x7B hazard the PV gate below guards. ONLY a genuine downgrade (installed
            # STRICTLY newer than ours) needs the uninstall-first flow, because MajorUpgrade will
            # not remove a newer product. Treating same-version as uninstall-first is what made a
            # plain re-run (e.g. to pick up the now-default IDD driver) hit the PV gate and hard-fail.
            $inPlace = $false
            $script:SameVersionReinstall = $false
            try {
                # Normalize to MAJOR.MINOR.BUILD before comparing. The MSI registers a 4-field
                # DisplayVersion (e.g. 4.3.1.0) while package_version is 3-field (4.3.1), and .NET
                # ranks [version]'4.3.1.0' ABOVE [version]'4.3.1' (unspecified Revision -1 < 0). So
                # an EQUAL build read as "installed is NEWER than ours" and fell to uninstall-first
                # -> the PV gate -> hard fail. Windows Installer itself compares only the first
                # three fields, so we must too. (Caught by the E2E same-version reinstall test,
                # 2026-08-11 - the 4.3.0->4.3.1 upgrade passed only because that is a real diff.)
                $oursStr = "$($script:Result.detail.package_version)" -split '\+' | Select-Object -First 1
                $ov = [version]$oursStr
                $ours = [version]::new($ov.Major, $ov.Minor, [math]::Max([int]$ov.Build, 0))
                $olds = @($existing | ForEach-Object {
                    $iv = [version]$_.Version
                    [version]::new($iv.Major, $iv.Minor, [math]::Max([int]$iv.Build, 0)) })
                if ($olds.Count -gt 0 -and @($olds | Where-Object { $_ -gt $ours }).Count -eq 0) {
                    $inPlace = $true
                    $script:SameVersionReinstall = @($olds | Where-Object { $_ -eq $ours }).Count -gt 0
                }
            } catch {
                # A comparison that cannot be made must not SELECT the destructive branch. Falling
                # through here left $inPlace=$false, i.e. uninstall-first - the path guarded only by
                # the PV probe, and the one that removes the disk driver serving C: (0x7B, domain
                # destroyed). In-place is the supported upgrade; 'unknown' never routes to removal.
                Fail ("cannot compare the installed QWT version(s) [" +
                      (($existing | ForEach-Object { "'$($_.Version)'" }) -join ', ') +
                      "] with this package ('$($script:Result.detail.package_version)'): " +
                      "$($_.Exception.Message). REFUSING to guess - a wrong guess here removes the " +
                      'PV disk driver from a booted guest. Fix the DisplayVersion of the registered ' +
                      'product (or uninstall it from a guest that can still boot without it) and re-run.')
            }
            # THE PV DISK DRIVER ONLY GOES UP, OR STAYS THE SAME.
            # An in-place upgrade is safe precisely because it does not disturb the disk driver
            # serving C: - our MSI is rebuilt from the same upstream sources, so it carries the
            # same xenvbd. If a package ever carried an OLDER disk driver, Windows Installer
            # would have to remove the newer one to put the older one back, and that is the
            # operation measured on 2026-08-15 to leave the guest with no boot disk at all
            # (0x7B, unrecoverable from inside: the PV drivers unplug the emulated disk).
            # So a disk-driver DOWNGRADE is refused here, before anything is touched. Downgrading
            # deliberately means uninstalling QWT properly first, from a guest that can still
            # boot without it - not something this installer can do safely in one pass.
            $pkgVbd = Get-PackagePvDiskDriverVersion -MsiPath (Join-Path $Root 'msi\installer.msi')
            $insVbd = Get-InstalledPvDiskDriverVersion
            $script:Result.detail.pvdisk_driver_installed = $insVbd
            $script:Result.detail.pvdisk_driver_package   = $pkgVbd
            if ($insVbd -and $pkgVbd) {
                try {
                    $iv = [version]($insVbd -replace '[^0-9.].*$', '')
                    $pv = [version]($pkgVbd -replace '[^0-9.].*$', '')
                    Write-Log "PV disk driver: installed $iv, package $pv"
                    if ($pv -lt $iv) {
                        Fail ("REFUSING: this package carries an OLDER Xen PV disk driver " +
                              "($pv) than the one already running ($iv). Installing it would have to " +
                              'remove the newer disk driver to put the older one back, and on a guest ' +
                              'whose boot disk is on the PV path that leaves NO boot disk at all - ' +
                              'measured 0x7B INACCESSIBLE BOOT DEVICE, not recoverable from inside the ' +
                              'guest, because the PV drivers unplug the emulated disk. The PV disk ' +
                              'driver only goes UP or stays the SAME. To go back deliberately, ' +
                              'uninstall Qubes Windows Tools first on a guest that can still boot ' +
                              'without it, then install the older package.')
                    }
                } catch {
                    Write-Log "PV disk driver version comparison failed ($($_.Exception.Message)) - continuing" 'WARN'
                }
            } else {
                Write-Log "PV disk driver version unknown (installed='$insVbd' package='$pkgVbd') - no downgrade check possible" 'WARN'
            }

            $script:Result.detail.upgrade_mode =
                if ($inPlace -and $script:SameVersionReinstall) { 'in-place-same-version-reinstall' }
                elseif ($inPlace) { 'in-place-msi-major-upgrade' }
                else { 'uninstall-first' }

            if ($inPlace) {
                if ($script:SameVersionReinstall) {
                    Write-Log ("installed QWT (" + (($existing | ForEach-Object { $_.Version }) -join ', ') +
                               ") is the SAME version as this package ($oursStr) - IN-PLACE reinstall/repair " +
                               "(REINSTALL=ALL), no uninstall, no intermediate reboot")
                } else {
                    Write-Log ("installed QWT (" + (($existing | ForEach-Object { $_.Version }) -join ', ') +
                               ") is older than this package ($oursStr) - IN-PLACE MSI major upgrade, no uninstall, no intermediate reboot")
                }
                Warn-DisplayBlackout
                Stop-QwtRuntime   # the agent holds files the MSI is about to replace
                # Fall through to the install phase below - msiexec /i does the rest.
            } else {

            # $null = the probe could not tell. FAIL CLOSED here: this is the one branch whose
            # mistake is unrecoverable, so 'unknown' is treated exactly like 'on the PV path'.
            if ($pvBoot -or $null -eq $pvBoot) {
                if ($null -eq $pvBoot) {
                    Fail ('REFUSING to remove the installed QWT: the PV boot-disk probe FAILED (see the WARN ' +
                          'above), so whether C: is served by the Xen PV disk driver is UNKNOWN - and if it ' +
                          'is, removing QWT leaves this guest with NO boot disk (0x7B INACCESSIBLE BOOT ' +
                          'DEVICE, domain destroyed, not recoverable from inside). Fix the probe failure or ' +
                          "install a package whose version is HIGHER than the installed $($existing[0].Version), " +
                          'which upgrades in place and never consults this gate.')
                }
                # HARD REFUSAL. This used to be an overridable warning, and /AcceptPvDiskUpgrade
                # let a user proceed. It is not overridable any more, because the failure it
                # guards against was reproduced on 2026-08-15 and NO recovery performed from
                # inside the guest could undo it:
                #
                #   The Xen PV drivers UNPLUG the emulated disk. A healthy guest in this state
                #   has exactly ONE disk (XENSRC PVDISK) - the IDE controller is still there
                #   with nothing behind it. Remove the PV disk driver and the next boot has no
                #   disk AT ALL, which is 0x7B, and under Qubes the qube is destroyed at the
                #   bugcheck. Measured: domain destroyed within ~50 s, twice. Re-arming the
                #   inbox ATA drivers does not help (nothing to bind to). Un-masking XENFILT's
                #   IDE channel, or taking the whole Xen bus stack out of the boot path, gets
                #   as far as Windows Automatic Repair - a disk is visible again - but not to a
                #   normal boot. Safe mode is why the field recovery works: it loads none of
                #   these drivers, so nothing unplugs the emulated disk.
                #
                # An installer must not offer a switch whose failure mode it cannot undo. The
                # supported path is the IN-PLACE major upgrade taken above, which never removes
                # the PV disk driver - and that needs a package whose version is HIGHER than the
                # installed one. That is exactly the invariant tools/cut-release.sh enforces,
                # and the reason 4.3.0/4.3.1 (both stamped MSI ProductVersion 4.3.0) could not
                # take it and had to remove first.
                Fail ('REFUSING to remove the installed QWT: the C: boot disk is served by the Xen ' +
                      'PV disk driver (BusType SCSI, xenvbd boot-start), and the PV drivers have ' +
                      'unplugged the emulated disk - so removing them leaves this guest with NO ' +
                      'boot disk and it will bugcheck 0x7B INACCESSIBLE BOOT DEVICE. Measured, and ' +
                      'not recoverable from inside the guest. ' +
                      "Install a package whose version is HIGHER than the installed $($existing[0].Version) " +
                      'instead: a version-bumped package upgrades in place, never removes the PV disk ' +
                      'driver, and is the supported upgrade path. ' +
                      '(/acceptpvdiskupgrade no longer overrides this - see UPGRADING FROM STOCK QWT ' +
                      'in README.txt.)')
            }
            Stop-QwtRuntime
            # msiexec /x re-touches the PV drivers too, so a monitor survivor here restarts the guest
            # mid-uninstall exactly as it would mid-install. Fatal, same as before the install msiexec.
            Disable-XenbusMonitor -Why 'before msiexec /x' -FatalIfSurvives | Out-Null
            Write-QwtStep 'uninstall'
            $needReboot = Uninstall-ExistingQwt -Products $existing
            # Only products we actually tried to remove count here: a non-MSI Uninstall key
            # is logged and skipped above, and must not turn into a hard failure.
            $tried = @($existing | Where-Object { $_.IsMsi } | ForEach-Object { $_.ProductCode })
            $still = @(Get-InstalledQwt | Where-Object { $tried -contains $_.ProductCode })
            if ($still.Count -gt 0 -and -not $needReboot) {
                Fail ("msiexec /x reported success but these products are still registered: " +
                      (($still | ForEach-Object { $_.ProductCode }) -join ' '))
            }

            if ($needReboot) {
                # Cross-reboot continuation, reusing the SAME -Auto boot-resume task as
                # stage 1 (Set-BootResume/Clear-BootResume) with -ResumeAfterUninstall
                # added, so the resumed run re-enters stage 2 and skips straight to the
                # install. Nothing re-arms the task in the resumed run, so at most one
                # uninstall reboot can ever happen. Without -Auto the exit code is 10,
                # which install.cmd already reports as "reboot, then run me again"; that
                # re-run finds nothing registered and takes the clean path.
                # The leftover sweep is deliberately left for AFTER the reboot: the reboot
                # is exactly when a file that was locked stops being locked.
                $script:Result.stage = 'stage2-uninstall-reboot'
                $script:Result.ok = $true
                $script:Result.reboot_needed = $true
                $script:Result.detail.next = 'reboot, then the install phase runs'
                if ($pvBoot) {
                    # /AcceptPvDiskUpgrade was passed (the gate above stops here otherwise).
                    #
                    # RE-ARM THE EMULATED STORAGE STACK before the risky reboot. Removing
                    # QWT reverts the boot disk toward emulated IDE, but Windows demoted
                    # those drivers from boot-start when xenvbd took over, so the next boot
                    # bugchecks 0x7B. Reproduced 2026-08-10 on a clean stock guest: without
                    # this, the guest became UNBOOTABLE, and under Qubes the domain is
                    # DESTROYED at the instant of the bugcheck (on_crash=destroy) - Windows
                    # never gets to count failed boots, so the advertised auto-recovery
                    # menu may never appear at all. Setting Start=0 (boot) on the emulated
                    # controller drivers is exactly the state a Safe Mode boot restores;
                    # doing it NOW makes the intermediate boot succeed on IDE directly.
                    # Boot-start drivers whose hardware is absent are simply not started,
                    # so the extra entries are harmless on any disk layout.
                    foreach ($svc in 'atapi', 'intelide', 'pciide', 'storahci') {
                        $k = "HKLM:\SYSTEM\CurrentControlSet\Services\$svc"
                        if (Test-Path -LiteralPath $k) {
                            try {
                                $old = (Get-ItemProperty -LiteralPath $k -ErrorAction Stop).Start
                                Set-ItemProperty -LiteralPath $k -Name Start -Value 0 -Type DWord -ErrorAction Stop
                                Write-Log "re-armed emulated storage driver ${svc}: Start $old -> 0 (boot)"
                            } catch {
                                Write-Log "could not re-arm ${svc}: $($_.Exception.Message)" 'WARN'
                            }
                        }
                    }
                    $script:Result.detail.emulated_storage_rearmed = $true
                    # Recovery recipe on screen AND in C:\qwt-improved-install.log NOW - if
                    # the coming reboot still bugchecks 0x7B, this is the last chance.
                    foreach ($l in @(
                        'PV BOOT DISK: the coming reboot may bugcheck 0x7B INACCESSIBLE BOOT DEVICE. If it does:',
                        '  1. start the qube again after each crash (under Qubes each bugcheck HALTS the qube;',
                        '     it will not loop by itself) - after ~3 failed boots Windows may offer advanced startup',
                        '  2. Startup Settings -> Restart -> pick Safe Mode (option number varies by locale; 4 on many)',
                        '  3. one Safe Mode boot is enough - then reboot normally',
                        '  4. run install.cmd again to finish the install',
                        '  If the recovery menu never appears (the qube dies instantly on every start), the guest',
                        '  needs offline repair (attach the disk to another qube, load the SYSTEM hive, set',
                        '  Services\atapi, intelide, pciide, storahci Start=0) - or a reinstall.'
                    )) { Write-Log $l 'WARN' }
                }
                $self = Join-Path $Root 'Install-QwtImproved.ps1'
                if ($Auto) {
                    $extra = @($script:CarriedFlags | Where-Object { (Get-Variable -Name $_ -Scope Script).Value } | ForEach-Object { "-$_" })
                    $extra += '-Auto'
                    $extra += '-ResumeAfterUninstall'
                    Set-BootResume -ScriptPath $self -ExtraArgs $extra
                    Write-Log 'removing the previous QWT requires a restart - powering off in 2 s; start the qube again and the install resumes automatically'
                    Emit-ResultThenPowerOff 10
                }
                Write-Log 'removing the previous QWT requires a reboot'
                Write-Log "REBOOT NOW, then run again elevated:  $self"
                Emit-Result 10
            }
            } # end uninstall-first branch; the in-place upgrade path falls through to install
        }
    }

    # Always, on every path that reaches the install: nothing of ours may be running and
    # none of the files we are about to deliver may still be on disk. A guest where QWT
    # was uninstalled by hand has no registration left but DOES keep the old binaries
    # (measured), and that alone is enough to make Windows Installer skip them.
    Stop-QwtRuntime
    $script:Result.detail.leftover_sweep = Remove-QwtLeftovers -BinDir $binDir -Files $deliver
    # A STUCK LEFTOVER REFUSES msiexec. The sweep's 'stuck' list used to be stored and never read:
    # a same-named gui-agent.exe left in place is exactly the case Windows Installer's file-
    # versioning rule keeps the OLD binary while reporting 3010 success - the defect this file's
    # own header describes. The sha256 check later catches it, but only after MsiInstallCompleted,
    # when the broken install is already registered. Refuse before, with the names. (audit #7)
    if (@($script:Result.detail.leftover_sweep.stuck).Count -gt 0) {
        Fail ("REFUSING to run msiexec: the leftover sweep could not move aside " +
              (@($script:Result.detail.leftover_sweep.stuck) -join ', ') +
              " - Windows Installer would keep the OLD binary under a 3010 'success'; this is the stale-binary state the sweep exists to prevent")
    }
    # The uninstall takes HKLM\Software\Invisible Things Lab\Qubes Tools with it, so the
    # seeded gui-agent defaults have to be rewritten before the MSI's AppSearch runs.
    Set-GuiAgentRegistryDefaults

    # --- VC++ runtime (the Burn bundle's prerequisite package) ----------------------
    $vc = Join-Path $Root 'msi\vc_redist.x64.exe'
    Write-Log 'installing vc_redist.x64.exe'
    $p = Start-Process -FilePath $vc -ArgumentList '/quiet', '/norestart' -Wait -PassThru
    # 1638 = a newer runtime is already present.
    if ($p.ExitCode -notin 0, 3010, 1638) { Fail "vc_redist.x64.exe failed with $($p.ExitCode)" }
    Write-Log "vc_redist rc=$($p.ExitCode)"
    $script:Result.detail.vc_redist_rc = $p.ExitCode

    # --- Qubes Windows Tools --------------------------------------------------------
    #   PvDriversCore     xenbus + xeniface -> gnttab/vchan. REQUIRED by the GUI agent.
    #   Core              qubesdb, qrexec agent, file/clipboard handlers.
    #   Gui               gui-agent.exe + QubesGuiWatchdog service (OUR build).
    #   PvDriversNetwork  xenvif/xennet. Included by default; see README NETWORKING.
    #   PvDriversDisk     xenvbd/xendisk/xencrsh. Moves the boot disk off emulated IDE.
    #
    # PvDriversDisk was omitted in 24a1ded for a "documented BSOD risk". That claim had NO
    # source: upstream's own feature description is "Xen PV disk drivers for increased
    # performance" (Package.en-us.wxl:32), no Level attribute is set on any feature in
    # Package.wxs, and WiX defaults Level=1 - so STOCK QWT 4.2.2 INSTALLS THIS BY DEFAULT.
    # Omitting it left every guest on emulated IDE, i.e. a performance regression against
    # stock that we shipped. Measured 2026-08-07 on win10-clean: the feature-add binds
    # (XENBUS\...&DEV_VBD err=0 svc=xenvbd), the guest reboots cleanly, and all disks move
    # from BusType=ATA to BusType=SCSI. No bugcheck.
    # Keep this list identical to stock's default set except where we have a MEASURED reason.
    #   MoveUsers         relocates C:\Users to Q:\Users on the Qubes PRIVATE image.
    # MoveUsers was omitted until 2026-08-07. Stock installs it, and omitting it put ALL user
    # data on the ROOT volume, which breaks the Qubes root/private split: private is the
    # volume Qubes treats as user data (backups, and `qvm-volume revert` of root would
    # otherwise destroy the profile). It is BOOT-CRITICAL - it registers relocate-dir.exe
    # under Session Manager!BootExecute - so it was tested on a throwaway guest before being
    # enabled here. /nousers is the escape hatch if a guest ever fails to boot after it.
    # Built from $script:MsiFeatureTable (defined above Invoke-Stage2) - the same rows the package
    # manifest is generated from. -ErrorAction Stop on the switch lookup: a row naming a switch
    # this script does not have is a coding error and must FAIL the stage, not silently install
    # the feature.
    $features = @()
    foreach ($row in $script:MsiFeatureTable) {
        $omit = $false
        if ($row.OptOut) { $omit = [bool](Get-Variable -Name $row.OptOut -Scope Script -ValueOnly -ErrorAction Stop) }
        if (-not $omit) { $features += $row.Feature }
    }
    $addlocal = $features -join ','

    $msi = Join-Path $Root 'msi\installer.msi'
    $msiLog = 'C:\qwt-install.log'
    # The MSI's own verbose log is the only definitive record of what the MSI's StartServices action did;
    # Assert-NoServiceStartedByMsi reads it rather than asserting an actor (2026-10-07).
    $script:MsiVerboseLog = $msiLog
    # REINSTALLMODE=amus is a SECOND, independent guard against the same defect the
    # uninstall-first phase above addresses: 'a' means "copy all files regardless of
    # version", i.e. it disables exactly the file-versioning rule that kept the old
    # gui-agent.exe. Both are present on purpose - the uninstall can be defeated by a
    # product that refuses to remove itself or by a file we could not delete, and
    # REINSTALLMODE only takes effect on paths where Windows Installer consults it. If
    # either mechanism works, our agent lands; the hash check below decides.
    # REINSTALL=ALL matters ONLY for re-running the IDENTICAL build already installed: the WiX
    # package uses ProductCode="*" (a fresh GUID every build, Package.wxs:12), so REINSTALL - which
    # keys on a MATCHING installed ProductCode - can only repair the very same build. It does
    # NOTHING for a DIFFERENT build stamped the same ProductVersion: that build's ProductCode
    # differs (no product to reinstall), and MajorUpgrade (AllowSameVersionUpgrades defaults off,
    # Package.wxs:15) will not remove an equal-version product either. The SUPPORTED way to land a
    # new release over an existing one is a real version bump (agent/version, third field), which
    # makes it an honest MajorUpgrade. This branch only stops an identical-build re-run from
    # hard-failing at the PV gate; shipping two releases at one version is prevented upstream, at
    # build time, not patched over here.
    # QWTNG_SERIALSTART=1: Windows Installer registers QWT's services and does NOT start them - this installer
    # starts them one at a time right after msiexec (Start-QwtServicesSerially, docs/ADR-boot.md 1). Passed on
    # EVERY msiexec /i of this stage (the ADDLOCAL-only retry below builds its own argument list from it).
    $serialProp = "$script:MsiSerialStartProperty=1"
    $msiArgs = @('/i', "`"$msi`"", '/qn', '/norestart', "ADDLOCAL=$addlocal", $serialProp)
    if ($script:SameVersionReinstall) { $msiArgs += 'REINSTALL=ALL' }
    # '/l*v!' - the '!' flushes every line to disk rather than buffering it. This is the install
    # that reboots the guest mid-flight when it goes wrong, so the buffered tail is precisely the
    # evidence that has never survived: the dossier records that NO MSI verbose log from any failing
    # run was ever captured. Unbuffered logging is the difference between diagnosing the brick and
    # guessing at it again.
    $msiArgs += @('REBOOT=ReallySuppress', 'REINSTALLMODE=amus', 'MSIFASTINSTALL=7', '/l*v!', "`"$msiLog`"")
    Write-Log "running msiexec ADDLOCAL=$addlocal REINSTALL=$(if($script:SameVersionReinstall){'ALL'}else{'(none)'}) (verbose log: $msiLog)"
    # BEFORE msiexec, not after. The running xenbus_monitor pops its modal Yes/No the moment a
    # PV driver install asks for a reboot - i.e. DURING this msiexec. Observed live on
    # 2026-08-14: the dialog was sitting on the dom0 desktop mid-install, which is the field
    # report in forum 42717 post 33 ("the PV disk driver installer prompt is not clickable").
    # A monitor that is stopped and disabled before msiexec starts can never show it.
    # -FatalIfSurvives: a process that outlives the kill is what restarts the guest mid-MSI; the
    # WARN-and-continue this used to be started msiexec into the state the comments above call a brick.
    Disable-XenbusMonitor -Why 'before msiexec' -FatalIfSurvives

    # THE MSI MUST HONOUR THE SERIALIZED START, or it does not run (see the SVC-SERIAL-START region).
    [void](Assert-MsiSerialStartContract -MsiPath $msi)

    # RE-ARM THE INBOX STORAGE DRIVERS before the MSI touches the PV disk driver.
    # MEASURED 2026-08-15, upgrading a genuine stock QWT 4.2.2 guest to this package: the boot
    # disk moves OFF the PV path during the upgrade - bus=SCSI model=PVDISK before, bus=ATA
    # model="QEMU HARDDISK" on the boot straight after - and only returns to PV on the boot
    # after that. Whether that intermediate boot survives depends entirely on whether Windows
    # still has a boot-start inbox ATA driver. On our test image atapi/intelide/pciide were all
    # still Start=0 and it booted fine; on a guest where Windows has demoted them (they are
    # unused once the PV path takes over) the same transition is bugcheck 0x7B
    # INACCESSIBLE_BOOT_DEVICE, recoverable only through safe mode - which is exactly the field
    # report in forum 42717 post 27.
    # Setting them boot-start costs nothing when the hardware is absent, so this makes the
    # outcome independent of the guest's servicing history instead of a coin toss.
    # NOTE: the uninstall path re-arms the same drivers inline (search
    # emulated_storage_rearmed) - that one covers the remove-then-install upgrade, this one
    # covers the IN-PLACE major upgrade, which is the path a version-bumped MSI actually takes
    # and where the disk was measured leaving the PV path. Both are cheap and idempotent.
    # GO/NO-GO, not telemetry, whenever C: may be on the PV path ($pvBoot true or UNKNOWN): that is
    # the only case in which the intermediate boot can lose its disk, and there a failed or missing
    # re-arm used to be a WARN followed by msiexec - crossing a documented brick precondition with a
    # log line the user then cannot reach. The uninstall-first branch already treats the identical
    # hazard as a hard refusal; this path did not. With $pvBoot explicitly $false the transition
    # cannot strand the disk, so WARN-and-continue stays correct there.
    $diskAtRisk = ($pvBoot -or $null -eq $pvBoot)
    $rearm = Join-Path $Root 'rearm-inbox-disk-controllers.ps1'
    if (Test-Path -LiteralPath $rearm) {
        try {
            $out = & $rearm 2>&1
            foreach ($l in @($out | Select-Object -Last 2)) { Write-Log "  rearm: $l" }
            # VERIFY the state, do not trust the script's exit: the inbox IDE drivers Windows boots
            # emulated disks with must read back Start=0 now. (storahci is not required - absent on
            # many images; the three below are what an IDE-presented QEMU disk needs.)
            $notBoot = @()
            foreach ($svc in 'atapi', 'intelide', 'pciide') {
                $k = "HKLM:\SYSTEM\CurrentControlSet\Services\$svc"
                if (-not (Test-Path -LiteralPath $k)) { continue }
                $st = (Get-ItemProperty -LiteralPath $k -Name Start -ErrorAction SilentlyContinue).Start
                if ($st -ne 0) { $notBoot += "$svc=Start:$st" }
            }
            if ($notBoot.Count) {
                $script:Result.detail.inbox_disk_rearm = "incomplete: " + ($notBoot -join ' ')
                if ($diskAtRisk) {
                    Fail ("REFUSING to run msiexec: the inbox storage drivers are not boot-start after the re-arm (" +
                          ($notBoot -join ', ') + ") and C: is on (or may be on) the PV path - the upgrade moves " +
                          'the boot disk off the PV path for one boot, and without a boot-start IDE driver that ' +
                          'boot is 0x7B INACCESSIBLE_BOOT_DEVICE (domain destroyed under Qubes).')
                }
                Write-Log ("inbox storage re-arm incomplete (" + ($notBoot -join ', ') + ") - C: is not on the PV path, so the intermediate boot does not depend on it") 'WARN'
            } else {
                $script:Result.detail.inbox_disk_rearm = 'done'
            }
        } catch {
            $script:Result.detail.inbox_disk_rearm = "failed: $($_.Exception.Message)"
            if ($diskAtRisk) {
                Fail ("REFUSING to run msiexec: the inbox storage re-arm FAILED ($($_.Exception.Message)) and C: is on " +
                      '(or may be on) the PV path - the intermediate boot of an in-place upgrade needs a boot-start ' +
                      'IDE driver or it is 0x7B INACCESSIBLE_BOOT_DEVICE (domain destroyed under Qubes).')
            }
            Write-Log "inbox storage re-arm failed: $($_.Exception.Message) - C: is not on the PV path, continuing" 'WARN'
        }
    } else {
        $script:Result.detail.inbox_disk_rearm = 'not shipped'
        if ($diskAtRisk) {
            Fail ('REFUSING to run msiexec: rearm-inbox-disk-controllers.ps1 is not in the payload (packaging ' +
                  'regression) and C: is on (or may be on) the PV path - the intermediate boot of an in-place ' +
                  'upgrade relies on a boot-start inbox IDE driver that nothing here re-armed (0x7B risk).')
        }
        Write-Log 'rearm-inbox-disk-controllers.ps1 not in payload - C: is not on the PV path, so the intermediate boot does not depend on it' 'WARN'
    }

    # Readiness, not a timer: see the two helpers. Then 1618 (another installation in progress) is
    # a BOUNDED RETRY, not a Fail - at T+60 s into a boot it is the common transient, and a Fail
    # here used to kill the unattended install for good.
    # A TIMED-OUT SETTLE IS A FAILED PRECONDITION, not a WARN. PnP still installing devices five
    # minutes into a boot is itself a broken-guest signal, and msiexec would then install the PV
    # drivers onto an unsettled PnP stack. 'unavailable' (the cfgmgr32 P/Invoke could not load) is
    # left as the logged WARN it was: refusing every install on a compile hiccup would be a false
    # red of our own. (audit 2026-09-16 #6; both callers used to [void] this result)
    if (-not (Wait-PnpSettled -TimeoutSec 300) -and "$($script:Result.detail.pnp_settle)" -like 'timeout*') {
        Fail 'PnP still had device installs in flight after 300 s - refusing to run msiexec onto an unsettled PnP stack; a guest busy that long before the install is not one to install onto'
    }
    # Ten minutes of a held Global\_MSIExecute is not a transient; starting msiexec into it yields
    # 1603/1618 and, on the uninstall/vc_redist paths that have no retry, a Fail that clears the
    # resume task. Refuse here, with the reason, instead of proceeding into that. (audit #6)
    if (-not (Wait-WindowsInstallerIdle -TimeoutSec 600)) {
        Fail 'another Windows Installer operation held Global\_MSIExecute for 600 s - refusing to start msiexec into a busy installer; this is not a transient'
    }
    # THE PRIVATE-DISK GATE - last precondition before msiexec, and the only one of these three that
    # cannot proceed on hope: it returns only on a READY state and Fails, with the disk table, on
    # every other. The MSI's own PreparePrivateImg is a single cold `Get-Disk -Number 1` with
    # Return="ignore"; whether disk #1 is the RAW private volume at that instant is what this gate
    # establishes FIRST, waiting on the storage stack's own change event if the disk has not been
    # enumerated yet, and refusing outright if #1 is the volatile disk, mis-numbered, or non-RAW.
    # 4 of 28 clean Win10 installs (2026-09-10..14) finished with no Q: through that action; 3 graded
    # ok:true. The gate's DISKGATE lines are the table a few seconds BEFORE the action reads it, from
    # this process - the closest evidence any of them left, not the decision instant itself.
    #
    # RE-GATED ON EVERY ATTEMPT, inside the loop: the 1618 retry below sleeps and then waits up to
    # 600 s on the installer mutex before looping, so a READY taken before the first attempt can be
    # ten minutes stale by the second (review 2026-09-16, C2).
    # STOP OUR VCHAN HOLDERS ONE AT A TIME, BEFORE MSIEXEC (2026-09-27). Measured on a stalled upgrade
    # with the MSI log flushed line by line: its LAST line was "RESTART MANAGER: Successfully shut down
    # all applications that held files in use", and the guest wedged within about a second. The Restart
    # Manager had torn down, together, every process still holding our files - the qrexec agent with its
    # live wrappers and the qubesdb daemon - each closing its vchan and event channel at the same moment.
    # This installer never stopped those two services itself (its own stop step covers the GUI parts
    # only), so the bulk teardown was the MSI's. Stopped here, cleanly and in dependency order, the
    # Restart Manager finds none of them. Jev: trigger established 0.73; this fix 0.80 over disabling the
    # Restart Manager.
    # CORRECTED 2026-10-07: this comment used to say "a clean stop exits 0, so the recovery actions armed
    # after the MSI do not fire" - wrong twice. On a reinstall or an upgrade the recovery actions are armed
    # by the PREVIOUS install, i.e. right now; and the SCM restarted QdbDaemon ~5 s after this very step
    # stopped it (measured on WIN10-reinstall, 2026-10-06; the MSI was innocent).
    # CORRECTED AGAIN 2026-11-28, the CAUSE, from the source: a requested stop DOES report exit 0. The daemon's
    # stop branch (qubes-core-qubesdb v4.3.1 daemon/db-daemon.c mainloop, "service stopped, exiting") returns
    # success, its worker NO_ERROR, and SvcMain (windows-utils service.c) reports SERVICE_STOPPED with
    # dwWin32ExitCode 0. What the SCM acted on was the PROCESS DYING inside its own stop, before SERVICE_STOPPED:
    # the daemon's per-client threads are never joined, and one that woke after QpsDestroy freed the pipe server
    # faulted in it (c0000005, measured 2026-10-26; fixed in windows-utils by QPSDESTROYED, pipe-server.c). A
    # death before SERVICE_STOPPED is a crash to the SCM, so armed recovery restarts the service (restart/5000 -
    # the ~5 s); disarmed, the same death is event 7034 and nothing restarts it - win11r-thold 2026-11-24, the
    # 4.3.35 daemon this upgrade replaced, the one such death in 509 upgrade runs. A daemon whose windows-utils
    # predates QPSDESTROYED can still die here. Recovery is therefore DISARMED before each stop below, and
    # re-armed by Set-QubesServiceRecovery at the end of the stage.
    # A wait that runs out is an ERROR-CLASS detail (vchan_prestop), graded by the harness - never a
    # quiet fall-back to the bulk teardown.
    $prestop = [ordered]@{}
    foreach ($svc in 'QrexecAgent', 'QdbDaemon') {
        $s = Get-Service -Name $svc -ErrorAction SilentlyContinue
        if (-not $s) { $prestop[$svc] = 'absent'; continue }
        if ($s.Status -eq 'Stopped') { $prestop[$svc] = 'already-stopped'; continue }
        [void](Suspend-QubesServiceRecovery -Name $svc)   # the relauncher first (R1)
        Set-QwtRuntimeAffinity -Site "pre-msiexec, before $svc stops"   # a service the SCM restarted since starts unpinned
        $svcPid = (Get-CimInstance Win32_Service -Filter "Name='$svc'" -ErrorAction SilentlyContinue).ProcessId
        try { Stop-Service -Name $svc -Force -ErrorAction Stop } catch { Write-Log "Stop-Service $svc threw: $($_.Exception.Message)" 'WARN' }
        $t0 = Get-Date; $done = $false
        while (((Get-Date) - $t0).TotalSeconds -lt 60) {
            $st = (Get-Service -Name $svc -ErrorAction SilentlyContinue).Status
            $alive = $svcPid -and (Get-Process -Id $svcPid -ErrorAction SilentlyContinue)
            if ($st -eq 'Stopped' -and -not $alive) { $done = $true; break }
            Start-Sleep -Milliseconds 250
        }
        $el = [math]::Round(((Get-Date) - $t0).TotalSeconds, 1)
        if ($done) {
            $prestop[$svc] = "stopped:${el}s"
            Write-Log "pre-msiexec: $svc stopped and its process exited in ${el}s"
        } else {
            $prestop[$svc] = "TIMEOUT:${el}s"
            $script:Result.detail.vchan_prestop_failed = $true
            Write-Log "pre-msiexec: $svc did NOT stop within 60 s - the Restart Manager will tear it down in bulk (the measured stall trigger)" 'ERROR'
        }
    }
    $script:Result.detail.vchan_prestop = (($prestop.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ' ')
    Stop-QwtUpdateTasks -Site 'pre-msiexec' -Record
    Write-QwtStep 'msi'
    $msiTries = 0
    while ($true) {
        $msiTries++
        [void](Wait-PrivateDiskReady -TimeoutSec 120)
        $p = Start-Process msiexec.exe -Wait -PassThru -ArgumentList $msiArgs
        if ($p.ExitCode -eq 1618 -and $msiTries -lt 4) {
            Write-Log "msiexec returned 1618 (another installation in progress) on attempt $msiTries - waiting for Windows Installer and retrying" 'WARN'
            $script:Result.detail.msiexec_1618_retries = $msiTries
            Start-Sleep -Seconds 15
            # Ten minutes of a held Global\_MSIExecute is not a transient; starting msiexec into it yields
    # 1603/1618 and, on the uninstall/vc_redist paths that have no retry, a Fail that clears the
    # resume task. Refuse here, with the reason, instead of proceeding into that. (audit #6)
    if (-not (Wait-WindowsInstallerIdle -TimeoutSec 600)) {
        Fail 'another Windows Installer operation held Global\_MSIExecute for 600 s - refusing to start msiexec into a busy installer; this is not a transient'
    }
            continue
        }
        break
    }
    if ($p.ExitCode -notin 0, 3010) { Fail "msiexec failed with $($p.ExitCode) - see $msiLog" }
    Write-Log "QWT_INSTALL_OK rc=$($p.ExitCode)"
    $script:Result.detail.msiexec_rc = $p.ExitCode
    $script:Result.detail.addlocal = $addlocal
    # ---- POST-MSI-ORDER-BEGIN
    # THE ORDER HERE IS THE PRODUCT (docs/ADR-boot.md 1 and 2): after msiexec, FIRST the xenbus_monitor safety stop
    # (the one thing that may not wait - a monitor the MSI re-registered answers a parked reboot request and
    # restarts the guest mid-stage), THEN QdbDaemon started and observed running and READY (the device work
    # reads the live qubesdb) with QrexecAgent HELD - no qrexec service is open while this stage does its
    # device work - and ONLY THEN any further step - recovery arming, the Event Log source, the death
    # reporter, the feature check, the disk probe, the GUI quiesce, the PV driver installs, the IDD surgery.
    # QrexecAgent starts at the QREXEC-RELEASE site after the last device-work step (Start-HeldQrexecAgent).
    # Nothing is inserted between msiexec and the serialized start; the offline suite asserts this order.
    # The new product owns the bin directory from here: the old binaries the sweep moved aside are
    # no longer a rollback target (Fail after this point leaves the NEW product in place).
    $script:MsiInstallCompleted = $true
    $script:SerialStartDone = $false
    try {
        Remove-SweptAside

        # Re-assert AFTER the install too: the MSI lays the service down fresh (auto-start, new
        # service key), losing both the disable and the AutoReboot value written before it.
        # -FatalIfSurvives here as at the two sites before msiexec: a monitor that outlives this stop is
        # the process that reboots the guest mid-stage-2, and the WARN-and-continue this was let it.
        Disable-XenbusMonitor -Why 'after msiexec: MSI re-registered the service' -FatalIfSurvives

        # QWT'S SERVICES, ONE AT A TIME (SVC-SERIAL-START region). The MSI was asked to leave them stopped
        # (QWTNG_SERIALSTART=1); first that is checked, then QdbDaemon is started and observed running and
        # ready; QrexecAgent is HELD for the device work (docs/ADR-boot.md 2); QubesGuiWatchdog is held for
        # the quiesce.
        Assert-NoServiceStartedByMsi
        Write-QwtStep 'services'
        Start-QwtServicesSerially
        $script:SerialStartDone = $true
    } finally {
        # NO EXIT PATH AFTER msiexec MAY LEAVE THE SERVICES STOPPED (Jev review 2026-10-04: the top concern, 0.63). The MSI used
        # to start them inside msiexec; now only the serialized start does. A step above that throws, or Fails (Fail -> exit
        # unwinds through this finally), still gets them started - one at a time, exactly as above - and the log says why.
        # QrexecAgent stays HELD by that start too: the exit path itself (Fail, or the main catch the throw lands in) starts it
        # before the RESULT (Start-HeldQrexecAgent), so no exit that does not power off leaves it stopped.
        if (-not $script:SerialStartDone) {
            Write-Log 'a step between msiexec and the serialized start ended early - starting QWT''s services anyway (the MSI no longer does)' 'ERROR'
            try { Start-QwtServicesSerially } catch { Write-Log "the serialized start after an early exit failed too: $($_.Exception.Message)" 'ERROR' }
            $script:SerialStartDone = $true
        }
    }

    # The MSI has just (re)registered QdbDaemon/QrexecAgent/QubesGuiWatchdog with no failure actions,
    # so this has to run AFTER it, every time - see Set-QubesServiceRecovery for the measurement. AFTER
    # the serialized start too, on purpose: a failed start is reported by the start itself, not retried
    # unobserved by the SCM under it (see the SVC-SERIAL-START header).
    Set-QubesServiceRecovery

    # ONE REPORTER FOR EVERY DEATH (docs/ADR-supervision.md 2-3): our Event Log source, and the
    # event-triggered task that turns the system's own records of a crash, a service death or a task
    # failure of ours into the dom0 notification. Same non-fatal shape as the recovery arming: the
    # install is good without it, the RESULT names the gap (event_source / death_reporter) and
    # result-flags.py grades it red.
    Register-QwtEventSource
    Register-QwtDeathReporter -Root $Root
    # ---- POST-MSI-ORDER-END

    # --- prove the install put OUR agent on disk ------------------------------------
    # Without this the script would report success for an install that silently kept a
    # previously present stock binary.
    $installed = 'C:\Program Files\Qubes Tools\bin\gui-agent.exe'
    # VERIFY THE OUTCOME, NOT THE INPUT. detail.addlocal above is what we ASKED for. On the
    # same-version path REINSTALL=ALL overrides ADDLOCAL and skips every feature recorded Absent, so
    # a guest installed with /nodisk and re-run without it kept PvDriversDisk absent while msiexec
    # exited 0 and gui-agent.exe (feature Gui, Installed) passed the only check there was. Ask
    # Windows Installer which requested features are actually LOCAL (3).
    $featureCheck = {
        param([string[]]$Want)
        $missing = @(); $states = [ordered]@{}
        try {
            $prods = @(Get-InstalledQwt | Where-Object { $_.IsMsi })
            $code = $null
            foreach ($pc in $prods) {
                $probe = Get-QwtFeatureStates -ProductCode $pc.ProductCode -Features @('Core')
                if ($probe['Core'] -ne -1) { $code = $pc.ProductCode; break }
            }
            if (-not $code) { throw "no registered QWT product answers FeatureState (codes: $(($prods | ForEach-Object { $_.ProductCode }) -join ' '))" }
            $states = Get-QwtFeatureStates -ProductCode $code -Features $Want
            foreach ($f in $Want) { if ($states[$f] -ne 3) { $missing += "$f=$($states[$f])" } }
        } catch {
            # Missing data FAILS the check rather than passing it: an unanswerable query is reported
            # as such and treated like a missing feature below.
            $missing += "query-error: $($_.Exception.Message)"
        }
        return @{ missing = $missing; states = $states }
    }
    $fc = & $featureCheck $features
    $script:Result.detail.features_installed = $fc.states
    if ($fc.missing.Count) { Write-Log ("requested features NOT installed (LOCAL=3): " + ($fc.missing -join ', ')) 'WARN' }
    if (-not (Test-Path -LiteralPath $installed) -or $fc.missing.Count -gt 0) {
        # SAME-VERSION REINSTALL RECOVERY (measured 2026-08-29 on win10-clean, 4.3.15 over 4.3.15).
        #
        # REINSTALL=ALL acts ONLY on features Windows Installer records as already installed. If a
        # feature is recorded Absent it is skipped outright - the MSI log says it plainly:
        #     Feature: Gui;  Installed: Absent;  Request: Null;  Action: Null
        # and ADDLOCAL is overridden while REINSTALL is present, so msiexec exits 0 having installed
        # nothing. Combined with the leftover sweep above - which deliberately DELETES gui-agent.exe
        # and gui-watchdog.exe before msiexec runs - the guest is left with no agent at all and a
        # "successful" install. This check caught it; that is what it is for.
        #
        # Recovery: re-run WITHOUT REINSTALL. With no REINSTALL property, ADDLOCAL is honoured and an
        # Absent feature is installed normally. Bounded to ONE retry, and the same existence test
        # decides afterwards - a retry that does not produce the binary still Fails.
        if ($script:SameVersionReinstall) {
            Write-Log ("gui-agent.exe absent or requested features not LOCAL after REINSTALL=ALL - the MSI " +
                       "records a feature as Absent, which REINSTALL skips. Retrying ONCE with ADDLOCAL only.") 'WARN'
            # THE RETRY GETS THE MAIN PASS'S PRECONDITION: nothing of ours holds a file of the package. Between the two
            # passes the serial start brought QdbDaemon up (recovery armed), and QwtngNetSetup runs from boot; with
            # REINSTALLMODE=amus the Restart Manager closed both in one session - the bulk teardown the pre-msiexec stop
            # exists to prevent (2026-09-27) - and, through the in-process qubesdb read Read-QwtQubesDbValue no longer
            # does, the installer itself. Measured 2026-11-26 WIN10-reinstall: RestartManager 10002 for 'Qubes PV NIC
            # address applier' 00:52:04, 'QubesDB daemon' 00:52:06, 'Windows PowerShell' 00:52:06. So: disarm the
            # relauncher, stop by the SCM's pid, and refuse the retry if one survives.
            $retryStop = [ordered]@{}
            foreach ($svc in 'QdbDaemon', 'QwtngNetSetup') {
                [void](Suspend-QubesServiceRecovery -Name $svc)
                $st = Stop-ServiceProcess -Name $svc -TimeoutSec 60
                $retryStop[$svc] = if (-not $st.present) { 'absent' } else { $st.detail }
                if ($st.present -and -not ($st.stopped -and $st.gone)) {
                    $script:Result.detail.retry_prestop = (($retryStop.GetEnumerator() | ForEach-Object { "$($_.Key): $($_.Value)" }) -join '; ')
                    Fail "before the ADDLOCAL-only retry: $svc did not stop ($($st.detail)) - the Restart Manager would close it, and the measured stall trigger is that teardown"
                }
            }
            $script:Result.detail.retry_prestop = (($retryStop.GetEnumerator() | ForEach-Object { "$($_.Key): $($_.Value)" }) -join '; ')
            Write-Log "before the ADDLOCAL-only retry: $($script:Result.detail.retry_prestop)"
            # Same QWTNG_SERIALSTART=1 as the main run: this msiexec may install a feature whose service was
            # Absent, and that service is then started below, serially, like the others - never by the MSI.
            $retryArgs = @('/i', "`"$msi`"", '/qn', '/norestart', "ADDLOCAL=$addlocal", $serialProp,
                           'REBOOT=ReallySuppress', 'REINSTALLMODE=amus', 'MSIFASTINSTALL=7',
                           '/l*v+!', "`"$msiLog`"")
            $rp = Start-Process msiexec.exe -Wait -PassThru -ArgumentList $retryArgs
            Write-Log "  ADDLOCAL-only retry exit=$($rp.ExitCode)"
            $script:Result.detail.same_version_addlocal_retry = $rp.ExitCode
            # Judged on its own: a retry that returned 1603/1618 used to fall through to the existence
            # test and be reported as 'msiexec reported success but gui-agent.exe does not exist' -
            # the wrong cause, in the one line the reader gets.
            if ($rp.ExitCode -notin 0, 3010) { Fail "the ADDLOCAL-only retry failed with $($rp.ExitCode) - see $msiLog" }
            # The serialized start, again: a service this retry newly registered is Stopped and is started
            # here in order; one the first pass already started is observed running and left alone. The
            # post-msiexec "none running" assertion is NOT repeated here - the first pass legitimately left
            # QdbDaemon/QrexecAgent running, so it could not tell our start from the MSI's.
            Start-QwtServicesSerially -AfterRetry
            # The relauncher the pre-retry stop disarmed goes back on, after the start as at the first pass. QwtngNetSetup's
            # is not Set-'s: its recorded reading is restored here, because pvnic-selfprime - later in this stage, which
            # recreates that service and arms it - may not run (not in the payload, no csc, a failed build) and the stage
            # then completes with no relauncher for it (Mythos re-audit 2026-12-06, :4066).
            Set-QubesServiceRecovery
            Resume-QubesServiceRecovery -Name 'QwtngNetSetup'
            $fc = & $featureCheck $features
            $script:Result.detail.features_installed = $fc.states
        }
        if (-not (Test-Path -LiteralPath $installed)) {
            Fail "msiexec reported success but $installed does not exist"
        }
        if ($fc.missing.Count -gt 0) {
            Fail ("msiexec reported success but these requested features are NOT installed: " +
                  ($fc.missing -join ', ') + " (ADDLOCAL=$addlocal) - see $msiLog")
        }
        Write-Log 'gui-agent.exe / requested features recovered by the ADDLOCAL-only retry'
    }
    Write-Log ("requested features verified LOCAL: " + (($fc.states.Keys | ForEach-Object { "$_=$($fc.states[$_])" }) -join ' '))

    # --- DIAGNOSTIC ONLY: what the disks look like AT INSTALL TIME ------------------------------
    # NO BEHAVIOUR. This exists because two attempted fixes for the missing private image were
    # built on the wrong machine state and both had to be reverted (91aafb5/b6d7a4b, bd1af0f).
    #
    # The stock prepare-private-img.ps1, run by the MSI's deferred PreparePrivateImg action, is:
    #     $disk1 = Get-Disk -Number 1
    #     ... -eq 'XENSRC PVDISK' -or -eq 'QEMU HARDDISK' ... -and PartitionStyle -eq 'RAW'
    #     if ($match) { Initialize-Disk -Number 1; New-Volume -DiskNumber 1 -DriveLetter Q ... }
    # so it prepares disk NUMBER 1 and nothing else, and whether that is the private volume
    # depends on how Windows enumerates three PV disks AT THIS MOMENT - not on a booted guest,
    # where every measurement so far was taken, and where the answer is different because the
    # guest is still on the EMULATED path here ("PV boot-disk probe: C: on the PV path = False").
    #
    # Record it, change nothing, and build the fix from what this says.
    try {
        $qNow = Test-Path -LiteralPath 'Q:\'
        Write-Log "DISKPROBE: Q:\ present=$qNow"
        foreach ($d in (Get-Disk -ErrorAction SilentlyContinue | Sort-Object Number)) {
            Write-Log ("DISKPROBE: #{0} '{1}' {2}GB style={3} bus={4} sn='{5}' loc='{6}'" -f `
                       $d.Number, $d.FriendlyName, [math]::Round($d.Size/1GB,1),
                       $d.PartitionStyle, $d.BusType, $d.SerialNumber, $d.Location)
        }
    } catch {
        Write-Log "DISKPROBE: threw: $($_.Exception.Message)" 'WARN'
    }

    # --- DETECTION ONLY. THIS IS NOT THE FIX. ---------------------------------------------------
    # Two attempted FIXES for the missing private image were built on machine state that turned out
    # to be wrong, and both were reverted (91aafb5/b6d7a4b, bd1af0f/ca4275f). The fix stays reverted
    # until the enumeration from a FAILING run says what to key on. Nothing here creates, initialises
    # or repairs a disk.
    #
    # But the revert took the loud failure out along with the retry, and that is its own defect: with
    # MoveUsers installed and Q: absent, the MSI registers a C:\Users -> Q:\Users redirect whose
    # target does not exist, and LogDir is seeded to 'Q:\Qubes Logs' (see the registry seed above),
    # so every gui-agent log is written to a volume that is not there. That install is not usable,
    # and without this it is reported as a SUCCESS - the guest is graded green and the breakage is
    # found later, somewhere else, as a missing log. Missing data fails: say so here, loudly, at the
    # point the evidence is still on screen.
    #
    # Only when MoveUsers was actually requested. With -NoMoveUsers the profile stays on the root
    # volume by design and an absent private image is not this install's problem.
    if (-not $NoMoveUsers -and -not (Test-Path -LiteralPath 'Q:\')) {
        # DISARM THE BOOT-CRITICAL JUNCTION BEFORE FAILING. Failing while leaving this armed is
        # worse than not checking at all.
        #
        # MoveUsers registers relocate-dir.exe under Session Manager!BootExecute, and the MSI does
        # that during msiexec (above) - BEFORE this check. So by the time we know Q: is missing, the
        # guest already carries a BOOT-TIME instruction to turn C:\Users into a junction onto a
        # volume that does not exist. BootExecute images run before the Session Manager brings up
        # services, ahead of essentially everything, and this one is documented BOOT-CRITICAL. Fail
        # here without removing it and the next boot executes a boot-critical operation against a
        # missing target, on the directory holding every user profile.
        #
        # Both missing-Q: events rebooted after this point. Whatever ultimately causes Q: to go
        # missing, THIS is the step that turns it into a damaged guest, and it is ours to not do.
        # Removing the entry is safe in the other direction too: with no Q: there is nothing for
        # relocate-dir to move, so the entry has no legitimate work on this boot either way.
        #
        # Surgical: only OUR entry, matched the way the bind-dirs block matches its own, leaving
        # autochk and anything else untouched. A failure to disarm is reported and does not mask
        # the Fail below.
        try {
            $smKey = 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager'
            $be = @((Get-ItemProperty -LiteralPath $smKey -Name BootExecute -ErrorAction Stop).BootExecute)
            $armed = @($be | Where-Object { $_ -match '(?i)relocate-dir' })
            if ($armed.Count -gt 0) {
                $kept = @($be | Where-Object { $_ -notmatch '(?i)relocate-dir' })
                if ($kept.Count -eq 0) { throw 'refusing to write an EMPTY BootExecute' }
                Set-ItemProperty -LiteralPath $smKey -Name BootExecute -Value ([string[]]$kept) -Type MultiString -ErrorAction Stop
                Write-Log ("private image: DISARMED the boot-critical C:\Users junction - removed " +
                           ($armed -join ' | ') + " from BootExecute because its target volume does not exist. " +
                           "BootExecute is now (" + ($kept -join ' | ') + ")") 'WARN'
                $script:Result.detail.relocate_dir_disarmed = $true
            } else {
                Write-Log 'private image: no relocate-dir entry in BootExecute - nothing to disarm'
                $script:Result.detail.relocate_dir_disarmed = $false
            }
        } catch {
            # Say so LOUDLY: this is the dangerous outcome - the guest reboots with the junction
            # still armed - and it must not be buried under the Fail that follows.
            Write-Log ("private image: COULD NOT DISARM the C:\Users junction ($($_.Exception.Message)). " +
                       "The guest still carries a BootExecute relocate-dir entry pointing at a volume " +
                       "that does not exist - do NOT reboot it before clearing that entry by hand.") 'WARN'
            $script:Result.detail.relocate_dir_disarmed = "failed: $($_.Exception.Message)"
        }
        Fail ('the private image is not available as Q: after the MSI, and MoveUsers was installed. ' +
              'The C:\Users -> Q:\Users redirect and LogDir=Q:\Qubes Logs both point at a volume that ' +
              'does not exist, so this install is NOT usable. The DISKPROBE lines immediately above ' +
              'are the enumeration at the moment of failure - that is the evidence the fix is waiting ' +
              'on. Use -NoMoveUsers only if you deliberately want the profile left on the root volume.')
    }

    $haveHash = (Get-FileHash -LiteralPath $installed -Algorithm SHA256).Hash.ToLowerInvariant()
    $wantHash = $null
    $mf = Join-Path $Root 'MANIFEST.json'
    if (Test-Path -LiteralPath $mf) {
        $m = Get-Content -LiteralPath $mf -Raw | ConvertFrom-Json
        if ($m.PSObject.Properties.Name -contains 'reference_binaries') {
            $wantHash = $m.reference_binaries.'gui-agent.exe'
        }
    }
    $script:Result.detail.installed_gui_agent_sha256 = $haveHash
    if ($wantHash) {
        $script:Result.detail.expected_gui_agent_sha256 = $wantHash
        if ($haveHash -ne $wantHash.ToLowerInvariant()) {
            Fail "installed gui-agent.exe is $haveHash but the package was built with $wantHash - the MSI did not deliver our agent"
        }
        Write-Log "installed gui-agent.exe matches the package manifest ($haveHash)"
        # EVERY reference binary, not just gui-agent.exe. The leftover sweep moves gui-watchdog.exe
        # aside too, and a sweep that could not (locked image) leaves the OLD one for the MSI's
        # file-versioning rule to keep - a stale watchdog under a verified agent passed as success.
        $binRoot = Split-Path -Parent $installed
        $refMismatch = @()
        foreach ($rb in @($m.reference_binaries.PSObject.Properties)) {
            if ($rb.Name -eq 'gui-agent.exe') { continue }   # checked above
            $rbPath = Join-Path $binRoot $rb.Name
            if (-not (Test-Path -LiteralPath $rbPath)) { $refMismatch += "$($rb.Name): MISSING"; continue }
            $rbHave = (Get-FileHash -LiteralPath $rbPath -Algorithm SHA256).Hash.ToLowerInvariant()
            if ($rbHave -ne "$($rb.Value)".ToLowerInvariant()) { $refMismatch += "$($rb.Name): installed $rbHave, package $($rb.Value)" }
            else { Write-Log "installed $($rb.Name) matches the package manifest ($rbHave)" }
        }
        if ($refMismatch.Count) {
            Fail ("the MSI did not deliver every reference binary: " + ($refMismatch -join '; '))
        }
        # Set on the success path too - it was only ever set to $false, so a consumer of the RESULT
        # could not tell 'verified' from 'field absent'.
        $script:Result.detail.agent_hash_verified = $true
    } else {
        Write-Log 'MANIFEST.json has no reference_binaries - cannot verify the installed agent' 'WARN'
        $script:Result.detail.agent_hash_verified = $false
    }

    # --- QUIESCE THE GUI-AGENT FOR THE REST OF STAGE 2 --------------------------------
    # ELIMINATE THE WINDOW, do not police it (owner 2026-09-08: "our task is to eliminate all race
    # conditions to make sure everything goes the defined path or gracefully fails and never ends
    # in undefined state").
    # The MSI registers QubesGuiWatchdog. Until the serialized start (SVC-SERIAL-START, 2026-10-04) it also
    # STARTED it, so from here the agent - and the WGC broker it launches into the session - was live while
    # stage 2 still had to: install xenvif and xencons
    # (PV drivers, pending reboot), stage and create the IDD display device, and DISABLE the
    # adapter the desktop is running on. A capture agent seconds old, a broker mid-launch, a shell
    # announcing freshly arrived removable volumes, and three driver packages pending reboot is not
    # a state anything was designed for, and on 2026-09-08 a clean install stopped dead inside it.
    # There is no defined behaviour to fall back on there, so the state is removed instead: the
    # agent does not run during the second half of its own installation.
    # NOT brought back in this boot (a restarted agent maps no windows - owner 2026-12-15): the untouched
    # service start types bring it up at the qube's next start, with the device topology already final.
    # ---- GUI-QUIESCE-BEGIN  (tools/tests/procown-sites-test.ps1 extracts this block by marker)
    $script:GuiQuiesced = $false
    $quiesceStoppedNow = $false   # a watchdog this block actually stopped (the settle below is for that case only)
    try {
        $wd = Get-Service -Name 'QubesGuiWatchdog' -ErrorAction SilentlyContinue
        if ($wd -and $wd.Status -ne 'Stopped') {
            Warn-DisplayBlackout
            Write-Log 'stopping QubesGuiWatchdog for the rest of stage 2 (it stays stopped until the qube starts again)'
            # THE OWNER STOPS ITS CHILD. The watchdog started gui-agent.exe and holds its handle; since
            # 2026-10-03 (watchdog.c StopOwnAgent) its service stop signals QGA_SHUTDOWN, waits on that
            # handle, terminates it if it must, and reports STOPPED only once the agent is gone. So the
            # whole quiesce is: stop the SERVICE and wait for the service's own process (its SCM-reported
            # pid, by handle). Nothing here finds a process by name and kills it - that was this block
            # until 2026-10-03 (gui-watchdog, then gui-agent/wgcbroker/notifhost, each Get-Process -Name'd
            # and Kill()ed: any process with that name, i.e. something this installer did not start;
            # owner's rule, docs/ADR-updater.md 12.4).
            $wdStop = Stop-ServiceProcess -Name 'QubesGuiWatchdog' -TimeoutSec 30
            Write-Log "QubesGuiWatchdog: $($wdStop.detail)"
            # Quiesced = the SERVICE reached Stopped (a stop that threw inside the helper did not; the
            # survivor count below says so).
            $script:GuiQuiesced = [bool]$wdStop.stopped
            $quiesceStoppedNow = [bool]$wdStop.stopped
        } elseif ($script:GuiWatchdogHeld) {
            # The serialized start after msiexec HELD the watchdog instead of starting it (SVC-SERIAL-START):
            # held IS quiesced - nothing ran, nothing to stop - and it stays stopped until the next start.
            Write-Log 'QubesGuiWatchdog held by the serialized start - never started in this stage; counted as quiesced (it stays stopped until the qube starts again)'
            $script:GuiQuiesced = $true
        } else {
            Write-Log 'QubesGuiWatchdog not running - nothing to quiesce before the stage-2 device work'
        }
    } catch {
        Write-Log ("could not stop QubesGuiWatchdog: $($_.Exception.Message) - nothing is killed in its place; " +
                   'if the agent is still running after the settle, the IDD activation refuses to run') 'WARN'
    }
    # CLOSE THE ASYNC LAUNCH WINDOW. The agent starts wgcbroker/notifhost through Task Scheduler
    # (`schtasks /run`, asynchronous) and its supervisors re-issue that every few seconds; a /run
    # already queued when the agent exits still starts the helper into the session a moment later - a
    # capture broker holding a WGC session on the monitor exactly while the IDD is created and the
    # adapter disabled. The agent recreates these tasks on every launch (delete + create + run), so
    # deleting the definitions costs nothing and makes a queued start impossible. These are OUR tasks,
    # registered by our agent; ending a task we own is not a kill by process name.
    foreach ($tn in 'Qubes-WgcBroker', 'Qubes-NotifBridge', 'Qubes-NotifRestore', 'Qubes-NotifDirect') {
        try { & schtasks.exe /End /TN $tn *>$null } catch { }
        try { & schtasks.exe /Delete /TN $tn /F *>$null } catch { }
    }
    $global:LASTEXITCODE = 0
    # THE GRACEFUL REQUEST, as a belt. With the new watchdog the service stop has already taken the
    # agent down and this finds nothing. It matters when the watchdog stop above threw (SCM busy right
    # after the MSI's StartServices is exactly when it does) or when an agent no watchdog owns is
    # running: QGA_SHUTDOWN is the agent's own stop interface and lets it drop its framebuffer grants
    # itself. Grants are NOT released by process death - capture.c at its revoke site: "grants are not
    # automatically revoked when the xeniface device handle is closed" - only on the agent's own exit
    # path, which is why this quiesce asks and never kills: a killed agent leaves dom0 mapping pages
    # of a dead process while stage 2 re-enumerates xenbus children under them. Asks and waits by
    # handle; survivors are counted below.
    $null = Request-GuiAgentExit -WaitMs 8000
    # THE HELPERS LEAVE ON THEIR OWN. wgcbroker exits when the agent's section says Shutdown, when the
    # agent's process ends, or after 10 s without the agent's heartbeat; the toast bridge polls the
    # agent's stop file every pass and probes the agent every 30 s. Wait for them, bounded, counting by
    # name - counting is not a kill. (findings/issues.md P3: Get-Process lists the broker and the bridge
    # under their 8.3 names WGCBRO~1 / NOTIFH~1, a blind spot this change does not alter.)
    $helperDeadline = (Get-Date).AddSeconds(30)
    while ((Get-Date) -lt $helperDeadline) {
        if (@(Get-Process -Name 'gui-agent', 'wgcbroker', 'notifhost' -ErrorAction SilentlyContinue).Count -eq 0) { break }
        Start-Sleep -Milliseconds 500
    }
    # GUARD:quiescebyname
    # Let an in-flight AcquireNextFrame and the framebuffer grant go away before any device moves
    # under them: the agent re-grants on resolution change, and that path reaches into the kernel
    # (xeniface gnttab IOCTLs). Only when this block actually stopped a running watchdog - a watchdog
    # the serialized start HELD never ran, so there is nothing in flight to let go.
    if ($quiesceStoppedNow) { Start-Sleep -Seconds 3 }
    # ASSERT IT HELD. A quiesce that quietly failed leaves the display surgery running under a live
    # capture agent - the condition it exists to remove - while the log says it was quiesced. The
    # IDD activation below REFUSES to run when this did not hold (it throws into its loud failure
    # path, VGA untouched) - the surgery under a live agent is the 2026-09-08 freeze, and entering it
    # knowingly with an ERROR line attached is not a defined path either. The survivors are REPORTED
    # with their pids and NOT killed: they are not this installer's processes.
    $stillUp = @(Get-Process -Name 'gui-watchdog', 'gui-agent', 'wgcbroker', 'notifhost' -ErrorAction SilentlyContinue)
    $script:GuiQuiesceHeld = ($stillUp.Count -eq 0)
    if ($stillUp.Count -gt 0) {
        Write-Log ('QUIESCE DID NOT HOLD: still running after the settle - ' +
                   (($stillUp | ForEach-Object { "$($_.ProcessName)/$($_.Id)" }) -join ', ') +
                   ' - not killed (not started by this installer). The IDD activation will refuse to run under a live capture agent.') 'ERROR'
        $script:Result.detail.gui_quiesce_failed = (($stillUp | ForEach-Object { $_.ProcessName }) -join ',')
    }
    $script:Result.detail.gui_quiesced_for_stage2 = $script:GuiQuiesced
    # ---- GUI-QUIESCE-END

    # --- Start Menu app-menu entry (docs/ADR-windows.md 7.4) ---------------------------------
    # The Windows Start menu is a regular dom0 app-menu entry. install-start-shortcut.ps1 writes the
    # windowless opener and the all-users 'Start Menu.lnk' that qubes.GetAppMenus reports to dom0, and
    # removes both on a guest whose own shell takes the Windows key (service.enableWinKey) - one source
    # for the installer and the rig. The agent presents the Start it opens (SeamlessStart, default on).
    # /disablestartmenu withdraws the entry along with the Start menu itself (Set-QwtPrivacyDefaults).
    $sms = Join-Path $Root 'install-start-shortcut.ps1'
    if (Test-Path -LiteralPath $sms) {
        $smOut = @($(if ($DisableStartMenu) { & $sms -Remove 2>&1 } else { & $sms 2>&1 }) | ForEach-Object { "$_" })
        $smJson = @($smOut | Where-Object { $_ -match '^\{' }) | Select-Object -Last 1
        Write-Log "Start Menu app-menu entry: $smJson"
        $script:Result.detail.start_menu_shortcut = if ($smJson -match '"lnk":true') { 'installed' }
            elseif ($smJson -match '"reason":"requested"') { 'not-installed-disablestartmenu' }
            elseif ($smJson -match '"reason":"enableWinKey') { 'not-installed-own-shell' }
            else { 'not-installed: ' + (($smOut | Select-Object -Last 2) -join ' ') }
    } else {
        Write-Log 'install-start-shortcut.ps1 is not in the payload - no Start Menu app-menu entry' 'WARN'
        $script:Result.detail.start_menu_shortcut = 'missing-from-payload'
    }

    # (The netvm-hotplug re-apply task, QubesNetworkReapply, is decided AFTER pvnic-selfprime has
    # run - see the block below the PV NIC priming - because that step deletes the stock
    # network-setup.exe the task would point at.)

    # --- PV network fix: xenvif that can actually bind xennet -----------------------
    Write-QwtStep 'pvnet'
    # SHIPPED BY DEFAULT (not optional): QWT 4.2.2's own xenvif tops out at VIF interface
    # REV_09000004 while its xennet requires REV_09000005, so the XENVIF NET child can
    # never bind and Windows falls back to the QEMU-emulated Realtek NIC. Measured on a
    # clean Qubes 4.3 guest 2026-08-07; stock QWT is affected identically (our PV binaries
    # are byte-identical to stock's). Upstream added rev 5 in xenvif 4608bc1 "Use UNPLUG
    # v3"; we build xenvif from xenbits master and install it here, AFTER the MSI, so it
    # upgrades the one the MSI just laid down.
    # Proven on win10-clean: Realtek RTL8139C+ -> Xen PV Network Device #0, gateway
    # reachable.
    # The refusal flag must EXIST before anything reads it: this script runs under
    # Set-StrictMode, where reading an unset variable is a terminating error. Measured
    # 2026-09-25 - the first version set it only in the refusal branch, so on a guest with a
    # HEALTHY clock the xencons gate read an undefined variable and failed the whole install
    # with "Die Variable ... kann nicht abgerufen werden". A guard that breaks the good path
    # is worse than the hang it prevents.
    $global:QwtClockSkewRefusal = $false

    # Clock sanity is checked for the WHOLE PAYLOAD in Assert-PayloadClockSane, called from
    # Assert-Stage1Preflight (terminal, before anything mutates) and from Import-PayloadCerts
    # (both stages, before msiexec installs its own drivers). The per-driver calls below are the
    # SECOND BELT, in the same spirit as the other stage-2 re-checks: the clock can change
    # between the preflight and here, and stage 2 runs on a later boot than stage 1.

    $pvDir = Join-Path $Root 'pv-drivers'
    $pvInf = Join-Path $pvDir 'xenvif.inf'
    if (Test-Path -LiteralPath $pvInf) {
        # Trust the signer FIRST: testsigning permits self-signed drivers, but an untrusted
        # publisher fails the driver-store add with 0xE0000247 (measured, same day).
        $pvCer = Join-Path $pvDir 'xenvif-signer.cer'
        if (Test-Path -LiteralPath $pvCer) {
            foreach ($store in 'Root', 'TrustedPublisher') {
                try { $out = & certutil.exe -addstore -f $store $pvCer 2>&1 } catch { $out = "$_" }
                Write-Log "  certutil ${store}: rc=$LASTEXITCODE"
            }
        } else {
            Write-Log 'pv-drivers/xenvif-signer.cer missing - the driver store add will likely fail' 'WARN'
        }
        if (-not (Test-SigningClockSane $pvCer 'xenvif')) {
            $global:QwtClockSkewRefusal = $true
            $script:Result.detail.pv_xenvif = 'refused: guest clock skew'
            $script:Result.detail.clock_skew_refusal = $true
            Write-Log 'skipping ALL PV driver installs - the clock must be fixed first' 'ERROR'
        } else {
        # The default arm keeps the call written out literally: installer-clock-gate-selftest anchors on this
        # exact source text.
        $pvStageOnly = Get-PvStageOnly
        $global:LASTEXITCODE = $null   # stale-exit-code trap, see Set-BootResume
        if ($pvStageOnly) {
            Write-Log 'staging xenvif into the driver store (no /install - the next boot binds it)'
            try { $out = & pnputil.exe /add-driver $pvInf 2>&1 } catch { $out = "$_" }
        } else {
            Write-Log 'installing xenvif (PV network interface fix)'
            try { $out = & pnputil.exe /add-driver $pvInf /install 2>&1 } catch { $out = "$_" }
        }
        $out | ForEach-Object { Write-Log "  pnputil(xenvif): $_" }
        # 259 = no more items (nothing to do); 3010 = success, reboot required - stage 2
        # always reboots. Anything else is a real failure, but NOT fatal to the install:
        # the guest still works on the emulated NIC, which is the pre-fix status quo.
        if ($LASTEXITCODE -notin 0, 259, 3010) {
            Write-Log "xenvif install returned $LASTEXITCODE - PV networking may stay on the emulated NIC" 'WARN'
            $script:Result.detail.pv_xenvif = "failed rc=$LASTEXITCODE"
        } else {
            Write-Log ("xenvif {0} - the emulated NIC should be unplugged after the reboot" -f $(if ($pvStageOnly) { 'staged (no /install)' } else { 'installed' }))
            $script:Result.detail.pv_xenvif = $(if ($pvStageOnly) { 'staged-only' } else { 'installed' })
        }
        }
    } else {
        Write-Log 'pv-drivers/xenvif.inf not in the payload - PV networking will use the emulated NIC' 'WARN'
        $script:Result.detail.pv_xenvif = 'not shipped'
    }

    # --- PV console: an out-of-band channel for diagnosing a wedged guest ------------
    # QWT vendors no xencons, so XENBUS\VEN_XP0001&DEV_CONS has always sat at CM code 28.
    # Installing it gives dom0 `xl console` into the guest. This is DIAGNOSTIC only -
    # nothing in QWT binds to it and no feature depends on it - so every failure below is a
    # warning, never fatal: losing a diagnostic must not fail a working install.
    #
    # Why it is worth shipping in a release rather than side-loading when needed: the wedge
    # takes qrexec with it, and a guest with no qrexec cannot be given a driver afterwards.
    # An instrument that must be installed before the failure is only useful if it is
    # already there.
    $consInf = Join-Path $pvDir 'xencons.inf'
    if (Test-Path -LiteralPath $consInf) {
        $consCer = Join-Path $pvDir 'xencons-signer.cer'
        if (Test-Path -LiteralPath $consCer) {
            foreach ($store in 'Root', 'TrustedPublisher') {
                try { $out = & certutil.exe -addstore -f $store $consCer 2>&1 } catch { $out = "$_" }
                Write-Log "  certutil ${store} (xencons): rc=$LASTEXITCODE"
            }
            # Same clock gate: one skewed clock fails every catalog, so do not hang twice.
            if ($global:QwtClockSkewRefusal -or -not (Test-SigningClockSane $consCer 'xencons')) {
                $global:QwtClockSkewRefusal = $true
                $script:Result.detail.pv_xencons = 'refused: guest clock skew'
                Write-Log 'skipping xencons too - the clock must be fixed first' 'ERROR'
            }
        } else {
            Write-Log 'pv-drivers/xencons-signer.cer missing - the xencons store add will likely fail' 'WARN'
        }
        if ($global:QwtClockSkewRefusal) {
            # The refusal has to SKIP THE INSTALL. The first version of this gate merely set the
            # signer path to $null, which nothing downstream re-reads, so pnputil ran anyway and
            # hung exactly as before - the gate looked present and did nothing. Found by auditing
            # this change rather than by another deploy (Jev: fix_sufficient 0.26,
            # audit-the-change-first 0.98).
            $script:Result.detail.pv_xencons = 'refused: guest clock skew'
        } else {
        $consStageOnly = Get-PvStageOnly
        $global:LASTEXITCODE = $null   # stale-exit-code trap, see Set-BootResume
        if ($consStageOnly) {
            Write-Log 'staging xencons into the driver store (no /install - the next boot binds it)'
            try { $out = & pnputil.exe /add-driver $consInf 2>&1 } catch { $out = "$_" }
        } else {
            Write-Log 'installing xencons (PV console - diagnostic channel)'
            try { $out = & pnputil.exe /add-driver $consInf /install 2>&1 } catch { $out = "$_" }
        }
        $out | ForEach-Object { Write-Log "  pnputil(xencons): $_" }
        if ($LASTEXITCODE -notin 0, 259, 3010) {
            Write-Log "xencons install returned $LASTEXITCODE - DEV_CONS stays at code 28, no out-of-band channel" 'WARN'
            $script:Result.detail.pv_xencons = "failed rc=$LASTEXITCODE"
        } else {
            Write-Log ("xencons {0} - DEV_CONS should bind after the reboot" -f $(if ($consStageOnly) { 'staged (no /install)' } else { 'installed' }))
            $script:Result.detail.pv_xencons = $(if ($consStageOnly) { 'staged-only' } else { 'installed' })
            $script:Result.detail.exp_stage_pv_only = $consStageOnly
            # Staged-only: the device install (and the INF's write of upstream's tty) happens at
            # the next boot, after this, so there is nothing to override yet.
            $script:Result.detail.pv_xencons_tty = $(if ($consStageOnly) { 'deferred: staged-only' } else { Set-ConsoleTty $pvDir })
        }
        }
    } else {
        Write-Log 'pv-drivers/xencons.inf not in the payload - no PV console (diagnostic only)'
        $script:Result.detail.pv_xencons = 'not shipped'
    }

    # --- optional: install and ACTIVATE the IddCx driver ----------------------------
    # Proven shipping configuration (win-idd-test, 2026-08): IDD device ROOT\DISPLAY\0000
    # (hardware id root\iddsampledriver) bound with ConfigManagerErrorCode 0, and the
    # emulated VGA adapter (Microsoft Basic Display Adapter on PCI, class CC_0300, on
    # Qubes PCI\VEN_1234&DEV_1111) DISABLED (code 22). Windows then spins up
    # ROOT\BASICDISPLAY - the Basic Display DRIVER fallback - on another adapter; that is
    # harmless, the gui-agent captures adapter 0 = the IDD. The gui-agent installed by
    # the MSI above publishes the mode list to HKLM\SOFTWARE\QubesIDD\Modes at runtime
    # and the driver reads it at monitor arrival. Activation happens HERE, right before
    # the stage-2 reboot, so the next boot comes up IDD-primary.
    # IDD is DEFAULT-ON: the IddCx driver is the headline display capability (arbitrary
    # resolutions that follow the dom0 window, no oversized Basic-Display-Adapter snapping).
    # Shipping it opt-in meant the default install ran the emulated BDA - i.e. stock display -
    # so it is activated by default now; /noidd (-NoIddDriver) opts out. NON-FATAL by design:
    # the whole block is wrapped so ANY activation failure WARNs and continues on the BDA - a
    # display feature must never fail the QWT install. Internal failures throw; the catch below
    # degrades gracefully. detail.idd_driver records how far it got either way.
    $script:Result.detail.idd_driver = 'skipped (/noidd)'
    if (-not $NoIddDriver) {
      Write-QwtStep 'idd'
      # ---- GUI-REASSERT-BEGIN  (tools/tests/procown-sites-test.ps1 extracts this block by marker)
      # RE-ASSERT the quiesce done at the end of the MSI phase. It should find nothing; if it
      # finds a live agent, something restarted it and the display surgery below would once again
      # run under a live capture path - so that is recorded, not silently tolerated. Recorded and
      # REPORTED, with pids, nothing more: until 2026-10-03 every process found here was Kill()ed by
      # name, a decision about something this installer did not start (owner's rule, docs/ADR-updater.md
      # 12.4). The assertion right below refuses the surgery while any of them lives.
      $reappeared = @()
      foreach ($pr in @(Get-Process -Name 'gui-watchdog', 'gui-agent', 'wgcbroker', 'notifhost' -ErrorAction SilentlyContinue)) {
          $reappeared += "$($pr.ProcessName)/$($pr.Id)"
          # GUARD:reassertbyname
      }
      if ($reappeared.Count -gt 0) {
          Write-Log ("the gui-agent came back during stage 2 (" + ($reappeared -join ', ') +
                     ") - the quiesce is not holding; not killed (not started by this installer), investigate") 'WARN'
          $script:Result.detail.idd_gui_reappeared = ($reappeared -join ',')
      }
      # ---- GUI-REASSERT-END
      # The display surgery runs ONLY under a quiesce that is proven to hold, here and again right
      # before the adapter is disabled (60+ s later, after two bind waits). A live agent/broker at
      # either point throws into the loud 'IDD ACTIVATION FAILED' path with the VGA untouched, rather
      # than entering the state that froze the VM on 2026-09-08 with a WARN attached.
      $assertQuiesced = {
          param([string]$When)
          $live = @(Get-Process -Name 'gui-watchdog', 'gui-agent', 'wgcbroker', 'notifhost' -ErrorAction SilentlyContinue)
          if ($live.Count -gt 0) {
              throw ("gui-agent quiesce is NOT holding $When (" +
                     (($live | ForEach-Object { "$($_.ProcessName)/$($_.Id)" }) -join ', ') +
                     ') - refusing to do display surgery under a live capture agent. Stop QubesGuiWatchdog by hand and re-run.')
          }
      }
      # Known to the catch below, so a throw ANYWHERE after the device is created can tear it down
      # again - initialised here because StrictMode 1.0 refuses a read of a never-assigned variable.
      $createdByThisRun = $false
      $iddInstance = ''
      $iddRemovedByThisRun = $false
      $devcon = $null
      try {
        $script:Result.detail.idd_driver = 'requested'
        # Second belt, same as xenvif/xencons: a skewed clock makes THIS catalog not-yet-valid
        # too, and pnputil below would hang on it rather than fail. Throwing lands in the
        # 'IDD ACTIVATION FAILED' catch, which leaves the VGA untouched and the guest on the
        # Basic Display Adapter - the documented non-fatal degradation for this whole block.
        if ($global:QwtClockSkewRefusal) {
            throw ("the guest clock cannot validate driver catalogs (see the PV driver refusal " +
                   'above) - refusing to stage the IddCx driver, it would hang the same way')
        }
        if (-not $script:GuiQuiesceHeld) {
            throw ("the gui-agent quiesce after msiexec did not hold ($($script:Result.detail.gui_quiesce_failed)) - " +
                   'refusing to do display surgery under a live capture agent. Stop QubesGuiWatchdog by hand and re-run.')
        }
        & $assertQuiesced 'before staging the driver'
        $iddDir  = Join-Path $Root 'idd-driver'
        # THE IDD HARDWARE ID WAS REBRANDED IN 4.3.31: root\iddsampledriver -> root\qubesidd.
        # The shipped INF declares BOTH models lines, so ONE driver package serves a legacy node
        # and a new one alike. Hence two variables:
        #   $iddHwIds - the family, for every LOOKUP ("is there an IDD node on this guest?");
        #   $iddHwId  - the id THIS guest's IDD uses, for devcon create/update/remove. A guest
        #               installed before 4.3.31 stays on the legacy id: its devnode is the one
        #               the desktop is currently on, and destroying it merely to rename it is
        #               exactly the headless-desktop risk resolution.c documents. The rename
        #               reaches that node through the rebind instead.
        $iddHwIds = @('root\qubesidd', 'root\iddsampledriver')
        $iddHwId  = if (@(Get-IddPnpDevices -HardwareId 'root\iddsampledriver').Count -gt 0) {
                        'root\iddsampledriver'
                    } else { 'root\qubesidd' }
        Write-Log "IDD hardware id for this guest: $iddHwId"
        $devcon  = Join-Path $iddDir 'devcon.exe'
        $inf = @(Get-ChildItem -LiteralPath $iddDir -Filter *.inf -ErrorAction SilentlyContinue)
        if ($inf.Count -ne 1) {
            throw "$iddDir holds $($inf.Count) .inf files (expected exactly 1)"
        }
        if (-not (Test-Path -LiteralPath $devcon)) {
            throw ("devcon.exe is missing from $iddDir - the release-package workflow's 'idd' job " +
                   'must copy it out of the WDK into idd-package/ and packaging/make-setup.ps1 must ' +
                   'stage it into idd-driver/; without it the IDD device cannot be created or removed')
        }
        # Native calls in this block: capture output in try/catch and judge ONLY
        # $LASTEXITCODE - under $ErrorActionPreference='Stop' PS 5.1 turns native stderr
        # into a terminating error (the schtasks lesson in Clear-BootResume, measured
        # 2026-08-06), which would skip the tailored diagnostics below.
        # $LASTEXITCODE is cleared before every native call here: when the stderr record throws,
        # the catch runs BEFORE the exit code is assigned, and the stale code of the previous native
        # command would be judged instead (a failed pnputil passing on certutil's 0). $null = failure.
        Write-Log "staging driver package $($inf[0].Name) into the driver store"
        $global:LASTEXITCODE = $null
        try { $out = & pnputil.exe /add-driver $inf[0].FullName /install 2>&1 } catch { $out = "$_" }
        $out | ForEach-Object { Write-Log "  pnputil: $_" }
        # 3010 = success, reboot required: LIKELY here on upgrade, because replacing the
        # driver package of the live IDD display is exactly the in-use case. Stage 2
        # unconditionally ends in a reboot, so 3010 == 0 for our purposes.
        # 259 = ERROR_NO_MORE_ITEMS: the package is already in the store and up-to-date
        # ("Added driver packages: 0"). This is the SAME-VERSION reinstall / re-activation case
        # (the REINSTALL=ALL path, or an /iddonly run) - a success, not a failure. Only the
        # first install returns 0/3010; a re-run of an identical driver returns 259.
        if ($LASTEXITCODE -notin 0, 3010, 259) { throw "pnputil /add-driver failed ($LASTEXITCODE)" }
        $script:Result.detail.idd_driver = 'driver staged'

        # Let the install events pnputil just raised drain before creating a devnode on top of
        # them - same reasoning as the wait before the VGA disable below.
        Wait-PnpSettled -TimeoutSec 120 | Out-Null

        # Create the root-enumerated software device - the same pnputil+devcon two-step
        # guest/deploy-and-test.ps1 uses. devcon install creates a NEW device every time
        # it runs, so a healthy existing device is reused; a BROKEN existing device is
        # removed and recreated (otherwise every re-run polls a permanently dead node).
        $createdByThisRun = $false
        # THE NODE THIS RUN WORKS ON IS IDENTIFIED BY INSTANCE ID from here on. By hardware id
        # alone, a re-run over a broken node whose removal devcon deferred to the reboot (rc 1)
        # watched an arbitrary one of two nodes - the old dead one - through 30 s of 'devnode error
        # N' while the new one was healthy, and the fail branch's remove-by-hardware-id then tore
        # down BOTH, reporting FAILED for an activation that had succeeded.
        $iddInstance = ''
        $existingIdd = @(Get-IddPnpDevices -HardwareId $iddHwIds)
        # DO NOT CLASSIFY A PRE-EXISTING NODE FROM ONE COLD READ. pnputil /add-driver /install just
        # ran and may still be (re)binding the live node; a transient non-zero code read once, cold,
        # sent it down the 'broken -> devcon remove' path, and on an UPGRADE the VGA is already
        # disabled, so the next boot could come up with NO display adapter at all. The NEW node is
        # already polled to code 0 further down; the pre-existing one was not. Same bounded poll
        # here, before deciding anything. (audit 2026-09-16 #5 - plausible, not measured)
        if ($existingIdd.Count -gt 0 -and -not ($existingIdd | Where-Object { $_.ConfigManagerErrorCode -eq 0 })) {
            Write-Log "pre-existing IDD node(s) read non-zero right after pnputil - polling up to 30 s for a settled code 0 before classifying"
            $settleDeadline = (Get-Date).AddSeconds(30)
            while ((Get-Date) -lt $settleDeadline) {
                Start-Sleep -Seconds 2
                $existingIdd = @(Get-IddPnpDevices -HardwareId $iddHwIds)
                if ($existingIdd | Where-Object { $_.ConfigManagerErrorCode -eq 0 }) { Write-Log 'pre-existing IDD node settled to code 0'; break }
            }
        }
        $dev = $existingIdd | Where-Object { $_.ConfigManagerErrorCode -eq 0 } | Select-Object -First 1
        if ($dev) {
            $iddInstance = $dev.PNPDeviceID
            Write-Log "IDD device already exists and is healthy ($iddInstance) - reusing it"
        } else {
            foreach ($broken in $existingIdd) {
                Write-Log "IDD device exists but is broken ($($broken.PNPDeviceID), ConfigManagerErrorCode $($broken.ConfigManagerErrorCode)) - removing before recreating" 'WARN'
                $global:LASTEXITCODE = $null
                try { $out = & $devcon remove "@$($broken.PNPDeviceID)" 2>&1 } catch { $out = "$_" }
                $out | ForEach-Object { Write-Log "  devcon remove: $_" }
                # devcon remove: 0 = removed, 1 = removed but a REBOOT is required first (the node is
                # still present until then), 2 = failed. Creating a second node next to a node that is
                # still there is the two-node state described above, so neither 1 nor 2 proceeds.
                if ($LASTEXITCODE -eq 1) {
                    throw ("the broken IDD device $($broken.PNPDeviceID) can only be removed by a reboot (devcon remove rc 1) - " +
                           'NOT creating a second node beside it; reboot and re-run the install to activate the IDD')
                }
                if ($LASTEXITCODE -ne 0) { throw "devcon remove $($broken.PNPDeviceID) failed (rc '$LASTEXITCODE') - NOT creating a second node beside it" }
            }
            $before = @(Get-IddPnpDevices -HardwareId $iddHwIds | ForEach-Object { $_.PNPDeviceID })
            Write-Log "creating the IDD device: devcon install $($inf[0].Name) $iddHwId"
            $global:LASTEXITCODE = $null
            try { $out = & $devcon install $inf[0].FullName $iddHwId 2>&1 } catch { $out = "$_" }
            $out | ForEach-Object { Write-Log "  devcon: $_" }
            # devcon: 0 = done, 1 = done but a reboot is required - and stage 2 always
            # ends in a reboot anyway.
            if ($LASTEXITCODE -notin 0, 1) { throw "devcon install $iddHwId failed (rc '$LASTEXITCODE')" }
            $createdByThisRun = $true
            # The node this run created = the one that was not there before it.
            $after = @(Get-IddPnpDevices -HardwareId $iddHwIds | Where-Object { $before -notcontains $_.PNPDeviceID })
            if ($after.Count -ge 1) { $iddInstance = $after[0].PNPDeviceID }
            if ($after.Count -gt 1) { Write-Log ("devcon install produced $($after.Count) new nodes - watching $iddInstance") 'WARN' }
            $script:Result.detail.idd_driver = "device created ($iddInstance), waiting for bind"
        }

        # Never disable the VGA adapter until the replacement display is demonstrably up.
        # Two gates, because ConfigManagerErrorCode 0 only proves the UMDF devnode
        # STARTED: IddCx adapter/monitor init completes asynchronously afterwards and can
        # fail while the devnode stays at code 0. The second gate requires an actual
        # VIDEO CONTROLLER attributable to the IDD devnode - the same evidence the
        # FINDINGS topology snapshots use (the ROOT\DISPLAY controller - named
        # 'IddSampleDriver Device' before 4.3.31, 'Qubes Idd' since).
        Write-Log "waiting up to 30 s for the IDD device to bind (ConfigManagerErrorCode 0)$(if ($iddInstance) { ": $iddInstance" })"
        $deadline = (Get-Date).AddSeconds(30)
        while ($true) {
            if (-not $iddInstance -and $createdByThisRun) {
                # The new node had not been enumerated yet when devcon returned - keep looking for it.
                $new = @(Get-IddPnpDevices -HardwareId $iddHwIds | Where-Object { $before -notcontains $_.PNPDeviceID })
                if ($new.Count -ge 1) { $iddInstance = $new[0].PNPDeviceID; Write-Log "IDD node created by this run: $iddInstance" }
            }
            $dev = $null
            if ($iddInstance) { $dev = Get-IddPnpDevice -HardwareId $iddHwIds -InstanceId $iddInstance }
            if ($dev -and $dev.ConfigManagerErrorCode -eq 0) { break }
            if ((Get-Date) -ge $deadline) { break }
            Start-Sleep -Seconds 2
        }
        $iddCtrl = $null
        if ($dev -and $dev.ConfigManagerErrorCode -eq 0) {
            Write-Log "IDD devnode up: $($dev.PNPDeviceID); waiting up to 30 s for its display adapter"
            $deadline = (Get-Date).AddSeconds(30)
            while ($true) {
                $iddCtrl = Get-CimInstance Win32_VideoController -ErrorAction SilentlyContinue |
                           Where-Object { $_.PNPDeviceID -eq $dev.PNPDeviceID } | Select-Object -First 1
                if ($iddCtrl) { break }
                if ((Get-Date) -ge $deadline) { break }
                Start-Sleep -Seconds 2
            }
        }
        if (-not ($dev -and $dev.ConfigManagerErrorCode -eq 0 -and $iddCtrl)) {
            # Leaving a half-created device behind is NOT 'unchanged': it can bind on the
            # next boot and come up as an ACTIVE SECOND monitor beside the VGA - the
            # seamless-coordinate breakage this script exists to avoid. Tear down what
            # this run created before failing.
            $state = if (-not $dev) { 'device never appeared' }
                     elseif ($dev.ConfigManagerErrorCode -ne 0) { "devnode error $($dev.ConfigManagerErrorCode)" }
                     else { 'devnode up but no display adapter materialized' }
            if ($createdByThisRun -and $iddInstance) {
                # By INSTANCE id, never by hardware id: the latter also removes any other node.
                Write-Log "activation failed ($state) - removing the device this run created ($iddInstance)" 'WARN'
                $global:LASTEXITCODE = $null
                try { $out = & $devcon remove "@$iddInstance" 2>&1 } catch { $out = "$_" }
                $out | ForEach-Object { Write-Log "  devcon remove: $_" }
                $iddRemovedByThisRun = $true
                $script:Result.detail.idd_driver = "activation failed ($state); device $iddInstance removed (devcon rc '$LASTEXITCODE'), VGA untouched"
            } elseif ($createdByThisRun) {
                $script:Result.detail.idd_driver = "activation failed ($state); devcon install returned but no new node was ever enumerated, VGA untouched"
            } else {
                $script:Result.detail.idd_driver = "activation failed ($state); pre-existing device LEFT IN PLACE, VGA untouched"
            }
            throw "IDD activation failed: $state - NOT disabling the VGA adapter"
        }
        Write-Log "IDD display adapter present: $($iddCtrl.Name)"

        # BIND-VERSION ASSERTION (added after 4.3.10): pnputil's ranking only rebinds
        # UPWARD, so on a DOWNGRADE (reinstalling an older release over a newer one - the
        # recovery flow a withdrawn release forces) the reused healthy device silently
        # keeps the NEWER driver against this package's OLDER agent. Assert the bound
        # driver version equals the payload INF's DriverVer version; force-bind with
        # devcon update on mismatch. Same logic as guest/activate-idd.ps1.
        $infVer = $null
        try {
            if ((Get-Content -LiteralPath $inf[0].FullName -Raw) -match 'DriverVer\s*=\s*[^,]+,\s*([0-9][0-9.]*)') { $infVer = $Matches[1] }
        } catch {}
        if (-not $infVer) {
            Write-Log 'could not parse DriverVer from the payload INF - bind-version assertion skipped' 'WARN'
        } else {
            # UNREADABLE is not MISMATCHED. Get-PnpDeviceProperty returns nothing while the property
            # store is still being populated seconds after the bind, and $null -ne '1.2.3' is true -
            # so a healthy, correctly bound device was force-rebound and then thrown as an
            # 'agent/driver mismatch' with an empty version, and the guest shipped on the BDA. Retry
            # the read briefly; if it stays empty, skip the assertion the way the infVer-null case
            # above does, and say so. Only a value that is READ and DIFFERENT triggers the rebind.
            $readBoundVer = {
                param([string]$Inst)
                $v = $null
                for ($rv = 0; $rv -lt 5 -and -not $v; $rv++) {
                    if ($rv -gt 0) { Start-Sleep -Seconds 2 }
                    try { $v = (Get-PnpDeviceProperty -InstanceId $Inst -KeyName DEVPKEY_Device_DriverVersion -ErrorAction Stop).Data } catch { $v = $null }
                }
                return $v
            }
            $boundVer = & $readBoundVer $dev.PNPDeviceID
            if (-not $boundVer) {
                Write-Log 'DEVPKEY_Device_DriverVersion unreadable after 5 tries - bind-version assertion skipped (device stays as bound)' 'WARN'
                $script:Result.detail.idd_bound = 'unreadable'
            } elseif ($boundVer -ne $infVer) {
                Write-Log "bound driver $boundVer != payload $infVer - forcing rebind (devcon update; ranking never rebinds downward)" 'WARN'
                $global:LASTEXITCODE = $null
                try { $out = & $devcon update $inf[0].FullName $iddHwId 2>&1 } catch { $out = "$_" }
                $out | ForEach-Object { Write-Log "  devcon update: $_" }
                $deadline = (Get-Date).AddSeconds(30)
                while ($true) {
                    $dev = Get-IddPnpDevice -HardwareId $iddHwIds -InstanceId $iddInstance
                    if ($dev -and $dev.ConfigManagerErrorCode -eq 0) { break }
                    if ((Get-Date) -ge $deadline) { break }
                    Start-Sleep -Seconds 2
                }
                if (-not ($dev -and $dev.ConfigManagerErrorCode -eq 0)) {
                    throw "IDD device did not come back healthy after the forced rebind to $infVer - NOT disabling the VGA adapter"
                }
                $boundVer = & $readBoundVer $dev.PNPDeviceID
                if (-not $boundVer) {
                    # Same rule after the rebind: an empty read is not evidence of a mismatch.
                    Write-Log 'DEVPKEY_Device_DriverVersion unreadable after the rebind - cannot confirm the bound version, continuing' 'WARN'
                    $script:Result.detail.idd_bound = 'unreadable-after-rebind'
                } elseif ($boundVer -ne $infVer) {
                    throw "bound driver is $boundVer but this package ships $infVer - agent/driver mismatch, refusing to activate"
                }
            }
            if ($boundVer) {
                Write-Log "bound driver version $boundVer matches the payload"
                $script:Result.detail.idd_bound = $boundVer
            }
        }

        # Disable the emulated VGA adapter so the next boot comes up on the IDD. Match by
        # the PCI display class code (CC_0300 in the hardware ids), PREFERRING the
        # Qubes/QEMU stdvga identity VEN_1234&DEV_1111 when present - but not hardcoding
        # it as the only acceptable match.
        $vga = @(Get-PnpDevice -Class Display -ErrorAction SilentlyContinue |
                 Where-Object { $_.InstanceId -like 'PCI\*' -and ($_.HardwareID -match 'CC_0300') })
        if ($vga.Count -eq 0) {
            throw 'IDD device is up but no PCI display adapter (hardware id matching CC_0300) was found to disable - refusing to guess at the display topology'
        }
        $preferred = @($vga | Where-Object { $_.HardwareID -match 'VEN_1234&DEV_1111' })
        if ($preferred.Count -gt 0) { $vga = $preferred }
        if ($vga.Count -gt 1) {
            Write-Log ('multiple PCI display adapters match CC_0300 [' +
                (($vga | ForEach-Object { $_.InstanceId }) -join '; ') + '] - disabling the first') 'WARN'
        }
        $vgaDev = $vga[0]
        # Re-run/upgrade path: a previous activation already disabled it. Disabling an
        # already-disabled device is an unverified operation - skip it, keep the result
        # fields populated either way.
        $vgaCim = Get-CimInstance Win32_PnPEntity -ErrorAction SilentlyContinue |
                  Where-Object { $_.PNPDeviceID -eq $vgaDev.InstanceId } | Select-Object -First 1
        if ($vgaCim -and $vgaCim.ConfigManagerErrorCode -eq 22) {
            Write-Log "VGA adapter $($vgaDev.InstanceId) is already disabled (previous activation) - nothing to do"
        } else {
            # The live console may switch to the IDD the moment this executes - warn
            # BEFORE it happens so an interactive user is not left staring at a frozen
            # window with no explanation.
            # Re-verified HERE, not only before devcon: two 30 s bind waits sit between the two, and
            # the adapter the desktop runs on is the one thing below that cannot be undone in-session.
            & $assertQuiesced 'right before disabling the VGA adapter'
            # SERIALISE THE DEVICE WORK (2026-09-23). Everything above this line is PnP activity we
            # just caused - pnputil /add-driver /install, devcon install, a driver binding - and
            # this call DISABLES a device while those installs may still be in flight. The wedge
            # specimen of 2026-09-23 was a processor waiting forever at a cross-processor-call
            # barrier (ntoskrnl polling KPRCB+0x2d80, the field KeIpiGenericCall touches) with
            # other processors inside usbehci.sys and xen.sys, on the boot right after this
            # sequence ran; a deliberate TLB-shootdown storm of ~10^9 page events did NOT
            # reproduce it, while Jev ranks device load/unload as the trigger class at 1.00 and
            # "serialise our device work" as the leading fix at 0.66.
            # CMP_WaitNoPendingInstallEvents is already used at stage-2 entry and before msiexec;
            # it was simply never used around the device surgery, which is the one place this
            # installer causes concurrent PnP work. It only waits, and it is bounded.
            Wait-PnpSettled -TimeoutSec 120 | Out-Null
            Write-Log "disabling emulated VGA adapter: $($vgaDev.InstanceId) ($($vgaDev.FriendlyName)) - the display may switch or blank until the reboot"
            Disable-PnpDevice -InstanceId $vgaDev.InstanceId -Confirm:$false -ErrorAction Stop | Out-Null
        }
        # READ IT BACK. Disable-PnpDevice returning without error proves the request was accepted,
        # not that the in-use primary adapter is now code 22 - a disable can be pended to the next
        # reboot. Code 22 was read BEFORE (to skip a re-disable) and never AFTER, so on the
        # no-reboot path the watchdog was restarted onto TWO live display adapters - the
        # active-second-monitor seamless breakage - with gui_restored=true, ok=true. (audit #4)
        $vgaAfter = Get-CimInstance Win32_PnPEntity -ErrorAction SilentlyContinue |
                    Where-Object { $_.PNPDeviceID -eq $vgaDev.InstanceId } | Select-Object -First 1
        $vgaCode = if ($vgaAfter) { [int]$vgaAfter.ConfigManagerErrorCode } else { -1 }
        # ROOT\BASICDISPLAY appearing after the reboot is EXPECTED (Basic Display DRIVER
        # fallback on another adapter) and harmless - see the block comment above.
        if ($vgaCode -eq 22) {
            $script:Result.detail.idd_driver = "activated: device up ($($dev.PNPDeviceID)), VGA adapter disabled ($($vgaDev.InstanceId), code 22 read back)"
        } else {
            Write-Log ("VGA adapter $($vgaDev.InstanceId) is NOT disabled after Disable-PnpDevice (ConfigManagerErrorCode=$vgaCode, expected 22) - " +
                       'the disable is pending a reboot; NOT recording it as done, and a reboot is now REQUIRED before the gui-agent may run') 'ERROR'
            $script:Result.detail.idd_driver = "activated-PENDING-REBOOT: device up ($($dev.PNPDeviceID)), VGA disable did not take in-session (code $vgaCode)"
            $script:Result.detail.idd_vga_disable_pending = $true
            $script:Result.reboot_needed = $true
        }
        $script:Result.detail.idd_vga_instance_id = $vgaDev.InstanceId
        $script:Result.detail.idd_recovery = ('if the guest has no usable display after the reboot, run over qrexec: ' +
            "Enable-PnpDevice -InstanceId '$($vgaDev.InstanceId)' -Confirm:" + '$false' +
            ' (or devcon enable on that instance id), then reboot - that restores the pre-IDD display')
        Write-Log 'IDD ACTIVATED - after the reboot the Qubes IDD drives the desktop (modes from HKLM\SOFTWARE\QubesIDD\Modes)'
      } catch {
        # IDD activation is REQUIRED - it is the whole display point of this package. Running
        # on the emulated Basic Display Adapter is a FAILURE STATE, not a supported fallback:
        # arbitrary resolutions and dom0-window-following do not work on the BDA. We do NOT
        # brick the install (the guest is still usable, so the user can retry), but this is
        # logged as an ERROR and flagged loudly in the result so a BDA guest never passes as OK.
        Write-Log ("IDD ACTIVATION FAILED: $($_.Exception.Message). The guest will boot on the emulated Basic Display Adapter - a DEGRADED/FAILURE state (no arbitrary resolutions). Retry elevated once up.") 'ERROR'
        if ("$($script:Result.detail.idd_driver)" -notlike 'activated*') {
            $script:Result.detail.idd_driver = "FAILED (on Basic Display Adapter): $($_.Exception.Message)"
            $script:Result.detail.idd_failed = $true
            # RESTORE THE PRE-RUN TOPOLOGY for EVERY throw after the device was created, not only the
            # bind-failure branch above. A throw past it - Disable-PnpDevice refused, the quiesce
            # assertion before the VGA disable, the rebind check - left a created, HEALTHY IddCx device
            # beside an ENABLED VGA: on the next boot it can come up as an active second monitor, the
            # seamless-coordinate breakage this whole block says must never be left behind, while the
            # log said 'on Basic Display Adapter'. Best effort; failure to remove is recorded too.
            if ($createdByThisRun -and $iddInstance -and -not $iddRemovedByThisRun) {
                if ($devcon -and (Test-Path -LiteralPath $devcon)) {
                    Write-Log "removing the IDD device this run created ($iddInstance) so the guest does not boot with two display adapters" 'WARN'
                    $global:LASTEXITCODE = $null
                    try { $out = & $devcon remove "@$iddInstance" 2>&1 } catch { $out = "$_" }
                    $out | ForEach-Object { Write-Log "  devcon remove: $_" }
                    $iddRemovedByThisRun = $true
                    $script:Result.detail.idd_driver += "; device $iddInstance removed (devcon rc '$LASTEXITCODE'), VGA untouched"
                } else {
                    Write-Log "IDD device $iddInstance created by this run could NOT be removed (no devcon.exe) - the next boot may have TWO display adapters" 'ERROR'
                    $script:Result.detail.idd_driver += "; device $iddInstance LEFT IN PLACE (no devcon)"
                }
            }
        }
      }
    }


    # --- session lock: never let the guest take the input desktop ----------------------
    # A Windows lock screen is a secure-desktop surface, which the agent refuses to map (that
    # rule is what stopped the field "black window"), so an idle lock leaves the qube looking
    # frozen with no way in. dom0's own screen lock is the one that protects the machine, and a
    # guest lock would invite typing a password into an untrusted VM. Not gated by /noapptweaks:
    # this is correctness for a Qubes guest, not a cosmetic tweak.
    Write-QwtStep 'desktop'
    $nolock = Join-Path $Root 'disable-session-lock.ps1'
    if (Test-Path -LiteralPath $nolock) {
        Write-Log 'preventing guest session lock / screen blank (dom0 owns the screen lock)'
        try {
            $no = & $nolock 2>&1
            $tr = @($no) | Where-Object { $_ -match '=== RESULT === changed=(\d+) failed=(\d+)' } | Select-Object -Last 1
            if ($tr -match 'changed=(\d+) failed=(\d+)') {
                $script:Result.detail.session_lock = "changed=$($Matches[1]) failed=$($Matches[2])"
                # Same hive guard as the HW-accel tweak (audit #2/#15, b473ba4): failed>0 with the guard's own
                # FAIL/SKIP lines means a logon was in flight or a hive was left locked - error-class, logged,
                # consulted by the final ok= write. This site used to record the trailer and log NOTHING.
                if ([int]$Matches[2] -gt 0) {
                    $guardLines = @($no | Where-Object { "$_" -match '^(FAIL|SKIP)\s' -and "$_" -match 'loaded hive|resolve to a SID|PROFILE LEFT LOCKED|NOT loaded' })
                    if ($guardLines.Count -gt 0) {
                        foreach ($gl in $guardLines) { Write-Log "  session-lock: $gl" 'ERROR' }
                        $script:Result.detail.session_lock_failed = $true
                    } else {
                        Write-Log "session-lock prevention: $($Matches[2]) write(s) failed (non-fatal)" 'WARN'
                    }
                }
            } else { $script:Result.detail.session_lock = 'ran, no result trailer' }
        } catch {
            Write-Log "session-lock prevention failed: $($_.Exception.Message) (non-fatal)" 'WARN'
            $script:Result.detail.session_lock = "error: $($_.Exception.Message)"
        }
    } else {
        Write-Log 'disable-session-lock.ps1 not in payload - guest may idle-lock' 'WARN'
        $script:Result.detail.session_lock = 'not in payload'
    }

    # The overlays, accounts and latches below need the MSI's files, so they stay after the device work; the steps
    # that need neither (keyboard layouts, app tweaks) run before the GUI agent stops, right after certs.
    Write-QwtStep 'tools'

    # --- qrexec rpc scripts + service definitions: place OUR copies over the stock ones -
    # The MSI is the stock QWT image plus our gui-agent binaries only, so every file it puts
    # under qubes-rpc-services\ and qubes-rpc\ is the STOCK text; this block is what makes the
    # repo's copies real on a guest. It used to name exactly two files (get-appmenus.ps1,
    # start-app.ps1) in a list duplicated in make-setup.ps1 - so when a THIRD script in that
    # directory was edited (2026-08-25), both lists stayed as they were, CI stayed green, and
    # the guest silently kept stock: the change shipped nothing. Now the payload directories
    # are SWEPT: make-setup.ps1 stages everything core-agent/src/qubes-rpc-services holds
    # (split to mirror the guest layout), and whatever was staged is what lands here. There is
    # no list left to forget in either file.
    # Why our scripts matter even on a fresh guest: a fresh Start Menu yields almost nothing
    # to the .lnk sweep, so dom0's application list comes up nearly empty - and in seamless
    # mode that list is the only way in. Our get-appmenus.ps1 also reports Notepad, Edge,
    # Explorer, Settings, cmd and PowerShell, and our start-app.ps1 knows how to launch them.
    $qtRoot = Join-Path $env:ProgramFiles 'Qubes Tools'
    $rpcPairs = @(
        @{ Src = Join-Path $Root 'rpc\qubes-rpc-services'; Dst = Join-Path $qtRoot 'qubes-rpc-services'; What = 'rpc handler scripts' },
        @{ Src = Join-Path $Root 'rpc\qubes-rpc';          Dst = Join-Path $qtRoot 'qubes-rpc';          What = 'qrexec service definitions' }
    )
    $rpcReport = @()
    $rpcFailed = @()
    $rpcPlacedNames = @()
    foreach ($pair in $rpcPairs) {
        if (-not (Test-Path -LiteralPath $pair.Src)) {
            # A payload without the dir is a packaging regression, not a supported shape - say
            # which side is missing, because "not deployed" hid exactly this for months.
            Write-Log "rpc payload dir missing ($($pair.Src)) - guest keeps the STOCK $($pair.What)" 'WARN'
            $rpcReport += "$($pair.What): payload-missing"
            continue
        }
        if (-not (Test-Path -LiteralPath $pair.Dst)) {
            Write-Log "$($pair.Dst) not found (QWT install incomplete?) - STOCK $($pair.What) unreplaced" 'WARN'
            $rpcReport += "$($pair.What): target-missing"
            continue
        }
        $all = @(Get-ChildItem -LiteralPath $pair.Src -File)
        $placed = 0
        foreach ($f in $all) {
            $dst = Join-Path $pair.Dst $f.Name
            try {
                if ((Test-Path -LiteralPath $dst) -and -not (Test-Path -LiteralPath "$dst.qwt-stock")) {
                    Copy-Item -LiteralPath $dst -Destination "$dst.qwt-stock" -Force
                }
                Copy-Item -LiteralPath $f.FullName -Destination $dst -Force
                $placed++
                $rpcPlacedNames += $f.Name
            } catch {
                Write-Log "could not place $($f.Name): $($_.Exception.Message) (non-fatal)" 'WARN'
                $rpcFailed += $f.Name
            }
        }
        Write-Log "$($pair.What) placed: $placed/$($all.Count) (stock copies kept as *.qwt-stock)"
        $rpcReport += "$($pair.What): $placed/$($all.Count)"
    }
    if ($rpcFailed.Count) {
        Write-Log ("rpc overlay INCOMPLETE - these stayed STOCK on the guest: " + ($rpcFailed -join ', ')) 'WARN'
        $script:Result.detail.rpc_overlay_failed = $rpcFailed -join ','
    }
    $script:Result.detail.rpc_overlay = $rpcReport -join '; '
    # Field kept for older log parsers: the app-menu pair specifically. Counted from what the
    # sweep actually PLACED, not from Test-Path on the destination - the stock MSI installs
    # files under these names too, so an existence check there could never fail.
    $appmenuPlaced = @('get-appmenus.ps1', 'start-app.ps1' | Where-Object { $rpcPlacedNames -contains $_ }).Count
    $script:Result.detail.appmenu_scripts = "placed=$appmenuPlaced"

    # SERVICE NAME CASE. dom0 asks for 'qubes.GetAppmenus' (lowercase m - qubesappmenus'
    # receive.py calls run_service('qubes.GetAppmenus')), while Windows Tools has always
    # shipped the definition as 'qubes.GetAppMenus'. The sweep above now delivers the fork's
    # own qubes.GetAppmenus file (it used to be re-implemented here by copying the guest's
    # stock file, leaving the repo copy decorative - if the fork's command line ever changed,
    # the guest kept stock). This block stays as the belt-and-braces fallback for a payload
    # whose definitions dir went missing: on a case-insensitive volume it detects the file as
    # already present; on a case-sensitive one it creates the exact-case alias.
    try {
        $svc = Get-ChildItem -Path $qtRoot -Filter 'qubes.GetAppMenus' -Recurse -File -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($svc) {
            $alias = Join-Path $svc.DirectoryName 'qubes.GetAppmenus'
            if (-not (Test-Path -LiteralPath $alias)) {
                Copy-Item -LiteralPath $svc.FullName -Destination $alias -Force
                Write-Log "added qrexec service alias: $alias"
            }
            $script:Result.detail.appmenu_alias = 'present'
        } else {
            Write-Log 'qubes.GetAppMenus service definition not found - cannot add the lowercase alias' 'WARN'
            $script:Result.detail.appmenu_alias = 'service-file-not-found'
        }
    } catch {
        Write-Log "service alias failed: $($_.Exception.Message) (non-fatal)" 'WARN'
        $script:Result.detail.appmenu_alias = "error"
    }

    # --- fork-built qrexec binaries: OUR bin\ over the stock one ------------------------
    # The same gap in binary form: qrexec-wrapper.exe carries the drain-race fix ("do not
    # report the exit code before the i/o pumps have drained") in the core-agent fork, but
    # the MSI installs the stock 4.2.2 build - so the fix was merged, CI-green, and running
    # on NO guest. When the package carries bin\ (make-setup.ps1 -CoreAgentBins), place its
    # files over `Qubes Tools\bin`. A running exe cannot be overwritten but CAN be renamed,
    # so on a locked file the live binary is moved aside and the copy retried; the swap takes
    # effect at the next process spawn (qrexec-wrapper is started per connection). The agent
    # service itself is HELD stopped through this stage's device work (docs/ADR-boot.md 2), so
    # its image is free here and the fork build is what Start-HeldQrexecAgent starts at the end
    # of the stage; on the -Auto -RebootAtEnd path, what the next boot's auto-start runs. This
    # block starts and stops no service: the hold is the serialized start's and the release's.
    $binSrc = Join-Path $Root 'bin'
    $binDst = Join-Path $qtRoot 'bin'
    if ((Test-Path -LiteralPath $binSrc) -and (Test-Path -LiteralPath $binDst)) {
        $binPlaced = 0
        $binFailed = @()
        foreach ($b in @(Get-ChildItem -LiteralPath $binSrc -File)) {
            $dst = Join-Path $binDst $b.Name
            try {
                if ((Test-Path -LiteralPath $dst) -and -not (Test-Path -LiteralPath "$dst.qwt-stock")) {
                    Copy-Item -LiteralPath $dst -Destination "$dst.qwt-stock" -Force
                }
                try {
                    Copy-Item -LiteralPath $b.FullName -Destination $dst -Force
                } catch {
                    # Sharing violation: the stock binary is executing right now (the qrexec
                    # agent service, or the very wrapper hosting this connection). Rename it
                    # out of the way - allowed for a running image - and copy again.
                    Move-Item -LiteralPath $dst -Destination "$dst.qwt-prev" -Force
                    Copy-Item -LiteralPath $b.FullName -Destination $dst -Force
                }
                $binPlaced++
            } catch {
                Write-Log "could not place bin\$($b.Name): $($_.Exception.Message) (non-fatal)" 'WARN'
                $binFailed += $b.Name
            }
        }
        Write-Log "fork qrexec binaries placed: $binPlaced (stock kept as *.qwt-stock)"
        $script:Result.detail.qrexec_bins = if ($binFailed.Count) { "placed=$binPlaced FAILED=" + ($binFailed -join ',') } else { "placed=$binPlaced" }
        if ($binFailed.Count) { Write-Log ("qrexec binaries left STOCK: " + ($binFailed -join ', ')) 'WARN' }
    } elseif (Test-Path -LiteralPath $binSrc) {
        Write-Log "payload bin\ present but $binDst missing - QWT install incomplete? STOCK qrexec binaries unreplaced" 'WARN'
        $script:Result.detail.qrexec_bins = 'target-missing'
    } else {
        # Not fatal while the release workflow does not yet build core-agent, but it must be
        # VISIBLE: no bin\ means the guest runs the STOCK qrexec-wrapper (lost bytes on
        # service exit) and this line is the only witness to that.
        Write-Log 'no bin\ in payload - guest keeps the STOCK qrexec binaries (the drain-race fix is NOT deployed)' 'WARN'
        $script:Result.detail.qrexec_bins = 'not-in-payload'
    }

    # --- bind-dirs: persistent directories on the private volume (BootExecute) -----------
    # bind-dirs.exe is a NATIVE image (ntdll only, like relocate-dir.exe) that Session Manager
    # runs from %SystemRoot%\System32 at EVERY boot, after relocate-dir.exe and before any
    # service, replacing each configured C: directory with a junction onto Q:\bind-dirs\<path>
    # (the Windows qubes-bind-dirs; docs/BIND-DIRS.md). It rides in the payload bin\ because the
    # MSI's file set is upstream's .wxs; BootExecute images MUST live in System32, so it is
    # copied there rather than left under Qubes Tools\bin. With no *.conf it is a no-op that
    # writes Q:\Qubes Logs\bind-dirs-result.txt (result=ok reason=no-config) - so a registered
    # guest with NO record has a broken boot step, which health-check.ps1 asserts.
    $bdSrc = Join-Path $Root 'bin\bind-dirs.exe'
    if (Test-Path -LiteralPath $bdSrc) {
        try {
            $bdDst = Join-Path $env:SystemRoot 'System32\bind-dirs.exe'
            try {
                Copy-Item -LiteralPath $bdSrc -Destination $bdDst -Force
            } catch {
                # Never running at this point (BootExecute only), but stay symmetric with the bin
                # overlay: move the old image aside and retry.
                Move-Item -LiteralPath $bdDst -Destination "$bdDst.qwt-prev" -Force
                Copy-Item -LiteralPath $bdSrc -Destination $bdDst -Force
            }
            $smKey = 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager'
            $be = @((Get-ItemProperty -LiteralPath $smKey -Name BootExecute -ErrorAction Stop).BootExecute)
            if ($be.Count -eq 0) { throw 'BootExecute is empty - refusing to guess at its contents' }
            $ours = @($be | Where-Object { $_ -match '(?i)^bind-dirs\.exe' })
            if ($ours.Count -eq 0) {
                # Right after relocate-dir's entry when present (C:\Users must already be a link
                # when bind-dirs evaluates ancestors), else at the end - never before autochk.
                # relocate-dir removes only ITS OWN entry when it is done (IsOwnBootExecuteEntry),
                # so this one survives that first boot.
                $new = @()
                $placed = $false
                foreach ($e in $be) {
                    $new += $e
                    if (-not $placed -and $e -match '(?i)relocate-dir') {
                        $new += 'bind-dirs.exe'
                        $placed = $true
                    }
                }
                if (-not $placed) { $new += 'bind-dirs.exe' }
                Set-ItemProperty -LiteralPath $smKey -Name BootExecute -Value ([string[]]$new) -Type MultiString -ErrorAction Stop
                Write-Log ('bind-dirs: registered in BootExecute (' + ($new -join ' | ') + ')')
            } else {
                Write-Log 'bind-dirs: BootExecute entry already present'
            }
            # The user config directory (Linux: /rw/config/qubes-bind-dirs.d), with a README
            # that is NOT a .conf and so is never parsed. Only when the private volume is there.
            $bdCfg = 'Q:\config\qubes-bind-dirs.d'
            if (Test-Path -LiteralPath 'Q:\') {
                New-Item -ItemType Directory -Force -Path $bdCfg | Out-Null
                $bdReadme = Join-Path $Root 'bind-dirs-README.txt'
                if (Test-Path -LiteralPath $bdReadme) {
                    Copy-Item -LiteralPath $bdReadme -Destination (Join-Path $bdCfg 'README.txt') -Force
                }
                $script:Result.detail.bind_dirs = 'installed'
            } else {
                Write-Log 'bind-dirs: Q:\ not present - config dir not created; bind-dirs.exe will report private-volume at boot' 'WARN'
                $script:Result.detail.bind_dirs = 'installed-no-private-volume'
            }
        } catch {
            Write-Log "bind-dirs: install FAILED: $($_.Exception.Message)" 'WARN'
            $script:Result.detail.bind_dirs = "error: $($_.Exception.Message)"
        }
    } else {
        Write-Log 'no bin\bind-dirs.exe in payload - persistent directories (bind-dirs) NOT installed' 'WARN'
        $script:Result.detail.bind_dirs = 'not-in-payload'
    }

    # --- ETW-proxy least-privilege account (notification bridge, ETW tier) --------------
    # Provisions the dedicated qubes-etwproxy account the SYSTEM gui-agent will use to
    # launch `etwproxy.exe` (the GUI-DLL-free console proxy, 2026-09-05 split;
    # DESIGN-p3-classifier-impl.md sec 10.14, revised by the capability-grant split):
    # NO group memberships at all (the agent grants the
    # consumer TRACELOG_ACCESS_REALTIME|WMIGUID_QUERY on the one trace session instead of PLU), explicit
    # SeBatchLogonRight, batch logon only (interactive/remote/network DENIED), a throwaway
    # random password VALIDATED with a real batch LogonUser then DISCARDED (no secret at
    # rest - the agent sets a fresh in-memory password at every launch), outbound-block
    # firewall rule, a log ACE scoped to the proxy's own etw-proxy.log in the standard QWT
    # log dir, a deny-write ACE on the bridge state dir, and removal of the retired LSA
    # secret + QubesEtwProxyGuard boot task on upgrade.
    # Runs AFTER the bin overlay so etwproxy.exe is already next to gui-agent.exe.
    # THE SCRIPT NEVER FAILS THE INSTALL: on a managed/hardened image that refuses any step
    # it logs, reports provisioned=0 in its trailer, and exits 0 - the bridge's ETW tier
    # then simply stays down and the classifier serves from the listener/DB rungs
    # (fail-open). Absence of the script from the payload is loud for the same reason the
    # qrexec-bins warning above is: a provisioning step that does not ship runs on NO guest
    # (the 4.3.18 de-slice-broker inert-clean-install gap).
    $etwProv = Join-Path $Root 'provision-etwproxy-account.ps1'
    if (Test-Path -LiteralPath $etwProv) {
        Write-Log 'provisioning the least-privilege ETW proxy account (qubes-etwproxy)'
        try {
            $po = & $etwProv 2>&1
            foreach ($l in @($po | Select-Object -Last 8)) { Write-Log "  $l" }
            $tr = @($po) | Where-Object { $_ -match '=== RESULT === provisioned=(\d)' } | Select-Object -Last 1
            if ($tr -match 'provisioned=1') {
                $script:Result.detail.etwproxy_account = 'provisioned'
                Write-Log 'ETW proxy account provisioned (zero-groups, batch-validated, no credential at rest)'
            } else {
                $reason = if ($tr -match 'reason=([A-Za-z0-9-]+)') { $Matches[1] } else { 'unknown' }
                $script:Result.detail.etwproxy_account = "skipped:$reason"
                Write-Log "ETW proxy account NOT provisioned ($reason) - the notification bridge's" 'WARN'
                Write-Log '  ETW tier stays down; toasts still classify via the listener/DB path' 'WARN'
            }
        } catch {
            Write-Log "ETW proxy provisioning failed: $($_.Exception.Message) (non-fatal)" 'WARN'
            $script:Result.detail.etwproxy_account = "error: $($_.Exception.Message)"
        }
    } else {
        Write-Log 'provision-etwproxy-account.ps1 not in payload - ETW proxy account not provisioned' 'WARN'
        $script:Result.detail.etwproxy_account = 'not in payload'
    }

    # --- reboot audit: keep the evidence of WHY a restart happened ----------------------
    # An AppVM's System log is on the volatile C:, so Event 1074 - the record naming who asked
    # for a restart - is destroyed by the restart it describes. Without it a guest that reboots
    # itself is indistinguishable from one dom0 asked to reboot, and those have opposite fixes.
    $audit = Join-Path $Root 'install-reboot-audit.ps1'
    if (Test-Path -LiteralPath $audit) {
        Write-Log 'installing the reboot-cause audit (event-triggered, writes to the private volume)'
        try {
            $ao = & $audit 2>&1
            foreach ($l in @($ao | Select-Object -Last 5)) { Write-Log "  $l" }
            $tr = @($ao) | Where-Object { $_ -match '=== RESULT === changed=(\d+) failed=(\d+)' } | Select-Object -Last 1
            if ($tr -match 'changed=(\d+) failed=(\d+)') {
                $script:Result.detail.reboot_audit = "changed=$($Matches[1]) failed=$($Matches[2])"
            } else { $script:Result.detail.reboot_audit = 'ran, no result trailer' }
        } catch {
            Write-Log "reboot audit install failed: $($_.Exception.Message) (non-fatal)" 'WARN'
            $script:Result.detail.reboot_audit = "error: $($_.Exception.Message)"
        }
    } else {
        Write-Log 'install-reboot-audit.ps1 not in payload - reboot causes will not be recorded' 'WARN'
        $script:Result.detail.reboot_audit = 'not in payload'
    }

    # --- clock sync: REMOVED, and actively unregistered on upgrade -----------------------
    # WHAT THIS USED TO DO, and why it is gone. A SYSTEM scheduled task (QwtClockSync,
    # BootTrigger PT15S) ran guest\sync-clock-from-dom0.ps1, which looped a qrexec-client-vm
    # call to qubes.GetDate piped into powershell.exe -File set-time.ps1. Per successful boot
    # that is FOUR processes - two of them complete PowerShell runtimes - and one vchan, all
    # created inside boot+15 s.
    #
    # It was built on 2026-10-08 for a guest measured THREE HOURS off with its zone set to UTC.
    # docs/ADR-clock.md records what actually fixed that, and it was not this: every path that
    # creates a Windows guest now sets timezone=localtime BEFORE its first boot, so the RTC holds
    # dom0's local time from the first instant of Setup. Measured 2026-10-15 on a clean cell,
    # clock_boot_correction_s = 0 against a max of 60, where the same cell read 10800 that
    # morning. The ADR's own words for what remained: "The time pull is drift correction, not a
    # convention fix."
    #
    # The drift it corrects is 2.9 s - the only measured correction on record (19709's own
    # set-time log: "was -2.9 s out, now 0 s"). And dom0 already corrects drift without us:
    # /etc/cron.d/qubes-sync-clock runs qvm-sync-clock HOURLY, pushing qubes.SetDateTime to every
    # running qube, served by the very same set-time.ps1. The PUSH half shipped before our pull
    # and is untouched here; so is update-time.bat on the suspend/resume path.
    #
    # Jev, on the objective ("the clock is in sync") rather than on iterating this script:
    # pull_is_needed_at_all = not_needed 0.85, cheapest_sufficient_shape = drop_the_task 0.89,
    # three_hour_premise_is_gone 0.94, setter_powershell_is_wasteful 0.88.
    #
    # UNREGISTER, do not merely stop shipping. A guest upgraded from a build that registered the
    # task keeps running it for ever otherwise - the action path points into the Qubes Tools tree
    # and outlives setup, which was the point of installing it there.
    # Judge the EXIT CODE, never the stream: an absent task makes schtasks write to stderr, and under
    # ErrorActionPreference='Stop' merging that into the pipeline IS the terminating error (measured
    # 2026-10-28 on win11r-up: stage2 died "The system cannot find the file specified." at this line).
    $clockTaskPresent = $false
    try { & schtasks.exe /Query /TN 'QwtClockSync' *>$null; $clockTaskPresent = ($LASTEXITCODE -eq 0) } catch { $clockTaskPresent = $false }
    if ($clockTaskPresent) {
        try { & schtasks.exe /Delete /TN 'QwtClockSync' /F *>$null } catch { }
        $clockTaskStill = $false
        try { & schtasks.exe /Query /TN 'QwtClockSync' *>$null; $clockTaskStill = ($LASTEXITCODE -eq 0) } catch { $clockTaskStill = $false }
        if (-not $clockTaskStill) {
            Write-Log 'removed the obsolete boot-time clock pull (QwtClockSync) left by an earlier build'
            $script:Result.detail.clock_sync = 'unregistered'
        } else {
            Write-Log 'QwtClockSync is still registered after /Delete - remove it by hand (schtasks /Delete /TN QwtClockSync /F)' 'WARN'
            $script:Result.detail.clock_sync = 'still registered'
        }
    } else {
        $script:Result.detail.clock_sync = 'absent'
    }

    # --- profile seed: Default and Public, kept on the ROOT volume ---------------------------
    # MoveUsers puts every profile, Default and Public included, on the private volume. A standalone
    # made with `qvm-create --template` gets this root with a blank private volume, and the boot guard
    # (ensure-autologon.ps1 part 4) rebuilds Q:\Users from this copy (docs/ADR-windows.md section 14).
    # Data, attributes and timestamps, junctions excluded: the shape measured to give a working profile.
    # Refreshed at every install and upgrade, and by the boot guard at every boot (part 6); a failed copy
    # leaves such a standalone notice-only.
    # Templates only: `qvm-create --template` takes a TemplateVM, so no other qube's seed is ever read. A
    # class QubesDB cannot answer keeps the copy.
    $seedRoot = Join-Path $env:ProgramData 'Qubes\profile-seed'
    $seedOut = @()
    $seedClass = Read-QwtQubesDbValue '/type'
    if ($seedClass -and $seedClass -ne 'TemplateVM') { $seedOut += "skipped:$seedClass" }
    else { foreach ($sp in 'Default', 'Public') {
        $src = Join-Path 'C:\Users' $sp
        if (-not (Test-Path -LiteralPath $src)) { $seedOut += "${sp}:absent"; continue }
        $null = & robocopy.exe $src (Join-Path $seedRoot $sp) /MIR /COPY:DAT /DCOPY:DAT /XJ /R:0 /W:0 /NP /NFL /NDL /NJH /NJS 2>&1
        $rc = $LASTEXITCODE
        $seedOut += "${sp}:rc$rc"
        if ($rc -ge 8) { Write-Log "profile seed: robocopy $src -> $seedRoot failed (rc=$rc) - a standalone made from this template without its private volume will only be told the remedy" 'WARN' }
    } }
    $script:Result.detail.profile_seed = ($seedOut -join ' ')
    Write-Log "profile seed: $($seedOut -join ' ') in $seedRoot"

    # --- autologon: VERIFY what stage 1 armed -------------------------------------------
    # The arming happens in stage 1 (the password is only available there - see the note next to
    # it). What stage 2 can do, and must, is check the result and report it, so an install that
    # ends with a guest unable to log itself back in says so instead of looking clean.
    $ea = Join-Path $Root 'ensure-autologon.ps1'
    if (Test-Path -LiteralPath $ea) {
        try {
            # Cleared first (stale-exit-code trap, see Set-BootResume): ensure-autologon's exit code is
            # a CONTRACT - 0 armed, 2 definitively NOT armed, 3 could not be VERIFIED (its LSA probe
            # itself failed; no finding either way). The trailer's lsa= token says the same.
            $global:LASTEXITCODE = $null
            $eo = & $ea 2>&1
            $eaRc = $LASTEXITCODE
            foreach ($l in @($eo | Select-Object -Last 6)) { Write-Log "  $l" }
            $tr = @($eo) | Where-Object { $_ -match '=== RESULT === changed=(\d+) warnings=(\d+)' } | Select-Object -Last 1
            if ($tr -match 'warnings=(\d+)') {
                $eaWarn = [int]$Matches[1]
                $eaUnverified = ($eaRc -eq 3) -or ($tr -match 'lsa=unknown')
                if ($eaWarn -eq 0) {
                    $script:Result.detail.autologon = 'armed'
                    Write-Log 'autologon verified - this qube can come back on its own'
                } elseif ($NoAutologon) {
                    $script:Result.detail.autologon = 'skipped'
                    Write-Log 'autologon is NOT armed and /noautologon was given - leaving it' 'WARN'
                } elseif ($eaUnverified -and -not $script:AutologonPasswordBound) {
                    # UNVERIFIED IS NOT NOT-ARMED. The probe could not ask LSA; the secret may well be
                    # there. Re-arming here without a password would try the empty guess, and its
                    # 'bad-credentials' would then be reported as 'NOT usable: no password' - the
                    # wrong finding for a probe fault (audit 2026-09-08). With no password in hand the
                    # honest record is 'unverified'; a caller that passed one falls through to the
                    # arming below, which turns unknown into a verified state.
                    $script:Result.detail.autologon = 'unverified'
                    Write-Log ("autologon could NOT be verified: ensure-autologon.ps1 could not query the LSA secret " +
                               "(exit $eaRc, lsa=unknown). It may well be armed; no password was passed on this command " +
                               'line, so nothing is re-armed. Diagnose the LSA query failure in the lines above.') 'WARN'
                } else {
                    # NOT ARMED, so ARM IT FROM HERE. When stage 2 is the first (and only) stage to
                    # run - a guest whose boot ISO already enabled testsigning, or any upgrade - the
                    # -AutologonPassword on this command line was accepted and used for nothing, and
                    # the run reported ok=true with this WARN. The password is in hand on exactly the
                    # runs that matter (a task-resumed run had a stage 1, which armed it already);
                    # a run without one tries the empty-password guess the same way stage 1 does.
                    # An UNVERIFIED state with a password in hand lands here too: arming with the
                    # real password is what settles it.
                    $why = if ($eaUnverified) { 'could not be verified (LSA probe failed)' } else { 'is NOT armed' }
                    Write-Log "autologon $why - arming it from stage 2 (this run has the password if one was passed)"
                    $armedNow = Invoke-AutologonArming -Root $Root
                    if (-not $armedNow) {
                        # Cite the RECORDED reason, not 'no password': ensure-autologon also counts a
                        # missing DefaultUserName as a warning, and telling that user to supply a
                        # password is the wrong repair.
                        Write-Log "autologon is NOT usable ($($script:Result.detail.autologon)). This qube will come" 'WARN'
                        Write-Log '  back at a sign-in screen, which seamless mode does not display - arm it with' 'WARN'
                        Write-Log '  set-autologon.ps1 (a password, or -User if the account name is unset), or reinstall passing /autologon:PASSWORD.' 'WARN'
                    }
                }
            } else { $script:Result.detail.autologon = 'verify: no result trailer' }
        } catch {
            Write-Log "autologon verification failed: $($_.Exception.Message) (non-fatal)" 'WARN'
            $script:Result.detail.autologon = "verify-error: $($_.Exception.Message)"
        }
    } else {
        Write-Log 'ensure-autologon.ps1 not in payload - cannot verify autologon' 'WARN'
        $script:Result.detail.autologon = 'unverified'
    }

    # --- consumer-nag and privacy silencer: EVERY install, whatever /noapptweaks says ------------------------------------
    # Until 2026-12-13 this sat behind /noapptweaks, the switch every document and the setup window describe as the GPU
    # tweak ("Make applications draw in software"), and this script carries the owner's default-on Bing-off and Start
    # Recommended-off (12-13). Unticking a GPU option brought both back. /startmenuweb, read by the script itself, is the
    # opt-in that leaves them; /noapptweaks gates only the HW-accel tweak above.
    $quiet = Join-Path $Root 'quiet-desktop.ps1'
    if (Test-Path -LiteralPath $quiet) {
        Write-Log 'silencing consumer nags (OneDrive reminder, Spotlight, OOBE prompts)'
        try {
            $qo = & $quiet 2>&1
            $trailer = @($qo) | Where-Object { $_ -match '=== RESULT === changed=(\d+) failed=(\d+)' } | Select-Object -Last 1
            if ($trailer -match 'changed=(\d+) failed=(\d+)') {
                $script:Result.detail.quiet_desktop = "changed=$($Matches[1]) failed=$($Matches[2])"
            } else { $script:Result.detail.quiet_desktop = 'ran, no result trailer' }
        } catch {
            Write-Log "consumer-nag silencer failed: $($_.Exception.Message) (non-fatal)" 'WARN'
            $script:Result.detail.quiet_desktop = "error: $($_.Exception.Message)"
        }

        # RE-ASSERT AT EVERY BOOT, and keep a persistent copy to re-assert FROM.
        #
        # Running this once at install time is not enough, for two reasons that both bite in
        # normal use:
        #   * a feature update rewrites consumer surface - the same reason the autologon guard
        #     exists - so a qube that was quiet before 24H2 -> 25H2 is chatty after it;
        #   * this is a TEMPLATE. Its AppVMs get fresh user profiles, and the per-user half of
        #     these settings (File Explorer sync-provider adverts, ContentDeliveryManager) is
        #     written per profile. quiet-desktop.ps1 covers existing profiles and the Default
        #     hive, but only for profiles that exist WHEN IT RUNS.
        # The installer runs the script straight out of the setup payload, which does not
        # survive, so a persistent copy is a prerequisite rather than a nicety.
        try {
            $qBin = Join-Path $script:DefaultBinDir 'quiet-desktop.ps1'
            New-Item -ItemType Directory -Force (Split-Path $qBin) | Out-Null
            # ITS LOG SINK FIRST (docs/ADR-logging.md): the guard exits 1 at every boot without log.ps1 beside
            # it, so with none in the payload nothing is placed or registered, and a guard an earlier install
            # registered keeps its own copy.
            $qSink = Join-Path $Root 'log.ps1'
            if (-not (Test-Path -LiteralPath $qSink)) { throw "log.ps1 is not in the payload ($qSink)" }
            $qSinkBin = Join-Path (Split-Path $qBin) 'log.ps1'
            if (-not ((Test-Path -LiteralPath $qSinkBin) -and
                      (Get-FileHash -LiteralPath $qSinkBin).Hash -eq (Get-FileHash -LiteralPath $qSink).Hash)) {
                Copy-Item -LiteralPath $qSink -Destination $qSinkBin -Force
            }
            Copy-Item -LiteralPath $quiet -Destination $qBin -Force
            # PT2H, the update tasks' bound: the guard's work takes seconds, so only a hang reaches the limit, and
            # its stop (event 329) is what the death reporter tells dom0. PT5M was reached by PowerShell's own start
            # on a slow boot.
            $qXml = (Get-Content -LiteralPath (Join-Path $PSScriptRoot 'Install-QwtImproved.quiet-desktop-guard.xml') -Raw).TrimEnd("`r","`n").Replace('@@QBIN@@', "$($qBin)")
            $qf = Join-Path $env:TEMP 'qubes-quiet-desktop.xml'
            [IO.File]::WriteAllText($qf, $qXml, [Text.Encoding]::Unicode)
            $qr = & schtasks /create /tn QubesQuietDesktopGuard /xml "$qf" /f 2>&1
            Write-Log ("quiet-desktop boot guard rc=$LASTEXITCODE : " + ($qr -join ' '))
            $script:Result.detail.quiet_desktop_guard = "rc=$LASTEXITCODE"
        } catch {
            Write-Log "quiet-desktop boot guard failed: $($_.Exception.Message) (non-fatal)" 'WARN'
            $script:Result.detail.quiet_desktop_guard = "error: $($_.Exception.Message)"
        }
    }

    # --- AN APPVM'S OWN MACHINE IDENTIFIERS (owner 2026-12-22; docs/PLAN-privacy.md 4 item 2) ------------------------------
    # Registered on every install, as the AppVMs boot this root; the script itself leaves a template or a standalone alone.
    # NO DELAY on its boot trigger, unlike the guard above: it has to be done before the programs that read the values.
    $idSrc = Join-Path $Root 'appvm-identity.ps1'
    if (Test-Path -LiteralPath $idSrc) {
        try {
            $idBin = Join-Path $script:DefaultBinDir 'appvm-identity.ps1'
            New-Item -ItemType Directory -Force (Split-Path $idBin) | Out-Null
            Copy-Item -LiteralPath (Join-Path $Root 'log.ps1') -Destination (Join-Path (Split-Path $idBin) 'log.ps1') -Force
            Copy-Item -LiteralPath $idSrc -Destination $idBin -Force
            $idXml = (Get-Content -LiteralPath (Join-Path $PSScriptRoot 'Install-QwtImproved.appvm-identity.xml') -Raw).TrimEnd("`r","`n").Replace('@@IBIN@@', "$($idBin)")
            $idf = Join-Path $env:TEMP 'qubes-appvm-identity.xml'
            [IO.File]::WriteAllText($idf, $idXml, [Text.Encoding]::Unicode)
            $idr = & schtasks /create /tn QubesAppVmIdentity /xml "$idf" /f 2>&1
            Write-Log ("AppVM identity boot task rc=$LASTEXITCODE : " + ($idr -join ' '))
            $script:Result.detail.appvm_identity = "rc=$LASTEXITCODE"
        } catch {
            Write-Log "AppVM identity boot task failed: $($_.Exception.Message) - AppVMs of this template will show its identifiers (non-fatal)" 'WARN'
            $script:Result.detail.appvm_identity = "error: $($_.Exception.Message)"
        }
    }

    # --- PV NIC priming latch: UNCONDITIONAL, every qube class (owner, 2026-08-29) -------
    # Was TEMPLATES-only. The stated reason was that "a StandaloneVM has a persistent root that
    # completes the vif install on its own first netvm boot". MEASURED 2026-08-29 and that is
    # FALSE: on win10-u10, freshly installed from our package with netvm='' and then given a vif
    # live, the PV NIC landed in PnP Error (XENVIF\VEN_XP&DEV_NET\0, XENNET Stopped) and stayed
    # there until a reboot. A second boot is a FAILURE, not a property - it is precisely what the
    # latch exists to remove. The old comment already conceded "priming a non-template is
    # harmless", so there was never a cost to doing it everywhere, only an untested assumption
    # that it was unnecessary. Now seeded for EVERY class; the class is read only for the log.
    # (guest/pvnic-selfprime.ps1 is transactional: tasks registered first, latch armed last.) The class is read LIVE from qubesdb via the
    # client DLL in SYSTEM32 (qdb_open/qdb_read) - the earlier "qubesdb is unreadable in a
    # Windows guest" belief was a P/Invoke marshaling bug, now retired. /type is the exact class
    # name. Non-template, or class unreadable -> skip harmlessly. (If a qube is converted to a
    # template AFTER install, re-run priming or let clone-to-template seed it.)
    $primeClass = $null
    try {
        if (-not ('QdbPrime' -as [type])) {
            Add-Type @'
using System; using System.Runtime.InteropServices;
public static class QdbPrime {
    [DllImport("qubesdb-client.dll", CallingConvention=CallingConvention.Cdecl)]
    public static extern IntPtr qdb_open(IntPtr vmname);
    [DllImport("qubesdb-client.dll", CallingConvention=CallingConvention.Cdecl, CharSet=CharSet.Ansi)]
    public static extern IntPtr qdb_read(IntPtr h, string path, out uint value_len);
    [DllImport("qubesdb-client.dll", CallingConvention=CallingConvention.Cdecl)]
    public static extern void qdb_close(IntPtr h);
}
'@
        }
        # The read is retried: a single failed attempt used to fall through to
        # "skipped-non-template", silently shipping an unprimed template (the exact
        # AppVM restart-loop this block exists to prevent). Field-observed as an
        # intermittent misread; each retry re-opens the connection.
        for ($qtry = 0; $qtry -lt 3 -and -not $primeClass; $qtry++) {
            if ($qtry -gt 0) { Start-Sleep 2 }
            $qh = [QdbPrime]::qdb_open([IntPtr]::Zero)
            if ($qh -ne [IntPtr]::Zero) {
                $ql = [uint32]0
                $qp = [QdbPrime]::qdb_read($qh, '/type', [ref]$ql)
                if ($qp -ne [IntPtr]::Zero) { $primeClass = [Runtime.InteropServices.Marshal]::PtrToStringAnsi($qp, [int]$ql) }
                [QdbPrime]::qdb_close($qh)
            }
        }
    } catch { }
    # FAIL CLOSED on an unreadable class: priming is transactional (tasks registered,
    # latch armed last; an AppVM re-arms per boot, a StandaloneVM tolerates the armed
    # latch - its persistent root completes the vif install either way), while SKIPPING
    # on a template is the restart-loop defect. So: known TemplateVM -> prime; class
    # unreadable after retries -> prime anyway; known non-template -> skip.
    $primeIndeterminate = [string]::IsNullOrEmpty($primeClass)
    # The class no longer gates anything - it is recorded for the log only.
    if ($primeIndeterminate) { Write-Log 'qubesdb /type unreadable - priming anyway (it is unconditional)' 'WARN' }
    if ($true) {
        $primeOk = $false
        $deployPrime = Join-Path $Root 'pvnic-selfprime.ps1'
        if (Test-Path -LiteralPath $deployPrime) {
            Write-Log "class='$(if ($primeIndeterminate) { 'indeterminate' } else { $primeClass })': seeding PV NIC priming latch UNCONDITIONALLY (pvnic-selfprime.ps1)"
            try {
                $global:LASTEXITCODE = $null
                $pp = & $deployPrime 2>&1
                $primeRc = $LASTEXITCODE
                foreach ($l in @($pp | Select-Object -Last 4)) { Write-Log "  $l" }
                # JUDGE THE SCRIPT'S VERDICT, not the fact that it returned. pvnic-selfprime.ps1
                # reports through its MARKJSON trailer (ok / rolled_back / errors) and exit 1 on
                # rollback; this used to record 'seeded' unconditionally, and then ARM THE LATCH
                # below - on a rolled-back priming (csc missing, sc create 1072, task registration
                # refused) that shipped a template LATCHED WITH NO APPLIER: every AppVM completes its
                # PV NIC install in one boot and sits on APIPA, silently, while the RESULT said
                # pvnic_prime=seeded. Exactly the state the script is transactional to forbid.
                $lines = @($pp | ForEach-Object { "$_" })
                $mj = $null
                for ($li = 0; $li -lt $lines.Count; $li++) {
                    if ($lines[$li].Trim() -eq 'MARKJSON' -and ($li + 1) -lt $lines.Count) { $mj = $lines[$li + 1] }
                }
                $verdict = $null
                if ($mj) { try { $verdict = $mj | ConvertFrom-Json } catch { $verdict = $null } }
                if ($verdict -and ($verdict.PSObject.Properties.Name -contains 'ok') -and [bool]$verdict.ok -and ($primeRc -eq 0 -or $null -eq $primeRc)) {
                    $primeOk = $true
                    $script:Result.detail.pvnic_prime = if ($primeIndeterminate) { 'seeded-indeterminate-class' } else { 'seeded' }
                } else {
                    $why = if (-not $mj) { 'no MARKJSON trailer' }
                           elseif (-not $verdict) { 'MARKJSON trailer unparseable' }
                           else { "ok=$($verdict.ok) rolled_back=$($verdict.rolled_back) errors=$(($verdict.errors | ConvertTo-Json -Compress -Depth 3))" }
                    Write-Log "PV NIC PRIMING FAILED (exit '$primeRc'; $why) - the latch will NOT be armed; AppVMs from this template will demand a restart on their first netvm boot (the loud state) instead of running applier-less" 'ERROR'
                    $script:Result.detail.pvnic_prime = "FAILED: exit '$primeRc'; $why"
                    $script:Result.detail.pvnic_prime_failed = $true
                }
            } catch {
                Write-Log "PV NIC PRIMING FAILED: $($_.Exception.Message) - the latch will NOT be armed" 'ERROR'
                $script:Result.detail.pvnic_prime = "error: $($_.Exception.Message)"
                $script:Result.detail.pvnic_prime_failed = $true
            }
        } else {
            Write-Log 'pvnic-selfprime.ps1 not in payload - PV NIC priming unavailable, latch NOT armed (no applier to arm it for)' 'WARN'
            $script:Result.detail.pvnic_prime = 'not in payload'
        }
        # ARM THE LATCH NOW, as the last act before this installer shuts the guest down.
        #
        # pvnic-selfprime.ps1 is transactional on purpose: it registers the tasks and lets the TASK
        # arm the latch, so a failed registration can never leave a template latched-but-applierless.
        # The task runs ~25-29 s into a boot - and the installer shuts the guest down immediately
        # after this point ("ONE guest shutdown for the whole install"), so on a normal install the
        # task never gets that far and the template ships with NICS UNSET.
        #
        # xen.sys consumes NICS at every boot (delete-on-read) and vetoes it unless an Enum\XENBUS
        # subkey name contains "VIF", so an unset latch means an AppVM cannot complete its PV NIC
        # install in one volatile boot: it demands a restart, the volatile root discards the
        # half-finished install, and Qubes halts the qube. That is the "AppVM shuts down a couple of
        # seconds after starting" report from the field (forum posts 56, 70, 89).
        #
        # Arming here is safe ONLY under the precondition the sentence used to assert as a given:
        # "the tasks are already registered above". That was false whenever pvnic-selfprime rolled
        # back (it deletes the tasks AND the payload), so it is now CHECKED, twice: the script's own
        # ok=true verdict above, and the QubesPvNic task actually present right now. Without both,
        # the latch stays unset - the known LOUD crash state (an AppVM demands a restart on its
        # first netvm boot), never the silent applier-less one. An AppVM re-arms per boot anyway.
        # (The xenbus_monitor shipping state - disabled, AutoReboot=0 - is asserted below for EVERY
        # qube class, not just templates; 4.3.6 had it in this branch only, which left StandaloneVMs
        # with silent-AutoReboot permanently armed.)
        $global:LASTEXITCODE = $null
        try { & schtasks.exe /Query /TN QubesPvNic *>$null } catch { }
        $pvnicTaskPresent = ($LASTEXITCODE -eq 0)
        $global:LASTEXITCODE = 0
        # THE LATCH MUST NOT BE ARMED OVER A FAILED xenvif UPGRADE. pnputil's exit code is taken as
        # the xenvif outcome above, but the bind is async and reboot-deferred; if that upgrade
        # FAILED, unplugging the emulated NIC at the next boot leaves every AppVM with NO NIC -
        # stock rev-4 xenvif cannot bind xennet - and the RESULT said ok:true. (audit 2026-09-16 #3)
        $xenvifFailed = ("$($script:Result.detail.pv_xenvif)" -like 'failed*')
        if ($xenvifFailed) {
            Write-Log ("PV NIC unplug latch NOT armed: the xenvif upgrade FAILED ($($script:Result.detail.pv_xenvif)) - " +
                       'unplugging the emulated NIC with a driver that cannot bind xennet would leave every AppVM with NO NIC') 'ERROR'
        }
        if (-not $primeOk -or -not $pvnicTaskPresent -or $xenvifFailed) {
            Write-Log ("PV NIC unplug latch NOT armed: priming ok=$primeOk, QubesPvNic task present=$pvnicTaskPresent - arming without the " +
                       'applier would put every AppVM on APIPA silently') 'ERROR'
            $script:Result.detail.pvnic_latch = "not-armed: prime_ok=$primeOk task_present=$pvnicTaskPresent"
        } else {
        try {
            reg add "HKLM\SYSTEM\CurrentControlSet\Services\XEN\Unplug" /v NICS /t REG_DWORD /d 1 /f | Out-Null
            reg add "HKLM\SYSTEM\CurrentControlSet\Enum\XENBUS\VEN_XP0001&DEV_VIF" /f | Out-Null
            $nics = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Services\XEN\Unplug' -EA SilentlyContinue).NICS
            if ($nics -eq 1) {
                Write-Log 'PV NIC unplug latch armed for shutdown (NICS=1)'
                $script:Result.detail.pvnic_latch = 'armed'
            } else {
                Write-Log "PV NIC unplug latch did NOT read back armed (NICS='$nics') - AppVMs on this template may restart-loop" 'WARN'
                $script:Result.detail.pvnic_latch = "unconfirmed:$nics"
            }
        } catch {
            Write-Log "arming the PV NIC unplug latch failed: $($_.Exception.Message)" 'WARN'
            $script:Result.detail.pvnic_latch = "error: $($_.Exception.Message)"
        }
        } # end: latch armed only under a verified applier
    }

    # --- PV DISK LATCH (docs/ADR-boot.md 6) -----------------------------------------------------
    # The PV bus driver's INF writes Services\XEN\Unplug DISKS=0 whenever its service is installed
    # (xenbus.inf AddReg XenBus_Unplug, no NOCLOBBER), and a same-version reinstall (REINSTALL=ALL)
    # makes DIFxApp repair it onto the device. xen.sys reads the latch delete-on-read at boot start,
    # so the next boot kept the EMULATED disk, and every unmap of a call into the guest then waited on
    # a QEMU that was also carrying the system disk: the 2026-11-25 WIN10-reinstall freeze (xentop:
    # guest VBD 0, stub 3,247,024 sectors read). Re-arm it here, as NICS is above. Gated: only a guest
    # whose C: was on the PV path when this run started, whose xenvbd is boot-start with its image on
    # disk, and which has the Enum\XENBUS VBD key xen.sys itself requires before it unplugs. Any gate
    # failing leaves the INF's 0 (the first boot is emulated, as before), says why at ERROR, and tells
    # the per-boot task (pvnic-selfprime.ps1) that that one boot is expected to be emulated.
    $qwtStateKey = 'HKLM:\SOFTWARE\Invisible Things Lab\Qubes Tools'
    $diskWhy = $null
    try {
        $vbdSvc = Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Services\xenvbd' -EA SilentlyContinue
        $vbdImg = if ($vbdSvc -and $vbdSvc.ImagePath) { "$($vbdSvc.ImagePath)" -replace '^\\SystemRoot\\', "$env:WINDIR\" -replace '^(?i)system32\\', "$env:WINDIR\System32\" } else { "$env:WINDIR\System32\drivers\xenvbd.sys" }
        $vbdEnum = @(Get-ChildItem -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Enum\XENBUS' -EA SilentlyContinue |
                     Where-Object { $_.PSChildName -match 'VBD' })
        if ($script:Result.detail.pv_boot_disk -ne $true) { $diskWhy = "C: was not on the PV path when this run started (pv_boot_disk=$($script:Result.detail.pv_boot_disk))" }
        elseif (-not $vbdSvc -or $vbdSvc.Start -ne 0) { $diskWhy = "xenvbd is not boot-start (Start='$($vbdSvc.Start)')" }
        elseif (-not (Test-Path -LiteralPath $vbdImg)) { $diskWhy = "xenvbd image '$vbdImg' is not on disk" }
        elseif ($vbdEnum.Count -eq 0) { $diskWhy = 'no Enum\XENBUS subkey names VBD - xen.sys would veto the unplug' }
        if ($diskWhy) {
            # A clean install starts on the emulated disk: not arming is the design there, INFO. A guest
            # that WAS on the PV path and fails a later gate is an anomaly, ERROR; an unreadable probe, WARN.
            $lvl = if ($script:Result.detail.pv_boot_disk -eq $false) { 'INFO' } elseif ($script:Result.detail.pv_boot_disk -eq $true) { 'ERROR' } else { 'WARN' }
            # WHAT THE LATCH ACTUALLY HOLDS, read back rather than assumed (docs/ADR-boot.md 2 rule 5a): xenvbd, live in this
            # stage when a PV disk is attached (qwt-ng's answer stick), may have armed it itself, and the stage's msiexec may
            # have written the INF's 0 after that. Non-zero = xen.sys unplugs the emulated disk at the next boot start (if an
            # Enum\XENBUS VBD key exists by then); 0 or absent = the next boot keeps the emulated disk.
            $disksNow = $null
            try { $disksNow = (Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Services\XEN\Unplug' -Name DISKS -ErrorAction Stop).DISKS } catch { }
            $script:Result.detail.pvdisk_latch_disks = if ($null -eq $disksNow) { 'absent' } else { "$disksNow" }
            Write-Log "PV disk unplug latch NOT armed by this installer: $diskWhy - XEN\Unplug DISKS reads '$($script:Result.detail.pvdisk_latch_disks)' now (0 or absent: the next boot runs on the EMULATED disk)" $lvl
            $script:Result.detail.pvdisk_latch = "not-armed: $diskWhy"
            # NEVER New-Item -Force on an existing key: it recreates the key EMPTY (values and subkeys gone). This is
            # winutils' REG_CONFIG_KEY - InstallDir and every module's config - and the unguarded form left a clean
            # install with no InstallDir, so advertise-tools found no gui-agent.exe and qrexec never registered.
            if (-not (Test-Path -LiteralPath $qwtStateKey)) { New-Item -Path $qwtStateKey -Force -EA SilentlyContinue | Out-Null }
            Set-ItemProperty -LiteralPath $qwtStateKey -Name PvDiskEmulatedBootExpected -Value $diskWhy
        } else {
            reg add "HKLM\SYSTEM\CurrentControlSet\Services\XEN\Unplug" /v DISKS /t REG_DWORD /d 1 /f | Out-Null
            $disks = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Services\XEN\Unplug' -EA SilentlyContinue).DISKS
            Remove-ItemProperty -LiteralPath $qwtStateKey -Name PvDiskEmulatedBootExpected -EA SilentlyContinue
            if ($disks -eq 1) {
                Write-Log "PV disk unplug latch armed for shutdown (DISKS=1; xenvbd '$vbdImg' boot-start, $($vbdEnum.Count) VBD enum key(s))"
                $script:Result.detail.pvdisk_latch = 'armed'
            } else {
                Write-Log "PV disk unplug latch did NOT read back armed (DISKS='$disks') - the next boot may run on the EMULATED disk" 'ERROR'
                $script:Result.detail.pvdisk_latch = "unconfirmed:$disks"
            }
        }
    } catch {
        Write-Log "arming the PV disk unplug latch failed: $($_.Exception.Message) - the next boot may run on the EMULATED disk" 'ERROR'
        $script:Result.detail.pvdisk_latch = "error: $($_.Exception.Message)"
    }

    # --- netvm hotplug: re-apply Qubes addressing when an interface appears ----------
    # QWT applies the qubesdb-driven static IP with network-setup.exe at BOOT, and nothing
    # re-runs it when a vif is hot-plugged, so `qvm-prefs <vm> netvm <net>` on a running
    # guest leaves it on APIPA (169.254.*) with no gateway until a reboot (measured
    # 2026-08-07). This registers a SYSTEM task triggered by NetworkProfile event 10000
    # ("network connected"), which fires on vif arrival. VERIFIED end to end: detach ->
    # attach restored 10.137.0.70 by itself within 15 s, no manual step, no reboot.
    #
    # DECIDED HERE, AFTER pvnic-selfprime, AND ONLY IF THE STOCK APPLIER IS STILL THERE. This block
    # used to run right after msiexec, when network-setup.exe had just been installed - and then
    # pvnic-selfprime, later in this same stage, DELETED that binary (its QwtngNetSetup service and
    # QubesPvNic task, itself on event 10000, own the job now). Every default install therefore
    # shipped a SYSTEM event task whose action no longer existed, failing 0x80070002 on every vif
    # arrival while the RESULT said net_reapply_task='registered'; and on a guest where selfprime
    # rolled back, two mechanisms fired on one event. One event, one consumer: the stock task is
    # registered only when the stock applier was kept, and removed when the applier is gone.
    $netExe = 'C:\Program Files\Qubes Tools\bin\network-setup.exe'
    if (-not (Test-Path -LiteralPath $netExe)) {
        # Applier retired by pvnic-selfprime: retire the task too, including one left by an earlier
        # install of this package (upgrade path). Absence of the task is the desired state, so a
        # 'cannot find' from schtasks is not an error.
        try { & schtasks.exe /Delete /TN QubesNetworkReapply /F *>$null } catch { }
        $global:LASTEXITCODE = 0
        Write-Log 'QubesNetworkReapply not registered: network-setup.exe is retired, QubesPvNic owns NetworkProfile event 10000 (any older task removed)'
        $script:Result.detail.net_reapply_task = 'not-needed (stock applier retired; QubesPvNic owns event 10000)'
    } else {
        # The stock applier survived - pvnic-selfprime was not shipped or rolled back (already an ERROR
        # above). The stock task is the only hotplug cover left, so it is registered, and said so.
        Write-Log 'network-setup.exe still present (pvnic-selfprime did not replace it) - registering the STOCK hotplug re-apply task' 'WARN'
        $taskXml = Join-Path $env:TEMP 'qubes-netreapply.xml'
        $sub = '&lt;QueryList&gt;&lt;Query Id="0" Path="Microsoft-Windows-NetworkProfile/Operational"&gt;' +
               '&lt;Select Path="Microsoft-Windows-NetworkProfile/Operational"&gt;*[System[EventID=10000]]' +
               '&lt;/Select&gt;&lt;/Query&gt;&lt;/QueryList&gt;'
        $xml = (Get-Content -LiteralPath (Join-Path $PSScriptRoot 'Install-QwtImproved.net-reapply.xml') -Raw).TrimEnd("`r","`n").Replace('@@SUBSCRIPTION@@', "$($sub)").Replace('@@NETEXE@@', "$($netExe)")
        [IO.File]::WriteAllText($taskXml, $xml, [Text.Encoding]::Unicode)
        # Cleared first: a swallowed stderr throw leaves the PREVIOUS native command's exit code in
        # $LASTEXITCODE, and this site judged it as its own. $null reads as failure below.
        $global:LASTEXITCODE = $null
        try { $out = & schtasks /create /tn QubesNetworkReapply /xml $taskXml /f 2>&1 } catch { $out = "$_" }
        Remove-Item $taskXml -ErrorAction SilentlyContinue
        if ($LASTEXITCODE -eq 0) {
            Write-Log 'registered QubesNetworkReapply (stock applier; netvm hotplug re-applies addressing automatically)'
            $script:Result.detail.net_reapply_task = 'registered (stock applier kept)'
        } else {
            Write-Log "could not register QubesNetworkReapply ($LASTEXITCODE) - netvm hotplug will need network-setup.exe by hand" 'WARN'
            $script:Result.detail.net_reapply_task = "failed rc=$LASTEXITCODE"
        }
    }

    # SHIPPING STATE, every qube class: xenbus_monitor disabled, AutoReboot=0, no reboot request
    # left parked. The msiexec earlier in this stage re-registered the service auto-start; this is
    # the assertion that outlives the install. The per-boot payload re-asserts it on templates and
    # AppVMs; a StandaloneVM (no payload) relies on exactly this line - 4.3.6 missed it there.
    # The Request key holds whatever reboot demand the install itself parked (xenvbd's, typically);
    # clearing it costs nothing - a demand that still matters is re-filed by the driver on the next
    # boot that needs it, and the next boot completes the binding anyway (that is the documented
    # ONE-shutdown handover).
    try {
        # Disable-XenbusMonitor now clears the Request key itself, through the registry API. The
        # reg.exe delete that used to follow it here threw on an ABSENT key (stderr -> terminating
        # error under ErrorActionPreference=Stop), and being inside this try/catch that silently
        # skipped the state read and log lines below - so the shipping state went unrecorded
        # exactly when it was already correct.
        Disable-XenbusMonitor -Why 'final act: shipping state' | Out-Null
        $arFinal = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Services\xenbus_monitor\Parameters' -EA SilentlyContinue).AutoReboot
        $xbmFinal = Get-Service xenbus_monitor -EA SilentlyContinue
        Write-Log "xenbus_monitor shipping state: AutoReboot=$arFinal start=$($xbmFinal.StartType) status=$($xbmFinal.Status)"
        $script:Result.detail.xenbus_autoreboot_final = $arFinal
        $script:Result.detail.xenbus_monitor_final = "$($xbmFinal.StartType)/$($xbmFinal.Status)"
    } catch { Write-Log "could not assert xenbus_monitor shipping state: $($_.Exception.Message)" 'WARN' }

    # UAC PROMPTS ON THE NORMAL DESKTOP (owner decision 2026-08-27). The secure desktop is
    # never granted to dom0 (its dimming backdrop mapped as an unclosable black window WAS
    # the field-reported bug; the agent now freezes all output while it is up), which makes
    # a secure-desktop UAC prompt INVISIBLE - the qube just sits there until the prompt
    # times out. PromptOnSecureDesktop=0 renders consent on the Default desktop instead:
    # the prompt becomes an ordinary dom0 window the user can see and answer. UAC itself
    # stays ON (EnableLUA untouched - the admin/kernel ladder is real guest->host attack
    # surface reduction); what is traded away is secure-desktop prompt integrity against
    # in-guest overlay deception, a distinction worth little inside a qube. UIPI still
    # blocks synthesized input from medium-IL guest code. Revert per guest:
    #   reg add HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System /v PromptOnSecureDesktop /t REG_DWORD /d 1 /f
    try {
        & reg.exe add 'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System' `
            /v PromptOnSecureDesktop /t REG_DWORD /d 0 /f /reg:64 | Out-Null
        $psd = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System' -EA SilentlyContinue).PromptOnSecureDesktop
        Write-Log "UAC consent rendering: PromptOnSecureDesktop=$psd (0 = visible in dom0; EnableLUA untouched)"
        $script:Result.detail.uac_prompt_on_secure_desktop = $psd
    } catch { Write-Log "could not seed PromptOnSecureDesktop: $($_.Exception.Message)" 'WARN' }

    # ---- QREXEC-RELEASE-BEGIN
    # THE DEVICE WORK IS DONE - NOW THE QREXEC SERVICE (docs/ADR-boot.md 2). Everything since msiexec that touched a
    # device or a driver - xenvif, xencons, the IDD device and the VGA disable, the overlays, the PV NIC priming latch,
    # the shipping state, the UAC policy - ran with QrexecAgent HELD, so no call from dom0 could land
    # in it (each would map and unmap the caller's vchan ring in the guest: two synchronous round trips to QEMU, the
    # recorded freeze shape). From here the stage deploys the Windows Update agent (no device work - UPDATER-DEPLOY just
    # below), grades itself and writes its RESULT. (The GUI watchdog, which declares QrexecAgent as its dependency, is no
    # longer restarted in this stage - "NO RESTART OF THE GUI AGENT, EVER" below, 2026-12-15 - so nothing starts
    # QrexecAgent behind this site.)
    # On -Auto -RebootAtEnd, and in a qwt-ng create stage 2 (docs/ADR-boot.md 2 rule 5a: create powers off through the
    # answer stick right after the RESULT), the service stays held here and starts right before the power-off, for the
    # gui-only advertise (Start-QrexecAgentForGuiOnlyAdvertise); in a create, Fail and the main catch keep it held to the
    # stick power-off and a stick report that cannot power off keeps it held in this boot; on -Auto -RebootAtEnd, Fail,
    # the main catch and a refused power-off start it on their paths. Nothing here is a pause: the start is observed, like every start of this stage.
    if (($Auto -and $RebootAtEnd) -or (Test-QwtNgCreateInFlight)) {
        Skip-HeldQrexecAgentForPowerOff
    } else {
        [void](Start-HeldQrexecAgent -Site 'after-device-work')
    }
    # ---- QREXEC-RELEASE-END

    # --- Windows Update agent (default ON, /noupdates skips) ----------------------------
    # Updates are dom0-owned: the guest reports availability via qubes.NotifyUpdates and
    # installs ONLY when dom0 asks, exactly like a Linux qube. install-updater-agent.ps1 also
    # makes dom0's stock `qubes-vm-update` (and the Qubes Update GUI) able to drive this qube,
    # and turns Windows' own auto-update OFF. Deployed by DEFAULT: behind a switch it would
    # never be there when the user clicks Update.
    # NOT FATAL TO THE INSTALL, BUT NEVER QUIET (2026-10-04). A refused or failed deploy used to be one WARN line here and
    # updater_agent='error: ...' in a RESULT only the test harness reads; the install then said INSTALL COMPLETE, dom0 was never
    # told, and the guest kept its PREVIOUS updater. Measured on the reporter's environment (quick-upgrade of 4.3.34 over the
    # German 25H2 template at 4.3.29, 2026-10-04 18:28): the deploy ran 3 min after boot, inside the previous updater's boot
    # scan, refused with QWTUPDMUTEXHELD, and the RESULT was ok:true - the field report (dom0 shows no updates while Windows
    # Update lists one) reproduced. Now the failure is an ERROR here, an error-class flag that makes the RESULT ok:false
    # (updater_agent_failed), the last lines before the RESULT in plain words, and a dom0 notification once QrexecAgent is up
    # (UPDATER-DEPLOY-VERDICT at the end of this stage).
    # AFTER THE QREXEC RELEASE, NOT IN THE HOLD (2026-10-04). The deploy touches no device and no driver (a csc compile, the relay
    # process, three scheduled tasks, NoAutoUpdate), so it is not part of the device work docs/ADR-boot.md 2 holds QrexecAgent for;
    # it only sat in that stretch. There, a deploy that waits for the previous updater's running boot scan (install-updater-agent.ps1,
    # DEPLOY-MUTEX) would keep dom0 out of the guest for as long as the scan holds on - and that scan reaches dom0's update proxy
    # over qrexec (qubes.UpdatesProxy), so with the service held it had no network path to finish on. Here dom0 can reach the guest
    # and the scan can complete while the deploy waits. On -Auto -RebootAtEnd QrexecAgent is still held here: it starts only right
    # before the power-off, for the gui-only advertise.
    Write-QwtStep 'updater'
    # ---- UPDATER-DEPLOY-BEGIN  (tools/tests/wu-deploy-loud-test.ps1 runs this region)
    if ($NoUpdaterAgent) {
        Write-Log 'Windows Update agent SKIPPED (/noupdates)'
        $script:Result.detail.updater_agent = 'skipped'
    } else {
        $deployUpd = Join-Path $Root 'install-updater-agent.ps1'
        if (Test-Path -LiteralPath $deployUpd) {
            Write-Log 'deploying the Windows Update agent (dom0-driven; /noupdates to skip)'
            try {
                # STREAMED into this log as each line arrives, not the last six after the call returns: the deploy may now wait
                # for a running update scan (minutes, a line every 30 s), and a deploy that THROWS used to leave none of its own
                # lines here at all - the reporter's log carries the refusal and nothing of what led to it.
                $ud = & $deployUpd -SetupRoot $Root 2>&1 | ForEach-Object { Write-Log "  $_"; "$_" }
                # JUDGE THE SCRIPT'S OWN LAST LINE, not the fact that it returned. 'deployed' used to be
                # recorded whenever the call did not throw - so a deploy that stopped short without
                # throwing (a trap or a non-terminating error swallowing a step) shipped as 'deployed' in
                # the RESULT. install-updater-agent.ps1 has no '=== RESULT ===' trailer; its final
                # `Log 'updater agent deployed'` is the completion witness and is only reached when every
                # registration before it passed (each throws on failure). Widen this match if that
                # script grows a real trailer.
                $udDone = @($ud | Where-Object { "$_" -match 'updater agent deployed\s*$' }).Count -gt 0
                if ($udDone) {
                    $script:Result.detail.updater_agent = 'deployed'
                } else {
                    Write-Log ('install-updater-agent.ps1 returned WITHOUT its completion line ("updater agent deployed") - ' +
                               'the deploy did not run to its end; recorded as incomplete, not deployed') 'ERROR'
                    $script:Result.detail.updater_agent = 'incomplete: returned without the completion line'
                    $script:Result.detail.updater_agent_failed = $true
                    $script:UpdaterDeployFailure = Get-UpdaterDeployFailureRecord -Message 'install-updater-agent.ps1 returned without its completion line'
                }
                # Two settings live in dom0 and cannot be applied from in here. The RPM's
                # These are dom0-side and cannot be set from in here, so NAME them: a qube missing them fails to
                # update, and this package ships no dom0 script to apply them (owner, 2026-10-07).
                Write-Log 'NOTE: dom0-side, this qube also needs:  qvm-features <qube> vmexec 1  and  qvm-prefs <qube> qrexec_timeout 600'
                Write-Log '      (sets feature vmexec=1 and raises qrexec_timeout; without them'
                Write-Log '       the Qubes Update tool cannot drive this qube)'
            } catch {
                $udMsg = "$($_.Exception.Message)"
                $script:UpdaterDeployFailure = Get-UpdaterDeployFailureRecord -Message $udMsg
                Write-Log "Windows Update agent deploy FAILED: $udMsg" 'ERROR'
                Write-Log "  the install continues without it; this qube keeps its previous updater (if any). $($script:UpdaterDeployFailure.remedy)" 'ERROR'
                $script:Result.detail.updater_agent = "error: $udMsg"
                $script:Result.detail.updater_agent_failed = $true
            }
        } else {
            Write-Log 'install-updater-agent.ps1 not in payload - updater agent unavailable' 'WARN'
            $script:Result.detail.updater_agent = 'not in payload'
        }
    }
    # ---- UPDATER-DEPLOY-END

    # ok MEANS ok. This line used to write ok=true UNCONDITIONALLY, while the warn-and-continue
    # paths above recorded their failures only in detail.* flags that no harness reads - so an
    # install with a failed IDD activation, a failed xenvif upgrade, a dead gui-agent or an
    # un-primed PV NIC graded GREEN (audit 2026-09-16, the systemic finding). The install DID run
    # to completion, so this is NOT the Fail path (no teardown, no resume-task clearing, the
    # reboot logic below is unchanged): ok simply reflects the truth, and the RESULT names why.
    # ---- STAGE2-OK-FOLD-BEGIN  (tools/tests/wu-deploy-loud-test.ps1 runs this block)
    $errFlags = @()
    $dd = $script:Result.detail
    if ($dd.idd_failed -eq $true)                                   { $errFlags += 'idd_failed' }
    if ($dd.updater_agent_failed -eq $true)                         { $errFlags += 'updater_agent_failed' }
    if ($dd.idd_vga_disable_pending -eq $true)                      { $errFlags += 'idd_vga_disable_pending' }
    if ($dd.pvnic_prime_failed -eq $true)                           { $errFlags += 'pvnic_prime_failed' }
    if ($dd.vchan_prestop_failed -eq $true)                         { $errFlags += 'vchan_prestop_failed' }
    if ($dd.svc_serial_start_failed -eq $true)                      { $errFlags += 'svc_serial_start_failed' }
    if ($dd.svc_qrexec_start_failed -eq $true)                      { $errFlags += 'svc_qrexec_start_failed' }
    if ("$($dd.svc_msi_started)" -ne '')                            { $errFlags += 'svc_msi_started' }
    if ("$($dd.gui_quiesce_failed)" -ne '')                         { $errFlags += 'gui_quiesce_failed' }
    if ("$($dd.gui_runtime_survivors)" -ne '')                      { $errFlags += 'gui_runtime_survivors' }
    if ("$($dd.pv_xenvif)" -like 'failed*')                         { $errFlags += 'pv_xenvif' }
    if ("$($dd.pnp_settle)" -like 'unavailable*')                   { $errFlags += 'pnp_settle' }
    if ("$($dd.private_disk_gate)" -like 'WARN*')                   { $errFlags += 'private_disk_gate' }
    if ($dd.relocate_dir_disarmed -eq $true)                        { $errFlags += 'relocate_dir_disarmed' }
    if ($dd.app_hwaccel_failed -eq $true)                           { $errFlags += 'app_hwaccel_failed' }
    if ($dd.session_lock_failed -eq $true)                          { $errFlags += 'session_lock_failed' }
    if ("$($dd.rpc_overlay_failed)" -ne '' -and "$($dd.rpc_overlay_failed)" -ne 'False') { $errFlags += 'rpc_overlay_failed' }
    if ($errFlags.Count -gt 0) {
        Write-Log ("stage 2 ran to completion but recorded error-class flags: " + ($errFlags -join ', ') +
                   " - this RESULT is ok:false; the flags name what is broken") 'ERROR'
        $script:Result.ok = $false
        $script:Result.error = "completed with error-class flags: " + ($errFlags -join ', ')
    } else {
        $script:Result.ok = $true
    }
    # ---- STAGE2-OK-FOLD-END
    $script:Result.reboot_needed = $true
    # TERMINAL STATE: the -Auto resume task is retired here (and in Fail), not at stage-2 entry -
    # see the note at the top of this function.
    Clear-BootResume
    # The install cycle is over - the carried switches have done their job. Leaving the file would
    # silently re-apply them to any later re-run of this script on this guest.
    Remove-Item -LiteralPath $script:StageFlagFile -Force -EA SilentlyContinue
    Write-Log 'INSTALL COMPLETE - QWT installed. The PV drivers bind at the guest''s NEXT start.'

    # ONE guest power-down for the whole install, not two.
    #
    # Everything that needed testsigning ACTIVE has already happened in this boot - the MSI,
    # the PV driver packages, and the IDD activation, which waits for the IddCx device to bind
    # before it disables the emulated VGA. What the old final power-off bought was the PV disk and
    # network drivers taking over from their emulated counterparts, and that is exactly the
    # kind of thing a guest picks up on its next start anyway. Stock QWT hands a qube back the
    # same way.
    #
    # Why it matters beyond tidiness: qvm-create-windows-qube restarts the qube EXACTLY ONCE
    # after running the tools installer and then waits forever for os=Windows. A second guest
    # power-off leaves it waiting on a halted qube with nobody to start it - the provisioning
    # run hangs. With one power-off, an unpatched upstream works.
    #
    # -RebootAtEnd restores the old behaviour for a caller that wants the finished state
    # immediately - though on Qubes even that is a power-off, not an in-place reboot, so the
    # caller starts the qube once more (our own acceptance harness restarts on Halt and does
    # not need it).
    # PUT THE AGENT BACK IF NOTHING IS GOING TO REBOOT THIS GUEST.
    # The quiesce earlier in this stage was written on the premise that "stage 2 always ends in a
    # reboot". That is FALSE: Result.reboot_needed is a REPORT, and the actual restart happens only
    # under -RebootAtEnd. On the documented interactive path (install.cmd, or install.cmd /auto) the
    # stage exits 0 having killed the agent, stopped the watchdog AND disabled the emulated VGA
    # adapter - so the qube maps ZERO windows in dom0, with no agent to map them and no watchdog to
    # respawn one, until a human happens to reboot it. Found by the 2026-09-08 audit; it is a
    # regression introduced by the quiesce, not a pre-existing condition.
    # Restarting the watchdog here is safe: the display topology is already in its final state (the
    # IDD is active and the VGA adapter is disabled), which is exactly what the agent would come up
    # to after the reboot anyway.
    # ...AND NOT WHEN A REBOOT IS ALREADY PENDING. The guard above asks whether THIS stage will
    # reboot; it does not ask whether a reboot is NEEDED. When the caller is the one rebooting - the
    # matrix and quick-upgrade both are - the agent is started for the few seconds until it does.
    # MEASURED, campaign 20261018-021620 win11-upgrade: the new agent ran 06:35:31-06:35:48, the
    # guest rebooted at 06:36:11, and in those seventeen seconds it connected to dom0 and mapped
    # ZERO windows - by the time it was up, Winlogon's secure desktop was active and AddAllWindows
    # was suppressed. It initialised a broker, a UIA worker and a toast-hold section and exited on
    # WM_ENDSESSION. That is the same "start, a framebuffer grant, a broker launch and a stop within
    # seconds - pure churn at the most fragile moment" this file already refuses to let the MSI do.
    # It also puts a SECOND agent instance in that boot, which is what makes the acceptance metric
    # agent_instances_per_boot read 2 and the upgrade cell unpassable for any release.
    # Upgrade-time diagnostics do not depend on this: a notification with no route is queued by
    # NotifyDeferWrite and drained by the session bridge after the reboot (P1 NOTIFYLOSTINSESSIONGAP,
    # 8fe8828a), which survives the reboot where a 17-second agent cannot.
    # NO RESTART OF THE GUI AGENT, EVER (owner 2026-12-15: «"restarting" agent makes no sense: it loses dom0 connection
    # and vanishes from the screen forever» and «faking "recovery" paths around agent restart that never worked»). The
    # branch that restarted QubesGuiWatchdog when no reboot was pending, waited for a gui-agent.exe pid and wrote
    # gui_restored=true, is DELETED: the restarted agent never mapped a window. A quiesced agent stays down whether a
    # reboot is pending or not; the qube shows windows again at its next start.
    if ($script:GuiQuiesced -and -not ($Auto -and $RebootAtEnd)) {
        # SAY IT, because the guest really is windowless until somebody reboots. The branch below
        # shouts when the restore FAILS; a deliberate skip that leaves the same condition must not be
        # the one silent path. The caller is told twice - a log line and a RESULT detail it can grade
        # - so "no windows" is never a surprise it has to infer from an absence.
        # INTENDED AND ALREADY RECORDED WHERE IT COUNTS. This skip is what the owner asked for
        # ("ok lets not restart the gui agent when reboot is pending in upgrade"), so it is not an
        # error condition - and the caller is told in a field it can grade, one line below, which is
        # the part that must not be silent. Jev: noise=0.70 expected=0.27 defect=0.00. It fired 12
        # times in one campaign for 2 distinct wordings; a WARN per occurrence for intended
        # behaviour is the noise the gate is supposed to be free of.
        Write-Log ('gui-agent NOT restarted: a restarted agent maps no windows - this qube shows windows again ' +
                   'at its next start') 'INFO'
        # A human who ran this by hand can see neither the line above nor the RESULT - there is no display path
        # left to show them. RESTART-TO-FINISH-NOTIFY below tells that caller through dom0.
        $script:Result.detail.gui_restored = 'skipped: next start'
    }
    # A PASSED password that could not be armed is a failure of the install, not a WARN inside
    # detail: the caller asked for a guest that comes back by itself and would otherwise read ok=true
    # for one that stops at a sign-in screen. Placed after the agent restore above so the guest is
    # at least visible while the failure is reported.
    if ($script:AutologonArmFailed) { Fail $script:AutologonArmFailed }
    # ---- UPDATER-DEPLOY-VERDICT-BEGIN  (tools/tests/wu-deploy-loud-test.ps1 runs this region)
    # THE UPDATER DEPLOY'S FAILURE IS SAID WHERE IT IS SEEN (2026-10-04; the measurement is at UPDATER-DEPLOY). The last lines a
    # user reads before the RESULT and install.cmd's "Done." say it in plain words, and dom0 is told through the error route -
    # from HERE, the end of the stage, once (the deploy runs right after the QREXEC-RELEASE site, so on the interactive path
    # QrexecAgent is already running when it fails). The route is the existing one (qwt-notify-error.ps1: gate, redaction,
    # once per boot; notifhost --notify-file over qubes.Notifications, started and not waited for) and it rides qrexec: it
    # delivers only while QrexecAgent is running. On -Auto -RebootAtEnd the service is still held at this point (it starts only for
    # the gui-only advertise right before the power-off), so no notification can leave and none is attempted; the RESULT
    # (ok:false, updater_agent_failed) and this log carry it, and that is said here. Whether the agent is CONNECTED to dom0 by
    # the time the one-shot runs (it reaches RUNNING at the QREXEC-RELEASE site, before the deploy) is not measured offline;
    # the route logs its own outcome ('send', 'failed:transport', ...) on the line below.
    if ($script:UpdaterDeployFailure) {
        $udf = $script:UpdaterDeployFailure
        Write-Log "Windows Update agent was NOT installed: $($udf.cause)." 'ERROR'
        Write-Log "  What to do: $($udf.remedy)" 'ERROR'
        Write-Log '  Until then this qube keeps its previous updater (if it had one), and dom0 may show no updates while Windows Update lists some.' 'ERROR'
        $qa = Get-Service -Name 'QrexecAgent' -ErrorAction SilentlyContinue
        if ($qa -and "$($qa.Status)" -eq 'Running') {
            $notifyHelper = Join-Path $Root 'qwt-notify-error.ps1'
            $sent = 'unavailable:helper-absent'
            if (Test-Path -LiteralPath $notifyHelper) {
                try {
                    . $notifyHelper
                    $sent = Send-QwtError -Component 'installer' -Id 'updater-not-installed' -Severity ACTION `
                        -Header 'Windows Update agent not installed' `
                        -Next "dom0 may miss updates. $($udf.remedy)" `
                        -Tech (Format-QwtNotifyTechLine -Subject 'Install-QwtImproved.ps1' -Code $udf.code -Evidence 'C:\qwt-improved-install.log')
                } catch { $sent = "failed: $($_.Exception.Message)" }
            }
            Write-Log "  dom0 notification installer.updater-not-installed: $sent"
            if ("$sent" -ne 'send') { Write-Log "  dom0 was NOT notified ($sent) - the RESULT (ok:false, updater_agent_failed) and this log carry it" 'ERROR' }
        } else {
            Write-Log '  dom0 was NOT notified from this boot: QrexecAgent is not running (on -Auto -RebootAtEnd and in a qwt-ng create it is held until the power-off) - the RESULT (ok:false, updater_agent_failed) and this log carry it' 'ERROR'
        }
    }
    # ---- UPDATER-DEPLOY-VERDICT-END
    # Every executable is in place by now (the MSI, the updater agent), and nothing below writes one.
    Write-QwtStep 'finish'
    Repair-QwtAppExecAliases -Root $Root
    Install-QwtSystemWinget
    Initialize-QwtSigningLevelCache
    # The next boot is the first with a dom0-local RTC, so settle the convention for it HERE, where
    # qubesdb is finally readable (the pre-flight's attempt runs before the Qubes services exist).
    try { Set-GuestClockForNextBoot } catch { Write-Log "clock: settling the next boot's convention failed ($($_.Exception.Message))" 'WARN' }

    # ---- TZ-OVERRIDE-NOTIFY-BEGIN
    # SAY IT ALOUD IF WE REPLACED A ZONE THE GUEST WAS HOLDING, AND SAY IT AS AN ERROR. It cannot
    # happen on a normal install - our images ship at UTC - so reaching it means someone set a zone
    # on this qube and has thereby stepped into a configuration this release does not support: a
    # hardware clock holding dom0's local time carries no zone of its own, so a guest keeping a
    # different one computes a wrong UTC on every boot and no setting of ours corrects it. ACTION,
    # not INFO: the install continues and the clock is made right, but the user's intent cannot be
    # honoured and they have to know that rather than discover it later as a wrong clock.
    if ($script:TzOverridden) {
        $qa2 = Get-Service -Name 'QrexecAgent' -ErrorAction SilentlyContinue
        if ($qa2 -and "$($qa2.Status)" -eq 'Running') {
            $nh = Join-Path $Root 'qwt-notify-error.ps1'
            $sentTz = 'unavailable:helper-absent'
            if (Test-Path -LiteralPath $nh) {
                try {
                    . $nh
                    # TEMPLATED TEXT ONLY - no zone names here. The notify route refuses a value read
                    # from the system, and both zones were read from the system (tzutil and qubesdb).
                    $sentTz = Send-QwtError -Component 'installer' -Id 'timezone-overridden' -Severity ACTION `
                        -Header 'Time zone reset to match dom0' `
                        -Next 'Only the dom0 time zone is supported in this qube.' `
                        -Tech (Format-QwtNotifyTechLine -Subject 'Install-QwtImproved.ps1' -Code 'QWTTZOVERRIDE' -Evidence 'C:\qwt-improved-install.log')
                } catch { $sentTz = "failed: $($_.Exception.Message)" }
            }
            Write-Log "  dom0 notification installer.timezone-overridden: $sentTz"
            if ("$sentTz" -ne 'send') { Write-Log "  dom0 was NOT notified of the timezone override ($sentTz) - the RESULT (timezone_overridden) and this log carry it" 'ERROR' }
        } else {
            Write-Log '  dom0 was NOT notified of the timezone override from this boot: QrexecAgent is not running - the RESULT (timezone_overridden) and this log carry it' 'ERROR'
        }
    }
    # ---- TZ-OVERRIDE-NOTIFY-END

    # ---- RESTART-TO-FINISH-NOTIFY-BEGIN
    # A HUMAN WHO RAN THIS BY HAND IS TOLD THROUGH DOM0 THAT THE QUBE SHUTS DOWN, AND THEN IT POWERS OFF. The skip
    # above leaves the guest with no display path at all - the emulated adapter is disabled and no agent maps
    # windows - so nothing written in here reaches them, and the qube is of no use to them before its next start.
    # The notice says it is shutting down and to start it again; the power-off after this block follows whether or
    # not the notice went out, since the qube is of no use until that start either way. The skip itself stays, on
    # every path (owner: "ok lets not restart the gui agent when reboot is pending in upgrade").
    # ACTION, by the route's own definition: a human must act. Not under -Auto: there the caller restarts the qube.
    $powerOffForUser = $false
    if (-not $Auto -and "$($script:Result.detail.gui_restored)" -eq 'skipped: next start') {
        $powerOffForUser = $true
        $sentRs = 'unavailable:qrexec-not-running'
        $qa3 = Get-Service -Name 'QrexecAgent' -ErrorAction SilentlyContinue
        if ($qa3 -and "$($qa3.Status)" -eq 'Running') {
            $nh3 = Join-Path $Root 'qwt-notify-error.ps1'
            $sentRs = 'unavailable:helper-absent'
            if (Test-Path -LiteralPath $nh3) {
                try {
                    . $nh3
                    $sentRs = Send-QwtError -Component 'installer' -Id 'restart-to-finish' -Severity ACTION `
                        -Header 'Tools installed, qube shutting down' `
                        -Next 'Start it again once it has stopped.' `
                        -Tech (Format-QwtNotifyTechLine -Subject 'Install-QwtImproved.ps1' -Evidence 'C:\qwt-improved-install.log')
                } catch { $sentRs = "failed: $($_.Exception.Message)" }
            }
        }
        Write-Log "  dom0 notification installer.restart-to-finish: $sentRs"
        if ("$sentRs" -ne 'send') { Write-Log "  dom0 was NOT told that this qube shuts down and must be started again ($sentRs) - only this log says so" 'ERROR' }
    }
    # ---- RESTART-TO-FINISH-NOTIFY-END

    if ($powerOffForUser) {
        Write-Log 'powering off in 2 s: this run was started by hand and the guest shows nothing until its next start'
        Emit-ResultThenPowerOff 0
    }
    if ($Auto -and $RebootAtEnd) {
        Start-QrexecAgentForGuiOnlyAdvertise
        Write-Log 'powering off in 2 s (-RebootAtEnd); start the qube again for the finished, PV-bound state'
        Emit-ResultThenPowerOff 0
    }
    if (Test-QwtNgCreateInFlight) {
        # docs/ADR-boot.md 2 rule 5a: gui=1 / gui-emulated=0 and no qrexec, then Emit-Result reports on the answer stick
        # and powers off. qrexec answers from the qube's next start.
        Start-QrexecAgentForGuiOnlyAdvertise
        Write-Log 'qwt-ng create: reporting on the answer stick and powering off; qrexec answers from the next start'
        Emit-Result 0
    }
    Write-Log 'No reboot from here. qrexec answers in this boot (QrexecAgent started after the device work); PV drivers and their'
    Write-Log 'emulated-device handover complete the next time the qube starts.'
    Emit-Result 0
}

function Initialize-QwtSigningLevelCache {
    # EVERY INSTALLED EXECUTABLE CARRIES ITS CACHED SIGNING LEVEL BEFORE THIS BOOT ENDS. With Defender on, Windows
    # verifies an image's signature on its first start in a boot unless the file itself carries the cached level
    # ($KERNEL.PURGE.ESBCACHE, purged when the file changes). An AppVM boots its template's root and discards what it
    # writes, so an executable no template boot ever started is verified again on its first start in EVERY AppVM boot
    # (findings/issues.md DEFENDERFIRSTSTARTEVERYBOOT). SetCachedSigningLevel with VALIDATE_ONLY computes and stores the
    # level without running the file. A file left uncached costs only its own first starts, so nothing here fails the
    # install; each call is bounded, and the first one that does not return stops the pass.
    $root = Split-Path -Parent (Get-QwtBinDir)
    $files = @(); $cached = 0; $notCached = @()
    try {
        if (-not ('QwtSigningLevelCache' -as [type])) {
            Add-Type @'
using System; using System.IO; using System.Runtime.InteropServices; using System.Threading;
public static class QwtSigningLevelCache {
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool SetCachedSigningLevel(IntPtr[] sourceFiles, uint sourceFileCount, uint flags, IntPtr targetFile);
    const uint SIGNING_LEVEL_FILE_CACHE_FLAG_VALIDATE_ONLY = 0x4;
    // 0 = cached; -1 = still inside the call after timeoutMs (the worker is abandoned); otherwise the Win32 error, or
    // the HRESULT of the exception that opening the file raised.
    public static int Cache(string path, int timeoutMs) {
        int rc = -1;
        Thread t = new Thread(() => {
            try {
                using (FileStream fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read | FileShare.Delete)) {
                    IntPtr h = fs.SafeFileHandle.DangerousGetHandle();
                    rc = SetCachedSigningLevel(new IntPtr[] { h }, 1, SIGNING_LEVEL_FILE_CACHE_FLAG_VALIDATE_ONLY, h) ? 0 : Marshal.GetLastWin32Error();
                }
            } catch (Exception e) { rc = Marshal.GetHRForException(e); }
        });
        t.IsBackground = true;
        t.Start();
        return t.Join(timeoutMs) ? rc : -1;
    }
}
'@
        }
        $files = @(Get-ChildItem -LiteralPath $root -Recurse -File -Filter '*.exe' -ErrorAction SilentlyContinue | Where-Object { $_.Extension -ieq '.exe' })
        foreach ($f in $files) {
            $rc = [QwtSigningLevelCache]::Cache($f.FullName, 15000)
            if ($rc -eq 0) { $cached++; continue }
            if ($rc -eq -1) {
                $notCached += "$($f.Name):no-answer-in-15s"
                Write-Log "signing level: caching $($f.FullName) did not return in 15 s - the files after it are left uncached" 'WARN'
                break
            }
            $notCached += ('{0}:0x{1:x}' -f $f.Name, $rc)
        }
    } catch { $notCached += "error:$($_.Exception.Message)" }
    $summary = "cached $cached of $($files.Count)" + $(if ($notCached.Count) { "; not cached: $($notCached -join ', ')" } else { '' })
    Write-Log "signing level: $summary under $root"
    $script:Result.detail.signing_level_cache = $summary
}

function Set-GuestClockForNextBoot {
    # SET THE ZONE HERE; DO NOT PREDICT THE RTC CONVENTION. dom0 gives a Windows qube the
    # `timezone=localtime` feature only after the guest reports os=Windows+qrexec, and that changes
    # what the emulated RTC holds at the next domain creation. An earlier version of this function
    # used that to PREDICT the next boot and wrote RealTimeIsUniversal=0 for it.
    #
    # THE PREDICTION WAS WRONG, AND WRONG IN THE DANGEROUS DIRECTION. Measured on run 11's clean
    # cell: `SETTIME clock set to 2026-10-15T09:24:50Z (was -10821.2 s out, now 0 s)` - the guest
    # booted THREE HOURS BEHIND, twice. Behind is the direction that makes a freshly minted driver
    # catalog "not yet valid" and hangs drvinst for twenty-five minutes (0x800B0101, measured
    # 2026-09-25). The cause: a subject can be CREATED with the `timezone` feature unset - the
    # acceptance harness does exactly that - so the boot after this install still has a true-UTC RTC,
    # and reading it as local subtracts the guest's offset. The prediction assumed a feature that
    # had not been applied.
    #
    # SO THE CONVENTION IS NEVER WRITTEN FROM A GUESS. It is written by the per-boot task in
    # guest\sync-clock-from-dom0.ps1 (CLOCKCONV), which MEASURES what the RTC actually holds against
    # dom0's own time and sets the value accordingly - converging within one boot and never claiming
    # to know what the next domain creation will present.
    #
    # The ZONE is a different matter and is set here unconditionally: it is correct for any
    # convention, it is what makes the guest display the user's own wall clock, and the pre-flight
    # cannot do it because qubesdb is not up that early (measured: "qubesdb is not readable yet").
    Write-Log 'clock: setting the guest timezone from dom0 (the pre-flight runs before qubesdb exists)'
    $zoneSet = $false
    try { $zoneSet = [bool](Set-GuestTimeZoneFromHost) } catch {
        Write-Log "  clock: the late timezone attempt failed ($($_.Exception.Message))" 'WARN'
    }
    if ($zoneSet) {
        Write-Log '  clock: zone matched to dom0; the per-boot task measures the RTC convention and sets RealTimeIsUniversal from what it finds'
    } else {
        Write-Log '  clock: the guest timezone was not changed - the per-boot task still measures the convention and corrects the clock' 'WARN'
    }
}

# ---- CLOCK SANITY, CHECKED BEFORE ANY DRIVER IS TOUCHED -----------------------------
# A driver package is validated against the SYSTEM CLOCK. If the guest's idea of UTC is
# behind the signing certificate's NotBefore, the catalog is "not yet valid", the driver
# store refuses it, and - measured 2026-09-25 on a German 25H2 guest - drvinst then sits
# at 0.125 s of CPU for twenty-five minutes until something outside gives up. The log said
# only "installing xenvif"; the real answer was in setupapi.dev.log as
# "Catalog = xenvif.cat, Error = 0x800B0101".
#
# WHY THE GUEST CLOCK IS WRONG. Windows with RealTimeIsUniversal unset - which is every image
# here - reads the hardware clock AS LOCAL TIME, so guest_UTC = RTC_content - guest_TZ_offset.
# What the RTC holds is decided by the qube's `timezone` feature, and the two branches have
# OPPOSITE SIGNS. Both measured on this rig, 2026-09-25, on clones of one golden:
#   timezone=localtime -> RTC holds DOM0 LOCAL -> guest_UTC - real_UTC = dom0_off - guest_off
#                         (dom0 +3, guest +2: the guest reads 1 h AHEAD)
#   timezone UNSET     -> RTC holds TRUE UTC   -> guest_UTC - real_UTC = -guest_off
#                         (guest +2: the guest reads 2 h BEHIND)  <-- the failing case
# Only the second branch can put a guest behind real UTC, and only a guest behind real UTC can
# see a certificate as not-yet-valid. The certificates are minted on the CI runner at true UTC;
# the guest plays no part in them.
#
# AN EARLIER VERSION OF THIS COMMENT gave the second branch as the whole story ("Xen presents the
# RTC as UTC while Windows reads it as local"). That is one branch of two, and stating it as
# universal was wrong: a guest with timezone=localtime is AHEAD and cannot trip this at all.
# It stayed invisible for six weeks because our test images pin TimeZone=UTC, where guest_off is
# 0 and the error is dom0_off or zero - never a guest behind its own certificates.
#
# This REFUSES and REPORTS rather than adjusting the machine's clock. Silently rewriting a
# user's system time to make our install proceed is not ours to do, and this project's rule
# is that a broken component is reported loudly, not quietly worked around.
function Test-SigningClockSane {
    param([string]$CerPath, [string]$What)
    if (-not (Test-Path -LiteralPath $CerPath)) { return $true }   # absence is handled elsewhere
    try {
        $c = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2 $CerPath
    } catch {
        Write-Log "  clock check: cannot read $What signer ($($_.Exception.Message)) - not blocking on it" 'WARN'
        return $true
    }
    $nowUtc = [DateTime]::UtcNow
    $nbUtc  = $c.NotBefore.ToUniversalTime()
    $naUtc  = $c.NotAfter.ToUniversalTime()
    if ($nowUtc -lt $nbUtc) {
        $skew = [int]($nbUtc - $nowUtc).TotalMinutes
        Write-Log "REFUSING to install $What - THIS GUEST'S CLOCK IS BEHIND." 'ERROR'
        Write-Log "  guest UTC now      : $($nowUtc.ToString('o'))" 'ERROR'
        Write-Log "  signer valid from  : $($nbUtc.ToString('o'))  ($skew min in this guest's future)" 'ERROR'
        Write-Log "  Windows validates driver catalogs against the system clock, so the package" 'ERROR'
        Write-Log "  would be rejected as not-yet-valid (0x800B0101) and the driver install would" 'ERROR'
        Write-Log "  hang rather than fail. Refusing instead of hanging." 'ERROR'
        Write-Log "  FIX, from dom0:  qvm-sync-clock   (or set the guest clock to real UTC)" 'ERROR'
        Write-Log "  Cause: RealTimeIsUniversal is unset, so Windows reads the hardware clock as LOCAL" 'ERROR'
        Write-Log "  time; if that clock holds true UTC (a Qubes qube with no 'timezone' feature) the" 'ERROR'
        Write-Log "  guest's UTC lands behind real UTC by its own timezone offset. On Qubes check:" 'ERROR'
        Write-Log "  qvm-features <vm> timezone    (the goldens here carry 'localtime')" 'ERROR'
        return $false
    }
    if ($nowUtc -gt $naUtc) {
        Write-Log "REFUSING to install $What - its signing certificate EXPIRED at $($naUtc.ToString('o'))" 'ERROR'
        Write-Log "  guest UTC now: $($nowUtc.ToString('o')). Either the package is stale or this" 'ERROR'
        Write-Log "  guest's clock is ahead of real time. Refusing instead of hanging." 'ERROR'
        return $false
    }
    return $true
}

function Set-GuestTimeZoneFromHost {
    # THE ZONE IS THE ONLY THING THIS PRODUCT SETS ABOUT THE CLOCK, and that is the design.
    # The qube presents DOM0 LOCAL time on its hardware clock (its `timezone=localtime` feature,
    # set at create time and by dom0 for any Windows qube), and Windows reads a hardware clock as
    # local time by default - so the guest lands on the right wall clock AND the right UTC provided
    # its zone is dom0's. That is the whole arithmetic: one setting, no convention to declare, and
    # nothing to converge. A guest left on some other zone shows the user a clock that is not theirs
    # and computes a UTC wrong by the difference. dom0 publishes its own zone in qubesdb as an IANA name
    # (/qubes-timezone, e.g. "Europe/Sofia"), so the guest can match it instead of guessing.
    #
    # WHY NOT JUST LEAVE IT: our own rig pinned every image to UTC, where a zone offset is zero -
    # and set-time.ps1 records that that is exactly why a zone-offset bug "was never seen here".
    # A guest whose zone is wrong computes a wrong UTC the moment anything reads a local timestamp.
    #
    # tzutil takes WINDOWS zone ids, not IANA ones, and .NET Framework on the guest has no
    # IANA conversion (TryConvertIanaIdToWindowsId is .NET 6+). So the common zones are mapped
    # here and anything else is REPORTED rather than guessed at - a wrong zone is worse than a
    # zone we admit we could not map.
    # THE READER IS CALLED Read-QwtQubesDbValue. This said `Get-QubesDbValue`, which is not defined
    # anywhere in this installer - the name belongs to guest/qubesdb-read.ps1, which is NOT loaded
    # here and is named only in a comment a hundred lines up. So the call threw
    # CommandNotFoundException, the bare `catch { }` swallowed it, $iana stayed $null, and the guest
    # was told dom0 had published nothing. MEASURED on a live guest 2026-10-15: dom0 publishes
    # /qubes-timezone = 'Europe/Sofia', which this maps to 'FLE Standard Time' two lines below. The
    # zone was never set, and the message blamed dom0 for it on every install since.
    #
    # AND THE TWO CASES ARE NOW TOLD APART. $null from the reader means "unreadable" - no daemon, no
    # pipe, dom0 not connected yet, OR key absent - so an install that runs before our own qubesdb
    # service is up looks exactly like a dom0 that published nothing. /name is always present when
    # the daemon is connected, so it answers which happened. A WARN that names the wrong party is
    # worse than no WARN: this one hid a real defect for the life of the feature.
    $iana = $null
    try { $iana = Read-QwtQubesDbValue '/qubes-timezone' } catch {
        Write-Log "  clock: reading /qubes-timezone FAILED ($($_.Exception.Message)) - the guest timezone is left alone" 'WARN'
        return $false
    }
    if ([string]::IsNullOrWhiteSpace($iana)) {
        $probe = $null
        try { $probe = Read-QwtQubesDbValue '/name' } catch { }
        if ([string]::IsNullOrWhiteSpace($probe)) {
            # A DEFERRAL THIS CODE THEN PERFORMS, not a failure: qubesdb is not up this early in
            # setup, so the installer declines to guess a timezone and the per-boot clock task sets
            # it. Jev over this site: expected=0.54 noise=0.37 defect=0.01.
            Write-Log '  clock: qubesdb is not readable yet (/name empty too) - the guest timezone is left alone, and the per-boot clock task sets it' 'INFO'
        } else {
            Write-Log '  clock: dom0 publishes no /qubes-timezone - leaving the guest timezone alone' 'WARN'
        }
        return $false
    }
    $map = @{
        'UTC'='UTC'; 'Etc/UTC'='UTC'; 'Etc/GMT'='UTC'
        'Europe/London'='GMT Standard Time'; 'Europe/Dublin'='GMT Standard Time'; 'Europe/Lisbon'='GMT Standard Time'
        'Europe/Berlin'='W. Europe Standard Time'; 'Europe/Amsterdam'='W. Europe Standard Time'
        'Europe/Vienna'='W. Europe Standard Time'; 'Europe/Zurich'='W. Europe Standard Time'
        'Europe/Rome'='W. Europe Standard Time'; 'Europe/Stockholm'='W. Europe Standard Time'
        'Europe/Oslo'='W. Europe Standard Time'
        'Europe/Paris'='Romance Standard Time'; 'Europe/Madrid'='Romance Standard Time'
        'Europe/Brussels'='Romance Standard Time'; 'Europe/Copenhagen'='Romance Standard Time'
        'Europe/Warsaw'='Central European Standard Time'
        'Europe/Prague'='Central Europe Standard Time'; 'Europe/Budapest'='Central Europe Standard Time'
        'Europe/Sofia'='FLE Standard Time'; 'Europe/Kiev'='FLE Standard Time'; 'Europe/Kyiv'='FLE Standard Time'
        'Europe/Helsinki'='FLE Standard Time'; 'Europe/Riga'='FLE Standard Time'
        'Europe/Tallinn'='FLE Standard Time'; 'Europe/Vilnius'='FLE Standard Time'
        'Europe/Athens'='GTB Standard Time'; 'Europe/Bucharest'='GTB Standard Time'
        'Europe/Chisinau'='E. Europe Standard Time'; 'Europe/Minsk'='Belarus Standard Time'
        'Europe/Moscow'='Russian Standard Time'; 'Europe/Istanbul'='Turkey Standard Time'
        'America/New_York'='Eastern Standard Time'; 'America/Toronto'='Eastern Standard Time'
        'America/Chicago'='Central Standard Time'; 'America/Denver'='Mountain Standard Time'
        'America/Phoenix'='US Mountain Standard Time'
        'America/Los_Angeles'='Pacific Standard Time'; 'America/Vancouver'='Pacific Standard Time'
        'America/Anchorage'='Alaskan Standard Time'; 'Pacific/Honolulu'='Hawaiian Standard Time'
        'America/Sao_Paulo'='E. South America Standard Time'; 'America/Mexico_City'='Central Standard Time (Mexico)'
        'Asia/Tokyo'='Tokyo Standard Time'; 'Asia/Shanghai'='China Standard Time'
        'Asia/Hong_Kong'='China Standard Time'; 'Asia/Singapore'='Singapore Standard Time'
        'Asia/Seoul'='Korea Standard Time'; 'Asia/Kolkata'='India Standard Time'
        'Asia/Calcutta'='India Standard Time'; 'Asia/Dubai'='Arabian Standard Time'
        'Asia/Jerusalem'='Israel Standard Time'
        'Australia/Sydney'='AUS Eastern Standard Time'; 'Australia/Melbourne'='AUS Eastern Standard Time'
        'Australia/Perth'='W. Australia Standard Time'; 'Pacific/Auckland'='New Zealand Standard Time'
        'Africa/Cairo'='Egypt Standard Time'; 'Africa/Johannesburg'='South Africa Standard Time'
        'Africa/Lagos'='W. Central Africa Standard Time'; 'Africa/Nairobi'='E. Africa Standard Time'
    }
    $want = $map[$iana]
    if (-not $want) {
        # THE CONSEQUENCE IS NAMED, because this message used to deny there was one. It said "its UTC
        # is still correct: the RTC is read as UTC", which was true only while we FORCED
        # RealTimeIsUniversal=1. The RTC is now read as LOCAL time, which is correct only when this
        # guest's zone matches dom0's - so an unmapped zone leaves the guest's idea of UTC wrong by
        # the difference between the two, and the per-boot puller corrects it on every boot instead
        # of converging. Worse, if the guest's zone offset happens to be ZERO the two conventions
        # become the same arithmetic and the per-boot derivation cannot decide at all. A wrong zone
        # is still worse than an admitted gap, so this reports rather than guessing.
        Write-Log ("  clock: dom0's zone '$iana' is not in this installer's IANA->Windows map - leaving " +
                   "the guest timezone alone. CONSEQUENCE: this guest reads its hardware clock as local " +
                   "time (the Windows default), which is only correct when its zone matches dom0's, so " +
                   "its UTC will be out by the difference and the per-boot clock task will correct it on " +
                   "every boot rather than converging. FIX: add '$iana' to the map, or set the guest's " +
                   "timezone to dom0's by hand.") 'WARN'
        return $false
    }
    $cur = (& tzutil /g 2>&1 | Select-Object -First 1)
    if ("$cur".Trim() -eq $want) { Write-Log "  clock: timezone already '$want' (dom0: $iana)"; return $true }
    # DOM0'S ZONE IS PROPAGATED, EVEN OVER ONE THE GUEST ALREADY HELD - and the log says so.
    #
    # THIS USED TO SKIP a guest whose zone was neither UTC nor empty, on the reasoning that "a zone
    # the user chose is not ours to overwrite", and a Jev call scored overwriting it 0.81 as the one
    # thing this step makes worse. That answered a question which ASSUMED the guest could legitimately
    # hold a zone of its own. It cannot, under the clock this qube actually has: a `timezone=localtime`
    # qube's hardware clock holds DOM0's local time and carries no zone label, so
    # guest_UTC - real_UTC = dom0_offset - guest_offset. A guest on any other zone has a WRONG notion
    # of UTC on every boot, permanently, and no RealTimeIsUniversal value corrects it. Preserving that
    # zone preserves a broken clock while LOOKING like respect for a preference the system cannot
    # honour. Re-scored under the correct premise: propagate, 0.78; and say what was replaced, 0.97.
    #
    # A guest holding its own zone needs a UTC hardware clock, which is a SEPARATE FEATURE and not
    # this release (owner: "for now, lets assume clock is localtime"). See docs/ADR-clock.md.
    if ("$cur".Trim() -notin @('UTC', '')) {
        # RECORDED FOR THE USER, NOT ONLY THE LOG. This should not happen on a normal install - our
        # images ship at UTC - so reaching it means something set a zone on this guest, most likely
        # the user. Replacing it silently would be the system overruling a deliberate choice without
        # saying so. The RESULT carries the detail for dom0; stage 2 raises a dom0 notification, whose
        # text is TEMPLATED because the notify route refuses values read from the system
        # (docs/DESIGN-error-notify.md 8) - the zone names live here, in the log, and in the RESULT.
        $script:TzOverridden = $true
        $script:Result.detail.timezone_overridden = "'$cur' -> '$want' (dom0 $iana)"
        Write-Log ("  clock: replacing this guest's timezone '$cur' with '$want' to match dom0's $iana. " +
                   "This qube's hardware clock holds dom0's LOCAL time, which carries no zone label, so a " +
                   "guest on any other zone computes a UTC that is wrong by the difference on every boot - " +
                   "the zone is propagated here, not chosen. A guest that needs its own zone requires a UTC " +
                   "hardware clock, which this release does not support.") 'WARN'
    }
    & tzutil /s "$want" 2>&1 | Out-Null
    $back = (& tzutil /g 2>&1 | Select-Object -First 1)
    if ("$back".Trim() -eq $want) {
        Write-Log "  clock: timezone set to '$want' to match dom0's $iana (was '$cur')"
        return $true
    }
    Write-Log "  clock: could not set the timezone to '$want' (reads back '$back') - the guest will display the wrong wall-clock time" 'WARN'
    return $false
}

function Assert-PayloadClockSane {
    # THE WHOLE-PAYLOAD CLOCK GATE. Every driver this package installs is validated against the
    # guest's system clock, so ONE skewed clock poisons ALL of them - not just the one site the
    # skew was first measured on.
    #
    # WHY THIS IS NOT PER-DRIVER (audit, 2026-09-25). The first version of this gate guarded
    # exactly one pnputil call (xenvif), because that is where the German 25H2 guest was seen to
    # hang. Auditing the change rather than deploying it found THREE more sites that would hang
    # identically: xencons, the IddCx driver, and - the one no per-driver gate could ever have
    # covered - msiexec's own ADDLOCAL InstallDriverPackages, which installs the PV drivers from
    # inside the MSI. Jev graded the per-driver fix fix_sufficient 0.26 and told me to audit
    # before deploying; this function is that audit's result.
    #
    # It refuses TERMINALLY and EARLY. A refusal here happens before the installer has trusted a
    # throwaway CI certificate as a machine root CA, enabled testsigning, armed autologon or
    # rebooted - the same reasoning Assert-Stage1Preflight already documents for its other
    # refusals. Refusing late leaves a permanently altered guest for an install that was never
    # going to run.
    param([Parameter(Mandatory)][string]$Root, [string]$Why = '')

    $offenders = @()
    foreach ($d in @('certs', 'pv-drivers', 'idd-driver')) {
        $dir = Join-Path $Root $d
        foreach ($c in @(Get-ChildItem -LiteralPath $dir -Filter *.cer -ErrorAction SilentlyContinue)) {
            if (-not (Test-SigningClockSane $c.FullName "$d\$($c.Name)")) { $offenders += "$d\$($c.Name)" }
        }
    }
    if ($offenders.Count -gt 0) {
        $script:Result.detail.clock_skew_refusal = $true
        $script:Result.detail.clock_skew_certs = ($offenders -join ',')
        $script:Result.detail.guest_utc_at_refusal = ([DateTime]::UtcNow).ToString('o')
    }
    return $offenders
}

function Import-PayloadCerts {
    # Trust EVERY publisher whose driver this payload will install, BEFORE anything installs one.
    #
    # ROOT CAUSE, measured 2026-08-29 on win10-u10 (FINDINGS: "the WIN10 install hangs on a
    # Windows Security driver-trust dialog"). The old code imported only certs\*.cer here, and
    # imported pv-drivers\xenvif-signer.cer LATER, after msiexec. But msiexec's own ADDLOCAL
    # installs the PV drivers, and they are signed by that same throwaway CI certificate. So at
    # InstallDriverPackages time the publisher was NOT trusted, Windows raised a modal
    # "Windows Security" prompt (class #32770, rundll32) 1.5 s into the custom action, and with
    # nobody there to click it the install hung for 27.9 minutes until the guest was shut down.
    # The code already knew the rule - "Trust the signer FIRST: an untrusted publisher fails the
    # driver-store add with 0xE0000247" - but applied it only to its own pnputil step.
    #
    # Note the certs share a common name ("QubesIDD Test Signing") but differ by THUMBPRINT
    # between builds, because CI test-signs with a throwaway key. Matching by name is therefore
    # useless; every .cer the payload ships must be imported.
    param([Parameter(Mandatory)][string]$Root, [string]$Why = '')

    # The clock gate runs HERE too, not only in the stage-1 preflight: this function is called in
    # BOTH stages, and stage 2 runs on a later boot - a guest whose clock was sane at preflight can
    # be skewed by the time msiexec installs the PV drivers out of the MSI.
    $skewed = Assert-PayloadClockSane -Root $Root -Why $Why
    if ($skewed.Count -gt 0) {
        Fail ("REFUSING to install: this guest's clock cannot validate the payload's driver " +
              "catalogs ($($skewed -join ', ')). Windows would reject them as not-yet-valid " +
              '(0x800B0101) and the driver install would HANG rather than fail. ' +
              'FIX, from dom0:  qvm-sync-clock   then re-run this installer. ' +
              'See the per-certificate detail above.')
    }

    $dirs = @((Join-Path $Root 'certs'), (Join-Path $Root 'pv-drivers'))
    $certs = @()
    foreach ($d in $dirs) {
        $certs += @(Get-ChildItem -LiteralPath $d -Filter *.cer -ErrorAction SilentlyContinue)
    }
    if ($certs.Count -lt 2) {
        Fail "expected the QWT signing certs under $Root (certs\ + pv-drivers\), found $($certs.Count)"
    }
    foreach ($c in $certs) {
        foreach ($store in 'Root', 'TrustedPublisher') {
            & certutil.exe -addstore -f $store $c.FullName | Out-Null
            # CHECKED, in both stages. Stage 2's old import discarded the result and logged
            # nothing, so a failed import was invisible - and stage 2 is the path this bug was
            # found on. An untrusted publisher does not fail loudly; it waits for a human.
            if ($LASTEXITCODE -ne 0) { Fail "certutil -addstore $store failed for $($c.Name)" }
        }
    }
    Write-Log ("trusted $($certs.Count) payload certs (Root + TrustedPublisher)" +
               $(if ($Why) { " [$Why]" } else { '' }))
    $script:Result.detail.certs_installed = $certs.Count
    return $certs.Count
}

function Disable-QwtDefender {
    # /nodefender. Nothing to do without the switch. A guest whose Defender service is absent or not
    # running (tiny11sc ships it disabled) is recorded and left alone. Otherwise: refuse under Tamper
    # Protection (Windows ignores every change below while reporting success), else write the policy
    # and the preference, disable Defender's scheduled tasks, and VERIFY real-time protection is off.
    if (-not $DisableDefender) { return }
    Write-QwtStep 'defender'
    $svc = Get-Service -Name 'WinDefend' -ErrorAction SilentlyContinue
    if (-not $svc -or $svc.Status -ne 'Running') {
        $why = if (-not $svc) { 'not installed' } else { "service $($svc.Status), start type $($svc.StartType)" }
        Write-Log "/nodefender: Microsoft Defender is not running on this guest ($why) - nothing to switch off"
        $script:Result.detail.defender = "not-running ($why)"
        return
    }
    $st = $null
    try { $st = Get-MpComputerStatus -ErrorAction Stop }
    catch { Fail ("/nodefender: cannot read Defender's state ($($_.Exception.Message)), so switching it off could not be verified. " +
                  'Not continuing. Run without /nodefender, or fix Windows Security and run again.') }
    if ($st.IsTamperProtected) {
        $script:Result.detail.defender = 'refused: tamper protection on'
        Fail ('/nodefender: Tamper Protection is ON, and while it is on Windows silently ignores any program that switches ' +
              'Defender off. Nothing has been changed. Open Windows Security > Virus & threat protection > Manage settings, ' +
              'switch "Tamper Protection" off, then run the installer again with /nodefender. (Or run without /nodefender to keep Defender.)')
    }
    $policy = [ordered]@{
        'SOFTWARE\Policies\Microsoft\Windows Defender\Real-Time Protection' = @('DisableRealtimeMonitoring', 'DisableBehaviorMonitoring',
                                                                               'DisableOnAccessProtection', 'DisableScanOnRealtimeEnable', 'DisableIOAVProtection')
        'SOFTWARE\Policies\Microsoft\Windows Defender Security Center\Notifications' = @('DisableNotifications')
    }
    $hklm = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
    foreach ($k in $policy.Keys) {
        $key = $hklm.CreateSubKey($k)
        try { foreach ($v in $policy[$k]) { $key.SetValue($v, 1, [Microsoft.Win32.RegistryValueKind]::DWord) } } finally { $key.Close() }
    }
    # CLOUD REPORTING AND SAMPLE UPLOAD OFF TOO (owner 2026-12-13 «apply privacy fixes»). With real-time protection off,
    # Defender still joins MAPS and sends "safe samples" by default - a capture on a /nodefender-class guest showed
    # MpDefenderCoreService holding a :443 connection with DiagTrack off. SpynetReporting 0 = no MAPS, SubmitSamplesConsent
    # 2 = never send (Learn, Policy CSP Defender, Pro: yes). Only on this path: with Defender kept they would switch off
    # block at first sight, which is the user's protection.
    $spynet = $hklm.CreateSubKey('SOFTWARE\Policies\Microsoft\Windows Defender\Spynet')
    try {
        $spynet.SetValue('SpynetReporting', 0, [Microsoft.Win32.RegistryValueKind]::DWord)
        $spynet.SetValue('SubmitSamplesConsent', 2, [Microsoft.Win32.RegistryValueKind]::DWord)
        $cloudBack = "SpynetReporting=$($spynet.GetValue('SpynetReporting')) SubmitSamplesConsent=$($spynet.GetValue('SubmitSamplesConsent'))"
    } finally { $spynet.Close() }
    if ($cloudBack -ne 'SpynetReporting=0 SubmitSamplesConsent=2') {
        Fail "/nodefender: Defender's cloud reporting policy reads back '$cloudBack', wanted SpynetReporting=0 SubmitSamplesConsent=2. Not continuing."
    }
    try {
        Set-MpPreference -DisableRealtimeMonitoring $true -DisableBehaviorMonitoring $true -DisableIOAVProtection $true `
                         -DisableScriptScanning $true -MAPSReporting Disabled -SubmitSamplesConsent NeverSend -ErrorAction Stop
    } catch { Write-Log "/nodefender: Set-MpPreference refused ($($_.Exception.Message)) - the policy keys above still apply; verifying" 'WARN' }
    $tasks = @()
    try { $tasks = @(Get-ScheduledTask -TaskPath '\Microsoft\Windows\Windows Defender\' -ErrorAction Stop) } catch { }
    foreach ($t in $tasks) {
        try { [void](Disable-ScheduledTask -TaskPath $t.TaskPath -TaskName $t.TaskName -ErrorAction Stop) }
        catch { Write-Log "/nodefender: could not disable task $($t.TaskPath)$($t.TaskName): $($_.Exception.Message)" 'WARN' }
    }
    # Defender applies the change asynchronously: read the effect for up to 30 s. Three exits, each named.
    $deadline = (Get-Date).AddSeconds(30)
    do {
        Start-Sleep -Seconds 2
        try { $st = Get-MpComputerStatus -ErrorAction Stop } catch { $st = $null }
    } while ($st -and $st.RealTimeProtectionEnabled -and (Get-Date) -lt $deadline)
    if (-not $st) {
        Fail '/nodefender: Defender''s state could not be read back after the change, so it is not verified off. Not continuing.'
    }
    if ($st.RealTimeProtectionEnabled) {
        $script:Result.detail.defender = 'still-on'
        Fail ("/nodefender: real-time protection is still ON 30 s after it was switched off (tamper protected: $($st.IsTamperProtected)). " +
              'Windows refused the change; Qubes Windows Tools has not been installed yet. Switch it off in Windows Security and run again.')
    }
    $script:Result.detail.defender = "off-verified (scheduled tasks disabled: $($tasks.Count); cloud: $cloudBack)"
    Write-Log "/nodefender: real-time protection is OFF (read back), policy written, $($tasks.Count) Defender scheduled task(s) disabled, cloud reporting and sample upload off ($cloudBack)"
}

function Invoke-QwtAsSystem {
    # Run $Script once as SYSTEM and return the lines it printed. For the one API here that answers only SYSTEM: the MDM
    # WMI bridge ("For all device settings, the WMI Bridge client must be executed as SYSTEM", Learn, "Using PowerShell
    # scripting with the WMI Bridge Provider"). Stage 2 is SYSTEM under -Auto (the resume task) and the signed-in
    # administrator when run by hand or from the setup window, so the latter goes through a one-shot task, registered by
    # the SYSTEM SID as packaging/dom0/guest/office-install.ps1 does. The script travels in the task's encoded command, not
    # a file a user could replace before SYSTEM runs it; its output comes back through a file with an unguessable name.
    # A script that throws prints 'ERROR <message>' as its last line.
    param([Parameter(Mandatory)][string]$Script, [Parameter(Mandatory)][string]$What)
    $wrapped = "try { & { $Script } 2>&1 | ForEach-Object { `"`$_`" } } catch { `"ERROR `$(`$_.Exception.Message)`" }"
    if ([Security.Principal.WindowsIdentity]::GetCurrent().User.Value -eq 'S-1-5-18') {
        return @(& ([scriptblock]::Create($wrapped)))
    }
    $id = [guid]::NewGuid().ToString('N')
    $out = Join-Path $env:SystemRoot "Temp\qwt-system-$id.txt"
    $task = "QubesToolsSystemOnce-$id"
    $cmd = "`$r = @($wrapped); Set-Content -LiteralPath '$out' -Value `$r -Encoding UTF8"
    $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($cmd))
    $pr = New-ScheduledTaskPrincipal -UserId 'S-1-5-18' -LogonType ServiceAccount -RunLevel Highest
    $act = New-ScheduledTaskAction -Execute (Join-Path $PSHOME 'powershell.exe') -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand $enc"
    Register-ScheduledTask -TaskName $task -Action $act -Principal $pr -Force -ErrorAction Stop | Out-Null
    try {
        Start-ScheduledTask -TaskName $task -ErrorAction Stop
        # Done when the task has run and is no longer running: 267011 is SCHED_S_TASK_HAS_NOT_RUN, 267009 SCHED_S_TASK_RUNNING.
        do {
            Start-Sleep -Milliseconds 500
            $st = "$((Get-ScheduledTask -TaskName $task -ErrorAction Stop).State)"
            $rc = (Get-ScheduledTaskInfo -TaskName $task -ErrorAction Stop).LastTaskResult
        } while ($st -in 'Running', 'Queued' -or $rc -in 267011, 267009)
        if (-not (Test-Path -LiteralPath $out)) { Fail "${What}: the SYSTEM task ended (result $rc) and wrote no output. Not continuing." }
        return @(Get-Content -LiteralPath $out -Encoding UTF8)
    } finally {
        Unregister-ScheduledTask -TaskName $task -Confirm:$false -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $out -Force -ErrorAction SilentlyContinue
    }
}

function Set-QwtPrivacyDefaults {
    # PRIVACY DEFAULTS, every install and upgrade, whatever /noapptweaks says (owner 2026-12-13: "StartMenuExperienceHost and
    # DiagTrack should be fully off in all our installations unless opted in", "network off by default").
    #   DiagTrack (Connected User Experiences and Telemetry): disabled and stopped, read back. /telemetry keeps it.
    #   Start and Search network: an outbound Windows Firewall block on StartMenuExperienceHost and the search host. Measured
    #     on win11r-sct2d (2026-12-13): with DisableWebSearch=1 and ConnectedSearchUseWeb=0 in force, Start search still
    #     showed live Bing results and an IP-located weather card, both processes holding connections; with these two
    #     program-path rules neither opened a connection. /startmenuweb leaves them their network and web results.
    # The rules carry one group, so a re-run replaces them and /startmenuweb removes them.
    $d = [ordered]@{}
    # AN OPT-IN HOLDS ACROSS UPGRADES. A switch given once is recorded under the Qubes Tools key (KeepTelemetry, StartMenuWeb,
    # DisableStartMenu, KeepInputPanel = 1; the MSI writes single values there and never removes the key whole) and applies to every later
    # install that does not pass it - otherwise an upgrade run without the switch would silently undo the choice.
    # -ClearPrivacyChoices (/defaultprivacy, and always from the setup window) clears the record first, so the switches of
    # THIS run are the whole choice. quiet-desktop.ps1 reads StartMenuWeb from the same place.
    $hklm = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
    $tk = $hklm.CreateSubKey($script:InstallResumeKey)
    if ($null -eq $tk) { Fail 'privacy defaults: the Qubes Tools key could not be opened. Not continuing.' }
    $optIns = @()
    try {
        if ($ClearPrivacyChoices) {
            foreach ($n in 'KeepTelemetry', 'StartMenuWeb', 'DisableStartMenu', 'KeepInputPanel') { $tk.DeleteValue($n, $false) }
            $d.recorded_choices = 'cleared (/defaultprivacy)'
        }
        foreach ($n in 'KeepTelemetry', 'StartMenuWeb', 'DisableStartMenu', 'KeepInputPanel') {
            if ((Get-Variable -Name $n -Scope Script).Value) {
                $tk.SetValue($n, 1, [Microsoft.Win32.RegistryValueKind]::DWord); $optIns += $n
            } elseif ("$($tk.GetValue($n, ''))" -eq '1') {
                Set-Variable -Name $n -Scope Script -Value ([switch]$true); $optIns += "$n (recorded)"
            }
        }
    } finally { $tk.Close() }
    $d.opt_ins = if ($optIns.Count) { $optIns -join ', ' } else { 'none' }
    if ($KeepTelemetry) {
        $d.diagtrack = 'kept (/telemetry)'
    } elseif (-not (Get-Service -Name DiagTrack -ErrorAction SilentlyContinue)) {
        $d.diagtrack = 'absent'
    } else {
        Set-Service -Name DiagTrack -StartupType Disabled -ErrorAction Stop
        Stop-Service -Name DiagTrack -Force -ErrorAction SilentlyContinue
        $deadline = (Get-Date).AddSeconds(30)
        do {
            $svc = Get-CimInstance Win32_Service -Filter "Name='DiagTrack'" -ErrorAction SilentlyContinue
            if ($svc -and $svc.State -eq 'Stopped') { break }
            Start-Sleep -Seconds 2
        } while ((Get-Date) -lt $deadline)
        if (-not $svc -or $svc.StartMode -ne 'Disabled' -or $svc.State -ne 'Stopped') {
            Fail ("DiagTrack (telemetry) was switched off but reads back state=$($svc.State) start=$($svc.StartMode) after 30 s. " +
                  'Not continuing. (Run with /telemetry to keep it.)')
        }
        $d.diagtrack = 'off-verified'
    }

    # A rule is enforced only while the Windows Firewall service runs with its profiles on. Without the service (or the
    # NetSecurity cmdlets) nothing is written and the record says NOT ENFORCED - named, never fatal; a write that fails
    # on a running firewall is.
    $group = 'Qubes Tools privacy'
    $fw = Get-Service -Name mpssvc -ErrorAction SilentlyContinue
    $fwUp = [bool](Get-Command New-NetFirewallRule -ErrorAction SilentlyContinue) -and $fw -and $fw.Status -eq 'Running'
    if ($fwUp) { Get-NetFirewallRule -Group $group -ErrorAction SilentlyContinue | Remove-NetFirewallRule -ErrorAction Stop }
    $apps = [ordered]@{
        'Start menu'           = 'Microsoft.Windows.StartMenuExperienceHost_cw5n1h2txyewy\StartMenuExperienceHost.exe'
        'Search (Windows 11)'  = 'MicrosoftWindows.Client.CBS_cw5n1h2txyewy\SearchHost.exe'
        'Search (Windows 10)'  = 'Microsoft.Windows.Search_cw5n1h2txyewy\SearchApp.exe'
    }
    # SEARCH IS ALSO BLOCKED BY PACKAGE. MEASURED on win11r-priv (2026-12-13): with the program rule alone, SearchHost's
    # WebView2 (msedgewebview2.exe, a child running in SearchHost's AppContainer, MicrosoftWindows.Client.CBS) held
    # 150.171.27.11:443 while Start search was used, in three boots - the last with every documented Search policy also
    # set (DisableWebSearch, ConnectedSearchUseWeb=0, EnableDynamicContentInWSB=0, AllowCloudSearch=0). A program rule
    # matches SearchHost.exe's path only, and the WebView2 path changes with every WebView2 update. In the boot with an
    # outbound block on the package's AppContainer SID, no SearchHost WebView2 connection, and local search worked the
    # same. Start is not in an AppContainer (measured: no AppContainer SID), so its program rule is the whole of it.
    # The package rule cuts EVERY process of that package off the network: its manifest also declares TextInputHost
    # (touch keyboard), WebExperienceHost (Widgets), WindowsBackupClient, CrossDeviceResume, DiscoveryHub, AppActions,
    # VisualAssist, SoftLandingTask and Global.Account* entries; only SearchHost and its WebView2 were seen running in it.
    $pkgOf = @{ 'Search (Windows 11)' = 'MicrosoftWindows.Client.CBS_cw5n1h2txyewy'; 'Search (Windows 10)' = 'Microsoft.Windows.Search_cw5n1h2txyewy' }
    if (-not ('QwtAppContainer' -as [type])) {
        Add-Type @'
using System; using System.Runtime.InteropServices;
public static class QwtAppContainer {
    [DllImport("userenv.dll", CharSet = CharSet.Unicode)] static extern int DeriveAppContainerSidFromAppContainerName(string name, out IntPtr sid);
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern bool ConvertSidToStringSidW(IntPtr sid, out IntPtr str);
    [DllImport("advapi32.dll")] static extern IntPtr FreeSid(IntPtr sid);
    [DllImport("kernel32.dll")] static extern IntPtr LocalFree(IntPtr p);
    // The package's AppContainer SID (S-1-15-2-...), or null when it cannot be derived.
    public static string Derive(string packageFamilyName) {
        IntPtr sid; if (DeriveAppContainerSidFromAppContainerName(packageFamilyName, out sid) != 0) return null;
        try { IntPtr s; if (!ConvertSidToStringSidW(sid, out s)) return null; try { return Marshal.PtrToStringUni(s); } finally { LocalFree(s); } }
        finally { FreeSid(sid); }
    }
}
'@
    }
    if ($StartMenuWeb) {
        $d.start_network = 'allowed (/startmenuweb)'
    } elseif (-not $fwUp) {
        $d.start_network = "NOT ENFORCED: no rules written - Windows Firewall service $(if ($fw) { $fw.Status } else { 'absent' })" +
                           $(if (-not (Get-Command New-NetFirewallRule -ErrorAction SilentlyContinue)) { ', no New-NetFirewallRule' } else { '' })
        Write-Log "Start/Search network block: $($d.start_network)" 'WARN'
    } else {
        $blocked = @(); $rules = 0
        foreach ($name in $apps.Keys) {
            $exe = Join-Path $env:SystemRoot ('SystemApps\' + $apps[$name])
            if (-not (Test-Path -LiteralPath $exe)) { continue }
            New-NetFirewallRule -DisplayName "Qubes Tools: no network for $name" -Group $group -Direction Outbound -Action Block `
                                -Program $exe -Profile Any -ErrorAction Stop | Out-Null
            $rules++
            if ($pkgOf.Contains($name)) {
                $sid = [QwtAppContainer]::Derive($pkgOf[$name])
                if (-not $sid) { Fail "Start/Search network block: no AppContainer SID for package $($pkgOf[$name]). Not continuing. (Run with /startmenuweb to leave it.)" }
                New-NetFirewallRule -DisplayName "Qubes Tools: no network for the $name package" -Group $group -Direction Outbound -Action Block `
                                    -Package $sid -Profile Any -ErrorAction Stop | Out-Null
                $rules++
            }
            $blocked += $name
        }
        $live = @(Get-NetFirewallRule -Group $group -ErrorAction SilentlyContinue | Where-Object { "$($_.Enabled)" -eq 'True' })
        if ($live.Count -ne $rules) {
            Fail "Start/Search network block: $rules rule(s) written, $($live.Count) read back enabled. Not continuing. (Run with /startmenuweb to leave it.)"
        }
        $off = @(Get-NetFirewallProfile -ErrorAction SilentlyContinue | Where-Object { "$($_.Enabled)" -ne 'True' } | ForEach-Object { $_.Name })
        $d.start_network = "blocked: $($blocked -join ', ')"
        if ($off.Count) {
            $d.start_network += " - NOT ENFORCED: Windows Firewall profiles off: $($off -join ',')"
            Write-Log "Start/Search network block written but not enforced: $($d.start_network)" 'WARN'
        }
    }
    # THE PROGRAMS THAT UPLOAD A DEVICE'S INVENTORY OR CRASHES (owner 2026-12-22: "disable all telemetry that could be used for
    # fingerprinting without losing main functionality"). No policy stops them on Pro: DisableInventory is set and the
    # compatibility runner still ran and downloaded its configuration in an idle hour (2026-12-22, docs/PLAN-privacy.md 4).
    # Cut off, not disabled: they keep their LOCAL work, which the death reporter reads (WER reports and Application 1001,
    # docs/ADR-supervision.md 2). Own group, so this and the Start block above are counted and removed apart. /telemetry
    # leaves them their network.
    $upGroup = 'Qubes Tools telemetry'
    if ($fwUp) { Get-NetFirewallRule -Group $upGroup -ErrorAction SilentlyContinue | Remove-NetFirewallRule -ErrorAction Stop }
    if ($KeepTelemetry) {
        $d.uploaders_network = 'allowed (/telemetry)'
    } elseif (-not $fwUp) {
        $d.uploaders_network = 'NOT ENFORCED: no rules written - see start_network'
    } else {
        $upRules = 0
        foreach ($rel in 'System32\CompatTelRunner.exe', 'System32\DeviceCensus.exe', 'System32\dmclient.exe', 'System32\wermgr.exe', 'System32\WerFault.exe',
                         'System32\WerFaultSecure.exe', 'SysWOW64\wermgr.exe', 'SysWOW64\WerFault.exe', 'SysWOW64\WerFaultSecure.exe') {
            $exe = Join-Path $env:SystemRoot $rel
            if (-not (Test-Path -LiteralPath $exe)) { continue }
            New-NetFirewallRule -DisplayName "Qubes Tools: no network for $rel" -Group $upGroup -Direction Outbound -Action Block `
                                -Program $exe -Profile Any -ErrorAction Stop | Out-Null
            $upRules++
        }
        # Spotlight's and the suggestions' content fetcher runs in backgroundTaskHost, so only its package names it: with this rule
        # the connection it was allowed to fd.api.iris.microsoft.com became a refused one (measured 2026-12-23). Its features are
        # off by policy already (quiet-desktop.ps1).
        $cdm = [QwtAppContainer]::Derive('Microsoft.Windows.ContentDeliveryManager_cw5n1h2txyewy')
        if (-not $cdm) { Fail 'telemetry upload block: no AppContainer SID for the content delivery package. Not continuing. (Run with /telemetry to leave it.)' }
        New-NetFirewallRule -DisplayName 'Qubes Tools: no network for the content delivery package' -Group $upGroup -Direction Outbound -Action Block `
                            -Package $cdm -Profile Any -ErrorAction Stop | Out-Null
        $upRules++
        $upLive = @(Get-NetFirewallRule -Group $upGroup -ErrorAction SilentlyContinue | Where-Object { "$($_.Enabled)" -eq 'True' })
        if ($upLive.Count -ne $upRules) {
            Fail "telemetry upload block: $upRules rule(s) written, $($upLive.Count) read back enabled. Not continuing. (Run with /telemetry to leave it.)"
        }
        $d.uploaders_network = "blocked: $upRules rule(s)"
    }
    # /disablestartmenu (owner 2026-12-13: "disablestartmenu as an option (should also disable start menu desktop entry)"):
    # a deny-execute entry for Everyone on StartMenuExperienceHost.exe, the owner put back to TrustedInstaller after. Measured
    # on win11r-sct2f (2026-12-13): with it Start does not start (no process, nothing on the Windows key, no respawn churn in
    # the shell) and removing it brings Start back; an Image File Execution Options Debugger value does NOT stop it (Start
    # opened, win11r-sct2e). Without the switch a deny entry left by an earlier run is removed, so Start comes back. NOT
    # measured: whether a cumulative update that replaces the file brings Start back before the next install or upgrade.
    # The dom0 entry is withdrawn in stage 2 (install-start-shortcut.ps1 -Remove).
    $smeh = Join-Path $env:SystemRoot 'SystemApps\Microsoft.Windows.StartMenuExperienceHost_cw5n1h2txyewy\StartMenuExperienceHost.exe'
    $denied = { @((Get-Acl -LiteralPath $smeh).GetAccessRules($true, $false, [System.Security.Principal.SecurityIdentifier]) |
                  Where-Object { $_.IdentityReference.Value -eq 'S-1-1-0' -and "$($_.AccessControlType)" -eq 'Deny' }).Count -gt 0 }
    # The owner is part of the state: a run whose owner restore failed left the deny entry right and Administrators as
    # owner, and judging the deny entry alone would never repair that, nor notice it. Compared by SID (TrustedInstaller).
    $ownedByTi = { (Get-Acl -LiteralPath $smeh).GetOwner([System.Security.Principal.SecurityIdentifier]).Value -eq
                   'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464' }
    if (-not (Test-Path -LiteralPath $smeh)) {
        $d.start_menu = 'absent'
    } else {
        $want = [bool]$DisableStartMenu
        if (($want -ne (& $denied)) -or -not (& $ownedByTi)) {
            # PUTTING THE OWNER BACK NEEDS TWO PRIVILEGES ENABLED. icacls /setowner to TrustedInstaller was refused "Access
            # is denied" as SYSTEM (win11r-sct3, 2026-12-13, which then had no QWT). MEASURED on win11r-priv the same day, as
            # SYSTEM: without them /setowner exits 5 "Access is denied"; with SeTakeOwnershipPrivilege and SeRestorePrivilege
            # enabled in this process - icacls, a child, inherits the token as it stands - this block put the owner back,
            # repaired a file left by the failed sequence, and the switch-off pass removed the entry. (Why the two are needed -
            # an owner holds WRITE_DAC, not WRITE_OWNER, and naming another owner takes SeRestorePrivilege - is the documented
            # model, not measured.) Same shape as EnablePriv in guest/sup-goingdown-latch.ps1, not packaged with the installer.
            if (-not ('QwtTokenPriv' -as [type])) {
                Add-Type @'
using System; using System.Runtime.InteropServices;
public static class QwtTokenPriv {
    [StructLayout(LayoutKind.Sequential, Pack = 4)]
    struct TOKEN_PRIVILEGES { public uint Count; public long Luid; public uint Attributes; }
    [DllImport("kernel32.dll")] static extern IntPtr GetCurrentProcess();
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
    [DllImport("advapi32.dll", SetLastError = true)] static extern bool OpenProcessToken(IntPtr proc, uint acc, out IntPtr tok);
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool LookupPrivilegeValueW(string sys, string name, out long luid);
    [DllImport("advapi32.dll", SetLastError = true)]
    static extern bool AdjustTokenPrivileges(IntPtr tok, bool disableAll, ref TOKEN_PRIVILEGES newState, uint len, IntPtr prev, IntPtr retLen);
    // 0 on success, else the Win32 error. AdjustTokenPrivileges returns true while assigning nothing
    // (ERROR_NOT_ALL_ASSIGNED, 1300), so the last error is read on a true return too.
    public static int EnablePriv(string name) {
        IntPtr tok;
        if (!OpenProcessToken(GetCurrentProcess(), 0x0028u /* ADJUST_PRIVILEGES | QUERY */, out tok)) return Marshal.GetLastWin32Error();
        try {
            long luid;
            if (!LookupPrivilegeValueW(null, name, out luid)) return Marshal.GetLastWin32Error();
            TOKEN_PRIVILEGES tp = new TOKEN_PRIVILEGES(); tp.Count = 1; tp.Luid = luid; tp.Attributes = 0x00000002u; // ENABLED
            if (!AdjustTokenPrivileges(tok, false, ref tp, (uint)Marshal.SizeOf(tp), IntPtr.Zero, IntPtr.Zero)) return Marshal.GetLastWin32Error();
            return Marshal.GetLastWin32Error();
        } finally { CloseHandle(tok); }
    }
}
'@
            }
            foreach ($p in 'SeTakeOwnershipPrivilege', 'SeRestorePrivilege') {
                $e = [QwtTokenPriv]::EnablePriv($p)
                if ($e) { Fail "Start menu: $p could not be enabled (Win32 error $e). Not continuing." }
            }
            # Judged by exit code, never by the stream: under ErrorActionPreference 'Stop' Windows PowerShell 5.1 turns a
            # native tool's stderr into a terminating error (what stopped sct3 before the rc check), and the tool's own
            # words go into the Fail message.
            $prevEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
            try {
                $steps = @(@('takeown.exe', @('/f', $smeh, '/a')),
                           @('icacls.exe', $(if ($want) { @($smeh, '/deny', '*S-1-1-0:(X)') } else { @($smeh, '/remove:d', '*S-1-1-0') })),
                           @('icacls.exe', @($smeh, '/setowner', '*S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464')))   # NT SERVICE\TrustedInstaller
                foreach ($s in $steps) {
                    $global:LASTEXITCODE = $null
                    $out = (& $s[0] @($s[1]) 2>&1 | ForEach-Object { "$_" }) -join ' '
                    if ($LASTEXITCODE -ne 0) {
                        $ErrorActionPreference = $prevEap
                        Fail "Start menu: $($s[0]) $($s[1] -join ' ') failed (rc=$LASTEXITCODE): $out Not continuing."
                    }
                }
            } finally { $ErrorActionPreference = $prevEap }
            # A Start already running stays until the shell next starts it - the next sign-in - and that start is refused.
        }
        if ($want -ne (& $denied)) { Fail "Start menu: the deny entry on $smeh reads back $(-not $want), wanted $want. Not continuing." }
        if (-not (& $ownedByTi)) { Fail "Start menu: $smeh is not owned by TrustedInstaller after the owner was put back. Not continuing." }
        $d.start_menu = if ($want) { 'off (/disablestartmenu)' } else { 'on' }
    }

    # TOUCH KEYBOARD, HANDWRITING AND VOICE TYPING OFF unless /inputpanel (owner 2026-12-13: «touch keyboard, voice typing.
    # no guest-specific input methods»; keys come from dom0, and the guest's own layout follows dom0's - kbdlayout.c).
    # Microsoft's documented switches, nothing else:
    #   device policies TextInput/AllowInputPanel=0 (touch and handwriting keyboard),
    #     TouchKeyboardDictationButtonAvailability=2, TouchKeyboardHandwritingModeAvailability=2 (Policy CSP - TextInput),
    #     written through the MDM WMI bridge (root\cimv2\mdm\dmmap, SYSTEM only);
    #   group policy AllowInputPersonalization=0: online speech recognition, which dictation uses (Policy CSP - Privacy);
    #   the speech and handwriting recognition language features (Language.Speech*, Language.Handwriting*) removed.
    # MEASURED on win11r-priv (Windows 11 26H2, 2026-12-13): every value reads back, both features read NotPresent, and
    # typing into a text box and into Start search still works. NOT measured: Win+H and the touch keyboard closed - neither
    # was seen open on that guest before the change either (Win+H showed no window; ITipInvocation is not registered).
    # A removed feature does not come back offline (Windows Update or the Languages and Optional Features ISO puts it
    # back), so /inputpanel after a default install lifts the policies and says the features stay removed.
    # The bridge part runs as SYSTEM (Invoke-QwtAsSystem) and prints one line per fact; the decisions are made here.
    $bridge = @'
$ns = 'root\cimv2\mdm\dmmap'; $cls = 'MDM_Policy_Config01_TextInput02'
$props = @{ AllowInputPanel = 0; TouchKeyboardDictationButtonAvailability = 2; TouchKeyboardHandwritingModeAvailability = 2 }
if (-not (Get-CimClass -Namespace $ns -ClassName $cls -ErrorAction SilentlyContinue)) { 'CLASS absent'; return }
$ti = Get-CimInstance -Namespace $ns -ClassName $cls -ErrorAction Stop | Where-Object { $_.InstanceID -eq 'TextInput' } | Select-Object -First 1
if ('MODE' -eq 'keep') {
    if ($ti) { Remove-CimInstance -InputObject $ti -ErrorAction Stop }
} elseif ($ti) {
    Set-CimInstance -InputObject $ti -Property $props -ErrorAction Stop
} else {
    New-CimInstance -Namespace $ns -ClassName $cls -Property (@{ ParentID = './Vendor/MSFT/Policy/Config'; InstanceID = 'TextInput' } + $props) -ErrorAction Stop | Out-Null
}
$ti = Get-CimInstance -Namespace $ns -ClassName $cls -ErrorAction Stop | Where-Object { $_.InstanceID -eq 'TextInput' } | Select-Object -First 1
if (-not $ti) { 'INSTANCE absent' } else { foreach ($p in $props.Keys) { "VALUE $p=$($ti.$p)" } }
'@
    $want = @{ AllowInputPanel = 0; TouchKeyboardDictationButtonAvailability = 2; TouchKeyboardHandwritingModeAvailability = 2 }
    $ipKey = 'HKLM:\SOFTWARE\Policies\Microsoft\InputPersonalization'
    $caps = @(Get-WindowsCapability -Online -ErrorAction Stop | Where-Object { $_.Name -like 'Language.Speech~~~*' -or $_.Name -like 'Language.Handwriting~~~*' })
    $mode = if ($KeepInputPanel) { 'keep' } else { 'off' }
    $lines = @(Invoke-QwtAsSystem -Script ($bridge -replace "'MODE'", "'$mode'") -What 'touch keyboard policy')
    $err = @($lines | Where-Object { $_ -like 'ERROR *' })
    if ($err.Count) { Fail "touch keyboard policy ($mode): $($err -join '; '). Not continuing." }
    if ($KeepInputPanel) {
        if (@($lines | Where-Object { $_ -like 'VALUE *' }).Count) { Fail "touch keyboard policy: still present after removal ($($lines -join '; ')). Not continuing." }
        if (Test-Path -LiteralPath $ipKey) { Remove-ItemProperty -LiteralPath $ipKey -Name AllowInputPersonalization -ErrorAction SilentlyContinue }
        $installed = @($caps | Where-Object { "$($_.State)" -eq 'Installed' } | ForEach-Object { $_.Name })
        $d.input_panel = 'kept (/inputpanel); speech/handwriting recognition installed: ' +
                         $(if ($installed.Count) { $installed -join ', ' } else { 'none - a feature removed earlier comes back only through Windows Update or the Languages and Optional Features ISO' })
    } else {
        if ($lines -contains 'CLASS absent') { Fail "touch keyboard policy: this Windows has no MDM_Policy_Config01_TextInput02. Not continuing. (Run with /inputpanel to leave it.)" }
        foreach ($p in $want.Keys) {
            if ($lines -notcontains "VALUE $p=$($want[$p])") { Fail "touch keyboard policy: $p reads back as [$($lines -join '; ')], wanted $($want[$p]). Not continuing. (Run with /inputpanel to leave it.)" }
        }
        New-Item -Path $ipKey -Force | Out-Null
        New-ItemProperty -LiteralPath $ipKey -Name AllowInputPersonalization -Value 0 -PropertyType DWord -Force -ErrorAction Stop | Out-Null
        $tiState = 'set'
        $removed = @()
        foreach ($c in @($caps | Where-Object { "$($_.State)" -eq 'Installed' })) {
            Remove-WindowsCapability -Online -Name $c.Name -ErrorAction Stop | Out-Null
            $removed += $c.Name
        }
        $left = @(Get-WindowsCapability -Online -ErrorAction Stop | Where-Object { ($_.Name -like 'Language.Speech~~~*' -or $_.Name -like 'Language.Handwriting~~~*') -and "$($_.State)" -eq 'Installed' })
        if ($left.Count) { Fail "speech/handwriting recognition: $(@($left | ForEach-Object { $_.Name }) -join ', ') still installed after removal. Not continuing. (Run with /inputpanel to keep them.)" }
        $d.input_panel = "off: policies $tiState; online speech off; removed $(if ($removed.Count) { $removed -join ', ' } else { 'none (already absent)' })"
    }
    $script:Result.detail.privacy = $d
    Write-Log ("privacy defaults: " + (($d.Keys | ForEach-Object { "$_=$($d[$_])" }) -join '; '))
}

function Assert-Stage1Preflight {
    # THE TERMINAL REFUSALS, EVALUATED BEFORE STAGE 1 MUTATES ANYTHING. Stage 2 refuses to proceed
    # on (a) an installed QWT whose version it cannot compare, (b) a package carrying an OLDER PV
    # disk driver than the running one, (c) an installed QWT NEWER than the package (uninstall-first)
    # while C: is - or may be - on the PV disk path. Every input to those decisions is read-only and
    # available now. Evaluated only in stage 2, the same install had by then trusted a throwaway CI
    # cert as a machine ROOT CA, enabled testsigning, rewritten the gui-agent registry, armed
    # autologon and REBOOTED - and only then said 'REFUSING', leaving a permanently altered guest
    # for an install that was never going to run. Stage 2 keeps its own checks as the second belt;
    # the decisions and messages here mirror them.
    param([Parameter(Mandatory)][string]$Root)

    # (d) A GUEST CLOCK THAT CANNOT VALIDATE THE PAYLOAD'S DRIVER CATALOGS. Checked FIRST and
    # ahead of the fresh-guest early return below, because this refusal is not about an installed
    # QWT: a clean install hangs on it exactly as an upgrade does - msiexec's own ADDLOCAL installs
    # the PV drivers, and drvinst waits on a not-yet-valid catalog rather than failing it. Measured
    # 2026-09-25 on a German 25H2 guest: 25 minutes at 0.125 s of CPU, the install log saying only
    # 'installing xenvif', the answer only in setupapi.dev.log as Error = 0x800B0101.
    # MEASURE FIRST, AND TOUCH THE CLOCK CONVENTION ONLY IF THE MEASUREMENT SAYS TO. The normal
    # configuration is already correct - Windows reads the RTC as local time by default, and Qubes
    # presents a Windows qube's RTC as dom0 local time - so declaring a convention here is only ever
    # right when this guest has been SHOWN to be behind. It used to be written unconditionally, in
    # the answer files and here, and that forced value was inherited by every golden and every clone;
    # the gate then measured our own forcing instead of the product (docs/ADR-clock.md).
    $skewed = Assert-PayloadClockSane -Root $Root -Why 'stage 1 pre-flight'
    if ($skewed.Count -gt 0) {
        # NOTHING IS WRITTEN HERE, AND THERE IS NO LONGER A CONVENTION TO WRITE. Windows reads the
        # hardware clock as local time - always, unless RealTimeIsUniversal says otherwise, and this
        # product never sets it. A guest lands here for exactly one reason: its qube presents TRUE
        # UTC on that clock while this guest's zone is not UTC, which happens only on a qube whose
        # `timezone` feature has never been set. The fix is that feature, on the qube, from dom0 -
        # not a registry value in here, which papers over one boot and is then wrong once the
        # feature does land. That round trip was this release's whole clock defect.
        Fail ("pre-flight REFUSAL (nothing installed on this guest): its clock cannot validate the " +
              "payload's driver catalogs ($($skewed -join ', ')). The driver installs would HANG " +
              'rather than fail (0x800B0101, not-yet-valid catalog). CAUSE: this qube presents TRUE ' +
              "UTC on its hardware clock while this guest's time zone is not UTC, so the guest's " +
              'idea of UTC is its own zone offset behind real time. FIX, from dom0:  ' +
              'qvm-features <vm> timezone localtime   then start the qube again and re-run this ' +
              "installer - the clock then holds dom0's local time, which is what Windows expects. " +
              'If the clock is wrong for some other reason:  qvm-sync-clock.')
    }
    Set-GuestTimeZoneFromHost
    $existing = @(Get-InstalledQwt)

    if ($existing.Count -eq 0) { return }
    Write-Log "pre-flight: $($existing.Count) installed QWT product(s) - checking stage 2's refusals before touching the guest"
    $inPlace = $false
    try {
        $oursStr = "$($script:Result.detail.package_version)" -split '\+' | Select-Object -First 1
        $ov = [version]$oursStr
        $ours = [version]::new($ov.Major, $ov.Minor, [math]::Max([int]$ov.Build, 0))
        $olds = @($existing | ForEach-Object {
            $iv = [version]$_.Version
            [version]::new($iv.Major, $iv.Minor, [math]::Max([int]$iv.Build, 0)) })
        $inPlace = ($olds.Count -gt 0 -and @($olds | Where-Object { $_ -gt $ours }).Count -eq 0)
    } catch {
        Fail ("pre-flight: cannot compare the installed QWT version(s) [" +
              (($existing | ForEach-Object { "'$($_.Version)'" }) -join ', ') +
              "] with this package ('$($script:Result.detail.package_version)'): $($_.Exception.Message). " +
              'Stage 2 would refuse for the same reason, so nothing is changed on this guest. Fix the ' +
              'DisplayVersion of the registered product (or uninstall it from a guest that can still boot ' +
              'without it) and re-run.')
    }
    $pkgVbd = Get-PackagePvDiskDriverVersion -MsiPath (Join-Path $Root 'msi\installer.msi')
    $insVbd = Get-InstalledPvDiskDriverVersion
    if ($insVbd -and $pkgVbd) {
        try {
            $iv = [version]($insVbd -replace '[^0-9.].*$', '')
            $pv = [version]($pkgVbd -replace '[^0-9.].*$', '')
            if ($pv -lt $iv) {
                Fail ("pre-flight REFUSAL (nothing changed on this guest): this package carries an OLDER Xen PV disk " +
                      "driver ($pv) than the one running ($iv). Stage 2 refuses a disk-driver downgrade (0x7B " +
                      'INACCESSIBLE BOOT DEVICE on a PV-booted guest), so stage 1 does not start it. To go back ' +
                      'deliberately, uninstall Qubes Windows Tools first on a guest that can still boot without it.')
            }
        } catch { Write-Log "pre-flight: PV disk driver version comparison failed ($($_.Exception.Message)) - stage 2 re-checks" 'WARN' }
    }
    if (-not $inPlace) {
        $pvBoot = Test-BootDiskOnPvPath
        if ($pvBoot -or $null -eq $pvBoot) {
            $probe = if ($null -eq $pvBoot) { 'the PV boot-disk probe FAILED (UNKNOWN, treated as on the PV path)' } else { 'C: is served by the Xen PV disk driver' }
            Fail ("pre-flight REFUSAL (nothing changed on this guest): the installed QWT ($($existing[0].Version)) is NEWER than " +
                  "this package, which needs the uninstall-first path, and $probe - removing QWT there leaves the guest with " +
                  'NO boot disk (0x7B INACCESSIBLE BOOT DEVICE, domain destroyed). Stage 2 refuses this, so stage 1 does ' +
                  "not enable testsigning or trust certificates for it. Install a package whose version is HIGHER than " +
                  "$($existing[0].Version) instead; it upgrades in place.")
        }
    }
    Write-Log 'pre-flight: no stage-2 refusal applies - proceeding with stage 1'
}

function Write-PreconditionSnapshot {
    # The FIRST act of the installer, before anything mutates. Records the guest state THE
    # INSTALLER ITSELF SEES, read through the same helpers the install decisions are made with.
    #
    # WHY (2026-08-29): the 2026-08-28 WIN10 matrix was voided because cells asserted their
    # precondition on a signal the code under test does not consult. The clearest case: a cell
    # logged "precondition real (no QWT installed)" at 01:16:18 while this script, 25 s later,
    # found QWT 4.3.2.0 and took the in-place major-upgrade path. Both statements were recorded;
    # only one came from the code that branches. A harness may still probe whatever it likes, but
    # the RECORD OF RECORD for what path a run exercised is this snapshot - taken here, by us,
    # before we have changed anything.
    #
    # Emitted as one parseable line into the install log (the channel already proven to survive a
    # mid-install reboot) and, best-effort, as a file. The log line is authoritative.
    param([string]$RunId)

    $snap = [ordered]@{ run_id = $RunId; t = (Get-Date).ToUniversalTime().ToString('o') }

    # Local clock offset, so an injection timestamped by a harness on another clock can be
    # reconciled with this log instead of guessed at.
    try { $snap.utc_offset_minutes = [int]([TimeZoneInfo]::Local.GetUtcOffset((Get-Date))).TotalMinutes }
    catch { $snap.utc_offset_minutes = $null }

    try { $snap.testsigning_active = [bool](Test-TestSigningActive) } catch { $snap.testsigning_active = 'ERROR' }

    # The decisive one: what the installer's own detector reports. This is the signal that decides
    # fresh vs upgrade, so it is what defines which scenario a cell actually ran.
    try {
        $q = @(Get-InstalledQwt)
        $snap.installed_qwt = @($q | ForEach-Object {
            [ordered]@{ name = $_.DisplayName; version = $_.DisplayVersion; code = $_.PSChildName } })
        $snap.installed_qwt_count = $q.Count
    } catch { $snap.installed_qwt = 'ERROR'; $snap.installed_qwt_count = -1 }

    # Tri-state kept as such: a [bool] cast turned the probe's UNKNOWN ($null) into 'not PV', so the
    # record of record said 'not on the PV path' about a probe that had not answered.
    try { $pvp = Test-BootDiskOnPvPath; $snap.pv_boot_disk = if ($null -eq $pvp) { 'UNKNOWN' } else { [bool]$pvp } }
    catch { $snap.pv_boot_disk = 'ERROR' }

    # xenbus_monitor: service state AND live processes. These differ - 81d2b79 exists because the
    # service was Disabled while the process was still running and acting. Recorded separately so
    # that difference is never collapsed again.
    $mon = [ordered]@{}
    try {
        $svc = Get-Service -Name 'xenbus_monitor' -ErrorAction SilentlyContinue
        if ($svc) { $mon.status = [string]$svc.Status } else { $mon.status = 'ABSENT' }
        $k = Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Services\xenbus_monitor' -ErrorAction SilentlyContinue
        if ($k) { $mon.start = $k.Start } else { $mon.start = $null }
        $mon.pids = @(Get-Process -ErrorAction SilentlyContinue |
                      Where-Object { $_.ProcessName -match '(?i)xenbus_monitor' } |
                      ForEach-Object { $_.Id })
    } catch { $mon.error = $_.Exception.Message }
    $snap.xenbus_monitor = $mon

    # Pending PV reboot Request, WITH VALUES. A bare subkey list cannot distinguish "armed" from
    # "present but zero", and that distinction is the whole suppressor question.
    $req = @()
    try {
        $rp = 'HKLM:\SYSTEM\CurrentControlSet\Services\xenbus_monitor\Request'
        foreach ($c in @(Get-ChildItem -LiteralPath $rp -ErrorAction SilentlyContinue)) {
            $vals = [ordered]@{}
            $p = Get-ItemProperty -LiteralPath $c.PSPath -ErrorAction SilentlyContinue
            if ($p) {
                foreach ($n in @($p.PSObject.Properties.Name | Where-Object { $_ -notlike 'PS*' })) {
                    $vals[$n] = $p.$n
                }
            }
            $req += [ordered]@{ key = $c.PSChildName; values = $vals }
        }
    } catch {}
    $snap.pending_request = $req
    # Services\xenbus_monitor\Parameters - the key Disable-XenbusMonitor writes and the monitor
    # reads. This used to read HKLM\SOFTWARE\Xen\XenBusMonitor, which nothing here writes, so every
    # snapshot said auto_reboot:null whether or not AutoReboot=1 (the field's AppVM reboot loop) was
    # armed on entry - the one fact the suppressor design hinges on was never on the record.
    try {
        $ar = Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Services\xenbus_monitor\Parameters' -Name 'AutoReboot' -ErrorAction SilentlyContinue
        if ($ar) { $snap.auto_reboot = $ar.AutoReboot } else { $snap.auto_reboot = $null }
    } catch { $snap.auto_reboot = $null }

    # Installed PV driver binaries, by file version - the thing an upgrade path acts on.
    $drv = [ordered]@{}
    try {
        foreach ($n in @('xenbus','xenvif','xennet','xenvbd','xeniface')) {
            $f = Join-Path $env:SystemRoot ("System32\drivers\$n.sys")
            if (Test-Path -LiteralPath $f) {
                $drv[$n] = (Get-Item -LiteralPath $f).VersionInfo.FileVersion
            } else { $drv[$n] = 'ABSENT' }
        }
    } catch {}
    $snap.pv_drivers = $drv

    # Windows' own "a reboot is already owed" state. If this is set BEFORE we start, a reboot
    # during our install is not necessarily ours, and that ambiguity must be on the record.
    $pend = [ordered]@{}
    try {
        $pend.cbs_reboot_pending = [bool](Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending')
        $pend.wu_reboot_required = [bool](Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired')
        $sm = Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' -Name 'PendingFileRenameOperations' -ErrorAction SilentlyContinue
        if ($sm -and $sm.PendingFileRenameOperations) {
            $pend.pending_file_renames = @($sm.PendingFileRenameOperations).Count
        } else { $pend.pending_file_renames = 0 }
    } catch {}
    $snap.reboot_already_pending = $pend

    # Set both keys unconditionally first, so the record has ONE schema whatever fails. A snapshot
    # whose key set varies with which call threw forces every consumer to special-case absence, and
    # "key missing" then reads as "not applicable" instead of "we could not measure it".
    $snap.last_boot_utc = $null
    $snap.os_build      = $null
    try {
        $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
        $snap.last_boot_utc = $os.LastBootUpTime.ToUniversalTime().ToString('o')
        $cv = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction SilentlyContinue
        $ubr = ''
        if ($cv) { $ubr = [string]$cv.UBR }
        $snap.os_build = ($os.Version + '.' + $ubr)
    } catch { }

    $json = ($snap | ConvertTo-Json -Compress -Depth 6)
    Write-Log ('=== PRECONDITION === ' + $json)
    # Beside the log on C:, NOT in $WorkDir: Copy-Payload wipes $WorkDir (Remove-Item -Recurse) and
    # recopies it from the medium on every run that does not already execute from it, so a file
    # written there survived only on task-resumed runs - its presence encoded the launch path, not
    # whether the snapshot was taken. Per run id, so a resumed run does not overwrite stage 1's.
    try {
        Set-Content -LiteralPath "C:\qwt-improved-precondition-$RunId.json" -Value $json -Encoding ASCII
    } catch {
        Write-Log ("precondition snapshot file could not be written: $($_.Exception.Message) " +
                   '- the log line above is the record') 'WARN'
    }
    $script:Result.detail.precondition = $snap
    return $snap
}

# ---------------------------------------------------------------------------------- main
try {
    Write-Log '================================================================'
    Write-Log 'Qubes Windows Tools (improved GUI agent) - setup'
    Assert-Elevated
    # The install.cmd -> script password hand-off was named but carried nothing (see the read at the
    # top of the file). Not an empty password: install.cmd passes an empty one as a literal argument.
    if ($script:AutologonEnvChannelEmpty) {
        Fail ('-AutologonPasswordFromEnv was given but QWT_AUTOLOGON_PW is not in this process''s environment. ' +
              'This switch is internal to install.cmd, which sets the variable right before starting this script; ' +
              'run install.cmd /autologon:PASSWORD instead of passing the switch by hand.')
    }

    # SINGLE INSTANCE. The -Auto resume task fires at boot+60 s; a user following install.cmd's
    # 'REBOOT NOW, then run install.cmd again' or a harness with qrexec up at ~40 s starts a second
    # instance from the medium, whose Copy-Payload removes C:\qwt-improved-setup recursively while
    # the task's instance is executing from it (msi/, certs/, idd-driver/ vanish mid-run), then both
    # reach msiexec and both run the quiesce against each other's state. Reproduced with the stock
    # task on win10-clean 2026-08-06 (two stacked setup dialogs, guest wedged). Held for the life of
    # this process; released by exit. Global\ so a SYSTEM task instance and an elevated user instance
    # see the same object.
    try {
        $script:InstanceMutex = New-Object System.Threading.Mutex($false, 'Global\QwtImprovedSetup')
        $gotIt = $false
        try { $gotIt = $script:InstanceMutex.WaitOne(0) }
        catch [System.Threading.AbandonedMutexException] { $gotIt = $true }   # a previous holder died: ours now
        if (-not $gotIt) {
            # NOT Fail: Fail retires the resume task and resets the run counter, and both belong to
            # the instance that IS running. This one just reports and leaves.
            $msg = ('another instance of this installer is already running (Global\QwtImprovedSetup is held) - ' +
                    'most likely the -Auto boot-resume task. Do not start install.cmd again while it runs; ' +
                    'follow C:\qwt-improved-install.log instead.')
            Write-Log $msg 'FATAL'
            $script:Result.ok = $false
            $script:Result.error = $msg
            Emit-Result 1
        }
    } catch {
        Write-Log "could not take the single-instance mutex: $($_.Exception.Message) - continuing without it" 'WARN'
    }

    # -Auto runs are counted (Step-AutoRunCounter) and BOUNDED: an unattended cycle that starts
    # again and again without reaching a terminal state - a stage 2 cut short on every boot and
    # re-run by the still-armed task, or the stage-1 loop Invoke-Stage1 diagnoses - stops here with
    # a FATAL instead of repeating for the life of the guest. Normal cycles use 2 runs (stage 1,
    # stage 2), 3 with an uninstall reboot.
    if ($Auto) {
        [void](Step-AutoRunCounter)
        if ($script:AutoRuns -gt 4) {
            Fail ("this unattended install has started $script:AutoRuns times without reaching a terminal state - " +
                  'something keeps interrupting it (a mid-install restart, a boot that never gets far enough). ' +
                  'NOT continuing: the resume task is retired so the guest stops re-running this on every boot. ' +
                  'Read C:\qwt-improved-install.log for what each run got to, fix that, and start install.cmd again.')
        }
    }

    # FIRST, before anything mutates - see the function header. A run whose log has no
    # '=== PRECONDITION ===' line did not get this far, and its scenario is therefore unknown:
    # the harness must treat that as an instrument failure, never as a fresh install.
    $script:RunId = [guid]::NewGuid().ToString('N').Substring(0, 12)
    Write-Log ("run id: $script:RunId")
    [void](Write-PreconditionSnapshot -RunId $script:RunId)

    $src = $PSScriptRoot
    if (-not $src) { Fail 'cannot determine script directory' }
    Write-Log "payload source: $src"

    if ($AcceptPvDiskUpgrade) {
        Write-Log ('/acceptpvdiskupgrade is INERT since 4.3.2 and is being ignored: the path it ' +
                   'used to unlock (removing QWT while the boot disk is on the PV path) leaves the ' +
                   'guest with no boot disk at all, which was reproduced and could not be recovered ' +
                   'from inside. Use a version-bumped package, which upgrades in place.') 'WARN'
    }
    Write-QwtStep 'verify'
    $n = Test-Payload -Root $src
    $script:Result.detail.payload_files_verified = $n

    Write-QwtStep 'copy'
    Copy-Payload -Source $src -Dest $WorkDir
    # Re-verify AFTER the copy: a truncated copy from a CD is exactly the failure this
    # catches, and the installer runs from the copy, not from the source.
    [void](Test-Payload -Root $WorkDir)

    $mf = Join-Path $WorkDir 'MANIFEST.json'
    if (Test-Path -LiteralPath $mf) {
        $m = Get-Content -LiteralPath $mf -Raw | ConvertFrom-Json
        Write-Log ("package {0}  repo {1}  agent {2}  CI run {3}" -f `
            $m.package_version, $m.source.driver_repo_commit, $m.source.agent_commit, $m.ci.run_id)
        $script:Result.detail.package_version = $m.package_version
    }

    if (Test-TestSigningActive) {
        Write-Log 'testsigning is ACTIVE in this boot -> stage 2'
        # Re-apply what stage 1 was asked for, for anything not passed explicitly on THIS command
        # line. Without this a manual `install.cmd /noidd` reached here with $NoIddDriver unset and
        # activated the IDD - the switch was accepted, then quietly discarded across the reboot.
        Restore-StageFlags -Bound $PSBoundParameters
        Write-QwtStep 'stage2'
        Stop-QwtUpdateTasks -Site 'stage 2 start, before any runtime stop'   # the installed version's scan must not run during the upgrade
        # Before msiexec, and again in stage 2 because an upgrade (testsigning already on) has no stage 1.
        Disable-QwtDefender
        Set-QwtPrivacyDefaults
        Invoke-Stage2 -Root $WorkDir
    } else {
        Write-Log 'testsigning is NOT active in this boot -> stage 1'
        Write-QwtStep 'stage1'
        # Stage 2's terminal refusals, checked BEFORE stage 1 arms, trusts, or reboots anything.
        Write-QwtStep 'preflight'
        Assert-Stage1Preflight -Root $WorkDir
        # /nodefender's Tamper Protection refusal is terminal too, so it runs before stage 1 changes anything else.
        Disable-QwtDefender
        Invoke-Stage1 -Root $WorkDir
    }
} catch {
    # ---- MAIN-CATCH-BEGIN
    $msg = "$($_.Exception.Message)"
    Write-Log $msg 'FATAL'
    Write-Log ($_.ScriptStackTrace) 'FATAL'
    $script:Result.ok = $false
    $script:Result.error = $msg
    # Same terminal-state duties as Fail: an unexpected exception must not leave the resume task
    # armed (it would re-run this on every boot) or the swept-aside gui binaries missing, or a service disarmed.
    try { Clear-BootResume } catch { }
    try { Reset-AutoRunCounter } catch { }
    try { Restore-SweptBinaries } catch { }
    # ...nor the held QrexecAgent stopped (docs/ADR-boot.md 2): an exception during the device work ends a
    # stage that does not power off, so it is started here, observed, before the RESULT it is recorded in.
    # ...except in a qwt-ng create stage 2, which powers off through the answer stick after the RESULT (rule 5a, as in Fail).
    if ($script:QrexecAgentHeld -and -not $script:QrexecAgentReleased -and (Test-QwtNgCreateInFlight)) {
        $script:Result.detail.svc_qrexec_start = 'held-to-power-off: qwt-ng create reports this failure on the answer stick'
    } else {
        try { [void](Start-HeldQrexecAgent -Site 'main-catch') } catch { Write-Log "the qrexec release in the main catch failed too: $($_.Exception.Message)" 'ERROR' }
    }
    try { Resume-QubesServiceRecovery } catch { }   # last, after the start above, as in Fail
    Emit-Result 1
    # ---- MAIN-CATCH-END
}
