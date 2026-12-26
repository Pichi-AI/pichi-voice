import CoreAudio
import CoreGraphics
#if canImport(FluidVoice_Debug)
@testable import FluidVoice_Debug
#else
@testable import AudioRecoveryTestSupport
#endif
import Foundation
import XCTest

final class AudioHardwareRecoveryTests: XCTestCase {
    func testUnreadableLivenessDoesNotAuthorizeUnsafeReplacement() {
        XCTAssertFalse(DirectCoreAudioLifecycleController.hardwareIsKnownStopped(reason: "device_is_alive", deviceIsAlive: nil))
        XCTAssertFalse(DirectCoreAudioLifecycleController.hardwareIsKnownStopped(reason: "device_is_alive", deviceIsAlive: true))
        XCTAssertTrue(DirectCoreAudioLifecycleController.hardwareIsKnownStopped(reason: "device_is_alive", deviceIsAlive: false))
        XCTAssertTrue(DirectCoreAudioLifecycleController.hardwareIsKnownStopped(reason: "io_stopped_abnormally", deviceIsAlive: nil))
        XCTAssertFalse(DirectCoreAudioLifecycleController.hardwareIsKnownStopped(reason: "nominal_sample_rate", deviceIsAlive: nil))
    }

    func testRecoveryQueryCancellationCannotFailOrdinaryStartupDiscovery() async throws {
        let input = RecoveryInput(block: "recovery_query")
        defer { input.release.signal() }
        let controller = DirectCoreAudioLifecycleController(
            packetHandler: { _, _, _, _, _ in },
            inputFactory: { _, _ in input },
            fingerprintReader: { _ in input.formatFingerprint },
            installsHardwareListeners: false,
            deviceSnapshotReader: { refreshLiveness in
                if refreshLiveness { input.perform("recovery_query") }
                return .init(devices: [], defaultInputUID: nil)
            },
            onFormatInvalidated: { _ in }
        )
        let recoveryQuery = Task { try await controller.readDeviceSnapshot(refreshLiveness: true) }
        try await waitForEvent(input, "recovery_query")
        recoveryQuery.cancel()
        _ = try? await recoveryQuery.value
        let began = ProcessInfo.processInfo.systemUptime
        _ = try await controller.readCaptureDeviceSnapshot()
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - began, 0.2)
        XCTAssertFalse(controller.isRecoveringHardware)
        XCTAssertEqual(input.count("start"), 0)
        input.release.signal()
        await controller.shutdown(reason: "test_complete")
    }

    func testRestartWaitCanBeCancelledWithoutTouchingBlockedNativeCall() async throws {
        let input = RecoveryInput(block: "start")
        defer { input.release.signal() }
        let controller = makeRecoveryController(input, timeout: nil)
        let starting = Task { try await controller.start(deviceID: 144, deviceName: "Test", reason: "cancel") }
        try await waitForEvent(input, "start")
        controller.cancelPendingStartup()
        _ = try? await starting.value
        let waiting = Task { await controller.waitForPendingHardwareRetirement() }
        waiting.cancel()
        let available = await waiting.value
        XCTAssertFalse(available)
        XCTAssertEqual(input.count("start"), 1)
        XCTAssertEqual(input.count("invalidate"), 0)
        input.release.signal()
        try await waitForRecovery(controller)
        _ = try await controller.start(deviceID: 144, deviceName: "Test", reason: "safe_restart")
        XCTAssertEqual(input.count("start"), 2)
        await controller.shutdown(reason: "test_complete")
    }

    func testAvailabilityWaitersResumeOnlyAfterCleanupAndCancellationStaysLocal() async throws {
        let input = RecoveryInput(block: "start")
        defer { input.release.signal() }
        let controller = makeRecoveryController(input, timeout: 1)
        let initiallyAvailable = await controller.waitForHardwareAvailability()
        XCTAssertTrue(initiallyAvailable)
        let starting = Task { try await controller.start(deviceID: 144, deviceName: "Test", reason: "waiters") }
        try await waitForEvent(input, "start")
        starting.cancel()
        _ = try? await starting.value
        let waiters = (0..<40).map { _ in Task { await controller.waitForHardwareAvailability() } }
        for waiter in waiters.prefix(20) {
            waiter.cancel()
        }
        for waiter in waiters.prefix(20) {
            let available = await waiter.value
            XCTAssertFalse(available)
        }
        XCTAssertTrue(controller.isRecoveringHardware)
        XCTAssertEqual(input.count("invalidate"), 0)
        input.release.signal()
        for waiter in waiters.suffix(20) {
            let available = await waiter.value
            XCTAssertTrue(available)
        }
        XCTAssertFalse(controller.isRecoveringHardware)
        XCTAssertEqual(input.count("start"), 1)
        await controller.shutdown(reason: "test_complete")
    }

    func testAvailabilityWaitEndsWhenCleanupNeverBecomesSafe() async throws {
        let input = RecoveryInput(block: "start", cleanupFails: true)
        defer { input.release.signal() }
        let controller = makeRecoveryController(input)
        _ = try? await controller.start(deviceID: 144, deviceName: "Test", reason: "unresolved_cleanup")
        input.release.signal()
        let began = ProcessInfo.processInfo.systemUptime
        let available = await controller.waitForHardwareAvailability()
        XCTAssertFalse(available)
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - began, 0.5)
        XCTAssertEqual(input.count("start"), 1)
        XCTAssertTrue(controller.isRecoveringHardware)
        await controller.shutdown(reason: "test_complete")
    }

    func testAvailabilityWaiterWakesWhenSerializedCleanupFails() async throws {
        let input = RecoveryInput(block: "start", cleanupFails: true)
        defer { input.release.signal() }
        let controller = makeRecoveryController(input, timeout: 1)
        let starting = Task { try await controller.start(deviceID: 144, deviceName: "Test", reason: "cleanup_failure") }
        try await waitForEvent(input, "start")
        starting.cancel()
        _ = await starting.result
        let waiting = Task { await controller.waitForHardwareAvailability() }
        try await Task.sleep(nanoseconds: 10_000_000)
        let began = ProcessInfo.processInfo.systemUptime
        input.release.signal()
        let available = await waiting.value
        XCTAssertFalse(available)
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - began, 0.2)
        XCTAssertTrue(controller.isRecoveringHardware)
        XCTAssertEqual(input.count("start"), 1)
        await controller.shutdown(reason: "test_complete")
    }

    func testBlockedStartTimesOutAndDropsLatePacketsUntilCleanupCompletes() async throws {
        let input = RecoveryInput(block: "start")
        defer { input.release.signal() }
        let controller = makeRecoveryController(input)
        let began = ProcessInfo.processInfo.systemUptime
        do {
            _ = try await controller.start(deviceID: 144, deviceName: "Test", reason: "timeout")
            XCTFail("Blocked startup must time out")
        } catch {
            XCTAssertTrue(error is BoundedAudioHardwareQueue.Failure)
        }
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - began, 1)
        XCTAssertTrue(controller.isRecoveringHardware)
        XCTAssertEqual(controller.snapshot.phase, .failed)
        XCTAssertEqual(input.count("start"), 1)
        input.emit()
        XCTAssertEqual(input.count("delivered"), 0)
        do {
            _ = try await controller.start(deviceID: 144, deviceName: "Test", reason: "retry_while_blocked")
            XCTFail("A second native start must not overlap the blocked one")
        } catch {}
        XCTAssertEqual(input.count("start"), 1)
        input.release.signal()
        try await waitForRecovery(controller)
        XCTAssertEqual(input.count("open"), 0, "A timed-out start must never open its packet gate")
        XCTAssertGreaterThan(input.count("invalidate"), 0)
        input.emit()
        XCTAssertEqual(input.count("delivered"), 0, "Retired packets remain rejected after recovery")
        let retried = try await controller.start(deviceID: 144, deviceName: "Test", reason: "retry_after_cleanup")
        XCTAssertEqual(retried.phase, .running)
        input.emit()
        XCTAssertEqual(input.count("delivered"), 1)
        await controller.shutdown(reason: "test_complete")
    }

    func testPostStartFingerprintTimeoutNeverOpensPacketGate() async throws {
        let input = RecoveryInput(block: "post_start_fingerprint")
        defer { input.release.signal() }
        let controller = makeRecoveryController(input)
        do {
            _ = try await controller.start(deviceID: 144, deviceName: "Test", reason: "blocked_post_start_query")
            XCTFail("Post-start hardware validation must time out")
        } catch {
            XCTAssertTrue(error is BoundedAudioHardwareQueue.Failure)
        }
        XCTAssertEqual(input.count("start"), 1)
        input.emit()
        XCTAssertEqual(input.count("delivered"), 0)
        input.release.signal()
        try await waitForRecovery(controller)
        XCTAssertEqual(input.count("open"), 0)
        XCTAssertFalse(input.isRunning)
        await controller.shutdown(reason: "test_complete")
    }

    func testDeviceQueryTimeoutDoesNotStopRecordingOrDropItsAudio() async throws {
        let input = RecoveryInput(block: "query")
        defer { input.release.signal() }
        let controller = DirectCoreAudioLifecycleController(
            packetHandler: { _, _, _, _, _ in input.record("delivered") },
            inputFactory: { _, handler in input.setHandler(handler); return input },
            fingerprintReader: { _ in input.formatFingerprint },
            installsHardwareListeners: false,
            operationTimeout: 0.08,
            deviceSnapshotReader: { _ in
                input.perform("query")
                return .init(devices: [], defaultInputUID: nil)
            },
            onFormatInvalidated: { _ in }
        )
        _ = try await controller.start(deviceID: 144, deviceName: "Test", reason: "recording")
        do {
            _ = try await controller.readDeviceSnapshot()
            XCTFail("Device enumeration must time out")
        } catch {
            XCTAssertTrue(error is BoundedAudioHardwareQueue.Failure)
        }
        XCTAssertEqual(controller.snapshot.phase, .running)
        XCTAssertFalse(controller.isRecoveringHardware)
        XCTAssertEqual(input.count("stop"), 0)
        XCTAssertEqual(input.count("invalidate"), 0)
        input.emit()
        XCTAssertEqual(input.count("delivered"), 1)
        input.release.signal()
        await controller.shutdown(reason: "test_complete")
    }

    func testExplicitCancellationAndShutdownReturnBeforeNativeStartDoes() async throws {
        let input = RecoveryInput(block: "start")
        defer { input.release.signal() }
        let controller = makeRecoveryController(input, timeout: 1)
        let starting = Task {
            try await controller.start(deviceID: 144, deviceName: "Test", reason: "cancel")
        }
        try await waitForEvent(input, "start")
        controller.cancelPendingStartup()
        let began = ProcessInfo.processInfo.systemUptime
        do {
            _ = try await starting.value
            XCTFail("Cancelled startup must not report success")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        await controller.shutdown(reason: "quit_while_starting")
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - began, 0.5)
        XCTAssertEqual(input.count("invalidate"), 0, "Do not tear down a native call concurrently")
        input.release.signal()
        try await waitForRecovery(controller)
        XCTAssertEqual(controller.snapshot.phase, .shutDown)
        XCTAssertEqual(input.count("open"), 0)
        do {
            _ = try await controller.start(deviceID: 144, deviceName: "Test", reason: "after_quit")
            XCTFail("Late completion must not undo shutdown")
        } catch {}
        XCTAssertEqual(input.count("start"), 1)
    }

    func testTaskCancellationWakesCallerAndPreservesSerializedCleanup() async throws {
        let input = RecoveryInput(block: "start")
        defer { input.release.signal() }
        let controller = makeRecoveryController(input, timeout: 1)
        let starting = Task {
            try await controller.start(deviceID: 144, deviceName: "Test", reason: "task_cancel")
        }
        try await waitForEvent(input, "start")
        starting.cancel()
        do {
            _ = try await starting.value
            XCTFail("Task cancellation must wake the caller")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertEqual(input.count("invalidate"), 0)
        input.release.signal()
        try await waitForRecovery(controller)
        XCTAssertGreaterThan(input.count("invalidate"), 0)
        XCTAssertEqual(input.count("open"), 0)
        await controller.shutdown(reason: "test_complete")
    }

    func testBlockedPreparationIsAlsoBoundedAndLateInputIsDestroyed() async throws {
        let input = RecoveryInput(block: "prepare")
        defer { input.release.signal() }
        let controller = makeRecoveryController(input)
        do {
            _ = try await controller.prepare(deviceID: 144, deviceName: "Test", reason: "blocked_prepare")
            XCTFail("Preparation must also have a deadline")
        } catch {
            XCTAssertTrue(error is BoundedAudioHardwareQueue.Failure)
        }
        XCTAssertEqual(input.count("start"), 0)
        input.release.signal()
        try await waitForRecovery(controller)
        XCTAssertGreaterThan(input.count("invalidate"), 0)
        XCTAssertEqual(input.count("start"), 0)
        await controller.shutdown(reason: "test_complete")
    }

    func testBlockedStopReturnsFailureWithoutStartingReplacementHardware() async throws {
        let input = RecoveryInput(block: "stop")
        defer { input.release.signal() }
        let controller = makeRecoveryController(input)
        _ = try await controller.start(deviceID: 144, deviceName: "Test", reason: "before_stop")
        let result = await controller.stop(retainPrepared: true, reason: "blocked_stop")
        XCTAssertNotEqual(result.status, noErr)
        XCTAssertFalse(result.retainedPreparedCapture)
        XCTAssertTrue(controller.isRecoveringHardware)
        input.emit()
        XCTAssertEqual(input.count("delivered"), 0)
        input.release.signal()
        try await waitForRecovery(controller)
        XCTAssertEqual(input.count("start"), 1)
        XCTAssertFalse(controller.snapshot.isPrepared)
        await controller.shutdown(reason: "test_complete")
    }

    func testFailedCleanupKeepsHardwareUnavailable() async throws {
        let input = RecoveryInput(block: "start", cleanupFails: true)
        defer { input.release.signal() }
        let controller = makeRecoveryController(input)
        _ = try? await controller.start(deviceID: 144, deviceName: "Test", reason: "timeout")
        input.release.signal()
        try await waitForEvent(input, "invalidate")
        // A query must fail promptly even if cleanup cannot safely release the IOProc.
        do {
            _ = try await controller.prepare(deviceID: 144, deviceName: "Test", reason: "unsafe_retry")
            XCTFail("Failed teardown must not create replacement hardware")
        } catch {}
        XCTAssertTrue(controller.isRecoveringHardware)
        XCTAssertEqual(input.count("prepare"), 1)
        await controller.shutdown(reason: "test_complete")
    }

    func testCancelledQueuedStartNeverCallsHardwareLater() async throws {
        let input = RecoveryInput(block: "prepare")
        defer { input.release.signal() }
        let controller = makeRecoveryController(input, timeout: 1)
        let preparing = Task {
            try await controller.prepare(deviceID: 144, deviceName: "Test", reason: "prewarm")
        }
        try await waitForEvent(input, "prepare")
        let starting = Task {
            try await controller.start(deviceID: 144, deviceName: "Test", reason: "queued_start")
        }
        starting.cancel()
        _ = try? await starting.value
        input.release.signal()
        _ = try? await preparing.value
        try await waitForRecovery(controller)
        XCTAssertEqual(input.count("start"), 0)
        await controller.shutdown(reason: "test_complete")
    }

    func testPropertyListenerUsesRegisteredDeviceRatherThanAddressCount() {
        let input = RecoveryInput()
        let listener = DirectCoreAudioLifecycleController.makeDevicePropertyListener(objectID: 144) { objectID in
            input.record("device_\(objectID)")
        }
        var addresses = [
            AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceIsAlive, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain),
            AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: kAudioObjectPropertyScopeInput, mElement: kAudioObjectPropertyElementMain),
        ]
        addresses.withUnsafeMutableBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            listener(1, base)
            listener(2, base)
        }
        XCTAssertEqual(input.count("device_144"), 2)
        XCTAssertEqual(input.count("device_1"), 0)
        XCTAssertEqual(input.count("device_2"), 0)
    }
}

