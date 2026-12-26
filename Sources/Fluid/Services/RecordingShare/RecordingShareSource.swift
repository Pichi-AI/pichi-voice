import Foundation

/// The window and the account service own the source. This is deliberately not
/// installed as a capture observer and never enumerates local history.
@MainActor struct RecordingSharePresentation: Identifiable {
    let id: MeetingSessionID
    let flow: RecordingShareFlow?

    init(session: MeetingSession, account: AccountSessionService, store: any MeetingSessionStoring,
         privacy: PichiTranscriptPrivacyService? = nil,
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
            prepare: { content, downloadAllowed in
                let reading = content.audio ? MeetingAudioReading(scope.sessionID) : nil
                defer { withExtendedLifetime(reading) {} }
                let fresh = try await source()
                let protection = content.transcript && fresh.needsProtection
                    ? try RecordingShareProtection.local(shared: privacy) : nil
                return try await fresh.prepare(content, profile: profile, protection: protection, downloadAllowed: downloadAllowed)
            },
            verify: { preview in
                let fresh = try await source()
                guard fresh.session.updatedAt == preview.export.revision,
                      await preview.selection.allowed(by: fresh.options()) else { throw RecordingShare.Failure.changed }
                try await fresh.verifyText(of: preview.export)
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

    var needsProtection: Bool { session.piiRedactionEnabled != true }

    @concurrent func verifyText(of prepared: RecordingShare.Export) async throws {
        guard let text = prepared.transcript else { return }
        if let fingerprint = prepared.sourceFingerprint {
            // Revalidate the input, never re-run inference or replace reviewed bytes on retry.
            guard needsProtection, try PichiProtectedPublicationSource.localFingerprint(for: session) == fingerprint
            else { throw RecordingShare.Failure.changed }
        } else {
            guard !needsProtection, try await MeetingTranscriptExporter.protectedTranscriptJSONForSharing(for: session) == text
            else { throw RecordingShare.Failure.changed }
        }
    }

    @concurrent func options() async -> RecordingShare.Content {
        guard RecordingSharePresentation.ready(session), !session.needsTranscript else { return .init() }
        let alreadyProtected = MeetingTranscriptExporter.canExportProtectedTranscript(session)
            && session.transcriptSegments.allSatisfy { $0.heardText?.isEmpty != false }
        let transcript = (needsProtection || alreadyProtected)
            && session.transcriptSegments.contains { !$0.isEcho && !$0.text.isEmpty }
        let audio = session.savesAudio && MeetingAudioExporter.isAvailable(session)
        return .init(transcript: transcript, audio: audio, video: audio && (try? window()) != nil)
    }

    @concurrent func prepare(
        _ selection: RecordingShare.Content, profile: PrivateProfileSnapshot,
        protection: RecordingShareProtection? = nil, downloadAllowed: Bool = false
    ) async throws -> RecordingShare.Export {
        @Sendable func validate() throws {
            try Task.checkCancellation()
            guard PrivateProfileStorage.acceptsNewWork, PrivateProfileStorage.isReadable(profile),
                  session.profileOwnership?.matches(profile) == true else { throw RecordingShare.Failure.access }
        }
        try validate()
        guard await selection.allowed(by: options()) else { throw RecordingShare.Failure.changed }
        var text: Data?
        var fingerprint: String?
        if selection.transcript {
            if needsProtection {
                guard let protection else { throw RecordingShare.Failure.privacy }
                fingerprint = try PichiProtectedPublicationSource.localFingerprint(for: session)
                text = try await protection.export(session, downloadAllowed: downloadAllowed)
            } else {
                text = try await MeetingTranscriptExporter.protectedTranscriptJSONForSharing(for: session)
            }
        }
        try validate()
        guard selection.audio else {
            return .init(revision: session.updatedAt, transcript: text, files: nil, mediaURL: nil, sourceFingerprint: fingerprint)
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
        return .init(
            revision: session.updatedAt,
            transcript: text,
            files: files,
            mediaURL: media,
            windowClosedAt: selectedWindow?.0.windowClosedAt,
            sourceFingerprint: fingerprint
        )
    }
}

/// A manual export can protect a copy of an ordinary recording. The persisted
/// capture, its privacy status and automatic publication admission never change.
nonisolated struct RecordingShareProtection: Sendable {
    let redactor: any TranscriptTextRedacting
    let loadInstalled: @Sendable () async throws -> Bool
    let release: @Sendable () async -> Void

    @MainActor static func local(shared: PichiTranscriptPrivacyService?) throws -> Self {
        let service = shared ?? PichiTranscriptPrivacyService()
        let redactor: any TranscriptTextRedacting
        do {
            redactor = try SettingsStore.shared.transcriptPrivacyRedactor(wrapping: service)
        } catch { throw RecordingShare.Failure.privacy }
        return Self(
            redactor: redactor,
            loadInstalled: { try await installedOnly(service) },
            release: {
                // The mobile service is shared with capture and managed by its residency owner.
                if shared == nil { try? await service.unload() }
            }
        )
    }

    /// prepareForMeeting() can install a missing or damaged artifact. Until
    /// the owner requests that separately, only use the installed-only loader.
    static func installedOnly(_ service: PichiTranscriptPrivacyService) async throws -> Bool {
        if await service.isReady { return true }
        do {
            _ = try await service.prepareInstalledForIdle()
            return await service.isReady
        } catch {
            try Task.checkCancellation()
            if error is CancellationError { throw error }
            return false
        }
    }

    func export(_ source: MeetingSession, downloadAllowed: Bool) async throws -> Data {
        do {
            try Task.checkCancellation()
            if downloadAllowed {
                try await redactor.prepareForMeeting()
            } else {
                guard try await loadInstalled() else { throw RecordingShare.Failure.needsModel }
            }
            try Task.checkCancellation()
            var copy = try await MeetingTranscriptPrivacyPolicy.redactedCopy(session: source, using: redactor)
            try Task.checkCancellation()
            guard copy.transcriptSegments.allSatisfy({ $0.originalText == nil && $0.heardText?.isEmpty != false })
            else { throw RecordingShare.Failure.privacy }
            // This flag describes only the successfully transformed in-memory copy.
            copy.piiRedactionEnabled = true
            let data = try await MeetingTranscriptExporter.protectedTranscriptJSONForSharing(for: copy)
            await release()
            return data
        } catch {
            await release()
            try Task.checkCancellation()
            if error is CancellationError { throw CancellationError() }
            if case RecordingShare.Failure.needsModel = error { throw RecordingShare.Failure.needsModel }
            throw RecordingShare.Failure.privacy
        }
    }
}
