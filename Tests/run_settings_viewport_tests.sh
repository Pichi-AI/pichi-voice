#!/bin/sh
set -eu
task_repo_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$task_repo_dir"
task_test_dir="${PICHI_SETTINGS_VIEWPORT_OUTPUT_DIR:-$task_repo_dir/.build/settings-viewport-tests}"
task_scroll_source="${PICHI_SETTINGS_VIEWPORT_SOURCE:-$task_repo_dir/Sources/Fluid/UI/SettingsSearchPresentation.swift}"
task_bundle_dir="$task_test_dir/SettingsHeaderFixture.app"
mkdir -p "$task_bundle_dir/Contents/MacOS" "$task_bundle_dir/Contents/Resources"

# Exercise the real settings group and rows, page padding, scroll view and window sizes.
# Inert bindings avoid saved settings, audio and visible windows.
python3 -S - "$task_test_dir" "$task_scroll_source" <<'PY'
from pathlib import Path
import plistlib
import re
import sys
out = Path(sys.argv[1])
src = Path('Sources/Fluid/UI/SettingsView.swift').read_text()
window = Path('Sources/Fluid/ContentView.swift').read_text()
store = Path('Sources/Fluid/Persistence/SettingsStore.swift').read_text()


def only(text, marker):
    assert text.count(marker) == 1, f'{text.count(marker)} times in the source: {marker!r}'
    return text.index(marker)


# The fixture has the nesting of the General page: a scroll view, a column of groups, one page width.
only(src, '            VStack(spacing: 16) {\n                self.generalPage\n                    .shownInSettingsSection(.general, ')
only(src, '    private var generalPage: some View {\n        VStack(alignment: .leading, spacing: FluidSettingsLayout.groupSpacing) {\n')
only(src, '            .padding(.bottom, 28)\n            // Settings read best at a fixed width; a bigger popup adds margin, not longer rows.\n            .fluidPageContent(width: .form)\n')
group = src[only(src, '            FluidSettingsGroup(title: "Startup") {\n'):only(src, '            FluidSettingsGroup(title: "Appearance") {\n')]
helper = src[only(src, '    func switchRow(\n'):only(src, '    /// A full-width slider under its row')]
status = store[only(store, '    private(set) var launchAtStartupStatusMessage =\n'):].splitlines()[1].strip()
assert status.startswith('"') and status.endswith('"')
for old, new in [('self.launchAtStartupBinding', '.constant(false)'),
                 ('self.settings.launchAtStartupStatusMessage', status),
                 ('self.settings.launchAtStartupErrorMessage', 'nil')]:
    only(group, old)
    group = group.replace(old, new)
group, bindings = re.subn(r'Binding\(\s*get: \{ SettingsStore\.shared\.\w+ \},\s*set: \{ SettingsStore\.shared\.\w+ = \$0 \}\s*\)', '.constant(false)', group)
assert bindings == 1 and 'SettingsStore' not in group and 'self.settings' not in group
# The Settings window has a title row over the page.
popup = window[only(window, '    private var settingsPopup: some View {\n'):]
popup = popup[:popup.index('\n    }\n')]
title_height = re.findall(r'\.frame\(height: (\d+)\)', popup)
assert len(title_height) == 1 and '.frame(width: SettingsPopupLayout.sidebarWidth)' in popup and 'FluidHairline(axis: .vertical)' in popup

(out / 'RealContent.swift').write_text(f'''import AppKit
import SwiftUI

enum RealSettingsWindow {{
    static let titleHeight: CGFloat = {title_height[0]}
}}

struct RealContent: View {{
    var body: some View {{
        VStack(spacing: 16) {{
            VStack(alignment: .leading, spacing: FluidSettingsLayout.groupSpacing) {{
                ForEach(0..<8) {{ index in
{group.rstrip()}
                    .background(Marker(name: index == 0 ? "header" : "row\\(index)"))
                }}
            }}
        }}
        .padding(.bottom, 28)
        .fluidPageContent(width: .form)
    }}

{helper}}}
''')
theme = Path('Sources/Fluid/Theme/ThemeEnvironment.swift').read_text()
a = theme.index('struct AdaptiveAppTheme<Content: View>: View {')
b = theme.index('// MARK: - Color Hex Initializer')
(out / 'ThemeEnvironment.swift').write_text(theme[:a] + theme[b:])
(out / 'Scroll.swift').write_text(Path(sys.argv[2]).read_text())
(out / 'Doubles.swift').write_text(Path('Tests/UIContrastTests.swift').read_text().split('@main')[0]
    + '\nenum SettingsSearchTarget: Hashable { case launchAtStartup, showWindowAtLogin, header, lower }\n')
