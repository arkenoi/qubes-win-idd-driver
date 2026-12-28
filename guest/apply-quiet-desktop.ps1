# Apply the consumer-nag silencer exactly the way the packaged installer now does it:
# run it once, keep a persistent copy, and register the boot guard that re-asserts it.
# Mirrors the block in packaging/setup/Install-QwtImproved.ps1 so this test validates THAT code
# path rather than a bespoke one.
param([string]$SetupRoot = $PSScriptRoot)
$ErrorActionPreference = 'Continue'
$bin = 'C:\Program Files\Qubes Tools\bin'
$src = Join-Path $SetupRoot 'quiet-desktop.ps1'
Write-Output '=== RESULT ==='
if (-not (Test-Path $src)) { Write-Output "quiet-desktop.ps1 not found at $src"; exit 1 }

foreach ($l in @(& $src 2>&1)) { if ($l -match '^(SET|WARN|===)') { Write-Output $l } }

New-Item -ItemType Directory -Force $bin | Out-Null
$qBin = Join-Path $bin 'quiet-desktop.ps1'
Copy-Item -LiteralPath $src -Destination $qBin -Force
Write-Output "persisted -> $qBin"

# PT2H, the update tasks' bound: the guard's work takes seconds, so only a hang reaches the limit, and its stop
# (event 329) is what the death reporter tells dom0. PT5M was reached by PowerShell's own start on a slow boot.
$qXml = (Get-Content -LiteralPath (Join-Path $PSScriptRoot 'apply-quiet-desktop.boot-guard.xml') -Raw).TrimEnd("`r","`n").Replace('@@QBIN@@', "$($qBin)")
$qf = Join-Path $env:TEMP 'qubes-quiet-desktop.xml'
[IO.File]::WriteAllText($qf, $qXml, [Text.Encoding]::Unicode)
$qr = & schtasks /create /tn QubesQuietDesktopGuard /xml "$qf" /f 2>&1
Write-Output ("boot guard rc=$LASTEXITCODE : " + ($qr -join ' '))
