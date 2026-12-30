# QWT-NG: strip the consumer/cloud surface a Windows guest does not need in a qube.
#
# WHY. A qube is a tool. Everything below is either a popup that steals focus over the seamless
# desktop, a background service that repaints or phones home, or a feature that cannot work at
# all on a qube with no networking - and each one costs twice here, because every repaint also
# has to cross the agent's capture path to dom0.
#
# WHAT THIS IS NOT. Nothing is uninstalled. One service is held off: DiagTrack, re-asserted here at
# every run unless /telemetry was recorded (the installer disables it once; a feature update can
# turn it back on). A few usage-reporting tasks, and OneDrive's, are disabled. Everything else is a policy - MACHINE policy under HKLM\SOFTWARE\Policies, plus
# per-user values written to every profile below - and two HKLM feature switches. Policies are read
# at runtime, so software installed LATER still honours them, and an admin can change or delete
# any value afterwards. Windows Search itself stays on - only Cortana and its web results go, so
# Start still finds local programs.
#
# Runs from installer stage 2 on every install, whatever /noapptweaks says (that switch gates only
# disable-hw-accel.ps1), and at every boot from its guard task. Emits the trailer the installer
# parses:  === RESULT === changed=N failed=N
$ErrorActionPreference = 'Continue'
# The log sink, from beside this script (docs/ADR-logging.md).
$qwtLogPs1 = Join-Path $PSScriptRoot 'log.ps1'
try { . $qwtLogPs1 } catch { [Console]::Error.WriteLine("quiet-desktop.ps1: cannot load $qwtLogPs1 ($($_.Exception.Message)) - no log sink"); exit 1 }
if (-not (Get-Command Write-QwtLogLine -EA SilentlyContinue)) { [Console]::Error.WriteLine("quiet-desktop.ps1: $qwtLogPs1 has no Write-QwtLogLine - no log sink"); exit 1 }
# EVERY LINE IT PRINTS ALSO GOES TO ITS LOG, quiet-desktop.ps1-<yyyyMMdd>.log in the one log directory.
# Its boot task (QubesQuietDesktopGuard) runs it with no console, and Task Scheduler discards the
# output: until 2026-11-01 a boot-time run left no record of what it set or failed to set.
# Write-Output is SHADOWED rather than every call site edited, so the printed lines, the trailer the
# callers parse and the regions the offline suites extract (they run with the real cmdlet) stay as
# they were. A FAIL line is an error, a WARN line a warning; the blank separator is not logged.
function Write-Output {
    param([Parameter(Position = 0)][string]$InputObject)
    Microsoft.PowerShell.Utility\Write-Output $InputObject
    if (-not $InputObject) { return }
    $lvl = 'I'
    if ($InputObject -like 'FAIL*') { $lvl = 'E' } elseif ($InputObject -like 'WARN*') { $lvl = 'W' }
    $null = Write-QwtLogLine $lvl $InputObject -Module 'quiet-desktop.ps1'
}
$script:changed = 0
$script:failed = 0

function Set-Reg {
    param([string]$Path, [string]$Name, $Value, [string]$Type = 'DWord', [string]$What, [switch]$UcpdGuarded)
    try {
        if (-not (Test-Path $Path)) { New-Item -Path $Path -Force | Out-Null }
        $cur = (Get-ItemProperty -Path $Path -Name $Name -ErrorAction SilentlyContinue).$Name
        if ($null -ne $cur -and "$cur" -eq "$Value") { Write-Output "ok     $What (already set)"; return }
        New-ItemProperty -Path $Path -Name $Name -Value $Value -PropertyType $Type -Force | Out-Null
        # READ IT BACK (PLAN-privacy step 2): a write that returned is not a value that is there.
        $back = (Get-ItemProperty -Path $Path -Name $Name -ErrorAction SilentlyContinue).$Name
        if ($null -eq $back -and $UcpdGuarded -and (Get-Service UCPD -ErrorAction SilentlyContinue).Status -eq 'Running') {
            Write-Output "WARN   $What : not applied, Windows protects this value (UCPD driver)"; return
        }
        if ($null -eq $back -or "$back" -ne "$Value") { throw "reads back '$back' after writing '$Value'" }
        $script:changed++
        Write-Output "SET    $What"
    } catch {
        # Windows shut down while this ran (measured 2026-12-30, a shutdown 60 s after boot): the user logged off, their hive was
        # unloaded under the write, and the read-back found nothing. The next boot's run sees to it.
        if ($Path -match '^Registry::HKEY_USERS\\S-1-5-21-[0-9-]+' -and -not (Test-Path $Matches[0])) {
            Write-Output "SKIP   $What : this user has just logged off"; return
        }
        $script:failed++
        Write-Output "FAIL   $What : $($_.Exception.Message)"
    }
}

