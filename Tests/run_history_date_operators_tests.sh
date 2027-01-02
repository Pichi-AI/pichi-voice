#!/bin/sh
# Pichi: early macOS 27.2 betas lack Foundation's Date >= and <= symbols although the SDK treats them as available,
# so a history file that uses them stops the app at launch there. The parent checks the objects of its Xcode build
# in Tests/run_ci_checks.sh, which Pichi's gate does not run; this probe checks the same files on their own.
set -eu
cd "$(dirname "$0")/.."
task_developer_dir="${DEVELOPER_DIR:-$(xcode-select -p)}"
if [ ! -d "$task_developer_dir/Platforms/MacOSX.platform" ]; then
    echo "Select a full Xcode with DEVELOPER_DIR before running these tests." >&2
    exit 1
fi
export DEVELOPER_DIR="$task_developer_dir"
task_test_dir=$(mktemp -d /tmp/pichi-history-date-operators.XXXXXX)
trap 'rm -rf "$task_test_dir"' EXIT
sed '/^nonisolated final class BrandPackageStore:/,$d' Sources/Fluid/Branding/BrandPackage.swift > "$task_test_dir/BrandPackageTypes.swift"
sed '/^extension FileTranscriptionEntry/,$d' \
    Sources/Fluid/Persistence/Search/SearchIndexRecord.swift > "$task_test_dir/HistorySearchRecord.swift"
# Nothing here runs: these two only let the history files compile without the settings and the dictionary.
cat > "$task_test_dir/Doubles.swift" <<'SWIFT'
import Foundation
final class SettingsStore: @unchecked Sendable {
    static let shared = SettingsStore()
    var audioHistoryBudgetBytes: Int64 = 0
    var weekendsDontBreakStreak = false
}

actor DictionaryNegativeExampleStore {
    static func scoped(to profile: PrivateProfileSnapshot) -> DictionaryNegativeExampleStore { Self() }
    func removeRetainedEvidence(ids: Set<UUID>) {}
}
SWIFT
xcrun swiftc -O -wmo -parse-as-library -emit-object -module-name HistoryDateOperators \
    "$task_test_dir/Doubles.swift" \
    Sources/Fluid/Localization/AppLocalization.swift \
    Sources/Fluid/Branding/AppBrand.swift \
    "$task_test_dir/BrandPackageTypes.swift" \
    Tests/Support/StandaloneBrandPackageStore.swift \
    Sources/Fluid/Branding/BrandDistribution.swift \
    Sources/Fluid/Persistence/Search/HistorySearchRevision.swift \
    "$task_test_dir/HistorySearchRecord.swift" \
    Sources/Fluid/Account/AccountDomain.swift Sources/Fluid/Account/PrivateProfileStorage.swift \
    Sources/Fluid/Account/PrivateProfileDefaults.swift \
    Sources/Fluid/Persistence/DictationAudioHistoryStore.swift \
    Sources/Fluid/Services/DebugLogger.swift Sources/Fluid/Services/FileLogger.swift \
    Sources/Fluid/Services/DictionaryAcousticEvidence.swift \
    Sources/Fluid/Services/DictionaryHistoryReplacement.swift \
    Sources/Fluid/Services/DictionaryCorrectionEditPolicy.swift \
    Sources/Fluid/Persistence/TranscriptionHistoryDatabase.swift \
    Sources/Fluid/Persistence/TranscriptionHistoryStore.swift Sources/Fluid/Persistence/TranscriptionHistoryStore+Pichi.swift \
    Sources/Fluid/Persistence/SourceTranscriptCorrection.swift \
    -o "$task_test_dir/history.o"
missing='\$s10Foundation4DateV2(ge|le)oiy'
imports() { xcrun nm -u "$1" > "$task_test_dir/imports.txt"; grep -Eq "$missing" "$task_test_dir/imports.txt"; }
if imports "$task_test_dir/history.o"; then
    echo "FAIL: history imports Foundation Date >= / <= symbols missing on early macOS 27.2 betas" >&2
    exit 1
fi
# The SDK declares these operators from 27.2 on. An older one, as on GitHub's runner, compiles the comparison in place.
sdk_version=$(xcrun --sdk macosx --show-sdk-version)
if [ "$(printf '%s\n' 27.2 "$sdk_version" | sort -V | head -n 1)" != 27.2 ]; then
    echo "PASS: history does not import Foundation Date >= / <= symbols; SDK $sdk_version does not have them"
    exit 0
fi
# The check itself has to notice such a comparison, or a renamed symbol would pass unseen.
printf 'import Foundation\npublic func late(_ a: Date, _ b: Date) -> Bool { a >= b }\n' > "$task_test_dir/late.swift"
xcrun swiftc -O -parse-as-library -emit-object "$task_test_dir/late.swift" -o "$task_test_dir/late.o"
if ! imports "$task_test_dir/late.o"; then
    echo "FAIL: the check no longer finds Foundation's Date >= in an object that uses it" >&2
    exit 1
fi
echo "PASS: history does not import unavailable Foundation Date >= / <= symbols"
