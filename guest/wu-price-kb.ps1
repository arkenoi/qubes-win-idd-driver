# Price a KB exactly: what the catalog would hand us, what the filter keeps, what it drops, in
# BYTES - via HEAD / one-byte ranged GET, so no payload is transferred. Detached and file-reported,
# like every other pass here.
param([Parameter(Mandatory=$true)][string]$Kb)
$ErrorActionPreference = 'Continue'
$bin   = 'C:\Program Files\Qubes Tools\bin'
$agent = Join-Path $bin 'qubes-windows-update.ps1'
$relay = Join-Path $bin 'qubes-updates-relay.exe'
$out   = "C:\ProgramData\Qubes\wu\price-$Kb.txt"
New-Item -ItemType Directory -Force (Split-Path $out) | Out-Null
Remove-Item -LiteralPath $out -Force -EA SilentlyContinue

$worker = @"
& '$agent' -Action resolve -OnlyKb '$Kb' -RelayExe '$relay' *>&1 |
    ForEach-Object { Add-Content -LiteralPath '$out' -Value `$_ }
Add-Content -LiteralPath '$out' -Value 'DONE'
"@
$wp = "C:\ProgramData\Qubes\wu\price-$Kb-worker.ps1"
Set-Content -LiteralPath $wp -Value $worker -Encoding ASCII

$xml = (Get-Content -LiteralPath (Join-Path $PSScriptRoot 'wu-price-kb.task.xml') -Raw).TrimEnd("`r","`n").Replace('@@WP@@', "$($wp)")
$f = Join-Path $env:TEMP 'wu-price.xml'
[IO.File]::WriteAllText($f, $xml, [Text.Encoding]::Unicode)
& schtasks /create /tn QwtPriceKb /xml "$f" /f | Out-Null
& schtasks /run /tn QwtPriceKb | Out-Null
Write-Output ("=== RESULT ===`narmed (rc {0}); poll {1}" -f $LASTEXITCODE, $out)
