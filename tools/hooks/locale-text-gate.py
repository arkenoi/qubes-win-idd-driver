#!/usr/bin/env python3
# locale-text-gate.py - Claude Code PreToolUse hook (matcher: Edit|Write|MultiEdit|Bash).
#
# THE RULE, ENFORCED HERE AND NOT IN PROSE (owner 2026-12-10): «we cannot rely on any fixed strings that are local
# dependent. our two locales are not the ones out there, it is exactly the case we need to prevent, no "dictionaries"
# anywhere», after I wrote ospp/slmgr/schtasks text matches into the Office install work, and «add a gate so this
# can't happen again». Earlier breaches of the same rule: 2026-10-14 clock-sync decided on win_perror text (L25),
# 2026-11-12 a probe picked Start-menu items by an EN+DE name regex.
#
# Blocks CODE that the edit or command ADDS when it:
#   R1 matches TRANSLATED TEXT with a pattern that contains a word. Each match (-match/-like/-eq 'x', .Contains(),
#      =~, Select-String, grep, findstr, [regex]::Match, strstr/_wcsicmp ...) is judged on ITS OWN SUBJECT - the left
#      operand, the pipeline that feeds it, its file arguments - and the subject is translated text when it is:
#        - the output of a native Windows program: *.exe/*.vbs, cscript, `cmd /c <program>` (not echo/type/if...),
#          PowerShell `& <program or $var>` (a $var resolved through its assignment), a bare lower-case command word
#          that is a known Windows tool (WIN_TOOLS) or takes a /switch; in shell text, the first word of a quoted
#          guest command (qtest run '...', cmd /c ...). In HARNESS code a dism call carrying /English (forced English,
#          measured) is not counted; in PRODUCT code (PRODUCT_PATH) nothing is exempt.
#          Code a Bash command carries - a heredoc to a .ps1, `qtest ps '...'`, powershell -Command '...' - is judged
#          as PowerShell;
#        - a translated property: event Message/LevelDisplayName, Exception.Message, Caption, Description,
#          DisplayName, FriendlyName, window titles, UI Automation names, FormatMessage/win_perror text, $Error;
#        - a variable whose latest assignment (or foreach source) was one of those, or a file one was written to;
#        - a saved capture whose file name carries a Windows tool's name (a grep run later, as its own command).
#      Our own output is not translated: a script we wrote (qtest pushrun, powershell -EncodedCommand, a .ps1, a
#      [scriptblock]), echo/type/findstr of a file, and the STDOUT of a program this repo builds (its .vcxproj/.csproj
#      names) - but not that program's merged stderr, where win_perror puts FormatMessage text.
#      A pattern has a word when a run of letters is left after removing interpolation, escapes, character classes,
#      file and image names (gui-agent.exe), paths (ROOT\\DISPLAY) and identifiers (LogDir, EnableLUA, REG_DWORD):
#      those are identities, not translated words. `\S` and `^[A-Z0-9]{5}` are structural;
#   R2 matches with a pattern holding a non-ASCII letter (a translated word), in a code file; in shell text such a
#      pattern is usually a search of our own prose and goes through R1's subject test. Not coverage: every recorded
#      breach was ASCII. Never extend anything here with words;
#   R3 formats or parses a date with the current culture: Get-Date -Format, ToString('<date pattern>'), '{0:yyyy..}' -f,
#      DateTime Parse/ParseExact/TryParse - unless the line names InvariantCulture/CultureInfo or the format is one of
#      the four Learn lists as culture-invariant: o/O, r/R, s, u ("Standard date and time format strings");
#   R4 names a well-known account or group whose name Windows translates (Administrators, Users, Everyone, NETWORK
#      SERVICE ..., the NT AUTHORITY\ and BUILTIN\ prefixes) on a line that resolves or compares it (NTAccount, an
#      AccessRule, -UserId/-Group/-Member, /RU, icacls, net localgroup, a comparison). Use the SID. schtasks /RU SYSTEM
#      is a documented keyword and our own account names are ours; a log line or comment naming one is not flagged.
# Read the value that carries the fact instead: an exit code, HRESULT, enum, numeric property, GUID, event provider+ID,
# EventData field, SID. Comment lines are skipped. There is NO exemption marker: if this blocks a line, change the line.
#
# CANNOT SEE: a grep run as its own command over a saved capture whose file name does not carry a tool's name; a native
# program called through a wrapper it does not recognise (a function returning tool text, a capitalised command
# name, a bare tool that is neither in WIN_TOOLS nor followed by a /switch); switch -regex patterns on the lines below
# the switch; a harness match on a `dism /English` ERROR line (only the /? banner was measured English, and Win32
# error text was measured NOT forceable); C/C++ compares on text filled through an out-parameter; Python at all (host
# tooling - its `in`/re tests
# on guest text are not modelled, and PowerShell inside it is a string); a principal R4 does not list, or one already
# written in a translated form; code a Bash command writes other than `> name.ext <<EOF`, `qtest ps '...'` and
# `powershell -Command '...'` (a heredoc to "$F", `tee x.ps1 <<EOF`, `echo '...' >> x.ps1` are read as shell or
# dropped). The match rule is a heuristic over text, not a parser: it was measured, not proved.
# Report mode: `python3 tools/hooks/locale-text-gate.py --scan <file>...` lists every site in whole files and exits 0
# (it judges existing code; the hook judges only what an edit adds).
# stdin (hook): {"tool_name": ..., "tool_input": {...}}. Exit 0 allow, 2 block.
import difflib, json, os, re, subprocess, sys

