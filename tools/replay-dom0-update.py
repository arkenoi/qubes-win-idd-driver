#!/usr/bin/python3
"""Replay dom0's stock qubes-vm-update command sequence against a Windows guest.

Mirrors qubes-core-admin-linux vmupdate/qube_connection.py step for step, using the same
qrexec services dom0 would use (qubes.VMExec for commands, qubes.VMShell for the tarball
copy) and the same encoding (qubesadmin.utils.encode_for_vmexec). Reports each step's exit
code, which is what dom0 turns into success/failure.

Usage: replay-dom0-update.py <vm> [--with-entrypoint]
"""
import subprocess
import sys
import tarfile
import io
import os

# qubesadmin is installed on this dev qube; QUBESADMIN_SRC only matters if it is not
# (point it at a qubes-core-admin-client checkout - only utils.encode_for_vmexec is used).
if os.environ.get("QUBESADMIN_SRC"):
    sys.path.insert(0, os.environ["QUBESADMIN_SRC"])
from qubesadmin.utils import encode_for_vmexec  # noqa: E402

# NAME THE TARGET, NEVER DEFAULT IT. This read `sys.argv[1] if len(sys.argv) > 1 else "win11-fresh"`,
# so running it with no argument fired a real qrexec call at a guest nobody asked for - observed
# 2026-10-14, answered "Request refused", and it would have RUN had that qube existed and been
# tagged. A tool that drives a guest must be told which guest; lint L10 says exactly this for the
# shell harnesses and this file is python, so the rule did not reach it.
if len(sys.argv) < 2 or sys.argv[1].startswith("-"):
    sys.exit("usage: %s <vm> [--no-vmexec] [--with-entrypoint [--entrypoint-as-system]]\n"
             "       name the target guest explicitly - this drives a REAL update sequence against it"
             % sys.argv[0])
VM = sys.argv[1]
WORKDIR = "/run/qubes-update/"
ARCH = WORKDIR + "agent.tar.gz"


def vmexec(argv, timeout=120):
    """Step transport for a qube advertising `vmexec`.

    With --no-vmexec, route the same command the way qubesadmin's run_with_args() falls back
    for a qube WITHOUT that feature: shell-quoted over qubes.VMShell. That is what a real
    Windows qube gets today, because the Windows qubesdb-cmd cannot write the feature request.
    Note the agent run itself is NOT affected - dom0's progress path calls qubes.VMExec
    directly, with no feature check and no fallback.
    """
    if "--no-vmexec" in sys.argv and "entrypoint.py" not in " ".join(argv):
        import shlex
        return vmshell(" ".join(shlex.quote(a) for a in argv), b"", timeout)
    svc = "qubes.VMExec+" + encode_for_vmexec(argv)
    p = subprocess.run(["qrexec-client-vm", VM, svc], stdin=subprocess.DEVNULL,
                       capture_output=True, timeout=timeout)
    return p.returncode, p.stdout, p.stderr


def vmshell(command, payload=b"", timeout=120):
    # exactly what qubesadmin prepare_input_for_vmshell() builds for a Windows qube
    # (the `& exit` suffix is chosen on the `os` feature reading "Windows")
    data = command.encode() + b"& exit\n" + payload
    p = subprocess.run(["qrexec-client-vm", VM, "qubes.VMShell"], input=data,
                       capture_output=True, timeout=timeout)
    # stderr is RETURNED (rz38d, 2026-10-03: this step failed rc=1 and its stderr was thrown away, so the round said only
    # "UNEXPECTED" - a failure of dom0's own agent copy, which aborts a real qubes-vm-update, left no reason behind).
    return p.returncode, p.stdout, p.stderr


