# office-click-probe.ps1 - how long Office's Home view takes to answer a click, against a key on the same menu
# (OFFICEHOMECLICKLAG, owner 2026-12-14: «clicking on a left bar button causes reaction after 2+ seconds», «keyboard
# navigation on the same menu is instant»).
#
# Input is injected IN THE GUEST with SendInput - the call the gui-agent's own button path ends in - so this times
# Windows + Office without dom0 or the agent's input path (owner: «mouse clicks you can emulate without dom0»). The
# reaction is the guest's own screen: a hash of the content pane (right of the left bar) polled until it changes and
# then holds still for -SettleMs. t0 is printed in LOCAL time to the millisecond, the clock the agent log stamps, so a
# trial lines up with the agent's QGAPROTO DAMAGE lines (ProtoTrace=1) for the same window: that is when dom0 was told.
#
#   -Mode dump              list the window's left-bar items (UI Automation: control type, automation id, rectangle)
#   -Mode measure -Targets <idA>,<idB> -Kind click|key [-Trials 6]
#                           alternate between two items by automation id (locale-free); click = move, press, release at
#                           the item's centre; key = the arrow key that moves the left bar's focus from A to B and back;
#                           none = no input at all, the control: the pane must stay still (first_ms=-1)
#   -Mode hold -Targets <idA>,<idB> [-HoldMs 100] [-SelectAfterMs 50] [-Kind none]
#                           a click-shaped REAL agent press with no dom0 hand: one DragSim run (the agent's real
#                           ProcessButtonEvent on the window's title bar, zero amplitude so nothing moves; needs DragSim=1
#                           at agent start) arms the drag latch for -HoldMs; -SelectAfterMs after the release item B is
#                           selected by UI Automation (no input), then the pane is watched for 6 s. -Kind none: the same
#                           Select with no press (the control). The agent's QGADRAGFREEZE ev=settle line (guest clock)
#                           minus the probe's CHANGE is the lag; a qtest shot afterwards is a still of dom0's picture.
#   -Mode watch -Targets <idA>,<idB> -Seconds 60
#                           no input: every pane change printed with its local time - for a REAL click from dom0, read
#                           against the agent's QGAPROTO BUTTON line (receipt) and DAMAGE lines (frames sent)
#
# DPI aware (SetProcessDPIAware) so UI Automation's rectangles, SendInput's absolute space and CopyFromScreen agree.
#
# A process launched over qrexec takes the foreground (guest/render-watch.ps1): the probe gives it back to Office and
# waits 1 s before the first trial. Window: the WINWORD/EXCEL/POWERPNT process's main window, by process name.
[CmdletBinding()]
param(
    [ValidateSet('dump', 'measure', 'watch', 'hold')][string]$Mode = 'dump',
    [int]$HoldMs = 100,
    [int]$SelectAfterMs = 50,
    [string]$Process = 'WINWORD',
    [string]$Targets = '',
    [ValidateSet('click', 'key', 'none')][string]$Kind = 'click',
    [int]$Seconds = 60,
    [int]$Trials = 6,
    [int]$SettleMs = 400,
    [int]$BudgetMs = 8000,
    [int]$GapMs = 1500
)
$ErrorActionPreference = 'Stop'
$inv = [Globalization.CultureInfo]::InvariantCulture
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes, System.Drawing
Add-Type -ReferencedAssemblies System.Drawing @'
using System;
using System.Drawing;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;
public static class Ocp {
    [StructLayout(LayoutKind.Sequential)] public struct MOUSEINPUT { public int dx, dy; public uint mouseData, dwFlags, time; public IntPtr extra; }
    [StructLayout(LayoutKind.Sequential)] public struct KEYBDINPUT { public ushort vk, scan; public uint dwFlags, time; public IntPtr extra; }
    [StructLayout(LayoutKind.Explicit)] public struct INPUT {
        [FieldOffset(0)] public uint type;
        [FieldOffset(8)] public MOUSEINPUT mi;
        [FieldOffset(8)] public KEYBDINPUT ki;
    }
    [DllImport("user32.dll", SetLastError = true)] static extern uint SendInput(uint n, INPUT[] i, int size);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
    [DllImport("user32.dll")] public static extern int GetSystemMetrics(int i);
    public static uint Mouse(int x, int y, uint flags) {
        // Absolute coordinates on the primary monitor, 0..65535 (MOUSEEVENTF_ABSOLUTE).
        INPUT[] i = new INPUT[1];
        i[0].type = 0;
        i[0].mi.dx = (int)((x * 65536L + 32768) / GetSystemMetrics(0));
        i[0].mi.dy = (int)((y * 65536L + 32768) / GetSystemMetrics(1));
        i[0].mi.dwFlags = flags | 0x8000;
        return SendInput(1, i, Marshal.SizeOf(typeof(INPUT)));
    }
    public static uint Key(ushort vk, bool up) {
        INPUT[] i = new INPUT[1];
        i[0].type = 1; i[0].ki.vk = vk; i[0].ki.dwFlags = up ? 2u : 0u;
        return SendInput(1, i, Marshal.SizeOf(typeof(INPUT)));
    }
    public static long OcpHash(int x, int y, int w, int h) {
        using (Bitmap b = new Bitmap(w, h, PixelFormat.Format32bppArgb)) {
            using (Graphics g = Graphics.FromImage(b)) g.CopyFromScreen(x, y, 0, 0, new Size(w, h));
            BitmapData d = b.LockBits(new Rectangle(0, 0, w, h), ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
            int n = d.Stride * h / 4;
            int[] px = new int[n];
            Marshal.Copy(d.Scan0, px, 0, n);
            b.UnlockBits(d);
            long s = 1469598103934665603L;
            for (int k = 0; k < n; k += 3) s = (s ^ px[k]) * 1099511628211L;
            return s;
        }
    }
}
'@

$proc = Get-Process -Name $Process -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowHandle -ne [IntPtr]::Zero } | Select-Object -First 1
if (-not $proc) { "RESULT NOWINDOW process=$Process"; exit 2 }
$hwnd = $proc.MainWindowHandle
$dpiAware = [Ocp]::SetProcessDPIAware()
"SCREEN w=$([Ocp]::GetSystemMetrics(0)) h=$([Ocp]::GetSystemMetrics(1)) dpiaware=$([int]$dpiAware)"
[void][Ocp]::SetForegroundWindow($hwnd)
Start-Sleep -Milliseconds 1000
$root = [System.Windows.Automation.AutomationElement]::FromHandle($hwnd)
$wr = $root.Current.BoundingRectangle

