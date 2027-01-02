// vgpu.cpp: see vgpu.h.
// SPDX-License-Identifier: GPL-2.0-or-later
#include "vgpu.h"
#include <string.h>
#include <algorithm>
#include <atomic>
#include <chrono>

enum { MAGIC = 0x000, VERSION = 0x004, DEVICE = 0x008, OFFERS = 0x010, OFFERS_SEL = 0x014, TAKES = 0x020, TAKES_SEL = 0x024, QUEUE_SEL = 0x030, QUEUE_MAX = 0x034,
       QUEUE_NUM = 0x038, QUEUE_READY = 0x044, NOTIFY = 0x050, IRQ = 0x060, IRQ_ACK = 0x064, STATUS = 0x070, DESC = 0x080, AVAIL = 0x090, USED = 0x0a0, CONFIG = 0x100 };
enum { ACKNOWLEDGE = 1, DRIVER = 2, DRIVER_OK = 4, FEATURES_OK = 8, NEEDS_RESET = 64, FAILED = 128 };
enum { UNREF = 0x0102, CAPSET_INFO = 0x0108, CAPSET = 0x0109, CREATE_BLOB = 0x010c, CTX_CREATE = 0x0200, CTX_DESTROY = 0x0201, CTX_ATTACH = 0x0202, SUBMIT = 0x0207,
       OK = 0x1100, OK_CAPSET_INFO = 0x1102, OK_CAPSET = 0x1103 };
static const uint64_t VIRGL = 1 << 0, BLOB = 1 << 3, CONTEXT_INIT = 1 << 4, BLOB_ALIGNMENT = 1 << 5, MODERN = 1ull << 32, TRANSLATED = 1ull << 33;
static const uint64_t NEEDED = VIRGL | BLOB | CONTEXT_INIT | MODERN | TRANSLATED;
static const unsigned WAIT = 5000;              // ms, for an answer

struct Head { uint32_t type, flags; uint64_t fence; uint32_t context; uint8_t ring, pad[3]; };
struct Desc { uint64_t at; uint32_t n; uint16_t flags, next; };
static_assert(sizeof(Head) == 24 && sizeof(Desc) == 16, "as the device has them");

static std::string hex(uint64_t v) { char b[24]; snprintf(b, sizeof b, "0x%llx", (unsigned long long)v); return b; }

void Gpu::stop() {
    hw.set(STATUS, 0);
    for (unsigned i = 0; hw.get(STATUS) != 0; i++) { if (i == 1000) throw Dead("the device doesn't stop"); hw.wait(1); }
}
void Gpu::start() {
    if (hw.get(MAGIC) != 0x74726976 || hw.get(VERSION) != 2 || hw.get(DEVICE) != 16) throw Dead("no virtio-gpu there");
    stop();
    hw.set(STATUS, ACKNOWLEDGE);
    hw.set(STATUS, ACKNOWLEDGE | DRIVER);
    hw.set(OFFERS_SEL, 0); offered_ = hw.get(OFFERS);
    hw.set(OFFERS_SEL, 1); offered_ |= (uint64_t)hw.get(OFFERS) << 32;
    if ((offered_ & NEEDED) != NEEDED) { hw.set(STATUS, FAILED); throw Dead("the device lacks features: it offers " + hex(offered_)); }
    agreed_ = offered_ & (NEEDED | BLOB_ALIGNMENT);
    hw.set(TAKES_SEL, 0); hw.set(TAKES, (uint32_t)agreed_);
    hw.set(TAKES_SEL, 1); hw.set(TAKES, (uint32_t)(agreed_ >> 32));
    hw.set(STATUS, ACKNOWLEDGE | DRIVER | FEATURES_OK);
    if (!(hw.get(STATUS) & FEATURES_OK)) { hw.set(STATUS, FAILED); throw Dead("the device doesn't agree to " + hex(agreed_)); }

    hw.set(QUEUE_SEL, 0);
    unsigned most = hw.get(QUEUE_MAX);
    for (num = 256; num > most; num /= 2) {}    // 256: each of the ring's three parts fits into one page then
    if (num < 8) throw Dead("the device's queue is too small");
    if (!rings.p && !hw.pages(3, &rings)) throw Dead("no memory for the device's queue");
    memset(rings.p, 0, 3 * 4096);
    avail_at = used_at = 0;
    hw.set(QUEUE_NUM, num);
    const unsigned to[] = {DESC, AVAIL, USED};
    for (int i = 0; i < 3; i++) { hw.set(to[i], (uint32_t)rings.at[i]); hw.set(to[i] + 4, (uint32_t)(rings.at[i] >> 32)); }
    hw.set(QUEUE_READY, 1);
    spare.clear();
    for (unsigned i = num; i--;) spare.push_back(i);
    if (orders.empty()) {
        Pages p;
        unsigned count = std::min(num / 4, 32u);
        if (!hw.pages(count * 2, &p)) throw Dead("no memory for commands");
        orders.resize(count);
        for (unsigned i = 0; i < count; i++) { orders[i].q = p.p + i * 8192; orders[i].a = orders[i].q + 4096; orders[i].qa = p.at[i * 2]; orders[i].aa = p.at[i * 2 + 1]; }
    }
    for (Order &o : orders) { o.ticket = 0; o.waits = o.done = false; }
    num_caps = hw.get(CONFIG + 12);
    align = agreed_ & BLOB_ALIGNMENT ? std::max(4096u, hw.get(CONFIG + 16)) : 4096;
    hw.listen();
    hw.set(STATUS, ACKNOWLEDGE | DRIVER | FEATURES_OK | DRIVER_OK);
}

