#!/bin/sh
# Run TLC on each config given (default: all), in a Java container
# (no Java on this Mac; the jar is in ~/.cache/tla-tools).
cd "$(dirname "$0")" || exit 1
for c in ${@:-Race Gated Stale ResourceCrash ResourceCrashFixed AuxCrash}; do
  echo "=== $c"
  nice -n 19 docker run --rm -v "$PWD":/spec:ro -v "$HOME/.cache/tla-tools":/tools:ro -w /tmp \
    eclipse-temurin:21-jre java -XX:+UseParallelGC -cp /tools/tla2tools.jar \
    tlc2.TLC -workers 1 -metadir /tmp/states -noGenerateSpecTE \
    -config "/spec/$c.cfg" "/spec/TaskResult.tla"
done
