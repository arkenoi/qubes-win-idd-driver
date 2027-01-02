// agent.cpp: shows the windows of this Windows session in dom0, each as a window of its own with its own pictures, and plays the mouse and the keyboard that come
// back. A prototype beside gui-agent.exe, which it doesn't touch: a qube runs one or the other, because both want the same channel to dom0.
//
//     wl-agent.exe [--log FILE] [--layout "de(nodeadkeys)"]
//     --tcp PORT    for tests without Xen, see tcp.cpp        --only PID    windows of this process only
//
// How windows, places and input fit together is in README.md. It has to run in the user's session, as the user or higher.
// SPDX-License-Identifier: GPL-2.0-or-later
#define NOMINMAX
#define _WIN32_WINNT 0x0A00
#include <windows.h>
#include <dwmapi.h>
#include <shellscalingapi.h>
#include <math.h>
#include <stdarg.h>
#include <stdio.h>
#include <string.h>
#include <algorithm>
#include <map>
#include <set>
#include <string>
#include <vector>
#include "pipes.h"
#include "capture.h"
#include "keys.h"

#ifndef PW_RENDERFULLCONTENT
#define PW_RENDERFULLCONTENT 2
#endif

static FILE *g_log = stdout;
void note(const char *f, ...) {
    va_list a;
    va_start(a, f);
    SYSTEMTIME t;
    GetLocalTime(&t);
    fprintf(g_log, "%02d:%02d:%02d.%03d ", t.wHour, t.wMinute, t.wSecond, t.wMilliseconds);
    vfprintf(g_log, f, a);
    fputc('\n', g_log);
    fflush(g_log);
    va_end(a);
}
static uint64_t now() { return GetTickCount64(); }

// ---------------------------------------------------------------- what Windows says about its windows
static std::string utf8(const wchar_t *w) {
    char b[1024];
    int n = WideCharToMultiByte(CP_UTF8, 0, w, -1, b, sizeof b, nullptr, nullptr);
    return n > 0 ? std::string(b, n - 1) : std::string();
}
static std::string class_of(HWND h) {
    wchar_t c[256] = L"";
    GetClassNameW(h, c, 256);
    return utf8(c);
}
static std::string title_of(HWND h) {
    wchar_t t[512] = L"";
    InternalGetWindowText(h, t, 512);                           // doesn't ask the program, which may hang
    return utf8(t);
}
static std::string program_of(HWND h) {
    DWORD pid = 0, n = MAX_PATH;
    wchar_t p[MAX_PATH] = L"";
    GetWindowThreadProcessId(h, &pid);
    HANDLE o = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
    if (o) { QueryFullProcessImageNameW(o, 0, p, &n); CloseHandle(o); }
    std::string s = utf8(p);
    s = s.substr(s.find_last_of('\\') + 1);
    return s.size() > 4 ? s.substr(0, s.size() - 4) : s;
}
static bool visible(HWND h) {
    DWORD cloaked = 0;
    if (!IsWindowVisible(h)) return false;
    DwmGetWindowAttribute(h, 14 /* DWMWA_CLOAKED */, &cloaked, sizeof cloaked);
    return !cloaked;
}
static int width(const RECT &r) { return r.right - r.left; }
static int height(const RECT &r) { return r.bottom - r.top; }

// What dom0 is to show of a window, on Windows' desktop. An ordinary frame stays out, because dom0 draws one. A program that draws its own title bar keeps it.
static RECT content(HWND h, bool pop) {
    RECT wr = {}, f = {}, cr = {};
    GetWindowRect(h, &wr);
    LONG style = GetWindowLongW(h, GWL_STYLE), ex = GetWindowLongW(h, GWL_EXSTYLE);
    if (!pop && style & (WS_CAPTION | WS_THICKFRAME)) {
        POINT o = {0, 0};
        GetClientRect(h, &cr);
        ClientToScreen(h, &o);
        typedef BOOL(WINAPI * Adjust)(LPRECT, DWORD, BOOL, DWORD, UINT);
        static Adjust adjust = (Adjust)(void *)GetProcAddress(GetModuleHandleW(L"user32"), "AdjustWindowRectExForDpi");
        typedef UINT(WINAPI * DpiOf)(HWND);
        static DpiOf dpi = (DpiOf)(void *)GetProcAddress(GetModuleHandleW(L"user32"), "GetDpiForWindow");
        DWORD s = style & ~(WS_VSCROLL | WS_HSCROLL);
        if (!adjust || !dpi || !adjust(&f, s, FALSE, ex, dpi(h))) AdjustWindowRectEx(&f, s, FALSE, ex);
        RECT in = {wr.left - f.left, wr.top - f.top, wr.right - f.right, wr.bottom - f.bottom};
        if (o.y >= in.top - 1 && in.right > in.left && in.bottom > in.top) return in;
    }
    if (SUCCEEDED(DwmGetWindowAttribute(h, DWMWA_EXTENDED_FRAME_BOUNDS, &f, sizeof f)) && width(f) > 0 && height(f) > 0) return f;
    return wr;
}