CODE_EXT = ('.ps1', '.psm1', '.psd1', '.cs', '.c', '.cpp', '.h', '.vbs', '.cmd', '.bat', '.sh', '.py')
SOURCE_EXT = CODE_EXT + ('.md', '.json', '.yml', '.yaml', '.wxs', '.xml', '.toml', '.mof')
SELF = os.path.realpath(__file__)

QUOTED = re.compile(r"(['\"])((?:(?!\1).)*)\1")
BIN_OP = re.compile(r"(?i)(?<![\w-])-[ci]?(?:not)?(?:match|like)\b|(?<![\w-])-[ci]?(?:eq|ne)\b(?=\s*['\"])|=~"
                    r"|\.(?:Contains|IndexOf|StartsWith|EndsWith)\s*\(")
CALL_OP = re.compile(r"(?i)\b(?:strstr|wcsstr|StrStrI?[AW]?|_wcsicmp|_stricmp|lstrcmpi?[AW]?|wcscmp|strcmp)\s*\("
                     r"|\[regex\]\s*::\s*(?:IsMatch|Matches|Match)\s*\(|\bRegex\s*[.:]+\s*(?:IsMatch|Matches|Match)\s*\(")
PIPE_OP = re.compile(r"(?i)\bSelect-String\b|(?<![\w-])[ef]?grep\b|\bfindstr\b")
SWITCH_OP = re.compile(r"(?i)\bswitch\s+-(?:regex|wildcard)\s*\(")
LOCALIZED = re.compile(
    r"(?:\.Message\b|\bLevelDisplayName\b|\bOpcodeDisplayName\b|\bTaskDisplayName\b|\bKeywordsDisplayNames\b"
    r"|\bDisplayName\b|\bFriendlyName\b|\.Caption\b|\.Description\b|\bStatusDescription\b|\bMainWindowTitle\b"
    r"|\bWindowTitle\b|\bGetWindowText\w*|\bCurrent\.Name\b|\bget_accName\b|\baccName\b|\bFormatMessage\w*"
    r"|\bwin_perror\b|\$Error\b|\bLocalizedName\b)")
WIN_PROG = re.compile(r"(?i)\b(?!cmd\.exe\b|powershell\.exe\b|pwsh\.exe\b)[\w-]+\.(?:exe|vbs)\b|\b[cw]script\b")
CMD_C = re.compile(r"(?i)\bcmd(?:\.exe)?\s+/[ck]\s+[\"'`\\]*\s*@?([^\s\"'`&|>]+)")
# cmd built-ins and file readers whose output is our own text (the lines of a file we wrote, an echo we chose)
CMD_BUILTIN = set('echo if type set exit call del erase copy move ren rename mkdir md rd rmdir cd chdir pushd popd '
                  'start title rem cls powershell powershell.exe pwsh pwsh.exe findstr findstr.exe find more for'.split())