final class MonitorTopologyRecoveryTests: XCTestCase {
    func testHealthyTopologyChangeDoesNotQueryLivenessOrInterruptCapture() async throws {
        let input = RecoveryInput()
        let probe = FailedDeviceLivenessProbe()
        let controller = makeRecoveryController(input, timeout: nil, deviceLivenessReader: { probe.read($0) })
        _ = try await controller.start(deviceID: 144, deviceName: "Healthy", reason: "recording")
        for _ in 0..<100 {
            controller.noteHardwareTopologyChanged()
        }
        try await waitForTopologyCheck(controller)
        input.emit()
        XCTAssertTrue(probe.deviceIDs.isEmpty)
        XCTAssertEqual(controller.snapshot.phase, .running)
        XCTAssertEqual(input.count("stop"), 0)
        XCTAssertEqual(input.count("invalidate"), 0)
        XCTAssertEqual(input.count("delivered"), 1)
        await controller.shutdown(reason: "test_complete")
    }

    func testGlobalTopologyRemovalClearsFailedCleanupAndAllowsNextRecording() async throws {
        let input = RecoveryInput(block: "start", cleanupFails: true)
        let probe = FailedDeviceLivenessProbe()
        let controller = makeRecoveryController(input, deviceLivenessReader: { probe.read($0) })
        defer { input.release.signal() }
        _ = try? await controller.start(deviceID: 144, deviceName: "Removed", reason: "failed_start")
        input.release.signal()
        try await waitForFailedCleanup(controller)
        try await waitForTopologyCheck(controller)
        XCTAssertTrue(controller.isRecoveringHardware)
        XCTAssertEqual(probe.deviceIDs, [144])

        // This is the actual entry point used by the global HAL device-list
        // listener, after invalidate() has removed all per-device listeners.
        probe.setAlive(false)
        controller.noteHardwareTopologyChanged()
        try await waitForTopologyCheck(controller)
        XCTAssertFalse(controller.isRecoveringHardware)
        let replacement = try await controller.start(deviceID: 144, deviceName: "Replacement", reason: "next_recording")
        input.emit()
        XCTAssertEqual(replacement.phase, .running)
        XCTAssertEqual(input.count("delivered"), 1)
        await controller.shutdown(reason: "test_complete")
    }

    func testUnrelatedTopologyAndUnknownLivenessKeepFailedCleanupBlocked() async throws {
        let input = RecoveryInput(block: "start", cleanupFails: true)
        let probe = FailedDeviceLivenessProbe()
        let controller = makeRecoveryController(input, deviceLivenessReader: { probe.read($0) })
        defer { input.release.signal() }
        _ = try? await controller.start(deviceID: 144, deviceName: "Still connected", reason: "failed_start")
        input.release.signal()
        try await waitForFailedCleanup(controller)
        try await waitForTopologyCheck(controller)
        for alive in [true, nil] as [Bool?] {
            probe.setAlive(alive)
            for _ in 0..<100 {
                controller.noteHardwareTopologyChanged()
            }
            try await waitForTopologyCheck(controller)
            XCTAssertTrue(controller.isRecoveringHardware)
            XCTAssertEqual(input.count("prepare"), 1)
            XCTAssertEqual(input.count("delivered"), 0)
        }
        XCTAssertTrue(probe.deviceIDs.allSatisfy { $0 == 144 })
        XCTAssertLessThan(probe.deviceIDs.count, 10, "Coalesce event bursts instead of querying once per notification")
        await controller.shutdown(reason: "test_complete")
    }

    func testRemovalDuringBlockedNativeWorkWaitsForItsCleanup() async throws {
        let input = RecoveryInput(block: "start", cleanupFails: true)
        let probe = FailedDeviceLivenessProbe(alive: false)
        let controller = makeRecoveryController(input, deviceLivenessReader: { probe.read($0) })
        defer { input.release.signal() }
        _ = try? await controller.start(deviceID: 144, deviceName: "Removed", reason: "failed_start")
        for _ in 0..<100 {
            controller.noteHardwareTopologyChanged()
        }
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertTrue(controller.isRecoveringHardware)
        XCTAssertTrue(probe.deviceIDs.isEmpty, "Do not check or unlock while native startup owns capture")
        XCTAssertEqual(input.count("invalidate"), 0)
        XCTAssertEqual(input.count("prepare"), 1)
        input.release.signal()
        try await waitForRecovery(controller)
        XCTAssertEqual(input.count("invalidate"), 1)
        XCTAssertEqual(probe.deviceIDs, [144])
        await controller.shutdown(reason: "test_complete")
    }

    func testRemovalDuringLivenessQueryRechecksTheLatestTopology() async throws {
        let input = RecoveryInput(block: "start", cleanupFails: true)
        let probe = FailedDeviceLivenessProbe()
        let controller = makeRecoveryController(input, timeout: 1, deviceLivenessReader: { probe.read($0) })
        defer { input.release.signal(); probe.release.signal() }
        let starting = Task { try await controller.start(deviceID: 144, deviceName: "Old", reason: "old_start") }
        try await waitForEvent(input, "start")
        starting.cancel()
        _ = try? await starting.value
        input.release.signal()
        try await waitForFailedCleanup(controller)
        try await waitForTopologyCheck(controller)
        probe.blockNextRead(alive: true)
        controller.noteHardwareTopologyChanged()
        try await probe.waitForReadCount(2)
        probe.setAlive(false)
        controller.noteHardwareTopologyChanged()
        probe.release.signal()
        try await waitForRecovery(controller)
        try await waitForTopologyCheck(controller)
        XCTAssertEqual(probe.deviceIDs.count, 3, "Recheck after the in-flight query returns an older snapshot")
        XCTAssertEqual(controller.snapshot.phase, .empty)
        XCTAssertEqual(input.count("prepare"), 1)
        await controller.shutdown(reason: "test_complete")
    }

    func testLateLivenessResultCannotClearOrStopNewCapture() async throws {
        let input = RecoveryInput(block: "start", cleanupFails: true)
        let probe = FailedDeviceLivenessProbe()
        let controller = makeRecoveryController(input, timeout: 1, deviceLivenessReader: { probe.read($0) })
        defer { input.release.signal(); probe.release.signal() }
        let starting = Task { try await controller.start(deviceID: 144, deviceName: "Old", reason: "old_start") }
        try await waitForEvent(input, "start")
        starting.cancel()
        _ = try? await starting.value
        input.release.signal()
        try await waitForFailedCleanup(controller)
        try await waitForTopologyCheck(controller)
        let oldGeneration = controller.snapshot.generation
        probe.blockNextRead(alive: false)
        controller.noteHardwareTopologyChanged()
        try await probe.waitForReadCount(2)
        // A valid per-device signal wins the race and admits a new generation.
        await controller.simulateStoppedHardwareNotificationForTesting(generation: oldGeneration, reason: "device_is_alive")
        let replacement = try await controller.start(deviceID: 144, deviceName: "New", reason: "replacement")
        probe.release.signal()
        try await waitForTopologyCheck(controller)
        input.emit()
        XCTAssertGreaterThan(replacement.generation, oldGeneration)
        XCTAssertEqual(controller.snapshot.phase, .running)
        XCTAssertEqual(input.count("invalidate"), 1)
        XCTAssertEqual(input.count("delivered"), 1)
        await controller.shutdown(reason: "test_complete")
    }

    func testBlockedTopologyQueryDoesNotUnlockAndShutdownCannotBeReversed() async throws {
        let input = RecoveryInput(block: "start", cleanupFails: true)
        let probe = FailedDeviceLivenessProbe()
        let controller = makeRecoveryController(input, deviceLivenessReader: { probe.read($0) })
        defer { input.release.signal(); probe.release.signal() }
        _ = try? await controller.start(deviceID: 144, deviceName: "Old", reason: "failed_start")
        input.release.signal()
        try await waitForFailedCleanup(controller)
        try await waitForTopologyCheck(controller)
        probe.blockNextRead(alive: false)
        controller.noteHardwareTopologyChanged()
        try await probe.waitForReadCount(2)
        try await waitForTopologyCheck(controller)
        XCTAssertTrue(controller.isRecoveringHardware, "Timed-out liveness is unknown, not proof of removal")
        await controller.shutdown(reason: "test_complete")
        probe.release.signal()
        controller.noteHardwareTopologyChanged()
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertTrue(controller.isRecoveringHardware)
        XCTAssertEqual(input.count("prepare"), 1)
        XCTAssertEqual(input.count("delivered"), 0)
    }

    func testDisplayTopologyChangeRefreshesUnchangedPreparedInputOnlyOnce() async throws {
        let input = RecoveryInput()
        let controller = makeDefaultRecoveryController(input)
        let old = try await controller.prepare(deviceID: 144, deviceName: "Test", reason: "before_display")
        for _ in 0..<100 {
            controller.noteHardwareTopologyChanged()
        }
        // Even a prewarm during topology churn is refreshed at actual demand.
        _ = try await controller.prepare(deviceID: 144, deviceName: "Test", reason: "idle_prewarm")
        XCTAssertEqual(input.count("invalidate"), 0)
        let fresh = try await controller.start(deviceID: 144, deviceName: "Test", reason: "after_display")
        XCTAssertGreaterThan(fresh.generation, old.generation)
        XCTAssertEqual(input.count("prepare"), 2)
        XCTAssertEqual(input.count("invalidate"), 1)
        input.emit()
        XCTAssertEqual(input.count("delivered"), 1)
        _ = await controller.stop(retainPrepared: true, reason: "stop")
        let reused = try await controller.start(deviceID: 144, deviceName: "Test", reason: "ordinary_next_start")
        XCTAssertEqual(reused.generation, fresh.generation)
        XCTAssertEqual(input.count("prepare"), 2)
        XCTAssertEqual(input.count("invalidate"), 1)
        await controller.shutdown(reason: "test_complete")
    }

    func testDisplayChangeDoesNotInterruptRunningAudioButRefreshesAfterStop() async throws {
        let input = RecoveryInput()
        let controller = makeDefaultRecoveryController(input)
        let running = try await controller.start(deviceID: 144, deviceName: "Test", reason: "running")
        controller.noteHardwareTopologyChanged()
        input.emit()
        XCTAssertEqual(input.count("delivered"), 1)
        XCTAssertEqual(input.count("stop"), 0)
        XCTAssertEqual(input.count("invalidate"), 0)
        XCTAssertEqual(controller.snapshot.phase, .running)
        _ = await controller.stop(retainPrepared: true, reason: "user_stop")
        let fresh = try await controller.start(deviceID: 144, deviceName: "Test", reason: "next_start")
        XCTAssertGreaterThan(fresh.generation, running.generation)
        await controller.shutdown(reason: "test_complete")
    }

    func testRunningPreviewHandoffDoesNotDiscardOpeningAudioAfterDisplayChange() async throws {
        let input = RecoveryInput()
        let controller = makeDefaultRecoveryController(input)
        let preview = try await controller.start(deviceID: 144, deviceName: "Test", reason: "preview")
        controller.noteHardwareTopologyChanged()
        let handoff = try await controller.start(deviceID: 144, deviceName: "Test", reason: "handoff")
        input.emit()
        XCTAssertEqual(handoff.generation, preview.generation)
        XCTAssertEqual(input.count("start"), 1)
        XCTAssertEqual(input.count("stop"), 0)
        XCTAssertEqual(input.count("invalidate"), 0)
        XCTAssertEqual(input.count("delivered"), 1)
        _ = await controller.stop(retainPrepared: true, reason: "handoff_recording_stopped")
        let next = try await controller.start(deviceID: 144, deviceName: "Test", reason: "after_handoff")
        XCTAssertGreaterThan(next.generation, handoff.generation, "Handoff must preserve the pending topology rebuild")
        XCTAssertEqual(input.count("invalidate"), 1)
        XCTAssertEqual(input.count("start"), 2)
        await controller.shutdown(reason: "test_complete")
    }

