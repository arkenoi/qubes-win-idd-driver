# QWT-NG dom0 package.
#
# Installs the QWT-NG ISO exactly where Qubes tooling already looks for a Windows Tools
# image, so `qvm-create-windows-qube` and the manual "attach the QWT ISO" flow both find it
# with no argument changes:
#
#     /usr/lib/qubes/qubes-windows-tools.iso
#
# That path is not an invention: qvm-create-windows-qube checks for it directly and, on
# Qubes 4.3, prints "Qubes OS does not currently offer an official build of Qubes Windows
# Tools for 4.3. To continue, please build Qubes Windows Tools yourself and place it at:
# /usr/lib/qubes/qubes-windows-tools.iso". This package is that build.
#
# The ISO is consumed with NO signature or hash verification by that tooling
# (tools/unpack-qwt-installer.sh simply loop-mounts it and copies the contents), so the
# trust decision belongs to whoever installs this RPM. See the testsigning warning below.

%global qwt_iso_dir  %{_prefix}/lib/qubes
%global qwtng_share  %{_datadir}/qubes-windows-tools-ng

Name:           qubes-windows-tools-ng
Version:        %{?_qwtng_version}%{!?_qwtng_version:4.3.0}
Release:        %{?_qwtng_release}%{!?_qwtng_release:1}%{?dist}
Summary:        Qubes Windows Tools NG 4.3 - drop-in Windows Tools ISO for Qubes OS 4.3 and 4.4

License:        GPL-2.0-or-later
URL:            https://github.com/arkenoi/qubes-win-idd-driver
BuildArch:      noarch

# THE ONE PATH THIS PACKAGE OWNS IS ALSO THE PATH THE LEGACY PACKAGE OWNS, and this package SUPERSEDES
# it in place (owner 2026-12-12: «it should supercede legacy qwt in place»): `rpm -U` / `dnf install`
# remove qubes-windows-tools in the same transaction and say so ("Obsoleting"/"Replacing"), and %%post
# states the ISO is test-signed. It was a Conflicts until then (58bbfd82), which made the user remove
# the legacy package by hand first. release-package.yml asserts it with `rpm -qp --obsoletes`.
Obsoletes:      qubes-windows-tools

Source0:        qwt-improved-setup.iso
Source1:        install-qwt.bat
Source2:        README-qvm-create-windows-qube.md
Source3:        MANIFEST.json
Source4:        qwt-ng
Source5:        autounattend.xml.in
Source6:        diskprep.cmd
Source7:        office-install.ps1
Source8:        office-activate.ps1
Source9:        office-stage.sh
Source10:       stick.sh
Source11:       fetch.sh
Source12:       get-win-iso.sh
# The tiny11sc builder for qwt-ng's sc/core flavors: build-tiny11sc.sh, reg/, guest/ (mgmt/tiny11sc).
Source13:       tiny11sc.tar
Source14:       purge-rollback.ps1
Source15:       repair-aliases.ps1

# qwt-ng (owner 2026-12-11: «all packaged into our rpm») builds a Windows qube from an install ISO and
# installs and activates Office, from dom0 commands. It needs NO extra package in dom0: dom0 builds and parses
# nothing (owner 2026-12-12) - the answer stick is built, and read back after the guest wrote to it, by stick.sh
# in a fresh disposable qube. Until then it was built in dom0 and Recommended xorriso, dosfstools and mtools here.

# THE PACKAGE RUNS NOTHING IN dom0 beyond printing the notice below. It places the ISO, the auto-qwt
# stub, the manifest and the qwt-ng tool with its data; qwt-ng runs only when the administrator types it.
# The per-qube settings it used to apply are printed for the administrator, which is why %%post is a banner.

%description
Qubes Windows Tools, next generation, for Qubes OS 4.3 and 4.4.

Built from upstream QWT 4.2.2 sources with a reworked GUI agent, a Xen PV network driver
that actually binds (stock 4.2.2 ships xenvif at VIF revision 0x09000004 while its own
xennet requires 0x09000005, so the PV NIC never binds and Windows silently falls back to the
emulated Realtek), and an IddCx display driver that becomes the guest's real display.

IMPORTANT - the Windows binaries in this ISO are TEST-SIGNED. The in-guest installer runs
"bcdedit /set testsigning on" and adds an unofficial certificate to the guest's Root and
TrustedPublisher stores. That weakens driver-signature enforcement inside the Windows guest
for as long as it stays enabled. It affects the guest only, not dom0. Install this only if
that trade-off is acceptable to you.

Installing this package does NOT change any Windows qube by itself; it only places the ISO
where the provisioning tools look for it.

%prep
# Nothing to unpack: the sources are installed verbatim.

%build
# Nothing to build: the ISO is produced by CI and passed in as Source0.

%install
install -d -m 0755 %{buildroot}%{qwt_iso_dir}
install -m 0644 %{SOURCE0} %{buildroot}%{qwt_iso_dir}/qubes-windows-tools.iso

install -d -m 0755 %{buildroot}%{qwtng_share}/auto-qwt
install -m 0644 %{SOURCE1} %{buildroot}%{qwtng_share}/auto-qwt/install-qwt.bat
install -m 0644 %{SOURCE3} %{buildroot}%{qwtng_share}/MANIFEST.json

