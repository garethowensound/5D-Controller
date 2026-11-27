#!/usr/bin/env bash
# Build GOS 5D Controller (menu-bar app) and ocaprobe (Terminal check of an amplifier's OCA connection).
#   scripts/build.sh            release build → dist/GOS 5D Controller.app, dist/ocaprobe
#   scripts/build.sh debug      debug build
# Builds call swiftc directly (as GOS SFX Library does); build products go to ~/Library/Caches so they never sync
# through Dropbox.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CFG="${1:-release}"
OUT="${OUT:-$HOME/Library/Caches/GOS5DController-build}/$CFG"
mkdir -p "$OUT"
TARGET="$(uname -m)-apple-macosx14.2"     # Core Audio process taps arrived in macOS 14.2
OPT=(-O); [ "$CFG" = debug ] && OPT=(-Onone -g)
FLAGS=(-target "$TARGET" -swift-version 5 "${OPT[@]}")

echo "Compiling ocaprobe ($CFG)…"
swiftc "${FLAGS[@]}" -o "$OUT/ocaprobe" "$ROOT/Sources/App/OCAClient.swift" "$ROOT/Sources/Probe/main.swift"

echo "Compiling app ($CFG)…"
SRCS=(); while IFS= read -r f; do SRCS+=("$f"); done < <(find "$ROOT/Sources/App" -name '*.swift' | sort)
swiftc "${FLAGS[@]}" -parse-as-library -o "$OUT/GOS5DController" "${SRCS[@]}"

APP="$ROOT/dist/GOS 5D Controller.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$OUT/GOS5DController" "$APP/Contents/MacOS/GOS 5D Controller"
cp "$ROOT/Resources/Info.plist" "$APP/Contents/Info.plist"
cp "$ROOT/Resources/AppIcon.icns" "$ROOT/Resources/gos-logo.png" "$APP/Contents/Resources/"
cp "$OUT/ocaprobe" "$ROOT/dist/ocaprobe"

# Sign with a fixed identity so macOS remembers the audio-recording permission across rebuilds (an ad-hoc
# signature changes every build and macOS asks again): $GOS_SIGN_IDENTITY, else a "Developer ID Application"
# certificate in the keychain, else ad-hoc.
IDENTITY="${GOS_SIGN_IDENTITY:-}"
RUNTIME=()
if [ -z "$IDENTITY" ]; then
    IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | grep -o '"Developer ID Application: [^"]*"' | head -1 | tr -d '"' || true)"
    [ -n "$IDENTITY" ] && RUNTIME=(--options runtime)
fi
if ! codesign --force ${RUNTIME[@]+"${RUNTIME[@]}"} --entitlements "$ROOT/Resources/entitlements.plist" --sign "${IDENTITY:--}" "$APP" 2>/dev/null; then
    echo "Signing with \"$IDENTITY\" failed; signing ad-hoc." >&2
    IDENTITY=""
    codesign --force --sign - "$APP"
fi
codesign --force --sign - "$ROOT/dist/ocaprobe" 2>/dev/null || true
echo "Signed with: ${IDENTITY:-ad-hoc}"
echo "Built: $APP"
echo "       $ROOT/dist/ocaprobe"