    func testCancelledStartupDiscoveryReturnsWhileHALIsBlockedAndLeavesCaptureAlone() async throws {
        let input = RecoveryInput(block: "query")
        defer { input.release.signal() }
        let controller = DirectCoreAudioLifecycleController(
            packetHandler: { _, _, _, _, _ in input.record("delivered") },
            inputFactory: { _, handler in input.setHandler(handler); return input },
            fingerprintReader: { _ in input.formatFingerprint },
            installsHardwareListeners: false,
            deviceSnapshotReader: { _ in input.perform("query"); return .init(devices: [], defaultInputUID: nil) },
            onFormatInvalidated: { _ in }
        )
        _ = try await controller.start(deviceID: 144, deviceName: "Test", reason: "existing_capture")
        let query = Task { try await controller.readCaptureDeviceSnapshot() }
        try await waitForEvent(input, "query")
        let began = ProcessInfo.processInfo.systemUptime
        query.cancel()
        do { _ = try await query.value; XCTFail("Cancelled discovery must fail") } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - began, 0.2)
        input.emit()
        XCTAssertEqual(input.count("delivered"), 1)
        XCTAssertEqual(input.count("invalidate"), 0)
        XCTAssertFalse(controller.isRecoveringHardware)
        do { _ = try await controller.readCaptureDeviceSnapshot(); XCTFail("Do not pile up blocked queries") } catch { XCTAssertTrue(error is BoundedAudioHardwareQueue.Failure) }
        XCTAssertEqual(input.count("query"), 1)
        input.release.signal()
        await controller.shutdown(reason: "test_complete")
    }

    func testFailedHardwareRetirementWaitHasDeadlineWithoutStartingReplacement() async throws {
        let input = RecoveryInput(block: "start")
        defer { input.release.signal() }
        let controller = makeRecoveryController(input, timeout: 0.08)
        _ = try? await controller.start(deviceID: 144, deviceName: "Test", reason: "blocked")
        let began = ProcessInfo.processInfo.systemUptime
        let available = await controller.waitForPendingHardwareRetirement()
        XCTAssertFalse(available)
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - began, 0.5)
        XCTAssertEqual(input.count("start"), 1)
        XCTAssertEqual(input.count("invalidate"), 0)
        input.release.signal()
        try await waitForRecovery(controller)
        await controller.shutdown(reason: "test_complete")
    }

    func testAbnormalStopReleasesBlockedStartOnceAndRejectsLateGenerationEvents() async throws {
        let input = RecoveryInput(block: "start")
        defer { input.release.signal() }
        let controller = DirectCoreAudioLifecycleController(
            packetHandler: { _, _, _, _, _ in input.record("delivered") },
            inputFactory: { _, handler in input.setHandler(handler); return input },
            fingerprintReader: { _ in input.formatFingerprint },
            installsHardwareListeners: false,
            onFormatInvalidated: { _ in input.record("notification") }
        )
        let starting = Task { try await controller.start(deviceID: 144, deviceName: "Test", reason: "blocked") }
        try await waitForEvent(input, "start")
        let generation = controller.snapshot.generation
        let began = ProcessInfo.processInfo.systemUptime
        for _ in 0..<100 {
            controller.simulateAbnormalStopNotificationForTesting(generation: generation)
        }
        do { _ = try await starting.value; XCTFail("Known failed startup must release its caller") } catch { XCTAssertTrue(error is BoundedAudioHardwareQueue.Failure) }
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - began, 0.2)
        XCTAssertEqual(input.count("notification"), 1)
        XCTAssertEqual(input.count("invalidate"), 0, "Native startup still owns the resources")
        XCTAssertEqual(input.count("open"), 0)
        _ = try? await controller.start(deviceID: 144, deviceName: "Test", reason: "unsafe_retry")
        XCTAssertEqual(input.count("start"), 1)
        input.release.signal()
        try await waitForRecovery(controller)
        let fresh = try await controller.start(deviceID: 144, deviceName: "Test", reason: "safe_retry")
        XCTAssertGreaterThan(fresh.generation, generation)
        controller.simulateAbnormalStopNotificationForTesting(generation: generation)
        XCTAssertEqual(input.count("notification"), 1)
        XCTAssertEqual(controller.snapshot.phase, .running)
        input.emit()
        XCTAssertEqual(input.count("delivered"), 1)
        await controller.shutdown(reason: "test_complete")
    }
}

/// This same class is also run against the original controller for comparison.
final class NormalAudioCaptureCompatibilityTests: XCTestCase {
    func testHealthySlowHardwareOperationsDoNotTimeOut() async throws {
        // Each fake has a private queue, no hardware listeners and no shared state.
        // Keep the real five- and ten-second boundaries without adding the waits.
        try await withThrowingTaskGroup(of: Void.self) { group in
            for (operation, delay) in [("start", 5.2), ("start", 10.0), ("post_start_fingerprint", 5.2), ("stop", 5.2)] {
                group.addTask {
                    let input = RecoveryInput(delays: [operation: delay])
                    let controller = makeDefaultRecoveryController(input)
                    let scenario = "slow \(operation) (\(delay)s)"
                    let started = try await controller.start(deviceID: 144, deviceName: "Test", reason: scenario)
                    XCTAssertEqual(started.phase, .running, scenario)
                    XCTAssertEqual(input.count("open"), 1, scenario)
                    input.emit()
                    XCTAssertEqual(input.count("delivered"), 1, scenario)
                    let stopped = await controller.stop(retainPrepared: true, reason: scenario)
                    XCTAssertEqual(stopped.status, noErr, scenario)
                    XCTAssertTrue(stopped.retainedPreparedCapture, scenario)
                    XCTAssertGreaterThan(input.count(operation), 0, scenario)
                    XCTAssertEqual(input.count("invalidate"), 0, scenario)
                    await controller.shutdown(reason: "test_complete")
                }
            }
            try await group.waitForAll()
        }
    }

    func testFiftyHealthyPreparedStartStopCyclesRetainOneInput() async throws {
        let input = RecoveryInput()
        let controller = makeDefaultRecoveryController(input)
        _ = try await controller.prepare(deviceID: 144, deviceName: "Test", reason: "prewarm")
        for cycle in 1...50 {
            let started = try await controller.start(deviceID: 144, deviceName: "Test", reason: "normal_start")
            XCTAssertEqual(started.phase, .running)
            input.emit()
            XCTAssertEqual(input.count("delivered"), cycle)
            let stopped = await controller.stop(retainPrepared: true, reason: "normal_stop")
            XCTAssertEqual(stopped.status, noErr)
            XCTAssertTrue(stopped.retainedPreparedCapture)
            XCTAssertFalse(input.isRunning)
        }
        XCTAssertEqual(input.count("prepare"), 1)
        XCTAssertEqual(input.count("start"), 50)
        XCTAssertEqual(input.count("stop"), 50)
        XCTAssertEqual(input.count("invalidate"), 0)
        await controller.shutdown(reason: "test_complete")
    }
}

private func makeDefaultRecoveryController(_ input: RecoveryInput) -> DirectCoreAudioLifecycleController {
    DirectCoreAudioLifecycleController(
        packetHandler: { _, _, _, _, _ in input.record("delivered") },
        inputFactory: { _, handler in input.perform("prepare"); input.setHandler(handler); return input },
        fingerprintReader: { _ in
            if input.isRunning { input.perform("post_start_fingerprint") }
            return input.formatFingerprint
        },
        installsHardwareListeners: false,
        onFormatInvalidated: { _ in }
    )
}

private func makeRecoveryController(
    _ input: RecoveryInput,
    timeout: TimeInterval? = 0.08,
    deviceLivenessReader: @escaping @Sendable (AudioObjectID) -> Bool? = { _ in true }
) -> DirectCoreAudioLifecycleController {
    DirectCoreAudioLifecycleController(
        packetHandler: { _, _, _, _, _ in input.record("delivered") },
        inputFactory: { _, handler in
            input.perform("prepare")
            input.setHandler(handler)
            return input
        },
        fingerprintReader: { _ in
            if input.isRunning { input.perform("post_start_fingerprint") }
            return input.formatFingerprint
        },
        installsHardwareListeners: false,
        operationTimeout: timeout,
        deviceLivenessReader: deviceLivenessReader,
        onFormatInvalidated: { _ in }
    )
}

private func waitForRecovery(_ controller: DirectCoreAudioLifecycleController) async throws {
    for _ in 0..<1000 {
        if controller.isRecoveringHardware == false { return }
        try await Task.sleep(nanoseconds: 1_000_000)
    }
    XCTFail("Serialized recovery did not finish after releasing native hardware")
}

private func waitForEvent(_ input: RecoveryInput, _ event: String) async throws {
    for _ in 0..<1000 {
        if input.count(event) > 0 { return }
        try await Task.sleep(nanoseconds: 1_000_000)
    }
    XCTFail("Native operation did not enter: \(event)")
}

private final nonisolated class RecoveryInput: DirectCoreAudioInputControlling, @unchecked Sendable {
    let deviceID: AudioObjectID
    let sampleRate: Double = 48_000
    let hardwareBufferFrameSize: UInt32 = 512
    let release = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private let blockedOperation: String?
    private let cleanupFails: Bool
    private let delays: [String: TimeInterval]
    private let automaticPCM: Bool
    private var events: [String: Int] = [:]
    private var running = false
    private var handler: DirectCoreAudioPacketHandler?

    init(deviceID: AudioObjectID = 144, block: String? = nil, cleanupFails: Bool = false, delays: [String: TimeInterval] = [:], automaticPCM: Bool = false) {
        self.deviceID = deviceID
        self.blockedOperation = block
        self.cleanupFails = cleanupFails
        self.delays = delays
        self.automaticPCM = automaticPCM
    }

    var formatFingerprint: DirectCoreAudioFormatFingerprint {
        DirectCoreAudioFormatFingerprint(
            deviceID: self.deviceID,
            streamID: self.deviceID + 1,
            virtualFormat: DirectCoreAudioStreamFormatFingerprint(AudioStreamBasicDescription(
                mSampleRate: 48_000,
                mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                mBytesPerPacket: 4,
                mFramesPerPacket: 1,
                mBytesPerFrame: 4,
                mChannelsPerFrame: 1,
                mBitsPerChannel: 32,
                mReserved: 0
            )),
            physicalFormat: nil,
            inputBufferChannels: [1],
            nominalSampleRate: 48_000,
            bufferFrameSize: 512,
            variableBufferFrameSizeMaximum: nil,
            dataSourceID: nil
        )
    }

    var isRunning: Bool { self.lock.withLock { self.running } }
    var droppedPacketCount: UInt64 { 0 }
    func count(_ event: String) -> Int { self.lock.withLock { self.events[event, default: 0] } }
    func record(_ event: String) { self.lock.withLock { self.events[event, default: 0] += 1 } }
    func setHandler(_ handler: @escaping DirectCoreAudioPacketHandler) { self.lock.withLock { self.handler = handler } }

    func perform(_ event: String) {
        let count = self.lock.withLock {
            self.events[event, default: 0] += 1
            return self.events[event, default: 0]
        }
        if event == self.blockedOperation, count == 1 {
            // A broken watchdog fails the timing assertions without hanging the test runner.
            _ = self.release.wait(timeout: .now() + 3)
        }
        if let delay = self.delays[event] { Thread.sleep(forTimeInterval: delay) }
    }

    func start() throws {
        self.perform("start")
        self.lock.withLock { self.running = true }
    }

    func stop() -> OSStatus {
        self.perform("stop")
        self.lock.withLock { self.running = false }
        return noErr
    }

    func invalidate() -> OSStatus {
        self.perform("invalidate")
        self.lock.withLock { self.running = false }
        return self.cleanupFails ? kAudioHardwareUnspecifiedError : noErr
    }

    func markFormatDirty() {}
    func openPacketGateIfClean() -> Bool {
        self.record("open")
        if self.automaticPCM { self.emit() }
        return true
    }

    func emit(samples: [Float] = [Float](repeating: 0.5, count: 48), hostTime: UInt64 = 0) {
        let handler = self.lock.withLock { self.handler }
        samples.withUnsafeBufferPointer { buffer in
            guard let baseAddress = buffer.baseAddress else { return }
            handler?(baseAddress, buffer.count, 48_000, hostTime, 0)
        }
    }
}

#if canImport(FluidVoice_Debug)
final class AudioRouteRecoveryIntegrationTests: XCTestCase {
    // Pronunciation features are opt-in in the app; these tests exercise the enabled paths.
    private var priorSharedFeaturesFlag: Any?

    override func setUp() {
        super.setUp()
        self.priorSharedFeaturesFlag = UserDefaults.standard.object(forKey: "DictionarySharedFeatureMatcherEnabled")
        UserDefaults.standard.set(true, forKey: "DictionarySharedFeatureMatcherEnabled")
    }

    override func tearDown() {
        UserDefaults.standard.set(self.priorSharedFeaturesFlag, forKey: "DictionarySharedFeatureMatcherEnabled")
        super.tearDown()
    }

    @MainActor
    func testSpellingTrainingStartsWithPronunciationOffAndKeepsSettings() async throws {
        UserDefaults.standard.set(false, forKey: "DictionarySharedFeatureMatcherEnabled")
        try await withASRRecoveryFixture(queryDelay: 0) { fixture in
            await fixture.service.stopWithoutTranscription()
            fixture.service.micStatus = .authorized
            let outcome = await fixture.service.start(forDictionaryTraining: true, requiresPronunciation: false)
            XCTAssertEqual(outcome, .started)
            XCTAssertTrue(fixture.service.isRunning)
            XCTAssertFalse(DictionaryMatcherExperiment.sharedFeaturesEnabled)
            fixture.assertSettingsPreserved()
            await fixture.service.stopWithoutTranscription()
        }
    }

    @MainActor
    func testPronunciationOnlyTrainingStillRejectsDisabledSwitch() async throws {
        UserDefaults.standard.set(false, forKey: "DictionarySharedFeatureMatcherEnabled")
        try await withASRRecoveryFixture(queryDelay: 0) { fixture in
            await fixture.service.stopWithoutTranscription()
            fixture.service.micStatus = .authorized
            let outcome = await fixture.service.start(forDictionaryTraining: true)
            XCTAssertEqual(outcome, .failed)
            XCTAssertFalse(fixture.service.isRunning)
            XCTAssertFalse(fixture.service.isStarting)
            fixture.assertSettingsPreserved()
        }
    }

    @MainActor
    func testSpellingTrainingSurvivesPronunciationSwitchDuringStartup() async throws {
        try await withASRRecoveryFixture(queryDelay: 0.2) { fixture in
            await fixture.service.stopWithoutTranscription()
            fixture.service.micStatus = .authorized
            let starting = Task { await fixture.service.start(forDictionaryTraining: true, requiresPronunciation: false) }
            for _ in 0..<200 {
                if fixture.service.isStarting { break }
                try await Task.sleep(nanoseconds: 1_000_000)
            }
            XCTAssertTrue(fixture.service.isStarting)
            DictionaryMatcherExperiment.setEnabled(false)
            await fixture.service.cancelPendingPronunciationTrainingStart()
            let outcome = await starting.value
            XCTAssertEqual(outcome, .started)
            XCTAssertTrue(fixture.service.isRunning)
            fixture.assertSettingsPreserved()
            await fixture.service.stopWithoutTranscription()
        }
    }

    @MainActor
    func testStartupTriesNewMicrophoneMissingFromDeviceCache() async throws {
        try await withASRRecoveryFixture(queryDelay: 0) { fixture in
            await fixture.service.stopWithoutTranscription()
            fixture.service.micStatus = .authorized
            fixture.hardware.enableNewFallback()
            let outcome = await fixture.service.start(forDictionaryTraining: true)
            XCTAssertEqual(outcome, .started)
            XCTAssertTrue(fixture.service.isRunning)
            XCTAssertEqual(fixture.controller.snapshot.deviceID, 300)
            XCTAssertEqual(fixture.hardware.resolutionAttempts, [100, 100, 300])
            XCTAssertEqual(fixture.hardware.startCount(deviceID: 300), 1)
            fixture.assertSettingsPreserved()
            await fixture.service.stopWithoutTranscription()
        }
    }