PS_AMP = re.compile(r"(?:^|[\s|(;{=])&\s*(\$[\w:]+|(['\"])[^'\"]+\2|[\w.\\:-]+)")
PS_CMD_POS = re.compile(r"(?:^|[;{(|]|\$\(|=)\s*([a-z][a-z0-9_]*)(?=\s+[^=\s]|\s*$|\s*\))")
PS_WORDS = set('''if elseif else foreach for while do until switch return try catch finally param function filter
throw exit break continue trap begin process end class enum using where select sort group measure tee echo write cd
ls dir gci gc cat type copy cp move mv rm del ren mkdir md pushd popd sleep start kill ps gps gsv gp gi ni ii iex icm
default true false null not and or in data dynamicparam workflow parallel sequence inlinescript configuration hidden
static'''.split())
WIN_TOOLS = set('''schtasks netsh cmdkey systeminfo ipconfig whoami dism wmic fsutil compact bcdedit powercfg w32tm
auditpol gpresult winget driverquery tasklist vssadmin certutil icacls pnputil dsregcmd quser qwinsta chkdsk wevtutil
reg sc net query nltest secedit sfc manage-bde slmgr ospp'''.split())
TOOL_FILE = re.compile(r"(?i)(" + '|'.join(sorted(WIN_TOOLS - {'reg', 'sc', 'net', 'query', 'sfc'})) + ")")
VAR = re.compile(r"\$\{?(?:script:|global:|local:)?([A-Za-z_]\w*)")
NOT_VARS = {'_', 'PSItem', 'true', 'false', 'null', 'Matches', 'LASTEXITCODE', 'env'}
ASSIGN_PS = re.compile(r"^\s*(?:\[[\w.\[\]]+\]\s*)?\$(?:script:|global:|local:)?([A-Za-z_]\w*)\s*[+.]?=(?!=)\s*(.+)$")
ASSIGN_SH = re.compile(r"^\s*(?:local\s+|export\s+|readonly\s+|declare\s+\S+\s+)?([A-Za-z_]\w*)=(.+)$")
FOREACH = re.compile(r"(?i)\bforeach\s*\(\s*\$([A-Za-z_]\w*)\s+in\s+(.+?)\)\s*(?:\{|$)")
SINK_FILE = re.compile(r"(?:(?<![-=<>2&])>{1,2}\s*|\|\s*tee\s+(?:-a\s+)?|Out-File\s+(?:-(?:File)?Path\s+)?"
                       r"|(?:Set|Add)-Content\s+(?:-(?:Literal)?Path\s+)?)[\"']?([^\s\"'|;)]+\.[A-Za-z0-9]{1,5})\b")
FUNC_DEF = re.compile(r"(?im)^\s*(?:function\s+([\w-]+)|([\w-]+)\s*\(\)\s*\{?)")
BOUNDARY = re.compile(r"(?i)(?:-and|-or|-xor|-not|&&|\|\||!|\bif|\bwhile|\breturn|\belseif|(?<![=!<>])=)\s*$")
INVARIANT = re.compile(r"(?i)InvariantCulture|CultureInfo|\bInvariantInfo\b")
DATE_FMT = re.compile(r"(?:yy|MM|dd|HH|hh|mm|ss)")
DATE_STD_CULTURE = set('dDfFgGMmtTUYy')
INVARIANT_STD = ('o', 'O', 'r', 'R', 's', 'u')
R3_GETDATE = re.compile(r"(?i)\bGet-Date\b[^|;\n]*?-Format\s+(['\"]?)([^'\"\s;|)]+)")
R3_TOSTRING = re.compile(r"\.ToString\(\s*(['\"])([^'\"]+)\1\s*\)")
R3_FMTOP = re.compile(r"\{\d+:([^}]*)\}")
R3_PARSE = re.compile(r"(?i)\bDateTime(?:Offset)?\]?\s*(?:::|\.)\s*(?:Try)?Parse(?:Exact)?\s*\(")
# Well-known principals whose NAMES Windows translates (Administratoren, Benutzer, Jeder, NETZWERKDIENST ...): the code
# must name them by SID. This is the gate's list of what to FLAG, never a list any code may match against.
# SYSTEM / LOCAL SERVICE / NETWORK SERVICE as a schtasks /RU value are documented keywords (Learn, schtasks create)
# and are not flagged there; a local account we created ("user") is our own name and is not flagged either.
R4 = re.compile(
    r"(?i)(?:NT[ -]AUTHORITY\\|BUILTIN\\"
    r"|(?:/RU|-UserId|-GroupId|-Group|-Member|/grant(?::r)?|/deny|/remove(?::[gd])?|\bnet\s+localgroup|NTAccount\()"
    r"\s*[\"']?(?:Administrators?|Users|Everyone|Guests?|Authenticated Users|Remote Desktop Users|Power Users"
    r"|Backup Operators|Interactive|Creator Owner|Event Log Readers|Performance Log Users|Remote Management Users)\b"
    r"|(?:-UserId|-GroupId|-Group|NTAccount\()\s*[\"']?(?:Network Service|Local Service|System)\b)")
R4_CONSUMER = re.compile(
    r"(?i)NTAccount|AccessRule|-UserId\b|-GroupId\b|-Group\b|-Member\b|/RU\b|\bicacls\b|\bnet\s+localgroup\b|\btakeown\b"
    r"|LocalGroup|LookupAccountName|-[ci]?(?:eq|ne|match|like)\b|==|!=|\bstr\w*cmp\b|\bwcs\w*cmp\b|\bEquals\b")
# PRODUCT code - never exempt for forced English: the four component trees and winutils, the guest scripts, packaging,
# dom0, the product tools, and the Office registration scripts (owner 2026-12-10: «office registration may be part of
# the product»). Everything else (mgmt/, tools/, scratchpad probes, a Bash command) is harness.
PRODUCT_PATH = re.compile(r"(?:^|/)(?:agent|core-agent|winutils|driver|guest|packaging|dom0"
                          r"|tools/(?:wgcbroker|notifhost|notify-proxy)|scratchpad/m365-1209)/")
