# PLAN - Windows guests with managed accounts, and product activation in templates

Status: PLAN, not a decision. Nothing here is built or measured unless a row says so. Every ADR change below is
PROPOSED and needs the owner's confirmation before it is written into an ADR. Platform: Qubes R4.3 (read from the
dev qube's own core-agent package; dom0's version was not read). Delete this file when its work has shipped.

Classes used on every row:
- **WORKS**: works with the product as built.
- **WORKS-WITH-OUR-CHANGE**: works once we change our own code.
- **PLATFORM-BLOCKED**: the mechanism itself fails in Windows, Entra or Qubes, shown by a documented or observed
  failure. A vendor's support statement never sets a class (owner, 2026-12-08); it is context in the evidence.
- **OWNER-DECISION**: needs a decision only the owner can make.
- **NEEDS-MEASUREMENT**: unknown until measured; each such row names its probe.
- **BLOCKED BY OUR RULE**: ruled out by an owner rule of ours (cited), not by the platform. Changing it is an
  owner decision.

Every "would not work" row is labelled by evidence:
- **documented**: Microsoft, Qubes or repo text, quoted.
- **inferred**: reasoning only.
- **measured**: only where a run record exists. Almost nothing here is measured.

## 1. The one fact that organises everything

In an AppVM, `C:` is the template's root volume and reverts at every shutdown. `Q:` (the private volume) persists,
and only the profiles live on it (`C:\Users` -> `Q:\Users`, ADR-windows 13-14). So the question for every piece of
identity or licence state is: **is it on C: or on Q:, and does it renew on a timer?**

| State | Lives on | Renews on a timer | In an AppVM |
|---|---|---|---|
| Windows activation (SPP store `%windir%\system32\spp\store\2.0\tokens.dat`) | C: | KMS 7 d / 180 d; ADBA 7 d / 180 d; subscription ~30 d | the template's, at every boot |
| Machine account password (domain member) | C: (LSA) | 30 days by default | reverts to the template's |
| Cached logon verifier, autologon secret (`DefaultPassword` LSA secret), ProfileList | C: | - | the template's, at every boot |
| Device / MDM certificates, Hello key container, Entra device state | C: | MDM cert, PRT (hours) | reverts |
| User profile, Microsoft 365 token folder, per-user work-account caches | Q: | M365 token 30 d | persists |

Identity written once fits the model. Identity that renews on a timer does not, because the renewal is lost at
shutdown. That one property decides most rows below.

**Hardware identity a guest gets from Qubes R4.3** (core-admin `templates/libvirt/xen.xml` on release4.3, read
verbatim):
- **UUID:** the domain UUID is the qube's `uuid` (`write_once`, `clone=False`): new for every clone, stable for that
  qube's life.
- **SMBIOS:** no `<sysinfo>`, so no manufacturer, product or serial is set by Qubes. Measured 2026-12-08 (P2, two
  subjects): Xen fills it - vendor `Xen`, product `HVM domU`, version `4.19.6`, BIOS date 11/17/2026, and the
  system UUID and serial both equal the qube's `qvm-prefs uuid` (Windows shows the UUID's first three fields
  byte-swapped). Legacy BIOS, no TPM. The computer name is the golden's, shared by every clone.
- **Firmware:** SeaBIOS (`hvmloader`) unless the `uefi` feature is set.
- **TPM:** no TPM device.
- **MAC:** the same literal `00:16:3e:5e:6c:00` for every qube (measured with `qvm-prefs`).
- **Disks:** no disk serial from Qubes.

So the AppVMs of one template differ in UUID only, and they share one `C:`.

## 2. Managed accounts - the matrix

Readings, all rows of one matrix:
- **R1** - an Active Directory domain account;
- **R2** - Entra-joined with Intune;
- **R3** - hybrid join;
- **R4** - a work account added to a local account (Entra registered);
- **R5** - a consumer Microsoft account.

The lead is **R1**. That choice rests on the repo's own words, ADR-windows 10 Cost: "Managed, domain-joined and
Windows-Hello images cannot be armed this way". An independent ranking of the readings did not decide it.

### 2.1 What already works, read in source (not exercised with a non-local account)

- **WORKS:** once a session exists, every app call runs on that session's own token: no password, no name match,
  no LogonUser (core-agent `qrexec-wrapper.c:461`). So everything after sign-in is the same for every account type.
- **WORKS:** the logged-off case is already handled. Seamless mode shows nothing and says so: "Guest waiting at the
  sign-in or lock screen" / "Seamless mode shows nothing. Arm autologon or use the windowed desktop."
  (`notifytexts.h:28,111`).
- **WORKS:** our own scheduled tasks run as SYSTEM; none is registered for a named user.

### 2.2 What breaks, and where

