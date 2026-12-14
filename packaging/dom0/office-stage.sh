#!/bin/bash
# office-stage.sh - build an Office Click-to-Run local source on a NEW FAT image, from Linux, without
# the Office Deployment Tool's /download and without any Windows machine.
# RUN IT IN A LINUX QUBE WITH A NETWORK, never in dom0 (dom0 has none, and must not fetch). Shipped by
# qubes-windows-tools-ng under /usr/share/qubes-windows-tools-ng/; copy it to that qube first:
#   qvm-copy-to-vm <qube> /usr/share/qubes-windows-tools-ng/office-stage.sh
# Then dom0's `qwt-ng office-install <windows-qube> <qube>:<image>` installs from the image, offline.
#
# Method: Microsoft Learn, "Integrating manageability applications with the Click-to-Run installer",
# section "Automating content staging": call the file-list API, copy each CDN file into the folder its
# relativePath names; .dat files are checked against the SHA-256 published inside the named cab
# (UTF-16LE text, first line). The ODT setup.exe (officecdn .../pr/wsus/setup.exe) goes to the image
# root; the guest checks its Authenticode signature before running it.
#
#   office-stage.sh <new-image> <channel> <version> [lid] [arch]
#     e.g. office-stage.sh /home/user/m365/ltsc2024.img PerpetualVL2024 16.0.17932.21216 en-us x64
#   The version is PINNED: the API's default answer was seen to trail the published build.
#   Refuses an existing image. Files stream straight into the image (mtools), so the image's
#   filesystem needs the payload size once, not twice.
set -euo pipefail
img=${1:?image}; chan=${2:?channel}; ver=${3:?version}; lid=${4:-en-us}; arch=${5:-x64}
say(){ echo "stage: $*" >&2; }
die(){ say "FAIL $*"; exit 1; }
[ -e "$img" ] && die "image exists, refusing to overwrite: $img"
for t in curl mformat mmd mcopy cabextract iconv python3; do command -v "$t" >/dev/null || die "missing $t"; done

tmp=$(mktemp -d "$(dirname "$img")/.stage.XXXX"); trap 'rm -rf "$tmp"' EXIT
api="https://clients.config.office.net/releases/v1.0/filelist?Channel=$chan&Version=$ver&Arch=$arch&Lid=$lid"
curl -fsS -m 60 -o "$tmp/list.json" "$api" || die "file-list API: $api"
python3 -I - "$tmp/list.json" "$ver" > "$tmp/list.tsv" <<'PY'
# intent: print the Office file list as tab separated rows after checking the version
import json, sys
d = json.load(open(sys.argv[1]))
if d.get("version") != sys.argv[2]:
    sys.exit("version mismatch: api=%s wanted=%s" % (d.get("version"), sys.argv[2]))
for f in d["files"]:
    # the API answers with http:// addresses; the CDN serves the same paths over https (probed 2026-12-10), and the
    # published hash comes inside a cab fetched the same way, so only https makes the match an authenticity check
    url = f["url"]
    if url.startswith("http://"):
        url = "https://" + url[len("http://"):]
    print("|".join([url, f["name"], f["relativePath"], f.get("hashLocation") or ""]))
PY
n=$(wc -l < "$tmp/list.tsv"); say "api version=$ver channel=$chan files=$n"
[ "$n" -gt 0 ] || die "empty file list"

# sizes first: the image is sized from the CDN's Content-Length, and every copy is checked against it
total=0
while IFS='|' read -r url name rel hl; do
  len=$(curl -fsSI -m 60 "$url" | tr -d '\r' | awk 'tolower($1)=="content-length:"{print $2}' | tail -1)
  [ -n "$len" ] || die "no Content-Length: $url"
  printf '%s|%s|%s|%s|%s\n' "$url" "$name" "$rel" "$hl" "$len" >> "$tmp/sized.tsv"
  total=$((total + len))
done < "$tmp/list.tsv"
size=$(( (total + 64*1024*1024) * 105 / 100 ))
# whole MiB: a loop device ignores a partial last 512-byte sector (losetup warned in dom0, 2026-12-14)
size=$(( (size + 1048575) / 1048576 * 1048576 ))
free=$(df -B1 --output=avail "$(dirname "$img")" | tail -1)
say "payload bytes=$total image bytes=$size free=$free"
[ "$size" -lt "$free" ] || die "not enough space on $(dirname "$img")"

truncate -s "$size" "$img"
mformat -i "$img" -F -v OFFICE :: || die mformat
curl -fsS -m 300 -o "$tmp/setup.exe" https://officecdn.microsoft.com/pr/wsus/setup.exe || die "ODT setup.exe"
mcopy -i "$img" "$tmp/setup.exe" ::/setup.exe || die "mcopy setup.exe"

while IFS='|' read -r url name rel hl len; do
  p=""
  IFS=/ read -ra parts <<< "$rel"
  for part in "${parts[@]}"; do [ -n "$part" ] || continue; p="$p/$part"; mmd -i "$img" "::$p" 2>/dev/null || true; done
  dest="::${rel%/}/$name"
  if [[ $name == *.cab ]]; then
    curl -fsS -m 600 -o "$tmp/$name" "$url" || die "fetch $url"
    got=$(stat -c %s "$tmp/$name")
    mcopy -o -i "$img" "$tmp/$name" "$dest" || die "mcopy $dest"
    have=""
  else
    # the pipeline completes only when every stage has exited, so the digest file is complete here
    curl -fsS -m 3600 "$url" | python3 -I -c '
# intent: pass stdin to stdout while counting bytes and computing sha256, then write both to a file
import hashlib, sys
h = hashlib.sha256(); n = 0
i, o = sys.stdin.buffer, sys.stdout.buffer
while True:
    b = i.read(1 << 20)
    if not b: break
    h.update(b); n += len(b); o.write(b)
o.flush()
open(sys.argv[1], "w").write("%d %s\n" % (n, h.hexdigest()))
' "$tmp/$name.sum" | mcopy -o -i "$img" - "$dest" || die "fetch $url"
    read -r got have < "$tmp/$name.sum"
  fi
  [ "$got" = "$len" ] || die "size $name got=$got want=$len"
  if [ -n "$hl" ]; then
    cab=${hl%%/*}; hf=${hl#*/}
    [ -f "$tmp/$cab" ] || die "hash cab $cab not fetched before $name"
    want=$(cabextract -q -p -F "$hf" "$tmp/$cab" | iconv -f UTF-16LE -t UTF-8 | head -1 | tr -cd '0-9A-Fa-f' | tr 'A-F' 'a-f')
    [ ${#want} -eq 64 ] || die "no published hash for $name in $cab"
    [ "$have" = "$want" ] || die "sha256 $name have=$have want=$want"
    say "ok $name bytes=$len sha256=$have (matches $cab)"
  else
    say "ok $name bytes=$len"
  fi
done < "$tmp/sized.tsv"

printf '{"channel":"%s","version":"%s","arch":"%s","lid":"%s","files":%s,"payload_bytes":%s}\r\n' \
  "$chan" "$ver" "$arch" "$lid" "$n" "$total" > "$tmp/qubes-office.json"
mcopy -i "$img" "$tmp/qubes-office.json" ::/qubes-office.json
say "DONE image=$img"
