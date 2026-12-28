$ErrorActionPreference='SilentlyContinue'
Add-Type -TypeDefinition @"
using System; using System.Text; using System.Runtime.InteropServices;
public class SW { public delegate bool EnumProc(IntPtr h, IntPtr l);
 [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern bool EnumWindows(EnumProc cb, IntPtr l);
 [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetClassNameW(IntPtr h, StringBuilder s, int n);
 [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetWindowTextW(IntPtr h, StringBuilder s, int n);
 [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
 [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid); }
"@
$rows=New-Object System.Collections.ArrayList
$cb=[SW+EnumProc]{ param($h,$l)
  if([SW]::IsWindowVisible($h)){
    $c=New-Object Text.StringBuilder 256;[void][SW]::GetClassNameW($h,$c,256)
    $t=New-Object Text.StringBuilder 256;[void][SW]::GetWindowTextW($h,$t,256)
    $wpid=0;[void][SW]::GetWindowThreadProcessId($h,[ref]$wpid)
    $pn=(Get-Process -Id $wpid -EA SilentlyContinue).ProcessName
    if($pn -match 'StartMenuExperienceHost|SearchHost|ShellExperienceHost' -or $c.ToString() -match 'Windows.UI.Core.CoreWindow'){
      [void]$rows.Add(('  S class={0} proc={1} title="{2}"' -f $c.ToString(),$pn,$t.ToString())) } }
  return $true }
[void][SW]::EnumWindows($cb,[IntPtr]::Zero)
$o=New-Object System.Collections.ArrayList
[void]$o.Add('SHELL_SURFACES ' + $rows.Count)
$rows | ForEach-Object { [void]$o.Add($_) }
$o | Out-File -FilePath 'C:\ProgramData\Qubes\startproof\shell-surfaces.txt' -Encoding ASCII
