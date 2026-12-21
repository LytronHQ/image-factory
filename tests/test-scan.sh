#!/usr/bin/env bash
# Offline test of the scan policy. trivy is stubbed so the report content is
# controlled exactly; what is under test is the verdict logic, including the
# cases that must NOT be green.

set -Eeuo pipefail
ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
SCAN="$ROOT/scripts/scan.sh"
IMG="ghcr.io/example/x@sha256:1111111111111111111111111111111111111111111111111111111111111111"

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin"
cat > "$TMP/bin/trivy" <<'STUB'
#!/usr/bin/env bash
out=""
while [ "$#" -gt 0 ]; do
  case $1 in --output) out=$2; shift 2 ;; *) shift ;; esac
done
[ -n "$out" ] || exit 9
cp "$TRIVY_STUB_REPORT" "$out"
STUB
chmod +x "$TMP/bin/trivy"
export PATH="$TMP/bin:$PATH"

mkreport() { # mkreport <file> <packages-json> <vulns-json>
  jq -n --argjson pkgs "$2" --argjson vulns "$3" \
    '{Results: [ {Target: "debian", Class: "os-pkgs", Packages: $pkgs, Vulnerabilities: $vulns} ]}' > "$1"
}

PKGS='[{"Name":"libc6"},{"Name":"bash"},{"Name":"zlib1g"}]'
FIXABLE='[{"VulnerabilityID":"CVE-2026-1","PkgName":"zlib1g","InstalledVersion":"1.0","FixedVersion":"1.1","Severity":"HIGH"}]'
UNFIXABLE='[{"VulnerabilityID":"CVE-2026-2","PkgName":"libc6","InstalledVersion":"2.0","Severity":"CRITICAL"}]'
LOWONLY='[{"VulnerabilityID":"CVE-2026-3","PkgName":"bash","InstalledVersion":"5.0","FixedVersion":"5.1","Severity":"LOW"}]'

PASS=0; FAIL=0
run() { # run <expected-code> <label> <report> <exceptions-or-->
  local want=$1 label=$2 report=$3 exc=$4 got=0 out
  local args=(--image "$IMG" --out "$TMP/out")
  [ "$exc" = "-" ] || args+=(--exceptions "$exc")
  rm -rf "$TMP/out"
  export TRIVY_STUB_REPORT="$report"
  out=$("$SCAN" "${args[@]}" 2>&1) || got=$?
  if [ "$got" -eq "$want" ]; then
    printf 'PASS  %-42s exit %s\n' "$label" "$got"; PASS=$((PASS+1))
  else
    printf 'FAIL  %-42s want %s got %s\n' "$label" "$want" "$got"
    printf '%s\n' "$out" | sed 's/^/        /'; FAIL=$((FAIL+1))
  fi
}

mkreport "$TMP/r-fixable.json"   "$PKGS" "$FIXABLE"
mkreport "$TMP/r-unfixable.json" "$PKGS" "$UNFIXABLE"
mkreport "$TMP/r-low.json"       "$PKGS" "$LOWONLY"
mkreport "$TMP/r-empty.json"     '[]'    '[]'

future=$(date -u -d '+90 days' +%Y-%m-%d)
past=$(date -u -d '-1 day' +%Y-%m-%d)
jq -n --arg e "$future" '{exceptions:[{id:"CVE-2026-1",package:"zlib1g",reason:"no upstream fix in base yet",expires:$e,owner:"maintainer"}]}' > "$TMP/exc-live.json"
jq -n --arg e "$past"   '{exceptions:[{id:"CVE-2026-1",package:"zlib1g",reason:"stale",expires:$e,owner:"maintainer"}]}' > "$TMP/exc-expired.json"
jq -n '{exceptions:[{id:"CVE-2026-1",package:"zlib1g",expires:"2099-01-01"}]}' > "$TMP/exc-noreason.json"

run 1  "fixable HIGH blocks"                 "$TMP/r-fixable.json"   -
run 0  "fixable HIGH with live exception"    "$TMP/r-fixable.json"   "$TMP/exc-live.json"
run 73 "expired exception fails loudly"      "$TMP/r-fixable.json"   "$TMP/exc-expired.json"
run 64 "exception without a reason"          "$TMP/r-fixable.json"   "$TMP/exc-noreason.json"
run 0  "unfixable CRITICAL is recorded"      "$TMP/r-unfixable.json" -
run 0  "LOW findings do not block"           "$TMP/r-low.json"       -
run 71 "zero packages is not a clean scan"   "$TMP/r-empty.json"     -