enum Sort { NOTHING, WINDOW, POPUP };
static Sort sort_of(HWND h, const std::string &cls) {
    static const std::set<std::string> never = {"Progman", "WorkerW", "Shell_TrayWnd", "Shell_SecondaryTrayWnd", "SysShadow", "NotifyIconOverflowWindow", "EdgeUiInputTopWndClass",
                                                "ApplicationManager_DesktopShellWindow", "Windows.UI.Composition.DesktopWindowContentBridge", "tooltips_class32_never", "MSCTFIME UI", "IME",
                                                "TopLevelWindowForOverflowXamlIsland", "XamlExplorerHostIslandWindow", "ForegroundStaging", "PseudoConsoleWindow", "NarratorHelperWindow"};
    static const std::set<std::string> pops = {"#32768", "tooltips_class32", "ComboLBox", "DropDown", "Net UI Tool Window", "Xaml_WindowedPopupClass"};
    if (never.count(cls)) return NOTHING;
    if (pops.count(cls)) return POPUP;
    LONG style = GetWindowLongW(h, GWL_STYLE), ex = GetWindowLongW(h, GWL_EXSTYLE);
    if (ex & WS_EX_TRANSPARENT && ex & WS_EX_LAYERED) return NOTHING;       // shadows and other things that can't be clicked
    if ((style & WS_CAPTION) == WS_CAPTION || ex & WS_EX_APPWINDOW) return WINDOW;
    if (style & WS_POPUP && (ex & (WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW))) return POPUP;
    return WINDOW;
}

// ---------------------------------------------------------------- the agent
struct Known {
    HWND h = 0;
    Sort sort = NOTHING;
    RECT r = {};
    bool zoomed = false, resizable = true, dirty = true, force = false, open = false, hung = false;
    unsigned states = 0;
    std::string title;
    std::vector<uint32_t> was;                                  // the last picture
    int w = 0, h_ = 0;
    int asked_w = 0, asked_h = 0, tries = 0;                    // dom0's wish for a maximized window, which has to be met exactly
    int cut_w = 0, cut_h = 0, want_w = 0, want_h = 0, refused = 0;      // dom0 and Windows both insist on a size: dom0 gets its own, filled with what there is
    uint64_t due = 0, pause = 0, since = 0, feed_at = 0, asked_at = 0;
    int feed_tries = 0;
    std::unique_ptr<Feed> feed;                                 // pictures as they come, where Windows has that
};

class Desk : public Agent {
public:
    Screen &screen_;
    std::map<HWND, Known> all;
    DWORD only = 0;
    bool rescan = true;
    uint64_t scanned = 0;

    explicit Desk(Screen &s) : screen_(s) { s.agent = this; }

    // ---- windows
    bool mine(HWND h) {
        DWORD pid = 0;
        GetWindowThreadProcessId(h, &pid);
        return pid != GetCurrentProcessId() && (!only || pid == only);
    }
    HWND parent_of(HWND h, Sort s) {
        HWND o = GetWindow(h, GW_OWNER);
        for (int i = 0; o && i < 16; i++, o = GetWindow(o, GW_OWNER)) {
            auto k = all.find(o);
            if (k != all.end() && k->second.open && (s == POPUP || k->second.sort == WINDOW)) return o;
        }
        if (s != POPUP) return 0;
        DWORD tid = GetWindowThreadProcessId(h, nullptr);
        HWND last = 0;
        for (HWND p : popups) if (p != h && GetWindowThreadProcessId(p, nullptr) == tid && class_of(p) == "#32768") last = p;
        if (last && class_of(h) == "#32768") return last;       // a menu of a menu
        GUITHREADINFO g = {};
        g.cbSize = sizeof g;
        if (GetGUIThreadInfo(tid, &g))
            for (HWND c : {g.hwndMenuOwner, g.hwndActive, g.hwndFocus})
                if (c) { c = GetAncestor(c, GA_ROOT); if (all.count(c) && all[c].open && c != h) return c; }
        HWND f = GetForegroundWindow();
        return all.count(f) && all[f].open && f != h ? f : 0;
    }
    std::vector<HWND> popups;                                   // open ones, the oldest first

