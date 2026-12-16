#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

INSTALL_APPLICATIONS=1
LAUNCH_AFTER=1

usage() {
  cat <<'EOF'
Usage: Scripts/install.sh [options]

One-command setup: checks prerequisites, downloads & compiles the Core ML model
(if needed), builds NanoFlow.app, installs it to /Applications/NanoFlow.app,
and launches it.

Options:
  --no-applications  Build dist/NanoFlow.app without copying to /Applications
  --no-launch        Do not automatically launch NanoFlow after installing
  -h, --help         Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --no-applications)
      INSTALL_APPLICATIONS=0
      shift
      ;;
    --no-launch)
      LAUNCH_AFTER=0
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

# 1. Verify prerequisites.
ARCH="$(uname -m)"
if [[ "$ARCH" != "arm64" ]]; then
  echo "Error: NanoFlow requires an Apple Silicon Mac (arm64); detected $ARCH." >&2
  exit 1
fi

if ! command -v swift >/dev/null 2>&1; then
  echo "Error: Swift toolchain not found. Install Xcode from the App Store and run:" >&2
  echo "  sudo xcode-select -s /Applications/Xcode.app/Contents/Developer" >&2
  exit 1
fi

if ! xcrun --find coremlcompiler >/dev/null 2>&1; then
  echo "Error: coremlcompiler not found. Full Xcode (not just Command Line Tools) is required to compile the Core ML model." >&2
  echo "Install Xcode and run:" >&2
  echo "  sudo xcode-select -s /Applications/Xcode.app/Contents/Developer" >&2
  exit 1
fi

if ! command -v python3 >/dev/null 2>&1; then
  echo "Error: python3 not found (needed during one-time model compilation)." >&2
  exit 1
fi

# 2. Download & compile Core ML model (idempotent; skips if already compiled).
echo "==> Step 1/3: Ensuring Core ML model is compiled..."
./Scripts/setup-model.sh

# 3. Ensure a stable copy of the compiled model exists in Application Support so future
#    app rebuilds hit Core ML's E5/ANE cache instead of triggering a ~45s ANE recompile.
APP_SUPPORT_MODEL_DIR="$HOME/Library/Application Support/NanoFlow/model"
if [[ ! -f "$APP_SUPPORT_MODEL_DIR/profile.txt" ]] && [[ -f "$REPO_ROOT/models/compiled-m5/profile.txt" ]]; then
  echo ""
  echo "==> Installing stable model cache to $APP_SUPPORT_MODEL_DIR..."
  mkdir -p "$APP_SUPPORT_MODEL_DIR"
  for item in profile.txt data compare LICENSE NOTICE notices; do
    if [[ -e "$REPO_ROOT/models/compiled-m5/$item" ]]; then
      cp -Rp "$REPO_ROOT/models/compiled-m5/$item" "$APP_SUPPORT_MODEL_DIR/$item"
    fi
  done
fi

# 3b. Ensure a persistent local signing certificate exists if the Mac has no Apple Developer cert,
#     so macOS preserves Accessibility and Microphone permissions across future `git pull && ./Scripts/install.sh`.
if [[ -z "${SIGN_IDENTITY:-}" ]]; then
  EXISTING_IDS="$(security find-identity -v -p codesigning 2>/dev/null || true)"
  if ! printf '%s\n' "$EXISTING_IDS" | grep -Eq '"(Developer ID Application:|Apple Development:|NanoFlow Local")'; then
    echo ""
    echo "==> No signing certificate found; creating one-time \"NanoFlow Local\" cert so macOS"
    echo "    keeps your Accessibility & Microphone permissions across future updates..."
    ./Scripts/setup-local-cert.sh || echo "Continuing with ad-hoc signing (you can re-run ./Scripts/setup-local-cert.sh later)."
  fi
fi

# 4. Build & codesign NanoFlow.app.
echo ""
echo "==> Step 2/3: Building and signing NanoFlow.app..."
./Scripts/build-app.sh

# 5. Install to /Applications (optional).
TARGET_APP="$REPO_ROOT/dist/NanoFlow.app"
if [[ "$INSTALL_APPLICATIONS" -eq 1 ]]; then
  echo ""
  echo "==> Step 3/3: Installing to /Applications/NanoFlow.app..."
  pkill -x NanoFlow 2>/dev/null || true
  sleep 0.3
  rm -rf "/Applications/NanoFlow.app"
  cp -Rp "$REPO_ROOT/dist/NanoFlow.app" "/Applications/NanoFlow.app"
  TARGET_APP="/Applications/NanoFlow.app"
else
  echo ""
  echo "==> Step 3/3: Built at $TARGET_APP"
fi

if [[ "$LAUNCH_AFTER" -eq 1 ]]; then
  echo "Launching $TARGET_APP..."
  open "$TARGET_APP"
fi

echo ""
echo "Done! NanoFlow is installed at: $TARGET_APP"
echo "Look for the waveform icon in your menu bar, then hold Right Option (⌥) to dictate."
