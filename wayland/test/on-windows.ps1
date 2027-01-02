# on-windows.ps1 -Out DIR: on GitHub's Windows, app.exe and wl-agent.exe against the lab (lab.tar.gz, made by lab-build.sh) in WSL. All three are in DIR.
param([string]$Out = 'out')
$ErrorActionPreference = 'Continue' ; $Out = (Resolve-Path $Out).Path
Set-NetFirewallProfile -All -Enabled False ; Get-NetFirewallHyperVVMSetting -PolicyStore ActiveStore -ErrorAction SilentlyContinue | Set-NetFirewallHyperVVMSetting -DefaultInboundAction Allow -ErrorAction SilentlyContinue
try { Set-DisplayResolution -Width 1600 -Height 1200 -Force -ErrorAction Stop } catch { "resolution: $_" }
Add-Type -A System.Windows.Forms ; "screen $([Windows.Forms.Screen]::PrimaryScreen.Bounds), session $((Get-Process -Id $PID).SessionId), $([Environment]::OSVersion.Version)"
"[wsl2]`nguiApplications=false" | Set-Content "$env:USERPROFILE\.wslconfig" # its own screen takes the place of ours
$env:WSL_UTF8 = '1' ; wsl --shutdown ; wsl --import lab C:\lab "$Out\lab.tar.gz" --version 2 ; if ($LASTEXITCODE) { throw 'WSL takes no lab' }
wsl -d lab -u root -- bash -c "mkdir -p /run/qubes /var/log/qubes /dev/xen /w/test ; : > /dev/xen/gntdev ; cp /mnt/$($PWD.Path[0].ToString().ToLower())/$($PWD.Path.Substring(3).Replace('\','/'))/wayland/test/{lab,run.sh,bridge.py} /w/test/ ; sed -i 's/\r//' /w/test/* ; chmod +x /w/test/* ; chmod -R a+rwX /run/qubes /var/log/qubes /dev/xen ; chmod 1777 /tmp /dev/shm ; uname -r"
Start-Process wsl -ArgumentList '-d lab -u dom0 -- sleep 900' -WindowStyle Hidden            # WSL ends with its last command
$log = "$Out\app.log" ; $wlog = '/mnt/' + $log[0].ToString().ToLower() + $log.Substring(2).Replace('\', '/')
Start-Process "$Out\app.exe" $log ; Start-Sleep 2
Start-Process "$Out\wl-agent.exe" '--tcp', '7010', '--layout', 'us', '--log', "$Out\agent.log" ; Start-Sleep 2
$at = (wsl -d lab -- sh -c "ip route 2>/dev/null | sed -n 's/^default via \([^ ]*\).*/\1/p'") ; if (-not $at) { $at = (Get-NetIPAddress -InterfaceAlias '*WSL*' -AddressFamily IPv4).IPAddress } ; "Windows is at $at for WSL"
wsl -d lab -u dom0 -- /w/test/lab up $at 7010 ; Start-Sleep 3
wsl -d lab -u dom0 -- timeout 200 /w/test/run.sh $wlog | Tee-Object "$Out\run.txt"
wsl -d lab -u dom0 -- /w/test/lab logs
'--- agent' ; Get-Content "$Out\agent.log" | Select-Object -Last 120 ; '--- app' ; Get-Content $log | Select-Object -Last 40
if (-not (Select-String -Quiet 'WAYLAND PASS' "$Out\run.txt")) { exit 1 }
