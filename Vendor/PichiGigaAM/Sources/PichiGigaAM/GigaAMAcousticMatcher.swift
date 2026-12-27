import Foundation

/// Candidate-cut matching, not unrestricted keyword spotting. The provider owns
/// word boundaries, exact-rule protection and arbitration between dictionary labels.
public enum GigaAMAcousticMatcher {
    public static let encoderCalibrationVersion = "gigaam-encoder-loo-contrast-v1"
    public static let encoderCorroboratedMatchVersion = "gigaam-encoder-recorded-variant-contrast-v1"

    public struct Calibration: Equatable, Sendable {
        public let acceptanceDistance: Float
        public let referenceSpread: Float
        fileprivate let references: [GigaAMAcousticFeatures]
    }

    public struct Match: Equatable, Sendable {
        public let distance: Float
        /// Acoustic consistency only. The provider must still arbitrate word
        /// boundaries, competing labels and lexical/contextual evidence.
        public let accepted: Bool
    }

    /// Separate learned-feature calibration. MFCC operating points remain intact.
    public struct EncoderCalibration: Equatable, Sendable {
        public let acceptanceDistance: Float
        public let referenceSpread: Float
        public let maximumLeaveOneOutDistance: Float
        public let nearestContrastDistance: Float?
        fileprivate let references: [GigaAMEncoderFeatures]

        /// Effective cap for independently corroborated variants. The actual
        /// contrast boundary remains exclusive, including an identical example.
        public var corroboratedAcceptanceDistance: Float? {
            guard let contrast = self.nearestContrastDistance, contrast.isFinite, contrast > 0 else { return nil }
            return min(GigaAMAcousticMatcher.maximumEncoderDistance, contrast)
        }
    }

    // Conservative initial operating range for this cepstral representation.
    // These are not inherited Parakeet encoder thresholds or a general accuracy claim.
    private static let absoluteDistanceLimit: Float = 0.04
    private static let maximumReferenceSpread: Float = 0.22
    private static let minimumFrames = 4
    private static let maximumReferences = 10
    private static let maximumEncoderDistance: Float = 0.45
    private static let maximumEncoderReferenceError: Float = 0.35
    private static let maximumEncoderContrasts = 128

    /// Derive the operating point only from enrolled references and optional
    /// training contrasts. Every reference must generalize to two other examples.
    /// No held-out query, label spelling or desired success rate enters calibration.
    public static func calibrateEncoder(
        references: [GigaAMEncoderFeatures], contrastReferences: [GigaAMEncoderFeatures] = []
    ) throws -> EncoderCalibration? {
        try Task.checkCancellation()
        guard (3...Self.maximumReferences).contains(references.count),
              contrastReferences.count <= Self.maximumEncoderContrasts else { return nil }
        var pairwise = [[Float?]](repeating: [Float?](repeating: nil, count: references.count), count: references.count)
        var spread: Float = 0
        for index in references.indices {
            for other in 0..<index {
                guard let value = try self.distanceEncoder(references[index], references[other]) else { return nil }
                pairwise[index][other] = value; pairwise[other][index] = value
                spread = max(spread, value)
            }
        }
        var leaveOneOut: [Float] = []
        for index in references.indices {
            let scores = pairwise[index].compactMap { $0 }.sorted()
            guard scores.count >= 2 else { return nil }
            leaveOneOut.append((scores[0] + scores[1]) / 2)
        }
        guard let maximumError = leaveOneOut.max(), maximumError <= Self.maximumEncoderReferenceError,
              spread <= Self.maximumEncoderDistance else { return nil }
        var closestContrast: Float?
        for contrast in contrastReferences {
            try Task.checkCancellation()
            guard let score = try self.encoderScore(query: contrast, references: references) else { continue }
            closestContrast = min(closestContrast ?? score, score)
        }
        let threshold: Float
        if let closestContrast {
            // Overlapping reference/contrast distributions require better examples,
            // not a wider threshold. Identical contradictory examples fail closed.
            guard closestContrast - maximumError >= max(0.01, maximumError * 0.1) else { return nil }
            threshold = min(Self.maximumEncoderDistance, (maximumError + closestContrast) / 2)
        } else {
            // A single dictionary term remains useful without assuming an unseen
            // negative distribution. Use a smaller reference-only allowance.
            threshold = min(0.30, max(0.025, maximumError * 1.2 + 0.01))
        }
        return EncoderCalibration(acceptanceDistance: threshold, referenceSpread: spread,
            maximumLeaveOneOutDistance: maximumError, nearestContrastDistance: closestContrast, references: references)
    }

    public static func matchEncoder(
        query: GigaAMEncoderFeatures, references: [GigaAMEncoderFeatures],
        calibration: EncoderCalibration, negativeReferences: [GigaAMEncoderFeatures] = []
    ) throws -> Match? {
        try self.matchEncoder(query: query, references: references, calibration: calibration,
            negativeReferences: negativeReferences, acceptanceDistance: calibration.acceptanceDistance)
    }

