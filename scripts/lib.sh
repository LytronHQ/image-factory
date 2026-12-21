#!/usr/bin/env bash
# lib.sh - shared helpers. Source this, do not execute it.
#
# Exit-code contract. Every audit in this repo uses these. An audit that
# cannot complete never returns 0; it returns a code that names the reason.
#
#   0   the audit ran to completion and the subject passed
#   1   the audit ran to completion and the subject FAILED policy
#  64   caller error (bad arguments)
#  70   a required tool was missing
#  71   nothing to audit (empty list) - the audit would have been vacuous
#  72   a value the audit needed could not be resolved
#  73   an exception outlived its expiry date
#  74   artefact verification failed
#  75   the audit aborted before completing

# shellcheck disable=SC2034  # the full table is the contract; each script uses a subset
EX_OK=0
EX_POLICY=1
EX_USAGE=64
EX_MISSING_TOOL=70
EX_NO_INPUT=71
EX_UNRESOLVABLE=72
EX_EXPIRED=73
EX_VERIFY=74
EX_INCOMPLETE=75

_AUDIT_NAME="unnamed-audit"
_AUDIT_COMPLETE=0

log()  { printf '%s\n' "$*"; }
warn() { printf 'WARN  %s\n' "$*" >&2; }
err()  { printf 'ERROR %s\n' "$*" >&2; }

# die <code> <message...>
die() {
  local code=$1; shift
  err "[$_AUDIT_NAME] $*"
  err "[$_AUDIT_NAME] exiting $code"
  _AUDIT_COMPLETE=1   # the failure itself is a completed outcome
  exit "$code"
}

# begin_audit <name> - installs a guard so that falling off the end of a
# script, or any unhandled error, can never be mistaken for success.
begin_audit() {
  _AUDIT_NAME=$1
  _AUDIT_COMPLETE=0
  trap '_audit_exit_guard' EXIT
  log "== $_AUDIT_NAME =="
}

# end_audit - call as the last statement of a successful script.
end_audit() {
  _AUDIT_COMPLETE=1
  log "== $_AUDIT_NAME: complete =="
}

# shellcheck disable=SC2317  # invoked via trap
_audit_exit_guard() {
  local rc=$?
  if [ "$rc" -eq 0 ] && [ "$_AUDIT_COMPLETE" -ne 1 ]; then
    err "[$_AUDIT_NAME] audit exited 0 without reaching end_audit."
    err "[$_AUDIT_NAME] treating this as an incomplete audit, not a pass."
    exit "$EX_INCOMPLETE"
  fi
  exit "$rc"
}

need_tool() {
  local t
  for t in "$@"; do
    command -v "$t" >/dev/null 2>&1 || die "$EX_MISSING_TOOL" "required tool not found: $t"
  done
}

# require_nonempty <count> <what> - a check over a list must first prove the
# list is not empty, otherwise "no violations found" is meaningless.
require_nonempty() {
  local n=$1 what=$2
  case "$n" in
    ''|*[!0-9]*) die "$EX_UNRESOLVABLE" "could not count: $what (got '$n')" ;;
  esac
  [ "$n" -gt 0 ] || die "$EX_NO_INPUT" "empty list: $what - refusing to report a vacuous pass"
}

