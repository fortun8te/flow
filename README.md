<h1 align="center">
  <img src="docs/brand/flow.svg" alt="FLOW | On-device voice for macOS" width="880">
</h1>

<p align="center">
  Hold a key to dictate where you're typing. Press Option-1 to polish selected text. Record and search meetings.
</p>

<p align="center">
  <a href="#quick-start"><strong>Build from source</strong></a> ·
  <a href="docs/DATA.md">Privacy</a> ·
  <a href="bench/asr/README.md">Benchmarks</a> ·
  <a href="CONTRIBUTING.md">Contribute</a>
</p>

## Features

- **Dictation.** Hold Fn or your chosen hotkey to talk, then release to paste. Double-tap to keep recording hands-free. With the optional Cohere recogniser, the words appear on the pill as you talk. FLOW checks whether the paste landed where Accessibility allows it.
- **Selected-text polish.** Press Option-1 to clean up a selection. Review the edits in the pill and undo them while the text still matches.
- **Meeting transcription.** Capture audio, label speakers and search or export transcripts. The optional [Google Meet extension](Extension/) can detect when a call starts and ends.
- **On-device processing.** Speech recognition and text cleanup run on your Mac by default. Cleanup checks protect names, numbers, links and negations. Optional cloud cleanup uses your own API key. See the [privacy guide](docs/DATA.md) for what FLOW stores and when it sends data.

<details>
<summary>See the FLOW pill in use</summary>

| Ready | Listening | Polishing |
| :---: | :---: | :---: |
| ![Ready pill](docs/screenshots/ready.png) | ![Listening waveform](docs/screenshots/listening.png) | ![Polishing progress](docs/screenshots/polishing.png) |

<p align="center">
  <img src="docs/screenshots/changes.png" alt="The Changes card with highlighted edits, Undo and Copy" width="720">
</p>

FLOW rendered these screens with sample text and generated audio levels.

</details>

## Quick start

FLOW is available as source (no signed standalone download yet). To build the menu bar app, use **macOS 26 or later**, Xcode with **Swift 6.2 or newer**, and Python 3. Apple silicon is recommended for the local models. The build downloads Swift package dependencies; it does not download speech or cleanup model weights.

```sh
git clone https://github.com/fortun8te/flow.git
cd flow
./scripts/build-install.sh
```

This builds the SwiftPM backend and packages a locally signed `build/Flow-*.app` with a build receipt. It neither installs nor starts the app. Add `--install` to copy the verified bundle into `~/Applications/Flow.app` if it is not already there. Existing apps are never replaced automatically. The default ad-hoc signature may require permission grants again after rebuilding; pass `--signing-identity "YOUR-SIGNING-IDENTITY"` if you have your own stable code-signing identity.

Open the built or installed app manually. Grant **Microphone** access to dictate and **Accessibility** access to paste and read back text. Calendar access is optional and supplies meeting titles. Model downloads may need an internet connection the first time: the default recognition model is Parakeet TDT v3; S1-mini is available for English cleanup. Private cleanup checkpoints and optional repair-model weights are not distributed. For the optional Cohere Transcribe 2 recogniser, install [uv](https://docs.astral.sh/uv/) and run `./scripts/cohere-asr/install.sh`. See the [engine guide](docs/ENGINE.md) for model details and [third-party notices](THIRD_PARTY.md) for licences.

For development, `swift build` builds the executable and `swift test` runs the tests. See [Contributing](CONTRIBUTING.md) for fixture-dependent tests.

## How FLOW works

The default speech recogniser is Parakeet TDT v3 through FluidAudio. A standalone build can download S1-mini for English cleanup. FLOW applies formatting and content checks, then inserts the result at the cursor. The [engine guide](docs/ENGINE.md) covers available models and fallbacks.

| Read about | Guide |
| --- | --- |
| From audio capture to paste | [Architecture](docs/ARCHITECTURE.md) |
| Recognition, cleanup and supported models | [Engines](docs/ENGINE.md) |
| Changing, rendering and filming the pill (`scripts/pill`) | [Pill](docs/PILL_ENGINE.md) |
| Data storage, permissions and cloud use | [Privacy](docs/DATA.md) |
| Comparing speech models on the same recordings | [Benchmarks](bench/asr/README.md) |
| Cleanup evaluation and training tools | [Training and evaluation](docs/TRAINING.md) |

## Licence

The FLOW source is [MIT-licensed](LICENSE). Dependencies and optional model downloads keep their own terms, listed in the [third-party notices](THIRD_PARTY.md). The source release uses sample fixtures and public dependencies. Personal recordings, dictionary data and private cleanup weights remain outside the repository.
