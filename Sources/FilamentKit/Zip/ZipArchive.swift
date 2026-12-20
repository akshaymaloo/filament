import Foundation
import Compression

/// Tracks the cumulative uncompressed bytes extracted from one archive load,
/// across every `data(for:)`/`dataCaseInsensitive(for:)` call, so a package
/// with many individually-small-but-numerous entries (or one entry whose
/// declared size is a lie) can't inflate far past a caller's total budget.
/// A reference type so it can be shared across a `ZipArchive` value and its
/// lazily-parsed external model parts without threading a return value
/// through every call site.
final class ExtractionBudget {
    private var extracted = 0
    let limit: Int

    init(limit: Int = .max) {
        self.limit = limit
    }

    /// Charges `bytes` against the budget *before* the caller allocates them,
    /// throwing if the running total would exceed `limit`.
    func charge(_ bytes: Int, path: String) throws {
        let (total, overflow) = extracted.addingReportingOverflow(bytes)
        guard !overflow, total <= limit else {
            throw FilamentError.archiveTooLarge(limit: limit)
        }
        extracted = total
    }
}

/// A read-only, dependency-free ZIP archive reader tailored to OPC/3MF packages.
public struct ZipArchive {
    private struct CentralEntry {
        let path: String
        let compressionMethod: UInt16
        let crc32: UInt32
        let compressedSize: Int
        let uncompressedSize: Int
        let localHeaderOffset: Int
    }

    private static let eocdSignature: UInt32 = 0x0605_4b50
    private static let zip64LocatorSignature: UInt32 = 0x0706_4b50
    private static let zip64EocdSignature: UInt32 = 0x0606_4b50
    private static let centralHeaderSignature: UInt32 = 0x0201_4b50
    private static let localHeaderSignature: UInt32 = 0x0403_4b50
    /// Zip64 extended information extra field (APPNOTE.TXT 4.5.3).
    private static let zip64ExtraFieldID: UInt16 = 0x0001
    private static let zip64FieldSentinel32: UInt32 = 0xFFFF_FFFF
    private static let zip64FieldSentinel16: UInt16 = 0xFFFF
    /// DEFLATE's theoretical maximum compression ratio is ~1032:1 (a stream
    /// of empty blocks). A declared ratio well beyond that is either a lying
    /// header or a zip-bomb; reject it before ever attempting to inflate.
    private static let maxPlausibleDeflateRatio = 1100
    /// Only apply the ratio check once the declared uncompressed size is
    /// large enough that a legitimate tiny/incompressible file's overhead
    /// (a few bytes) can't trip it.
    private static let ratioCheckThreshold = 1024 * 1024

    private let data: Data
    private let entriesByPath: [String: CentralEntry]
    private let orderedPaths: [String]
    private let budget: ExtractionBudget

    /// All entry paths, in central-directory (archive) order.
    var entryPaths: [String] { orderedPaths }

    /// Public entry point used by `FilamentTestSupport`'s internal self-tests
    /// to round-trip `ZipWriter` output without exposing `ExtractionBudget`.
    public init(data: Data) throws {
        try self.init(data: data, budget: ExtractionBudget())
    }

