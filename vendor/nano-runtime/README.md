# Cohere Transcribe 2 Nano for Apple silicon

This package pairs the [original Core ML conversion](https://huggingface.co/whispernotes/cohere-transcribe-2-nano-coreml/tree/212777cb7025541cf20a715c95cfd022e6ad11d1) of Cohere Transcribe 2 Nano with two new decoder graphs and a Swift runtime. Both graphs reuse the same decoder weight file. The numerical weights, tokenizer, CTC projection and original fallback graph stay intact.

## Which path should I try?

| Input | Command | What the runner does |
| --- | --- | --- |
| Single clips and repeated requests | `single` | Specializes the decoder, keeps model handles and runs one window at a time |
| A long recording or a queue of completed clips | `batch` | Runs up to six independent windows with M5 or two with A14 and restores input order |

Batching improves throughput when several windows are available. It uses more memory and can delay the first completed result. Single-window specialization also adds first-use work. Keep the session alive for repeated calls. Test the trade-off on your target device before changing a default. The [study](https://github.com/WhisperNotesHQ/cohere-transcribe-2-nano-coreml/tree/main/benchmarks/apple-silicon) measures a dedicated runner on one M5 MacBook Air and one iPhone 12 mini. Its clocks exclude loading for warm tests. The CLI below includes process launch, file handling, segmentation and JSON serialization around those algorithms.

## Get the model

Download [the original weight archive](https://huggingface.co/whispernotes/cohere-transcribe-2-nano-coreml/resolve/212777cb7025541cf20a715c95cfd022e6ad11d1/cohere-transcribe-2-nano-coreml.zip) once. If you have it already, reuse it. Keep `cohere-transcribe-2-nano-coreml.zip` compressed. Put it next to `prepare.py`, or pass `--weights /path/to/cohere-transcribe-2-nano-coreml.zip` when verifying, exporting or building.

The expected SHA-256 of the weight archive is `978146f4df1c52f6ea76775f37abbeb07a6067a3c899604d73b495ec64ad60cd`. Check the [runtime archive](https://huggingface.co/whispernotes/cohere-transcribe-2-nano-coreml/resolve/main/nano-runtime.zip) against its [checksum](https://huggingface.co/whispernotes/cohere-transcribe-2-nano-coreml/resolve/main/nano-runtime.zip.sha256) before extracting into an empty directory.

Run these commands from the folder containing `prepare.py`. Verification and export need Python 3.9+ and the standard library. Use a fresh output directory with a few GB of free space. No account, network connection or Python ML package is required after downloading.

```sh
python3 -ISB prepare.py check-source
python3 -ISB prepare.py verify
python3 -ISB prepare.py export packages-a14 --profile A14
```

The export contains all four original Core ML packages plus a complete `Frontier.mlpackage` with the new graph and matching decoder weights, frontend files, the token table and graph configuration. Export M5 separately if desired. Both graphs support multiple functions, including different cache shapes. Keep the host and profile together. A plain call to the default function cannot substitute for the state, prompt and masks supplied in Swift.

## Run on a Mac

Use Apple silicon, macOS 15 or later and Xcode with the Core ML compiler and Swift 6 in Swift 5 language mode. An export is optional. The build compiles directly from the archive. Build once per profile and keep each executable next to its data directories.

```sh
python3 -ISB prepare.py build run-m5 --profile M5
./run-m5/nano single en one.wav two.wav
./run-m5/nano batch en lecture.wav
python3 -ISB compare.py run-m5 en one.wav two.wav
```

Use mono 16 kHz PCM WAV files of at least 20 ms. Select a supported language code for each invocation. The CLI emits a JSON line for each window in file order. `index` and `window` are zero-based. All start and end times, including word times, are in seconds from the beginning of that file. Digital silence yields an empty transcript. An invalid input, incomplete decode or missing alignment raises an error. Check the exit status before keeping output, since earlier windows may already have been printed. The comparison tool reports differences locally without printing any transcript. Its exit status is 0 for agreement, 2 for at least one difference and 1 for a failed check.

A file up to 35 seconds stays intact. For longer files this CLI cuts at a low-energy interval 26–30 seconds from the current start and uses the remaining audio for subsequent windows. Each has an independent prompt. A word can cross a cut. Use pre-segmented speech to choose your own boundaries. The CLI limits its pending queue to four groups of lanes. The published Long test supplies a fixed list of 33 windows directly to the scheduler. A run on a different split can change words, times and throughput.

## Swift and iOS

Include `Runtime.swift` and all files in `Sources/` in one target, using Swift 5 language mode and macOS 15+ or iOS 18+. `CLI.swift` supplies the standalone Mac entry point. For iOS, copy `profile.txt`, `data/` and `compare/` from `run-a14/` into the same resource directory in your bundle. Preserve all subdirectories and filenames. Leave out the Mac executable. Use `python3 -ISB prepare.py build run-a14 --profile A14` to create those resources on the Mac. Use a serial worker off the main thread and size the queue to your memory budget.

```swift
let session = try NanoRuntime(root: resources, mode: .batch, language: "en")
let results = try session.transcribe(windows)
```

`resources` is the directory URL containing `profile.txt`, `data/model` and `compare/twin/search/inputs`. `windows` is an array of independent 16 kHz mono Float arrays of 320 to 560,000 finite samples each. This call keeps the supplied windows in memory, returns one result per window in input order and gives word times relative to that window. The caller owns timeline offsets. Reuse a session and limit outstanding buffers. The adapter serializes calls across sessions to protect shared instrumentation. The two profiles were measured with the study host on their respective hardware. Selecting A14 on a Mac runs the A14 graph on that Mac.

This example is for offline final transcripts. Live prefix experiments in the benchmark use a separate path. Results on those tests include differences on iPhone. There is no microphone capture, background recorder or keyboard extension here.

## Reproduce the comparison

* [Workloads and trade-offs](https://github.com/WhisperNotesHQ/cohere-transcribe-2-nano-coreml/blob/main/benchmarks/apple-silicon/WORKLOADS.md) and [first use](https://github.com/WhisperNotesHQ/cohere-transcribe-2-nano-coreml/blob/main/benchmarks/apple-silicon/START.md).
* [Replay the fixed workloads](https://github.com/WhisperNotesHQ/cohere-transcribe-2-nano-coreml/blob/main/benchmarks/apple-silicon/Decoder-study/REPLAY.md) or [rebuild the graphs](https://github.com/WhisperNotesHQ/cohere-transcribe-2-nano-coreml/blob/main/benchmarks/apple-silicon/Decoder-study/GRAPH.md).
* `runtime.json` pins every model file, the graph specifications and the corresponding experiment arms. `SHA256SUMS` covers the source distribution. The original ZIP has its own pinned hash.

Original model by [Cohere Labs](https://huggingface.co/CohereLabs/cohere-transcribe-2.0-nano). Thanks to [typealias](https://huggingface.co/typealias/cohere-transcribe-2.0-nano-CoreML/tree/1ed760071ce095bb9b489db193529571e70d1c67) for the stateful decoder and lookup ideas and to [SYMPHONICS](https://huggingface.co/symphonics/cohere-transcribe-2.0-nano-CoreML) for the alignment reference used in the comparison. See [NOTICE](NOTICE) and [LICENSE](LICENSE).

<details>
<summary>Earlier decoder</summary>

To compare with the [first release](https://huggingface.co/whispernotes/cohere-transcribe-2-nano-coreml/tree/212777cb7025541cf20a715c95cfd022e6ad11d1), run `./run-m5/nano original en one.wav`.
It uses the same weights and can finish a one-off transcription sooner when loading time matters.

</details>
