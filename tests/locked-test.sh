#!/bin/bash
# Stress test for arc/tools/locked.sh: many short jobs, some leaving a dead lock behind, never two at once.
# Takes a few seconds and uses a lock of its own.
#   tests/locked-test.sh [another version of locked.sh]
script="${1:-$(cd "$(dirname "$0")/.." && pwd)/arc/tools/locked.sh}"
jobs=40 rounds=5
dir="$(mktemp -d)"; trap 'rm -rf "$dir"' EXIT
mkdir -p "$dir/arc/tools" "$dir/bin"
cp "$script" "$dir/arc/tools/locked.sh"
# Waiters try again at once instead of after 5 seconds.
printf '#!/bin/sh\nexec /bin/sleep 0.01\n' > "$dir/bin/sleep"
cat > "$dir/job" <<'J'
#!/bin/bash
# job <dir> <number>: notes when another job is running. Every second job kills its locked.sh, which leaves the lock.
mkdir "$1/running" 2>/dev/null || echo "$2" >> "$1/overlaps"
/bin/sleep 0.01
rmdir "$1/running" 2>/dev/null
echo "$2" >> "$1/finished"
[ $(($2 % 2)) = 0 ] || kill -9 "$PPID"
J
chmod +x "$dir/job" "$dir/bin/sleep" "$dir/arc/tools/locked.sh"
touch "$dir/overlaps" "$dir/finished"
for ((round = 0; round < rounds; round++)); do
  for ((i = 0; i < jobs; i++)); do PATH="$dir/bin:$PATH" "$dir/arc/tools/locked.sh" "$dir/job" "$dir" "$i" & done
  wait
done 2>/dev/null
overlaps=$(($(wc -l < "$dir/overlaps"))) finished=$(($(wc -l < "$dir/finished")))
echo "$finished of $((jobs * rounds)) jobs ran, $overlaps while another was running"
[ "$overlaps" = 0 ] && [ "$finished" = $((jobs * rounds)) ]
