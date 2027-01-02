import Foundation

extension TranscriptionHistoryStore {
    /// One scratch buffer per search. No second copy of history survives a
    /// search, a correction or a profile change. Unusual or long fields use
    /// the original Unicode comparison, including canonical equivalence.
    nonisolated struct HistoryLiteralSearch {
        private let query: String
        private var needle: [UInt8]
        private var scratch = [UInt8](repeating: 0, count: 4096)

        init(lowercased: String) {
            self.query = lowercased
            var buffer = [UInt8](repeating: 0, count: 4096)
            let count = Self.fold(lowercased, into: &buffer) ?? 0
            self.needle = Array(buffer.prefix(count))
        }

        mutating func matches(_ entry: TranscriptionHistoryEntry) -> Bool {
            let source = entry.sourceTranscriptText
            return self.contains(source)
                || (!Self.sameBytes(entry.processedText, source) && self.contains(entry.processedText))
                || self.contains(entry.appName) || self.contains(entry.windowTitle)
        }

        // Skip a duplicate final field only for identical UTF-8. Generic
        // sequence equality visits each byte separately on a miss.
        private static func sameBytes(_ first: String, _ second: String) -> Bool {
            var first = first, second = second
            return first.withUTF8 { lhs in
                second.withUTF8 { rhs in
                    guard lhs.count == rhs.count else { return false }
                    guard let a = lhs.baseAddress, let b = rhs.baseAddress else { return lhs.isEmpty }
                    return memcmp(a, b, lhs.count) == 0
                }
            }
        }

        mutating func contains(_ field: String) -> Bool {
            guard !self.needle.isEmpty, let count = Self.fold(field, into: &self.scratch) else {
                return field.lowercased().contains(self.query)
            }
            guard count >= self.needle.count else { return false }
            return self.scratch.withUnsafeBufferPointer { bytes in
                self.needle.withUnsafeBufferPointer { term in
                    memmem(bytes.baseAddress, count, term.baseAddress, term.count) != nil
                }
            }
        }

        /// Printable ASCII and the 33 Russian letters have a one-to-one
        /// lowercase mapping. Keep ё distinct from е and й distinct from и.
        /// Each scalar becomes one byte, so a hit cannot split a character.
        private static func fold(_ text: String, into buffer: inout [UInt8]) -> Int? {
            var text = text
            guard text.utf8.count <= buffer.count else { return nil }
            return buffer.withUnsafeMutableBufferPointer { out in
                text.withUTF8 { bytes in
                    var i = 0, written = 0
                    while i < bytes.count {
                        let byte = bytes[i]
                        i += 1
                        if byte >= 32, byte < 127 {
                            out[written] = byte >= 65 && byte <= 90 ? byte + 32 : byte
                        } else if byte == 0xD0 || byte == 0xD1 {
                            // A Swift String always contains well-formed UTF-8.
                            let next = bytes[i]
                            i += 1
                            if byte == 0xD0 && next >= 0x90 {
                                out[written] = 128 + ((next - 0x90) & 31)
                            } else if byte == 0xD1 && next <= 0x8F {
                                out[written] = 144 + (next - 0x80)
                            } else if (byte == 0xD0 && next == 0x81) || (byte == 0xD1 && next == 0x91) {
                                out[written] = 160
                            } else { return nil }
                        } else { return nil }
                        written += 1
                    }
                    return written
                }
            }
        }
    }
}
