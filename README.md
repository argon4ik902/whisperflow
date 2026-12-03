# WhisperFlow

Local voice dictation for macOS (Apple Silicon) with global hotkeys, floating waveform indicator, on-device ONNX speech recognition, optional LLM post-processing, and automatic in-app updates via Sparkle 2.

## Requirements

- macOS 14.0+ on Apple Silicon (`arm64`)
- Microphone and Accessibility permissions

## Install

1. Download the latest `WhisperFlow-<version>-arm64.zip` from [GitHub Releases](https://github.com/argon4ik902/whisperflow/releases/latest).
2. Unzip and move `WhisperFlow.app` into `/Applications/`.
3. If macOS Gatekeeper warns on first launch (until Apple Developer ID notarization is enabled), run:
   ```bash
   xattr -cr /Applications/WhisperFlow.app
   ```
4. Launch WhisperFlow from `/Applications/` and grant Microphone and Accessibility permissions in Settings.

## Updates

WhisperFlow checks GitHub Releases automatically via Sparkle 2. When a new version is available, click **Update to vX.Y.Z…** in the menu bar or **Check for Updates…** in Settings. Your settings, downloaded models, API key (Keychain), and permissions are preserved across updates.

## Build & Install from Source

Prerequisites: Rust toolchain, Swift 6 / Xcode Command Line Tools.

```bash
# Build WhisperFlow.app into dist/
bash scripts/build_app.sh

# Build and install to /Applications/WhisperFlow.app
bash scripts/install_app.sh
```

To preserve macOS permissions across local rebuilds, mark the `WhisperFlow Dev` certificate in Keychain Access (`login` -> Certificates -> `WhisperFlow Dev` -> Trust -> Code Signing: **Always Trust**).

### Environment Configuration

Copy `.env.example` to `.env` if you need custom local signing or release variables. `.env` is gitignored and never committed.

## Releases

Tagging and pushing a version triggers `.github/workflows/release.yml`:

```bash
git tag v0.2.0
git push origin v0.2.0
```

## License

[MIT](LICENSE)