info = {'CFBundleIdentifier': 'ai.pichi.settings-viewport.fixture', 'CFBundleExecutable': 'probe', 'CFBundlePackageType': 'APPL',
        'CFBundleDevelopmentRegion': 'en', 'CFBundleLocalizations': ['en', 'ru'], 'LSUIElement': True}
(out / 'SettingsHeaderFixture.app/Contents/Info.plist').write_bytes(plistlib.dumps(info))
PY
xcrun xcstringstool compile Sources/Fluid/Localization/Localizable.xcstrings \
    --output-directory "$task_bundle_dir/Contents/Resources" --language en --language ru
cp Sources/Fluid/Branding/brand-package.json "$task_bundle_dir/Contents/Resources/brand-package.json"
python3 Tests/Support/write_private_profile_standalone_types.py "$task_test_dir/ProfileTypes.swift"
xcrun swiftc -parse-as-library -module-cache-path "$task_test_dir/ModuleCache" \
    Sources/Fluid/Localization/AppLocalization.swift \
    Sources/Fluid/Branding/AppBrand.swift Sources/Fluid/Branding/BrandPackage.swift \
    Sources/Fluid/Branding/BrandDistribution.swift Sources/Fluid/Branding/BrandAppearanceController.swift \
    Sources/Fluid/Branding/BrandLook.swift Sources/Fluid/Branding/BrandCopyText.swift \
    Sources/Fluid/Theme/FluidTypography.swift \
    Sources/Fluid/Theme/AppTheme.swift Sources/Fluid/Theme/AppThemeLook.swift "$task_test_dir/ThemeEnvironment.swift" \
    Sources/Fluid/Theme/Components/FluidButton.swift Sources/Fluid/Theme/Components/FluidSwitch.swift \
    Sources/Fluid/Theme/Components/FluidDropdown.swift Sources/Fluid/Theme/Components/FluidGlassControls.swift \
    Sources/Fluid/Theme/Components/FluidLookControls.swift Sources/Fluid/Theme/Components/FluidListControls.swift \
    Sources/Fluid/Theme/Components/FluidSettingsControls.swift Sources/Fluid/Theme/Components/FluidPopupLayout.swift \
    Sources/Fluid/UI/AppNavigationState.swift Tests/Support/StandaloneCanvasFixtures.swift \
    Sources/Fluid/Theme/Components/FluidPageLayout.swift \
    "$task_test_dir/ProfileTypes.swift" Sources/Fluid/Account/PrivateProfileStorage.swift Sources/Fluid/Services/FileLogger.swift Sources/Fluid/Services/DebugLogger.swift \
    "$task_test_dir/Doubles.swift" "$task_test_dir/Scroll.swift" \
    "$task_test_dir/RealContent.swift" Tests/SettingsViewportTests.swift \
    -o "$task_bundle_dir/Contents/MacOS/probe"
"$task_bundle_dir/Contents/MacOS/probe" > "$task_test_dir/report.json"
python3 -S - "$task_test_dir" "$task_scroll_source" <<'PY'
from pathlib import Path
import hashlib
import json
import sys
out = Path(sys.argv[1])
report = json.loads((out / 'report.json').read_text())
paths = [Path(sys.argv[2])] + [Path('Sources/Fluid') / name for name in (
    'ContentView.swift', 'UI/SettingsView.swift', 'Theme/Components/FluidSettingsControls.swift',
    'Theme/Components/FluidPageLayout.swift', 'Theme/Components/FluidPopupLayout.swift',
    'Persistence/SettingsStore.swift', 'Branding/BrandAppearanceController.swift', 'Theme/AppTheme.swift')]
report['productionSourceSHA256'] = {str(p): hashlib.sha256(p.read_bytes()).hexdigest() for p in paths}
(out / 'report.json').write_text(json.dumps(report, indent=2) + '\n')
if report['failures']:
    raise SystemExit('Settings viewport regression failed: ' + '; '.join(report['failures']))
print(f"Settings viewport: {len(report['states'])} layout states and {len(report['appearanceStates'])} appearance states passed; "
      'the page, its anchors and its scroll bar survive resizing, new colors and search; no visible windows')
PY
