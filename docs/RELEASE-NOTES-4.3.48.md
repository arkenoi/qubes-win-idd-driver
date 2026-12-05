# QWT-NG 4.3.48 — dom0's notifications free the guest's banner slot, reminders keep their buttons, a toast's text box takes your typing, a broken qrexec pipe tells dom0

## The shape of this release

Most of this release is notifications in seamless mode (section 1): a toast dom0 has taken is removed from the
guest so the next one can show, a reminder keeps its own banner and buttons, and you can type into a toast's
reply box. The qrexec agent now treats a pipe it cannot open as a hard failure and tells dom0 (section 2).
Every ERROR line our components write also goes to the Xen PV console, which dom0 logs outside the qube
(section 3). The crash reporter reads Windows 10's event log without failing on our own records (section 4).

The package changes the agent, the notification bridge (notifhost), the qrexec agent (core-agent), the service
runtime (windows-utils), the crash reporter, the installer and the PV network setup.

---

## 1. Notifications in seamless mode

- **A toast dom0 has taken no longer holds the guest's banner slot.** Windows shows one banner at a time. A
  toast the bridge forwarded to dom0 kept its hidden banner in the guest, so a toast queued behind it waited,
  up to about two minutes (4.3.47's open item). The bridge now removes the guest's copy of every toast dom0
  acknowledged, which frees the slot. Measured on test builds: 7 of 7 released on Windows 11, 8 of 8 on
  Windows 10; in this build's acceptance the bridge released 7.
- **A dom0-routed toast is sent when its verdict lands**, not on the bridge's next listing pass, and the bridge
  sends only a toast the guest still holds.
- **A reminder keeps its own banner and buttons.** A reminder could reach dom0 as a plain notification without
  its actions, because the agent gave up on its verdict at the 4.5 s banner end. A reminder card now waits up
  to 30 s for its verdict. Shown on a test build. The reminder scenario passed in this build's acceptance, but
  its verdict came in 125 ms, so the late case did not come up.
- **A toast Windows shows in the guest is settled by the bridge when its banner appears**, not when the next
  toast arrives (or never, if it left first).
- **You can type into a toast's text box.** A click that puts Windows' focus in a text box inside a guest banner
  makes the banner a managed window until dom0's focus leaves it, so your typing reaches the box. A click on a
  button or on the body leaves the banner as it was. Shown by hand on a test build (22 of 22 text-box clicks
  promoted, 14 of 14 other clicks left alone); no acceptance suite drives it.
- **Windows 10: a toast no longer stays in dom0 after Windows hides its banner.** Windows 10 hides a finished
  banner by shrinking it to zero height; the agent now treats that as hidden. Measured on a Windows 10 test
  build: 13 of 13 banners ended at their release.
- **A toast stack whose crop finds none of its cards** keeps dom0's last frame and geometry instead of being
  reshaped.
- **The notification ETW session is flushed when a banner starts its hold**, so the bridge's signal for that
  toast is not left in the session's buffers.
- **A toast published again after the bridge's 2048-id wrap** is no longer sent to dom0 beside its own banner.
  Found by reading the code; never seen on a guest.

## 2. qrexec agent: a pipe it cannot open is a hard failure

- If the qrexec agent cannot create or open its trigger pipe, it logs the step and the error, keeps a record in
  `Q:\Qubes State`, and sends dom0 a notice: "qrexec agent pipe failure (error 0x...)" and what happens next.
- At boot it waits at most 120 s for that notice, then powers the qube off with the reason (Windows event 1074).
  Later in a boot it ends once so the service manager restarts it; a second failure in the same boot leaves it
  running, where calls from dom0 still work. A notice dom0 did not show is sent again, and at the next start.
- The crash reporter does not count that deliberate restart as a death.
- The per-boot key is created under the persistent Qubes Tools key, never making that key volatile.
- These paths run only in a qube that is already broken; they were not driven on a guest. The normal start
  path ran throughout this build's acceptance.

## 3. Errors on the PV console

- Every ERROR line from the qrexec agent, the service runtime, the notification bridge, the ETW proxy, the
  installer and the crash reporter is also written to the Xen PV console, which dom0 logs outside the qube. A
  line the console does not take at once is queued and sent late; the console copy is made before the log file
  write, and it is made even when there is no log directory.
- A service exit code in the customer range is reported as the service's own, service-specific code.

## 4. Crash reporter, installer, PV network

- **Crash reporter:** on Windows 10, reading the event log failed on our own service's stop record (a 7024
  Windows cannot format), and with it the whole read. Events are now read without formatting them. The
  notify-errors gate is read before the reporter's lock.
