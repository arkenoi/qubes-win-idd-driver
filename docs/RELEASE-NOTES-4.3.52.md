# QWT-NG 4.3.52 — `qwt-ng create --iso` no longer waits at Setup's product-key page

## What this fixes

In 4.3.51, `qwt-ng create --iso <your ISO>` without `--install-key` wrote an answer file with no product key when the
ISO held several editions (Microsoft's consumer ISOs do). Setup then stopped on its product-key page, and the create
waited out its whole `--timeout`. `qwt-ng` put in the generic key for the edition you named only when it downloaded
Windows itself.

## Changes

1. **The generic install key for "Windows 11 Pro" and "Windows 10 Pro" now goes into the answer file whatever the
   media source**, `--iso` included. It is the same generic key Microsoft publishes for unattended installs: it picks
   the edition and activates nothing. An explicit `--install-key` still wins, and other editions are unchanged.
   `qwt-ng --help` says so. `packaging/dom0/qwt-ng`.

Nothing else in the product changed: the agent, drivers and services are 4.3.51's, rebuilt with version 4.3.52.

## How it was tested

The full acceptance campaign, on this exact package (release-package build 4.3.52.1857):

- package verification: 14 of 14 checks;
- the install matrix, Windows 10 and Windows 11, each as a clean install, a reinstall, an upgrade from 4.3.49 and an
  AppVM: 8 of 8 cells, 89 checks, no failure;
- the feature tests (the updater component, notification errors, crop-before-map, a Windows Update pass driven from
  dom0 over three rounds, the supervision gate, UAC on) and the remaining gate suites (preflight, the ETW gate, toast
  stacking, the log sweep, the fault-injection proofs): all passed. The coverage receipt covers 20 suites; this
  change required 18.

The fix itself, on this build: a `qwt-ng create --iso` of a Windows 11 Pro template from the Windows 11 English ISO
(build 26300), with no `--install-key`. The answer file on the stick carried the generic key, and Setup ran
unattended through its first stage in 9.5 minutes. On 4.3.51 the same create, without a key, had not finished that
stage after 20 minutes. The Windows 10 keyless path was not run.

## Known, not changed here

That same create did not finish. In its last boot, after these tools were installed, the guest stopped responding
while it answered dom0's request for its application menu. This is an open defect that 4.3.51 has too; it is not
caused by this change, and the acceptance campaign did not meet it.

## Upgrading

The dom0 RPM is unsigned, so `qubes-dom0-update` will refuse it. Copy it to dom0 and install it directly:
`sudo rpm -Uvh qubes-windows-tools-ng-4.3.52-1857.agent20c2f8f918ce.noarch.rpm`.
