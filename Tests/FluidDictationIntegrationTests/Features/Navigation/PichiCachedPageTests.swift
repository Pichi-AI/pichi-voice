@testable import FluidVoice_Debug
import AppKit
import SwiftUI
import XCTest

/// Pichi: cached main-window pages follow the private profile, the interface language and the brand.
@MainActor
final class PichiCachedPageTests: XCTestCase {
    private final class Recorder {
        var builds: [SidebarItem] = []
        var enabled: [Bool] = []
        var locales: [String] = []
    }

    private struct EnvironmentProbe: View {
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.locale) private var locale
        let recorder: Recorder

        var body: some View {
            let _ = self.recorder.enabled.append(self.isEnabled)
            let _ = self.recorder.locales.append(self.locale.identifier)
            Button("Sending") {}
        }
    }

    private final class PopupState: ObservableObject {
        struct Question: Identifiable { let id = UUID() }

        @Published var isPresented = false
        @Published var question: Question?
        @Published var isAsking = false
        var dismissals = 0
    }

    /// A page that opens a pop-up the way the main window opens Settings.
    private struct PopupPage: View {
        @ObservedObject var state: PopupState
        let profiles: PrivateProfileService
        let recorder: Recorder

        var body: some View {
            Color.clear.fluidPopup(isPresented: self.$state.isPresented, profiles: self.profiles,
                                   onDismiss: { self.state.dismissals += 1 }) {
                EnvironmentProbe(recorder: self.recorder)
            }
        }
    }

    /// A button with a small menu under it.
    private struct MenuPage: View {
        @ObservedObject var state: PopupState

        var body: some View {
            Text(verbatim: "Mode")
                .fluidPopover(isPresented: self.$state.isPresented) { Text(verbatim: "A private name").padding() }
                .frame(width: 400, height: 300)
        }
    }

    /// A page that asks a short question about one item, in a pop-up as big as its content.
    private struct QuestionPage: View {
        @ObservedObject var state: PopupState
        let profiles: PrivateProfileService
        let recorder: Recorder

        var body: some View {
            Color.clear.fluidPopup(item: self.$state.question, size: .fitted, profiles: self.profiles,
                                   onDismiss: { self.state.dismissals += 1 }) { _ in
                EnvironmentProbe(recorder: self.recorder).frame(width: 320, height: 120)
            }
        }
    }

    /// A page whose pop-up asks before it deletes something, the way Settings does.
    private struct AskingPage: View {
        @ObservedObject var state: PopupState
        let profiles: PrivateProfileService

        var body: some View {
            Color.clear.fluidPopup(isPresented: self.$state.isPresented, profiles: self.profiles) {
                Text(verbatim: "Settings").alert(Text(verbatim: "Delete it?"), isPresented: self.$state.isAsking) {
                    Button(role: .cancel) {} label: { Text(verbatim: "Keep") }
                }
            }
        }
    }

    /// The scrolling page of the Settings window with a view inside that reports its environment.
    private struct SettingsPage: View {
        let language: PichiInterfaceLanguage
        let recorder: Recorder

        var body: some View {
            SettingsPersistentScrollView(
                theme: .light, colorScheme: .light, searchScrollCoordinator: SettingsSearchScrollCoordinator(),
                searchScrollTarget: nil, searchScrollRequest: 0
            ) {
                EnvironmentProbe(recorder: self.recorder)
            }
            .environment(\.locale, self.language.locale)
        }
    }

    /// A private profile whose switch can be made to fail, which leaves it concealed.
    @MainActor
    private final class ConcealableProfile {
        let service = PrivateProfileService()
        private var rejectsActivation = false
        private let account = AccountContext(identity: .init(
            issuer: "https://synthetic.invalid", subject: "synthetic", internalUserID: "synthetic"
        ), organizationID: nil, workspaceID: nil, generation: UUID())

        init() throws {
            try self.service.configure(isBusy: { false }, prepare: {}, activate: { [unowned self] proposed in
                if !proposed.isGuest, self.rejectsActivation { throw AccountError.isolationRequired }
            })
        }

        func conceal() async {
            self.rejectsActivation = true
            try? await self.service.transition(from: nil, to: self.account, generation: self.account.generation)
        }

        func reveal() async throws {
            self.rejectsActivation = false
            try await self.service.transition(from: nil, to: self.account, generation: self.account.generation)
        }
    }

    private var baseInputs: AppPageInputs { self.inputs(customAccent: nil) }

    private func inputs(customAccent: String?) -> AppPageInputs {
        AppPageInputs(
            colorScheme: .light, accentColor: .brand, customAccentColorHex: customAccent,
            accessibilityEnabled: true, isSettingsPresented: false
        )
    }

    private func host(
        _ page: SidebarItem, inputs: AppPageInputs, prewarmPages: [SidebarItem] = [], recorder: Recorder,
        canPrewarm: @escaping () -> Bool = { false }
    ) -> AppPageHost {
        AppPageHost(page: page, inputs: inputs, prewarmPages: prewarmPages, canPrewarm: canPrewarm) { page, _ in
            recorder.builds.append(page)
            return AnyView(EmptyView())
        }
    }

    /// Profile transitions write only below a temporary guest root, restored afterwards.
    private func withTemporaryGuestProfile(_ body: () async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("PichiCachedPageTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let previous = PrivateProfileStorage.current
        let previousAdmitted = PrivateProfileStorage.acceptsNewWork
        defer {
            PrivateProfileStorage.select(previous)
            if !previousAdmitted { PrivateProfileStorage.closeAdmission() }
            try? FileManager.default.removeItem(at: root)
        }
        PrivateProfileStorage.select(try PrivateProfileStorage.proposed(context: nil, generation: UUID(), legacyRootDirectory: root))
        try await body()
    }

    /// Runs with a chosen interface language and puts the process's own back afterwards.
    private func withInterfaceLanguage(_ language: PichiInterfaceLanguage, _ body: () async throws -> Void) async throws {
        let original = getenv("PICHI_INTERFACE_LANGUAGE").map { String(cString: $0) }
        defer {
            if let original { setenv("PICHI_INTERFACE_LANGUAGE", original, 1) }
            else { unsetenv("PICHI_INTERFACE_LANGUAGE") }
            SettingsStore.shared.objectWillChange.send()
        }
        setenv("PICHI_INTERFACE_LANGUAGE", language.rawValue, 1)
        try await body()
    }

    private func settle(_ view: NSView, timeout: TimeInterval = 2, until condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            view.layoutSubtreeIfNeeded()
            view.displayIfNeeded()
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    func testSpeechLibrariesAreBuiltOnFirstVisitAndReusedAfterSwitchingPages() {
        let libraries: [SidebarItem] = [.meetingTranscription, .fileTranscription]
        XCTAssertTrue(Set(libraries).isDisjoint(with: SidebarItem.prewarmedPages))
        let recorder = Recorder()
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let coordinator = AppPageHost.Coordinator()
        defer { coordinator.stopPrewarming() }
        for page in [.welcome] + libraries + [.welcome] + libraries {
            let host = self.host(page, inputs: self.baseInputs, prewarmPages: SidebarItem.prewarmedPages, recorder: recorder)
            coordinator.update(host, container: container)
            XCTAssertEqual(container.subviews.count, 1)
        }
        XCTAssertEqual(recorder.builds, [.welcome] + libraries)
    }

    func testCachedPageRebuildsItsRootOnlyWhenAccentOrBrandChanges() {
        let recorder = Recorder()
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let coordinator = AppPageHost.Coordinator()
        defer { coordinator.stopPrewarming() }

        coordinator.update(self.host(.stats, inputs: self.baseInputs, recorder: recorder), container: container)
        coordinator.update(self.host(.stats, inputs: self.baseInputs, recorder: recorder), container: container)
        XCTAssertEqual(recorder.builds, [.stats], "Unchanged inputs keep the built page")

        let accent = self.inputs(customAccent: "#FF3366")
        coordinator.update(self.host(.stats, inputs: accent, recorder: recorder), container: container)
        XCTAssertEqual(recorder.builds.count, 2, "A custom accent restyles the cached page")
        coordinator.update(self.host(.stats, inputs: accent, recorder: recorder), container: container)
        XCTAssertEqual(recorder.builds.count, 2)

        var brand = accent
        brand.brandRevision += 1
        coordinator.update(self.host(.stats, inputs: brand, recorder: recorder), container: container)
        XCTAssertEqual(recorder.builds.count, 3, "Another brand package restyles the cached page")
    }

    func testBrandImportAndResetAdvanceTheRevisionCachedPagesCompare() throws {
        let suite = "PichiCachedPageBrand.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PichiCachedPageBrand-\(UUID().uuidString)", isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let store = BrandPackageStore(defaults: defaults, packaged: BrandPackage(profile: .neutral),
                                      storageURL: directory.appendingPathComponent("active.json"))
        XCTAssertEqual(store.revision, 0)
        try store.importData(try BrandPackage(profile: .neutral).encoded())
        XCTAssertEqual(store.revision, 1)
        try store.reset()
        XCTAssertEqual(store.revision, 2)
        var imported = self.baseInputs
        imported.brandRevision = 1
        var reset = self.baseInputs
        reset.brandRevision = 2
        XCTAssertNotEqual(imported, reset, "Resetting the brand must refresh pages built for the imported one")
    }

    func testCachedPageRootConcealsWithTheProfileAndSwitchesLanguageLive() async throws {
        try await self.withTemporaryGuestProfile {
            let profile = try ConcealableProfile()
            let recorder = Recorder()
            let originalLanguage = getenv("PICHI_INTERFACE_LANGUAGE").map { String(cString: $0) }
            defer {
                if let originalLanguage { setenv("PICHI_INTERFACE_LANGUAGE", originalLanguage, 1) }
                else { unsetenv("PICHI_INTERFACE_LANGUAGE") }
                SettingsStore.shared.objectWillChange.send()
            }
            setenv("PICHI_INTERFACE_LANGUAGE", PichiInterfaceLanguage.english.rawValue, 1)
            let english = PichiInterfaceLanguage.english.locale.identifier
            let russian = PichiInterfaceLanguage.russian.locale.identifier
            XCTAssertNotEqual(english, russian)

            let view = NSHostingView(rootView: PichiPageRoot(profiles: profile.service) { EnvironmentProbe(recorder: recorder) })
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 200), styleMask: [.borderless],
                                  backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = view
            defer { window.close() }

            try await self.settle(view) { recorder.locales.last == english }
            XCTAssertEqual(recorder.enabled.last, true)
            XCTAssertEqual(recorder.locales.last, english)

            // The language setting reaches a page built earlier without rebuilding its root.
            setenv("PICHI_INTERFACE_LANGUAGE", PichiInterfaceLanguage.russian.rawValue, 1)
            SettingsStore.shared.objectWillChange.send()
            try await self.settle(view) { recorder.locales.last == russian }
            XCTAssertEqual(recorder.locales.last, russian, "A cached page switches language live")

            await profile.conceal()
            XCTAssertFalse(profile.service.isPrivateDataVisible)
            try await self.settle(view) { recorder.enabled.last == false }
            XCTAssertEqual(recorder.enabled.last, false, "A concealed profile disables the cached page")

            try await profile.reveal()
            XCTAssertTrue(profile.service.isPrivateDataVisible)
            try await self.settle(view) { recorder.enabled.last == true }
            XCTAssertEqual(recorder.enabled.last, true)
        }
    }

    /// Settings opens in a window of its own, which the main window's private cover cannot hide.
    func testSettingsWindowFollowsTheLanguageAndClosesWhileTheProfileIsConcealed() async throws {
        try await self.withTemporaryGuestProfile {
            try await self.withInterfaceLanguage(.english) {
                let profile = try ConcealableProfile()
                let recorder = Recorder()
                let state = PopupState()
                let view = NSHostingView(rootView: PopupPage(state: state, profiles: profile.service, recorder: recorder))
                let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -10_000, y: -10_000), size: FluidPopupLayout.minimumWindowContentSize),
                                      styleMask: [.borderless], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = view
                defer { window.close() }
                try await self.settle(view, timeout: 0.2) { false }
                XCTAssertEqual(window.childWindows ?? [], [], "Nothing opens before it is asked for")

                state.isPresented = true
                try await self.settle(view) { recorder.enabled.last == true }
                let popup = try XCTUnwrap(window.childWindows?.first, "The pop-up has its own window")
                XCTAssertEqual(recorder.locales.last, PichiInterfaceLanguage.english.locale.identifier)

                setenv("PICHI_INTERFACE_LANGUAGE", PichiInterfaceLanguage.russian.rawValue, 1)
                SettingsStore.shared.objectWillChange.send()
                let russian = PichiInterfaceLanguage.russian.locale.identifier
                try await self.settle(view) { recorder.locales.last == russian }
                XCTAssertEqual(recorder.locales.last, russian, "An open pop-up switches language live")
                XCTAssertTrue(window.childWindows?.first === popup, "A new language keeps the same window")

                await profile.conceal()
                try await self.settle(view) { window.childWindows?.isEmpty != false }
                XCTAssertEqual(window.childWindows ?? [], [], "A concealed profile closes the window that shows its settings")
                XCTAssertFalse(popup.isVisible)
                XCTAssertTrue(state.isPresented, "The page still wants its pop-up")
                XCTAssertEqual(state.dismissals, 0, "Nobody dismissed it")

                try await profile.reveal()
                try await self.settle(view) { window.childWindows?.isEmpty == false }
                XCTAssertEqual(window.childWindows?.count, 1, "The visible profile gets its pop-up back")

                state.isPresented = false
                try await self.settle(view) { window.childWindows?.isEmpty != false }
                XCTAssertEqual(window.childWindows ?? [], [])
                XCTAssertEqual(state.dismissals, 1, "Closing it is reported once")
            }
        }
    }

    /// A small menu or a name field stands in a panel of its own too. It is gone before the concealment goes on.
    func testAMenuBesideItsButtonClosesAtOnceWhenTheProfileIsConcealed() async throws {
        let state = PopupState()
        let view = NSHostingView(rootView: MenuPage(state: state).appTheme(.light))
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -10_000, y: -10_000), size: NSSize(width: 400, height: 300)),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.close() }
        window.orderFrontRegardless()
        try await self.settle(view, timeout: 0.2) { false }
        state.isPresented = true
        try await self.settle(view) { window.childWindows?.isEmpty == false }
        let menu = try XCTUnwrap(window.childWindows?.first)

        NotificationCenter.default.post(name: PrivateProfileService.willConceal, object: nil)
        XCTAssertEqual(window.childWindows ?? [], [])
        XCTAssertFalse(menu.isVisible)
        try await self.settle(view) { !state.isPresented }
        XCTAssertFalse(state.isPresented, "It does not come back by itself")
    }

    /// A question about an item, such as the name of a speaker, holds private data just like Settings does.
    func testAQuestionAboutAnItemFollowsTheLanguageAndClosesWhileTheProfileIsConcealed() async throws {
        try await self.withTemporaryGuestProfile {
            try await self.withInterfaceLanguage(.russian) {
                let profile = try ConcealableProfile()
                let recorder = Recorder()
                let state = PopupState()
                let view = NSHostingView(rootView: QuestionPage(state: state, profiles: profile.service, recorder: recorder))
                let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -10_000, y: -10_000), size: FluidPopupLayout.minimumWindowContentSize),
                                      styleMask: [.borderless], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = view
                defer { window.close() }

                let question = PopupState.Question()
                state.question = question
                try await self.settle(view) { recorder.enabled.last == true && window.childWindows?.isEmpty == false }
                let popup = try XCTUnwrap(window.childWindows?.first)
                XCTAssertEqual(recorder.locales.last, PichiInterfaceLanguage.russian.locale.identifier)
                XCTAssertLessThan(popup.frame.width, FluidPopupLayout.minimumWindowContentSize.width / 2, "It is as big as its content")

                await profile.conceal()
                try await self.settle(view) { window.childWindows?.isEmpty != false }
                XCTAssertEqual(window.childWindows ?? [], [])
                XCTAssertEqual(state.question?.id, question.id, "The question waits for its profile")
                XCTAssertEqual(state.dismissals, 0)

                try await profile.reveal()
                try await self.settle(view) { window.childWindows?.isEmpty == false }
                XCTAssertEqual(window.childWindows?.count, 1)

                state.question = nil
                try await self.settle(view) { window.childWindows?.isEmpty != false }
                XCTAssertEqual(window.childWindows ?? [], [])
                XCTAssertEqual(state.dismissals, 1)
            }
        }
    }

    /// Settings ask before they delete something. The question stands over the pop-up: Escape and a click beside
    /// the pop-up leave both open, and a concealed profile takes both away.
    func testAQuestionInsideAPopupStandsOverItAndGoesWithIt() async throws {
        try await self.withTemporaryGuestProfile {
            let profile = try ConcealableProfile()
            let state = PopupState()
            let view = NSHostingView(rootView: AskingPage(state: state, profiles: profile.service))
            let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -10_000, y: -10_000), size: FluidPopupLayout.minimumWindowContentSize),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = view
            defer { window.close() }

            state.isPresented = true
            try await self.settle(view) { window.childWindows?.isEmpty == false }
            let popup = try XCTUnwrap(window.childWindows?.first)
            state.isAsking = true
            try await self.settle(view) { popup.attachedSheet != nil }
            let question = try XCTUnwrap(popup.attachedSheet, "The question belongs to the pop-up")
            XCTAssertNil(window.attachedSheet, "The page behind the pop-up asks nothing")

            popup.cancelOperation(nil)
            _ = try XCTUnwrap(view.superview?.subviews.last, "The dimmed page takes the clicks beside the pop-up").accessibilityPerformPress()
            try await self.settle(view, timeout: 0.3) { !state.isPresented }
            XCTAssertTrue(state.isPresented, "The question has to be answered first")
            XCTAssertTrue(popup.attachedSheet === question)

            await profile.conceal()
            try await self.settle(view) { window.childWindows?.isEmpty != false && !question.isVisible }
            XCTAssertEqual(window.childWindows ?? [], [])
            XCTAssertFalse(question.isVisible, "A question can name private things, so it goes with its pop-up")
            state.isAsking = false
            state.isPresented = false
        }
    }

    /// The page inside that window has one more host, which inherits nothing by itself.
    func testSettingsPageShowsTheInterfaceLanguageOfItsWindow() async throws {
        let recorder = Recorder()
        let view = NSHostingView(rootView: SettingsPage(language: .russian, recorder: recorder))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 240), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.close() }
        func document(in view: NSView) -> NSView? {
            if let scroll = view as? NSScrollView { return scroll.documentView }
            return view.subviews.lazy.compactMap { document(in: $0) }.first
        }

        let russian = PichiInterfaceLanguage.russian.locale.identifier
        try await self.settle(view) { recorder.locales.last == russian }
        XCTAssertEqual(recorder.locales.last, russian)
        let page = try XCTUnwrap(document(in: view))

        view.rootView = SettingsPage(language: .english, recorder: recorder)
        let english = PichiInterfaceLanguage.english.locale.identifier
        try await self.settle(view) { recorder.locales.last == english }
        XCTAssertEqual(recorder.locales.last, english, "The page follows a new language at once")
        XCTAssertTrue(document(in: view) === page, "A new language keeps the page and its scroll position")
    }

    func testPagesAreNotPrewarmedWhileTheProfileIsConcealed() async throws {
        try await self.withTemporaryGuestProfile {
            let profile = try ConcealableProfile()
            await profile.conceal()
            XCTAssertFalse(profile.service.isPrivateDataVisible)
            XCTAssertFalse(PichiPageRoot<EmptyView>.admitsPrewarm(privateOutputIsCurrent: true, profiles: profile.service))

            let recorder = Recorder()
            let container = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
            let coordinator = AppPageHost.Coordinator()
            defer { coordinator.stopPrewarming() }
            coordinator.update(self.host(.welcome, inputs: self.baseInputs, prewarmPages: [.stats], recorder: recorder) {
                PichiPageRoot<EmptyView>.admitsPrewarm(privateOutputIsCurrent: true, profiles: profile.service)
            }, container: container)

            // Prewarming starts after 1.9 seconds and then polls every second.
            try await Task.sleep(for: .seconds(3))
            XCTAssertEqual(recorder.builds, [.welcome], "A concealed profile builds no new private page")

            try await profile.reveal()
            XCTAssertTrue(PichiPageRoot<EmptyView>.admitsPrewarm(privateOutputIsCurrent: true, profiles: profile.service))
            XCTAssertFalse(PichiPageRoot<EmptyView>.admitsPrewarm(privateOutputIsCurrent: false, profiles: profile.service),
                           "Closing private output also holds prewarming")
            let deadline = Date().addingTimeInterval(4)
            while !recorder.builds.contains(.stats), Date() < deadline {
                try await Task.sleep(for: .milliseconds(100))
            }
            XCTAssertEqual(recorder.builds, [.welcome, .stats], "The visible profile prewarms the next page")
        }
    }
}
