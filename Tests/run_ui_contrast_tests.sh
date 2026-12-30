#!/bin/sh
set -eu
task_repo_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$task_repo_dir"
task_test_dir="${PICHI_UI_CONTRAST_OUTPUT_DIR:-$task_repo_dir/.build/ui-contrast-tests}"
mkdir -p "$task_test_dir"

# A few shared controls draw every button, chip, settings row and switch, so they are compiled whole. What a page
# still draws itself is taken from its source, and a moved boundary stops the probe instead of testing a copy.
# The application and its services never start.
python3 -S - "$task_test_dir/ProductionLabels.swift" <<'PY'
import hashlib, json, plistlib, re, sys
from pathlib import Path
sys.dont_write_bytecode = True
sys.path.insert(0, str(Path('Tests').resolve()))
from swift_source import declaration

def snippet(file, start, end):
    text = Path(file).read_text()
    assert text.count(start) == 1, f"Expected one production boundary in {file}: {start}"
    first = text.index(start)
    return text[first:text.index(end, first)]

# The system's own button styles pick their label color without the brand package, so a screen must not bring them
# back. These files are the known exceptions: two screens shared with the phone, which keeps the system's buttons there.
system_styles = {}
for path in sorted(Path('Sources/Fluid').rglob('*.swift')):
    found = re.findall(r'\.buttonStyle\(\.(glassProminent|glass|borderedProminent|bordered)\)', path.read_text())
    if found:
        system_styles[str(path)] = len(found)
expected_system_styles = {
    'Sources/Fluid/UI/MeetingOwnerVoiceSettings.swift': 2,
    'Sources/Fluid/UI/RecordingShareSheet.swift': 1,
}
assert system_styles == expected_system_styles, f'Use the shared action style (fluidAction) instead: {system_styles}'

stats_hero = Path('Sources/Fluid/UI/StatsTodayHero.swift').read_text()
toast = snippet('Sources/Fluid/UI/FileTranscriptionView.swift',
                '                Text("Copied!")', '                    .padding()\n')
Path(sys.argv[1]).write_text('import Charts\nimport SwiftUI\n'
    + declaration(stats_hero, 'struct StatsTooltip: View {') + '\n'
    + 'struct CopyToastFixture: View {\n'
      '    @Environment(\\.theme) private var theme\n'
      '    var body: some View {\n' + toast + '\n    }\n}\n')

# Main sidebar rows share one label and style, compiled whole. The rows of Settings and of the search results are
# drawn where they are listed, on a hover surface of their own, so those rows are compiled from their source.
content_path = 'Sources/Fluid/ContentView.swift'
content = Path(content_path).read_text()
main_rows = snippet(content_path, '    private func sidebarNavigationLink(', '    private func configureToolbarActions()')
assert 'MainSidebarLabel(' in main_rows and 'isSelected: isSelected' in main_rows
assert '.buttonStyle(MainSidebarButtonStyle(isSelected: isSelected))' in main_rows
# The title bar and the sidebar are one solid color of the palette.
assert content.count('backgroundColor: NSColor(self.theme.palette.sidebarBackground)') == 1
settings_row = snippet(content_path, '                    Button {\n                        self.selectSettingsSection(section)',
                       '                }\n            }\n            .listStyle(.sidebar)')
search_path = 'Sources/Fluid/UI/AppSearchResultsView.swift'
search_source = Path(search_path).read_text()
search_title = declaration(search_source, '    static func displayTitle(_ hit: AppSearchHit) -> String {')
search_row = declaration(search_source, '    private func row(_ hit: AppSearchHit) -> some View {')
hover = snippet(content_path,
    'extension View {\n    func sidebarOptionHover(', 'private struct AccessibilitySettingsFloatingGuideView:')
hover_fixture = hover[hover.index('private struct SidebarOptionHoverModifier:'):]
for before, after in [
    ('private struct SidebarOptionHoverModifier: ViewModifier {', 'struct ProductionSidebarHoveredFixture: View {'),
    ('    let isSelected: Bool', '    let isSelected = false'),
    ('    let reduceMotion: Bool', '    let reduceMotion = true'),
    ('    @State private var isHovered = false', '    @State private var isHovered = true'),
    ('    func body(content: Content) -> some View {',
     '    var body: some View {\n        let content = Text("Marginal hovered row").frame(width: 160, height: 44)'),
    ('        content\n            .frame(', '        return content\n            .frame('),
]:
    assert hover_fixture.count(before) == 1, before
    hover_fixture = hover_fixture.replace(before, after)