- **Installer:** finds service records by their display name, and a System record Windows cannot format no
  longer blinds its read.
- **Notification bridge log:** with the log volume's safe-flush setting, the bridge's log handle is
  write-through, so a frozen guest keeps its last lines.
- **PV network setup:** the shutdown re-arm check takes the previous boot as the one before this boot's own
  start record, so a re-arm refused during shutdown is reported.

---

## Verification

One full acceptance of this build on 2026-12-05. The failproof suites ran on its fault-injection twin, built
from the same commit.

| what | result |
|---|---|
| build | `build-4.3.48.1697` = release-package run 47458565156 at `ca96645b`, agent `0ceac2e2f44b`, version 4.3.48 |
| fault-injection package | run 47460009592, same commit |
| package | `verify-release-package`: PACKAGE COMPLETE (version 4.3.48.1697), 14 gates passed |
| install matrix | all 8 cells (clean install, reinstall, in-place MSI upgrade and an AppVM from a template carrying this release, each on Windows 10 and Windows 11): **89 checks PASS, 0 FAIL, 0 INVALID** |
| feature tests | **updater-component**, **notify-errors-guest-test**, **crop-before-map**, **template-update**, **supervision-gate** and **uac-on**: PASS |
| remainder suites | **gate-preflight**, **p3a-etw-gate**, **toast-hold-test**, **log-sweep** and **failproof-gates**: PASS |
| record and gate | `gate-scope` over `v4.3.47-agentdaa8f9e..ca96645b`: satisfied, 18 suites required, 20 covered |
| full release gate | `cut-release.sh` re-runs both checks on this build and refuses to publish if either fails. This release is cut with no override |

How it got there: the matrix's first launch stopped on a fault in the harness's log-volume handling; the
relaunch passed. The remainder's first run left the gate unsatisfied: the harness filed two suites that had
reported no product failure as product failures, one toast-hold row could not be graded because the dom0
screenshot missed short banners, and one failproof arm found the Start menu still open from the step before.
Both harness faults were fixed and the remainder ran again from the fixed harness; every suite passed, and the
Start menu closed in all five failproof arms.

toast-hold-test: 21 rows PASS, 0 FAIL. Two rows are graded by a person from dom0 screenshots; both were read and
match (the second toast's title in the screenshot taken after its banner showed; a reminder's banner without
the bridged toast's card).

**Open items.**
- **A window-path toast's banner can reach dom0 late** (about 11 s once, on a test build): the bridge got the
  toast's first ETW signal late. Which side held it is not yet known; this build logs the signal's age to tell.
- **A toast queued behind a banner shown in the guest**, for which Windows then never shows a banner, still
  reaches dom0 only after the measured queue bound, as a plain notification. On Windows 10, Windows shows no
  banner for some toasts by itself; those reach dom0 after 4.5 s.
- **A toast can be shown twice**, as a dom0 notification and as a card in the guest's banner: 5 of 7 traced
  paths are fixed.
- In one failproof arm of the first remainder run, the run of Start's app-menu entry that closes Start
  opened it instead.
- Windows 10: the Start menu can be mapped late after it opens (carried from 4.3.47). No acceptance suite
  covers this. It did not recur in the five arms of the re-run; the cause is not known.

---

## Upgrading

In-place MSI major upgrade from an earlier 4.3.x. Windows' automatic updates remain **off** on templates and
AppVMs, where dom0 drives every install; on a StandaloneVM with direct internet they stay on, without
automatic restarts while a user is signed in.
