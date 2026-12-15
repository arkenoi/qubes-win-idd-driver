<#
.SYNOPSIS
    The setup window: explains what Qubes Windows Tools setup does, step by step, and shows its progress.

.DESCRIPTION
    install.cmd starts this (elevated, after its own argument parsing) instead of running Install-QwtImproved.ps1 in
    a console, whenever the install is interactive: not /auto, not /console, and not one of the /iddonly, /iddoff,
    /updatesonly maintenance modes. The window is a FRONT END ONLY. The installer itself is unchanged and runs as a
    separate process:
      - It is started hidden, with nothing piped to or from this window except a closed stdin (a closed stdin
        is what tells the installer that nobody can answer a console prompt). Closing or losing this window never
        stops or breaks the install, and the exit codes and the RESULT line are the installer's own.
      - Progress comes from the install log (C:\qwt-improved-install.log), which the installer writes line by line.
        The window reads only the `STEP <id>` lines (Write-QwtStep), the ERROR/FATAL level field and the
        `=== RESULT ===` JSON - never the wording of a message, so nothing here depends on the language or the
        prose of the log.
      - The autologon password typed here goes to the installer through its environment (QWT_AUTOLOGON_PW +
        -AutologonPasswordFromEnv, the channel install.cmd already uses), never on a command line.

    With no switches on install.cmd the window first shows the options. With switches (a script or the test
    harness), it starts at once and only shows progress: nothing here ever waits for a click before or during
    the install. The finish page waits for Close, as the console's `pause` did.

    Exit codes: the installer's own (0 done, 10 stage 1 done / restart needed, 1 failed, ...); 259 = the window was
    closed while the installer kept running; 1223 = cancelled on the options page, nothing was started;
    200 = this window could not open and the installer was NOT started (install.cmd then runs the console installer).
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Root,
    # install.cmd had no switches: show the options page first. Otherwise the switches are in QWT_ENGINE_ARGS.
    [switch]$Choose,
    # An unattended (/auto) install, owner 2026-12-14: «it should still show the progress, even if there are no
    # controls». The window starts nothing and offers no button: it follows the install log of a setup that runs
    # without it (install.cmd /auto beside its console run; at sign-in after each stage's power-off, the HKLM Run
    # value Set-BootResume arms - the resumed stage runs as SYSTEM in session 0, where no window can open).
    [switch]$Watch
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 1.0

$LogFile = 'C:\qwt-improved-install.log'
$Engine  = Join-Path $Root 'Install-QwtImproved.ps1'
$EngineArgs = [Environment]::GetEnvironmentVariable('QWT_ENGINE_ARGS')
if ($null -eq $EngineArgs) { $EngineArgs = '' }

try {
    if (-not [Environment]::UserInteractive) { exit 200 }
    if ((Get-Process -Id $PID).SessionId -eq 0) { exit 200 }
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
} catch { exit 200 }

# ---------------------------------------------------------------------------------------- what each step is
# The other half of Write-QwtStep's id list in Install-QwtImproved.ps1. An id the installer emits that is not here
# is shown under its id, never dropped.
$Steps = @{
    'verify'      = @('Checking the installation files', 'Every file on the install medium is checked against its SHA-256 checksum, so a damaged or incomplete copy is refused before anything changes.')
    'copy'        = @('Copying the installer', 'The verified files are copied to C:\qwt-improved-setup and checked again there. Setup runs from that copy, so the medium can be removed later.')
    'preflight'   = @('Checking this Windows', 'Setup checks the guest clock, any Qubes Windows Tools already installed and the boot disk. If the install could not finish safely, it stops here, before anything has changed.')
    'defender'    = @('Switching Microsoft Defender off', 'You asked for Defender to be switched off. Real-time protection is turned off and the change is read back. If Tamper Protection is on, setup stops and tells you how to turn it off.')
    'certs'       = @('Trusting the driver publishers', 'The certificates that signed the Qubes drivers are added to this machine''s certificate stores, so Windows installs the drivers without asking.')
    'testsigning' = @('Enabling test-signed drivers', 'These Qubes drivers are test-signed. Windows loads them only in test-signing mode, which starts at the next boot. That is why setup has two steps with a restart between them.')
    'autologon'   = @('Setting up automatic sign-in', 'A Qubes Windows qube must sign in by itself. Otherwise it stops at a sign-in screen that dom0 cannot show, and its apps cannot be started from the Qubes menu.')
    'stage1-done' = @('Step 1 finished', 'The machine is ready for the drivers. Restart the qube to continue.')
    'settle'      = @('Waiting for Windows to be ready', 'Setup waits until Windows has finished installing devices and no other installer is running. It does not start its own installer into a busy system.')
    'uninstall'   = @('Removing the previous version', 'An older Qubes Windows Tools is removed first, so none of its files stay behind the new version.')
    'msi'         = @('Installing Qubes Windows Tools', 'The Windows Installer package installs the Qubes services, the Xen paravirtual drivers and the GUI agent. This is the longest step.')
    'services'    = @('Starting the Qubes services', 'The Qubes services start one at a time, and each one is checked before the next starts.')
    # Owner 2026-12-15: «it stays on empty desktop for a while and goes dark THEN». The windows go first; black comes only
    # with the IDD step, about a minute later (56-60 s in both 1836 upgrade cells).
    'blackout'    = @('Windows disappear (expected)','The Qubes GUI agent is stopped while the display and network drivers are replaced. It stays stopped: until the qube starts again it shows NO windows in dom0, including this one. An empty desktop shows for about a minute, then the screen turns black when the display driver takes over. Both are expected.')
    'pvnet'       = @('Installing the network driver', 'The paravirtual network driver replaces the emulated network card. It takes over at the next start of the qube.')
    'idd'         = @('Installing the Qubes display driver', 'The Qubes display driver lets this qube''s resolution follow your dom0 windows. The emulated VGA adapter is switched off.')
    'tweaks'      = @('Adjusting applications', 'Browsers, Office and similar applications are set to draw in software. A qube has no GPU, and their GPU paths cause rendering glitches.')
    'kbdlayouts'  = @('Adding keyboard layouts', 'Keyboard layouts for the dom0 layouts Windows has none for are added, so typing in this qube follows the layout you use in dom0.')
    'desktop'     = @('Preparing the desktop', 'The idle lock screen is switched off, because dom0''s own screen lock protects this machine.')
    'tools'       = @('Applying Qubes settings', 'The Qubes services and tools get this release''s updated files and settings: command handlers, the notification proxy account, and the settings that take effect at the next start.')
    'updater'     = @('Installing the update agent', 'Windows updates in a Qubes qube are run by dom0, as for every other qube. This agent reports available updates to dom0 and installs them when dom0 asks.')
    'finish'      = @('Finishing', 'Setup records what it installed and writes its result.')
}
$Stage1Steps = @('verify', 'copy', 'preflight', 'defender', 'certs', 'testsigning', 'autologon', 'stage1-done')
$Stage2Steps = @('verify', 'copy', 'defender', 'settle', 'certs', 'kbdlayouts', 'tweaks', 'uninstall', 'msi', 'services', 'blackout', 'pvnet', 'idd', 'desktop', 'tools', 'updater', 'finish')

