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

Release **[v4.3.52-agent799784f](https://github.com/arkenoi/qubes-win-idd-driver/releases/tag/v4.3.52-agent799784f)** — agent `799784f`, package `4.3.52`, built from commit `d4427c87` (build 4.3.52.1901). See
[`docs/RELEASE-NOTES-4.3.52.md`](docs/RELEASE-NOTES-4.3.52.md).

> **Published with no override, on a CLEAN acceptance record and a met change-scoped gate.** On these exact bytes:
> package verification; the eight-cell install matrix (clean install, reinstall, upgrade and AppVM, on Windows 10
> and Windows 11), 89 checks, no failure; all six feature tests and all remainder suites. The coverage receipt
> covers 20 suites; this change required 18.

**New in 4.3.52**
* **Windows follows dom0's monitor layout:** one display per dom0 monitor, at dom0's positions and sizes, from the
  stock `qubes.SetMonitorLayout`; back to one display when a monitor goes; Windows at 100 %, not 200 %. `qwt-ng
  create` and `upgrade` set `no-monitor-layout ''` so dom0 sends the layout.
* **Maximize is Windows' own** and fills only the monitor the window is on.
* **One fullscreen setting:** dom0's `gui-allow-fullscreen` for the qube (else the GuiVM's default) decides whether a
  borderless app goes fullscreen. `service.gui-fullscreen` is retired.
* `qwt-ng create --iso` puts in the generic key for Windows 10/11 Pro, so Setup no longer stops at its key page.
* `qwt-ng create` keeps dom0's calls out of the boot where QWT is installed; in 4.3.51 a create froze right after
  dom0's application-menu call landed there. This avoids the trigger; the freeze itself is not explained.
* The display driver logs to `qubes-idd-<date>.log` in the Qubes log directory like every other component, and a
  reinstall no longer meets the installer's Restart Manager error 351.
* Window shadows apply right after logon.

**Measured where:** the acceptance campaign has no second monitor. Monitor layout and maximize were measured on
earlier 4.3.52 development builds, on a one-monitor test dom0 with its layout split in two; **a real two-monitor
dom0 was not available**, and the work area of a second monitor is still open. The create hold was measured on
builds 1861 and 1867.

4.3.51 ([notes](docs/RELEASE-NOTES-4.3.51.md)) was a hotfix of 4.3.50: `qwt-ng create` finishes again (the answer
stick has a partition table). 4.3.50 ([notes](docs/RELEASE-NOTES-4.3.50.md)):

> **Published with no override, on a CLEAN acceptance record and a met change-scoped gate.**
> - On these exact bytes the full eight-cell matrix ran: clean install, same-version reinstall, in-place
>   upgrade and template→AppVM derivation, on both Windows 10 and Windows 11. **89 checks passed, 0
>   failed**; the two upgrade cells' log sweeps could not measure (a dating defect of our own sweep, fixed) and
>   were re-run on the same package: 31 passed, 0 failed, both sweeps clean.
> - All six feature tests and all five remainder suites passed.
> - **All 18 modules this diff requires were covered** (20 ran)
>   ([`docs/ADR-acceptance.md`](docs/ADR-acceptance.md)).
>
> **Known defects:** `qwt-ng create --iso <your ISO>` of media with several editions needs `--install-key` with
> the generic key of the edition you name: without it Setup asks for a key and create waits out its `--timeout`
> (qwt-ng adds the key itself only when it downloads Windows; fixed in 4.3.52). A dom0-driven update pass can lose its channel to the guest (cause not measured). winget's
> `msstore` source fails on a template (a certificate mismatch through the updates relay); `--source winget` works.
> A notification's banner can reach dom0 late (about 11 s, seen once on a test build; cause not yet known).
> A notification queued behind a banner shown in the guest, for which Windows then never shows a banner, still
> reaches dom0 only after the measured queue bound (about 130 s on a test build), now with its buttons.

**Which fixes were exercised on a guest** (the case the fix is for happened on a guest running the fix):

