# Netvm-free PV NIC self-priming: install on a TEMPLATE (persistent root). AppVMs need nothing.
#
# WHY (measured 2026-08-17/18; verified in pvdrivers source 2026-08-18; adversarially reviewed):
# the first time a vif appears, xenvif's NET-child START handler fails with
# STATUS_PNP_REBOOT_REQUIRED (problem 14) unless the boot-time emulated-NIC unplug already
# happened in that same boot. The unplug is gated on Services\XEN\Unplug\NICS, which xen.sys
# CONSUMES (delete-on-read) at every boot and VETOES unless some Enum\XENBUS subkey name
# contains 'VIF'. An AppVM's volatile root discards the half-finished install every boot ->
# endless reset loop. Seeding the latch + veto key makes the per-boot fresh install complete in
# ONE boot at problem 0, no netvm ever attached (measured). What the latch does NOT provide is
# L3 config: the adapter is born with a new NetCfgInstanceId every boot, no DHCP exists on the
# PV vif path (the DHCP server lives in the stubdom and serves only the emulated NIC), and
# stock network-setup.exe runs once at QrexecAgent start - usually before the install finishes -
# then maps "no matching adapter" to silent success. Hence APIPA.
#
# THIS INSTALLER is transactional (panel amendment A2-op): it registers and verifies the tasks
# FIRST; the latch is only ever armed BY the task, so a failed registration leaves the template
# un-latched (the known LOUD crash state), never latched-without-applier (the forbidden SILENT
# APIPA state).
#
# Tasks registered (both SYSTEM):
#   QubesPvNic       boot trigger + NetworkProfile event 10000: re-arm latch, then bounded
#                    verify-retry of the applier with settle re-verification; loud on failure
#                    (marker file + event log + interactive msg - amendment A4).
#   QubesPvNicRearm  System/User32 event 1074 (shutdown initiated): re-arm only. Covers the
#                    'boot -> QWT/PV upgrade rewrites NICS=0 (INF has no NOCLOBBER) -> shutdown'
#                    clobber and boots that die before the startup task (amendment A3).
#
# Also seeds (amendment A9): NewNetworkWindowOff, DriverSearching SearchOrderConfig=0 (no WU
# driver search on the per-boot install), powercfg /h off (no fast-startup hive weirdness).
#
# Output: one MARKJSON line consumed by the harness.
$ErrorActionPreference = 'SilentlyContinue'
# This run's own start: the verdict's bootlog is the payload log written from here on (see bootlog below).
$primeStart = Get-Date

$bindir   = 'C:\Program Files\Qubes Tools\bin'
$payload  = Join-Path $bindir 'pvnic-boot.ps1'
$fail = @{}

# "Is QWT installed here?" - do NOT sentinel on network-setup.exe. That binary is RETIRED (this
# applier replaced it), so once it stops shipping, keying off it would abort on a perfectly good
# install. qrexec-agent.exe is the right sentinel: it is the core of QWT, always present, and
# nothing we do removes it.
if (-not (Test-Path (Join-Path $bindir 'qrexec-agent.exe'))) {
    Write-Output 'MARKJSON'
    [pscustomobject]@{ ok=$false; error='qrexec-agent.exe not found in the QWT bin dir - QWT not installed?' } | ConvertTo-Json -Compress
    exit 1
}

# RETIRE the stock network applier. QWT's own "Autostart" value makes QrexecAgent run
# network-setup.exe at every agent start - which, now that this applier owns the same job, means TWO
# mechanisms writing the same L3 config at different moments. That is precisely the sort of split
# that makes a boot non-deterministic, and the stock one runs at the worst possible time (usually
# before the install has finished). Clear it here, where the replacement is installed, so the
# hand-over happens in one step rather than leaving both live.
$qwtKey = 'HKLM:\SOFTWARE\Invisible Things Lab\Qubes Tools'
try {
    $auto = (Get-ItemProperty -Path $qwtKey -Name Autostart -EA SilentlyContinue).Autostart
    if ($auto -and $auto -match 'network-setup\.exe') {
        Remove-ItemProperty -Path $qwtKey -Name Autostart -EA Stop
        Write-Output "retired stock autostart: $auto"
    } elseif ($auto) {
        Write-Output "left Autostart alone (not network-setup.exe): $auto"
    }
} catch { Write-Output "[WARN] could not clear the stock Autostart value: $($_.Exception.Message)" }

# ============ REPLACE network-setup.exe FOR GOOD ============================================
# The stock binary is DELETED and its job taken over by an auto-start service. Everything below is
# shaped by what was measured on 2026-08-23; none of it is preference:
#
#   * Clearing QWT's Autostart value does NOT stop it. With no Autostart present it still ran twice
#     per boot, and the second run did "Deleting IP <addr> / Adding IP" - tearing down an address
#     that was already correct. That was the last per-boot outage.
#   * Just deleting it is worse (first traffic 20s -> 39s): QrexecAgent is a SERVICE and its call is
#     the earliest thing that configures the guest; our scheduled task does not run until ~25-29 s.
#     Hence a SERVICE here, not a task.
#   * WMI cannot do the job: EnableStatic returns 66 (invalid subnet mask) for the 255.255.255.255
#     that Qubes point-to-point routing uses. netsh accepts it.
#   * `netsh set address ... <gateway>` VALIDATES the gateway by PINGING it; a mirage netvm never
#     answers ICMP, which cost ~10 s. Address and default route are therefore set separately.
#   * qubesdb is NOT up at 12 s, so the settings are cached on the PRIVATE volume (Q:), which
#     survives an AppVM reboot where the root does not. qubesdb is still preferred when readable.
#   * APPLYING TOO EARLY KILLS THE APPVM. With an applier that configured at ~14-18 s the guest
#     booted, answered qrexec, then HALTED ITSELF - the PV NIC install is still in flight and the
#     reset behaviour the latch exists to prevent takes over. So the service WAITS for the adapter
#     to report OperationalStatus.Up before touching it, and applies exactly once per boot.
$nsPath  = Join-Path $bindir 'network-setup.exe'
$svcExe  = Join-Path $bindir 'qwtng-netsetup.exe'
$svcSrc  = Join-Path $env:TEMP 'qwtng-netsetup.cs'
$svcOut  = Join-Path $env:TEMP 'qwtng-netsetup.exe'
$csc = @(Get-ChildItem 'C:\Windows\Microsoft.NET\Framework64' -Filter csc.exe -Recurse -EA SilentlyContinue |
         Sort-Object FullName -Descending | Select-Object -First 1).FullName