function OcpNav {
    $ct = [System.Windows.Automation.AutomationElement]::ControlTypeProperty
    $types = 'ListItem', 'TabItem', 'Button', 'MenuItem' | ForEach-Object {
        New-Object System.Windows.Automation.PropertyCondition($ct, [System.Windows.Automation.ControlType]::$_) }
    $cond = New-Object System.Windows.Automation.OrCondition($types)
    foreach ($e in $root.FindAll([System.Windows.Automation.TreeScope]::Descendants, $cond)) {
        $r = $e.Current.BoundingRectangle
        if ($r.Width -le 0 -or $r.Left -gt $wr.Left + 360) { continue }
        [pscustomobject]@{ type = $e.Current.ControlType.ProgrammaticName -replace '^ControlType\.', ''; id = $e.Current.AutomationId
            name = $e.Current.Name; x = [int]$r.Left; y = [int]$r.Top; w = [int]$r.Width; h = [int]$r.Height; el = $e }
    }
}

$nav = @(OcpNav)
"WINDOW process=$Process hwnd=0x{0:x} rect={1},{2},{3}x{4} navitems={5}" -f [int64]$hwnd, [int]$wr.Left, [int]$wr.Top, [int]$wr.Width, [int]$wr.Height, $nav.Count
if ($Mode -eq 'dump') {
    $nav | ForEach-Object { "NAV type={0} id='{1}' rect={2},{3},{4}x{5} name='{6}'" -f $_.type, $_.id, $_.x, $_.y, $_.w, $_.h, $_.name }
    exit 0
}

