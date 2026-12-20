import Foundation
import FilamentKit
import FilamentTestSupport
#if canImport(SceneKit)
import SceneKit
#endif

// `filament-validate --write-sample <path>` regenerates the bundled sample
// model (see scripts/make-sample-model.sh) instead of running the checks.
if let flagIndex = CommandLine.arguments.firstIndex(of: "--write-sample") {
    guard CommandLine.arguments.indices.contains(flagIndex + 1) else {
        FileHandle.standardError.write(Data("usage: filament-validate --write-sample <path>\n".utf8))
        exit(2)
    }
    let path = CommandLine.arguments[flagIndex + 1]
    do {
        try FilamentFixtureFactory.sampleSpool().write(to: URL(fileURLWithPath: path))
        print("Wrote \(path)")
        exit(0)
    } catch {
        FileHandle.standardError.write(Data("error: \(error)\n".utf8))
        exit(1)
    }
}

var failureCount = 0
var checkCount = 0

func check(_ name: String, _ condition: @autoclosure () -> Bool) {
    checkCount += 1
    let passed = condition()
    if passed {
        print("✓ \(name)")
    } else {
        failureCount += 1
        print("✗ \(name)")
    }
}

func run(_ name: String, _ body: () throws -> Void) {
    do {
        try body()
    } catch {
        failureCount += 1
        checkCount += 1
        print("✗ \(name) threw: \(error)")
    }
}

func isPNG(_ data: Data) -> Bool {
    let signature: [UInt8] = [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]
    guard data.count >= 8 else { return false }
    return Array(data.prefix(8)) == signature
}

#if canImport(SceneKit)
func sceneContainsCamera(_ node: SCNNode) -> Bool {
    if node.camera != nil { return true }
    return node.childNodes.contains { sceneContainsCamera($0) }
}

func forEachNode(_ node: SCNNode, _ body: (SCNNode) -> Void) {
    body(node)
    for child in node.childNodes { forEachNode(child, body) }
}
#endif

print("FilamentKit \(FilamentKit.version) validation suite")
print("========================================")

// MARK: - Internal diagnostics (Matrix4 transform math, ZIP writer/reader round-trip)

for result in FilamentInternalDiagnostics.runSelfTests() {
    check(result.name, result.passed)
}

// MARK: - minimalCube (STORE and DEFLATE)

for deflate in [false, true] {
    let label = deflate ? "deflate" : "store"
    run("minimalCube(\(label)) load") {
        let data = FilamentFixtureFactory.minimalCube(deflate: deflate)
        let loader = ThreeMFLoader()
        let doc = try loader.load(data: data)

        check("[\(label)] unit == millimeter", doc.unit == .millimeter)
        check("[\(label)] exactly 1 plate", doc.plates.count == 1)
        guard let plate = doc.plates.first else { return }
        check("[\(label)] plate id == 1", plate.id == 1)
        check("[\(label)] mesh triangleCount == 12", plate.mesh.triangleCount == 12)
        check("[\(label)] mesh positions count == 8", plate.mesh.positions.count == 8)

        if let bbox = plate.mesh.boundingBox {
            check("[\(label)] bounding box min == (0,0,0)", bbox.min == SIMD3<Float>(0, 0, 0))
            check("[\(label)] bounding box max == (20,20,20)", bbox.max == SIMD3<Float>(20, 20, 20))
        } else {
            check("[\(label)] bounding box present", false)
        }

        check("[\(label)] no package thumbnail", doc.packageThumbnail == nil)
        check("[\(label)] no primary thumbnail", doc.primaryThumbnail == nil)
    }
}

// MARK: - ZIP64 extra-field sentinels (OnShape-style)

run("minimalCube(zip64 extra fields) load") {
    let data = FilamentFixtureFactory.minimalCube(deflate: true, forceZip64ExtraFields: true)
    let loader = ThreeMFLoader()
    let doc = try loader.load(data: data)
    check("[zip64-extra] exactly 1 plate", doc.plates.count == 1)
    check("[zip64-extra] mesh triangleCount == 12", doc.plates.first?.mesh.triangleCount == 12)
}

// MARK: - translatedComponent

run("translatedComponent load") {
    let data = FilamentFixtureFactory.translatedComponent()
    let loader = ThreeMFLoader()
    let doc = try loader.load(data: data)

    check("translatedComponent: 1 plate", doc.plates.count == 1)
    guard let plate = doc.plates.first else { return }
    check("translatedComponent: triangleCount == 12", plate.mesh.triangleCount == 12)
    if let bbox = plate.mesh.boundingBox {
        check("translatedComponent: bbox min == (10,20,30)", bbox.min == SIMD3<Float>(10, 20, 30))
        check("translatedComponent: bbox max == (30,40,50)", bbox.max == SIMD3<Float>(30, 40, 50))
    } else {
        check("translatedComponent: bounding box present", false)
    }
}

