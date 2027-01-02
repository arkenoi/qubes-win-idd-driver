// hw_windows.cpp: the device of a Windows qube. Its registers come from qvgpu.sys; memory and the interrupt from Xen's own interface driver, which
// Qubes' Windows tools bring along (xencontrol.dll). That driver allocates the pages and lends them to dom0. SPDX-License-Identifier: GPL-2.0-or-later
#include "hw.h"
#include <windows.h>
#include <winioctl.h>
#include <stdio.h>
#include <string.h>
#include "driver/qvgpu.h"

namespace {
struct Xen {                                    // declarations as in xeniface's include/xencontrol.h
    typedef void Logger(int, const char *, const wchar_t *, va_list);
    HMODULE dll = LoadLibraryW(L"xencontrol.dll");
    void *c = nullptr;
    DWORD (*Open)(Logger *, void **);
    DWORD (*Permit)(void *, USHORT, ULONG, ULONG, ULONG, int, void **, ULONG *);
    DWORD (*Bind)(void *, USHORT, ULONG, HANDLE, BOOL, ULONG *);
    DWORD (*Read)(void *, const char *, DWORD, char *);
    DWORD (*Directory)(void *, const char *, DWORD, char *);
    template <class F> void find(F &f, const char *name) { f = (F)(void *)GetProcAddress(dll, name); if (!f) throw Dead(std::string("xencontrol.dll has no ") + name); }
    static void quiet(int, const char *, const wchar_t *, va_list) {}
    Xen() {
        if (!dll) throw Dead("no xencontrol.dll: are Qubes' Windows tools installed?");
        find(Open, "XcOpen"); find(Permit, "XcGnttabPermitForeignAccess"); find(Bind, "XcEvtchnBindInterdomain");
        find(Read, "XcStoreRead"); find(Directory, "XcStoreDirectory");
        if (DWORD e = Open(quiet, &c)) throw Dead("Xen's interface driver doesn't open: error " + std::to_string(e));
    }
};
struct Windows : Hardware {
    HANDLE dev = CreateFileW(L"\\\\.\\qvgpu", GENERIC_READ | GENERIC_WRITE, 0, nullptr, OPEN_EXISTING, 0, nullptr);
    HANDLE ev = CreateEventW(nullptr, TRUE, FALSE, nullptr);
    ULONG local = 0;
    std::unique_ptr<Xen> x;
    DWORD io(DWORD code, void *in, DWORD n, void *out = nullptr, DWORD m = 0) { DWORD k; return DeviceIoControl(dev, code, in, n, out, m, &k, nullptr) ? 0 : GetLastError(); }
    Windows(uint64_t at, uint32_t port) {
        if (dev == INVALID_HANDLE_VALUE) throw Dead("qvgpu.sys doesn't open: error " + std::to_string(GetLastError()));
        if (DWORD e = io(QVGPU_OPEN, &at, sizeof at)) throw Dead("qvgpu.sys refuses this address: error " + std::to_string(e));
        x.reset(new Xen);
        if (port) if (DWORD e = x->Bind(x->c, 0, port, ev, FALSE, &local)) throw Dead("dom0's event channel doesn't bind: error " + std::to_string(e));
    }
    uint32_t get(unsigned r) override { ULONG in = r, v = 0; if (DWORD e = io(QVGPU_GET, &in, 4, &v, 4)) throw Dead("reading a register: error " + std::to_string(e)); return v; }
    void set(unsigned r, uint32_t v) override { ULONG in[] = {r, v}; if (DWORD e = io(QVGPU_SET, in, 8)) throw Dead("writing a register: error " + std::to_string(e)); }
    void *event() override { return ev; }
    bool wait(unsigned ms) override { if (local) return WaitForSingleObject(ev, ms) == WAIT_OBJECT_0; Sleep(ms ? 1 : 0); return true; }
    void listen() override { ResetEvent(ev); }                    // xeniface unmasks the channel itself
    bool pages(size_t n, Pages *out) override {
        std::vector<ULONG> refs(n);
        void *p = nullptr;
        if (x->Permit(x->c, 0, (ULONG)n, 0, 0, 0, &p, refs.data())) return false;
        memset(p, 0, n * 4096);
        out->p = (uint8_t *)p; out->n = n; out->at.clear();
        for (ULONG r : refs) out->at.push_back(grant_address(r));
        return true;
    }
};
void tree(Xen &x, const std::string &path, int deep) {
    char v[1024] = "";
    DWORD e = x.Read(x.c, path.c_str(), sizeof v - 1, v);
    printf("%s = %s\n", path.c_str(), e ? ("(error " + std::to_string(e) + ")").c_str() : v);
    std::vector<char> d(65536, 0);
    if (deep > 6 || x.Directory(x.c, path.c_str(), (DWORD)d.size() - 2, d.data())) return;
    for (const char *s = d.data(); *s; s += strlen(s) + 1) tree(x, path + "/" + s, deep + 1);
}
}
Hardware *windows(uint64_t at, uint32_t port) { return new Windows(at, port); }
void store(const std::string &path) { Xen x; tree(x, path, 0); }
