# ADR - boot: what may touch the device model in a fresh domain's first minutes

## In plain English

A freshly created Windows qube sometimes freezes in its first minutes. The emulated hardware (QEMU, running in
a helper domain beside the guest) stops answering the guest's disk and device requests, and the guest hangs
waiting for it. We measured the same freeze on a guest with none of our software installed, so the defect
lives below us in the virtualization stack. What we control is how much work we throw at that layer at once.

Two decisions follow. First, during install stages and first boots, our installer and services never release
work all at once: one step at a time, each started only after the previous one is observed to have finished,
never after a fixed number of seconds. Second, the service that lets dom0 run commands inside the guest is
kept stopped during the part of the install that reconfigures devices and drivers. Every incoming command from
dom0 forces two synchronous round trips through the emulated hardware, exactly where the freezes were
recorded. The service is started when that work is done. Installing the Windows Update agent is not device work and comes after
that start (since 4.3.35). On the fully unattended install path it stays stopped
until the stage is about to power off, and is then started only to tell dom0 that our display agent is installed
- not that the command service is. The next boot is our display agent's first, and without that word dom0 would
give it a stand-in display and take it away the moment our agent connects; that hand-over is what killed the
emulated hardware and hung the qube's power-off (amended 2026-11-25).

The cost is a slower install, tens of seconds to about two minutes, and a window during which dom0 cannot talk
to the guest. The owner explicitly rejected making the test harness go quiet for seven minutes instead: that
would have avoided the problem in testing while shipping nothing. The proof that pacing helps is still owed.
The service hold has passed one release gate without a stall, which is consistent with the fix but not proof
of it.

How stage 2 of the install sequences the services (§2):

```mermaid
flowchart TD
    A["msiexec returns"] --> B["Start QdbDaemon<br/>observe RUNNING, then READY (qubesdb answers /name)"]
    B --> C["Device work, one step at a time, each completion observed:<br/>xenvif, xencons, IddCx + emulated-VGA disable, overlays,<br/>PV NIC latch, netvm task, shipping state, UAC policy<br/>(QrexecAgent HELD throughout)"]
    C --> D{"How does the stage end?"}
    D -->|"normal interactive path"| E["QREXEC-RELEASE: start QrexecAgent, observe RUNNING<br/>RESULT records the site and the held seconds"]
    D -->|"Fail / main catch / refused power-off"| E
    D -->|"-Auto -RebootAtEnd, or a qwt-ng create (rule 5a)"| F["Still held at the release site<br/>RESULT = held-past-release"]
    D -->|"qwt-ng create: Fail / main catch"| L["Held to the answer-stick power-off, no gui=1<br/>RESULT = held-to-power-off; still held if the stick report cannot power off"]
    L --> G
    E --> U["Windows Update agent deploy - not device work, so after the release<br/>(it may wait for the previous updater's running scan, with qrexec up)"]
    F --> U
    U -->|"other paths"| G["RESULT written"]
    U -->|"-Auto -RebootAtEnd, or a create that ends OK"| K["Right before the power-off: volatile marker, start QrexecAgent, observe RUNNING;<br/>advertise-tools tells dom0 gui=1 gui-emulated=0 and NOT qrexec<br/>RESULT = gui-only-before-power-off, gui_only_advertise"]
    K --> G
    K -. "no result / rc != 0" .-> J["gui_only_advertise_failed (red)"]
    E -. "release never reaches RUNNING" .-> H["svc_qrexec_start_failed (red)"]
    G -. "non-power-off path, service still held" .-> I["svc_qrexec_never_started (red)"]
```

## The decisions at a glance

| § | decision | status | date |
|---|---|---|---|
| 1 | Work that reaches QEMU or Xen in a fresh domain's first minutes is serialized and paced | ACCEPTED (owner, Jev); the harness half WITHDRAWN (owner); rule 3's §4 amendment withdrawn with §4 (owner) | 2026-10-04, 2026-11-14, 2026-11-18 |
| 2 | The qrexec service opens only after stage 2's device work | ACCEPTED (owner, Jev); amended for 4.3.35: the updater deploy runs after the release | 2026-10-04, 2026-10-06 |
| 3 | Stage 2 switches devices LIVE on a guest that is about to power off | PROPOSED (Jev); NOT BUILT - one measurement decides it | 2026-10-29 |
| 4 | A dom0 call's ring unmap moves out of the console session's first minute | REVERTED (owner); was ACCEPTED (owner), its first version REJECTED (measured) | 2026-11-14, 2026-11-18 |
| 5 | A removal keeps the Xen PV drivers while Xen will unplug the emulated disk | ACCEPTED under Jev's floor, not a verdict; not yet measured on a build | 2026-11-15 |
| 6 | The installer re-arms the PV disk latch before the power-off, so the first post-install boot is on the PV disk (F2) | ACCEPTED (owner); not yet built | 2026-11-26 |

Status words and the section format are defined in `docs/ADR-README.md`.

---

## The decisions in detail

Where the details live:

| record | content |
|---|---|
| `findings/wedge.md` | the stall measurements this file rests on |
| `packaging/setup/Install-QwtImproved.ps1` | stage 2 of the install, where §2 is enforced |
| `mgmt/harness/prime-run.sh` | §2 rule 5's effect on every clean install: no guest call before dom0 registers the agent, and the first registered boot must have started with gui=1, gui-emulated off and no qrexec |
| `mgmt/harness/paced-ab.sh`, `mgmt/harness/stock-ab.sh` | the A/B runs that grade §1 |

## 1. Work that reaches QEMU or Xen in a fresh domain's first minutes is serialized and paced

**Status:** ACCEPTED (owner, Jev), 2026-10-04. The test-harness half of the original decision is WITHDRAWN
(owner, the same day); see below.

**Context.** A fresh domain sometimes stalls in its first minutes. Measured 2026-10-04 (`findings/wedge.md`):
QEMU in the stub domain stops completing the guest's I/O requests. Xen holds a vCPU (`pause_flags=4`, blocked in
Xen) waiting for the device model, while the stub domain sits idle with nothing pending. In the 2026-09-10
captures QEMU itself was stuck: QMP went unanswered, and once its greeting arrived 63 minutes late. The stall
strikes under concentrated activity in a fresh domain's first minutes. A guest with no QWT at all froze the same
way, so the defect is below our code.

