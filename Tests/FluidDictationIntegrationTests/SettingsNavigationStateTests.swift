import AppKit
import AVFoundation
import Combine
@testable import FluidVoice_Debug
import SwiftUI
import XCTest

@MainActor
final class SettingsNavigationStateTests: XCTestCase {
    func testSettingsDocumentHeightFollowsWrappedRowsOnResize() throws {
        let viewport = SettingsPersistentScrollView(
            theme: .dark,
            colorScheme: .dark,
            searchScrollCoordinator: SettingsSearchScrollCoordinator(),
            searchScrollTarget: nil,
            searchScrollRequest: 0
        ) {
            VStack(alignment: .leading) {
                Text("Recording")
                ForEach(0..<12) { _ in
                    Text("Select the audio sources that should be included when you record this meeting.")
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding()
        }
        let host = NSHostingView(rootView: viewport)
        let window = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: 650, height: 240),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }

        func scrollView(in view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView { return scroll }
            return view.subviews.lazy.compactMap { scrollView(in: $0) }.first
        }

        func documentHeight(at width: CGFloat) throws -> CGFloat {
            window.setContentSize(NSSize(width: width, height: 240))
            host.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            host.layoutSubtreeIfNeeded()
            let scroll = try XCTUnwrap(scrollView(in: host))
            let document = try XCTUnwrap(scroll.documentView)
            XCTAssertEqual(document.bounds.width, scroll.contentSize.width, accuracy: 1)
            XCTAssertEqual(scroll.documentVisibleRect.minY, 0, accuracy: 1)
            return document.bounds.height
        }

        let wideHeight = try documentHeight(at: 650)
        XCTAssertGreaterThan(try documentHeight(at: 330), wideHeight)
        XCTAssertEqual(try documentHeight(at: 650), wideHeight, accuracy: 1)
    }

    func testFluidMeetHasASettingsDestinationEvenWhenDisabled() {
        var state = SettingsNavigationState()
        state.present(.fluidMeet, returningTo: .history)
        XCTAssertEqual(state.selectedSection?.title, AppBrand.text("FluidMeet"))
        XCTAssertEqual(SettingsSection.fluidMeet.searchTarget, .fluidMeet)
        XCTAssertEqual(SettingsSearchTarget.fluidMeet.section, .fluidMeet)
        XCTAssertEqual(SettingsSearchIndex.results(for: "disable meetings").first?.section, .fluidMeet)
        XCTAssertEqual(state.dismiss(), .history)
    }

    func testFluidMeetTogglePreservesDetectionPreferencesAndOnlyNotifiesOnChanges() {
        let suite = "pichi-test-fluid-meet-toggle-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        let nativeDetection = settings.meetingAutoDetectEnabled
        let browserDetection = settings.meetingAutoDetectBrowserEnabled
        let recordingDefaults = defaults.object(forKey: "MeetingRecordingDefaults") as? Data
        var changes = 0
        let observation = NotificationCenter.default.publisher(for: .fluidMeetEnabledChanged)
            .sink { _ in changes += 1 }
        defer { observation.cancel() }

        XCTAssertTrue(settings.fluidMeetEnabled, "Existing users keep FluidMeet enabled")
        for _ in 0..<3 {
            settings.fluidMeetEnabled = false
            XCTAssertFalse(settings.fluidMeetEnabled)
            settings.fluidMeetEnabled = false
            settings.fluidMeetEnabled = true
            XCTAssertTrue(settings.fluidMeetEnabled)
        }
        XCTAssertEqual(changes, 6, "Repeated assignments must not restart detection")
        XCTAssertEqual(settings.meetingAutoDetectEnabled, nativeDetection)
        XCTAssertEqual(settings.meetingAutoDetectBrowserEnabled, browserDetection)
        XCTAssertEqual(defaults.object(forKey: "MeetingRecordingDefaults") as? Data, recordingDefaults)
    }

    func testEditScreenContextRequiresOptInAndInvalidatesEarlierCaptures() {
        let suite = "pichi-test-edit-screen-context-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults, initializeDesktop: false)
        settings.dictationScreenContextEnabled = true

        XCTAssertFalse(settings.editModeReadsScreen)
        let initialRevision = settings.editModeScreenContextRevision
        settings.editModeReadsScreen = true
        let firstCaptureRevision = settings.editModeScreenContextRevision
        XCTAssertNotEqual(firstCaptureRevision, initialRevision)
        XCTAssertNotNil(UUID(uuidString: firstCaptureRevision))
        settings.editModeReadsScreen = true
        XCTAssertEqual(settings.editModeScreenContextRevision, firstCaptureRevision)
        settings.editModeReadsScreen = false
        settings.editModeReadsScreen = true
        XCTAssertNotEqual(settings.editModeScreenContextRevision, firstCaptureRevision)
        XCTAssertNotNil(UUID(uuidString: settings.editModeScreenContextRevision))
        XCTAssertTrue(settings.dictationScreenContextEnabled)
    }