    @MainActor
    func testActiveRecoveryTriesNewMicrophoneMissingFromDeviceCache() async throws {
        try await withASRRecoveryFixture(queryDelay: 0) { fixture in
            fixture.hardware.enableNewFallback()
            fixture.service.triggerAudioRouteRecoveryForTesting()
            try await fixture.waitForRecoveryAttempt()
            XCTAssertEqual(fixture.controller.snapshot.deviceID, 300)
            XCTAssertEqual(fixture.hardware.resolutionAttempts, [100, 100, 300])
            XCTAssertEqual(fixture.hardware.startCount(deviceID: 300), 1)
            fixture.assertSessionPreserved()
        }
    }

    @MainActor
    func testFreshSnapshotBudgetStopsAfterAllStartupInputsFail() async throws {
        try await withASRRecoveryFixture(queryDelay: 0) { fixture in
            await fixture.service.stopWithoutTranscription()
            fixture.service.micStatus = .authorized
            fixture.hardware.enableNewFallback(fails: true)
            let outcome = await fixture.service.start(forDictionaryTraining: true)
            XCTAssertEqual(outcome, .failed)
            XCTAssertFalse(fixture.service.isRunning)
            XCTAssertFalse(fixture.service.isStarting)
            XCTAssertTrue(fixture.service.showError)
            XCTAssertEqual(fixture.hardware.resolutionAttempts, [100, 100, 300])
            XCTAssertEqual(fixture.hardware.startCount(deviceID: 300), 0)
            fixture.assertSettingsPreserved()
        }
    }

    @MainActor
    func testFreshSnapshotBudgetStopsAfterAllRecoveryInputsFail() async throws {
        try await withASRRecoveryFixture(queryDelay: 0) { fixture in
            fixture.hardware.enableNewFallback(fails: true)
            fixture.service.triggerAudioRouteRecoveryForTesting()
            try await fixture.waitForRecoveryAttempt()
            XCTAssertFalse(fixture.service.isRunning)
            XCTAssertFalse(fixture.service.audioRouteRecoveryStateForTesting.acceptingPCM)
            XCTAssertTrue(fixture.service.showError)
            XCTAssertEqual(fixture.hardware.resolutionAttempts, [100, 100, 300])
            XCTAssertEqual(fixture.hardware.startCount(deviceID: 300), 0)
            fixture.assertSettingsPreserved()
        }
    }

    @MainActor
    func testLostMicrophoneLetsTheRecordingOwnerFinishWithTheCapturedAudio() async throws {
        try await withASRRecoveryFixture(queryDelay: 0) { fixture in
            let owner = UUID()
            let profiles = PrivateProfileService.shared
            XCTAssertNil(profiles.captureStopHandlerID, "Another test left a recording owner")
            defer { profiles.clearCaptureStopHandler(id: owner) }
            var samplesAtOwnerStop: [Float] = []
            let ownerFinished = self.expectation(description: "The owner finishes its recording")
            XCTAssertTrue(profiles.installCaptureStopHandler(id: owner) {
                samplesAtOwnerStop = fixture.service.audioRouteRecoveryStateForTesting.samples
                _ = await fixture.service.stop()
                profiles.clearCaptureStopHandler(id: owner)
                ownerFinished.fulfill()
            })

            fixture.hardware.enableNewFallback(fails: true)
            fixture.service.triggerAudioRouteRecoveryForTesting()
            await self.fulfillment(of: [ownerFinished], timeout: 10)

            XCTAssertEqual(Array(samplesAtOwnerStop.prefix(3)), [0.125, 0.25, 0.375])
            XCTAssertEqual(fixture.provider.transcriptionCalls, 1, "Words said before the loss must be recognized")
            XCTAssertFalse(fixture.service.isRunning)
            XCTAssertFalse(profiles.hasRetainedCaptureStopHandler, "The next recording must be admitted")
            XCTAssertTrue(fixture.service.showError)
            XCTAssertEqual(fixture.service.errorTitle, "Recording Stopped")
        }
    }

    @MainActor
    func testStopAfterALostMicrophoneDoesNotWaitForABlockedNativeStop() async throws {
        let input = RecoveryInput(deviceID: 200, block: "stop", automaticPCM: true)
        defer { input.release.signal() }
        try await withASRRecoveryFixture(queryDelay: 0, externalInput: input, operationTimeout: 0.4) { fixture in
            let owner = UUID()
            let profiles = PrivateProfileService.shared
            XCTAssertNil(profiles.captureStopHandlerID, "Another test left a recording owner")
            defer { profiles.clearCaptureStopHandler(id: owner) }
            let ownerFinished = self.expectation(description: "The owner's Stop returns")
            XCTAssertTrue(profiles.installCaptureStopHandler(id: owner) {
                _ = await fixture.service.stop()
                profiles.clearCaptureStopHandler(id: owner)
                ownerFinished.fulfill()
            })

            await fixture.service.failAudioRouteRecoveryForTesting()
            XCTAssertFalse(fixture.service.audioRouteRecoveryStateForTesting.recovering)
            // The injected native stop stays blocked for three seconds, a real one could stay so for good.
            await self.fulfillment(of: [ownerFinished], timeout: 2)

            XCTAssertTrue(input.isRunning, "The native stop must still be blocked here")
            XCTAssertFalse(fixture.service.isRunning)
            XCTAssertEqual(fixture.provider.transcriptionCalls, 1, "Words said before the loss must be recognized")
            input.release.signal()
        }
    }

    @MainActor
    func testLostMicrophoneIsAnnouncedOnceTheRecordingHasStopped() async throws {
        for dismissedBeforeStop in [false, true] {
            try await withASRRecoveryFixture(queryDelay: 0) { fixture in
                let owner = UUID()
                let profiles = PrivateProfileService.shared
                XCTAssertNil(profiles.captureStopHandlerID, "Another test left a recording owner")
                defer { profiles.clearCaptureStopHandler(id: owner) }
                // The menu bar opens the main window only when the recording is no longer running.
                var runningAtAnnouncement: [Bool] = []
                let observation = fixture.service.audioCaptureFailurePresented.sink {
                    runningAtAnnouncement.append(fixture.service.isRunning)
                }
                defer { observation.cancel() }
                var announcedWhenStopReturned = 0
                let ownerFinished = self.expectation(description: "The owner finishes its recording")
                XCTAssertTrue(profiles.installCaptureStopHandler(id: owner) {
                    if dismissedBeforeStop { fixture.service.showError = false }
                    _ = await fixture.service.stop()
                    announcedWhenStopReturned = runningAtAnnouncement.count
                    profiles.clearCaptureStopHandler(id: owner)
                    ownerFinished.fulfill()
                })

                await fixture.service.failAudioRouteRecoveryForTesting()
                XCTAssertTrue(fixture.service.showError, "An open main window shows the error at once")
                await self.fulfillment(of: [ownerFinished], timeout: 10)

                XCTAssertEqual(runningAtAnnouncement, dismissedBeforeStop ? [] : [false])
                XCTAssertEqual(announcedWhenStopReturned, runningAtAnnouncement.count,
                               "The announcement must not wait for the text to be processed")
            }
        }
    }

    @MainActor
    func testFailedRecoveryCancelsWaitingRetryAndResumesMediaBeforeNativeCleanup() async throws {
        let input = RecoveryInput(deviceID: 100, block: "start", automaticPCM: true)
        defer { input.release.signal() }
        try await withASRRecoveryFixture(queryDelay: 0, builtInInput: input) { fixture in
            await fixture.service.stopWithoutTranscription()
            fixture.service.micStatus = .authorized
            let first = Task { await fixture.service.start(forDictionaryTraining: true) }
            try await fixture.waitForBuiltInStartCount(1)
            await fixture.service.cancelPendingAudioCaptureStart(reason: "injected_user_cancel")
            let firstOutcome = await first.value
            XCTAssertEqual(firstOutcome, .failed)
            XCTAssertTrue(fixture.controller.isRecoveringHardware)

            let transport = RecoveryMediaTransport()
            let media = MediaPlaybackService(transport: transport, settle: {})
            fixture.service.useMediaPlaybackForTesting(media)
            SettingsStore.shared.pauseMediaDuringTranscription = true
            let retry = Task { await fixture.service.start(forDictionaryTraining: true) }
            for _ in 0..<200 {
                if await transport.commands == [.pause] { break }
                try await Task.sleep(nanoseconds: 1_000_000)
            }
            await media.waitUntilSettled()
            let paused = await transport.commands
            XCTAssertEqual(paused, [.pause])
            XCTAssertTrue(fixture.service.isStarting)
            var failurePresentations = 0
            let observation = fixture.service.audioCaptureFailurePresented.sink {
                failurePresentations += 1
                XCTAssertTrue(fixture.service.showError)
                XCTAssertEqual(fixture.service.errorTitle, "Recording Stopped")
            }
            defer { observation.cancel() }
            await fixture.service.failAudioRouteRecoveryForTesting()
            let retryOutcome = await retry.value
            await media.waitUntilSettled()
            XCTAssertEqual(retryOutcome, .failed)
            XCTAssertFalse(fixture.service.isStarting)
            XCTAssertFalse(fixture.service.isRunning)
            XCTAssertTrue(fixture.service.showError)
            XCTAssertEqual(failurePresentations, 1)
            XCTAssertTrue(fixture.controller.isRecoveringHardware)
            XCTAssertEqual(fixture.hardware.startCount(deviceID: 100), 1)
            let resumed = await transport.commands
            XCTAssertEqual(resumed, [.pause, .play])
            // The retry and playback must finish while the native start is still parked.
            XCTAssertEqual(input.count("invalidate"), 0)
            input.release.signal()
            try await waitForRecovery(fixture.controller)
            let afterDrain = await transport.commands
            XCTAssertEqual(afterDrain, [.pause, .play], "Late cleanup must not change playback or restart recording")
            XCTAssertFalse(fixture.service.isRunning)
            fixture.assertSettingsPreserved()
        }
    }

    @MainActor
    func testStaleRecoveryFailureCannotStopNewRecordingOrResumeItsMedia() async throws {
        try await withASRRecoveryFixture(queryDelay: 0) { fixture in
            await fixture.service.stopWithoutTranscription()
            fixture.service.micStatus = .authorized
            let transport = RecoveryMediaTransport()
            let media = MediaPlaybackService(transport: transport, settle: {})
            fixture.service.useMediaPlaybackForTesting(media)
            SettingsStore.shared.pauseMediaDuringTranscription = true
            let outcome = await fixture.service.start(forDictionaryTraining: true)
            XCTAssertEqual(outcome, .started)
            await media.waitUntilSettled()
            var failurePresentations = 0
            let observation = fixture.service.audioCaptureFailurePresented.sink { failurePresentations += 1 }
            defer { observation.cancel() }
            await fixture.service.failAudioRouteRecoveryForTesting(stale: true)
            await media.waitUntilSettled()
            XCTAssertTrue(fixture.service.isRunning)
            XCTAssertFalse(fixture.service.showError)
            XCTAssertEqual(failurePresentations, 0)
            let commands = await transport.commands
            XCTAssertEqual(commands, [.pause])
            await fixture.service.stopWithoutTranscription()
            await media.waitUntilSettled()
            let stopped = await transport.commands
            XCTAssertEqual(stopped, [.pause, .play])
            fixture.assertSettingsPreserved()
        }
    }

    @MainActor
    func testCancelDuringSlowStartupDiscoveryKeepsMainThreadResponsive() async throws {
        try await withASRRecoveryFixture(queryDelay: 0.6) { fixture in
            await fixture.service.stopWithoutTranscription()
            fixture.service.micStatus = .authorized
            var failurePresentations = 0
            let observation = fixture.service.audioCaptureFailurePresented.sink { failurePresentations += 1 }
            defer { observation.cancel() }
            let starting = Task { await fixture.service.start(forDictionaryTraining: true) }
            for _ in 0..<200 {
                if fixture.hardware.queryCount > 0 { break }
                try await Task.sleep(nanoseconds: 1_000_000)
            }
            XCTAssertEqual(fixture.hardware.queryCount, 1)
            let began = ProcessInfo.processInfo.systemUptime
            await fixture.service.cancelPendingAudioCaptureStart(reason: "cancel_during_device_query")
            let outcome = await starting.value
            let elapsed = ProcessInfo.processInfo.systemUptime - began
            print("MONITOR_RECOVERY_TEST cancelled_discovery_release_ms=\(elapsed * 1000)")
            XCTAssertLessThan(elapsed, 0.2)
            XCTAssertEqual(outcome, .failed)
            XCTAssertFalse(fixture.service.isStarting)
            XCTAssertFalse(fixture.service.isRunning)
            XCTAssertFalse(fixture.service.showError)
            XCTAssertEqual(failurePresentations, 0)
            try await Task.sleep(nanoseconds: 650_000_000)
            XCTAssertEqual(fixture.hardware.startCount(deviceID: 100), 0)
            fixture.assertSettingsPreserved()
        }
    }

    @MainActor
    func testCancellingCallerTaskCancelsNativeStartupAndStaysQuiet() async throws {
        try await withASRRecoveryFixture(queryDelay: 0, builtInStartDelay: 0.15) { fixture in
            await fixture.service.stopWithoutTranscription()
            fixture.service.micStatus = .authorized
            let starting = Task { await fixture.service.start(forDictionaryTraining: true) }
            try await fixture.waitForBuiltInStartCount(1)
            starting.cancel()
            let outcome = await starting.value
            XCTAssertEqual(outcome, .failed)
            try await Task.sleep(nanoseconds: 250_000_000)
            XCTAssertFalse(fixture.service.isRunning)
            XCTAssertFalse(fixture.service.isStarting)
            XCTAssertFalse(fixture.service.showError)
            XCTAssertEqual(fixture.hardware.startCount(deviceID: 100), 1)
            fixture.assertSettingsPreserved()
        }
    }

    @MainActor
    func testTwentyEarlyCancelsNeverStartRecordingAfterCancelReturns() async throws {
        try await withASRRecoveryFixture(queryDelay: 0, builtInStartDelay: 0.01) { fixture in
            await fixture.service.stopWithoutTranscription()
            fixture.service.micStatus = .authorized
            for _ in 0..<20 {
                let starting = Task { await fixture.service.start(forDictionaryTraining: true) }
                for _ in 0..<1000 {
                    if fixture.service.isStarting { break }
                    await Task.yield()
                }
                XCTAssertTrue(fixture.service.isStarting)
                await fixture.service.stopWithoutTranscription()
                _ = await starting.value
                let startsAtCancel = fixture.hardware.startCount(deviceID: 100)
                try await Task.sleep(nanoseconds: 20_000_000)
                XCTAssertFalse(fixture.service.isRunning)
                XCTAssertFalse(fixture.service.isStarting)
                XCTAssertFalse(fixture.service.showError)
                XCTAssertEqual(fixture.hardware.startCount(deviceID: 100), startsAtCancel)
            }
            fixture.assertSettingsPreserved()
        }
    }

