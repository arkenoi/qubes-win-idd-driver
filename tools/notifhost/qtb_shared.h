// qtb_shared.h - code shared between the TWO toast-bridge binaries:
//   notifhost.exe  (tools/notifhost/notifhost.cpp) - the user-session bridge/diagnostics.
//                  Links WinRT (windowsapp) + user32/gdi32 for UserNotificationListener,
//                  ShowBanner and the legacy GDI toast windows.
//   etwproxy.exe   (tools/notifhost/etwproxy.cpp) - the least-privilege ETW signal proxy.
//                  MUST NOT import user32.dll or gdi32.dll: it runs under the bare
//                  qubes-etwproxy batch token in session 0, which has NO accessible window
//                  station, and user32/gdi32's DllMain connects to the process winsta at
//                  init -> 0xC0000142 STATUS_DLL_INIT_FAILED before one instruction of ours
//                  runs (rig-measured, 2026-09-05). The console split exists so that
//                  failure is IMPOSSIBLE by construction instead of patched around with
//                  winsta grants.
//
// THEREFORE THIS HEADER IS RESTRICTED TO PURE WIN32 USERLAND WITH NO GUI SURFACE:
// kernel32 + advapi32 + tdh only. No <winrt/...>, no windows.ui.*, no user32/gdi32 API,
// no #pragma comment(lib, ...) at all - each .vcxproj declares its own libs, and
// etwproxy.vcxproj deliberately lists only kernel32/advapi32/tdh. CI enforces the outcome
// with a dumpbin /imports gate on etwproxy.exe (and proves the gate can fail by running it
// against notifhost.exe, which does import user32).
//
// Everything here is `inline` (C++17): each binary is a single TU, so this costs nothing
// and needs no shared .lib. The WIRE CONTRACT section is the one true definition of the
// proxy->bridge frame format and rendezvous names - the "change both or neither" pairs
// live in ONE place now.
#pragma once

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <sddl.h>       // ConvertSidToStringSidW (CurrentUserSid)
#include <wmistr.h>     // WNODE_HEADER (evntrace.h prerequisite)
#include <evntrace.h>   // OpenTraceW/ProcessTrace (real-time ETW consume)
#include <evntcons.h>   // EVENT_RECORD consumer definitions
#include <tdh.h>        // TRACE_EVENT_INFO (EtwTiString)
#include <string>
#include <vector>
#include <cstdio>
#include <cstdarg>

// --- small utilities ----------------------------------------------------------------------

inline std::string Utf8(std::wstring const& w)
{
    if (w.empty()) return std::string();
    int n = WideCharToMultiByte(CP_UTF8, 0, w.c_str(), (int)w.size(), nullptr, 0, nullptr, nullptr);
    std::string s(n > 0 ? n : 0, 0);
    if (n > 0) WideCharToMultiByte(CP_UTF8, 0, w.c_str(), (int)w.size(), &s[0], n, nullptr, nullptr);
    return s;
}

inline std::wstring StateDir()
{
    wchar_t pd[MAX_PATH];
    if (!GetEnvironmentVariableW(L"ProgramData", pd, RTL_NUMBER_OF(pd)))
        wcscpy_s(pd, L"C:\\ProgramData");
    std::wstring d = std::wstring(pd) + L"\\qubes-toast-bridge";
    CreateDirectoryW(d.c_str(), nullptr);
    return d;
}

