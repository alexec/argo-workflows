#!/bin/sh
# Runs every model. Configs named *Fixed* must pass; the others show the Go behaviour.
cd "$(dirname "$0")"
for p in "SyncLock Mutex" "SyncLock MutexFixed" "SyncLock MutexLive" "SyncLock MutexLiveFixed" \
         "SyncLock NsCollision" "SyncLock NsCollisionFixed" "SyncLock Semaphore" \
         "Weighted Weighted" "MixedTx MixedTx" "MixedTx MixedTxFixed"; do
  set -- $p
  echo "=== $1.tla $2.cfg"
  ./run.sh $1.tla $2.cfg 2>&1 | grep -E "^Error|violated|states generated|No error|Finished in|^State [0-9]+:|Temporal|Stuttering|Back to" | head -25
done
