import Foundation

/// PKZIP CRC-32 (reflected polynomial 0xEDB88320), slicing-by-8 so that
/// checking a several-hundred-megabyte model part stays cheap next to
/// inflating and parsing it.
enum ZipCRC32 {
    private static let tables: [[UInt32]] = {
        var tables = [[UInt32]](repeating: [UInt32](repeating: 0, count: 256), count: 8)
        for i in 0..<256 {
            var c = UInt32(i)
            for _ in 0..<8 {
                c = (c & 1 != 0) ? (0xEDB8_8320 ^ (c >> 1)) : (c >> 1)
            }
            tables[0][i] = c
        }
        for i in 0..<256 {
            for k in 1..<8 {
                let prev = tables[k - 1][i]
                tables[k][i] = tables[0][Int(prev & 0xFF)] ^ (prev >> 8)
            }
        }
        return tables
    }()

    static func checksum(_ data: Data) -> UInt32 {
        let t = tables
        var crc: UInt32 = 0xFFFF_FFFF
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            var i = 0
            let n = raw.count
            while i + 8 <= n {
                let lo = crc ^ (UInt32(raw[i]) | UInt32(raw[i + 1]) << 8 | UInt32(raw[i + 2]) << 16 | UInt32(raw[i + 3]) << 24)
                crc = t[7][Int(lo & 0xFF)] ^ t[6][Int((lo >> 8) & 0xFF)]
                    ^ t[5][Int((lo >> 16) & 0xFF)] ^ t[4][Int(lo >> 24)]
                    ^ t[3][Int(raw[i + 4])] ^ t[2][Int(raw[i + 5])]
                    ^ t[1][Int(raw[i + 6])] ^ t[0][Int(raw[i + 7])]
                i += 8
            }
            while i < n {
                crc = t[0][Int((crc ^ UInt32(raw[i])) & 0xFF)] ^ (crc >> 8)
                i += 1
            }
        }
        return crc ^ 0xFFFF_FFFF
    }
}