with Path(sys.argv[1]).open('a') as output:
    output.write(hover + hover_fixture)
    output.write('struct ProductionSettingsSidebarRowFixture: View {\n'
        '    @Environment(\\.theme) private var theme\n'
        '    let section: SidebarRowItem\n    let isSelected: Bool\n    let action: () -> Void\n'
        '    private let accessibilityReduceMotion = true\n'
        '    private func selectSettingsSection(_ section: SidebarRowItem) { self.action() }\n'
        '    var body: some View {\n' + settings_row + '\n    }\n}\n')
    output.write('struct ProductionSearchResultRowFixture: View {\n'
        '    enum Kind { case history, settings }\n'
        '    struct AppSearchHit { let id: Int; let target: Int; let title: String; let snippet: String; var kind: Kind = .history }\n'
        + search_title + '\n'
        + '    @Environment(\\.theme) private var theme\n'
        '    let hit: AppSearchHit\n    @Binding var cursor: Int?\n    let action: () -> Void\n'
        '    private let reduceMotion = true\n'
        '    private func open(_ hit: AppSearchHit) { self.action() }\n'
        '    var body: some View { self.row(self.hit) }\n' + search_row + '\n}\n')

# The charts keep their marks, axes and pointer state; only the totals are invented.
activity_path = 'Sources/Fluid/UI/StatsActivityView.swift'
highlights_path = 'Sources/Fluid/UI/StatsHighlightsView.swift'
activity = Path(activity_path).read_text()
highlights = Path(highlights_path).read_text()
def chart(source, owner, start, height):
    body = declaration(source, f'private struct {owner}: View {{')
    assert body.count(start) == 1, f'Expected one chart in {owner}'
    first = body.index(start)
    end = f'.frame(height: {height})'
    return body[first:body.index(end, first) + len(end)]
charts = [
    ('Daily', chart(activity, 'StatsDailyChart', 'Chart(self.period.days)', 124),
     'StatsChartPointer', '        let inspected = self.pointer.inspectedDate\n'),
    ('Growth', chart(activity, 'StatsGrowthCard', 'Chart(self.period.days)', 150),
     'StatsChartPointer', '        let selected = self.pointer.inspectedDay(in: self.period)\n        let look = self.theme.look\n'),
    ('Rhythm', chart(activity, 'StatsRhythmCard', 'Chart(self.period.weekdays)', 150),
     'StatsChartPointer', '        let look = self.theme.look\n        let inspected = self.pointer.inspectedWeekday\n'),
    ('Hours', chart(highlights, 'StatsHoursCard', 'Chart(Array(self.snapshot.hourlySessions.enumerated())', 140),
     'StatsHighlightPointer', ''),
]
with Path(sys.argv[1]).open('a') as output:
    output.write(declaration(activity, '@Observable\nfinal class StatsChartPointer {') + '\n')
    output.write(declaration(highlights, '@Observable\nfinal class StatsHighlightPointer {') + '\n')
    for name, code, pointer, setup in charts:
        output.write('struct Production' + name + 'ChartFixture: View {\n'
            '    @Environment(\\.theme) private var theme\n    @Environment(\\.locale) private var interfaceLocale\n'
            '    let period: StatsActivityPeriod\n    @State private var pointer = ' + pointer + '()\n'
            '    private struct Snapshot { let hourlySessions = (0..<24).map { $0 % 3 == 0 ? 0 : $0 + 3 } }\n'
            '    private let snapshot = Snapshot()\n'
            '    var body: some View {\n' + setup + '        ' + code + '\n    }\n}\n')

# Speaker metadata is inert; compile the complete production palette and exact
# producer. This path performs color checks only, with no NSApplication or window.
speaker_source = Path('Sources/Fluid/UI/MeetingSpeakerPalette.swift').read_text()
speaker_canvas = Path('Sources/Fluid/UI/MeetingSessionCanvases.swift').read_text()
# The producer is this one declaration; neighbouring session state (audio availability) is not compiled.
speaker_marker = '    private var speakerTints: [SessionSpeakerID: Color] {'
assert speaker_canvas.count(speaker_marker) == 1, f'Expected one production label: {speaker_marker}'
speaker_producer = declaration(speaker_canvas, speaker_marker)
# Inventory every production call, not only the completed transcript producer.
# A newly added consumer must be included in this compile projection explicitly.
speaker_calls = {}
for caller in Path('Sources').rglob('*.swift'):
    calls = re.findall(r'\bMeetingSpeakerPalette\s*\.\s*(tints?|tintIndices|labelColor)\s*\(', caller.read_text())
    if calls:
        speaker_calls[str(caller)] = calls
