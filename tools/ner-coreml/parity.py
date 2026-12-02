"""Parity of Core ML models against ONNX Runtime on the exact int8 ONNX files the app ships.

  python parity.py --model tiny|a1 [--units CPU_ONLY,ALL] [--fp32-onnx PATH]

For every unique WordPiece window of the synthetic corpus (windowing mirrors the Swift runtime) the
script runs ONNX Runtime (CPU, 1 intra-op thread, graph optimization ALL, like PIINERRuntime) and
each Core ML variant, then reports per variant:
  token argmax agreement, max / p99 / mean absolute logit difference,
  entity level precision / recall / F1 of the Core ML spans against the ONNX Runtime spans after the
  app decoding (exact start, length and label), the disagreement list.
Only synthetic text is processed.
"""
from __future__ import annotations

import argparse
import json
import os
import time
import warnings
from pathlib import Path

import numpy as np

import common
import corpus

warnings.filterwarnings("ignore")


def ort_session(path: Path, threads: int = 1):
    import onnxruntime as ort

    options = ort.SessionOptions()
    options.intra_op_num_threads = threads
    options.inter_op_num_threads = 1
    options.graph_optimization_level = ort.GraphOptimizationLevel.ORT_ENABLE_ALL
    return ort.InferenceSession(str(path), options, providers=["CPUExecutionProvider"])


def run_ort(session, windows, out_name):
    out = []
    for w in windows:
        out.append(session.run([out_name], common.feeds(w.ids))[0][0])
    return out


def run_coreml(model, windows, out_name):
    out = []
    for w in windows:
        pred = model.predict(common.feeds(w.ids, np.int32))[out_name]
        out.append(np.asarray(pred, dtype=np.float32)[0])
    return out


def token_agreement(ref, cand, key):
    """Fraction of identical argmax decisions: per token (tiny) or per token and head (A1)."""
    total = same = 0
    margins = []
    for r, c in zip(ref, cand):
        if key == "tiny":
            ra, ca = r.argmax(-1), c.argmax(-1)
            total += ra.size
            same += int((ra == ca).sum())
            diff = ra != ca
            if diff.any():
                top2 = np.sort(r[diff], axis=-1)[:, -2:]
                margins += list(top2[:, 1] - top2[:, 0])
        else:
            ra, ca = r.argmax(-1), c.argmax(-1)  # [T, heads]
            total += ra.size
            same += int((ra == ca).sum())
            diff = ra != ca
            if diff.any():
                top2 = np.sort(r, axis=-1)[..., -2:][diff]
                margins += list(top2[:, 1] - top2[:, 0])
    return {"decisions": total, "agree": same, "agreement": same / total, "disagreements": total - same,
            "ref_margin_at_disagreement_median": float(np.median(margins)) if margins else None,
            "ref_margin_at_disagreement_max": float(np.max(margins)) if margins else None}


def logit_diff(ref, cand):
    d = np.concatenate([np.abs(r - c).ravel() for r, c in zip(ref, cand)])
    return {"elements": int(d.size), "max_abs": float(d.max()), "p99_abs": float(np.percentile(d, 99)),
            "p999_abs": float(np.percentile(d, 99.9)), "mean_abs": float(d.mean())}


def overlap(a, b):
    return min(a.end, b.end) > max(a.start, b.start)


