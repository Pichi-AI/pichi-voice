#if os(macOS)
import CoreAudio
import Foundation

/// Event hints for the existing detector. The caller still verifies process ownership and
/// call evidence from a fresh snapshot. This observer never opens a device or reads audio.
@MainActor
final class MeetingProcessInputEvents {
    private let hal: any MeetingProcessEventHAL
    private let observeOutput: @Sendable (String) -> Bool
    private var worker: Task<Void, Never>?

    init(observeOutput: @escaping @Sendable (String) -> Bool = { _ in false },
         hal: any MeetingProcessEventHAL = MeetingSystemProcessHAL()) {
        self.hal = hal
        self.observeOutput = observeOutput
    }

    nonisolated deinit { self.worker?.cancel() }

    func start(_ changed: @escaping @MainActor @Sendable () -> Void) {
        guard self.worker?.isCancelled != false else { return }
        let previous = self.worker
        let ledger = ProcessListenerLedger(hal: self.hal, observeOutput: self.observeOutput)
        self.worker = Task {
            // A restart cannot overlap the old registrations, even if stop raced HAL setup.
            await previous?.value
            guard !Task.isCancelled else { return }
            let inbox = ledger.inbox
            var retry: Task<Void, Never>?
            var attempts = 0
            var initial = true
            inbox.signal(.catalog)
            for await _ in inbox.stream {
                // Bound the first-to-last delay even under a continuous burst. Zoom emits
                // two device changes per transition and can omit the running notification.
                if !initial { try? await Task.sleep(for: .milliseconds(32)) }
                initial = false
                guard !Task.isCancelled else { break }
                let batch = inbox.drain()
                var result = await AudioTopologyListenerExecution.perform { ledger.update(batch) }
                // Let capture and device changes use the shared HAL queue between batches.
                while !result.remaining.isEmpty, !Task.isCancelled {
                    let plan = result
                    result = await AudioTopologyListenerExecution.perform { ledger.installNext(plan) }
                }
                guard !Task.isCancelled else { break }
                if result.invalidate { changed() }
                if result.retry {
                    if batch.contains(.retry) { retry = nil }
                    if retry == nil, attempts < 3 {
                        attempts += 1
                        let delay = 80 * attempts
                        retry = Task {
                            do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
                            inbox.signal(.retry)
                        }
                    }
                } else if batch.contains(.catalog) || batch.contains(.restart) || batch.contains(.retry) {
                    retry?.cancel()
                    retry = nil
                    attempts = 0
                }
            }
            retry?.cancel()
            await retry?.value
            await AudioTopologyListenerExecution.perform { ledger.close() }
        }
    }

    func stop() { self.worker?.cancel() }
}

/// Synchronous operations run exclusively on AudioTopologyListenerExecution's control queue.
nonisolated protocol MeetingProcessEventHAL: Sendable {
    // A failed catalog read must preserve the installed listeners.
    // swiftlint:disable:next discouraged_optional_collection
    func processes() -> [AudioObjectID]?
    func bundle(_ id: AudioObjectID) -> String?
    func active(_ id: AudioObjectID, output: Bool) -> Bool?
    func add(_ id: AudioObjectID, _ address: AudioObjectPropertyAddress, _ listener: @escaping AudioObjectPropertyListenerBlock) -> OSStatus
    func remove(_ id: AudioObjectID, _ address: AudioObjectPropertyAddress, _ listener: @escaping AudioObjectPropertyListenerBlock) -> OSStatus
}

nonisolated struct MeetingSystemProcessHAL: MeetingProcessEventHAL {
    // A failed catalog read must preserve the installed listeners.
    // swiftlint:disable:next discouraged_optional_collection
    func processes() -> [AudioObjectID]? { CoreAudioProcessActivityProvider.processObjectIDs() }
    func bundle(_ id: AudioObjectID) -> String? { CoreAudioProcessActivityProvider.bundleIdentifier(for: id) }

    func active(_ id: AudioObjectID, output: Bool) -> Bool? {
        if output, CoreAudioProcessActivityProvider.isRunning(id, selector: kAudioProcessPropertyIsRunningOutput) == true {
            return true
        }
        guard let running = CoreAudioProcessActivityProvider.isRunning(id, selector: kAudioProcessPropertyIsRunningInput) else { return nil }
        guard running else { return false }
        // A system speech service may report an active input while owning no input device.
        var address = ProcessProperty.inputDevices.address
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr else { return nil }
        return size >= MemoryLayout<AudioObjectID>.size
    }

    func add(_ id: AudioObjectID, _ address: AudioObjectPropertyAddress, _ listener: @escaping AudioObjectPropertyListenerBlock) -> OSStatus {
        var property = address
        return AudioObjectAddPropertyListenerBlock(id, &property, AudioTopologyListenerExecution.deliveryQueue, listener)
    }

    func remove(_ id: AudioObjectID, _ address: AudioObjectPropertyAddress, _ listener: @escaping AudioObjectPropertyListenerBlock) -> OSStatus {
        var property = address
        return AudioObjectRemovePropertyListenerBlock(id, &property, AudioTopologyListenerExecution.deliveryQueue, listener)
    }
}