expected_speaker_calls = {
    'Sources/Fluid/UI/MeetingSessionCanvases.swift': ['tintIndices', 'labelColor'],
    'Sources/Fluid/UI/MeetingLiveCaptionBubbles.swift': ['tint'],
}
live_source = Path('Sources/Fluid/UI/MeetingLiveCaptionBubbles.swift').read_text()
live_views_source = Path('Sources/Fluid/UI/MeetingLiveTranscriptViews.swift').read_text()
# A bounded standalone branch can contain only the shared/desktop increment.
# The integrated mobile/live increment has these exact additional consumers.
if 'MeetingSpeakerPalette.labelColor(' in live_source:
    expected_speaker_calls['Sources/Fluid/UI/MeetingLiveCaptionBubbles.swift'] = ['tint', 'labelColor']
    expected_speaker_calls['Sources/Fluid/UI/MeetingLiveTranscriptViews.swift'] = ['labelColor']
    for participant, owner in (('self.paragraph.participant?.participantIndex', live_views_source),
                               ('self.row.participant?.participantIndex', live_source)):
        # The call may wrap its arguments across lines; the participant index argument is what matters.
        assert re.search(r'MeetingSpeakerPalette\.labelColor\(\s*forSpeakerIndex: ' + re.escape(participant) + ',', owner), participant
mobile_source = Path('Sources/Mobile/MobileMeetingRoot.swift').read_text()
if 'MeetingSpeakerPalette.labelColor(' in mobile_source:
    expected_speaker_calls['Sources/Mobile/MobileMeetingRoot.swift'] = ['tintIndices', 'labelColor', 'labelColor']
    assert 'MeetingSpeakerPalette.tintIndices(for: session.speakers)' in mobile_source
    for participant in ('colorIndex', 'presentation.participantIndex'):
        assert re.search(r'MeetingSpeakerPalette\.labelColor\(\s*forSpeakerIndex: ' + re.escape(participant) + ',', mobile_source), participant
assert speaker_calls == expected_speaker_calls, f'Uncovered production speaker palette caller: {speaker_calls}'
for marker in ('    private var fill: Color {', '    private var isMicrophone: Bool {'):
    assert live_source.count(marker) == 1, f'Expected one production label: {marker}'
live_fill = declaration(live_source, '    private var fill: Color {')
live_microphone = declaration(live_source, '    private var isMicrophone: Bool {')
assert '.foregroundStyle(self.tint)' in speaker_canvas
assert 'self.speakerTint ?? self.theme.palette.secondaryText' in speaker_canvas
chip_tint = declaration(speaker_canvas, '    private func chipTint(for speaker: MeetingSessionSpeaker) -> Color? {')
name_color = declaration(speaker_canvas, '    private var nameColor: Color {')
assert 'isLocalUser' not in chip_tint + name_color, 'Owner confirmation must retain the reserved admission tint'
assignment = Path('Sources/Fluid/UI/MeetingAssignSpeakersSheet.swift').read_text()
assert 'let tint = self.tints[speaker.id] ?? self.theme.look.secondaryText' in assignment
assert 'MeetingSpeakerPalette.tintIndices(for: self.session.speakers)' in speaker_producer
assert 'activeSpeakers' not in speaker_producer
assert '.foregroundStyle(tint)' in assignment
# Owner status copy may vary; participant colors still cannot branch on owner identity.
# The status call may wrap after its opening parenthesis.
owner_status_label = re.compile(r'Text\(AppLocalization\.text\(\s*speaker\.isLocalUser \? "Your microphone voice is kept separate" :')
assert assignment.count('speaker.isLocalUser ?') == len(owner_status_label.findall(assignment))
with Path(sys.argv[1]).open('a') as output:
    # Reuse the complete participant sheet's inert Identifiable metadata.
    output.write(speaker_source)
    output.write('@MainActor struct ProductionSpeakerPaletteProducer {\n'
        ' struct Session { let speakers: [MeetingSessionSpeaker] }\n'
        ' let session: Session; let theme: AppTheme; let colorScheme: ColorScheme\n'
        + speaker_producer + '\n func currentTints() -> [SessionSpeakerID: Color] { self.speakerTints }\n}\n')
    output.write('struct ProductionLiveSpeakerPaletteProducer {\n'
        ' enum Speaker { case you, remote }; struct Row { let speaker: Speaker; let isPartial: Bool }\n'
        ' let row: Row; let theme: AppTheme; let colorScheme: ColorScheme\n'
        + live_microphone + '\n' + live_fill + '\n func currentFill() -> Color { self.fill }\n}\n')
