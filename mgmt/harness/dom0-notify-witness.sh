#!/bin/bash
# DOM0 RENDER WITNESS - did OUR notification actually get PAINTED on the dom0 desktop?
#
# WHY IT EXISTS. Every green result the notify-errors route has ever produced means "the guest
# handed the message to qubes.Notifications and dom0 accepted the call". That is an ACK. The owner's
# standing rule for this work is DONE = PIXELS, NOT ACKS, and by that standard the route had never
# once been shown to work: nothing in the harness had ever looked at the screen.
#
# WHY A DESKTOP CAPTURE, WHICH IS OTHERWISE FORBIDDEN. A dom0 notification bubble is an
# override-redirect window. It is absent from _NET_CLIENT_LIST, so `qtest shot` / local.WinScreenshot
# CANNOT see it - not "is inconvenient for", cannot. This is the same sanctioned exception
# a0-toast-bridge.sh and p3a-etw-gate.sh already carry (.claude/skills/guest-capture). Captures are
# written under scratchpad/ (gitignored) and are never staged; the commit and push hooks content-
# inspect archives and would refuse them anyway.
#
# OURS IS TOLD BY THE QUBE'S NAME. dom0 titles every bubble "<qube>: <summary>", the qube taken from qrexec, so no
# other qube can start a title with "<vm>:" (tools/notify-proxy/README.md). Bubbles from dom0 and from other qubes come
# and go at any moment and are not ours to prevent: they are ignored, never waited out (owner 2026-11-30: «you need to
# ignore random dom0 banners that are not ours, i cannot prevent them from happening»; «the vm name does»).
#
# Usage:  mgmt/harness/dom0-notify-witness.sh <vm> <label> <trigger-command...>
#   <vm>      the guest whose qtest context is used for the capture service, and whose name titles its bubbles
#   <label>   short tag for the evidence files
#   trigger   the command that should cause dom0 to render a notification
# Prints WITNESS=<verdict> and exits 0 only on RENDERED.
set -uo pipefail
cd "$(git rev-parse --show-toplevel)" || exit 2

