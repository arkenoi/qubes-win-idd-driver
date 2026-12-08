#!/bin/bash
# image-read-gate.sh - Claude Code STOP and PreToolUse(AskUserQuestion) hook. A turn may not hand the
# READING OF AN IMAGE to a person - "a human must read it", "ATTENDED-PENDING", "operator-graded",
# "I cannot see the screenshot" - unless an image file was opened with the Read tool IN THIS TURN.
# Claude reads PNG/JPEG itself; a label in a harness verdict that says "only an operator grades it"
# means "no CODE grades it", never "Claude cannot".
#
# WHY. Owner 2026-12-08, after the 4.3.50 acceptance report called p3a's T7w dom0 witness "not a pass
# until a person reads it": «what the fuck, what is the image that you cannot read? bullshit again?»,
# then «write a gate that prevents you to ask human assistance on image recognition until you
# properly try yourself». The capture was a PNG in a tar beside the verdict; reading it took one
# tar -x and one Read, and the same read had been done in September. Two more witness rows
# (toast-hold S3iii-W/S3iv-W) were then found unread the same way.
#
# WHAT IT READS: at Stop, this turn's last assistant text; at AskUserQuestion, the questions and
# their options. Each line is tried against the closed patterns below.
# WHAT SATISFIES IT: a Read tool call on a *.png/jpg/jpeg/gif/bmp/webp file in THIS TURN whose result
# is not an error - a Read that returned an error ("Image file is empty") opened no image.
# THE TURN starts at the last user-side text entry that is not isMeta (an owner message, a task
# notification, a compaction summary). isMeta entries - hook feedback, a skill body, the
# "[Image: original WxH ...]" note after a downscaled image Read - continue it: resetting on the
# image note made the remedy itself invisible, and resetting on hook feedback would force a re-read
# after every other gate's block. THE WINDOW IS THE TURN ON PURPOSE: the incident's session had
# opened one guest screenshot two hours and many notifications before the report, so an
# owner-message window would have passed the very report that motivated this gate.
# THE BOUND: any image satisfies it, not necessarily the one the text names - this gate checks that
# the attempt was made this turn; the report says what the pixels showed.
# NOT A HAND-OFF: quoted text (a '>' line, a table row, a fenced block, `backticks`, "double quotes",
# «guillemets»), a line saying no image exists for the check ("no image", "no capture", "nothing to
# read"), and a line naming this gate. The weak patterns (until/only/operator-read) count only with
# an image noun on the line.
# EXITS: 0 = allow, 2 = block (stderr goes back to the model). It allows when an image was read this
# turn and when no line matches. It FAILS OPEN, saying DID NOT RUN on stderr, when the hook JSON or
# the transcript it names cannot be read. Whatever else ends it - a Python traceback (exit 1), the
# 15 s hook timeout - is a non-blocking error to Claude Code, so that allows too; the walk takes
# about 3 s on the largest transcript here (583 MB).
# No stop_hook_active exemption: the remedy - open the image, or say no image exists - is always
# available, and a second stop must not pass on the same wording.
#
# The hook JSON stays on stdin and the program comes in on fd 3: handed over as an argument, a hook
# JSON above the 128 KiB cap on one argv string ended this hook with exit 126, which allows.
python3 -I /dev/fd/3 3<<'PY'
import json, re, sys

try:
    hook = json.load(sys.stdin.buffer)
    transcript = open(hook['transcript_path'], encoding='utf-8', errors='replace')
except Exception as e:
    sys.stderr.write("image-read-gate DID NOT RUN: hook JSON or transcript unreadable (%r)\n" % e); sys.exit(0)

# One pass: `said` is this turn's last assistant text, `opened` its image Reads that did not fail.
IMAGE_FILE = re.compile(r'\.(png|jpe?g|gif|bmp|webp)$', re.I)
said, opened = '', set()
for line in transcript:
    try:
        entry = json.loads(line)
        kind, content = entry['type'], entry['message']['content']
    except Exception:
        continue                                # a bookkeeping entry or a torn line: no message
    blocks = [b for b in content if isinstance(b, dict)] if isinstance(content, list) else []
    text = content if isinstance(content, str) else '\n'.join(
        b.get('text', '') for b in blocks if b.get('type') == 'text')
    if kind == 'user':
        if text.strip() and not entry.get('isMeta'):
            said, opened = '', set()            # a new turn
        opened -= {b.get('tool_use_id') for b in blocks if b.get('type') == 'tool_result' and b.get('is_error')}
    elif kind == 'assistant':
        opened |= {b.get('id') for b in blocks if b.get('type') == 'tool_use' and b.get('name') == 'Read'
                   and IMAGE_FILE.search(str((b.get('input') or {}).get('file_path', '')))}
        said = text.strip() or said
if opened:
    sys.exit(0)