trim() {
  local s=$1
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

# step_summary <file> - append to the GitHub job summary when running in CI.
step_summary() {
  [ -n "${GITHUB_STEP_SUMMARY:-}" ] || return 0
  cat "$1" >> "$GITHUB_STEP_SUMMARY"
}

# Split a Dockerfile into instructions the way BuildKit does. Each difference
# from BuildKit is a place to hide a FROM from the gates (#25): comment lines are
# removed before continuations are joined (so a comment never continues), blank
# lines do not end a continuation, only the trailing backslash is dropped, the
# pieces are joined with nothing between them, and a leading BOM is ignored.
read_logical_lines() {
  local f=$1 acc="" line first=1
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%$'\r'}
    if [ "$first" -eq 1 ]; then line=${line#$'\xef\xbb\xbf'}; first=0; fi
    if [[ $line =~ ^[[:space:]]*# ]]; then
      [ -n "$acc" ] || printf '%s\n' "$line"
      continue
    fi
    if [ -n "$acc" ] && [[ $line =~ ^[[:space:]]*$ ]]; then continue; fi
    if [[ $line =~ \\[[:space:]]*$ ]]; then
      acc+=${line%\\*}
      continue
    fi
    printf '%s\n' "$acc$line"
    acc=""
  done < "$f"
  [ -z "$acc" ] || printf '%s\n' "$acc"
}

# require_supported_syntax <file> - refuse the forms that change how BuildKit
# reads the rest of the file, instead of modelling them: a non-default "escape"
# parser directive, and a JSON frontend header.
require_supported_syntax() {
  local f=$1 line first=1 value
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%$'\r'}
    if [ "$first" -eq 1 ]; then
      line=${line#$'\xef\xbb\xbf'}
      first=0
      [[ $line != '#!'* ]] || continue
      [[ ! $line =~ ^[[:space:]]*\{ ]] \
        || die "$EX_POLICY" "$f starts with '{': a JSON frontend header is not supported"
    fi
    # Parser directives only count at the top, before anything else.
    [[ $line =~ ^[[:space:]]*#[[:space:]]*([A-Za-z]+)[[:space:]]*=[[:space:]]*(.*)$ ]] || break
    value=$(trim "${BASH_REMATCH[2]}")
    if [ "${BASH_REMATCH[1],,}" = escape ] && [ "$value" != "\\" ]; then
      die "$EX_POLICY" "$f sets the escape character to '$value': only the default backslash is supported"
    fi
  done < "$f"
}

# dockerfile_image_arg_names <file> - print, one per line, every variable name
# that appears inside an image reference (FROM, COPY/ADD --from=, RUN
# --mount=...,from=). A build-arg with one of these names replaces an image
# reference at build time, whatever the name is. So does one that feeds such a
# variable's default (ARG IMG=busybox:${TAG}).
dockerfile_image_arg_names() {
  local f=$1 line kw rest t part
  local -a toks mparts refs
  local tok name
  local -A defaults=() found=()
  while IFS= read -r line; do
    [[ $line =~ ^[[:space:]]*# ]] && continue
    kw=""; rest=""
    read -r kw rest <<<"$line" || true
    if [ "${kw,,}" = onbuild ]; then read -r kw rest <<<"$rest" || true; fi
    refs=()
    case ${kw,,} in
      arg)
        for tok in $rest; do
          [[ $tok == *=* ]] || continue
          name=${tok%%=*}
          [ -z "$name" ] || defaults[$name]+=" ${tok#*=}"
        done
        ;;
      from)
        toks=()
        for t in $rest; do [[ $t == --* ]] || toks+=("$t"); done
        [ ${#toks[@]} -eq 0 ] || refs+=("${toks[0]}")
        ;;
      copy|run|add)
        for t in $rest; do
          t=${t//\"/}; t=${t//\'/}; t=${t//\\/}
          case $t in
            --from=*) refs+=("${t#--from=}") ;;
            --mount=*)
              mparts=()
              IFS=',' read -ra mparts <<<"${t#--mount=}"
              for part in "${mparts[@]}"; do
                if [[ $part == from=* ]]; then refs+=("${part#from=}"); fi
              done
              ;;
          esac
        done
        ;;
    esac
    for t in "${refs[@]}"; do
      while [[ $t =~ \$\{?([A-Za-z_][A-Za-z0-9_]*) ]]; do
        found[${BASH_REMATCH[1]}]=1
        t=${t/"${BASH_REMATCH[0]}"/}
      done
    done
  done < <(read_logical_lines "$f")

  local -a queue=("${!found[@]}")
  while [ "${#queue[@]}" -gt 0 ]; do
    name=${queue[0]}
    queue=("${queue[@]:1}")
    printf '%s\n' "$name"
    t=${defaults[$name]-}
    while [[ $t =~ \$\{?([A-Za-z_][A-Za-z0-9_]*) ]]; do
      if [[ -z ${found[${BASH_REMATCH[1]}]+set} ]]; then
        found[${BASH_REMATCH[1]}]=1
        queue+=("${BASH_REMATCH[1]}")
      fi
      t=${t/"${BASH_REMATCH[0]}"/}
    done
  done
}