def entity_metrics(ref_by_item, cand_by_item, texts):
    tp = fp = fn = 0
    rtp = rfp = rfn = 0
    identical = 0
    diffs = []
    for item_id in ref_by_item:
        ref, cand = ref_by_item[item_id], cand_by_item[item_id]
        rk, ck = {s.key() for s in ref}, {s.key() for s in cand}
        tp += len(rk & ck)
        fp += len(ck - rk)
        fn += len(rk - ck)
        # relaxed: same label and any character overlap
        matched_c = {i for i, c in enumerate(cand) if any(c.label == r.label and overlap(c, r) for r in ref)}
        matched_r = {i for i, r in enumerate(ref) if any(c.label == r.label and overlap(c, r) for c in cand)}
        rtp += len(matched_c)
        rfp += len(cand) - len(matched_c)
        rfn += len(ref) - len(matched_r)
        if rk == ck:
            identical += 1
        else:
            text = texts[item_id]
            diffs.append({"id": item_id,
                          "ort_only": [[s.label, s.start, s.end, text[s.start:s.end]] for s in ref if s.key() not in ck],
                          "coreml_only": [[s.label, s.start, s.end, text[s.start:s.end]] for s in cand if s.key() not in rk]})

    def prf(tp_, fp_, fn_):
        p = tp_ / (tp_ + fp_) if tp_ + fp_ else 1.0
        r = tp_ / (tp_ + fn_) if tp_ + fn_ else 1.0
        return {"precision": p, "recall": r, "f1": 2 * p * r / (p + r) if p + r else 0.0}

    return {"ref_spans": tp + fn, "cand_spans": tp + fp, "exact": prf(tp, fp, fn),
            "relaxed_same_label_overlap": prf(rtp, rfp, rfn),
            "items": len(ref_by_item), "items_identical": identical, "items_different": len(diffs)}, diffs


