#!/bin/bash
# fetch.sh - what `qwt-ng create` downloads, fetched in a TEMPORARY NETWORKED qube, never in dom0.
#
# Owner 2026-12-12: «qwt-ng script should handle it all in single command» - Windows, Office, nothing picked by
# hand - with the Windows source «all 3 options defaulting to 1»: (1) Microsoft's Media Creation Tool catalog,
# (2) Microsoft's download-page API, (3) an ISO the user already has (qwt-ng --iso; nothing to fetch).
# qwt-ng creates the qube, sends this script and an args file (one value per line) as a tar, takes the
# result from stdout into dom0's cache, and removes the qube. Logs go to stderr; stdout is ONLY the payload.
#
#   fetch.sh windows-mct <args>   args: language code (en-us), image name (Windows 11 Pro), flavor.  ISO on stdout.
#       The Media Creation Tool's own catalog (go.microsoft.com/fwlink/?LinkId=2156292 -> download.microsoft.com
#       products.cab) lists each consumer ESD with its SHA-1 and size. The ESD is checked against both, then
#       rebuilt into a BIOS-bootable install ISO holding that ONE edition: setup media (image 1), boot.wim
#       (images 2 + 3, 3 bootable), install.esd (the named edition), genisoimage -udf with boot/etfsboot.com -
#       the layout mgmt/build-media* already boots on this rig. The catalog's build trails the website's
#       (26100.4349 when this was written); the dom0-owned update path brings it current.
#   fetch.sh windows-web <args>   args: connector language name (English), image name, flavor.  ISO on stdout.
#       Microsoft's download page API, through get-win-iso.sh (shipped beside this): the current build.
#       Microsoft bans an address for ~24 h after a few link requests and refuses Tor.
#   The flavor (owner 2026-12-12: «we need 3 falvors: regular, sc, minimal core», default sc): regular is the media
#       as fetched; sc and core are made by tiny11sc/build-tiny11sc.sh (shipped beside this) with FLAVOR=sc|core -
#       sc is tiny11 "serviceable core" (stripped, still updated by dom0), core the minimal, NEVER-updatable one.
#   fetch.sh office <args>        args: channel (PerpetualVL2024), language (en-us), arch (x64), version or ''.
#       An empty version is the channel's latestVersion from Microsoft's Office releases API
#       (clients.config.office.net/releases/v1.0/OfficeReleases); then office-stage.sh.  Image on stdout.
#
# As root (in the temporary qube) a missing tool is installed with the template's package manager; as a user
# it is named (exit 3).
set -uo pipefail
say() { printf 'fetch: %s\n' "$*" >&2; }
die() { say "FAIL $*"; exit 1; }
mode=${1:-}; argf=${2:-}
[ -f "$argf" ] || die "usage: fetch.sh windows-mct|windows-web|office <argsfile>"
mapfile -t A < "$argf"
HERE=$(cd "$(dirname "$0")" && pwd)
flavor=regular
case "$mode" in windows-*) flavor=${A[2]:-regular} ;; esac
case "$flavor" in regular|sc|core) ;; *) die "flavor $flavor: regular, sc or core" ;; esac
case "$mode" in
    windows-mct) tools="curl cabextract python3 wimlib-imagex genisoimage sha1sum"
                 dnfp="curl cabextract python3 wimlib-utils genisoimage coreutils" aptp="curl cabextract python3 wimtools genisoimage coreutils" ;;
    windows-web) tools="curl python3"; dnfp="curl python3" aptp="curl python3" ;;
    office)      tools="curl python3 mformat mmd mcopy cabextract iconv"
                 dnfp="curl python3 mtools cabextract glibc-common" aptp="curl python3 mtools cabextract libc-bin" ;;
    *) die "unknown mode $mode" ;;