    /// The caller must independently corroborate the current source against a
    /// recorded variant before choosing this method. Acoustic resemblance alone
    /// cannot supply that evidence. A usable training contrast is mandatory;
    /// reference-only calibration never enables this separate operating point.
    public static func matchEncoderCorroborated(
        query: GigaAMEncoderFeatures, references: [GigaAMEncoderFeatures],
        calibration: EncoderCalibration, negativeReferences: [GigaAMEncoderFeatures] = []
    ) throws -> Match? {
        try Task.checkCancellation()
        guard let contrast = calibration.nearestContrastDistance,
              let cap = calibration.corroboratedAcceptanceDistance else { return nil }
        guard let match = try self.matchEncoder(query: query, references: references, calibration: calibration,
            negativeReferences: negativeReferences, acceptanceDistance: cap) else { return nil }
        return Match(distance: match.distance, accepted: match.accepted && match.distance < contrast)
    }

    private static func matchEncoder(
        query: GigaAMEncoderFeatures, references: [GigaAMEncoderFeatures],
        calibration: EncoderCalibration, negativeReferences: [GigaAMEncoderFeatures], acceptanceDistance: Float
    ) throws -> Match? {
        try Task.checkCancellation()
        guard references == calibration.references, (3...Self.maximumReferences).contains(references.count),
              negativeReferences.count <= 32, calibration.acceptanceDistance.isFinite,
              (0...Self.maximumEncoderDistance).contains(calibration.acceptanceDistance),
              acceptanceDistance.isFinite, (0...Self.maximumEncoderDistance).contains(acceptanceDistance),
              let score = try self.encoderScore(query: query, references: references) else { return nil }
        guard score <= acceptanceDistance else { return Match(distance: score, accepted: false) }
        for negative in negativeReferences {
            if let distance = try self.distanceEncoder(negative, query),
               distance <= min(Self.maximumEncoderDistance, score + 0.01) {
                return Match(distance: score, accepted: false)
            }
        }
        return Match(distance: score, accepted: true)
    }

    private static func encoderScore(query: GigaAMEncoderFeatures, references: [GigaAMEncoderFeatures]) throws -> Float? {
        let scores = try references.compactMap { try self.distanceEncoder($0, query) }.sorted()
        guard scores.count >= 2 else { return nil }
        return (scores[0] + scores[1]) / 2
    }

    public static func distanceEncoder(_ reference: GigaAMEncoderFeatures, _ query: GigaAMEncoderFeatures) throws -> Float? {
        try Task.checkCancellation()
        guard let r = self.activeBounds(values: reference.values, dimension: GigaAMEncoderFeatures.dimension),
              let q = self.activeBounds(values: query.values, dimension: GigaAMEncoderFeatures.dimension) else { return nil }
        return try self.sequenceDistance(reference: reference.values, referenceRange: r,
            query: query.values, queryRange: q, dimension: GigaAMEncoderFeatures.dimension)
    }

    /// Every pair must be compatible; three unrelated recordings never form a
    /// permissive profile just because one pair happens to sound alike.
    public static func calibrate(references: [GigaAMAcousticFeatures]) throws -> Calibration? {
        try Task.checkCancellation()
        guard (3...Self.maximumReferences).contains(references.count),
              references.allSatisfy({ $0.frameCount >= Self.minimumFrames }) else { return nil }
        var distances: [Float] = []
        for i in references.indices {
            for j in 0..<i {
                guard let value = try self.distance(references[i], references[j]),
                      value <= Self.maximumReferenceSpread else { return nil }
                distances.append(value)
            }
        }
        guard let spread = distances.max() else { return nil }
        // Leave limited room for unseen contexts, with an absolute rejection
        // ceiling even when the enrollments themselves are unusually variable.
        let threshold = min(Self.absoluteDistanceLimit, max(0.02, spread * 1.35 + 0.025))
        return Calibration(acceptanceDistance: threshold, referenceSpread: spread, references: references)
    }

    public static func match(
        query: GigaAMAcousticFeatures,
        references: [GigaAMAcousticFeatures],
        calibration: Calibration,
        negativeReferences: [GigaAMAcousticFeatures] = []
    ) throws -> Match? {
        try Task.checkCancellation()
        guard references == calibration.references, (3...Self.maximumReferences).contains(references.count),
              negativeReferences.count <= 32,
              calibration.acceptanceDistance.isFinite,
              (0...Self.absoluteDistanceLimit).contains(calibration.acceptanceDistance) else { return nil }
        let distances = try references.compactMap { try self.distance($0, query) }.sorted()
        // Require agreement with two recordings rather than one nearest neighbor.
        guard distances.count >= 2 else { return nil }
        let value = (distances[0] + distances[1]) / 2
        guard value <= calibration.acceptanceDistance else { return Match(distance: value, accepted: false) }
        // A saved negative can only veto an acoustic acceptance. Similarity to
        // a negative never creates a positive candidate or widens its threshold.
        for negative in negativeReferences {
            if let distance = try self.distance(negative, query),
               distance <= min(Self.absoluteDistanceLimit, value + 0.01) {
                return Match(distance: value, accepted: false)
            }
        }
        return Match(distance: value, accepted: true)
    }

