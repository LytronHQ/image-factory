#!/usr/bin/env bash
# Prove the pinning gate actually fails. A gate that has only ever been seen
# to pass is indistinguishable from a gate that always passes.
#
# Each case asserts an exact exit code, not merely "non-zero", so that a
# script crashing for an unrelated reason cannot be read as a policy failure.

set -Eeuo pipefail
ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
GATE="$ROOT/scripts/assert-pinned-digests.sh"
FIX="$ROOT/tests/fixtures"

PASS=0
FAIL=0

expect() { # expect <expected-code> <label> <file...>
  local want=$1 label=$2; shift 2
  local got=0 out
  out=$("$GATE" "$@" 2>&1) || got=$?
  if [ "$got" -eq "$want" ]; then
    printf 'PASS  %-46s exit %s\n' "$label" "$got"
    PASS=$((PASS + 1))
  else
    printf 'FAIL  %-46s want %s got %s\n' "$label" "$want" "$got"
    printf '%s\n' "$out" | sed 's/^/        /'
    FAIL=$((FAIL + 1))
  fi
}

expect 0  "pinned multi-stage with ARG and COPY --from" "$FIX/good/Dockerfile.multistage"
expect 1  "mutable FROM tag"                            "$FIX/bad/Dockerfile.mutable-tag"
expect 1  "COPY --from with a tag"                      "$FIX/bad/Dockerfile.copy-from-tag"
expect 1  "RUN --mount=from with a tag"                 "$FIX/bad/Dockerfile.mount-from-tag"
expect 1  "unresolvable ARG in FROM"                    "$FIX/bad/Dockerfile.unresolvable"
# BuildKit expands only ARGs declared before the first FROM in a FROM line. A
# stage-scoped ARG must not make a later FROM look pinned (audit 2026-11-02).
expect 1  "stage-scoped ARG used in a later FROM"       "$FIX/bad/Dockerfile.stage-scoped-arg"
expect 0  "image ARG with a non-conventional name"      "$FIX/good/Dockerfile.image-arg-other-name"
expect 1  "unpinned BuildKit syntax directive"          "$FIX/bad/Dockerfile.mutable-syntax"

# The all-zero digest is the shipped placeholder. It is well formed, so it must
# be rejected by value, wherever it appears.
expect 1  "all-zero placeholder digest in FROM"         "$FIX/bad/Dockerfile.zero-digest"
expect 1  "all-zero placeholder digest behind an ARG"   "$FIX/bad/Dockerfile.zero-digest-arg"
expect 1  "all-zero placeholder syntax directive"       "$FIX/bad/Dockerfile.zero-digest-syntax"
expect 71 "file with no FROM at all"                    "$FIX/bad/Dockerfile.no-from"
expect 71 "missing file"                                "$FIX/bad/does-not-exist"

# Forms BuildKit reads differently from a naive line reader (#25).
expect 1  "comment ending in backslash hides no FROM" "$FIX/bad/Dockerfile.comment-continuation"
expect 1  "non-default escape directive" "$FIX/bad/Dockerfile.escape-directive"
expect 1  "upper-case SYNTAX directive" "$FIX/bad/Dockerfile.syntax-uppercase"
expect 1  "//syntax= frontend" "$FIX/bad/Dockerfile.syntax-slashes"
expect 1  "JSON frontend header" "$FIX/bad/Dockerfile.syntax-json"
expect 1  "--from split across lines" "$FIX/bad/Dockerfile.split-flag"
expect 1  "blank line inside a continuation" "$FIX/bad/Dockerfile.blank-in-continuation"
expect 1  "FROM behind a byte-order mark" "$FIX/bad/Dockerfile.bom"
expect 1  "ONBUILD COPY --from with a tag" "$FIX/bad/Dockerfile.onbuild-copy-from"
expect 1  "quoted --from flag" "$FIX/bad/Dockerfile.quoted-flag"

# ARG handling the way BuildKit does it (#25).
expect 0  "ARG feeding an image ARG, all pinned" "$FIX/good/Dockerfile.arg-indirect"
expect 0  "quoted pinned ARG default" "$FIX/good/Dockerfile.quoted-arg"
expect 1  "a stage named after the image it pulls" "$FIX/bad/Dockerfile.self-named-stage"
expect 1  "ARG redeclared after it was used" "$FIX/bad/Dockerfile.arg-redeclared"
expect 1  "suffix declared after the ARG using it" "$FIX/bad/Dockerfile.arg-later-suffix"
expect 1  "a quoted ARG name is another variable" "$FIX/bad/Dockerfile.arg-quoted-name"

# One bad file among good ones must still fail: the gate is not "most files ok".
expect 1  "one bad file mixed with good"                "$FIX/good/Dockerfile.multistage" "$FIX/bad/Dockerfile.mutable-tag"

# An empty directory must not report success.
EMPTY=$(mktemp -d)
trap 'rm -rf "$EMPTY"' EXIT
( cd "$EMPTY" && "$GATE" >/dev/null 2>&1 ) && rc=0 || rc=$?
if [ "${rc:-0}" -eq 71 ]; then
  printf 'PASS  %-46s exit 71\n' "empty tree is not a pass"
  PASS=$((PASS + 1))
else
  printf 'FAIL  %-46s want 71 got %s\n' "empty tree is not a pass" "${rc:-0}"
  FAIL=$((FAIL + 1))
fi

echo ""
echo "policy gate self-test: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
[ "$PASS" -eq 31 ] || { echo "expected 31 cases, ran $PASS" >&2; exit 71; }
echo "OK"
