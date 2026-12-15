# repair-aliases.ps1 - app execution aliases that MoveUsers turned into directories become files again. One shot.
#
# relocate-dir copied every reparse point as a directory until core-agent d308395 (io.c FileCopyReparsePoint), and an
# app execution alias is a FILE: in every profile it relocated, %LOCALAPPDATA%\Microsoft\WindowsApps\winget.exe
# (python.exe, wt.exe ...) kept the right reparse data and could not be run - 'winget' is not recognized, by name or by
# full path (measured 2026-12-15, win11r-qwt and a serviceable core). Each directory there that carries
# IO_REPARSE_TAG_APPEXECLINK becomes an empty file with the same reparse data.
#
# Run by Install-QwtImproved.ps1 at the finish step of every install and upgrade (a template is repaired by
# `qwt-ng upgrade`), and by `qwt-ng repair-aliases <qube>` for an AppVM made before its template was upgraded: an
# AppVM's profiles live on its own private volume, which the template's install never touches. Needs SYSTEM or an
# administrator. Prints RESULT DONE|FAILED rewritten=<n> failed=<n>, and a LOG line per alias it could not rewrite.
# Windows PowerShell 5.1.
$ErrorActionPreference = 'Stop'
try {
    Add-Type @'
using System; using System.Runtime.InteropServices; using Microsoft.Win32.SafeHandles;
public static class QwtAppExecAlias {
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern SafeFileHandle CreateFile(string n, uint acc, uint share, IntPtr sa, uint disp, uint flags, IntPtr t);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool DeviceIoControl(SafeFileHandle h, uint code, byte[] inb, int inl, byte[] outb, int outl, out int ret, IntPtr ov);
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)] static extern bool RemoveDirectory(string n);
    // 0 rewritten, 1 not an app execution alias (left alone), any other value the Win32 error of the step that failed
    public static int Rewrite(string path) {
        byte[] buf = new byte[16384]; int got;
        using (var h = CreateFile(path, 0x80000000, 7, IntPtr.Zero, 3, 0x02000000 | 0x00200000, IntPtr.Zero)) {
            if (h.IsInvalid) return Marshal.GetLastWin32Error();
            if (!DeviceIoControl(h, 0x900A8, null, 0, buf, buf.Length, out got, IntPtr.Zero)) return Marshal.GetLastWin32Error();
        }
        if (BitConverter.ToUInt32(buf, 0) != 0x8000001B) return 1;
        if (!RemoveDirectory(path)) return Marshal.GetLastWin32Error();
        using (var f = CreateFile(path, 0xC0000000, 0, IntPtr.Zero, 1, 0x20 | 0x00200000, IntPtr.Zero)) {
            if (f.IsInvalid) return Marshal.GetLastWin32Error();
            byte[] set = new byte[got]; Array.Copy(buf, set, got); int r;
            if (!DeviceIoControl(f, 0x900A4, set, set.Length, null, 0, out r, IntPtr.Zero)) return Marshal.GetLastWin32Error();
        }
        return 0;
    }
}
'@
} catch {
    'RESULT FAILED rewritten=0 failed=0 the repair helper did not compile: ' + $_.Exception.Message
    exit 1
}
$fixed = 0; $failed = 0
foreach ($k in @(Get-ChildItem 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList' -EA SilentlyContinue)) {
    if ($k.PSChildName -notlike 'S-1-5-21-*') { continue }
    $img = [Environment]::ExpandEnvironmentVariables([string](Get-ItemProperty -LiteralPath $k.PSPath -Name ProfileImagePath -EA SilentlyContinue).ProfileImagePath)
    if (-not $img) { continue }
    $wa = Join-Path $img 'AppData\Local\Microsoft\WindowsApps'
    # The aliases on PATH sit at the top; each package keeps its own copy one level down
    # (WindowsApps\Microsoft.DesktopAppInstaller_8wekyb3d8bbwe\winget.exe), and App Installer's re-registration
    # failed on that one (0x80073CF6, "Cannot create a file when that file already exists").
    $plain = @(Get-ChildItem -LiteralPath $wa -Directory -Force -EA SilentlyContinue |
               Where-Object { -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) } | ForEach-Object FullName)
    foreach ($dir in @($wa) + $plain) {
        foreach ($d in @(Get-ChildItem -LiteralPath $dir -Directory -Force -EA SilentlyContinue)) {
            if (-not ($d.Attributes -band [IO.FileAttributes]::ReparsePoint)) { continue }
            $rc = [QwtAppExecAlias]::Rewrite($d.FullName)
            if ($rc -eq 0) { $fixed++ }
            elseif ($rc -ne 1) { $failed++; "LOG app execution alias $($d.FullName): not rewritten, Win32 error $rc" }
        }
    }
}
if ($failed -gt 0) { "RESULT FAILED rewritten=$fixed failed=$failed"; exit 1 }
"RESULT DONE rewritten=$fixed failed=0"
exit 0
