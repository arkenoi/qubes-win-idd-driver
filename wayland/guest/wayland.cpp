// wayland.cpp: see wayland.h.
// SPDX-License-Identifier: GPL-2.0-or-later
#include "wayland.h"

static const size_t FILES_AT_ONCE = 15;
#include <string.h>
#include <algorithm>
#include <stdexcept>

static uint32_t word(const uint8_t *p, size_t n, unsigned i) {
    uint32_t v;
    if (4 * (size_t)i + 4 > n) throw std::runtime_error("a short message from the screen");
    memcpy(&v, p + 4 * i, 4);
    return v;
}
static double fixed(uint32_t v) { return (int32_t)v / 256.0; }

// ---------------------------------------------------------------- messages
uint32_t Wayland::add(Kind k, void *of) {
    uint32_t i;
    if (spare.empty()) i = next++;
    else { i = spare.back(); spare.pop_back(); }
    objs[i] = {k, of};
    return i;
}
void Wayland::raw(uint32_t obj, unsigned op, const void *body, size_t n) {
    uint32_t h[2] = {obj, (uint32_t)(n + 8) << 16 | op};
    if (out.size() + n + 8 > link.most()) flush();
    out.insert(out.end(), (uint8_t *)h, (uint8_t *)(h + 2));
    out.insert(out.end(), (const uint8_t *)body, (const uint8_t *)body + n);
}
void Wayland::say(uint32_t obj, unsigned op, const std::vector<uint32_t> &w) { raw(obj, op, w.data(), w.size() * 4); }
void Wayland::say(uint32_t obj, unsigned op, const std::vector<uint32_t> &before, const std::string &text, const std::vector<uint32_t> &after) {
    std::vector<uint32_t> w(before);
    size_t at = w.size() + 1;
    w.push_back((uint32_t)text.size() + 1);
    w.resize(at + text.size() / 4 + 1);
    memcpy(&w[at], text.data(), text.size());
    w.insert(w.end(), after.begin(), after.end());
    say(obj, op, w);
}
void Wayland::flush() {
    if (out.empty()) return;
    link.send(files.data(), files.size(), out.data(), out.size());
    out.clear();
    files.clear();
}

// ---------------------------------------------------------------- beginning and end
void Wayland::start() {
    objs.clear(); spare.clear(); in.clear(); out.clear(); files.clear(); letters.clear(); outs.clear();
    next = 2;
    objs[1] = {DISPLAY, nullptr};
    compositor = shm = seat = pointer = keyboard = base = shapes = shaper = 0;
    registry = add(REGISTRY);
    say(1, 1, {registry});                                      // wl_display.get_registry
    first = add(CALLED);
    say(1, 0, {first});                                         // wl_display.sync: then all globals are known
    flush();
}
void Wayland::lost() {
    bool was = ready_;
    ready_ = false;
    wins.clear(); pics.clear(); objs.clear(); out.clear(); files.clear();
    under = typing = nullptr;
    held = 0;
    now_shape = SHAPE_NONE;
    if (was) agent->gone();
}
void Wayland::bind(uint32_t name, const char *what, unsigned version, Kind k, uint32_t *to) {
    *to = add(k);
    say(registry, 0, {name}, what, {version, *to});
}

// ---------------------------------------------------------------- what the screen says
bool Wayland::connect() {
    lost();
    if (!link.connect()) return false;
    start();
    return true;
}
void Wayland::pump() {
    std::vector<std::string> l;
    std::vector<uint8_t> b;
    while (link.hear(&l, &b)) {
        letters.insert(letters.end(), l.begin(), l.end());
        in.insert(in.end(), b.begin(), b.end());
    }
    size_t done = 0;
    while (in.size() - done >= 8) {
        uint32_t obj = word(&in[done], 8, 0), so = word(&in[done], 8, 1), size = so >> 16;
        if (size < 8) throw std::runtime_error("not Wayland");
        if (in.size() - done < size) break;
        auto o = objs.find(obj);
        if (o != objs.end()) event(obj, o->second, so & 0xffff, &in[done] + 8, size - 8);
        else if (obj == 0) throw std::runtime_error("not Wayland");
        done += size;
        if (in.empty()) return;                                 // it ended in there
    }
    in.erase(in.begin(), in.begin() + done);
    flush();
}

