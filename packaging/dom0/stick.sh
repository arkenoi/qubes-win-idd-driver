#!/bin/bash
# stick.sh - the answer stick of `qwt-ng create`, built and read OUTSIDE dom0.
#
# dom0 builds nothing and parses nothing (owner 2026-12-12: «do we build anything directly on dom0? we should
# not.»). qwt-ng runs this inside a fresh disposable qube with no network, as root, and removes the disposable
# afterwards; run from a qube that drives the Admin API (to test it), it runs right there, as that user.
#
#   stick.sh build <dir>   <dir> holds qwt.iso, autounattend.xml.in, diskprep.cmd and values (one per line: UI
#                          language, input locale, image name, user, password, computer name, generic install key,
#                          install.cmd switches). Writes the stick IMAGE to stdout and nothing else.
#   stick.sh read          a stick image on stdin, as the Windows guest left it. Prints only `MARK <digits>` (the
#                          installer's exit code that payload\setup.cmd wrote) and `LOG <line>` (its ERROR/FATAL/
#                          RESULT lines, last 8). Whatever the guest wrote is read HERE; dom0 gets these lines,
#                          and filters them again.
#
# Needs: bash, tar, python3, mkfs.vfat (dosfstools), losetup + mount (util-linux) - root - or udisksctl as a user.
set -uo pipefail
die() { printf 'stick.sh: %s\n' "$*" >&2; exit 1; }
for t in python3 mkfs.vfat; do command -v "$t" >/dev/null || { printf 'MISSING %s\n' "$t" >&2; exit 3; }; done
ROOT=0; [ "$(id -u)" = 0 ] && ROOT=1
[ "$ROOT" = 1 ] || command -v udisksctl >/dev/null || { printf 'MISSING udisksctl (or run as root)\n' >&2; exit 3; }

# THE STICK IS A PARTITIONED DISK: an MBR and one FAT32 partition at STICK_OFF. After QWT stage 1 qwt-ng takes the
# emulated USB view away and the guest reaches the same image only as a Xen PV disk, which Windows presents as FIXED;
# Windows gives a partitionless FAT ("superfloppy") on a fixed disk no volume at all, so stage 2 could not report
# (MEASURED 2026-12-16, Windows 10 19045: the bare image got no volume, the partitioned one got a letter; GitHub
# issue 12; findings/misc.md, the DIAG volume). WinPE and Setup see it as a partitioned USB disk, which they read.
# The reader mounts at the same fixed offset and never parses a table the guest could have rewritten.
STICK_OFF=1048576
loop_mount() {   # loop_mount <image> ro|rw [offset] -> prints "<loopdev> <mountpoint>"
    local img=$1 mode=$2 off=${3:-} dev mp
    if [ "$ROOT" = 1 ]; then
        dev=$(losetup $([ "$mode" = ro ] && echo -r) ${off:+-o "$off"} -f --show -- "$img") || return 1
        mp=$(mktemp -d) || return 1
        mount -o "$mode" "$dev" "$mp" || { losetup -d "$dev"; return 1; }
    else
        dev=$(udisksctl loop-setup $([ "$mode" = ro ] && echo -r) ${off:+--offset "$off" --no-partition-scan} --no-user-interaction -f "$img" 2>/dev/null | grep -o '/dev/loop[0-9]*' | head -1)
        [ -n "$dev" ] || return 1
        sleep 1   # a desktop session may auto-mount a new loop device
        mp=$(findmnt -n -o TARGET "$dev" 2>/dev/null | head -1)
        [ -n "$mp" ] || mp=$(udisksctl mount --no-user-interaction -b "$dev" 2>/dev/null | sed -n 's/^Mounted .* at \(.*\)$/\1/p')
        [ -n "$mp" ] || { udisksctl loop-delete -b "$dev" >/dev/null 2>&1; return 1; }
    fi
    printf '%s %s\n' "$dev" "$mp"
}
loop_umount() {   # loop_umount <loopdev> <mountpoint>
    if [ "$ROOT" = 1 ]; then umount "$2" && rmdir "$2"; losetup -d "$1"
    else udisksctl unmount --no-user-interaction -b "$1" >/dev/null 2>&1; udisksctl loop-delete --no-user-interaction -b "$1" >/dev/null 2>&1; fi
}

case "${1:-}" in
build)
    in=${2:?build <dir>}
    for f in qwt.iso autounattend.xml.in diskprep.cmd values; do [ -f "$in/$f" ] || die "no $f in $in"; done
    work=$(mktemp -d "${TMPDIR:-/var/tmp}/qwtng-stick.XXXXXX") || die mktemp
    trap 'rm -rf "$work"' EXIT
    mkdir -p "$work/tree/payload/qwt"
    read -r dev mp < <(loop_mount "$in/qwt.iso" ro) || die "could not mount the QWT ISO"
    cp -r "$mp"/. "$work/tree/payload/qwt/"; rc=$?
    loop_umount "$dev" "$mp"
    [ "$rc" = 0 ] || die "could not copy the QWT ISO"
    chmod -R u+w "$work/tree"
    [ -f "$work/tree/payload/qwt/install.cmd" ] || die "the ISO is not a QWT-NG installer ISO (no install.cmd)"
    cp "$in/diskprep.cmd" "$work/tree/diskprep.cmd" || die diskprep.cmd
    # The answer file: every @NAME@ filled, none left, and it parses - a bad answer file does not fail here, it
    # drops Setup to its interactive pages (and a language that differs from the media's is ignored SILENTLY).
    # payload\setup.cmd: install.cmd /auto powers the qube off at each stage transition and qwt-ng starts it again.
    # A failure is written onto the stick (the exit code and both logs) and the qube powered off, so it is read
    # host-side, without qrexec - which does not exist until QWT is installed.
    python3 -I - "$in" "$work/tree" <<'PY' || die "answer file"
