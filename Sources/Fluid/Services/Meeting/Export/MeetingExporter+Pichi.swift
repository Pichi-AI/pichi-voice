import Foundation
import os

extension MeetingExporter {
    func groundedSummarySaved(_ id: UUID, language: String) {
        self.export(id, summary: "summary-grounded", language: language)
    }

    // Detached file work must observe revocation even after a delayed file coordination callback.
    nonisolated static let preferenceGeneration = OSAllocatedUnfairLock(initialState: UUID())

    static func preferencesChanged() {
        self.preferenceGeneration.withLock { $0 = UUID() }
    }

    @discardableResult
    func finishForQuit(limit: Duration? = nil) async -> Bool {
        await QuitStep.run("exports", limit: limit ?? .seconds(1)) { await self.finishPending() }
    }
}

nonisolated extension MeetingExportRun {
    static func groundedSummary(for session: MeetingSession, directory: URL, language: String) throws -> MeetingExportSection? {
        let url = directory.appendingPathComponent("pichi-meeting-summary.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let data = try Data(contentsOf: url)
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