| # | Finding | Class | Evidence |
|---|---|---|---|
| A1 | dom0's `default_user` accepts only ASCII letters, digits and `_ - + , .`. `qubes.WaitForSession` returns only for an exact, case-sensitive match with the session's user name, which has no domain part. A Windows account name with an accented letter (non-ASCII sign-in names exist, KB 938447 as cited by the research note, not re-read), or with a space
(inferred: not on the forbidden list for logon names), can never be named: app menu entries start nothing in that
qube. What Entra and Microsoft-account sessions report as the user name is not documented (probe in rung 5). | OWNER-DECISION | documented (core-admin release4.3 `qubesvm.py:123-133`; `wait-for-logon.c` wcscmp; ADR-windows 16 decision 0) |
| A2 | The arming script cannot arm a domain account as the installer calls it. It takes the bare name and defaults the domain to the computer name (`set-autologon.ps1:136,152,172`), and the installer never passes `-Domain` (`Install-QwtImproved.ps1:2746`). The agent and the boot guard already read `DefaultDomainName`. | WORKS-WITH-OUR-CHANGE | documented (repo) |
| A3 | Entra autologon fails without a network at logon: "No settings are available to delay the automatic user logon for a Microsoft Entra ID user until the network connectivity is available. The computer will attempt the logon and fail". A domain member has the "Always wait for the network at computer startup and logon" policy; Entra has nothing like it. | PLATFORM-BLOCKED for an Entra account in a netvm-less qube | documented (Learn, turn-on-automatic-logon) |
| A4 | AutoAdminLogon "does not work if the Logon Banner value is defined", nor "When Exchange Active Sync (EAS) password restrictions are active". Accounts that sign in only by Hello, FIDO2 or smart card have no password `DefaultPassword` can hold. In seamless mode a stopped autologon is a dark qube. | PLATFORM-BLOCKED | documented (Learn) |
| A5 | No TPM; firmware SeaBIOS unless `uefi`. Intune compliance rules that require a TPM, Secure Boot or BitLocker mark the guest Not Compliant. A tenant that requires TPM-backed Hello refuses enrolment (0x80090035). | PLATFORM-BLOCKED for R2/R3 under such policies | documented (core-admin; Learn) |
| A6 | Windows Hello itself works without a TPM: "If the device doesn't have a TPM, the private key is encrypted and stored in software". Cloud-only Hello for Business needs no paid licence and no PKI. On-premises Hello for Business needs AD FS and AD CS on Windows Server, which a Samba DC cannot stand in for. | WORKS (software keys) / PLATFORM-BLOCKED (on-prem HfB on this rig) | documented (Learn) |
| A7 | An Entra join in a template is cloned into every AppVM, so all AppVMs present one device. Hybrid-joined devices "require network line of sight to your on-premises domain controllers periodically". | NEEDS-MEASUREMENT for a template shared by AppVMs (section 2.4, rung 5b; predicted to work as one device); per AppVM BLOCKED AS BUILT | Learn (the hybrid quote; Microsoft's VDI table lists Entra join on non-persistent machines as "No", context only); field reports in section 2.4 |
| A8 | Directory policy re-applies settings the product writes. The product sets `PromptOnSecureDesktop=0` at every agent start (ADR-uac 1.3). Microsoft's default is `1` and its security baseline expects `1` (Critical), so a domain/MDM policy and the agent overwrite each other. The same holds for update policy against the updater's `NoAutoUpdate`. | OWNER-DECISION (directory-side exemption, or an ADR change) | documented (Learn baseline; ADR-uac 1) |
| A9 | A domain account whose first sign-in happens in an AppVM leaves a profile folder on Q: whose ProfileList entry (on C:) is gone at shutdown. The ADR-windows 13-14 repair removes entries without folders, not the reverse, and its filter `S-1-5-21-*` (`ensure-autologon.ps1:379`) misses Entra SIDs `S-1-12-1-*`. | BREAKS for a local account, measured (P3, 2026-12-08, StandaloneVM, one boot): with the entry deleted and the folder kept, the next sign-in made a NEW empty profile `C:\Users\user.<COMPUTERNAME>` on Q: and ignored the old folder. The local account stands in for the mechanism; the domain case and repeated AppVM boots accumulating folders are INFERRED | measured (P3) |
| A10 | The machine account password renews every 30 days and reverts in an AppVM. The documented workaround is `DisablePasswordChange=1` ("virtual guests where you bring back older snapshots"). Microsoft's baseline marks disabling it Critical, and the policy page says it "shouldn't be enabled". | OWNER-DECISION | documented (Learn) |
| A11 | A directory password armed for autologon is stored in every AppVM of the template (the LSA secret is on C:), and so are the cached-logon verifier and a convenience PIN's password ("The user's domain password will be cached in the system vault"). One compromised AppVM holds the person's directory password. | OWNER-DECISION - isolation trade-off | inferred from documented storage |
| A12 | A changed directory password: the boot guard sets `AutoAdminLogon=1` at every boot (`ensure-autologon.ps1:97-103`), so every boot of every AppVM offers the stale password once - a lockout risk. The agent names armed-but-never-completes as the one state it has no positive signal for (`main.c:15649-15654`). The arming script has no case for Win32 1311 (no logon server). | NEEDS-MEASUREMENT (probe P4) / WORKS-WITH-OUR-CHANGE for the 1311 message | documented mechanism |
| A13 | Machines with duplicate SIDs: reported that since KB5065426 (2025), 24H2/25H2 refuse Kerberos/NTLM between them (event 6167). The AppVMs of one template share a machine SID. | NEEDS-MEASUREMENT (AppVM-to-AppVM authentication; the DC case is not stated) | Microsoft Q&A threads only, not a Learn article |
| A14 | A work account added in an AppVM (R4): the profile half persists on Q:, but the device certificate is "stored in the Personal (MY) certificate store of the current user and on the local machine", and Microsoft says the token folders must never leave the device. The machine half reverts. | NEEDS-MEASUREMENT (probe needs a tenant), expected to fail | documented reason |
| A15 | The product has been exercised with an administrator session with UAC off, and with an administrator with UAC on (the uac-on acceptance test). A STANDARD user, the managed-device norm, never has. | WORKS for autologon and the agent's start, measured (P1, 2026-12-08, German template subject): a Users-only account `mgauser` with `default_user mgauser` signed in by autologon, the agent logged no error or warning, and the WGC broker and notification host started in the user's session. `qubes.VMShell` still ran as SYSTEM. Not exercised: an app started from dom0's menu, a UAC prompt, and the name mapping (the account and `default_user` were changed together, so a mismatch was never tried) | measured (P1); `uac-on-probe.ps1:7-13` | documented (read in the harness source, `uac-on-probe.ps1:7-13`) |

**A11 and GitHub issue #6 (per-AppVM LSA secrets): does activation depend on them? Research and one proxy measurement 2026-12-22.**
Nothing below was run on an ACTIVATED qube; the one measurement is on an unactivated one.
- **What the LSA secrets are on a workgroup guest (3P, Synacktiv):**
  - `DPAPI_SYSTEM`, the machine and SYSTEM DPAPI key;
  - `NL$KM`, the cached-domain-logon key;
  - `$MACHINE.ACC`, on a domain member only;
  - `DefaultPassword`, the autologon password;
  - `_SC_<service>`, service account passwords.

  All of them are encrypted under the boot key in the SYSTEM hive. A local user's DPAPI master key is protected by
  that user's password, not by `DPAPI_SYSTEM` (3P, Synacktiv; INFERRED from its wording). The
  machine SID and the SAM are not LSA secrets, and #6 does not ask for them.
- **Volume Office (LTSC/MAK) and Windows:**
  - Licensing service: they share the Windows one. The Office row is read from `SoftwareLicensingProduct` (Ours,
    2026-12-10), and changes need a `sppsvc` restart (Learn, tools to manage volume activation of Office).
  - Store: `C:\Windows\System32\spp\store\2.0\{data,tokens}.dat` plus `HKLM\SYSTEM\WPA`, whose values are only
    "seemingly encrypted", by what is not said (3P, TSforge). The physical store, `data.dat`, is encrypted with an AES key wrapped by one RSA key pair (how `tokens.dat` is
    protected is not described), "the complete production key for all of SPP, from Windows Vista to
    Windows 11" (3P, TSforge blog). The decryptor needs only the store file and that embedded key: no registry
    value, SID, LSA secret or DPAPI input (3P, spp-stuff `tsdecrypt.py`, read).
  - Copying the WPA keys and the store files "from one installation to another" passed sppsvc's tamper check
    (3P, TSforge). Two installations have different LSA secrets and boot keys, so the check does not use them
    (INFERRED). For the WPA values this copy is the only evidence, and it shows no tamper complaint, not that
    activation held.
  - What binds a licence to the machine is the hardware ID written into the store (3P, TSforge README), and
    reactivation follows a significant hardware change (Learn, MAK page).
  - Sysprep resets "the product activation clock" as a step of its own, separate from making the SID (Learn
    archive, Russinovich).
  - **So nothing found ties this activation to the LSA secrets (INFERRED, unmeasured).**
- **Microsoft 365 (subscription):**
  - The licence, the token cache and the user's DPAPI keys live in the profile on Q: (section 3.1 rows 1-4),
    under the user's own DPAPI keys.
  - The one machine-side piece, the device identity with its SYSTEM-vault credentials, is protected by the machine
    DPAPI key, so by `DPAPI_SYSTEM` (INFERRED: the SYSTEM vault is machine-scope DPAPI; no page read says so). That piece is already lost at every AppVM boot: a new one is
    registered each boot (Ours, 2026-12-09, section 3.1).
  - So per-AppVM `DPAPI_SYSTEM` would remove nothing an AppVM keeps today (INFERRED).
- **Measured 2026-12-22 (Ours), on an UNACTIVATED subject, so a proxy for activation:**
  - Subject: an offline TemplateVM clone of `win11dn-qwt` (German 26200, retail generic key, Windows licence
    status 5, reason `0xC004F034`), removed after the run by `rig-cleanup.sh`.
  - Probe: run as SYSTEM over qrexec, reading names, lengths, 4-byte hash prefixes and numbers only. Its script
    stayed in the session scratchpad.
  - Boots, in order:
    1. baseline;
    2. a control reboot with no change;
    3. the treatment, then a read in the same boot;
    4. a reboot and a read.
  - **The secrets on a golden-made guest** are four:
    - `CachedDefaultPassword`, 0 bytes;
    - `DefaultPassword`, 22 bytes;
    - `DPAPI_SYSTEM`, 44 bytes;
    - `NL$KM`, which refuses retrieval with error 5. Learn: an `NL$` name is a machine object that "you can set,
      but you cannot retrieve" (private data object page).
  - **`DPAPI_SYSTEM` CAN be replaced by a documented call, in an undocumented use:** `LsaStorePrivateData` as
    SYSTEM returned 0, and a different value read back. Only this one of the four secrets was replaced. Because
    the change applies at the next boot and an AppVM's `C:` reverts at shutdown, a write made inside an AppVM
    would be discarded before it took effect (INFERRED).
  - **The change takes effect at the next boot:**
    - Same boot: the blobs planted at baseline still decrypted, so LSA keeps the old key in memory.
    - Next boot: both failed. The machine-scope blob gave `0x8009000B`; SYSTEM's user-scope blob gave
      `0x80070003`.
    - New data encrypts and decrypts in both scopes, and DPAPI made a new SYSTEM master key at that boot.
    - The control reboot changed none of this.
  - **No tamper signal from the licensing service, within the window read:** the licence and event reads ran
    about 20 s after boot on both the control and the treatment boot, and only the DPAPI log was read later
    (about 80 s in). The status was already 5, the bottom state, so it could not fall. In that window:
    - the reason code and both rearm counts (1001) were identical;
    - Security-SPP logged the same event IDs in the same counts;
    - no new warning or error appeared in the Application or System log.
    - `data.dat` was rewritten at each boot and grew from 5904 to 5968 bytes, control to treatment. There is no
      baseline length, because the first listing missed the hidden file.
    - `HKLM\SYSTEM\WPA` gained one subkey per boot, control included (17, 18, 19).
  - **What did break:** the DPAPI log recorded 10 decrypt failures (event 8198, status `0x8009000B` or `0x3`)
    in the treatment boot and none on the control boot. At least two match the probe's own blobs by code and
    time. The rest were logged during boot through LSA (pid 940), so their caller is not named. qrexec answered
    on the treatment boot, and the per-window shots of all three boots were empty (taken seconds after boot).
  - Machine-key data present on that guest:
    - 2 SYSTEM-profile vault files;
    - 2 CNG `SystemKeys`;
    - no machine RSA keys;
    - no Wi-Fi profiles.

    Which of them failed is not attributed.
  - **Not shown:**
    - whether an ACTIVATED licence survives the change;
    - whether Microsoft 365's state does;
    - what the eight boot-time failures cost.
- **The premise of issue #6, measured 2026-12-22:** a machine-scope DPAPI blob (`ProtectedData`, LocalMachine)
  written in a template (a clone of the German 25H2 golden, upgraded to 4.3.52) opened, with the same
  plaintext, in each of two AppVMs created from it. Both AppVMs were offline, and a boot marker the template
  wrote proved each read the template's last root. So the machine DPAPI key is shared by a template's AppVMs (one blob measured).
- **The test that settles activation, on an offline clone of an activated template:**
  1. read `LicenseStatus`;
  2. replace `DPAPI_SYSTEM` with `LsaStorePrivateData` as SYSTEM, as measured above;
  3. reboot and read `LicenseStatus` again.

  Sysprep cannot stand in, because it resets activation as a step of its own. Offline, a lost activation cannot
  draw on the key's count. Subjects:
  - for Microsoft 365, a clone of the Microsoft 365 template (never `win11de-off1` itself, which carries the
    owner's sign-in);
  - for LTSC, a clone of the owner's MAK-activated template, which lives outside the rig. The owner will provide
    the clone (2026-12-22).

### 2.3 The deployment shape expected to work (R1) - inferred, tested by rung 3

0. First, the owner decides A11 (a stored directory password in every AppVM) and A10. Nothing below is done
   before those two decisions.
1. Join the domain, and have the directory user sign in once, in a **StandaloneVM** whose netvm is the DC (or a
   route to it).
2. Arm autologon with `set-autologon.ps1 -Domain <domain>` (after change A2).
3. Apply the A10 decision (`DisablePasswordChange`, or not).
4. Make the template from that standalone (`mgmt/clone-to-template.sh`, a heavy path gated by the committed
   procedure rule). AppVMs then run on the cached logon.

Owner decision inside the shape: whether this is the documented path, or whether a domain template may keep a
netvm. CLAUDE.md permits a netvm on an existing template for a test, never as a product dependency.

R2 and R3 need a tenant. Both work on a StandaloneVM (R2 shown by rung 5). On a template shared by AppVMs they
are NEEDS-MEASUREMENT (section 2.4, rung 5b). R3 also needs AD, plus Entra Connect or the Entra Kerberos
preview. R4 is per-AppVM and NEEDS-MEASUREMENT. R5 comes last.

### 2.4 Both placements are required: account in the template, account in the AppVM

Owner, 2026-12-08: «i think we want both configuration supported: account in appvm and account in template».
This plan covers the managed-account configuration only.

Classes in this section: **BLOCKED AS BUILT** means the template model reverts `C:` and nothing keeps that
state; it is a design item, not a platform limit. Whether Microsoft officially supports a path is
not a class here (owner, 2026-12-08: «we do not care if the path is officially supported or not, we care if it
works or not»); a support statement is context in the evidence.

**The shape that needs no change, and leads the AppVM column:** the AppVM boots the template's Windows account,
and the user's work or Microsoft identity lives in that AppVM's profile on `Q:` (a registered work account, app
sign-ins). Its test is P7: no DC and no rung 0, only an account, which is the owner's material.

What decides each cell is where the account's state lives:
- **Machine side, on `C:`:** the SAM (local accounts and a Microsoft account's link to one), LSA secrets
  (autologon password, cached domain logons, machine account password), the domain or Entra join, device
  certificates, and the Hello container (`...\ServiceProfiles\LocalService\AppData\Local\Microsoft\Ngc`). In an
  AppVM this is the template's copy at every boot, and every change is lost at shutdown.
- **User side, on `Q:\Users`:** the profile, the user registry hive, app sign-ins and their token caches, and a
  registered work account (`HKCU\...\WorkplaceJoin`). It persists per AppVM. A new AppVM starts with a copy of
  the template's private volume, taken once at creation (ADR-windows 14, `docs/ADR-windows.md:604-607`); later
  sign-ins in the template never reach an AppVM that already exists.

| Account kind | In the template (every AppVM inherits it) | In the AppVM (that AppVM only) |
|---|---|---|
| Registered work account (R4), app sign-ins (Office, Edge, Store, OneDrive) | User side: copied into an AppVM at its creation only, then each AppVM diverges | **Leads.** User side, persists per AppVM on `Q:`. NEEDS-MEASUREMENT: whether its tokens depend on device-side state on `C:` (P7) |
| AD domain user | R1, section 2.3 | The template is joined (machine side); a second domain user signs in at the AppVM. Profile persists on `Q:`. The cached logon is on `C:`, so every boot needs the DC reachable from the AppVM's netvm, and autologon for that user is BLOCKED AS BUILT (A16). INFERRED, rung 3b |
| Local account with a password | WORKS: the product default | Creating it in the AppVM is BLOCKED AS BUILT (SAM on `C:`) |
| Microsoft account as the Windows sign-in (R5) | The SAM link is on `C:`, so every AppVM boots as it; whether autologon arms it is unsourced. NEEDS-MEASUREMENT (P1 extended) | BLOCKED AS BUILT: the conversion half-reverts (SAM on `C:`, profile on `Q:`) |
| Entra join (R2) | **Join only (no Intune): NEEDS-MEASUREMENT (rung 5b); predicted to work as one device (INFERRED).** No report found is of this exact shape (an Entra-joined image booted as reverting clones); most clone reports are hybrid join. One report against: VMs created from an already-joined image shared one device ID and could not sign in (error CAA20002, Microsoft Q&A 2023), but that image had been generalized, not cloned raw. The join is done in a StandaloneVM with a route, which then becomes the template (as in 2.3). Every AppVM boots the template's device key and its `MS-Organization-Access` certificate (10-year lifetime, Learn device FAQ), so each AppVM can prove the device and get its own sign-in token with a netvm. Entra sees all AppVMs as ONE device. What breaks when that key is lost (single sign-on, not sign-in; field report after a motherboard swap) cannot happen here, because every AppVM keeps the key. A token refreshed in a session is lost at shutdown, so each boot starts from the template's ageing copy and needs the network at sign-in; Entra autologon has no "wait for network" setting (A3). **With Intune: works as one managed device.** Field reports on cloned enrolled images: "they'll end up acting as one device from an Intune perspective" (Niehaus), and the one record "changes randomly depending on which device checked in last". The MDM certificate renews about yearly; a renewal done in one AppVM is lost at its shutdown while the server has moved on. That is the predicted break point, NEEDS-MEASUREMENT. Microsoft's VDI table lists this case as unsupported ("Non-persistent: No"): context only, not the class | BLOCKED AS BUILT (re-registers at every boot). With its machine-side state kept per AppVM (decision 7), each AppVM would be its own persistent device. A StandaloneVM works today |
| Hybrid join (R3) | Mechanism Microsoft describes for machines that reset: the image keeps the device key set, and `dsregcmd /join` runs at every boot before sign-in (never `/leave`), re-registering the same computer; with AD FS, or in a managed tenant through the Entra Kerberos preview. Field report (Microsoft Q&A, one thread): clones re-register at every boot unless the image already holds the key set. Needs AD, plus Entra Connect or the Entra Kerberos preview (which works without Connect). Open for us: every AppVM shares one AD computer account and name, which Microsoft's VDI guidance does not assume (it asks for a name prefix per desktop). NEEDS-MEASUREMENT | as the template column, per boot |
| Windows Hello PIN | The template's container reaches every AppVM. INFERRED | Enrolled in an AppVM, it is lost at shutdown (container on `C:`). INFERRED, rung 1c |

**The open design item: keeping one AppVM's machine-side state across the revert.** Every BLOCKED AS BUILT cell
above is this one item. The state to keep is the machine-side list at the top of this section (SAM, LSA secrets,
join state, device certificates, the Hello container). Nothing read shows it cannot be done. Two constraints:
- ADR-windows 14 excludes moving USER data onto the root volume. This is the other direction (machine state
  kept off it), so that line does not decide it.
- A directory junction ("bind-dirs") broke the private volume before (owner, 2026-09-14). That rules out that
  mechanism, not the goal.

**Change A16 (account in the AppVM):** arming autologon per AppVM.
- Autologon is armed on `C:` (ensure-autologon re-sets `AutoAdminLogon=1` at every boot,
  `ensure-autologon.ps1:97-103`), so an AppVM boots into the template's armed account.
- An AppVM whose `default_user` names its own account gets the mismatch error (ADR-windows 16, decision 0).
- A16 would arm, at boot and before the sign-in, from a per-AppVM source that survives the revert (`Q:` or
  qubesdb).
  - The guard task cannot do it: it is a boot trigger delayed 30 s (`QubesAutologonGuard`,
    `install-updater-agent.ps1:1024,1039`), and autologon reads its values when the first sign-in starts.
    Arming in the same boot needs an earlier hook; which one is a design question (INFERRED).
  - Storing a password on that AppVM's `Q:` is owner decision 1b.
- Without A16, "account in the AppVM" means a typed sign-in at every boot, which depends on rung 0.

## 3. Activation - the matrix

**A template has no netvm (ADR-network 1), but it has a route: the updater path.** The relay stays up on a
template between passes (ADR-updater 18.1) and reaches the internet through qubes.UpdatesProxy. As built, the
relay refuses licensing traffic twice:
- its process gate admits only the update services (`wuauserv`, `DoSvc`, `BITS`, `WinDefend`, `cryptsvc`,
  `TrustedInstaller`) and images (`qubes-updates-relay.cs:496-497`, enforced in `PeerIsUpdate`, `:663-702`);
- its host list holds update hosts only (`:157-180`; of the activation hosts, only `go.microsoft.com` is there).

**Reusing the updater path for activation** (owner decision 5). Item 1 is from a static read of the Windows 10
and 11 Pro binaries by the research agent; items 2-3 from the relay source:
1. **Which process connects** (research note, read from the Windows 10 and 11 Pro binaries, static, not run):
   - The Software Protection service (`sppsvc`) has no HTTP client, and neither does `ClipSVC`. Admitting
     either would let nothing through. (This corrects the earlier text of this section, which named them.)
   - The HTTP client is `sppcext.dll`, loaded into whichever process calls the activation API (`SLActivateProduct`).
     It uses WinHTTP only, and the template's `netsh winhttp` proxy already points at the relay, so routing is not
     the obstacle. The relay's process gate is.
   - `slmgr /ato` connects from `WmiPrvSE.exe` as NETWORK SERVICE, which is neither a service nor LocalSystem.
     Automatic activation connects from `slui.exe`, account unread. The template already tries it: event 8198,
     "License Activation (slui.exe) failed ... hr=0x800704CF ... Action=AutoActivate", is in a recorded guest log
     (read; that guest's qube class was not read). Neither existing relay rule admits either process (INFERRED).
   - A digital licence connects from the `LicenseManager` service (LocalService) to `licensing.mp.microsoft.com`.
     That fits the existing service rule.
2. **The route that fits the relay as built: activate from the update pass itself.** The relay already admits a
   LocalSystem PowerShell process registered as an update pass (`qubes-updates-relay.cs:683,858`). If the pass
   calls `SLActivateProduct` directly, the connection comes from the pass's own process. The API takes a proxy
   name and port (`pwszProxyServer`, `wProxyPort`; Learn, `SLActivateProduct`). That the connection then comes
   from the caller's process is INFERRED; probe U2 tests it. This keeps the dom0-driven pass the only
   thing that talks to Microsoft, and it needs no peer-rule change.
   **BLOCKED AS BUILT, measured 2026-12-08 (U2, P6) on one German 25H2 template with the generic install key and
   no network adapter: two direct calls, and one slui attempt (12:46:18 UTC) made while the relay was already
   listening. The other two slui attempts that boot day came before the relay listened or 0.3 s after it did.**
   `SLActivateProduct` is exported by `slcext.dll`, not by `slc.dll` as Learn says (EntryPointNotFound). Called
   as SYSTEM, with the relay as an explicit proxy, registered as a pass and unregistered, it returned
   `0x800704CF` (network unreachable) in 0.2 s. The relay logged no connection from it. slui's automatic
   activation fails with the same code, and the relay logged nothing from any licensing process. In the same
   seconds the relay was serving the running update pass and logging refusals of other callers (Start menu,
   Edge update); that is what makes the silence a negative. So, on a template with no network adapter, the
   licensing client gives up before it connects to any proxy.
   **Rerun the same day WITH a network adapter** (an IP, a default route and DNS servers, behind a firewall
   dropping all of the template's traffic): the same result. Both direct calls returned `0x800704CF` in 0.2-0.3 s
   and left no line anywhere in the relay log. The relay's file was proven live in the same boot: a `curl.exe`
   request through it was logged as refused, and so was a request from the Network List service (`netprofm`;
   that it was the connectivity probe is INFERRED, since the log names the caller, not the host). slui's three
   automatic attempts at logon failed with the same code. They came 6 s before and 1.7 s and 4.1 s after the
   relay started listening, so only the last is clearly after it. Windows rated the connection `NoTraffic` (no
   internet). So an adapter is not enough. The cause is INFERRED: a check of Windows' internet-connectivity state
   before any connect. A 0.2 s failure is far shorter than any DNS or TCP timeout under a drop rule. There is no
   positive control: this call has never been seen to contact any proxy in any state, so "the client ignores the
   proxy argument here" is still open. Passing Windows' general connectivity probe through the relay is rejected
   (owner, 2026-12-08: «we certainly do not want general connectivity probe to pass through»). Ways round it whose
   guest side was measured 2026-12-08 on the same template with no network adapter, neither failing with
   `0x800704CF`: the offline ID exchange (`slmgr /dti`, `/atp`; decision 5), and KMS over a forwarded loopback
   port (the KMS bullet below). The online `slmgr /ato` with a retail key (U3) is still not run.
Items 3 and 4 apply only once a route through the relay is shown to reach it (item 2 is blocked as built).
3. **Hosts: a code change.** The host list is built in (`:157-180`), and its only override, `QUBES_UPDATES_ALLOW`,
   replaces the list instead of adding to it. The list is also shared by every admitted peer, so a host added for
   activation is open to every update service too. Microsoft's smallest activation set is
   `activation-v2.sls.microsoft.com` plus the three CRL/OCSP hosts (research note; whether a real activation stays
   inside it is probe U3).
4. Amend ADR-updater 18, whose decision says the relay serves update processes only.

**The periodic recheck through the template**, per licence kind (does it speak HTTPS; is its state on C:; does
its validity outlast the gap between template boots):
- Retail, MAK, keyed ESU: HTTPS, on C:, perpetual once activated. One activation in the template; nothing
  periodic to carry. **Whether AppVMs inherit it was the open risk (P5).** For MAK Office LTSC it holds: the
  owner checked by hand that Office activated in the template is activated in its AppVM, whose UUID and serial
  differ (2026-12-16). Windows itself is not measured.
  - Xen gives each qube its own SMBIOS UUID and serial: measured (P2), both equal the qube's `qvm-prefs uuid`.
  - Five first-hand reports on other hypervisors (none on Xen or Windows 11) show that changing a VM's UUID
    deactivates a retail key and restoring it reactivates.
  - Microsoft publishes no tolerance figures for Windows 10/11. Its Windows 7-era rule: "MAK activation use the
    same reactivation rules as retail activation".
  - If AppVMs fall out of tolerance, each AppVM boot repeats the recovery, because `C:` reverts.
  - dom0 cannot give an AppVM the template's UUID without carrying a patch: libvirt 10.5 on R4.3 refuses a
    `<sysinfo>` UUID different from the domain's (agent-read; Xen's `smbios_firmware` could override it but has
    no libvirt mapping).
  - The SMBIOS table also carries the Xen version and hvmloader's build date (agent-read, Xen 4.19 source). So a
    dom0 Xen update may push the TEMPLATE itself out of tolerance (INFERRED). Free check: re-read the template's
    state after the next dom0 Xen update.
  - P5's reading, on the activated template and on an AppVM of it: Security-SPP event 1003 and
    `SoftwareLicensingProduct.LicenseStatus` (3 = out-of-tolerance grace, 5 = notification). To change one
    variable only, the AppVM matches the template's `vcpus` and `memory` (both enter the SMBIOS table) and has no
    netvm (a netless template has no NIC; an AppVM with a netvm has one).
- KMS: fails the first test (RPC on TCP 1688), so the relay cannot carry it however it is configured. A
  separate qrexec TCP forward could carry it: `slmgr /skms 127.0.0.1:1688` in the guest, forwarded under dom0
  policy to a KMS host qube. No such forward exists in our trees, so it would have to be built. A new qrexec
  service and its policy are a security-model change: an owner decision with an ADR.
  - **Far end:** a KMS host, which needs a KMS host key (a volume licence) and one activation with Microsoft of
    its own.
  - **Threshold:** Windows clients activate only once the host has counted 25 distinct client machine IDs in 30
    days (Learn, KMS activation planning). All AppVMs of a template present one ID and count as one client
    (see the KMS row of the table below).
  - **Renewal:** every 7 days, valid 180.
  - **The gate:** KMS is used on networks with no internet, so the internet-rating gate that stops online
    activation probably does not apply (INFERRED).
  - **Measured 2026-12-08, guest side:** on the template with no network adapter, after
    `slmgr /ipk <Pro GVLK>` and `/skms 127.0.0.1:1688`, `slmgr /ato` connected to a plain loopback listener 1.1 s
    later. It sent an RPC bind (first bytes `05 00 0b`). With the listener closing, it ended with `0xC004F074`
    (no KMS could be contacted) and two Security-SPP 12288 events naming 127.0.0.1:1688. So the `0x800704CF`
    failure that stops online activation does not occur here, and a loopback address is enough on the guest
    side. Not tested: the forward itself and a real KMS host.
- Digital licence (fetched by `LicenseManager`): HTTPS, on C:. It probably treats each AppVM as a new device
  (INFERRED, research note). Whether it rechecks on a timer, and how often, is not documented in
  anything read: NEEDS-MEASUREMENT. If it does, each template boot (an update pass) renews it and AppVMs inherit.
- Subscription activation and Microsoft 365 shared-computer tokens: need a signed-in directory user. The
  template does have a user session (its autologon user), but an AppVM does not inherit the live session
  (owner, 2026-12-08). Whether a directory user can be signed in in the template, and what on-disk state then
  carries into AppVMs, is rung 5b's to measure. The subscription is rechecked about every 30 days against the
  signed-in user. So it is the open problem among the routes (owner, 2026-12-08: «e3/e5 is
  a problem»). Not carried.

What it would and would not cover:
- It covers one-time activation in the template: retail, MAK and keyed ESU, online instead of the offline
  exchange. Every AppVM inherits it only if P5 passes.
- It does not cover anything that renews in an AppVM, because the relay is gone there (ADR-updater 18.4).
- It does not cover KMS: KMS is RPC on TCP 1688 and does not go through an HTTP proxy.
- The updates proxy on this rig is torified. Whether activation servers accept Tor exits is unmeasured; on
  another rig the proxy's route is the user's.

Before that change, the product path as built cannot activate or renew in a template.

Microsoft's activation hosts are `activation.sls`, `validation.sls`, `activation-v2.sls` and `validation-v2.sls`, plus
`licensing.mp`, `displaycatalog.mp`, `purchase.mp` and their `.md.mp` variants, plus `login.live.com`,
`go.microsoft.com` and one `crl.microsoft.com` URL. Activation also fails through a proxy that uses Basic
authentication.

| Licence | Where its state lives | Timer | In a template | In an AppVM | Class |
|---|---|---|---|---|---|
| Retail / MAK key | SPP store on C: | none (perpetual) | activate once offline: `slmgr /dti` -> confirmation ID -> `slmgr /atp`; or VAMT proxy activation (file-based CILX route for isolated machines) | boots the template's state; predicted to fall out of tolerance on the AppVM's new SMBIOS UUID (reports from other hypervisors, none on Xen; section 3), which applies to the offline route too. P5 decides | WORKS (offline; guest side measured 2026-12-08, no internet gate) / NEEDS-MEASUREMENT (P5) |
| KMS client (GVLK) | C: | renew 7 d, valid 180 d, retry 2 h; TCP 1688 RPC | cannot reach a KMS host: no netvm (ADR-network 1, an owner rule), and RPC cannot cross the HTTP relay; a qrexec TCP forward of 127.0.0.1:1688 to a KMS host qube could (not built; the guest side reaches a loopback 1688 with no adapter, measured 2026-12-08; see the KMS bullet in section 3) | activates at every boot if its netvm reaches the organisation's KMS host; all AppVMs of a template present one CMID, and "Multiple Volume Activation Clients with the same CMID will be counted as a single client" | BLOCKED BY OUR RULE in template (ADR-network 1) / WORKS in AppVM with a route (inferred) |
| AD-based activation | C: | 7 d, valid 180 d since last domain contact | needs a join and LDAP to a DC | as KMS, given a route to a DC | OWNER-DECISION (join) |
| Enterprise subscription (E3/E5) | C: + user | "about every 30 days", offline reverts to Pro, grace up to 90 days | needs Entra/hybrid join + internet; a template has no netvm by our rule (ADR-network 1) | depends on the Entra-joined template working in AppVMs (rung 5b); the ~30-day renewal then runs in each AppVM over its netvm, and the result is lost at shutdown | template: BLOCKED BY OUR RULE (no route). The template has a user session, but an AppVM does not inherit the live session (owner, 2026-12-08) / AppVM: NEEDS-MEASUREMENT (rung 5b). Owner 2026-12-08: «e3/e5 is a problem» |
| Microsoft 365 Apps, shared computer activation | token in the profile (Q:) | 30 days, daily check | install with SCA in the template; sign in only in the AppVM | token on Q: survives; the default location is "associated with that specific computer", so set `SCLCacheOverride`/`SCLCacheOverrideDirectory` to a Q: folder; the AppVM needs a route at least once in 30 days | WORKS-WITH-OUR-CHANGE (documentation) / NEEDS-MEASUREMENT for the default location |
| Microsoft 365 Apps, user licensing | profile + "Machine Key ... (CMID)" | 30 days | - | whether Office's machine key equals Windows' CMID (constant across AppVMs) is not shown | NEEDS-MEASUREMENT (tenant) |
| Microsoft 365 Personal/Family (consumer Microsoft account signed in to Office; no tenant) | sign-in and licence tokens in the profile (Q:); Windows' Microsoft-account device state on C: (INFERRED) | periodic online check (interval for consumer plans not read) | install Office here offline (route MEASURED 2026-12-09, notes below: the Office Deployment Tool downloads the files in a qube with a netvm; they are copied in and installed from a local source path; our guest/install-office-eval.ps1 needs a network). A sign-in here is copied only into AppVMs created afterwards, which then diverge (as the app sign-in row of section 2.4) | sign in once per AppVM; tokens persist on Q:. The AppVM's netvm serves the periodic check. Open: whether the per-boot revert of the device state on C: forces a new sign-in (P7-Office); whether AppVMs count as one device or many against the plan's limit of devices signed in at once (expected to share computer name and CMID; no AppVM booted; the consumer device limit is recalled, not read) | NEEDS-MEASUREMENT (P7-Office; needs the owner's account; storage, limits and the two goals in section 3.1) |
| Office LTSC | as Windows KMS/MAK | as above | as above | as above | as above |
| Windows 10 ESU | add-on licence, C: | - | the updater only reads its state (`qubes-windows-update.ps1:2241`); a keyed (commercial) ESU key activates like a MAK, phone route included (`slmgr /atp <CID> <ESU Activation ID>`, Learn ESU troubleshooting) | as Retail/MAK: predicted not to survive the AppVM's UUID; P5 | keyed: as Retail/MAK; consumer ESU enrolment: NEEDS-MEASUREMENT (not researched) |
| Evaluation media | C: | expiry on wall-clock time | expires while the template sits offline; every AppVM inherits the hourly shutdown (`findings/rig.md:15`) | same | PLATFORM-BLOCKED as a template base |

Notes:
- **Office update gap (Click-to-Run, any Microsoft 365 or Office installed this way).** Office updates itself from
  its own CDN, not through Windows Update. In the relay as built (`guest/qubes-updates-relay.cs`):
  - **The caller:** Office's updater is not in the built-in admitted set (`:496-497`). It can be added without
    code. Its service or image goes in the `AllowedServices` / `AllowedImages` policy values (`:499-505`). It
    runs as LocalSystem from under Program Files, a trusted root (`:760-771`) (INFERRED for the image path).
  - **The host:** Office's CDN is not in the built-in host list (`:157-180`). The only override,
    `QUBES_UPDATES_ALLOW`, replaces the list, so adding it is a code change. This is the same change section 3
    item 3 names for activation hosts.
  - **Office's own processes do reach the relay, and are refused (measured 2026-12-09).** During and after the
    offline install on a netless template, the relay refused four Office callers as "not part of the update":
    - the Click-to-Run service (`OfficeClickToRun`, hosting `ClickToRunSvc`);
    - its client (`OfficeC2RClient`);
    - the licence heartbeat (`OLicenseHeartbeat`);
    - setup.exe.

    So the caller half of the gap is real, and it covers Office's licensing process as well as its updater.
  - **winget does not close the gap (measured 2026-12-09, netless template, its relay as built).** The winget
    package `Microsoft.Office` is the Office Deployment Tool's setup.exe, which winget downloads and runs with a
    configuration (the package's own configures the enterprise product).
    - **Admitted:** winget's own requests, including the download of setup.exe from Office's CDN: the relay
      admits winget for any host.
    - **Refused:** setup.exe, the process winget starts in the user's session, as a caller ("not part of the
      update"), at once and on every retry. No host was ever checked. It gave up after about 2.5 minutes with
      0x80072EFE (connection aborted) and installed nothing.
    - **So adding Office's CDN to the host list would not be enough:** the caller that fetches the files would
      also have to be admitted.
    - The Microsoft Store source failed a certificate-pin check through the relay (0x8a15005e), so winget needs
      `--source winget`.
  - **The offline route works (measured 2026-12-09).** The Office Deployment Tool downloaded the full consumer
    bundle (4.17 GB, German and English) in a qube with a netvm. It installed offline into two netless templates
    from a local disk with CDN fallback off, in about 4 minutes, with updates off.
  - **In an AppVM,** Office's own updater writes to C:, which is lost at shutdown.
  - **Proposed:** either the update pass runs Office's updater through the relay (the two changes above), or
    Office is pointed at an update folder that dom0 carries in (`UpdatePath`). Office's automatic updates would
    then be turned off in AppVMs.
- Signing in to a licensed app inside the template copies its token into every AppVM later created from it. dom0
  clones the template's private volume at creation (ADR-windows:604-606). With the account in the template
  (section 2.4) that is the intended inheritance. For Microsoft 365, SCA keeps a licence token per AppVM.
- The activation client uses WinHTTP, and the template's WinHTTP proxy is the relay (binary read, section 3).
  Which process and account connect is probe P6.
- Whether Microsoft's activation servers refuse anonymised exit addresses is unmeasured.
- One activation attempt is on record: a netvm-less StandaloneVM logged event 8198, `hr=0x800704CF`,
  `Action=AutoActivate; Trigger=UserLogon`.

### 3.1 Office with a consumer Microsoft 365 subscription: the owner's two goals (research 2026-12-09)

Owner 2026-12-09: «either of two things: office activated in template, stays activated and renewed, works in
every inherited appvm. or, office activated in appvm, stays activated across reboots.»

**Assumption:** the plan is Microsoft 365 Personal or Family. Office is installed with the Office Deployment Tool as
product `O365HomePremRetail`, which is on the tool's supported list. Learn: "If you use the wrong product ID, you
can't activate Office." A decoded Family licence names `O365HomePremRetail` (msxfaq). That Personal uses the same
ID is INFERRED.

Sources are labelled:
- **Learn:** Microsoft documentation.
- **MS:** a Microsoft support page or blog.
- **3P:** a third-party write-up or lab notes.
- **Report:** a field report from one site.
- **Ours:** our own measurement.

**What Office keeps, and where it lands in a qube.**

| # | piece | where | source | in an AppVM |
|---|---|---|---|---|
| 1 | licence files: one per product, base64 JSON carrying NotBefore, NotAfter, RenewAfter, the account and a renewal token | `%LOCALAPPDATA%\Microsoft\Office\Licenses\<n>\` | Learn (vnextdiag), 3P (decode) | profile, Q:. Persists per AppVM; copied from the template only at creation |
| 2 | licensing mode and cached Office identities | `HKCU\Software\Microsoft\Office\16.0\Common\Licensing`, `...\Common\Identity` | Learn (reset activation state) | user hive on Q:, as 1 |
| 3 | Office entries in the user's credential vault, and the user's DPAPI keys | `%APPDATA%\Microsoft\Credentials`, `...\Protect` | Learn (same page) | Q:, as 1 |
| 4 | token cache (DPAPI-protected). Office signs a Microsoft account in through the Windows service `wlidsvc` | `%LOCALAPPDATA%\Microsoft\TokenBroker\Cache` | 3P (reverse engineering of Office) | Q:, as 1 |
| 5 | user-side half of the Microsoft-account device identity: `LID` (the device ID), per-app `DeviceId` and `DeviceTicket` | `HKCU\Software\Microsoft\IdentityCRL` | 3P (lab notes, two sources) | Q:, as 1 |
| 6 | **machine-side half of that device identity:** an XML record per user SID with a `HardwareInfo BoundTime`. The same `LID` sits under `S-1-5-18`, and the SYSTEM vault holds the credential `WindowsLive:target=virtualapp/didlogical`. `wlidsvc.dll` names `BindDeviceToHardware` | `HKU\.DEFAULT\Software\Microsoft\IdentityCRL\DeviceIdentities\production\<SID>\...`, SYSTEM vault | 3P (one forum answer, one lab, one strings dump) | **C:\Windows: back to the template's copy at every boot.** bind-dirs cannot keep it, because it refuses anything under `C:\Windows` (docs/BIND-DIRS.md) |
| 7 | identifiers sent at activation: "Machine Key ... (CMID)", "Machine ID: the hardware ID of the computer", machine name | (sent, not a file) | Learn (licensing data sent) | Hardware: each AppVM has its own SMBIOS UUID, equal to the qube's UUID (Ours, P2). It is stable across that AppVM's reboots but differs from the template's and from its siblings'. The name is inherited, so all AppVMs share it. Whether Office's machine key is Windows' CMID is unknown; retail Windows here has none (Ours, P5r) |

**Timings and limits.**
- **Check interval:** a check runs daily, and one must succeed every 30 days (Learn; written for the enterprise
  product).
- **Consumer licence observed:** NotAfter about 75 days after NotBefore, RenewAfter about 4 days (3P, two decodes
  from 2023). After NotAfter Office drops to reduced functionality.
- **Device limit:** five devices signed in at once. A sixth sign-in signs out the least recently used device, which
  then asks for a sign-in at its next start (MS blog 2019; MS support).
- **Sign-in keeps the licence:** "It's important to stay signed in while you use Office on your device. This is
  what keeps your Office installation activated" (MS blog 2019).
- **Hosts:**
  - licensing: `ols.officeapps.live.com` and `activation.sls.microsoft.com` (Learn);
  - Microsoft-account sign-in: `login.live.com` (INFERRED, `wlidsvc`).

**Goal B: Office activated in an AppVM stays activated across reboots.**
- **What persists:** everything Office writes for the user (rows 1-5) is on Q: and persists. An AppVM's hardware ID
  is stable across its reboots. The one piece found that reverts is row 6, the machine-side half of the device
  identity.
- **Measured 2026-12-09, arm 0** (no account, Office not installed). The subject was an AppVM with a netvm, made
  from a template that has never been online, booted twice and probed each boot. The probe was shown to see the
  revert: markers planted in the `.DEFAULT` hive and `C:\ProgramData` were gone at the next boot, while one in the
  profile stayed.
  - **The template carries only unbound records.** Probed directly on a netless template built from the same base,
    it holds one device record per local SID with no hardware binding, no device ID and an empty SYSTEM vault. The
    AppVM showed those same record names on both boots.
  - **Boot 1 minted a machine-side identity at once, with no sign-in:**
    - machine-side device ID A;
    - device records bound that boot;
    - two SYSTEM-vault credentials;
    - on the user side, on Q:, a different ID, U.
  - **Boot 2 minted a new one:** machine-side ID B and new bound records. Boot 1's were gone, and
    the user's own record was back to unbound.
  - **The user-side ID did not change:** still U, and every user token still names it.
  - **So on both boots measured, the AppVM registered a new machine-side Microsoft device while the user side
    persisted.** One of the two boots was its first contact.
- **Control, measured 2026-12-09** (no account; Office installed offline in the template):
  - **On a persistent C: the identity holds.** The template, given a netvm for the test, minted a machine-side ID
    on its first online boot. The next boot showed the same ID with the same binding time. So the AppVM's new ID
    per boot comes from C: reverting.
  - **An AppVM of that seeded template does not keep the template's identity.** Its first boot still showed the
    template's ID two minutes in. On its second and third boots it registered a new machine-side ID each time,
    beside the template's record.
  - **The user-side ID changed too, on the third boot.** For 90 s the user's tokens named both the old and the new
    ID; at 3.5 min only the new one.
  - **So seeding the template does not stop the churn** (fallback B2 below).
- **Still open:** what that does to an Office sign-in made in the AppVM: keep it, silently refresh it, or ask again.
  Re-registering at every boot could also spend one of the five device slots per boot and sign out the other
  devices (INFERRED).
- **Nearest field report:** Citrix PVS, which resets the OS at every reboot while profiles roam (Report, Citrix
  community 2020). Office showed "Sign in" and "Account Error" after every server reboot. Restarting the
  Click-to-Run service after boot cleared it. That site used enterprise accounts, so it is a weak analogue.
- **Class:** NEEDS-MEASUREMENT (arm 3).
- **Fallbacks if arm 3 fails, in order:**
  - **B1, a StandaloneVM:** nothing reverts, so it behaves as an ordinary PC (predicted WORKS; arm 1 is this case,
    on the template).
  - **B2, seed the device identity in the template: MEASURED NOT TO HOLD (2026-12-09, control above).** Every AppVM
    boots with the template's identity, but it has registered its own by its second boot (its first was read only
    at two minutes), and registers another at the next boot.
  - **B3, carry row 6 across AppVM boots:** a guest component saves it to Q: at shutdown and restores it before
    `wlidsvc` starts. Not built. It writes the SYSTEM hive and the SYSTEM vault, so it is an owner decision with an
    ADR.

**Goal A: Office activated and renewed in the template works in every AppVM.**
- **What A can mean as built:** nothing the template renews reaches an existing AppVM. The licence and sign-in
  (rows 1-5) are on Q:, which an AppVM receives once, at creation (ADR-windows:604-606). So A today means: sign in
  in the template, then create the AppVMs. Each starts licensed and from then on renews itself over its own netvm
  (goal B for each AppVM, with the sign-in seeded).
- **For later template renewals to reach every AppVM at every boot,** the licence folder would have to live on C:,
  for example through a junction from the template's profile. Microsoft documents no relocation for these licence
  files; the only one documented is SCA's `SCLCacheOverrideDirectory`, for enterprise plans. Not proposed unless
  arm 2 shows a template-made licence works in an AppVM at all.
- **Renewing in the template needs the template online.** The licence renews inside the user's Office session:
  - Learn's SCA page: renewal happens "when the user is logged on to the computer and using Microsoft 365 Apps".
    The consumer process is not named; Learn says only "a process runs once a day".
  - The relay admits only LocalSystem images from trusted roots, plus registered update passes (relay code
    `:496-505`, `:760-771`). Carrying a user-session Office request means changing whom it admits. That is a
    security-model change: an owner decision with an ADR.
  - Without the relay, a netvm would be attached to the template for each renewal. That is allowed for a test
    (CLAUDE.md, networking), but the product may not depend on it (owner 2026-11-08).
  - With roughly 75 days of NotAfter, the template would need an online start at least that often.
- **Hardware mismatch:** every AppVM's hardware ID differs from the template's (P2). Microsoft sends the hardware ID
  at activation. Whether the licence or the device identity is then checked against it locally is undocumented.
- **Siblings:** AppVMs made from one signed-in template share one licence file, one device ID and one sign-in.
  Unknown:
  - whether Microsoft counts them as one device;
  - whether one AppVM's renewal invalidates its siblings' copies (the licence carries a renewal token; INFERRED
    risk).
- **Class:** NEEDS-MEASUREMENT (arm 2). The "renewed in the template" half is BLOCKED BY OUR RULE unless the owner
  allows the template online for it.

**Not pursued:**
- **Turning off WAM for the Microsoft account in Office:** no switch was found for consumer accounts;
  `DisableAADWAM` is for work accounts. Microsoft calls disabling WAM unsupported (Learn).
- **SCA and device-based licensing:** enterprise plans only (Learn).

### 3.2 Office LTSC (volume licence): research 2026-12-09, install and licence behaviour measured 2026-12-10

The owner asked about "one-year LTSC licences": can one be activated from the command line with no sign-in, through
the template relay, and can its periodic recheck go the same way.
- **The term.**
  - Microsoft sells Office LTSC (2021, 2024) only as a perpetual, per-device volume licence. It comes through
    Volume Licensing or CSP, as a MAK key, or as a KMS host key (Learn, MAK and KMS pages; CSP resellers).
  - No Microsoft LTSC SKU with a one-year term was found. One-year offers are Microsoft 365 subscriptions or
    Software Assurance.
  - What decides everything below is the key's channel. It is read as data, never from tool text:
    `SoftwareLicensingProduct.ProductKeyChannel` on the Office row (ApplicationID
    `0ff1ce15-a989-479d-af46-f275c6370663`, PartialProductKey set). MEASURED 2026-12-10 on German Windows with the
    public KMS client key: `Volume:GVLK`. The value a MAK or a retail key gives is not measured.
  - Retail Office 2024 (Home and Business) activates through a Microsoft account sign-in and supports neither
    MAK nor KMS (Microsoft Q&A).
  - **Cheap "one-year" keys from third-party resellers (owner, 2026-12-09).** These are not a Microsoft term.
    Sources (Microsoft Q&A and community answers, forums, not authoritative) describe them as one of the
    following, and the seller's page or the key's channel tells which:
    - **A Microsoft 365 account in the seller's tenant.** This is the route arms 1 and 2 measured. But the
      seller's admins own the directory that our template's device registration and the user's sign-in land in,
      and can disable or reclaim the account at any time.
    - **A resold volume key** (that it is usually a MAK is recalled, not read). It activates by the command line. Its activation count is shared by
      every buyer of that key, and Microsoft can block it later. The one year is the seller's promise, not the
      licence's.
    - **A retail key bound to a Microsoft account** (recalled, not read). It signs in, so it takes the consumer
      route.
    - Seen 2026-12-09 (owner): a marketplace listing "perpetual LTSC" whose instructions require creating a new
      Microsoft account, with a phone. The listing itself could not be read (the site did not answer). Two
      readings fit, and which one is open:
      - **a volume MAK activated by the offline route:** the installation-ID exchange now happens on Microsoft's
        signed-in Product Activation Portal (read below). The key goes in by command line; the account is used
        only at the portal. A resold MAK with its online activations used up would go this way;
      - **a retail key redeemed to an account** (setup.office.com, Office downloaded from the account): not LTSC
        at all.
      - Why resold-key instructions favour phone activation (owner's question, 2026-12-09): a MAK draws on one
        fixed pool per key, so a key sold to many buyers runs out online with a limit error (Microsoft Q&A,
        community answers). That the phone channel still issued confirmation IDs after the online pool ran out is
        INFERRED, not found in a source, and partly contradicted: users report the phone sending them back online,
        to the limit error. Microsoft replaced the phone route with the portal on 2025-12-03 "to help prevent
        fraud" (read below), which fits a seller's "create a Microsoft account" step.
      - What decides it: where the seller's steps use the account. If an installation ID from Office goes to a web
        page, it is the first reading. If the key is redeemed and Office is downloaded from the account, it is
        the second.
      - Volume LTSC itself has no account step: its key goes in by `ospp.vbs /inpkey` or File > Account > Change
        Product Key (from the search tool's summaries of a Microsoft support page and a Q&A answer, pages not
        read).
      - After the key goes in, `ProductKeyChannel` of the Office licence row shows the channel (never ospp's
        `/dstatus` text), but only with the matching volume product installed.
        The templates hold the Microsoft 365 product, so a rejected key there says nothing.
      - If it is the portal route: the key goes in by command line, but each activation needs a person at a
        signed-in web page. The template never talks to Microsoft, so the relay is not involved. The AppVM
        hardware-tolerance question (P5) decides whether that happens once or once per AppVM.
- **1. Command line, no sign-in: YES (Learn).**
  - Ways to put the key in:
    - the deployment tool's configuration (`PIDKEY`, plus automatic activation);
    - `cscript ospp.vbs /inpkey:<key>`;
    - `slmgr.vbs`, which also manages Office's volume licence on Windows 10 and 11.
  - Ways to activate:
    - online, with `ospp.vbs /act`;
    - offline, by exchanging an installation ID: read `OfflineInstallationId` of the Office licence row in the
      guest, then `DepositOfflineConfirmationId(<installation ID>, <confirmation ID>)` on the same row (Learn's
      method page; return code and `LicenseStatus` are the verdict, never ospp/slmgr text).
  - Volume Office has no account, so there is no sign-in window. It needs an elevated caller, which our
    SYSTEM-run qrexec already is.
- **2. Through the template relay.**
  - **Online `/act`: expected BLOCKED as built (INFERRED, not run for Office).** Volume Office on Windows 10 and
    11 activates through the same Windows licensing client as Windows itself. For Windows, that client was
    measured on 2026-12-08 failing with `0x800704CF` in 0.2 s on the template, with or without an adapter, before
    contacting any proxy (section 3, item 2). The process gate (`WmiPrvSE` as NETWORK SERVICE) and the host list
    would also refuse it.
  - **Fits without the relay: MAK proxy activation (Learn, VAMT scenario 2).**
    - The template gives its installation ID as SYSTEM over qrexec: `SoftwareLicensingProduct.OfflineInstallationId`
      of the Office row (measured present, netless, 2026-12-10; read as a property, never from ospp/slmgr text).
    - A machine with internet sends the ID and the MAK to Microsoft and gets back a confirmation ID. VAMT does
      this with `Get-VamtConfirmationId`, against
      `https://activation.sls.microsoft.com/BatchActivation/BatchActivation.asmx` (Microsoft's ESU allow-list).
    - The confirmation ID goes back in with `DepositOfflineConfirmationId` on the same row (from docs, not run).
    - The template never talks to Microsoft. The OPEN step is turning an installation ID into a confirmation ID
      outside it:
      - VAMT's documented flow inventories the target over WMI from a VAMT instance on the isolated side. An
        installation ID printed by `ospp.vbs` is not a documented input to `Get-VamtConfirmationId`, so "a Windows
        qube with VAMT" is not shown to be enough.
      - The request format is not documented, and Learn calls editing `.cilx` outside VAMT unsupported.
      - **Phone and web, READ 2026-12-09 (Microsoft Support, "Activate Microsoft perpetual products using the
        Product Activation portal", and "Activate volume editions of Office"):**
        - From 2025-12-03 telephone activation automation is replaced by the Product Activation Portal,
          `https://visualsupport.microsoft.com`. Offline activation "remains supported".
        - The portal takes the installation ID and returns a confirmation ID. It covers retail, OEM, and
          volume/CSP licences.
        - Access needs a human: a CAPTCHA, then sign-in with a personal Microsoft account or a work or school
          account. Signing in "will not associate the account to the product license".
        - So the helper can carry the IDs in and out, but a person does the portal step: once per activation,
          and once per AppVM if P5 shows AppVMs fall out of tolerance.
        - Whether a portal activation draws on the key's MAK pool was not read.
    - This is the owner's offline-ID-exchange helper (decision 5).
    - Read from Learn's tools page: `ospp.vbs` `/inpkey`, `/act`, `/dinstid`, `/actcid`, `/dstatus`, `/sethst`,
      `/setprt`; `slmgr /dti`, `/atp` with Office's activation ID (LTSC 2024: F3D89BBF-C0EC-47CE-A8FA-E5A5F97E447F).
      The deployment-tool `PIDKEY` route is from the MAK page; the automatic-activation property name is recalled,
      not read.
  - **Through the relay: possible only from the update pass**, which the relay already admits (LocalSystem,
    registered). It would post the same request itself after the host is added (a code change; section 3 item 3)
    and ADR-updater 18 is amended. It depends on the undocumented request format.
- **Scripted template flow (owner's question 2026-12-09; steps 1-2 measured 2026-12-10, step 3 only with the KMS client key, steps 4-5 need a real key):**
  1. MEASURED 2026-12-10 (prototype scripts, uncommitted): a Linux qube builds the local source from Microsoft's
     file-list API (Learn, "Automating content staging") straight onto a FAT image, version pinned to the
     published build (`PerpetualVL2024` 16.0.17932.21216, x64, en-us: 18 files, 3.80 GB). Each `.dat` is checked
     against the SHA-256 published in its cab, and all four matched. No Windows download qube and no deployment
     tool `/download` are needed.
  2. MEASURED 2026-12-10: one command from the management qube installs it into a netless TemplateVM. It attaches
     the image as a block device (a FAT image with no partition table appears as `D:`), runs `setup /configure`
     as SYSTEM (version pinned, CDN fallback off, updates off), polls to completion, detaches the image, and shuts
     the template down.
     - Result: `ProPlus2024Volume` 16.0.17932.21216 in 195 s on a TemplateVM (172 s on a StandaloneVM).
     - The installer's log names the local version cab and records only File and Unknown transports.
     - Word starts in the template's user session. With no key, the KMS client licence (30-day `OOB_GRACE`)
       appears at Word's first start, not at install (corrected by runs 6c and 8 below).
     - MEASURED 2026-12-10, night runs 3-6 and 4b-4c (scratchpad results file):
       - **Read-only attach** (`qvm-device block attach --ro`, now the only mode): install DONE in 208 s, and
         the image is unchanged, by the hash of its first 64 MiB and its mtime. Two earlier writable attaches had
         let Windows write `System Volume Information` onto it; the payload hashes still matched.
       - **HTTPS staging:** the re-stage over https gave an image identical file for file to the http-fetched one
         (20 of 20), so the earlier image was authentic, not only intact.
       - **netvm refusal:** a qube with netvm `fw-net` is refused before lock, boot or attach (rc 1).
       - **Relay witness, found on the run-2 log volume:** during the install window the installer (`setup`) and
         the Click-to-Run service did try the network, and the relay refused every attempt. Every request it
         passed went to Windows Update hosts. The install completed from `D:` regardless.
       - **`PIDKEY` through a key file** (public KMS client key as the test key): the key went in, but setup left
         it in plaintext in two places on `C:`:
         - the Click-to-Run value `HKLM\SOFTWARE\Microsoft\Office\ClickToRun\Scenario\INSTALL\ProductKeys`,
           which `BUILTIN\Users` and `ALL APPLICATION PACKAGES` can read;
         - setup's own log in `C:\Windows\Temp`.

         Every AppVM would inherit both. Deleting them changed neither the licence nor Word. The command's
         cleanup step now removes both and the work folder. A log the Click-to-Run service holds open is read
         and must contain no key-shaped string; that check found the key in a held copy of the real setup log
         (run 4d). After cleanup and a reboot (run 4d), the key was absent from full `HKLM` and `HKU` exports
         and from every file on `C:` written since the key was pushed, each read as raw bytes in ASCII and
         UTF-16LE. The remaining files with it were Office's own binaries, which ship the public KMS client key
         (a purchased key cannot be in them), and the `Windows PowerShell` event log, from my probes (below).
         Before cleanup the `PowerShell/Operational` log also had it, and that hit was gone after the reboot.
         Run 4e repeated the keyed install on a TemplateVM, with no probe taking the key on a command line:
         - Both PowerShell logs were read record by record before cleanup and after it, and neither held the key.
           The Operational log wraps within one boot, which is why run 4d's hit there was gone, but it held
           the whole install window.
         - After cleanup the census found only the Office binaries again. The `HKLM`/`HKU` exports and ten
           hives saved with `reg save` (SOFTWARE, SYSTEM, SAM, SECURITY and six user hives, read as raw bytes,
           so binary values count too) held nothing. An AppVM of that template gave the same result.
         - Deleted data (runs 4f and 4g): all 85 GB of the AppVM's raw `C:` volume was read end to end, twice.
           That covers freed clusters, registry hive slack and logs, and the pagefile.
           - ASCII (the config and the key file were written as ASCII): no copy.
           - UTF-16 (the setup log and the registry value): one copy. NTFS says its cluster belongs to
             `OfficeClickToRun.exe`, the one Office binary stored uncompressed.
           - The other five binaries are NTFS-compressed, so their copies are not visible raw.

           So the deleted setup log, config, key file and registry value left no remnant. The only limit is
           data stored compressed, and `C:\Windows\Temp` is not.
         - Not covered by the file census: eight in-use files (the BITS and Windows Update databases, catroot2)
           and files written before the push.
         - A key on a PowerShell command line is logged in full by the `Windows PowerShell` event log
           (events 400/403/600). My own probes did that in run 4d. The command takes a key file and never does.
       - **AppVM inheritance:** an AppVM of the template has Office and Word. Which grace timer it gets depends
         on the key and on whether Office ever ran in the template:
         - With a key file (run 4e: the owner's route, but measured with the public KMS client key), setup
           installs the licence, and its 30-day timer starts at setup. Every AppVM shares that one wall-clock
           timer: 43193, 43188, 43183 and 43182 minutes across two AppVM boots, read before and after Word
           started. A purchased key's licence and grace are not measured.
         - With no `PIDKEY`, setup installs **no licence**. It appears, with its 30-day grace, at the first Office
           launch (runs 6c and 8). The command's own status read does not create it.
         - Template where Word ran once (run 5): every AppVM shares that one timer, on wall-clock time; the AppVM's
           fresh `C:` does not restart it, so every AppVM expires with the template.
         - Keyless template where Office never ran (run 8): each AppVM boot starts with no licence and gets a fresh
           43200 minutes at its first Word launch. Measured on two keyless boots six minutes apart. That is still
           the unactivated KMS client in grace, not an activation.
       - **Rearm:** `OSPPREARM.EXE` as SYSTEM reported success, and `slmgr /rearm-app` with Office's application ID
         completed (`SkipRearm` is 0). Neither reset the running grace, by marker-checked AppVM reads. The rearm
         count read 3 after both. A never-rearmed template (a rebuilt, keyed install of the same Office build,
         run 4f) also reads 3, so neither rearm appears to have used one. That contradicts Learn's "Resets the grace timer to 30 days". Learn
         describes rearming before the timer has started; on a keyless install that point has no licence to
         rearm ("There was an error when trying to rearm Office", run 6c).
     - **Offline update (run 7 English, run 7de German):** the same command run with an image of the next build
       moved an installed 16.0.17932.21140 to 16.0.17932.21216 (173 s English, 161 s German), netless, setup rc 0
       both times; on German the 21216 image's full-file SHA-256 was the same before and after its read-only
       attach. Keyless installs; Word was not started and no licence was read after the update. So updating is
       "stage the new build on Linux, run the command again"; whether a key and an activation survive an update
       is not measured.
     - Not exercised: a dom0-driven form.
  - **No tool text anywhere (owner 2026-12-10: «no "dictionaries" anywhere»).** ospp.vbs and slmgr print
    sentences that are, or may be, translated; every licence fact is read from `SoftwareLicensingProduct`
    (Office row as above) as numbers: `LicenseStatus` (0 unlicensed, 1 licensed, 2 OOB grace, 3 OOT grace,
    4 non-genuine, 5 notification, 6 extended grace), `GracePeriodRemaining` (minutes), `RemainingAppReArmCount`,
    `RemainingSkuReArmCount`, `ProductKeyChannel`, `OfflineInstallationId`. MEASURED 2026-12-10 on the keyed
    German AppVM: status 2, grace 42917 then 42916 then 42912 minutes across reads, rearm 3 and 3, the ID present
    (63 characters). The install command's -Status prints these as `LIC` lines.
  3. Read the installation ID as SYSTEM over qrexec: `OfflineInstallationId` of the Office row. MEASURED present
     with the public KMS client key, netless, as SYSTEM (ospp.vbs /dinstid printed nothing for the same licence;
     it is no longer used). The MAK case, the one the portal needs, waits for a real key.
  4. Human step: the Product Activation Portal (CAPTCHA, sign-in, choose the product, enter the installation ID,
     receive the confirmation ID). Whether it also asks for the key was not read.
  5. Apply it as SYSTEM over qrexec: `SoftwareLicensingProduct.DepositOfflineConfirmationId(<installation ID>,
     <confirmation ID>)` on the Office row, judged by the method's return code and then `LicenseStatus` = 1.
     FROM DOCS, NOT RUN. The carrier is a qrexec argument, or a `vm-config.*` feature (measured as a string
     carrier, 2026-12-08).
  - The only human steps are the portal's: copying the installation ID in and the confirmation ID out.
  - Office updates for LTSC: the relay refuses Office's updater, as built. The offline route is MEASURED (run 7
    above): a new image and the same command.
  - The install command changed on 2026-12-10 after its last KEYED run (4e): licence block, invariant date parse,
    task registered by SID. Measured since only keyless (run 7de). Its first keyed run uses the public KMS client
    key, never the owner's key.
    - MEASURED 2026-12-11 (run 9, `win11de-lt8`, a fresh German TemplateVM from the golden by quick-upgrade,
      netless, headless): keyed with the public KMS client key through a key file, `RESULT DONE setup_rc=0
      winword=True` in 195 s; cleanup `work_left=False productkeys_left=False keylike_left=0`; the install task
      deletes the key file itself. Census after a reboot (window from before the clone): 9163 files, 6 hits, all
      Office binaries (UTF-16, the shipped KMS client key); `HKLM`/`HKU` exports and ten hives 0. Licence row:
      status 2, grace 43198 min, rearm 3/3, installation ID present (63). Same result as run 4e.
      `install-evidence.ps1` over the install window (guest time 00:37:00-00:42:30Z): the update relay logged 35
      lines, 21 DENY, 0 ALLOW, 0 CONN - `setup` (pid 4244, the install's own process) and `OfficeClickToRun`
      tried the network and every attempt was refused, as in run 2; the install completed from `D:` regardless.
      (The probe's first run printed 0: its time filter's anchor missed the `[` that starts every relay line. Fixed
      and rerun; the host-side read of the log volume gave the same 35.) Click-to-Run's own log has 16
      `TransportRetry::CreateTransportForRangeDownload` / `Transport2` telemetry lines (the probe truncates them
      before the transport type). Cleanup removed 6 setup logs; 2 held by the service stay, each read with 0
      key-like strings.
    - Census window: a `-SinceUtc` taken from the host's clock at the key push gave 434 candidates and missed the
      six Office binaries the wider window hits (census 2, not a measurement). The window came from the management
      qube's clock, and that clock was the wrong one: at 00:58Z it read 142 s AHEAD of the ClockVM
      (`qubes.GetDate`); the guest's clock matched the ClockVM on the census boots. Start the window before the
      first guest write by a margin larger than any skew - here, before the clone.
  - Preconditions before a run:
    - The listing's product name: the year (2021 or 2024) decides the bundle, the edition the product ID.
    - A fresh template from the golden by the short cycle. `win11de-off1` carries the owner's work sign-in, and
      both Office templates hold the Microsoft 365 product.
    - Free space on `/home` (5.7 GB before; the last bundle was 4.17 GB).
    - Language `en-us` set explicitly, plus the US keyboard layout. With `MatchOS` the German golden gave German
      Word.
  - Read on Learn (Deploy Office LTSC 2024, 2026-12-09): channel `PerpetualVL2024` (`PerpetualVL2021` for 2021)
    is required; product IDs `ProPlus2024Volume` / `Standard2024Volume`; `PIDKEY` takes the MAK; one download holds
    every volume product of that year.
  - Unverified links: the installation ID of a MAK-keyed Office on a netless template (with the public KMS
    client key `OfflineInstallationId` is present, measured 2026-12-10); what the portal asks for, and whether it
    accepts a resold key.
  - The key is a credential. It stays out of logs, plans and result files. Every AppVM inherits `C:`, so after
    the install the command removes from it the configuration file, the key file, setup's logs and the
    Click-to-Run `ProductKeys` value (measured above). How the key file reaches the template is an owner
    decision; the runs pushed it with `qvm-copy-to-vm`.
- **3. The periodic recheck.**
  - **How many activations a key has:** no published figure. "Each MAK has a preset number of activations, which
    are based on a percentage of the count of licenses the organization purchases" (Learn, plan for volume
    activation); every activation counts against it (Learn, MAK page). More are requested from Microsoft
    (Microsoft Support, volume editions page; the Product Activation Portal lists a key-limit increase) or through
    the CSP partner (search summary of a Microsoft Q&A, not read). Per-device licensing is from search summaries
    and reseller pages. If AppVMs fall out of tolerance (P5), every AppVM boot would draw on this count, because
    `C:` reverts (INFERRED; only a community answer says a hardware change counts). On a resold key the pool is
    shared with unknown buyers, so what is left cannot be known from the key.
  - **MAK: none.** Activation is one-time and perpetual. It is redone only after a "significant" hardware change
    (Learn). The open risk is P5's: an AppVM differs from its template in SMBIOS UUID and serial, so it may count
    as changed hardware. Then every AppVM boot would need activation again, because `C:` reverts. For MAK Office LTSC
    the owner's hand check (2026-12-16) shows it does not; Windows itself is not measured.
  - **KMS: every 7 days, valid 180, then 30 days out of tolerance, then unlicensed (Learn).**
    - It is RPC on TCP 1688, so the HTTP relay cannot carry it. The qrexec TCP-forward route of section 3's KMS
      bullet applies (a security-model change, owner decision).
    - The KMS host needs a host key, and activates Office clients only once it counts 5 distinct machines in 30
      days (Learn).
    - AppVMs of one template share one machine ID (section 3), so they count as one.

## 4. Adjustments to the product (our code)

1. **`set-autologon.ps1` / the installer:** pass and keep the domain (A2); add the 1311 "no logon server" cause (A12).
2. **`ensure-autologon.ps1:379`:** include `S-1-12-1-*` in the ProfileList repair (A9). Low consequence.
2b. **A16, the account in the AppVM:** arm autologon at boot from a per-AppVM source that survives the revert
   (section 2.4). Owner decision 1b; needs a hook earlier than the guard task (section 2.4).
3. **Documentation, no code:**
   - Microsoft 365 SCA with `SCLCacheOverride` to a Q: folder;
   - both account placements of section 2.4, with what each keeps across a reboot. An app sign-in in the
     template reaches only AppVMs created after it; a Microsoft 365 licence token is kept per AppVM by SCA;
   - the directory user signs in once before the template is made;
   - evaluation media are never a template base.
4. **Optional, OWNER-DECISION:** a boot notice to dom0 before an evaluation licence's monitor ends the session, in
   the shape of the ADR-windows 13 notice.

## 5. Owner decisions, in order of consequence

1. **A11 - a directory password becomes a credential stored in every AppVM of a template.** This is an
   isolation trade-off.
   - 1b, for the account in the AppVM (section 2.4): change A16 stores that AppVM's own password on its `Q:`
     (or hands it over through qubesdb). Without A16, that account is typed in at every boot.
2. **A1 - account names dom0 refuses.** Accept that such accounts cannot start apps from dom0's menu, or change
   ADR-windows 16 decision 0 (the strict exact match, owner 2026-11-23).
3. **A8 - `PromptOnSecureDesktop`.** Ask directories for an exemption, or change ADR-uac 1.3's unconditional
   re-assert.
4. **A10 - `DisablePasswordChange` on domain templates**, against Microsoft's baseline.
5. **Template activation:**
   - **OWNER DECIDED 2026-12-09: «yes we want relay to carry activation requests when necessary».** The relay is
     to carry activation traffic; how is still open, per route:
     - Reading (mine, for the owner to correct): Microsoft 365 licence calls are activation requests and are
       covered. Installs and updates (`setup.exe`, winget) are not activation and stay refused. The order against
       passing Windows' general connectivity probe (2026-12-08) still stands.
     - The decision alone unblocks nothing for Windows and MAK, because the relay never sees the request.
     - Windows (measured, U2 and P6) and volume Office (INFERRED, same licensing client): the client gives up
       before it reaches the relay. The update pass would carry the installation-ID exchange itself. The open
       part is the request: whether VAMT's PowerShell module runs in the template from the pass's process (does it
       need SQL Server, can it read the local machine, does its request honour a proxy). If it does, only the
       host is added and no undocumented format is needed. Testing needs a real MAK.
     - Microsoft 365 Office: the relay refuses Office's own callers (measured, section 3.1 notes). Carrying their
       licence calls means admitting those processes (`OfficeClickToRun`, `OLicenseHeartbeat`, the user-session
       sign-in) and the licensing and sign-in hosts. This is wider than activation by the pass.
     - KMS: not HTTP, so not the relay (the qrexec forward below).
   - reuse the updater path (section 3: the update pass activates from its own process; activation hosts added;
     ADR-updater 18 amended). U2 and P6 (2026-12-08) show it does not work as built: with no network
     adapter, and again with an adapter whose traffic is all dropped, the licensing client never reaches the
     relay (section 3, item 2);
   - whether AppVMs keep the template's activation at all is P5, and it decides between these routes: if they
     fall out of tolerance, the choices are a carried dom0 patch for the SMBIOS UUID, activation per AppVM with a
     route, or living with an unactivated AppVM;
   - otherwise, offline ID exchange, automated by a helper script (owner, 2026-12-08: «offline id exchange may
     be automated by a helper script»). dom0 carries the guest's `slmgr /dti` installation ID out and delivers
     the confirmation ID to `slmgr /atp`. The helper obtains the confirmation ID from Microsoft outside the
     guest. How it does that is still open: VAMT proxy activation is the documented machine route (it reads the
     target over WMI; section 3.2). The manual route is no longer the phone but the Product Activation Portal,
     which needs a person (CAPTCHA and sign-in; section 3.2). A confirmation ID is bound to the machine's hardware
     fingerprint, and "reapplying the same CID conserves the remaining activations on the key" (Learn, VAMT local
     reactivation). So if AppVMs fall out of tolerance, one confirmation ID per AppVM, kept outside the guest and
     reapplied at each boot, would spend one activation per AppVM, not one per boot (INFERRED: the page is about
     reinstalls on unchanged hardware). One-time: retail, MAK and keyed ESU. Guest side measured 2026-12-08 on the template with no
     network adapter: `slmgr /dti` gave an installation ID in 0.4 s. `slmgr /atp` with a bogus confirmation ID
     failed in 0.4 s with `0xC004F04D` ("the IID or the CID is invalid"), not the network error: the
     `0x800704CF` failure does not occur on this route. A real confirmation ID was not tried: the generic key
     cannot get one;
   - KMS, with the KMS host address given by a qube feature (owner, 2026-12-08: «kms is doable (can make
     qvm-feature to set kms server address)»). The guest applies it with `slmgr /skms <address>`. The carrier is a
     `vm-config.*` feature. Qubes exports each `vm-config.<name>` to qubesdb as `/vm-config/<name>` with its
     string value, at start and on every change. This is from qubes-core-admin `qubes/ext/vm_config.py`, read on
     `main`; the file is also present on the R4.2 and R4.3 branches. Names are limited to 52 bytes; value length
     and characters were not checked. `service.*` features carry only on/off. Measured 2026-12-08 on this rig's
     template: a `vm-config.kms-server` value set before boot was read in the guest with `Get-QubesDbValue`
     (`guest/qubesdb-read.ps1`), and a new value set while it ran was read back too. Both were `host:port`
     strings. The export loops over the qube's own features only (`vm.features.items()`), so an AppVM sees only
     a value set on itself, not its template's. An address the template applied with `slmgr /skms` would still
     carry into AppVMs on C: (INFERRED). This route renews every 7 days. The transport in a template is still open: a
     template has no netvm, so it needs the qrexec forward in section 3's KMS bullet. An AppVM with a netvm can
     reach the address directly;
   - E3/E5 subscription activation is the problem route: the template's session is not inherited by AppVMs (the
     subscription line in section 3);
   - or activation in the AppVM only.
6. **Test material:** a retail or MAK key, a KMS host, a tenant. The cheapest tenant read from a primary source is
   the 30-day Intune trial, which needs a name and a phone number. These are the owner's to supply.
7. **Keeping one AppVM's machine-side state across the revert** (section 2.4): the one design item behind every
   BLOCKED AS BUILT cell of the account-in-the-AppVM column. Not designed; a junction is ruled out.
8. **If the update pass activates (decision 5; blocked as built until a route reaches the relay):** whether it activates on its own whenever the template is
   unactivated, or only when dom0 asks for it.

## 6. PROPOSED ADR amendments (text for the owner to confirm; none is written yet)

Design changes only. Script defects are in section 4. Rows that need a measurement first are in sections 2 and 7.

- **ADR-windows 10, Cost line.**
  - Now: "Managed, domain-joined and Windows-Hello images cannot be armed this way (deferred, task #31)."
  - Proposed only once change A2 has landed and rung 3 has passed; until then the Cost line stays as it is.
    Text: "A domain account with a password is armed this way (`set-autologon.ps1 -Domain`). An Entra
    password account is armed only where a network exists at every boot. An account that signs in only with a
    gesture (Hello, FIDO2, smart card), or under a logon banner or an EAS password policy, cannot be armed."
- **ADR-windows 10, new decision 7, plus ADR-windows 1.** Conditional on rung 0 showing that the 25H2 windowed
  desktop displays the sign-in screen. Proposed: "For an account that cannot be armed, the
  supported sign-in path is the windowed desktop (ADR-windows 4-5), where the sign-in screen is shown in the
  bounded window." ADR-windows 1's sentence "A guest that reaches a visible sign-in screen is a misconfiguration
  to fix with autologon (10)" would change in the same edit, to "... in seamless mode is a misconfiguration
  ...".
- **ADR-windows 10, decision 2, a cost note.** Proposed: "For a directory account the stored secret is a network
  credential present in every AppVM of the template." This is to be written only after owner decision 1.
- **ADR-windows 16, decision 0.** Only if owner decision 2 changes it. Otherwise add one sentence: "A Windows
  account whose name contains characters dom0's `default_user` refuses (anything outside ASCII letters, digits and
  `_-+,.`) cannot be named; app menu entries start nothing in such a qube."
- **ADR-uac 1.3.** Only if owner decision 3 changes it. One option: re-assert only where no policy (GPO/MDM)
  sets the value, and warn when one does.
- **ADR-updater 18.** Only if owner decision 5 reuses the updater path. Proposed addition to decision 2: "The
  update pass activates the template itself, from its own registered process, and the activation hosts are on the
  host list. No licensing process of Windows is admitted. In an AppVM the path is gone, as for updates."
  Conditional on probe U2, which failed as built (2026-12-08, section 3 item 2). Not proposed until a route that
  reaches the relay is measured. The direction is the owner's (2026-12-09, decision 5); the wording waits for the
  measured route.

## 7. Tests, cheapest first

Subjects:
- **Standalone rungs** (0, 1a, 1b, 2, P1-P4, T3, T4): a churn guest built by the short-cycle harness
  (`mgmt/harness/quick-upgrade.sh <release-iso> <subject> win11r`; the OS argument names the golden as
  `<os>-qwt`, so `win11r` selects the retail golden, `quick-upgrade.sh:81,92`). It is recreated from the golden on
  every run and takes the golden's class (`quick-upgrade.sh:461-467`). From the English retail golden that is a
  StandaloneVM (`qvm-prefs ... klass`), so its root persists across reboots.
- **Template rungs** (1c, 1d, 3b, 4, P5, P6, P7, U2, U3, T2 - T2 on one of the AppVMs, with the testbed netvm): a throwaway template plus AppVMs made from such a subject with
  `mgmt/clone-to-template.sh`, which creates, tags and copies them. That is a heavy path, gated by the
  committed-procedure rule. The short-cycle alternative builds one subject of the golden's class
  (`quick-upgrade.sh:81,466`). From the German golden, a TemplateVM, that subject is a template, and its AppVMs
  must still be created and tagged. The heavy path is needed only for an English template.
- **The mode switch:** `printf 'FULLSCREEN' | qrexec-client-vm <subject> qubes.SetGuiMode` selects the windowed
  (non-seamless) desktop. It does not set `service.gui-fullscreen`, which is never set. Window 0, the guest's whole
  desktop, then appears on the owner's screen (ADR-windows 5), so the owner is told before any switch.
  `SEAMLESS` switches back.

Never a golden. One Windows guest at a time.

**How a persistence check is done.** A guest restart is a full qube stop (a Qubes HVM is `on_reboot=destroy`,
`docs/ADR-updater.md:293`), so every reboot of an AppVM resets `C:`; start it again with `qvm-start`. A check:
- writes a fresh value in the session under test, one the template cannot already hold (a new token, a new
  file, a time);
- shuts the qube down and starts it, twice (the second start shows the state is not a one-boot leftover);
- reads the value back, and reads the template's copy too, so a value that only looks persistent because the
  template already had it is caught;
- is repeated in an AppVM created BEFORE the template change and one created AFTER, because `Q:` is copied
  from the template only at creation.

"Here" means a step runs from the dev qube; "hands" means the owner's keyboard in the guest's window. Before any
hands step, the dev qube first takes a screenshot of the guest (`tools/qtest shot`), reads it, and says what the
owner will see. Typing at a sign-in screen is by hand unless the owner has installed `local.WinSendKey`
(`dom0/18-install-input-service.sh`: letters, digits and space only, no Enter).

**Rung 0 - local account, password typed at the sign-in screen. No tenant, no DC, no network. ~15 min.
NEEDS-MEASUREMENT on 25H2.**

The premise is a record from 2026-08-28: the sign-in screen appears in the windowed desktop, and a sign-out parks
the guest at LogonUI because "logging the session off does NOT re-fire autologon (no ForceAutoLogon)"
(`findings/autologon.md`). That record predates the 25H2 capture path. On 25H2 the windowed desktop is filled by a
desktop duplication created when the window is entered (ADR-capture 33; notice `desktop-window-refused`).
ADR-capture 33 lists among its OWED evidence "10 non-seamless entries each with a pixel receipt ..., one of them
asked from the sign-in screen", so it has not been established that this engine shows the secure sign-in
desktop. Rung 0 measures that first.

Setup (here):
1. Build the subject.
2. Give the account a password with `tools/qtest run "net user <user> <pw>"` (qubes.VMShell runs as SYSTEM).
   Then re-arm with `set-autologon.ps1 -User <user> -Password <pw>`.
3. Switch to the windowed desktop:
   `printf 'FULLSCREEN' | qrexec-client-vm <subject> qubes.SetGuiMode`
   (the call form is read at `mgmt/harness/nonseamless-cycles.sh:49`; the policy allows it on tagged guests).
4. Sign the console session out: `tools/qtest run "logoff <console session id>"`, with the id from
   `tools/qtest run "query session"`. The `net user`, `query session` and `logoff` command lines are written from
  Windows documentation and have not been exercised on this rig.
5. Take a screenshot and read it: the sign-in screen must be in the window before the owner is asked to act.

Hands: type the password in the window.

Pass:
- `Win32_ComputerSystem.UserName` is set;
- an app started from dom0's menu appears;
- a window shows in pixels.

Then repeat the sign-out in seamless mode, to record what a user sees: an empty qube, then the "Guest waiting at
the sign-in or lock screen" notice (expected).

Recovery: a clean shutdown and start (`qvm-shutdown`, then `qvm-start`); a kill is not part of the rung. The
boot guard writes `AutoAdminLogon=1` back (`ensure-autologon.ps1:97-103`) and ADR-windows 10.3 re-asserts the
arming, so the next boot should sign in by itself. This is inferred; if it does not, the subject is discarded.

Also read the session user name after typing the account name in a different letter case (A1, case-sensitivity).

**Rung 1 - Windows Hello PIN on a local account. ~30 min.** The account needs a password first (rung 0, step 2).
Microsoft documents how a directory Hello key is stored without a TPM; nothing read says how a local account's PIN
is stored, which is one of the things this rung measures. Hands: Settings > Accounts > Sign-in options > PIN.
Then:
- (a) lock and unlock with the PIN in the window. The lock is `rundll32 user32.dll,LockWorkStation`, run IN the
  user's session: a one-line script sent with `tools/qtest pushrun <script.ps1>`, which needs a session. A SYSTEM
  `qtest run` cannot lock another session.
- (b) cold boot with autologon armed, and confirm autologon still fires with a PIN present;
- (c) set a PIN in an AppVM, restart it, and check whether the PIN is still there (expected gone);
- (d) set a PIN in a template clone, then check a new AppVM (expected present, same PIN).

Readings: a screenshot of the sign-in options, and `Win32_ComputerSystem.UserName`. `dsregcmd /status` (`NgcSet`)
and event 300 `ATT_SOFT` are documented for directory Hello keys; on a local account they are unverified.

1(a) depends on rung 0's first measurement: the lock screen is a secure desktop too (`notifytexts.h:105`), so if
the 25H2 windowed desktop cannot show the sign-in screen, it cannot show the lock screen either. Also not settled:
whether the windowed desktop is up while the console sits at the BOOT sign-in screen with no user. Boot-time
sign-in stays NEEDS-MEASUREMENT.

**Rung 2 - local policy standing in for directory policy. ~60 min, here.**
- Settings, in this order: `PromptOnSecureDesktop=1`, an inactivity lock, `UseWUServer=1`, and LAST a logon
  banner.
- Expected: UAC prompts become invisible in seamless mode until the agent re-asserts; the idle lock darkens a
  seamless guest; the banner stops autologon (A4). The banner leaves the subject with no session, so it is the
  rung's final step and the subject is discarded after it.

**Probes P1-P7, U2, U3 (no directory, here unless noted; P7 is listed with rung 3b):**
- **P1:** a local STANDARD account named other than `user`, with the subject's dom0 `default_user` set to that
  name (`qvm-prefs <subject> default_user <name>`) (A1, A15). Exercises the name mapping, a non-admin UAC
  session and the profile on Q: in one boot.
- **P2:** firmware facts in a guest: `Get-Tpm`, `Confirm-SecureBootUEFI`,
  `(Get-CimInstance Win32_ComputerSystemProduct).UUID` against `qvm-prefs <vm> uuid`, BIOS serial.
- **P3:** the ProfileList split. Delete one profile's ProfileList entry, keep its folder, cold boot, and read what
  Windows makes (A9). 15 min.
- **P4:** a stale directory password. Count failed logons on the DC per boot (needs rung 3). 20 min.
- **P5 (activation T0), the decisive activation reading:** needs an ACTIVATED template, so the owner's key (decision
  6). On the template and on two AppVMs of it (matched `vcpus` and `memory`, no netvm), read Security-SPP event
  1003, `SoftwareLicensingProduct.LicenseStatus`, `slmgr /dlv` and `/xpr`, the CMID, UUID, BIOS serial, MAC and
  `MachineGuid`. Without a key it shows only the identifiers, not whether activation survives.
- **P6 (activation T1, U1 in the research note):** the binaries show WinHTTP and the template's proxy points at the
  relay. Whether the client falls back to that proxy under a service account is still inferred (research note
  U4); a refused-peer line in the relay log settles the process, the account and the proxy at once. On an
  unactivated template clone, log on and read the relay's refused-peer line for automatic activation (`slui.exe`
  or a COM surrogate). Also record Security-SPP events and a positive control (a non-update process refused). No
  licence needed.
- **U2 (activation from the pass):** on the same clone, call `SLActivateProduct` once from a LocalSystem process,
  with the relay's address as its proxy. Read the relay log for the peer image. An activation-server error
  (`0xC004C...`) instead of a network one (`0x80072E..`) shows the request arrived. No licence needed.
- **U3 (the hosts one activation uses):** as P6, plus `slmgr /ato`; list the hosts in the relay log. Each refused
  host hides the ones after it, so expect two or three passes. The success path needs a real key (owner decision
  6).
- **T3:** install the public GVLK on a throwaway clone; read the state, event timestamps against NIC-up, and the
  2-hour retry; `slmgr /rearm` in a standalone clone and in an AppVM.
- **T4:** Security-SPP event times against the boot clock-sync line.
- **T2:** `slmgr /ato` on an AppVM clone with the testbed netvm. This presents the clone's installed key to
  Microsoft from a new UUID, so it is the owner's step.

**Run 2026-12-08, here, no key, tenant or hands** (subjects built by quick-upgrade with 4.3.50: `win11r-mga`, a
StandaloneVM from the retail golden; `win11de-mgt`, a TemplateVM from the German golden; both halted afterwards,
discard-only).
- P1: WORKS for autologon and agent start (row A15).
- P2: UUID and serial per qube, measured (section 1).
- P3: a new empty profile `user.<COMPUTERNAME>` (row A9).
- P6 and U2: no licensing traffic reaches the relay (section 3, item 2). Rerun on the template with a network
  adapter behind a drop-all firewall: the same `0x800704CF` and no relay line. The relay log was proven live by a
  refused `curl.exe` request. The logon user had changed since P1, so the slui reading is not a like-for-like
  repeat.
- Offline exchange and KMS, guest side, on the template with no adapter: an installation ID in 0.4 s; a bogus
  confirmation ID rejected as invalid (`0xC004F04D`); a volume-key `slmgr /ato` connected to a loopback 1688
  listener in 1.1 s (decision 5, section 3 KMS bullet). The template now carries the volume key and the
  loopback KMS address, so it is no longer comparable with the earlier runs.
- KMS address carrier: a `vm-config.kms-server` feature was read in the guest from qubesdb at boot and again
  after a change while running (decision 5).
- U3: not run (an online `slmgr /ato` with a retail key not called); predicted the same, since nothing from a
  licensing caller arrived.
- T4: `xenagent_9_1_0_0.exe` steps the clock by 0.4-1 s at each boot, 2-3 s before sppsvc starts. The timing was
  measured on both subjects, the writer on the template only. Every step was under a second, so no boot tested activation under a wrong clock.
- Both goldens carry the generic Pro install key `...3V66T`: Notification state, reason `0xC004F034`,
  rearm count 1001.
- Not run: T3, rung 2, the AppVM half of P5. P5 needs a key: without one it shows only the identifiers, and P2
  already gives those.

**Rung 3 - domain account on a Samba AD DC in a Linux qube. ~2-3 h plus 1-2 h to build the DC.**
- The DC qube is the Windows qube's own netvm (`provides_network`), so no rule inside the testbed netvm is needed;
  its accept rules go in its own `/rw/config/qubes-firewall-user-script`.
- First measured step: DNS. The guest is given `/qubes-primary-dns` from qubesdb (ADR-network 4). Whether a DC
  netvm's resolver answers there must be shown before any join.
- Then: is Windows 11 25H2 accepted by Samba as a member (Samba's wiki lists Windows 10)? Join. First domain
  sign-in by hand in the window. Then `set-autologon.ps1 -Domain` (after A2), a cached sign-in with the DC down,
  and a convenience PIN by local policy (`AllowDomainPINLogon=1`).

Rung 3 cannot show Hello for Business.

**Rung 3b - account in the AppVM (section 2.4). Needs rung 3's DC, plus a template made from rung 3's joined
standalone.**
- In an AppVM of that template, a second domain user signs in by hand in the window. Reboot with the DC
  reachable, then with it down. Read whether that user can sign in, whether its `Q:` profile persisted, and the
  mismatch error with the AppVM's `default_user` set to that user.
- Then the same with change A16, if it is built: does a per-AppVM arming source sign that user in at boot?

- **P7-Office (consumer Microsoft 365; section 3.1's two goals; the owner signs in twice, about 20 min of the
  owner's time):**
  - **Prepared first:**
    - an offline Office bundle;
    - two templates with Office installed offline and updates turned off. Each is built by the short upgrade
      cycle from the same golden. A bare `qvm-clone` is refused here (it copies volumes before the tag exists),
      and the create-tag-copy script is a gated heavy path, so "clone 1" and "clone 2" below name those two
      builds;
    - a read-only state probe. It prints file names, sizes, hashes and dates; licence dates; the IDs of rows 5-7;
      vnextdiag's list; and the files on C: outside the profiles that changed since boot. It never prints licence
      bodies, tickets or vault contents.
  - **Prepared (2026-12-09):** the bundle, both templates with Office, the probe, and arm 3's AppVM, started once.
  - **Arm 0, no account (DONE 2026-12-09, on an AppVM of another netless template):** a machine-side device
    identity is minted with no sign-in. It changed on both boots measured; the user side did not (section 3.1, goal B).
  - **Arm 0b, seeded-template control, no account (DONE 2026-12-09):** clone 1 online twice, then a throwaway
    AppVM of it booted three times. The identity holds on the template and churns in the AppVM (section 3.1,
    goal B, control).
  - **Arms 1 and 2 DONE 2026-12-09 - goal A WORKS, on the Business route (results below the arm list).**
  - **Arm 1, on the template, the baseline (owner sign-in 1):**
    - Clone 1 gets a netvm for the test. The owner signs in to Word in its window.
    - Probe, shut down and start twice, probe again.
    - Nothing reverts here, so a failure here belongs to Office on this HVM, not to the AppVM model.
  - **Arm 2, inherited (goal A as built):**
    - After clone 1 halts, two AppVMs are created fresh from it. Each boot is marked to rule out the template's
      previous root.
    - Each boots twice with a netvm and once with none (does the licence open offline on other hardware?).
    - Readings: the probe, and Word's Account page. The owner reads the account's device list.
  - **Arm 3, in the AppVM (goal B; owner sign-in 2):**
    - An AppVM of clone 2, never signed in, with a netvm. The owner signs in to Word.
    - Probe, shut down and start twice, probe again; Word's Account page.
  - **Pass:** Word opens licensed with no prompt (Account page and vnextdiag agree). The probe shows the device ID
    stable across boots or names what changed.
  - The Office update gap this placement raises is in the notes under the licence table.
  - **Results, arms 1 and 2 (MEASURED 2026-12-09; owner's eye on Word plus the probe):**
    - **The account was a work account** (Microsoft 365 Business), not a consumer one. Office took the Business
      subscription licence over the consumer product it was installed as. The consumer route is still unmeasured.
      The default sign-in also registered the template with the organisation's directory (a workplace
      registration, stored in the user profile).
    - **Template:** licensed after the sign-in, and held across restarts. Each online start of Word re-issues the
      licence (valid three months from issue). Offline it opens licensed and editable. Condition: the relay's
      proxy settings were removed on the template and its netvm was direct. As shipped, the relay refuses
      Office's callers.
    - **Where the profile lives:** `C:\Users` is a link to `Q:\Users`. Each AppVM gets its own copy of the
      sign-in, licence and registration when it is created, and keeps it. A template going offline does not
      touch AppVMs that already exist. Only AppVMs created later start from its frozen copy.
    - **AppVMs created after the sign-in (two):**
      - Online, both opened Word licensed with no new sign-in, including one whose first start was offline.
      - The first online start of Word discards the template's licence and writes none. The next online boot
        writes the AppVM's own licence, about 40 seconds after Word starts.
      - Offline, an AppVM opens licensed only once it holds a licence issued on it. Before that, offline shows a
        sign-in window. The template's copied licence is not enough.
      - Two AppVMs using one copied sign-in did not disturb each other or the template: all three re-issued
        their licences afterwards.
      - The AppVM side needs no relay change: an AppVM's proxy is cleared at boot as shipped.
    - **Inferred:** each AppVM activates itself with the copied sign-in, so the subscription's limit on
      installs or devices bounds "every AppVM".
    - **Unmeasured:** AppVMs that existed before the sign-in (expected: they get nothing); how long the frozen
      sign-in can seed new AppVMs (decided by the service); whether relaunching Word in the same boot replaces the
      second boot; why the template's copied licence is refused on a new AppVM.
    - **Arm 3** waits for the owner's decision. Arm 2 already shows an AppVM keeping its own licence across its
      reboots. Arm 3 adds only a sign-in made in the AppVM, part of whose state lies on `C:`.
- **P7 (account in the AppVM, user side):** in an AppVM, sign in to one app (a work account under "Access work
  or school" with a tenant, or a Microsoft account in Edge or the Store without one). Shut down and start twice,
  then read whether the app is still signed in. This tests whether user-side tokens depend on state on `C:`.
  Test it in an AppVM created before the template's sign-in and in one created after.

**Rungs 4-6 - need a tenant (owner decision 6).**
- **Rung 4:** a work account added to the local account in an AppVM (A14).
- **Rung 5:** Entra join on a StandaloneVM, with a Hello for Business PIN (software keys, MFA at enrolment). Read
  `SessionIsNotRemote` and the session user name, and arm with `-Domain AzureAD`. Enrolment takes the screen
  before the desktop; `DisablePostLogonProvisioning` is the policy that avoids it.
- **Rung 5b (Entra-joined template, section 2.4):** needs a tenant; no licence requirement for joining was found
  in what was read, so a free tenant may do (Intune needs the trial). The rig runs one Windows guest at a time,
  so two AppVMs online at once as one device cannot be measured here; they run one after the other. The AppVM
  signs in by typing (depends on rung 0) or by autologon (change A2, plus the network being up at sign-in).
  Entra join a StandaloneVM, sign the user in once, and make it the template.
  1. The yes/no, on the first AppVM boot (with a netvm): sign in, then read `dsregcmd /status`: `AzureAdJoined`,
     `DeviceAuthStatus` (the field that fails when Entra rejects the device key), `AzureAdPrt`. Then open one
     Microsoft 365 web app to see whether single sign-on works.
  2. A second AppVM, then each across two shutdowns: the same fields plus `AzureAdPrtUpdateTime`, and the device
     record in the tenant (one device or several, last activity).
  3. Leave the template unbooted past the token lifetime and boot an AppVM again.
  4. Intune: rung 6's tenant, the same steps, and the MDM certificate's dates across shutdowns.
- **Rung 6:** rung 5 under Intune. A compliance policy requiring a TPM (expected Not Compliant), "Use a hardware
  security device" (expected 0x80090035), and the UAC secure-desktop setting with its refresh.

One 30-day trial covers rungs 4-6.

**Not reachable on this rig:** TPM-backed Hello, on-premises Hello for Business, hybrid join.

## 8. Open gaps (recorded, not researched further)

- The digital-licence store location (`ClipSVC`; the network side is `LicenseManager`).
- What an unactivated Windows 11 visibly restricts.
- Whether a guest with no session serves `qubes.SetGuiMode`.
- Whether `local.WinSendKey` is installed in dom0.
- Whether a numeric PIN signs in without Enter.
- Whether the Microsoft-account "only Windows Hello sign-in" switch turns password autologon off.
- The exact WMI property names for P5 (check against `slmgr.vbs` before scripting).
