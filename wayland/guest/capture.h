// capture.h: a window's picture. Two ways: paint() asks the program to paint itself (PrintWindow), and works everywhere; Feed gets each new picture from
// Windows as it comes (Windows.Graphics.Capture, capture-wgc.cpp).
// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once
#include <windows.h>
#include <stdint.h>
#include <memory>
#include <vector>

struct Feed {
    virtual ~Feed() {}
    virtual bool fresh() = 0;                                   // something new since take()
    virtual bool take(const RECT &part, std::vector<uint32_t> *out) = 0;    // of the desktop, the part that is wanted; false: nothing yet
    static std::unique_ptr<Feed> open(HWND h, HANDLE wake);     // null: Windows can't
};
bool paint(HWND h, const RECT &part, std::vector<uint32_t> *out);
void note(const char *f, ...);
