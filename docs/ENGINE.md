# Engines

This document covers Flow's speech recognition and text cleanup engines: which ones exist, how one is chosen, how local servers run, and what happens when an engine is missing or slow. For the order of stages, see [ARCHITECTURE.md](ARCHITECTURE.md). For the checks that decide whether an engine's output is used, see [DECISION-MODELS.md](DECISION-MODELS.md).

## Speech recognition

### Selectable recognisers

`Sources/Voice/Services/SpeechModelCatalog.swift` defines the stable identifiers. These are persisted, so they never change name:

| ID | Engine | Notes |
|---|---|---|
| `parakeet-v3` | Parakeet TDT 0.6B v3 via FluidAudio (Core ML) | Default (`SpeechModelCatalog.defaultID`) |
| `parakeet-ultra` | Parakeet Ultra via FluidAudio | Manifest in `Resources/ModelManifests/parakeet-ultra.json` |
| `phonon-2` | Phonon 2 via FluidAudio | Manifest in `Resources/ModelManifests/phonon-2.json` |
| `fluid-speech-pro` | Fluid Speech Pro (Core ML) | Same inputs and outputs as Parakeet v3. Off unless chosen; shows "not downloaded" until its folder is installed |

`Sources/Voice/Services/SpeechModelLoader.swift` loads `AsrModels` from a local directory with FluidAudio, choosing the model version from the identifier. `Sources/Voice/Services/TranscriptionService.swift` pre-warms the model once at launch. Starting a recording only resets state. Recognition then runs on the finished audio file through FluidAudio's URL-based API, which handles reading and resampling internally.

`Sources/Voice/Services/TranscriptionEngine.swift` defines the protocol that all engines implement. It has two surfaces: streaming (start, feed, stop, with partial results) and batch (`transcribe(audioChunk:chunkStartTime:)`, used for long meetings). Each engine keeps its own model state.

### Cohere Transcribe 2 (optional, faster)

`CohereWarmServer.swift` keeps Cohere Transcribe 2 warm in a small server on `127.0.0.1`. When it is installed and enabled it recognises each dictation and also feeds the live words on the pill (`LiveWords.swift`). The server closes with Flow. If it is missing, slow, or loops on a phrase, the built-in recogniser takes the recording, so nothing is lost.

`scripts/cohere-asr/install.sh` installs the MLX runtime and the pinned weights.

### Music and other speakers

`SpeakerTap.swift` keeps what the Mac was playing during a dictation, and `SpeakerSound.swift` and `SpeakerEcho.swift` take it out of the microphone recording. Nothing changes when nothing played, when you wear headphones, or when macOS denies access to system audio.

## Cleanup engines

Cleanup is the step after recognition that tidies punctuation, fillers and self-corrections. The route is chosen in `Sources/Voice/Services/Qwen3Polisher.swift` (`effectiveAutomaticCleanupModel`), reading the user setting `voice.cleanupModel`.

| Route value | Engine | Where | Default? |
|---|---|---|---|
| `whispernow-tuned` (shown as DOSE1) | Fine-tuned WhisperNow LFM3 1.7B, GGUF, served by `llama-server` | `WhisperNowTunedPolisher.swift` | Yes, when installed |
| `s1-mini` | S1-mini 4-bit, MLX | `S1MiniPolisher.swift` | Fallback when DOSE1 is not installed |
| `qwen3` | Qwen3 MLX (`mlx-community/Qwen3-1.7B-4bit`; a 4B DWQ model is also named in the code) | `Qwen3Polisher.swift` | Only when chosen |
| general model | Any GGUF listed in `cleanup-models.json`, served by `llama-server` | `GeneralCleanupModel.swift` | Only when chosen |

### DOSE1 and `llama-server`

If the private DOSE1 checkpoint is installed, FLOW can use it for cleanup. A fresh source install uses S1-mini for supported English input. The deterministic cleanup rules also run when model cleanup is unavailable. Use the general-model list to configure another compatible model.

- The server binds to `127.0.0.1` only.
- It starts on prewarm or first use, exits after a period of inactivity, and restarts after a crash with back-off.
- A shell watchdog stops it if Flow exits.
- The binary is looked up in this order: `voice.whispernowServerPath`, a copy bundled in `Flow.app` at `llama/llama-server`, `~/homebrew/bin`, `/opt/homebrew/bin`, `/usr/local/bin` (`WhisperNowTunedPolisher.swift`).
- Requests send the trimmed transcript as the only user turn, with greedy decoding and a repeat penalty of 1.05. The maximum token count is `max(64, ceil(2.5 × words))`. A reply of `EMPTY` means no speech.

### General models

