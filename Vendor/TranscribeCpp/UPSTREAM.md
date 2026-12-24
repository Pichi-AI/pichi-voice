# Upstream provenance

This package mirrors the official Swift bindings from
[`handy-computer/transcribe.cpp`](https://github.com/handy-computer/transcribe.cpp).

Current pin:

- Release: `v0.1.2`
- Source commit: `33d5c383e43e6acbd572845866ea75b8c7959fa5`
- Swift source path: `bindings/swift/Sources/TranscribeCpp`
- Swift test path: `bindings/swift/Tests/TranscribeCppTests`
- Asset: `TranscribeCpp.xcframework.zip`
- Asset SHA-256: `4092276cd295860ae9637a2913cf2d8747f39d454bb7fb3c79d6af9f858a4bb8`

`Sources/TranscribeCpp` and the inherited tests were imported from that tag. `Package.swift` is intentionally smaller than the upstream development
manifest: it replaces the local binary path with the published asset URL and
omits upstream examples.

## Updating

1. Check out the new upstream release tag.
2. Replace `Sources/TranscribeCpp`, `Tests/TranscribeCppTests`, `LICENSE`, and
   `THIRD-PARTY-LICENSES.md` from `bindings/swift` at that tag.
3. Update the release URL and `swift package compute-checksum` value in
   `Package.swift`.
4. Update the release, commit, and checksum above.
5. Run `swift package reset && scripts/test.sh` on macOS.
6. Confirm the XCFramework macOS binary contains both `arm64` and `x86_64`.
7. Tag this package with the matching semantic version only after all checks pass.

## Pichi vendored Swift wrapper

The imported wrapper is pinned to `altic-dev/transcribe-cpp-swift` version
`0.1.2`, commit `a16df2905f9c715344374fd2d8dd97c2712a6d96`. Its complete
13-file Swift source and MIT license are preserved here. The native binary URL,
checksum, `CTranscribe` target, and `TranscribeCpp` product are unchanged.

The downstream delta adds `WhisperChunkTrace`, `WhisperRunSnapshot` and the
synchronous/asynchronous `Session.runWhisper` operation. The pinned C runtime
already supplies per-window decoding metrics, but the upstream Swift wrapper
does not expose them. Copying the result and traces under the existing model
compute lock provides one atomic, owned snapshot without exposing session
pointers, parsing global native logs or changing the runtime binary. The normal
`run`, batch, streaming and cancellation contracts remain the upstream ones.

`WhisperRunSnapshotTests` covers scalar copying, allocation bounds, successful
run ownership, the existing model lock, and joined native cancellation. Model
tests are opt-in through existing `TRANSCRIBE_SMOKE_MODEL` and
`TRANSCRIBE_SMOKE_AUDIO` fixtures. No model weights or private recordings are
part of this package.

For an upstream update, compare the imported files and preserve this narrow
Swift API delta unless upstream provides an equivalent atomic snapshot.

## iPhone and iPad slice

The official device slice is one binary for every arm64 processor
(`GGML_NATIVE=OFF`). ggml chooses its quick kernels while it is compiled or by
loading one of several libraries (`GGML_CPU_ALL_VARIANTS`); a single embedded
framework can do neither. The official slice therefore uses no dot product
instructions on any iPhone or iPad, and it multiplies Q8_0 weights, nearly all
the work of our speech model, one row by one column at a time. (F16 and F32
weights already have the tiled kernels of llamafile.) Recognition in the
background has to run on the processor, so this path decides how soon a spoken
word becomes text.

`Patches/ios-cpu-v1.patch` changes the device slice only:

- `ggml-cpu/arch/arm/neon-mul-mat.cpp`: products of several rows and columns at
  once. Processors with dot product instructions (A13 and newer, found out at
  run time) use them for Q8_0 weights. For the older ones, and for F16 and F32
  weights on all of them, the weights of a few rows are unpacked to single
  precision into a panel that stays in the first level cache.
- `ggml-cpu/ops.cpp`: transposed copies of 32-bit values walk in tiles.
- `arch/gigaam/mel.cpp`, `arch/gigaam/decoder.cpp`: tables instead of a sine and
  a cosine per butterfly, only the bins that belong to a filter, and the CTC head
  by columns. The front end gives the same numbers as before, bit for bit.
- `ggml-metal/ggml-metal-device.m`: the Metal library is compiled for the first
  Metal backend and no longer when the devices are listed. Every model load lists
  them, also for the processor, and without a cached copy (the first start after
  an installation or an update) the compilation took 26 s on an iPad Pro of 2017.
- `tests/cpu_products_unit.cpp`: every changed step against the same sum written
  out in double precision, with sizes that leave a remainder in every direction.
  `tests/metal_on_demand_unit.cpp`: a list of the devices compiles nothing, and the
  first Metal backend still gets its library and computes.

The products themselves are not bit-identical: single precision weights and
activations replace activations rounded to eight bits, so a word can change in
either direction. Compare the text as well as the time after every change.

`scripts/build-ios-slice.py` clones the pinned source, applies the patch, runs
the tests on the Mac with the instruction set of the device slice (as a newer and
as an older processor, and with Metal), builds the device library, checks that it
exports the same symbols and needs the same system libraries as the official one,
and replaces only that binary, its signature and the notice in the checked-in
archive. All other entries are copied as they are.

```sh
python3 Vendor/TranscribeCpp/scripts/build-ios-slice.py \
  --work-dir "$PWD/.build/ios-engine" \
  --output "$PWD/.build/ios-engine-artifact" \
  --cmake /absolute/path/to/cmake
```

Put `TranscribeCpp.xcframework.zip` and `manifest.json` from the output into
`Artifacts/`; `scripts/dev/check-transcribe-sdk.py` checks both. When upstream
offers kernels that are chosen at run time inside one library, drop the patch.
