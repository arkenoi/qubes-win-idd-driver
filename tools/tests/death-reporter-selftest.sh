#!/usr/bin/env bash
# guest/qwt-report-death.ps1 is the ONE death reporter: tools/tests/death-reporter-test.ps1 runs against it and every case matches
# run: tools/tests/death-reporter-selftest.sh
# pass: exit 0
set -u
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
# pwsh from the PATH first (GitHub's ubuntu runners ship it there), then the dev-qube paths: tools/tests/pwsh-path.sh.
PWSH="$("$(dirname "$0")/pwsh-path.sh" || true)"
OUT="${DEATHREPORTER_OUT:-$(mktemp -d "${TMPDIR:-/tmp}/death-reporter-selftest-XXXXXX")}"
SUITE="$ROOT/tools/tests/death-reporter-test.ps1"
mkdir -p "$OUT"
say() { printf '%s\n' "$*"; }
if [ ! -x "$PWSH" ]; then say "FAIL  pwsh not found at $PWSH - nothing ran"; exit 2; fi

bad=0
"$PWSH" -NoProfile -File "$SUITE" >"$OUT/clean.out" 2>&1; rc=$?
n=$(grep -c '^ok' "$OUT/clean.out"); f=$(grep -c '^FAIL' "$OUT/clean.out")
if [ $rc -eq 0 ] && [ "$f" -eq 0 ] && [ "$n" -ge 90 ]; then say "PASS  clean: rc=0 ok=$n fail=0"
else say "FAIL  clean: rc=$rc ok=$n fail=$f ($(grep -m1 -E '^FAIL' "$OUT/clean.out" || grep -m1 -iE 'exception|error' "$OUT/clean.out" | cut -c1-200))"; bad=1; fi
say "--- outputs in $OUT"
exit $bad