// The STANDARD QWT log directory, by the ONE rule (docs/ADR-logging.md 1). The rule lives in
// windows-utils' log.c and is ASKED here, never re-derived: LogGetDirectory from windows-utils.dll,
// which the QWT MSI installs in System32 and every Qubes Tools program already links. Loaded from
// System32 only, so a copy planted beside the exe is never the one asked; answered once per process.
// *note gets the fallback line - the first line a writer puts in that directory - or stays empty.
// A library that cannot be asked lands on the rule's last step, the system drive, and says why.
// An EMPTY directory means no step could be used, and the caller writes nothing: an empty prefix
// would make "\bridge.log" a stray at a drive root.
// etwproxy.exe routes etw-proxy.log HERE (not the bridge's qubes-toast-bridge state dir): the
// proxy runs as a different, lower-privileged account and must hold write access to its OWN log
// ONLY - never to the bridge's control surfaces (stop file, heartbeat, banner markers). The
// proxy-scoped ACE (Modify on this one log) is granted by guest/provision-etwproxy-account.ps1.
inline std::wstring QwtLogDir(std::wstring* note = nullptr)
{
    static bool asked = false;
    static std::wstring dir, why;
    if (!asked)
    {
        asked = true;
        typedef DWORD (__cdecl *LogGetDirectoryFn)(const wchar_t*, wchar_t*, DWORD, wchar_t*, DWORD);
        HMODULE wu = LoadLibraryExW(L"windows-utils.dll", nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32);
        LogGetDirectoryFn get = wu ? (LogGetDirectoryFn)GetProcAddress(wu, "LogGetDirectory") : nullptr;
        if (!get)
        {
            // THE LIBRARY COULD NOT ANSWER - a broken install, when a log matters most. The rule's last
            // step, as log.ps1 takes it, said as such in the line this writer puts first.
            const DWORD err = GetLastError();
            wchar_t sys[MAX_PATH];
            const UINT cch = GetSystemDirectoryW(sys, RTL_NUMBER_OF(sys));
            if (cch >= 3 && cch < RTL_NUMBER_OF(sys))
            {
                sys[3] = L'\0';
                dir = std::wstring(sys) + L"Qubes Logs";
                CreateDirectoryW(dir.c_str(), nullptr);
            }
            wchar_t m[512];
            swprintf(m, RTL_NUMBER_OF(m), L"windows-utils.dll LogGetDirectory is unavailable (error %lu) - logging to '%.300s'",
                     err, dir.c_str());
            why = m;
        }
        else
        {
            std::vector<wchar_t> d(32768), n(1024);   // MAX_PATH_LONG, LOG_DIR_NOTE_MAX (winutils log.h)
            if (get(nullptr, d.data(), (DWORD)d.size(), n.data(), (DWORD)n.size()) == ERROR_SUCCESS)
                dir = d.data();
            why = n.data();
        }
    }
    if (note) *note = why;
    return dir;
}

// --- BLog ---------------------------------------------------------------------------------
// Log file basename: bridge.log for every notifhost.exe mode; etwproxy.exe switches BOTH
// values to {QwtLogDir(), etw-proxy.log} BEFORE its first BLog (it runs under a different
// account - the bridge state dir's ACLs may deny it bridge.log, and interleaving two
// accounts' writers would be noise anyway).
//
// THE DEFAULT DIRECTORY IS THE COMMON QWT LOG DIRECTORY, not the bridge's state directory.
// It was StateDir() from the first bridge commit (0c9f5ebc, 2026-09-04) for no recorded reason
// beyond that directory already existing for the bridge's state - the stop file, the heartbeat,
// the banner markers. The day after, etwproxy's log was deliberately pointed at QwtLogDir() with
// a reason written down, which left the bridge the only QWT component logging somewhere else, and
// nobody went back. The cost is not theoretical: a reader who opens the QWT log directory to find
// out what the notification bridge did finds no bridge log there at all, and only a tool that
// already knows about this path can collect it. Owner, 2026-10-07: "we have one common log
// location!"
//
// There is no ACL obstacle, measured on a German 25H2 guest the same day: Q:\Qubes Logs carries
// NT AUTHORITY\Authenticated Users:(I)(M) inherited onto files, so the bridge's interactive-user
// process can append there. The state directory keeps the bridge's CONTROL surfaces, which is
// what its restrictive ACLs are for; a log is not a control surface.
// EXIT CODES THIS BINARY RETURNS, and the agent's side of the contract (agent/gui-agent/main.c,
// notifytexts.h): 0 = it did its work and finished, 2 = listener access denied, 3 = listener init
// threw, 4 = ANOTHER INSTANCE IS ALREADY RUNNING.
// 4 exists because 0 used to cover the singleton case too, which made a second instance look like
// an unasked clean exit - a death - and produced one dom0 notification per relaunch. GWeck, forum
// 42717 post 175 on 4.3.35: four of the notifications flooding his VM start were exactly that.
#define QTB_EXIT_ALREADY_RUNNING 4u