void Wayland::event(uint32_t obj, Obj o, unsigned op, const uint8_t *p, size_t n) {
    auto w = [&](unsigned i) { return word(p, n, i); };
    Win *f = (Win *)o.of;
    switch (o.kind) {
    case DISPLAY:
        if (op == 0) {
            uint32_t size = w(2);
            throw std::runtime_error("the screen refuses object " + std::to_string(w(0)) + ", error " + std::to_string(w(1)) + ": " +
                                     std::string((const char *)p + 12, std::min<size_t>(size ? size - 1 : 0, n - 12)));
        }
        if (op == 1) { uint32_t i = w(0); objs.erase(i); spare.push_back(i); }      // delete_id
        break;
    case REGISTRY:
        if (op == 0) {
            uint32_t name = w(0), size = w(1);
            if (!size || size > n - 8) break;
            std::string what((const char *)p + 8, size - 1);
            uint32_t version = w(2 + (size + 3) / 4);
            auto v = [&](uint32_t most) { return std::min(version, most); };
            if (what == "wl_compositor") bind(name, what.c_str(), v(4), COMPOSITOR, &compositor);
            else if (what == "wl_shm") bind(name, what.c_str(), 1, SHM, &shm);
            else if (what == "wl_seat" && !seat) bind(name, what.c_str(), v(8), SEAT, &seat);
            else if (what == "xdg_wm_base") bind(name, what.c_str(), v(3), BASE, &base);
            else if (what == "wp_cursor_shape_manager_v1") bind(name, what.c_str(), 1, SHAPES, &shapes);
            else if (what == "wl_output") { uint32_t i; bind(name, what.c_str(), v(2), OUTPUT, &i); outs[i].name = name; }
        } else if (op == 1)
            for (auto i = outs.begin(); i != outs.end(); ++i)
                if (i->second.name == w(0)) { outs.erase(i); biggest(); break; }
        break;
    case CALLED:
        if (obj == first) {
            if (!compositor || !shm || !base) throw std::runtime_error("the screen lacks what windows need");
            ready_ = true;
            biggest();
            agent->ready();
        } else if (f && f->callback == obj) {
            f->callback = 0;
            agent->draw(f->id);
        }
        break;
    case OUTPUT: {
        auto i = outs.find(obj);
        if (i == outs.end()) break;
        if (op == 1 && w(0) & 1) { i->second.w = (int)w(1); i->second.h = (int)w(2); }
        if (op == 3) i->second.scale = std::max(1, (int)w(0));
        if (op == 2 && ready_) biggest();
        break;
    }
    case SEAT:
        if (op == 0) {
            if (w(0) & 1 && !pointer) {
                pointer = add(POINTER);
                say(seat, 0, {pointer});
                if (shapes) { shaper = add(SHAPER); say(shapes, 1, {shaper, pointer}); }
            }
            if (w(0) & 2 && !keyboard) { keyboard = add(KEYBOARD); say(seat, 1, {keyboard}); }
        }
        break;
    case BUFFER: {
        Pic *b = (Pic *)o.of;
        if (op == 0) {
            b->busy = false;
            if (!b->win) free_pic(b);
            else if (wants(b->win->id) && !b->win->fresh.empty()) agent->draw(b->win->id);
        }
        break;
    }
    case BASE:
        if (op == 0) say(obj, 3, {w(0)});                       // ping, pong
        break;
    case XDG:
        if (op == 0) {
            bool again_ = f->configured;
            Id id = f->id;
            f->serial = w(0);
            f->ack = f->configured = true;
            if (!f->pop && (f->asked_w != f->w || f->asked_h != f->h || !again_)) agent->sized(f->id, f->asked_w, f->asked_h, f->states);
            if (win(id) != f) break;
            if (!again_) agent->draw(id);
            else if (f->mapped && (f->pop || (f->asked_w == f->w && f->asked_h == f->h))) {       // nothing to draw for it
                say(f->xdg, 4, {f->serial});
                f->ack = false;
                say(f->surface, 6, {});
            }
        }
        break;
    case TOPLEVEL:
        if (op == 0) {
            f->asked_w = (int)w(0) ? (int)w(0) : f->w;
            f->asked_h = (int)w(1) ? (int)w(1) : f->h;
            f->states = 0;
            for (unsigned i = 0; i < w(2) / 4; i++) {
                uint32_t s = w(3 + i);
                if (s >= 1 && s <= 4) f->states |= 1u << (s - 1);
            }
        } else if (op == 1) agent->close(f->id);
        break;
    case POPUP:
        if (op == 1) agent->dismissed(f->id);
        break;
    case POINTER:
        switch (op) {
        case 0:
            enter_serial = w(0);
            under = of_surface(w(1));
            now_shape = SHAPE_NONE;
            if (under) { Id i = under->id; agent->enter(i); agent->motion(i, fixed(w(2)), fixed(w(3))); }
            break;
        case 1: under = nullptr; agent->leave(); break;
        case 2: if (under) agent->motion(under->id, fixed(w(1)), fixed(w(2))); break;
        case 3:
            if (w(3)) { press_serial = w(0); press_time = w(1); }
            if (under) agent->button(under->id, w(2), w(3) != 0);
            break;
        case 4: if (!wheel_fine) (w(1) ? wheel_x : wheel_y) += (int)(fixed(w(2)) * 8); break;     // 15 units for one notch
        case 8: if (!wheel_fine) { wheel_fine = true; wheel_x = wheel_y = 0; } (w(0) ? wheel_x : wheel_y) += (int)w(1) * 120; break;
        case 9: if (!wheel_fine) { wheel_fine = true; wheel_x = wheel_y = 0; } (w(0) ? wheel_x : wheel_y) += (int)w(1); break;
        case 5:
            if (wheel_x || wheel_y) agent->wheel(wheel_y, wheel_x);
            wheel_x = wheel_y = 0;
            wheel_fine = false;
            break;
        }
        break;
    case KEYBOARD:
        switch (op) {
        case 0:
            if (!letters.empty()) { std::string s = letters.front(); letters.pop_front(); agent->layout(s); }
            break;
        case 1: typing = of_surface(w(1)); key_serial = w(0); if (typing) agent->focus(typing->id); break;
        case 2: typing = nullptr; held = 0; agent->focus(0); break;
        case 3: {
            unsigned code = w(2);
            bool down = w(3) != 0;
            if (down) { key_serial = w(0); press_time = w(1); held = code; again = clock + delay; }
            else if (held == code) held = 0;
            if (typing) agent->key(code, down, false);
            break;
        }
        case 4: agent->locks(w(3) & 2, w(3) & 16, w(4)); break;        // Lock and Mod2, as every usual keymap has them
        case 5: rate = (int)w(0); delay = (int)w(1); break;
        }
        break;
    default: break;
    }
}

