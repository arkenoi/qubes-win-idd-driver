# QWT-NG 4.3.49 — a lost qubesdb ends the qube with a notice to dom0, burst toasts keep their buttons, password-less autologon stops raising false notices, guest tools ship signed

## The shape of this release

A qube whose qubesdb read fails at sign-in now tells dom0 and powers itself off instead of carrying on half-configured
(section 1). Toasts that arrive in a burst no longer collapse into one click-less row, and the bridge no longer takes
one toast's text for another's (section 2). An account armed for autologon with no password is no longer reported as
"password gone" at every boot (section 3). The installer puts back the service recovery it disarmed when a stage fails
(section 4). The updates relay, the posix `cat` and the PV network setup now ship compiled and signed in CI instead of
being compiled on the guest (section 5).

The package changes the agent, the notification bridge (notifhost), the qrexec services (core-agent), the installer,
the autologon boot guard, the PV console tty and the PV network setup.

---

## 1. A lost qubesdb at sign-in: dom0 is told, then the qube powers off

- When wait-for-logon cannot read qubesdb, it writes the error, starts a one-shot notice to dom0 ("Qubes Windows Tools
  lost qubesdb - powering off"), waits at most 120 s for it, then powers the qube off. The notice is sent even though
  the usual notify-errors setting lives in qubesdb (owner decision E10: send the error, then power off).
- The power-off code the qrexec agent already used is moved into one shared place, so both paths end the same way.
- Driven by hand on a Windows 11 test build: QdbDaemon killed, the notice took 6.4 s, the dom0 notification appeared,
  the qube powered off 10.1 s later and the next boot was clean. Not driven through its real caller: dom0 called
  qubes.WaitForSession 0 times in the qrexec logs of the last two campaigns.
- The user-mismatch gate and the gui-agent's transport abort do not call it yet.
- The default-user notices (user mismatch, user changed) are shorter, in the other notices' style.

## 2. Notifications in seamless mode

- **Toasts in a burst keep their buttons and their own rows.** With banners off, nine actionable toasts posted at once
  took the window path as a burst; the agent then claimed all nine for dom0, and they arrived as ONE row reading
  "9 notifications", with no buttons. A burst now keeps each toast's verdict while the agent watches; a toast the agent
  claims is forwarded with its plan, on its own, and is never folded into a summary row. Measured on a test build
  (4.3.49.1715), same stimulus: nine claimed, nine dom0 rows, each with its plan; a dom0 click on such a row is not
  measured.
- **A claimed toast from a burst is forwarded at once.** It could be parked as "verdict pending" with nothing left to
  wake it on a quiet guest, so it showed nowhere.
- **One toast's text is no longer taken for another's.** With two same-title toasts from one app pending together, the
  newer toast's signal could answer for the older, and the older toast took the wrong path. The bridge now identifies a
  toast's row only by its own id, in the signal path, the fallback and the path used while ETW is down. Measured with a
  forced same-title pair on test builds: 5 of 5 wrong before, 5 of 5 right after. The fallback and ETW-down paths were
  read in code, not driven.
- **A reminder stacked above another card waits for its verdict as long as a reminder does**, so it does not reach dom0
  without its buttons. Read in code, not driven.
- **bridge.log names its build** at every start (a QWTBIRTH line), so an upgrade's log sweep can tell the old bridge's
  lines from the new one's.

## 3. Autologon with no password

- An account armed for autologon with an empty password (the arming tested by Windows' logon answer 1327) was read as
  "password GONE": the boot guard exited 2 at every boot, which sent dom0 a death notice and made the update path hold
  every reboot, and the agent raised a false "waiting at the sign-in screen" notice. Measured on a Windows 11 test
  build (4.3.49.1706): two password-less boots with no guard death, no false notice and no failed logon counted.
- An empty secret counts only while the account's password really is blank: if a password is set later, Windows cannot
  sign the account in with the empty secret, and the guard and the agent now say so (measured on the same build).
- The agent asks Windows that question once per process and account when the answer is "no", so UAC, lock and
  Ctrl+Alt+Del prompts cannot add up to an account lockout. Found in review; not measured.

## 4. Installer: service recovery

- The installer disarms QdbDaemon's, QrexecAgent's, the GUI watchdog's and the PV network service's restart-on-failure
  before it stops them. A stage that failed between that and the end left them with no recovery. A failed stage now
  restores it, last, after its own service starts.
- A service that was removed in between (the uninstall-first path) is forgotten rather than reported as a re-arm
  failure.
- Recovery is read from the registry, not from `sc qfailure`'s text, which German Windows translates: on German guests
  armed services had read as bare. Measured on a German Windows 11 quick-upgrade of this package: 12 of 12 checks passed
  and the readback saw the armed actions.

## 5. Guest tools ship signed; console and caption fixes

- **The updates relay, the posix `cat` and the PV network setup are compiled and signed in CI** (they were compiled on
  the guest, unsigned), and the PV console tty is signed. Windows could not cache an unsigned file's signing level and
  checked it again at every first start. The installer already trusts the package's certificate. Measured on Windows 10
  and Windows 11 quick-upgrades: "cached 28 of 28" signing levels, 12 of 12 checks passed.
- **A window whose captured size is stuck after its title bar was stripped is queued for the next tracking pass**, so a
  quiet desktop no longer keeps showing its shifted, pre-strip picture. Read in code, not driven.
- The PV network setup script, when pushed alone to an installed guest, uses the installed `qwtng-netsetup.exe`.

---

## Verification

One full acceptance of this build on 2026-12-07. The failproof suites ran on its fault-injection twin, built from the
same commit.

| what | result |
|---|---|
| build | `build-4.3.49.1719` = release-package run 47719191706 at `4e65cd72`, agent `4d1cd03e5830`, core-agent `9d1d598`, version 4.3.49 |
| fault-injection package | run 47720300187, same commit |
| package | `verify-release-package`: PACKAGE COMPLETE (version 4.3.49.1719), 14 gates passed |
| install matrix | all 8 cells (clean install, reinstall, in-place MSI upgrade and an AppVM from a template carrying this release, each on Windows 10 and Windows 11): **89 checks PASS, 0 FAIL, 0 INVALID** |
| feature tests | **updater-component**, **notify-errors-guest-test**, **crop-before-map**, **template-update** (3 rounds, German Windows 11), **supervision-gate** and **uac-on**: PASS |
| remainder suites | **gate-preflight**, **p3a-etw-gate**, **toast-hold-test**, **log-sweep** and **failproof-gates**: PASS |
| record and gate | `gate-scope` over `v4.3.48-agent0ceac2e..4e65cd72`: satisfied, 18 suites required, 20 covered |
| full release gate | `cut-release.sh` re-runs both checks on this build and refuses to publish if either fails. This release is cut with no override |

How it got there: the first launch was refused at minute 0 by the campaign's own census, before any guest was touched:
the new qubesdb-failure error lines were not yet known to the log sweep. They were added as reported (not silenced) lines
and the campaign was launched again; every suite passed on its first run.

toast-hold-test: 13 scenario verdicts, 0 FAIL, 0 ungraded. Two rows are graded by a person from dom0 screenshots; both
were read and match (S3iii: the banner showed the first toast's title until the second toast arrived, then the second's;
S3iv: the reminder's own banner with its button, and no copy of the bridged toast in it).

**Open items.**
- **The PV console could stop taking error lines.** From 2 s after QdbDaemon was killed, every write to the console
  failed, still 4 minutes later, so error lines did not reach dom0's console log, the qubesdb-failure line included.
  A burst of log writes alone did the same on this build. The cause is two unchecked return values in the console
  monitor; the fix is in the next build, not in this one.
- **A window-path toast's banner can reach dom0 late** (about 11 s once, on a test build); which side held its first
  ETW signal is not known.
- **A toast queued behind a guest banner, which Windows then never shows, is late.** It reaches dom0 only after the
  shell's measured queue bound (about 130 s on 4.3.49.1715), now with its buttons. Carried from 4.3.48; not in the
  published release body.
- **A toast can be shown twice**, as a dom0 notification and as a card in the guest's banner, on paths not yet closed.
- Windows 10: the Start menu can be mapped late after it opens (carried from 4.3.47); the cause is not known.

---

## Upgrading

In-place MSI major upgrade from an earlier 4.3.x. Windows' automatic updates remain **off** on templates and AppVMs,
where dom0 drives every install; on a StandaloneVM with direct internet they stay on, without automatic restarts while
a user is signed in.
