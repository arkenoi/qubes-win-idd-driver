#!/bin/bash
# image-read-gate.sh - Claude Code STOP and PreToolUse(AskUserQuestion) hook. A turn may not hand the
# READING OF AN IMAGE to a person - "a human must read it", "ATTENDED-PENDING", "operator-graded",
# "I cannot see the screenshot" - unless an image file was opened with the Read tool IN THIS TURN.
# Claude reads PNG/JPEG itself; a label in a harness verdict that says "only an
# operator grades it" means "no CODE grades it", never "Claude cannot".
#
# WHY. Owner 2026-12-08, after the 4.3.50 acceptance report called p3a's T7w dom0 witness "not a pass
# until a person reads it": «what the fuck, what is the image that you cannot read? bullshit again?»,
# then «write a gate that prevents you to ask human assistance on image recognition until you
# properly try yourself». The capture was a PNG in a tar beside the verdict; reading it took one
# tar -x and one Read, and the same read had been done in September. Two more witness rows
# (toast-hold S3iii-W/S3iv-W) were then found unread the same way.
#
# WHAT SATISFIES IT: a Read tool call on a *.png/jpg/jpeg/gif/bmp/webp file in THIS TURN - after the
# last user-side text entry that is not isMeta (an owner message, a task notification, a compaction
# summary). isMeta entries - hook feedback, a skill body, the "[Image: original WxH ...]" note that
# follows every image Read - continue the turn: resetting on the image note made the remedy itself
# invisible, and resetting on hook feedback would force a re-read after every other gate's block.
# THE WINDOW IS THE TURN ON PURPOSE: the incident's
# session had opened one guest screenshot two hours and many notifications before the report, so an
# owner-message window would have passed the very report that motivated this gate.
# THE BOUND: any image satisfies it, not necessarily the one the text names - this gate checks that
# the attempt was made this turn; the report says what the pixels showed.
# NOT A HAND-OFF: quoted text (a '>' line, a table row, a fenced block, `backticks`, "double quotes"), a line saying
# no image exists for the check ("no image", "no capture", "nothing to read"), and a line naming
# this gate. The weak patterns (until/only/operator-read) count only with an image noun on the line.
# FAILS OPEN, saying so on stderr, on unparseable hook JSON or a missing transcript.
# stdin: hook JSON. exit 0 = allow, 2 = block (stderr goes back to the model). No stop_hook_active
# exemption: the remedy - open the image, or say no image exists - is always available, and a second
# stop must not pass on the same wording.
set -u
input=$(cat)
python3 - "$input" <<'PY'
import json, os, re, sys

try:
    hook = json.loads(sys.argv[1])
except Exception as e:
    sys.stderr.write("image-read-gate DID NOT RUN: unparseable hook JSON (%s)\n" % e); sys.exit(0)
tp = hook.get('transcript_path')
if not tp or not os.path.exists(tp):
    sys.stderr.write("image-read-gate DID NOT RUN: no transcript at %r\n" % tp); sys.exit(0)

IMG = re.compile(r'\.(png|jpe?g|gif|bmp|webp)$', re.I)
# Walk the transcript once: the last assistant text, and whether an image was Read this turn. A
# user-side entry carrying text and not marked isMeta starts a turn; tool results and isMeta do not.
last_assistant, image_read = '', False
for line in open(tp, encoding='utf-8', errors='replace'):
    try: d = json.loads(line)
    except Exception: continue
    t, msg = d.get('type'), d.get('message') or {}
    content = msg.get('content')
    if t == 'user':
        txt = content if isinstance(content, str) else '\n'.join(
            b.get('text', '') for b in (content or []) if isinstance(b, dict) and b.get('type') == 'text')
        if txt.strip() and not d.get('isMeta'):
            image_read = False
    elif t == 'assistant':
        blocks = [b for b in (content or []) if isinstance(b, dict)]
        for b in blocks:
            if b.get('type') == 'tool_use' and b.get('name') == 'Read' and \
               IMG.search(str((b.get('input') or {}).get('file_path', ''))):
                image_read = True
        txt = '\n'.join(b.get('text', '') for b in blocks if b.get('type') == 'text').strip()
        if txt: last_assistant = txt
