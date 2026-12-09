#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
task_test_dir="$PWD/.build/meeting-asr-prepared-provider-tests"
mkdir -p "$task_test_dir"
# Keep the authoritative pipeline-version declaration without linking the model pipeline.
python3 -S - "$task_test_dir" <<'PYCODE'
from pathlib import Path
import sys
source = Path('Sources/Fluid/Services/Meeting/MeetingProcessingPipeline.swift').read_text()
versions = [line.strip() for line in source.splitlines() if line.strip().startswith('nonisolated static let pipelineVersion =')]
assert len(versions) == 1, 'The pipeline owns one authoritative version'
(Path(sys.argv[1]) / 'PipelineVersion.swift').write_text('nonisolated enum MeetingProcessingPipeline {\n    ' + versions[0] + '\n}\n')
# MeetingFinalProcessingConfiguration stores the frozen capture-clock policy (120); take the actual
# declaration without linking MeetingModels.swift.
models = Path('Sources/Fluid/Services/Meeting/MeetingModels.swift').read_text()
marker = 'nonisolated enum MeetingRecordingTimePolicy: String, Codable, Sendable {'
assert models.count(marker) == 1, 'Expected one production recording time policy declaration'
start = models.index(marker)
(Path(sys.argv[1]) / 'RecordingTimePolicy.swift').write_text('import Foundation\n' + models[start:models.index('\n}\n', start) + 3])
sys.path.insert(0, 'Tests')
from Standalone.ProbeContractDependencies import declaration, meeting_checkpoint_failure
settings = Path('Sources/Fluid/Persistence/SettingsStoreMeetingPreferences.swift').read_text()
support = Path('Tests/Support/StandaloneMeetingProcessingDependencies.swift').read_text()
support = support.replace('enum SettingsStore {', 'enum SettingsStore {\n' + declaration(settings, '    nonisolated struct CustomDictionaryEntry:') , 1)
(Path(sys.argv[1]) / 'ProcessingDependencies.swift').write_text(support + meeting_checkpoint_failure())
fingerprints = Path('Sources/Fluid/Services/Meeting/Backend/MeetingCanonicalEvidenceTypes.swift').read_text()
(Path(sys.argv[1]) / 'Fingerprint.swift').write_text('import Foundation\n' + declaration(fingerprints, 'nonisolated enum MeetingConfigFingerprintEncoding {'))
PYCODE
# Compile the actual owner, scope, immutable configuration and additive service contract.
# The portable harness supplies inert neighboring contracts. No weights, network, capture,
# native app build, activity lease acquisition or model inference runs in this test.
if ! xcrun swiftc -parse-as-library -swift-version 5 -strict-concurrency=targeted -default-isolation MainActor -D DEBUG \
    -module-cache-path "$task_test_dir/ModuleCache" \
    "$task_test_dir/PipelineVersion.swift" "$task_test_dir/RecordingTimePolicy.swift" \
    Sources/Fluid/Localization/AppLocalization.swift \
    Sources/Fluid/Services/ASRActivityLease.swift \
    "$task_test_dir/ProcessingDependencies.swift" "$task_test_dir/Fingerprint.swift" \
    Sources/Fluid/Services/ParakeetSpeechModelCatalog.swift \
    Sources/Fluid/Services/Meeting/MeetingProcessingConfiguration.swift \
    Sources/Fluid/Services/Meeting/MeetingASRPreparationOwner.swift \
    Sources/Fluid/Services/Meeting/MeetingASRPreparedScope.swift \
    Sources/Fluid/Services/Meeting/MeetingASRServiceContract.swift \
    Tests/MeetingASRPreparedProviderTests.swift -o "$task_test_dir/tests" \
    2>"$task_test_dir/compiler.log"; then
    cat "$task_test_dir/compiler.log"
    exit 1
fi
if [[ -s "$task_test_dir/compiler.log" ]]; then
    echo "Compiler diagnostics saved: $task_test_dir/compiler.log"
fi
"$task_test_dir/tests"
