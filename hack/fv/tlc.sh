#!/bin/sh
# Run the TLA+ model checker (TLC) on one spec and one config.
#
#   hack/fv/tlc.sh Spec.tla Config.cfg [more TLC flags]
#
# The script downloads a pinned tla2tools.jar into a cache under $HOME and
# checks its SHA-256. It uses the local Java if it works. If not, it uses
# Docker (eclipse-temurin). Colima shares only $HOME with its VM, so the spec,
# the config and the cache must be under $HOME when TLC runs in Docker.
#
# TLC always runs at low priority: nice -n 19, one worker, the TLC state files
# in a temporary directory, and no SpecTE files beside the spec.
# The exit status is TLC's: 0 when no error is found.
set -eu

TLA_VERSION=v1.7.4
TLA_SHA256=936a262061c914694dfd669a543be24573c45d5aa0ff20a8b96b23d01e050e88
JAVA_IMAGE=eclipse-temurin:21-jre

if [ $# -lt 2 ]; then
  echo "usage: $0 Spec.tla Config.cfg [TLC flags]" >&2
  exit 2
fi

abspath() { (cd "$(dirname "$1")" && printf '%s/%s\n' "$(pwd)" "$(basename "$1")"); }
spec=$(abspath "$1")
cfg=$(abspath "$2")
shift 2
[ -f "$spec" ] || { echo "$0: no spec $spec" >&2; exit 2; }
[ -f "$cfg" ] || { echo "$0: no config $cfg" >&2; exit 2; }
# TLC 1.7.x reads the config only from the folder of the spec.
if [ "$(dirname "$cfg")" != "$(dirname "$spec")" ]; then
  echo "$0: put $cfg in the folder of $spec" >&2
  exit 2
fi

sha256() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi
}

cache="${ARGO_FV_CACHE:-$HOME/.cache/argo-fv}/tla-tools/$TLA_VERSION"
jar="$cache/tla2tools.jar"
if [ ! -f "$jar" ]; then
  mkdir -p "$cache"
  curl -fsSL -o "$jar.tmp" "https://github.com/tlaplus/tlaplus/releases/download/$TLA_VERSION/tla2tools.jar"
  mv "$jar.tmp" "$jar"
fi
got=$(sha256 "$jar")
if [ "$got" != "$TLA_SHA256" ]; then
  echo "$0: $jar has SHA-256 $got, not $TLA_SHA256; remove it and run again" >&2
  exit 1
fi

# TLC 1.7.x writes no SpecTE files unless it gets -generateSpecTE; from 1.8.0
# it writes them unless it gets -noGenerateSpecTE. (The v1.8.0 release is a
# rolling release: its jar changes, so a pinned SHA-256 cannot hold.)
tlc_flags="-workers 1"
case "$TLA_VERSION" in
  v1.7.*) ;;
  *) tlc_flags="$tlc_flags -noGenerateSpecTE" ;;
esac
java_flags="-XX:+UseParallelGC -XX:ActiveProcessorCount=1"

# macOS has a /usr/bin/java that only prints a message when no JDK is
# installed, so run it to find out if it works.
if java -version >/dev/null 2>&1; then
  meta=$(mktemp -d "${TMPDIR:-/tmp}/tlc-states.XXXXXX")
  trap 'rm -rf "$meta"' EXIT
  # shellcheck disable=SC2086
  nice -n 19 java $java_flags -cp "$jar" tlc2.TLC $tlc_flags -metadir "$meta" \
    -config "$cfg" "$spec" "$@"
else
  # The container's /tmp is the temporary directory for the TLC state files.
  # shellcheck disable=SC2086
  nice -n 19 docker run --rm --cpus=1 \
    -v "$(dirname "$spec"):/spec:ro" -v "$cache:/tools:ro" \
    -w /tmp "$JAVA_IMAGE" \
    nice -n 19 java $java_flags -cp /tools/tla2tools.jar tlc2.TLC $tlc_flags -metadir /tmp/states \
    -config "/spec/$(basename "$cfg")" "/spec/$(basename "$spec")" "$@"
fi