    @MainActor
    func testRepeatedOrdinaryStartsAndStopsKeepRecoveryIdle() async throws {
        try await withASRRecoveryFixture(queryDelay: 0) { fixture in
            await fixture.service.stopWithoutTranscription()
            fixture.service.micStatus = .authorized
            // Cover first use and reuse here. The controller stress test runs 50 cycles.
            let cycles = 3
            for _ in 0..<cycles {
                let outcome = await fixture.service.start(forDictionaryTraining: true)
                XCTAssertEqual(outcome, .started)
                XCTAssertTrue(fixture.service.isRunning)
                XCTAssertFalse(fixture.service.audioRouteRecoveryStateForTesting.pending)
                var stoppedCallbacks = 0
                _ = await fixture.service.stop(onCaptureStopped: { stoppedCallbacks += 1 }, forDictionaryTraining: true)
                // Stop can return before the admitted provider's async cleanup.
                // The next ordinary capture begins only after that owner retires.
                try await fixture.waitForDictationRetirement()
                XCTAssertEqual(stoppedCallbacks, 1)
                XCTAssertFalse(fixture.service.isRunning)
                XCTAssertFalse(fixture.service.isStarting)
                XCTAssertFalse(fixture.service.showError)
                fixture.assertSettingsPreserved()
            }
            XCTAssertEqual(fixture.hardware.startCount(deviceID: 100), cycles)
            XCTAssertEqual(fixture.provider.transcriptionCalls, cycles)
            XCTAssertEqual(fixture.provider.completedAdmissions, cycles)
        }
    }

    @MainActor
    func testOrdinarySlowStartBeyondFiveSecondsStillReachesFirstPCM() async throws {
        try await withASRRecoveryFixture(queryDelay: 0, builtInStartDelay: 5.2) { fixture in
            await fixture.service.stopWithoutTranscription()
            fixture.service.micStatus = .authorized
            let outcome = await fixture.service.start(forDictionaryTraining: true)
            XCTAssertEqual(outcome, .started)
            XCTAssertTrue(fixture.service.isRunning)
            XCTAssertTrue(fixture.service.audioRouteRecoveryStateForTesting.acceptingPCM)
            XCTAssertFalse(fixture.service.showError)
            XCTAssertEqual(fixture.hardware.startCount(deviceID: 100), 1)
            fixture.assertSettingsPreserved()
            await fixture.service.stopWithoutTranscription()
        }
    }

