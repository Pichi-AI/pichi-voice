"""Shared helpers for the NER Core ML feasibility study.

The tokenizers, windowing and decoding below mirror, line by line, the Swift sources in
Vendor/PichiGigaAM/Sources/PichiTextPrivacy/ (PIIWordPieceTokenizer.swift,
PIIIndependentBIOAdapter.swift, PIINERRuntime.swift) at commit 0f8e7c11. Offsets are UTF-16
code units, like NSRange. Only synthetic text is ever processed.
"""
from __future__ import annotations

import hashlib
import json
import math
import os
import unicodedata
from dataclasses import dataclass, field
from pathlib import Path

import numpy as np

CACHE = Path(os.environ.get("NER_COREML_CACHE", Path.home() / ".pichi-test-infra/ner-coreml-cache"))
MODELS = CACHE / "models"
WORK = Path(os.environ.get("NER_COREML_WORK", Path(__file__).resolve().parent / "work"))
EVIDENCE = Path(os.environ.get("NER_COREML_EVIDENCE", WORK / "evidence"))

# Pinned artifacts, copied from PIIModelDescriptor.swift.
DESCRIPTORS = {
    "tiny": {
        "id": "rubert-tiny-news-int8",
        "format": "tokenBIO",
        "files": {
            "onnx/model_int8.onnx": (29_252_719, "94cebd8ab912cf48c391530131b31445fdbad9bf85d6549e9573f831acc3e8cf"),
            "vocab.txt": (1_080_667, "f056a69b097422652053bf87565c35543e5d81540ca4b7dddd28de4157a969e0"),
            "config.json": (1_083, "a7e67406eca35258f8f566663c38ec5a543d4a467b57af28b83a6ab9c01c46ce"),
        },
        "input_names": ["input_ids", "attention_mask", "token_type_ids"],
        "output": "logits",
    },
    "a1": {
        "id": "ru-pii-ner-a1-int8",
        "format": "independentBIO",
        "files": {
            "onnx/model.int8.onnx": (99_291_021, "0884223eaec3ceb4be4b196df0aafd641e23a728996c885f45820ff799262185"),
            "tokenizer.json": (386_758, "faf2155893824596549e4081c7c287e5b7df23479778548ccf9333c6a97ea36a"),
            "model.json": (5_502, "fcbddcce66276b51cb7590574c8231f47d73a590199a213446c996a51b8e643b"),
            "inference_config.json": (1_165, "a87282d358803255e9019ac5b9b8fd4a04f8bc09cf44dc56a57a32e93976f3d0"),
        },
        "input_names": ["input_ids", "attention_mask", "token_type_ids"],
        "output": "ner_logits",
    },
}


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while chunk := f.read(1 << 20):
            h.update(chunk)
    return h.hexdigest()


def verify_pinned(key: str) -> dict:
    """Verify size and sha256 of every artifact the app descriptor pins."""
    result = {}
    for rel, (size, digest) in DESCRIPTORS[key]["files"].items():
        path = MODELS / key / rel
        actual_size = path.stat().st_size
        actual = sha256_file(path)
        ok = actual_size == size and actual == digest
        result[rel] = {"bytes": actual_size, "sha256": actual, "matches_descriptor": ok}
        if not ok:
            raise SystemExit(f"checksum mismatch for {key}/{rel}: {actual_size} {actual}")
    return result


# ---------------------------------------------------------------- Swift CharacterSet mirrors
def _cat(ch: str) -> str:
    return unicodedata.category(ch)


def is_whitespace_newline(ch: str) -> bool:
    return _cat(ch).startswith("Z") or ord(ch) in (9, 10, 11, 12, 13, 0x85)


def is_punctuation(ch: str) -> bool:
    return _cat(ch).startswith("P")


def is_symbol(ch: str) -> bool:
    return _cat(ch).startswith("S")


def is_control(ch: str) -> bool:
    return _cat(ch) == "Cc"


def is_letter(ch: str) -> bool:
    c = _cat(ch)
    return c[0] in "LM"


def utf16_len(ch: str) -> int:
    return 2 if ord(ch) > 0xFFFF else 1


def is_cjk_basic(v: int) -> bool:
    return 0x4E00 <= v <= 0x9FFF


# ---------------------------------------------------------------- tiny (tokenBIO) tokenizer
@dataclass
class Word:
    text: str
    start: int
    length: int
    ids: list[int]


@dataclass
class EncodedWindow:
    ids: list[int]
    word_of: list[int]
    words: list[Word]
    core: range


