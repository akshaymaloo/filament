import XCTest

final class ModelFileSizeLimitTests: XCTestCase {
    private let limit = ModelFileSizeLimit(maxTextBytes: 1_000, maxBinaryBytes: 10_000)
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func write(_ data: Data, name: String) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    private func asciiSTL(bytes: Int) -> Data {
        var text = "solid big\n"
        let facet = "facet normal 0 0 1\nouter loop\nvertex 0 0 0\nvertex 1 0 0\nvertex 0 1 0\nendloop\nendfacet\n"
        while text.utf8.count < bytes { text += facet }
        return Data(text.utf8)
    }

    private func binarySTL(triangles: Int, header: String = "") -> Data {
        var data = Data(header.utf8.prefix(80))
        data.append(Data(count: 80 - data.count))
        var count = UInt32(triangles).littleEndian
        data.append(Data(bytes: &count, count: 4))
        data.append(Data(count: triangles * 50))
        return data
    }

    func testRejectsTextMeshAboveTextLimit() throws {
        let url = try write(asciiSTL(bytes: 2_000), name: "big.stl")
        XCTAssertThrowsError(try limit.check(url: url)) { error in
            XCTAssertEqual((error as? ModelFileSizeLimit.TooLarge)?.limit, 1_000)
        }
    }

    func testRejectsOBJAboveTextLimitEvenIfBinaryLooking() throws {
        let url = try write(Data(count: 2_000), name: "zeros.obj")
        XCTAssertThrowsError(try limit.check(url: url))
    }

    func testUnknownExtensionGetsTextLimit() throws {
        let url = try write(Data(repeating: 0x41, count: 2_000), name: "model")
        XCTAssertThrowsError(try limit.check(url: url))
    }

    func testAcceptsBinarySTLBetweenLimits() throws {
        let url = try write(binarySTL(triangles: 100), name: "small.stl")
        XCTAssertNoThrow(try limit.check(url: url))
    }

    func testBinarySTLWithSolidHeaderIsBinaryWhenSizeMatches() throws {
        let url = try write(binarySTL(triangles: 100, header: "solid exported"), name: "solid.stl")
        XCTAssertNoThrow(try limit.check(url: url))
    }

    func testRejectsBinarySTLAboveBinaryLimit() throws {
        let url = try write(binarySTL(triangles: 300), name: "huge.stl")
        XCTAssertThrowsError(try limit.check(url: url)) { error in
            XCTAssertEqual((error as? ModelFileSizeLimit.TooLarge)?.limit, 10_000)
        }
    }

    func testPLYEncodingFollowsHeader() {
        let ascii = Data("ply\nformat ascii 1.0\nelement vertex 3\nend_header\n".utf8)
        let binary = Data("ply\nformat binary_little_endian 1.0\nelement vertex 3\nend_header\n".utf8)
        let noHeaderEnd = Data("ply\nformat binary_little_endian 1.0\n".utf8)
        XCTAssertEqual(ModelFileSizeLimit.encoding(ofExtension: "ply", prefix: ascii, fileBytes: 5_000), .text)
        XCTAssertEqual(ModelFileSizeLimit.encoding(ofExtension: "PLY", prefix: binary, fileBytes: 5_000), .binary)
        XCTAssertEqual(ModelFileSizeLimit.encoding(ofExtension: "ply", prefix: noHeaderEnd, fileBytes: 5_000), .text)
    }

    func testArchivesAreLeftToTheLoader() throws {
        let url = try write(Data([0x50, 0x4B, 0x03, 0x04]) + Data(count: 50_000), name: "big.3mf")
        XCTAssertNoThrow(try limit.check(url: url))
        XCTAssertEqual(ModelFileSizeLimit.encoding(ofExtension: "", prefix: Data([0x50, 0x4B, 0x03, 0x04]), fileBytes: 50_000), .archive)
    }

    func testGLTFJSONIsTextAndGLBIsBinary() {
        XCTAssertEqual(ModelFileSizeLimit.encoding(ofExtension: "gltf", prefix: Data("{".utf8), fileBytes: 5_000), .text)
        XCTAssertEqual(ModelFileSizeLimit.encoding(ofExtension: "GLB", prefix: Data("glTF".utf8), fileBytes: 5_000), .binary)
        XCTAssertEqual(ModelFileSizeLimit.encoding(ofExtension: "glb", prefix: Data("{".utf8), fileBytes: 5_000), .text)
        XCTAssertEqual(ModelFileSizeLimit.encoding(ofExtension: "", prefix: Data("glTF".utf8), fileBytes: 5_000), .binary)
    }

    func testGLBJSONChunkGetsTextLimit() throws {
        func glb(jsonBytes: Int, binBytes: Int) -> Data {
            var data = Data("glTF".utf8)
            func u32(_ v: Int) { withUnsafeBytes(of: UInt32(v).littleEndian) { data.append(contentsOf: $0) } }
            u32(2)
            u32(12 + 8 + jsonBytes + 8 + binBytes)
            u32(jsonBytes); u32(0x4E4F_534A); data.append(Data(repeating: 0x20, count: jsonBytes))
            u32(binBytes); u32(0x004E_4942); data.append(Data(count: binBytes))
            return data
        }
        XCTAssertNoThrow(try limit.check(url: try write(glb(jsonBytes: 800, binBytes: 4_000), name: "bin.glb")))
        let url = try write(glb(jsonBytes: 2_000, binBytes: 0), name: "json.glb")
        XCTAssertThrowsError(try limit.check(url: url)) { error in
            XCTAssertEqual((error as? ModelFileSizeLimit.TooLarge)?.limit, 1_000)
        }
    }

    func testThumbnailLimitsAreStricterThanPreview() {
        XCTAssertLessThan(ModelFileSizeLimit.thumbnail.maxTextBytes, ModelFileSizeLimit.preview.maxTextBytes)
        XCTAssertLessThan(ModelFileSizeLimit.thumbnail.maxBinaryBytes, ModelFileSizeLimit.preview.maxBinaryBytes)
    }
}
