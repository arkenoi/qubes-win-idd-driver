// channel.cpp: see channel.h.
// SPDX-License-Identifier: GPL-2.0-or-later
#include "channel.h"
#include <string.h>
#include <algorithm>

enum { CROSS_DOMAIN = 5, WAYLAND = 1, CHANNEL_RING = 1 };
enum : uint8_t { INIT = 1, POLL = 3, SEND = 4, RECEIVE = 5, READ = 6, WRITE = 7 };
enum { ID_BLOB = 1, ID_WRITE_PIPE = 4, IDS = 28 };
struct Cmd { uint8_t cmd, ring; uint16_t size; uint32_t pad; };
struct Init { Cmd h; uint32_t query, channel, type; };
struct Letter { Cmd h; uint32_t ids, bytes, id[IDS], type[IDS], size[IDS]; };
struct Rw { Cmd h; uint32_t id, hang_up, bytes, pad; };
static_assert(sizeof(Init) == 20 && sizeof(Letter) == 352 && sizeof(Rw) == 24, "as the host has them");

// 8: crosvm's "make a handle for the guest's memory"
const std::vector<uint32_t> Channel::WAYS = {Gpu::MAPPABLE | Gpu::SHAREABLE, Gpu::SHAREABLE, Gpu::MAPPABLE | Gpu::SHAREABLE | Gpu::CROSS_DEVICE, Gpu::MAPPABLE | Gpu::SHAREABLE | 8};

size_t Channel::most() { return Gpu::SUBMIT_MOST - sizeof(Letter); }

bool Channel::connect() {
    try {
        gpu.start();
        for (auto &k : pictures.kept) { k.blob = 0; k.used = false; }
        caps = gpu.caps();
        auto c = std::find_if(caps.begin(), caps.end(), [](const Gpu::Cap &i) { return i.id == CROSS_DOMAIN; });
        if (c == caps.end()) throw Broken("the device has no cross-domain context");
        std::vector<uint8_t> b = gpu.cap(*c);
        uint32_t w[5] = {};
        memcpy(w, b.data(), std::min(b.size(), sizeof w));
        if (!(w[1] & 1u << WAYLAND)) throw Broken("the device leads to no Wayland socket");
        if (w[4]) throw Broken("the device wants rings in the host's memory, which this device can't show us");
        pictures.context = context = gpu.context(CROSS_DOMAIN, "windows");
        for (Pages *p : {&query, &heard}) if (!p->p && !gpu.hw.pages(1, p)) throw Broken("no memory for the channel");
        uint32_t q = gpu.blob(context, query, Gpu::MAPPABLE), h = gpu.blob(context, heard, Gpu::MAPPABLE);
        gpu.attach(context, q);
        gpu.attach(context, h);
        Init i = {{INIT, 0, sizeof i, 0}, q, h, WAYLAND};
        gpu.submit(context, &i, sizeof i);
        try { gpu.settle(); } catch (const Refused &) { throw Broken("the host finds no screen to connect to"); }
        listen();
        return true;
    } catch (const Broken &) { throw; } catch (const std::exception &e) { throw Broken(e.what()); }
}
void Channel::listen() {
    Cmd p = {POLL, CHANNEL_RING, sizeof p, 0};
    ticket = gpu.when(context, CHANNEL_RING, &p, sizeof p);
}

bool Pictures::make(size_t size, Piece *out) {
    size_t n = (size + 4095) / 4096;
    size_t best = kept.size();
    for (size_t i = 0; i < kept.size(); i++) if (!kept[i].used && kept[i].pages.n >= n && kept[i].pages.n <= n * 4 && (best == kept.size() || kept[i].pages.n < kept[best].pages.n)) best = i;
    if (best == kept.size()) {
        Kept k;
        if (!gpu.hw.pages(n, &k.pages)) return false;
        kept.push_back(std::move(k));
    }
    kept[best].used = true;
    out->file = (uint32_t)best + 1;
    out->p = kept[best].pages.p;
    out->size = kept[best].pages.n * 4096;
    return true;
}

void Channel::send(const uint32_t *files, size_t count, const void *bytes, size_t n) {
    if (count > IDS) throw std::logic_error("too many files at once");
    Letter l = {{SEND, CHANNEL_RING, (uint16_t)(sizeof l + n), 0}, (uint32_t)count, (uint32_t)n, {}, {}, {}};
    try {
        for (;;) {
            bool sure = true;
            for (size_t i = 0; i < count; i++) {
                Pictures::Kept &k = pictures.kept.at(files[i] - 1);
                if (!k.blob) {
                    k.blob = gpu.blob(context, k.pages, WAYS[way]);
                    gpu.attach(context, k.blob);
                }
                l.id[i] = k.blob; l.type[i] = ID_BLOB; l.size[i] = (uint32_t)(k.pages.n * 4096);
                sure = fixed;
            }
            if (sure) { gpu.submit(context, &l, sizeof l, bytes, n); return; }
            gpu.settle();                       // so that a refusal is about this one
            try {
                gpu.submit(context, &l, sizeof l, bytes, n);
                gpu.settle();                   // nothing has gone to the screen when the host refuses, so it can be said again
                fixed = true;
                return;
            } catch (const Refused &e) {
                note("way %u of making a file: %s", WAYS[way], e.what());
                if (++way == WAYS.size()) { way = 0; throw Broken("the host makes no file of our memory"); }
                for (size_t i = 0; i < count; i++) pictures.kept.at(files[i] - 1).blob = 0;
            }
        }
    } catch (const Broken &) { throw; } catch (const std::logic_error &) { throw; } catch (const std::exception &e) { throw Broken(e.what()); }
}

bool Channel::hear(std::vector<std::string> *letters, std::vector<uint8_t> *bytes) {
    letters->clear();
    bytes->clear();
    try {
        gpu.pump();
        if (!gpu.heard(ticket)) return false;
        // dom0 writes this page, and only between our asking and its answer. Copied once all the same
        std::vector<uint8_t> page(heard.p, heard.p + 4096);
        const Letter *l = (const Letter *)page.data();
        if (l->h.cmd == RECEIVE) {
            if (l->ids > IDS || l->bytes > 4096 - sizeof(Letter)) throw Broken("the host's letter makes no sense");
            if (!l->bytes) throw Broken("the screen hung up");
            bytes->assign(page.begin() + sizeof(Letter), page.begin() + sizeof(Letter) + l->bytes);
            for (uint32_t i = 0; i < l->ids; i++) {
                // A keyboard's layout as a file can only be seen in memory that the host shows us, and this device has none (no host_visible). The agent knows the
                // layout from Qubes itself. So these are only taken off the host's table, else its open files would run out
                if (l->type[i] == ID_BLOB) { try { gpu.drop_host(context, l->id[i], l->size[i]); } catch (const Refused &) {} }
                else if (l->type[i] == ID_WRITE_PIPE) { Rw w = {{WRITE, CHANNEL_RING, sizeof w, 0}, l->id[i], 1, 0, 0}; gpu.submit(context, &w, sizeof w); }
            }
        }
        listen();
        return true;
    } catch (const Broken &) { throw; } catch (const std::exception &e) { throw Broken(e.what()); }
}