// ---------------------------------------------------------------- the queue
const Gpu::Order *Gpu::find(uint64_t ticket) const {
    for (const Order &o : orders) if (o.ticket == ticket) return &o;
    return nullptr;
}
void Gpu::pump() {
    hw.listen();                                // first: what comes from here on sets the event again
    if (uint32_t why = hw.get(IRQ)) hw.set(IRQ_ACK, why);
    if (hw.get(STATUS) & NEEDS_RESET) throw Dead("the device asks to be started anew");
    volatile uint16_t *used = (uint16_t *)(rings.p + 2 * 4096);
    while (used_at != used[1]) {
        std::atomic_thread_fence(std::memory_order_acquire);
        uint32_t id = *(volatile uint32_t *)(rings.p + 2 * 4096 + 4 + 8 * (used_at % num));
        used_at++;
        Order *o = nullptr;
        for (Order &i : orders) if (i.ticket && !i.done && i.first == id) o = &i;
        if (!o) throw Dead("the device answers what nobody asked");
        Desc *d = (Desc *)rings.p;
        for (unsigned i = id;;) { spare.push_back(i); if (!(d[i].flags & 1)) break; i = d[i].next; }
        if (o->waits) { o->done = true; continue; }
        o->ticket = 0;
        check(o->a, OK);
    }
}
Gpu::Order &Gpu::order() {                      // a free one; waits for it when the host is slow
    auto until = std::chrono::steady_clock::now() + std::chrono::milliseconds(WAIT);
    for (;;) {
        for (Order &o : orders) if (!o.ticket) return o;
        pump();
        for (Order &o : orders) if (!o.ticket) return o;
        if (std::chrono::steady_clock::now() > until) throw Dead("the device's queue stays full");
        hw.wait(50);
    }
}
void Gpu::descriptor(unsigned i, uint64_t at, uint32_t n, bool write, int next) {
    Desc *d = (Desc *)rings.p + i;
    d->at = at; d->n = n;
    d->flags = (uint16_t)((next >= 0 ? 1 : 0) | (write ? 2 : 0));
    d->next = (uint16_t)std::max(next, 0);
}
void Gpu::go(Order &o, size_t qn, size_t more) {     // more: bytes of lists that belong to the question
    size_t count = 2 + (more + 4095) / 4096;
    auto until = std::chrono::steady_clock::now() + std::chrono::milliseconds(WAIT);
    while (spare.size() < count) {
        pump();
        if (spare.size() >= count) break;
        if (std::chrono::steady_clock::now() > until) throw Dead("the device's queue stays full");
        hw.wait(50);
    }
    std::vector<unsigned> d(spare.end() - count, spare.end());
    spare.resize(spare.size() - count);
    descriptor(d[0], o.qa, (uint32_t)qn, false, (int)d[1]);
    for (size_t i = 1; i + 1 < count; i++) descriptor(d[i], lists.at[i - 1], (uint32_t)std::min<size_t>(4096, more - (i - 1) * 4096), false, (int)d[i + 1]);
    descriptor(d[count - 1], o.aa, 4096, true, -1);
    memset(o.a, 0, 24);
    o.first = d[0]; o.done = false; o.ticket = ++last;
    uint16_t *avail = (uint16_t *)(rings.p + 4096);
    avail[2 + avail_at % num] = (uint16_t)d[0];
    std::atomic_thread_fence(std::memory_order_release);
    ((volatile uint16_t *)avail)[1] = ++avail_at;
    std::atomic_thread_fence(std::memory_order_seq_cst);
    hw.set(NOTIFY, 0);
}
void Gpu::check(const uint8_t *a, uint32_t type) const {
    uint32_t t = ((const Head *)a)->type;
    if (t != type) throw Refused("the device refuses: " + hex(t));
}
const uint8_t *Gpu::ask(const void *q, size_t n, size_t more) {     // the answer stays valid until the next question
    Order &o = order();
    memcpy(o.q, q, n);
    o.waits = true;
    go(o, n, more);
    auto until = std::chrono::steady_clock::now() + std::chrono::milliseconds(WAIT);
    for (;;) {
        pump();
        if (o.done) break;
        if (std::chrono::steady_clock::now() > until) throw Dead("the device doesn't answer");
        hw.wait(50);
    }
    o.waits = o.done = false; o.ticket = 0;
    return o.a;
}