// MARK: - productionExtensionCube (3MF Production Extension, cross-part component)

run("productionExtensionCube load") {
    let data = FilamentFixtureFactory.productionExtensionCube()
    let loader = ThreeMFLoader()
    let doc = try loader.load(data: data)

    check("productionExtensionCube: 1 plate", doc.plates.count == 1)
    guard let plate = doc.plates.first else { return }
    check("productionExtensionCube: triangleCount == 12", plate.mesh.triangleCount == 12)
    if let bbox = plate.mesh.boundingBox {
        check("productionExtensionCube: bbox min == (0,0,0)", bbox.min == SIMD3<Float>(0, 0, 0))
        check("productionExtensionCube: bbox max == (20,20,20)", bbox.max == SIMD3<Float>(20, 20, 20))
    } else {
        check("productionExtensionCube: bounding box present", false)
    }
}

// MARK: - bambuTwoPlates

run("bambuTwoPlates load") {
    let data = FilamentFixtureFactory.bambuTwoPlates()
    let loader = ThreeMFLoader()
    let doc = try loader.load(data: data)

    check("bambuTwoPlates: 2 plates", doc.plates.count == 2)
    check("bambuTwoPlates: ids == [1,2]", doc.plates.map { $0.id } == [1, 2])

    if let plate1 = doc.plates.first(where: { $0.id == 1 }) {
        check("bambuTwoPlates: plate 1 name == 'Cube A'", plate1.name == "Cube A")
        check("bambuTwoPlates: plate 1 thumbnail present", plate1.thumbnail != nil)
        check("bambuTwoPlates: plate 1 thumbnail is PNG", plate1.thumbnail.map(isPNG) ?? false)
        check("bambuTwoPlates: plate 1 stats present", plate1.stats != nil)
        check("bambuTwoPlates: plate 1 predictionSeconds == 3600", plate1.stats?.predictionSeconds == 3600)
        check("bambuTwoPlates: plate 1 weightGrams == 12.5", plate1.stats?.weightGrams == 12.5)
        check("bambuTwoPlates: plate 1 mesh triangleCount == 12", plate1.mesh.triangleCount == 12)
    } else {
        check("bambuTwoPlates: plate 1 exists", false)
    }

    if let plate2 = doc.plates.first(where: { $0.id == 2 }) {
        check("bambuTwoPlates: plate 2 name == 'Plate 2' (empty plater_name fallback)", plate2.name == "Plate 2")
        check("bambuTwoPlates: plate 2 mesh triangleCount == 12", plate2.mesh.triangleCount == 12)
    } else {
        check("bambuTwoPlates: plate 2 exists", false)
    }

    check("bambuTwoPlates: packageThumbnail present", doc.packageThumbnail != nil)
    check("bambuTwoPlates: primaryThumbnail present", doc.primaryThumbnail != nil)

    let quickThumb = try loader.extractPrimaryThumbnail(data: data)
    check("bambuTwoPlates: extractPrimaryThumbnail non-nil", quickThumb != nil)
    check("bambuTwoPlates: extractPrimaryThumbnail is PNG", quickThumb.map(isPNG) ?? false)
}

// MARK: - bambuPaintedTriangles (multi-color paint_color + filament palette)

run("bambuPaintedTriangles load") {
    let data = FilamentFixtureFactory.bambuPaintedTriangles()
    let loader = ThreeMFLoader()
    let doc = try loader.load(data: data)

    check("bambuPaintedTriangles: 1 plate", doc.plates.count == 1)
    guard let plate = doc.plates.first else { return }

    check("bambuPaintedTriangles: palette == [#FF0000, #00FF00]", plate.palette == ["#FF0000", "#00FF00"])
    check("bambuPaintedTriangles: mesh triangleCount == 12", plate.mesh.triangleCount == 12)

    guard let colorIndices = plate.mesh.triangleColorIndices else {
        check("bambuPaintedTriangles: triangleColorIndices non-nil", false)
        return
    }
    check("bambuPaintedTriangles: triangleColorIndices non-nil", true)
    check("bambuPaintedTriangles: triangleColorIndices count == triangleCount", colorIndices.count == plate.mesh.triangleCount)
    check("bambuPaintedTriangles: at least one triangle at palette index 1 (green, painted)", colorIndices.contains(1))
    check("bambuPaintedTriangles: at least one triangle at palette index 0 (red, base extruder)", colorIndices.contains(0))
}

run("PaintColorDecoder known values") {
    check("PaintColorDecoder.decode(\"8\") == 2", PaintColorDecoder.decode("8") == 2)
    check("PaintColorDecoder.decode(\"\") == 0", PaintColorDecoder.decode("") == 0)
}

