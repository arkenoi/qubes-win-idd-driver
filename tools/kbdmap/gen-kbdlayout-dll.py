#!/usr/bin/env python3
# gen-kbdlayout-dll.py <map header> <ids tsv> <out dir> - the C sources of a Windows keyboard layout DLL for every XKB
# variant that has no Windows equivalent. The list is the one gen-kbdlayout-map.py writes at the foot of
# agent/gui-agent/kbdlayout-map.h ("No Windows equivalent"); the key data comes from libxkbcommon through that script's
# own reader (xkb_table), so both sides read the same table. Jev 0.97 (2026-12-14): those variants need generated
# Windows layouts; owner 2026-12-14: «you need to map them all».
#
# Ids: <ids tsv> (tools/kbdmap/kbdgen-ids.tsv) is append-only - one line per variant ever generated, its index never
# reused or renumbered, because a KLID and a Layout Id are written into guests' registries and must mean the same
# layout across releases. Index n gives the DLL kbdq<n:03x>.dll, the KLID A<n:03X><LANGID> and the Layout Id
# <0F00+n:04x>.
#
# What one DLL holds (the shape of the WDK sample input/layout/kbdus, the tables written out instead of kbdtool's):
#   - ausVK: the US scancode -> VK table, the writing keys replaced. A key whose plain character is an ASCII letter
#     gets that letter's VK (so Ctrl+<letter> follows the letter, as Windows' own AZERTY/QWERTZ do); any other key keeps
#     its US position's VK (as Windows' Cyrillic layouts do), and a key whose position VK another key already took gets
#     the VK of its character (, . - + =) or a spare OEM VK. The digit row keeps VK_1..VK_0.
#   - one 5-column VK_TO_WCHARS table: none, Shift, Ctrl, AltGr (Ctrl+Alt), Shift+AltGr; CAPLOK where Shift is the
#     upper case of the plain letter, CAPLOKALTGR the same for AltGr. KLLF_ALTGR when any key has an AltGr level.
#   - dead keys: XKB's dead_* names (gen-kbdlayout-map.py's DEAD_XKB), each as its spacing accent; compositions are
#     libxkbcommon's en_US.UTF-8 Compose sequences <dead_X> <base> for every base the layout types (compose_table).
# Not generated, listed in the run's gaps.txt: a key whose symbol is outside the BMP (a WCHAR cannot hold it), and an
# XKB key that types more than one symbol (a ligature; xkb_table reads it as no symbol) - both come out WCH_NONE.
#
# Two modes, because only one machine has libxkbcommon and only the other has kbd.h:
#   tables <map header> <ids tsv> <tables json>   here (Linux): read every listed variant through libxkbcommon and write
#                                                 packaging/kbdlayouts/tables.json - committed, the generated C is not
#   emit <tables json> <out dir>                  CI (any machine, no libxkbcommon): the C and .def per layout,
#                                                 layouts.tsv, expect.tsv (what verify-kbdlayouts.ps1 checks), gaps.txt
import ctypes, importlib.util, json, os, re, sys

HERE = os.path.dirname(os.path.abspath(__file__))
kbdmap = None          # gen-kbdlayout-map.py, loaded by the tables mode only
SCANCODES = None       # the writing keys: gen-kbdlayout-map.py's list, carried in tables.json for the emit mode

# US positions (WDK kbd.h, KBD_TYPE 4).
US_VK = {**{sc: ord("1234567890"[sc - 2]) for sc in range(0x02, 0x0C)},
         0x0C: 0xBD, 0x0D: 0xBB, **{0x10 + i: ord(c) for i, c in enumerate("QWERTYUIOP")}, 0x1A: 0xDB, 0x1B: 0xDD,
         **{0x1E + i: ord(c) for i, c in enumerate("ASDFGHJKL")}, 0x27: 0xBA, 0x28: 0xDE, 0x29: 0xC0, 0x2B: 0xDC,
         **{0x2C + i: ord(c) for i, c in enumerate("ZXCVBNM")}, 0x33: 0xBC, 0x34: 0xBE, 0x35: 0xBF, 0x56: 0xE2,
         0x73: 0xC1, 0x7D: 0xDF}
