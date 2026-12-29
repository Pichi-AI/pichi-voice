#!/usr/bin/env python3
"""Build the optional 228-row Core ML layout for the installed fast128 CPU model.

Development only. Run with coremltools 9.0 and numpy 2.3.5. The sole input is the
pinned weight.bin of the installed Fluid Inference fast128 export. Nothing is
downloaded. The output contains graph operations, shapes and tensor offsets.
No tensor values, including positional tables, are copied into the recipe.
"""
import argparse
import hashlib
import mmap
from pathlib import Path
import struct
import tempfile
import zlib

ROWS = 228
WEIGHTS = "e8c90d2d0e16787a420de6805fd5b7a95c116fac0163208b5bc4d8a9ae459ca4"
TABLE_BYTES = ROWS * 64 * 2


def records(data):
    """Return the payload location of each aligned tensor in this pinned export."""
    count, version = struct.unpack_from("<II", data)
    if (count, version) != (357, 2):
        raise ValueError("unexpected tensor table")
    offset = 64
    for _ in range(count):
        flag, kind, length, start = struct.unpack_from("<IIQQ", data, offset)
        if (flag, kind, start) != (0xDEADBEEF, 1, offset + 64) or length > len(data) - start:
            raise ValueError("unexpected tensor layout")
        yield offset, start, length
        offset = (start + length + 63) // 64 * 64
    if offset != len(data):
        raise ValueError("unexpected tail")


def build(data, entries):
    import numpy as np
    import coremltools as ct
    from coremltools.converters.mil import Builder as mb
    from coremltools.converters.mil.mil import types

    def tensor(index, *shape):
        _, start, size = entries[index]
        return np.frombuffer(data[start:start + size], dtype="<f2").reshape(shape)

    def linear(x, index, outputs, inputs):
        return mb.linear(x=x, weight=tensor(index, outputs, inputs), bias=tensor(index + 1, outputs))

    def norm(x, index):
        return mb.layer_norm(x=x, axes=[-1], gamma=tensor(index, 512),
                             beta=tensor(index + 1, 512), epsilon=np.float16(1e-5))

    def rotate(x, cosine, sine):
        left, right = mb.split(x=x, num_splits=2, axis=-1)
        rotated = mb.concat(values=[mb.mul(x=right, y=np.float16(-1)), left], axis=-1)
        return mb.add(x=mb.mul(x=x, y=cosine), y=mb.mul(x=rotated, y=sine))

    @mb.program(input_specs=[
        mb.TensorSpec(shape=(1, 1056, 128), dtype=types.fp16),
        mb.TensorSpec(shape=(1, 264, 512), dtype=types.fp16),
        mb.TensorSpec(shape=(1, 40, 512), dtype=types.fp16),
        mb.TensorSpec(shape=(ROWS,), dtype=types.int32)
    ], opset_version=ct.target.iOS17)
    def graph(chunk, spkcache, fifo, positions):
        features = mb.reshape(x=chunk, shape=[1, 132, 1024])
        embeds = mb.linear(x=features, weight=tensor(0, 512, 1024), name="chunk_pre_encode_embs")
        zero = mb.mul(x=mb.slice_by_index(x=fifo, begin=[0, 0, 0], end=[1, 1, 512]), y=np.float16(0))
        rows = mb.concat(values=[spkcache, fifo, embeds, zero], axis=1)
        packed = mb.gather(x=rows, indices=positions, axis=1)
        keep = mb.cast(x=mb.less(x=positions, y=np.int32(436)), dtype="fp16")
        pad = mb.mul(x=mb.sub(x=np.float16(1), y=keep), y=np.float16(-30000))
        bias = mb.reshape(x=pad, shape=[1, 1, 1, ROWS])
        cosine, sine = [mb.const(val=tensor(i, 1, 1, 436, 64)[:, :, :ROWS, :].copy()) for i in (8, 9)]
        x = norm(packed, 2)
        for layer in range(31):
            # The first layer also stores a shared bias and two position tables.
            start = 4 if layer == 0 else 7 + 11 * layer
            output = 10 + 11 * layer
            qkv = mb.linear(x=norm(x, start), weight=tensor(start + 2, 1536, 512))
            qkv = mb.transpose(x=mb.reshape(x=qkv, shape=[1, ROWS, 3, 8, 64]), perm=[2, 0, 3, 1, 4])
            q, k, v = [mb.squeeze(x=y, axes=[0]) for y in mb.split(x=qkv, axis=0, num_splits=3)]
            a = mb.matmul(x=rotate(q, cosine, sine), y=rotate(k, cosine, sine), transpose_y=True)
            a = mb.softmax(x=mb.add(x=mb.mul(x=a, y=np.float16(0.125)), y=bias), axis=-1)
            v = mb.matmul(x=a, y=v)
            v = mb.reshape(x=mb.transpose(x=v, perm=[0, 2, 1, 3]), shape=[1, ROWS, 512])
            x = mb.add(x=x, y=linear(v, output, 512, 512))
            hidden = linear(norm(x, output + 2), output + 4, 2048, 512)
            x = mb.add(x=x, y=linear(mb.gelu(x=hidden, mode="EXACT"), output + 6, 512, 2048))
        x = linear(norm(x, 348), 350, 192, 512)
        x = mb.conv(x=mb.transpose(x=x, perm=[0, 2, 1]), weight=tensor(352, 1536, 192, 3),
                    bias=tensor(353, 1536), strides=[1], pad_type="custom", pad=[1, 1])
        x = mb.reshape(x=mb.transpose(x=x, perm=[0, 2, 1]), shape=[1, ROWS * 8, 192])
        x = linear(mb.relu(x=x), 354, 192, 192)
        # The only small trained vector in model.mil is provided on device.
        # Mark it here with a distinct placeholder, then omit it from the recipe.
        prob = mb.sigmoid(x=mb.linear(x=mb.relu(x=x), weight=tensor(356, 8, 192), bias=np.arange(51, 59, dtype=np.float16)))
        mask = mb.reshape(x=mb.tile(x=mb.expand_dims(x=keep, axes=[1]), reps=[1, 8]), shape=[1, ROWS * 8, 1])
        hires = mb.mul(x=prob, y=mask, name="speaker_preds_10ms")
        pooled = mb.avg_pool(x=mb.transpose(x=hires, perm=[0, 2, 1]), kernel_sizes=[8], strides=[8],
                             pad_type="valid", exclude_padding_from_average=False)
        reduced = mb.transpose(x=pooled, perm=[0, 2, 1], name="speaker_preds")
        return reduced, embeds, hires

    specs = [ct.TensorType(name="chunk", shape=(1, 1056, 128), dtype=np.float16),
             ct.TensorType(name="spkcache", shape=(1, 264, 512), dtype=np.float16),
             ct.TensorType(name="fifo", shape=(1, 40, 512), dtype=np.float16),
             ct.TensorType(name="positions", shape=(ROWS,), dtype=np.int32)]
    return ct.convert(graph, inputs=specs, source="milinternal", convert_to="mlprogram",
                      minimum_deployment_target=ct.target.iOS17, compute_units=ct.ComputeUnit.CPU_ONLY,
                      compute_precision=ct.precision.FLOAT16, skip_model_load=True)


