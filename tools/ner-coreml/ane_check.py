"""Does the Neural Engine run the enumerated-shape export, and how far do its logits move?

  python convert.py --model a1 --target iOS18 --shape enum:32,64,128,256
  python ane_check.py --model a1

Windows from the corpus are padded to the next enumerated length (pad id 0, attention_mask 0, as a runtime
would), then run on CPU_ONLY and CPU_AND_NE of the enumerated export and compared with the flexible-shape
export (CPU_ONLY) on the real, unpadded length. Writes evidence/ane-check-<model>.json.
"""
from __future__ import annotations

import argparse
import json

import numpy as np

import common
import corpus
import parity

BUCKETS = (32, 64, 128, 256)


def main():
    import coremltools as ct

    ap = argparse.ArgumentParser()
    ap.add_argument("--model", choices=["tiny", "a1"], required=True)
    ap.add_argument("--limit", type=int, default=120)
    args = ap.parse_args()
    engine = common.Engine(args.model)
    windows = [w for it in corpus.generate() for w in engine.encode(it["text"])][: args.limit]
    flex = ct.models.MLModel(str(common.WORK / f"{args.model}-fp16.mlpackage"), compute_units=ct.ComputeUnit.CPU_ONLY)
    enum_path = str(common.WORK / f"{args.model}-fp16-enum.mlpackage")
    cpu = ct.models.MLModel(enum_path, compute_units=ct.ComputeUnit.CPU_ONLY)
    ne = ct.models.MLModel(enum_path, compute_units=ct.ComputeUnit.CPU_AND_NE)
    out = engine.out_name
    ref, got_cpu, got_ne = [], [], []
    for w in windows:
        n = len(w.ids)
        bucket = next(b for b in BUCKETS if b >= n)
        ids = np.zeros((1, bucket), np.int32)
        ids[0, :n] = w.ids
        mask = np.zeros((1, bucket), np.int32)
        mask[0, :n] = 1
        feed = {"input_ids": ids, "attention_mask": mask, "token_type_ids": np.zeros((1, bucket), np.int32)}
        real = {"input_ids": ids[:, :n], "attention_mask": mask[:, :n], "token_type_ids": np.zeros((1, n), np.int32)}
        ref.append(np.asarray(flex.predict(real)[out], dtype=np.float32)[0])
        got_cpu.append(np.asarray(cpu.predict(feed)[out], dtype=np.float32)[0][:n])
        got_ne.append(np.asarray(ne.predict(feed)[out], dtype=np.float32)[0][:n])
    report = {"model": args.model, "windows": len(windows)}
    for name, got in (("enum_cpu_padded_vs_flexible_cpu", got_cpu), ("enum_ane_padded_vs_flexible_cpu", got_ne), ("enum_ane_vs_enum_cpu", None)):
        a, b = (got_cpu, got_ne) if got is None else (ref, got)
        report[name] = {"token": parity.token_agreement(a, b, args.model), "logits": parity.logit_diff(a, b)}
        print(name, round(report[name]["token"]["agreement"], 6), round(report[name]["logits"]["max_abs"], 4), round(report[name]["logits"]["p99_abs"], 4), flush=True)
    (common.EVIDENCE / f"ane-check-{args.model}.json").write_text(json.dumps(report, indent=2))


if __name__ == "__main__":
    main()
