# office-install.ps1 - runs IN THE WINDOWS QUBE as SYSTEM (dom0: qwt-ng office-install). Installs an Office volume product
# from the local source office-stage.sh built on the attached "OFFICE" volume. No network is used or needed:
# SourcePath is the volume, Version is pinned to the staged build, CDN fallback is off, updates are off,
# automatic activation is off. With no key the product installs unlicensed (activation is a separate step).
#   office-install-ltsc.ps1 [-Product ProPlus2024Volume] [-Language en-us] [-KeyFile <path>]   start the install
#   office-install-ltsc.ps1 -Status                                                       one STATUS block
# -KeyFile: a file on the template holding the 25-character key; it goes into the config as PIDKEY, and the
# key file and the config are deleted when the install ends (every AppVM inherits C:).
#   office-install-ltsc.ps1 -Cleanup                                                      remove the work folder after DONE
param([string]$Product = 'ProPlus2024Volume', [string]$Language = 'en-us', [string]$KeyFile = '', [switch]$Status, [switch]$Cleanup)
$ErrorActionPreference = 'Stop'
$work = 'C:\ProgramData\QubesOffice'
$cfg = Join-Path $work 'install.xml'
$exitFile = Join-Path $work 'setup-exit.txt'
if ($Cleanup) {
  # only after the batch has finished (it writes the exit file after deleting the key-bearing files): nothing of
  # the installer stays on C:, which every AppVM inherits
  if (-not (Test-Path $exitFile)) { 'RESULT REFUSE no exit file - the install has not finished'; exit 2 }
  # setup leaves the PIDKEY in plaintext in two places (measured 2026-12-10, run 4): the C2R scenario value
  # ProductKeys, readable by BUILTIN\Users and ALL APPLICATION PACKAGES, and its own install log in C:\Windows\Temp.
  # Neither is needed afterwards: with both deleted the licence and Word were unchanged.
  $scen = 'HKLM:\SOFTWARE\Microsoft\Office\ClickToRun\Scenario\INSTALL'
  Remove-ItemProperty -LiteralPath $scen -Name ProductKeys -EA SilentlyContinue
  $startFile = Join-Path $work 'started.txt'
  # a template installed before started.txt existed: every setup log in Temp is a candidate
  $since = if (Test-Path $startFile) { [DateTime]::ParseExact("$(Get-Content -LiteralPath $startFile -Raw)".Trim(), 'o', [Globalization.CultureInfo]::InvariantCulture, 'RoundtripKind') } else { [DateTime]::MinValue }
  $logs = @(Get-ChildItem "$env:windir\Temp" -Filter "$env:COMPUTERNAME-*.log" -File -EA SilentlyContinue | Where-Object { $_.CreationTimeUtc -ge $since })
  $removed = 0; $held = 0; $keyLike = 0
  foreach ($l in $logs) {
    try { Remove-Item -LiteralPath $l.FullName -Force -EA Stop; $removed++; continue } catch { $held++ }
    # the Click-to-Run service keeps its own log open (measured run 4b, "<name>b.log"): read it shared and count
    # anything shaped like a 25-character key, so a held log is accepted only when it holds none
    $fs = [IO.File]::Open($l.FullName, 'Open', 'Read', 'ReadWrite, Delete')
    try { $text = (New-Object IO.StreamReader($fs, $true)).ReadToEnd() } finally { $fs.Dispose() }
    $n = ([regex]::Matches($text, '\b[A-Z0-9]{5}(-[A-Z0-9]{5}){4}\b')).Count
    "STATUS held_log=$($l.Name) keylike=$n"; $keyLike += $n
  }
  $keyLeft = $null -ne (Get-ItemProperty -LiteralPath $scen -Name ProductKeys -EA SilentlyContinue)
  Remove-Item -LiteralPath $work -Recurse -Force
  "STATUS logs_removed=$removed logs_held=$held since=$($since.ToString('o'))"
  "RESULT CLEANED work_left=$(Test-Path $work) productkeys_left=$keyLeft keylike_left=$keyLike"; exit 0
}
New-Item -ItemType Directory -Path $work -Force | Out-Null
"NowUTC=$([DateTime]::UtcNow.ToString('o'))"
$vol = Get-Volume -FileSystemLabel 'OFFICE' -EA SilentlyContinue | Select-Object -First 1
if (-not $vol -or -not $vol.DriveLetter) {
  Get-Disk | ForEach-Object { "DISK $($_.Number) $($_.FriendlyName) bytes=$($_.Size) style=$($_.PartitionStyle) offline=$($_.IsOffline) ro=$($_.IsReadOnly)" }
  Get-Partition -EA SilentlyContinue | ForEach-Object { "PART disk=$($_.DiskNumber) #$($_.PartitionNumber) letter=$($_.DriveLetter) bytes=$($_.Size)" }
  Get-Volume | ForEach-Object { "VOL letter=$($_.DriveLetter) label=$($_.FileSystemLabel) fs=$($_.FileSystem) bytes=$($_.Size)" }
  'RESULT REFUSE no OFFICE volume with a drive letter'; exit 2
}
$root = "$($vol.DriveLetter):\"
$setup = Join-Path $root 'setup.exe'

