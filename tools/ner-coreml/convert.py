"""Convert the two Pichi PII NER checkpoints to Core ML ML Programs.

  python convert.py --model tiny|a1 [--target iOS17] [--probe-targets]

Outputs (under work/): <key>-fp16.mlpackage and <key>-int8.mlpackage, plus
evidence/convert-<key>.json with sizes, spec versions, conversion times and sanity diffs.
The Core ML models keep the ONNX interface: input_ids, attention_mask, token_type_ids as
int32 [1, T] with T flexible in 1...256, and logits / ner_logits as float outputs.
"""
from __future__ import annotations

import argparse
import json
import os
import shutil
import time
import warnings
from pathlib import Path

import numpy as np
import torch

import common

warnings.filterwarnings("ignore")
os.environ.setdefault("TOKENIZERS_PARALLELISM", "false")

TARGETS = {"iOS15": "iOS15", "iOS16": "iOS16", "iOS17": "iOS17", "iOS18": "iOS18"}
MACOS_FOR_IOS = {"iOS15": "macOS 12", "iOS16": "macOS 13", "iOS17": "macOS 14", "iOS18": "macOS 15"}
SPEC_TO_OS = {6: "iOS15/macOS12", 7: "iOS16/macOS13", 8: "iOS17/macOS14", 9: "iOS18/macOS15"}


def dir_size(path: Path) -> int:
    return sum(f.stat().st_size for f in path.rglob("*") if f.is_file())


def load_torch(key: str):
    from transformers import AutoConfig, BertForTokenClassification

    if key == "tiny":
        src = common.MODELS / "tiny-src"
        config = AutoConfig.from_pretrained(common.MODELS / "tiny" / "config.json")
        model = BertForTokenClassification(config)
        try:
            model.config._attn_implementation = "eager"
        except Exception:
            pass
        state = torch.load(src / "pytorch_model.bin", map_location="cpu", weights_only=True)
        missing, unexpected = model.load_state_dict(state, strict=False)
        bad_missing = [k for k in missing if "position_ids" not in k]
        bad_unexpected = [k for k in unexpected if "position_ids" not in k]
        assert not bad_missing and not bad_unexpected, (bad_missing, bad_unexpected)
        model.eval()

        class Wrapper(torch.nn.Module):
            def __init__(self, m):
                super().__init__()
                self.m = m

            def forward(self, input_ids, attention_mask, token_type_ids):
                return self.m(input_ids=input_ids, attention_mask=attention_mask,
                              token_type_ids=token_type_ids).logits

        return Wrapper(model).eval(), "logits"
    import a1_model

    full = a1_model.A1Model.from_directory(common.MODELS / "a1")
    wrapper = a1_model.A1ExportWrapper(full).eval()
    # The export wrapper must equal the released module's first output exactly.
    ids = torch.randint(5, 1000, (1, 40))
    ones, zeros = torch.ones_like(ids), torch.zeros_like(ids)
    with torch.no_grad():
        diff = (full(ids, ones, zeros)[0] - wrapper(ids, ones, zeros)).abs().max().item()
    assert diff == 0.0, diff
    return wrapper, "ner_logits"


QUANT_MODES = {
    # Asymmetric per-channel int8 loads on every compute unit. Symmetric int8 (zero point 0) at the iOS17 op
    # set aborts the process in MPSGraph ("MLIR pass manager failed") on CPU_AND_GPU / ALL on macOS 26.6.
    "asym": dict(mode="linear", dtype="int8", granularity="per_channel"),
    "sym": dict(mode="linear_symmetric", dtype="int8", granularity="per_channel"),
}


def convert_variant(traced, out_name: str, target: str, quantize, shape_mode: str):
    import coremltools as ct
    from coremltools.optimize.coreml import OpLinearQuantizerConfig, OptimizationConfig, linear_quantize_weights

    if shape_mode == "range":
        shape = (1, ct.RangeDim(1, 256, default=64))
    elif shape_mode.startswith("enum:"):
        # Enumerated shapes are what the Neural Engine can use; the caller pads a window up to its bucket.
        sizes = [int(x) for x in shape_mode.split(":")[1].split(",")]
        shape = ct.EnumeratedShapes(shapes=[(1, n) for n in sizes], default=(1, sizes[0]))
    else:
        shape = (1, int(shape_mode.split(":")[1]))
    inputs = [ct.TensorType(name=n, shape=shape, dtype=np.int32) for n in ("input_ids", "attention_mask", "token_type_ids")]
    t0 = time.time()
    ml = ct.convert(traced, inputs=inputs, outputs=[ct.TensorType(name=out_name)], convert_to="mlprogram",
                    compute_precision=ct.precision.FLOAT16, minimum_deployment_target=getattr(ct.target, target))
    convert_s = time.time() - t0
    if quantize:
        config = OptimizationConfig(global_config=OpLinearQuantizerConfig(weight_threshold=512, **QUANT_MODES[quantize]))
        t0 = time.time()
        ml = linear_quantize_weights(ml, config)
        convert_s += time.time() - t0
    return ml, convert_s


