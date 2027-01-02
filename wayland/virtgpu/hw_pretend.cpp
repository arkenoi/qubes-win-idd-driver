// hw_pretend.cpp: speaks with pretend/ in place of a device. SPDX-License-Identifier: GPL-2.0-or-later
#include "hw.h"
#include <string.h>
#include <stdio.h>
#include <algorithm>
#include <random>
#ifdef _WIN32
#include <winsock2.h>
#include <windows.h>
#else
#include <arpa/inet.h>
#include <fcntl.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <unistd.h>
typedef int SOCKET;
#define INVALID_SOCKET -1
#endif

namespace {
struct Pretend : Hardware {
    SOCKET s, line;
    std::string dir;
    uint32_t files = 0;
    std::vector<uint32_t> refs;
    static SOCKET to(unsigned port) {
        SOCKET c = socket(AF_INET, SOCK_STREAM, 0);
        sockaddr_in a = {};
        a.sin_family = AF_INET; a.sin_port = htons((uint16_t)port); a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        if (c == INVALID_SOCKET || connect(c, (sockaddr *)&a, sizeof a)) throw Dead("no pretend host");
        int one = 1;
        setsockopt(c, IPPROTO_TCP, TCP_NODELAY, (const char *)&one, sizeof one);
        return c;
    }
    uint32_t say(uint32_t op, uint32_t a, uint64_t b, const void *more = nullptr, size_t n = 0) {
        std::vector<char> m(16 + n);
        memcpy(&m[0], &op, 4); memcpy(&m[4], &a, 4); memcpy(&m[8], &b, 8);
        if (n) memcpy(&m[16], more, n);
        uint32_t v = 0;
        for (size_t i = 0; i < m.size();) { int k = (int)::send(s, &m[i], (int)(m.size() - i), 0); if (k <= 0) throw Dead("the pretend host went"); i += k; }
        for (int i = 0; i < 4;) { int k = (int)recv(s, (char *)&v + i, 4 - i, 0); if (k <= 0) throw Dead("the pretend host went"); i += k; }
        return v;
    }
    uint32_t get(unsigned r) override { return say(1, r, 0); }
    void set(unsigned r, uint32_t v) override { say(2, r, v); }
#ifdef _WIN32
    HANDLE ev = CreateEventW(nullptr, TRUE, FALSE, nullptr);
    static DWORD WINAPI ears(void *t) { Pretend *p = (Pretend *)t; char c[64]; while (recv(p->line, c, sizeof c, 0) > 0) SetEvent(p->ev); SetEvent(p->ev); return 0; }
    void *event() override { return ev; }
    bool wait(unsigned ms) override { return WaitForSingleObject(ev, ms) == WAIT_OBJECT_0; }
    void listen() override { ResetEvent(ev); }
#else
    void *event() override { return (void *)(intptr_t)line; }
    bool wait(unsigned ms) override { pollfd p = {line, POLLIN, 0}; return poll(&p, 1, (int)ms) > 0; }
    void listen() override { char c[64]; while (recv(line, c, sizeof c, MSG_DONTWAIT) == sizeof c) {} }
#endif
    bool pages(size_t n, Pages *out) override {
        std::string name = dir + "/" + std::to_string(files);
#ifdef _WIN32
        HANDLE f = CreateFileA(name.c_str(), GENERIC_READ | GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, nullptr, CREATE_ALWAYS, 0, nullptr);
        HANDLE m = CreateFileMappingA(f, nullptr, PAGE_READWRITE, 0, (DWORD)(n * 4096), nullptr);
        void *p = m ? MapViewOfFile(m, FILE_MAP_WRITE, 0, 0, n * 4096) : nullptr;
        if (!p) return false;
#else
        int f = open(name.c_str(), O_RDWR | O_CREAT | O_TRUNC, 0600);
        if (f < 0 || ftruncate(f, n * 4096)) return false;
        void *p = mmap(nullptr, n * 4096, PROT_READ | PROT_WRITE, MAP_SHARED, f, 0);
        if (p == MAP_FAILED) return false;
#endif
        static std::mt19937 any(1);
        std::vector<uint32_t> r(n);
        uint32_t from = 8 + (uint32_t)refs.size();
        for (size_t i = 0; i < n; i++) r[i] = from + (uint32_t)i;
        std::shuffle(r.begin(), r.end(), any);
        refs.insert(refs.end(), r.begin(), r.end());
        say(3, files++, n, r.data(), n * 4);
        out->p = (uint8_t *)p; out->n = n; out->at.clear();
        for (uint32_t i : r) out->at.push_back(grant_address(i));
        return true;
    }
    Pretend(unsigned port, const std::string &dir) : dir(dir) {
#ifdef _WIN32
        WSADATA d; WSAStartup(0x202, &d);
#endif
        s = to(port); line = to(port + 1);
#ifdef _WIN32
        CreateThread(nullptr, 0, ears, this, 0, nullptr);
#endif
    }
};
}
Hardware *pretend(unsigned port, const std::string &dir) { return new Pretend(port, dir); }