The owner observed that "the more we follow quality best practices, the worse the stalls". Jev's explanation
(1.00): our quality changes SYNCHRONIZED and CONCENTRATED the guest's demands on the device model at that
moment. Readiness waits that release everything at once, deterministic fresh-domain transitions, readiness
polling, instrumentation and synchronous cleanup all land together, where the earlier ad hoc code had spread the
same work out by accident. The one change ever measured to help fits this explanation: close+pin serialized
every qrexec call's vchan work on one CPU, and stalls under load went from 17 of 26 to 0 of 26 (Jev 0.74).

**Decision.** In a fresh domain's first minutes - every install stage, every post-install boot, every boot with
an emulated medium - our product never releases work all at once.

1. Anything that reaches the device model or Xen happens ONE THING AT A TIME.
2. Each step starts only when the previous step's completion has been OBSERVED. QWT's services after msiexec
   come up one by one, each after the previous one is running.
3. Pacing means waiting for an observed completion. It never means a fixed sleep (owner: no pauses or timeouts
   as a fix). The 2026-11-14 amendment that allowed §4's ring hold as the one timed deferral is withdrawn with §4
   (owner 2026-11-18): no timed deferral is allowed.

Jev: this rule 0.93; judging changes by their exposure alone 0.07.

**Withdrawn.** The decision originally also said that our test harness makes no guest call in a boot's first
minutes (prime-run `QUIET_BOOT_SECS`, 420 s). The owner withdrew that the same day: "420s? you want me to tell
each install is going to take 7min more because we are afraid to touch it?". A hands-off window is avoidance
that ships nothing; dom0 itself calls into a new qube at once; and in the A/B the window confounded the product
change. The harness keeps touching the guest exactly as the release gate does.

**Cost.** Installs and test runs take longer by the serialization: tens of seconds to about 2 minutes per clean
install. The serialized service start itself measured about 0.3 s.

**Evidence.** Owed. The pre-registered clean-install A/B `mgmt/harness/paced-ab.sh` (CONTROL = today, PACED)
runs 30 installs per arm with a one-sided Fisher test on stall counts, bar p <= 0.05. It started 2026-10-04
11:51Z with the withdrawn harness window still in its PACED arm, so it cannot grade the product change. Jev:
stop it 0.81; run STOCK vs OURS first 0.85 (`mgmt/harness/stock-ab.sh`).

**Open.** The device-model defect itself is outside this repo. It is reported upstream only with the owner's
approval of the exact text.

## 2. The qrexec service opens only after stage 2's device work

**Status:** ACCEPTED (owner, Jev), 2026-10-04.

**Context.** The mechanism, verified in source. Xen 4.19's `p2m_remove_entry` requests a device-model mapcache
invalidate for every page the guest removes from its physmap (`XENMEM_decrease_reservation`, or unmapping a
mapped grant). The vCPU then waits synchronously for QEMU in the stub domain, and QEMU 9.0.2's invalidate
handler runs `bdrv_drain_all` first. Every qrexec call INTO the guest makes the guest map the caller's vchan
ring and both data buffers and unmap them at close, because the service side is the vchan client. The ring is
one page and each buffer is 16 (`VCHAN_BUFFER_SIZE` 65536, `findings/wedge.md`), and xenbus unmaps one page per
hypercall (xenbus/src/xenbus/gnttab.c:771-777), while Xen sends one invalidate per hypercall (xen
arch/x86/hvm/hypercall.c, `mapcache_invalidate` at hypercall exit). That is 33 synchronous QEMU round trips per
call at close, plus the reservation drops at map time (corrected 2026-11-26; this said "two"). The guest's own
outgoing calls and the agent's control channel only GRANT pages and do not pay this.

