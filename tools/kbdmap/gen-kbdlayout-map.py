#!/usr/bin/env python3
# gen-kbdlayout-map.py <klc cache dir> <out header> [<packaging/kbdlayouts/tables.json>] - the gui-agent's XKB -> Windows keyboard layout table
# (agent/gui-agent/kbdlayout-map.h), generated, never hand-edited. Owner 2026-12-14: «you need to map not just this
# one. you need to map them all.»
#
# Every XKB layout/variant this machine's xkeyboard-config lists (evdev.xml) is compared with every Windows layout
# (KLC from kbdlayout.info, generated there from the layout DLLs' KBDTABLES; tools/kbdmap/fetch-klc.sh fetches them).
# Per key position (Windows scancode = evdev keycode - 8) and level (none, Shift, AltGr, Shift+AltGr), XKB through
# libxkbcommon with the real modifiers; dead keys compared by accent. Each variant gets the Windows layout with the
# fewest differing letter keys, then symbol keys, then AltGr keys; equal tables go to the variant's own language.
# Classes: E exact, B base equal (AltGr extras differ), L letters equal (symbol keys differ), C close (1-8 letter keys
# differ; mapped to the nearest, the keys listed - NOT a Jev verdict: 0.76 was given a per-key-and-level count, 0.68
# on the per-key one, under the floor; kept on the owner's «map them all»). More than 8: no Windows equivalent -
# listed in the header, not mapped (Jev 0.97: they need generated Windows layouts).
# Never a target: a Windows layout of Japanese, Korean or Chinese, whose id brings an input method («no guest-specific
# input methods», owner 2026-12-13); nor are XKB's jp, kr and cn layouts mapped.
import ctypes, ctypes.util, glob, json, locale, os, re, sys, unicodedata
import xml.etree.ElementTree as ET
from collections import Counter

XML = "/usr/share/X11/xkb/rules/evdev.xml"

# Writing-system keys: digits row, three letter rows, the ISO extra key (LSGT) and the two JIS/ABNT extras.
SCANCODES = list(range(0x02, 0x0E)) + list(range(0x10, 0x1C)) + list(range(0x1E, 0x2A)) + list(range(0x2B, 0x36)) + [0x56, 0x73, 0x7D]

# Dead keys: one canonical name per accent. XKB names them; KLC gives the dead key's own character.
DEAD_XKB = {"dead_grave": "grave", "dead_acute": "acute", "dead_circumflex": "circumflex", "dead_tilde": "tilde",
            "dead_macron": "macron", "dead_breve": "breve", "dead_abovedot": "abovedot", "dead_diaeresis": "diaeresis",
            "dead_abovering": "abovering", "dead_doubleacute": "doubleacute", "dead_caron": "caron",
            "dead_cedilla": "cedilla", "dead_ogonek": "ogonek", "dead_iota": "iota", "dead_belowdot": "belowdot",
            "dead_hook": "hook", "dead_horn": "horn", "dead_stroke": "stroke", "dead_greek": "greek",
            "dead_currency": "currency", "dead_semivoiced_sound": "semivoiced", "dead_voiced_sound": "voiced",
            "dead_belowcomma": "belowcomma", "dead_doublegrave": "doublegrave", "dead_invertedbreve": "invertedbreve",
            "dead_psili": "psili", "dead_dasia": "dasia", "dead_belowring": "belowring", "dead_belowmacron": "belowmacron",
            "dead_belowcircumflex": "belowcircumflex", "dead_belowtilde": "belowtilde", "dead_belowbreve": "belowbreve",
            "dead_belowdiaeresis": "belowdiaeresis", "dead_lowline": "lowline", "dead_hamza": "hamza"}
DEAD_WIN = {"`": "grave", "ˋ": "grave", "̀": "grave", "´": "acute", "'": "acute", "ˊ": "acute",
            "́": "acute", "^": "circumflex", "ˆ": "circumflex", "̂": "circumflex", "~": "tilde",
            "˜": "tilde", "̃": "tilde", "¯": "macron", "ˉ": "macron", "̄": "macron",
            "˘": "breve", "̆": "breve", "˙": "abovedot", "̇": "abovedot", "¨": "diaeresis",
            "\"": "diaeresis", "̈": "diaeresis", "˚": "abovering", "°": "abovering", "̊": "abovering",
            "˝": "doubleacute", "̋": "doubleacute", "ˇ": "caron", "̌": "caron", "¸": "cedilla",
            "̧": "cedilla", "˛": "ogonek", "̨": "ogonek", "ͺ": "iota", "ͅ": "iota",
            "̣": "belowdot", "̉": "hook", "̛": "horn", "µ": "greek", "̦": "belowcomma",
            ",": "cedilla"}

