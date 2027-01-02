// hw_linux.cpp: a Linux qube's virtio-gpu, driven from a program the way Windows will do it: registers through /dev/mem, pages through /dev/xen/gntalloc.
// The qube's own driver has to be unbound first. There is no interrupt here, so wait() sleeps a little. SPDX-License-Identifier: GPL-2.0-or-later
#include "hw.h"
#include <fcntl.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <unistd.h>

namespace {
struct Alloc { uint16_t domain, flags; uint32_t count; uint64_t index; uint32_t refs[1]; };      // struct ioctl_gntalloc_alloc_gref, include/uapi/xen/gntalloc.h
struct Raw : Hardware {
    volatile uint32_t *regs;
    explicit Raw(uint64_t at) {
        int f = open("/dev/mem", O_RDWR | O_SYNC);
        void *p = f < 0 ? MAP_FAILED : mmap(nullptr, 4096, PROT_READ | PROT_WRITE, MAP_SHARED, f, (off_t)(at & ~4095ull));
        if (p == MAP_FAILED) throw Dead("/dev/mem doesn't let us at the registers");
        regs = (volatile uint32_t *)((char *)p + (at & 4095));
    }
    uint32_t get(unsigned r) override { return regs[r / 4]; }
    void set(unsigned r, uint32_t v) override { regs[r / 4] = v; }
    void *event() override { return nullptr; }
    bool wait(unsigned ms) override { usleep(ms ? 500 : 0); return true; }
    void listen() override {}
    bool pages(size_t n, Pages *out) override {
        int f = open("/dev/xen/gntalloc", O_RDWR);      // one for each piece: its pages start at 0
        std::vector<uint8_t> b(sizeof(Alloc) + 4 * n);
        Alloc *a = (Alloc *)b.data();
        a->domain = 0; a->flags = 1; a->count = (uint32_t)n;     // 1: writable
        if (f < 0 || ioctl(f, _IOC(_IOC_NONE, 'G', 5, 24), a)) { if (f >= 0) close(f); return false; }
        void *p = mmap(nullptr, n * 4096, PROT_READ | PROT_WRITE, MAP_SHARED, f, (off_t)a->index);
        if (p == MAP_FAILED) { close(f); return false; }
        memset(p, 0, n * 4096);
        out->p = (uint8_t *)p; out->n = n; out->at.clear();
        for (size_t i = 0; i < n; i++) out->at.push_back(grant_address(a->refs[i]));
        return true;
    }
};
}
Hardware *linux_raw(uint64_t at, int) { return new Raw(at); }