Four recorded freezes (#3, #5, #6, E18) were each a call into the guest that landed in stage 2, between the
moment QWT's services came up after msiexec and the stage's power-off: the window of the device work. Before
168f72c (2026-09-08) the stage-2 agent usually gave up after 60 s waiting for QubesDB, so that window ran with
no qrexec service at all, and the stall rate jumped after that commit.

Section 1 had declined to hold qrexec back for the stage. On this mechanism the owner chose it ("need the fix
first ... checks a posteriori"). Jev: this shape 0.95 combined; "removes the window for every caller" 0.91; the
top implementation risk is the QubesDB dependency, 0.45, met by rule 1 below. As in §1, there is no
test-harness quiet window: the property is enforced in the product.

**Decision.** In stage 2 of `packaging/setup/Install-QwtImproved.ps1`:

1. Right after msiexec, only QdbDaemon is started, and it is observed RUNNING and then READY (the local qubesdb
   answers `/name`). The device work needs it: the PV NIC priming latch reads the qube class from the live
   qubesdb.
2. QrexecAgent is HELD (`svc_serial_start`: held-for-device-work) through every step that reconfigures a device
   or a driver: xenvif, xencons, the IddCx device and the emulated-VGA disable, the overlays, the PV NIC priming
   latch, the netvm task, the shipping state, the UAC policy.
3. After the last of them, at the QREXEC-RELEASE site, QrexecAgent is started and observed RUNNING
   (`Start-HeldQrexecAgent`). The RESULT records the site and the hold's length (`svc_qrexec_start`,
   `svc_qrexec_held_secs`).
4. Every exit path after msiexec that does not power off starts it before writing its RESULT: Fail, the main
   catch, a refused power-off. In a `qwt-ng create` stage 2 Fail and the main catch DO power off (through the
   answer stick), so they leave it held (rule 5a); a stick that cannot be written or a refused power-off still
   starts it in full.
5. On the `-Auto -RebootAtEnd` path it stays held at the release site (`held-past-release`) and is started right
   before the power-off, only so that dom0 holds `gui`=1 and `gui-emulated`=0 before the next boot. The installer
   creates a VOLATILE marker key (`AdvertiseGuiOnly`, gone at shutdown), starts the service observed RUNNING, and
   advertise-tools, seeing the marker, writes only `os`, `gui`=1 and `gui-emulated`=0 - no `qrexec`, no
   `default-user`, no logon wait - calls `qubes.NotifyTools`, and records qrexec-client-vm's exit code in the
   marker. The RESULT records it (`gui_only_advertise`; a missing or non-zero result is `gui_only_advertise_failed`,
   red), and the next boot advertises in full. Amended 2026-11-25 (WIN11CLEANSHUTDOWNSPIN): left unstarted, dom0
   had neither `gui` nor `gui-emulated` at the next spawn (`qvm_start_daemon.py:783-789`), so our gui-agent's first
   boot also got a stub-domain viewer, killed when our agent's vchan opened (`:748-754`, xside.c:5288), and a stub
   QEMU display write on that closed vchan exits the device model (txrx-vchan.c handle_vchan_error): no USB, no
   ACPI power-off (specimens 1366, 1494). `qrexec` is withheld because it fires dom0's template-postinstall, an
   incoming call. No incoming call can land in these seconds: dom0 has no `qrexec` feature for the qube, and a call
   to it fails at once while its agent has not said hello (qrexec-daemon.c:434 opens the socket only then;
   qrexec-daemon-common.c:270). The guest cannot see dom0 APPLY the request, so the caller checks it before the
   next start: prime-run hard-fails when the first boot with a registered agent did not start with `gui`=1,
   `gui-emulated` off and no `qrexec`. Not a Jev verdict: "reliable with the dom0-side assert" share 0.74,
   confidence 0.65 (floor 0.70); "nothing blocking" 0.79.
5a. A `qwt-ng create` stage 2 takes rule 5's path too (amended 2026-12-17, owner: «go on implement it», after «we
   want to AVOID them from being triggered»). Create runs the installer with `/auto` and no `/reboot`, so it took
   rule 3: QrexecAgent started in full, advertise-tools wrote `qrexec`=1, dom0 fired template-postinstall, and its
   `qubes.GetAppmenus` landed seconds before the stage's own power-off through the answer stick, in a boot whose
   system disk is QEMU's emulated IDE. That call made our qrexec-wrapper the vchan client of dom0's ring, and the
   ring map froze vCPU0 in Xen (findings/issues.md VCPU0HELDINXEN4340, the win11-ngk1 specimen 2026-12-17:
   released at `after-device-work`, GetAppmenus 1.4 s later). Now: when the run is `-Auto`, stage 2 (testsigning
   active), `C:\qwt-ng-create-pending.txt` exists and a `QWTSETUP` volume is visible - the stick
   `Send-ResultToAnswerStick` powers off through - the decision is latched once (`qwtng_create_in_flight` in the
   RESULT) and the release site leaves the hold in place. A stage that ends OK starts it for the gui-only
   advertise right before reporting on the stick, as rule 5 does, so dom0 never holds `qrexec` in that boot and no
   call lands. A stage that FAILS (Fail, the main catch) leaves it held to the power-off: the stick carries the
   failure to create, which stops on it, and dom0 is not told gui=1 for an install that did not finish. Neither
   writes `svc_qrexec_never_started`: the stage powers off. If the stick cannot be written or the power-off is
   refused, the guest stays up and the agent STAYS HELD in that boot - it runs on the emulated disk (win11-fi4
   below) - and qrexec comes at the qube's next start; the log records it, not the RESULT; once the gui-only start already ran, that is rule 5's refused power-off: dom0 holds no `qrexec`
   until the next start. A create whose stick shows no volume does not latch and takes rule 3, ngk1's path, and
   `Send-ResultToAnswerStick` already says so at ERROR. The first `qrexec`=1, and template-postinstall with it,
   comes at create's next start (office-install or the application-menu step). The installer does not arm the
   PV-disk latch on a clean install (section 6 rules 3 and 4), and the not-armed branch reads it back and logs
   `DISKS` (`pvdisk_latch_disks`): 0 would mean this rule only moved the first call to another emulated boot.
   MEASURED 2026-12-17, one Windows 11 create (win11-a1k1, build 4.3.52.1861, 28 min, `done`): stage 2's RESULT
   `qwtng_create_in_flight`=true, `svc_qrexec_start` "gui-only-before-power-off", `gui_only_advertise` handed in
   0.7 s, `pvdisk_latch_disks`="1" - xenvbd, live in stage 2 for the PV answer stick, armed the unplug itself.
   dom0's features read every 30 s through that boot: `qrexec` never set, `gui`=1 just before the power-off.
   The guest's qrexec-agent log for that boot: 11 lines, 0 incoming calls, its own NotifyTools only. The first
   incoming calls (template-postinstall's `qubes.GetAppmenus`, create's `qubes.VMShell`) came in the next boot,
   the menu boot; its disk bus is INFERRED from `DISKS`=1 read at the end of stage 2, not read in that boot,
   which wrote no per-boot disk line (the boot after it logged `XENSRC PVDISK bus=SCSI`). Second create, Windows 10 22H2 with Office from an
   image (win10-a1k2, same build, 26 min, `done`): the same four RESULT fields, `pvdisk_latch_disks`="1", 0
   incoming calls in the install boot; the first, `qubes.GetAppmenus` from dom0, came 5 s into the Office
   boot, which logged `XENSRC PVDISK bus=SCSI`. n=2: the path is gone, not a freeze rate. The other branches,
   MEASURED the same day with one-shot fault ISOs (scratch only, never committed): a `Fail` at the release site
   (win11-fi2) - RESULT `svc_qrexec_start` "held-to-power-off ...", held 25.3 s, no agent birth in that boot,
   create stopped on "QWT setup FAILED ... installer exit 1" with the FATAL line, and the next start advertised
   `qrexec`=1 `gui`=1 within a minute and answered; a stick report that throws after an OK stage (win11-fi3) -
   ERROR "could not report on the answer stick", the qube stayed up gui-only for 24 min with no `qrexec` in dom0
   and 0 incoming calls, create stopped at its deadline ("not finished after 45 min"), and after a shutdown the
   next start advertised `qrexec`=1 in 42 s. A stick failure on the Fail path (win11-fi4, both injections, build
   4.3.52.1865): the `answer-stick-failed` start ran - QrexecAgent RUNNING 0.4 s after the ERROR - and dom0's
   `qubes.GetAppmenus` landed 1 s later IN THE INSTALL BOOT, 96 calls in all: ngk1's trigger shape, which this
   branch took by design then (no path left the guest up without qrexec). It did not freeze in 29 min (n=1, not
   a rate); create stopped at its deadline. CHANGED after it (Jev: stay held 0.91 against start in full 0.04): that
   branch now keeps QrexecAgent held and logs an ERROR, as fi2 and fi3 already left the qube - the next start brings
   qrexec. MEASURED win11-fi5 (build 4.3.52.1867, same two injections): the ERROR "QrexecAgent STAYS HELD in this
   boot" at 20:46:31, no `qrexec` in dom0 for that boot (dom0 features watched 10 min; the owner saw the desktop alive and doing nothing); after a shutdown
   (11 s) the next start advertised `qrexec`=1 in 50 s, and the agent's first start and dom0's first
   `qubes.GetAppmenus` were both in that start. Jev on
   this avoidance before the run, not a verdict: "removes ngk1's path" 0.59 (floor 0.70); refusing calls in the
   agent, and arming the PV-disk latch on a clean install, were dropped at 0.99 and 1.00.