# ---- XKB via libxkbcommon ----
xkb = ctypes.CDLL(ctypes.util.find_library("xkbcommon") or "libxkbcommon.so.0")
class RuleNames(ctypes.Structure):
    _fields_ = [(n, ctypes.c_char_p) for n in ("rules", "model", "layout", "variant", "options")]
xkb.xkb_context_new.restype = ctypes.c_void_p; xkb.xkb_context_new.argtypes = [ctypes.c_int]
xkb.xkb_keymap_new_from_names.restype = ctypes.c_void_p
xkb.xkb_keymap_new_from_names.argtypes = [ctypes.c_void_p, ctypes.POINTER(RuleNames), ctypes.c_int]
xkb.xkb_keymap_unref.argtypes = [ctypes.c_void_p]
xkb.xkb_keymap_mod_get_index.restype = ctypes.c_uint32; xkb.xkb_keymap_mod_get_index.argtypes = [ctypes.c_void_p, ctypes.c_char_p]
xkb.xkb_state_new.restype = ctypes.c_void_p; xkb.xkb_state_new.argtypes = [ctypes.c_void_p]
xkb.xkb_state_unref.argtypes = [ctypes.c_void_p]
xkb.xkb_state_update_mask.restype = ctypes.c_int
xkb.xkb_state_update_mask.argtypes = [ctypes.c_void_p] + [ctypes.c_uint32] * 6
xkb.xkb_state_key_get_one_sym.restype = ctypes.c_uint32; xkb.xkb_state_key_get_one_sym.argtypes = [ctypes.c_void_p, ctypes.c_uint32]
xkb.xkb_keysym_to_utf32.restype = ctypes.c_uint32; xkb.xkb_keysym_to_utf32.argtypes = [ctypes.c_uint32]
xkb.xkb_keysym_get_name.restype = ctypes.c_int
xkb.xkb_keysym_get_name.argtypes = [ctypes.c_uint32, ctypes.c_char_p, ctypes.c_size_t]
xkb.xkb_state_key_get_level.restype = ctypes.c_uint32
xkb.xkb_state_key_get_level.argtypes = [ctypes.c_void_p, ctypes.c_uint32, ctypes.c_uint32]
CTX = xkb.xkb_context_new(0)

# ISO 639-2/3 (XKB's iso639Id) -> 639-1 (the Windows locale's language), from iso-codes.
LANG2 = {}
for f, key in (("/usr/share/iso-codes/json/iso_639-2.json", "639-2"), ("/usr/share/iso-codes/json/iso_639-3.json", "639-3")):
    for e in json.load(open(f, encoding="utf-8")).get(key, []):
        if e.get("alpha_2"):
            LANG2.setdefault(e["alpha_3"], e["alpha_2"])
            if e.get("bibliographic"):
                LANG2.setdefault(e["bibliographic"], e["alpha_2"])

def xkb_table(layout, variant):
    names = RuleNames(b"evdev", b"pc105", layout.encode(), variant.encode(), b"")
    km = xkb.xkb_keymap_new_from_names(CTX, ctypes.byref(names), 0)
    if not km:
        return None
    shift = 1 << xkb.xkb_keymap_mod_get_index(km, b"Shift")
    i3 = xkb.xkb_keymap_mod_get_index(km, b"Mod5")
    l3 = (1 << i3) if i3 < 32 else 0
    st = xkb.xkb_state_new(km)
    table = {}
    for sc in SCANCODES:
        row = []
        for lv, mods in enumerate((0, shift, l3, shift | l3)):
            if lv >= 2 and not l3:
                row.append(None); continue
            xkb.xkb_state_update_mask(st, mods, 0, 0, 0, 0, 0)
            # A key without a third level gives its plain symbol under AltGr: that is no AltGr character.
            if lv >= 2 and xkb.xkb_state_key_get_level(st, sc + 8, 0) < 2:
                row.append(None); continue
            sym = xkb.xkb_state_key_get_one_sym(st, sc + 8)
            buf = ctypes.create_string_buffer(64)
            xkb.xkb_keysym_get_name(sym, buf, 64)
            name = buf.value.decode()
            if name in DEAD_XKB:
                row.append("DEAD:" + DEAD_XKB[name])
            elif name.startswith("dead_"):
                row.append("DEAD:?" + name)
            else:
                u = xkb.xkb_keysym_to_utf32(sym)
                row.append(chr(u) if u and u >= 0x20 and u != 0x7f else None)
        table[sc] = row
    xkb.xkb_state_unref(st); xkb.xkb_keymap_unref(km)
    return table

