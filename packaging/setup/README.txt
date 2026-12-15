===========================================================================
 QWT-NG 4.3 -- Qubes Windows Tools rebuilt from upstream 4.2.2 sources
 with the improved GUI agent
 Self-contained installer for a Windows 10 or Windows 11 x64 guest, clean or
 with QWT already installed. An OLDER QWT -- including stock 4.2.2 -- is
 upgraded IN PLACE and is NOT removed first; see UPGRADING before you touch
 an existing install.
===========================================================================

WHAT THIS IS
------------
A full Qubes Windows Tools install, not an overlay. `msi\installer.msi` is the
genuine QWT installer rebuilt in CI from the upstream WiX v4 sources
(QubesOS/qubes-installer-qubes-os-windows-tools, tag v4.2.2-1) with:

  * gui-agent.exe and gui-watchdog.exe   -- OUR fork, built from source in CI
  * every other component                -- bit-identical to the shipped ITL
                                            QWT 4.2.2 MSI, ITL's Authenticode
                                            signatures untouched

Exact commits, per-file SHA-256 and the CI run that produced this package are
in MANIFEST.json. SHA256SUMS.txt covers every file here and the installer
refuses to run if anything fails to verify.

CREATED YOUR WINDOWS QUBE BY HAND? TWO dom0 SETTINGS ARE REQUIRED
-----------------------------------------------------------------
Nothing inside the guest can apply these -- they are per-qube dom0 settings,
and no Windows install path sets them for you unless you used
qvm-create-windows-qube or installed our dom0 RPM (whose post-install runs
they are not applied for you). For every Windows qube, run in dom0:

    qvm-features <qube> vmexec 1
    qvm-prefs    <qube> qrexec_timeout 1800

  * vmexec=1: dom0 tools (including the Qubes Update tool) send commands over
    qubes.VMExec only to qubes advertising this feature. Without it they fall
    back to qubes.VMShell, the POSIX command line lands in cmd.exe, and you
    get errors like `mkdir -p /run/qubes-update/& exit` -- the update run
    aborts before the guest agent is ever invoked. The guest cannot advertise
    the feature itself (the Windows qubesdb-cmd cannot write to QubesDB).
  * qrexec_timeout: a Windows boot that is applying an update takes minutes
    to answer qrexec (259 s measured). The Qubes default of 60 s makes dom0
    give up on the qube exactly when it is finishing an update.

Set them on the template (or the standalone). AppVMs inherit both from their
template -- vmexec is checked with the template, and qrexec_timeout defaults
to the template's value -- unless a qube overrides them locally. Details in
WINDOWS UPDATES below.

WHAT IT INSTALLS
----------------
msiexec is driven with ADDLOCAL=PvDriversCore,Core,Gui[,PvDriversNetwork]:

  PvDriversCore      xenbus + xeniface. Provides gnttab/vchan. REQUIRED.
  Core               qubesdb, qrexec agent, file + clipboard handlers.
  Gui                gui-agent.exe and the QubesGuiWatchdog service (our build).
  PvDriversNetwork   xenvif/xennet. Included unless you pass /nonet.
                     READ THE NETWORKING SECTION BELOW BEFORE RELYING ON IT.

It also, before msiexec runs:
  * trusts the six ITL QWT signing certificates and our throwaway test-signing
    certificate in LocalMachine\Root and LocalMachine\TrustedPublisher;
  * on the ONLY path that still removes a previously installed QWT -- an
    installed version STRICTLY NEWER than this package, which a MajorUpgrade
    cannot replace -- deletes the gui-agent.exe / gui-watchdog.exe the removal
    leaves behind. Any OLDER or equal QWT is upgraded/repaired in place and
    nothing is removed; see UPGRADING;
  * pre-seeds HKLM\Software\Invisible Things Lab\Qubes Tools with
    SeamlessMode=1, DisableCursor=1, LogDir=C:\Program Files\Qubes Tools\log
    (the MSI only writes these when they are absent, so ours win);
  * installs the Microsoft VC++ 2015-2022 x64 runtime;
  * turns on Windows test-signing and reboots.

