# QWT-NG 4.3.50 — Windows qubes made from dom0 with one command (qwt-ng), a setup window, privacy defaults, dom0-driven updates that clean up after themselves, and dom0's keyboard layout followed

## The shape of this release

This release adds `qwt-ng`, a dom0 tool shipped in the RPM, that creates a Windows qube from dom0 and installs these
tools into it (section 1), and that installs and activates Office 2024 LTSC offline (section 2). The installer gets a
setup window with a Default / Custom first page (section 3) and privacy defaults (section 4). Updates driven by dom0
remove what Windows keeps to go back and restart the qube without the sign-out prompt (section 5). dom0 can install
applications with winget into a template (section 6). The agent follows dom0's keyboard layout, including 131 XKB
variants Windows has no layout for (section 7), and settles clicked windows faster (section 8).

The package changes the agent, the installer and its setup window, the updater and its relay, the qrexec services
(core-agent) and the dom0 RPM, which now carries `qwt-ng` and replaces the legacy `qubes-windows-tools` package in place.

---

## 1. qwt-ng: a Windows qube from dom0

- `qwt-ng create <name>` makes the qube, fetches Windows itself by default (the current Windows from Microsoft's
  download page, not the frozen 24H2 Media Creation Tool catalog), installs it unattended and installs these tools.
  `--iso` takes media you already have; multi-edition retail media also needs `--install-key` with a generic key.
- dom0 builds and parses nothing: the answer stick is built and read back in a disposable qube.
- Fetched media comes in three flavors: `sc` (the default when qwt-ng fetches Windows), `regular`, and `core` (NOT
  updatable). Media given with `--iso` is installed as it is.
- It makes a TemplateVM by default, the one class dom0 updates with no netvm; root 32 GiB, private 10 GiB by default.
- `qwt-ng appvm` makes a Windows AppVM with the settings `qvm-create` does not carry; `qwt-ng upgrade <qube>` upgrades
  the tools in a template or standalone qube from this package; `qwt-ng menu` sets the application menu from the
  guest's apps; `qwt-ng repair-aliases` repairs app execution aliases in AppVMs made before a template upgrade;
  `qwt-ng purge-rollback` removes what Windows keeps to go back.
- A failed stage 2 reaches dom0 at once instead of waiting out the install.
- While the tools install, qwt-ng no longer polls the guest over qrexec: stage 2 writes its result on the answer
  stick and powers the qube off, and qwt-ng reads the stick. **KNOWN DEFECT (found after the cut): on this build
  create does not finish on any Windows.** After stage 1 the stick is a fixed Xen PV disk, Windows gives a
  partitionless FAT on a fixed disk no volume, so stage 2 cannot write its result and create waits out its
  `--timeout` with QWT installed (measured on Windows 10 19045 and Windows 11 26300; reported as GitHub issue 12).
  A fix that partitions the stick is on main, not yet proven by a real create. The serviceable-core template made
  from dom0 end to end by hand was on an earlier candidate (1838), which learned of the finished install over
  qrexec; the test rig ran no `create` on this build.
- Not measured on the rig on this build: a `create` from the default (downloaded) Windows source.

## 2. Office 2024 LTSC from dom0

- `qwt-ng create --office` installs Office LTSC 2024 in the new qube (fetched from Microsoft's Office content service,
  or `--office-image` for an image you have); `qwt-ng office-install` puts it on an existing qube.