SEARCH_ARG = re.compile(r"(\b(?:[ef]?grep|rg|sed|awk|findstr|xerj-check(?:\s+\w+)?)\b(?:\s+-[\w-]+(?:=\S+)?)*)\s+(['\"])(?:(?!\2).)*\2")
COMMENT = re.compile(r"^\s*(?:#|//|REM\s|::|')", re.I)
IF_COND = re.compile(r"(?i)\b(?:else)?if\s*\((?:[^()]|\((?:[^()]|\([^()]*\))*\))*\)")
SCRIPTBLOCK_PARAM = re.compile(r"(?i)\[scriptblock\]\s*\$([A-Za-z_]\w*)")
PATH_PAT = re.compile(r"\w+(?:\\\\\w+)+")                       # ROOT\\DISPLAY, DriverStore\\FileRepository
FILE_NAME = re.compile(r"(?i)[\w-]+\\?\.(?:exe|dll|sys|log|txt|json|ps1|psm1|cmd|bat|msi|inf|cat|vbs|xml|cab|zip|png|ini)\b")
PIPE_STOP = re.compile(r"(?:&&|\|\||;|\b(?:then|do|else|elif|if|while|until)\s)\s*$")


def mask_quotes(s):
    """s with every quoted string's inside replaced by '_' (same length): brackets and separators inside a string
    are not structure."""
    return QUOTED.sub(lambda q: q.group(1) + '_' * len(q.group(2)) + q.group(1), s)


def pattern_has_word(pat):
    s = re.sub(r"\$\([^)]*\)|\$\{[^}]*\}|\$[\w:]+", "", pat)      # interpolation is data, not a word
    s = FILE_NAME.sub("", s)                                     # a file or image name is an identity, not a word
    s = PATH_PAT.sub("", s)                                      # so is a registry, device or directory path
    s = re.sub(r"\(\?[a-zA-Z]+\)", "", s)                        # inline flags
    s = re.sub(r"\\[pP]\{[^}]*\}|\\.", "", s)                    # escapes
    s = re.sub(r"\[[^\]]*\]", "", s)                             # character classes
    # an identifier - inner capital (LogDir, EnableLUA) or underscore (REG_DWORD, WU_E_X) - is never a translated word
    s = re.sub(r"\b[A-Za-z0-9]*(?:[a-z][A-Z]|_)[A-Za-z0-9_]*\b", "", s)
    return re.search(r"[^\W\d_]{2,}", s) is not None


def logical_lines(text):
    """[(text, [physical line numbers])]: comment lines dropped, continued lines (| ` \\ at the end, | at the start
    of the next) joined."""
    out, buf, nums = [], [], []
    for n, ln in enumerate(text.splitlines(), 1):
        if COMMENT.match(ln):
            continue
        s = ln.rstrip()
        if buf and not (re.search(r"[|`\\]$", buf[-1]) or re.match(r"\s*\|", s)):
            out.append((' '.join(x.rstrip('`\\') for x in buf), nums))
            buf, nums = [], []
        buf.append(s)
        nums.append(n)
    if buf:
        out.append((' '.join(x.rstrip('`\\') for x in buf), nums))
    return out


def operand_left(s, pipeline=False):
    """The expression that ends s: a binary operator's left operand, or (pipeline=True) the whole pipeline feeding a
    stream match, back to the statement boundary."""
    ms, depth, k = mask_quotes(s), 0, len(s)
    while k > 0:
        c = ms[k - 1]
        if c in ')]}':
            depth += 1
        elif c in '([{':
            if depth == 0:
                break
            depth -= 1
        elif depth == 0 and pipeline and PIPE_STOP.search(ms[:k]):
            break
        elif depth == 0 and not pipeline and (c in ';|,' or (c == ' ' and BOUNDARY.search(ms[:k]))):
            break
        k -= 1
    return s[k:].strip()


_OURS = None


def our_programs():
    """Names of the programs this repository builds (its .vcxproj/.csproj files, submodules included)."""
    global _OURS
    if _OURS is None:
        repo = os.path.dirname(os.path.dirname(os.path.dirname(SELF)))
        r = subprocess.run(['git', '-C', repo, 'ls-files', '--recurse-submodules', '*.vcxproj', '*.csproj'],
                           capture_output=True, text=True)
        _OURS = {os.path.basename(p).rsplit('.', 1)[0].lower() for p in r.stdout.split()}
    return _OURS


