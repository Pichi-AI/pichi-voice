import Foundation

extension PichiPublicationOutboxTests {
    /// Real facade, admissions, encrypted stores and retry/cleanup state. The server,
    /// deletion owner and account are synthetic; no model, Keychain, socket or UI runs.
    static func checkAutomaticCloudPublication(root: URL, draftsOnly: Bool = false) async throws -> Int {
        let manager = FileManager.default
        try manager.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let previous = PrivateProfileStorage.current
        defer { PrivateProfileStorage.select(previous) }
        PrivateProfileStorage.select(try PrivateProfileStorage.proposed(context: nil, generation: UUID(), legacyRootDirectory: root))
        // iPhone and iPad save drafts and must show what is shared before anything is sent.
        let disclosure: Int? = draftsOnly ? 2 : nil
        var checks = 0
        var lastCheckpoint = "setup"
        defer { FileHandle.standardError.write(Data("Automatic fixture last checkpoint: \(lastCheckpoint)\n".utf8)) }
        func check(_ condition: Bool, _ message: String) {
            precondition(condition, message); checks += 1; lastCheckpoint = message
        }
        func wait(_ condition: @MainActor () async throws -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(12))
            while !(try await condition()) {
                guard ContinuousClock.now < deadline else { throw AutomaticFixtureFailure.timeout }
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        let configuration = LegacyAccountConfiguration(apiBaseURL: URL(string: "https://automatic.example")!, bundleIdentifier: "ai.synthetic.voice")
        let transport = AutomaticFixtureTransport(configuration: configuration)
        let profiles = PrivateProfileService()
        var capturing = false
        try profiles.configure(isBusy: { false }, isCapturing: { capturing }, prepare: {}, activate: { _ in })
        let account = AccountSessionService(configuration: nil, browser: AutomaticFixtureBrowser(),
            transport: AutomaticFixtureOIDC(), credentials: AutomaticFixtureCredentials(),
            lifecycle: profiles, legacyConfiguration: configuration, legacyTransport: transport,
            legacyCredentials: draftsOnly ? AutomaticStoredSession() : nil)
        let sharedGuestCipher = try MeetingRecordingCipher(profileID: "guest", key: Data(repeating: 0xA7, count: 32))
        func makeMeetings() -> PrivateProfileMeetingStore {
            .init(sharedGuestCipherProvider: { sharedGuestCipher })
        }
        var meetings = makeMeetings()
        let cleanup = AutomaticCleanupOwner(store: meetings)
        let keyOwner = AutomaticCipherOwner()
        func makeService(_ store: PrivateProfileMeetingStore) -> PichiCloudPublicationService {
            .init(account: account, meetings: store, profiles: profiles, savesDraftsOnly: draftsOnly, requiredSharingDisclosure: disclosure,
                recordingCipher: { try await keyOwner.load($0) },
                localEncryptionRequested: { _ in keyOwner.localEncryptionEnabled },
                deleteAcceptedRecording: { try await cleanup.delete($0, owner: $1, expectedSourceSHA256: $2) })
        }
        var service = makeService(meetings)
        try await service.install()
        try await service.restoreEncryptedLocalStorage()
        check(keyOwner.loads == 0, "Cold startup with no ciphertext does not manufacture a local key")
        let guest = PrivateProfileStorage.current
        let ordinary = try await service.prepareCapturePersistencePolicy()
        check(ordinary == .init() && keyOwner.loads == 0, "Default guest recording does not create a local key or grant delivery")
        keyOwner.localEncryptionEnabled = true
        keyOwner.holdNextLoad = true
        let startingGuest = Task { try await service.prepareCapturePersistencePolicy() }
        try await wait { keyOwner.isHolding }
        keyOwner.localEncryptionEnabled = false
        keyOwner.releaseLoad()
        let guestPolicy = try await startingGuest.value
        check(guestPolicy.requiresEncryptedPersistence,
              "Changing the checkbox during key preflight cannot downgrade the admitted security snapshot")
        keyOwner.localEncryptionEnabled = true
        check(guestPolicy.requiresEncryptedPersistence && !guestPolicy.requiresPIIRedaction,
              "Guest-local encryption is independent of account consent and PII cleanup")
        var guestConfiguration = MeetingCaptureConfiguration(mode: .inRoom, title: "Guest confidential Ёё",
            microphone: .init(captureDeviceID: "synthetic", displayName: "Synthetic"))
        guestConfiguration.audioStorageMode = .memoryOnly; guestConfiguration.requiresEncryptedPersistence = true
        var guestSource = MeetingSession(configuration: guestConfiguration,
            timebase: .init(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil))
        guestSource.profileOwnership = try await meetings.captureOwnership(for: guestSource.id, configuration: guestConfiguration)
        try await meetings.create(guestSource)
        let guestFile = guest.rootDirectory.appendingPathComponent("Meetings/" + guestSource.id.uuidString + "/session.json")
        let guestBytes = try Data(contentsOf: guestFile)
        check(MeetingRecordingCipher.isEncryptedEnvelope(guestBytes)
            && guestBytes.range(of: Data("Guest confidential".utf8)) == nil, "Guest transcript/title reaches disk only as authenticated ciphertext")
        check(try await meetings.loadTranscript(id: guestSource.id)?.isLocalContentConcealed == false,
              "Guest encryption protects stored bytes while keeping device-owned guest history readable")
        check(!manager.fileExists(atPath: guest.rootDirectory.appendingPathComponent("CloudPublication").path),
              "Guest encryption creates no account queue, receipt or upload consent")
        await service.shutdown(); meetings = makeMeetings(); cleanup.store = meetings
        service = makeService(meetings); try await service.install()
        do { _ = try await meetings.loadTranscript(id: guestSource.id); check(false, "A missing guest key cannot decode stored ciphertext") }
        catch MeetingRecordingCipher.Failure.unavailableKey { check(true, "Relaunch never treats existing ciphertext as plaintext without its key") }
        keyOwner.holdNextLoad = true
        let racingGuest = Task { try await service.prepareCapturePersistencePolicy() }
        try await wait { keyOwner.isHolding }
        let otherGuest = try PrivateProfileStorage.proposed(context: nil, generation: UUID(),
            legacyRootDirectory: root.appendingPathComponent("other-generation"))
        PrivateProfileStorage.select(otherGuest)
        keyOwner.releaseLoad()
        do { _ = try await racingGuest.value; check(false, "A changed profile cannot commit the earlier key admission") }
        catch AccountError.staleOperation { check(true, "Profile/generation replacement cancels encryption preflight without plaintext fallback") }
        check(!manager.fileExists(atPath: otherGuest.rootDirectory.appendingPathComponent("Meetings").path),
              "The stale preflight writes no manifest into the replacement profile")
        PrivateProfileStorage.select(guest)
        keyOwner.locked = true
        do { try await service.restoreEncryptedLocalStorage(); check(false, "Locked guest keys cannot restore ciphertext after relaunch") }
        catch is ProtectedDataAccessError { check(true, "Locked guest key failure never falls back to plaintext") }
        keyOwner.locked = false; keyOwner.missing = true
        do { try await service.restoreEncryptedLocalStorage(); check(false, "A missing retained guest key cannot be replaced") }
        catch MeetingRecordingCipher.Failure.unavailableKey {
            check((try Data(contentsOf: guestFile)) == guestBytes, "Key loss preserves ciphertext without a replacement key or plaintext write")
        }
        keyOwner.missing = false; try await service.restoreEncryptedLocalStorage()
        check(try await meetings.loadTranscript(id: guestSource.id)?.title == guestSource.title,
              "An unlocked cold guest restores its original key before any new capture is prepared")
        keyOwner.localEncryptionEnabled = false
        let disabledGuest = try await service.prepareCapturePersistencePolicy()
        let retainedGuestBytes = try Data(contentsOf: guestFile)
        check(disabledGuest == .init() && retainedGuestBytes == guestBytes,
              "Changing future encryption policy does not rewrite or decrypt existing history")
        await service.shutdown(); meetings = makeMeetings(); cleanup.store = meetings
        service = makeService(meetings); try await service.install()
        keyOwner.localEncryptionEnabled = true; keyOwner.holdNextLoad = true
        let guestBeforeLogin = Task { try await service.prepareCapturePersistencePolicy() }
        try await wait { keyOwner.isHolding }
        await transport.setWorkspaceAvailable(false)
        let signingIn = Task { await account.signIn(email: "a@synthetic.example", password: "synthetic-only") }
        try await wait { profiles.isTransitioning }
        keyOwner.releaseLoad()
        do { _ = try await guestBeforeLogin.value; check(false, "Login cannot complete an older guest key admission") }
        catch is CancellationError { check(true, "The real profile transition cancels and joins its pending guest encryption preflight") }
        catch AccountError.staleOperation { check(true, "The committed owner fence rejects the older guest preflight") }
        await signingIn.value
        keyOwner.localEncryptionEnabled = false; keyOwner.loads = 0
        check(try await service.prepareAutomaticCapture() == false && keyOwner.loads == 0,
              "Signed-in accounts without an available workspace keep ordinary local recording available")
        let sharedEncryptedGuest = try await meetings.loadTranscript(id: guestSource.id)
        check(sharedEncryptedGuest?.title == guestSource.title
            && sharedEncryptedGuest?.profileOwnership?.matches(guest) == true
            && sharedEncryptedGuest?.requiresEncryptedPersistence == true
            && sharedEncryptedGuest?.isLocalContentConcealed == false,
              "An account can view device guest history through its original guest key without downgrading stored encryption")
        check(try Data(contentsOf: guestFile) == guestBytes,
              "An account read neither copies nor rewrites the shared encrypted guest source")
        do { try await service.refresh(); check(false, "An unselected publication workspace remains an explicit configuration error") }
        catch AccountError.workspaceUnavailable { check(true, "Workspace configuration failure is typed without constructing storage") }
        let unselectedRoot = PrivateProfileStorage.current.rootDirectory
        check(service.snapshot.availability == .unconfigured
            && !manager.fileExists(atPath: unselectedRoot.appendingPathComponent("CloudPublication").path),
              "An unselected workspace cannot construct an invalid outbox or consent directory")
        await account.retireLegacySession()
        check(profiles.isPrivateDataVisible && PrivateProfileStorage.current.isGuest && account.presentationError == nil,
              "A no-workspace account retires through the existing profile lifecycle without a hidden cleanup failure")
        check(try await service.prepareCapturePersistencePolicy() == .init(),
              "A committed logout reopens ordinary guest capture instead of retaining the old closing latch")
        await transport.setWorkspaceAvailable(true)
        await account.signIn(email: "a@synthetic.example", password: "synthetic-only")
        check(account.context?.organizationID == "17" && account.context?.workspaceID == "9",
              "Fresh sign-in selects the first verified workspace without granting automatic publication")
        check(try await service.prepareAutomaticCapture() == false, "Automatic capture is off before explicit future consent")
        try await service.setDeleteLocalAfterAcceptance(true)
        check(keyOwner.loads == 0, "Reading disabled policy or changing retention does not create an encryption key")
        if let disclosure {
            let requestsBefore = await transport.requestCount()
            for accepted in [nil, disclosure - 1] {
                do {
                    try await service.setCloudSyncEnabled(true, acceptedDisclosure: accepted)
                    check(false, "Sending cannot be turned on without agreement to the current disclosure")
                } catch PichiCloudPublicationControlFailure.sharingDisclosureRequired {
                    check(true, "A missing or older agreement is refused before any setting changes")
                }
            }
            try await service.refresh()
            let refusedCapture = try await service.prepareAutomaticCapture()
            check(!service.snapshot.cloudSyncEnabled && !service.snapshot.needsSharingReview && !refusedCapture,
                  "A refused agreement leaves new recordings on the device")
            // The same private record as an app version that turned sending on without a disclosure.
            let owner = PrivateProfileStorage.current
            let consentDirectory = owner.directory("CloudPublication").appendingPathComponent("Consent", isDirectory: true)
            try await PichiPublicationConsentStore(directory: consentDirectory, destination: .legacy(configuration))
                .setCloudSyncEnabled(true, for: account.context!)
            try await service.refresh()
            let olderCapture = try await service.prepareAutomaticCapture()
            let requestsAfter = await transport.requestCount()
            check(!service.snapshot.cloudSyncEnabled && service.snapshot.needsSharingReview && !olderCapture,
                  "An older setting stays off and asks for a review instead of sending silently")
            check(requestsAfter == requestsBefore, "Nothing contacts the server before the agreement")
            try await service.setDeleteLocalAfterAcceptance(true)
            check(service.snapshot.needsSharingReview, "Another privacy choice does not hide the pending review")
        }
        keyOwner.locked = true
        do { try await service.setCloudSyncEnabled(true, acceptedDisclosure: disclosure); check(false, "A locked keystore cannot admit automatic capture") }
        catch is ProtectedDataAccessError {
            check(service.snapshot.availability == .protectedDataUnavailable && keyOwner.loads == 0,
                  "Device lock preserves explicit consent as an automatic unlock wait, without a replacement key")
        }
        keyOwner.locked = false
        await service.notifyServerAvailabilityChanged()
        check(try await service.prepareAutomaticCapture(), "Automatic admission resumes after unlock and preflights its cipher and queue")
        check(!service.snapshot.needsSharingReview, "The agreement completes the review")
        let profile = PrivateProfileStorage.current
        let cipher = try MeetingRecordingCipher(profileID: profile.id, key: Data(repeating: 0xA7, count: 32))
        func box() -> PichiPublicationOutboxStore { .init(profile: profile, destination: .legacy(configuration), cipher: cipher) }
        // Inspect atomic snapshots without opening a second live outbox actor: a new
        // actor intentionally performs crash recovery and must not race the active owner.
        func record(_ id: UUID) throws -> PichiPublicationOutboxRecord? {
            for leaf in ["settled", "pending"] {
                let file = profile.rootDirectory.appendingPathComponent("CloudPublication/OutboxV1/" + leaf + "/" + id.uuidString.lowercased() + ".json")
                guard manager.fileExists(atPath: file.path) else { continue }
                let bytes: Data
                do { bytes = try Data(contentsOf: file) }
                catch CocoaError.fileReadNoSuchFile { continue }
                let json = MeetingRecordingCipher.isEncryptedEnvelope(bytes)
                    ? try cipher.open(bytes, sessionID: id, artifactKind: .publicationOutbox, maximumPlaintextBytes: 1_048_576) : bytes
                return try JSONDecoder().decode(PichiPublicationOutboxRecord.self, from: json)
            }
            return nil
        }
        let guestUnderAccount = try await meetings.loadTranscript(id: guestSource.id)
        let queuedGuest = try record(guestSource.id)
        check(guestUnderAccount?.profileOwnership?.matches(guest) == true && queuedGuest == nil,
              "Enabling account delivery leaves shared guest ciphertext guest-owned and outside the account queue")
        let beforeGuestSend = await transport.postCount()
        do { try await service.send(guestSource.id); check(false, "Shared encrypted guest history cannot inherit automatic account consent") }
        catch let error as PichiPublicationOutboxFailure { check(error == .notAdmitted, "Encrypted guest history has no account recording-time admission") }
        let afterGuestSend = await transport.postCount()
        let refusedGuestBytes = try Data(contentsOf: guestFile)
        check(afterGuestSend == beforeGuestSend && refusedGuestBytes == guestBytes,
              "Refusing guest publication preserves its ciphertext and performs no upload")

        func createSource() async throws -> MeetingSession {
            var configuration = MeetingCaptureConfiguration(mode: .inRoom, title: "Synthetic automatic Ёё", languageCode: "ru",
                microphone: .init(captureDeviceID: "synthetic", displayName: "Synthetic"), timestampDefaultTitle: true)
            configuration.audioStorageMode = .memoryOnly; configuration.piiRedactionEnabled = true
            configuration.requiresEncryptedPersistence = true
            let timebase = MeetingTimebaseMetadata(startedHostTime: 0, machTimebaseNumerator: 1,
                machTimebaseDenominator: 1, firstPresentationTime: nil)
            var session = MeetingSession(configuration: configuration,
                startedAt: Date(timeIntervalSince1970: 1_700_000_000), timebase: timebase)
            session.state = .recording; session.audioStorageMode = .memoryOnly; session.piiRedactionEnabled = true
            session.profileOwnership = try await meetings.captureOwnership(for: session.id, configuration: configuration)
            let track = UUID(), speaker = UUID()
            session.audioTracks = [.init(id: track, kind: .microphone, sourceIdentifier: "synthetic", sourceDisplayName: "Synthetic",
                format: nil, timebase: timebase, health: .waiting, chunks: [])]
            try await meetings.create(session)
            session.state = .completed; session.endedAt = session.startedAt.addingTimeInterval(5); session.transcriptIsComplete = true
            session.speakers = [.init(id: speaker, displayName: "Unidentified participant", diarizationClusterID: nil,
                trackKind: .microphone, isLocalUser: false, identityCandidates: [])]
            session.transcriptSegments = [.init(id: UUID(), start: .init(value: 0, timescale: 1), end: .init(value: 5, timescale: 1),
                sourceTrackID: track, speakerID: speaker, text: "Synthetic protected [PERSON].", revision: 0,
                status: .final, overlap: .none, completeness: .complete, attributionState: .assigned)]
            try await meetings.save(session)
            return session
        }
        if draftsOnly {
            try await service.setDeleteLocalAfterAcceptance(false)
            let source = try await createSource()
            try await wait { try record(source.id)?.receipt?.analysisState == .draft }
            let accepted = try record(source.id)
            check(accepted?.mobileDraft == true && accepted?.receipt?.billingState == nil,
                  "A capture-time free draft receives a receipt without an analysis or billing binding")
            check(try await meetings.loadTranscript(id: source.id) != nil, "Draft acceptance respects local retention")
            do { try await service.reconcile(source.id); check(false, "A draft must not fetch the paid report") }
            catch PichiPublicationOutboxFailure.notAdmitted {}
            try await service.send(source.id)
            check(await transport.requestPaths == ["/api/recordings/transcript-drafts"], "A saved draft never accesses a paid endpoint")
            // Recording on the device needs no server answer, but keeps its encryption and cleanup rules.
            await transport.setOffline(true)
            let offline = try await createSource()
            try await wait { try record(offline.id)?.state == .retryScheduled }
            await transport.setOffline(false); await transport.holdValidationCalls(1)
            let checking = Task { await service.notifySceneActive(true) }
            try await wait { await transport.heldValidationCount() == 1 }
            let whileChecking = try await service.prepareCapturePersistencePolicy()
            check(whileChecking.requiresEncryptedPersistence && whileChecking.requiresPIIRedaction,
                  "A recording can start while the server is being asked about the session again")
            await transport.releaseValidationCall(0); await checking.value
            try await wait { try record(offline.id)?.receipt != nil }
            await transport.setSessionEnded(true)
            _ = try await createSource()
            try await wait { account.state == .reauthenticationRequired }
            let afterEnd = try await service.prepareCapturePersistencePolicy()
            check(afterEnd.requiresEncryptedPersistence && afterEnd.requiresPIIRedaction,
                  "A recording can start after the server ended the session")
            let postsBeforeEndedCapture = await transport.postCount()
            let endedSource = try await createSource()
            let savedAfterEnd = try await meetings.loadTranscript(id: endedSource.id)
            let postsAfterEndedCapture = await transport.postCount()
            check(savedAfterEnd != nil && postsAfterEndedCapture == postsBeforeEndedCapture,
                  "It is kept on the device and nothing is sent without a session")
            await transport.setSessionEnded(false)
            await account.signIn(email: "a@synthetic.example", password: "synthetic-only")
            try await service.activateCurrentProfile()
            try await wait { try record(endedSource.id)?.receipt != nil }
            check(true, "The same person's next sign-in delivers it")
            // As at launch: the saved profile is open, its key is not read yet, the server is still to be asked.
            func reopenWithoutServer() async throws {
                await transport.setOffline(true)
                let undelivered = try await createSource()
                try await wait { try record(undelivered.id)?.state == .retryScheduled }
                await service.shutdown(); meetings = makeMeetings(); cleanup.store = meetings
                service = makeService(meetings); try await service.install()
                check(account.isAwaitingLegacyServerValidation, "The saved profile still owes a server check")
            }
            try await reopenWithoutServer()
            await transport.setOffline(false); await transport.holdValidationCalls(1)
            keyOwner.holdNextLoad = true
            let opening = Task { await service.openEncryptedLocalStorage() }
            try await wait { keyOwner.isHolding }
            let waking = Task { await service.notifySceneActive(true) }
            try await wait { await transport.heldValidationCount() == 1 }
            check(account.isCheckingAdmittedAccount, "The wake checks the open account in place")
            keyOwner.releaseLoad()
            let didOpen = await opening.value
            check(didOpen && PrivateProfileStorage.acceptsNewWork,
                  "Becoming active asks the server without cancelling the recording key of the open profile")
            let recordingOwner = PrivateProfileStorage.current
            capturing = true
            await transport.setSessionEnded(true)
            await transport.releaseValidationCall(0); await waking.value
            check(account.state == .reauthenticationRequired && profiles.isPrivateDataVisible
                && PrivateProfileStorage.current == recordingOwner, "A refused check does not hide a running recording")
            check(try await service.prepareCapturePersistencePolicy().requiresEncryptedPersistence,
                  "Its profile keeps protecting recordings after the session ended")
            capturing = false
            await transport.setSessionEnded(false)
            await account.signIn(email: "a@synthetic.example", password: "synthetic-only")
            try await service.activateCurrentProfile()
            try await reopenWithoutServer()
            let refusedOwner = PrivateProfileStorage.current
            keyOwner.holdNextLoad = true
            let openingRefused = Task { await service.openEncryptedLocalStorage() }
            try await wait { keyOwner.isHolding }
            await transport.setSessionEnded(true); await transport.setOffline(false)
            let refusing = Task { await service.notifyServerAvailabilityChanged() }
            try await wait { profiles.isTransitioning }
            keyOwner.releaseLoad()
            await refusing.value
            let didOpenGuest = await openingRefused.value
            let signedOut = PrivateProfileStorage.current
            check(signedOut.isGuest && signedOut.generation == refusedOwner.generation && account.state == .reauthenticationRequired,
                  "A refused check leaves for the guest within the generation of the refused profile")
            check(didOpenGuest && PrivateProfileStorage.acceptsNewWork,
                  "The profile change repeats the key restore for the guest instead of locking the app")
            check(try await service.prepareCapturePersistencePolicy() == .init(), "The guest can record without a relaunch")
            // A caller replaced by the next profile must not close that profile; a missing key must.
            keyOwner.missing = true
            await service.shutdown(); meetings = makeMeetings(); cleanup.store = meetings
            service = makeService(meetings); try await service.install()
            keyOwner.holdNextLoad = true
            let replaced = Task { await service.openEncryptedLocalStorage() }
            try await wait { keyOwner.isHolding }
            replaced.cancel(); keyOwner.releaseLoad()
            let didReplacedOpen = await replaced.value
            check(!didReplacedOpen && PrivateProfileStorage.acceptsNewWork, "A cancelled restore leaves admission to its successor")
            let didOpenWithoutKey = await service.openEncryptedLocalStorage()
            check(!didOpenWithoutKey && !PrivateProfileStorage.acceptsNewWork, "A missing key keeps private content closed")
            await service.shutdown(); await account.shutdown()
            return checks
        }
        await transport.setOffline(true)
        let source = try await createSource()
        try await wait { try record(source.id)?.state == .retryScheduled }
        let manifest = profile.directory("Meetings").appendingPathComponent(source.id.uuidString + "/session.json")
        let queueFile = profile.rootDirectory.appendingPathComponent("CloudPublication/OutboxV1/pending/" + source.id.uuidString.lowercased() + ".json")
        check(MeetingRecordingCipher.isEncryptedEnvelope(try Data(contentsOf: manifest)), "Offline recording manifest is authenticated ciphertext")
        check(MeetingRecordingCipher.isEncryptedEnvelope(try Data(contentsOf: queueFile)), "Offline outbox is ciphertext from its first admission")
        check(await transport.postCount() == 0 && cleanup.calls == 0, "Offline server validation sends no source and deletes nothing")
        check(service.snapshot.automaticRecordingIDs.contains(source.id) && service.snapshot.deleteLocalAfterAcceptance,
              "Current account projection identifies automatic records and its future retention setting")
        var maintained = try await meetings.loadTranscript(id: source.id)!
        let acceptedLocalRevision = try PichiProtectedPublicationSource.localFingerprint(for: maintained)
        maintained.updatedAt = maintained.updatedAt.addingTimeInterval(90)
        maintained.retention.audioDeletedAt = maintained.endedAt
        maintained.retention.retainAudioUntil = nil
        try await meetings.save(maintained)
        check(try record(source.id)?.localSourceSHA256 == acceptedLocalRevision
            && PichiProtectedPublicationSource.localFingerprint(for: maintained) == acceptedLocalRevision,
              "Post-freeze audio retention and update-clock maintenance cannot strand accepted local cleanup")
        check(maintained.displayTitle(language: .english) != maintained.displayTitle(language: .russian),
              "The deletion fixture actually has presentation-dependent generated titles")
        var renamed = maintained; renamed.title += " user edit"; renamed.defaultTitleBase = nil
        check(try PichiProtectedPublicationSource.localFingerprint(for: renamed) != acceptedLocalRevision,
              "A real title edit remains newer user work despite normalized maintenance metadata")
        await transport.setOffline(false); await transport.loseNextResponse()
        await service.notifyServerAvailabilityChanged()
        try await wait {
            let count = await transport.postCount(), record = try record(source.id)
            return count == 1 && record?.state == .retryScheduled
        }
        await service.notifySceneActive(true)
        try await wait { try record(source.id)?.state == .acceptedCleanupPending }
        let replay = await transport.replaySummary(for: source.id)
        check(replay.posts == 2 && replay.rows == 1 && replay.identical, "Lost response repeats immutable bytes into one accepted source")
        let posted = try JSONSerialization.jsonObject(with: replay.body) as! [String: Any]
        check(posted["assessmentMode"] as? String == "account_context" && posted["userId"] == nil
            && posted["criteriaIds"] == nil && posted["analysisId"] == nil && posted["managerSpeakerId"] == nil,
              "Unknown speaker still uploads under server-owned context without inferred employee or forced criteria")
        check(try await meetings.loadTranscript(id: source.id) != nil, "A busy deletion owner retains the encrypted accepted source")
        let acceptedPendingBytes = try Data(contentsOf: queueFile)
        let postsBeforeRestart = await transport.postCount()
        await service.shutdown()
        meetings = makeMeetings(); cleanup.store = meetings
        service = makeService(meetings); try await service.install(); try await service.activateCurrentProfile()
        check(await transport.postCount() == postsBeforeRestart, "Restarting delivery with a durable receipt never re-enters POST")
        cleanup.busy = false; cleanup.locked = true
        await service.notifySceneActive(true)
        try await wait { service.snapshot.availability == .protectedDataUnavailable }
        check(try record(source.id)?.state == .acceptedCleanupPending, "Lock during local removal retains accepted cleanup state without another upload")
        cleanup.locked = false; cleanup.failAfterDeleteOnce = true
        await service.notifySceneActive(true)
        try await wait {
            let local = try await meetings.loadTranscript(id: source.id), record = try record(source.id)
            // The deletion itself ends the cleanup, also when its caller fails right after it.
            return local == nil && record?.sourcePurged == true
        }
        check(try record(source.id)?.receipt != nil, "Failure after source deletion keeps the receipt and no text")
        await service.notifySceneActive(true)
        try await wait { try record(source.id)?.sourcePurged == true }
        check(try await meetings.loadTranscript(id: source.id) == nil, "Existing owner deletion removes the local recording after accepted receipt")
        let compact = try record(source.id)!
        let compactFile = profile.rootDirectory.appendingPathComponent("CloudPublication/OutboxV1/settled/" + source.id.uuidString.lowercased() + ".json")
        let compactJSON = try cipher.open(Data(contentsOf: compactFile), sessionID: source.id,
            artifactKind: .publicationOutbox, maximumPlaintextBytes: 1_048_576)
        let compactObject = try JSONSerialization.jsonObject(with: compactJSON) as! [String: Any]
        check(compact.transcriptBytes == nil && compactObject["transcriptBytes"] == nil
            && !String(decoding: compactJSON, as: UTF8.self).contains("Synthetic protected"),
              "Settled receipt retains no transcript, title or participant names")
        await transport.finishAnalysis(for: source.id)
        try await service.reconcile(source.id)
        if case .accepted(let receipt) = try await service.status(for: source.id) {
            check(receipt.analysisState == .succeeded && receipt.accountContextPolicyCriteriaIDs == [],
                  "Purged source reconciles genuine no-criteria summary through its semantic fingerprint")
        } else { check(false, "Purged accepted source remains visible as receipt only") }
        check(await transport.postCount() == postsBeforeRestart, "Cleanup and later analysis status never repeat upload or billing")
        await service.pause(); await service.shutdown()
        // The paused service still owns local receipt cleanup. Join it before corrupting
        // durable snapshots for isolated cold-recovery and key-authentication probes.
        try acceptedPendingBytes.write(to: queueFile)
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: queueFile.path)
        let orphan = profile.rootDirectory.appendingPathComponent("CloudPublication/OutboxV1/.write-" + UUID().uuidString + ".tmp")
        try acceptedPendingBytes.write(to: orphan)
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: orphan.path)
        let cold = box()
        let recoveredPending = try await cold.pendingRecords()
        check(!manager.fileExists(atPath: orphan.path), "Recovery removes a validated orphan transaction copy containing accepted source ciphertext")
        check(recoveredPending.allSatisfy { $0.sessionID != source.id }
            && !manager.fileExists(atPath: queueFile.path), "Compacted settled receipt wins over an interrupted encrypted full pending copy")
        check(try PichiPublicationOutboxStore.hasEncryptedPersistenceData(in: profile), "Header-only preflight detects retained ciphertext before key loading")
        let withoutKey = PichiPublicationOutboxStore(profile: profile, destination: .legacy(configuration))
        do { _ = try await withoutKey.record(id: source.id); check(false, "Missing key must fail closed") }
        catch let failure as PichiPublicationOutboxFailure { check(failure == .unavailable, "Missing key cannot decode or silently replace queued data") }
        let ciphertext = try Data(contentsOf: compactFile)
        let wrong = try MeetingRecordingCipher(profileID: profile.id, key: Data(repeating: 0xA8, count: 32))
        do {
            _ = try await PichiPublicationOutboxStore(profile: profile, destination: .legacy(configuration), cipher: wrong).record(id: source.id)
            check(false, "Wrong key cannot decode a receipt")
        } catch let failure as PichiPublicationOutboxFailure { check(failure == .corruptRecord, "Authenticated envelope rejects a wrong key") }
        check(try Data(contentsOf: compactFile) == ciphertext, "Failed authentication preserves original ciphertext")
        try compactJSON.write(to: compactFile)
        do { _ = try await box().record(id: source.id); check(false, "Encrypted record cannot downgrade to plaintext") }
        catch let failure as PichiPublicationOutboxFailure { check(failure == .invalidStorage, "A known encrypted-mode record rejects plaintext fallback") }
        try ciphertext.write(to: compactFile)
        meetings = makeMeetings(); cleanup.store = meetings
        service = makeService(meetings); try await service.install()
        try await service.resume()

