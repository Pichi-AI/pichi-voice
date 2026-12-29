#if arch(arm64)
import Compression
@preconcurrency import CoreML
import CryptoKit
import Darwin
import Foundation

/// A second layout of the installed fast128 CPU checkpoint. The app ships only
/// operations and offsets. All learned values come from the verified installation.
nonisolated enum MobileSpeakerShortLayout {
    enum Failure: Error { case invalidLayout, insufficientResources }
    static let rows = 228
    static let activeLimit = 218
    static let profile = MeetingNemotronModelProfile.experimentalFast128FP16CPU
    private static let specificationDigest = "2e764d3866e954005116f3782cfb257572096b879d167a15df6e1e3873091b0d"

    static func layout(_ recipe: Data) throws -> Data {
        guard (1...65_536).contains(recipe.count) else { throw Failure.invalidLayout }
        // A spare byte distinguishes exact length from a truncated decompression.
        var bytes = Data(count: 341_872)
        let count = bytes.withUnsafeMutableBytes { dst in
            recipe.withUnsafeBytes { src in
                guard let target = dst.bindMemory(to: UInt8.self).baseAddress,
                      let source = src.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_decode_buffer(target, dst.count, source, src.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard count == 341_871 else { throw Failure.invalidLayout }
        bytes.removeLast()
        return bytes
    }

    static func specification(recipe: Data, weights: FileHandle, program: FileHandle) throws -> Data {
        let data = try layout(recipe)
        func read(_ file: FileHandle, _ offset: UInt64, _ size: Int) throws -> Data {
            try file.seek(toOffset: offset)
            guard let value = try file.read(upToCount: size), value.count == size else { throw Failure.invalidLayout }
            return value
        }
        // The two truncated positional tables and the eight values of the
        // classifier bias are omitted by tools/generate_short_speaker_layout.py.
        var result = Data()
        result.reserveCapacity(400_255)
        result.append(data[..<5701])
        result.append(try read(weights, 2_630_272, rows * 64 * 2))
        result.append(data[5701..<5849])
        result.append(try read(weights, 2_686_144, rows * 64 * 2))
        result.append(data[5849..<338_861])
        let bias = try read(program, 499_689, 94)
        guard let text = String(data: bias, encoding: .ascii) else { throw Failure.invalidLayout }
        let values = text.components(separatedBy: ", ")
        guard values.count == 8 else { throw Failure.invalidLayout }
        for item in values {
            guard let value = Double(item), Float16(value).isFinite else { throw Failure.invalidLayout }
            var bits = Float16(value).bitPattern.littleEndian
            withUnsafeBytes(of: &bits) { result.append(contentsOf: $0) }
        }
        result.append(data[338_861...])
        guard result.count == 400_255,
              SHA256.hash(data: result).map({ String(format: "%02x", $0) }).joined() == specificationDigest
        else { throw Failure.invalidLayout }
        return result
    }

    /// Keep the installed bundle and Core ML's compiler output intact.
    static func stage(_ artifact: MeetingNemotronModelArtifact, in package: URL, recipe: Data) throws {
        guard artifact.profile == profile, let original = artifact.compiledModelURL,
              artifact.packageURL == MeetingNemotronModelLocator.defaultPackageURL(profile: profile).standardizedFileURL,
              try MeetingModelInstaller.validate(artifact.packageURL, profile: profile) == artifact
        else { throw Failure.invalidLayout }
        let folder = package.appendingPathComponent("Data/com.apple.CoreML", isDirectory: true)
        let target = folder.appendingPathComponent("weights/weight.bin")
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        let weights = original.appendingPathComponent("weights/weight.bin")
        // Do not allocate another full checkpoint if the volume cannot share blocks.
        guard clonefile(weights.path, target.path, UInt32(CLONE_NOFOLLOW)) == 0 else { throw Failure.insufficientResources }
        let descriptor = try FileHandle(forReadingFrom: original.appendingPathComponent("model.mil"))
        defer { try? descriptor.close() }
        let parameters = try FileHandle(forReadingFrom: target)
        defer { try? parameters.close() }
        let model = try specification(recipe: recipe, weights: parameters, program: descriptor)
        try Task.checkCancellation()
        try model.write(to: folder.appendingPathComponent("model.mlmodel"), options: .atomic)
        let modelID = UUID().uuidString
        let metadata = ["fileFormatVersion": "1.0.0", "rootModelIdentifier": modelID, "itemInfoEntries": [
            modelID: ["name": "model.mlmodel", "author": "com.apple.CoreML",
                      "description": "CoreML Model Specification", "path": "com.apple.CoreML/model.mlmodel"],
            UUID().uuidString: ["name": "weights", "author": "com.apple.CoreML",
                                "description": "CoreML Model Weights", "path": "com.apple.CoreML/weights"]
        ]] as [String: Any]
        try JSONSerialization.data(withJSONObject: metadata).write(to: package.appendingPathComponent("Manifest.json"))
    }
}
#endif
