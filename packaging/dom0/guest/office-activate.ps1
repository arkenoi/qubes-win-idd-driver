# office-activate.ps1 - runs IN THE WINDOWS QUBE as SYSTEM (dom0: qwt-ng office-activate / office-confirm).
# Office volume licensing with a MAK, OFFLINE: no network is used. Office 2016 and later license through the
# Windows Software Protection service, so everything here goes through its CIM classes
# (SoftwareLicensingService, SoftwareLicensingProduct; Microsoft Learn, sppwmi) and prints NUMBERS, never the
# text of slmgr or ospp.vbs (both print sentences that are, or may be, translated).
#   office-activate.ps1 -KeyFile <path>                          install the key, print the installation ID
#   office-activate.ps1 -Partial <5> -ConfirmationId <digits>    deposit the confirmation ID
#   office-activate.ps1 -Status                                  the Office licences with a key installed
#   office-activate.ps1 -Online [-Partial <5>]                   activate the installed key over the network
#                                                                (owner 2026-12-14: «make a command»; the qube needs a netvm)
# -KeyFile: the file holding the 25-character key. It is read and DELETED before anything else happens, so the
# key is never on a command line and does not stay on C: (a template's C: is inherited by every AppVM).
# Output: "IID <digits>", "LIC partial=<5> status=<n> reason=0x<hex> grace_min=<n>", and one "RESULT ..." line.
# LicenseStatus: 0 unlicensed, 1 licensed, 2 OOB grace, 3 OOT grace, 4 non-genuine grace, 5 notification, 6 extended grace.
param([string]$KeyFile = '', [string]$Partial = '', [string]$ConfirmationId = '', [switch]$Status, [switch]$Online)
$ErrorActionPreference = 'Stop'
$OfficeApp = '0ff1ce15-a989-479d-af46-f275c6370663'

function Get-OfficeProduct([string]$Last5) {
  # The Office product whose installed key ends in $Last5. A key is ours by its last five characters, which is
  # what PartialProductKey holds; nothing is matched by a product's name or description.
  @(Get-CimInstance SoftwareLicensingProduct -Filter "ApplicationID='$OfficeApp' AND PartialProductKey='$Last5'")
}
function Write-Lic($p) {
  "LIC partial=$($p.PartialProductKey) status=$($p.LicenseStatus) reason=0x$('{0:X8}' -f [uint32]$p.LicenseStatusReason) grace_min=$($p.GracePeriodRemaining)"
}
function Get-HResult($e) {
  # A failed CIM method throws a CimException whose own HResult is the generic 0x80131500; the licensing service's
  # code is in its ErrorData (error_Code; measured 2026-12-11: 0xC004F04D for a confirmation ID that does not fit).
  $x = $e.Exception
  if ($x.PSObject.Properties['ErrorData'] -and $x.ErrorData) {
    $c = $x.ErrorData.CimInstanceProperties['error_Code']
    if ($c -and $null -ne $c.Value) { return '0x{0:X8}' -f [uint32]$c.Value }
  }
  '0x{0:X8}' -f $x.HResult
}

