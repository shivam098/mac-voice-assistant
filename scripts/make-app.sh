#!/usr/bin/env bash
# Builds Voice Assistant.app, a universal (Apple silicon and Intel) release build signed ad hoc, and
# VoiceAssistant-<version>.dmg with the app and a link to Applications, both in dist/. The app's Contents/Resources has
# the licenses of what's linked in: THIRD-PARTY-NOTICES.md and the speech engines' notices, plus the Live avatar's
# sidecar script and Emma's images. Needs a Mac with Xcode.
#
#   [CODESIGN_IDENTITY=<name>] scripts/make-app.sh [version]
#
# The version is a number such as 0.1.0: by default the latest v* tag's, else 0.1.0. An ad-hoc signature is enough to
# test on a Mac: the first time, try to open the app, then choose System Settings › Privacy & Security › Open Anyway.
# A normal install needs Developer ID signing and notarization (docs/design.md, phase 6).
#
# macOS gives permissions (Accessibility, Input Monitoring, the microphone) to the app's signature, and an ad-hoc one
# changes with every build. CODESIGN_IDENTITY names a code-signing certificate in the keychain to sign with instead,
# such as a local one made on this Mac (docs/testing.md, "Each new test build"): builds signed with the same one keep
# the permissions. Releases stay ad hoc.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"

identity="${CODESIGN_IDENTITY:--}"
signer="ad hoc"
if [[ "$identity" != "-" ]]; then
  signer="$identity"
fi

version="${1:-}"
if [[ -z "$version" ]]; then
  version="$(git describe --tags --abbrev=0 --match 'v[0-9]*' 2>/dev/null || true)"
  version="${version#v}"
fi
version="${version:-0.1.0}"
if [[ ! "$version" =~ ^[0-9]+(\.[0-9]+){0,2}$ ]]; then
  echo "error: the version must be a number such as 0.1.0, not '$version'" >&2
  exit 1
fi

name="Voice Assistant"
executable="VoiceAssistant"
dist="$root/dist"
app="$dist/$name.app"
dmg="$dist/$executable-$version.dmg"
work="$root/.build/make-app"
volume="$work/volume"
rm -rf "$app" "$dmg" "$work"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$work"

# The icon set, the image's staging folder and its mount point go, whether or not the build gets that far.
cleanup() {
  if [[ -d "$volume" ]]; then
    hdiutil detach "$volume" -quiet 2>/dev/null || true
  fi
  rm -rf "$work" || true
}
trap cleanup EXIT

echo "== Building $name $version for arm64 and x86_64"
# Multi-architecture builds use Xcode's build system, which can lose binary-target library search paths (on Xcode 26.6,
# "library not found for -lCSherpaOnnx": thumbfree-mac #14). So each architecture is built with SwiftPM's own build
# system, and lipo joins them: the same fix as thumbfree-mac #15.
for arch in arm64 x86_64; do
  swift build --build-system native -c release --arch "$arch" --product "$executable"
done
binary="$work/$executable"
lipo -create \
  "$(swift build --build-system native -c release --arch arm64 --show-bin-path)/$executable" \
  "$(swift build --build-system native -c release --arch x86_64 --show-bin-path)/$executable" \
  -output "$binary"
# One architecture per check: newer lipo takes exactly one after -verify_arch.
for arch in arm64 x86_64; do lipo "$binary" -verify_arch "$arch"; done
echo "Architectures: $(lipo -archs "$binary")"

# The bundle identifier is the app's own (VoiceAssistantApp.bundleIdentifier), which ThumbFree for Mac looks for.
identifier="$("$binary" --bundle-identifier)"
if [[ ! "$identifier" =~ ^[A-Za-z0-9.-]+$ ]]; then
  echo "error: $executable --bundle-identifier printed '$identifier'" >&2
  exit 1
fi
echo "Bundle identifier: $identifier"

# The app carries no libraries of its own (the speech engines are linked in statically), so a binary may link only the
# system's. Prints what it links.
check_links() {
  local libraries
  libraries="$(otool -L "$1" | awk '/^\t/ { print $1 }' | sort -u)"
  echo "$1 links:"
  echo "$libraries" | sed 's/^/  /'
  if grep -vE '^(/usr/lib/|/System/Library/)' <<<"$libraries"; then
    echo "error: $executable links the libraries above, which the app doesn't carry" >&2
    exit 1
  fi
}
check_links "$binary"

echo "== Assembling $name.app"
cp "$binary" "$app/Contents/MacOS/$executable"

cat >"$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>en</string>
	<key>CFBundleDisplayName</key>
	<string>$name</string>
	<key>CFBundleExecutable</key>
	<string>$executable</string>
	<key>CFBundleIconFile</key>
	<string>AppIcon</string>
	<key>CFBundleIdentifier</key>
	<string>$identifier</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>$name</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleShortVersionString</key>
	<string>$version</string>
	<key>CFBundleVersion</key>
	<string>$version</string>
	<key>LSMinimumSystemVersion</key>
	<string>13.0</string>
	<key>LSUIElement</key>
	<true/>
	<key>NSHighResolutionCapable</key>
	<true/>
	<key>NSMicrophoneUsageDescription</key>
	<string>Voice Assistant listens for “Hey Jarvis”, live avatar conversations, and your dictation on this Mac.</string>
	<key>NSSpeechRecognitionUsageDescription</key>
	<string>Voice Assistant uses on-device speech recognition as a fallback while local speech models load.</string>
	<key>NSAppleEventsUsageDescription</key>
	<string>Voice Assistant asks Safari which tabs are open, so it can switch to the one you name.</string>
