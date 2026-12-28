# verify-kbdlayouts.ps1 <dir> - prove the keyboard layout DLLs tools/kbdmap/gen-kbdlayout-dll.py generated type what
# XKB types. <dir> holds the built kbdq*.dll beside the generator's layouts.tsv and expect.tsv. Per layout: the DLL is
# copied into System32 and registered under Control\Keyboard Layouts\<KLID> (Layout File, Layout Text, Layout Id) - the
# same three values the installer writes - then LoadKeyboardLayout(KLID) and, per scancode and level (0 none, 1 Shift,
# 2 AltGr = Ctrl+Alt, 3 Shift+AltGr), ToUnicodeEx with flag 4 (the keyboard state is not changed, so a dead key leaves
# nothing behind) against expect.tsv: char:XXXX one character, dead:XXXX a dead key whose character that is, none
# nothing typed. gap rows are the generator's own listed gaps and are not checked. Run elevated (CI's runner is):
# registering a layout writes HKLM. Exit 0 every layout loaded and every key matched; 1 otherwise, the misses printed.
param([Parameter(Mandatory)][string]$Dir)
$ErrorActionPreference = 'Stop'
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class KbdCheck {
    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern IntPtr LoadKeyboardLayoutW(string klid, uint flags);
    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool UnloadKeyboardLayout(IntPtr hkl);
    [DllImport("user32.dll")]
    public static extern uint MapVirtualKeyExW(uint code, uint mapType, IntPtr hkl);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    public static extern int ToUnicodeEx(uint vk, uint sc, byte[] state, StringBuilder buf, int cch, uint flags, IntPtr hkl);
    // What the layout types at one scancode and level: char:XXXX, dead:XXXX or none.
    public static string Type(IntPtr hkl, uint sc, int level) {
        uint vk = MapVirtualKeyExW(sc, 1, hkl);
        if (vk == 0) return "none";        // the scancode gives no VK: the key types nothing
        byte[] st = new byte[256];
        if (level == 1 || level == 3) { st[0x10] = 0x80; st[0xA0] = 0x80; }
        if (level >= 2) { st[0x11] = 0x80; st[0xA2] = 0x80; st[0x12] = 0x80; st[0xA5] = 0x80; }
        StringBuilder b = new StringBuilder(16);
        int rc = ToUnicodeEx(vk, sc, st, b, 16, 4, hkl);
        if (rc == 0) return "none";
        if (rc < 0) return "dead:" + ((int)b[0]).ToString("x4");
        if (rc == 1) return "char:" + ((int)b[0]).ToString("x4");
        return "multi:" + b.ToString(0, rc);
    }
}
'@
$sys = [Environment]::GetFolderPath('System')
$root = 'HKLM:\SYSTEM\CurrentControlSet\Control\Keyboard Layouts'
$layouts = Get-Content -Encoding UTF8 (Join-Path $Dir 'layouts.tsv') | Where-Object { $_ -and -not $_.StartsWith('#') } |
    ForEach-Object { $f = $_ -split "`t"; [pscustomobject]@{ Name = "$($f[0])($($f[1]))"; Klid = $f[2]; LayoutId = $f[3]; File = $f[4]; Text = $f[5] } }
$expect = Get-Content -Encoding UTF8 (Join-Path $Dir 'expect.tsv') | Where-Object { $_ -and -not $_.StartsWith('#') } |
    ForEach-Object { $f = $_ -split "`t"; [pscustomobject]@{ Klid = $f[0]; Sc = [Convert]::ToUInt32($f[1], 16); Level = [int]$f[2]; Want = $f[3] } } |
    Group-Object Klid -AsHashTable
$bad = 0; $checked = 0; $failedLayouts = @()
foreach ($l in $layouts) {
    Copy-Item -LiteralPath (Join-Path $Dir $l.File) -Destination (Join-Path $sys $l.File) -Force
    $k = Join-Path $root $l.Klid
    New-Item -Path $k -Force | Out-Null
    Set-ItemProperty -Path $k -Name 'Layout File' -Value $l.File
    Set-ItemProperty -Path $k -Name 'Layout Text' -Value $l.Text
    Set-ItemProperty -Path $k -Name 'Layout Id' -Value $l.LayoutId
    $hkl = [KbdCheck]::LoadKeyboardLayoutW($l.Klid, 0x80)   # KLF_NOTELLSHELL
    $hi = ([int64]$hkl -shr 16) -band 0xFFFF
    $wantHi = 0xF000 -bor ([Convert]::ToInt32($l.LayoutId, 16) -band 0x0FFF)
    if ($hkl -eq [IntPtr]::Zero -or $hi -ne $wantHi) {
        "LOAD FAIL $($l.Name) $($l.Klid): hkl=0x$(([int64]$hkl).ToString('x')) (want high word 0x$($wantHi.ToString('x'))) err=$([Runtime.InteropServices.Marshal]::GetLastWin32Error())"
        $bad++; $failedLayouts += $l.Name; continue
    }
    $miss = @()
    foreach ($e in $expect[$l.Klid]) {
        if ($e.Want -eq 'gap') { continue }
        $checked++
        $got = [KbdCheck]::Type($hkl, $e.Sc, $e.Level)
        if ($got -ne $e.Want) { $miss += "sc $($e.Sc.ToString('x2')) level $($e.Level): want $($e.Want) got $got" }
    }
    if ($miss.Count) {
        "MISMATCH $($l.Name) $($l.Klid): $($miss.Count) keys; first: $(($miss | Select-Object -First 6) -join '; ')"
        $bad += $miss.Count; $failedLayouts += $l.Name
    }
    [void][KbdCheck]::UnloadKeyboardLayout($hkl)
}
"verify-kbdlayouts: $($layouts.Count) layouts, $checked keys checked, $bad misses, failed layouts: $($failedLayouts.Count) $($failedLayouts -join ' ')"
if ($bad) { exit 1 }
exit 0