Path(sys.argv[1]).with_name('SpeakerPaletteProductionSource.json').write_text(json.dumps({
    'paletteSHA256': hashlib.sha256(speaker_source.encode()).hexdigest(),
    'producerSHA256': hashlib.sha256(speaker_producer.encode()).hexdigest(),
    'liveSourceSHA256': hashlib.sha256(live_source.encode()).hexdigest(),
    'liveFillSHA256': hashlib.sha256(live_fill.encode()).hexdigest(),
    'liveMicrophoneSHA256': hashlib.sha256(live_microphone.encode()).hexdigest(),
    'productionCallerInventory': speaker_calls,
    'adapters': ['inert speaker metadata and complete persisted admission list', 'inert live row speaker and partial metadata'],
    'nativeMeetingPixelReplay': 'SKIP',
}, indent=2) + '\n')

# Each presentation owns its own native appearance. Keep the complete roots;
# outside hosts deliberately pass only custom theme, never an appTheme mask.
input_paths = ['Sources/Fluid/UI/StatsView.swift', 'Sources/Fluid/UI/MeetingSessionCanvases.swift',
               'Sources/Fluid/UI/CustomDictionaryView.swift',
               'Sources/Fluid/UI/MeetingWorkspaceComponents.swift']
input_sources = {path: Path(path).read_text() for path in input_paths}
def input_part(path, start, end=None):
    source = input_sources[path]
    assert source.count(start) == 1, f'Presentation boundary changed: {start}'
    first = source.index(start)
    return source[first:source.index(end, first)] if end else source[first:]
wpm_root = input_part(input_paths[0], '    private var wpmEditorPopover: some View {', '    // MARK: - Total Words Card')
wpm_root = wpm_root.replace('private var wpmEditorPopover: some View', 'var body: some View', 1)
transcript_root = input_part(input_paths[1], 'struct MeetingTranscriptTextEditor: View {')
dictionary_root = input_part(input_paths[2], 'struct EditDictionaryEntrySheet: View {')
dictionary_chrome = input_part(input_paths[2], 'private struct DictionaryInputChrome: ViewModifier {',
                              'private struct DictionaryFocusDismissMonitor: NSViewRepresentable {')
