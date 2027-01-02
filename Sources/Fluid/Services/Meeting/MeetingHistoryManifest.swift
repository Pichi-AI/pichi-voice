#if canImport(yyjson)
import Darwin
import Foundation
import yyjson

/// Decode long, compact transcripts one object at a time for the history list.
/// The session and each segment still own their Codable schema. In particular,
/// ReadableText can distinguish a correction from a recognizer's unknown mark.
/// No borrowed value is returned to the store.
nonisolated enum MeetingHistoryManifest {
    private static let key = Data(#""transcriptSegments""#.utf8)
    private static let escaped = Data(#"\u"#.utf8)

    static func decode(_ data: Data, with decoder: JSONDecoder) throws -> MeetingSession? {
        // The scanner already bounds the manifest size and the usable transcript prefix.
        guard let scan = try MeetingRecoveryManifest.scan(data) else { return nil }
        do {
            let compact = scan.compact
            let start = scan.scanned.lowerBound
            // Never substitute an array when there could be two spellings of its key.
            let before = start - self.key.count - 2
            guard compact.range(of: self.escaped) == nil,
                  compact.range(of: self.key, in: 0..<before) == nil,
                  compact.range(of: self.key, in: start..<compact.endIndex) == nil else { return nil }
            // Check the metadata before building thousands of rows. If migration
            // might write the manifest, only the original decoder can supply it.
            try Task.checkCancellation()
            var session = try decoder.decode(MeetingSession.self, from: compact)
            guard session.requiresEncryptedPersistence != true,
                  session.transcriptTimeDomain != nil || session.resultSidecarReference == nil,
                  !MeetingAutomaticNaming.mayApply(to: session) else { return nil }
            var segments = try self.read(data, scanned: scan.scanned, decoder: decoder)
            // A large object near the end stays in the compact document, along
            // with every following object. The prefix must precede them all.
            segments.append(contentsOf: session.transcriptSegments)
            session.transcriptSegments = segments
            return session
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Preserve the original decoder's handling and error path for the complete file.
            return nil
        }
    }

    private static func read(_ data: Data, scanned: Range<Int>, decoder: JSONDecoder) throws -> [MeetingTranscriptSegment] {
        var segments: [MeetingTranscriptSegment] = []
        try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            var pending: Range<Int>?
            // Uncommon shapes (such as attribution candidate arrays) stay with
            // JSONDecoder. Group adjacent objects without copying the whole array.
            func flush() throws {
                guard let range = pending else { return }
                var block = Data([UInt8(ascii: "[")])
                block.append(contentsOf: bytes[range])
                block.append(UInt8(ascii: "]"))
                segments += try decoder.decode([MeetingTranscriptSegment].self, from: block)
                pending = nil
            }
            let offset = try MeetingRecoveryManifest.endOfScannedPrefix(in: bytes, from: scanned.lowerBound) { root, range in
                if let segment = try? MeetingTranscriptSegment(from: Value(node: root)) {
                    try flush()
                    segments.append(segment)
                } else {
                    let first = pending?.lowerBound ?? range.lowerBound
                    pending = first..<range.upperBound
                    if range.upperBound - first >= 64 * 1024 { try flush() }
                }
            }
            guard offset == scanned.upperBound else { throw Fallback.useFoundation }
            try flush()
        }
        try Task.checkCancellation()
        return segments
    }

    /// The decoder is private to synchronous MeetingTranscriptSegment decoding.
    /// Its document belongs to the scanner, only until the current visit returns.
    private typealias Node = UnsafeMutablePointer<yyjson_val>
    private enum Fallback: Error { case useFoundation }

    private struct Value: Decoder, SingleValueDecodingContainer {
        let node: Node
        var codingPath: [any CodingKey] { [] }
        var userInfo: [CodingUserInfoKey: Any] { [:] }

        func field<T: Decodable>(_ type: T.Type) throws -> T {
            if type == UUID.self, let id = self.identifier(), let value = id as? T { return value }
            return try T(from: self)
        }

        private static let hex: [UInt8] = (0...255).map { code in
            switch code {
            case 48...57: UInt8(code - 48)
            case 65...70: UInt8(code - 55)
            case 97...102: UInt8(code - 87)
            default: 0xFF
            }
        }

        // IDs repeat for each word. Accept only the standard ASCII spelling and
        // leave any other representation to UUID's own Decodable implementation.
        private func identifier() -> UUID? {
            guard let raw = yyjson_get_str(node), yyjson_get_len(node) == 36 else { return nil }
            let source = UnsafeRawBufferPointer(start: raw, count: 36)
            guard source[8] == 45, source[13] == 45, source[18] == 45, source[23] == 45 else { return nil }
            var bytes: uuid_t = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
            let success = withUnsafeMutableBytes(of: &bytes) { output in
                var start = 0
                for i in output.indices {
                    if i == 4 || i == 6 || i == 8 || i == 10 { start += 1 }
                    let high = Self.hex[Int(source[start])]
                    let low = Self.hex[Int(source[start + 1])]
                    guard (high | low) <= 15 else { return false }
                    output[i] = high << 4 | low
                    start += 2
                }
                return true
            }
            return success ? UUID(uuid: bytes) : nil
        }

        func container<Key: CodingKey>(keyedBy type: Key.Type) throws -> KeyedDecodingContainer<Key> {
            guard yyjson_is_obj(node), yyjson_obj_size(node) <= 48 else { throw Fallback.useFoundation }
            // Bounded objects only. Leave duplicate keys to the platform decoder.
            var iterator = yyjson_obj_iter_with(node)
            while let key = yyjson_obj_iter_next(&iterator) {
                guard let name = yyjson_get_str(key), yyjson_get_len(key) == strlen(name),
                      yyjson_obj_getn(node, name, yyjson_get_len(key)) == yyjson_obj_iter_get_val(key)
                else { throw Fallback.useFoundation }
            }
            return KeyedDecodingContainer(Object<Key>(node: node))
        }

        func unkeyedContainer() throws -> any UnkeyedDecodingContainer { throw Fallback.useFoundation }
        func singleValueContainer() throws -> any SingleValueDecodingContainer { self }
        func decodeNil() -> Bool { yyjson_is_null(node) }

        func decode(_ type: String.Type) throws -> String {
            guard let raw = yyjson_get_str(node) else { throw Fallback.useFoundation }
            return try self.string(at: raw)
        }

        private func string(at raw: UnsafePointer<CChar>) throws -> String {
            let bytes = UnsafeRawBufferPointer(start: raw, count: yyjson_get_len(node))
            guard let string = String(bytes: bytes, encoding: .utf8) else { throw Fallback.useFoundation }
            return string
        }

        func decode(_ type: Bool.Type) throws -> Bool {
            guard yyjson_is_bool(node) else { throw Fallback.useFoundation }
            return yyjson_get_bool(node)
        }

        // Read the spelling, never a floating-point approximation of an Int64.
        private func number() throws -> String {
            guard let raw = yyjson_get_raw(node), yyjson_get_len(node) < 32 else { throw Fallback.useFoundation }
            return try self.string(at: raw)
        }

        func decode(_ type: Double.Type) throws -> Double {
            let raw = try self.number()
            guard let value = Double(raw), value.isFinite, value != 0 || raw == "0" || raw == "-0" || raw == "0.0"
            else { throw Fallback.useFoundation }
            return value
        }

        func decode<T: Decodable & FixedWidthInteger>(_ type: T.Type) throws -> T {
            guard let value = T(try self.number()) else { throw Fallback.useFoundation }
            return value
        }

        func decode(_ type: Float.Type) throws -> Float { throw Fallback.useFoundation }
        func decode<T: Decodable>(_ type: T.Type) throws -> T { throw Fallback.useFoundation }
    }

    private struct Object<Key: CodingKey>: KeyedDecodingContainerProtocol {
        let node: Node
        var codingPath: [any CodingKey] { [] }

        var allKeys: [Key] {
            var iterator = yyjson_obj_iter_with(node)
            var keys: [Key] = []
            while let field = yyjson_obj_iter_next(&iterator) {
                if let name = yyjson_get_str(field), let key = Key(stringValue: String(cString: name)) { keys.append(key) }
            }
            return keys
        }

        private func lookup(_ key: Key) -> Node? {
            let name = key.stringValue
            return name.withCString { yyjson_obj_getn(node, $0, name.utf8.count) }
        }

        private func child(_ key: Key) throws -> Value {
            guard let node = self.lookup(key) else { throw Fallback.useFoundation }
            return Value(node: node)
        }

        func contains(_ key: Key) -> Bool { self.lookup(key) != nil }
        func decodeNil(forKey key: Key) throws -> Bool { try self.child(key).decodeNil() }
        func decode<T: Decodable>(_ type: T.Type, forKey key: Key) throws -> T { try self.child(key).field(type) }
        func decodeIfPresent<T: Decodable>(_ type: T.Type, forKey key: Key) throws -> T? {
            guard let node = self.lookup(key), !yyjson_is_null(node) else { return nil }
            return try Value(node: node).field(type)
        }

        func nestedContainer<K: CodingKey>(keyedBy type: K.Type, forKey key: Key) throws -> KeyedDecodingContainer<K> {
            throw Fallback.useFoundation
        }
        func nestedUnkeyedContainer(forKey key: Key) throws -> any UnkeyedDecodingContainer { throw Fallback.useFoundation }
        func superDecoder() throws -> any Decoder { throw Fallback.useFoundation }
        func superDecoder(forKey key: Key) throws -> any Decoder { throw Fallback.useFoundation }
    }
}
#endif
