/* For the rehearsal only: qubes-guid thinks it maps a qube's memory. The first grant number names a file in /dev/shm/grants, and that is what the X server gets. */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <sys/ioctl.h>
#include <unistd.h>
typedef unsigned int grant_ref_t; typedef unsigned short domid_t;
#include <xen/gntdev.h>
__attribute__((visibility("default"))) int ioctl(int fd, unsigned long req, ...)
{
    va_list a; va_start(a, req); void *p = va_arg(a, void *); va_end(a);
    if (req == IOCTL_GNTDEV_MAP_GRANT_REF) {
        struct ioctl_gntdev_map_grant_ref *g = p; char n[64];
        snprintf(n, sizeof n, "/dev/shm/grants/%u", g->refs[0].ref);
        int f = open(n, O_RDWR); if (f < 0) { perror(n); return -1; }
        dup3(f, fd, O_CLOEXEC); close(f); g->index = 0; return 0;
    }
    int (*real)(int, unsigned long, ...) = dlsym(RTLD_NEXT, "ioctl");
    return real(fd, req, p);
}
