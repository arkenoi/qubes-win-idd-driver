$word = 'C:\Program Files\Microsoft Office\root\Office16\WINWORD.EXE'
$out = New-Object System.Collections.ArrayList
if (-not (Test-Path $word)) {
    [void]$out.Add('RESULT office_present=FALSE')
} else {
    $proc = Start-Process $word -PassThru
    Start-Sleep -Seconds __SETTLE__
    Add-Type @"
using System;
using System.Runtime.InteropServices;
using System.Text;
public class OW {
  public delegate bool EnumProc(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr l);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] public static extern IntPtr GetWindow(IntPtr h, uint c);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetClassName(IntPtr h, StringBuilder s, int m);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetWindowTextW(IntPtr h, StringBuilder s, int m);
  [DllImport("user32.dll")] public static extern int GetWindowLong(IntPtr h, int i);
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] public static extern bool GetLayeredWindowAttributes(IntPtr h, out uint k, out byte a, out uint f);
  [DllImport("dwmapi.dll")] public static extern int DwmGetWindowAttribute(IntPtr h, int a, out int v, int s);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  [StructLayout(LayoutKind.Sequential)] public struct RECT { public int L, T, R, B; }
}
"@
    $rows = New-Object System.Collections.ArrayList
    $cb = [OW+EnumProc]{
        param($h, $l)
        if (-not [OW]::IsWindowVisible($h)) { return $true }
        $procId = 0; [void][OW]::GetWindowThreadProcessId($h, [ref]$procId)
        $pn = (Get-Process -Id $procId -ErrorAction SilentlyContinue).Name
        if ($pn -ne 'WINWORD') { return $true }
        $cls = New-Object Text.StringBuilder 256; [void][OW]::GetClassName($h, $cls, 256)
        $txt = New-Object Text.StringBuilder 256; [void][OW]::GetWindowTextW($h, $txt, 256)
        $style = [OW]::GetWindowLong($h, -16); $ex = [OW]::GetWindowLong($h, -20)
        $owner = [OW]::GetWindow($h, 4)
        $r = New-Object OW+RECT; [void][OW]::GetWindowRect($h, [ref]$r)
        $cloak = 0; [void][OW]::DwmGetWindowAttribute($h, 14, [ref]$cloak, 4)
        $alpha = 255; $k = 0; $f = 0
        if ($ex -band 0x80000) { [void][OW]::GetLayeredWindowAttributes($h, [ref]$k, [ref]$alpha, [ref]$f) }
        [void]$rows.Add([pscustomobject]@{
            H=('0x{0:X}' -f $h.ToInt64()); Class=$cls.ToString(); Title=$txt.ToString()
            Style=('0x{0:X}' -f $style); Ex=('0x{0:X}' -f $ex); ExRaw=$ex
            Owner=('0x{0:X}' -f $owner.ToInt64()); Cloaked=$cloak; Alpha=$alpha
            W=($r.R-$r.L); Hgt=($r.B-$r.T)
        })
        return $true
    }
    [void][OW]::EnumWindows($cb, [IntPtr]::Zero)
    [void]$out.Add("OFFICE_HWNDS n=" + $rows.Count)
    foreach ($x in $rows) {
        [void]$out.Add(("HWND {0} class={1} style={2} ex={3} owner={4} cloaked={5} alpha={6} size={7}x{8} title='{9}'" -f `
            $x.H, $x.Class, $x.Title, $x.Style, $x.Ex, $x.Owner, $x.Cloaked, $x.Alpha, $x.W, $x.Hgt) -replace '\s+$','')
    }
    $main   = @($rows | Where-Object { $_.Class -eq 'OpusApp' }).Count
    $shadow = @($rows | Where-Object { $_.Class -like '*BorderEffect*' -or (($_.ExRaw -band 0x80000) -and $_.Alpha -eq 0) }).Count
    [void]$out.Add("RESULT office_main_frames=$main office_shadow_candidates=$shadow total_visible=" + $rows.Count)
}
$out | Set-Content C:\officeprobe\result.txt