def show(step, rc, out, err=b"", expect=None):
    verdict = "" if expect is None else ("  <-- OK" if rc in expect else "  <-- UNEXPECTED")
    # DECLARE THE SEVERITY. dom0's own sequence failing a step is the failure this replay exists to
    # catch, and for 2026-10-14 it was printed as a bare `[cat log] rc=1  <-- UNEXPECTED` that no
    # sweep could judge, because the line named no level. rc is the fact; the level is the claim.
    bad = (rc != 0) if expect is None else (rc not in expect)
    print(f"{'[ERROR] ' if bad else ''}[{step}] rc={rc}{verdict}")
    for label, blob in (("out", out), ("err", err)):
        text = blob.decode("utf-8", "replace").strip()
        if text:
            lines = text.splitlines()
            # No silent truncation: a 12-line cap here once hid the final "installed: …" and
            # "RESTART REQUIRED" lines and made a correct run look like it reported nothing.
            shown = lines[:60]
            for line in shown:
                print(f"    {label}: {line}")
            if len(lines) > len(shown):
                print(f"    {label}: ... {len(lines) - len(shown)} more line(s) not shown")
    return rc


print(f"=== replaying dom0's qubes-vm-update sequence against {VM} ===")

# 1. mkdir -p /run/qubes-update/
show("mkdir", *vmexec(["mkdir", "-p", WORKDIR]), expect=(0,))

# 2. cat > /run/qubes-update/agent.tar.gz   (agent tarball on stdin, over VMShell)
buf = io.BytesIO()
with tarfile.open(fileobj=buf, mode="w:gz") as tf:
    info = tarfile.TarInfo("agent/entrypoint.py")
    body = b"#!/usr/bin/python3\nprint('stand-in for dom0's injected agent')\n"
    info.size = len(body)
    tf.addfile(info, io.BytesIO(body))
tarball = buf.getvalue()
print(f"    (tarball {len(tarball)} bytes)")
show("cat>tarball", *vmshell("cat > " + ARCH, tarball), expect=(0,))

# 3. tar -xzf <arch> -C <workdir>
show("tar", *vmexec(["tar", "-xzf", ARCH, "-C", WORKDIR]), expect=(0,))

# 4. the agent run itself (only with --with-entrypoint: it performs a real update pass)
if "--with-entrypoint" in sys.argv:
    print("[entrypoint] running - this drives a REAL update pass, may take minutes")
    # The bound sits ABOVE the guest handler's own 2 h tail (guest/wu-update.ps1), so the handler always answers first. It was
    # 3600 s, under the handler's 2 h: a pass longer than an hour made this script die in a TimeoutExpired traceback with no
    # [entrypoint] line at all, which no caller's check recognised. A timeout here is now a reported, UNEXPECTED step.
    # --entrypoint-as-system: dom0 runs this step as user="root" (vmupdate qube_connection.py), which the Windows
    # qrexec agent maps to LocalSystem; a qubes.VMExec call from a VM cannot name a user and runs as the qube's
    # default_user - on a UAC-on guest a filtered token that cannot start the updater's SYSTEM task (rc=1, measured
    # 2026-12-13 on win11r-sc6). qubes.VMShell from this qube runs as SYSTEM (policy), so the step goes there, to the
    # same shim VMExec.ps1 hands it to, with the same argv. Not reproduced: VMExec.ps1's own audit line.
    ep = ["/usr/bin/python3", WORKDIR + "agent/entrypoint.py", "--log", "INFO"]
    try:
        if "--entrypoint-as-system" in sys.argv:
            rc, out, err = vmshell('if not defined QUBES_TOOLS (echo QUBES_TOOLS unset 1>&2 & cmd /c exit 2) else '
                                   'powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File '
                                   '"%QUBES_TOOLS%\\qubes-rpc-services\\vmupdate-shim.ps1" ' + " ".join(ep), timeout=7800)
        else:
            rc, out, err = vmexec(ep, timeout=7800)
    except subprocess.TimeoutExpired as e:
        rc, out, err = "TIMEOUT", (e.stdout or b""), (e.stderr or b"")
    # 0 = updated, 100 = nothing to do, 1 = a KB failed. All three are correct protocol
    # outcomes; only something outside this set means the contract is broken.
    show("entrypoint", rc, out, err, expect=(0, 1, 100))
    floats = [l for l in err.decode("utf-8", "replace").splitlines()
              if l.strip().replace(".", "", 1).isdigit()]
    print(f"    progress floats seen on stderr: {floats}")

# 5. rm -r /run/qubes-update/
show("rm", *vmexec(["rm", "-r", WORKDIR]), expect=(0,))

# 6. cat the agent log
show("cat log", *vmexec(["cat", "/var/log/qubes/qubes-update/update-agent.log"]), expect=(0,))
