// guid.h: the agent's way to dom0 through today's GUI daemon (qubes-guid), which every Qubes has: its protocol 1.8 over a vchan, and pictures in granted pages.
// The model is that of qubes-wayland, the Wayland agent for Linux qubes (github.com/DemiMarie/qubes-wayland); no code is taken from it.
// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once
#include <map>
#include <memory>
#include <vector>
#include "screen.h"

struct Pipe {                                   // bytes to and from the daemon
    virtual ~Pipe() {}
    virtual bool connect() = 0;                 // waits for the daemon; false: never
    virtual void *event() = 0;
    virtual void put(const void *p, size_t n) = 0;
    virtual size_t get(void *p, size_t n) = 0;  // what is there, without waiting; 0: nothing
};
struct Pages {
    uint8_t *p = nullptr;                       // for the processor; a GPU may write it some other way
    size_t size = 0;
    std::vector<uint32_t> refs;                 // the grants, one for each 4096 bytes
};
struct Grants {
    virtual ~Grants() {}
    virtual bool make(size_t size, Pages *out) = 0;
    virtual void wrote(const Pages &, size_t at, size_t n) = 0; // before the daemon hears of it; nothing to do when the memory is shared
};

class Guid : public Screen {
public:
    Guid(Pipe &pipe, Grants &grants, const std::string &layout) : pipe(pipe), grants(grants), keyboard(layout) {}
    bool connect() override;
    void *event() override { return pipe.event(); }
    void pump() override;
    void tick(uint64_t ms) override;
    void flush() override;
    bool up() const override { return ready; }

    void window(Id, Id parent, const std::string &title, const std::string &program, int w, int h) override;
    bool popup(Id, Id parent, int x, int y, int w, int h, bool grab) override;
    void place(Id, int x, int y, int w, int h) override;
    void title(Id, const std::string &) override;
    void limits(Id, int minw, int minh, int maxw, int maxh) override;
    void maximize(Id, bool) override;
    void minimize(Id) override;
    void drag(Id) override;
    void resize(Id, unsigned edge) override;
    void close(Id) override;
    bool wants(Id) override;
    void changed(Id, Box) override;
    bool picture(Id, const uint8_t *from, size_t stride, int w, int h) override;
    void shape(Shape) override;
    std::string state(Id) override;

private:
    struct Pic {
        Pages mem;
        int w = 0, h = 0;
        Box stale;                              // what changed since this one was written
        bool used = false;
    };
    struct Win {
        Id id = 0, parent = 0;
        uint32_t name = 0;                      // its number for the daemon, never used twice
        bool pop = false, mapped = false, hidden = false, asked = false;
        int px = 0, py = 0;                     // of a pop-up, in its parent
        int x = 0, y = 0, w = 0, h = 0;         // in dom0, as the daemon and we agreed
        int asked_x = 0, asked_y = 0, asked_w = 0, asked_h = 0;     // what dom0 wants, answered with the picture
        uint64_t since = 0;
        int back_x = 0, back_y = 0, back_w = 0, back_h = 0;         // before it was maximized
        unsigned states = 0;
        int limit[4] = {};
        std::vector<Pic *> pics;                // the last one is the one in dom0
        int unread = 0;                         // pictures sent that the daemon hasn't taken yet
        Box fresh;
        int cursor = -1;
    };
    Pipe &pipe;
    Grants &grants;
    std::string keyboard;
    bool ready = false;
    std::vector<uint8_t> in, out;
    std::map<Id, std::unique_ptr<Win>> wins;
    std::map<uint32_t, Win *> names;
    std::map<uint32_t, std::vector<Pic *>> gone;                // of closed windows, until the daemon says so
    std::vector<std::unique_ptr<Pic>> pics;
    uint32_t next = 1, version = 0, screen_w = 0, screen_h = 0;
    int area[4] = {};                           // a maximized window's place in dom0, once seen
    Win *under = nullptr, *typing = nullptr;
    uint64_t clock = 0;
    unsigned locks_now = 0;
    bool held[256] = {};
    int press_x = 0, press_y = 0;
    struct { Win *w = nullptr; unsigned edge = 0; int x = 0, y = 0, mx = 0, my = 0; uint64_t next = 0; bool moved = false; int x0 = 0, y0 = 0, w0 = 0, h0 = 0; } pull;     // moving or resizing a window for the user

    void say(unsigned type, const Win *, const void *body, size_t n);
    void message(unsigned type, uint32_t window, const uint8_t *p, size_t n);
    void configure(Win &, int x, int y, int w, int h);
    void configured(Win &, int x, int y, int w, int h);
    void answer(Win &);
    void follow(Win &);
    void pulled(bool last);
    void key(unsigned code, bool down);
    void leave_pop_ups();
    Pic *pic_for(Win &, int w, int h);
    void release(Win &);
    Win *win(Id);
    void lost();
};