| fix | exercised? |
|---|---|
| winget run as SYSTEM installs a browser into a template with no netvm | **yes, on 4.3.50.1849** (a Windows 11 template upgraded to 1849; both browser lines exit 0, run over qrexec; by hand from dom0 with `qvm-run -u SYSTEM`, Firefox in machine scope, into a serviceable-core template on a 4.3.50 release candidate) |
| `qwt-ng create`: a template from dom0 | **yes, on 4.3.51.1855, from an ISO**: Windows 10 22H2 and Windows 11 26300 from Microsoft's ISOs with `--iso` and the generic Pro key, each finished through the answer stick (16 and 24 min). On 4.3.50.1849 create did not finish. The default download path (serviceable core) finished by hand on 4.3.50 candidate 1838 only; not run on 4.3.51 |
| Office LTSC 2024 activated from dom0 with `office-activate-online` | **yes, on 4.3.50.1779** (licence status read back: licensed); activation in a template carries to its AppVMs, checked by hand |
| A serviceable-core template installs its first update from dom0 | **yes, on a 4.3.50 test build** |
| An update pass ends by removing what Windows keeps to go back | **yes, once on 4.3.50.1795** (3648 MB); not after a feature update |
| dom0's keyboard layout followed in the guest | **the layout table maps all 575 XKB variants (4.3.50.1791)**; typing in each layout not measured |
| Start and Search get no network by default | **yes, Windows 11 25H2** (neither process connected) |
| The PV console keeps taking error lines after a burst | **yes, on a test build** (0 of 16 console opens accepted by the old monitor after a burst, 16 of 16 by the patched one) |

**dom0: `qwt-ng` in the RPM**
* `qwt-ng create` makes a Windows template from dom0: Windows fetched from Microsoft (or `--iso`), installed
  unattended, then QWT; `--office` adds Office LTSC 2024. `appvm`, `upgrade`, `menu`, `repair-aliases`,
  `purge-rollback` and the Office commands (`office-install`, `office-activate`, `office-confirm`,
  `office-activate-online`, `office-status`) do the rest from dom0. The RPM replaces legacy `qubes-windows-tools`.

**Installer**
* `install.cmd` opens a setup window (Default / Custom); `/auto` shows read-only progress; `/nodefender` switches
  Defender off and stops, changing nothing, while Tamper Protection is on.
* Privacy by default: DiagTrack, Start and Search network, Bing and Recommended, WER and Office/Edge/inventory uploads
  off; touch keyboard, handwriting and voice typing off. `/telemetry`, `/startmenuweb`, `/inputpanel`,
  `/disablestartmenu`; `/defaultprivacy` forgets recorded choices.
* winget is on the machine Path, so dom0 can run it as SYSTEM; app execution aliases broken by profile relocation
  are repaired.

**Updates (dom0-driven)**
* Every pass ends by removing what Windows keeps to go back; the restart has no sign-out window; a template gets
  the machine proxy Windows Update reads, so a serviceable-core template is updated by dom0; the relay serves
  dom0's SYSTEM winget on a template.

**Agent**
* Follows dom0's keyboard layout, including 131 generated layouts for XKB variants Windows lacks.
* A clicked window frozen on the press settles without waiting for a frame or for the pointer to stop.

**PV console**
* The console monitor's two unchecked returns are patched, so a burst of log writes no longer stops error lines
  reaching dom0.

Everything 4.3.49 and earlier brought is carried forward; see the history below.
Full detail in [`docs/RELEASE-NOTES-4.3.50.md`](docs/RELEASE-NOTES-4.3.50.md).

**"Updates available" again right after an update is Windows Defender, not a defect.** Microsoft republishes
Defender definitions several times a day. Since 4.3.44 definition updates are not counted in the number dom0
is told; they are still offered, installed and recorded.

