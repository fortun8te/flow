# Speech recognition benchmark

Compare recognisers on the same saved recordings. The benchmark runs in its own Swift package and uses the same FluidAudio version as FLOW. It loads Core ML models on Apple silicon without starting the app or using the microphone.

## Run a comparison

Create a JSONL manifest outside the repository. Each row has a unique `id`, a path to an audio file and a reference transcript.

```json
{"id":"sample-001","audio":"/path/to/sample.wav","ref":"The lantern is on the porch."}
```

Run the models sequentially. Start with a new output directory because the runner refuses to overwrite an existing result.

```sh
results=$(mktemp -d)
swift build --package-path bench/asr -c release
runner="$(swift build --package-path bench/asr -c release --show-bin-path)/asrbench"
"$runner" v3 /path/to/manifest.jsonl "$results/v3.jsonl"
"$runner" unified /path/to/manifest.jsonl "$results/unified.jsonl"
python3 bench/asr/score.py /path/to/manifest.jsonl "$results/v3.jsonl" "$results/unified.jsonl"
```

Use `local:/path/to/model` for an installed v3-compatible Core ML model such as Fluid Speech Pro. The runner writes transcripts and model timings into owner-only files. Keep those files local when testing private recordings.

Word error rate (WER) counts substituted, inserted and missing words, divided by the number of reference words. This scorer normalises case, punctuation, common number forms and fillers. Use human transcripts for accuracy. A reference produced by another recogniser measures disagreement with that recogniser. Partial runs must be scored against a manifest with the same clip IDs for every model. The reported latency excludes model loading, reading the audio, cleanup and paste.

## LibriSpeech spot check

30 held-out audiobook clips, 254 seconds of audio, on an M1 Max using FluidAudio 0.18.3. The sample uses three rows each at offsets 0, 250, 500 through 2250 in the [Hugging Face LibriSpeech `all/test.clean` split](https://huggingface.co/datasets/openslr/librispeech_asr). These are warm decode measurements from one run. All three models returned text for every clip.

| Model | Normalised WER | Median decode | 90th percentile decode |
| --- | ---: | ---: | ---: |
| Parakeet v3, public FLOW default | 1.08% | 222 ms | 420 ms |
| Fluid Speech Pro | 1.39% | 110 ms | 204 ms |
| Parakeet Unified EN | 1.23% | 113 ms | 244 ms |

This small sample favours v3 on word errors and Fluid Speech Pro on speed. Use the full split plus [EdAcc](https://groups.inf.ed.ac.uk/edacc/) for narrated and spontaneous English before changing an app default.

## Other candidates

- **Parakeet Unified EN** supports both offline and streaming recognition. Its independent decoding errors make it a candidate for checking low-confidence words in a faster primary transcript. The simulation in this directory requires primary results with per-word confidence. It estimates transcript-level substitutions and does not measure live deadlines or paste behaviour. [Core ML model card](https://huggingface.co/FluidInference/parakeet-unified-en-0.6b-coreml)
- **Adaptive-context Whisper** is a separately trained checkpoint for shorter audio windows. Simply shortening the stock Whisper Turbo window can change its answers. Test the adapted model with the same clips and the actual deadline before using it. [Model card](https://huggingface.co/MahmoudAshraf/acft-whisper-large-v3-turbo)
- **WhisperNow LFM3 cleanup** is a public-weight candidate under the LFM Open License. Its evaluation is a text-to-text test, separate from the audio benchmark. Compare names, numbers, negations and deliberate repetitions against human references before changing cleanup. The upstream model card identifies the training dataset and its own evaluation splits. [WhisperNow model card](https://huggingface.co/category271/whispernow-lfm3-1.7b) · [LFM3 technical report](https://arxiv.org/abs/2612.00514)
- **Batched transducer decoding** improved Parakeet throughput in a production H100 study. Single-stream Core ML dictation on a Mac has a different latency budget. [Parakeet TDT inference case study](https://arxiv.org/abs/2611.36848)
