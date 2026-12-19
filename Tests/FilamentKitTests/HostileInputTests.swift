import XCTest
@testable import FilamentKit
import FilamentTestSupport

final class HostileInputTests: XCTestCase {
    private func onlyPlate(_ data: Data) throws -> BuildPlate {
        let doc = try ThreeMFLoader().load(data: data)
        return try XCTUnwrap(doc.plates.first)
    }

    // MARK: - Extruder metadata

    func testOutOfRangeExtruderFallsBackToFirstFilament() throws {
        for value in ["-9223372036854775808", "9223372036854775807", "0", "256", "-1"] {
            let plate = try onlyPlate(HostileFixtures.objectWithExtruder(value))
            XCTAssertEqual(plate.mesh.triangleColorIndices, [0], "extruder \(value)")
        }
        XCTAssertEqual(MeshResolver.paletteIndex(forExtruder: .min), 0)
        XCTAssertEqual(MeshResolver.paletteIndex(forExtruder: .max), 0)
        XCTAssertEqual(MeshResolver.paletteIndex(forExtruder: 255), 254)
    }

    func testComponentObjectUsesRootObjectExtruder() throws {
        let plate = try onlyPlate(HostileFixtures.componentObjectWithExtruders(objectExtruder: 3, partExtruder: nil))
        XCTAssertEqual(plate.mesh.triangleColorIndices, [2])
    }

    func testPartExtruderOverridesObjectExtruder() throws {
        let plate = try onlyPlate(HostileFixtures.componentObjectWithExtruders(objectExtruder: 3, partExtruder: 2))
        XCTAssertEqual(plate.mesh.triangleColorIndices, [1])
    }

    func testPartMetadataDoesNotOverwriteObjectExtruder() throws {
        let plate = try onlyPlate(HostileFixtures.meshObjectWithPartMetadata())
        XCTAssertEqual(plate.mesh.triangleColorIndices, [2])
    }

    // MARK: - Plates

    func testDuplicatePlateIdsAreRenumbered() throws {
        let doc = try ThreeMFLoader().load(data: HostileFixtures.duplicatePlateIds())
        XCTAssertEqual(doc.plates.map(\.id), [1, 2, 3])
        XCTAssertEqual(doc.plates.map(\.name), ["Plate 1", "Plate 2", "Plate 3"])
    }

    // MARK: - Component graphs

    func testLongComponentChainResolvesOnSmallStack() async throws {
        let data = HostileFixtures.componentChain(length: 50_000)
        // Cooperative-pool threads have a 512 KB stack, where the old
        // recursive resolver crashed at ~1,300 levels.
        let triangles = try await Task.detached {
            try ThreeMFLoader().load(data: data).plates.first?.mesh.triangleCount
        }.value
        XCTAssertEqual(triangles, 1)
    }

    func testCyclicComponentsStillRejected() throws {
        let model = """
        <?xml version="1.0"?><model unit="millimeter" xmlns="http://schemas.microsoft.com/3dmanufacturing/core/2015/02"><resources>\
        <object id="1" type="model"><components><component objectid="2"/></components></object>\
        <object id="2" type="model"><components><component objectid="1"/></components></object>\
        </resources><build><item objectid="1"/></build></model>
        """
        XCTAssertThrowsError(try ThreeMFLoader().load(data: HostileFixtures.package(model: model))) { error in
            guard case FilamentError.malformedXML = error else { return XCTFail("\(error)") }
        }
    }

    // MARK: - Amplification

    func testRepeatedPlateInstancesAreCountedOnce() throws {
        let doc = try ThreeMFLoader().load(data: HostileFixtures.plateAmplification(triangles: 10, instances: 5_000))
        XCTAssertEqual(doc.plates.first?.mesh.triangleCount, 10)
    }

    func testPlateAssemblyIsChargedAgainstTriangleBudget() {
        // Each plate on its own is under budget; together they aren't.
        let data = HostileFixtures.plateAmplification(triangles: 100, instances: 1, plates: 20)
        let loader = ThreeMFLoader(options: ThreeMFLoader.Options(maxTriangles: 1_000))
        XCTAssertThrowsError(try loader.load(data: data)) { error in
            guard case FilamentError.meshTooLarge = error else { return XCTFail("\(error)") }
        }
    }