// ---------------------------------------------------------------- commands
void Gpu::simple(uint32_t type, uint32_t context, std::vector<uint32_t> words) {
    Head h = {type, 0, 0, context, 0, {}};
    std::vector<uint8_t> b((uint8_t *)&h, (uint8_t *)(&h + 1));
    b.insert(b.end(), (uint8_t *)words.data(), (uint8_t *)(words.data() + words.size()));
    check(ask(b.data(), b.size()), OK);
}
std::vector<Gpu::Cap> Gpu::caps() {
    std::vector<Cap> v;
    for (uint32_t i = 0; i < num_caps && i < 64; i++) {
        struct { Head h; uint32_t index, pad; } q = {{CAPSET_INFO, 0, 0, 0, 0, {}}, i, 0};
        const uint8_t *a = ask(&q, sizeof q);
        check(a, OK_CAPSET_INFO);
        Cap c;
        memcpy(&c, a + 24, sizeof c);
        v.push_back(c);
    }
    return v;
}
std::vector<uint8_t> Gpu::cap(const Cap &c) {
    struct { Head h; uint32_t id, version; } q = {{CAPSET, 0, 0, 0, 0, {}}, c.id, c.version};
    const uint8_t *a = ask(&q, sizeof q);
    check(a, OK_CAPSET);
    return std::vector<uint8_t>(a + 24, a + 24 + std::min<size_t>(c.size, 4096 - 24));
}
uint32_t Gpu::context(uint32_t cap, const std::string &name) {
    struct { Head h; uint32_t n, init; char name[64]; } q = {{CTX_CREATE, 0, 0, next_context, 0, {}}, (uint32_t)std::min<size_t>(name.size(), 63), cap, {}};
    memcpy(q.name, name.data(), q.n);
    check(ask(&q, sizeof q), OK);
    return next_context++;
}
void Gpu::end(uint32_t c) { simple(CTX_DESTROY, c); }
void Gpu::attach(uint32_t c, uint32_t b) { simple(CTX_ATTACH, c, {b, 0}); }
size_t Gpu::blob_most() const { return std::min<size_t>((num / 2) * (4096 / 16), 16384) * 4096; }   // one entry of a list for each page, in the worst case
struct Create { Head h; uint32_t id, mem, flags, entries; uint64_t host; uint64_t size; };
uint32_t Gpu::blob(uint32_t c, const Pages &m, uint32_t flags) {
    if (m.n * 4096 > blob_most() || m.n * 4096 % align) throw Refused("a blob of this size isn't possible");
    struct Entry { uint64_t at; uint32_t n, pad; };
    std::vector<Entry> list;
    for (uint64_t at : m.at) {
        if (!list.empty() && list.back().at + list.back().n == at) list.back().n += 4096;
        else list.push_back({at, 4096, 0});
    }
    size_t bytes = list.size() * sizeof(Entry);
    if (lists.n * 4096 < bytes && !hw.pages((bytes + 4095) / 4096, &lists)) throw Refused("no memory for a list of pages");
    memcpy(lists.p, list.data(), bytes);        // free again: ask() has waited for the one before
    Create q = {{CREATE_BLOB, 0, 0, c, 0, {}}, next_blob, 1, flags, (uint32_t)list.size(), 0, m.n * 4096};
    check(ask(&q, sizeof q, bytes), OK);
    return next_blob++;
}
void Gpu::drop_host(uint32_t c, uint64_t id, uint64_t size) {
    Create q = {{CREATE_BLOB, 0, 0, c, 0, {}}, next_blob, 2, 0, 0, id, (size + 4095) & ~4095ull};
    check(ask(&q, sizeof q), OK);
    simple(UNREF, 0, {next_blob++, 0});
}
void Gpu::submit(uint32_t c, const void *head, size_t hn, const void *data, size_t n) {
    if (hn + n > SUBMIT_MOST) throw std::logic_error("a command that is too long");
    Order &o = order();
    struct { Head h; uint32_t size, fences; } q = {{SUBMIT, 0, 0, c, 0, {}}, (uint32_t)(hn + n), 0};
    memcpy(o.q, &q, 32); memcpy(o.q + 32, head, hn);
    if (n) memcpy(o.q + 32 + hn, data, n);
    go(o, 32 + hn + n);
    sent = o.ticket;
}
void Gpu::settle() {
    auto until = std::chrono::steady_clock::now() + std::chrono::milliseconds(WAIT);
    for (pump(); !heard(sent); pump()) {
        if (std::chrono::steady_clock::now() > until) throw Dead("the device doesn't answer");
        hw.wait(50);
    }
}
uint64_t Gpu::when(uint32_t c, unsigned ring, const void *cmd, size_t n) {
    Order &o = order();
    struct { Head h; uint32_t size, fences; } q = {{SUBMIT, 1 | 2, ++fence, c, (uint8_t)ring, {}}, (uint32_t)n, 0};
    memcpy(o.q, &q, 32); memcpy(o.q + 32, cmd, n);
    go(o, 32 + n);
    return o.ticket;
}
