# Zero-byte dry run of the download decision: scan, then resolve catalog URLs and print exactly
# which .msu a download WOULD fetch and which the KB filter drops. No package bytes are pulled.
# Runs as SYSTEM via the scheduled-task path (the agent needs admin; rpc handlers are unelevated).
$ErrorActionPreference = 'Continue'
$bin   = 'C:\Program Files\Qubes Tools\bin'
$agent = Join-Path $bin 'qubes-windows-update.ps1'
$relay = Join-Path $bin 'qubes-updates-relay.exe'
$out   = 'C:\ProgramData\Qubes\wu\resolve-dryrun.txt'
New-Item -ItemType Directory -Force (Split-Path $out) | Out-Null
Remove-Item -LiteralPath $out -Force -EA SilentlyContinue

$worker = @"
& '$agent' -Action resolve -RelayExe '$relay' *>&1 |
    ForEach-Object { Add-Content -LiteralPath '$out' -Value `$_ }
Add-Content -LiteralPath '$out' -Value 'DONE'
"@
$wp = 'C:\ProgramData\Qubes\wu\resolve-dryrun-worker.ps1'
Set-Content -LiteralPath $wp -Value $worker -Encoding ASCII

$xml = (Get-Content -LiteralPath (Join-Path $PSScriptRoot 'wu-resolve-dryrun.task.xml') -Raw).TrimEnd("`r","`n").Replace('@@WP@@', "$($wp)")
$f = Join-Path $env:TEMP 'wu-resolve-dryrun.xml'
[IO.File]::WriteAllText($f, $xml, [Text.Encoding]::Unicode)
& schtasks /create /tn QwtResolveDryRun /xml "$f" /f | Out-Null
& schtasks /run /tn QwtResolveDryRun | Out-Null
Write-Output ("=== RESULT ===`narmed rc={0}; poll {1}" -f $LASTEXITCODE, $out)