</dict>
</plist>
PLIST
plutil -lint "$app/Contents/Info.plist"

# The 1024-pixel Mac beacon (scripts/render-logo.swift), at every Finder and Retina size.
iconset="$work/AppIcon.iconset"
mkdir -p "$iconset"
for size in 16 32 128 256 512; do
  sips -z "$size" "$size" assets/logo.png --out "$iconset/icon_${size}x${size}.png" >/dev/null
  sips -z $((size * 2)) $((size * 2)) assets/logo.png --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil --convert icns --output "$app/Contents/Resources/AppIcon.icns" "$iconset"

# The licenses of what's linked in: the repository's list, and each speech engine's notice, which SwiftPM unpacks from
# the engine's zip (thumbfree-mac's binary targets) next to its xcframework (.build/artifacts/<package>/<engine>/).
cp THIRD-PARTY-NOTICES.md "$app/Contents/Resources/"
cp scripts/vibevoice_sidecar.py "$app/Contents/Resources/"
chmod +x "$app/Contents/Resources/vibevoice_sidecar.py"
# Emma, the Live avatar's photorealistic face: her portrait, LivePortrait viseme atlas and optical-flow atlas.
cp assets/avatar/avatar-emma.png assets/avatar/avatar-emma-visemes.webp assets/avatar/avatar-emma-flow.png \
  "$app/Contents/Resources/"
for engine in CSherpaOnnx CWhisper; do
  notice="$(find "$root/.build/artifacts" -path "*/$engine/$engine-NOTICE.txt" 2>/dev/null || true)"
  if [[ -z "$notice" || "$notice" == *$'\n'* ]]; then
    echo "error: expected one $engine-NOTICE.txt in .build/artifacts, unpacked from $engine.xcframework.zip, but" \
      "found ${notice:-none}" >&2
    exit 1
  fi
  cp "$notice" "$app/Contents/Resources/"
done
echo "Notices: $(cd "$app/Contents/Resources" && ls -- *NOTICE* | tr '\n' ' ')"

echo "== Signing ($signer)"
codesign --force --sign "$identity" "$app"
codesign --verify --deep --strict --verbose=2 "$app"
signature="$(codesign --display --verbose=2 "$app" 2>&1)"
echo "$signature" | grep -E '^(Identifier|Format|Signature|Authority)=' || true
if [[ "$identity" == "-" ]]; then
  if ! grep -q '^Signature=adhoc' <<<"$signature"; then
    echo "error: $name.app isn't signed ad hoc" >&2
    exit 1
  fi
elif ! grep -qxF "Authority=$identity" <<<"$signature"; then
  echo "error: $name.app isn't signed by $identity" >&2
  exit 1
fi
if ! grep -qx "Identifier=$identifier" <<<"$signature"; then
  echo "error: $name.app isn't signed as $identifier" >&2
  exit 1
fi

echo "== Making $(basename "$dmg")"
staging="$work/dmg"
mkdir -p "$staging"
ditto "$app" "$staging/$name.app"
ln -s /Applications "$staging/Applications"
# hdiutil sometimes finds the image busy on CI runners: it gets three tries.
for attempt in 1 2 3; do
  if hdiutil create -volname "$name" -srcfolder "$staging" -fs HFS+ -format UDZO -ov "$dmg"; then
    break
  fi
  if ((attempt == 3)); then
    echo "error: hdiutil couldn't make the disk image" >&2
    exit 1
  fi
  echo "hdiutil failed; trying again" >&2
  sleep 5
done
hdiutil verify "$dmg"

# The app in the image is signed too, links only the system's libraries and has the notices.
mkdir -p "$volume"
hdiutil attach -nobrowse -readonly -mountpoint "$volume" "$dmg" >/dev/null
codesign --verify --deep --strict "$volume/$name.app"
test -L "$volume/Applications"
check_links "$volume/$name.app/Contents/MacOS/$executable"
for file in THIRD-PARTY-NOTICES.md CSherpaOnnx-NOTICE.txt CWhisper-NOTICE.txt AppIcon.icns vibevoice_sidecar.py \
  avatar-emma.png avatar-emma-visemes.webp avatar-emma-flow.png; do
  if [[ ! -s "$volume/$name.app/Contents/Resources/$file" ]]; then
    echo "error: the app in the image has no Contents/Resources/$file" >&2
    exit 1
  fi
done
hdiutil detach "$volume" >/dev/null

echo "== Done"
plutil -p "$app/Contents/Info.plist"
ls -l "$dmg"
shasum -a 256 "$dmg"