    static BOOL CALLBACK each(HWND h, LPARAM p) { ((std::vector<HWND> *)p)->push_back(h); return TRUE; }
    void scan() {
        rescan = false;
        scanned = now();
        if (!screen_.up()) return;
        std::vector<HWND> list;
        EnumWindows(each, (LPARAM)&list);
        std::set<HWND> there(list.begin(), list.end());
        for (auto i = all.begin(); i != all.end();) {
            HWND h = i->first;
            ++i;
            if (!there.count(h) || (!visible(h) && !IsIconic(h))) forget(h);
        }
        std::reverse(list.begin(), list.end());                 // owners lie below what they own
        for (HWND h : list) {
            if (!visible(h) || !mine(h)) continue;
            auto k = all.find(h);
            if (k == all.end()) {
                std::string cls = class_of(h);
                Sort s = sort_of(h, cls);
                if (s == NOTHING) continue;
                Known n;
                n.h = h; n.sort = s; n.since = now();
                k = all.emplace(h, std::move(n)).first;
            }
            look(k->second);
        }
    }
    void look(Known &k) {
        HWND h = k.h;
        if (IsIconic(h)) {
            if (k.open) screen_.minimize((Id)h);
            ShowWindowAsync(h, SW_SHOWNOACTIVATE);              // dom0 has it minimized; here it goes on, so that its picture is there when it comes back
            return;
        }
        RECT r = content(h, k.sort == POPUP);
        if (width(r) <= 0 || height(r) <= 0) return;
        bool moved = memcmp(&r, &k.r, sizeof r) != 0, size = width(r) != width(k.r) || height(r) != height(k.r);
        k.r = r;
        if (!k.open) { open(k); return; }
        if (k.sort == POPUP) {
            if (moved) {
                Id p = parent[h];
                auto o = all.find((HWND)p);
                if (o != all.end()) screen_.place((Id)h, r.left - o->second.r.left, r.top - o->second.r.top, width(r), height(r));
            }
        } else {
            std::string t = title_of(h);
            if (t != k.title) { k.title = t; screen_.title((Id)h, t); }
            bool z = IsZoomed(h) != 0;
            if (z != k.zoomed) {
                k.zoomed = z;
                if (z != !!(k.states & MAXIMIZED)) screen_.maximize((Id)h, z);
            }
            bool can = GetWindowLongW(h, GWL_STYLE) & WS_THICKFRAME;
            if (can != k.resizable || (!can && size)) { k.resizable = can; limits(k); }
        }
        if (size) { k.cut_w = k.cut_h = k.refused = 0; soon(k); }
        if (k.asked_w && k.resizable && (width(r) != k.asked_w || height(r) != k.asked_h) && k.tries < 4) { k.tries++; fit(k, k.asked_w, k.asked_h); }
    }
    void limits(Known &k) {
        int w = width(k.r), h = height(k.r);
        if (!k.resizable) { screen_.limits((Id)k.h, w, h, w, h); return; }
        MINMAXINFO m = {};
        DWORD_PTR res;
        RECT wr;
        GetWindowRect(k.h, &wr);
        if (SendMessageTimeoutW(k.h, WM_GETMINMAXINFO, 0, (LPARAM)&m, SMTO_ABORTIFHUNG, 50, &res))
            screen_.limits((Id)k.h, std::max(0L, m.ptMinTrackSize.x - (width(wr) - w)), std::max(0L, m.ptMinTrackSize.y - (height(wr) - h)), 0, 0);
    }
    std::map<HWND, Id> parent;
    void open(Known &k) {
        HWND h = k.h, p = parent_of(h, k.sort);
        int w = width(k.r), hh = height(k.r);
        if (k.sort == POPUP && !p && now() - k.since > 1000) k.sort = WINDOW;       // nobody's: then it's a window
        if (k.sort == POPUP) {
            if (!p || !all.count(p)) { rescan = true; return; }
            const RECT &o = all[p].r;
            std::string c = class_of(h);
            bool grab = (c == "#32768" || c == "ComboLBox") && now() - pressed < 1500;
            if (!screen_.popup((Id)h, (Id)p, k.r.left - o.left, k.r.top - o.top, w, hh, grab)) return;      // its window has no picture yet: next time
            parent[h] = (Id)p;
            popups.push_back(h);
            note("pop-up %p (%s) %dx%d on %p at %ld,%ld%s", (void *)h, c.c_str(), w, hh, (void *)p, k.r.left - o.left, k.r.top - o.top, grab ? ", takes the mouse" : "");
        } else {
            k.title = title_of(h);
            k.resizable = GetWindowLongW(h, GWL_STYLE) & WS_THICKFRAME;
            screen_.window((Id)h, (Id)p, k.title, program_of(h), w, hh);
            limits(k);
            k.zoomed = IsZoomed(h) != 0;
            if (k.zoomed) screen_.maximize((Id)h, true);
            fit(k, 0, 0);
            note("window %p (%s) %dx%d%s", (void *)h, class_of(h).c_str(), w, hh, p ? ", belongs to another one" : "");
        }
        k.open = true;
        k.dirty = true;
        k.feed_tries = 0;
        k.feed_at = now();
    }
    void forget(HWND h) {
        std::vector<HWND> on;
        for (auto &p : parent) if (p.second == (Id)h) on.push_back(p.first);
        for (HWND c : on) { if (all.count(c)) { all[c].open = false; all[c].r = {}; } parent.erase(c); popups.erase(std::remove(popups.begin(), popups.end(), c), popups.end()); }
        if (!on.empty()) rescan = true;
        screen_.close((Id)h);
        popups.erase(std::remove(popups.begin(), popups.end(), h), popups.end());
        parent.erase(h);
        if (under == h) under = 0;
        if (drag == h) drag = 0;
        all.erase(h);
    }
    Known *find(Id i) { auto k = all.find((HWND)i); return k == all.end() ? nullptr : &k->second; }

