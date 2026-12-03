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

- **Dictation.** Hold Fn or your chosen hotkey to talk, then release to paste. Double-tap to keep recording hands-free. FLOW checks whether the paste landed where Accessibility allows it.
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

FLOW is available as source. You need **macOS 26 or later**, Xcode with **Swift 6.2**, and [XcodeGen](https://github.com/yonaskolb/XcodeGen) to build the menu bar app. Apple silicon is recommended for the local models.

```sh
git clone https://github.com/fortun8te/flow.git
cd flow
./scripts/build-install.sh --install
```

Open **Flow** from `~/Applications`. Grant **Microphone** access to dictate and **Accessibility** access to paste and read back text. Calendar access is optional and supplies meeting titles. Model downloads may need an internet connection the first time.

For development, `swift build` builds the executable and `swift test` runs the tests. Run `xcodegen generate` and select the **Voice** scheme to run the bundled app in Xcode. See the [contribution guide](CONTRIBUTING.md) for fixture-dependent tests.

## How FLOW works

The default speech recogniser is Parakeet TDT v3 through FluidAudio. A standalone build can download S1-mini for English cleanup. FLOW applies formatting and content checks, then inserts the result at the cursor. The [engine guide](docs/ENGINE.md) covers available models and fallbacks.

| Read about | Guide |
| --- | --- |
| From audio capture to paste | [Architecture](docs/ARCHITECTURE.md) |
| Recognition, cleanup and supported models | [Engines](docs/ENGINE.md) |
| Data storage, permissions and cloud use | [Privacy](docs/DATA.md) |
| Comparing speech models on the same recordings | [Benchmarks](bench/asr/README.md) |
| Cleanup evaluation and training tools | [Training and evaluation](docs/TRAINING.md) |

## Licence

The FLOW source is [MIT-licensed](LICENSE). Dependencies and optional model downloads keep their own terms, listed in the [third-party notices](THIRD_PARTY.md). The source release uses sample fixtures and public dependencies. Personal recordings, dictionary data and private cleanup weights remain outside the repository.
