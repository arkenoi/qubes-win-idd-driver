// screen.h: the one place where the agent meets the way to dom0. Above it: windows, pictures and input of Windows (agent.cpp). Below it, one of these, chosen at the start:
//     guid.cpp       today's GUI daemon in dom0, over vchan. Nothing new in dom0
//     wayland.cpp    the screen in dom0 itself, in Wayland's own words, for when Windows can reach it through virtio-gpu
// What both have in common is Wayland's model, as the Linux agent qubes-wayland has it, too: every window has pictures of its own, always whole ones; dom0 alone
// says where a window is, so nobody else has to know; a new size is a wish from dom0 that is answered with a picture of that size; a pop-up belongs to its window.
// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once
#include <stddef.h>
#include <stdint.h>
#include <stdexcept>
#include <string>

struct Box {                                    // x1, y1 are outside
    int x0 = 0, y0 = 0, x1 = 0, y1 = 0;
    bool empty() const { return x0 >= x1 || y0 >= y1; }
    void add(const Box &b) {
        if (b.empty()) return;
        if (empty()) { *this = b; return; }
        if (b.x0 < x0) x0 = b.x0;
        if (b.y0 < y0) y0 = b.y0;
        if (b.x1 > x1) x1 = b.x1;
        if (b.y1 > y1) y1 = b.y1;
    }
};

typedef uintptr_t Id;                           // of a window, as the agent names it
enum { MAXIMIZED = 1, FULLSCREEN = 2, RESIZING = 4, ACTIVATED = 8 };
enum Shape { SHAPE_NONE = 0, SHAPE_ARROW = 1, SHAPE_HELP = 3, SHAPE_HAND = 4, SHAPE_PROGRESS = 5, SHAPE_WAIT = 6, SHAPE_CROSS = 8, SHAPE_TEXT = 9, SHAPE_NO = 15,
             SHAPE_EW = 26, SHAPE_NS = 27, SHAPE_NESW = 28, SHAPE_NWSE = 29, SHAPE_ALL = 32 };

struct Agent {                                  // what the screen says
    virtual ~Agent() {}
    virtual void ready() = 0;                   // connected: the windows can be opened now, all of them anew
    virtual void gone() = 0;                    // the screen forgot everything
    virtual void sized(Id, int w, int h, unsigned states) = 0;  // a window is to have this size; 0: as it likes
    virtual void draw(Id) = 0;                  // the next picture is welcome
    virtual void close(Id) = 0;
    virtual void dismissed(Id) = 0;             // a pop-up, by a click elsewhere
    virtual void screen(int w, int h) = 0;      // the largest one, in the units that windows are measured in
    virtual void enter(Id) = 0;                 // the mouse; x, y count from the picture's corner
    virtual void leave() = 0;
    virtual void motion(Id, double x, double y) = 0;
    virtual void button(Id, unsigned code, bool down) = 0;      // as Linux numbers them: BTN_LEFT ...
    virtual void wheel(int down120, int right120) = 0;          // 120 for one notch
    virtual void focus(Id) = 0;                 // the keyboard; 0: none of ours
    virtual void key(unsigned code, bool down, bool again) = 0; // as Linux numbers them: KEY_A ...
    virtual void locks(bool caps, bool num, unsigned group) = 0;     // group: which of the keyboard's layouts
    virtual void layout(const std::string &name) = 0;           // XKB's text, or a name of XKB's such as "de(nodeadkeys)"
};

struct Broken : std::runtime_error { using std::runtime_error::runtime_error; };     // the far side went: connect() again

struct Screen {
    Agent *agent = nullptr;                     // set before connect()
    virtual ~Screen() {}
    virtual bool connect() = 0;                 // waits until dom0 is there; false: never
    virtual void *event() = 0;                  // Windows' HANDLE, set when pump() has something to do
    virtual void pump() = 0;                    // hears what came, and calls the agent
    virtual void tick(uint64_t ms) = 0;         // now and then
    virtual void flush() = 0;
    virtual bool up() const = 0;                // between ready() and gone()

    virtual void window(Id, Id parent, const std::string &title, const std::string &program, int w, int h) = 0;
    virtual bool popup(Id, Id parent, int x, int y, int w, int h, bool grab) = 0;       // x, y: in its parent's picture. false: its parent isn't shown yet
    virtual void place(Id, int x, int y, int w, int h) = 0;     // of a pop-up that is open
    virtual void title(Id, const std::string &) = 0;
    virtual void limits(Id, int minw, int minh, int maxw, int maxh) = 0;                // 0: none
    virtual void maximize(Id, bool) = 0;
    virtual void minimize(Id) = 0;
    virtual void drag(Id) = 0;                  // the user drags the window by something that its program draws
    virtual void resize(Id, unsigned edge) = 0; // the same for its border: 1 up, 2 down, 4 left, 8 right
    virtual void close(Id) = 0;

    virtual bool wants(Id) = 0;                 // whether a picture would go to the screen now; if not, draw() says when
    virtual void changed(Id, Box) = 0;          // remembered until the next picture
    // All of it, but only what changed is copied. A picture that a GPU made in the screen's own memory gets a second call beside this one; nothing else changes then.
    virtual bool picture(Id, const uint8_t *from, size_t stride, int w, int h) = 0;
    virtual void shape(Shape) = 0;
    virtual std::string state(Id) = 0;          // for the log
};
void note(const char *f, ...);