dictionary_preview = input_part(input_paths[2], 'private struct DictionaryReplacementPreview: View {', '// MARK: - Edit Entry Sheet')
dictionary_parser = input_part(input_paths[2], 'enum CustomDictionaryManualEntry {', 'nonisolated enum DictionaryPronunciationRevisionPolicy {')
# The edit sheet checks duplicate triggers through the dictionary's immutable index.
# Match with or without a Sendable conformance, which the index declaration has carried at times.
dictionary_triggers = input_part(input_paths[2], 'nonisolated struct DictionaryTriggerIndex', 'enum CustomDictionaryManualEntry {')
meeting_actions = input_part(input_paths[3], '/// Pointer-only feedback;', 'enum MeetingDocumentSection:')
# What a view inside the shared pop-up calls: closing it and holding it open. The window itself stays out.
popup_text = Path('Sources/Fluid/Theme/Components/FluidPopupFrame.swift').read_text()
popup_calls = popup_text[popup_text.index('private struct FluidPopupDismissBlockedKey: PreferenceKey {'):popup_text.index('/// Counts the pop-ups that are open,')]
# The retranscription language sheet in the transcript root uses these two production types.
# VoiceEngineLanguage is exact; MeetingRetranscriptionLanguage is exact except `choices`, whose
# real body drags in the provider factory and model catalogue. It is inert here (no choices).
language_text = Path('Sources/Fluid/Persistence/VoiceEngineLanguageCatalog.swift').read_text()
language_struct = language_text[language_text.index('struct VoiceEngineLanguage: Identifiable'):language_text.index('struct VoiceEngineLanguageRoute')]
retranscription_text = Path('Sources/Fluid/Services/Meeting/MeetingProcessingConfiguration.swift').read_text()
retranscription = retranscription_text[retranscription_text.index('enum MeetingRetranscriptionLanguage {'):retranscription_text.index('/// Inert value snapshot of live-caption ASR configuration')]
# failedAttemptLanguage needs MeetingSession and is not used by the language sheet.
retranscription = retranscription[:retranscription.index('    /// The language an empty meeting should try again.')].rstrip() + '\n}\n'
choices_start = retranscription.index('    static var choices: [VoiceEngineLanguage] {')
choices_end = retranscription.index('    static func displayName(for languageCode')
retranscription = retranscription[:choices_start] + '    static var choices: [VoiceEngineLanguage] { [] }\n\n' + retranscription[choices_end:]
metadata = Path('Sources/Fluid/Persistence/SettingsStore.swift').read_text()
first = metadata.index('    nonisolated struct CustomDictionaryEntry:')
metadata = metadata[first:metadata.index('\n    }\n', first) + len('\n    }\n')]
Path(sys.argv[1]).with_name('ProductionNativeInputPresentations.swift').write_text('import AppKit\nimport SwiftUI\n'
    + 'extension SettingsStore {\n' + metadata + '\n}\n'
    + language_struct + '\n' + retranscription + '\n' + popup_calls
    + 'struct ProductionWPMEditor: View {\n @Environment(\\.theme) private var theme\n'
      ' @State private var editingWPM = "55"\n @State private var showWPMEditor = true\n'
      ' private let settings = SettingsStore.shared\n' + wpm_root + '\n}\n'
    + transcript_root + dictionary_root + dictionary_chrome + dictionary_preview + dictionary_triggers + dictionary_parser + meeting_actions
    + '\n// Service delivery and physical-input monitoring are excluded; no appearance logic is adapted.\n'
      'extension View { func dictionaryDictationInput(focused: Bool) -> some View { self } }\n'
      'struct DictationTextTarget: View { var body: some View { EmptyView() } }\n'
      'private struct DictionaryFocusDismissMonitor: View { var body: some View { EmptyView() } }\n'
      'private struct DictionaryWordPlayground: View {\n'
      ' let word: String; let onPracticeMore: (() -> Void)?; @Binding var busy: Bool\n'
      ' var body: some View { preconditionFailure("Practice inference is excluded from appearance probes"); return EmptyView() }\n}\n')
Path(sys.argv[1]).with_name('NativeInputPresentationProductionSource.json').write_text(json.dumps({
    'sourceSHA256': {path: hashlib.sha256(source.encode()).hexdigest() for path, source in input_sources.items()},
    'adapters': ['WPM property renamed body, inert settings/state initialized to synthetic 55',
                 'Exact dictionary metadata/parser; inert dictation delivery and physical input monitor; closed practice inference branch fails if entered',
                 'Complete transcript and dictionary roots, input chrome and replacement preview',
                 'Complete shared meeting hover and glass action implementations',
                 'Exact retranscription language types, except an empty choices list that keeps the provider factory and model catalogue out'],
    'outsideTheme': 'environment(theme) only', 'nativeReachability': 'SKIP: parent-owned frozen app required',
}, indent=2) + '\n')

# Extract the complete production participant editor, not a parallel test field.
participant_path = 'Sources/Fluid/UI/MeetingAssignSpeakersSheet.swift'
participant_source = Path(participant_path).read_text()
participant_match = re.search(r'(?m)^(?P<indent>[ \t]*)FluidTextField\(\n(?P=indent)    userData: self\.edits\.label\(of: speaker\),', participant_source)
assert participant_match is not None, 'Expected the exact production participant-name field'
participant_first = participant_match.start()
participant_indent = participant_match.group('indent')
uses_edits = 'self.edits.' in participant_source
participant_disabled = '.disabled(self.isSaving || self.edits.merges[speaker.id] != nil)' if uses_edits else '.disabled(self.isSaving)'
participant_last_marker = participant_indent + participant_disabled
assert participant_source.count(participant_last_marker) == 1
participant_last = participant_source.index(participant_last_marker, participant_first) + len(participant_last_marker)
participant_field = participant_source[participant_first:participant_last]
# The real meeting models, with the shipping edit value, are compiled next to the complete sheet.
# Sample playback stays out: its controller reaches the meeting store, the profile ciphers and the
# audio session. The fixture passes no player, so the exact production progress class and a
# shape-only controller are enough; the controller fails if anything tries to play.
playback_path = 'Sources/Fluid/Services/Meeting/MeetingSegmentPlayback.swift'
playback_source = Path(playback_path).read_text()
playback_progress_marker = '@MainActor\nfinal class MeetingPlaybackProgress: ObservableObject {'
assert playback_source.count(playback_progress_marker) == 1, 'Expected one production playback progress class'
playback_progress = declaration(playback_source, playback_progress_marker)
for member in ('    @Published private(set) var activeSegmentID: MeetingTranscriptSegmentID?',
               '    @Published private(set) var isLoading = false',
               '    @Published private(set) var errorMessage: String?',
               '    let progress = MeetingPlaybackProgress()',
               '    func stop() {',
               '    func toggle(session: MeetingSession, segmentIDs: [MeetingTranscriptSegmentID]) {',
               '    func toggle(sessionID: MeetingSessionID, segmentID: MeetingTranscriptSegmentID) {'):
    assert member in playback_source, f'Playback controller surface changed: {member.strip()}'