# intent: fill the answer file template and setup.cmd from the values file with XML escaping and check it parses
import re, sys, xml.dom.minidom
from xml.sax.saxutils import escape
src, dst = sys.argv[1], sys.argv[2]
vals = open(src + "/values", encoding="utf-8").read().split("\n")
if len(vals) < 8:
    sys.exit("values: 8 lines expected")
uilang, kbd, image, user, pw, cname, key, sw = vals[:8]
t = open(src + "/autounattend.xml.in", encoding="utf-8").read()
v = {"UILANG": uilang, "INPUTLOCALE": kbd, "IMAGE_NAME": image, "USER": user, "PASSWORD": pw, "COMPUTERNAME": cname}
for k, x in v.items():
    t = t.replace("@%s@" % k, escape(x, {"\"": "&quot;"}))
pk = ("<ProductKey><Key>%s</Key><WillShowUI>OnError</WillShowUI></ProductKey>" % escape(key)) if key else ""
t = t.replace("@PRODUCTKEY@", pk)
left = re.findall(r"@[A-Z_]+@", t)
if left:
    sys.exit("unfilled placeholders: " + " ".join(sorted(set(left))))
xml.dom.minidom.parseString(t.encode("utf-8"))
open(dst + "/Autounattend.xml", "w", encoding="utf-8").write(t)
setup = ["@echo off",
         r"echo qwt-ng first sign-in > C:\qwt-ng-firstlogon.log",
         # Stage 2 owes this create a report on the stick; Install-QwtImproved.ps1 Send-ResultToAnswerStick deletes the
         # marker once it has reported, so a later `qwt-ng upgrade` (also /auto, no stick) says nothing.
         r"echo qwt-ng create > C:\qwt-ng-create-pending.txt",
         # sc/core: strip.ps1 ran in SetupComplete, before this sign-in. Copied FIRST, so a later QWT stage that
         # never returns cannot take its result with it. On a regular image both copies find nothing.
         r'copy /y C:\Windows\tiny11sc\strip.log "%~d0\strip.log" >nul 2>&1',
         r'reg query HKLM\SOFTWARE\tiny11sc /v StripResult > "%~d0\strip-result.txt" 2>nul',
         r'call "%%~dp0qwt\install.cmd" %s >> C:\qwt-ng-firstlogon.log 2>&1' % sw,
         "set RC=%ERRORLEVEL%",
         r"echo install.cmd rc=%RC% >> C:\qwt-ng-firstlogon.log",
         r'copy /y C:\qwt-improved-install.log "%~d0\qwt-install.log" >nul 2>&1',
         r'copy /y C:\qwt-ng-firstlogon.log "%~d0\qwt-firstlogon.log" >nul 2>&1',
         r'>"%~d0\qwt-result.txt" echo %RC%',
         r'if not "%RC%"=="0" if not "%RC%"=="10" shutdown /s /t 10']
open(dst + "/payload/setup.cmd", "w", encoding="ascii", newline="").write("\r\n".join(setup) + "\r\n")
PY
    kb=$(du -sk "$work/tree" | cut -f1)
    truncate -s $(( (kb + 65536) * 1024 + STICK_OFF )) "$work/stick.img" || die "no room for the stick"
    # FAT32 from STICK_OFF to the end, then the MBR naming exactly that: one primary partition, type 0x0C (FAT32 LBA),
    # matching the filesystem, and a disk signature, which Windows keys an MBR disk on.
    mkfs.vfat -F 32 --offset $(( STICK_OFF / 512 )) -n QWTSETUP "$work/stick.img" >/dev/null || die mkfs.vfat
    python3 - "$work/stick.img" "$STICK_OFF" <<'PY' || die "could not write the stick's partition table"
