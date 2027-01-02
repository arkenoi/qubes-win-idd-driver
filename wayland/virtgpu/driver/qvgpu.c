// qvgpu.sys: lets one program of an administrator at the registers of this qube's virtio-gpu, and does nothing else.
// It opens only an address that isn't memory and where a virtio-gpu answers. When the program goes, however it goes, the device is stopped.
// Loaded as a plain service, without an INF: sc create qvgpu type= kernel start= demand binPath= C:\...\qvgpu.sys
// SPDX-License-Identifier: GPL-2.0-or-later
#include <ntddk.h>
#include <wdmsec.h>
#include "qvgpu.h"

#define STATUS_REGISTER 0x070

DRIVER_INITIALIZE DriverEntry;
static DRIVER_UNLOAD Unload;
static DRIVER_DISPATCH Open, Close, Cleanup, Control;

static const GUID Class = {0x6d0c9f5a, 0x51c7, 0x4f0e, {0x9a, 0x53, 0x2e, 0x0b, 0x7c, 0x41, 0xd8, 0x16}};
static UNICODE_STRING Name = RTL_CONSTANT_STRING(L"\\Device\\qvgpu"), Link = RTL_CONSTANT_STRING(L"\\DosDevices\\qvgpu");
static FAST_MUTEX Lock;
static volatile ULONG *Registers;

static NTSTATUS Done(PIRP Irp, NTSTATUS Status, ULONG_PTR Bytes)
{
    Irp->IoStatus.Status = Status;
    Irp->IoStatus.Information = Bytes;
    IoCompleteRequest(Irp, IO_NO_INCREMENT);
    return Status;
}

static BOOLEAN IsMemory(ULONG64 At)
{
    PPHYSICAL_MEMORY_RANGE Ranges = MmGetPhysicalMemoryRanges();
    BOOLEAN Found = Ranges == NULL;             // not known counts as memory
    ULONG i;

    for (i = 0; !Found && Ranges[i].NumberOfBytes.QuadPart != 0; i++)
        Found = At + PAGE_SIZE > (ULONG64)Ranges[i].BaseAddress.QuadPart &&
                At < (ULONG64)(Ranges[i].BaseAddress.QuadPart + Ranges[i].NumberOfBytes.QuadPart);
    if (Ranges != NULL)
        ExFreePool(Ranges);
    return Found;
}

static NTSTATUS Map(ULONG64 At)
{
    PHYSICAL_ADDRESS Where;
    volatile ULONG *p;

    if (Registers != NULL)
        return STATUS_DEVICE_BUSY;
    if (At == 0 || At % QVGPU_SIZE != 0 || At >> 46 != 0)
        return STATUS_INVALID_PARAMETER;
    if (IsMemory(At & ~(ULONG64)(PAGE_SIZE - 1)))
        return STATUS_ACCESS_DENIED;
    Where.QuadPart = (LONGLONG)At;
    p = MmMapIoSpaceEx(Where, QVGPU_SIZE, PAGE_READWRITE | PAGE_NOCACHE);
    if (p == NULL)
        return STATUS_INSUFFICIENT_RESOURCES;
    if (READ_REGISTER_ULONG((PULONG)p) != 0x74726976 ||         // "virt"
        READ_REGISTER_ULONG((PULONG)p + 1) != 2 ||
        READ_REGISTER_ULONG((PULONG)p + 2) != 16) {             // a GPU
        MmUnmapIoSpace((PVOID)p, QVGPU_SIZE);
        return STATUS_NO_SUCH_DEVICE;
    }
    Registers = p;
    return STATUS_SUCCESS;
}

