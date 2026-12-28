# wininet-machine-proxy.ps1 - the MACHINE WinINet connection proxy of a template (ADR-updater section 18 point 1).
# Dot-sourced by install-updater-agent.ps1 (step 9b) and qubes-windows-update.ps1 (Set-ProxyConfiguration), from beside them.
#
# Windows Update takes the proxy for its service-registration (SLS) lookup from WinINet's MACHINE connection settings -
# HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Internet Settings\Connections DefaultConnectionSettings, in force while the
# per-machine policy ProxySettingsPerUser=0 is - as they stand at sign-in. The legacy values ProxyEnable/ProxyServer/
# ProxyOverride beside them are NOT that setting: with only those written, the lookup went DIRECT and failed 0x8024402C in
# 5-20 ms, on every pass and across restarts. Measured 2026-12-13 on a qwt-ng sc template (26100.4349, nothing on it that
# loads WinINet at the machine level): no DefaultConnectionSettings, never updated; a clone of it given only this file's
# InternetSetOption call (as SYSTEM, policy in force: HKLM DefaultConnectionSettings appeared, flags DIRECT|PROXY), then
# restarted, was updated by dom0's pass. A --iso 26300 template HAD the value after its first pass and updated after one
# restart; what wrote it there was not identified.
# The call is Microsoft's documented one (learn.microsoft.com/windows/win32/wininet/setting-and-retrieving-internet-options,
# "Setting Connection Options"): the stored format is WinINet's, and that page says not to write it with registry functions.
# Removal (ensure-autologon part 7, qwtng-netsetup.cs) deletes the values instead: absent is the state of a fresh install.

function Test-MachineConnectionProxy([string]$Server) {
    $k = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Internet Settings\Connections'
    $v = (Get-ItemProperty -LiteralPath $k -Name DefaultConnectionSettings -ErrorAction SilentlyContinue).DefaultConnectionSettings
    return ($null -ne $v) -and ([Text.Encoding]::ASCII.GetString([byte[]]$v).Contains($Server))
}

# Throws when the call fails or the machine setting does not name $Server afterwards (the per-machine policy was not in force,
# so WinINet wrote the caller's own settings): a caller that logs success must have it in HKLM.
function Set-MachineConnectionProxy([string]$Server, [string]$Bypass) {
    if (-not ('QwtWinInet' -as [type])) {
        Add-Type -TypeDefinition @'
using System; using System.Runtime.InteropServices;
public static class QwtWinInet {
  [StructLayout(LayoutKind.Sequential)] struct Opt { public int dwOption; public IntPtr value; }
  [StructLayout(LayoutKind.Sequential)] struct OptList { public int dwSize; public IntPtr pszConnection; public int dwOptionCount; public int dwOptionError; public IntPtr pOptions; }
  [DllImport("wininet.dll", SetLastError = true)] static extern bool InternetSetOptionW(IntPtr h, int opt, IntPtr buf, int len);
  // INTERNET_OPTION_PER_CONNECTION_OPTION (75) on the NULL handle = the default (LAN) connection: FLAGS (1) = PROXY_TYPE_DIRECT|
  // PROXY_TYPE_PROXY, PROXY_SERVER (2), PROXY_BYPASS (3); then SETTINGS_CHANGED (39) and REFRESH (37). 0 = done, else the error.
  public static int SetLanProxy(string server, string bypass) {
    int optSize = Marshal.SizeOf(typeof(Opt));
    IntPtr opts = Marshal.AllocCoTaskMem(optSize * 3);
    IntPtr s = Marshal.StringToHGlobalUni(server), b = Marshal.StringToHGlobalUni(bypass);
    try {
      Marshal.StructureToPtr(new Opt { dwOption = 1, value = (IntPtr)3 }, opts, false);
      Marshal.StructureToPtr(new Opt { dwOption = 2, value = s }, opts + optSize, false);
      Marshal.StructureToPtr(new Opt { dwOption = 3, value = b }, opts + optSize * 2, false);
      OptList l = new OptList { dwSize = Marshal.SizeOf(typeof(OptList)), pszConnection = IntPtr.Zero, dwOptionCount = 3, pOptions = opts };
      IntPtr lp = Marshal.AllocCoTaskMem(l.dwSize);
      try {
        Marshal.StructureToPtr(l, lp, false);
        if (!InternetSetOptionW(IntPtr.Zero, 75, lp, l.dwSize)) return Marshal.GetLastWin32Error();
        InternetSetOptionW(IntPtr.Zero, 39, IntPtr.Zero, 0);
        InternetSetOptionW(IntPtr.Zero, 37, IntPtr.Zero, 0);
        return 0;
      } finally { Marshal.FreeCoTaskMem(lp); }
    } finally { Marshal.FreeHGlobal(s); Marshal.FreeHGlobal(b); Marshal.FreeCoTaskMem(opts); }
  }
}
'@
    }
    $rc = [QwtWinInet]::SetLanProxy($Server, $Bypass)
    if ($rc -ne 0) { throw "InternetSetOption(PER_CONNECTION_OPTION) failed, error $rc" }
    if (-not (Test-MachineConnectionProxy $Server)) {
        throw 'InternetSetOption succeeded but HKLM DefaultConnectionSettings does not name the proxy (was ProxySettingsPerUser=0 in force?)'
    }
}
