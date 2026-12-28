// Qubes updates-proxy forwarder for Windows (PLAN-updates-proxy.md, Stage 3-4).
//
// The Linux forwarder pipes each TCP connection straight into a qrexec stream. Windows
// qrexec-client-vm cannot do that: it TRIGGERS a service and exits; the vchan stdio is wired
// to a freshly spawned HANDLER process, never to the caller. So a TCP-to-qrexec bridge needs
// a connect-back relay, in two modes in one exe:
//
//   --listen [port] : bind 127.0.0.1:port (the updates-proxy endpoint the WU planes point at).
//       Per accepted connection A: mint a token, bind an ephemeral loopback control port P,
//       spawn  qrexec-client-vm.exe  "<target>|qubes.UpdatesProxy|<user>|<self> --relay P T",
//       accept the relay's connect-back B on P (token-checked), then pump A <-> B.
//
//   --relay <port> <token> : the qrexec HANDLER (its stdin/stdout ARE the vchan, 8-bit clean).
//       Connect to 127.0.0.1:<port>, send the token line, then pump that socket <-> raw stdio.
//
// Bytes:  WU -> A -> B -> relay.stdout=vchan -> qubes.UpdatesProxy -> netvm tinyproxy -> net
//         and the mirror on the way back. Fully duplex, half-close aware, no CRLF translation.
//
// NOTE (Stage 2 findings): qrexec-client-vm.exe is NOT on the qrexec-session PATH - call it by
// full path. And do NOT impose short read timeouts here - WU/BITS set their own, and a torified
// proxy adds seconds (a 50s+ round trip was observed).
//
// C# 5 ONLY: the in-box csc (Framework v4.0.30319) is pre-Roslyn - no string interpolation, no
// 'using var', no out-vars. Keep it that way so it compiles on-guest with no build infra.
//
// THE RELAY SERVES OR REFUSES - IT NEVER HANDS WINDOWS UPDATE A TRANSIENT FAILURE (owner rule,
// 2026-09-17, after findings/issues.md P1 "A KILLED UPDATE PASS COSTS dom0 TWO SILENT HOURS"). On a
// NIC-less guest NLA always says "not connected", so any socket-level failure this relay produces
// for a Windows Update request - a reset, a bare close, a 5xx it would retry - becomes "transient
// error + network not connected -> wait for a network event that never comes": the synchronous COM
// search then sits until the task's 2 h limit kills the pass. Measured in the decoded WU log:
// 21 aborted connections (80072EFE, reset by this side), then "A transient error was identified and
// the network is not connected ... Will retry" and two hours of nothing. Therefore:
//   - a SANCTIONED request (allowed host, allowed peer) is SERVED: a channel is opened if none is
//     warm, and the client is never closed for pool, keep-alive, warm-up or drain reasons;
//   - a sanctioned request the relay genuinely cannot serve (qrexec spawn / connect-back failed) is
//     answered 403 Forbidden + Connection: close + X-Qubes-Relay: <reason>, which WU treats as
//     final, plus a CLOSE log line - never 5xx, never Retry-After, never a bare close;
//   - a relayed plain response always says Connection: close, because this relay serves one request
//     per connection and a reused socket would meet a reset;
//   - an unsanctioned host gets 403, an unsanctioned peer gets the RST - both immediate and final;
//   - every inbound close that is not the normal end of a served response is logged with its
//     reason and the peer.
//
// Target VM: --target (or QUBES_UPDATES_TARGET env), default "@default" so dom0 policy routes it.
using System;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Threading;
using System.Threading.Tasks;

static class Relay
{
    const string Service = "qubes.UpdatesProxy";
    // Delivery Optimization opens a STORM of speculative connections (thousands, many closed
    // before sending a byte). A qrexec spawn per connection fork-bombs the proxy qube (R3).
    // Two defenses: (1) read the first request bytes BEFORE spawning, so abandoned connections
    // cost nothing; (2) cap concurrent qrexec handlers so the storm cannot exhaust RAM/tmpfs.
    static readonly SemaphoreSlim _gate = new SemaphoreSlim(MaxConn());

    // WARM POOL. Measured 2026-08-13: Windows Update's own downloader issues MANY short ranged
    // connections (~230 KB each), and each one paid the FULL setup cost on the critical path -
    // spawn qrexec-client-vm, dom0 policy evaluation, service start in the proxy qube, connect
    // back, token handshake. That is 5-6 s per connection even when almost no bytes move
    // (measured: up=958 down=958 ms=6481), which collapsed throughput to ~200 KB/s against the
    // ~13 MB/s a single long-lived connection achieves through the same relay.
    //
    // The setup cannot be made cheaper, but it CAN be paid in advance: keep a few channels
    // spawned and connected back, so an inbound connection takes a ready one immediately while
    // a background filler starts its replacement. A channel is used ONCE (an HTTP proxy session
    // ends with its client), so this trades a small number of speculative spawns for latency -
    // the same bargain the read-first check already makes in the other direction.
    class Ready
    {
        public TcpClient Relay;
        public NetworkStream Stream;
        public string Token;
        public DateTime Born;
    }
    static readonly ConcurrentQueue<Ready> _pool = new ConcurrentQueue<Ready>();
    // Channels TakeWarm found stale/dead go here, NOT closed inline: the filler closes them PACED
    // (100 ms apart), off the request path. Without this, a sparse-active regime (every request finds
    // the whole pool aged past PoolAgeSeconds) would fire an up-to-8-wide grant-revoke BURST on a
    // client's critical path - the very burst the paced idle-drain exists to avoid.
    static readonly ConcurrentQueue<Ready> _toClose = new ConcurrentQueue<Ready>();

    // DEMAND LATCH + CHURN COUNTERS (2026-08-20). Per-channel churn is the suspected trigger of the
    // grant-revoke spin that intermittently wedges the guest, so the filler now warms the pool only
    // while there is DEMAND: an allowed, non-abandoned inbound within PoolIdleSeconds(). The latch
    // starts at "now" for a relay a caller starts for its own use (--parent-pid), so its first request finds
    // the pool warm. The template's permanent relay (--permanent) starts it at 0: it starts at boot, and
    // startup is not demand there, or every template boot would warm the pool for nobody. NoteDemand() is called in
    // exactly two places, both strictly AFTER read-first and the allowlist, so abandoned sockets and
    // denied telemetry can never keep the pool warm.
    static long _lastDemandTicks = DateTime.UtcNow.Ticks;
    static void NoteDemand() { Interlocked.Exchange(ref _lastDemandTicks, DateTime.UtcNow.Ticks); }
    // _opened counts EVERY OpenChannel success - one open is one vchan channel whose grants are
    // permitted and later revoked (one open implies exactly one eventual close), so its growth RATE is
    // the churn this redesign reduces, counted at the single choke point every channel passes through.
    // All longs go through Interlocked: this can run as a 32-bit process, where long loads are not atomic.
    static long _opened = 0;
    static long _drained = 0;
    static long _deadAtTake = 0, _staleAtTake = 0;
    static long _warmHits = 0, _warmMisses = 0;

    static int PoolTarget()
    {
        int pt;
        if (int.TryParse(Environment.GetEnvironmentVariable("QUBES_UPDATES_POOL"), out pt) && pt >= 0) return pt;
        return 8;
    }
    // A pooled channel holds a proxy session open; the far end will eventually drop an idle one, so
    // treat anything older than this as stale. 25 was a GUESS. The CONN log says the tunnel side never
    // closes an active session first (eof=tunnel 0/342) and tinyproxy's request-read timeout defaults
    // to 600 s - but the compiled default does not move on inference: it stays 25 until
    // guest/wu-idle-tolerance.ps1 has MEASURED the real idle drop on this deployment, then it gets
    // bumped to just under the measured value. Override with QUBES_UPDATES_POOLAGE (the probe does).
    static int PoolAgeSeconds()
    {
        int s;
        if (int.TryParse(Environment.GetEnvironmentVariable("QUBES_UPDATES_POOLAGE"), out s) && s > 0) return s;
        return 25;
    }
    // How long with no demand before the filler stops warming and DRAINS the pool to zero. Measured
    // 2026-08-19: the always-on filler cycled ~8 channels per 25 s age-out with no traffic at all
    // (~4600 spawn/close cycles in 4 idle hours) - grant permit/revoke churn with zero benefit, in
    // exactly the regime suspected of wedging the guest. Override with QUBES_UPDATES_IDLESECS.
    // Keep IDLESECS >= POOLAGE: if POOLAGE is later raised above this, every think-gap in a pass would
    // trip a full drain+refill; raise IDLESECS alongside any POOLAGE bump.
    static int PoolIdleSeconds()
    {
        int s;
        if (int.TryParse(Environment.GetEnvironmentVariable("QUBES_UPDATES_IDLESECS"), out s) && s > 0) return s;
        return 60;
    }

    // Grace period for the second direction to finish once the first has ended. Override with
    // QUBES_UPDATES_DRAINMS if a slow link ever needs longer; 3000 was the original value and it
    // cost ~6 s of pure latency per connection (two drains in series).
    // ALLOWLIST. The relay carries whatever the guest aims at it, and the proxy is only up during
    // an update pass - which is exactly when every Windows background client discovers a working
    // route. Measured 2026-08-14 during ONE pass: Office telemetry (ecs.office.com) held a channel
    // 125 s, Defender (wdcpalt.microsoft.com) 133 s, OneDrive (g.live.com, oneclient.sfx.ms) 128 s,
    // plus 20 NCSI probes - against a warm pool of 8 and MAXCONN 32. That starves the update
    // traffic we raised the proxy for, and it is egress we never intended to grant: a qube with
    // no netvm should not be phoning home to Office because an update is running.
    // Suffix match, case-insensitive. Override with QUBES_UPDATES_ALLOW (comma-separated).
    // ONE PEER SKIPS THIS LIST: command-line winget, identified by image path and package identity (PeerIsWinget,
    // ADR-updater section 18 point 7, owner 2026-11-21 «yes lets allow any host»). That, not go.microsoft.com below,
    // is now the widest grant the relay makes.
    static string[] AllowList()
    {
        string env = Environment.GetEnvironmentVariable("QUBES_UPDATES_ALLOW");
        if (!string.IsNullOrEmpty(env)) return env.Split(',');
        return new string[] {
            "windowsupdate.com",            // au.download..., ctldl... (cert trust lists)
            "update.microsoft.com",         // fe2cr/fe3cr, sls, catalog
            "delivery.mp.microsoft.com",    // tlu.dl... - the actual payload CDN
            "download.microsoft.com",
            "microsoftupdate.com",
            // Defender signature updates. Measured 2026-08-21: the FULL package is an ordinary
            // HTTPS GET (203 MB), NOT Delivery-Optimization-only as previously recorded - but the
            // version parameters are mandatory (the bare URL 404s), so the fwlink redirect has to be
            // followed to learn the current packageVersion/engineVersion.
            "definitionupdates.microsoft.com",  // the signature package itself - single purpose
            // NOTE, deliberately: go.microsoft.com is a general REDIRECTOR, so this is the widest
            // entry in the list - it can point the caller at many Microsoft properties, not one file
            // server. Added on the owner's explicit instruction (2026-08-21). The exposure stays
            // bounded by the peer allowlist alone (only an update process may use the proxy at all, by
            // identity - ADR-updater §18 point 2: the process gate is the only gate; the relay is permanent
            // on a template, so there is no time bound).
            "go.microsoft.com",             // ONLY to resolve the Defender fwlink redirect
        };
    }
    static bool Allowed(string target)
    {
        if (string.IsNullOrEmpty(target)) return false;
        int colon = target.IndexOf(':');
        string h = (colon > 0 ? target.Substring(0, colon) : target).Trim().ToLowerInvariant();
        foreach (string suffix in AllowList())
        {
            string sfx = suffix.Trim().ToLowerInvariant();
            if (sfx.Length == 0) continue;
            if (h == sfx || h.EndsWith("." + sfx)) return true;
        }
        return false;
    }

    // Pull the destination out of an HTTP proxy request: "GET http://host/path" or "CONNECT host:443".
    static string TargetOf(string requestLine)
    {
        if (string.IsNullOrEmpty(requestLine)) return "";
        string[] parts = requestLine.Split(' ');
        if (parts.Length < 2) return "";
        string u = parts[1];
        if (u.StartsWith("http://", StringComparison.OrdinalIgnoreCase)) u = u.Substring(7);
        else if (u.StartsWith("https://", StringComparison.OrdinalIgnoreCase)) u = u.Substring(8);
        int slash = u.IndexOf('/');
        if (slash >= 0) u = u.Substring(0, slash);
        return u;
    }

    static int DrainMs()
    {
        int d;
        if (int.TryParse(Environment.GetEnvironmentVariable("QUBES_UPDATES_DRAINMS"), out d) && d >= 0) return d;
        return 250;
    }
    static int MaxConn()
    {
        int mc;
        if (int.TryParse(Environment.GetEnvironmentVariable("QUBES_UPDATES_MAXCONN"), out mc) && mc > 0) return mc;
        // The permanent relay is started by its task, with no environment of the pass's: 256 is what the pass set
        // (QUBES_UPDATES_MAXCONN) for its own relay before the relay became permanent.
        return _permanent ? 256 : 32;
    }
    // --permanent: the template's relay, started by its boot task QubesUpdatesRelay (ADR-updater 12.4 point 3).
    static bool _permanent;

    static int Main(string[] args)
    {
        try
        {
            if (args.Length >= 3 && args[0] == "--relay")
            {
                // Optional --log so the HANDLER can record why its pumps stopped. It is spawned by
                // qrexec with no console anyone reads, so without a file it can only fail silently.
                string ld = null;
                for (int i = 3; i + 1 < args.Length; i++) if (args[i] == "--log") ld = args[i + 1];
                return RunRelay(int.Parse(args[1]), args[2], ld);
            }
            if (args.Length >= 1 && args[0] == "--listen")
                return RunListen(args);
            if (args.Length >= 1 && args[0] == "--selftest")
                return SelfTest();
            Console.Error.WriteLine("usage: qubes-updates-relay --listen [port] [--target VM] [--user U] [--log DIR] [--log-file PATH] [--parent-pid PID | --permanent]");
            Console.Error.WriteLine("       qubes-updates-relay --selftest                      (response-framing contract)");
            Console.Error.WriteLine("       qubes-updates-relay --relay <controlPort> <token>   (internal; spawned via qrexec)");
            return 2;
        }
        catch (Exception e) { Console.Error.WriteLine("FATAL " + e); return 1; }
    }

