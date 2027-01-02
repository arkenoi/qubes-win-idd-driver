#!/usr/bin/python3
"""bridge.py HOST PORT: for tests without Xen. Between wl-agent.exe --tcp and a real qubes-guid built with Qubes' socket transport: it is the qube's end of the
channel, passes all bytes on, and writes the pictures that come along into /dev/shm/grants, where qubes-guid's stand-in for granted pages looks.
SPDX-License-Identifier: GPL-2.0-or-later"""
import ctypes, mmap, os, select, socket, struct, sys, time
L = ctypes.CDLL("libvchan-socket.so", use_errno=True)
L.libvchan_server_init.restype = ctypes.c_void_p
L.libvchan_server_init.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_size_t, ctypes.c_size_t]
for f in "send read".split(): getattr(L, "libvchan_" + f).argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_size_t]
for f in "data_ready is_open fd_for_select wait".split(): getattr(L, "libvchan_" + f).argtypes = [ctypes.c_void_p]
os.makedirs("/dev/shm/grants", exist_ok=True)
v = L.libvchan_server_init(0, 6000, 4 << 20, 4 << 20)
while L.libvchan_is_open(v) != 1: time.sleep(.05)
for i in range(100):
    try: s = socket.create_connection((sys.argv[1], int(sys.argv[2]))); break
    except OSError: time.sleep(.2)
s.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
buf, hello, maps = bytearray(), False, {}
def store(pic, at, data):
    m = maps.get(pic)
    if not m or len(m) < at + len(data):
        fd = os.open(f"/dev/shm/grants/{pic}", os.O_RDWR | os.O_CREAT, 0o666)
        os.ftruncate(fd, max(os.fstat(fd).st_size, 1 << 20, (at + len(data) + 0xfffff) & ~0xfffff)); m = maps[pic] = mmap.mmap(fd, 0); os.close(fd)
    m[at:at + len(data)] = data
def out(b):
    b = bytes(b)
    if b and L.libvchan_send(v, b, len(b)) != len(b): sys.exit("qubes-guid went")
fd = L.libvchan_fd_for_select(v)
while True:
    r, _, _ = select.select([s, fd], [], [], 1)
    if fd in r: L.libvchan_wait(v)
    n = L.libvchan_data_ready(v)
    if n > 0:
        b = ctypes.create_string_buffer(n); n = L.libvchan_read(v, b, n); s.sendall(b.raw[:n])
    elif L.libvchan_is_open(v) != 1: sys.exit("qubes-guid hung up")
    if s in r:
        d = s.recv(1 << 20)
        if not d: sys.exit("the agent hung up")
        buf += d; i = 0; go = bytearray()
        if not hello and len(buf) >= 4: go += buf[:4]; i = 4; hello = True
        while hello and len(buf) - i >= 12:
            t, w, n = struct.unpack_from("<III", buf, i)
            if len(buf) - i < 12 + n: break
            if t == 1: pic, at = struct.unpack_from("<II", buf, i + 12); out(go); go = bytearray(); store(pic, at, memoryview(buf)[i + 20:i + 12 + n])
            else: go += buf[i:i + 12 + n]
            i += 12 + n
        out(go); del buf[:i]
