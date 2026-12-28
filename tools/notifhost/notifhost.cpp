// notifhost.exe - user-session toast helper for QWT. Two jobs, selected by mode:
//
// DEFAULT (legacy interceptor, experimental, not launched by anything today): renders each
// incoming toast as a NORMAL bordered GDI window (redirected, PrintWindow-capturable) so the
// agent can map it like any guest window. Kept for de-slice experiments.
//
// --bridge (DESIGN-toast-bridge.md, Proposal C phase A0): resident notification bridge.
// Toasts from ALLOWLISTED apps (HKLM gui-agent config, NotifyBridgeAllow REG_MULTI_SZ of
// AUMIDs), and every toast classified verdict=bridge, are read via UserNotificationListener
// and forwarded over ONE long-lived
// qubes.Notifications connection to the dom0-native notification service; their Windows
// banner is never mapped into dom0 - the AGENT holds each toast's banner window until this
// bridge's per-notification record says bridge/window (docs/ADR-toasts.md 10, the --hold
// IPC in agent/gui-agent/toastident.h; the per-AUMID ShowBanner=0 write is retired,
// only the sweep that undoes an older version's markers remains). dom0 dismissal is echoed
// back as RemoveNotification (guest Notification Center stays in sync). The allowlist is a
// shortcut, not the gate (docs/ADR-toasts.md 2): every toast that is not allowlisted is
// classified from its own content - verdict=bridge forwards it, verdict=window leaves it on
// the window path. Every toast while the bridge is unhealthy or disconnected takes today's
// window path untouched: fail-open is the design invariant. Launched and
// supervised by the SYSTEM gui-agent via Task Scheduler (/ru user /it, wgcbroker pattern),
// gated by registry "NotifyBridge" / qubesdb /qubes-service/notify-bridge, default OFF.
// P3a shadow instrumentation (MEASURE-ONLY, DESIGN-toast-bridge.md 3.4.1): every new toast
// is additionally acquired through the HYBRID fail-open ladder (tier 1: an ETW SIGNAL
// {AUMID, notificationId, tag, group} from the ring - fed over ONE-WAY read-only IPC by the
// separate --etw-proxy process, NO ETW/TDH code runs in this user-session bridge - answered
// by ONE TARGETED wpndatabase read for the payload, keyed by notificationId with an
// AUMID+tag+group+arrival-window fallback; tier 2: the wpndatabase.db correlate when no
// signal exists, on an OFF-THREAD worker paced by a WAL file-watch; tier 3: none -> window;
// see the P3-ETW section) and
// dry-run classified (CLASSIFY + SUPPAPI lines in bridge.log), and each forward's dom0 ack
// round-trip is timed (FWD_RTT) to size the Phase-3 deferred-map hold budget. The ETW tier
// only chooses where the row is read from; the content verdict routes (ADR-toasts 2).
// Toast DETECTION is push-first: NotificationChanged, or the ETW proxy where the subscription
// throws, gates the expensive center listing; a 2 s listing floor runs only while the bridge
// has no push source.
//
// --relay <pipe> (internal): the qrexec-side end of the bridge's long-lived connection.
// qrexec-client-vm does NOT wire the caller's stdio to the vchan - it hands a command line
// to qrexec-agent, which spawns THIS mode in the interactive session with stdin/stdout on
// the data vchan. It splices that stdio to the resident bridge's named pipe and exits when
// either side closes (guest/qubes-updates-relay.cs splice shape).
//
// --dump-aumids: print AUMID + title of every toast currently in the Notification Center
// (allowlist authoring aid; the listener exposes AppInfo.AppUserModelId).
//
// --resolve-activator <AUMID> / --invoke-activator <AUMID> [<arguments>]: the actionable-buttons
// route's in-guest instruments (ADR-toasts 11) - what toast activator the bridge resolves for a
// sender, and the COM activation a dom0 click performs, run by hand (see their definitions).
//
// --dump-wpndb [N] (P3a probe, DESIGN-toast-bridge.md 3.4.1): read-only dump of the WNS
// platform database %LocalAppData%\Microsoft\Windows\Notifications\wpndatabase.db via the
// IN-BOX System32 winsqlite3.dll - prints the schema the Phase-3 classifier relies on, then
// the latest N (default 20) rows {AUMID, ArrivalTime, Tag, Group, Payload XML}, each with
// toastclassify.h's shadow verdict. Schema-gated: a missing table/column prints a loud
// WPNDB SCHEMA MISMATCH line and exits non-zero. Runs in the interactive user session (the
// DB is per-user). The Phase-3 DECISION GATE compares this output across win10 / win11 24H2
// / win11 25H2: proceed only if the schema matches on all three and correlation is workable.
//
// --dump-etw [seconds] (P3-ETW probe): real-time ETW consumer diagnostic - starts a private
// trace session, enables the candidate notification providers, and for <seconds> (default
// 30) prints every received event's provider GUID + id/name + decoded field map, flagging
// which events carry an AUMID and/or a toast payload XML. THE instrument for the rig gate
// question "does any notification provider deliver the full payload to an UNPRIVILEGED
// consumer?" - nothing in the ladder assumes the answer; until this probe says yes on a
// guest, the ETW tier there runs state=down/miss and tier 2 (the DB) serves everything.
// Exit: 0 clean run, 5 session start access-denied (needs Performance Log Users membership
// or elevation - itself a decisive gate datum), 6 other session-start failure, 7 consumer
// open failure. Runs the consumer INLINE in this process - it is a hand diagnostic run
// under whatever token invokes it; the resident bridge itself never runs ETW code.
//
// --etw-proxy: MOVED OUT (2026-09-05, owner-chosen Option 2 - the GUI-DLL-free console
// split). The P3-ETW acquisition proxy now lives in its OWN binary, etwproxy.exe
// (tools/notifhost/etwproxy.cpp), which links NO user32/gdi32/WinRT: this exe's static
// user32+gdi32 imports (pulled in by the WinRT --bridge code below) made user32's DllMain
// connect to a window station at process init, and the bare qubes-etwproxy batch token in
// session 0 has none -> 0xC0000142 STATUS_DLL_INIT_FAILED before one proxy instruction
// (rig-measured; the same binary as SYSTEM initialized fine and reached the never-SYSTEM
// guard, isolating the imports as the sole cause). The agent launches etwproxy.exe
// directly; passing --etw-proxy HERE exits 9 loudly (never a silent no-op). The shared
// wire contract + pure-Win32 plumbing both binaries use live in qtb_shared.h.
//
// --bridge-stop: write the ProgramData stop file the resident bridge polls; it exits and
// restores every banner suppression on the way out.
//
// --restore-banners: one-shot BannerRestoreAll for the invoking user, then exit. The agent
// launches this in the user session when the bridge gate is OFF but crash-leftover ShowBanner
// markers exist (no bridge will ever start to run its own startup restore) - the restorer of
// last resort for the fail-open invariant.
//
// ACTIONABLE BUTTONS (docs/ADR-toasts.md 11, built 2026-10-07): a forwarded toast's buttons and its
// default click travel to dom0 as freedesktop actions (bridge-generated keys "default"/"bN", the
// buttons' labels), and the proxy's ActionInvoked{id, action} reply is carried out in the guest the
// way the shell would have: a protocol action launches its URI (ShellExecute as the user), a Win32
// COM-activator action CoCreates the sender's registered ToastActivatorCLSID and calls
// INotificationActivationCallback::Activate(aumid, arguments, no inputs). The classifier's row 4
// (real-choice buttons) therefore no longer means "window" by itself: toastactions.h decides from
// the XML AND the sender whether every banner button can be carried - all or nothing, never
// half-way - and only then is the toast forwarded, with its actions. Packaged (UWP) activation,
// background activation, inputs, snooze and time-critical scenarios stay on the window path. When
// a click's activation fails in the guest, the toast's hold record turns `window` (the agent
// reopens the banner if it is still displayed) and, if no banner was there to reopen, the user is
// told through a dom0 error notice. Each click runs in a short-lived child process of this exe
// (--act-exec, internal) that the bridge terminates at its bound. --resolve-activator /
// --invoke-activator are the in-guest instruments for the activation path (the dom0 click itself
// needs a human).
//
// Wire protocol: see tools/notify-proxy/NotifyClient.cs (verified against
// qubes-notification-proxy v1.1.2) - u32 LE version handshake (server speaks first), then
// u32-LE-length-prefixed bincode-1.x fixint LE frames. The encoder here is that file's
// EncodeMessage ported to C++; replies: 0=Id 1=DBusError 2=UnknownError 3=Dismissed
// 4=ActionInvoked 5=ServerRestart.
//
// Build mirrors tools/wgcbroker (v143, /MT, C++/WinRT from the SDK, no WDK/nuget).
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>
#include <sddl.h>       // ConvertSidToStringSidW
#include <aclapi.h>     // GetSecurityInfo - the pipe-failure record's owner (--stdio --ack-deletes)
#include <wtsapi32.h>   // WTSQuerySessionInformation - who owns the interactive session
#pragma comment(lib, "wtsapi32.lib")   // linked here rather than in the vcxproj: the one call site
                                       // is NotifyHandoffToSession, so the dependency stays with it
#include <objbase.h>    // CoCreateInstance / CoInitializeEx (WIN32_LEAN_AND_MEAN leaves it out)
#include <shellapi.h>   // ShellExecuteExW - a protocol action's URI launch (WIN32_LEAN_AND_MEAN leaves it out)
// The shell headers declare the shell's IUserNotification coclass as a GLOBAL `UserNotification` - <shobjidl.h> and, measured
// in CI 37539314129, <shobjidl_core.h> too - which is ambiguous with winrt::Windows::UI::Notifications::UserNotification (C2872).
// So this file names the WinRT type through WinUserNotification (below), never unqualified.
#include <shobjidl_core.h>   // IShellLinkW / IPersistFile - the Start-menu shortcut that names a toast activator
#include <propsys.h>    // IPropertyStore - System.AppUserModel.ID / ToastActivatorCLSID on that shortcut
#include <shlobj_core.h>     // SHGetFolderPathW(CSIDL_PROGRAMS / CSIDL_COMMON_PROGRAMS)
#include <NotificationActivationCallback.h>   // INotificationActivationCallback - the shell's own activation call
#pragma comment(lib, "shell32.lib")    // ShellExecuteExW, SHGetFolderPathW
#pragma comment(lib, "ole32.lib")      // CoCreateInstance / PropVariantClear / CLSIDFromString
#include <wincrypt.h>   // CryptoAPI SHA-1 (TraceLogging provider name -> GUID hash)
#include <wmistr.h>     // WNODE_HEADER (evntrace.h prerequisite)
#include <evntrace.h>   // StartTrace/EnableTraceEx2/OpenTrace/ProcessTrace (real-time ETW)
#include <evntcons.h>   // EVENT_RECORD consumer definitions
#include <tdh.h>        // TdhGetEventInformation/TdhFormatProperty (self-describing decode)
#include <winrt/base.h>
#include <winrt/Windows.Foundation.h>
#include <winrt/Windows.Foundation.Collections.h>
#include <winrt/Windows.ApplicationModel.h>
#include <winrt/Windows.UI.Notifications.h>
#include <winrt/Windows.UI.Notifications.Management.h>
#include <string>
#include <unordered_set>
#include <unordered_map>
#include <vector>
#include <deque>
#include <memory>       // shared_ptr: the activator lookup's hand-off outlives whichever thread finishes last
#include <algorithm>    // stable_sort: id-bearing signal candidates first (EtwTierLookup)
#include <cstdio>
#include <cstdarg>
#include "toastclassify.h"   // P3b pure decision-table classifier (P3a logs its verdicts)
#include "toastactions.h"    // the actionable-buttons route's pure rules: action list, table, dispatch, failure choice
#include "qtb_shared.h"      // shared with etwproxy.exe: log/BLog, wire contract, CsGuard,
                             // EtwOpen/EtwBufferCb/EtwProcessTraceThread (pure Win32 only -
                             // NOTHING GUI-adjacent may move into that header)
#include "../../agent/gui-agent/notifyerr.h"   // secondary error route: policy core shared with
#include "../../agent/gui-agent/errbox.h"       // the error window when dom0 cannot be told (docs/ADR-supervision.md 6)
                                                // the agent (wgcbroker_ipc.h include convention)
#include "../../agent/gui-agent/notifytexts.h" // this helper's own notification texts, as rows the
                                                // agent's offline render test holds to the rules
#include "../../agent/gui-agent/modver.h"      // this image's file version: the technical line's "build"
#include "../../agent/gui-agent/toastident.h"  // the toast-hold contract: identity normalization/hashes
                                                // + the per-notification record ring the agent reads

#pragma comment(lib, "user32.lib")
#pragma comment(lib, "gdi32.lib")
#pragma comment(lib, "advapi32.lib")
#pragma comment(lib, "tdh.lib")       // in-box Windows SDK (TDH event decoding) - no WDK/nuget
#pragma comment(lib, "windowsapp.lib")
#pragma comment(lib, "version.lib")     // GetFileVersionInfoW / VerQueryValueW: BLogBirth's own FILEVERSION

using namespace winrt;
using namespace winrt::Windows::UI::Notifications;
using namespace winrt::Windows::UI::Notifications::Management;
using WinUserNotification = winrt::Windows::UI::Notifications::UserNotification;   // see the shell-header note above

static HANDLE g_agent = nullptr;
static DWORD  g_agentPid = 0;
// The launching agent life's token (--life, main.c QerrLifeToken): the fourth field of every exit-reason record, so the
// agent's 60 s check takes a record only from a bridge its own life launched (second bridge audit, notifhost-8). 0 when
// the bridge was started without it.
static unsigned long long g_agentLife = 0;
static DWORD  g_mySession = 0;
// REST-ZERO S4c (docs/DESIGN-rest-zero-capture.md C): the bridge sleeps without a timeout unless something it armed is
// due. The agent's liveness and our readiness travel by kernel objects the agent creates (main.c NotifIpcEnsure):
static HANDLE g_agentAlive = nullptr;   // --alive: a mutex the agent's main thread owns for its life - ABANDONED = died
static HANDLE g_readyEvt = nullptr;     // --ready: set once our pid is published, so the agent takes it on that wake
// 1 once the heartbeat holds our pid (BridgeMain). Before that the agent has no process to watch, so an end is told
// by this process itself: a throw by wmain's guard, a crash by BridgeStartCrashFilter (second bridge audit, notifhost-1).
static volatile LONG g_pidPublished = 0;
static wchar_t g_crashRecordPath[MAX_PATH] = {};   // the exit-reason file, resolved before any crash can need it
static HANDLE g_mainWake = nullptr;     // auto-reset: the reader / shadow threads queued work for the main loop
// THE TOAST-HOLD RECORDS (docs/ADR-toasts.md 10). --hold: a section the SYSTEM agent created and this bridge
// writes (one record per listed notification: content identity hashes + verdict + arrival tick, toastident.h),
// and an auto-reset event in the agent's main-loop wait array, set after every write - named <prefix>_hold and
// <prefix>_verdict from the --alive name <prefix>_alive (or given explicitly: --hold <section> --verdict <event>).
// <prefix>_claim (or --claim <event>): the auto-reset event the agent sets after every claim it wins for this bridge,
// in this bridge's main-loop wait - a listing on it forwards the toast the agent claimed.
// The agent holds each toast's banner window unmapped until its record's verdict - this replaced the per-AUMID
// ShowBanner=0 write.
static TH_IPC_HEADER* g_hold = nullptr;          // nullptr: no section this run (older agent) - nothing is published
static HANDLE g_holdVerdictEvt = nullptr;
static HANDLE g_holdClaimEvt = nullptr;
// The name of the section HoldOpen mapped, handed on to this process's --notify-file children (the session handoff's,
// the deferred drain's): a one-shot reads the agent's going-down copy in that header right before it shows a guest
// window (E3-F6). Empty: no section, and no child gets one.
static std::wstring g_holdName;
// The dom0 connection state. Defined up here (not with the pipe plumbing below) because the shadow worker's verdict
// consults it: a `bridge` verdict while dom0 is unreachable must not hold a banner that nobody will forward.
static volatile LONG g_connDead = 1;
// A verdict thread's word that a toast it routed `bridge` went window only because dom0 is unreachable (Opus audit F3):
// the main loop takes it as a need for the connection (needConn), woken by g_mainWake.
static volatile LONG g_needConnX = 0;
// THE LISTING'S PUSH SOURCES besides NotificationChanged (rest-zero S4c). Measured 2026-10-01 on 26100.1742:
// NotificationChanged throws for this unpackaged process, and the notification platform does NOT write its database
// when a toast arrives (wpndatabase.db-wal untouched across 10 toasts), so the WAL watcher never fires for them - while
// the ETW tier's proxy delivered every toast's records within the second (Jev: ETW push 0.73). Each hit sets its flag and
// the main loop's wake; the loop lists, and retries a listing that found nothing new (bounded).
// The WAL watcher does NOT trigger a listing: a listing makes the platform touch its own database (wpndatabase.db-wal/-shm),
// so a watcher-triggered listing can re-trigger itself. Measured 2026-10-01 (rz2, w11-ds) with both triggers: in the 60 s
// from 30 s after a 10-toast burst this process switched 9358 times (one thread 8600); before the burst, 0-5 a minute.
static volatile LONG g_etwHit = 0;      // an ETW record naming an AUMID but NO id arrived (only while g_etwIdsSeen is 0)
// THE LISTING IS TRIGGERED BY A NOTIFICATION ID THE BRIDGE HAS NOT SEEN, not by every record (2026-10-01, w11-ds). A
// listing costs 60-400 ms and works a system thread in this process hundreds of times (a process that merely holds a
// listener woke 0 times while ours woke 9889 times in 20 s); after a 10-toast burst every record of the ~90 s tail named a
// toast already listed, or none, and each cost a listing plus two retries (~45 in 85 s, all new=0). Every toast's arrival
// carries its own id in 5+ events (ETW dump of a burst: NotificationLifetimeActivity, ProcessNewNotificationActivity,
// ToastInfo, ...; the same numbers as the listener's ids). So an id-bearing record queues its id and wakes the main loop,
// which lists only if one of them is not in `seen`; an id-less record triggers only until the first id ever arrives (a
// platform that sends no ids keeps listing on every record). Jev: this rule 0.97 over the alternatives.
static volatile LONG g_etwIdsSeen = 0;  // an ETW record carrying a notification id has arrived in this bridge's life
static SRWLOCK g_etwIdLock = SRWLOCK_INIT;
static std::vector<uint32_t> g_etwIds;  // ids from ETW records since the main loop last looked (bounded)
// A wake that asks for a listing (a verdict landed, a dismissal to apply, the push source or the connection changed).
// The ETW thread's wake does NOT: the main loop decides from the queued ids.
static volatile LONG g_listWanted = 0;
// A verdict landed (VerdictStorePut). The main loop sends the toasts that waited for it from what their listing kept,
// without listing again (owner 2026-12-03: «send it immediately when the verdict arrives»); it lists only when no kept
// toast has its answer.
static volatile LONG g_verdictWake = 0;

// Agent-liveness check - a BACKUP only. The agent's shutdown writes the ProgramData stop file
// (NotifBridgeRequestStop), which the main loop polls every pass; THAT is the primary channel.
// The SYNCHRONIZE handle is the cheap path but OpenProcess(SYNCHRONIZE) on the SYSTEM gui-agent
// is DENIED to this limited user token, so g_agent is normally NULL and this probe does the work.
//
// It MUST be snapshot-free. The previous implementation called CreateToolhelp32Snapshot(
// TH32CS_SNAPPROCESS) - a whole-process-table walk - on the sole worker thread every 5 s;
// bisected (2026-09-05) as the forward->dismiss regression: its variable, heavyweight latency,
// landing inside a 3-forward burst (reader thread busy, dom0 round-trips in flight), intermittently
// pushed one loop iteration past the agent supervisor's 15 s stale-heartbeat deadline, and the
// supervisor then TERMINATED the still-alive bridge via schtasks /delete (artifact-free: no WER,
// no unhandled fault, Task=Running - exactly what was observed; full PageHeap caught nothing,
// which itself argues against in-process heap corruption).
//
// OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION) + GetExitCodeProcess is a fixed-cost,
// non-allocating, non-walking probe. PROCESS_QUERY_LIMITED_INFORMATION is grantable to this
// limited token for the SYSTEM agent where SYNCHRONIZE is not (that access right exists precisely
// for cross-context liveness/name queries). EVERY failure path returns "alive" (fail-open) so the
// probe can never trigger a spurious exit; a reused PID reads as alive and is caught by the stop
// file / session-change instead. Throttled to 30 s - it is only a backup, so infrequent is fine.
static bool AgentGone()
{
    if (g_agent) return WaitForSingleObject(g_agent, 0) == WAIT_OBJECT_0;
    if (!g_agentPid) return false;
    static ULONGLONG next = 0;
    static bool gone = false;
    ULONGLONG now = GetTickCount64();
    if (gone || now < next) return gone;
    next = now + 30000;
    HANDLE h = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, g_agentPid);
    if (!h) return false;                     // cannot query (denied/failed) - assume alive
    DWORD ec = STILL_ACTIVE;
    BOOL ok = GetExitCodeProcess(h, &ec);
    CloseHandle(h);
    if (!ok) return false;                    // cannot tell - assume alive
    gone = (ec != STILL_ACTIVE);
    return gone;
}

struct ToastWin { HWND hwnd; std::wstring title, body; ULONGLONG dieAt; };
static std::deque<ToastWin*> g_wins;

static LRESULT CALLBACK ToastProc(HWND h, UINT m, WPARAM w, LPARAM l)
{
    ToastWin* tw = (ToastWin*)GetWindowLongPtrW(h, GWLP_USERDATA);
    switch (m) {
    case WM_PAINT: {
        PAINTSTRUCT ps; HDC dc = BeginPaint(h, &ps);
        RECT rc; GetClientRect(h, &rc);
        HBRUSH bg = CreateSolidBrush(RGB(0x20, 0x20, 0x20));
        FillRect(dc, &rc, bg); DeleteObject(bg);
        SetBkMode(dc, TRANSPARENT); SetTextColor(dc, RGB(0xF0, 0xF0, 0xF0));
        if (tw) {
            HFONT bold = CreateFontW(22, 0, 0, 0, FW_BOLD, 0, 0, 0, DEFAULT_CHARSET,
                OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS, CLEARTYPE_QUALITY, VARIABLE_PITCH, L"Segoe UI");
            HFONT norm = CreateFontW(18, 0, 0, 0, FW_NORMAL, 0, 0, 0, DEFAULT_CHARSET,
                OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS, CLEARTYPE_QUALITY, VARIABLE_PITCH, L"Segoe UI");
            RECT tr = { 14, 12, rc.right - 14, 44 };
            HGDIOBJ old = SelectObject(dc, bold);
            DrawTextW(dc, tw->title.c_str(), -1, &tr, DT_LEFT | DT_END_ELLIPSIS | DT_SINGLELINE);
            SelectObject(dc, norm);
            RECT br = { 14, 48, rc.right - 14, rc.bottom - 12 };
            DrawTextW(dc, tw->body.c_str(), -1, &br, DT_LEFT | DT_WORDBREAK | DT_END_ELLIPSIS);
            SelectObject(dc, old); DeleteObject(bold); DeleteObject(norm);
        }
        EndPaint(h, &ps); return 0;
    }
    case WM_LBUTTONUP: DestroyWindow(h); return 0;   // click to dismiss
    case WM_NCDESTROY:
        if (tw) { for (auto it = g_wins.begin(); it != g_wins.end(); ++it) if (*it == tw) { g_wins.erase(it); break; } delete tw; }
        return 0;
    }
    return DefWindowProcW(h, m, w, l);
}

static void ShowToast(std::wstring const& title, std::wstring const& body)
{
    static const wchar_t* cls = L"QwtToastHost";
    static bool reg = false;
    if (!reg) {
        WNDCLASSW wc{}; wc.lpfnWndProc = ToastProc; wc.hInstance = GetModuleHandleW(nullptr);
        wc.lpszClassName = cls; wc.hCursor = LoadCursor(nullptr, IDC_ARROW);
        wc.hbrBackground = (HBRUSH)GetStockObject(BLACK_BRUSH);
        RegisterClassW(&wc); reg = true;
    }
    int W = 400, H = 130, margin = 24;
    int sw = GetSystemMetrics(SM_CXSCREEN), sh = GetSystemMetrics(SM_CYSCREEN);
    // stack toward the bottom-right, above any already-open toast windows
    int y = sh - H - margin - (int)g_wins.size() * (H + 12);
    // Override-redirect + unmovable, toast-like (owner request): a bare WS_POPUP with no caption
    // is classified override-redirect by the agent (IsPopup), so dom0 maps it borderless and the
    // user cannot drag it. It is a plain GDI window (has a redirection surface), so it is captured
    // by the normal slice OR by the broker (unlike shell CoreWindows) - it just must not be a
    // shell CoreWindow. WS_EX_NOACTIVATE keeps focus off it (toast semantics); click dismisses.
    HWND h = CreateWindowExW(WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW, cls, L"Notification",
        WS_POPUP | WS_VISIBLE,
        sw - W - margin, y, W, H, nullptr, nullptr, GetModuleHandleW(nullptr), nullptr);
    if (!h) return;
    ToastWin* tw = new ToastWin{ h, title, body, GetTickCount64() + 12000 };
    SetWindowLongPtrW(h, GWLP_USERDATA, (LONG_PTR)tw);
    g_wins.push_back(tw);
    ShowWindow(h, SW_SHOWNA); UpdateWindow(h);
}

// The toast's text elements as the listener exposes them: text[0] -> title, text[1..] -> body joined by '\n'.
// RAW, no placeholder: the toast-hold identity (HoldPublish) must hash exactly what the banner shows, and the
// banner shows nothing for a missing title. (toastident.h folds the '\n' joins to one space, the same as the
// agent's ' '-joined UIA text blocks, so the two sides hash alike.)
static void RawTexts(WinUserNotification const& un, std::wstring& title, std::wstring& body)
{
    title.clear(); body.clear();
    try {
        auto vis = un.Notification().Visual();
        auto bind = vis.GetBinding(KnownNotificationBindings::ToastGeneric());
        if (bind) {
            auto els = bind.GetTextElements();
            uint32_t i = 0;
            for (auto const& e : els) { if (i == 0) title = e.Text().c_str(); else { if (!body.empty()) body += L"\n"; body += e.Text().c_str(); } i++; }
        }
    } catch (...) {}
}

static std::wstring FirstTexts(WinUserNotification const& un)
{
    std::wstring title, body;
    RawTexts(un, title, body);
    if (title.empty()) title = L"Notification";
    return title + L"\x1f" + body;   // 0x1f separates title from body
}

// ==================== bridge mode (DESIGN-toast-bridge.md phase A0) ====================

// StateDir / QwtLogDir / Utf8 / g_logName / g_logDirOverride / BLog / BridgeCrashFilter:
// MOVED to qtb_shared.h (2026-09-05 console split) - shared verbatim with etwproxy.exe.

// --- config -------------------------------------------------------------------------------

// DEFAULT allowlist - the conservative seed used when NotifyBridgeAllow is unset. The
// classification IS the list, and fail-open protects UNKNOWN apps but NOT a wrongly-listed one
// (a mis-listed real-choice app would be suppressed-and-lossy), so every default entry must be
// an app whose toasts are reliably INFORMATIONAL (click-to-open or dismiss-only) - never a real
// choice. Exact AUMID match (case-insensitive), so these are the packaged apps' PFN!AppId and
// the well-known system pseudo-AUMIDs. Stock on Win10/11; an app that is not installed simply
// never fires (harmless). Verify/extend per real guest with `notifhost --dump-aumids`.
//
// DELIBERATELY EXCLUDED (real choice -> MUST stay on the window path, do NOT add):
//   Windows.SystemToast.WindowsUpdate.Notification  (Restart now / Pick a time)
//   Microsoft.YourPhone_8wekyb3d8bbwe!App           (Phone Link quick-reply text box)
//   *.Outlook / Calendar / reminder senders          (Snooze + interval selection)
//   Microsoft.Windows.Explorer                       (the catch-all shell sender; also the
//                                                     acceptance control for a real-choice toast)
//   Windows.SystemToast.SecurityAndMaintenance       (UAC "Click to restart this computer": the click IS
//                                                     the action - WINDOW_ONLY below, owner 2026-10-02)
static const wchar_t* const DEFAULT_ALLOW[] = {
    L"Microsoft.ScreenSketch_8wekyb3d8bbwe!App",       // Snipping Tool: "screenshot saved" (open)
    L"Microsoft.WindowsCamera_8wekyb3d8bbwe!App",      // Camera: photo/video saved
    L"Microsoft.Windows.Photos_8wekyb3d8bbwe!App",     // Photos: import / edit complete
    L"Windows.SystemToast.BackupReminder",             // "back up your files" status
};

// WINDOW-ONLY apps: never bridged, whatever the allowlist (compiled or NotifyBridgeAllow) or the per-toast classifier says.
// Owner 2026-10-02: "UAC warning 'click to restart this computer' is actionable" - "we need to pump it through actionable
// toast (o-r) way bypassing the bridge". The bridge's dom0 notifications carry no action (it sends none, and nothing here
// would turn a dom0 click into the toast's activation), so a toast whose click IS its action has to stay the guest's own
// banner, captured as an override-redirect window in dom0, where the click reaches the guest. The classifier cannot tell:
// the UAC warning has no buttons, only a launch= target, which its table calls informational (row 6). Security and
// Maintenance raises it, and its other toasts are action prompts too (turn something on, restart, fix something).
static const wchar_t* const WINDOW_ONLY[] = {
    L"Windows.SystemToast.SecurityAndMaintenance",
};
static bool WindowOnly(std::wstring const& aumid)
{
    for (const wchar_t* a : WINDOW_ONLY) if (_wcsicmp(a, aumid.c_str()) == 0) return true;
    return false;
}

// Allowlist of AUMIDs whose toasts are bridged: REG_MULTI_SZ "NotifyBridgeAllow" under the
// gui-agent's config key. If the value is set (non-empty) it is authoritative; if it is ABSENT
// the conservative DEFAULT_ALLOW seed is used (so the bridge does something sensible out of the
// box when gated on). To bridge NOTHING, use service.legacy-toasts / disable notify-bridge -
// those are the "no bridge" controls; the allowlist is "which apps", not the on/off switch.
static std::vector<std::wstring> ReadAllowlist()
{
    std::vector<std::wstring> out;
    HKEY k;
    if (!RegOpenKeyExW(HKEY_LOCAL_MACHINE, L"SOFTWARE\\Invisible Things Lab\\Qubes Tools\\gui-agent",
                       0, KEY_READ | KEY_WOW64_64KEY, &k))
    {
        DWORD type = 0, cb = 0;
        if (!RegQueryValueExW(k, L"NotifyBridgeAllow", nullptr, &type, nullptr, &cb) &&
            type == REG_MULTI_SZ && cb > 2)
        {
            std::vector<wchar_t> buf(cb / sizeof(wchar_t) + 2, 0);
            if (!RegQueryValueExW(k, L"NotifyBridgeAllow", nullptr, &type, (BYTE*)buf.data(), &cb))
                for (const wchar_t* p = buf.data(); *p; p += wcslen(p) + 1)
                    out.emplace_back(p);
        }
        RegCloseKey(k);
    }
    if (out.empty())
    {
        for (const wchar_t* a : DEFAULT_ALLOW) out.emplace_back(a);
        BLog(L"allowlist unset - using the compiled DEFAULT_ALLOW seed (%u apps)", (UINT)out.size());
    }
    return out;
}

// Seed the per-user listener consent ONLY when it has never been set (same value the Settings
// toggle writes; proven sufficient for an unpackaged reader on this guest). An
// explicit value - crucially "Deny" - is the user's decision and is left untouched: re-seeding
// Allow over a Deny would (a) override a user who deliberately turned notification access off
// and (b) defeat the fail-open selftest, since the launch itself would re-grant. An explicit Deny is then acted on by
// BridgeMain's own reading, before the access check (docs/ADR-toasts.md 12): the bridge stands down WITHOUT having
// suppressed anything (fail-open).
static void EnsureConsent()
{
    HKEY k;
    if (RegCreateKeyExW(HKEY_CURRENT_USER,
        L"Software\\Microsoft\\Windows\\CurrentVersion\\CapabilityAccessManager\\ConsentStore\\userNotificationListener",
        0, nullptr, 0, KEY_READ | KEY_SET_VALUE, nullptr, &k, nullptr))
        return;
    wchar_t cur[16] = { 0 }; DWORD cb = sizeof(cur), type = 0;
    LONG r = RegQueryValueExW(k, L"Value", nullptr, &type, (BYTE*)cur, &cb);
    if (r != ERROR_SUCCESS || type != REG_SZ || cur[0] == 0)   // ABSENT/empty only - never over an explicit value
    {
        RegSetValueExW(k, L"Value", 0, REG_SZ, (const BYTE*)L"Allow", 6 * sizeof(wchar_t));
        BLog(L"consent seeded Allow (was unset)");
    }
    else if (_wcsicmp(cur, L"Allow") != 0)
        BLog(L"consent is '%s' (explicit) - respecting it, not re-seeding", cur);
    RegCloseKey(k);
}

// WHAT DENIES THE LISTENER, read at the refusal (notifytexts.h: the listener-denied-* rows, one per answer, each
// naming its fix). The order is the one that decides: a policy - group policy or device management, the same
// setting, LetAppsAccessNotifications 2 = Force Deny - overrides both consent toggles, and the device toggle
// overrides the user's. Nothing denying is the refusal no setting explains: a bug to report. `readout` gets every
// value read ("unset" where there is none) for the FATAL line, so a field log shows what the notice rested on.
static const char* ListenerDenialReason(std::wstring& readout)
{
    static const wchar_t kConsent[] =
        L"Software\\Microsoft\\Windows\\CurrentVersion\\CapabilityAccessManager\\ConsentStore\\userNotificationListener";
    auto policy = [](const wchar_t* sub, DWORD* v) {
        DWORD cb = sizeof(*v);
        return RegGetValueW(HKEY_LOCAL_MACHINE, sub, L"LetAppsAccessNotifications", RRF_RT_REG_DWORD, nullptr, v,
                            &cb) == ERROR_SUCCESS;
    };
    auto consent = [](HKEY root, wchar_t (&v)[16]) {
        DWORD cb = sizeof(v);
        return RegGetValueW(root, kConsent, L"Value", RRF_RT_REG_SZ, nullptr, v, &cb) == ERROR_SUCCESS;
    };
    DWORD gpo = 0, mdm = 0;
    wchar_t dev[16] = { 0 }, usr[16] = { 0 };
    const bool hasGpo = policy(L"SOFTWARE\\Policies\\Microsoft\\Windows\\AppPrivacy", &gpo);
    const bool hasMdm = policy(L"SOFTWARE\\Microsoft\\PolicyManager\\current\\device\\Privacy", &mdm);
    const bool hasDev = consent(HKEY_LOCAL_MACHINE, dev);
    const bool hasUsr = consent(HKEY_CURRENT_USER, usr);
    readout = L"policy=" + (hasGpo ? std::to_wstring(gpo) : std::wstring(L"unset")) +
              L" mdm=" + (hasMdm ? std::to_wstring(mdm) : std::wstring(L"unset")) +
              L" device=" + (hasDev ? std::wstring(dev) : std::wstring(L"unset")) +
              L" user=" + (hasUsr ? std::wstring(usr) : std::wstring(L"unset"));
    if ((hasGpo && gpo == 2) || (hasMdm && mdm == 2)) return "listener-denied-policy";
    if (hasDev && _wcsicmp(dev, L"Deny") == 0) return "listener-denied-device";
    if (hasUsr && _wcsicmp(usr, L"Deny") == 0) return "listener-denied-user";
    return "listener-denied-unknown";
}

// --- ShowBanner lifecycle: RETIRED (docs/ADR-toasts.md 10, 2026-10-04) ------------------------
// Until 4.3.34 the bridge wrote ShowBanner=0 per AUMID (prior value recorded in a SID-scoped marker
// file, restored on every exit path and at the next start) so a forwarded toast's guest banner
// would not also map in dom0. It could not do the job: the write happened only once a toast of
// that app had forwarded, so the FIRST toast of every classifier-routed app was already on screen
// and reached dom0 twice, and it stood until the bridge exited, so a LATER interactive toast of
// the same app was shown nowhere (findings/issues.md P1). The agent now holds each toast's banner
// window unmapped until THAT toast's verdict, which it learns from the records this bridge
// publishes (the toast-hold block below). NOTHING HERE WRITES ShowBanner ANY MORE. What stays is
// BannerRestoreAll: a guest upgraded from an older version may still carry its markers, and the
// user's ShowBanner values they record are restored exactly as before (startup sweep, exit path,
// the agent's gate-off --restore-banners one-shot).
//
// Markers are SID-scoped. HKCU is per-user but %ProgramData% is machine-wide, so a marker from
// user A must never be restored into user B's hive; the SID in the filename keeps each user's
// restore set separate (BannerRestoreAll globs only the current SID).

static ULONGLONG Fnv1a64(std::string const& s)
{
    ULONGLONG h = 1469598103934665603ULL;
    for (unsigned char c : s) { h ^= c; h *= 1099511628211ULL; }
    return h;
}

// CurrentUserSid: MOVED to qtb_shared.h (console split) - shared with etwproxy.exe.

// Marker basename glob for the current user (BannerRestoreAll).
static std::wstring MarkerPrefix()
{
    return L"\\banner-" + std::to_wstring(Fnv1a64(Utf8(CurrentUserSid()))) + L"-";
}

static std::wstring BannerKey(std::wstring const& aumid)
{
    return L"Software\\Microsoft\\Windows\\CurrentVersion\\Notifications\\Settings\\" + aumid;
}

// --- the toast-hold records (docs/ADR-toasts.md 10; agent/gui-agent/toastident.h) -------------
// One record per listed notification: the content identity the agent also computes from the banner's
// UI Automation text (TiIdentFromTexts over DisplayName / text[0] / text[1..]: hashes only, no text),
// the verdict as far as this bridge knows it (pending -> bridge/window), the arrival tick. Written into
// the section the agent created (--hold) and announced with a SetEvent on the agent's verdict event
// (--verdict) - the agent's main loop waits on it; nothing polls on either side. Without --hold (an
// older agent) nothing is published and the agent maps banners as before. A section that cannot be opened
// means no records this run: the agent shows every banner it cannot decide.

static void HoldOpen(const wchar_t* name)
{
    HANDLE m = OpenFileMappingW(FILE_MAP_READ | FILE_MAP_WRITE, FALSE, name);
    if (!m) { BLog(L"HOLD section %s not opened (%lu), banners are not held this run", name, GetLastError()); return; }
    void* base = MapViewOfFile(m, FILE_MAP_READ | FILE_MAP_WRITE, 0, 0, 0);
    CloseHandle(m);   // the view keeps the section alive
    if (!base) { BLog(L"HOLD section %s not mapped (%lu)", name, GetLastError()); return; }
    if (!ThIpcValid((TH_IPC_HEADER*)base)) { BLog(L"HOLD section %s carries no valid header (mixed install?) - ignored", name); UnmapViewOfFile(base); return; }
    g_hold = (TH_IPC_HEADER*)base;
    g_holdName = name;
}

static void HoldSignal() { if (g_holdVerdictEvt) SetEvent(g_holdVerdictEvt); }

static LONG g_holdSeqFloor = 0;   // the ring's last sequence at HoldStart: records above it are this instance's

// No --hold means an older agent (a mixed install?): nothing is held for this bridge's verdicts.
static void HoldStart()
{
    if (!g_hold) { BLog(L"HOLD no --hold section from the agent, banners are not held this run"); return; }
    g_hold->BridgeStartTick = GetTickCount64();
    g_holdSeqFloor = TI_LOAD32(&g_hold->NextSeq);   // a record at or below it is an earlier instance's (HoldBridgeRecords)
    TI_STORE32(&g_hold->BridgeAlive, 1);
    HoldSignal();
    BLog(L"HOLD records live (%d slots) - the agent holds each toast's banner until its record's verdict", (int)TH_IPC_RECORDS);
}

static void HoldStop()
{
    if (!g_hold) return;
    TI_STORE32(&g_hold->BridgeAlive, 0);
    HoldSignal();
}

static const wchar_t* HoldVerdictName(LONG v)
{
    return v == TH_VERDICT_BRIDGE ? L"bridge" : v == TH_VERDICT_WINDOW ? L"window"
         : v == TH_VERDICT_FORWARDED ? L"forwarded" : L"pending";
}

// The agent's display mode (docs/ADR-toasts.md 10): TRUE in seamless mode, where the hold exists. In non-seamless/
// fullscreen mode the guest draws its banner inside the one desktop window and nothing can withhold it - forwarding a
// toast would show it twice - so every toast takes the window path while this is FALSE. Without a section (older
// agent) the mode is unknown and routing is as before.
static bool HoldSeamless()
{
    return !g_hold || TI_LOAD32(&g_hold->Seamless) != 0;
}

// SEAMLESS MODE, SESSION GOING DOWN (docs/ADR-supervision.md item 2b, by mode): this process starts nothing of its own -
// no click child, no relay, no deferred drain, no notice. The agent copies its end-session latch into the header because
// this process runs as the user and cannot open the SYSTEM-only one. Without a section (older agent) it is unknown, and
// launches go on as before.
static bool HoldSeamlessGoingDown()
{
    return g_hold && TI_LOAD32(&g_hold->Seamless) != 0 && TI_LOAD32(&g_hold->GoingDown) != 0;
}

// Any thread. onlyIfPending: the bridge's CLAIM pending -> verdict (one compare-exchange, no clock; ADR-toasts 13, "Claim,
// no timer") - the agent makes the same compare-exchange from its side, and the winner decides. false: the listing's later
// word on a record it owns (forwarded on dom0's ack, window when the forward is given up). Returns the verdict the record
// holds after the call - TH_VERDICT_NONE without a section or when the record left the ring. *seqOut (optional): its
// sequence, for the agent-mark read-back (ADR-toasts 11).
static LONG HoldVerdictSeq(uint32_t id, LONG verdict, bool onlyIfPending, LONG* seqOut, bool* wroteOut = nullptr)
{
    LONG seq = 0, held = TH_VERDICT_NONE;
    if (seqOut) *seqOut = 0;
    if (wroteOut) *wroteOut = false;
    if (!g_hold) return TH_VERDICT_NONE;
    const bool wrote = ThIpcSetVerdictSeq(g_hold, id, verdict, onlyIfPending ? TRUE : FALSE, &seq, &held) != FALSE;
    if (seqOut) *seqOut = seq;
    if (wroteOut) *wroteOut = wrote;   // this call made the move
    if (held == TH_VERDICT_NONE) return TH_VERDICT_NONE;
    if (wrote) HoldSignal();
    BLog(L"HOLD id=%u verdict=%s%s", id, HoldVerdictName(held),
         !onlyIfPending ? L"" : wrote ? L" (claim won by the bridge, was pending)"
                                      : L" (claim lost: the record was already decided, the winner's verdict stands)");
    return held;
}

static void HoldVerdict(uint32_t id, LONG verdict, bool onlyIfPending)
{
    HoldVerdictSeq(id, verdict, onlyIfPending, nullptr);
}

// The agent's word on a record (TH_AGENT_SHOWN: it maps a banner showing this toast); none without a section.
static LONG HoldAgentState(LONG seq)
{
    return g_hold ? ThIpcAgentState(g_hold, seq) : TH_AGENT_NONE;
}

// The records that read `bridge` now: toasts held for dom0 by this bridge's claim or the agent's (Opus audit F2).
// settle (a cannot-forward end): turn each of them window by its own sequence (a slot republished meanwhile is left
// alone), so the agent shows any banner still up at once rather than at this process's exit - and every PENDING one
// too: between this end and the exit (the bounded joins below the loop, seconds) a banner that ends undecided would be
// claimed for this bridge by the agent and shown nowhere. A record the agent claimed because its banner had ENDED has no
// banner left to show, and this side cannot tell it from one still up: each `bridge` record settled is named at WARN by
// id (the end's one ERROR is the cannot-forward line), so a toast shown nowhere can be traced. Returns the `bridge`
// count read, or the count settled.
// ONLY THIS INSTANCE'S LIVE RECORDS (Opus audit of 6b680299, N5): HoldStart does not wipe the ring, so a record at or
// below g_holdSeqFloor is an earlier instance's (the agent reads those as window already), one flagged GONE left the
// listing, and one past TH_RECORD_TTL_MS outlived any hold - none of them is a toast waiting for this bridge.
static unsigned HoldBridgeRecords(bool settle)
{
    unsigned n = 0;
    if (!g_hold) return 0;
    const ULONGLONG now = GetTickCount64();
    for (int i = 0; i < TH_IPC_RECORDS; i++)
    {
        TH_IPC_RECORD r;
        if (!ThIpcRead(g_hold, i, &r)) continue;
        if (r.Seq <= g_holdSeqFloor || (r.Flags & TH_REC_FLAG_GONE) ||
            (r.ArrivalTick <= now && now - r.ArrivalTick >= TH_RECORD_TTL_MS)) continue;
        if (r.Verdict != TH_VERDICT_BRIDGE && !(settle && r.Verdict == TH_VERDICT_PENDING)) continue;
        if (!settle) { ++n; continue; }
        // A lost compare-exchange is the agent's move in between (pending -> bridge at a banner's end): retried once from
        // the verdict it returned, and said, so no record is left `bridge` unnamed (N6).
        LONG from = r.Verdict;
        BOOL won = FALSE;
        LONG held = ThIpcClaimSeq(g_hold, r.Seq, from, TH_VERDICT_WINDOW, &won);
        if (!won && held == TH_VERDICT_BRIDGE && from == TH_VERDICT_PENDING)
        {
            BLog(L"HOLD id=%u settle lost to the agent's pending->bridge claim - retried from bridge", r.NotifId);
            from = held;
            held = ThIpcClaimSeq(g_hold, r.Seq, from, TH_VERDICT_WINDOW, &won);
        }
        if (!won)
        {
            // window, forwarded or gone: decided, nothing held for dom0. Only a record still `bridge` is unshown here.
            if (held == TH_VERDICT_BRIDGE)
                BLogW(L"HOLD id=%u not settled at a cannot-forward end: the record still reads bridge after the retry - "
                      L"the agent's exit-time rule reads it window, its banner shows if it is still up", r.NotifId);
            continue;
        }
        ++n;
        if (from == TH_VERDICT_BRIDGE)
            BLogW(L"HOLD id=%u verdict=window (settled at a cannot-forward end, was bridge: its banner shows if it is still "
                  L"up; one the agent claimed after its banner ended is shown nowhere)", r.NotifId);
        else
            BLog(L"HOLD id=%u verdict=window (settled at a cannot-forward end, was pending: its banner shows)", r.NotifId);
    }
    if (n && settle) HoldSignal();
    return n;
}

// Listing thread: the verdict the newest record of `id` holds now; TH_VERDICT_NONE: no section, or not in the ring. Read only.
// *seqOut / *arrivalOut (optional): that record's sequence (0 when none) and listing tick.
static LONG HoldPeek(uint32_t id, LONG* seqOut = nullptr, ULONGLONG* arrivalOut = nullptr)
{
    LONG best = 0, v = TH_VERDICT_NONE;
    ULONGLONG arrival = 0;
    TH_IPC_RECORD r;
    if (g_hold)
        for (int i = 0; i < TH_IPC_RECORDS; i++)
            if (ThIpcRead(g_hold, i, &r) && r.NotifId == id && r.Seq > best) { best = r.Seq; v = r.Verdict; arrival = r.ArrivalTick; }
    if (seqOut) *seqOut = best;
    if (arrivalOut) *arrivalOut = arrival;
    return v;
}

// Listing thread, after a listing that completed: every ring record whose toast is no longer in the Notification Center
// (dismissed by the user, cleared, removed by its app) is marked gone, once, so the agent's no-banner scan does not claim
// it for a forward that cannot happen - toast-hold 2026-11-24 S3iii: id=15, cleared while queued at 22:45:39, was
// claimed at 22:45:42 with an ERROR saying the bridge forwards it, and nothing could be.
static void HoldMarkUnlisted(std::unordered_set<uint32_t> const& listed)
{
    TH_IPC_RECORD r;
    if (!g_hold) return;
    for (int i = 0; i < TH_IPC_RECORDS; i++)
    {
        if (!ThIpcRead(g_hold, i, &r) || (r.Flags & TH_REC_FLAG_GONE) || listed.count(r.NotifId)) continue;
        if (!ThIpcMarkGone(g_hold, i, r.Seq)) continue;
        BLog(L"HOLD id=%u seq=%ld gone from the listing (record %s)%s", r.NotifId, r.Seq, HoldVerdictName(r.Verdict),
             r.Verdict == TH_VERDICT_BRIDGE ? L": claimed for dom0 but removed before it was forwarded - not forwarded" : L"");
    }
}

// The agent's toast hold runs (it published HoldActive): it claims every toast no banner decides - at the banner's end, or
// by its no-banner scan - so the bridge waits for that word instead of giving a toast up by counting passes (ADR-toasts 13).
static bool HoldAgentWatches()
{
    return g_hold && TI_LOAD32(&g_hold->HoldActive) != 0;
}

// Listing thread only: once per notification id (a toast left unseen for a retry is listed again).
static void HoldPublish(WinUserNotification const& un, uint32_t id, std::wstring const& aumid, std::wstring const& app,
                        LONG verdict, UINT32 flags)
{
    static std::unordered_set<uint32_t> published;   // listing thread only
    if (!g_hold) return;
    static bool cleared = false;
    if (published.size() > 2048) { published.clear(); cleared = true; }   // bound
    if (!published.insert(id).second) return;
    // After a clear, an id whose record is still in the ring is not published again: a new sequence would be one the
    // agent's banner entry never marks, and its no-banner scan would claim the toast for dom0 beside the banner
    // (HOLDREPUBLISHDOUBLE). Before any clear this costs nothing and a restarted bridge publishes as it always did.
    LONG liveSeq = 0;
    if (cleared) { HoldPeek(id, &liveSeq); if (liveSeq) return; }
    std::wstring title, body;
    RawTexts(un, title, body);
    TOAST_IDENT ident;
    TiIdentFromTexts(app.c_str(), title.c_str(), body.c_str(), &ident);
    const LONG seq = ThIpcPublish(g_hold, id, flags, Fnv1a64(Utf8(aumid)), &ident, verdict, GetTickCount64());
    HoldSignal();
    // Hashes only, per field: the record is what the agent matches the banner's text against, and a
    // mismatch is diagnosed on the rig by comparing s/t/m here with the agent's QGATOASTHOLD/QGATOASTIDENT
    // lines (which field disagrees says whether it is the sender, the title or the body spelling).
    BLog(L"HOLD id=%u seq=%ld verdict=%s ident=%016llx s=%016llx t=%016llx m=%016llx flags=0x%x",
         id, seq, HoldVerdictName(verdict), (unsigned long long)ident.Combined,
         (unsigned long long)ident.Sender, (unsigned long long)ident.Title, (unsigned long long)ident.Message, flags);
}

// Restores every suppression this user's markers record. A marker found at STARTUP is positive
// evidence of a suppression gap (the previous instance died without restoring, so ShowBanner=0
// stood while nobody was forwarding); the optional out-param reports those AUMIDs so the caller
// can avoid silently baselining away a toast that fired bannerless in that gap.
static void BannerRestoreAll(std::vector<std::wstring>* restoredAumids = nullptr)
{
    // SID-scoped: restore ONLY this user's markers, never another user's HKCU state.
    std::wstring pat = StateDir() + MarkerPrefix() + L"*.prev";
    WIN32_FIND_DATAW fd;
    HANDLE fh = FindFirstFileW(pat.c_str(), &fd);
    if (fh == INVALID_HANDLE_VALUE) return;
    do {
        std::wstring marker = StateDir() + L"\\" + fd.cFileName;
        HANDLE f = CreateFileW(marker.c_str(), GENERIC_READ, FILE_SHARE_READ, nullptr,
                               OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
        if (f == INVALID_HANDLE_VALUE) continue;
        char buf[2048] = { 0 }; DWORD rd = 0;
        ReadFile(f, buf, sizeof(buf) - 1, &rd, nullptr);
        CloseHandle(f);
        // parse "aumid\nprior\n" (utf8)
        std::string s(buf, rd);
        size_t nl = s.find('\n');
        if (nl == std::string::npos) { DeleteFileW(marker.c_str()); continue; }
        std::string a8 = s.substr(0, nl);
        std::string prior = s.substr(nl + 1);
        while (!prior.empty() && (prior.back() == '\n' || prior.back() == '\r')) prior.pop_back();
        int wn = MultiByteToWideChar(CP_UTF8, 0, a8.c_str(), (int)a8.size(), nullptr, 0);
        std::wstring aumid(wn > 0 ? wn : 0, 0);
        if (wn > 0) MultiByteToWideChar(CP_UTF8, 0, a8.c_str(), (int)a8.size(), &aumid[0], wn);
        if (!aumid.empty())
        {
            if (prior == "absent")
                RegDeleteKeyValueW(HKEY_CURRENT_USER, BannerKey(aumid).c_str(), L"ShowBanner");
            else
            {
                HKEY k;
                if (!RegCreateKeyExW(HKEY_CURRENT_USER, BannerKey(aumid).c_str(), 0, nullptr, 0,
                                     KEY_SET_VALUE, nullptr, &k, nullptr))
                {
                    DWORD v = (prior == "1") ? 1 : 0;
                    RegSetValueExW(k, L"ShowBanner", 0, REG_DWORD, (const BYTE*)&v, sizeof(v));
                    RegCloseKey(k);
                }
            }
            BLog(L"ShowBanner restored (%hs) for %s", prior.c_str(), aumid.c_str());
            if (restoredAumids) restoredAumids->push_back(aumid);
        }
        DeleteFileW(marker.c_str());
    } while (FindNextFileW(fh, &fd));
    FindClose(fh);
}

// --- wire codec (ported from NotifyClient.cs, bincode 1.x fixint LE) ----------------------

// PutU32/PutU64/GetU32/GetU64: MOVED to qtb_shared.h (console split) - the same codec
// frames both the dom0 notify wire below and the proxy pipe's QTS1 frames.

// HOW LONG A FORWARDED NOTIFICATION STAYS (owner 2026-10-02: "current default timeout is too brief, consider increasing
// (and errors should stay until dismissed)"). The stock proxy hands both fields to dom0's notification daemon unchanged
// (qubes-notification-proxy lib.rs: only expire_timeout < -1 is refused; urgency becomes the freedesktop hint, no clamp).
// THE OWNER'S RULE (2026-10-06, after a forwarded reminder vanished): "errors stay. warnings are 60s. informational
// messages are 20s." An ERROR is sent with expire_timeout 0, which the freedesktop spec defines as "never expire", AND critical
// urgency, which daemons that ignore expire_timeout (GNOME) also keep until dismissed. A WARNING stays 60 s, an INFORMATIONAL
// message 20 s - a forwarded guest toast is informational. The one-shot --notify path is an error unless its caller says
// --severity warning|info: every notice it carried before the flag existed was an error, so an old caller keeps its meaning.
enum class NotifyKind { Error, Warning, Info };
static const uint32_t kInfoExpireMs = 20000;
static const uint32_t kWarningExpireMs = 60000;
// The kind as the one-shot's own command line spells it - the parse is wmain's `--severity`. Every relaunch that carries a
// notice to another instance appends it (the handoff's task, the deferral drain): an instance given none sends an error.
static const wchar_t* KindName(NotifyKind kind)
{ return kind == NotifyKind::Info ? L"info" : kind == NotifyKind::Warning ? L"warning" : L"error"; }
static const wchar_t* SeverityArg(NotifyKind kind)
{ return kind == NotifyKind::Info ? L" --severity info" : kind == NotifyKind::Warning ? L" --severity warning" : L""; }

// Message { id: u64, Notification::V1 { ... } }, framed with a u32 LE length prefix. `actions` is the
// freedesktop list as alternating key, label (toastactions.h ToastActFlatten); empty = no actions, the
// frame of every version before this one byte for byte.
static std::vector<BYTE> EncodeNotifyFrame(uint64_t seq, std::string const& summary, std::string const& body, NotifyKind kind,
                                           std::vector<std::string> const& actions)
{
    std::vector<BYTE> m;
    PutU64(m, seq);             // Message.id (echoed as `sequence` in replies)
    PutU32(m, 0);               // Notification enum tag: 0 = V1
    m.push_back(0);             // suppress_sound = false
    m.push_back(0);             // transient = false
    m.push_back(0);             // resident = false
    if (kind == NotifyKind::Error) { m.push_back(1); PutU32(m, 2); }   // urgency: Some(Critical) - variant index 2 (Low, Normal, Critical)
    else m.push_back(0);                                                // urgency: Option None
    PutU32(m, 0);               // replaces_id: 0 = new notification
    PutU64(m, summary.size()); m.insert(m.end(), summary.begin(), summary.end());
    PutU64(m, body.size());    m.insert(m.end(), body.begin(), body.end());
    ToastActPutVec(m, actions); // actions: Vec<String> - u64 count, then (u64 len + UTF-8) each; keys validated by the proxy
    m.push_back(0);             // category: Option None
    PutU32(m, kind == NotifyKind::Error ? 0u : kind == NotifyKind::Warning ? kWarningExpireMs : kInfoExpireMs);   // expire_timeout ms; 0 = never
    m.push_back(0);             // image: Option None
    std::vector<BYTE> f;
    PutU32(f, (uint32_t)m.size());
    f.insert(f.end(), m.begin(), m.end());
    return f;
}

// ==================== P3a probe: wpndatabase.db shadow classifier (MEASURE-ONLY) ==========
// NOW TIER 2 of the acquisition ladder (see the P3-ETW section below): WpnCorrelate is
// the ETW-DOWN fallback - it runs only when NO ETW signal exists for a toast (tier
// down/off, or the providers were silent for this app), and remains the floor above
// "none -> window". When a signal DOES exist, the worker instead answers it with the
// precise targeted read (WpnTargetedRead), which reuses this section's helpers
// (kWpnSelectSql, WpnOpen, WpnFirstTextW, ...). Since the 2026-09-05 proxy refactor all
// of it runs ONLY on the off-thread shadow worker (never the poll thread), and its retry
// pacing is event-driven when the WAL file-watch is armed. Nothing else in this section
// changed semantics.
// DESIGN-toast-bridge.md Phase 3 / 3.4.1. Everything in this section OBSERVES and LOGS;
// none of it may influence which toasts banner or forward - the A0 routing stays
// byte-for-byte unchanged (ShadowClassify is called before the unchanged skip/forward
// decision, writes bridge.log, and swallows every exception so it cannot even feed the poll
// loop's failStreak). Fail-open at every step, mirroring what Phase-3 ROUTING would do:
// no winsqlite3, unreadable DB, schema mismatch, WAL contention, correlation ambiguity,
// undecodable/unparseable payload => shadow verdict "window".
//
// Data source (design 3.2): %LocalAppData%\Microsoft\Windows\Notifications\wpndatabase.db,
// read-only, via the IN-BOX System32 winsqlite3.dll (ships since Win10 1803), loaded
// dynamically - zero new dependencies, matching the build rule at the top of this file.
// Expected forensics-documented shape (the schema gate is preparing kWpnSelectSql - any
// missing table/column fails the prepare):
//   Notification(Id, HandlerId, Type, Payload, Tag, "Group", ArrivalTime, ...)
//     JOIN NotificationHandler(RecordId, PrimaryId /*AUMID*/, ...) ON HandlerId = RecordId
// ArrivalTime is a UTC FILETIME int64; Payload holds the full toast XML - the only
// cross-app source of <actions>/<input>/activationType (the listener cannot see them).

struct sqlite3;
struct sqlite3_stmt;
#define WPN_SQLITE_OK            0
#define WPN_SQLITE_ROW           100
#define WPN_SQLITE_DONE          101
#define WPN_SQLITE_OPEN_READONLY 0x00000001
#define WPN_SQLITE_TRANSIENT     ((void(__cdecl*)(void*))(intptr_t)-1)

struct WpnSql
{
    HMODULE dll;
    int (__cdecl* open_v2)(const char*, sqlite3**, int, const char*);
    int (__cdecl* close_v2)(sqlite3*);
    int (__cdecl* prepare_v2)(sqlite3*, const char*, int, sqlite3_stmt**, const char**);
    int (__cdecl* step)(sqlite3_stmt*);
    int (__cdecl* finalize)(sqlite3_stmt*);
    int (__cdecl* bind_text)(sqlite3_stmt*, int, const char*, int, void(__cdecl*)(void*));
    int (__cdecl* bind_int64)(sqlite3_stmt*, int, long long);
    const void* (__cdecl* column_blob)(sqlite3_stmt*, int);
    int (__cdecl* column_bytes)(sqlite3_stmt*, int);
    long long (__cdecl* column_int64)(sqlite3_stmt*, int);
    const char* (__cdecl* errmsg)(sqlite3*);
    int (__cdecl* busy_timeout)(sqlite3*, int);
};

// Bind the sqlite subset once. System32-only load path (LOAD_LIBRARY_SEARCH_SYSTEM32) so a
// planted winsqlite3.dll next to the exe can never be picked up. NULL = no DLL / missing
// export -> every caller fails open.
static WpnSql* WpnSqlGet()
{
    static WpnSql s = {};
    static bool tried = false;
    if (tried) return s.dll ? &s : nullptr;
    tried = true;
    s.dll = LoadLibraryExW(L"winsqlite3.dll", nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32);
    if (!s.dll) return nullptr;
#define WPNSQL_BIND(f) s.f = (decltype(s.f))(void*)GetProcAddress(s.dll, "sqlite3_" #f)
    WPNSQL_BIND(open_v2); WPNSQL_BIND(close_v2); WPNSQL_BIND(prepare_v2); WPNSQL_BIND(step);
    WPNSQL_BIND(finalize); WPNSQL_BIND(bind_text); WPNSQL_BIND(bind_int64);
    WPNSQL_BIND(column_blob); WPNSQL_BIND(column_bytes); WPNSQL_BIND(column_int64);
    WPNSQL_BIND(errmsg); WPNSQL_BIND(busy_timeout);
#undef WPNSQL_BIND
    if (!(s.open_v2 && s.close_v2 && s.prepare_v2 && s.step && s.finalize && s.bind_text &&
          s.bind_int64 && s.column_blob && s.column_bytes && s.column_int64 && s.errmsg &&
          s.busy_timeout))
    { FreeLibrary(s.dll); s.dll = nullptr; return nullptr; }
    return &s;
}

// Every column Phase 3 relies on, in one SELECT - preparing it IS the schema gate.
static const char* const kWpnSelectSql =
    "SELECT n.Id, h.PrimaryId, n.ArrivalTime, n.Tag, n.\"Group\", n.Payload, n.Type "
    "FROM Notification n JOIN NotificationHandler h ON n.HandlerId = h.RecordId ";

static std::wstring WpnDbPath()
{
    wchar_t la[MAX_PATH] = { 0 };
    if (!GetEnvironmentVariableW(L"LOCALAPPDATA", la, RTL_NUMBER_OF(la))) return L"";
    return std::wstring(la) + L"\\Microsoft\\Windows\\Notifications\\wpndatabase.db";
}

// Read-only open + short busy timeout: ShellExperienceHost holds the DB in WAL mode, so a
// locked moment must stall us briefly (250 ms), never wedge the poll thread.
static sqlite3* WpnOpen(WpnSql* q, std::string* err)
{
    std::wstring p = WpnDbPath();
    if (p.empty()) { if (err) *err = "no LOCALAPPDATA"; return nullptr; }
    sqlite3* db = nullptr;
    if (q->open_v2(Utf8(p).c_str(), &db, WPN_SQLITE_OPEN_READONLY, nullptr) != WPN_SQLITE_OK)
    {
        if (err) *err = (db && q->errmsg(db)) ? q->errmsg(db) : "open failed";
        if (db) q->close_v2(db);
        return nullptr;
    }
    q->busy_timeout(db, 250);
    return db;
}

static std::string WpnColStr(WpnSql* q, sqlite3_stmt* st, int col)
{
    const void* b = q->column_blob(st, col);
    int n = b ? q->column_bytes(st, col) : 0;
    return n > 0 ? std::string((const char*)b, (size_t)n) : std::string();
}

// Payload bytes -> wide, for the correlation text match only (UTF-8 default, BOMs honored).
// toastclassify.h has its own strict decoder for the VERDICT; a miss here merely downgrades
// corr to text-mismatch, which routes fail-open anyway.
static std::wstring WpnPayloadToW(std::string const& b)
{
    if (b.size() >= 2 && (unsigned char)b[0] == 0xFF && (unsigned char)b[1] == 0xFE)
    {
        std::wstring w((b.size() - 2) / 2, 0);
        if (!w.empty()) memcpy(&w[0], b.data() + 2, w.size() * sizeof(wchar_t));
        return w;
    }
    size_t off = (b.size() >= 3 && (unsigned char)b[0] == 0xEF &&
                  (unsigned char)b[1] == 0xBB && (unsigned char)b[2] == 0xBF) ? 3 : 0;
    int wn = MultiByteToWideChar(CP_UTF8, 0, b.data() + off, (int)(b.size() - off), nullptr, 0);
    std::wstring w(wn > 0 ? (size_t)wn : 0, 0);
    if (wn > 0) MultiByteToWideChar(CP_UTF8, 0, b.data() + off, (int)(b.size() - off), &w[0], wn);
    return w;
}

static std::wstring WpnTrimW(std::wstring const& s)
{
    size_t b = s.find_first_not_of(L" \t\r\n");
    if (b == std::wstring::npos) return L"";
    size_t e = s.find_last_not_of(L" \t\r\n");
    return s.substr(b, e - b + 1);
}

static std::wstring WpnUnescapeW(std::wstring const& s)
{
    static const struct { const wchar_t* e; size_t n; wchar_t c; } T[] = {
        { L"&amp;", 5, L'&' }, { L"&lt;", 4, L'<' }, { L"&gt;", 4, L'>' },
        { L"&quot;", 6, L'"' }, { L"&apos;", 6, L'\'' },
    };
    std::wstring o; o.reserve(s.size());
    for (size_t i = 0; i < s.size(); )
    {
        bool hit = false;
        if (s[i] == L'&')
            for (auto const& t : T)
                if (s.compare(i, t.n, t.e) == 0) { o += t.c; i += t.n; hit = true; break; }
        if (!hit) o += s[i++];
    }
    return o;
}

// First <text> element's inner text - the payload-side equivalent of the listener's first
// GetTextElements entry. Lightweight scan (named entities only): a decode miss downgrades
// corr to text-mismatch, never a wrong "ok".
static std::wstring WpnFirstTextW(std::wstring const& x)
{
    size_t i = 0;
    while ((i = x.find(L"<text", i)) != std::wstring::npos)
    {
        size_t after = i + 5;
        if (after >= x.size()) return L"";
        wchar_t c = x[after];
        if (c != L' ' && c != L'\t' && c != L'\r' && c != L'\n' && c != L'/' && c != L'>')
        { i = after; continue; }                          // "<textbox..." etc: not <text>
        size_t gt = x.find(L'>', after);
        if (gt == std::wstring::npos) return L"";
        if (x[gt - 1] == L'/') { i = gt + 1; continue; }  // self-closed: no content
        size_t close = x.find(L"</text", gt + 1);
        if (close == std::wstring::npos) return L"";
        return WpnTrimW(WpnUnescapeW(x.substr(gt + 1, close - gt - 1)));
    }
    return L"";
}

struct WpnCorr
{
    const char* corr;     // ok|text-mismatch|ambiguous|notfound|schema-mismatch|
                          // no-winsqlite3|no-listener-key|db-fail (static strings)
    std::string payload;  // the correlated row's Payload bytes (only on ok/text-mismatch)
    DWORD latencyMs;      // listener event -> row in hand (or give-up), retries included
};

// Correlate one listener toast to its wpndatabase row: AUMID + ArrivalTime window + first
// <text> match (design 3.2 - the DB shares no key with the listener). Bounded WAL retry:
// a just-arrived row may still sit in the -wal, so up to kWpnAttempts attempts. Retry
// pacing is PUSH-FIRST: when walEvt (the ReadDirectoryChangesW watcher's "wpndatabase.db*
// just changed" event, see WalWatchThread) is supplied, each retry waits on IT with a
// bounded kWpnWalWaitMs timeout instead of sleeping blind; without a watcher it falls back
// to the blind kWpnRetrySleepMs sleep. Worst case ~1550 ms (3 opens at the 250 ms busy cap
// + 2 waits at 400 ms) - which since the 2026-09-05 refactor runs ONLY on the off-thread
// shadow worker, so it can no longer sum across a toast burst toward the supervisor's 15 s
// stale-heartbeat deadline (the AgentGone lesson above). ANY ambiguity biases to window:
// >1 text match, or >1 candidate row none of which text-matches.
static WpnCorr WpnCorrelate(std::wstring const& aumid, long long creationFt,
                            std::wstring const& title, uint32_t rowId, HANDLE walEvt = nullptr)
{
    const int       kWpnAttempts = 3;
    const DWORD     kWpnRetrySleepMs = 150;
    const DWORD     kWpnWalWaitMs = 400;
    const long long kWpnWindowFt = 60LL * 10000000LL;     // +/- 60 s in FILETIME ticks
    ULONGLONG t0 = GetTickCount64();
    WpnCorr r{ "notfound", std::string(), 0 };
    auto done = [&](const char* c) { r.corr = c; r.latencyMs = (DWORD)(GetTickCount64() - t0); return r; };
    static int schemaState = 0;                           // 0 unknown, 1 ok, 2 mismatch (per process)
    if (schemaState == 2) return done("schema-mismatch");
    WpnSql* q = WpnSqlGet();
    if (!q) return done("no-winsqlite3");
    if (aumid.empty() || creationFt == 0) return done("no-listener-key");
    std::string aumid8 = Utf8(aumid);
    std::wstring want = WpnTrimW(title);
    std::string sql = std::string(kWpnSelectSql) +
        "WHERE h.PrimaryId = ?1 COLLATE NOCASE AND n.Type = 'toast' "
        "AND n.ArrivalTime BETWEEN ?2 AND ?3 ORDER BY n.ArrivalTime DESC LIMIT 16";
    for (int att = 0; att < kWpnAttempts; att++)
    {
        if (att)
        {
            // Event-driven when the WAL watcher is armed (the row we are waiting for lands
            // as a -wal append, which fires walEvt), bounded so a missed change can never
            // wedge the worker; blind sleep only when no watcher exists (fail-open pacing).
            if (walEvt) WaitForSingleObject(walEvt, kWpnWalWaitMs);
            else Sleep(kWpnRetrySleepMs);
        }
        std::string err;
        sqlite3* db = WpnOpen(q, &err);
        if (!db) { r.corr = "db-fail"; continue; }        // transient lock: retry, else report
        sqlite3_stmt* st = nullptr;
        if (q->prepare_v2(db, sql.c_str(), -1, &st, nullptr) != WPN_SQLITE_OK)
        {
            // Missing table/column: THE schema gate. Permanent for this process, loud once: the shadow classifier is
            // disabled for the run and the listing fails open (every toast on the window path).
            BLog(L"WPNDB SCHEMA MISMATCH: %hs, shadow classifier off this run", q->errmsg(db));
            schemaState = 2;
            q->close_v2(db);
            return done("schema-mismatch");
        }
        schemaState = 1;
        q->bind_text(st, 1, aumid8.c_str(), -1, WPN_SQLITE_TRANSIENT);
        q->bind_int64(st, 2, creationFt - kWpnWindowFt);
        q->bind_int64(st, 3, creationFt + kWpnWindowFt);
        std::vector<std::string> rows;
        std::vector<long long> rowIds;
        int rc;
        while ((rc = q->step(st)) == WPN_SQLITE_ROW && rows.size() < 16)
        {
            rowIds.push_back(q->column_int64(st, 0));
            rows.push_back(WpnColStr(q, st, 5));
        }
        q->finalize(st);
        q->close_v2(db);
        if (rc != WPN_SQLITE_DONE && rc != WPN_SQLITE_ROW) { r.corr = "db-fail"; continue; }  // busy/IO: retry
        if (rows.empty()) { r.corr = "notfound"; continue; }                                  // -wal lag: retry
        // A KNOWN ROW ID IS THE ONLY IDENTITY here too (WPNTGTTEXTMISMATCHS3III, Mythos re-audit 2026-12-06): with an
        // earlier same-app same-title toast's row the only one committed, the title test took it as this toast's. The
        // listener's id IS this toast's row id; with it known only that row is taken, and its absence is -wal lag.
        if (rowId != 0)
        {
            for (size_t i = 0; i < rows.size(); i++)
                if (rowIds[i] == (long long)rowId) { r.payload = rows[i]; return done("ok"); }
            r.corr = "notfound";
            continue;
        }
        std::vector<size_t> match;
        for (size_t i = 0; i < rows.size(); i++)
            if (!want.empty() && WpnFirstTextW(WpnPayloadToW(rows[i])) == want) match.push_back(i);
        if (match.size() == 1) { r.payload = rows[match[0]]; return done("ok"); }
        if (match.size() > 1) return done("ambiguous");
        if (rows.size() == 1) { r.payload = rows[0]; return done("text-mismatch"); }
        return done("ambiguous");
    }
    return done(r.corr);                                  // last failure class: db-fail or notfound
}

// Compact grep-safe signal token from the classifier's static reason, e.g.
// "row3:time-critical-scenario-reminder-alarm-incomingcall".
static std::wstring WpnSignalSlug(ToastClass const& k)
{
    std::wstring s = L"row" + std::to_wstring(k.row) + L":";
    bool dash = false;
    for (const wchar_t* p = k.reason; p && *p; p++)
    {
        wchar_t c = *p;
        if (c >= L'A' && c <= L'Z') c = (wchar_t)(c + 32);
        if ((c >= L'a' && c <= L'z') || (c >= L'0' && c <= L'9')) { s += c; dash = false; }
        else if (!dash && s.back() != L':') { s += L'-'; dash = true; }
    }
    while (!s.empty() && s.back() == L'-') s.pop_back();
    return s;
}

// ==================== P3-ETW: push acquisition tier (HYBRID ladder, MEASURE-ONLY) ========
// The Phase-3 acquisition LADDER (design 10.20 - the 2026-09-05 rig verdict: the 732-event
// broadcap over these exact provider GUIDs + mask proved the notification providers emit
// {AppUserModelId, notificationId, tag, group, timing} but NEVER the <toast> payload XML,
// so ETW is a SIGNAL and wpndatabase is the payload source). Per new toast, in order:
//   tier 1  ETW signal        - push: {AUMID, notificationId (string + numeric), tag,
//           + targeted read     group, event FILETIME} captured AT SOURCE by the
//                               LEAST-PRIVILEGE --etw-proxy process (separate token, below)
//                               and pushed over a one-way pipe into an in-memory ring here.
//                               EtwTierLookup is a non-blocking ring scan returning up to 4
//                               candidate SIGNALS (never a payload); the shadow worker then
//                               answers each with ONE TARGETED wpndatabase read - primary
//                               key n.Id = notificationId (cross-checked against the signal
//                               AUMID), fallback AUMID + tag/group + eventFt-anchored
//                               arrival window - and classifies the row's payload.
//   tier 2  WpnCorrelate      - the wpndatabase.db correlate above (bounded, WAL-watch-
//                               paced retry) when NO signal exists for the toast (tier
//                               down/off/silent) - the ETW-DOWN fallback, unchanged.
//   tier 3  none              - shadow verdict "window" (today's exact behaviour).
// Every rung degrades on ANY gap - proxy not running, pipe absent/closed, no wpndb row for
// a signal, id/AUMID mismatch, ambiguity - and a bridge verdict is only ever EARNED by a
// clean acquisition: corr in {id-ok, sig-unique} on tier 1, corr=ok on tier 2.
//
// PRIVILEGE SPLIT (the 2026-09-05 refactor): the ETW consumer + TDH decode parse
// attacker-influenceable event data (any same-session process can emit events under a
// user-mode provider GUID, and provider-emitted bytes are arbitrary). That code NO LONGER
// RUNS in --bridge. It lives ONLY in `etwproxy.exe` (its own GUI-DLL-free console binary
// since the 2026-09-05 split - see etwproxy.cpp), a separate PURE-CONSUMER
// process the agent launches under the dedicated bare qubes-etwproxy account (no groups,
// no privileges - consume is authorized solely by the agent's per-session DACL grant;
// NEVER SYSTEM, never admin, never the interactive user; see DESIGN-p3-classifier-impl.md
// secs 10.10-10.19). A parser bug there buys an attacker that no-network, non-admin token
// plus a WRITE-ONLY pipe - not SYSTEM, and not this session. The IPC is one-way BY
// CONSTRUCTION: the proxy is the pipe SERVER created PIPE_ACCESS_OUTBOUND (the kernel
// refuses client->server data on the server handle), DACL admitting ONLY the bridge
// user's SID, so a compromised user-session bridge cannot drive the proxy (there is no
// channel to drive), and a compromised proxy can only push forged records into a
// MEASURE-ONLY shadow classifier whose worst outcome is a fail-open "window" verdict.
//
// HEARTBEAT-SAFE by construction (the AgentGone/CreateToolhelp32Snapshot lesson, top of
// file: variable latency in the hot loop once pushed an iteration past the supervisor's
// 15 s deadline and got the live bridge TERMINATED). The poll thread's ONLY acquisition
// work is a fixed-cost enqueue to the shadow worker; the pipe read loop blocks its own
// thread, the DB reads (WpnTargetedRead / WpnCorrelate) block the worker, and
// EtwTierLookup is a critical-section-guarded
// deque scan (the IPC thread holds that lock for a push_back only, microseconds). No
// acquisition failure can feed failStreak/FATAL: every fault parks a tier in down/dead and
// the ladder falls through.

#define ETW_STATE_OFF      0   // never armed (non-bridge modes)
#define ETW_STATE_STARTING 1
#define ETW_STATE_LIVE     2   // proxy pipe connected, records flowing into the ring
#define ETW_STATE_DOWN     3   // pipe absent/closed; IPC thread reconnect pending
#define ETW_STATE_DEAD     4   // permanent for this run (thread create failed / threw / stop)

// CsGuard + the 'QTS1' wire protocol (ETW_WIRE_* / ETW_MAX_* / kEtwProxyPipe): MOVED to
// qtb_shared.h (console split) - ONE definition now feeds this IPC client and the
// etwproxy.exe server, so the frame layout / pipe name can no longer drift apart.

struct EtwToastRec                          // one SIGNAL (design 10.20.1) - never a payload
{
    std::wstring aumid, notifId, tag, group;   // whatever the event actually carried
    uint64_t notifIdNum;                    // 0 = "does not join by id"
    long long eventFt;                      // EVENT_RECORD FILETIME (no RAW_TIMESTAMP mode)
    ULONGLONG tick;                         // receipt tick, for pruning
};

static struct
{
    bool armed = false;                     // EtwTierStart ran (bridge mode only)
    volatile LONG state = ETW_STATE_OFF;
    HANDLE thread = nullptr, stopEvt = nullptr;   // the IPC client thread
    CRITICAL_SECTION lock;                  // guards ring (valid once armed); CsGuard only
    std::deque<EtwToastRec> ring;           // newest at back; capped 64 entries / 120 s /
                                            // per-field byte caps (checked on receive)
    volatile LONG recTotal = 0, recBad = 0; // IPC records accepted / rejected
    HANDLE sigEvt = nullptr;                // auto-reset: "a frame just entered the ring" -
                                            // paces the shadow worker's bounded catch-up
                                            // over the session's 1 s FlushTimer delivery
} g_etw;

// kEtwBridgeSession (the agent-owned QubesToastBridgeEtw session name): MOVED to
// qtb_shared.h - etwproxy.exe OpenTraceW's it; nothing in THIS binary touches it anymore.
static const wchar_t* const kEtwDumpSession   = L"QubesToastEtwDump";     // owned by --dump-etw

// Candidate notification providers - since the 2026-09-05 broadcap, two are RIG-PROVEN
// signal sources on Win10 19045: {EB3540F2} Shell.NotificationController (29 AUMID hits)
// and {88CD9180} PushNotifications-Platform (5 hits) - they carry {AppUserModelId,
// notificationId, tag, group, timing}, NEVER the payload. hashName=true marks a
// TraceLogging provider whose GUID is derived from the name at runtime (the standard
// EventSource/TraceLogging name hash); if such a name is actually manifest-registered the
// hash yields a GUID nobody writes to = zero events, harmless. --dump-etw confirms per
// guest which carry the SIGNAL fields unprivileged; extend this table from its output,
// never from blog posts.
struct EtwProv { const wchar_t* name; GUID guid; bool hashName; };
static EtwProv g_etwProviders[] = {
    { L"Microsoft-Windows-PushNotifications-Platform",
      { 0x88CD9180, 0x4491, 0x4640, { 0xB5, 0x71, 0xE3, 0xBE, 0xE2, 0x52, 0x79, 0x43 } }, false },
    { L"Microsoft.Windows.Shell.NotificationController", {}, true },
    { L"Microsoft-Windows-Notifications",                {}, true },
    { L"Microsoft.Windows.Notifications.WpnCore",        {}, true },
    { L"Microsoft.Windows.Notifications.WpnApps",        {}, true },
};

// TraceLogging provider name -> GUID (the EventSource hash): SHA-1 over a fixed namespace
// GUID + the UPPERCASED provider name in UTF-16BE; the first 16 digest bytes are read the
// way .NET Guid(byte[]) reads them (Data1..Data3 little-endian) with the high nibble of
// digest byte 7 (Data3's high byte) forced to 5. SHA-1 via already-linked advapi32
// CryptoAPI - no new dependency.
static bool EtwNameToGuid(const wchar_t* name, GUID* out)
{
    static const BYTE ns[16] = { 0x48, 0x2C, 0x2D, 0xB2, 0xC3, 0x90, 0x47, 0xC8,
                                 0x87, 0xF8, 0x1A, 0x15, 0xBF, 0xC1, 0x30, 0xFB };
    std::vector<BYTE> data(ns, ns + 16);
    for (const wchar_t* p = name; *p; p++)
    {
        wchar_t c = *p;
        if (c >= L'a' && c <= L'z') c = (wchar_t)(c - 32);   // provider names are ASCII
        data.push_back((BYTE)(c >> 8));                      // UTF-16 BIG-endian
        data.push_back((BYTE)(c & 0xFF));
    }
    BYTE dig[20]; DWORD dl = sizeof(dig);
    HCRYPTPROV cp = 0; HCRYPTHASH h = 0; bool ok = false;
    if (CryptAcquireContextW(&cp, nullptr, nullptr, PROV_RSA_FULL, CRYPT_VERIFYCONTEXT))
    {
        if (CryptCreateHash(cp, CALG_SHA1, 0, 0, &h) &&
            CryptHashData(h, data.data(), (DWORD)data.size(), 0) &&
            CryptGetHashParam(h, HP_HASHVAL, dig, &dl, 0) && dl >= 16)
            ok = true;
        if (h) CryptDestroyHash(h);
        CryptReleaseContext(cp, 0);
    }
    if (!ok) return false;
    out->Data1 = (DWORD)dig[0] | ((DWORD)dig[1] << 8) | ((DWORD)dig[2] << 16) | ((DWORD)dig[3] << 24);
    out->Data2 = (USHORT)((USHORT)dig[4] | ((USHORT)dig[5] << 8));
    out->Data3 = (USHORT)((USHORT)dig[6] | ((USHORT)((dig[7] & 0x0F) | 0x50) << 8));
    memcpy(out->Data4, dig + 8, 8);
    return true;
}

static std::wstring GuidStr(GUID const& g)
{
    wchar_t b[48];
    swprintf(b, RTL_NUMBER_OF(b), L"{%08lX-%04hX-%04hX-%02X%02X-%02X%02X%02X%02X%02X%02X}",
             g.Data1, g.Data2, g.Data3, g.Data4[0], g.Data4[1], g.Data4[2], g.Data4[3],
             g.Data4[4], g.Data4[5], g.Data4[6], g.Data4[7]);
    return b;
}

static void EtwIso(long long ft, char* out /*>=40 chars*/)
{
    strcpy_s(out, 40, "?");
    FILETIME f;
    f.dwLowDateTime = (DWORD)((ULONGLONG)ft & 0xFFFFFFFFull);
    f.dwHighDateTime = (DWORD)((ULONGLONG)ft >> 32);
    SYSTEMTIME s;
    if (FileTimeToSystemTime(&f, &s))
        sprintf_s(out, 40, "%04u-%02u-%02uT%02u:%02u:%02u.%03uZ",
                  s.wYear, s.wMonth, s.wDay, s.wHour, s.wMinute, s.wSecond, s.wMilliseconds);
}

// Best-effort stop of a named session. A real-time session is KERNEL state that outlives a
// crashed process; a leftover would make StartTrace fail ERROR_ALREADY_EXISTS forever, so
// EtwSessionStart stops-by-name first, unconditionally (not-found is the normal case).
static void EtwSessionStop(const wchar_t* name)
{
    size_t cb = sizeof(EVENT_TRACE_PROPERTIES) + (wcslen(name) + 1) * sizeof(wchar_t);
    std::vector<BYTE> buf(cb, 0);
    EVENT_TRACE_PROPERTIES* p = (EVENT_TRACE_PROPERTIES*)buf.data();
    p->Wnode.BufferSize = (ULONG)cb;
    p->LoggerNameOffset = sizeof(EVENT_TRACE_PROPERTIES);
    ControlTraceW(0, name, p, EVENT_TRACE_CONTROL_STOP);
}

static ULONG EtwSessionStart(const wchar_t* name, TRACEHANDLE* out)
{
    size_t cb = sizeof(EVENT_TRACE_PROPERTIES) + (wcslen(name) + 1) * sizeof(wchar_t);
    std::vector<BYTE> buf(cb, 0);
    EVENT_TRACE_PROPERTIES* p = (EVENT_TRACE_PROPERTIES*)buf.data();
    p->Wnode.BufferSize = (ULONG)cb;
    p->Wnode.Flags = WNODE_FLAG_TRACED_GUID;
    p->Wnode.ClientContext = 1;            // QPC precision; the consumer still receives
                                           // FILETIME (no PROCESS_TRACE_MODE_RAW_TIMESTAMP)
    p->LogFileMode = EVENT_TRACE_REAL_TIME_MODE;
    p->BufferSize = 64;                    // KB/buffer - notification traffic is tiny
    // L2 FIX (design 10.20.4, the measured events=0): a real-time session delivers to
    // ProcessTrace on BUFFER FLUSH. With 64 KB buffers per CPU and ~200 B sparse
    // notification events, no buffer ever fills inside an observation window, so the
    // callback received NOTHING - while the file-mode logman capture of the SAME
    // GUIDs+mask got its 732 events because file sessions flush all buffers to the ETL
    // at stop. FlushTimer=1 forces a per-second flush => <= 1 s delivery. The agent-side
    // session start (etwproxy.c EtwCtlSessionStart) needs the SAME fix - change both.
    p->FlushTimer = 1;
    p->LoggerNameOffset = sizeof(EVENT_TRACE_PROPERTIES);
    EtwSessionStop(name);                  // reap a crashed prior run's leftover
    *out = 0;
    return StartTraceW(out, name, p);
}

// MatchAnyKeyword ~0 + TRACE_LEVEL_VERBOSE takes everything each provider offers
// (TraceLogging events often carry keyword 0, which a narrow mask would drop). Enabling a
// GUID nothing registers SUCCEEDS (events just never arrive), so a failure here is a hard
// ETW error, not "provider absent".
static int EtwEnableProviders(TRACEHANDLE session, int logMode)   // 0=BLog 1=stdout 2=both
{
    int enabled = 0;
    for (auto& pv : g_etwProviders)
    {
        GUID g = pv.guid;
        if (pv.hashName && !EtwNameToGuid(pv.name, &g))
        {
            if (logMode) printf("ETWPROV name=%ls guid=<hash-failed> enable=skip\n", pv.name);
            if (logMode != 1) BLog(L"ETW provider %s: name-hash failed - skipped", pv.name);
            continue;
        }
        ULONG rc = EnableTraceEx2(session, &g, EVENT_CONTROL_CODE_ENABLE_PROVIDER,
                                  TRACE_LEVEL_VERBOSE, ~0ULL, 0, 0, nullptr);
        // The per-provider EnableTraceEx2 RC line is the "is this token sufficient" datum
        // the rig gate greps for (Performance Log Users sufficiency, secs 10.16/10.18).
        if (logMode)
            printf("ETWPROV name=%ls guid=%ls src=%s enable=%lu\n", pv.name,
                   GuidStr(g).c_str(), pv.hashName ? "name-hash" : "manifest", rc);
        if (logMode != 1)
            BLog(L"ETW provider %s guid=%s enable=%lu", pv.name, GuidStr(g).c_str(), rc);
        if (rc == ERROR_SUCCESS) enabled++;
    }
    return enabled;
}

// g_etwBufCount / EtwBufferCb / EtwOpen: MOVED to qtb_shared.h (console split) - shared
// verbatim with etwproxy.exe (--dump-etw here still consumes through them).

// --- defensive TDH decode -----------------------------------------------------------------
// TraceLogging events are self-describing; TdhGetEventInformation handles both them and
// manifest events. We do NOT know which fields (if any) carry the payload - decode whatever
// is there into a name/value list, then harvest heuristically, and treat every failure as
// "this event carries nothing" (the ladder degrades; nothing throws past the callback).

struct EtwField { std::wstring name, value; };
struct EtwDecoded
{
    GUID provider; USHORT id; ULONG pid; long long ft;
    std::wstring eventName;
    std::vector<EtwField> fields;
    std::wstring aumid, payload, notifId;   // heuristic harvest (empty = not carried)
};

// EtwTiString: MOVED to qtb_shared.h (console split).

static bool EtwDecode(EVENT_RECORD* er, EtwDecoded* out)
{
    out->provider = er->EventHeader.ProviderId;
    out->id = er->EventHeader.EventDescriptor.Id;
    out->pid = er->EventHeader.ProcessId;
    out->ft = er->EventHeader.TimeStamp.QuadPart;    // FILETIME: no RAW_TIMESTAMP mode set
    ULONG sz = 0;
    ULONG rc = TdhGetEventInformation(er, 0, nullptr, nullptr, &sz);
    if (rc != ERROR_INSUFFICIENT_BUFFER || sz == 0 || sz > 1024 * 1024)
        return false;                                // WPP/undecodable/absurd: skip
    std::vector<BYTE> buf(sz);
    TRACE_EVENT_INFO* ti = (TRACE_EVENT_INFO*)buf.data();
    if (TdhGetEventInformation(er, 0, nullptr, ti, &sz) != ERROR_SUCCESS) return false;
    // TraceLogging carries the event name in EventNameOffset (a union member that is only
    // meaningful for DecodingSourceTlg); manifest events use Task/Opcode names.
    if ((int)ti->DecodingSource == 3 /*DecodingSourceTlg*/ && ti->EventNameOffset)
        out->eventName = EtwTiString(ti, ti->EventNameOffset);
    if (out->eventName.empty()) out->eventName = EtwTiString(ti, ti->TaskNameOffset);
    if (out->eventName.empty()) out->eventName = EtwTiString(ti, ti->OpcodeNameOffset);

    ULONG pointerSize = (er->EventHeader.Flags & EVENT_HEADER_FLAG_32_BIT_HEADER) ? 4 : 8;
    ULONG nProps = ti->TopLevelPropertyCount;
    if (nProps > 64) nProps = 64;                    // adversarial bound
    for (ULONG i = 0; i < nProps; i++)
    {
        EVENT_PROPERTY_INFO const& epi = ti->EventPropertyInfoArray[i];
        EtwField f;
        f.name = EtwTiString(ti, epi.NameOffset);
        f.value = L"<undecoded>";
        if (epi.Flags & (PropertyStruct | PropertyParamCount))
            f.value = L"<struct-or-array:skipped>";
        else
        {
            PROPERTY_DATA_DESCRIPTOR pdd = {};
            pdd.PropertyName = (ULONGLONG)((BYTE*)ti + epi.NameOffset);
            pdd.ArrayIndex = (ULONG)-1;
            ULONG psz = 0;
            ULONG src = TdhGetPropertySize(er, 0, nullptr, 1, &pdd, &psz);
            if (src == ERROR_SUCCESS && psz == 0)
                f.value = L"";
            else if (src == ERROR_SUCCESS && psz <= 0xFFFF)
            {
                std::vector<BYTE> raw(psz);
                if (TdhGetProperty(er, 0, nullptr, 1, &pdd, psz, raw.data()) == ERROR_SUCCESS)
                {
                    USHORT propLen = (epi.Flags & PropertyParamLength) ? 0 : epi.length;
                    ULONG need = 0; USHORT used = 0;
                    ULONG frc = TdhFormatProperty(ti, nullptr, pointerSize,
                        epi.nonStructType.InType, epi.nonStructType.OutType,
                        propLen, (USHORT)psz, raw.data(), &need, nullptr, &used);
                    if (frc == ERROR_INSUFFICIENT_BUFFER && need > 0 && need < 4 * 1024 * 1024)
                    {
                        std::vector<wchar_t> fb(need / sizeof(wchar_t) + 2, 0);
                        need = (ULONG)((fb.size() - 1) * sizeof(wchar_t));
                        if (TdhFormatProperty(ti, nullptr, pointerSize,
                                epi.nonStructType.InType, epi.nonStructType.OutType,
                                propLen, (USHORT)psz, raw.data(), &need, fb.data(), &used)
                            == ERROR_SUCCESS)
                            f.value = fb.data();
                    }
                    if (f.value == L"<undecoded>")   // TDH could not render: bounded hex
                    {
                        std::wstring hx = L"hex:";
                        for (ULONG k = 0; k < psz && k < 48; k++)
                        { wchar_t d[4]; swprintf(d, RTL_NUMBER_OF(d), L"%02X", raw[k]); hx += d; }
                        if (psz > 48) hx += L"...";
                        f.value = hx;
                    }
                }
            }
        }
        out->fields.push_back(std::move(f));
    }
    return true;
}

// EtwLower: MOVED to qtb_shared.h (console split).

// Field-map heuristics: which decoded fields look like {AUMID, payload XML, notification
// id}. Deliberately liberal on the payload (a value that IS toast XML counts whatever its
// field is called) and conservative on the AUMID (must be a markup-free string under an
// aumid-ish name) - a wrong harvest can at most cause an ETW miss/text-mismatch, which
// degrades to the DB rung, never a wrong bridge verdict (the classifier + title match still
// gate that).
static void EtwHarvest(EtwDecoded* d)
{
    for (auto const& fld : d->fields)
    {
        std::wstring n = EtwLower(fld.name);
        std::wstring v = WpnTrimW(fld.value);
        if (d->payload.empty())
        {
            if (_wcsnicmp(v.c_str(), L"<toast", 6) == 0) d->payload = v;
            else if ((n.find(L"payload") != std::wstring::npos ||
                      n.find(L"xml") != std::wstring::npos) &&
                     v.find(L"<toast") != std::wstring::npos) d->payload = v;
        }
        if (d->aumid.empty() && !v.empty() && v.size() < 512 &&
            v.find(L'<') == std::wstring::npos &&
            (n.find(L"aumid") != std::wstring::npos ||
             n.find(L"appusermodelid") != std::wstring::npos ||
             n.find(L"appid") != std::wstring::npos ||
             n.find(L"primaryid") != std::wstring::npos))
            d->aumid = v;
        if (d->notifId.empty() && v.size() < 64 &&
            (n.find(L"notificationid") != std::wstring::npos || n == L"id" ||
             n.find(L"trackingid") != std::wstring::npos))
            d->notifId = v;
    }
}

// --- the bridge-side IPC client (tier-1 feeder) -------------------------------------------
// The bridge runs NO ETW code. This thread connects READ-ONLY to the --etw-proxy pipe and
// mirrors its pushed frames into the ring; while the pipe is absent/closed the tier reads
// state=down and the ladder serves everything from the DB rung (fail-open). The frames come
// from a MORE-privileged process, but are validated as if hostile anyway (a squatter can
// own the pipe name first - it then gains exactly the forged-event power a same-session
// process already has, sec 10.8.1: worst case a fail-open "window" verdict). Pipe
// appearance has no push notification API, so reconnect is a bounded backoff - the one
// place a wait loop survives, capped at 60 s (the ConnUp precedent below).

static std::wstring EtwWireToW(std::vector<BYTE> const& b)   // UTF-16LE wire field, defensive
{
    if (b.size() < 2 || (b.size() & 1)) return L"";
    std::wstring w(b.size() / 2, 0);
    memcpy(&w[0], b.data(), b.size());
    while (!w.empty() && w.back() == 0) w.pop_back();
    return w;
}

static bool EtwIpcReadN(HANDLE pipe, void* buf, DWORD n)
{
    BYTE* p = (BYTE*)buf; DWORD done = 0;
    while (done < n)
    {
        DWORD got = 0;
        if (!ReadFile(pipe, p + done, n - done, &got, nullptr) || got == 0) return false;
        done += got;
    }
    return true;
}

// One 'QTS1' signal frame -> ring. FALSE = EOF or protocol violation (bad magic, a cap
// exceeded - a header desync): the caller drops the connection (a desynced byte stream
// cannot be re-synced safely; reconnect restarts clean). A well-framed record that merely
// carries nothing usable (no AUMID and no numeric id) is counted recBad and SKIPPED with
// the connection kept - it is not a desync.
static bool EtwIpcReadRecord(HANDLE pipe)
{
    BYTE hdr[ETW_WIRE_HDR_BYTES];
    if (!EtwIpcReadN(pipe, hdr, sizeof(hdr))) return false;
    if (GetU32(hdr) != ETW_WIRE_MAGIC) return false;
    uint32_t na = GetU32(hdr + 4), nn = GetU32(hdr + 8);
    uint32_t nt = GetU32(hdr + 12), ng = GetU32(hdr + 16);
    uint64_t idn = GetU64(hdr + 20);
    long long ft = (long long)GetU64(hdr + 28);
    if (na > ETW_MAX_AUMID_BYTES || nn > ETW_MAX_NOTIF_BYTES ||
        nt > ETW_MAX_TAG_BYTES || ng > ETW_MAX_GROUP_BYTES ||
        (ULONGLONG)ETW_WIRE_HDR_BYTES + na + nn + nt + ng > ETW_MAX_FRAME_BYTES)
    { InterlockedIncrement(&g_etw.recBad); return false; }   // byte caps: treat as desync
    std::vector<BYTE> aumid(na), notif(nn), tag(nt), group(ng);
    if ((na && !EtwIpcReadN(pipe, aumid.data(), na)) ||
        (nn && !EtwIpcReadN(pipe, notif.data(), nn)) ||
        (nt && !EtwIpcReadN(pipe, tag.data(), nt)) ||
        (ng && !EtwIpcReadN(pipe, group.data(), ng))) return false;
    std::wstring la = EtwWireToW(aumid), ln = EtwWireToW(notif);
    std::wstring lt = EtwWireToW(tag), lg = EtwWireToW(group);
    if (la.empty() && idn == 0)                               // joins by neither aumid nor id
    { InterlockedIncrement(&g_etw.recBad); return true; }     // skip, keep conn
    LONG n = InterlockedIncrement(&g_etw.recTotal);
    {
        CsGuard g(&g_etw.lock);              // RAII: no lock leak if push_back throws (must-fix)
        g_etw.ring.push_back({ la, ln, lt, lg, idn, ft, GetTickCount64() });
        while (g_etw.ring.size() > 64) g_etw.ring.pop_front();
    }
    if (g_etw.sigEvt) SetEvent(g_etw.sigEvt);   // wake a worker waiting out the flush pacing
    if (!la.empty())
    {
        if (idn != 0)
        {
            InterlockedExchange(&g_etwIdsSeen, 1);
            AcquireSRWLockExclusive(&g_etwIdLock);
            if (g_etwIds.size() < 512) g_etwIds.push_back((uint32_t)idn);
            ReleaseSRWLockExclusive(&g_etwIdLock);
            if (g_mainWake) SetEvent(g_mainWake);   // the main loop lists if this id is new to it (see g_etwIdsSeen)
        }
        else if (!g_etwIdsSeen)
        {
            InterlockedExchange(&g_etwHit, 1);      // no ids from this platform (yet): every record lists, as before
            if (g_mainWake) SetEvent(g_mainWake);
        }
    }
    if (EtwSigLogAllow(n))                   // every frame at human rates; 1-in-20 in a burst
        BLog(L"ETW SIG #%ld aumid=%s idnum=%llu notif=%s tag=%s group=%s", n,
             la.empty() ? L"-" : la.c_str(), (ULONGLONG)idn,
             ln.empty() ? L"-" : ln.c_str(), lt.empty() ? L"-" : lt.c_str(),
             lg.empty() ? L"-" : lg.c_str());
    // THE EVENT'S OWN AGE WHEN A TOAST ID FIRST SIGNALS (findings/issues.md TOASTLATEWINDOW). With NotificationChanged
    // unavailable the id-bearing signal is the listing's only push, and on 2026-12-03 id=16's first one was logged 10.6 s
    // after its banner (every other run: within 2 s). ft is the EVENT_RECORD stamp taken at the source, so the age says
    // which side held it: ~the 1 s flush = the platform emitted it late; ~the delay = our proxy or pipe held it.
    // Logged when the id differs from the previous id-bearing record's, so once per toast unless ids interleave.
    if (idn != 0)
    {
        static uint64_t lastId = 0;              // this reader thread only
        if (idn != lastId)
        {
            lastId = idn;
            FILETIME nf; GetSystemTimeAsFileTime(&nf);
            const long long now = (long long)(((ULONGLONG)nf.dwHighDateTime << 32) | nf.dwLowDateTime);
            char iso[40]; EtwIso(ft, iso);
            BLog(L"ETW ID %llu first signal #%ld event=%hs age_ms=%lld", (ULONGLONG)idn, n, iso,
                 ft > 0 ? (now - ft) / 10000 : -1LL);
        }
    }
    return true;
}

// rest-zero M1 attribution: each long-lived thread names itself, so a per-thread wake count (restwatch / thread-who's
// GetThreadDescription) says WHICH of ours woke - the 2026-10-01 toast tail had one thread at ~128 wakes/s and no symbols
// to name it. Looked up at run time: SetThreadDescription needs Windows 10 1607.
static void NameThisThread(const wchar_t* name)
{
    typedef HRESULT (WINAPI *PFN_STD)(HANDLE, PCWSTR);
    static PFN_STD p = (PFN_STD)GetProcAddress(GetModuleHandleW(L"kernel32.dll"), "SetThreadDescription");
    if (p) p(GetCurrentThread(), name);
}

static DWORD WINAPI EtwIpcThread(LPVOID)
{
    NameThisThread(L"notifhost: etw-ipc");
    try
    {
        static const DWORD bo[] = { 2000, 5000, 15000, 60000 };   // bounded reconnect backoff
        // How long after this thread starts an absent pipe is still the startup order, not an outage.
        // Derived from the agent's own launch schedule (agent/gui-agent/etwproxy.c): it launches the
        // proxy on a poke it throttles to one per ETWPROXY_POKE_MS (5 s), the launch was measured at up
        // to 16.5 s under a Winlogon secure desktop (GUIDESKTOPLOST), and the proxy is LIVE about 1 s
        // after it starts - 22.5 s. 30 s is that bound with margin, not a number fitted to one run.
        static const ULONGLONG kEtwColdStartMs = 30000;
        const ULONGLONG t0 = GetTickCount64();
        int idx = 0;
        bool loggedDown = false, loggedCold = false;
        // THE STARTUP ORDER IS NOT AN OUTAGE. This thread opens the proxy's pipe; the GUI AGENT is
        // what launches the proxy, so on a cold start we often arrive first and ERROR_FILE_NOT_FOUND
        // is the expected answer. MEASURED 2026-11-07 in the acceptance campaign's
        // log sweep (remainder-a3dfdd79a00a, win11-clean + win11-upgrade + log-sweep all breached
        // fallbacks_fired max=0, P1): every single one of the counted lines is this race -
        //   04:02:22 pipe absent (2) -> 04:02:23 ETWPROXY LIVE -> 04:02:24 ETW IPC connected
        //   04:04:10 pipe absent (2) -> 04:04:12 ETWPROXY LIVE -> 04:04:13 ETW IPC connected
        // and the boots where the proxy happened to come up first (04:01:40, 04:03:16, 04:49:37)
        // logged nothing at all. The sweep is right to count "DB fallback"/"tier down" as a fired
        // fallback (project rule: a fallback firing is an anomaly); what was wrong is calling the cold
        // start one. That first fix allowed the cold start ONE 2 s back-off, on the assumption that
        // the proxy follows within a second or two - which the agent's schedule above does not
        // promise. MEASURED 2026-11-11 (build 4.3.41.1270, supervision gate, boot 5), one guest:
        //   21:40:25.270 agent:  proxy armed, launches once a console session exists
        //   21:40:28     bridge: pipe not up yet (2)
        //   21:40:30.972 agent:  launched etwproxy.exe
        //   21:40:31     bridge: pipe absent (2) - tier down, DB fallback   (the second ask, 2 s on)
        //   21:40:31     proxy:  ETWPROXY LIVE
        //   21:40:35     bridge: ETW IPC connected   (after the 5 s back-off)
        // So while the proxy has never connected in this process and kEtwColdStartMs has not passed,
        // ERROR_FILE_NOT_FOUND - the server does not exist yet - is the startup order: said once at
        // INFO, in words that are not a fallback, and asked again every 2 s without climbing the
        // back-off. Any other error, an absence that outlives the window, and the proxy going away
        // after it was live are the loud WARNING at once.
        bool everLive = false;
        for (;;)
        {
            if (WaitForSingleObject(g_etw.stopEvt, 0) == WAIT_OBJECT_0) return 0;
            HANDLE pipe = CreateFileW(kEtwProxyPipe, GENERIC_READ, 0, nullptr,
                                      OPEN_EXISTING, 0, nullptr);
            if (pipe == INVALID_HANDLE_VALUE)
            {
                const DWORD err = GetLastError();   // first, before any other call can overwrite it
                InterlockedExchange(&g_etw.state, ETW_STATE_DOWN);   // the state is the truth either way
                if (!everLive && err == ERROR_FILE_NOT_FOUND && GetTickCount64() - t0 < kEtwColdStartMs)
                {
                    // The cold start: not an anomaly, and deliberately worded so the sweep's
                    // fallback matcher does not read it as one.
                    if (!loggedCold)
                    {
                        BLog(L"ETW IPC proxy pipe not up yet (%lu) - the gui-agent launches it; the listing is "
                             L"served from the notification DB until it connects, retry in %lu ms",
                             err, bo[0]);
                        loggedCold = true;
                    }
                    if (WaitForSingleObject(g_etw.stopEvt, bo[0]) == WAIT_OBJECT_0)
                        return 0;
                    continue;
                }
                if (!loggedDown)   // once per outage, not once per attempt
                {
                    BLogW(L"ETW IPC proxy pipe absent (%lu) - tier down, DB fallback (reconnect pending)", err);
                    loggedDown = true;
                }
                if (WaitForSingleObject(g_etw.stopEvt, bo[idx < 3 ? idx : 3]) == WAIT_OBJECT_0)
                    return 0;
                idx++;
                continue;
            }
            idx = 0; loggedDown = false; everLive = true;
            ULONG spid = 0;
            GetNamedPipeServerProcessId(pipe, &spid);
            InterlockedExchange(&g_etw.state, ETW_STATE_LIVE);
            BLog(L"ETW IPC connected server_pid=%lu - push tier armed", spid);
            InterlockedExchange(&g_listWanted, 1);
            if (g_mainWake) SetEvent(g_mainWake);   // the listing now has a push source: the main loop drops its floor
            while (EtwIpcReadRecord(pipe))
                if (WaitForSingleObject(g_etw.stopEvt, 0) == WAIT_OBJECT_0) break;
            CloseHandle(pipe);
            if (WaitForSingleObject(g_etw.stopEvt, 0) == WAIT_OBJECT_0) return 0;
            InterlockedExchange(&g_etw.state, ETW_STATE_DOWN);
            BLogW(L"ETW IPC disconnected (recs=%ld bad=%ld) - tier down, DB fallback, reconnecting",
                 g_etw.recTotal, g_etw.recBad);
            InterlockedExchange(&g_listWanted, 1);
            if (g_mainWake) SetEvent(g_mainWake);   // the listing may have lost its only push source: floor back on
        }
    }
    catch (...)
    {
        InterlockedExchange(&g_etw.state, ETW_STATE_DEAD);
        BLogW(L"ETW IPC thread threw - tier disabled for this run, DB fallback");
    }
    return 0;
}

// Spawns the IPC client thread and returns immediately - the poll loop never waits on the
// acquisition tier. NO ETW session is created here or anywhere else in --bridge.
static void EtwTierStart()
{
    InitializeCriticalSection(&g_etw.lock);
    g_etw.stopEvt = CreateEventW(nullptr, TRUE, FALSE, nullptr);
    g_etw.sigEvt = CreateEventW(nullptr, FALSE, FALSE, nullptr);   // auto-reset; null-tolerated
    if (!g_etw.stopEvt) { InterlockedExchange(&g_etw.state, ETW_STATE_DEAD); return; }
    g_etw.armed = true;
    InterlockedExchange(&g_etw.state, ETW_STATE_DOWN);   // down until the proxy pipe answers
    g_etw.thread = CreateThread(nullptr, 0, EtwIpcThread, nullptr, 0, nullptr);
    if (!g_etw.thread)
    {
        InterlockedExchange(&g_etw.state, ETW_STATE_DEAD);
        BLogW(L"ETW IPC thread create failed %lu - tier disabled, DB fallback", GetLastError());
    }
}

static void EtwTierStop()
{
    if (!g_etw.armed) return;
    SetEvent(g_etw.stopEvt);
    if (g_etw.thread)
    {
        CancelSynchronousIo(g_etw.thread);         // unblock a parked pipe ReadFile
        WaitForSingleObject(g_etw.thread, 3000);   // bounded: a wedged read never wedges exit
        CloseHandle(g_etw.thread);
        g_etw.thread = nullptr;
    }
    InterlockedExchange(&g_etw.state, ETW_STATE_DEAD);
}

// Rung 1 (called from the shadow worker; safe from any thread): NON-BLOCKING ring scan
// returning up to 4 candidate SIGNALS - never a payload (design 10.20.2). Candidate
// admission, strongest key first (revised 2026-09-06 from the p3a T3 rig matrix):
//   1. ID JOIN: the signal's notificationId equals the listener's toast id (rowId) - the
//      exact design-10.20.5#1 key, admitted REGARDLESS of which field carried the app
//      identity. Rig-proven necessity: the NotificationController event flavor that most
//      reliably carries the id has NO aumid-named property (its app id rides a
//      group-named one - 'SIG #80 aumid=- idnum=16 group=QubesToastfire.StartShortcut'
//      for wpndb row 16); the old aumid-only admission dropped exactly those frames and
//      degraded precise joins to sig-unique/no-listener-key.
//   2. AUMID equality (case-insensitive, as the allowlist matches) inside a +/-60 s
//      FILETIME window against the listener CreationTime - the original rule.
//   3. GROUP-as-app: the signal's aumid is empty and its group equals the listener AUMID
//      (same controller flavor when its id did not match or rowId is 0); the group copy
//      is CLEARED on admission - it is the app id, not a toast group, and must not feed
//      the targeted read's "AND n.\"Group\" = ?" narrowing.
// Newest first; duplicates (a re-emitted event: same id/notifId/tag/group) collapse;
// id-bearing candidates SORT FIRST so the 4-slot cap cannot crowd them out with idnum=0
// frames (rig-measured: one toast emits ~15-25 frames, many id-less). Returns:
//   "sig-hit"   >=1 candidate signal out - the worker runs the targeted read
//   "sig-none"  tier live but no signal for this toast (provider silent for this app,
//               no key at all, or outside the time window) - DB rung serves
//   "down"      tier armed but not live (proxy absent / pipe closed / thread dead)
//   "off"       never armed (non-bridge modes)
// ETW is push, so there is no wait HERE; but the session delivers on a 1 s FlushTimer
// (agent EtwCtlSessionStart), so the caller runs a bounded sigEvt-paced catch-up when
// this returns sig-none while the tier is live (see ShadowClassifyWork).
static const char* EtwTierLookup(uint32_t rowId, std::wstring const& aumid,
                                 long long creationFt, std::vector<EtwToastRec>* out)
{
    const long long kEtwFtWindow = 60LL * 10000000LL;   // +/- 60 s in FILETIME ticks
    if (!g_etw.armed) return "off";
    if (g_etw.state != ETW_STATE_LIVE) return "down";
    if (aumid.empty() && rowId == 0) return "sig-none";  // no key at all (bare + no id)
    ULONGLONG now = GetTickCount64();
    {
        CsGuard g(&g_etw.lock);                          // RAII (review must-fix)
        while (!g_etw.ring.empty() && now - g_etw.ring.front().tick > 120000)
            g_etw.ring.pop_front();
        for (auto it = g_etw.ring.rbegin(); it != g_etw.ring.rend() && out->size() < 4; ++it)
        {
            bool idJoin = rowId != 0 && it->notifIdNum == (uint64_t)rowId;
            bool aumidJoin = !aumid.empty() && !it->aumid.empty() &&
                             _wcsicmp(it->aumid.c_str(), aumid.c_str()) == 0;
            bool groupJoin = !aumid.empty() && it->aumid.empty() && !it->group.empty() &&
                             _wcsicmp(it->group.c_str(), aumid.c_str()) == 0;
            if (!idJoin && !aumidJoin && !groupJoin) continue;
            if (!idJoin && creationFt && it->eventFt &&   // time-gate the weaker keys only
                (it->eventFt - creationFt > kEtwFtWindow || creationFt - it->eventFt > kEtwFtWindow))
                continue;
            EtwToastRec r = *it;
            // A group that IS the app id (the controller flavor) is not a toast group and
            // must not feed the targeted read's "AND n.\"Group\" = ?" narrowing. Cleared
            // BEFORE the dup collapse so a raw and an already-cleared copy of the same
            // re-emitted event still collapse.
            if (!r.group.empty() && !aumid.empty() &&
                _wcsicmp(r.group.c_str(), aumid.c_str()) == 0)
                r.group.clear();
            bool dup = false;                            // re-emitted event: same identity
            for (auto const& c : *out)
                if (c.notifIdNum == r.notifIdNum && c.notifId == r.notifId &&
                    c.tag == r.tag && c.group == r.group) { dup = true; break; }
            if (!dup) out->push_back(std::move(r));
        }
    }
    std::stable_sort(out->begin(), out->end(),
                     [](EtwToastRec const& a, EtwToastRec const& b)
                     { return (a.notifIdNum != 0) > (b.notifIdNum != 0); });
    return out->empty() ? "sig-none" : "sig-hit";
}

// The tier-1 payload acquisition (design 10.20.2): ONE targeted wpndatabase read per
// candidate signal, on the SHADOW WORKER only (never the poll thread - heartbeat rule).
// PRIMARY id join (RIG-PROVEN 2026-09-06, p3a T3: idnum==row_id whenever both were read -
// ids 20 and 22 - so the 10.20.5 premise holds): WHERE n.Id = notifIdNum AND
// n.Type='toast'. The returned row is cross-checked for app ownership against the
// strongest available witness - the listener AUMID, else the SIGNAL's aumid (the listener
// reports unregistered-app toasts with an empty aumid), else the two-source id agreement
// signal.notifIdNum == listener rowId (the listener id comes from WinRT, not the pipe) -
// never trust a row the id reached but the app does not own; with no witness at all the
// row is refused. first-<text> vs the listener title stays an ADVISORY check: a text
// mismatch logs and falls through to the signal fallback rather than earning corr=id-ok.
// FALLBACK (id absent/no row after retries/mismatch): app key (listener aumid, else the
// signal's; NOCASE) + Type='toast' + ArrivalTime in eventFt +/- 60 s, narrowed by
// Tag/"Group" when the signal carried them, LIMIT 16 - exactly one row => sig-unique;
// several => the existing first-<text>-vs-title disambiguation; still >1 =>
// sig-ambiguous => WINDOW, never guess. RACE: the ETW event fires at emission while WNS commits the row
// asynchronously, so ZERO rows on attempt 1 is the EXPECTED case - served by the bounded
// WAL-watch retry (3 attempts, walEvt-paced, worst ~1.5 s, worker thread only). For an
// id-bearing signal the fallback query runs only on the FINAL attempt: while the row is
// still uncommitted, an arrival-window query could match an OLDER same-app row and a
// lone stale row would read as sig-unique - the id path must exhaust its retries first.
// corr out: id-ok | id-aumid-mismatch | id-norow | sig-unique | sig-ambiguous |
// sig-norow | db-fail (payload only on id-ok / sig-unique; everything else fails open).
struct WpnTarget
{
    const char* corr;
    std::string payload;   // only on id-ok / sig-unique
    DWORD latencyMs;
};

static WpnTarget WpnTargetedRead(uint32_t rowId, std::vector<EtwToastRec> const& sigs,
                                 std::wstring const& aumid, std::wstring const& title,
                                 HANDLE walEvt)
{
    const int   kAttempts = 3;
    const DWORD kRetrySleepMs = 150, kWalWaitMs = 400;
    const long long kFtWindow = 60LL * 10000000LL;        // +/- 60 s in FILETIME ticks
    ULONGLONG t0 = GetTickCount64();
    WpnTarget r{ "sig-norow", std::string(), 0 };
    auto done = [&](const char* c) { r.corr = c; r.latencyMs = (DWORD)(GetTickCount64() - t0); return r; };
    WpnSql* q = WpnSqlGet();
    if (!q) return done("db-fail");
    std::string aumid8 = Utf8(aumid);
    std::wstring want = WpnTrimW(title);
    bool anyId = false, sawMismatch = false, sawIdNoRow = false, sawDbFail = false;
    for (auto const& s : sigs) if (s.notifIdNum) anyId = true;
    for (int att = 0; att < kAttempts; att++)
    {
        if (att)
        {
            if (walEvt) WaitForSingleObject(walEvt, kWalWaitMs);   // WAL-append paced, bounded
            else Sleep(kRetrySleepMs);
        }
        std::string err;
        sqlite3* db = WpnOpen(q, &err);
        if (!db) { sawDbFail = true; continue; }          // transient lock: retry
        bool lastAtt = (att == kAttempts - 1);
        for (auto const& s : sigs)                        // newest first (ring scan order)
        {
            bool tryFallback = (s.notifIdNum == 0);       // id-less: fallback every attempt
            if (s.notifIdNum)
            {
                std::string sql = std::string(kWpnSelectSql) +
                    "WHERE n.Id = ?1 AND n.Type = 'toast'";
                sqlite3_stmt* st = nullptr;
                if (q->prepare_v2(db, sql.c_str(), -1, &st, nullptr) != WPN_SQLITE_OK)
                {
                    BLog(L"WPNDB SCHEMA MISMATCH (targeted): %hs - fail-open", q->errmsg(db));
                    q->close_v2(db);
                    return done("db-fail");
                }
                q->bind_int64(st, 1, (long long)s.notifIdNum);
                int rc = q->step(st);
                if (rc == WPN_SQLITE_ROW)
                {
                    std::string rowAumid = WpnColStr(q, st, 1);
                    std::string rowPayload = WpnColStr(q, st, 5);
                    q->finalize(st);
                    // App-ownership cross-check for the row the id reached, strongest
                    // available witness first (2026-09-06, from the p3a T3 bare rows):
                    //   1. the LISTENER aumid, when it has one;
                    //   2. else the SIGNAL's aumid (the listener reports unregistered-app
                    //      toasts with an EMPTY aumid - AppInfo resolution fails for them -
                    //      which used to make every id hit for those toasts unverifiable);
                    //   3. else, when the signal's id EQUALS the listener's toast id
                    //      (s.notifIdNum == rowId), accept on that two-source agreement:
                    //      the listener id comes from WinRT, not the pipe, so a forged
                    //      frame cannot steer the read to a row the platform did not
                    //      assign this very toast.
                    // With NO witness at all the row is still refused (fail-open).
                    std::string sigAumid8 = Utf8(s.aumid);
                    bool owned;
                    if (!aumid8.empty())
                        owned = _stricmp(rowAumid.c_str(), aumid8.c_str()) == 0;
                    else if (!sigAumid8.empty())
                        owned = _stricmp(rowAumid.c_str(), sigAumid8.c_str()) == 0;
                    else
                        owned = rowId != 0 && s.notifIdNum == (uint64_t)rowId;
                    if (!owned)
                    {
                        // never trust a row the id reached but the app doesn't own
                        sawMismatch = true;
                        tryFallback = true;               // row committed: race is over
                    }
                    else
                    {
                        // advisory text check: mismatch logs + falls through, never id-ok
                        if (!want.empty() &&
                            WpnFirstTextW(WpnPayloadToW(rowPayload)) != want)
                        {
                            BLogW(L"WPNTGT id=%llu advisory text mismatch - falling to signal fallback",
                                 (ULONGLONG)s.notifIdNum);
                            tryFallback = true;
                        }
                        else
                        {
                            q->close_v2(db);
                            r.payload = std::move(rowPayload);
                            return done("id-ok");
                        }
                    }
                }
                else
                {
                    q->finalize(st);
                    if (rc != WPN_SQLITE_DONE) sawDbFail = true;   // busy/IO: retry
                    else { sawIdNoRow = true; tryFallback = lastAtt; }   // WAL race: retry id first
                }
            }
            if (!tryFallback) continue;
            // signal fallback: AUMID + eventFt-anchored window (+ tag/group when carried).
            // The app key is the listener aumid, else the signal's own (bare/unregistered
            // toasts have no listener aumid); with neither there is no sound window query.
            std::string keyAumid8 = !aumid8.empty() ? aumid8 : Utf8(s.aumid);
            if (keyAumid8.empty()) continue;
            std::string sql = std::string(kWpnSelectSql) +
                "WHERE h.PrimaryId = ?1 COLLATE NOCASE AND n.Type = 'toast' "
                "AND n.ArrivalTime BETWEEN ?2 AND ?3";
            int next = 4;
            int tagIdx = 0, grpIdx = 0;
            if (!s.tag.empty())   { tagIdx = next++; sql += " AND n.Tag = ?4"; }
            if (!s.group.empty())
            {
                grpIdx = next++;
                sql += (grpIdx == 4) ? " AND n.\"Group\" = ?4" : " AND n.\"Group\" = ?5";
            }
            sql += " ORDER BY n.ArrivalTime DESC LIMIT 16";
            sqlite3_stmt* st = nullptr;
            if (q->prepare_v2(db, sql.c_str(), -1, &st, nullptr) != WPN_SQLITE_OK)
            {
                BLog(L"WPNDB SCHEMA MISMATCH (targeted-fallback): %hs - fail-open", q->errmsg(db));
                q->close_v2(db);
                return done("db-fail");
            }
            q->bind_text(st, 1, keyAumid8.c_str(), -1, WPN_SQLITE_TRANSIENT);
            q->bind_int64(st, 2, s.eventFt - kFtWindow);
            q->bind_int64(st, 3, s.eventFt + kFtWindow);
            std::string tag8 = Utf8(s.tag), grp8 = Utf8(s.group);
            if (tagIdx) q->bind_text(st, tagIdx, tag8.c_str(), -1, WPN_SQLITE_TRANSIENT);
            if (grpIdx) q->bind_text(st, grpIdx, grp8.c_str(), -1, WPN_SQLITE_TRANSIENT);
            std::vector<std::string> rows;
            std::vector<long long> rowIds;
            int rc;
            while ((rc = q->step(st)) == WPN_SQLITE_ROW && rows.size() < 16)
            {
                rowIds.push_back(q->column_int64(st, 0));
                rows.push_back(WpnColStr(q, st, 5));
            }
            q->finalize(st);
            if (rc != WPN_SQLITE_DONE && rc != WPN_SQLITE_ROW) { sawDbFail = true; continue; }
            // A KNOWN ROW ID IS THE ONLY IDENTITY (WPNTGTTEXTMISMATCHS3III, audit 2026-12-06: title equality was taken as
            // identity here, and two toasts of one app may share a title). The listener's id IS this toast's row id, so with it
            // known only the row carrying it is this toast's; the first-text test decides only when no id is known.
            if (rowId != 0 && !rows.empty())
            {
                for (size_t i = 0; i < rows.size(); i++)
                    if (rowIds[i] == (long long)rowId)
                    {
                        q->close_v2(db);
                        r.payload = std::move(rows[i]);
                        return done("sig-unique");
                    }
                BLog(L"WPNTGT id=%u fallback: none of %u row(s) carries this toast's id - not used", rowId, (UINT)rows.size());
                continue;                                 // its own row may not be committed yet: the next attempt retries
            }
            if (rows.size() == 1)
            {
                // The window is keyed on a signal that can be an earlier toast's of the same app, whose row is then the only
                // one committed: with no id known, a lone row is this toast's only when it carries the listener's title.
                if (!want.empty() && WpnFirstTextW(WpnPayloadToW(rows[0])) == want)
                {
                    q->close_v2(db);
                    r.payload = std::move(rows[0]);
                    return done("sig-unique");
                }
                BLog(L"WPNTGT id=%u fallback row %lld is another toast's - not used", rowId, rowIds[0]);
                continue;                                 // its own row may not be committed yet: the next attempt retries
            }
            if (rows.size() > 1)
            {
                std::vector<size_t> match;
                for (size_t i = 0; i < rows.size(); i++)
                    if (!want.empty() && WpnFirstTextW(WpnPayloadToW(rows[i])) == want)
                        match.push_back(i);
                q->close_v2(db);
                if (match.size() == 1)
                {
                    r.payload = std::move(rows[match[0]]);
                    return done("sig-unique");
                }
                return done("sig-ambiguous");             // never guess -> window
            }
            // 0 rows: WAL race - next attempt retries
        }
        q->close_v2(db);
    }
    if (sawMismatch) return done("id-aumid-mismatch");
    if (sawIdNoRow) return done("id-norow");
    if (sawDbFail) return done("db-fail");
    return done(anyId ? "id-norow" : "sig-norow");
}

// --- --dump-etw: the rig's payload-availability instrument --------------------------------

static volatile LONG g_etwDumpEvents = 0, g_etwDumpPayload = 0, g_etwDumpAumid = 0;

static void CALLBACK EtwDumpEventCb(EVENT_RECORD* er)
{
    try
    {
        InterlockedIncrement(&g_etwDumpEvents);
        char iso[40];
        EtwIso(er->EventHeader.TimeStamp.QuadPart, iso);
        EtwDecoded d;
        if (!EtwDecode(er, &d))
        {
            printf("ETWEVT t=%s provider=%ls pid=%lu id=%u name=<undecodable> payload=0 aumid=0 fields=0\n",
                   iso, GuidStr(er->EventHeader.ProviderId).c_str(),
                   er->EventHeader.ProcessId, er->EventHeader.EventDescriptor.Id);
            return;
        }
        EtwHarvest(&d);
        if (!d.payload.empty()) InterlockedIncrement(&g_etwDumpPayload);
        if (!d.aumid.empty()) InterlockedIncrement(&g_etwDumpAumid);
        printf("ETWEVT t=%s provider=%ls pid=%lu id=%u name=%ls payload=%d aumid=%d fields=%u\n",
               iso, GuidStr(d.provider).c_str(), d.pid, d.id,
               d.eventName.empty() ? L"-" : d.eventName.c_str(),
               d.payload.empty() ? 0 : 1, d.aumid.empty() ? 0 : 1, (UINT)d.fields.size());
        for (auto const& fld : d.fields)
            printf("ETWFIELD %ls=%ls\n", fld.name.c_str(), fld.value.c_str());
    }
    catch (...) { printf("ETWEVT <callback threw>\n"); }
}

// EtwDumpProcessThread: MOVED to qtb_shared.h as EtwProcessTraceThread (console split) -
// etwproxy.exe runs its consumer through the same thread proc.

// Subscribe to every candidate provider, print each event's full decoded field map for N
// seconds, and summarize: did ANY event carry a toast payload / an AUMID? This output IS
// the rig gate's ETW-viability evidence (payload_events=0 => the ladder will live on the DB
// rung on this guest; exit 5 => not even a session is possible unprivileged).
static int DumpEtwMain(int seconds)
{
    if (seconds <= 0) seconds = 30;
    printf("ETWDUMP session=%ls seconds=%d\n", kEtwDumpSession, seconds);
    TRACEHANDLE sess = 0;
    ULONG rc = EtwSessionStart(kEtwDumpSession, &sess);
    if (rc == ERROR_ACCESS_DENIED)
    {
        printf("ETWDUMP FAIL access-denied: real-time session start needs Performance Log "
               "Users membership or elevation (this IS a gate datum: the bridge's user-"
               "session ETW tier would be down on this guest)\n");
        return 5;
    }
    if (rc != ERROR_SUCCESS) { printf("ETWDUMP FAIL StartTrace error %lu\n", rc); return 6; }
    int en = EtwEnableProviders(sess, 1);
    TRACEHANDLE cons = (en > 0) ? EtwOpen(kEtwDumpSession, EtwDumpEventCb)
                                : INVALID_PROCESSTRACE_HANDLE;
    if (cons == INVALID_PROCESSTRACE_HANDLE || cons == 0)
    {
        printf("ETWDUMP FAIL OpenTrace error %lu (enabled=%d)\n", GetLastError(), en);
        EtwSessionStop(kEtwDumpSession);
        return 7;
    }
    HANDLE t = CreateThread(nullptr, 0, EtwProcessTraceThread, &cons, 0, nullptr);
    if (!t)
    {
        printf("ETWDUMP FAIL consumer thread create %lu\n", GetLastError());
        CloseTrace(cons);
        EtwSessionStop(kEtwDumpSession);
        return 7;
    }
    printf("ETWDUMP listening... (fire toasts now, e.g. guest\\fire-demo-toast.ps1)\n");
    Sleep((DWORD)seconds * 1000);
    EtwSessionStop(kEtwDumpSession);       // ends the session; ProcessTrace returns
    WaitForSingleObject(t, 5000);
    // Surface ProcessTrace's rc (design 10.20.4 hardening): a silently-failing
    // ProcessTrace printed events=0 indistinguishable from provider silence - the very
    // ambiguity that let the Layer-2 consume bug masquerade as "no events on this guest".
    DWORD ptrc = (DWORD)-1;
    GetExitCodeThread(t, &ptrc);           // EtwProcessTraceThread returns ProcessTrace's rc
    CloseHandle(t);
    CloseTrace(cons);
    printf("ETWDUMP processtrace rc=%lu%s\n", ptrc,
           ptrc == STILL_ACTIVE ? " (thread still draining)" : "");
    printf("ETWDUMP done events=%ld payload_events=%ld aumid_events=%ld\n",
           g_etwDumpEvents, g_etwDumpPayload, g_etwDumpAumid);
    // HYBRID-era reading (design 10.20): the tier needs a SIGNAL, not a payload -
    // aumid_events>0 makes the signal + targeted-read tier viable; payload-bearing
    // events would exceed the proven Win10 behaviour (payload is NOT in ETW there).
    printf("ETWDUMP verdict: %s\n",
           g_etwDumpPayload > 0
           ? "payload XML observed (exceeds the Win10 broadcap finding) - signal tier viable"
           : (g_etwDumpAumid > 0
              ? "AUMID signals observed, no payload (the proven Win10 shape) - signal + targeted wpndb read viable"
              : "NO signal-bearing events - the ladder will serve this guest from the DB rung"));
    return 0;
}

// ==================== --etw-proxy: MOVED to etwproxy.exe (console split) ==================
// The entire least-privilege acquisition process - PxHarvest/EtwProxyEventCb/PxWrite, the
// one-way OUTBOUND pipe server + client-SID DACL, the never-SYSTEM guard, the token-drift
// census, EtwProxyShedAllPrivileges and EtwProxyMain - lives in tools/notifhost/etwproxy.cpp
// now, compiled into the GUI-DLL-free etwproxy.exe (no user32/gdi32/WinRT imports, so it
// can run winsta-less under the bare qubes-etwproxy batch token; the imports this binary
// carries for --bridge were the proven 0xC0000142 cause). Semantics, exit codes (0/5/7/8/9)
// and the QTS1 wire contract are unchanged; the contract itself lives in qtb_shared.h.

// ==========================================================================================

// Shadow-classify ONE new toast and BLog EXACTLY one CLASSIFY line (plus one SUPPAPI line):
//   CLASSIFY id=%u src=%s etw=%s verdict=%s row_latency=%lums signals=%s corr=%s
//     src      which ladder rung actually produced the payload: etw-sig (targeted wpndb
//              read answering an ETW signal) | db (the ETW-down WpnCorrelate rung) | none
//     etw      rung-1 outcome: sig-hit|sig-none|down|off - measures ETW SIGNAL
//              availability per toast; the rig gate's ETW-viability number comes from
//              this field (all-down/all-sig-none = tier not viable, DB rung serving)
//     verdict  what Phase-3 per-toast ROUTING would decide; "bridge" only on a CLEAN
//              acquisition (corr in {id-ok, sig-unique, ok}) - every failure class
//              (mismatch, ambiguous, norow, ...) is fail-open "window"
//     signals  rowN:<reason-slug> from toastclassify.h's decision-table match ("none" when
//              no payload XML was obtained)
//     corr     tier-1 targeted-read outcome (id-ok|id-aumid-mismatch|id-norow|sig-unique|
//              sig-ambiguous|sig-norow|db-fail); otherwise the DB rung's WpnCorr class,
//              plus probe-threw
//   SUPPAPI id=%u template=%s hints=%s
//     the supported-API windfall probe: what the ToastGeneric binding exposes beyond
//     GetTextElements (Template()/Hints()) - if a hint ever surfaces actions, Phase 3
//     could drop both acquisition rungs entirely.
//
// SPLIT since 2026-09-05 (heartbeat-safety refactor): ShadowClassify (poll thread) only
// dedupes, logs SUPPAPI, captures {id, aumid, title, creationFt} - all cheap WinRT reads
// that already happen on that thread - and enqueues; ShadowWorkerThread (off-thread) runs
// the acquisition ladder (EtwTierLookup ring scan -> WpnTargetedRead answering a signal,
// or WpnCorrelate as the ETW-down fallback, both WAL-watch paced) and emits the CLASSIFY
// line ASYNCHRONOUSLY. The poll thread's per-toast cost is now a fixed-size enqueue: the
// DB reads' ~1050-1550 ms worst case can no longer stack across a burst toward the
// supervisor's 15 s heartbeat deadline. MEASURE-ONLY and exception-tight at every layer:
// nothing here can feed failStreak/FATAL or touch the A0 routing.

// CLASSIFIER-DRIVEN ROUTING (owner, 2026-09-23). The classifier has shipped since 5133293 in
// MEASURE-ONLY shadow: it produced a verdict per toast and the verdict was logged and discarded,
// while routing stayed byte-for-byte A0 (allowlist or window path). This is the store that lets a
// verdict decide the route.
//
// Why a store and not a wait: the poll thread never blocks on acquisition. The worker records
// id -> route, and the poll thread decides on a later pass: an unforwarded toast is left unseen,
// so a later listing examines it again.
// Jev graded the alternatives 2026-09-23: verdict-map-retry 0.73, stay-in-shadow 0.24,
// bounded-wait 0.01, per-app-learning 0.00.
// The actionable-buttons route's impure helpers, defined with the click handling further down (the
// classification above them needs the two lookups).
static std::wstring ResolveToastActivator(std::wstring const& aumid, const wchar_t** source);
static bool AumidPackaged(WinUserNotification const& un, std::wstring const& aumid);

// The verdict and, since the actionable-buttons route (ADR-toasts 11), the ACTION PLAN that came with it: the
// dom0 actions the forward carries (toastactions.h) and the sender's resolved toast activator CLSID the click
// handler calls. Both are decided on the shadow worker with the verdict - the main thread only forwards.
struct VerdictEntry
{
    int route = ToastRouteWindow;
    int row = 0;              // the classifier's row (4 = real-choice buttons: the SENT line asserts actions went with it)
    ToastActPlan plan;        // ok with actions (possibly none) when route is bridge
    std::wstring clsid;       // "{...}" when any action is a COM activation
    /* When this verdict was stored. THE SAME INSTANT the hold record turns `bridge` (VerdictStorePut
     * publishes it from this thread) and therefore the instant the agent suppresses the banner and arms
     * TH_FORWARD_BOUND_MS. Carried to the forward so FWDWAIT can state what that bound actually races;
     * 0 until stored, which is what an allowlisted blind forward reports. */
    ULONGLONG putTick = 0;
};
struct VerdictStore
{
    CRITICAL_SECTION lock{};
    bool init = false;
    std::unordered_map<uint32_t, VerdictEntry> route;   // id -> the verdict and its plan
    std::unordered_map<uint32_t, int> passes;           // id -> poll passes spent waiting
} g_verdict;

static void VerdictInit()
{
    if (!g_verdict.init) { InitializeCriticalSection(&g_verdict.lock); g_verdict.init = true; }
}
static void VerdictStorePut(uint32_t id, int route, ToastActPlan const& plan, std::wstring const& clsid, int row)
{
    if (!g_verdict.init) return;
    // THE STORE, THEN THE CLAIM, THEN THE WAKE (ADR-toasts 13, "Claim, no timer"). The listing routes on what the RECORD
    // holds, never on this entry alone, so the entry may be visible first: a listing pass that finds it makes the same
    // compare-exchange this thread is about to make, and whichever lands, the record says who won. Stored first so a
    // record that reads bridge with NO entry can only be the agent's claim (the listing then forwards without a plan).
    {
        CsGuard g(&g_verdict.lock);
        if (g_verdict.route.size() > 4096) { g_verdict.route.clear(); g_verdict.passes.clear(); }
        VerdictEntry& e = g_verdict.route[id];
        e.route = route; e.row = row; e.plan = plan; e.clsid = clsid;
        e.putTick = GetTickCount64();
    }
    // The agent is holding this toast's banner on the record published at listing: it learns the verdict NOW, from this
    // thread, not after a re-listing. `bridge` only when the listing would forward it (ToastActListingDecide: route
    // bridge AND plan ok) and dom0 is reachable - nobody would forward it otherwise, so the banner must show.
    const bool forDom0 = route == ToastRouteBridge && plan.ok;
    const bool dead = g_connDead != 0;   // read once: the verdict and the need below follow the same reading
    bool wrote = false;
    HoldVerdictSeq(id, (forDom0 && !dead) ? TH_VERDICT_BRIDGE : TH_VERDICT_WINDOW, true, nullptr, &wrote);
    // A toast the bridge would forward but for the connection is a NEED for one (Opus audit F3): without it a bridge that
    // lost its connection stays up, disconnected and silent while every classifier-routed toast takes the window path.
    // Only where forwarding exists (seamless mode: the hold) and only when THIS claim turned the record window for want
    // of the connection (Opus audit of 6b680299, N4): a record already decided needs nothing from here.
    if (forDom0 && dead && wrote && HoldSeamless()) InterlockedExchange(&g_needConnX, 1);
    InterlockedExchange(&g_verdictWake, 1);
    if (g_mainWake) SetEvent(g_mainWake);   // a toast may be waiting for this verdict: sent now, not on a tick
}
// Returns true and fills *out when a verdict exists. Otherwise counts this pass. The count decides only where NOBODY
// ELSE CAN: with the agent's hold running (HoldAgentWatches) a non-allowlisted toast is never given up by it - the agent
// claims it at its banner's end or by its no-banner scan (ADR-toasts 13). What the count still bounds: an allowlisted
// toast, whose record is already `bridge` (banner suppressed), waits this many passes for the classifier's buttons and
// is then forwarded without them; and with no agent hold (older agent, ToastHoldDisable) a toast takes the window path.
static const int kVerdictMaxPasses = 3;           // ~6 s at the 2 s poll cadence
// *passes is set to kVerdictMaxPasses when NO VERDICT CAN EVER ARRIVE (the store was never
// initialised because the shadow worker is not running), so the caller decides immediately instead
// of deferring for ever. The first version returned false without touching *passes there, which
// left such a toast undecided on every pass - deferred permanently and re-logged every 2 s. Jev
// caught it on review (preserves_fail_open 0.58, worst_defect=pass-counter-leak 0.52).
static bool VerdictLookup(uint32_t id, VerdictEntry* out, int* passes)
{
    if (!g_verdict.init) { *passes = kVerdictMaxPasses; return false; }
    CsGuard g(&g_verdict.lock);
    auto it = g_verdict.route.find(id);
    if (it != g_verdict.route.end()) { *out = it->second; return true; }
    if (g_verdict.passes.size() > 4096) g_verdict.passes.clear();   // bounded independently of route
    *passes = ++g_verdict.passes[id];
    return false;
}

// Whether the classifier has answered for `id` - read-only: VerdictLookup counts a pass on a miss.
static bool VerdictKnown(uint32_t id)
{
    if (!g_verdict.init) return false;
    CsGuard g(&g_verdict.lock);
    return g_verdict.route.count(id) != 0;
}

// A decided toast keeps nothing: its id is marked seen by the caller and will never be looked up
// again, so leaving entries behind is pure growth.
static void VerdictForget(uint32_t id)
{
    if (!g_verdict.init) return;
    CsGuard g(&g_verdict.lock);
    g_verdict.route.erase(id);
    g_verdict.passes.erase(id);
}

// THE INTERVAL THE AGENT'S SUPPRESSION BOUND ACTUALLY RACES, stated as FIELDS because this log's
// timestamps are whole seconds - the same reason FWD_RTT carries ms= and CLASSIFY row_latency=.
// Measured because TH_FORWARD_BOUND_MS=3000 is justified in its own comment against the ACK alone
// (85 forwards 2026-10-06: p50 9 ms, max 24 ms), while the deadline is armed at the agent's
// suppression - so what it really bounds is this whole path. Both doubles of 41138837627 failed
// open on a forward that SUCCEEDED (FWD_RTT ok=1, ms=229 and ms=11) with the record turning
// `forwarded` inside the same second as the fail-open: a sub-second miss that second-resolution
// stamps cannot attribute (Jev forward_bound_misdimensioned 0.79; the FIX fork is UNDER FLOOR at
// 0.34 pending exactly this number, so nothing is tuned here yet).
//   verdict_age_ms  tick the verdict was stored -> dom0's ack.
//   wait_ms         ...-> just before the send: this pass plus, when the verdict landed mid-pass,
//                   the next listing's 2 s cadence. verdict_age_ms - wait_ms is the send plus the ack,
//                   which must reproduce the ms= on the neighbouring FWD_RTT line.
// THIS IS NOT THE BOUND'S OWN CLOCK, and must not be read as one. It starts when the VERDICT was
// stored; the agent arms TH_FORWARD_BOUND_MS when it first MATCHES the record, which is later - and
// when the record was created already carrying its verdict (run A's id=16 appeared as `HOLD id=16
// seq=11 verdict=bridge flags=0x1`, the verdict predating the record) verdict_age_ms OVER-READS the
// armed interval by that match latency, about 0.5 s on that case. The bound's own clock is the
// agent's QGATOASTACK ack_wait_ms, measured from the suppression itself; these two fields exist to
// ATTRIBUTE what fills the interval - how much is the listing cadence and how much the send - which
// ack_wait_ms alone cannot say. Jev scored this pair 0.39/0.52 for deciding the bound by itself.
// A NEW LINE, never a field on FWD_RTT or SENT: a0-lib.sh:198 anchors both of those seds at
// end-of-line (`ok=1$`, `: OK$`), so an appended field would silently stop its delivery counters
// from matching and a counter reading zero deliveries looks like a product failure, not an
// instrument change (Jev instrument_shape=new_additive_line 1.00, field_placement_safe 0.84).
// Logged only on an ACKED forward: without the ack there is no interval to report, and the
// failure path already says so.
static void FwdWaitLog(uint32_t id, ULONGLONG verdictTick, ULONGLONG tSend, ULONGLONG tAck)
{
    if (!verdictTick) { BLog(L"FWDWAIT id=%u verdict_age_ms=-1 wait_ms=-1 (no verdict: forwarded blind)", id); return; }
    // The shadow worker can re-store a verdict for the same id while this pass runs, so a tick from
    // after the send is possible: clamped, never printed as an underflowed unsigned.
    BLog(L"FWDWAIT id=%u verdict_age_ms=%llu wait_ms=%llu", id,
         (unsigned long long)(tAck  > verdictTick ? tAck  - verdictTick : 0),
         (unsigned long long)(tSend > verdictTick ? tSend - verdictTick : 0));
}

struct ShadowJob
{
    uint32_t id = 0;
    std::wstring aumid, title;
    long long creationFt = 0;
    bool packaged = false;   // a packaged (PFN!App) sender: its foreground activation is UWP's, never a COM call we can make
    std::wstring payloadW;   // filled on the worker once a payload is in hand (the action plan reads it as text)
    ULONGLONG queuedTick = 0;   // enqueued by the listing; CLSWAIT says how long it sat before the worker took it
    ULONGLONG prepMs = 0;       // ShadowClassify's own WinRT reads on the listing thread, before the enqueue
};

static struct
{
    CRITICAL_SECTION lock;                  // guards q; CsGuard only
    std::deque<ShadowJob> q;                // capped 32; overflow drops the OLDEST (logged)
    HANDLE evt = nullptr, stopEvt = nullptr;
    HANDLE worker = nullptr, walWatch = nullptr;
    HANDLE walEvt = nullptr;                // auto-reset: "wpndatabase.db* just changed"
    bool armed = false;
} g_shadow;
// The WAL watcher armed (set by WalWatchThread once its directory handle is open). It paces WpnCorrelate's retries only;
// it never triggers a listing (see g_etwHit).
static volatile LONG g_walArmed = 0;

// Push replacement for WpnCorrelate's blind retry sleep (owner directive: prefer push over
// poll): watch the notification store's directory and signal walEvt whenever
// wpndatabase.db* changes - a fresh toast's row lands as a -wal append, which is exactly
// the moment a retry becomes worth making. Fail-open: if the watch cannot arm (or dies),
// walEvt simply never fires and the worker's bounded waits time out into the same pacing
// the old blind retry had. This thread signals; it never reads file content.
static DWORD WINAPI WalWatchThread(LPVOID)
{
    NameThisThread(L"notifhost: wal-watch");
    // A THROW HERE ENDS THIS THREAD, NOT THE BRIDGE (census P10): it had no handler, and a C++ throw on any thread of
    // this process is std::terminate. The watch is then off, which is the fail-open state above. The loop's buffer is
    // this frame's own (it was a vector) and the handler's log line is guarded, so the handler cannot throw again.
    HANDLE h = INVALID_HANDLE_VALUE;
    try
    {
    wchar_t la[MAX_PATH] = { 0 };
    if (!GetEnvironmentVariableW(L"LOCALAPPDATA", la, RTL_NUMBER_OF(la))) return 0;
    std::wstring dir = std::wstring(la) + L"\\Microsoft\\Windows\\Notifications";
    h = CreateFileW(dir.c_str(), FILE_LIST_DIRECTORY,
                    FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, nullptr,
                    OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, nullptr);
    if (h == INVALID_HANDLE_VALUE)
    { BLog(L"WALWATCH unavailable (%lu) - timed-retry fallback", GetLastError()); return 0; }
    BLog(L"WALWATCH armed dir=%s", dir.c_str());
    InterlockedExchange(&g_walArmed, 1);
    DWORD buf[8192 / sizeof(DWORD)];   // DWORD-aligned, as ReadDirectoryChangesW requires
    BYTE* const b0 = (BYTE*)buf;
    for (;;)
    {
        if (WaitForSingleObject(g_shadow.stopEvt, 0) == WAIT_OBJECT_0) break;
        DWORD ret = 0;
        if (!ReadDirectoryChangesW(h, buf, (DWORD)sizeof(buf), FALSE,
                FILE_NOTIFY_CHANGE_LAST_WRITE | FILE_NOTIFY_CHANGE_SIZE |
                FILE_NOTIFY_CHANGE_FILE_NAME, &ret, nullptr, nullptr))
            break;                           // cancelled at shutdown / dir gone
        // Any change to wpndatabase.db / -wal / -shm counts; a buffer overflow (ret==0,
        // "changes lost") counts too - over-signaling only wakes a retry early.
        bool hit = (ret == 0);
        for (BYTE* p = b0;
             !hit && ret && p + sizeof(FILE_NOTIFY_INFORMATION) <= b0 + ret; )
        {
            FILE_NOTIFY_INFORMATION* fi = (FILE_NOTIFY_INFORMATION*)p;
            if (fi->FileNameLength >= 14 * sizeof(wchar_t) &&
                _wcsnicmp(fi->FileName, L"wpndatabase.db", 14) == 0)
                hit = true;
            if (!fi->NextEntryOffset) break;
            p += fi->NextEntryOffset;
        }
        if (hit)
            SetEvent(g_shadow.walEvt);   // NOT the listing's trigger: a listing writes this database too (see g_etwHit)
    }
    }
    catch (...) { try { BLogE(L"WALWATCH thread threw - the watch is off, retries take the timed fallback"); } catch (...) {} }
    if (h != INVALID_HANDLE_VALUE) CloseHandle(h);
    return 0;
}

// The acquisition ladder for ONE toast + the CLASSIFY line. Runs on the shadow worker.
// Defined with the activator cache further down; ShadowClassifyWork reads the cache and starts lookups (C3861 in CI 37553977560).
static ToastActActivator ActivatorResolveNow(std::wstring const& aumid, std::wstring& clsid, const wchar_t*& src);
static std::shared_ptr<ToastActLookupHandoff> ShortcutScanHandoff();

static void ShadowClassifyWork(ShadowJob& j)
{
    try
    {
        // tier 1 ETW signal (non-blocking ring scan) + ONE targeted wpndb read per
        // candidate -> tier 2 wpndatabase correlate (the ETW-down fallback, bounded,
        // WAL-watch paced) -> tier 3 none. Fail-open at every rung; a "bridge" verdict is
        // earned only by a clean acquisition + classifier match: corr in {id-ok,
        // sig-unique} on tier 1, corr=ok on tier 2 (design 10.20.2).
        ULONGLONG t0 = GetTickCount64();
        const char* src = "none";                     // etw-sig|listener-id|db|none
        const char* corr = "none";
        const wchar_t* verdict = L"window";           // fail-open default (tier 3)
        std::wstring signals = L"none";
        std::vector<EtwToastRec> sigs;
        // THE ACTION PLAN (ADR-toasts 11), decided here with the verdict from the same payload. Row 4 (real-choice
        // buttons) is bridge ONLY if every banner button can be carried as a dom0 action; rows 5/6 are bridge as
        // before and carry what they can (protocol buttons, the default click).
        // THE ACTIVATOR LOOKUP NEVER DELAYS A ROUTE THAT DOES NOT DEPEND ON IT (guest-test regression 2026-10-07: a
        // cold 3.4 s lookup for a sender WITHOUT an activator pushed an informational toast's verdict past the listing's
        // budget and it lost forwarding). The cache is asked without blocking; a miss STARTS the lookup in the background
        // (its result warms the cache for the sender's next toast) and is awaited - within kToastActRouteLookupBudgetMs -
        // only for a toast whose route depends on it (row-4 COM buttons, ToastActRouteNeedsActivator); not done in time,
        // that toast takes the window path (the user keeps the guest's buttons). An informational toast is published at
        // once, its default click left out this time and the reason logged.
        std::wstring actClsid;
        const wchar_t* actSrc = L"not-asked";
        ToastActActivator actState = ToastActActivator::Unknown;
        ToastActPlan plan;                            // !ok, no actions, until a payload says otherwise
        plan.refusal = L"no payload (fail-open)";
        int lastRow = 0;                              // the classifier's row, carried to the SENT line's assertion
        auto decide = [&](ToastClass const& k, bool clean) {
            signals = WpnSignalSlug(k);
            lastRow = k.row;
            if (!clean) return;                       // only a clean acquisition may say "bridge" (unchanged)
            if (k.row >= 4 && k.row <= 6)
            {
                if (!j.packaged)                      // a packaged sender's foreground activation is never carried: nothing to ask
                {
                    // a registry read + a map read, never a scan on this thread (ActivatorResolveNow)
                    actState = ActivatorResolveNow(j.aumid, actClsid, actSrc);
                    if (actState == ToastActActivator::Unknown)   // the shortcut map is not built yet (the first seconds of a run)
                    {
                        const bool routeNeedsIt = ToastActRouteNeedsActivator(j.payloadW.c_str(), j.payloadW.size(), k, j.packaged);
                        auto h = ShortcutScanHandoff();
                        if (routeNeedsIt && h)
                        {
                            std::wstring ignored; const wchar_t* ignoredSrc = nullptr;
                            if (h->WaitFor(kToastActRouteLookupBudgetMs, ignored, ignoredSrc)) actState = ActivatorResolveNow(j.aumid, actClsid, actSrc);
                            if (actState == ToastActActivator::Unknown)
                            {
                                // A row-4 toast past its budget: the guest's buttons stay with the user on the window path, and the
                                // map, once built, serves the next toast.
                                actSrc = L"budget-exceeded";
                                BLogE(L"ACTIVATOR id=%u aumid=%s: shortcut scan not done within the %llu ms budget, this toast takes the window path",
                                     j.id, j.aumid.c_str(), (ULONGLONG)kToastActRouteLookupBudgetMs);
                            }
                        }
                        else
                            // An informational toast's route does not depend on the map; its default click is not carried this time.
                            BLog(L"ACTIVATOR id=%u aumid=%s: shortcut map not built yet (%s), not awaited for an informational toast", j.id, j.aumid.c_str(), actSrc);
                    }
                }
                ToastActCtx ctx{ j.packaged, actState };
                plan = ToastActionsBuild(j.payloadW.c_str(), j.payloadW.size(), k, ctx);
            }
            if (k.row == 4) verdict = plan.ok ? L"bridge" : L"window";
            else verdict = ToastRouteName(k.route);
            if (k.route == ToastRouteBridge && !plan.ok)  // rows 5/6 refused (a protocol button without a URI): rule 4
                verdict = L"window";
        };
        const char* etw = EtwTierLookup(j.id, j.aumid, j.creationFt, &sigs);
        // NO WAIT FOR THE SIGNAL. The agent's session delivers to the proxy on a 1 s FlushTimer (etwproxy.c; 1 s is the
        // platform minimum for a real-time session), so a listener-triggered classify can outrun the toast's own frames:
        // in today's win11r runs 19 classifications found no signal and the toast's own signal arrived 1-2 s later
        // (scratchpad/toaststack-1124). The old catch-up (two 800 ms waits on ANY frame) ended within milliseconds on other
        // apps' trailing frames and handed those toasts to the database correlation. A wait is not the fix (owner
        // 2026-11-24: "classification errors and timeouts should not happen"; memory no-timeouts-sanctioned-paths-hard-fail:
        // remove the cause, never bound the wait): the signal only ever supplied the row id, and the listener's own toast
        // id IS that row id (WinRT; idnum == row_id rig-proven 2026-09-06, and in all 19 cases). So with the tier live and
        // no signal yet, the same id-keyed targeted read runs on the listener's id (src=listener-id), ownership checked
        // against the listener aumid as for a signal; its fallback window anchors on the listener's creation time. Both
        // id and aumid come from WinRT here, so no pipe frame can steer the read.
        // ANOTHER TOAST'S SIGNAL NEVER ANSWERS FOR THIS ONE (WPNTGTTEXTMISMATCHS3III, measured 2026-12-06 on 4.3.49.1705:
        // an informational toast and a reminder from one app with one title, listed in the same second - the informational
        // id=6's candidates held the reminder's signal, id 7, newest first; its row had the same app and the same first text,
        // so id 6 read corr=id-ok and row 3 from id 7's payload). A signal's id IS a row id and this toast's own row id is
        // j.id, so a signal naming another id is another toast's: it is dropped. Whenever no survivor carries j.id, the
        // listener's id is put FIRST (Mythos re-audit 2026-12-06: keyed only when none survived, another toast's id-less
        // frames left the own row to a fallback narrowed by THAT toast's tag, which excludes it - window, not this row).
        if (strcmp(etw, "sig-hit") == 0 && j.id != 0)
        {
            sigs.erase(std::remove_if(sigs.begin(), sigs.end(),
                                      [&](EtwToastRec const& s) { return s.notifIdNum != 0 && s.notifIdNum != (uint64_t)j.id; }),
                       sigs.end());
            if (sigs.empty()) etw = "sig-none";
        }
        bool listenerKeyed = false;
        if ((strcmp(etw, "sig-none") == 0 || strcmp(etw, "sig-hit") == 0) && g_etw.state == ETW_STATE_LIVE && j.id != 0 &&
            std::none_of(sigs.begin(), sigs.end(), [&](EtwToastRec const& s) { return s.notifIdNum == (uint64_t)j.id; }))
        {
            if (strcmp(etw, "sig-none") == 0) sigs.clear();
            EtwToastRec own{};
            own.aumid = j.aumid;
            own.notifIdNum = j.id;
            own.eventFt = j.creationFt;
            sigs.insert(sigs.begin(), own);
            listenerKeyed = true;
        }
        if (strcmp(etw, "sig-hit") == 0 || listenerKeyed)
        {
            // A signal EXISTS for this toast (or the listener's own id stands in for it): the
            // targeted read answers it - and owns the outcome. On any non-clean corr (norow, mismatch, ambiguous, db-fail) the
            // verdict stays the fail-open window WITHOUT falling to WpnCorrelate: the DB
            // rung is the ETW-DOWN fallback, not a second guess at a row the precise
            // signal-keyed read already failed to pin (rig drill 10.20.5#5 asserts
            // exactly this: fire+purge-the-row => corr=id-norow => window, not db).
            WpnTarget t = WpnTargetedRead(j.id, sigs, j.aumid, j.title, g_shadow.walEvt);
            corr = t.corr;
            if (!t.payload.empty())                   // only on id-ok / sig-unique
            {
                src = (listenerKeyed && strcmp(etw, "sig-none") == 0) ? "listener-id" : "etw-sig";   // a signal existed: etw-sig
                j.payloadW = WpnPayloadToW(t.payload);
                ToastClass k = ClassifyToastXmlBytes(t.payload.data(), t.payload.size());
                decide(k, strcmp(t.corr, "id-ok") == 0 || strcmp(t.corr, "sig-unique") == 0);
            }
        }
        else                                          // no signal (sig-none/down/off): DB rung
        {
            WpnCorr c = WpnCorrelate(j.aumid, j.creationFt, j.title, j.id, g_shadow.walEvt);
            corr = c.corr;
            if (!c.payload.empty())
            {
                src = "db";
                j.payloadW = WpnPayloadToW(c.payload);
                ToastClass k = ClassifyToastXmlBytes(c.payload.data(), c.payload.size());
                decide(k, strcmp(c.corr, "ok") == 0);  // only a clean correlation may say "bridge"
            }
        }
        // actions=: what the forward will carry ("default:com,b0:protocol"), "none", or "refused:<why>" (then a
        // row-4 toast is window). activator=: where the sender's toast activator came from, when it was asked.
        // ERROR when the classification failed: no clean acquisition, so the toast takes the fail-open window verdict.
        // That does not happen in normal operation (owner 2026-11-24) - it is a sign of something going wrong.
        const bool idRead = strcmp(src, "etw-sig") == 0 || strcmp(src, "listener-id") == 0;
        const bool clean = (idRead && (strcmp(corr, "id-ok") == 0 || strcmp(corr, "sig-unique") == 0)) ||
                           (strcmp(src, "db") == 0 && strcmp(corr, "ok") == 0);
        (clean ? BLog : BLogE)(
             L"CLASSIFY id=%u src=%hs etw=%hs verdict=%s row_latency=%lums signals=%s corr=%hs actions=%s activator=%s%s%s%s",
             j.id, src, etw, verdict, (DWORD)(GetTickCount64() - t0), signals.c_str(), corr, ToastActSlug(plan).c_str(),
             actSrc, plan.defaultNote ? L" default-not-carried=" : L"", plan.defaultNote ? plan.defaultNote : L"",
             clean ? L"" : L" - classification FAILED: no clean payload, fail-open window verdict");
        // Record exactly what was logged, so the route a later poll pass takes is the verdict an
        // operator can read in the log - not a second, separately-derived opinion.
        VerdictStorePut(j.id, (wcscmp(verdict, L"bridge") == 0) ? ToastRouteBridge : ToastRouteWindow, plan, actClsid, lastRow);
        // row_latency starts when the worker takes the job; the listing enqueued it earlier. A NEW line, never a field on
        // CLASSIFY (its shape is baselined by the log sweep). AFTER the store: logged before it, it delayed the verdict it
        // times (win11r-fix S2 12-03: CLASSIFY :26, CLSWAIT :27, the agent's no-verdict claim won at :27.833).
        if (j.queuedTick) BLog(L"CLSWAIT id=%u prep_ms=%llu queued_ms=%llu", j.id, j.prepMs, t0 > j.queuedTick ? t0 - j.queuedTick : 0ULL);
    }
    catch (...)
    {
        BLogE(L"CLASSIFY id=%u src=none etw=probe-threw verdict=window row_latency=0ms signals=none corr=probe-threw actions=none activator=not-asked", j.id);
    }
}

static DWORD WINAPI ShadowWorkerThread(LPVOID)
{
    NameThisThread(L"notifhost: shadow-worker");
    // No COM apartment here, as before: this thread's work is sqlite, the ETW ring and the classifier. The toast-
    // activator lookup it asks for (ADR-toasts 11) runs on a short-lived STA thread of its own, bounded
    // (ResolveToastActivator), so nothing this thread already does changes and nothing it waits on is unbounded.
    for (;;)
    {
        HANDLE hs[2] = { g_shadow.stopEvt, g_shadow.evt };
        if (WaitForMultipleObjects(2, hs, FALSE, INFINITE) == WAIT_OBJECT_0) return 0;
        for (;;)
        {
            // A THROW COSTS ONE JOB, NOT THE BRIDGE (census P10): the job's move out of the queue sat outside
            // ShadowClassifyWork's own try. The toast it carried gets no verdict from here, and its listing's bound
            // publishes `window` for it, as for any verdict that does not come in time.
            try
            {
                ShadowJob j;
                {
                    CsGuard g(&g_shadow.lock);
                    if (g_shadow.q.empty()) break;
                    j = std::move(g_shadow.q.front());
                    g_shadow.q.pop_front();
                }
                ShadowClassifyWork(j);
            }
            catch (...) { try { BLogE(L"SHADOW worker: a job threw outside its classify guard - dropped, the worker goes on"); } catch (...) {} }
            if (WaitForSingleObject(g_shadow.stopEvt, 0) == WAIT_OBJECT_0) return 0;
        }
    }
}

static void ShadowWorkerStart()
{
    InitializeCriticalSection(&g_shadow.lock);
    VerdictInit();
    g_shadow.evt = CreateEventW(nullptr, FALSE, FALSE, nullptr);
    g_shadow.stopEvt = CreateEventW(nullptr, TRUE, FALSE, nullptr);
    g_shadow.walEvt = CreateEventW(nullptr, FALSE, FALSE, nullptr);
    if (!g_shadow.evt || !g_shadow.stopEvt || !g_shadow.walEvt)
    { BLog(L"SHADOW event create failed %lu - CLASSIFY lines disabled this run", GetLastError()); return; }
    g_shadow.worker = CreateThread(nullptr, 0, ShadowWorkerThread, nullptr, 0, nullptr);
    g_shadow.walWatch = CreateThread(nullptr, 0, WalWatchThread, nullptr, 0, nullptr);
    g_shadow.armed = (g_shadow.worker != nullptr);
    if (!g_shadow.armed)
        BLog(L"SHADOW worker create failed %lu - CLASSIFY lines disabled this run", GetLastError());
}

static void ShadowWorkerStop()
{
    if (g_shadow.stopEvt) SetEvent(g_shadow.stopEvt);
    if (g_shadow.walWatch)
    {
        CancelSynchronousIo(g_shadow.walWatch);        // unblock ReadDirectoryChangesW
        WaitForSingleObject(g_shadow.walWatch, 3000);  // bounded joins throughout
        CloseHandle(g_shadow.walWatch);
        g_shadow.walWatch = nullptr;
    }
    if (g_shadow.worker)
    {
        WaitForSingleObject(g_shadow.worker, 3000);
        CloseHandle(g_shadow.worker);
        g_shadow.worker = nullptr;
    }
    g_shadow.armed = false;
}

// Poll-thread side: dedupe + SUPPAPI + capture + FIXED-COST enqueue. Never blocks on
// acquisition (the heartbeat contract); every throw swallowed.
static void ShadowClassify(WinUserNotification const& un, uint32_t id, std::wstring const& aumid)
{
    try
    {
        static std::unordered_set<uint32_t> logged;   // poll-thread only ("exactly one line")
        if (logged.size() > 1000) logged.clear();     // bound; a re-log after clear is harmless
        if (!logged.insert(id).second) return;        // retried (unforwarded) toast: already logged
        const ULONGLONG enter = GetTickCount64();     // CLSWAIT prep_ms: id=7 (win11r 12-03) listed :58, SUPPAPI :00
        try
        {
            auto bind = un.Notification().Visual().GetBinding(KnownNotificationBindings::ToastGeneric());
            if (bind)
            {
                std::wstring hints;
                for (auto const& kv : bind.Hints())
                { hints += kv.Key().c_str(); hints += L'='; hints += kv.Value().c_str(); hints += L';'; }
                BLog(L"SUPPAPI id=%u template=%s hints=%s", id, bind.Template().c_str(),
                     hints.empty() ? L"-" : hints.c_str());
            }
            else BLog(L"SUPPAPI id=%u template=<no-toastgeneric-binding> hints=-", id);
        }
        catch (...) { BLog(L"SUPPAPI id=%u template=<threw> hints=-", id); }

        long long creationFt = 0;
        try { creationFt = un.CreationTime().time_since_epoch().count(); } catch (...) {}
        auto tb = FirstTexts(un);
        ShadowJob j;
        j.id = id; j.aumid = aumid; j.title = tb.substr(0, tb.find(L'\x1f')); j.creationFt = creationFt;
        j.packaged = AumidPackaged(un, aumid);   // a cheap WinRT read, like the aumid: the action plan needs it
        if (!g_shadow.armed) return;                  // no worker: no verdict is stored
        j.queuedTick = GetTickCount64();
        j.prepMs = j.queuedTick - enter;
        bool overflow = false;
        {
            CsGuard g(&g_shadow.lock);
            if (g_shadow.q.size() >= 32) { g_shadow.q.pop_front(); overflow = true; }
            g_shadow.q.push_back(std::move(j));
        }
        // WARN, not ERROR: the line says measure-only, so a dropped job here is a gap in a MEASUREMENT
        // path, not a lost product notification. The "nothing lost" P1 is about notifications the
        // user should have seen. Downgraded deliberately rather than left loud on the word "dropped".
        if (overflow) BLogW(L"SHADOWQ overflow - oldest job dropped (measure-only)");
        SetEvent(g_shadow.evt);
    }
    catch (...)
    {
        BLogE(L"CLASSIFY id=%u src=none etw=enqueue-threw verdict=window row_latency=0ms signals=none corr=probe-threw", id);
    }
}

// --dump-wpndb [N]: the 3.4.1 probe artifact - schema + latest N rows, each with the shadow
// verdict, on stdout (narrow stream throughout; %ls converts in place). Exit: 0 ok, 2 no
// winsqlite3, 3 cannot open, 4 SCHEMA MISMATCH - non-zero so a harness can gate on it.
static int DumpWpnDbMain(int limit)
{
    WpnSql* q = WpnSqlGet();
    if (!q) { printf("WPNDB FAIL: winsqlite3.dll unavailable\n"); return 2; }
    std::string err;
    sqlite3* db = WpnOpen(q, &err);
    if (!db)
    { printf("WPNDB FAIL: cannot open %s: %s\n", Utf8(WpnDbPath()).c_str(), err.c_str()); return 3; }
    printf("WPNDB path=%s\n", Utf8(WpnDbPath()).c_str());
    sqlite3_stmt* st = nullptr;
    if (q->prepare_v2(db, "SELECT name, sql FROM sqlite_master WHERE type='table' ORDER BY name",
                      -1, &st, nullptr) == WPN_SQLITE_OK)
    {
        while (q->step(st) == WPN_SQLITE_ROW)
        {
            std::string name = WpnColStr(q, st, 0);
            printf("TABLE %s\n", name.c_str());
            if (name == "Notification" || name == "NotificationHandler")
                printf("SCHEMA %s\n", WpnColStr(q, st, 1).c_str());
        }
        q->finalize(st);
    }
    std::string sql = std::string(kWpnSelectSql) + "ORDER BY n.ArrivalTime DESC LIMIT ?1";
    st = nullptr;
    if (q->prepare_v2(db, sql.c_str(), -1, &st, nullptr) != WPN_SQLITE_OK)
    {
        printf("WPNDB SCHEMA MISMATCH: %s (need Notification{Id,HandlerId,Type,Payload,Tag,Group,"
               "ArrivalTime} join NotificationHandler{RecordId,PrimaryId})\n", q->errmsg(db));
        q->close_v2(db);
        return 4;
    }
    q->bind_int64(st, 1, limit > 0 ? limit : 20);
    int rows = 0;
    while (q->step(st) == WPN_SQLITE_ROW)
    {
        rows++;
        long long nid = q->column_int64(st, 0);
        std::string aumid = WpnColStr(q, st, 1);
        long long arrival = q->column_int64(st, 2);
        std::string tag = WpnColStr(q, st, 3), grp = WpnColStr(q, st, 4);
        std::string payload = WpnColStr(q, st, 5), type = WpnColStr(q, st, 6);
        char iso[40] = "?";
        FILETIME ft;
        ft.dwLowDateTime = (DWORD)((unsigned long long)arrival & 0xFFFFFFFFull);
        ft.dwHighDateTime = (DWORD)((unsigned long long)arrival >> 32);
        SYSTEMTIME sy;
        if (FileTimeToSystemTime(&ft, &sy))
            sprintf_s(iso, "%04u-%02u-%02uT%02u:%02u:%02uZ",
                      sy.wYear, sy.wMonth, sy.wDay, sy.wHour, sy.wMinute, sy.wSecond);
        ToastClass k = ClassifyToastXmlBytes(payload.data(), payload.size());
        printf("ROW id=%lld type=%s aumid=%s arrival=%lld (%s) tag=%s group=%s verdict=%ls "
               "row=%d reason=\"%ls\"\n",
               nid, type.c_str(), aumid.c_str(), arrival, iso, tag.c_str(), grp.c_str(),
               ToastRouteName(k.route), k.row, k.reason);
        printf("PAYLOAD %s\n", payload.c_str());
    }
    q->finalize(st);
    q->close_v2(db);
    printf("WPNDB OK rows=%d\n", rows);
    return 0;
}

// ==================== actionable buttons (docs/ADR-toasts.md 11) ===========================
// The impure half of toastactions.h: who the sender's toast activator is, how a click is carried
// out, and what happens when it cannot be. The pure half (which actions a toast gets, the bounded
// table, the dispatch, the choice after a failure) is in the header and in toastactions_test.cpp.
//
// PROCESSES AND THREADS (review 2026-10-07, two rounds: every wait bounded, no leak, no existing thread
// changes apartment). The Start-menu shortcuts are read ONCE per run by a lowest-priority STA thread
// started with the bridge (ShortcutScanThread); per sender the activator is a registry read plus a map
// read, on the shadow worker, never a scan; only a row-4 COM toast waits for a scan still running,
// within kToastActRouteLookupBudgetMs (ToastActLookupHandoff). A CLICK is carried out by a short-lived CHILD PROCESS
// (`notifhost --act-exec <file>`, same user and session, CreateProcess - no Task Scheduler, no /tr
// limit): ShellExecute and a CLSCTX_LOCAL_SERVER CoCreateInstance/Activate may never return, and a
// process can be terminated where a thread cannot be cancelled. The main loop spawns the child, keeps
// its handle in the wait array (its exit wakes the loop), reaps it (the exit code is the outcome) or
// TERMINATES it at kToastActClickBoundMs (the decision-3 failure, exactly once: ToastActClickLedger),
// with at most kToastActInflightMax children at once (a refused click is a failure the user is told
// about). Only the main loop sends on the dom0 connection (sends are sequential), so the error notice
// goes from there too.

// --- who answers a toast activation for this AUMID ----------------------------------------
// The shell finds a Win32 app's toast activator in two places, both read as the shell reads them:
//   1. HKCR\AppUserModelId\<AUMID>  CustomActivator = "{CLSID}"  (REG_SZ) - the ToastNotificationManagerCompat
//      scheme modern unpackaged apps use (tools/toastfire's com-activator method writes exactly this);
//   2. a Start-menu shortcut (per-user or all-users Programs folder) whose property store carries
//      System.AppUserModel.ID = the AUMID and System.AppUserModel.ToastActivatorCLSID - the classic
//      installer-written registration.
// 1. is a registry read per toast (microseconds; HKCR merges HKCU\Software\Classes over HKLM's, as the shell sees
// it; an AUMID with '\' cannot be registered there - it would nest keys). 2. is read ONCE per bridge run into a map
// (toastactions.h ToastActShortcutMap) by a thread at the lowest priority in background mode, started with the
// bridge, refreshed at most once per TTL on a miss - never per sender and never on the classifier's thread (guest
// measurement 2026-10-07: a per-sender scan beside the classifier on 2 vCPUs tripled the first toast's latency).
static const PROPERTYKEY kPkeyAppUserModelId         = { { 0x9F4C2855, 0x9F79, 0x4B39, { 0xA8, 0xD0, 0xE1, 0xD4, 0x2D, 0xE1, 0xD5, 0xF3 } }, 5 };
static const PROPERTYKEY kPkeyToastActivatorClsid    = { { 0x9F4C2855, 0x9F79, 0x4B39, { 0xA8, 0xD0, 0xE1, 0xD4, 0x2D, 0xE1, 0xD5, 0xF3 } }, 26 };
static const int         kLnkScanMaxDepth = 4;
static const int         kLnkScanMaxFiles = 4096;   // the whole Start menu, both Programs folders (typically 50-300 shortcuts)

static CRITICAL_SECTION g_activatorLock;
static bool g_activatorLockInit = false;
static ToastActShortcutMap g_shortcutMap;
static void ActivatorLockEnsure() { if (!g_activatorLockInit) { InitializeCriticalSection(&g_activatorLock); g_activatorLockInit = true; } }

static std::wstring LowerW(std::wstring s) { for (auto& c : s) if (c >= L'A' && c <= L'Z') c = (wchar_t)(c + 32); return s; }

static bool ClsidStringValid(std::wstring const& s)
{
    CLSID c;
    return !s.empty() && s.size() <= 40 && SUCCEEDED(CLSIDFromString(s.c_str(), &c));
}

static std::wstring ActivatorFromRegistry(std::wstring const& aumid)
{
    if (aumid.find(L'\\') != std::wstring::npos) return L"";
    HKEY k;
    std::wstring key = L"AppUserModelId\\" + aumid;
    if (RegOpenKeyExW(HKEY_CLASSES_ROOT, key.c_str(), 0, KEY_QUERY_VALUE, &k) != ERROR_SUCCESS) return L"";
    wchar_t buf[64] = { 0 }; DWORD cb = sizeof(buf) - sizeof(wchar_t), type = 0;
    LSTATUS st = RegQueryValueExW(k, L"CustomActivator", nullptr, &type, (BYTE*)buf, &cb);
    RegCloseKey(k);
    if (st != ERROR_SUCCESS || type != REG_SZ) return L"";
    std::wstring s(buf);
    return ClsidStringValid(s) ? s : L"";
}

// One Programs folder, recursively, EVERY shortcut: AUMID -> ToastActivatorCLSID ("" for a shortcut carrying the
// AUMID without an activator). Bounded; `files` counts the .lnk files opened across the whole scan. Needs the
// caller's COM apartment (IShellLink is apartment-threaded).
static void ShortcutScanDir(std::wstring const& dir, int depth, int& files, std::unordered_map<std::wstring, std::wstring>& out)
{
    if (depth > kLnkScanMaxDepth || files >= kLnkScanMaxFiles) return;
    WIN32_FIND_DATAW fd;
    HANDLE fh = FindFirstFileW((dir + L"\\*").c_str(), &fd);
    if (fh == INVALID_HANDLE_VALUE) return;
    do {
        if (fd.cFileName[0] == L'.' && (fd.cFileName[1] == 0 || (fd.cFileName[1] == L'.' && fd.cFileName[2] == 0))) continue;
        std::wstring path = dir + L"\\" + fd.cFileName;
        if (fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY)
        {
            if (fd.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) continue;   // no junction walks
            ShortcutScanDir(path, depth + 1, files, out);
            if (files >= kLnkScanMaxFiles) break;
            continue;
        }
        size_t n = wcslen(fd.cFileName);
        if (n < 5 || _wcsicmp(fd.cFileName + n - 4, L".lnk") != 0) continue;
        if (++files > kLnkScanMaxFiles) break;
        winrt::com_ptr<IShellLinkW> link;
        if (FAILED(CoCreateInstance(__uuidof(ShellLink), nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(link.put())))) continue;
        auto pf = link.try_as<IPersistFile>();
        if (!pf || FAILED(pf->Load(path.c_str(), STGM_READ))) continue;
        auto store = link.try_as<IPropertyStore>();
        if (!store) continue;
        PROPVARIANT pvId; PropVariantInit(&pvId);
        std::wstring key;
        if (SUCCEEDED(store->GetValue(kPkeyAppUserModelId, &pvId)) && pvId.vt == VT_LPWSTR && pvId.pwszVal && pvId.pwszVal[0])
            key = LowerW(pvId.pwszVal);
        PropVariantClear(&pvId);
        if (key.empty()) continue;                      // an ordinary shortcut: no AUMID
        std::wstring clsid;
        PROPVARIANT pvClsid; PropVariantInit(&pvClsid);
        if (SUCCEEDED(store->GetValue(kPkeyToastActivatorClsid, &pvClsid)) && pvClsid.vt == VT_CLSID && pvClsid.puuid)
            clsid = GuidStr(*pvClsid.puuid);
        PropVariantClear(&pvClsid);
        auto it = out.find(key);
        if (it == out.end() || (it->second.empty() && !clsid.empty())) out[key] = clsid;   // several shortcuts, one AUMID: an activator wins
    } while (FindNextFileW(fh, &fd));
    FindClose(fh);
}

static int ShortcutScanAll(std::unordered_map<std::wstring, std::wstring>& out)
{
    int files = 0;
    static const int folders[2] = { CSIDL_PROGRAMS, CSIDL_COMMON_PROGRAMS };
    for (int csidl : folders)
    {
        wchar_t p[MAX_PATH] = { 0 };
        if (FAILED(SHGetFolderPathW(nullptr, csidl, nullptr, SHGFP_TYPE_CURRENT, p)) || !p[0]) continue;
        ShortcutScanDir(p, 0, files, out);
    }
    return files;
}

// THE ONE SCAN: a thread at the lowest priority in background mode (the policy is a rule in toastactions.h, with its
// knob), its own STA; the whole map is swapped in at the end, whether or not anyone is waiting for it.
static DWORD WINAPI ShortcutScanThread(LPVOID)
{
    NameThisThread(L"notifhost: shortcut-scan");
    const ToastActScanPolicy pol = ToastActScanPolicyGet();
    if (pol.prio == ToastActScanPrio::Lowest) SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_LOWEST);
    const bool bg = pol.backgroundIo && SetThreadPriority(GetCurrentThread(), THREAD_MODE_BACKGROUND_BEGIN);
    const bool co = SUCCEEDED(CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE));
    std::unordered_map<std::wstring, std::wstring> entries;
    int files = 0;
    const ULONGLONG t0 = GetTickCount64();
    try
    {
        // No COM apartment (CoInitializeEx failed): activator lookups are registry-only for the run.
        if (co) files = ShortcutScanAll(entries);
        else BLog(L"ACTIVATOR scan: COM init failed, the shortcut map is empty this run");
    }
    catch (...) { BLog(L"ACTIVATOR scan threw - the map holds what was read before it"); }
    unsigned withActivator = 0;
    for (auto const& kv : entries) if (!kv.second.empty()) withActivator++;
    if (bg) SetThreadPriority(GetCurrentThread(), THREAD_MODE_BACKGROUND_END);
    if (co) CoUninitialize();
    const size_t senders = entries.size();
    // THE SWAP AND ITS LINE ARE GUARDED TOO (census P10): both sat after the try, where a throw (the hand-off's publish,
    // the log line) was std::terminate. A scan that cannot end is aborted, so its waiters are released and a later
    // miss may scan again.
    bool ended = false;
    try
    {
        {
            ActivatorLockEnsure();
            CsGuard g(&g_activatorLock);
            g_shortcutMap.EndScan(std::move(entries), GetTickCount64());
            ended = true;
        }
        BLog(L"ACTIVATOR scan done: %d shortcut(s) read, %u sender(s) carry an AUMID, %u an activator, ms=%llu (%s%s); refreshed at most "
             L"once per %u min, on a miss", files, (UINT)senders, withActivator, GetTickCount64() - t0,
             pol.prio == ToastActScanPrio::Lowest ? L"lowest priority" : L"NORMAL priority", bg ? L", background mode" : L"",
             (UINT)(kToastActScanTtlMs / 60000));
    }
    catch (...)
    {
        if (!ended) { try { CsGuard g(&g_activatorLock); g_shortcutMap.AbortScan(); } catch (...) {} }
        try { BLogE(L"ACTIVATOR scan threw at its end (%s)", ended ? L"after the swap: the new map stands"
                                                                   : L"before the swap: aborted, the old map stands"); } catch (...) {}
    }
    return 0;
}

static void ShortcutScanStart(const wchar_t* reason)
{
    ActivatorLockEnsure();
    const wchar_t* why = nullptr;
    {
        CsGuard g(&g_activatorLock);
        if (!g_shortcutMap.BeginScan(GetTickCount64(), &why)) { BLog(L"ACTIVATOR scan not started (%s): %s", reason, why); return; }
    }
    HANDLE t = CreateThread(nullptr, 0, ShortcutScanThread, nullptr, 0, nullptr);
    if (!t)
    {
        const DWORD gle = GetLastError();
        { CsGuard g(&g_activatorLock); g_shortcutMap.AbortScan(); }
        BLog(L"ACTIVATOR scan thread create failed %lu (%s) - registry-only lookups until the next attempt", gle, reason);
        return;
    }
    CloseHandle(t);   // detached: it swaps the map in and exits
    BLog(L"ACTIVATOR scan started (%s): the Start menu is read once, at the lowest priority, into the AUMID -> activator map", reason);
}

// Non-blocking, any thread: the sender's activator from the registry (read now) and the shortcut map; starts the one
// scan or refresh when the map asks for it. Known / None / Unknown (the map is not built yet).
static ToastActActivator ActivatorResolveNow(std::wstring const& aumid, std::wstring& clsid, const wchar_t*& src)
{
    const std::wstring reg = ActivatorFromRegistry(aumid);
    bool refresh = false;
    ToastActActivator st;
    {
        ActivatorLockEnsure();
        CsGuard g(&g_activatorLock);
        st = g_shortcutMap.Resolve(LowerW(aumid), reg, GetTickCount64(), clsid, src, &refresh);
    }
    if (refresh) ShortcutScanStart(st == ToastActActivator::Unknown ? L"no map yet" : L"a miss against a map older than its TTL");
    return st;
}

static std::shared_ptr<ToastActLookupHandoff> ShortcutScanHandoff()
{
    ActivatorLockEnsure();
    CsGuard g(&g_activatorLock);
    return g_shortcutMap.ScanHandoff();
}

// The sender's toast activator CLSID ("{...}") or empty, waiting up to kToastActLookupBoundMs for the scan when the map
// is not built yet - for the by-hand diagnostics (--resolve-activator / --invoke-activator) only; the classification
// never waits like this (ShadowClassifyWork). *source: registry | shortcut | shortcut-no-activator | none | timeout.
static std::wstring ResolveToastActivator(std::wstring const& aumid, const wchar_t** source)
{
    *source = L"none";
    if (aumid.empty()) return L"";
    std::wstring clsid; const wchar_t* src = L"none";
    ToastActActivator st = ActivatorResolveNow(aumid, clsid, src);
    if (st == ToastActActivator::Unknown)
    {
        auto h = ShortcutScanHandoff();
        std::wstring ignored; const wchar_t* ignoredSrc = nullptr;
        if (h && h->WaitFor(kToastActLookupBoundMs, ignored, ignoredSrc)) st = ActivatorResolveNow(aumid, clsid, src);
        if (st == ToastActActivator::Unknown)
        {
            BLog(L"ACTIVATOR the shortcut scan did not finish within %llu ms - %s unknown this time", (ULONGLONG)kToastActLookupBoundMs, aumid.c_str());
            *source = L"timeout";
            return L"";
        }
    }
    *source = src;
    return clsid;
}

// A packaged (PFN!App) sender, from the listener's AppInfo when it says so, else from the AUMID's shape.
static bool AumidPackaged(WinUserNotification const& un, std::wstring const& aumid)
{
    try { if (!un.AppInfo().PackageFamilyName().empty()) return true; } catch (...) {}
    return aumid.find(L'!') != std::wstring::npos;
}

// --- the per-notification table and the clicks in flight ---------------------------------------
static CRITICAL_SECTION g_actLock;          // guards g_actTable, g_actLedger, g_actClicks, g_actFails (initialised in BridgeMain)
static ToastActTable g_actTable;
static ToastActClickLedger g_actLedger;     // admission, the click bound, one outcome per click (toastactions.h)
static uint64_t g_actClickSeq = 0;          // click tokens

// A click in flight: the toast and key (for the outcome's log line and notice), and - once the main loop has
// spawned it - the child process carrying it out, its start tick (the bound counts from here) and the
// instruction file it reads. Admitted on the reader thread, spawned/reaped/killed on the main loop.
struct ActClickInfo
{
    ToastActEntry entry;
    std::string   key;
    HANDLE        process = nullptr;   // nullptr until spawned
    DWORD         pid = 0;
    ULONGLONG     startedAt = 0;
    std::wstring  file;
};
static std::unordered_map<uint64_t, ActClickInfo> g_actClicks;   // token -> info, while the click is unresolved

// A failed click awaiting its outcome on the main loop (toastactions.h ToastActFailChoice).
struct ActFail
{
    uint32_t  guestId;
    LONG      seq;            // the hold record turned window (0: it was gone)
    bool      recordFound;
    ULONGLONG flippedAt;
    std::wstring app, title, label, detail;
    std::string key;
    ToastActEntry entry;      // for the notice text (the action is re-found in it by key)
};
static std::vector<ActFail> g_actFails;   // g_actLock; bounded by the ledger's caps + the notice give-up

// THE FAILURE PATH (Jev 2026-10-06, 0.71), from any thread: the toast's record turns `window` - the agent reopens
// the banner if it is still displayed (rule 4 of the hold) and marks the record shown; the main loop reads that
// mark within kToastActShowBoundMs and sends the dom0 error notice when there is none.
static void ActFailQueue(ToastActEntry const& entry, std::string const& key, std::wstring const& detail, const wchar_t* how)
{
    const uint32_t id = entry.guestId;
    LONG seq = 0;
    ThIpcMarkNoClaim(g_hold, id);   // the banner is the choice's only way now: no agent claim takes the record back
    const bool found = HoldVerdictSeq(id, TH_VERDICT_WINDOW, false, &seq) != TH_VERDICT_NONE;
    BLog(L"ACTION id=%u dom0=%u key=%hs %s: %s - record %s (seq %ld), banner reopened or dom0 notified", id, entry.dom0Id,
         key.c_str(), how, detail.c_str(), found ? L"turned window" : L"gone from the ring", seq);
    ActFail f;
    f.guestId = id; f.seq = seq; f.recordFound = found; f.flippedAt = GetTickCount64();
    f.app = entry.app; f.title = entry.title; f.label = L"?"; f.detail = detail;
    f.key = key; f.entry = entry;
    for (auto const& a : f.entry.plan.actions) if (a.key == key) f.label = a.label;
    {
        CsGuard g(&g_actLock);
        if (g_actFails.size() < 32) g_actFails.push_back(std::move(f));
        else BLogE(L"ACTION id=%u failure queue full - its dom0 notice is dropped (logged here instead)", id);
    }
    if (g_mainWake) SetEvent(g_mainWake);   // the main loop pumps g_actFails on every wake (no listing is asked for)
}

// --- carrying out a click (the click thread) ------------------------------------------------
struct WinToastActivator : ToastActivator
{
    static std::wstring Hr(HRESULT hr) { wchar_t b[16]; swprintf(b, RTL_NUMBER_OF(b), L"0x%08X", (unsigned)hr); return b; }
    bool Protocol(std::wstring const& uri, std::wstring& detail) override
    {
        // What the shell does for a protocol activation: open the URI as the user; no UI on failure (the
        // failure is reported through our own paths). The thread is an STA (ShellExecuteEx's requirement).
        SHELLEXECUTEINFOW sei = { sizeof(sei) };
        sei.fMask = SEE_MASK_NOASYNC | SEE_MASK_FLAG_NO_UI;
        sei.lpVerb = L"open";
        sei.lpFile = uri.c_str();
        sei.nShow = SW_SHOWNORMAL;
        if (ShellExecuteExW(&sei)) return true;
        detail = L"ShellExecute failed, Windows error " + std::to_wstring(GetLastError());
        return false;
    }
    bool Com(std::wstring const& clsid, std::wstring const& aumid, std::wstring const& args, std::wstring& detail) override
    {
        // The shell's own call for a Win32 toast activation: CoCreate the registered activator as a local
        // server (launches the app if it is not running) and Activate(aumid, arguments, inputs, count) with no
        // user input (toasts with inputs never reach this route).
        CLSID c;
        if (FAILED(CLSIDFromString(clsid.c_str(), &c))) { detail = L"activator CLSID unparseable"; return false; }
        winrt::com_ptr<INotificationActivationCallback> cb;
        HRESULT hr = CoCreateInstance(c, nullptr, CLSCTX_LOCAL_SERVER, IID_PPV_ARGS(cb.put()));
        if (FAILED(hr)) { detail = L"the sender's toast activator could not be created (CoCreateInstance " + Hr(hr) + L")"; return false; }
        hr = cb->Activate(aumid.c_str(), args.c_str(), nullptr, 0);
        if (FAILED(hr)) { detail = L"the sender's activator refused the activation (Activate " + Hr(hr) + L")"; return false; }
        return true;
    }
};

// --- the instruction file: parent -> child --------------------------------------------------------
// UTF-16LE with BOM, in the bridge's state dir: line 1 kind (protocol|com), line 2 AUMID, line 3 CLSID (empty for
// protocol), then the rest of the file verbatim = the argument (the URI, or the Activate arguments - which may
// hold anything, newlines included; nothing of ours parses it). A file rather than the command line: no quoting
// rules, no length limit, the same shape --notify-file already uses. The child deletes it after reading; the
// parent deletes it if the child never read it.
static std::wstring ActFilePath(uint64_t token)
{
    return StateDir() + L"\\act-" + std::to_wstring(GetCurrentProcessId()) + L"-" + std::to_wstring((unsigned long long)token) + L".txt";
}

static bool ActFileWrite(std::wstring const& path, ToastActEntry const& e, ToastAct const& a)
{
    std::wstring text = (a.kind == ToastActKind::Protocol ? L"protocol" : L"com");
    text += L"\n"; text += e.aumid;
    text += L"\n"; text += e.clsid;
    text += L"\n"; text += a.arg;
    std::vector<BYTE> raw; raw.push_back(0xFF); raw.push_back(0xFE);
    raw.insert(raw.end(), (const BYTE*)text.data(), (const BYTE*)text.data() + text.size() * sizeof(wchar_t));
    HANDLE h = CreateFileW(path.c_str(), GENERIC_WRITE, 0, nullptr, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (h == INVALID_HANDLE_VALUE) return false;
    DWORD wr = 0;
    const BOOL ok = WriteFile(h, raw.data(), (DWORD)raw.size(), &wr, nullptr);
    CloseHandle(h);
    return ok && wr == raw.size();
}

static bool ActFileRead(std::wstring const& path, std::wstring& kind, std::wstring& aumid, std::wstring& clsid, std::wstring& arg)
{
    HANDLE h = CreateFileW(path.c_str(), GENERIC_READ, FILE_SHARE_READ, nullptr, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (h == INVALID_HANDLE_VALUE) return false;
    std::vector<BYTE> buf(64 * 1024);
    DWORD rd = 0;
    const BOOL ok = ReadFile(h, buf.data(), (DWORD)buf.size() - 2, &rd, nullptr);
    CloseHandle(h);
    DeleteFileW(path.c_str());   // one-shot instructions, never state
    if (!ok || rd < 2 || buf[0] != 0xFF || buf[1] != 0xFE || (rd & 1)) return false;
    std::wstring all((const wchar_t*)(buf.data() + 2), (rd - 2) / sizeof(wchar_t));
    size_t n1 = all.find(L'\n');
    if (n1 == std::wstring::npos) return false;
    size_t n2 = all.find(L'\n', n1 + 1);
    if (n2 == std::wstring::npos) return false;
    size_t n3 = all.find(L'\n', n2 + 1);
    if (n3 == std::wstring::npos) return false;
    kind = all.substr(0, n1);
    aumid = all.substr(n1 + 1, n2 - n1 - 1);
    clsid = all.substr(n2 + 1, n3 - n2 - 1);
    arg = all.substr(n3 + 1);
    return kind == L"protocol" || kind == L"com";
}

// --- the child: `notifhost --act-exec <file>` -----------------------------------------------------
// One activation, in a process of its own (same user, same session, started by the bridge with CreateProcess),
// so that an activation that never answers leaves a PROCESS the bridge terminates at the bound - not a thread it
// would carry for ever. Exit: 0 carried out, 2 the activation failed (the ACTEXEC line in bridge.log has the
// HRESULT / Windows error), 3 the instructions could not be read. The same WinToastActivator the by-hand
// --invoke-activator diagnostic uses.
static int ActExecMain(const wchar_t* file)
{
    std::wstring kind, aumid, clsid, arg;
    if (!ActFileRead(file, kind, aumid, clsid, arg))
    {
        BLog(L"ACTEXEC pid=%lu: instruction file %s unreadable or malformed - nothing activated", GetCurrentProcessId(), file);
        return (int)kToastActExitBadInput;
    }
    const bool co = SUCCEEDED(CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE));
    bool ok = false;
    std::wstring detail;
    try
    {
        WinToastActivator wa;
        if (!co) detail = L"COM apartment init failed in the child";
        else ok = (kind == L"protocol") ? wa.Protocol(arg, detail) : wa.Com(clsid, aumid, arg, detail);
    }
    catch (...) { ok = false; detail = L"the activation threw"; }
    if (co) CoUninitialize();
    BLog(L"ACTEXEC pid=%lu kind=%s aumid=%s result=%s%s%s", GetCurrentProcessId(), kind.c_str(), aumid.c_str(),
         ok ? L"OK" : L"FAIL", ok ? L"" : L" detail=", ok ? L"" : detail.c_str());
    return ok ? (int)kToastActExitOk : (int)kToastActExitFailed;
}

// --- the parent: admission (reader thread), spawn / reap / kill (main loop) ------------------------

// Reader thread: dom0 invoked `key` on its notification `dom0Id`. Finds the toast in the table, admits the click
// under the ledger's cap and hands it to the main loop, which spawns the child. Everything unexpected is logged;
// a refused click is a failure (the user is told), never silence.
static void ActionInvoke(uint32_t dom0Id, std::string const& key)
{
    const wchar_t* why = nullptr;
    ToastActEntry refused;
    bool haveRefused = false;
    size_t inflight = 0;
    {
        CsGuard g(&g_actLock);
        const ULONGLONG now = GetTickCount64();
        g_actTable.Expire(now);
        const ToastActEntry* e = g_actTable.FindDom0(dom0Id);
        if (!e)
        {
            BLog(L"ACTION dom0=%u key=%hs: no forwarded toast with actions under that id (expired, dismissed, or another "
                 L"connection's id) - ignored", dom0Id, key.c_str());
            return;
        }
        const uint64_t token = ++g_actClickSeq;
        if (g_actLedger.Admit(token, now, &why))
        {
            ActClickInfo info; info.entry = *e; info.key = key;
            g_actClicks[token] = std::move(info);
        }
        else { refused = *e; haveRefused = true; }
        inflight = g_actLedger.Inflight();
    }
    if (haveRefused)
    {
        BLog(L"ACTION id=%u dom0=%u key=%hs REFUSED: %s (%u in flight) - treated as a failure",
             refused.guestId, dom0Id, key.c_str(), why ? why : L"-", (UINT)inflight);
        ActFailQueue(refused, key, why ? why : L"refused", L"REFUSED");
        return;
    }
    if (g_mainWake) SetEvent(g_mainWake);   // the main loop spawns the child on this wake
}

// Main loop: spawn the child for one admitted click. Returns false (and the caller fails the click) when it cannot.
static bool ActChildSpawn(uint64_t token, ActClickInfo& info, std::wstring& why)
{
    const ToastAct* act = nullptr;
    for (auto const& a : info.entry.plan.actions) if (a.key == info.key) act = &a;
    if (!act) { why = L"dom0 invoked an action this toast never carried"; return false; }
    // A refused click is a failure, and the user is told on the live connection.
    if (HoldSeamlessGoingDown()) { why = L"the session is going down"; return false; }
    info.file = ActFilePath(token);
    if (!ActFileWrite(info.file, info.entry, *act)) { why = L"the instruction file could not be written"; return false; }
    wchar_t self[MAX_PATH] = { 0 };
    GetModuleFileNameW(nullptr, self, RTL_NUMBER_OF(self));
    std::wstring cmd = L"\"" + std::wstring(self) + L"\" --act-exec \"" + info.file + L"\"";
    std::vector<wchar_t> cmdBuf(cmd.begin(), cmd.end()); cmdBuf.push_back(0);
    STARTUPINFOW si = { sizeof(si) }; PROCESS_INFORMATION pi = {};
    if (!CreateProcessW(nullptr, cmdBuf.data(), nullptr, nullptr, FALSE, CREATE_NO_WINDOW, nullptr, nullptr, &si, &pi))
    {
        why = L"the activation process could not be started, Windows error " + std::to_wstring(GetLastError());
        DeleteFileW(info.file.c_str());
        return false;
    }
    CloseHandle(pi.hThread);
    info.process = pi.hProcess;
    info.pid = pi.dwProcessId;
    info.startedAt = GetTickCount64();
    BLog(L"ACTION id=%u dom0=%u key=%hs kind=%s -> child pid %lu (bound %llu ms)", info.entry.guestId, info.entry.dom0Id, info.key.c_str(),
         act->kind == ToastActKind::Protocol ? L"protocol" : L"com", pi.dwProcessId, (ULONGLONG)kToastActClickBoundMs);
    return true;
}

// Main loop: the process handles of the children in flight, for the wait array (a child's exit wakes the loop).
static DWORD ActChildHandles(HANDLE* out, DWORD cap)
{
    DWORD n = 0;
    CsGuard g(&g_actLock);
    for (auto const& kv : g_actClicks)
        if (kv.second.process && n < cap) out[n++] = kv.second.process;
    return n;
}

// --- in-guest instruments for the activation path (the dom0 click itself needs a human) ------
// --resolve-activator <AUMID>: what the bridge would resolve for that sender, the way the click handler does.
//   ACTIVATOR aumid=<a> clsid=<{...}|-> source=registry|shortcut|none      exit 0 found, 2 none
// --invoke-activator <AUMID> [<arguments>]: the COM activation the click handler performs, by hand - against
//   tools/toastfire's com-activator registration this proves CoCreateInstance + Activate() end to end in the
//   guest without dom0 (toastfire records the Activate call it received).
//   INVOKE aumid=<a> clsid=<{...}> args='<args>' result=OK|FAIL detail=<why>            exit 0 ok, 2 failed
// Both run in the invoking user's session and apartment (STA, like the click thread).
static int ResolveActivatorMain(const wchar_t* aumid)
{
    const bool co = SUCCEEDED(CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE));
    const wchar_t* source = L"none";
    std::wstring clsid = ResolveToastActivator(aumid, &source);
    wprintf(L"ACTIVATOR aumid=%s clsid=%s source=%s\n", aumid, clsid.empty() ? L"-" : clsid.c_str(), source);
    if (co) CoUninitialize();
    return clsid.empty() ? 2 : 0;
}

static int InvokeActivatorMain(const wchar_t* aumid, const wchar_t* args)
{
    const bool co = SUCCEEDED(CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE));
    const wchar_t* source = L"none";
    std::wstring clsid = ResolveToastActivator(aumid, &source);
    if (clsid.empty())
    {
        wprintf(L"INVOKE aumid=%s clsid=- args='%s' result=FAIL detail=no toast activator registered for this AUMID (source=%s)\n", aumid, args ? args : L"", source);
        if (co) CoUninitialize();
        return 2;
    }
    WinToastActivator wa;
    std::wstring detail;
    const bool ok = wa.Com(clsid, aumid, args ? args : L"", detail);
    wprintf(L"INVOKE aumid=%s clsid=%s args='%s' result=%s detail=%s\n", aumid, clsid.c_str(), args ? args : L"",
            ok ? L"OK" : L"FAIL", ok ? L"Activate returned S_OK" : detail.c_str());
    BLog(L"INVOKE (by hand) aumid=%s clsid=%s result=%s %s", aumid, clsid.c_str(), ok ? L"OK" : L"FAIL", detail.c_str());
    if (co) CoUninitialize();
    return ok ? 0 : 2;
}

// --- the long-lived connection ------------------------------------------------------------
// Resident end of a named pipe; the vchan end is a --relay child spawned in this same
// session by qrexec-agent (via qrexec-client-vm). All protocol state lives here.

#define NOTIFY_MAX_FRAME 0x1000000u   // MAX_MESSAGE_SIZE, server-enforced

static HANDLE g_pipe = INVALID_HANDLE_VALUE;
static HANDLE g_rdEvt = nullptr, g_wrEvt = nullptr;   // per-direction OVERLAPPED events
static HANDLE g_connStop = nullptr;                   // manual-reset: aborts in-flight pipe i/o
static HANDLE g_reader = nullptr;
// g_connDead: defined with the bridge globals near the top (VerdictStorePut reads it).
// THE CONNECT RUNS OFF THE MAIN THREAD (Opus audit F2): ConnUp waits up to 10 + 15 + 30 + 10 s, and while the main thread
// sat in it nothing was listed - a toast that arrived then had no record, so the agent held its banner on nothing. The
// main loop starts ConnectThread, keeps listing, and reads g_connOk when the thread has ended (it sets g_mainWake).
// While it runs the main loop leaves the pipe, the reader and ConnDown alone; it cancels it with g_connStop.
static HANDLE g_connThread = nullptr;   // main thread only: the attempt in flight, or nullptr
static volatile LONG g_connOk = 0;      // the attempt's answer, read once the thread has ended

static HANDLE g_ackEvt = nullptr;                     // auto-reset; sends are sequential
static volatile ULONGLONG g_awaitSeq = 0;
static volatile LONG g_awaitOk = 0;                   // 1 acked, 0 failed
static volatile LONG g_lastServerError = 0;           // the server-error tag (1, 2) answering the frame in flight; 0 none
// --stdio: qrexec-agent started this process as qubes.Notifications' local end, its stdio on the data vchan (the agent's
// pipe-failure notice, which cannot use qrexec-client-vm: that is the pipe that failed).
static bool g_stdio = false;

struct CorrEntry { uint64_t seq; uint32_t guestId; uint32_t dom0Id; ULONGLONG born; };
static CRITICAL_SECTION g_corrLock;
static std::vector<CorrEntry> g_corr;                 // small: capped, human-rate
static std::vector<uint32_t> g_pendingDismiss;        // guest ids queued by the reader thread

static void MarkConnDead() { InterlockedExchange(&g_connDead, 1); InterlockedExchange(&g_listWanted, 1); if (g_mainWake) SetEvent(g_mainWake); }

// THE BRIDGE'S DEPARTURES, HONOURED INSIDE ITS MAIN THREAD'S BLOCKING WAITS (bridge-death census P11). The loop reads the
// agent's death and the stop file at its top only, and the connect, handshake and send waits below hold that thread for
// 10-30 s each - past the agent's 3 s wait for a stopping bridge, after which its task delete ends this one. These
// waits now also wake on the agent's liveness mutex and on the state directory's change notification (BridgeMain
// sets g_stopWatch to the one its loop waits on). Both are null outside the resident bridge, and the wait is then
// the one it replaced.
static HANDLE g_stopWatch = nullptr;   // BridgeMain's FindFirstChangeNotification on the state directory (main thread only)

// Waits for one of `work` (at most 2) for timeoutMs. Returns its index, WAIT_TIMEOUT, or n when the bridge is to
// depart: the agent's mutex was released or abandoned (this thread then owns it, and the loop top reads it as gone), or
// the stop file exists. Any other change in the state directory re-arms the watch and waits out the same deadline.
static DWORD WaitOrDepart(DWORD n, const HANDLE* work, DWORD timeoutMs)
{
    HANDLE hs[4]; DWORD m = 0;
    for (DWORD i = 0; i < n && i < 2; ++i) hs[m++] = work[i];
    const DWORD iAlive = g_agentAlive ? m : MAXDWORD; if (g_agentAlive) hs[m++] = g_agentAlive;
    const DWORD iStop = g_stopWatch ? m : MAXDWORD;   if (g_stopWatch) hs[m++] = g_stopWatch;
    const ULONGLONG until = (timeoutMs == INFINITE) ? 0 : GetTickCount64() + timeoutMs;
    for (;;)
    {
        DWORD left = INFINITE;
        if (timeoutMs != INFINITE) { const ULONGLONG t = GetTickCount64(); left = (t >= until) ? 0 : (DWORD)(until - t); }
        const DWORD w = WaitForMultipleObjects(m, hs, FALSE, left);
        if (w == WAIT_TIMEOUT || w == WAIT_FAILED) return w;   // never matched to an absent handle's sentinel below
        const DWORD k = (w >= WAIT_ABANDONED_0 && w < WAIT_ABANDONED_0 + m) ? (w - WAIT_ABANDONED_0)
                      : (w < WAIT_OBJECT_0 + m) ? (w - WAIT_OBJECT_0) : MAXDWORD;
        if (k < n) return k;
        if (k == iAlive) { BLog(L"DEPART the agent is gone - a blocking wait ends early"); return n; }
        if (k == iStop)
        {
            FindNextChangeNotification(g_stopWatch);
            if (GetFileAttributesW((StateDir() + L"\\stop").c_str()) != INVALID_FILE_ATTRIBUTES)
            {
                // This wait re-armed the watch the loop's own wait sleeps on, so the loop is woken here: its top reads
                // the stop file and leaves.
                BLog(L"DEPART stop requested - a blocking wait ends early");
                if (g_mainWake) SetEvent(g_mainWake);
                return n;
            }
            continue;
        }
        return WAIT_FAILED;
    }
}

// THE LISTING, ENDED BY A DEPARTURE (bridge-death census P12/P11). GetNotificationsAsync(...).get() blocked the main
// thread with no bound and heard no stop: the agent's 3 s wait for a stopping bridge then ended in its task delete.
// The listing now runs as the async operation it is, its completion sets an event, and the thread waits on that event
// in WaitOrDepart: a stop or the agent's death cancels the operation and *departed is set (the loop top then leaves on
// that reason). There is still no bound on a listing that never completes while nobody asks the bridge to go: that is
// the hang P12 names, and it needs a timer or the owner's call. A failed event falls back to the blocking get().
static winrt::Windows::Foundation::Collections::IVectorView<WinUserNotification>
ListToastsOrDepart(UserNotificationListener const& listener, bool* departed)
{
    *departed = false;
    auto op = listener.GetNotificationsAsync(NotificationKinds::Toast);
    auto done = std::make_shared<winrt::handle>(CreateEventW(nullptr, TRUE, FALSE, nullptr));
    if (*done)
    {
        // Set once, before or after completion (a handler set on a completed operation runs at once). The shared
        // handle outlives a cancelled wait, so a late completion signals a live event.
        op.Completed([done](auto const&, winrt::Windows::Foundation::AsyncStatus) { SetEvent(done->get()); });
        HANDLE h = done->get();
        if (WaitOrDepart(1, &h, INFINITE) == 1)
        {
            try { op.Cancel(); } catch (...) {}
            *departed = true;
            return nullptr;
        }
    }
    return op.get();
}

// mainThread: the caller is the bridge's main thread, so the wait also ends on a departure (WaitOrDepart). The reader
// thread passes FALSE: the change notification is the main thread's, and the reader ends with the connection.
static BOOL PipeXfer(BOOL rd, void* buf, DWORD n, DWORD timeoutMs, BOOL mainThread = FALSE)
{
    BYTE* b = (BYTE*)buf; DWORD done = 0;
    HANDLE evt = rd ? g_rdEvt : g_wrEvt;
    while (done < n)
    {
        OVERLAPPED ov = {}; ov.hEvent = evt; ResetEvent(evt);
        BOOL ok = rd ? ReadFile(g_pipe, b + done, n - done, nullptr, &ov)
                     : WriteFile(g_pipe, b + done, n - done, nullptr, &ov);
        if (!ok && GetLastError() != ERROR_IO_PENDING) return FALSE;
        HANDLE hs[2] = { evt, g_connStop };
        DWORD w = mainThread ? WaitOrDepart(2, hs, timeoutMs) : WaitForMultipleObjects(2, hs, FALSE, timeoutMs);
        if (w != WAIT_OBJECT_0)
        {
            CancelIoEx(g_pipe, &ov);
            DWORD x; GetOverlappedResult(g_pipe, &ov, &x, TRUE);
            return FALSE;
        }
        DWORD got = 0;
        if (!GetOverlappedResult(g_pipe, &ov, &got, FALSE) || got == 0) return FALSE;
        done += got;
    }
    return TRUE;
}

static DWORD WINAPI ReaderThread(LPVOID)
{
    NameThisThread(L"notifhost: reader");
    // DIAGNOSTIC guard (2026-09-05): this thread had NO exception handler, so any C++ throw
    // here (bad_alloc in the frame vector / pendingDismiss push_back / BLog's Utf8, ...) was
    // an instant std::terminate with no log line - a prime suspect for the silent vanish.
    // Catch, log DISTINCTLY, and fail open: conn marked dead -> the main loop restores
    // banners and reconnects. Body deliberately NOT re-indented (diagnostic diff minimalism).
    try
    {
    for (;;)
    {
        BYTE hdr[4];
        if (!PipeXfer(TRUE, hdr, 4, INFINITE)) { MarkConnDead(); return 0; }
        uint32_t len = GetU32(hdr);
        if (len < 4 || len > NOTIFY_MAX_FRAME) { BLog(L"reader: bad frame len %u", len); MarkConnDead(); return 0; }
        std::vector<BYTE> p(len);
        if (!PipeXfer(TRUE, p.data(), len, 15000)) { MarkConnDead(); return 0; }
        uint32_t tag = GetU32(p.data());
        if (tag == 0 && len >= 16)                    // Id{id u32, sequence u64}
        {
            uint32_t id = GetU32(p.data() + 4);
            uint64_t seq = GetU64(p.data() + 8);
            {
                CsGuard g(&g_corrLock);   // RAII: no lock leak if anything here throws (must-fix)
                for (auto& e : g_corr) if (e.seq == seq) { e.dom0Id = id; break; }
            }
            // The actions table entry for this frame (put before the send, ADR-toasts 11) learns the proxy's id
            // HERE - the id Dismissed and ActionInvoked will carry - before anything can be invoked on it.
            { CsGuard g(&g_actLock); g_actTable.SetDom0Id(seq, id); }
            if (seq == g_awaitSeq) { g_awaitOk = 1; SetEvent(g_ackEvt); }
        }
        else if (tag == 1 || tag == 2)                // DBusError / UnknownError
        {
            BLog(L"reader: server error tag %u", tag);
            g_lastServerError = (LONG)tag;            // dom0 answered and showed nothing
            g_awaitOk = 0; SetEvent(g_ackEvt);        // sends are sequential: it is ours
        }
        else if (tag == 3 && len >= 12)               // Dismissed{id u32, reason u32}
        {
            uint32_t id = GetU32(p.data() + 4);
            uint32_t reason = GetU32(p.data() + 8);
            // freedesktop NotificationClosed reasons: 1=expired, 2=dismissed BY THE USER,
            // 3=CloseNotification call, 4=undefined. Only a deliberate user dismissal may
            // remove the guest's Notification Center record - a bubble that merely timed
            // out must leave the guest history intact, or the bridge silently destroys
            // the user's only remaining copy of the notification.
            {
                CsGuard g(&g_corrLock);   // RAII: pendingDismiss.push_back can throw - no lock leak (must-fix)
                for (size_t i = 0; i < g_corr.size(); i++)
                    if (g_corr[i].dom0Id == id && id != 0)
                    {
                        if (reason == 2 && g_corr[i].guestId)
                            g_pendingDismiss.push_back(g_corr[i].guestId);
                        g_corr.erase(g_corr.begin() + i);   // no further replies for this id either way
                        break;
                    }
            }
            // The actions of a notification the user dismissed (2) or the daemon was told to close (3) can no
            // longer be invoked: its table entry goes after a short grace (the daemon's ActionInvoked for the same
            // click can arrive after its NotificationClosed). An expiry (1) keeps it: a daemon that keeps the
            // notification in a list still lets the user invoke its actions - the TTL bounds that.
            if (reason == 2 || reason == 3) { CsGuard g(&g_actLock); g_actTable.Dismiss(id, GetTickCount64()); }
            if (reason != 2) BLog(L"Dismissed id=%u reason=%u (not user-dismissed - guest record kept)", id, reason);
            else { InterlockedExchange(&g_listWanted, 1); if (g_mainWake) SetEvent(g_mainWake); }   // the main loop applies queued dismissals on its next pass
        }
        else if (tag == 4)                            // ActionInvoked{id u32, action String}: a dom0 click (ADR-toasts 11)
        {
            uint32_t id = 0; std::string key;
            if (ToastActParseInvoked(p.data(), len, id, key)) ActionInvoke(id, key);
            else BLog(L"reader: malformed ActionInvoked frame (len %u) - ignored", len);
        }
        else if (tag == 5)                            // ServerRestart
        {
            BLog(L"reader: ServerRestart - reconnecting");
            MarkConnDead(); return 0;
        }
    }
    }
    catch (...)
    {
        BLog(L"READER THREAD caught exception - marking conn dead");
        MarkConnDead();
    }
    return 0;
}

static void ConnDown()
{
    SetEvent(g_connStop);
    if (g_reader) { WaitForSingleObject(g_reader, 3000); CloseHandle(g_reader); g_reader = nullptr; }
    if (g_pipe != INVALID_HANDLE_VALUE) { CloseHandle(g_pipe); g_pipe = INVALID_HANDLE_VALUE; }
    ResetEvent(g_connStop);
    // Drop the correlation table: the proxy spawns a FRESH server per qrexec connection whose
    // guest-facing id space restarts (first id is deterministically 2), so a stale entry would
    // collide with a new dom0 id after reconnect and a Dismissed{id} could RemoveNotification the
    // WRONG guest toast. Sequence numbers are ours and monotonic, but dom0 ids are per-connection.
    {
        CsGuard g(&g_corrLock);   // RAII (must-fix)
        g_corr.clear();
        g_pendingDismiss.clear();
    }
    {
        CsGuard g(&g_actLock);    // the actions table is keyed by the same per-connection dom0 ids
        if (g_actTable.Size()) BLog(L"ACTION table cleared on connection loss (%u toast(s) lose their dom0 actions)", (UINT)g_actTable.Size());
        g_actTable.Clear();
    }
    MarkConnDead();
}

// --stdio: "<self> --relay <pipe>" on this process's stdin/stdout, which qrexec-agent's wrapper put on the data vchan.
static bool StdioRelayStart(const wchar_t* pipeName)
{
    wchar_t self[MAX_PATH] = { 0 };
    if (!GetModuleFileNameW(nullptr, self, RTL_NUMBER_OF(self))) { BLogE(L"STDIO own path unreadable (%lu)", GetLastError()); return false; }
    wchar_t cmd[1024];
    swprintf(cmd, RTL_NUMBER_OF(cmd), L"\"%s\" --relay %s", self, pipeName);
    STARTUPINFOW si = { sizeof(si) }; PROCESS_INFORMATION pi = {};
    si.dwFlags    = STARTF_USESTDHANDLES;
    si.hStdInput  = GetStdHandle(STD_INPUT_HANDLE);
    si.hStdOutput = GetStdHandle(STD_OUTPUT_HANDLE);
    si.hStdError  = GetStdHandle(STD_ERROR_HANDLE);
    if (!CreateProcessW(nullptr, cmd, nullptr, nullptr, TRUE, CREATE_NO_WINDOW, nullptr, nullptr, &si, &pi))
    { BLogE(L"STDIO CreateProcess(relay) failed %lu - the notice is not sent", GetLastError()); return false; }
    CloseHandle(pi.hThread); CloseHandle(pi.hProcess);   // it ends when the pipe closes (ConnDown)
    return true;
}

// onWorker: called on ConnectThread. Its waits then end on g_connStop (the main loop's cancel) instead of WaitOrDepart:
// the agent's liveness mutex must not be waited on by this thread (an abandoned one would be OWNED here, and the main
// loop's own test of it would no longer see the death) and the stop watch is the main thread's.
static bool ConnUp(bool onWorker = false)
{
    LARGE_INTEGER pc; QueryPerformanceCounter(&pc);
    wchar_t pipeName[128];
    swprintf(pipeName, RTL_NUMBER_OF(pipeName), L"\\\\.\\pipe\\qubes-toast-bridge-%08lx%08lx",
             GetCurrentProcessId(), (ULONG)(pc.QuadPart & 0xFFFFFFFF));
    g_pipe = CreateNamedPipeW(pipeName,
        PIPE_ACCESS_DUPLEX | FILE_FLAG_OVERLAPPED | FILE_FLAG_FIRST_PIPE_INSTANCE,
        PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT, 1, 64 * 1024, 64 * 1024, 0, nullptr);
    if (g_pipe == INVALID_HANDLE_VALUE) { BLog(L"CreateNamedPipe failed %lu", GetLastError()); return false; }

    // Arm the connect BEFORE spawning the relay so its CreateFile cannot race us.
    OVERLAPPED ov = {}; ov.hEvent = g_rdEvt; ResetEvent(g_rdEvt);
    BOOL c = ConnectNamedPipe(g_pipe, &ov);
    DWORD ce = c ? ERROR_PIPE_CONNECTED : GetLastError();
    if (ce != ERROR_IO_PENDING && ce != ERROR_PIPE_CONNECTED)
    { BLog(L"ConnectNamedPipe failed %lu", ce); ConnDown(); return false; }
    // Every failure return below MUST drain the pending connect first: `ov` is stack-local,
    // and closing the pipe only *starts* an async cancel - returning while the kernel still
    // owns the OVERLAPPED corrupts this frame.
    auto abortConnect = [&]() {
        CancelIoEx(g_pipe, &ov);
        DWORD x; GetOverlappedResult(g_pipe, &ov, &x, TRUE);
    };

    if (g_stdio)
    {
        // This process is already the service's local end: the relay is a local child on our own stdio (the data
        // vchan), so everything below - the connect wait, the handshake, the reader - is the bridge's protocol unchanged.
        if (!StdioRelayStart(pipeName)) { abortConnect(); ConnDown(); return false; }
    }
    else
    {
        // qrexec-client-vm hands the relay command line to qrexec-agent (it does NOT wire our
        // stdio); the agent spawns "<self> --relay <pipe>" in the interactive session with its
        // stdio on the data vchan. Field-splitting is on RAW '|' - never quote the whole string
        // (see NotifyClient.cs / qrexec-client-vm-arg-quoting); quotes inside field 4 are fine.
        wchar_t self[MAX_PATH] = { 0 };
        GetModuleFileNameW(nullptr, self, RTL_NUMBER_OF(self));
        std::wstring dir(self);
        size_t sl = dir.find_last_of(L'\\');
        std::wstring qcv = (sl == std::wstring::npos ? L"" : dir.substr(0, sl + 1)) + L"qrexec-client-vm.exe";
        if (GetFileAttributesW(qcv.c_str()) == INVALID_FILE_ATTRIBUTES)
            qcv = L"C:\\Program Files\\Qubes Tools\\bin\\qrexec-client-vm.exe";
        wchar_t user[64] = L"user"; DWORD ul = RTL_NUMBER_OF(user);
        GetUserNameW(user, &ul);
        wchar_t cmd[1024];
        swprintf(cmd, RTL_NUMBER_OF(cmd), L"\"%s\" @default|qubes.Notifications|%s|\"%s\" --relay %s",
                 qcv.c_str(), user, self, pipeName);
        STARTUPINFOW si = { sizeof(si) }; PROCESS_INFORMATION pi = {};
        if (!CreateProcessW(nullptr, cmd, nullptr, nullptr, FALSE, CREATE_NO_WINDOW, nullptr, nullptr, &si, &pi))
        { BLog(L"CreateProcess(qrexec-client-vm) failed %lu", GetLastError()); abortConnect(); ConnDown(); return false; }
        CloseHandle(pi.hThread);
        HANDLE qw[2] = { pi.hProcess, g_connStop };
        const DWORD qr = onWorker ? WaitForMultipleObjects(2, qw, FALSE, 10000) : WaitOrDepart(1, &pi.hProcess, 10000);
        if (qr == 1)   // the bridge departs (census P11) or the main loop cancels; the client finishes on its own
        { CloseHandle(pi.hProcess); abortConnect(); ConnDown(); return false; }
        DWORD ec = 1; GetExitCodeProcess(pi.hProcess, &ec);
        CloseHandle(pi.hProcess);
        if (ec != 0) { BLog(L"qrexec-client-vm exited %lu", ec); abortConnect(); ConnDown(); return false; }
    }

    if (ce == ERROR_IO_PENDING)
    {
        // A dom0 policy refusal is invisible here (exit 0 above means "handed to the agent"
        // only) - the relay then never connects and this wait is the failure detector.
        HANDLE hs[2] = { g_rdEvt, g_connStop };
        const DWORD cw = onWorker ? WaitForMultipleObjects(2, hs, FALSE, 15000) : WaitOrDepart(2, hs, 15000);
        if (cw != WAIT_OBJECT_0)
        {
            // index 1 is a cancel (g_connStop), 2 a departure: neither is the relay's failure
            if (cw != 1 && cw != 2) BLog(L"relay never connected (policy refusal? no session?)");
            abortConnect(); ConnDown(); return false;
        }
        DWORD x;
        if (!GetOverlappedResult(g_pipe, &ov, &x, FALSE) && GetLastError() != ERROR_PIPE_CONNECTED)
        { BLog(L"pipe connect completion failed %lu", GetLastError()); ConnDown(); return false; }
    }

    // Handshake: the server speaks first (u32 LE version), we echo major + min(minor, ours=0).
    // wait-for-session can hold this until a dom0 GUI session exists - generous timeout.
    BYTE v[4];
    if (!PipeXfer(TRUE, v, 4, 30000, onWorker ? FALSE : TRUE)) { BLog(L"handshake: no server version"); ConnDown(); return false; }
    uint32_t sv = GetU32(v);
    if ((sv >> 16) != 1) { BLog(L"handshake: server major %u (want 1)", sv >> 16); ConnDown(); return false; }
    std::vector<BYTE> rep; PutU32(rep, 1u << 16);
    if (!PipeXfer(FALSE, rep.data(), 4, 10000, onWorker ? FALSE : TRUE)) { BLog(L"handshake: reply write failed"); ConnDown(); return false; }

    // The reader exists BEFORE the connection reads as up: with the connect on its own thread, the main loop may forward
    // the moment g_connDead is 0, and its ack wait waits on g_reader. Started suspended so a reader that fails at once
    // cannot mark the connection dead before it is marked up.
    g_reader = CreateThread(nullptr, 0, ReaderThread, nullptr, CREATE_SUSPENDED, nullptr);
    if (!g_reader) { ConnDown(); return false; }
    InterlockedExchange(&g_connDead, 0);
    ResumeThread(g_reader);
    BLog(L"connected (server version %u.%u)", sv >> 16, sv & 0xFFFF);
    return true;
}

static DWORD WINAPI ConnectThread(LPVOID)
{
    NameThisThread(L"notifhost: connect");
    bool ok = false;
    try { ok = ConnUp(true); }
    // A throw may come after the connection read as up, while the main thread forwards on the pipe: this thread only
    // marks it dead, and the main thread's reap closes it (Opus audit of 6b680299, N8).
    catch (...) { try { MarkConnDead(); BLogE(L"CONNECT thread threw - this attempt failed"); } catch (...) {} }
    InterlockedExchange(&g_connOk, ok ? 1 : 0);
    if (g_mainWake) SetEvent(g_mainWake);   // a failure set it too (ConnDown -> MarkConnDead); success says so here
    return 0;
}

static uint64_t g_seq = 0;

// One notification over the held connection, ack-waited (politeness: sequential sends, the
// dom0 side is deliberately unlimited and must not be flooded). guestId 0 = not correlatable
// (coalesced burst) - dismissal for it is a no-op.
// P3a instrumentation: the full send -> dom0-ack round-trip is timed and logged on every
// exit path
//   FWD_RTT guest_id=%u seq=%llu ms=%llu ok=%d   (1 acked, 0 server-rejected,
//                                                 -1 write failed, -2 ack timeout)
// so the Phase-3 deferred-map hold budget (design 3.3, the ~250 ms hypothesis) is sized from
// measured dom0 latency, not guessed. QPC-based: GetTickCount64's ~16 ms grain would round a
// fast ack down to 0.
// `actions`: the freedesktop list (alternating key, label) for a toast forwarded with its buttons (ADR-toasts 11);
// *seqOut (optional) receives the frame's sequence, which the actions table keys the dom0 id by.
static bool ForwardText(std::wstring const& title, std::wstring const& body, uint32_t guestId, NotifyKind kind = NotifyKind::Info,
                        std::vector<std::string> const& actions = {}, uint64_t* seqOut = nullptr)
{
    if (g_connDead) return false;
    uint64_t seq = ++g_seq;
    if (seqOut) *seqOut = seq;
    LARGE_INTEGER qf, q0, q1;
    QueryPerformanceFrequency(&qf); QueryPerformanceCounter(&q0);
    auto rtt = [&](int ok) {
        QueryPerformanceCounter(&q1);
        BLog(L"FWD_RTT guest_id=%u seq=%llu ms=%llu ok=%d", guestId, (ULONGLONG)seq,
             (ULONGLONG)((q1.QuadPart - q0.QuadPart) * 1000 / (qf.QuadPart ? qf.QuadPart : 1)), ok);
    };
    {
        CsGuard g(&g_corrLock);   // RAII: g_corr.push_back can throw - the still-live AgentGone
                                  // leak-on-throw this closes (must-fix)
        g_corr.push_back({ seq, guestId, 0, GetTickCount64() });
        while (g_corr.size() > 256) g_corr.erase(g_corr.begin());
    }

    auto frame = EncodeNotifyFrame(seq, Utf8(title.empty() ? L"Notification" : title), Utf8(body), kind, actions);
    g_awaitSeq = seq; g_awaitOk = 0; g_lastServerError = 0; ResetEvent(g_ackEvt);
    // THE SEND IS NOT CUT BY A STOP (Opus audit of c29428dc, item B). A frame being written, or written and awaiting its
    // ack, may already be on dom0's screen; cutting the wait on a stop counted it not forwarded, its record read `window`
    // once the bridge was down, and the live agent showed the banner too - a double. So a stop does not end these
    // waits (FWD_RTT measured p50 9 ms, max 184 ms); the loop top takes it right after. What ends the ack wait when no
    // ack comes is an EVENT for each way it cannot come, not a clock:
    //   - the connection is dead (dom0's side closed, the relay ended, a pipe error): the reader thread exits on it
    //     (MarkConnDead) and its handle is signalled - the next pass then says "cannot forward" and shuts down;
    //   - the agent is gone: its liveness mutex is abandoned. No agent maps a banner then, so no double is possible,
    //     and the loop top leaves on it.
    // The 15 s bound stays only for the one case neither event covers: dom0 alive, connection open, and no answer.
    // It is the failure detector that was there before c29428dc, not a fix for any path here.
    if (!PipeXfer(FALSE, frame.data(), (DWORD)frame.size(), 15000)) { rtt(-1); MarkConnDead(); return false; }
    HANDLE ackHs[3]; DWORD ackN = 0;
    ackHs[ackN++] = g_ackEvt;
    if (g_reader) ackHs[ackN++] = g_reader;
    if (g_agentAlive) ackHs[ackN++] = g_agentAlive;
    const DWORD ackW = WaitForMultipleObjects(ackN, ackHs, FALSE, 15000);
    if (ackW != WAIT_OBJECT_0)
    {
        rtt(-2);
        BLog(ackW == WAIT_TIMEOUT ? L"send seq=%llu: ack timeout"
                                  : L"send seq=%llu: no ack - the connection's reader ended or the agent is gone", (ULONGLONG)seq);
        MarkConnDead(); return false;
    }
    rtt(g_awaitOk == 1 ? 1 : 0);
    return g_awaitOk == 1;
}

// The dom0 id the proxy gave our frame `seq` (the reader stores it from the Id reply before it signals the
// ack, so after a successful ForwardText it is in hand); 0 = not known.
static uint32_t CorrDom0Id(uint64_t seq)
{
    CsGuard g(&g_corrLock);
    for (auto const& e : g_corr) if (e.seq == seq) return e.dom0Id;
    return 0;
}

// --- the clicks (main loop): spawn, reap, kill; then the failures ------------------------------------
// 1. An admitted click not yet spawned gets its child (ActChildSpawn); a child that exited is reaped - its exit
//    code is the outcome (ToastActExitOutcome); a child still running at kToastActClickBoundMs is TERMINATED and
//    the click fails (ToastActChildDecide: Reap / Kill / Keep). The ledger makes each outcome the only one.
// 2. Pumps g_actFails: a failure whose record the agent marked shown is closed (the user has the guest's
//    buttons); one without a mark at the bound - or whose record was already gone - becomes a dom0 ERROR notice
//    (stays until dismissed) over the live connection, retried on every pass while dom0 is unreachable and given
//    up loudly after kToastActNoticeGiveUpMs.
// *nextDue is the earliest tick a child's bound or a pending failure wants a pass.
static void ActPump(ULONGLONG now, ULONGLONG* nextDue)
{
    struct Outcome { uint64_t token; ActClickInfo info; ToastActChildStep step; DWORD exitCode; bool noChild; std::wstring why; };
    std::vector<Outcome> outcomes;
    {
        CsGuard g(&g_actLock);   // held across CreateProcess/TerminateProcess: both return at once; the reader waits milliseconds at most
        for (auto it = g_actClicks.begin(); it != g_actClicks.end(); )
        {
            ActClickInfo& info = it->second;
            if (!info.process)
            {
                std::wstring why;
                if (ActChildSpawn(it->first, info, why)) { ++it; continue; }
                if (g_actLedger.Done(it->first)) outcomes.push_back({ it->first, info, ToastActChildStep::Keep, 0, true, why });   // no child: failed at once
                it = g_actClicks.erase(it);
                continue;
            }
            const bool exited = WaitForSingleObject(info.process, 0) == WAIT_OBJECT_0;
            const ToastActChildStep step = ToastActChildDecide(exited, now, info.startedAt);
            if (step == ToastActChildStep::Keep)
            {
                const ULONGLONG due = info.startedAt + kToastActClickBoundMs;
                if (*nextDue == 0 || due < *nextDue) *nextDue = due;
                ++it;
                continue;
            }
            DWORD code = 259;
            if (step == ToastActChildStep::Reap) GetExitCodeProcess(info.process, &code);
            if (step == ToastActChildStep::Kill) { TerminateProcess(info.process, 1); DeleteFileW(info.file.c_str()); }   // asynchronous: the handle is closed below, the kernel finishes it
            const bool owns = g_actLedger.Done(it->first);
            CloseHandle(info.process); info.process = nullptr;
            if (owns) outcomes.push_back({ it->first, info, step, code, false, L"" });
            else BLog(L"ACTION id=%u key=%hs: outcome already reported (a bug of ours) - not reported twice", info.entry.guestId, info.key.c_str());
            it = g_actClicks.erase(it);
        }
    }
    for (auto& o : outcomes)
    {
        const uint32_t id = o.info.entry.guestId;
        if (o.noChild)
            ActFailQueue(o.info.entry, o.info.key, o.why, L"FAILED");
        else if (o.step == ToastActChildStep::Reap)
        {
            const wchar_t* detail = L"";
            const ToastActResult r = ToastActExitOutcome(o.exitCode, &detail);
            if (r == ToastActResult::Done)
                BLog(L"ACTION id=%u dom0=%u key=%hs OK - carried out in the guest by child pid %lu", id, o.info.entry.dom0Id, o.info.key.c_str(), o.info.pid);
            else
            {
                wchar_t code[16]; swprintf(code, RTL_NUMBER_OF(code), L"0x%08X", (unsigned)o.exitCode);
                ActFailQueue(o.info.entry, o.info.key, std::wstring(detail) + L" (child pid " + std::to_wstring(o.info.pid) + L" exit " + code + L")", L"FAILED");
            }
        }
        else if (o.step == ToastActChildStep::Kill)
        {
            BLog(L"ACTION id=%u dom0=%u key=%hs TIMED OUT: child pid %lu gave no answer within %llu ms (stuck in CoCreateInstance/"
                 L"Activate/ShellExecute) - TERMINATED, reported as failed", id, o.info.entry.dom0Id, o.info.key.c_str(), o.info.pid,
                 (ULONGLONG)kToastActClickBoundMs);
            ActFailQueue(o.info.entry, o.info.key, L"the activation did not answer within " + std::to_wstring(kToastActClickBoundMs / 1000) +
                         L" s and its process was terminated", L"TIMED OUT");
        }
    }

    std::vector<ActFail> pending;
    {
        CsGuard g(&g_actLock);
        pending.swap(g_actFails);
    }
    if (pending.empty()) return;
    std::vector<ActFail> keep;
    for (auto& f : pending)
    {
        const LONG mark = f.recordFound ? HoldAgentState(f.seq) : TH_AGENT_NONE;
        const ToastActAfterFail c = ToastActFailChoice(f.recordFound, mark, !g_connDead, now, f.flippedAt);
        if (c == ToastActAfterFail::BannerShown)
        {
            BLog(L"ACTION id=%u key=%hs failure resolved: the agent reopened the guest banner (its buttons are the user's way now) "
                 L"after %llu ms", f.guestId, f.key.c_str(), now - f.flippedAt);
            continue;
        }
        if (c == ToastActAfterFail::Wait)
        {
            const ULONGLONG due = f.flippedAt + (f.recordFound ? kToastActShowBoundMs : 0);
            if (due > now && (*nextDue == 0 || due < *nextDue)) *nextDue = due;
            keep.push_back(std::move(f));
            continue;
        }
        if (c == ToastActAfterFail::GiveUp)
        {
            BLog(L"ACTION id=%u key=%hs failure UNREPORTED: dom0 unreachable for %llu ms - the notice is given up (the toast is "
                 L"in the guest's Notification Center)", f.guestId, f.key.c_str(), now - f.flippedAt);
            continue;
        }
        // Notice
        const ToastAct* act = nullptr;
        for (auto const& a : f.entry.plan.actions) if (a.key == f.key) act = &a;
        std::wstring summary, body;
        ToastActNoticeText(f.entry, act, f.detail, summary, body);
        const bool ok = ForwardText(summary, body, 0, NotifyKind::Error);
        // The banner arm: the record was flipped to window but the agent never marked it shown - the banner was gone
        // before the correction could show it - or the record had already left the ring.
        // DECLARED E for the same reason as NotifyOnceMain below: this line records that a FAILURE
        // was put in front of the user (NotifyKind::Error, three lines up), so a severity-reading
        // sweeper must see it as an error. Its own wording says "failure sent to dom0 as an error
        // notice" and it read INFO.
        BLogE(L"ACTION id=%u key=%hs failure sent to dom0 as an error notice: %s (banner %s)", f.guestId, f.key.c_str(),
              ok ? L"OK" : L"FAIL (connection, retried)", f.recordFound ? L"gone before it could be reopened" : L"record already gone");
        if (!ok) keep.push_back(std::move(f));
    }
    if (!keep.empty())
    {
        CsGuard g(&g_actLock);
        for (auto& f : keep) g_actFails.push_back(std::move(f));
    }
}

// --- one-shot notification (--notify) ------------------------------------------------------
//
// AGENT-ORIGINATED diagnostic, not guest content: the gui-agent uses this to put a failure in
// FRONT OF THE USER when it cannot show a window at all (owner 2026-09-06 - a suppressed window
// needs "something user sees", not only a log line). It reuses the bridge's proven wire path -
// spawn a --relay child on qubes.Notifications, handshake, send one frame, wait for the ack -
// and then exits, so nothing stays resident and no banner suppression is involved.
//
// DELIBERATELY NOT gated by the notify-bridge feature: that gate governs FORWARDING THE GUEST'S
// OWN TOASTS (per-AUMID allowlist, content from apps). This message is the agent reporting its
// own inability to render, which is exactly what must not be silently swallowed. dom0 still owns
// origin labelling and sanitisation, and a dom0 policy that denies qubes.Notifications simply
// makes this fail - logged, never fatal, never retried in a loop (the agent throttles).
//
// Exit: 0 sent+acked, 3 could not connect (policy refusal / no session), 4 sent but not acked.
// Read the message from a FILE rather than the command line. The agent launches this helper
// through the Task Scheduler (NotifRunInSession), whose /tr string cannot carry quoted,
// space-bearing text without being mangled - so the agent writes the text and passes only a
// path. Line 1 = summary, the rest = body. UTF-16LE (BOM) or UTF-8. The file is deleted after
// reading: it is a one-shot message, never state.
static bool ReadNotifyFile(std::wstring const& path, std::wstring& summary, std::wstring& body)
{
    HANDLE h = CreateFileW(path.c_str(), GENERIC_READ, FILE_SHARE_READ, nullptr,
                           OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (h == INVALID_HANDLE_VALUE) return false;
    std::vector<BYTE> buf(64 * 1024);
    DWORD rd = 0;
    BOOL ok = ReadFile(h, buf.data(), (DWORD)buf.size() - 2, &rd, nullptr);
    CloseHandle(h);

    // THE DELETE IS THE ACK, SO IT MUST NOT HAPPEN UNTIL THE CONTENT IS KNOWN GOOD. It used to sit
    // right here, before every validity test below, so the file was removed even when the read was
    // empty or the content did not parse - and the handoff caller treats a vanished file as proof of
    // delivery. MEASURED on acceptance run 39868919766, win10-upgrade (and 39858373864 before it):
    // the child exited 3 ("unreadable/empty <file> - notification LOST") while the parent logged
    // "NOTIFY handoff: ran in session 1 as user", because by then the file was already gone. The
    // parent's delivery check was sound only for the case where this function could not OPEN the
    // file; this is the case it could open and not use, which I reasoned past when adding it.
    // Deleting only on success makes absence mean delivered, which is what the caller assumes.
    // Nothing accumulates: the caller deletes the file itself on its own failure branch.
    // AND IT SAYS SO WHEN THE ACK CANNOT BE GIVEN. A reader that sends and cannot delete is how one message becomes
    // two (the handoff parent finds the file and sends it itself) or one per bridge start (the deferred queue);
    // WriteSmallForSession below has the cause. The message is still sent: it was read, and dropping it here would
    // trade a double for a loss wherever the writer cannot send it itself.
    // (ONE LINE on purpose: tools/tests/notify-render-selftest.sh reads `auto take = ... DeleteFileW(path` as the proof
    // that the delete is confined to this success-only helper.)
    auto take = [&]() { if (!DeleteFileW(path.c_str())) BLogW(L"NOTIFY one-shot: read %s, delete failed (%lu): it will be sent again", path.c_str(), GetLastError()); return true; };

    if (!ok || rd == 0) return false;
    std::wstring all;
    if (rd >= 2 && buf[0] == 0xFF && buf[1] == 0xFE)
        all.assign((wchar_t*)(buf.data() + 2), (rd - 2) / sizeof(wchar_t));
    else
    {
        int n = MultiByteToWideChar(CP_UTF8, 0, (char*)buf.data(), (int)rd, nullptr, 0);
        if (n <= 0) return false;
        all.resize(n);
        MultiByteToWideChar(CP_UTF8, 0, (char*)buf.data(), (int)rd, &all[0], n);
    }
    while (!all.empty() && (all.back() == L'\0')) all.pop_back();
    size_t nl = all.find_first_of(L"\r\n");
    if (nl == std::wstring::npos)
    {
        summary = all; body.clear();
        if (summary.empty()) return false;
        return take();
    }
    summary = all.substr(0, nl);
    size_t b = all.find_first_not_of(L"\r\n", nl);
    body = (b == std::wstring::npos) ? L"" : all.substr(b);
    if (summary.empty()) return false;
    return take();
}

// Hand a one-shot notification to the INTERACTIVE session and return true if that was arranged.
//
// WHY THIS EXISTS - the defect it fixes made the whole error-notify route inert in the only context
// it actually ships in. ConnUp() spawns the relay through qrexec-client-vm, and qrexec-agent runs
// that relay in the interactive session; a caller sitting in session 0 never gets a connection back,
// so every send failed with "relay never connected". EVERY REAL CALLER IS IN SESSION 0: gui-agent is
// a SYSTEM service, and activate-idd.ps1 / deactivate-idd.ps1 run from the installer as SYSTEM. The
// route therefore worked only when driven by hand from a user session - which is exactly why it
// passed every ack-level test (the helper returns 'send' as soon as this process is launched, it
// does not wait) and had never once been seen to put a bubble on screen.
//
// Measured on win11-nfy 2026-09-09, same binary, same guest, same minute:
//   SYSTEM / session 0        -> "relay never connected" -> nothing on screen
//   interactive user session  -> "connected" -> FWD_RTT ok=1 -> "sent ok=1" -> bubble photographed
//
// The mechanism is the one the agent already uses to launch wgcbroker.exe (WgcLaunch in main.c):
// resolve the active console session, get its user, and schedule the task /ru <user> /it. The 8.3
// SHORT path is not decoration - the long path contains spaces and schtasks parses /tr by
// whitespace, which really does fail with "Invalid argument/option - 'Files\Qubes'".
// Defined further down (with the NOTIFYERR self-reporting code); declared here because the handoff
// writes its notify file before that point in the file.
static bool WriteSmallA(std::wstring const& path, const void* data, DWORD len, SECURITY_ATTRIBUTES* sa = nullptr,
                        DWORD disposition = CREATE_ALWAYS);

// A FILE THE INTERACTIVE USER MUST DELETE GETS THAT RIGHT WHEN IT IS CREATED.
// The handoff file and the deferred queue are both "the reader deletes it" protocols across two principals: this
// process writes as SYSTEM, the reader is `--notify-file` running as the logged-on user, and ReadNotifyFile's
// delete is the acknowledgement the handoff parent waits for (and what keeps a deferred message from being sent
// again at the next bridge start). The state directory is created elevated by the installer
// (guest/provision-etwproxy-account.ps1 step 9), so a file SYSTEM creates there inherits SYSTEM, Administrators and
// read-only Users: a user whose token carries no enabled Administrators group - a standard user, and every
// administrator while UAC is on - reads it and cannot delete it (measured on a rig Windows 11 guest: read OK, delete
// refused, file still there). The parent then takes the message for unread and sends it a second time. The rig's
// guests are built with UAC off, so their readers hold an administrator token and it does not happen there.
// THE DESCRIPTOR IS THE WHOLE ACL. One passed to CreateFileW is NOT merged with the directory's inheritable ACEs
// (measured: the file comes out with exactly these three entries and no inherited one). So the file is SYSTEM full,
// Administrators full, INTERACTIVE read + delete, and nobody else has any access. INTERACTIVE and not Users on
// purpose: the ETW proxy's account is denied interactive logon by the installer and can never hold that SID, where a
// grant to Users would hand it the delete (the directory's DENY for it is not inherited by a file created this way).
// disposition: CREATE_ALWAYS for a state file; CREATE_NEW to CLAIM a marker, which fails with ERROR_FILE_EXISTS when
// another process holds it (E3-F8). On false, GetLastError() is the failure's own code.
static bool WriteSmallForSession(std::wstring const& path, const void* data, DWORD len, DWORD disposition = CREATE_ALWAYS)
{
    SECURITY_ATTRIBUTES sa = { sizeof(sa) };
    if (!ConvertStringSecurityDescriptorToSecurityDescriptorW(L"D:(A;;FA;;;SY)(A;;FA;;;BA)(A;;FRSD;;;IU)",
                                                              SDDL_REVISION_1, &sa.lpSecurityDescriptor, nullptr))
    {
        const DWORD e = GetLastError();
        BLogE(L"NOTIFY state file: SDDL conversion failed (%lu), %s not written", e, path.c_str());
        SetLastError(e);
        return false;
    }
    const bool ok = WriteSmallA(path, data, len, &sa, disposition);
    const DWORD e = GetLastError();
    LocalFree(sa.lpSecurityDescriptor);
    SetLastError(e);
    return ok;
}

// THE ROW A NOTICE IS, CARRIED IN FILE NAMES (E3, the bridge-stopped notice's delivery). The agent names its notify file
// out-<n>@<component>.<id>@<utc>@<life>.txt (notifyerr.c): the report's wall-clock seconds (UTC, shown only: the guest
// clock steps) and the token of the agent life that reported it (E3-F2). Each hop of the one-shot writes the same tag
// into the name of the file it hands on - the handoff's, and every deferral's - so a copy queued for later keeps the life
// and time it was reported in. The kind suffix stays last, so DeferredKind and the names from before the tag read as
// they did. Anything that does not parse, to the character, is no tag: what every notice was before.
struct NotifyTag
{
    std::string component, id;
    unsigned long long utc = 0, life = 0;   // 0 = a tag without them (@<component>.<id> alone)
    bool ok = false;
};

static NotifyTag NotifyTagOf(std::wstring const& path)
{
    NotifyTag t;
    // The handoff hands its child the 8.3 short path, which has no tag in it.
    std::wstring p = path;
    wchar_t longp[MAX_PATH * 2];
    const DWORD ln = GetLongPathNameW(path.c_str(), longp, RTL_NUMBER_OF(longp));
    if (ln && ln < RTL_NUMBER_OF(longp)) p = longp;
    const size_t sl = p.find_last_of(L"\\/");
    std::wstring name = (sl == std::wstring::npos) ? p : p.substr(sl + 1);
    const size_t at = name.find(L'@');
    if (at == std::wstring::npos) return t;
    std::wstring rest = name.substr(at + 1);
    const size_t dot = rest.find_last_of(L'.');   // the extension
    if (dot == std::wstring::npos) return t;
    rest = rest.substr(0, dot);
    // A deferral's name ends -<kind> after the tag: cut it.
    const size_t lastAt = rest.find_last_of(L'@');
    const size_t dash = rest.find_last_of(L'-');
    if (dash != std::wstring::npos && (lastAt == std::wstring::npos || dash > lastAt))
    {
        const std::wstring k = rest.substr(dash + 1);
        if (k == L"error" || k == L"warning" || k == L"info") rest = rest.substr(0, dash);
    }
    std::vector<std::wstring> f;
    for (size_t s = 0;;)
    {
        const size_t e = rest.find(L'@', s);
        f.push_back(rest.substr(s, e == std::wstring::npos ? std::wstring::npos : e - s));
        if (e == std::wstring::npos) break;
        s = e + 1;
    }
    if (f.size() != 1 && f.size() != 3) return t;
    const size_t cd = f[0].find(L'.');
    if (cd == std::wstring::npos || cd == 0 || cd + 1 >= f[0].size()) return t;
    auto nameOk = [](std::wstring const& s) {
        if (s.empty() || s.size() > QERR_MAX_ID) return false;
        for (wchar_t c : s) if (!((c >= L'a' && c <= L'z') || (c >= L'0' && c <= L'9') || c == L'-')) return false;
        return true;
    };
    auto numOf = [](std::wstring const& s, unsigned long long* out) {
        if (s.empty() || s.size() > 20) return false;
        unsigned long long v = 0;
        for (wchar_t c : s) { if (c < L'0' || c > L'9') return false; v = v * 10 + (unsigned)(c - L'0'); }
        *out = v; return v != 0;
    };
    const std::wstring c = f[0].substr(0, cd), i = f[0].substr(cd + 1);
    if (!nameOk(c) || !nameOk(i)) return t;
    if (f.size() == 3 && (!numOf(f[1], &t.utc) || !numOf(f[2], &t.life))) return t;
    t.component = Utf8(c); t.id = Utf8(i); t.ok = true;
    return t;
}

// "@<component>.<id>[@<utc>@<life>]", or "" for no tag.
static std::wstring NotifyTagName(NotifyTag const& t)
{
    if (!t.ok) return L"";
    std::wstring s = L"@" + std::wstring(t.component.begin(), t.component.end()) + L"." + std::wstring(t.id.begin(), t.id.end());
    if (t.utc && t.life) s += L"@" + std::to_wstring(t.utc) + L"@" + std::to_wstring(t.life);
    return s;
}

// The RUNNING agent life's token (QERR_LIFE_VALUE in QERR_BOOT_KEY), READ ONLY: every agent start writes it (notifyerr.c
// QerrInit), and this process may be the interactive user, who cannot. 0 = unreadable: the caller may not guess which
// life is running.
static unsigned long long LifeTokenRead()
{
    HKEY key = nullptr;
    if (RegOpenKeyExA(HKEY_LOCAL_MACHINE, QERR_BOOT_KEY, 0, KEY_READ | KEY_WOW64_64KEY, &key) != ERROR_SUCCESS) return 0;
    ULONGLONG v = 0; DWORD type = 0, cb = sizeof(v);
    const LONG r = RegQueryValueExA(key, QERR_LIFE_VALUE, nullptr, &type, (LPBYTE)&v, &cb);
    RegCloseKey(key);
    return (r == ERROR_SUCCESS && type == REG_QWORD && cb == sizeof(v)) ? (unsigned long long)v : 0;
}

// THE CONSOLE USER HOLDS TWO TOKENS WHILE UAC IS ON, AND THE RELAY IS STARTED ON THE FILTERED ONE.
// An administrator's logon is split: the session runs on the filtered token, and a process started "as administrator" -
// the installer run by hand, and every notice it sends - holds the elevated one. Same name, same session, so the
// account test in NotifyHandoffToSession calls it the console user and it sends inline. qrexec-agent starts the relay
// on the session's own token, the filtered one, and that relay does not connect to the pipe an elevated sender
// created. Measured on a Windows 11 guest with UAC on, same binary, same user, same minute: a sender on the filtered
// token connected and sent; one at High integrity logged "relay never connected" and queued its notice for the next
// bridge start - which, for the installer's "restart this qube", is after the restart it asks for.
// So an elevated sender takes the handoff, as SYSTEM does: the task the handoff schedules runs at the default run
// level, on the filtered token, and that instance sends. With UAC off no token is split (the type reads Default) and
// nothing changes. A token that cannot be read counts as not elevated - the sender takes the inline route it took
// before - and says so.
static bool TokenIsElevatedHalf()
{
    HANDLE tok = nullptr;
    const wchar_t* step = L"OpenProcessToken";
    TOKEN_ELEVATION_TYPE type = TokenElevationTypeDefault; DWORD got = 0;
    BOOL ok = OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &tok);
    if (ok) { step = L"GetTokenInformation"; ok = GetTokenInformation(tok, TokenElevationType, &type, sizeof(type), &got); }
    const DWORD err = ok ? ERROR_SUCCESS : GetLastError();
    if (tok) CloseHandle(tok);
    if (!ok)
    {
        BLogE(L"NOTIFY handoff: cannot read own token's elevation (%s failed %lu) - an elevated sender is not "
              L"recognised and sends inline", step, err);
        return false;
    }
    return type == TokenElevationTypeFull;
}

// *why: on every false return, the reason this process did not hand the notice off - the deferral line quotes it, so a
// deferred notice says which of these left it without a route rather than assuming the first.
static bool NotifyHandoffToSession(std::wstring const& summary, std::wstring const& body, NotifyKind kind,
                                   const wchar_t** why, NotifyTag const& tag = NotifyTag())
{
    DWORD mySession = 0;
    ProcessIdToSessionId(GetCurrentProcessId(), &mySession);
    DWORD active = WTSGetActiveConsoleSessionId();
    if (active == 0xFFFFFFFF)
    { BLogW(L"NOTIFY handoff: no active console session - this message reaches nobody"); *why = L"no active console session"; return false; }

    wchar_t* user = nullptr; DWORD userLen = 0;
    if (!WTSQuerySessionInformationW(WTS_CURRENT_SERVER_HANDLE, active, WTSUserName, &user, &userLen)
        || !user || !*user)
    {
        if (user) WTSFreeMemory(user);
        BLogW(L"NOTIFY handoff: no user in session %lu - this message reaches nobody", active);
        *why = L"no user in the console session"; return false;
    }
    std::wstring who(user); WTSFreeMemory(user);

    // THE TEST IS THE ACCOUNT, NOT THE SESSION - and getting that wrong is why the first version of
    // this fix was inert. It compared sessions and returned "already interactive" whenever they
    // matched. But qrexec-agent runs a guest command AS SYSTEM IN THE INTERACTIVE SESSION, so the
    // sessions DO match (measured on win11-nfy: MYSESSION=1, ACTIVECONSOLE=1) and the handoff
    // no-opped - while the send still failed with "relay never connected".
    //
    // The real discriminator, measured the same day: notifhost run as SYSTEM fails; run as the
    // logged-on user - same session, same binary, same minute - it connects, acks FWD_RTT ok=1 and
    // puts a bubble on the dom0 desktop. ConnUp() passes GetUserNameW() as the qrexec-client-vm
    // local-user field ("@default|qubes.Notifications|<user>|..."), so under SYSTEM that field is
    // SYSTEM and the relay spawned for it never connects back.
    //
    // So: hand off whenever this process is not already running AS the console user, whatever
    // session it is in.
    wchar_t me[256] = { 0 }; DWORD meLen = RTL_NUMBER_OF(me);
    if (!GetUserNameW(me, &meLen))
    { BLogE(L"NOTIFY handoff: cannot read own user (%lu) - handoff abandoned", GetLastError()); *why = L"own user unreadable"; return false; }
    if (_wcsicmp(me, who.c_str()) == 0 && active == mySession && !TokenIsElevatedHalf())
    { *why = L"this process is the console user, so it sends inline"; return false; }   // on the token the relay gets

    // Same UTF-16LE + BOM notify file the inline path reads; deleted by the reader.
    // THE PID IS PART OF THE NAME, as it already is for the sibling deferred- queue
    // (NotifyDeferWrite below). A tick alone is not a unique name: GetTickCount64's resolution is
    // the scheduler quantum, ~15 ms, and two one-shots inside one tick would share this path - the
    // second's write would overwrite the first's text, and the second's child reading and deleting
    // it would make the FIRST parent's existence check read "delivered" for content that was never
    // sent. Concurrent one-shots are separate processes (each --notify invocation is its own), so
    // the pid separates them. The delivery verdict below is only as sound as this name.
    std::wstring dir = StateDir();
    std::wstring file = dir + L"\\handoff-" + std::to_wstring(GetTickCount64())
                      + L"-" + std::to_wstring(GetCurrentProcessId()) + NotifyTagName(tag) + L".txt";   // the row rides on (E3)
    std::wstring text = summary; if (!body.empty()) { text += L"\n"; text += body; }
    std::vector<BYTE> raw; raw.push_back(0xFF); raw.push_back(0xFE);
    raw.insert(raw.end(), (const BYTE*)text.data(), (const BYTE*)text.data() + text.size() * sizeof(wchar_t));
    if (!WriteSmallForSession(file, raw.data(), (DWORD)raw.size()))
    { BLogE(L"NOTIFY handoff: cannot write %s", file.c_str()); *why = L"the handoff file was not written"; return false; }

    wchar_t self[MAX_PATH] = { 0 };
    GetModuleFileNameW(nullptr, self, RTL_NUMBER_OF(self));
    wchar_t shortSelf[MAX_PATH] = { 0 };
    if (!GetShortPathNameW(self, shortSelf, RTL_NUMBER_OF(shortSelf))) wcscpy_s(shortSelf, self);
    wchar_t shortFile[MAX_PATH] = { 0 };
    if (!GetShortPathNameW(file.c_str(), shortFile, RTL_NUMBER_OF(shortFile))) wcscpy_s(shortFile, file.c_str());

    // A unique task name per send: concurrent errors must not delete each other's task. Same reason
    // the file above carries the pid - a tick alone is not unique at ~15 ms resolution, and this
    // name is what the /create, /run and /delete below all address.
    std::wstring task = L"QwtNotifyOnce-" + std::to_wstring(GetTickCount64())
                      + L"-" + std::to_wstring(GetCurrentProcessId());
    wchar_t cmd[MAX_PATH * 3 + 256];
    // THE KIND TRAVELS WITH THE MESSAGE. The relaunched instance reads its kind from its own command line, and one
    // that is given none sends an error, which stays on the user's screen until dismissed. So does the hold section
    // (E3-F6): the instance may put up a guest window, and reads the going-down copy in that header first. A nonce'd
    // section name is at most 45 characters, so the /tr stays far inside Task Scheduler's 261 with 8.3 paths.
    const std::wstring holdArg = g_holdName.empty() ? std::wstring() : L" --hold " + g_holdName;
    swprintf(cmd, RTL_NUMBER_OF(cmd),
             L"schtasks.exe /create /tn %s /tr \"%s --notify-file %s%s%s\" /sc once /st 00:00 /ru %s /it /f",
             task.c_str(), shortSelf, shortFile, SeverityArg(kind), holdArg.c_str(), who.c_str());
    STARTUPINFOW si = { sizeof(si) }; PROCESS_INFORMATION pi = {};
    if (!CreateProcessW(nullptr, cmd, nullptr, nullptr, FALSE, CREATE_NO_WINDOW, nullptr, nullptr, &si, &pi))
    {
        BLogE(L"NOTIFY handoff: schtasks /create failed %lu - this message reaches nobody", GetLastError());
        *why = L"schtasks /create did not start"; return false;
    }
    WaitForSingleObject(pi.hProcess, 15000);
    CloseHandle(pi.hThread); CloseHandle(pi.hProcess);

    swprintf(cmd, RTL_NUMBER_OF(cmd), L"schtasks.exe /run /tn %s", task.c_str());
    STARTUPINFOW si2 = { sizeof(si2) }; PROCESS_INFORMATION pi2 = {};
    if (!CreateProcessW(nullptr, cmd, nullptr, nullptr, FALSE, CREATE_NO_WINDOW, nullptr, nullptr, &si2, &pi2))
    {
        BLogE(L"NOTIFY handoff: schtasks /run failed %lu - this message reaches nobody", GetLastError());
        *why = L"schtasks /run did not start"; return false;
    }
    WaitForSingleObject(pi2.hProcess, 15000);
    CloseHandle(pi2.hThread); CloseHandle(pi2.hProcess);

    // The task must be reaped, or every notification leaves one behind for ever. Give the relaunched
    // instance time to connect and send before removing its task.
    Sleep(6000);

    // DID THE MESSAGE ACTUALLY REACH ANYONE? Until 2026-10-23 this function did not ask, and the
    // success line below was UNCONDITIONAL: it reported "ran in session N as <user>" whenever
    // schtasks /run returned, which says only that the scheduler accepted the request. MEASURED on
    // acceptance run 39858373864, cell win10-upgrade: the relaunched instance exited 3 - its own
    // "NOTIFY one-shot: unreadable/empty <file> - notification LOST" - while THIS function logged
    // success. Task Scheduler recorded it as return code 2147942403, which is HRESULT_FROM_WIN32(3)
    // and NOT ERROR_PATH_NOT_FOUND however much it looks like it. A user-facing error notification
    // was lost and reported as delivered, and the only surviving trace was a TaskScheduler 201
    // record that the acceptance log sweep caught.
    //
    // THE ACK NEEDS NO NEW PROTOCOL, because the contract already exists: ReadNotifyFile() deletes
    // the file as soon as it has opened it, and returns false WITHOUT deleting when it cannot open
    // it. So a handoff file that is STILL THERE after the wait means the reader never got it. That
    // is locale-independent, which parsing schtasks' "Last Result" would not be - this project ships
    // a German golden and localised output has bitten it before.
    bool delivered = (GetFileAttributesW(file.c_str()) == INVALID_FILE_ATTRIBUTES);

    swprintf(cmd, RTL_NUMBER_OF(cmd), L"schtasks.exe /delete /tn %s /f", task.c_str());
    STARTUPINFOW si3 = { sizeof(si3) }; PROCESS_INFORMATION pi3 = {};
    if (CreateProcessW(nullptr, cmd, nullptr, nullptr, FALSE, CREATE_NO_WINDOW, nullptr, nullptr, &si3, &pi3))
    { WaitForSingleObject(pi3.hProcess, 15000); CloseHandle(pi3.hThread); CloseHandle(pi3.hProcess); }

    // RE-READ THE VERDICT, BECAUSE THE ONE ABOVE IS NOW SECONDS OLD AND ACTING ON IT COSTS A
    // DUPLICATE. Between that read and this branch sits a whole `schtasks /delete` round trip - a
    // CreateProcessW plus a wait of up to 15 s - and a child that started late reads the file
    // inside that window, which DELETES it (ReadNotifyFile's `take`) and sends. The stale verdict
    // then says "never read" about a message that was just delivered, this function returns false,
    // and NotifyOnceMain's caller contract sends it INLINE as well: two bubbles for one message.
    // (The same three lines in the same order - `one-shot sent ok=1`, `handoff ... never read`, `one-shot sent ok=1`
    // again - also come from a child that sent and could not DELETE the file. That case is WriteSmallForSession's,
    // above; this re-read is for the late child only, which nothing has measured yet.)
    // IT CANNOT LOSE A MESSAGE. The re-read only ever turns a false negative into delivered=true;
    // a file that is genuinely still there reads the same as before and still falls through to the
    // loud branch. RESIDUAL, unmeasured: a child slower than the whole /run + 6 s + /delete
    // sequence still produces a double, which is the Sleep(6000) bound's own question
    // ([[NOTIFYSENTTWICEAFTERAFAILEDHANDOFF]]) and not a bound this change may guess at.
    if (!delivered)
        delivered = (GetFileAttributesW(file.c_str()) == INVALID_FILE_ATTRIBUTES);

    if (!delivered)
    {
        // LOUD, and self-diagnosing: the next occurrence must say WHY rather than leave the reader
        // to re-derive it. The open question this does not answer is why the reader could not open a
        // file this process had just written - an ACL on a SYSTEM-created file read by the
        // interactive user, or the 8.3 short path not resolving in that session are both live
        // candidates, so the fields that would separate them are printed here.
        // A reader that DID open the file and send, and could not DELETE it, says so itself (ReadNotifyFile) - so a
        // "never read" with no such line beside it is one of the two above.
        // The file EXISTS in this branch - that is what !delivered means - so its attributes are
        // valid and GetLastError() here would be a stale value from an unrelated call. Report what
        // is actually known: the attributes, and the exact strings the child was handed.
        const DWORD attr = GetFileAttributesW(file.c_str());
        // summary= IS WHAT MAKES THIS ATTRIBUTABLE. Parent and child append to the SAME log with no
        // pid or role in the line (qtb_shared.h BLogV: `HH:MM:SS [LEVEL] msg`, and a prefix must not
        // grow - inserting [INFO] there already blinded a0-lib.sh's fwd_count,
        // [[FWDCOUNTBLINDTOTHISBUILDSBRIDGELINES]]). Every other line on this path already names its
        // summary; this one, the only total failure, named only a tick-stamped file nothing else
        // mentions - so with three concurrent one-shots in flight, as in GWeck's bundle, no reader
        // could tell which message the failure belonged to or whose `sent ok=1` preceded it.
        BLogE(L"NOTIFY handoff: the relaunched instance never read the handoff - this message reaches "
              L"nobody. file=%s attr=0x%lx short=%s ran-as=%s session=%lu self=%s summary=%s",
              file.c_str(), attr, shortFile, who.c_str(), active, shortSelf, summary.c_str());
        DeleteFileW(file.c_str());   // the reader did not take it; do not leave it to accumulate
        *why = L"the relaunched instance never read the handoff";
        return false;
    }

    BLog(L"NOTIFY handoff: ran in session %lu as %s (this process is session %lu)",
         active, who.c_str(), mySession);
    return true;
}

// --- A MESSAGE WITH NO ROUTE IS DEFERRED, NOT DROPPED (NOTIFYLOSTINSESSIONGAP) ----------------
//
// MEASURED on win10-reinstall, acceptance run 38826875627:
//   06:41:28 BRIDGE stopped (rc=0)
//   06:41:47 [ERROR] NOTIFY one-shot: no connection to dom0 ... - notification LOST
//   06:41:52 [INFO]  NOTIFY handoff: ran in session 1 as user (this process is session 0)
// A user-facing message was raised in the 19 s gap between the bridge stopping and a session being
// available, and it was dropped. FIVE SECONDS LATER a handoff ran fine, so the route was coming -
// the message just had nowhere to wait. The owner's rule on this project is "no doubles, nothing
// lost", and a loss is P1.
//
// WHY NOT A RETRY OR A WAIT. Both routes need something this process cannot summon: the handoff
// needs a console session to know which user to schedule as, and ConnUp() needs to be running AS
// that user (it passes GetUserNameW() as qrexec-client-vm's local-user field, so under SYSTEM the
// relay never connects back). Spinning on either would be a timer against someone else's progress,
// which is not how anything here waits. So the message is PERSISTED and delivered by the first
// process that genuinely has a route.
//
// THE FORMAT AND THE SEND PATH ARE BOTH REUSED, not reinvented: the file is the same UTF-16LE+BOM
// shape ReadNotifyFile() already parses (summary on line 1, body the rest), and the drain spawns
// `self --notify-file <f>`, the same proven one-shot the handoff and the NotifyErr route use. The
// reader deletes the file, so a deferred message is sent exactly ONCE - deferral cannot become a
// double, which would be the same P1 from the other side.
// THE KIND RIDES IN THE NAME (deferred-<tick>-<pid>-<kind>.txt), because the drain relaunches the one-shot from the name
// alone and the file's text is ReadNotifyFile's summary/body shape, which has no room for it. A name from before the
// suffix existed drains as an error, which is what it was sent as then.
static bool NotifyDeferWrite(std::wstring const& summary, std::wstring const& body, NotifyKind kind, const wchar_t* why,
                             NotifyTag const& tag = NotifyTag())
{
    // The row, and for a row with a past-tense line its failure's time and boot, ride in the name (NotifyTagOf, E3).
    std::wstring file = StateDir() + L"\\deferred-" + std::to_wstring(GetTickCount64())
                      + L"-" + std::to_wstring(GetCurrentProcessId()) + NotifyTagName(tag) + L"-" + KindName(kind) + L".txt";
    std::wstring text = summary; if (!body.empty()) { text += L"\n"; text += body; }
    std::vector<BYTE> raw; raw.push_back(0xFF); raw.push_back(0xFE);
    raw.insert(raw.end(), (const BYTE*)text.data(), (const BYTE*)text.data() + text.size() * sizeof(wchar_t));
    if (!WriteSmallForSession(file, raw.data(), (DWORD)raw.size()))
    { BLogE(L"NOTIFY defer: cannot write %s - notification LOST summary=%s", file.c_str(), summary.c_str()); return false; }
    BLogW(L"NOTIFY deferred: no route yet (not handed off: %s; no dom0 connection from this process) - "
          L"queued as %s, the session bridge sends it summary=%s", why, file.c_str(), summary.c_str());
    return true;
}

// The kind a deferred file's name carries, read with the writer's own KindName so the two cannot drift; no suffix is an error.
static NotifyKind DeferredKind(std::wstring const& name)
{
    for (NotifyKind k : { NotifyKind::Info, NotifyKind::Warning })
    {
        const std::wstring tail = std::wstring(L"-") + KindName(k) + L".txt";
        if (name.size() >= tail.size() && _wcsicmp(name.c_str() + name.size() - tail.size(), tail.c_str()) == 0) return k;
    }
    return NotifyKind::Error;
}

// Set by the main loop when the bridge leaves because it cannot forward (Opus audit F2): the agent sees the bridge down
// only at this process's exit, and the scope join on the drain held that exit up to 30 s per queued notice while the
// agent kept holding every new banner on a record nobody would publish. The drain then starts no further child and
// stops waiting for the one in flight, which finishes on its own; what it had not reached stays queued.
static HANDLE g_drainStop = nullptr;

// Called by the session-resident bridge at startup - the one place that reliably HAS a route.
static void NotifyDeferDrain()
{
    if (HoldSeamlessGoingDown())
    {
        BLog(L"NOTIFY deferred notices not drained: the session is going down (seamless mode) - they stay queued "
             L"for the next bridge start");
        return;
    }
    std::wstring pat = StateDir() + L"\\deferred-*.txt";
    // THE QUEUE AS IT STOOD AT THIS START, listed once. A child that cannot send takes its file and re-queues it under a
    // NEW name (a later tick), and an enumeration still open can return that name in the same pass: the child is
    // spawned again on its own re-deferral, for as long as it keeps failing. A connect failure took ~25 s per lap; the
    // one-shot's instant re-deferrals (an unreadable boot token, E3) would spin. What is re-queued waits for the next start.
    std::vector<std::wstring> queued;
    {
        WIN32_FIND_DATAW fd = {};
        HANDLE h = FindFirstFileW(pat.c_str(), &fd);
        if (h == INVALID_HANDLE_VALUE) return;
        do { if (!(fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY)) queued.push_back(fd.cFileName); } while (FindNextFileW(h, &fd));
        FindClose(h);
    }
    wchar_t self[MAX_PATH] = { 0 };
    GetModuleFileNameW(nullptr, self, RTL_NUMBER_OF(self));
    // Each child gets this bridge's hold section, as the handoff's does (E3-F6): one that puts up a guest window reads the
    // going-down copy in that header first.
    const std::wstring holdArg = g_holdName.empty() ? std::wstring() : L" --hold " + g_holdName;
    int n = 0;
    for (std::wstring const& name : queued) {
        if (g_drainStop && WaitForSingleObject(g_drainStop, 0) == WAIT_OBJECT_0)
        {
            BLog(L"NOTIFY defer-drain: stopped with the bridge's end - %s and any after it stay queued for the next bridge start", name.c_str());
            break;
        }
        std::wstring f = StateDir() + L"\\" + name.c_str();
        wchar_t cmd[MAX_PATH * 2 + 160];
        swprintf(cmd, RTL_NUMBER_OF(cmd), L"\"%s\" --notify-file \"%s\"%s%s", self, f.c_str(), SeverityArg(DeferredKind(name.c_str())),
                 holdArg.c_str());
        STARTUPINFOW si = { sizeof(si) }; PROCESS_INFORMATION pi = {};
        if (CreateProcessW(nullptr, cmd, nullptr, nullptr, FALSE, CREATE_NO_WINDOW, nullptr, nullptr, &si, &pi))
        {
            HANDLE dw[2] = { pi.hProcess, g_drainStop };
            if (WaitForMultipleObjects(g_drainStop ? 2 : 1, dw, FALSE, 30000) == WAIT_OBJECT_0 + 1)
            {
                CloseHandle(pi.hThread); CloseHandle(pi.hProcess);
                BLog(L"NOTIFY defer-drain: stopped with the bridge's end while %s was being sent - its own child finishes it "
                     L"(and deletes it once sent); any after it stay queued for the next bridge start", name.c_str());
                ++n;
                break;
            }
            DWORD rc = 1; GetExitCodeProcess(pi.hProcess, &rc);
            CloseHandle(pi.hThread); CloseHandle(pi.hProcess);
            // THE READER DELETES THE FILE ON A SUCCESSFUL SEND. A file still here after a non-zero
            // exit is left alone deliberately: the next bridge start tries it again, which is the
            // whole point of deferring. It is said out loud either way - a queue that drains
            // silently is indistinguishable from one that loses.
            BLog(L"NOTIFY defer-drain: %s sent rc=%lu%s", name.c_str(), rc,
                 rc == 0 ? L"" : L" - left queued for the next bridge start");
        }
        else BLogE(L"NOTIFY defer-drain: CreateProcess for %s failed %lu - still queued", name.c_str(), GetLastError());
        ++n;
    }
    if (n) BLogW(L"NOTIFY defer-drain: %d deferred notification(s) found at bridge start", n);
}

// The bridge's drain, on a thread of its own (census P13): a throw in it ends this thread, never the bridge.
static DWORD WINAPI DeferDrainThread(LPVOID)
{
    NameThisThread(L"notifhost: defer-drain");
    try { NotifyDeferDrain(); }
    catch (...) { try { BLogE(L"NOTIFY defer-drain threw - what it had not sent stays queued for the next bridge start"); } catch (...) {} }
    return 0;
}

// tag: the row this notice is, read from its file's name (NotifyTagOf); none for a notice given on the command line.
// The events and locks one send over one connection needs (NotifyOnceMain, NotifyStdioMain).
static bool OneShotInit()
{
    ProcessIdToSessionId(GetCurrentProcessId(), &g_mySession);
    InitializeCriticalSection(&g_corrLock);
    InitializeCriticalSection(&g_actLock);   // the reader thread touches the actions table on Dismissed
    g_rdEvt    = CreateEventW(nullptr, TRUE,  FALSE, nullptr);
    g_wrEvt    = CreateEventW(nullptr, TRUE,  FALSE, nullptr);
    g_connStop = CreateEventW(nullptr, TRUE,  FALSE, nullptr);
    g_ackEvt   = CreateEventW(nullptr, FALSE, FALSE, nullptr);
    return g_rdEvt && g_wrEvt && g_connStop && g_ackEvt;
}

static int NotifyOnceMain(std::wstring const& summaryIn, std::wstring const& bodyIn, NotifyKind kind,
                          NotifyTag const& tag = NotifyTag())
{
    std::wstring summary = summaryIn, body = bodyIn;
    // A ROW WHOSE NOTICE IS FALSE ONCE ITS AGENT LIFE HAS ENDED (E3, the bridge-stopped notice; owner's choice of delivery:
    // both a guest window at once and a later copy re-worded). The next agent life launches a new bridge, so the LIFE
    // decides, not the boot (E3-F2): with the boot, an agent restart had the next bridge's drain send "show as windows.
    // Restart the qube." while that bridge forwarded. Only a row with a past-tense line (notifytexts.h `past`) whose tag
    // carries its life reads the running one; every other notice is sent as written, as before.
    // THE RUNNING LIFE IS READ WHERE IT IS USED (second bridge audit, notifhost-2): right before the guest window and right
    // before the send, below. It was read once here, and the connect attempts between take up to ~55 s: a life that ended
    // inside them still had its window shown, or its line 1 sent to dom0 as written, while the next life's bridge
    // forwarded. A session handoff carries the notice as it came, and the instance it starts decides the same way.
    const QerrText* past = (tag.ok && tag.life) ? QerrTextPastFind(tag.component.c_str(), tag.id.c_str()) : nullptr;
    const std::wstring rowName = past ? std::wstring(tag.component.begin(), tag.component.end()) + L"." +
                                        std::wstring(tag.id.begin(), tag.id.end()) : std::wstring();

    // SESSION 0 CANNOT DELIVER. Hand off to the interactive session rather than failing there.
    const wchar_t* why = L"no reason recorded";
    if (NotifyHandoffToSession(summary, body, kind, &why, tag)) return 0;

    if (!OneShotInit()) return 3;
    // NAME WHAT WAS LOST. Every other outcome on this path carries the summary - "sent ok=1
    // summary=%s", "sent ok=0 summary=%s - notification LOST" - and this one, the only total
    // failure, carried none. MEASURED on win10-reinstall, acceptance run 38826875627: the bridge
    // stopped at 06:41:28, this line fired at 06:41:47, and a session handoff succeeded five
    // seconds later - so a user-facing message was dropped in the gap and the log cannot say which
    // one. A loss we can name is a bug report; a loss we cannot is a hole. (The drop itself is
    // NOTIFYLOSTINSESSIONGAP: the handoff needs a console session to know which user to schedule
    // as, and asks once, before one exists.)
    // NO CONNECTION IS NOT A LOSS ANY MORE - it is a deferral (NOTIFYLOSTINSESSIONGAP above). The
    // ERROR line stays for the case where even the queue cannot be written, because that IS a loss.
    if (!ConnUp())
    {
        // Queued AS IT CAME: its tag carries the life and time it was reported in, so a later start re-decides the tense.
        const bool queued = NotifyDeferWrite(summaryIn, bodyIn, kind, why, tag);
        // THE GUEST WINDOW NOW, for a notice of the running life that dom0 cannot be told: once per row and life. A notice of
        // an ended life shows none - line 1 would be false, and the window is for what is true now. Which life runs is read
        // here, after the connect attempts (notifhost-2).
        const unsigned long long lifeAtWindow = past ? LifeTokenRead() : 0;
        if (past && !lifeAtWindow)
            // Which life is running cannot be told: line 1 may be false, the past-tense line holds either way (E3-F3).
            BLogW(L"NOTIFY one-shot: %s of agent life %llu - the running life's token (QERR_BOOT_KEY %S) is unreadable, "
                  L"so it is sent in the past tense, which holds either way, and shows no guest window",
                  rowName.c_str(), tag.life, QERR_LIFE_VALUE);
        else if (past && lifeAtWindow != tag.life)
            BLog(L"QGAERRBOX %s not shown: agent life %llu has ended (running life %llu) - the notice is queued",
                 rowName.c_str(), tag.life, lifeAtWindow);
        else if (past)
        {
            // SEAMLESS MODE, SESSION GOING DOWN (docs/ADR-supervision.md item 2b, by mode; E3-F6), read from the agent's
            // hold header (--hold) RIGHT BEFORE the window: the connect attempts above take up to ~55 s, and an end can
            // start inside them. No window and no marker; the copy is queued above. No section: unknown, shown as before.
            if (HoldSeamlessGoingDown())
                BLog(L"QGAERRBOX %s not shown: seamless mode and the session is going down - the notice is queued", rowName.c_str());
            else
            {
                // CLAIMED, NOT CHECKED (E3-F8): CREATE_NEW, so two one-shots of one life cannot both pass. GIVEN BACK when
                // the box does not show, so the marker stands only for a window that did (E3-F6). One that cannot be
                // written shows the window anyway (E3-F7): a window more is better than none.
                const std::wstring boxMarker = StateDir() + L"\\errbox-" + rowName + L"." + std::to_wstring(tag.life);
                const bool claimed = WriteSmallForSession(boxMarker, "1", 1, CREATE_NEW);
                const DWORD claimErr = claimed ? ERROR_SUCCESS : GetLastError();
                if (!claimed && claimErr == ERROR_FILE_EXISTS)
                    BLog(L"QGAERRBOX %s was shown as an error window in this agent life already - not again", rowName.c_str());
                else
                {
                    if (!claimed)
                        BLogW(L"QGAERRBOX %s window marker not written (error %lu) - the window is shown anyway, and another "
                              L"copy of this agent life could show one too", rowName.c_str(), claimErr);
                    DWORD err = 0;
                    // The box's text is the whole notice, header first, as the agent's and ReportErrorSelf's are.
                    if (QerrShowErrorBox(Utf8(summary).c_str(), Utf8(summary + L"\r\n" + body).c_str(), &err))
                        BLog(L"QGAERRBOX %s shown as an error window on the console session (dom0 unreachable, the notice is queued)", rowName.c_str());
                    else
                    {
                        // Given back only if this process claimed it (second bridge audit, notifhost-5): a claim that
                        // failed may have met another process's marker, and a short write's file is gone already
                        // (WriteSmallA).
                        if (claimed) DeleteFileW(boxMarker.c_str());
                        BLogW(L"QGAERRBOX %s could NOT be shown as an error window (error %lu); the notice is queued", rowName.c_str(), err);
                    }
                }
            }
        }
        if (queued) return 5;   // queued; the session bridge will send it
        BLogE(L"NOTIFY one-shot: no connection to dom0 (policy refusal? no dom0 session?) - notification LOST summary=%s", summary.c_str());
        return 3;
    }
    // WHICH LIFE RUNS, READ RIGHT BEFORE THE SEND (notifhost-2): a notice of the running life is sent as written; one of an
    // ended life, or of a life that cannot be told, is re-worded to its past-tense line and claims its marker below.
    std::wstring pastMarker;   // of an ended life: claimed right before the send (below)
    if (past)
    {
        const unsigned long long lifeNow = LifeTokenRead();
        // Which life is running cannot be told: line 1 may be false, the past-tense line holds either way (E3-F3).
        if (!lifeNow)
            BLogW(L"NOTIFY one-shot: %s of agent life %llu - the running life's token (QERR_BOOT_KEY %S) is unreadable, "
                  L"so it is sent in the past tense, which holds either way, and shows no guest window",
                  rowName.c_str(), tag.life, QERR_LIFE_VALUE);
        if (!(lifeNow != 0 && lifeNow == tag.life))
        {
            // ONE PAST-TENSE COPY PER ENDED LIFE: a marker per row and life.
            pastMarker = StateDir() + L"\\past-" + rowName + L"." + std::to_wstring(tag.life);
            // The report's time, for the reader only (UTC; the guest clock steps, so it decides nothing).
            char when[48] = "an unknown time";
            ULARGE_INTEGER u; u.QuadPart = (tag.utc + 11644473600ULL) * 10000000ULL;
            FILETIME ft; ft.dwLowDateTime = u.LowPart; ft.dwHighDateTime = u.HighPart;
            SYSTEMTIME st;
            if (FileTimeToSystemTime(&ft, &st))
                _snprintf_s(when, sizeof(when), _TRUNCATE, "%04u-%02u-%02u %02u:%02u UTC",
                            st.wYear, st.wMonth, st.wDay, st.wHour, st.wMinute);
            char line[QERR_MAX_TEXT];
            if (!QerrFormatHeader(line, sizeof(line), past->past, when))
            {
                BLogE(L"NOTIFY one-shot: %s past-tense line did not render - left queued", rowName.c_str());
                ConnDown();
                return NotifyDeferWrite(summaryIn, bodyIn, kind, L"the past-tense line did not render", tag) ? 5 : 3;
            }
            std::wstring wline;
            const int wn = MultiByteToWideChar(CP_UTF8, 0, line, -1, nullptr, 0);
            if (wn > 1) { wline.resize(wn - 1); MultiByteToWideChar(CP_UTF8, 0, line, -1, &wline[0], wn); }
            // Line 1 (the effect and the action) was that life's; the technical line stays: the pid and build of then.
            std::wstring rest = bodyIn;
            while (!rest.empty() && (rest.back() == L'\r' || rest.back() == L'\n')) rest.pop_back();
            const size_t nl = rest.find_last_of(L"\r\n");
            body = wline + (nl == std::wstring::npos ? std::wstring() : L"\r\n" + rest.substr(nl + 1));
            BLog(L"NOTIFY one-shot: %s of agent life %llu is sent in the past tense (running life %llu)",
                 rowName.c_str(), tag.life, lifeNow);
        }
    }
    // ONE PAST-TENSE COPY PER ENDED LIFE, CLAIMED RIGHT BEFORE THE SEND (E3-F8): CREATE_NEW, so two copies of one life - a
    // SYSTEM parent and its slow child both deferring, or the agent's per-boot record lost to a token mint race - cannot
    // both pass a check-then-write. Given back when the send fails, so a later copy may still be sent.
    bool pastClaimed = false;
    if (!pastMarker.empty())
    {
        pastClaimed = WriteSmallForSession(pastMarker, "1", 1, CREATE_NEW);
        const DWORD claimErr = pastClaimed ? ERROR_SUCCESS : GetLastError();
        if (!pastClaimed && claimErr == ERROR_FILE_EXISTS)
        {
            BLog(L"NOTIFY one-shot: %s of agent life %llu was already sent in the past tense - this copy is dropped",
                 rowName.c_str(), tag.life);
            ConnDown();
            return 0;
        }
        if (!pastClaimed)
            BLogW(L"NOTIFY one-shot: %s past-tense marker not written (error %lu) - sent anyway; a second copy of that agent "
                  L"life could be sent too", rowName.c_str(), claimErr);
    }
    bool ok = ForwardText(summary, body, 0, kind);   // an error stays until dismissed; --severity warning/info expire
    if (!ok && pastClaimed) DeleteFileW(pastMarker.c_str());   // given back, and only by its claimant (notifhost-5)
    // A DELIVERED LINE DECLARES WHAT IT DELIVERED, not whether the send worked. This logged INFO for
    // every successful send, including the ones that put a FAILURE in front of the user - so
    // `[INFO] NOTIFY one-shot: sent ok=1 summary=The PV NIC setup task failed` was, to any
    // severity-reading sweeper, indistinguishable from an informational toast. Measured on
    // win10-acc 2026-10-15: dom0 told the user a component of ours had failed and the run's
    // error_lines read 0.
    // The level now follows the notification's OWN kind, which this function already carries:
    // Error -> E, Warning -> W, Info -> I. That is precise rather than blanket - an informational
    // toast still reads INFO - and it means the generic "any undeclared error line is a defect"
    // gate catches a user-visible failure without needing to know anything about this path.
    if (ok) {
        if (kind == NotifyKind::Error)        BLogE(L"NOTIFY one-shot: sent ok=1 summary=%s", summary.c_str());
        else if (kind == NotifyKind::Warning) BLogW(L"NOTIFY one-shot: sent ok=1 summary=%s", summary.c_str());
        else                                  BLog (L"NOTIFY one-shot: sent ok=1 summary=%s", summary.c_str());
    }
    // A send that did not land is a LOST user-facing message, and the log is the only place
    // it can be seen - dom0 cannot be asked, and the bubble is override-redirect so no
    // per-window capture can witness it either. It is declared E so a severity-reading
    // sweeper sees it; it read INFO, identical to a success, until 2026-10-14.
    else BLogE(L"NOTIFY one-shot: sent ok=0 summary=%s - notification LOST", summary.c_str());
    ConnDown();
    return ok ? 0 : 4;
}

// --- secondary error route: this helper's OWN faults (notifyerr.h) ------------------------
//
// The bridge has two FATAL exits that recur at every agent start for the life of the guest (nothing
// restarts it in between - Task Scheduler restarts nothing that ran, measured 2026-11-13 - and it dies
// the same way each time): listener access DENIED, and listener init throwing. Each is logged here in bridge.log and as QGANOTIFBRIDGEEXIT in
// the agent log, and nothing else ever tells a human that the bridge they turned on is doing nothing.
// So each is also reported through the same one-shot `--notify-file` path the agent uses, with
// the SAME per-boot marker files (state dir shared with notifyerr.c), so the once-per-boot rule
// holds across agent restarts within a boot and across the two binaries.
//
// Gate: --notify-errors N on the command line, resolved by the agent (the single reader of the
// service.notify-errors gate); absent = off. Fail-open: nothing here can affect the exit path
// that calls it; every failure is one BLog line. A FRESH instance of this exe is spawned for the
// send rather than calling NotifyOnceMain in-process: the FATAL paths run before the bridge's
// connection state exists, and a diagnostic must not borrow the state of the thing that failed.
// SAME HONEST LIMIT as everywhere else: this rides qrexec-agent and delivers nothing without it -
// and then, or when the gate is off, THE ERROR WINDOW (errbox.h, the same pure rule QerrWindowWanted
// as the agent's notifyerr.c): the user sees it on the console session, under the same per-boot
// record, so never a storm and never a box beside a dom0 notification for one error.
static int g_notifyErrorsGate = 0;

// The box, from this user-session process (WTSSendMessage to its own session). d is the route's decision; the box is
// shown only when the pure rule says dom0 was not told. Logged either way.
static void ShowErrorBoxSelf(QerrDecision d, const char* id, const char* header, const char* text, const wchar_t* why)
{
    if (!QerrWindowWanted(d)) return;
    DWORD err = 0;
    if (QerrShowErrorBox(header, text, &err))
        BLog(L"QGAERRBOX notifhost.%S shown as an error window on the console session (%s)", id, why);
    else
        BLog(L"QGAERRBOX notifhost.%S could NOT be shown as an error window (error %lu) after %s - bridge.log is the only record", id, err, why);
}

static bool ReadSmallA(std::wstring const& path, std::string& out)
{
    HANDLE h = CreateFileW(path.c_str(), GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE, nullptr,
                           OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (h == INVALID_HANDLE_VALUE) return false;
    char buf[256]; DWORD rd = 0;
    BOOL ok = ReadFile(h, buf, sizeof(buf) - 1, &rd, nullptr);
    CloseHandle(h);
    if (!ok) return false;
    out.assign(buf, rd);
    return true;
}
static bool WriteSmallA(std::wstring const& path, const void* data, DWORD len, SECURITY_ATTRIBUTES* sa, DWORD disposition)
{
    HANDLE h = CreateFileW(path.c_str(), GENERIC_WRITE, FILE_SHARE_READ, sa, disposition,
                           FILE_ATTRIBUTE_NORMAL, nullptr);
    if (h == INVALID_HANDLE_VALUE) return false;
    DWORD wr = 0;
    BOOL ok = WriteFile(h, data, len, &wr, nullptr);
    const DWORD e = ok ? ERROR_WRITE_FAULT : GetLastError();   // a short write sets no code of its own
    CloseHandle(h);
    if (ok && wr == len) return true;
    // A CLAIM THAT DID NOT COMPLETE IS GIVEN BACK BY ITS CLAIMANT (second bridge audit, notifhost-5): the file CREATE_NEW
    // made is this process's, and left behind it would read as claimed to every later one-shot. The caller deletes only
    // a marker it claimed, so nobody else may delete this one.
    if (disposition == CREATE_NEW) DeleteFileW(path.c_str());
    SetLastError(e);
    return false;
}

// key = a row of notifytexts.h ("listener-denied", "listener-init"): the text is rendered the way
// the agent's offline render test renders it - header, line 1, the cause, and the technical line
// with this process's pid, this helper's exit code and this image's build (modver.h; "" renders
// "build unknown").
static void ReportErrorSelf(const char* key)
{
    const QerrText* t = QerrTextFind(key);
    if (!t) { BLogE(L"NOTIFYERR no text row '%S' (a bug of ours) - not sent", key); return; }
    const char* id = t->id;
    char text[QERR_MAX_TEXT + 256], header[200], build[32] = { 0 };
    (void)QerrModuleVersion(build, sizeof(build));
    if (!QerrRenderText(text, sizeof(text), t, nullptr, (unsigned long)GetCurrentProcessId(), build) ||
        !QerrFormatHeader(header, sizeof(header), t->header, nullptr))
    { BLogE(L"NOTIFYERR notifhost.%S not sent: the text did not render", id); return; }
    // Dropped after the render and before anything is written, as the agent's route drops it (notifyerr.c).
    if (HoldSeamlessGoingDown())
    {
        BLog(L"NOTIFYERR notifhost.%S not sent: %S (seamless mode, the session is going down)", id,
             QerrDecisionName(QERR_DROPPED_GOINGDOWN));
        return;
    }

    wchar_t pd[MAX_PATH];
    if (!GetEnvironmentVariableW(L"ProgramData", pd, RTL_NUMBER_OF(pd))) wcscpy_s(pd, L"C:\\ProgramData");
    std::wstring qdir = std::wstring(pd) + L"\\Qubes";
    std::wstring dir = qdir + L"\\notify-errors";
    CreateDirectoryW(qdir.c_str(), nullptr);
    CreateDirectoryW(dir.c_str(), nullptr);

    wchar_t wid[QERR_MAX_ID + 1] = { 0 };
    MultiByteToWideChar(CP_UTF8, 0, id, -1, wid, (int)RTL_NUMBER_OF(wid));
    std::wstring marker = dir + L"\\notifhost." + wid;
    std::wstring countPath = dir + L"\\.count";

    // The boot stamp is DERIVED here (wall clock - uptime), not the shared volatile token the agent and the
    // guest scripts use (QERR_BOOT_KEY): this bridge runs as the interactive USER (a /ru <user> /it task), and
    // minting or even opening that HKLM key for write needs SYSTEM or an elevated token - a user-context read
    // finds no token until the agent has reported something. Sharing it needs the agent to mint it at start and
    // this side to open it read-only; recorded in findings/issues.md, not done here (rz39 notification texts).
    FILETIME ft; GetSystemTimeAsFileTime(&ft);
    ULARGE_INTEGER u; u.LowPart = ft.dwLowDateTime; u.HighPart = ft.dwHighDateTime;
    long long now = (long long)(u.QuadPart / 10000000ULL) - 11644473600LL - (long long)(GetTickCount64() / 1000ULL);

    std::string s; long long mb = 0, cb = 0; unsigned cnt = 0, newCnt = 0;
    int mp = ReadSmallA(marker, s) && QerrParseMarker(s.c_str(), &mb);
    int cp = ReadSmallA(countPath, s) && QerrParseCount(s.c_str(), &cb, &cnt);
    QerrDecision d = QerrDecide(t->sev, t->component, id, text, mp, mb, cp, cb, cnt, now, &newCnt);
    if (d != QERR_SEND) { BLogE(L"NOTIFYERR notifhost.%S not sent: %S", id, QerrDecisionName(d)); return; }

    char kv[64];
    if (!QerrFormatMarker(kv, sizeof(kv), now) || !WriteSmallA(marker, kv, (DWORD)strlen(kv)) ||
        !QerrFormatCount(kv, sizeof(kv), now, newCnt) || !WriteSmallA(countPath, kv, (DWORD)strlen(kv)))
    {
        // No once-per-boot record, so no send and no dedupe: the box once (this process reports at most twice and exits).
        BLog(L"NOTIFYERR state dir not writable, not sent (a box is shown instead)");
        ShowErrorBoxSelf(QERR_FAIL_TRANSPORT, id, header, text, L"the state dir could not be written");
        return;
    }
    // GATED: dom0 is not told (the operator's choice), the user is - under the record just written.
    if (!g_notifyErrorsGate)
    {
        BLogE(L"NOTIFYERR notifhost.%S not sent to dom0: gated - shown as a window instead", id);
        ShowErrorBoxSelf(QERR_GATED, id, header, text, L"gated");
        return;
    }

    // UTF-16LE + BOM, what ReadNotifyFile reads; a unique name per send (it is deleted after reading).
    std::wstring file = dir + L"\\out-notifhost-" + std::to_wstring(GetTickCount64()) + L".txt";
    std::wstring wtext; int n = MultiByteToWideChar(CP_UTF8, 0, text, -1, nullptr, 0);
    if (n <= 1) return;
    wtext.resize(n - 1);
    MultiByteToWideChar(CP_UTF8, 0, text, -1, &wtext[0], n);
    std::vector<BYTE> body; body.push_back(0xFF); body.push_back(0xFE);
    body.insert(body.end(), (const BYTE*)wtext.data(), (const BYTE*)wtext.data() + wtext.size() * sizeof(wchar_t));
    if (!WriteSmallA(file, body.data(), (DWORD)body.size()))
    { BLog(L"NOTIFYERR cannot write notify file - not sent"); ShowErrorBoxSelf(QERR_FAIL_TRANSPORT, id, header, text, L"the notify file could not be written"); return; }

    wchar_t self[MAX_PATH] = { 0 };
    GetModuleFileNameW(nullptr, self, RTL_NUMBER_OF(self));
    wchar_t cmd[MAX_PATH * 2 + 64];
    swprintf(cmd, RTL_NUMBER_OF(cmd), L"\"%s\" --notify-file \"%s\"", self, file.c_str());
    STARTUPINFOW si = { sizeof(si) }; PROCESS_INFORMATION pi = {};
    if (!CreateProcessW(nullptr, cmd, nullptr, nullptr, FALSE, CREATE_NO_WINDOW, nullptr, nullptr, &si, &pi))
    {
        BLog(L"NOTIFYERR CreateProcess(self --notify-file) failed %lu - not sent", GetLastError());
        ShowErrorBoxSelf(QERR_FAIL_TRANSPORT, id, header, text, L"the notify helper could not be started");
        return;
    }
    CloseHandle(pi.hThread); CloseHandle(pi.hProcess);   // fire and forget
    BLog(L"NOTIFYERR notifhost.%S sent to dom0 (#%u this boot)", id, newCnt);
}

// --- bridge main --------------------------------------------------------------------------

// RECORD A DEPARTURE WE ASKED FOR (qtb_shared.h). "<pid> <reason> <tick>", written next to the bridge's
// other control surfaces, in a file this process creates and therefore owns. The PID is what makes it evidence:
// the agent accepts the reason only from the instance that just exited, so a file from an earlier
// bridge cannot excuse a later real death. A stand-down before any pid is published has only the tick: the agent
// accepts it when it is no earlier than the launch it awaits. Best-effort by design - if the write fails the agent
// simply sees no reason and reports the exit as before, which is the safe direction: a death
// wrongly reported is noise, a death silently swallowed is the failure this project refuses.
static void WriteExitReason(const wchar_t* reason)
{
    const std::wstring path = StateDir() + QTB_EXITREASON_FILE;
    HANDLE h = CreateFileW(path.c_str(), GENERIC_WRITE, FILE_SHARE_READ, nullptr,
                           CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (h == INVALID_HANDLE_VALUE) { BLog(L"exit-reason: cannot write %s (%lu)", path.c_str(), GetLastError()); return; }
    char line[128];
    const int n = _snprintf_s(line, sizeof(line), _TRUNCATE, "%lu %ls %llu %llx\n",
                              GetCurrentProcessId(), reason, (unsigned long long)GetTickCount64(), g_agentLife);
    DWORD wr = 0;
    if (n > 0) WriteFile(h, line, (DWORD)n, &wr, nullptr);
    CloseHandle(h);
    // WHAT WAS RECORDED, NOT WHAT IT IS (second bridge audit, notifhost-6): this said "an intended departure, not a
    // death" for every record, and a listener that threw at start (wmain, listener-init) or a stand-down row is the
    // end of the bridge. The agent decides what a record excuses.
    BLog(L"exit-reason recorded: %s (pid %lu)", reason, GetCurrentProcessId());
}

// A CRASH BEFORE THE PID IS PUBLISHED IS RECORDED, because nothing else can see it (second bridge audit, notifhost-1).
// The agent watches a bridge's exit only from the pid it publishes. Before that, a crash left bridge.log's CRASH line
// and nothing the agent reads: its 60 s check took it for a bridge that never published, and dom0 heard nothing. The
// record is crash-<code> (qtb_shared.h). It is written before the CRASH line, from the path BridgeMain resolved at its
// start and a buffer on the stack. Once the pid is published nothing is written here: the agent sees that exit, with
// this code, and reports it as any death. A fail-fast (__fastfail, a heap-corruption stop) bypasses every filter, and
// for it the 60 s ERROR is still the only report.
static LONG WINAPI BridgeStartCrashFilter(EXCEPTION_POINTERS* ep)
{
    if (!g_pidPublished && g_crashRecordPath[0] && ep && ep->ExceptionRecord)
    {
        HANDLE h = CreateFileW(g_crashRecordPath, GENERIC_WRITE, FILE_SHARE_READ, nullptr, CREATE_ALWAYS,
                               FILE_ATTRIBUTE_NORMAL, nullptr);
        if (h != INVALID_HANDLE_VALUE)
        {
            char line[96];
            const int n = _snprintf_s(line, sizeof(line), _TRUNCATE, "%lu %ls%08lx %llu %llx\n", GetCurrentProcessId(),
                                      QTB_REASON_CRASH_PREFIX, (unsigned long)ep->ExceptionRecord->ExceptionCode,
                                      (unsigned long long)GetTickCount64(), g_agentLife);
            DWORD wr = 0;
            if (n > 0) WriteFile(h, line, (DWORD)n, &wr, nullptr);
            CloseHandle(h);
        }
    }
    return BridgeCrashFilter(ep);
}

static int BridgeMain()
{
    NameThisThread(L"notifhost: bridge-main");
    SetUnhandledExceptionFilter(BridgeStartCrashFilter);   // crash breadcrumb (BridgeCrashFilter), recorded until the pid is published
    // THE APARTMENT FIRST (bridge-death census P9): init_apartment throws when this thread already has a different
    // one, and it ran after the deferred drain and the first BLog had loaded other libraries into this process. Here it
    // is the first thing the thread does. A throw is caught by wmain's guard around BridgeMain.
    init_apartment(apartment_type::multi_threaded);
    {
        // The crash record's path, resolved once so BridgeStartCrashFilter builds none. A path that does not fit leaves
        // it empty, and a crash then writes no record.
        const std::wstring rp = StateDir() + QTB_EXITREASON_FILE;
        if (rp.size() < RTL_NUMBER_OF(g_crashRecordPath)) wcscpy_s(g_crashRecordPath, rp.c_str());
    }
    // ALREADY RUNNING IS NOT "FINISHED". Returning 0 here made a second instance indistinguishable
    // from one that did its work and exited, and the GUI agent reports an unasked clean exit as a
    // death: FIELD-REPORTED by GWeck on 4.3.35 (forum 42717 post 175, screenshot) - "a lot of
    // notifications pop up" on VM start, of which FOUR read "The notification bridge exited
    // unexpectedly ... Cause: a clean exit nobody asked for - exit code 0", pids 8772/6796/10168/
    // 1232, each "ran 0:00:00", numbered death 1, 2, 4 and 6 of that one boot. That is this line:
    // the agent relaunches the bridge, the live instance holds the singleton, the new one exits 0
    // instantly, and the user gets a dom0 notification - every 60 s.
    // QTB_EXIT_ALREADY_RUNNING is its own code so the supervisor can tell "I am already running"
    // from "I finished", and main.c treats it as proof the bridge is alive rather than as a death. The mutex
    // is Local\\QubesToastBridgeSingleton; the holder is the running bridge, and exiting on it is NOT a death.
    // A HELD SINGLETON IS THE PREVIOUS AGENT LIFE'S BRIDGE STILL LEAVING: WAIT FOR IT, ON EVENTS (Opus audit F4). 522f507d
    // (census P15) took a holder for a hand-started --bridge, on the premise that the agent's /delete ends the task's
    // earlier instance before this one is created, and exited "cannot forward" - a whole agent life with no bridge. The
    // measured refusals contradict the premise: 5 in 4 runs (win-iso/logvol/archive 20261023T040828Z-win11de-tup,
    // 20261024T020021Z-win11de-tup, 20261030T021012Z-win11de-uc, 20261024T163952Z-win11r-sup x2), four of them on the
    // product's own reconnect exit (VCHANWEDGE or no gui-daemon client, exit 0x20514704, the watchdog's QGAWDRECONNECT
    // respawn within a second), and where the holder is named it is the predecessor's task instance ("bridge pid 4656
    // did not stop within 3 s, ending it by task delete"); in the tup runs it went on logging 13-16 s after its stop
    // file. So this instance waits - no timer - for the first of:
    //   - the singleton itself: released, or ABANDONED when the holder ends; this thread then owns it and goes on;
    //   - this agent's liveness mutex (--alive): the agent left, so does this instance (agent-gone, exit 0);
    //   - a stop file written for THIS instance: one that appears after the file was seen absent. The one there when
    //     the wait starts is the predecessor's (its agent's stop request; the predecessor deletes it as it leaves).
    // It publishes no pid meanwhile, so a holder that never leaves is still the agent's 60 s QGANOTIFNOTREADY ERROR, the
    // right report for it; and the agent's task delete ends this instance like any other.
    HANDLE mtx = CreateMutexW(nullptr, FALSE, L"Local\\QubesToastBridgeSingleton");
    if (mtx) { DWORD w = WaitForSingleObject(mtx, 0); if (w != WAIT_OBJECT_0 && w != WAIT_ABANDONED) {
        // "already holds the singleton" is the phrase tools/reported-error-diff.py counts (EXERCISE bridge-death).
        BLog(L"SINGLETON another bridge instance already holds the singleton - waiting for it to leave%s, or for a stop "
             L"file written for this one", g_agentAlive ? L" or for this agent to" : L" (no --alive: the agent's task delete ends this wait)");
        const std::wstring stopw = StateDir() + L"\\stop";
        HANDLE chg = FindFirstChangeNotificationW(StateDir().c_str(), FALSE, FILE_NOTIFY_CHANGE_FILE_NAME);
        if (chg == INVALID_HANDLE_VALUE)
        {
            chg = nullptr;
            BLogW(L"SINGLETON stop-dir watch failed %lu - a stop file for this instance is not seen while it waits (the "
                  L"agent's task delete still ends it)", GetLastError());
        }
        bool stopSeenAbsent = GetFileAttributesW(stopw.c_str()) == INVALID_FILE_ATTRIBUTES;
        const ULONGLONG waitFrom = GetTickCount64();
        for (;;)
        {
            // THE AGENT FIRST (connect audit E3): WaitForMultipleObjects reports the lowest signalled index, so when the
            // agent ends as the holder leaves, this instance leaves as agent-gone instead of taking the singleton and
            // publishing a fresh pid that the next agent life could adopt.
            HANDLE hs[3]; DWORD m = 0;
            const DWORD iAlive = g_agentAlive ? m : MAXDWORD; if (g_agentAlive) hs[m++] = g_agentAlive;
            const DWORD iMtx = m;                             hs[m++] = mtx;
            const DWORD iStop = chg ? m : MAXDWORD;           if (chg) hs[m++] = chg;
            w = WaitForMultipleObjects(m, hs, FALSE, INFINITE);
            const DWORD k = (w >= WAIT_ABANDONED_0 && w < WAIT_ABANDONED_0 + m) ? (w - WAIT_ABANDONED_0)
                          : (w < WAIT_OBJECT_0 + m) ? (w - WAIT_OBJECT_0) : MAXDWORD;
            if (k == iMtx)
            {
                // No instance calls ReleaseMutex, so every end of the holder abandons the singleton: a clean exit, a
                // crash and a kill read alike here (connect audit E1).
                BLog(L"SINGLETON taken after %llu ms - its holder ended", (unsigned long long)(GetTickCount64() - waitFrom));
                break;
            }
            if (k == iAlive)
            {
                if (chg) FindCloseChangeNotification(chg);
                BLog(L"SINGLETON the agent left while this instance waited, exiting");
                WriteExitReason(QTB_REASON_AGENT_GONE);
                return 0;
            }
            if (k == iStop)
            {
                FindNextChangeNotification(chg);
                if (GetFileAttributesW(stopw.c_str()) == INVALID_FILE_ATTRIBUTES) { stopSeenAbsent = true; continue; }
                if (!stopSeenAbsent) continue;   // still the predecessor's
                FindCloseChangeNotification(chg);
                BLog(L"SINGLETON stop requested while this instance waited, exiting");
                WriteExitReason(QTB_REASON_STOP_REQUESTED);
                return 0;
            }
            if (chg) FindCloseChangeNotification(chg);
            BLogE(L"SINGLETON the wait for the previous instance failed (%lu, %lu) - this one cannot forward, exiting %u",
                  w, GetLastError(), (unsigned)QTB_EXIT_ALREADY_RUNNING);
            return QTB_EXIT_ALREADY_RUNNING;
        }
        if (chg) FindCloseChangeNotification(chg);
    } }
    ProcessIdToSessionId(GetCurrentProcessId(), &g_mySession);
    InitializeCriticalSection(&g_corrLock);
    InitializeCriticalSection(&g_actLock);
    g_rdEvt = CreateEventW(nullptr, TRUE, FALSE, nullptr);
    g_wrEvt = CreateEventW(nullptr, TRUE, FALSE, nullptr);
    g_connStop = CreateEventW(nullptr, TRUE, FALSE, nullptr);
    g_ackEvt = CreateEventW(nullptr, FALSE, FALSE, nullptr);
    g_drainStop = CreateEventW(nullptr, TRUE, FALSE, nullptr);   // set only by a cannot-forward end (main loop)

    // DRAIN ANY DEFERRED NOTIFICATION FIRST, ON ITS OWN THREAD (census P13; Opus audit of c29428dc, items A and J). This
    // process is the session-resident bridge, so it is the one place with a route when the one-shot path had none
    // (NOTIFYLOSTINSESSIONGAP): a message raised in the gap between a bridge stopping and a session existing is queued by
    // NotifyDeferWrite and sent here, by a `--notify-file` child per file, each waited on up to 30 s.
    // - STARTED HERE, before every start-time exit below (a stand-down, a refusal, a pid not published), so a bridge
    //   that does not arm still sends what is queued - c29428dc started it after the pid and lost those notices.
    // - ON A THREAD, so the pid below is not held behind the children (the P13 death: two slow ones passed 60 s).
    // - JOINED ON EVERY RETURN (DeferDrainJoin, a scope object), so this process does not end while a child it started is
    //   still sending: the next bridge's drain would find that file still queued and send it again. The wait is the
    //   drain's own (30 s per child), not a new one.
    struct DeferDrainJoin
    {
        HANDLE h = nullptr;
        ~DeferDrainJoin() { if (h) { WaitForSingleObject(h, INFINITE); CloseHandle(h); } }
    } drainJoin;
    drainJoin.h = CreateThread(nullptr, 0, DeferDrainThread, nullptr, 0, nullptr);
    if (!drainJoin.h)
    {
        BLog(L"NOTIFY defer-drain thread not started (%lu) - draining on the bridge's main thread", GetLastError());
        NotifyDeferDrain();
    }

    // NO HOLD, NO FORWARDING (owner 2026-11-28, quoted at the connection block: a bridge that cannot forward says so
    // and shuts down). Without the agent's hold section the agent maps every banner, so each toast this bridge
    // forwarded would show twice. It leaves before it publishes a pid: the agent's one ERROR is its 60 s
    // QGANOTIFNOTREADY (this tree's agent never launches it without the section: QGANOTIFNOTLAUNCHED).
    if (!g_hold)
    {
        BLogE(L"BRIDGE cannot forward: no toast-hold section from the agent (--hold missing or not opened, see HOLD above) "
              L"- every forwarded toast would show twice; not armed, exiting");
        return 0;
    }

    std::wstring stopf = StateDir() + L"\\stop";
    DeleteFileW(stopf.c_str());       // a stale stop request must not kill a fresh start
    // Same rule for the exit reason (qtb_shared.h): a reason left by an earlier instance must never
    // excuse THIS one's death. It is cleared here and written only at a deliberate departure.
    DeleteFileW((StateDir() + QTB_EXITREASON_FILE).c_str());
    std::wstring hbf = StateDir() + L"\\heartbeat";
    // (Markers exist only from versions before the agent-side hold - ADR-toasts 10; this version writes none.)
    // Crash leftovers from a previous instance are POSITIVE evidence of a suppression gap:
    // ShowBanner=0 stood through the supervision gap, so a toast from one of these AUMIDs that
    // fired in the gap showed no banner and was forwarded by nobody. Capture the AUMIDs before
    // the markers are discarded; the baseline below leaves those apps' center toasts UNSEEN so
    // the normal poll forwards them (a duplicate in dom0 for a pre-gap toast is the accepted
    // price - silent loss would break the fail-open invariant).
    std::vector<std::wstring> gapAumids;
    BannerRestoreAll(&gapAumids);

    EnsureConsent();
    // AN EXPLICIT DENY STOPS THIS BRIDGE BY ITS OWN READING (docs/ADR-toasts.md 12), whatever the access check would
    // answer: on 25H2 Windows granted access over a user or device Deny. It sends that setting's notice, records the
    // stand-down for the agent and leaves before any pid is published. A policy refusal is left to the check, which
    // the policy does govern, and the reader names a policy first.
    {
        std::wstring readout;
        const char* key = ListenerDenialReason(readout);
        if (strcmp(key, "listener-denied-device") == 0 || strcmp(key, "listener-denied-user") == 0)
        {
            BLog(L"FATAL access=deny %s -> %S - an explicit Deny, read before the access check: standing down, "
                 L"window path preserved, exiting", readout.c_str(), key);
            ReportErrorSelf(key);   // notifytexts.h: that reason's listener-denied-* row; "exit code 2" is this return
            const std::wstring wkey(key, key + strlen(key));
            WriteExitReason(wkey.c_str());
            return 2;
        }
    }
    UserNotificationListener listener{ nullptr };
    try {
        listener = UserNotificationListener::Current();
        auto st = listener.RequestAccessAsync().get();
        if (st != UserNotificationListenerAccessStatus::Allowed)
        {
            std::wstring readout;
            const char* key = ListenerDenialReason(readout);
            BLog(L"FATAL access=%d %s -> %S - window path preserved, exiting", (int)st, readout.c_str(), key);
            ReportErrorSelf(key);   // notifytexts.h: that reason's listener-denied-* row; "exit code 2" is this return
            // RECORDED LIKE THE DENY ABOVE (E3-F1): this exit is before any pid is published too, and without the record
            // the agent's 60 s check took it for a bridge that never published (QGANOTIFNOTREADY) and sent dom0 its own
            // "bridge stopped" beside the notice just sent, at every boot. The agent excuses any key of a row of ours.
            const std::wstring wkey(key, key + strlen(key));
            WriteExitReason(wkey.c_str());
            return 2;
        }
    } catch (...) {
        BLog(L"FATAL listener init threw");
        ReportErrorSelf("listener-init");         // notifytexts.h: "exit code 3" is this return
        WriteExitReason(L"listener-init");        // the row's key, as above: the agent excuses its 60 s report by it
        return 3;
    }

    // SLOT RELEASE (docs/ADR-toasts.md 13, the banner slot; owner 2026-12-03: «narrow down the case by releasing the
    // slot immediately after the banner was sent to dom0», «the slot is freed if it occupant went out the dom0 way,
    // and thats it»). A forwarded toast's
    // guest banner is never mapped, yet it holds the shell's banner slot: a toast fired behind it waits until that
    // hidden banner leaves - 95-132 s on Win11 runs, minutes on Win10 (findings/issues.md TOASTNOBANNERCLAIMSQUEUED).
    // Once dom0 has acknowledged the toast, its guest copy is removed. dom0 keeps the notification (the bridge sends
    // dom0 no close for a toast that leaves the listing) and its carried buttons run from the bridge's own action
    // table (ADR-toasts 11), never through the guest banner. Stored runs (Win11 n=8, History.Clear by app) showed the
    // queued banner 0-7 s after the first toast's removal.
    // EVERY dom0-routed toast, blind ones too (owner 2026-12-03: «we just dismiss everything dom0 routed early»): a
    // toast forwarded without its plan (the agent's claim, the allowlist shortcut) or without its body click
    // (default-not-carried) loses what dom0 did not get. Kept, it would later take the slot as a hidden banner anyway.
    // A WINDOW-path toast is not touched: «let it wait just like windows does» - it waits in the one slot as on Windows.
    auto releaseSlot = [&listener](uint32_t id) {
        // ms=: the call runs on the listing thread, inside the pass that sent the toast (passes 3.9-5.0 s with it, 0.7-8.2 s
        // without it, win11r 12-03 - whole-second stamps cannot say what it adds).
        const ULONGLONG t0 = GetTickCount64();
        try { listener.RemoveNotification(id); BLog(L"SLOT id=%u released: removed from the guest after the dom0 ack ms=%llu", id, GetTickCount64() - t0); }
        catch (winrt::hresult_error const& e) { BLogE(L"SLOT id=%u not released: RemoveNotification threw 0x%08lX", id, (unsigned long)e.code().value); }
        catch (...) { BLogE(L"SLOT id=%u not released: RemoveNotification threw", id); }
    };

    auto allow = ReadAllowlist();
    {
        std::wstring joined;
        for (auto const& a : allow) { if (!joined.empty()) joined += L";"; joined += a; }
        BLog(L"BRIDGE armed allow=[%s]", joined.c_str());
    }

    // ADR-toasts 11: the one Start-menu scan of this run starts now, at the lowest priority, so a sender's first toast
    // normally finds the AUMID -> activator map ready; a toast listed before it is done reads the registry only.
    ShortcutScanStart(L"bridge start");

    // P3-ETW push tier (MEASURE-ONLY, shadow-only): the bridge runs NO ETW code - this
    // spawns the IPC client that mirrors the --etw-proxy's pushed records into the ring,
    // then the off-thread shadow worker + WAL watcher that run the acquisition ladder.
    // Placed AFTER the FATAL-exit paths above (so the Stop calls below always pair) and
    // after bridge.log is warm (BLog's static path init has run single-threaded). Every
    // failure degrades the ladder toward the window floor; none of it can block this loop
    // or feed failStreak/FATAL.
    EtwTierStart();
    ShadowWorkerStart();

    // PUSH over POLL (owner directive): toast DETECTION is event-driven. NotificationChanged
    // fires on every center change, and the expensive GetNotificationsAsync listing runs only
    // when signaled; THE LISTING FLOOR below applies only while no push source is armed.
    HANDLE toastEvt = CreateEventW(nullptr, FALSE, TRUE, nullptr);   // auto-reset; starts
                                                                     // signaled so the first
                                                                     // pass lists (baseline/prime)
    bool pushArmed = false;
    winrt::event_token changedTok{};
    if (toastEvt)
    {
        try
        {
            changedTok = listener.NotificationChanged(
                [toastEvt](UserNotificationListener const&, auto const&)
                { SetEvent(toastEvt); });
            pushArmed = true;
            BLog(L"PUSH NotificationChanged armed - listing runs on its signal and the WAL watcher's");
        }
        catch (...)
        {
            // The proxy's records are the push source then; the 2 s floor applies only while the proxy is not live.
            BLog(L"PUSH NotificationChanged unavailable, the ETW proxy's signal drives the listing instead");
        }
    }
    // THE LISTING FLOOR (rest-zero S4c): only while the bridge has NO push source at all. With NotificationChanged armed,
    // or the ETW proxy live (the push source on 26100.1742, where the subscription throws), a listing runs on their
    // signals and never on a clock - the 30 s / 2 s floors were idle polls (owner rule: zero wakes at rest).
    const DWORD kFloorMs = 2000;
    ULONGLONG nextFloorList = 0;                       // 0: first pass always lists
    bool toastSignaled = true;
    // An ETW record can arrive before its toast is listable: a push-triggered listing that finds nothing new is retried at
    // most twice (+250 ms, +1 s), armed by the record and ended by a find - bounded, never at rest.
    int walRetries = 0;
    ULONGLONG walRetryAt = 0;
    bool lastAnyPush = false;   // the floor state last logged (LISTING lines)

    // baseline: everything already in the center predates us - never forwarded. If the FIRST read
    // throws we must NOT proceed with an empty set (that would forward the whole backlog to dom0);
    // `primed` gates forwarding until a poll has successfully seeded `seen`.
    // EXCEPTION: a toast from a suppression-gap AUMID (leftover marker above) may itself BE a gap
    // toast - already bannerless - so it is left out of the baseline and forwarded like a fresh one.
    auto inGap = [&](WinUserNotification const& un) -> bool {
        if (gapAumids.empty()) return false;
        std::wstring aumid;
        try { aumid = un.AppInfo().AppUserModelId().c_str(); } catch (...) {}
        if (aumid.empty()) return false;
        for (auto const& g : gapAumids) if (_wcsicmp(g.c_str(), aumid.c_str()) == 0) return true;
        return false;
    };
    std::unordered_set<uint32_t> seen;
    bool primed = false;
    try {
        for (auto const& un : listener.GetNotificationsAsync(NotificationKinds::Toast).get())
        {
            if (inGap(un)) { BLog(L"baseline: id=%u left unseen (suppression-gap AUMID)", un.Id()); continue; }
            seen.insert(un.Id());
        }
        primed = true;
    } catch (...) { BLog(L"baseline read failed - will prime on the first good poll, forwarding nothing until then"); }

    bool connected = false;                        // a connection is up
    // Per-toast-id count of forward attempts REJECTED BY A LIVE SERVER (reply tag 1/2: ForwardText
    // returns false without marking the connection dead). Such a rejection is deterministic - the
    // center record persists, so unbounded retry would resend at 0.5 Hz forever. Transient failures
    // (write error, ack timeout, disconnect) kill the connection and are NOT counted; that
    // fail-open retry path stays unlimited. At the cap the id is given up: marked seen + logged
    // (its guest Notification Center record remains the surviving copy).
    std::unordered_map<uint32_t, int> fwdFails;
    std::unordered_set<uint32_t> owned;   // listing thread only: ids whose record this thread has read as bridge and not yet forwarded (ADR-toasts 13)
    std::unordered_set<uint32_t> givenBack;   // listing thread only: allowlisted ids whose bridge-born record this thread turned window (once)
    std::unordered_set<uint32_t> writtenOff;  // listing thread only: ids the burst write-off turned window; `bridge` on one is the agent's claim
    const int kFwdFailCap = 5;
    int failStreak = 0;
    ULONGLONG nextReconnect = 0;
    bool reconnectHeld = false;   // "not re-established, going down" said once per end
    bool everConnected = false;   // a connection was up once: after its loss, one is made only on need
    bool needConn = false;        // the listing has a toast that must reach dom0 while there is no connection
    bool connFailed = false;      // the start attempt failed with no toast waiting: only a need starts the next (Opus audit F1)
    bool attemptForNeed = false;  // the attempt in flight was started by a toast that needs dom0 (needConn)
    int rc = 0;

    // ---- REST-ZERO S4c wake sources (docs/DESIGN-rest-zero-capture.md C) -----------------------------------------
    // This loop used to wake every 2 s for a heartbeat contract with the agent and re-read its stop file, the agent's
    // pid and the listener's consent on that tick. Each is an event now, and the loop sleeps without a timeout unless a
    // retry or a reconnect it armed is due:
    //   * the agent's death: the liveness mutex it owns is ABANDONED (--alive);
    //   * a stop request: a file-name change in the state dir (the stop file is created there);
    //   * consent revoked: a change under the listener's consent keys (HKCU and HKLM);
    //   * the console session: WM_WTSSESSION_CHANGE on a message-only window;
    //   * work from the reader / shadow threads (a dismissal, a dead connection, a verdict): g_mainWake;
    //   * a toast: NotificationChanged (toastEvt).
    // PUBLISHED ONCE: our pid for the agent ("<tick> <pid>", the format it parses - the tick lets it accept only a file
    // written after the launch it is answering), then the ready event so it takes it on that wake.
    {
        // A PID THAT COULD NOT BE PUBLISHED IS SAID HERE, because nothing else says it: this bridge then arms and
        // forwards as usual while the agent, reading no pid or an earlier run's, reports no bridge ready and holds no
        // toast window back. The agent removes a leftover file at its own start, so a refusal here is a new cause.
        bool published = false;
        DWORD pubErr = 0;
        HANDLE f = CreateFileW(hbf.c_str(), GENERIC_WRITE, FILE_SHARE_READ, nullptr,
                               CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
        if (f != INVALID_HANDLE_VALUE)
        {
            char t[48]; int n = sprintf_s(t, "%llu %lu\n", GetTickCount64(), GetCurrentProcessId());
            DWORD wr = 0;
            published = WriteFile(f, t, (DWORD)n, &wr, nullptr) && wr == (DWORD)n;
            if (!published) pubErr = GetLastError();
            CloseHandle(f);
        }
        else pubErr = GetLastError();
        // NOT PUBLISHED, NOT ARMED (owner 2026-11-28: a bridge that cannot forward shuts down). The agent, reading no
        // pid, never tells its hold the bridge is up, so it maps every banner - each toast forwarded from here would
        // show twice. It leaves instead; the agent's one ERROR is its 60 s QGANOTIFNOTREADY.
        if (!published)
        {
            BLogE(L"BRIDGE cannot forward: pid not published, %s not written (%lu) - the agent cannot hold its toasts, "
                  L"so a forwarded one would show twice; not armed, exiting", hbf.c_str(), pubErr);
            if (pushArmed) { try { listener.NotificationChanged(changedTok); } catch (...) {} }
            if (toastEvt) CloseHandle(toastEvt);
            ShadowWorkerStop();
            EtwTierStop();
            return 0;
        }
        InterlockedExchange(&g_pidPublished, 1);   // from here the agent watches this pid, and an end is its to report
        if (g_readyEvt) SetEvent(g_readyEvt);
        else BLog(L"BRIDGE no --ready from the agent (mixed install?) - it will find our pid only on its own wakes");
    }
    HoldStart();   // the toast-hold records are live from here (ADR-toasts 10)
    // Without --alive (an older agent: a mixed install?) the agent's death falls back to the 30 s pid probe.
    if (!g_agentAlive)
        BLog(L"BRIDGE no --alive from the agent, its death is seen only by a 30 s poll");
    g_mainWake = CreateEventW(nullptr, FALSE, FALSE, nullptr);
    HANDLE stopChg = FindFirstChangeNotificationW(StateDir().c_str(), FALSE, FILE_NOTIFY_CHANGE_FILE_NAME);
    if (stopChg == INVALID_HANDLE_VALUE) { stopChg = nullptr; BLog(L"BRIDGE stop-dir watch failed %lu - the stop file is seen on the next wake only", GetLastError()); }
    g_stopWatch = stopChg;   // the connect, handshake and send waits of this thread end on a stop too (WaitOrDepart)
    HANDLE consentEvt = CreateEventW(nullptr, FALSE, FALSE, nullptr);
    HKEY consentKeys[2] = { nullptr, nullptr };
    static const wchar_t* kConsentPath =
        L"Software\\Microsoft\\Windows\\CurrentVersion\\CapabilityAccessManager\\ConsentStore\\userNotificationListener";
    RegOpenKeyExW(HKEY_CURRENT_USER, kConsentPath, 0, KEY_NOTIFY, &consentKeys[0]);
    RegOpenKeyExW(HKEY_LOCAL_MACHINE, kConsentPath, 0, KEY_NOTIFY, &consentKeys[1]);
    auto armConsent = [&]() {
        for (HKEY k : consentKeys)
            if (k && consentEvt)
                RegNotifyChangeKeyValue(k, TRUE, REG_NOTIFY_CHANGE_LAST_SET | REG_NOTIFY_THREAD_AGNOSTIC, consentEvt, TRUE);
    };
    armConsent();
    // Neither consent key opened: a revocation is noticed only when a listing fails, not the moment it happens.
    if (!consentKeys[0] && !consentKeys[1]) BLog(L"BRIDGE consent keys not watchable, revoked access is noticed when a listing fails");
    HWND msgWnd = nullptr;
    {
        WNDCLASSEXW wc{}; wc.cbSize = sizeof(wc); wc.lpfnWndProc = DefWindowProcW;
        wc.hInstance = GetModuleHandleW(nullptr); wc.lpszClassName = L"QubesToastBridgeMsg";
        RegisterClassExW(&wc);
        msgWnd = CreateWindowExW(0, L"QubesToastBridgeMsg", L"", 0, 0, 0, 0, 0, HWND_MESSAGE, nullptr,
                                 GetModuleHandleW(nullptr), nullptr);
        // EVERY SESSION, not this one only (census P7): a console that leaves this session and attaches to another sends
        // that other session's connect, which NOTIFY_FOR_THIS_SESSION does not deliver here.
        if (msgWnd && !WTSRegisterSessionNotification(msgWnd, NOTIFY_FOR_ALL_SESSIONS))
        {
            BLog(L"BRIDGE session notification for every session refused (%lu) - this session's only: a console attached "
                 L"elsewhere is seen on the next wake", GetLastError());
            if (!WTSRegisterSessionNotification(msgWnd, NOTIFY_FOR_THIS_SESSION))
                BLog(L"BRIDGE session notification unavailable (%lu) - a console change is seen on the next wake only", GetLastError());
        }
        else if (!msgWnd)
            BLog(L"BRIDGE session notification unavailable (%lu) - a console change is seen on the next wake only", GetLastError());
    }
    bool consentChanged = true;   // checked once at entry, then on every change of its keys
    bool retryPending = false;    // the last listing left a toast UNSEEN for a retry (verdict pending / forward failed)
    // A toast listed while its verdict was pending, as its listing read it: the verdict's wake routes and sends it from
    // here (no fetch, no per-toast reads). Erased when routed; a listing drops the ids that left the center.
    struct ListedToast { uint32_t id; std::wstring aumid, app, title, body; bool listed, windowOnly; };
    std::unordered_map<uint32_t, ListedToast> awaited;
    bool verdictWoke = false;
    // Answered: the classifier's verdict is stored, or - not allowlisted - its record left pending (the agent's claim).
    // An allowlisted record is BORN bridge, so its record says nothing: taken on every verdict pass, it would count a
    // pass each time and, at kVerdictMaxPasses, go to dom0 without a plan (ToastActListingDecide's ForwardBlind).
    auto AwaitAnswered = [](ListedToast const& t) {
        return VerdictKnown(t.id) || (!t.listed && g_hold && HoldPeek(t.id) != TH_VERDICT_PENDING);
    };
    ULONGLONG lastListTick = 0;

    for (;;)
    {
        // DIAGNOSTIC guard (2026-09-05) around the WHOLE iteration - AgentGone/heartbeat/
        // conn-maintenance/consent included, not just the inner poll try: a C++ throw outside
        // that inner try had no handler and killed the process silently. Log DISTINCTLY and
        // keep running (fail-open); an SEH fault still falls to BridgeCrashFilter instead
        // (/EHsc: catch(...) sees C++ throws only). Body deliberately NOT re-indented.
        try
        {
        ULONGLONG now = GetTickCount64();
        // ALL THREE OF THESE ARE DEPARTURES WE ASKED FOR, and each records WHY before it leaves
        // (qtb_shared.h): they keep exit 0 so Task Scheduler does not relaunch them, and the agent
        // reads the reason instead of calling the exit "a clean exit nobody asked for".
        if (g_agentAlive)
        {
            const DWORD aw = WaitForSingleObject(g_agentAlive, 0);
            if (aw == WAIT_ABANDONED || aw == WAIT_OBJECT_0) { BLog(L"agent gone (its liveness mutex was released)"); WriteExitReason(QTB_REASON_AGENT_GONE); break; }
        }
        else if (AgentGone()) { BLog(L"agent gone"); WriteExitReason(QTB_REASON_AGENT_GONE); break; }
        // 0xFFFFFFFF IS NOT A CHANGE (census P7): Windows answers it while the console is being attached or detached,
        // and it names no other session. The attach that ends it is a WM_WTSSESSION_CHANGE this window is registered for
        // in every session, so a real change is read on that wake. A real change keeps the owner's decided exit
        // (2026-10-08, quoted in the agent's main.c: "now we make sure session stays" - and loud).
        {
            const DWORD console = WTSGetActiveConsoleSessionId();
            if (console != 0xFFFFFFFF && console != g_mySession) { BLog(L"session changed (%lu -> %lu)", g_mySession, console); WriteExitReason(QTB_REASON_SESSION_CHANGED); break; }
        }
        if (GetFileAttributesW(stopf.c_str()) != INVALID_FILE_ATTRIBUTES) { BLog(L"stop requested"); WriteExitReason(QTB_REASON_STOP_REQUESTED); break; }

        // connection maintenance. Down => toasts stay on the window path (fail-open: the listing below
        // publishes `window` for every toast it cannot forward) and the connection is re-established with
        // a bounded backoff.
        //
        // NO DOUBLE NOTIFICATIONS (owner, 2026-09-13; P1 2026-10-04) and NOTHING IS LOST are both the
        // AGENT's to deliver now (docs/ADR-toasts.md 10): it maps a toast's banner only after this bridge's
        // record for that toast says `window`, never when it says `bridge`, and after 3 s regardless. This
        // loop's part is to publish each toast's record at its first listing and to keep the verdict honest:
        // `bridge` only for a toast that is being forwarded over a proven-up connection, `window` the moment
        // it cannot be (dom0 unreachable, server rejection cap, no verdict in time). The per-AUMID
        // ShowBanner=0 write that used to live here is retired - it doubled the first toast of every
        // classifier-routed app and hid later interactive ones.
        // THE ATTEMPT IN FLIGHT ENDED (ConnectThread set g_mainWake). Read here, before the block below, on this thread.
        if (InterlockedExchange(&g_needConnX, 0)) needConn = true;   // a verdict thread's need (Opus audit F3)
        if (g_connThread && WaitForSingleObject(g_connThread, 0) == WAIT_OBJECT_0)
        {
            CloseHandle(g_connThread); g_connThread = nullptr;
            if (InterlockedExchange(&g_connOk, 0) && !g_connDead)
            {
                connected = true; everConnected = true; toastSignaled = true; needConn = false;
                connFailed = false;   // a failure before this connection is not "the attempt before" one after its loss
                BLog(L"connection up - %u allowlisted app(s)", (UINT)allow.size());
            }
            else
            {
                // A departure that cut the connect short is the loop top's to take on the next pass, so it is not called
                // a fault here.
                const bool departing = (g_agentAlive && WaitForSingleObject(g_agentAlive, 0) != WAIT_TIMEOUT) ||
                                       GetFileAttributesW(stopf.c_str()) != INVALID_FILE_ATTRIBUTES ||
                                       (g_hold && TI_LOAD32(&g_hold->GoingDown) != 0);
                // A TOAST WAITING FOR DOM0: the attempt was started for one (needConn), or a record reads `bridge` (this
                // bridge's claim or the agent's: only dom0 can show it). With none - the start attempt, made before any
                // toast asked - a failed attempt is not "cannot forward" (Opus audit F1; measured over the 1530 bridge.log
                // copies on this qube, copies overlapping: 23 of 4671 runs failed their first connect and 11 of those
                // connected on the old retry): the next need's attempt decides, and no clock re-tries it.
                const unsigned waiting = HoldBridgeRecords(false) + (unsigned)owned.size();
                // A need raised while this attempt ran is a toast that needed it too (N3): not "no toast waits".
                if (!departing && (attemptForNeed || needConn || waiting))
                {
                    BLogE(L"BRIDGE cannot forward: the dom0 connection could not be %s (bridge.log above names the step; %s) "
                          L"- shutting down, guest toasts take the window path", everConnected ? L"re-made" : L"made",
                          waiting ? L"a toast was waiting for dom0" : L"a toast needed dom0 before or while it was tried");
                    // F2: every record held for dom0 is the agent's to show from here, and it learns it now, not at exit.
                    HoldBridgeRecords(true);
                    WriteExitReason(QTB_REASON_CANNOT_FORWARD);
                    if (g_drainStop) SetEvent(g_drainStop);   // the exit is the agent's bridge-down signal: not held by the drain
                    break;
                }
                if (!departing)
                {
                    connFailed = true;
                    BLogW(L"BRIDGE the dom0 connection could not be %s (bridge.log above names the step) and no toast waits "
                          L"for it - toasts take the window path; the next toast that needs dom0 decides",
                          everConnected ? L"re-made" : L"made");
                }
            }
        }
        if (g_connDead && !g_connThread)
        {
            // Reap the reader/pipe of a connection that died mid-flight - only when one is there: ConnDown ends in
            // MarkConnDead, which wakes this loop, so a reap of nothing on every pass was a listing busy loop for as long
            // as no attempt is wanted (Opus audit of 6b680299, N1: 32 "LIST trig=wake" in one second, measured).
            if (g_reader || g_pipe != INVALID_HANDLE_VALUE) ConnDown();
            // A BRIDGE THAT CANNOT FORWARD SHUTS DOWN. Owner 2026-11-28: «if bridge cannot forward, it shold emit an error
            // and shut down, then we go for normal guest toasts indeed.» The connection used to be re-made on a backoff
            // (5 s .. 5 min, forever) while toasts took the window path. Now:
            //   - it is made at the bridge's first pass (forwarding is what it starts for), and after a loss or a failed
            //     attempt only once a toast must be forwarded (needConn, set by the listing below and by the verdict
            //     thread). One attempt per need, on that event - no backoff, no clock;
            //   - it runs on ConnectThread, so the listing keeps publishing every toast's record meanwhile (routed window
            //     while g_connDead, as before);
            //   - an attempt that fails while a toast waits for dom0 (it was started for one, or a record reads `bridge`)
            //     is "cannot forward": ERROR above, the reason recorded (the agent's one ERROR, QGANOTIFCANNOTFORWARD), and the bridge leaves,
            //     so the agent's hold shows every toast.
            // WHY NOT AT THE LOSS ITSELF: measured over 1530 bridge.log copies on this qube (scratchpad, win-iso/logvol,
            // qwt-accept, qwt-quick-upgrade), every one of ~1675 "connection down" lines was followed by a stop request
            // and none by "connection up": a loss is the session ending (qvm-shutdown, logoff), often before the agent's
            // GoingDown is set. An ERROR there would be one on that ordinary path. A toast that needs dom0 is what
            // tells a dead route from an ending session.
            // A session going down, in either display mode (the agent's GoingDown): no connect at all.
            const bool goingDown = g_hold && TI_LOAD32(&g_hold->GoingDown) != 0;
            if (connected)
            {
                connected = false;
                // The text is the one mgmt/harness/log-sweep-baseline.json carries; "until it is back" now means: until a
                // toast needs dom0 (above).
                BLog(L"connection down - toasts take the window path until it is back");
            }
            static const DWORD bo[] = { 5000, 15000, 60000, 300000 };
            const bool want = needConn || (!everConnected && !connFailed && (!allow.empty() || !owned.empty()));
            if (want && now >= nextReconnect && goingDown)
            {
                // No relay is started while the session is going down - in either display mode now (it was seamless mode
                // only, the ADR-supervision 2b latch). The header wakes nothing on a cancelled end, so the next look is the
                // first backoff step.
                nextReconnect = GetTickCount64() + bo[0];
                if (!reconnectHeld)
                {
                    reconnectHeld = true;
                    BLog(L"connection not re-established: the session is going down");
                }
            }
            else if (want && now >= nextReconnect)
            {
                reconnectHeld = false;
                attemptForNeed = needConn;
                needConn = false;
                // The answer is read at the top of a later pass (ConnectThread sets g_mainWake). A fresh connection then
                // triggers an immediate listing pass: toasts left deliberately unseen while disconnected forward NOW.
                // Banners are held per toast by the agent (ADR-toasts 10): no ShowBanner writes from here.
                InterlockedExchange(&g_connOk, 0);
                g_connThread = CreateThread(nullptr, 0, ConnectThread, nullptr, 0, nullptr);
                if (!g_connThread)
                {
                    // No thread, no attempt: said, and taken like a failed one with nothing waiting - the next need decides.
                    BLogW(L"BRIDGE connect thread not started (%lu) - no attempt; the next toast that needs dom0 decides", GetLastError());
                    connFailed = true;
                }
            }
        }

        // consent can be revoked from Settings at any time; the APIs then return empty
        // SILENTLY - check the status whenever its consent keys change (it used to be polled every
        // 60 s) and fail open loudly instead of forwarding vacuum.
        if (consentChanged)
        {
            consentChanged = false;
            armConsent();   // one-shot notifications: re-arm before reading, so no change between is lost
            try {
                if (listener.GetAccessStatus() != UserNotificationListenerAccessStatus::Allowed)
                {
                    // AN EXPLICIT DENY WHILE IT RUNS IS THE STAND-DOWN THE START TAKES (docs/ADR-toasts.md 12; census P5):
                    // that setting's notice ("exit code 2 (... access off)", notifytexts.h), the reason recorded, exit 2.
                    // The agent reads a recorded listener-denied-* reason at exit 2 from the bridge it adopted, so this
                    // is not reported as a death. A policy refusal or a reading that names neither records nothing and
                    // keeps the FATAL: a death, as before.
                    std::wstring readout;
                    const char* key = ListenerDenialReason(readout);
                    if (strcmp(key, "listener-denied-device") == 0 || strcmp(key, "listener-denied-user") == 0)
                    {
                        BLog(L"consent revoked: an explicit Deny %s -> %S - standing down, restoring banners, exiting",
                             readout.c_str(), key);
                        ReportErrorSelf(key);   // notifytexts.h: that reason's listener-denied-* row, as at the start
                        const std::wstring wkey(key, key + strlen(key));
                        WriteExitReason(wkey.c_str());
                        rc = 2; break;
                    }
                    BLogE(L"FATAL consent revoked %s -> %S - cannot forward, restoring banners, exiting (the agent reports "
                          L"this exit)", readout.c_str(), key); rc = 2; break;
                }
            } catch (...) {}
        }

        // toast listing: push-gated (NotificationChanged and/or the WAL watcher); the floor only without either.
        // Body deliberately NOT re-indented (diff minimalism, the file's guard precedent).
        // A live push source: NotificationChanged, or the ETW proxy's pipe (the one that works on 26100.1742). The WAL
        // watcher is neither a push source nor a trigger (measured: it does not fire for toast arrivals on that build, and
        // a listing it triggered re-triggered itself).
        const bool anyPush = pushArmed || (g_etw.state == ETW_STATE_LIVE);
        if (anyPush != lastAnyPush)
        {
            BLog(anyPush ? L"LISTING push-driven (%s) - no floor" : L"LISTING NO PUSH SOURCE (%s) - listing every 2 s until one is back",
                 pushArmed ? L"NotificationChanged" : L"ETW proxy pipe");
            lastAnyPush = anyPush;
        }
        bool pushHit = (InterlockedExchange(&g_etwHit, 0) != 0);   // an id-less record on a platform that sends no ids
        {
            std::vector<uint32_t> ids;
            AcquireSRWLockExclusive(&g_etwIdLock);
            ids.swap(g_etwIds);
            ReleaseSRWLockExclusive(&g_etwIdLock);
            for (uint32_t id : ids)
                if (!seen.count(id)) { pushHit = true; break; }   // a notification this bridge has not listed yet
        }
        if (pushHit) { walRetries = 0; walRetryAt = 0; toastSignaled = true; }
        const bool walRetryDue = (walRetryAt != 0 && now >= walRetryAt);
        const bool walTriggered = pushHit || walRetryDue;
        bool sawNew = false;
        // A VERDICT LANDED: the toasts kept in `awaited` that now have one are routed and sent from what their listing read
        // - no fetch, no per-toast reads - unless something else asked for a listing, which routes them too. A verdict for
        // a toast no listing has kept yet (it landed before the listing reached it) needs nothing: that listing routes it.
        bool fastVerdict = false;
        if (verdictWoke)
        {
            verdictWoke = false;
            bool any = false;
            for (auto const& kv : awaited)
                if (AwaitAnswered(kv.second)) { any = true; break; }
            fastVerdict = any && primed && !toastSignaled && !walRetryDue;
        }
        bool doList = !anyPush || toastSignaled || walRetryDue || fastVerdict;
        // What asked for this listing (rest-zero M1: in the ~90 s after a toast burst a system thread in this process woke
        // ~80/s; the LIST lines say how many listings ran then and why). One line per listing - none at rest.
        const wchar_t* listTrig = fastVerdict ? L"verdict" : pushHit ? L"etw" : walRetryDue ? L"retry" : toastSignaled ? L"wake" : L"floor";
        UINT listN = 0;
        const ULONGLONG listT0 = GetTickCount64();
        ULONGLONG listFetchAt = 0, listItemsAt = 0;   // LISTCOST: the pass in parts - fetch, per-toast work, send
        if (doList)
        {
        // A verdict pass routes only the kept toasts that have an answer: the listing's schedule - the floor, the 2 s
        // retry every other unseen toast rests on, the WAL retry - stays the last listing's.
        if (!fastVerdict)
        {
            nextFloorList = now + kFloorMs;
            toastSignaled = false;
            retryPending = false;
            lastListTick = now;
            walRetryAt = 0;
        }
        try
        {
            bool departed = false;
            winrt::Windows::Foundation::Collections::IVectorView<WinUserNotification> list{ nullptr };   // null on a verdict pass
            if (!fastVerdict)
            {
                list = ListToastsOrDepart(listener, &departed);
                if (departed) continue;   // the loop top reads the stop file or the agent's mutex and leaves
                listN = list.Size();
                failStreak = 0;   // a good listing ends a streak; a verdict pass lists nothing
            }
            listFetchAt = GetTickCount64();
            // First good poll after a failed baseline: seed `seen` with the whole current center
            // and forward NOTHING this pass (the backlog predates us). This is the legacy `primed`
            // guard, mirrored, so a failed baseline can never replay the backlog to dom0.
            // Suppression-gap AUMIDs are excepted, exactly as in the startup baseline.
            if (!primed)
            {
                for (auto const& un : list)
                {
                    if (inGap(un)) { BLog(L"prime: id=%u left unseen (suppression-gap AUMID)", un.Id()); continue; }
                    seen.insert(un.Id());
                }
                primed = true;
                BLog(L"primed on a good poll (%u pre-existing) - forwarding starts now", (UINT)seen.size());
            }
            else
            {
                struct NewToast
                {
                    uint32_t id; std::wstring aumid, app, title, body;
                    ToastActPlan plan;        // the classifier's action plan (ADR-toasts 11); !ok or empty = no actions
                    std::wstring clsid;       // the sender's toast activator, when any action is a COM activation
                    int row = 0;              // the classifier's row (0 = no verdict: an allowlisted toast forwarded blind)
                    bool allowlisted = false;
                    bool claimed = false;     // the agent's claim: always its own dom0 row, never coalesced (owner 2026-12-06, C)
                    ULONGLONG verdictTick = 0;   // VerdictEntry::putTick, for FWDWAIT (0 = forwarded blind)
                };
                std::vector<NewToast> fresh;
                // NON-SEAMLESS MODE (ADR-toasts 10): the agent says whether the hold exists right now. While it does
                // not, every toast listed here takes the window path - the guest draws its banner inside the desktop
                // window, which is the one copy the user gets, and forwarding it would double it. Seamless, toasts
                // are routed: the agent holds each banner for its verdict. Logged once per change, not per toast; the
                // line names the mode and the path, the why stays here.
                const bool seamless = HoldSeamless();
                {
                    static bool lastSeamless = true;
                    if (seamless != lastSeamless)
                    {
                        lastSeamless = seamless;
                        BLog(seamless ? L"MODE seamless - toasts are routed"
                                      : L"MODE non-seamless - every toast takes the window path");
                    }
                }
                // TWO STAGES: reading a listed toast (once per listing), then routing it. A verdict pass skips the first: it
                // routes the kept toasts whose answer landed, from what their listing read.
                std::vector<ListedToast> cands;
                if (fastVerdict)
                {
                    std::vector<uint32_t> gone;
                    for (auto const& kv : awaited)
                        if (!seen.count(kv.first) && AwaitAnswered(kv.second))
                        {
                            // Only while the guest still holds it: a toast its app withdrew after the listing is not sent (the
                            // re-listing this pass replaces would not have found it).
                            bool held = false;
                            try { held = listener.GetNotification(kv.first) != nullptr; } catch (...) {}
                            if (held) cands.push_back(kv.second);
                            else { gone.push_back(kv.first); BLog(L"await id=%u: no longer in the guest's center when its verdict landed - not sent", kv.first); }
                        }
                    for (uint32_t id : gone) awaited.erase(id);
                }
                else for (auto const& un : list)
                {
                    uint32_t id = un.Id();
                    if (seen.count(id)) continue;
                    sawNew = true;
                    std::wstring aumid, app;
                    try { aumid = un.AppInfo().AppUserModelId().c_str(); } catch (...) {}
                    try { app = un.AppInfo().DisplayInfo().DisplayName().c_str(); } catch (...) {}
                    // The title goes into every skip line too (owner, 2026-10-02: ties the UAC A/B cell's skip line to its
                    // test toast by content, not by count), and into the forward below.
                    const std::wstring tb = FirstTexts(un);
                    const size_t sep = tb.find(L'\x1f');
                    const std::wstring title = tb.substr(0, sep);
                    // P3a shadow probe: capture + ENQUEUE every new toast (skip and forward
                    // branches alike) BEFORE the unchanged A0 routing below. MEASURE-ONLY
                    // and now FIXED-COST on this thread: the acquisition ladder (ETW ring,
                    // then WpnCorrelate's WAL-paced retry) runs on the shadow worker, and
                    // the CLASSIFY line lands asynchronously. Dedupes internally so a
                    // retried allowlisted toast logs exactly once.
                    const bool windowOnly = WindowOnly(aumid);
                    bool listed = false;
                    for (auto const& a : allow) if (_wcsicmp(a.c_str(), aumid.c_str()) == 0) { listed = true; break; }
                    // THE TOAST-HOLD RECORD (docs/ADR-toasts.md 10): published ONCE per notification id, at its first
                    // listing, with whatever this pass already settles - window-only app: window; allowlisted:
                    // bridge; otherwise pending, decided by the classifier (VerdictStorePut) or by the passes below.
                    // BEFORE the classifier is asked, so its verdict always finds the record. The agent is holding
                    // this toast's banner on it.
                    // `bridge` only for a toast that WILL be forwarded now: an allowlisted toast listed while dom0 is
                    // unreachable is published window - the agent maps its banner and the bridge never forwards it (the
                    // record decides, ADR-toasts 13). A republish keeps an id this thread owns bridge.
                    HoldPublish(un, id, aumid, app,
                                owned.count(id) ? TH_VERDICT_BRIDGE : (windowOnly || !seamless) ? TH_VERDICT_WINDOW
                                    : listed ? (g_connDead ? TH_VERDICT_WINDOW : TH_VERDICT_BRIDGE) : TH_VERDICT_PENDING,
                                (listed ? TH_REC_FLAG_ALLOWLISTED : 0u) | (windowOnly ? TH_REC_FLAG_WINDOWONLY : 0u) |
                                (app.empty() ? TH_REC_FLAG_NO_SENDER : 0u));
                    // An allowlisted toast published window only because there is no connection (none yet, one lost, or an
                    // attempt still in flight): the bridge needs one now (the connection block starts an attempt on the next
                    // pass). This toast is shown in the guest either way.
                    if (listed && g_connDead && !windowOnly && seamless && !owned.count(id)) needConn = true;
                    ShadowClassify(un, id, aumid);
                    // A window-only app: its click is its action, so the banner stays in the guest and nothing is forwarded. While
                    // the agent watches, its record waits below like any window record: a banner marks it shown, or the agent's
                    // no-banner scan claims it for dom0 (ADR-toasts 13: never dropped).
                    if (windowOnly && !HoldAgentWatches())
                    {
                        seen.insert(id); VerdictForget(id);
                        BLog(L"skip id=%u aumid=%s title='%s' (window path; window-only app)", id, aumid.c_str(), title.c_str());
                        continue;
                    }
                    if (!seamless)
                    {
                        seen.insert(id); VerdictForget(id); owned.erase(id); givenBack.erase(id); writtenOff.erase(id);
                        // A toast listed earlier in seamless mode (record pending/bridge, left unseen for a retry)
                        // is settled here too, or its stale record would pre-empt banners once seamless returns.
                        HoldVerdict(id, TH_VERDICT_WINDOW, false);
                        BLog(L"skip id=%u aumid=%s title='%s' (window path; non-seamless mode)", id, aumid.c_str(), title.c_str());
                        continue;
                    }
                    cands.push_back({ id, aumid, app, title, (sep == std::wstring::npos) ? std::wstring() : tb.substr(sep + 1), listed, windowOnly });
                }
                for (auto const& c : cands)
                {
                    const uint32_t id = c.id;
                    const std::wstring& aumid = c.aumid;
                    const std::wstring& app = c.app;
                    const std::wstring& title = c.title;
                    const bool listed = c.listed, windowOnly = c.windowOnly;
                    const bool wasAwaited = awaited.erase(id) != 0;   // put back below while its verdict is still pending
                    VerdictEntry ve;          // the classifier's verdict + action plan, when it has one (else window, no actions)
                    bool blind = false;       // an allowlisted toast forwarded without a verdict (the shortcut's contract, loud)
                    bool claimedByAgent = false;
                    {
                        // THE ROUTE (toastactions.h ToastActListingDecide), allowlisted or not. An allowlisted toast is NO LONGER
                        // forwarded blind by the shortcut when the classifier has answered (guest finding 2026-10-07: a row-4
                        // toast from an allowlisted sender reached dom0 WITHOUT its buttons while the hold suppressed its banner
                        // - the choice lost, which decision 4 forbids): with its verdict it follows its plan like any toast -
                        // bridge with the plan's actions, window when the plan refuses. While the verdict is pending it waits
                        // within the listing's passes; after them, allowlisted -> forwarded without a plan (the shortcut's
                        // contract, for a classifier that cannot answer; logged loudly), otherwise -> window (ADR 2 rule 3).
                        // Every rung fails OPEN to the window path.
                        int passes = 0;
                        const bool known = VerdictLookup(id, &ve, &passes);
                        ToastActListingRoute lr = ToastActListingDecide(listed, known, ve.route == ToastRouteBridge, ve.plan, passes, kVerdictMaxPasses);
                        // NO PASS COUNTING while the agent watches (ADR-toasts 13, owner 2026-11-24 «fuck fallbacks»): a toast the
                        // classifier has not answered is never given up as window after kVerdictMaxPasses - that rung fired before
                        // the agent's banner end and, with no banner, showed the toast nowhere. The record stays pending until a
                        // claim: the classifier's, or the agent's at its banner's end or by its no-banner scan.
                        const bool agentWatches = HoldAgentWatches();
                        if (agentWatches && !listed && !known && lr == ToastActListingRoute::Window) lr = ToastActListingRoute::AwaitVerdict;
                        // THE RECORD DECIDES (ADR-toasts 13, "Claim, no timer"): a toast is forwarded only when its record reads
                        // `bridge` - this thread's compare-exchange from pending, the classifier's (VerdictStorePut), the allowlist
                        // at publish, or the AGENT's claim - and never when it reads `window`: the agent mapped, or will map, that
                        // banner. No tick is compared here.
                        LONG held;
                        if (!g_hold)                                   // no section (older agent): routed as before
                            held = lr == ToastActListingRoute::Window ? TH_VERDICT_WINDOW
                                 : lr == ToastActListingRoute::AwaitVerdict ? TH_VERDICT_PENDING : TH_VERDICT_BRIDGE;
                        else if (owned.count(id))                      // read as bridge on an earlier pass (failed forward, dom0 unreachable)
                            held = TH_VERDICT_BRIDGE;
                        else if (windowOnly || writtenOff.count(id) || lr == ToastActListingRoute::AwaitVerdict)
                            held = HoldPeek(id);                       // window-only or written off: window, turned bridge only by the agent
                        else if (listed && lr == ToastActListingRoute::Window)
                        {   // an allowlisted record was born bridge and the classifier refused it: the bridge gives its own record
                            // back ONCE - written again, it would undo the agent's later no-banner claim every pass
                            if (givenBack.insert(id).second) HoldVerdict(id, TH_VERDICT_WINDOW, false);
                            held = HoldPeek(id);
                        }
                        else
                        {
                            // Routed to dom0 but for the connection: the toast takes the window path, and the bridge needs a
                            // connection now (Opus audit F3) - or a bridge that lost its own stays up silent.
                            if (lr != ToastActListingRoute::Window && g_connDead) needConn = true;
                            held = HoldVerdictSeq(id, (lr == ToastActListingRoute::Window || g_connDead) ? TH_VERDICT_WINDOW : TH_VERDICT_BRIDGE, true, nullptr);
                        }
                        // Bridge with no plan this thread could carry: the agent's claim (a window-only app's record, one the
                        // classifier or the bridge made window, or a pending one).
                        const bool agentClaimed = g_hold && held == TH_VERDICT_BRIDGE &&
                            (windowOnly || writtenOff.count(id) ||
                             (listed ? lr == ToastActListingRoute::Window : lr != ToastActListingRoute::ForwardWithPlan));
                        if (held == TH_VERDICT_PENDING || (held == TH_VERDICT_BRIDGE && listed && lr == ToastActListingRoute::AwaitVerdict && !agentClaimed))
                        {
                            // No verdict yet. Leave it UNSEEN so the next pass reconsiders it; this is the same retry that
                            // already stops a failed forward from dropping a toast. Nothing blocks and nothing is lost.
                            // KEPT: its verdict's wake sends it from here. Said once, at the listing that first kept it.
                            awaited[id] = c;
                            if (wasAwaited) { retryPending = true; continue; }
                            if (agentWatches && !listed)
                                BLog(L"await id=%u aumid=%s (verdict pending: the classifier's answer or the agent's claim decides it)", id, aumid.c_str());
                            else
                                BLog(L"await id=%u aumid=%s (%sverdict pending, pass %d/%d)", id, aumid.c_str(), listed ? L"allowlisted; " : L"", passes, kVerdictMaxPasses);
                            retryPending = true;   // re-listed when the verdict lands (g_mainWake) or on the retry deadline
                            continue;
                        }
                        if (held == TH_VERDICT_WINDOW && agentWatches)
                        {
                            // A WINDOW record is done only when a banner showed it - the agent's shown mark. Until then the agent may
                            // still claim it for dom0 (its no-banner scan), so it stays UNSEEN. Past the record's TTL nobody will act
                            // on it any more (the scan stops there too): said as an error, and settled.
                            // The agent's new mark sets the claim event, so the listing that settles it runs then: under ETW push the
                            // retry below wakes this loop and does not list.
                            LONG seq = 0;
                            ULONGLONG arrival = 0;
                            HoldPeek(id, &seq, &arrival);
                            if (seq != 0 && HoldAgentState(seq) != TH_AGENT_SHOWN)
                            {
                                if (GetTickCount64() - arrival < TH_RECORD_TTL_MS)
                                {
                                    BLog(L"await id=%u aumid=%s (window: no banner has shown it yet - a banner marks it shown, or the agent claims it for dom0)", id, aumid.c_str());
                                    retryPending = true;
                                    continue;
                                }
                                BLogE(L"CLAIM id=%u aumid=%s title='%s': window record, no banner showed it and the agent did not claim it within %u ms - shown NOWHERE",
                                      id, aumid.c_str(), title.c_str(), (unsigned)TH_RECORD_TTL_MS);
                            }
                        }
                        if (held != TH_VERDICT_BRIDGE)
                        {
                            seen.insert(id); VerdictForget(id); owned.erase(id); givenBack.erase(id); writtenOff.erase(id);
                            if (held == TH_VERDICT_NONE)
                                BLogE(L"CLAIM id=%u aumid=%s title='%s': its record left the ring before it was claimed - NOT forwarded", id, aumid.c_str(), title.c_str());
                            else if (windowOnly)
                                BLog(L"skip id=%u aumid=%s title='%s' (window path; window-only app%s)", id, aumid.c_str(), title.c_str(), agentWatches ? L", its banner shown" : L"");
                            else if (lr != ToastActListingRoute::Window)
                                BLog(L"skip id=%u aumid=%s title='%s' (window path; claim lost: the record read %s first)", id, aumid.c_str(), title.c_str(), HoldVerdictName(held));
                            else if (known)
                                BLog(L"skip id=%u aumid=%s title='%s' (window path; %s verdict%s%s)", id, aumid.c_str(), title.c_str(),
                                     listed ? L"allowlisted sender, but the classifier's" : L"classifier",
                                     ve.plan.ok ? L"" : L"; actions ", ve.plan.ok ? L"" : ToastActSlug(ve.plan).c_str());
                            else
                                BLogE(L"skip id=%u aumid=%s title='%s' (window path; no verdict after %d passes)", id, aumid.c_str(), title.c_str(), kVerdictMaxPasses);
                            continue;
                        }
                        owned.insert(id);
                        if (agentClaimed)
                        {
                            // WITH ITS PLAN when the classifier had already routed it to dom0 (owner 2026-12-06, option C): a toast
                            // with actions written off in a burst kept its verdict, so its click and buttons ride with the claim.
                            // Any other claim - a window-only app's included - is forwarded without a plan, as before.
                            claimedByAgent = true;
                            const bool withPlan = writtenOff.count(id) && !windowOnly && known && ve.route == ToastRouteBridge && ve.plan.ok;
                            blind = !withPlan;
                            BLogE(L"CLAIM id=%u aumid=%s title='%s': the AGENT claimed this record for dom0 (its banner ended undecided, or no banner showed it): "
                                  L"forwarded to dom0 %s%s", id, aumid.c_str(), title.c_str(),
                                  withPlan ? L"WITH its plan, actions=" : L"WITHOUT a plan",
                                  withPlan ? ToastActSlug(ve.plan).c_str() : known ? L"; the classifier's later answer is not applied" : L"");
                        }
                        else if (lr == ToastActListingRoute::ForwardBlind)
                        {
                            blind = true;
                            BLogE(L"ALLOWLIST id=%u aumid=%s title='%s' forwarded WITHOUT a verdict after %d passes (the classifier did not answer): "
                                 L"if this toast carries buttons they are LOST in dom0 - the allowlist is for informational senders only",
                                 id, aumid.c_str(), title.c_str(), kVerdictMaxPasses);
                        }
                        else
                            // The bridge route WITH a verdict: the classifier decided, the sender may also be allowlisted, and the
                            // plan's actions ride with the toast. Facts only on the line; who decided is the verdict= value.
                            BLog(L"route id=%u aumid=%s bridge verdict=%s actions=%s", id, aumid.c_str(), listed ? L"classifier+allowlisted" : L"classifier",
                                 ToastActSlug(ve.plan).c_str());
                    }
                    // DEFER marking seen until a forward succeeds, so a failed/absent forward is retried and never
                    // silently drops a toast (P.2 fail-open invariant). The plan goes with the toast - an allowlisted one's
                    // too (its default click only if the activator was already cached: the plan never waited for it).
                    NewToast nt;
                    nt.id = id; nt.aumid = aumid; nt.app = app; nt.title = title;
                    nt.body = c.body;
                    nt.allowlisted = listed;
                    nt.claimed = claimedByAgent;
                    nt.verdictTick = ve.putTick;   // 0 when VerdictLookup missed (blind): ve keeps its initialiser
                    if (!blind) { nt.row = ve.row; if (ve.route == ToastRouteBridge && ve.plan.ok) { nt.plan = ve.plan; nt.clsid = ve.clsid; } }
                    fresh.push_back(std::move(nt));
                }
                // prune failure counters for ids no longer pending (forwarded, given up, or gone
                // from the center) - keeps `fwdFails` no larger than `fresh` across polls
                if (!fwdFails.empty() && !fastVerdict)   // a verdict pass's `fresh` is not every pending toast
                {
                    std::unordered_set<uint32_t> pending;
                    for (auto const& e : fresh) pending.insert(e.id);
                    for (auto it = fwdFails.begin(); it != fwdFails.end(); )
                    { if (pending.count(it->first)) ++it; else it = fwdFails.erase(it); }
                }
                // A rejection from a LIVE server (false + connection still up) is deterministic:
                // count it, and at the cap stop resending that id (see fwdFails above).
                auto capFailed = [&](uint32_t id) {
                    if (g_connDead) return;   // transient path: unlimited fail-open retry
                    if (++fwdFails[id] >= kFwdFailCap)
                    {
                        seen.insert(id); fwdFails.erase(id); VerdictForget(id); owned.erase(id); givenBack.erase(id); writtenOff.erase(id);
                        // Nobody will ever forward it: the banner is the toast's only way to the user, so no agent claim
                        // takes the record back (marked before it turns window).
                        ThIpcMarkNoClaim(g_hold, id);
                        HoldVerdict(id, TH_VERDICT_WINDOW, false);
                        BLog(L"GIVE UP id=%u after %d server rejections - not resent (guest center record kept)",
                             id, kFwdFailCap);
                    }
                };
                // ONE TOAST, ONE dom0 ROW, with its plan's actions when it has any: every toast outside a burst, and inside one
                // every toast the agent claimed (owner 2026-12-06, option C: a claim is never coalesced).
                auto sendOne = [&](NewToast const& e) {
                    // WITH ITS ACTIONS (ADR-toasts 11) when the plan carries any: dom0 renders them if its daemon does
                    // (the guest cannot know - Jev 0.76; the stock Linux client advertises them unconditionally too).
                    const bool withActions = e.plan.ok && !e.plan.actions.empty();
                    const std::vector<std::string> actions = withActions ? ToastActFlatten(e.plan) : std::vector<std::string>();
                    // The click comes back as ActionInvoked{proxy id, key}: the table entry is put BEFORE the send, keyed by
                    // our sequence, and the reader fills the proxy's id in from the Id reply - which it processes before any
                    // Dismissed/ActionInvoked for this notification can exist - so no click can find the table empty.
                    // Bounded (ToastActTable); evictions are anomalies, logged.
                    const uint64_t seqNext = g_seq + 1;   // ForwardText's sequence for this frame (sends are sequential, this thread)
                    if (withActions)
                    {
                        ToastActEntry te;
                        te.seq = seqNext; te.guestId = e.id; te.dom0Id = 0; te.aumid = e.aumid; te.app = e.app; te.title = e.title;
                        te.clsid = e.clsid; te.plan = e.plan;
                        size_t evicted;
                        { CsGuard g(&g_actLock); evicted = g_actTable.Put(std::move(te), GetTickCount64()); }
                        if (evicted) BLog(L"ACTION table: %u entr%s evicted to make room (TTL, dismissal grace, or the %u bound)",
                                          (UINT)evicted, evicted == 1 ? L"y" : L"ies", (UINT)ToastActTable::kMax);
                    }
                    uint64_t seq = 0;
                    const ULONGLONG tSend = GetTickCount64();
                    bool ok = ForwardText(e.title, e.body.empty() ? e.app : e.body, e.id, NotifyKind::Info, actions, &seq);
                    const ULONGLONG tAck = GetTickCount64();
                    uint32_t dom0Id = 0;
                    if (ok) { seen.insert(e.id); fwdFails.erase(e.id); VerdictForget(e.id); owned.erase(e.id); givenBack.erase(e.id); writtenOff.erase(e.id); HoldVerdict(e.id, TH_VERDICT_FORWARDED, false); FwdWaitLog(e.id, e.verdictTick, tSend, tAck); releaseSlot(e.id); }
                    else { capFailed(e.id); retryPending = true; }
                    if (withActions)
                    {
                        if (!ok) { CsGuard g(&g_actLock); g_actTable.RemoveSeq(seqNext); }   // not acknowledged (or dom0 went away): nothing to click on
                        else
                        {
                            dom0Id = CorrDom0Id(seq);
                            if (seq != seqNext)   // cannot happen on this thread (sends are sequential): keyed wrong = unreachable, say so
                            {
                                CsGuard g(&g_actLock); g_actTable.RemoveSeq(seqNext);
                                BLog(L"ACTION id=%u: frame sequence %llu differs from the expected %llu (a bug of ours) - its actions are "
                                     L"unreachable (entry removed)", e.id, (ULONGLONG)seq, (ULONGLONG)seqNext);
                            }
                            else if (dom0Id == 0)
                                BLog(L"ACTION id=%u seq=%llu: no proxy id in the correlation table after the ack - its actions cannot be "
                                     L"matched when clicked (a dom0 click will log 'no forwarded toast')", e.id, (ULONGLONG)seq);
                        }
                    }
                    BLog(L"SENT id=%u app='%s' title='%s': %s%s actions=%s%s%s%s", e.id, e.app.c_str(), e.title.c_str(),
                         ok ? L"OK" : L"FAIL", ok ? L"" : L" (unseen, retried)",
                         withActions ? ToastActSlug(e.plan).c_str() : L"none",
                         (ok && withActions) ? L" dom0=" : L"", (ok && withActions) ? std::to_wstring(dom0Id).c_str() : L"",
                         e.allowlisted ? L" (allowlisted)" : L"");
                    // The assertion (guest finding 2026-10-07): a row-4 toast - real-choice buttons - must never go to dom0 as text.
                    // SENT with actions=none is a bug of ours: decision 4 forbids a half-way forward, and the guest banner is held
                    // by the hold, so the choice is lost in dom0.
                    if (ok && ToastActSentAnomaly(e.row, actions.size() / 2))
                        BLog(L"ANOMALY id=%u: a toast with choice buttons went to dom0 without them, the choice is lost", e.id);
                };
                listItemsAt = GetTickCount64();
                if (fresh.empty() || g_connDead)
                {
                    if (!fresh.empty())
                    {
                        // Every record here reads bridge and stays the bridge's: the agent never maps it, so forwarding it when
                        // the connection returns cannot double it. Nothing is turned window (ADR-toasts 13).
                        // THE NEED THAT MAKES THE CONNECTION (owner 2026-11-28, quoted at the connection block): the next pass
                        // connects once; if it cannot, the bridge says so at ERROR and shuts down, and the agent then shows
                        // these banners. So this line is INFO - that ERROR is this end's one.
                        needConn = true;
                        BLog(L"%u toast(s) claimed for dom0 while dom0 is unreachable - held unforwarded (unseen); the connection "
                             L"is made on the next pass, or the bridge shuts down", (UINT)fresh.size());
                    }
                    // leave `fresh` UNSEEN so they forward once the connection returns
                }
                else if (fresh.size() > 3)
                {
                    // coalesce a burst into one dom0 notification (politeness rule). guestId 0 =>
                    // no dismiss-sync for coalesced items (documented A0 limit).
                    // A toast WITH actions cannot be coalesced (one dom0 notification cannot carry four toasts'
                    // buttons) and must not be forwarded half-way (rule 4): in a burst it takes the window path,
                    // where its buttons work - the politeness bound stays exactly what it was.
                    std::vector<NewToast> plain;
                    for (auto& e : fresh)
                    {
                        // The agent's claim: its own row, with its plan when it kept one - never coalesced, and never sent back to
                        // the window path, where no banner showed it (owner 2026-12-06, option C).
                        if (e.claimed) { sendOne(e); continue; }
                        if (e.plan.ok && !e.plan.actions.empty())
                        {
                            // While the agent watches it stays UNSEEN: the listing waits for a banner's shown mark, and an
                            // agent claim (no banner showed it) is forwarded with the plan kept here - ADR-toasts 13, never
                            // dropped. The written-off mark makes that claim (the classifier answers an id once, so it would
                            // otherwise wait for passes only listings count - Mythos audit 2026-12-06), and the verdict is kept
                            // for it: forgotten when a banner shows it or the forward is acknowledged.
                            if (HoldAgentWatches()) { retryPending = true; writtenOff.insert(e.id); }
                            else { seen.insert(e.id); VerdictForget(e.id); }
                            fwdFails.erase(e.id); owned.erase(e.id); givenBack.erase(e.id);
                            HoldVerdict(e.id, TH_VERDICT_WINDOW, false);
                            BLog(L"skip id=%u aumid=%s title='%s' (window path; a toast with actions inside a burst of %u is not coalesced)",
                                 e.id, e.aumid.c_str(), e.title.c_str(), (UINT)fresh.size());
                        }
                        else plain.push_back(std::move(e));
                    }
                    if (!plain.empty())
                    {
                        std::wstring lines;
                        for (auto const& e : plain) { if (!lines.empty()) lines += L"\n"; lines += e.title + L": " + e.body; }
                        wchar_t sum[256];
                        swprintf(sum, RTL_NUMBER_OF(sum), L"%u notifications (%s)", (UINT)plain.size(), plain[0].app.c_str());
                        const ULONGLONG tSend = GetTickCount64();
                        bool ok = ForwardText(sum, lines, 0);
                        const ULONGLONG tAck = GetTickCount64();
                        // Acknowledged by dom0: the record turns `forwarded` - the agent's suppression now stands even if
                        // this bridge dies (a `bridge` without the ack is reopened on bridge death: nobody knows whether
                        // dom0 has it). The classifier's verdict is forgotten only now that the toast is done.
                        // One FWDWAIT per id: the batch shares a send, but each toast's verdict was stored at its own tick.
                        if (ok) for (auto const& e : plain) { seen.insert(e.id); fwdFails.erase(e.id); VerdictForget(e.id); owned.erase(e.id); givenBack.erase(e.id); writtenOff.erase(e.id); HoldVerdict(e.id, TH_VERDICT_FORWARDED, false); FwdWaitLog(e.id, e.verdictTick, tSend, tAck); releaseSlot(e.id); }
                        else { for (auto const& e : plain) capFailed(e.id); retryPending = true; }
                        BLog(L"SENT coalesced x%u: %s%s", (UINT)plain.size(), ok ? L"OK" : L"FAIL",
                             ok ? L"" : L" (unseen, retried)");
                    }
                }
                else for (auto const& e : fresh) sendOne(e);
            }
            if (!fastVerdict)   // a verdict pass fetched nothing: what left the center is read by the next listing
            {
                std::unordered_set<uint32_t> listed;
                for (auto const& un : list) listed.insert(un.Id());
                HoldMarkUnlisted(listed);
                for (auto it = awaited.begin(); it != awaited.end(); )
                { if (listed.count(it->first)) ++it; else it = awaited.erase(it); }
            }
            // bound the seen-set: INTERSECT with what is still in the center. A plain rebuild
            // from the center would re-mark ids deliberately left unseen for the fail-open
            // retry (silently cancelling it); intersection only ever DROPS ids that left the
            // center, so retry candidates stay unseen and the bound still holds (the result
            // is no larger than the center listing).
            if (seen.size() > 500 && !fastVerdict)
            {
                std::unordered_set<uint32_t> keep;
                for (auto const& un : list)
                { uint32_t id = un.Id(); if (seen.count(id)) keep.insert(id); }
                seen.swap(keep);
            }
        }
        catch (...)
        {
            failStreak++;
            BLog(L"poll error (%d)", failStreak);
            if (failStreak >= 30) { BLogE(L"FATAL 30 consecutive poll errors - cannot forward, exiting (the agent reports this exit)"); rc = 3; break; }
            // THE LISTENER IS TAKEN AGAIN AFTER A FAILED LISTING (census P4). This bridge held the one it took at its
            // start for its life, so a notification platform that restarted left every later listing throwing on a
            // dead proxy until the 30th ended the bridge. Now the listing that fails takes Current() again and moves
            // the NotificationChanged subscription onto it. The first failure of a streak also asks for one listing on
            // the fresh listener (its event, not a timer); later ones list on the push sources' signals as before. The
            // 30th failure in a row still exits: a bridge that stays up and cannot list would have the agent hold every
            // banner it never records - lost, where its exit makes the agent show them.
            try
            {
                auto fresh = UserNotificationListener::Current();
                if (pushArmed) { try { listener.NotificationChanged(changedTok); } catch (...) {} pushArmed = false; }
                listener = fresh;
                if (toastEvt)
                {
                    try
                    {
                        changedTok = listener.NotificationChanged(
                            [toastEvt](UserNotificationListener const&, auto const&) { SetEvent(toastEvt); });
                        pushArmed = true;
                    }
                    catch (...) {}
                }
                BLog(L"LISTENER taken again after poll error %d - NotificationChanged %s", failStreak,
                     pushArmed ? L"re-armed" : L"not armed (the ETW proxy's signal or the floor drives the listing)");
                if (failStreak == 1 && toastEvt) SetEvent(toastEvt);
            }
            catch (...) { BLog(L"LISTENER could not be taken again after poll error %d - the one held stays", failStreak); }
        }
        BLog(L"LIST trig=%s n=%u new=%d ms=%llu", listTrig, listN, sawNew ? 1 : 0, GetTickCount64() - listT0);
        // THE PASS IN PARTS, for a pass that listed something new: a dom0-routed toast is sent, and its banner slot
        // released, only from a pass (ADR-toasts 13), and one such pass took 2141 ms for one toast (win11r 12-03). A NEW
        // line, never fields on LIST: the log sweep baselines LIST's shape.
        if (sawNew && listFetchAt && listItemsAt)
        {
            const ULONGLONG end = GetTickCount64();
            BLog(L"LISTCOST fetch_ms=%llu items_ms=%llu send_ms=%llu", listFetchAt - listT0, listItemsAt - listFetchAt,
                 end - listItemsAt);
        }
        // A WAL-triggered listing that found nothing new may have run before its toast became listable: retry it, twice
        // at most, then rest (see walRetries).
        if (walTriggered)
        {
            if (sawNew || walRetries >= 2) { walRetries = 0; walRetryAt = 0; }
            else { walRetryAt = now + (walRetries ? 1000 : 250); walRetries++; }
        }
        }   // doList

        // dom0 dismissals queued by the reader: keep the guest Notification Center in sync
        {
            std::vector<uint32_t> dis;
            {
                CsGuard g(&g_corrLock);   // RAII (must-fix)
                dis.swap(g_pendingDismiss);
            }
            for (uint32_t id : dis)
            {
                try { listener.RemoveNotification(id); BLog(L"dom0 dismissed -> RemoveNotification(%u)", id); }
                catch (...) { BLog(L"RemoveNotification(%u) failed", id); }
            }
        }

        // dom0 clicks (ADR-toasts 11): the bound of those in flight, and the failures awaiting their outcome - the
        // agent's mark, or the error notice from here
        ULONGLONG actDue = 0;
        ActPump(GetTickCount64(), &actDue);

        // THE WAIT (rest-zero S4c): INFINITE unless something this loop armed is due - a toast left unseen for a
        // retry (2 s after its listing), the reconnect backoff while dom0 is unreachable with apps to forward (a
        // failure state's bounded timer), the listing floor (kFloorMs), and a failed click's show bound - and
        // woken by every event above.
        {
            DWORD timeout = INFINITE;
            const ULONGLONG t = GetTickCount64();
            auto dueAt = [&](ULONGLONG at) {
                const DWORD d = (at > t) ? (DWORD)((at - t) < 0x7FFFFFFFull ? (at - t) : 0x7FFFFFFFull) : 0;
                if (timeout == INFINITE || d < timeout) timeout = d;
            };
            // Only while a connection is wanted and none is in flight (the first one, or one a toast needs): the next pass
            // starts it at once (nextReconnect is in the past unless the session is going down). A lost one is not re-made
            // on a clock; an attempt in flight wakes the loop itself when it ends.
            if (g_connDead && !g_connThread &&
                (needConn || (!everConnected && !connFailed && (!allow.empty() || !owned.empty())))) dueAt(nextReconnect);
            // A retry deadline already passed is not armed: a push-driven listing does not run on it, and a zero timeout
            // would spin this loop until the next push.
            if (retryPending && lastListTick + 2000 > t) dueAt(lastListTick + 2000);
            if (!(pushArmed || g_etw.state == ETW_STATE_LIVE)) dueAt(nextFloorList);
            if (walRetryAt) dueAt(walRetryAt);
            if (actDue) dueAt(actDue);
            HANDLE hs[7 + kToastActInflightMax]; DWORD n = 0;
            const DWORD iToast = n; if (toastEvt) hs[n++] = toastEvt;
            const DWORD iWake = n;  if (g_mainWake) hs[n++] = g_mainWake;
            const DWORD iClaim = n; if (g_holdClaimEvt) hs[n++] = g_holdClaimEvt;   // the agent claimed a record for dom0, or marked a window record shown
            const DWORD iStop = n;  if (stopChg) hs[n++] = stopChg;
            const DWORD iCons = n;  if (consentEvt) hs[n++] = consentEvt;
            if (g_agentAlive) hs[n++] = g_agentAlive;   // abandoned = the agent died; checked at the loop top
            // The attempt in flight ENDING, read at the loop top (Opus audit of 6b680299, N2): its g_mainWake comes
            // before its exit, so a pass that ran on that wake could find the handle not yet signalled and sleep on.
            // Closed and cleared by the pass it wakes, so it never wakes a second one.
            if (g_connThread) hs[n++] = g_connThread;
            n += ActChildHandles(hs + n, kToastActInflightMax);   // a click's child exiting wakes the loop (ActPump reaps it)
            const DWORD w = n ? MsgWaitForMultipleObjects(n, hs, FALSE, timeout, QS_ALLINPUT)
                              : (Sleep(timeout == INFINITE ? 2000 : timeout), WAIT_TIMEOUT);
            const DWORD k = (w >= WAIT_ABANDONED_0 && w < WAIT_ABANDONED_0 + n) ? (w - WAIT_ABANDONED_0)
                          : (w >= WAIT_OBJECT_0 && w < WAIT_OBJECT_0 + n) ? (w - WAIT_OBJECT_0) : n;
            // A push, the agent's claim, or queued work that asked for a listing (g_listWanted). The ETW thread's wake
            // alone does not: the queued ids decide at the top of the next pass.
            toastSignaled = (k == iToast && toastEvt) || (k == iClaim && g_holdClaimEvt) || (InterlockedExchange(&g_listWanted, 0) != 0);
            if (InterlockedExchange(&g_verdictWake, 0) != 0) verdictWoke = true;
            if (k == iStop && stopChg) FindNextChangeNotification(stopChg);           // the stop file is read at the top
            if (k == iCons && consentEvt) consentChanged = true;
            MSG msg;
            while (PeekMessageW(&msg, nullptr, 0, 0, PM_REMOVE)) { TranslateMessage(&msg); DispatchMessageW(&msg); }
        }
        }
        catch (...)
        {
            BLog(L"MAIN LOOP caught exception (continuing)");
            Sleep(2000);   // keep the normal loop pace: a hot rethrow must not spin CPU/log
            continue;
        }
    }

    // An attempt still in flight is cancelled (its waits end on g_connStop) and joined before the pipe is torn down: the
    // thread owns the pipe and the reader until it returns.
    if (g_connThread)
    {
        SetEvent(g_connStop);
        WaitForSingleObject(g_connThread, INFINITE);
        CloseHandle(g_connThread); g_connThread = nullptr;
    }
    if (pushArmed) { try { listener.NotificationChanged(changedTok); } catch (...) {} }
    if (toastEvt) CloseHandle(toastEvt);
    if (msgWnd) { WTSUnRegisterSessionNotification(msgWnd); DestroyWindow(msgWnd); }
    for (HKEY k : consentKeys) if (k) RegCloseKey(k);
    if (consentEvt) CloseHandle(consentEvt);
    g_stopWatch = nullptr;
    if (stopChg) FindCloseChangeNotification(stopChg);
    ShadowWorkerStop();   // bounded joins (worker + WAL watcher)
    EtwTierStop();        // bounded join of the IPC client; no kernel session to reap -
                          // the ETW session belongs to the SYSTEM agent (etwproxy.c) now

    HoldStop();   // records go dark; the agent fails every held banner open on our exit anyway (its wait array)
    // Markers: this version writes none (the agent's hold replaced ShowBanner, ADR-toasts 10); an older
    // version's leftovers are still undone on every exit path.
    BannerRestoreAll();
    ConnDown();
    DeleteFileW(stopf.c_str());
    DeleteFileW(hbf.c_str());        // dead bridge must read as dead, not as freshly alive
    BLog(L"BRIDGE stopped (rc=%d)", rc);
    return rc;
}

// --- relay mode ---------------------------------------------------------------------------
// stdio = the data vchan (we are the qrexec local endpoint); splice it to the resident
// bridge's named pipe. Exit when either direction closes - process exit closes our ends,
// which the counterpart notices as EOF/broken pipe.

// One direction of the splice. The PIPE handle is opened OVERLAPPED (see RelayMain) and is
// used concurrently by BOTH pumps (one reads it, one writes it) - so every pipe op must be
// overlapped with its OWN event, or the two directions serialize on the file object and the
// server-speaks-first handshake self-deadlocks (t2's parked ReadFile(pipe) would block t1's
// WriteFile(pipe) that must deliver the very bytes t2 is waiting for). The std handle end is
// synchronous: each std handle is touched by exactly one pump, one direction, so it never
// contends. `pipeIsSrc` says which side is the overlapped pipe.
struct RelayDir { HANDLE src, dst; BOOL pipeIsSrc; HANDLE evt; };

static BOOL RelayOne(BOOL doRead, HANDLE h, BOOL overlapped, HANDLE evt,
                     BYTE* buf, DWORD n, DWORD* done)
{
    if (!overlapped)
        return doRead ? ReadFile(h, buf, n, done, nullptr) : WriteFile(h, buf, n, done, nullptr);
    OVERLAPPED ov = {}; ov.hEvent = evt; ResetEvent(evt);   // byte pipe: Offset fields ignored
    BOOL ok = doRead ? ReadFile(h, buf, n, nullptr, &ov) : WriteFile(h, buf, n, nullptr, &ov);
    if (!ok && GetLastError() != ERROR_IO_PENDING) return FALSE;
    return GetOverlappedResult(h, &ov, done, TRUE);
}

static DWORD WINAPI RelayPump(LPVOID p)
{
    NameThisThread(L"notifhost: relay-pump");
    RelayDir* d = (RelayDir*)p;
    BYTE buf[16384]; DWORD n, wr;
    for (;;)
    {
        if (!RelayOne(TRUE, d->src, d->pipeIsSrc, d->evt, buf, sizeof(buf), &n) || n == 0) return 0;
        DWORD off = 0;
        while (off < n)
        {
            if (!RelayOne(FALSE, d->dst, !d->pipeIsSrc, d->evt, buf + off, n - off, &wr) || wr == 0) return 0;
            off += wr;
        }
    }
}

// ---- --stdio: the qrexec agent's pipe-failure notice (core-agent hardfail design §9) ---------------------------------
// The per-boot key, its values and the sender lock are a contract with core-agent qrexec-agent.h/.c.
#define QREXEC_HELLO_BOOT_KEY     L"SOFTWARE\\Invisible Things Lab\\Qubes Tools\\QrexecHelloThisBoot"
#define PIPE_FAILURE_STATE_DIR    L"Q:\\Qubes State"
#define PIPE_FAILURE_RECORD       L"Q:\\Qubes State\\qrexec-pipe-failure.txt"
#define PIPE_FAILURE_SENDER_MUTEX L"Global\\QubesQrexecPipeFailureSender"

// A QWORD into the per-boot key, which the agent made. OPENED, never created: a volatile create of the full path makes
// every missing key on it volatile, the Qubes Tools configuration key included (build-4.3.48.1657's clean installs).
static bool HelloKeyWriteQword(const wchar_t* name, uint64_t value)
{
    HKEY k = nullptr;
    LSTATUS s = RegOpenKeyExW(HKEY_LOCAL_MACHINE, QREXEC_HELLO_BOOT_KEY, 0, KEY_SET_VALUE | KEY_WOW64_64KEY, &k);
    if (s == ERROR_SUCCESS)
    {
        s = RegSetValueExW(k, name, 0, REG_QWORD, reinterpret_cast<const BYTE*>(&value), sizeof(value));
        RegCloseKey(k);
    }
    if (s != ERROR_SUCCESS) BLogE(L"STDIO per-boot key: %s not written (%ld)", name, s);
    return s == ERROR_SUCCESS;
}

// Positive evidence that nothing was shown: the send's attempt value (Attempt for a kept send, AttemptUnkept for an unkept
// one) goes, but only while it is still this attempt's. With `drop`, that value's companion goes with it (Unkept, O1).
static void HelloKeyAttemptRelease(const wchar_t* name, uint64_t attempt, const wchar_t* drop = nullptr)
{
    HKEY k = nullptr;
    LSTATUS s = RegOpenKeyExW(HKEY_LOCAL_MACHINE, QREXEC_HELLO_BOOT_KEY, 0, KEY_QUERY_VALUE | KEY_SET_VALUE | KEY_WOW64_64KEY, &k);
    if (s == ERROR_SUCCESS)
    {
        uint64_t v = 0; DWORD type = 0, size = sizeof(v);
        s = RegQueryValueExW(k, name, nullptr, &type, reinterpret_cast<BYTE*>(&v), &size);
        if (s == ERROR_SUCCESS && type == REG_QWORD && size == sizeof(v) && v == attempt)
        {
            if (drop) { s = RegDeleteValueW(k, drop); if (s == ERROR_FILE_NOT_FOUND) s = ERROR_SUCCESS; }
            if (s == ERROR_SUCCESS) s = RegDeleteValueW(k, name);
        }
        else if (s == ERROR_SUCCESS || s == ERROR_FILE_NOT_FOUND)
            s = ERROR_SUCCESS;   // another attempt's, or none: not ours to delete
        RegCloseKey(k);
    }
    if (s != ERROR_SUCCESS) BLogE(L"STDIO per-boot key: %s not released (%ld) - read as may have been shown", name, s);
}

static bool OwnedByLocalSystem(HANDLE h)
{
    PSID owner = nullptr; PSECURITY_DESCRIPTOR sd = nullptr;
    const bool ok = GetSecurityInfo(h, SE_FILE_OBJECT, OWNER_SECURITY_INFORMATION, &owner, nullptr, nullptr, nullptr, &sd) == ERROR_SUCCESS &&
                    owner && IsWellKnownSid(owner, WinLocalSystemSid);
    if (sd) LocalFree(sd);
    return ok;
}

// The state directory, held for the whole send (§28.2/28.4): an access that takes part in sharing, without
// FILE_SHARE_DELETE, so it cannot be renamed while held; then a directory, not a reparse point, owned by LocalSystem.
static HANDLE PipeFailureStateDirHold()
{
    HANDLE d = CreateFileW(PIPE_FAILURE_STATE_DIR, FILE_LIST_DIRECTORY | FILE_TRAVERSE | FILE_READ_ATTRIBUTES | READ_CONTROL,
                           FILE_SHARE_READ | FILE_SHARE_WRITE, nullptr, OPEN_EXISTING,
                           FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT, nullptr);
    if (d == INVALID_HANDLE_VALUE) { BLogE(L"STDIO state directory not held (%lu) - sent without the record's delete", GetLastError()); return d; }
    BY_HANDLE_FILE_INFORMATION fi = {};
    if (!GetFileInformationByHandle(d, &fi) || !(fi.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) ||
        (fi.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) || !OwnedByLocalSystem(d))
    {
        BLogE(L"STDIO state directory is not a LocalSystem-owned directory - sent without the record's delete");
        CloseHandle(d);
        return INVALID_HANDLE_VALUE;
    }
    return d;
}

// The record, opened only to be deleted, by its fixed name inside the held directory: a plain file owned by LocalSystem.
// *gone: the directory is ours and the record is not in it - another sender delivered it (§28.4).
static HANDLE PipeFailureRecordOpen(const wchar_t* path, bool* gone)
{
    *gone = false;
    if (_wcsicmp(path, PIPE_FAILURE_RECORD) != 0)
    { BLogE(L"STDIO --ack-deletes %s is not the record's name - nothing is deleted", path); return INVALID_HANDLE_VALUE; }
    HANDLE h = CreateFileW(path, DELETE | FILE_READ_ATTRIBUTES | READ_CONTROL,
                           FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, nullptr, OPEN_EXISTING,
                           FILE_FLAG_OPEN_REPARSE_POINT, nullptr);
    if (h == INVALID_HANDLE_VALUE)
    {
        const DWORD e = GetLastError();
        if (e == ERROR_FILE_NOT_FOUND) { *gone = true; return h; }
        BLogE(L"STDIO record not opened (%lu) - nothing is deleted", e);
        return h;
    }
    BY_HANDLE_FILE_INFORMATION fi = {};
    if (!GetFileInformationByHandle(h, &fi) || (fi.dwFileAttributes & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT)) ||
        !OwnedByLocalSystem(h))
    { BLogE(L"STDIO record is not a plain file owned by LocalSystem - nothing is deleted"); CloseHandle(h); return INVALID_HANDLE_VALUE; }
    return h;
}

static int NotifyStdioMain(std::wstring const& summary, std::wstring const& body, NotifyKind kind,
                           const wchar_t* ackDeletes, bool ackVolatile, const wchar_t* attemptArg)
{
    // A kept send (--ack-deletes) is marked by Attempt; every other send by AttemptUnkept (design §26.1).
    const wchar_t* attemptName = ackDeletes ? L"Attempt" : L"AttemptUnkept";
    uint64_t attempt = 0;
    bool attemptOk = attemptArg && wcslen(attemptArg) == 16;
    for (size_t i = 0; attemptOk && i < 16; i++)
        attemptOk = iswxdigit(attemptArg[i]) != 0;
    if (attemptOk) attempt = wcstoull(attemptArg, nullptr, 16);
    else BLogE(L"STDIO --attempt missing or not 16 hex - the per-boot key is not written");

    HANDLE lock = nullptr, dir = INVALID_HANDLE_VALUE, record = INVALID_HANDLE_VALUE;
    if (ackDeletes)
    {
        lock = CreateMutexW(nullptr, FALSE, PIPE_FAILURE_SENDER_MUTEX);
        const DWORD w = lock ? WaitForSingleObject(lock, 0) : WAIT_FAILED;
        if (w == WAIT_TIMEOUT)
        {
            BLog(L"STDIO another sender holds the record; not sent");
            CloseHandle(lock);
            return 0;
        }
        if (w == WAIT_OBJECT_0 || w == WAIT_ABANDONED)
        {
            dir = PipeFailureStateDirHold();
            bool gone = false;
            if (dir != INVALID_HANDLE_VALUE)
                record = PipeFailureRecordOpen(ackDeletes, &gone);
            if (gone)
            {
                BLog(L"STDIO the record is gone - another sender delivered it; not sent");
                CloseHandle(dir);
                CloseHandle(lock);
                return 0;
            }
        }
        else
            BLogE(L"STDIO sender lock failed (%lu) - sent without the record's delete", GetLastError());
    }

    int rc = 1;
    if (!OneShotInit()) BLogE(L"STDIO events not created - the notice is not sent");
    else if (!ConnUp())
    {
        BLogE(L"STDIO no connection to dom0 - the notice is not sent, summary=%s", summary.c_str());
        if (attemptOk) HelloKeyAttemptRelease(attemptName, attempt);   // nothing was written to dom0
    }
    else
    {
        const bool ok = ForwardText(summary, body, 0, kind);
        if (ok)
        {
            rc = 0;
            FILE_DISPOSITION_INFO del = { TRUE };
            const bool deleted = record != INVALID_HANDLE_VALUE &&
                                 SetFileInformationByHandle(record, FileDispositionInfo, &del, sizeof(del));
            if (ackVolatile && attemptOk)
                HelloKeyAttemptRelease(L"AttemptUnkept", attempt, L"Unkept");   // O1: the memory-only copy was delivered
            if (ackDeletes && !deleted)
            {
                BLogE(L"STDIO dom0 acknowledged the notice and the record was not deleted (%lu) - marked acked for the agent",
                      record != INVALID_HANDLE_VALUE ? GetLastError() : ERROR_INVALID_HANDLE);
                if (attemptOk) HelloKeyWriteQword(L"Acked", attempt);
            }
            // The level follows the notice's own kind, as NotifyOnceMain's delivered line does.
            if (kind == NotifyKind::Error)        BLogE(L"NOTIFY stdio: sent ok=1 summary=%s", summary.c_str());
            else if (kind == NotifyKind::Warning) BLogW(L"NOTIFY stdio: sent ok=1 summary=%s", summary.c_str());
            else                                  BLog (L"NOTIFY stdio: sent ok=1 summary=%s", summary.c_str());
        }
        else if (g_lastServerError)
        {
            BLogE(L"STDIO dom0 answered error %ld and showed nothing - summary=%s", (long)g_lastServerError, summary.c_str());
            if (attemptOk) HelloKeyAttemptRelease(attemptName, attempt);
        }
        else
            BLogE(L"STDIO no acknowledgement - the notice may have been shown, summary=%s", summary.c_str());
        ConnDown();
    }
    if (record != INVALID_HANDLE_VALUE) CloseHandle(record);
    if (dir != INVALID_HANDLE_VALUE) CloseHandle(dir);
    return rc;   // the sender lock goes with the process
}

static int RelayMain(const wchar_t* pipeName)
{
    // OVERLAPPED so the two directions do not serialize on the one duplex handle (nMaxInstances=1
    // + FILE_FLAG_FIRST_PIPE_INSTANCE on the resident side rule out a second handle).
    HANDLE pipe = CreateFileW(pipeName, GENERIC_READ | GENERIC_WRITE, 0, nullptr,
                              OPEN_EXISTING, FILE_FLAG_OVERLAPPED, nullptr);
    if (pipe == INVALID_HANDLE_VALUE)
    {
        // The sender sees only "relay never connected", fifteen seconds later and with its cause guessed at. This is
        // the one process that knows. A pipe that is not there means the sender closed it - it gave up or exited
        // before this relay started - and there is nothing left to relay; any other code is a refusal.
        const DWORD e = GetLastError();
        if (e == ERROR_FILE_NOT_FOUND) BLog(L"RELAY %s is gone - its sender left before this relay started, nothing to relay", pipeName);
        else BLogE(L"RELAY cannot open %s (%lu) - its sender gets no connection to dom0", pipeName, e);
        return 1;
    }
    HANDLE eA = CreateEventW(nullptr, TRUE, FALSE, nullptr);   // pump A's pipe-write event
    HANDLE eB = CreateEventW(nullptr, TRUE, FALSE, nullptr);   // pump B's pipe-read event
    if (!eA || !eB) return 1;
    RelayDir in2pipe = { GetStdHandle(STD_INPUT_HANDLE), pipe, FALSE, eA };   // dom0 -> resident (write pipe)
    RelayDir pipe2out = { pipe, GetStdHandle(STD_OUTPUT_HANDLE), TRUE, eB };  // resident -> dom0 (read pipe)
    HANDLE t1 = CreateThread(nullptr, 0, RelayPump, &in2pipe, 0, nullptr);
    HANDLE t2 = CreateThread(nullptr, 0, RelayPump, &pipe2out, 0, nullptr);
    if (!t1 || !t2) return 1;
    HANDLE ts[2] = { t1, t2 };
    // Either direction closing (EOF/broken pipe) ends the splice. CancelIoEx then unblocks the
    // OTHER pump if it is parked in an overlapped read/write on the pipe, so it does not hang;
    // the pump parked on a std handle instead is reclaimed by process exit (this is the top of
    // the relay process). Bounded join so a stuck pump can never wedge the exit.
    WaitForMultipleObjects(2, ts, FALSE, INFINITE);
    CancelIoEx(pipe, nullptr);
    WaitForMultipleObjects(2, ts, TRUE, 2000);
    CloseHandle(t1); CloseHandle(t2);
    CloseHandle(eA); CloseHandle(eB);
    CloseHandle(pipe);
    return 0;
}

// --- allowlist authoring aid --------------------------------------------------------------

static int DumpMain()
{
    init_apartment(apartment_type::multi_threaded);
    EnsureConsent();
    try {
        auto listener = UserNotificationListener::Current();
        if (listener.RequestAccessAsync().get() != UserNotificationListenerAccessStatus::Allowed)
        { wprintf(L"access denied\n"); return 2; }
        for (auto const& un : listener.GetNotificationsAsync(NotificationKinds::Toast).get())
        {
            std::wstring aumid, app;
            try { aumid = un.AppInfo().AppUserModelId().c_str(); } catch (...) {}
            try { app = un.AppInfo().DisplayInfo().DisplayName().c_str(); } catch (...) {}
            auto tb = FirstTexts(un);
            wprintf(L"id=%u aumid=%s app=%s title=%s\n", un.Id(), aumid.c_str(), app.c_str(),
                    tb.substr(0, tb.find(L'\x1f')).c_str());
        }
    } catch (...) { wprintf(L"listener error\n"); return 3; }
    return 0;
}

// --probe-push <seconds> [--sub] (rest-zero S4c diagnostic). Holds a UserNotificationListener for <seconds> - subscribed
// to NotificationChanged with --sub - and does NOTHING else, so a thread that wakes in this process is the listener's
// own. Measured 2026-10-01 on w11-ds: the resident bridge has a thread started in shcore.dll waking ~20.7 times a second
// at rest (66 ms after process start), while a PowerShell process holding the listener, its access and a listing has
// none; this separates the subscription from everything else the bridge runs.
static int ProbePushMain(int secs, bool sub)
{
    init_apartment(apartment_type::multi_threaded);
    try {
        auto listener = UserNotificationListener::Current();
        if (listener.RequestAccessAsync().get() != UserNotificationListenerAccessStatus::Allowed)
        { wprintf(L"PROBEPUSH access denied\n"); return 2; }
        HANDLE e = CreateEventW(nullptr, FALSE, FALSE, nullptr);
        if (!e) { wprintf(L"PROBEPUSH event failed\n"); return 4; }
        winrt::event_token tok{};
        if (sub) tok = listener.NotificationChanged([e](UserNotificationListener const&, auto const&) { SetEvent(e); });
        wprintf(L"PROBEPUSH armed sub=%d pid=%lu\n", sub ? 1 : 0, GetCurrentProcessId());
        fflush(stdout);
        const ULONGLONG end = GetTickCount64() + (ULONGLONG)secs * 1000;
        unsigned changes = 0;
        for (;;)
        {
            const ULONGLONG now = GetTickCount64();
            if (now >= end) break;
            if (WaitForSingleObject(e, (DWORD)(end - now)) == WAIT_OBJECT_0) changes++;
        }
        if (sub) listener.NotificationChanged(tok);
        wprintf(L"PROBEPUSH done sub=%d changes=%u\n", sub ? 1 : 0, changes);
        CloseHandle(e);
    } catch (...) { wprintf(L"PROBEPUSH listener error\n"); return 3; }
    return 0;
}

// THE BRIDGE LOG'S BIRTH LINE (register BRIDGELOGHASNOVERSION). bridge.log declared no build, so the sweep could never
// bill one of its lines to the predecessor on an upgrade. One line per process start, in the shape windows-utils
// LogInit writes for our C programs (QWTBIRTH module= ver= pid=); tools/log-sweep.py parse_blog turns it into the init
// record that dates the lines after it. The version is this exe's own FILEVERSION (packaging/version-stamp). One it
// cannot read is written ver=0.0.0.0, which the sweep reads as "could not read", never as a version.
static void BLogBirth(const wchar_t* mode)
{
    wchar_t self[MAX_PATH] = { 0 };
    unsigned a = 0, b = 0, c = 0, d = 0;
    const DWORD n = GetModuleFileNameW(nullptr, self, RTL_NUMBER_OF(self));
    DWORD handle = 0;
    const DWORD size = (n && n < RTL_NUMBER_OF(self)) ? GetFileVersionInfoSizeW(self, &handle) : 0;
    if (size)
    {
        std::vector<BYTE> buf(size);
        VS_FIXEDFILEINFO* fi = nullptr;
        UINT fl = 0;
        if (GetFileVersionInfoW(self, 0, size, buf.data()) && VerQueryValueW(buf.data(), L"\\", (void**)&fi, &fl)
            && fi && fl >= sizeof(*fi))
        {
            a = HIWORD(fi->dwFileVersionMS); b = LOWORD(fi->dwFileVersionMS);
            c = HIWORD(fi->dwFileVersionLS); d = LOWORD(fi->dwFileVersionLS);
        }
    }
    BLog(L"QWTBIRTH module=notifhost ver=%u.%u.%u.%u pid=%lu mode=%s", a, b, c, d, GetCurrentProcessId(), mode);
}

// ==========================================================================================

int wmain(int argc, wchar_t** argv)
{
    SetUnhandledExceptionFilter(BridgeCrashFilter);   // every mode: crash leaves a breadcrumb
    const wchar_t* relayPipe = nullptr;
    bool bridge = false, dump = false, stop = false, restore = false, dumpdb = false, dumpetw = false;
    bool etwproxy = false, probePush = false, probeSub = false;
    int dumpdbN = 20, dumpEtwSecs = 30, probeSecs = 30;
    std::wstring notifySummary, notifyBody;
    const wchar_t* notifyFile = nullptr;
    const wchar_t* ackDeletes = nullptr;   // --stdio: the record dom0's ack deletes
    const wchar_t* attemptArg = nullptr;   // --stdio: the attempt id, 16 hex
    bool ackVolatile = false;              // --stdio: the ack deletes the memory-only copy Unkept (O1)
    NotifyKind notifyKind = NotifyKind::Error;   // --severity: the one-shot notice's kind (absent = an error, as before)
    const wchar_t* aliveName = nullptr;   // remembered for a bare --hold (names derived from it)
    bool holdDerive = false;
    const wchar_t* actExecFile = nullptr;    // --act-exec <file>: one activation in a child process (the bridge's own click handler)
    const wchar_t* resolveAumid = nullptr;   // --resolve-activator <AUMID>
    const wchar_t* invokeAumid = nullptr;    // --invoke-activator <AUMID> [<arguments>]
    const wchar_t* invokeArgs = nullptr;
    for (int i = 1; i < argc; i++)
    {
        if (_wcsicmp(argv[i], L"--agent-pid") == 0 && i + 1 < argc)
        {
            DWORD pid = (DWORD)_wtoi64(argv[++i]);
            // The handle open normally FAILS (SYSTEM agent vs limited token) - keep the PID
            // for AgentGone()'s snapshot fallback either way.
            if (pid) { g_agentPid = pid; g_agent = OpenProcess(SYNCHRONIZE, FALSE, pid); }
        }
        else if (_wcsicmp(argv[i], L"--life") == 0 && i + 1 < argc) g_agentLife = wcstoull(argv[++i], nullptr, 16);
        else if (_wcsicmp(argv[i], L"--relay") == 0 && i + 1 < argc) relayPipe = argv[++i];
        else if (_wcsicmp(argv[i], L"--bridge") == 0) bridge = true;
        else if (_wcsicmp(argv[i], L"--bridge-stop") == 0) stop = true;
        else if (_wcsicmp(argv[i], L"--restore-banners") == 0) restore = true;
        else if (_wcsicmp(argv[i], L"--dump-aumids") == 0) dump = true;
        else if (_wcsicmp(argv[i], L"--dump-wpndb") == 0)
        {
            dumpdb = true;
            if (i + 1 < argc && argv[i + 1][0] >= L'0' && argv[i + 1][0] <= L'9')
                dumpdbN = _wtoi(argv[++i]);
        }
        else if (_wcsicmp(argv[i], L"--dump-etw") == 0)
        {
            dumpetw = true;
            if (i + 1 < argc && argv[i + 1][0] >= L'0' && argv[i + 1][0] <= L'9')
                dumpEtwSecs = _wtoi(argv[++i]);
        }
        else if (_wcsicmp(argv[i], L"--notify-file") == 0 && i + 1 < argc) notifyFile = argv[++i];
        else if (_wcsicmp(argv[i], L"--stdio") == 0) g_stdio = true;
        else if (_wcsicmp(argv[i], L"--ack-deletes") == 0 && i + 1 < argc) ackDeletes = argv[++i];
        else if (_wcsicmp(argv[i], L"--attempt") == 0 && i + 1 < argc) attemptArg = argv[++i];
        else if (_wcsicmp(argv[i], L"--ack-deletes-volatile") == 0) ackVolatile = true;
        else if (_wcsicmp(argv[i], L"--severity") == 0 && i + 1 < argc)
        {
            const wchar_t* sv = argv[++i];
            if (_wcsicmp(sv, L"warning") == 0) notifyKind = NotifyKind::Warning;
            else if (_wcsicmp(sv, L"info") == 0) notifyKind = NotifyKind::Info;
            else if (_wcsicmp(sv, L"error") == 0) notifyKind = NotifyKind::Error;
            else BLog(L"NOTIFY --severity %s is not error|warning|info - sent as an error (stays until dismissed)", sv);
        }
        else if (_wcsicmp(argv[i], L"--notify") == 0 && i + 1 < argc)
        {
            notifySummary = argv[++i];
            if (i + 1 < argc && argv[i + 1][0] != L'-') notifyBody = argv[++i];
        }
        else if (_wcsicmp(argv[i], L"--etw-proxy") == 0) etwproxy = true;
        else if (_wcsicmp(argv[i], L"--probe-push") == 0)
        {
            probePush = true;
            if (i + 1 < argc && argv[i + 1][0] >= L'0' && argv[i + 1][0] <= L'9')
                probeSecs = _wtoi(argv[++i]);
        }
        else if (_wcsicmp(argv[i], L"--sub") == 0) probeSub = true;
        else if (_wcsicmp(argv[i], L"--alive") == 0 && i + 1 < argc)
        {
            aliveName = argv[i + 1];
            g_agentAlive = OpenMutexW(SYNCHRONIZE, FALSE, argv[++i]);
        }
        else if (_wcsicmp(argv[i], L"--ready") == 0 && i + 1 < argc)
            g_readyEvt = OpenEventW(EVENT_MODIFY_STATE, FALSE, argv[++i]);
        // --hold <section> [--verdict <event>], or a BARE --hold: then both names are derived from the --alive name
        // (the agent names all four objects Global\\QubesToastBridge_<nonce>_{alive,ready,hold,verdict}). The bare form
        // exists because Task Scheduler refuses a /tr longer than 261 characters, and four nonce'd names do not fit
        // (measured 2026-10-06: the toast-hold build's bridge never started - "schtasks /create failed").
        else if (_wcsicmp(argv[i], L"--hold") == 0)
        {
            if (i + 1 < argc && wcsncmp(argv[i + 1], L"--", 2) != 0) HoldOpen(argv[++i]);
            else holdDerive = true;
        }
        else if (_wcsicmp(argv[i], L"--verdict") == 0 && i + 1 < argc)
            g_holdVerdictEvt = OpenEventW(EVENT_MODIFY_STATE, FALSE, argv[++i]);
        else if (_wcsicmp(argv[i], L"--claim") == 0 && i + 1 < argc)
            g_holdClaimEvt = OpenEventW(SYNCHRONIZE, FALSE, argv[++i]);
        else if (_wcsicmp(argv[i], L"--notify-errors") == 0 && i + 1 < argc) g_notifyErrorsGate = (_wtoi(argv[++i]) != 0);
        else if (_wcsicmp(argv[i], L"--client-sid") == 0 && i + 1 < argc) i++;   // consumed by etwproxy.exe
        else if (_wcsicmp(argv[i], L"--act-exec") == 0 && i + 1 < argc) actExecFile = argv[++i];
        else if (_wcsicmp(argv[i], L"--resolve-activator") == 0 && i + 1 < argc) resolveAumid = argv[++i];
        else if (_wcsicmp(argv[i], L"--invoke-activator") == 0 && i + 1 < argc)
        {
            invokeAumid = argv[++i];
            if (i + 1 < argc && wcsncmp(argv[i + 1], L"--", 2) != 0) invokeArgs = argv[++i];
        }
    }
    BLogBirth(bridge ? L"bridge" : relayPipe ? L"relay" : g_stdio ? L"stdio" : notifyFile ? L"notify-file"
              : !notifySummary.empty() ? L"notify" : actExecFile ? L"act-exec" : resolveAumid ? L"resolve-activator"
              : invokeAumid ? L"invoke-activator" : etwproxy ? L"etw-proxy" : stop ? L"stop" : restore ? L"restore-banners"
              : probePush ? L"probe-push" : (dump || dumpdb || dumpetw) ? L"dump" : L"other");
    if (actExecFile) return ActExecMain(actExecFile);
    if (resolveAumid) return ResolveActivatorMain(resolveAumid);
    if (invokeAumid) return InvokeActivatorMain(invokeAumid, invokeArgs);
    // A bare --hold derives the section and verdict-event names from the --alive name; without one nothing opens.
    if (holdDerive)
    {
        const size_t suffix = wcslen(L"_alive");
        const size_t n = aliveName ? wcslen(aliveName) : 0;
        if (n > suffix && n < 200 && _wcsicmp(aliveName + n - suffix, L"_alive") == 0)
        {
            std::wstring prefix(aliveName, n - suffix);
            HoldOpen((prefix + L"_hold").c_str());
            g_holdVerdictEvt = OpenEventW(EVENT_MODIFY_STATE, FALSE, (prefix + L"_verdict").c_str());
            if (!g_holdVerdictEvt) BLog(L"HOLD verdict event %s_verdict not opened (%lu)", prefix.c_str(), GetLastError());
            g_holdClaimEvt = OpenEventW(SYNCHRONIZE, FALSE, (prefix + L"_claim").c_str());
            if (!g_holdClaimEvt)
                BLogE(L"HOLD claim event %s_claim not opened (%lu) - a toast the agent claims for dom0 waits for the next listing",
                      prefix.c_str(), GetLastError());
        }
        else
            BLog(L"HOLD a bare --hold needs an --alive name ending in _alive, no records published");
    }
    if (etwproxy)
    {
        // MOVED (2026-09-05 console split): the proxy lives in etwproxy.exe, which links no
        // user32/gdi32 and therefore cannot die 0xC0000142 under the winsta-less
        // qubes-etwproxy token. THIS binary imports both (WinRT --bridge), so running the
        // proxy here would re-create the exact failure the split removed. Refuse LOUDLY with
        // the proxy's hard-refuse exit class (9): an agent old enough to still launch
        // `notifhost --etw-proxy` parks its ETW tier for the boot on 9 (fail-open, one log
        // line) instead of treadmilling - never a silent no-op.
        printf("NOTIFHOST FAIL --etw-proxy has moved to etwproxy.exe (GUI-DLL-free console "
               "split); launch that binary instead - refusing\n");
        BLogE(L"NOTIFHOST FAIL --etw-proxy belongs to etwproxy.exe now, refusing (exit 9)");
        return 9;
    }
    if (relayPipe) return RelayMain(relayPipe);
    if (g_stdio)
    {
        if (notifySummary.empty()) { BLogE(L"STDIO without --notify - nothing to send"); return 2; }
        return NotifyStdioMain(notifySummary, notifyBody, notifyKind, ackDeletes, ackVolatile, attemptArg);
    }
    if (notifyFile)
    {
        std::wstring fs, fb;
        // The tag first: a read deletes the file, and the handoff's 8.3 short name resolves to the tagged one only while it exists.
        const NotifyTag tag = NotifyTagOf(notifyFile);
        if (!ReadNotifyFile(notifyFile, fs, fb))
        { BLogE(L"NOTIFY one-shot: unreadable/empty %s - notification LOST", notifyFile); return 3; }
        return NotifyOnceMain(fs, fb, notifyKind, tag);
    }
    if (!notifySummary.empty()) return NotifyOnceMain(notifySummary, notifyBody, notifyKind);
    if (dumpdb) return DumpWpnDbMain(dumpdbN);
    if (dumpetw) return DumpEtwMain(dumpEtwSecs);
    if (stop)
    {
        std::wstring f = StateDir() + L"\\stop";
        HANDLE h = CreateFileW(f.c_str(), GENERIC_WRITE, 0, nullptr, CREATE_ALWAYS,
                               FILE_ATTRIBUTE_NORMAL, nullptr);
        if (h != INVALID_HANDLE_VALUE) { DWORD wr; WriteFile(h, "stop", 4, &wr, nullptr); CloseHandle(h); }
        return 0;
    }
    if (restore)
    {
        // One-shot restorer of last resort: undo every ShowBanner suppression an OLDER version's
        // markers record for this user (this version writes none - docs/ADR-toasts.md 10) and exit.
        // Launched by the agent (in the user session - markers are
        // SID-scoped HKCU state) when the bridge gate is OFF and a crashed bridge may have
        // left markers behind: with the gate off no bridge will ever start to run its own
        // startup BannerRestoreAll, so without this pass those apps stay bannerless forever.
        // Registry/file work only - no COM, no listener consent needed.
        BLog(L"RESTORE one-shot (--restore-banners)");
        BannerRestoreAll();
        return 0;
    }
    if (dump) return DumpMain();
    if (probePush) return ProbePushMain(probeSecs, probeSub);
    // THE PROLOGUE'S THROW IS SAID (census P9): BridgeMain's loop has its own guard, and nothing caught a C++ throw
    // before it (the apartment, a container's bad_alloc) or after it - std::terminate, exit 3, no line. It still
    // leaves, with exit 3 as the listener-init failure does. AFTER the pid is published the agent sees that exit and
    // reports it as any death. BEFORE it, the agent has no process to watch (second bridge audit, notifhost-1), so this
    // process tells dom0 itself, as the listener's own throw does: the listener-init row ("exit code 3" is this
    // return) and that row's key recorded, which the agent's 60 s check reads as this bridge's word and excuses.
    if (bridge)
    {
        try { return BridgeMain(); }
        catch (winrt::hresult_error const& e) { try { BLogE(L"FATAL bridge outside its loop threw 0x%08lX - exiting 3", (unsigned long)e.code().value); } catch (...) {} }
        catch (...) { try { BLogE(L"FATAL bridge outside its loop threw (not an HRESULT) - exiting 3"); } catch (...) {} }
        if (!g_pidPublished)
        {
            try { ReportErrorSelf("listener-init"); } catch (...) {}
            try { WriteExitReason(L"listener-init"); } catch (...) {}
        }
        return 3;
    }

    // ---- legacy in-guest toast interceptor (default mode) ----
    // single instance per session
    // Same contract as the bridge singleton above: already running is not finished. The mutex is
    // Local\\QubesNotifHostSingleton, and exiting on it is NOT a death.
    HANDLE mtx = CreateMutexW(nullptr, FALSE, L"Local\\QubesNotifHostSingleton");
    if (mtx) { DWORD w = WaitForSingleObject(mtx, 0); if (w != WAIT_OBJECT_0 && w != WAIT_ABANDONED) {
        BLog(L"SINGLETON another notifhost instance already holds the singleton, exiting %u",
             (unsigned)QTB_EXIT_ALREADY_RUNNING);
        return QTB_EXIT_ALREADY_RUNNING; } }
    ProcessIdToSessionId(GetCurrentProcessId(), &g_mySession);

    init_apartment(apartment_type::multi_threaded);
    UserNotificationListener listener{ nullptr };
    try {
        listener = UserNotificationListener::Current();
        auto st = listener.RequestAccessAsync().get();
        if (st != UserNotificationListenerAccessStatus::Allowed) return 2;
    } catch (...) { return 3; }

    std::unordered_set<uint32_t> seen;
    bool primed = false;
    ULONGLONG nextPoll = 0;
    MSG msg;
    for (;;) {
        // exit conditions
        if (AgentGone()) break;
        if (WTSGetActiveConsoleSessionId() != g_mySession) break;

        ULONGLONG now = GetTickCount64();
        if (now >= nextPoll) {
            nextPoll = now + 800;
            try {
                auto list = listener.GetNotificationsAsync(NotificationKinds::Toast).get();
                for (auto const& un : list) {
                    uint32_t id = un.Id();
                    if (seen.insert(id).second && primed) {   // only NEW toasts after priming
                        auto tb = FirstTexts(un);
                        auto sep = tb.find(L'\x1f');
                        ShowToast(tb.substr(0, sep), sep == std::wstring::npos ? L"" : tb.substr(sep + 1));
                    }
                }
                primed = true;   // first pass seeds `seen` with pre-existing toasts (no backlog spam)
            } catch (...) {}
        }
        // auto-expire windows
        for (auto* tw : std::vector<ToastWin*>(g_wins.begin(), g_wins.end()))
            if (now >= tw->dieAt && IsWindow(tw->hwnd)) DestroyWindow(tw->hwnd);
        // pump
        while (PeekMessageW(&msg, nullptr, 0, 0, PM_REMOVE)) { TranslateMessage(&msg); DispatchMessageW(&msg); }
        MsgWaitForMultipleObjects(0, nullptr, FALSE, 200, QS_ALLINPUT);
    }
    return 0;
}
