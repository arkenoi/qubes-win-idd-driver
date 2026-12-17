# Toast probe v7: find banner HWND by scan, then UIA FromHandle -> walk subtree
# for the INNER visible-card BoundingRectangle (rect==extframe, so the card bounds
# exist only in the XAML layer).
$ErrorActionPreference = 'Continue'
$work = 'C:\toastprobe'
New-Item -ItemType Directory -Force $work | Out-Null
Remove-Item "$work\result7.txt","$work\error7.txt","$work\transcript7.txt" -ErrorAction SilentlyContinue

(Get-Content -LiteralPath (Join-Path $PSScriptRoot 'toast-probe-uia.fire.ps1') -Raw).TrimEnd("`r","`n") | Set-Content "$work\fire7.ps1" -Encoding ASCII

& schtasks /create /tn QwtToastProbe /tr "powershell -NoProfile -ExecutionPolicy Bypass -File $work\fire7.ps1" /sc once /st 00:00 /ru user /it /f 2>&1 | Select-String SUCCESS,ERROR
& schtasks /run /tn QwtToastProbe 2>&1 | Select-String SUCCESS,ERROR
Write-Output 'TOASTPROBE7_SCHEDULED'
