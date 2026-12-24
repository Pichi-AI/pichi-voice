#!/usr/bin/env python3
"""Rebuild the iPhone and iPad slice of the checked-in engine with quicker CPU kernels.

The official slice is compiled for every arm64 processor, so it multiplies one row by one column
at a time. Patches/ios-cpu-v1.patch chooses the kernels while the engine runs. Only the device
binary, its signature and the notice change: every other entry of the checked-in archive is copied
as it is. The new archive and manifest go to --output. Compare the text and the speed on a device,
then put both files into Artifacts/.
"""
from __future__ import annotations

import argparse
import copy
import importlib.util
import json
from pathlib import Path
import re
import shlex
import sys
import tempfile
import zipfile

PACKAGE = Path(__file__).resolve().parents[1]
PATCH = PACKAGE / "Patches/ios-cpu-v1.patch"
ARCHIVE = "TranscribeCpp.xcframework.zip"
ROOT = "TranscribeCpp.xcframework/"
FRAMEWORK = "ios-arm64/CTranscribe.framework"
NOTICE = ROOT + "NOTICE.pichi-encoder-sdk.txt"
NOTICE_TEXT = """Pichi builds of transcribe.cpp v0.1.2.
Mac arm64 CPU and Metal: rebuilt from pinned source plus encoder-features-v1.patch.
iPhone and iPad: rebuilt from pinned source plus ios-cpu-v1.patch, optional encoder API unavailable.
Mac x86_64 and iOS simulator: official v0.1.2 code, optional encoder API unavailable.
No model weights or user data are included.
"""
COMMON = ["-DCMAKE_BUILD_TYPE=Release", "-DCMAKE_OSX_ARCHITECTURES=arm64", "-DTRANSCRIBE_BUILD_SHARED=OFF",
          "-DTRANSCRIBE_BUILD_EXAMPLES=OFF", "-DTRANSCRIBE_BUILD_TOOLS=OFF", "-DTRANSCRIBE_INSTALL=OFF",
          "-DTRANSCRIBE_USE_OPENMP=OFF", "-DGGML_OPENMP=OFF", "-DGGML_NATIVE=OFF"]
METAL = ["-DTRANSCRIBE_METAL=ON", "-DGGML_METAL=ON", "-DGGML_METAL_EMBED_LIBRARY=ON"]
NO_METAL = ["-DTRANSCRIBE_METAL=OFF", "-DGGML_METAL=OFF"]
DEVICE = [*COMMON, "-DCMAKE_SYSTEM_NAME=iOS", "-DCMAKE_OSX_SYSROOT=iphoneos", "-DCMAKE_OSX_DEPLOYMENT_TARGET=16.0",
          "-DTRANSCRIBE_BUILD_TESTS=OFF", *METAL]
# The tests run on this Mac with the instruction set of the device slice: once as a newer and once
# as an older processor, and once with a GPU.
HOST = [*COMMON, "-DTRANSCRIBE_BUILD_TESTS=ON", "-DGGML_BLAS=OFF", "-DGGML_ACCELERATE=OFF"]
CPU_TESTS = ["transcribe_api_smoke", "transcribe_cpu_products_unit"]
GPU_TESTS = ["transcribe_metal_on_demand_unit"]
TEST_BUILDS = {"dotprod": (CPU_TESTS, NO_METAL, "-march=armv8-a"),
               "no-dotprod": (CPU_TESTS, NO_METAL, "-march=armv8-a -DGGML_NEON_WITHOUT_DOTPROD"),
               "metal": (GPU_TESTS, METAL, "-march=armv8-a")}

spec = importlib.util.spec_from_file_location("encoder_sdk", Path(__file__).with_name("build-encoder-sdk.py"))
sdk = importlib.util.module_from_spec(spec)
spec.loader.exec_module(sdk)
command, sha = sdk.command, sdk.sha


def patched_source(work: Path, log: Path) -> Path:
    source = work / "ios-cpu-source"
    if not source.exists():
        command(["git", "clone", "--depth", "1", "--branch", "v0.1.2", sdk.SOURCE_URL, source], log=log)
        command(["git", "apply", PATCH], cwd=source)
        command(["git", "add", "--intent-to-add", "."], cwd=source)
    sdk.verify_source(source, PATCH)
    return source


def run_tests(source: Path, work: Path, output: Path, cmake: str, jobs: int):
    ctest = str(Path(cmake).with_name("ctest")) if "/" in cmake else "ctest"
    for name, (tests, metal, flags) in TEST_BUILDS.items():
        build = work / f"ios-cpu-tests-{name}"
        command([cmake, "-S", source, "-B", build, *HOST, *metal, f"-DCMAKE_C_FLAGS={flags}",
                 f"-DCMAKE_CXX_FLAGS={flags}"], log=output / f"tests-{name}-configure.log")
        command([cmake, "--build", build, "--target", *tests, "--parallel", jobs], log=output / f"tests-{name}-build.log")
        command([ctest, "--test-dir", build, "-R", f"^({'|'.join(tests)})$", "--no-tests=error", "--output-on-failure"],
                log=output / f"tests-{name}.log")