class TinyTokenizer:
    MAX_TOKENS = 256

    def __init__(self, vocab_text: str):
        vocab: dict[str, int] = {}
        for i, line in enumerate(vocab_text.split("\n")):
            token = line.strip("\r\n")
            if token:
                vocab[token] = i
        self.vocab = vocab
        self.cls, self.sep, self.unk = vocab["[CLS]"], vocab["[SEP]"], vocab["[UNK]"]

    def words(self, text: str) -> list[Word]:
        result: list[Word] = []
        current = ""
        begin = 0
        offset = 0

        def append(word, start, length):
            if word:
                result.append(Word(word, start, length, self.pieces(word)))

        for ch in text:
            width = utf16_len(ch)
            ws = is_whitespace_newline(ch)
            punct = is_punctuation(ch) or is_symbol(ch)
            cjk = is_cjk_basic(ord(ch))
            if ws or punct or cjk:
                append(current, begin, offset - begin)
                current = ""
                if punct or cjk:
                    append(ch, offset, width)
                begin = offset + width
            elif not is_control(ch):
                if not current:
                    begin = offset
                current += ch
            offset += width
        append(current, begin, offset - begin)
        return result

    def pieces(self, word: str) -> list[int]:
        chars = list(word)
        if len(chars) > 100:
            return [self.unk]
        start = 0
        ids: list[int] = []
        while start < len(chars):
            end = len(chars)
            found = None
            while end > start:
                part = "".join(chars[start:end])
                key = ("" if start == 0 else "##") + part
                if key in self.vocab:
                    found = self.vocab[key]
                    break
                end -= 1
            if found is None:
                return [self.unk]
            ids.append(found)
            start = end
        return ids

    def windows(self, words: list[Word]) -> list[EncodedWindow]:
        if not words:
            return []
        capacity = self.MAX_TOKENS - 2
        out: list[EncodedWindow] = []
        core_start = 0
        while core_start < len(words):
            core_end = core_start
            core_tokens = 0
            while core_end < len(words) and core_tokens + len(words[core_end].ids) <= 190:
                core_tokens += len(words[core_end].ids)
                core_end += 1
            if core_end == core_start:
                core_end += 1
                core_tokens = len(words[core_start].ids)
            lo = core_start
            count = core_tokens
            while lo > 0 and count + len(words[lo - 1].ids) <= min(capacity, core_tokens + 32):
                lo -= 1
                count += len(words[lo].ids)
            hi = core_end
            while hi < len(words) and count + len(words[hi].ids) <= capacity:
                count += len(words[hi].ids)
                hi += 1
            ids = [self.cls]
            word_of = [-1]
            for i in range(lo, hi):
                ids += words[i].ids
                word_of += [i - lo] * len(words[i].ids)
            ids.append(self.sep)
            word_of.append(-1)
            out.append(EncodedWindow(ids, word_of, words[lo:hi], range(core_start - lo, core_end - lo)))
            core_start = core_end
        return out


@dataclass
class Span:
    start: int
    length: int
    label: str
    score: float

    @property
    def end(self) -> int:
        return self.start + self.length

    def key(self):
        return (self.start, self.length, self.label)


def decode_token_bio(logits: np.ndarray, labels: list[str], window: EncodedWindow):
    """PIINERRuntime.decode: per-word majority vote over WordPiece argmax. Returns predictions."""
    n_words = len(window.words)
    votes = [dict() for _ in range(n_words)]
    order = [[] for _ in range(n_words)]
    first_b = [False] * n_words
    scores = [0.0] * n_words
    counts = [0] * n_words
    for token in range(len(window.ids)):
        word = window.word_of[token]
        if word < 0:
            continue
        values = logits[token].astype(np.float64)
        winner = int(np.argmax(logits[token]))  # first maximum wins, like Swift max(by:)
        raw = labels[winner]
        entity = "O" if raw == "O" else raw[2:]
        if entity not in votes[word]:
            order[word].append(entity)
        votes[word][entity] = votes[word].get(entity, 0) + 1
        if counts[word] == 0:
            first_b[word] = raw.startswith("B-")
        peak = float(logits[token][winner])
        denominator = 0.0
        for v in logits[token].astype(np.float32):
            denominator += math.exp(float(v) - peak)
        scores[word] += 1 / denominator
        counts[word] += 1
    predictions = []
    for word in window.core:
        entity = "O"
        best = -1
        for candidate in order[word]:
            count = votes[word].get(candidate, 0)
            if count > best or (count == best and entity == "O" and candidate != "O"):
                entity, best = candidate, count
        w = window.words[word]
        if len(w.text) == 1 and all(is_letter(c) for c in w.text):
            entity = "O"
        predictions.append((w.start, w.length, entity, first_b[word], scores[word] / counts[word] if counts[word] else 0.0))
    return predictions


