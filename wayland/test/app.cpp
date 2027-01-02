// app.cpp: a Windows program to look at and to click on, for run.sh. It writes down all that reaches it: app.exe LOGFILE
// SPDX-License-Identifier: GPL-2.0-or-later
#define _WIN32_WINNT 0x0A00
#include <windows.h>
#include <windowsx.h>
#include <commctrl.h>
#include <stdarg.h>
#include <stdio.h>
#include <initializer_list>

static FILE *out;
static HWND edit, combo, own;
static int ticks;
static void say(const char *f, ...) {
    va_list a;
    va_start(a, f);
    vfprintf(out, f, a);
    va_end(a);
    fputc('\n', out);
    fflush(out);
}
static WNDPROC edit_was;
static LRESULT CALLBACK in_edit(HWND h, UINT m, WPARAM w, LPARAM l) {
    if (m == WM_CHAR) say("char %u", (unsigned)w);
    if (m == WM_KEYDOWN) say("key %u", (unsigned)w);
    return CallWindowProcW(edit_was, h, m, w, l);
}
static LRESULT CALLBACK proc(HWND h, UINT m, WPARAM w, LPARAM l) {
    switch (m) {
    case WM_PAINT: {
        PAINTSTRUCT p;
        RECT r;
        HDC d = BeginPaint(h, &p);
        GetClientRect(h, &r);
        HBRUSH c[] = {CreateSolidBrush(RGB(240, 240, 240)), CreateSolidBrush(RGB(0, 160, 0)), CreateSolidBrush(RGB(0, 0, 200)), CreateSolidBrush(RGB(255, 0, 255))};
        FillRect(d, &r, c[0]);
        RECT a = {r.right - 20, r.bottom - 20, r.right, r.bottom}, g = {20, 120, 120, 220}, t = {140, 120, 140 + ticks % 200, 140};
        FillRect(d, &g, c[1]);
        FillRect(d, &a, c[2]);                                  // the corner: shows that the size is right
        FillRect(d, &t, c[3]);
        RECT own = {340, 210, 540, 250};                        // behaves like a title bar
        DrawTextW(d, L"drag me", -1, &own, DT_CENTER | DT_VCENTER | DT_SINGLELINE);
        for (HBRUSH b : c) DeleteObject(b);
        EndPaint(h, &p);
        return 0;
    }
    case WM_ERASEBKGND: return 1;
    case WM_NCHITTEST: {
        POINT p = {GET_X_LPARAM(l), GET_Y_LPARAM(l)};
        ScreenToClient(h, &p);
        if (p.x >= 340 && p.x < 540 && p.y >= 210 && p.y < 250) return HTCAPTION;
        break;
    }
    case WM_TIMER: ticks += 5; { RECT t = {140, 120, 340, 140}; InvalidateRect(h, &t, FALSE); } return 0;
    case WM_SIZE: if (h != own) say("size %d %d %d", LOWORD(l), HIWORD(l), (int)w); InvalidateRect(h, nullptr, FALSE); return 0;
    case WM_LBUTTONDOWN: say("down %d %d", GET_X_LPARAM(l), GET_Y_LPARAM(l)); SetFocus(h); return 0;
    case WM_LBUTTONUP: say("up %d %d", GET_X_LPARAM(l), GET_Y_LPARAM(l)); return 0;
    case WM_LBUTTONDBLCLK: say("double"); return 0;
    case WM_MOUSEMOVE: say("move %d %d", GET_X_LPARAM(l), GET_Y_LPARAM(l)); return 0;
    case WM_MOUSEWHEEL: say("wheel %d", GET_WHEEL_DELTA_WPARAM(w)); return 0;
    case WM_SETCURSOR: if (LOWORD(l) == HTCLIENT && (HWND)w == h) { SetCursor(LoadCursor(nullptr, IDC_CROSS)); return TRUE; } break;
    case WM_RBUTTONUP: {
        HMENU menu = CreatePopupMenu(), sub = CreatePopupMenu();
        AppendMenuW(sub, MF_STRING, 21, L"Inner one");
        AppendMenuW(sub, MF_STRING, 22, L"Inner two");
        AppendMenuW(menu, MF_STRING, 11, L"First");
        AppendMenuW(menu, MF_STRING, 12, L"Second");
        AppendMenuW(menu, MF_POPUP, (UINT_PTR)sub, L"More of them");
        POINT p = {GET_X_LPARAM(l), GET_Y_LPARAM(l)};
        ClientToScreen(h, &p);
        int r = TrackPopupMenu(menu, TPM_RETURNCMD, p.x, p.y, 0, h, nullptr);
        say("menu %d", r);
        DestroyMenu(menu);
        return 0;
    }
    case WM_COMMAND:
        if (LOWORD(w) == 1 && HIWORD(w) == BN_CLICKED) say("button");
        if (LOWORD(w) == 31) { say("dialog %d", MessageBoxW(h, L"A window of its own, which belongs to the first.", L"A question", MB_OKCANCEL)); }
        if (LOWORD(w) == 32) SendMessageW(h, WM_CLOSE, 0, 0);
        if (LOWORD(w) == 2 && HIWORD(w) == CBN_SELCHANGE) say("chosen %d", (int)SendMessageW(combo, CB_GETCURSEL, 0, 0));
        return 0;
    case WM_ACTIVATE: say("active %d", LOWORD(w)); return 0;
    case WM_CLOSE: say("close"); DestroyWindow(h); return 0;
    case WM_DESTROY: if (h != own) PostQuitMessage(0); return 0;
    }
    return DefWindowProcW(h, m, w, l);
}
int main(int, char **v) {
    out = fopen(v[1], "w");
    typedef BOOL(WINAPI * Aware)(HANDLE);
    if (Aware a = (Aware)(void *)GetProcAddress(GetModuleHandleW(L"user32"), "SetProcessDpiAwarenessContext")) a((HANDLE)-4);
    InitCommonControls();
    WNDCLASSW c = {};
    c.lpfnWndProc = proc;
    c.style = CS_DBLCLKS;
    c.hInstance = GetModuleHandleW(nullptr);
    c.lpszClassName = L"wl-test";
    c.hCursor = LoadCursor(nullptr, IDC_ARROW);
    RegisterClassW(&c);
    HMENU bar = CreateMenu(), file = CreatePopupMenu();
    AppendMenuW(file, MF_STRING, 31, L"Ask");
    AppendMenuW(file, MF_STRING, 32, L"Quit");
    AppendMenuW(bar, MF_POPUP, (UINT_PTR)file, L"File");
    HWND h = CreateWindowExW(0, c.lpszClassName, L"Hello from Windows", WS_OVERLAPPEDWINDOW | WS_CLIPCHILDREN, 100, 80, 560, 400, nullptr, bar, c.hInstance, nullptr);
    edit = CreateWindowExW(WS_EX_CLIENTEDGE, L"EDIT", L"", WS_CHILD | WS_VISIBLE | ES_AUTOHSCROLL, 20, 20, 300, 28, h, nullptr, c.hInstance, nullptr);
    edit_was = (WNDPROC)SetWindowLongPtrW(edit, GWLP_WNDPROC, (LONG_PTR)in_edit);
    HWND b = CreateWindowExW(0, L"BUTTON", L"Press", WS_CHILD | WS_VISIBLE, 340, 20, 90, 28, h, (HMENU)1, c.hInstance, nullptr);
    combo = CreateWindowExW(0, L"COMBOBOX", L"", WS_CHILD | WS_VISIBLE | CBS_DROPDOWNLIST, 20, 64, 200, 200, h, (HMENU)2, c.hInstance, nullptr);
    for (const wchar_t *s : {L"one", L"two", L"three"}) SendMessageW(combo, CB_ADDSTRING, 0, (LPARAM)s);
    HWND tip = CreateWindowExW(WS_EX_TOPMOST, TOOLTIPS_CLASSW, nullptr, WS_POPUP | TTS_ALWAYSTIP, 0, 0, 0, 0, h, nullptr, c.hInstance, nullptr);
    TTTOOLINFOW t = {};
    t.cbSize = TTTOOLINFOW_V1_SIZE;
    t.uFlags = TTF_IDISHWND | TTF_SUBCLASS;
    t.hwnd = h;
    t.uId = (UINT_PTR)b;
    t.lpszText = (wchar_t *)L"What the button is for";
    SendMessageW(tip, TTM_ADDTOOLW, 0, (LPARAM)&t);
    ShowWindow(h, SW_SHOW);
    SetTimer(h, 1, 100, nullptr);
    say("open");
    MSG m;
    while (GetMessageW(&m, nullptr, 0, 0) > 0) { TranslateMessage(&m); DispatchMessageW(&m); }
    say("ended");
    return 0;
}
