# Pichi GigaAM native runtime

This package uses published GigaAM v3 artifacts without model conversion or weight changes. macOS downloads the pinned public [Core ML FP16 package](https://huggingface.co/inhum/gigaam-v3-coreml) (`GigaAMResourcePolicy.preferredDownload`) and runs it on the Neural Engine. iOS downloads the ready-made [Handy Q8_0 GGUF](https://huggingface.co/handy-computer/gigaam-v3-e2e-ctc-gguf), pinned to `59717de63d50dd9dd93b3249da6ad3f2f1c4ad6b`, and runs it through the already bundled transcribe.cpp v0.1.2. No Python or inference server is needed.

One public GGUF is selected before download on every iOS device, including tablets with less than 4 GB RAM and devices without a GPU. iOS uses CPU for the complete prepared session so recording can cross inactive/background transitions without submitting prohibited Metal work. A scene-state check before inference cannot protect GPU work already in flight when Notification Center or another app takes over. See [Apple's Metal background requirements](https://developer.apple.com/documentation/metal/preparing-your-metal-app-to-run-in-the-background). The same file runs on CPU when Metal is unavailable, accelerator preparation/inference fails, or available process headroom is below the existing 768 MiB GPU admission budget. CPU preparation separately requires 512 MiB of reported headroom. CPU fallback reports its reason; transient accelerator failures can retry GPU at a later admitted operation, while a background-safe session remains on CPU. Cancellation, invalid audio and integrity failures remain errors. CPU throughput, background capture and thermal behavior still need physical qualification per device.

## Models and installation

The automatic iOS download is one 272,151,136-byte Q8_0 GGUF with embedded frontend and vocabulary. No separate CPU model is downloaded. The automatic macOS download is the 442,426,545-byte Core ML package with its vocabulary, window and filterbank files. The original 224,895,354-byte INT8 ONNX/vocabulary pair remains registered only for explicit imports and saved jobs. An old automatic ONNX installation does not satisfy GGUF readiness; the installer fetches GGUF on the next preparation and preserves the old files and pinned jobs. The Core ML package is capacity-checked before compilation and is never downloaded on iOS. Existing pins and explicit imports retain their exact identity:

| Export | Decoder | EOU threshold |
| --- | --- | --- |
| `gigaam-v3-e2e-ctc-Q8_0.gguf` | Embedded BPE, punctuation and normalization | No EOU head |
| `gigaam_v3_e2e.mlpackage` (optional import) | BPE with punctuation, digits and Latin | No EOU head |
| `v3_e2e_ctc_eou_v5.fp16.onnx` | BPE with punctuation, digits and Latin | 0.48 |
| `v3_ctc_eou_v3.fp16.onnx` | Russian characters | 0.44 |
| `v3_ctc_eou.fp16.onnx` | Russian characters | 0.5 |
| `v3_e2e_ctc.int8.onnx` | BPE with punctuation, digits and Latin | No EOU head |

The e2e export also needs `v3_e2e_ctc_vocab.txt` from the same model folder. The app's folder import copies and verifies these model files into its isolated Application Support namespace. It does not import other files from the source folder. `PICHI_GIGAAM_MODEL_DIR` can point development and tests to an existing local folder. The folder can contain the model directly or a subfolder named after its catalog ID.

Meeting jobs can pin `installedModelFingerprint()` (export ID, model checksum, vocabulary checksum and frontend revision). `PichiGigaAMProvider(expectedModelFingerprint:)` rejects an installed export that differs from the scheduled one. The fingerprint contains no local path.

The earlier [community ONNX export](https://huggingface.co/istupakov/gigaam-v3-onnx) remains pinned to revision `322c3b29492673eb7d0b434bfa9dfb8653e34d02` for compatibility. Both public conversions derive from the official GigaAM model and declare MIT; attribution is preserved in Notices. The existing progressive downloader verifies sizes and hashes before publishing a complete folder atomically. Settings and onboarding share this operation for both formats.

Pichi's optimized EOU weights retain their verified local import path; their distribution destination is still unpublished. No weights, recordings or private training data are included in this package or Git.

### Default download and optional folder import

In Speech Recognition, choose GigaAM and click Download, then Activate. The shared installer fetches the platform's default export from its immutable Hugging Face revision and verifies size and SHA-256. No external application or manually supplied file is required.

For a local model, use GigaAM's Other options menu, then Import model folder. Choose a folder containing one supported export. For a manually downloaded Q8 GPU/CPU model, the folder is:

```text
gigaam-local/
  gigaam-v3-e2e-ctc-Q8_0.gguf
```

For our existing custom E2E v5 model, the folder is:

```text
gigaam-custom/
  v3_e2e_ctc_eou_v5.fp16.onnx
  v3_e2e_ctc_vocab.txt
```

The earlier public INT8 import requires `v3_e2e_ctc.int8.onnx` and `v3_e2e_ctc_vocab.txt`. Older character exports require only their named ONNX file. Imports accept the registered filenames and exact SHA-256 checksums in `GigaAMModelCatalog`; another export is not automatically compatible. The shared operation copies only required files and selects the import after complete verified publication. Click Activate to load it.

The published Core ML binary contract is checked independently of its model card: the filterbank bytes are bin-major, logits are FP16 with padded strides, and the reported encoded length can round upward above 2048 input frames. The adapter caps CTC output by both real audio length and physical tensor dimensions. The weights are used unchanged. For the default package, the program specification is rewritten from bundled recipes into two derived graphs: the long graph restores the attention key mask and exposes the encoder output, and the six-second preview graph has a shorter input shape. Each derivation is checked against a pinned SHA-256 before compilation.

### Compiled graphs

Every load verifies the SHA-256 of all package files. The app passes `GigaAMRuntime(compiledModelCacheDirectory:)` a directory in its own caches (`GigaAMCompiledModels` in the installation's storage namespace), as FluidAudio keeps compiled Cohere and LS-EEND models. `GigaAMCompiledModelStore` stages and compiles each derived graph there once and publishes it by an atomic rename under a stable name bound to the verified source fingerprint, the graph recipes, the input shape and a cache format version. Later loads and launches open the same path without compiling, which also gives Core ML's device specialization a stable path to key on; the second-prepare time and the specialization reuse have not yet been measured with the real package. A missing, partial or foreign entry, or a shared entry that Core ML cannot open, is looked up again and rebuilt instead of failing the load; a discard removes only the entry that failed, not one another loader has published since. A cache directory that cannot hold graphs falls back to a private compile in the temporary directory. Publishing removes entries of other sources and format versions, and deleting or repairing the model removes the directory. If the compiled weight file is byte-identical to the staged weights, it is replaced by a clone of them, so it shares blocks with the installed package. Core ML copied the ML Program weight file of a public 199 MB package unchanged in a local check; for GigaAM this is checked at publication and its saving is not yet measured. Without a cache directory (tools and tests), each load compiles into the temporary directory and removes its graphs on unload; owner-tagged leftovers of finished processes are swept in both places.

A cache entry is trusted by its label, not by its content. It is used when it contains `coremldata.bin` and its `pichi-gigaam-cache-key` file matches the expected text label (cache format, verified source fingerprint, graph recipes and graph shape); the compiled files carry no content hash and are not checked against one. The SHA-256 check of the source package on every load still applies, so this concerns only the derived graphs. The cache lies in the user's own `~/Library/Caches`, which only that user can write, so only a process running as the same user, or an administrator, can place or replace an entry, and such a process can already run code as that user. Hashing the compiled graphs, hundreds of megabytes, on every load would cut the time the cache saves by not compiling; that cost is an estimate and was not measured. If the threat model ever has to include other writers, storing a SHA-256 of the entry in its label is the change to make.

To return to the public model, choose Other options, then Use Hugging Face model (default), and click Download or Activate. This switches the source without deleting the imported files. A failed import or cancellation before publication keeps the previous source. Recording and meeting operations block source changes until their owned work finishes. Already scheduled meeting attempts retain their pinned artifact identity.

The developer `PICHI_GIGAAM_MODEL_DIR` override and descriptor-named artifact directories remain explicit local references for tests and pinned jobs. They are separate from the first-run default and are not required for normal installation.

## Library characteristics

The universal Q8 GPU/CPU model occupies 259.5 MiB; the legacy ONNX INT8 import occupies 214.5 MiB. The Core ML FP16 package, the macOS default, occupies 421.9 MiB. The imported E2E v5 ONNX export and vocabulary occupy 435.2 MiB; older character exports occupy about 428.8 MiB. The existing 4 GB system-RAM recommendation is not a model RAM measurement. Disk size is not peak RAM. Standalone native Mac measurements found lower Q8 CPU/Metal footprint than the smaller ONNX file; this does not qualify the whole meeting process or a physical tablet. Actual compatibility, memory headroom and speed remain device-specific.

E2E output includes punctuation, capitalization and text normalization. The FP16 conversion reduces weight storage, and Pichi's trained EOU head detects phrase completion using the shared speech encoder. The native provider does not include the browser/server domain-term spotter or a separate grammar-correction model. Older character exports do not produce the E2E formatting features. The installation snapshot supplies the imported descriptor's characteristics to the common library card without filesystem reads during rendering.

The library uses the same shared percentage rows and liquid bars as the other models: speed 90% and accuracy 90% for Russian. These are relative product ratings chosen for the library scale, not measured percentages of correctly recognized words and not a conversion from WER. The existing tooltip keeps their reference context:

- On October 12, 2026, the synthetic Russian prototype fixture (8.4765 seconds, 16 kHz mono) took 0.9674 seconds to transcribe with the preferred v5 export on an Apple M4 Max CPU, about 8.8 times real time. The model load took 0.8108 seconds and is excluded. This short warm inference measurement does not establish Intel, long-recording or concurrent-load performance.
- The [publisher's evaluation](https://github.com/salute-developers/GigaAM/blob/main/evaluation.md) reports average normalized word error rate (WER) across ten Russian datasets: 12.0% for base v3 E2E CTC and 9.1% for base v3 CTC. Lower WER is better. These are reference values for the base models, not measurements of our optimized artifacts or the library's relative accuracy score.

No ASR accuracy percentage is inferred from the EOU head's phrase-completion classification metrics.

## Inference contract

`GigaAMRuntime` serializes one model session. Input is finite 16 kHz mono float PCM. The frontend uses a 320-point periodic bf16-rounded Hann window, 160-sample hop and 64 HTK mel filters, matching the browser implementation. The same decoder serves final and live updates.

Word spans derive from CTC token emissions at 40 ms resolution. They are approximate emission spans, not forced alignment. Longer input uses 20-second ownership regions and one second of overlap on either side. Every word retains its absolute timing. EOU is calibrated using the model's operating threshold and temperature 2; it is returned only for an isolated utterance of up to eight seconds.

Cancellation is checked before loading, during hashing, between inference windows and after each native run. An in-flight native run finishes before teardown. `unload()` releases the model session. Reuse one runtime/provider for both meeting tracks to avoid loading two weight copies.

## Verification

Run portable decoder, frontend and corruption checks:

```bash
swift test --package-path Vendor/PichiGigaAM
```

Real-model checks are opt-in and read approved local fixtures without copying them into Git:

```bash
PICHI_GIGAAM_TEST_MODEL_DIR=/path/to/models \
PICHI_GIGAAM_TEST_WAV=/path/to/synthetic-russian-16khz.wav \
PICHI_GIGAAM_TEST_PARITY=/path/to/prototype/parity.json \
PICHI_GIGAAM_TEST_LONG=1 \
swift test --package-path Vendor/PichiGigaAM
```

The real-model fixture expects the existing synthetic Russian prototype sample, with `привет` in its first second and `русскую речь` in the complete transcript. The optional long check repeats that fixture with silence and verifies the overlap boundary. The optional reference parity JSON compares four stored frames from the original bf16 Torch frontend. Its log-mel differences are below 0.01, matching the pre-existing browser frontend; a separate deterministic PCM test checks the Accelerate DFT against the browser's arithmetic within 0.00002.

For explicitly authorized private recordings, set `PICHI_GIGAAM_PRIVATE_TEST_WAV` and run the `testAuthorizedLocalRecording` filter. Output contains timing and word counts only. `PICHI_GIGAAM_PRIVATE_REFERENCE_FILE` optionally supplies an existing local raw ASR transcript for normalized word disagreement metrics, which are not accuracy against human-checked truth. `PICHI_GIGAAM_TEST_CANCEL=1` also checks cancellation settling after a native inference window. Keep all inputs and reference files outside Git.