def encode(specification, blob, data, entries):
    ranges = {}
    for index, (offset, start, size) in enumerate(entries):
        length = TABLE_BYTES if index in (8, 9) else size
        ranges[hashlib.sha256(data[start:start + length]).digest()] = (offset, index)
    links = {}
    for offset, start, size in records(blob):
        links[offset] = ranges[hashlib.sha256(blob[start:start + size]).digest()]
    external = set()
    def visit(node):
        for field, value in node.ListFields():
            if field.type != field.TYPE_MESSAGE:
                continue
            if not field.is_repeated:
                yield value
            elif hasattr(value, "values"):
                yield from value.values()
            else:
                yield from value

    def link(node):
        if node.DESCRIPTOR.name == "Value" and node.HasField("blobFileValue"):
            item = node.blobFileValue
            if item.fileName != "@model_path/weights/weight.bin":
                raise ValueError("unexpected external file")
            offset, index = links[item.offset]
            external.add(index)
            if index in (8, 9):
                # Only the on-device adapter may insert the two positional prefixes.
                node.immediateValue.tensor.bytes.values = bytes(TABLE_BYTES)
            else:
                item.offset = offset
            return
        for child in visit(node):
            if hasattr(child, "DESCRIPTOR"):
                link(child)

    link(specification)
    if len(external) != len(entries):
        raise ValueError("incomplete external tensor mapping")
    encoded = specification.SerializeToString(deterministic=True)
    pieces = encoded.split(bytes(TABLE_BYTES))
    if len(pieces) != 3:
        raise ValueError("invalid placeholders")
    graph = b"".join(pieces)
    placeholder = struct.pack("<8e", *range(51, 59))
    if graph.count(placeholder) != 1 or graph.find(placeholder) != 338861:
        raise ValueError("missing classifier placeholder")
    return graph.replace(placeholder, b"")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("weights", type=Path)
    parser.add_argument("recipe", type=Path)
    args = parser.parse_args()
    with args.weights.open("rb") as f, mmap.mmap(f.fileno(), 0, access=mmap.ACCESS_READ) as data:
        if hashlib.sha256(data).hexdigest() != WEIGHTS:
            raise ValueError("a different fast128 export was supplied")
        entries = list(records(data))
        with tempfile.TemporaryDirectory() as directory:
            package = Path(directory) / "shape.mlpackage"
            model = build(data, entries)
            model.save(str(package))
            folder = package / "Data/com.apple.CoreML"
            with (folder / "weights/weight.bin").open("rb") as stream:
                with mmap.mmap(stream.fileno(), 0, access=mmap.ACCESS_READ) as blob:
                    recipe = encode(model.get_spec(), blob, data, entries)
        if hashlib.sha256(recipe).hexdigest() != "5db6b5c019d74f63445f24472dc39cd9decbdc6d89dbd2dfe62cecb5d44e180b":
            raise ValueError("the generated layout changed")
        args.recipe.write_bytes(zlib.compress(recipe, 9, wbits=-15))


if __name__ == "__main__":
    main()