    func testPlateAssemblyPollsCancellation() {
        let data = HostileFixtures.plateAmplification(triangles: 1, instances: 1, plates: 1_500)
        var polls = 0
        let options = ThreeMFLoader.Options(shouldCancel: {
            polls += 1
            return polls > 2
        })
        XCTAssertThrowsError(try ThreeMFLoader(options: options).load(data: data)) { error in
            guard case FilamentError.cancelled = error else { return XCTFail("\(error)") }
        }
    }

    func testUnreferencedVerticesAreNotCopiedPerInstance() throws {
        let doc = try ThreeMFLoader().load(data: HostileFixtures.vertexAmplification(vertices: 20_000, instances: 2_000))
        let mesh = try XCTUnwrap(doc.plates.first?.mesh)
        XCTAssertEqual(mesh.triangleCount, 2_000)
        XCTAssertEqual(mesh.positions.count, 6_000)
    }

    func testCompactionKeepsGeometry() {
        let mesh = TriangleMesh(positions: [SIMD3(9, 9, 9), SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(0, 1, 0)], indices: [3, 1, 2])
        let compacted = ModelXMLParser.compacted(mesh)
        XCTAssertEqual(compacted.positions, [SIMD3(0, 1, 0), SIMD3(0, 0, 0), SIMD3(1, 0, 0)])
        XCTAssertEqual(compacted.indices, [0, 1, 2])
    }

    func testAppendPadsAndConcatenatesColors() throws {
        var mesh = TriangleMesh(positions: [.zero, .zero, .zero], indices: [0, 1, 2])
        try mesh.append(TriangleMesh(positions: [.zero, .zero, .zero], indices: [0, 1, 2], triangleColorIndices: [4]))
        XCTAssertEqual(mesh.triangleColorIndices, [0, 4])
        try mesh.append(TriangleMesh(positions: [.zero, .zero, .zero], indices: [0, 1, 2]))
        XCTAssertEqual(mesh.triangleColorIndices, [0, 4, 0])
        XCTAssertEqual(mesh.indices, [0, 1, 2, 3, 4, 5, 6, 7, 8])
    }


    func testMissingExternalPartIsLookedUpOnce() throws {
        let data = HostileFixtures.missingExternalPart(references: 100_000, paddingEntries: 2_000)
        let start = Date()
        let doc = try ThreeMFLoader().load(data: data)
        XCTAssertLessThan(Date().timeIntervalSince(start), 10)
        XCTAssertEqual(doc.plates.first?.mesh.triangleCount, 1)
        XCTAssertNotNil(doc.plates.first?.thumbnail)
    }

    private func assertFinite(_ mesh: TriangleMesh, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(mesh.positions.isEmpty, file: file, line: line)
        for p in mesh.positions {
            XCTAssertTrue(p.x.isFinite && p.y.isFinite && p.z.isFinite, "\(p)", file: file, line: line)
        }
    }

    func testNonFiniteTransformFallsBackToIdentity() throws {
        XCTAssertEqual(Matrix4.parse("1e39 0 0 0 1 0 0 0 1 0 0 0").apply(to: SIMD3(1, 2, 3)), SIMD3(1, 2, 3))
        XCTAssertEqual(Matrix4.parse("nan 0 0 0 1 0 0 0 1 0 0 0").apply(to: SIMD3(1, 2, 3)), SIMD3(1, 2, 3))
        XCTAssertEqual(Matrix4.parse("1 0 0 0 1 0 0 0 1 inf 0 0").apply(to: SIMD3(1, 2, 3)), SIMD3(1, 2, 3))
        let plate = try onlyPlate(HostileFixtures.itemWithTransform("1e39 0 0 0 1 0 0 0 1 0 0 0"))
        XCTAssertEqual(plate.mesh.boundingBox?.max, SIMD3(1, 1, 0))
    }

    func testOverflowingComposedTransformStaysFinite() throws {
        assertFinite(try onlyPlate(HostileFixtures.overflowingComposedTransform()).mesh)
    }

    func testNonFiniteMeshCoordinatesAreZeroed() throws {
        assertFinite(try STLParser.parse(data: HostileFixtures.nonFiniteASCIISTL))
        assertFinite(try STLParser.parse(data: HostileFixtures.nonFiniteBinarySTL))
        assertFinite(try OBJParser.parse(data: HostileFixtures.nonFiniteOBJ))
        assertFinite(try PLYParser.parse(data: HostileFixtures.nonFinitePLY))
    }