#if canImport(SceneKit)
run("SceneKit multi-color scene construction") {
    let data = FilamentFixtureFactory.bambuPaintedTriangles()
    let loader = ThreeMFLoader()
    let doc = try loader.load(data: data)
    guard let plate = doc.plates.first else {
        check("SceneKit colored: plate available", false)
        return
    }

    let scene = plate.makeScene()
    var diffuseColors: Set<NSColor> = []
    forEachNode(scene.rootNode) { node in
        guard let geometry = node.geometry else { return }
        for material in geometry.materials {
            if let color = material.diffuse.contents as? NSColor {
                diffuseColors.insert(color)
            }
        }
    }
    check("SceneKit colored: scene has >= 2 distinct diffuse materials", diffuseColors.count >= 2)
}
#endif

// MARK: - Thumbnail-only fast path (parseMesh = false)

run("thumbnailOnly options fast path") {
    let data = FilamentFixtureFactory.bambuTwoPlates()
    let loader = ThreeMFLoader(options: .thumbnailOnly)
    let doc = try loader.load(data: data)
    check("thumbnailOnly: still enumerates 2 plates", doc.plates.count == 2)
    check("thumbnailOnly: meshes are empty", doc.plates.allSatisfy { $0.mesh.isEmpty })
    check("thumbnailOnly: plate 1 thumbnail still present", doc.plates.first(where: { $0.id == 1 })?.thumbnail != nil)
}

// MARK: - SceneKit (construction only, no rendering)

#if canImport(SceneKit)
run("SceneKit scene construction") {
    let data = FilamentFixtureFactory.minimalCube(deflate: false)
    let loader = ThreeMFLoader()
    let doc = try loader.load(data: data)
    guard let plate = doc.plates.first else {
        check("SceneKit: plate available", false)
        return
    }
    let geometry = plate.mesh.makeGeometry()
    check("SceneKit: makeGeometry() non-nil for cube", geometry != nil)

    let scene = plate.makeScene()
    let hasGeometryNode = scene.rootNode.childNodes.contains { node in
        node.childNodes.contains { $0.geometry != nil } || node.geometry != nil
    }
    check("SceneKit: makeScene() contains a geometry node", hasGeometryNode)
    check("SceneKit: makeScene() contains a camera node", sceneContainsCamera(scene.rootNode))

    let camera3D = scene.previewCameraNode
    check("SceneKit: previewCameraNode non-nil", camera3D != nil)
    check(
        "SceneKit: previewCameraNode uses perspective projection",
        camera3D?.camera?.usesOrthographicProjection == false
    )

    // The default style is shadow-free: no ground plane should be added.
    var defaultHasPlane = false
    forEachNode(scene.rootNode) { node in
        if node.geometry is SCNPlane { defaultHasPlane = true }
    }
    check("SceneKit: default style has no ground plane (shadow-free)", !defaultHasPlane)

    // Regression checks for the opt-in grounded style: the ground/shadow plane
    // must not use SCNFloor (its reflection pass errors every frame and hangs
    // previews of large meshes), and must be single-sided (a double-sided plane
    // greys out the model when the camera orbits below it).
    var groundedStyle = PreviewStyle.studio(useModelColors: false, isDark: false)
    groundedStyle.showGroundPlane = true
    groundedStyle.enableShadows = true
    let groundedScene = plate.makeScene(style: groundedStyle)
    var usesSCNFloor = false
    var planeMaterial: SCNMaterial? = nil
    forEachNode(groundedScene.rootNode) { node in
        guard let geometry = node.geometry else { return }
        if geometry is SCNFloor { usesSCNFloor = true }
        if geometry is SCNPlane, planeMaterial == nil { planeMaterial = geometry.firstMaterial }
    }
    check("SceneKit: does not use SCNFloor (avoids FloorPass hang)", !usesSCNFloor)
    check("SceneKit: grounded style ground plane exists", planeMaterial != nil)
    check("SceneKit: ground plane is single-sided (no occlusion from below)", planeMaterial?.isDoubleSided == false)
}
#endif

// MARK: - Error handling

run("error handling for malformed/empty data") {
    let loader = ThreeMFLoader()
    do {
        _ = try loader.load(data: Data("not a zip".utf8))
        check("malformed data throws", false)
    } catch {
        check("malformed data throws", true)
    }
}

// MARK: - STL / OBJ / PLY mesh format fixtures

func checkModelDocument(_ label: String, doc: ModelDocument, expectedName: String) {
    check("\(label): unit == millimeter", doc.unit == .millimeter)
    check("\(label): exactly 1 plate", doc.plates.count == 1)
    guard let plate = doc.plates.first else { return }
    check("\(label): mesh triangleCount == 12", plate.mesh.triangleCount == 12)
    check("\(label): plate name == '\(expectedName)'", plate.name == expectedName)
    if let bbox = plate.mesh.boundingBox {
        check("\(label): bounding box min == (0,0,0)", bbox.min == SIMD3<Float>(0, 0, 0))
        check("\(label): bounding box max == (20,20,20)", bbox.max == SIMD3<Float>(20, 20, 20))
    } else {
        check("\(label): bounding box present", false)
    }
}

