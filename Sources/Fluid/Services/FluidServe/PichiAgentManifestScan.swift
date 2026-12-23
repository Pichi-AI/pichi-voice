import Foundation

/// Finds values inside a saved meeting without decoding all of it.
///
/// A finished meeting keeps every word as its own segment with timing evidence, so an hour takes
/// several megabytes and most of a second to decode. A list of hundreds of meetings needs a few
/// short fields, and a search needs only the words. This reads just those, on the bytes themselves.
/// The full decoder still reads the one meeting that `get_record` returns.
nonisolated struct PichiAgentManifestScan {
    private let bytes: UnsafeBufferPointer<UInt8>

    init(_ bytes: UnsafeBufferPointer<UInt8>) { self.bytes = bytes }

    /// Calls `body` with each member of the object at `start`; it returns false to stop.
    /// Returns false when the bytes are not a well-formed object as far as they were read.
    func forEachMember(of start: Int = 0, _ body: (_ key: Range<Int>, _ value: Range<Int>) -> Bool) -> Bool {
        guard var index = self.skipSpace(start), self.bytes[index] == UInt8(ascii: "{"),
              let first = self.skipSpace(index + 1) else { return false }
        index = first
        if self.bytes[index] == UInt8(ascii: "}") { return true }
        while true {
            guard self.bytes[index] == UInt8(ascii: "\""), let keyEnd = self.endOfString(index),
                  let colon = self.skipSpace(keyEnd), self.bytes[colon] == UInt8(ascii: ":"),
                  let value = self.skipSpace(colon + 1), let valueEnd = self.endOfValue(value) else { return false }
            if !body((index + 1)..<(keyEnd - 1), value..<valueEnd) { return true }
            guard let next = self.skipSpace(valueEnd) else { return false }
            if self.bytes[next] == UInt8(ascii: "}") { return true }
            guard self.bytes[next] == UInt8(ascii: ","), let following = self.skipSpace(next + 1) else { return false }
            index = following
        }
    }

    /// The same for the elements of an array.
    func forEachElement(of start: Int, _ body: (Range<Int>) -> Bool) -> Bool {
        guard var index = self.skipSpace(start), self.bytes[index] == UInt8(ascii: "["),
              let first = self.skipSpace(index + 1) else { return false }
        index = first
        if self.bytes[index] == UInt8(ascii: "]") { return true }
        while true {
            guard let end = self.endOfValue(index) else { return false }
            if !body(index..<end) { return true }
            guard let next = self.skipSpace(end) else { return false }
            if self.bytes[next] == UInt8(ascii: "]") { return true }
            guard self.bytes[next] == UInt8(ascii: ","), let following = self.skipSpace(next + 1) else { return false }
            index = following
        }
    }

    func matches(_ range: Range<Int>, _ text: StaticString) -> Bool {
        guard range.count == text.utf8CodeUnitCount, let base = self.bytes.baseAddress else { return false }
        return memcmp(base + range.lowerBound, text.utf8Start, range.count) == 0
    }

    func data(_ range: Range<Int>) -> Data { Data(self.bytes[range]) }

    /// The bytes of a string value without its quotes, or nil when it has escapes to decode.
    func plainString(_ range: Range<Int>) -> UnsafeBufferPointer<UInt8>? {
        guard range.count >= 2, self.bytes[range.lowerBound] == UInt8(ascii: "\"") else { return nil }
        let content = UnsafeBufferPointer(rebasing: self.bytes[(range.lowerBound + 1)..<(range.upperBound - 1)])
        guard !content.isEmpty, let start = content.baseAddress else { return content }
        return memchr(start, Int32(UInt8(ascii: "\\")), content.count) == nil ? content : nil
    }

    func string(_ range: Range<Int>) -> String? {
        if let plain = self.plainString(range) { return String(decoding: plain, as: UTF8.self) }
        return try? JSONSerialization.jsonObject(with: self.data(range), options: [.fragmentsAllowed]) as? String
    }

    func integer(_ range: Range<Int>) -> Int? {
        Int(String(decoding: self.bytes[range], as: UTF8.self))
    }

    // MARK: - Bytes

    private func skipSpace(_ start: Int) -> Int? {
        var index = start
        while index < self.bytes.count {
            switch self.bytes[index] {
            case 0x20, 0x0A, 0x0D, 0x09: index += 1
            default: return index
            }
        }
        return nil
    }

    /// `start` is the opening quote; the result is the index after the closing one.
    private func endOfString(_ start: Int) -> Int? {
        var index = start + 1
        while index < self.bytes.count {
            switch self.bytes[index] {
            case UInt8(ascii: "\""): return index + 1
            case UInt8(ascii: "\\"): index += 2
            default: index += 1
            }
        }
        return nil
    }

    private func endOfValue(_ start: Int) -> Int? {
        guard start < self.bytes.count else { return nil }
        switch self.bytes[start] {
        case UInt8(ascii: "\""):
            return self.endOfString(start)
        case UInt8(ascii: "{"), UInt8(ascii: "["):
            var depth = 0
            var index = start
            while index < self.bytes.count {
                switch self.bytes[index] {
                case UInt8(ascii: "\""):
                    guard let end = self.endOfString(index) else { return nil }
                    index = end
                    continue
                case UInt8(ascii: "{"), UInt8(ascii: "["): depth += 1
                case UInt8(ascii: "}"), UInt8(ascii: "]"):
                    depth -= 1
                    if depth == 0 { return index + 1 }
                default: break
                }
                index += 1
            }
            return nil
        default:
            var index = start
            while index < self.bytes.count {
                switch self.bytes[index] {
                case UInt8(ascii: ","), UInt8(ascii: "}"), UInt8(ascii: "]"), 0x20, 0x0A, 0x0D, 0x09:
                    return index > start ? index : nil
                default: index += 1
                }
            }
            return nil
        }
    }
}

