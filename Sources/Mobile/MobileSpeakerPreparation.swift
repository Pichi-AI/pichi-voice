import Foundation
#if arch(arm64)
@preconcurrency import CoreML
import os
#endif

/// One optional derivative per app composition. The normal streaming preparation
/// never waits for it. Only the idle adapter sees this owner, via its task scope.
@MainActor
final class MobileSpeakerPreparation {
    @TaskLocal nonisolated static var current: MobileSpeakerPreparation?

    static func makeIfSupported() -> MobileSpeakerPreparation? {
        #if arch(arm64) && !targetEnvironment(simulator)
        guard supports(device: MobileAppDetails.current.device, system: ProcessInfo.processInfo.operatingSystemVersion) else { return nil }
        return MobileSpeakerPreparation()
        #else
        return nil
        #endif
    }

    /// Other devices keep the ordinary layout until their CPU results are verified.
    static func supports(device: String, system: OperatingSystemVersion) -> Bool {
        device == "iPad7,1" && system.majorVersion == 17
    }

    #if arch(arm64)
    /// Keep the compiler's private output alive until all users have released it.
    final nonisolated class Compiled: Sendable {
        let artifact: MeetingNemotronModelArtifact
        let url: URL
        init(artifact: MeetingNemotronModelArtifact, url: URL) {
            self.artifact = artifact
            self.url = url
        }
        deinit { try? FileManager.default.removeItem(at: self.url) }
    }

    /// A prepared graph is moved to one serial session. Only the compiled file is reusable.
    final nonisolated class Graph: @unchecked Sendable {
        let source: Compiled
        let model: MLModel
        init(_ source: Compiled) throws {
            let options = MLModelConfiguration()
            options.computeUnits = .cpuOnly
            self.model = try MLModel(contentsOf: source.url, configuration: options)
            self.source = source
        }
    }

    private var available: Graph?
    private var compiled: Compiled?
    private var preparation: Task<Void, Never>?
    private var generation = UUID()
    private var draining = false
    private var closed = false
    private var attempted: MeetingNemotronModelArtifact?

    func prepare(_ artifact: MeetingNemotronModelArtifact) {
        guard !self.closed, !self.draining, !Task.isCancelled, self.preparation == nil,
              artifact.profile == MobileSpeakerShortLayout.profile,
              self.available?.source.artifact != artifact, self.attempted != artifact else { return }
        self.available = nil
        if self.compiled?.artifact != artifact { self.compiled = nil }
        let prior = self.compiled
        let id = UUID()
        self.generation = id
        self.attempted = artifact
        self.preparation = Task { [weak self] in
            let worker = Task.detached(priority: .utility) {
                try await Self.open(artifact, previous: prior)
            }
            let result = await withTaskCancellationHandler {
                await worker.result
            } onCancel: {
                worker.cancel()
            }
            guard let self, self.generation == id else { return }
            self.preparation = nil
            guard !Task.isCancelled else { return }
            if case let .success(graph) = result {
                self.compiled = graph.source
                self.available = graph
                DebugLogger.shared.info("streaming_short_layout=ready", source: "MeetingPCMRuntime")
            } else {
                DebugLogger.shared.info("streaming_short_layout=unavailable", source: "MeetingPCMRuntime")
            }
        }
    }

    /// Never enqueue a capture behind the optional compiler. Availability is
    /// frozen before constructing the streaming session, including on a miss.
    func claim(_ artifact: MeetingNemotronModelArtifact) -> Graph? {
        guard !self.closed, !self.draining, !Task.isCancelled, let graph = self.available,
              graph.source.artifact == artifact else { return nil }
        self.available = nil
        self.attempted = nil
        return graph
    }

    private nonisolated static func open(_ artifact: MeetingNemotronModelArtifact, previous: Compiled?) async throws -> Graph {
        try Task.checkCancellation()
        let locator = MeetingNemotronModelLocator(profile: MobileSpeakerShortLayout.profile)
        guard artifact.profile == locator.profile, try locator.recheck(artifact) == artifact else {
            throw MobileSpeakerShortLayout.Failure.invalidLayout
        }
        let info = ProcessInfo.processInfo
        guard info.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue,
              !info.isLowPowerModeEnabled, os_proc_available_memory() >= 640 * 1_024 * 1_024
        else { throw MobileSpeakerShortLayout.Failure.insufficientResources }
        let source: Compiled
        if let previous, previous.artifact == artifact, FileManager.default.fileExists(atPath: previous.url.path) {
            source = previous
        } else {
            let fm = FileManager.default
            let temp = fm.temporaryDirectory
            let values = try temp.resourceValues(forKeys: [.volumeAvailableCapacityKey])
            guard let free = values.volumeAvailableCapacity, free >= 1_024 * 1_024 * 1_024,
                  let url = Bundle.main.url(forResource: "nemotron-fast128-228", withExtension: "recipe") else {
                throw MobileSpeakerShortLayout.Failure.insufficientResources
            }
            let folder = temp.appendingPathComponent("speaker-" + UUID().uuidString, isDirectory: true)
            try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? fm.removeItem(at: folder) }
            let package = folder.appendingPathComponent("Initial.mlpackage", isDirectory: true)
            try MobileSpeakerShortLayout.stage(artifact, in: package, recipe: Data(contentsOf: url))
            try Task.checkCancellation()
            let output = try await MLModel.compileModel(at: package)
            source = Compiled(artifact: artifact, url: output)
        }
        try Task.checkCancellation()
        guard try locator.recheck(artifact) == artifact else { throw MobileSpeakerShortLayout.Failure.invalidLayout }
        let graph = try Graph(source)
        try Task.checkCancellation()
        return graph
    }

    /// Cancelling a compiler may not interrupt native code. Its output must be
    /// released before another operation takes the slot.
    func retire(terminating: Bool = false) async {
        self.closed = self.closed || terminating
        if self.draining { await self.preparation?.value; return }
        self.draining = true
        self.generation = UUID()
        self.preparation?.cancel()
        self.available = nil
        self.compiled = nil
        self.attempted = nil
        await self.preparation?.value
        self.preparation = nil
        self.draining = false
    }
    #else
    func retire(terminating _: Bool = false) async {}
    #endif
}