    init(data: Data, budget: ExtractionBudget = ExtractionBudget()) throws {
        self.data = data
        self.budget = budget
        guard data.count >= 22 else { throw FilamentError.notAZipArchive }

        let eocd = try Self.locateEOCD(in: data)

        let eocdReader = ByteReader(data, offset: eocd)
        var centralDirCount = Int(try eocdReader.u16(10))
        var centralDirSize = Int(try eocdReader.u32(12))
        var centralDirOffset = Int(try eocdReader.u32(16))

        // Check for ZIP64: locator sits 20 bytes before the EOCD.
        let looksZip64 = centralDirCount == 0xFFFF || centralDirOffset == 0xFFFF_FFFF || centralDirSize == 0xFFFF_FFFF
        if looksZip64, eocd >= 20 {
            let locatorOffset = eocd - 20
            let locatorReader = ByteReader(data, offset: locatorOffset)
            if let sig = try? locatorReader.u32(0), sig == Self.zip64LocatorSignature {
                guard let zip64EocdOffset = Int(exactly: try locatorReader.u64(8)), zip64EocdOffset < data.count else {
                    throw FilamentError.corruptArchive("invalid zip64 EOCD offset")
                }
                let zip64Reader = ByteReader(data, offset: zip64EocdOffset)
                let zip64Sig = try zip64Reader.u32(0)
                guard zip64Sig == Self.zip64EocdSignature else {
                    throw FilamentError.corruptArchive("expected zip64 EOCD signature")
                }
                guard let count = Int(exactly: try zip64Reader.u64(32)),
                      let size = Int(exactly: try zip64Reader.u64(40)),
                      let offset = Int(exactly: try zip64Reader.u64(48)) else {
                    throw FilamentError.corruptArchive("zip64 EOCD field exceeds addressable size")
                }
                centralDirCount = count
                centralDirSize = size
                centralDirOffset = offset
            }
        }

        guard centralDirOffset >= 0, centralDirOffset <= data.count else {
            throw FilamentError.corruptArchive("central directory offset out of range")
        }

        var byPath: [String: CentralEntry] = [:]
        var order: [String] = []
        let availableDirBytes = data.count - centralDirOffset
        order.reserveCapacity(min(centralDirCount, availableDirBytes / 46))

        var cursor = centralDirOffset
        var remaining = centralDirCount
        // Defensively bound iteration by the declared central directory size too,
        // in case the entry count is corrupt.
        let cdEnd = centralDirOffset + min(max(centralDirSize, 0), availableDirBytes)
        while remaining > 0 {
            guard cursor + 46 <= data.count else {
                throw FilamentError.corruptArchive("truncated central directory record")
            }
            let reader = ByteReader(data, offset: cursor)
            let sig = try reader.u32(0)
            guard sig == Self.centralHeaderSignature else {
                throw FilamentError.corruptArchive("bad central directory signature")
            }
            let method = try reader.u16(10)
            let crc32 = try reader.u32(16)
            let compressedSize32 = try reader.u32(20)
            let uncompressedSize32 = try reader.u32(24)
            let nameLen = Int(try reader.u16(28))
            let extraLen = Int(try reader.u16(30))
            let commentLen = Int(try reader.u16(32))
            let diskStart = try reader.u16(34)
            let localOffset32 = try reader.u32(42)

            let nameData = try reader.slice(46, length: nameLen)
            guard let name = String(data: nameData, encoding: .utf8) else {
                throw FilamentError.corruptArchive("non-UTF8 entry name")
            }

            let extraData = extraLen > 0
                ? try reader.slice(46 + nameLen, length: extraLen)
                : Data()
            let sizes = try Self.resolveZip64Sizes(
                extra: extraData,
                compressedSize: compressedSize32,
                uncompressedSize: uncompressedSize32,
                localHeaderOffset: localOffset32,
                diskStart: diskStart
            )

            let entry = CentralEntry(
                path: name,
                compressionMethod: method,
                crc32: crc32,
                compressedSize: sizes.compressedSize,
                uncompressedSize: sizes.uncompressedSize,
                localHeaderOffset: sizes.localHeaderOffset
            )
            byPath[name] = entry
            order.append(name)

            cursor += 46 + nameLen + extraLen + commentLen
            remaining -= 1
            if centralDirSize > 0, cursor > cdEnd { break }
        }

        self.entriesByPath = byPath
        self.orderedPaths = order
    }

    func entries(matching predicate: (String) -> Bool) -> [String] {
        orderedPaths.filter(predicate)
    }

    public func data(for path: String, sizeLimit: Int = .max) throws -> Data? {
        guard let entry = entriesByPath[path] else { return nil }
        return try extract(entry, sizeLimit: sizeLimit)
    }

    func dataCaseInsensitive(for path: String, sizeLimit: Int = .max) throws -> Data? {
        if let d = try data(for: path, sizeLimit: sizeLimit) { return d }
        let lower = path.lowercased()
        guard let match = orderedPaths.first(where: { $0.lowercased() == lower }) else { return nil }
        return try data(for: match, sizeLimit: sizeLimit)
    }

    /// Scans backward through the last up-to-65557 bytes (22-byte record +
    /// max 65535-byte comment) for the EOCD signature, without copying any
    /// bytes. Some archives are followed by a comment that itself happens to
    /// contain the 4-byte EOCD signature (or is crafted to); disambiguate by
    /// preferring the candidate whose declared comment length reaches
    /// exactly the end of the data (i.e. it owns the trailing bytes as its
    /// own comment). If no candidate is internally consistent, fall back to
    /// the last (rightmost) signature match, matching prior behavior.
    private static func locateEOCD(in data: Data) throws -> Int {
        let searchWindow = min(data.count, 65557)
        let searchStart = data.count - searchWindow
        var candidates: [Int] = []
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress, raw.count >= 4 else { return }
            let bytes = base.assumingMemoryBound(to: UInt8.self)
            var i = data.count - 22
            while i >= searchStart {
                if bytes[i] == 0x50, bytes[i + 1] == 0x4B, bytes[i + 2] == 0x05, bytes[i + 3] == 0x06 {
                    candidates.append(i)
                }
                i -= 1
            }
        }
        guard !candidates.isEmpty else { throw FilamentError.notAZipArchive }

