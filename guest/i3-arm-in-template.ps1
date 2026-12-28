# Arm I3 diagnostics IN THE TEMPLATE, so every AppVM built on it captures its own failing boot.
#
# Why here: an AppVM answers qrexec for only a couple of minutes after boot and then goes silent
# (idle - 0.00 cores - so it is waiting, not spinning), which is far too little time to enable log
# channels and run a probe by hand. The template's root volume IS the AppVM's root volume, so
# anything configured here is present on the AppVM's very first boot.
#
# Two parts:
#   1. ENABLE the operational channels. "No Winlogon events" is not evidence if the channel is
#      switched off - Microsoft-Windows-TaskScheduler/Operational was off by default and cost a
#      wrong conclusion earlier today. Verify enabled state rather than assuming it.
#   2. A boot-triggered SYSTEM task that writes diagnostics to Q:\ - the PRIVATE volume, which
#      survives the AppVM's reboots, unlike C: which is a discarded CoW overlay.
$ErrorActionPreference='Continue'
$L=@()

foreach ($ch in @('Microsoft-Windows-Winlogon/Operational',
                  'Microsoft-Windows-User Profile Service/Operational',
                  'Microsoft-Windows-TaskScheduler/Operational')) {
  $before = (& wevtutil gl "$ch" 2>&1 | Select-String '^\s*enabled:' | Select-Object -First 1)
  & wevtutil sl "$ch" /e:true 2>&1 | Out-Null
  $after  = (& wevtutil gl "$ch" 2>&1 | Select-String '^\s*enabled:' | Select-Object -First 1)
  $L += ("channel [$ch] " + ($before -replace '\s+',' ') + " -> " + ($after -replace '\s+',' '))
}

# the probe the AppVM will run at its own boot
$probe = (Get-Content -LiteralPath (Join-Path $PSScriptRoot 'i3-arm-in-template.boot-probe.ps1') -Raw).TrimEnd("`r","`n")
$dst = 'C:\Program Files\Qubes Tools\bin\i3-boot-probe.ps1'
Set-Content -LiteralPath $dst -Value $probe -Encoding UTF8
$L += ("probe written: " + (Test-Path $dst))

# boot-triggered, SYSTEM, 45 s in - late enough for the session to have settled or failed
$xml = (Get-Content -LiteralPath (Join-Path $PSScriptRoot 'i3-arm-in-template.boot-probe-task.xml') -Raw).TrimEnd("`r","`n").Replace('@@DST@@', "$($dst)")
$f = Join-Path $env:TEMP 'i3task.xml'
$xml | Out-File -LiteralPath $f -Encoding Unicode
$o = & schtasks /create /tn QwtI3Probe /xml "$f" /f 2>&1
$L += ("task registered rc=$LASTEXITCODE : " + ($o -join ' '))
$L | ForEach-Object { Write-Output $_ }
