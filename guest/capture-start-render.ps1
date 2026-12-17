# Self-contained Start render probe: an interactive, WINDOWLESS scheduled task opens Start
# (Ctrl+Esc), waits, screenshots the guest screen to a PNG, and records the shell window
# geometry - all with no qrexec activity in flight, because ANY console flash dismisses the
# menu. Retrieval happens later (read-start-render.ps1), by which time the sampling is done.
$ErrorActionPreference = 'Continue'
$work = 'C:\toastprobe'
New-Item -ItemType Directory -Force $work | Out-Null
Remove-Item "$work\start-render.png","$work\start-render.txt" -ErrorAction SilentlyContinue

(Get-Content -LiteralPath (Join-Path $PSScriptRoot 'capture-start-render.render-inner.ps1') -Raw).TrimEnd("`r","`n") | Set-Content "$work\render-inner.ps1" -Encoding ASCII

(Get-Content -LiteralPath (Join-Path $PSScriptRoot 'capture-start-render.render-inner.vbs') -Raw).TrimEnd("`r","`n") | Set-Content "$work\render-inner.vbs" -Encoding ASCII

& schtasks /create /tn QwtStartRender /tr "wscript.exe //B //Nologo $work\render-inner.vbs" /sc once /st 00:00 /ru user /it /f *>&1 | Out-Null
& schtasks /run /tn QwtStartRender *>&1 | Out-Null
Write-Output '=== RESULT ==='
@{ armed = $true } | ConvertTo-Json
