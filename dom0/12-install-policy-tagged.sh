#!/bin/bash
# Run IN DOM0. Tag-based replacement for 03-install-policy.sh's per-NAME rules.
#
# WHY: every test qube so far was granted by name (win-idd-test), so a newly created
# qube (win10-fresh, win11-fresh, any future one) silently has NO qrexec access from
# the dev qube - qtest run/push simply fail. Tag-based rules fix that once.
#
# Grants <dev-qube> control over every qube tagged `win-idd-testbed`, and lets it
# TAG qubes itself (admin.vm.tag.Set) so new test qubes need no dom0 round trip.
# Everything stays scoped to that tag: untagged qubes are unaffected.
#
# Usage: sudo ./12-install-policy-tagged.sh <dev-qube> [qube-to-tag ...]
#   e.g. sudo ./12-install-policy-tagged.sh win-idd-mgmt win-idd-test win10-fresh win11-fresh
set -euo pipefail

DEV="${1:?usage: $0 <dev-qube> [qube-to-tag ...]}"
shift || true
POLICY=/etc/qubes/policy.d/29-win-idd-testbed.policy   # 29 = before the name-based 30-*

cat > "$POLICY" <<EOF
# Tag-based testbed access for the qubes-win-idd kit. Installed by
# dom0/12-install-policy-tagged.sh. Scope: qubes tagged win-idd-testbed only.
qubes.VMShell         *  $DEV  @tag:win-idd-testbed  allow
qubes.VMExec          *  $DEV  @tag:win-idd-testbed  allow
qubes.Filecopy        *  $DEV  @tag:win-idd-testbed  allow
# The GUI-mode knob dom0 itself uses: Qube Manager's seamless-mode button calls
# run_service_for_stdio("qubes.SetGuiMode", input=b"FULLSCREEN"/b"SEAMLESS"). Without this rule the
# dev qube gets "Request refused" and the knob can only be exercised by hand from inside the guest,
# which tests the agent but NOT the path a user actually takes. Same tag scope as everything else.
qubes.SetGuiMode      *  $DEV  @tag:win-idd-testbed  allow
# THE APPLICATION-MENU PATH, which is how a user actually starts an app in a Windows qube and which
# nothing here covered until 2026-10-11. dom0 writes `Exec=qvm-run -q -a --service -- %VMNAME%
# qubes.StartApp+<name>` into each .desktop (qubesappmenus/receive.py:270), so testing what the
# owner does means making that exact call - and without a rule it resolves through whatever the
# stock default happens to be rather than through anything we chose. GetAppmenus is the sync half:
# `qvm-sync-appmenus` and `qrexec-client-vm <vm> qubes.GetAppmenus` both answered "Request refused"
# from the dev qube, so the menu could only ever be rebuilt by hand in dom0. GetImageRGBA is how
# dom0 fetches an entry's icon by hash; without it entries list but come up blank.
# `*` is the ARGUMENT column, so one rule covers qubes.StartApp+<any app>.
qubes.StartApp        *  $DEV  @tag:win-idd-testbed  allow
qubes.GetAppmenus     *  $DEV  @tag:win-idd-testbed  allow
qubes.GetImageRGBA    *  $DEV  @tag:win-idd-testbed  allow
admin.vm.Start        *  $DEV  @tag:win-idd-testbed  allow target=dom0
admin.vm.Shutdown     *  $DEV  @tag:win-idd-testbed  allow target=dom0
admin.vm.Kill         *  $DEV  @tag:win-idd-testbed  allow target=dom0
admin.vm.CurrentState *  $DEV  @tag:win-idd-testbed  allow target=dom0
admin.vm.List         *  $DEV  @tag:win-idd-testbed  allow target=dom0
admin.vm.property.Get *  $DEV  @tag:win-idd-testbed  allow target=dom0
admin.vm.property.Set *  $DEV  @tag:win-idd-testbed  allow target=dom0

# THE XEN PV CONSOLE. Since 4.3.16 we ship xencons, so the guest runs an interactive cmd.exe
# on the PV console ring - but stock Qubes denies admin.vm.Console to EVERYONE, dom0 included:
# qubes-core-admin's qubes-rpc-policy/admin.vm.Console.policy is comments only ("the default
# policy is 'deny'") and the include/admin-local-rwx it resolves to has no rules at all. So
# \`qvm-console <vm>\` fails IN DOM0 with the uninformative "Cannot connect to <vm>" (measured
# 2026-09-01) - that is a missing grant, not a broken console. These two lines are the fix.
# dom0 keeps using \`sudo xl console -t pv <vm>\`, which needs no policy; the plain form can
# never work on a Qubes HVM (no <serial> => the stubdom has no console 3; qubes-issues #3039).
admin.vm.Console      *  @adminvm  @tag:win-idd-testbed  allow target=dom0
admin.vm.Console      *  $DEV      @tag:win-idd-testbed  allow target=dom0

# Let the dev qube admit the qubes IT CREATED to the testbed without another dom0 visit.
# Qubes tags those created-by-$DEV, a tag no qube can set. Every rule above and every
# local.Win* service is gated on win-idd-testbed, so letting $DEV set that tag on any qube
# would give it VMShell and property.Set on every qube. Tag other qubes from dom0 with
# this script's arguments.
admin.vm.tag.Set      +win-idd-testbed  $DEV  @tag:created-by-$DEV  allow target=dom0
admin.vm.tag.Remove   +win-idd-testbed  $DEV  @tag:win-idd-testbed  allow target=dom0
admin.vm.tag.List     *                 $DEV  @tag:created-by-$DEV  allow target=dom0
admin.vm.tag.List     *                 $DEV  @tag:win-idd-testbed  allow target=dom0

# dom0 helper services already installed by 04/07/10-install-*.sh. The services
# themselves resolve their target from the qrexec argument, so a tag-scoped rule
# is enough here.
local.WinScreenshot   *  $DEV  dom0  allow
local.WinFullScreen   *  $DEV  dom0  allow
local.WinResize       *  $DEV  dom0  allow
# 13-install-wedge-forensics-service.sh APPENDS its grant to this same file, and the \`cat >\`
# above truncates it - so re-running this script silently revoked wedge forensics. Measured
# 2026-09-01: local.WinWedgeForensics came back "Request refused" from win-idd-mgmt although
# the service had been installed. Declaring it here makes 12 idempotent w.r.t. 13 (13 checks
# for the line before appending, so it will not duplicate it).
local.WinWedgeForensics *  $DEV  dom0  allow
# The same holds for local.WinWedgeCore: 17-install-wedge-core-service.sh appends its grant to this file too, so a re-run of
# this script silently revoked the memory-image service that names a stall's spinning code (found 2026-10-02, not yet hit).
local.WinWedgeCore      *  $DEV  dom0  allow
EOF

echo "Installed $POLICY"

for vm in "$@"; do
    if qvm-ls --raw-list | grep -qx "$vm"; then
        qvm-tags "$vm" add win-idd-testbed
        echo "tagged: $vm"
    else
        echo "skip (no such qube): $vm" >&2
    fi
done

echo
echo "Verify from $DEV:  qvm-ls --tags | grep win-idd-testbed"
