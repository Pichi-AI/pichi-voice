import CTranscribe
import Foundation

/// The scores of the CTC head behind the last successful run: natural log
/// probabilities of every class on every frame, frames by classes, row major.
public struct CTCScores: Sendable, Equatable {
    public let logProbabilities: [Float]
    public let frameCount: Int
    public let classCount: Int
}

/// Optional ABI adapter like `NativeEncoderFeatureAPI`: the official Intel Mac
/// and simulator slices lack these functions.
struct NativeCTCScoresAPI {
    typealias Getter = (OpaquePointer?, UnsafeMutablePointer<UInt32>?, UnsafeMutablePointer<UInt32>?,
        UnsafeMutablePointer<Float>?, UInt64) -> Int32
    typealias CGetter = @convention(c) (OpaquePointer?, UnsafeMutablePointer<UInt32>?, UnsafeMutablePointer<UInt32>?,
        UnsafeMutablePointer<Float>?, UInt64) -> Int32
    typealias CVersion = @convention(c) () -> UInt32
    typealias CPiece = @convention(c) (OpaquePointer?, Int32) -> UnsafePointer<CChar>?

    let get: Getter
    let piece: (OpaquePointer, Int32) -> String?

    static let resolved: Self? = {
        let run: NativeEncoderFeatureAPI.CRun = transcribe_run
        return ownImageSymbols(of: unsafeBitCast(run, to: UnsafeRawPointer.self)) { resolve($0) }
    }()

    static func resolve(_ lookup: (String) -> UnsafeMutableRawPointer?) -> Self? {
        guard let versionSymbol = lookup("transcribe_ctc_scores_api_version"),
              let getSymbol = lookup("transcribe_get_ctc_log_probs"),
              let pieceSymbol = lookup("transcribe_model_token_piece"),
              unsafeBitCast(versionSymbol, to: CVersion.self)() == 1 else { return nil }
        let get = unsafeBitCast(getSymbol, to: CGetter.self)
        let piece = unsafeBitCast(pieceSymbol, to: CPiece.self)
        return Self(get: { get($0, $1, $2, $3, $4) },
                    piece: { model, id in piece(model, id).map { String(cString: $0) } })
    }

    /// Nil when the run kept no scores: a model without a CTC head, or a batch.
    func copy(session: OpaquePointer, maximumBytes: Int) throws -> CTCScores? {
        var frames: UInt32 = 0
        var classes: UInt32 = 0
        func read(_ destination: UnsafeMutablePointer<Float>?, _ capacity: Int) -> transcribe_status {
            let code = self.get(session, &frames, &classes, destination, UInt64(capacity))
            return transcribe_status(rawValue: UInt32(bitPattern: code))
        }
        let status = read(nil, 0)
        if status == TRANSCRIBE_ERR_NOT_IMPLEMENTED { return nil }
        try TranscribeError.check(status, context: "ctc_scores")
        let expected = (frames, classes)
        let (count, overflow) = Int(frames).multipliedReportingOverflow(by: Int(classes))
        guard !overflow, count > 0 else { throw TranscribeError.invalidArgument("Invalid CTC score shape") }
        guard count <= maximumBytes / MemoryLayout<Float>.size else {
            throw TranscribeError.inputTooLong("CTC scores exceed the caller's byte limit")
        }
        var values = [Float](repeating: 0, count: count)
        try values.withUnsafeMutableBufferPointer {
            try TranscribeError.check(read($0.baseAddress, $0.count), context: "ctc_scores")
        }
        guard (frames, classes) == expected else {
            throw TranscribeError.invalidArgument("CTC scores changed while they were copied")
        }
        return CTCScores(logProbabilities: values, frameCount: Int(frames), classCount: Int(classes))
    }

    /// Every vocabulary piece by its number, nil for a model without a tokenizer
    /// or with an implausibly large one.
    func pieces(model: OpaquePointer, maximumCount: Int = 65_536) -> [String]? {
        var pieces: [String] = []
        while let text = self.piece(model, Int32(pieces.count)) {
            guard pieces.count < maximumCount else { return nil }
            pieces.append(text)
        }
        return pieces.isEmpty ? nil : pieces
    }
}

public extension Session {
    /// The CTC scores behind the last successful `run` of this session, copied
    /// under the model's compute lock. Nil with an engine or a model that keeps
    /// none.
    func ctcScores(maximumBytes: Int = 16 * 1_024 * 1_024) throws -> CTCScores? {
        guard let api = NativeCTCScoresAPI.resolved else { return nil }
        self.model.runLock.lock()
        defer { self.model.runLock.unlock() }
        return try api.copy(session: self.ptr, maximumBytes: maximumBytes)
    }
}

public extension Model {
    /// The vocabulary of the model by piece number, nil with an engine that
    /// cannot hand it out.
    var tokenPieces: [String]? { NativeCTCScoresAPI.resolved?.pieces(model: self.ptr) }
}