6. Two errors of their own, both red in `mgmt/harness/result-flags.py`: a RESULT written on a non-power-off path
   with the service still held (`svc_qrexec_never_started`), and a release that does not reach RUNNING
   (`svc_qrexec_start_failed`).
7. No fixed sleep anywhere. Every wait is an observed condition with a bounded failure detector, through one
   observation routine for every service start (`Start-QwtServiceObserved`).
8. The Windows Update agent deploy runs right after the QREXEC-RELEASE site, outside the hold (amended
   2026-10-06 for 4.3.35). It touches no device or driver (a csc compile, the relay process, three scheduled
   tasks); in 4.3.34 it only sat in that stretch. Since 4.3.35 it may wait for the previous updater's running
   scan (`docs/ADR-updater.md` §13), and that scan reaches dom0's update proxy over qrexec: inside the hold it had
   no network path to finish on, while dom0 could not reach the guest at all. Jev: move 0.99 over deferring only
   the wait (0.01) or keeping it. The offline suite asserted the order (knob `deployinhold`) until it was deleted
   on 2026-11-25 (Evidence, below).

(The flowchart for this decision is in "In plain English" at the top of this file.)

**Cost.** qrexec answers only when the install is done.

- On the interactive path (install.cmd, or /auto without /reboot) the no-qrexec phase of stage 2 grows by the
  device work: measured 33-60 s from msiexec's return to INSTALL COMPLETE over 25 archived runs (2026-09-05 to
  2026-10-03), on top of the ~60 s the MSI already takes.
- On the `-Auto -RebootAtEnd` path (the clean install through prime-run) and in a `qwt-ng create` stage 2 (rule
  5a) qrexec answers in stage 2 only for the seconds of the gui-only advertise (rule 5), and no call lands in them
  (below). For create the qube powers off right after, and two things change. The stage's own notices to dom0
  that need the running agent are not sent from that boot: "Time zone reset to match dom0" (create's answer file
  sets no zone, so Setup's default is replaced: measured on win11-a1k1, 'Pacific Standard Time' -> dom0's zone)
  and "Windows Update agent not
  installed" (only when that deploy failed). The log and the RESULT still carry both, and the first logs an
  ERROR line that create does not grade. And dom0 tools that start the created qube next (`qwt-ng
  office-install`) wait for its first answer instead of asking once. A create that FAILS powers off with
  QrexecAgent held and gui=1 never sent, so if the qube is started again its next boot gets the stub-domain
  viewer and its hand-over, the state rule 5 exists to avoid (a failed create is not a usable qube anyway). An
  OK create now depends on the gui-only advertise as prime-run does, but nothing on create's side reads back
  whether dom0 applied gui=1 before the next start (prime-run does): a miss gives that boot the same hand-over.
- dom0 calls issued meanwhile queue for `qrexec_timeout` and land together at the release ON A QUBE THAT ALREADY
  HAS `qrexec`=1 (an upgrade or reinstall). On a qube with no `qrexec` feature - a clean install until its first
  full advertise - they fail at once instead: qrexec-daemon opens its socket only at the agent's hello, and the
  client gives up on a missing one (corrected 2026-11-25, read in source). The harnesses already live with a
  no-qrexec phase: `quick-upgrade.sh` and `e2e-wait.sh` call a stall only after `STALL_SECS` (300 s) without an
  answer, `admin.vm.Stats` needs no agent, and prime-run makes no guest call until dom0 reports `qrexec`=1 and
  Running, the state in which a call is served at once (qubesvm.py `is_fully_usable`).
- Rule 5: the boot after the power-off has no emulated display until our gui-agent connects - the state every
  later boot is already in; a gui-agent that fails there shows nothing (findings/issues.md, P2). If the advertise
  fails or dom0 does not apply it, that boot is back to the stub viewer and its hand-over: red in the RESULT, and
  prime-run stops. A qube whose owner set `gui-emulated`=1 by hand keeps a hand-over on every boot.
- A death of one of our components during the hold reaches dom0 only through the guest log, because the death
  reporter's notification rides the local qrexec-agent (`guest/qwt-notify-error.ps1`). This is an honest limit.

**Evidence.** Offline: every assertion of the suite fails under its knob (24 knobs; re-run by the reviewer,
77 pass / 0 fail clean). That suite (`svc-serial-start-test.ps1`) was deleted with rule 5's amendment on
2026-11-25: it asserted the old rule 5 and its source-text anchors, and was never in the gate (it needs
PowerShell). What enforces §2 now is result-flags (`svc_qrexec_never_started`, `svc_qrexec_start_failed`,
`gui_only_advertise_failed`) and, for rule 5's effect, prime-run's first-registered-boot assert. On the rig: gate #6 on 4.3.34 (24e28f46, 2026-10-04) held QrexecAgent 24.2 s through
stage 2's device work and did not start it before the power-off; all 8 install cells PASS with no stall, record
CLEAN. 0 of 8 at the recent ~18% stall rate has P = 0.21, so this is consistent with the fix, not proof of it.
Rule 8 seen to pass: two quick-upgrades of the 4.3.35 RC on the reporter's environment (2026-10-04) logged the
release, then "deploying the Windows Update agent", deployed in 4-5 s; the order assertion fails under its knob.

