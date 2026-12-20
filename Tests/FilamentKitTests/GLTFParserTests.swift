import XCTest
import simd
@testable import FilamentKit
#if canImport(SceneKit)
import SceneKit
#endif

/// Builds small glTF assets: binary data goes into one buffer, and each
/// `add…` call returns the accessor index for the JSON.
private struct GLTFAsset {
    var bin = Data()
    var bufferViews: [[String: Any]] = []
    var accessors: [[String: Any]] = []
    var json: [String: Any] = ["asset": ["version": "2.0"]]

    private mutating func view(_ bytes: Data) -> Int {
        while bin.count % 4 != 0 { bin.append(0) }
        bufferViews.append(["buffer": 0, "byteOffset": bin.count, "byteLength": bytes.count])
        bin.append(bytes)
        return bufferViews.count - 1
    }

    /// Also records min/max, which the spec requires for POSITION.
    mutating func addVec3(_ values: [SIMD3<Float>]) -> Int {
        var bytes = Data()
        for v in values { for c in [v.x, v.y, v.z] { withUnsafeBytes(of: c.bitPattern.littleEndian) { bytes.append(contentsOf: $0) } } }
        var accessor: [String: Any] = ["bufferView": view(bytes), "componentType": 5126, "count": values.count, "type": "VEC3"]
        if let first = values.first {
            let lo = values.reduce(first) { simd_min($0, $1) }, hi = values.reduce(first) { simd_max($0, $1) }
            accessor["min"] = [lo.x, lo.y, lo.z]
            accessor["max"] = [hi.x, hi.y, hi.z]
        }
        accessors.append(accessor)
        return accessors.count - 1
    }

    mutating func addFloats(_ values: [Float], type: String) -> Int {
        var bytes = Data()
        for c in values { withUnsafeBytes(of: c.bitPattern.littleEndian) { bytes.append(contentsOf: $0) } }
        let components = ["SCALAR": 1, "VEC4": 4, "MAT4": 16][type]!
        accessors.append(["bufferView": view(bytes), "componentType": 5126, "count": values.count / components, "type": type])
        return accessors.count - 1
    }

    mutating func addUByteVec4(_ values: [UInt8]) -> Int {
        accessors.append(["bufferView": view(Data(values)), "componentType": 5121, "count": values.count / 4, "type": "VEC4"])
        return accessors.count - 1
    }

    /// An accessor with no buffer view: all zeros.
    mutating func addUnbacked(count: Int, type: String, componentType: Int = 5126) -> Int {
        accessors.append(["componentType": componentType, "count": count, "type": type])
        return accessors.count - 1
    }

    mutating func addShortVec3(_ values: [SIMD3<Int16>], normalized: Bool) -> Int {
        var bytes = Data()
        for v in values {
            for c in [v.x, v.y, v.z] { withUnsafeBytes(of: c.littleEndian) { bytes.append(contentsOf: $0) } }
            bytes.append(contentsOf: [0, 0])
        }
        let viewIndex = view(bytes)
        bufferViews[viewIndex]["byteStride"] = 8
        accessors.append(["bufferView": viewIndex, "componentType": 5122, "normalized": normalized, "count": values.count, "type": "VEC3"])
        return accessors.count - 1
    }

    mutating func addIndices16(_ values: [UInt16]) -> Int {
        var bytes = Data()
        for v in values { withUnsafeBytes(of: v.littleEndian) { bytes.append(contentsOf: $0) } }
        accessors.append(["bufferView": view(bytes), "componentType": 5123, "count": values.count, "type": "SCALAR"])
        return accessors.count - 1
    }

    mutating func addIndices8(_ values: [UInt8]) -> Int {
        accessors.append(["bufferView": view(Data(values)), "componentType": 5121, "count": values.count, "type": "SCALAR"])
        return accessors.count - 1
    }

    func document(bufferURI: String? = nil) -> [String: Any] {
        var doc = json
        var buffer: [String: Any] = ["byteLength": bin.count]
        if let bufferURI { buffer["uri"] = bufferURI }
        doc["buffers"] = [buffer]
        doc["bufferViews"] = bufferViews
        doc["accessors"] = accessors
        return doc
    }

    func glb() throws -> Data {
        var jsonData = try JSONSerialization.data(withJSONObject: document())
        while jsonData.count % 4 != 0 { jsonData.append(0x20) }
        var binData = bin
        while binData.count % 4 != 0 { binData.append(0) }
        var out = Data("glTF".utf8)
        func u32(_ v: Int) { withUnsafeBytes(of: UInt32(v).littleEndian) { out.append(contentsOf: $0) } }
        u32(2)
        u32(12 + 8 + jsonData.count + 8 + binData.count)
        u32(jsonData.count); u32(0x4E4F_534A); out.append(jsonData)
        u32(binData.count); u32(0x004E_4942); out.append(binData)
        return out
    }

    func embeddedGLTF() throws -> Data {
        try JSONSerialization.data(withJSONObject: document(bufferURI: "data:application/octet-stream;base64," + bin.base64EncodedString()))
    }
}

final class GLTFParserTests: XCTestCase {
    /// One triangle in the glTF XY plane (facing +Z, toward the viewer).
    private func triangleAsset(material: [String: Any]? = nil, withNormals: Bool = true, node: [String: Any] = [:]) -> GLTFAsset {
        var asset = GLTFAsset()
        let position = asset.addVec3([[0, 0, 0], [1, 0, 0], [0, 1, 0]])
        var attributes: [String: Any] = ["POSITION": position]
        if withNormals { attributes["NORMAL"] = asset.addVec3([[0, 0, 1], [0, 0, 1], [0, 0, 1]]) }
        var primitive: [String: Any] = ["attributes": attributes]
        if material != nil {
            primitive["material"] = 0
            asset.json["materials"] = [material!]
        }
        asset.json["meshes"] = [["primitives": [primitive]]]
        var rootNode = node
        rootNode["mesh"] = 0
        asset.json["nodes"] = [rootNode]
        asset.json["scenes"] = [["nodes": [0]]]
        asset.json["scene"] = 0
        return asset
    }