install -d -m 0755 %{buildroot}%{_bindir} %{buildroot}%{qwtng_share}/guest
install -m 0755 %{SOURCE4} %{buildroot}%{_bindir}/qwt-ng
install -m 0644 %{SOURCE5} %{buildroot}%{qwtng_share}/autounattend.xml.in
install -m 0644 %{SOURCE6} %{buildroot}%{qwtng_share}/diskprep.cmd
install -m 0644 %{SOURCE7} %{buildroot}%{qwtng_share}/guest/office-install.ps1
install -m 0644 %{SOURCE8} %{buildroot}%{qwtng_share}/guest/office-activate.ps1
install -m 0644 %{SOURCE14} %{buildroot}%{qwtng_share}/guest/purge-rollback.ps1
install -m 0644 %{SOURCE15} %{buildroot}%{qwtng_share}/guest/repair-aliases.ps1
install -m 0755 %{SOURCE9} %{buildroot}%{qwtng_share}/office-stage.sh
install -m 0644 %{SOURCE10} %{buildroot}%{qwtng_share}/stick.sh
install -m 0644 %{SOURCE11} %{buildroot}%{qwtng_share}/fetch.sh
install -m 0644 %{SOURCE12} %{buildroot}%{qwtng_share}/get-win-iso.sh
tar -C %{buildroot}%{qwtng_share} --no-same-owner -xf %{SOURCE13}

install -d -m 0755 %{buildroot}%{_docdir}/%{name}
install -m 0644 %{SOURCE2} %{buildroot}%{_docdir}/%{name}/README-qvm-create-windows-qube.md

%files
%{qwt_iso_dir}/qubes-windows-tools.iso
%dir %{qwtng_share}
%dir %{qwtng_share}/auto-qwt
%{qwtng_share}/auto-qwt/install-qwt.bat
%{qwtng_share}/MANIFEST.json
%{_bindir}/qwt-ng
%{qwtng_share}/autounattend.xml.in
%{qwtng_share}/diskprep.cmd
%dir %{qwtng_share}/guest
%{qwtng_share}/guest/office-install.ps1
%{qwtng_share}/guest/office-activate.ps1
%{qwtng_share}/guest/purge-rollback.ps1
%{qwtng_share}/guest/repair-aliases.ps1
%{qwtng_share}/office-stage.sh
%{qwtng_share}/stick.sh
%{qwtng_share}/fetch.sh
%{qwtng_share}/get-win-iso.sh
%{qwtng_share}/tiny11sc
%doc %{_docdir}/%{name}/README-qvm-create-windows-qube.md

%post
cat <<'EOF'

qubes-windows-tools-ng installed.

  ISO:  /usr/lib/qubes/qubes-windows-tools.iso

The Windows binaries in this ISO are TEST-SIGNED: the in-guest installer enables testsigning
and trusts an unofficial certificate INSIDE THE WINDOWS GUEST. dom0 is unaffected.

A NEW WINDOWS QUBE from dom0, unattended - Windows, then these tools (qwt-ng --help):

  qwt-ng create <qube> --iso <[qube:]/path/to/windows.iso> [--nodefender] [--office-image ...]
  qwt-ng office-install | office-activate | office-confirm <qube> ...   Office LTSC, offline MAK

BEYOND REPLACING THE LEGACY qubes-windows-tools PACKAGE (if it was installed - same ISO path),
THIS PACKAGE CHANGED NOTHING IN dom0 AND TOUCHED NO QUBE. Two per-qube settings cannot be set
from inside a guest, so apply them yourself to each Windows qube:

  qvm-features <qube> vmexec 1          dom0 sends its update commands over qubes.VMExec; without
                                        it qubesadmin falls back to qubes.VMShell, whose POSIX
                                        prep commands reach cmd.exe and fail before the update
                                        agent is reached
  qvm-prefs <qube> qrexec_timeout 600   a Windows boot APPLYING an update needs minutes to answer
                                        qrexec (measured 259 s); the 60 s default aborts the run
                                        at exactly that moment

The application menu. A Windows guest reports every Start Menu shortcut it can find - 46 on a
fresh template - and dom0 ENABLES all of them until somebody makes a selection. qwt-ng create and
qwt-ng upgrade set a short default, as on Linux: the browser, Open File Manager, Command Prompt and
Windows PowerShell (each also as Administrator), Notepad, and the Office programs when Office is
in the qube. It is menu-items on the qube and, on a template, default-menu-items, which new
AppVMs take. A selection already there is kept (qvm-features --unset <qube> menu-items, and
default-menu-items on a template, to take the default). The default comes from the guest's own
Tools, so upgrade a template first (qwt-ng upgrade sets its menu); for an AppVM made before that,
restart it, then:

  qwt-ng menu <appvm>

Everything stays AVAILABLE in Settings -> Applications; this only picks what is enabled.

'winget' not recognized in an AppVM made before its template was upgraded to 4.3.50.1820: the
upgrade repairs the template and the AppVMs made after it; for one made before, once:

  qwt-ng repair-aliases <appvm>

UPDATES: with vmexec set, a Windows qube reports available updates to dom0 and is updated from
the Qubes Update tool like any other qube - no separate command and no script from this package.

Installing an update leaves the qube shut down: Qubes stops a qube that asks for a restart (on
4.4 unless its property allowed_reboots says otherwise), and Windows finishes the update during
its next boot. That boot happens by itself the
next time the qube is started or updated - for a template it is the boot that commits the
update to the template root.

NOTE on qvm-create-windows-qube: its auto-qwt stub globs for qubes-tools-*.exe|msi, which matches
nothing in this ISO and fails SILENTLY. The QWT-NG-aware stub is shipped as documentation under
%{qwtng_share}/auto-qwt/install-qwt.bat; swap it in yourself if you use QWCQ. This package does
not modify another package's files.

EOF

%changelog
* Sat Aug 08 2026 QWT-NG <noreply@example.com> - 4.3.0-1
- Initial QWT-NG 4.3 dom0 package: drop-in Windows Tools ISO for Qubes OS 4.3.
