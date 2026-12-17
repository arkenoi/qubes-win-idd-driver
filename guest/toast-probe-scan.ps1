# Toast probe v6: brute-force the HWND space (direct API calls are not z-band
# filtered) to find the 24H2 toast banner that EnumWindows/UIA cannot see.
# Marks each found window with enum=1/0 (whether EnumWindows also returned it).
$ErrorActionPreference = 'Continue'
$work = 'C:\toastprobe'
New-Item -ItemType Directory -Force $work | Out-Null
Remove-Item "$work\result6.txt","$work\error6.txt","$work\transcript6.txt" -ErrorAction SilentlyContinue

(Get-Content -LiteralPath (Join-Path $PSScriptRoot 'toast-probe-scan.fire.ps1') -Raw).TrimEnd("`r","`n") | Set-Content "$work\fire6.ps1" -Encoding ASCII

& schtasks /create /tn QwtToastProbe /tr "powershell -NoProfile -ExecutionPolicy Bypass -File $work\fire6.ps1" /sc once /st 00:00 /ru user /it /f 2>&1 | Select-String SUCCESS,ERROR
& schtasks /run /tn QwtToastProbe 2>&1 | Select-String SUCCESS,ERROR
Write-Output 'TOASTPROBE6_SCHEDULED'