    private func faceNormal(_ mesh: TriangleMesh, _ t: Int) -> SIMD3<Float> {
        let a = mesh.positions[Int(mesh.indices[t * 3])]
        let b = mesh.positions[Int(mesh.indices[t * 3 + 1])]
        let c = mesh.positions[Int(mesh.indices[t * 3 + 2])]
        return simd_normalize(simd_cross(b - a, c - a))
    }

    private func assertClose(_ a: SIMD3<Float>, _ b: SIMD3<Float>, accuracy: Float = 1e-4, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertLessThan(simd_length(a - b), accuracy, "\(a) != \(b)", file: file, line: line)
    }

    func testGLBConvertsToZUpMillimetersWithMaterialColor() throws {
        let asset = triangleAsset(material: ["pbrMetallicRoughness": ["baseColorFactor": [0.21586, 0.21586, 0.21586, 1]]])
        let result = try GLTFParser.parse(data: try asset.glb())

        XCTAssertEqual(result.mesh.positions, [[0, 0, 0], [1000, 0, 0], [0, 0, 1000]])
        XCTAssertEqual(result.mesh.normals?.count, 3)
        assertClose(result.mesh.normals![0], [0, -1, 0])
        assertClose(faceNormal(result.mesh, 0), [0, -1, 0])
        XCTAssertEqual(result.palette, ["#808080"])
        XCTAssertEqual(result.mesh.triangleColorIndices, [0])
    }

    func testBlendMaterialKeepsAlpha() throws {
        let asset = triangleAsset(material: ["alphaMode": "BLEND", "pbrMetallicRoughness": ["baseColorFactor": [1, 0, 0, 0.5]]])
        XCTAssertEqual(try GLTFParser.parse(data: try asset.glb()).palette, ["#FF000080"])
    }

    func testNoMaterialsMeansNoPalette() throws {
        let result = try GLTFParser.parse(data: try triangleAsset().glb())
        XCTAssertEqual(result.palette, [])
        XCTAssertNil(result.mesh.triangleColorIndices)
    }

    func testMissingMaterialIsTheDefaultAndUnknownColorsAreNeutral() throws {
        var asset = triangleAsset(material: ["pbrMetallicRoughness": ["baseColorFactor": [0, 0, 1, 1]]])
        var meshes = asset.json["meshes"] as! [[String: Any]]
        var primitives = meshes[0]["primitives"] as! [[String: Any]]
        var plain = primitives[0]
        plain.removeValue(forKey: "material")
        primitives.append(plain)
        meshes[0]["primitives"] = primitives
        asset.json["meshes"] = meshes

        var result = try GLTFParser.parse(data: try asset.glb())
        XCTAssertEqual(result.palette, ["#0000FF", "#FFFFFF"])
        XCTAssertEqual(result.mesh.triangleColorIndices, [0, 1])

        var empty = asset
        var materials = empty.json["materials"] as! [[String: Any]]
        materials.append([:])
        empty.json["materials"] = materials
        var emptyMeshes = empty.json["meshes"] as! [[String: Any]]
        var emptyPrimitives = emptyMeshes[0]["primitives"] as! [[String: Any]]
        emptyPrimitives[1]["material"] = 1
        emptyMeshes[0]["primitives"] = emptyPrimitives
        empty.json["meshes"] = emptyMeshes
        XCTAssertEqual(try GLTFParser.parse(data: try empty.glb()).palette, result.palette)

        var mixed = asset
        var mixedMeshes = mixed.json["meshes"] as! [[String: Any]]
        var mixedPrimitives = mixedMeshes[0]["primitives"] as! [[String: Any]]
        mixedPrimitives[1]["material"] = 1
        mixedMeshes[0]["primitives"] = mixedPrimitives
        mixed.json["meshes"] = mixedMeshes
        mixed.json["materials"] = (mixed.json["materials"] as! [[String: Any]]) + [["pbrMetallicRoughness": ["baseColorTexture": ["index": 0]]]]
        result = try GLTFParser.parse(data: try mixed.glb())
        XCTAssertEqual(result.palette, ["#0000FF"])
        XCTAssertEqual(result.mesh.triangleColorIndices, [0, GLTFParser.neutralPaletteIndex])
        let plate = BuildPlate(id: 1, name: "t", thumbnail: nil, mesh: result.mesh, stats: nil, palette: result.palette)
        XCTAssertTrue(plate.hasColorData)

        let textured = triangleAsset(material: ["pbrMetallicRoughness": ["baseColorTexture": ["index": 0]]])
        result = try GLTFParser.parse(data: try textured.glb())
        XCTAssertEqual(result.palette, [])
        XCTAssertNil(result.mesh.triangleColorIndices)

        var vertexColored = triangleAsset(material: ["pbrMetallicRoughness": ["baseColorFactor": [1, 0, 0, 1]]])
        meshes = vertexColored.json["meshes"] as! [[String: Any]]
        primitives = meshes[0]["primitives"] as! [[String: Any]]
        var attributes = primitives[0]["attributes"] as! [String: Any]
        attributes["COLOR_0"] = vertexColored.addFloats(Array(repeating: 1, count: 12), type: "VEC4")
        primitives[0]["attributes"] = attributes
        meshes[0]["primitives"] = primitives
        vertexColored.json["meshes"] = meshes
        XCTAssertEqual(try GLTFParser.parse(data: try vertexColored.glb()).palette, [])
    }

