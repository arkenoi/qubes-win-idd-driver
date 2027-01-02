# QWT-NG 4.3.54 — installs on Qubes 4.4; maximized windows and small menus are complete

## What changed for you

1. **`qwt-ng create` works on Qubes 4.4.** Before, a new Windows qube hung at its first start there, and once past that,
   Windows Setup lost the small disk with its answers. Both came from the way that disk was attached; it is now an
   ordinary emulated USB 2 disk that never takes part in the boot order. The same way is used on 4.3.
2. **`qwt-ng create` no longer stops by chance at "Select location to install Windows 11".** Copying a log could keep the
   step that partitions the disk from running at all. That is cured, the partition is checked and tried again, and if there
   still is none, `create` says so after a few minutes instead of waiting for three hours. On 4.3 and 4.4.
3. **A maximized window fits the space that dom0 gives it.** Before, a maximized window without its own title bar was as
   high as the whole screen, and dom0 cut off its lowest rows. On 4.3 and 4.4.
4. **Small menus, lists and tooltips are no longer cut off at the edge of their window.** Pop-ups smaller than 136 by 39
   pixels were not shown in dom0 where they reached out of the window. On 4.3 and 4.4.
5. **The update log of a Windows qube shows up in dom0 on 4.4, too.** The updater there reads it with another command.
6. **A qube that may restart itself (new in Qubes 4.4, `allowed_reboots`) can be created and upgraded.** `qwt-ng` switches
   that off while it works and puts it back afterwards.
7. **dom0 on Qubes 4.4 learns that the tools are installed.** It refused one setting of a running qube and dropped the rest
   of the tools' report with it, so `qwt-ng upgrade` and `qwt-ng appvm` said that there were no tools, and the qube got no
   sound card. New qubes have that setting from the start. `upgrade` puts it right in a qube that lacks the report.

## How it was tested

On 2 January 2027, Windows 11 (10.0.26300.9457):
- **Qubes 4.3**, build 4.3.54-1931: one `qwt-ng create` from the English Windows 11 ISO finished by itself in 25 minutes, and the health
  check passed: 23 of 25 checks, the two about the network don't apply, because that qube had none. An earlier build, 1929, did the
  same, and there Notepad and its File menu were drawn completely and the agent's log had no error or restart.
- **Qubes 4.3, this exact build, 4.3.54-1932**: `qwt-ng upgrade` of that qube from build 1931 took 3 minutes, and the health check passed
  again. A maximized Notepad got exactly the size that dom0 gave it (5120x1394).
- **Qubes 4.4, development release, KDE on Wayland**, build 1931: `create` finished by itself in 24 minutes, and dom0 had the full report
  of the tools, with the sound card. 77 of 88 checks passed. One of the eleven failures was `qwt-ng upgrade`, corrected in this build; one
  was the check's own; the rest are under "Known" below.
- **Qubes 4.4, this exact build, 4.3.54-1932**: `qwt-ng upgrade` of a standalone qube from 4.3.53, 24 of 24 checks. It differs from 1931 only
  in that `upgrade` waits for the qube to answer.

No full acceptance campaign ran on this build.

Not tested: `qwt-ng upgrade` from 4.3.53 on 4.3, the corrections of items 3 and 4 in a 4.3 dom0 (Notepad there didn't need one),
Windows 10 with this version, a template and its AppVMs, a network, sleep.

## Known, not changed here

- One step of the mouse wheel scrolls two steps in Windows, as in every release before. The cure halves the speed that
  people are used to.
- Pictures can not be copied between qubes through a Windows qube yet, which Qubes 4.4 offers for Linux qubes. Text can.
- Windows' own taskbar isn't shown in dom0, but still takes the clicks in the lowest 48 rows of the screen. So a window
  that reaches down there can't be clicked in that strip. Seen on 4.4, and by the code the same in every release before.
- A window that leaves the full screen in several steps often stays as large as the screen. As in 4.3.53. Seen on 4.4.
- In two test runs on 4.4 a notification's button did nothing. Both were in a newly installed qube, just after the test had
  clicked on the hidden taskbar. In another qube the button worked six times out of six. Not explained yet.
- With wide window frames in dom0 (6 pixels), a maximized Explorer window lost its rightmost 12 columns. Notepad didn't.
- On 4.3 the lowest 2 rows of a maximized Notepad were black. Whether earlier versions do that too isn't known.
- With two monitors, the space that a maximized window takes on monitor 2 is still open.

## Upgrading

The dom0 RPM is unsigned, so `qubes-dom0-update` will refuse it. Copy it to dom0 and install it directly with
`sudo rpm -Uvh`.
