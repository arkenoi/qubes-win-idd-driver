// tcp.cpp: for tests without Xen. The other end is test/bridge.py, which has a real qubes-guid behind it. There is no shared memory, so pictures travel along
// as messages of a type that the daemon's protocol doesn't have: 1, with {picture, offset} before the bytes. The first "grant" is the picture's number.
// SPDX-License-Identifier: GPL-2.0-or-later
#include <winsock2.h>
#include <windows.h>
#include <algorithm>
#include "pipes.h"

struct Tcp : Pipe {
    SOCKET listener, s = INVALID_SOCKET;
    WSAEVENT ev = WSACreateEvent();
    explicit Tcp(int port) {
        WSADATA d;
        WSAStartup(MAKEWORD(2, 2), &d);
        ev = WSACreateEvent();
        listener = socket(AF_INET, SOCK_STREAM, 0);
        sockaddr_in a = {};
        a.sin_family = AF_INET;
        a.sin_port = htons((u_short)port);
        if (bind(listener, (sockaddr *)&a, sizeof a) || listen(listener, 1)) throw std::runtime_error("the port is taken");
    }
    bool connect() override {
        if (s != INVALID_SOCKET) closesocket(s);
        s = accept(listener, nullptr, nullptr);
        BOOL one = TRUE;
        int size = 4 << 20;
        setsockopt(s, IPPROTO_TCP, TCP_NODELAY, (char *)&one, sizeof one);
        setsockopt(s, SOL_SOCKET, SO_SNDBUF, (char *)&size, sizeof size);
        WSAEventSelect(s, ev, FD_READ | FD_CLOSE);
        return s != INVALID_SOCKET;
    }
    void *event() override { return ev; }
    void put(const void *p, size_t n) override {
        const char *c = (const char *)p;
        while (n) {
            int r = ::send(s, c, (int)std::min<size_t>(n, 1 << 20), 0);
            if (r > 0) { c += r; n -= r; continue; }
            if (WSAGetLastError() != WSAEWOULDBLOCK) throw Broken("the connection ended, error " + std::to_string(WSAGetLastError()));
            fd_set w;
            FD_ZERO(&w);
            FD_SET(s, &w);
            timeval t = {10, 0};
            if (select(0, nullptr, &w, nullptr, &t) != 1) throw Broken("the daemon doesn't read");
        }
    }
    size_t get(void *p, size_t n) override {
        WSAResetEvent(ev);                                      // recv sets it again if more is there
        int r = recv(s, (char *)p, (int)n, 0);
        if (r > 0) return r;
        if (r == 0 || WSAGetLastError() != WSAEWOULDBLOCK) throw Broken("the connection ended, error " + std::to_string(WSAGetLastError()));
        return 0;
    }
};
struct Pushed : Grants {
    Pipe &pipe;
    uint32_t next = 1;
    explicit Pushed(Pipe &p) : pipe(p) {}
    bool make(size_t size, Pages *out) override {
        out->p = (uint8_t *)VirtualAlloc(nullptr, size, MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
        out->size = size;
        out->refs.resize(size / 4096);
        for (size_t i = 0; i < out->refs.size(); i++) out->refs[i] = i ? (uint32_t)i : next;
        next++;
        return out->p != nullptr;
    }
    void wrote(const Pages &b, size_t at, size_t n) override {
        uint32_t h[5] = {1, 0, (uint32_t)n + 8, b.refs[0], (uint32_t)at};
        pipe.put(h, sizeof h);
        pipe.put(b.p + at, n);
    }
};
Pipe *tcp_pipe(int port) { return new Tcp(port); }
Grants *tcp_grants(Pipe &p) { return new Pushed(p); }