def spans_from_predictions(predictions) -> list[Span]:
    spans: list[Span] = []
    current = None  # [start, end, label, sum, count]

    def flush():
        nonlocal current
        if current:
            spans.append(Span(current[0], current[1] - current[0], current[2], current[3] / current[4]))
        current = None

    for start, length, label, starts_entity, score in predictions:
        if label == "O":
            flush()
            continue
        if starts_entity or current is None or current[2] != label:
            flush()
            current = [start, start + length, label, score, 1]
        else:
            current[0] = min(current[0], start)
            current[1] = max(current[1], start + length)
            current[3] += score
            current[4] += 1
    flush()
    return spans


# ---------------------------------------------------------------- A1 (independentBIO) tokenizer
@dataclass
class TokenWindow:
    ids: list[int]
    offsets: list[tuple[int, int]]  # (location, length)


SPECIAL_TOKENS = ["[PAD]", "[UNK]", "[CLS]", "[SEP]", "[MASK]"]


def is_bert_boundary(v: int) -> bool:
    ch = chr(v)
    return (is_punctuation(ch) or 33 <= v <= 47 or 58 <= v <= 64 or 91 <= v <= 96 or 123 <= v <= 126
            or 0x4E00 <= v <= 0x9FFF or 0x3400 <= v <= 0x4DBF or 0x20000 <= v <= 0x2A6DF
            or 0x2A700 <= v <= 0x2B73F or 0x2B740 <= v <= 0x2B81F or 0x2B820 <= v <= 0x2CEAF
            or 0xF900 <= v <= 0xFAFF or 0x2F800 <= v <= 0x2FA1F)


class A1Tokenizer:
    MAX_TOKENS = 256

    def __init__(self, tokenizer_json: bytes):
        config = json.loads(tokenizer_json)
        m, n, p = config["model"], config["normalizer"], config["pre_tokenizer"]
        assert m["type"] == "WordPiece" and m["unk_token"] == "[UNK]" and m["continuing_subword_prefix"] == "##"
        assert m["max_input_chars_per_word"] == 100 and n["type"] == "BertNormalizer" and n["clean_text"]
        assert n["handle_chinese_chars"] and n.get("strip_accents") is not True and not n["lowercase"]
        assert p["type"] == "BertPreTokenizer"
        self.vocab = m["vocab"]
        self.cls, self.sep, self.unk = self.vocab["[CLS]"], self.vocab["[SEP]"], self.vocab["[UNK]"]

    def windows(self, text: str) -> list[TokenWindow]:
        scalars = []  # (char, offset, width)
        offset = 0
        for ch in text:
            width = utf16_len(ch)
            cat = _cat(ch)
            keep = True
            if ord(ch) == 0 or ord(ch) == 0xFFFD:
                keep = False
            elif cat in ("Cc", "Cf") and ch not in "\t\n\r":
                keep = False
            if keep:
                scalars.append((ch, offset, width))
            offset += width
        tokens: list[tuple[int, tuple[int, int]]] = []
        cursor = 0
        n = len(scalars)
        while cursor < n:
            if is_whitespace_newline(scalars[cursor][0]):
                cursor += 1
                continue
            matched = False
            for token in SPECIAL_TOKENS:
                k = len(token)
                if cursor + k <= n and all(scalars[cursor + i][0] == token[i] for i in range(k)):
                    first, last = scalars[cursor], scalars[cursor + k - 1]
                    if last[1] + last[2] - first[1] == len(token) and token in self.vocab:
                        tokens.append((self.vocab[token], (first[1], last[1] + last[2] - first[1])))
                        cursor += k
                        matched = True
                        break
            if matched:
                continue
            start = cursor
            cursor += 1
            if not is_bert_boundary(ord(scalars[start][0])):
                while (cursor < n and not is_whitespace_newline(scalars[cursor][0])
                       and not is_bert_boundary(ord(scalars[cursor][0]))):
                    cursor += 1
            pieces: list[tuple[int, tuple[int, int]]] = []
            piece_start = start
            if cursor - start <= 100:
                while piece_start < cursor:
                    end = cursor
                    found = None
                    while end > piece_start:
                        part = "".join(s[0] for s in scalars[piece_start:end])
                        key = ("" if piece_start == start else "##") + part
                        if key in self.vocab:
                            found = self.vocab[key]
                            break
                        end -= 1
                    if found is None:
                        pieces = []
                        break
                    last = scalars[end - 1]
                    pieces.append((found, (scalars[piece_start][1], last[1] + last[2] - scalars[piece_start][1])))
                    piece_start = end
            last = scalars[cursor - 1]
            tokens += pieces if pieces else [(self.unk, (scalars[start][1], last[1] + last[2] - scalars[start][1]))]
        windows: list[TokenWindow] = []
        start = 0
        while start < len(tokens):
            end = min(start + self.MAX_TOKENS - 2, len(tokens))
            windows.append(TokenWindow([self.cls] + [t[0] for t in tokens[start:end]] + [self.sep],
                                       [(0, 0)] + [t[1] for t in tokens[start:end]] + [(0, 0)]))
            if end == len(tokens):
                break
            start = end - 64
        return windows


