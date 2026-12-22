@testable import FluidVoice_Debug
import Foundation
import XCTest

/// ScreenCaptureKit stamps microphone packets by counting nominal samples. A device a few parts per million fast then
/// runs ahead of the host clock for the whole recording: after 40 minutes the privacy gate saw every packet as audio
/// from the future and dropped it, so long calls lost the owner's voice.
final class MeetingMicrophoneHostClockLeadTests: XCTestCase {
    /// The built-in microphone measured +4.83 ppm. At a thousand times that rate, 7.2 seconds reach the lead of two hours.
    private static let fastForwardPPM = 4_830.0
    /// The source clock hands a packet over when the next one has arrived.
    private static let longestDelivery = 512.0 / 48_000 + MeetingSimulatedMicrophone.measuredDeliveryDelay.upperBound

    func testStampsRunningAheadOfTheHostClockLoseNoPacket() throws {
        let microphone = try MeetingSimulatedMicrophone(driftPPM: Self.fastForwardPPM)
        try microphone.record(seconds: 5)
        // A real call lost its audio queue for a second: that second arrives late and at once.
        microphone.deliveryDelay = 1...1
        try microphone.record(packets: 1)
        microphone.deliveryDelay = MeetingSimulatedMicrophone.measuredDeliveryDelay
        try microphone.record(seconds: 2.2)
        XCTAssertGreaterThan(microphone.stampLead, 0.034, "The run must reach a lead that the gate used to reject")
        XCTAssertEqual(try microphone.finish(), Array(0..<microphone.offered))
        XCTAssertEqual(microphone.lossReports, 0)
    }

    func testMutedAudioStaysOutWhileStampsRunAhead() throws {
        let microphone = try MeetingSimulatedMicrophone(driftPPM: Self.fastForwardPPM)
        try microphone.record(seconds: 5)
        XCTAssertGreaterThan(microphone.stampLead, 0.02)
        try self.assertMuteIsRespected(by: microphone)
        XCTAssertEqual(microphone.lossReports, 0, "A mute is not a loss")
    }

    /// Correcting later stamps by the largest lead seen so far would make them all look older after wrong stamps,
    /// and audio recorded while muted would then pass for speech from before the mute. The source clock retires the
    /// last wrong packet, so two are needed for one to reach the gate. The gate then refuses audio up to its end.
    func testWrongStampsDoNotMoveLaterAudioAcrossAMute() throws {
        let microphone = try MeetingSimulatedMicrophone(driftPPM: 0)
        try microphone.record(seconds: 2)
        microphone.stampError = 0.5
        try microphone.record(packets: 2)
        microphone.stampError = 0
        try microphone.record(seconds: 0.7)
        try self.assertMuteIsRespected(by: microphone)
    }

    /// Mutes the microphone for half a second and compares what was recorded with the true time of its capture.
    private func assertMuteIsRespected(by microphone: MeetingSimulatedMicrophone, line: UInt = #line) throws {
        let muted = microphone.now
        microphone.setAdmitted(false)
        try microphone.record(seconds: 0.5)
        let unmuted = microphone.now
        microphone.setAdmitted(true)
        try microphone.record(seconds: 0.5)
        let recorded = try microphone.finish()
        let before = try XCTUnwrap(recorded.last { microphone.capturedAt($0) < muted }, line: line)
        let after = try XCTUnwrap(recorded.first { microphone.capturedAt($0) >= muted }, line: line)
        XCTAssertLessThanOrEqual(microphone.capturedAt(before + 1), muted - 0.05, "The safety margin before a mute is kept", line: line)
        XCTAssertGreaterThan(microphone.capturedAt(before + 1), muted - 0.1, "Speech before the mute is recorded", line: line)
        XCTAssertGreaterThan(microphone.capturedAt(after), unmuted - Self.longestDelivery, "Muted audio is not recorded", line: line)
        XCTAssertLessThan(microphone.capturedAt(after), unmuted + 0.03, "Speech after the unmute is recorded", line: line)
    }
}