        await transport.setAccountThrottled(true, retryAfter: "0")
        let repeatedlyThrottled = try await createSource()
        for attempt in 1...6 {
            try await wait { try record(repeatedlyThrottled.id)?.state == .retryScheduled
                && record(repeatedlyThrottled.id)?.attemptCount == attempt }
            check(try record(repeatedlyThrottled.id)?.pauseReason == nil,
                  "Account validation throttling remains retryable instead of requiring authentication")
            if attempt < 6 { await service.notifySceneActive(true) }
        }
        let retainedThrottledSource = try await meetings.loadTranscript(id: repeatedlyThrottled.id)
        check(try record(repeatedlyThrottled.id)?.receipt == nil && retainedThrottledSource != nil,
              "Repeated temporary validation cannot erase the encrypted pending source")
        await transport.setAccountThrottled(false)
        await service.notifySceneActive(true)
        try await wait { try record(repeatedlyThrottled.id)?.sourcePurged == true }
        check(try record(repeatedlyThrottled.id)?.receipt != nil,
              "A successful foreground validation resumes the same source and receipt cleanup")
        await transport.setAccountThrottled(true, retryAfter: "2")
        let serverPaced = try await createSource()
        try await wait { try record(serverPaced.id)?.state == .retryScheduled }
        let serverFloor = try record(serverPaced.id)?.serverRetryNotBefore
        check(serverFloor != nil && (serverFloor?.timeIntervalSinceNow ?? 0) > 0,
              "Validation Retry-After is retained as a durable lower bound")
        await transport.setAccountThrottled(false)
        let postsBeforePacedWake = await transport.postCount()
        let validationsBeforePacedWake = await transport.validationGetCount()
        for _ in 0..<3 {
            await service.notifySceneActive(true)
            await service.notifyServerAvailabilityChanged()
        }
        check(await transport.validationGetCount() == validationsBeforePacedWake,
              "Repeated foreground and network wakes issue no validation GET before Retry-After")
        check(await transport.postCount() == postsBeforePacedWake,
              "A foreground wake cannot bypass the server's Retry-After lower bound")
        try await Task.sleep(for: .seconds(2.1))
        await service.notifySceneActive(true)
        try await wait { try record(serverPaced.id)?.sourcePurged == true }
        check(try record(serverPaced.id)?.receipt != nil, "Server-paced validation recovers after its lower bound")
        check(await transport.validationGetCount() > validationsBeforePacedWake,
              "The admitted validation GET resumes after its server deadline")