import os, struct, sys
img, off = sys.argv[1], int(sys.argv[2])
size = os.path.getsize(img)
entry = struct.pack('<B3sB3sII', 0, b'\xfe\xff\xff', 0x0C, b'\xfe\xff\xff', off // 512, (size - off) // 512)
with open(img, 'r+b') as f:
    f.seek(0x1B8)
    f.write(os.urandom(4) + b'\0\0' + entry + b'\0' * 48 + b'\x55\xaa')
PY
    read -r dev mp < <(loop_mount "$work/stick.img" rw "$STICK_OFF") || die "could not mount the new stick"
    cp -r "$work/tree"/. "$mp"/; rc=$?
    sync; loop_umount "$dev" "$mp"
    [ "$rc" = 0 ] || die "could not fill the stick"
    cat "$work/stick.img"
    ;;
read)
    work=$(mktemp -d "${TMPDIR:-/var/tmp}/qwtng-read.XXXXXX") || die mktemp
    trap 'rm -rf "$work"' EXIT
    head -c 4294967296 > "$work/stick.img"
    read -r dev mp < <(loop_mount "$work/stick.img" ro "$STICK_OFF") || die "could not mount the stick"
    # Every file is copied off the stick before it is parsed. qwt-ng also reads the stick while Windows Setup runs and
    # writes it, and WinPE's own reboots do not unmount it: a copy can be torn - a directory entry already longer than
    # its cluster chain - and the read then hits EIO. It used to leak a bare "tr: read error: Input/output error" to
    # the user and go on, so a half-read setuperr.log counted as "Setup did not fail" (win11-a1k1, 2026-12-17;
    # reproduced on a stick whose setuperr.log entry claims 1 MiB over a 4 KiB chain). Now a torn RESULT file
    # (qwt-result, strip-result, qwt-install.log) fails the read, naming it - qwt-ng says the stick could not be read;
    # a torn Setup log only prints `TORN <path>` and is skipped, so it neither kills a create at a power-off nor
    # counts as "Setup did not fail": the next read tries it again.
    take_file() {   # take_file <path on the stick> -> its bytes, CRs dropped, in $work/f.txt; non-zero on a read error
        tr -d '\r' < "$mp/$1" > "$work/f.txt" 2>/dev/null
    }
    if [ -f "$mp/qwt-result.txt" ]; then
        take_file qwt-result.txt || { loop_umount "$dev" "$mp"; die "could not read qwt-result.txt on the stick (I/O error)"; }
        printf 'MARK %s\n' "$(head -c 64 "$work/f.txt" | tr -cd '0-9' | head -c 6)"
    fi
    # Stage 2 finished ok and powered off (Install-QwtImproved.ps1 Send-ResultToAnswerStick): create's done exit.
    [ -f "$mp/qwt-done.txt" ] && echo 'DONE ok'
    # reg.exe's line is "    StripResult    REG_SZ    <value>": the value is the last field.
    if [ -f "$mp/strip-result.txt" ]; then
        take_file strip-result.txt || { loop_umount "$dev" "$mp"; die "could not read strip-result.txt on the stick (I/O error)"; }
        awk '$1=="StripResult"{print "STRIP " $NF}' "$work/f.txt" | tr -cd '[:print:]\n' | cut -c1-80
    fi
    if [ -f "$mp/qwt-install.log" ]; then
        take_file qwt-install.log || { loop_umount "$dev" "$mp"; die "could not read qwt-install.log on the stick (I/O error)"; }
        grep -aE '\[(ERROR|FATAL)\]|=== RESULT ===' "$work/f.txt" | tail -8 | tr -cd '[:print:]\n' | cut -c1-300 | sed 's/^/LOG /'
    fi
    # Did diskprep.cmd partition the disk? One word, written when it has finished. "ok" says nothing here.
    if [ -f "$mp/setuplogs/diskprep.result" ]; then
        if take_file setuplogs/diskprep.result; then
            case "$(head -c 32 "$work/f.txt" | tr -cd 'a-z')" in nodisk) echo 'PREP nodisk' ;; nopartition) echo 'PREP nopartition' ;; esac
        else echo 'TORN setuplogs/diskprep.result'; fi
    fi
    # Windows Setup's own logs, copied off WinPE's ramdisk by diskprep.cmd's watcher. Setup failed only if a
    # setuperr.log holds its fatal "CSetupHost::Execute(<n>): Result = 0x..." line - code text, not localised;
    # the rest of that file is routine noise on every offline install (OneSettings, hwreqchk). Then the SP
    # error lines say why (2026-12-12: "Cannot extract file \Windows\System32\Recovery\winre.wim ...").
    for e in "$mp"/setuplogs/*/setuperr.log; do
        [ -f "$e" ] || continue
        take_file "${e#"$mp"/}" || { printf 'TORN %s\n' "${e#"$mp"/}" | tr -cd '[:print:]\n' | cut -c1-120; continue; }
        tr -cd '[:print:]\n' < "$work/f.txt" > "$work/err.txt"
        grep -qE 'CSetupHost::Execute\([0-9]+\): Result = 0x[0-9A-Fa-f]+' "$work/err.txt" || continue
        grep -E ' Error +SP ' "$work/err.txt" | head -4 | cut -c1-300 | sed 's/^/SETUP /'
        grep -E 'CSetupHost::Execute\(' "$work/err.txt" | tail -1 | cut -c1-300 | sed 's/^/SETUP /'
    done
    loop_umount "$dev" "$mp"
    exit 0   # read: any other exit means the stick could not be read, never "no result yet"
    ;;
*) die "usage: stick.sh build <dir> | stick.sh read" ;;
esac
