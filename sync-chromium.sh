#!/usr/bin/env bash
# Checks out Google's Chromium (default 159.0.8154.113) with macOS deps and hooks.
set -euo pipefail
E="$(cd "$(dirname "$0")" && pwd)"
VER="${1:-159.0.8154.113}"
step() { echo "$(date -u +%FT%TZ) $*" | tee -a "$E/STATUS"; }
[ -d "$E/depot_tools" ] || git clone -q https://chromium.googlesource.com/chromium/tools/depot_tools.git "$E/depot_tools"
export PATH="$E/depot_tools:$PATH"
mkdir -p "$E/chromium" && cd "$E/chromium"
cat >.gclient <<'GCLIENT'
solutions = [{
  "name": "src",
  "url": "https://chromium.googlesource.com/chromium/src.git",
  "managed": False,
  "custom_deps": {},
  # The official (release) build is profile-guided and needs Google's PGO profiles.
  "custom_vars": {"checkout_pgo_profiles": True},
}]
GCLIENT
if [ -d "$E/chromium/src/.git" ]; then
  # Existing shallow checkout: fetch only the target tag at depth 1 so gclient doesn't unshallow src.
  step "shallow-fetch src@$VER"
  git -C "$E/chromium/src" fetch --depth=1 --no-tags origin "refs/tags/$VER:refs/tags/$VER" >"$E/logs/gclient-sync.log" 2>&1
  git -C "$E/chromium/src" checkout -f "refs/tags/$VER" >>"$E/logs/gclient-sync.log" 2>&1
  # Our change to DevTools' frontend, a Git repository of its own, would stop gclient from updating it.
  git -C "$E/chromium/src/third_party/devtools-frontend/src" checkout -f >>"$E/logs/gclient-sync.log" 2>&1
  step "gclient sync DEPS + hooks for $VER"
  gclient sync --no-history -D -j 16 >>"$E/logs/gclient-sync.log" 2>&1 \
    && step "SYNC DONE: $(du -sh "$E/chromium/src" | cut -f1), $(cat "$E/chromium/src/chrome/VERSION" | tr '\n' ' ')" \
    || { step "SYNC FAILED (logs/gclient-sync.log)"; exit 1; }
else
  step "gclient sync src@$VER (no history, with hooks)"
  gclient sync --revision "src@refs/tags/$VER" --no-history -D -j 16 >"$E/logs/gclient-sync.log" 2>&1 \
    && step "SYNC DONE: $(du -sh "$E/chromium/src" | cut -f1), $(cat "$E/chromium/src/chrome/VERSION" | tr '\n' ' ')" \
    || { step "SYNC FAILED (logs/gclient-sync.log)"; exit 1; }
fi
# Reapply our patches (a sync resets the tree). Already-applied patches are skipped.
for p in "$E"/patches/*.patch; do
  [ -e "$p" ] || continue
  if git -C "$E/chromium/src" apply --reverse --check "$p" 2>/dev/null; then step "patch already applied: $(basename "$p")"
  elif git -C "$E/chromium/src" apply "$p"; then step "patch applied: $(basename "$p")"
  else step "PATCH FAILED: $(basename "$p")"; exit 1; fi
done
# Our ArcCore layer lives in this repo (arc/) and is linked into the tree as //arc.
ln -sfn ../../arc "$E/chromium/src/arc" && step "linked chromium/src/arc -> arc/"