**A coin flip on the framing, stated plainly.** Jev rated "a product property rather than avoidance" at 0.44.
The check is a posteriori: the stall rate on the rig with this order, against the record before it, through the
release gate as it runs, with no harness quiet window.

**Open.** Not fixed by this section:

- a freeze in a post-install boot, which the stage-2 hold does not reach: #4, and 2026-11-25
  (rel-45608968441-d WIN10-reinstall), where vcpu0 was held by Xen right after the unmap of the vchan ring in the
  ordinary close of a completed harness VMShell call (qrexec-wrapper pid 3284, call 6 of 7 back to back), with
  close+pin, A6QUIET, SVCPIN and CPUPIN all armed, in a boot whose system disk was on QEMU's emulated path. §6 (F2)
  removes that boot's emulated disk;
- a freeze with no QWT at all (J-C sp.1);
- QEMU's own hang, which is not ours to patch (dom0 is not patched; owner);
- the pre-msiexec part of an upgrade (the previous QWT's agent answers until `vchan_prestop` stops it) and the
  seconds between the release and the end of the stage, neither of which the hold covers.

## 3. Stage 2 switches devices LIVE on a guest that is about to power off

**Status:** PROPOSED (Jev), 2026-10-29. NOT BUILT - §2 stands unchanged until the measurement below is taken.

**Context.** The owner put the question on 2026-10-29, after a run that was graded a wedge and was not one:
*"we are trying to do LIVE switch for drivers and stuff without reboot, which never expected to work, and fail
it miserably. the actual question to be asked is 'why we even tried and how come it worked today while it was
never guaranteed to work'"*, and *"maybe we just do not need to switch anything live, we just need a clean
shutdown because we do it after a few seconds anyway."*

What stage 2 does between msiexec returning and the power-off, with QrexecAgent held closed by §2:
`pnputil /add-driver /install` for xenvif, for xencons and for the IddCx driver, then `devcon install` to
create a root-enumerated software devnode (and `devcon remove` for a pre-existing broken one), the emulated-VGA
disable, the overlays, the PV NIC priming latch, the netvm task, the shipping state, the UAC policy.

Two facts make the owner's question sharp rather than rhetorical:

- **Windows is asked for permission to continue and says no, and we continue.** `Install-QwtImproved.ps1` reads
  `if ($LASTEXITCODE -notin 0, 3010, 259) { throw }` - 3010 is `ERROR_SUCCESS_REBOOT_REQUIRED` - and runs more
  live PnP after it. `devcon remove` rc=1 means "removed, but a reboot is required first"; the stage continues
  there too. The harness already greps the MSI log for DIFx's *"the uninstall phase of this upgrade required a
  reboot"* and logs that the install phase *"continued anyway"*. The failed run of 2026-10-29 recorded
  `msiexec_rc 3010`.
- **On `-Auto -RebootAtEnd` the guest powers off within seconds regardless** (§2 rule 5). So on that path the
  live work's only product is a device state that two cold boots are about to rebuild anyway, bought at the cost
  of doing PnP inside the exact window §2 was written about - the one where four recorded freezes (#3, #5, #6,
  E18) landed, and which §2's own *Open* list says the hold does not fully cover.

**What is NOT established, and is the reason this section is PROPOSED rather than ACCEPTED.** Live switching
usually works: 33-60 s from msiexec's return to INSTALL COMPLETE over 25 archived runs (2026-09-05 to
2026-10-03); gate #6 on 4.3.34 held the agent 24.2 s through the device work with 8 of 8 install cells PASS and
record CLEAN; a healthy upgrade this week recorded `svc_qrexec_held_secs` 33.1. And the 2026-10-29 failure has
**not** been attributed to any live PnP step - what is verified is only that the guest's self power-off and the
dom0 ACPI shutdown never completed. The window is named; the step is not.

**The options, as Jev priced them** (floor 0.70):

| option | score |
|---|---|
| defer every live PnP on `-Auto -RebootAtEnd`: stage the drivers, write the config and the RESULT, power off, let the next boot bring the devices up | 0.27 |
| keep the live PnP, but make the first "reboot required" answer END the stage's device work | 0.05 |
| keep the live device work on every path; the defect is in ordering or in one step | 0.01 |
| **insufficient_evidence** | **0.67** (conf 0.56) |

"Should a reboot-required answer stop the stage?" scored 0.55, also under floor. "Why did it work when it was
never guaranteed to?" did not resolve either: *the window is short and lightly loaded, not safe* 0.42 against
*insufficient_evidence* 0.47. That is the honest answer to the owner's question today - the successes are not
evidence that the operation is safe, and they are not evidence that it is unsafe.

**The one measurement that decides it** (Jev `next_boot_brings_devices_up` 0.96, conf 0.95): whether a guest
whose stage 2 did **no** live PnP comes up with xenvif, xencons and the IddCx display working after one boot.
Everything else is secondary - the reboot-required rate scored 0.03 and the PV NIC latch question 0.01, the
latter because the boot-time mechanism already exists in the product (`QubesPvNic` on a boot trigger,
`QubesPvNicRearm` on event 1074), so deferral has somewhere to go.

**The experiment as built, and what it can and cannot show** (2026-10-29). A default-off DWORD
`ExpStagePvDriversOnly=1` makes stage 2 stage xenvif and xencons into the driver store
(`pnputil /add-driver`, no `/install`) and leave the bind to the cold boots. It is a PARTIAL answer
to the measurement above, and must not be reported as the whole one - Jev scored the arm 0.35
against the blocker as stated:

