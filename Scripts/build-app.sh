#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

APP_NAME="NanoFlow"
DIST_DIR="dist"
APP_BUNDLE="$DIST_DIR/${APP_NAME}.app"
COMPILED_MODEL_DIR="models/compiled-m5"
APP_SUPPORT_MODEL_DIR="$HOME/Library/Application Support/NanoFlow/model"

BUNDLE_MODEL=1
INSTALL_MODEL=0

usage() {
  cat <<'EOF'
Usage: Scripts/build-app.sh [options]

Builds NanoFlow in release mode, packages dist/NanoFlow.app, and codesigns it.

Options:
  --no-bundle-model  Do not embed the compiled model inside NanoFlow.app
                     (NanoFlow will load ~/Library/Application Support/NanoFlow/model)
  --install-model    Copy compiled model assets to ~/Library/Application Support/NanoFlow/model
  -h, --help         Show this help message

Environment:
  SIGN_IDENTITY      Override codesigning identity (default: auto-detect Developer ID
                     Application, then Apple Development, then ad-hoc "-")
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --no-bundle-model)
      BUNDLE_MODEL=0
      shift
      ;;
    --install-model)
      INSTALL_MODEL=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

copy_model_assets() {
  local src="$1"
  local dst="$2"
  rm -rf "$dst"
  mkdir -p "$dst"
  for item in profile.txt data compare LICENSE NOTICE notices; do
    if [[ -e "$src/$item" ]]; then
      # Preserve timestamps (-p) so Core ML's E5/ANE cache stays valid across rebuilds.
      cp -Rp "$src/$item" "$dst/$item"
    fi
  done
}

detect_sign_identity() {
  if [[ -n "${SIGN_IDENTITY:-}" ]]; then
    printf '%s\n' "$SIGN_IDENTITY"
    return 0
  fi

  local identities line hash
  identities="$(security find-identity -v -p codesigning 2>/dev/null || true)"

  line="$(printf '%s\n' "$identities" | grep '"Developer ID Application:' | head -n 1 || true)"
  if [[ -z "$line" ]]; then
    line="$(printf '%s\n' "$identities" | grep '"Apple Development:' | head -n 1 || true)"
  fi
  if [[ -z "$line" ]]; then
    line="$(printf '%s\n' "$identities" | grep '"NanoFlow Local"' | head -n 1 || true)"
  fi

  if [[ -n "$line" ]]; then
    hash="$(printf '%s\n' "$line" | awk '{print $2}')"
    if [[ -n "$hash" ]]; then
      printf '%s\n' "$hash"
      return 0
    fi
  fi

  printf '%s\n' "-"
}

is_apple_issued_identity() {
  local identity="$1"
  local identities
  identities="$(security find-identity -v -p codesigning 2>/dev/null || true)"
  printf '%s\n' "$identities" | grep -F "$identity" | grep -Eq '"(Developer ID Application|Apple Development):'
}

# 1. Build release binary.
echo "Building $APP_NAME (release)..."
swift build -c release

BINARY_PATH=".build/release/$APP_NAME"
if [[ ! -x "$BINARY_PATH" ]]; then
  BIN_DIR="$(swift build -c release --show-bin-path)"
  BINARY_PATH="$BIN_DIR/$APP_NAME"
fi

if [[ ! -x "$BINARY_PATH" ]]; then
  echo "Release binary not found at $BINARY_PATH" >&2
  exit 1
fi

# 2. Assemble .app bundle.
echo "Packaging $APP_BUNDLE..."
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"

cp "$BINARY_PATH" "$APP_BUNDLE/Contents/MacOS/$APP_NAME"
chmod +x "$APP_BUNDLE/Contents/MacOS/$APP_NAME"
cp "Resources/Info.plist" "$APP_BUNDLE/Contents/Info.plist"

# SwiftPM stamps LC_BUILD_VERSION sdk=15.0 even when compiling against newer macOS SDKs,
# which forces macOS 26+ into Sequoia compatibility mode (disabling Liquid Glass).
# Stamp the active Xcode SDK version so macOS 26+ renders native Liquid Glass UI.
SDK_VER="$(xcrun --show-sdk-version 2>/dev/null || true)"
if [[ -n "$SDK_VER" ]] && command -v vtool >/dev/null 2>&1; then
  vtool -set-build-version macos 15.0 "$SDK_VER" -replace \
    -output "$APP_BUNDLE/Contents/MacOS/$APP_NAME" \
    "$APP_BUNDLE/Contents/MacOS/$APP_NAME"
fi

if [[ "$BUNDLE_MODEL" -eq 1 ]]; then
  if [[ -f "$COMPILED_MODEL_DIR/profile.txt" ]]; then
    echo "Bundling compiled model from $COMPILED_MODEL_DIR..."
    copy_model_assets "$COMPILED_MODEL_DIR" "$APP_BUNDLE/Contents/Resources/model"
  else
    echo "Note: $COMPILED_MODEL_DIR not found; skipping bundled model (run ./Scripts/setup-model.sh first)."
  fi
else
  echo "Skipping bundled model (--no-bundle-model); NanoFlow will use $APP_SUPPORT_MODEL_DIR."
fi

if [[ "$INSTALL_MODEL" -eq 1 ]]; then
  if [[ -f "$COMPILED_MODEL_DIR/profile.txt" ]]; then
    echo "Installing compiled model to $APP_SUPPORT_MODEL_DIR..."
    copy_model_assets "$COMPILED_MODEL_DIR" "$APP_SUPPORT_MODEL_DIR"
  else
    echo "Error: --install-model requested, but $COMPILED_MODEL_DIR/profile.txt does not exist." >&2
    echo "Run ./Scripts/setup-model.sh first." >&2
    exit 1
  fi
fi

# 3. Codesign .app bundle.
IDENTITY="$(detect_sign_identity)"
ENTITLEMENTS="Resources/NanoFlow.entitlements"
if [[ "$IDENTITY" == "-" ]]; then
  echo "Signing $APP_BUNDLE with ad-hoc identity (-)..."
  codesign --force --deep --entitlements "$ENTITLEMENTS" --sign - "$APP_BUNDLE"
elif is_apple_issued_identity "$IDENTITY"; then
  echo "Signing $APP_BUNDLE with Apple identity $IDENTITY (hardened runtime)..."
  codesign --force --deep --options runtime --entitlements "$ENTITLEMENTS" --sign "$IDENTITY" "$APP_BUNDLE"
else
  echo "Signing $APP_BUNDLE with local identity $IDENTITY (persistent permissions)..."
  codesign --force --deep --timestamp=none --entitlements "$ENTITLEMENTS" --sign "$IDENTITY" "$APP_BUNDLE"
fi

codesign --verify --deep --strict "$APP_BUNDLE"

echo ""
echo "Built: $REPO_ROOT/$APP_BUNDLE"
if [[ "$IDENTITY" == "-" ]]; then
  echo "Tip: Run ./Scripts/setup-local-cert.sh once so macOS preserves Accessibility &"
  echo "     Microphone permissions across rebuilds (no Apple Developer account needed)."
fi
echo "Launch with: open $APP_BUNDLE"