SYMBOL_VK = {",": 0xBC, ".": 0xBE, "-": 0xBD, "+": 0xBB, "=": 0xBB}
# OEM VKs, then the letter VKs no key took, then the OEM-specific range (WinUser.h) - enough for every writing key.
SPARE_VK = ([0xBA, 0xBB, 0xBC, 0xBD, 0xBE, 0xBF, 0xC0, 0xDB, 0xDC, 0xDD, 0xDE, 0xDF, 0xE2, 0xC1, 0xC2]
            + list(range(0x41, 0x5B)) + [0x92, 0x93, 0x94, 0x95, 0x96, 0xE1, 0xE3, 0xE4, 0xE6] + list(range(0xE9, 0xF6)))
# accent -> (the dead key's own character, its combining mark or None)
ACCENT = {"grave": ("`", "\u0300"), "acute": ("\u00b4", "\u0301"), "circumflex": ("^", "\u0302"),
          "tilde": ("~", "\u0303"), "macron": ("\u00af", "\u0304"), "breve": ("\u02d8", "\u0306"),
          "abovedot": ("\u02d9", "\u0307"), "diaeresis": ("\u00a8", "\u0308"), "abovering": ("\u02da", "\u030a"),
          "doubleacute": ("\u02dd", "\u030b"), "caron": ("\u02c7", "\u030c"), "cedilla": ("\u00b8", "\u0327"),
          "ogonek": ("\u02db", "\u0328"), "iota": ("\u037a", "\u0345"), "belowdot": ("\u0323", "\u0323"),
          "hook": ("\u0309", "\u0309"), "horn": ("\u031b", "\u031b"), "belowcomma": ("\u0326", "\u0326"),
          "doublegrave": ("\u030f", "\u030f"), "invertedbreve": ("\u0311", "\u0311"), "psili": ("\u0313", "\u0313"),
          "dasia": ("\u0314", "\u0314"), "belowring": ("\u0325", "\u0325"), "belowmacron": ("\u0331", "\u0331"),
          "belowcircumflex": ("\u032d", "\u032d"), "belowtilde": ("\u0330", "\u0330"),
          "belowbreve": ("\u032e", "\u032e"), "belowdiaeresis": ("\u0324", "\u0324"), "lowline": ("_", "\u0332"),
          "stroke": ("\u0338", "\u0338"), "hamza": ("\u0654", "\u0654"), "greek": ("\u00b5", None),
          "currency": ("\u00a4", None), "semivoiced": ("\u309a", "\u309a"), "voiced": ("\u3099", "\u3099")}
CTRL_CHAR = {"[": 0x1B, "]": 0x1D, "\\": 0x1C}


def assign_vks(table):
    vk, used = {}, set()
    for sc in range(0x02, 0x0C):
        vk[sc] = US_VK[sc]; used.add(vk[sc])
    # A key that types nothing keeps kbd.h's own VK (dll_source leaves its T macro alone) and takes none here.
    rest = [sc for sc in SCANCODES if sc not in vk and any(table.get(sc, [None] * 4))]
    for sc in rest:                                   # an ASCII letter takes its own VK
        c = table[sc][0]
        if c and len(c) == 1 and "a" <= c.lower() <= "z" and ord(c.upper()) not in used:
            vk[sc] = ord(c.upper()); used.add(vk[sc])
    clash = []
    for sc in rest:                                   # then the US position, when free
        if sc in vk:
            continue
        if US_VK[sc] not in used:
            vk[sc] = US_VK[sc]; used.add(vk[sc])
        else:
            clash.append(sc)
    for sc in clash:                                  # then the character's VK, then a spare OEM VK
        want = SYMBOL_VK.get(table[sc][0] or "")
        pick = want if want is not None and want not in used else next(v for v in SPARE_VK if v not in used)
        vk[sc] = pick; used.add(pick)
    return vk