    func testEditMigrationPreservesStoredRouteWhenDictationIsBasic() {
        let suite = "pichi-test-edit-route-migration-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults, initializeDesktop: false)
        defaults.set(true, forKey: "DictationPromptOff")
        defaults.set(true, forKey: "RewriteModeLinkedToGlobal")
        defaults.set("openai", forKey: "SelectedProviderID")
        defaults.set("dictation-model", forKey: "SelectedAIModel")
        defaults.set("custom:edit", forKey: "RewriteModeSelectedProviderID")
        defaults.set("edit-model", forKey: "RewriteModeSelectedModel")
        defaults.set(["custom:edit": ["edit-model"]], forKey: "AvailableModelsByProvider")
        defaults.set("command-provider", forKey: "CommandModeSelectedProviderID")

        settings.makeEditModeIndependentIfNeeded()
        XCTAssertFalse(settings.rewriteModeLinkedToGlobal)
        XCTAssertEqual(settings.rewriteModeSelectedProviderID, "custom:edit")
        XCTAssertEqual(settings.rewriteModeSelectedModel, "edit-model")
        XCTAssertEqual(defaults.string(forKey: "SelectedProviderID"), "openai")
        XCTAssertEqual(defaults.string(forKey: "SelectedAIModel"), "dictation-model")
        XCTAssertEqual(defaults.string(forKey: "CommandModeSelectedProviderID"), "command-provider")
        settings.makeEditModeIndependentIfNeeded()
        XCTAssertEqual(settings.rewriteModeSelectedModel, "edit-model")
    }

    func testPresentAndDismissRestoresPreviousAppDestination() {
        var state = SettingsNavigationState()

        state.present(.general, returningTo: .history)

        XCTAssertTrue(state.isPresented)
        XCTAssertEqual(state.selectedSection, .general)
        XCTAssertEqual(state.returnDestination, .history)
        XCTAssertEqual(state.dismiss(), .history)
        XCTAssertFalse(state.isPresented)
    }

    func testSpecificDeepLinkChangesSectionWithoutReplacingReturnDestination() {
        var state = SettingsNavigationState()
        state.present(.general, returningTo: .stats)

        state.present(.audio, returningTo: .customDictionary)

        XCTAssertEqual(state.selectedSection, .audio)
        XCTAssertEqual(state.returnDestination, .stats)
    }

    func testMissingReturnDestinationFallsBackToGettingStarted() {
        var state = SettingsNavigationState()

        state.present(.general, returningTo: nil)

        XCTAssertEqual(state.dismiss(), .welcome)
    }

    func testLeavingForAppDismissesSettings() {
        var state = SettingsNavigationState()
        state.present(.overlay, returningTo: .models)

        state.leaveForApp()

        XCTAssertFalse(state.isPresented)
        XCTAssertNil(state.selectedSection)
    }

    func testDetectsWhenNavigationLeavesDictationSettings() {
        var state = SettingsNavigationState()
        state.present(.dictation, returningTo: .welcome)

        XCTAssertTrue(state.isLeaving(.dictation, for: .audio))
        XCTAssertTrue(state.isLeaving(.dictation, for: nil))
        XCTAssertFalse(state.isLeaving(.dictation, for: .dictation))
    }

    func testCleanupStylesIsNoLongerASidebarPage() {
        let sidebarTitles = SidebarItem.allCases.map(\.title)
        XCTAssertTrue(sidebarTitles.contains("Speech & AI"))
        XCTAssertFalse(sidebarTitles.contains("AI Settings"))
        XCTAssertFalse(sidebarTitles.contains("Modes"))
        XCTAssertFalse(sidebarTitles.contains("Cleanup Styles"))
    }