    @MainActor
    func testCancelThenImmediateRestartWaitsForSafeCleanupAndSucceeds() async throws {
        try await withASRRecoveryFixture(queryDelay: 0, builtInStartDelay: 0.65) { fixture in
            await fixture.service.stopWithoutTranscription()
            fixture.service.micStatus = .authorized
            let first = Task { await fixture.service.start(forDictionaryTraining: true) }
            try await fixture.waitForBuiltInStartCount(1)
            let began = ProcessInfo.processInfo.systemUptime
            await fixture.service.stopWithoutTranscription()
            XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - began, 0.3)
            let firstResult = await first.value
            XCTAssertEqual(firstResult, .failed)
            let secondResult = await fixture.service.start(forDictionaryTraining: true)
            XCTAssertEqual(secondResult, .started)
            XCTAssertEqual(fixture.hardware.startCount(deviceID: 100), 2)
            XCTAssertFalse(fixture.service.showError)
            fixture.assertSettingsPreserved()
            await fixture.service.stopWithoutTranscription()
        }
    }

    @MainActor
    func testAbnormalStartupRetriesOnlyAfterNativeCleanup() async throws {
        try await withASRRecoveryFixture(queryDelay: 0, builtInStartDelay: 0.35) { fixture in
            await fixture.service.stopWithoutTranscription()
            fixture.service.micStatus = .authorized
            let starting = Task { await fixture.service.start(forDictionaryTraining: true) }
            try await fixture.waitForBuiltInStartCount(1)
            let failedGeneration = fixture.controller.snapshot.generation
            fixture.controller.simulateAbnormalStopNotificationForTesting(generation: failedGeneration)
            try await Task.sleep(nanoseconds: 30_000_000)
            XCTAssertEqual(fixture.hardware.startCount(deviceID: 100), 1, "The interrupted native call must keep exclusive ownership")
            let outcome = await starting.value
            XCTAssertEqual(outcome, .started)
            XCTAssertEqual(fixture.hardware.startCount(deviceID: 100), 2)
            XCTAssertGreaterThan(fixture.controller.snapshot.generation, failedGeneration)
            XCTAssertTrue(fixture.service.isRunning)
            XCTAssertFalse(fixture.service.showError)
            fixture.assertSettingsPreserved()
            await fixture.service.stopWithoutTranscription()
        }
    }

    @MainActor
    func testDictationMuteSurvivesAbnormalStartupRetryAndResumesTimestampedPCM() async throws {
        try await withASRRecoveryFixture(queryDelay: 0, builtInStartDelay: 0.35) { fixture in
            await fixture.service.stopWithoutTranscription()
            fixture.service.micStatus = .authorized
            XCTAssertFalse(fixture.service.isAsrReady, "This capture regression must not start model inference")
            let starting = Task { await fixture.service.start() }
            defer { starting.cancel() }
            try await fixture.waitForBuiltInStartCount(1)
            fixture.service.setDictationMuted(true)
            XCTAssertTrue(fixture.service.isDictationMuted)
            let muteGeneration = fixture.service.dictationMuteGeneration
            let failedGeneration = fixture.controller.snapshot.generation
            fixture.controller.simulateAbnormalStopNotificationForTesting(generation: failedGeneration)

            let outcome = await starting.value
            XCTAssertEqual(outcome, .started)
            XCTAssertEqual(fixture.hardware.startCount(deviceID: 100), 2)
            XCTAssertGreaterThan(fixture.controller.snapshot.generation, failedGeneration)
            XCTAssertEqual(fixture.service.dictationMuteGeneration, muteGeneration)
            XCTAssertTrue(fixture.service.isDictationMuted, "A route retry must retain the logical recording's mute")
            XCTAssertTrue(fixture.service.audioRouteRecoveryStateForTesting.acceptingPCM)
            fixture.hardware.emitLatest(deviceID: 100, samples: Array(repeating: 0.9, count: 4800))
            XCTAssertEqual(fixture.service.audioRouteRecoveryStateForTesting.samples, [], "Muted retry PCM must be excluded while still satisfying startup readiness")

            fixture.service.setDictationMuted(false)
            fixture.hardware.emitLatest(deviceID: 100, samples: Array(repeating: 0.2, count: 4800))
            let resumed = fixture.service.audioRouteRecoveryStateForTesting.samples
            XCTAssertEqual(resumed.count, 1600, accuracy: 1)
            XCTAssertTrue(resumed.allSatisfy { $0 == 0.2 }, "Resumed PCM must contain only post-mute speech")
            XCTAssertFalse(fixture.service.isDictationMuted)
            XCTAssertFalse(fixture.service.showError)
            fixture.assertSettingsPreserved()
            await fixture.service.stopWithoutTranscription()
        }
    }

    @MainActor
    func testAbnormalStartupRetiresAnAlreadyScheduledRouteRecovery() async throws {
        try await withASRRecoveryFixture(queryDelay: 0, builtInStartDelay: 0.35) { fixture in
            await fixture.service.stopWithoutTranscription()
            fixture.service.micStatus = .authorized
            let starting = Task { await fixture.service.start(forDictionaryTraining: true, requiresPronunciation: false) }
            try await fixture.waitForBuiltInStartCount(1)
            fixture.service.triggerAudioRouteRecoveryForTesting()
            XCTAssertTrue(fixture.service.audioRouteRecoveryStateForTesting.pending)
            fixture.controller.simulateAbnormalStopNotificationForTesting(generation: fixture.controller.snapshot.generation)
            let outcome = await starting.value
            XCTAssertEqual(outcome, .started)
            XCTAssertFalse(fixture.service.audioRouteRecoveryStateForTesting.pending)
            XCTAssertFalse(fixture.service.audioRouteRecoveryStateForTesting.recovering)
            XCTAssertEqual(fixture.hardware.startCount(deviceID: 100), 2)
            XCTAssertFalse(fixture.service.showError)
            fixture.assertSettingsPreserved()
            await fixture.service.stopWithoutTranscription()
        }
    }

    @MainActor
    func testCancelWhileAbnormalStartupDrainsNeverStartsReplacement() async throws {
        try await withASRRecoveryFixture(queryDelay: 0, builtInStartDelay: 0.65) { fixture in
            await fixture.service.stopWithoutTranscription()
            fixture.service.micStatus = .authorized
            let starting = Task { await fixture.service.start(forDictionaryTraining: true) }
            try await fixture.waitForBuiltInStartCount(1)
            fixture.controller.simulateAbnormalStopNotificationForTesting(generation: fixture.controller.snapshot.generation)
            try await Task.sleep(nanoseconds: 30_000_000)
            let began = ProcessInfo.processInfo.systemUptime
            await fixture.service.cancelPendingAudioCaptureStart(reason: "cancel_during_native_recovery")
            let outcome = await starting.value
            XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - began, 0.2)
            XCTAssertEqual(outcome, .failed)
            XCTAssertFalse(fixture.service.isStarting)
            XCTAssertFalse(fixture.service.showError)
            try await waitForRecovery(fixture.controller)
            XCTAssertEqual(fixture.hardware.startCount(deviceID: 100), 1)
            fixture.assertSettingsPreserved()
        }
    }

    @MainActor
    func testRepeatedAbnormalStartupFailureExhaustsOneRetry() async throws {
        try await withASRRecoveryFixture(queryDelay: 0, builtInStartDelay: 0.2) { fixture in
            await fixture.service.stopWithoutTranscription()
            fixture.service.micStatus = .authorized
            let starting = Task { await fixture.service.start(forDictionaryTraining: true) }
            try await fixture.waitForBuiltInStartCount(1)
            fixture.controller.simulateAbnormalStopNotificationForTesting(generation: fixture.controller.snapshot.generation)
            try await fixture.waitForBuiltInStartCount(2)
            fixture.controller.simulateAbnormalStopNotificationForTesting(generation: fixture.controller.snapshot.generation)
            let outcome = await starting.value
            XCTAssertEqual(outcome, .failed)
            XCTAssertFalse(fixture.service.isStarting)
            XCTAssertFalse(fixture.service.isRunning)
            XCTAssertTrue(fixture.service.showError)
            try await waitForRecovery(fixture.controller)
            XCTAssertEqual(fixture.hardware.startCount(deviceID: 100), 2)
            fixture.assertSettingsPreserved()
        }
    }

    @MainActor
    func testRestartWaitOutlastsShortRecoveryDeadlineWithoutOverlappingNativeCalls() async throws {
        try await withASRRecoveryFixture(queryDelay: 0, operationTimeout: 0.05, builtInStartDelay: 0.3) { fixture in
            await fixture.service.stopWithoutTranscription()
            fixture.service.micStatus = .authorized
            let first = Task { await fixture.service.start(forDictionaryTraining: true, requiresPronunciation: false) }
            try await fixture.waitForBuiltInStartCount(1)
            await fixture.service.cancelPendingAudioCaptureStart(reason: "cancel_before_native_return")
            _ = await first.value
            fixture.hardware.setBuiltInStartDelay(0)
            let restarting = Task { await fixture.service.start(forDictionaryTraining: true, requiresPronunciation: false) }
            try await Task.sleep(nanoseconds: 100_000_000)
            XCTAssertTrue(fixture.service.isStarting)
            XCTAssertFalse(fixture.service.showError)
            XCTAssertEqual(fixture.hardware.startCount(deviceID: 100), 1)
            let outcome = await restarting.value
            XCTAssertEqual(outcome, .started)
            XCTAssertEqual(fixture.hardware.startCount(deviceID: 100), 2)
            fixture.assertSettingsPreserved()
            await fixture.service.stopWithoutTranscription()
        }
    }

    @MainActor
    func testToggleStopCancelsBlockedNativeStartupBeforeQueuedRestart() async throws {
        try await withASRRecoveryFixture(queryDelay: 0, builtInStartDelay: 0.65) { fixture in
            await fixture.service.stopWithoutTranscription()
            fixture.service.micStatus = .authorized
            var outcomes: [AudioCaptureStartOutcome] = []
            let manager = GlobalHotkeyManager(
                asrService: fixture.service,
                primaryShortcuts: [HotkeyShortcut(keyCode: 2, modifierFlags: [.control, .command])],
                promptModeShortcut: HotkeyShortcut(keyCode: 60, modifierFlags: []),
                commandModeShortcut: nil,
                rewriteModeShortcut: HotkeyShortcut(keyCode: 58, modifierFlags: []),
                promptModeShortcutEnabled: false,
                commandModeShortcutEnabled: false,
                rewriteModeShortcutEnabled: false,
                dictationModeCallback: {
                    outcomes.append(await fixture.service.start(forDictionaryTraining: true, requiresPronunciation: false))
                },
                isDictateRecordingProvider: { true },
                isSessionLockedProvider: { false }
            )
            manager.setHotkeyMode(.toggle)
            @MainActor func tap() throws {
                for type in [CGEventType.keyDown, .keyUp] {
                    let event = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 2, keyDown: type == .keyDown))
                    event.type = type
                    event.flags = [.maskControl, .maskCommand]
                    _ = manager.handleKeyEvent(type: type, event: event)
                }
            }
            try tap()
            try await fixture.waitForBuiltInStartCount(1)
            let began = ProcessInfo.processInfo.systemUptime
            try tap() // Stop the still-pending first start.
            try tap() // A following start must stay behind that cancellation.
            for _ in 0..<200 where outcomes.isEmpty {
                try await Task.sleep(nanoseconds: 1_000_000)
            }
            XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - began, 0.3)
            XCTAssertEqual(outcomes.first, .failed)
            XCTAssertEqual(fixture.hardware.startCount(deviceID: 100), 1)
            XCTAssertFalse(fixture.service.showError)
            for _ in 0..<1500 where outcomes.count < 2 {
                try await Task.sleep(nanoseconds: 1_000_000)
            }
            XCTAssertEqual(outcomes, [.failed, .started])
            XCTAssertEqual(fixture.hardware.startCount(deviceID: 100), 2)
            XCTAssertTrue(fixture.service.isRunning)
            XCTAssertFalse(fixture.service.showError)
            fixture.assertSettingsPreserved()
            await fixture.service.stopWithoutTranscription()
        }
    }

    @MainActor
    func testCancellingImmediateRestartWaitDoesNotStartLater() async throws {
        try await withASRRecoveryFixture(queryDelay: 0, builtInStartDelay: 0.65) { fixture in
            await fixture.service.stopWithoutTranscription()
            fixture.service.micStatus = .authorized
            let first = Task { await fixture.service.start(forDictionaryTraining: true) }
            try await fixture.waitForBuiltInStartCount(1)
            await fixture.service.stopWithoutTranscription()
            _ = await first.value
            let second = Task { await fixture.service.start(forDictionaryTraining: true) }
            try await Task.sleep(nanoseconds: 30_000_000)
            XCTAssertTrue(fixture.service.isStarting)
            let began = ProcessInfo.processInfo.systemUptime
            await fixture.service.stopWithoutTranscription()
            XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - began, 0.3)
            let secondResult = await second.value
            XCTAssertEqual(secondResult, .failed)
            try await Task.sleep(nanoseconds: 800_000_000)
            XCTAssertFalse(fixture.service.isRunning)
            XCTAssertFalse(fixture.service.isStarting)
            XCTAssertFalse(fixture.service.showError)
            XCTAssertEqual(fixture.hardware.startCount(deviceID: 100), 1)
            fixture.assertSettingsPreserved()
        }
    }

    @MainActor
    func testDelayedScanRecoversWithoutChangingRecordedAudioOrSettings() async throws {
        try await withASRRecoveryFixture(queryDelay: 0.12) { fixture in
            fixture.service.triggerAudioRouteRecoveryForTesting()
            try await fixture.waitForBuiltInRecovery()
            fixture.assertSessionPreserved()
        }
    }

    @MainActor
    func testDictationMuteSurvivesInputReplacementAndCancelRestartClearsIt() async throws {
        try await withASRRecoveryFixture(queryDelay: 0.12) { fixture in
            let prefix = fixture.service.audioRouteRecoveryStateForTesting.samples
            let muteGeneration = fixture.service.dictationMuteGeneration
            fixture.service.setDictationMuted(true)
            fixture.hardware.emitLatest(deviceID: 200, samples: Array(repeating: 0.9, count: 4800))
            XCTAssertEqual(fixture.service.audioRouteRecoveryStateForTesting.samples, prefix)
            fixture.service.triggerAudioRouteRecoveryForTesting()
            try await fixture.waitForBuiltInRecovery()
            fixture.assertSessionPreserved()
            XCTAssertEqual(fixture.service.dictationMuteGeneration, muteGeneration)
            XCTAssertTrue(fixture.service.isDictationMuted)
            fixture.hardware.emitLatest(deviceID: 100, samples: Array(repeating: 0.9, count: 4800))
            XCTAssertEqual(fixture.service.audioRouteRecoveryStateForTesting.samples, prefix, "Replacement input must retain the original mute exclusions")

            await fixture.service.stopWithoutTranscription()
            XCTAssertFalse(fixture.service.isDictationMuted)
            XCTAssertEqual(fixture.service.audioRouteRecoveryStateForTesting.samples, [])
            fixture.service.micStatus = .authorized
            XCTAssertFalse(fixture.service.isAsrReady, "This capture regression must not start model inference")
            let outcome = await fixture.service.start()
            XCTAssertEqual(outcome, .started)
            XCTAssertGreaterThan(fixture.service.dictationMuteGeneration, muteGeneration)
            XCTAssertFalse(fixture.service.isDictationMuted)
            // A late release from the cancelled recording must not suppress this recording.
            fixture.service.setDictationMuted(false)
            fixture.hardware.emitLatest(deviceID: 100, samples: Array(repeating: 0.2, count: 4800))
            let restarted = fixture.service.audioRouteRecoveryStateForTesting.samples
            XCTAssertGreaterThanOrEqual(restarted.count, 1600)
            XCTAssertTrue(restarted.suffix(1600).allSatisfy { $0 == 0.2 }, "A new logical recording must reset the old mute timeline")
            XCTAssertFalse(restarted.contains(0.9))
            XCTAssertFalse(fixture.service.showError)
            fixture.assertSettingsPreserved()
            await fixture.service.stopWithoutTranscription()
        }
    }

    @MainActor
    func testTransientScanFailureRetriesWithoutAbandoningRecording() async throws {
        try await withASRRecoveryFixture(queryDelay: 0.12, queryFailures: 1) { fixture in
            fixture.service.triggerAudioRouteRecoveryForTesting()
            try await fixture.waitForBuiltInRecovery()
            fixture.assertSessionPreserved()
            XCTAssertGreaterThanOrEqual(fixture.hardware.queryCount, 2)
        }
    }

    @MainActor
    func testCancelDuringDelayedScanNeverRestartsAfterQueryCompletes() async throws {
        try await withASRRecoveryFixture(queryDelay: 0.65) { fixture in
            fixture.service.triggerAudioRouteRecoveryForTesting()
            for _ in 0..<500 {
                if fixture.hardware.queryCount > 0 { break }
                try await Task.sleep(nanoseconds: 2_000_000)
            }
            XCTAssertGreaterThan(fixture.hardware.queryCount, 0)
            await fixture.service.stopWithoutTranscription()
            try await Task.sleep(nanoseconds: 800_000_000)
            XCTAssertFalse(fixture.service.isRunning)
            XCTAssertFalse(fixture.service.audioRouteRecoveryStateForTesting.pending)
            XCTAssertEqual(fixture.hardware.startCount(deviceID: 100), 0)
            XCTAssertEqual(fixture.service.audioRouteRecoveryStateForTesting.samples, [])
            fixture.assertSettingsPreserved()
        }
    }

    @MainActor
    func testTimedOutScanWaitsForQueryCleanupThenRetriesSuccessfully() async throws {
        try await withASRRecoveryFixture(queryDelay: 0, operationTimeout: 0.4, firstQueryDelay: 0.6) { fixture in
            fixture.service.triggerAudioRouteRecoveryForTesting()
            try await fixture.waitForBuiltInRecovery()
            fixture.assertSessionPreserved()
            XCTAssertGreaterThanOrEqual(fixture.hardware.queryCount, 2)
            XCTAssertEqual(fixture.hardware.startCount(deviceID: 100), 1)
            XCTAssertFalse(fixture.service.showError)
        }
    }

    @MainActor
    func testRepeatedScanFailureStopsWithErrorInsteadOfRemainingSilentlyPaused() async throws {
        try await withASRRecoveryFixture(queryDelay: 0.02, queryFailures: 100) { fixture in
            fixture.service.triggerAudioRouteRecoveryForTesting()
            for _ in 0..<1500 {
                if fixture.service.showError { break }
                try await Task.sleep(nanoseconds: 2_000_000)
            }
            XCTAssertFalse(fixture.service.isRunning)
            XCTAssertFalse(fixture.service.audioRouteRecoveryStateForTesting.pending)
            XCTAssertFalse(fixture.service.audioRouteRecoveryStateForTesting.acceptingPCM)
            XCTAssertTrue(fixture.service.showError)
            XCTAssertEqual(fixture.hardware.queryCount, 2)
            XCTAssertEqual(fixture.hardware.startCount(deviceID: 100), 0)
            fixture.assertSettingsPreserved()
        }
    }

    @MainActor
    func testEventDuringDelayedCleanupAutomaticallyRecoversAfterCleanup() async throws {
        try await withASRRecoveryFixture(queryDelay: 0, externalStopDelay: 0.9, operationTimeout: 0.4) { fixture in
            _ = await fixture.controller.stop(retainPrepared: false, reason: "injected_delayed_cleanup")
            XCTAssertTrue(fixture.controller.isRecoveringHardware)
            fixture.service.triggerAudioRouteRecoveryForTesting()
            try await fixture.waitForBuiltInRecovery()
            fixture.assertSessionPreserved()
            XCTAssertEqual(fixture.hardware.startCount(deviceID: 100), 1)
        }
    }

    @MainActor
    func testCancelDuringCleanupWaitNeverStartsReplacement() async throws {
        let externalInput = RecoveryInput(deviceID: 200, block: "stop", automaticPCM: true)
        try await withASRRecoveryFixture(queryDelay: 0, externalInput: externalInput, operationTimeout: 0.4) { fixture in
            do {
                defer { externalInput.release.signal() }
                _ = await fixture.controller.stop(retainPrepared: false, reason: "injected_delayed_cleanup")
                fixture.service.triggerAudioRouteRecoveryForTesting()
                for _ in 0..<1000 where !fixture.service.audioRouteRecoveryStateForTesting.recovering {
                    try await Task.sleep(nanoseconds: 1_000_000)
                }
                XCTAssertTrue(fixture.service.audioRouteRecoveryStateForTesting.recovering)
                XCTAssertTrue(fixture.controller.isRecoveringHardware)
                await fixture.service.stopWithoutTranscription()
            }
            try await waitForRecovery(fixture.controller)
            XCTAssertFalse(fixture.service.isRunning)
            XCTAssertFalse(fixture.service.audioRouteRecoveryStateForTesting.pending)
            XCTAssertFalse(fixture.service.showError)
            XCTAssertEqual(fixture.hardware.startCount(deviceID: 100), 0)
            fixture.assertSettingsPreserved()
        }
    }

    @MainActor
    func testNewEventDuringDelayedScanRetainsLatestRecoveryOnly() async throws {
        try await withASRRecoveryFixture(queryDelay: 0.18) { fixture in
            fixture.service.triggerAudioRouteRecoveryForTesting()
            for _ in 0..<500 {
                if fixture.hardware.queryCount > 0 { break }
                try await Task.sleep(nanoseconds: 2_000_000)
            }
            for _ in 0..<20 {
                fixture.service.triggerAudioRouteRecoveryForTesting()
            }
            try await fixture.waitForBuiltInRecovery()
            fixture.assertSessionPreserved()
            XCTAssertEqual(fixture.hardware.startCount(deviceID: 100), 1)
            XCTAssertFalse(fixture.service.showError)
        }
    }

    @MainActor
    func testHealthyCaptureWithoutRouteChangeDoesNoRecoveryWork() async throws {
        try await withASRRecoveryFixture(queryDelay: 0) { fixture in
            try await Task.sleep(nanoseconds: 400_000_000)
            XCTAssertEqual(fixture.hardware.queryCount, 0)
            XCTAssertEqual(fixture.hardware.startCount(deviceID: 200), 1)
            XCTAssertEqual(fixture.hardware.startCount(deviceID: 100), 0)
            XCTAssertEqual(fixture.controller.snapshot.phase, .running)
            XCTAssertTrue(fixture.service.audioRouteRecoveryStateForTesting.acceptingPCM)
            fixture.assertSessionPreserved()
        }
    }

    @MainActor
    func testRecoveryFixtureTerminatesOnlyItsOwnedMediaService() async throws {
        var retainedFixture: ASRRecoveryFixture?
        let unrelatedTransport = RecoveryMediaTransport()
        let unrelated = MediaPlaybackService(transport: unrelatedTransport, settle: {})
        try await withASRRecoveryFixture(queryDelay: 0) { fixture in
            retainedFixture = fixture
            XCTAssertTrue(fixture.service.mediaPlaybackOwnerForTesting === fixture.media)
            XCTAssertFalse(fixture.service.mediaPlaybackOwnerForTesting === MediaPlaybackService.shared,
                           "Terminal fixture cleanup must never own the app's shared media service")
        }
        let fixture = try XCTUnwrap(retainedFixture)
        let ownedQueries = await fixture.mediaTransport.queryCount
        fixture.media.recordingStarted(sessionID: 123, enabled: true)
        await fixture.media.waitUntilSettled()
        let ignoredQueries = await fixture.mediaTransport.queryCount
        XCTAssertEqual(ignoredQueries, ownedQueries, "The fixture's private media owner is terminal after cleanup")

        unrelated.recordingStarted(sessionID: 456, enabled: true)
        await unrelated.waitUntilSettled()
        let paused = await unrelatedTransport.commands
        XCTAssertEqual(paused, [.pause], "Unrelated media owners remain usable after fixture shutdown")
        unrelated.sessionFinished(sessionID: 456)
        await unrelated.waitUntilSettled()
        let restored = await unrelatedTransport.commands
        XCTAssertEqual(restored, [.pause, .play])
        await unrelated.shutdown()
    }

    @MainActor
    func testRecoveryFixtureUsesItsPrivateMicrophoneCoordinator() async throws {
        let fixtureSuite = "recovery-coordinator-\(UUID().uuidString)"
        let hostSuite = "recovery-host-\(UUID().uuidString)"
        let fixtureDefaults = try XCTUnwrap(UserDefaults(suiteName: fixtureSuite))
        let hostDefaults = try XCTUnwrap(UserDefaults(suiteName: hostSuite))
        defer {
            fixtureDefaults.removePersistentDomain(forName: fixtureSuite)
            hostDefaults.removePersistentDomain(forName: hostSuite)
        }
        let fixtureSettings = SettingsStore(defaults: fixtureDefaults)
        let hostSettings = SettingsStore(defaults: hostDefaults)
        hostSettings.microphoneSelectionMigrationVersion = SettingsStore.microphonePriorityMigrationVersion
        hostSettings.microphonePriority = [.init(uid: "foreign-host-original", name: "Host original")]
        let hostInput = AudioDevice.Device(
            id: 400, uid: "foreign-host-new", name: "Host new", hasInput: true, hasOutput: false
        )
        struct HostDevicePolicy: AudioDeviceManaging {
            let input: AudioDevice.Device
            func listInputDevices() -> [AudioDevice.Device] { [self.input] }
            func defaultInputDevice() -> AudioDevice.Device? { self.input }
        }
        let hostCoordinator = MicrophonePreferenceCoordinator(
            settings: hostSettings, devices: HostDevicePolicy(input: hostInput)
        )
        try await withASRRecoveryFixture(queryDelay: 0, microphoneSettings: fixtureSettings) { fixture in
            let injected = try XCTUnwrap(fixture.service.microphonePreferenceCoordinatorForTesting)
            XCTAssertFalse(injected === AppServices.shared.microphonePreferenceCoordinator)
            XCTAssertEqual(injected.inputDeviceForCapture()?.uid, fixture.hardware.builtIn.uid)
            XCTAssertNil(injected.inputDeviceForCapture(excluding: [fixture.hardware.builtIn.uid]),
                         "Default capture selection must honor the injected device policy and exclusions")
            let observer = AppServices.shared.audioObserver
            let tick = observer.inputAvailabilityTick
            let delivered = self.expectation(description: "Active format callback delivered")
            fixture.service.recoveryFormatInvalidationDidFinishForTesting = { delivered.fulfill() }
            defer { fixture.service.recoveryFormatInvalidationDidFinishForTesting = nil }
            fixture.service.recoveryFormatInvalidationHandlerForTesting(.init(
                generation: fixture.controller.snapshot.generation, deviceID: 200,
                reason: "fixture_active_format_change", wasRunning: true
            ))
            await self.fulfillment(of: [delivered], timeout: 1)
            XCTAssertEqual(observer.inputAvailabilityTick, tick + 1,
                           "An active callback must still publish the existing availability event")
            // ContentView responds to that global event by reconciling the real host
            // catalog. Exercise an unrelated catalog deterministically: its writes
            // must not reach the fixture coordinator's private preference owner.
            _ = hostCoordinator.reconcileMicrophoneSelection(
                availableInputs: [hostInput], defaultInputUID: hostInput.uid
            )
            let expectedHostPriority = ["foreign-host-original", hostInput.uid]
            XCTAssertEqual(hostSettings.microphonePriority.map(\.uid), expectedHostPriority)
            XCTAssertEqual(hostSettings.preferredInputDeviceUID, "foreign-host-original")
            fixture.assertSettingsPreserved()
            try await fixture.waitForBuiltInRecovery()
            XCTAssertEqual(injected.confirmedActiveInputUID, fixture.hardware.builtIn.uid,
                           "Recovery confirmation must stay in the fixture-owned coordinator")
            fixture.assertSettingsPreserved()
            fixtureSettings.suppressedMicrophoneUIDs = [fixture.hardware.builtIn.uid]
            XCTAssertNil(injected.inputDeviceForCapture(),
                         "Capture policy must read the same private preference owner whose priority is asserted")
            XCTAssertEqual(hostSettings.microphonePriority.map(\.uid), expectedHostPriority,
                           "Fixture recovery must not add synthetic capture devices to a foreign owner")
            XCTAssertEqual(hostSettings.preferredInputDeviceUID, "foreign-host-original")
        }
    }

    @MainActor
    func testRecoveryFixtureTeardownRejectsLateEventsAndRestoresRawPreferences() async throws {
        let original = ASRRecoveryFixture.rawPreferences()
        var retainedFixture: ASRRecoveryFixture?
        var retainedCallback: (@Sendable (DirectCoreAudioLifecycleController.FormatInvalidation) -> Void)?
        try await withASRRecoveryFixture(queryDelay: 0) { fixture in
            retainedFixture = fixture
            retainedCallback = fixture.service.recoveryFormatInvalidationHandlerForTesting
            fixture.service.triggerAudioRouteRecoveryForTesting()
            try await fixture.waitForBuiltInRecovery()
            fixture.assertSettingsPreserved()
        }
        let fixture = try XCTUnwrap(retainedFixture)
        XCTAssertTrue(NSDictionary(dictionary: original).isEqual(to: ASRRecoveryFixture.rawPreferences()),
                      "Joined teardown must restore exact presence and values, without coupled settings setters")
        let queries = fixture.hardware.queryCount
        fixture.service.triggerAudioRouteRecoveryForTesting()
        XCTAssertFalse(fixture.service.audioRouteRecoveryStateForTesting.pending,
                       "A retained callback owner must not rearm recovery after teardown")
        XCTAssertFalse(fixture.service.audioRouteRecoveryStateForTesting.recovering)
        XCTAssertEqual(fixture.controller.snapshot.phase, .shutDown)
        XCTAssertEqual(fixture.hardware.queryCount, queries)
        let observer = AppServices.shared.audioObserver
        let tick = observer.inputAvailabilityTick
        let delivered = self.expectation(description: "Retained callback delivered after teardown")
        fixture.service.recoveryFormatInvalidationDidFinishForTesting = { delivered.fulfill() }
        defer { fixture.service.recoveryFormatInvalidationDidFinishForTesting = nil }
        try XCTUnwrap(retainedCallback)(.init(
            generation: fixture.controller.snapshot.generation, deviceID: 200,
            reason: "fixture_late_format_change", wasRunning: true
        ))
        await self.fulfillment(of: [delivered], timeout: 1)
        XCTAssertEqual(observer.inputAvailabilityTick, tick,
                       "The actual queued callback must not publish shared availability after shutdown")
        XCTAssertFalse(fixture.service.audioRouteRecoveryStateForTesting.pending)
        XCTAssertEqual(fixture.hardware.queryCount, queries)
        XCTAssertTrue(NSDictionary(dictionary: original).isEqual(to: ASRRecoveryFixture.rawPreferences()),
                      "Late route events must not change the restored preferences")
    }
}