void Wayland::tick(uint64_t ms) {
    clock = ms;
    if (held && typing && rate > 0 && ms >= again) {
        agent->key(held, true, true);
        again = ms + 1000 / rate;
    }
}
void Wayland::biggest() {
    int w = 0, h = 0;
    for (auto &o : outs) { w = std::max(w, o.second.w / o.second.scale); h = std::max(h, o.second.h / o.second.scale); }
    if (w && h) agent->screen(w, h);
}
Wayland::Win *Wayland::win(Id i) { auto w = wins.find(i); return w == wins.end() ? nullptr : w->second.get(); }
Wayland::Win *Wayland::of_surface(uint32_t s) {
    auto o = objs.find(s);
    return o != objs.end() && o->second.kind == SURFACE ? (Win *)o->second.of : nullptr;
}

// ---------------------------------------------------------------- windows
void Wayland::window(Id id, Id over, const std::string &name, const std::string &program, int w, int h) {
    if (!ready_ || has(id)) return;
    Win *f = (wins[id] = std::unique_ptr<Win>(new Win)).get();
    f->id = id; f->w = f->asked_w = w; f->h = f->asked_h = h;
    f->surface = add(SURFACE, f);
    say(compositor, 0, {f->surface});
    f->xdg = add(XDG, f);
    say(base, 2, {f->xdg, f->surface});
    f->role = add(TOPLEVEL, f);
    say(f->xdg, 1, {f->role});
    title(id, name);
    say(f->role, 3, {}, program.substr(0, 200));
    if (Win *p = over ? win(over) : nullptr; p && !p->pop) { f->parent = over; say(f->role, 1, {p->role}); }
    say(f->surface, 6, {});
}
uint32_t Wayland::positioner(const Win &over, int x, int y, int w, int h) {
    uint32_t p = add(POSITIONER);
    int ax = std::min(std::max(x, 0), std::max(over.w - 1, 0)), ay = std::min(std::max(y, 0), std::max(over.h - 1, 0));     // has to lie in the parent
    say(base, 1, {p});
    say(p, 1, {(uint32_t)w, (uint32_t)h});
    say(p, 2, {(uint32_t)ax, (uint32_t)ay, 1, 1});
    say(p, 3, {5});                                             // its upper left corner
    say(p, 4, {8});                                             // from there to the lower right
    say(p, 5, {1 | 2});                                         // pushed back onto the screen where it would reach out
    say(p, 6, {(uint32_t)(x - ax), (uint32_t)(y - ay)});
    return p;
}
bool Wayland::popup(Id id, Id over, int x, int y, int w, int h, bool grab) {
    Win *p = win(over);
    if (!ready_ || has(id) || !p || !p->mapped || w <= 0 || h <= 0) return false;
    Win *f = (wins[id] = std::unique_ptr<Win>(new Win)).get();
    f->id = id; f->parent = over; f->pop = true; f->w = w; f->h = h;
    f->surface = add(SURFACE, f);
    say(compositor, 0, {f->surface});
    f->xdg = add(XDG, f);
    say(base, 2, {f->xdg, f->surface});
    uint32_t place = positioner(*p, x, y, w, h);
    f->role = add(POPUP, f);
    say(f->xdg, 2, {f->role, p->xdg, place});
    say(place, 0, {});
    f->grab = grab && seat && (press_serial || key_serial) && (!p->pop || p->grab);
    if (f->grab) say(f->role, 1, {seat, std::max(press_serial, key_serial)});
    say(f->surface, 6, {});
    return true;
}
void Wayland::place(Id id, int x, int y, int w, int h) {
    Win *f = win(id), *p = f ? win(f->parent) : nullptr;
    if (!f || !f->pop || !p || w <= 0 || h <= 0) return;
    f->w = w; f->h = h;
    uint32_t i = positioner(*p, x, y, w, h);
    say(f->role, 2, {i, 1});
    say(i, 0, {});
}
void Wayland::title(Id id, const std::string &s) {
    Win *f = win(id);
    if (f && !f->pop) say(f->role, 2, {}, s.substr(0, 1000));
}
void Wayland::limits(Id id, int minw, int minh, int maxw, int maxh) {
    Win *f = win(id);
    if (!f || f->pop) return;
    say(f->role, 7, {(uint32_t)maxw, (uint32_t)maxh});
    say(f->role, 8, {(uint32_t)minw, (uint32_t)minh});
}
void Wayland::maximize(Id id, bool yes) { Win *f = win(id); if (f && !f->pop) say(f->role, yes ? 9 : 10, {}); }
void Wayland::minimize(Id id) { Win *f = win(id); if (f && !f->pop) say(f->role, 13, {}); }
void Wayland::drag(Id id) { Win *f = win(id); if (f && !f->pop && seat) say(f->role, 5, {seat, press_serial}); }
void Wayland::resize(Id id, unsigned edge) { Win *f = win(id); if (f && !f->pop && seat) say(f->role, 6, {seat, press_serial, edge}); }

