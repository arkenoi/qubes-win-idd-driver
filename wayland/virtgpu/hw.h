// hw.h: the three kinds of Hardware. SPDX-License-Identifier: GPL-2.0-or-later
#pragma once
#include "vgpu.h"
#include <string>
Hardware *pretend(unsigned port, const std::string &dir);       // pretend/, for tests. Linux, and Windows programs under Wine
#ifdef _WIN32
Hardware *windows(uint64_t at, uint32_t port);                   // qvgpu.sys for the registers, Xen's xencontrol.dll for memory and the interrupt. port: dom0's event channel, 0 = none, look again every millisecond
void store(const std::string &path);                             // prints what the qube sees in xenstore from there on
#else
Hardware *linux_raw(uint64_t at, int);                      // a Linux qube, past its own driver: /dev/mem, /dev/xen/gntalloc, and no interrupt. Only for trying the preview's host
#endif
