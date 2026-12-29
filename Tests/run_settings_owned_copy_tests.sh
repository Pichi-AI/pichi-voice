#!/bin/sh
set -eu
task_repo_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$task_repo_dir"
task_dir="$task_repo_dir/.build/settings-owned-copy-tests"
task_bundle="$task_dir/SettingsCopyFixture.app"
mkdir -p "$task_bundle/Contents/MacOS" "$task_bundle/Contents/Resources"

# Compile actual owned copy expressions and catalog without creating any UI,
# asking for permissions, enumerating hardware or reading installed preferences.
python3 -S - "$task_dir" "${1:-}" <<'PY'
from pathlib import Path
import plistlib
import subprocess
import sys

output, reference = Path(sys.argv[1]), sys.argv[2]
def read(path):
    return subprocess.check_output(['git', 'show', f'{reference}:{path}'], text=True) if reference else Path(path).read_text()
def unique(source, marker):
    assert source.count(marker) == 1, f'Expected one owned copy boundary: {marker}'
    return source.index(marker)
source = read('Sources/Fluid/UI/SettingsView.swift')
def method(marker):
    start = unique(source, marker)
    return source[start:source.index('\n    }', start) + len('\n    }')].replace('private static', 'static', 1)
# Each row draws its step with this expression, so the checks render through it too.
renderer = 'Text(Self.markdown(AppLocalization.text(step)))'
unique(source, renderer)
render_expression = renderer[len('Text('):-1]
# Extract the instructions from the microphone group. Verify the same condition
# that the view uses before showing actions, including restricted system policy.
group = method('    private var microphoneAccessGroup:')
opening = 'self.accessSteps(\n'
start = unique(group, opening) + len(opening)
lines = group[start:].splitlines()
end = next(index for index, line in enumerate(lines) if line.strip() == ')')
expression = '\n'.join(lines[:end]).strip()
if 'let status = self.asr.micStatus' in group:
    binding = 'let status = self.asr.micStatus'
    condition = next(line.strip() for line in group.splitlines() if line.lstrip().startswith('if status == .notDetermined ||'))
    assert condition.endswith(" {") and unique(group, binding) < unique(group, condition) < start
    # A later refactor must not move the steps after the conditional or into
    # its restricted branch. The guided and informational rows are siblings.
    outside = unique(group, '\n            } else {\n                FluidSettingsRow(')
    assert start + len('\n'.join(lines[:end])) < outside
    assert 'Button(' not in group[outside:]
    assert expression.startswith('status == .notDetermined')
    microphone = binding + '\n' + condition + '\nreturn ' + expression + '\n}\nreturn []'
else:
    # Allow the baseline revision to be passed as the optional argument.
    assert expression.startswith('self.asr.micStatus == .notDetermined')
    microphone = expression
start = unique(source, 'self.accessSteps([') + len('self.accessSteps(')
accessibility = source[start:source.index('\n            ])', start) + len('\n            ]')].strip()
device = method('    private static func outputDeviceDisplayName(')
markdown = method('    private static func markdown(')
fixture = ('import Foundation\nstruct SettingsCopyFixture {\n'
           'enum MicStatus { case notDetermined, denied, restricted }\n'
           'struct ASR { var micStatus: MicStatus }\n'
           'var asr: ASR\nvar appDisplayName: String\n'
           'func microphoneSteps() -> [String] { ' + microphone + ' }\n'
           'func accessibilitySteps() -> [String] { ' + accessibility + ' }\n'
           + device + '\n' + markdown + '\nstatic func renderInstruction(_ step: String) -> AttributedString { '
           + render_expression + ' }\n}\n')
(output / 'SettingsCopyFixture.swift').write_text(fixture)

settings = read('Sources/Fluid/Persistence/SettingsStore.swift')
def enum_declaration(marker):
    start = unique(settings, marker)
    brace = settings.index('{', start)
    depth, end = 1, brace + 1
    while depth:
        depth += (settings[end] == '{') - (settings[end] == '}')
        end += 1
    return settings[start:end]
(output / 'OverlayMetadata.swift').write_text('enum SettingsStore {\n' + enum_declaration('    enum OverlaySize:')
    + '\n' + enum_declaration('    enum OverlayPosition:') + '\n}\n')

package = Path('Sources/Fluid/Branding/BrandPackage.swift').read_text()
marker = 'nonisolated final class BrandPackageStore:'
unique(package, marker)
(output / 'BrandPackageTypes.swift').write_text(package[:package.index(marker)])
(output / 'Localizable.xcstrings').write_text(read('Sources/Fluid/Localization/Localizable.xcstrings'))
(output / 'SettingsCopyFixture.app/Contents/Info.plist').write_bytes(plistlib.dumps({
    'CFBundleIdentifier': 'ai.pichi.settings-copy.fixture', 'CFBundleExecutable': 'tests',
    'CFBundlePackageType': 'APPL', 'CFBundleDevelopmentRegion': 'en', 'CFBundleLocalizations': ['en', 'ru'],
}))
PY

xcrun xcstringstool compile "$task_dir/Localizable.xcstrings" \
    --output-directory "$task_bundle/Contents/Resources" --language en --language ru
xcrun swiftc -parse-as-library -module-cache-path "$task_dir/ModuleCache" \
    Sources/Fluid/Localization/AppLocalization.swift Sources/Fluid/Branding/AppBrand.swift \
    Sources/Fluid/Branding/BrandDistribution.swift "$task_dir/BrandPackageTypes.swift" \
    "$task_dir/SettingsCopyFixture.swift" "$task_dir/OverlayMetadata.swift" \
    Tests/SettingsOwnedCopyTests.swift -o "$task_bundle/Contents/MacOS/tests"
"$task_bundle/Contents/MacOS/tests"
