// ---- NETSETUP-CS-BEGIN  (the QwtngNetSetup service; built and signed in CI by qwt-full with the .NET Framework
//      csc, i.e. C# 5 - no newer syntax. It was compiled on the guest until 2026-12-07: unsigned, so uncacheable)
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
            // WinINet mirrors the template's call into the 32-bit view (probe on win11r-sct2, 2026-12-13); an AppVM of it held
            // ProxyServer=ours, ProxyEnable=1 there after the 64-bit ones were gone (win11r-sct2b).
            using (RegistryKey k = Registry.LocalMachine.OpenSubKey(@"SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Internet Settings", true)) {
                if (k != null && (k.GetValue("ProxyServer") as string) == ours) {
                    k.SetValue("ProxyEnable", 0, RegistryValueKind.DWord);
                    k.DeleteValue("ProxyServer", false); k.DeleteValue("ProxyOverride", false);
                    done.Add("machine WinINET proxy (32-bit)");
                }
            }
            // The machine WinINet connection the template wrote (wininet-machine-proxy.ps1): deleted, not rewritten - absent is a
            // fresh install's state - and only when it names our relay. Both registry views: an AppVM of a fixed template
            // (win11r-sct2a, 2026-12-13) held the copy under WOW6432Node after the 64-bit one was gone.
            {
                var gone = new List<string>();
                foreach (string cnK in new string[] { @"SOFTWARE\Microsoft\Windows\CurrentVersion\Internet Settings\Connections",
                                                      @"SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Internet Settings\Connections" })
                    using (RegistryKey k = Registry.LocalMachine.OpenSubKey(cnK, true)) {
                        if (k == null) continue;
                        foreach (string n in new string[] { "DefaultConnectionSettings", "SavedLegacySettings" }) {
                            byte[] b = k.GetValue(n) as byte[];
                            if (b != null && System.Text.Encoding.ASCII.GetString(b).Contains(ours)) {
                                k.DeleteValue(n, false); gone.Add(cnK.Contains("WOW6432Node") ? n + " (32-bit)" : n);
                            }
                        }
                    }
                if (gone.Count > 0) done.Add("machine WinINet connection (" + string.Join(", ", gone.ToArray()) + ")");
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
