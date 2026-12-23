#!/bin/bash
# Packages the release engine for a GitHub release: chromium/src/out/Release's ArcCore.framework with local
# symbols stripped (exports unchanged), plus Chromium's license and third-party credits.
#   ./package-release.sh v0.2.3@159.0.8154.113   -> dist/ArcCore-<chromium>-arm64.zip and its .sha256
# The tag is the ArcMod version this engine ships with, @ the Chromium it's built on, so the two never drift.
# ARC_ENGINE_FRAMEWORK and ARC_ENGINE_CREDITS take them from another build, such as an official one built elsewhere.
set -euo pipefail
E="$(cd "$(dirname "$0")" && pwd)"
TAG="${1:?usage: ./package-release.sh <tag>}"
SRC="$E/chromium/src"
FRAMEWORK="${ARC_ENGINE_FRAMEWORK:-$SRC/out/Release/Chromium.app/Contents/Frameworks/ArcCore.framework}"
CREDITS="${ARC_ENGINE_CREDITS:-$SRC/out/Release/gen/components/resources/about_credits.html}"
CHROMIUM="$(sed -n 's/^MAJOR=//p;s/^MINOR=//p;s/^BUILD=//p;s/^PATCH=//p' "$SRC/chrome/VERSION" | paste -sd. -)"
[[ "$TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+@(.+)$ ]] && [ "${BASH_REMATCH[1]}" = "$CHROMIUM" ] \
  || { echo "tag $TAG must be v<ArcMod version>@$CHROMIUM"; exit 1; }
[ -d "$FRAMEWORK" ] || { echo "missing $FRAMEWORK (build out/Release first)"; exit 1; }
[ -z "$(git -C "$E" status --porcelain --untracked-files=no)" ] || { echo "commit your changes first: the release must match a commit"; exit 1; }
python3 "$E/tests/recorder/callbacks.py" || { echo "the engine no longer calls something that Arc's app needs (above)"; exit 1; }

STAGE="$E/dist/stage-$TAG"
ZIP="$E/dist/ArcCore-$CHROMIUM-arm64.zip"
rm -rf "$STAGE" "$ZIP" "$ZIP.sha256"
mkdir -p "$STAGE"
cp -R "$FRAMEWORK" "$STAGE/ArcCore.framework"
BINARY="$STAGE/ArcCore.framework/Versions/A/ArcCore"
# Arc's menu items that act on a page: the selectors its MainMenu.nib sends and Arc's own engine implements on the page's
# view. A missing one greys out that item on every page.
METHODS="$(dyld_info -objc "$BINARY")"
for method in "RenderWidgetHostViewCocoa "{undo,redo,cut,paste,pasteAsPlainText,selectAll}: \
  "RenderWidgetHostViewCocoa "{uppercaseWord,lowercaseWord,capitalizeWord,startSpeaking,stopSpeaking}: \
  "RenderWidgetHostViewCocoa "{orderFrontSubstitutionsPanel,toggleAutomatic{Dash,Quote}Substitution,toggleAutomaticTextReplacement}: \
  "ChromeRenderWidgetHostViewMacDelegate "{checkSpelling,showGuessPanel,toggleContinuousSpellChecking}:; do
  [[ "$METHODS" == *"-[$method]"* ]] || { echo "Arc's menu needs -[$method] and this engine doesn't have it"; exit 1; }
done
before="$(nm -gU -arch arm64 "$BINARY" | awk '{print $3}' | sort | shasum -a 256)"
strip -x "$BINARY"
after="$(nm -gU -arch arm64 "$BINARY" | awk '{print $3}' | sort | shasum -a 256)"
[ "$before" = "$after" ] || { echo "strip changed the exported symbols"; exit 1; }
cp "$SRC/LICENSE" "$STAGE/LICENSE.chromium"
[ "$(wc -c < "$CREDITS")" -gt 100000 ] || { echo "$CREDITS is too small to be Chromium's credits"; exit 1; }
cp "$CREDITS" "$STAGE/CREDITS.html"
# Code from other projects in this repository. Inside the framework too, so that apps built with it carry the notices.
cp "$E/THIRD_PARTY_NOTICES.md" "$STAGE/THIRD_PARTY_NOTICES.md"
cp "$E/THIRD_PARTY_NOTICES.md" "$STAGE/ArcCore.framework/Versions/A/Resources/THIRD_PARTY_NOTICES.md"
cat > "$STAGE/README.txt" <<EOF
Arc Engine $TAG: Arc's ArcCore.framework rebuilt from Chromium $CHROMIUM (arm64).
Source: https://github.com/CryogenicPlanet/arc-engine/tree/$TAG (commit $(git -C "$E" rev-parse HEAD))
Use it with ArcMod: bun tools/build-mod.ts --engine release
Chromium's license is in LICENSE.chromium, its third-party notices are in CREDITS.html, and Arc Engine's own are in
THIRD_PARTY_NOTICES.md.
EOF
(cd "$STAGE" && ditto -c -k --sequesterRsrc . "$ZIP")
(cd "$E/dist" && shasum -a 256 "$(basename "$ZIP")" > "$(basename "$ZIP").sha256")
rm -rf "$STAGE"
du -h "$ZIP"
cat "$ZIP.sha256"
