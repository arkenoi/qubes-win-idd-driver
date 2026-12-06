# ADR - guest notifications: the toast bridge

Index of the graphics decisions across all ADRs: `docs/ADR-graphics.md`. This file is the contract for its own decisions, in full.

## In plain English

A Windows notification (a "toast") in a seamless qube used to appear as a small window drawn by the guest on
your desktop. Now, by default, it is forwarded to dom0's own notification service and shown the way a
notification from any other qube is shown, and the banner inside the guest is suppressed while the forwarding
connection is up. The guest is not trusted to paint on your desktop; dom0 renders the text under its usual
treatment.

Not every toast can be forwarded. One that carries buttons needs them to work. Since 4.3.31 that choice is
made per notification, by a classifier that looks at the toast's own content, not per application. A short
list of applications whose notifications are always informational (Snipping Tool, Camera, Photos, Security
and Maintenance, the backup reminder) is forwarded even when the classifier cannot answer, and operators can
extend the list per guest - but since the buttons route (§11) a toast of theirs whose verdict has arrived
follows that verdict like any other: a listed application cannot smuggle a toast with buttons to dom0 as text.

Buttons can now travel too (§11). When every button of a toast is one the
bridge can press on your behalf - a link the button opens, or a classic Windows application that registered
the hook the notification system itself calls when you click - the toast is forwarded with its buttons, dom0
shows them as the buttons of its own notification, and your click in dom0 is carried out inside the guest the
way the guest's own click would have been. A toast with a button the bridge cannot press (a Store app's
button, a reply box, a snooze, a button that works in the background) stays a guest window, whole: a toast is
never forwarded with half its buttons. If a click cannot be carried out after all, the guest's own banner is
shown again if it is still there, and otherwise dom0 tells you that the action did not run.

Whenever the bridge is unsure, the toast keeps the old guest-window path: an unknown application, no verdict
within about six seconds, the connection down, a Windows build whose notification database looks different. A
notification may lose its dom0 rendering, never its delivery. Dismissing the dom0 copy clears it in the guest
too. Agent faults travel to dom0 on a separate, bounded route that these switches do not affect. All switches
are read once when the agent starts, and dom0's settings win over the guest's.

The first toast of an application routed by the classifier used to appear twice, because the guest banner was
already on screen when the verdict arrived. Now the agent does not show the banner window at all until that
toast's own verdict is in (§10): forwarded, it is never shown; kept on the window path, it is shown at once; no
verdict within about three seconds, it is shown and the fall-back is logged. Windows' per-application banner
setting is no longer touched. In non-seamless mode, where the guest's banner is visible inside the desktop window,
the bridge forwards nothing, so no toast is shown twice there either.

Windows has a privacy switch, per user and for the whole device, that says whether apps may read your
notifications. The bridge reads every notification, so the switch governs it. If you set it to Deny, the bridge
will not start, even on a Windows build that would let it through. Instead it tells you which setting stopped
it, and it stays down until the agent next starts (§12, decided 2026-11-13, not built yet). Your notifications
then keep appearing as guest windows, so none is lost.

How one toast is routed (§2, §3, §7, §8, §11). §10 changes how the banner is suppressed, not the route:

```mermaid
flowchart TD
    A["An application raises a toast in the guest"] --> G{"Gates, read once at agent start (§7)"}
    G -->|"legacy-toasts set, or notify-bridge off"| W["Window path: the banner is an ordinary override-redirect<br/>guest window in dom0, its buttons intact<br/>(managed while the user types into it, §14)"]
    G -->|"bridge on"| H{"Bridge healthy, dom0 connection up?"}
    H -->|no| W
    H -->|yes| L{"Sender's AUMID in NotifyBridgeAllow,<br/>or in the built-in seed (§4)?"}
    L -->|"yes, and the verdict (when it arrives within the passes)<br/>does not refuse its buttons (§11)"| F["Forward to dom0's qubes.Notifications, with the actions<br/>it can carry (§11); the guest banner stays unmapped (§10)"]
    L -->|"yes, but the verdict refuses its buttons (§11)"| W
    L -->|no| S{"Classifier usable? (§8: the wpndatabase<br/>schema matched for this process)"}
    S -->|no| W
    S -->|yes| V{"Verdict within 3 poll passes (about 6 s)?"}
    V -->|"informational, or every banner button<br/>carriable as a dom0 action (§11)"| F
    V -->|"a button the bridge cannot press,<br/>an input, a snooze, a time-critical scenario"| W
    V -->|"no verdict"| W2["Window path, marked seen - never held, never dropped (§3)"]
    F --> D["dom0 renders it; a dismissal is echoed back (§5); a click on one of its<br/>actions comes back and is carried out in the guest (§11)"]
```

## The decisions at a glance

| § | decision | status | since |
|---|---|---|---|
| 1 | A guest notification is dom0's to render, not the guest's to draw | ACCEPTED | 4.3.30 |
| 2 | The route is decided per toast; the allowlist is a shortcut, not the gate | ACCEPTED | 4.3.31 |
| 3 | Misrouting fails open, never closed | ACCEPTED | 4.3.30 |
| 4 | The allowlist ships with a conservative seed, not empty and not everything | ACCEPTED | 4.3.30 |
| 5 | The dom0 notification is the copy; the guest Notification Center stays in sync | ACCEPTED | 4.3.30 |
| 6 | Error reporting is a sibling route, not this one | ACCEPTED | 4.3.30 |
| 7 | Every gate is read once, at agent start | ACCEPTED | 4.3.30 |
| 8 | When the classifier cannot trust its inputs, it stops classifying | ACCEPTED | 4.3.31 |
| 9 | The allowlist is a guest-side convenience; the switches that matter are dom0's | ACCEPTED | 4.3.30 |
| 10 | The guest banner is suppressed by not mapping it, never by ShowBanner | ACCEPTED (owner, Jev); built for 4.3.35, guest acceptance owed | 2026-10-04 |
| 11 | A toast's buttons travel to dom0 as actions, and a dom0 click is carried out in the guest - all of them or none | ACCEPTED (owner, 2026-10-31); shipped - 4.3.36 carries seven fixes to the buttons a forwarded notification carries | 2026-10-31 |
| 12 | An explicit Deny of notification access stops the bridge by its own reading: it says why and stands down | ACCEPTED (owner, Jev 0.95); not built | 2026-11-13 |
| 13 | Stacked toasts | ACCEPTED (owner), AMENDED 2026-11-28 | 2026-11-24 |
| 14 | A window-path banner the user types into is managed while it holds dom0's keyboard focus | ACCEPTED (owner, 2026-12-04); built, any-click trigger (gap below) | 2026-12-04 |

Status words and the section format are defined in `docs/ADR-README.md`.

---

## The decisions in detail

Where the details live:

| record | content |
|---|---|
| `docs/DESIGN-toast-bridge.md` | the bridge's mechanism, the options considered (A0/A1/B), phase plan |
| `docs/DESIGN-p3-classifier-impl.md` | the per-toast classifier: signals, call sites, tests |
| `docs/DESIGN-error-notify.md` | the separate error route (`service.notify-errors`) |
| `docs/QVM-FEATURES.md` | the features, their defaults and precedence - authoritative |
| `findings/issues.md` | open defects, among them the first-toast double (P1) that §10 addresses |

## 1. A guest notification is dom0's to render, not the guest's to draw

**Status:** ACCEPTED.

**Decision.** An allowed guest toast is forwarded to dom0's stock `qubes.Notifications` service and rendered
by dom0. The guest's own banner is suppressed while, and only while, the dom0 connection is up. What dom0 then
does with the text - origin marking, sanitisation, its own rate limits - is dom0's stock behaviour for every
qube, not something this project implements or has measured.

**Why.** A toast drawn by the guest is a guest-controlled surface on the user's desktop, the thing the
seamless model exists to bound. Forwarding text to dom0 puts the rendering on the trusted side, under whatever
treatment dom0 already gives every other qube's notifications. The alternative, prettier guest-drawn banners,
buys nothing and widens what a compromised guest can paint.

## 2. The route is decided per toast; the allowlist is a shortcut, not the gate

**Status:** ACCEPTED, shipped in 4.3.31. Before it, an app in neither the allowlist nor the classifier's
reach was skipped outright; this decision replaces that.

**Context.** An allowlist can only route apps somebody enumerated, and nobody enumerates the app that fires
the toast in front of a user. The property that decides whether dom0 can safely render a toast is
INTERACTIVITY - does acting on it require its buttons - and that is a property of the toast, not of the app
that sent it.

**Decision.**

1. Every toast that is not already allowlisted is classified from its own content. `verdict=bridge` forwards
   it to dom0 and suppresses the guest banner; `verdict=window` leaves it on the ordinary guest-window path
   with its buttons intact.