WHAT IT DOES *NOT* INSTALL
--------------------------
  * PvDriversDisk (xenvbd/xendisk/xencrsh) -- INSTALLED (as stock QWT does).
    Moves the boot disk off emulated IDE; disks report BusType SCSI afterwards.
    Use /nodisk to omit it for diagnosis only.
  * MoveUsers -- omitted, it relocates C:\Users via BootExecute.
  * Autologon -- omitted, it randomises the local account password.
  * Any WDDM/video driver. QWT 4.2.2 contains none; the guest desktop stays on
    the Basic Display Adapter.
  * The dom0-side pieces of this project (the window-resize service in `dom0/`).
    Those are installed in dom0 by hand and are out of scope for a guest ISO.
  (The Qubes IddCx display driver is NOT in this list: since 4.3.1 it is
  installed AND ACTIVATED BY DEFAULT -- the IDD becomes the guest's display and
  the emulated VGA adapter is disabled. /noidd opts out, /iddoff undoes it on a
  guest that already has it. See THE QUBES IddCx DRIVER below.)

TEST-SIGNING IS MANDATORY AND PERMANENT
---------------------------------------
Our gui-agent.exe, gui-watchdog.exe and the IddCx driver are signed with a
throwaway certificate generated by CI, not by a Microsoft-cross-signed one.
The guest must run with `bcdedit /set testsigning on` for as long as this build
is installed; the installer enables it in stage 1. This lowers the guest's own
code-integrity guarantees. It does not change the Qubes isolation model -- the
guest is untrusted either way -- but do not use this build on a guest whose
internal integrity you rely on.

HOW TO INSTALL
--------------
From the ISO (recommended -- no networking needed):

  1. Attach the ISO to the Windows qube as a CD. In the qube holding the file:
         udisksctl loop-setup --read-only --file qwt-improved-setup.iso
     (note the loopN it reports), then from dom0, with the guest HALTED:
         qvm-start <win-vm> --cdrom=<holder-vm>:loopN
     A running guest can instead take it via `qvm-block attach`. If dom0 says
     the device is "already assigned", unassign it first.
  2. In the guest, open the CD drive, right-click install.cmd -> Run as
     administrator.  (Or from an elevated cmd:  D:\install.cmd )
     The SETUP WINDOW opens: the options first (display driver, network driver,
     update agent, application tweaks, Defender, automatic sign-in and its
     password), then every step with what it does and a progress bar. "Show
     details" shows the log as it is written. The window is only a front end:
     closing it does not stop setup, and the log below is the full record.
     During step 2 the qube's windows disappear from dom0 and do not come back
     until the qube starts again (the GUI agent is stopped for the driver work)
     -- the window says so before it happens.
     With switches on the command line the window skips the options and starts
     at once. /console runs the same install in the console window instead, and
     /auto (unattended) never opens a window.
  3. The guest asks to restart, which under Qubes HALTS the qube (a guest-initiated
     restart destroys the domain -- on_reboot=destroy). Start it again from the Qube
     Manager, log back in, run install.cmd again -- from the CD or from
     C:\qwt-improved-setup\, either works. Starting a fresh qube here is not a
     workaround; it is what binds the Xen PV bus.
  4. In that run the qube's windows disappear from dom0 (the GUI agent is stopped
     for the driver work and is NOT started again in that boot), so the
     installer's last lines cannot be seen. When it is done, dom0 shows a
     notification from the qube:
         Tools installed, qube shutting down
     and the qube powers itself off. Start it again from the Qube Manager. If
     the qube was not in seamless mode (no GUI agent running), its window stays
     frozen instead and nothing powers it off: shut it down from the Qube Manager
     when the log ends with RESULT, and start it again. The seamless
     desktop appears in dom0 within about a minute of that start, and the Xen PV
     disk and network drivers take over from the emulated ones at the same time,
     which is how stock Qubes Windows Tools leaves a qube too.
     (No notification after ten minutes? Restart the qube anyway and read
     C:\qwt-improved-install.log -- its last lines say how the install ended.)

  An upgrade over an OLDER (or equal) QWT is one MSI transaction and adds no
  reboot and no extra run: the three steps above are the whole procedure. Only
  a DOWNGRADE -- an installed version strictly newer than this package -- is
  removed first, and that removal can itself require a reboot: the script then
  stops with exit code 10, tells you to restart the qube and run install.cmd once
  more, and that run continues with the install. So one more restart / one more run
  than the three steps above, on that path only.

