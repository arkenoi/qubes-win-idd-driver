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
#   fetch.sh office-cid <args>    args: extended product ID, installation ID.  The confirmation ID on stdout
#       (MAK proxy activation through Microsoft's BatchActivation service, the mode's comment below).
#
# As root (in the temporary qube) a missing tool is installed with the template's package manager; as a user
# it is named (exit 3).
set -uo pipefail
say() { printf 'fetch: %s\n' "$*" >&2; }
die() { say "FAIL $*"; exit 1; }
mode=${1:-}; argf=${2:-}
[ -f "$argf" ] || die "usage: fetch.sh windows-mct|windows-web|office|office-cid <argsfile>"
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
    office-cid)  tools="python3"; dnfp="python3" aptp="python3" ;;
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
office-cid)
    # MAK PROXY ACTIVATION (owner 2026-12-14: «implement it now»): the Windows qube never touches a network. Its
    # installation ID and extended product ID go to Microsoft's BatchActivation service from HERE, and the
    # confirmation ID that comes back is deposited offline in the qube. The exchange is not documented by Microsoft;
    # it is the one VAMT makes, as implemented by ActivationWs (github.com/dadorner-msft/activationws, MIT,
    # src/web-app/ActivationWs/Services/ActivationService.cs, read 2026-12-14): the request XML encoded UTF-16LE,
    # sent base64 with an HMAC-SHA256 digest under that file's fixed key, RequestType 1, the CID in ResponseXml.
    pid=${A[0]:?extended product ID}; iid=${A[1]:?installation ID}
    [[ "$pid" =~ ^[A-Za-z0-9.-]{20,80}$ ]] || die "not an extended product ID"
    [[ "$iid" =~ ^[0-9]{45,72}$ ]] || die "not an installation ID"
    # Microsoft Root Certificate Authority 2011, the one root the service's chain ends at (Windows trusts it, Linux CA
    # stores do not). Fetched 2026-12-14 from the URL the served intermediate's AIA names
    # (www.microsoft.com/pki/certs/MicRooCerAut2011_2011_03_22.crt); serial 3F8BC8B5FC9FB29643B569D66C42E144 and expiry
    # 2036-03-22 match Microsoft Learn "Required trusted root certificates". Kept here, in the one file that uses it.
    cat > "$work/msroot.pem" <<'PEM'