$POL ='HKLM:\SOFTWARE\Policies\Microsoft'

# --- network location / "discoverable" prompt -------------------------------------------------
# The moment a vif appears, Windows throws the full-height "Do you want to allow your PC to be
# discoverable by other PCs and devices on this network?" flyout over the seamless desktop. Owner,
# 2026-08-29, seeing it on win10-u10: "we do not need it ever either". It is also a modal-ish
# surface arriving exactly when the PV NIC binds, i.e. in the middle of the one event the reboot
# dialog watcher is trying to observe - so it is noise in the measurement as well as noise for the
# user. NewNetworkWindowOff is a KEY whose mere presence suppresses the prompt (it takes no value),
# so it is created rather than set; Windows then treats a new network as Public without asking.
$NNW = 'HKLM:\SYSTEM\CurrentControlSet\Control\Network\NewNetworkWindowOff'
try {
    if (Test-Path $NNW) {
        Write-Output 'ok     network discoverability prompt off (already set)'
    } else {
        New-Item -Path $NNW -Force | Out-Null
        $script:changed++
        Write-Output 'SET    network discoverability prompt off (NewNetworkWindowOff)'
    }
} catch {
    $script:failed++
    Write-Output "FAIL   network discoverability prompt off : $($_.Exception.Message)"
}

# --- OneDrive --------------------------------------------------------------------------------
# The "set up OneDrive" reminder pops over the seamless desktop and on an offline qube can never
# succeed at anything. DisableFileSyncNGSC stops the client starting at all - from its NEXT start.
# An instance already running in the user's session is the USER'S application and is left alone
# (owner's rule 2026-10-03, docs/ADR-updater.md 12.4: nothing is ever killed by process name - until
# then this script Stop-Process'ed every process named OneDrive, a decision about something it did
# not start). So its reminder can still show once in the current session; the policy silences every
# later one. The running instances are counted and said, not stopped.
# ---- ONEDRIVE-BEGIN  (tools/tests/procown-sites-test.ps1 extracts this block by marker)
Set-Reg "$POL\Windows\OneDrive" 'DisableFileSyncNGSC' 1 'DWord' 'OneDrive: client does not start'
Set-Reg "$POL\Windows\OneDrive" 'DisableFileSync'     1 'DWord' 'OneDrive: file sync off'
$run = @(Get-Process OneDrive -ErrorAction SilentlyContinue)
if ($run.Count) {
    # GUARD:onedrivebyname
    Write-Output "ok     OneDrive: $($run.Count) running instance(s) left running - a user's application is never stopped; the policy applies at its next start"
}
# ---- ONEDRIVE-END