    // ---- SELFTEST: the response-framing contract ----------------------------------------
    // Runs ReadResponse against canned streams. No network, no qrexec, no PowerShell interop -
    // deterministic and fast, so it can gate a build. Every case here corresponds to a defect that
    // actually shipped (see the comments on MaxVerifyBytes and the honesty gate in HandlePlainHttp).
    // Re-introduce any of those defects and the matching case fails; that is the point of it.
    static int SelfTest()
    {
        int failed = 0;
        Func<byte[], byte[], byte[]> cat = delegate(byte[] x, byte[] y)
        {
            byte[] o = new byte[x.Length + y.Length];
            Buffer.BlockCopy(x, 0, o, 0, x.Length);
            Buffer.BlockCopy(y, 0, o, x.Length, y.Length);
            return o;
        };
        Action<string, bool> check = delegate(string name, bool ok)
        {
            Console.WriteLine((ok ? "PASS " : "FAIL ") + name);
            if (!ok) failed++;
        };

        // 1. A body past MaxVerifyBytes must arrive WHOLE (spill), not be cut at the mark.
        int big = 20 * 1024 * 1024;
        byte[] r1in = cat(Encoding.ASCII.GetBytes("HTTP/1.1 200 OK\r\nContent-Length: " + big + "\r\nConnection: keep-alive\r\n\r\n"), new byte[big]);
        MemoryStream c1 = new MemoryStream();
        HttpResponse r1 = ReadResponse(new MemoryStream(r1in), c1).Result;
        check("large: body delivered whole (" + r1.GotBody + "/" + big + ")", r1.GotBody >= big);
        // NOT "> 16MB": the truncating build still read one 64KB chunk past the mark before breaking,
        // so that comparison passed on a broken binary and proved nothing. Demand the client got the
        // ENTIRE response - headers plus every body byte - which only the spill path can deliver.
        // The spill rewrites the header block (Connection: keep-alive -> close, 5 bytes shorter), so
        // the expected length is r1in's minus those 5, and the delivered header must say close.
        int r1want = r1in.Length - ("keep-alive".Length - "close".Length);
        check("large: client received the whole response (" + c1.Length + "/" + r1want + ")", c1.Length == r1want);
        byte[] c1b = c1.ToArray();
        string c1hdr = Encoding.ASCII.GetString(c1b, 0, Math.Min(c1b.Length, 200));
        check("large: the spilled header block says Connection: close, not keep-alive",
              c1hdr.IndexOf("\r\nConnection: close\r\n") > 0 && c1hdr.IndexOf("keep-alive") < 0);
        check("large: spilled to client", r1.Streamed && c1.Length > 16 * 1024 * 1024);
        check("large: reported complete", r1.Complete);

        // 2. A short Content-Length body must read INCOMPLETE so the caller can refuse it.
        HttpResponse r2 = ReadResponse(
            new MemoryStream(cat(Encoding.ASCII.GetBytes("HTTP/1.1 200 OK\r\nContent-Length: 5000\r\n\r\n"), new byte[1000])),
            new MemoryStream()).Result;
        check("short: reported incomplete", !r2.Complete);

        // 3. A terminated chunked body is COMPLETE. It used to report False, and the updater's
        //    give-up regex counted that false negative as a lost fetch.
        HttpResponse r3 = ReadResponse(
            new MemoryStream(Encoding.ASCII.GetBytes("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n")),
            new MemoryStream()).Result;
        check("chunked: terminated reads complete", r3.Complete && r3.Chunked);

        // 4. A chunked body cut before its terminator is INCOMPLETE.
        HttpResponse r4 = ReadResponse(
            new MemoryStream(Encoding.ASCII.GetBytes("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n")),
            new MemoryStream()).Result;
        check("chunked: truncated reads incomplete", !r4.Complete);

        // 5. Close-delimited: the clean close IS the framing, so it is complete.
        HttpResponse r5 = ReadResponse(
            new MemoryStream(Encoding.ASCII.GetBytes("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\nsome body bytes")),
            new MemoryStream()).Result;
        check("close-delimited: complete on EOF", r5.Complete);

        // 6. A reply to HEAD advertises Content-Length and sends NO body. This shipped broken for a
        //    few hours: the honesty gate refused a real `HEAD ...windows-kb5001716...` with 502 after
        //    six attempts (body=0/858972). Headers ARE the whole answer here.
        HttpResponse r6 = ReadResponse(
            new MemoryStream(Encoding.ASCII.GetBytes("HTTP/1.1 200 OK\r\nContent-Length: 858972\r\n\r\n")),
            new MemoryStream(), true).Result;
        check("HEAD: headers-only reads complete", r6.Complete);

        // 7. Same shape, but a GET - here a missing body IS a truncation and must still be caught,
        //    otherwise case 6 would have been "fixed" by blinding the check.
        HttpResponse r7 = ReadResponse(
            new MemoryStream(Encoding.ASCII.GetBytes("HTTP/1.1 200 OK\r\nContent-Length: 858972\r\n\r\n")),
            new MemoryStream(), false).Result;
        check("GET: headers-only still reads INCOMPLETE", !r7.Complete);

        // 8. 204 No Content carries no body regardless of method.
        HttpResponse r8 = ReadResponse(
            new MemoryStream(Encoding.ASCII.GetBytes("HTTP/1.1 204 No Content\r\nContent-Length: 0\r\n\r\n")),
            new MemoryStream(), false).Result;
        check("204: reads complete", r8.Complete);

        // 9. U5: PidForLocalPort under TABLE CHURN. The defect was that the TCP table can grow
        //    between the sizing call and the fetch, the fetch then returns ERROR_INSUFFICIENT_BUFFER,
        //    and the old code answered -1 - which the accept loop reads as "not the update process"
        //    and RST-denies a legitimate Windows Update connection. Exercise the real function on a
        //    real socket while deliberately churning the table, and demand it resolve EVERY time.
        //    A wrong answer here is a denied update, so "mostly right" is not a pass.
        {
            int me = Process.GetCurrentProcess().Id;
            int wrong = 0, failedLookup = 0, iterations = 300;
            TcpListener probe = new TcpListener(IPAddress.Loopback, 0);
            probe.Start();
            int listenPort = ((IPEndPoint)probe.LocalEndpoint).Port;
            // Sequential connects are not enough: the race needs the table to grow BETWEEN the
            // sizing call and the fetch, so churn it from other threads WHILE the lookup runs.
            bool churning = true;
            List<Thread> churners = new List<Thread>();
            for (int t = 0; t < 4; t++)
            {
                Thread th = new Thread(delegate()
                {
                    List<TcpClient> mine = new List<TcpClient>();
                    while (churning)
                    {
                        try { TcpClient c = new TcpClient(); c.Connect(IPAddress.Loopback, listenPort); mine.Add(c); } catch { }
                        if (mine.Count > 40) { foreach (TcpClient c in mine) { try { c.Close(); } catch { } } mine.Clear(); }
                    }
                    foreach (TcpClient c in mine) { try { c.Close(); } catch { } }
                });
                th.IsBackground = true; th.Start(); churners.Add(th);
            }
            for (int i = 0; i < iterations; i++)
            {
                int got = PidForLocalPort(listenPort);
                if (got == PidLookupFailed) failedLookup++;
                else if (got != me) wrong++;
            }
            churning = false;
            foreach (Thread th in churners) { try { th.Join(2000); } catch { } }
            probe.Stop();
            check("U5: pid lookup never failed under churn (" + failedLookup + "/" + iterations + " failures)", failedLookup == 0);
            check("U5: pid lookup always identified this process (" + wrong + "/" + iterations + " wrong)", wrong == 0);
        }

        // 10. U6: the service-PID map at the START of a pass, replayed from the field failure
        //     (GWeck #146/#153, reproduced 2026-09-16 on win11-gwt - see ServicePidMap). The map was
        //     built for the agent's own CTL fetches while wuauserv was Stopped; wuauserv then started
        //     for the scan and dialled 3.7 s later, inside the 5 s TTL. The old code answered that
        //     miss from the stale map and denied Windows Update. Scripted SCM, no service manager.
        {
            Dictionary<int, string> scm = new Dictionary<int, string>();
            ServicePidMap map = new ServicePidMap(
                delegate { return new string[] { "wuauserv" }; },
                delegate(string[] names) { return new Dictionary<int, string>(scm); });
            DateTime t0 = new DateTime(2026, 9, 16, 13, 27, 58, DateTimeKind.Utc);
            check("U6: a non-service caller on an empty map is a miss", map.HostedBy(4242, t0) == null);
            scm[8908] = "wuauserv";   // the scan starts wuauserv - AFTER the map was built
            check("U6: wuauserv started after the map was built is admitted 3.7 s later (a miss re-enumerates)",
                  map.HostedBy(8908, t0.AddSeconds(3.7)) == "wuauserv");
            int rounds = map.Enumerations;
            check("U6: a hit inside the TTL is served from the map (no SCM round)",
                  map.HostedBy(8908, t0.AddSeconds(4.5)) == "wuauserv" && map.Enumerations == rounds);
            scm.Remove(8908);   // the service stopped; its PID may be reused by anything
            check("U6: a hit past the TTL is re-checked, and a stopped service is no longer admitted",
                  map.HostedBy(8908, t0.AddSeconds(10)) == null);
        }

        Console.WriteLine(failed == 0 ? "=== SELFTEST OK ===" : ("=== SELFTEST FAILED (" + failed + ") ==="));
        return failed == 0 ? 0 : 1;
    }

    static string QrexecClientVm()
    {
        string v = Environment.GetEnvironmentVariable("QREXEC_CLIENT_VM");
        if (string.IsNullOrEmpty(v)) v = @"C:\Program Files\Qubes Tools\bin\qrexec-client-vm.exe";
        return Environment.ExpandEnvironmentVariables(v);
    }

    // ---- POSITIONAL access control ------------------------------------------------------
    //
    // The proxy must be reachable BY THE UPDATE PROCESS, not BY ANYTHING THAT HAPPENS TO RUN
    // WHILE AN UPDATE IS IN FLIGHT. Time-scoping ("the proxy is only up during a pass") is not
    // access control: while it is up, every background HTTP client in the guest discovers the
    // system proxy and phones home - measured on an "offline" guest as 147 dom0
    // qubes.UpdatesProxy policy hits in one afternoon, still dripping hours after the last scan.
    //
    // THE PROCESS GATE IS THE GATE (ADR-updater §18, owner 2026-11-18: «we want to keep the process gate ... so no time
    // window», «and that it is not accessible by non-update process (test it)»). On a template both the proxy CONFIGURATION
    // and this RELAY are permanent (--permanent, started by its boot task; ADR-updater 12.4 point 3), so no time bound is
    // left at all, which is why the gate decides by IDENTITY - LocalSystem token, image
    // under the Windows/Defender folders, the pass registered by pid and start time - and not by name: measured on
    // win11de26-t79 (as shipped: a renamed curl and the signed-in user's powershell were served) and t80 (this code:
    // both refused, the registered pass and a System32 image served).
    //
    // The relay is the only place that can tell WHO is calling, so it decides. Each accepted
    // connection is mapped back to the owning process through the TCP table, and only processes
    // that ARE the update are served: the service host running Windows Update / Delivery
    // Optimization / BITS / Defender, the servicing stack, and our own agent. Everything else is
    // refused and logged by name, so a denial is diagnosable rather than mysterious.
    //
    // QUBES_UPDATES_PEER_ALLOWLIST=off disables the check (diagnostics only - it restores the
    // old, purely temporal behaviour).
    [DllImport("iphlpapi.dll", SetLastError = true)]
    static extern uint GetExtendedTcpTable(IntPtr table, ref int size, bool order, int af,
                                           int tableClass, int reserved);

    [StructLayout(LayoutKind.Sequential)]
    struct MIB_TCPROW_OWNER_PID
    {
        public uint state; public uint localAddr; public uint localPort;
        public uint remoteAddr; public uint remotePort; public uint owningPid;
    }

    const uint ERROR_INSUFFICIENT_BUFFER = 122;
    internal const int PidLookupFailed = -2;   // distinct from -1 "scanned, no such port"

    // Returns the owning PID of a local port, -1 if the port is genuinely not in the table, or
    // PidLookupFailed if the table could not be read at all.
    //
    // THE RACE THIS EXISTS TO SURVIVE: the table is sized by one call and fetched by a second, and
    // ANY process opening a socket in between makes it grow - the fetch then fails with
    // ERROR_INSUFFICIENT_BUFFER. That used to `return -1`, which the caller reads as "not an update
    // process" and answers with an RST. A LEGITIMATE Windows Update connection was therefore denied
    // at random, and Windows concluded it had no internet. Re-size and retry, with slack on top so
    // the common case does not even need a second pass. Still fail-CLOSED: a lookup that never
    // succeeds denies, it just says so distinctly instead of masquerading as a verdict.
    static int PidForLocalPort(int port)
    {
        // AF_INET=2, TCP_TABLE_OWNER_PID_ALL=5. Ports in the table are big-endian in the low word.
        for (int attempt = 0; attempt < 5; attempt++)
        {
            int size = 0;
            GetExtendedTcpTable(IntPtr.Zero, ref size, true, 2, 5, 0);
            if (size <= 0) continue;
            size += 16 * 1024;   // room for rows added between the sizing call and the fetch
            IntPtr buf = Marshal.AllocHGlobal(size);
            try
            {
                uint rc = GetExtendedTcpTable(buf, ref size, true, 2, 5, 0);
                if (rc == ERROR_INSUFFICIENT_BUFFER) continue;   // grew again - size it afresh
                if (rc != 0) return PidLookupFailed;
                int rows = Marshal.ReadInt32(buf);
                IntPtr row = (IntPtr)((long)buf + 4);
                int rowSize = Marshal.SizeOf(typeof(MIB_TCPROW_OWNER_PID));
                for (int i = 0; i < rows; i++)
                {
                    MIB_TCPROW_OWNER_PID r = (MIB_TCPROW_OWNER_PID)Marshal.PtrToStructure(row, typeof(MIB_TCPROW_OWNER_PID));
                    int p = (int)(((r.localPort & 0xFF) << 8) | ((r.localPort & 0xFF00) >> 8));
                    if (p == port) return (int)r.owningPid;
                    row = (IntPtr)((long)row + rowSize);
                }
                return -1;   // the table WAS read; this port simply is not in it
            }
            finally { Marshal.FreeHGlobal(buf); }
        }
        return PidLookupFailed;
    }