esac
# The tiny11sc builder's tools. Packages read from the distributions: Fedora 44 hivex (hivexget) + perl-hivex
# (hivexregedit), 7zip; Debian trixie libhivex-bin + libwin-hivex-perl, wimtools, xorriso, 7zip.
if [ "$flavor" != regular ]; then
    tools="$tools wimlib-imagex hivexregedit hivexget xorriso"
    dnfp="$dnfp wimlib-utils hivex perl-hivex xorriso" aptp="$aptp wimtools libhivex-bin libwin-hivex-perl xorriso"
    [ "$mode" = windows-web ] && { tools="$tools 7z"; dnfp="$dnfp 7zip"; aptp="$aptp 7zip"; }
    [ -f "$HERE/tiny11sc/build-tiny11sc.sh" ] || die "no tiny11sc builder beside fetch.sh"
fi
tiny11() {   # tiny11 <iso-or-setup-tree> - the flavor's ISO on stdout, the builder's log on stderr
    FLAVOR=$flavor EDITION=$image WORK="$work/b" bash "$HERE/tiny11sc/build-tiny11sc.sh" "$1" "$work/flavor.iso" >&2 \
        || die "the tiny11sc builder ($flavor) failed - its lines are above"
    rm -rf "$work/iso" "$work/src.iso"   # before the copy out: on a small disk the tree and the copy do not both fit
    cat "$work/flavor.iso"
}
miss=""; for t in $tools; do command -v "$t" >/dev/null || miss="$miss $t"; done
if [ -n "$miss" ]; then
    [ "$(id -u)" = 0 ] || { printf 'MISSING%s\n' "$miss" >&2; exit 3; }
    say "installing:$miss"
    if command -v dnf >/dev/null; then dnf -y -q install $dnfp >&2
    elif command -v apt-get >/dev/null; then apt-get -qq update >&2 && DEBIAN_FRONTEND=noninteractive apt-get -y -qq install $aptp >&2
    else printf 'MISSING%s (no dnf or apt-get)\n' "$miss" >&2; exit 3; fi
    for t in $tools; do command -v "$t" >/dev/null || { printf 'MISSING %s\n' "$t" >&2; exit 3; }; done
fi
work=$(mktemp -d "${TMPDIR:-/var/tmp}/qwtng-fetch.XXXXXX") || die mktemp
trap 'rm -rf "$work"' EXIT
C=(curl -fsSL --proto =https --proto-redir =https --retry 0)