if 'MeetingSegmentPlayback' in participant_source:
    # The production default offers no player, which is the state the fixture renders.
    assert 'audioPlayback: (player: MeetingSegmentPlayback, sessionID: MeetingSessionID)? = nil' in participant_source
playback_controller = (
    '@MainActor final class MeetingSegmentPlayback: ObservableObject {\n'
    ' @Published private(set) var activeSegmentID: MeetingTranscriptSegmentID?\n'
    ' @Published private(set) var isLoading = false\n'
    ' @Published private(set) var errorMessage: String?\n'
    ' let progress = MeetingPlaybackProgress()\n'
    ' func stop() { preconditionFailure("Sample playback is excluded from appearance probes") }\n'
    ' func toggle(session _: MeetingSession, segmentIDs _: [MeetingTranscriptSegmentID]) { self.stop() }\n'
    ' func toggle(sessionID _: MeetingSessionID, segmentID _: MeetingTranscriptSegmentID) { self.stop() }\n}\n')
Path(sys.argv[1]).with_name('ProductionParticipantSheet.swift').write_text(
    participant_source + '\n' + playback_progress + '\nstruct MeetingSoundWave {}\n' + playback_controller)
with Path(sys.argv[1]).open('a') as output:
    metadata = (' struct Speaker { let id: String; let displayName: String }\n'
                ' @FocusState private var focusedField: String?\n'
                ' let speaker = Speaker(id: "synthetic", displayName: "Участник Ёё")\n')
    if uses_edits:
        metadata = (' @FocusState private var focusedField: SessionSpeakerID?\n'
            ' private let speaker = MeetingSessionSpeaker(id: UUID(uuidString: "22222222-2222-2222-2222-222222222222")!, displayName: "Участник Ёё", isLocalUser: false)\n'
            ' private var edits: MeetingSpeakerEdits {\n'
            '  get { .init(names: [self.speaker.id: self.drafts["synthetic"] ?? ""]) }\n'
            '  nonmutating set { self.drafts["synthetic"] = newValue.names[self.speaker.id] }\n }\n')
    output.write('struct ProductionParticipantInputFixture: View {\n'
        ' @Environment(\\.theme) private var theme\n'
        ' @Binding var drafts: [String: String]\n'
        ' let isSaving: Bool\n' + metadata
        + ' var body: some View {\n' + participant_field + '\n }\n}\n')
Path(sys.argv[1]).with_name('ParticipantInputProductionSource.json').write_text(json.dumps({
    'source': participant_path, 'sourceSHA256': hashlib.sha256(participant_source.encode()).hexdigest(),
    'fieldSHA256': hashlib.sha256(participant_field.encode()).hexdigest(),
    'playbackSource': playback_path, 'playbackProgressSHA256': hashlib.sha256(playback_progress.encode()).hexdigest(),
    'adapters': ['invented participant ID/name', 'externally observed draft/saving state',
                 'shape-only sample playback controller: no player is passed and playing fails'],
    'visibleWindowOrPhysicalKeyboard': 'SKIP',
}, indent=2) + '\n')

Path(sys.argv[1]).with_name('ContrastProductionSource.json').write_text(json.dumps({
    'sourceSHA256': {path: hashlib.sha256(Path(path).read_bytes()).hexdigest() for path in
                     [content_path, search_path, activity_path, highlights_path, 'Sources/Fluid/UI/StatsTodayHero.swift',
                      'Sources/Fluid/UI/FileTranscriptionView.swift']},
    'adapters': ['synthetic rows and chart totals', 'inert row actions and chart pointer'],
    'visibleWindowOrApp': 'SKIP',
}, indent=2) + '\n')