if ($Status) {
  $p = Get-Process -Name setup -EA SilentlyContinue | Where-Object { $_.Path -like "$root*" }
  $word = Test-Path 'C:\Program Files\Microsoft Office\root\Office16\WINWORD.EXE'
  $c2r = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Office\ClickToRun\Configuration' -EA SilentlyContinue
  if ($c2r) { foreach ($n in 'ProductReleaseIds','VersionToReport','UpdateChannel','UpdatesEnabled') { "STATUS c2r.$n=$($c2r.$n)" } }
  $log = Get-ChildItem "$env:windir\Temp" -Filter '*.log' -EA SilentlyContinue | Where-Object { $_.LastWriteTime -gt (Get-Date).AddHours(-3) } |
    Sort-Object LastWriteTime | Select-Object -Last 1
  if ($log) { "STATUS log=$($log.FullName) bytes=$($log.Length)" }
  if ($p) { "RESULT RUNNING pids=$(@($p).Id -join ',')"; exit 0 }
  if (-not (Test-Path $exitFile)) {
    # the task is deleted last, after the exit file: task present and no exit file = setup has ended, batch still finishing
    if (Get-ScheduledTask -TaskName QubesOfficeInstall -EA SilentlyContinue) { 'RESULT RUNNING finishing'; exit 0 }
    'RESULT NOT-STARTED'; exit 0
  }
  $rc = "$(Get-Content -LiteralPath $exitFile -Raw)".Trim()
  $tailN = if ($rc -eq '0') { 4 } else { 60 }
  if ($log) { Get-Content -LiteralPath $log.FullName -Tail $tailN | ForEach-Object { "LOG $_" } }
  "STATUS config_left=$(Test-Path $cfg) task_left=$([bool](Get-ScheduledTask -TaskName QubesOfficeInstall -EA SilentlyContinue))"
  # licence state as NUMBERS from the licensing service, never ospp/slmgr text (both print sentences that are, or may be,
  # translated). Office's licensing ApplicationID is a GUID. LicenseStatus: 0 unlicensed 1 licensed 2 OOB grace 3 OOT grace
  # 4 non-genuine grace 5 notification 6 extended grace. The key's last five characters are not printed.
  # a failed query prints LIC ERROR (never count=0), and cannot stop the verdict line below
  try {
    $lic = @(Get-CimInstance SoftwareLicensingProduct -Filter "ApplicationID='0ff1ce15-a989-479d-af46-f275c6370663' AND PartialProductKey IS NOT NULL" -ErrorAction Stop)
    "LIC count=$($lic.Count)"
    foreach ($l in $lic) { "LIC id=$($l.ID) status=$($l.LicenseStatus) reason=0x$('{0:X8}' -f [uint32]$l.LicenseStatusReason) grace_min=$($l.GracePeriodRemaining) app_rearm=$($l.RemainingAppReArmCount) sku_rearm=$($l.RemainingSkuReArmCount)" }
  } catch { "LIC ERROR 0x$('{0:X8}' -f $_.Exception.HResult) $($_.FullyQualifiedErrorId)" }
  if ($rc -eq '0' -and $word) { "RESULT DONE setup_rc=$rc winword=True" } else { "RESULT FAILED setup_rc=$rc winword=$word" }
  exit 0
}