- `qwt-ng office-activate <qube> <key>` (or `--key-file`) installs a MAK and prints the installation ID;
  `qwt-ng office-confirm` types Microsoft's confirmation ID and Office activates offline. `qwt-ng
  office-activate-online` does the same with the Windows qube itself offline: a temporary qube fetches the
  confirmation ID. The verdict is the licence status read back (`qwt-ng office-status`).
- Office activated in a template stays activated in AppVMs based on it.

## 3. The setup window

- `install.cmd` opens a setup window. Its first page is Default / Custom; Default installs the options as Custom
  starts them. `/auto` shows a read-only progress window.
- Keyboard layouts, app tweaks and the session lock run before the GUI agent stops. When the display and network
  drivers are replaced, the window says so: the qube's windows disappear from dom0 and return at its next start.
- New switches: `/nodefender` switches Microsoft Defender's real-time protection off and checks that it is off;
  Windows refuses this while Tamper Protection is on (the default on retail Windows 11), and the installer then stops
  before changing anything and says so. `/console` keeps the console instead of the window.

## 4. Privacy defaults

- Off by default: DiagTrack (held off at every boot), Start and Search network access (also for Search's WebView2
  children), Bing and Start's Recommended section, WER, Office, Edge and inventory uploads; the touch keyboard,
  handwriting and voice typing. MRT follows Defender.
- Opt back in with `/telemetry`, `/startmenuweb`, `/inputpanel`; `/disablestartmenu` switches the Start menu off and
  publishes no Start entry to dom0 (four boxes in the setup window; `--telemetry` etc. from `qwt-ng create`). A
  choice is recorded in the guest and holds across upgrades; `/defaultprivacy` forgets it.
- On a networked qube, Start search showed Bing results and a weather card although Windows' "no web search"
  policies were set; with the firewall rules neither process connected (measured, Windows 11 25H2).

## 5. Updates driven by dom0

- Every dom0-started update pass ends by removing what Windows keeps to go back; a purge a pass deferred runs at the
  start of the next install pass. The Qubes Update output shows the purge's result as its own line, and a purge
  that fails does not fail the update. Measured once on a 4.3.50 test build (3648 MB removed); not yet after a real
  feature update. A kept download is reclaimed once no restart is pending.
- The pass restarts the qube with no "you are about to be signed out" window, and closes apps at the restart.
- A template gets the machine-wide WinINet proxy Windows Update reads, so a template of the default `sc` flavor is
  updated by dom0 (measured on one `sc` template on a 4.3.50 test build: it installed its first update); an app qube drops the template's relay and legacy proxy values, including their 32-bit copies.
- A StandaloneVM updates like a Linux one: online over its own route, or "no updates" offline.
- An update pass running during a tools upgrade is settled, not ended.

## 6. winget from dom0 into a template

- winget is on the machine Path, and the updates relay serves dom0's SYSTEM winget on a template (no netvm), so a
  dom0 command can install an application such as a browser into the template. Measured on this build (4.3.50.1849)
  on a TemplateVM with no netvm: the README's Chromium and Firefox winget lines, run as SYSTEM, both exit 0. They were
  run over qrexec from a test qube, which arrives as SYSTEM; Firefox was also installed by hand from dom0 with `qvm-run -u SYSTEM`, machine scope, into a
  serviceable-core template on a 4.3.50 release candidate.
  The same winget run as LocalService or NetworkService is refused by the relay (its log shows DENY for both).
- App execution aliases copied as directories by profile relocation (winget "not recognized") are repaired by the
  installer.

## 7. Keyboard layout follows dom0

- The agent follows dom0's keyboard layout. The installer registers 131 generated Windows layouts for the XKB variants
  Windows has none for; dead-key compositions come from XKB's Compose table. A key no longer follows the XKB group.

## 8. Clicks

- A clicked window that froze on the press settles without waiting for a frame or for the pointer to stop.

## Verification

One full acceptance of this build on 2026-12-16. The failproof suites ran on its fault-injection twin, built from the
same commit.

| what | result |
|---|---|
| build | `build-4.3.50.1849` = release-package run 49751866145 at `1bb56c12`, agent `b50209fc`, version 4.3.50 |
| fault-injection package | run 49751870702, same commit |
| package | `verify-release-package`: PACKAGE COMPLETE (version 4.3.50.1849), 14 gates passed |
| install matrix | all 8 cells (clean install, reinstall, in-place MSI upgrade and an AppVM from a template carrying this release, each on Windows 10 and Windows 11): 89 checks passed; the two upgrade cells' log sweeps could not measure (below) and were re-run: **31 passed, 0 failed**, both sweeps clean |
| feature tests | **updater-component**, **notify-errors-guest-test**, **crop-before-map**, **template-update**, **supervision-gate** and **uac-on**: PASS |
| remainder suites | **gate-preflight**, **p3a-etw-gate**, **toast-hold-test**, **log-sweep** and **failproof-gates**: PASS |
| record and gate | acceptance record CLEAN (7 cell groups clean, the two re-run failures superseded); `gate-scope` over `v4.3.49-agent4d1cd03..1bb56c12`: satisfied, 18 suites required, 20 covered |
| full release gate | `cut-release.sh` re-runs both checks on this build and refuses to publish if either fails. This release is cut with no override |

How it got there: the first campaign's two upgrade cells were graded INVALID, not failed: our log sweep dated the
lines of a log the notification bridge holds open from the file's last-write time, which lags while the file is
open, so the new bridge's lines fell a day early and the sweep could not tell whether it had run. The sweep now
anchors those lines to the collection time (86962468), and the two cells were re-run on the same package: both
clean, with the new bridge's lines counted.

toast-hold-test: 25 rows, 21 PASS, 0 FAIL; two INFO rows name paths this run did not exercise (S5, the whole guest
desktop as one dom0 window; and a banner re-mapped after the hold unmapped it); two rows graded by a person from dom0
screenshots, both read and matching (S3iii: the banner showed the first toast's title until the second arrived, then the second's - the
swap sits between captures at 14:19:14Z and 14:19:27Z, the second toast at 14:19:20Z; S3iv: the reminder's own
banner with its button, and no copy of the bridged toast in it).

**Open items.**
- **winget's `msstore` source fails on a template** (a server certificate mismatch through the relay); the `winget`
  source works (section 6).
- **A dom0-driven update pass can lose its channel to the guest**; the cause is not measured.

**From 4.3.49's open items.**
- **Fixed in this build: the PV console stopping taking error lines.** The console monitor's two unchecked returns are
  patched (e3fe95dc). Measured with the same probe on the same qube: after a burst of 16 parallel writers, the old
  monitor (4.3.49.1719) accepted 0 of 16 console opens 10 s later and stayed wedged with no QdbDaemon kill; the patched
  one (4.3.49.1721, a test build) accepted 16 of 16.
- **Carried, unchanged:** a window-path toast's banner can reach dom0 late; a toast can be shown twice, as a dom0
  notification and as a guest banner card, on paths not yet closed. Also carried from the 4.3.49 notes, with no change
  aimed at them in this release: a toast queued behind a guest banner that Windows never shows reaches dom0 only after
  the shell's queue bound (about 130 s); on Windows 10 the Start menu can be mapped late. The notification bridge and
  the agent's toast and Start-menu handling are unchanged in this release.

---

## Upgrading

In-place MSI major upgrade from an earlier 4.3.x, or `qwt-ng upgrade <qube>` from dom0 for a template or standalone
qube. Windows' automatic updates remain **off** on templates and AppVMs, where dom0 drives every install; on a
StandaloneVM with direct internet they stay on, without automatic restarts while a user is signed in.
