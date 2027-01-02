// qvgpu.h: what a program says to qvgpu.sys. SPDX-License-Identifier: GPL-2.0-or-later
#pragma once
#define QVGPU_OPEN CTL_CODE(FILE_DEVICE_UNKNOWN, 0x900, METHOD_BUFFERED, FILE_READ_ACCESS | FILE_WRITE_ACCESS)     // in: ULONG64, where the registers are
#define QVGPU_GET  CTL_CODE(FILE_DEVICE_UNKNOWN, 0x901, METHOD_BUFFERED, FILE_READ_ACCESS)                         // in: ULONG register; out: ULONG value
#define QVGPU_SET  CTL_CODE(FILE_DEVICE_UNKNOWN, 0x902, METHOD_BUFFERED, FILE_WRITE_ACCESS)                        // in: ULONG register, ULONG value
#define QVGPU_SIZE 0x200        // bytes of registers