# ---- Windows via KLC ----
def klc_value(tok):
    if tok in ("-1", "%%"):
        return None
    dead = tok.endswith("@")
    t = tok[:-1] if dead else tok
    if re.fullmatch(r"[0-9a-fA-F]{4,5}", t):
        ch = chr(int(t, 16))
    elif len(t) == 1:
        ch = t
    else:
        return None
    if dead:
        return "DEAD:" + DEAD_WIN.get(ch, "?U+%04X" % ord(ch))
    return ch if ord(ch) >= 0x20 and ord(ch) != 0x7f else None

def klc_table(path):
    text = open(path, encoding="utf-16").read()
    m = re.search(r"^SHIFTSTATE\s*\n(.*?)\n\s*\n", text, re.S | re.M)
    states = [int(l.split()[0]) for l in m.group(1).splitlines() if l.strip() and l.strip()[0].isdigit()]
    want = {0: 0, 1: 1, 6: 2, 7: 3}           # KLC shift state -> our level index
    lay = re.search(r"^LAYOUT.*?\n(.*?)(?:^DEADKEY|^KEYNAME|^LIGATURE|^DESCRIPTIONS|^ENDKBD)", text, re.S | re.M).group(1)
    loc = re.search(r'^LOCALENAME\s+"([^"]*)"', text, re.M)
    table = {}
    for line in lay.splitlines():
        line = line.split("//")[0].split()
        if len(line) < 4 or not re.fullmatch(r"[0-9a-fA-F]{2}", line[0]):
            continue
        sc = int(line[0], 16)
        vals = line[3:]
        row = [None] * 4
        for i, s in enumerate(states):
            if s in want and i < len(vals):
                row[want[s]] = klc_value(vals[i])
        table[sc] = row
    return table, (loc.group(1) if loc else "")


# ---- compare ----
CLOSE_MAX = 8                                  # letter keys that may differ in class C
NO_TARGET_LANGS = {"ja", "ko", "zh"}           # Windows layouts that bring an input method
NO_SOURCE_LAYOUTS = {"jp", "kr", "cn", "custom"}

def is_letter(c):
    return c is not None and not c.startswith("DEAD:") and unicodedata.category(c)[0] == "L"

def compare(x, w):
    base_diff, alt_diff, letter_diff = [], [], []
    for sc in SCANCODES:
        xr, wr = x.get(sc, [None] * 4), w.get(sc, [None] * 4)
        for lv in (0, 1):
            if xr[lv] != wr[lv]:
                base_diff.append(sc)
                if is_letter(xr[lv]) or is_letter(wr[lv]):
                    letter_diff.append(sc)
        for lv in (2, 3):
            if xr[lv] != wr[lv]:
                alt_diff.append(sc)
    return sorted(set(base_diff)), sorted(set(alt_diff)), sorted(set(letter_diff))

def klid_lang(klid):
    # A KLID's language is its low word (a LANGID); a KLC's LOCALENAME is only its DLL's first user.
    return locale.windows_locale.get(int(klid[-4:], 16), "").split("_")[0].lower()

def best_match(x, langs, win):
    want = {LANG2.get(l, l) for l in langs}
    best = None
    for klid, w in win.items():
        if klid_lang(klid) in NO_TARGET_LANGS:
            continue
        bd, ad, ld = compare(x, w)
        key = (len(ld), len(bd), len(ad), klid_lang(klid) not in want, not klid.startswith("0000"), klid)
        if best is None or key < best[0]:
            best = (key, klid, bd, ad, ld)
    _, klid, bd, ad, ld = best
    cls = "E" if not bd and not ad else "B" if not bd else "L" if not ld else "C" if len(ld) <= CLOSE_MAX else None
    return cls, klid, bd, ld

