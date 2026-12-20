import Foundation

/// Rejects mesh files too large for a Quick Look host before any parsing.
/// Text formats (ASCII STL/PLY, OBJ, glTF JSON) spend far more bytes per
/// triangle than binary ones and cost more memory to parse, so they get a
/// stricter limit; binary meshes are bounded by the triangle cap and only
/// need a looser one. The JSON chunk of a GLB file is text and gets the text
/// limit. 3MF packages are left to the loader's archive limits.
struct ModelFileSizeLimit {
    var maxTextBytes: Int
    var maxBinaryBytes: Int

    struct TooLarge: Error {
        let fileBytes: Int
        let limit: Int
    }

    static let thumbnail = ModelFileSizeLimit(maxTextBytes: 16 * 1024 * 1024, maxBinaryBytes: 160 * 1024 * 1024)
    static let preview = ModelFileSizeLimit(maxTextBytes: 128 * 1024 * 1024, maxBinaryBytes: 512 * 1024 * 1024)

    /// Leading bytes inspected to classify a file; a binary PLY header must
    /// end within this window to count as binary.
    private static let sniffLength = 64 * 1024

    func check(url: URL) throws {
        let fileBytes = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard fileBytes > min(maxTextBytes, maxBinaryBytes) else { return }

        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let prefix = try handle.read(upToCount: Self.sniffLength) ?? Data()

        let limit: Int
        switch Self.encoding(ofExtension: url.pathExtension, prefix: prefix, fileBytes: fileBytes) {
        case .archive: return
        case .binary: limit = maxBinaryBytes
        case .text: limit = maxTextBytes
        }
        if fileBytes > limit {
            throw TooLarge(fileBytes: fileBytes, limit: limit)
        }
        if let jsonBytes = Self.glbJSONChunkLength(prefix: prefix), jsonBytes > maxTextBytes {
            throw TooLarge(fileBytes: fileBytes, limit: maxTextBytes)
        }
    }

    /// Length of a GLB file's first chunk, which the format requires to be
    /// its JSON.
    static func glbJSONChunkLength(prefix: Data) -> Int? {
        guard prefix.count >= 20, prefix.starts(with: Array("glTF".utf8)) else { return nil }
        return prefix[prefix.startIndex + 12 ..< prefix.startIndex + 16]
            .reversed()
            .reduce(0) { $0 << 8 | Int($1) }
    }

    enum Encoding: Equatable {
        case archive
        case binary
        case text
    }

    /// Mirrors how FilamentKit's parsers pick a variant, erring towards
    /// `.text` so an ambiguous file gets the stricter limit.
    static func encoding(ofExtension ext: String, prefix: Data, fileBytes: Int) -> Encoding {
        let isZip = prefix.starts(with: [0x50, 0x4B, 0x03, 0x04])
        switch ext.lowercased() {
        case "3mf":
            return .archive
        case "stl":
            return isTextSTL(prefix: prefix, fileBytes: fileBytes) ? .text : .binary
        case "ply":
            return isBinaryPLY(prefix: prefix) ? .binary : .text
        case "obj", "gltf":
            return .text
        default:
            if isZip { return .archive }
            // The loader reads any file with the GLB magic as GLB, and any
            // other content (a .glb holding JSON included) as text.
            return prefix.starts(with: Array("glTF".utf8)) ? .binary : .text
        }
    }

    private static func isTextSTL(prefix: Data, fileBytes: Int) -> Bool {
        if prefix.count >= 84 {
            let count = prefix[prefix.startIndex + 80 ..< prefix.startIndex + 84]
                .reversed()
                .reduce(0) { $0 << 8 | Int($1) }
            if 84 + count * 50 == fileBytes { return false }
        }
        let head = String(decoding: prefix.prefix(512), as: UTF8.self)
        return head.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("solid")
    }

    private static func isBinaryPLY(prefix: Data) -> Bool {
        guard let end = prefix.range(of: Data("end_header".utf8)) else { return false }
        let header = String(decoding: prefix[prefix.startIndex ..< end.lowerBound], as: UTF8.self)
        return header.contains("format binary_")
    }
}