def wch(c):
    return "0x%04x" % ord(c)


# The Compose table dead keys compose by: XKB's, through libxkbcommon - what a Linux desktop in that locale types,
# not Unicode NFC (NFC gave dead_acute + space the spacing accent; Compose gives the apostrophe). en_US.UTF-8 is the
# table most locales' Compose files include.
COMPOSE_LOCALE = "en_US.UTF-8"


def compose_table(loc):
    """{accent: [[base, result], ...]} - every two-keysym Compose sequence <dead_X> <keysym> giving one BMP
    character, base being the second keysym's character, or "DEAD:<accent>" for <dead_X> <dead_X>."""
    x = kbdmap.xkb
    x.xkb_compose_table_new_from_locale.restype = ctypes.c_void_p
    x.xkb_compose_table_new_from_locale.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_int]
    x.xkb_compose_table_iterator_new.restype = ctypes.c_void_p
    x.xkb_compose_table_iterator_new.argtypes = [ctypes.c_void_p]
    x.xkb_compose_table_iterator_next.restype = ctypes.c_void_p
    x.xkb_compose_table_iterator_next.argtypes = [ctypes.c_void_p]
    x.xkb_compose_table_iterator_free.argtypes = [ctypes.c_void_p]
    x.xkb_compose_table_unref.argtypes = [ctypes.c_void_p]
    x.xkb_compose_table_entry_sequence.restype = ctypes.POINTER(ctypes.c_uint32)
    x.xkb_compose_table_entry_sequence.argtypes = [ctypes.c_void_p, ctypes.POINTER(ctypes.c_size_t)]
    x.xkb_compose_table_entry_utf8.restype = ctypes.c_char_p
    x.xkb_compose_table_entry_utf8.argtypes = [ctypes.c_void_p]
    tab = x.xkb_compose_table_new_from_locale(kbdmap.CTX, loc.encode(), 0)
    if not tab:
        sys.exit("gen-kbdlayout-dll: libxkbcommon has no Compose table for %s" % loc)
    b1, b2 = ctypes.create_string_buffer(64), ctypes.create_string_buffer(64)
    out = {}
    it = x.xkb_compose_table_iterator_new(tab)
    while True:
        e = x.xkb_compose_table_iterator_next(it)
        if not e:
            break
        n = ctypes.c_size_t(0)
        seq = x.xkb_compose_table_entry_sequence(e, ctypes.byref(n))
        res = (x.xkb_compose_table_entry_utf8(e) or b"").decode("utf-8", "replace")
        if n.value != 2 or len(res) != 1 or ord(res) > 0xFFFF:
            continue
        x.xkb_keysym_get_name(seq[0], b1, 64)
        x.xkb_keysym_get_name(seq[1], b2, 64)
        acc = kbdmap.DEAD_XKB.get(b1.value.decode())
        if acc is None:
            continue
        second = b2.value.decode()
        if second in kbdmap.DEAD_XKB:
            if kbdmap.DEAD_XKB[second] != acc:
                continue
            base = "DEAD:" + acc
        else:
            u = x.xkb_keysym_to_utf32(seq[1])
            if not u or u > 0xFFFF:
                continue
            base = chr(u)
        out.setdefault(acc, []).append([base, res])
    x.xkb_compose_table_iterator_free(it)
    x.xkb_compose_table_unref(tab)
    return {a: sorted(v) for a, v in sorted(out.items())}


