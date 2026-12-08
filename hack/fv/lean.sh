#!/bin/sh
# Translate Go packages with go2lean and check their contracts in Lean.
#
#   hack/fv/lean.sh dir...      (for example hack/fv/models/retry)
#
# go2lean is a Go tool of the module in hack/fv. Its version in hack/fv/go.mod
# is the only line to change for a new go2lean:
#
#   (cd hack/fv && go get -tool github.com/kitproj/go2lean/cmd/go2lean@v0.5.0)
#
# This script then sets the same tag as the git revision of the Go2Lean Lean
# library in hack/fv/lean/lakefile.toml, runs `lake update`, and copies the
# lean-toolchain of that tag. Commit the changes that it makes.
#
# Lean runs at low priority (nice -n 19). It needs elan (see hack/fv/AGENTS.md).
set -eu
fv=$(cd "$(dirname "$0")" && pwd)
lean="$fv/lean"
export PATH="$HOME/.elan/bin:$PATH"
# The main module's GOFLAGS (for example -mod=vendor) do not apply here.
export GOFLAGS=

if [ $# -eq 0 ]; then
  echo "usage: $0 dir..." >&2
  exit 2
fi
command -v lake >/dev/null || { echo "$0: no lake; install elan (hack/fv/AGENTS.md)" >&2; exit 1; }

version=$(cd "$fv" && go list -m -f '{{.Version}}' github.com/kitproj/go2lean)
rev=$(sed -n 's/^rev = "\(.*\)"$/\1/p' "$lean/lakefile.toml")
if [ "$version" != "$rev" ]; then
  echo "go2lean $version in hack/fv/go.mod, $rev in hack/fv/lean/lakefile.toml: changing the Lake project to $version"
  sed -i.bak "s/^rev = \".*\"$/rev = \"$version\"/" "$lean/lakefile.toml" && rm -f "$lean/lakefile.toml.bak"
  (cd "$lean" && nice -n 19 lake update go2lean)
  cp "$lean/.lake/packages/go2lean/lean/lean-toolchain" "$lean/lean-toolchain"
fi
if ! cmp -s "$lean/lean-toolchain" "$lean/.lake/packages/go2lean/lean/lean-toolchain" 2>/dev/null; then
  (cd "$lean" && nice -n 19 lake update go2lean)
  if ! cmp -s "$lean/lean-toolchain" "$lean/.lake/packages/go2lean/lean/lean-toolchain"; then
    echo "$0: hack/fv/lean/lean-toolchain is not the lean-toolchain of go2lean $version" >&2
    exit 1
  fi
fi

dirs=""
for d in "$@"; do
  dirs="$dirs $(cd "$d" && pwd)"
done
cd "$fv"
# shellcheck disable=SC2086
exec nice -n 19 go tool go2lean check -lean "$lean" -root Verify $dirs