# Title bar symbols and the statistics button, exactly as the toolbar declares them.
toolbar = declaration(content, 'private struct MainWindowToolbar: ToolbarContent {')
theme_button = declaration(content, 'private struct ThemePreferenceToolbarButton: View {')
update = declaration(content, 'private struct UpdateAvailableToolbarButton: View {')
today = declaration(content, 'private struct TodayStatsToolbarButton: View {')
def symbol(source, name):
    match = re.search(r'Image\(systemName: ' + re.escape(name) + r'\)\s*\.fluidToolbarIcon\([^\n]*\)', source)
    assert match, f'Expected the toolbar symbol {name}'
    return match.group()
labels = {
    'Sidebar': symbol(toolbar, '"sidebar.left"'),
    'Issue': symbol(toolbar, '"ladybug.fill"'),
    'Theme': symbol(theme_button, 'self.settings.themePreference.systemImageName'),
    'Update': symbol(update, '"arrow.down.circle.fill"'),
}
assert '.accessibilityLabel("Update available: \\(version)")' in update
assert '.accessibilityLabel("Today stats")' in today
first = today.index('        return Button(action: self.action)')
today_button = today[first:today.index('        .help(', first)].replace('        return Button', '        Button', 1)
with Path(sys.argv[1]).open('a') as output:
    for name, label in labels.items():
        output.write('struct ProductionToolbar' + name + 'Fixture: View {\n'
            '    @Environment(\\.theme) private var theme\n'
            '    private struct Preference { let systemImageName = "moon" }\n'
            '    private struct Settings { let themePreference = Preference() }\n'
            '    private let settings = Settings()\n'
            '    var body: some View {\n        ' + label + '\n    }\n}\n')
    output.write('struct ProductionToolbarTodayFixture: View {\n'
        '    let hasActivity: Bool\n    let action: () -> Void\n'
        '    private struct Summary { let words = 123 }\n'
        '    private let summary = Summary()\n    private let timeSaved = "2 min"\n'
        '    var body: some View {\n' + today_button + '\n    }\n}\n')

# Charts, toolbar and forms are drawn in both languages, so those runs start from a bundle with the real catalog.
bundle = Path(sys.argv[1]).parent / 'LocalizedFixture.app/Contents'
(bundle / 'MacOS').mkdir(parents=True, exist_ok=True)
(bundle / 'Resources').mkdir(exist_ok=True)
(bundle / 'Info.plist').write_bytes(plistlib.dumps({
    'CFBundleIdentifier': 'ai.pichi.ui-contrast.fixture', 'CFBundleExecutable': 'tests',
    'CFBundlePackageType': 'APPL', 'CFBundleDevelopmentRegion': 'en',
    'CFBundleLocalizations': ['en', 'ru'], 'LSUIElement': True,
}))
PY