let modelLoader = ModelLoader()

run("STL binary cube load") {
    let data = FilamentFixtureFactory.stlBinaryCube()
    let doc = try modelLoader.load(data: data, format: .stl, name: "stl-binary-cube")
    checkModelDocument("STL binary cube", doc: doc, expectedName: "stl-binary-cube")
}

run("STL ascii cube load") {
    let data = FilamentFixtureFactory.stlASCIICube()
    let doc = try modelLoader.load(data: data, format: .stl, name: "stl-ascii-cube")
    checkModelDocument("STL ascii cube", doc: doc, expectedName: "stl-ascii-cube")
}

run("OBJ cube load") {
    let data = FilamentFixtureFactory.objCube()
    let doc = try modelLoader.load(data: data, format: .obj, name: "obj-cube")
    checkModelDocument("OBJ cube", doc: doc, expectedName: "obj-cube")
}

run("PLY ascii cube load") {
    let data = FilamentFixtureFactory.plyASCIICube()
    let doc = try modelLoader.load(data: data, format: .ply, name: "ply-ascii-cube")
    checkModelDocument("PLY ascii cube", doc: doc, expectedName: "ply-ascii-cube")
}

run("PLY binary little-endian cube load") {
    let data = FilamentFixtureFactory.plyBinaryLECube()
    let doc = try modelLoader.load(data: data, format: .ply, name: "ply-binary-le-cube")
    checkModelDocument("PLY binary LE cube", doc: doc, expectedName: "ply-binary-le-cube")
}

run("PLY binary big-endian cube load") {
    let data = FilamentFixtureFactory.plyBinaryBECube()
    let doc = try modelLoader.load(data: data, format: .ply, name: "ply-binary-be-cube")
    checkModelDocument("PLY binary BE cube", doc: doc, expectedName: "ply-binary-be-cube")
}

// MARK: - ModelFormat lookup

check("ModelFormat(fileExtension: \"STL\") == .stl", ModelFormat(fileExtension: "STL") == .stl)
check("ModelFormat(fileExtension: \".obj\") == .obj", ModelFormat(fileExtension: ".obj") == .obj)
check("ModelFormat(fileExtension: \"PLY\") == .ply", ModelFormat(fileExtension: "PLY") == .ply)
check("ModelFormat(fileExtension: \"3mf\") == .threeMF", ModelFormat(fileExtension: "3mf") == .threeMF)
check("ModelFormat(fileExtension: \"xyz\") == nil", ModelFormat(fileExtension: "xyz") == nil)
check("ModelFormat.supportedExtensions == [3mf, stl, obj, ply, gltf, glb]", ModelFormat.supportedExtensions == ["3mf", "stl", "obj", "ply", "gltf", "glb"])

// MARK: - ModelLoader.load(url:) extension dispatch

