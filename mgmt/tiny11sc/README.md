# tiny11sc — tiny11 "serviceable core"

A Windows 11 install ISO stripped to about what tiny11 core removes, with two things core cannot do:

- **(a) it updates through our dom0-driven updater** like any other Windows qube (`guest/qubes-windows-update.ps1`, ADR-updater);
- **(b) anything it removed comes back from the command line**: `C:\Windows\tiny11sc\tiny11sc.cmd`.

It has **no Defender** by default (owner, 2026-11-21), with a best-effort way back (`tiny11sc -Component Defender`).
`DEFENDER=keep` builds an image with Defender's antivirus, Security Center and SmartScreen left as Windows ships them
(Smart App Control stays off on every build, and the Sense client capability is still removed; `reg/install-*-defender.reg`
are then not merged, and `strip.ps1` keeps Defender's tasks and default definitions; `BUILD.txt` records `defender: keep`). On such a
guest, QWT's `install.cmd /nodefender` switches real-time protection off later, verified, when Tamper Protection is off.
Tamper Protection is ON on a stock Windows 11 (read on a German retail 26200 guest, 2026-12-11: `IsTamperProtected` True), and
no command can turn it off: Windows Security > Virus & threat protection > Manage settings, by hand, first.

Built on Linux from the stock Microsoft ISO. No Windows machine, no root:

```bash
mgmt/tiny11sc/build-tiny11sc.sh ~/win-iso/Win11_26300_English_x64.iso
```

Output: `Tiny11SC_<build>_<lang>_x64.iso` next to the source (or the path given as the second argument), plus a `.vendor-delta.txt`
that lists every change. Tools: `7z wimlib-imagex hivexregedit hivexget xorriso` (Fedora: `p7zip-plugins wimlib-utils hivex xorriso`;
Debian/Ubuntu: `p7zip-full wimtools libhivex-bin libwin-hivex-perl xorriso`). Disk: about 3× the source ISO, for a few minutes (no recompression).

## Why core can't do (a) and (b), and what this does instead

tiny11 core deletes most of `WinSxS` and disables Windows Update. With the component store gone, CBS can't install a cumulative
update and DISM can't add a component back. The rule here is that **nothing deletes a file the component store owns**:

| step | when | how |
|---|---|---|
| one edition (`EDITION`, default `Windows 11 Pro`; name kept exact for answer files), LZX, split into `.swm` over 4 GiB (Pro is 4.68 GB even as LZMS solid, a solid WIM can't be split, and the rig's xorriso has no UDF) | build | wimlib |
| delete Edge, EdgeCore, **Evergreen WebView2**, EdgeUpdate | build | wimlib. Not CBS components. On 26300.9457 the three are one 870 MB payload hard-linked three times, so removing Edge alone frees nothing |
| delete `Windows\System32\Recovery\Winre.wim` (791 MB) | install (strip.ps1, after `reagentc /disable`) | Not a component; WinRE is useless in a qube. NOT at build: the 24H2 Setup extracts it from the install image for its SafeOS and fails without it (0x80070003, measured 2026-12-12) |
| Defender, MDCoreSvc, Web Threat Defense, SecurityHealth, Sense, DiagTrack, dmwappush services off; Smart App Control off; Edge updater services and registrations gone; consumer content, Copilot, Recall, widgets, chat, OneDrive-at-logon, reserved storage off; OOBE `BypassNRO` | build | offline hives (`reg/*.reg`, hivexregedit), read back by the builder |
| Setup's TPM/Secure Boot/RAM/CPU checks off (boot.wim index 2) | build | `reg/boot-SYSTEM.reg` |
| **capabilities** (FoDs), **optional features**, **provisioned apps** | install | `strip.ps1` from `SetupComplete.cmd`, as SYSTEM before the first logon, through DISM on the running OS. Each removal goes into `C:\Windows\tiny11sc\removed.json` |
| `/StartComponentCleanup /ResetBase`, hibernation off, `reagentc /disable` | install | `strip.ps1` |

**Windows Update stays exactly as shipped**: wuauserv, UsoSvc, WaaSMedicSvc, BITS, DoSvc, CryptSvc, TrustedInstaller and Schedule
are compared against the original hive, and the build fails if any of them changed. The updater searches with the WU agent and
installs through it or through `DISM /Add-Package`. A StandaloneVM that has its own internet turns Windows' automatic updating back on
(ADR-updater §17), so USO and WaaSMedic must keep working too.

## What goes at install, and what deliberately stays

- **Capabilities removed:** Steps Recorder, Quick Assist, IE mode, Hello Face, handwriting/OCR/speech/TTS, Math Recognizer, Windows Media Player (legacy),
  extended wallpapers, legacy Paint, PowerShell ISE, WordPad, every Wi‑Fi client driver, Defender for Endpoint sensor, OneSync, OpenSSH client,
  Print Management/Fax/Scan, LA57 kernel, WMIC, XPS Viewer. A pattern that matches nothing is logged, not treated as an error.
- **Capabilities kept, each for a reason:** `VBSCRIPT` (our Start-menu shortcut runs a `.vbs`), `Microsoft.Windows.Notepad.System` (the harness runs `notepad.exe`; the Notepad *app* goes),
  `Language.Basic`, the DirectX database, the Ethernet drivers (networking before the PV drivers are in), and the inbox `Microsoft.Edge.WebView`
  (a CBS package, which OS components fall back to once Evergreen WebView2 is gone).
- **Optional features removed with their payload:** Recall, Work Folders, XPS services, Defender default definitions, PowerShell 2.0 where present.
- **Apps: everything goes except an allowlist.** That way an app added by a later build is removed too. The allowlist: Store, StorePurchaseApp and App Installer (winget), which are how apps come back;
  the frameworks they depend on; `SecHealthUI` (versioned `1000.<build>` and serviced by the cumulative update); and ApplicationCompatibilityEnhancements.
- OneDrive: `OneDriveSetup.exe` is a component hard-linked from WinSxS, so it stays (deleting it would free nothing). It just never runs at logon.

## Adding things back (b)

From an elevated prompt in the guest:

```
C:\Windows\tiny11sc\tiny11sc.cmd -List                       removed items and their state now
C:\Windows\tiny11sc\tiny11sc.cmd -Name Language.OCR*         capability/feature/app/task by wildcard
C:\Windows\tiny11sc\tiny11sc.cmd -Name * -Source D:\ -LimitAccess    from a local FoD/feature source only
C:\Windows\tiny11sc\tiny11sc.cmd -Component Defender         also: Edge, WebView2, OneDrive, Telemetry
C:\Windows\tiny11sc\tiny11sc.cmd -StoreId 9WZDNCRFHVN5       any Store app
C:\Windows\tiny11sc\tiny11sc.cmd -Winget Mozilla.Firefox     any winget package (registers App Installer for the user if `winget` is not there yet)
C:\Windows\tiny11sc\tiny11sc.cmd -Cleanup                    drop superseded payload before sealing
```

Capabilities and features come from Windows Update unless you pass `-Source`. Apps come from the Store through winget, and Edge and
WebView2 from winget. **On the template itself, with no netvm, winget works**: QWT's relay carries it to the updates proxy
(ADR-updater §18 point 7 - winget identified by binary and path, any host). Run it as the signed-in user; as SYSTEM, App Installer
is refused. Before QWT 4.3.50.1820 the bare `winget` command was not recognized at all on a qube whose profile QWT relocated (its
app execution aliases were copied as directories); that QWT repairs them on install and upgrade. Measured 2026-12-15 on a
serviceable-core TemplateVM, through tiny11sc's full-path fallback: `-Winget Mozilla.Firefox` found, downloaded,
verified and installed Firefox 162.0. On an AppVM or StandaloneVM, winget goes direct through the qube's netvm.

**Defender** is restored on a best-effort basis. The original service start values are recorded **from the image at build time**
(`C:\Windows\tiny11sc\services.orig`) and written back. If Windows refuses an elevated administrator, the write runs once as TrustedInstaller
through a one-shot scheduled task. The restore also turns its tasks, definitions, SmartScreen and the tray icon back on. **Smart App
Control cannot come back.** Windows re-enables it only through a reinstall, and the tool says so.

## Status: what has and hasn't been run

- **Built and statically verified** in a Linux container (wimlib 1.14.4, hivex 1.3.23, xorriso 1.5.6) on 2026-11-21, from the official
  `Win11_26300_English_x64.iso` (26300.9457, sha256 `bd4307df…6ea650`). The build took 3 min 19 s and produced
  `Tiny11SC_26300.9457_English_x64.iso`, 6978 MiB against the source's 8628 MiB. Checks that passed:
  - the hives read back and the WU services match the source hive;
  - Edge, EdgeCore, EdgeWebView, EdgeUpdate and Winre.wim are absent (2026-12-12: Winre.wim is now kept - the first install showed
    the 24H2 Setup needs it, see the table above), and the tiny11sc files, wuaueng/wuapi, DISM, expand,
    powershell and csc are present;
  - the WinSxS (116,211) and servicing (7,365) entry lists are identical to the source;
  - one image named `Windows 11 Pro` as `install.swm` + `install2.swm`;
  - BIOS and UEFI El Torito entries, and LabConfig in boot.wim index 2.

  The image's total bytes went from 26.8 GB to 22.7 GB offline. The rest goes at install time, and that hasn't been measured yet.
- Known untested point: the three hives and the added files are written back by `wimlib-imagex update` from Linux, so they carry
  no security descriptor of their own and inherit their folder's ACL when Setup applies the image.
- **First installs on the rig, 2026-12-12/13**, through `qwt-ng create` (the catalog route: 26100.4349 ESD, built in tree mode, QWT-NG
  4.3.50 build 1736, `/auto`). Both PowerShell scripts parse (pwsh 7.6.6) and every guest script is pure ASCII.
  - The first install failed in WinPE: Setup extracts `Winre.wim` from the install image for its SafeOS (setuperr.log: `Cannot extract
    file \Windows\System32\Recovery\winre.wim`, `0x80070003`). The builder now keeps it; `strip.ps1` deletes it at install.
  - `win11r-sc4`: Setup and QWT stage 1 completed (its strip result was never read); the guest froze about two minutes into the stage-2
    boot: frames static, vCPU0 neither running nor blocked, vCPU1 halted, stub domain idle, last device-model event an RTC_CHANGE - the
    shape of the recorded install-time stall (`findings/wedge.md`). Whether the flavor or qwt-ng's own polling plays a part is open.
  - `win11r-sc5`: complete, QWT ok in 18 min. Measured in the guest: strip ran 23:51:03-23:55:09, before QWT's first stage began
    (23:55:40); 88 items removed; `Winre.wim` deleted (562 MB) and absent from both paths; `WinDefend` stopped; C: 11.4 GB used after
    QWT; strip freed 1.93 GB. `StripResult=partial`, from one error: `Microsoft.Windows.Sense.Client` is permanent on 26100
    (`0x800f0825`) - strip.ps1 now logs that code as left installed. DISM's component cleanup refused with "pending operations"
    (`0x800F0806`): the removals before it need a restart, so no WinSxS payload is dropped at install. Unfixed.
  - Patterns that matched nothing on 26100: `App.Support.QuickAssist~*`, `Microsoft.Windows.MSPaint~*`, `Microsoft.Windows.WordPad~*`,
    `Print.Fax.Scan~*`, `XPS.Viewer~*` (the lists were written from the 26300 inventory).
  - `win11r-sc6` (sc, from an empty cache, the tree as shipped): complete, QWT ok in 17 min; strip `ok`, 88 removed, 0 errors
    (`Microsoft.Windows.Sense.Client` is permanent on 26100 and is now left installed, not counted as an error); no Edge and no
    EdgeUpdate (read as files in the guest); autologon armed from the parameter, no prompt; C: 11.4 GB used.
  - `win11r-core1` (`--windows-flavor core`): complete, QWT ok in 36 min, marked `skip-update`, QWT's update agent skipped
    (`/noupdates`); UsoSvc and WaaSMedicSvc absent; `Winre.wim` gone; `WinDefend` stopped; C: 10.4 GB used. Its first boot sat
    about 25 min at "This might take a few minutes" (measured once): removing `Microsoft.Windows.PowerShell.ISE` took 16.5 min, right
    after the failed `Wallpapers.Extended` removal (on `sc5` the same removal took 4 s). Core's strip reports `partial` on every install: `Microsoft.Wallpapers.Extended` fails with "The component store has
    been corrupted" - the cut store, by design. Five power-offs where sc takes three: the extra two are Windows servicing restarts
    finishing the removals (System event 1074 from TrustedInstaller; no unexpected-shutdown record). `wuauserv` ended at demand start
    although the hive set it disabled - the capability removals flip it (event 7040, mid-strip); strip.ps1 now sets it back at its end.
  - `win11r-core2` (core, the tree as shipped): complete, QWT ok in 36 min; `wuauserv` ends DISABLED (read with `sc qc` after the
    servicing restarts; the mid-strip flip is logged again, nothing after strip's write); no Edge and no EdgeUpdate (read as files);
    the `PowerShell.ISE` removal took 18 min again, so core's long first boot repeats; strip `partial` from `Wallpapers.Extended` only.
  - Still not run: an updater pass on sc, an add-back (`tiny11sc.cmd`). The pass needs a `--class TemplateVM` sc qube: on `win11r-sc6`, a
    StandaloneVM with no netvm, the updater recorded `skipped-standalone` and did nothing - the updater's design (a standalone updates itself). The acceptance below has to run
    before this becomes a golden. Until then
  `mgmt/goldens/` gets no record for it and `docs/PROCEDURE-recreate-goldens.md` doesn't list it: a listed golden that doesn't exist sends the
  recreate procedure at an intact pool (CLAUDE.md, Rig).

### Rig acceptance (owed)

1. Install like `tiny11-base` (`ROOT_GIB=30`, `PRIMER=1`, image name `Windows 11 Pro`). Screenshots every 15 minutes as usual.
   `strip.ps1` adds minutes to Setup.
2. Check `HKLM\SOFTWARE\tiny11sc` `StripResult=ok`, then read `C:\Windows\tiny11sc\strip.log`. Every capability pattern that matched nothing
   is listed there. Confirm Defender isn't running (`sc query WinDefend`) and that `C:\Program Files (x86)\Microsoft\Edge*` is absent.
3. **(a)** Install QWT, then run a dom0 `qubes-vm-update` pass. Pass when the cumulative installs and the count it reports comes back at
   zero after the restart. Watch the Defender platform offers (KB4052623, KB5007651): they are excluded from dom0's count by
   classification, but with Defender off they may still be attempted each pass.
4. **(b)** In a clone with a netvm: `tiny11sc -Name Language.OCR*`, `tiny11sc -Name *Calculator*`, `tiny11sc -Component Defender`, then
   restart and confirm each item is back (`-List`, `Get-MpComputerStatus`).

## The record behind the lists

`inventory/26300.9457/` is what the removal lists and the claims above were read from, taken from the stock ISO's
Pro image (index 6) on 2026-11-21:

- `windowsapps.txt`: every folder under `Program Files\WindowsApps`. The app allowlist in `strip.ps1` was written against it.
- `cbs-packages.txt`: every CBS package name under `Windows\servicing\Packages`. The capability patterns came from it, and so did
  the finding that Defender's engine has no removable package on a client SKU (only its default definitions do).
- `services.orig`: the start values the build recorded and shipped inside the image, which `restore.ps1` writes back.
- `vendor-delta.txt`, `build-2.log`: the build that produced the 6978 MiB ISO. It ran the tree at 53a218a plus the files committed in
  3ab923d, before that commit's final log-line cleanup.
- `build-1-lzms-over-4gib.log`: the first attempt, where solid LZMS gave 4.68 GB. That number is why the image is LZX and split.
- `source-iso.sha256`: the Microsoft ISO it was built from.

`tools/wimdu.py` (payload bytes per path, and how much is shared with the others) and `tools/regdump.py` (a whole hive
flattened to greppable lines) produced the Edge hard-link and Edge-registration findings. The ISO, the split WIMs and
the hives are not in the repo: they are Microsoft media, they exceed GitHub's 100 MB file limit, and the repo is public.