$ids = $Targets -split ','
if ($ids.Count -ne 2) { "RESULT BADARGS -Targets needs two automation ids"; exit 2 }
$a = $nav | Where-Object { $_.id -eq $ids[0] } | Select-Object -First 1
$b = $nav | Where-Object { $_.id -eq $ids[1] } | Select-Object -First 1
if (-not $a -or -not $b) { "RESULT NOTARGET a=$([bool]$a) b=$([bool]$b)"; exit 2 }
# The content pane: right of the left bar, inside the window.
$navRight = ($nav | ForEach-Object { $_.x + $_.w } | Measure-Object -Maximum).Maximum
$px = [int]$navRight + 16; $py = [int]$wr.Top + 80
$pw = [int]($wr.Left + $wr.Width) - 16 - $px; $ph = [int]($wr.Top + $wr.Height) - 16 - $py
"PANE rect=$px,$py,${pw}x$ph"
if ($pw -lt 100 -or $ph -lt 100) { "RESULT BADPANE (a left-bar item reaches past the bar? read -Mode dump)"; exit 2 }

function OcpSelected([object]$item) {
    $p = $null
    if ($item.el.TryGetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern, [ref]$p)) {
        return [int]$p.Current.IsSelected }
    return -1
}

function OcpSelect([object]$item) {
    $p = $null
    if ($item.el.TryGetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern, [ref]$p)) { $p.Select() }
    elseif ($item.el.TryGetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern, [ref]$p)) { $p.Invoke() }
    else { "RESULT NOPATTERN '$($item.id)' has neither SelectionItem nor Invoke"; exit 2 }
}

if ($Mode -eq 'watch') {
    $prev = [Ocp]::OcpHash($px, $py, $pw, $ph); $sw = [System.Diagnostics.Stopwatch]::StartNew(); $samples = 0
    "WATCH start=$((Get-Date).ToString('HH:mm:ss.fff', $inv)) seconds=$Seconds"
    while ($sw.ElapsedMilliseconds -lt $Seconds * 1000) {
        $h = [Ocp]::OcpHash($px, $py, $pw, $ph); $samples++
        if ($h -ne $prev) { "CHANGE t=$((Get-Date).ToString('HH:mm:ss.fff', $inv)) a_sel=$(OcpSelected $a) b_sel=$(OcpSelected $b)"; $prev = $h }
    }
    "RESULT WATCHED samples=$samples ms_per_sample=$([int]($sw.ElapsedMilliseconds / [math]::Max(1, $samples)))"
    exit 0
}

if ($Mode -eq 'hold') {
    $ga = 'HKLM:\SOFTWARE\Invisible Things Lab\Qubes Tools\gui-agent'
    if ((Get-ItemProperty -Path $ga -Name DragSim -ErrorAction SilentlyContinue).DragSim -ne 1) {
        "RESULT NODRAGSIM DragSim is not 1 under the gui-agent key (it is read at agent start)"; exit 2 }
    foreach ($kv in @(@('DragSimMs', $HoldMs), @('DragSimAmpPx', 0), @('DragSimHwnd', [int]$hwnd))) {
        Set-ItemProperty -Path $ga -Name $kv[0] -Value $kv[1] -Type DWord }
    # Start from A, still: every run then switches the pane. -SelectAfterMs below 0 selects inside the hold.
    OcpSelect $a
    Start-Sleep -Milliseconds 2000
    $prev = [Ocp]::OcpHash($px, $py, $pw, $ph); $sw = [System.Diagnostics.Stopwatch]::StartNew()
    if ($Kind -ne 'none') {
        # The agent's poller clears DragSimGo just before its press: that is t=0 of the hold.
        Set-ItemProperty -Path $ga -Name DragSimGo -Value 1 -Type DWord
        while ((Get-ItemProperty -Path $ga -Name DragSimGo).DragSimGo -ne 0) {
            if ($sw.ElapsedMilliseconds -gt 3000) { "RESULT NOTTAKEN DragSimGo still 1 after 3 s (poller not up?)"; exit 2 }
            Start-Sleep -Milliseconds 5 }
    }
    $sw.Restart()
    "HOLD armed=$((Get-Date).ToString('HH:mm:ss.fff', $inv)) kind=$Kind hold_ms=$HoldMs select_at_ms=$($HoldMs + $SelectAfterMs)"
    $selected = $false
    while ($sw.ElapsedMilliseconds -lt $HoldMs + $SelectAfterMs + 6000) {
        if (-not $selected -and $sw.ElapsedMilliseconds -ge $HoldMs + $SelectAfterMs) {
            OcpSelect $b
            "SELECT t=$((Get-Date).ToString('HH:mm:ss.fff', $inv)) to='$($b.id)'"; $selected = $true
        }
        $h = [Ocp]::OcpHash($px, $py, $pw, $ph)
        if ($h -ne $prev) {
            # A change before the Select is the press's own doing (search box, move loop): the run is void.
            "CHANGE t=$((Get-Date).ToString('HH:mm:ss.fff', $inv)) b_sel=$(OcpSelected $b)$(if (-not $selected) { ' BEFORE-SELECT' })"
            $prev = $h }
    }
    "RESULT HELD end=$((Get-Date).ToString('HH:mm:ss.fff', $inv)) go_reset=$((Get-ItemProperty -Path $ga -Name DragSimGo).DragSimGo)"
    exit 0
}
# Down moves the left bar's focus to the item below; a and b are taken in screen order.
$aboveFirst = $a.y -lt $b.y