2. An AUMID in `NotifyBridgeAllow` is forwarded without waiting for a verdict. The allowlist is a per-app
   shortcut for senders whose toasts are known to be informational, saving the classification round trip.
   **CORRECTED 2026-10-07 (§11, guest finding):** the shortcut no longer forwards a toast whose verdict has
   arrived against that verdict - an allowlisted toast with buttons the bridge cannot carry takes the window
   path like any other, and one forwarded with buttons carries them. The shortcut stands only where the
   classifier has not answered within the listing's passes: that toast is still forwarded, loudly logged.
3. **Bound.** A toast with no verdict after 3 poll passes (about 6 s) takes the window path and is marked seen.
   It is never held indefinitely and never dropped.

**Scope.** WHICH inputs the classifier has, and what they carry on each Windows build (the ETW payload on 11;
signal-only on 10 with the payload read from `wpndatabase.db`), is implementation and lives in
`docs/DESIGN-p3-classifier-impl.md`. The decision here is only that the VERDICT routes, and that a missing or
untrustworthy input fails open (§3, §8) rather than changing the route.

**Evidence.** Measured on win11-nfy (package 4.3.30+agent.54347f15b43e, `mgmt/harness/classifier-route-probe.sh`,
2026-09-23): an informational toast from a non-allowlisted app was classified `verdict=bridge` and routed to the
bridge; a buttoned toast from a different non-allowlisted app was classified `verdict=window` and stayed on the
window path; deferrals stayed inside the cap. That measurement covered the ROUTE, not the absence of the guest
banner; the banner defect it missed is §10's subject.

## 3. Misrouting fails open, never closed

**Status:** ACCEPTED.

**Decision.** Anything the bridge is unsure of - an unknown app, an unhealthy bridge, a classifier that cannot
decide, a dom0 connection that is down - keeps the guest-window path. A notification is never dropped to
satisfy the bridge.

**Why.** The failure the user would never forgive is a notification that simply vanishes. Fail-open means the
worst case of a bridge defect is the behaviour that shipped for years. That is why the classifier does not have
to be right to be safe; it only has to be right to be *useful*.

## 4. The allowlist ships with a conservative seed, not empty and not everything

**Status:** ACCEPTED.

**Decision.** With `NotifyBridgeAllow` unset, a small built-in seed of reliably informational apps is used:
Snipping Tool, Camera, Photos, Security & Maintenance, the backup reminder. Operators extend it per guest,
using `notifhost --dump-aumids` to see what a guest actually emits.

**Why.** An empty allowlist would have meant the bridge forwarded nothing on a guest nobody had configured:
the feature present, running, and inert. A seed makes it demonstrably alive on first boot. Seeding
*everything* would make every app bannerless the moment the bridge connects, ahead of any verdict about its
toasts; the seed is a shortcut for senders known to be informational (§2), so it may only contain senders that
are.

## 5. The dom0 notification is the copy; the guest Notification Center stays in sync

**Status:** ACCEPTED.

**Decision.** A dismissal in dom0 is echoed back to the guest, so an action taken on the dom0 copy is reflected
in the guest's own Notification Center.

**Why.** Two independent copies of the same notification is worse than one in the wrong place: the user clears
it in dom0 and the guest still believes it is pending. Sync is what makes forwarding a move rather than a
duplication.

## 6. Error reporting is a sibling route, not this one

**Status:** ACCEPTED.

**Decision.** `service.notify-errors` raises ACTION-severity agent faults to dom0 as notifications, through the
same helper but a different path (`--notify-file`, one-shot). It is bounded - once per distinct error per boot,
at most 8 per boot, secret-shaped text refused - and it is **in addition to** the guest log line, never instead
of it. `service.legacy-toasts` does not affect it.

**Why.** A fault the operator never sees is a fault that does not get fixed, and a log line inside a guest
nobody opens is that. Bounding it keeps a failing guest from becoming a notification storm. Keeping the log
line means the evidence survives even when qrexec, which this route rides, is down.

**WHICH FAULTS MAY USE IT is decided by `docs/ADR-supervision.md`, not here** (added 2026-10-24, after this
route carried two false notifications about a capture helper). That ADR's §7 makes a deliberate stand-down
ultimate - a helper absent because we asked it to stop raises nothing on this route at all - and its §8 bounds
what a supervisor may do before it reports. Its §3 also holds that a DEATH is reported once, by the one death
reporter; this route carries the agent's own faults, so the de-slice complaint yields to a death report in
flight (`QgaDesliceOwnedByDeath`) rather than making a second row for one situation.

**STILL OPEN.** `QERR_SEV_ACTION` is on 10 of our 11 rows, with 1 `DEGRADED` and none informational, so this
route currently phrases almost everything as a user action and most rows name our own components. Owner,
2026-10-24: *"why does user care about all this fucking inner mechanics at all"*. The triage into real user
actions and operator facts (log + a dom0-queryable health state) is owed; it is recorded in ADR-supervision §8
and tracked in `findings/issues.md`.

## 7. Every gate is read once, at agent start

**Status:** ACCEPTED.

**Decision.** `NotifyBridge`, `NotifyErrors` and `LegacyToasts` are read at agent init from the registry and
then qubesdb, with dom0 winning. Changing one takes effect at the next agent start.

**Why.** The project's standing rule: a capability is settled at start and never re-read, so a transient
failure to read a gate cannot silently downgrade a running guest. It also makes the log line at init the
single authoritative statement of what this boot is doing.

## 8. When the classifier cannot trust its inputs, it stops classifying

**Status:** ACCEPTED.

**Context.** The per-toast classifier reads `wpndatabase.db`, whose schema is undocumented and owned by
Windows.

**Decision.** A missing table or column is treated as PERMANENT for the life of the process: the shadow
classifier is disabled for that run, logged once and loudly
(`WPNDB SCHEMA MISMATCH: ... (shadow classifier disabled for this run, fail-open)`), and every unlisted toast
then takes the window path. Allowlisted apps are unaffected; they never needed a verdict.

**Why.** The alternative is worse in both directions: retrying a query the OS will never satisfy turns every
toast into a stall, and guessing at a changed schema would route notifications on a misread. A Windows build
that moves the schema must degrade to the behaviour that shipped for years, not to a coin flip. And it must SAY
so, because a silently disabled classifier looks exactly like a classifier that decided "window" every time
(the standing rule: a fallback that fires is an anomaly and is logged).

## 9. The allowlist is a guest-side convenience; the switches that matter are dom0's

**Status:** ACCEPTED.

**Decision.** `NotifyBridgeAllow` lives in the guest registry and is extended by whoever administers that
guest, on the evidence of `notifhost --dump-aumids`, for senders whose toasts are informational. dom0 keeps the
controls that decide whether anything is forwarded at all (`service.notify-bridge`, and `service.legacy-toasts`,
which wins), and dom0's own qrexec policy decides whether the qube may reach `qubes.Notifications` in the first
place.

**Why.** A list of application ids is a routing convenience, not a privilege boundary: a guest that can write
its own HKLM can widen it, so nothing may depend on it being honest. What that buys the guest is bounded by
design: its text reaches dom0 only over a service dom0 policy already governs, and it is rendered by dom0 under
the treatment dom0 gives every qube. Putting the list in dom0 would dress it up as a control it is not, and
would make a per-guest, per-application list a policy edit.

## 10. The guest banner is suppressed by not mapping it, never by ShowBanner

