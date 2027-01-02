#!/usr/bin/env python3
"""Rebuild the iPhone and iPad slice of the checked-in engine, and with --mac the Mac arm64 one.

The official slice is compiled for every arm64 processor, so it multiplies one row by one column
at a time. Patches/ios-cpu-v1.patch chooses the kernels while the engine runs, and
Patches/ctc-scores-v1.patch hands out the frame scores of the CTC head, and
Patches/gpu-failure-v1.patch reports a GPU that iOS stopped in the middle. Only the rebuilt binaries,
their signatures and public headers and the notice change: every other entry of the checked-in
archive is copied as it is. --mac rebuilds the Apple silicon slice with the encoder and the CTC
patches and keeps the official Intel code. The new archive and manifest go to --output. Compare the
text and the speed, then put both files into Artifacts/.
"""
from __future__ import annotations

import argparse
import copy
import importlib.util
import json
from pathlib import Path
import shlex
import shutil
import stat
import sys
import tempfile
import zipfile

PACKAGE = Path(__file__).resolve().parents[1]
PATCH = PACKAGE / "Patches/ios-cpu-v1.patch"
GPU_PATCH = PACKAGE / "Patches/gpu-failure-v1.patch"
ARCHIVE = "TranscribeCpp.xcframework.zip"
ROOT = "TranscribeCpp.xcframework/"
FRAMEWORK = "ios-arm64/CTranscribe.framework"
MAC_FRAMEWORK = "macos-arm64_x86_64/CTranscribe.framework"
NOTICE = ROOT + "NOTICE.pichi-encoder-sdk.txt"
NOTICE_TEXT = """Pichi builds of transcribe.cpp v0.1.2.
Mac arm64 CPU and Metal: rebuilt from pinned source plus encoder-features-v1.patch and ctc-scores-v1.patch.
iPhone and iPad: rebuilt from pinned source plus ios-cpu-v1.patch, ctc-scores-v1.patch and gpu-failure-v1.patch, optional encoder API unavailable.
Mac x86_64 and iOS simulator: official v0.1.2 code, optional encoder and CTC score APIs unavailable.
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
CPU_TESTS = ["transcribe_api_smoke", "transcribe_cpu_products_unit", "transcribe_ctc_scores_unit"]
GPU_TESTS = ["transcribe_metal_on_demand_unit", "transcribe_metal_failure_unit"]
TEST_BUILDS = {"dotprod": (CPU_TESTS, NO_METAL, "-march=armv8-a"),
               "no-dotprod": (CPU_TESTS, NO_METAL, "-march=armv8-a -DGGML_NEON_WITHOUT_DOTPROD"),
               "metal": (GPU_TESTS, METAL, "-march=armv8-a")}

spec = importlib.util.spec_from_file_location("encoder_sdk", Path(__file__).with_name("build-encoder-sdk.py"))
sdk = importlib.util.module_from_spec(spec)
spec.loader.exec_module(sdk)
command, sha, home_folders = sdk.command, sdk.sha, sdk.home_folders


def patched_source(work: Path, log: Path) -> Path:
    return sdk.patched_source(work / "ios-cpu-source", [PATCH, sdk.CTC_PATCH, GPU_PATCH], log)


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


def symbols(library: Path) -> set[str]:
    return {line.split(maxsplit=1)[1] for line in command(["nm", "-gU", library]).splitlines() if line}


def check_exports(previous: set[str], new: set[str]):
    """A rebuilt binary exports what it did before and the CTC scores, nothing else."""
    expected = previous | {f"T _{name}" for name in sdk.CTC_EXPORTS}
    assert new == expected, f"The new slice exports other symbols: {sorted(new ^ expected)}"


def signed_framework(archive: Path, library: Path, header: str, work: Path) -> dict[str, bytes]:
    """The files of the device framework with the new binary and header, by their names in the archive."""
    with tempfile.TemporaryDirectory(prefix="ios-slice-", dir=work) as temp, zipfile.ZipFile(archive) as bundle:
        names = [name for name in bundle.namelist() if name.startswith(ROOT + FRAMEWORK + "/")]
        bundle.extractall(temp, names)
        framework = Path(temp) / ROOT / FRAMEWORK
        binary = framework / "CTranscribe"
        check_exports(symbols(binary), symbols(library))
        assert set(sdk.dependencies(binary, "arm64")) == set(sdk.dependencies(library, "arm64"))
        binary.write_bytes(library.read_bytes())
        (framework / "Headers/transcribe.h").write_text(header)
        command(["codesign", "--force", "--sign", "-", "--timestamp=none", framework])
        command(["codesign", "--verify", "--strict", framework])
        return {name: (Path(temp) / name).read_bytes() for name in names if not name.endswith("/")}


def unsigned_sha(binary: Path, work: Path) -> str:
    """The digest of a thin binary without its signature, which every signing changes."""
    unsigned = work / "unsigned"
    shutil.copy2(binary, unsigned)
    command(["codesign", "--remove-signature", unsigned])
    return sha(unsigned)


def mac_framework(archive: Path, library: Path, header: str, intel_sha256: str, work: Path) -> dict[str, bytes]:
    """The files of the Mac framework with a new Apple silicon binary and header, by their names in
    the archive. The Intel code stays the official one, which the manifest pins without signature."""
    prefix = ROOT + MAC_FRAMEWORK + "/"
    with tempfile.TemporaryDirectory(prefix="mac-slice-", dir=work) as temporary:
        temp = Path(temporary)
        with zipfile.ZipFile(archive) as bundle:
            names = [entry.filename for entry in bundle.infolist()
                     if entry.filename.startswith(prefix) and not entry.is_dir()
                     and not stat.S_ISLNK(entry.external_attr >> 16)]
        # Python's zipfile writes links as files; unzip keeps the shape of the framework.
        command(["/usr/bin/unzip", "-q", archive, prefix + "*", "-d", temp])
        framework = temp / ROOT / MAC_FRAMEWORK
        binary = framework / "Versions/A/CTranscribe"
        arm, intel = temp / "arm64", temp / "x86_64"
        command(["lipo", binary, "-thin", "arm64", "-output", arm])
        command(["lipo", binary, "-thin", "x86_64", "-output", intel])
        check_exports(symbols(arm), symbols(library))
        assert set(sdk.dependencies(arm, "arm64")) == set(sdk.dependencies(library, "arm64"))
        assert unsigned_sha(intel, temp) == intel_sha256, "The Intel code is not the official one"
        command(["lipo", "-create", library, intel, "-output", binary])
        (framework / "Versions/A/Headers/transcribe.h").write_text(header)
        command(["codesign", "--force", "--sign", "-", "--timestamp=none", framework])
        command(["codesign", "--verify", "--strict", framework])
        command(["lipo", binary, "-thin", "x86_64", "-output", intel])
        assert unsigned_sha(intel, temp) == intel_sha256, "Signing changed the Intel code"
        return {name: (temp / name).read_bytes() for name in names}


def replace_entries(archive: Path, target: Path, changed: dict[str, bytes]):
    """Copy an archive entry by entry and put new contents under the changed names."""
    with zipfile.ZipFile(archive) as old, zipfile.ZipFile(target, "w") as new:
        assert set(changed) <= set(old.namelist()), "Only entries that exist can be replaced"
        for entry in old.infolist():
            new.writestr(copy.copy(entry), changed.get(entry.filename, old.read(entry)), compresslevel=9)


def updated_manifest(manifest: dict, archive_sha256: str, build: dict, framework: dict[str, str],
                     scores: dict | None = None, mac: dict | None = None) -> dict:
    result = copy.deepcopy(manifest)
    result["legacy_ios_files"].pop("ios-arm64", None)
    result["legacy_platforms"] = "macOS x86_64 and original iOS simulator code retained"
    result["ios_cpu"] = {**build, "files": framework}
    if scores is not None:
        result["ctc_scores"] = scores
    if mac is not None:
        result.update(mac)
        result.pop("actual_model_probes", None)  # They ran the replaced binary.
    result["artifact_sha256"] = archive_sha256
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--work-dir", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--cmake", default="cmake")
    parser.add_argument("--jobs", type=int, default=4)
    parser.add_argument("--mac", action="store_true", help="also rebuild the Mac arm64 slice")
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
    scores = {"patch_sha256": sha(sdk.CTC_PATCH), "exports": sdk.CTC_EXPORTS}
    assert args.mac or manifest.get("ctc_scores") == scores, "The Mac slice lacks these CTC scores; add --mac"
    source = patched_source(work, output / "clone.log")
    run_tests(source, work, output, args.cmake, args.jobs)
    library = device_library(source, work, output, args.cmake, args.jobs)
    framework = signed_framework(current, library, sdk.framework_header(source / "include/transcribe.h"), work)
    changed = {**framework, NOTICE: NOTICE_TEXT.encode()}
    mac = None
    if args.mac:
        mac_source = sdk.patched_source(work / "mac-source", [sdk.PATCH, sdk.CTC_PATCH], output / "mac-clone.log")
        arm, deps = sdk.mac_library(mac_source, work / "mac-static", output, args.cmake, args.jobs)
        mac_files = mac_framework(current, arm, sdk.framework_header(mac_source / "include/transcribe.h"),
                                  manifest["legacy_intel_unsigned_sha256"], work)
        changed.update(mac_files)
        mac = {"patch_sha256": sha(sdk.PATCH), "cmake_options": sdk.MAC_OPTIONS,
               "cmake_version": command([args.cmake, "--version"]), "xcode_version": command(["xcodebuild", "-version"]),
               "clang_version": command(["xcrun", "clang++", "--version"]),
               "native_tests": " and ".join(sdk.MAC_TESTS) + " passed", "self_contained_dependencies": deps,
               "macos_framework_sha256": sdk.hashlib.sha256(
                   mac_files[ROOT + MAC_FRAMEWORK + "/Versions/A/CTranscribe"]).hexdigest()}
    replace_entries(current, output / ARCHIVE, changed)
    build = {"patch_sha256": sha(PATCH), "gpu_failure_patch_sha256": sha(GPU_PATCH), "cmake_options": DEVICE,
             "cmake_version": command([args.cmake, "--version"]).splitlines()[0],
             "xcode_version": command(["xcodebuild", "-version"]),
             "native_tests": " and ".join(CPU_TESTS) + " passed with and without dot product instructions, "
                             + " and ".join(GPU_TESTS) + " passed with Metal"}
    hashes = {name.removeprefix(ROOT): sdk.hashlib.sha256(data).hexdigest() for name, data in sorted(framework.items())}
    result = updated_manifest(manifest, sha(output / ARCHIVE), build, hashes, scores, mac)
    (output / "manifest.json").write_text(json.dumps(result, indent=2) + "\n")
    print(json.dumps({"artifact": str(output / ARCHIVE), "sha256": result["artifact_sha256"]}, indent=2))


if __name__ == "__main__":
    main()
