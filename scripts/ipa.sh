#!/bin/sh
# Builds an unsigned Release IPA for signing elsewhere (the signer's profile supplies the entitlements: push
# notifications for com.thm.orcaios, the widget extension com.thm.orcaios.widgets, and for the usage widget one app group,
# of any name, on both).
# Usage: scripts/ipa.sh [output.ipa]
set -eu
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
root="$(cd "$(dirname "$0")/.." && pwd)"
out="${1:-$root/.build/Orca-unsigned.ipa}"
derived="$root/.build/DerivedData-release"
cd "$root"
# The tests as shipped code runs them: the optimizer has broken what passes in a debug build. ORCA_TESTED says
# they ran elsewhere, as on CI, where another machine runs them meanwhile.
if [ -z "${ORCA_TESTED:-}" ]; then
  tests="$(mktemp)"
  if ! swift test --package-path packages/OrcaCore -c release -Xswiftc -enable-testing --scratch-path "$root/.build/release-tests" > "$tests" 2>&1; then
    grep -E "error:|✘" "$tests" | head -20
    exit 1
  fi
  rm -f "$tests"
fi
xcodegen --quiet
# About names the commit, to tell one build of a version from another.
commit="${ORCA_COMMIT:-$(git rev-parse --short HEAD 2>/dev/null || true)}"
log="$(mktemp)"
if ! xcodebuild -project Orca.xcodeproj -scheme Orca -configuration Release -destination 'generic/platform=iOS' \
  -derivedDataPath "$derived" CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY= ORCA_COMMIT="$commit" build > "$log" 2>&1; then
  grep -E "error: |BUILD FAILED" "$log" | sort -u
  exit 1
fi
rm -f "$log"
app="$derived/Build/Products/Release-iphoneos/Orca.app"
# A failed build can still leave a bundle with resources in it; only a bundle with the app in it ships.
[ -x "$app/Orca" ] || { echo "no executable in $app" >&2; exit 1; }
stage="$(mktemp -d)"
mkdir -p "$stage/Payload"
cp -R "$app" "$stage/Payload/"
shipped="$stage/Payload/Orca.app"
# Symbols are a third of the executable and only crash reports need them: they stay here, by commit.
symbols="$root/.build/symbols/${commit:-unknown}"
rm -rf "$symbols"
mkdir -p "$symbols"
for binary in "$shipped/Orca" "$shipped"/PlugIns/*.appex/*; do
  file -b "$binary" | grep -q '^Mach-O' || continue
  dsym="$derived/Build/Products/Release-iphoneos/$(basename "$(dirname "$binary")").dSYM"
  [ -d "$dsym" ] || { echo "no symbols at $dsym" >&2; exit 1; }
  [ "$(dwarfdump --uuid "$binary" | cut -d' ' -f2)" = "$(dwarfdump --uuid "$dsym" | cut -d' ' -f2)" ] || {
    echo "$dsym belongs to another build" >&2
    exit 1
  }
  cp -R "$dsym" "$symbols/"
  strip -rSTx "$binary"
done
# SwiftMath brings twelve math fonts, and formulas are only drawn in its default one.
fonts="$shipped/SwiftMath_SwiftMath.bundle/mathFonts.bundle"
[ -f "$fonts/latinmodern-math.otf" ] || { echo "no math font in $fonts" >&2; exit 1; }
find "$fonts" -type f \( -name '*.otf' -o -name '*.plist' -o -name '*.py' \) \
  ! -name 'latinmodern-math.*' ! -name Info.plist -delete
mkdir -p "$(dirname "$out")"
rm -f "$out"
(cd "$stage" && zip -9qry "$out" Payload)
rm -rf "$stage"
echo "$out"