**Status:** ACCEPTED (owner: "i thought we agreed on design, delay and everything"; Jev), 2026-10-04; proposed by Jev
2026-10-01. In 4.3.35 (owner 2026-10-06: "switch to toast-fix"), with rule 5's case as a known failure (see Cost); the guest
acceptance (`mgmt/harness/toast-hold-test.sh`, control first) passed every other case.
The defect it fixes is the first-toast double, P1 in `findings/issues.md` (owner 2026-10-04: "first toast shown twice is
fucking ugly P1").

**Context.** Two defects measured on 2026-10-01 come from the per-application `ShowBanner=0` switch the bridge wrote:

- It was set only when a toast was forwarded, so the first classified toast of an app was already on screen and reached
  dom0 twice: the guest banner (captured as a window) and the dom0 notification. Seen by the owner 2026-10-01 ~11:59 on
  w11-ds (Windows Security, "Microsoft Defender summary"). After every bridge restart it happened again.
- It stayed set until the bridge exited, so a later toast of the same app whose own verdict sent it to the window path
  was shown nowhere: a misroute that fails CLOSED, against §3.

Measured 2026-10-04 on retail Windows 11 26300 and Windows 10 19045: ONE ShellExperienceHost banner window
(`Windows.UI.Core.CoreWindow`, "New notification") serves every toast of the session; in that probe the shell showed
banners one at a time, first in first out, a queued one seconds after its arrival. A new banner arrives either by a collapse-and-grow
cycle or in place (same rectangle, a burst of location changes). The card's UI Automation tree names it by
non-localized ids: `NormalToastView` (the card), `SenderName`, `Title` (11) or `TitleText` (10), `MessageText`. So a
banner is identified by its content, never by its window or by arrival order alone.

**Decision.**

1. The agent keeps each toast's banner window unmapped in dom0 until THAT toast's verdict is known: `bridge` (or
   `forwarded`) - never mapped; `window` - mapped at once; none within 3 s - mapped, and the fall-back is logged loudly
   (`QGATOASTHOLDLATE`). A double is better than a loss; neither is the target.
   **WITHDRAWN by §13** (2026-11-24): the 3 s fall-back that maps a banner whatever dom0 shows, and the ranking. The
   ranking was never the owner's; the owner's words were «make sure nothing is lost, but no doubles» (2026-09-13).
2. The bridge no longer writes `ShowBanner` (a sweep still restores markers older versions left). It publishes one
   record per listed notification - content identity hashes (sender, title, message; normalized the same way on both
   sides), verdict pending/bridge/window/forwarded, arrival tick - into a section the agent created, and signals an event
   the agent's main loop waits on. The agent signals one back, which the bridge's main loop waits on, after every claim
   it wins for the bridge (§13) and when it first marks a `window` record shown (§11, the record settles then; owner
   2026-12-05, TOASTWINDOWSETTLELATE). Nothing polls.
3. Matching is by content; arrival order only breaks ties between identical texts - by arrival tick, then by the
   record's publish sequence, never by its position in the ring (which reorders across a wrap). A record with the same
   sender and title but another message is taken only when it is the unique such candidate. A banner re-claims the
   record it already consumed only when a later reading COMPLETES the earlier one (same sender and title, the message
   empty before or a prefix of the new one); other content in the same window is a new toast and must match its own
   record or fail open. The identity is read in the UI Automation raw view, on the toastcrop worker, bounded.
4. A suppression is not final: a record that turns `window`, a bridge that dies before dom0's acknowledgement (unless
   the record says `forwarded`), and a suppression not acknowledged within 3 s each show the banner after all, loudly.
   A dead bridge's unacknowledged records read as `window`. **WITHDRAWN by §13** (2026-11-24) wherever such a show can
   put the toast in both places: that end is a defect, not a decision.
5. While a newer record is still `bridge` or `pending`, a displayed window-path banner is unmapped before an in-place
   swap can paint (pre-emption), bounded (3 s for `pending`, 15 s for `bridge`, never while the bridge is down).
   WITHDRAWN by §13.
6. Only the banner is held: the ShellExperienceHost banner surface (a surface >= 90 % of the screen is not one); a window
   with no toast card in two reads at least 250 ms apart is a flyout and is shown at once.
7. Nothing runs at rest: deadlines are armed only while something is held, suppressed or pre-empted.
8. In non-seamless mode the agent publishes the mode in the section header and the bridge forwards nothing: every toast
   takes the window path there, its banner visible inside the desktop window (Jev 0.95).

Implementation: `agent/gui-agent/toastident.h` (the contract both binaries compile), `toasthold-core.h` (the state
machine), `toasthold.c`, every UI Automation call in `toastcrop.c`, `tools/notifhost/notifhost.cpp`.

**Why.** In seamless mode the user sees a guest banner only because the agent maps its window into dom0, so not mapping
it is the whole suppression; nothing in Windows' settings has to change, and every uncertain case falls to mapping the
window - the behaviour that shipped before. Owner: an occasional ~3 s delay on a first toast is fine, a flash is not.
Jev 2026-10-01: agent-side hold 1.00 against per-toast ShowBanner toggling and RemoveNotification after forwarding
(0.00); fails open by construction 0.89. Two independent reviews of the implementation (2026-10-06) found a flash path
(pre-emption released during an identity read), a loss path (a suppression that ignored a later `window`), a permanent
pre-emption for an unreadable card, an unpaced not-a-banner verdict and a pixel-based size cut; all fixed, each with a
defect knob in the offline suite. Jev on the result: no doubles 0.79, the bounds are failure states 0.94, nothing at
rest 0.71, nothing lost 0.54, top residual an identity mismatch on real banners (measured by the guest test).

**Cost.** A first toast waits for its verdict: the identity read plus the verdict latency, at most 3 s, then shown. A
window-path banner followed within its display time by a bridged toast USED TO lose its dom0 display (it stayed in the guest's
Notification Center) - measured 2026-10-06: withdrawn 20 ms after it was mapped, or, when the newer record was already there,
never mapped at all. That was against the owner's rule (no flash, nothing lost); 4.3.35 shipped it as a known issue by the
owner's decision, for 4.3.35. **Rule 5 is now replaced by swap-edge gating (below): the banner keeps its display and its
frames are held instead, so it is no longer withdrawn ahead of the toast that takes the window.** A flyout (Quick Settings, volume, clock) appears up to ~250 ms plus one read later.

**Evidence.** Offline: `agent/gui-agent/toasthold_test.c` (176 checks, as C99 and as C++17) and
`tools/notifhost/toasthold_bridge_test.cpp` (25 checks), every defect knob (15 + 2) seen to fail; CI builds and runs
both suites. On a guest (`mgmt/harness/toast-hold-test.sh`, win11r, 2026-10-06): the build without the hold doubled the
first classified toasts and lost a window-path one (the detectors seen to fail); the hold build (37499041570) passed 17 of 18
rows - forwarded toasts never mapped (held 78-375 ms), window-path toasts shown, a shared-window pair bridged-then-window clean,
non-seamless forwarding nothing - and failed only rule 5's case.

**Open.** Not fixed by this section: a toast whose banner timed out before a correction is only in the guest's
Notification Center; the identity of system toasts whose display name differs between the notification database and
the card is unmeasured (a mismatch fails open: the double returns, logged).
**WITHDRAWN by §13.** **DECIDED AND BUILT 2026-10-31: rule 5 is replaced by swap-edge gating.** The displayed window-path banner stays MAPPED and
that window's frames are held back until a fresh identity read says which toast it now carries. The measurement this section
was waiting on - "whether the capture path can hold back one mapped window's frames" (Jev 0.75) - is taken, from source:
`SendWindowDamageEvent` has exactly ONE definition (`agent/gui-agent/send.c`, declared in `send.h`), every forwarding path
goes through it (the WGC per-window damage callback on the capture thread, plus ~18 sites in `main.c`), and it ALREADY drops
a rect there - the negative-geometry refusal, counted and logged. So the hold needed no new mechanism and its inheritance is
provable by there being a single definition rather than by visiting call sites. On that measurement Jev moved swap-edge
gating from 0.44 to 0.79, against the 0.44/0.36/0.08 of 2026-10-06.

Why holding frames is the right semantics: Windows toasts reuse ONE banner window, which is why rule 5 unmapped rather than
leaving toast B's pixels inside the window dom0 was told is toast A. But the pre-emption fires on the mere EXISTENCE of a
newer unconsumed record - measured 4.47 s before that toast's content arrived - so the cure ran far ahead of the disease and
the banner was simply lost. Gated, dom0 keeps the frame it has, which IS the displayed toast, correctly attributed, while the
shared window is repainted underneath with content dom0 never sees.

Four decisions, each measured rather than assumed:

* **The gate is applied at the swap edge, not only on the pre-emption decision** (Jev 0.97). The pre-emption's 3 s bound can
  lapse before the queued toast actually takes the window, and then the swap frame goes out. So the frame gate is also closed
  on the content-change notice from the WinEvent hook thread - the earliest thing the agent learns about the shared window
  being repainted - but only for a banner that is already decided and shown, because gating a banner that is still sliding in
  would hold the frames of its own animation. This leak is not new: the gap between Windows repainting the shared window and
  the tracking pass unmapping it exists for every content swap, and the grader already carries it as `double_flash`. Rule 5
  had been hiding it by unmapping the window seconds earlier for an unrelated reason.
* **The release repaints, and WHERE it repaints depends on the feed** (Jev 0.98 for the visible region
  against 0.02 for a full-window send with the trade merely recorded). Held frames leave dom0 holding the
  frame from before the hold, and nothing else re-sends the current content - so without a repaint dom0
  would show the PREVIOUS toast's pixels in a window the guest has already repainted with the next one,
  which is exactly the misattribution rule 5 existed to prevent. A **per-window** WGC capture contains
  only its own window, so a full-window damage cannot bleed anything in: it is sent at once, on the
  tracking pass. A **slice-fed** window takes its content from the composited desktop, where the pixels
  under a higher window belong to that window, so a full-window send would hand this window their pixels -
  the bleed whose recorded symptom is "corrupts a menu's host window on hover". That case is paid from
  main.c's existing region-aware release, which sends `rgnVisible`, this window minus the area claimed by
  higher windows. The first version of this fix sent the full window in both cases; the review finding
  against that send was already in `main.c`, two screens from the line being copied.
