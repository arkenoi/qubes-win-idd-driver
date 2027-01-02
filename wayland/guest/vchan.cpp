// vchan.cpp: the real way to dom0: a vchan on the port where gui-agent.exe listens, and pages granted through xeniface.
// SPDX-License-Identifier: GPL-2.0-or-later
#include <windows.h>
#include <algorithm>
#include "pipes.h"
extern "C" {
#include <libvchan.h>
#include <xencontrol.h>
#include <qubesdb-client.h>
}
static uint64_t now() { return GetTickCount64(); }

static void said(int, const char *function, const wchar_t *format, va_list a) {
    wchar_t t[512];
    _vsnwprintf_s(t, 512, _TRUNCATE, format, a);
    note("%s: %ls", function, t);
}
struct Vchan : Pipe {
    libvchan_t *c = nullptr;
    void *event() override { return libvchan_fd_for_select(c); }
    bool connect() override {
        // opened and closed on the lowest processor only, as gui-agent's vchan.c has it: xenbus can hang when that happens on another one than where its events arrive
        DWORD_PTR mine = 0, all = 0, old = 0;
        if (GetProcessAffinityMask(GetCurrentProcess(), &mine, &all) && all) old = SetThreadAffinityMask(GetCurrentThread(), all & (~all + 1));
        if (c) libvchan_close(c);
        libvchan_register_logger((libvchan_logger_t *)said, XLL_WARNING);
        for (int i = 0; !(c = libvchan_server_init(0, 6000, 65536, 65536)) && i < 300; i++) {      // at most 1 MB, or it fails
            if (!i) note("no channel yet, error %lu", GetLastError());
            Sleep(1000);
        }
        if (old) SetThreadAffinityMask(GetCurrentThread(), old);
        if (!c) return false;
        while (libvchan_is_open(c) == VCHAN_WAITING) WaitForSingleObject(event(), 1000);
        libvchan_cleanup(c);                                    // its name in xenstore, so that the next daemon doesn't take this channel for a new one
        if (libvchan_is_open(c) != VCHAN_CONNECTED) throw Broken("the daemon went away at once");
        return true;
    }
    void put(const void *p, size_t n) override {
        const char *b = (const char *)p;
        uint64_t until = now() + 10000;
        while (n) {
            int room = libvchan_buffer_space(c);
            if (room > 0) {
                int r = libvchan_write(c, b, std::min<size_t>(n, room));
                if (r < 0) throw Broken("the channel broke");
                b += r; n -= r;
                until = now() + 10000;
                continue;
            }
            if (libvchan_is_open(c) != VCHAN_CONNECTED) throw Broken("the channel ended");
            if (now() > until) throw Broken("the daemon doesn't read");
            WaitForSingleObject(event(), 20);
            SetEvent(event());                                  // that may have been for something to read
        }
    }
    size_t get(void *p, size_t n) override {
        int there = libvchan_data_ready(c);
        if (there <= 0) {
            if (libvchan_is_open(c) != VCHAN_CONNECTED) throw Broken("the channel ended");
            return 0;
        }
        int r = libvchan_read(c, p, std::min<size_t>(n, there));
        if (r < 0) throw Broken("the channel broke");
        return r;
    }
};

// Windows' Xen driver ends a grant with the thread that asked for it, and never gives its numbers back. So one thread asks, lives as long as the agent, and nothing
// is ever ended. The call also leaves the driver an address on this thread's stack, to be written to later (grantowner.c has the story): the pad keeps it away
// from all that the thread does afterwards.
struct Granted : Grants {
    PXENCONTROL_CONTEXT xc = nullptr;
    HANDLE ask = CreateEventW(nullptr, FALSE, FALSE, nullptr), done = CreateEventW(nullptr, FALSE, FALSE, nullptr);
    Pages *todo = nullptr;
    DWORD result = 0;
    Granted() {
        CloseHandle(CreateThread(nullptr, 1 << 20, [](void *p) -> DWORD { ((Granted *)p)->run(); return 0; }, this, 0, nullptr));
        WaitForSingleObject(done, INFINITE);
        if (result) throw std::runtime_error("no xeniface, error " + std::to_string(result));
    }
    __declspec(noinline) DWORD permit() {
        volatile char pad[65536];
        pad[0] = 0;
        void *shared = nullptr;
        // dom0 only reads these; a later way to the screen may need write access, too
        DWORD e = XcGnttabPermitForeignAccess2(xc, 0, todo->p, (ULONG)todo->refs.size(), 0, 0, XENIFACE_GNTTAB_READONLY, &shared, (ULONG *)todo->refs.data());
        pad[sizeof pad - 1] = 0;
        return e;
    }
    void run() {
        result = XcOpen(nullptr, &xc);
        if (!result && !xc) result = ERROR_INVALID_HANDLE;
        SetEvent(done);
        while (!WaitForSingleObject(ask, INFINITE)) { result = permit(); SetEvent(done); }
    }
    bool make(size_t size, Pages *out) override {
        out->p = (uint8_t *)VirtualAlloc(nullptr, size, MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
        if (!out->p) return false;
        memset(out->p, 0, size);
        out->size = size;
        out->refs.resize(size / 4096);
        todo = out;
        SetEvent(ask);
        WaitForSingleObject(done, INFINITE);
        if (result) { note("granting %zu pages: error %lu", out->refs.size(), result); VirtualFree(out->p, 0, MEM_RELEASE); out->p = nullptr; return false; }
        return true;
    }
    void wrote(const Pages &, size_t, size_t) override { MemoryBarrier(); }
};
std::string vchan_layout() {                                     // dom0's keyboard, where gui-agent.exe finds it, too
    std::string is;
    if (qdb_handle_t q = qdb_open(nullptr)) {
        unsigned n = 0;
        if (char *v = qdb_read(q, (char *)"/keyboard-layout", &n)) { is.assign(v, n); qdb_free(v); }
        qdb_close(q);
    }
    return is;
}
Pipe *vchan_pipe() { return new Vchan; }
Grants *vchan_grants() { static Granted *one = new Granted; return one; }