# Exceptions that would never expire, or are missing a required field (#26).
mkexc() { jq -n --arg e "$future" "{exceptions:[{id:\"CVE-2026-1\",package:\"zlib1g\",reason:\"r\",expires:\$e,owner:\"m\"} $2]}" > "$TMP/$1"; }
mkexc exc-relative.json '| .expires = "next year"'
mkexc exc-noowner.json  '| del(.owner)'
mkexc exc-nopkg.json    '| del(.package)'
run 64 "relative expiry never expires"       "$TMP/r-fixable.json"   "$TMP/exc-relative.json"
run 64 "exception without an owner"          "$TMP/r-fixable.json"   "$TMP/exc-noowner.json"
run 64 "exception without a package"         "$TMP/r-fixable.json"   "$TMP/exc-nopkg.json"

# A decimal floor must not switch the floor off (#26). Same for sbom.sh, whose
# argument check runs before it needs syft.
for script in "$SCAN" "$ROOT/scripts/sbom.sh"; do
  got=0
  TRIVY_STUB_REPORT="$TMP/r-low.json" "$script" --image "$IMG" --out "$TMP/out" --min-packages 3.5 >/dev/null 2>&1 || got=$?
  if [ "$got" -eq 64 ]; then
    printf 'PASS  %-42s exit 64\n' "decimal --min-packages: ${script##*/}"; PASS=$((PASS+1))
  else
    printf 'FAIL  %-42s want 64 got %s\n' "decimal --min-packages: ${script##*/}" "$got"; FAIL=$((FAIL+1))
  fi
done

# CI checks the committed exceptions file with its own inline script; run that
# very script against the same bad input.
step=$(awk '/name: the exceptions file is well formed/{f=1;next} f&&/run: \|/{r=1;next}
  r{ if ($0 != "" && $0 !~ /^          /) exit; print substr($0,11) }' "$ROOT/.github/workflows/ci.yml")
[ -n "$step" ] || { echo "could not extract the exceptions step from ci.yml" >&2; exit 71; }
mkdir -p "$TMP/ci/.github/image-factory"
ci_case() { # ci_case <expected-code> <label> <exceptions-file>
  local got=0
  cp "$3" "$TMP/ci/.github/image-factory/exceptions.json"
  ( cd "$TMP/ci" && bash -c "$step" ) >/dev/null 2>&1 || got=$?
  if [ "$got" -eq "$1" ]; then
    printf 'PASS  %-42s exit %s\n' "$2" "$got"; PASS=$((PASS+1))
  else
    printf 'FAIL  %-42s want %s got %s\n' "$2" "$1" "$got"; FAIL=$((FAIL+1))
  fi
}
ci_case 0  "ci.yml: a complete exception"         "$TMP/exc-live.json"
ci_case 64 "ci.yml: relative expiry"              "$TMP/exc-relative.json"
ci_case 64 "ci.yml: no owner"                     "$TMP/exc-noowner.json"
ci_case 64 "ci.yml: no package"                   "$TMP/exc-nopkg.json"
ci_case 73 "ci.yml: expired"                      "$TMP/exc-expired.json"

# The unfixable case must have actually recorded something, not just passed.
rm -rf "$TMP/out"
TRIVY_STUB_REPORT="$TMP/r-unfixable.json" "$SCAN" --image "$IMG" --out "$TMP/out" >/dev/null 2>&1
n=$(jq 'length' "$TMP/out/unfixable.json")
if [ "$n" -eq 1 ]; then
  printf 'PASS  %-42s %s recorded\n' "unfixable finding written to report" "$n"; PASS=$((PASS+1))
else
  printf 'FAIL  %-42s recorded %s, want 1\n' "unfixable finding written to report" "$n"; FAIL=$((FAIL+1))
fi

echo ""
echo "scan policy self-test: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
[ "$PASS" -eq 18 ] || { echo "expected 18 cases, ran $PASS" >&2; exit 71; }
echo "OK"
