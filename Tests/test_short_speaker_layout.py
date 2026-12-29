"""Synthetic checks for the generator. No checkpoint, Core ML or network."""
import hashlib
import importlib.util
from pathlib import Path
import struct
import types
import unittest
import zlib

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("speaker_layout", ROOT / "tools/generate_short_speaker_layout.py")
layout = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(layout)


def tensors(order):
    data = bytearray(64)
    struct.pack_into("<II", data, 0, len(order), 2)
    for i in order:
        part = struct.pack("<I", i) * (layout.TABLE_BYTES // 4 if i in (8, 9) else 3)
        offset = len(data)
        data.extend(bytes(64))
        struct.pack_into("<IIQQ", data, offset, 0xDEADBEEF, 1, len(part), offset + 64)
        data.extend(part)
        data.extend(bytes(-len(part) % 64))
    return data


class Value:
    DESCRIPTOR = types.SimpleNamespace(name="Value")

    def __init__(self, offset):
        self.blobFileValue = types.SimpleNamespace(fileName="@model_path/weights/weight.bin", offset=offset)
        self.immediateValue = types.SimpleNamespace(tensor=types.SimpleNamespace(bytes=types.SimpleNamespace(values=None)))

    def HasField(self, field):
        return field == "blobFileValue"


class Graph:
    DESCRIPTOR = types.SimpleNamespace(name="Model")

    def __init__(self, blob):
        self.children = [Value(offset) for offset, _, _ in layout.records(blob)]
        self.classifier = struct.pack("<8e", *range(51, 59))

    def ListFields(self):
        return [(types.SimpleNamespace(type=11, TYPE_MESSAGE=11, is_repeated=True), self.children)]

    def SerializeToString(self, *, deterministic):
        assert deterministic
        zero = [v.immediateValue.tensor.bytes.values for v in self.children if v.immediateValue.tensor.bytes.values]
        return (b"x" * 5701 + zero[0] + b"y" * 148 + zero[1] + b"z" * 333012
                + self.classifier + b"a" * 3010)


class ShortLayoutTests(unittest.TestCase):
    def setUp(self):
        self.data = tensors(range(357))
        self.entries = list(layout.records(self.data))
        self.blob = tensors(range(356, -1, -1))
        self.graph = Graph(self.blob)

    def encode(self):
        return layout.encode(self.graph, self.blob, self.data, self.entries)

    def test_offsets_map_by_content_and_all_learned_inserts_are_absent(self):
        self.assertEqual(self.encode(), b"x" * 5701 + b"y" * 148 + b"z" * 333012 + b"a" * 3010)
        for i, value in enumerate(reversed(self.graph.children)):
            if i in (8, 9):
                self.assertEqual(value.immediateValue.tensor.bytes.values, bytes(layout.TABLE_BYTES))
            else:
                self.assertEqual(value.blobFileValue.offset, self.entries[i][0])

    def test_unexpected_source_file_missing_tensor_and_changed_placeholder_are_rejected(self):
        self.graph.children[0].blobFileValue.fileName = "unknown"
        with self.assertRaisesRegex(ValueError, "unexpected external file"):
            self.encode()
        self.graph = Graph(self.blob)
        self.graph.children.pop()
        with self.assertRaisesRegex(ValueError, "incomplete"):
            self.encode()
        self.graph = Graph(self.blob)
        self.graph.classifier = b"a" * 16
        with self.assertRaisesRegex(ValueError, "classifier"):
            self.encode()

    def test_bad_count_version_alignment_size_and_extra_bytes(self):
        for offset, field, value in ((0, "I", 356), (4, "I", 1), (64, "I", 0), (72, "Q", len(self.data)), (80, "Q", 129)):
            damaged = bytearray(self.data)
            struct.pack_into("<" + field, damaged, offset, value)
            with self.subTest(offset=offset), self.assertRaises(ValueError):
                list(layout.records(damaged))
        with self.assertRaises(ValueError):
            list(layout.records(self.data + b"extra"))

    def test_recipe_pinned_for_both_adapters(self):
        source = ROOT / "Sources/Mobile/Resources/nemotron-fast128-228.recipe"
        graph = zlib.decompress(source.read_bytes(), wbits=-15)
        self.assertEqual(len(graph), 341871)
        self.assertEqual(hashlib.sha256(graph).hexdigest(), "5db6b5c019d74f63445f24472dc39cd9decbdc6d89dbd2dfe62cecb5d44e180b")


if __name__ == "__main__":
    unittest.main()