        // The recording is deleted while only its receipt is being read.
        cleanup.busy = true
        let receiptRead = try await createSource()
        try await wait { try record(receiptRead.id)?.receipt != nil }
        await transport.holdNextReceiptRequest()
        let reading = Task { try? await service.reconcile(receiptRead.id) }
        try await wait { await transport.isHolding() }
        try await meetings.delete(id: receiptRead.id, expectedOwnership: receiptRead.profileOwnership!)
        await transport.releaseResponse(); _ = await reading.value
        try await wait { try record(receiptRead.id)?.sourcePurged == true }
        check(try record(receiptRead.id)?.receipt != nil && record(receiptRead.id)?.transcriptBytes == nil,
              "A deletion during a receipt request leaves the receipt and removes the text")
        cleanup.busy = false

        // The recording is deleted at once, at whatever step its text is being prepared.
        var deletedAtOnce: Set<UUID> = []
        for pause in 0..<8 {
            let gone = try await createSource()
            deletedAtOnce.insert(gone.id)
            try await Task.sleep(for: .milliseconds(pause * 4))
            try? await meetings.delete(id: gone.id, expectedOwnership: gone.profileOwnership!)
            try await wait { try record(gone.id)?.transcriptBytes == nil }
            check(service.snapshot.cloudSyncEnabled && service.snapshot.availability != .storageUnavailable,
                  "A deletion during the preparation does not switch the uploads off")
        }

