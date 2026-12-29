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
        _ = Self.pruneInterruptedWork
        return MobileSpeakerPreparation()
        #else
        return nil
        #endif
    }

    /// Other devices keep the ordinary layout until their CPU results are verified.
    static func supports(device: String, system: OperatingSystemVersion) -> Bool {
        device == "iPad7,1" && system.majorVersion == 17 && system.minorVersion == 7
    }

    #if arch(arm64)
    // Static initialization runs once in this process, before any production
    // loader starts. Only remove folders in the dedicated scratch namespace.
    private static let pruneInterruptedWork: Void = {
        let folders = abandonedWork(in: FileManager.default.temporaryDirectory)
        MobileCompiledModelCache.remove(folders)
    }()
    private nonisolated static let prefix = "initial-speaker-work-"

    static func abandonedWork(in parent: URL) -> [URL] {
        let entries = (try? FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)) ?? []
        return entries.filter {
            let name = $0.lastPathComponent
            return name.hasPrefix(prefix) && UUID(uuidString: String(name.dropFirst(prefix.count))) != nil
        }
    }

    /// Keep the compiler's private output alive until all users have released it.
    final nonisolated class Compiled: Sendable {
        let artifact: MeetingNemotronModelArtifact
        private let directory: URL
        var url: URL { self.directory.appendingPathComponent("Initial.mlmodelc", isDirectory: true) }

        init(artifact: MeetingNemotronModelArtifact, parent: URL) throws {
            self.artifact = artifact
            self.directory = parent.appendingPathComponent(MobileSpeakerPreparation.prefix + UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }

        deinit { try? FileManager.default.removeItem(at: self.directory) }
    }

    /// Only this idle resource and its matching recording can consume the graph.
    /// The first prediction must choose without waiting for the loader or a UI hop.
    final nonisolated class Slot: @unchecked Sendable {
        private let lock = NSLock()
        private var graph: Graph?
        private var closed = false

        var isOpen: Bool { self.lock.withLock { !self.closed } }

        func publish(_ graph: Graph) {
            self.lock.withLock {
                if !self.closed, self.graph == nil { self.graph = graph }
            }
        }

        /// A miss is final. A late load cannot switch the layout during capture.
        func take() -> Graph? {
            self.lock.withLock {
                defer { self.graph = nil; self.closed = true }
                return self.graph
            }
        }
    }

    /// A prepared graph is moved to one serial session. Only the compiled file is reusable.
    final nonisolated class Graph: @unchecked Sendable {
        let source: Compiled
        let model: MLModel
        init(source: Compiled, model: MLModel) {
            self.model = model
            self.source = source
        }

        convenience init(_ source: Compiled) throws {
            let options = MLModelConfiguration()
            options.computeUnits = .cpuOnly
            try self.init(source: source, model: MLModel(contentsOf: source.url, configuration: options))
        }
    }

    typealias Loader = @Sendable (MeetingNemotronModelArtifact, Compiled?) async throws -> Graph
    private let load: Loader
    private var active: Slot?
    private var compiled: Compiled?
    private(set) var preparation: Task<Void, Never>?
    private var closed = false

    init(load: Loader? = nil) {
        self.load = load ?? { try await Self.open($0, previous: $1) }
    }

    func prepare(_ artifact: MeetingNemotronModelArtifact, for slot: Slot) {
        guard !self.closed, !Task.isCancelled, self.active == nil, slot.isOpen,
              artifact.profile == MobileSpeakerShortLayout.profile else { return }
        if self.compiled?.artifact != artifact { self.compiled = nil }
        let prior = self.compiled
        let load = self.load
        self.active = slot
        self.preparation = Task { [weak self] in
            let worker = Task.detached(priority: .utility) {
                try Task.checkCancellation()
                guard slot.isOpen else { throw CancellationError() }
                return try await load(artifact, prior)
            }
            let result = await withTaskCancellationHandler {
                await worker.result
            } onCancel: {
                worker.cancel()
            }
            guard let self, self.active === slot, !Task.isCancelled else { return }
            if case let .success(graph) = result, graph.source.artifact == artifact {
                self.compiled = graph.source
                slot.publish(graph)
                DebugLogger.shared.info("streaming_short_layout=ready", source: "MeetingPCMRuntime")
            } else {
                // Retry only on a fresh idle grant, including after thermal pressure.
                self.compiled = nil
                DebugLogger.shared.info("streaming_short_layout=unavailable", source: "MeetingPCMRuntime")
            }
        }
    }

    /// The original idle claim fences all model work. A duplicate release of
    /// an earlier grant cannot drain the next recording's preparation.
    func release(_ slot: Slot) async {
        _ = slot.take()
        guard self.active === slot else { return }
        self.preparation?.cancel()
        await self.preparation?.value
        if self.active === slot {
            self.preparation = nil
            self.active = nil
        }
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
            source = try Compiled(artifact: artifact, parent: temp)
            let package = source.url.deletingLastPathComponent().appendingPathComponent("Initial.mlpackage", isDirectory: true)
            defer { try? fm.removeItem(at: package) }
            try MobileSpeakerShortLayout.stage(artifact, in: package, recipe: Data(contentsOf: url))
            try Task.checkCancellation()
            let output = try await MLModel.compileModel(at: package)
            defer { try? fm.removeItem(at: output) }
            try Task.checkCancellation()
            try fm.moveItem(at: output, to: source.url)
        }
        try Task.checkCancellation()
        guard try locator.recheck(artifact) == artifact else { throw MobileSpeakerShortLayout.Failure.invalidLayout }
        let graph = try Graph(source)
        try Task.checkCancellation()
        return graph
    }

    /// Memory pressure, profile retirement and termination also drop the file.
    func retire(terminating: Bool = false, keepFile: Bool = false) async {
        self.closed = self.closed || terminating
        if !keepFile || self.closed { self.compiled = nil }
        if let active { await self.release(active) }
    }
    #else
    func retire(terminating _: Bool = false, keepFile _: Bool = false) async {}
    #endif
}