    /// Global DTW over two word cuts, with a duration-ratio guard, normalized
    /// progress band and small warp penalty. Memory is linear in sequence length.
    public static func distance(_ reference: GigaAMAcousticFeatures, _ query: GigaAMAcousticFeatures) throws -> Float? {
        try Task.checkCancellation()
        guard let r = self.activeBounds(reference), let q = self.activeBounds(query) else { return nil }
        return try self.sequenceDistance(reference: reference.values, referenceRange: r,
            query: query.values, queryRange: q, dimension: GigaAMAcousticFeatures.dimension)
    }

    private struct Alignment {
        var cost: Float = .infinity
        var steps: Int = 0
    }

    // Store just one row. On entry to column j it still holds the cost above.
    // The left neighbor is current and the old upper-left value is in diagonal.
    private static func sequenceDistance(
        reference: [Float], referenceRange r: Range<Int>, query: [Float], queryRange q: Range<Int>, dimension: Int
    ) throws -> Float? {
        let n = r.count, m = q.count
        guard n >= Self.minimumFrames, m >= Self.minimumFrames,
              Double(max(n, m)) / Double(min(n, m)) <= 1.8 else { return nil }
        var row = [Alignment](repeating: Alignment(), count: m + 1)
        row[0].cost = 0
        var first = 1, last = 0
        for i in 1...n {
            if i % 8 == 0 { try Task.checkCancellation() }
            // Both edges move right. Keep the original Double subtraction at the boundary.
            let progress = Double(i - 1) / Double(n - 1)
            while progress - Double(first - 1) / Double(m - 1) > 0.30 { first += 1 }
            while last < m, progress - Double(last) / Double(m - 1) >= -0.30 { last += 1 }
            // The next column past 'last' has never been visited. Clear the left
            // boundary after reading it so stale paths cannot re-enter the band.
            var diagonal = row[first - 1]
            row[first - 1] = Alignment()
            let start = (r.lowerBound + i - 1) * dimension
            var j = first
            while j <= last {
                let columns = last - j >= 3 ? 4 : 1
                let base = (q.lowerBound + j - 1) * dimension
                let dots = self.dotProducts(reference, start, query, base, dimension, columns)
                for lane in 0..<columns {
                    let cost = 1 - min(1, max(-1, dots[lane]))
                    let above = row[j], left = row[j - 1]
                    var best = diagonal
                    if above.cost + 0.025 < best.cost { best = Alignment(cost: above.cost + 0.025, steps: above.steps) }
                    if left.cost + 0.025 < best.cost { best = Alignment(cost: left.cost + 0.025, steps: left.steps) }
                    row[j] = Alignment(cost: best.cost + cost, steps: best.steps + 1)
                    diagonal = above
                    j += 1
                }
            }
        }
        try Task.checkCancellation()
        guard row[m].cost.isFinite, row[m].steps > 0 else { return nil }
        return row[m].cost / Float(row[m].steps)
    }

    // Interleave four independent columns, never the dimensions within a dot.
    // This keeps each Float reduction in its original order, including the tail.
    private static func dotProducts(
        _ reference: [Float], _ start: Int, _ query: [Float], _ base: Int, _ dimension: Int, _ columns: Int
    ) -> SIMD4<Float> {
        var x: Float = 0, y: Float = 0, z: Float = 0, w: Float = 0
        if columns == 4 {
            let b = base + dimension, c = b + dimension, d = c + dimension
            for k in 0..<dimension {
                let value = reference[start + k]
                x += value * query[base + k]
                y += value * query[b + k]
                z += value * query[c + k]
                w += value * query[d + k]
            }
        } else {
            for k in 0..<dimension { x += reference[start + k] * query[base + k] }
        }
        return SIMD4(x, y, z, w)
    }

    private static func activeBounds(_ features: GigaAMAcousticFeatures) -> Range<Int>? {
        self.activeBounds(values: features.values, dimension: GigaAMAcousticFeatures.dimension)
    }

    private static func activeBounds(values: [Float], dimension: Int) -> Range<Int>? {
        var first: Int?, last = 0, active = 0
        for row in 0..<(values.count / dimension) {
            let start = row * dimension
            if values[start..<(start + dimension)].contains(where: { $0 != 0 }) {
                first = first ?? row
                last = row
                active += 1
            }
        }
        guard let first, active >= Self.minimumFrames, active * 2 >= last - first + 1 else { return nil }
        return first..<(last + 1)
    }
}
