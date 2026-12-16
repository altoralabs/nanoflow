# NanoFlow Agent Guide

## Updating & Installing NanoFlow

To update and reinstall NanoFlow into `/Applications/NanoFlow.app`, run:

```sh
git pull && ./Scripts/install.sh
```

Do **not** override signing with ad-hoc (`SIGN_IDENTITY=-`), as ad-hoc builds change `cdhash` on every compile and force macOS to invalidate Accessibility and Microphone permissions on every update.

## Persistent Code Signing & Permissions (Important for Users Without an Apple Developer Account)

`Scripts/build-app.sh` selects a signing identity in this order:
1. `SIGN_IDENTITY` env var (if set)
2. `Developer ID Application:` (Apple-issued)
3. `Apple Development:` (Apple-issued)
4. `"NanoFlow Local"` (persistent local self-signed Code Signing cert in the user's login keychain)
5. Ad-hoc `-` fallback

When running `./Scripts/install.sh` on a Mac that has **no** Apple Developer cert and **no** `"NanoFlow Local"` cert yet:
1. `install.sh` will automatically run `./Scripts/setup-local-cert.sh` once.
2. **Tell the user to approve the one-time macOS Touch ID / login password prompt** triggered by `security add-trusted-cert` (it trusts `"NanoFlow Local"` for Code Signing only so future builds keep the same code-signing identity). Do not treat that pause as a hang.
3. **One-time cleanup if migrating from an older ad-hoc build:** Tell the user to open **System Settings → Privacy & Security → Accessibility**, select the old `NanoFlow` entry, click the **`-`** button to delete the stale ad-hoc row (simply toggling the switch off/on does not clear the old `cdhash`), and then re-enable **Accessibility** and **Microphone** one last time.
4. Once `"NanoFlow Local"` is trusted and the old ad-hoc entry is cleared, all future `git pull && ./Scripts/install.sh` updates preserve Accessibility and Microphone permissions automatically with no further prompts.

## Building & Testing

- Run unit tests: `swift test`
- Build `.app` without bundling the ~500 MB model (uses `~/Library/Application Support/NanoFlow/model`): `./Scripts/build-app.sh --no-bundle-model`
- Keep model timestamps intact when copying `.mlmodelc` bundles (`cp -Rp` / `ditto`) so Core ML's ANE cache isn't invalidated.