    // PIDs that ARE the update: the hosts of the update-related services, plus this process and
    // whatever launched it (our agent drives catalog downloads through this same relay).
    static readonly string[] BuiltinServices = { "wuauserv", "DoSvc", "BITS", "WinDefend", "cryptsvc", "TrustedInstaller" };
    static readonly string[] BuiltinImages   = { "MpCmdRun", "TiWorker", "TrustedInstaller", "dism", "DismHost", "MsMpEng" };

    // GRANULAR POLICY. Because the decision is made by identity rather than by time, access can
    // be granted to one more updater without opening the proxy to everything else. Two
    // REG_MULTI_SZ values under HKLM\SOFTWARE\Qubes\UpdatesProxy extend the built-in sets:
    //     AllowedImages    process names, without .exe   (e.g. "MyVendorUpdater")
    //     AllowedServices  service names                 (e.g. "MyVendorUpdateSvc")
    // They are ADDITIVE and re-read every few seconds, so a qube can be granted a third-party
    // updater by policy - per qube, per updater - instead of by leaving a hole open in time.
    static string[] PolicyList(string valueName)
    {
        try
        {
            using (Microsoft.Win32.RegistryKey k = Microsoft.Win32.Registry.LocalMachine.OpenSubKey(
                       @"SOFTWARE\Qubes\UpdatesProxy"))
            {
                if (k == null) return new string[0];
                string[] v = k.GetValue(valueName) as string[];
                return v ?? new string[0];
            }
        }
        catch { return new string[0]; }
    }

    static string[] UpdateServices
    {
        get
        {
            List<string> l = new List<string>(BuiltinServices);
            l.AddRange(PolicyList("AllowedServices"));
            return l.ToArray();
        }
    }
    static string[] UpdateImages
    {
        get
        {
            List<string> l = new List<string>(BuiltinImages);
            l.AddRange(PolicyList("AllowedImages"));
            return l.ToArray();
        }
    }

    // A denied client retries, and a log line per retry buries everything else. One line per
    // distinct caller per minute keeps the signal ("who was refused") without the noise - but the
    // repeats are COUNTED and the count is written when the window closes, so a burst of resets can
    // never leave zero lines. 2026-09-17 (findings/issues.md P1 "A KILLED UPDATE PASS COSTS dom0 TWO
    // SILENT HOURS"): Windows Update logged 21 aborted connections (80072EFE = reset by this relay's
    // side) and this log had NO line for any of them, so which path reset them could not be answered.
    // The suppression stays ONLY here, for the policy RST of a non-update caller.
    class DenyWindow { public DateTime Since; public int Suppressed; }
    static readonly Dictionary<string, DenyWindow> _denyLogged = new Dictionary<string, DenyWindow>();
    const int DenyWindowSeconds = 60;
    static Timer _denyFlushTimer;   // RunListen's periodic DenyFlush; a field so the GC cannot collect it
    // `peerPid` names the denied process by EVERY service it hosts (HostedSuffix) - looked up only
    // when a line is actually written, so a storm of suppressed repeats costs no SCM rounds.
    static void DenyLog(string who, int peerPid, DateTime now)
    {
        lock (_denyLogged)
        {
            DenyWindow w;
            if (_denyLogged.TryGetValue(who, out w) && (now - w.Since).TotalSeconds < DenyWindowSeconds) { w.Suppressed++; return; }
            if (w != null && w.Suppressed > 0) Log(DenySuppressedLine(who, w.Suppressed));   // GUARD:deny-count
            _denyLogged[who] = new DenyWindow { Since = now, Suppressed = 0 };
        }
        // A caller whose pid could not be looked up is denied by an infrastructure failure, not by policy (RunListen): W, not I.
        char level = (who != null && who.StartsWith("pid-lookup-failed(", StringComparison.Ordinal)) ? 'W' : 'I';
        Log(level, "DENY " + who + HostedSuffix(peerPid) + " - not part of the update. The proxy serves the update process only; "
                     + "this caller sees an unreachable proxy, exactly as it would on an offline guest.");
    }
    // A denied svchost used to be logged as "svchost (pid N)" and nothing more - so whether pid 3468
    // (denied on the German 25H2 template, 2026-09-17) ran a piece of the update stack could not be
    // read from the log. Name ALL the services the SCM says the pid hosts, not only the policy names
    // the allowlist compares against. The enumerator is a field so the offline suite can script it.
    static Func<int, string[]> _servicesOfPid = ScmServicesOfPid;
    static string HostedSuffix(int pid)
    {
        if (pid <= 0) return "";
        try
        {
            string[] s = _servicesOfPid(pid);
            if (s != null && s.Length > 0) return " hosting [" + string.Join(", ", s) + "]";
            return "";
        }
        catch (Exception e) { return " (hosted services unreadable: " + e.GetType().Name + ")"; }
    }
    static string DenySuppressedLine(string who, int n)
    {
        return "DENY " + who + " x" + n + " suppressed - repeats within " + DenyWindowSeconds + " s of the last DENY line for this caller";
    }
    // A window nobody follows (a burst, then silence) would never be counted by DenyLog alone;
    // RunListen calls this periodically so the count is written anyway.
    static void DenyFlush(DateTime now)
    {
        List<string> lines = new List<string>();
        lock (_denyLogged)
        {
            List<string> closed = new List<string>();
            foreach (KeyValuePair<string, DenyWindow> kv in _denyLogged)
                if ((now - kv.Value.Since).TotalSeconds >= DenyWindowSeconds) closed.Add(kv.Key);
            foreach (string who in closed)
            {
                DenyWindow w = _denyLogged[who];
                if (w.Suppressed > 0) lines.Add(DenySuppressedLine(who, w.Suppressed));   // GUARD:deny-count
                _denyLogged.Remove(who);
            }
        }
        foreach (string l in lines) Log(l);
    }

    // AN INBOUND CONNECTION IS NEVER CLOSED SILENTLY, AND NEVER WITH A TRANSIENT (see the file
    // header). Where the relay cannot serve a request it has read, the client gets a HARD, FINAL
    // answer - 403 Forbidden, Connection: close, X-Qubes-Relay: <reason> so any capture says why -
    // and the log names the reason and the peer. A bare close is what Windows Update classifies as a
    // NETWORK transient (80072EFE / WinHTTP 12030) and then waits on; a 5xx is what it retries.
    static string Refused403(string reason)
    {
        return "HTTP/1.1 403 Forbidden\r\nX-Qubes-Relay: " + reason + "\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
    }
    static async Task<bool> TrySend(Stream s, string response)
    {
        try
        {
            byte[] b = Encoding.ASCII.GetBytes(response);
            await s.WriteAsync(b, 0, b.Length);
            await s.FlushAsync();
            return true;
        }
        catch { return false; }
    }

    // WinHTTP reuses a proxy connection whose response said keep-alive - or said nothing, since
    // HTTP/1.1 is persistent by default. The plain path serves ONE request per inbound connection
    // and disposes the socket (HandlePlainHttp), so a reused connection meets a RESET on its next
    // request, with no response and no log line here. Say what is true in the header block handed to
    // the client: Connection: close. The upstream request and the body are untouched.
    static readonly Encoding Latin1 = Encoding.GetEncoding("iso-8859-1");   // byte-transparent, unlike ASCII
    static byte[] ForceConnectionClose(byte[] resp)
    {
        int headerEnd = -1;
        for (int i = 3; i < resp.Length; i++)
            if (resp[i - 3] == 13 && resp[i - 2] == 10 && resp[i - 1] == 13 && resp[i] == 10) { headerEnd = i + 1; break; }
        if (headerEnd <= 0) return resp;   // no header block: nothing to say it in
        string[] lines = Latin1.GetString(resp, 0, headerEnd).Split(new string[] { "\r\n" }, StringSplitOptions.None);
        StringBuilder sb = new StringBuilder();
        bool said = false;
        for (int i = 0; i < lines.Length; i++)
        {
            string l = lines[i];
            if (l.Length == 0) break;   // the blank line: end of the header block
            if (i > 0 && l.StartsWith("Connection:", StringComparison.OrdinalIgnoreCase))
            {
                if (!said) { sb.Append("Connection: close\r\n"); said = true; }
                continue;
            }
            sb.Append(l).Append("\r\n");
        }
        if (!said) sb.Append("Connection: close\r\n");
        sb.Append("\r\n");
        byte[] hdr = Latin1.GetBytes(sb.ToString());
        byte[] o = new byte[hdr.Length + resp.Length - headerEnd];
        Buffer.BlockCopy(hdr, 0, o, 0, hdr.Length);
        Buffer.BlockCopy(resp, headerEnd, o, hdr.Length, resp.Length - headerEnd);
        return o;
    }

    static bool PeerIsUpdate(int pid, out string why)
    {
        why = "pid " + pid;
        if (pid <= 0) { why = "unknown pid"; return false; }
        try
        {
            Process p = Process.GetProcessById(pid);
            why = p.ProcessName + " (pid " + pid + ")";
            if (pid == Process.GetCurrentProcess().Id) return true;
            // svchost hosts many services, and the socket cannot say which one - so ask the SCM
            // which PIDs host the update services and compare. Cached: this runs per connection.
            string svcName = ServiceHostedBy(pid);
            if (svcName != null) { why = p.ProcessName + " hosting " + svcName + " (pid " + pid + ")"; return true; }
            // IDENTITY, NOT NAME (ADR-updater §18 point 2). A NAME is any process with that name: measured
            // 2026-11-18 on win11de26-t78 with the relay as shipped, a curl copied to C:\ProgramData\run26\dism.exe
            // was served, and so was the signed-in user's own powershell. That exposure lasted one pass while the
            // proxy existed only during a pass; with the proxy kept up on a template it would be permanent.
            bool named = false;
            foreach (string img in UpdateImages)
                if (string.Equals(p.ProcessName, img, StringComparison.OrdinalIgnoreCase)) { named = true; break; }
            bool ps = string.Equals(p.ProcessName, "powershell", StringComparison.OrdinalIgnoreCase);
            if (!named && !ps) return false;
            // Every update process runs as LocalSystem; a user's process, elevated or not, never does.
            if (!ProcessTokenIsSystem(pid)) { why += " - not LocalSystem"; return false; }
            if (named)
            {
                // ...and from where only an administrator can put an executable.
                string path = ProcessImagePath(pid);
                if (UnderTrustedRoot(path)) return true;
                why += " - image " + (path ?? "(unreadable)") + " is outside the Windows and Defender folders";
                return false;
            }
            // powershell: only the update pass itself, which registers its pid and start time before it uses
            // the relay. Any other LocalSystem powershell is not part of the update.
            if (IsRegisteredUpdater(pid, p.StartTime)) return true;
            why += " - not a registered update pass";
            return false;
        }
        catch (Exception e) { why = "pid " + pid + " (" + e.GetType().Name + ")"; }
        return false;
    }

    // The peer's identity for PeerIsUpdate: its token's user, its image path, and the pass's registration. Each answers
    // false on anything it cannot read - an unreadable identity is not an update process.
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern IntPtr OpenProcess(uint access, bool inherit, int pid);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool CloseHandle(IntPtr h);
    [DllImport("advapi32.dll", SetLastError = true)]
    static extern bool OpenProcessToken(IntPtr process, uint access, out IntPtr token);
    [DllImport("advapi32.dll", SetLastError = true)]
    static extern bool GetTokenInformation(IntPtr token, int cls, IntPtr buf, int len, out int needed);
    [DllImport("advapi32.dll", SetLastError = true)]
    static extern bool IsWellKnownSid(IntPtr sid, int type);
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool QueryFullProcessImageNameW(IntPtr process, int flags, StringBuilder name, ref int size);
    const uint ProcessQueryLimited = 0x1000;   // PROCESS_QUERY_LIMITED_INFORMATION: also granted on protected processes

    static bool ProcessTokenIsSystem(int pid)
    {
        IntPtr h = OpenProcess(ProcessQueryLimited, false, pid);
        if (h == IntPtr.Zero) return false;
        IntPtr tok = IntPtr.Zero, buf = IntPtr.Zero;
        try
        {
            if (!OpenProcessToken(h, 0x0008 /*TOKEN_QUERY*/, out tok)) return false;
            int needed;
            GetTokenInformation(tok, 1 /*TokenUser*/, IntPtr.Zero, 0, out needed);
            if (needed <= 0) return false;
            buf = Marshal.AllocHGlobal(needed);
            if (!GetTokenInformation(tok, 1, buf, needed, out needed)) return false;
            return IsWellKnownSid(Marshal.ReadIntPtr(buf), 22 /*WinLocalSystemSid*/);   // TOKEN_USER.User.Sid
        }
        finally
        {
            if (buf != IntPtr.Zero) Marshal.FreeHGlobal(buf);
            if (tok != IntPtr.Zero) CloseHandle(tok);
            CloseHandle(h);
        }
    }

    static string ProcessImagePath(int pid)
    {
        IntPtr h = OpenProcess(ProcessQueryLimited, false, pid);
        if (h == IntPtr.Zero) return null;
        try
        {
            StringBuilder sb = new StringBuilder(1024);
            int size = sb.Capacity;
            return QueryFullProcessImageNameW(h, 0, sb, ref size) ? sb.ToString(0, size) : null;
        }
        finally { CloseHandle(h); }
    }

    // Folders a standard user cannot write: the Windows directory (TiWorker in WinSxS, TrustedInstaller in servicing,
    // dism in System32, DismHost under Windows\Temp, which only a LocalSystem process gets past the check above), the
    // program folders, and Defender's platform folder (MpCmdRun, MsMpEng).
    static bool UnderTrustedRoot(string path)
    {
        if (string.IsNullOrEmpty(path)) return false;
        string full;
        try { full = System.IO.Path.GetFullPath(path); } catch { return false; }
        string pd = Environment.GetEnvironmentVariable("ProgramData");
        string[] roots = {
            Environment.GetFolderPath(Environment.SpecialFolder.Windows),
            Environment.GetEnvironmentVariable("ProgramFiles"),
            Environment.GetEnvironmentVariable("ProgramFiles(x86)"),
            string.IsNullOrEmpty(pd) ? null : System.IO.Path.Combine(pd, @"Microsoft\Windows Defender\Platform"),
        };
        foreach (string r in roots)
        {
            if (string.IsNullOrEmpty(r)) continue;
            string root = r.TrimEnd('\\') + "\\";
            if (full.StartsWith(root, StringComparison.OrdinalIgnoreCase)) return true;
        }
        return false;
    }