function OcpTrial([object]$to, [bool]$towardsB) {
    $h0 = [Ocp]::OcpHash($px, $py, $pw, $ph)
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $t0 = (Get-Date).ToString('HH:mm:ss.fff', $inv)
    if ($Kind -eq 'click') {
        $cx = $to.x + [int]($to.w / 2); $cy = $to.y + [int]($to.h / 2)
        [void][Ocp]::Mouse($cx, $cy, 0x0001)
        Start-Sleep -Milliseconds 30
        $t0 = (Get-Date).ToString('HH:mm:ss.fff', $inv); $sw.Restart()
        [void][Ocp]::Mouse($cx, $cy, 0x0002)
        Start-Sleep -Milliseconds 60
        [void][Ocp]::Mouse($cx, $cy, 0x0004)
    } elseif ($Kind -eq 'key') {
        $vk = if ($towardsB -eq $aboveFirst) { 0x28 } else { 0x26 }   # VK_DOWN / VK_UP
        [void][Ocp]::Key($vk, $false); [void][Ocp]::Key($vk, $true)
    }
    $first = -1; $last = -1; $prev = $h0; $changes = 0; $samples = 0
    while ($sw.ElapsedMilliseconds -lt $BudgetMs) {
        $h = [Ocp]::OcpHash($px, $py, $pw, $ph); $samples++
        $ms = $sw.ElapsedMilliseconds
        if ($h -ne $prev) { $changes++; $last = $ms; if ($first -lt 0) { $first = $ms }; $prev = $h }
        elseif ($first -ge 0 -and $ms - $last -ge $SettleMs) { break }
    }
    "TRIAL kind=$Kind to='$($to.id)' t0=$t0 first_ms=$first last_ms=$last changes=$changes samples=$samples " +
        "ms_per_sample=$([int]($sw.ElapsedMilliseconds / [math]::Max(1, $samples))) selected=$(OcpSelected $to) " +
        "timedout=$([int]($first -lt 0 -or $sw.ElapsedMilliseconds -ge $BudgetMs))"
}

# Start on A, so every trial switches the pane (none: nothing is pressed at all).
if ($Kind -eq 'key') { $a.el.SetFocus() } elseif ($Kind -eq 'click') { [void][Ocp]::Mouse($a.x + 5, $a.y + 5, 0x0001); [void][Ocp]::Mouse($a.x + 5, $a.y + 5, 0x0002); [void][Ocp]::Mouse($a.x + 5, $a.y + 5, 0x0004) }
Start-Sleep -Milliseconds 3000
for ($t = 0; $t -lt $Trials; $t++) {
    $towardsB = ($t % 2) -eq 0
    OcpTrial $(if ($towardsB) { $b } else { $a }) $towardsB
    Start-Sleep -Milliseconds $GapMs
}
"RESULT DONE trials=$Trials"