@MainActor
private func withASRRecoveryFixture(
    queryDelay: TimeInterval,
    queryFailures: Int = 0,
    externalStopDelay: TimeInterval = 0,
    externalInput: RecoveryInput? = nil,
    builtInInput: RecoveryInput? = nil,
    operationTimeout: TimeInterval? = nil,
    firstQueryDelay: TimeInterval? = nil,
    builtInStartDelay: TimeInterval = 0,
    microphoneSettings: SettingsStore? = nil,
    _ body: (ASRRecoveryFixture) async throws -> Void
) async throws {
    let fixture = ASRRecoveryFixture(
        queryDelay: queryDelay,
        queryFailures: queryFailures,
        externalStopDelay: externalStopDelay,
        externalInput: externalInput,
        builtInInput: builtInInput,
        operationTimeout: operationTimeout,
        firstQueryDelay: firstQueryDelay,
        builtInStartDelay: builtInStartDelay,
        microphoneSettings: microphoneSettings
    )
    defer { fixture.restoreSettings() }
    do {
        try await fixture.start()
        try await body(fixture)
    } catch {
        await fixture.service.shutdownForTermination()
        throw error
    }
    await fixture.service.shutdownForTermination()
}

@MainActor
private final class ASRRecoveryFixture {
    static let preferenceKeys = [
        "MicrophonePriority", "PreferredInputDeviceUID", "SuppressedMicrophoneUIDs",
        "MicrophoneSelectionMode", "AppOnlyMicrophoneSelectionMigrationVersion",
        "ShowMicrophoneChangeAlerts", "PauseMediaDuringTranscription",
    ]

    static func rawPreferences() -> [String: Any] {
        let defaults = UserDefaults.standard
        return Dictionary(uniqueKeysWithValues: self.preferenceKeys.compactMap { key in
            defaults.object(forKey: key).map { (key, $0) }
        })
    }

    let service: ASRService
    let provider: ASRRecoveryTranscriptionProvider
    let controller: DirectCoreAudioLifecycleController
    let hardware: ASRRecoveryHardware
    let mediaTransport: RecoveryMediaTransport
    let media: MediaPlaybackService
    private let restore: () -> Void
    private let outputUID: String?
    private let modelID: String
    private let providerID: String
    private let expectedPriority: [String]
    private let microphoneSettings: SettingsStore
    private let prefix: [Float] = [0.125, 0.25, 0.375]

    init(
        queryDelay: TimeInterval,
        queryFailures: Int,
        externalStopDelay: TimeInterval,
        externalInput: RecoveryInput?,
        builtInInput: RecoveryInput?,
        operationTimeout: TimeInterval?,
        firstQueryDelay: TimeInterval?,
        builtInStartDelay: TimeInterval,
        microphoneSettings: SettingsStore?
    ) {
        let original = Self.rawPreferences()
        let settings = SettingsStore.shared
        self.restore = {
            let defaults = UserDefaults.standard
            for key in Self.preferenceKeys {
                if let value = original[key] { defaults.set(value, forKey: key) }
                else { defaults.removeObject(forKey: key) }
            }
        }
        settings.microphoneSelectionMigrationVersion = SettingsStore.microphonePriorityMigrationVersion
        settings.microphonePriority = [
            .init(uid: "recovery-test-external", name: "Test External"),
            .init(uid: "recovery-test-built-in", name: "Test Built-in"),
        ]
        settings.preferredInputDeviceUID = "recovery-test-external"
        settings.suppressedMicrophoneUIDs = []
        settings.showMicrophoneChangeAlerts = false
        settings.pauseMediaDuringTranscription = false
        self.expectedPriority = settings.microphonePriority.map(\.uid)
        // Most recovery tests assert shared app preferences. The global-event test
        // owns a separate coordinator store because normal host UI reconciliation
        // intentionally updates shared microphone priority after the event.
        let microphoneSettings = microphoneSettings ?? settings
        self.microphoneSettings = microphoneSettings
        if microphoneSettings !== settings {
            microphoneSettings.microphoneSelectionMigrationVersion = settings.microphoneSelectionMigrationVersion
            microphoneSettings.microphonePriority = settings.microphonePriority
            microphoneSettings.preferredInputDeviceUID = settings.preferredInputDeviceUID
            microphoneSettings.suppressedMicrophoneUIDs = settings.suppressedMicrophoneUIDs
            microphoneSettings.showMicrophoneChangeAlerts = false
        }
        self.outputUID = settings.preferredOutputDeviceUID
        self.modelID = settings.selectedSpeechModel.rawValue
        self.providerID = settings.selectedProviderID
        let mediaTransport = RecoveryMediaTransport()
        let media = MediaPlaybackService(transport: mediaTransport, settle: {})
        self.mediaTransport = mediaTransport
        self.media = media
        let provider = ASRRecoveryTranscriptionProvider()
        self.provider = provider
        let service = ASRService(meetingModelResidency: MeetingModelResidencyCoordinator())
        // Recovery and stop tests own synthetic PCM and must never prepare a real model.
        service.modelProvidersForTesting[settings.selectedSpeechModel] = provider
        service.useMediaPlaybackForTesting(media)
        self.service = service
        let hardware = ASRRecoveryHardware(
            queryDelay: queryDelay,
            queryFailures: queryFailures,
            externalStopDelay: externalStopDelay,
            externalInput: externalInput,
            builtInInput: builtInInput,
            firstQueryDelay: firstQueryDelay,
            builtInStartDelay: builtInStartDelay
        )
        self.hardware = hardware
        service.microphonePreferenceCoordinatorForTesting = MicrophonePreferenceCoordinator(
            settings: microphoneSettings,
            devices: RecoveryDevicePolicy(input: hardware.builtIn)
        )
        self.controller = DirectCoreAudioLifecycleController(
            packetHandler: service.recoveryPacketHandlerForTesting,
            inputFactory: { id, handler in hardware.makeInput(id, handler: handler) },
            fingerprintReader: { RecoveryInput(deviceID: $0).formatFingerprint },
            installsHardwareListeners: false,
            operationTimeout: operationTimeout,
            deviceSnapshotReader: { refreshLiveness in try hardware.snapshot(refreshLiveness: refreshLiveness) },
            deviceResolver: { try hardware.resolve($0) },
            onFormatInvalidated: service.recoveryFormatInvalidationHandlerForTesting
        )
    }

    func start() async throws {
        _ = try await self.controller.start(deviceID: 200, deviceName: "Test External", reason: "test_existing_capture")
        self.service.configureAudioRouteRecoveryForTesting(
            controller: self.controller, devices: [self.hardware.builtIn], initialSamples: self.prefix
        )
        self.service.partialTranscription = "words already captured"
    }

