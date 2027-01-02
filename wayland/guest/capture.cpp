// capture.cpp: PrintWindow, see capture.h.
// SPDX-License-Identifier: GPL-2.0-or-later
#include "capture.h"
#include <string.h>

bool paint(HWND h, const RECT &part, std::vector<uint32_t> *out) {
    RECT wr;
    if (!GetWindowRect(h, &wr)) return false;
    int W = wr.right - wr.left, H = wr.bottom - wr.top, w = part.right - part.left, hh = part.bottom - part.top, x = part.left - wr.left, y = part.top - wr.top;
    if (W <= 0 || H <= 0 || x < 0 || y < 0 || x + w > W || y + hh > H) return false;
    BITMAPINFO bi = {};
    bi.bmiHeader.biSize = sizeof bi.bmiHeader;
    bi.bmiHeader.biWidth = W;
    bi.bmiHeader.biHeight = -H;
    bi.bmiHeader.biPlanes = 1;
    bi.bmiHeader.biBitCount = 32;
    void *bits = nullptr;
    HDC dc = CreateCompatibleDC(nullptr);
    HBITMAP bm = CreateDIBSection(nullptr, &bi, DIB_RGB_COLORS, &bits, nullptr, 0);
    bool ok = false;
    if (dc && bm) {
        HGDIOBJ old = SelectObject(dc, bm);
        static bool wine = GetProcAddress(GetModuleHandleW(L"ntdll"), "wine_get_version") != nullptr;
        if (wine) {                                             // in tests: Wine's PrintWindow can't reach other programs, so this is what the screen shows there
            HDC s = GetDC(nullptr);
            int l = wr.left < 0 ? -wr.left : 0, a = wr.top < 0 ? -wr.top : 0;
            ok = BitBlt(dc, l, a, W - l, H - a, s, wr.left + l, wr.top + a, SRCCOPY);      // all black with a place outside the screen
            ReleaseDC(nullptr, s);
        } else ok = PrintWindow(h, dc, 2 /* PW_RENDERFULLCONTENT */);
        GdiFlush();
        if (ok) {
            out->resize((size_t)w * hh);
            for (int i = 0; i < hh; i++) memcpy(&(*out)[(size_t)i * w], (uint32_t *)bits + (size_t)(y + i) * W + x, (size_t)w * 4);
        }
        SelectObject(dc, old);
    }
    if (bm) DeleteObject(bm);
    if (dc) DeleteDC(dc);
    return ok;
}
#ifndef WITH_WGC
std::unique_ptr<Feed> Feed::open(HWND, HANDLE) { return nullptr; }
#endif