    func testMissingNormalsGiveFlatNormals() throws {
        // The two triangles meet at 10°, which derived normals would smooth.
        var asset = GLTFAsset()
        let position = asset.addVec3([[0, 0, 0], [1, 0, 0], [0, 1, 0], [0, -0.985, 0.174]])
        let indices = asset.addIndices16([0, 1, 2, 0, 3, 1])
        asset.json["meshes"] = [["primitives": [["attributes": ["POSITION": position], "indices": indices]]]]
        asset.json["nodes"] = [["mesh": 0]]
        let mesh = try GLTFParser.parse(data: try asset.glb()).mesh
        XCTAssertEqual(mesh.positions.count, 6)
        for t in 0..<2 {
            for k in 0..<3 { assertClose(mesh.normals![Int(mesh.indices[t * 3 + k])], faceNormal(mesh, t)) }
        }
        XCTAssertGreaterThan(simd_length(mesh.normals![Int(mesh.indices[0])] - mesh.normals![Int(mesh.indices[3])]), 0.15)
    }

    func testNodeHierarchyAppliesTransforms() throws {
        var asset = triangleAsset()
        asset.json["nodes"] = [
            ["translation": [0, 0, 2], "children": [1]],
            ["mesh": 0, "scale": [2, 2, 2]],
        ]
        let result = try GLTFParser.parse(data: try asset.glb())
        // glTF (x, y, z) m -> Filament (x, -z, y) mm.
        XCTAssertEqual(result.mesh.positions, [[0, -2000, 0], [2000, -2000, 0], [0, -2000, 2000]])
    }

    func testMatrixAndRotation() throws {
        var asset = triangleAsset(node: ["matrix": [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 5, 0, 0, 1]])
        XCTAssertEqual(try GLTFParser.parse(data: try asset.glb()).mesh.positions[0], [5000, 0, 0])

        let half = Double(0.5).squareRoot()
        asset = triangleAsset(node: ["rotation": [0, 0, half, half]])
        let rotated = try GLTFParser.parse(data: try asset.glb()).mesh
        // 90° about glTF Z maps glTF +X onto +Y, which is Filament +Z.
        assertClose(rotated.positions[1], [0, 0, 1000], accuracy: 1e-2)
    }

    func testNegativeScaleKeepsTrianglesFacingTheirNormals() throws {
        let asset = triangleAsset(node: ["scale": [-1, 1, 1]])
        let mesh = try GLTFParser.parse(data: try asset.glb()).mesh
        assertClose(faceNormal(mesh, 0), mesh.normals![0])
        assertClose(mesh.normals![0], [0, -1, 0])
    }

    func testStripAndFanFollowSpecOrder() throws {
        var asset = GLTFAsset()
        let strip = asset.addVec3([[0, 0, 0], [1, 0, 0], [0, 1, 0], [1, 1, 0]])
        let fan = asset.addVec3([[0, 0, 0], [1, 0, 0], [1, 1, 0], [0, 1, 0]])
        asset.json["meshes"] = [["primitives": [
            ["attributes": ["POSITION": strip], "mode": 5],
            ["attributes": ["POSITION": fan], "mode": 6],
        ]]]
        asset.json["nodes"] = [["mesh": 0]]
        let mesh = try GLTFParser.parse(data: try asset.glb()).mesh
        XCTAssertEqual(mesh.triangleCount, 4)
        for t in 0..<4 { assertClose(faceNormal(mesh, t), [0, -1, 0]) }
    }

    func testIndexTypesAndPointsAreSkipped() throws {
        var asset = GLTFAsset()
        let position = asset.addVec3([[0, 0, 0], [1, 0, 0], [0, 1, 0]])
        let i8 = asset.addIndices8([0, 1, 2])
        let i16 = asset.addIndices16([0, 1, 2])
        asset.json["meshes"] = [["primitives": [
            ["attributes": ["POSITION": position], "indices": i8],
            ["attributes": ["POSITION": position], "indices": i16],
            ["attributes": ["POSITION": position], "mode": 0],
        ]]]
        asset.json["nodes"] = [["mesh": 0]]
        XCTAssertEqual(try GLTFParser.parse(data: try asset.glb()).mesh.triangleCount, 2)
    }

    func testNormalizedShortPositions() throws {
        var asset = GLTFAsset()
        let position = asset.addShortVec3([[0, 0, 0], [32767, 0, 0], [0, -32767, 0]], normalized: true)
        asset.json["meshes"] = [["primitives": [["attributes": ["POSITION": position]]]]]
        asset.json["nodes"] = [["mesh": 0]]
        let mesh = try GLTFParser.parse(data: try asset.glb()).mesh
        XCTAssertEqual(mesh.positions[1], [1000, 0, 0])
        XCTAssertEqual(mesh.positions[2], [0, 0, -1000])
    }

    func testSparseAccessorReplacesElements() throws {
        var asset = triangleAsset()
        let replacement = asset.addVec3([[0, 3, 0]])
        let replacementView = asset.accessors[replacement]["bufferView"] as! Int
        let indexAccessor = asset.addIndices16([2])
        let indexView = asset.accessors[indexAccessor]["bufferView"] as! Int
        asset.accessors[0]["sparse"] = [
            "count": 1,
            "indices": ["bufferView": indexView, "componentType": 5123],
            "values": ["bufferView": replacementView],
        ]
        XCTAssertEqual(try GLTFParser.parse(data: try asset.glb()).mesh.positions[2], [0, 0, 3000])
    }

    func testEmbeddedAndExternalGLTFBuffers() throws {
        let asset = triangleAsset()
        XCTAssertEqual(try GLTFParser.parse(data: try asset.embeddedGLTF()).mesh.triangleCount, 1)

        let external = try JSONSerialization.data(withJSONObject: asset.document(bufferURI: "parts%20a.bin"))
        var requested: String?
        let mesh = try GLTFParser.parse(data: external) { path in
            requested = path
            return asset.bin
        }.mesh
        XCTAssertEqual(requested, "parts a.bin")
        XCTAssertEqual(mesh.triangleCount, 1)

        XCTAssertThrowsError(try GLTFParser.parse(data: external))
        let absolute = try JSONSerialization.data(withJSONObject: asset.document(bufferURI: "/etc/hosts"))
        XCTAssertThrowsError(try GLTFParser.parse(data: absolute) { _ in asset.bin })
    }

