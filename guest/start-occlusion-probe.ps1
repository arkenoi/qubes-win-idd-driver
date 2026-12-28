# Occlusion choreography for the WM-managed Start (armed-task pattern: all guest actions
# happen AFTER this script exits, so nothing steals focus from the open menu).
# Timeline (from arm): t=3.5s Win key (Start opens); t=7s Notepad moved UNDER the Start
# region (overlap); t=10s marker A; t=12s the Start WINDOW ITSELF moved +400,+150
# programmatically (tests move-stickiness for Start); t=15s marker B; t=17s Esc (Start
# closes); t=19s marker C. The caller takes dom0 fullshots at ~t=11, ~t=16, ~t=20.
$ErrorActionPreference = 'Continue'
$work = 'C:\toastprobe'
New-Item -ItemType Directory -Force $work | Out-Null
Remove-Item "$work\occl-*.txt" -ErrorAction SilentlyContinue
(Get-Content -LiteralPath (Join-Path $PSScriptRoot 'start-occlusion-probe.inner.ps1') -Raw).TrimEnd("`r","`n") | Set-Content "$work\occl-inner.ps1" -Encoding ASCII
& schtasks /create /tn QwtOcclProbe /tr "powershell -NoProfile -ExecutionPolicy Bypass -File $work\occl-inner.ps1" /sc once /st 00:00 /ru user /it /f *>&1 | Out-Null
& schtasks /run /tn QwtOcclProbe *>&1 | Out-Null
Write-Output '=== RESULT ==='
@{ armed = $true } | ConvertTo-Json
