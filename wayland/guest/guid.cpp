// guid.cpp: see guid.h. The messages are those of qubes-gui-protocol.h.
// SPDX-License-Identifier: GPL-2.0-or-later
#include "guid.h"
#include <string.h>
#include <algorithm>

enum { KEYPRESS = 124, BUTTON, MOTION, CROSSING, FOCUS, RESIZE, CREATE, DESTROY, MAP, UNMAP, CONFIGURE, MFNDUMP, SHMIMAGE, CLOSE, EXECUTE, CLIPBOARD_REQ, CLIPBOARD_DATA, WMNAME, KEYMAP_NOTIFY,
       DOCK, WINDOW_HINTS, WINDOW_FLAGS, WMCLASS, WINDOW_DUMP, CURSOR, WINDOW_DUMP_ACK };
enum { FLAG_FULLSCREEN = 1, FLAG_MINIMIZE = 4 };
static const uint32_t PROTOCOL = 1 << 16 | 8;
static const size_t MOST = 1 << 20;             // no message from the daemon is longer
static const int MAX_W = 16384, MAX_H = 6144;
struct Head { uint32_t type, window, size; };
struct Place { int32_t x, y; uint32_t w, h, pop; };

static uint32_t word(const uint8_t *p, size_t n, unsigned i) {
    uint32_t v;
    if ((size_t)(i + 1) * 4 > n) throw std::runtime_error("a short message from dom0");
    memcpy(&v, p + i * 4, 4);
    return v;
}
static int clip(int v, int lo, int hi) { return std::max(lo, std::min(v, std::max(lo, hi))); }

// ---------------------------------------------------------------- beginning and end
bool Guid::connect() {
    lost();
    if (!pipe.connect()) return false;
    pipe.put(&PROTOCOL, 4);
    return true;
}
void Guid::lost() {
    bool was = ready;
    ready = false;
    for (auto &w : wins) release(*w.second);
    for (auto &g : gone) for (Pic *p : g.second) p->used = false;
    wins.clear(); names.clear(); gone.clear(); in.clear(); out.clear();
    version = screen_w = 0;
    under = typing = nullptr;
    pull.w = nullptr;
    memset(held, 0, sizeof held);
    if (was) agent->gone();
}
void Guid::flush() {
    if (!out.empty()) pipe.put(out.data(), out.size());
    out.clear();
}
void Guid::say(unsigned type, const Win *w, const void *body, size_t n) {
    Head h = {type, w ? w->name : 0, (uint32_t)n};
    out.insert(out.end(), (const uint8_t *)&h, (const uint8_t *)(&h + 1));
    out.insert(out.end(), (const uint8_t *)body, (const uint8_t *)body + n);
}