$Version = ''
try {
    $m = Get-Content -Raw -LiteralPath (Join-Path $Root 'MANIFEST.json') | ConvertFrom-Json
    $Version = "$($m.package_version)"
} catch { }
# The installer decides its stage the same way (Test-TestSigningActive); read here only to word the first page.
$TestSigningNow = $false
try {
    $sso = (Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control' -Name SystemStartOptions -ErrorAction Stop).SystemStartOptions
    $TestSigningNow = [bool]($sso -match 'TESTSIGNING')
} catch { }

$S = @{ Proc = $null; Offset = 0L; Partial = ''; StepIds = @(); Current = $null; Done = @{}; Rows = @{};
        Result = $null; LastError = ''; Finished = $false; Exit = 1223 }

# ---------------------------------------------------------------------------------------- the window
[System.Windows.Forms.Application]::EnableVisualStyles()
$font      = New-Object System.Drawing.Font('Segoe UI', 9)
$fontTitle = New-Object System.Drawing.Font('Segoe UI', 13, [System.Drawing.FontStyle]::Bold)
$fontStep  = New-Object System.Drawing.Font('Segoe UI', 10, [System.Drawing.FontStyle]::Bold)
$blue      = [System.Drawing.Color]::FromArgb(0x3A, 0x5F, 0x8F)

$form = New-Object System.Windows.Forms.Form
$form.Text = 'Qubes Windows Tools setup'
$form.Font = $font
$form.AutoScaleMode = [System.Windows.Forms.AutoScaleMode]::Dpi
# 720 x 500 client: it fits the 800 x 600 Basic Display Adapter a clean guest starts on, borders included.
$form.ClientSize = New-Object System.Drawing.Size(720, 500)
$form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedDialog
$form.MaximizeBox = $false
$form.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen

function New-Text([string]$Text, [int]$X, [int]$Y, [int]$W, [int]$H) {
    $l = New-Object System.Windows.Forms.Label
    $l.Text = $Text
    $l.Location = New-Object System.Drawing.Point($X, $Y)
    $l.Size = New-Object System.Drawing.Size($W, $H)
    return $l
}
function New-Panel {
    $p = New-Object System.Windows.Forms.Panel
    $p.Location = New-Object System.Drawing.Point(0, 64)
    $p.Size = New-Object System.Drawing.Size(720, 388)
    $p.Visible = $false
    $form.Controls.Add($p)
    return $p
}

$header = New-Object System.Windows.Forms.Panel
$header.Location = New-Object System.Drawing.Point(0, 0)
$header.Size = New-Object System.Drawing.Size(720, 64)
$header.BackColor = $blue
$hTitle = New-Text 'Qubes Windows Tools' 16 8 600 28
$hTitle.Font = $fontTitle
$hTitle.ForeColor = [System.Drawing.Color]::White
$hSub = New-Text $(if ($Version) { "Setup, version $Version" } else { 'Setup (version unknown: no MANIFEST.json beside the installer)' }) 18 38 600 20
$hSub.ForeColor = [System.Drawing.Color]::White
$header.Controls.AddRange(@($hTitle, $hSub))
$form.Controls.Add($header)

$btnMain = New-Object System.Windows.Forms.Button
$btnMain.Size = New-Object System.Drawing.Size(120, 28)
$btnMain.Location = New-Object System.Drawing.Point(584, 462)
$btnAlt = New-Object System.Windows.Forms.Button
$btnAlt.Size = New-Object System.Drawing.Size(150, 28)
$btnAlt.Location = New-Object System.Drawing.Point(426, 462)
$btnAlt.Visible = $false
$btnDetails = New-Object System.Windows.Forms.Button
$btnDetails.Size = New-Object System.Drawing.Size(110, 28)
$btnDetails.Location = New-Object System.Drawing.Point(16, 462)
$btnDetails.Text = 'Show details'
$btnDetails.Visible = $false
$form.Controls.AddRange(@($btnMain, $btnAlt, $btnDetails))

# --- options page --------------------------------------------------------------------------------
$pOpt = New-Panel
$intro = if ($TestSigningNow) {
    'Setup continues with step 2 of 2: it installs Qubes Windows Tools and the Qubes drivers. The choices you made in step 1 are remembered and apply again.'
} else {
    'Setup installs Qubes Windows Tools in two steps. Step 1 prepares Windows for the Qubes drivers. You then restart the qube, and step 2 installs the drivers and the tools. Every file is checked before it is used.'
}
$pOpt.Controls.Add((New-Text $(if ($TestSigningNow) { 'Custom install. The choices you made in step 1 are shown locked.' } else { 'Custom install: choose what setup installs and changes.' }) 20 12 680 50))
$chk = @{}
$y = 66
foreach ($o in @(
    @('idd',   $true,  'Qubes display driver (recommended)', 'Resolution follows the dom0 window. Unchecked: the emulated VGA adapter stays (/noidd).'),
    @('net',   $true,  'Paravirtual network driver', 'Faster networking than the emulated network card. Unchecked: /nonet.'),
    @('upd',   $true,  'Update agent: dom0 installs Windows updates', 'Unchecked: this qube reports no updates to dom0 (/noupdates).'),
    @('tweak', $true,  'Make applications draw in software', 'Avoids GPU rendering glitches in a qube, which has no GPU. Unchecked: /noapptweaks.'),
    @('def',   $false, 'Switch Microsoft Defender off', 'Turns real-time protection off and checks that it is off. Tamper Protection must be off first (/nodefender).'))) {
    $c = New-Object System.Windows.Forms.CheckBox
    $c.Text = $o[2]; $c.Checked = $o[1]; $c.AutoSize = $true
    $c.Location = New-Object System.Drawing.Point(24, $y)
    $pOpt.Controls.Add($c)
    $d = New-Text $o[3] 42 ($y + 20) 650 18
    $d.ForeColor = [System.Drawing.Color]::DimGray
    $pOpt.Controls.Add($d)
    $chk[$o[0]] = $c
    $y += 42
}
# Every install option a user configures is on this page (owner 2026-12-13). Not here: /nodisk, a diagnostic escape hatch
# (a suspected xenvbd fault) and the acceptance fixture's switch (ours-nopvdisk), never a user's configuration (owner
# 2026-12-13: "why would we want nopvdisk option at all"); /acceptpvdiskupgrade (ignored since 4.3.2); /reboot (acts only
# with /auto; this window ends with its own shut-down button); the repair modes /iddonly /iddoff /updatesonly; /auto, /console.
# Privacy (owner 2026-12-13): off unless ticked. One row of three, because the options page has no room for three more rows.
# Each box starts as the choice recorded by an earlier install (Set-QwtPrivacyDefaults, under the Qubes Tools key), and
# Install passes -ClearPrivacyChoices with the ticked ones: what the boxes show is what applies, and unticking undoes it.
$recorded = $null
try { $recorded = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Invisible Things Lab\Qubes Tools' -ErrorAction Stop } catch { }
foreach ($o in @(@('tele', 'Keep telemetry (DiagTrack)', 24, 'KeepTelemetry'), @('smweb', 'Start menu web search', 250, 'StartMenuWeb'),
                 @('nosm', 'Switch the Start menu off', 476, 'DisableStartMenu'))) {
    $c = New-Object System.Windows.Forms.CheckBox
    $c.Text = $o[1]; $c.Checked = ($recorded -and "$($recorded.($o[3]))" -eq '1'); $c.AutoSize = $true
    $c.Location = New-Object System.Drawing.Point($o[2], $y)
    $pOpt.Controls.Add($c)
    $chk[$o[0]] = $c
}
$d = New-Text 'Telemetry and the network of Start and Search are off unless ticked (/telemetry /startmenuweb /disablestartmenu).' 42 ($y + 20) 650 18
$d.ForeColor = [System.Drawing.Color]::DimGray
$pOpt.Controls.Add($d)
$y += 42
# The fourth privacy choice (owner 2026-12-13: «no guest-specific input methods»), on its own row: the page has room for one.
$c = New-Object System.Windows.Forms.CheckBox
$c.Text = 'Keep the touch keyboard, handwriting and voice typing'
$c.Checked = ($recorded -and "$($recorded.KeepInputPanel)" -eq '1'); $c.AutoSize = $true
$c.Location = New-Object System.Drawing.Point(24, $y)
$pOpt.Controls.Add($c)
$chk['inpanel'] = $c
$d = New-Text 'Keys come from dom0 in its layout; these are off and their speech and handwriting features removed unless ticked (/inputpanel).' 42 ($y + 20) 650 18
$d.ForeColor = [System.Drawing.Color]::DimGray
$pOpt.Controls.Add($d)
$y += 42
# Step 2: the switches step 1 recorded (C:\qwt-improved-stage1.json, written by the installer's Save-StageFlags) are
# restored by the installer whatever is passed now, and a carried "No..." switch has no positive form to override it.
# So each carried one is shown as it will apply, and locked. Same stamp rule as the installer's Restore-StageFlags:
# a record written by another package version is ignored by it, so it is ignored here too.
if ($TestSigningNow) {
    try {
        $rec = Get-Content -Raw -LiteralPath 'C:\qwt-improved-stage1.json' -ErrorAction Stop | ConvertFrom-Json
        if ("$($rec.package_version)" -eq $Version -and $Version) {
            foreach ($pair in @(@('idd', 'NoIddDriver', $false), @('net', 'NoPvNetwork', $false), @('upd', 'NoUpdaterAgent', $false),
                                @('tweak', 'NoAppTweaks', $false), @('def', 'DisableDefender', $true), @('tele', 'KeepTelemetry', $true),
                                @('smweb', 'StartMenuWeb', $true), @('nosm', 'DisableStartMenu', $true),
                                @('inpanel', 'KeepInputPanel', $true))) {
                $has = ($rec.PSObject.Properties.Name -contains $pair[1] -and $rec.($pair[1]))
                # A step 1 run with -ClearPrivacyChoices (the window always passes it) makes its record the WHOLE privacy
                # choice: step 2 clears what the registry holds and applies only the carried switches. So all four
                # privacy boxes come from the record then - an unticked one too, which the registry would re-tick.
                $wholeChoice = ($pair[0] -in 'tele', 'smweb', 'nosm', 'inpanel') -and
                               ($rec.PSObject.Properties.Name -contains 'ClearPrivacyChoices') -and $rec.ClearPrivacyChoices
                if ($has -or $wholeChoice) {
                    $chk[$pair[0]].Checked = $(if ($has) { $pair[2] } else { $false })
                    $chk[$pair[0]].Enabled = $false
                    $chk[$pair[0]].Text += ' - chosen in step 1'
                }
            }
        }
    } catch { }
}

# --- default / custom page -----------------------------------------------------------------------
# The first page (owner 2026-12-13: "make a default / custom options path as usual"). Default installs the options
# exactly as the Custom page starts them - the product defaults, a privacy choice recorded by an earlier install, and in
# step 2 what step 1 chose - so the two paths cannot disagree about what "default" is. Custom shows that page. The
# sign-in is asked on this page, because both paths need it.
$initial = @{}
foreach ($k in $chk.Keys) { $initial[$k] = $chk[$k].Checked }
$productDefault = @{ idd = $true; net = $true; upd = $true; tweak = $true; def = $false; tele = $false; smweb = $false; nosm = $false; inpanel = $false }
$kept = @($chk.Keys | Sort-Object | Where-Object { $initial[$_] -ne $productDefault[$_] } |
          ForEach-Object { ($chk[$_].Text -replace ' - chosen in step 1$', '') + $(if ($initial[$_]) { '' } else { ': no' }) })
$pMode = New-Panel
$pMode.Controls.Add((New-Text $intro 20 12 680 50))
$rbDefault = New-Object System.Windows.Forms.RadioButton
$rbDefault.Text = 'Default (recommended)'; $rbDefault.Checked = $true; $rbDefault.AutoSize = $true
$rbDefault.Location = New-Object System.Drawing.Point(24, 70)
$pMode.Controls.Add($rbDefault)
$dDef = if ($kept.Count) {
    # Never a sentence the kept choices contradict ("Defender stays on" over a step-1 /nodefender): the recommended set
    # is named in brackets, and what applies instead follows it.
    'The recommended options (the Qubes drivers and the update agent, software drawing, Microsoft Defender on, telemetry, the network of Start and Search, and the touch keyboard and voice typing off), except what an earlier choice keeps: ' + ($kept -join '; ') + '.'
} else {
    'The Qubes display, network and disk drivers and the update agent; applications draw in software; Microsoft Defender stays on; telemetry, the network of Start and Search, and the touch keyboard and voice typing are off.'
}
# 80 px: room for the bracket and several kept choices - the disclosure is what this label is for, so it must not clip.
$t = New-Text $dDef 42 92 650 80
$t.ForeColor = [System.Drawing.Color]::DimGray
$pMode.Controls.Add($t)
$rbCustom = New-Object System.Windows.Forms.RadioButton
$rbCustom.Text = 'Custom'; $rbCustom.AutoSize = $true
$rbCustom.Location = New-Object System.Drawing.Point(24, 178)
$pMode.Controls.Add($rbCustom)
$t = New-Text 'Choose each option: the drivers, the update agent, Microsoft Defender, telemetry and the Start menu.' 42 200 650 36
$t.ForeColor = [System.Drawing.Color]::DimGray
$pMode.Controls.Add($t)
$installText = $(if ($TestSigningNow) { 'Continue' } else { 'Install' })
$rbCustom.Add_CheckedChanged({ $btnMain.Text = $(if ($rbCustom.Checked) { 'Next' } else { $installText }) })
$y = 250

$user = ''
try { $cs = (Get-CimInstance Win32_ComputerSystem -ErrorAction Stop).UserName; if ($cs) { $user = $cs.Split('\')[-1] } } catch { }
$chkAl = New-Object System.Windows.Forms.CheckBox
$chkAl.Text = $(if ($user) { "Sign in automatically as '$user' (recommended)" } else { 'Sign in automatically (recommended)' })
$chkAl.Checked = $true; $chkAl.AutoSize = $true
$chkAl.Location = New-Object System.Drawing.Point(24, ($y + 4))
$pMode.Controls.Add($chkAl)
$pMode.Controls.Add((New-Text 'Windows password:' 42 ($y + 33) 120 20))
$pw = New-Object System.Windows.Forms.TextBox
$pw.UseSystemPasswordChar = $true
$pw.Location = New-Object System.Drawing.Point(166, ($y + 30))
$pw.Size = New-Object System.Drawing.Size(200, 22)
$pMode.Controls.Add($pw)
$pwHint = New-Text 'Leave it empty if the account has no password. Setup checks the password before it stores it.' 380 ($y + 26) 320 36
$pwHint.ForeColor = [System.Drawing.Color]::DimGray
$pMode.Controls.Add($pwHint)
$chkAl.Add_CheckedChanged({ $pw.Enabled = $chkAl.Checked })

# --- progress page -------------------------------------------------------------------------------
$pRun = New-Panel
$list = New-Object System.Windows.Forms.Panel
$list.Location = New-Object System.Drawing.Point(16, 12)
$list.Size = New-Object System.Drawing.Size(250, 370)
$list.AutoScroll = $true
$pRun.Controls.Add($list)
$curTitle = New-Text 'Starting setup' 284 12 420 24
$curTitle.Font = $fontStep
$pRun.Controls.Add($curTitle)
$curText = New-Text 'Setup is starting.' 284 40 420 100
$pRun.Controls.Add($curText)
$warn = New-Text '' 284 144 420 64
$warn.BackColor = [System.Drawing.Color]::FromArgb(0xFF, 0xF4, 0xCE)
$warn.Padding = New-Object System.Windows.Forms.Padding(6)
$warn.Visible = $false
$pRun.Controls.Add($warn)
$bar = New-Object System.Windows.Forms.ProgressBar
$bar.Location = New-Object System.Drawing.Point(284, 220)
$bar.Size = New-Object System.Drawing.Size(420, 18)
$bar.Maximum = 100
$pRun.Controls.Add($bar)
$where = New-Text "Everything setup does is written to $LogFile." 284 246 420 34
$where.ForeColor = [System.Drawing.Color]::DimGray
$pRun.Controls.Add($where)
$details = New-Object System.Windows.Forms.TextBox
$details.Multiline = $true; $details.ReadOnly = $true; $details.WordWrap = $false
$details.ScrollBars = [System.Windows.Forms.ScrollBars]::Both
$details.Font = New-Object System.Drawing.Font('Consolas', 8)
$details.Location = New-Object System.Drawing.Point(16, 12)
$details.Size = New-Object System.Drawing.Size(688, 370)
$details.Visible = $false
$pRun.Controls.Add($details)

# --- finish page ---------------------------------------------------------------------------------
$pEnd = New-Panel
$endTitle = New-Text '' 20 16 680 28
$endTitle.Font = $fontTitle
$pEnd.Controls.Add($endTitle)
$endText = New-Text '' 20 54 680 320
$pEnd.Controls.Add($endText)

function Show-QwtPage([System.Windows.Forms.Panel]$Page) {
    foreach ($p in @($pMode, $pOpt, $pRun, $pEnd)) { $p.Visible = ($p -eq $Page) }
}

# --------------------------------------------------------------------------------------- progress
function Set-QwtStepState {
    # The planned step list (one per stage). Steps already done stay done.
    param([string[]]$Ids)
    $list.Controls.Clear()
    $S.Rows = @{}
    $y = 0
    foreach ($id in $Ids) {
        $l = New-Text '' 0 $y 232 20
        $list.Controls.Add($l)
        $S.Rows[$id] = $l
        $y += 21   # 17 stage-2 rows end at 356 px inside the 370 px list (22 overflowed it into a scrollbar)
    }
    $S.StepIds = @($Ids)
}
function Enter-QwtStep([string]$Id) {
    if ($S.Current -and $S.Current -ne $Id) { $S.Done[$S.Current] = $true }
    # An id outside the planned list is appended, never dropped.
    if ($S.StepIds -notcontains $Id) { Set-QwtStepState (@($S.StepIds) + $Id) }
    # The blackout interrupts whichever step runs now - it is not a fixed place in the sequence. An in-place upgrade
    # blacks out BEFORE the MSI (Install-QwtImproved.ps1, the in-place branch); the GUI-QUIESCE block's own warning comes
    # after the services, only when a watchdog is running then (a fresh install holds it and logs no blackout at all).
    # At its planned place an upgrade's last visible screen marked 'Installing Qubes Windows Tools' as not needed
    # (captured on win11r-up 2026-12-15): it is moved to just after the current step, so what is still to come
    # stays shown as still to come.
    if ($Id -eq 'blackout' -and $S.Current -and $S.Current -ne $Id) {
        $rest = @($S.StepIds | Where-Object { $_ -ne $Id })
        $ci = [array]::IndexOf([object[]]$rest, $S.Current)
        $after = @()
        if ($ci + 1 -lt $rest.Count) { $after = @($rest[($ci + 1)..($rest.Count - 1)]) }
        Set-QwtStepState (@($rest[0..$ci]) + @($Id) + $after)
    }
    $S.Current = $Id
    $at = [array]::IndexOf([object[]]$S.StepIds, $Id)
    for ($i = 0; $i -lt $S.StepIds.Count; $i++) {
        $k = $S.StepIds[$i]
        $row = $S.Rows[$k]
        $name = if ($Steps.ContainsKey($k)) { $Steps[$k][0] } else { $k }
        $row.Font = $font
        if ($k -eq $Id) {
            $row.Text = [string][char]0x25B6 + ' ' + $name; $row.ForeColor = [System.Drawing.Color]::Black; $row.Font = $fontStep
        } elseif ($S.Done.ContainsKey($k)) {
            $row.Text = [string][char]0x2713 + ' ' + $name; $row.ForeColor = [System.Drawing.Color]::DarkGreen
        } elseif ($i -lt $at) {
            # Passed over without being entered: not needed on this guest (no older version to remove, Defender not asked for).
            # Shown as '- name' in grey: a '(not needed)' suffix was clipped by the list's width.
            $row.Text = '  - ' + $name; $row.ForeColor = [System.Drawing.Color]::Silver
        } else {
            $row.Text = '    ' + $name; $row.ForeColor = [System.Drawing.Color]::Gray
        }
    }
    if ($Steps.ContainsKey($Id)) { $curTitle.Text = $Steps[$Id][0]; $curText.Text = $Steps[$Id][1] }
    else { $curTitle.Text = $Id; $curText.Text = '' }
    $warn.Visible = ($Id -eq 'blackout')
    if ($Id -eq 'blackout') {
        $warn.Text = 'This window disappears from dom0 in a few seconds and does not come back. The qube shows windows again at its next start. Nothing has crashed; setup finishes by itself. Do not run it again.'
    }
    if ($at -ge 0 -and $S.StepIds.Count -gt 0) { $bar.Value = [int][Math]::Min(100, [Math]::Floor(100 * $at / $S.StepIds.Count)) }
}

function Read-QwtLogTail {
    # Lines appended since $S.Offset. FileShare.ReadWrite|Delete: the installer appends while this reads.
    if (-not (Test-Path -LiteralPath $LogFile)) { return @() }
    $fs = $null
    $text = ''
    try {
        $fs = New-Object System.IO.FileStream($LogFile, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read,
                                              ([System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete))
        if ($fs.Length -lt $S.Offset) { $S.Offset = 0L }
        [void]$fs.Seek($S.Offset, [System.IO.SeekOrigin]::Begin)
        $buf = New-Object byte[] ([int]($fs.Length - $S.Offset))
        $n = $fs.Read($buf, 0, $buf.Length)
        $S.Offset += $n
        $text = $S.Partial + [Text.Encoding]::UTF8.GetString($buf, 0, $n)
    } catch { return @() } finally { if ($fs) { $fs.Dispose() } }
    $parts = @($text -split "`r?`n")
    $S.Partial = $parts[-1]
    if ($parts.Count -le 1) { return @() }
    return $parts[0..($parts.Count - 2)]
}

function Get-QwtGuiResult([string]$Line) {
    try { return ($Line.Substring($Line.IndexOf('{')) | ConvertFrom-Json) } catch { return $null }
}

function Start-QwtEngine {
    param([string]$Arguments, [string]$Password)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$Engine`"$Arguments"
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    # A closed stdin is how the installer learns that nobody can answer its console prompt: with no password
    # given it then tries an empty one at once (as with nobody at the console) instead of waiting two minutes.
    $psi.RedirectStandardInput = $true
    $psi.WorkingDirectory = $Root
    if ($Password) { $psi.EnvironmentVariables['QWT_AUTOLOGON_PW'] = $Password }
    # The installer records which front end started it (RESULT detail.frontend): the window and the console
    # leave the same log otherwise, so only this says which one a user actually got.
    $psi.EnvironmentVariables['QWT_FRONTEND'] = 'window'
    $S.Offset = 0L
    if (Test-Path -LiteralPath $LogFile) { $S.Offset = (Get-Item -LiteralPath $LogFile).Length }
    $S.Proc = [System.Diagnostics.Process]::Start($psi)
    $S.Proc.StandardInput.Close()
    # The password has gone to the child; nothing in this process keeps it.
    [Environment]::SetEnvironmentVariable('QWT_AUTOLOGON_PW', $null)
    $S.Exit = 259
    $btnMain.Text = 'Close'
    $btnDetails.Visible = $true
    $form.AcceptButton = $null
    Show-QwtPage $pRun
    Set-QwtStepState $(if ($TestSigningNow) { $Stage2Steps } else { $Stage1Steps })
    Enter-QwtStep 'verify'
    $timer.Start()
}

function Show-QwtFinish([int]$Code) {
    $timer.Stop()
    $S.Finished = $true
    $S.Exit = $Code
    if ($S.Current) { $S.Done[$S.Current] = $true }
    $r = $S.Result
    $err = ''
    if ($r -and $r.error) { $err = "$($r.error)" } elseif ($S.LastError) { $err = $S.LastError }
    if ($Code -eq 0) {
        $bar.Value = 100
        $endTitle.Text = 'Qubes Windows Tools is installed'
        $endTitle.ForeColor = [System.Drawing.Color]::DarkGreen
        $t = 'Setup finished. The paravirtual drivers take over from the emulated disk and network card at the next start of this qube.'
        if ($r -and $r.reboot_needed) { $t += "`r`n`r`nRestart the qube to finish: shut it down, then start it again from the Qube Manager." }
        $t += "`r`n`r`nThe full record is in $LogFile."
        $endText.Text = $t
    } elseif ($Code -eq 10) {
        $endTitle.Text = 'Step 1 of 2 is done - restart the qube'
        $endTitle.ForeColor = $blue
        $endText.Text = ("Windows loads the Qubes drivers only after a restart.`r`n`r`n" +
            "1. Shut this qube down: the button below, or the Qube Manager. On Qubes a Windows restart from inside the guest turns the qube off, so it is started again by you.`r`n`r`n" +
            "2. Start the qube again from the Qube Manager.`r`n`r`n" +
            "3. Run setup again from the same medium. It continues with step 2, and your choices are remembered.`r`n`r`n" +
            "The full record is in $LogFile.")
        $btnAlt.Text = 'Shut down now'
        $btnAlt.Visible = $true
    } else {
        $endTitle.Text = 'Setup did not finish'
        $endTitle.ForeColor = [System.Drawing.Color]::DarkRed
        $t = "Setup stopped (code $Code)."
        if ($err) { $t += "`r`n`r`nReason:`r`n$err" }
        $t += "`r`n`r`nThe full record is in $LogFile."
        $endText.Text = $t
    }
    if (-not $details.Visible) { Show-QwtPage $pEnd }
}

function Invoke-QwtLogLines([object[]]$Lines) {
    foreach ($line in $Lines) {
        $details.AppendText($line + "`r`n")
        if ($line -match '\[INFO\] STEP ([a-z0-9-]+)\s*$') {
            $id = $Matches[1]
            if ($id -eq 'stage1' -or $id -eq 'stage2') {
                # The installer names its stage after verify/copy; the planned list follows it, done steps stay done.
                $want = $(if ($id -eq 'stage1') { $Stage1Steps } else { $Stage2Steps })
                if (($S.StepIds -join ',') -ne ($want -join ',')) { Set-QwtStepState $want; if ($S.Current) { Enter-QwtStep $S.Current } }
                continue
            }
            Enter-QwtStep $id
        } elseif ($line -match '^=== RESULT === ') {
            $S.Result = Get-QwtGuiResult $line
        } elseif ($line -match '^\S+ \S+ \[(ERROR|FATAL)\] (.*)$') {
            $S.LastError = $Matches[2]
        }
    }
}

function Start-QwtWatch {
    $btnMain.Visible = $false
    Show-QwtPage $pRun
    Set-QwtStepState $(if ($TestSigningNow) { $Stage2Steps } else { $Stage1Steps })
    # The lines this stage has already written, so its done steps show as done: from just after the log's last
    # RESULT line, which ended the EARLIER stage (this window is started again at each sign-in). Stage 2 repeats
    # verify, copy and certs, so replaying stage 1's lines would show those done before they ran.
    $S.Offset = 0L
    try {
        $fs = New-Object System.IO.FileStream($LogFile, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read,
                                              ([System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete))
        try { $buf = New-Object byte[] ([int]$fs.Length); [void]$fs.Read($buf, 0, $buf.Length) } finally { $fs.Dispose() }
        $t = [Text.Encoding]::UTF8.GetString($buf)
        # At a line's start only, as the watcher matches it: a child script's trailer (autologon, notifications ...)
        # is logged too, behind Write-Log's timestamp, in the middle of a stage.
        $i = $t.LastIndexOf("`n=== RESULT === ")
        if ($i -ge 0) { $j = $t.IndexOf("`n", $i + 1); if ($j -ge 0) { $S.Offset = [long][Text.Encoding]::UTF8.GetByteCount($t.Substring(0, $j + 1)) } }
    } catch { $S.Offset = 0L }
    Invoke-QwtLogLines @(Read-QwtLogTail)
    $S.Result = $null
    $timer.Start()
}
function Show-QwtWatchEnd {
    $r = $S.Result
    # The installer's stage names (Result.stage): stage1-prepare and stage2-uninstall-reboot end with a power-off
    # under -Auto, which dom0 (qwt-ng create, or the harness) follows with a start; stage2-install is the last.
    if ($r.ok -and "$($r.stage)" -ne 'stage2-install') {
        $timer.Stop()
        $S.Finished = $true
        $endTitle.Text = 'This step is done - the qube turns off and starts again'
        $endTitle.ForeColor = $blue
        $endText.Text = "Setup continues by itself after the restart, and a new setup window opens at the next sign-in.`r`n`r`nThe full record is in $LogFile."
        Show-QwtPage $pEnd
    } else {
        Show-QwtFinish $(if ($r.ok) { 0 } else { 1 })
    }
}

$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 500
$timer.Add_Tick({
    Invoke-QwtLogLines @(Read-QwtLogTail)
    if ($Watch -and $S.Result -and -not $S.Finished) { Show-QwtWatchEnd }
    if ($S.Proc -and $S.Proc.HasExited) {
        Invoke-QwtLogLines @(Read-QwtLogTail)   # the RESULT line can land in the same tick as the exit
        Show-QwtFinish $S.Proc.ExitCode
    }
})

$btnDetails.Add_Click({
    $details.Visible = -not $details.Visible
    $btnDetails.Text = $(if ($details.Visible) { 'Hide details' } else { 'Show details' })
    if ($details.Visible) {
        if ($S.Finished) { Show-QwtPage $pRun }
        $details.BringToFront()
        $details.SelectionStart = $details.TextLength
        $details.ScrollToCaret()
    } elseif ($S.Finished) { Show-QwtPage $pEnd }
})
$btnAlt.Add_Click({
    if (-not $S.Proc -and $pOpt.Visible) {   # Back, from the Custom page to the first page
        Show-QwtPage $pMode
        $btnAlt.Visible = $false
        $btnMain.Text = 'Next'
        return
    }
    if ($S.Exit -eq 10) {
        & (Join-Path $env:SystemRoot 'System32\shutdown.exe') /s /t 0
        $form.Close()
    }
})
$btnMain.Add_Click({
    if (-not $S.Proc) {
        if ($pMode.Visible) {
            if ($rbCustom.Checked) {
                Show-QwtPage $pOpt
                $btnMain.Text = $installText
                $btnAlt.Text = 'Back'; $btnAlt.Visible = $true
                return
            }
            # Default: the boxes as the Custom page starts them, whatever a visit to it changed.
            foreach ($k in $initial.Keys) { $chk[$k].Checked = $initial[$k] }
        }
        $btnAlt.Visible = $false
        # The installer's switches, from the boxes.
        $a = ''
        if (-not $chk['idd'].Checked)   { $a += ' -NoIddDriver' }
        if (-not $chk['net'].Checked)   { $a += ' -NoPvNetwork' }
        if (-not $chk['upd'].Checked)   { $a += ' -NoUpdaterAgent' }
        if (-not $chk['tweak'].Checked) { $a += ' -NoAppTweaks' }
        if ($chk['def'].Checked)        { $a += ' -DisableDefender' }
        if ($chk['tele'].Checked)       { $a += ' -KeepTelemetry' }
        if ($chk['smweb'].Checked)      { $a += ' -StartMenuWeb' }
        if ($chk['nosm'].Checked)       { $a += ' -DisableStartMenu' }
        if ($chk['inpanel'].Checked)    { $a += ' -KeepInputPanel' }
        $a += ' -ClearPrivacyChoices'   # the four boxes are the whole privacy choice (they started from the record)
        $pass = $null
        if (-not $chkAl.Checked) { $a += ' -NoAutologon' }
        elseif ($pw.Text.Length -gt 0) { $a += ' -AutologonPasswordFromEnv'; $pass = $pw.Text }
        # An empty box passes nothing: the installer then tries an empty password, as for a console nobody answers.
        # A typed password is checked before it is stored, and a wrong one stops step 1 with the reason.
        $pw.Text = ''
        Start-QwtEngine -Arguments $a -Password $pass
        return
    }
    $form.Close()
})
$form.Add_FormClosing({
    param($sender, $e)
    if ($S.Proc -and -not $S.Proc.HasExited) {
        $ans = [System.Windows.Forms.MessageBox]::Show(
            "Setup keeps running in the background if you close this window. Its progress stays in $LogFile.`r`n`r`nClose the window?",
            'Qubes Windows Tools setup', [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Question)
        if ($ans -ne [System.Windows.Forms.DialogResult]::Yes) { $e.Cancel = $true }
    }
})

if ($Watch) {
    # No button: the window's own close only closes it ($S.Proc is never set, so FormClosing never asks and a
    # shutdown is never held).
    $form.Add_Shown({ Start-QwtWatch })
} elseif ($Choose) {
    $btnMain.Text = $installText
    Show-QwtPage $pMode
    $form.AcceptButton = $btnMain
} else {
    # Switches were given: no options page and no click before the install. Started once the window is up.
    $form.Add_Shown({ Start-QwtEngine -Arguments " $EngineArgs" -Password $null })
}
[void]$form.ShowDialog()
exit $S.Exit
