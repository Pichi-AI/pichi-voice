import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Ordinary support logs use the existing rotated FileLogger in Release too. Begin/end lines
/// contain only phase names, elapsed/process CPU time and bounded counts, never text,
/// error payloads, paths, identity metadata or audio samples. Opt-in owner rows add only
/// bounded anonymous scalar matching evidence.
nonisolated enum MeetingPCMRuntimeDiagnostics {
    static let detailedProfilingEnabled = ProcessInfo.processInfo.environment["PICHI_MEETING_DETAILED_PROFILE"] == "1" || MeetingTimelineTrace.enabled
    /// Reuses the existing explicit local profiling opt-in in ordinary signed Release builds.
    /// Capture scalar lengths before enqueueing; neither this closure nor the log retains PCM.
    static func ownerVerificationObserver(
        samples: [MeetingSpeakerVoiceSamples], profiles: [MeetingSpeakerVoiceProfile], streaming: Bool,
        clipFramesByToken: [MeetingBackendSpeakerToken: [Int]]? = nil
    ) -> ((MeetingOwnerVoiceVerifier.Diagnostics) -> Void)? {
        guard self.detailedProfilingEnabled else { return nil }
        // The encoder may omit unusable inputs. Align lengths to admitted profile ordinals
        // internally; ambiguous duplicate inputs have unavailable lengths, never guessed ones.
        let inputs = Dictionary(grouping: samples.prefix(MeetingSpeakerVoiceSamples.maximumProfiles), by: \.token)
        let frames = profiles.prefix(MeetingSpeakerVoiceSamples.maximumProfiles).enumerated().map { ordinal, profile in
            if let clipFramesByToken {
                guard let frames = clipFramesByToken[profile.token] else { return "\(ordinal):unavailable" }
                return "\(ordinal):" + frames.prefix(2).map(String.init).joined(separator: "+")
            }
            guard let matches = inputs[profile.token], matches.count == 1, let sample = matches.first else { return "\(ordinal):unavailable" }
            return "\(ordinal):" + sample.clips.prefix(2).map { String($0.count) }.joined(separator: "+")
        }.joined(separator: ",")
        return { details in
            DebugLogger.shared.info("mode=\(streaming ? "streaming" : "recording") owner_verification_detail=completed "
                + details.diagnosticFields + " excerptFramesByProfile=[\(frames)]", source: "MeetingPCMRuntime")
        }
    }
    nonisolated enum Phase: String, Sendable {
        case compile = "nemotron.compile"
        case load = "nemotron.load"
        case diarize = "nemotron.diarize"
        case voice = "voice.encode"
        case voicePrepare = "voice.prepare"
        case asrPrepare = "asr.prepare"
        case asrInfer = "asr.infer"
        case recordingDiarize = "recording.diarization"
        case computePlan = "coreml.compute_plan"
        case replayRead = "audio.replay_read"
        case speechTail = "speech.tail"
        case wordAttribution = "transcript.attribution"
        case archiveRelease = "audio.release"
        case stopTotal = "stop.total"
        case stopInitialStore = "stop.initial_store"
        case captureStop = "stop.capture"
        case liveTeardown = "stop.live_teardown"
        case diarizationRequest = "recording.diarization_request"
        case resultPersist = "result.persist"
        case resultPublish = "result.publish"
        case privacyRedact = "privacy.redact"
        case diagnosticExport = "diagnostic.transcript_export"

        /// Inference that the streaming worker runs again for every window of a live meeting.
        var repeatsForEveryLiveWindow: Bool {
            switch self {
            case .asrInfer, .voice: true
            default: false
            }
        }
    }

    /// A span that repeats for every live window is verbose diagnostics while the streaming
    /// worker runs it. The same span in file processing, a retry or enrollment runs once per
    /// request and stays in the support log, as every one-off span does.
    static func logLevel(for phase: Phase) -> DebugLogger.LogLevel {
        phase.repeatsForEveryLiveWindow && MeetingStreamingPCMController.isRunningLiveWindow ? .debug : .info
    }
    nonisolated struct Started: Sendable {
        let id: UUID
        let wall: ContinuousClock.Instant
        let cpu: DiagnosticProcessCPUTime?
    }
    static func begin(_ phase: Phase) -> Started {
        let started = Started(id: UUID(), wall: .now, cpu: DiagnosticProcessCPUTime.capture())
        let cpuTotal = started.cpu?.totalMilliseconds.map(String.init) ?? "unavailable"
        let footprint = Self.physicalFootprintBytes().map(String.init) ?? "unavailable"
        let uptime = Int64(ProcessInfo.processInfo.systemUptime * 1_000)
        let thermal = ProcessInfo.processInfo.thermalState.rawValue
        DebugLogger.shared.logLazy(level: Self.logLevel(for: phase), source: "MeetingPCMRuntime") {
            "[meeting/pcm] phase=\(phase.rawValue) event=begin spanID=\(started.id) uptimeMs=\(uptime) processCpuTotalMs=\(cpuTotal) cpuScope=process physicalFootprintBytes=\(footprint) thermalState=\(thermal)"
        }
        MeetingTimelineTrace.shared?.record("phase_begin", fields: ["phase": phase.rawValue,
            "spanID": started.id.uuidString, "processCpuTotalMs": cpuTotal,
            "physicalFootprintBytes": footprint, "thermalState": String(thermal)])
        return started
    }
    static func completed(_ phase: Phase, since began: Started, samples: Int = 0, sourceBytes: Int64 = 0,
                          succeeded: Bool? = nil, sourceOffset: Int? = nil) {
        let nowCPU = DiagnosticProcessCPUTime.capture()
        let elapsed = began.wall.duration(to: .now).components
        let milliseconds = elapsed.seconds * 1_000 + elapsed.attoseconds / 1_000_000_000_000_000
        let cpu = began.cpu.flatMap { nowCPU?.milliseconds(since: $0) }.map(String.init) ?? "unavailable"
        let cpuTotal = nowCPU?.totalMilliseconds.map(String.init) ?? "unavailable"
        let footprint = Self.physicalFootprintBytes().map(String.init) ?? "unavailable"
        let uptime = Int64(ProcessInfo.processInfo.systemUptime * 1_000)
        let count = max(0, min(1_000_000_000, samples))
        let bytes = max(0, min(1_000_000_000, sourceBytes))
        let outcome = succeeded.map { $0 ? "completed" : Task.isCancelled ? "cancelled" : "failed" } ?? "finished"
        let offset = sourceOffset.map { String(max(0, min(1_000_000_000, $0))) } ?? "unavailable"
        let thermal = ProcessInfo.processInfo.thermalState.rawValue
        DebugLogger.shared.logLazy(level: Self.logLevel(for: phase), source: "MeetingPCMRuntime") {
            "[meeting/pcm] phase=\(phase.rawValue) elapsedMs=\(milliseconds) count=\(count) sourceBytes=\(bytes) event=end spanID=\(began.id) outcome=\(outcome) sourceOffset=\(offset) uptimeMs=\(uptime) processCpuMs=\(cpu) processCpuTotalMs=\(cpuTotal) cpuScope=process physicalFootprintBytes=\(footprint) thermalState=\(thermal)"
        }
        MeetingTimelineTrace.shared?.record("phase_end", fields: ["phase": phase.rawValue,
            "spanID": began.id.uuidString, "elapsedMs": String(milliseconds), "sourceOffset": offset,
            "sampleCount": String(count), "outcome": outcome, "processCpuMs": cpu,
            "processCpuTotalMs": cpuTotal, "physicalFootprintBytes": footprint, "thermalState": String(thermal)])
    }

    static func beginDetailed(_ phase: Phase) -> Started? { detailedProfilingEnabled ? begin(phase) : nil }
    static func completedDetailed(_ phase: Phase, since began: Started?, samples: Int = 0, succeeded: Bool = true) {
        if let began { completed(phase, since: began, samples: samples, succeeded: succeeded) }
    }

    private static func physicalFootprintBytes() -> UInt64? {
        #if canImport(Darwin)
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return status == KERN_SUCCESS ? info.phys_footprint : nil
        #else
        return nil
        #endif
    }
}