/// Text prepared for searching: lower case, no accents, one space between words.
/// Ordinary Russian and English go through a table; other writing uses the system's folding.
nonisolated struct PichiAgentFoldedText {
    private(set) var bytes: [UInt8] = []

    init() {}
    init(_ text: String) { self.append(text) }

    mutating func reserve(_ count: Int) { self.bytes.reserveCapacity(count) }

    mutating func append(_ text: String) {
        var text = text
        text.withUTF8 { self.append($0) }
    }

    /// Adds one piece of text, separated by a space from what is already there.
    mutating func append(_ text: UnsafeBufferPointer<UInt8>) {
        let start = self.bytes.count
        self.appendSpace()
        var index = 0
        while index < text.count {
            let byte = text[index]
            switch byte {
            case UInt8(ascii: "A")...UInt8(ascii: "Z"): self.bytes.append(byte + 0x20)
            case 0...0x20: self.appendSpace()
            case 0x21...0x7F: self.bytes.append(byte)
            case 0xD0, 0xD1:
                guard index + 1 < text.count, let folded = Self.cyrillic(byte, text[index + 1]) else {
                    return self.appendSlowly(text, from: start)
                }
                self.bytes.append(folded.0)
                self.bytes.append(folded.1)
                index += 1
            case 0xE2 where index + 2 < text.count && text[index + 1] == 0x80:
                // Dashes, quotes and other general punctuation have neither case nor accents.
                self.bytes.append(contentsOf: text[index...(index + 2)])
                index += 2
            default: return self.appendSlowly(text, from: start)
            }
            index += 1
        }
    }

    private mutating func appendSpace() {
        if let last = self.bytes.last, last != 0x20 { self.bytes.append(0x20) }
    }

    private mutating func appendSlowly(_ text: UnsafeBufferPointer<UInt8>, from start: Int) {
        self.bytes.removeSubrange(start...)
        self.appendSpace()
        let folded = String(decoding: text, as: UTF8.self)
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
        for word in folded.split(whereSeparator: \.isWhitespace) {
            self.appendSpace()
            self.bytes.append(contentsOf: word.utf8)
        }
    }

    /// The basic Russian letters; й and ё lose their marks as the system's folding does it.
    private static func cyrillic(_ lead: UInt8, _ trail: UInt8) -> (UInt8, UInt8)? {
        switch (lead, trail) {
        case (0xD0, 0x81), (0xD1, 0x91): return (0xD0, 0xB5)
        case (0xD0, 0x99), (0xD0, 0xB9): return (0xD0, 0xB8)
        case (0xD0, 0x90...0x9F): return (0xD0, trail + 0x20)
        case (0xD0, 0xA0...0xAF): return (0xD1, trail - 0x20)
        case (0xD0, 0xB0...0xBF), (0xD1, 0x80...0x8F): return (lead, trail)
        default: return nil
        }
    }

    func firstIndex(of needle: PichiAgentFoldedText) -> Int? {
        guard !needle.bytes.isEmpty else { return nil }
        return self.bytes.withUnsafeBytes { hay in
            needle.bytes.withUnsafeBytes { needle in
                guard let start = hay.baseAddress else { return nil }
                return memmem(start, hay.count, needle.baseAddress, needle.count).map { start.distance(to: UnsafeRawPointer($0)) }
            }
        }
    }
}