# --- news, weather, widgets ------------------------------------------------------------------
# Win11 calls it Widgets (Dsh), Win10 called it News and Interests (Windows Feeds). Both are a
# live-updating panel on the taskbar: constant repaints of content that cannot load offline.
# Where Windows' UCPD driver runs it can drop writes to both, reg.exe as SYSTEM included (measured 2026-12-28, build
# 26300.9457): that is a warning, not a failure, and the driver is not worked around.
Set-Reg "$POL\Dsh"             'AllowNewsAndInterests' 0 'DWord' 'Widgets (news/weather panel) off' -UcpdGuarded
Set-Reg "$POL\Windows\Windows Feeds" 'EnableFeeds'     0 'DWord' 'News and Interests (Win10 taskbar) off' -UcpdGuarded
Set-Reg "$POL\Windows\Windows Chat"  'ChatIcon'        3 'DWord' 'Chat/Meet Now taskbar icon hidden'

# --- Cortana and web results in Start --------------------------------------------------------
# Local search keeps working; only the assistant and the internet round-trips go.
Set-Reg "$POL\Windows\Windows Search" 'AllowCortana'             0 'DWord' 'Cortana off'
Set-Reg "$POL\Windows\Windows Search" 'DisableWebSearch'         1 'DWord' 'no web results in Start search'
Set-Reg "$POL\Windows\Windows Search" 'ConnectedSearchUseWeb'    0 'DWord' 'no connected web search (inert: documented, and measured with Start still showing Bing)'
Set-Reg "$POL\Windows\Windows Search" 'AllowSearchToUseLocation' 0 'DWord' 'search does not use location'
Set-Reg "$POL\Windows\Windows Search" 'EnableDynamicContentInWSB' 0 'DWord' 'no search highlights'
# Measured on win11r-sct2d (2026-12-13): with the values above in force, typing in Start still showed "Search the web"
# suggestions and a live, IP-located weather card from Bing. DisableSearchBoxSuggestions, a USER policy written per user
# below, takes them out (owner 2026-12-13: Bing off by default). The installer also blocks Start's and Search's network;
# /startmenuweb gives both back and records StartMenuWeb=1 under Qubes Tools, which leaves the web results in here too.
# The Recommended section of Start (recent files, "Get Started", new apps) goes as well: a machine policy (Learn, Policy
# CSP Start/HideRecommendedSection: Pro and later, Windows 11 22H2+; owner 2026-12-13, by default).
Set-Reg "$POL\Windows\Explorer" 'HideRecommendedSection' 1 'DWord' 'no Recommended section in Start'
$startMenuWeb = (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Invisible Things Lab\Qubes Tools' -Name StartMenuWeb -EA SilentlyContinue).StartMenuWeb -eq 1

# --- Copilot / Recall (25H2) ------------------------------------------------------------------
# TurnOffWindowsCopilot here and DisableWindowsSpotlightFeatures below are USER-scope policies (Learn), so written to HKLM
# they do nothing; and moving them would not help - the Copilot policy is deprecated for the current Copilot app, and
# Spotlight's is not honoured on Pro. Kept only because removing them is a change nobody ordered.
Set-Reg "$POL\Windows\WindowsCopilot" 'TurnOffWindowsCopilot'  1 'DWord' 'Windows Copilot off (inert on the current Copilot app: deprecated, user-scope policy)'
Set-Reg "$POL\Windows\WindowsAI"      'DisableAIDataAnalysis'  1 'DWord' 'Recall (AI screen analysis) off'

# --- suggestions, spotlight, tips, auto-installed apps ---------------------------------------
$cc = "$POL\Windows\CloudContent"
Set-Reg $cc 'DisableWindowsConsumerFeatures'    1 'DWord' 'no auto-installed consumer apps/suggestions (Microsoft: not on Pro)'
Set-Reg $cc 'DisableSoftLanding'                1 'DWord' 'no "tips about Windows" popups (Microsoft: not on Pro)'
Set-Reg $cc 'DisableWindowsSpotlightFeatures'   1 'DWord' 'no Windows Spotlight content (Microsoft: not on Pro)'
Set-Reg $cc 'DisableConsumerAccountStateContent' 1 'DWord' 'no account-state advertising content (Microsoft: not on Pro)'
Set-Reg 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\UserProfileEngagement' `
        'ScoobeSystemSettingEnabled' 0 'DWord' 'no "finish setting up your device" nag'

# --- telemetry, advertising, feedback ---------------------------------------------------------
# AllowTelemetry=0 is "Security" only on Enterprise/Education/Server; on Pro (and Home) Windows treats
# it as 1, Required (Learn, Policy CSP System/AllowTelemetry). What actually stops the upload on Pro
# is DiagTrack held off, below.
Set-Reg "$POL\Windows\DataCollection" 'AllowTelemetry'                0 'DWord' 'telemetry at the minimum the SKU allows (Pro reads 0 as 1, Required)'
Set-Reg "$POL\Windows\DataCollection" 'DoNotShowFeedbackNotifications' 1 'DWord' 'no feedback prompts'
Set-Reg "$POL\Windows\AdvertisingInfo" 'DisabledByGroupPolicy'         1 'DWord' 'advertising ID off'
# Other uploaders the policies above do not reach (owner 2026-12-13 «apply privacy fixes»):
# Windows Error Reporting declines Microsoft's requests for more data (dumps, files) - reports themselves still go,
# and the death reporter reads Application 1000/1001 from the local event log, not WER's upload (Learn, Pro: yes);
# Edge: DiagnosticData 0 = Off, neither required nor optional data (Learn, the policy's own page; "not recommended").
# That page names Windows 10 from Edge 122, separately from the Windows 10 diagnostic level; it does not name Windows 11,
# and the Edge privacy page ties Windows 10/11 to the Windows level except in the EEA - so on Windows 11 outside the EEA
# its effect is UNMEASURED. An Edge policy may make Edge show "managed by your organization" (inferred, not read);
# disable-hw-accel.ps1 already writes this key unless /noapptweaks;
# the compatibility inventory, its install tracing and its application footprint stop collecting (Learn, Pro: yes).
Set-Reg "$POL\Windows\Windows Error Reporting" 'DontSendAdditionalData' 1 'DWord' 'WER sends no additional data (dumps, files)'
Set-Reg "$POL\Edge"                   'DiagnosticData'                0 'DWord' 'Edge diagnostic data policy Off'
Set-Reg "$POL\Windows\AppCompat"      'DisableInventory'              1 'DWord' 'compatibility inventory off'
Set-Reg "$POL\Windows\AppCompat"      'DisableInstallTracing'         1 'DWord' 'compatibility install tracing off'
Set-Reg "$POL\Windows\AppCompat"      'DisableApplicationFootprint'   1 'DWord' 'compatibility application footprint off'

# PLAN-privacy step 3: the switches Policy CSP documents for Pro that were not set yet (Learn read 2026-12-22).
# Each stops little on today's defaults; they hold if DiagTrack is ever turned back on (/telemetry).
# TextInput's policy key is the CurrentVersion\Policies one, not Policies\Microsoft (Policy CSP TextInput).
Set-Reg 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\TextInput' 'AllowLinguisticDataCollection' 0 'DWord' 'no inking and typing samples sent to Microsoft'
Set-Reg "$POL\Windows\System" 'EnableActivityFeed'    0 'DWord' 'activity history: no activity feed or cloud sync'
Set-Reg "$POL\Windows\System" 'PublishUserActivities' 0 'DWord' 'activity history: user activities not published'
Set-Reg "$POL\Windows\System" 'UploadUserActivities'  0 'DWord' 'activity history: user activities not uploaded'
# Policy CSP System lists these two for Windows 11 21H2 [10.0.22000] and later only: on Windows 10 they would be inert.
$build = [int](Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction SilentlyContinue).CurrentBuild
if ($build -ge 22000) {
    Set-Reg "$POL\Windows\DataCollection" 'LimitDiagnosticLogCollection' 1 'DWord' 'no additional diagnostic logs (sent only at Optional)'
    Set-Reg "$POL\Windows\DataCollection" 'LimitDumpCollection'          1 'DWord' 'WER dumps limited to mini/triage (full dumps go only at Optional)'
} else {
    Write-Output "ok     diagnostic log and dump limits: not written on build $build (Windows 11 21H2 and later only)"
}

# --- DiagTrack, held off at every run ---------------------------------------------------------
# The installer disables it once (Set-QwtPrivacyDefaults); a feature update can set it back to automatic, and this script is
# what runs at every boot. /telemetry records KeepTelemetry=1 under Qubes Tools, and then it is left alone.
$keepTelemetry = (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Invisible Things Lab\Qubes Tools' -Name KeepTelemetry -EA SilentlyContinue).KeepTelemetry -eq 1
if ($keepTelemetry) {
    Write-Output 'ok     DiagTrack left as it is (/telemetry recorded)'
} else {
    $dt = Get-CimInstance Win32_Service -Filter "Name='DiagTrack'" -ErrorAction SilentlyContinue
    if (-not $dt) {
        Write-Output 'ok     DiagTrack is not on this Windows'
    } elseif ($dt.StartMode -eq 'Disabled' -and $dt.State -eq 'Stopped') {
        Write-Output 'ok     DiagTrack disabled and stopped (already set)'
    } else {
        try {
            Set-Service -Name DiagTrack -StartupType Disabled -ErrorAction Stop
            Stop-Service -Name DiagTrack -Force -ErrorAction SilentlyContinue
            $dt = Get-CimInstance Win32_Service -Filter "Name='DiagTrack'" -ErrorAction Stop
            if ($dt.StartMode -ne 'Disabled') { throw "start mode reads back $($dt.StartMode)" }
            $script:changed++
            Write-Output "SET    DiagTrack disabled (state now $($dt.State))"
        } catch {
            $script:failed++
            Write-Output "FAIL   DiagTrack could not be disabled: $($_.Exception.Message)"
        }
    }
}

# --- the uploaders that carry a device identifier ---------------------------------------------
# Owner 2026-12-22: "disable all telemetry that could be used for fingerprinting without losing main functionality, ability
# to log in if necessary and manage licenses". Each value is documented by Microsoft, the first three for Pro (Policy CSP
# System, DeliveryOptimization, ADMX_ICM). Left alone on purpose: sign-in (wlidsvc), licensing (LicenseManager, sppsvc),
# Windows Update, Store downloads, push notifications, SmartScreen and Defender. The uploading programs themselves are cut
# off by the installer's firewall rules (Set-QwtPrivacyDefaults).
# OneSettings: remote configuration, the most-contacted host of an idle hour here (2026-12-22). Written either way, so
# /telemetry gives DiagTrack its configuration back.
if ($build -ge 22000) {
    Set-Reg "$POL\Windows\DataCollection" 'DisableOneSettingsDownloads' $(if ($keepTelemetry) { 0 } else { 1 }) 'DWord' $(if ($keepTelemetry) { 'OneSettings configuration downloads (/telemetry)' } else { 'no OneSettings configuration downloads' })
} else {
    Write-Output "ok     OneSettings downloads policy: not written on build $build (Windows 11 21H2 and later only)"
}
# 99 = plain HTTP from the source: no peers and no Delivery Optimization cloud, where a device registers itself, its private
# address and that it is a VM. The updater already runs its passes in this mode and puts back what it found.
Set-Reg "$POL\Windows\DeliveryOptimization" 'DODownloadMode' 99 'DWord' 'Delivery Optimization: plain downloads, no peers, no cloud registration'
Set-Reg "$POL\SQMClient\Windows" 'CEIPEnable' 0 'DWord' 'Customer Experience Improvement Program off'
Set-Reg "$POL\MRT" 'DontReportInfectionInformation' 1 'DWord' 'Malicious Software Removal Tool sends no report'
Set-Reg "$POL\Edge" 'PersonalizationReportingEnabled' 0 'DWord' 'Edge sends no browsing data for ad and news personalisation'
# THE TASKS BEHIND THEM, by path (measured 2026-12-23 on an AppVM: with the policy above set, RefreshCache ran on and made nearly
# all of taskhostw's OneSettings connections; the OneDrive tasks ran with the OneDrive policies set). A task that is not on
# this Windows is skipped. /telemetry enables the Windows ones again; the OneDrive ones follow the OneDrive policy above.
$teleTasks = @('\Microsoft\Windows\Flighting\OneSettings\RefreshCache', '\Microsoft\Windows\Flighting\FeatureConfig\UsageDataReporting',
               '\Microsoft\Windows\UsageAndQualityInsights\UsageAndQualityInsights-MaintenanceTask',
               '\Microsoft\Windows\Customer Experience Improvement Program\Consolidator', '\Microsoft\Windows\Customer Experience Improvement Program\UsbCeip',
               '\Microsoft\Windows\Feedback\Siuf\DmClient', '\Microsoft\Windows\Feedback\Siuf\DmClientOnScenarioDownload')
$tasks = @(Get-ScheduledTask -ErrorAction SilentlyContinue)
foreach ($tk in $tasks) {
    $full = $tk.TaskPath + $tk.TaskName
    $want = if ($full -in $teleTasks) { [bool]$keepTelemetry } elseif ($full -match '^\\OneDrive (Reporting|Standalone Update) Task-S-1-') { $false } else { continue }
    $label = $full -replace 'S-1-[0-9-]+$', '<user>'
    if ([bool]$tk.Settings.Enabled -eq $want) { Write-Output "ok     task $label enabled=$want (already)"; continue }
    try {
        if ($want) { $null = $tk | Enable-ScheduledTask -ErrorAction Stop } else { $null = $tk | Disable-ScheduledTask -ErrorAction Stop }
        $script:changed++
        Write-Output "SET    task $label enabled=$want"
    } catch {
        $script:failed++
        Write-Output "FAIL   task $label : $($_.Exception.Message)"
    }
}

# --- Xbox Game Bar / Game DVR -----------------------------------------------------------------
# Pure overhead on a GPU-less guest, and the Game Bar popup can appear over a fullscreen app.
Set-Reg "$POL\Windows\GameDVR" 'AllowGameDVR' 0 'DWord' 'Game Bar / Game DVR off'

# --- Store background downloads ---------------------------------------------------------------
# 2 = disabled. Updates are dom0's (a template reaches the network only during a dom0-driven update
# pass); an AppVM with a netvm would otherwise update Store apps behind dom0's back.
Set-Reg "$POL\WindowsStore" 'AutoDownload' 2 'DWord' 'Store auto app-updates off'

# --- per-user settings (no machine-wide equivalent) -------------------------------------------
# The File Explorer "sync provider notifications" ARE the OneDrive / Microsoft 365 adverts -
# "Back up your folders", "Finish setting up OneDrive" - and there is no HKLM policy for them:
# the value lives in each user hive. So write it to the invoking user, to every EXISTING profile
# (loaded hives in place, offline ones via reg load/unload), and to the DEFAULT profile so
# accounts created later inherit it. Same machinery disable-hw-accel.ps1 uses for the Office keys,
# and for the same reason: under qrexec this runs as SYSTEM, where a plain HKCU write lands in
# the wrong hive and silently does nothing.
# DEVICE SOUNDS. Every resolution change reloads the IDD's mode list, which Windows sees as a
# monitor arrival/change and answers with the device connect/disconnect chime - so resizing the
# qube's window makes the guest beep repeatedly. Silencing these three events was applied BY HAND
# on a test rig on 2026-08-05 and never shipped (FINDINGS 2026-08-05 addendum 4), so every user
# has heard it since; it is shipped here. The value is the DEFAULT value of the .Current key and
# an EMPTY string means "no sound"; REG_SZ, not DWORD. Purely cosmetic, and per-user, which is
# why it rides in this script - the same machinery already reaches the live user, every loaded
# and offline profile, and the Default profile that new profiles are cloned from.
$soundEvents = @('DeviceConnect', 'DeviceDisconnect', 'DeviceFail')

$perUser = @(
    @{ sub = 'Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced'
       name = 'ShowSyncProviderNotifications'; val = 0; why = 'no OneDrive/365 adverts in File Explorer' },
    @{ sub = 'Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager'
       name = 'SubscribedContent-338388Enabled'; val = 0; why = 'no suggested content on Start' },
    @{ sub = 'Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager'
       name = 'SubscribedContent-338389Enabled'; val = 0; why = 'no tips/suggestions in Settings' },
    @{ sub = 'Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager'
       name = 'SilentInstalledAppsEnabled';      val = 0; why = 'no silently installed suggested apps' },
    # Office (we install ProPlus 2024 volume): 3 = Neither - "no diagnostic data about Office client software ... is
    # sent to Microsoft"; unconfigured sends required and optional (Learn, Office privacy controls). A user policy.
    @{ sub = 'Software\Policies\Microsoft\office\common\clienttelemetry'
       name = 'sendtelemetry';                   val = 3; why = 'Office sends no diagnostic data' },
    # User-scope policy (Policy CSP Experience/AllowTailoredExperiencesWithDiagnosticData, Pro): diagnostic data already
    # collected is not used for tips and offers. It stops nothing from leaving (PLAN-privacy step 3).
    @{ sub = 'Software\Policies\Microsoft\Windows\CloudContent'
       name = 'DisableTailoredExperiencesWithDiagnosticData'; val = 1; why = 'no tips or offers tailored from diagnostic data' }
)
# Written either way: 0 under /startmenuweb, so a guest first installed with the default gets its web results back.
$perUser += @{ sub = 'Software\Policies\Microsoft\Windows\Explorer'; name = 'DisableSearchBoxSuggestions'
               val = $(if ($startMenuWeb) { 0 } else { 1 })
               why = $(if ($startMenuWeb) { 'Bing web suggestions in Start search (/startmenuweb)' } else { 'no Bing web suggestions in Start search' }) }

function Set-PerUserValues([string]$HiveRoot, [string]$Label) {
    foreach ($e in $perUser) { Set-Reg "$HiveRoot\$($e.sub)" $e.name $e.val 'DWord' "${Label}: $($e.why)" }
    foreach ($ev in $soundEvents) {
        Set-Reg "$HiveRoot\AppEvents\Schemes\Apps\.Default\$ev\.Current" '(default)' '' 'String' `
                "${Label}: no $ev chime (the IDD mode reload looks like a monitor hot-plug)"
    }
}

Set-PerUserValues 'HKCU:' 'current user'

# A hive we reg-load is locked for as long as it stays mounted; a failed unload leaves it locked
# for the rest of the boot, and that user's next logon then fails ("User Profile Service failed
# the sign-in", temp profile, no shell). The old code discarded the unload result and still
# reported failed=0. Retry once or twice (the provider handles need a GC to go away) and count a
# final failure so the trailer is honest.
function Dismount-Hive([string]$Mount, [string]$Label) {
    for ($try = 0; $try -lt 3; $try++) {
        [gc]::Collect(); [gc]::WaitForPendingFinalizers()
        & reg unload "HKU\$Mount" *> $null
        if ($LASTEXITCODE -eq 0) { return }
        Start-Sleep -Seconds 1
    }
    $script:failed++
    Write-Output "FAIL   ${Label}: reg unload HKU\$Mount failed - hive stays locked until reboot, that user's next logon will fail"
}

# NEVER reg-load an offline hive while a logon may be in flight. This script runs as SYSTEM at
# boot (installer stage 2 from its ONSTART task, and the QubesQuietDesktopGuard task at PT1M),
# and autologon is armed on every image we ship - so on a slow first boot (pending driver
# packages, or an AppVM's FIRST boot where the profile is still being created by copying
# C:\Users\Default\NTUSER.DAT) the autologon user's hive is not loaded yet at t+60s. Loading
# their NTUSER.DAT, or the Default hive it is being copied from, as SYSTEM at that moment makes
# Winlogon's LoadUserProfile find the file in use: temp profile, no usable shell - the symptom
# the harness has been attributing to a stale private volume. So: if autologon is armed, wait
# (bounded) until that user's hive is loaded by Winlogon before touching anything offline; if it
# never appears, SKIP the offline hives and say so loudly. Hives already under HKEY_USERS are
# written in place regardless - nothing is mounted for those.
$offlineSafe = $false
$wl = Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon' -ErrorAction SilentlyContinue
if ("$($wl.AutoAdminLogon)" -ne '1' -or -not $wl.DefaultUserName) {
    $offlineSafe = $true
    Write-Output 'ok     no autologon armed - no logon expected in flight, offline hives allowed'
} else {
    $acct = if ($wl.DefaultDomainName) { "$($wl.DefaultDomainName)\$($wl.DefaultUserName)" } else { "$($wl.DefaultUserName)" }
    $autoSid = $null
    try { $autoSid = ([System.Security.Principal.NTAccount]$acct).Translate([System.Security.Principal.SecurityIdentifier]).Value } catch { }
    if (-not $autoSid) {
        $script:failed++
        Write-Output "FAIL   autologon user '$acct' does not resolve to a SID - cannot tell whether a logon is in flight, offline hives SKIPPED"
    } else {
        $deadline = (Get-Date).AddSeconds(120)
        while (-not (Test-Path "Registry::HKEY_USERS\$autoSid") -and (Get-Date) -lt $deadline) { Start-Sleep -Seconds 5 }
        if (Test-Path "Registry::HKEY_USERS\$autoSid") {
            $offlineSafe = $true
            Write-Output "ok     autologon user '$acct' hive is loaded - logon complete, offline hives allowed"
        } else {
            $script:failed++
            Write-Output "FAIL   autologon user '$acct' ($autoSid) has no loaded hive after 120s - logon may still be in flight, offline hives SKIPPED this run"
        }
    }
}

$profileList = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList'
foreach ($prof in (Get-ChildItem $profileList -ErrorAction SilentlyContinue |
                   Where-Object { $_.PSChildName -match '^S-1-5-21-' })) {
    $sid  = $prof.PSChildName
    $path = (Get-ItemProperty $prof.PSPath -ErrorAction SilentlyContinue).ProfileImagePath
    if (Test-Path "Registry::HKEY_USERS\$sid") {
        Set-PerUserValues "Registry::HKEY_USERS\$sid" "profile $sid (loaded)"
    } elseif ($path -and (Test-Path "$path\NTUSER.DAT")) {
        if (-not $offlineSafe) { Write-Output "SKIP   profile $sid (offline): not touched, a logon may be in flight"; continue }
        $mount = 'QWTNG_' + $sid.Substring($sid.Length - 6)
        & reg load "HKU\$mount" "$path\NTUSER.DAT" *> $null
        if ($LASTEXITCODE -eq 0) {
            Set-PerUserValues "Registry::HKEY_USERS\$mount" "profile $sid (offline)"
            Dismount-Hive $mount "profile $sid (offline)"
        }
    }
}

if (Test-Path 'C:\Users\Default\NTUSER.DAT') {
    if (-not $offlineSafe) {
        Write-Output 'SKIP   default profile: not touched, a first logon may be copying it right now'
    } else {
        & reg load 'HKU\QWTNG_DEF' 'C:\Users\Default\NTUSER.DAT' *> $null
        if ($LASTEXITCODE -eq 0) {
            Set-PerUserValues 'Registry::HKEY_USERS\QWTNG_DEF' 'default profile'
            Dismount-Hive 'QWTNG_DEF' 'default profile'
        }
    }
}

Write-Output ""
Write-Output ("=== RESULT === changed=$script:changed failed=$script:failed")
if ($script:failed -gt 0) { exit 1 }