private nonisolated enum ProcessProperty: Hashable {
    case restart, catalog, inputDevices, runningInput, outputDevices

    var address: AudioObjectPropertyAddress {
        let selector: AudioObjectPropertySelector
        var scope = kAudioObjectPropertyScopeGlobal
        switch self {
        case .restart: selector = kAudioHardwarePropertyServiceRestarted
        case .catalog: selector = kAudioHardwarePropertyProcessObjectList
        case .runningInput: selector = kAudioProcessPropertyIsRunningInput
        case .inputDevices, .outputDevices:
            selector = kAudioProcessPropertyDevices
            scope = self == .inputDevices ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput
        }
        return .init(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }
}

/// One wake for a batch of changes. No HAL calls or actor hops on the delivery queue.
private nonisolated final class ProcessChangeInbox: @unchecked Sendable {
    enum Change: Hashable { case restart, catalog, retry, process(AudioObjectID, UInt64) }
    private let lock = NSLock()
    private var changes: Set<Change> = []
    private let channel = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
    var stream: AsyncStream<Void> { self.channel.stream }

    func signal(_ change: Change) {
        let wake = self.lock.withLock {
            let empty = self.changes.isEmpty
            self.changes.insert(change)
            return empty
        }
        if wake { self.channel.continuation.yield(()) }
    }

    func drain() -> Set<Change> {
        self.lock.withLock {
            defer { self.changes = [] }
            return self.changes
        }
    }
}

/// All mutable state other than the inbox is confined to the topology control queue.
/// Listener blocks capture only an immutable epoch and a weak inbox.
private nonisolated final class ProcessListenerLedger: @unchecked Sendable {
    typealias Change = ProcessChangeInbox.Change
    struct Result: Sendable {
        var invalidate = false
        var retry = false
        var remaining: ArraySlice<AudioObjectID> = []
    }
    private struct Entry {
        let epoch: UInt64
        let output: Bool
        var tokens: [ProcessProperty: AudioObjectPropertyListenerBlock] = [:]
        var active: Bool?
    }

    let inbox = ProcessChangeInbox()
    private let hal: any MeetingProcessEventHAL
    private let observeOutput: @Sendable (String) -> Bool
    private var system = Entry(epoch: 0, output: false)
    private var entries: [AudioObjectID: Entry] = [:]
    private var epoch: UInt64 = 0
    private let systemID = AudioObjectID(kAudioObjectSystemObject)

    init(hal: any MeetingProcessEventHAL, observeOutput: @escaping @Sendable (String) -> Bool) {
        self.hal = hal
        self.observeOutput = observeOutput
    }

    private func install(_ id: AudioObjectID, _ property: ProcessProperty, _ change: Change, in entry: inout Entry) -> Bool {
        guard entry.tokens[property] == nil else { return true }
        let listener: AudioObjectPropertyListenerBlock = { [weak inbox] _, _ in inbox?.signal(change) }
        guard self.hal.add(id, property.address, listener) == noErr else { return false }
        entry.tokens[property] = listener
        return true
    }

    private func retire(_ id: AudioObjectID, _ entry: Entry) {
        for (property, token) in entry.tokens {
            let status = self.hal.remove(id, property.address, token)
            if !AudioTopologyListenerExecution.isBenignRemovalStatus(status) {
                _ = self.hal.remove(id, property.address, token)
            }
        }
    }

    func close() {
        for (id, entry) in self.entries { self.retire(id, entry) }
        self.entries.removeAll()
        self.retire(self.systemID, self.system)
        self.system.tokens.removeAll()
    }

    func update(_ batch: Set<Change>) -> Result {
        var result = Result()
        if batch.contains(.restart) {
            self.close()
            result.invalidate = true
        }
        for case let .process(id, stamp) in batch {
            guard let entry = self.entries[id], entry.epoch == stamp else { continue }
            self.entries[id]?.active = self.hal.active(id, output: entry.output)
            result.invalidate = true
        }
        guard batch.contains(.catalog) || batch.contains(.restart) || batch.contains(.retry) else { return result }
        if !self.install(self.systemID, .restart, .restart, in: &self.system) { result.retry = true }
        if !self.install(self.systemID, .catalog, .catalog, in: &self.system) { result.retry = true }
        guard let ids = self.hal.processes() else { result.retry = true; return result }
        let desired = Set(ids.prefix(512)).subtracting([kAudioObjectUnknown, self.systemID])
        for id in self.entries.keys where !desired.contains(id) {
            if let old = self.entries.removeValue(forKey: id) {
                self.retire(id, old)
                if old.active != false { result.invalidate = true }
            }
        }
        result.remaining = ArraySlice(desired.filter { id in
            guard let old = self.entries[id] else { return true }
            return old.active == nil || old.tokens.count < (old.output ? 3 : 2)
        })
        return self.installNext(result)
    }

    func installNext(_ plan: Result) -> Result {
        var result = plan
        for _ in 0..<12 {
            guard let id = result.remaining.popFirst() else { break }
            let old = self.entries[id]
            self.epoch &+= 1
            var entry = old ?? Entry(epoch: self.epoch, output: self.hal.bundle(id).map(self.observeOutput) ?? false)
            let event = Change.process(id, entry.epoch)
            if !self.install(id, .inputDevices, event, in: &entry) { result.retry = true }
            if !self.install(id, .runningInput, event, in: &entry) { result.retry = true }
            if entry.output, !self.install(id, .outputDevices, event, in: &entry) { result.retry = true }
            // Register before reading to close the race with a process that already started IO.
            entry.active = self.hal.active(id, output: entry.output)
            if entry.active == nil { result.retry = true }
            if entry.active == true, old?.active != true { result.invalidate = true }
            self.entries[id] = entry
        }
        return result
    }
}
#endif