// WHY IT LEFT, WHEN IT LEFT ON PURPOSE. Exit 0 still covers THREE intended departures besides "I
// finished": the agent went away, the interactive session changed under it, and something wrote the
// stop file (what `--bridge-stop` does). The agent reported all of them as "a clean exit nobody
// asked for" - the same false death that QTB_EXIT_ALREADY_RUNNING removed for the fourth case, and
// the remaining half of the flood in GWeck's screenshot (his first one ran 0:00:20, which the
// singleton case cannot produce).
//
// THEY KEEP EXIT 0 DELIBERATELY. Task Scheduler restarts a non-zero exit (3 times, a minute apart)
// and leaves a zero alone, so handing these their own codes would relaunch a bridge that was
// deliberately stopped, or push one into a session that is gone - and nothing else relaunches it
// since 2026-10-07. Jev: it is noise 0.90, the relaunch hazard is real 0.90, and of four ways to
// separate them, keep-zero-and-record-the-reason 0.92 against distinct-codes 0.00. (The premise
// was measured false on 2026-11-13: an instance that ran is not restarted whatever its code - the
// agent's main.c HELPER LIFECYCLE. Exit 0 and the recorded reason stay; they cost nothing.)
//
// So the reason is RECORDED instead. One line, in a file the bridge itself creates in its state
// directory and therefore owns - whoever created the DIRECTORY (the installer does, elevated, since
// 2026-09-05, so what SYSTEM writes there the bridge can read and cannot delete) - as
//   <pid> <reason> <tick> <life>
// The PID is what makes it evidence: the agent accepts the reason only from the instance that just
// exited, so a file left by an earlier bridge can never excuse a later real death. The bridge
// deletes it at startup for the same reason. The tick (GetTickCount64 at the write) serves the one
// departure with no pid to match: a stand-down on an explicit Deny (listener-denied-device or -user,
// docs/ADR-toasts.md 12) leaves before it publishes one, and the agent accepts it at its 60 s check
// only when the tick is no earlier than the launch it awaits. An older agent reads the first two fields.
// The LIFE (the --life token of the agent life that launched this bridge, hex) scopes the 60 s check, which has no pid
// to match: it takes a record only when the life is its own, so no excuse outlives the life that wrote it (second
// bridge audit, notifhost-8). The exit path keeps the pid as its scope.
// ONE RECORD IS NOT A DEPARTURE AT ALL: crash-<code, 8 hex digits>, which notifhost's crash filter writes when the bridge
// crashes before it publishes its pid (BridgeStartCrashFilter). The agent has no process to see exit then; its 60 s
// check reports the record as the death it is, with that code (second bridge audit, notifhost-1).
#define QTB_EXITREASON_FILE   L"\\exit-reason"
#define QTB_REASON_CRASH_PREFIX L"crash-"
#define QTB_REASON_AGENT_GONE     L"agent-gone"
#define QTB_REASON_SESSION_CHANGED L"session-changed"
#define QTB_REASON_STOP_REQUESTED L"stop-requested"
// Not a departure asked for: this bridge cannot forward (its dom0 connection is gone or never came up) and shut down
// rather than stay up serving nothing. The agent logs it at ERROR, once (QGANOTIFCANNOTFORWARD); guest toasts take over.
#define QTB_REASON_CANNOT_FORWARD L"cannot-forward"

inline const wchar_t* g_logName = L"\\bridge.log";
inline std::wstring g_logDirOverride;

