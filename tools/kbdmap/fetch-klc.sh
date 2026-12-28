#!/bin/bash
# fetch-klc.sh <cache dir> - every Windows keyboard layout listed on kbdlayout.info's index, as KLC (the site generates
# it from the layout DLL's KBDTABLES), for gen-kbdlayout-map.py. One request at a time, 0.5 s apart; a file already
# fetched is kept. Writes <dir>/index.html, <dir>/klids.tsv (KLID, name) and <dir>/klc/<KLID>.klc. Through
# $https_proxy when set (this qube: http://127.0.0.1:8082).
set -uo pipefail
D=${1:?usage: fetch-klc.sh <cache dir>}
mkdir -p "$D/klc" || exit 1
curl -sf -L -A qwt-ng -o "$D/index.html" https://kbdlayout.info/ || { echo "fetch-klc: the index did not download" >&2; exit 1; }
grep -o '<tr><td>[0-9a-fA-F]\{8\}</td><td><a href="/[0-9a-fA-F]\{8\}/">[^<]*</a>' "$D/index.html" \
    | sed 's|<tr><td>\([0-9a-fA-F]\{8\}\)</td><td><a href="/[0-9a-fA-F]\{8\}/">\([^<]*\)</a>|\1\t\2|' | sort -u > "$D/klids.tsv"
[ -s "$D/klids.tsv" ] || { echo "fetch-klc: the index lists no layout (its markup changed?)" >&2; exit 1; }
n=0 bad=0
while IFS=$'\t' read -r klid name; do
    f="$D/klc/$klid.klc"
    [ -s "$f" ] && continue
    if curl -sf -L -A qwt-ng -o "$f.part" "https://kbdlayout.info/$klid/download/klc" && [ -s "$f.part" ] \
        && iconv -f utf-16 -t utf-8 "$f.part" 2>/dev/null | grep -q '^LAYOUT'; then
        mv "$f.part" "$f"; n=$((n+1))
    else
        rm -f "$f.part"; bad=$((bad+1)); echo "fetch-klc: no KLC for $klid ($name)" >&2
    fi
    sleep 0.5
done < "$D/klids.tsv"
echo "fetch-klc: $(wc -l < "$D/klids.tsv") listed, $n fetched now, $bad without a KLC, $(ls "$D/klc" | grep -c '\.klc$') on disk"
