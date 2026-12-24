#!/usr/bin/env bash
set -euo pipefail

pichi_action="${1:-}"
if [[ "$pichi_action" != "build" && "$pichi_action" != "test" && "$pichi_action" != "regression" ]]; then
    printf '%s\n' 'Usage: bash scripts/dev/macos.sh build|test|regression [-only-testing:target/class/test ...]' >&2
    exit 1
fi
pichi_root="$(git rev-parse --show-toplevel)"
cd "$pichi_root"
bash scripts/dev/assert-worktree.sh
if [[ "$(uname -s)" != "Darwin" ]]; then
    printf '%s\n' 'This command requires macOS and full Xcode.' >&2
    exit 1
fi
pichi_destination='platform=macOS,arch=arm64'
pichi_test_args=(
    -skip-testing:FluidDictationIntegrationTests/DictationE2ETests/testDictationEndToEnd_whisperTiny_transcribesFixture
)
# A separate directory keeps the regression identity from replacing the product of macos.sh build.
pichi_derived_data="$pichi_root/.build/Xcode"
if [[ "$pichi_action" == "regression" ]]; then
    pichi_derived_data="$pichi_root/.build/XcodeRegression"
fi
pichi_args=(
    -project Fluid.xcodeproj
    -scheme Fluid
    -destination "$pichi_destination"
    -derivedDataPath "$pichi_derived_data"
    -clonedSourcePackagesDirPath "$pichi_root/.build/SourcePackages"
    CODE_SIGN_IDENTITY=
    CODE_SIGNING_REQUIRED=NO
    CODE_SIGNING_ALLOWED=NO
)
if [[ "$pichi_action" == "test" ]]; then
    pichi_args+=("${pichi_test_args[@]}")
