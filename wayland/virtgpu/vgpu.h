// vgpu.h: the virtio-gpu device of a Qubes 4.4 preview qube, driven from an ordinary program. No Windows and no Xen in here: both are behind Hardware.
// The device reaches only memory that was lent to it page by page (grants), so a program that holds it can show dom0 no more than its own pages.
// Written from public descriptions: the virtio 1.x standard and Linux' include/uapi/linux/virtio_{mmio,ring,gpu}.h (BSD).
// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once
#include <stddef.h>
#include <stdint.h>
#include <deque>
#include <memory>
#include <stdexcept>
#include <string>
#include <vector>

struct Pages {                                  // memory that is lent to dom0, for reading and writing
    uint8_t *p = nullptr;
    size_t n = 0;                               // pages of 4096 bytes
    std::vector<uint64_t> at;                   // what the device calls each of them
};
inline uint64_t grant_address(uint32_t ref) { return 1ull << 63 | (uint64_t)ref << 12; }     // as in Linux' drivers/xen/grant-dma-ops.c

struct Hardware {
    virtual ~Hardware() {}
    virtual uint32_t get(unsigned reg) = 0;
    virtual void set(unsigned reg, uint32_t value) = 0;
    virtual bool pages(size_t n, Pages *out) = 0;               // zeroed. Never given back: dom0 may still have them mapped
    virtual void *event() = 0;                  // Windows' HANDLE, set by the device's interrupt
    virtual bool wait(unsigned ms) = 0;         // for that interrupt; false: it didn't come
    virtual void listen() = 0;                  // the next interrupt is welcome
};

struct Refused : std::runtime_error { using std::runtime_error::runtime_error; };   // the device said no to this one thing
struct Dead : std::runtime_error { using std::runtime_error::runtime_error; };      // the device doesn't answer, or asks to be started anew

class Gpu {
public:
    explicit Gpu(Hardware &hw) : hw(hw) {}
    void start();                               // also again: everything that the device knew is forgotten
    void stop();
    uint64_t offered() const { return offered_; }
    uint64_t agreed() const { return agreed_; }
    unsigned places() const { return num; }     // in its queue

    struct Cap { uint32_t id, version, size; };
    std::vector<Cap> caps();
    std::vector<uint8_t> cap(const Cap &);
    uint32_t context(uint32_t cap, const std::string &name);
    void end(uint32_t context);
    size_t blob_most() const;                   // bytes that one blob can have
    uint32_t blob(uint32_t context, const Pages &, uint32_t flags);     // made of our pages. Returns its number
    void attach(uint32_t context, uint32_t blob);
    void drop_host(uint32_t context, uint64_t id, uint64_t size);       // takes something from the host's table and throws it away
    static const size_t SUBMIT_MOST = 4096 - 32;
    void submit(uint32_t context, const void *head, size_t hn, const void *data = nullptr, size_t n = 0);       // doesn't wait
    uint64_t when(uint32_t context, unsigned ring, const void *cmd, size_t n);  // the same, and heard() is true once that ring of the context has something
    bool heard(uint64_t ticket) const { return ticket && ticket <= last && find(ticket) == nullptr; }
    void pump();                                // takes in what the device has finished
    void settle();                              // waits until the last submit() is answered
    Hardware &hw;
    enum { MAPPABLE = 1, SHAREABLE = 2, CROSS_DEVICE = 4 };

private:
    struct Order {                              // one command: a page for the question, a page for the answer
        uint8_t *q = nullptr, *a = nullptr;
        uint64_t qa = 0, aa = 0;
        uint64_t ticket = 0;                    // 0: free
        unsigned first = 0;
        bool waits = false, done = false;       // waits: ask() looks at the answer itself
    };
    uint64_t offered_ = 0, agreed_ = 0, last = 0, fence = 0, sent = 0;
    uint32_t align = 4096, num_caps = 0, next_blob = 1, next_context = 1;
    unsigned num = 0;
    uint16_t avail_at = 0, used_at = 0;
    Pages rings, lists;
    std::vector<Order> orders;
    std::vector<unsigned> spare;                // descriptors
    const Order *find(uint64_t ticket) const;
    Order &order();
    void descriptor(unsigned i, uint64_t at, uint32_t n, bool write, int next);
    void go(Order &, size_t qn, size_t more = 0);
    const uint8_t *ask(const void *q, size_t n, size_t more = 0);
    void simple(uint32_t type, uint32_t context, std::vector<uint32_t> words = {});
    void check(const uint8_t *answer, uint32_t type) const;
};
