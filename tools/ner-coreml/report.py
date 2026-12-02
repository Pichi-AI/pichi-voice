"""Print the result tables (Markdown) from the JSON evidence written by convert/parity/latency/check_source.

  python report.py > results.md
"""
from __future__ import annotations

import json

import common

REFS = ("ort_int8", "ort_fp32")


def load(name):
    path = common.EVIDENCE / name
    return json.loads(path.read_text()) if path.exists() else None


def pct(x):
    return f"{100 * x:.3f}%"


def main():
    for key in ("tiny", "a1"):
        conv, par, lat, src = (load(f"{n}-{key}.json") for n in ("convert", "parity", "latency", "check-source"))
        enum_lat, ane = load(f"latency-{key}-enum.json"), load(f"ane-check-{key}.json")
        print(f"\n## {key}\n")
        if conv:
            print("| variant | size | min OS (spec) | max abs diff vs torch fp32 (random windows) |\n|---|---|---|---|")
            for v, i in conv["variants"].items():
                print(f"| {v} | {i['bytes'] / 1e6:.1f} MB | {i['minimum_os']} | {max(i['max_abs_diff_vs_torch_fp32_random_windows']):.3f} |")
        if src:
            print("\nSource check (torch fp32 checkpoint against ONNX Runtime):\n")
            for k, v in src.items():
                if k.startswith("torch_fp32_vs"):
                    print(f"- {k}: token agreement {pct(v['token']['agreement'])}, max |dlogit| {v['logits']['max_abs']:.2e}")
        if par:
            print(f"\nCorpus: {par['corpus']}\n")
            print("| comparison | token agreement | max abs dlogit | p99 abs dlogit | exact entity P | R | F1 | items differing |\n|---|---|---|---|---|---|---|---|")
            for name, c in par["comparisons"].items():
                e = c["entities"]
                print(f"| {name} | {pct(c['token']['agreement'])} ({c['token']['disagreements']}/{c['token']['decisions']}) | {c['logits']['max_abs']:.3f} | "
                      f"{c['logits']['p99_abs']:.3f} | {e['exact']['precision']:.4f} | {e['exact']['recall']:.4f} | {e['exact']['f1']:.4f} | {e['items_different']}/{e['items']} |")
        if lat:
            lengths = lat["lengths"]
            print(f"\nLatency, median ms per window (batch 1, {lat['runs']} runs after {lat['warmup']} warm-up), load average before/after {lat['load_average_before'][0]:.1f}/{lat['load_average_after'][0]:.1f}\n")
            print("| engine | " + " | ".join(f"len {n}" for n in lengths) + " | cold load+first | ops placement |\n|---|" + "---|" * (len(lengths) + 2))
            ort_threads = sorted({k.split("_")[0] for k in lat["ort"]})
            for t in ort_threads:
                print(f"| ORT 1.24.2 CPU int8 {t} | " + " | ".join(str(lat["ort"][f"{t}_len{n}"]["median_ms"]) for n in lengths) + " | | |")
            for k, v in lat["coreml"].items():
                if "load_or_predict_failed" in v:
                    print(f"| Core ML {k} | FAILED | | | | |")
                    continue
                print(f"| Core ML {k} | " + " | ".join(str(v[f"len{n}"]["median_ms"]) for n in lengths) + f" | {v['cold_load_plus_first_predict_s']} s | {' '.join(str(v['plan']).split())[:90]} |")
        if enum_lat:
            print(f"\nEnumerated-shape export (iOS18 spec, buckets 32/64/128/256), median ms, load average before/after "
                  f"{enum_lat['load_average_before'][0]:.1f}/{enum_lat['load_average_after'][0]:.1f}\n")
            print("| engine | " + " | ".join(f"len {n}" for n in enum_lat["lengths"]) + " |\n|---|" + "---|" * len(enum_lat["lengths"]))
            for k, v in enum_lat["coreml"].items():
                if "load_or_predict_failed" not in v:
                    print(f"| Core ML {k} (enum) | " + " | ".join(str(v[f"len{n}"]["median_ms"]) for n in enum_lat["lengths"]) + " |")
        if ane:
            print("\nNeural Engine check on the enumerated export (padded windows):\n")
            for k, v in ane.items():
                if isinstance(v, dict):
                    print(f"- {k}: token agreement {pct(v['token']['agreement'])}, max |dlogit| {v['logits']['max_abs']:.3f}, p99 {v['logits']['p99_abs']:.3f}")


if __name__ == "__main__":
    main()