case "$mode" in
windows-mct)
    lang=${A[0]:?language code}; image=${A[1]:?image name}
    "${C[@]}" -o "$work/products.cab" "https://go.microsoft.com/fwlink/?LinkId=2156292" || die "the Media Creation Tool catalog"
    cabextract -q -d "$work" "$work/products.cab" >&2 && [ -f "$work/products.xml" ] || die "products.cab holds no products.xml"
    sel=$(python3 -I - "$work/products.xml" "$lang" <<'PY'
# intent: pick the consumer x64 ESD for a language from the Media Creation Tool products.xml and print url sha1 size name
import sys, xml.etree.ElementTree as E
root = E.parse(sys.argv[1]).getroot()
hits = {}
for f in root.iter("File"):
    g = lambda t: (f.findtext(t) or "").strip()
    if g("LanguageCode").lower() == sys.argv[2].lower() and g("Architecture") == "x64" and "CLIENTCONSUMER_RET" in g("FileName"):
        hits[g("FileName")] = (g("FilePath"), g("Sha1").lower(), g("Size"))
if len(hits) != 1:
    sys.exit("expected one consumer x64 ESD for %s, found %d" % (sys.argv[2], len(hits)))
name, (url, sha1, size) = hits.popitem()
print(url, sha1, size, name)
PY
) || die "no consumer ESD for language $lang in the catalog"
    read -r url sha1 size name <<<"$sel"
    [[ "$url" =~ ^https?://[a-z0-9.-]+\.microsoft\.com/ && "$sha1" =~ ^[0-9a-f]{40}$ && "$size" =~ ^[0-9]+$ ]] || die "unexpected catalog entry"
    say "ESD $name ($((size / 1048576)) MiB) from the Media Creation Tool catalog"
    # Plain http, as the catalog names it: that CDN host presents no certificate for its own name (curl: "no
    # alternative certificate subject name matches"). What makes the file trustworthy is the SHA-1 and size from
    # the catalog, itself fetched over https from download.microsoft.com - the Media Creation Tool's own model.
    curl -fsSL --proto =http,https --retry 0 -o "$work/w.esd" "$url" || die "ESD download"
    [ "$(stat -c %s "$work/w.esd")" = "$size" ] || die "ESD size differs from the catalog"
    [ "$(sha1sum "$work/w.esd" | cut -d' ' -f1)" = "$sha1" ] || die "ESD SHA-1 differs from the catalog"
    say "ESD matches the catalog's SHA-1 and size"
    idx=$(wimlib-imagex info "$work/w.esd" | python3 -I -c '
# intent: print the index of the image whose Name equals the given image name in wimlib-imagex info output
import sys
idx = None; want = sys.argv[1]; hit = []
for line in sys.stdin:
    k, _, v = line.partition(":")
    if k.strip() == "Index": idx = v.strip()
    elif k.strip() == "Name" and v.strip() == want: hit.append(idx)
sys.exit("no image named %r" % want) if len(hit) != 1 else print(hit[0])' "$image") || die "the ESD holds no image named '$image'"
    mkdir -p "$work/iso"
    wimlib-imagex apply "$work/w.esd" 1 "$work/iso" >&2 || die "setup media (image 1)"
    wimlib-imagex export "$work/w.esd" 2 "$work/iso/sources/boot.wim" --compress=LZX >&2 || die "boot.wim (image 2)"
    wimlib-imagex export "$work/w.esd" 3 "$work/iso/sources/boot.wim" --boot >&2 || die "boot.wim (image 3)"
    if [ "$flavor" != regular ]; then
        # The builder takes the tree with the whole ESD in it and picks the edition by name; it consumes both.
        mv "$work/w.esd" "$work/iso/sources/install.esd" || die "staging the ESD"
        tiny11 "$work/iso"; exit 0
    fi
    wimlib-imagex export "$work/w.esd" "$idx" "$work/iso/sources/install.esd" --solid >&2 || die "install.esd ($image)"
    rm -f "$work/w.esd"
    [ -f "$work/iso/boot/etfsboot.com" ] || die "no boot/etfsboot.com in the setup media"
    say "writing the ISO"
    genisoimage -udf -allow-limited-size -quiet -b boot/etfsboot.com -no-emul-boot -boot-load-size 8 \
        -V "CCCOMA_X64FRE_$(printf '%s' "$lang" | tr a-z A-Z)" "$work/iso" || die genisoimage
    ;;
windows-web)
    lname=${A[0]:?language name}; image=${A[1]:?image name}
    line=$(bash "$HERE/get-win-iso.sh" "$lname" 11 | grep -i 'x64' | head -1) || die "get-win-iso.sh gave no x64 link"
    uri=${line#*$'\t'}
    [[ "$uri" =~ ^https://[a-z0-9.-]+\.microsoft\.com/ ]] || die "unexpected download link"
    say "ISO ${line%%$'\t'*} from Microsoft's download page API"
    if [ "$flavor" = regular ]; then "${C[@]}" "$uri" || die "ISO download"; exit 0; fi
    "${C[@]}" -o "$work/src.iso" "$uri" || die "ISO download"
    tiny11 "$work/src.iso"
    ;;
office)
    chan=${A[0]:?channel}; lid=${A[1]:-en-us}; arch=${A[2]:-x64}; ver=${A[3]:-}
    if [ -z "$ver" ]; then
        ver=$("${C[@]}" "https://clients.config.office.net/releases/v1.0/OfficeReleases" | python3 -I -c '
# intent: print the latestVersion of one Office update channel from the Office releases API JSON
import json, re, sys
v = [c.get("latestVersion", "") for c in json.load(sys.stdin) if c.get("channelId") == sys.argv[1]]
sys.exit("no channel " + sys.argv[1]) if len(v) != 1 or not re.fullmatch(r"16\.0\.\d+\.\d+", v[0]) else print(v[0])' "$chan") \
            || die "the Office releases API names no latest version for $chan"
        say "Office $chan latest version $ver (Office releases API)"
    fi
    bash "$HERE/office-stage.sh" "$work/office.img" "$chan" "$ver" "$lid" "$arch" >&2 || die "office-stage.sh"
    cat "$work/office.img"
    ;;
esac