// ---------------------------------------------------------------- what the daemon says
void Guid::pump() {
    for (;;) {
        size_t want = !version ? 4 : !screen_w ? 16 : sizeof(Head);
        if (screen_w && in.size() >= sizeof(Head)) {
            uint32_t n = word(in.data(), in.size(), 2);
            if (n > MOST) throw std::runtime_error("a message from dom0 that is too long");
            want += n;
        }
        if (in.size() < want) {
            size_t had = in.size();
            in.resize(want);
            size_t r = pipe.get(in.data() + had, want - had);
            in.resize(had + r);
            if (!r) break;
            continue;
        }
        std::vector<uint8_t> m;
        m.swap(in);
        if (!version) { version = word(m.data(), m.size(), 0); continue; }
        if (!screen_w) {
            screen_w = word(m.data(), m.size(), 0);
            screen_h = word(m.data(), m.size(), 1);
            if (!screen_w || !screen_h || screen_w > 65535 || screen_h > 65535) throw std::runtime_error("a strange screen in dom0");
            note("the GUI daemon speaks %u.%u, dom0's screen is %ux%u", version >> 16, version & 0xffff, screen_w, screen_h);
            ready = true;
            agent->screen((int)screen_w, (int)screen_h);
            if (!keyboard.empty()) agent->layout(keyboard);
            agent->ready();
            continue;
        }
        message(word(m.data(), m.size(), 0), word(m.data(), m.size(), 1), m.data() + sizeof(Head), m.size() - sizeof(Head));
    }
    flush();
}
void Guid::message(unsigned type, uint32_t window, const uint8_t *p, size_t n) {
    auto w = [&](unsigned i) { return word(p, n, i); };
    if (type == DESTROY) {                                      // it has forgotten the window, and with it the pictures
        auto g = gone.find(window);
        if (g == gone.end()) return;
        for (Pic *i : g->second) i->used = false;
        gone.erase(g);
        return;
    }
    if (type == KEYMAP_NOTIFY) {                                // the keys that are down; what we hold beyond them was let go elsewhere
        for (unsigned c = 8; c < 256; c++) if (held[c] && n >= 32 && !(p[c / 8] >> (c % 8) & 1)) key(c, false);
        return;
    }
    auto at = names.find(window);
    if (at == names.end()) return;                              // closed in the meantime
    Win *f = at->second;
    Id id = f->id;
    switch (type) {
    case CONFIGURE: configured(*f, (int32_t)w(0), (int32_t)w(1), (int)w(2), (int)w(3)); break;
    case WINDOW_DUMP_ACK:
        if (f->unread > 0) f->unread--;
        if (wants(id) && !f->fresh.empty()) agent->draw(id);
        break;
    case WINDOW_FLAGS: {
        uint32_t set = w(0), unset = w(1);
        if (set & FLAG_MINIMIZE) f->hidden = true;
        if (unset & FLAG_MINIMIZE) { f->hidden = false; agent->draw(id); }
        unsigned s = (f->states | (set & FLAG_FULLSCREEN ? FULLSCREEN : 0)) & ~(unset & FLAG_FULLSCREEN ? FULLSCREEN : 0);
        if (s != f->states) { f->states = s; agent->sized(id, f->asked ? f->asked_w : f->w, f->asked ? f->asked_h : f->h, s); }
        break;
    }
    case CLOSE: agent->close(id); break;
    case MOTION:
        under = f;
        if (pull.w) { pull.mx = (int32_t)w(0); pull.my = (int32_t)w(1); pull.moved = pull.w == f; pulled(false); break; }
        agent->motion(id, (int32_t)w(0), (int32_t)w(1));
        break;
    case BUTTON: {
        static const unsigned code[] = {0, 0x110, 0x112, 0x111, 0, 0, 0, 0, 0x113, 0x114};
        bool down = w(0) == 4;
        int x = (int32_t)w(1), y = (int32_t)w(2);
        unsigned b = w(4);
        if (pull.w) { if (!down && b == 1) { pull.mx = x; pull.my = y; pull.moved = pull.w == f; pulled(true); } break; }
        under = f;
        if (down && b == 1) { press_x = x; press_y = y; }
        agent->motion(id, x, y);
        if (b >= 4 && b <= 7) { if (down) agent->wheel(b == 4 ? -120 : b == 5 ? 120 : 0, b == 6 ? -120 : b == 7 ? 120 : 0); }       // X11 has buttons for it: pressing is the step, letting go is nothing
        else if (b < 10 && code[b]) agent->button(id, code[b], down);
        break;
    }
    case CROSSING: {
        unsigned mode = w(4), detail = w(5);
        if (mode == 1 || detail == 2 || pull.w) break;          // only a grab in dom0, or a part of the same window
        if (w(0) == 7) { under = f; f->cursor = -1; agent->enter(id); agent->motion(id, (int32_t)w(1), (int32_t)w(2)); }
        else if (w(0) == 8 && under == f) { under = nullptr; agent->leave(); }
        break;
    }
    case FOCUS: {
        unsigned mode = w(1);
        if (mode == 1 || mode == 2) break;
        if (w(0) == 9) { typing = f; agent->focus(id); }
        else if (w(0) == 10 && typing == f) {
            typing = nullptr;
            for (unsigned c = 8; c < 256; c++) if (held[c]) key(c, false);
            agent->focus(0);
            leave_pop_ups();
        }
        break;
    }
    case KEYPRESS: {
        uint32_t state = w(3), code = w(4), l = (state & 2) | (state & 16) | (state >> 13 & 3) << 8;
        if (l != locks_now) { locks_now = l; agent->locks(l & 2, l & 16, l >> 8); }
        if (code >= 8 && code < 256) key(code, w(0) == 2);
        break;
    }
    default: break;                                             // the clipboard, and what a later daemon may say
    }
}
void Guid::key(unsigned c, bool down) {
    bool was = held[c];
    held[c] = down;
    if (down || was) agent->key(c - 8, down, down && was);
}
void Guid::leave_pop_ups() {                                    // the user went elsewhere in dom0, which Windows can't see
    std::vector<Id> all;
    for (auto &w : wins) if (w.second->pop) all.push_back(w.first);
    for (Id i : all) if (win(i)) agent->dismissed(i);
}

