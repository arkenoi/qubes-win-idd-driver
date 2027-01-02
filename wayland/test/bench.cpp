// bench.cpp: a window whose picture says which frame it shows, to measure from dom0 how soon and how often a picture arrives. bench.exe LOGFILE
// From the left at the top of its contents: 16 pixels of magenta (where they begin, the contents begin), 16 blocks of 8 pixels with the frame's number, white for 1, a
// block of 16 that turns black or white with each key or click. Key 1: a small part moves, 2: all of it, as when a page scrolls, 0: nothing. 60 frames in a second.
// SPDX-License-Identifier: GPL-2.0-or-later
#define _WIN32_WINNT 0x0A00
#include <windows.h>
#include <windowsx.h>
#include <mmsystem.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

static FILE *out;
static HWND win;
static HDC mem;
static uint32_t *px;
static int W, H, mode, echo;
static unsigned frame, first, drawn;
static LARGE_INTEGER hz, began, next;
#define SAY(...) (fprintf(out, __VA_ARGS__), fputc('\n', out), fflush(out))

static void box(int x0, int y0, int x1, int y1, uint32_t c) {
    for (int y = y0 < 0 ? 0 : y0; y < y1 && y < H; y++) for (int x = x0 < 0 ? 0 : x0; x < x1 && x < W; x++) px[y * W + x] = c;
}
static uint32_t page(int x, int y) {                            // lines of something like text
    int l = y / 18, c = x / 9;
    if (y % 18 > 12 || x % 9 > 6 || (c * 7919 + l * 104729) % 7 == 0 || c > 40 + l * 31 % 90) return 0xf8f8f8;
    return ((x * 31 + y * 17) ^ (c * 13 + l * 7)) & 4 ? 0x202020 : 0xf8f8f8;
}
static void marks() {
    box(0, 0, 16, 16, 0xff00ff);
    for (int i = 0; i < 16; i++) box(16 + i * 8, 0, 24 + i * 8, 16, frame >> i & 1 ? 0xffffff : 0);
    box(144, 0, 160, 16, echo ? 0xffffff : 0);
    box(W - 16, H - 16, W, H, 0x0000c8);
}
static void show(int x, int y, int w, int h) { HDC d = GetDC(win); BitBlt(d, x, y, w, h, mem, x, y, SRCCOPY); ReleaseDC(win, d); GdiFlush(); }
static void all() {
    for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) px[y * W + x] = page(x, y + (mode == 2 ? frame * 3 : 0));
    marks();
    show(0, 0, W, H);
}
static void resize(int w, int h) {
    if (w < 1 || h < 1) return;
    BITMAPINFO b = {};
    b.bmiHeader.biSize = sizeof b.bmiHeader;
    b.bmiHeader.biWidth = w; b.bmiHeader.biHeight = -h; b.bmiHeader.biPlanes = 1; b.bmiHeader.biBitCount = 32;
    HBITMAP n = CreateDIBSection(nullptr, &b, DIB_RGB_COLORS, (void **)&px, nullptr, 0);
    DeleteObject(SelectObject(mem, n));
    W = w; H = h;
    all();
}
static void hit() { echo = !echo; marks(); show(0, 0, 160, 16); }
static LRESULT CALLBACK proc(HWND h, UINT m, WPARAM w, LPARAM l) {
    switch (m) {
    case WM_SIZE: resize(LOWORD(l), HIWORD(l)); return 0;
    case WM_PAINT: { PAINTSTRUCT p; BitBlt(BeginPaint(h, &p), 0, 0, W, H, mem, 0, 0, SRCCOPY); EndPaint(h, &p); return 0; }
    case WM_ERASEBKGND: return 1;
    case WM_LBUTTONDOWN: hit(); SAY("down %d %d", GET_X_LPARAM(l), GET_Y_LPARAM(l)); return 0;
    case WM_MOUSEWHEEL: SAY("wheel %d", GET_WHEEL_DELTA_WPARAM(w)); return 0;
    case WM_KEYDOWN:
        if (w >= '0' && w <= '2') {
            LARGE_INTEGER t;
            QueryPerformanceCounter(&t);
            if (mode) SAY("mode %d frames %u drawn %u seconds %.2f", mode, frame - first, drawn, double(t.QuadPart - began.QuadPart) / hz.QuadPart);
            mode = (int)w - '0';
            began = next = t;
            first = frame; drawn = 0;
            SAY("mode %d", mode);
        } else if (!(l & 1 << 30)) hit();
        return 0;
    case WM_RBUTTONUP: {
        HMENU menu = CreatePopupMenu();
        for (const wchar_t *s = L"ABCDEFGH"; *s; s++) { wchar_t t[] = {*s, L' ', L'i', L't', L'e', L'm', 0}; AppendMenuW(menu, MF_STRING, *s, t); }
        POINT p = {GET_X_LPARAM(l), GET_Y_LPARAM(l)};
        ClientToScreen(h, &p);
        TrackPopupMenu(menu, TPM_RETURNCMD, p.x, p.y, 0, h, nullptr);
        DestroyMenu(menu);
        return 0;
    }
    case WM_DESTROY: PostQuitMessage(0); return 0;
    }
    return DefWindowProcW(h, m, w, l);
}
int main(int, char **v) {
    out = fopen(v[1], "w");
    SetProcessDPIAware();
    timeBeginPeriod(1);
    QueryPerformanceFrequency(&hz);
    mem = CreateCompatibleDC(nullptr);
    WNDCLASSW c = {};
    c.lpfnWndProc = proc;
    c.hInstance = GetModuleHandleW(nullptr);
    c.lpszClassName = L"wl-bench";
    c.hCursor = LoadCursor(nullptr, IDC_ARROW);
    RegisterClassW(&c);
    win = CreateWindowExW(0, c.lpszClassName, L"QWTW bench", WS_OVERLAPPEDWINDOW, 120, 90, 1016, 739, nullptr, nullptr, c.hInstance, nullptr);
    ShowWindow(win, SW_SHOWNORMAL);
    SetForegroundWindow(win);
    SAY("open %d %d", W, H);
    for (;;) {
        MSG m;
        while (PeekMessageW(&m, nullptr, 0, 0, PM_REMOVE)) { if (m.message == WM_QUIT) return 0; DispatchMessageW(&m); }
        if (!mode) { WaitMessage(); continue; }
        LARGE_INTEGER t;
        QueryPerformanceCounter(&t);
        if (t.QuadPart < next.QuadPart) { MsgWaitForMultipleObjects(0, nullptr, FALSE, (DWORD)((next.QuadPart - t.QuadPart) * 1000 / hz.QuadPart) + 1, QS_ALLINPUT); continue; }
        while (next.QuadPart <= t.QuadPart) { next.QuadPart += hz.QuadPart / 60; frame++; }      // what there was no time for is left out, its number, too
        drawn++;
        if (mode == 2) all();
        else { marks(); box(40, 60 + frame % 64, 72, 92 + frame % 64, frame * 2654435761u >> 8); show(0, 0, 160, 16); show(40, 60, 32, 96); }
    }
}
