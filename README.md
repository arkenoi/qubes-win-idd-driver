# QWT-NG 4.3

Qubes Windows Tools, next generation — for Qubes OS 4.3.

A reworked GUI agent, a Xen PV network driver that actually binds, an IddCx display driver
that becomes the guest's real display, and Windows updates that dom0 drives like any other
qube's. Validated on clean end-to-end installs of Windows 10 22H2 and Windows 11 (build 26300),
and the update path on a German Windows 11 25H2 template.

### On the name and version

Upstream Qubes Windows Tools has **no 4.3-versioned build**. Verified against
`QubesOS/qubes-installer-qubes-os-windows-tools`: the highest tag is `v4.2.2-1`, there are no
published GitHub releases, and `qubes-gui-agent-windows` likewise tops out at `v4.2.2`.
`qvm-create-windows-qube` says the same thing independently — on 4.3 it refuses to proceed
with *"Qubes OS does not currently offer an official build of Qubes Windows Tools for 4.3"*.

Anywhere this README says "stock", it means unmodified upstream QWT 4.2.2 as shipped for Qubes.

---

## Download

Release **[v4.3.47-agentdaa8f9e](https://github.com/arkenoi/qubes-win-idd-driver/releases/tag/v4.3.47-agentdaa8f9e)** — agent `daa8f9e`, package `4.3.47`, built from commit `78932696`. See
[`docs/RELEASE-NOTES-4.3.47.md`](docs/RELEASE-NOTES-4.3.47.md) for what changed and what was
verified.

> **Published with no override, on a CLEAN acceptance record and a met change-scoped gate.**
> - On these exact bytes the full eight-cell matrix ran: clean install, same-version reinstall, in-place
>   upgrade and template→AppVM derivation, on both Windows 10 and Windows 11. **89 checks passed, 0
>   failed, 0 invalid**, and every cell's log sweep was clean.
> - All six feature tests and all five remainder suites passed.
> - **All 18 modules this diff requires were covered**
>   ([`docs/ADR-acceptance.md`](docs/ADR-acceptance.md)).
>
> **Known defect, no fix:** when two notifications arrive together and Windows never shows a banner for the
> second, it reaches dom0 up to about two minutes late, as a plain dom0 notification without its buttons.

**Which fixes were exercised on a guest** (the case the fix is for happened on a guest running the fix):

| fix | exercised? |
|---|---|
| Queued toast sent to dom0 too early | **yes, on 4.3.47.1636** |
| The previous toast's text taken for a toast | **scenario passed, case not shown** |
| Toast behind a long-lived banner | **yes, on test builds** |
| Black banner on a swap | **yes, on test builds** |
| Toast shown twice | **1 of 7 paths** |
| dom0's close on Start and Search | **yes, by hand on build 1633** |
| Seamless shadows put back | **yes, on a test build** |
| One qubesdb session (agent, network setup, PV payload) | **yes** |
| PV disk latch keeps the QWT configuration | **yes, on 4.3.47.1636** |
| Service process exiting before the CPU pin | **by hand only** |
| Crash reporter, a live report before the boot's catch-up | **path ran, case not shown** |
| Crash reporter, one record at a time | **no** |
| Crash reporter, a new death in an AppVM taken for an old one | **yes, by hand on 4.3.47.1636** |
| Updater count by installed identity | **no** |
| Over-cropped first frames | **yes, on 4.3.48 and test builds** |
| A program started from inside the qube runs as its caller; a SYSTEM caller naming another account is refused | **yes, by hand on 4.3.47.1636** |
| Installer closed by the Restart Manager; a deferred notice's kind and text | **no** |

**Notifications (agent, notification bridge)**
* A banner holding several toasts is cropped to the union of its cards, so a stack keeps every card, with the
  2-row band Windows draws between them; a card the bridge forwarded to dom0 is kept out of the crop.
* A blank frame never enters a painted banner's buffer; a banner's geometry and buffer are held together while
  it is reshaped, and the repaint owed after an in-place swap gets its own wake.
* A shown banner's new frame reaches dom0 only after a read names its cards (the settle hold); a hold kept past
  its 3 s bound is an ERROR.
* A toast no banner shows is claimed for dom0 and forwarded, never dropped. A toast queued behind a shown banner
  is claimed only after the shell's measured queue times; a toast that left the listing, or that the bridge
  wrote off to its banner, is never claimed.
* A banner with a toast queued behind it is re-read on its next frame, not on a timer.
* Every forward is decided by one compare-exchange on the toast's record; a classifier answer after the
  record's 3 s is never forwarded, and classification never waits for the ETW signal.
* The bridge no longer takes the previous toast's text for a toast it could not match on its own.
* The bridge stays up through a platform restart, a console attach and a previous bridge still leaving; a
  bridge that cannot forward says so and shuts down. Every bridge end that stops forwarding is one dom0
  notice per boot, sent as a guest window when dom0 cannot be told, and once, in the past tense, at a later
  boot.
* A deferred notice keeps its kind and says why it had no route; the deferred-notice drain sends only what was
  queued when it started.
* No listing busy loop after a failed connect to dom0; the dom0 connect runs off the listing thread, and a
  failed one with no toast waiting is not "cannot forward".
* The notification route's boot token is minted under one lock shared with the agent.
* The error window no longer throws comparing the console session id.

**Start and Search (agent)**
* dom0's close button closes the native Start menu, and the search view, by posting the taskbar's Start toggle.
* Windows 10: the search box's empty window is not shown while Start is open, and a menu or flyout over Start
  or Search is carried by its capture instead of being announced as a window.
* A window is announced only after its caption-strip helper has exited.

**Capture and display (agent)**
* Two false capture warnings are gone (a crop fallback off an earlier frame, and "inverted DWM bounds" for a
  zero-area rectangle); a late crop names which readiness term failed.
* A rebuilt broker slab that no frame reached keeps its stuck clock, and no toast is painted from it.
* Seamless shadows: your own shadow, selection-fade and animation settings are recorded and put back, not
  overwritten.
* The agent keeps one qubesdb session from its start, as do the network setup service and the PV network
  payload (one per boot or apply pass, not one per read).

**Crash reporting (death reporter)**
* One record at a time across processes: the number, the already-reported check and the send are serialised,
  and a record is "already reported" only by its own "notified to dom0" line.
* The ledger and its watermark are replaced in one step, with a backup the reader falls back to; a line the
  reporter cannot write is Application event 4031.
* It writes to the one QWT log directory (LogDir, else `Q:\Qubes Logs`, else the system drive); every QWT
  writer now asks windows-utils for that directory instead of keeping its own copy of the rule. A missing
  `log.ps1` is an ERROR, and no record text outside printable ASCII reaches the log or a notice.
* The template relay's task deaths are reported; a relay ended on request is not.
* A degraded qrexec agent (Application events 4021 and 4022) is sent to dom0 as an ACTION notice.

**Updates (updater, relay, installer)**
* An update pass now queues behind Windows' own update work (its Update Orchestrator, Settings or Defender);
  the wait ends on the installer alone, at most 3 minutes. Windows' servicing state is recorded at every scan,
  and a "busy" refusal is named.
* The template's relay is permanent and starts only on a TemplateVM; its record is this boot's.
* A pass stalled during start-up says which call it is in.
* The relay left on port 8082 is identified by its own record, and its task is stopped by process id only when
  it is proven to be outside its task.
* The template's relay task is stopped before msiexec and handed back enabled, like the update tasks.
* The post-install rescan takes an update out of dom0's count only by its own installed identity.
* An AppVM tells dom0 what Windows' own scan found, for its template.

**Installer**
* A service process that exits before the CPU pin reaches it is logged as exited, not as unconfined.
* The ADDLOCAL-only retry no longer has the Restart Manager close the installer and our services.
* The PV disk latch is re-armed before the power-off, and its not-armed branch no longer recreates the Qubes
  Tools configuration key empty.
* dom0's GUI is told before the clean-install power-off; Task Scheduler history is on before the resume
  task's reboot.

**qrexec (core-agent) and the service runtime (windows-utils)**
* Call, pipe and wrapper handling fixes in core-agent and windows-utils.
* When dom0's `default_user` is not the signed-in Windows account, dom0 is told through the default-user
  mismatch notice, which now says a changed `default_user` needs a restart; wait-for-logon no longer falls
  back to another name.
* A failed write to a program's input ends that input, not the call: the caller gets the program's exit code.
  Output still moving after the program exits is not cut off. A lost exit code is one ERROR.
* One wrapper that cannot be started fails its own call, not the agent; a failed start says why in words.
* The pipe server: one client never holds the accept loop; once the first instance exists the pipe always has
  one; a disconnect waits for its workers to end instead of killing one on a timer; a message longer than the
  log buffer is cut, not fatal; and a series of reference, lock and read-queue fixes.
* The first full connection table in a boot, and the first client dropped for want of memory or a thread, are
  Application-log records.
* `QREXEC_REMOTE_DOMAIN` is cleared after each launch, and the trigger pipe opens after the hello to the
  daemon.

**Smaller fixes (agent, installer, updater)**
* The notification bridge is adopted from the moment its task is created, and its one launch is decided on the
  agent's main loop; a bridge that crashed before publishing its pid is reported as the death it is.
* A toast identity read whose UI Automation call failed is an ERROR when it happens.
* The swap gate never closes on a window the hold classed not-a-banner.
* "vchan disconnected" while the agent is going down is informational, and the shell-up age cannot wrap.
* A one-boot GUI-only advertise for the installer's `-RebootAtEnd` power-off.
* A dead updater pass reads the qube class through qubesdb-client.dll, and off a template no longer reports the
  free relay port as an anomaly.

Everything 4.3.46 and earlier brought is carried forward; see the history below.

Full detail in [`docs/RELEASE-NOTES-4.3.47.md`](docs/RELEASE-NOTES-4.3.47.md).

**"Updates available" again right after an update is Windows Defender, not a defect.** Microsoft republishes
Defender definitions several times a day. Since 4.3.44 definition updates are not counted in the number dom0
is told; they are still offered, installed and recorded.

| file | use it for |
|---|---|
| [`qubes-windows-tools-ng-4.3.47-1.agentdaa8f9ebbdea.noarch.rpm`](https://github.com/arkenoi/qubes-win-idd-driver/releases/download/v4.3.47-agentdaa8f9e/qubes-windows-tools-ng-4.3.47-1.agentdaa8f9ebbdea.noarch.rpm) | **dom0** — installs the ISO at `/usr/lib/qubes/qubes-windows-tools.iso`, auto-patches `qvm-create-windows-qube` to use it, and runs nothing in dom0 |
| [`qwt-improved-setup.iso`](https://github.com/arkenoi/qubes-win-idd-driver/releases/download/v4.3.47-agentdaa8f9e/qwt-improved-setup.iso) | attach to a running Windows qube as a CD and run `install.cmd` elevated |
| [`qubes-tools-4.3.47.exe`](https://github.com/arkenoi/qubes-win-idd-driver/releases/download/v4.3.47-agentdaa8f9e/qubes-tools-4.3.47.exe) | the installer on its own, if you already have a way to get a file into the guest |
| [`SHA256SUMS.txt`](https://github.com/arkenoi/qubes-win-idd-driver/releases/download/v4.3.47-agentdaa8f9e/SHA256SUMS.txt) | checksums for all of them |

The dom0 RPM is unsigned, so `qubes-dom0-update` will refuse it; install it directly:

```
sudo rpm -i qubes-windows-tools-ng-4.3.47-1.agentdaa8f9ebbdea.noarch.rpm
```

With the RPM in place, dom0 can attach the media itself — `qvm-start <vm> --install-windows-tools`
hands the guest exactly this ISO as a CD.

Upgrading a guest that runs an older build of this package, or stock QWT, is a plain in-place upgrade: run the
installer. From an older build of this package: **validated** on Windows 10 and 11. From stock QWT 4.2.2: **not
exercised** since August 2026.

**Hand-created qube?** Run `qvm-features <qube> vmexec 1` and `qvm-prefs <qube> qrexec_timeout 1800`
in dom0 (on the template; AppVMs inherit), or the Qubes Update tool fails against it.

**Earlier releases** (details on the [releases page](https://github.com/arkenoi/qubes-win-idd-driver/releases)):
* 4.3.46 — no key pokes and no desktop duplication in seamless mode, Start as a dom0 menu entry, windows open at dom0's size.
* 4.3.45 — app menus say why they start nothing, a qube made from a template gets its profile, and disks grow.
* 4.3.44 — an uninstall leaves a guest that boots, and dialogs show on a slow Windows 11.
* 4.3.43 — a stripped window is repaired, a StandaloneVM is told not to restart while a user is signed in.
* 4.3.42 — a failure says why.
* 4.3.41 — a guest with UAC on.
* 4.3.40 — one wait, four defects, three components.
* 4.3.39 — a Windows qube could lose its whole desktop, and we were the ones closing it.
* 4.3.38 — a shutdown crash in our own pipe server is gone, and the de-slice supervisor measures its grace from a fresh tick.
* 4.3.37 — the Start menu is a window you can move, and three things that failed silently now say so.

**Provenance.** Every asset above is built by GitHub Actions from this repository at the tagged
commit; the agent is `355e7fc` on
[arkenoi/qubes-gui-agent-windows](https://github.com/arkenoi/qubes-gui-agent-windows). The
Windows build is not timestamp-reproducible, so binary hashes differ across rebuilds of identical
source; `MANIFEST.json` inside each asset records the exact source commits the build came from.

---
## Read this first

**The binaries are TEST-SIGNED.** The installer runs `bcdedit /set testsigning on`, which
weakens driver-signature enforcement for the whole guest until you turn it off. Stock QWT
signs with its own self-signed "Qubes Windows Tools" certificates, which its installer adds to
the guest's Root store - so stock needs testsigning for its kernel drivers too. Ours is the same
mechanism with our certificate. It is inherent to an unofficial build,
not a defect — but it is a real change to your guest's security posture, so decide about it
deliberately.

**If you install onto an existing qube, check the private volume size first.** Windows Tools
has always placed user data on `Q:\Users` on the private image — that is stock behaviour, not
a change here. But the Qubes default private volume is 2 GiB and a bare Windows profile
already uses ~550 MB, so it is worth extending before it fills:

```
qvm-volume extend <vm>:private 20GiB
```

---

## What you will actually notice

### Dragging a window stops tearing itself apart

On stock QWT, dragging a window in seamless mode leaves visible artifacts — smeared or
stale regions that persist until something forces a repaint. It is **worse on Windows 11**
than on Windows 10. Stock also shows a **z-order dependency**: whether a window repaints
correctly during a drag depends on where it sits in the stacking order, so the same drag
looks fine on a top window and broken on one underneath.

This build's per-window capture removes that artifact class structurally, and each item
was verified against the stock baseline on the same guest (evidence in `FINDINGS.md`):

- **No overlap corruption / occlusion bleed** — every window has its own buffer, so an
  overlapped window renders complete instead of showing debris from whatever covered it.
  Stock's z-order dependency disappears with it.
- **No tearing** — content is byte-fed per window, never sliced out of a half-updated
  composited frame.
- **No wobble** — window content no longer drifts against the frame during a drag
  (scripted 10 s drag: 2 of 219 damage events with any origin drift, max 5 px).
- **No stray border rectangles or double titles** on compound windows (see the Office
  item below).

### CPU cost against stock — measured, and platform-dependent

On **Windows 10** the agent costs a fraction of stock: scroll −88 %, typing −87 %, idle
−70…−87 %, drag −45 %, every repetition of one side beating every repetition of the other. On
**Windows 11** no workload is distinguishable from stock — every difference is inside the
run-to-run spread and none carries a verdict. Stock is an order of magnitude cheaper on
Windows 11 than on Windows 10 to begin with, so there is far less to recover there. Its
working set stays flat where stock's grows ~87 MB per workload. Numbers, method and
caveats: "Performance" below.

### The whole desktop in one window, and back, while the qube runs

Qube Manager's seamless toggle (`qubes.SetGuiMode`) used to do nothing unless
`service.gui-fullscreen` happened to be set, and nothing told you it had refused. Since 4.3.33 it
works on any guest: the guest's whole desktop appears in one dom0 window, switching back returns to
seamless, and the choice survives a reboot. Inside the desktop, applications keep their own title
bars, and resizing the dom0 window resizes the guest's screen to match, including to arbitrary
sizes. It cannot take over your display: the desktop view never comes up covering your screen, and
the guest cannot pick the host's full size on its own — maximizing the window yourself still works.
A guest that never switches never holds a whole-desktop grant, exactly as before.

### Guest notifications appear in dom0

A Windows application's notification is forwarded to dom0's own notification service and shown
there, with the in-guest banner suppressed — so a guest toast reaches you the same way a
notification from any other qube does. It is on by default as of 4.3.30 (it existed earlier but
shipped switched off).

Since 4.3.31 the decision is made **per notification**, not per application: a notification that
needs no answer from you is forwarded, and one carrying buttons stays a guest window so the buttons
still work - unless every one of its buttons is one the bridge can press for you (a link, or a classic
Windows application's own notification hook), in which case it is forwarded with its buttons and your
click in dom0 is carried out in the guest (`docs/ADR-toasts.md` §11).
An allowlist (`NotifyBridgeAllow`) remains as a shortcut for applications whose
notifications are known to be informational, and with none configured a conservative built-in seed
is used — Snipping Tool, Camera, Photos, Security & Maintenance, the backup reminder. See what a
guest actually emits with `notifhost --dump-aumids`.

Anything undecided keeps the ordinary window path: an unhealthy bridge, a notification the
classifier cannot place within about six seconds, or a Windows build whose notification database
does not match what the classifier expects. Fail-open by construction — a notification may lose its
dom0 rendering, never its delivery. `qvm-features <vm> service.legacy-toasts 1` forces the old
behaviour regardless.

Notification cards no longer show black bars between them when several stack up.

### Windows no longer blink black when they are resized

Rebuilding a window's capture buffer — on a resize or a mode change — used to paint the newly
exposed area black for a frame or two. The previous pixels are now carried across the rebuild.

### One mouse cursor instead of two

Stock Windows Tools shows a doubled mouse cursor — dom0 draws its own pointer over the guest
window while the guest also paints one into the captured frame, in every mode. This build
blanks the guest-side cursor so only dom0's is visible.

### No black flash while Windows boots, shuts down or switches sessions

Windows renders its login, lock, "shutting down" and initial-desktop screens through a single
full-screen `LogonUI` window. Mapping it produced a black or blue frame that took over the qube's
window at every boot and shutdown. It is now denied outright — and permanently: the Windows
**secure desktop is never presented to dom0**, which is a deliberate security decision, not a
cosmetic one. A guest that reaches a *visible* Windows login screen is a misconfiguration to fix
(autologon), not something this build will render for you.

### The Windows key and the Start menu in seamless mode

In seamless mode the Windows key is blocked by default: dom0 owns it. The Windows Start menu is an
entry in the qube's application menu, **Start Menu**, and opens as a normal window on Windows 10 and
11. Set `qvm-features <vm> service.enableWinKey 1` to let the key through for a third-party start
menu such as Open-Shell, which is shown like any other window; an install or upgrade on such a qube
publishes no Start Menu entry and removes one an earlier install published. dom0 caches the
application list, so `qvm-sync-appmenus <vm>` picks up the change.

**Opening one qube's Start menu with the Windows key, if you want it.** Qubes 4.3's dom0 does not bind
the Windows key on its own (its default shortcuts use only Super+P and Super+Tab), so you can bind it
to one Windows qube's **Start Menu** entry in dom0's Xfce settings:

1. Open Xfce's keyboard settings in dom0 (`xfce4-keyboard-settings`), go to **Application Shortcuts**,
   and click **Add**.
2. As the command, enter the one the qube's Start Menu entry runs, with your qube's name:
   `qvm-run -q -a --service -- <qube> qubes.StartApp+Start_Menu`
3. When asked for the shortcut, press and release the Windows key alone.

The key then opens that qube's Start; `qvm-run` starts the qube first if it is not running.
- Xfce runs a shortcut bound to a bare modifier when the key is released, and is designed so that
  combinations such as Super+P still work.
- We have not tried this on a dom0: our test rig has no access to dom0's desktop. The steps follow the
  sources of Qubes 4.3 and of Xfce 4.18.6, the version Fedora 41 packages; Qubes 4.3's dom0 is built
  for Fedora 41.
- As for every menu entry, the qube's `default_user` must name its Windows account. Otherwise nothing
  opens, and dom0 says why.
- On a qube with `service.enableWinKey 1` there is no Start Menu entry, so the shortcut has nothing to
  open.

### A qube built from a Windows template boots the first time

Attaching a netvm to a Windows guest used to make its first boot install the PV network drivers and
then reboot itself. Where the root volume persists that is one surprising restart with a black
window for ~30 s; where the root volume is a **discarded CoW overlay — every app qube** — the same
work is redone on every boot, so the qube never finishes starting. Priming now happens once, in the
template, with no network attached at any point. App qubes built from a primed template reach a
logged-in desktop with a netvm attached and no restarts.

### Office windows render as one window

Post-2013 Office surrounds its frame with layered, click-through shadow HWNDs. The agent
used to map each as a separate window, so dom0 drew a border around every fragment. Measured
on real Office in seamless mode: **8 visible Word windows in the guest, 4 in dom0** — the
three real document frames plus a genuine dialog. All four shadow strips dropped, no real
window lost.

### Windows updates work from the Qubes Update GUI, like any other qube

The qube reports available updates through `qubes.NotifyUpdates`, so it appears in the Qubes
Update tool with the same "updates available" marker as a Fedora or Debian template, and
updating it is the same click. No separate command, and no networking for the guest: update
traffic goes over `qubes.UpdatesProxy`, and the proxy is raised only for the duration of a
pass. On templates and AppVMs, Windows' own automatic updates are turned **off** — dom0 decides
when the qube updates, exactly as it does for Linux qubes. A StandaloneVM with its own internet route
keeps them on, and Windows is told not to restart it while a user is signed in (see *Windows updates*
below).

This needed work on our side because dom0's updater does not call an agent in the guest, it
*injects* a Python one per run — which is why every Linux qube is updatable with nothing
preinstalled, and why Windows never could be. The guest now answers dom0's own command
sequence and runs the Windows updater where dom0 expects its injected agent. Details, the
replay harness and every measurement behind it are in `FINDINGS.md`.

What dom0 shows is what happened. The result lists each update — installed, staged to complete
at the restart, deferred to the next pass, informational, or failed with its reason — and a fresh
scan after the pass decides whether the qube still shows "updates available". An update installed
by Windows Update's own installer (Defender, the Malicious Software Removal Tool, the Windows
Security platform) counts as installed only when the installer's result and a check of what the
update changes agree, not on an exit code alone; until 4.3.33 the Security platform update was
reported current while its installer had been run with a switch that installs nothing.

Two things to know. **Two settings live in dom0** and cannot come from the guest — the dom0
package applies NOTHING and runs nothing in dom0 - apply them yourself to each Windows qube, including one created
later: the `vmexec` feature (or dom0's update commands arrive as shell text at `cmd.exe` and the
run aborts) and a raised `qrexec_timeout` (a Windows boot *applying* an update took 259 s to
answer qrexec, against a 60 s default). And **the qube shuts down after installing an update** —
that is not a failure: Qubes destroys a domain on a guest-initiated reboot, and Windows finishes
the update during its next boot, which happens by itself the next time the qube is started or
updated. For a template, that boot is exactly what commits the update to the template root.

### Networking runs over the PV path

Stock QWT 4.2.2 silently falls back to an emulated Realtek NIC (see below). This build binds
the Xen PV network device properly and the emulated NIC is unplugged.

### Attaching a netvm no longer needs a reboot

QWT applies the qubesdb-driven static IP only at boot, so attaching a netvm to a running
guest left it on an APIPA address. A SYSTEM task triggered by "network connected" re-runs the
network setup when an interface arrives. Verified: detach then attach restored the address by
itself in 15 s.

### Upgrading from an earlier build of this package?

Three defects that earlier builds of *this package* introduced — PV disk drivers dropped, a
double cursor, and user profiles left on the root volume — are fixed. Stock QWT never had
any of them, so they are not improvements over stock and are not listed here as such; see
"Three regressions this package had introduced against stock" below.

### A real display driver, which stock does not have at all

Stock Windows Tools ships **no display driver**. The guest runs on the emulated Basic Display
Adapter, whose mode list is fixed — so an arbitrary size like 2566x1022 is simply never
offered, and matching the guest resolution to a dom0 window is unreachable by construction.

This package installs and **activates the Qubes IddCx display driver by default** — an IddCx
monitor becomes the guest's **sole active output** and the emulated VGA is disabled, so the
guest resolution follows the dom0 window with no fixed-mode snapping. (If activation ever
fails the install still completes so the guest is usable, and the failure is flagged loudly in
the install log for retry.)

It can be turned off. Arbitrary resolutions are the only thing that depends on it, so a guest
on the Basic Display Adapter is a reduced configuration, not a broken one — and on hardware or
a Windows build where the IDD misbehaves, being able to say so beats a guest with no display:

- `install.cmd /noidd` — fresh install, never activate it;
- `install.cmd /iddoff` — a guest that already has it: back to the Basic Display Adapter and
  reboot. This is also the **recovery** path when a guest comes up with a black, unresponsive
  window, and it works over qrexec with no usable display in the guest;
- `install.cmd /iddonly` — (re)activate it later.

Two things are worth knowing about how it behaves, because they are not obvious:

- An IddCx monitor arrives **connected but INACTIVE**. It is not attached to the desktop
  until something performs a display-topology apply naming its path. The agent does this at
  startup, in the interactive session — the installer cannot, because its boot-resume task
  runs as SYSTEM in session 0 where the apply returns `ERROR_ACCESS_DENIED`. (Windows 11
  happens to perform an apply on its own; Windows 10 does not. The driver itself has no
  OS-build branch. An earlier build of this package shipped without that apply, so `/idd`
  worked on 11 and silently did nothing on 10.)
- Every other display is **detached**, not merely deprioritised. An additional active display
  enlarges the desktop bounding box the agent maps as the screen, which lets Windows place
  windows in a region dom0 never sees and breaks seamless coordinates.

---

## Upstream defect: PV networking could never bind

Stock QWT 4.2.2's PV network stack **cannot bind**: its `xenvif` publishes VIF interface revision
`0x09000004` at most, while its `xennet` requires `0x09000005`, so Windows falls back to the emulated
Realtek NIC. **Fixed:** this build ships `xenvif` from xenbits master, and the qube's network runs over
the Xen PV device.

---

## Performance

gui-agent CPU, % of one core, median of 3 (2026-09-03, `tools/bench-stock-vs-ours.sh`, run as
part of 4.3.18 acceptance). ONE guest per platform, ONE install, ONE display stack — only
`gui-agent.exe` is swapped, and both binaries are built by the same CI job from the same
toolchain, so neither the compiler nor the install is a variable. Stock is this fork's upstream
merge-base (`431e4517`, three commits after `v4.2.2`). 3 repetitions per side, interleaved,
45 s settle after every swap; each session 6 repetitions, 6 valid, 0 invalid, the running
binary's hash read back from the guest every repetition. Both guests at 5120x1440. **The
Windows 10 result was reproduced in a second independent session the same day** — the check
that matters, because an earlier run at a short settle produced a within-session result that a
second session overturned.

**Windows 10** (19045) — every row has disjoint ranges, i.e. every repetition of one side
beat every repetition of the other:

| workload | stock 4.2.2 | this build | delta |
|---|---:|---:|---:|
| scroll | 44.283 | **5.351** | −87.9 % |
| typing | 23.991 | **3.164** | −86.8 % |
| idle   | 3.426–4.879 | **0.653–0.976** | −71.5…−86.6 % |
| drag   | 32.519 | **17.928** | −44.9 % |

The second session read scroll −87.6 %, typing −84.5 %, drag −50.6 % — again every row disjoint.

**Windows 11** (24H2, 26100) — stock is an order of magnitude cheaper here to begin with, and
nothing carries a verdict. Two sessions again, and the differences that looked real in one were
absent or inverted in the other — between-session variance swamps them all:

| workload | stock 4.2.2 | this build | delta | |
|---|---:|---:|---:|---|
| drag   | 15.813 | 13.758 |  −13.0 % | inside noise; +36.5 % and disjoint in the other session — sign flips, no verdict |
| scroll |  3.747 |  3.463 |  −7.6 % | inside noise — no verdict |
| typing |  2.496 |  2.664 |  +6.7 % | inside noise; +200 % and disjoint in the other session — not reproduced, no verdict |
| idle   |  0.660 |  0.330 | | spread up to 284 %, several phases read 0.000 — no verdict |

The acceptance gate is OS-aware for exactly this reason: on Windows 10 the fork's win must show
(scroll disjoint, ours better) or the build fails; on Windows 11 indistinguishability from stock
is the pass condition, because the platform bounds every agent there. The first-session Windows
11 drag reading is being root-caused, but two sessions disagreeing on its sign is not a verdict.

Read the Windows 10 margin as scaling with screen area and with how many top-level windows the
session has: stock re-enumerates every window on every captured frame (its own source says
`TODO: don't enumerate all windows every time, use window hooks`) and never drops a frame whose
pixels did not change, both of which this build does. That is per-frame fixed cost, not pixels
moved — the transport is identical on both sides. Where stock's per-frame cost is already low,
as on Windows 11, there is nothing for that to recover and our added machinery shows up instead.

This measures agent CPU for a fixed workload, not frames delivered. The earlier "2× stock on
typing" result was real for the build and guest it measured and is superseded — typing carries
no verdict on Windows 11. Method, per-repetition values, what this does not measure, and
every retraction: [docs/BENCHMARKS.md](docs/BENCHMARKS.md).

---

## Windows updates

On templates and AppVMs, dom0 drives every pass (Qube Manager); the guest never installs on its own
(`NoAutoUpdate=1`). A StandaloneVM with its own internet route is the exception, below. All content
travels over a qrexec relay that serves only update processes, and for them only an allowlist of
Microsoft's update hosts. It refuses every other host with a final `403`: no netvm, no general egress.

**Command-line winget is served too (since 4.3.46).** The relay identifies winget by both its real
image path under `WindowsApps` (written only by the AppX deployment service) and its package family
name, and serves it to any host, so `winget install` works on a template. The template's policy also
turns WinINet's certificate revocation check off and points winget's `DefaultProxy` at the relay. Both
values are removed in every other class of qube. Measured on a German 25H2 template with no network
adapter: before, winget failed after 122 s with `0x80072f19` (revocation) and installed no package;
with both values, the download took 1 s and the install 5 s.

Windows Update's own
online search, through the same relay, decides what is offered. How an update is then installed
depends on what it is:

- **What the Microsoft Update Catalog serves as an `.msu`** — the cumulative updates for Windows
  and .NET — is fetched by the pass and installed from that package.
- **Everything else** — Defender signatures and platform, the Malicious Software Removal Tool, the
  Windows Security platform — is installed by **Windows Update's own installer**, which runs the
  update's own command line. The pass fetches the content through the relay and hands it over
  (`IUpdate2.CopyToCache`); no code of ours runs a vendor installer or chooses its switches.
- Windows Update's **downloader** is never used: it needs egress for Delivery Optimization, cannot
  be told which package to fetch, and crawled at 120–150 KB/s where it did run (never
  root-caused).

**A qube cannot restart itself.** A guest-initiated reboot leaves a Qubes HVM halted, so when an
installed update needs a boot, the pass ends by shutting the qube down and Windows completes the
update at its next start. Autologon is re-checked first: a qube that would come back to a sign-in
screen, where qrexec has nobody to run as, is left running and says so. When Windows Update's
first contact through the proxy fails with `0x8024402C`, the qube does not restart on its own:
dom0 is told exactly that and asked for one restart, which clears it (measured) — asked once per
boot, never in a loop. A StandaloneVM that installs updates by itself is told not to restart while a
user is signed in (below).

The proxy is **template-only**: an app qube, a disposable or a standalone never acquires a proxy
and never starts the relay. A standalone with real internet turns the proxy updater off *and*
lifts `NoAutoUpdate`, so it is not left with updates disabled and nobody driving them. Since 4.3.43
it first writes `AUOptions=4` and `NoAutoRebootWithLoggedOnUsers=1`, so Windows does not restart the
qube while a user is signed in; if either write fails, `NoAutoUpdate` stays and an ERROR is logged.
On every kind of qube, each pass then reads the Windows Update policy in force (Group Policy and
device management) and, if it would let Windows install an update and restart the qube by itself,
logs `WUAUTORESTART possible` at ERROR and sends dom0 *"Windows may restart this qube by itself"*.

Three failure modes that made this unreliable are fixed in 4.3.3: `0x80072F8F` (schannel could not
fetch Microsoft's certificate trust lists on a guest with no direct route — the CTLs are now
mirrored through the relay); a truncated response being served to Windows as a success (the relay
now answers `502` rather than hand over a short body); and the tail of a long command's output
being lost when the qrexec channel closed. Updates that genuinely cannot be installed — post-EOS
packages, express-only packages with no route, WU-client blobs DISM will not take — are now
reported as informational rather than counted as failures.

The catalog returns every file bundled with an update. For KB5121003 it also returned superseded
KB5043080 — DISM rejects it (rc=552), poisoning CBS so the cumulative rolled back at boot
(`0x80070490`). Filtering by KB before download fixes it; bandwidth is secondary.

Measured (KB5121003, 26100.8875 → 9168): offered 5,376 MB, transferred 4,867 MB — 509 MB (9.5%)
avoided — at 12.8 MB/s, ~45 min end to end. The catalog ships full cumulatives, not deltas:
5,029 of 9,036 payload packages are inapplicable (86.7% language variants of server FoDs)
≈ 24% of bytes, the price of a closed egress surface.

---

## Configuration

Everything optional is a Qubes feature, set from dom0 and read by the guest — nothing to edit
inside Windows. The full reference, including precedence, defaults and the guest-local registry
overrides, is [docs/QVM-FEATURES.md](docs/QVM-FEATURES.md). The short version:

| set in dom0 | what it does |
|---|---|
| `qvm-features <vm> service.enableWinKey 1` | let the Windows key through, so a third-party start menu (Open-Shell, for example) opens. The Windows Start menu itself is not shown in seamless mode and is closed if opened. Default: blocked in seamless mode |
| `qvm-features <vm> service.gui-fullscreen 1` | allow a **borderless true-fullscreen app window** (a game, a video, a presentation taking over the screen). A maximized app with a title bar is always allowed; the boot/shutdown screen is never allowed, feature or not. It no longer gates the **non-seamless desktop**: dom0 asking for the whole desktop in one window is honoured on any guest — the desktop surface is plugged in like a monitor when you switch and unplugged when you switch back, so a seamless guest still never holds a whole-desktop grant |
| `qvm-features <vm> service.hideGuestTitleBar ""` | keep the guest's own title bars. Stripping them so only dom0's decoration shows is the **default since 4.3.21** — set the feature to an empty value to opt out |
| `qvm-features <vm> service.notify-bridge 0` | turn **off** the forwarding of guest notifications to dom0. Default: **on** since 4.3.30 |
| `qvm-features <vm> service.legacy-toasts 1` | keep the old in-guest toast windows for this qube. It **wins over** `service.notify-bridge`, so it holds even if the bridge is enabled or becomes default-on later |
| `qvm-features <vm> service.notify-errors 0` | turn **off** the agent reporting its own error conditions to dom0. Default: **on** since 4.3.30 |
| `qvm-features <vm> service.gui-agent-debug 1` | full diagnostic logging in one switch: per-frame performance records, protocol traces and debug level. Set this before collecting a log for a bug report, unset it afterwards — a normal log is tens of KB, a debug log is megabytes |
| `qvm-features <vm> service.uac-disable 1` | turn UAC **off** in the guest — the Windows equivalent of passwordless sudo, so use with care: anything running in the qube reaches admin/kernel without asking, and that is the surface facing the hypervisor. Reboot required. Only an explicit `1` acts; clearing the feature puts UAC back. **Set it on the TEMPLATE** — an AppVM's system drive is restored from its template at every boot and Windows reads this setting at boot, so a value applied inside an AppVM can never take effect |

They are ordinary Qubes service features — any non-empty value enables, `qvm-features --unset`
turns them off — and all are read **once, when the agent starts**, so restart the qube after
changing one.

Not configurable, deliberately: **where a UAC prompt is drawn**. It is always the normal
desktop, which makes the prompt an ordinary window — a standalone dom0 window in seamless mode,
or a window inside the desktop window in non-seamless mode. Windows' secure desktop is never
shown to dom0 in any mode; a prompt drawn there would be one nobody could see or answer (that
was the "unclosable black window").

One thing is configured **inside the guest**, because it is about the guest's own file system:
**persistent directories**. An AppVM's `C:` is restored from its template at every boot; list
the directories that must survive in `Q:\config\qubes-bind-dirs.d\50_user.conf` — same syntax
and same names as Linux Qubes' `qubes-bind-dirs`, with Windows paths — and they are copied to
the private volume once and re-attached as junctions at every boot, before any service starts.
See [docs/BIND-DIRS.md](docs/BIND-DIRS.md) for the syntax, the exact differences from the Linux
feature and what it refuses.

Two settings are required rather than optional, and the dom0 RPM applies them for you
(apply them yourself in dom0; this package ships no script that does it): the `vmexec` feature, without
which dom0's update commands arrive at `cmd.exe` as shell text and the run aborts, and a raised
`qrexec_timeout`, because a Windows boot that is *applying* an update can take minutes to answer
qrexec against a 60 s default.

### Persistent directories on an AppVM (`bind-dirs`)

A Windows AppVM's system drive is restored from its template at every boot, so anything an
application writes under `C:` is gone at the next start. `bind-dirs` is the Windows counterpart of
Linux `qubes-bind-dirs`: it makes named directories live on the qube's own private volume (`Q:`)
while still appearing at their normal path on `C:`.

Create `Q:\config\qubes-bind-dirs.d\50_user.conf` **in the AppVM** and reboot:

```bash
# Keep this application's state across reboots.
binds+=( 'C:\ProgramData\SomeVendor\SomeApp' )
binds+=( 'C:\Program Files\SomeVendor\Plugins' "C:\Data\Shared" )
```

The syntax is the subset of bash the Linux `.conf` files actually use — `binds+=( … )` to append,
`binds=( … )` to replace, and the documented removal idiom — so a file written for the Linux
feature reads the same here.

What happens at the next boot, before any service starts: each listed directory is **seeded once**
(its current content on `C:` is copied to `Q:\bind-dirs\…`, only if no `Q:` copy exists yet), then
the `C:` path is replaced by an NTFS directory junction pointing at the `Q:` copy. Every later boot
only re-creates the junction — the copy on `Q:` is never overwritten, whatever the template now
contains. That is the Linux semantics exactly: first-use seeding from the template, then the
private copy wins.

| Linux | Windows |
|---|---|
| `/rw` (private volume) | `Q:` |
| template root, reset every boot | `C:` (an AppVM's system volume) |
| `mount --bind` | NTFS directory junction |
| `/rw/config/qubes-bind-dirs.d/NAME.conf` | `Q:\config\qubes-bind-dirs.d\NAME.conf` |
| `/rw/bind-dirs/<path>` | `Q:\bind-dirs\<path without "C:">` |
| `qubes-bind-dirs.service` (early boot) | Session Manager `BootExecute` (before any service) |

`fsutil reparsepoint query C:\ProgramData\SomeVendor\SomeApp` shows the junction; the data is
readable at both paths. With **no** config file present nothing is bound and boot is unchanged —
the binary is registered on every guest but does nothing until you ask it to.

It runs at `BootExecute` because that is the only point before services start, which is what makes
it work for directories an early service opens. The cost, the failure handling, and every place it
deliberately differs from the Linux script are in [docs/BIND-DIRS.md](docs/BIND-DIRS.md).

## Known limitations

- **qrexec runs in the interactive user session.** A logged-off guest loses clipboard and
  file-copy until someone logs in. This is how QWT is built, not something this build changed.
- **The PV console needs `-t pv`.** Since 4.3.16 we ship `xencons`, so `XENBUS\…&DEV_CONS`
  binds (`err=0`, `svc=xencons`) and the guest runs an interactive `cmd.exe` on the Xen PV
  console ring. Reach it with `qvm-console <vm>` or `sudo xl console -t pv <vm>` — a fresh
  attach is BLANK until you press Enter, because a pty has no scrollback. Plain
  `sudo xl console <vm>` can never work on any Qubes HVM: with no `<serial>` in the libvirt
  XML the stubdomain has no serial console for libxl to redirect the default to
  (qubes-issues #3039).
- **mirage-firewall as netvm hangs Windows HVM domain creation** (dom0/mirage side — the
  guest never starts). Use `core-net`, or install offline.
- **Audio is emulated, not paravirtualised.** The guest gets QEMU's Intel HD Audio device
  (`PCI\VEN_8086&DEV_2668&SUBSYS_11001AF4`, i.e. Red Hat/QEMU) driven by an inbox Windows
  driver, with Speakers and Line In endpoints present and `err=0`; Qubes routes it via the
  qube's `audiovm`. Windows Tools contains no audio component because it does not need one —
  the path is entirely QEMU-side. Nothing here changes that, and there is no PV audio driver
  in Xen's Windows family to move to.
- **An intermittent guest stall** can still happen in a qube's first minutes: QEMU in the qube's stub domain stops answering
  the guest's requests, which Windows Tools cannot fix. 4.3.34 removes the install window where the recorded install stalls
  happened (none in its acceptance), but one is on record in the first start after an install and one on a qube with no
  Windows Tools at all.
- **A template with both a .NET and a cumulative update to install asks dom0 for a restart
  twice**: the updater stages one update package per restart. Removing the second request is the
  next step.
- **On Windows 11 24H2 and later, the repaint after a keystroke is sent to dom0 a little later
  than before the event-driven capture**: measured on Windows 11 build 26300 with a pre-release
  build of the same capture, about 9 ms later at the median over all keys and about 20 ms on the
  second key of a sequence typed one per second. The cause is not established; it is tracked.

---

## Test status

A release is cut only after an acceptance gate has passed against the exact package it ships, on
Windows 10 22H2 and Windows 11 (build 26300 for 4.3.34). Four cells per platform:

- **clean install** onto a guest that never had Windows Tools (the installer's own marker must
  say it took the clean-install path);
- **same-version reinstall** over that install;
- **in-place upgrade** from the previous release;
- **template→AppVM**: the installed state restored into a template, an AppVM derived from it
  fresh, and three cold boots, each required to map windows with none fullscreen-sized.

Each install cell checks that the running agent is the release binary, restarts the guest, and
then runs the package's own health check — 25 checks, among them the agent binary hash and
process, Qubes services and their recovery settings, the IDD bound and carrying the desktop with
its modes published, a clean PnP sweep, a healthy agent log, the guest cursor hidden, user data on
the private volume, PV disk and PV console bound, updates owned by dom0, a clean boot and previous
shutdown, and a clipboard round trip — plus a visible change in dom0's pixels and window chrome
present. The gate's guests have no netvm, so its two network checks (PV NIC bound, traffic
carried) are recorded as not applicable, not as passed.

On top of the matrix: the error-notification and crop-before-map feature tests. 4.3.34 also passed
the template update test on the field reporter's environment (German Windows 11 25H2, no network,
no `user` account).