    func testPLYPropertylessElementsAreSkipped() throws {
        let start = Date()
        let mesh = try PLYParser.parse(data: HostileFixtures.plyEmptyElements)
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
        XCTAssertTrue(mesh.isEmpty)
    }

    func testPLYInstanceCountsMustFitTheBody() {
        XCTAssertThrowsError(try PLYParser.parse(data: HostileFixtures.plyCountsExceedBody)) { error in
            guard case FilamentError.malformedMesh = error else { return XCTFail("\(error)") }
        }
    }

    func testCRLFTextFormatsLoadByExtensionAndBySniffing() throws {
        let objWithoutComment = Data(String(decoding: FilamentFixtureFactory.objCube(), as: UTF8.self)
            .replacingOccurrences(of: "# cube\n", with: "").utf8)
        let cases: [(name: String, ext: String, data: Data)] = [
            ("obj", "obj", HostileFixtures.crlf(FilamentFixtureFactory.objCube())),
            ("obj-nocomment", "obj", HostileFixtures.crlf(objWithoutComment)),
            ("ply-ascii", "ply", HostileFixtures.crlf(FilamentFixtureFactory.plyASCIICube())),
            ("ply-binary", "ply", HostileFixtures.crlf(FilamentFixtureFactory.plyBinaryLECube(), headerOnly: true)),
            ("ply-binary-be", "ply", HostileFixtures.crlf(FilamentFixtureFactory.plyBinaryBECube(), headerOnly: true)),
            ("stl-ascii", "stl", HostileFixtures.crlf(FilamentFixtureFactory.stlASCIICube()))
        ]
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        for item in cases {
            for url in [dir.appendingPathComponent("\(item.name).\(item.ext)"), dir.appendingPathComponent(item.name)] {
                try item.data.write(to: url)
                let mesh = try XCTUnwrap(ModelLoader().load(url: url).plates.first?.mesh, url.lastPathComponent)
                XCTAssertEqual(mesh.triangleCount, 12, url.lastPathComponent)
                XCTAssertEqual(mesh.boundingBox?.max, SIMD3(20, 20, 20), url.lastPathComponent)
            }
        }
    }

    func testTextMeshSizeLimit() throws {
        let loader = ModelLoader(options: ThreeMFLoader.Options(maxTextMeshBytes: 100))
        let text: [(ModelFormat, Data)] = [
            (.obj, FilamentFixtureFactory.objCube()),
            (.stl, FilamentFixtureFactory.stlASCIICube()),
            (.ply, FilamentFixtureFactory.plyASCIICube())
        ]
        for (format, data) in text {
            XCTAssertThrowsError(try loader.load(data: data, format: format, name: "x")) { error in
                guard case FilamentError.inputTooLarge(let bytes, 100) = error, bytes == data.count else {
                    return XCTFail("\(format): \(error)")
                }
            }
        }
        let binary = try loader.load(data: FilamentFixtureFactory.stlBinaryCube(), format: .stl, name: "x")
        XCTAssertEqual(binary.plates.first?.mesh.triangleCount, 12)
    }

    func testLargeTextMeshesPollCancellation() {
        let vertexLines = String(repeating: "v 0 0 0\n", count: 70_000)
        let cases: [(String, () throws -> TriangleMesh)] = [
            ("obj", { try OBJParser.parse(data: Data(vertexLines.utf8), shouldCancel: { true }) }),
            ("stl", { try STLParser.parse(data: Data(("solid x\nfacet\n" + String(repeating: "endloop ", count: 70_000)).utf8), shouldCancel: { true }) }),
            ("ply", {
                let header = "ply\nformat ascii 1.0\nelement vertex 70000\nproperty float x\nproperty float y\nproperty float z\nend_header\n"
                return try PLYParser.parse(data: Data((header + String(repeating: "0 0 0\n", count: 70_000)).utf8), shouldCancel: { true })
            })
        ]
        for (name, parse) in cases {
            XCTAssertThrowsError(try parse()) { error in
                guard case FilamentError.cancelled = error else { return XCTFail("\(name): \(error)") }
            }
        }
    }

    func testTokenizerHandlesSlicedData() throws {
        var padded = Data("garbage".utf8)
        padded.append(FilamentFixtureFactory.plyASCIICube())
        let slice = padded.dropFirst(7)
        XCTAssertEqual(try PLYParser.parse(data: slice).triangleCount, 12)
        XCTAssertEqual(try OBJParser.parse(data: FilamentFixtureFactory.objCube().dropFirst(0)).triangleCount, 12)
    }
}