VM="${1:?vm}"; LABEL="${2:?label}"; shift 2
[ $# -gt 0 ] || { echo "WITNESS=no-trigger-given"; exit 2; }

# vm_lock is RE-ENTRANT (it returns immediately when QWT_VMLOCK_HELD already names this vm), so this
# is a no-op under a lock-holding caller like notify-errors-guest-test.sh and a real lock when this
# is run on its own. Either way two jobs cannot interleave on one subject.
source mgmt/harness/vmlock.sh
source mgmt/harness/desktop-visible-lib.sh   # desktop_struct / desktop_visible - the lock-or-blank check, shared with the other three witnesses
vm_lock "$VM"

OUT="scratchpad/notify-witness/$LABEL-$(date -u +%Y%m%dT%H%M%SZ)"
mkdir -p "$OUT"
say(){ echo "[$(date -u +%H:%M:%S)] witness: $*"; }

cap(){  # cap <name> -> a tar of the dom0 desktop
  QTEST_VM=$VM timeout -k 8 60 ./tools/qtest fullshot "$OUT/$1.tar" >/dev/null 2>&1  # DOM0 RENDER WITNESS: a notification bubble is override-redirect and cannot be captured per-window
  [ -s "$OUT/$1.tar" ]
}

# A LOCKED OR BLANKED DESKTOP DEFEATS THIS WITNESS IN THE WORST DIRECTION: the bubble cannot be photographed over the
# lock, and "nothing appeared" would blame the PRODUCT for the operator's screen lock. (Owner, 2026-09-14: a window "may
# be mapped internally, you just wont see it on actual dom0" - mapped is not visible, and only this witness speaks for
# visible.) The tell: a lock or blank screen is nearly uniform, a working desktop is not; the threshold only separates
# "a desktop" from "no desktop". It is checked on pre.
cap pre || { echo "WITNESS=capture-failed(pre)"; exit 1; }
STRUCTOUT=$(desktop_struct "$OUT/pre.tar")
say "desktop structure: $STRUCTOUT"
_st=$(printf '%s' "$STRUCTOUT" | sed -nE 's/STRUCT=([0-9.-]+)/\1/p')
if ! desktop_visible "$OUT/pre.tar"; then
  echo "WITNESS=undecidable(dom0 desktop blank or locked, structure=${_st} - a bubble cannot be photographed over a screen lock, and calling that 'not rendered' would blame the product for the operator's screensaver)"
  exit 1
fi

say "trigger: $*"
"$@" >"$OUT/trigger.out" 2>&1; trc=$?
say "trigger rc=$trc"
# THE WAIT MUST COVER THE HANDOFF. notifhost, when it is not already the console user, re-runs
# itself in the interactive session via the Task Scheduler and settles before exiting, so the bubble
# lands ~10 s after the call - not the 3 s this used to allow. Measured 2026-09-10: with a 3 s wait
# the pre->post delta was DENSE=1122 (nothing yet) and the bubble turned up in the NEXT interval.
sleep 10
cap post  || { echo "WITNESS=capture-failed(post)"; exit 1; }

# READING THE NAME. "<vm>:" is drawn in the title font of dom0's notifications on this rig (Liberation Serif Bold, 15 px,
# measured from 2026-11-28) and scored by normalized cross-correlation wherever the screen changed between pre and post.
# Measured on the stored captures: a title of ours 0.88-0.90; a testbed qube two letters away (win11-hfp) 0.80-0.82;
# everything else 0.64 or less. So >= 0.85 is ours, 0.75-0.85 is too close to call, below is not ours. A title of ours
# is NEW when its bubble (the title and the lines under it) differs from the same place in pre: an older bubble of ours
# keeps its pixels through its translucency (0.94-1.00 against pre), one that arrived does not (0.30 or less).
#   RENDERED      a new title of ours
#   NOT-RENDERED  nothing the size of a bubble changed; or what changed holds no title of ours or close to it, while
#                 "<vm>:" reads >= 0.85 elsewhere on this desktop, which shows the reader works on it
#   undecidable   a title that arrived reads 0.75-0.85; or "<vm>:" reads nowhere on this desktop (another font or size)
# NOT CAUGHT: a qube whose name is one letter from ours can reach 0.85 (a rendered one-letter change scores 0.89 of an
# exact match); another notice from this same qube arriving in the window; a bubble of ours dom0 moves to another place.
G=$(python3 - "$OUT/pre.tar" "$OUT/post.tar" "$VM" <<'PY'
import sys, tarfile, io
import numpy as np
from PIL import Image, ImageDraw, ImageFont
FONT, PX = '/usr/share/fonts/liberation-serif-fonts/LiberationSerif-Bold.ttf', 15
OURS, NEAR, BAND, FLOOR = 0.85, 0.75, 0.75, 15000
def big(p):
    with tarfile.open(p) as t:
        b=None
        for m in t.getmembers():
            if m.name.lower().endswith('.png') and (b is None or m.size>b.size): b=m
        return Image.open(io.BytesIO(t.extractfile(b).read())).convert('RGB')
try:
    ia, ib = big(sys.argv[1]), big(sys.argv[2])
    fo = ImageFont.truetype(FONT, PX)
except Exception as e:
    print(f"BAD {type(e).__name__}"); raise SystemExit
if ia.size != ib.size:
    print(f"BAD frames-differ {ia.size} {ib.size}"); raise SystemExit
a, b = np.asarray(ia, dtype=np.int16), np.asarray(ib, dtype=np.int16)
d1 = (np.abs(a - b).sum(axis=2) > 30)
del a, b
H, W = d1.shape; bh, bw = 180, 420; best = (0, 0, 0)
for y in range(0, max(1, H - bh), 60):
    for x in range(0, max(1, W - bw), 60):
        v = int(d1[y:y+bh, x:x+bw].sum())
        if v > best[0]: best = (v, x, y)
ga, gb = (np.asarray(i.convert('L'), dtype=np.float32) for i in (ia, ib))
txt = sys.argv[3] + ':'
l, t, r, bt = fo.getbbox(txt)
cv = Image.new('L', (r - l + 4, bt - t + 4), 0); ImageDraw.Draw(cv).text((2 - l, 2 - t), txt, font=fo, fill=255)
tpl = np.asarray(cv, dtype=np.float32); th, tw = tpl.shape
k = tpl - tpl.mean(); kn = float(np.sqrt((k.astype(np.float64) ** 2).sum()))

def name_map(g):
    # normalized cross-correlation of the rendered name at every place in g; a place with almost no contrast scores 0
    gh, gw = g.shape
    if gh < th or gw < tw: return np.zeros((0, 0), np.float32)
    sh = []
    for n in (gh + th - 1, gw + tw - 1):
        while True:
            m = n
            for p in (2, 3, 5):
                while m % p == 0: m //= p
            if m == 1: break
            n += 1
        sh.append(n)
    num = np.fft.irfft2(np.fft.rfft2(g, sh) * np.fft.rfft2(k[::-1, ::-1], sh), sh)[th - 1:gh, tw - 1:gw]
    g64 = g.astype(np.float64)
    c1 = np.pad(g64, ((1, 0), (1, 0))).cumsum(0).cumsum(1)
    c2 = np.pad(g64 * g64, ((1, 0), (1, 0))).cumsum(0).cumsum(1)
    s1 = c1[th:, tw:] - c1[:-th, tw:] - c1[th:, :-tw] + c1[:-th, :-tw]
    var = (c2[th:, tw:] - c2[:-th, tw:] - c2[th:, :-tw] + c2[:-th, :-tw]) - s1 * s1 / (th * tw)
    del c1, c2, s1
    return np.where(var > th * tw * 4.0, num / (np.sqrt(np.maximum(var, 1.0)) * kn), 0.0).astype(np.float32)

def titles(g, x0, y0, floor):
    # places in g (offset x0,y0 on screen) where the name scores >= floor, best first, one per title
    s = name_map(g); out = []
    while s.size and len(out) < 40:
        i = int(s.argmax()); yy, xx = divmod(i, s.shape[1]); v = float(s[yy, xx])
        if v < floor: break
        out.append((v, x0 + xx, y0 + yy)); s[max(0, yy - th):yy + th, max(0, xx - tw):xx + tw] = -1
    return out

def regions():
    # screen boxes around everything that changed between pre and post: 30 px cells with >= 30 changed pixels, joined
    # where they touch, each box widened by one name so a title that straddles its edge is searched whole
    C = 30; gh, gw = (H + C - 1) // C, (W + C - 1) // C
    cell = np.zeros((gh, gw), dtype=bool)
    for cy in range(gh):
        row = d1[cy * C:(cy + 1) * C]
        cell[cy] = [row[:, cx * C:(cx + 1) * C].sum() >= 30 for cx in range(gw)]
    seen = np.zeros_like(cell); out = []
    for cy, cx in zip(*np.nonzero(cell)):
        if seen[cy, cx]: continue
        seen[cy, cx] = True; st = [(cy, cx)]; y0, y1, x0, x1 = cy, cy, cx, cx
        while st:
            py, px = st.pop(); y0, y1, x0, x1 = min(y0, py), max(y1, py), min(x0, px), max(x1, px)
            for qy, qx in ((py - 1, px), (py + 1, px), (py, px - 1), (py, px + 1)):
                if 0 <= qy < gh and 0 <= qx < gw and cell[qy, qx] and not seen[qy, qx]:
                    seen[qy, qx] = True; st.append((qy, qx))
        out.append((max(0, y0 * C - th), min(H, (y1 + 1) * C + th), max(0, x0 * C - tw), min(W, (x1 + 1) * C + tw)))
    return out

new, near, old = [], [], []
for ry0, ry1, rx0, rx1 in regions():
    for v, x, y in titles(gb[ry0:ry1, rx0:rx1], rx0, ry0, NEAR):
        if any(abs(x - q[1]) < tw and abs(y - q[2]) < th for q in new + near + old): continue
        r0, r1, c0, c1 = max(0, y - 4), min(H, y + th + 60), x, min(W, x + 460)
        pa, pb = ga[r0:r1, c0:c1].astype(np.float64).ravel(), gb[r0:r1, c0:c1].astype(np.float64).ravel()
        pa -= pa.mean(); pb -= pb.mean(); den = float(np.sqrt((pa * pa).sum() * (pb * pb).sum()))
        band = float((pa * pb).sum() / den) if den > 0 else 0.0
        hit = (v, x, y, band)
        if band >= BAND: old.append(hit)
        elif v >= OURS: new.append(hit)
        else: near.append(hit)
seen_ours = max([h[0] for h in old if h[0] >= OURS], default=0.0)
if not new and not near and best[0] >= FLOOR and seen_ours < OURS:
    # strips of the whole frame, post then pre: does "<vm>:" read anywhere on this desktop?
    for g in (gb, ga):
        for sy in range(0, H, 360):
            hs = titles(g[sy:min(H, sy + 360 + th - 1)], 0, sy, OURS)
            if hs: seen_ours = max(seen_ours, hs[0][0])
        if seen_ours >= OURS: break
fmt = lambda hs: ','.join(f"{h[0]:.2f}@{h[1]},{h[2]}/band={h[3]:.2f}" for h in hs) or '-'
verdict = ('RENDERED' if new else 'NEAR' if near else 'QUIET' if best[0] < FLOOR else 'OTHERS' if seen_ours >= OURS
           else 'UNREAD')
print(f"{verdict} densest={best[0]} at={best[1]},{best[2]} new={fmt(new)} near={fmt(near)} read_elsewhere={seen_ours:.2f} "
      f"unchanged_ours={fmt(old)}")
PY
)
say "graded: $G"
case "${G%% *}" in
  RENDERED) echo "WITNESS=RENDERED $G evidence=$OUT"; exit 0 ;;
  QUIET)    echo "WITNESS=NOT-RENDERED nothing the size of a bubble changed: $G evidence=$OUT" ;;
  OTHERS)   echo "WITNESS=NOT-RENDERED what changed holds no title '$VM:', which reads elsewhere on this desktop: $G evidence=$OUT" ;;
  NEAR)     echo "WITNESS=undecidable(a title that arrived reads close to '$VM:' but not clearly) $G evidence=$OUT" ;;
  UNREAD)   echo "WITNESS=undecidable('$VM:' reads nowhere on this desktop, so what arrived cannot be told from another qube's bubble) $G evidence=$OUT" ;;
  *)        echo "WITNESS=undecidable(capture-unreadable) $G evidence=$OUT" ;;
esac
exit 1