    // ---- winget, the command line the user runs on a template (ADR-updater section 18 point 3) ----
    //
    // The owner, 2026-11-21: «we want the command line winget to run. can we identify it by binary and path, not by
    // executable name?» and, on which hosts: «yes lets allow any host». So one more identity is served, and only it
    // reaches hosts outside AllowList(): App Installer's winget.exe, run by whoever runs it. Both halves are required for
    // a user, because each alone is forgeable; a LocalSystem token with no package identity needs the PATH half only
    // (dom0's SYSTEM winget, owner 2026-12-16, see PeerIsWinget):
    //   PATH     QueryFullProcessImageNameW (the real image, never an alias) must be exactly
    //            %ProgramFiles%\WindowsApps\Microsoft.DesktopAppInstaller_<version>_<arch>__8wekyb3d8bbwe\winget.exe.
    //            Only the AppX deployment service writes under WindowsApps, and it names a package folder after the
    //            publisher id its signature proves - 8wekyb3d8bbwe is Microsoft's - so the folder vouches for the binary
    //            without pinning a hash every App Installer update would break. A renamed curl cannot get there.
    //   PACKAGE  GetPackageFamilyName on the process must say Microsoft.DesktopAppInstaller_8wekyb3d8bbwe. Windows sets
    //            that, not the process - but Invoke-CommandInDesktopPackage runs ANY program under a package's identity,
    //            which is why the path is required as well.
    // What winget then launches (an installer, msiexec) is a different process and is judged on its own. The section 18
    // point 2 refusal test (renamed curl, Invoke-CommandInDesktopPackage, a user powershell refused; winget served) ran
    // on build 1445 (2026-11-21, win11de-p46) and with the LocalSystem branch on 1843 (2026-12-16, win11dn-tq4).
    const string WingetFamily = "Microsoft.DesktopAppInstaller_8wekyb3d8bbwe";

