# ner-coreml: feasibility and parity study for the Russian PII NER models

Converts the two PII NER models that Pichi Voice runs through ONNX Runtime
(`Vendor/PichiGigaAM/Sources/PichiTextPrivacy/PIIModelDescriptor.swift`) to Core ML and measures how close
the Core ML output is to the current ONNX Runtime 1.24.2 output. This is a study only: nothing here is wired
into the app, and no converted model is committed or published (Core ML packages and every model file stay
in ignored storage).

| key | model | pinned revision | source checkpoint | license |
|---|---|---|---|---|
| `tiny` | `onnx-community/ner-rubert-tiny-news-ONNX`, `onnx/model_int8.onnx` | `930eccc0b433dae84126a5837e9a169f0a4639e3` | `r1char9/ner-rubert-tiny-news` @ `b5bfb41d74e1d0faa24457c7f5ebae834661b138` (fine-tuned from `cointegrated/rubert-tiny2`) | MIT (HF card metadata) |
| `a1` | `Powpowpow23/ru-pii-ner-a1`, `onnx/model.int8.onnx` | `67a6270bf24661bf62ea0e93582d02edcc8ee517` | the same repository's `model.safetensors` (derived from `redmadrobot-rnd/rubert-base-pii-ner` @ `c802e8cd`, itself from `ai-forever/ruBert-base`) | Apache-2.0 |

`check_source.py` shows that the PyTorch checkpoints reproduce the fp32 ONNX files (max |logit difference|
2.2e-5 for `tiny`, 2.5e-5 for `a1`, identical argmax), so converting from the checkpoint is converting the
same network the app runs, before its int8 quantization.

## Layout