    func testModelLoaderReadsGLTFNextToItsBuffer() throws {
        let asset = triangleAsset(material: ["pbrMetallicRoughness": ["baseColorFactor": [1, 1, 0, 1]]])
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try asset.bin.write(to: directory.appendingPathComponent("scene.bin"))
        let gltfURL = directory.appendingPathComponent("scene.gltf")
        try JSONSerialization.data(withJSONObject: asset.document(bufferURI: "scene.bin")).write(to: gltfURL)
        let glbURL = directory.appendingPathComponent("noext")
        try asset.glb().write(to: glbURL)

        let doc = try ModelLoader().load(url: gltfURL)
        XCTAssertEqual(doc.plates.first?.mesh.triangleCount, 1)
        XCTAssertEqual(doc.plates.first?.palette, ["#FFFF00"])
        XCTAssertEqual(doc.unit, .millimeter)
        XCTAssertEqual(try ModelLoader().load(url: glbURL).plates.first?.mesh.triangleCount, 1)
        XCTAssertNil(try ModelLoader().extractPrimaryThumbnail(url: glbURL))
        XCTAssertEqual(ModelFormat(fileExtension: "GLB"), .glb)
        XCTAssertEqual(ModelFormat(fileExtension: "gltf"), .gltf)
    }

    func testInstancingCountsAgainstTriangleLimit() throws {
        var asset = triangleAsset()
        asset.json["nodes"] = [["mesh": 0], ["mesh": 0], ["mesh": 0]]
        asset.json["scenes"] = [["nodes": [0, 1, 2]]]
        XCTAssertEqual(try GLTFParser.parse(data: try asset.glb(), maxTriangles: 3).mesh.triangleCount, 3)
        XCTAssertThrowsError(try GLTFParser.parse(data: try asset.glb(), maxTriangles: 2)) { error in
            guard case FilamentError.meshTooLarge(let triangles, let limit)? = error as? FilamentError else {
                return XCTFail("\(error)")
            }
            XCTAssertEqual(triangles, 3)
            XCTAssertEqual(limit, 2)
        }
    }

    func testCancellation() {
        XCTAssertThrowsError(try GLTFParser.parse(data: try triangleAsset().glb(), shouldCancel: { true })) { error in
            XCTAssertTrue(LoadFailureMessage.isCancellation(error))
        }
    }

    func testTextSizeLimitAppliesToTheJSONOfBothForms() throws {
        let asset = triangleAsset()
        XCTAssertThrowsError(try GLTFParser.parse(data: try asset.embeddedGLTF(), maxTextBytes: 10))
        XCTAssertThrowsError(try GLTFParser.parse(data: try asset.glb(), maxTextBytes: 10))
        let glb = try asset.glb()
        XCTAssertNoThrow(try GLTFParser.parse(data: glb, maxTextBytes: glb.count - asset.bin.count))
    }

    func testMalformedAssetsThrow() throws {
        func assertThrows(_ mutate: (inout GLTFAsset) -> Void, file: StaticString = #filePath, line: UInt = #line) {
            var asset = triangleAsset()
            mutate(&asset)
            XCTAssertThrowsError(try GLTFParser.parse(data: try asset.glb()), file: file, line: line)
        }
        assertThrows { $0.json["asset"] = ["version": "1.0"] }
        assertThrows { $0.json["extensionsRequired"] = ["KHR_draco_mesh_compression"] }
        assertThrows { $0.accessors[0]["count"] = 1_000 }
        assertThrows { $0.accessors[0]["byteOffset"] = Int.max - 4 }
        assertThrows { $0.accessors[0]["componentType"] = 9999 }
        assertThrows { $0.bufferViews[0]["byteLength"] = 1 << 40 }
        assertThrows { $0.bufferViews[0]["byteStride"] = 4 }
        assertThrows { $0.json["nodes"] = [["mesh": 0, "children": [0]]] }
        assertThrows { $0.json["nodes"] = [["mesh": 0, "children": [1]], ["children": [0]]] }
        assertThrows { $0.json["nodes"] = [["mesh": 7]] }
        assertThrows { $0.json["scene"] = 4 }
        assertThrows { $0.json["nodes"] = [["mesh": 0, "matrix": [1, 0, 0]]] }
        assertThrows { asset in
            asset.accessors.append(["componentType": 5126, "count": 1 << 30, "type": "VEC3"])
            asset.json["meshes"] = [["primitives": [["attributes": ["POSITION": asset.accessors.count - 1]]]]]
        }
        assertThrows { asset in
            let bad = asset.addIndices16([0, 1, 9])
            asset.json["meshes"] = [["primitives": [["attributes": ["POSITION": 0], "indices": bad]]]]
        }
        assertThrows { asset in
            asset.json["meshes"] = [["primitives": [["attributes": ["POSITION": 0, "NORMAL": 0]], ["attributes": ["POSITION": 0, "NORMAL": asset.addVec3([[0, 0, 1]])]]]]]
        }

        XCTAssertThrowsError(try GLTFParser.parse(data: Data("glTF".utf8) + Data([1, 0, 0, 0, 12, 0, 0, 0])))
        var truncated = try triangleAsset().glb()
        truncated.removeLast(8)
        XCTAssertThrowsError(try GLTFParser.parse(data: truncated))
        XCTAssertThrowsError(try GLTFParser.parse(data: Data("{\"asset\": 1}".utf8)))
    }

    func testRequiredQuantizationExtensionIsAccepted() throws {
        var asset = triangleAsset()
        asset.json["extensionsRequired"] = ["KHR_mesh_quantization"]
        XCTAssertEqual(try GLTFParser.parse(data: try asset.glb()).mesh.triangleCount, 1)
    }

    func testFileWithoutScenesShowsRootNodesOrMeshes() throws {
        var asset = triangleAsset()
        asset.json.removeValue(forKey: "scenes")
        asset.json.removeValue(forKey: "scene")
        XCTAssertEqual(try GLTFParser.parse(data: try asset.glb()).mesh.triangleCount, 1)
        asset.json.removeValue(forKey: "nodes")
        XCTAssertEqual(try GLTFParser.parse(data: try asset.glb()).mesh.triangleCount, 1)
    }

