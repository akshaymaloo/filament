import Foundation

/// Whitespace-separated tokens read in place from a text mesh's bytes, so a
/// large file is never decoded into a `String` plus a full token array
/// before limits and cancellation get a chance to run.
struct ByteTokenizer {
    typealias Token = Slice<UnsafeRawBufferPointer>

    private let bytes: UnsafeRawBufferPointer
    private let end: Int
    private var position: Int

    init(_ bytes: UnsafeRawBufferPointer, from start: Int = 0, to end: Int? = nil) {
        self.bytes = bytes
        self.position = start
        self.end = end ?? bytes.count
    }

    mutating func next() -> Token? {
        while position < end, Self.isSpace(bytes[position]) { position += 1 }
        guard position < end else { return nil }
        let start = position
        while position < end, !Self.isSpace(bytes[position]) { position += 1 }
        return bytes[start..<position]
    }

    @inline(__always) static func isSpace(_ byte: UInt8) -> Bool {
        byte == 0x20 || (0x09...0x0D).contains(byte)
    }

    @inline(__always) static func isLineEnd(_ byte: UInt8) -> Bool {
        byte == 0x0A || byte == 0x0D
    }

    static func string(_ token: Token) -> String {
        String(decoding: token, as: UTF8.self)
    }

    static func float(_ token: Token) -> Float? {
        Float(string(token))
    }

    static func double(_ token: Token) -> Double? {
        Double(string(token))
    }

    static func equals(_ token: Token, lowercase keyword: StaticString) -> Bool {
        guard token.count == keyword.utf8CodeUnitCount else { return false }
        let literal = keyword.utf8Start
        for (offset, byte) in token.enumerated() {
            let lowered = (0x41...0x5A).contains(byte) ? byte | 0x20 : byte
            if lowered != literal[offset] { return false }
        }
        return true
    }
}

extension FilamentError {
    /// Shared check for the `maxTextMeshBytes` load option.
    static func checkTextSize(_ byteCount: Int, limit: Int?) throws {
        if let limit, byteCount > limit {
            throw FilamentError.inputTooLarge(bytes: byteCount, limit: limit)
        }
    }
}