    // Windows' desktop has to reach wherever the mouse can go in a window, so a window lies wholly on it if it fits. dom0's place for it is another matter.
    void fit(Known &k, int w, int h) {                          // w, h: of what dom0 shows; 0: as it is
        RECT wr;
        GetWindowRect(k.h, &wr);
        int W = w ? w + width(wr) - width(k.r) : width(wr), H = h ? h + height(wr) - height(k.r) : height(wr);
        int left = k.r.left - wr.left, above = k.r.top - wr.top, right = wr.right - k.r.right, below = wr.bottom - k.r.bottom;
        int vx = GetSystemMetrics(SM_XVIRTUALSCREEN), vy = GetSystemMetrics(SM_YVIRTUALSCREEN), vw = GetSystemMetrics(SM_CXVIRTUALSCREEN), vh = GetSystemMetrics(SM_CYVIRTUALSCREEN);
        int x = std::max<int>(std::min<int>(wr.left, vx + vw - W + right), vx - left), y = std::max<int>(std::min<int>(wr.top, vy + vh - H + below), vy - above);
        if (x == wr.left && y == wr.top && W == width(wr) && H == height(wr)) return;
        SetWindowPos(k.h, 0, x, y, W, H, SWP_NOZORDER | SWP_NOACTIVATE | SWP_ASYNCWINDOWPOS);
        rescan = true;
    }

    // ---- what the screen says about windows
    void ready() override {
        note("the screen is there");
        all.clear(); parent.clear(); popups.clear();
        under = drag = 0;
        rescan = true;
    }
    void gone() override {
        note("the screen is gone");
        all.clear(); parent.clear(); popups.clear();
        release_all();
    }
    void sized(Id i, int w, int h, unsigned states) override {
        Known *k = find(i);
        if (!k) return;
        bool was = k->states & MAXIMIZED, is = states & MAXIMIZED;
        k->states = states;
        if (k->zoomed && was && !is) { ShowWindowAsync(k->h, SW_SHOWNOACTIVATE); k->zoomed = false; }
        if (is && !k->zoomed && k->resizable) { ShowWindowAsync(k->h, SW_SHOWMAXIMIZED); k->zoomed = true; }        // so that a title bar of its own knows
        bool other = w != width(k->r) || h != height(k->r);
        if (w != k->want_w || h != k->want_h || !other) { k->want_w = w; k->want_h = h; k->refused = k->cut_w = k->cut_h = 0; }
        else if (w && h && ++k->refused == 4) { k->cut_w = w; k->cut_h = h; note("%p stays %dx%d, dom0 wants %dx%d", (void *)i, width(k->r), height(k->r), w, h); }
        k->asked_w = is ? w : 0; k->asked_h = is ? h : 0; k->tries = 0; k->asked_at = now();
        if (w && h && is != was) fit(*k, w, h);
        else if (w && h && (w != width(k->r) || h != height(k->r)) && (k->resizable || is)) fit(*k, w, h);
        k->force = true;                                        // dom0 waits for an answer, also when Windows wants another size
        k->due = now() + 30;
    }
    void draw(Id i) override { if (Known *k = find(i)) { if (k->dirty || !k->feed) k->due = std::min(k->due, now()); } }
    void close(Id i) override { note("close %p", (void *)i); PostMessageW((HWND)i, WM_SYSCOMMAND, SC_CLOSE, 0); }
    void dismissed(Id i) override {
        note("pop-up %p dismissed", (void *)i);
        HWND h = (HWND)i;
        GUITHREADINFO g = {};
        g.cbSize = sizeof g;
        if (GetGUIThreadInfo(GetWindowThreadProcessId(h, nullptr), &g) && g.hwndMenuOwner) PostMessageW(g.hwndMenuOwner, WM_CANCELMODE, 0, 0);
        else if (HWND o = GetWindow(h, GW_OWNER)) PostMessageW(o, WM_CANCELMODE, 0, 0);
        forget(h);
        rescan = true;
    }
    void screen(int w, int h) override {                        // Windows' desktop should hold a maximized window
        if (GetSystemMetrics(SM_CXVIRTUALSCREEN) >= w && GetSystemMetrics(SM_CYVIRTUALSCREEN) >= h) return;
        DEVMODEW m = {}, best = {};
        m.dmSize = sizeof m;
        for (DWORD i = 0; EnumDisplaySettingsW(nullptr, i, &m); i++)
            if ((int)m.dmPelsWidth >= w && (int)m.dmPelsHeight >= h && m.dmBitsPerPel == 32 &&
                (!best.dmSize || m.dmPelsWidth * m.dmPelsHeight < best.dmPelsWidth * best.dmPelsHeight)) best = m;
        LONG e = best.dmSize ? ChangeDisplaySettingsW(&best, 0) : DISP_CHANGE_BADMODE;
        note("dom0's screen is %dx%d, Windows' desktop %dx%d%s", w, h, GetSystemMetrics(SM_CXVIRTUALSCREEN), GetSystemMetrics(SM_CYVIRTUALSCREEN), e ? ": stays smaller" : "");
    }

