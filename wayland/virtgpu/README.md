# Windows windows through virtio-gpu (prototype)

Qubes 4.4's preview gives a qube a virtio-gpu device whose other end, in dom0, speaks Wayland and passes on graphics
commands. This folder lets a Windows program use that device. It is an experiment: not part of a release, not installed
by anything.

| file | what it does |
|---|---|
| `driver/qvgpu.c` | a very small kernel driver: lets one program of an administrator at the device's registers, nothing else, and stops the device when that program goes |
| `vgpu.*` | the device itself: queue, contexts, shared memory (blobs). An ordinary program's code |
| `channel.*` | a Wayland connection through the device, and pictures that dom0 reads straight from our memory. Implements `Link` and `Memory` of `../guest/wayland.h` |
| `hw_windows.cpp` | registers from the driver; memory and the interrupt from Xen's own interface driver, which Qubes' Windows tools bring |
| `hw_linux.cpp` | the same from a Linux qube, past its own driver, to try a real host without Windows |
| `hw_pretend.cpp`, `pretend/` | a host for tests anywhere: the virtio registers and queue, strict about every address, with the public rutabaga library behind them |
| `show.cpp` | draws a window and a pop-up, and measures |

Nothing new runs in dom0. The device reaches only pages that the program lent to it, never other memory of the qube.

Known limits
- No 3D yet. The device offers it ("DRM native context"), but no Windows driver for that exists anywhere.
- The device's address is given by hand until we know how the preview announces it to a qube without a Linux kernel.
- If the program is killed, Xen's interface driver takes the lent pages back while dom0 may still hold them. Ending it
  normally stops the device first.
- The driver is test-signed: only for test qubes.

Build and try without Qubes:

    g++ -std=c++17 -O2 -o show show.cpp vgpu.cpp channel.cpp hw_pretend.cpp hw_linux.cpp ../guest/wayland.cpp
    (cd pretend && cargo build --release)
    pretend/try.sh 7000 -- ./show draw 4 pretend 7000 /dev/shm/vg7000