- **xencons is the clean probe.** The string `xencons` does not occur anywhere in a full real
  msiexec log, so on this arm nothing installs it live and the driver store is the only place it
  exists when the guest boots. A bound XENCONS node after the boots is the blocker's question
  answered for one device.
- **xenvif is confounded.** msiexec's own DIFxApp PnP-installs the MSI's xenvif inside msiexec
  (`Installing INF file '...xenvif.inf' (Plug and Play)`), and the arm does not defer that. The node
  exists in both arms, so at most this shows whether a boot UPGRADES an already-bound node from the
  store. The versions separate them: the MSI ships 9.1.0.0, our xenbits build is DriverVer
  9.1.0.998. The adapter name does NOT separate them - the per-boot unplug latch can produce a
  Realtek reading with the correct xenvif bound (Jev 0.13), so it is recorded as context only.
- **The IddCx half is not covered at all** and is deliberately excluded: root-enumerated, created by
  `devcon install`, and no boot creates a node with no hardware to discover (Jev
  `idd_is_the_exception` 0.86). Including it would only confound the result.

The arm is run against a CONTROL run of the same build and the same readout, not against
expectation (Jev `control_arm_same_build` 0.93) - a staged-only reading is uninterpretable without
the normal one beside it.

**BOTH ARMS RAN ON 2026-10-29, AND THE EXPERIMENT DOES NOT ANSWER THE MEASUREMENT.** Control
`f7c3088a` and staged-only `ab195595`, same inherited package, identical preconditions
(`xenvif ABSENT, xennet ABSENT, xenbus/xenvbd/xeniface 9.1.0.0`), both `ok:true`, both clean
(control rc=0; the arm's rc=3 is vendored-upstream sweep noise, 12 passed / 0 failed). The arm was
confirmed from the installer's own RESULT, `exp_stage_pv_only=true`, and the installer did stage
rather than install (`staging xenvif into the driver store (no /install ...)`). It still settles
nothing, for two independent reasons that are properties of the SUBJECT, not of the idea:

- **The xencons probe was not clean after all.** Not because of msiexec - that reasoning was right,
  the MSI does not contain xencons - but because the subject is `win11de-up`, recreated from
  `win11de-qwt`, a golden that ALREADY CARRIES QWT. The entry snapshot, taken before the install
  launched, already holds `OK System XENBUS\VEN_XP0001&DEV_CONS\_`. The device never had to be
  created, so its presence afterwards shows nothing. The harness printed "XENCONS BOUND (the clean
  probe...)" and that verdict was FALSE; it has been rewritten to grade by version and to state the
  subject's limits in the log.
- **The xenvif probe was vacuous.** `win11de-up` is a TemplateVM with `netvm=''`, as the binding
  networking rule requires, so dom0 creates no vif backend and no `DEV_VIF` child is ever
  enumerated in EITHER arm. `PVNETTOTAL 0`. "XENVIF ABSENT" is the subject, not the deferral.

**The one real datum.** In the staged-only arm, after two cold boots, `DEV_CONS` is still on
`ver=9.1.0.535` while the package under test ships `9.1.0.1175` (the sweep gate independently names
the guest's prior build as `4.3.29.535`, superseded by `4.3.39.1175`). So a boot did NOT replace an
already-bound driver with a newly STAGED one. That bears on deferral for an upgrade, and says
nothing about a device that does not yet exist. The control's own version was not captured, because
the filter defect that run exposed also hid the `DEV_CONS` row, so even this differential is
one-sided.

**What a deciding run needs.** A from-scratch install on a BASE golden (`win11r-base` / `win10-base`),
where the devices genuinely do not exist beforehand, and - for the xenvif half - a subject that is
permitted a netvm, i.e. an AppVM or StandaloneVM rather than a template. That is the heavier
clean-install path, so it needs a Jev permit naming the exact command and the rejected short-cycle
alternative. It cannot be reached from the short cycle at all: the short cycle upgrades over a QWT
golden by construction, and that is precisely what makes the measurement impossible.

Until that measurement exists this section is not built, and §2 is unchanged.

---

## 4. A dom0 call's ring unmap moves out of the console session's first minute

**Status:** REVERTED (owner), 2026-11-18. The guest unmaps a dom0 call's ring when the call ends, as before
2026-11-14 (core-agent 3b694ee reverts 4708503 and 918498b). Offered keep it, land the unshipped stop-turn commit
43652c4, or revert, the owner chose «Revert the hold». Why: build-4.3.45.1357's notify-errors guest hung at a
shutdown whose log shows the hold's Open item below happening - 8 held unmaps released by a stop within 95 ms - and
one vCPU then spinning in stock xenbus's HIGH_LEVEL bucket lock (xenbus stays RETIRED from our scope: upstream has
no fix, and this records a specimen, it reopens nothing). That the release caused the spin is not measured; the
hold's own A/B showed no effect (owner: «proved nothing»), and the owner keeps a workaround only when it is proven
efficient. The text below is the decision as it stood, kept for the record.

**Former status:** ACCEPTED (owner), 2026-11-14. Offered "Amend ADR, redesign hold: you amend ADR-boot §1.3 to allow a timed
deferral; I rebuild the hold to release one ring at a time after the session's first minute", the owner answered
«look at freeze and amend ADR/redesign hold». The 60 s, the per-call shift and the turn are the agent's design under
that order. Jev on this text: no verdict (revise 0.57, accept 0.42, under the floor); rule 2 removes the burst the
first version was measured to make, except at a shutdown, 0.98.

**Context.** A call from dom0 into the guest makes the guest map dom0's vchan ring, and the guest unmaps it when the call
ends: a synchronous QEMU invalidate that drains all block I/O first (§2). From the campaign logs since 10-28, four of
the five freezes came at the end of such a call, 0 to 21 s after the harness saw the post-install session come up
(harness commit ca69c5a6). The calls are dom0's; the unmap at their end is ours.

A first version (core-agent 918498b) held every such unmap until logon + 45 s. On a short cycle over the Win11 golden,
ring closes in the first 45 s after the session arrived went from 2 of 9 (4.3.43) to 8 of 9 on the first boot after the
upgrade, and stayed at 9 of 11 on the second. A reboot one second after the session arrived ended all seven holds, and
the seven unmaps landed within 28 ms; in a boot that lives on, every hold ends at the same instant by construction. One
release time for every held unmap is the synchronized release §1 names as the stall factor. REJECTED in that form
(Jev 0.94).