| file | purpose |
|---|---|
| `common.py` | descriptors, sha256 verification of the pinned files, a Python mirror of the app's tokenizers, windowing and decoding (`PIIWordPieceTokenizer`, `PIIIndependentBIOAdapter`, `PIIRedactor`) |
| `corpus.py` | deterministic synthetic Russian corpus (432 items: 340 with PII, 80 without, 12 long multi-window texts; 1426 gold values; no real personal data, reserved e-mail domains, random digits) |
| `a1_model.py` | A1 PyTorch architecture from the A1 repository (Apache-2.0) plus an export wrapper that drops the unused gate branch |
| `convert.py` | PyTorch to Core ML ML Program: fp16 and weight-quantized int8 (`coremltools.optimize.coreml.linear_quantize_weights`), target probe for iOS15..iOS18 |
| `check_source.py` | PyTorch checkpoint against ONNX Runtime fp32 and int8 |
| `parity.py` | ONNX Runtime 1.24.2 int8 (the app's file) against Core ML on every compute unit |
| `latency.py` | median latency per window for ONNX Runtime CPU and Core ML per compute unit |
| `ane_check.py` | Neural Engine run of the enumerated-shape export with bucket padding |
| `report.py` | prints the Markdown tables from the JSON evidence |
| `requirements.txt` | pinned versions (Python 3.11, coremltools 9.0, torch 2.7.0 CPU, transformers 4.53.3, onnxruntime 1.24.2) |

## Model files (not in Git)

Download with `curl -L` from `https://huggingface.co/<repo>/resolve/<revision>/<path>` into
`$NER_COREML_CACHE/models/tiny` (ONNX repo), `tiny-src` (checkpoint) and `a1`; verify with `shasum -a 256`.

| file | bytes | sha256 |
|---|---|---|
| tiny `onnx/model_int8.onnx` (descriptor) | 29,252,719 | `94cebd8ab912cf48c391530131b31445fdbad9bf85d6549e9573f831acc3e8cf` |
| tiny `onnx/model.onnx` (fp32, same repo, for the source check) | 116,470,467 | `679093b02af801d7c71d94b372c1173815ccd822f87abc63c3cb8eb19bd8a67f` |
| tiny-src `pytorch_model.bin` (`r1char9/ner-rubert-tiny-news` @ `b5bfb41d`) | 116,431,449 | `4d6148019786004eb34a5bbffc53565bacec4762e779fb7ea14b84573419be1b` |
| a1 `onnx/model.int8.onnx` (descriptor) | 99,291,021 | `0884223eaec3ceb4be4b196df0aafd641e23a728996c885f45820ff799262185` |
| a1 `onnx/model.onnx` (fp32) | 392,397,610 | `89cb4e3ac809565221d6105c4ba15d85fb42487848a10390a737531d1fe4f856` |
| a1 `model.safetensors` | 394,525,200 | `4754065026a76802684340595a89c843103e54aa17ce5d3cbd3c1423c3560b5a` |

## Commands

```
# environment (uv; keep caches out of $HOME defaults)
export HF_HOME=~/.pichi-test-infra/ner-coreml-cache/hf UV_CACHE_DIR=~/.pichi-test-infra/ner-coreml-cache/uv
uv venv --python 3.11 ~/.pichi-test-infra/ner-coreml-venv
uv pip install --python ~/.pichi-test-infra/ner-coreml-venv/bin/python -r requirements.txt   # torch is CPU-only on macOS
# model files are expected under $NER_COREML_CACHE/models/{tiny,a1} (default ~/.pichi-test-infra/ner-coreml-cache,
# see common.py and "Model files" below); sha256 is checked against the descriptor before every run.
PY=~/.pichi-test-infra/ner-coreml-venv/bin/python
$PY convert.py --model tiny --also-sym --probe-targets      # work/tiny-{fp16,int8,int8sym}.mlpackage
$PY convert.py --model a1   --also-sym --probe-targets
$PY check_source.py --model tiny; $PY check_source.py --model a1
$PY parity.py --model tiny --units CPU_ONLY,CPU_AND_GPU,CPU_AND_NE,ALL
$PY parity.py --model a1   --units CPU_ONLY,CPU_AND_GPU,CPU_AND_NE,ALL
$PY latency.py --model tiny; $PY latency.py --model a1     # run with nothing else loading the machine
$PY convert.py --model a1 --target iOS18 --shape enum:32,64,128,256   # Neural Engine experiment
$PY latency.py --model a1 --suffix=-enum --units CPU_ONLY,CPU_AND_NE,ALL --variants fp16
$PY ane_check.py --model a1
$PY report.py > results.md
```

Environment of the recorded run: macOS 26.6 (Darwin 25.6.0), Apple silicon with 16 CPU cores and 128 GB RAM,
coremltools 9.0, torch 2.7.0, transformers 4.53.3, onnxruntime 1.24.2, Python 3.11.15. Raw JSON and logs:
`work/evidence/` and the owner's `.build/ner-coreml-evidence/` (both ignored).

## What the runtime does, and what the conversion keeps

- Inputs `input_ids`, `attention_mask`, `token_type_ids` (int64 in ONNX Runtime, int32 in Core ML), batch 1,
  length 1..256 (window limit of the app's tokenizers). The Core ML models use a flexible `RangeDim(1, 256)`
  on the token axis; no padding is needed.
- Output `logits` `[1,T,labels]` for `tiny` (token BIO decoding) and `ner_logits` `[1,T,25,3]` for `a1`
  (independent BIO per entity type). The Python decoding is a line-by-line mirror of the app's code, so
  "entity" figures below are after the app's decoding.
- Minimum deployment target of the converted models is the iOS17 / macOS14 op set (spec version 8). The app
  targets macOS 15.0, `PichiGigaAM` declares macOS 14 / iOS 17, the mobile app IPHONEOS 17.0, so the iOS17
  op set is the highest that fits every target. iOS15 and iOS16 targets also convert (probe in
  `evidence/convert-*.json`).

## Results (432 synthetic items, 488 windows / 24,673 tokens for tiny, 497 windows / 28,842 tokens for a1)

Reference everywhere is ONNX Runtime 1.24.2 on the exact int8 ONNX file the app ships. Token agreement is the
fraction of identical argmax decisions (per token for `tiny`, per token and entity type for `a1`).
Entity metrics are exact span-and-label match of the Core ML result against the reference result after the
app's decoding. Full tables for every compute unit are in `results.md` (generated by `report.py`).

### Sizes and minimum OS

| model | variant | size on disk | min OS | max abs diff vs PyTorch fp32 (random windows) |
|---|---|---|---|---|
| tiny | ONNX int8 (today) | 29.25 MB | n/a | 1.08 (int8 vs fp32) |
| tiny | Core ML fp16 | 58.3 MB | iOS 17 / macOS 14 | 0.071 |
| tiny | Core ML int8 (asymmetric, per channel) | 29.5 MB | iOS 17 / macOS 14 | 0.124 |
| a1 | ONNX int8 (today) | 99.29 MB | n/a | 1.39 (int8 vs fp32) |
| a1 | Core ML fp16 | 192.7 MB | iOS 17 / macOS 14 | 0.117 |
| a1 | Core ML int8 (asymmetric, per channel) | 96.9 MB | iOS 17 / macOS 14 | 0.306 |

An `.mlpackage` is a directory of three files (`Manifest.json`, `model.mlmodel`, `weights/weight.bin`); the app
already handles that shape for GigaAM Core ML (per-file sha256 pins and `MLModel.compileModel` on device).

### Parity against ONNX Runtime 1.24.2 int8 (CPU_ONLY; GPU and ALL differ in the third digit, see `results.md`)

| model | candidate | token agreement | max / p99 abs logit diff | entity P / R / F1 | items with any difference |
|---|---|---|---|---|---|
| tiny | Core ML fp16 | 99.319% (168 of 24,673) | 1.128 / 0.281 | 0.9733 / 0.9674 / 0.9703 | 49 / 432 |
| tiny | Core ML int8 | 99.331% (165) | 0.991 / 0.277 | 0.9738 / 0.9691 / 0.9714 | 49 / 432 |
| tiny | (ONNX int8 vs ONNX fp32, for scale) | 99.315% (169) | 1.083 / 0.280 | 0.9665 / 0.9716 / 0.9690 | 49 / 432 |
| tiny | Core ML fp16 vs ONNX fp32 | 99.931% (17) | 0.122 / 0.028 | 0.9969 / 0.9961 / 0.9965 | 8 / 432 |
| tiny | Core ML int8 vs Core ML fp16 | 99.838% (40) | 0.264 / 0.063 | 0.9930 / 0.9943 / 0.9937 | 13 / 432 |
| a1 | Core ML fp16 | 99.987% (94 of 721,050) | 1.469 / 0.187 | 0.9916 / 0.9887 / 0.9901 | 17 / 432 |
| a1 | Core ML int8 | 99.987% (97) | 1.298 / 0.199 | 0.9906 / 0.9887 / 0.9896 | 17 / 432 |
| a1 | (ONNX int8 vs ONNX fp32, for scale) | 99.987% (94) | 1.391 / 0.179 | 0.9877 / 0.9911 / 0.9894 | 18 / 432 |
| a1 | Core ML fp16 vs ONNX fp32 | 99.999% (10) | 0.155 / 0.069 | 0.9965 / 0.9970 / 0.9968 | 5 / 432 |
| a1 | Core ML int8 vs Core ML fp16 | 99.996% (27) | 0.681 / 0.090 | 0.9941 / 0.9951 / 0.9946 | 10 / 432 |

Reading: the gap between Core ML and the int8 ONNX file is the quantization noise of the ONNX file, not an
error of Core ML. Core ML fp16 is closer to the fp32 network (99.93% / 99.999% argmax agreement) than the
int8 ONNX file is, and the int8 ONNX file differs from fp32 by as much as Core ML differs from it. Differences
concentrate on low-margin tokens (median top-2 margin at a disagreement 0.19 for tiny) and on span boundaries
(a trailing full stop, a split card number, "квартира" as a house marker); the per-item list is in
`evidence/parity-*-disagreements.json`. CPU_AND_NE gives bit-identical output to CPU_ONLY (see the Neural
Engine finding below); CPU_AND_GPU and ALL (GPU) move logits by up to 0.17 (tiny) and 0.19 (a1) with 99.94%
and 99.999% token agreement against CPU.

### Latency per window (batch 1, median of 60 runs after 10 warm-up, nothing else loading the Mac: 1-minute load 4 to 6)

tiny (ms):

| engine | 32 tokens | 128 | 256 |
|---|---|---|---|
| ONNX Runtime 1.24.2 CPU int8, 1 thread | 0.599 | 2.462 | 6.284 |
| ONNX Runtime 1.24.2 CPU int8, 4 threads | 0.424 | 1.294 | 2.885 |
| Core ML fp16 CPU_ONLY | 0.247 | 1.043 | 2.729 |
| Core ML fp16 CPU_AND_GPU | 1.198 | 1.284 | 1.276 |
| Core ML fp16 CPU_AND_NE | 0.247 | 1.040 | 2.742 |
| Core ML fp16 ALL | 1.180 | 1.361 | 1.272 |
| Core ML int8 CPU_ONLY | 0.243 | 1.070 | 2.787 |
| Core ML int8 CPU_AND_GPU | 1.166 | 1.238 | 1.265 |
| Core ML int8 CPU_AND_NE | 0.244 | 1.025 | 2.720 |
| Core ML int8 ALL | 1.130 | 1.230 | 1.240 |

a1 (ms):

| engine | 32 tokens | 128 | 256 |
|---|---|---|---|
| ONNX Runtime 1.24.2 CPU int8, 1 thread | 8.291 | 31.903 | 67.332 |
| ONNX Runtime 1.24.2 CPU int8, 4 threads | 4.786 | 16.633 | 34.048 |
| Core ML fp16 CPU_ONLY | 3.734 | 9.145 | 18.702 |
| Core ML fp16 CPU_AND_GPU | 3.026 | 4.195 | 6.324 |
| Core ML fp16 CPU_AND_NE | 3.927 | 9.364 | 18.723 |
| Core ML fp16 ALL | 3.144 | 4.182 | 6.269 |
| Core ML int8 CPU_ONLY | 3.785 | 9.277 | 18.381 |
| Core ML int8 CPU_AND_GPU | 3.257 | 4.479 | 6.417 |
| Core ML int8 CPU_AND_NE | 4.100 | 9.338 | 18.261 |
| Core ML int8 ALL | 3.296 | 4.411 | 6.473 |

Cold load plus first prediction (compiles the package, then predicts): a1 0.35 s (CPU_ONLY) to 7.4 s (ALL,
int8); tiny 0.1 to 2.1 s. For a1 Core ML is faster than ONNX Runtime on every unit and length, and the GPU is
the fastest unit (about 10x ONNX Runtime with 1 thread and 5x with 4 threads at 256 tokens). For tiny, Core ML
CPU_ONLY is on par with or faster than ONNX Runtime with 4 threads (0.25 vs 0.42 ms at 32 tokens, 2.73 vs 2.89
ms at 256); the GPU pays about 1.2 ms of fixed cost and only wins at 256 tokens. Both models are far below
10 ms per window, so latency is not a migration risk.

### Neural Engine finding

With the flexible `RangeDim` export, `MLComputePlan` reports 397 of 414 a1 operations as Neural Engine
operations for CPU_AND_NE, but the measured latency and logits are identical to CPU_ONLY (0.000 logit
difference), so the Neural Engine does not run the flexible-shape model. An enumerated-shape export
(`--shape enum:32,64,128,256`, needs iOS 18 / macOS 15 because several inputs are enumerated) does run on the
Neural Engine for a1: 1.6 / 2.4 / 6.0 ms at 32 / 128 / 256 tokens (measured at load average about 60 from other
sessions, so only indicative), with 99.994% token agreement against the CPU result and max logit difference
0.125 (`ane_check.py`; padding to the next bucket with attention mask 0 is exact on CPU, 100% agreement).
For the app's use (short, bursty windows) the flexible export on CPU or GPU is sufficient; the Neural Engine
is an optional later optimization.

## Findings that change how the migration must be done

1. **A1 fp16 produced NaN for every token in the first conversion.** transformers builds the additive
   attention mask as `(1 - mask) * finfo(float32).min`; in an fp16 Core ML program that constant becomes
   minus infinity and `0 * -inf` is NaN. `a1_model.py` uses a finite `-1e4` mask in the export wrapper
   (identical after softmax). Any future conversion of an eager-attention BERT needs the same care. The
   parity run would have caught it, a size check would not.
2. **Symmetric int8 weights crash the process on the GPU.** `linear_symmetric` (zero point 0) at the iOS17 op
   set aborts in MPSGraph ("MLIR pass manager failed", macOS 26.6) when the model is loaded for CPU_AND_GPU or
   ALL. Asymmetric per-channel int8 (`linear`) loads and runs on every compute unit and is what this folder
   ships as "int8". The abort kills the host process, so any app integration must run a load check or use
   asymmetric weights only. `MLComputePlan` introspection of the tiny int8 model on the GPU also aborts
   (reproduced in a child process); prediction works.
3. **iOS 18 target breaks the tiny model.** Converted at the iOS18 op set (native scaled dot product attention),
   `tiny` returns logits that differ from PyTorch by up to 1.5 on windows of 64 tokens or more (CPU_ONLY),
   while the iOS17 op set is correct. Keep the minimum deployment target of the converted tiny model at
   iOS17 / macOS14, or convert it with eager attention. A1 uses eager attention and is correct at both.
4. int8 vs fp16 inside Core ML costs 0.2 to 0.6 percentage points of token agreement and 0.5 percent of
   entity F1 for a half-size package; fp16 is the closer match to the fp32 network.

## Limitations

- The corpus is synthetic and template based; gold labels only support a rough recall figure
  (`gold_overlap_recall` in `parity-*.json`: tiny finds 67% of gold PII values, as a news NER should, a1 89%).
  All parity numbers are model-to-model, not accuracy against humans.
- Measured on one Mac (macOS 26.6). Other chips, older OS versions and iOS devices need their own runs; the
  Neural Engine and GPU numerics differ per chip generation.
- The latency of a flexible-shape package depends on the compile cache; first use compiles on device.
- No Swift integration was built or run: the Python decoding mirrors the app's, but the Swift Core ML path
  (input types, `MLMultiArray` strides, compile, cancellation, resource ownership) is untested.
