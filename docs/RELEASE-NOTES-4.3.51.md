# QWT-NG 4.3.51 — hotfix: `qwt-ng create` finishes again

## What this fixes

In 4.3.50, `qwt-ng create` installed Windows and these tools and then never learned that it had: it waited out its
whole `--timeout` and reported a failure, on Windows 10 and Windows 11 alike.

The cause: after the first stage of Setup, `qwt-ng` hands the guest its answer stick as a Xen PV disk, which Windows
sees as a fixed disk. The stick was a bare FAT file system with no partition table, and Windows gives such a "super
floppy" on a fixed disk no drive letter. The installer could not write its "done" file to the stick, so `qwt-ng`
waited for a file that never came. Measured 2026-12-16 on Windows 10 22H2 (10.0.19045) and Windows 11 (10.0.26300):
the bare stick got no volume on either; the same image with an MBR partition table and a FAT32 partition got a
drive letter on both.

## Changes

1. **The answer stick is now an MBR disk with one FAT32 partition** (label `QWTSETUP`, starting at 1 MiB), so Windows
   mounts it on the PV disk and the installer's "done" report reaches `qwt-ng`. `packaging/dom0/stick.sh`.
2. **A missing stick is said, not silent.** If stage 2 of a `qwt-ng create` finds no `QWTSETUP` volume, the installer
   log has an ERROR line saying `qwt-ng create` cannot learn of the result before its deadline. It keys on a marker
   only a create's answer stick writes, so `qwt-ng upgrade` never shows it.
3. **`qwt-ng create --iso <your ISO>` with a `--locale` other than en-US no longer dies at the start** demanding a
   `--windows-language`. That check is for the language name on Microsoft's download page, and applies now only when
   `qwt-ng` downloads Windows itself.

Nothing else in the product changed: the agent, drivers and services are 4.3.50's, rebuilt with version 4.3.51.

## How it was tested

This is a hotfix, published **without the acceptance campaign** every other release passes, on the owner's order.
What did run, on the rig, from this exact package (release-package build 4.3.51.1855):

- `qwt-ng create` of a Windows 10 22H2 template from the English International ISO, `--locale en-GB`, the generic
  Windows 10 Pro key, `--class TemplateVM`: finished in 16 minutes. "Qubes Windows Tools is installed" came through
  the answer stick four minutes after the stick moved to the PV disk; `qwt-ng` then set the application menu and
  exited 0.
- `qwt-ng create` of a Windows 11 Pro template from the Windows 11 English ISO (build 26300), with the generic
  Windows 11 Pro install key: finished in 24 minutes. "Qubes Windows Tools is installed" came through the answer
  stick five minutes after the stick moved to the PV disk; `qwt-ng` then set the application menu and exited 0.

Known, not changed here: with `--iso` and media that holds several editions (Microsoft's consumer ISOs do), give
`--install-key` with the generic key of the edition you name. `qwt-ng` puts that key in by itself only when it
downloads Windows. Without one, the answer file carries no key, Setup has to ask for one, and the create waits out
its `--timeout`. On this release candidate a keyless create from the Windows 11 ISO above did not finish Setup's
first stage in 20 minutes; the same create with the key finished it in 9.

Not run for this release: the default path where `qwt-ng` downloads Windows itself, and building the stick in dom0's
disposable as root (the `losetup` path; the runs above built it in a qube, as a user, through `udisksctl`). Both
use the same partition layout.

## Upgrading

The dom0 RPM is unsigned, so `qubes-dom0-update` will refuse it; copy it to dom0 and install it directly:
`sudo rpm -Uvh qubes-windows-tools-ng-4.3.51-1855.agent3006273648db.noarch.rpm`. A qube whose 4.3.50 create timed
out has these tools installed, but create's last steps (taking the answer stick out, setting the application menu)
never ran for it; making it again with 4.3.51 is the clean way.