| file | use it for |
|---|---|
| [`qubes-windows-tools-ng-4.3.52-1901.agent799784fb0046.noarch.rpm`](https://github.com/arkenoi/qubes-win-idd-driver/releases/download/v4.3.52-agent799784f/qubes-windows-tools-ng-4.3.52-1901.agent799784fb0046.noarch.rpm) | **dom0** — installs the ISO at `/usr/lib/qubes/qubes-windows-tools.iso`, auto-patches `qvm-create-windows-qube` to use it, and runs nothing in dom0 |
| [`qwt-improved-setup.iso`](https://github.com/arkenoi/qubes-win-idd-driver/releases/download/v4.3.52-agent799784f/qwt-improved-setup.iso) | attach to a running Windows qube as a CD and run `install.cmd` elevated |
| [`qubes-tools-4.3.52.exe`](https://github.com/arkenoi/qubes-win-idd-driver/releases/download/v4.3.52-agent799784f/qubes-tools-4.3.52.exe) | the installer on its own, if you already have a way to get a file into the guest |
| [`qubes-updates-relay.exe`](https://github.com/arkenoi/qubes-win-idd-driver/releases/download/v4.3.52-agent799784f/qubes-updates-relay.exe), [`qubes-posix-cat.exe`](https://github.com/arkenoi/qubes-win-idd-driver/releases/download/v4.3.52-agent799784f/qubes-posix-cat.exe), [`qwtng-netsetup.exe`](https://github.com/arkenoi/qubes-win-idd-driver/releases/download/v4.3.52-agent799784f/qwtng-netsetup.exe) | the signed guest tools the ISO already carries, published on their own |
| [`SHA256SUMS.txt`](https://github.com/arkenoi/qubes-win-idd-driver/releases/download/v4.3.52-agent799784f/SHA256SUMS.txt) | checksums for all of them |

The dom0 RPM is unsigned, so `qubes-dom0-update` will refuse it; install it directly:

```
sudo rpm -Uvh qubes-windows-tools-ng-4.3.52-1901.agent799784fb0046.noarch.rpm
```

It supersedes the legacy `qubes-windows-tools` package in place: if that is installed, the same command removes it
and puts this ISO at its path (`rpm -i` would refuse instead, on that shared path).

With the RPM in place, dom0 can attach the media itself — `qvm-start <vm> --install-windows-tools`
hands the guest exactly this ISO as a CD.

Upgrading a guest that runs an older build of this package, or stock QWT, is a plain in-place upgrade: run the
installer. From an older build of this package: **validated** on Windows 10 and 11. From stock QWT 4.2.2: **not
exercised** since August 2026.

**Hand-created qube?** Run `qvm-features <qube> vmexec 1` and `qvm-prefs <qube> qrexec_timeout 1800`
in dom0 (on the template; AppVMs inherit), or the Qubes Update tool fails against it.

### Quick start: a Windows template, an AppVM and a browser, from dom0

Everything below runs in dom0 and types nothing into Windows. It needs this package's RPM installed in dom0
(see *Download*).

**1. Make the template.**

```
qwt-ng create win11
```

This makes the TemplateVM `win11`: Windows 11 fetched from Microsoft, installed unattended as the *serviceable
core* (below), then Qubes Windows Tools from this package. It ends with the template shut down. Expect about 20 min
plus the first download. `--office` adds Office LTSC 2024, `--nodefender` (only on the `regular` flavor) switches
Defender off, and `qwt-ng --help` lists every option. dom0's Qubes Update tool updates the template like any other;
it needs no netvm. dom0 needs about 8 GiB free for the downloaded serviceable core. A serviceable-core
template has been made from dom0 end to end by hand on an earlier 4.3.50 candidate (1838). On 4.3.51, create
finished from Microsoft's Windows 10 and Windows 11 ISOs given with `--iso`. On 4.3.52, create's install-boot hold
was measured on development builds 1861 and 1867; create itself was not run on the release build (1901), and this
default download path has not been run since 1838.

**2. Put a browser into the template.** The template needs no netvm: like a Linux template, it downloads through
the updates proxy, and Qubes Windows Tools lets winget through it.


```
qvm-start win11
qvm-run -p -u SYSTEM win11 'winget install -e --id Hibbiki.Chromium --scope machine --source winget --accept-package-agreements --accept-source-agreements --disable-interactivity'
qvm-run -p -u SYSTEM win11 'winget install -e --id Mozilla.Firefox  --scope machine --source winget --accept-package-agreements --accept-source-agreements --disable-interactivity'
qvm-shutdown win11
while qvm-check --quiet --running win11; do sleep 5; done
```

Do not use `qvm-shutdown --wait` on a Windows qube: it kills the qube if it has not halted within 60 s, and a
Windows template finishing an install often takes longer.

`-u SYSTEM` runs winget with the rights `--scope machine` needs, so the browser is installed for every user and
every AppVM of the template. QWT puts `winget` on the machine Path for this (from 4.3.50; before it, SYSTEM had no
`winget`): it takes effect from the template's next start after QWT is installed or upgraded. `--source winget` keeps to the community repository; the Store source does not work on a template.
Measured on 4.3.50.1849 on a Windows 11 template (an existing template upgraded to 1849) with no netvm: both lines exit 0 (run as SYSTEM over
qrexec from a test qube), and Firefox was installed by hand from dom0 with `qvm-run -u SYSTEM`, machine scope, into a serviceable-core
template on a 4.3.50 release candidate (the core keeps App Installer, winget, by design).

**3. Office LTSC 2024 in the template, and its activation.** Easiest at creation: `qwt-ng create win11 --office`
fetches Office LTSC 2024 from Microsoft (every file checked against Microsoft's hash) and installs it after QWT. For
a template that exists already, build an Office image once with `/usr/share/qubes-windows-tools-ng/office-stage.sh`
in a Linux qube with a network, then:

```
qwt-ng office-install win11 <that-qube>:/path/to/office-image
```

Activate with your volume (MAK) key. The template needs no network for either way:

```
# a) online in one step: a temporary networked qube trades the IDs with Microsoft's activation service
qwt-ng office-activate win11 --key-file /home/user/office-mak.txt
qwt-ng office-activate-online win11

# b) fully offline, by phone or Microsoft's web page
qwt-ng office-activate win11 --key-file /home/user/office-mak.txt   # prints the installation ID
qwt-ng office-confirm win11 <last 5 characters of the key>          # type the 48-digit confirmation ID

qwt-ng office-status win11
```

The key file is one line, the 25-character key. It reaches Windows as a file, never on a command line, and Windows
deletes it on first read (a key typed on the dom0 command line stays in dom0's shell history). The activation is
stored on the template's C:, which every AppVM boots from: Office activated in the template is activated in its
AppVMs (checked by hand, December 2026). Shut the template down afterwards (`qvm-shutdown win11`, then wait until it is halted) to keep it.

**4. Make an AppVM from it.**

```
qwt-ng appvm work --template win11 --netvm <your-netvm>
qvm-start work
```

`appvm` is `qvm-create --class AppVM` plus what `qvm-create` does not copy from a Windows template (HVM, no Linux
kernel, memory, vCPUs, qrexec timeout, the os and timezone features) and its application menu. The browser
installed in step 2 is in the menu.

**What the serviceable core is.** `sc`, the default `--windows-flavor`, is Windows 11 stripped at install, about as
far as tiny11 core goes, but with two things core cannot do: Windows Update is left as Microsoft ships it, so the
qube **updates like any other Windows qube**, and anything removed can come back from
`C:\Windows\tiny11sc\tiny11sc.cmd`. What it removes:

* Edge (and EdgeUpdate) and Microsoft Defender (`tiny11sc -Component Defender` brings Defender back, best effort);
* every provisioned app except an allowlist: the Store, App Installer (winget) and their frameworks, which are how
  apps come back;
* Features on Demand such as Steps Recorder, Quick Assist, IE mode, handwriting, OCR, speech, legacy Media Player,
  WordPad, PowerShell ISE, the Wi-Fi drivers, the OpenSSH client and WMIC;
* optional features such as Recall, Work Folders and PowerShell 2.0.

What it keeps, each for a reason: VBScript (QWT's Start-menu entry runs one), the system Notepad, the Ethernet
drivers, the inbox WebView, and OneDrive's installer (hard-linked from the component store, so deleting it frees
nothing; it never runs at logon). `regular` is Windows as Microsoft ships it. `core` cuts the component store too
and can never be updated (see `--windows-flavor` below). The full lists are in `mgmt/tiny11sc/README.md`.

### New in 4.3.50: a Windows qube, QWT and Office from dom0 commands

The RPM now ships `qwt-ng`, a dom0 command that builds a whole Windows qube with nothing typed in the guest:

```
qwt-ng create win11                       # Windows 11 + QWT, unattended; Windows is fetched from Microsoft
qwt-ng create win11 --office --nodefender # + Office LTSC 2024 (fetched too), + Defender off
qvm-start win11                           # create leaves the qube shut down
qwt-ng office-activate win11 XXXXX-XXXXX-XXXXX-XXXXX-XXXXX      # installs your MAK, prints the installation ID
qwt-ng office-activate win11 --key-file /home/user/office-mak.txt   # the same, the key read from a dom0 file
qwt-ng office-confirm win11 <last 5 characters of the key>   # asks for the confirmation ID, activates offline
qwt-ng office-activate-online win11   # or: online in one step; win11 stays offline (a template works too)
qwt-ng office-status win11
qwt-ng purge-rollback win11               # after Windows moved to its next release: drop what it keeps to go back
```

* **`create`** makes a TemplateVM (or `--class StandaloneVM`), installs Windows with an answer file, then QWT
  from this package's ISO (`/usr/lib/qubes/qubes-windows-tools.iso`), and Office with `--office`. Every step's
  success or failure is reported in dom0 - a failed installer stage, either stage, ends the command with its log
  lines instead of waiting out the deadline, and so does a Windows Setup failure before Windows is installed
  (Setup's own log is copied off WinPE's ramdisk onto the answer stick, and its error lines are shown). About 18 min without Office, about 24 with it, on our rig, plus the
  first download. `qwt-ng --help` lists the options (memory, disk sizes, locale, user, password).
* **One command, nothing to pick.** What `create` needs and is not given, it downloads: Windows 11 from Microsoft's
  download page, the current build (26300.9457 on 2026-12-14; Microsoft bans an address for a day after a few
  requests, and a language other than English needs `--windows-language`) - or, with `--windows-source mct`, from
  the Media Creation Tool catalog (the file checked against the catalog's SHA-1, rebuilt into an install ISO
  holding the one edition installed), which is **frozen at 24H2 26100.4349**: read on 2026-12-14, its
  products.xml is dated 2025-06-08 and lists that build only. Until 2026-12-14 the catalog was the default, so a template made with an earlier
  4.3.50 `create` started on that build - and, with `--office`, Office LTSC 2024 at the
  newest version Microsoft lists, every file checked against Microsoft's published hash. dom0 has no network: the
  download runs in a temporary qube with one, made from your disposable template's template and removed
  afterwards. The files stay in dom0's `~/.cache/qwt-ng/media` and the next `create` reuses them
  (`--refresh-media` fetches them again). A cached ISO ages as Microsoft ships updates. What brings a template current
  depends on the class (see *Windows updates* below): a template (`--class TemplateVM`, the default) is updated by dom0's Qubes
  Update tool with no netvm - measured on a template of the default `sc` flavor: its first update installs, with no
  restart first (a `regular` template, and one from `--iso` media, are not measured on this build); a StandaloneVM
  (`--class StandaloneVM`) updates itself only if it has a netvm (`--netvm`), and
  **a standalone with no netvm is not updated at all** (its updater records `skipped-standalone`). Microsoft changes its download
  page's protocol from time to time; when the download fails, `create` stops and says so.
  dom0 needs about 7 GiB free for Windows (8 for `sc` and `core`) and 5 GiB for Office in that cache; the
  temporary qube's private volume is grown to 50 GiB, of which a `sc` build uses about 12 (measured).
* **Three flavors of Windows** (`--windows-flavor`), made from the fetched media in the same temporary qube:
  * `sc` (the default) - *tiny11 serviceable core*: no Edge, no Defender (`regular` keeps it unless
    `--nodefender`), provisioned
    apps, Features on Demand and optional features removed, Windows Update left exactly as shipped - so it should update like any other Windows qube of its class
    (above: by dom0 as a template, by itself as a standalone with a netvm) - and everything removed should come back
    (neither measured on `sc` yet) with
    `C:\Windows\tiny11sc\tiny11sc.cmd`.
  * `regular` - Windows 11 as Microsoft ships it.
  * `core` - *minimal core*: `sc` plus the component store cut down to what the installed system runs on and
    Windows Update switched off. **A core qube can never be updated**, and nothing removed can be added back.
    `create` marks it so: the qube gets `qvm-features <vm> skip-update 1` (dom0's updater and its "updates
    available" notices leave it out) and QWT goes in without its Windows Update agent (`/noupdates`). Use it for
    a qube you throw away and rebuild, never for one you keep. Its first boot sits a long time at "This might take
    a few minutes" (about 25 minutes, measured once), and `create` reports its strip as `partial`: one Feature on
    Demand cannot be removed from the cut store, by design.
* **Or your own files.** `--iso` and `--office-image` take files from dom0 or from another qube (`qube:/path`,
  looped there, read-only, never copied into dom0). An `--iso` is installed as it is: a flavor is made only from
  the media `create` fetches, so a core ISO passed with `--iso` is not marked non-updatable. An ISO built with
  `mgmt/tiny11sc/build-tiny11sc.sh` works with `--iso` too. An Office image is built by the shipped
  `/usr/share/qubes-windows-tools-ng/office-stage.sh` in a Linux qube with a network.
* **dom0 builds nothing and reads no guest-written files.** The answer stick (answer file + QWT) is built in a fresh disposable qube
  with no network - dom0's `default_dispvm`, or `--builder-dvm` - and dom0 keeps only the finished image, to attach.
  What the guest writes back onto it is read in another fresh disposable. No extra package is needed in dom0;
  the disposable's template needs `python3` and `dosfstools`, and what a download needs (wimlib, genisoimage,
  cabextract, mtools) is installed in the temporary download qube while it runs. No Linux qube has to stay around.
* **Activation with a MAK, offline.** Give the key on the command line or in a dom0 file (one line,
  the 25-character key). Either way it reaches the guest as a file, never on a guest command line, and the guest
  deletes it on first read; a key typed on the command line stays in dom0's shell history. Office prints its installation ID; enter it at Microsoft's
  activation service, then run `office-confirm` with the key's last 5 characters and type the 48-digit confirmation ID at its prompt.
  Or in one step: `office-activate-online <qube>` reads the installation ID and product ID in the qube, a
  temporary networked qube trades them with Microsoft's volume activation service for the confirmation ID (the
  exchange VAMT makes), and the qube deposits it offline. The Windows qube never gets a network, so a template works
  the same way.
* **`purge-rollback`** removes what Windows keeps to undo an upgrade: the "go back" rollback (DISM
  `/Remove-OSUninstall`), `Windows.old` and the setup folders (Disk Cleanup's Previous Installations and setup-file
  handlers) and every superseded component (`DISM /StartComponentCleanup /ResetBase`), then retrims C:. On Qubes the
  way back is the root volume's earlier revisions (`qvm-volume revert`), so none of it is needed. Installed updates
  can no longer be uninstalled inside Windows afterwards. It is refused while Windows still owes a restart; shut the
  qube down afterwards to keep the result (a template's AppVMs get it at their next start). Measured on clones of a
  retail 26300 golden (2026-12-15): its nearly empty `Windows.old` removed in 2 min 20 s and 2 min 12 s, which freed
  no space (-29 and -7 MB: that golden held nothing to free); a purge cut off by a shutdown answers `FAILED
  interrupted` and can be started again. Not measured yet: after a real feature update, and whether the retrim
  hands blocks back to dom0's pool. From 4.3.50 the updater runs the same purge at the end of
  every update pass dom0 starts (see *Windows updates*), so the command is for a qube whose QWT is older.
* **Defender.** `--nodefender` (or `install.cmd /nodefender` by hand) switches Microsoft Defender's real-time
  protection off and checks that it is off. Windows refuses this while Tamper Protection is on, which is the
  default on retail Windows 11: the installer then stops before changing anything and says so. With Defender
  off, the updater leaves out the Malicious Software Removal Tool too (KB890830 follows Defender).
* **Privacy, by default.** Every install switches DiagTrack (Windows telemetry) off and keeps it off at every boot,
  blocks the Start menu's and Search's network with two Windows Firewall rules, and removes Bing's web results and
  Start's Recommended section. Office, Edge and the compatibility inventory are told to send no diagnostic data,
  and Windows Error Reporting declines Microsoft's requests for crash dumps and files. The programs that upload the
  compatibility inventory, device census, feedback and crash reports get no network, nor does the fetcher of Spotlight
  and suggestion content; Windows' usage-reporting and OneDrive's reporting and update tasks are disabled, and updates
  download without Delivery Optimization's peers or cloud. Sign-in, licensing, Windows Update and the Store keep working. With `--nodefender`,
  Defender's cloud reporting and sample upload go off too. It also switches the touch keyboard, handwriting and voice typing off and removes
  the speech and handwriting recognition features: keys come from dom0, in dom0's layout, which the guest follows.
  On a networked qube Start search showed Bing results and an IP-located weather card although Windows' "no web
  search" policies were set; with the firewall rules neither process connected (measured, Windows 11 25H2).
  `--telemetry` keeps DiagTrack and those uploaders, `--startmenuweb` gives Start and Search their network and web results back, and
  `--disablestartmenu` switches the Start menu off and publishes no Start entry to dom0, and `--inputpanel` keeps the
  touch keyboard, handwriting and voice typing (`install.cmd /telemetry`, `/startmenuweb`, `/disablestartmenu`,
  `/inputpanel` by hand; four boxes in the setup window). A feature removed by an earlier install comes back only
  through Windows Update or the Languages and Optional Features ISO. A choice is recorded in the
  guest and holds across upgrades that do not repeat it; `install.cmd /defaultprivacy` forgets it, and the setup
  window starts its boxes from it, so unticking a box there undoes that choice.
* **What only your Qubes settings can do.** On Windows Pro no policy turns diagnostic data off, and a networked
  guest still contacts Microsoft for configuration, updates, Store and push services. If a qube is to stay private:
  - **The route is the only complete control.** Give the qube no netvm, or a `qvm-firewall` allowlist that drops
    everything else.
  - **AppVMs of one template are separate devices only in part.** At every boot an AppVM replaces the template's
    MachineGuid, diagnostic data device ID, hardware profile GUID, Edge updater ID and Windows Update ID with its own, the
    same at each boot except the last. The machine SID, computer name, product ID, activation and Defender ID stay the
    template's; Windows' sign-in service shows Microsoft the template's device before it registers the AppVM's own, even
    with no account; and all your qubes may share one public address. Install a separate template for each identity that must
    not be linked. Where Microsoft 365 or another Office that you sign in to is installed in the template, its AppVMs keep
    the template's values, so that its licence keeps finding the same machine. Other software licensed in the template by
    machine ID may ask for activation in the AppVMs: set the DWORD `KeepTemplateIdentity` to 1 under
    `HKLM\SOFTWARE\Invisible Things Lab\Qubes Tools` in the template to turn this off.
  - **Keep the template's profile clean.** AppVMs start from it: do not sign in, open Edge or open the Store there.
  - **No Microsoft account** in an AppVM of a shared template, in a qube meant to stay private (a managed-account
    setup is a different configuration).

**The installer has a window.** Run `install.cmd` by hand and a setup window explains each step and shows its
progress. Its first page offers Default, which installs the recommended options and keeps a choice made at an
earlier install, or Custom, which shows every option; switches still run it in a console, and `/auto` stays
unattended.

**Earlier releases** (details on the [releases page](https://github.com/arkenoi/qubes-win-idd-driver/releases)):
* 4.3.49 — a lost qubesdb ends the qube with a notice to dom0, burst toasts keep their buttons, password-less autologon stops raising false notices, guest tools ship signed.
* 4.3.48 — dom0's notifications free the guest's banner slot, reminders keep their buttons, a toast's text box takes your typing, a broken qrexec pipe tells dom0.
* 4.3.47 — stacked notifications in seamless mode, dom0's close on Start and Search, a notification bridge that reports its own ends.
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
commit; the agent is `b50209f` on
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
qvm-volume extend <vm>:private 10GiB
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

Since 4.3.48 a notification dom0 has taken is removed from the guest, so the next guest banner shows without
waiting behind it; a reminder keeps its own banner and buttons; and a click into a notification's text box
lets you type into it.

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

Every update pass dom0 starts ends by removing what Windows keeps to go back: the "go back" rollback, `Windows.old`
and the setup folders, and every superseded component (docs/ADR-updater.md 20). On Qubes the way back is the root
volume's earlier revisions (`qvm-volume revert`); installed updates can no longer be uninstalled inside Windows. Not
while Windows owes a restart: a pass that leaves one pending defers the purge to the next pass, which is also when a
feature update's `Windows.old` first exists. The Qubes Update output shows the purge's result as its own line, and a
purge that fails does not fail the update. Measured once on a pass, on 4.3.50.1795 (3648 MB removed); not after a feature update.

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

This package installs and **activates the Qubes IddCx display driver by default** — its IddCx
monitors become the guest's **only active outputs**, one per dom0 monitor in dom0's layout (from
4.3.52), and the emulated VGA is disabled, so the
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
- Every display that is not a Qubes IDD monitor is **detached**, not merely deprioritised. An
  additional active display enlarges the desktop bounding box the agent maps as the screen, which
  lets Windows place windows in a region dom0 never sees and breaks seamless coordinates. The IDD
  monitors themselves sit exactly where dom0's monitors are, so that box is dom0's screen.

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
dom0 is told exactly that and asked for one restart (before the template wrote the connection Windows
Update reads, it cleared the failure on an `--iso` 26300 template and not on an `sc` one; since then this path
is not measured) — asked once per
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
| `qvm-features <vm> gui-allow-fullscreen 1` | the **one fullscreen setting**, dom0's own (Qube Settings, "allow fullscreen"; unset, the GuiVM's `gui-default-allow-fullscreen` applies). A **borderless app window filling the screen** (a game, a video, a presentation) asks dom0 for fullscreen: with this on it is fullscreen, otherwise dom0 maximizes it on its monitor. A maximized app with a title bar is a normal window; the boot/logon/shutdown screen is never shown, whatever the setting. The guest-side `service.gui-fullscreen` is **retired** (ignored) since 4.3.52. The **non-seamless desktop** is not gated by either: dom0 asking for the whole desktop in one window is honoured on any guest |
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
- **A guest can stop answering during or right after an install** (NOT FIXED). On record:
  - 2026-11-25, build 4.3.47.1498, Windows 10 same-version reinstall in acceptance: vCPU0 held in Xen after a
    successful grant unmap, in the close of a completed qrexec call; the guest never answered again.

  An earlier version of this line said 4.3.34 removed the install window where install stalls happened. That is
  withdrawn: the record above is later.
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