PRIVACY_LABELS = {
    "FULL_NAME": "PER", "CARDHOLDER_NAME": "PER", "DATE_OF_BIRTH": "DOB", "CARD_NUMBER": "CARD",
    "CVV": "SECRET", "PIN": "SECRET", "DRIVER_LICENSE": "NUMBER",
}


def decode_independent(logits: np.ndarray, labels: list[str], window: TokenWindow) -> list[Span]:
    """PIINERRuntime.decodeIndependent. logits shape [T, H, 3]."""
    spans: list[Span] = []
    for head, label in enumerate(labels):
        current = None  # (start, end)
        name = PRIVACY_LABELS.get(label, label)

        def flush():
            nonlocal current
            if current:
                spans.append(Span(current[0], current[1] - current[0], name, 1.0))
            current = None

        for token, (loc, length) in enumerate(window.offsets):
            row = logits[token, head]
            tag = 0
            for candidate in (1, 2):
                if row[candidate] > row[tag]:
                    tag = candidate
            if length <= 0 or tag == 0:
                flush()
                continue
            if tag == 1 or current is None:
                flush()
                current = (loc, loc + length)
            else:
                current = (min(current[0], loc), max(current[1], loc + length))
        flush()
    return spans


def merge_independent(spans: list[Span]) -> list[Span]:
    ordered = sorted(spans, key=lambda s: (s.label, s.start, s.length))
    merged: list[Span] = []
    for span in ordered:
        if merged and merged[-1].label == span.label and span.start < merged[-1].end:
            last = merged[-1]
            start = min(last.start, span.start)
            end = max(last.end, span.end)
            merged[-1] = Span(start, end - start, span.label, 1.0)
        else:
            merged.append(span)
    return merged


# ---------------------------------------------------------------- model loading, windows, spans
class Engine:
    """Tokenization + decoding for one model key; model-independent of the inference backend."""

    def __init__(self, key: str):
        self.key = key
        d = MODELS / key
        if key == "tiny":
            cfg = json.loads((d / "config.json").read_text())
            self.labels = [cfg["id2label"][str(i)] for i in range(len(cfg["id2label"]))]
            self.tok = TinyTokenizer((d / "vocab.txt").read_text(encoding="utf-8"))
        else:
            self.labels = json.loads((d / "model.json").read_text())["types"]
            self.tok = A1Tokenizer((d / "tokenizer.json").read_bytes())
        self.out_name = DESCRIPTORS[key]["output"]

    def encode(self, text: str):
        """Returns a list of windows (objects), each with .ids."""
        if self.key == "tiny":
            return self.tok.windows(self.tok.words(text))
        return self.tok.windows(text)

    def spans(self, windows, logits_per_window) -> list[Span]:
        if self.key == "tiny":
            preds = []
            for w, lg in zip(windows, logits_per_window):
                preds += decode_token_bio(lg, self.labels, w)
            return spans_from_predictions(preds)
        out: list[Span] = []
        for w, lg in zip(windows, logits_per_window):
            out += decode_independent(lg, self.labels, w)
        return merge_independent(out)


def feeds(ids: list[int], dtype=np.int64):
    arr = np.asarray(ids, dtype=dtype)[None, :]
    return {"input_ids": arr, "attention_mask": np.ones_like(arr), "token_type_ids": np.zeros_like(arr)}


_PROBE = """
import sys, numpy as np, coremltools as ct
m = ct.models.MLModel(sys.argv[1], compute_units=getattr(ct.ComputeUnit, sys.argv[2]))
ids = np.arange(5, 37, dtype=np.int32)[None]
m.predict({"input_ids": ids, "attention_mask": np.ones_like(ids), "token_type_ids": np.zeros_like(ids)})
print("PROBE_OK")
"""


def probe_unit(path: Path, unit: str) -> dict:
    """Load and run one prediction in a child process. Some Core ML back ends abort the whole process
    (not a Python exception) for particular model/compute-unit pairs, so the probe isolates that."""
    import subprocess
    import sys

    r = subprocess.run([sys.executable, "-I", "-c", _PROBE, str(path), unit], capture_output=True, text=True)
    ok = "PROBE_OK" in r.stdout
    tail = "" if ok else (r.stderr.strip().splitlines() or [""])[-1][-240:]
    return {"ok": ok, "returncode": r.returncode, "stderr_tail": tail}
