// wayland.h: a small Wayland client for the agent. No Windows in here, and no library: it turns what the agent wants (this window, this pop-up, this picture)
// into Wayland's messages, and what the screen says into calls of Agent. It has shown windows of Windows programs on a real KWin, behind label-frame.py.
// Interfaces and numbers are those of the public protocol descriptions: wayland.xml, xdg-shell.xml, cursor-shape-v1.xml.
// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once
#include <deque>
#include <map>
#include <memory>
#include <vector>
#include "screen.h"

// ---- where pictures live. This is the place for acceleration: a picture is a file's number, and only this class knows what is behind it.
struct Piece {                                  // of memory that the screen can read
    uint32_t file = 0;                          // its number, as Link and Memory agreed on
    uint8_t *p = nullptr;                       // for the processor; a GPU may write it some other way
    size_t size = 0;
};
struct Memory {
    virtual ~Memory() {}
    virtual size_t most() = 0;                  // bytes in one piece
    virtual bool make(size_t size, Piece *out) = 0;
    virtual void wrote(const Piece &, size_t at, size_t n) = 0; // before the screen hears of it; nothing to do when the memory is shared
};

// ---- the way to dom0's Wayland socket, such as virtio-gpu's cross-domain channel. Files go along as numbers: those of Piece
struct Link {
    virtual ~Link() {}
    virtual bool connect() = 0;
    virtual void *event() = 0;
    virtual size_t most() = 0;                  // bytes in one send()
    virtual void send(const uint32_t *files, size_t count, const void *bytes, size_t n) = 0;
    virtual bool hear(std::vector<std::string> *letters, std::vector<uint8_t> *bytes) = 0;  // false: nothing more now. letters: the contents of files that came
};

class Wayland : public Screen {
public:
    Wayland(Link &link, Memory &memory) : link(link), memory(memory) {}
    bool connect() override;
    void *event() override { return link.event(); }
    void pump() override;
    void tick(uint64_t ms) override;            // repeated keys
    void flush() override;
    bool up() const override { return ready_; }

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
    bool has(Id i) const { return wins.count(i) != 0; }
    bool shown(Id i) const { auto w = wins.find(i); return w != wins.end() && w->second->mapped; }

    bool wants(Id) override;
    void changed(Id, Box) override;
    bool picture(Id, const uint8_t *from, size_t stride, int w, int h) override;
    void shape(Shape) override;
    std::string state(Id) override;

private:
    struct Win;
    struct Pic {
        Piece mem;
        uint32_t pool = 0, buffer = 0;
        int w = 0, h = 0;
        size_t stride = 0;
        bool busy = false;
        Box stale;                              // what changed since this one was written
        Win *win = nullptr;
    };
    struct Win {
        Id id = 0, parent = 0;
        uint32_t surface = 0, xdg = 0, role = 0, callback = 0, serial = 0;
        bool pop = false, grab = false, configured = false, ack = false, mapped = false, placed = false;
        int w = 0, h = 0, asked_w = 0, asked_h = 0;
        unsigned states = 0;
        std::vector<Pic *> pics;
        Box fresh;
    };
    enum Kind : uint8_t { DISPLAY, REGISTRY, CALLED, COMPOSITOR, SHM, POOL, BUFFER, SURFACE, SEAT, POINTER, KEYBOARD, OUTPUT, BASE, POSITIONER, XDG, TOPLEVEL, POPUP, SHAPES, SHAPER };
    struct Obj { Kind kind; void *of; };

    Link &link;
    Memory &memory;
    bool ready_ = false;
    void start();
    void lost();
    std::vector<uint8_t> out, in;
    std::vector<uint32_t> files;
    std::deque<std::string> letters;
    std::map<uint32_t, Obj> objs;
    std::vector<uint32_t> spare;
    uint32_t next = 2, registry = 0, compositor = 0, shm = 0, seat = 0, pointer = 0, keyboard = 0, base = 0, shapes = 0, shaper = 0, first = 0;
    std::map<Id, std::unique_ptr<Win>> wins;
    std::vector<std::unique_ptr<Pic>> pics;
    struct Out { uint32_t name; int w = 0, h = 0, scale = 1; };
    std::map<uint32_t, Out> outs;
    Win *under = nullptr, *typing = nullptr;
    uint32_t enter_serial = 0, press_serial = 0, key_serial = 0, press_time = 0;
    Shape now_shape = SHAPE_NONE;
    int wheel_x = 0, wheel_y = 0;
    bool wheel_fine = false;
    int rate = 25, delay = 600;
    unsigned held = 0;
    uint64_t again = 0, clock = 0;

    uint32_t add(Kind, void *of = nullptr);
    void say(uint32_t obj, unsigned op, const std::vector<uint32_t> &words);
    void say(uint32_t obj, unsigned op, const std::vector<uint32_t> &before, const std::string &text, const std::vector<uint32_t> &after = {});
    void raw(uint32_t obj, unsigned op, const void *body, size_t n);
    void event(uint32_t obj, Obj o, unsigned op, const uint8_t *p, size_t n);
    void bind(uint32_t name, const char *what, unsigned version, Kind, uint32_t *to);
    Win *win(Id);
    Win *of_surface(uint32_t);
    uint32_t positioner(const Win &parent, int x, int y, int w, int h);
    void undress(Win &);                        // takes its objects away
    void free_pic(Pic *);
    Pic *pic_for(Win &, int w, int h);
    void biggest();
};