// SEVERITY IS DECLARED BY THE WRITER, never inferred from the words. These logs carried NO level
// field, so tools/log-sweep.py assigned one BY VOCABULARY - and its own comments record what that
// cost: "absent" inside "/qubes-ip absent, no vif device: no netvm, nothing to apply" (which is
// pvnic-selfprime's statement that this is CORRECT - its function is named Ok) was graded a
// warning, 12 of 132 warning lines on a clean cycle; and "errors=12" was graded INFO because
// \berror\b does not match the plural, so a record reporting twelve failures read as routine. Jev
// scored that analyzer-defect class 0.76. A vocabulary cannot be fixed by growing it.
//
// ADDITIVE ON PURPOSE. BLog's line format is unchanged, because consumers anchor on it -
// mgmt/harness/a0-lib.sh:198 counts '^[0-9]{2}:[0-9]{2}:[0-9]{2} (SENT |FWD_RTT )'. Only a FAILURE
// gains a tag, which is what a sweeper needs to judge it without reading the message.
inline void BLogV(const wchar_t* tag, const wchar_t* fmt, va_list ap);

inline void BLogW(const wchar_t* fmt, ...)
{ va_list ap; va_start(ap, fmt); BLogV(L"[WARN] ", fmt, ap); va_end(ap); }

inline void BLogE(const wchar_t* fmt, ...)
{ va_list ap; va_start(ap, fmt); BLogV(L"[ERROR] ", fmt, ap); va_end(ap); }

// EVERY [ERROR] LINE ALSO GOES TO dom0, as windows-utils log.c's LogToConsole does for our other programs:
// xencons_monitor serves the qube's Xen PV console as a message pipe only SYSTEM and Administrators can
// open, and dom0 logs the console outside the qube. One open attempt, PIPE_NOWAIT, one write well under the
// pipe's 1024-byte buffer, close - it cannot stall the line it copies, and it logs nothing itself. A copy
// that does not go through (no console yet, a user token) is counted; the next one that does says how many.
// Printable ASCII on one line: dom0 terminals render that file.
inline void QtbConsoleLine(const wchar_t* line)
{
    static volatile LONG missed = 0;
    HANDLE p = CreateFileW(L"\\\\.\\pipe\\ProtectedPrefix\\Administrators\\xencons\\default", GENERIC_WRITE, 0,
                           nullptr, OPEN_EXISTING, 0, nullptr);
    if (p == INVALID_HANDLE_VALUE) { InterlockedIncrement(&missed); return; }
    DWORD mode = PIPE_READMODE_BYTE | PIPE_NOWAIT;
    if (!SetNamedPipeHandleState(p, &mode, nullptr, nullptr)) { CloseHandle(p); InterlockedIncrement(&missed); return; }
    LONG lost = InterlockedExchange(&missed, 0);
    char out[560];
    int n = _snprintf_s(out, 64, _TRUNCATE, "\r\nQWT %S ", g_logName + (g_logName[0] == L'\\' ? 1 : 0));
    size_t o = n > 0 ? (size_t)n : strlen(out);
    for (const wchar_t* c = line; *c && o < 400; c++)
        out[o++] = (*c == L'\r' || *c == L'\n') ? ' ' : ((*c >= 0x20 && *c <= 0x7e) ? (char)*c : '?');
    while (o > 0 && out[o - 1] == ' ') o--;
    if (lost > 0)
    {
        _snprintf_s(out + o, sizeof(out) - o - 2, _TRUNCATE, " (%ld earlier error line(s) of this process not copied)", lost);
        o += strlen(out + o);
    }
    out[o++] = '\r'; out[o++] = '\n';
    DWORD wr = 0;
    if (!WriteFile(p, out, (DWORD)o, &wr, nullptr) || wr != (DWORD)o) InterlockedExchangeAdd(&missed, lost + 1);
    CloseHandle(p);
}

