#!/bin/bash
# cut_toast: the guest toast cut out of a dom0 desktop capture, and the desktop capture DELETED in the same call.
# A toast is override-redirect, absent from _NET_CLIENT_LIST, so only the whole-desktop capture sees it; geometry.txt
# locates it by its override_redirect flag. The desktop image photographs the owner's entire screen and never outlives
# the cut. Caller: toast-black-witness.sh (allowlisted in tools/check-capture-callers.sh); toast-hold-test.sh uses popup_cut.

# Cut the toast out of a desktop capture and report its non-black fraction, then DELETE the
# desktop image. Prints "<w>x<h>@<x>,<y> nonblack=<f>" or "NOTOAST".
cut_toast(){ # $1=tar $2=label
  python3 - "$1" "$OUT" "$2" <<'PY'
import sys, tarfile, io, os
import numpy as np
from PIL import Image
tar, out, label = sys.argv[1], sys.argv[2], sys.argv[3]
try:
    with tarfile.open(tar) as t:
        geo = t.extractfile("./geometry.txt").read().decode("utf-8", "replace")
        toast = None
        for line in geo.splitlines():
            if line.startswith("#") or not line.strip():
                continue
            # split(None, 7), NOT 6. The name is the only field that may contain spaces
            # ("New notification"), so splitting at 6 folds `mapped` INTO the name and the
            # mapped=="1" test can never be true - every toast was silently rejected and the
            # witness reported NOTOAST for four straight rounds while the agent's own log
            # proved toasts were on screen. A parser that cannot match is a check that cannot
            # fail, which is the exact defect this file was rewritten to remove.
            f = line.split(None, 7)
            if len(f) < 8:
                continue
            x, y, w, h, orr, mapped, name = int(f[1]), int(f[2]), int(f[3]), int(f[4]), f[5], f[6], f[7]
            # A toast: override-redirect, mapped, and named by the shell as a notification.
            if orr == "1" and mapped == "1" and "notification" in name.lower():
                toast = (x, y, w, h, name)
                break
        if toast is None:
            print("NOTOAST"); sys.exit(0)
        x, y, w, h, name = toast
        im = Image.open(io.BytesIO(t.extractfile("./screen.png").read())).convert("RGB")
        card = im.crop((x, y, x + w, y + h))
        a = np.asarray(card, dtype=np.int16)
        nonblack = float((a.max(axis=2) > 24).mean())
        card.save(os.path.join(out, f"{label}-toast.png"))   # the TOAST only, never the desktop
        print(f"{w}x{h}@{x},{y} nonblack={nonblack:.3f}")
except Exception as e:
    print(f"UNREADABLE ({e})")
PY
  rm -f "$1"          # the desktop capture never outlives the cut
}

# The guest toast from a `qtest popups` capture (dom0/19): the target qube's override-redirect windows only, each over
# its own rectangle, so no desktop is ever taken. The largest vm-override window is kept as <label>-toast.png.
# Prints "<w>x<h>@<x>,<y> nonblack=<f>", "NOTOAST", or "HIDDEN saver=<s> monitor=<m>" when dom0's screen cannot show it.
popup_cut(){ # $1=tar $2=label
  python3 - "$1" "$OUT" "$2" <<'PY'
import sys, tarfile, io, os
import numpy as np
from PIL import Image
tar, out, label = sys.argv[1], sys.argv[2], sys.argv[3]
try:
    with tarfile.open(tar) as t:
        man = t.extractfile("./manifest.txt").read().decode("utf-8", "replace").splitlines()
        head = dict(kv.split("=", 1) for kv in man[0].split() if "=" in kv) if man and man[0].startswith("# screen") else {}
        if head.get("saver") == "active" or head.get("monitor") in ("Off", "Standby", "Suspend"):
            print(f"HIDDEN saver={head.get('saver')} monitor={head.get('monitor')}"); sys.exit(0)
        best = None
        for line in man:
            f = line.split()
            if len(f) == 7 and f[1] == "vm-override":
                w, h = int(f[5]), int(f[6])
                if best is None or w * h > best[2] * best[3]:
                    best = (int(f[3]), int(f[4]), w, h, f[0])
        if best is None:
            print("NOTOAST"); sys.exit(0)
        x, y, w, h, png = best
        card = Image.open(io.BytesIO(t.extractfile("./" + png).read())).convert("RGB")
        a = np.asarray(card, dtype=np.int16)
        card.save(os.path.join(out, f"{label}-toast.png"))
        print(f"{w}x{h}@{x},{y} nonblack={float((a.max(axis=2) > 24).mean()):.3f}")
except Exception as e:
    print(f"UNREADABLE ({e})")
PY
}
