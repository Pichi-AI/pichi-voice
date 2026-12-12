#!/bin/sh
set -eu
task_repo_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$task_repo_dir"
task_test_dir="${PICHI_SETTINGS_VIEWPORT_OUTPUT_DIR:-$task_repo_dir/.build/settings-viewport-tests}"
task_scroll_source="${PICHI_SETTINGS_VIEWPORT_SOURCE:-$task_repo_dir/Sources/Fluid/UI/SettingsSearchPresentation.swift}"
task_bundle_dir="$task_test_dir/SettingsHeaderFixture.app"
mkdir -p "$task_bundle_dir/Contents/MacOS" "$task_bundle_dir/Contents/Resources"

# Exercise the actual settings rows, section, page padding, scroll view and content panel.
# Inert bindings/services avoid persistent settings, audio and visible windows.
python3 -S - "$task_test_dir" "$task_scroll_source" <<'PY'
from pathlib import Path
import plistlib
import sys
out=Path(sys.argv[1])
src=Path('Sources/Fluid/UI/SettingsView.swift').read_text()
assert src.count('                        Label("App Settings",')==1
assert src.count('    private func settingsToggleRow(')==1
assert src.count('    private func settingsSection<Content: View>(')==1
# The fixture mirrors this production nesting: a section, its header and rows, page padding, one scroll view.
assert src.count('                self.settingsSection {\n                    VStack(alignment: .leading, spacing: 14) {\n                        // Section header\n                        Label("App Settings",')==1
assert src.count('            let standardSections = VStack(alignment: .leading, spacing: 32) {')==1
assert src.count('        FluidScrollView {\n')==1 and src.count('            .fluidPageContent()\n')==1
header=src[src.index('                        Label("App Settings",'):src.index('\n                        VStack(spacing: 16)',src.index('                        Label("App Settings",'))]
helper=src[src.index('    private func settingsToggleRow('):src.index('    private func backupUtilityRow()',src.index('    private func settingsToggleRow('))]
section=src[src.index('    private func settingsSection<Content: View>('):src.index('\n    private func ',src.index('    private func settingsSection<Content: View>(')+1)]
rows=src[src.index('                            // Launch at startup'):src.index('                            HStack {',src.index('                            // Launch at startup'))]
status_source=Path('Sources/Fluid/Persistence/SettingsStore.swift').read_text()
status_marker='    private(set) var launchAtStartupStatusMessage =\n'
assert status_source.count(status_marker)==1
status_literal=status_source.split(status_marker,1)[1].splitlines()[0].strip()
assert status_literal.startswith('"') and status_literal.endswith('"')
rows=rows.replace('self.launchAtStartupBinding','.constant(false)').replace('self.settings.launchAtStartupStatusMessage',status_literal).replace('self.settings.launchAtStartupErrorMessage','nil')
rows=rows.replace('Binding(\n                                    get: { SettingsStore.shared.showMainWindowAtLoginLaunch },\n                                    set: { SettingsStore.shared.showMainWindowAtLoginLaunch = $0 }\n                                )','.constant(false)').replace('Binding(\n                                    get: { SettingsStore.shared.hideFromDockAndAppSwitcher },\n                                    set: { SettingsStore.shared.hideFromDockAndAppSwitcher = $0 }\n                                )','.constant(false)')
rows=rows.replace('.settingsSearchTarget(.launchAtStartup)','.settingsSearchTarget(.header)').replace('.settingsSearchTarget(.showWindowAtLogin)','.settingsSearchTarget(.header)').replace('.settingsSearchTarget(.dockVisibility)','.settingsSearchTarget(.header)')
header += '\n                            .background(Marker(name:"header"))\n'
fragment='''import AppKit
import SwiftUI
struct RealContent:View {
 @Environment(\\.theme) var theme
 var settingsTitleText:Color {theme.palette.primaryText}
 var settingsSecondaryText:Color {theme.palette.primaryText}
 var body:some View {
 VStack(alignment:.leading,spacing:32) {
  self.settingsSection {
   VStack(alignment:.leading,spacing:14) {
'''+header+'''VStack(spacing:16) {
 ForEach(0..<5) {i in
 VStack(spacing:16) {
'''+rows+'''
 }.background(Marker(name:"row\\(i)"))
 }
 }
   }
  }
 }.fluidPageContent()
 }
'''+helper+section+'}\n'
(out/'RealContent.swift').write_text(fragment)
theme=Path('Sources/Fluid/Theme/ThemeEnvironment.swift').read_text()
a=theme.index('struct AdaptiveAppTheme<Content: View>: View {');b=theme.index('// MARK: - Color Hex Initializer')
(out/'ThemeEnvironment.swift').write_text(theme[:a]+theme[b:])
scroll=Path(sys.argv[2]).read_text()
(out/'Scroll.swift').write_text(scroll)
pre=Path('Tests/UIContrastTests.swift').read_text().split('@main')[0]+'\nenum SettingsSearchTarget:Hashable {case header,lower}\n'
(out/'Doubles.swift').write_text(pre)
info={'CFBundleIdentifier':'ai.pichi.settings-viewport.fixture','CFBundleExecutable':'probe','CFBundlePackageType':'APPL','CFBundleDevelopmentRegion':'en','CFBundleLocalizations':['en','ru'],'LSUIElement':True}
(out/'SettingsHeaderFixture.app/Contents/Info.plist').write_bytes(plistlib.dumps(info))
PY
xcrun xcstringstool compile Sources/Fluid/Localization/Localizable.xcstrings \
    --output-directory "$task_bundle_dir/Contents/Resources" --language en --language ru