    // Pure, so it can be argued about without a guest. programFiles is %ProgramFiles%.
    static bool IsWingetImagePath(string path, string programFiles)
    {
        if (string.IsNullOrEmpty(path) || string.IsNullOrEmpty(programFiles)) return false;
        if (path.IndexOf('/') >= 0 || path.IndexOf("..", StringComparison.Ordinal) >= 0) return false;
        string root = programFiles.TrimEnd('\\') + @"\WindowsApps\";
        if (!path.StartsWith(root, StringComparison.OrdinalIgnoreCase)) return false;
        string[] parts = path.Substring(root.Length).Split('\\');
        if (parts.Length != 2 || !string.Equals(parts[1], "winget.exe", StringComparison.OrdinalIgnoreCase)) return false;
        // <name>_<version>_<arch>__<publisher id>: the resource id between arch and publisher is empty for a main package.
        const string head = "Microsoft.DesktopAppInstaller_", tail = "__8wekyb3d8bbwe";
        string f = parts[0];
        if (f.Length <= head.Length + tail.Length) return false;
        if (!f.StartsWith(head, StringComparison.OrdinalIgnoreCase) || !f.EndsWith(tail, StringComparison.OrdinalIgnoreCase)) return false;
        string mid = f.Substring(head.Length, f.Length - head.Length - tail.Length);   // e.g. 1.26.509.0_x64
        int us = mid.IndexOf('_');
        if (us <= 0 || us != mid.LastIndexOf('_')) return false;
        string ver = mid.Substring(0, us), arch = mid.Substring(us + 1);
        foreach (char c in ver) if (!(char.IsDigit(c) || c == '.')) return false;
        return arch == "x64" || arch == "arm64" || arch == "x86" || arch == "neutral";
    }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)]
    static extern int GetPackageFamilyName(IntPtr process, ref uint length, StringBuilder familyName);

    static string ProcessPackageFamily(int pid)
    {
        IntPtr h = OpenProcess(ProcessQueryLimited, false, pid);
        if (h == IntPtr.Zero) return null;
        try
        {
            uint len = 256;
            StringBuilder sb = new StringBuilder((int)len);
            return GetPackageFamilyName(h, ref len, sb) == 0 ? sb.ToString() : null;   // 0 = ERROR_SUCCESS
        }
        catch { return null; }   // an OS without the API: not winget
        finally { CloseHandle(h); }
    }

    static bool PeerIsWinget(int pid, out string why)
    {
        why = "pid " + pid;
        if (pid <= 0) return false;
        string path = ProcessImagePath(pid);
        if (!IsWingetImagePath(path, Environment.GetEnvironmentVariable("ProgramFiles"))) return false;
        string fam = ProcessPackageFamily(pid);
        if (!string.Equals(fam, WingetFamily, StringComparison.OrdinalIgnoreCase))
        {
            // dom0's `qvm-run -u SYSTEM <template> 'winget ...'` (the installer's machine-Path shim) has no identity to
            // give: App Installer is registered per user, never for SYSTEM, and Invoke-CommandInDesktopPackage fails from
            // SYSTEM (measured 2026-12-16). So the genuine image on a LocalSystem token is winget too, as PeerIsUpdate takes
            // an admin-rooted image on LocalSystem. Owner 2026-12-16: «yes, go 1».
            if (fam == null && ProcessTokenIsSystem(pid))
            {
                why = "winget (pid " + pid + ", LocalSystem, no package identity, any host)";
                return true;
            }
            why = "winget (pid " + pid + ") - image " + path + " but package identity " + (fam ?? "(none)");
            return false;
        }
        why = "winget (pid " + pid + ", " + WingetFamily + ", any host)";
        return true;
    }

    // The update pass registers itself here before it uses the relay: REG_MULTI_SZ UpdaterPids under
    // HKLM\SOFTWARE\Qubes\UpdatesProxy, one "<pid>@<start time, UTC ticks>" per running pass. Only an administrator can
    // write the key; the start time defeats pid reuse after a pass that died without removing its entry.
    static bool IsRegisteredUpdater(int pid, DateTime start)
    {
        string want = pid + "@" + start.ToUniversalTime().Ticks;
        foreach (string e in PolicyList("UpdaterPids"))
            if (string.Equals((e ?? "").Trim(), want, StringComparison.Ordinal)) return true;
        return false;
    }

    // QUBESDB, read as the update pass reads it (qubes-windows-update.ps1 Get-QubesDbValue / Get-QubesVmClass): the client
    // DLL in System32, Cdecl, Ansi, a NULL vmname as IntPtr.Zero. The value is heap memory qubesdb-client owns; it is not
    // freed (no qdb_free is called), a few bytes per read, and this relay reads only until it knows its class.
    [DllImport("qubesdb-client.dll", CallingConvention = CallingConvention.Cdecl)]
    static extern IntPtr qdb_open(IntPtr vmname);
    [DllImport("qubesdb-client.dll", CallingConvention = CallingConvention.Cdecl, CharSet = CharSet.Ansi)]
    static extern IntPtr qdb_read(IntPtr h, string path, out uint valueLen);
    [DllImport("qubesdb-client.dll", CallingConvention = CallingConvention.Cdecl)]
    static extern void qdb_close(IntPtr h);

    // One key, or null when qubesdb does not answer or the key is absent.
    static string QdbValue(string path)
    {
        IntPtr h = IntPtr.Zero;
        try
        {
            h = qdb_open(IntPtr.Zero);
            if (h == IntPtr.Zero) return null;
            uint len;
            IntPtr p = qdb_read(h, path, out len);
            if (p == IntPtr.Zero) return null;
            return Marshal.PtrToStringAnsi(p, (int)len);
        }
        catch (Exception) { return null; }
        finally { if (h != IntPtr.Zero) qdb_close(h); }
    }

    // The qube's class, or null while qubesdb cannot answer. /type is the exact class name and the only key that separates a
    // StandaloneVM from an AppVM; /qubes-vm-type collapses both to AppVM, and /qubes-vm-updateable then splits them.
    static string ReadQubesVmClass()
    {
        string t = QdbValue("/type");
        if (!string.IsNullOrEmpty(t)) return t;
        string vt = QdbValue("/qubes-vm-type");
        if (string.IsNullOrEmpty(vt)) return null;
        if (vt == "TemplateVM") return "TemplateVM";
        return QdbValue("/qubes-vm-updateable") == "True" ? "StandaloneVM" : "AppVM";
    }

    // THE ONE LOG DIRECTORY (docs/ADR-logging.md 1), asked of windows-utils' log.c for logName - the same rule, read for
    // the same module, that LogInit applies when it is given no directory, so a path built on this answer is the file
    // LogInit opens. null when no step could be used.
    static string QwtLogDir(string logName)
    {
        StringBuilder d = new StringBuilder(32768), n = new StringBuilder(1024);   // MAX_PATH_LONG, LOG_DIR_NOTE_MAX (log.h)
        return QwtLog.LogGetDirectory(logName, d, (uint)d.Capacity, n, (uint)n.Capacity) == 0 ? d.ToString() : null;
    }

    // The permanent relay's record, written once it listens (ADR-updater 12.4 point 3): Relay = "<pid>@<start time, UTC
    // ticks>" (the shape of UpdaterPids) in HKLM\SOFTWARE\Qubes\UpdatesProxy\RelayThisBoot, a VOLATILE key the kernel
    // discards at shutdown - so the record is this boot's, and an AppVM, booting from its template's root, never finds one.
    // No path is recorded: the pass derives the log from the common log directory and the start date. The Relay and
    // RelayLog values earlier builds wrote in the parent key are removed. Only an administrator can write the key.
    static bool WritePermanentRecord()
    {
        try
        {
            Process me = Process.GetCurrentProcess();
            string rec = me.Id + "@" + me.StartTime.ToUniversalTime().Ticks;
            using (Microsoft.Win32.RegistryKey parent = Microsoft.Win32.Registry.LocalMachine.CreateSubKey(@"SOFTWARE\Qubes\UpdatesProxy"))
            {
                using (Microsoft.Win32.RegistryKey k = parent.CreateSubKey("RelayThisBoot",
                           Microsoft.Win32.RegistryKeyPermissionCheck.ReadWriteSubTree, Microsoft.Win32.RegistryOptions.Volatile))
                    k.SetValue("Relay", rec, Microsoft.Win32.RegistryValueKind.String);
                try { parent.DeleteValue("Relay", false); parent.DeleteValue("RelayLog", false); }
                catch (Exception e) { Log('W', "the parent key's Relay/RelayLog from an earlier build were not removed (" + e.Message + ") - no reader uses them"); }
            }
            Log("permanent relay recorded: Relay=" + rec + " in RelayThisBoot (volatile)");
            return true;
        }
        catch (Exception e)
        {
            Log('E', "permanent relay NOT recorded (" + e.Message + ") - no pass could identify it, so it does not serve; exiting");
            return false;
        }
    }

    // SCM directly, not WMI and not System.ServiceProcess: this file is compiled on the guest by
    // the in-box csc with no references, and it must stay that way.
    [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern IntPtr OpenSCManagerW(string machine, string database, uint access);
    [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern IntPtr OpenServiceW(IntPtr scm, string service, uint access);
    [DllImport("advapi32.dll", SetLastError = true)]
    static extern bool QueryServiceStatusEx(IntPtr svc, int level, IntPtr buf, int bufSize, out int needed);
    [DllImport("advapi32.dll", SetLastError = true)]
    static extern bool CloseServiceHandle(IntPtr h);

    // The SCM half: the host PID of every named service as the SCM reports it RIGHT NOW. A service
    // that is not running has no process, so it is simply absent from the result.
    static Dictionary<int, string> ScmServicePids(string[] services)
    {
        Dictionary<int, string> fresh = new Dictionary<int, string>();
        IntPtr scm = OpenSCManagerW(null, null, 0x0004 /*SC_MANAGER_ENUMERATE_SERVICE*/);
        if (scm == IntPtr.Zero) return fresh;
        try
        {
            foreach (string svc in services)
            {
                IntPtr h = OpenServiceW(scm, svc, 0x0004 /*SERVICE_QUERY_STATUS*/);
                if (h == IntPtr.Zero) continue;
                int needed = 0;
                int size = 64;   // SERVICE_STATUS_PROCESS
                IntPtr buf = Marshal.AllocHGlobal(size);
                try
                {
                    if (QueryServiceStatusEx(h, 0 /*SC_STATUS_PROCESS_INFO*/, buf, size, out needed))
                    {
                        int servicePid = Marshal.ReadInt32(buf, 28);   // dwProcessId
                        if (servicePid > 0) fresh[servicePid] = svc;
                    }
                }
                finally { Marshal.FreeHGlobal(buf); CloseServiceHandle(h); }
            }
        }
        finally { CloseServiceHandle(scm); }
        return fresh;
    }

    // EVERY running Win32 service hosted by one pid (for HostedSuffix - naming a denied svchost).
    // One SCM round, only when a DENY line is written. ENUM_SERVICE_STATUS_PROCESSW is two pointers
    // (name, display name) followed by SERVICE_STATUS_PROCESS (9 DWORDs, dwProcessId the 8th), the
    // whole entry pointer-aligned - laid out by hand because this file has no marshalling helpers
    // and may run as a 32-bit process.
    [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool EnumServicesStatusExW(IntPtr scm, int infoLevel, uint serviceType, uint serviceState,
                                             IntPtr buf, int bufSize, out int bytesNeeded, out int servicesReturned,
                                             ref int resumeHandle, string groupName);
    static string[] ScmServicesOfPid(int pid)
    {
        List<string> names = new List<string>();
        IntPtr scm = OpenSCManagerW(null, null, 0x0004 /*SC_MANAGER_ENUMERATE_SERVICE*/);
        if (scm == IntPtr.Zero) return names.ToArray();
        IntPtr buf = IntPtr.Zero;
        try
        {
            int needed = 0, returned = 0, resume = 0;
            EnumServicesStatusExW(scm, 0 /*SC_ENUM_PROCESS_INFO*/, 0x30 /*SERVICE_WIN32*/, 1 /*SERVICE_ACTIVE*/,
                                  IntPtr.Zero, 0, out needed, out returned, ref resume, null);
            if (needed <= 0) return names.ToArray();
            buf = Marshal.AllocHGlobal(needed);
            resume = 0;
            if (!EnumServicesStatusExW(scm, 0, 0x30, 1, buf, needed, out needed, out returned, ref resume, null))
                return names.ToArray();
            int entry = 2 * IntPtr.Size + 36;
            entry = (entry + IntPtr.Size - 1) / IntPtr.Size * IntPtr.Size;
            for (int i = 0; i < returned; i++)
            {
                IntPtr e = new IntPtr(buf.ToInt64() + (long)i * entry);
                int servicePid = Marshal.ReadInt32(e, 2 * IntPtr.Size + 28);   // dwProcessId
                if (servicePid != pid) continue;
                IntPtr namePtr = Marshal.ReadIntPtr(e, 0);
                string n = namePtr == IntPtr.Zero ? null : Marshal.PtrToStringUni(namePtr);
                if (!string.IsNullOrEmpty(n)) names.Add(n);
            }
        }
        finally
        {
            if (buf != IntPtr.Zero) Marshal.FreeHGlobal(buf);
            CloseServiceHandle(scm);
        }
        names.Sort(StringComparer.OrdinalIgnoreCase);
        return names.ToArray();
    }

    // The POLICY half - what the cache may answer - kept apart from the SCM so the offline suite
    // (tools/tests/relay-svcmap-test.ps1) can drive it with a scripted enumerator and the selftest
    // (U6) can replay the field failure without a service control manager.
    //
    // A HIT is served from the map while the map is younger than TtlSeconds. A MISS is NEVER served
    // from the map: a miss cannot tell "not an update service" from "the map predates the service's
    // start", and the second is the NORMAL case at the start of a pass. Measured 2026-09-16 on
    // win11-gwt (cold boot, scan at ~30 s uptime - GWeck's #146/#153 reproduced): the map was built
    // at 13:27:58 for the agent's OWN CTL fetches (PowerShell, not a service) while wuauserv was
    // Stopped; the scan then started wuauserv as pid 8908, it dialled at 13:28:01.8 - 3.7 s into the
    // 5 s TTL - and was DENIED on that stale map. Windows Update saw the RST as an unreachable proxy
    // (0x80072EFE), the pass ended count=0, and dom0 was told nothing. Same boot recipe, allowlist
    // off: 4 updates, 2 of 2, interleaved with 2 of 2 denials with it on. So a miss re-enumerates
    // and only then decides; the cost is one SCM round per non-service caller, which a denied
    // caller was going to cost anyway. A stale HIT is still re-checked after the TTL, so a stopped
    // service's reused PID is not admitted for ever.
    internal sealed class ServicePidMap
    {
        readonly Func<string[]> _services;
        readonly Func<string[], Dictionary<int, string>> _enumerate;
        readonly object _lock = new object();
        Dictionary<int, string> _map = new Dictionary<int, string>();
        DateTime _at = DateTime.MinValue;
        public int TtlSeconds = 5;
        public int Enumerations;   // how often the SCM was asked: the suite pins the cost, not only the answer

        public ServicePidMap(Func<string[]> services, Func<string[], Dictionary<int, string>> enumerate)
        {
            _services = services;
            _enumerate = enumerate;
        }

        public string HostedBy(int pid, DateTime nowUtc)
        {
            lock (_lock)
            {
                string name;
                bool fresh = (nowUtc - _at).TotalSeconds <= TtlSeconds;
                if (fresh && _map.TryGetValue(pid, out name)) return name;   // GUARD:svcmap-miss
                Dictionary<int, string> m = _enumerate(_services());
                _map = m ?? new Dictionary<int, string>();
                _at = nowUtc;
                Enumerations++;
                return _map.TryGetValue(pid, out name) ? name : null;
            }
        }
    }

    static readonly ServicePidMap _svcMap = new ServicePidMap(delegate { return UpdateServices; }, ScmServicePids);

    static string ServiceHostedBy(int pid)
    {
        return _svcMap.HostedBy(pid, DateTime.UtcNow);
    }

    // ---- parent watchdog: a relay a caller started for its own use does not outlive that caller ----
    // The template's permanent relay (--permanent) has no parent and never arms this. A caller that starts a relay for
    // itself (a probe, --parent-pid <its pid>) gets one that EXITS when that process is gone - no draining, no grace. This
    // was the update pass's relay until the relay became permanent (ADR-updater 12.4 point 3); measured 2026-09-17, a
    // pass the Task Scheduler ended hard left its relay serving for hours. A pid can be recycled inside the check
    // interval, so the parent's start time is captured at arming and a different start time under the same pid counts as
    // gone. Without the argument nothing changes.
    const int ParentCheckMs = 5000;
    internal sealed class ParentWatch
    {
        readonly int _pid;
        readonly DateTime? _start;
        public ParentWatch(int pid)
        {
            _pid = pid;
            try { _start = Process.GetProcessById(pid).StartTime; } catch { _start = null; }
        }
        public bool StartTimeKnown { get { return _start.HasValue; } }
        // true = the same process still exists; false = gone (no such pid, exited, or recycled).
        // A check that cannot be made (unexpected exception) is NOT "gone": it is reported and the
        // parent is presumed alive, so a lookup fault can never take a live pass's proxy away.
        public bool Alive(out string why)
        {
            why = "alive";
            try
            {
                Process p = Process.GetProcessById(_pid);
                if (p.HasExited) { why = "exited"; return false; }
                if (_start.HasValue)
                {
                    DateTime now;
                    try { now = p.StartTime; }
                    catch (Exception e) { why = "alive (start time unreadable now: " + e.GetType().Name + ")"; return true; }
                    if (now != _start.Value) { why = "pid recycled (start " + _start.Value.ToString("HH:mm:ss.fff") + " -> " + now.ToString("HH:mm:ss.fff") + ")"; return false; }
                }
                return true;
            }
            catch (ArgumentException) { why = "no such process"; return false; }
            catch (InvalidOperationException) { why = "exited"; return false; }
            catch (Exception e) { why = "check failed (" + e.GetType().Name + ": " + e.Message + ") - presumed alive"; return true; }
        }
    }
    static void StartParentWatchdog(int pid, int intervalMs, Action onGone)
    {
        ParentWatch w = new ParentWatch(pid);
        Log("parent watchdog armed: pid " + pid + (w.StartTimeKnown ? "" : " (start time unreadable: existence only)")
                     + ", checked every " + intervalMs + " ms");
        Thread t = new Thread(delegate()
        {
            while (true)
            {
                Thread.Sleep(intervalMs);
                string why;
                if (!w.Alive(out why)) { Log('W', "parent pid " + pid + " is gone (" + why + ") - exiting so the proxy goes down"); onGone(); return; }   // GUARD:parent-gone
            }
        });
        t.IsBackground = true;
        t.Name = "parent-watchdog";
        t.Start();
    }

    // ---- listener side (long-running service) --------------------------------------------
    static int RunListen(string[] args)
    {
        int port = 8082;
        string target = Environment.GetEnvironmentVariable("QUBES_UPDATES_TARGET");
        if (string.IsNullOrEmpty(target)) target = "@default";
        // Field 3 of the qrexec pipe-string (see OpenChannel) is the LOCAL Windows account the
        // --relay connect-back handler is launched as on THIS guest, NOT the Linux target user
        // (that is resolved by dom0 policy on the netvm). The --relay handler is stdio-only - its
        // stdin/stdout ARE the vchan (see file header) - so it needs no interactive desktop and no
        // user identity at all. Default it to "SYSTEM": qrexec-agent maps "SYSTEM"/"root" to a NULL
        // userName, so qrexec-wrapper runs it under the agent's own (SYSTEM) token with no LogonUser.
        // The old default "user" assumed the guest's local account is literally named "user"; on
        // GWeck's field guest (2026-09-10) whose real account differs (qvm-prefs default_user),
        // exec.c's CreatePipedProcessAsUser compared the requested "user" against the real logged-on
        // name, mismatched, and called LogonUser("user",".","userpass") which FAILED (no such
        // account) - so the handler never launched, OpenChannel timed out ("relay never connected
        // back"), no qubes.UpdatesProxy channel ever opened, and Windows Update reported "no network
        // / can't find the proxy" (plus the many AUTHENTICATION FAILURES in the qrexec-wrapper log).
        // SYSTEM sidesteps the account-name dependency entirely. --user still overrides if ever set.
        string user = "SYSTEM";
        // THE ONE LOG DIRECTORY (docs/ADR-logging.md, Decision 2026-11-01). --log is the directory the handlers write their
        // per-day log into (RunRelay), and this relay's own when --log-file is not given; absent, it is the directory every
        // log of ours goes to. It was C:\Users\Public here and the updater's WorkDir from the updater - two places
        // collected with nothing else. --log-file is the file the updater NAMED for this relay and reads back
        // (Get-RelayGiveUps): this relay writes it for its whole life, so writer and reader cannot disagree on a date.
        string logDir = null;
        string logFile = null;
        int parentPid = 0;   // 0 = not given: no watchdog, the pre-2026-09-17 behaviour (tests, other callers)
        for (int i = 1; i < args.Length; i++)
        {
            if (args[i] == "--target" && i + 1 < args.Length) target = args[++i];
            else if (args[i] == "--user" && i + 1 < args.Length) user = args[++i];
            else if (args[i] == "--log" && i + 1 < args.Length) logDir = args[++i];
            else if (args[i] == "--log-file" && i + 1 < args.Length) logFile = args[++i];
            else if (args[i] == "--parent-pid" && i + 1 < args.Length) { if (!int.TryParse(args[++i], out parentPid)) parentPid = 0; }
            else if (args[i] == "--permanent") _permanent = true;
            // A BARE INTEGER IS THE PORT ONLY IN THE FIRST POSITIONAL SLOT, AND ANYTHING ELSE IS A
            // REFUSAL. The old catch-all was `if (int.TryParse(args[i], out p)) port = p;` for ANY
            // unmatched token, which turned every unknown flag into a silent port change: the flag
            // itself failed to parse and was dropped, then its VALUE parsed and became the port.
            // MEASURED 2026-10-19, release 4.3.37 acceptance, feature test template-update on
            // win11de-tup, from the relay's own log:
            //     05:22:08.815 listen 127.0.0.1:3312 target=@default user=SYSTEM self=...
            // 3312 was the updater pass's PID. The deploy had kept a September exe (QWTRELAYBUSY -
            // something was still holding 8082, so the compile was skipped), and that binary
            // predates --parent-pid, so `--parent-pid 3312` bound the relay to 3312 and never to
            // 8082. WinHTTP pointed at 8082, nothing served it, and every update pass on that
            // template had been failing that way since September while the deploy reported ok.
            // This cannot fix a binary already on a guest - that is what the deploy's refusal is
            // for - but it stops the NEXT flag doing the same thing, and it makes the failure loud
            // instead of a working-looking relay on a port nobody asked for.
            else if (i == 1 && int.TryParse(args[i], out port)) { /* --listen <port> */ }
            else
            {
                Console.Error.WriteLine("qubes-updates-relay: unrecognised argument '" + args[i] +
                    "' - refusing rather than guessing (an unknown flag's value must never become the listen port)");
                return 2;
            }
        }
        if (_permanent && parentPid > 0)
        {
            Console.Error.WriteLine("qubes-updates-relay: --permanent and --parent-pid together - the permanent relay belongs to no process (ADR-updater 12.4 point 3); refusing");
            return 2;
        }
        string self = Process.GetCurrentProcess().MainModule.FileName;
        // The permanent relay opens its log through LogInit on the one log directory: <dir>\qubes-updates-relay-<yyyyMMdd>.log
        // (winutils log.c), the path the pass derives itself (ADR-updater 12.4 point 3). LogInit, NOT LogStart on that
        // same path: only LogInit writes the QWTBIRTH line, and the log sweep reads a module file without one as a module
        // whose silence cannot be judged - measured on quick-upgrade win11de-up 2026-11-27, SWEEP-GATE-RESULT INCONCLUSIVE
        // nobirth=qubes-updates-relay-20261127.log.
        string permDir = null;
        if (_permanent && string.IsNullOrEmpty(logFile))
        {
            // LogInit with NO directory: it resolves the rule itself and, on a fall-through, writes the line naming the
            // failed step first - given permDir it would take that as configured and say nothing. permDir is the same
            // rule's answer, and names the handlers' directory below.
            permDir = QwtLogDir("qubes-updates-relay");
            QwtLog.LogInit(null, "qubes-updates-relay");
        }
        // Otherwise the library opens this relay's log: --log-file as given, else qubes-updates-relay-<yyyyMMdd>.log in
        // --log, else in the library's own directory (the registry LogDir).
        else if (!string.IsNullOrEmpty(logFile)) QwtLog.LogStart(logFile);
        else if (!string.IsNullOrEmpty(logDir)) QwtLog.LogInit(logDir, "qubes-updates-relay");
        else QwtLog.LogInitDefault("qubes-updates-relay");
        // The handlers write into --log, else into the directory of --log-file, else the permanent relay's directory, else
        // (none of them) into the library's own.
        _handlerLogDir = !string.IsNullOrEmpty(logDir) ? logDir : (!string.IsNullOrEmpty(logFile) ? Path.GetDirectoryName(logFile) : permDir);
        // THE CLASS GATE (ADR-updater 12.4 point 4, §18 point 7; owner 2026-11-26: «preventing relay from starting anywhere
        // but templateVM is mandatory»). Every start path passes here - the boot task, a caller's --parent-pid, a hand start -
        // so no starter's own check is relied on. A class qubesdb cannot answer yet (the daemon syncs from dom0 at boot) is
        // waited out without listening; any class but TemplateVM exits before a socket exists.
        string vmClass = ReadQubesVmClass();
        if (vmClass == null)
        {
            Stopwatch waited = Stopwatch.StartNew();
            Log("qubesdb does not answer yet - not listening until it names this qube's class (the relay runs only on a TemplateVM)");
            while ((vmClass = ReadQubesVmClass()) == null) Thread.Sleep(2000);
            Log("qubesdb answered after " + waited.ElapsedMilliseconds + " ms: class " + vmClass);
        }
        if (vmClass != "TemplateVM")
        {
            Log("class " + vmClass + " is not a TemplateVM - the relay runs only on a template (ADR-updater 12.4 point 4); exiting without listening");
            return 0;
        }
        if (_permanent) Interlocked.Exchange(ref _lastDemandTicks, 0);
        Log("listen 127.0.0.1:" + port + " target=" + target + " user=" + user + " self=" + self
                     + (_permanent ? " parent=permanent (the template's relay, started by its task)"
                                   : parentPid > 0 ? " parent=" + parentPid : " parent=none (no watchdog)"));

        TcpListener listener = new TcpListener(IPAddress.Loopback, port);
        listener.Start();
        // The pass identifies the permanent relay by this record and nothing else: pid and start time read back from the port's
        // owner (ADR-updater 12.4 point 3). A relay the pass cannot identify is refused, so a record that cannot be written ends it.
        if (_permanent && !WritePermanentRecord()) return 5;
        if (parentPid > 0)
            StartParentWatchdog(parentPid, ParentCheckMs, delegate { Environment.Exit(3); });

        // Start warming channels immediately, so the first request does not pay setup either.
        Task filler = Task.Run(delegate { return PoolFiller(self, target, user); });
        GC.KeepAlive(filler);
        // A DENY burst that nothing follows is counted by this flush (DenyFlush), not by the next caller.
        _denyFlushTimer = new Timer(delegate { DenyFlush(DateTime.UtcNow); }, null, 10000, 10000);
        while (true)
        {
            TcpClient inbound = listener.AcceptTcpClient();
            // The peer, for every CLOSE line this connection may produce: the process (when the
            // allowlist identified it) or at least the port.
            int peerPort = 0;
            try { peerPort = ((IPEndPoint)inbound.Client.RemoteEndPoint).Port; } catch { peerPort = 0; }
            string peer = "port " + peerPort;
            bool anyHost = false;   // true only for the winget identity (PeerIsWinget); every other peer keeps AllowList()
            if (!"off".Equals(Environment.GetEnvironmentVariable("QUBES_UPDATES_PEER_ALLOWLIST"),
                              StringComparison.OrdinalIgnoreCase))
            {
                int peerPid = PidForLocalPort(peerPort);
                string who;
                bool allowed = PeerIsUpdate(peerPid, out who);
                if (!allowed)
                {
                    // Asked only after the update gate said no, so no update process changes path.
                    string wwho;
                    if (PeerIsWinget(peerPid, out wwho)) { allowed = true; anyHost = true; who = wwho; }
                    else if (wwho.StartsWith("winget", StringComparison.Ordinal)) who = wwho;   // names the half that failed
                }
                peer = who;
                if (!allowed)
                {
                    // Say WHICH kind of denial this is. A lookup that never completed is an
                    // infrastructure failure denying a possibly-legitimate caller, not a policy
                    // decision about a known process, and it must not read like one in the log.
                    if (peerPid == PidLookupFailed) who = "pid-lookup-failed(port " + peerPort + ")";
                    // LOOK UNREACHABLE, NOT BROKEN. A denied caller must see what it would see on
                    // a guest with no network at all - a connection that does not come up - and
                    // NOT a proxy that accepts and then breaks mid-protocol. So: abort with RST
                    // (SO_LINGER 0) rather than a graceful close, and do it before reading a byte.
                    // The client gets a connection reset at connect time, backs off the way it
                    // does when a proxy is unreachable, and Windows reports no internet - the
                    // correct state for an offline qube - instead of retrying against something
                    // that half-answers. It also fails FAST: never a hang waiting for a timeout.
                    try { inbound.Client.LingerState = new LingerOption(true, 0); } catch { }
                    try { inbound.Close(); } catch { }
                    DenyLog(who, peerPid, DateTime.UtcNow);
                    continue;
                }
            }
            TcpClient captured = inbound;
            string capturedPeer = peer;
            bool capturedAnyHost = anyHost;
            Task.Run(delegate { HandleInbound(captured, capturedPeer, self, target, user, capturedAnyHost).Wait(); });
        }
    }

    static async Task HandleInbound(TcpClient inbound, string peer, string self, string target, string user, bool anyHost)
    {
        NetworkStream a = inbound.GetStream();

        // READ-FIRST: buffer the client's initial request before spending a qrexec spawn.
        // DO's speculative connections close without sending anything - drop them for free.
        // ONLY a connection that sent NOTHING is closed here, and even that is logged (one line,
        // reason and peer): a request that arrived is served or answered, never dropped.
        byte[] head = new byte[65536];
        int hlen = 0;
        string readErr = null;
        try
        {
            a.ReadTimeout = 10000;
            hlen = await a.ReadAsync(head, 0, head.Length);
        }
        catch (Exception e) { hlen = 0; readErr = e.GetType().Name; }
        if (hlen <= 0)
        {
            Log("CLOSE reason=" + (readErr == null ? "read-first-empty" : "read-error:" + readErr) + " peer=" + peer);   // GUARD:close-readfirst
            inbound.Close();
            return;
        }

        // Enforce the allowlist BEFORE spending a channel or a gate slot: a denied request must
        // cost nothing but a 403 and a log line.
        {
            string headPeek = Encoding.ASCII.GetString(head, 0, Math.Min(hlen, 512));
            int e0 = headPeek.IndexOf('\n');
            string line0 = (e0 > 0 ? headPeek.Substring(0, e0) : headPeek).Trim();
            string dest = TargetOf(line0);
            if (!anyHost && !Allowed(dest))
            {
                try
                {
                    byte[] deny = Encoding.ASCII.GetBytes(
                        "HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
                    await a.WriteAsync(deny, 0, deny.Length);
                }
                catch { }
                Log("DENY host=" + (dest.Length > 0 ? dest : "(unparsed)") + " req=[" + line0 + "]");
                inbound.Close();
                return;
            }
        }

        // PLAIN HTTP GETS VERIFIED AND RETRIED; CONNECT IS LEFT ALONE.
        //
        // Measured 2026-08-14 with both ends instrumented: this qube hands the FULL body to the
        // transport every time (30/30 sends of 80321/80454 bytes, verified by a byte-counting shim
        // in the proxy qube) while the Windows guest receives a short body on about a THIRD of
        // them - 20/30 full, the rest anywhere from 20883 to 77135. Every send ends in a clean EOF,
        // so nothing here or in tinyproxy truncates it; the bytes are lost inside the qrexec/vchan
        // hop. It survives with our relay removed entirely (guest/proxy-probe.cs), so it is not the
        // pool, the drain or the teardown.
        //
        // Why it matters far more than a third of a file: this is how Windows refreshes its
        // certificate trust list on a FRESH image. A short authrootstl.cab means TLS validation of
        // the update endpoints fails, the WU searcher dies with 0x80072F8F, and the whole update
        // feature is dead before the agent logs a line. Once ONE complete CTL lands, Windows caches
        // it and the failure vanishes - which is exactly why the same build worked at 09:53 and
        // failed all afternoon on rebuilt clones. Luck, not configuration.
        //
        // CONNECT is untouched: it carries our .msu downloads, moved 4.8 GB byte-perfect through
        // this same transport, and is opaque to us by construction.
        if (!IsConnect(head, hlen))
        {
            await HandlePlainHttp(inbound, peer, head, hlen, self, target, user);
            return;
        }

        // Past read-first AND the allowlist: this is real, allowed demand - keep the pool warm.
        NoteDemand();
        // Cap concurrency so a burst of real requests cannot fork-bomb the proxy qube.
        await _gate.WaitAsync();
        Stopwatch sw = Stopwatch.StartNew();
        long up = hlen, down = 0, ttfb = -1;
        string token = "-";
        string reqLine = "", connHdr = "(none)", eofSide = "-";
        bool warm = false;
        Func<string> endReasons = null;   // set once the pumps exist; reports WHY each direction stopped
        try
        {
            // Record the request LINE and the time to first byte back: without splitting
            // those out, a slow connection cannot be told apart from a slow START, and the
            // warm pool proved that guessing which one it is wastes hours.
            // Keep-alive evidence: what the CLIENT asked for, and which side ends first.
            // If the client says "close", it never wanted reuse and the keep-alive hypothesis
            // dies. If it asks for keep-alive and the TUNNEL side EOFs first, the close is
            // imposed on it - which is the mechanism under test.
            string headTxt = Encoding.ASCII.GetString(head, 0, Math.Min(hlen, 2048));
            int ci = headTxt.IndexOf("Connection:", StringComparison.OrdinalIgnoreCase);
            if (ci >= 0) {
                int ce = headTxt.IndexOf('\n', ci);
                connHdr = headTxt.Substring(ci, (ce < 0 ? Math.Min(headTxt.Length, ci + 40) : ce) - ci).Trim();
            }
            int nl = Array.IndexOf(head, (byte)'\n', 0, Math.Min(hlen, 200));
            if (nl < 0) nl = Math.Min(hlen, 60);
            reqLine = Encoding.ASCII.GetString(head, 0, Math.Max(0, Math.Min(nl, 120))).Trim();

            // A sanctioned request is SERVED: warm channel if there is one, a fresh one otherwise.
            Ready ch = TakeWarm();
            if (ch != null) { warm = true; }
            else { ch = await OpenChannel(self, target, user); }
            if (ch == null)
            {
                // The relay itself cannot reach the proxy (spawn / connect-back failed): a hard,
                // final, logged refusal - never a bare close (see the file header).
                await TrySend(a, Refused403("no-channel")); Log('E', "CLOSE reason=no-channel peer=" + peer + " - 403 to client req=[" + reqLine + "]");   // GUARD:close-nochannel
                inbound.Close();
                return;
            }
            token = ch.Token;
            TcpClient relay = ch.Relay;
            NetworkStream rs = ch.Stream;

            using (inbound)
            using (relay)
            {
                // Replay the buffered request head into the tunnel first, then pump both ways.
                await rs.WriteAsync(head, 0, hlen); await rs.FlushAsync();
                a.ReadTimeout = Timeout.Infinite;
                string upEnd = "-", downEnd = "-";
                Task t1 = Pump(a, rs, delegate(int n) { up += n; }, delegate(string w) { upEnd = w; });        // WU -> vchan
                Task t2 = Pump(rs, a, delegate(int n) { if (down == 0) ttfb = sw.ElapsedMilliseconds; down += n; }, delegate(string w) { downEnd = w; });
                endReasons = delegate() { return "upEnd=" + upEnd + " downEnd=" + downEnd; };
                Task first = await Task.WhenAny(t1, t2);
                eofSide = (first == t1) ? "client" : "tunnel";
                // HALF-CLOSE DRAIN. This was 3000 ms here and another 3000 ms in the handler, so
                // EVERY connection lived ~6 s after its data had arrived - measured: down=14524
                // ttfb=70 ms=6090, and down=0 ttfb=-1 ms=6138. A fixed tail is invisible on one
                // huge transfer (our own downloader pays it once for 4.8 GB and still sees
                // 13 MB/s) and crippling for Windows Update, which issues hundreds of small
                // ranged GETs and pays it on every one. The drain only needs to let an
                // already-finished direction flush, not to wait out a timeout.
                await Task.WhenAny(Task.WhenAll(t1, t2), Task.Delay(DrainMs()));
            }
        }
        catch (Exception e) { Log('E', "CONN token=" + token + " error " + ExCode(e)); }
        finally { _gate.Release(); Log("CONN warm=" + (warm ? 1 : 0) + " up=" + up + " down=" + down + " ttfb=" + ttfb + " ms=" + sw.ElapsedMilliseconds + " eof=" + eofSide + " " + (endReasons != null ? endReasons() : "upEnd=- downEnd=-") + " [" + connHdr + "] req=[" + reqLine + "]"); }
    }

    static bool IsConnect(byte[] head, int hlen)
    {
        if (hlen < 7) return false;
        string s = Encoding.ASCII.GetString(head, 0, Math.Min(hlen, 8));
        return s.StartsWith("CONNECT", StringComparison.OrdinalIgnoreCase);
    }

    static int PlainRetries()
    {
        int r;
        if (int.TryParse(Environment.GetEnvironmentVariable("QUBES_UPDATES_RETRIES"), out r) && r >= 0) return r;
        return 4;
    }
    // Only bodies up to this are BUFFERED for verification. Larger ones are not truncated: once the
    // buffer would pass this mark the response SPILLS to the client and the rest is pumped straight
    // through (see ReadResponse). Buffering exists to make a retry possible, and a retry is only
    // possible while nothing has been written to the client yet.
    //
    // It used to `break` here instead, which silently CUT every large response at exactly 16 MB and
    // handed it over as a 200. Measured 2026-08-20 from the updater log - the resume ladder is the
    // fingerprint, at exact 16 MB multiples:
    //     stream ended early at 16 / 32.1 / 48.1 of 75.6 MB
    //     stream ended early at 16.1 / 32.1 / 48.1 / 64.2 / 80.2 of 85.2 MB
    // Fetch-Msu's 14-attempt resume loop was compensating for OUR OWN cap, and its comment blaming
    // "the relay intermittently churns its warm channel" was wrong. A file needs ceil(size/16MB)
    // attempts that way, so anything past ~224 MB could never complete inside the attempt budget -
    // the 776 MB November CU could not have downloaded through here at all.
    const int MaxVerifyBytes = 16 * 1024 * 1024;

    // Read one HTTP response off the tunnel, and say whether it arrived COMPLETE.
    //
    // Completeness is judged per FRAMING, so the answer is honest for all three shapes rather than
    // only for Content-Length (which used to log every chunked reply as complete=False, and that
    // false negative is counted by the updater's give-up regex - a genuine 0-update scan that
    // happened to overlap a chunked response could be read as a relay failure):
    //     Content-Length   -> complete when that many body bytes arrived
    //     chunked          -> complete when the terminating zero-length chunk arrived
    //     close-delimited  -> complete when the peer closed cleanly; EOF *is* the framing
    //
    // SPILL: a response past MaxVerifyBytes is neither truncated nor held in memory. At the mark,
    // everything buffered is written to `client` and the remainder is pumped straight through. From
    // that point the response is COMMITTED (Streamed=true) - the bytes are already on the client's
    // wire, so the caller must neither retry it nor write it a second time.
    class HttpResponse
    {
        public byte[] Bytes;
        public bool HeadersFound;   // did a complete header block arrive at all?
        public bool LengthKnown;    // ...and did it carry a Content-Length?
        public bool Chunked;
        public bool Complete;
        public bool Streamed;       // spilled to the client: committed, unretryable
        public long Expected;
        public long GotBody;
    }

    // Keep the last few bytes seen, so the chunked terminator can still be spotted after a spill
    // has emptied the buffer.
    static void TailPush(byte[] tail, ref int tailLen, byte[] src, int srcLen)
    {
        for (int i = Math.Max(0, srcLen - tail.Length); i < srcLen; i++)
        {
            if (tailLen < tail.Length) { tail[tailLen++] = src[i]; }
            else { Array.Copy(tail, 1, tail, 0, tail.Length - 1); tail[tail.Length - 1] = src[i]; }
        }
    }

    static bool IsChunkTerminator(byte[] b, int len)
    {
        // "0\r\n\r\n"
        if (len < 5) return false;
        return b[len - 5] == (byte)'0' && b[len - 4] == 13 && b[len - 3] == 10
            && b[len - 2] == 13 && b[len - 1] == 10;
    }

    // A response with NO BODY BY DEFINITION is complete as soon as its headers arrive, even though
    // it may advertise a Content-Length describing the body a GET would have returned.
    //   - a reply to HEAD  (Content-Length present, body deliberately absent)
    //   - 204 No Content, 304 Not Modified, and 1xx
    // Getting this wrong is not academic: the honesty gate refused a legitimate
    // `HEAD ...windows-kb5001716...` with 502 after six attempts, logging body=0/858972 - the server
    // was behaving correctly and the relay called it a truncated transfer.
    static bool BodylessResponse(bool requestWasHead, byte[] buf, int headerEnd)
    {
        if (requestWasHead) return true;
        if (headerEnd <= 0 || buf.Length < 12) return false;
        // "HTTP/1.1 204 ..." - the status code starts at offset 9 of the status line
        int code = 0;
        for (int i = 9; i < 12 && i < buf.Length; i++)
        {
            if (buf[i] < (byte)'0' || buf[i] > (byte)'9') return false;
            code = code * 10 + (buf[i] - (byte)'0');
        }
        return code == 204 || code == 304 || (code >= 100 && code < 200);
    }

    static async Task<HttpResponse> ReadResponse(Stream rs, Stream client)
    {
        return await ReadResponse(rs, client, false);
    }

    static async Task<HttpResponse> ReadResponse(Stream rs, Stream client, bool requestWasHead)
    {
        MemoryStream buf = new MemoryStream();
        byte[] tmp = new byte[65536];
        int headerEnd = -1;
        long expected = -1;
        bool chunked = false;
        bool chunkDone = false;
        bool bodyless = false;
        bool spilled = false;
        bool sawEof = false;
        long got = 0;                  // body bytes seen, buffered or streamed
        byte[] tail = new byte[5];
        int tailLen = 0;

        while (true)
        {
            int n = await rs.ReadAsync(tmp, 0, tmp.Length);
            if (n <= 0) { sawEof = true; break; }

            if (spilled)
            {
                await client.WriteAsync(tmp, 0, n);
                got += n;
                TailPush(tail, ref tailLen, tmp, n);
                if (chunked && IsChunkTerminator(tail, tailLen)) { chunkDone = true; break; }
            }
            else
            {
                buf.Write(tmp, 0, n);
                if (headerEnd < 0)
                {
                    byte[] cur = buf.GetBuffer();
                    int len = (int)buf.Length;
                    for (int i = 3; i < len; i++)
                    {
                        if (cur[i - 3] == 13 && cur[i - 2] == 10 && cur[i - 1] == 13 && cur[i] == 10) { headerEnd = i + 1; break; }
                    }
                    if (headerEnd > 0)
                    {
                        string hdrs = Encoding.ASCII.GetString(cur, 0, headerEnd);
                        foreach (string line in hdrs.Split('\n'))
                        {
                            string t = line.Trim();
                            if (t.StartsWith("Content-Length:", StringComparison.OrdinalIgnoreCase))
                            {
                                long v;
                                if (long.TryParse(t.Substring(15).Trim(), out v)) expected = v;
                            }
                            else if (t.StartsWith("Transfer-Encoding:", StringComparison.OrdinalIgnoreCase)
                                     && t.IndexOf("chunked", StringComparison.OrdinalIgnoreCase) >= 0)
                            {
                                chunked = true;
                            }
                        }
                    }
                }
                if (headerEnd > 0)
                {
                    got = buf.Length - headerEnd;
                    if (chunked)
                    {
                        byte[] cur = buf.GetBuffer();
                        if (IsChunkTerminator(cur, (int)buf.Length)) { chunkDone = true; break; }
                    }
                }
            }

            // No-body responses (HEAD reply, 204/304/1xx) are finished at the header block; waiting
            // for `expected` bytes that will never come would stall until EOF and then be judged
            // incomplete.
            if (headerEnd > 0 && BodylessResponse(requestWasHead, buf.GetBuffer(), headerEnd)) { bodyless = true; break; }
            if (headerEnd > 0 && expected >= 0 && got >= expected) break;

            // Spill point: hand over what we have and pump the rest, rather than cutting the body.
            if (!spilled && headerEnd > 0 && buf.Length > MaxVerifyBytes)
            {
                if (client == null) break;   // nowhere to spill: stop rather than grow unbounded
                byte[] all = ForceConnectionClose(buf.ToArray());   // GUARD:conn-close-spill
                await client.WriteAsync(all, 0, all.Length);
                await client.FlushAsync();
                TailPush(tail, ref tailLen, all, all.Length);
                buf.SetLength(0);
                spilled = true;
            }
        }

        HttpResponse r = new HttpResponse();
        r.Bytes = spilled ? new byte[0] : buf.ToArray();
        r.Streamed = spilled;
        r.Expected = expected;
        r.HeadersFound = (headerEnd > 0);
        r.LengthKnown = (headerEnd > 0 && expected >= 0);
        r.Chunked = chunked;
        r.GotBody = got;
        if (bodyless) r.Complete = (headerEnd > 0);     // HEAD / 204 / 304 / 1xx: headers ARE the answer
        else if (r.LengthKnown) r.Complete = (got >= expected);
        else if (chunked) r.Complete = chunkDone;
        else r.Complete = (headerEnd > 0 && sawEof);   // close-delimited: the close is the framing
        return r;
    }

    // Plain-HTTP path: send the request, verify the response is whole, and re-issue on a FRESH
    // channel if the transport lost part of it. Nothing is written to the client until a complete
    // response is in hand, so a short body is never handed to Windows as if it were the file.
    static async Task HandlePlainHttp(TcpClient inbound, string peer, byte[] head, int hlen,
                                      string self, string target, string user)
    {
        NoteDemand();   // allowed plain-HTTP demand (read-first + allowlist already passed in HandleInbound)
        await _gate.WaitAsync();
        Stopwatch sw = Stopwatch.StartNew();
        string reqLine = "";
        int nl0 = Array.IndexOf(head, (byte)'\n', 0, Math.Min(hlen, 200));
        if (nl0 < 0) nl0 = Math.Min(hlen, 60);
        reqLine = Encoding.ASCII.GetString(head, 0, Math.Max(0, Math.Min(nl0, 120))).Trim();
        // A reply to HEAD carries Content-Length but no body; the completeness check must know that
        // or it will judge a perfectly good response truncated and refuse it.
        bool isHead = reqLine.StartsWith("HEAD ", StringComparison.OrdinalIgnoreCase);
        HttpResponse best = null;
        int attempts = 0;
        try
        {
            using (inbound)
            {
                NetworkStream a = inbound.GetStream();
                int maxTries = PlainRetries() + 1;
                // A DEAD WARM CHANNEL IS NOT A FAILED REQUEST. Measured 2026-08-15 during a
                // Windows Update metadata sync: attempts failed at ~400 ms intervals with
                // bytes=0 headers=False, then a later attempt on a fresh channel returned the
                // file intact - the pooled channel had already been closed at the far end, so
                // the write went nowhere and the read saw EOF. Counting those against the retry
                // budget burned all five attempts on dead channels and handed Windows Update an
                // empty metadata file, which is how a scan can report "0 updates available"
                // while the guest is in fact behind. Give dead channels their own bounded
                // allowance and stop drawing from the pool for the rest of this request.
                int deadChannels = 0;
                const int MaxDeadChannels = 8;   // the pool target; cannot outlive the pool
                bool avoidWarm = false;
                bool noChannel = false;   // OpenChannel itself failed: the relay cannot reach the proxy at all
                for (attempts = 1; attempts <= maxTries; )
                {
                    Ready ch = avoidWarm ? null : TakeWarm();
                    bool wasWarm = ch != null;
                    if (ch == null) ch = await OpenChannel(self, target, user);
                    if (ch == null) { noChannel = true; break; }
                    HttpResponse r = null;
                    using (ch.Relay)
                    {
                        try
                        {
                            await ch.Stream.WriteAsync(head, 0, hlen);
                            await ch.Stream.FlushAsync();
                            r = await ReadResponse(ch.Stream, a, isHead);
                        }
                        catch (Exception e) { Log('W', "PLAIN read error " + ExCode(e)); }
                    }
                    // A spilled response is already on the client's wire. It cannot be retried and it
                    // must not be written again - it IS the answer, complete or not, and the log below
                    // says which.
                    if (r != null && r.Streamed) { best = r; break; }
                    if (r != null && (best == null || r.Bytes.Length > best.Bytes.Length)) best = r;
                    // ACCEPT only a response that actually ARRIVED. The first version of this
                    // accepted `!LengthKnown` as "unverifiable, pass it through", which silently
                    // exempted the worst case: an EMPTY response has no headers, so LengthKnown is
                    // false and a zero-byte reply was handed straight to Windows without a retry.
                    // That is exactly how the first cold-cache pass still failed - the trust-list
                    // fetch came back with 0 bytes, tries=1, and the searcher died on 0x80072F8F.
                    // Headers must be present; then either the body is complete, or there was no
                    // Content-Length to check it against (chunked / close-delimited), which stays
                    // pass-through rather than being retried on a guess.
                    // Complete is now framing-aware (Content-Length / chunked terminator / clean EOF),
                    // so this no longer has to exempt "unknown length" wholesale - a truncated chunked
                    // body is caught instead of being waved through as unverifiable.
                    bool usable = r != null && r.HeadersFound && r.Complete;
                    if (usable) break;
                    // Nothing at all came back on a channel we took from the pool: that is the
                    // channel, not the server. Retry on a fresh one without spending an attempt.
                    if (wasWarm && (r == null || (!r.HeadersFound && r.Bytes.Length == 0)) &&
                        deadChannels < MaxDeadChannels)
                    {
                        deadChannels++;
                        avoidWarm = true;
                        Log("PLAIN dead warm channel (" + deadChannels + ") - fresh channel, attempt " + attempts + " not spent");
                        continue;
                    }
                    attempts++;
                    Log('W', "PLAIN incomplete attempt=" + (attempts - 1)
                                 + " bytes=" + (r == null ? -1 : r.Bytes.Length)
                                 + " headers=" + (r != null && r.HeadersFound)
                                 + " got=" + (r == null ? -1 : r.GotBody)
                                 + " expected=" + (r == null ? -1 : r.Expected) + " - retrying on a fresh channel");
                }
                // THE HONESTY GATE. This used to write `best` whenever it held any bytes at all, which
                // contradicted this function's own contract ("nothing is written to the client until a
                // complete response is in hand") and handed Windows a SHORT body under a 200 - the
                // failure mode the retry loop above exists to prevent. A response leaves here only if
                // it is complete; otherwise the client is told plainly that the fetch failed.
                if (best != null && best.Streamed)
                {
                    // Already delivered by the spill path; nothing left to write.
                }
                else if (best != null && best.HeadersFound && best.Complete && best.Bytes.Length > 0)
                {
                    // Say Connection: close in what the client sees - this socket is disposed below.
                    byte[] outb = ForceConnectionClose(best.Bytes);   // GUARD:conn-close
                    await a.WriteAsync(outb, 0, outb.Length);
                    await a.FlushAsync();
                }
                else if (best == null && noChannel)
                {
                    // Nothing came back because no channel could be opened at all: the relay cannot
                    // reach the proxy. Hard, final, logged - never a bare close (see the file header).
                    await TrySend(a, Refused403("no-channel")); Log('E', "CLOSE reason=no-channel peer=" + peer + " - 403 to client req=[" + reqLine + "]");   // GUARD:close-nochannel-plain
                }
                else
                {
                    // 403, not 5xx: a 5xx is what Windows Update RETRIES, and this relay never hands
                    // it a transient (file header). The log text stays 'PLAIN REFUSED' - the updater's
                    // give-up count reads it.
                    await TrySend(a, Refused403("incomplete"));
                    Log('E', "PLAIN REFUSED after " + attempts + " attempt(s) - 403 to client"
                               + " bytes=" + (best == null ? 0 : best.Bytes.Length)
                               + " body=" + (best == null ? 0 : best.GotBody)
                               + "/" + (best == null ? -1 : best.Expected)
                               + " headers=" + (best != null && best.HeadersFound)
                               + " chunked=" + (best != null && best.Chunked)
                               + " req=[" + reqLine + "]");
                }
            }
        }
        catch (Exception e) { Log('W', "PLAIN error " + ExCode(e)); }
        finally
        {
            _gate.Release();
            // A SPILLED response that ended short is already on the client's wire and cannot be refused, so this line is the
            // only record of that failure: E. Every other failure has its own E line above, and this summary stays I.
            Log((best != null && best.Streamed && !best.Complete) ? 'E' : 'I', "PLAIN tries=" + attempts + " bytes=" + (best == null ? 0 : best.Bytes.Length)
                       + " body=" + (best == null ? 0 : best.GotBody) + "/" + (best == null ? -1 : best.Expected)
                       + " complete=" + (best != null && best.Complete)
                       + " streamed=" + (best != null && best.Streamed)
                       + " chunked=" + (best != null && best.Chunked)
                       + " ms=" + sw.ElapsedMilliseconds + " req=[" + reqLine + "]");
        }
    }

    // Spawn one qrexec handler and complete its connect-back handshake. This is the expensive
    // part (dom0 policy + service start in the proxy qube), and the whole point of the pool is
    // to run it OFF the critical path. Every success is counted in _opened - one open is one vchan
    // channel that will eventually be torn down, so _opened's growth rate is the grant churn.
    static async Task<Ready> OpenChannel(string self, string target, string user)
    {
        string token = Guid.NewGuid().ToString("N");
        TcpListener control = new TcpListener(IPAddress.Loopback, 0);   // ephemeral
        control.Start();
        int cport = ((IPEndPoint)control.LocalEndpoint).Port;
        TcpClient relay = null;   // hoisted: the catch must close an accepted-but-failed socket
        try
        {
            // The handlers write into RunListen's log directory (none: the library's own).
            string handlerLogDir = _handlerLogDir;
            // A trailing backslash would escape the closing quote below for the handler's argument parser ("D:\x\" reads as
            // D:\x" and the rest of the line); doubled, it parses back to one.
            if (!string.IsNullOrEmpty(handlerLogDir) && handlerLogDir.EndsWith("\\", StringComparison.Ordinal)) handlerLogDir += "\\";
            string handler = "\"" + self + "\" --relay " + cport + " " + token
                           + (string.IsNullOrEmpty(handlerLogDir) ? "" : " --log \"" + handlerLogDir + "\"");
            ProcessStartInfo psi = new ProcessStartInfo();
            psi.FileName = QrexecClientVm();
            // Do NOT wrap the whole pipe-string in quotes. qrexec-client-vm's GetArgument() splits
            // the RAW command line on '|' and does not strip quotes, so an outer quote leaks into
            // field 1 -> target parses as "@default, whose illegal '"' qrexec sanitizes to '_' ->
            // dom0 logs `target '_@default' does not exist, using @default instead` on every spawn.
            psi.Arguments = target + "|" + Service + "|" + user + "|" + handler;
            psi.UseShellExecute = false;
            psi.CreateNoWindow = true;
            Process.Start(psi);

            Task<TcpClient> accept = control.AcceptTcpClientAsync();
            if (await Task.WhenAny(accept, Task.Delay(20000)) != accept)
            {
                Log('W', "CHAN token=" + token + " relay never connected back");
                // A connect-back that lands AFTER the timeout would orphan the accepted socket (and
                // its handler) - 'return null' is not an exception, so the catch below never runs.
                // Close it whenever it eventually arrives. Fire-and-forget by design (CS4014 suppressed).
#pragma warning disable 4014
                accept.ContinueWith(delegate(Task<TcpClient> t) {
                    if (t.Status == TaskStatus.RanToCompletion) { try { t.Result.Close(); } catch { } }
                });
#pragma warning restore 4014
                return null;
            }
            relay = accept.Result;
            NetworkStream rs = relay.GetStream();
            byte[] tk = Encoding.ASCII.GetBytes(token + "\n");
            byte[] got = new byte[tk.Length];
            if (!await ReadExact(rs, got, got.Length) || Encoding.ASCII.GetString(got) != token + "\n")
            { Log('W', "CHAN token=" + token + " bad token from relay"); relay.Close(); return null; }

            Ready r = new Ready();
            r.Relay = relay; r.Stream = rs; r.Token = token; r.Born = DateTime.UtcNow;
            Interlocked.Increment(ref _opened);
            return r;
        }
        catch (Exception e)
        {
            Log('W', "CHAN token=" + token + " error " + ExCode(e));
            // An exception between accept and return used to LEAK the accepted connect-back socket:
            // nothing owned it, so it - and the handler pumping into it - lingered. Close is
            // synchronous, so this is legal in a C# 5 catch (no await here).
            if (relay != null) { try { relay.Close(); } catch { } }
            return null;
        }
        finally { control.Stop(); }
    }

    // Take a channel that is still fresh AND still connected; defer the rest to the filler's PACED
    // close (via _toClose), so a sparse-active request never fires an 8-wide revoke burst inline.
    //
    // "Connected" is a CACHED snapshot of the last socket op, so it lies about a peer that closed
    // while the channel sat pooled - and a longer pool age makes far-end drops MORE likely, not less.
    // So ask the socket: Poll(0, SelectRead) is non-blocking and fires on a DELIVERED FIN or on
    // unsolicited queued bytes, either of which disqualifies a virgin channel (tinyproxy never speaks
    // before a request). A far-end drop propagates all the way here (tinyproxy close -> vchan EOF ->
    // handler exits -> FIN on the connect-back socket) - exactly the death this must catch before
    // handing the channel to a CONNECT client that has no dead-warm retry. Poll cannot see an
    // UNdelivered FIN; the plain-HTTP dead-warm allowance stays behind this as the backstop. Discards
    // are logged WITH AGE: the dead-age distribution is the in-band data that refines POOLAGE.
    static Ready TakeWarm()
    {
        Ready r;
        while (_pool.TryDequeue(out r))
        {
            double age = (DateTime.UtcNow - r.Born).TotalSeconds;
            bool stale = age > PoolAgeSeconds();
            bool dead = false;
            try
            {
                Socket s = r.Relay.Client;
                dead = (s == null) || !r.Relay.Connected || s.Poll(0, SelectMode.SelectRead);
            }
            catch { dead = true; }
            if (!stale && !dead) { Interlocked.Increment(ref _warmHits); return r; }
            if (dead) Interlocked.Increment(ref _deadAtTake); else Interlocked.Increment(ref _staleAtTake);
            Log("POOL discard reason=" + (dead ? "dead" : "stale") + " age=" + (int)age + "s");
            _toClose.Enqueue(r);   // filler closes it PACED, off this request's critical path
        }
        Interlocked.Increment(ref _warmMisses);
        return null;
    }

    // Keep the pool topped up WHILE THERE IS DEMAND; drain it to nothing when there is none, and close
    // TakeWarm's deferred victims PACED. Spawns run concurrently, so the refill rate is not capped by
    // the 5-6 s each one takes.
    //
    // Idle = no allowed inbound for PoolIdleSeconds(). While idle the relay holds ZERO pooled channels,
    // handlers, vchans, or grants, and spends zero permit/revoke cycles. Every close (the idle drain AND
    // TakeWarm's _toClose victims) is PACED 100 ms apart on this background task, never on a connection's
    // critical path - insurance in case the wedge is triggered by revoke BURSTS rather than sustained
    // churn. The drain is also the ONLY eviction (staleness lives solely in TakeWarm, which runs only on
    // a request), so without it an idle pool would sit on 8 aging channels forever. Demand resumption is
    // noticed within <=1 s; the first post-idle request pays a cold open (it cannot wait for the filler)
    // and the pool is warm for the burst that follows. While there IS demand, the 2026-08-13
    // deficit/batch-of-4 refill is unchanged, so burst throughput is protected.
    static async Task PoolFiller(string self, string target, string user)
    {
        int target_n = PoolTarget();
        if (target_n <= 0) return;
        Log("POOL warm channels target=" + target_n);
        Log("POOL policy age=" + PoolAgeSeconds() + "s idle=" + PoolIdleSeconds() + "s");
        DateTime lastStat = DateTime.UtcNow;
        while (true)
        {
            int pause = 0;
            // NOTE: no await inside catch - C# 5 forbids it, and the in-box csc is C# 5.
            try
            {
                // Close a few of TakeWarm's deferred victims, PACED, off any request path.
                Ready v; int vc = 0;
                while (vc < 4 && _toClose.TryDequeue(out v))
                { try { v.Relay.Close(); } catch { } Interlocked.Increment(ref _drained); vc++; await Task.Delay(100); }

                bool idle = (DateTime.UtcNow.Ticks - Interlocked.Read(ref _lastDemandTicks))
                            > (long)PoolIdleSeconds() * TimeSpan.TicksPerSecond;
                if (idle)
                {
                    Ready victim; int d = 0;
                    while (_pool.TryDequeue(out victim))
                    { try { victim.Relay.Close(); } catch { } d++; Interlocked.Increment(ref _drained); await Task.Delay(100); }
                    if (d > 0) Log("POOL drain n=" + d + " idle");
                    pause = 1000;
                }
                else
                {
                    int deficit = target_n - _pool.Count;
                    if (deficit <= 0) { pause = 250; }
                    else
                    {
                        Task[] batch = new Task[Math.Min(deficit, 4)];
                        for (int i = 0; i < batch.Length; i++)
                        {
                            batch[i] = Task.Run(async delegate
                            {
                                Ready r = await OpenChannel(self, target, user);
                                if (r != null) _pool.Enqueue(r);
                            });
                        }
                        await Task.WhenAll(batch);
                    }
                }
                // Stat in BOTH branches (every 60 s) so an idle soak's 'opened= flat' is observable.
                if ((DateTime.UtcNow - lastStat).TotalSeconds >= 60)
                {
                    lastStat = DateTime.UtcNow;
                    Log("POOL stat target=" + target_n + " pool=" + _pool.Count
                               + " opened=" + Interlocked.Read(ref _opened)
                               + " drained=" + Interlocked.Read(ref _drained)
                               + " hit=" + Interlocked.Read(ref _warmHits)
                               + " miss=" + Interlocked.Read(ref _warmMisses)
                               + " dead=" + Interlocked.Read(ref _deadAtTake)
                               + " stale=" + Interlocked.Read(ref _staleAtTake));
                }
            }
            catch { pause = 500; }
            if (pause > 0) await Task.Delay(pause);
        }
    }

    // ---- relay side (qrexec handler; stdio == vchan) -------------------------------------
    static int RunRelay(int controlPort, string token, string logDir)
    {
        // The library opens the handler's log: relay-handler-<yyyyMMdd>.log in the relay's --log directory, else in its own.
        if (!string.IsNullOrEmpty(logDir)) QwtLog.LogInit(logDir, "relay-handler"); else QwtLog.LogInitDefault("relay-handler");
        using (TcpClient sock = new TcpClient())
        {
            sock.Connect(IPAddress.Loopback, controlPort);
            NetworkStream ns = sock.GetStream();
            byte[] tk = Encoding.ASCII.GetBytes(token + "\n");
            ns.Write(tk, 0, tk.Length); ns.Flush();

            Stream vin = Console.OpenStandardInput();
            Stream vout = Console.OpenStandardOutput();
            long outBytes = 0, inBytes = 0;
            string outEnd = "-", inEnd = "-";
            Stopwatch hsw = Stopwatch.StartNew();
            Task t1 = Pump(ns, vout, delegate(int n) { outBytes += n; }, delegate(string w) { outEnd = w; });  // request:  socket -> vchan
            Task t2 = Pump(vin, ns, delegate(int n) { inBytes += n; }, delegate(string w) { inEnd = w; });     // response: vchan -> socket
            Task firstDone = Task.WhenAny(t1, t2).Result;
            string firstName = (firstDone == t1) ? "request(sock->vchan)" : "response(vchan->sock)";
            Task.WhenAny(Task.WhenAll(t1, t2), Task.Delay(DrainMs())).Wait();

            // THE SMOKING-GUN FIELDS. Leaving this block disposes `sock`, so a RESPONSE pump still
            // running is cut here. A channel that never carried a request (request_bytes=0: a
            // pooled channel the listen side discarded unused, or one still idle when the relay
            // stopped) holds no response anyone asked for, so that cut is a fact, logged at I. On a
            // channel that carried a request the cut can leave a reader short of its body: a client
            // that half-closed and is still reading looks, from this side, exactly like a client
            // that left, because the listen side's drain ends both in order. So that cut is an
            // anomaly, W. cut_response=False with a short response count means the vchan delivered
            // a short body and the defect is upstream of this process.
            {
                Log((!t2.IsCompleted && outBytes > 0) ? 'W' : 'I', "HANDLER token=" + token + " ms=" + hsw.ElapsedMilliseconds
                        + " request_bytes=" + outBytes + " response_bytes=" + inBytes
                        + " first_to_finish=" + firstName
                        + " requestEnd=" + outEnd + " responseEnd=" + inEnd
                        + " cut_response=" + (!t2.IsCompleted) + " cut_request=" + (!t1.IsCompleted));
            }
        }
        return 0;
    }

    // ---- byte pump -----------------------------------------------------------------------
    // WHY A PUMP ENDED IS EVIDENCE, NOT NOISE. This used to swallow every exception with a bare
    // `catch {}` commented "normal teardown", which is true for a tunnel that has finished and
    // indistinguishable from a mid-body reset. Plain-HTTP responses are being TRUNCATED about half
    // the time - the same 80043-byte file arrives as anything from 17 KB up - and with the
    // exception discarded there was nothing in the log to say whether the copy stopped because the
    // peer was done or because it broke. Three hypotheses (the allowlist, the drain timeout, the
    // warm pool) were each refuted by measurement, so the next step is to stop guessing and record
    // the actual termination reason.
    static async Task Pump(Stream from, Stream to, Action<int> count, Action<string> ended)
    {
        byte[] buf = new byte[65536];
        try
        {
            int n;
            while ((n = await from.ReadAsync(buf, 0, buf.Length)) > 0)
            {
                await to.WriteAsync(buf, 0, n);
                await to.FlushAsync();
                count(n);
            }
            if (ended != null) ended("eof");
        }
        catch (Exception e)
        {
            if (ended != null) ended(e.GetType().Name + ":" + (e.Message ?? "").Replace('\n', ' ').Replace('\r', ' '));
        }
    }

    static async Task<bool> ReadExact(Stream s, byte[] buf, int len)
    {
        int off = 0;
        while (off < len)
        {
            int n = await s.ReadAsync(buf, off, len - off);
            if (n <= 0) return false;
            off += n;
        }
        return true;
    }

    // RunListen's --log directory, handed to every handler OpenChannel spawns (null until RunListen has run).
    static string _handlerLogDir;
    // Every line goes through the windows-utils library (QwtLog, below), started once per process (RunListen, RunRelay).
    // 'I' unless the call site reports a failure (E) or an anomaly (W).
    static void Log(string msg) { QwtLog.Write('I', msg); }
    static void Log(char level, string msg) { QwtLog.Write(level, msg); }
    // An exception for a log line WITHOUT its Message: Windows localizes that text (a German guest wrote "Ausnahme von
    // HRESULT" and an IOException sentence the sweep could not reduce - SCANCUTBYINSTALLREBOOT). The type, the HResult and
    // the first inner SocketException's code are locale-free and say the same thing.
    static string ExCode(Exception e)
    {
        string s = e.GetType().Name + " hr=0x" + e.HResult.ToString("X8");
        for (Exception i = e.InnerException; i != null; i = i.InnerException)
        {
            System.Net.Sockets.SocketException se = i as System.Net.Sockets.SocketException;
            if (se != null) return s + " socket=" + se.SocketErrorCode + "(" + se.ErrorCode + ")";
        }
        return s;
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
    // The one log-directory rule (docs/ADR-logging.md 1): the directory, and the note naming each step that failed.
    [DllImport("windows-utils.dll", CharSet = CharSet.Unicode, CallingConvention = CallingConvention.Cdecl)]
    public static extern uint LogGetDirectory(string logName, StringBuilder dir, uint cchDir, StringBuilder note, uint cchNote);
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