if image_read:
    sys.exit(0)

if hook.get('hook_event_name') == 'PreToolUse':
    qs = (hook.get('tool_input') or {}).get('questions') or []
    text = '\n'.join(str(q.get('question', '')) + '\n' + '\n'.join(
        '%s %s' % (o.get('label', ''), o.get('description', '')) for o in (q.get('options') or []))
        for q in qs if isinstance(q, dict))
    surface = 'this AskUserQuestion'
else:
    text = last_assistant
    surface = 'the end of this turn'
if not text:
    sys.exit(0)

# No bare "screen": "no check left for you to look at, except the full-screen checks" is a result.
NOUN = r'(image|screenshot|screen ?shot|capture|png|jpe?g|pixels?|witness|crop|picture|photo)'
WHO = r'(a person|a human|someone|somebody|an operator|the operator|the owner|you)'
VERB = r'(read|reads|look at|looks at|check|checks|grade|grades|inspect|view|eyeball|confirm|judge|verify)'
HANDOFF = [
    re.compile(r'\b' + WHO + r'\s+(must|should|needs? to|has to|have to|will need to|to)\s+' + VERB + r'\b[^.\n]{0,80}\b' + NOUN, re.I),
    re.compile(r'\b' + NOUN + r'[^.\n]{0,60}\b(needs?|awaits?|waits? for|requires?)\s+(a\s+)?(human|person|operator|owner|eyes|your eyes|you)\b', re.I),
    re.compile(r'\bATTENDED-PENDING\b'),
    re.compile(r'\b(i|claude)\s+(cannot|can\'t|can not|am unable to|could not|couldn\'t)\s+(see|read|view|look at|open|interpret)\s+(the\s+|this\s+|that\s+|an?\s+)?' + NOUN, re.I),
    re.compile(r'\b(can|could|would)\s+you\s+(please\s+)?(look at|check|read|confirm|verify)\b[^.\n]{0,60}\b' + NOUN, re.I),
]
# Weak: these say "a person grades it" without naming what, so they count only beside an image noun.
WEAK = [
    re.compile(r'\buntil\s+' + WHO + r'\s+' + VERB + r'\b', re.I),
    re.compile(r'\b(operator|human|owner)[- ](graded|read|grades|reads|judged)\b', re.I),
    re.compile(r'\bonly\s+(an?\s+)?(operator|human|person|you)\s+(can\s+)?' + VERB + r'\b', re.I),
]
HAS_NOUN = re.compile(r'\b' + NOUN, re.I)
EXEMPT = re.compile(r'\bno (image|capture|screenshot|png)\b|\bnothing to read\b|\bno image exists\b|image-read-gate', re.I)

hits, in_fence = [], False
for raw in text.splitlines():
    s = raw.strip()
    if s.startswith('```'):
        in_fence = not in_fence; continue
    if in_fence or s.startswith('>') or s.startswith('|') or EXEMPT.search(s):
        continue
    bare = re.sub(r'`[^`]*`|"[^"\n]*"|“[^”\n]*”', ' ', raw)   # a quoted label is data
    for rx in HANDOFF + (WEAK if HAS_NOUN.search(bare) else []):
        m = rx.search(bare)
        if m:
            hits.append((m.group(0).strip(), s[:160])); break
if not hits:
    sys.exit(0)

lines = '\n'.join("  - %r\n      in: %s" % h for h in hits[:4])
sys.stderr.write(
    "BLOCKED by tools/hooks/image-read-gate.sh: %s hands the reading of an image to a person, and no "
    "image has been opened with the Read tool in this turn.\n%s\n"
    "You read PNG and JPEG yourself. Owner 2026-12-08: «what is the image that you cannot read? bullshit "
    "again?» - a harness label like ATTENDED-PENDING or 'only an operator grades it' means no CODE grades "
    "it, not that you cannot.\n"
    "Before this goes out: find the capture (a .png beside the verdict, or inside its .tar - extract it to "
    "the scratchpad), open it with the Read tool, and report what the pixels show against what the check "
    "asks. If no image exists for the check, say so in those words ('no image exists').\n"
    % (surface, lines))
sys.exit(2)
PY
