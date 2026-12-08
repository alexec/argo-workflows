#!/bin/sh
# Run TLC on each model config and check that the result is the expected one.
#
#   hack/fv/check.sh [Config.cfg ...]    (default: every hack/fv/tla/*/*.cfg)
#
# Each config starts with two lines:
#
#   \* fv-spec: SyncLock.tla               the spec, in the folder of the config
#   \* fv-expect: pass                     TLC must find no error
#   \* fv-expect: fail NoStaleQueueEntry   TLC must find a violation of this
#                                          invariant or temporal property
#
# A config that shows a bug in the Go code expects "fail". A config with the
# constant of the fix expects "pass". The script exits with 1 when a result
# is not the expected one.
set -u
# The Makefile exports SHELLOPTS=pipefail:errexit. This script must go on
# when TLC finds an error, so turn both off.
set +e
if (set +o pipefail) 2>/dev/null; then set +o pipefail; fi
fv=$(cd "$(dirname "$0")" && pwd)

if [ $# -eq 0 ]; then
  set -- "$fv"/tla/*/*.cfg
fi

out=$(mktemp "${TMPDIR:-/tmp}/fv-check.XXXXXX")
trap 'rm -f "$out"' EXIT
bad=0
n=0
for cfg in "$@"; do
  n=$((n + 1))
  name=$(basename "$(dirname "$cfg")")/$(basename "$cfg")
  spec=$(sed -n 's/^\\\* fv-spec: *//p' "$cfg" | head -1)
  expect=$(sed -n 's/^\\\* fv-expect: *//p' "$cfg" | head -1)
  if [ -z "$spec" ] || [ -z "$expect" ]; then
    echo "BAD   $name: no '\\* fv-spec:' or '\\* fv-expect:' line"
    bad=1
    continue
  fi
  start=$(date +%s)
  "$fv/tlc.sh" "$(dirname "$cfg")/$spec" "$cfg" >"$out" 2>&1
  code=$?
  secs=$(($(date +%s) - start))
  states=$(grep -E '^[0-9,]+ states generated' "$out" | tail -1 | sed 's/ states generated.*//')
  case "$expect" in
  pass)
    if [ "$code" -eq 0 ] && grep -q 'No error has been found' "$out"; then
      ok=1
      got="pass"
    else
      ok=0
      got=$(grep -E '^Error: ' "$out" | head -1)
    fi
    ;;
  fail\ *)
    prop=${expect#fail }
    ok=0
    got=$(grep -E '^Error: ' "$out" | head -1)
    if grep -q "^Error: Invariant $prop is violated" "$out"; then
      ok=1
    elif grep -q '^Error: Temporal properties were violated' "$out" &&
      grep -v '^\\\*' "$cfg" | grep -qw "$prop"; then
      ok=1
    fi
    ;;
  *)
    echo "BAD   $name: unknown fv-expect '$expect'"
    bad=1
    continue
    ;;
  esac
  if [ "$ok" -eq 1 ]; then
    echo "OK    $name: expect $expect (${states:-?} states, ${secs}s)"
  else
    echo "WRONG $name: expect $expect, got: ${got:-exit $code}"
    tail -20 "$out" | sed 's/^/      /'
    bad=1
  fi
done
echo "$n configs checked"
exit $bad
