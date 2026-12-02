"""Latency per window for Core ML compute units and ONNX Runtime CPU.

  python latency.py --model tiny|a1 [--runs 60] [--lengths 32,128,256]

Median (and p10 / p90) of timed predictions after warm-up, batch 1, real corpus token ids truncated to the
window length. Also records cold load time (load + first prediction) and, where available, the MLComputePlan
device assignment of the operations. Numbers depend on the other load on the machine; the load average is
recorded before and after each model.
"""
from __future__ import annotations

import argparse
import json
import os
import statistics
import time
import warnings

import numpy as np

import common
import corpus
import parity

warnings.filterwarnings("ignore")
UNITS = ["CPU_ONLY", "CPU_AND_GPU", "CPU_AND_NE", "ALL"]


def make_ids(engine, length):
    long_item = max(corpus.generate(), key=lambda i: len(i["text"]))
    ids = engine.encode(long_item["text"])[0].ids
    ids = ids[:length - 1] + [engine.tok.sep]
    assert len(ids) == length, (len(ids), length)
    return ids


def timeit(fn, runs, warmup):
    for _ in range(warmup):
        fn()
    samples = []
    for _ in range(runs):
        t0 = time.perf_counter()
        fn()
        samples.append((time.perf_counter() - t0) * 1000)
    q = np.percentile(samples, [10, 50, 90])
    return {"runs": runs, "median_ms": round(float(q[1]), 3), "p10_ms": round(float(q[0]), 3),
            "p90_ms": round(float(q[2]), 3), "min_ms": round(min(samples), 3)}


_COMPILED = {}


def compiled_path(path):
    """MLComputePlan needs a compiled .mlmodelc; compile once per package into work/compiled."""
    import coremltools as ct

    if path not in _COMPILED:
        _COMPILED[path] = ct.utils.compile_model(str(path), str(common.WORK / "compiled" / (path.stem + ".mlmodelc")))
    return _COMPILED[path]


def dir_bytes(p):
    from pathlib import Path

    return sum(f.stat().st_size for f in Path(p).rglob("*") if f.is_file())


def compute_plan_usage(path, unit):
    """Run the plan query in a child process: MLComputePlan aborts the process for some GPU compilations."""
    import subprocess
    import sys

    r = subprocess.run([sys.executable, __file__, "--plan-worker", f"{path}|{unit}"], capture_output=True, text=True)
    for line in r.stdout.splitlines():
        if line.startswith("PLAN "):
            return json.loads(line[5:])
    return {"plan_query_failed": (r.stderr.strip().splitlines() or [""])[-1][-160:], "returncode": r.returncode}


def _plan_worker(spec):
    from pathlib import Path

    path, unit = spec.split("|")
    print("PLAN " + json.dumps(_compute_plan_usage(Path(path), unit)), flush=True)


def _compute_plan_usage(path, unit):
    import coremltools as ct

    try:
        from coremltools.models.compute_plan import MLComputePlan

        plan = MLComputePlan.load_from_path(str(compiled_path(path)), compute_units=getattr(ct.ComputeUnit, unit))
        program = plan.model_structure.program
        main = program.functions["main"]
        counts = {}
        for op in main.block.operations:
            usage = plan.get_compute_device_usage_for_mlprogram_operation(op)
            if usage is None:
                continue
            name = type(usage.preferred_compute_device).__name__
            counts[name] = counts.get(name, 0) + 1
        return counts
    except Exception as e:  # noqa: BLE001
        return {"unavailable": f"{type(e).__name__}: {str(e)[:120]}"}


def main():
    import coremltools as ct

    ap = argparse.ArgumentParser()
    if len(__import__("sys").argv) > 2 and __import__("sys").argv[1] == "--plan-worker":
        return _plan_worker(__import__("sys").argv[2])
    ap.add_argument("--model", choices=["tiny", "a1"], required=True)
    ap.add_argument("--runs", type=int, default=60)
    ap.add_argument("--warmup", type=int, default=10)
    ap.add_argument("--lengths", default="32,128,256")
    ap.add_argument("--variants", default="fp16,int8")
    ap.add_argument("--units", default=",".join(UNITS))
    ap.add_argument("--suffix", default="")
    args = ap.parse_args()
    key = args.model
    engine = common.Engine(key)
    lengths = [int(x) for x in args.lengths.split(",")]
    result = {"model": key, "runs": args.runs, "warmup": args.warmup, "lengths": lengths,
              "load_average_before": os.getloadavg(), "ort": {}, "coreml": {}}
    base = common.MODELS / key / "onnx"
    int8_name = "model_int8.onnx" if key == "tiny" else "model.int8.onnx"
    for threads in (1, 4):
        session = parity.ort_session(base / int8_name, threads)
        for n in lengths:
            feed = common.feeds(make_ids(engine, n))
            result["ort"][f"threads{threads}_len{n}"] = timeit(lambda: session.run([engine.out_name], feed), args.runs, args.warmup)
        print("ort threads", threads, {k: v["median_ms"] for k, v in result["ort"].items() if k.startswith(f"threads{threads}_")}, flush=True)
        del session
    for variant in args.variants.split(","):
        path = common.WORK / f"{key}-{variant}{args.suffix}.mlpackage"
        for unit in args.units.split(","):
            probe = common.probe_unit(path, unit)
            if not probe["ok"]:
                result["coreml"][f"{variant}_{unit}"] = {"load_or_predict_failed": probe}
                print(variant, unit, "FAILED", probe, flush=True)
                continue
            t0 = time.perf_counter()
            model = ct.models.MLModel(str(path), compute_units=getattr(ct.ComputeUnit, unit))
            feed0 = common.feeds(make_ids(engine, lengths[0]), np.int32)
            model.predict(feed0)
            entry = {"cold_load_plus_first_predict_s": round(time.perf_counter() - t0, 2), "plan": compute_plan_usage(path, unit)}
            for n in lengths:
                feed = common.feeds(make_ids(engine, n), np.int32)
                entry[f"len{n}"] = timeit(lambda: model.predict(feed), args.runs, args.warmup)
            result["coreml"][f"{variant}_{unit}"] = entry
            print(variant, unit, {k: v["median_ms"] for k, v in entry.items() if k.startswith("len")}, entry["plan"], entry["cold_load_plus_first_predict_s"], flush=True)
            del model
    result["compiled_bytes"] = {p.stem: dir_bytes(compiled_path(p)) for p in _COMPILED}
    result["load_average_after"] = os.getloadavg()
    out = common.EVIDENCE / f"latency-{key}{args.suffix}.json"
    out.write_text(json.dumps(result, indent=2))
    print("wrote", out)


if __name__ == "__main__":
    main()