    func testFileNormalsReachSceneKitUnchanged() throws {
        #if canImport(SceneKit)
        // Normals that differ from the face normal and from each other, so
        // derived normals could not match them.
        var asset = GLTFAsset()
        let position = asset.addVec3([[0, 0, 0], [1, 0, 0], [0, 1, 0]])
        let fileNormals: [SIMD3<Float>] = [simd_normalize([1, 0, 1]), simd_normalize([0, 1, 1]), simd_normalize([-1, -1, 1])]
        let normal = asset.addVec3(fileNormals)
        asset.json["meshes"] = [["primitives": [["attributes": ["POSITION": position, "NORMAL": normal]]]]]
        asset.json["nodes"] = [["mesh": 0]]
        let mesh = try GLTFParser.parse(data: try asset.glb()).mesh
        let source = try XCTUnwrap(mesh.makeGeometry()?.sources(for: .normal).first)
        XCTAssertEqual(source.vectorCount, 3)
        XCTAssertEqual(source.bytesPerComponent, 4)
        let rendered: [SIMD3<Float>] = source.data.withUnsafeBytes { raw in
            (0..<3).map { i in
                SIMD3((0..<3).map { raw.loadUnaligned(fromByteOffset: source.dataOffset + i * source.dataStride + $0 * 4, as: Float.self) })
            }
        }
        for (got, n) in zip(rendered, fileNormals) {
            assertClose(got, SIMD3(n.x, -n.z, n.y))
        }
        #endif
    }

    private func setPrimitive(_ asset: inout GLTFAsset, _ primitive: [String: Any]) {
        asset.json["meshes"] = [["primitives": [primitive]]]
    }

    func testHugeOrNegativeCountsThrowInsteadOfTrapping() throws {
        for count in [Int.min, -1, Int.max] {
            for mode in [4, 5, 6] {
                var asset = triangleAsset()
                let indices = asset.addUnbacked(count: count, type: "SCALAR", componentType: 5125)
                setPrimitive(&asset, ["attributes": ["POSITION": 0], "indices": indices, "mode": mode])
                XCTAssertThrowsError(try GLTFParser.parse(data: try asset.glb()), "count \(count) mode \(mode)")

                asset = triangleAsset()
                asset.accessors[0]["count"] = count
                setPrimitive(&asset, ["attributes": ["POSITION": 0], "mode": mode])
                XCTAssertThrowsError(try GLTFParser.parse(data: try asset.glb()), "count \(count) mode \(mode)")
            }
        }
    }

    func testDefaultTriangleCeilingAppliesWithoutALimit() throws {
        var asset = triangleAsset()
        let indices = asset.addUnbacked(count: (MeshResolver.absoluteTriangleCeiling + 1) * 3, type: "SCALAR", componentType: 5125)
        setPrimitive(&asset, ["attributes": ["POSITION": 0], "indices": indices])
        XCTAssertThrowsError(try GLTFParser.parse(data: try asset.glb())) { error in
            guard case FilamentError.meshTooLarge(_, let limit)? = error as? FilamentError else { return XCTFail("\(error)") }
            XCTAssertEqual(limit, MeshResolver.absoluteTriangleCeiling)
        }
    }

    func testOnlyReferencedVerticesAreKept() throws {
        // A large shared vertex array with normals, used by one small
        // triangle in many nodes, must not be copied per instance, and its
        // unused far vertex must not count towards the model's size.
        var asset = GLTFAsset()
        var points = [SIMD3<Float>](repeating: [0, 0, 0], count: 10_000)
        points[1] = [1, 0, 0]
        points[2] = [0, 1, 0]
        points[9_999] = [100, 0, 0]
        let position = asset.addVec3(points)
        let normal = asset.addVec3(Array(repeating: [0, 0, 1], count: points.count))
        let indices = asset.addIndices16([0, 1, 2])
        setPrimitive(&asset, ["attributes": ["POSITION": position, "NORMAL": normal], "indices": indices])
        asset.json["nodes"] = (0..<100).map { _ in ["mesh": 0] as [String: Any] }
        let mesh = try GLTFParser.parse(data: try asset.glb()).mesh
        XCTAssertEqual(mesh.triangleCount, 100)
        XCTAssertEqual(mesh.positions.count, 300)
        XCTAssertEqual(mesh.boundingBox?.max.x, 1000)
    }

    func testRepeatedNodesAreRejectedBeforeTheyAreExpanded() throws {
        // Node 0's child has a bad matrix, which only expanding node 0 would
        // reach, so the error tells which check ran first.
        var asset = triangleAsset()
        asset.json["nodes"] = [["children": [1]], ["mesh": 0, "matrix": [1]]]
        asset.json["scenes"] = [["nodes": [0, 0]]]
        XCTAssertThrowsError(try GLTFParser.parse(data: try asset.glb())) { error in
            XCTAssertTrue("\(error)".contains("more than once"), "\(error)")
        }
        asset = triangleAsset()
        asset.json["nodes"] = [["children": [1, 1]], ["mesh": 0]]
        asset.json["scenes"] = [["nodes": [0]]]
        XCTAssertThrowsError(try GLTFParser.parse(data: try asset.glb()))
    }