        await transport.holdNextResponse()
        let editedSource = try await createSource()
        try await wait { await transport.isHolding() }
        var edit = editedSource; edit.transcriptSegments[0].text = "New protected manual edit [PERSON]."
        try await meetings.save(edit)
        await transport.releaseResponse()
        try await wait { try record(editedSource.id)?.receiptPauseReason == .sourceConflict }
        check(try await meetings.loadTranscript(id: editedSource.id)?.transcriptSegments[0].text == edit.transcriptSegments[0].text,
              "Editing during upload preserves newer encrypted local work instead of deleting it")
        cleanup.editBeforeValidationOnce = true
        let lateEdited = try await createSource()
        try await wait { try record(lateEdited.id)?.receiptPauseReason == .sourceConflict }
        check(try await meetings.loadTranscript(id: lateEdited.id)?.transcriptSegments[0].text == "Late protected edit at deletion boundary [PERSON].",
              "The deletion owner receives the frozen digest and rejects work changed after publication preflight")
        cleanup.busy = true
        let acceptedBeforeOff = try await createSource()
        try await wait { try record(acceptedBeforeOff.id)?.state == .acceptedCleanupPending }
        let postedBeforeOff = await transport.postCount()
        try await service.setCloudSyncEnabled(false)
        cleanup.busy = false
        await service.notifySceneActive(true)
        try await wait { try record(acceptedBeforeOff.id)?.sourcePurged == true }
        let postedAfterOff = await transport.postCount()
        check(!service.snapshot.cloudSyncEnabled && postedAfterOff == postedBeforeOff,
              "Disabled publication still completes previously authorized local cleanup without another network upload")
        try await service.setDeleteLocalAfterAcceptance(false)
        try await service.setCloudSyncEnabled(true, acceptedDisclosure: disclosure)
        let acceptedWithRetentionOff = try await createSource()
        try await wait { try record(acceptedWithRetentionOff.id)?.state == .accepted }
        check(try await meetings.loadTranscript(id: acceptedWithRetentionOff.id) != nil,
              "A server receipt preserves local data while the current deletion checkbox is OFF")
        let postsBeforeRetentionOn = await transport.postCount()
        try await service.setCloudSyncEnabled(false)
        try await service.setDeleteLocalAfterAcceptance(true)
        try await wait { try record(acceptedWithRetentionOff.id)?.sourcePurged == true }
        check(await transport.postCount() == postsBeforeRetentionOn && !service.snapshot.cloudSyncEnabled,
              "Enabling current cleanup reconciles an older managed receipt even with new uploads disabled")
        try await service.setCloudSyncEnabled(true, acceptedDisclosure: disclosure)
        await transport.holdNextResponse()
        let admittedBeforeRetentionOff = try await createSource()
        try await wait { await transport.isHolding() }
        let turnOff = Task { try await service.setDeleteLocalAfterAcceptance(false) }
        try await wait { !service.snapshot.deleteLocalAfterAcceptance }
        await transport.releaseResponse()
        try await turnOff.value
        await service.notifySceneActive(true)
        try await wait { try record(admittedBeforeRetentionOff.id)?.state == .accepted }
        check(try await meetings.loadTranscript(id: admittedBeforeRetentionOff.id) != nil,
              "OFF joins in-flight work and prevents a frozen ON admission from deleting on its later receipt")
        let postsBeforeReenable = await transport.postCount()
        try await service.setDeleteLocalAfterAcceptance(true)
        try await wait { try record(admittedBeforeRetentionOff.id)?.sourcePurged == true }
        check(await transport.postCount() == postsBeforeReenable,
              "Re-enabling cleanup compacts the existing durable receipt without another POST")
        let knownAutomaticIDs = deletedAtOnce.union([source.id, editedSource.id, lateEdited.id, acceptedBeforeOff.id,
            acceptedWithRetentionOff.id, admittedBeforeRetentionOff.id, repeatedlyThrottled.id, serverPaced.id,
            receiptRead.id])
        var coherentProjection = true
        for _ in 0..<130 {
            _ = try await service.status(for: UUID())
            let visible = Set(service.snapshot.items.keys)
            coherentProjection = coherentProjection && service.snapshot.automaticRecordingIDs == knownAutomaticIDs.intersection(visible)
        }
        check(coherentProjection && service.snapshot.items.count <= 128,
              "Bounded status and automatic-mode projections stay coherent when old history rows are evicted")
        await account.logout(); await account.signIn(email: "b@synthetic.example", password: "synthetic-only")
        try await account.selectWorkspace(organizationID: "17", workspaceID: "9"); try await service.refresh()
        check(!service.snapshot.cloudSyncEnabled && !service.snapshot.deleteLocalAfterAcceptance
            && service.snapshot.automaticRecordingIDs.isEmpty, "Account B inherits no A delivery/retention policy or receipt projection")
        await service.shutdown(); await account.shutdown()
        return checks
    }

    /// The launch order of the app: open the saved profile, then ask the server, which refuses the
    /// session. The guest that follows starts and keeps a recording through the store the recorder uses.
    static func checkRefusedLaunch(root: URL) async throws -> Int {
        let previous = PrivateProfileStorage.current
        defer { PrivateProfileStorage.select(previous) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        PrivateProfileStorage.select(try PrivateProfileStorage.proposed(context: nil, generation: UUID(), legacyRootDirectory: root))
        var checks = 0
        func check(_ condition: Bool, _ message: String) { precondition(condition, message); checks += 1 }
        let configuration = LegacyAccountConfiguration(apiBaseURL: URL(string: "https://automatic.example")!, bundleIdentifier: "ai.synthetic.voice")
        let transport = AutomaticFixtureTransport(configuration: configuration)
        let credentials = AutomaticStoredSession(.init(schemaVersion: 1, configuration: configuration,
            cookie: try await transport.sessionCookie()!, snapshot: try await transport.account(), verifiedAt: Date(),
            organizationID: "17", workspaceID: "9"))
        let profiles = PrivateProfileService()
        try profiles.configure(isBusy: { false }, prepare: {}, activate: { _ in })
        let account = AccountSessionService(configuration: nil, browser: AutomaticFixtureBrowser(),
            transport: AutomaticFixtureOIDC(), credentials: AutomaticFixtureCredentials(), lifecycle: profiles,
            legacyConfiguration: configuration, legacyTransport: transport, legacyCredentials: credentials)
        let meetings = PrivateProfileMeetingStore()
        let service = PichiCloudPublicationService(account: account, meetings: meetings, profiles: profiles,
            recordingCipher: { try MeetingRecordingCipher(profileID: $0.id, key: Data(repeating: 0xA7, count: 32)) })
        try await service.install()

        await transport.setSessionEnded(true)
        await account.restore(deferringServerValidation: true)
        let opened = await service.openEncryptedLocalStorage()
        let saved = PrivateProfileStorage.current
        check(opened && !saved.isGuest && account.isAwaitingLegacyServerValidation, "The launch opens the saved profile before the server answers")
        await account.restoreAfterConnectivity()
        let guest = PrivateProfileStorage.current
        check(guest.isGuest && guest.generation == saved.generation && account.state == .reauthenticationRequired,
              "The refusal leaves for the guest within the same generation")

        let openedGuest = await service.openEncryptedLocalStorage()
        check(openedGuest, "The guest opens its private content")
        let policy = try await meetings.prepareCapturePersistencePolicy()
        var capture = MeetingCaptureConfiguration(mode: .inRoom, title: "Synthetic guest after refusal",
            microphone: .init(captureDeviceID: "synthetic", displayName: "Synthetic"))
        capture.requiresEncryptedPersistence = policy.requiresEncryptedPersistence
        let timebase = MeetingTimebaseMetadata(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil)
        var recording = MeetingSession(configuration: capture, timebase: timebase)
        recording.audioTracks = [.init(id: UUID(), kind: .microphone, sourceIdentifier: "synthetic", sourceDisplayName: "Synthetic",
            format: nil, timebase: timebase, health: .waiting, chunks: [])]
        recording.profileOwnership = try await meetings.captureOwnership(for: recording.id, configuration: capture)
        recording.state = .recording
        try await meetings.create(recording)
        let kept = try await meetings.loadTranscript(id: recording.id)
        check(kept?.state == .recording && kept?.profileOwnership?.matches(guest) == true,
              "The guest starts a recording in the same launch, and it belongs to the guest")
        await service.shutdown(); await account.shutdown()
        return checks
    }

    static func checkConnectivityRestorationRace(root: URL, restorationFinishesFirst: Bool = false,
        failure: ConnectivityRaceFailure = .stale, control: ConnectivityRaceControl = .none) async throws -> Int {
        let previous = PrivateProfileStorage.current
        defer { PrivateProfileStorage.select(previous) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        PrivateProfileStorage.select(try PrivateProfileStorage.proposed(context: nil, generation: UUID(), legacyRootDirectory: root))
        var checks = 0
        func check(_ condition: Bool, _ message: String) {
            precondition(condition, message); checks += 1
            FileHandle.standardError.write(Data("Connectivity race checkpoint: \(message)\n".utf8))
        }
        func wait(line: UInt = #line, _ condition: @MainActor () async throws -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(12))
            while !(try await condition()) {
                guard ContinuousClock.now < deadline else {
                    FileHandle.standardError.write(Data("Connectivity race timeout at line \(line) for \(failure.rawValue), early=\(restorationFinishesFirst), control=\(control)\n".utf8))
                    throw AutomaticFixtureFailure.timeout
                }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        let configuration = LegacyAccountConfiguration(apiBaseURL: URL(string: "https://automatic.example")!, bundleIdentifier: "ai.synthetic.voice")
        let transport = AutomaticFixtureTransport(configuration: configuration)
        let saved = LegacyAccountStoredSession(schemaVersion: 1, configuration: configuration,
            cookie: try await transport.sessionCookie()!, snapshot: try await transport.account(), verifiedAt: Date(),
            organizationID: "17", workspaceID: "9")
        let credentials = AutomaticStoredSession(saved)
        let profiles = PrivateProfileService()
        try profiles.configure(isBusy: { false }, prepare: {}, activate: { _ in })
        let account = AccountSessionService(configuration: nil, browser: AutomaticFixtureBrowser(),
            transport: AutomaticFixtureOIDC(), credentials: AutomaticFixtureCredentials(), lifecycle: profiles,
            legacyConfiguration: configuration, legacyTransport: transport, legacyCredentials: credentials)
        var meetings = PrivateProfileMeetingStore()
        func makeService() -> PichiCloudPublicationService {
            .init(account: account, meetings: meetings, profiles: profiles,
                recordingCipher: { try MeetingRecordingCipher(profileID: $0.id, key: Data(repeating: 0xA7, count: 32)) })
        }
        var service = makeService()
        try await service.install()
        await transport.setOffline(true)
        await account.restore()
        check(account.isAwaitingLegacyServerValidation, "The restored account starts with cached local admission while offline")
        try await service.setCloudSyncEnabled(true)
        var configurationForCapture = MeetingCaptureConfiguration(mode: .inRoom, title: "Synthetic connectivity race",
            microphone: .init(captureDeviceID: "synthetic", displayName: "Synthetic"))
        configurationForCapture.audioStorageMode = .memoryOnly
        configurationForCapture.requiresEncryptedPersistence = true
        configurationForCapture.piiRedactionEnabled = true
        let timebase = MeetingTimebaseMetadata(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil)
        var session = MeetingSession(configuration: configurationForCapture, startedAt: Date(timeIntervalSince1970: 1_700_000_000), timebase: timebase)
        session.profileOwnership = try await meetings.captureOwnership(for: session.id, configuration: configurationForCapture)
        let track = UUID()
        session.audioTracks = [.init(id: track, kind: .microphone, sourceIdentifier: "synthetic", sourceDisplayName: "Synthetic",
            format: nil, timebase: timebase, health: .waiting, chunks: [])]
        try await meetings.create(session)
        session.state = .completed; session.endedAt = session.startedAt.addingTimeInterval(1.5); session.transcriptIsComplete = true
        session.transcriptSegments = [.init(id: UUID(), start: .init(value: 0, timescale: 16_000), end: .init(value: 24_000, timescale: 16_000),
            sourceTrackID: track, speakerID: nil, text: "Synthetic restoration race [PERSON].", revision: 0,
            status: .final, overlap: .none, completeness: .complete, attributionState: .unassigned)]
        try await meetings.save(session)
        let profile = PrivateProfileStorage.current
        let cipher = try MeetingRecordingCipher(profileID: profile.id, key: Data(repeating: 0xA7, count: 32))
        func record() throws -> PichiPublicationOutboxRecord? {
            for leaf in ["settled", "pending"] {
                let file = profile.rootDirectory.appendingPathComponent("CloudPublication/OutboxV1/" + leaf + "/" + session.id.uuidString.lowercased() + ".json")
                guard FileManager.default.fileExists(atPath: file.path) else { continue }
                let bytes = try cipher.open(Data(contentsOf: file), sessionID: session.id, artifactKind: .publicationOutbox, maximumPlaintextBytes: 1_048_576)
                return try JSONDecoder().decode(PichiPublicationOutboxRecord.self, from: bytes)
            }
            return nil
        }
        try await wait { try record()?.state == .retryScheduled }
        let original = try record()!
        await service.shutdown()
        meetings = PrivateProfileMeetingStore()
        service = makeService(); try await service.install()
        await transport.setOffline(false)
        await transport.holdValidationCalls(failure.isHTTPResponse ? 1 : 2)
        if failure.isHTTPResponse { await transport.holdNextResponse(); await transport.failNextHTTP(failure == .http429 ? 429 : 503) }
        try await service.activateCurrentProfile()
        try await wait { await transport.heldValidationCount() == 1 }
        if failure.isHTTPResponse {
            await transport.releaseValidationCall(0)
            try await wait { await transport.isHolding() }
            // Successful request validation correctly clears the offline flag. A
            // separate unavailable protected request supplies a real restoration
            // reason while the first POST response remains held.
            await transport.setOffline(true)
            let probe = URLRequest(url: configuration.apiBaseURL.appendingPathComponent("api/recordings/1"))
            do {
                _ = try await account.performAuthorizedLegacyRequest(for: account.context!, request: probe)
                check(false, "The concurrent offline request cannot reach the server")
            } catch is LegacyAccountConnectivityFailure {}
            await transport.setOffline(false)
            check(account.isAwaitingLegacyServerValidation, "A second offline request requests validation without replacing the first request owner")
            await transport.addValidationHold()
        }
        let postsBeforeReplay = failure.isHTTPResponse ? 1 : 0
        let context = account.context!
        let restoring = Task { await account.restoreAfterConnectivity() }
        try await wait { await transport.heldValidationCount() == 2 }
        check(!account.isCurrent(context), "Concurrent connectivity validation temporarily closes network admission without replacing the local owner")
        let capturePolicy = try await service.prepareCapturePersistencePolicy()
        check(capturePolicy.requiresEncryptedPersistence && capturePolicy.requiresPIIRedaction,
              "A recording started during the server check keeps the protected delivery policy instead of being refused")
        check(try record()?.state == .sending && record()?.attemptCount == 2,
              "The retry is durably sending before its account validation collides with restoration")
        if restorationFinishesFirst {
            await transport.releaseValidationCall(1)
            await restoring.value
            check(account.isCurrent(context) && !account.isAwaitingLegacyServerValidation,
                  "Connectivity validation finishes before the held request reports its failure")
            await service.notifySceneActive(true)
            check(try record()?.state == .sending,
                  "The foreground activation has already observed sending before local retirement starts")
            check(await transport.postCount() == postsBeforeReplay, "The early foreground wake cannot duplicate the held request")
        }
        let controlling: Task<Void, Error>?
        switch control {
        case .none: controlling = nil
        case .pause:
            controlling = Task { await service.pause() }
            try await wait {
                if failure.isHTTPResponse { return await transport.responseWasCancelled() }
                return await transport.validationWasCancelled(0)
            }
        case .off:
            controlling = Task { try await service.setCloudSyncEnabled(false) }
            try await wait { service.snapshot.availability == .pausing }
        }
        if !failure.isHTTPResponse { await transport.failHeldValidation(0, as: failure) }
        let failedAt = Date()
        if failure.isHTTPResponse { await transport.releaseResponse() }
        else { await transport.releaseValidationCall(0) }
        try await wait { try record()?.state != .sending }
        try await controlling?.value
        let retired = try record()!
        if failure == .stale {
            check((retired.state == .paused && retired.pauseReason == .uncertainDelivery)
                || retired.state == .queued || retired.state == .accepted,
                  "A stale outcome remains retryable in either validation ordering")
        } else {
            check(retired.state == .retryScheduled || (control != .none && retired.pauseReason == .userRequested),
                  "A known connectivity or remote failure retains its retry classification during validation")
            check(retired.retryNotBefore != nil && retired.receipt == nil,
                  "Known failure retirement persists its lower bound without claiming acceptance")
        }
        if failure.hasServerDeadline {
            check(retired.serverRetryNotBefore != nil
                && retired.serverRetryNotBefore!.timeIntervalSince(failedAt) >= 3
                && retired.serverRetryNotBefore! <= Date().addingTimeInterval(3),
                  "The decoded remote Retry-After survives account validation and cancellation exactly once")
        }
        if !restorationFinishesFirst {
            check(await transport.postCount() == postsBeforeReplay, "Temporarily unavailable account admission sends no additional protected POST")
            await transport.releaseValidationCall(1)
            await restoring.value
            check(account.isCurrent(context) && !account.isAwaitingLegacyServerValidation,
                  "Validation restores the same current account without weakening its admission guard")
        }
        if control != .none {
            await service.notifySceneActive(true)
            let userPausedRecord = try record()
            check(await transport.postCount() == postsBeforeReplay && userPausedRecord?.pauseReason == .userRequested,
                  "A racing user pause or OFF stays paused across the post-retirement wake")
            if control == .off { try await service.setCloudSyncEnabled(true) }
            else { try await service.resume() }
        }
        if failure.hasServerDeadline {
            for _ in 0..<3 { await service.notifySceneActive(true) }
            let pacedRecord = try record()
            check(await transport.postCount() == postsBeforeReplay && pacedRecord?.attemptCount == 2,
                  "Repeated foreground wakes cannot import before the durable server deadline")
            let due = try record()!.serverRetryNotBefore!
            try await Task.sleep(for: .seconds(max(0, due.timeIntervalSinceNow) + 0.05))
        }
        await service.notifySceneActive(true)
        try await wait { try record()?.receipt != nil }
        check(try record()?.state == .accepted && record()?.attemptCount == 3,
              "A foreground wake resumes the same durable source and receives its matching receipt")
        check(await transport.postCount() == postsBeforeReplay + 1, "The interrupted authorization permits exactly one eventual import replay")
        if failure.isHTTPResponse {
            let replay = await transport.replaySummary(for: session.id)
            check(replay.rows == 1 && replay.identical, "Actual HTTP failures replay identical bytes into one server source")
        }
        let accepted = try record()!
        check(accepted.operationID == original.operationID && accepted.transcriptBytes == original.transcriptBytes
            && accepted.sourceSHA256 == original.sourceSHA256 && accepted.localSourceSHA256 == original.localSourceSHA256,
              "Both retirement orderings preserve the original operation, frozen bytes and deletion fingerprint")
        check(try await meetings.loadTranscript(id: session.id) != nil, "Receipt recovery preserves the encrypted local source with retention off")
        await service.shutdown(); await account.shutdown()
        return checks
    }
}

private actor AutomaticStoredSession: LegacyAccountSessionStoring {
    var saved: LegacyAccountStoredSession?
    init(_ saved: LegacyAccountStoredSession? = nil) { self.saved = saved }
    func load() -> LegacyAccountStoredSession? { saved }
    func save(_ value: LegacyAccountStoredSession) { saved = value }
    func clear() { saved = nil }
}

enum ConnectivityRaceFailure: String, CaseIterable, Sendable {
    case stale, network, remote429, remote503, http429, http503
    var hasServerDeadline: Bool { self == .remote429 || self == .remote503 || isHTTPResponse }
    var isHTTPResponse: Bool { self == .http429 || self == .http503 }
}
enum ConnectivityRaceControl: Sendable { case none, pause, off }

private enum AutomaticFixtureFailure: Error { case timeout, busy }
@MainActor private final class AutomaticCipherOwner {
    var locked = false; var missing = false; var loads = 0; var holdNextLoad = false
    var localEncryptionEnabled = false
    private(set) var isHolding = false
    private var loadGate: CheckedContinuation<Void, Never>?
    func releaseLoad() { loadGate?.resume(); loadGate = nil }
    func load(_ profile: PrivateProfileSnapshot) async throws -> MeetingRecordingCipher {
        if holdNextLoad {
            holdNextLoad = false; isHolding = true
            await withCheckedContinuation { loadGate = $0 }
            isHolding = false
        }
        try Task.checkCancellation()
        if locked { throw ProtectedDataAccessError.temporarilyUnavailable }
        if missing { throw MeetingRecordingCipher.Failure.unavailableKey }
        loads += 1
        return try MeetingRecordingCipher(profileID: profile.id, key: Data(repeating: 0xA7, count: 32))
    }
}
@MainActor private final class AutomaticCleanupOwner {
    var store: PrivateProfileMeetingStore; var busy = true; var calls = 0; var failAfterDeleteOnce = false; var locked = false; var editBeforeValidationOnce = false
    init(store: PrivateProfileMeetingStore) { self.store = store }
    func delete(_ id: UUID, owner: MeetingProfileOwnership, expectedSourceSHA256: String) async throws {
        try Task.checkCancellation()
        calls += 1
        if busy { throw AutomaticFixtureFailure.busy }
        if locked { throw ProtectedDataAccessError.temporarilyUnavailable }
        if editBeforeValidationOnce, var current = try await store.loadTranscript(id: id) {
            editBeforeValidationOnce = false
            current.transcriptSegments[0].text = "Late protected edit at deletion boundary [PERSON]."
            try await store.save(current)
        }
        if let current = try await store.loadTranscript(id: id) {
            guard try PichiProtectedPublicationSource.localFingerprint(for: current) == expectedSourceSHA256 else {
                throw PichiPublicationOutboxFailure.receiptConflict
            }
        }
        try await store.delete(id: id, expectedOwnership: owner)
        if failAfterDeleteOnce { failAfterDeleteOnce = false; throw AutomaticFixtureFailure.busy }
    }
}
@MainActor private final class AutomaticFixtureBrowser: AccountBrowserAuthenticating {
    func authenticate(url: URL, callbackScheme: String) async throws -> URL { throw AccountError.unconfigured }
    func cancel() {}
}
private actor AutomaticFixtureCredentials: AccountCredentialStoring {
    func load() async throws -> AccountGrant? { nil }
    func save(_ grant: AccountGrant) async throws { preconditionFailure("Legacy does not use OIDC grants") }
    func clear() async throws {}
}
private actor AutomaticFixtureOIDC: AccountTransporting {
    func authorizationURL(state: String, nonce: String, challenge: String) async throws -> URL { throw AccountError.unconfigured }
    func exchange(code: String, verifier: String, nonce: String) async throws -> AccountTokenResponse { throw AccountError.unconfigured }
    func refresh(_ grant: AccountGrant) async throws -> AccountTokenResponse { throw AccountError.unconfigured }
    func account(accessToken: String) async throws -> AccountSnapshot { throw AccountError.unconfigured }
    func revoke(refreshToken: String) async throws {}
}
private actor AutomaticFixtureTransport: LegacyAccountTransporting {
    private var heldValidations: [CheckedContinuation<Void, Never>?] = []
    private var validationsToHold = 0
    private var heldValidationFailures: [Int: ConnectivityRaceFailure] = [:]
    private var cancelledValidations = Set<Int>()
    let configuration: LegacyAccountConfiguration
    private var userID = "123", offline = false, loseNext = false, holdNext = false, holding = false
    private var accountThrottled = false
    private var workspaceAvailable = true
    private var sessionEnded = false
    private var validationGets = 0
    private var accountRetryAfter: String?
    private var nextHTTPFailure: Int?
    private var responseCancelled = false
    private var gate: CheckedContinuation<Void, Never>?
    private var rows: [String: [String: Any]] = [:]
    private var bodies: [String: [Data]] = [:]
    init(configuration: LegacyAccountConfiguration) { self.configuration = configuration }
    func login(email: String, password: String, captchaToken: String?) async throws -> AccountSnapshot {
        userID = email.hasPrefix("b@") ? "124" : "123"; return try await account()
    }
    func account() async throws -> AccountSnapshot {
        validationGets += 1
        if validationsToHold > 0 {
            validationsToHold -= 1
            let index = heldValidations.count
            await withTaskCancellationHandler {
                await withCheckedContinuation { heldValidations.append($0) }
            } onCancel: {
                Task { await self.markValidationCancelled(index) }
            }
            switch heldValidationFailures.removeValue(forKey: index) {
            case .stale: throw AccountError.staleOperation
            case .network: throw LegacyAccountConnectivityFailure.unavailable
            case .remote429: throw LegacyAccountConnectivityFailure.rateLimited(retryAfter: "3")
            case .remote503:
                throw PichiPublicationRemoteFailure(action: .boundedRetry, httpStatus: 503, code: .internalError, retryAfter: .seconds(3))
            case .http429, .http503, nil: break
            }
        }
        if offline { throw LegacyAccountConnectivityFailure.unavailable }
        if sessionEnded { throw AccountError.reauthenticationRequired }
        if accountThrottled { throw LegacyAccountConnectivityFailure.rateLimited(retryAfter: accountRetryAfter) }
        return .init(schemaVersion: 1, account: .init(id: userID, displayName: "Synthetic", email: nil),
            identity: .init(issuer: "", subject: "", legacyOrigin: configuration.apiBaseURL.absoluteString),
            organizations: [.init(id: "17", name: "Synthetic", workspaces: workspaceAvailable
                ? [.init(id: "9", name: "Synthetic", capabilities: ["recordings:import"])] : [])],
            activeOrganizationID: "17")
    }
    func setSessionEnded(_ ended: Bool) { sessionEnded = ended }
    func setWorkspaceAvailable(_ available: Bool) { workspaceAvailable = available }
    func switchOrganization(_ organizationID: String) async throws -> AccountSnapshot { try await account() }
    func logout() async throws {}
    func clearSession() async {}
    func shutdown() async {}
    func sessionCookie() async throws -> LegacyAccountCookie? {
        .init(value: "synthetic-restoration-cookie", receivedAt: Date().addingTimeInterval(-60), expiresAt: Date().addingTimeInterval(3_600))
    }
    func restoreSession(_ cookie: LegacyAccountCookie) async throws {}
    func holdValidationCalls(_ count: Int) { validationsToHold = count; heldValidations = [] }
    func heldValidationCount() -> Int { heldValidations.count }
    func addValidationHold() { validationsToHold += 1 }
    private func markValidationCancelled(_ index: Int) { cancelledValidations.insert(index) }
    func validationWasCancelled(_ index: Int) -> Bool { cancelledValidations.contains(index) }
    func releaseValidationCall(_ index: Int) { heldValidations[index]?.resume(); heldValidations[index] = nil }
    func failHeldValidation(_ index: Int, as failure: ConnectivityRaceFailure) { heldValidationFailures[index] = failure }
    func setOffline(_ value: Bool) { offline = value }
    func validationGetCount() -> Int { validationGets }
    func setAccountThrottled(_ value: Bool, retryAfter: String? = nil) {
        accountThrottled = value; accountRetryAfter = retryAfter
    }
    func failNextHTTP(_ status: Int) { nextHTTPFailure = status }
    func loseNextResponse() { loseNext = true }
    private var holdNextReceipt = false
    func holdNextReceiptRequest() { holdNextReceipt = true }
    func holdNextResponse() { holdNext = true; responseCancelled = false }
    private func markResponseCancelled() { responseCancelled = true }
    func responseWasCancelled() -> Bool { responseCancelled }
    func isHolding() -> Bool { holding }
    func releaseResponse() { holding = false; gate?.resume(); gate = nil }
    func postCount() -> Int { bodies.values.reduce(0) { $0 + $1.count } }
    func replaySummary(for id: UUID) -> (posts: Int, rows: Int, identical: Bool, body: Data) {
        let key = id.uuidString.lowercased(), list = bodies[id.uuidString.lowercased()] ?? []
        return (list.count, rows[key] == nil ? 0 : 1, Set(list).count == 1, list.first ?? Data())
    }
    func finishAnalysis(for id: UUID) {
        let key = id.uuidString.lowercased()
        rows[key]?["importBillingStatus"] = "not_required"; rows[key]?["summary"] = "Synthetic account-context summary"
        rows[key]?["evaluationResults"] = ["noCriteria": true, "evaluations": []]
    }
    private(set) var requestPaths: [String] = []
    func requestCount() -> Int { requestPaths.count }
    func perform(_ request: URLRequest) async throws -> LegacyAccountHTTPResponse {
        requestPaths.append(request.url!.path)
        if request.url!.path == "/api/recordings/transcript-drafts" {
            let posted = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
            guard Set(posted.keys) == ["workspaceId", "title", "transcriptImport"],
                  let source = posted["transcriptImport"] as? [String: Any],
                  let key = source["sessionID"] as? String else { throw AccountError.invalidAccount }
            let row: [String: Any] = ["id": 201, "workspaceId": posted["workspaceId"]!, "uploadedById": Int(userID)!,
                                      "sourceMeetingId": key.lowercased(), "transcriptImport": source]
            return .init(status: 201, body: try JSONSerialization.data(withJSONObject: row), retryAfter: nil)
        }
        if offline { throw LegacyAccountConnectivityFailure.unavailable }
        let row: [String: Any]
        if request.url!.path == "/api/recordings/transcript" {
            let body = request.httpBody!, posted = try JSONSerialization.jsonObject(with: body) as! [String: Any]
            let source = posted["transcriptImport"] as! [String: Any], key = (source["sessionID"] as! String).lowercased()
            bodies[key, default: []].append(body)
            if rows[key] == nil {
                var accepted = posted
                accepted["id"] = 100 + rows.count; accepted["uploadedById"] = Int(userID)!; accepted["userId"] = Int(userID)!
                accepted["managerSpeakerId"] = posted["managerSpeakerId"] ?? NSNull(); accepted["analysisId"] = NSNull()
                accepted["criteriaIds"] = []; accepted["assessmentPolicyCriteriaIds"] = []
                accepted["importSourceId"] = key; accepted["transcriptionStatus"] = "completed"
                accepted["evaluationResults"] = NSNull(); accepted["importBillingStatus"] = "uncertain"
                rows[key] = accepted
            }
            if holdNext {
                holdNext = false; holding = true
                await withTaskCancellationHandler {
                    await withCheckedContinuation { gate = $0 }
                } onCancel: { Task { await self.markResponseCancelled() } }
            }
            if let status = nextHTTPFailure {
                nextHTTPFailure = nil
                return .init(status: status, body: Data(), retryAfter: "3")
            }
            if loseNext { loseNext = false; throw LegacyAccountConnectivityFailure.unavailable }
            row = rows[key]!
        } else if request.url!.path.hasPrefix("/api/recordings/"),
                  let id = Int(request.url!.lastPathComponent), let existing = rows.values.first(where: { $0["id"] as? Int == id }) {
            if holdNextReceipt {
                holdNextReceipt = false; holding = true
                await withCheckedContinuation { gate = $0 }
            }
            row = existing
        } else { throw AccountError.invalidConfiguration }
        return .init(status: 200, body: try JSONSerialization.data(withJSONObject: row), retryAfter: nil)
    }
}
