#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
task_developer_dir="${DEVELOPER_DIR:-$(xcode-select -p)}"
if [ ! -d "$task_developer_dir/Platforms/MacOSX.platform" ]; then
    echo "Select a full Xcode with DEVELOPER_DIR before running these tests." >&2
    exit 1
fi
export DEVELOPER_DIR="$task_developer_dir"
task_test_dir=$(mktemp -d /tmp/fluidvoice-history-tests.XXXXXX)
trap 'rm -rf "$task_test_dir"' EXIT
# Reuse the brand schema without admitting the production disk/defaults store.
sed '/^nonisolated final class BrandPackageStore:/,$d' Sources/Fluid/Branding/BrandPackage.swift > "$task_test_dir/BrandPackageTypes.swift"
# Compile the production record and history mapping without pulling in the
# unrelated file-transcript/chat stores and their app dependencies.
sed '/^extension FileTranscriptionEntry/,$d' \
    Sources/Fluid/Persistence/Search/SearchIndexRecord.swift > "$task_test_dir/HistorySearchRecord.swift"
# Reuse the exact immutable PCM value type; this persistence-only probe keeps WAV I/O inert.
sed '/^nonisolated struct DictationAudioMetadata:/,$d' \
    Sources/Fluid/Persistence/DictationAudioHistoryStore.swift > "$task_test_dir/DictationAudioSnapshot.swift"
xcrun swiftc -O -parse-as-library \
    Sources/Fluid/Localization/AppLocalization.swift \
    Sources/Fluid/Branding/AppBrand.swift \
    "$task_test_dir/BrandPackageTypes.swift" \
    Tests/Support/StandaloneBrandPackageStore.swift \
    Sources/Fluid/Branding/BrandDistribution.swift \
    Sources/Fluid/Persistence/Search/HistorySearchRevision.swift \
    "$task_test_dir/HistorySearchRecord.swift" \
    Sources/Fluid/Account/AccountDomain.swift Sources/Fluid/Account/PrivateProfileStorage.swift \
    Sources/Fluid/Account/PrivateProfileDefaults.swift \
    "$task_test_dir/DictationAudioSnapshot.swift" \
    Sources/Fluid/Services/DictionaryAcousticEvidence.swift \
    Sources/Fluid/Services/DictionaryHistoryReplacement.swift \
    Sources/Fluid/Services/DictionaryCorrectionEditPolicy.swift \
    Sources/Fluid/Persistence/TranscriptionHistoryDatabase.swift \
    Sources/Fluid/Persistence/TranscriptionHistoryStore.swift \
    Sources/Fluid/Persistence/SourceTranscriptCorrection.swift \
    Tests/HistoryPersistenceBoundaryTests.swift \
    -lsqlite3 -o "$task_test_dir/history-tests"
# These weak imports resolve to null on early macOS 27.2 betas even though
# their OS version passes the SDK's availability check.
xcrun nm -u "$task_test_dir/history-tests" > "$task_test_dir/imports.txt"
if grep -Eq '\$s10Foundation4DateV2(ge|le)oiy' "$task_test_dir/imports.txt"; then
    echo "FAIL: history imports Foundation Date >= / <= symbols missing on early macOS 27.2 betas" >&2
    exit 1
fi
echo "PASS: history does not import unavailable Foundation Date >= / <= symbols"
"$task_test_dir/history-tests"
