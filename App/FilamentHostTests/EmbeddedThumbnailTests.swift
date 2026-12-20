import XCTest
import ImageIO
import UniformTypeIdentifiers
import zlib

final class EmbeddedThumbnailTests: XCTestCase {
    /// An all-transparent RGBA PNG: compresses to a tiny file however large
    /// the canvas, the shape of a decompression-bomb thumbnail.
    private func blankPNG(width: UInt32, height: UInt32) throws -> Data {
        func chunk(_ type: String, _ body: Data) -> Data {
            var out = Data()
            var length = UInt32(body.count).bigEndian
            out.append(Data(bytes: &length, count: 4))
            let typed = Data(type.utf8) + body
            out.append(typed)
            var crc = UInt32(typed.withUnsafeBytes { crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, uInt(typed.count)) }).bigEndian
            out.append(Data(bytes: &crc, count: 4))
            return out
        }
        var ihdr = Data()
        var w = width.bigEndian, h = height.bigEndian
        ihdr.append(Data(bytes: &w, count: 4))
        ihdr.append(Data(bytes: &h, count: 4))
        ihdr.append(contentsOf: [8, 6, 0, 0, 0])
        let raw = Data(count: Int(height) * (1 + Int(width) * 4))
        var compressedLength = compressBound(uLong(raw.count))
        var idat = Data(count: Int(compressedLength))
        let status = idat.withUnsafeMutableBytes { out in
            raw.withUnsafeBytes { input in
                compress2(
                    out.bindMemory(to: Bytef.self).baseAddress, &compressedLength,
                    input.bindMemory(to: Bytef.self).baseAddress, uLong(raw.count), 9
                )
            }
        }
        XCTAssertEqual(status, Z_OK)
        idat.count = Int(compressedLength)
        return Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
            + chunk("IHDR", ihdr) + chunk("IDAT", idat) + chunk("IEND", Data())
    }

    private func realPNG(width: Int, height: Int) throws -> Data {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try XCTUnwrap(context.makeImage())
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    func testRejectsImageDeclaringHugeCanvas() throws {
        let bomb = try blankPNG(width: 4_100, height: 4_100)
        XCTAssertLessThan(bomb.count, 200_000)
        let source = CGImageSourceCreateWithData(bomb as CFData, nil)
        let properties = source.flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) } as? [CFString: Any]
        XCTAssertEqual((properties?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue, 4_100)
        XCTAssertNil(EmbeddedThumbnail.decode(bomb, maxPixelSize: 256))
    }

    func testDownsamplesToRequestedSize() throws {
        let image = try XCTUnwrap(EmbeddedThumbnail.decode(try realPNG(width: 600, height: 300), maxPixelSize: 120))
        XCTAssertEqual(image.width, 120)
        XCTAssertEqual(image.height, 60)
    }

    func testAcceptsImageAtPixelBudget() throws {
        let image = EmbeddedThumbnail.decode(try blankPNG(width: 4_096, height: 4_096), maxPixelSize: 64)
        XCTAssertEqual(image?.width, 64)
    }

    func testRejectsNonImageData() {
        XCTAssertNil(EmbeddedThumbnail.decode(Data("not an image".utf8), maxPixelSize: 64))
        XCTAssertNil(EmbeddedThumbnail.decode(Data(), maxPixelSize: 64))
    }
}
