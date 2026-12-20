import Foundation

/// Hostile ZIP shapes that `ZipWriter` cannot produce: ZIP64 fields near
/// `Int.max`, wrong CRC-32 values. Used to check that `ZipArchive` throws
/// instead of trapping or returning bad bytes.
extension FilamentFixtureFactory {
    public enum Zip64Field {
        case uncompressedSize
        case compressedSize
        case localHeaderOffset
    }

    public static let craftedEntryPath = "file.txt"
    public static let craftedEntryContent = Data("hello, crafted zip".utf8)

    /// A single entry whose central-directory record sets `field` to the
    /// 0xFFFFFFFF sentinel and puts `value` in its ZIP64 extra field. The
    /// entry claims DEFLATE for `.compressedSize` (only DEFLATE reads that
    /// size) and STORE otherwise.
    public static func zip64ExtraFieldEntry(_ field: Zip64Field, value: UInt64 = 0x7FFF_FFFF_FFFF_FFF0) -> Data {
        let content = craftedEntryContent
        var compressed32 = UInt32(content.count)
        var uncompressed32 = UInt32(content.count)
        var offset32: UInt32 = 0
        switch field {
        case .uncompressedSize: uncompressed32 = 0xFFFF_FFFF
        case .compressedSize: compressed32 = 0xFFFF_FFFF
        case .localHeaderOffset: offset32 = 0xFFFF_FFFF
        }
        var extra = Data()
        extra.appendLE16(0x0001)
        extra.appendLE16(8)
        extra.appendLE64(value)

        let local = localHeader(content: content)
        let central = centralRecord(
            content: content,
            method: field == .compressedSize ? 8 : 0,
            compressedSize: compressed32,
            uncompressedSize: uncompressed32,
            localHeaderOffset: offset32,
            extra: extra
        )
        return local + central + eocd(count: 1, size: UInt32(central.count), offset: UInt32(local.count))
    }

    /// A single STORE entry behind a real ZIP64 EOCD record and locator.
    /// Each non-nil argument replaces the matching 64-bit field with a
    /// hostile value; nil keeps the correct one.
    public static func zip64EOCDArchive(
        entryCount: UInt64? = nil,
        directorySize: UInt64? = nil,
        directoryOffset: UInt64? = nil,
        zip64RecordOffset: UInt64? = nil
    ) -> Data {
        let content = craftedEntryContent
        let local = localHeader(content: content)
        let central = centralRecord(
            content: content,
            method: 0,
            compressedSize: UInt32(content.count),
            uncompressedSize: UInt32(content.count),
            localHeaderOffset: 0,
            extra: Data()
        )

        var record = Data()
        record.appendLE32(0x0606_4b50)
        record.appendLE64(44)
        record.appendLE16(45)
        record.appendLE16(45)
        record.appendLE32(0)
        record.appendLE32(0)
        record.appendLE64(entryCount ?? 1)
        record.appendLE64(entryCount ?? 1)
        record.appendLE64(directorySize ?? UInt64(central.count))
        record.appendLE64(directoryOffset ?? UInt64(local.count))

        var locator = Data()
        locator.appendLE32(0x0706_4b50)
        locator.appendLE32(0)
        locator.appendLE64(zip64RecordOffset ?? UInt64(local.count + central.count))
        locator.appendLE32(1)

        return local + central + record + locator + eocd(count: 0xFFFF, size: 0xFFFF_FFFF, offset: 0xFFFF_FFFF)
    }

    /// `archive` with the CRC-32 of `path` in its central-directory record
    /// replaced by `crc`.
    public static func replacingCentralCRC(of path: String, in archive: Data, with crc: UInt32) -> Data {
        var data = Data(archive)
        let name = Data(path.utf8)
        var i = 0
        while i + 46 <= data.count {
            if data.readLE32(at: i) == 0x0201_4b50 {
                let nameLen = Int(data.readLE16(at: i + 28))
                if i + 46 + nameLen <= data.count, data[(i + 46)..<(i + 46 + nameLen)] == name {
                    data.replaceSubrange((i + 16)..<(i + 20), with: Data(le32: crc))
                    return data
                }
            }
            i += 1
        }
        preconditionFailure("no central-directory record for \(path)")
    }

    private static func localHeader(content: Data) -> Data {
        let name = Data(craftedEntryPath.utf8)
        var local = Data()
        local.appendLE32(0x0403_4b50)
        local.appendLE16(45)
        local.appendLE16(0)
        local.appendLE16(0)
        local.appendLE16(0)
        local.appendLE16(0)
        local.appendLE32(CRC32.checksum(content))
        local.appendLE32(UInt32(content.count))
        local.appendLE32(UInt32(content.count))
        local.appendLE16(UInt16(name.count))
        local.appendLE16(0)
        local.append(name)
        local.append(content)
        return local
    }

    private static func centralRecord(
        content: Data,
        method: UInt16,
        compressedSize: UInt32,
        uncompressedSize: UInt32,
        localHeaderOffset: UInt32,
        extra: Data
    ) -> Data {
        let name = Data(craftedEntryPath.utf8)
        var central = Data()
        central.appendLE32(0x0201_4b50)
        central.appendLE16(45)
        central.appendLE16(45)
        central.appendLE16(0)
        central.appendLE16(method)
        central.appendLE16(0)
        central.appendLE16(0)
        central.appendLE32(CRC32.checksum(content))
        central.appendLE32(compressedSize)
        central.appendLE32(uncompressedSize)
        central.appendLE16(UInt16(name.count))
        central.appendLE16(UInt16(extra.count))
        central.appendLE16(0)
        central.appendLE16(0)
        central.appendLE16(0)
        central.appendLE32(0)
        central.appendLE32(localHeaderOffset)
        central.append(name)
        central.append(extra)
        return central
    }

    private static func eocd(count: UInt16, size: UInt32, offset: UInt32) -> Data {
        var eocd = Data()
        eocd.appendLE32(0x0605_4b50)
        eocd.appendLE16(0)
        eocd.appendLE16(0)
        eocd.appendLE16(count)
        eocd.appendLE16(count)
        eocd.appendLE32(size)
        eocd.appendLE32(offset)
        eocd.appendLE16(0)
        return eocd
    }
}

private extension Data {
    init(le32 value: UInt32) {
        self.init()
        appendLE32(value)
    }

    mutating func appendLE16(_ value: UInt16) {
        append(UInt8(value & 0xFF))
        append(UInt8(value >> 8))
    }

    mutating func appendLE32(_ value: UInt32) {
        appendLE16(UInt16(value & 0xFFFF))
        appendLE16(UInt16(value >> 16))
    }

    mutating func appendLE64(_ value: UInt64) {
        appendLE32(UInt32(value & 0xFFFF_FFFF))
        appendLE32(UInt32(value >> 32))
    }

    func readLE16(at offset: Int) -> UInt16 {
        UInt16(self[startIndex + offset]) | (UInt16(self[startIndex + offset + 1]) << 8)
    }

    func readLE32(at offset: Int) -> UInt32 {
        UInt32(readLE16(at: offset)) | (UInt32(readLE16(at: offset + 2)) << 16)
    }
}