def is_ours(name, t):
    """A program we build prints our own text - but not on stderr, where win_perror puts Windows' FormatMessage text
    (the 2026-10-14 clock-sync breach matched qrexec-client-vm's `2>&1`)."""
    base = re.split(r"[\\/]", name.strip('"\'`()'))[-1].lower()
    base = base[:-4] if base.endswith(('.exe', '.vbs')) else base
    return base in our_programs() and not re.search(r"[2*]>&1|2>\s*&1", t)


def is_native(t, ctx, at):
    lang, funcs = ctx['lang'], ctx['funcs']
    if lang in ('c', 'py'):
        return None
    # FORCED ENGLISH (owner 2026-12-10: «if we can force English, we may match» / «yes, harness may. but office
    # registration may be part of the product»). MY READING, not the owner's words: HARNESS code may match a tool's
    # output when the call itself forces English; PRODUCT code (PRODUCT_PATH) never. (The other reading - forced English
    # matchable anywhere, «harness may» answering lint L25 - would drop the PRODUCT_PATH condition below.) Measured
    # 2026-12-10 on win11de-lapp (de-DE UI, 99 en-US .mui against 1681 de-DE): the `dism /English /?` BANNER printed
    # English, plain `dism /?` German; data labels and error lines were not measured. Measured NOT forceable there: an en-US
    # thread UI culture left event Message/LevelDisplayName and Win32 FormatMessage text ("Zugriff verweigert") German
    # (it does switch managed .NET text, but an Exception.Message may carry either, so it is not exempt);
    # `wevtutil /l:en-US` still printed "Level: Informationen". Only a dism call carrying /English is exempt.
    if not ctx.get('product'):
        t = re.sub(r"(?i)&?\s*\bdism(?:\.exe)?\b[^|;\n#]*?\s/English\b[^|;\n#]*", " ", t)
    if lang == 'sh':
        # the shell runs no Windows program itself: only a quoted guest command does, named by its first word
        for q in QUOTED.finditer(SEARCH_ARG.sub(r"\1 ''", t)):   # grep 'winget' searches for a word, runs nothing
            for seg in re.split(r"&&?|\|\|?", q.group(2)):
                c = re.match(r"(?i)\s*@?\s*cmd(?:\.exe)?\s+/[ck]\s+[\"'`\\(]*\s*@?", seg)
                w = (seg[c.end():] if c else seg).split()
                w = w[0].lower().strip('"\'`()') if w else ''
                if (w in WIN_TOOLS or w in ('cscript', 'wscript') or
                        (w.endswith(('.exe', '.vbs')) and w not in ('cmd.exe', 'powershell.exe', 'pwsh.exe')) or
                        (c and w and w not in CMD_BUILTIN and not w.endswith(('.cmd', '.bat', '.ps1')))) \
                        and not is_ours(w, q.group(2)):
                    return w
        return None
    for m in WIN_PROG.finditer(QUOTED.sub("''", t)):  # a quoted 'x.exe' is data; `& 'x.exe'` is PS_AMP's
        if not is_ours(m.group(0), t):
            return m.group(0)
    for m in CMD_C.finditer(t):
        w = m.group(1).lower().lstrip('(')
        if w and w not in CMD_BUILTIN and not w.endswith(('.cmd', '.bat', '.ps1')) and not is_ours(w, t):
            return 'cmd /c ' + m.group(1)
    if lang == 'ps':
        for m in PS_AMP.finditer(t):
            w = m.group(1).strip('\'"')
            if w.lower() in ('cmd', 'cmd.exe', 'powershell', 'powershell.exe', 'pwsh', 'pwsh.exe') or is_ours(w, t):
                continue
            if w.startswith('$'):
                # a call through a variable is a native program unless the variable was set to something else
                # (a script block, a .ps1, a program we build): resolved through its latest assignment
                last = [a for a in ctx['assigns'].get(VAR.match(w).group(1) if VAR.match(w) else '', []) if a[0] <= at]
                prog = WIN_PROG.search(last[-1][2]) if last else None
                if not last or (prog and not is_ours(prog.group(0), t)):
                    return '& ' + w
            elif '-' not in w and not w.lower().endswith('.ps1') and w.lower() not in funcs:
                return '& ' + w
        bt = QUOTED.sub("''", t)
        for m in PS_CMD_POS.finditer(bt):
            # a bare word is a program when it is a known tool's name or takes a /switch (secedit /export): a bare
            # English word inside a multi-line string is neither
            w = m.group(1)
            if w not in PS_WORDS and w not in funcs and (w in WIN_TOOLS or bt[m.end():].lstrip().startswith('/')):
                return w
    return None


def taint(t, at, ctx):
    """Why text t is translated text at line `at`, or None."""
    n = is_native(t, ctx, at)
    if n:
        return f"output of {n}"
    m = LOCALIZED.search(t)
    if m:
        return f"translated property {m.group(0)}"
    for v in VAR.findall(t):
        if v in NOT_VARS:
            continue
        last = [a for a in ctx['assigns'].get(v, []) if a[0] <= at]
        if last and last[-1][1]:
            return f"${v}, {last[-1][1]} (line {last[-1][0]})"
    return None


