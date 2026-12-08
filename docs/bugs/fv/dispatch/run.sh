#!/bin/sh
# Run TLC on each config given (default: all), in a Java container: this Mac
# has no Java. The jar is in ~/.cache/tla-tools.
cd "$(dirname "$0")" || exit 1
for c in ${@:-Baseline LostWriteAdopt ReplaceLostWrite WorkerCrashLoop}; do
  echo "=== $c"
  docker run --rm --cpus=1 -v "$PWD":/spec:ro -v "$HOME/.cache/tla-tools":/tools:ro -w /tmp \
    eclipse-temurin:21-jre nice -n 19 java -XX:+UseParallelGC -cp /tools/tla2tools.jar \
    tlc2.TLC -workers 1 -metadir /tmp/states -noGenerateSpecTE \
    -config "/spec/$c.cfg" /spec/PooledDispatch.tla
done
