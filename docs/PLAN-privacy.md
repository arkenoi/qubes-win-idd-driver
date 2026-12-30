# Privacy: status and improvement plan

Status as of 2026-12-16 (release v4.3.50). Scope: what a Windows 10/11 **Pro** guest sends to Microsoft
in the background, and what the installer and dom0 can switch off. Running a guest with a managed or
Microsoft account is a separate configuration with its own plan (`docs/PLAN-managed-accounts-and-activation.md`);
the two are mutually exclusive (owner 2026-12-08), and nothing below applies to it.

How sure each statement is:
- **M**: measured by us on a guest.
- **D**: documented on Microsoft Learn, but not measured by us.
- **I**: inferred.

Most of this page is D. The first item of the plan turns it into M. Updated 2026-12-22 (main after v4.3.52,
unreleased 4.3.53): the shared identifiers and two guest-side idle hours are M (section 4), steps 2 and 3 are
written and read back on Windows 11 and Windows 10, step 5 is in the README. Updated 2026-12-23: AppVMs get their own
identifiers and the uploaders are cut off (owner 2026-12-22: "implement best effort on randomizing/de-coupling AppVMs
and disable all telemetry that could be used for fingerprinting without losing main functionality, ability to log in if
necessary and manage licenses"); section 2a.

## 1. The finding that shapes everything

On Pro, no policy turns Windows diagnostic data off. `AllowTelemetry=0` applies only to Enterprise,
Education and Server; on Pro Windows treats it as 1, Required (D, Policy CSP System/AllowTelemetry).
Several popular "privacy" policies are likewise marked as not applying to Pro in Microsoft's own edition
tables. On Pro, data is stopped by three means only:
- stopping the uploader itself (a service, a process),
- cutting its route (firewall, no netvm),
- the per-product switches that do apply to Pro.

The installer uses all three.

Tracking is also not one channel. DiagTrack carries Windows diagnostic data. Windows Error Reporting,
Defender, Edge, Office, the compatibility inventory and Delivery Optimization each have their own
uploader and their own switch (D).

## 2. What ships today (v4.3.50)

Applied on every install and upgrade. Under "re-applied", "at boot" means the `QubesQuietDesktopGuard`
task re-applies the setting one minute after every boot, so a feature update that rewrites policy is
undone at the next start. None of it depends on `/noapptweaks` (fixed in adc882df).

| Default | Mechanism | Re-applied | Opt out | Evidence |
|---|---|---|---|---|
| DiagTrack (Connected User Experiences) off | service Disabled + stopped | at boot | `/telemetry` | M (service state read back) |
| Start and Search off the network | outbound firewall block on `StartMenuExperienceHost`, `SearchHost`, `SearchApp`, plus a rule on the Search package | install only | `/startmenuweb` | M: with only the search policies, Start still showed Bing results and an IP-located weather card; the rules ended it |
| Bing suggestions in Start off | `DisableSearchBoxSuggestions`, per user | at boot | `/startmenuweb` | M |
| Start "Recommended" section off | `HideRecommendedSection` (Pro, Win11 22H2+) | at boot | - | D |
| Online speech, touch keyboard, handwriting, dictation off | `AllowInputPersonalization=0`, TextInput policies, speech/handwriting capabilities removed | install only | `/inputpanel` | M |
| Windows Error Reporting sends no dumps or files | `DontSendAdditionalData=1` (Pro) | at boot | - | D |
| Office sends no client diagnostics | `SendTelemetry=3`, per user (covers LTSC 2024 Volume, which the dom0 flow installs) | at boot | - | D |
| Edge diagnostic data policy set to Off | `Edge\DiagnosticData=0` (Edge 122+; Learn names Windows 10, not Windows 11) | at boot | - | D; whether an unmanaged guest honours it is unread |
| Compatibility inventory off | `AppCompat\DisableInventory=1`; on 24H2+ also `DisableInstallTracing`, `DisableApplicationFootprint` | at boot | - | D |
| Defender cloud and sample submission off | `SpynetReporting=0`, `SubmitSamplesConsent=2` | install only | only under `/nodefender` | D |
| Malicious Software Removal Tool follows Defender | the updater drops KB890830 when Defender is not kept | each update pass | - | our code; not measured in a real pass here |
| Advertising ID, Widgets/News, Cortana, search location and highlights, OneDrive client, feedback prompts, Store auto-download, Recall, Game DVR | machine and user policies | at boot | - | D |
| Start menu entry and process removed | - | - | opt in with `/disablestartmenu` | M |

`install.cmd /defaultprivacy` forgets every recorded opt-in. Opt-ins hold across upgrades that do not
repeat them.

**What a template sends:** only through the update relay, which serves update services alone and refuses
every other process. The relay is what closes that path in a template; the firewall block is not.
Exposure is therefore an AppVM or StandaloneVM with a netvm.

## 2a. Decoupled AppVMs and cut-off uploaders (2026-12-23, unreleased)

**Own identifiers** (`guest/appvm-identity.ps1`, SYSTEM task `QubesAppVmIdentity` at every boot, no delay). In an
AppVM or a disposable it replaces `MachineGuid`, the SQM machine ID (diagnostic data's "Device ID"), the hardware
profile GUID and the Edge updater's ID with values derived one-way from the qube's UUID, and deletes `SusClientId` so
Windows Update makes its own. A qube keeps its values over reboots. Templates, standalones and machines managed by a domain,
Entra or MDM are left alone, and so are the AppVMs of a template with Microsoft 365 or another retail Click-to-Run Office
(2026-12-30, below). `KeepTemplateIdentity`=1 (DWORD, `HKLM\SOFTWARE\Invisible Things Lab\Qubes Tools`, set in
the template) switches it off, for software licensed in the template by machine ID.

Measured on a Windows 11 25H2 template and two AppVMs with a netvm (M):
- A named disposable of an AppVM had its own values, different from that AppVM's and the template's.
- Every replaced ID differs between the two AppVMs and from the template; the derived ones were equal over a reboot.
  The template's were untouched. The task ran from 11 s to about 13-16 s after boot, before the desktop.
- The same with the packaged build (CI package of 0bafebb7, installed by the short cycle over the Windows 11 and Windows 10
  goldens, 12/12 checks each, exit 4 only for the known unjudged log sweep): two boots of one AppVM kept all four values, the
  other AppVM and the template had others. On Windows 10 one AppVM of one boot was read: all four differ from the template's,
  39 of 39 Store licences granted; there the desktop started at 14 s and the task ended at 20 s, so a program started with
  the desktop can still read an old value.
- Crypto keys (CAPI and CNG; SYSTEM's, the machine's, the user's) made before the change open after it. Without the script's
  hard links they fail with 0x80090016, as key files are named after `MachineGuid`.
- Windows' licence state did not change. Store licences: 47 of 47 granted per boot with and without it, all 43 Store apps
  report Ok.
- Updates and installs still work with the whole set applied (Windows 11 German): two update passes on a template, driven the
  way dom0 does it, both passed; in an AppVM a winget package and a new Store app installed with exit code 0 (the test
  image had the Store install service disabled before our package; it was set back to Manual for this).
- **Office** (M, 2026-12-30, Windows 11, Office LTSC 2024 installed offline without a key; one template and one AppVM, both with
  no netvm; package of 1c5fb68f). The same AppVM was booted with the identifiers changed (three boots) and kept (two boots).
  - The installation ID was the same in all five boots, Office's and Windows', also after a restart of the licensing service.
    It carries the hardware part that a volume (MAK) activation is bound to. It does react to the machine: the template, which
    has another qube UUID, shows another one.
  - Office's licence row was the same too: status 2 (grace), reason 0x4004F00C, 3 rearms left, the template's countdown going
    on. Word started in every boot.
  - The owner checked by hand, before this task existed, that an Office LTSC activated in a template is activated in its AppVMs.
    That is the larger change (another installation ID); this task adds none to it (I).
  - **So AppVMs with volume Office get their own identifiers, and those with Microsoft 365 or retail Office do not:** that
    licence is issued to a signed-in account on a device, which cannot be tried here without an account. The task reads the
    installed products from the template's `C:` (`ClickToRun\Configuration`, `ProductReleaseIds`; volume products end in
    `Volume`), so the answer does not change after a sign-in. Measured with the product name written into the registry, not
    with a Microsoft 365 installation.
- **Activated Office** (M, 2026-12-30, Windows 11, Office LTSC 2024 with a MAK activation; one template and one AppVM;
  package 4.3.53.1926, upgraded from 4.3.50, which has no identity task). No activation was requested.
  - Before the upgrade: the template and two AppVM boots. After it, with no netvm: the template and five AppVM boots.
    Office's licence row was the same in all of them: status 1 (licensed), reason 0, no grace countdown, 3 rearms left. The
    AppVM's installation ID was the same before and after, while the task changed four identifiers at every boot.
  - Then one AppVM boot with a netvm attached for about three minutes, the update services off, Word open with connections
    on port 443, the licensing service restarted: still licensed, also after the netvm was removed and at the next boot.
  - The installation IDs of Office and Windows also depend on the network adapter: with it attached they had other values,
    without it the values from before. The task's identifiers were the same throughout that boot. The licence held.
  - This does not show what a later online check by Microsoft would do.
- Not measured: an activated Windows (that image had none), a signed-in Microsoft account, an Office installed from an MSI,
  and other software activated in the template.

**Left shared, and why:** product ID and activation record (the licence), machine SID (the profile is bound to it),
Defender's ID (tamper protection), computer name. The name was changed live in an experiment: new processes work,
programs already running no longer resolve `name\user`, and the automatic logon follows within seconds, so it is not shipped.
**The sign-in service's device ID links the AppVMs at Microsoft** (M, 2026-12-23, the service's own LiveId log in an AppVM
and in a disposable): with a network the service first signs in to `login.live.com` with the template's device credentials,
then registers a new device in a request that carries an `OldMembername` field (its value is masked in the log). Each boot
gets a new device ID, but the sign-in before it is the template's. No fix was found that keeps licensing:
- Deleting the credentials in the AppVM races with the desktop: stopping the service took 44 s in one boot and made 32 Store
  licence operations fail; in another, 47 failed with a logon error.
- Deleting them in the template does not last: Windows makes new ones at the template's next boot. An AppVM started from those
  had all 47 Store licence requests fail in both boots read (first a logon error, then network unreachable, whose cause was
  not looked into), and its registration still carried `OldMembername` in the first.
- What does stop it is keeping the qube from `login.live.com` (no netvm, or `qvm-firewall`), at the cost of Microsoft
  sign-in and Store licences there.

**Uploaders cut off** (`/telemetry` gives back the firewall blocks, OneSettings and the Windows tasks; the rest stays off):

| What | How | Measured |
|---|---|---|
| Compatibility inventory, device census, feedback client, error-report upload | outbound firewall block on `CompatTelRunner`, `DeviceCensus`, `dmclient`, `wermgr`, `WerFault`, `WerFaultSecure` | `CompatTelRunner` and `wermgr` (`watson.events.data.microsoft.com`) refused; a deliberate crash still wrote its local records, which the death reporter reads |
| Spotlight and suggestion content | firewall block on the ContentDeliveryManager package | its allowed connection to `fd.api.iris.microsoft.com` is gone |
| OneSettings | `DisableOneSettingsDownloads=1` (Windows 11), and its `RefreshCache` task disabled | the policy alone did not stop the task; with it disabled `taskhostw`'s connections went from 80 (longer window) to 0. Services still fetch: 11 in 8 min |
| Customer Experience, usage insights and feedback tasks | disabled, `CEIPEnable=0` | read back |
| OneDrive reporting and updater tasks (they follow the OneDrive policy) | disabled | `ecs.office.com` and `self.events.data.microsoft.com` gone; the sender of the latter was OneDrive's `Microsoft.SharePoint.exe` |
| Delivery Optimization | `DODownloadMode=99`: plain downloads, no peers, no cloud registration | updates and Store still download |
| Malicious Software Removal Tool report, Edge personalisation reporting | policy | D |

**Still allowed on purpose:** sign-in (`login.live.com`), Store licensing, Windows Update, push, Defender, SmartScreen, time.

## 3. Where our own code is still wrong

1. **Seven values are written that have no effect on Pro, by Microsoft's documentation.**
   - `ConnectedSearchUseWeb`: documented and measured inert.
   - `DisableWindowsConsumerFeatures`, `DisableSoftLanding`, `DisableWindowsSpotlightFeatures` and
     `DisableConsumerAccountStateContent`: documented as not applying to Pro.
   - `TurnOffWindowsCopilot`: a user-scope policy written to HKLM, deprecated, and it does not govern the
     current Copilot app.
   - `AllowTelemetry=0`: Pro treats it as 1, Required.

   The install log printed a bare "SET" for each, which implied an effect. Since 2026-12-22 (after v4.3.52,
   unreleased) each line says so: "(Microsoft: not on Pro)", "(inert: ...)" or "(Pro reads 0 as 1, Required)".
   The values themselves stay until someone decides to remove them.
2. **Only part of the result is checked.** Since 2026-12-22 quiet-desktop reads each value back after writing
   it and counts a mismatch as a failure. It has still never been checked in `edge://policy` or
   `Get-MpPreference`.

## 4. What still leaves a guest with the defaults

Ranked by what leaves.

1. **Defender cloud protection and sample submission, with Defender kept (the default).** "Safe samples"
   means executables and scripts, so in a development qube that includes the user's own unreleased
   binaries. We saw `MpDefenderCoreService` holding a :443 connection two minutes after boot with DiagTrack
   off (M). Tamper protection pins cloud protection on. Turning either off weakens protection (block at
   first sight is lost), so it is the owner's decision.
2. **Identifiers shared between AppVMs of one template** (before the identity task of section 2a). Every AppVM of one template boots the same `C:`,
   so its identifiers are the template's. The values on disk are equal (M, 2026-12-22); that services send them, and so link qubes of different purposes as one device, is I.
   Measured on one template (a clone of the German 25H2 golden upgraded to 4.3.52) and two AppVMs created from
   it, offline, read as SYSTEM about 100 s after boot; each AppVM boot proved by a marker the template wrote
   in its last boot:
   - **Equal in the template and both AppVMs:** `MachineGuid`, the SQM machine ID, `SusClientId`, `ProductId`,
     `InstallDate`, the computer name, the machine SID, Defender's `ComputerID`, and the SID of the autologon user.
   - **Different per qube:** only the SMBIOS UUID, which dom0 supplies.
   - **Absent:** the MAC addresses (the AppVMs had no netvm) and the advertising ID (quiet-desktop sets `DisabledByGroupPolicy`; that it is the cause was not read).
   - **After one networked hour in one AppVM (re-read in the same boot):** `SusClientId` had a new value;
     Windows Update ran in that hour. Every other ID above was unchanged, Defender's `ComputerID` included,
     although `MsMpEng` connected. The MAC was present once the qube had a netvm. Because `C:` reverts, the
     next boot starts from the template's `SusClientId` again (I). The second AppVM, after its own networked
     hour, had a third value, different from the template's and the first AppVM's. So after Windows Update ran,
     each of the two AppVMs (one networked boot each) held its own `SusClientId`, while the other IDs stayed
     the template's.
   - Not shown: anything per-user beyond the advertising ID.
   - If anyone signs in to a Microsoft account in one AppVM, that person's name lands on the ID all the
     siblings present.
   - Whatever the template's own profile holds is copied into every new AppVM.
3. **Delivery Optimization.** It groups devices behind one public IP. It also registers a GUID, the
   private address and subnet, and "whether the device is a VM" (D). Off since 2026-12-23 (section 2a).
4. **Smaller beacons that carry no identifier:**
   - the connectivity probe (`msftconnecttest.com`),
   - Windows time sync,
   - OneSettings configuration downloads,
   - SmartScreen reputation lookups.
5. **Windows Error Reporting's first-level report.** The dumps no longer leave; the report itself still
   does. Switching it off entirely collides with `docs/ADR-supervision.md`: the death reporter reads the
   local WER record.
6. **The Copilot app (24H2/25H2).** On Pro, no policy route exists.

**One idle hour, measured guest-side (2026-12-22).** An AppVM of the 4.3.52 template above (Windows 11 25H2 Pro,
German, unactivated, no account), netvm `fw-net`, logged on and idle; the window opened 2.5 min after the guest
first answered and ran 60 min. This is NOT step 1's proxy-qube count: the instrument is the guest's DNS client
log (event 3006), Windows Firewall's allowed-connection log, and a 30 s sample of TCP connections with their
owning process. Its limits: a name on a connection is the last name that resolved to that address, so shared CDN
addresses can be mislabelled; processes are taken from the TCP samples only (a DNS event's pid is looked up an
hour later); counts are events, not distinct contacts; boot-time traffic is outside the window. A deliberate
lookup and connection at the start (the control) appeared in both logs. What it shows against the list above:
- **OneSettings** (`settings-win.data.microsoft.com`) was the most-contacted name of the hour (90 firewall
  entries), from `taskhostw` and the update orchestrator: not a small beacon.
- **The compatibility runner** (`CompatTelRunner`) ran and fetched from `adl.windows.com` with
  `DisableInventory` set.
- **`self.events.data.microsoft.com`** (a diagnostic-data host, I) was contacted twice with DiagTrack disabled
  and stopped; the sending process is not named, so this does not show the DiagTrack switch failing.
- **Delivery Optimization** contacted its geo and registration hosts and carried the most sampled connections,
  to Office, Teams and OneDrive CDN names; the OneDrive updater ran (`ecs.office.com`, `oneclient.sfx.ms`)
  although the OneDrive client policies are set.
- **Not in the list above:** the push notification service (one standing connection all hour), the
  Microsoft-account service (`login.live.com`) with no account signed in, Store and Xbox services, content
  hosts (`arc.msn.com`, `fd.api.iris.microsoft.com`; Spotlight's by recall, I), and Defender's cloud host (`wdcp`).
- **The computer name** was sent over mDNS (UDP 5353). The netvm drops inter-VM traffic, so it reaches only the
  netvm. The guest's 244 lookups of its own name per hour are the sampler's (two per 30 s sample, both hours).
- **Activation (step 6):** of the hosts the activation research lists, the digital-licence path was reached:
  `licensing.mp.microsoft.com` (the LicenseManager service, twice) and `login.live.com` (wlidsvc, its device
  ticket). Key activation and validation (`*.sls.microsoft.com`) were not.
- Screenshots: every per-window capture of both hours was empty (only one capture's exit code was kept: 1); `w_screen` after the
  second hour said NOWINDOW, an idle AppVM with no window open. Liveness is the guest's qrexec answers.

**A second idle hour with the step 3 switches (2026-12-22),** same instrument and offsets, on the template's
other AppVM after the edited quiet-desktop ran in the template; in this AppVM its boot guard reported changed=3
failed=0 (which three values was not read). It resolved no name the first hour had not, and its sampled
connections added only two unnamed Delivery Optimization addresses on port 80. The hosts named above recur: OneSettings
(92 firewall entries), `CompatTelRunner` to `adl.windows.com`, `self.events.data.microsoft.com` twice, the
Microsoft-account service. Fourteen names of the first hour did not recur (Delivery Optimization's geo hosts,
the connectivity probe, Office, Teams and Outlook names). One hour each cannot attribute that to the switches:
none of them governs those services.

## 5. Cannot be done from here

- **Diagnostic data "off" on Pro or Home.** Microsoft supports it on no edition we ship.
- **Hiding that the guest is a Xen HVM.** The SMBIOS strings and MAC come from dom0.
- **A per-AppVM computer name, SID or activation state.** Each needs a restart, and the restart reverts `C:`. (The name
  can be changed live, at a cost that rules it out: section 2a.)
- **Reading or filtering diagnostic data in transit.** It is TLS with certificate pinning.
- **A firewall rule that follows a Microsoft service by name.** Names resolve once, when the rule loads.
- **A hosts-file block while Defender runs.** Defender flags and resets the file (press reports only,
  not documented by Microsoft or measured by us).
- **Enforcing anything from dom0 on the user's behalf.** netvm and `qvm-firewall` are the user's settings.

## 6. Improvement plan

Ordered. Every item says who decides; "owner" means it has a user-visible cost or touches an ADR.

**Step 1: measure (no decision needed, first).** Each step below is graded against these measurements:
- An idle AppVM with the defaults, its egress counted by destination name for one hour at a proxy qube.
  Then the same with the step 3 set applied. This is the measured counterpart of Microsoft's Pro endpoint
  table, and it settles four open questions. A guest-side hour each way was measured on 2026-12-22
  (section 4: the inventory runner is not quiet with DiagTrack off); the proxy-qube count stays this step's
  instrument, since the guest-side one sees only names the guest itself resolved:
  - Do the inventory and Edge's diagnostics already go quiet with DiagTrack off?
  - What does Defender's cloud path send?
  - What do Delivery Optimization and the connectivity probe send at rest?
- Read-backs on a guest:
  - `edge://policy` shows `DiagnosticData` as applied.
  - `Get-MpPreference` on the `/nodefender` path shows `MAPSReporting` 0 and `SubmitSamplesConsent` 2.
  - DiagTrack is still disabled after a feature update.
- The identifier probe: read the IDs listed in section 4 item 2 in a template and two of its AppVMs. Done
  2026-12-22 offline; the result is in section 4 item 2.

**Step 2: make the shipped code true (owner: removing values).** Remove or relabel the seven inert
values in section 3 item 1, so the install log stops claiming effects that do not happen. Have
quiet-desktop read each value back after writing it. Relabel and read-back done 2026-12-22 (unreleased), tested
in place on Windows 11 25H2 with 4.3.52: changed=11 failed=0 on the first run, a deliberately deleted sound value
rewritten and read back, changed=0 failed=0 at the next two boots. Packaged (CI build 4.3.53.1904) and installed
by the short cycle over the German Windows 11 golden and over the Windows 10 golden (both 12/12 checks; exit 4 only
for IDDLOGHASNOBIRTH): the installer's result says changed=24 failed=0 and changed=19 failed=0; a second run
changed=0 failed=0 on both; the step 3 machine values read back on both, and Windows 10 printed "not written on
build 19045" with both Limit values absent. Removing the values is still the owner's.

**Step 3: the remaining no-cost, Pro-documented switches (no owner decision).** These are one line each
in `guest/quiet-desktop.ps1`, so they are re-applied at every boot. Written since 2026-12-22 (unreleased);
read back on Windows 11 25H2, effect D. Learn (Policy CSP TextInput, Experience, Privacy, System) corrected
two entries below: the TextInput value lives under `HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\TextInput`,
and the two Limit values apply to Windows 11 21H2 and later only, so Windows 10 does not get them:

None of the four stops much on today's defaults. They are cheap insurance, and they matter most if DiagTrack is
ever turned back on (`/telemetry`).

| Switch | Effect |
|---|---|
| `TextInput\AllowLinguisticDataCollection=0` | typing and inking samples; already off by default since 1809, so this only makes it hold |
| `CloudContent\DisableTailoredExperiencesWithDiagnosticData=1` (per user) | stops diagnostic data already collected being used for tips and ads; stops nothing from leaving |
| `DataCollection\LimitDiagnosticLogCollection=1`, `LimitDumpCollection=1` | diagnostic logs and full dumps; these are sent only at the Optional level, so they matter with `/telemetry` only |
| `System\EnableActivityFeed`, `PublishUserActivities`, `UploadUserActivities` = 0 | activity history; the feature is discontinued in new versions and uploads only with an account, so the gain is low and Windows 10 mainly |

The MRT infection report switch (`DontReportInfectionInformation`) is written since 2026-12-23 (section 2a).

**Step 4: owner decisions.** Each item is a tradeoff the user would notice. Per-AppVM identifiers, Delivery Optimization mode
99 and the OneSettings policy were in this table; done 2026-12-23 on the owner's order (section 2a).

| Item | Gains | Costs |
|---|---|---|
| Microsoft sign-in service (`wlidsvc`) off in the template | AppVMs stop presenting the template's device at `login.live.com` (section 2a) | no Microsoft account sign-in and no Store licences in any AppVM of it (I) |
| Defender cloud and samples off with Defender kept | no file samples or detection metadata leave | weaker detection; tamper protection must be off first, by hand |
| `NoActiveProbe=1` | no "Windows came up at this address" beacon | Outlook and Windows Update can believe they are offline |
| SmartScreen off | no URL or file reputation lookups | no download warnings |
| WER `Disabled=1` | no crash reports at all | collides with ADR-supervision's death reporter |
| Windows time client off | no NTP to Microsoft | needs the dom0 clock path to cover drift (`docs/ADR-clock.md`) |
| Copilot app removed or firewalled like Search | no Copilot traffic | user loses Copilot |
| Edge sign-in, sync, address-bar suggestions off | typed text stops going to Bing | user loses sync and suggestions |
| Office connected experiences off | no online templates, translation, Copilot traffic | those features go |

**Step 5: user guidance (no code; README).** The strongest controls are the user's own Qubes settings.
Say so in the README:
- **The route.** Give a qube no netvm, or a `qvm-firewall` allowlist with default drop. On Pro this is
  the only complete control.
- **The template's profile.** Never sign in, open Edge or open the Store in it. AppVMs inherit everything
  in it.
- **Accounts.** No Microsoft account in any AppVM of a shared template.
- **Separate templates.** One separately installed template per identity domain. A `qvm-clone` copies
  every ID; a separate install does not.

**Step 6: activation.** Keep the relay update-only. AppVM-side activation switches (`NoGenTicket`,
`AllowWindowsEntitlementReactivation=0`) wait for the measurement of whether an AppVM contacts the
activation hosts on its own. The guest-side hours (section 4) show an unactivated AppVM with no account reaching
the digital-licence hosts by itself (`licensing.mp.microsoft.com`, `login.live.com`) and not the key-activation
hosts; whether those switches would stop it, and at what cost to activation, is not measured.