Unattended (no second logon needed):

     D:\install.cmd /auto

  This arms a SYSTEM scheduled task that resumes the install after the transition.
  At each stage transition the guest POWERS OFF rather than rebooting, and the
  caller starts the qube again: on Qubes a guest-initiated restart destroys the
  domain either way (on_reboot=destroy), and a power-off makes that outcome
  DETERMINISTIC -- the domain always goes down and the next start is always a fresh
  domain with the PV bus bound. (A plain guest reboot mostly does the same, but the
  emulated ACPI reset can occasionally be absorbed by the device model in place, so
  the domain never dies and the PV bus never rebinds; power-off has no such path.)
  Total: ONE guest power-off, no interaction -- two if removing a pre-existing QWT
  demands its own, which is also resumed automatically by the same task.

  One power-off is deliberate. qvm-create-windows-qube restarts a qube exactly once
  after running the tools installer and then waits for the tools to report in, so
  an installer that takes the guest down a second time hangs it.

Options:
     /auto    power off at each stage transition and resume automatically once the
              caller starts the qube again (unattended)
     /idd     accepted and does NOTHING -- the IddCx driver is activated by
              default since 4.3.1. Kept so older command lines still parse.
              (It is an OPTION TO install.cmd, not a program: running
              `Start-Process D:\idd` asks Windows to launch a file called
              "idd", which is not on any of our media, and reports
              file-not-found. The only invocation is  D:\install.cmd  -- with
              the switches on the SAME command line.)
     /noidd   do NOT activate the IddCx driver; stay on the Basic Display
              Adapter (see below)
     /reboot  take the guest down when the install finishes too, instead of leaving
              the PV driver handover to the qube's next start (with /auto this is a
              power-off, so the caller starts the qube once more to reach that state)
     /iddoff  RECOVERY, on a guest that already has the IDD: put it back on the
              Basic Display Adapter and reboot (see below)
     /iddonly add/activate the IddCx driver on a guest that already has QWT,
              without re-running the MSI, and reboot
     /nonet   omit PvDriversNetwork
     /noapptweaks
              skip BOTH desktop tweak scripts stage 2 runs by default.

              disable-hw-accel.ps1 -- machine-wide registry policies that make
              Chrome/Edge/Brave/Firefox/Slack render in software, the WPF
              software-rendering fallback, and the per-user Office keys
              (DisableHardwareAcceleration/DisableAnimations) delivered to all
              existing profiles and the Default profile. On a GPU-less guest
              the GPU path is emulated at best and causes rendering artifacts
              and repaint storms that the seamless capture path pays for twice.

              quiet-desktop.ps1 -- removes the consumer/cloud surface a qube
              does not need: OneDrive (client prevented from starting, and a
              running one stopped), Widgets / News and Interests, the Chat
              icon, Cortana and web results in Start search (local search is
              untouched), Copilot and Recall, Spotlight/suggestions/tips and
              auto-installed consumer apps, the "finish setting up your
              device" nag, telemetry at the SKU minimum, the advertising ID,
              feedback prompts, Game Bar/Game DVR, and Store background app
              updates. Each is a popup that steals focus over the seamless
              desktop, a background repaint, or something that cannot work on
              a qube with no networking.

              Nothing is uninstalled and no service is disabled: every entry
              is a plain policy value an admin can change or delete later, and
              nothing is enforced beyond standard policy precedence.
     /noupdates
              skip the Windows Update agent. By default stage 2 deploys it, and
              from then on the qube behaves like any other Qubes qube: it reports
              available updates to dom0 (so it shows up in the Qubes Update tool
              with the usual marker) and installs them only when dom0 asks -
              through dom0's own qubes-vm-update path, so updating it is the
              same click as updating a Fedora or Debian template. Update traffic
              goes over qubes.UpdatesProxy and the proxy is raised only for the
              duration of a pass; the guest gets no networking of its own.
              Windows' automatic updates are turned OFF at the same time, because
              dom0 owns that decision here. Use /noupdates only if you manage
              updates some other way - without the agent the qube reports nothing
              and the Update tool cannot drive it.
     /nodefender
              switch Microsoft Defender's real-time protection off: the policy
              values (Real-Time Protection, Security Center notifications), the
              Defender preference, and Defender's scheduled scans disabled. The
              result is READ BACK; setup stops if protection is still on. While
              Tamper Protection is on, Windows ignores all of this and reports
              success, so setup refuses BEFORE it changes anything and says so:
              switch Tamper Protection off in Windows Security > Virus & threat
              protection > Manage settings, then run setup again. Defender's
              service itself cannot be disabled from a running Windows; it stays
              installed and idle. On a guest where Defender does not run at all
              (tiny11sc) there is nothing to do and setup says so.
     /console run setup in the console window instead of the setup window
     /acceptpvdiskupgrade
              remove an existing QWT even when the boot disk is on the PV disk
              path -- READ "UPGRADING FROM STOCK QWT" BELOW FIRST