    func testBufferURIs() throws {
        let asset = triangleAsset()
        func requested(_ uri: String) throws -> String? {
            var path: String?
            let json = try JSONSerialization.data(withJSONObject: asset.document(bufferURI: uri))
            _ = try GLTFParser.parse(data: json) { requested in
                path = requested
                return asset.bin
            }
            return path
        }
        XCTAssertEqual(try requested("part%3A1.bin"), "part:1.bin")
        XCTAssertEqual(try requested("dir/a.bin?v=2"), "dir/a.bin")
        for bad in ["../a.bin", "dir/../../a.bin", "%2E%2E/a.bin", "/etc/hosts", "file:///etc/hosts", "%2Fetc/hosts"] {
            XCTAssertThrowsError(try requested(bad), bad)
        }

        let base64 = asset.bin.base64EncodedString().replacingOccurrences(of: "=", with: "%3D")
        let padded = try JSONSerialization.data(withJSONObject: asset.document(bufferURI: "data:application/octet-stream;base64," + base64))
        XCTAssertEqual(try GLTFParser.parse(data: padded).mesh.triangleCount, 1)
        let plain = asset.bin.map { String(format: "%%%02X", $0) }.joined()
        let percent = try JSONSerialization.data(withJSONObject: asset.document(bufferURI: "data:application/octet-stream," + plain))
        XCTAssertEqual(try GLTFParser.parse(data: percent).mesh.triangleCount, 1)
    }

    func testSparseIndexAccessor() throws {
        var asset = triangleAsset(withNormals: false)
        let indices = asset.addIndices16([0, 1, 1])
        let replacement = asset.addIndices16([2])
        let target = asset.addIndices16([2])
        asset.accessors[indices]["sparse"] = [
            "count": 1,
            "indices": ["bufferView": asset.accessors[target]["bufferView"]!, "componentType": 5123],
            "values": ["bufferView": asset.accessors[replacement]["bufferView"]!],
        ]
        setPrimitive(&asset, ["attributes": ["POSITION": 0], "indices": indices])
        let mesh = try GLTFParser.parse(data: try asset.glb()).mesh
        XCTAssertEqual(mesh.positions, [[0, 0, 0], [1000, 0, 0], [0, 0, 1000]])
    }

    func testAlphaMaskHidesSurfacesBelowTheCutoff() throws {
        let hidden = triangleAsset(material: ["alphaMode": "MASK", "pbrMetallicRoughness": ["baseColorFactor": [1, 0, 0, 0.1]]])
        XCTAssertEqual(try GLTFParser.parse(data: try hidden.glb()).mesh.triangleCount, 0)
        let shown = triangleAsset(material: ["alphaMode": "MASK", "alphaCutoff": 0.05, "pbrMetallicRoughness": ["baseColorFactor": [1, 0, 0, 0.1]]])
        XCTAssertEqual(try GLTFParser.parse(data: try shown.glb()).palette, ["#FF0000"])
    }

    func testDoubleSidedMaterials() throws {
        let result = try GLTFParser.parse(data: try triangleAsset(material: ["doubleSided": true]).glb())
        XCTAssertEqual(result.palette, ["#FFFFFF"])
        XCTAssertEqual(result.doubleSidedPaletteIndices, [0])

        let textured = try GLTFParser.parse(data: try triangleAsset(material: [
            "doubleSided": true, "pbrMetallicRoughness": ["baseColorTexture": ["index": 0]],
        ]).glb())
        XCTAssertEqual(textured.mesh.triangleColorIndices, [GLTFParser.neutralDoubleSidedPaletteIndex])

        #if canImport(SceneKit)
        for result in [result, textured] {
            let plate = BuildPlate(
                id: 1, name: "t", thumbnail: nil, mesh: result.mesh, stats: nil,
                palette: result.palette, doubleSidedPaletteIndices: result.doubleSidedPaletteIndices
            )
            var sides: [Bool] = []
            func visit(_ node: SCNNode) {
                if let geometry = node.geometry, !(geometry is SCNPlane) { sides += geometry.materials.map(\.isDoubleSided) }
                node.childNodes.forEach(visit)
            }
            visit(plate.makeScene().rootNode)
            XCTAssertEqual(sides, [true])
        }
        #endif
    }

    func testZeroScaleKeepsNormalsOfUnflattenedFaces() throws {
        let mesh = try GLTFParser.parse(data: try triangleAsset(node: ["scale": [1, 1, 0]]).glb()).mesh
        for n in mesh.normals! { assertClose(n, [0, -1, 0]) }
    }

    func testMinVersion() throws {
        var asset = triangleAsset()
        asset.json["asset"] = ["version": "2.0", "minVersion": "2.0"]
        XCTAssertNoThrow(try GLTFParser.parse(data: try asset.glb()))
        asset.json["asset"] = ["version": "2.1", "minVersion": "2.1"]
        XCTAssertThrowsError(try GLTFParser.parse(data: try asset.glb()))
        asset.json["asset"] = ["version": "2.5"]
        XCTAssertNoThrow(try GLTFParser.parse(data: try asset.glb()))
    }

    func testSniffsGLTFWhoseAssetKeyComesLate() throws {
        var asset = triangleAsset()
        asset.json["extras"] = ["padding": String(repeating: "x", count: 8_000)]
        // JSONSerialization puts keys in any order; move "asset" to the end.
        var object = try JSONSerialization.jsonObject(with: try asset.embeddedGLTF()) as! [String: Any]
        object.removeValue(forKey: "asset")
        var body = String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        body.removeLast()
        body += ",\"asset\":{\"version\":\"2.0\"}}"
        XCTAssertGreaterThan(body.range(of: "\"asset\"")!.lowerBound.utf16Offset(in: body), 4096)

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("noext")
        try Data(body.utf8).write(to: url)
        XCTAssertEqual(try ModelLoader().load(url: url).plates.first?.mesh.triangleCount, 1)
    }

    func testFileWithoutScenesFallsBackToMeshesWhenNodesPlaceNone() throws {
        var asset = triangleAsset()
        asset.json.removeValue(forKey: "scenes")
        asset.json.removeValue(forKey: "scene")
        asset.json["nodes"] = [["camera": 0]]
        XCTAssertEqual(try GLTFParser.parse(data: try asset.glb()).mesh.triangleCount, 1)
    }

