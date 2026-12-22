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

    private func settle(_ view: NSView, timeout: TimeInterval = 2, until condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            view.layoutSubtreeIfNeeded()
            view.displayIfNeeded()
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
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
