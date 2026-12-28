# Office compound-window check (CLAUDE.md 2A-chrome acceptance) that ACTUALLY RUNS.
#
# WHY A WRAPPER: guest/office-window-check.ps1 launches Word and enumerates its windows, but
# over qrexec it runs in SESSION 0, which has no interactive desktop - WINWORD starts and
# exits within ~2 s (measured: "WORD_EXITED after 2s exitcode=0"), so the enumeration always
# reported n=0 and the check silently proved nothing. Same trap as cpu-bench.ps1 (its load
# ran in session 0, so both benchmark sides read 0.05 %) and the toast probe.
#
# So the real work is handed to a scheduled task with /ru user /it, which runs in the
# interactive session where Word can actually open a window.
#
# Emits: OFFICE_* lines identical to the direct script, plus OFFICEPROBE_DONE.
param([int]$SettleSec = 35)
$ErrorActionPreference = 'Continue'
$work = 'C:\officeprobe'
New-Item -ItemType Directory -Force $work | Out-Null
Remove-Item "$work\result.txt" -ErrorAction SilentlyContinue

$inner = (Get-Content -LiteralPath (Join-Path $PSScriptRoot 'office-window-check-interactive.inner.ps1') -Raw).TrimEnd("`r","`n") -replace '__SETTLE__', $SettleSec

Set-Content "$work\inner.ps1" -Value $inner -Encoding ASCII
& schtasks /create /tn QwtOfficeProbe /tr "powershell -NoProfile -ExecutionPolicy Bypass -File $work\inner.ps1" /sc once /st 00:00 /ru user /it /f *>&1 | Out-Null
& schtasks /run /tn QwtOfficeProbe *>&1 | Out-Null
for ($i = 0; $i -lt ($SettleSec + 60); $i++) { Start-Sleep 1; if (Test-Path "$work\result.txt") { break } }
Start-Sleep 2
& schtasks /delete /tn QwtOfficeProbe /f *>&1 | Out-Null
if (Test-Path "$work\result.txt") { Get-Content "$work\result.txt" } else { Write-Output 'OFFICEPROBE_NO_RESULT (task produced nothing)' }
Write-Output 'OFFICEPROBE_DONE'