**Decision.**
1. Only the guest's unmap of a dom0 call's ring is held: the wrapper's client role (`core-agent/src/qrexec-wrapper/
   qrexec-wrapper.c`, `RingHoldPastLogon`). The guest's own outgoing calls only grant pages (§2), unmap nothing
   foreign, and are not held.
2. An unmap due within 60 s of the console session's logon waits exactly 60 s from that moment. Every held unmap moves
   by the same amount, so the calls keep their own spacing. Then it takes its turn: held unmaps run one at a time,
   each after the previous close has returned.
3. A shutdown or stop ends the hold and the wait for the turn, and the unmap runs at once.
4. At most 16 rings are held at a time. An unmap beyond that is not held, and its line says so.
5. A held unmap logs one line after the close, outside the window: when it was unmapped relative to the logon, how
   long it was held and waited for its turn, whether a stop ended the hold, and how long the close took.

**Why.** The owner amended §1's rule 3 for this case. Nothing waits on the hold: the wrapper sends dom0 the exit code
before the hold starts, and only the unmap moves. Rules 2 and 3 keep §1's rule 1 outside a shutdown: one unmap at a
time, never released together.

**Cost.** A held wrapper lives up to 60 s longer, plus its turn, with dom0's ring still mapped: at most 16 at a time.
One log line per held unmap.

**Evidence.** Seen to fail: the first version, above. Seen to pass: build 1303 (4708503) against build 1304, the same
package without the hold, in four short cycles over the Win11 golden, read from rule 5's line and the wrapper's RINGPEER
line. On the second boot after the upgrade, 9 and 10 unmaps fell in the first 60 s after logon without the hold; with
it none did, every held unmap came 60.000-60.016 s late, no turn wait was longer than 0 ms, and neither side had two
unmaps within 100 ms. All four cycles passed their 12 checks.

**Open.** A shutdown inside the minute still releases every hold at once (rule 3). The harness reboots inside the
minute on the first boot after an upgrade: both cycles with the hold released all seven within 100 ms, where the same
calls without it unmapped at least 106 ms apart. The freeze itself is QEMU's and is not fixed here.

---

## 5. A removal keeps the Xen PV drivers while Xen will unplug the emulated disk

**Status:** ACCEPTED, 2026-11-15, under Jev's floor - not a Jev verdict. Asked twice, the second time with the Safe
Mode measurement below: keep 0.41 then 0.49, refuse 0.34 then 0.30, a full removal 0.16 then 0.18.

**Decision.** The MSI reads `HKLM\SYSTEM\CurrentControlSet\Services\XEN\Unplug`, value `DISKS`, into the property
`QWTNG_PVDISKUNPLUG`. While it is set, no feature removal runs DIFxApp's driver step: `MsiProcessDrivers` and
`MsiCleanupOnSuccess` both run on `VersionNT > 400 AND NOT (QWTNG_PVDISKUNPLUG AND REMOVE)`. The second opens, after
`InstallFinalize`, the per-component keys the first writes, so skipping the first alone failed a committed removal
with 1603 and Control Panel would have reported it failed. Control Panel's uninstall then removes the rest of QWT
and leaves the five Xen driver packages installed and bound. Install and repair are unchanged, and with the latch
absent every path is stock's. `packaging/patch-installer-keep-pv-drivers.ps1` makes both edits; `qwt-full.yml`
applies them and reads the built database back.

**Why.** `xen.sys` reads the latch delete-on-read at every boot start and the running drivers arm it again, so
`DISKS` present means the next boot unplugs the emulated disks. Stock's DIFxApp step removes the packages, which
unbinds `xenvbd` from the PV disk adapter but leaves `xenbus`, `xenfilt` and `xenvbd` boot-start: the next boot has
no disk. Measured on 4.3.44.0, a German 25H2 clone: `msiexec /x` returned 3010 and the next two boots died 59 s and
65 s after their start - forum 42717 #153's INACCESSIBLE_BOOT_DEVICE. The step is stock's, unchanged
(`PvDriversComponents.wxs`, upstream tag v4.2.2-1). Refusing would leave no way to uninstall. A full removal would
have to do before the first boot what only Safe Mode has been seen to do, and the recorded attempt from a running
guest reached Automatic Repair, not a normal boot.

**Cost.** After an uninstall on a PV-booted guest the Xen PV drivers stay, with no Add/Remove Programs entry;
removing them by hand bricks the guest the same way. The user is not told: Control Panel's Uninstall shows no dialog
that could say it, and the MSI log records the skipped action. A modify that adds one driver feature while removing
another skips the driver step as well.

**Evidence.** Seen to fail: the brick above (`row40-20261115T0829Z-gl2`). The recovery, on a second clone
(`row40s-20261115T0914Z-r40s`): one Safe Mode boot set StartOverride=3 on `xenbus`, `xenvbd` and `xendisk` and bound
the inbox disk driver to the emulated disks, and the next normal boot came up on the emulated disk, with `NICS=1`
still armed. The first build (e629708d, 4.3.44.1318) on a fresh clone (`row40f-20261115T1015Z`): AppSearch set
`QWTNG_PVDISKUNPLUG` to `#1`, `MsiProcessDrivers` was skipped, the removal committed (product registration gone),
and the next boot came up on the PV disk with `xenbus` and `xenvbd` bound - but `msiexec /x` returned 1603 from
`MsiCleanupOnSuccess` (DIFxApp ERROR 0x2 on each component's key). Seen to pass with both rows conditioned: build
185518d0 (4.3.44.1319) on a fresh clone (`row40g-20261115T1110Z`) - both actions skipped ("condition is false"),
"Removal completed successfully", `msiexec /x` 3010, no product registered, and the next boot on the PV disk with
`xenbus`, `xenfilt` and `xenvbd` boot-start, `xenvbd` bound and `DISKS=1` armed again. `xenvif` and `xennet` were
absent before the uninstall as after it, so this run says nothing about the network packages.

## 6. The installer re-arms the PV disk latch before the power-off, so the first post-install boot is on the PV disk

**Status:** ACCEPTED (owner), 2026-11-26: «approved, apply the ADR once measurement confirms». Built in `6e524f7d`.
Measured in run 45722383288 (WIN10 and WIN11 reinstall, n=1 per OS): `pvdisk_latch` armed, and the first post-install
boot ran on the PV disk (XENSRC PVDISK). Not released yet. Not a Jev verdict.

**Context.** §2's mechanism makes every page a call into the guest unmaps a synchronous round trip to QEMU in the
stub domain, and QEMU drains its block layer before answering. When the guest's system disk is itself served by
QEMU's emulated path, every one of those round trips queues behind the guest's whole disk.

Why a post-install boot comes up emulated, read in source and in an msiexec log:
- xenbus's INF writes the latch to zero whenever its service is installed: `AddReg = ..., XenBus_Unplug`
  (xenbus/src/xenbus.inf:92), `[XenBus_Unplug] HKLM,%UnplugKey%,"DISKS",0x00010001,0` (:106-108), with no
  NOCLOBBER. It is the same clobber as NICS (guest/pvnic-selfprime.ps1:26), which the installer already repairs
  before the power-off (`Install-QwtImproved.ps1`, the PV NIC latch site).
- A same-version reinstall (`REINSTALL=ALL`) runs that install. From a reinstall cell's msiexec log
  (rel-44303078804 win10-reinstall, `qwt-install.log`): "Attempting to repair driver with INF ...xenbus.inf",
  "The device 'PCI\VEN_5853&DEV_0001...' is not a phantom. Hence the driver will be installed on the device.",
  "A reboot is needed to install the component". An upgrade over an older package whose removal still runs
  DIFxApp's driver step (before §5) does the same: uninstall, then reinstall on the device (rel-44303078804
  win10-upgrade).