def compositions(chars, dead, compose):
    """(base, dead key's character, result) per composition the layout can type: Compose's <dead_X> <base> for a
    base the layout types (space included), <dead_X> <dead_X> as the dead key's own character pressed twice."""
    out = []
    for accent, (spacing, mark) in sorted(dead.items()):
        for b, n in compose.get(accent, []):
            if b == "DEAD:" + accent:
                out.append((spacing, spacing, n))
            elif b in chars:
                out.append((b, spacing, n))
    seen, uniq = set(), []
    for b, s, n in out:
        if (b, s) not in seen:
            seen.add((b, s)); uniq.append((b, s, n))
    return uniq


def dll_source(name, desc, table, compose):
    gaps = []
    vk = assign_vks(table)
    rows, dead, chars = [], {}, set()
    expect = []      # (scancode, level, what the loaded layout must type: char:XXXX, dead:XXXX, none or gap)
    altgr = False
    for sc in SCANCODES:
        lv = table.get(sc, [None] * 4)
        for i, c in enumerate(lv):
            if not c:
                expect.append((sc, i, "none"))
            elif c.startswith("DEAD:"):
                expect.append((sc, i, "dead:%04x" % ord(ACCENT[c[5:]][0]) if c[5:] in ACCENT else "gap"))
            else:
                expect.append((sc, i, "gap" if ord(c) > 0xFFFF else "char:%04x" % ord(c)))
        if not any(lv):
            continue
        cols, deadcols = [], []
        for i, c in enumerate(lv):
            if c and c.startswith("DEAD:"):
                acc = c[5:]
                if acc not in ACCENT:
                    gaps.append("%02x level %d: dead key %s" % (sc, i, acc)); cols.append("WCH_NONE"); deadcols.append(None)
                    continue
                dead[acc] = ACCENT[acc]
                cols.append("WCH_DEAD"); deadcols.append(wch(ACCENT[acc][0]))
            elif c and ord(c) > 0xFFFF:
                gaps.append("%02x level %d: U+%05X is outside the BMP" % (sc, i, ord(c))); cols.append("WCH_NONE"); deadcols.append(None)
            elif c:
                chars.add(c); cols.append(wch(c)); deadcols.append(None)
            else:
                cols.append("WCH_NONE"); deadcols.append(None)
        if cols[2] != "WCH_NONE" or cols[3] != "WCH_NONE":
            altgr = True
        attr = []
        if lv[0] and len(lv[0]) == 1 and lv[0].islower() and lv[1] == lv[0].upper():
            attr.append("CAPLOK")
        if lv[2] and len(lv[2]) == 1 and lv[2].islower() and lv[3] == lv[2].upper():
            attr.append("CAPLOKALTGR")
        ctrl = "0x%04x" % CTRL_CHAR[lv[0]] if lv[0] in CTRL_CHAR else "WCH_NONE"
        five = [cols[0], cols[1], ctrl, cols[2], cols[3]]
        rows.append("    {0x%02x, %s, %s}," % (vk[sc], "|".join(attr) or "0", ", ".join(five)))
        if any(deadcols):
            d = [deadcols[0], deadcols[1], None, deadcols[2], deadcols[3]]
            rows.append("    {0xff, 0, %s}," % ", ".join(x or "WCH_NONE" for x in d))
    for v, a in (("VK_TAB", "'\\t', '\\t', WCH_NONE"), ("VK_ADD", "'+', '+', WCH_NONE"),
                 ("VK_DIVIDE", "'/', '/', WCH_NONE"), ("VK_MULTIPLY", "'*', '*', WCH_NONE"),
                 ("VK_SUBTRACT", "'-', '-', WCH_NONE"), ("VK_BACK", "'\\b', '\\b', 0x007f"),
                 ("VK_CANCEL", "0x0003, 0x0003, 0x0003"), ("VK_ESCAPE", "0x001b, 0x001b, 0x001b"),
                 ("VK_RETURN", "'\\r', '\\r', '\\n'"), ("VK_SPACE", "' ', ' ', ' '")):
        rows.append("    {%s, 0, %s, WCH_NONE, WCH_NONE}," % (v, a))
    chars.add(" ")
    dk = compositions(chars, dead, compose)
    t = {sc: vk[sc] for sc in vk if any(table.get(sc, [None] * 4))}
    # A writing key that types nothing keeps kbd.h's VK - unless another key took that VK by its character: then it
    # would type that key's characters (verify-kbdlayouts caught it: fr(ergol_iso) 0x30 typed 'b'). It gets 0xFF, no
    # key, as Microsoft's own layouts give an unused scancode.
    for sc in SCANCODES:
        if sc not in t and US_VK[sc] in t.values():
            t[sc] = 0xFF
    src = ["// GENERATED by tools/kbdmap/gen-kbdlayout-dll.py - do not edit; re-run it.",
           "// %s: %s" % (name, desc),
           "#include <windows.h>", "#include \"kbd.h\"",
           "#pragma data_seg(\".data\")", "#define ALLOC_SECTION_LDATA", ""]
    for sc in sorted(t):
        src += ["#undef T%02X" % sc, "#define T%02X 0x%02x" % (sc, t[sc])]
    src += ["", "static ALLOC_SECTION_LDATA USHORT ausVK[] = {",
            "    T00, T01, T02, T03, T04, T05, T06, T07, T08, T09, T0A, T0B, T0C, T0D, T0E, T0F,",
            "    T10, T11, T12, T13, T14, T15, T16, T17, T18, T19, T1A, T1B, T1C, T1D, T1E, T1F,",
            "    T20, T21, T22, T23, T24, T25, T26, T27, T28, T29, T2A, T2B, T2C, T2D, T2E, T2F,",
            "    T30, T31, T32, T33, T34, T35, T36 | KBDEXT, T37 | KBDMULTIVK,",
            "    T38, T39, T3A, T3B, T3C, T3D, T3E, T3F, T40, T41, T42, T43, T44,",
            "    T45 | KBDEXT | KBDMULTIVK, T46 | KBDMULTIVK,",
            "    T47 | KBDNUMPAD | KBDSPECIAL, T48 | KBDNUMPAD | KBDSPECIAL, T49 | KBDNUMPAD | KBDSPECIAL, T4A,",
            "    T4B | KBDNUMPAD | KBDSPECIAL, T4C | KBDNUMPAD | KBDSPECIAL, T4D | KBDNUMPAD | KBDSPECIAL, T4E,",
            "    T4F | KBDNUMPAD | KBDSPECIAL, T50 | KBDNUMPAD | KBDSPECIAL, T51 | KBDNUMPAD | KBDSPECIAL,",
            "    T52 | KBDNUMPAD | KBDSPECIAL, T53 | KBDNUMPAD | KBDSPECIAL,",
            "    T54, T55, T56, T57, T58, T59, T5A, T5B, T5C, T5D, T5E, T5F, T60, T61, T62, T63,",
            "    T64, T65, T66, T67, T68, T69, T6A, T6B, T6C, T6D, T6E, T6F, T70, T71, T72, T73,",
            "    T74, T75, T76, T77, T78, T79, T7A, T7B, T7C, T7D, T7E",
            "};", "",
            "static ALLOC_SECTION_LDATA VSC_VK aE0VscToVk[] = {"]
    for sc in (0x10, 0x19, 0x1D, 0x20, 0x21, 0x22, 0x24, 0x2E, 0x30, 0x32, 0x35, 0x37, 0x38, 0x47, 0x48, 0x49,
               0x4B, 0x4D, 0x4F, 0x50, 0x51, 0x52, 0x53, 0x5B, 0x5C, 0x5D, 0x5F, 0x65, 0x66, 0x67, 0x68, 0x69,
               0x6A, 0x6B, 0x6C, 0x6D, 0x1C, 0x46):
        src.append("    {0x%02X, X%02X | KBDEXT}," % (sc, sc))
    src += ["    {0, 0}", "};",
            "static ALLOC_SECTION_LDATA VSC_VK aE1VscToVk[] = { {0x1D, Y1D}, {0, 0} };", "",
            "static ALLOC_SECTION_LDATA VK_TO_BIT aVkToBits[] = {",
            "    {VK_SHIFT, KBDSHIFT}, {VK_CONTROL, KBDCTRL}, {VK_MENU, KBDALT}, {0, 0}", "};",
            "static ALLOC_SECTION_LDATA MODIFIERS CharModifiers = {",
            "    &aVkToBits[0], 7, {0, 1, 2, SHFT_INVALID, SHFT_INVALID, SHFT_INVALID, 3, 4}", "};", "",
            "static ALLOC_SECTION_LDATA VK_TO_WCHARS5 aVkToWch5[] = {"] + rows + [
            "    {0, 0, 0, 0, 0, 0, 0}", "};",
            "static ALLOC_SECTION_LDATA VK_TO_WCHARS1 aVkToWch1[] = {"]
    for d in range(10):
        src.append("    {VK_NUMPAD%d, 0, '%d'}," % (d, d))
    src += ["    {VK_DECIMAL, 0, '.'},", "    {0, 0, 0}", "};",
            "// the numpad table comes last, so that VkKeyScan finds a digit in the main section first",
            "static ALLOC_SECTION_LDATA VK_TO_WCHAR_TABLE aVkToWcharTable[] = {",
            "    {(PVK_TO_WCHARS1)aVkToWch5, 5, sizeof(aVkToWch5[0])},",
            "    {(PVK_TO_WCHARS1)aVkToWch1, 1, sizeof(aVkToWch1[0])},",
            "    {NULL, 0, 0}", "};", ""]
    src.append("static ALLOC_SECTION_LDATA DEADKEY aDeadKey[] = {")
    for b, s, n in dk:
        src.append("    DEADTRANS(%s, %s, %s, 0x0000)," % (wch(b), wch(s), wch(n)))
    src += ["    {0, 0, 0}", "};",
            "static ALLOC_SECTION_LDATA DEADKEY_LPWSTR aKeyNamesDead[] = {"]
    for acc, (s, _) in sorted(dead.items()):
        src.append("    L\"\\x%04x\" L\"%s\"," % (ord(s), acc.upper()))
    src += ["    NULL", "};", ""]
    names = {0x01: "Esc", 0x0E: "Backspace", 0x0F: "Tab", 0x1C: "Enter", 0x1D: "Ctrl", 0x2A: "Shift",
             0x36: "Right Shift", 0x37: "Num *", 0x38: "Alt", 0x39: "Space", 0x3A: "Caps Lock",
             **{0x3B + i: "F%d" % (i + 1) for i in range(10)}, 0x45: "Pause", 0x46: "Scroll Lock",
             0x47: "Num 7", 0x48: "Num 8", 0x49: "Num 9", 0x4A: "Num -", 0x4B: "Num 4", 0x4C: "Num 5",
             0x4D: "Num 6", 0x4E: "Num +", 0x4F: "Num 1", 0x50: "Num 2", 0x51: "Num 3", 0x52: "Num 0",
             0x53: "Num Del", 0x54: "Sys Req", 0x57: "F11", 0x58: "F12"}
    ext = {0x1C: "Num Enter", 0x1D: "Right Ctrl", 0x35: "Num /", 0x37: "Prnt Scrn", 0x38: "Right Alt",
           0x45: "Num Lock", 0x46: "Break", 0x47: "Home", 0x48: "Up", 0x49: "Page Up", 0x4B: "Left",
           0x4D: "Right", 0x4F: "End", 0x50: "Down", 0x51: "Page Down", 0x52: "Insert", 0x53: "Delete",
           0x5B: "Left Windows", 0x5C: "Right Windows", 0x5D: "Application"}
    for var, tab in (("aKeyNames", names), ("aKeyNamesExt", ext)):
        src.append("static ALLOC_SECTION_LDATA VSC_LPWSTR %s[] = {" % var)
        src += ["    {0x%02x, L\"%s\"}," % (k, v) for k, v in sorted(tab.items())]
        src += ["    {0, NULL}", "};"]
    src += ["", "static ALLOC_SECTION_LDATA KBDTABLES KbdTables = {",
            "    &CharModifiers, aVkToWcharTable, aDeadKey, aKeyNames, aKeyNamesExt, aKeyNamesDead,",
            "    ausVK, sizeof(ausVK) / sizeof(ausVK[0]), aE0VscToVk, aE1VscToVk,",
            "    MAKELONG(%s, KBD_VERSION), 0, 0, NULL" % ("KLLF_ALTGR" if altgr else "0"), "};", "",
            "PKBDTABLES KbdLayerDescriptor(VOID)", "{", "    return &KbdTables;", "}", ""]
    return "\n".join(src), gaps, expect