    // ---- the mouse
    HWND under = 0, drag = 0;
    double mx = 0, my = 0;
    bool move = false;
    uint64_t pressed = 0;
    LRESULT hit = HTCLIENT;
    double down_x = 0, down_y = 0;
    std::set<unsigned> buttons, keys;
    void enter(Id i) override { under = (HWND)i; raise(under); }
    void leave() override {
        flush_mouse();
        for (unsigned b : std::set<unsigned>(buttons)) click(b, false);        // dom0 took the mouse away while a button was down
        under = 0;
    }
    void raise(HWND h) {
        Known *k = find((Id)h);
        if (k && k->sort == WINDOW) SetWindowPos(h, HWND_TOP, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_ASYNCWINDOWPOS);
    }
    void motion(Id i, double x, double y) override {
        under = (HWND)i; mx = x; my = y; move = true;
        bool edge = hit == HTCAPTION || (hit >= HTLEFT && hit <= HTBOTTOMRIGHT);
        if (edge && buttons.count(0x110) && (std::abs(x - down_x) > 4 || std::abs(y - down_y) > 4)) moving(under);
    }
    POINT at() {
        Known *k = find((Id)under);
        POINT p = {0, 0};
        if (k) p = {k->r.left + (LONG)mx, k->r.top + (LONG)my};
        return p;
    }
    void aim(INPUT &in) {                                       // a click says itself where it is, so that nothing comes between the two
        POINT p = at();
        int vx = GetSystemMetrics(SM_XVIRTUALSCREEN), vy = GetSystemMetrics(SM_YVIRTUALSCREEN), vw = GetSystemMetrics(SM_CXVIRTUALSCREEN), vh = GetSystemMetrics(SM_CYVIRTUALSCREEN);
        in.type = INPUT_MOUSE;
        in.mi.dx = (LONG)(((long long)(p.x - vx) * 65536 + 32768) / vw);
        in.mi.dy = (LONG)(((long long)(p.y - vy) * 65536 + 32768) / vh);
        in.mi.dwFlags = MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK;
    }
    void flush_mouse() {
        if (!move || !find((Id)under)) return;
        move = false;
        INPUT in = {};
        aim(in);
        inject(in);
        if (Known *k = find((Id)under)) poke(*k);
    }
    void click(unsigned code, bool down) {
        static const DWORD d[] = {MOUSEEVENTF_LEFTDOWN, MOUSEEVENTF_RIGHTDOWN, MOUSEEVENTF_MIDDLEDOWN, MOUSEEVENTF_XDOWN, MOUSEEVENTF_XDOWN};
        if (code < 0x110 || code > 0x114) return;
        if (down) buttons.insert(code); else if (!buttons.erase(code)) return;
        INPUT in = {};
        in.type = INPUT_MOUSE;
        if (find((Id)under)) aim(in);
        in.mi.dwFlags |= d[code - 0x110] << (down ? 0 : 1);
        in.mi.mouseData = code == 0x113 ? XBUTTON1 : code == 0x114 ? XBUTTON2 : 0;
        inject(in);
    }
    void button(Id, unsigned code, bool down) override {
        move = true;
        flush_mouse();
        if (down) {
            pressed = now();
            POINT p = at();
            HWND there = WindowFromPoint(p);
            there = there ? GetAncestor(there, GA_ROOT) : 0;
            if (there != under && find((Id)under)) {            // something lies above it here that isn't above it in dom0
                note("click for %p would hit %p (%s): raised once more", (void *)under, (void *)there, class_of(there).c_str());
                bool top = GetWindowLongW(under, GWL_EXSTYLE) & WS_EX_TOPMOST;
                SetWindowPos(under, HWND_TOPMOST, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
                if (!top) SetWindowPos(under, HWND_NOTOPMOST, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
            }
            DWORD_PTR r = HTCLIENT;
            SendMessageTimeoutW(under, WM_NCHITTEST, 0, MAKELPARAM(p.x, p.y), SMTO_ABORTIFHUNG, 50, &r);
            hit = (LRESULT)r;
            down_x = mx; down_y = my;
        }
        click(code, down);
        if (Known *k = find((Id)under)) poke(*k);
    }
    void wheel(int down120, int right120) override {
        flush_mouse();
        for (int i = 0; i < 2; i++) {
            int v = i ? right120 : -down120;
            if (!v) continue;
            INPUT in = {};
            in.type = INPUT_MOUSE;
            in.mi.dwFlags = i ? MOUSEEVENTF_HWHEEL : MOUSEEVENTF_WHEEL;
            in.mi.mouseData = (DWORD)v;
            inject(in);
        }
        if (Known *k = find((Id)under)) poke(*k);
    }
    void inject(INPUT &in) {
        if (!SendInput(1, &in, sizeof in)) {
            note("SendInput: error %lu", GetLastError());
            if (HDESK d = OpenInputDesktop(0, FALSE, GENERIC_ALL)) SetThreadDesktop(d);
        }
    }
    void moving(HWND h) {                                       // Windows began to move or resize a window with the mouse: dom0 shall do that
        if (!buttons.count(0x110) || !find((Id)h) || find((Id)h)->sort != WINDOW) return;
        static const unsigned edge[] = {4, 8, 1, 5, 9, 2, 6, 10};       // HTLEFT to HTBOTTOMRIGHT, as Wayland has them
        note("dom0 moves %p (hit %ld)", (void *)h, (long)hit);
        click(0x110, false);
        PostMessageW(h, WM_CANCELMODE, 0, 0);
        move = false;
        if (hit >= HTLEFT && hit <= HTBOTTOMRIGHT) screen_.resize((Id)h, edge[hit - HTLEFT]);
        else screen_.drag((Id)h);
    }
    void show_cursor() {
        if (!under) return;
        CURSORINFO c = {};
        c.cbSize = sizeof c;
        if (!GetCursorInfo(&c)) return;
        static const struct { LPTSTR id; Shape s; } known[] = {
            {IDC_ARROW, SHAPE_ARROW}, {IDC_IBEAM, SHAPE_TEXT}, {IDC_WAIT, SHAPE_WAIT}, {IDC_CROSS, SHAPE_CROSS}, {IDC_HAND, SHAPE_HAND}, {IDC_HELP, SHAPE_HELP}, {IDC_NO, SHAPE_NO},
            {IDC_APPSTARTING, SHAPE_PROGRESS}, {IDC_SIZEALL, SHAPE_ALL}, {IDC_SIZENESW, SHAPE_NESW}, {IDC_SIZENWSE, SHAPE_NWSE}, {IDC_SIZENS, SHAPE_NS}, {IDC_SIZEWE, SHAPE_EW}};
        static std::map<HCURSOR, Shape> shapes;
        if (shapes.empty()) for (auto &k : known) shapes[LoadCursor(nullptr, k.id)] = k.s;
        auto s = shapes.find(c.hCursor);
        screen_.shape(!(c.flags & CURSOR_SHOWING) || !c.hCursor ? SHAPE_NONE : s == shapes.end() ? SHAPE_ARROW : s->second);
    }

    // ---- the keyboard
    void focus(Id i) override {
        if (!i) { release_all(); return; }
        Known *k = find(i);
        if (!k || k->sort != WINDOW || GetForegroundWindow() == k->h) return;
        INPUT in = {};                                          // input of our own allows the next call
        in.type = INPUT_MOUSE;
        in.mi.dwFlags = MOUSEEVENTF_MOVE;
        inject(in);
        if (!SetForegroundWindow(k->h)) {
            DWORD t = GetWindowThreadProcessId(GetForegroundWindow(), nullptr), me = GetCurrentThreadId();
            AttachThreadInput(me, t, TRUE);
            BOOL ok = SetForegroundWindow(k->h);
            AttachThreadInput(me, t, FALSE);
            if (!ok) note("the keyboard stays away from %p", (void *)k->h);
        }
        apply_layout();
    }
    void key(unsigned code, bool down, bool again) override {
        unsigned s = scancode(code);
        if (!s || (down && again && !keys.count(code)) || (!down && !keys.count(code))) return;
        if (down) { keys.insert(code); if (!again) pressed = now(); } else keys.erase(code);
        INPUT in = {};
        in.type = INPUT_KEYBOARD;
        in.ki.wScan = s & 0xff;
        in.ki.wVk = (WORD)MapVirtualKeyW(s, MAPVK_VSC_TO_VK_EX);        // Windows finds that itself, Wine doesn't
        in.ki.dwFlags = KEYEVENTF_SCANCODE | (s & 0xe000 ? KEYEVENTF_EXTENDEDKEY : 0) | (down ? 0 : KEYEVENTF_KEYUP);
        inject(in);
        for (auto &k : all) if (k.second.open) poke(k.second);
    }
    void release_all() {
        for (unsigned c : std::set<unsigned>(keys)) key(c, false, false);
        for (unsigned b : std::set<unsigned>(buttons)) click(b, false);
    }
    std::vector<std::wstring> klids;                            // Windows' names for the keyboard's layouts
    unsigned group = 0;
    std::wstring applied;
    void locks(bool, bool, unsigned g) override { if (g != group) { group = g; apply_layout(); } }
    void layout(const std::string &keymap) override { klids = layouts(keymap); apply_layout(); }
    void apply_layout() {
        if (klids.empty()) return;
        std::wstring k = klids[group < klids.size() ? group : 0];
        HWND f = GetForegroundWindow();
        if (k.empty() || !f) return;
        if (k != applied) { applied = k; note("the keyboard's layout is %s", utf8(k.c_str()).c_str()); }
        HKL l = LoadKeyboardLayoutW(k.c_str(), KLF_NOTELLSHELL | KLF_SUBSTITUTE_OK);
        if (l && GetKeyboardLayout(GetWindowThreadProcessId(f, nullptr)) != l) PostMessageW(f, WM_INPUTLANGCHANGEREQUEST, 0, (LPARAM)l);
    }

    // ---- pictures
    void soon(Known &k) { k.dirty = true; k.pause = 0; k.due = now(); }
    void poke(Known &k) { k.pause = 0; if (!k.feed) k.due = std::min(k.due, now() + 15); }
    void picture(Known &k) {
        Id i = (Id)k.h;
        if (!k.open || !screen_.wants(i)) return;               // hidden or busy: draw() comes when it isn't any more
        uint64_t t = now();
        if (!k.feed && k.feed_tries < 5 && t >= k.feed_at) {     // a window that has just come isn't always known there yet
            k.feed = Feed::open(k.h, (HANDLE)screen_.event());
            k.feed_at = t + (60 << k.feed_tries++);
        }
        if (k.feed ? !(k.feed->fresh() || k.force || k.dirty) || (k.force && t < k.due) : t < k.due) return;
        RECT r = content(k.h, k.sort == POPUP);
        int w = width(r), h = height(r);
        if (k.asked_w && k.resizable && k.tries < 4 && (w != k.asked_w || h != k.asked_h) && t < k.asked_at + 500) { k.due = t + 10; rescan = true; return; }      // on its way to dom0's size
        if (w <= 0 || h <= 0 || IsIconic(k.h) || IsHungAppWindow(k.h)) { k.due = t + 250; return; }
        bool same = !k.was.empty();
        std::vector<uint32_t> is;
        Box b;
        if (!(k.feed && k.feed->take(r, &is)) && !((!k.feed || k.was.empty() || k.force) && paint(k.h, r, &is))) { k.due = t + 50; return; }     // dom0 doesn't wait for a feed
        if (k.cut_w) {
            std::vector<uint32_t> c((size_t)k.cut_w * k.cut_h, 0xff000000);
            for (int y = 0; y < std::min(h, k.cut_h); y++) memcpy(&c[(size_t)y * k.cut_w], &is[(size_t)y * w], (size_t)std::min(w, k.cut_w) * 4);
            is.swap(c);
            w = k.cut_w; h = k.cut_h;
        }
        if (same && w == k.w && h == k.h_) {
            for (int y = 0; y < h; y++) {
                const uint32_t *p = &is[(size_t)y * w], *q = &k.was[(size_t)y * w];
                if (!memcmp(p, q, (size_t)w * 4)) continue;
                int x0 = 0, x1 = w;
                while (p[x0] == q[x0]) x0++;
                while (p[x1 - 1] == q[x1 - 1]) x1--;
                b.add({x0, y, x1, y + 1});
            }
        } else b = {0, 0, w, h};
        if (b.empty() && !k.force) {                            // without a feed it's looked at less and less often, until something happens
            k.dirty = false;
            k.pause = std::min<uint64_t>(k.pause ? k.pause * 2 : 16, 500);
            k.due = t + k.pause;
            return;
        }
        k.was.swap(is);
        k.w = w; k.h_ = h; k.r = r;
        screen_.changed(i, b);
        if (!screen_.picture(i, (const uint8_t *)k.was.data(), (size_t)w * 4, w, h)) { k.due = t + 15; return; }
        k.dirty = k.force = false;
        k.pause = 0;
        k.due = t + 15;
        pictures++;
    }
    unsigned pictures = 0;

    void once() {                                               // everything that is due
        flush_mouse();
        uint64_t t = now();
        if (rescan ? t - scanned >= 10 : t - scanned >= 500) scan();
        for (auto &k : all) picture(k.second);
        show_cursor();
        screen_.tick(t);
        screen_.flush();
    }
    DWORD rest() {                                              // how long there is nothing to do
        uint64_t t = now(), at = t + (rescan ? 10 : 200);
        for (auto &k : all) if (k.second.open && (!k.second.feed || k.second.force) && screen_.wants((Id)k.first)) at = std::min(at, std::max(k.second.due, t));
        if (!keys.empty() || under) at = std::min<uint64_t>(at, t + 30);
        return (DWORD)(at > t ? at - t : 0);
    }
};
static Desk *g_desk;

static void CALLBACK happened(HWINEVENTHOOK, DWORD e, HWND h, LONG object, LONG child, DWORD, DWORD) {
    if (!g_desk || !h) return;
    if (e == EVENT_SYSTEM_MOVESIZESTART) { g_desk->moving(h); return; }
    if (object == OBJID_CURSOR || (object != OBJID_WINDOW && e != EVENT_SYSTEM_FOREGROUND)) return;
    if (child != CHILDID_SELF) return;
    auto k = g_desk->all.find(h);
    if (k != g_desk->all.end() || GetAncestor(h, GA_ROOT) == h || e == EVENT_OBJECT_DESTROY) g_desk->rescan = true;
    if (k == g_desk->all.end()) { HWND r = GetAncestor(h, GA_ROOT); k = g_desk->all.find(r); }
    if (k != g_desk->all.end()) g_desk->poke(k->second);
}

static void serve(Desk &d) {
    uint64_t told = now();
    for (;;) {
        d.screen_.pump();
        d.once();
        if (now() - told > 10000) {
            note("%u pictures in 10 s, %zu windows", d.pictures, d.all.size());
            for (auto &k : d.all)
                note("  %p %s: due in %lld, %s%s%s", (void *)k.first, k.second.open ? "open" : "new", (long long)(k.second.due - now()), d.screen_.state((Id)k.first).c_str(),
                     k.second.dirty ? ", dirty" : "", k.second.force ? ", forced" : "");
            d.pictures = 0;
            told = now();
        }
        HANDLE e = (HANDLE)d.screen_.event();
        MsgWaitForMultipleObjects(1, &e, FALSE, d.rest(), QS_ALLINPUT);
        MSG msg;
        while (PeekMessageW(&msg, nullptr, 0, 0, PM_REMOVE)) { TranslateMessage(&msg); DispatchMessageW(&msg); }
    }
}

int main(int n, char **v) {
    int port = 0;
    DWORD only = 0;
    std::string layout;
    for (int i = 1; i < n; i++) {
        std::string a = v[i];
        if (a == "--tcp" && i + 1 < n) port = atoi(v[++i]);
        else if (a == "--only" && i + 1 < n) only = strtoul(v[++i], nullptr, 10);
        else if (a == "--layout" && i + 1 < n) layout = v[++i];
        else if (a == "--log" && i + 1 < n) { if (FILE *f = fopen(v[++i], "a")) g_log = f; }
        else { fprintf(stderr, "wl-agent: what is %s?\n", v[i]); return 2; }
    }
    typedef BOOL(WINAPI * Aware)(HANDLE);
    if (Aware a = (Aware)(void *)GetProcAddress(GetModuleHandleW(L"user32"), "SetProcessDpiAwarenessContext")) a((HANDLE)-4);     // places in real pixels, on every screen
    SetPriorityClass(GetCurrentProcess(), ABOVE_NORMAL_PRIORITY_CLASS);
    for (auto r : {std::pair<DWORD, DWORD>{EVENT_SYSTEM_FOREGROUND, EVENT_SYSTEM_MINIMIZEEND}, {EVENT_OBJECT_CREATE, EVENT_OBJECT_HIDE}, {EVENT_OBJECT_LOCATIONCHANGE, EVENT_OBJECT_NAMECHANGE},
                   {EVENT_OBJECT_CLOAKED, EVENT_OBJECT_UNCLOAKED}})
        SetWinEventHook(r.first, r.second, nullptr, happened, 0, 0, WINEVENT_OUTOFCONTEXT | WINEVENT_SKIPOWNPROCESS);
    try {
        Pipe *pipe;
        Grants *grants;
#ifdef WITH_VCHAN
        if (!port) { pipe = vchan_pipe(); grants = vchan_grants(); if (layout.empty()) layout = vchan_layout(); } else
#endif
        if (port) { pipe = tcp_pipe(port); grants = tcp_grants(*pipe); }
        else { fprintf(stderr, "wl-agent: built without vchan, so --tcp PORT\n"); return 2; }
        Guid screen(*pipe, *grants, layout);
        Desk d(screen);
        d.only = only;
        g_desk = &d;
        for (;;) {                                              // a new daemon after each logout in dom0
            note("waiting for dom0");
            try {
                if (!screen.connect()) break;
                serve(d);
            } catch (Broken &e) { note("%s", e.what()); }
        }
    } catch (std::exception &e) {
        note("the end: %s", e.what());
    }
    return 1;
}
