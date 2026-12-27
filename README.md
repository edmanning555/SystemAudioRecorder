# System Audio Recorder

A lightweight, native macOS system audio recorder with both a SwiftUI GUI (window + menu bar) and a full-featured CLI (`record-audio`).

Built directly on macOS **Core Audio Process Taps** (`AudioHardwareCreateProcessTap`) and **AudioToolbox** (`ExtAudioFile`), it captures system audio with **zero third-party dependencies** and **no virtual audio drivers** (no BlackHole / Soundflower needed).

## Features

- **All-System or Per-App Audio Capture**: Record all system audio, isolate specific app(s) (automatically grouping browser/Electron helpers and Safari WebKit audio), or exclude chosen apps.
- **Native Formats & No 4 GB WAV Limit**:
  - **WAV** (16-bit, 24-bit, 32-bit float — RF64-backed standard WAVE, seamlessly handles >4 GB recordings)
  - **M4A (AAC)** (64–320 kbps)
  - **M4A (ALAC)** (Apple Lossless, 16-bit or 24-bit)
  - **FLAC** (native lossless, 16-bit or 24-bit)
  - **CAF** (uncompressed Core Audio Format, 16-bit, 24-bit, or 32-bit float)
- **Pause / Resume & Silent Capture**: Pause mid-recording without splitting files, and optionally mute speakers while capturing (`CATapMuteBehavior.mutedWhenTapped`).
- **Auto-Start & Auto-Stop**: Wait for audio above a threshold before writing (skip leading silence), auto-stop after a fixed duration, or auto-stop after *N* seconds of continuous silence.
- **Optional Microphone Capture**: Mix a selected microphone into the recording (with live gain and soft-clipping) or save it to a synchronized companion `-mic.<ext>` file.
- **Live Metering & Post-Recording Workflow**:
  - Stereo L/R meters with peak-hold markers, clipping indicator, live file size, and auto-updating output device monitor.
  - Inline audio playback with scrubbing, quick rename, copy path, reveal in Finder, move to Trash, and a recent recordings list.
  - Menu bar live timer, global start/stop shortcut (`⌥⌘R`), optional menu-bar-only mode, and automatic macOS sleep prevention while recording.
- **Full CLI (`record-audio`)**: Scriptable parity with `--json` output, live stereo TTY meters, and `SIGUSR1` pause/resume.

## Requirements

- **macOS 14.2 or later** (Apple Silicon or Intel)
- **Xcode Command Line Tools** (`xcode-select --install`) — no external packages or libraries required

## Build & Install

```sh
./build.sh --install-cli
```

This builds `~/Applications/SystemAudioRecorder.app` and installs the `record-audio` CLI wrapper into `~/bin/record-audio`.

### Build Options

```sh
# Build a Universal Binary (arm64 + x86_64)
./build.sh --universal

# Custom install destination or bundle identifier
APP_BUNDLE=/Applications/SystemAudioRecorder.app BUNDLE_ID=com.example.recorder ./build.sh

# Install CLI wrapper to /usr/local/bin
CLI_INSTALL_DIR=/usr/local/bin ./build.sh --install-cli
```

## Permissions & Code Signing

On macOS, Core Audio Process Taps require the **System Audio Recording Only** permission:

1. Open **System Settings → Privacy & Security → Screen & System Audio Recording**.
2. Scroll to **System Audio Recording Only** and enable **System Audio Recorder** (or your terminal app when running `record-audio`).
3. If you enable **Include Microphone**, macOS will prompt for Microphone permission only when needed.

### Keeping Permissions Across Rebuilds (Optional)

**You don't need to do anything here to build and use the app.** If no code-signing certificate is found in your login keychain, `build.sh` falls back to ad-hoc signing (`codesign --sign -`) and everything works.

The only downside is that ad-hoc signatures change on every build, so macOS will ask for the System Audio Recording permission again after each rebuild. This only matters if you rebuild often (for example, while contributing).

To avoid that, you can create a local self-signed certificate once. It stays in your own keychain and is never part of the repository:

```sh
./build.sh --setup-cert
security find-certificate -c "SystemAudioRecorder Local" -p ~/Library/Keychains/login.keychain-db > /tmp/sar_local.pem
security add-trusted-cert -r trustRoot -p codeSign -k ~/Library/Keychains/login.keychain-db /tmp/sar_local.pem
rm /tmp/sar_local.pem
./build.sh
```

macOS will ask for your password to trust the certificate. Alternatively, trust it manually: open **Keychain Access → login → Certificates**, double-click **SystemAudioRecorder Local**, and set **Trust → Code Signing** to **Always Trust**.

If you already have an Apple Development or Developer ID certificate, `build.sh` uses it automatically. You can also choose one explicitly with `CODESIGN_IDENTITY="Your Identity" ./build.sh`.

## CLI Usage

```sh
# Record system audio to ~/Music/Recordings/recording-YYYY-MM-DD_HH-MM-SS.wav
record-audio

# Record 30 seconds as M4A AAC (format inferred from extension)
record-audio -d 30 clip.m4a

# Record lossless FLAC at 24-bit
record-audio -f flac -b 24 studio.flac

# List running audio apps and record only Spotify (muting speakers)
record-audio --list-apps
record-audio --app Spotify --mute spotify-track.m4a

# Record everything except Slack notifications, auto-stopping after 5s of silence
record-audio --exclude Slack --wait-for-audio --stop-on-silence 5 meeting.m4a

# Record system audio + microphone into separate files and output JSON metadata
record-audio --mic-separate --json call.wav
```

Run `record-audio --help` for the complete list of options.

## Architecture

All functionality lives in a compact set of zero-dependency Swift files:

- `RecorderEngine.swift` — Core Audio Process Tap, aggregate device management, live hardware monitor, `ExtAudioFile` encoding, multi-format metering, and optional `AVAudioEngine` microphone capture.
- `AudioPlayer.swift` — Inline `AVAudioPlayer` controller, Carbon global hotkey manager (`⌥⌘R`), menu bar icon renderer, and recent recordings helper.
- `GUI.swift` — SwiftUI main window, stereo level meters, app picker, inline player, and `MenuBarExtra`.
- `CLI.swift` — Argument parsing, app/mic listing, live stereo TTY meter, signal handling, and JSON output.
- `main.swift` — Clean GUI vs CLI entry dispatch (ignoring macOS LaunchServices flags).
- `make_icon.swift` — Procedural CoreGraphics/AppKit generator for `AppIcon.icns`.

## Related Projects

Other open-source projects built on the same Core Audio Process Tap API, worth a look if this one doesn't fit your needs:

- [insidegui/AudioCap](https://github.com/insidegui/AudioCap) — the well-known reference sample for recording system and per-app audio with `CATapDescription`.
- [makeusabrew/audiotee](https://github.com/makeusabrew/audiotee) — Swift CLI that streams tapped system audio to stdout (with a Node.js wrapper).
- [jerrykimo/system-audio-recorder](https://github.com/jerrykimo/system-audio-recorder) — minimal native recorder with a small GUI, WAV output.
- [jftuga/mac-audio-recorder](https://github.com/jftuga/mac-audio-recorder) — Swift CLI that records system audio and microphone to separate tracks.
- [sbetko/catap](https://github.com/sbetko/catap) and [scottjg/pysysaudio](https://github.com/scottjg/pysysaudio) — Python bindings and recorders.

This project's code is original and was written against Apple's public Core Audio documentation.

## License

MIT License — see [LICENSE](LICENSE) for details.