Everything is logged to  C:\qwt-improved-install.log , the MSI's own verbose
log to  C:\qwt-install.log , and the removal of a pre-existing QWT to
C:\qwt-uninstall.log . Each stage ends with a machine-readable line:
=== RESULT === {json}

Exit codes:  0 = stage done, 10 = stage done and another boot is required (under
/auto the guest powers off and the caller starts it; interactively you restart the
qube), anything else = failure (the log says why).

UPGRADING OVER AN EXISTING QWT
------------------------------
Since this package became QWT-NG 4.3.0, upgrading over an OLDER QWT (stock
4.2.2, or an earlier build of this package) is a plain MSI major upgrade: the
rebuilt MSI shares stock's UpgradeCode and carries a higher ProductVersion,
so stage 2 just stops the agent and runs the new MSI, and Windows Installer
replaces the old product inside one transaction - no separate uninstall, no
intermediate reboot, and the PV disk driver is upgraded in place rather than
removed (which is what makes the 0x7B risk below a non-issue on this path).
Validated end to end 2026-08-10 on a PV-booted stock guest. One expected
behaviour: the first boot after the upgrade runs the disk on the emulated
path (that safety net is exactly why this cannot 0x7B); the PV disk path
re-binds by itself on the NEXT reboot.

The uninstall-first flow below remains ONLY for what a major upgrade cannot
handle: an installed QWT version equal to or newer than this package (a
reinstall or downgrade). Historical context for why it exists: before the
4.3.0 bump these binaries carried no increasing FILEVERSION, so Windows
Installer would keep the old files - measured: msiexec returned 3010
"success" with gui-agent.exe still the OLD build.

For the uninstall-first case, stage 2 first:

  1. signals Global\QGA_SHUTDOWN for a graceful GUI-agent exit, stops the
     QubesGuiWatchdog service, then force-terminates gui-agent.exe /
     gui-watchdog.exe if they are still up;
  2. finds the installed product in the Uninstall registry keys (not
     Win32_Product -- querying that reconfigures every installed product) and
     runs  msiexec /x <ProductCode> /qn /norestart REBOOT=ReallySuppress
     /l*v+ C:\qwt-uninstall.log ;
  3. deletes the binaries the package is about to deliver that the uninstall
     leaves behind in C:\Program Files\Qubes Tools\bin (measured: it does leave
     gui-agent.exe there). A file still locked is renamed aside instead;
  4. re-seeds the gui-agent registry defaults, which the uninstall removed;
  5. installs, with REINSTALLMODE=amus on the command line as a second,
     independent defence against the same versioning rule.

If step 2 reports 3010, the removal needs a reboot before the install; the
script reboots (with /auto) or asks you to (without) and continues afterwards.

Whether any of this worked is not assumed: after msiexec the script hashes
C:\Program Files\Qubes Tools\bin\gui-agent.exe and fails if it does not equal
MANIFEST.json -> reference_binaries -> "gui-agent.exe". That check is what
caught the defect in the first place.

UPGRADING FROM STOCK QWT
------------------------