-----BEGIN CERTIFICATE-----
MIIF7TCCA9WgAwIBAgIQP4vItfyfspZDtWnWbELhRDANBgkqhkiG9w0BAQsFADCB
iDELMAkGA1UEBhMCVVMxEzARBgNVBAgTCldhc2hpbmd0b24xEDAOBgNVBAcTB1Jl
ZG1vbmQxHjAcBgNVBAoTFU1pY3Jvc29mdCBDb3Jwb3JhdGlvbjEyMDAGA1UEAxMp
TWljcm9zb2Z0IFJvb3QgQ2VydGlmaWNhdGUgQXV0aG9yaXR5IDIwMTEwHhcNMTEw
MzIyMjIwNTI4WhcNMzYwMzIyMjIxMzA0WjCBiDELMAkGA1UEBhMCVVMxEzARBgNV
BAgTCldhc2hpbmd0b24xEDAOBgNVBAcTB1JlZG1vbmQxHjAcBgNVBAoTFU1pY3Jv
c29mdCBDb3Jwb3JhdGlvbjEyMDAGA1UEAxMpTWljcm9zb2Z0IFJvb3QgQ2VydGlm
aWNhdGUgQXV0aG9yaXR5IDIwMTEwggIiMA0GCSqGSIb3DQEBAQUAA4ICDwAwggIK
AoICAQCygEGqNThNE3IyaCJNuLLx/9VSvGzH9dJKjDbu0cJcfoyKrq8TKG/Ac+M6
ztAlqFo6be+ouFmrEyNozQwph9FvgFyPRH9dkAFSWKxRxV8qh9zc2AodwQO5e7BW
6KPeZGHCnvjzfLnsDbVU/ky2ZU+I8JxImQxCCwl8MVkXeQZ4KI2JOkwDJb5xalwL
54RgpJki49KvhKSn+9GY7Qyp3pSJ4Q6g3MDOmT3qCFK7VnnkH4S6Hri0xElcTzFL
h93dBWcmmYDgcRGjuKVB4qRTufcyKYMME782XgSzS0NHL2vikR7TmE/dQgfI6B0S
/Jmpaz6SfsjWaTr8ZL22CZ3K/QwLopt3YEsDlKQwaRLWQi3BQUzK3Kr9j1uDRprZ
/LHR47PJf0h6zSTwQY9cdNCssBAgBkm3xy0hyFfj0IbzA2j70M5xwYmZSmQBbP3s
MJHPQTySx+W6hh1hhMdfgzlirrSSL0fzC/hV66AfWdC7dJse0Hbm8ukG1xDo+mTe
acY1logC8Ea4PyeZb8txiSk190gWAjWP1Xl8TQLPX+uKg09FcYj5qQ1OcunCnAfP
SRtOBA5jUYxe2ADBVSy2xuDCZU7JNDn1nLPEfuhhbhNfFcRf2X7tHc7uROzLLoax
7Dj2cO2rXBPB2Q8Nx4CyVe0096yb5MPa50c8prWPMd/FS6/r8QIDAQABo1EwTzAL
BgNVHQ8EBAMCAYYwDwYDVR0TAQH/BAUwAwEB/zAdBgNVHQ4EFgQUci06AjGQQ7kU
BU7h6qfHMdEjiTQwEAYJKwYBBAGCNxUBBAMCAQAwDQYJKoZIhvcNAQELBQADggIB
AH9yzw+3xRXbm8BJyiZb/p4T5tPw0tuXX/JLP02zrhmu7deXoKzvqTqjwkGw5biR
nhOBJAPmCf0/V0A5ISRW0RAvS0CpNoZLtFNXmvvxfomPEf4YbFGq6O0JlbXlccmh
6Yd1phV/yX43VF50k8XDZ8wNT2uoFwxtCJJ+i92Bqi1wIcM9BhS7vyRep4TXPw8h
Ir1LAAbblxzYXtTFC1yHblCk6MM4pPvLLMWSZpuFXst6bJN8gClYW1e1QGm6CHmm
ZGIVnYeWRbVmIyADixxzoNOieTPgUFmG2y/lAiXqcyqfABTINseSO+lOAOzYVgm5
M0kS0lQLAausR7aRKX1MtHWAUgHoyoL2n8ysnI8X6i8msKtyrAv+nlEex0NVZ09R
s1fWtuzuUrc66U7h14GIvE+OdbtLqPA1qibUZ2dJsnBMO5PcHd94kIZysjik0dyS
TclY6ysSXNQ7roxrsIPlAT/4CTL2kzU0Iq/dNw13CYArzUgA8YyZGUcFAenRv9FO
0OYoQzeZpApKCNmacXPSqs0xE2N2oTdvkjgefRI8ZjLny23h/FKJ3crWZgWalmG+
oijHHKOnNlA8OqTfSm7mhzvO6/DggTedEzxSjr25HTTGHdUKaj2YKXCMiSrRq4IQ
SB/c9O+lxbtVGjhjhE63bK2VVOxlIhBJF7jAHscPrFRH
-----END CERTIFICATE-----
PEM
    python3 -I - "$pid" "$iid" "$work/msroot.pem" <<'PY' || die "Microsoft's activation service gave no confirmation ID - its answer is above"
