"""Check that the PyTorch checkpoint used for conversion matches the shipped ONNX files.

  python check_source.py --model tiny|a1

Runs the fp32 PyTorch model on every corpus window and compares with ONNX Runtime fp32 (when the fp32 ONNX of the
pinned revision is in the cache) and with the int8 ONNX the app ships.
"""
import argparse
import json
import warnings
from pathlib import Path

import numpy as np
import torch

import common
import convert
import corpus
import parity

warnings.filterwarnings("ignore")
ap = argparse.ArgumentParser()
ap.add_argument("--model", choices=["tiny", "a1"], required=True)
key = ap.parse_args().model
engine = common.Engine(key)
model, out_name = convert.load_torch(key)
items = corpus.generate()
windows = [w for it in items for w in engine.encode(it["text"])]
torch_logits = []
with torch.no_grad():
    for w in windows:
        ids = torch.tensor([w.ids])
        torch_logits.append(model(ids, torch.ones_like(ids), torch.zeros_like(ids))[0].numpy())
base = common.MODELS / key / "onnx"
report = {"model": key, "windows": len(windows)}
for name, file in (("ort_fp32", "model.onnx"), ("ort_int8", "model_int8.onnx" if key == "tiny" else "model.int8.onnx")):
    path = base / file
    if not path.exists() or (name == "ort_fp32" and path.stat().st_size < 50_000_000):
        continue
    ref = parity.run_ort(parity.ort_session(path), windows, out_name)
    report[f"torch_fp32_vs_{name}"] = {"token": parity.token_agreement(ref, torch_logits, key), "logits": parity.logit_diff(ref, torch_logits)}
    print(f"torch_fp32_vs_{name}", {k: v for k, v in report[f"torch_fp32_vs_{name}"]["logits"].items()}, report[f"torch_fp32_vs_{name}"]["token"]["agreement"])
(common.EVIDENCE / f"check-source-{key}.json").write_text(json.dumps(report, indent=2))