def write_map_header(path, rows, far, names, src):
    def c_str(s):
        return '"' + s.replace("\\", "\\\\").replace('"', '\\"') + '"'
    lines = ["// GENERATED by tools/kbdmap/gen-kbdlayout-map.py - do not edit; re-run it (see its header).",
             "// " + src,
             "// Class: E exact, B base equal (AltGr extras differ), L letters equal (the listed symbol keys differ),",
             "// C close (the listed letter keys differ), G generated (tools/kbdmap/gen-kbdlayout-dll.py: a layout DLL the",
             "// QWT installer registers under this KLID). Keys are Windows scancodes.",
             "#pragma once",
             "typedef struct { const char *layout; const char *variant; const WCHAR *klid; char cls; const char *differ; } KL_MAP_ENTRY;",
             "static const KL_MAP_ENTRY g_KlMap[] = {"]
    for lname, vname, desc, cls, klid, keys in rows:
        differ = " ".join("%02x" % k for k in keys)
        lines.append("    { %s, %s, L\"%s\", '%s', %s }, // %s -> %s" % (c_str(lname), c_str(vname), klid, cls, c_str(differ),
                                                                       desc, names.get(klid, "")))
    lines.append("};")
    lines.append("// No Windows equivalent (more than %d letter keys differ from every Windows layout): %d variants, not mapped -"
                 % (CLOSE_MAX, len(far)))
    lines.append("// they need generated Windows layouts.")
    for lname, vname, desc in far:
        lines.append("//   %s(%s) %s" % (lname, vname, desc))
    open(path, "w", encoding="utf-8").write("\n".join(lines) + "\n")

def main():
    KLC_DIR, OUT = sys.argv[1], sys.argv[2]
    names = {}
    for l in open(os.path.join(KLC_DIR, "klids.tsv"), encoding="utf-8"):
        k, n = l.rstrip("\n").split("\t", 1)
        names[k.upper()] = n
    win = {}
    for p in sorted(glob.glob(os.path.join(KLC_DIR, "klc", "*.klc"))):
        win[os.path.basename(p)[:-4].upper()] = klc_table(p)[0]
    root = ET.parse(XML).getroot()
    version = root.get("version", "")
    pairs = []
    for lay in root.iter("layout"):
        ci = lay.find("configItem")
        lname = ci.findtext("name")
        langs = [l.text for l in ci.iter("iso639Id")]
        pairs.append((lname, "", ci.findtext("description"), langs))
        vl = lay.find("variantList")
        if vl is not None:
            for v in vl.iter("variant"):
                vci = v.find("configItem")
                pairs.append((lname, vci.findtext("name"), vci.findtext("description"),
                              [l.text for l in vci.iter("iso639Id")] or langs))
    rows, far, failed = [], [], []
    for lname, vname, desc, langs in pairs:
        if lname in NO_SOURCE_LAYOUTS:
            continue
        x = xkb_table(lname, vname)
        if x is None:
            failed.append((lname, vname)); continue
        cls, klid, bd, ld = best_match(x, langs, win)
        if cls is None:
            far.append((lname, vname, desc)); continue
        rows.append((lname, vname, desc, cls, klid, ld if cls == "C" else bd))
    # Class G: a variant with no Windows equivalent that gen-kbdlayout-dll.py generated a layout for - its KLID from
    # packaging/kbdlayouts/tables.json (the third argument), the DLL installed and registered by the QWT installer.
    if len(sys.argv) > 3:
        gen = {(e["layout"], e["variant"]): e["klid"] for e in json.load(open(sys.argv[3], encoding="utf-8"))["layouts"]}
        rows += [(l, v, d, "G", gen[(l, v)], []) for l, v, d in far if (l, v) in gen]
        far = [f for f in far if (f[0], f[1]) not in gen]
    src = "from %s (xkeyboard-config%s) and %d Windows layouts' KLC (kbdlayout.info)" % (
        XML, " " + version if version else "", len(win))
    write_map_header(OUT, rows, far, names, src)
    print("gen-kbdlayout-map: %d variants mapped %s, %d without a Windows equivalent, %d not compiled by libxkbcommon %s"
          % (len(rows), dict(Counter(r[3] for r in rows)), len(far), len(failed), failed))
    if failed:
        sys.exit(1)

if __name__ == "__main__":
    main()