def subject_of(line, m, kind):
    if kind in ('call', 'switch'):
        depth, k = 1, m.end()
        while k < len(line) and depth:
            depth += {'(': 1, ')': -1}.get(line[k], 0)
            k += 1
        return line[m.end():k - 1]
    head = line[:m.start()]
    if kind == 'pipe':
        return operand_left(head, pipeline=True) if re.search(r"\|\s*(?:command\s+)?$", head) else ''
    left = operand_left(head)
    # the pipeline element itself (or Select-String's .Line) carries the pipeline's text; any other property of it is
    # a field of an object (a service's State, a process's Path) and is judged on its own name
    if re.fullmatch(r"\"?\$(?:_|PSItem)\"?(?:\.Line|\.ToString\(\))?", left):
        pm = list(re.finditer(r"(?i)\|\s*(?:Where-Object|where|\?|ForEach-Object|foreach|%)\s*\{", head))
        return head[:pm[-1].start()] if pm else head
    return left


def patterns_of(line, m, kind, subject):
    rest = line[m.end():]
    if kind == 'call':
        return [q.group(2) for q in QUOTED.finditer(subject)], []
    if kind == 'switch':
        body = rest[len(subject) + 1:]           # a branch label is a quoted string followed by its block
        return [q.group(2) for q in QUOTED.finditer(body) if body[q.end():].lstrip().startswith('{')], []
    if kind == 'bin':
        q = re.match(r"\s*(['\"])((?:(?!\1).)*)\1", rest)
        return ([q.group(2)] if q else []), []
    q = QUOTED.search(rest)
    b = re.match(r"\s*(?:-\S+\s+)*([^\s'\"|;-][^\s|;)]*)", rest)
    if q and (not b or q.start() < b.start(1)):
        pat, end = q.group(2), q.end()
    elif b:
        pat, end = b.group(1), b.end(1)
    else:
        return [], []
    files = re.split(r"[|;)]", rest[end:], maxsplit=1)[0].split()
    return [pat], [f.strip('\'"') for f in files if not f.startswith('-')]


