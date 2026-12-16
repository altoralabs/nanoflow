#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

WEIGHTS_URL="https://huggingface.co/whispernotes/cohere-transcribe-2-nano-coreml/resolve/212777cb7025541cf20a715c95cfd022e6ad11d1/cohere-transcribe-2-nano-coreml.zip"
WEIGHTS_SHA256="978146f4df1c52f6ea76775f37abbeb07a6067a3c899604d73b495ec64ad60cd"
WEIGHTS_PATH="models/cohere-transcribe-2-nano-coreml.zip"

RUNTIME_URL="https://huggingface.co/whispernotes/cohere-transcribe-2-nano-coreml/resolve/main/nano-runtime.zip"
RUNTIME_SHA256_URL="https://huggingface.co/whispernotes/cohere-transcribe-2-nano-coreml/resolve/main/nano-runtime.zip.sha256"
RUNTIME_ZIP="models/nano-runtime.zip"
RUNTIME_SHA256_FILE="models/nano-runtime.zip.sha256"
RUNTIME_DIR="vendor/nano-runtime"

PROFILE="M5"
COMPILED_DIR="models/compiled-m5"
APP_SUPPORT_MODEL_DIR="$HOME/Library/Application Support/NanoFlow/model"

FORCE=0
INSTALL_MODEL=0

usage() {
  cat <<'EOF'
Usage: Scripts/setup-model.sh [options]

Downloads (if missing), verifies, and compiles the Core ML Cohere Transcribe 2 Nano
model for Apple Silicon using Whisper Notes' nano-runtime.

Options:
  --force     Rebuild models/compiled-m5 even if it already exists
  --install   Also copy compiled model assets to ~/Library/Application Support/NanoFlow/model
  -h, --help  Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --force)
      FORCE=1
      shift
      ;;
    --install)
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

sha256_file() {
  shasum -a 256 "$1" | awk '{print $1}'
}

verify_sha256() {
  local file="$1"
  local expected="$2"
  local actual
  actual="$(sha256_file "$file")"
  if [[ "$actual" != "$expected" ]]; then
    echo "SHA-256 mismatch for $file" >&2
    echo "  expected: $expected" >&2
    echo "  actual:   $actual" >&2
    return 1
  fi
}

download_file() {
  local url="$1"
  local dest="$2"
  local tmp="${dest}.part"
  mkdir -p "$(dirname "$dest")"
  rm -f "$tmp"
  echo "Downloading $(basename "$dest")..."
  curl -fL --retry 3 --retry-delay 2 --progress-bar "$url" -o "$tmp"
  mv "$tmp" "$dest"
}

copy_model_assets() {
  local src="$1"
  local dst="$2"
  rm -rf "$dst"
  mkdir -p "$dst"
  for item in profile.txt data compare LICENSE NOTICE notices; do
    if [[ -e "$src/$item" ]]; then
      cp -R "$src/$item" "$dst/$item"
    fi
  done
}

mkdir -p models vendor

# 1. Ensure Core ML weights archive exists and passes SHA-256 verification.
if [[ ! -f "$WEIGHTS_PATH" ]]; then
  download_file "$WEIGHTS_URL" "$WEIGHTS_PATH"
  if ! verify_sha256 "$WEIGHTS_PATH" "$WEIGHTS_SHA256"; then
    rm -f "$WEIGHTS_PATH"
    exit 1
  fi
  echo "Verified $WEIGHTS_PATH"
else
  echo "Found $WEIGHTS_PATH; verifying SHA-256..."
  verify_sha256 "$WEIGHTS_PATH" "$WEIGHTS_SHA256"
  echo "Verified $WEIGHTS_PATH"
fi

# 2. Ensure vendored Whisper Notes nano-runtime exists.
if [[ ! -f "$RUNTIME_DIR/prepare.py" ]]; then
  if [[ ! -f "$RUNTIME_SHA256_FILE" ]]; then
    download_file "$RUNTIME_SHA256_URL" "$RUNTIME_SHA256_FILE"
  fi
  EXPECTED_RUNTIME_SHA256="$(awk '{print $1}' "$RUNTIME_SHA256_FILE")"

  if [[ ! -f "$RUNTIME_ZIP" ]]; then
    download_file "$RUNTIME_URL" "$RUNTIME_ZIP"
  fi
  if ! verify_sha256 "$RUNTIME_ZIP" "$EXPECTED_RUNTIME_SHA256"; then
    rm -f "$RUNTIME_ZIP"
    exit 1
  fi
  echo "Verified $RUNTIME_ZIP"

  echo "Unpacking $RUNTIME_ZIP into $RUNTIME_DIR..."
  TMP_UNPACK="$(mktemp -d "${TMPDIR:-/tmp}/nano-runtime.XXXXXX")"
  trap 'rm -rf "$TMP_UNPACK"' EXIT
  unzip -q "$RUNTIME_ZIP" -d "$TMP_UNPACK"

  rm -rf "$RUNTIME_DIR"
  if [[ -f "$TMP_UNPACK/prepare.py" ]]; then
    mv "$TMP_UNPACK" "$RUNTIME_DIR"
  else
    TOP_DIR="$(find "$TMP_UNPACK" -mindepth 1 -maxdepth 2 -name prepare.py -print -quit | xargs -I{} dirname "{}")"
    if [[ -z "$TOP_DIR" ]]; then
      echo "Could not locate prepare.py inside $RUNTIME_ZIP" >&2
      exit 1
    fi
    mv "$TOP_DIR" "$RUNTIME_DIR"
    rm -rf "$TMP_UNPACK"
  fi
  trap - EXIT
  echo "Installed $RUNTIME_DIR"
else
  echo "Found $RUNTIME_DIR/prepare.py"
fi

# 3. Compile Core ML models for Apple Silicon (M5 profile).
if [[ "$FORCE" -eq 1 && -e "$COMPILED_DIR" ]]; then
  echo "Removing existing $COMPILED_DIR (--force)..."
  rm -rf "$COMPILED_DIR"
fi

if [[ ! -f "$COMPILED_DIR/profile.txt" ]]; then
  if [[ -e "$COMPILED_DIR" ]]; then
    echo "Removing incomplete $COMPILED_DIR..."
    rm -rf "$COMPILED_DIR"
  fi
  echo "Compiling Core ML model ($PROFILE profile) into $COMPILED_DIR..."
  python3 -ISB "$RUNTIME_DIR/prepare.py" build "$COMPILED_DIR" \
    --profile "$PROFILE" \
    --weights "$WEIGHTS_PATH"
else
  echo "Compiled model already present at $COMPILED_DIR (pass --force to rebuild)."
fi

# 4. Optionally copy compiled model assets to Application Support.
if [[ "$INSTALL_MODEL" -eq 1 ]]; then
  echo "Installing compiled model assets to $APP_SUPPORT_MODEL_DIR..."
  copy_model_assets "$COMPILED_DIR" "$APP_SUPPORT_MODEL_DIR"
  echo "Installed model to $APP_SUPPORT_MODEL_DIR"
fi

echo ""
echo "Model setup complete: $COMPILED_DIR"
echo "Next step: ./Scripts/build-app.sh"