if (-not $csc) { $fail['netsetup_no_csc'] = 'csc.exe not found' }
else {
    @'
// ---- NETSETUP-CS-BEGIN  (the markers bound the service source;
//      it is compiled on the guest by the .NET Framework csc, i.e. C# 5 - no newer syntax)
using System; using System.Diagnostics; using System.Runtime.InteropServices;
using System.Collections.Generic;
using System.ServiceProcess; using System.Net.NetworkInformation; using Microsoft.Win32;

public class QwtngNetSetup : ServiceBase {
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool SetDllDirectory(string path);
    [DllImport("qubesdb-client.dll", CallingConvention = CallingConvention.Cdecl)]
    static extern IntPtr qdb_open(IntPtr path);
    [DllImport("qubesdb-client.dll", CallingConvention = CallingConvention.Cdecl, CharSet = CharSet.Ansi)]
    static extern IntPtr qdb_read(IntPtr h, string path, out uint len);
    [DllImport("qubesdb-client.dll", CallingConvention = CallingConvention.Cdecl)]
    static extern void qdb_close(IntPtr h);
    // qdb_free is the DLL's own allocator's free, exported for exactly this case: a caller on a
    // different CRT (verified exported by the shipped DLL, round-trip tested 2026-08-25). Every
    // qdb_read buffer must go through it - the 4.3.6 build leaked all of them, plus one qdb_open
    // connection per 2 s reconcile tick, in a permanent SYSTEM service.
    [DllImport("qubesdb-client.dll", CallingConvention = CallingConvention.Cdecl)]
    static extern void qdb_free(IntPtr p);
    // PnP presence, for the vif cross-check (audit 2026-09-16 #11). The payload half asks
    // Get-PnpDevice -PresentOnly; this is the same question to the same configuration manager,
    // without pulling WMI into a service that runs 8-12 s into boot. No enumerator filter: with
    // pszFilter NULL and only the PRESENT flag the list is every present device instance ID, so
    // it cannot fail on a guest where the XENVIF enumerator does not exist yet.
    [DllImport("cfgmgr32.dll", CharSet = CharSet.Unicode)]
    static extern int CM_Get_Device_ID_List_SizeW(out uint len, string filter, uint flags);
    [DllImport("cfgmgr32.dll", CharSet = CharSet.Unicode)]
    static extern int CM_Get_Device_ID_ListW(string filter, char[] buffer, uint len, uint flags);
    const uint CM_GETIDLIST_FILTER_PRESENT = 0x00000100;

    // ASK THE DAEMON NOTHING UNTIL IT IS RUNNING. MEASURED 2026-10-09 on win11-acc: this service
    // starts ~190 s into an install boot, calls qdb_open while OUR OWN stage 2 has QdbDaemon
    // stopped (the install RESULT records vchan_prestop: QdbDaemon=absent), and that ONE failed
    // open costs TWELVE ERROR lines in the client DLL's log - six
    // "QioWriteBuffer: WriteFile failed with error 0xe8: The pipe is being closed." and six
    // "send_command_to_daemon: write to daemon failed with error 0xe8" - all in the same
    // millisecond. The retry below then succeeds and this service logs the correct verdict, so
    // nothing was ever LOST; what it cost was 12 of the 27 error lines the build under test wrote
    // in that capture, and the owner's gate condition is a CLEAN error log. The baseline may not
    // excuse them (tools/log-sweep.py: "an exemption from the BASELINE would be hiding"), so the
    // fix is to stop causing them: discover readiness by ASKING THE SCM instead of by failing.
    // TRI-STATE ON PURPOSE: 1 running, 0 installed-but-not-running, -1 unknown. We wait only while
    // it is DEFINITELY installed and not running, so a guest where QdbDaemon does not exist yet
    // behaves exactly as before instead of sitting out a new wait.
    static int QdbState() {
        try {
            using (ServiceController sc = new ServiceController("QdbDaemon"))
                return sc.Status == ServiceControllerStatus.Running ? 1 : 0;
        } catch { return -1; }
    }

    const string STAMP = @"C:\ProgramData\QubesNetSetup.applied";
    const string CACHE = @"Q:\qwtng-netcfg.txt";
    // Machine-readable anomaly marker, same shape as the task's QubesPvNic-FAILED.txt. Written when a
    // fallback fires (qubesdb never opened -> cache) or a bounded wait ends without its adapter. A
    // log line alone let the harness's network cell PASS on stale addressing.
    const string MARK  = @"C:\ProgramData\QubesNetSetup-FAILED.txt";

    static void Loud(string why) {
        Log('E', why);
        try { System.IO.File.WriteAllText(MARK, "QubesNetSetup FAILED: " + why + " at " + DateTime.Now.ToString("o") + "\r\n"); } catch { }
        try {
            if (!EventLog.SourceExists("QubesNetSetup")) EventLog.CreateEventSource("QubesNetSetup", "Application");
            EventLog.WriteEntry("QubesNetSetup", "PV NIC applier: " + why, EventLogEntryType.Error, 1000);
        } catch { }
    }

    // THE ONE LOG DIRECTORY (docs/ADR-logging.md, Decision 2026-11-01): <LogDir>\qwtng-netsetup-<yyyyMMdd>.log, written
    // by the windows-utils library (QwtLog, below) - the file it already writes from this process under the process name
    // (its qubesdb client logs there): one process, one file. It replaces C:\ProgramData\QubesNetSetup.log and
    // Q:\qwtng-netsetup.log: LogDir is the private volume's Q:\Qubes Logs on a Qubes guest, so what the previous boot did
    // still survives an AppVM's volatile C:.
    // 'I' unless the call site reports a failure (E) or an anomaly (W). The uptime stays in the text: this
    // service's lines are read against boot timing (how far into a boot it applied, waited, gave up).
    static void Log(string m) { Log('I', m); }
    static void Log(char level, string m) {
        QwtLog.Write(level, "up=" + ((int)TimeSpan.FromMilliseconds(Environment.TickCount).TotalSeconds) + "s " + m);
    }
    static string Rd(IntPtr h, string k) {
        uint len; IntPtr p = qdb_read(h, k, out len);
        if (p == IntPtr.Zero) return null;
        try { return len == 0 ? null : Marshal.PtrToStringAnsi(p, (int)len); }
        finally { qdb_free(p); }
    }
    static string xenGuidLastReport = null;
    static string XenGuid() {
        const string cls = @"SYSTEM\CurrentControlSet\Control\Class\{4D36E972-E325-11CE-BFC1-08002BE10318}";
        // ALL matching class entries, not the first. A persistent root (StandaloneVM, template with a
        // reinstalled PV package) accumulates a second 'Xen PV Network Device' entry; the dead one
        // sorts first, Work() then waits 180 s for an adapter that never comes and Reconcile() ticks
        // forever believing the config is right (ConfigIsRight defaults true on an absent guid) - a
        // live netvm change is then never repaired by this service, with nothing loud anywhere.
        List<string> cands = new List<string>();
        using (RegistryKey k = Registry.LocalMachine.OpenSubKey(cls)) {
            if (k == null) return null;
            foreach (string sub in k.GetSubKeyNames())
                using (RegistryKey x = k.OpenSubKey(sub)) {
                    if (x == null) continue;
                    string d = x.GetValue("DriverDesc") as string;
                    string i = x.GetValue("NetCfgInstanceId") as string;
                    if (d != null && i != null &&
                        d.IndexOf("Xen", StringComparison.OrdinalIgnoreCase) >= 0 &&
                        d.IndexOf("Net", StringComparison.OrdinalIgnoreCase) >= 0) cands.Add(i);
                }
        }
        if (cands.Count == 0) return null;
        if (cands.Count == 1) return cands[0];
        // >1 candidate: the one that is a PRESENT interface wins. Fall back to the highest-numbered
        // class subkey (the newest instance; subkeys enumerate sorted 0000..NNNN) and say so ONCE
        // per distinct situation - this runs every reconcile tick, so it must not spam.
        string pick = null; int presentCount = 0;
        try {
            foreach (NetworkInterface ni in NetworkInterface.GetAllNetworkInterfaces())
                foreach (string c in cands)
                    if (string.Equals(ni.Id, c, StringComparison.OrdinalIgnoreCase)) { presentCount++; if (pick == null) pick = c; }
        } catch { }
        if (pick == null) pick = cands[cands.Count - 1];
        string report = cands.Count + " Xen net class entries, " + presentCount + " present, using " + pick;
        if (report != xenGuidLastReport) {
            xenGuidLastReport = report;
            if (presentCount == 1) Log(report);
            else Log('E', report + " (ambiguous - a stale class entry on this root; reconciler may target the wrong adapter)");
        }
        return pick;
    }
    // Runs netsh and RETURNS ITS VERDICT (audit 2026-09-16 #10: the exit code was never read, and
    // the WaitForExit(20000) result was not either, so a failed or hung netsh looked like a
    // successful one). Exit code, or -1 = could not start, -2 = no exit within netshTimeoutMs
    // (killed). Both streams are captured - netsh explains itself on stdout - and 'detail'
    // carries the whole thing to the log line and the failure marker.
    static int netshTimeoutMs = 20000;
    static int Netsh(string args, out string detail) {
        detail = "";
        var sb = new System.Text.StringBuilder();
        try {
            var psi = new ProcessStartInfo("netsh.exe", args);
            psi.UseShellExecute = false; psi.CreateNoWindow = true;
            psi.RedirectStandardOutput = true; psi.RedirectStandardError = true;
            using (var pr = Process.Start(psi)) {
                pr.OutputDataReceived += delegate(object s, DataReceivedEventArgs e) { if (e.Data != null) lock (sb) sb.Append(e.Data.Trim()).Append(' '); };
                pr.ErrorDataReceived  += delegate(object s, DataReceivedEventArgs e) { if (e.Data != null) lock (sb) sb.Append(e.Data.Trim()).Append(' '); };
                pr.BeginOutputReadLine(); pr.BeginErrorReadLine();
                int rc;
                if (pr.WaitForExit(netshTimeoutMs)) { pr.WaitForExit(); rc = pr.ExitCode; }   // the second wait drains the async readers
                else { try { pr.Kill(); } catch { } rc = -2; }
                detail = "netsh " + args + " rc=" + rc + (sb.Length > 0 ? " [" + sb.ToString().Trim() + "]" : "");
                if (rc != 0) Log('E', detail);
                return rc;
            }
        } catch (Exception e) {
            detail = "netsh " + args + " rc=-1 [" + e.Message + "]";
            Log('E', detail);
            return -1;
        }
    }

    // THE TEMPLATE'S UPDATES PROXY IS GONE BEFORE THE ADDRESS EXISTS (ADR-updater section 18 point 4). A template keeps
    // the proxy configured on its root (point 1), so every qube made from it boots with it, and nothing serves
    // 127.0.0.1:8082 there. This service is the only thing that gives the PV NIC an address (manual, DHCP disabled), so
    // removing the proxy here - from the LIVE qubesdb class, never the Q: cache an AppVM inherits from its template's
    // private volume - and before Apply means no process in this qube ever has a network while that proxy is set.
    // Measured 2026-11-19 on t11-fa (AppVM of a TemplateVM): sign-in at +33.5 s, ensure-autologon part 7 removed the
    // proxy at +86 s, and a page fetch in between failed "Unable to connect to the remote server". Part 7 stays as the
    // backstop for a boot whose qubesdb never answered (the cache path below, already Loud). OURS only, part 7's tests:
    // a WinHTTP or WinINET proxy that is not ours, and the policy value when the machine proxy is someone else's, stay.
    static void RemoveTemplateProxy(string vmClass) {
        const string ours = "127.0.0.1:8082";
        var done = new List<string>();
        try {
            string d;
            if (Netsh("winhttp show proxy", out d) == 0 && d.Contains(ours) && Netsh("winhttp reset proxy", out d) == 0)
                done.Add("WinHTTP proxy");
            string ps = null;
            using (RegistryKey k = Registry.LocalMachine.OpenSubKey(@"SOFTWARE\Microsoft\Windows\CurrentVersion\Internet Settings", true)) {
                if (k != null) {
                    ps = k.GetValue("ProxyServer") as string;
                    if (ps == ours) {
                        k.SetValue("ProxyEnable", 0, RegistryValueKind.DWord);
                        k.DeleteValue("ProxyServer", false); k.DeleteValue("ProxyOverride", false);
                        done.Add("machine WinINET proxy");
                    }
                }
            }
            if (string.IsNullOrEmpty(ps) || ps == ours)
                using (RegistryKey k = Registry.LocalMachine.OpenSubKey(@"SOFTWARE\Policies\Microsoft\Windows\CurrentVersion\Internet Settings", true)) {
                    if (k != null && k.GetValue("ProxySettingsPerUser") != null) { k.DeleteValue("ProxySettingsPerUser", false); done.Add("per-machine proxy policy"); }
                }
            // Revocation checking off goes whoever wrote it: on a qube with a network it weakens every WinINet connection.
            using (RegistryKey k = Registry.LocalMachine.OpenSubKey(@"SOFTWARE\Policies\Microsoft\Windows\CurrentVersion\Internet Settings", true)) {
                object cr = k == null ? null : k.GetValue("CertificateRevocation");
                if (cr is int && (int)cr == 0) { k.DeleteValue("CertificateRevocation", false); done.Add("revocation-check-off policy"); }
            }
            using (RegistryKey k = Registry.LocalMachine.OpenSubKey(@"SOFTWARE\Policies\Microsoft\Windows\AppInstaller", true)) {
                if (k != null && (k.GetValue("DefaultProxy") as string) == "http://" + ours) { k.DeleteValue("DefaultProxy", false); done.Add("winget proxy policy"); }
            }
            using (RegistryKey k = Registry.LocalMachine.OpenSubKey(@"SOFTWARE\Qubes\UpdatesProxy", true)) {
                if (k != null && k.GetValue("UpdaterPids") != null) { k.DeleteValue("UpdaterPids", false); done.Add("relay registration"); }
            }
        } catch (Exception e) {
            Log('E', "updates proxy: removing it on this " + vmClass + " failed - " + e.Message + " (ensure-autologon part 7 removes it after sign-in)");
            return;
        }
        Log(done.Count > 0 ? "updates proxy: removed on this " + vmClass + " before its address - " + string.Join(", ", done.ToArray())
                           : "updates proxy: none of ours on this " + vmClass);
    }

    // 1 = a PRESENT XENBUS VIF PDO (pre-driver) or XENVIF devnode exists, 0 = none, -1 = the probe
    // itself failed. PRESENT-filtered on purpose, exactly like the payload's Get-PnpDevice
    // -PresentOnly: a netvm once attached then removed leaves a GHOST devnode that must not count
    // as a live vif, or the no-netvm exit would wait out the whole deadline. Called every step of
    // the keys wait, so it reports only when its answer changes.
    static string vifLastReport = null;
    static int VifPresent() {
        string err = null, ids = ""; int found = 0;
        try {
            uint len;
            int cr = CM_Get_Device_ID_List_SizeW(out len, null, CM_GETIDLIST_FILTER_PRESENT);
            if (cr != 0) err = "CM_Get_Device_ID_List_Size CR=" + cr;
            else if (len > 0) {
                char[] buf = new char[len];
                cr = CM_Get_Device_ID_ListW(null, buf, len, CM_GETIDLIST_FILTER_PRESENT);
                if (cr != 0) err = "CM_Get_Device_ID_List CR=" + cr;
                else foreach (string id in new string(buf).Split(new char[] { '\0' }, StringSplitOptions.RemoveEmptyEntries))
                    if (id.StartsWith(@"XENBUS\VEN_XP0001&DEV_VIF", StringComparison.OrdinalIgnoreCase) ||
                        id.StartsWith(@"XENVIF\", StringComparison.OrdinalIgnoreCase)) { found++; ids += id + " "; }
            }
        } catch (Exception e) { err = "EXCEPTION " + e.Message; }
        string report = err != null ? "vif probe failed: " + err : (found > 0 ? "present vif device(s): " + ids.Trim() : "no present vif device");
        if (report != vifLastReport) { vifLastReport = report; Log(err != null ? 'E' : 'I', report); }
        return err != null ? -1 : (found > 0 ? 1 : 0);
    }

    // Bounded retry with the vif cross-check, ported from the payload half (its apply loop:
    // 'qubesdb up, vif present, /qubes-ip not yet published - waiting'). Audit 2026-09-16 #11
    // found this service deciding 'no netvm' from ONE cold read straight after qdb_open. dom0
    // writes /qubes-ip before the guest is unpaused, but on the first PV boot qubesdb can answer
    // before its keys have synced; so a PRESENT vif with no /qubes-ip means 'not yet', and only a
    // missing vif means 'no netvm'. A probe that cannot answer (-1) is NOT read as 'no vif' -
    // missing data waits and then fails, it never passes. verdict: keys | no-netvm | exhausted;
    // the caller Louds on exhausted. The stepMs sleep is a POLL, on purpose: the client has
    // watches (qdb_watch/qdb_read_watch) but no bounded read, and a thread parked in one forever
    // is what a permanent SYSTEM service must not accumulate. Ends LOUDLY at deadlineMs.
    public class NetvmKeys { public string ip, mask, gw, d1, d2; public string verdict = "", why = ""; }
    static NetvmKeys WaitForNetvmKeys(Func<string, string> rd, Func<int> vif, int deadlineMs, int stepMs) {
        NetvmKeys k = new NetvmKeys();
        int t0 = Environment.TickCount, passes = 0;
        while (true) {
            passes++;
            // ONE WAITING PASS, ONE READ - NOT FIVE. The client library logs EVERY failed qdb_read
            // twice at ERROR: once from the transport (QioWriteBuffer: WriteFile failed with error
            // 0xe8: The pipe is being closed) and once from its caller (send_command_to_daemon,
            // same 0xe8). So a pass over five keys while the pipe is closing wrote 10-12 ERROR
            // lines into our own log - measured on win11-nfy 2026-10-16: 12 of that run's 23
            // undeclared error lines, the single largest contributor to a metric whose max is 0.
            // No liveness guess is needed and none is made: this loop requires ip AND mask AND gw
            // together, so an absent /qubes-ip means there is nothing to apply whatever the reason,
            // and the other four reads cannot change that. Read ip first, skip the rest when it is
            // absent. (A /name liveness probe was tried first and is wrong: qdb_read returns NULL
            // both for "not published yet" and "daemon gone", so the probe only moves the guess -
            // and pvnic-netsetup-verdict-selftest caught it, because its reader serves no /name.)
            k.ip = rd("/qubes-ip");
            if (k.ip != null) {
                k.mask = rd("/qubes-netmask"); k.gw = rd("/qubes-gateway");
                k.d1 = rd("/qubes-primary-dns"); k.d2 = rd("/qubes-secondary-dns");
            }
            if (k.ip != null && k.mask != null && k.gw != null) {
                k.verdict = "keys";
                if (passes > 1) k.why = "published after " + (Environment.TickCount - t0) + " ms, " + passes + " reads";
                return k;
            }
            int v = vif();
            if (v == 0) { k.verdict = "no-netvm"; k.why = "no present vif device"; return k; }
            string state = v > 0 ? "vif present" : "vif probe FAILED";
            if (passes == 1) Log("qubesdb up, /qubes-ip absent, " + state + " - waiting for the keys (up to " + deadlineMs + " ms)");
            if (Environment.TickCount - t0 >= deadlineMs) {
                k.verdict = "exhausted"; k.why = state + " for " + deadlineMs + " ms, " + passes + " reads";
                return k;
            }
            System.Threading.Thread.Sleep(stepMs);
        }
    }

    // READ BACK what netsh was asked for, from the stack itself. Strict: false unless the named
    // adapter is Up AND carries the address AND a default route via that gateway - the payload
    // half's Applied() in NetworkInterface terms. Nothing here defaults to true; ConfigIsRight's
    // 'not our moment' default belongs to the reconciler's idle tick, not to a verdict.
    static bool ReadBack(string ifname, string ip, string gw, out string why) {
        why = "adapter '" + ifname + "' not found";
        try {
            foreach (NetworkInterface ni in NetworkInterface.GetAllNetworkInterfaces()) {
                if (!string.Equals(ni.Name, ifname, StringComparison.OrdinalIgnoreCase)) continue;
                if (ni.OperationalStatus != OperationalStatus.Up) { why = "adapter '" + ifname + "' is " + ni.OperationalStatus; return false; }
                var p = ni.GetIPProperties();
                string seenIp = "", seenGw = ""; bool hasIp = false, hasGw = false;
                foreach (var ua in p.UnicastAddresses) {
                    if (ua.Address.AddressFamily != System.Net.Sockets.AddressFamily.InterNetwork) continue;
                    seenIp += ua.Address + " "; if (ua.Address.ToString() == ip) hasIp = true;
                }
                foreach (var ga in p.GatewayAddresses) { seenGw += ga.Address + " "; if (ga.Address.ToString() == gw) hasGw = true; }
                if (hasIp && hasGw) { why = null; return true; }
                why = "wanted " + ip + " via " + gw + " on '" + ifname + "', adapter has ip=[" + seenIp.Trim() + "] gw=[" + seenGw.Trim() + "]";
                return false;
            }
        } catch (Exception e) { why = "read-back EXCEPTION " + e.Message; }
        return false;
    }

    // Verify-after, event-driven with a backstop (the shape audit item #19 rates acceptable):
    // the stack raises NetworkAddressChanged when an address lands, so re-read on each event.
    // Route changes are NOT signalled by that event (it is NotifyAddrChange, not
    // NotifyRouteChange), which is why the wait between re-reads is capped at 1 s - a bounded
    // POLL, on purpose, ending LOUDLY at deadlineMs. No fixed sleep anywhere.
    static int verifyDeadlineMs = 10000;
    static bool VerifyApplied(string ifname, string ip, string gw, int deadlineMs, out string why) {
        using (var kick = new System.Threading.AutoResetEvent(false)) {
            NetworkAddressChangedEventHandler h = delegate { try { kick.Set(); } catch { } };
            bool hooked = false;
            try { NetworkChange.NetworkAddressChanged += h; hooked = true; }
            catch (Exception e) { Log('W', "NetworkAddressChanged unavailable (" + e.Message + ") - read-back on the 1 s backstop only"); }
            try {
                int t0 = Environment.TickCount;
                while (true) {
                    if (ReadBack(ifname, ip, gw, out why)) return true;
                    int left = deadlineMs - (Environment.TickCount - t0);
                    if (left <= 0) { why = why + " (after " + deadlineMs + " ms)"; return false; }
                    kick.WaitOne(Math.Min(left, 1000));
                }
            } finally { if (hooked) { try { NetworkChange.NetworkAddressChanged -= h; } catch { } } }
        }
    }
    static bool AppliedThisBoot(string tag) {
        try {
            if (!System.IO.File.Exists(STAMP)) return false;
            DateTime boot = DateTime.Now.AddMilliseconds(-Environment.TickCount);
            return System.IO.File.GetLastWriteTime(STAMP) > boot &&
                   System.IO.File.ReadAllText(STAMP).Trim() == tag;
        } catch { return false; }
    }

    // Arm the unplug latch as the FIRST thing this service does. xen.sys consumes NICS at every
    // boot (delete-on-read); the scheduled task re-arms it, but not until ~25-29 s in, and the
    // QubesPvNicRearm shutdown task does NOT reliably fire on a Qubes shutdown - measured
    // 2026-08-25: a template shut down with NICS=0 shipped that way, and its AppVM died 20 s after
    // start (the field report "AppVM shuts down a couple of seconds after starting"). This service
    // is auto-start and runs ~8-12 s in, so arming here shrinks the window where a shutdown can
    // ship an un-latched template to the first few seconds of a boot.
    static void ArmLatch() {
        try {
            using (RegistryKey k = Registry.LocalMachine.CreateSubKey(
                       @"SYSTEM\CurrentControlSet\Services\XEN\Unplug"))
                if (k != null) k.SetValue("NICS", 1, RegistryValueKind.DWord);
            using (Registry.LocalMachine.CreateSubKey(
                       @"SYSTEM\CurrentControlSet\Enum\XENBUS\VEN_XP0001&DEV_VIF")) { }
            Log("unplug latch armed (NICS=1)");
        } catch (Exception e) { Log('E', "arming the unplug latch failed: " + e.Message); }
    }

    // Work's qubesdb session, left open for Reconcile (the next call on the same thread) - see Work's finally.
    static IntPtr s_qdbHandoff = IntPtr.Zero;

    static void Work() {
        ArmLatch();
        // The marker describes THIS boot: clear the previous boot's verdict on a persistent root.
        try { System.IO.File.Delete(MARK); } catch { }
        string ip = null, mask = null, gw = null, d1 = null, d2 = null;
        bool qdbOpened = false;
        string keysVerdict = "read EXCEPTION (see log)", keysWhy = "";   // WaitForNetvmKeys' answer once qubesdb opened
        // qubesdb is authoritative but not up early. Wait for it as long as the adapter wait below
        // (180 s): the old 30 s gave up on exactly the boot this latch exists for (first PV boot,
        // xeniface slow, QdbDaemon still syncing) and configured from the previous boot's cache -
        // or, on a fresh AppVM with no cache, left the PV NIC unaddressed - as normal flow. The
        // cache is a FALLBACK; when it fires it is reported as an anomaly, not logged as routine.
        try {
            SetDllDirectory(@"C:\Program Files\Qubes Tools\bin");
            // Bounded at 60 s, not the open loop's 180: the installer's stop window is seconds, and
            // this must never become a new way to be late. On expiry we open anyway, exactly as
            // before - a wait that outlived its reason must not also outlive the work.
            int qwait = 0;
            for (; qwait < 120; qwait++) {
                if (QdbState() != 0) break;   // running, or we cannot tell: stop waiting either way
                System.Threading.Thread.Sleep(500);
            }
            if (qwait > 0)
                Log(qwait >= 120 ? 'W' : 'I', "waited " + (qwait / 2) + " s for QdbDaemon to reach Running before opening qubesdb"
                    + (qwait >= 120 ? " - it never did, opening anyway" : ""));
            IntPtr h = IntPtr.Zero;
            int waited = 0;
            for (; waited < 360 && h == IntPtr.Zero; waited++) {
                h = qdb_open(IntPtr.Zero);
                if (h == IntPtr.Zero) System.Threading.Thread.Sleep(500);
            }
            if (h != IntPtr.Zero) {
                qdbOpened = true;
                if (waited >= 60) Log('W', "qubesdb opened late (" + (waited / 2) + " s) - QdbDaemon slow on this boot");
                try {
                    // Not one cold read (audit #11): keep the connection and re-read, bounded, while
                    // a vif is present but /qubes-ip is not yet published - see WaitForNetvmKeys.
                    IntPtr hh = h;
                    NetvmKeys k = WaitForNetvmKeys(delegate(string key) { return Rd(hh, key); }, VifPresent, 180000, 2000);
                    ip = k.ip; mask = k.mask; gw = k.gw; d1 = k.d1; d2 = k.d2;
                    keysVerdict = k.verdict; keysWhy = k.why;
                    Log("qubesdb " + k.verdict + ": ip=" + ip + " gw=" + gw + (k.why.Length > 0 ? " (" + k.why + ")" : ""));
                    // Before the adapter wait and Apply below: see RemoveTemplateProxy.
                    string vmClass = Rd(hh, "/type") ?? Rd(hh, "/qubes-vm-type");
                    if (vmClass == null) Log("updates proxy: the qube class is unreadable from qubesdb - left to ensure-autologon part 7");
                    else if (vmClass != "TemplateVM") RemoveTemplateProxy(vmClass);
                    else Log("updates proxy: kept on this TemplateVM (ADR-updater section 18 point 1)");
                } finally {
                    // HANDED TO Reconcile, not closed (findings/issues.md QUBESDBCONNECTPERREAD): Reconcile runs next on
                    // this same thread and keeps a session for the service's life, so closing here and reopening there
                    // cost a second session and one daemon "QpsRead from client N failed: 109" per boot (measured
                    // 2026-11-23, 346cac4d: qwtng-netsetup 2 pipes). Reconcile's /name check reopens a dead one.
                    s_qdbHandoff = h;
                }
            } else Loud("qubesdb never opened within 180 s (QdbDaemon late or absent) - falling back to the Q: cache, which may be another boot's or lineage's addressing");
        } catch (Exception e) { Log('E', "qdb EXCEPTION " + e.Message); }

        // The cache stands in for a qubesdb that did not ANSWER. A qubesdb that answered with no
        // /qubes-ip means NO NETVM: applying a cached address from an earlier netvm there would be
        // a stale config on a guest dom0 says has none.
        if (!qdbOpened && (ip == null || mask == null || gw == null)) {
            try {
                if (System.IO.File.Exists(CACHE)) {
                    string[] c = System.IO.File.ReadAllLines(CACHE);
                    if (c.Length >= 3) {
                        ip = c[0].Trim(); mask = c[1].Trim(); gw = c[2].Trim();
                        if (c.Length > 3 && c[3].Trim().Length > 0) d1 = c[3].Trim();
                        if (c.Length > 4 && c[4].Trim().Length > 0) d2 = c[4].Trim();
                        Log("loaded cache " + ip + " gw=" + gw);
                    }
                }
            } catch (Exception e) { Log('E', "cache read EXCEPTION " + e.Message); }
        } else if (ip != null && mask != null && gw != null) {
            try {
                System.IO.File.WriteAllText(CACHE, ip + "\r\n" + mask + "\r\n" + gw + "\r\n" +
                                                   (d1 ?? "") + "\r\n" + (d2 ?? "") + "\r\n");
            } catch { }
        }
        if (ip == null || mask == null || gw == null) {
            if (!qdbOpened) { Log('E', "no settings from qubesdb or cache"); return; }
            // 'no netvm' is only ever concluded from the vif cross-check, never from an empty read.
            if (keysVerdict == "no-netvm") { Log("qubesdb up, /qubes-ip absent, no present vif device: no netvm, nothing to apply"); return; }
            Loud("qubesdb answered but yielded no L3 config - " + keysVerdict + (keysWhy.Length > 0 ? " (" + keysWhy + ")" : "") + " - not applying");
            return;
        }

        // The class entry may not exist yet on the first PV boot (install in flight); the wait loop
        // below re-resolves it each pass, so do not bail here - only a null AFTER the wait is final.
        string guid = XenGuid();
        string tag = ip + "|" + mask + "|" + gw;
        if (AppliedThisBoot(tag)) { Log("already applied this boot"); return; }

        // WAIT for the PV NIC to be genuinely up. Applying while its install is still in flight
        // makes the AppVM halt itself (measured). Bounded so a guest with no vif just exits.
        string ifname = null;
        for (int i = 0; i < 360; i++) {
            // Re-resolve every pass: the adapter is born with a NEW NetCfgInstanceId each AppVM boot,
            // and a guid resolved before the entry existed (or from a stale entry) would otherwise be
            // waited on for the full 180 s while the real adapter came up unnoticed.
            string g = XenGuid();
            if (g != null) guid = g;
            try {
                if (guid != null)
                    foreach (NetworkInterface ni in NetworkInterface.GetAllNetworkInterfaces()) {
                        if (string.Equals(ni.Id, guid, StringComparison.OrdinalIgnoreCase) &&
                            ni.OperationalStatus == OperationalStatus.Up) { ifname = ni.Name; break; }
                    }
            } catch { }
            if (ifname != null) break;
            // Inventory every 10 s while waiting. An AppVM that resets takes its C: logs with it,
            // so this is the only way to see whether the adapter ever appeared at all.
            if (i % 20 == 0) {
                string inv = "";
                try {
                    foreach (NetworkInterface ni in NetworkInterface.GetAllNetworkInterfaces())
                        if (ni.NetworkInterfaceType != NetworkInterfaceType.Loopback)
                            inv += ni.Name + "[" + ni.Id + "]=" + ni.OperationalStatus + " ";
                } catch (Exception e) { inv = "enum failed: " + e.Message; }
                Log("waiting for " + guid + "; interfaces: " + (inv.Length > 0 ? inv : "<none>"));
            }
            System.Threading.Thread.Sleep(500);
        }
        // qubesdb (or the cache) named a netvm, so a vif is expected; an adapter that never reaches Up in
        // 180 s is the 'needs a second boot' defect the latch exists to remove - a log line alone hid it.
        if (ifname == null) { Loud("PV NIC " + (guid ?? "<no class entry>") + " never came up within 180 s - not applying (ip " + ip + " gw " + gw + " wanted)"); return; }
        Log("adapter up as '" + ifname + "'");
        Apply(ifname, ip, mask, gw, d1, d2, tag);
    }

    // The one place that writes L3 config. Called from the boot path and from the reconciler, so a
    // live netvm change takes exactly the same code path as a cold boot.
    // THE VERDICT COMES FROM THE STACK, NOT FROM netsh HAVING RETURNED (audit 2026-09-16 #10):
    // every exit code is read and kept as evidence, the address and route are read back from the
    // adapter, and the STAMP - what makes the next service start say 'already applied this boot'
    // - is written only on a verified state. An unverified apply is Loud (marker + event) and
    // returns false; 'applied' is never logged from the commands merely having returned. A
    // non-zero netsh on a state that still verifies (e.g. 'object already exists' on a re-apply)
    // is logged as ERROR by Netsh and repeated on the applied line, but the state decides.
    static bool Apply(string ifname, string ip, string mask, string gw, string d1, string d2, string tag) {
        string d, ev = "";
        if (Netsh("interface ipv4 set address name=\"" + ifname + "\" static " + ip + " " + mask, out d) != 0) ev += d + "; ";
        if (Netsh("interface ipv4 add route prefix=0.0.0.0/0 interface=\"" + ifname + "\" nexthop=" + gw + " store=active", out d) != 0) ev += d + "; ";
        if (d1 != null && Netsh("interface ipv4 set dnsservers name=\"" + ifname + "\" static " + d1 + " primary validate=no", out d) != 0) ev += d + "; ";
        if (d2 != null && Netsh("interface ipv4 add dnsservers name=\"" + ifname + "\" " + d2 + " index=2 validate=no", out d) != 0) ev += d + "; ";
        string why;
        if (!VerifyApplied(ifname, ip, gw, verifyDeadlineMs, out why)) {
            try { System.IO.File.Delete(STAMP); } catch { }
            Loud("apply of " + ip + "/" + mask + " gw " + gw + " on '" + ifname + "' NOT verified: " + why +
                 (ev.Length > 0 ? " - " + ev.TrimEnd(' ', ';') : " - every netsh call returned 0"));
            return false;
        }
        try { System.IO.File.WriteAllText(STAMP, tag); } catch { }
        Log("applied " + ip + "/" + mask + " gw " + gw + " on '" + ifname + "' - verified on the adapter" +
            (ev.Length > 0 ? " despite: " + ev.TrimEnd(' ', ';') : ""));
        return true;
    }

    // Name of the target adapter if it is currently Up, else null.
    static string UpIfName(string guid) {
        try {
            foreach (NetworkInterface ni in NetworkInterface.GetAllNetworkInterfaces())
                if (string.Equals(ni.Id, guid, StringComparison.OrdinalIgnoreCase) &&
                    ni.OperationalStatus == OperationalStatus.Up) return ni.Name;
        } catch { }
        return null;
    }

    // Is the target adapter Up AND already carrying our address and default route?
    static bool ConfigIsRight(string guid, string ip, string gw) {
        try {
            foreach (NetworkInterface ni in NetworkInterface.GetAllNetworkInterfaces()) {
                if (!string.Equals(ni.Id, guid, StringComparison.OrdinalIgnoreCase)) continue;
                if (ni.OperationalStatus != OperationalStatus.Up) return true;   // not our moment
                var p = ni.GetIPProperties();
                bool hasIp = false, hasGw = false;
                foreach (var ua in p.UnicastAddresses) if (ua.Address.ToString() == ip) hasIp = true;
                foreach (var ga in p.GatewayAddresses) if (ga.Address.ToString() == gw) hasGw = true;
                return hasIp && hasGw;
            }
        } catch { }
        return true;
    }

    protected override void OnStart(string[] args) {
        System.Threading.ThreadPool.QueueUserWorkItem(delegate {
            try { Work(); } catch (Exception e) { Log('E', "FATAL " + e.Message); }
            // STAY RESIDENT and reconcile. A LIVE netvm change removes the vif and brings a new one
            // back with a DIFFERENT gateway; the boot-time apply cannot cover that, and leaving it
            // to the event-triggered PowerShell task cost ~11 s of "address present, no default
            // route" on every switch (measured 2026-08-23). Re-apply ONLY when the config is
            // actually wrong - never on a correct one, which is exactly the churn that made the
            // stock tool harmful.
            try { Reconcile(); } catch (Exception e) { Log('E', "reconciler died: " + e.Message); }
        });
    }

    static void Reconcile() {
        string lastTag = null;
        // ONE connection for the life of the service. The 4.3.6 build opened a fresh one every
        // 2 s tick and never closed any (no qdb_close import existed) - ~43k leaked connections
        // and handles per day into qubesdb-daemon, until opens fail for every consumer in the
        // guest. Reopen only when the connection is demonstrably dead.
        IntPtr h = s_qdbHandoff;   // Work's session, when it opened one (IntPtr.Zero otherwise: opened below)
        s_qdbHandoff = IntPtr.Zero;
        while (true) {
            System.Threading.Thread.Sleep(2000);
            try {
                if (h == IntPtr.Zero) h = qdb_open(IntPtr.Zero);
                if (h == IntPtr.Zero) continue;
                string ip = Rd(h, "/qubes-ip"), mask = Rd(h, "/qubes-netmask"), gw = Rd(h, "/qubes-gateway");
                string d1 = Rd(h, "/qubes-primary-dns"), d2 = Rd(h, "/qubes-secondary-dns");
                if (ip == null || mask == null || gw == null) {
                    // No netvm (open works, /qubes-ip absent) reads the same as a DEAD connection
                    // (daemon restarted). /name always exists, so it separates the two: dead ->
                    // close and reopen next tick; no netvm -> keep the connection, nothing to do.
                    if (Rd(h, "/name") == null) { qdb_close(h); h = IntPtr.Zero; }
                    continue;
                }
                string guid = XenGuid();
                if (guid == null) continue;
                if (ConfigIsRight(guid, ip, gw)) { lastTag = ip + "|" + mask + "|" + gw; continue; }
                string tag = ip + "|" + mask + "|" + gw;
                string ifn = UpIfName(guid);
                if (ifn == null) continue;
                Log("reconcile: config missing (" + (tag == lastTag ? "same netvm" : "netvm changed") + ") - reapplying");
                // A failed (unverified) apply is already Loud. Hold off ~30 s before the next
                // attempt so a state that cannot be applied is reported once per 30 s, not once
                // per 2 s tick, into the marker and the Application log.
                if (!Apply(ifn, ip, mask, gw, d1, d2, tag)) System.Threading.Thread.Sleep(28000);
                lastTag = tag;
            } catch { }
        }
    }
    public static void Main(string[] argv) {
        if (argv.Length > 0 && argv[0] == "--console") { Work(); return; }
        ServiceBase.Run(new QwtngNetSetup());
    }
}

// THE ONE LOG DIRECTORY AND THE ONE LINE SHAPE (docs/ADR-logging.md, Decision 2026-11-01), written by the windows-utils
// library - windows-utils.dll in System32, installed by the QWT MSI, the log.c every Qubes Tools program logs through. It
// names the file (<dir>\<name>-<yyyyMMdd>.log), makes the directory, opens it append-only and shared for writing, and
// writes one line per WriteFile, so the handlers - separate processes - append to one file safely.
static class QwtLog
{
    [DllImport("windows-utils.dll", CharSet = CharSet.Unicode, CallingConvention = CallingConvention.Cdecl)]
    public static extern void LogStart(string logfilePath);
    [DllImport("windows-utils.dll", CharSet = CharSet.Unicode, CallingConvention = CallingConvention.Cdecl)]
    public static extern void LogInit(string logDir, string logName);
    [DllImport("windows-utils.dll", CharSet = CharSet.Unicode, CallingConvention = CallingConvention.Cdecl)]
    public static extern uint LogInitDefault(string logName);
    // _LogFormat(level, raw, functionName, format, ...). The message is the "%s" argument, never the format.
    [DllImport("windows-utils.dll", CharSet = CharSet.Unicode, CallingConvention = CallingConvention.Cdecl)]
    static extern void _LogFormat(int level, int raw, IntPtr functionName, string format, string arg);
    // LOG_MAX_MESSAGE_LENGTH (log.h) is 65536 characters with the prefix; the library's vswprintf_s ends the process past it.
    const int MaxMessage = 60000;

    public static void Write(char level, string msg)
    {
        if (msg != null && msg.Length > MaxMessage) msg = msg.Substring(0, MaxMessage) + " ...(truncated)";
        _LogFormat(level == 'E' ? 1 : level == 'W' ? 2 : 3, 0, IntPtr.Zero, "%s", msg);
    }
}
// ---- NETSETUP-CS-END
'@ | Set-Content -Path $svcSrc -Encoding ASCII
    # A stale exe must not mask a failed compile: $svcOut persists in SYSTEM's TEMP on a template
    # root, and inferring success from Test-Path alone would ship the PREVIOUS build's binary
    # whenever csc fails (found in the 2026-08-25 review). Delete first, keep csc's own words.
    Remove-Item $svcOut -Force -EA SilentlyContinue
    $cscOut = & $csc /nologo /target:exe /out:$svcOut /reference:System.ServiceProcess.dll $svcSrc 2>&1
    if (-not (Test-Path $svcOut)) {
        $fail['netsetup_build'] = 'csc failed: ' + ((@($cscOut) | Select-Object -First 3) -join ' | ')
    }
    else {
        try {
            # ---- NETSETUP-STOP-BEGIN  (tools/tests/procown-sites-test.ps1 extracts this block by marker)
            # STOP THE OLD SERVICE THROUGH THE SCM AND WAIT FOR ITS PROCESS before touching the exe.
            # On an upgrade the service is resident (auto-start, reconciles forever), and 'sc stop'
            # returns while qwtng-netsetup.exe is still tearing down (worker inside a 2 s sleep);
            # the Copy-Item below then throws 'being used by another process' -> netsetup_install
            # -> full rollback -> template shipped un-latched. Intermittent on CLR shutdown latency.
            # The process waited on is the one the SCM names for the service (Win32_Service.ProcessId,
            # read BEFORE the stop - it is 0 once the service is Stopped), held by handle. A process
            # that outlives its service's Stopped state by 15 s is not going to finish on its own, and
            # THAT pid - the SCM's own, nothing else - is terminated, loudly. Never a process found by
            # name (owner's rule 2026-10-03, docs/ADR-updater.md 12.4): until then every process named
            # qwtng-netsetup was Kill()ed here, i.e. anything with that name.
            $oldPid = 0
            $oldCim = Get-CimInstance Win32_Service -Filter "Name='QwtngNetSetup'" -EA SilentlyContinue
            if ($oldCim) { $oldPid = [int]$oldCim.ProcessId }
            $oldProc = $null
            if ($oldPid -gt 0) { $oldProc = Get-Process -Id $oldPid -EA SilentlyContinue }
            & sc.exe stop QwtngNetSetup 2>&1 | Out-Null
            $old = Get-Service QwtngNetSetup -EA SilentlyContinue
            if ($old) { try { $old.WaitForStatus('Stopped', [TimeSpan]::FromSeconds(30)) } catch { } }
            if ($oldProc -and -not $oldProc.WaitForExit(15000)) {
                Write-Output "[WARN] qwtng-netsetup.exe (pid $oldPid, the pid the SCM reported for QwtngNetSetup) still running 15 s after its service stopped - terminating that pid"
                try { $oldProc.Kill(); [void]$oldProc.WaitForExit(5000) } catch { }
            }
            # GUARD:netsetupbyname
            # ---- NETSETUP-STOP-END
            & sc.exe delete QwtngNetSetup 2>&1 | Out-Null
            Copy-Item $svcOut $svcExe -Force -EA Stop
            # 'sc delete' on a service that is still stopping only MARKS it for delete, and
            # 'sc create' then fails with 1072 (ERROR_SERVICE_MARKED_FOR_DELETE). One fixed
            # sleep is a hope, not a fix - retry over ~10 s, and on 1073 (still exists: the
            # earlier delete never took) delete again and go around.
            $created = $false; $cr = ''
            for ($i = 0; $i -lt 10 -and -not $created; $i++) {
                Start-Sleep -Milliseconds 1000
                $cr = (& sc.exe create QwtngNetSetup binPath= "`"$svcExe`"" start= auto DisplayName= "Qubes PV NIC address applier" 2>&1 | Out-String)
                if ($LASTEXITCODE -eq 0) { $created = $true }
                elseif ($cr -match '\b1073\b') { & sc.exe delete QwtngNetSetup 2>&1 | Out-Null }
            }
            $q = (& sc.exe qc QwtngNetSetup 2>&1 | Out-String)
            $registered = $created -and ($q -notmatch 'does not exist')
            if ($registered) {
                # ---- NETSETUP-RECOVERY-BEGIN
                # SCM RECOVERY, ARMED WHERE THE SERVICE IS CREATED (docs/ADR-supervision.md 4: every service
                # of ours has failure actions, with the non-crash flag so an error exit counts too). The same
                # shape the installer gives QdbDaemon/QrexecAgent/QubesGuiWatchdog (Set-QubesServiceRecovery):
                # restart after 5 s, 15 s, then every 60 s, counter reset daily. The installer cannot arm this
                # one - the service does not exist until this script creates it - and health-check.ps1 2b
                # asserts the result. A failed arming is a failed priming: a service without the recovery it
                # was promised is not the configured state, and this script is all-or-nothing.
                & sc.exe failure QwtngNetSetup reset= 86400 actions= restart/5000/restart/15000/restart/60000 2>&1 | Out-Null
                $rcFail = $LASTEXITCODE
                & sc.exe failureflag QwtngNetSetup 1 2>&1 | Out-Null   # GUARD:netsetuprecov
                $rcFlag = $LASTEXITCODE
                if ($rcFail -ne 0 -or $rcFlag -ne 0) { $fail['netsetup_recovery'] = "sc failure=$rcFail failureflag=$rcFlag" }
                Write-Output ("QwtngNetSetup recovery armed=" + ($rcFail -eq 0 -and $rcFlag -eq 0) + " (restart 5s/15s/60s, non-crash flag)")
                # ---- NETSETUP-RECOVERY-END
                # Only after the replacement demonstrably exists may the stock applier go. The
                # 4.3.6 order deleted first and swallowed the create, so a failed registration
                # shipped a template with NO network applier at all and reported ok=true.
                Remove-Item $nsPath -Force -EA SilentlyContinue
                Remove-Item (Join-Path $bindir 'network-setup.exe.legacy') -Force -EA SilentlyContinue
                if (Test-Path $nsPath) { $fail['netsetup_delete'] = 'stock binary still present' }
                # The task that ran this binary goes with it (audit 2026-09-08 #17/#22). The stock
                # netvm-hotplug task QubesNetworkReapply (NetworkProfile event 10000 -> network-
                # setup.exe) otherwise outlives its action for the life of the guest: Task Scheduler
                # logs launch failure 0x80070002 on every vif arrival, and where the binary survived
                # an earlier rolled-back run it is a SECOND consumer of the event QubesPvNic owns -
                # the unexplained second 'Deleting IP / Adding IP' pass recorded in the header. One
                # event, one consumer. The installer also removes it when it finds the binary gone;
                # this is the copy for a selfprime run outside the installer (prime jobs, upgrades).
                # A survivor is reported, not rolled back over: losing the whole applier to a stray
                # task would create the latched-without-applier state this script exists to prevent.
                & schtasks /delete /tn QubesNetworkReapply /f 2>$null | Out-Null
                & schtasks /query /tn QubesNetworkReapply 2>$null | Out-Null
                if ($LASTEXITCODE -eq 0) {
                    Write-Output '[WARN] QubesNetworkReapply still registered after delete - a second consumer of NetworkProfile event 10000 remains beside QubesPvNic'
                }
            } else {
                $fail['netsetup_register'] = 'sc create failed after retries: ' + $cr.Trim()
            }
            Write-Output ("QwtngNetSetup registered=" + $registered +
                          "; stock network-setup.exe present=" + (Test-Path $nsPath))
        } catch { $fail['netsetup_install'] = $_.Exception.Message }
    }
}

# ---------------- per-boot payload (persistent path on the template root) ----------------
# NOTE on qubesdb: qubesdb VALUE READS work in-process via the client DLL (qdb_open/qdb_read; see
# guest/qubesdb-read.ps1). The earlier "in-process P/Invoke fails / reads are broken" belief was a
# marshaling bug in the probe, now retired; what is genuinely broken is the qubesdb-cmd CLI (the
# optind bug) and qubesdb WRITES. This applier reads everything it needs STRAIGHT FROM QUBESDB and
# no longer runs network-setup.exe at all:
#   - netvm presence: qdb_open succeeds (up) + /qubes-ip present. /qubes-ip is written pre-unpause
#     on every netvm boot, so 'up + /qubes-ip absent + no XENBUS/XENVIF vif device' = NO NETVM
#     (quiet exit); 'up + absent + vif device present' = keys not published yet (retry).
#   - L3 values: /qubes-ip //qubes-netmask //qubes-gateway, applied by ifIndex (below).
# This replaces network-setup.exe, whose exit-code oracle and log-parse we used ONLY because the
# reads were (wrongly) believed unavailable.
#
# The 2026-08-19 verification of this read path was done on a guest attached to a REAL netvm, and
# that session is what left a DHCP lease, a NetworkList profile and a DHCPv6 DUID inside the
# template image - inherited by every AppVM, and racing this applier at every boot. Do not verify
# this way again: mgmt/clone-to-template.sh now scrubs network identity on its own offline boot,
# and the addresses that run recorded are deliberately not repeated here.
$body = @'
param([switch]$RearmOnly)
# QubesPvNic per-boot payload. Runs as SYSTEM. See pvnic-selfprime.ps1 for the full why.
$ErrorActionPreference = 'SilentlyContinue'
$mark = 'C:\ProgramData\QubesPvNic-FAILED.txt'
# GRACEFUL SHUTDOWN. Owner 2026-10-09: "if shutdown hits anything of ours, it should gracefully
# terminate and not emit spontaneous errors to notification toasts." A task still running when the
# system goes down is killed by Task Scheduler and leaves a non-zero result, which the death
# reporter then tells dom0 about - measured: six of our tasks reaped with 0x8007050B in one
# shutdown. The process cannot choose its exit code once it is killed, so it has to notice first.
# SM_SHUTTINGDOWN (0x2000) is the OS asking; [Environment]::HasShutdownStarted is the CLR and does
# not answer this.
Add-Type -Namespace Q -Name Sd -MemberDefinition '[DllImport("user32.dll")] public static extern int GetSystemMetrics(int i);' -EA SilentlyContinue
function ShuttingDown { try { return ([Q.Sd]::GetSystemMetrics(0x2000) -ne 0) } catch { return $false } }
# EVERY LINE DECLARES ITS SEVERITY, and callers do not spell it in words. tools/log-sweep.py used to
# infer a level from this log's TEXT, and this file is where that went wrong most often: its own
# "FAILED:" prefix was invisible while the vocabulary was case-sensitive, so a real PV NIC fault
# read as a warning; and its "/qubes-ip absent, no vif device: no netvm, nothing to apply" - which
# is Ok()'s way of saying the state is CORRECT - was graded a WARNING, 12 of 132 warning lines on a
# clean cycle. The vocabulary is deleted now, so an undeclared line is simply unjudgeable.
# The level is the line's prefix letter (I/W/E), written by log.ps1 into <LogDir>\pvnic-boot.ps1-<yyyyMMdd>.log
# (docs/ADR-logging.md, Decision 2026-11-01). That replaced C:\ProgramData\QubesPvNic.log and its 256 KB cap: the
# directory is bounded by the prune below.
function L($m, [string]$lvl = 'I') { $null = Write-QwtLogLine $lvl "$m" -Module 'pvnic-boot.ps1' }
function LW($m) { L $m 'W' }
function LE($m) { L $m 'E' }

# 1. RE-ARM THE LATCH. xen.sys deleted the value at this boot's start (delete-on-read);
#    writing it now arms the NEXT boot. Harmless on AppVMs (volatile root, and xenvif re-arms
#    on device start anyway). Runs on every trigger including shutdown (1074).
reg add "HKLM\SYSTEM\CurrentControlSet\Services\XEN\Unplug" /v NICS /t REG_DWORD /d 1 /f | Out-Null
reg add "HKLM\SYSTEM\CurrentControlSet\Enum\XENBUS\VEN_XP0001&DEV_VIF" /f | Out-Null
# THE LOG SINK, log.ps1 beside this file in bin - loaded AFTER the re-arm, so the latch never depends on it.
# Without it the run says so on stderr and exits 1, which the task's result carries to the death reporter.
$qwtLogPs1 = Join-Path $PSScriptRoot 'log.ps1'
try { . $qwtLogPs1 } catch { [Console]::Error.WriteLine("pvnic-boot.ps1: cannot load $qwtLogPs1 ($($_.Exception.Message)) - no log sink"); exit 1 }
if (-not (Get-Command Write-QwtLogLine -EA SilentlyContinue)) { [Console]::Error.WriteLine("pvnic-boot.ps1: $qwtLogPs1 has no Write-QwtLogLine - no log sink"); exit 1 }
if ($RearmOnly) { L 'rearm-only trigger: latch re-armed'; exit 0 }

# COOLDOWN - BREAK THE SELF-RETRIGGER LOOP. This task triggers on NetworkProfile/Operational 10000,
# and APPLYING the addressing is itself what makes Windows log that event, so every successful run
# re-triggers the next one. Measured 2026-10-09 on win11r-up: `--- run start` at 14:31:32 and
# 14:31:40 - eight seconds apart, each finding its work already done, indefinitely. The old guard
# (`if (Applied) { Ok 'already applied on entry' }`) exits fast but still runs, still logs, and
# still leaves an instance alive to be killed by a shutdown or to exit non-zero.
# Jev put this loop ahead of the shutdown check as the likely cause of the reported notice
# (refire_is_the_real_cause 0.61, a_gives_graceful 0.16).
# A run inside the cooldown exits 0 BEFORE doing or logging anything. The window is deliberately
# short so a genuine change is never ignored for long, and it is skipped entirely when the previous
# run did not succeed - there is no stamp to read then.
$okStamp = 'C:\ProgramData\QubesPvNic-lastok.txt'
if (Test-Path $okStamp) {
    try {
        $lastOk = [datetime]::Parse((Get-Content $okStamp -Raw).Trim(), [Globalization.CultureInfo]::InvariantCulture)
        if (((Get-Date) - $lastOk).TotalSeconds -lt 45) { exit 0 }
    } catch { }
}

# BOUND THE ONE LOG DIRECTORY, found by the one rule (Get-QwtLogDir: the registry LogDir, else
# Q:\Qubes Logs, else <SystemDrive>\Qubes Logs). On a Qubes guest that is the PRIVATE volume's Q:\Qubes Logs, which
# PERSISTS, on templates and AppVMs alike; the 4.3.6 build kept pruning only C:\ProgramData\QubesLogs,
# a directory QWT no longer writes to, while the real one grew without bound. This log and the
# netsetup service's are in it now, so the C:\ProgramData\QubesLogs prune and the size cap on
# Q:\qwtng-netsetup.log went with them.
Get-ChildItem -LiteralPath (Get-QwtLogDir) -Filter '*.log' -EA SilentlyContinue |
    Sort-Object LastWriteTime -Descending | Select-Object -Skip 60 | Remove-Item -Force -EA SilentlyContinue
L "--- run start (boot=$((Get-CimInstance Win32_OperatingSystem).LastBootUpTime.ToString('o')))"
L "latch re-armed NICS=$((Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Services\XEN\Unplug').NICS)"

# DISK PATH, EVERY BOOT (docs/ADR-boot.md 6 rule 5). A system disk served by QEMU's emulated path
# makes every unmap of a call into the guest wait behind the guest's whole disk; the 2026-11-25
# freeze was in such a boot, and nothing on the guest recorded it. With xenvbd boot-start an
# emulated C: is the PV disk failing to bind - ERROR - except in the one boot the installer
# marked (PvDiskEmulatedBootExpected: it left the latch unarmed and said why). The marker is
# stamped with this boot on first use, so later runs in the same boot still read it as expected
# and the next emulated boot does not.
$dpKey = 'HKLM:\SOFTWARE\Invisible Things Lab\Qubes Tools'
try {
    $dp = Get-Partition -DriveLetter C -ErrorAction Stop | Get-Disk -ErrorAction Stop
    $vbdStart = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Services\xenvbd' -EA SilentlyContinue).Start
    $bootStamp = (Get-CimInstance Win32_OperatingSystem).LastBootUpTime.ToString('o')
    $exp = (Get-ItemProperty $dpKey -Name PvDiskEmulatedBootExpected -EA SilentlyContinue).PvDiskEmulatedBootExpected
    $dline = "disk path: C: '$($dp.FriendlyName)' bus=$($dp.BusType) xenvbd_start=$vbdStart"
    if ([string]$dp.BusType -eq 'SCSI' -or $vbdStart -ne 0) {
        L $dline
        if ($exp -and [string]$dp.BusType -eq 'SCSI') { Remove-ItemProperty $dpKey -Name PvDiskEmulatedBootExpected -EA SilentlyContinue }
    } elseif ($exp -and ($exp -notlike 'consumed:*' -or $exp -eq "consumed:$bootStamp")) {
        if ($exp -notlike 'consumed:*') { Set-ItemProperty $dpKey -Name PvDiskEmulatedBootExpected -Value "consumed:$bootStamp" }
        L "$dline - EMULATED, expected for this boot (the installer left the PV disk latch unarmed)"
    } else {
        LE "$dline - the system disk is EMULATED while xenvbd is boot-start: the PV disk did not bind"
    }
} catch { LW "disk path unreadable: $($_.Exception.Message)" }

# A step that FAILS must leave the same machine-readable trail as the terminal Loud below (marker +
# Application event) WITHOUT ending the run - the network apply still has to happen - and a later
# step's success must not erase it. Fault records it; Ok, the only success exit, keeps the marker
# and exits 1 when anything faulted, so the task result, the marker and the event all say so
# (audit 2026-09-16 #20: the xenbus_monitor step used to log 'enforced off' from its PRE-state).
$script:faulted = $null
function Fault([string]$why) {
    $script:faulted = $why
    LE "FAILED: $why"
    Set-Content $mark ("QubesPvNic FAILED: {0} at {1}" -f $why, (Get-Date -Format o))
    New-EventLog -LogName Application -Source QubesPvNic -EA SilentlyContinue
    Write-EventLog -LogName Application -Source QubesPvNic -EntryType Error -EventId 1001 -Message "PV NIC payload: $why" -EA SilentlyContinue
}
# WHETHER A PV NIC IS PRESENT is what decides whether a missing unplug latch mattered, and step 1a
# needs that answer long before the rest of the helpers are defined. Definitions have no side
# effects, so the bus test lives up here; the duplicate further down is gone.
function PvAdapter { Get-NetAdapter -EA SilentlyContinue | Where-Object { $_.PnPDeviceID -like 'XENVIF\*' } | Select-Object -First 1 }
function VifDevicePresent {
    # Bus-level view: a PRESENT XENBUS VIF PDO (pre-driver) or XENVIF devnode. Present iff a vif
    # exists in xenstore, i.e. iff a netvm is attached - independent of driver state. MUST filter to
    # present devices (-PresentOnly): a netvm that was once attached then removed leaves a GHOST
    # devnode (Status=Unknown, Present=False) that must NOT count as a live vif, or the no-netvm
    # quiet-exit would hang until the deadline on any guest that was ever networked.
    $d = Get-PnpDevice -PresentOnly -EA SilentlyContinue | Where-Object { $_.InstanceId -like 'XENBUS\VEN_XP0001&DEV_VIF*' -or $_.InstanceId -like 'XENVIF\*' }
    return (@($d).Count -gt 0)
}
function Ok([string]$what) {
    # AN EARLIER STEP'S FAULT IS NOT THIS TASK FAILING. Measured 2026-10-09: the config was applied
    # and verified ("already applied on entry"), and this exited 1 because an unrelated earlier step
    # had set $faulted - so dom0 was told "The PV NIC setup task failed" about a task whose work was
    # in place. The task's RESULT CODE is what the death reporter turns into that notice, so a
    # non-zero exit here is a claim about the whole task. The earlier fault keeps its own marker,
    # its own log line and its own event-log entry; it is reported as itself, not as this.
    if ($script:faulted) { L "$what - NOTE an earlier step FAILED ($script:faulted): marker kept, reported separately; this task's own work is in place so it exits 0" }
    L $what
    Remove-Item $mark -Force -EA SilentlyContinue
    # Written only here, on success, so a failed run leaves no stamp and the next trigger works.
    try { Set-Content -Path $okStamp -Value ((Get-Date).ToString('o')) -EA SilentlyContinue } catch { }
    exit 0
}

# 1a. DID THE PREVIOUS SESSION'S SHUTDOWN RE-ARM ACTUALLY LAND?
#     The re-arm task fires on User32 1074 (shutdown initiated) and the Task Scheduler service
#     terminates running actions as the system goes down: its Last Result was 267014 on every
#     shutdown measured (= 0x41306 SCHED_S_TASK_TERMINATED), and qwt-report-death.ps1 IGNORES that
#     code for every task by design - "a stop that was asked for, not a death". Correct, and that is
#     exactly the hole: a re-arm that never ran looked identical to one that completed, with no
#     readback anywhere on the path (Jev 2026-10-07: silent_hole 0.89, severity narrow-but-real
#     0.93, the one missing measurement "did the writes land" 0.85).
#     So the task now writes a STAMP as the last link of a `&&` chain - its presence inside the
#     previous session's window proves both registry writes landed - and this boot run is where the
#     absence is judged and reported, because a task at boot can finish what it starts.
function Test-QwtRearmArm {
    # PURE DECISION - no registry, no WMI, no clock of its own, so it is unit-testable offline
    # (tools/tests/pvnic-rearm-selftest.sh drives every branch). Times are [datetime] or $null.
    param($StampTime, $PrevBoot, [bool]$Unclean, $ReportedBoot, $ThisBoot)
    if (-not $PrevBoot)                                  { return 'nojudge' }          # no previous session on record
    if ($StampTime -and $StampTime -gt $PrevBoot)        { return 'armed' }            # written during that session
    if ($Unclean)                                        { return 'unclean' }          # no 1074 was raised: none was due
    if ($ReportedBoot -and $ReportedBoot -eq $ThisBoot)  { return 'already-reported' } # one notification per boot, never two
    return 'report'
}
$stampPath    = 'C:\ProgramData\QubesPvNic-rearm.stamp'
$reportedPath = 'C:\ProgramData\QubesPvNic-rearm-reported.txt'
$thisBoot = (Get-CimInstance Win32_OperatingSystem -EA SilentlyContinue).LastBootUpTime
# the PREVIOUS boot from the event log service's own start events - a fact, not a timer. This runs after the
# service started, so the newest 6005 record is this boot's and the previous boot is the record before it,
# however short that session was; no margin off LastBootUpTime, whose clock can differ from the log's.
$bootEvents = @(Get-WinEvent -FilterHashtable @{LogName='System'; Id=6005} -MaxEvents 2 -EA SilentlyContinue |
                Sort-Object RecordId -Descending)
$prevBoot = $null
if ($bootEvents.Count -ge 2) { $prevBoot = $bootEvents[1].TimeCreated }
$stampTime = (Get-Item -LiteralPath $stampPath -EA SilentlyContinue).LastWriteTime
# 6008 is "the previous system shutdown was unexpected", logged at THIS boot: no 1074 was raised,
# so no re-arm was due and its absence is explained rather than a defect.
$unclean = $false
if ($thisBoot) {
    $unclean = @(Get-WinEvent -FilterHashtable @{LogName='System'; Id=6008} -MaxEvents 4 -EA SilentlyContinue |
                 Where-Object { $_.TimeCreated -ge $thisBoot.AddMinutes(-20) }).Count -gt 0
}
$reportedBoot = $null
$rb = (Get-Content -LiteralPath $reportedPath -EA SilentlyContinue | Select-Object -First 1)
if ($rb) { $reportedBoot = ($rb -as [datetime]) }
switch (Test-QwtRearmArm $stampTime $prevBoot $unclean $reportedBoot $thisBoot) {
    'armed'            { L ("shutdown re-arm: the previous session armed the latch at {0:o}" -f $stampTime) }
    'unclean'          { L 'shutdown re-arm: no stamp, but the previous shutdown was UNEXPECTED (6008) - none was due' }
    'nojudge'          { L 'shutdown re-arm: no previous boot on record (first boot) - nothing to judge' }
    'already-reported' { L 'shutdown re-arm: no stamp - already reported for this boot' }
    'report'           {
        if ($thisBoot) { Set-Content -LiteralPath $reportedPath -Value $thisBoot.ToString('o') -EA SilentlyContinue }
        # WHAT A MISSING STAMP ACTUALLY COSTS, from the mechanism rather than from a level
        # preference. xen.sys reads Services\XEN\Unplug\NICS DELETE-ON-READ at boot start, so
        # this run's own re-arm (step 1, at the top) arms the NEXT boot - it does NOT fix this one,
        # and an earlier version of this comment wrongly claimed it did. THIS boot therefore
        # started with no latch, and that matters only if there is a PV NIC to unplug: with a vif
        # present, xenvif's NET child can demand a restart instead of starting at problem 0
        # (findings/network.md), a real and user-visible failure, reported as an ERROR. With no vif
        # - no netvm attached - nothing was unplugged because there was nothing to unplug, so it is
        # an ordinary fact about a normal boot and gets a log line and nothing else. Owner,
        # 2026-10-08: "we need no warnings on normal operation and visible error on actual failure."
        if (VifDevicePresent) {
            Fault ("the previous session's shutdown re-arm did not complete: no stamp since {0:o}, so THIS boot started with no unplug latch while a PV NIC is present - the emulated adapter may not have been unplugged, and xenvif may have demanded a restart. Re-armed for the next boot." -f $prevBoot)
        } else {
            L ("shutdown re-arm: no stamp since {0:o}, so this boot had no unplug latch - no effect, this guest has no PV NIC device to unplug. Re-armed for the next boot." -f $prevBoot)
        }
    }
}

# 1b. KEEP xenbus_monitor OFF - every qube class, every boot, as early as this payload runs.
#     Reviewed 2026-08-25: xenvbd re-files its reboot request at EVERY AppVM boot (the Request
#     key's LastWriteTime equals boot time - the template ships one boot short of settled, and a
#     volatile root forgets the PnP configure that would satisfy it). With AutoReboot=1 that
#     request became the reboot loop 4.3.6 fixed; with AutoReboot=0 it becomes a modal csrss
#     "Xen" prompt on the interactive session, with the monitor wedged STOP_PENDING behind it
#     (the 4.3.5 'sc stop' could never complete - measured, 4.5 h in that state). Nothing in the
#     unattended QWT flow needs the monitor: the installer does its own reboots at the right
#     moments and disables the service as its final act. This per-boot pass is the belt for a
#     root where a PV driver package upgrade re-registered the service (INF AddService resets
#     the start type).
#     UNCONDITIONAL by design: the 4.3.5 gate keyed on qubesdb /type and failed OPEN when
#     qubesdb was not up yet - exactly the early-boot window this must cover - and it
#     misclassified StandaloneVMs. No qube class runs an interactive PV-driver install that
#     would want the prompt; the installer re-enables nothing and needs nothing enabled.
# ---- XBM-ENFORCE-BEGIN  (tools/tests/pvnic-xbm-verify-selftest.sh extracts this function by marker)
function Enforce-XenbusMonitorOff {
    # Stop + disable, wait for the SERVICE'S OWN PROCESS, then VERIFY-AFTER (audit 2026-09-16 #20).
    # The verdict is read back from the SCM, the process list and the registry AFTER the stop; the
    # version before that slept 500 ms, read the status once, killed without waiting, and logged
    # 'enforced off' from the PRE-state ($xbm) - a survivor was invisible. A Stopped SERVICE and a
    # dead PROCESS are different facts (measured 2026-08-28: Disabled/Stopped with a live monitor
    # process), so the wait is on the process the SCM names for the service (Win32_Service.ProcessId,
    # read BEFORE the stop - 0 once Stopped), by handle, as the installer's Disable-XenbusMonitor does;
    # if that process outlives the stop it is terminated - THAT pid, nothing else. A monitor process
    # the SCM does not own is COUNTED and read as SURVIVED (the caller Faults, loudly), never killed:
    # until 2026-10-03 this function Stop-Process'ed every process named xenbus_monitor*, i.e. anything
    # with that name (owner's rule, docs/ADR-updater.md 12.4). Returns @{ ok; pre; post; why }; nothing
    # here logs or exits, the caller does.
    $r = @{ ok = $false; pre = 'not present'; post = ''; why = '' }
    reg add "HKLM\SYSTEM\CurrentControlSet\Services\xenbus_monitor\Parameters" /v AutoReboot /t REG_DWORD /d 0 /f | Out-Null
    $xbm = Get-Service xenbus_monitor -EA SilentlyContinue
    if ($xbm) {
        $r.pre = "$($xbm.StartType)/$($xbm.Status)"
        & sc.exe config xenbus_monitor start= disabled 2>&1 | Out-Null
        $svcPid = 0
        $svcCim = Get-CimInstance Win32_Service -Filter "Name='xenbus_monitor'" -EA SilentlyContinue
        if ($svcCim) { $svcPid = [int]$svcCim.ProcessId }
        $svcProc = $null
        if ($svcPid -gt 0) { $svcProc = Get-Process -Id $svcPid -EA SilentlyContinue }
        if ($xbm.Status -ne 'Stopped') {
            & sc.exe stop xenbus_monitor 2>&1 | Out-Null
            # SCM state wait, not a fixed 500 ms. Mid-prompt the service cannot stop (STOP_PENDING
            # behind the modal csrss dialog); the timeout is then expected and terminating the
            # service's own pid below is the remedy. An orphaned dialog dies with this boot's session.
            try { $xbm.WaitForStatus('Stopped', [TimeSpan]::FromSeconds(10)) } catch { }
        }
        if ($svcProc -and -not $svcProc.WaitForExit(5000)) {
            try { $svcProc.Kill(); [void]$svcProc.WaitForExit(5000) } catch { }
        }
    }
    # GUARD:xbmpayloadbyname
    # VERIFY-AFTER: re-enumerate everything the claim 'enforced off' rests on. $xbm is history.
    $svc   = Get-Service xenbus_monitor -EA SilentlyContinue
    $procs = @(Get-Process -Name 'xenbus_monitor*' -EA SilentlyContinue)
    $ar    = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Services\xenbus_monitor\Parameters' -EA SilentlyContinue).AutoReboot
    $r.post = ('service=' + $(if ($svc) { "$($svc.StartType)/$($svc.Status)" } else { 'not present' }) +
               ' procs=' + $procs.Count + $(if ($procs.Count) { '(' + (($procs | ForEach-Object { "$($_.Name):$($_.Id)" }) -join ',') + ')' } else { '' }) +
               ' AutoReboot=' + $(if ($null -eq $ar) { 'unset' } else { $ar }))
    $survived = ($procs.Count -gt 0) -or ($svc -and ($svc.Status -ne 'Stopped' -or $svc.StartType -ne 'Disabled' -or $ar -ne 0))
    if ($survived) { $r.why = 'xenbus_monitor SURVIVED enforcement' } else { $r.ok = $true }
    return $r
}
# ---- XBM-ENFORCE-END
try {
    $x = Enforce-XenbusMonitorOff
    if ($x.ok) { L "xenbus_monitor enforced off - verified after: $($x.post) (was $($x.pre))" }
    else { Fault "$($x.why): $($x.post) (was $($x.pre))" }
} catch { Fault "xenbus_monitor enforcement threw: $($_.Exception.Message)" }

function Diagnose {
    # Classify the terminal failure from the bus, not just announce it. 'PV adapter never
    # appeared' after 300 s told the user nothing about the one cause this whole file exists
    # for: a template shipped un-latched -> the NET child sits at ConfigManagerErrorCode 14
    # (restart required) with the emulated PCI NIC still plugged. The fix for that is re-seeding
    # the template, which nobody can know from 'never appeared'. Read-only; never throws out.
    $short = 'unclassified'; $detail = ''
    try {
        $pnp = @(Get-PnpDevice -PresentOnly -EA SilentlyContinue)
        $vif = @($pnp | Where-Object { $_.InstanceId -like 'XENVIF\*' })
        $pdo = @($pnp | Where-Object { $_.InstanceId -like 'XENBUS\VEN_XP0001&DEV_VIF*' })
        # The emulated NIC is a PCI device; XENVIF/XENNET are not. Loopback/test adapters are
        # neither, so 'PCI\' is the discriminator, not 'anything non-Xen'.
        $pci = @(Get-NetAdapter -EA SilentlyContinue | Where-Object { $_.PnPDeviceID -like 'PCI\*' })
        $codes = @($vif | ForEach-Object { [int]$_.ConfigManagerErrorCode })
        if ($codes -contains 14) {
            $short = 'XENVIF NET child at problem 14 (restart required): the unplug latch was NOT armed when this boot started - template shipped un-latched, re-seed it'
        } elseif ($vif.Count -eq 0 -and $pdo.Count -eq 0) {
            $short = 'no XENBUS VIF PDO and no XENVIF devnode: a vif never arrived at this boot'
        } elseif ($pci.Count -gt 0) {
            $short = 'emulated PCI NIC still present alongside the vif: the boot-time unplug did not happen'
        } elseif ($vif.Count -gt 0) {
            $short = 'XENVIF devnode present but not a usable adapter (problem ' + ($codes -join ',') + ')'
        } else {
            $short = 'XENBUS VIF PDO present, no XENVIF devnode: xenvif never bound'
        }
        $detail = ("XENVIF=" + (@($vif | ForEach-Object { "$($_.InstanceId):problem$($_.ConfigManagerErrorCode)" }) -join ',') +
                   " PDO=" + $pdo.Count + " PCI-NICs=" + (@($pci | ForEach-Object { "$($_.Name)/$($_.Status)" }) -join ','))
    } catch { $detail = "diagnosis failed: $($_.Exception.Message)" }
    @{ short = $short; detail = $detail }
}

function Loud($why) {
    $dx = Diagnose
    LE "FAILED: $why"
    LE "diagnosis: $($dx.short) [$($dx.detail)]"
    Set-Content $mark ("QubesPvNic FAILED: {0} at {1}`r`ndiagnosis: {2} [{3}]" -f $why, (Get-Date -Format o), $dx.short, $dx.detail)
    New-EventLog -LogName Application -Source QubesPvNic -EA SilentlyContinue
    Write-EventLog -LogName Application -Source QubesPvNic -EntryType Error -EventId 1000 -Message "PV NIC: $why`r`ndiagnosis: $($dx.short) [$($dx.detail)]" -EA SilentlyContinue
    # Interactive alert (amendment A4): dom0 sees no guest network state, an in-guest file is
    # a marker nobody reads - put pixels in front of the human. Console session ONLY (msg *
    # also targets session 0; suspected - unproven - of wedging qrexec on the D2 test boot),
    # and persistent (default msg timeout is ~60 s, which made the D2 pixel capture miss it).
    # File pointer BEFORE the diagnosis: msg.exe truncates long text, and the pointer must survive.
    & msg.exe console /time:86400 "Qubes PV network configuration FAILED: $why (see C:\ProgramData\QubesPvNic-FAILED.txt). $($dx.short)" 2>$null
    exit 1
}

# 2. APPLY + VERIFY, bounded by wall clock. Source is qubesdb directly (see the NOTE above):
#    QdbUp gates readiness; QdbValues gives ip/netmask/gateway; VifDevicePresent distinguishes
#    'no netvm' (quiet exit) from 'keys not published yet' (retry). Applied by ifIndex because the
#    fresh-install adapter is named 'Xen PV Network Device' WITHOUT the ' #0' suffix stock strcmp
#    expects (that suffix only exists in netcfg state a PRIMED template persisted).
#    DNS: Qubes DNS is constant by design (net.py: always 10.139.1.1/10.139.1.2).
$deadline = (Get-Date).AddSeconds(300)

function QdbType {
    if (-not ('QdbP' -as [type])) {
        Add-Type @"
using System; using System.Runtime.InteropServices;
public static class QdbP {
    [DllImport("qubesdb-client.dll", CallingConvention=CallingConvention.Cdecl)] public static extern IntPtr qdb_open(IntPtr v);
    [DllImport("qubesdb-client.dll", CallingConvention=CallingConvention.Cdecl, CharSet=CharSet.Ansi)] public static extern IntPtr qdb_read(IntPtr h, string p, out uint l);
    [DllImport("qubesdb-client.dll", CallingConvention=CallingConvention.Cdecl)] public static extern void qdb_close(IntPtr h);
}
"@
    }
}
# ONE qubesdb SESSION PER APPLY PASS (findings/issues.md QUBESDBCONNECTPERREAD). QdbUp opened and closed one and each
# QdbGet another, so a pass cost up to 6 sessions (QdbUp, ip, netmask, gateway, two DNS) and a daemon teardown warning
# for each - 4 on a qube with no netvm (no /qubes-ip: QdbValues returns before the DNS reads), the shape of the
# unnamed 4-session client measured 2026-11-23 on win11r-thold, netvm '' (346cac4d, pid 2252: pipes -6..-9 in 130 ms).
# QdbUp now keeps the session it opens; QdbGet reads through it; QdbDrop closes it whenever a pass waits, so a pass
# after a daemon restart opens a fresh one instead of reading a dead handle.
$script:QdbH = [IntPtr]::Zero
function QdbDrop {
    if ($script:QdbH -ne [IntPtr]::Zero) { try { [QdbP]::qdb_close($script:QdbH) } catch { }; $script:QdbH = [IntPtr]::Zero }
}
function QdbGet([string]$path) {
    # Reliable qubesdb value read via the client DLL (mirror of guest/qubesdb-read.ps1). The old
    # "in-process reads are broken" belief was a P/Invoke marshaling bug; this is measured working.
    try {
        if ($script:QdbH -eq [IntPtr]::Zero -and -not (QdbUp)) { return $null }
        $l = [uint32]0
        $p = [QdbP]::qdb_read($script:QdbH, $path, [ref]$l)
        if ($p -eq [IntPtr]::Zero) { return $null }
        return [Runtime.InteropServices.Marshal]::PtrToStringAnsi($p, [int]$l)
    } catch { return $null }
}
function QdbUp {
    # qubesdb daemon reachable? (qdb_open succeeds) - replaces network-setup.exe's rc 21 oracle. The session is KEPT.
    if ($script:QdbH -ne [IntPtr]::Zero) { return $true }
    try { QdbType; $script:QdbH = [QdbP]::qdb_open([IntPtr]::Zero); return ($script:QdbH -ne [IntPtr]::Zero) } catch { $script:QdbH = [IntPtr]::Zero; return $false }
}
function QdbValues {
    # L3 config straight from qubesdb - the ONLY source now. network-setup.exe matched the adapter
    # by NAME and failed on the fresh-install adapter (the ' #0'-suffix problem), which is exactly
    # why we apply by ifIndex ourselves; it gave us nothing the direct read does not. All three
    # keys must be present and dotted-decimal, else $null (qubesdb not ready / no netvm yet).
    $ip = QdbGet '/qubes-ip'; $mask = QdbGet '/qubes-netmask'; $gw = QdbGet '/qubes-gateway'
    if (-not ($ip -and $mask -and $gw)) { return $null }
    if ($ip -notmatch '^[0-9.]+$' -or $mask -notmatch '^[0-9.]+$' -or $gw -notmatch '^[0-9.]+$') { return $null }
    $prefix = 0
    foreach ($o in $mask.Split('.')) { $b = [convert]::ToString([int]$o, 2); $prefix += ($b.ToCharArray() | Where-Object { $_ -eq '1' }).Count }
    # DNS comes from the same place as everything else. It used to be hardcoded here because the
    # Qubes dns property is invariant, but qubesdb publishes it per-VM (verified 2026-08-23:
    # /qubes-primary-dns, /qubes-secondary-dns present alongside /qubes-ip), so reading it removes
    # the one value this applier was still assuming. The well-known pair stays as a fallback: a
    # missing key must not leave the guest with no resolver.
    $dns = @($(QdbGet '/qubes-primary-dns'), $(QdbGet '/qubes-secondary-dns')) |
           Where-Object { $_ -match '^[0-9.]+$' }
    if (-not $dns) { $dns = @('10.139.1.1', '10.139.1.2') }
    @{ ip = $ip; prefix = $prefix; gw = $gw; dns = $dns }
}
$script:want = $null
function Applied {
    $ad = PvAdapter
    if (-not $ad) { return $false }
    $good = @(Get-NetIPAddress -InterfaceIndex $ad.ifIndex -AddressFamily IPv4 -EA SilentlyContinue |
              Where-Object { $_.IPAddress -notlike '169.254.*' -and $_.IPAddress -ne '0.0.0.0' } | ForEach-Object IPAddress)
    if ($good.Count -eq 0) { return $false }
    if ($script:want -and ($good -notcontains $script:want.ip)) { return $false }
    $rt = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -EA SilentlyContinue |
          Where-Object { $_.ifIndex -eq $ad.ifIndex -and $_.NextHop -ne '0.0.0.0' } | Select-Object -First 1
    if (-not $rt) { return $false }
    if ($script:want -and $rt.NextHop -ne $script:want.gw) { return $false }
    # REACHABILITY IS DELIBERATELY NOT PART OF THE VERDICT.
    # This used to end with `Test-Connection $rt.NextHop`, i.e. it required the gateway to
    # answer ICMP echo. A mirage-firewall netvm does not: measured on the rig, ping to the
    # gateway 10.138.21.72 fails while ping to 8.8.8.8 THROUGH that same gateway succeeds and
    # the link carries 12 MB/s. Qubes also uses point-to-point /32 routing with the well-known
    # fe:ff:ff:ff:ff:ff peer MAC, so there is no ARP entry to fall back on either.
    # The result was a false alarm on every boot behind such a netvm: the applier re-applied a
    # perfectly correct configuration every 12 s until it gave up and popped
    # "network configuration FAILED" at the user, while the network worked the whole time.
    # What this function exists to catch - APIPA, a missing or wrong address, a missing or
    # wrong default route, a dead adapter - is fully covered by the checks above. Whether a
    # given netvm chooses to answer pings is not a property of our configuration.
    return $true
}

# Event-triggered run on an already-correct state: converge fast (self-retrigger guard).
if (Applied) { Ok 'already applied on entry' }

$qdbEverUp = $false
$sawAdapter = $false
$ok = $false
while ((Get-Date) -lt $deadline) {
    $ad = PvAdapter
    if ($ad) { $sawAdapter = $true }
    L ("apply pass (adapter=" + $(if ($ad) { "ifIndex $($ad.ifIndex) $($ad.Status)" } else { 'none' }) + ")")
    if (-not (QdbUp)) { L 'qubesdb not reachable yet - waiting'; Start-Sleep -Seconds 2; continue }
    $qdbEverUp = $true
    $script:want = QdbValues            # L3 config straight from qubesdb - the ONLY source
    if (-not $script:want) {
        QdbDrop                         # this pass waits: the next one reads through a fresh session
        # qubesdb up but /qubes-ip not published. No vif device => no netvm => nothing to apply.
        if (-not (VifDevicePresent)) { Ok 'qubesdb up, /qubes-ip absent, no vif device: no netvm, nothing to apply' }
        L 'qubesdb up, vif present, /qubes-ip not yet published - waiting'
        Start-Sleep -Seconds 2; continue
    }
    if ($ad) {
        L ("direct apply " + $script:want.ip + "/" + $script:want.prefix + " gw " + $script:want.gw + " on ifIndex " + $ad.ifIndex + " (src=qubesdb)")
        # Turn DHCP off FIRST. Qubes configures guests statically from qubesdb, so the DHCP
        # client has no job here - but it keeps a cached lease, and an AppVM's volatile root
        # restores the template's stale one on every boot. Measured on win10-app 2026-08-23:
        # lease 10.137.0.70 surfaced alongside the correct 10.137.0.72 and traffic stopped for
        # ~13 s mid-boot while a later applier pass tore the addresses down and rebuilt them.
        Set-NetIPInterface -InterfaceIndex $ad.ifIndex -AddressFamily IPv4 -Dhcp Disabled -EA SilentlyContinue
        Get-NetIPAddress -InterfaceIndex $ad.ifIndex -AddressFamily IPv4 -EA SilentlyContinue |
            Where-Object { $_.IPAddress -ne $script:want.ip } |
            Remove-NetIPAddress -Confirm:$false -EA SilentlyContinue
        if (-not (Get-NetIPAddress -InterfaceIndex $ad.ifIndex -AddressFamily IPv4 -EA SilentlyContinue |
                  Where-Object { $_.IPAddress -eq $script:want.ip })) {
            New-NetIPAddress -InterfaceIndex $ad.ifIndex -IPAddress $script:want.ip -PrefixLength $script:want.prefix -PolicyStore ActiveStore -EA SilentlyContinue | Out-Null
        }
        Get-NetRoute -DestinationPrefix '0.0.0.0/0' -EA SilentlyContinue |
            Where-Object { $_.ifIndex -ne $ad.ifIndex -or $_.NextHop -ne $script:want.gw } |
            Remove-NetRoute -Confirm:$false -EA SilentlyContinue
        if (-not (Get-NetRoute -DestinationPrefix '0.0.0.0/0' -EA SilentlyContinue |
                  Where-Object { $_.ifIndex -eq $ad.ifIndex -and $_.NextHop -eq $script:want.gw })) {
            New-NetRoute -DestinationPrefix '0.0.0.0/0' -InterfaceIndex $ad.ifIndex -NextHop $script:want.gw -PolicyStore ActiveStore -EA SilentlyContinue | Out-Null
        }
        Set-DnsClientServerAddress -InterfaceIndex $ad.ifIndex -ServerAddresses $script:want.dns -EA SilentlyContinue
    }
    Start-Sleep -Seconds 1
    if (Applied) {
        # Settle re-verify (amendment A2): a first-install adapter re-bind can wipe the
        # non-persistent runtime config AFTER a one-shot verify. Two stable confirmations
        # 30 s apart, re-entering the apply loop on regression.
        L 'verified; settle re-verify (+30s, +60s)'
        $stable = $true
        foreach ($i in 1..2) {
            foreach ($t in 1..30) {
                if (ShuttingDown) { L 'shutdown started during settle - exiting cleanly (config is applied)'; exit 0 }
                Start-Sleep -Seconds 1
            }
            if (-not (Applied)) { L "settle re-verify #$i FAILED - state regressed, re-applying"; $stable = $false; break }
        }
        if ($stable) { $ok = $true; break }
    }
    if (ShuttingDown) { L 'shutdown started while applying - exiting cleanly'; exit 0 }
    Start-Sleep -Seconds 2
}

if ($ok) {
    $echo = [bool](Test-Connection -ComputerName $script:want.gw -Count 1 -Quiet -EA SilentlyContinue)
    Ok ("SUCCESS: non-APIPA IP + default route, stable on XENVIF adapter (gateway echo: " +
        $(if ($echo) { 'yes' } else { 'no - normal for a mirage-firewall netvm' }) + ")")
}
if (-not $qdbEverUp) { Loud 'qubesdb never became reachable within the deadline' }
elseif ($sawAdapter) { Loud ("network config never stably applied (last qubesdb ip: " + $(if ($script:want) { $script:want.ip } else { 'none' }) + ")") }
else { Loud 'PV adapter never appeared within the deadline' }
'@
# ITS LOG SINK FIRST (docs/ADR-logging.md, Decision 2026-11-01). The payload dot-sources log.ps1 from beside
# itself and exits 1 without it, and the QubesPvNic task registered below can start it on the next
# NetworkProfile event - inside this install. The source is the copy beside this script (make-setup stages it
# at the payload root). PUSHED ALONE (tools/qtest pushrun lands only this file in QubesIncoming, which is how the
# template priming in mgmt runs it) nothing is beside it, and the installed product's copy in bin is the sink if it
# defines Write-QwtLogLine - an older bin copy does not, and the payload would exit 1 on it. No usable sink fails
# the priming and rolls it back, as a payload that cannot log would fail at every boot. bin's copy is left on a
# rollback: other scripts of ours there use it too. log_sink in MARKJSON says which copy the payload will load.
$sinkSrc = $null
$sinkUsed = 'none'
if ($PSScriptRoot) { $sinkSrc = Join-Path $PSScriptRoot 'log.ps1' }
$sinkBin = Join-Path $bindir 'log.ps1'
if (-not $sinkSrc -or -not (Test-Path -LiteralPath $sinkSrc)) {
    $binSink = (Test-Path -LiteralPath $sinkBin) -and
               [bool](Select-String -LiteralPath $sinkBin -Pattern '^\s*function\s+Write-QwtLogLine\b' -Quiet -EA SilentlyContinue)
    if (-not $binSink) {
        $fail['log_sink'] = "log.ps1 is not beside pvnic-selfprime.ps1 ($sinkSrc) and bin's copy ($sinkBin) has no Write-QwtLogLine - the payload would have no log sink"
    } else {
        $sinkUsed = 'bin (pushed alone, the installed copy)'
        $sinkHash = $null
        try { $sinkHash = Get-FileHash -LiteralPath $sinkBin -Algorithm SHA256 -EA Stop } catch { }
        if ($sinkHash -and $sinkHash.Hash) { $sinkUsed += ' sha256=' + $sinkHash.Hash.Substring(0, 16) }
    }
} else {
    try {
        $sinkSame = (Test-Path -LiteralPath $sinkBin) -and
                    ((Get-FileHash -LiteralPath $sinkBin -Algorithm SHA256 -EA Stop).Hash -eq (Get-FileHash -LiteralPath $sinkSrc -Algorithm SHA256 -EA Stop).Hash)
        if (-not $sinkSame) { Copy-Item -LiteralPath $sinkSrc -Destination $sinkBin -Force -EA Stop }
        $sinkUsed = $(if ($sinkSame) { 'beside, bin already identical' } else { 'beside, copied to bin' })
    } catch { $fail['log_sink'] = "could not place log.ps1 in bin: $($_.Exception.Message)" }
}
Set-Content -Path $payload -Value $body -Encoding ASCII
if (-not (Test-Path $payload)) { $fail.payload = 'could not write payload' }
# Resolve defensively: the line above has just recorded "could not write payload", and chaining
# .Hash off a Get-FileHash that returns $null throws on exactly that defective state - replacing
# the recorded reason with a PowerShell exception. The hash is reported in the MARKJSON trailer
# (payload_sha256), so an unresolvable one must travel as a value, not as a crash. (lint L6)
$payloadHash = 'unavailable'
$ph = Get-FileHash $payload -Algorithm SHA256 -ErrorAction SilentlyContinue
if ($ph -and $ph.Hash) { $payloadHash = $ph.Hash.ToLower() }

# ---------------- tasks (registered and verified BEFORE any latch exists) ----------------
function Register-Xml($name, $xml) {
    $f = "$env:TEMP\$name.xml"
    [IO.File]::WriteAllText($f, $xml, [Text.Encoding]::Unicode)
    $out = & schtasks /create /tn $name /xml $f /f 2>&1
    if ($LASTEXITCODE -ne 0) { return "register failed: $($out -join ' ')" }
    & schtasks /query /tn $name | Out-Null
    if ($LASTEXITCODE -ne 0) { return 'query-after-register failed' }
    return $null
}

$actMain  = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$payload`""
# THE RE-ARM ACTION CARRIES NO INTERPRETER. It used to be
#   powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "$payload" -RearmOnly
# - powershell.exe starting,
# loading a profile-less host and parsing this ~500-line payload for two registry writes, of which
# PowerShell's own start is the bulk of the ~2 s the installer measured. The trigger is "shutdown
# initiated", and the Task Scheduler service terminates running actions as the system goes down, so
# those 2 s were spent inside the window where the action is killed: Last Result 267014
# (SCHED_S_TASK_TERMINATED) on every shutdown measured, and nothing anywhere said whether the two
# writes had landed - a hole, since that result is deliberately ignored as "a stop we asked for".
# cmd.exe + reg.exe is ~30 ms, and `&&` buys the two things a bare list of <Exec> actions cannot:
# strict ordering, and a STAMP that exists only once both writes have succeeded - which is what the
# boot run reads to judge the previous session (see "1a." in the payload).
# `^&` escapes the ampersand for cmd (the Enum key name has one); `&amp;` escapes it for the XML.
$stampFile = 'C:\ProgramData\QubesPvNic-rearm.stamp'
$argRearm = '/c reg add HKLM\SYSTEM\CurrentControlSet\Services\XEN\Unplug /v NICS /t REG_DWORD /d 1 /f &gt;nul' +
            ' &amp;&amp; reg add HKLM\SYSTEM\CurrentControlSet\Enum\XENBUS\VEN_XP0001^&amp;DEV_VIF /f &gt;nul' +
            " &amp;&amp; echo rearmed&gt;$stampFile"

$xmlMain = @"
<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.2" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <RegistrationInfo><Description>Qubes PV NIC self-prime: re-arm unplug latch + apply qubesdb network config</Description></RegistrationInfo>
  <Triggers>
    <BootTrigger><Enabled>true</Enabled></BootTrigger>
    <EventTrigger>
      <Enabled>true</Enabled>
      <Subscription>&lt;QueryList&gt;&lt;Query Id="0" Path="Microsoft-Windows-NetworkProfile/Operational"&gt;&lt;Select Path="Microsoft-Windows-NetworkProfile/Operational"&gt;*[System[EventID=10000]]&lt;/Select&gt;&lt;/Query&gt;&lt;/QueryList&gt;</Subscription>
      <Delay>PT3S</Delay>
    </EventTrigger>
  </Triggers>
  <Principals><Principal id="Author"><UserId>S-1-5-18</UserId><RunLevel>HighestAvailable</RunLevel></Principal></Principals>
  <Settings>
    <MultipleInstancesPolicy>Queue</MultipleInstancesPolicy>
    <StartWhenAvailable>true</StartWhenAvailable>
    <ExecutionTimeLimit>PT0S</ExecutionTimeLimit>
    <AllowHardTerminate>true</AllowHardTerminate>
    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>
    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
  </Settings>
  <Actions Context="Author"><Exec><Command>powershell.exe</Command><Arguments>$actMain</Arguments></Exec></Actions>
</Task>
"@

$xmlRearm = @"
<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.2" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <RegistrationInfo><Description>Qubes PV NIC latch re-arm at shutdown (INF clobber defense)</Description></RegistrationInfo>
  <Triggers>
    <EventTrigger>
      <Enabled>true</Enabled>
      <Subscription>&lt;QueryList&gt;&lt;Query Id="0" Path="System"&gt;&lt;Select Path="System"&gt;*[System[Provider[@Name='User32'] and EventID=1074]]&lt;/Select&gt;&lt;/Query&gt;&lt;/QueryList&gt;</Subscription>
    </EventTrigger>
  </Triggers>
  <Principals><Principal id="Author"><UserId>S-1-5-18</UserId><RunLevel>HighestAvailable</RunLevel></Principal></Principals>
  <Settings>
    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>
    <StartWhenAvailable>false</StartWhenAvailable>
    <ExecutionTimeLimit>PT1M</ExecutionTimeLimit>
    <AllowHardTerminate>true</AllowHardTerminate>
    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>
    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
  </Settings>
  <Actions Context="Author"><Exec><Command>cmd.exe</Command><Arguments>$argRearm</Arguments></Exec></Actions>
</Task>
"@

$e = Register-Xml 'QubesPvNic' $xmlMain;      if ($e) { $fail.task_main = $e }
$e = Register-Xml 'QubesPvNicRearm' $xmlRearm; if ($e) { $fail.task_rearm = $e }

# ---------------- transactionality: no tasks -> no latch, roll back everything ----------------
if ($fail.Count -gt 0) {
    schtasks /delete /tn QubesPvNic /f 2>$null | Out-Null
    schtasks /delete /tn QubesPvNicRearm /f 2>$null | Out-Null
    Remove-Item $payload -Force -EA SilentlyContinue
    reg delete "HKLM\SYSTEM\CurrentControlSet\Services\XEN\Unplug" /v NICS /f 2>$null | Out-Null
    reg delete "HKLM\SYSTEM\CurrentControlSet\Enum\XENBUS\VEN_XP0001&DEV_VIF" /f 2>$null | Out-Null
    Write-Output 'MARKJSON'
    [pscustomobject]@{ ok=$false; rolled_back=$true; errors=$fail } | ConvertTo-Json -Compress
    exit 1
}

# ---------------- side seeds (A9) ----------------
reg add "HKLM\SYSTEM\CurrentControlSet\Control\Network\NewNetworkWindowOff" /f | Out-Null
reg add "HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\DriverSearching" /v SearchOrderConfig /t REG_DWORD /d 0 /f | Out-Null
powercfg /h off 2>$null | Out-Null
# QWT logging on (Info). LogDir belongs on the PRIVATE volume - seeded by the installer, see below.
#
# An AppVM's C: is VOLATILE, so anything written to C:\ProgramData\QubesLogs is gone at the next
# boot - which makes a boot-time failure impossible to post-mortem, the exact class of bug being
# reported from the field. Worse, it LOOKS persistent: the files still there after a reboot are the
# template's, inherited through the image. Measured 2026-08-24 on win11-app: 38 files in
# C:\ProgramData\QubesLogs, 24 written by the current boot and 14 inherited.
#
# QWT's own location Q:\Qubes Logs is on the private volume and survives; it already holds 1140
# files, the newest 2026-08-21 - the day this seed moved logging off it. Seeding C: here was
# incidental to seeding LogDir at all, and it cost the ability to debug any AppVM boot.
#
# LogDir is NOT written here any more. The installer (Set-GuiAgentRegistryDefaults) seeds
# 'Q:\Qubes Logs' unconditionally, twice, and owns that value; this script used to re-write it
# from `if (Test-Path 'Q:\')`, which on an install boot where the private volume has not yet
# taken the Q: letter (the PV disk path binds at the guest's NEXT start) silently flipped a
# template's LogDir back to the volatile C:\ProgramData\QubesLogs - every AppVM then logged into
# the discarded overlay and the next boot-time failure had no evidence, the exact regression the
# paragraph above was written to end. Which value won depended on mount timing. One writer now.
# The directory is still pre-created when Q: is already there (harmless, no policy in it).
if (Test-Path 'Q:\') { New-Item -ItemType Directory -Path 'Q:\Qubes Logs' -Force | Out-Null }
reg add "HKLM\SOFTWARE\Invisible Things Lab\Qubes Tools" /v LogLevel /t REG_DWORD /d 3 /f | Out-Null
# Updates are dom0-owned (standing project rule): guest auto-update OFF. This matters more
# with the latch, because AppVMs now have working network every boot and WU would pull
# updates into a volatile root each time. NoAutoUpdate does NOT affect the dom0-driven
# template updater (it uses explicit WU COM calls, which stay functional). The driver
# exclusion also guards against WU-delivered Xen PV packages whose INF AddReg would rewrite
# Unplug\NICS=0 (the re-arm tasks are the second line of defense).
reg add "HKLM\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU" /v NoAutoUpdate /t REG_DWORD /d 1 /f | Out-Null
reg add "HKLM\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate" /v ExcludeWUDriversInQualityUpdate /t REG_DWORD /d 1 /f | Out-Null

# ---------------- arm now, via the task itself, and verify ----------------
# The REARM task, not the full applier. The transactional property ('the latch is only ever
# armed BY the task') holds either way - same payload, same SYSTEM principal - but the full
# QubesPvNic run drags a 300 s apply loop into the INSTALL boot, and the installer leaves that
# boot up ('No reboot from here'). On a StandaloneVM with a netvm whose xenvif child does not
# bind until the next start, that loop ends in a 'network configuration FAILED' popup, an Error
# event and a QubesPvNic-FAILED.txt marker (which health-check then reports) in the middle of a
# successful install. The re-arm action is now cmd.exe + reg.exe (~30 ms, no interpreter), so the
# readback below sees the latch on its first look; the 1 s poll and the 60 s deadline are unchanged.
& schtasks /run /tn QubesPvNicRearm | Out-Null
$armed = $false
foreach ($i in 1..60) {
    Start-Sleep -Seconds 1
    $n = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Services\XEN\Unplug' -EA SilentlyContinue).NICS
    $k = Test-Path 'HKLM:\SYSTEM\CurrentControlSet\Enum\XENBUS\VEN_XP0001&DEV_VIF'
    if ($n -eq 1 -and $k) { $armed = $true; break }
}
if (-not $armed) {
    schtasks /delete /tn QubesPvNic /f 2>$null | Out-Null
    schtasks /delete /tn QubesPvNicRearm /f 2>$null | Out-Null
    Remove-Item $payload -Force -EA SilentlyContinue
}

# bootlog: what the payload wrote during THIS run - every <LogDir>\pvnic-boot.ps1-*.log written since $primeStart,
# in name order, the directory by the one rule (docs/ADR-logging.md 1), asked of the sink the payload loads - bin's
# log.ps1, else the one beside this script - in a child scope so its functions stay out of this one. None (the usual
# case: this run arms the latch through the cmd.exe re-arm task, not the payload) falls back to the file the
# payload wrote before it moved, as this field always read.
$bootLogDir = $null
foreach ($s in @($sinkBin, $sinkSrc)) {
    if ($s -and (Test-Path -LiteralPath $s)) { try { $bootLogDir = & { . $s; Get-QwtLogDir } } catch { }; if ($bootLogDir) { break } }
}
$bootLogs = @(Get-ChildItem -LiteralPath $bootLogDir -Filter 'pvnic-boot.ps1-*.log' -EA SilentlyContinue |
              Where-Object { $_.LastWriteTime -ge $primeStart } | Sort-Object Name)
if ($bootLogs.Count -gt 0) {
    $bootLogText = (@($bootLogs | ForEach-Object { "$(Get-Content -LiteralPath $_.FullName -Raw -EA SilentlyContinue)" }) -join ' ')
} else {
    $bootLogText = "$(Get-Content 'C:\ProgramData\QubesPvNic.log' -Raw -EA SilentlyContinue)"
}

Write-Output 'MARKJSON'
[pscustomobject]@{
    ok           = $armed
    armed        = $armed
    nics         = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Services\XEN\Unplug' -EA SilentlyContinue).NICS
    vif_enum_key = (Test-Path 'HKLM:\SYSTEM\CurrentControlSet\Enum\XENBUS\VEN_XP0001&DEV_VIF')
    payload_sha256 = $payloadHash
    task_main    = ((& schtasks /query /tn QubesPvNic 2>&1 | Select-String QubesPvNic | Select-Object -First 1) -replace '\s+',' ')
    task_rearm   = ((& schtasks /query /tn QubesPvNicRearm 2>&1 | Select-String QubesPvNicRearm | Select-Object -First 1) -replace '\s+',' ')
    # must be $false on the normal path: the stock task is deleted with network-setup.exe above
    # exit code, not output text: the 'does not exist' error names the task on some builds
    stock_reapply_task = $(& schtasks /query /tn QubesNetworkReapply 2>&1 | Out-Null; $LASTEXITCODE -eq 0)
    hibernation_off = -not (Test-Path 'C:\hiberfil.sys')
    bootlog      = ($bootLogText -replace '\s+',' ')
    log_sink     = $sinkUsed
} | ConvertTo-Json -Compress

# EXIT ON OUR OWN VERDICT, NEVER ON WHATEVER RAN LAST.
# Regression found in acceptance 2026-09-08: the stock_reapply_task probe above is the LAST
# external command in this script, and on the NORMAL path that task does not exist - so schtasks
# leaves a failing $LASTEXITCODE and, with no explicit exit, PowerShell hands that back as the
# SCRIPT's verdict. A successful priming ("ok":true,"armed":true) therefore reported failure, and
# the installer's check - correctly honouring the exit code since today - refused to arm the
# unplug latch on a guest that had primed perfectly.
# A diagnostic probe must never be able to decide the caller's verdict.
if ($armed) { exit 0 } else { exit 1 }