def analyse(text, lang, product=False):
    """[(line_no, rule, involved_line_nos, why)] for every site in text. lang: ps | sh | c | py."""
    if lang == 'py':        # host tooling: a PowerShell line inside it is a string (data); see CANNOT SEE
        return []
    out = []
    funcs = {(a or b).lower() for a, b in FUNC_DEF.findall(text)}
    ctx = {'lang': lang, 'funcs': funcs, 'assigns': {}, 'files': {}, 'product': product}
    for line, nums in logical_lines(text):
        at = nums[0]
        pieces = [line] if lang != 'sh' else re.split(r";|&&|\|\|", line)
        for p in pieces:
            a = (ASSIGN_PS if lang != 'sh' else ASSIGN_SH).match(p)
            if a:
                # a string we compose that STARTS with our own literal ("unreachable: $msg") is ours at its head
                ours = re.match(r"\s*\"[^$\"]*[^\W\d_]{2}", a.group(2))
                value = IF_COND.sub('', a.group(2))     # an if/elseif condition is tested, not assigned
                why = None if ours else taint(value, at, ctx)
                ctx['assigns'].setdefault(a.group(1), []).append((at, why, a.group(2)))
        for sb in SCRIPTBLOCK_PARAM.finditer(line):       # `& $replace` on a [scriptblock] parameter runs our code
            ctx['assigns'].setdefault(sb.group(1), []).append((at, None, '{'))
        for f in FOREACH.finditer(line):
            ctx['assigns'].setdefault(f.group(1), []).append((at, taint(f.group(2), at, ctx), f.group(2)))
        for s in SINK_FILE.finditer(line):
            why = taint(line[:s.start()], at, ctx)
            if why:
                ctx['files'][re.split(r"[\\/]", s.group(1))[-1]] = (at, why)
        ops = [(m, 'bin') for m in BIN_OP.finditer(line)] + [(m, 'call') for m in CALL_OP.finditer(line)] + \
              [(m, 'pipe') for m in PIPE_OP.finditer(line)] + [(m, 'switch') for m in SWITCH_OP.finditer(line)]
        for m, kind in ops:
            subj = subject_of(line, m, kind)
            pats, files = patterns_of(line, m, kind, subj)
            nonascii = [p for p in pats if any(ord(ch) > 127 and ch.isalpha() for ch in p)]
            if nonascii and lang != 'sh':
                out.append((at, 'R2', nums, f"pattern holds a translated word: {nonascii[0][:40]!r}"))
                continue
            # in shell text a non-ASCII word is usually a search over our own prose (a quote, a German doc): it is a
            # defect only where the subject is translated text, which is R1's test
            worded = [p for p in pats if pattern_has_word(p)]
            if not worded:
                continue
            why = taint(QUOTED.sub(lambda q: q.group(0) if q.group(2) not in pats else "''", subj), at, ctx) if subj else None
            for f in files if not why else []:
                base = re.split(r"[\\/]", f)[-1]
                if base in ctx['files'] and ctx['files'][base][0] <= at:
                    why = f"{base}, written from {ctx['files'][base][1]} (line {ctx['files'][base][0]})"
                elif '.' in base and TOOL_FILE.search(base) and not base.lower().endswith(SOURCE_EXT):
                    why = f"a saved capture of a Windows tool ({base})"
                if why:
                    break
            if why:
                inv = nums + [int(x) for x in re.findall(r"\(line (\d+)\)", why)]
                out.append((at, 'R1', inv, f"matches {why}; pattern {worded[0][:40]!r} is a word"))
    for i, raw in enumerate(text.splitlines(), 1):
        if COMMENT.match(raw):
            continue
        # in shell text a search tool's pattern argument is the words searched FOR (an audit), not code
        raw = SEARCH_ARG.sub(r"\1 ''", raw) if lang == 'sh' else raw
        if lang in ('ps', 'sh', 'c') and not INVARIANT.search(raw):
            for m in R3_GETDATE.finditer(raw):
                if m.group(2) not in INVARIANT_STD:
                    out.append((i, 'R3', [i], f"Get-Date -Format {m.group(2)!r} uses the current culture's calendar"))
            for m in R3_TOSTRING.finditer(raw):
                f = m.group(2)
                if f in INVARIANT_STD:
                    continue
                if DATE_FMT.search(f) or (len(f) == 1 and f in DATE_STD_CULTURE and re.search(r"(?i)date|time|since|now|utc", raw)):
                    out.append((i, 'R3', [i], f"ToString({f!r}) with no format provider uses the current culture"))
            for m in R3_FMTOP.finditer(raw):
                if DATE_FMT.search(m.group(1)) and re.search(r"-f\b|String\.Format|\$\"", raw):
                    out.append((i, 'R3', [i], f"date format {{..:{m.group(1)}}} uses the current culture"))
            if R3_PARSE.search(raw):
                out.append((i, 'R3', [i], "DateTime parse with no InvariantCulture provider uses the current culture"))
        # an account NAME is a defect where something resolves or compares it - not in a log line, comment or fixture
        code = raw[:mask_quotes(raw).find(' #')] if ' #' in mask_quotes(raw) else raw
        code = code[:mask_quotes(code).find('//')] if lang == 'c' and '//' in mask_quotes(code) else code
        m4 = R4.search(code)
        if m4 and R4_CONSUMER.search(code if lang == 'sh' else mask_quotes(code)):
            out.append((i, 'R4', [i], f"account/group by NAME ({m4.group(0).strip()[:30]!r}) - names are translated; use the SID"))
    return sorted(out)


def added_line_numbers(old, new):
    a, b = old.splitlines(), new.splitlines()
    added = set()
    for tag, _i1, _i2, j1, j2 in difflib.SequenceMatcher(None, a, b, autojunk=False).get_opcodes():
        if tag in ('insert', 'replace'):
            added.update(range(j1 + 1, j2 + 1))
    return added


def lang_of(path):
    p = path.lower()
    if p.endswith(('.ps1', '.psm1', '.psd1', '.vbs', '.cmd', '.bat')):
        return 'ps'
    if p.endswith(('.c', '.cpp', '.h', '.cs')):
        return 'c'
    if p.endswith('.py'):
        return 'py'
    return 'sh'


def bash_text(cmd):
    """[(lang, text)]: the command's shell text, and every program it carries judged in ITS language - a heredoc body
    by its interpreter or its target file's extension, a `qtest ps '...'` / `powershell -Command '...'` string as
    PowerShell. A heredoc that feeds prose (a results file, a Jev state) is dropped."""
    lines = cmd.split('\n')
    keep, pieces, i = [], [], 0
    while i < len(lines):
        ln = lines[i]
        h = re.search(r"<<-?\s*['\"]?(\w+)['\"]?", ln)
        if h:
            term = h.group(1)
            j = i + 1
            while j < len(lines) and lines[j].strip() != term:
                j += 1
            interp = re.search(r"(?:^|[|;&]\s*)(bash|sh|pwsh|powershell(?:\.exe)?|python3?)(?:\s+-I)?(?:\s+-s?)?(?:\s|$)", ln)
            tgt = re.search(r">{1,2}\s*[\"']?([^\s\"'|;]+)", ln)
            body = '\n'.join(lines[i + 1:j])
            if tgt and tgt.group(1).lower().endswith(CODE_EXT):
                pieces.append((lang_of(tgt.group(1)), body, bool(PRODUCT_PATH.search(tgt.group(1)))))
            elif interp:
                w = interp.group(1).lower()
                pieces.append(('ps' if w.startswith(('pwsh', 'powershell')) else 'py' if w.startswith('python') else 'sh', body, False))
            keep.append(ln)
            keep.extend([''] * (j - i - 1))
            if j < len(lines):
                keep.append(lines[j])
            i = j + 1
            continue
        keep.append(ln)
        i += 1
    shell = '\n'.join(keep)
    for m in re.finditer(r"(?:\bqtest\s+ps|\b(?:powershell|pwsh)(?:\.exe)?\b[^'\"|;]*?\s-(?:Command|c))\s+(['\"])((?:\\.|(?!\1).)*)\1", shell):
        body = m.group(2).replace('\\$', '$').replace('\\"', '"').replace('\\`', '`') if m.group(1) == '"' else m.group(2)
        pieces.append(('ps', re.sub(r";\s*", "\n", body), False))
    return [('sh', shell, False)] + pieces