def gold_recall(by_item, gold):
    hit = total = 0
    for item_id, spans in by_item.items():
        for start, end, _kind in gold[item_id]:
            total += 1
            hit += any(min(s.end, end) > max(s.start, start) for s in spans)
    return {"gold_values": total, "overlapped_by_any_span": hit, "rate": hit / total if total else None}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--model", choices=["tiny", "a1"], required=True)
    ap.add_argument("--units", default="CPU_ONLY,ALL")
    ap.add_argument("--variants", default="fp16,int8")
    ap.add_argument("--suffix", default="", help="e.g. -fixed256 for another Core ML export shape")
    ap.add_argument("--fp32-onnx", default=None)
    ap.add_argument("--limit", type=int, default=0)
    args = ap.parse_args()
    import coremltools as ct

    key = args.model
    common.EVIDENCE.mkdir(parents=True, exist_ok=True)
    report = {"model": key, "pinned_files": common.verify_pinned(key)}
    print("sha256 and sizes match the descriptor:", {k: v["matches_descriptor"] for k, v in report["pinned_files"].items()}, flush=True)

    items = corpus.generate()
    if args.limit:
        items = items[:args.limit]
    assert all(ord(c) <= 0xFFFF for it in items for c in it["text"]), "corpus must stay in the BMP"
    (common.EVIDENCE / "corpus.jsonl").write_text("\n".join(json.dumps(i, ensure_ascii=False) for i in items) + "\n", encoding="utf-8")
    texts = {i["id"]: i["text"] for i in items}
    gold = {i["id"]: i["gold"] for i in items}
    engine = common.Engine(key)
    item_windows = {i["id"]: engine.encode(i["text"]) for i in items}
    flat = [w for ws in item_windows.values() for w in ws]
    report["corpus"] = {"items": len(items), "windows": len(flat), "tokens": sum(len(w.ids) for w in flat),
                        "max_window_tokens": max(len(w.ids) for w in flat),
                        "items_with_multiple_windows": sum(len(ws) > 1 for ws in item_windows.values()),
                        "sentences": sum(1 for i in items if i["id"].startswith(("pii", "clean")))}
    print(report["corpus"], flush=True)

    def spans_for(logits):
        out, cursor = {}, 0
        for item_id, ws in item_windows.items():
            out[item_id] = engine.spans(ws, logits[cursor:cursor + len(ws)])
            cursor += len(ws)
        return out

    # reference: ONNX Runtime 1.24.2, int8 file pinned by the app
    import onnxruntime as ort

    report["onnxruntime"] = ort.__version__
    base = common.MODELS / key / "onnx"
    int8_name = "model_int8.onnx" if key == "tiny" else "model.int8.onnx"
    t0 = time.time()
    ort_int8 = run_ort(ort_session(base / int8_name), flat, engine.out_name)
    report["ort_int8_seconds"] = round(time.time() - t0, 2)
    ref_spans = spans_for(ort_int8)
    report["gold_overlap_recall"] = {"ort_int8": gold_recall(ref_spans, gold)}
    report["span_totals"] = {"ort_int8": sum(len(v) for v in ref_spans.values())}

    comparisons = {}
    all_diffs = {}

    def compare(name, ref, cand, ref_spans_, cand_spans_):
        entry = {"token": token_agreement(ref, cand, key), "logits": logit_diff(ref, cand)}
        entry["entities"], diffs = entity_metrics(ref_spans_, cand_spans_, texts)
        comparisons[name] = entry
        all_diffs[name] = diffs
        print(name, json.dumps({"agree": round(entry["token"]["agreement"], 6), "max": round(entry["logits"]["max_abs"], 4),
                                "p99": round(entry["logits"]["p99_abs"], 4), "f1": round(entry["entities"]["exact"]["f1"], 5),
                                "items_diff": entry["entities"]["items_different"]}), flush=True)

    fp32_path = Path(args.fp32_onnx) if args.fp32_onnx else base / "model.onnx"
    ort_fp32 = fp32_spans = None
    if fp32_path.exists() and fp32_path.stat().st_size > 50_000_000:
        ort_fp32 = run_ort(ort_session(fp32_path), flat, engine.out_name)
        fp32_spans = spans_for(ort_fp32)
        report["gold_overlap_recall"]["ort_fp32"] = gold_recall(fp32_spans, gold)
        compare("ort_int8_vs_ort_fp32", ort_fp32, ort_int8, fp32_spans, ref_spans)

    cm_logits = {}
    cm_spans = {}
    for unit in args.units.split(","):
        for variant in args.variants.split(","):
            path = common.WORK / f"{key}-{variant}{args.suffix}.mlpackage"
            probe = common.probe_unit(path, unit)
            if not probe["ok"]:
                report.setdefault("coreml_failed", {})[f"{variant}_{unit}"] = probe
                print("SKIPPED (load or predict aborts)", variant, unit, probe, flush=True)
                continue
            model = ct.models.MLModel(str(path), compute_units=getattr(ct.ComputeUnit, unit))
            t0 = time.time()
            logits = run_coreml(model, flat, engine.out_name)
            name = f"coreml_{variant}_{unit}"
            cm_logits[name] = logits
            cm_spans[name] = spans_for(logits)
            report["gold_overlap_recall"][name] = gold_recall(cm_spans[name], gold)
            report["span_totals"][name] = sum(len(v) for v in cm_spans[name].values())
            comparisons_before = len(comparisons)
            compare(f"{name}_vs_ort_int8", ort_int8, logits, ref_spans, cm_spans[name])
            if ort_fp32 is not None:
                compare(f"{name}_vs_ort_fp32", ort_fp32, logits, fp32_spans, cm_spans[name])
            report.setdefault("coreml_predict_seconds", {})[name] = round(time.time() - t0, 2)
            del model
    for unit in args.units.split(","):
        a, b = f"coreml_fp16_{unit}", f"coreml_int8_{unit}"
        if a in cm_logits and b in cm_logits:
            compare(f"{b}_vs_{a}", cm_logits[a], cm_logits[b], cm_spans[a], cm_spans[b])
    units = args.units.split(",")
    for other in units[1:]:
        for variant in args.variants.split(","):
            a, b = f"coreml_{variant}_{units[0]}", f"coreml_{variant}_{other}"
            if a in cm_logits and b in cm_logits:
                compare(f"{b}_vs_{a}", cm_logits[a], cm_logits[b], cm_spans[a], cm_spans[b])
    report["comparisons"] = comparisons
    out = common.EVIDENCE / f"parity-{key}{args.suffix}.json"
    out.write_text(json.dumps(report, indent=2, ensure_ascii=False))
    (common.EVIDENCE / f"parity-{key}{args.suffix}-disagreements.json").write_text(json.dumps(all_diffs, indent=1, ensure_ascii=False))
    print("wrote", out)


if __name__ == "__main__":
    main()