READ THIS FIRST (changed in 4.3.2). If the guest's C: disk is already served by the Xen PV
disk driver, this installer will REFUSE to remove an installed QWT, and /acceptpvdiskupgrade
no longer overrides it. The reason, measured on 2026-08-15:

  * the PV drivers UNPLUG the emulated disk. A healthy guest in that state has exactly ONE
    disk (XENSRC PVDISK); the IDE controller is still listed, with nothing behind it;
  * remove the PV disk driver and the next boot has no disk at all -> 0x7B INACCESSIBLE BOOT
    DEVICE, and under Qubes the qube is destroyed at the bugcheck;
  * nothing done from inside the guest brought it back: re-arming the inbox ATA drivers has
    nothing to bind to, and un-masking the emulated IDE channel (or removing the whole Xen bus
    stack from the boot path) reaches Windows Automatic Repair but not a normal boot. Safe mode
    "works" only because it loads none of those drivers.

THE PV DISK DRIVER ONLY GOES UP, OR STAYS THE SAME. The installer reads the version of
xenvbd.sys inside this package's MSI and compares it with the one already running, and REFUSES
before touching anything if the package carries an older one. An older disk driver cannot be
installed in place - Windows Installer would have to remove the newer one first, which is the
operation that leaves the guest with no boot disk at all. If you deliberately need to go back
to an older build, uninstall Qubes Windows Tools first on a guest that can still boot without
it, then install the older package.

WHY REMOVING IT WAS NEVER NECESSARY: this package's MSI is rebuilt from the same upstream WiX
sources as stock, so it carries the same UpgradeCode and the SAME Xen PV drivers - the disk
driver an upgrade would remove is the one it would immediately reinstall. Windows Installer
therefore treats a version-bumped package as a major upgrade and replaces the files in place,
with the boot disk on the PV path the whole time. Uninstalling first gains nothing and puts
the guest's only disk at risk.

The supported upgrade is therefore the IN-PLACE one: install a package whose version is HIGHER
than the installed one. Windows Installer then performs a major upgrade, the PV disk driver is
never removed, and no intermediate reboot is needed. Verified end to end on a genuine stock
4.2.2 guest: it upgraded in place and came back with the boot disk still on the PV path.

NOTE: everything in this section concerns the uninstall-first flow only. The
normal upgrade from stock is the in-place MSI major upgrade above, which
never removes the PV disk driver and does not have this failure mode.

If the guest currently runs stock QWT with the PV disk drivers active -- the
boot disk reports BusType SCSI and the xenvbd service is boot-start -- there
is a real risk in the removal step above. Uninstalling stock QWT reverts the
boot disk toward emulated IDE, and Windows has by then demoted the IDE storage
stack from boot-start, so the intermediate reboot the removal needs can
bugcheck before the new tools ever install. This was hit by a real user
upgrading over stock QWT.

The exact failure signature: at the reboot between the uninstall and the
install, the guest blue-screens with INACCESSIBLE BOOT DEVICE (stop code
0x7B) and keeps doing so on every boot.

The installer probes for this state (boot disk BusType SCSI + xenvbd
boot-start) and ABORTS before removing anything, unless you pass
/acceptpvdiskupgrade. The probe and the crash are both VALIDATED against live
guests (2026-08-10): the probe read True on three PV-booted guests (and the
raw evidence -- BusType SCSI, disk model "XENSRC PVDISK", xenvbd Start=0 --
matches reality), and on a clean stock guest driven through the removal
WITHOUT the mitigation below, the intermediate reboot did bugcheck and the
guest was left UNBOOTABLE.

When you pass /acceptpvdiskupgrade, the installer now also RE-ARMS the
emulated storage stack (Services\atapi, intelide, pciide, storahci back to
boot-start -- the exact state a Safe Mode boot would restore) right before
the risky reboot, so the intermediate boot is expected to come up on emulated
IDE directly.

Recovery, if the intermediate reboot still bugchecks 0x7B:

  1. Start the qube again after each crash. Under Qubes each bugcheck HALTS
     the qube (the domain is destroyed at the moment of the blue screen, so
     it will NOT crash-loop by itself, and you may not even see the blue
     screen). After about three failed boots Windows may offer the advanced
     startup menu.
  2. Pick Startup Settings -> Restart, then choose Safe Mode (the option
     number varies by locale; it is 4 on many systems).
  3. One Safe Mode boot is enough. Then reboot normally.
  4. Run install.cmd again; it continues with the install.

  If the recovery menu never appears -- the qube dies within seconds of
  every start; this is what the validation run observed -- the guest needs
  offline repair: attach its root volume to another qube, load the SYSTEM
  registry hive, set Start=0 (DWORD) on ControlSet001\Services\atapi,
  intelide, pciide and storahci, unload, reattach, boot. Failing that,
  reinstall the guest.

