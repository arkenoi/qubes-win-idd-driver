# maximize.ps1: where does Windows put a maximized window that lost its title bar the way our agent takes it, and does a size given to it afterwards last?
Add-Type -IgnoreWarnings -ReferencedAssemblies System.Windows.Forms, System.Drawing -TypeDefinition @"
using System; using System.Runtime.InteropServices; using System.Windows.Forms; using System.Text;
public static class U {
  [StructLayout(LayoutKind.Sequential)] public struct R { public int l, t, r, b; public override string ToString() { return l + "," + t + " " + (r - l) + "x" + (b - t); } }
  [DllImport("user32.dll")] static extern bool GetWindowRect(IntPtr h, out R r); [DllImport("user32.dll")] static extern bool GetClientRect(IntPtr h, out R r);
  [DllImport("dwmapi.dll")] static extern int DwmGetWindowAttribute(IntPtr h, int a, out R r, int n);
  [DllImport("user32.dll", EntryPoint="GetWindowLongPtrW")] static extern IntPtr Get(IntPtr h, int i); [DllImport("user32.dll", EntryPoint="SetWindowLongPtrW")] static extern IntPtr Set(IntPtr h, int i, IntPtr v);
  [DllImport("user32.dll")] static extern bool SetWindowPos(IntPtr h, IntPtr a, int x, int y, int w, int H, uint f);
  [DllImport("user32.dll")] static extern bool IsZoomed(IntPtr h); [DllImport("user32.dll")] public static extern bool ShowWindowAsync(IntPtr h, int c); [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
  public static void Strip(IntPtr h) { Set(h, -20, (IntPtr)(Get(h, -20).ToInt64() | 0x40000)); Set(h, -16, (IntPtr)((Get(h, -16).ToInt64() & ~0xC00000L) | 0x80000)); SetWindowPos(h, IntPtr.Zero, 0, 0, 0, 0, 0x20 | 2 | 1 | 4 | 0x10); }
  public static void Size(IntPtr h, int w, int H) { SetWindowPos(h, IntPtr.Zero, 0, 0, w, H, 2 | 4 | 0x10 | 0x4000); }
  public static string Say(IntPtr h) { R a, b, c; GetWindowRect(h, out a); GetClientRect(h, out b); DwmGetWindowAttribute(h, 9, out c, 16); return "window " + a + " | visible " + c + " | client " + (b.r) + "x" + (b.b) + " | zoomed " + IsZoomed(h) + " style " + Get(h, -16).ToInt64().ToString("x"); }
}
"@
function Win($t) { for ($i = 0; $i -lt 60; $i++) { $p = Get-Process | ? { $_.MainWindowTitle -like $t } | select -First 1; if ($p) { return $p.MainWindowHandle }; Start-Sleep -Milliseconds 500 } }
$s = [Windows.Forms.Screen]::PrimaryScreen; "$([Environment]::OSVersion.Version) screen $($s.Bounds) work $($s.WorkingArea)"
Start-Process powershell -ArgumentList '-NoProfile', '-STA', '-Command', "Add-Type -A System.Windows.Forms; `$f = New-Object Windows.Forms.Form; `$f.Text = 'maxtest form'; `$f.Width = 500; `$f.Height = 400; [Windows.Forms.Application]::Run(`$f)"
Start-Process notepad; $e = (Get-Item 'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe').FullName; Start-Process $e '--no-first-run --no-default-browser-check --user-data-dir=C:\edgetest about:blank'
$w = $s.Bounds.Width - 2; $v = $s.Bounds.Height - 73
foreach ($t in 'maxtest form', '*Notepad', '*Edge*') {
    $h = Win $t; if (-not $h) { "$t : no window"; continue }
    "== $t"; "normal            $([U]::Say($h))"
    [void][U]::ShowWindowAsync($h, 3); Start-Sleep 2; "max, title bar    $([U]::Say($h))"
    [U]::Size($h, $w, ($s.WorkingArea.Height - 10)); Start-Sleep 1; "sized, title bar  $([U]::Say($h))"
    $o = Win $(if ($t -like 'max*') { '*Notepad' } else { 'maxtest form' }); [void][U]::SetForegroundWindow($o); Start-Sleep 1; [void][U]::SetForegroundWindow($h); Start-Sleep 2; "after focus away  $([U]::Say($h))"
    [U]::Size($h, ($w + 14), ($s.WorkingArea.Height + 14)); Start-Sleep 1; "grown again       $([U]::Say($h))"
    [void][U]::ShowWindowAsync($h, 9); Start-Sleep 1; "restored          $([U]::Say($h))"; if ($t -like '*Edge*') { continue }
    [U]::Strip($h); Start-Sleep 1; "no title bar      $([U]::Say($h))"
    [void][U]::ShowWindowAsync($h, 3); Start-Sleep 1; "max, no title bar $([U]::Say($h))"
    [U]::Size($h, $w, $v); Start-Sleep 1; "sized ${w}x$v    $([U]::Say($h))"
    $o = Win $(if ($t -like 'max*') { '*Notepad' } else { 'maxtest form' }); [void][U]::SetForegroundWindow($o); Start-Sleep 1; [void][U]::SetForegroundWindow($h); Start-Sleep 2; "after focus away  $([U]::Say($h))"
    [void][U]::ShowWindowAsync($h, 9); Start-Sleep 1; "restored          $([U]::Say($h))"
    [void][U]::ShowWindowAsync($h, 3); Start-Sleep 1; "max again         $([U]::Say($h))"; [void][U]::ShowWindowAsync($h, 9); Start-Sleep 1
}
