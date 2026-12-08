#!/bin/sh
# Usage: ./run.sh Spec.tla Config.cfg   (TLC in a container; see ~/.agents/memory/tlc-runs-in-a-container.md)
set -e
dir=$(cd "$(dirname "$0")" && pwd)
docker run --rm -v "$HOME/.cache/tla-tools:/tools:ro" -v "$dir:/spec:ro" -w /spec eclipse-temurin:21-jre \
  nice -n 19 java -XX:+UseParallelGC -cp /tools/tla2tools.jar tlc2.TLC -workers 1 -metadir /tmp/states -noGenerateSpecTE -config "$2" "$1"
