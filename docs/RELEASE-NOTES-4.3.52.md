# QWT-NG 4.3.52 — Windows follows dom0's monitors; one fullscreen setting

## What changed for you

1. **Windows takes dom0's monitor layout.** The display driver now creates one display per dom0 monitor, from the
   layout dom0 sends through the stock `qubes.SetMonitorLayout` service, and Windows extends its desktop across them
   at dom0's positions and sizes. Unplugging or undocking a monitor goes back to one display, and a layout left over
   from an earlier boot is collapsed. Windows runs at 100 %: dom0's physical monitor size is no longer passed in (it
   had made Windows scale to 200 %). The taskbar Windows draws on a second monitor is not shown as a window.
   `qwt-ng create` and `qwt-ng upgrade` set the qube's `no-monitor-layout` feature to `''`, so dom0 sends the layout.
2. **Maximize is Windows' own, on dom0's monitors.** A maximized window fills the monitor it is on, and nothing
   else. The earlier work-area feed and the hand-off that let dom0 resize a maximized window are removed.
3. **One fullscreen setting.** Whether a borderless app may go fullscreen is decided only by dom0's
   `gui-allow-fullscreen` for the qube (else the GuiVM's default). The guest-side `service.gui-fullscreen` is retired.
4. **`qwt-ng create --iso` no longer waits at Setup's product-key page.** For "Windows 11 Pro" and "Windows 10 Pro"
   the generic install key goes into the answer file whatever the media source. It picks the edition and activates
   nothing. An explicit `--install-key` still wins.
5. **`qwt-ng create` keeps dom0's calls out of the install boot.** Stage 2 keeps the qrexec agent held until the
   answer stick reports and the guest powers off, on the success path and on the failure path alike. In 4.3.51 a
   create froze at its end right after dom0's `qubes.GetAppmenus` call landed in that boot. This avoids that trigger;
   the freeze itself is not explained or fixed (see Known). `qwt-ng` also
   copies each file off the answer stick before reading it, and skips a torn Setup log instead of failing the read.
6. **The display driver logs like every other component.** Its diagnostic log is `qubes-idd-<date>.log` in the
   Qubes log directory, in the standard line format, never on C:. A reinstall no longer meets the installer's Restart
   Manager error 351 (event 10010, WUDFHost.exe): the driver host no longer keeps the logging library loaded.
7. **Window shadows arrive at once after logon.** The seamless agent retries applying them on its own one-second
   schedule, instead of only when the session goes quiet.

## How it was tested

The full acceptance campaign, on this exact package (release-package build 4.3.52.1901):

- package verification: all checks;
- the install matrix, Windows 10 and Windows 11, each as a clean install, a reinstall, an upgrade and an AppVM:
  8 of 8 cells, 89 checks, no failure;
- the feature tests (the updater component, notification errors, crop-before-map, a Windows Update pass driven from
  dom0, the supervision gate, UAC on) and the remaining gate suites (preflight, the ETW gate, toast stacking, the log
  sweep, the fault-injection proofs): all passed. The coverage receipt covers 20 suites; this change required 18.

The acceptance campaign does not exercise a second monitor. Monitor layout and maximize were measured on earlier
4.3.52 development builds, on a single-monitor test dom0 with dom0's layout lines fed to the installed handler to
split it in two: both monitors placed exactly, a window on monitor 2 painted at its size, a maximize filling only
its own monitor, back to one monitor, and a boot with the layout stored. The real dom0 path (dom0 itself sending its
one line at GUI connect) was measured on agent 47c7777, which 4.3.52 contains. **A real two-monitor dom0 was not
available.** `qwt-ng create` setting `no-monitor-layout` was not run on a dom0.

The create hold (item 5) was measured on builds 4.3.52.1861 and 4.3.52.1867: no qrexec call in the install boot,
on Windows 10 and Windows 11, on the success path and on injected stick failures. The driver log (item 6) and the
absence of error 351 were checked on this build's own install and reinstall logs.

## Known, not changed here

- With two monitors, the work area of monitor 2 (the space a maximized window takes there) is still open.
- A guest can still freeze when dom0 asks it for its application menu in the boot where QWT was just installed.
  `qwt-ng create` no longer lets that call reach that boot (item 5); the cause is not known.
- The notification timing gate's ETW path was once slower than its fallback on this build (median 46 ms against
  15 ms, slowest 141 ms), then equal on a re-run of the same build (16 ms against 16 ms). It is being watched.

## Upgrading

The dom0 RPM is unsigned, so `qubes-dom0-update` will refuse it. Copy it to dom0 and install it directly:
`sudo rpm -Uvh qubes-windows-tools-ng-4.3.52-1901.agent799784fb0046.noarch.rpm`.