WINDOWS UPDATES (dom0-driven)

By default the qube reports available updates to dom0 and installs them only when dom0
asks, exactly like a Linux template: it shows up in the Qubes Update tool with the usual
marker and updating it is the same click. Update traffic goes over qubes.UpdatesProxy and
the proxy is raised only for the duration of a pass, so the guest never gets networking of
its own. Windows' automatic updates are turned OFF, because dom0 owns that decision here.

TWO SETTINGS LIVE IN DOM0 and cannot be applied from inside the guest. The dom0 package
(qubes-windows-tools-ng) applies them to existing Windows qubes when it is installed; for a
qube created later, run in dom0:

    qvm-features <qube> vmexec 1
    qvm-prefs <qube> qrexec_timeout 600

It sets:
  * feature vmexec=1 - dom0 sends its update commands over qubes.VMExec. Without it they
    arrive as shell text at cmd.exe, fail, and the run aborts before the update agent runs.
  * qrexec_timeout 1800 - a Windows boot that is APPLYING an update takes minutes to answer
    qrexec (measured 259 s). The Qubes default is 60 s, so dom0 would give up starting the
    qube at exactly the moment it is finishing an update.

AFTER AN UPDATE THE QUBE SHUTS DOWN. That is not a failure: Qubes destroys a domain on a
guest-initiated reboot (on_reboot=destroy), and Windows completes a pending update during
its next boot. That boot happens by itself the next time the qube is started or updated -
and for a template it is exactly the boot that commits the update to the template root.