def report(findings, lines, header):
    msg = [header]
    for n, rule, _inv, why in findings:
        src = lines[n - 1].strip()[:160] if 0 < n <= len(lines) else ''
        msg.append(f"  line {n} [{rule}] {why}\n      {src}")
    return '\n'.join(msg)


def main():
    if len(sys.argv) > 1 and sys.argv[1] == '--scan':
        total = 0
        for p in sys.argv[2:]:
            try:
                t = open(p, encoding='utf-8', errors='replace').read()
            except OSError:
                continue
            f = analyse(t, lang_of(p), bool(PRODUCT_PATH.search(os.path.abspath(p))))
            total += len(f)
            if f:
                print(report(f, t.splitlines(), p))
        print(f"SITES {total}")
        return 0
    try:
        hook = json.loads(sys.stdin.read())
    except Exception:
        return 0
    tool = hook.get('tool_name') or ''
    ti = hook.get('tool_input') or {}
    if tool == 'Bash':
        found, lines = [], []
        for lang, text, product in bash_text(str(ti.get('command') or '')):
            off = len(lines)                     # pieces are reported one after another, numbered as one listing
            found += [(n + off, rule, [x + off for x in inv],
                       re.sub(r"\(line (\d+)\)", lambda q: f"(line {int(q.group(1)) + off})", why))
                      for n, rule, inv, why in analyse(text, lang, product)]
            lines += text.splitlines() or ['']
        where = 'this Bash command'
    else:
        path = str(ti.get('file_path') or '')
        if not path.lower().endswith(CODE_EXT) or os.path.realpath(path) == SELF:
            return 0
        try:
            old = open(path, encoding='utf-8', errors='replace').read()
        except OSError:
            old = ''
        if tool == 'Write':
            new = str(ti.get('content') or '')
        else:
            new = old
            edits = ti.get('edits') if tool == 'MultiEdit' else [ti]
            for e in edits or []:
                o, n = str(e.get('old_string') or ''), str(e.get('new_string') or '')
                if o and o in new:
                    new = new.replace(o, n) if e.get('replace_all') else new.replace(o, n, 1)
                else:
                    new = new + '\n' + n          # cannot place it: judge the new text on its own
        added = added_line_numbers(old, new)
        found = [f for f in analyse(new, lang_of(path), bool(PRODUCT_PATH.search(os.path.abspath(path))))
                 if any(x in added for x in f[2])]
        where = path
        lines = new.splitlines()
    if not found:
        return 0
    sys.stderr.write(report(found, lines,
        f"BLOCKED by tools/hooks/locale-text-gate.py: {where} adds locale-dependent code. Owner 2026-12-10: «we cannot "
        "rely on any fixed strings that are local dependent ... no \"dictionaries\" anywhere». Read the value that carries "
        "the fact - exit code, HRESULT, enum, numeric property, GUID, provider+event ID, EventData field, SID, "
        "InvariantCulture - and print text as data only. No exemption marker exists: change the line.") + '\n')
    return 2


if __name__ == '__main__':
    # A runtime crash BLOCKS (exit 2): a hook exit other than 0/2 lets the call through, which would turn a gate defect
    # into a silent pass. A syntax or import-time error exits 1 before this try and is NOT blocking. Repairing a broken
    # gate needs a receipt (Bash); the escape that needs neither is removing its entry from .claude/settings.json.
    try:
        sys.exit(main())
    except Exception as e:  # noqa: BLE001 - every failure of the gate is reported, none is swallowed
        sys.stderr.write(f"BLOCKED: tools/hooks/locale-text-gate.py crashed ({type(e).__name__}: {e}) - fix the gate "
                         "(an Edit of the gate itself is never judged)\n")
        sys.exit(2)