* **Bound expiry ungates and forces that same repaint** (Jev 0.82, 0.81 on re-ask). It needs no case of its own: past
  `TH_HOLD_BOUND_MS` / `TH_PREEMPT_WINDOW_MS` the pre-emption is no longer wanted, so it arrives as a plain show with the gate
  open. The repaint is mandatory - held frames left dom0 with a stale one and nothing else re-sends the current content, so
  without it "ungated" would mean "frozen".
* **Direct-capable per-window capture only** (Jev 1.00). `vchan-handlers.c` passes `window == NULL` for whole-desktop damage,
  so on the composite path one window's frames cannot be held back - the frame IS the screen. A composite guest keeps rule 5's
  behaviour. No composite fallback on direct-capable guests is the standing rule anyway, but the limit is stated here rather
  than discovered later.
* **Running out of gate slots falls back to rule 5, never to forwarding.** Four lock-free slots, idempotent, read with plain
  loads on the capture thread because a per-rect lock there was measured as the dominant tail cost of ProtoTrace itself
  (580 ms against 66 ms, FINDINGS 2026-08-12). If no slot is free the banner is unmapped - a loss, which is bad, rather than
  a misattribution, which is worse. That line is deliberately left undeclared in the log-sweep baseline so it surfaces.
* **The gate holds the window, not only its damage** (added 2026-11-23, findings/issues.md TOASTSWAPBLACKINDOM0; NOT a Jev
  verdict - design conf 0.36 under the floor - chosen on this section's own "dom0 keeps the frame it has"). The gate dropped
  only `SendWindowDamageEvent`, so a configure and a rebuilt buffer still went out under it. dom0 answers a resize by moving and
  resizing its window and repainting it on the X expose from whatever image it has mapped (`xside.c` handle_configure_from_vm
  -> moveresize_vm_window, process_xevent_expose -> do_shm_update); handle_window_dump maps a buffer without repainting it, and
  the rebuild's own damage is the one the gate drops. Toast-hold 2026-11-23, build 4.3.47.1459: the shell reshaped a banner
  364x109 -> 396x43 -> 364x109 under the gate, both rebuilds went out, the last buffer held only rows carried from zeroed ones,
  and dom0's capture showed a black window in the red frame at the clamped y=1331. So while a banner dom0 has MAPPED is gated,
  its configure and its buffer rebuild are withheld as well; after the ungate the debt sweep announces the resting geometry,
  queues the tracking pass that rebuilds a buffer of another size, and the repaint is paid only on a buffer of the live size.
  An unmapped banner keeps announcing its geometry, because its re-map lands at the last one announced. Cost: for the gate's
  duration (measured 15 and 78 ms; bound 3 s) dom0 shows the previous toast where it was, not the shell's reshaping of it.
  Not covered: a swap that ends at another size still gets a rebuilt buffer that holds only carried rows until its first
  frame. Unproven on the rig when written.
* **A blank frame never enters a painted banner's buffer** (added 2026-11-23, findings/issues.md TOASTSWAPBLACKINDOM0; NOT
  a Jev verdict - design 0.60 at conf 0.47, cause 0.49 against insufficient 0.46 - chosen on the owner's "no flash" and on
  redesigning from the acceptance criterion, a black dom0 banner, rather than from the gate's timing). The granted buffer
  is the image dom0 maps and re-reads on any damage, on the release repaint and on an X expose; the gate withholds none of
  the copies into it, and the notice that closes it follows the swap's first frame. Toast-hold geo5 on agent ca80ce2: the
  gate opened 47 ms with no frame dropped and no configure or rebuild, yet dom0's capture between the first toast's and
  the second's was black, 0 of 37800 pixels lit inside its frame, while the only damages dom0 received were at 225503.853
  (54 ms before the notice), the release repaint and .971. So once a toast banner's buffer holds painted content, a broker
  frame that fails `SlicePainted` (the first-map hold's predicate) is consumed and not copied - no damage, dom0 keeps the
  last painted frame - and `QGATOASTBLANK` names each one. Not covered: a PAINTED first frame of the next toast before the
  notice (the inherent limit below, now narrowed to it); a high-contrast card that `SlicePainted` reads as black leaves
  dom0 on the previous frame, logged per frame. Unproven on the rig when written.

**Cost, measured.** The hold lasts one identity read: median 218 ms, p90 1109 ms, max 4953 ms over 2351 `held_ms` samples in
the run data - so most holds resolve well inside the 3 s bound, and the max exceeds the "at most 3 s" stated above, which is
what the bound is for. Frames dropped per episode are counted and reported once, on the resume line, never per frame.

**Open, and honest about it.** A **slice-fed** banner's release repaint waits for the next capture frame,
and on a direct-capable guest at rest none arrives (`CaptureAcquireTimeout` returns `INFINITE` so that a
desktop at rest cannot wake the capture thread). So if painting stops within the identity read's latency of
a swap, a slice-fed banner can hold dom0's pre-hold frame until something paints again. Per-window captures
are unaffected - they are paid on the tracking pass, unconditionally.

A second limit is **inherent and will not be designed away**: the hook event that closes the gate *follows*
the paint it reacts to, so the gate can never be shut before the first frame of a swap. The agent has no
signal that arrives before Windows repaints the shared window - the module's own note says a banner arriving
in place keeps the same rect, so "the event is the only signal". What the gate removes is the rest of the
swap, not its first frame, and a swap for which no change notice arrives at all is not covered either. (2026-11-23: a
first frame that is BLANK no longer reaches dom0 - the frame's own content is judged at the copy, see "A blank frame
never enters a painted banner's buffer" above; what stays inherent is a first frame painted with the next toast.) Jev,
asked directly whether the implementation closes the leak, answered 0.58 - above its earlier 0.37 and still
under the floor, which is the honest reading: narrowed, not eliminated. The gap itself is not measured:
no guest capture on this disk contains a content swap on a held banner, because those lines only appear on a hold build under
the toast campaign. Jev named it the one missing measurement (0.54, conf 0.39). The instrument is now in place - the
`QGATOASTGATE` pair plus the content-changed line are three timestamps on the same window - so the next guest run yields it.
Acceptance remains the failing guest row S3ii-1 in `mgmt/harness/toast-hold-test.sh`.

## 11. A toast's buttons travel to dom0 as actions, and a dom0 click is carried out in the guest - all of them or none

**Status:** ACCEPTED (owner, 2026-10-31: the all-or-none action route is the shipped behaviour, and the
"stays a guest window" reading of §2 for every toast with buttons is superseded by this section). Shipped: the
route is in the release builds, and `docs/RELEASE-NOTES-4.3.36.md` records seven fixes to the buttons a forwarded
notification carries. History of the decision: queued by the owner 2026-10-02 ("an ok/cancel choice can be
backrouted?", "how feasible is it to re-render toast xml to dom0 actionable notification?" - "queue it after the
acceptances and gwecks update fix"); scope by Jev 2026-10-02 (1.00: text + buttons + default click, back-route
protocol 3.7/4 and Win32 COM-activator 2.8/4 actions, UWP 0.0, system/background 0.1); the capability question by
Jev 2026-10-06 (0.76); the failure handling by Jev 2026-10-06 (0.71); built 2026-10-07 on `feat/toast-actions`.
The guest test named below has no record in this repo as of 2026-10-31; the status above is the owner's decision,
not that test.

**Context.** §2 keeps every toast with real-choice buttons (the classifier's row 4) on the window path, because the
bridge sent dom0 no actions and could not have carried a click back. The stock dom0 proxy can: it relays the guest's
action list (key/label pairs, keys validated by `is_valid_action_name`, labels sanitized) to dom0's daemon when that
daemon advertises `actions`, and relays the daemon's `ActionInvoked{id, action}` back to the guest over the same
connection (`findings/issues.md`, the P3 entry of 2026-10-02; upstream `lib.rs` / `notification-proxy-client.rs`).
What a click does in Windows depends on the button's activation type: a `protocol` button launches a URI; a
`foreground` button of a classic (unpackaged) Win32 app makes the shell CoCreate the app's registered toast activator
(`HKCR\AppUserModelId\<AUMID>\CustomActivator`, or `System.AppUserModel.ToastActivatorCLSID` on the Start-menu shortcut
that carries the AUMID) and call `INotificationActivationCallback::Activate(aumid, arguments, inputs, count)`; a
packaged (UWP) app's activation is a UWP activation nobody else can make; a `background` button runs the activator
without a window; `system` snooze is shell-internal; an `<input>` needs a surface dom0 has no field for. The
`arguments` string is the app's own, read from the toast's payload XML the classifier already has.

**Decision.**

1. **Scope.** Carried: PROTOCOL activations (a button's `arguments`, the toast's `launch`), launched in the guest with
   `ShellExecute` as the user; Win32 COM-ACTIVATOR foreground activations (`activationType="foreground"`, the schema
   default) of an UNPACKAGED sender with a registered toast activator, carried out with the shell's own call. Not
   carried, on the window path exactly as before: packaged (UWP) foreground or background activation, background
   activation of any sender, system actions other than dismiss, inputs (rows 1-2), time-critical scenarios (row 3),
   anything unrecognised.
2. **All or nothing** (owner: no doubles, nothing lost; never half-way). A row-4 toast is forwarded, WITH its actions,
   only when every banner button can be carried; one button that cannot keeps the whole toast on the window path, where
   its buttons work. Rows 5 and 6 are forwarded as before and carry what they can; a button that cannot be carried (a
   protocol button without a launchable URI) sends them to the window path too. The default click is an enrichment:
   carried as the `default` action when it can be, otherwise omitted and the reason logged - what shipped since 4.3.30.
   **The activator lookup never delays a route that does not depend on it, and never scans per sender** (guest-test
   regression 2026-10-07: a cold 3.4 s lookup for a sender without an activator pushed an informational toast's verdict
   past the listing's budget and it lost forwarding; the fix's background per-sender scan then still tripled the first
   toast's classifier latency - 1375 ms against 157-437 ms - by competing with the classifier on a 2-vCPU guest). The
   Start menu is read ONCE per bridge run, when the bridge starts, by a thread at the lowest priority in background mode,
   into a complete map AUMID -> ToastActivatorCLSID; per sender the lookup is a registry read (CustomActivator) plus a
   map read - microseconds, on the classifier's thread. A sender in neither reads none; a miss against a map older than
   10 minutes refreshes it once (never more than once per 10 minutes, the old map serving meanwhile). While the map is
   not built yet - the first seconds of a run - a sender the registry does not know is unknown: an informational toast
   is published at once without its default click (logged), only a row-4 toast with COM buttons waits for the scan,
   within the listing's own budget (750 ms), and takes the window path past it.
   **The allowlist never forwards a toast against its plan** (guest finding 2026-10-07: a row-4 toast from an allowlisted
   sender reached dom0 as text while the hold suppressed its banner). With its verdict in hand an allowlisted toast
   follows its plan like any other - forwarded with its actions, or the window path when the plan refuses; while the
   verdict is pending it waits within the listing's passes; only a toast whose verdict never comes is forwarded without
   a plan, as the shortcut's contract for a classifier that cannot answer, logged loudly (`ALLOWLIST ... WITHOUT a
   verdict`). An allowlisted informational toast therefore goes out on the first pass that has its verdict - the pass
   after its listing, tens of milliseconds later - and never waits for a lookup. The `SENT` line carries an assertion:
   a row-4 toast sent with `actions=none` logs `ANOMALY`.
3. **Keys are the bridge's** (`default`, `b0`..`b4`), never the toast's; labels are the buttons' `content`. The toast is
   forwarded WITH its actions regardless of dom0's daemon (the guest cannot learn whether it renders actions; the stock
   Linux client advertises them unconditionally too); the `SENT` line says what went.
4. **Bounded.** One table of forwarded toasts with actions, keyed by the proxy's id: 64 entries, a 1 h TTL, removed 5 s
   after dom0 dismissed the notification (reasons 2 and 3; an expiry keeps it - a daemon that lists notifications still
   lets the user click), cleared on connection loss (dom0 ids are per connection, like the dismissal table). A burst
   coalesced into one dom0 notification (more than three new toasts) never carries actions: an actionable toast inside
   it takes the window path. If no banner shows it there and the agent claims it, it goes to dom0 on its own row WITH the
   plan it was routed with; a claimed toast is never coalesced (owner 2026-12-06, «okey, implement C»).
5. **A click** (`ActionInvoked{id, key}`, the id being the one the proxy's `Id` reply gave that notification - the id
   space `Dismissed` uses too; the table entry exists before the frame is sent and learns the id from that reply) runs
   in a SHORT-LIVED CHILD PROCESS of the bridge (`notifhost --act-exec <file>`, same user and session, started with
   CreateProcess): the URI launch or `CoCreateInstance(CLSCTX_LOCAL_SERVER)` + `Activate(aumid, arguments, nullptr, 0)`,
   its exit code the outcome (0 carried out, 2 failed with the HRESULT in its own `ACTEXEC` log line). **Every click
   reaches an outcome within 30 s whatever the activation does**: a server that never comes up or never returns from
   `Activate`, a hung ShellExecute handler, leave a process the main loop TERMINATES at the bound - reporting the click
   as failed (rule 6) in the same step, exactly once - never a thread the bridge would carry for ever and could not
   cancel. The main loop keeps each child's handle in its wait array (its exit wakes the loop) and its bound on the
   deadline machinery. At most 4 children at once; a click refused by that cap is a failure too (rule 6), never
   silence.
6. **A failed click** turns the toast's hold record `window`: the agent reopens the banner if it is still displayed
   (rule 4 of §10) and writes the record's own SEQUENCE into the record's agent field - the one record field the agent
   writes; a sequence and not a flag, because the agent's store races the bridge's reuse of the slot and a late flag
   would read as the next toast's banner shown. No mark for that sequence within 2 s, or a record already gone from the
   ring, means there was no banner to reopen: dom0 gets an ERROR notice (stays until dismissed) that names the button
   and the toast and says the action did not run, retried while dom0 is unreachable for at most 60 s, then given up
   loudly. Every outcome is an `ACTION` line.
7. **Logs.** `CLASSIFY` gains `actions=` (what the forward carries, `none`, or `refused:<why>`) and `activator=`
   (registry / shortcut / none / cache); `SENT` gains `actions=` and `dom0=`; every window-path `skip` line carries the
   toast's title (the owner's 2026-10-02 fold-in, which ties the UAC A/B cell's skip line to its toast by content).
8. **No new switch.** The route is governed by the gates of §7 and §9 like every forward; nothing is read at runtime.

Implementation: `tools/notifhost/toastactions.h` (the pure rules: plan, table, dispatch, wire shapes, the click
ledger, the bounded lookup hand-off, the choice after a failure), `notifhost.cpp` (the activator lookup on a
short-lived STA thread of its own, bounded at 5 s, cached 10 minutes - the shadow worker keeps its apartment; the
`--act-exec` child and the main loop's spawn/reap/kill pump that also sends the notices; `--resolve-activator` /
`--invoke-activator`),
`agent/gui-agent/toastident.h` (`AgentShownSeq`, `ThIpcAgentMarkShown`, `ThIpcAgentState`; layout, size and ABI
unchanged), `toasthold.c` (the mark), `tools/toastfire` (a real recording activator and the `actionable` /
`protocol` classes).

**Why.** The owner asked for the round trip; the proxy already carries it; only the guest side was missing. The scope
follows what the shell itself does for each activation type: the two carried kinds reproduce the shell's own calls
with the toast's own arguments, the rest cannot be reproduced from outside the shell and misreproducing them would be
worse than a guest window (Jev: UWP 0.0, background 0.1). All-or-nothing is the owner's rule applied to a toast whose
buttons are its purpose. The agent's mark exists because only the agent can see whether a banner is still there: the
bridge sees records, the agent sees windows, and the record is the channel both already share - a bound with a loud
failure state, armed only while a failed click awaits its outcome, is the standing pattern (§10). Capability: forward
anyway (Jev 0.76) because the alternative, a per-boot probe of dom0's daemon, has no channel and would make the route
depend on a guess.

**Cost.** Whether dom0 shows the buttons depends on its notification daemon; on one without `actions` the user sees the
text and acts in the guest's Notification Center, as for every forwarded toast today. A click runs under the bridge's
token, which has no foreground rights: an activated app may not come to the front (a taskbar flash) - to be measured on
the guest. An actionable toast inside a burst of more than three loses its dom0 rendering unless the agent claims it (rule 4). The activator lookup walks
the Start menu once per bridge run (plus at most one refresh per 10 minutes), bounded (depth 4, 4096 shortcuts), at the
lowest priority; a toast arriving before that scan is done and whose route depends on it waits at most 750 ms (past which
it takes the window path that time), an informational toast never - whose default click is then missing until the
sender's next toast; a shortcut installed after the scan is seen at the next refresh. An allowlisted toast is forwarded
one pass (tens of milliseconds) later than before: on the pass that has its verdict. A failed click shows the banner late (within 2 s plus the agent's pass) or
costs one dom0 error notice. A click whose activation never answers is reported failed after 30 s and its process
is terminated (an app that was mid-launch for it may be killed with it; nothing of the bridge is left behind). Every
click costs one short-lived process. A toast with actions stays correlated for up to an hour (64 small entries).

**Evidence.** Offline: `tools/notifhost/toastactions_test.cpp` (150 checks; seventeen defect knobs each seen to fail:
background carried, half-way forward, packaged treated as COM, invalid keys, silent failure, unbounded table, the
table keyed by our sequence instead of the proxy's id, no click bound, the bound reporting the failure but leaving the
hung child alive, a second outcome for a click already reported, no scan-wait bound, an informational toast's route
awaiting the lookup, a pending lookup refusing an informational toast, a pending lookup taken for a registered
activator, a per-sender Start-menu scan on a miss, the scan at normal priority, the allowlist forwarding blind against
the plan), `toasthold_bridge_test.cpp` (+11 checks) and `agent/gui-agent/toasthold_test.c` (+7)
for the agent mark - including the store that races the slot's republish - with the knob
`TOASTIDENT_DEFECT_MARK_BY_SLOT` seen to fail in both; `tools/tests/toastactions-selftest.sh` and
`toasthold-selftest.sh` run the matrices with g++, CI with msbuild. Independent review 2026-10-07 (Jev, five parts)
raised four concerns: the mark race (real - fixed by the sequence-carrying mark), an unbounded activation (real -
fixed in two rounds: first a click ledger bounding the outcome, then - because a stuck in-process thread could still
not be cancelled and would have been leaked - the child process per click that the bound terminates), the id space of
a click (not real: the table was keyed by the proxy's id from the Id reply all along; hardened so the entry exists
before the send), the shadow worker's apartment (a regression risk, not a defect - that thread makes no COM call of
its own; the lookup moved to a bounded thread so its apartment is as before). Guest test of the first package
(toast-hold-test on win11r, 2026-10-07): two findings against the 4.3.35 release - (1) the first informational toast
of a sender without an activator took the window path, its verdict delayed 3.4 s by the cold activator lookup
(release: 16-94 ms), fixed by the non-blocking lookup above; (2) a row-4 toast from an allowlisted sender was SENT
`actions=none` while its banner was held - the allowlist's blind forward, fixed by the plan-following allowlist above.
Everything else matched the release. Second package (3cd22afb): both fixed (17 PASS), one measured regression left -
the first toast's classifier latency 1375 ms against 157-437 ms on earlier builds, the background per-sender scan
(3469 ms) competing with the classifier on 2 vCPUs; fixed by the one low-priority scan at start. On a guest: OWED
again, on that package - the expectation is S0 row_latency back in the hundreds of milliseconds with
`activator=scan-pending` or `none`, and one `ACTIVATOR scan done` line per run. (a) `toastfire --register --method com-activator` then
`--fire --class actionable`: `CLASSIFY ... verdict=bridge ... actions=default:com,b0:com,b1:com activator=registry`,
`SENT ... actions=... dom0=N`, no guest banner (the hold); the control, the same fire with the activator unregistered:
`actions=refused:...` and the window path. (b) `notifhost --invoke-activator QubesToastfire.ComActivator ok` with
toastfire registered: `INVOKE ... result=OK` and an `ACTIVATED aumid=QubesToastfire.ComActivator args='ok'` line in
`%LOCALAPPDATA%\toastfire-activations.log` - the activation path end to end without dom0. (c) `--fire --class protocol`:
`actions=default:protocol,b0:protocol`. (d) The dom0 click itself cannot be driven from the rig: a human clicks the
dom0 button and the log must show `ACTION ... OK` plus toastfire's `ACTIVATED ... args='ok'`; the failure path is
provoked by `toastfire --unregister` between the forward and the click (`ACTION ... FAILED`, then either the agent's
`QGATOASTHOLD ... record-turned-window` with the banner mapped, or the dom0 error notice). Whether dom0's daemon shows
the buttons at all is read off the dom0 screen by that human.

**Decision (owner, 2026-11-25): a click that can be carried is carried.** «when we can carry click through we should.
if we can not, then keep the list where we can not». An informational toast (no buttons, no input) is forwarded
without its default click when the click is not carried; dom0's click then only dismisses it.

**Decision (owner, 2026-12-03): a toast that requested the body click shows an Open button in dom0 - and the carried
`default` action already is that button.** «can you distinguish if toast requested the body click back path? when it
does, lets make open button», then «record this solution to ADR». The reason: the owner clicked the body of a forwarded
toast whose actions were `default:com,b0:com,b1:com`; it closed and no `ActionInvoked` reached the bridge, whose reader
logs every frame it gets (TOASTBODYCLICKNOOP, win11r-fix CLICK-2), while its buttons worked. The proxy relays every key
the daemon invokes alike, `default` included (qubes-notification-proxy `notification-proxy-server.rs` 100-118, read from
source), so a click on the body is never invoked by dom0's daemon. "Requested the body click" is the plan's
`hasDefault`: the toast's own `launch`/`activationType` gave a click the bridge can carry (protocol with a launchable
URI, or foreground through a known activator); such a toast is sent with the action `default`, label `Open`.
SEEN (win11r-open 2026-12-03, build b84bb4bf): with a bridge-added `open` button on the wire beside `default`, the owner
saw TWO Open buttons - so dom0's daemon shows the `default` action as a visible "Open" button, and the added one was
removed. The owner clicked the left one on CLICK-OPEN-1 and the bridge carried it out (`ACTION id=20 key=default` ->
`ACTEXEC ... result=OK`, the same second); that build logged both buttons as `default`, so which one it was is inferred
from list order. MEASURED (win11r-flush 2026-12-03, build a76ec6f8, no added button): CLICK-OPEN-2 (`actions=default:com`)
showed the owner ONE Open button; their click: `ACTION id=20 key=default` -> `ACTEXEC ... result=OK`, the same second. A
click on the body itself only closes the notification. A toast with no carried body click has no Open button.
Confirmed by the owner 2026-12-03 as written.

**Current state, 2026-11-25 - not decisions.** Rows marked "measured" come from the bridge's `CLASSIFY`/`SENT` lines in
the rig's run data; the rest are read from `tools/notifhost/toastactions.h` and not yet seen on a guest.

| Default click | Carried | Why | Seen |
|---|---|---|---|
| Protocol, launch URI passes `UriValid` | yes | `ShellExecute` as the user | measured: Windows Security (English) |
| Foreground, unpackaged sender with a toast activator | yes | `INotificationActivationCallback::Activate` | measured: toastfire's COM sender |
| Foreground, shell sender without an activator (`Windows.SystemToast.*`) | **cannot** | the shell runs it internally; nothing callable is registered | measured: `Windows.SystemToast.AutoPlay` "DIAG (Z:)" |
| Foreground, packaged UWP sender | **cannot** | only the notification platform delivers a UWP toast activation; a launch with the same arguments is not that activation | default allowlist: Snipping Tool, Camera, Photos |
| Background, packaged UWP sender | **cannot** | a background task the platform starts | - |
| Unrecognised `activationType` | **cannot** | nothing defined to carry out | - |
| Protocol, launch refused by `UriValid` (scheme + `:`, no character <= 0x20, <= 2048) | not yet - ours | the check is ours; the launch string is not logged, so whether Windows launches it is not known | measured: `Windows.Defender.SecurityCenter` "Windows-Firewall aktivieren" (de) |
| Foreground, unpackaged, activator lookup still pending | not yet - ours | an informational toast does not wait for the lookup (750 ms budget) | - |
| Foreground, arguments over 4096 characters | not yet - ours | our cap; the arguments stay in the guest | - |
| Background, unpackaged sender with a toast activator | not yet - ours | the same `Activate` call; out of scope under 1. | - |
| Foreground, packaged (MSIX) desktop sender with a manifest COM activator | not yet - ours | the activator is in the package registration, not read (Open below) | - |

Unpackaged senders registered with NO toast activator - their foreground click cannot be carried - read 2026-11-25
from `HKCR\AppUserModelId` and the user's `Notifications\Settings` on win11r (26300, "11") and win10 (19045, "10");
`Windows.SystemToast.` shortened to `SystemToast.`: Microsoft.Office.OUTLOOK.EXE.15 (11,10); Microsoft.SkyDrive.Desktop
(10); Microsoft.Windows.ControlPanel (10); Microsoft.Windows.Defender (11,10); Microsoft.Windows.Explorer (10);
Windows.Copilot.Recommendations (11); Windows.Defender (11,10); SystemToast.AOMD.MainToast (11); SystemToast.AutoPlay
(11,10); SystemToast.BdeUnlock (11,10); SystemToast.Bthprops (11,10); SystemToast.CameraTroubleshooter (11);
SystemToast.CloudExperienceHostLauncher (10); SystemToast.ConnectionManager (11); SystemToast.DeviceConsent (11,10);
SystemToast.DeviceEnrollmentActivity (11,10); SystemToast.DeviceManagement (11,10);
SystemToast.DeviceManagementTokenRenewalRequired (11,10); SystemToast.Ethernet (11); SystemToast.Explorer (11,10);
SystemToast.Graphics.AutoHDR (11); SystemToast.Graphics.SR (11); SystemToast.LocationManager (11,10);
SystemToast.Messaging.SystemAlertNotification (11,10); SystemToast.NfpAppAcquire (11,10); SystemToast.NfpAppLaunch
(11,10); SystemToast.NfpDevicePairing (11,10); SystemToast.NfpReceiveContent (11,10); SystemToast.PinConsent (11);
SystemToast.PresenceSensing.OnlookerDetection (11); SystemToast.Print.Notification (11,10); SystemToast.RasToastNotifier
(11,10); SystemToast.RecallSetup (11); SystemToast.ServiceInitiatedHealing.Notification (11,10); SystemToast.Share
(11,10); SystemToast.StartupApp (11); SystemToast.Usb.Notification (11,10); SystemToast.WindowsStudio (11);
SystemToast.WindowsUpdate.MoNotification, .MoNotification2, .MoNotificationApps (11); SystemToast.Winlogon (11,10).
Every other registered unpackaged sender (54 on 11, 40 on 10) names a `CustomActivator`. A protocol click from any
sender is carried regardless. Store (UWP) senders appear in these keys only once they have notified, so they are not
listed; their foreground clicks are all in the "cannot" row.

**Open.** Foreground rights of the activated app (measured on the guest). Packaged (MSIX) desktop apps register COM
activators through their manifest and could be carried later from the package's registration - not now. Which
`NotificationClosed` reason dom0's daemon sends after an action (the table keeps an entry through an expiry and drops it
5 s after a dismissal; a daemon that reports a click as reason 1 would keep entries until the TTL, harmless). The
dom0 notification's buttons live as long as its daemon shows them (20 s for an informational notice on a daemon that
honours the timeout; in the list on one that keeps notifications).

## 12. An explicit Deny of notification access stops the bridge by its own reading: it says why and stands down

**Status:** ACCEPTED (owner, 2026-11-13; Jev accept 0.95); built (`83b146b3`, agent `8225f30`); measured on
25H2 with 4.3.43 (Evidence).

**Extended by the owner, 2026-11-28:** «if bridge cannot forward, it shold emit an error and shut down, then we go for
normal guest toasts indeed.» A Deny made while the bridge runs takes the same stand-down, logged at ERROR, and
toasts go to guest windows. BUILT: not yet (bridge-prevention build, 2026-11-28).

**Context.** The bridge reads every toast, so Windows' notification-access consent governs it. The consent is a
`Value` under `...\CapabilityAccessManager\ConsentStore\userNotificationListener`, set per user and per device.
`EnsureConsent` (`tools/notifhost/notifhost.cpp`) writes `Allow` only when the value is unset. Otherwise it logs
that it is "respecting" the value, and leaves the decision to `RequestAccessAsync`. When that check refuses, the
bridge names the cause (`ListenerDenialReason`: policy, device, user or unknown), sends that cause's
`listener-denied-*` notice and returns 2. The window path stays in place.

Measured 2026-11-13 on a clone of the German 25H2 guest running 4.3.42:
* a user or device Deny written to the registry did NOT refuse the bridge: Windows granted access, and toasts
  were forwarded;
* Group Policy and device-management Force Deny (`LetAppsAccessNotifications=2`) did refuse it, with one
  `listener-denied-policy` notice each.

Every user-Deny refusal on record is on Win10 19045.

**Decision.** The suggestion was that the bridge refuse on its own whenever it reads an explicit Deny. The owner:
*"for bridge P2 sthe suggestion is right, the bridge should tell the diagnosis and disarm, not simply fail"*.

1. On an explicit Deny, user or device, the bridge does not arm, whatever the access check answers.
2. It sends that setting's notice (`listener-denied-user` or `-device`, rows that already exist) through the
   error route, under its cap and dedupe. This is the path a policy refusal takes today.
3. It stands down (ADR-supervision §7). It is not relaunched and not reported as a death. The next agent start
   reads the setting again.

**Cost.** A user who turned notification access off also loses forwarding to dom0. Nothing is lost: toasts take
the guest-window path (§3), and the notice names the setting to change.

**Evidence.** Seen to fail: the measurement above. Measured 2026-11-13 on a clone of the same guest running
4.3.43 (`8f58e403`), one setting per boot. A user Deny and a device Deny each logged `FATAL access=deny`, sent
its notice once, recorded why and exited. The agent logged that the bridge stood down at its start, with no
`QGANOTIFNOTREADY` and no death record. Group Policy and device-management Force Deny refused as before, each
followed by the 60 s ERROR. With every setting back to Allow, the bridge armed. A Deny set from the Settings
toggles is the same Deny, measured 2026-11-13 on the same German 25H2 guest through UI Automation: the user toggle
(`..._Notifications_UserGlobal_ToggleSwitch`) off wrote the user's `Value=Deny`, the device toggle
(`..._Notifications_SystemGlobal_ToggleSwitch`) off wrote the device's `Value=Deny`, and on wrote `Allow` back.

**Open.** Settled at build. The Deny is read after `EnsureConsent` and before the access check (Jev 0.67,
confidence 0.50, no verdict). The bridge logs `FATAL access=deny`, sends the notice, records
`listener-denied-device` or `-user` with a tick, and exits 2 before it publishes a pid (Jev 0.72, confidence
0.58, no verdict). The agent accepts the record at its 60 s check when the tick is no earlier than the launch it
awaits. A Force Allow policy does not override the Deny (Jev 0.80). No death record is written by construction:
the bridge leaves before it publishes a pid, as the measured policy refusal does. On a guest, no death record
was written (Evidence). A policy refusal is still left to the access check and records nothing, so the
agent's 60 s `QGANOTIFNOTREADY` ERROR stays for it (Jev 0.49 against 0.49, no verdict).

## 13. Stacked toasts

**Status.** ACCEPTED (owner, 2026-11-24). AMENDED (owner, 2026-11-28; 2026-12-03, the banner slot).

**Decision.**

**Amended by the owner, 2026-12-03 (the banner slot):** «so the slot is freed if it occupant went out the dom0 way,
and thats it. we keep the long hold as residue», «we just dismiss everything dom0 routed early», «i think we should not
implement the whole thing for fallback toast path. let it wait just like windows does», and «the decision stands long
term». This wording confirmed by the owner, 2026-12-03.
- The shell has one banner window for normal toasts; a toast queued behind the banner in it waits until that banner
  leaves. A forwarded toast's banner is never mapped, yet it held that slot as a hidden banner (95-132 s on Win11
  runs, minutes on Win10).
- A toast the bridge forwarded leaves the guest once dom0 has acknowledged it: the bridge removes it from the guest's
  notifications, which frees the slot. Every dom0-routed toast, including one forwarded without its plan (the agent's
  claim, except of a toast written off in a burst; the allowlist shortcut) or without its body click: it loses what
  dom0 did not get. A toast written off in a burst and then claimed keeps the plan it was routed with (owner 2026-12-06).
- A toast shown in a guest window (the window path) keeps the slot for as long as Windows shows it, and a toast queued
  behind it waits, as on Windows. Past the no-banner scan's bounds the queued toast is claimed and goes to dom0
  ("Claim, no timer" below), and is then removed from the guest like any forwarded toast. That long hold is the
  accepted residue, not a defect.
- §5's sync has nothing left to sync for a forwarded toast: it is gone from the guest's Notification Center from
  dom0's ack on, dismissed in dom0 or not, and dom0's copy is the only one. A toast missed in dom0 is not kept in the
  guest either (before, an expiry in dom0 left the guest record). A dom0 click whose action fails no longer has the
  guest's buttons to fall back on: it always ends in the dom0 ERROR notice (§11).
- Not built, by decision: pressing a window-path toast's card in the Notification Center so its banner can leave
  early, and keeping its frame in dom0 (probed feasible on Win11, 2026-12-03).

**Amended by the owner, 2026-11-28:** «amend ADR 13. It was based on wrong assumption that non-seamless mode
properly stacks. so we just stack them if there is more than one at a time. just make sure there are no duplicates in
this case, it matters even more.» Confirmed the same day («yes they may be combined», «ok, whatever» to the R1 option,
«bridge death is serious error, recovery is secondary and mostly irrelevant task, we need it to be prevented, not
worked around.»), and «all accepted» to options A-D and 1:
- WITHDRAWN: «i want them to be stacked exactly like in non-seamless windows, just on dom0».
- When more than one toast is on screen at a time, each is shown exactly once: a bridged toast as its own dom0
  notification, the toasts the bridge does not take in one surface, in the guest's layout (A). A bridged toast is never
  combined; where one sits between two shown toasts, its place stays as fill with the 2-pixel band and the shown cards
  keep their guest positions (B).
- A toast is shown exactly once: as the bridge's dom0 notification or in the stack, never both. A duplicate inside a
  stack is the defect this section exists to prevent. Two toasts with identical text are two toasts, each with its own
  record (D).
- A toast waiting for its verdict does not unmap the toasts already shown.
- When the read that names a new frame's cards fails, dom0 keeps the previous frame of every toast in that surface
  past 3 s and the agent logs an ERROR (R1, per surface: C). A new stack whose cards cannot yet be laid out waits for
  that read, with the same ERROR at 3 s and no upper bound (1a).
- The 2-pixel black band is the gap between two toasts dom0 stacks.
- Bridge death is a serious error to PREVENT; recovering from it is secondary.
- A bridge that cannot forward emits an ERROR and shuts down; toasts then go to guest windows («if bridge cannot
  forward, it shold emit an error and shut down, then we go for normal guest toasts indeed.»).
- Kept unchanged below: «toast must show once», «dom0 shows every card in order of appearance», combining, «no
  doubles», the 3 s rule, a frame waits for a read naming its cards, "Claim, no timer", «if it is lost or double it
  is not tolerated».
- BUILT: not yet. The build shows the guest's stack as one window (a card inserted below a shown toast unmaps it
  until its verdict, TOASTSTACKNOTSHOWN R2); the stacking above is being built (2026-11-28).
- Owner, 2026-11-24: «stacking toasts is NORMAL and REQUIRED and should not be "corrected" or "held"»
- Owner, 2026-11-24: «toast must show once»
- Owner, 2026-11-24: «dom0 shows every card in order of appearance»
- Owner, 2026-11-24: «combining is allowed for non-bridged toasts. it is not allowed for bridged bubbles.»
- Owner, 2026-09-13: «no doubles»
- Owner, 2026-11-24: «the black band. we do not want it COMPLETELY gone, just make it 2 pixels high»
- Owner, 2026-11-24: «i want them to be stacked exactly like in non-seamless windows, just on dom0»
- Owner, 2026-11-24: «get rid of doubles and overcrop. if a toast is delayed up to 3s it is fine, but not on default
  path. if it is lost or double it is not tolerated.»
- Owner, 2026-11-24, of the hold every banner takes for its verdict (measured on win11r, n=56: p50 875 ms, max
  1093 ms): «1093 ms is fine. toasts are not exactly realtime.»
- Owner, 2026-11-24: «if we need that long for everything to settle down, let be it and record user requirements as
  ADRs. DO NOT INVENT ... LIKE DOUBLE TOASTS ARE OK OR SHOULD NOT DISPLAY MORE THAN ONE AT A TIME»

§10 rule 1's "A double is better than a loss; neither is the target." was never the owner's and is withdrawn, with every
end of a hold that can show a toast both in the guest window and as dom0's notification (§10 rule 1's 3 s fall-back,
rule 4's shows). Such an end is a defect to fix, not a decided behaviour.

§10's "the shell shows banners one at a time, first in first out" is withdrawn. So are the two decisions built on it,
which hold a toast back because another toast is on screen: §10 rule 5 (pre-emption) and the swap-edge gating that
replaced it.

Confirmed by the owner, 2026-11-24 («yes, right.»): a window's new frames reach dom0 only after a read has named the
cards they show, at most 3 s later. A toast is never held back because another toast is on screen or queued.
Pre-emption is removed.

Chosen by the owner, 2026-11-24 («422ms on fast machine may exceed 3s on slow or resource exhausted one. so we
may extend the wait and fail loudly», «fuck fallbacks», then the option "Claim, no timer"): the bridge has no
clock. The agent and the bridge race on the record with one compare-exchange: the agent turns it pending -> window
before it maps the banner, the bridge turns it pending -> bridge before it forwards. The winner decides, so no
double is possible. The agent waits for the verdict for as long as the banner lives. Corrected by the owner the same
day («claim, no timer and we do not drop it, we send it to dom0 way (because on windowed way it would be silently
dismissed and not seen)»): when the banner nears its end (~4.5 s after first sight) with no verdict, the agent does
NOT map it - it claims the record pending -> bridge and the bridge forwards it, logging an ERROR the log sweep
flags. A toast is never dropped: one whose banner ended unshown, and one with no banner at all (banners off), goes
to dom0 the bridge's way whatever its verdict. This replaces the earlier order of the same day («do the first fix»:
a verdict after the record's 3 s goes to the window path and is never forwarded).

Between two stacked cards, dom0 shows a black band 2 pixels high. The rest of the transparent gap is filled with the
card's own background.

## 14. A window-path banner the user types into is managed while it holds dom0's keyboard focus

**Status:** ACCEPTED (owner, 2026-12-04 «ok lets accept it», after «prototype it. i want to see this abomination
first hand» and a hands-on prototype). Built in agent `4e5f597` (merge of `proto/toast-focus-click`); the trigger
narrowed to the text box in agent `1c2ba7d`.

**Context.** A toast's text box (classifier row 1) keeps the window path, but typing into it worked only
sometimes (TOASTINPUTFOCUSFLAKY). The stock gui-daemon forwards a key only when X delivers it to one of its windows
(`xside.c:1632`); its one `XSetInputFocus` is for docked windows (`1697`); an override-redirect MAP is map and raise
only (`3555`); crossing never touches focus (`2160`); the protocol has no guest focus request. So a click on an
override-redirect banner never moves dom0 focus: the keys reached the guest only while another window of the same VM
already held it, and landed in the box because the agent injects them into Windows' own focus. A managed MAP right
after a guest click is focused by the dom0 window manager (the VM's shared `_NET_WM_USER_TIME` window, `385`,
`1622`, was just refreshed by that click). Rejected: managed on arrival (measured: a managed toast MAP takes focus
16 ms later with no click - it steals the user's keys); a hidden focus-holder window (a frame and a taskbar entry of
its own, raised above the toast by a raise-on-focus window manager - owner, 2026-12-04).

**Decision (the owner's accepted text).** «the window-path banner is an override-redirect guest window in dom0; while
the user types into a text box in it (Windows focused the box after a dom0 click on the banner), it is a managed
window, so dom0 gives it keyboard focus, and it returns to override-redirect when dom0 focus leaves it.»

**As built (agent `1c2ba7d`).** A button-1 RELEASE on a tracked override-redirect toast (never the press: remapping
under a held button would end X's implicit grab) queues one read of Windows' focused element on the toastcrop worker
(UIA never runs on the vchan thread). Only when that element is an Edit inside the banner does the banner become
`g_ToastFocusWindow`; the popup decision frames it with the same guards as `ShellManaged=1`, the popup flip remaps it
(UNMAP+MAP ovr=0); dom0 FocusOut with mode Normal or WhileGrabbed, or the window's removal (the banner window is
reused by the next toast), returns it. A FocusOut from a keyboard grab keeps it. Any other focused element leaves the
banner override-redirect. The read is taken once per click: a box that has not taken focus yet reads as no, and the
next click into it promotes. Each read, promotion and return logs `QGATOASTFOCUS`, with two silent paths: a release
on a banner that is already promoted or is not an eligible toast queues no read, and a text-box read for a banner
that closed or was promoted since the click is dropped.

**Evidence.** win11r-focus, agent `c2276f0`, owner's hands, 2026-12-04 02:38-02:48: every click got dom0 focus in
10-20 ms; at LogLevel 5, 14 key events arrived on the toast window after each of two clicks; FocusOut came ~1.2 s
after the last key. `scratchpad/slotprobe/RESULTS-win11-1203.md`.
win11r-prf, package 47305330942 (agent `1c2ba7d`), owner's hands, 2026-12-04 12:32-14:58, four rounds: every one of
14 OK/Later/body/"..." clicks read "not in a text box" and left the banner override-redirect - including Later while
a caret image showed the other stacked card's box (STACK-C, image 19 min before the click) or the card's own box (STACK-D, image 51 s before the
click) holding focus, and "..." with the caret in the box (focus moved into the opened menu, control type 50011); X
(one click, fresh single card) closed it to Notification Center with no `QGATOASTFOCUS` line and no frame. The "..."
menu's two choices ("Go to notification settings" opened Settings; "Turn off all notifications for toastfire" muted
the sender) framed nothing and queued no read - the menu is its own override-redirect window, not a toast. All 22 text-box reads were promoted, dom0
focus 13-27 ms later; typed text reached the boxes. `scratchpad/slotprobe/RESULTS-focus-1204.md`.
