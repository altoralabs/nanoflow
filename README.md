# NanoFlow

Lightweight, 100% local macOS dictation powered by [Whisper Notes' Core ML conversion](https://huggingface.co/whispernotes/cohere-transcribe-2-nano-coreml) of **Cohere Transcribe 2 Nano**.

NanoFlow runs as a quiet menu bar utility on Apple Silicon—no cloud APIs, no telemetry, and no background server processes.

## Features

- **Fast Core ML transcription**: Native Cohere Transcribe 2 Nano on Apple Neural Engine (~15–20× real-time) with `<|clean|>` filler-word removal enabled by default (toggleable in the menu bar).
- **Custom Vocabulary & Hot-Swap Dictionary (`⌘,`)**: Add names, proper nouns, and explicit spoken aliases (e.g. `al tora → Altora`, `my email → name@domain.com`), with automatic camelCase/compound and phonetic matching plus a live preview bar. Saved to `~/Library/Application Support/NanoFlow/vocabulary.json`.
- **Optional Smart Formatting (Apple Intelligence)**: On macOS 26+, toggle on-device `FoundationModels` post-processing for punctuation, lists, and vocabulary-aware proper-noun cleanup.
- **Ultra-low idle footprint**: Zero wakeups during normal typing (`.keyDown` tap stays disabled while idle), unused word-timestamp models skipped, lazy floating pill HUD, and automatic Core ML unload after 10 minutes idle with instant pre-warm on Right `⌥` press.

## Requirements

- Apple Silicon Mac (`arm64`)
- macOS 15 or later
- Xcode with Swift 6 and `coremlcompiler`
- Python 3.9+ (standard library only, used during one-time model compilation)

## Controls

| Gesture | Action |
| --- | --- |
| **Hold Right Option (`⌥`)** | Push-to-talk dictation; release to transcribe and paste into the active app |
| **Double-tap Right Option (`⌥⌥`)** | Hands-free locked dictation |
| **Tap Right Option (`⌥`)** *(while locked)* | Stop recording, transcribe, and paste |
| **`Esc`** *(while recording)* | Cancel recording without pasting |
| **Right Option + any key** | Auto-cancels dictation so normal `⌥` shortcuts still work |

## Quickstart

### One-Command Install (Recommended)

Clone the repo and run:

```sh
git clone https://github.com/altoralabs/nanoflow.git
cd nanoflow
./Scripts/install.sh
```

`install.sh` checks your Apple Silicon + Xcode prerequisites, downloads and compiles the Core ML model (first time only), sets up a persistent local signing certificate if needed, builds and signs `NanoFlow.app`, installs it into `/Applications/NanoFlow.app`, and launches it.

### Updating

```sh
git pull && ./Scripts/install.sh
```

- If your Mac does not have an Apple Developer certificate, `install.sh` automatically runs `./Scripts/setup-local-cert.sh` once to create and trust a self-signed `"NanoFlow Local"` code-signing certificate in your login keychain (macOS will ask for Touch ID / your login password once).
- **One-time migration from an older ad-hoc build:** After switching from an ad-hoc build to `"NanoFlow Local"`, open **System Settings → Privacy & Security → Accessibility**, select the old `NanoFlow` row, click the **`-`** button to remove it (don't just toggle it off and on), then re-enable Accessibility and Microphone once. Every future `git pull && ./Scripts/install.sh` will keep both permissions intact automatically.

### Manual Step-by-Step Build

1. **Download and compile the Core ML model** (one-time setup):

   ```sh
   ./Scripts/setup-model.sh
   ```

   Pass `--force` to recompile `models/compiled-m5`, or `--install` to also copy the compiled model into `~/Library/Application Support/NanoFlow/model`.

2. **Build and sign `dist/NanoFlow.app`**:

   ```sh
   ./Scripts/build-app.sh
   ```

   Optional flags & environment variables:
   - `--no-bundle-model` — omit the ~500 MB model from `NanoFlow.app` and load from `~/Library/Application Support/NanoFlow/model` instead
   - `--install-model` — copy compiled model assets into `~/Library/Application Support/NanoFlow/model`
   - `SIGN_IDENTITY="..."` — override the auto-detected signing identity (`Developer ID Application` → `Apple Development` → `NanoFlow Local` → ad-hoc `-`)

3. **Launch NanoFlow**:

   ```sh
   open dist/NanoFlow.app
   ```

### Packaging a Shareable `.dmg` for Others

To build a drag-and-drop `dist/NanoFlow-0.1.0-arm64.dmg` (with an `Applications` shortcut and `.sha256` checksum) that anyone on Apple Silicon can download without needing Xcode:

```sh
./Scripts/package-release.sh
```

## Permissions

NanoFlow needs two macOS permissions on first launch:

1. **Microphone** (`System Settings → Privacy & Security → Microphone`) — to capture audio locally while you hold or lock Right Option.
2. **Accessibility** (`System Settings → Privacy & Security → Accessibility`) — to listen for global Right Option key events and paste transcribed text into the focused app.

> **Note:** Signing with a persistent certificate keeps your Accessibility and Microphone permissions intact across rebuilds. `./Scripts/install.sh` automatically uses your `Developer ID Application` / `Apple Development` certificate if you have one, or creates a one-time local self-signed `"NanoFlow Local"` certificate via `./Scripts/setup-local-cert.sh` (no Apple Developer account required). Ad-hoc (`-`) builds change code hash on every compile and require re-granting permissions after each update.

## Credits & License Notices

- **Original model:** [Cohere Transcribe 2.0 Nano](https://huggingface.co/CohereLabs/cohere-transcribe-2.0-nano) by Cohere and Cohere Labs, licensed under the **Apache License 2.0**.
- **Core ML conversion & Swift runtime:** [Whisper Notes (`whispernotes/cohere-transcribe-2-nano-coreml`)](https://huggingface.co/whispernotes/cohere-transcribe-2-nano-coreml), Copyright 2026 Whisper Notes, licensed under the **Apache License 2.0**. Bundled verbatim with `LICENSE`, `NOTICE`, and `notices/` inside the compiled model resources (`vendor/nano-runtime/`).
- **Additional acknowledgments** (from Whisper Notes' `NOTICE`): [typealias](https://huggingface.co/typealias/cohere-transcribe-2.0-nano-CoreML) for stateful decoder/lookup inspiration and [SYMPHONICS](https://huggingface.co/symphonics/cohere-transcribe-2.0-nano-CoreML) for Swift alignment comparison references.

No endorsement by Cohere, Cohere Labs, or Whisper Notes is implied.
