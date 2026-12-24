#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
task_test_dir=$(mktemp -d "${TMPDIR:-/tmp}/pichi-analytics-profile.XXXXXX")
trap 'rm -rf "$task_test_dir"' EXIT HUP INT TERM
python3 Tests/Support/write_private_profile_standalone_types.py "$task_test_dir/ProfileTypes.swift"
# The production cores, stores, database and profile storage compile unchanged. The transport, the failure log
# and the unrelated SettingsStore are inert doubles in the test file.
xcrun swiftc -default-isolation MainActor -parse-as-library \
    -module-cache-path "$task_test_dir/ModuleCache" "$task_test_dir/ProfileTypes.swift" \
    Sources/Fluid/Account/PrivateProfileStorage.swift Sources/Fluid/Account/PrivateProfileDefaults.swift \
    Sources/Fluid/Analytics/AnalyticsConfig.swift Sources/Fluid/Analytics/AnalyticsEvent.swift \
    Sources/Fluid/Analytics/AnalyticsSystemConfiguration.swift Sources/Fluid/Analytics/AnalyticsDatabase.swift \
    Sources/Fluid/Analytics/AnalyticsIdentityStore.swift Sources/Fluid/Analytics/InstallationAnalytics.swift \
    Sources/Fluid/Analytics/AnalyticsService.swift \
    Tests/Support/SyntheticPreferences.swift Tests/Support/StandaloneReviewScene.swift Tests/AnalyticsPrivateProfileTests.swift \
    -o "$task_test_dir/tests"
# The helper removes every preference domain of the run after the checks exit, also on failure.
python3 -S Tests/Support/synthetic_preferences.py --namespace synthetic.profile-stores. \
    --manifest "$task_test_dir/owned-domains.json" -- "$task_test_dir/tests"