- xen.sys reads the latch delete-on-read at boot start and unplugs only when it is non-zero and an
  `Enum\XENBUS` subkey contains "VBD" (xen/unplug.c `UnplugSetRequest`, `UnplugCheckEnumKey`). So that boot keeps
  the emulated disk. xenvbd, running in it, sets the latch again (`UnplugIncrementValue`), so the next boot is PV.

Measured:
- 2026-11-25 WIN10-reinstall specimen (the freeze in §2 Open): xentop, guest VBD row 0, stub domain row 3,247,024
  sectors read and 123,232 written. The 11-09 WIN10-upgrade and 11-21 win11r-p46 boot-2 specimens show the same
  split (2.5-3.2M read, 97-123k written through the stub). Healthy and other captures show the stub at about
  333k read and at most 60 written.
- 2026-11-26 control, an in-place upgrade 4.3.45 -> 4.3.47 on win10-up (`quick-upgrade.sh`, 12/0): boot 1
  after the install read 2,152,214 sectors through the guest's own VBD and 134,680 (the boot loader) through the
  stub, boot 2 likewise, and the guest then shows `XENSRC PVDISK bus=SCSI` with `DISKS=1`. Its setupapi log has
  only `SetupCopyOEMInf` for xenbus, xeniface and xenvbd, no device install. So a current upgrade does not take
  this path; a same-version reinstall and an upgrade from a pre-§5 package do.

Against it, stated plainly: the 2026-09-28/29 SOAK stalls were ordinary cold boots with the disk path never read,
so an emulated disk is not shown to be NECESSARY for this family of freezes. No passing reinstall's first boot has
been captured.

**Decision.** No extra reboot. The installer re-arms DISKS before the power-off, the same way and at the same site
as NICS:

1. As its last act before the stage-2 power-off, the installer writes `XEN\Unplug DISKS=1`, reads it back, and
   records `pvdisk_latch` in the RESULT.
2. It arms only when all of these hold, checked at that moment:
   - C: was on the PV path when the install started (`Test-BootDiskOnPvPath`, true);
   - the xenvbd service is boot-start and its image is on disk;
   - the package's xenvbd is not older than the installed one (the existing downgrade gate);
   - an `Enum\XENBUS` subkey containing VBD exists (xen.sys's own veto, checked here rather than at boot).
3. When any of them fails, the latch stays at the INF's 0 and the first boot is emulated, as before. The reason is
   logged at ERROR, and the RESULT records `pvdisk_latch=not-armed:<reason>`.
4. A clean install is unchanged.
5. Every boot logs its disk path (the system disk's model and bus) in the per-boot line
   (guest/pvnic-selfprime.ps1, `latch re-armed`). A boot after the first post-install boot whose system disk is
   emulated while xenvbd is installed and boot-start logs ERROR.

**Cost and the risk taken.** The emulated first boot used to prove that the reinstalled xenvbd runs before any boot
unplugs the emulated disk: a xenvbd that cannot bind never re-arms, so the next boot stays emulated and the guest
survives. Arming in stage 2 removes that proof. If the driver step leaves xenvbd unable to bind, the first boot has
no disk: 0x7B, and under Qubes the domain is destroyed (`findings/install.md`, §5). The owner's call, 2026-11-26:
«if PV disk cannot bind then we have more serious problem». That state was never safe, only silent: such a guest
stayed on the emulated disk for good with nothing saying so, which rule 5 now reports. The gates in rule 2 are the
checks the uninstall gate already trusts, plus xen.sys's own veto. They do not cover a driver that is installed and
boot-start but fails when it runs.

**Evidence.** Owed: a reinstall cell on a build carrying this, with the disk path read in its first boot (xentop
host-side, and rule 5's line). Arithmetic to state with any stall result: at about 1 in 19 post-install boots, ten
clean repetitions happen 58% of the time with nothing fixed; 95% confidence needs 56 clean boots.

**Open.** Why QEMU did not complete the invalidate request needs dom0 (stub domain ioreq state, QMP), and is not
ours to patch. xenbus unmaps one page per hypercall, and batching the unmap would cut a call's 33 round trips to 3
on every boot; it needs a forked xenbus, retired 2026-09-14, and is not decided here.

---