inline void BLogV(const wchar_t* tag, const wchar_t* fmt, va_list ap)
{
    static std::wstring path;
    if (path.empty())
    {
        std::wstring note, rule = QwtLogDir(&note);
        std::wstring dir = g_logDirOverride.empty() ? rule : g_logDirOverride;
        if (!dir.empty())
        {
            path = dir + g_logName;
            // the writer's first line in the directory it landed in names the step that failed
            if (dir == rule && !note.empty()) BLogW(L"QWTLOGDIRFALLBACK %s", note.c_str());
        }
    }
    wchar_t line[2048];
    SYSTEMTIME st; GetLocalTime(&st);
    int off = swprintf(line, RTL_NUMBER_OF(line), L"%02u:%02u:%02u %s", st.wHour, st.wMinute,
                       st.wSecond, tag ? tag : L"");
    vswprintf(line + off, RTL_NUMBER_OF(line) - off - 2, fmt, ap);
    wcscat_s(line, L"\r\n");
    if (tag && wcscmp(tag, L"[ERROR] ") == 0) QtbConsoleLine(line);
    if (path.empty()) return;   // no directory: the console copy is all this line gets, never a stray file
    // ONE HANDLE, HELD (2026-12-03). Opening, appending and closing per line cost 120 ms a line at the median (225 ms max)
    // on win11r-fix's log directory - the HARNESS's FAT log volume (Z:\qwt-logs, LogSafeFlush=1) - against 3.5 ms through a
    // held writer (slot-probe logcost, 40 lines on a same-size copy of bridge.log): a pass that logs ten lines spent over a
    // second on its log, on the thread that forwards toasts. The product's own directory (Q:\Qubes Logs, NTFS) measured
    // 0.2 ms a line at the median on win11r-flush: there the held handle saves little. The rotation and the staleness check run
    // every 64 lines: another writer (a second notifhost process) may have rotated the file, leaving this handle on the
    // renamed `.old` - its size then differs from the path's, and the handle is reopened. FILE_SHARE_DELETE lets either
    // side rename while the other holds a handle.
    static SRWLOCK s_lock = SRWLOCK_INIT;
    static HANDLE s_f = INVALID_HANDLE_VALUE;
    static unsigned s_lines = 0;
    const std::string u = Utf8(line);
    AcquireSRWLockExclusive(&s_lock);
    // WRITE-THROUGH WHEN LogSafeFlush IS SET, decided once, read as log.c's LogStart reads it (windows-utils' CfgReadDword
    // from System32, root key - where the harness binder sets it). A held handle without it leaves the newest lines in the
    // guest's cache, which a wedge never flushes (findings/issues.md HELDLOGHOSTREAD). Without LogSafeFlush nothing changes.
    static DWORD s_flags = 0;
    if (s_flags == 0)
    {
        s_flags = FILE_ATTRIBUTE_NORMAL;
        HMODULE wu = LoadLibraryExW(L"windows-utils.dll", nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32);
        DWORD (__cdecl *readDword)(const wchar_t*, const wchar_t*, DWORD*, BOOL*) =
            wu ? (DWORD (__cdecl *)(const wchar_t*, const wchar_t*, DWORD*, BOOL*))GetProcAddress(wu, "CfgReadDword") : nullptr;
        DWORD safeFlush = 0;
        if (readDword && readDword(nullptr, L"LogSafeFlush", &safeFlush, nullptr) == ERROR_SUCCESS && safeFlush != 0)
            s_flags |= FILE_FLAG_WRITE_THROUGH;
    }
    if (s_f != INVALID_HANDLE_VALUE && (s_lines++ % 64) == 0)
    {
        WIN32_FILE_ATTRIBUTE_DATA fad;
        LARGE_INTEGER own;
        const bool atPath = GetFileAttributesExW(path.c_str(), GetFileExInfoStandard, &fad) != 0;
        const ULONGLONG pathSize = atPath ? ((ULONGLONG)fad.nFileSizeHigh << 32) | fad.nFileSizeLow : 0;
        if (!atPath || !GetFileSizeEx(s_f, &own) || (ULONGLONG)own.QuadPart != pathSize || pathSize > 1024 * 1024)
        {
            CloseHandle(s_f); s_f = INVALID_HANDLE_VALUE;
            // rotate at ~1 MB so a chatty failure can never eat the disk
            if (pathSize > 1024 * 1024) MoveFileExW(path.c_str(), (path + L".old").c_str(), MOVEFILE_REPLACE_EXISTING);
        }
    }
    // FILE_SHARE_WRITE + bounded retry (2026-09-05): with share-READ-only, two concurrent
    // writers (the main loop's SENT vs the shadow worker's CLASSIFY since 5133293, or a
    // second notifhost process: --restore-banners / relay) collide in ERROR_SHARING_VIOLATION
    // and the losing line was SILENTLY DROPPED. Proven in the 2026-09-05 A0 run: ids 15/20/22
    // were forwarded+acked (FWD_RTT ok=1, dom0 Dismissed callback) but their SENT lines never
    // landed, false-failing P4a/P6b/P7 on SENT-keyed detectors. FILE_APPEND_DATA keeps each
    // WriteFile an atomic append, so write-sharing is safe; the short retry covers an external
    // reader holding a deny-write handle for a moment. A drop after retries still exits
    // silently - logging cannot be allowed to fail the caller.
    for (int attempt = 0; s_f == INVALID_HANDLE_VALUE && attempt < 5; attempt++)
    {
        s_f = CreateFileW(path.c_str(), FILE_APPEND_DATA, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                          nullptr, OPEN_ALWAYS, s_flags, nullptr);
        if (s_f != INVALID_HANDLE_VALUE) { s_lines = 1; break; }
        if (GetLastError() != ERROR_SHARING_VIOLATION) break;
        Sleep(2);
    }
    if (s_f != INVALID_HANDLE_VALUE)
    {
        DWORD wr;
        // a failed write (the volume went away, the handle went bad) drops this line and reopens on the next
        if (!WriteFile(s_f, u.data(), (DWORD)u.size(), &wr, nullptr)) { CloseHandle(s_f); s_f = INVALID_HANDLE_VALUE; }
    }
    ReleaseSRWLockExclusive(&s_lock);
}