    func waitForDictationRetirement() async throws {
        for _ in 0..<1000 {
            if self.service.activeExclusiveActivity == nil { return }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTFail("The prior capture's admitted provider did not finish cleanup")
    }

    func waitForRecoveryAttempt() async throws {
        for _ in 0..<1500 {
            let state = self.service.audioRouteRecoveryStateForTesting
            if state.pending == false, state.recovering == false { return }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTFail("Recovery retry budget did not finish")
    }

    func waitForBuiltInStartCount(_ count: Int) async throws {
        for _ in 0..<1000 {
            if self.hardware.startCount(deviceID: 100) >= count { return }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTFail("Expected built-in native start count \(count)")
    }

    func waitForBuiltInRecovery() async throws {
        for _ in 0..<1500 {
            let state = self.service.audioRouteRecoveryStateForTesting
            if self.controller.snapshot.deviceID == 100, self.controller.snapshot.phase == .running,
               state.pending == false, state.recovering == false
            { return }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        let state = self.service.audioRouteRecoveryStateForTesting
        XCTFail("Recovery did not finish: running=\(self.service.isRunning) acceptingPCM=\(state.acceptingPCM) pending=\(state.pending) phase=\(self.controller.snapshot.phase)")
    }

    func assertSessionPreserved() {
        XCTAssertTrue(self.service.isRunning)
        XCTAssertTrue(self.service.audioRouteRecoveryStateForTesting.acceptingPCM)
        XCTAssertEqual(Array(self.service.audioRouteRecoveryStateForTesting.samples.prefix(self.prefix.count)), self.prefix)
        XCTAssertEqual(self.service.partialTranscription, "words already captured")
        self.assertSettingsPreserved()
    }

    func assertSettingsPreserved() {
        XCTAssertEqual(self.microphoneSettings.microphonePriority.map(\.uid), self.expectedPriority)
        XCTAssertEqual(self.microphoneSettings.preferredInputDeviceUID, "recovery-test-external")
        XCTAssertEqual(SettingsStore.shared.preferredOutputDeviceUID, self.outputUID)
        XCTAssertEqual(SettingsStore.shared.selectedSpeechModel.rawValue, self.modelID)
        XCTAssertEqual(SettingsStore.shared.selectedProviderID, self.providerID)
    }

    func restoreSettings() { self.restore() }

    private struct RecoveryDevicePolicy: AudioDeviceManaging {
        let input: AudioDevice.Device
        var isClamshellClosed: Bool { false }
        func listInputDevices() -> [AudioDevice.Device] { [self.input] }
        func defaultInputDevice() -> AudioDevice.Device? { self.input }
        func isInputDeviceUsable(_ device: AudioDevice.Device) -> Bool { device.isAlive }
    }
}

/// Exercises the production admission and finalization contracts without models or I/O.
@MainActor
private final class ASRRecoveryTranscriptionProvider: TranscriptionProvider {
    let name = "Synthetic recovery fixture"
    let isAvailable = true
    let isReady = true
    private(set) var transcriptionCalls = 0
    private(set) var completedAdmissions = 0
    private var admissions: Set<UUID> = []

    func prepare(progressHandler: ((ModelPreparationProgress) -> Void)?) async throws {}
    func modelsExistOnDisk() -> Bool { true }

    func beginAdmittedTranscription(leaseID: UUID) throws {
        XCTAssertTrue(self.admissions.insert(leaseID).inserted)
    }

    func endAdmittedTranscription(leaseID: UUID) async {
        XCTAssertNotNil(self.admissions.remove(leaseID))
        self.completedAdmissions += 1
    }

    func transcribe(_ samples: [Float]) async throws -> ASRTranscriptionResult {
        self.transcriptionCalls += 1
        return ASRTranscriptionResult(text: "", confidence: 0)
    }
}

private actor RecoveryMediaTransport: MediaPlaybackTransport {
    private var playing = true
    private(set) var commands: [MediaPlaybackCommand] = []
    private(set) var queryCount = 0

    func query() async -> MediaPlaybackQueryResult {
        self.queryCount += 1
        return .snapshot(MediaPlaybackSnapshot(bundleIdentifier: "test.player", processID: 1, title: "Test item", isPlaying: self.playing))
    }

    func send(_ command: MediaPlaybackCommand) async -> MediaPlaybackCommandResult {
        self.commands.append(command)
        self.playing = command == .play
        return .helperCompleted
    }
}

private final nonisolated class ASRRecoveryHardware: @unchecked Sendable {
    private let newFallback = AudioDevice.Device(id: 300, uid: "recovery-test-new", name: "New microphone", hasInput: true, hasOutput: false)
    private var newFallbackEnabled = false
    private var newFallbackFails = false
    private var resolutions: [AudioObjectID] = []

    var resolutionAttempts: [AudioObjectID] { self.lock.withLock { self.resolutions } }

    func enableNewFallback(fails: Bool = false) {
        self.lock.withLock { self.newFallbackEnabled = true; self.newFallbackFails = fails }
    }

    func resolve(_ selection: DirectCoreAudioDeviceSelection) throws -> AudioDevice.Device? {
        try self.lock.withLock {
            let device: AudioDevice.Device?
            switch selection {
            case .systemDefault: device = self.builtIn
            case let .preferredUID(uid):
                device = uid == self.builtIn.uid ? self.builtIn : (uid == self.newFallback.uid ? self.newFallback : nil)
            }
            guard let device else { return nil }
            self.resolutions.append(device.id)
            if self.newFallbackEnabled, device.id == 100 || self.newFallbackFails {
                throw NSError(domain: "InjectedMicrophoneStartFailure", code: 1)
            }
            return device
        }
    }

    let builtIn = AudioDevice.Device(id: 100, uid: "recovery-test-built-in", name: "Test Built-in", hasInput: true, hasOutput: false)
    private let lock = NSLock()
    private let queryDelay: TimeInterval
    private var builtInStartDelay: TimeInterval
    private let externalStopDelay: TimeInterval
    private let externalInput: RecoveryInput?
    private let builtInInput: RecoveryInput?
    private let firstQueryDelay: TimeInterval?
    private var queryFailures: Int
    private var queries = 0
    private var inputs: [RecoveryInput] = []

    init(
        queryDelay: TimeInterval,
        queryFailures: Int,
        externalStopDelay: TimeInterval,
        externalInput: RecoveryInput?,
        builtInInput: RecoveryInput?,
        firstQueryDelay: TimeInterval?,
        builtInStartDelay: TimeInterval
    ) {
        self.builtInStartDelay = builtInStartDelay
        self.firstQueryDelay = firstQueryDelay
        self.externalStopDelay = externalStopDelay
        self.externalInput = externalInput
        self.builtInInput = builtInInput
        self.queryDelay = queryDelay
        self.queryFailures = queryFailures
    }

    var queryCount: Int { self.lock.withLock { self.queries } }
    func setBuiltInStartDelay(_ delay: TimeInterval) {
        self.lock.withLock { self.builtInStartDelay = delay }
    }
    func startCount(deviceID: AudioObjectID) -> Int {
        self.lock.withLock { self.inputs.filter { $0.deviceID == deviceID }.reduce(0) { $0 + $1.count("start") } }
    }

    func emitLatest(deviceID: AudioObjectID, samples: [Float]) {
        let input = self.lock.withLock { self.inputs.last { $0.deviceID == deviceID } }
        input?.emit(samples: samples, hostTime: mach_absolute_time())
    }

    func makeInput(_ id: AudioObjectID, handler: @escaping DirectCoreAudioPacketHandler) -> RecoveryInput {
        let startDelay = self.lock.withLock { self.builtInStartDelay }
        let injected = id == self.builtIn.id ? self.builtInInput : nil
        let input = (id == 200 ? self.externalInput : injected) ?? RecoveryInput(
            deviceID: id,
            delays: id == 200 ? ["stop": self.externalStopDelay] : ["start": startDelay],
            automaticPCM: true
        )
        input.setHandler(handler)
        self.lock.withLock { self.inputs.append(input) }
        return input
    }

    func snapshot(refreshLiveness: Bool) throws -> DirectCoreAudioLifecycleController.DeviceSnapshot {
        let fail = self.lock.withLock {
            self.queries += 1
            let fail = self.queryFailures > 0
            self.queryFailures = max(0, self.queryFailures - 1)
            return fail
        }
        let delay = self.lock.withLock { self.queries == 1 ? (self.firstQueryDelay ?? self.queryDelay) : self.queryDelay }
        Thread.sleep(forTimeInterval: delay)
        if fail { throw NSError(domain: "InjectedDeviceScan", code: 1) }
        // The event cache/reconciliation still knows one input; the newer
        // capture-selection snapshot already contains the connected fallback.
        let inputs = self.lock.withLock {
            self.newFallbackEnabled && refreshLiveness == false ? [self.builtIn, self.newFallback] : [self.builtIn]
        }
        return .init(devices: inputs, defaultInputUID: self.builtIn.uid)
    }
}
#endif

/// Injected timing and device changes; these tests never open a physical mic.
final class AudioHardwareAdversarialTests: XCTestCase {
    func testFortyDelayedExternalToBuiltInSwitchesRejectOldDeviceEventsAndPCM() async throws {
        let fleet = RecoveryFleet()
        let controller = fleet.makeController()
        for cycle in 0..<40 {
            let externalID = AudioObjectID(200 + cycle)
            let external = try await controller.start(deviceID: externalID, deviceName: "External", reason: "adversarial_external")
            let oldInput = try XCTUnwrap(fleet.latest)
            oldInput.emit()
            await controller.simulateStoppedHardwareNotificationForTesting(generation: external.generation, reason: "device_is_alive")
            let replacement = try await controller.start(deviceID: 100, deviceName: "Built-in", reason: "adversarial_fallback")
            XCTAssertEqual(replacement.deviceID, 100)
            XCTAssertEqual(replacement.phase, .running)
            let delivered = fleet.deliveryCount
            oldInput.emit()
            // Delayed/duplicate unplug notifications must not retire the new mic.
            for _ in 0..<4 {
                await controller.simulateStoppedHardwareNotificationForTesting(generation: external.generation, reason: "device_is_alive")
            }
            XCTAssertEqual(fleet.deliveryCount, delivered)
            XCTAssertEqual(controller.snapshot.generation, replacement.generation)
            XCTAssertEqual(controller.snapshot.phase, .running)
            try XCTUnwrap(fleet.latest).emit()
            XCTAssertEqual(fleet.deliveryCount, delivered + 1)
            XCTAssertEqual(fleet.runningCount, 1)
        }
        await controller.shutdown(reason: "test_complete")
        XCTAssertEqual(fleet.runningCount, 0)
    }

    func testThirtyCancelledDelayedStartsRemainRetryableAfterCleanup() async throws {
        for _ in 0..<30 {
            let input = RecoveryInput(block: "start", delays: ["invalidate": 0.006])
            let controller = makeRecoveryController(input, timeout: 1)
            let start = Task { try await controller.start(deviceID: 144, deviceName: "External", reason: "cancel_race") }
            try await waitForEvent(input, "start")
            start.cancel()
            _ = await start.result
            XCTAssertTrue(controller.isRecoveringHardware)
            input.emit()
            XCTAssertEqual(input.count("delivered"), 0)
            input.release.signal()
            try await waitForRecovery(controller)
            XCTAssertEqual(input.count("open"), 0)
            let retry = try await controller.start(deviceID: 144, deviceName: "Built-in", reason: "after_cancel_cleanup")
            XCTAssertEqual(retry.phase, .running)
            await controller.shutdown(reason: "test_complete")
            XCTAssertFalse(input.isRunning)
        }
    }

    func testDelayedCleanupRejectsReplacementUntilOldInputIsRetired() async throws {
        let input = RecoveryInput(block: "invalidate")
        defer { input.release.signal() }
        let controller = makeRecoveryController(input, timeout: 0.08)
        _ = try await controller.start(deviceID: 144, deviceName: "External", reason: "before_unplug")
        await controller.invalidate(reason: "unplug")
        XCTAssertTrue(controller.isRecoveringHardware)
        input.emit()
        XCTAssertEqual(input.count("delivered"), 0)
        do {
            _ = try await controller.start(deviceID: 144, deviceName: "Built-in", reason: "during_cleanup")
            XCTFail("Replacement must not overlap unresolved native cleanup")
        } catch {}
        XCTAssertEqual(input.count("start"), 1)
        input.release.signal()
        try await waitForRecovery(controller)
        _ = try await controller.start(deviceID: 144, deviceName: "Built-in", reason: "after_cleanup")
        XCTAssertEqual(input.count("start"), 2)
        await controller.shutdown(reason: "test_complete")
    }

    func testEightyDeadlineRacesNeverDeliverAudioAfterFailedStartup() async throws {
        var successes = 0
        var failures = 0
        for iteration in 0..<80 {
            let delays: [TimeInterval] = [0.002, 0.009, 0.01, 0.012, 0.02]
            let input = RecoveryInput(delays: ["start": delays[iteration % delays.count]])
            let controller = makeRecoveryController(input, timeout: 0.01)
            do {
                _ = try await controller.start(deviceID: 144, deviceName: "Delayed", reason: "deadline_race")
                successes += 1
                input.emit()
                XCTAssertEqual(input.count("delivered"), 1)
            } catch {
                failures += 1
                input.emit()
                XCTAssertEqual(input.count("delivered"), 0)
                try await waitForRecovery(controller)
                input.emit()
                XCTAssertEqual(input.count("delivered"), 0)
            }
            await controller.shutdown(reason: "test_complete")
        }
        XCTAssertGreaterThan(successes, 0)
        XCTAssertGreaterThan(failures, 0)
        print("ADVERSARIAL deadline races: successes=\(successes) failures=\(failures)")
    }

    func testLateDeviceGoneNotificationRestoresReplacementAfterTimedOutFailedCleanup() async throws {
        // Desired behavior. This deliberately exposes any permanent timeout latch
        // that disagrees with the existing safe late-device-removal recovery path.
        let input = RecoveryInput(block: "start", cleanupFails: true)
        defer { input.release.signal() }
        let controller = makeRecoveryController(input)
        do {
            _ = try await controller.start(deviceID: 144, deviceName: "Removed", reason: "timeout_then_removed")
            XCTFail("Injected blocked start must time out")
        } catch {}
        let generation = controller.snapshot.generation
        input.release.signal()
        // Wait for the actual cleanup-failed gate, not just entry into invalidate().
        // Sending removal before cleanup finishes takes a different, healthy path.
        var cleanupFinished = false
        for _ in 0..<1000 {
            do {
                _ = try await controller.prepare(deviceID: 144, deviceName: "Probe", reason: "wait_for_failed_cleanup")
            } catch BoundedAudioHardwareQueue.Failure.cleanupFailed {
                cleanupFinished = true
                break
            } catch {}
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTAssertTrue(cleanupFinished)
        await controller.simulateStoppedHardwareNotificationForTesting(generation: generation &- 1, reason: "device_is_alive")
        XCTAssertTrue(controller.isRecoveringHardware, "An old device notification must not clear the current failed generation")
        await controller.simulateStoppedHardwareNotificationForTesting(generation: generation, reason: "device_is_alive")
        XCTAssertFalse(controller.isRecoveringHardware, "Known-stopped old hardware must not leave the timeout gate permanently unavailable")
        do {
            _ = try await controller.prepare(deviceID: 144, deviceName: "Replacement", reason: "late_removal_recovery")
        } catch {
            XCTFail("Safe replacement is still rejected after late device removal: \(error)")
        }
        await controller.shutdown(reason: "test_complete")
    }
}

private final nonisolated class RecoveryFleet: @unchecked Sendable {
    private let lock = NSLock()
    private var inputs: [RecoveryInput] = []
    private var delivered = 0

    var latest: RecoveryInput? { self.lock.withLock { self.inputs.last } }
    var deliveryCount: Int { self.lock.withLock { self.delivered } }
    var runningCount: Int { self.lock.withLock { self.inputs.filter(\.isRunning).count } }

    func makeController() -> DirectCoreAudioLifecycleController {
        DirectCoreAudioLifecycleController(
            packetHandler: { [self] _, _, _, _, _ in self.lock.withLock { self.delivered += 1 } },
            inputFactory: { [self] deviceID, handler in
                let input = RecoveryInput(deviceID: deviceID, delays: ["start": 0.001, "invalidate": 0.001])
                input.setHandler(handler)
                self.lock.withLock { self.inputs.append(input) }
                return input
            },
            fingerprintReader: { RecoveryInput(deviceID: $0).formatFingerprint },
            installsHardwareListeners: false,
            operationTimeout: 1,
            onFormatInvalidated: { _ in }
        )
    }
}

private final nonisolated class FailedDeviceLivenessProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var alive: Bool?
    private var shouldBlock = false
    private var ids: [AudioObjectID] = []
    let release = DispatchSemaphore(value: 0)

    init(alive: Bool? = true) { self.alive = alive }
    var deviceIDs: [AudioObjectID] { self.lock.withLock { self.ids } }
    func setAlive(_ alive: Bool?) { self.lock.withLock { self.alive = alive } }
    func blockNextRead(alive: Bool?) {
        self.lock.withLock { self.alive = alive; self.shouldBlock = true }
    }

    func read(_ id: AudioObjectID) -> Bool? {
        let state = self.lock.withLock {
            self.ids.append(id)
            let state = (self.alive, self.shouldBlock)
            self.shouldBlock = false
            return state
        }
        if state.1 { _ = self.release.wait(timeout: .now() + 3) }
        return state.0
    }

    func waitForReadCount(_ count: Int) async throws {
        for _ in 0..<1000 {
            if self.deviceIDs.count >= count { return }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTFail("Failed-device liveness query did not run")
    }
}

private func waitForTopologyCheck(_ controller: DirectCoreAudioLifecycleController) async throws {
    for _ in 0..<1000 {
        if controller.isTopologyRecoveryCheckPendingForTesting == false { return }
        try await Task.sleep(nanoseconds: 1_000_000)
    }
    XCTFail("Topology recovery did not finish within its bounded query window")
}

private func waitForFailedCleanup(_ controller: DirectCoreAudioLifecycleController) async throws {
    for _ in 0..<1000 {
        do {
            _ = try await controller.prepare(deviceID: 144, deviceName: "Probe", reason: "wait_for_failed_cleanup")
        } catch BoundedAudioHardwareQueue.Failure.cleanupFailed {
            return
        } catch {}
        try await Task.sleep(nanoseconds: 1_000_000)
    }
    XCTFail("Serialized cleanup did not publish its failed state")
}
