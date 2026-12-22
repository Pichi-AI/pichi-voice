#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
task_test_dir="$PWD/.build/account-session-tests"
mkdir -p "$task_test_dir"
xcrun swiftc -parse-as-library -swift-version 6 -default-isolation MainActor \
    -module-cache-path "$task_test_dir/ModuleCache" \
    Sources/Fluid/Localization/AppLocalization.swift Sources/Fluid/Branding/AppBrand.swift \
    Sources/Fluid/Branding/BrandPackage.swift Sources/Fluid/Branding/BrandDistribution.swift \
    Sources/Fluid/Persistence/ProtectedDataAccessError.swift Sources/Fluid/Networking/RedirectRefusal.swift Sources/Fluid/Account/Account*.swift \
    Sources/Fluid/Services/CloudPublication/PichiPublicationRetryPolicy.swift \
    Tests/Support/SyntheticPreferences.swift Tests/AccountSessionTests.swift Tests/AccountLegacySessionTests.swift \
    -o "$task_test_dir/tests"
# The helper removes every preference domain of the run after the tests exit, also on failure.
python3 -S Tests/Support/synthetic_preferences.py --namespace account.synthetic. -- "$task_test_dir/tests"