# intent: send an installation ID and extended product ID to Microsoft's BatchActivation service and print the confirmation ID
import base64, hashlib, hmac, re, ssl, sys, urllib.request
import xml.etree.ElementTree as ET
pid, iid = sys.argv[1], sys.argv[2]
# The service's chain ends at Microsoft Root Certificate Authority 2011 (serial 3f8bc8b5fc9fb29643b569d66c42e144,
# Learn "Required trusted root certificates"), which Windows trusts and Linux CA stores do not: that root ONLY.
TLS = ssl.create_default_context(cafile=sys.argv[3])
URL = "https://activation.sls.microsoft.com/BatchActivation/BatchActivation.asmx"
ACTION = "http://www.microsoft.com/BatchActivationService/BatchActivate"
NS_SVC = "http://www.microsoft.com/BatchActivationService"
NS_REQ = "http://www.microsoft.com/DRM/SL/BatchActivationRequest/1.0"
NS_RSP = "http://www.microsoft.com/DRM/SL/BatchActivationResponse/1.0"
KEY = bytes([254, 49, 152, 117, 251, 72, 132, 134, 156, 243, 241, 206, 153, 168, 144, 100,
             171, 87, 31, 202, 71, 4, 80, 88, 48, 36, 226, 20, 98, 135, 121, 160]) + bytes(32)
req = ('<ActivationRequest xmlns="%s"><VersionNumber>2.0</VersionNumber><RequestType>1</RequestType>'
       '<Requests><Request><PID>%s</PID><IID>%s</IID></Request></Requests></ActivationRequest>' % (NS_REQ, pid, iid))
raw = req.encode("utf-16-le")
digest = base64.b64encode(hmac.new(KEY, raw, hashlib.sha256).digest()).decode()
body = ('<?xml version="1.0" encoding="utf-8"?><soap:Envelope xmlns:soap="http://schemas.xmlsoap.org/soap/envelope/" '
        'xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" xmlns:xsd="http://www.w3.org/2001/XMLSchema"><soap:Body>'
        '<BatchActivate xmlns="%s"><request><Digest>%s</Digest><RequestXml>%s</RequestXml></request></BatchActivate>'
        '</soap:Body></soap:Envelope>' % (NS_SVC, digest, base64.b64encode(raw).decode()))
r = urllib.request.Request(URL, data=body.encode("utf-8"), method="POST",
                           # the front end refuses Python's default User-Agent with 403 (measured 2026-12-14)
                           headers={"Content-Type": "text/xml; charset=utf-8", "SOAPAction": ACTION, "User-Agent": "qwt-ng"})
try:
    with urllib.request.urlopen(r, timeout=120, context=TLS) as f:
        resp = f.read(1 << 20)
except urllib.error.HTTPError as e:   # its body says why; untrusted, so printable ASCII only
    sys.exit("fetch: FAIL the activation service: HTTP %d %s" % (e.code, re.sub(r"[^ -~]", ".", e.read(600).decode("ascii", "replace"))))
except Exception as e:
    sys.exit("fetch: FAIL the activation service: %s" % e)
x = ET.fromstring(resp).find(".//{%s}ResponseXml" % NS_SVC)
if x is None or not (x.text or "").strip():
    sys.exit("fetch: FAIL the activation service's answer holds no ResponseXml")
inner = ET.fromstring(re.sub(r"^\s*<\?xml[^>]*\?>", "", x.text).encode("utf-8"))
err = inner.find(".//{%s}ErrorCode" % NS_RSP)
if err is not None:
    why = {"0x7F": "the MAK has used all its activations", "0x67": "the key is blocked", "0x68": "the key is invalid",
           "0x86": "the key is not a MAK", "0x90": "the installation ID was not accepted"}.get(err.text, "")
    sys.exit("fetch: FAIL Microsoft refused: ErrorCode %s %s" % (err.text, why))
typ, cid = inner.find(".//{%s}ResponseType" % NS_RSP), inner.find(".//{%s}CID" % NS_RSP)
cid = re.sub(r"[\s-]", "", cid.text or "") if cid is not None else ""   # as office-confirm takes a typed one
if typ is None or typ.text != "1" or not re.fullmatch(r"[0-9]{48}", cid):
    sys.exit("fetch: FAIL the activation service's answer holds no 48-digit confirmation ID")
print(cid)
PY
    ;;
esac