def lang_id(langs, layout):
    # A LANGID with a sublanguage (a neutral one such as 0x0023 is no input language): the language in the layout's own
    # country (be_BY for "by"), else in the language's namesake country, else its lowest such id.
    wl = kbdmap.locale.windows_locale
    for l in langs:
        a2 = kbdmap.LANG2.get(l, l)
        cands = sorted(k for k, v in wl.items() if v.split("_")[0].lower() == a2 and k & 0xFC00 and k <= 0xFFFF)
        for want in ("%s_%s" % (a2, layout), "%s_%s" % (a2, a2)):
            hit = [k for k in cands if wl[k].lower() == want]
            if hit:
                return hit[0]
        if cands:
            return cands[0]
    return None


def main():
    if sys.argv[1:2] == ["emit"]:
        tables_path, out = sys.argv[2:4]
        data = json.load(open(tables_path, encoding="utf-8"))
        global SCANCODES
        SCANCODES = data["scancodes"]
        os.makedirs(out, exist_ok=True)
        rows, gapcount, expects = [], 0, []
        for e in data["layouts"]:
            ln, vn, desc, n, klid = e["layout"], e["variant"], e["text"], e["index"], e["klid"]
            table = {int(sc, 16): lv for sc, lv in e["keys"].items()}
            name = "kbdq%03x" % n
            c, gaps, expect = dll_source(name, "%s(%s) %s" % (ln, vn, desc), table, data["compose"])
            gapcount += len(gaps)
            open(os.path.join(out, name + ".c"), "w", encoding="utf-8").write(c)
            # No .rc here: CI links every DLL with the one QWT-NG version resource
            # (packaging/version-stamp/qwtng_version.rc), which the release verifier classifies OURS by.
            open(os.path.join(out, name + ".def"), "w").write("LIBRARY %s\n\nEXPORTS\n    KbdLayerDescriptor @1\n" % name.upper())
            rows.append((ln, vn, klid, "%04x" % (0x0F00 + n), name + ".dll", desc, gaps))
            expects.extend((klid, sc, lv, want) for sc, lv, want in expect)
        with open(os.path.join(out, "layouts.tsv"), "w", encoding="utf-8") as f:
            f.write("# layout\tvariant\tklid\tlayout_id\tfile\ttext\n")
            for ln, vn, klid, lid, fn, desc, _ in rows:
                f.write("%s\t%s\t%s\t%s\t%s\t%s\n" % (ln, vn, klid, lid, fn, desc))
        # verify-kbdlayouts.ps1 loads each built DLL and checks ToUnicodeEx against this: level 0 none, 1 Shift,
        # 2 AltGr (Ctrl+Alt), 3 Shift+AltGr.
        with open(os.path.join(out, "expect.tsv"), "w", encoding="utf-8") as f:
            f.write("# klid\tscancode\tlevel\twant\n")
            for klid, sc, lv, want in expects:
                f.write("%s\t%02x\t%d\t%s\n" % (klid, sc, lv, want))
        with open(os.path.join(out, "gaps.txt"), "w", encoding="utf-8") as f:
            for ln, vn, klid, lid, fn, desc, gaps in rows:
                for g in gaps:
                    f.write("%s(%s) %s\n" % (ln, vn, g))
        print("gen-kbdlayout-dll emit: %d layouts, %d keys not generated (gaps.txt)" % (len(rows), gapcount))
        return
    if sys.argv[1:2] != ["tables"]:
        sys.exit("usage: gen-kbdlayout-dll.py tables <map header> <ids tsv> <tables json> | emit <tables json> <out dir>")
    header, ids_path, tables_path = sys.argv[2:5]
    global kbdmap                     # gen-kbdlayout-map.py: libxkbcommon at import, so only this mode loads it
    spec = importlib.util.spec_from_file_location("kbdmap", os.path.join(HERE, "gen-kbdlayout-map.py"))
    kbdmap = importlib.util.module_from_spec(spec); spec.loader.exec_module(kbdmap)
    # The variants with no Windows equivalent: listed at the header's foot until a map run with tables.json has made
    # them class G entries - read both, so a re-run regenerates the same set.
    htext = open(header, encoding="utf-8").read()
    far = (re.findall(r"^//   ([^(]+)\(([^)]*)\) (.*)$", htext, re.M)
           + re.findall(r'^    \{ "([^"]*)", "([^"]*)", L"[^"]*", \'G\', "" \}, // (.*) -> $', htext, re.M))
    ids = {}
    if os.path.exists(ids_path):
        for line in open(ids_path, encoding="utf-8"):
            if line.strip() and not line.startswith("#"):
                l, v, n = line.rstrip("\n").split("\t")
                ids[(l, v)] = int(n)
    nxt = max(ids.values(), default=0) + 1
    langs = {}
    root = kbdmap.ET.parse(kbdmap.XML).getroot()
    for lay in root.iter("layout"):
        ci = lay.find("configItem"); ln = ci.findtext("name")
        base = [x.text for x in ci.iter("iso639Id")]
        langs[(ln, "")] = base
        vl = lay.find("variantList")
        for v in (vl.iter("variant") if vl is not None else ()):
            vci = v.find("configItem")
            langs[(ln, vci.findtext("name"))] = [x.text for x in vci.iter("iso639Id")] or base
    layouts, nolang = [], []
    for ln, vn, desc in far:
        if (ln, vn) not in ids:
            ids[(ln, vn)] = nxt
            with open(ids_path, "a", encoding="utf-8") as f:
                f.write("%s\t%s\t%d\n" % (ln, vn, nxt))
            nxt += 1
        n = ids[(ln, vn)]
        table = kbdmap.xkb_table(ln, vn)
        if table is None:
            sys.exit("gen-kbdlayout-dll: libxkbcommon did not compile %s(%s)" % (ln, vn))
        lid = lang_id(langs.get((ln, vn), []), ln)
        if lid is None:
            nolang.append("%s(%s)" % (ln, vn)); lid = 0x0409
        layouts.append({"layout": ln, "variant": vn, "text": desc, "index": n, "klid": "A%03X%04X" % (n, lid),
                        "keys": {"%02x" % sc: lv for sc, lv in sorted(table.items())}})
    compose = compose_table(COMPOSE_LOCALE)
    with open(tables_path, "w", encoding="utf-8") as f:
        json.dump({"source": "gen-kbdlayout-dll.py tables, from %s (xkeyboard-config %s) through libxkbcommon"
                             % (kbdmap.XML, root.get("version", "")),
                   "scancodes": kbdmap.SCANCODES, "layouts": layouts,
                   "compose_source": "libxkbcommon %s Compose table" % COMPOSE_LOCALE, "compose": compose},
                  f, ensure_ascii=False, indent=0)
        f.write("\n")
    print("gen-kbdlayout-dll tables: %d layouts, %d with no Windows language (0409): %s"
          % (len(layouts), len(nolang), " ".join(nolang)))


if __name__ == "__main__":
    main()
