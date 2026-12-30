# QWT-NG 4.3.53 — Windows keeps its network when its netvm restarts; AppVMs get their own identifiers

## What changed for you

1. **Restarting a netvm no longer costs a running Windows qube its network.** Before, a Windows qube lost the network
   for two minutes when its netvm was restarted, and sometimes until Windows itself was restarted. Now it recovers by
   itself, usually within a minute. Two faults in the Xen network driver, one patch each.
2. **A newer Xen network driver.** It is built from current upstream, and the fix for netvms without a control ring is
   now in the form that upstream asked for.
3. **AppVMs and disposables of one template no longer show the template's machine identifiers.** At every boot such a
   qube replaces the machine GUID, the diagnostic data device ID, the hardware profile GUID and the Edge updater ID with
   its own, derived from the qube's UUID, so they stay the same over reboots. The Windows Update ID is made new.
   Templates, standalone qubes and managed machines are left alone. To turn it off, set the DWORD `KeepTemplateIdentity`
   to 1 under `HKLM\SOFTWARE\Invisible Things Lab\Qubes Tools` in the template.
4. **Office and that change.** Where Microsoft 365 or another Office that you sign in to is installed in the template,
   its AppVMs keep the template's identifiers, because such a licence could not be tested with the change. AppVMs with
   volume Office (LTSC) get their own identifiers: an Office LTSC 2024 activated with a volume (MAK) key stayed licensed in
   the template and its AppVM after the upgrade, over several starts and in one short session on the network. That cannot
   show what a later online check by Microsoft would do. If your Office asks for activation in an AppVM after this
   upgrade, set `KeepTemplateIdentity` and please report it.
5. **More of Windows' reporting is off.** The programs that upload the compatibility inventory, device census, feedback
   and crash reports are blocked by the Windows firewall, the related scheduled tasks and policies are off, and every
   privacy value is read back after it is written. `install.cmd /telemetry` gives the blocks and tasks back. Sign-in, the
   Store, Windows Update, push and Defender work as before.

What still links AppVMs of one template, and what only your Qubes settings can do about it, is in the README's privacy
section.

## How it was tested

The full acceptance campaign, on this exact package (release-package build 4.3.53.1926):
- package verification: all checks;
- the install matrix (Windows 10 and Windows 11; clean install, reinstall, upgrade, AppVM): 8 of 8 cells, 89 checks, no
  failure;
- the feature tests (the updater component, notification errors, crop-before-map, a Windows Update pass driven from dom0, the
  supervision gate, UAC on) and the remaining gate suites (preflight, the ETW gate, toast stacking, the log sweep, the
  fault-injection proofs): all passed. The fault-injection proofs passed in a repeat; their first run could not be judged,
  because the test's helper windows were no longer on the screen.

The coverage receipt covers 20 suites; this change required 18.

The network fix, with netvms restarted under a running guest that was sending: Windows 11, 9 of 9 restarts recovered in 32 to
58 seconds; Windows 10, 7 of 7, 27 to 56 seconds for the six that were timed. Without the fix, 2 of 2 got stuck (Windows 11).
Cold boot, attaching a netvm to a running qube, and six adapter restarts during downloads passed on both.

The identifiers: Windows 11, two AppVMs and a disposable of one template, and one AppVM on Windows 10 (docs/PLAN-privacy.md
2a). On Windows 11 the activation state, Store licences, updates, winget and Store installs were unchanged.

## Known, not changed here

- With two monitors, the space that a maximized window takes on monitor 2 is still open.
- A guest can still freeze when dom0 asks it for its application menu in the boot where QWT was just installed.
  `qwt-ng create` does not let that call reach that boot; the cause is not known.
- The news and weather panel on the taskbar (Widgets) may stay on in Windows 11. QWT turns it off by policy, but newer
  Windows 11 builds protect that setting and can drop the write. QWT then logs a warning and does not work around it.
- Not measured: an activated Windows in an AppVM with changed identifiers (the test images had none), a Microsoft account
  signed in inside such an AppVM, and Windows 10 with a mirage firewall as netvm after this driver change.

## Upgrading

The dom0 RPM is unsigned, so `qubes-dom0-update` will refuse it. Copy it to dom0 and install it directly:
`sudo rpm -Uvh qubes-windows-tools-ng-4.3.53-1926.agentbf16fcb8d864.noarch.rpm`.