static NTSTATUS Control(PDEVICE_OBJECT Device, PIRP Irp)
{
    PIO_STACK_LOCATION Stack = IoGetCurrentIrpStackLocation(Irp);
    ULONG In = Stack->Parameters.DeviceIoControl.InputBufferLength, Out = Stack->Parameters.DeviceIoControl.OutputBufferLength;
    ULONG Code = Stack->Parameters.DeviceIoControl.IoControlCode;
    PULONG Words = Irp->AssociatedIrp.SystemBuffer;
    NTSTATUS Status = STATUS_INVALID_PARAMETER;
    ULONG_PTR Bytes = 0;

    UNREFERENCED_PARAMETER(Device);
    ExAcquireFastMutex(&Lock);
    if (Code == QVGPU_OPEN) {
        if (In == sizeof(ULONG64))
            Status = Map(*(ULONG64 *)Words);
    } else if (Code != QVGPU_GET && Code != QVGPU_SET) {
        Status = STATUS_INVALID_DEVICE_REQUEST;
    } else if (Registers == NULL) {
        Status = STATUS_DEVICE_NOT_READY;
    } else if (In == (Code == QVGPU_GET ? 1 : 2) * sizeof(ULONG) && Words[0] < QVGPU_SIZE && Words[0] % 4 == 0) {
        if (Code == QVGPU_SET) {
            WRITE_REGISTER_ULONG((PULONG)Registers + Words[0] / 4, Words[1]);
            Status = STATUS_SUCCESS;
        } else if (Out >= sizeof(ULONG)) {
            Words[0] = READ_REGISTER_ULONG((PULONG)Registers + Words[0] / 4);
            Bytes = sizeof(ULONG);
            Status = STATUS_SUCCESS;
        }
    }
    ExReleaseFastMutex(&Lock);
    return Done(Irp, Status, Bytes);
}

static NTSTATUS Open(PDEVICE_OBJECT Device, PIRP Irp)
{
    UNREFERENCED_PARAMETER(Device);
    return Done(Irp, STATUS_SUCCESS, 0);
}

static NTSTATUS Close(PDEVICE_OBJECT Device, PIRP Irp)
{
    UNREFERENCED_PARAMETER(Device);
    return Done(Irp, STATUS_SUCCESS, 0);
}

static NTSTATUS Cleanup(PDEVICE_OBJECT Device, PIRP Irp)        // the last handle is gone
{
    UNREFERENCED_PARAMETER(Device);
    ExAcquireFastMutex(&Lock);
    if (Registers != NULL) {
        WRITE_REGISTER_ULONG((PULONG)Registers + STATUS_REGISTER / 4, 0);
        MmUnmapIoSpace((PVOID)Registers, QVGPU_SIZE);
        Registers = NULL;
    }
    ExReleaseFastMutex(&Lock);
    return Done(Irp, STATUS_SUCCESS, 0);
}

static VOID Unload(PDRIVER_OBJECT Driver)
{
    IoDeleteSymbolicLink(&Link);
    IoDeleteDevice(Driver->DeviceObject);
}

NTSTATUS DriverEntry(PDRIVER_OBJECT Driver, PUNICODE_STRING Path)
{
    DECLARE_CONST_UNICODE_STRING(Who, L"D:P(A;;GA;;;SY)(A;;GA;;;BA)");       // the system and administrators
    PDEVICE_OBJECT Device;
    NTSTATUS Status;

    UNREFERENCED_PARAMETER(Path);
    ExInitializeFastMutex(&Lock);
    Driver->DriverUnload = Unload;
    Driver->MajorFunction[IRP_MJ_CREATE] = Open;
    Driver->MajorFunction[IRP_MJ_CLEANUP] = Cleanup;
    Driver->MajorFunction[IRP_MJ_CLOSE] = Close;
    Driver->MajorFunction[IRP_MJ_DEVICE_CONTROL] = Control;
    Status = IoCreateDeviceSecure(Driver, 0, &Name, FILE_DEVICE_UNKNOWN, FILE_DEVICE_SECURE_OPEN, TRUE, &Who, &Class, &Device);     // TRUE: one at a time
    if (!NT_SUCCESS(Status))
        return Status;
    Status = IoCreateSymbolicLink(&Link, &Name);
    if (!NT_SUCCESS(Status))
        IoDeleteDevice(Device);
    return Status;
}
