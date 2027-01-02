import Foundation
import os

extension MeetingExporter {
    func groundedSummarySaved(_ id: UUID, language: String) {
        self.export(id, .groundedSummarySaved(language: language))
    }

    // Detached file work must observe revocation even after a delayed file coordination callback.
    nonisolated static let preferenceGeneration = OSAllocatedUnfairLock(initialState: UUID())

    struct Retry: Codable, Equatable {
        let id: MeetingSessionID
        let destination: String
        let preferences: MeetingExportPreferences
        let trigger: Trigger
    }

    static let retryKey = "PendingMeetingExports.v1"

    static func preferencesChanged(in defaults: UserDefaults) {
        self.preferenceGeneration.withLock { $0 = UUID() }
        defaults.removeObject(forKey: self.retryKey)
    }

    var retries: [Retry] {
        get {
            guard let data = self.retryDefaults?().data(forKey: Self.retryKey) else { return [] }
            return (try? JSONDecoder().decode([Retry].self, from: data)) ?? []
        }
        set {
            guard let defaults = self.retryDefaults?() else { return }
            if newValue.isEmpty { defaults.removeObject(forKey: Self.retryKey) }
            else if let data = try? JSONEncoder().encode(newValue) { defaults.set(data, forKey: Self.retryKey) }
        }
    }

    func retryPending() {
        guard PrivateProfileStorage.acceptsNewWork else { return }
        let profile = PrivateProfileStorage.current
        guard self.resumedGeneration != profile.generation else { return }
        self.resumedGeneration = profile.generation
        for retry in self.retries {
            guard self.destinations.first(where: { $0.id == retry.destination })?.preferences() == retry.preferences else {
                self.retries.removeAll { $0 == retry }
                continue
            }
            self.export(retry.id, retry.trigger, original: [retry.destination: retry.preferences])
        }
    }

    @discardableResult
    func finishForQuit(limit: Duration? = nil) async -> Bool {
        await QuitStep.run("exports", limit: limit ?? QuitStep.limit) { await self.finishPending() }
    }
}

nonisolated extension MeetingExportRun {
    static func groundedSummary(for session: MeetingSession, directory: URL, language: String) throws -> MeetingExportSection? {
        let data = try Data(contentsOf: directory.appendingPathComponent("pichi-meeting-summary.json"))
        let artifact = try JSONDecoder().decode(PichiMeetingSummaryArtifact.self, from: data)
        guard let validated = try? artifact.validated(for: session) else { return nil }
        let markdown = validated.document.copyMarkdown(
            language: PichiInterfaceLanguage(rawValue: language) ?? AppLocalization.language,
            sources: PichiMeetingSummaryInput.citationSources(for: session)
        )
        return .init(key: "summary-grounded", order: 3 + MeetingSummaryKind.allCases.count,
                     markdown: self.safeSummaryMarkdown(markdown))
    }

    static func safeSummaryMarkdown(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "![", with: "&#33;[", options: .literal)
            .replacingOccurrences(of: "<(?=[A-Za-z/!?])", with: "&lt;", options: .regularExpression)
    }
}