    func testInactiveSettingsSearchResignsFirstResponder() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 240, height: 80),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let searchField = NSSearchField(frame: NSRect(x: 20, y: 20, width: 200, height: 24))
        window.contentView?.addSubview(searchField)

        XCTAssertTrue(window.makeFirstResponder(searchField))
        XCTAssertNotNil(searchField.currentEditor())

        SidebarSearchField.resignFocusIfNeeded(from: searchField, isActive: false)

        XCTAssertNil(searchField.currentEditor())
    }

    func testNativeSidebarSearchUpdatesLocaleWithoutReplacingFieldEditorOrQuery() async throws {
        for (source, russian) in [("Search", "Поиск"), ("Search Settings", "Поиск по настройкам")] {
            let state = SearchLocaleFixture()
            let host = NSHostingView(rootView: SearchLocaleHost(state: state, source: source))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 60), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.close() }
            let found = try await self.waitForSearch(in: host, placeholder: source, query: state.query)
            let field = try XCTUnwrap(found)
            XCTAssertEqual(field.identifier?.rawValue, "FluidVoice.SidebarSearchField")
            XCTAssertTrue(window.makeFirstResponder(field))
            let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
            editor.setSelectedRange(NSRange(location: 2, length: 3))
            let selection = editor.selectedRange()
            state.locale = Locale(identifier: "ru")
            let updatedField = try await self.waitForSearch(in: host, placeholder: russian, query: state.query)
            let updated = try XCTUnwrap(updatedField)
            XCTAssertTrue(updated === field, "A locale change must update the same native field")
            XCTAssertTrue(updated.currentEditor() === editor)
            XCTAssertEqual(editor.selectedRange(), selection)
            XCTAssertEqual(updated.accessibilityLabel(), russian)
            XCTAssertEqual(updated.stringValue, "Settings Иван")
            XCTAssertEqual(state.query, "Settings Иван", "The query is user data, not a localization key")
            state.locale = Locale(identifier: "en")
            let restoredField = try await self.waitForSearch(in: host, placeholder: source, query: state.query)
            let restored = try XCTUnwrap(restoredField)
            XCTAssertTrue(restored === field)
            XCTAssertEqual(restored.accessibilityLabel(), source)
            XCTAssertEqual(restored.stringValue, "Settings Иван")
        }
    }

    func testNativeTranscriptLocaleChangesOnlyAccessibilityChrome() async throws {
        let state = SearchLocaleFixture()
        let entryID = UUID()
        let text = "Settings. Личная расшифровка остаётся дословной."
        let host = NSHostingView(rootView: TranscriptLocaleHost(state: state, entryID: entryID, text: text))
        host.frame = NSRect(x: 0, y: 0, width: 300, height: 180)
        let found = try await self.waitForTranscript(in: host, label: "Transcript")
        let scroll = try XCTUnwrap(found)
        let editor = try XCTUnwrap(scroll.documentView as? NSTextView)
        editor.setSelectedRange(NSRange(location: 10, length: 6))
        let selection = editor.selectedRange()
        let offset = scroll.contentView.bounds.origin
        state.locale = Locale(identifier: "ru")
        let updatedScroll = try await self.waitForTranscript(in: host, label: "Расшифровка")
        let updated = try XCTUnwrap(updatedScroll)
        XCTAssertTrue(updated === scroll)
        XCTAssertTrue(updated.documentView === editor)
        XCTAssertEqual(editor.string, text)
        XCTAssertEqual(editor.selectedRange(), selection)
        XCTAssertEqual(updated.contentView.bounds.origin, offset)
    }

    func testBrandTypographyRecomputesExistingSemanticRoles() {
        let original = AppTheme.Typography.standard(style: nil)
        let style = BrandStyle(bodyFontDesign: .rounded, titleFontDesign: .serif)
        let changed = AppTheme.Typography.standard(style: style)
        // SwiftUI distinguishes an omitted design from an explicit native default.
        XCTAssertEqual(original.body, .system(size: 14, weight: .regular, design: .default))
        XCTAssertEqual(changed.body, .system(size: 14, weight: .regular, design: .rounded))
        XCTAssertEqual(changed.title, .system(size: 22, weight: .bold, design: .serif))
        XCTAssertEqual(changed.sectionTitle, .system(size: 15, weight: .semibold, design: .serif))
        XCTAssertEqual(changed.codeCaption, original.codeCaption)
        XCTAssertEqual(changed.metricTiny, original.metricTiny)
        XCTAssertNil(original.inheritedFont)
        XCTAssertEqual(changed.inheritedFont, Font.system(.body, design: .rounded))
    }

    func testThemePickerAppliesAndPersistsAppearance() throws {
        let settings = SettingsStore.shared
        let themeKey = SettingsStore.Keys.themePreference
        let previousValue = settings.defaults.object(forKey: themeKey)
        let previousAppearance = NSApp.appearance
        defer {
            settings.defaults.set(previousValue, forKey: themeKey)
            NSApp.appearance = previousAppearance
        }
        settings.themePreference = .system

        let locale = Locale(identifier: "en")
        let host = NSHostingView(rootView: BrandSettingsSection().environment(\.locale, locale))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()

        let control = try XCTUnwrap(self.descendants(of: NSSegmentedControl.self, in: host).first)
        XCTAssertEqual(control.accessibilityLabel(), AppLocalization.text("Theme", locale: locale))
        let cell = try XCTUnwrap(control.cell as? NSSegmentedCell)
        let segments = try XCTUnwrap(cell.accessibilityChildren()).compactMap { $0 as? NSAccessibilityProtocol }

        func checkSelection(_ expected: SettingsStore.ThemePreference, appearance: NSAppearance.Name?,
                            line: UInt = #line) {
            XCTAssertEqual(settings.themePreference, expected, line: line)
            XCTAssertEqual(settings.defaults.string(forKey: themeKey), expected.rawValue, line: line)
            XCTAssertEqual(NSApp.appearance?.name, appearance, line: line)
            let selectedLabel = (0..<control.segmentCount).contains(control.selectedSegment)
                ? control.label(forSegment: control.selectedSegment) : nil
            XCTAssertEqual(selectedLabel, AppLocalization.text(expected.displayName, locale: locale), line: line)
        }

        let choices: [(SettingsStore.ThemePreference, NSAppearance.Name?)] = [
            (.light, .aqua), (.dark, .darkAqua), (.system, nil),
        ]
        for (preference, appearance) in choices {
            let label = AppLocalization.text(preference.displayName, locale: locale)
            let segment = try XCTUnwrap(segments.first { $0.accessibilityLabel() == label })
            _ = segment.accessibilityPerformPress()
            checkSelection(preference, appearance: appearance)
        }
    }

    func testBrandPackageExplanationWrapsUnderConstrainedSettingsLayout() {
        let originalLanguage = getenv("PICHI_INTERFACE_LANGUAGE").map { String(cString: $0) }
        defer {
            if let originalLanguage { setenv("PICHI_INTERFACE_LANGUAGE", originalLanguage, 1) }
            else { unsetenv("PICHI_INTERFACE_LANGUAGE") }
        }
        for language in [PichiInterfaceLanguage.english, .russian] {
            setenv("PICHI_INTERFACE_LANGUAGE", language.rawValue, 1)
            XCTAssertEqual(AppLocalization.language, language)
            for scheme in [ColorScheme.light, .dark] {
                let theme = AppTheme.adaptive(accent: .purple, colorScheme: scheme)
                func measuredSize(width: CGFloat) -> NSSize {
                    let host = NSHostingController(rootView: BrandSettingsSection()
                        .lineLimit(1)
                        .appTheme(theme)
                        .environment(\.colorScheme, scheme)
                        .environment(\.locale, language.locale))
                    // The settings scroll container can propose a compressed height.
                    return host.sizeThatFits(in: NSSize(width: width, height: 1))
                }
                let singleLine = measuredSize(width: 2400)
                for width: CGFloat in [420, 520, 900] {
                    let wrapped = measuredSize(width: width)
                    XCTAssertTrue(wrapped.height.isFinite)
                    XCTAssertGreaterThan(wrapped.height, singleLine.height + 8,
                                         "The complete brand explanation must add lines at \(width) points in \(language.rawValue)/\(scheme)")
                }
            }
        }
    }

    func testNativeSearchBrandTypographyKeepsEditorQueryAndSelection() async throws {
        let state = SearchLocaleFixture()
        let host = NSHostingView(rootView: SearchLocaleHost(state: state, source: "Search"))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 60), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        let found = try await self.waitForSearch(in: host, placeholder: "Search", query: state.query)
        let field = try XCTUnwrap(found)
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.setSelectedRange(NSRange(location: 2, length: 3))
        let selection = editor.selectedRange()
        for style in [BrandStyle(bodyFontDesign: .rounded), BrandStyle(bodyFontDesign: .serif), BrandStyle()] {
            state.style = style
            let expected = NSFont.fluidSystemFont(ofSize: 14, style: style)
            for _ in 0..<100 {
                host.layoutSubtreeIfNeeded()
                if field.font == expected { break }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            let updated = try XCTUnwrap(self.descendants(of: NSSearchField.self, in: host).first)
            XCTAssertTrue(updated === field, "Importing typography must preserve the native subtree")
            XCTAssertEqual(updated.font, expected)
            XCTAssertTrue(updated.currentEditor() === editor)
            XCTAssertEqual(editor.font, expected)
            XCTAssertEqual(editor.selectedRange(), selection)
            XCTAssertEqual(updated.stringValue, "Settings Иван")
            XCTAssertEqual(state.query, "Settings Иван")
        }
    }

    func testNativeSearchBrandInkPreservesEditorAndSelection() async throws {
        let state = SearchLocaleFixture()
        let host = NSHostingView(rootView: SearchLocaleHost(state: state, source: "Search"))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 60), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        let found = try await self.waitForSearch(in: host, placeholder: "Search", query: state.query)
        let field = try XCTUnwrap(found)
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.setSelectedRange(NSRange(location: 2, length: 3))
        for (package, scheme) in try self.brandInkFixtures() {
            state.package = package
            state.scheme = scheme
            let palette = AppTheme.adaptive(accent: .purple, colorScheme: scheme, package: package).palette
            let ink = NSColor(palette.primaryText)
            for _ in 0..<100 {
                host.layoutSubtreeIfNeeded()
                if field.textColor == ink && editor.insertionPointColor == ink { break }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTAssertTrue(self.descendants(of: NSSearchField.self, in: host).first === field)
            XCTAssertTrue(field.currentEditor() === editor)
            XCTAssertEqual(editor.selectedRange(), NSRange(location: 2, length: 3))
            XCTAssertEqual(field.stringValue, "Settings Иван")
            XCTAssertEqual(state.query, "Settings Иван")
            XCTAssertEqual(field.textColor, ink)
            XCTAssertEqual(editor.textColor, ink)
            XCTAssertEqual(editor.insertionPointColor, ink)
            let placeholder = try XCTUnwrap(field.placeholderAttributedString)
            XCTAssertEqual(placeholder.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor,
                           NSColor(palette.secondaryText))
        }
    }

    func testPromptBrandInkPreservesTextViewAndSelection() async throws {
        let state = SearchLocaleFixture()
        let host = NSHostingView(rootView: PromptInkHost(state: state))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 120), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        for _ in 0..<100 {
            host.layoutSubtreeIfNeeded()
            if !self.descendants(of: NSTextView.self, in: host).isEmpty { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let editor = try XCTUnwrap(self.descendants(of: NSTextView.self, in: host).first)
        XCTAssertTrue(window.makeFirstResponder(editor))
        editor.setSelectedRange(NSRange(location: 2, length: 3))
        for (package, scheme) in try self.brandInkFixtures() {
            state.package = package
            state.scheme = scheme
            let ink = NSColor(AppTheme.adaptive(accent: .purple, colorScheme: scheme, package: package).palette.primaryText)
            for _ in 0..<100 {
                host.layoutSubtreeIfNeeded()
                if editor.textColor == ink && editor.insertionPointColor == ink { break }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTAssertTrue(self.descendants(of: NSTextView.self, in: host).first === editor)
            XCTAssertEqual(editor.string, "Settings Иван")
            XCTAssertEqual(state.query, "Settings Иван")
            XCTAssertEqual(editor.selectedRange(), NSRange(location: 2, length: 3))
            XCTAssertEqual(editor.textColor, ink)
            XCTAssertEqual(editor.insertionPointColor, ink)
            XCTAssertEqual(editor.typingAttributes[.foregroundColor] as? NSColor, ink)
        }
    }

    private func brandInkFixtures() throws -> [(BrandPackage, ColorScheme)] {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try ["Sources/Fluid/Branding/brand-package.json", "Configuration/BrandExamples/alfa-demo.json"].flatMap { path in
            let package = try BrandPackage.decode(Data(contentsOf: root.appendingPathComponent(path)))
            return [(package, ColorScheme.light), (package, ColorScheme.dark)]
        }
    }

    private final class SearchLocaleFixture: ObservableObject {
        @Published var locale = Locale(identifier: "en")
        @Published var query = "Settings Иван"
        @Published var style: BrandStyle? = nil
        @Published var package: BrandPackage? = nil
        @Published var scheme: ColorScheme = .light
    }

    private struct SearchLocaleHost: View {
        @ObservedObject var state: SearchLocaleFixture
        let source: String
        var body: some View {
            SidebarSearchField(text: self.$state.query, placeholder: self.source, isActive: true)
                .appTheme(AppTheme.adaptive(accent: .purple, colorScheme: self.state.scheme,
                    package: self.state.package ?? BrandPackage(profile: .neutral, style: self.state.style)))
                .environment(\.locale, self.state.locale)
        }
    }

    private struct PromptInkHost: View {
        @ObservedObject var state: SearchLocaleFixture
        var body: some View {
            PromptTextView(text: self.$state.query)
                .appTheme(AppTheme.adaptive(accent: .purple, colorScheme: self.state.scheme,
                    package: self.state.package ?? BrandPackage(profile: .neutral)))
        }
    }

    private struct TranscriptLocaleHost: View {
        @ObservedObject var state: SearchLocaleFixture
        let entryID: UUID
        let text: String
        var body: some View {
            FileTranscriptTextView(entryID: self.entryID, text: self.text)
                .environment(\.locale, self.state.locale)
        }
    }

    private func descendants<T: NSView>(of type: T.Type, in root: NSView) -> [T] {
        var result = (root as? T).map { [$0] } ?? []
        for child in root.subviews { result += self.descendants(of: type, in: child) }
        return result
    }

    private func waitForSearch(in root: NSView, placeholder: String, query: String) async throws -> NSSearchField? {
        for _ in 0..<100 {
            root.layoutSubtreeIfNeeded()
            if let field = self.descendants(of: NSSearchField.self, in: root).first(where: {
                // AppKit exposes one placeholder representation at a time.
                // The colored production placeholder is an attributed string.
                ($0.placeholderAttributedString?.string ?? $0.placeholderString) == placeholder && $0.stringValue == query
            }) {
                return field
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        return nil
    }

    private func waitForTranscript(in root: NSView, label: String) async throws -> FileTranscriptScrollView? {
        for _ in 0..<100 {
            root.layoutSubtreeIfNeeded()
            if let scroll = self.descendants(of: FileTranscriptScrollView.self, in: root).first(where: { $0.documentView?.accessibilityLabel() == label }) {
                return scroll
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        return nil
    }

    func testCommandModeOnlyOwnsRecordingItStarted() {
        XCTAssertTrue(CommandModeRecordingOwnershipPolicy.ownsRecording(after: .started, isRunning: true))
        XCTAssertFalse(CommandModeRecordingOwnershipPolicy.ownsRecording(after: .started, isRunning: false))
        XCTAssertFalse(CommandModeRecordingOwnershipPolicy.ownsRecording(after: .alreadyActive, isRunning: true))
        XCTAssertFalse(CommandModeRecordingOwnershipPolicy.ownsRecording(after: .failed, isRunning: true))
    }

    func testCommandModeDeactivationNeverStopsUnownedRecording() {
        XCTAssertTrue(CommandModeRecordingOwnershipPolicy.shouldStopOnDeactivate(
            ownsRecording: true,
            isRunning: true
        ))
        XCTAssertFalse(CommandModeRecordingOwnershipPolicy.shouldStopOnDeactivate(
            ownsRecording: false,
            isRunning: true
        ))
        XCTAssertFalse(CommandModeRecordingOwnershipPolicy.shouldStopOnDeactivate(
            ownsRecording: true,
            isRunning: false
        ))
        XCTAssertTrue(CommandModeRecordingOwnershipPolicy.shouldStopAfterStart(
            ownsRecording: true,
            isPresentationActive: false
        ))
        XCTAssertFalse(CommandModeRecordingOwnershipPolicy.shouldStopAfterStart(
            ownsRecording: false,
            isPresentationActive: false
        ))
    }

    func testSettingsSectionsHaveStableTitlesAndIcons() {
        XCTAssertEqual(
            SettingsSection.allCases.map(\.title),
            ["General", AppBrand.text("FluidMeet"), "Dictation", "Dictation Formatting", "Shortcuts", "Notifications", "Audio", "Overlay", "AI Agents", "Data & Diagnostics", "Experimental"]
        )
        XCTAssertTrue(SettingsSection.allCases.allSatisfy { !$0.systemImage.isEmpty })
        XCTAssertEqual(SettingsSection.overlay.systemImage, "rectangle.on.rectangle")
    }

    func testShortcutSearchRoutesToDedicatedPageWithoutMovingDictationOptions() {
        XCTAssertEqual(SettingsSearchIndex.results(for: "Primary Dictation Shortcuts").first?.section, .shortcuts)
        XCTAssertEqual(SettingsSearchIndex.results(for: "Copy to Clipboard").first?.section, .dictation)
        XCTAssertEqual(SettingsSearchTarget.commandModeShortcut.section, .shortcuts)
        var state = SettingsNavigationState()
        state.present(.shortcuts, returningTo: .models)
        XCTAssertTrue(state.isLeaving(.shortcuts, for: .dictation))
        XCTAssertEqual(state.dismiss(), .models)
    }

    func testFormattingSearchRoutesToDedicatedSection() {
        XCTAssertEqual(SettingsSearchIndex.results(for: "Dictation Formatting").first?.section, .dictationFormatting)
        XCTAssertEqual(SettingsSearchIndex.results(for: "Text Formatting").first?.section, .dictationFormatting)
        XCTAssertEqual(SettingsSearchIndex.results(for: "Spoken Formatting").first?.section, .dictationFormatting)
        XCTAssertEqual(SettingsSearchIndex.results(for: "Remove Filler Words").first?.section, .dictationFormatting)
        XCTAssertEqual(SettingsSearchTarget.copyToClipboard.section, .dictation)
        // Settings about how shortcuts are pressed and how messages are sent live on the Shortcuts page.
        XCTAssertEqual(SettingsSearchTarget.activationMode.section, .shortcuts)
        XCTAssertEqual(SettingsSearchTarget.holdSpaceToMute.section, .shortcuts)
        XCTAssertEqual(SettingsSearchTarget.spokenSend.section, .shortcuts)
        XCTAssertEqual(SettingsSearchIndex.results(for: "Spoken Send").first?.section, .shortcuts)
        XCTAssertEqual(SettingsSearchIndex.results(for: "Press Style").first?.section, .shortcuts)
        XCTAssertEqual(SettingsSearchTarget.inputDevicePriority.section, .audio)
    }

    func testSettingsSearchRanksExactTitleAheadOfRelatedTerms() {
        let results = SettingsSearchIndex.results(for: "Copy to Clipboard")

        XCTAssertEqual(results.first?.target, .copyToClipboard)
        XCTAssertTrue(results.contains { $0.target == .textInsertionMode })
    }

    func testSettingsSearchNormalizesCaseAndDiacritics() {
        let results = SettingsSearchIndex.results(for: "ACCÉNT COLOR")

        XCTAssertEqual(results.first?.target, .accentColor)
    }

    func testTranscriptionSoundsSearchOpensDictationSettings() {
        XCTAssertEqual(SettingsSearchTarget.transcriptionSounds.section, .dictation)
        XCTAssertTrue(SettingsSearchIndex.results(for: "transcription sounds").contains {
            $0.target == .transcriptionSounds && $0.section == .dictation
        })
    }

    func testSettingsSearchMatchesPrefixesAliasesAndMultipleWords() {
        XCTAssertEqual(SettingsSearchIndex.results(for: "start").first?.target, .launchAtStartup)
        XCTAssertEqual(SettingsSearchIndex.results(for: "meeting shortcut").first?.target, .meetingRecordingShortcut)
        XCTAssertTrue(SettingsSearchIndex.results(for: "mic").contains { $0.target == .inputDevicePriority })
        XCTAssertEqual(SettingsSearchIndex.results(for: "audio device").first?.section, .audio)
    }

    func testSettingsSearchToleratesRepresentativeTypos() {
        XCTAssertTrue(SettingsSearchIndex.results(for: "microfone").contains { $0.target == .microphonePermission })
        XCTAssertEqual(SettingsSearchIndex.results(for: "clipbord").first?.target, .copyToClipboard)
        XCTAssertEqual(SettingsSearchIndex.results(for: "hot ky").first?.target, .globalHotkey)
    }

    func testSettingsSearchRejectsUnrelatedShortQuery() {
        XCTAssertTrue(SettingsSearchIndex.results(for: "zz").isEmpty)
    }

    func testSettingsSearchKeepsSectionsInNavigationOrder() {
        XCTAssertEqual(
            SettingsSearchIndex.matchingSections(for: "mic"),
            [.dictation, .shortcuts, .notifications, .audio]
        )
    }

    func testSettingsSearchPreservesMatchingSectionAndFallsBackToBestResult() {
        let results = SettingsSearchIndex.results(for: "mic")

        XCTAssertEqual(
            SettingsSearchIndex.preferredSection(current: .audio, results: results),
            .audio
        )
        XCTAssertEqual(
            SettingsSearchIndex.preferredSection(current: .general, results: results),
            results.first?.section
        )
        XCTAssertEqual(SettingsSearchIndex.preferredSection(current: .audio, results: []), .audio)
    }

    func testScreenContextSearchRequiresSupportedModelCapability() {
        for supported in [false, true] {
            let availability = SettingsSearchAvailability(
                microphoneAuthorized: true, accessibilityEnabled: true,
                savesTranscriptionHistory: true, savesAudioWithTranscriptionHistory: true,
                overlayAtBottom: true, dictationScreenContextAvailable: supported, seasonalTheme: nil
            )
            let matches = SettingsSearchIndex.results(for: "OCR", availability: availability)
            XCTAssertEqual(matches.contains { $0.target == .dictationScreenContext }, supported)
        }
    }

    func testSettingsSearchOmitsTargetsUnavailableInTheCurrentState() {
        let availability = SettingsSearchAvailability(
            microphoneAuthorized: true,
            accessibilityEnabled: true,
            savesTranscriptionHistory: false,
            savesAudioWithTranscriptionHistory: false,
            overlayAtBottom: false,
            dictationScreenContextAvailable: false,
            seasonalTheme: nil
        )

        let permissionTargets = SettingsSearchIndex.results(
            for: "permission",
            availability: availability
        ).map(\.target)

        XCTAssertFalse(permissionTargets.contains(.microphonePermission))
        XCTAssertFalse(permissionTargets.contains(.accessibilityPermission))
        XCTAssertFalse(SettingsSearchIndex.results(
            for: "audio storage",
            availability: availability
        ).contains { $0.target == .audioStorage })
        XCTAssertFalse(SettingsSearchIndex.results(
            for: "bottom offset",
            availability: availability
        ).contains { $0.target == .bottomOffset })
    }

    func testAnalyticsToggleWaitsForConfirmationAndEnablesImmediately() {
        var writes: [Bool] = []
        var sharing = true
        var confirming: AnalyticsReport?
        let toggle = SettingsView.analyticsToggleBinding(
            for: .daily,
            sharing: Binding(get: { sharing }, set: { sharing = $0; writes.append($0) }),
            confirmingOptOut: Binding(get: { confirming }, set: { confirming = $0 })
        )

        toggle.wrappedValue = false
        XCTAssertEqual(confirming, .daily)
        XCTAssertTrue(toggle.wrappedValue)
        toggle.wrappedValue = false
        toggle.wrappedValue = true
        confirming = nil
        XCTAssertTrue(toggle.wrappedValue)
        XCTAssertTrue(writes.isEmpty)

        sharing = false
        toggle.wrappedValue = true
        XCTAssertTrue(sharing)
        XCTAssertNil(confirming)
        XCTAssertEqual(writes, [true])
    }

    func testAnalyticsPrivacyIsSearchableRegardlessOfAccessibilityPermission() {
        for granted in [false, true] {
            let availability = SettingsSearchAvailability(
                microphoneAuthorized: false,
                accessibilityEnabled: granted,
                savesTranscriptionHistory: false,
                savesAudioWithTranscriptionHistory: false,
                overlayAtBottom: false,
                dictationScreenContextAvailable: false,
                seasonalTheme: nil
            )
            for query in ["Share daily usage", "Share Analytics", "Share Detailed Analytics", "detailed anonymous analytics", "GeoIP", "RAM", "approximate location"] {
                XCTAssertTrue(
                    SettingsSearchIndex.results(for: query, availability: availability)
                        .contains { $0.target == .analyticsPrivacy },
                    query
                )
            }
        }
    }

    func testSettingsSearchOmitsControlsHiddenWithoutAccessibility() {
        let availability = SettingsSearchAvailability(
            microphoneAuthorized: true,
            accessibilityEnabled: false,
            savesTranscriptionHistory: true,
            savesAudioWithTranscriptionHistory: true,
            overlayAtBottom: true,
            dictationScreenContextAvailable: false,
            seasonalTheme: nil
        )
        let gatedTargets: [(SettingsSearchTarget, String)] = [
            (.primaryDictationShortcuts, "primary dictation shortcuts"),
            (.commandModeShortcut, "command mode shortcut"),
            (.editModeShortcut, "edit mode shortcut"),
            (.cancelRecordingShortcut, "cancel recording shortcut"),
            (.pasteLastTranscriptionShortcut, "paste last transcription shortcut"),
            (.activationMode, "activation mode"),
            (.holdSpaceToMute, "hold space to mute"),
            (.copyToClipboard, "copy to clipboard"),
            (.textInsertionMode, "text insertion mode"),
            (.spokenSend, "spoken send"),
            (.transcriptionHistory, "save transcription history"),
            (.audioHistory, "save audio with history"),
            (.audioStorage, "audio storage"),
            (.usageStreak, "usage streak"),
            (.skipSilentRecordings, "skip silent recordings"),
            (.pauseMedia, "pause media during transcription"),
            (.dictionarySuggestions, "dictionary suggestions"),
        ]

        for (target, query) in gatedTargets {
            XCTAssertFalse(
                SettingsSearchIndex.results(for: query, availability: availability)
                    .contains { $0.target == target },
                "\(target) is not rendered without Accessibility permission"
            )
        }
    }
}

@MainActor
final class ASRServiceMicrophonePermissionTests: XCTestCase {
    func testFreshDeniedAndRestrictedStatusOpenSettingsInsteadOfRepeatingARequest() async {
        await AudioStartupGate.shared.scheduleOpenAfterInitialUISettled(delayNanoseconds: 0)
        await AudioStartupGate.shared.waitUntilOpen()

        for status in [AVAuthorizationStatus.denied, .restricted] {
            let service = ASRService(meetingModelResidency: MeetingModelResidencyCoordinator())
            service.micStatus = .notDetermined
            service.microphoneAuthorizationStatusForTesting = { status }
            var requests = 0
            var settingsOpens = 0
            let opened = self.expectation(description: "settings opened for \(status.rawValue)")
            service.microphoneAccessRequesterForTesting = { _ in requests += 1 }
            service.microphoneSettingsOpenerForTesting = {
                settingsOpens += 1
                opened.fulfill()
            }

            service.requestMicAccess()
            await fulfillment(of: [opened], timeout: 2)

            XCTAssertEqual(service.micStatus, status)
            XCTAssertEqual(requests, 0, "A stale Allow label must not repeat an inert OS request")
            XCTAssertEqual(settingsOpens, 1)
        }
    }

    func testUndeterminedStatusRequestsOnceAndADeniedRetryOpensSettings() async {
        await AudioStartupGate.shared.scheduleOpenAfterInitialUISettled(delayNanoseconds: 0)
        await AudioStartupGate.shared.waitUntilOpen()
        let service = ASRService(meetingModelResidency: MeetingModelResidencyCoordinator())
        service.micStatus = .denied
        var status = AVAuthorizationStatus.notDetermined
        service.microphoneAuthorizationStatusForTesting = { status }
        var requests = 0
        var completion: (@Sendable (Bool) -> Void)?
        let requested = self.expectation(description: "first permission request")
        let denied = self.expectation(description: "denied status published")
        let opened = self.expectation(description: "denied retry opens settings")
        let deniedObservation = service.$micStatus.dropFirst().filter { $0 == .denied }.prefix(1).sink { _ in
            denied.fulfill()
        }
        service.microphoneAccessRequesterForTesting = { callback in
            requests += 1
            completion = callback
            requested.fulfill()
        }
        service.microphoneSettingsOpenerForTesting = { opened.fulfill() }

        service.requestMicAccess()
        service.requestMicAccess()
        await fulfillment(of: [requested], timeout: 2)
        XCTAssertEqual(service.micStatus, .notDetermined, "Refresh a stale denied status before the genuine first request")
        XCTAssertEqual(requests, 1, "Concurrent button clicks must not duplicate a pending request")

        status = .denied
        completion?(false)
        await fulfillment(of: [denied], timeout: 2)
        service.requestMicAccess()
        await fulfillment(of: [opened], timeout: 2)

        XCTAssertEqual(service.micStatus, .denied)
        XCTAssertEqual(requests, 1)
        withExtendedLifetime(deniedObservation) {}
    }

    func testAlreadyAuthorizedStatusRefreshesWithoutPromptingOrOpeningSettings() async {
        await AudioStartupGate.shared.scheduleOpenAfterInitialUISettled(delayNanoseconds: 0)
        await AudioStartupGate.shared.waitUntilOpen()
        let service = ASRService(meetingModelResidency: MeetingModelResidencyCoordinator())
        service.microphoneAuthorizationStatusForTesting = { .authorized }
        var requests = 0
        var settingsOpens = 0
        let refreshed = self.expectation(description: "authorized status refreshed")
        let observation = service.$micStatus.filter { $0 == .authorized }.prefix(1).sink { _ in
            refreshed.fulfill()
        }
        service.microphoneAccessRequesterForTesting = { _ in requests += 1 }
        service.microphoneSettingsOpenerForTesting = { settingsOpens += 1 }

        service.requestMicAccess()
        await fulfillment(of: [refreshed], timeout: 2)

        XCTAssertEqual(service.micStatus, .authorized)
        XCTAssertEqual(requests, 0)
        XCTAssertEqual(settingsOpens, 0)
        withExtendedLifetime(observation) {}
    }
}