fi
if [[ "$pichi_action" == "regression" ]]; then
    shift
    for pichi_selector in "$@"; do
        case "$pichi_selector" in
            -only-testing:*|-skip-testing:*) pichi_test_args+=("$pichi_selector") ;;
            *) printf 'Unsupported regression argument: %s\n' "$pichi_selector" >&2; exit 1 ;;
        esac
    done
    pichi_revision="$(git rev-parse HEAD)"
    pichi_run_id="$(date -u +%Y%m%dT%H%M%SZ)-${pichi_revision:0:8}-$$"
    pichi_run="$pichi_root/.build/regression/$pichi_run_id"
    mkdir -p "$pichi_run"
    printf 'Revision: %s\n' "$pichi_revision" > "$pichi_run/run.txt"
    # PICHI_REGRESSION_COVERAGE=1 records code coverage in both result bundles. scripts/dev/verify --coverage sets it
    # and summarizes the bundle afterwards with scripts/dev/coverage-summary.py. Without it the run is unchanged.
    pichi_coverage_args=()
    if [[ "${PICHI_REGRESSION_COVERAGE:-}" == "1" ]]; then
        pichi_coverage_args=(-enableCodeCoverage YES ENABLE_CODE_COVERAGE=YES CLANG_COVERAGE_MAPPING=YES)
        printf '%s\n' 'Code coverage: on' >> "$pichi_run/run.txt"
    fi
    if [[ -n "$(git status --porcelain)" ]]; then
        printf '%s\n' 'Working tree: dirty' >> "$pichi_run/run.txt"
    else
        printf '%s\n' 'Working tree: clean' >> "$pichi_run/run.txt"
    fi
    printf 'Regression artifacts: %s\n' "$pichi_run"
    case "$pichi_root" in
        "$HOME"/Documents/*)
            printf '%s\n' 'Warning: this worktree is under ~/Documents. macOS can block the test host in open() here.' \
                'If the host hangs, use a worktree outside ~/Documents.' >&2
            ;;
    esac
    # The per-run home of the test host lives outside the worktree: under ~/Documents the host writes about 1 GB
    # in a protected folder where macOS can block open(). A run that was killed leaves its home behind, so every
    # run first removes the homes whose owner process is gone.
    pichi_homes_root="${PICHI_REGRESSION_HOMES:-$HOME/Library/Caches/pichi-voice-regression-homes}"
    while [[ "$pichi_homes_root" == */ ]]; do pichi_homes_root="${pichi_homes_root%/}"; done
    pichi_home_folder="$HOME"
    while [[ "$pichi_home_folder" == */ ]]; do pichi_home_folder="${pichi_home_folder%/}"; done
    case "$pichi_homes_root" in
        /?*) ;;
        *) printf 'PICHI_REGRESSION_HOMES must be an absolute path other than /, not "%s".\n' "$pichi_homes_root" >&2; exit 1 ;;
    esac
    if [[ "$pichi_homes_root" == "$pichi_home_folder" ]]; then
        printf 'PICHI_REGRESSION_HOMES must be a folder reserved for regression homes, not the home folder.\n' >&2
        exit 1
    fi
    # The checks above are lexical. A symlink, or a path such as $HOME/cache/.., can still lead to the home folder,
    # and the sweep below removes folders by name, so the root must be its own physical path before anything runs.
    pichi_refuse_homes_root() {
        printf 'PICHI_REGRESSION_HOMES must be a physical path of a folder reserved for regression homes: %s (%s).\n' \
            "$pichi_homes_root" "$1" >&2
        exit 1
    }
    pichi_check_homes_root() {
        local probe="$pichi_homes_root" physical physical_home
        case "/$pichi_homes_root/" in
            */./*|*/../*) pichi_refuse_homes_root 'it has . or .. components' ;;
        esac
        # A root that does not exist yet is created later, so its nearest existing ancestor is checked instead.
        while [[ ! -e "$probe" && ! -L "$probe" ]]; do
            probe="${probe%/*}"
            [[ -n "$probe" ]] || probe=/
        done
        [[ ! -L "$probe" ]] || pichi_refuse_homes_root 'it is, or lies under, a symbolic link'
        [[ -d "$probe" ]] || pichi_refuse_homes_root 'it is not a folder'
        physical="$(cd -P -- "$probe" 2>/dev/null && pwd -P)" || pichi_refuse_homes_root 'it cannot be resolved'
        [[ "$physical" == "$probe" ]] || pichi_refuse_homes_root "its physical path is $physical"
        physical_home="$(cd -P -- "$pichi_home_folder" 2>/dev/null && pwd -P)" || physical_home="$pichi_home_folder"
        if [[ "$probe" == "$pichi_homes_root" ]]; then
            [[ "$physical" != / ]] || pichi_refuse_homes_root 'it is the root folder'
            case "$physical_home/" in
                "$physical"/*) pichi_refuse_homes_root 'it is, or contains, the home folder' ;;
            esac
        fi
    }
    pichi_check_homes_root
    # PICHI_REGRESSION_HOME_SEED=<folder> puts the content of the folder into the new home, for example the models of
    # scripts/dev/speech-models.py, which the tests would otherwise download.
    if [[ -n "${PICHI_REGRESSION_HOME_SEED:-}" && ! -d "$PICHI_REGRESSION_HOME_SEED" ]]; then
        printf 'PICHI_REGRESSION_HOME_SEED is not a folder: %s\n' "$PICHI_REGRESSION_HOME_SEED" >&2
        exit 1
    fi
    # Remove one run-owned home, and nothing else: the target must be a single folder directly under the homes
    # root, which was checked above to be an absolute path that is neither / nor the home folder.
    pichi_remove_home() {
        local target="${1:-}" name
        [[ -n "$target" ]] || return 0
        case "$target" in
            "$pichi_homes_root"/?*) name="${target#"$pichi_homes_root"/}" ;;
            *) printf 'Refusing to remove %s: it is not under %s.\n' "$target" "$pichi_homes_root" >&2; return 1 ;;
        esac
        case "$name" in
            */*|.|..) printf 'Refusing to remove %s: it is not a single folder under %s.\n' "$target" "$pichi_homes_root" >&2; return 1 ;;
        esac
        rm -rf -- "$target" "$target.owner"
    }
    # A home is <run id>/ with <run id>.owner next to it holding the pid of the run that made it. A reused pid
    # only delays the removal to a later run.
    pichi_sweep_homes() {
        local owner_file owner home
        [[ -d "$pichi_homes_root" ]] || return 0
        for owner_file in "$pichi_homes_root"/*.owner; do
            [[ -e "$owner_file" ]] || continue
            owner="$(cat "$owner_file" 2>/dev/null || true)"
            [[ "$owner" =~ ^[0-9]+$ ]] || continue
            if ! kill -0 "$owner" 2>/dev/null; then
                home="${owner_file%.owner}"
                printf 'Removing the test home %s of process %s, which ended.\n' "$home" "$owner" >&2
                pichi_remove_home "$home" || true
            fi
        done
    }
    pichi_sweep_homes
    touch "$pichi_run/build-start"
    # Debug is required for the existing test-host launch and language overrides.
    pichi_build_status=0
    # Tests write settings and caches under their bundle identity. Keep them away from manual Debug builds.
    xcodebuild "${pichi_args[@]}" -configuration Debug PICHI_BUNDLE_IDENTIFIER=ai.pichi.voice.regression \
        ${pichi_coverage_args[@]+"${pichi_coverage_args[@]}"} \
        -resultBundlePath "$pichi_run/build.xcresult" build-for-testing \
        2>&1 | tee "$pichi_run/build.log" || pichi_build_status=$?
    if [[ "$pichi_build_status" -ne 0 ]]; then
        printf 'Build failed (exit %s); tests were not run.\n' "$pichi_build_status" \
            | tee "$pichi_run/summary.txt"
        exit "$pichi_build_status"
    fi
    # Where the time of a run goes. verify copies these lines into its receipt, which GitHub prints for a green run too.
    # Xcode writes the state of the packages when it has fetched them, and leaves the file alone when nothing was missing.
    pichi_build_start="$(date -r "$pichi_run/build-start" +%s)"
    pichi_packages_ready="$(date -r "$pichi_root/.build/SourcePackages/workspace-state.json" +%s 2>/dev/null || printf 0)"
    if (( pichi_packages_ready < pichi_build_start )); then pichi_packages_ready="$pichi_build_start"; fi
    printf 'Seconds for packages: %s\nSeconds for build: %s\n' "$((pichi_packages_ready - pichi_build_start))" \
        "$(($(date +%s) - pichi_packages_ready))" >> "$pichi_run/run.txt"
    # Each run gets its own home, outside the worktree (see above), so Application Support, Caches and model
    # folders start empty and nothing a run downloads or writes reaches the shared regression identity.
    # PICHI_REGRESSION_SHARED_HOME=1 keeps the shared identity for a deliberate real-model replay.
    pichi_test_home=""
    pichi_home_args=()
    if [[ "${PICHI_REGRESSION_SHARED_HOME:-}" != "1" ]]; then
        pichi_test_home="$pichi_homes_root/$pichi_run_id"
        pichi_home_args=(--home "$pichi_test_home")
    fi
    pichi_xctestrun="$(python3 -S scripts/dev/macos-regression.py configure \
        "$pichi_derived_data/Build/Products" "$pichi_run/build-start" "$pichi_run_id" ${pichi_home_args[@]+"${pichi_home_args[@]}"})"
    # Every worktree tests under the same identity, so its preferences and Keychain items are shared
    # (Application Support is per run, see above). Builds stay parallel; test runs take turns through one lock.
    # Waiting counts toward the step limit of scripts/dev/verify, so run one gate per machine.
    pichi_lock="${PICHI_REGRESSION_LOCK:-$HOME/Library/Caches/pichi-voice-regression.lock}"
    mkdir -p "$(dirname "$pichi_lock")"
    pichi_lock_waited=0
    pichi_lock_missing=0
    while ! mkdir "$pichi_lock" 2>/dev/null; do
        if [[ ! -d "$pichi_lock" ]]; then
            # mkdir failed with no lock to wait for: its folder cannot be written. Retry in case the
            # holder released the lock in between, then stop instead of waiting forever.
            pichi_lock_missing=$((pichi_lock_missing + 1))
            if (( pichi_lock_missing >= 3 )); then
                printf 'Cannot create the regression lock %s.\n' "$pichi_lock" >&2
                exit 1
            fi
            continue
        fi
        pichi_lock_missing=0
        pichi_lock_owner="$(cat "$pichi_lock/pid" 2>/dev/null || true)"
        # A holder that ended, or one that never wrote its pid within a minute, left the lock behind.
        # The removal is best effort: two waiters that see the same dead holder within milliseconds
        # could both run, which is no worse than having no lock.
        if { [[ -n "$pichi_lock_owner" ]] && ! kill -0 "$pichi_lock_owner" 2>/dev/null \
                && [[ "$(cat "$pichi_lock/pid" 2>/dev/null || true)" == "$pichi_lock_owner" ]]; } \
            || { [[ -z "$pichi_lock_owner" ]] && [[ -n "$(find "$pichi_lock" -maxdepth 0 -mmin +1 2>/dev/null)" ]]; }; then
            printf 'Removing a stale regression lock of process %s.\n' "${pichi_lock_owner:-unknown}" >&2
            rm -rf "$pichi_lock"
            continue
        fi
        if (( pichi_lock_waited % 60 == 0 )); then
            printf 'Waiting for the tests of %s (pid %s) to finish.\n' \
                "$(cat "$pichi_lock/root" 2>/dev/null || printf 'another worktree')" "${pichi_lock_owner:-unknown}" >&2
        fi
        sleep 2
        pichi_lock_waited=$((pichi_lock_waited + 2))
    done
    printf '%s\n' "$$" > "$pichi_lock/pid"
    printf '%s\n' "$pichi_root" > "$pichi_lock/root"
    # The home belongs to this run alone: it is removed with the lock, also after an interruption. A kill that
    # no trap sees is cleaned up by the next run through the owner file.
    trap 'rm -rf "$pichi_lock"; pichi_remove_home "$pichi_test_home"' EXIT
    if [[ -n "$pichi_test_home" ]]; then
        mkdir -p "$pichi_homes_root"
        printf '%s\n' "$$" > "$pichi_test_home.owner"
        mkdir -p "$pichi_test_home/Library/Application Support" "$pichi_test_home/Library/Caches"
        if [[ -n "${PICHI_REGRESSION_HOME_SEED:-}" ]]; then
            cp -R "$PICHI_REGRESSION_HOME_SEED/." "$pichi_test_home/"
            printf 'Test home filled from %s\n' "$PICHI_REGRESSION_HOME_SEED" >> "$pichi_run/run.txt"
        fi
        # Settings do not follow CFFIXED_USER_HOME: every run of every worktree shares one domain. Empty it, so that a
        # run starts as on a new GitHub machine and a value that an interrupted run left cannot fail this one. Only the
        # shared lock keeps other runs away from the domain, so a run with a lock of its own leaves it alone.
        if [[ -z "${PICHI_REGRESSION_LOCK:-}" ]]; then
            defaults delete ai.pichi.voice.regression.debug > /dev/null 2>&1 || true
        fi
    fi
    printf 'Regression lock taken after %s s of waiting.\n' "$pichi_lock_waited" >> "$pichi_run/run.txt"
    touch "$pichi_run/tests-start"
    pichi_test_status=0
    pichi_test_start="$SECONDS"
    xcodebuild -xctestrun "$pichi_xctestrun" -destination "$pichi_destination" \
        -derivedDataPath "$pichi_derived_data" \
        -resultBundlePath "$pichi_run/tests.xcresult" -parallel-testing-enabled NO \
        ${pichi_coverage_args[@]+"${pichi_coverage_args[@]}"} \
        "${pichi_test_args[@]}" test-without-building 2>&1 | tee "$pichi_run/test.log" \
        || pichi_test_status=$?
    # Tests leave an empty file in ~/Library/Preferences for every settings suite they clear, hundreds in a full run
    # (docs/development/testing.md). They go before the lock, so that the next run's files are not among them. The
    # outcome is noted in run.txt and never changes the result of the run.
    python3 -S Tests/Support/synthetic_preferences.py --empty-since "$pichi_run/tests-start" \
        ${PICHI_REGRESSION_PREFERENCES:+--folder "$PICHI_REGRESSION_PREFERENCES"} >> "$pichi_run/run.txt" 2>&1 || true
    # The next run may take the lock at once, so from here on an interruption must leave it alone.
    trap 'pichi_remove_home "$pichi_test_home"' EXIT
    rm -rf "$pichi_lock"
    printf 'Seconds for tests: %s\n' "$((SECONDS - pichi_test_start))" >> "$pichi_run/run.txt"
    if [[ -n "$pichi_test_home" ]]; then
        printf 'Test home held %s before removal.\n' "$(du -sh "$pichi_test_home" 2>/dev/null | cut -f1)" >> "$pichi_run/run.txt"
        pichi_remove_home "$pichi_test_home"
    fi
    trap - EXIT
    # Extract the actual report even when xcodebuild failed. Missing results fail closed.
    pichi_summary_status=0
    xcrun xcresulttool get test-results summary --path "$pichi_run/tests.xcresult" \
        --compact > "$pichi_run/summary.json" 2> "$pichi_run/summary-error.log" \
        || pichi_summary_status=$?
    if [[ "$pichi_summary_status" -eq 0 ]]; then
        python3 -S scripts/dev/macos-regression.py summarize "$pichi_run/summary.json" \
            "$pichi_test_status" 2>&1 | tee "$pichi_run/summary.txt" || pichi_summary_status=$?
    else
        cat "$pichi_run/summary-error.log" >&2
        printf 'Test report unavailable; xcodebuild exit: %s.\n' "$pichi_test_status" \
            | tee "$pichi_run/summary.txt"
    fi
    if [[ "$pichi_test_status" -ne 0 ]]; then
        exit "$pichi_test_status"
    fi
    exit "$pichi_summary_status"
fi
exec xcodebuild "${pichi_args[@]}" "$pichi_action"