void Wayland::undress(Win &f) {
    if (under == &f) under = nullptr;
    if (typing == &f) { typing = nullptr; held = 0; }
    say(f.role, 0, {});
    say(f.xdg, 0, {});
    say(f.surface, 0, {});
    for (uint32_t i : {f.role, f.xdg, f.surface, f.callback})
        if (i) objs.erase(i);        // what still comes for them is for nobody; the numbers return with delete_id
    for (Pic *b : f.pics) { b->win = nullptr; if (!b->busy) free_pic(b); }
}
void Wayland::close(Id id) {
    Win *f = win(id);
    if (!f) return;
    for (;;) {                                                  // the pop-ups on it first, the last one first
        Id child = 0;
        for (auto &w : wins) if (w.second->pop && w.second->parent == id) child = w.first;
        if (!child) break;
        close(child);
    }
    for (auto &w : wins) if (w.second->parent == id) w.second->parent = 0;
    undress(*f);
    wins.erase(id);
}

// ---------------------------------------------------------------- pictures
void Wayland::free_pic(Pic *b) {     // its memory stays ours and dom0's, for the next window that fits: giving pages back to Windows while dom0 maps them doesn't work
    if (b->buffer) { say(b->buffer, 0, {}); objs.erase(b->buffer); b->buffer = 0; }
    b->w = b->h = 0;
    b->win = nullptr;
}
bool Wayland::wants(Id id) {
    Win *f = win(id);
    return f && f->configured && !f->callback && !(f->pics.size() >= 3 && std::all_of(f->pics.begin(), f->pics.end(), [](Pic *b) { return b->busy; }));
}
std::string Wayland::state(Id id) {
    Win *f = win(id);
    if (!f) return "not open";
    std::string s = std::to_string(f->w) + "x" + std::to_string(f->h) + " asked " + std::to_string(f->asked_w) + "x" + std::to_string(f->asked_h);
    if (!f->configured) s += ", waits for its first size";
    if (f->ack) s += ", owes an answer";
    if (f->callback) s += ", waits for the screen";
    for (Pic *b : f->pics) s += b->busy ? ", busy" : ", free";
    return s;
}
void Wayland::changed(Id id, Box b) {
    Win *f = win(id);
    if (!f) return;
    f->fresh.add(b);
    for (Pic *i : f->pics) i->stale.add(b);
}
Wayland::Pic *Wayland::pic_for(Win &f, int w, int h) {
    size_t stride = ((size_t)w * 4 + 255) & ~(size_t)255, need = stride * h;
    for (size_t i = 0; i < f.pics.size();) {                    // those of another size
        Pic *b = f.pics[i];
        if (b->w == w && b->h == h) { i++; continue; }
        b->win = nullptr;
        if (!b->busy) free_pic(b);
        f.pics.erase(f.pics.begin() + i);
    }
    for (Pic *b : f.pics) if (!b->busy) return b;
    if (f.pics.size() >= 3) return nullptr;
    Pic *best = nullptr;
    for (auto &b : pics)
        if (!b->win && !b->buffer && b->mem.size >= need && b->mem.size <= need * 4 + (1 << 20) && (!best || b->mem.size < best->mem.size)) best = b.get();
    if (!best) {
        std::unique_ptr<Pic> n(new Pic);
        size_t size = need + need / 4;                          // room to grow while the user resizes the window
        size = (size + 0x3ffff) & ~(size_t)0x3ffff;
        size = std::min<size_t>(size, memory.most());
        if (size < need || !memory.make(size, &n->mem)) return nullptr;
        n->pool = add(POOL);
        if (files.size() >= FILES_AT_ONCE) flush();
        say(shm, 0, {n->pool, (uint32_t)size});
        files.push_back(n->mem.file);
        flush();                                                // so that at most one file is on its way
        best = n.get();
        pics.push_back(std::move(n));
    }
    best->buffer = add(BUFFER, best);
    best->w = w; best->h = h; best->stride = stride;
    best->win = &f;
    best->stale = {0, 0, w, h};
    say(best->pool, 0, {best->buffer, 0, (uint32_t)w, (uint32_t)h, (uint32_t)stride, 1});     // XRGB: Windows leaves nonsense in the fourth byte
    f.pics.push_back(best);
    return best;
}
bool Wayland::picture(Id id, const uint8_t *from, size_t stride, int w, int h) {
    Win *f = win(id);
    if (!f || w <= 0 || h <= 0 || !wants(id)) return false;
    if (w != f->w || h != f->h || !f->mapped) { f->w = w; f->h = h; f->fresh = {0, 0, w, h}; }
    Pic *b = pic_for(*f, w, h);
    if (!b) return false;
    Box s = b->stale, d = f->fresh;
    for (Box *x : {&s, &d}) { x->x0 = std::max(x->x0, 0); x->y0 = std::max(x->y0, 0); x->x1 = std::min(x->x1, w); x->y1 = std::min(x->y1, h); }
    if (!s.empty()) {
        for (int y = s.y0; y < s.y1; y++)
            memcpy(b->mem.p + y * b->stride + 4 * (size_t)s.x0, from + y * stride + 4 * (size_t)s.x0, 4 * (size_t)(s.x1 - s.x0));
        memory.wrote(b->mem, s.y0 * b->stride, (s.y1 - s.y0) * b->stride);
    }
    b->stale = {};
    b->busy = true;
    f->fresh = {};
    if (f->ack) { say(f->xdg, 4, {f->serial}); f->ack = false; }
    say(f->surface, 1, {b->buffer, 0, 0});
    say(f->surface, 2, {(uint32_t)d.x0, (uint32_t)d.y0, (uint32_t)(d.x1 - d.x0), (uint32_t)(d.y1 - d.y0)});
    f->callback = add(CALLED, f);
    say(f->surface, 3, {f->callback});
    say(f->surface, 6, {});
    f->mapped = true;
    flush();
    return true;
}
void Wayland::shape(Shape s) {
    if (!under || s == now_shape) return;
    now_shape = s;
    if (s == SHAPE_NONE) say(pointer, 0, {enter_serial, 0, 0, 0});
    else if (shaper) say(shaper, 1, {enter_serial, (uint32_t)s});
}