cp Sources/Fluid/Branding/brand-package.json "$task_bundle_dir/Contents/Resources/brand-package.json"
python3 Tests/Support/write_private_profile_standalone_types.py "$task_test_dir/ProfileTypes.swift"
xcrun swiftc -parse-as-library -module-cache-path "$task_test_dir/ModuleCache" \
    Sources/Fluid/Localization/AppLocalization.swift \
    Sources/Fluid/Branding/AppBrand.swift Sources/Fluid/Branding/BrandPackage.swift \
    Sources/Fluid/Branding/BrandDistribution.swift Sources/Fluid/Branding/BrandAppearanceController.swift \
    Sources/Fluid/Theme/FluidTypography.swift \
    Sources/Fluid/Theme/AppTheme.swift "$task_test_dir/ThemeEnvironment.swift" \
    Sources/Fluid/Theme/Components/FluidOutlinedButtonStyle.swift Sources/Fluid/Theme/NativeButtonStyles.swift \
    Sources/Fluid/Theme/Components/FluidDropdown.swift \
    Sources/Fluid/Theme/Components/ThemedCard.swift \
    Sources/Fluid/Theme/Components/FluidScrollView.swift Sources/Fluid/Theme/Components/MainWindowChrome.swift \
    Sources/Fluid/Theme/Components/WindowSizingComponents.swift \
    Sources/Fluid/UI/AppNavigationState.swift Sources/Fluid/UI/MainSidebarRow.swift Sources/Fluid/UI/MainSidebarRow+Pichi.swift \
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
out=Path(sys.argv[1])
report=json.loads((out/'report.json').read_text())
paths=[Path(sys.argv[2]),Path('Sources/Fluid/UI/SettingsView.swift'),
       Path('Sources/Fluid/Theme/Components/FluidScrollView.swift'),
       Path('Sources/Fluid/Theme/Components/MainWindowChrome.swift'),
       Path('Sources/Fluid/Theme/Components/FluidPageLayout.swift'),
       Path('Sources/Fluid/Persistence/SettingsStore.swift'),
       Path('Sources/Fluid/Branding/BrandAppearanceController.swift'),
       Path('Sources/Fluid/Theme/AppTheme.swift')]
report['productionSourceSHA256']={str(p):hashlib.sha256(p.read_bytes()).hexdigest() for p in paths}
(out/'report.json').write_text(json.dumps(report,indent=2)+'\n')
if report['failures']:
    raise SystemExit('Settings viewport regression failed: '+'; '.join(report['failures']))
print('Settings viewport: 5 production hosting layout states and 8 native appearance/track states passed; resize/content/search and hosting/anchor/scroller identity preserved; no visible windows')
PY
