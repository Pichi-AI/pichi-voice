@main struct PrivateProfileActivationSummaryTests {
    @MainActor static var checks = 0
    @MainActor static func check(_ value: Bool, _ message: String) {
        guard value else { fputs("FAIL: \(message)\n", stderr); exit(1) }
        checks += 1
    }
    @MainActor static func awaitEntry(_ gate: Gate) async {
        for _ in 0..<10_000 {
            if gate.entered { return }
            await Task.yield()
        }
        fputs("FAIL: The owned synthetic restoration did not reach its gate\n", stderr); exit(1)
    }
    @MainActor static func main() async throws {
        let original = PrivateProfileStorage.current
        defer { PrivateProfileStorage.select(original) }
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["PICHI_PROFILE_LIFECYCLE_ROOT"]!)
        let a = try PrivateProfileStorage.proposed(context: nil, generation: UUID(), legacyRootDirectory: root)
        let b = try PrivateProfileStorage.proposed(context: .init(identity: .init(issuer: "https://synthetic.invalid", subject: "B", internalUserID: "B"),
            organizationID: "org", workspaceID: "workspace", generation: UUID()), generation: UUID(), legacyRootDirectory: root)
        let only = ProcessInfo.processInfo.environment["PICHI_PROFILE_LIFECYCLE_ONLY"] ?? "all"
        if only != "summary" { await activation(a: a, b: b); await mobileActivation(a: a, b: b) }
        if only != "activation" { try summary(a: a, b: b) }
        print("PASS: \(checks) actual profile restoration and summary-entry admission checks")
    }

    @MainActor static func activation(a: PrivateProfileSnapshot, b: PrivateProfileSnapshot) async {
        PrivateProfileStorage.select(a)
        PrivateProfileStorage.closeAdmission()
        let closed = RestorationProbe()
        let starts = LocalAPIServer.shared.starts
        await closed.restorePrivateSourcesAfterCommit()
        check(closed._meetingSessionCoordinator?.restores == 0 && closed.availabilityReconciliations == 0,
              "The pre-commit source phase cannot restore or start the detector")
        check(LocalAPIServer.shared.starts == starts, "Closed admission cannot start the API")

        PrivateProfileStorage.select(a)
        let committed = RestorationProbe()
        await committed.restorePrivateSourcesAfterCommit()
        check(committed._meetingSessionCoordinator?.restores == 1 && committed._cloudPublicationActivation?.activations == 1,
              "Committed sources restore through the existing coordinator and publication owner")
        check(committed.availabilityReconciliations == 1 && committed.detectorStarts == 1,
              "A committed foreground profile reconciles meeting availability")
        check(LocalAPIServer.shared.starts == starts + 1, "The current committed profile starts its API")

        for holdCloud in [false, true] {
            PrivateProfileStorage.select(a)
            let service = RestorationProbe(), gate = Gate()
            if holdCloud { service._cloudPublicationActivation?.gate = gate }
            else { service._meetingSessionCoordinator?.gate = gate }
            let initialStarts = LocalAPIServer.shared.starts
            let operation = Task { await service.restorePrivateSourcesAfterCommit() }
            await awaitEntry(gate)
            PrivateProfileStorage.conceal(generation: UUID())
            PrivateProfileStorage.select(b)
            gate.open()
            await operation.value
            check(service.availabilityReconciliations == 0 && service.detectorStarts == 0,
                  "A held old-profile restoration cannot enable B's detector")
            check(LocalAPIServer.shared.starts == initialStarts,
                  "A held old-profile restoration cannot start an API after the profile changes")
            if !holdCloud {
                check(service._cloudPublicationActivation?.activations == 0,
                      "An old coordinator completion cannot admit B's cloud activation")
            }
        }

        PrivateProfileStorage.select(a)
        let sameAccount = RestorationProbe(), sameGate = Gate()
        sameAccount._meetingSessionCoordinator?.gate = sameGate
        let held = Task { await sameAccount.restorePrivateSourcesAfterCommit() }
        await awaitEntry(sameGate)
        PrivateProfileStorage.select(try! PrivateProfileStorage.proposed(context: a.context, generation: UUID(), legacyRootDirectory: a.legacyRootDirectory))
        sameGate.open()
        await held.value
        check(sameAccount.availabilityReconciliations == 0, "A new generation of the same profile rejects old restoration")

        PrivateProfileStorage.select(a)
        let cancelled = RestorationProbe(), cancellationGate = Gate()
        cancelled._cloudPublicationActivation?.gate = cancellationGate
        let cancelledOperation = Task { await cancelled.restorePrivateSourcesAfterCommit() }
        await awaitEntry(cancellationGate)
        let cancelledStarts = LocalAPIServer.shared.starts
        cancelledOperation.cancel()
        cancellationGate.open()
        await cancelledOperation.value
        check(cancelled.detectorStarts == 0 && LocalAPIServer.shared.starts == cancelledStarts,
              "Cancellation while cloud restoration is held cannot start foreground resources")

        let notReady = RestorationProbe()
        notReady.isUIReady = false
        await notReady.restorePrivateSourcesAfterCommit()
        check(notReady.detectorStarts == 0, "The existing UI-ready dependency still gates detector startup")
        let disabled = RestorationProbe()
        disabled.featureEnabled = false
        await disabled.restorePrivateSourcesAfterCommit()
        check(disabled.detectorStarts == 0, "The disabled FluidMeet dependency still gates detector startup")
        let terminating = RestorationProbe()
        terminating.isTerminating = true
        await terminating.restorePrivateSourcesAfterCommit()
        check(terminating._meetingSessionCoordinator?.restores == 0, "Termination cannot admit restoration")
    }

    @MainActor static func mobileActivation(a: PrivateProfileSnapshot, b: PrivateProfileSnapshot) async {
        PrivateProfileStorage.select(a)
        let waiting = MobileRestorationProbe(), server = Gate()
        waiting.cloudPublicationActivation?.gate = server
        let operation = Task { await waiting.restorePrivateSourcesAfterCommit() }
        await awaitEntry(server)
        check(waiting.meetingSessionCoordinator.restores == 1 && waiting.recordingActivity?.resumes == 1,
              "A recording reaches the Lock Screen while publication still waits for the server")
        check(waiting.idleUpdates == 0, "The last check runs after account activation")
        server.open()
        await operation.value
        check(waiting.idleUpdates == 1, "A readmitted profile reevaluates idle models exactly once")

        let obsolete = MobileRestorationProbe(), changing = Gate()
        obsolete.cloudPublicationActivation?.gate = changing
        let duringActivation = Task { await obsolete.restorePrivateSourcesAfterCommit() }
        await awaitEntry(changing)
        PrivateProfileStorage.conceal(generation: UUID())
        PrivateProfileStorage.select(b)
        changing.open()
        await duringActivation.value
        check(obsolete.idleUpdates == 0, "An old profile cannot prepare models after the new one is selected")

        PrivateProfileStorage.select(a)
        let replaced = MobileRestorationProbe(), restoring = Gate()
        replaced.meetingSessionCoordinator.gate = restoring
        let old = Task { await replaced.restorePrivateSourcesAfterCommit() }
        await awaitEntry(restoring)
        PrivateProfileStorage.conceal(generation: UUID())
        PrivateProfileStorage.select(b)
        restoring.open()
        await old.value
        check(replaced.recordingActivity?.resumes == 0 && replaced.cloudPublicationActivation?.activations == 0,
              "A held old-profile restoration shows no recording and starts no publication under B")

        // The UI has started, but recovery for A yielded to the server's rejection.
        // B may finish launch only after its own local key and profile are readable.
        replaced.meetingSessionCoordinator.gate = nil
        replaced.hasRestoredInitialState = false
        let blocked = Gate()
        replaced.cloudPublicationActivation?.gate = blocked
        let restart = Task { await replaced.restorePrivateSourcesAfterCommit() }
        await awaitEntry(blocked)
        check(replaced.startupProfiles == [b], "The newly admitted profile resumes unfinished startup before the server answers")
        blocked.open()
        await restart.value
        replaced.cloudPublicationActivation?.gate = nil
        await replaced.restorePrivateSourcesAfterCommit()
        check(replaced.startupProfiles == [b], "Reopening a profile never replays completed startup work")
        await simultaneousUnlock()

        PrivateProfileStorage.select(a)
        let locked = MobileRestorationProbe()
        locked.cloudPublication?.opens = false
        await locked.restorePrivateSourcesAfterCommit()
        check(locked.meetingSessionCoordinator.restores == 0 && locked.recordingActivity?.resumes == 0 && locked.idleUpdates == 0,
              "A missing recording key keeps mobile private sources closed")
    }

    @MainActor static func simultaneousUnlock() async {
        let host = MobileRestorationProbe(), first = Gate()
        host.hasRestoredInitialState = false
        host.hasRestoredAccount = false
        host.accountRestorationTask = Task { await first.hold() }
        await awaitEntry(first)
        var entered = 0
        let notices = (0..<2).map { _ in
            Task { @MainActor in
                entered += 1
                await host.protectedDataDidBecomeAvailable()
            }
        }
        for _ in 0..<10_000 where entered < 2 { await Task.yield() }
        check(entered == 2, "Both windows joined the earlier restore")
        first.open()
        await awaitEntry(host.unlock)
        check(host.unlocks == 1, "Two windows waiting on a failed restoration share a single retry")
        host.unlock.open()
        for notice in notices { await notice.value }
        check(host.unlocks == 1 && host.startupProfiles.count == 1, "Both windows reopen the same admitted profile")
        let closing = MobileRestorationProbe()
        closing.hasRestoredAccount = false
        closing.hasRestoredInitialState = false
        closing.isTerminating = true
        await closing.protectedDataDidBecomeAvailable()
        check(closing.unlocks == 0 && closing.startupProfiles.isEmpty, "Unlock cannot start restoration after shutdown begins")
    }

    @MainActor static func allActions(_ controller: SummaryAdmissionProbe) {
        controller.download()
        controller.deleteModel()
    }
    @MainActor static func startJob(_ job: SummaryJobAdmissionProbe) {
        job.start(session: MeetingSession(), kind: .executive, customPrompt: "", failureLog: .init()) { _, _ in }
    }
    @MainActor static func summary(a: PrivateProfileSnapshot, b: PrivateProfileSnapshot) throws {
        PrivateProfileStorage.select(a)
        let old = SummaryAdmissionProbe()
        PrivateProfileStorage.select(b)
        let locks = MeetingSummaryActivityCoordinator.shared.selectionLocks
        allActions(old)
        check(old.admittedEffects == 0, "Retained A model commands cannot download or delete under B")
        check(MeetingSummaryActivityCoordinator.shared.selectionLocks == locks,
              "Rejected old commands acquire no model selection lease")

        PrivateProfileStorage.select(a)
        let closed = SummaryAdmissionProbe()
        let job = SummaryJobAdmissionProbe()
        PrivateProfileStorage.closeAdmission()
        allActions(closed)
        startJob(job)
        check(closed.admittedEffects == 0 && job.admittedEffects == 0, "A profile with closed admission cannot start any summary command")
        check(MeetingSummaryActivityCoordinator.shared.selectionLocks == locks,
              "Closed admission rejects the summary job before it takes a model selection lease")

        PrivateProfileStorage.select(try PrivateProfileStorage.proposed(context: a.context, generation: UUID(), legacyRootDirectory: a.legacyRootDirectory))
        allActions(old)
        check(old.admittedEffects == 0, "A new generation cannot revive a retained summary controller")
        let current = SummaryAdmissionProbe()
        allActions(current)
        startJob(job)
        check(current.admittedEffects == 2 && job.admittedEffects == 1,
              "A current committed profile retains the model commands and the summary job")
        current.busy = true
        allActions(current)
        job.isRunning = true
        startJob(job)
        check(current.admittedEffects == 2 && job.admittedEffects == 1, "Existing busy and running admission remains in force")
        current.busy = false; current.model = nil
        current.download(); current.deleteModel()
        check(current.admittedEffects == 2, "Missing local model still rejects local model operations")
    }
}
