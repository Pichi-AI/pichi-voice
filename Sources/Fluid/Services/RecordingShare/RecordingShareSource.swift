import Foundation

/// The window and the account service own the source. This is deliberately not
/// installed as a capture observer and never enumerates local history.
@MainActor struct RecordingSharePresentation: Identifiable {
    let id: MeetingSessionID
    let flow: RecordingShareFlow?

    init(session: MeetingSession, account: AccountSessionService, store: any MeetingSessionStoring,
         settle: @escaping @MainActor () async -> Void = { await MeetingHistorySnapshot.finishSavingEdits() }) {
        id = session.id
        let profile = PrivateProfileStorage.current
        guard Self.ready(session), !profile.isGuest,
              let ownership = session.profileOwnership, ownership.matches(profile),
              let context = profile.context, account.isCurrent(context),
              let configuration = account.legacyConfiguration, configuration.apiBaseURL.absoluteString == context.identity.legacyOrigin,
              let owner = Int(context.identity.internalUserID), let workspace = context.workspaceID.flatMap(Int.init),
              let organization = account.account?.organizations.first(where: { $0.id == context.organizationID }),
              let workspaceName = organization.workspaces.first(where: { $0.id == context.workspaceID })?.name
        else { flow = nil; return }

        let scope = RecordingShare.Scope(origin: configuration.apiBaseURL, owner: owner, workspace: workspace, sessionID: session.id)
        @MainActor func current() -> Bool {
            PrivateProfileStorage.acceptsNewWork && PrivateProfileStorage.isReadable(profile)
                && PrivateProfileService.shared.isPrivateDataVisible && account.isCurrent(context)
        }
        @MainActor func source() async throws -> RecordingShareSource {
            try Task.checkCancellation()
            guard current() else { throw RecordingShare.Failure.access }
            await settle()
            guard current(), let value = try await store.loadExistingSource(id: scope.sessionID, expectedOwnership: ownership),
                  current(), value.session.id == scope.sessionID, value.session.profileOwnership == ownership,
                  Self.ready(value.session) else { throw RecordingShare.Failure.changed }
            return RecordingShareSource(session: value.session, directory: value.directory)
        }
        let flow = RecordingShareFlow(services: .init(
            scope: scope,
            workspaceName: workspaceName,
            current: current,
            options: { try await source().options() },
            prepare: { content in
                let reading = content.audio ? MeetingAudioReading(scope.sessionID) : nil
                defer { withExtendedLifetime(reading) {} }
                return try await source().prepare(content, profile: profile)
            },
            verify: { preview in
                let fresh = try await source()
                guard fresh.session.updatedAt == preview.export.revision,
                      await preview.selection.allowed(by: fresh.options()) else { throw RecordingShare.Failure.changed }
                if let text = preview.export.transcript {
                    guard try await MeetingTranscriptExporter.protectedTranscriptJSONForSharing(for: fresh.session) == text
                    else { throw RecordingShare.Failure.changed }
                }
            },
            send: { operation, admission in
                try await account.performRecordingShare(operation, for: context, beforeSending: admission)
            }))
        self.flow = flow
        PrivateProfileService.shared.register(flow)
    }

    nonisolated static func ready(_ session: MeetingSession) -> Bool {
        session.state == .completed && session.endedAt != nil && !session.isLocalContentConcealed
    }
}

extension RecordingShareFlow: PrivateProfileOutsideWork {
    func prepareForPrivateProfileTransition() async throws { await close() }
    func endOutsideWork() async { await close() }
}

nonisolated struct RecordingShareSource {
    let session: MeetingSession
    let directory: URL

    private func window() throws -> (RecordingShareMovie, URL) {
        let index = try MeetingChunkPathConfinement.containedURL(sessionDirectory: directory, relativePath: "tracks/window.json")
        let movie = try MeetingChunkPathConfinement.containedURL(sessionDirectory: directory, relativePath: "tracks/window.mov")
        return (try RecordingShareMovie.load(from: index, movie: movie), movie)
    }

    @concurrent func options() async -> RecordingShare.Content {
        guard RecordingSharePresentation.ready(session), !session.needsTranscript else { return .init() }
        let transcript = MeetingTranscriptExporter.canExportProtectedTranscript(session)
            && session.transcriptSegments.contains { !$0.isEcho && !$0.text.isEmpty }
            && session.transcriptSegments.allSatisfy { $0.heardText?.isEmpty != false }
        let audio = session.savesAudio && MeetingAudioExporter.isAvailable(session)
        return .init(transcript: transcript, audio: audio, video: audio && (try? window()) != nil)
    }

    @concurrent func prepare(_ selection: RecordingShare.Content, profile: PrivateProfileSnapshot) async throws -> RecordingShare.Export {
        @Sendable func validate() throws {
            try Task.checkCancellation()
            guard PrivateProfileStorage.acceptsNewWork, PrivateProfileStorage.isReadable(profile),
                  session.profileOwnership?.matches(profile) == true else { throw RecordingShare.Failure.access }
        }
        try validate()
        guard await selection.allowed(by: options()) else { throw RecordingShare.Failure.changed }
        let text = selection.transcript ? try await MeetingTranscriptExporter.protectedTranscriptJSONForSharing(for: session) : nil
        try validate()
        guard selection.audio else {
            return .init(revision: session.updatedAt, transcript: text, files: nil, mediaURL: nil)
        }
        let files = try RecordingShare.Files()
        let selectedWindow = selection.video ? try window() : nil
        let media = try await MeetingAudioExporter.export(
            of: session,
            from: directory,
            into: files.directory,
            window: selectedWindow,
            copyItem: { source, destination in
                try validate()
                try FileManager.default.copyItem(at: source, to: destination)
            },
            validatePublication: validate
        )
        try validate()
        return .init(revision: session.updatedAt, transcript: text, files: files, mediaURL: media,
                     windowClosedAt: selectedWindow?.0.windowClosedAt)
    }
}