python3 Tests/Support/write_private_profile_standalone_types.py "$task_test_dir/ProfileTypes.swift"
# The participant sheet compiles against the real meeting models. PICHI_MEETING_MODELS_STANDALONE
# leaves out the call link reader, which needs the app's meeting detection code.
xcrun swiftc -parse-as-library -module-cache-path "$task_test_dir/ModuleCache" \
    -D PICHI_MEETING_MODELS_STANDALONE \
    Sources/Fluid/Services/UnknownLetters.swift \
    Sources/Fluid/Services/Meeting/MeetingModels.swift \
    Sources/Fluid/Services/Meeting/MeetingTitleGeneration.swift \
    Sources/Fluid/Services/Meeting/Calendar/MeetingCalendarModels.swift \
    Sources/Fluid/Services/Meeting/Calendar/MeetingCallLink.swift \
    Sources/Fluid/Services/Meeting/Calendar/MeetingCalendarSpeakerNamer.swift \
    Sources/Fluid/Services/Meeting/MeetingPersistedMetadata.swift Sources/Fluid/Services/Meeting/MeetingAudioAsset.swift \
    Sources/Fluid/Services/Meeting/Backend/MeetingCanonicalEvidenceTypes.swift \
    Sources/Fluid/Services/Meeting/Backend/MeetingSpeakerAttribution.swift \
    Sources/Fluid/Localization/AppLocalization.swift \
    Sources/Fluid/Branding/AppBrand.swift \
    Sources/Fluid/Branding/BrandPackage.swift \
    Sources/Fluid/Branding/BrandDistribution.swift \
    Sources/Fluid/Branding/BrandAppearanceController.swift \
    Sources/Fluid/Branding/BrandLook.swift Sources/Fluid/Branding/BrandCopyText.swift \
    Sources/Fluid/Theme/FluidTypography.swift \
    Sources/Fluid/Theme/AppTheme.swift Sources/Fluid/Theme/AppThemeLook.swift \
    Sources/Fluid/Theme/ThemeEnvironment.swift \
    Sources/Fluid/Theme/Components/FluidButton.swift Sources/Fluid/Theme/Components/FluidSwitch.swift \
    Sources/Fluid/Theme/Components/FluidEditControls.swift \
    Sources/Fluid/Theme/Components/FluidLookControls.swift \
    Sources/Fluid/Theme/Components/FluidListControls.swift \
    Sources/Fluid/Theme/Components/FluidSettingsControls.swift \
    Sources/Fluid/Theme/Components/FluidPageLayout.swift Sources/Fluid/UI/AppNavigationState.swift Tests/Support/StandaloneCanvasFixtures.swift \
    Sources/Fluid/Theme/Components/FluidManagementSheet.swift \
    Sources/Fluid/UI/AISettings/ProviderConnectionFields.swift \
    Sources/Fluid/Theme/Components/AppSegmentedPicker.swift \
    Sources/Fluid/Theme/Components/FluidDropdown.swift \
    Sources/Fluid/Theme/Components/FluidGlassControls.swift \
    Sources/Fluid/Theme/Components/ThemedCard.swift \
    Sources/Fluid/Theme/Components/FluidScrollView.swift \
    "$task_test_dir/ProductionLabels.swift" \
    Tests/UIContrastTests.swift Tests/AppSegmentedPickerTests.swift Tests/NativePaletteAppearanceTests.swift \
    Tests/NativeSidebarContrastTests.swift Sources/Fluid/UI/MainSidebarRow.swift Sources/Fluid/UI/MainSidebarRow+Pichi.swift \
    Tests/Support/FixedScaleSnapshot.swift \
    Sources/Fluid/UI/StatsActivityPeriod.swift Sources/Fluid/UI/StatsChartInteraction.swift Sources/Fluid/UI/StatsChartAxes.swift \
    Tests/MeetingSpeakerPaletteContrastTests.swift Tests/NativeInkTransitionTests.swift Tests/ToolbarInkTests.swift \
    Tests/ParticipantInputContrastTests.swift Tests/NativeInputPresentationContrastTests.swift \
    "$task_test_dir/ProductionParticipantSheet.swift" \
    "$task_test_dir/ProductionNativeInputPresentations.swift" \
    Sources/Fluid/Theme/Components/WindowSizingComponents.swift "$task_test_dir/ProfileTypes.swift" Sources/Fluid/Account/PrivateProfileStorage.swift Sources/Fluid/Services/FileLogger.swift Sources/Fluid/Services/DebugLogger.swift -o "$task_test_dir/tests"

task_localized_tests="$task_test_dir/LocalizedFixture.app/Contents/MacOS/tests"
prepare_localized_tests() {
    xcrun xcstringstool compile Sources/Fluid/Localization/Localizable.xcstrings \
        --output-directory "$task_test_dir/LocalizedFixture.app/Contents/Resources" --language en --language ru
    cp "$task_test_dir/tests" "$task_localized_tests"
    cp Sources/Fluid/Branding/brand-package.json "$task_test_dir/LocalizedFixture.app/Contents/Resources/brand-package.json"
}
case " $* " in
    *" --native-ink-only "*|*" --toolbar-ink-only "*|*" --participant-input-only "*|*" --native-input-presentations-only "*)
        prepare_localized_tests
        "$task_localized_tests" "$task_test_dir" "$@"
        ;;
    "  ")
        prepare_localized_tests
        "$task_test_dir/tests" "$task_test_dir" --speaker-palette-only
        "$task_test_dir/tests" "$task_test_dir"
        "$task_localized_tests" "$task_test_dir" --native-ink-only
        "$task_localized_tests" "$task_test_dir" --toolbar-ink-only
        ;;
    *) "$task_test_dir/tests" "$task_test_dir" "$@" ;;
esac