run("ModelLoader.load(url:) dispatches by extension") {
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("FilamentValidate-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let fileURL = tempDir.appendingPathComponent("my-cube.stl")
    try FilamentFixtureFactory.stlBinaryCube().write(to: fileURL)

    let doc = try modelLoader.load(url: fileURL)
    checkModelDocument("ModelLoader.load(url:) STL", doc: doc, expectedName: "my-cube")
}

// MARK: - Fix 1: out-of-range / overflowing 3MF triangle indices

run("3MF triangle with out-of-range vertex index is dropped, others kept") {
    let data = FilamentFixtureFactory.triangleOutOfRangeCube()
    let doc = try ThreeMFLoader().load(data: data)
    guard let plate = doc.plates.first else {
        check("triangleOutOfRangeCube: plate available", false)
        return
    }
    check("triangleOutOfRangeCube: bad triangle dropped, 11 kept", plate.mesh.triangleCount == 11)
    check("triangleOutOfRangeCube: positions untouched (8 vertices)", plate.mesh.positions.count == 8)
}

run("3MF triangle index with 20-digit overflowing value is dropped, others kept") {
    let data = FilamentFixtureFactory.hugeDigitTriangleIndexCube()
    let doc = try ThreeMFLoader().load(data: data)
    guard let plate = doc.plates.first else {
        check("hugeDigitTriangleIndexCube: plate available", false)
        return
    }
    check("hugeDigitTriangleIndexCube: no crash, bad triangle dropped (11 kept)", plate.mesh.triangleCount == 11)
}

run("3MF vertex with huge exponent coordinate loads without crash") {
    let data = FilamentFixtureFactory.hugeExponentVertexCube()
    let doc = try ThreeMFLoader().load(data: data)
    guard let plate = doc.plates.first else {
        check("hugeExponentVertexCube: plate available", false)
        return
    }
    check("hugeExponentVertexCube: all 12 triangles kept (vertex clamped, not dropped)", plate.mesh.triangleCount == 12)
    if let bbox = plate.mesh.boundingBox {
        check("hugeExponentVertexCube: bounding box min is finite", bbox.min.x.isFinite && bbox.min.y.isFinite && bbox.min.z.isFinite)
        check("hugeExponentVertexCube: bounding box max is finite", bbox.max.x.isFinite && bbox.max.y.isFinite && bbox.max.z.isFinite)
    } else {
        check("hugeExponentVertexCube: bounding box present", false)
    }
}

run("makeGeometry() on a hand-built mesh with a bad index excludes it, keeps parallel color indices") {
    // 4 vertices, 2 triangles: the second references vertex 99 (out of range).
    let positions: [SIMD3<Float>] = [
        SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(0, 1, 0), SIMD3(1, 1, 0)
    ]
    let indices: [UInt32] = [0, 1, 2, 1, 99, 3]
    let colorIndices: [UInt8] = [0, 1]
    let mesh = TriangleMesh(positions: positions, indices: indices, triangleColorIndices: colorIndices)
    check("hand-built mesh: triangleCount == 2 (raw, unsanitized)", mesh.triangleCount == 2)

    #if canImport(SceneKit)
    if let geometry = mesh.makeGeometry() {
        let primitiveCounts = geometry.elements.map { $0.primitiveCount }
        check("makeGeometry(): bad triangle excluded (1 primitive remains)", primitiveCounts.reduce(0, +) == 1)
    } else {
        check("makeGeometry(): non-nil for a mesh with a valid triangle remaining", false)
    }
    #endif
}

// MARK: - Fix 2: ZipArchive EOCD disambiguation with a fake signature in a trailing comment

run("ZIP with trailing comment containing a fake EOCD signature still opens") {
    let data = FilamentFixtureFactory.minimalCubeWithFakeEOCDInComment()
    let doc = try ThreeMFLoader().load(data: data)
    check("minimalCubeWithFakeEOCDInComment: 1 plate", doc.plates.count == 1)
    check("minimalCubeWithFakeEOCDInComment: triangleCount == 12", doc.plates.first?.mesh.triangleCount == 12)
}

// MARK: - Fix 5: object type="support"/"other" excluded, "solidsupport" kept

run("object type=support/other excluded from render, solidsupport kept") {
    let data = FilamentFixtureFactory.objectTypesFixture()
    let doc = try ThreeMFLoader().load(data: data)
    guard let plate = doc.plates.first else {
        check("objectTypesFixture: plate available", false)
        return
    }
    // 4 build items, 12 triangles each: model (kept) + support (excluded, 0)
    // + other (excluded, 0) + solidsupport (kept) == 24.
    check("objectTypesFixture: triangleCount == 24 (model + solidsupport only)", plate.mesh.triangleCount == 24)
}

// MARK: - Fix 6: aggregate zip-bomb cap, unlimited-metadata cap, DEFLATE ratio bomb

func throwsCorruptArchive(containing fragment: String, _ body: () throws -> Any?) -> Bool {
    do {
        _ = try body()
        return false
    } catch FilamentError.corruptArchive(let message) {
        return message.contains(fragment)
    } catch {
        return false
    }
}

func archiveEntrySize(_ path: String, in data: Data) throws -> Int {
    try ZipArchive(data: data).data(for: path)?.count ?? 0
}

run("aggregate cap rejects entries that fit individually") {
    let data = FilamentFixtureFactory.minimalCube(deflate: true)
    let cap = try archiveEntrySize("_rels/.rels", in: data) + archiveEntrySize("3D/3dmodel.model", in: data) - 1
    var options = ThreeMFLoader.Options.default
    options.maxTotalUncompressedBytes = cap
    do {
        _ = try ThreeMFLoader(options: options).load(data: data)
        check("aggregate cap: throws archiveTooLarge", false)
    } catch FilamentError.archiveTooLarge(let limit) {
        check("aggregate cap: throws archiveTooLarge(limit: \(cap))", limit == cap)
    } catch {
        check("aggregate cap: throws archiveTooLarge (got \(error))", false)
    }
}

run("maxMetadataBytes rejects Metadata/model_settings.config") {
    let data = FilamentFixtureFactory.bambuTwoPlates()
    // `_rels/.rels` shares this cap and is read first; size the cap so it passes.
    let cap = try archiveEntrySize("_rels/.rels", in: data)
    var options = ThreeMFLoader.Options.default
    options.maxMetadataBytes = cap
    do {
        _ = try ThreeMFLoader(options: options).load(data: data)
        check("metadata cap: throws entryTooLarge", false)
    } catch FilamentError.entryTooLarge(let path, _, let limit) {
        check("metadata cap: entryTooLarge for model_settings.config", path == "Metadata/model_settings.config" && limit == cap)
    } catch {
        check("metadata cap: throws entryTooLarge (got \(error))", false)
    }
}

run("DEFLATE entry with a lying (implausible-ratio) declared size is rejected") {
    var options = ThreeMFLoader.Options.default
    // Lift the per-part and aggregate caps so only the ratio check can fire.
    options.maxModelPartBytes = 2 * 1024 * 1024 * 1024
    options.maxTotalUncompressedBytes = .max
    let data = FilamentFixtureFactory.lyingHeaderEntry(claimedUncompressedBytes: 1024 * 1024 * 1024)
    check("lyingHeaderEntry: corruptArchive(implausible compression ratio)", throwsCorruptArchive(containing: "implausible compression ratio") {
        try ThreeMFLoader(options: options).load(data: data)
    })
}

// MARK: - Fix 3: triangle budget / cancellation

run("maxTriangles exceeded throws meshTooLarge (3MF)") {
    var options = ThreeMFLoader.Options.default
    options.maxTriangles = 5
    let data = FilamentFixtureFactory.minimalCube(deflate: false)
    do {
        _ = try ThreeMFLoader(options: options).load(data: data)
        check("3MF maxTriangles: throws meshTooLarge", false)
    } catch FilamentError.meshTooLarge {
        check("3MF maxTriangles: throws meshTooLarge", true)
    } catch {
        check("3MF maxTriangles: throws meshTooLarge", false)
    }
}

run("shouldCancel: true throws cancelled (3MF)") {
    var options = ThreeMFLoader.Options.default
    options.shouldCancel = { true }
    let data = FilamentFixtureFactory.minimalCube(deflate: false)
    do {
        _ = try ThreeMFLoader(options: options).load(data: data)
        check("3MF shouldCancel: throws cancelled", false)
    } catch FilamentError.cancelled {
        check("3MF shouldCancel: throws cancelled", true)
    } catch {
        check("3MF shouldCancel: throws cancelled", false)
    }
}

run("maxTriangles exceeded throws meshTooLarge (STL)") {
    let data = FilamentFixtureFactory.stlBinaryCube()
    do {
        _ = try STLParser.parse(data: data, maxTriangles: 5)
        check("STL maxTriangles: throws meshTooLarge", false)
    } catch FilamentError.meshTooLarge {
        check("STL maxTriangles: throws meshTooLarge", true)
    } catch {
        check("STL maxTriangles: throws meshTooLarge", false)
    }
}

run("shouldCancel: true throws cancelled (STL)") {
    let data = FilamentFixtureFactory.stlBinaryCube()
    do {
        _ = try STLParser.parse(data: data, shouldCancel: { true })
        check("STL shouldCancel: throws cancelled", false)
    } catch FilamentError.cancelled {
        check("STL shouldCancel: throws cancelled", true)
    } catch {
        check("STL shouldCancel: throws cancelled", false)
    }
}

// MARK: - Fix 4: STL binary detection variants

run("STL binary cube with 16 trailing bytes still parses as binary") {
    let data = FilamentFixtureFactory.stlBinaryCubeWithTrailingBytes()
    let mesh = try STLParser.parse(data: data)
    check("stlBinaryCubeWithTrailingBytes: triangleCount == 12", mesh.triangleCount == 12)
}

run("STL binary cube whose header starts with 'solid ' still parses as binary (exact-size wins)") {
    let data = FilamentFixtureFactory.stlBinaryCubeWithSolidPrefix()
    let mesh = try STLParser.parse(data: data)
    check("stlBinaryCubeWithSolidPrefix: triangleCount == 12", mesh.triangleCount == 12)
}

run("STL binary cube with zeroed declared count still parses via body-size fallback") {
    let data = FilamentFixtureFactory.stlBinaryCubeWithZeroDeclaredCount()
    let mesh = try STLParser.parse(data: data)
    check("stlBinaryCubeWithZeroDeclaredCount: triangleCount == 12", mesh.triangleCount == 12)
}

run("ModelLoader sniffing (no extension) detects trailing-bytes binary STL") {
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("FilamentValidate-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let fileURL = tempDir.appendingPathComponent("mystery-file")
    try FilamentFixtureFactory.stlBinaryCubeWithTrailingBytes().write(to: fileURL)

    let doc = try modelLoader.load(url: fileURL)
    check("sniffed trailing-bytes STL: triangleCount == 12", doc.plates.first?.mesh.triangleCount == 12)
}

// MARK: - Fix 7: PLY face index overflow guard

run("PLY ascii face index 5e9 throws malformedMesh, not a crash") {
    let data = FilamentFixtureFactory.plyASCIICubeWithHugeFaceIndex()
    do {
        _ = try PLYParser.parse(data: data)
        check("plyASCIICubeWithHugeFaceIndex: throws malformedMesh", false)
    } catch FilamentError.malformedMesh {
        check("plyASCIICubeWithHugeFaceIndex: throws malformedMesh", true)
    } catch {
        check("plyASCIICubeWithHugeFaceIndex: throws malformedMesh", false)
    }
}

// MARK: - Component fan-out ("billion laughs") guard

run("component fan-out bomb is bounded") {
    var options = ThreeMFLoader.Options.default
    options.maxTriangles = 10_000
    do {
        _ = try ThreeMFLoader(options: options).load(data: FilamentFixtureFactory.componentFanOut(depth: 6, fanOut: 10))
        check("fan-out 10^6 cubes: throws meshTooLarge", false)
    } catch FilamentError.meshTooLarge {
        check("fan-out 10^6 cubes: throws meshTooLarge", true)
    } catch {
        check("fan-out 10^6 cubes: throws meshTooLarge (got \(error))", false)
    }
    do {
        _ = try ThreeMFLoader().load(data: FilamentFixtureFactory.componentFanOut(depth: 7, fanOut: 10, leafType: "support"))
        check("fan-out 10^7 empty leaves: hits visit cap", false)
    } catch FilamentError.malformedXML {
        check("fan-out 10^7 empty leaves: hits visit cap", true)
    } catch {
        check("fan-out 10^7 empty leaves: hits visit cap (got \(error))", false)
    }
    let small = try? ThreeMFLoader().load(data: FilamentFixtureFactory.componentFanOut(depth: 2, fanOut: 3))
    check("fan-out 3x3 cubes: 108 triangles", small?.plates.first?.mesh.triangleCount == 108)
}

// MARK: - ZIP64 fields near Int.max throw corruptArchive instead of trapping

run("ZIP64 extra field values near Int.max are rejected") {
    let path = FilamentFixtureFactory.craftedEntryPath
    let cases: [(FilamentFixtureFactory.Zip64Field, String)] = [
        (.compressedSize, "slice out of bounds"),
        (.uncompressedSize, "slice out of bounds"),
        (.localHeaderOffset, "local header offset out of range"),
    ]
    for (field, fragment) in cases {
        let zip = try ZipArchive(data: FilamentFixtureFactory.zip64ExtraFieldEntry(field))
        check("zip64 extra \(field): corruptArchive(\(fragment))", throwsCorruptArchive(containing: fragment) { try zip.data(for: path) })
    }
}

run("ZIP64 EOCD values beyond Int.max are rejected") {
    let huge: UInt64 = 1 << 63
    let field = "zip64 EOCD field exceeds addressable size"
    check("zip64 EOCD entry count 2^63", throwsCorruptArchive(containing: field) { try ZipArchive(data: FilamentFixtureFactory.zip64EOCDArchive(entryCount: huge)) })
    check("zip64 EOCD directory size 2^63", throwsCorruptArchive(containing: field) { try ZipArchive(data: FilamentFixtureFactory.zip64EOCDArchive(directorySize: huge)) })
    check("zip64 EOCD directory offset 2^63", throwsCorruptArchive(containing: field) { try ZipArchive(data: FilamentFixtureFactory.zip64EOCDArchive(directoryOffset: huge)) })
    check("zip64 locator record offset 2^63", throwsCorruptArchive(containing: "invalid zip64 EOCD offset") { try ZipArchive(data: FilamentFixtureFactory.zip64EOCDArchive(zip64RecordOffset: huge)) })
    check("zip64 EOCD entry count Int.max", throwsCorruptArchive(containing: "bad central directory signature") { try ZipArchive(data: FilamentFixtureFactory.zip64EOCDArchive(entryCount: UInt64(Int.max))) })
    let clamped = try ZipArchive(data: FilamentFixtureFactory.zip64EOCDArchive(directorySize: UInt64(Int.max)))
    let clampedEntry = try clamped.data(for: FilamentFixtureFactory.craftedEntryPath)
    check("zip64 EOCD directory size Int.max: clamped, entry still reads", clampedEntry == FilamentFixtureFactory.craftedEntryContent)
}

// MARK: - DEFLATE end-of-stream and CRC-32 are verified

run("DEFLATE stream longer than its declared size is rejected") {
    let content = Data(String(repeating: "<vertex x=\"1\" y=\"2\" z=\"3\"/>", count: 50).utf8)
    let declared = content.count / 3
    var writer = ZipWriter()
    writer.addEntry(path: "file.txt", data: content, method: .deflate, declaredUncompressedSizeOverride: declared)
    let data = FilamentFixtureFactory.replacingCentralCRC(of: "file.txt", in: writer.finalize(), with: CRC32.checksum(content.prefix(declared)))
    let zip = try ZipArchive(data: data)
    check("declared size < real inflated size: corruptArchive(size mismatch)", throwsCorruptArchive(containing: "DEFLATE decode size mismatch") { try zip.data(for: "file.txt") })
}

run("entries with a wrong CRC-32 are rejected") {
    for method in [ZipWriter.Method.store, .deflate] {
        var writer = ZipWriter()
        writer.addEntry(path: "file.txt", data: Data("checksummed payload".utf8), method: method)
        let data = FilamentFixtureFactory.replacingCentralCRC(of: "file.txt", in: writer.finalize(), with: 0xDEAD_BEEF)
        let zip = try ZipArchive(data: data)
        check("CRC 0xDEADBEEF (\(method)): corruptArchive(CRC-32 mismatch)", throwsCorruptArchive(containing: "CRC-32 mismatch") { try zip.data(for: "file.txt") })
    }
}

run("hostile inputs: bounded, finite, no crash") {
    func allFinite(_ mesh: TriangleMesh?) -> Bool {
        guard let mesh, !mesh.positions.isEmpty else { return false }
        return mesh.positions.allSatisfy { $0.x.isFinite && $0.y.isFinite && $0.z.isFinite }
    }
    let intMinExtruder = try ThreeMFLoader().load(data: HostileFixtures.objectWithExtruder("-9223372036854775808"))
    check("extruder Int.min: palette index 0", intMinExtruder.plates.first?.mesh.triangleColorIndices == [0])
    let leaf = try ThreeMFLoader().load(data: HostileFixtures.componentObjectWithExtruders(objectExtruder: 3, partExtruder: nil))
    check("external-part component: uses root object extruder", leaf.plates.first?.mesh.triangleColorIndices == [2])
    let plates = try ThreeMFLoader().load(data: HostileFixtures.duplicatePlateIds())
    check("duplicate plater_id: renumbered to [1,2,3]", plates.plates.map { $0.id } == [1, 2, 3])
    let amplified = try ThreeMFLoader().load(data: HostileFixtures.plateAmplification(triangles: 10, instances: 5_000))
    check("object listed 5000x on a plate: counted once", amplified.plates.first?.mesh.triangleCount == 10)
    let vertices = try ThreeMFLoader().load(data: HostileFixtures.vertexAmplification(vertices: 20_000, instances: 2_000))
    check("unreferenced vertices not copied per instance", vertices.plates.first?.mesh.positions.count == 6_000)
    let chain = try ThreeMFLoader().load(data: HostileFixtures.componentChain(length: 50_000))
    check("50k-deep component chain: resolves", chain.plates.first?.mesh.triangleCount == 1)
    let inf = try ThreeMFLoader().load(data: HostileFixtures.itemWithTransform("1e39 0 0 0 1 0 0 0 1 0 0 0"))
    check("1e39 transform: finite mesh", allFinite(inf.plates.first?.mesh))
    let asciiSTL = try STLParser.parse(data: HostileFixtures.nonFiniteASCIISTL)
    let binarySTL = try STLParser.parse(data: HostileFixtures.nonFiniteBinarySTL)
    let obj = try OBJParser.parse(data: HostileFixtures.nonFiniteOBJ)
    let ply = try PLYParser.parse(data: HostileFixtures.nonFinitePLY)
    check("NaN/inf ASCII STL: finite mesh", allFinite(asciiSTL))
    check("NaN/inf binary STL: finite mesh", allFinite(binarySTL))
    check("NaN/inf OBJ: finite mesh", allFinite(obj))
    check("NaN/1e39 PLY: finite mesh", allFinite(ply))
    let emptyElements = try PLYParser.parse(data: HostileFixtures.plyEmptyElements)
    check("PLY 400 empty 50M-instance elements: empty mesh", emptyElements.isEmpty)
    let crlfOBJ = try OBJParser.parse(data: HostileFixtures.crlf(FilamentFixtureFactory.objCube()))
    check("CRLF OBJ: 12 triangles", crlfOBJ.triangleCount == 12)
    let crlfPLY = try PLYParser.parse(data: HostileFixtures.crlf(FilamentFixtureFactory.plyBinaryLECube(), headerOnly: true))
    check("CRLF binary PLY: 12 triangles", crlfPLY.triangleCount == 12)
    let capped = ModelLoader(options: ThreeMFLoader.Options(maxTextMeshBytes: 100))
    do {
        _ = try capped.load(data: FilamentFixtureFactory.objCube(), format: .obj, name: "x")
        check("maxTextMeshBytes: oversized OBJ throws inputTooLarge", false)
    } catch FilamentError.inputTooLarge {
        check("maxTextMeshBytes: oversized OBJ throws inputTooLarge", true)
    }
}

print("========================================")
print("\(checkCount - failureCount)/\(checkCount) checks passed")
if failureCount > 0 {
    print("FAILED: \(failureCount) check(s) did not pass.")
    exit(1)
} else {
    print("All checks passed.")
    exit(0)
}