// EVERY LINE DECLARES, including the routine ones. Leaving INFO untagged kept a vocabulary alive in
// the reader for the untagged majority - 188 alternation terms plus 16 regexes that are exceptions
// to them, each added because an earlier guess was wrong. With [INFO] here there is nothing left to
// infer: a sweeper shows E and W and drops I, and the guessing machinery is deleted rather than
// outranked. The installer log already looks like this (log-sweep.py's INSTALLER_RE expects
// [(INFO|WARN|ERROR|FATAL|DEBUG)]), so this is the house format, not a new one.
// ONE consumer anchored on the old shape - mgmt/harness/a0-lib.sh:198, counting
// '^HH:MM:SS (SENT |FWD_RTT )' - and it is updated in the same change.
inline void BLog(const wchar_t* fmt, ...)
{ va_list ap; va_start(ap, fmt); BLogV(L"[INFO] ", fmt, ap); va_end(ap); }

// DIAGNOSTIC (2026-09-05 silent-vanish localization): last-chance crash breadcrumb. Under
// /EHsc catch(...) sees only C++ exceptions; an SEH fault (AV etc.) bypasses every guard and
// killed the process with no log line. This filter logs the code+address+thread before the
// process dies. A __fastfail/heap-corruption fail-fast BYPASSES even this filter - so a vanish
// with NO CRASH line and NO guard line is itself a signal (memory-safety class). Process still
// terminates (fail-open: supervision relaunches, and recovery paths undo standing state).
inline LONG WINAPI BridgeCrashFilter(EXCEPTION_POINTERS* ep)
{
    if (ep && ep->ExceptionRecord)
        BLog(L"CRASH code=0x%08lX addr=%p tid=%lu (unhandled - terminating)",
             ep->ExceptionRecord->ExceptionCode,
             ep->ExceptionRecord->ExceptionAddress,
             GetCurrentThreadId());
    else
        BLog(L"CRASH (no exception record) tid=%lu (unhandled - terminating)",
             GetCurrentThreadId());
    return EXCEPTION_EXECUTE_HANDLER;
}