def device_library(source: Path, work: Path, output: Path, cmake: str, jobs: int) -> Path:
    build = work / "ios-cpu-device"
    # Assertion messages carry the path of their source file. Name the project, not the folders of this Mac.
    flags = shlex.join([f"-ffile-prefix-map={source}=transcribe.cpp", f"-ffile-prefix-map={build}=build"])
    command([cmake, "-S", source, "-B", build, *DEVICE, f"-DCMAKE_C_FLAGS={flags}", f"-DCMAKE_CXX_FLAGS={flags}"],
            log=output / "device-configure.log")
    command([cmake, "--build", build, "--target", "transcribe", "--parallel", jobs], log=output / "device-build.log")
    archives = sorted(p for p in build.rglob("*.a") if p.name == "libtranscribe.a" or p.name.startswith("libggml"))
    library = output / "CTranscribe"
    command(["xcrun", "--sdk", "iphoneos", "clang++", "-dynamiclib", "-isysroot",
             command(["xcrun", "--sdk", "iphoneos", "--show-sdk-path"]), "-arch", "arm64", "-miphoneos-version-min=16.0",
             *[f"-Wl,-force_load,{p}" for p in archives], "-framework", "Foundation", "-framework", "Metal",
             "-framework", "MetalKit", "-framework", "Accelerate", "-install_name",
             "@rpath/CTranscribe.framework/CTranscribe", "-o", library], log=output / "device-link.log")
    assert not home_folders(library.read_bytes()), "The library names folders of the Mac that built it"
    return library


def home_folders(library: bytes) -> set[str]:
    return {name.decode() for name in re.findall(rb"/Users/[\x21-\x7e]+", library)}


def symbols(library: Path) -> set[str]:
    return {line.split(maxsplit=1)[1] for line in command(["nm", "-gU", library]).splitlines() if line}


def signed_framework(archive: Path, library: Path, work: Path) -> dict[str, bytes]:
    """The files of the device framework with the new binary, by their names in the archive."""
    with tempfile.TemporaryDirectory(prefix="ios-slice-", dir=work) as temp, zipfile.ZipFile(archive) as bundle:
        names = [name for name in bundle.namelist() if name.startswith(ROOT + FRAMEWORK + "/")]
        bundle.extractall(temp, names)
        framework = Path(temp) / ROOT / FRAMEWORK
        binary = framework / "CTranscribe"
        assert symbols(binary) == symbols(library), "The new slice exports other symbols"
        assert set(sdk.dependencies(binary, "arm64")) == set(sdk.dependencies(library, "arm64"))
        binary.write_bytes(library.read_bytes())
        command(["codesign", "--force", "--sign", "-", "--timestamp=none", framework])
        command(["codesign", "--verify", "--strict", framework])
        return {name: (Path(temp) / name).read_bytes() for name in names if not name.endswith("/")}


def replace_entries(archive: Path, target: Path, changed: dict[str, bytes]):
    """Copy an archive entry by entry and put new contents under the changed names."""
    with zipfile.ZipFile(archive) as old, zipfile.ZipFile(target, "w") as new:
        assert set(changed) <= set(old.namelist()), "Only entries that exist can be replaced"
        for entry in old.infolist():
            new.writestr(copy.copy(entry), changed.get(entry.filename, old.read(entry)), compresslevel=9)


def updated_manifest(manifest: dict, archive_sha256: str, build: dict, framework: dict[str, str]) -> dict:
    result = copy.deepcopy(manifest)
    result["legacy_ios_files"].pop("ios-arm64", None)
    result["legacy_platforms"] = "macOS x86_64 and original iOS simulator code retained"
    result["ios_cpu"] = {**build, "files": framework}
    result["artifact_sha256"] = archive_sha256
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--work-dir", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--cmake", default="cmake")
    parser.add_argument("--jobs", type=int, default=4)
    args = parser.parse_args()
    if sys.platform != "darwin" or command(["uname", "-m"]) != "arm64":
        parser.error("Build requires an Apple Silicon Mac with Xcode and the iOS SDK")
    work, output = args.work_dir.resolve(), args.output.resolve()
    if output.exists():
        parser.error("Output already exists; select a new artifact directory")
    output.mkdir(parents=True)
    work.mkdir(parents=True, exist_ok=True)

    current = PACKAGE / "Artifacts" / ARCHIVE
    manifest = json.loads((PACKAGE / "Artifacts/manifest.json").read_text())
    assert sha(current) == manifest["artifact_sha256"], "The checked-in archive does not match its manifest"
    source = patched_source(work, output / "clone.log")
    run_tests(source, work, output, args.cmake, args.jobs)
    library = device_library(source, work, output, args.cmake, args.jobs)
    framework = signed_framework(current, library, work)
    replace_entries(current, output / ARCHIVE, {**framework, NOTICE: NOTICE_TEXT.encode()})
    build = {"patch_sha256": sha(PATCH), "cmake_options": DEVICE,
             "cmake_version": command([args.cmake, "--version"]).splitlines()[0],
             "xcode_version": command(["xcodebuild", "-version"]),
             "native_tests": " and ".join(CPU_TESTS) + " passed with and without dot product instructions, "
                             + " and ".join(GPU_TESTS) + " passed with Metal"}
    hashes = {name.removeprefix(ROOT): sdk.hashlib.sha256(data).hexdigest() for name, data in sorted(framework.items())}
    result = updated_manifest(manifest, sha(output / ARCHIVE), build, hashes)
    (output / "manifest.json").write_text(json.dumps(result, indent=2) + "\n")
    print(json.dumps({"artifact": str(output / ARCHIVE), "sha256": result["artifact_sha256"]}, indent=2))


if __name__ == "__main__":
    main()