$sig = Get-AuthenticodeSignature -LiteralPath $setup
"setup.exe sig=$($sig.Status) signer=$($sig.SignerCertificate.Subject)"
if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch 'O=Microsoft Corporation') { 'RESULT REFUSE setup.exe signature'; exit 4 }
$meta = Get-Content -LiteralPath (Join-Path $root 'qubes-office.json') -Raw | ConvertFrom-Json
"staged channel=$($meta.channel) version=$($meta.version) lid=$($meta.lid) files=$($meta.files)"
$keyAttr = ''
if ($KeyFile) {
  if (-not (Test-Path -LiteralPath $KeyFile)) { 'RESULT REFUSE key file missing'; exit 2 }
  $k = (Get-Content -LiteralPath $KeyFile -Raw).Trim()
  if ($k -notmatch '^[A-Z0-9]{5}(-[A-Z0-9]{5}){4}$') { 'RESULT REFUSE key file is not a 25-character key'; exit 2 }
  $keyAttr = " PIDKEY=`"$k`""
}
Remove-Item -LiteralPath $exitFile, "$exitFile.tmp" -EA SilentlyContinue
# -Cleanup removes setup's logs created from this moment on
[DateTime]::UtcNow.ToString('o') | Set-Content -LiteralPath (Join-Path $work 'started.txt') -Encoding ascii
@"
<Configuration>
  <Add SourcePath="$root" OfficeClientEdition="64" Channel="$($meta.channel)" Version="$($meta.version)" AllowCdnFallback="FALSE">
    <Product ID="$Product"$keyAttr>
      <Language ID="$Language" />
      <ExcludeApp ID="OneDrive" />
    </Product>
  </Add>
  <Property Name="AUTOACTIVATE" Value="0" />
  <Updates Enabled="FALSE" />
  <Display Level="None" AcceptEULA="TRUE" />
</Configuration>
"@ | Set-Content -LiteralPath $cfg -Encoding ascii
(Get-Content -LiteralPath $cfg) -replace 'PIDKEY="[^"]*"', 'PIDKEY="(redacted)"'
# the task runs a small batch file (one short task action): setup, its exit code,
# then removal of the key-bearing config and the key file
$run = Join-Path $work 'run.cmd'
$lines = @('@echo off', "`"$setup`" /configure `"$cfg`"", ">`"$exitFile.tmp`" echo %errorlevel%", "del /q `"$cfg`"")
if ($KeyFile) { $lines += "del /q `"$KeyFile`"" }
# the exit file appears only after the key-bearing files are gone, so DONE implies they were removed
$lines += @("move /y `"$exitFile.tmp`" `"$exitFile`" >nul", 'schtasks.exe /Delete /TN QubesOfficeInstall /F')
$lines | Set-Content -LiteralPath $run -Encoding ascii
# the SYSTEM account by its SID (S-1-5-18): an account NAME is translated on some language editions
$pr = New-ScheduledTaskPrincipal -UserId 'S-1-5-18' -LogonType ServiceAccount -RunLevel Highest
Register-ScheduledTask -TaskName QubesOfficeInstall -Action (New-ScheduledTaskAction -Execute $env:ComSpec -Argument "/c `"$run`"") -Principal $pr -Force | Out-Null
Start-ScheduledTask -TaskName QubesOfficeInstall
"task principal=$((Get-ScheduledTask -TaskName QubesOfficeInstall).Principal.UserId)"
Start-Sleep -Seconds 5
$p = Get-Process -Name setup -EA SilentlyContinue | Where-Object { $_.Path -like "$root*" }
"RESULT STARTED pids=$(@($p).Id -join ',') at $([DateTime]::UtcNow.ToString('o'))"
if (-not $p -and -not (Test-Path $exitFile)) { 'RESULT FAILED not running after 5 s'; exit 5 }