// ---------------------------------------------------------------- places and sizes. dom0 has the last word; the daemon waits for its own message to come back
void Guid::configure(Win &f, int x, int y, int w, int h) {
    Place p = {x, y, (uint32_t)w, (uint32_t)h, f.pop};
    say(CONFIGURE, &f, &p, sizeof p);
}
void Guid::configured(Win &f, int x, int y, int w, int h) {
    if (w <= 0 || h <= 0 || w > MAX_W || h > MAX_H) return;
    bool big = !f.pop && w >= (int)screen_w * 95 / 100 && h >= (int)screen_h * 80 / 100;      // the daemon doesn't say "maximized"
    unsigned s = (f.states & ~MAXIMIZED) | (big ? MAXIMIZED : 0);
    if (big) { int a[4] = {x, y, w, h}; memcpy(area, a, sizeof area); }
    else if (!f.pop) { f.back_x = x; f.back_y = y; f.back_w = w; f.back_h = h; }
    f.asked_x = x; f.asked_y = y; f.asked_w = w; f.asked_h = h;
    if (w == f.w && h == f.h && s == f.states) {                // only moved: nothing to draw, and nothing that the agent has to know
        f.x = x; f.y = y;
        f.asked = false;
        configure(f, x, y, w, h);
        follow(f);
        return;
    }
    f.states = s;
    if (!f.asked) f.since = clock;
    f.asked = true;
    Id id = f.id;
    if (f.pop) answer(f);
    else agent->sized(id, w, h, s);
}
void Guid::answer(Win &f) {
    if (!f.asked) return;
    f.asked = false;
    f.x = f.asked_x; f.y = f.asked_y;
    configure(f, f.asked_x, f.asked_y, f.asked_w, f.asked_h);
    if (f.asked_w != f.w || f.asked_h != f.h) configure(f, f.x, f.y, f.w, f.h);     // Windows wanted another size
    follow(f);
}
void Guid::follow(Win &f) {                                     // pop-ups go along with their window
    for (auto &w : wins) {
        Win &c = *w.second;
        if (!c.pop || c.parent != f.id) continue;
        int x = f.x + c.px, y = f.y + c.py;
        if (x == c.x && y == c.y) continue;
        c.x = x; c.y = y;
        configure(c, x, y, c.w, c.h);
        follow(c);
    }
}
void Guid::tick(uint64_t ms) {
    clock = ms;
    for (auto &w : wins) if (w.second->asked && ms - w.second->since > 1000) answer(*w.second);      // a program that doesn't paint must not hold up dom0
    if (pull.w && pull.moved) pulled(false);
}

// The daemon's protocol can't say "the user drags this window now", so the window is moved from here, by what the mouse's place in it says. That place is only right
// again when dom0 has carried out the last step, so there is a pause between two steps, and what the mouse says in between is left out.
static const unsigned STEP_MS = 60;
void Guid::drag(Id id) { resize(id, 0); }
void Guid::resize(Id id, unsigned edge) {
    Win *f = win(id);
    if (!f || f->pop) return;
    pull.w = f; pull.edge = edge;
    pull.x = pull.mx = press_x; pull.y = pull.my = press_y;
    pull.x0 = f->x; pull.y0 = f->y; pull.w0 = f->w; pull.h0 = f->h;
    pull.next = 0; pull.moved = false;
}
void Guid::pulled(bool last) {
    Win &f = *pull.w;
    if (clock < pull.next && !last) return;
    int dx = pull.mx - pull.x, dy = pull.my - pull.y;
    bool early = clock < pull.next;
    pull.moved = false;
    if (!early && (dx || dy) && !f.asked) {
        pull.next = clock + STEP_MS;
        if (!pull.edge) { f.x += dx; f.y += dy; configure(f, f.x, f.y, f.w, f.h); follow(f); }
        else {
            int x = f.x, y = f.y, w = f.w, h = f.h;
            if (pull.edge & 4) { w -= dx; x += dx; } else if (pull.edge & 8) { w += dx; pull.x += dx; }
            if (pull.edge & 1) { h -= dy; y += dy; } else if (pull.edge & 2) { h += dy; pull.y += dy; }
            if (w > 0 && h > 0 && w <= MAX_W && h <= MAX_H) {
                f.asked = true; f.since = clock;
                f.asked_x = x; f.asked_y = y; f.asked_w = w; f.asked_h = h;
                agent->sized(f.id, w, h, f.states | (last ? 0 : RESIZING));
            }
        }
    }
    if (last) pull.w = nullptr;
}