if hook.get('hook_event_name') == 'PreToolUse':
    where = 'this AskUserQuestion'
    text = '\n'.join('%s\n%s' % (q.get('question', ''), '\n'.join(
        '%s %s' % (o.get('label', ''), o.get('description', ''))
        for o in q.get('options') or [] if isinstance(o, dict)))
        for q in (hook.get('tool_input') or {}).get('questions') or [] if isinstance(q, dict))
else:
    where, text = 'the end of this turn', said

# Closed vocabularies, whole words: "the log captured at 10:44" names no image. No bare "screen":
# "no check left for you to look at, except the full-screen checks" is a result.
NOUN = r'\b(?:images?|screen ?shots?|captures?|pngs?|jpe?gs?|pixels?|witness(?:es)?|crops?|pictures?|photos?)\b'
WHO = r'\b(?:a person|a human(?: operator)?|someone|somebody|an operator|the operator|the owner|you)'
VERB = r'(?:(?:read|check|grade|inspect|view|eyeball|confirm|judge)s?|looks? at|verif(?:y|ies))\b'
MUST = r'(?:must|should|(?:(?:still|will|would) )?(?:needs?|has|have) to|to)'
SAME = r'(?:[^.]|\.(?=\S))'     # stays in one sentence; the dots in t7b-dom0.tar and 4.3.50 do not end it
HANDOFF = [re.compile(p, re.I) for p in (
    # "a person still has to read the PNG"
    WHO + r'\s+' + MUST + r'\s+' + VERB + SAME + r'{0,40}' + NOUN,
    # "the new dom0 image for you to grade", "captures that someone has to read"
    NOUN + SAME + r'{0,20}\b(?:which|that|for)\s+' + WHO + r'\s+' + MUST + r'\s+' + VERB,
    # "one dom0 screenshot (T7w) is waiting for a human"
    NOUN + SAME + r'{0,60}\b(?:needs?|awaits?|awaiting|waits? for|waiting for|requires?)\s+(?:(?:an?|the)\s+)?'
    r'(?:human|person|operator|owner|eyes|your eyes|you)(?![\w-])',
    r'\battended-pending\b',
    # "I can't see the dom0 screenshot"
    r"\b(?:i|claude)(?:\s+am|[’']m)?\s+(?:cannot|can[’']t|can not|unable to|could not|couldn[’']t)\s+"
    r'(?:see|read|view|look at|open|interpret)\s+(?:[\w-]+\s+){0,3}?' + NOUN,
    # "can you look at the screenshot"
    r'\b(?:can|could|would)\s+you\s+(?:please\s+)?(?:look at|check|read|confirm|verify)\b' + SAME + r'{0,60}' + NOUN,
)]
# Weak: these say "a person grades it" without naming what, so they count only beside an image noun.
WEAK = [re.compile(p, re.I) for p in (
    r'\buntil\s+' + WHO + r'\s+(?:(?:has|have)\s+)?' + VERB,
    r'\b(?:operator|human)[- ](?:graded|grades|read|reads|judged)\b|\bowner[- ](?:graded|grades|judged)\b',
    r'\bonly\s+(?:(?:an?|the)\s+)?(?:operator|human|person|owner|you)\s+(?:can\s+)?' + VERB,
)]
EXEMPT = re.compile(r'\bno (?:image|capture|screenshot|png)s?\b|\bnothing to read\b|image-read-gate', re.I)

hits, fenced = [], False
for line in text.splitlines():
    line = line.strip()
    if line.startswith('```'):
        fenced = not fenced
    elif not (fenced or line.startswith(('>', '|')) or EXEMPT.search(line)):
        bare = re.sub(r'`[^`]*`|"[^"]*"|“[^”]*”|«[^»]*»', ' ', line)      # a quoted label is data
        for rx in HANDOFF + (WEAK if re.search(NOUN, bare, re.I) else []):
            m = rx.search(bare)
            if m:
                hits.append((m.group(0).strip(), line[:160])); break
if not hits:
    sys.exit(0)

sys.stderr.write(
    "BLOCKED by tools/hooks/image-read-gate.sh: %s hands the reading of an image to a person, and no "
    "image has been opened with the Read tool in this turn (a Read that came back as an error opened "
    "none).\n%s\n"
    "You read PNG and JPEG yourself. Owner 2026-12-08: «what is the image that you cannot read? bullshit "
    "again?» - a harness label like ATTENDED-PENDING or 'only an operator grades it' means no CODE grades "
    "it, not that you cannot.\n"
    "Before this goes out: find the capture (a .png beside the verdict, or inside its .tar - extract it to "
    "the scratchpad), open it with the Read tool, and report what the pixels show against what the check "
    "asks. If no image exists for the check, say so in those words ('no image exists') on the line that "
    "names the check.\n"
    % (where, '\n'.join("  - %r\n      in: %s" % h for h in hits[:4])))
sys.exit(2)
PY
