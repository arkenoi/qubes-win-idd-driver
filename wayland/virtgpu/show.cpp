// show: draws a window through virtio-gpu, without the agent and without a display driver. The first thing to run on a new host.
//   show look|draw [SECONDS] pretend PORT DIR | windows ADDRESS [PORT] | raw ADDRESS
//   show store PATH        (Windows) what the qube sees in xenstore
// look: only what the device says about itself. draw: a window, a pop-up on it, and how fast that was. The last line starts with SHOW.
// SPDX-License-Identifier: GPL-2.0-or-later
#include "channel.h"
#include "hw.h"
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <algorithm>
#include <chrono>

void note(const char *f, ...) { va_list a; va_start(a, f); vprintf(f, a); va_end(a); printf("\n"); fflush(stdout); }
static double now() { return std::chrono::duration<double>(std::chrono::steady_clock::now().time_since_epoch()).count(); }

struct Show : Agent {
    Wayland *to = nullptr;
    int w = 640, h = 400, frames = 0;
    bool due = false, closed = false, over = false, pop_shown = false;
    double first = 0, began = now(), busy = 0;
    std::vector<uint32_t> pic;
    void ready() override { note("connected after %.0f ms", 1000 * (now() - began)); to->window(1, 0, "virtio-gpu, from a program", "show", w, h); }
    void gone() override { over = true; }
    void sized(Id, int nw, int nh, unsigned) override { if (nw && nh && (nw != w || nh != h)) { note("new size %dx%d", nw, nh); w = nw; h = nh; } }
    void draw(Id i) override { if (i == 1) due = true; else if (!pop_shown) { paint(2, 200, 120); pop_shown = true; } }
    void close(Id) override { closed = true; }
    void dismissed(Id i) override { note("the pop-up was dismissed"); to->close(i); }
    void screen(int sw, int sh) override { note("dom0's screen: %dx%d", sw, sh); }
    void enter(Id) override {}
    void leave() override {}
    void motion(Id, double, double) override {}
    void button(Id, unsigned c, bool d) override { note("button %u %s", c, d ? "down" : "up"); }
    void wheel(int, int) override {}
    void focus(Id) override {}
    void key(unsigned c, bool d, bool) override { note("key %u %s", c, d ? "down" : "up"); }
    void locks(bool, bool, unsigned) override {}
    void layout(const std::string &) override {}
    void paint(Id i, int pw, int ph) {
        pic.resize((size_t)pw * ph);
        int bar = frames * 4 % pw;
        for (int y = 0; y < ph; y++) for (int x = 0; x < pw; x++) {
            uint32_t c = i == 2 ? 0x2040c0 : x >= bar && x < bar + 20 ? 0x00a000 : (x / 40 + y / 40) % 2 ? 0xe0e0e0 : 0x808080;
            if (x < 4 || y < 4 || x >= pw - 4 || y >= ph - 4) c = 0xff0000;          // all four edges have to be seen
            pic[(size_t)y * pw + x] = c;
        }
        to->changed(i, {0, 0, pw, ph});
        double a = now();
        bool ok = to->picture(i, (const uint8_t *)pic.data(), (size_t)pw * 4, pw, ph);
        busy += now() - a;
        if (ok && i == 1 && !frames++) { first = now(); note("the first picture left after %.0f ms", 1000 * (first - began)); }
    }
};

int main(int n, char **a) {
    int i = 1;
    std::string what = i < n ? a[i++] : "";
#ifdef _WIN32
    if (what == "store" && i < n) try { store(a[i]); return 0; } catch (const std::exception &e) { printf("SHOW FAILED: %s\n", e.what()); return 1; }
#endif
    double seconds = i < n && atof(a[i]) > 0 ? atof(a[i++]) : 5;
    std::string kind = i < n ? a[i++] : "";
    try {
        Hardware *hw = nullptr;
        if (kind == "pretend" && i + 1 < n) hw = pretend(atoi(a[i]), a[i + 1]);
#ifdef _WIN32
        if (kind == "windows" && i < n) hw = windows(strtoull(a[i], nullptr, 0), i + 1 < n ? (uint32_t)strtoul(a[i + 1], nullptr, 0) : 0);
#else
        if (kind == "raw" && i < n) hw = linux_raw(strtoull(a[i], nullptr, 0), 0);
#endif
        if (!hw || (what != "look" && what != "draw")) { printf("show look|draw [SECONDS] pretend PORT DIR | windows ADDRESS [PORT] | raw ADDRESS\n"); return 2; }
        Gpu gpu(*hw);
        if (what == "look") {
            gpu.start();
            note("features offered 0x%llx, taken 0x%llx, %u places in the queue, blobs up to %zu MiB", (unsigned long long)gpu.offered(), (unsigned long long)gpu.agreed(), gpu.places(), gpu.blob_most() >> 20);
            for (auto &c : gpu.caps()) {
                std::string s;
                auto b = gpu.cap(c);
                for (size_t k = 0; k + 4 <= b.size() && k < 64; k += 4) { uint32_t v; memcpy(&v, &b[k], 4); char t[12]; snprintf(t, sizeof t, " %x", v); s += t; }
                note("cap set %u, version %u, %u bytes:%s", c.id, c.version, c.size, s.c_str());
            }
            gpu.stop();
            printf("SHOW LOOKED\n");
            return 0;
        }
        Pictures pictures(gpu);
        Channel channel(gpu, pictures);
        Wayland screen(channel, pictures);
        Show s;
        s.to = &screen;
        screen.agent = &s;
        screen.connect();
        for (double end = now() + seconds; now() < end && !s.closed && !s.over;) {
            screen.pump();
            if (s.due && screen.wants(1)) { s.due = false; s.paint(1, s.w, s.h); }
            if (s.frames == 30 && !screen.has(2)) screen.popup(2, 1, 560, 330, 200, 120, false);      // reaches out of its window
            screen.flush();
            hw->wait(100);
        }
        double t = now() - s.first;
        if (!s.frames) { printf("SHOW FAILED: no picture was wanted\n"); return 1; }
        note("%d pictures of %dx%d in %.1f s: %.1f a second, %.2f ms of work each. Files are made with flags %u", s.frames, s.w, s.h, t, s.frames / t, 1000 * s.busy / s.frames, Channel::WAYS[channel.way]);
        gpu.stop();
        printf(s.pop_shown && screen.shown(2) ? "SHOW PASS\n" : "SHOW FAILED: the pop-up wasn't shown\n");
        return !s.pop_shown;
    } catch (const std::exception &e) { printf("SHOW FAILED: %s\n", e.what()); return 1; }
}
