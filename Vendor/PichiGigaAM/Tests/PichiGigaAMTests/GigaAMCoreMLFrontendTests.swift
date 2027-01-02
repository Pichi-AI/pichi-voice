import Accelerate
import Foundation
import XCTest
@testable import PichiGigaAM

final class GigaAMCoreMLFrontendTests: XCTestCase {
    func testFrameValidationRejectsNonfiniteValuesOfEitherSignAtEveryBoundary() {
        let valid: [Float] = [0, -0.0, .leastNonzeroMagnitude, -.leastNormalMagnitude, .greatestFiniteMagnitude]
        XCTAssertTrue(GigaAMFrontend.allFinite([]))
        XCTAssertTrue(GigaAMFrontend.allFinite(valid))
        for value: Float in [.infinity, -.infinity, .nan, -.nan, .signalingNaN, -.signalingNaN] {
            for index in valid.indices {
                var frame = valid
                frame[index] = value
                XCTAssertFalse(GigaAMFrontend.allFinite(frame))
            }
        }
    }

    func testPublishedTablesUseBinMajorLayoutWithoutRegeneratingWeights() throws {
        let root = try self.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        var window = [Float](repeating: 0, count: 320)
        window[0] = 1
        var filters = [Float](repeating: 0, count: 64 * 161)
        for mel in 0..<64 { filters[mel * 64 + mel] = Float(mel + 1) / 67 }
        try self.write(window, to: root.appendingPathComponent("window.f32"))
        try self.write(filters, to: root.appendingPathComponent("filters.f32"))
        let frontend = try GigaAMFrontend(windowURL: root.appendingPathComponent("window.f32"),
                                         melFilterbankURL: root.appendingPathComponent("filters.f32"))
        var samples = [Float](repeating: 0, count: 320)
        samples[0] = 2
        let output = frontend.features(samples)
        XCTAssertEqual(output.frameCount, 1)
        for mel in 0..<64 {
            XCTAssertEqual(output.values[mel], log(4 * Float(mel + 1) / 67), accuracy: 0.00001)
        }
    }

    func testArbitraryBandsMatchDenseSumsBitForBitAcrossPowerOverflow() throws {
        let root = try self.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let window = (0..<320).map { Float($0 % 17) / 17 }
        var filters = [Float](repeating: 0, count: 64 * 161)
        filters[1] = 0.25
        filters[160 * 64 + 2] = 0.5
        filters[3] = 0.125
        filters[73 * 64 + 3] = -0.01
        filters[160 * 64 + 3] = 0.75
        for bin in 0..<161 {
            filters[bin * 64 + 4] = Float(bin + 1) / 161
            filters[bin * 64 + 5] = -1
        }
        let windowURL = root.appendingPathComponent("window.f32")
        let filtersURL = root.appendingPathComponent("filters.f32")
        try self.write(window, to: windowURL)
        try self.write(filters, to: filtersURL)
        let frontend = try GigaAMFrontend(windowURL: windowURL, melFilterbankURL: filtersURL)
        var samples = (0..<800).map { Float(sin(Double($0) * 0.13)) }
        samples[328] = 1e20
        let original = samples.map(\.bitPattern)
        let output = frontend.features(samples)
        XCTAssertEqual(samples.map(\.bitPattern), original)
        XCTAssertEqual(output.frameCount, 4)

        let setup = try XCTUnwrap(vDSP_DFT_zop_CreateSetup(nil, 320, .FORWARD))
        defer { vDSP_DFT_DestroySetup(setup) }
        let zeros = [Float](repeating: 0, count: 320)
        for frame in 0..<4 {
            let input = (0..<320).map { samples[frame * 160 + $0] * window[$0] }
            var real = zeros
            var imaginary = zeros
            vDSP_DFT_Execute(setup, input, zeros, &real, &imaginary)
            let power = (0..<161).map { bin -> Float in
                real[bin] * real[bin] + imaginary[bin] * imaginary[bin]
            }
            XCTAssertEqual(power.allSatisfy(\.isFinite), frame == 0 || frame == 3)
            for mel in 0..<64 {
                var sum = 0.0
                for bin in 0..<161 {
                    sum += Double(power[bin]) * Double(filters[bin * 64 + mel])
                }
                let expected = Float(log(min(max(sum, 1e-9), 1e9)))
                XCTAssertEqual(output.values[mel * 4 + frame].bitPattern, expected.bitPattern)
            }
        }
    }

    func testTablesRejectIncompletePairTruncationAndNonfiniteValues() throws {
        let root = try self.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let window = root.appendingPathComponent("window.f32")
        let filters = root.appendingPathComponent("filters.f32")
        try self.write([Float](repeating: 1, count: 320), to: window)
        try self.write([Float](repeating: 0, count: 64 * 161), to: filters)
        XCTAssertThrowsError(try GigaAMFrontend(windowURL: window))
        XCTAssertThrowsError(try GigaAMFrontend(melFilterbankURL: filters))
        try self.write([Float](repeating: 1, count: 319), to: window)
        XCTAssertThrowsError(try GigaAMFrontend(windowURL: window, melFilterbankURL: filters))
        var invalid = [Float](repeating: 1, count: 320)
        invalid[3] = .nan
        try self.write(invalid, to: window)
        XCTAssertThrowsError(try GigaAMFrontend(windowURL: window, melFilterbankURL: filters))
    }

    private func directory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("gigaam-tables-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func write(_ values: [Float], to url: URL) throws {
        var data = Data()
        for value in values {
            var bits = value.bitPattern.littleEndian
            data.append(Data(bytes: &bits, count: MemoryLayout<UInt32>.size))
        }
        try data.write(to: url)
    }
}