        for candidate in candidates {
            let reader = ByteReader(data, offset: candidate)
            if let commentLen = try? reader.u16(20), candidate + 22 + Int(commentLen) == data.count {
                return candidate
            }
        }
        // `candidates` was built scanning from the highest offset downward,
        // so the first entry is the rightmost (last) match in the file.
        return candidates[0]
    }

    /// Resolves compressed size / uncompressed size / local-header offset from
    /// the Zip64 extended information extra field (header id 0x0001) when the
    /// corresponding 32-bit central-directory field is the 0xFFFFFFFF sentinel.
    ///
    /// Per APPNOTE.TXT 4.5.3 the extra-field payload lists those 64-bit values
    /// in a fixed order, but *only* for fields that were overflowed:
    /// uncompressed size, compressed size, local header offset, disk start.
    /// Some writers (notably OnShape) emit the sentinel even when the real
    /// value fits in 32 bits, so this path is required for small archives too.
    private static func resolveZip64Sizes(
        extra: Data,
        compressedSize: UInt32,
        uncompressedSize: UInt32,
        localHeaderOffset: UInt32,
        diskStart: UInt16
    ) throws -> (compressedSize: Int, uncompressedSize: Int, localHeaderOffset: Int) {
        let needsUncompressed = uncompressedSize == zip64FieldSentinel32
        let needsCompressed = compressedSize == zip64FieldSentinel32
        let needsOffset = localHeaderOffset == zip64FieldSentinel32

        if !needsUncompressed && !needsCompressed && !needsOffset {
            return (Int(compressedSize), Int(uncompressedSize), Int(localHeaderOffset))
        }

        var cursor = 0
        let reader = ByteReader(extra)
        while cursor + 4 <= extra.count {
            let headerID = try reader.u16(cursor)
            let dataSize = Int(try reader.u16(cursor + 2))
            let payloadOffset = cursor + 4
            guard dataSize >= 0, payloadOffset + dataSize <= extra.count else {
                throw FilamentError.corruptArchive("truncated extra field")
            }
            if headerID == zip64ExtraFieldID {
                var pos = 0
                func take64(_ field: String) throws -> Int {
                    guard pos + 8 <= dataSize else {
                        throw FilamentError.corruptArchive("truncated zip64 extra field (\(field))")
                    }
                    let value = try reader.u64(payloadOffset + pos)
                    pos += 8
                    guard value <= UInt64(Int.max) else {
                        throw FilamentError.corruptArchive("zip64 \(field) exceeds addressable size")
                    }
                    return Int(value)
                }

                let uncompressed = needsUncompressed ? try take64("uncompressed size") : Int(uncompressedSize)
                let compressed = needsCompressed ? try take64("compressed size") : Int(compressedSize)
                let offset = needsOffset ? try take64("local header offset") : Int(localHeaderOffset)
                // Disk start number is unused by this reader but may be present.
                if diskStart == zip64FieldSentinel16, pos + 4 <= dataSize {
                    pos += 4
                }
                return (compressed, uncompressed, offset)
            }
            cursor = payloadOffset + dataSize
        }

        throw FilamentError.corruptArchive("missing zip64 extra field for 0xFFFFFFFF central-directory sentinel")
    }

    private func extract(_ entry: CentralEntry, sizeLimit: Int) throws -> Data {
        if entry.uncompressedSize > sizeLimit {
            throw FilamentError.entryTooLarge(path: entry.path, size: entry.uncompressedSize, limit: sizeLimit)
        }
        // DEFLATE's theoretical max ratio is ~1032:1; a declared ratio well
        // beyond that on a non-trivial entry is a lying header (or a bomb)
        // and must be rejected before `inflate` allocates the declared size.
        if entry.compressionMethod == 8, entry.uncompressedSize > Self.ratioCheckThreshold {
            let ratio = entry.compressedSize > 0 ? entry.uncompressedSize / entry.compressedSize : Int.max
            guard ratio <= Self.maxPlausibleDeflateRatio else {
                throw FilamentError.corruptArchive("implausible compression ratio for \(entry.path) (\(entry.uncompressedSize):\(entry.compressedSize))")
            }
        }
        // Charge the *declared* uncompressed size against the aggregate
        // budget before allocating any output buffer for it.
        try budget.charge(entry.uncompressedSize, path: entry.path)

        guard entry.localHeaderOffset >= 0, entry.localHeaderOffset <= data.count - 30 else {
            throw FilamentError.corruptArchive("local header offset out of range for \(entry.path)")
        }
        let localReader = ByteReader(data, offset: entry.localHeaderOffset)
        let sig = try localReader.u32(0)
        guard sig == Self.localHeaderSignature else {
            throw FilamentError.corruptArchive("bad local file header signature for \(entry.path)")
        }
        let nameLen = Int(try localReader.u16(26))
        let extraLen = Int(try localReader.u16(28))
        let dataStart = entry.localHeaderOffset + 30 + nameLen + extraLen
        guard dataStart >= 0, dataStart <= data.count else {
            throw FilamentError.corruptArchive("local file data offset out of range for \(entry.path)")
        }

        if entry.uncompressedSize == 0 {
            return Data()
        }

        let bytesReader = ByteReader(data, offset: dataStart)
        let output: Data
        switch entry.compressionMethod {
        case 0: // STORE
            output = try bytesReader.slice(0, length: entry.uncompressedSize)
        case 8: // DEFLATE (raw)
            let compressed = try bytesReader.slice(0, length: entry.compressedSize)
            output = try Self.inflate(compressed, expectedSize: entry.uncompressedSize, path: entry.path)
        default:
            throw FilamentError.unsupportedCompression(method: entry.compressionMethod)
        }
        guard ZipCRC32.checksum(output) == entry.crc32 else {
            throw FilamentError.corruptArchive("CRC-32 mismatch for \(entry.path)")
        }
        return output
    }

    /// Inflates `compressed` and requires the DEFLATE stream to end exactly
    /// at `expectedSize` bytes: a stream that would produce more is rejected
    /// instead of being cut to the declared size.
    private static func inflate(_ compressed: Data, expectedSize: Int, path: String) throws -> Data {
        var output = Data(count: expectedSize)
        let result = output.withUnsafeMutableBytes { dst in
            compressed.withUnsafeBytes { src in
                inflateExactly(src, into: dst)
            }
        }
        switch result {
        case .complete:
            return output
        case .ended(let produced):
            throw FilamentError.corruptArchive("DEFLATE decode size mismatch for \(path): expected \(expectedSize), got \(produced)")
        case .overflowed:
            throw FilamentError.corruptArchive("DEFLATE decode size mismatch for \(path): expected \(expectedSize), got more")
        case .failed:
            throw FilamentError.corruptArchive("invalid or truncated DEFLATE stream for \(path)")
        }
    }

    private enum InflateResult {
        case complete
        case ended(produced: Int)
        case overflowed
        case failed
    }

    private static func inflateExactly(_ src: UnsafeRawBufferPointer, into dst: UnsafeMutableRawBufferPointer) -> InflateResult {
        guard let srcBase = src.baseAddress, let dstBase = dst.baseAddress else { return .failed }
        let stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { stream.deallocate() }
        guard compression_stream_init(stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            return .failed
        }
        defer { compression_stream_destroy(stream) }
        // Once `dst` is full, one spare byte tells "stream ends here" apart
        // from "stream has more output than declared".
        let spare = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
        defer { spare.deallocate() }
        var usingSpare = false

        stream.pointee.src_ptr = srcBase.assumingMemoryBound(to: UInt8.self)
        stream.pointee.src_size = src.count
        stream.pointee.dst_ptr = dstBase.assumingMemoryBound(to: UInt8.self)
        stream.pointee.dst_size = dst.count

        while true {
            let srcBefore = stream.pointee.src_size
            let dstBefore = stream.pointee.dst_size
            let status = compression_stream_process(stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
            switch status {
            case COMPRESSION_STATUS_END:
                if usingSpare {
                    return stream.pointee.dst_size == 0 ? .overflowed : .complete
                }
                let produced = dst.count - stream.pointee.dst_size
                return produced == dst.count ? .complete : .ended(produced: produced)
            case COMPRESSION_STATUS_OK:
                if stream.pointee.dst_size == 0 {
                    if usingSpare { return .overflowed }
                    usingSpare = true
                    stream.pointee.dst_ptr = spare
                    stream.pointee.dst_size = 1
                } else if stream.pointee.src_size == srcBefore, stream.pointee.dst_size == dstBefore {
                    return .failed
                }
            default:
                return .failed
            }
        }
    }
}