`GeneralCleanupModel.swift` reads `~/Library/Application Support/VOICE/Models/cleanup-models.json`. Each entry's `id` can be selected with `voice.cleanupModel`, and the setting is read on every dictation. When a general model is missing, still loading, out of memory, slow, or fails the content guard, the dictation goes through DOSE1 as before. A model that fails to load is not retried for ten minutes.

### S1-mini

S1-mini is used for English recognition normalisation only. It is not a general editing model. The caller keeps the original transcript for every output that is not accepted. Its licence is Apache-2.0 with an additional naming term. The notice files are in `Sources/Voice/Resources/ModelNotices/S1-mini/`.

### Cloud routes (opt-in)

`CerebrasPolisher.swift`, `GroqPolisher.swift`, `HyperbolicPolisher.swift` and `NVIDIAPolisher.swift` send text to a hosted model. They run only when the user turns them on and supplies a key. Keys are stored in the Keychain (`SecretStore.swift`). Cerebras keys start with `csk-`, which the app checks. Each provider's data terms apply, and the text leaves the Mac in these routes.

### Optional LAN cleanup server

`RemoteCleanup.swift` can send long dictations to a second machine on the local network that runs the same model. It has a health check with a 0.5-second timeout and a token kept in the Keychain. Its default address is a placeholder (`http://127.0.0.1:8765`), so set your own server before turning it on. The server side is not part of this repository.

## Opt+1 typing repair

The default is Ornith 9B via `llama-server`. The `voice.typingModel` setting also accepts `typing1` for a custom typing checkpoint and `minicpm5` for the optional MiniCPM5 4-bit MLX checkpoint. PURE exposes installed choices under **Voice → Settings → Polish model**. If the requested checkpoint or server is missing, Flow uses Ornith or the local Qwen3.5 fallback.

### MiniCPM5 on Apple Silicon

Flow's `scripts/flow-mlx-server` adapts its local server arguments to mlx-dspark. The checked-in patch adds MiniCPM5's model-specific capture path, readiness, token counting, slot status and timing fields to upstream mlx-dspark 0.21.4. The upstream license and notices are in [scripts/mlx-dspark](../scripts/mlx-dspark/).

From the repository root, with Python 3.13 and `uv` installed:

```sh
runtime="$HOME/Library/Application Support/VOICE/Runtimes/mlx-dspark"
mkdir -p "$runtime"
uv venv --python 3.13 "$runtime/venv"
uv pip install --python "$runtime/venv/bin/python" \
  mlx-dspark==0.21.4 mlx==0.32.5 mlx-lm==0.32.2 mlx-vlm==0.8.3 \
  huggingface-hub==2.6.0 numpy==2.5.5
site_packages=$("$runtime/venv/bin/python" -c 'import sysconfig; print(sysconfig.get_path("purelib"))')
patch -d "$site_packages" -p1 < scripts/mlx-dspark/flow-0.21.4.patch
install -m 755 scripts/flow-mlx-server "$runtime/flow-mlx-server"

"$runtime/venv/bin/hf" download openbmb/MiniCPM5-15B-A2.5B-MLX \
  --revision cbc210b38e5af5c0992ac159dd4814ddc68c9239
"$runtime/venv/bin/hf" download openbmb/MiniCPM5-15B-A2.5B-DSpark \
  --revision 085c6980b4773cfb99335368ea07603f66559505
```

Flow finds the target in the Hugging Face snapshot cache or in `VOICE/Models/MiniCPM5/MiniCPM5-15B-A2.5B-MLX` within Application Support. The shim uses a 4-bit drafter, five draft tokens, lookup drafts, a 256 MB MLX scratch cache and thinking disabled. The optional second pass on dictated text has a 1.5-second budget and requires the selected MiniCPM5 server to be ready. Disable that pass independently with `defaults write com.fortun8te.flow voice.dictationRefine -bool false`.

## Rule engines

- **TinyFix real-word swaps** (`RealWordFixer.swift`): a Swift port of the tinyfix model and its swap rules. Weights (`tinyfix.bin`) are not included, so the fixer needs them before it can run.
- **tinynext scorer** (`TinyNextScorer.swift`): a 12.5M-parameter causal language model run with Accelerate, used only to score candidate spellings in context. Weights (`tinynext-v2.q8`) are not included.
- **Typo repair** (`TypoRepair.swift`): keyboard-weighted edit distance over a frequency dictionary (`words.txt`, from SymSpell), with tinynext scoring each candidate.

## Packaging and pinning

- Swift dependencies are pinned in `Package.resolved`. FluidAudio is pinned exactly at 0.18.3.
- Model manifests in `Sources/Voice/Resources/ModelManifests/` pin each model's repository and revision and its cache path.
- The app requires macOS 26 and Swift tools 6.2 (`Package.swift`).
