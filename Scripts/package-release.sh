#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

APP_NAME="NanoFlow"
APP_BUNDLE="dist/${APP_NAME}.app"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Resources/Info.plist 2>/dev/null || echo '0.1.0')"
DMG_NAME="${APP_NAME}-${VERSION}-arm64.dmg"
DMG_PATH="dist/${DMG_NAME}"
SHA_PATH="${DMG_PATH}.sha256"

REBUILD=1
if [[ "${1:-}" == "--skip-build" ]]; then
  REBUILD=0
fi

if [[ "$REBUILD" -eq 1 ]]; then
  if [[ ! -f "models/compiled-m5/profile.txt" ]]; then
    ./Scripts/setup-model.sh
  fi
  ./Scripts/build-app.sh
fi

if [[ ! -d "$APP_BUNDLE" ]]; then
  echo "Error: $APP_BUNDLE not found. Run ./Scripts/build-app.sh first." >&2
  exit 1
fi

STAGE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/nanoflow-dmg.XXXXXX")"
trap 'rm -rf "$STAGE_DIR"' EXIT

echo "Staging $APP_BUNDLE for DMG..."
cp -R "$APP_BUNDLE" "$STAGE_DIR/${APP_NAME}.app"
ln -s /Applications "$STAGE_DIR/Applications"

rm -f "$DMG_PATH" "$SHA_PATH"
echo "Creating $DMG_PATH..."
hdiutil create \
  -volname "$APP_NAME" \
  -srcfolder "$STAGE_DIR" \
  -ov \
  -format UDZO \
  "$DMG_PATH" >/dev/null

(cd dist && shasum -a 256 "$DMG_NAME" > "$(basename "$SHA_PATH")")

echo ""
echo "Packaged release DMG:"
echo "  $REPO_ROOT/$DMG_PATH"
echo "  $REPO_ROOT/$SHA_PATH"
echo ""
echo "To publish to GitHub Releases:"
echo "  gh release create v${VERSION} \"$DMG_PATH\" \"$SHA_PATH\" --title \"NanoFlow v${VERSION}\" --notes \"Apple Silicon macOS dictation powered by Core ML Cohere Transcribe 2 Nano\""