// SIG-frame log rate gate, shared by the proxy's EtwProxyEventCb and the bridge's
// EtwIpcReadRecord. The old rule (n <= 50 || n % 20 == 0) went 1-in-20 after the 50th
// frame of the PROCESS LIFETIME - and one toast emits ~15-25 signal-worthy events, so by
// the third toast a per-toast log window held at most one arbitrary sample. That sampling
// is what made the p3a T3 matrix read sig=no / idnum=0 for toasts whose id was plainly on
// the wire (rig 2026-09-06: SIG #80 idnum=16 for wpndb row 16, invisible to the per-toast
// grep). Toasts are sparse, so log EVERY frame while the rate is human; suppress only
// under a genuine burst so a chatty or hostile provider still cannot eat the disk:
// up to 60 lines per rolling 30 s window, then 1-in-20 with one loud marker per window.
// CONTRACT: call from ONE thread only (each binary's single consumer thread) - the
// statics are deliberately unsynchronized.
inline bool EtwSigLogAllow(LONG n)
{
    static ULONGLONG winStart = 0;
    static LONG winCount = 0;
    static bool marked = false;
    ULONGLONG now = GetTickCount64();
    if (winStart == 0 || now - winStart > 30000) { winStart = now; winCount = 0; marked = false; }
    if (++winCount <= 60) return true;
    if (!marked)
    {
        marked = true;
        BLog(L"ETW SIG burst: >60 frames in 30 s - sampling 1-in-20 until the window turns");
    }
    return (n % 20) == 0;
}

inline std::wstring CurrentUserSid()
{
    HANDLE tok = nullptr;
    if (!OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &tok)) return L"unknown";
    DWORD cb = 0; GetTokenInformation(tok, TokenUser, nullptr, 0, &cb);
    std::vector<BYTE> buf(cb ? cb : 1);
    std::wstring out = L"unknown";
    if (cb && GetTokenInformation(tok, TokenUser, buf.data(), cb, &cb))
    {
        LPWSTR s = nullptr;
        if (ConvertSidToStringSidW(((TOKEN_USER*)buf.data())->User.Sid, &s) && s)
        { out = s; LocalFree(s); }
    }
    CloseHandle(tok);
    return out;
}

// --- little-endian scalar codec (wire frames both sides of the pipe, bincode port) --------

inline void PutU32(std::vector<BYTE>& v, uint32_t x)
{ v.push_back((BYTE)x); v.push_back((BYTE)(x >> 8)); v.push_back((BYTE)(x >> 16)); v.push_back((BYTE)(x >> 24)); }
inline void PutU64(std::vector<BYTE>& v, uint64_t x)
{ PutU32(v, (uint32_t)x); PutU32(v, (uint32_t)(x >> 32)); }
inline uint32_t GetU32(const BYTE* b) { return b[0] | (b[1] << 8) | (b[2] << 16) | ((uint32_t)b[3] << 24); }
inline uint64_t GetU64(const BYTE* b) { return GetU32(b) | ((uint64_t)GetU32(b + 4) << 32); }

// --- RAII critical-section guard (review must-fix) ----------------------------------------
// LeaveCriticalSection on EVERY exit path, including a throw between an Enter and its
// Leave - the previous bare pair in the event callback leaked the lock if push_back threw,
// deadlocking the next ring lookup forever. EVERY shared-state lock take in both binaries
// goes through this guard.
struct CsGuard
{
    CRITICAL_SECTION* cs;
    explicit CsGuard(CRITICAL_SECTION* c) : cs(c) { EnterCriticalSection(cs); }
    ~CsGuard() { LeaveCriticalSection(cs); }
    CsGuard(CsGuard const&) = delete;
    CsGuard& operator=(CsGuard const&) = delete;
};

// --- THE WIRE CONTRACT: proxy -> bridge, one-way, over a byte pipe ------------------------
// 'QTS1' SIGNAL frame (design 10.20.1; replaces the 'QTE1' payload frame - the payload
// field is DELETED because the payload is not in ETW on Win10, proven by the 732-event
// broadcap). One frame per AUMID-bearing event, little-endian, every length bound-checked
// on receive:
//   off  0  u32 magic 'QTS1'
//        4  u32 aumidBytes    (UTF-16LE, <= 1024; 0 allowed only when notifIdNum != 0)
//        8  u32 notifIdBytes  (UTF-16LE raw string form, <= 64; may be 0)
//       12  u32 tagBytes      (UTF-16LE, <= 256; may be 0)
//       16  u32 groupBytes    (UTF-16LE, <= 256; may be 0)
//       20  u64 notifIdNum    (the notificationId as an integer when its TDH intype was
//                              integral or the string is all-decimal; 0 = no id join)
//       28  u64 eventFiletime (EVENT_RECORD FILETIME)
//       36  aumid | notifId | tag | group bytes, in that order
// This header is included by BOTH binaries, so the frame layout, the pipe name and the
// session name can no longer drift apart ("change both or neither" is now "change here").
#define ETW_WIRE_MAGIC        0x31535451u          // 'Q','T','S','1' read LE
#define ETW_WIRE_HDR_BYTES    36u
#define ETW_MAX_AUMID_BYTES   1024u
#define ETW_MAX_NOTIF_BYTES   64u
#define ETW_MAX_TAG_BYTES     256u
#define ETW_MAX_GROUP_BYTES   256u
#define ETW_MAX_FRAME_BYTES   2048u                // total frame cap (down from 64 KB: no payload)
inline const wchar_t* const kEtwProxyPipe = L"\\\\.\\pipe\\qubes-toast-etw";