// ---------------------------------------------------------------- what the agent wants
Guid::Win *Guid::win(Id id) { auto w = wins.find(id); return w == wins.end() ? nullptr : w->second.get(); }

void Guid::window(Id id, Id over, const std::string &name, const std::string &program, int w, int h) {
    if (!ready || win(id) || w <= 0 || h <= 0 || w > MAX_W || h > MAX_H) return;
    Win *f = (wins[id] = std::unique_ptr<Win>(new Win)).get(), *p = win(over);
    f->id = id; f->name = next++; f->w = w; f->h = h;
    names[f->name] = f;
    if (p && !p->pop) f->parent = over;
    f->x = p ? p->x + (p->w - w) / 2 : ((int)screen_w - w) / 2;                 // dom0's window manager has the last word
    f->y = p ? p->y + (p->h - h) / 2 : ((int)screen_h - h) / 2;
    f->x = clip(f->x, 0, (int)screen_w - w); f->y = clip(f->y, 0, (int)screen_h - h);
    struct { int32_t x, y; uint32_t w, h, parent, pop; } c = {f->x, f->y, (uint32_t)w, (uint32_t)h, 0, 0};
    say(CREATE, f, &c, sizeof c);
    char cls[128] = {};
    strncpy(cls, program.c_str(), 63);
    strncpy(cls + 64, program.c_str(), 63);
    say(WMCLASS, f, cls, sizeof cls);
    title(id, name);
}
bool Guid::popup(Id id, Id over, int x, int y, int w, int h, bool) {
    Win *p = win(over);
    if (!p || !p->mapped || win(id) || w <= 0 || h <= 0 || w > MAX_W || h > MAX_H) return false;
    Win *f = (wins[id] = std::unique_ptr<Win>(new Win)).get();
    f->id = id; f->name = next++; f->parent = over; f->pop = true;
    f->px = x; f->py = y; f->x = p->x + x; f->y = p->y + y; f->w = w; f->h = h;
    names[f->name] = f;
    struct { int32_t x, y; uint32_t w, h, parent, pop; } c = {f->x, f->y, (uint32_t)w, (uint32_t)h, 0, 1};
    say(CREATE, f, &c, sizeof c);
    return true;
}
void Guid::place(Id id, int x, int y, int w, int h) {
    Win *f = win(id), *p = f ? win(f->parent) : nullptr;
    if (!f || !f->pop || !p || w <= 0 || h <= 0 || w > MAX_W || h > MAX_H) return;
    f->px = x; f->py = y; f->x = p->x + x; f->y = p->y + y;
    if (w == f->w && h == f->h) configure(*f, f->x, f->y, w, h);                // otherwise the next picture says it
}
void Guid::title(Id id, const std::string &s) {
    Win *f = win(id);
    char t[128] = {};
    size_t n = std::min(s.size(), sizeof t - 1);
    while (n && n < s.size() && ((uint8_t)s[n] & 0xc0) == 0x80) n--;            // not through the middle of a letter
    memcpy(t, s.data(), n);
    if (f && !f->pop) say(WMNAME, f, t, sizeof t);
}
void Guid::limits(Id id, int minw, int minh, int maxw, int maxh) {
    Win *f = win(id);
    int l[4] = {minw, minh, maxw, maxh};
    if (!f || f->pop || !memcmp(l, f->limit, sizeof l)) return;
    memcpy(f->limit, l, sizeof l);
    uint32_t m[9] = {(minw > 0 || minh > 0 ? 16u : 0) | (maxw > 0 || maxh > 0 ? 32u : 0), (uint32_t)clip(minw, 1, MAX_W), (uint32_t)clip(minh, 1, MAX_H),
                     (uint32_t)(maxw > 0 ? clip(maxw, 1, MAX_W) : MAX_W), (uint32_t)(maxh > 0 ? clip(maxh, 1, MAX_H) : MAX_H)};
    say(WINDOW_HINTS, f, m, sizeof m);
}
void Guid::maximize(Id id, bool yes) {                          // the program's own button. The daemon has no word for it, so it's a size
    Win *f = win(id);
    if (!f || f->pop || yes == !!(f->states & MAXIMIZED)) return;
    int x = area[0], y = area[1], w = area[2], h = area[3];
    if (yes && !w) { w = (int)screen_w; h = (int)screen_h * 94 / 100; x = 0; y = (int)screen_h - h; }      // dom0's panel and title bar; the first time it's a guess
    if (!yes) { x = f->back_x; y = f->back_y; w = f->back_w; h = f->back_h; }
    if (!w || !h) return;
    if (yes) { f->back_x = f->x; f->back_y = f->y; f->back_w = f->w; f->back_h = f->h; }
    f->states = yes ? f->states | MAXIMIZED : f->states & ~MAXIMIZED;
    f->asked = true; f->since = clock;
    f->asked_x = x; f->asked_y = y; f->asked_w = w; f->asked_h = h;
    agent->sized(id, w, h, f->states);
}
void Guid::minimize(Id id) {
    Win *f = win(id);
    uint32_t m[2] = {FLAG_MINIMIZE, 0};
    if (f && !f->pop) say(WINDOW_FLAGS, f, m, sizeof m);
}
void Guid::close(Id id) {
    Win *f = win(id);
    if (!f) return;
    for (;;) {                                                  // the pop-ups on it first, the last one first
        Id child = 0;
        for (auto &w : wins) if (w.second->pop && w.second->parent == id) child = w.first;
        if (!child) break;
        close(child);
    }
    for (auto &w : wins) if (w.second->parent == id) w.second->parent = 0;
    if (under == f) under = nullptr;
    if (typing == f) typing = nullptr;
    if (pull.w == f) pull.w = nullptr;
    if (f->mapped) say(UNMAP, f, nullptr, 0);
    say(DESTROY, f, nullptr, 0);
    gone[f->name] = f->pics;
    names.erase(f->name);
    wins.erase(id);
}
void Guid::shape(Shape s) {                                     // in the numbers of X11's own cursors
    static const struct { Shape s; int x; } all[] = {{SHAPE_HELP, 92}, {SHAPE_HAND, 60}, {SHAPE_PROGRESS, 150}, {SHAPE_WAIT, 150}, {SHAPE_CROSS, 34}, {SHAPE_TEXT, 152}, {SHAPE_NO, 0},
                                                     {SHAPE_EW, 108}, {SHAPE_NS, 116}, {SHAPE_NESW, 12}, {SHAPE_NWSE, 14}, {SHAPE_ALL, 52}};
    if (!under) return;
    uint32_t c = 0;
    for (auto &a : all) if (a.s == s) c = 0x100 + (uint32_t)a.x;
    if (under->cursor == (int)c) return;
    under->cursor = (int)c;
    say(CURSOR, under, &c, 4);
}