def save(ml, path: Path) -> dict:
    if path.exists():
        shutil.rmtree(path)
    ml.save(str(path))
    return {"bytes": dir_size(path), "spec_version": ml.get_spec().specificationVersion}


def main():
    import coremltools as ct

    ap = argparse.ArgumentParser()
    ap.add_argument("--model", choices=["tiny", "a1"], required=True)
    ap.add_argument("--target", default="iOS17", choices=list(TARGETS))
    ap.add_argument("--shape", default="range", help="range (1...256), enum:32,64,128,256 or fixed:N (fixed does not convert with coremltools 9.0)")
    ap.add_argument("--also-sym", action="store_true", help="also write the symmetric int8 variant (GPU-unsafe, kept for evidence)")
    ap.add_argument("--probe-targets", action="store_true", help="try every deployment target and record success")
    args = ap.parse_args()
    key = args.model
    common.WORK.mkdir(parents=True, exist_ok=True)
    common.EVIDENCE.mkdir(parents=True, exist_ok=True)

    torch.set_num_threads(4)
    torch.manual_seed(0)
    model, out_name = load_torch(key)
    # For a fixed-shape export the trace must use that length, otherwise shape constants disagree.
    example = torch.randint(5, 1000, (1, int(args.shape.split(":")[1]) if args.shape.startswith("fixed:") else 64))
    inputs = (example, torch.ones_like(example), torch.zeros_like(example))
    with torch.no_grad():
        traced = torch.jit.trace(model, inputs, strict=False)
    report = {"model": key, "coremltools": ct.__version__, "torch": torch.__version__, "shape": args.shape,
              "target": args.target, "variants": {}}
    suffix = "" if args.shape == "range" else ("-enum" if args.shape.startswith("enum:") else "-" + args.shape.replace(":", ""))
    check_lengths = [int(x) for x in args.shape.split(":")[1].split(",")] if args.shape.startswith("enum:") else (8, 64, 200, 256)
    variants = [("fp16", None), ("int8", "asym")] + ([("int8sym", "sym")] if args.also_sym else [])
    for variant, quantize in variants:
        ml, seconds = convert_variant(traced, out_name, args.target, quantize, args.shape)
        path = common.WORK / f"{key}-{variant}{suffix}.mlpackage"
        info = save(ml, path)
        info.update({"convert_seconds": round(seconds, 1), "path": str(path), "minimum_os": SPEC_TO_OS.get(info["spec_version"])})
        # Sanity: Core ML (CPU) against fp32 PyTorch on random windows of several lengths.
        loaded = ct.models.MLModel(str(path), compute_units=ct.ComputeUnit.CPU_ONLY)
        diffs = []
        for n in check_lengths:
            ids = torch.randint(5, 1000, (1, n))
            with torch.no_grad():
                ref = model(ids, torch.ones_like(ids), torch.zeros_like(ids)).numpy()
            pred = loaded.predict({"input_ids": ids.numpy().astype(np.int32),
                                   "attention_mask": np.ones((1, n), np.int32),
                                   "token_type_ids": np.zeros((1, n), np.int32)})[out_name]
            diffs.append(float(np.abs(pred.reshape(ref.shape) - ref).max()))
        info["max_abs_diff_vs_torch_fp32_random_windows"] = diffs
        report["variants"][variant] = info
        print(key, variant, info, flush=True)
    if args.probe_targets:
        probe = {}
        for target in TARGETS:
            for variant, quantize in variants:
                try:
                    ml, seconds = convert_variant(traced, out_name, target, quantize, args.shape)
                    spec = ml.get_spec().specificationVersion
                    tmp = common.WORK / f"probe-{key}-{variant}-{target}.mlpackage"
                    save(ml, tmp)
                    size = dir_size(tmp)
                    shutil.rmtree(tmp)
                    probe[f"{variant}@{target}"] = {"ok": True, "spec_version": spec, "bytes": size,
                                                    "convert_seconds": round(seconds, 1)}
                except Exception as e:  # noqa: BLE001 - record any converter refusal
                    probe[f"{variant}@{target}"] = {"ok": False, "error": f"{type(e).__name__}: {str(e)[:300]}"}
                print("probe", key, variant, target, probe[f"{variant}@{target}"], flush=True)
        report["probe_targets"] = probe
    (common.EVIDENCE / f"convert-{key}{suffix}.json").write_text(json.dumps(report, indent=2))


if __name__ == "__main__":
    main()