try {
  if ($Status) {
    $all = @(Get-CimInstance SoftwareLicensingProduct -Filter "ApplicationID='$OfficeApp' AND PartialProductKey IS NOT NULL")
    foreach ($p in $all) { Write-Lic $p }
    "RESULT STATUS count=$($all.Count)"; exit 0
  }

  if ($Online) {
    # The key office-activate installed, activated by the licensing service itself (SoftwareLicensingProduct.Activate,
    # Learn sppwmi); the verdict is the LicenseStatus read back, never a message.
    if ($Partial -and $Partial -notmatch '^[A-Z0-9]{5}$') { 'RESULT REFUSE -Partial must be the key''s last five characters'; exit 2 }
    $p = @(Get-CimInstance SoftwareLicensingProduct -Filter "ApplicationID='$OfficeApp' AND PartialProductKey IS NOT NULL")
    if ($Partial) { $p = @($p | Where-Object { $_.PartialProductKey -eq $Partial }) }
    if ($p.Count -ne 1) { "RESULT FAILED $($p.Count) Office licences hold a key$(if ($Partial) { " ending $Partial" }) (install one with office-activate; several: name it by its last five)"; exit 5 }
    if ($p[0].LicenseStatus -eq 1) { Write-Lic $p[0]; "RESULT LICENSED partial=$($p[0].PartialProductKey) (already)"; exit 0 }
    # The network comes up after the qube starts: wait for a default route, then let Activate say what it found.
    $route = $null
    for ($i = 0; $i -lt 36 -and -not $route; $i++) {
      $route = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -EA SilentlyContinue | Select-Object -First 1
      if (-not $route) { Start-Sleep -Seconds 5 }
    }
    if (-not $route) { 'RESULT FAILED no network in the qube after 3 min (no default route): give it a netvm'; exit 8 }
    try { Invoke-CimMethod -InputObject $p[0] -MethodName Activate | Out-Null }
    catch { Write-Lic $p[0]; "RESULT FAILED Activate $(Get-HResult $_)"; exit 4 }
    Invoke-CimMethod -InputObject (Get-CimInstance SoftwareLicensingService) -MethodName RefreshLicenseStatus | Out-Null
    $p = @(Get-OfficeProduct $p[0].PartialProductKey)
    Write-Lic $p[0]
    if ($p[0].LicenseStatus -eq 1) { "RESULT LICENSED partial=$($p[0].PartialProductKey)"; exit 0 }
    "RESULT FAILED Activate returned, but status is $($p[0].LicenseStatus)"; exit 7
  }

  if ($KeyFile) {
    if (-not (Test-Path -LiteralPath $KeyFile)) { 'RESULT REFUSE key file missing'; exit 2 }
    $k = "$(Get-Content -LiteralPath $KeyFile -Raw)".Trim().ToUpperInvariant()
    Remove-Item -LiteralPath $KeyFile -Force
    if (Test-Path -LiteralPath $KeyFile) { 'RESULT FAILED the key file could not be deleted'; exit 3 }
    if ($k -notmatch '^[A-Z0-9]{5}(-[A-Z0-9]{5}){4}$') { 'RESULT REFUSE the key file does not hold a 25-character key'; exit 2 }
    $svc = Get-CimInstance SoftwareLicensingService
    try { Invoke-CimMethod -InputObject $svc -MethodName InstallProductKey -Arguments @{ ProductKey = $k } | Out-Null }
    catch { "RESULT FAILED InstallProductKey $(Get-HResult $_)"; exit 4 }
    $last5 = $k.Substring($k.Length - 5)
    $k = $null
    Invoke-CimMethod -InputObject $svc -MethodName RefreshLicenseStatus | Out-Null
    $p = @(Get-OfficeProduct $last5)
    if ($p.Count -ne 1) { "RESULT FAILED the key was accepted but $($p.Count) Office licences carry it (an Office key? Office installed?)"; exit 5 }
    Write-Lic $p[0]
    if ($p[0].LicenseStatus -eq 1) { "RESULT LICENSED partial=$last5"; exit 0 }
    $iid = "$($p[0].OfflineInstallationId)"
    if ($iid -notmatch '^[0-9]+$') { "RESULT FAILED no offline installation ID (length $($iid.Length))"; exit 6 }
    "IID $iid"
    "RESULT IID partial=$last5"; exit 0
  }

  if ($ConfirmationId) {
    if ($Partial -notmatch '^[A-Z0-9]{5}$') { 'RESULT REFUSE -Partial must be the key''s last five characters'; exit 2 }
    if ($ConfirmationId -notmatch '^[0-9]{48}$') { 'RESULT REFUSE the confirmation ID must be 48 digits'; exit 2 }
    $p = @(Get-OfficeProduct $Partial)
    if ($p.Count -ne 1) { "RESULT FAILED $($p.Count) Office licences carry a key ending $Partial"; exit 5 }
    if ($p[0].LicenseStatus -eq 1) { Write-Lic $p[0]; "RESULT LICENSED partial=$Partial (already)"; exit 0 }
    $iid = "$($p[0].OfflineInstallationId)"
    try {
      $r = Invoke-CimMethod -InputObject $p[0] -MethodName DepositOfflineConfirmationId -Arguments @{ InstallationId = $iid; ConfirmationId = $ConfirmationId }
      if ($r.ReturnValue -ne 0) { "RESULT FAILED DepositOfflineConfirmationId 0x$('{0:X8}' -f [uint32]$r.ReturnValue)"; exit 4 }
    } catch { "RESULT FAILED DepositOfflineConfirmationId $(Get-HResult $_)"; exit 4 }
    Invoke-CimMethod -InputObject (Get-CimInstance SoftwareLicensingService) -MethodName RefreshLicenseStatus | Out-Null
    $p = @(Get-OfficeProduct $Partial)
    Write-Lic $p[0]
    if ($p[0].LicenseStatus -eq 1) { "RESULT LICENSED partial=$Partial"; exit 0 }
    "RESULT FAILED deposited, but status is $($p[0].LicenseStatus)"; exit 7
  }
  'RESULT REFUSE give -KeyFile, -ConfirmationId with -Partial, -Online, or -Status'; exit 2
} catch { "RESULT FAILED $(Get-HResult $_) $($_.FullyQualifiedErrorId)"; exit 1 }