// ---------------------------------------------------------------- pictures
bool Guid::wants(Id id) {
    Win *f = win(id);
    return f && !f->hidden && !f->unread;
}
void Guid::changed(Id id, Box b) {
    Win *f = win(id);
    if (!f) return;
    f->fresh.add(b);
    for (Pic *i : f->pics) i->stale.add(b);
}
void Guid::release(Win &f) { for (Pic *p : f.pics) p->used = false; f.pics.clear(); }
Guid::Pic *Guid::pic_for(Win &f, int w, int h) {                // one that dom0 doesn't look at. The pages stay granted for ever, and go to the next window that fits
    size_t need = ((size_t)w * h * 4 + 4095) & ~(size_t)4095;
    Pic *shown = f.pics.empty() ? nullptr : f.pics.back();
    for (size_t i = 0; i < f.pics.size();) {
        Pic *p = f.pics[i];
        if (p != shown && p->w == w && p->h == h) { f.pics.erase(f.pics.begin() + i); return p; }
        if (p != shown) { p->used = false; f.pics.erase(f.pics.begin() + i); } else i++;
    }
    Pic *best = nullptr;
    for (auto &p : pics) if (!p->used && p->mem.size >= need && p->mem.size <= need * 4 + (1 << 20) && (!best || p->mem.size < best->mem.size)) best = p.get();
    if (!best) {
        std::unique_ptr<Pic> n(new Pic);
        size_t size = (need + need / 4 + 0xfffff) & ~(size_t)0xfffff;
        size = std::min(size, (size_t)MAX_W * MAX_H * 4);
        if (!grants.make(size, &n->mem)) return nullptr;
        best = n.get();
        pics.push_back(std::move(n));
    }
    best->used = true;
    best->w = w; best->h = h;
    best->stale = {0, 0, w, h};
    return best;
}
bool Guid::picture(Id id, const uint8_t *from, size_t stride, int w, int h) {
    Win *f = win(id);
    if (!f || w <= 0 || h <= 0 || w > MAX_W || h > MAX_H || !wants(id)) return false;
    Pic *shown = f->pics.empty() ? nullptr : f->pics.back(), *p = shown;
    bool other = !shown || shown->w != w || shown->h != h;
    if (other) f->fresh = {0, 0, w, h};
    Box d = f->fresh;
    d.x0 = clip(d.x0, 0, w); d.x1 = clip(d.x1, 0, w); d.y0 = clip(d.y0, 0, h); d.y1 = clip(d.y1, 0, h);
    // A new picture makes the daemon map all its pages. For a small change, such as a letter, that costs more than it gives: it goes into the picture that is shown.
    bool whole = other || (long long)(d.x1 - d.x0) * (d.y1 - d.y0) * 4 > (long long)w * h;
    if (whole && !(p = pic_for(*f, w, h))) return false;
    Box s = p->stale;
    s.x0 = clip(s.x0, 0, w); s.x1 = clip(s.x1, 0, w); s.y0 = clip(s.y0, 0, h); s.y1 = clip(s.y1, 0, h);
    size_t row = (size_t)w * 4;
    if (!s.empty()) {
        for (int y = s.y0; y < s.y1; y++) memcpy(p->mem.p + y * row + 4 * (size_t)s.x0, from + y * stride + 4 * (size_t)s.x0, 4 * (size_t)(s.x1 - s.x0));
        grants.wrote(p->mem, s.y0 * row, (s.y1 - s.y0) * row);
    }
    p->stale = {};
    f->fresh = {};
    if (whole) {
        size_t pages = (row * h + 4095) / 4096;
        std::vector<uint32_t> m = {0, (uint32_t)w, (uint32_t)h, 24};
        m.insert(m.end(), p->mem.refs.begin(), p->mem.refs.begin() + pages);
        f->pics.push_back(p);
        say(WINDOW_DUMP, f, m.data(), m.size() * 4);
        if (version >= 0x10007) f->unread++;
    }
    if (w != f->w || h != f->h) {
        f->w = w; f->h = h;
        if (!f->asked) configure(*f, f->x, f->y, w, h);         // the program's own wish
    }
    answer(*f);
    if (!f->mapped) {
        Win *over = win(f->parent);
        uint32_t m[2] = {over ? over->name : 0, f->pop};
        say(MAP, f, m, sizeof m);
        f->mapped = true;
    }
    int32_t i[4] = {d.x0, d.y0, d.x1 - d.x0, d.y1 - d.y0};
    if (!d.empty()) say(SHMIMAGE, f, i, sizeof i);
    flush();
    return true;
}
std::string Guid::state(Id id) {
    Win *f = win(id);
    if (!f) return "not open";
    std::string s = std::to_string(f->w) + "x" + std::to_string(f->h) + " at " + std::to_string(f->x) + "," + std::to_string(f->y);
    if (f->asked) s += ", asked " + std::to_string(f->asked_w) + "x" + std::to_string(f->asked_h);
    if (f->unread) s += ", the daemon has to read";
    if (f->hidden) s += ", minimized";
    return s;
}
