// keys.h: from Linux' names of keys, and XKB's names of layouts, to Windows'.
// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once
#include <string>
#include <vector>
#include "../../agent/gui-agent/kbdlayout-map.h"                // generated; the same table as today's agent

static unsigned scancode(unsigned k) {                          // 0xe0xx: an extended one; 0: no such key
    static const struct { unsigned char k; unsigned short s; } more[] = {
        {86, 0x56}, {87, 0x57}, {88, 0x58}, {89, 0x73}, {92, 0x79}, {93, 0x70}, {94, 0x7b}, {96, 0xe01c}, {97, 0xe01d}, {98, 0xe035}, {99, 0xe037}, {100, 0xe038}, {102, 0xe047},
        {103, 0xe048}, {104, 0xe049}, {105, 0xe04b}, {106, 0xe04d}, {107, 0xe04f}, {108, 0xe050}, {109, 0xe051}, {110, 0xe052}, {111, 0xe053}, {113, 0xe020}, {114, 0xe02e},
        {115, 0xe030}, {117, 0x59}, {119, 0x45}, {121, 0x7e}, {124, 0x7d}, {125, 0xe05b}, {126, 0xe05c}, {127, 0xe05d}, {140, 0xe021}, {158, 0xe06a}, {159, 0xe069},
        {163, 0xe019}, {164, 0xe022}, {165, 0xe010}, {166, 0xe024}};
    if (k == 69) return 0xe045;                                 // NumLock; without the mark Windows takes it for Pause
    if (k >= 1 && k <= 83) return k;
    for (auto &m : more) if (m.k == k) return m.s;
    return 0;
}

// The name of the symbols in a keymap of libxkbcommon says which layouts it was made of: "pc_de(nodeadkeys)_us_2_inet(evdev)". An entry may be empty: unknown.
static std::vector<std::wstring> layouts(const std::string &keymap) {
    std::vector<std::wstring> out;
    size_t a = keymap.find("xkb_symbols \""), b = a == std::string::npos ? a : keymap.find('"', a + 13);
    if (b == std::string::npos && keymap.size() > 200) return out;
    std::string s = b == std::string::npos ? keymap : keymap.substr(a + 13, b - a - 13), part;      // or the short name by itself
    std::vector<std::string> parts;
    int deep = 0;
    for (char c : s + "+") {
        if ((c == '_' || c == '+' || c == ':') && !deep) { if (!part.empty()) parts.push_back(part); part.clear(); continue; }
        deep += c == '(' ? 1 : c == ')' ? -1 : 0;
        part += c;
    }
    for (auto &p : parts) {
        size_t o = p.find('(');
        std::string l = p.substr(0, o), v = o == std::string::npos ? "" : p.substr(o + 1, p.size() - o - 2);
        if (l == "pc" || (l.size() == 1 && isdigit((unsigned char)l[0]))) continue;
        if (l == "inet" || l == "compose" || l == "terminate" || l == "level3" || l == "ctrl" || l == "capslock" || l == "group" || l == "eurosign") break;
        if (v == "basic" || (l == "us" && v == "us")) v = "";
        std::wstring k;
        for (auto &e : g_KlMap) if (l == e.layout && (v == e.variant || (k.empty() && !*e.variant))) k = e.klid;
        out.push_back(k);
    }
    return out;
}