    func testSkinnedMeshFollowsItsJointsNotItsNode() throws {
        var asset = triangleAsset(withNormals: false, node: ["scale": [2, 2, 2], "skin": 0])
        let joints = asset.addUByteVec4(Array(repeating: 0, count: 12))
        let weights = asset.addFloats([1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0], type: "VEC4")
        setPrimitive(&asset, ["attributes": ["POSITION": 0, "JOINTS_0": joints, "WEIGHTS_0": weights]])
        let identity: [Float] = [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1]
        let ibm = asset.addFloats(identity, type: "MAT4")
        asset.json["skins"] = [["joints": [1], "inverseBindMatrices": ibm]]
        var nodes = asset.json["nodes"] as! [[String: Any]]
        nodes.append(["translation": [1, 0, 0]])
        asset.json["nodes"] = nodes
        asset.json["scenes"] = [["nodes": [0, 1]]]
        let mesh = try GLTFParser.parse(data: try asset.glb()).mesh
        XCTAssertEqual(mesh.positions, [[1000, 0, 0], [2000, 0, 0], [1000, 0, 1000]])
    }

    func testMorphTargetsUseDefaultWeights() throws {
        var asset = triangleAsset(withNormals: false)
        let offsets = asset.addVec3(Array(repeating: [0, 0, 1], count: 3))
        asset.json["meshes"] = [["primitives": [["attributes": ["POSITION": 0], "targets": [["POSITION": offsets]]]], "weights": [0.5]]]
        let mesh = try GLTFParser.parse(data: try asset.glb()).mesh
        XCTAssertEqual(mesh.positions[0], [0, -500, 0])
    }

    func testSpecularGlossinessDiffuseColor() throws {
        var asset = triangleAsset(material: ["extensions": ["KHR_materials_pbrSpecularGlossiness": ["diffuseFactor": [0, 1, 0, 1]]]])
        asset.json["extensionsRequired"] = ["KHR_materials_pbrSpecularGlossiness"]
        asset.json["extensionsUsed"] = ["KHR_materials_pbrSpecularGlossiness"]
        XCTAssertEqual(try GLTFParser.parse(data: try asset.glb()).palette, ["#00FF00"])
    }

    private func linearFromSRGB(_ byte: Int) -> Double {
        let c = Double(byte) / 255
        return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
    }

    func testPaletteOverflowMapsToNearestColor() throws {
        // Reds #000000...#FD0000 fill the palette; then #FF0000 and #00FF00.
        var asset = triangleAsset(withNormals: false)
        let full = GLTFParser.maxPaletteCount
        var factors = (0..<full).map { [linearFromSRGB($0), 0, 0, 1] }
        factors += [[1, 0, 0, 1], [0, 1, 0, 1]]
        asset.json["materials"] = factors.map { ["pbrMetallicRoughness": ["baseColorFactor": $0]] }
        asset.json["meshes"] = [["primitives": factors.indices.map { ["attributes": ["POSITION": 0], "material": $0] as [String: Any] }]]
        let result = try GLTFParser.parse(data: try asset.glb())
        XCTAssertEqual(result.palette.count, full)
        XCTAssertEqual(result.palette.last, String(format: "#%02X0000", full - 1))
        let colors = try XCTUnwrap(result.mesh.triangleColorIndices)
        XCTAssertEqual(colors[full], UInt8(full - 1))
        XCTAssertEqual(colors[full + 1], 0)
    }

    func testSparseCountsCannotOverflowTheBudget() throws {
        var asset = triangleAsset()
        let index = asset.addIndices16([0])
        let value = asset.addVec3([[0, 0, 0]])
        let sparse: (Int) -> [String: Any] = { count in [
            "count": count,
            "indices": ["bufferView": asset.accessors[index]["bufferView"]!, "componentType": 5123],
            "values": ["bufferView": asset.accessors[value]["bufferView"]!],
        ] }
        asset.accessors[0]["sparse"] = sparse(1)
        asset.accessors.append(["componentType": 5126, "count": Int.max, "type": "VEC3", "sparse": sparse(Int.max)])
        asset.json["meshes"] = [["primitives": [["attributes": ["POSITION": 0]], ["attributes": ["POSITION": asset.accessors.count - 1]]]]]
        XCTAssertThrowsError(try GLTFParser.parse(data: try asset.glb()))
    }

    func testMaskBelowCutoffHidesTexturedSurfaces() throws {
        let textured = triangleAsset(material: ["alphaMode": "MASK", "pbrMetallicRoughness": ["baseColorFactor": [1, 1, 1, 0.2], "baseColorTexture": ["index": 0]]])
        XCTAssertEqual(try GLTFParser.parse(data: try textured.glb()).mesh.triangleCount, 0)
        let impossible = triangleAsset(material: ["alphaMode": "MASK", "alphaCutoff": 1.1])
        XCTAssertEqual(try GLTFParser.parse(data: try impossible.glb()).mesh.triangleCount, 0)
    }

    func testPaletteOverflowKeepsSidedness() throws {
        var asset = triangleAsset(withNormals: false)
        var materials: [[String: Any]] = (0..<GLTFParser.maxPaletteCount).map { i in
            ["pbrMetallicRoughness": ["baseColorFactor": [linearFromSRGB(i), 0, 0, 1]]]
        }
        materials.append(["doubleSided": true, "alphaMode": "BLEND", "pbrMetallicRoughness": ["baseColorFactor": [0, 1, 0, 0.5]]])
        asset.json["materials"] = materials
        asset.json["meshes"] = [["primitives": materials.indices.map { ["attributes": ["POSITION": 0], "material": $0] as [String: Any] }]]
        let result = try GLTFParser.parse(data: try asset.glb())
        let last = try XCTUnwrap(result.mesh.triangleColorIndices?.last)
        XCTAssertEqual(last, GLTFParser.neutralDoubleSidedPaletteIndex)
        XCTAssertTrue(result.doubleSidedPaletteIndices.contains(last))
    }

    func testSpecularGlossinessDefaultsToWhite() throws {
        let asset = triangleAsset(material: [
            "pbrMetallicRoughness": ["baseColorFactor": [1, 0, 0, 1]],
            "extensions": ["KHR_materials_pbrSpecularGlossiness": ["glossinessFactor": 0.5]],
        ])
        XCTAssertEqual(try GLTFParser.parse(data: try asset.glb()).palette, [])
    }

