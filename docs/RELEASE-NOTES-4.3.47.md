# QWT-NG 4.3.47 — stacked notifications in seamless mode, dom0's close on Start and Search, a notification bridge that reports its own ends

## The shape of this release

Windows notifications in seamless mode are reworked (section 1). Which fixes were exercised on a guest is in
the README's table. dom0's close button now closes the native
Start menu and the search view on Windows 11 and Windows 10 (section 2). The notification bridge and the crash
reporter say when they stop and why, once per boot (section 3). The updater's relay is stopped only when it is
proven to be ours (section 4).

**Known notification defects ship in this release; see "Open items".** The worst: when two notifications
arrive together and Windows never shows a banner for the second one, it reaches dom0 up to about two minutes
late, as a plain dom0 notification without its buttons. There is no fix yet.

The package changes the agent, the notification bridge (notifhost), the crash reporter, the updater and its
relay, the installer, the qrexec agent (core-agent) and the service runtime (windows-utils).

---

## 1. Notifications in seamless mode

- **Stacked toasts are shown as a stack.** A banner holding several toasts is cropped to the union of its cards,
  so every card stays visible in dom0, with the 2-row band Windows draws between them. The first frames of a
  toast were seen over-cropped for a moment; a fix has landed, not yet shown on a guest.
- **A toast swapped into a banner already on screen was seen black in dom0** (4.3.46's open item). A fix has
  landed: a blank frame never enters a painted banner's buffer. On a test build it showed no black in 40 dom0
  screenshots; in this build's acceptance the agent logged no swap.
- **A toast that no banner shows is sent to dom0** as a dom0 notification instead of being lost. A toast queued
  behind a banner on screen is sent only after the measured time Windows takes to show a queued banner; see
  "Open items" for the case where Windows never shows it.
- **A toast queued behind a banner that stays 37-95 s** could reach dom0 about 96 s late, or not at all. Fixed: a
  frame-triggered re-read fired in 4 test-build runs, and of 7 runs carrying the fix none left a toast stuck
  (4 of 7 before it). The case did not come up in this build's acceptance, whose banners lived 5-34 s apart from
  one persistent reminder, which stays by design.
- **A toast shown twice** (as a dom0 notification and as a card in the guest's banner): 3 of the 7 paths traced
  in the code are fixed, 1 of them shown on a guest.
- **The right toast's content.** The bridge no longer takes the previous toast's text for a toast it could not
  match on its own. In this build's acceptance the scenario that showed it before passed, but its toast was
  matched by its own signature, so the case the fix is for did not come up.

## 2. Start and Search close from dom0

- dom0's close button on the native Start menu, or on the search view, closes it, on Windows 11 and Windows 10.
- On Windows 10, the search box's empty window is no longer shown while Start is open, and Start's own menus
  and flyouts are carried by Start's capture instead of appearing as windows of their own.

## 3. The notification bridge and the crash reporter

- When the notification bridge stops forwarding, dom0 is told once per boot, with the reason. When dom0 cannot
  be told, the guest shows the notice as a window, and a later boot sends its copy once, in the past tense.
- The bridge stays up through a platform restart, a console attach and a previous bridge still leaving.
- The crash reporter numbers and sends one record at a time across processes, and a record already reported is
  not reported twice. Both fixes have landed but are measured only offline (one on PowerShell 7 only), not on a
  guest. It writes its log where the other QWT logs go.

## 4. Updater, installer, qrexec

- **Updater relay:** the relay's task is identified by its own record and stopped only when it is proven to be
  ours, never by a process id alone.
- **Updater:** an update pass queues behind Windows' own update work (its Update Orchestrator, Settings or
  Defender); the wait ends on the installer alone, at most 3 minutes.
- **Updater:** an installed update is removed from dom0's count only by its own identity. Replayed offline, not
  shown on a guest.
- **Installer:** a service process that exits before its CPU pin reaches it is logged as exited, not as a
  failure.
- **qrexec agent and service runtime:** call, pipe and wrapper handling fixes in core-agent and windows-utils.
- **Seamless shadows:** your own shadow, fade and animation settings are recorded and put back, not overwritten.

---

## Verification

One full acceptance of this build on 2026-12-01; the last cell ended 19:01 UTC. The failproof suites ran on its
fault-injection twin, built from the same commit.

| what | result |
|---|---|
| build | `build-4.3.47.1636` = release-package run 46642026196 at `78932696`, agent `daa8f9ebbdea`, version 4.3.47 |
| fault-injection package | run 46643336507, same commit |
| package | `verify-release-package`: PACKAGE COMPLETE (version 4.3.47.1636), 14 gates passed, 0 skipped |
| install matrix | all 8 cells (clean install, reinstall, in-place MSI upgrade and an AppVM from a template carrying this release, each on Windows 10 and Windows 11): **89 checks PASS, 0 FAIL, 0 INVALID** |
| feature tests | **updater-component**, **notify-errors-guest-test**, **crop-before-map**, **template-update**, **supervision-gate** and **uac-on**: PASS |
| remainder suites | **gate-preflight**, **p3a-etw-gate**, **toast-hold-test**, **log-sweep** and **failproof-gates**: PASS |
| record and gate | `gate-scope` over `v4.3.46-agenta16865a..78932696`: satisfied, 18 suites required, 20 covered |
| full release gate | `cut-release.sh` re-runs both checks on this build and refuses to publish if either fails. This release is cut with no override |

toast-hold-test: 21 rows PASS, 0 FAIL, 0 ungraded. Two rows are graded by a person from dom0 screenshots. In
one, no screenshot shows the second toast; the agent's log shows its banner sent to dom0 for 5.9 s.

**Open items.**
- **A second notification can reach dom0 up to about two minutes late, without its buttons.** Windows shows
  one banner at a time. When two notifications arrive together and Windows never shows a banner for the second,
  the agent waits until its limit, about 115 s, and then sends it to dom0 as a plain notification. In the five
  toast-hold runs that carry this release's toast changes, Windows showed no banner for the second notification
  in two. There is no fix yet.
- **A toast can be shown twice**, as a dom0 notification and as a card in the guest's banner (section 1).
- Windows 10: the Start menu can be mapped late after it opens. No acceptance suite covers this.

---

## Upgrading

In-place MSI major upgrade from an earlier 4.3.x. Windows' automatic updates remain **off** on templates and
AppVMs, where dom0 drives every install; on a StandaloneVM with direct internet they stay on, without
automatic restarts while a user is signed in.
