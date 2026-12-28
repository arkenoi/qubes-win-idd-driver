$out = "C:\ProgramData\Qubes\wu\lcu-alone-result.txt"
function W($m) { Add-Content -LiteralPath $out -Value ((Get-Date -Format "HH:mm:ss") + " " + $m) }
Remove-Item -LiteralPath $out -Force -ErrorAction SilentlyContinue
$cv = Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion"
W ("build_before=" + $cv.CurrentBuild + "." + $cv.UBR)
$lcu = Get-ChildItem "C:\ProgramData\Qubes\wu" -Recurse -Filter "*kb5121003*.msu" | Select-Object -First 1
W ("package=" + $lcu.Name)
$t0 = Get-Date
& DISM /Online /Add-Package /PackagePath:"$($lcu.FullName)" /NoRestart /Quiet /LogPath:"C:\ProgramData\Qubes\wu\dism-lcu-alone.log" | Out-Null
W ("dism_rc=" + $LASTEXITCODE + " minutes=" + [math]::Round(((Get-Date)-$t0).TotalMinutes,1))
W ("cbs_reboot_pending=" + (Test-Path "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending"))
$pkgRoot = "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\Packages"
$hit = @(Get-ChildItem $pkgRoot -ErrorAction SilentlyContinue | Where-Object { $_.PSChildName -match "5121003" })
W ("cbs_packages_matching=" + $hit.Count)
foreach ($h in ($hit | Select-Object -First 3)) {
  W ("  " + $h.PSChildName + " CurrentState=" + (Get-ItemProperty $h.PSPath -ErrorAction SilentlyContinue).CurrentState)
}
W "DONE"