// STARTED/OWNED by the SYSTEM agent (shared contract with agent/gui-agent/etwproxy.c
// ETWPROXY_SESSION_NAME - change both or neither); etwproxy.exe only OpenTraceW's it, and
// notifhost --dump-etw never touches it (it owns its own kEtwDumpSession).
inline const wchar_t* const kEtwBridgeSession = L"QubesToastBridgeEtw";

// --- real-time ETW consume plumbing (shared by --dump-etw and etwproxy.exe) ---------------

inline std::wstring EtwTiString(TRACE_EVENT_INFO* ti, ULONG off)
{
    return off ? std::wstring((const wchar_t*)((BYTE*)ti + off)) : std::wstring();
}

inline std::wstring EtwLower(std::wstring s)
{
    for (auto& c : s) if (c >= L'A' && c <= L'Z') c = (wchar_t)(c + 32);
    return s;
}

// Per-delivery buffer instrumentation (design 10.20.4 hardening): logs BuffersRead /
// EventsLost so "no events" is distinguishable as "no deliveries at all" (pacing/session
// problem) vs "deliveries with zero events" (provider silence). Rate-bounded: always on
// loss, else first 3 deliveries and every 100th. Both stdout (the --dump-etw / proxy
// console) and BLog. Returning TRUE continues ProcessTrace.
inline volatile LONG g_etwBufCount = 0;
inline ULONG WINAPI EtwBufferCb(PEVENT_TRACE_LOGFILEW lf)
{
    LONG n = InterlockedIncrement(&g_etwBufCount);
    if (lf && (lf->EventsLost > 0 || n <= 3 || (n % 100) == 0))
    {
        printf("ETWBUF delivery=%ld buffers_read=%lu events_lost=%lu\n",
               n, lf->BuffersRead, lf->EventsLost);
        BLog(L"ETWBUF delivery=%ld buffers_read=%lu events_lost=%lu",
             n, lf->BuffersRead, lf->EventsLost);
    }
    return TRUE;
}

// The real-time consume setup (verified correct per design 10.20.4: LoggerName - not
// LogFileName - plus REAL_TIME|EVENT_RECORD and the record callback; the events=0 datum
// was delivery pacing, fixed by FlushTimer on the session, not this struct).
inline TRACEHANDLE EtwOpen(const wchar_t* name, PEVENT_RECORD_CALLBACK cb)
{
    EVENT_TRACE_LOGFILEW lf = {};
    lf.LoggerName = const_cast<LPWSTR>(name);
    lf.ProcessTraceMode = PROCESS_TRACE_MODE_REAL_TIME | PROCESS_TRACE_MODE_EVENT_RECORD;
    lf.EventRecordCallback = cb;
    lf.BufferCallback = EtwBufferCb;
    return OpenTraceW(&lf);
}

inline DWORD WINAPI EtwProcessTraceThread(LPVOID p)
{
    TRACEHANDLE h = *(TRACEHANDLE*)p;
    // The rc IS the thread exit code: etwproxy.exe reads it with GetExitCodeThread to tell
    // a consume denial (ERROR_ACCESS_DENIED -> its exit 5, the grant-insufficiency datum)
    // from a clean externally-ended trace. Discarding it here once let a denied consumer
    // masquerade as a clean exit 0.
    return ProcessTrace(&h, 1, nullptr, nullptr);
}
