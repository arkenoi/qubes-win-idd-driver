$ErrorActionPreference='Continue'
$out = 'Q:\i3-boot-probe.txt'
$L=@()
$boot=(Get-CimInstance Win32_OperatingSystem).LastBootUpTime
$L += ("=== boot " + $boot + "  probed " + (Get-Date) + "  host " + $env:COMPUTERNAME)
$L += "--- sessions ---"
foreach($line in (query session 2>&1)){ $L += ("  " + $line) }
$L += "--- session processes ---"
foreach($n in 'winlogon','csrss','logonui','userinit','explorer','dwm','sihost'){
  $p=Get-Process $n -EA SilentlyContinue
  if($p){ foreach($x in $p){ $L += ("  $n pid=" + $x.Id + " session=" + $x.SessionId) } } else { $L += "  $n NOT RUNNING" }
}
$L += "--- Winlogon / ProfSvc events this boot ---"
foreach($ch in 'Microsoft-Windows-Winlogon/Operational','Microsoft-Windows-User Profile Service/Operational'){
  try{
    $e=Get-WinEvent -FilterHashtable @{LogName=$ch;StartTime=$boot} -EA SilentlyContinue | Select-Object -First 10
    if(-not $e){ $L += ("  [" + $ch + "] no events") }
    foreach($x in $e){ $L += ("  [" + $ch + "] " + $x.TimeCreated.ToString('HH:mm:ss') + " id=" + $x.Id + " " + (($x.Message -split [char]10)[0])) }
  }catch{ $L += ("  [" + $ch + "] ERR " + $_.Exception.Message) }
}
$L += "--- errors/criticals this boot ---"
try{
  $e=Get-WinEvent -FilterHashtable @{LogName=@('System','Application');StartTime=$boot;Level=@(1,2)} -EA SilentlyContinue | Select-Object -First 12
  if(-not $e){ $L += "  (none)" }
  foreach($x in $e){ $L += ("  " + $x.TimeCreated.ToString('HH:mm:ss') + " [" + $x.ProviderName + "] id=" + $x.Id + " " + (($x.Message -split [char]10)[0])) }
}catch{}
$L += "--- autologon values ---"
$w='HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
foreach($v in 'AutoAdminLogon','DefaultUserName','DefaultDomainName','DefaultPassword','AutoLogonCount','AutoLogonSID'){
  $val=(Get-ItemProperty -Path $w -Name $v -EA SilentlyContinue).$v
  $L += ("  $v = " + $(if($null -ne $val){"[$val]"}else{'(absent)'}))
}
$L | Out-File -LiteralPath $out -Encoding ASCII -Append
