#!/bin/bash
# Run a command while holding the ArcCore build/run lock (one out/Base and one test app on this machine).
#   arc/tools/locked.sh sh -c './build-babysit.sh && ./try-engine.sh 30'
LOCK="$(cd "$(dirname "$0")/../.." && pwd)/logs/arccore-build.lock"
mkdir -p "$(dirname "$LOCK")"
owner() { cat "$LOCK/pid" 2>/dev/null; }
# Remove a lock whose owner died. One waiter at a time, and only if the lock still names that owner: otherwise a
# waiter could delete the lock that the next job has just taken. A signal can't stop it halfway.
reclaim() (
  trap '' INT TERM HUP
  mkdir "$LOCK.reap" 2>/dev/null || exit
  [ "$(owner)" = "$1" ] && rm -rf "$LOCK"
  rmdir "$LOCK.reap"
)
until mkdir "$LOCK" 2>/dev/null; do
  dead="$(owner)"
  if [ -n "$dead" ] && ! kill -0 "$dead" 2>/dev/null; then reclaim "$dead"; [ -d "$LOCK" ] || continue; fi
  sleep 5
done
echo $$ > "$LOCK/pid"
trap '[ "$(owner)" = "$$" ] && rm -rf "$LOCK"' EXIT
# Let the command end before the lock goes.
trap 'exit 130' INT TERM HUP
"$@"