    func testDeepHierarchyIsAccepted() throws {
        var asset = triangleAsset()
        let depth = 1_000
        asset.json["nodes"] = (0..<depth).map { i -> [String: Any] in
            i == depth - 1 ? ["mesh": 0] : ["children": [i + 1]]
        }
        asset.json["scenes"] = [["nodes": [0]]]
        XCTAssertEqual(try GLTFParser.parse(data: try asset.glb()).mesh.triangleCount, 1)
    }

    func testJSONValueCountIsLimited() throws {
        var asset = triangleAsset()
        asset.json["extras"] = Array(repeating: 0, count: GLTFParser.minJSONValueLimit)
        XCTAssertThrowsError(try GLTFParser.parse(data: try asset.glb(), maxTriangles: 3))
        XCTAssertNoThrow(try GLTFParser.parse(data: try asset.glb(), maxTriangles: 2 * GLTFParser.minJSONValueLimit))
        let json = Data(#"{"a": "[[[,,,]]] \" {", "b": [1, 2.5e3]}"#.utf8)
        XCTAssertNoThrow(try GLTFParser.checkJSONValueCount(json, limit: 7))
        XCTAssertThrowsError(try GLTFParser.checkJSONValueCount(json, limit: 6))
    }

    func testSkinnedWindingDoesNotDependOnTheFirstCorner() throws {
        func facing(_ order: [UInt16]) throws -> SIMD3<Float> {
            var asset = triangleAsset(withNormals: false, node: ["skin": 0])
            let indices = asset.addIndices16(order)
            let joints = asset.addUByteVec4([1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])
            let weights = asset.addFloats([1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0], type: "VEC4")
            setPrimitive(&asset, ["attributes": ["POSITION": 0, "JOINTS_0": joints, "WEIGHTS_0": weights], "indices": indices])
            asset.json["skins"] = [["joints": [1, 2]]]
            var nodes = asset.json["nodes"] as! [[String: Any]]
            nodes += [[:], ["scale": [1, 1, -1]]]
            asset.json["nodes"] = nodes
            asset.json["scenes"] = [["nodes": [0, 1, 2]]]
            return faceNormal(try GLTFParser.parse(data: try asset.glb()).mesh, 0)
        }
        assertClose(try facing([0, 1, 2]), try facing([1, 2, 0]))
        assertClose(try facing([0, 1, 2]), try facing([2, 0, 1]))
    }

    func testCancellationInsideOnePrimitive() throws {
        var asset = triangleAsset(withNormals: false)
        let offsets = asset.addVec3(Array(repeating: [0, 0, 1], count: 3))
        let targets = Array(repeating: ["POSITION": offsets], count: 50)
        asset.json["meshes"] = [["primitives": [["attributes": ["POSITION": 0], "targets": targets]], "weights": Array(repeating: 0.01, count: 50)]]
        // Calls: before the primitive, at the vertex block, then per target.
        var calls = 0
        XCTAssertThrowsError(try GLTFParser.parse(data: try asset.glb(), shouldCancel: {
            calls += 1
            return calls > 2
        })) { error in
            XCTAssertTrue(LoadFailureMessage.isCancellation(error))
        }
    }

    func testModelLoaderRejectsBuffersOutsideTheModelFolder() throws {
        let asset = triangleAsset()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("model")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try asset.bin.write(to: root.appendingPathComponent("outside.bin"))
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("link.bin"), withDestinationURL: root.appendingPathComponent("outside.bin"))
        let url = folder.appendingPathComponent("scene.gltf")
        try JSONSerialization.data(withJSONObject: asset.document(bufferURI: "link.bin")).write(to: url)
        XCTAssertThrowsError(try ModelLoader().load(url: url)) { error in
            XCTAssertTrue("\(error)".contains("outside the model's folder"), "\(error)")
        }
    }

    func testMorphAndSkinWorkIsBounded() throws {
        var asset = triangleAsset(withNormals: false)
        let offsets = asset.addVec3(Array(repeating: [0, 0, 1], count: 3))
        let count = GLTFParser.maxPassesPerVertex * 3
        asset.json["meshes"] = [["primitives": [["attributes": ["POSITION": 0], "targets": Array(repeating: ["POSITION": offsets], count: count)]], "weights": Array(repeating: 0.01, count: count)]]
        XCTAssertThrowsError(try GLTFParser.parse(data: try asset.glb(), maxTriangles: 1))
        XCTAssertNoThrow(try GLTFParser.parse(data: try asset.glb(), maxTriangles: 4))
    }

    func testSkinnedTriangleKeepsItsFrontWhenUnmovedCornersAreMirrored() throws {
        var asset = triangleAsset(node: ["skin": 0])
        let joints = asset.addUByteVec4([1, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0])
        let weights = asset.addFloats([1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0], type: "VEC4")
        var meshes = asset.json["meshes"] as! [[String: Any]]
        var primitives = meshes[0]["primitives"] as! [[String: Any]]
        var attributes = primitives[0]["attributes"] as! [String: Any]
        attributes["JOINTS_0"] = joints
        attributes["WEIGHTS_0"] = weights
        primitives[0]["attributes"] = attributes
        meshes[0]["primitives"] = primitives
        asset.json["meshes"] = meshes
        asset.json["skins"] = [["joints": [1, 2]]]
        var nodes = asset.json["nodes"] as! [[String: Any]]
        nodes += [[:], ["scale": [1, -1, 1]]]
        asset.json["nodes"] = nodes
        asset.json["scenes"] = [["nodes": [0, 1, 2]]]
        let mesh = try GLTFParser.parse(data: try asset.glb()).mesh
        XCTAssertEqual(mesh.positions, [[0, 0, 0], [1000, 0, 0], [0, 0, 1000]])
        assertClose(faceNormal(mesh, 0), [0, -1, 0])
    }
}

