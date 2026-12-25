#!/usr/bin/env bash
# Build Tellio Server.app (universal binary: arm64 + x86_64)
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_NAME="Tellio Server"
EXEC_NAME="TellioServer"
APP="$ROOT/build/$APP_NAME.app"
SRC="$ROOT/Sources/TellioServer.swift"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

echo "==> Compiling arm64"
swiftc -O -target arm64-apple-macosx13.0 -o "$TMP/tellio-arm64" "$SRC"

echo "==> Compiling x86_64"
swiftc -O -target x86_64-apple-macosx13.0 -o "$TMP/tellio-x86_64" "$SRC"

echo "==> Creating universal binary"
lipo -create -output "$TMP/$EXEC_NAME" "$TMP/tellio-arm64" "$TMP/tellio-x86_64"

echo "==> Assembling bundle"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$TMP/$EXEC_NAME" "$APP/Contents/MacOS/$EXEC_NAME"
chmod +x "$APP/Contents/MacOS/$EXEC_NAME"
cp "$ROOT/Resources/Info.plist" "$APP/Contents/Info.plist"
cp "$ROOT/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"

echo "==> Ad-hoc signing"
codesign --force --deep --sign - "$APP"

echo "==> Done: $APP"