THE QUBES IddCx DRIVER (default ON; /noidd and /iddoff opt out)
--------------------------------------------------------------
`idd-driver\` holds the Qubes IddCx indirect display driver, test-signed by the
same CI certificate, plus Microsoft's devcon.exe from the WDK. Stage 2 installs
it and ACTIVATES it as the guest's display, right before the final reboot:

  1. pnputil /add-driver stages the package into the driver store;
  2. devcon install creates the root-enumerated IDD device (hardware id
     root\iddsampledriver, typically instance ROOT\DISPLAY\0000) and the
     script waits up to 30 s for it to bind (ConfigManagerErrorCode 0);
  3. only once the IDD is demonstrably up is the emulated VGA adapter -- the
     PCI display device whose hardware ids match CC_0300; on Qubes that is
     PCI\VEN_1234&DEV_1111 -- DISABLED. Its InstanceId is recorded in the
     === RESULT === JSON (detail.idd_vga_instance_id). If the IDD never
     binds, the VGA adapter is left alone and the install fails instead.

After the reboot the desktop runs on the IDD. Windows also starts
ROOT\BASICDISPLAY (the Basic Display DRIVER fallback) on another adapter;
that is expected and harmless -- the GUI agent captures adapter 0, which is
the IDD. The gui-agent publishes the resolution list to
HKLM\SOFTWARE\QubesIDD\Modes at runtime and the driver picks it up when the
monitor arrives, which is what makes arbitrary dom0-window-sized modes work.

WHY IT IS ON BY DEFAULT: the IDD is what makes arbitrary resolutions work, so
the guest desktop can follow the size of the qube's window in dom0. The Basic
Display Adapter offers a fixed mode list and cannot do that. It is, however, a
DISPLAY feature: everything else about the guest works either way, which is why
turning it off is a supported escape hatch rather than a broken configuration.

TURNING IT OFF

    D:\install.cmd /noidd     fresh install: never activate it. The driver files
                              still ship, nothing touches the driver store, the
                              VGA adapter is left enabled.
    D:\install.cmd /iddoff    a guest that ALREADY has it: re-enable the VGA
                              adapter, stop the agent from re-applying the IDD
                              topology (HKLM\SOFTWARE\QubesIDD!NoTopologyApply),
                              remove the IDD device, reboot.
    D:\install.cmd /iddonly   the reverse: (re)activate it later.

RECOVERY: if the guest comes up without a usable display -- a black, unresponsive
window in dom0 -- the IDD is connected but nothing attached it to the desktop.
/iddoff is the fix and it does not need a working display: run it over qrexec
from dom0, then reboot the qube.

    qvm-run -u SYSTEM <vm> "powershell -ExecutionPolicy Bypass -File C:\qwt-improved-setup\deactivate-idd.ps1"

(Stage 1 copies the whole payload to C:\qwt-improved-setup, so that path exists
even with no CD attached.) The single-step manual equivalent is to re-enable the
VGA adapter and reboot:

    Enable-PnpDevice -InstanceId '<detail.idd_vga_instance_id>' -Confirm:$false

That instance id is recorded in the === RESULT === JSON and in
C:\qwt-improved-install.log. Doing only this leaves the IDD device in place, so
prefer /iddoff, which also disarms the topology apply that caused the state.

NETWORKED APP QUBES
------------------
A template stays offline, as templates should. An app qube made from it can be
online or offline like any other qube.

One caveat, now fixed in setup: the FIRST time a Windows guest sees a virtual
network interface, it installs the Xen PV network driver (xennet), and that
install needs THREE boots to finish -- stage the driver, register the service,
then a restart before the device will start. Windows asks for that restart
itself (device problem code 14, "needs restart").

An app qube's system volume is discarded at every boot, so it can never get past
the middle step: it restarts, loses the half-finished install, and restarts
again. That is why an app qube on a never-networked template appears to start
and shut down immediately. Measured 2026-08-17.

The template is where that install has to happen, because a template's system
volume persists. Setup does it there once -- the interface is attached with a
firewall that drops everything, so the template enumerates the device without
ever reaching a network, and is detached again afterwards. App qubes then
inherit a driver that is already installed and running, and they run networked
indefinitely on the PV interface (the emulated Realtek is unplugged, as it
should be).

THE WINDOWS KEY AND YOUR START MENU
-----------------------------------
In SEAMLESS mode the Windows/Super key is blocked by default and does not reach
the guest. dom0 owns that key: a forwarded press pops the guest Start menu over
your seamless desktop, and on Windows 11 25H2 it renders as garbage.

The cost is that it also blocks any REPLACEMENT shell. In seamless mode the
Windows taskbar is never shown, so that key is the only way to open a menu --
including Open-Shell, which is what we recommend instead of the stock Start menu.
If you have installed Open-Shell and the key does nothing, this is why.

Re-enable it per qube, from dom0:

    qvm-features <vm> service.enableWinKey 1

Then RESTART the qube (or just the gui-agent service inside it) -- the setting is
read when the agent starts, so it does not take effect on a running agent.

To confirm it took, look in the guest's Q:\Qubes Logs\gui-agent-*.log for:

    QGABLOCKWIN qubesdb enableWinKey=1 -> block off

and to turn it off again:

    qvm-features --unset <vm> service.enableWinKey

This is a dom0-side setting on purpose, and it overrides the guest's own registry
value: the admin decides what a qube may take from the window manager, not the
guest. FULLSCREEN mode is unaffected -- there the guest owns the whole screen and
the key always reaches Windows, whatever this is set to.

UNINSTALL
---------
Add/Remove Programs -> "Qubes Windows Tools" (or `msiexec /x` with the product
code from C:\qwt-install.log). Then, if you want the guest back to a normal
code-integrity posture:

     bcdedit /set testsigning off
     schtasks /Delete /TN QwtImprovedSetup /F      (only if /auto was used and
                                                    the install did not finish)

Removing the trusted certificates is optional; they are self-signed CA certs in
LocalMachine\Root named "Qubes Windows Tools" plus our test certificate.

VERIFYING WHAT YOU HAVE
-----------------------
     certutil -hashfile "C:\Program Files\Qubes Tools\bin\gui-agent.exe" SHA256

must equal MANIFEST.json -> reference_binaries -> "gui-agent.exe". The installer
checks exactly this after msiexec and fails if it does not match, so a
successful install has already proven it.

LICENSE
-------
Qubes Windows Tools is GPLv2. The vendored IddSampleDriver is MIT (Microsoft);
see driver/LICENSE in the source repository.
