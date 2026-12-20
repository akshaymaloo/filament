import Foundation
import simd

/// Parses glTF 2.0 assets, both binary `.glb` and JSON `.gltf`, into a single
/// Z-up, millimeter `TriangleMesh` with per-triangle material colors.
///
/// Supported: every node of the displayed scene with its TRS/matrix
/// transform, skins and morph targets in their default pose,
/// triangle/strip/fan primitives, indexed and non-indexed geometry,
/// byte/short/int and normalized components (`KHR_mesh_quantization`),
/// sparse accessors, file normals, and the material base color factor
/// (also from `KHR_materials_pbrSpecularGlossiness`), alpha mode and
/// double-sidedness. Textures and vertex colors are not read: surfaces that
/// use them get the viewer's neutral color. Compressed geometry (Draco,
/// meshopt) is not supported.
public enum GLTFParser {
    public struct Result {
        public var mesh: TriangleMesh
        /// `"#RRGGBB"`/`"#RRGGBBAA"` (sRGB) per palette index used by
        /// `mesh.triangleColorIndices`. Indices past the end of the palette
        /// mark surfaces whose color is not known (a texture or vertex
        /// colors). Empty when the model has no color besides the default
        /// white material.
        public var palette: [String]
        /// Palette indices drawn without back-face culling.
        public var doubleSidedPaletteIndices: Set<UInt8> = []
    }

    /// Reads external buffers referenced by relative URI in a `.gltf` file.
    public typealias ResourceLoader = (_ relativePath: String) throws -> Data

    /// Required extensions the parser either implements or whose effect the
    /// viewer does not render for any material (it shows base color under its
    /// own studio lighting, and never textures or the file's lights).
    private static let acceptedRequiredExtensions: Set<String> = [
        "KHR_mesh_quantization",
        "KHR_materials_pbrSpecularGlossiness",
        "KHR_texture_transform",
        "KHR_texture_basisu",
        "EXT_texture_webp",
        "EXT_texture_avif",
        "KHR_materials_unlit",
        "KHR_materials_emissive_strength",
        "KHR_materials_ior",
        "KHR_materials_specular",
        "KHR_materials_transmission",
        "KHR_materials_volume",
        "KHR_materials_clearcoat",
        "KHR_materials_sheen",
        "KHR_materials_iridescence",
        "KHR_materials_anisotropy",
        "KHR_materials_dispersion",
        "KHR_lights_punctual",
    ]

    /// Unknown-color surfaces use these palette indices, which are always past
    /// the end of the palette, so renderers show them in their neutral color.
    static let neutralPaletteIndex: UInt8 = 255
    static let neutralDoubleSidedPaletteIndex: UInt8 = 254
    static let maxPaletteCount = 254
    /// Enough for scenes with about 100,000 nodes and accessors.
    static let minJSONValueLimit = 1 << 20
    static let maxPassesPerVertex = 16

    public static func looksLikeGLB(data: Data) -> Bool {
        data.count >= 12 && data.prefix(4).elementsEqual(Array("glTF".utf8))
    }

    /// `maxTextBytes` applies to the JSON, whether it is the whole `.gltf`
    /// file or the JSON chunk of a `.glb`. Without `maxTriangles`, the 3MF
    /// loader's absolute triangle ceiling applies, because node instancing
    /// lets a small file describe any number of triangles.
    public static func parse(
        data: Data,
        resourceLoader: ResourceLoader? = nil,
        maxTriangles: Int? = nil,
        shouldCancel: (() -> Bool)? = nil,
        maxTextBytes: Int? = nil
    ) throws -> Result {
        let json: Data
        var binaryChunk: Data?
        if looksLikeGLB(data: data) {
            (json, binaryChunk) = try splitGLB(data, maxJSONBytes: maxTextBytes)
        } else {
            json = data
            try FilamentError.checkTextSize(json.count, limit: maxTextBytes)
        }
        let triangleLimit = maxTriangles ?? MeshResolver.absoluteTriangleCeiling
        try checkJSONValueCount(json, limit: max(triangleLimit, minJSONValueLimit))

        let document: Document
        do {
            document = try JSONDecoder().decode(Document.self, from: json)
        } catch {
            throw FilamentError.malformedMesh("glTF JSON is invalid: \(error.localizedDescription)")
        }
        guard let version = Version(document.asset.version), version.major == 2 else {
            throw FilamentError.malformedMesh("glTF version \(document.asset.version) is not supported (only 2.x).")
        }
        if let minVersion = document.asset.minVersion {
            guard let required = Version(minVersion), required.major == 2, required.minor == 0 else {
                throw FilamentError.malformedMesh("glTF file needs glTF \(minVersion), and Filament reads 2.0.")
            }
        }
        if let unsupported = document.extensionsRequired?.first(where: { !acceptedRequiredExtensions.contains($0) }) {
            throw FilamentError.malformedMesh("glTF file requires the \(unsupported) extension, which Filament does not support.")
        }

        var builder = try Builder(
            document: document,
            binaryChunk: binaryChunk,
            resourceLoader: resourceLoader,
            triangleLimit: triangleLimit,
            shouldCancel: shouldCancel
        )
        return try builder.build()
    }

    private struct Version {
        let major: Int
        let minor: Int

        init?(_ text: String) {
            let parts = text.split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count == 2, let major = Int(parts[0]), let minor = Int(parts[1]) else { return nil }
            self.major = major
            self.minor = minor
        }
    }

    // MARK: - GLB container

    /// Decoding costs a few hundred bytes per JSON value whatever the file
    /// size, so the number of values (objects, arrays, keys and scalars;
    /// a string counts once however long) is held to the triangle limit,
    /// like the geometry is, but never below `minJSONValueLimit`.
    static func checkJSONValueCount(_ json: Data, limit: Int) throws {
        var values = 0
        var inString = false
        var escaped = false
        var inScalar = false
        for byte in json {
            if inString {
                if escaped {
                    escaped = false
                } else if byte == UInt8(ascii: "\\") {
                    escaped = true
                } else if byte == UInt8(ascii: "\"") {
                    inString = false
                }
                continue
            }
            switch byte {
            case UInt8(ascii: "\""), UInt8(ascii: "{"), UInt8(ascii: "["):
                values += 1
                inString = byte == UInt8(ascii: "\"")
                inScalar = false
            case UInt8(ascii: ","), UInt8(ascii: ":"), UInt8(ascii: "}"), UInt8(ascii: "]"), 0x20, 0x09, 0x0A, 0x0D:
                inScalar = false
            default:
                if !inScalar {
                    values += 1
                    inScalar = true
                }
            }
            if values > limit {
                throw FilamentError.malformedMesh("glTF JSON has more than \(limit) values.")
            }
        }
    }

    /// Chunks are slices of `data`, not copies. The JSON chunk's declared
    /// length is checked against `maxJSONBytes` before it is read.
    private static func splitGLB(_ data: Data, maxJSONBytes: Int?) throws -> (json: Data, binary: Data?) {
        let bytes = [UInt8](data.prefix(12))
        let version = readUInt32(bytes, 4)
        guard version == 2 else {
            throw FilamentError.malformedMesh("GLB container version \(version) is not supported (only 2).")
        }
        let declaredLength = Int(readUInt32(bytes, 8))
        guard declaredLength >= 20, declaredLength <= data.count else {
            throw FilamentError.malformedMesh("GLB header length \(declaredLength) does not match the file size \(data.count).")
        }

        var json: Data?
        var binary: Data?
        var offset = 12
        var chunkIndex = 0
        while offset + 8 <= declaredLength {
            let header = [UInt8](data[data.startIndex + offset ..< data.startIndex + offset + 8])
            let length = Int(readUInt32(header, 0))
            let type = readUInt32(header, 4)
            let start = offset + 8
            guard length <= declaredLength - start else {
                throw FilamentError.malformedMesh("GLB chunk \(chunkIndex) runs past the end of the file.")
            }
            let body = data.startIndex + start ..< data.startIndex + start + length
            switch (chunkIndex, type) {
            case (0, 0x4E4F_534A):
                try FilamentError.checkTextSize(length, limit: maxJSONBytes)
                json = data[body]
            case (0, _):
                throw FilamentError.malformedMesh("GLB file does not start with a JSON chunk.")
            case (1, 0x004E_4942):
                binary = data[body]
            default:
                break
            }
            offset = start + ((length + 3) & ~3)
            chunkIndex += 1
        }
        guard let json else {
            throw FilamentError.malformedMesh("GLB file has no JSON chunk.")
        }
        return (json, binary)
    }

    private static func readUInt32(_ bytes: [UInt8], _ at: Int) -> UInt32 {
        UInt32(bytes[at]) | UInt32(bytes[at + 1]) << 8 | UInt32(bytes[at + 2]) << 16 | UInt32(bytes[at + 3]) << 24
    }

    // MARK: - Scene assembly

    private struct Instance {
        let mesh: Int
        let node: Int
        let global: simd_double4x4
    }

    private struct Builder {
        let document: Document
        let binaryChunk: Data?
        let resourceLoader: ResourceLoader?
        let triangleLimit: Int
        let shouldCancel: (() -> Bool)?
        let nodes: [Node]
        /// Parent of each node, or -1 for a root.
        let parents: [Int]

        var buffers: [Int: Data] = [:]
        var readers: [Int: AccessorReader] = [:]
        var globals: [Int: simd_double4x4] = [:]
        /// Sparse entries are decoded once per accessor; their total is held
        /// to the same bound as the vertices the triangle limit allows.
        var sparseEntries = 0
        /// Vertices read times passes over them (position, each active morph
        /// target, each joint set), held to `maxPassesPerVertex` passes over
        /// the vertices the triangle limit allows.
        var vertexWork = 0

        var positions: [SIMD3<Float>] = []
        var normals: [SIMD3<Float>] = []
        var indices: [UInt32] = []
        var colors: [UInt8] = []
        var palette: [String] = []
        var doubleSided: Set<UInt8> = []
        var paletteIndexByKey: [PaletteKey: UInt8] = [:]

        struct PaletteKey: Hashable {
            let hex: String?
            let doubleSided: Bool
        }

        init(document: Document, binaryChunk: Data?, resourceLoader: ResourceLoader?, triangleLimit: Int, shouldCancel: (() -> Bool)?) throws {
            self.document = document
            self.binaryChunk = binaryChunk
            self.resourceLoader = resourceLoader
            self.triangleLimit = triangleLimit
            self.shouldCancel = shouldCancel
            let nodes = document.nodes ?? []
            self.nodes = nodes
            var parents = [Int](repeating: -1, count: nodes.count)
            for (index, node) in nodes.enumerated() {
                for child in node.children ?? [] {
                    guard parents.indices.contains(child) else {
                        throw FilamentError.malformedMesh("glTF node \(index) has missing child \(child).")
                    }
                    // Nodes form strict trees: a second parent would be a
                    // cycle or a shared child, either of which could multiply
                    // the geometry.
                    guard parents[child] < 0, child != index else {
                        throw FilamentError.malformedMesh("glTF node \(child) appears more than once in the node hierarchy.")
                    }
                    parents[child] = index
                }
            }
            self.parents = parents
        }

        /// glTF is Y-up in meters; Filament works Z-up in millimeters.
        static let toFilamentSpace = simd_double4x4(columns: (
            SIMD4(1000, 0, 0, 0),
            SIMD4(0, 0, 1000, 0),
            SIMD4(0, -1000, 0, 0),
            SIMD4(0, 0, 0, 1)
        ))

        mutating func build() throws -> Result {
            for instance in try meshInstances() {
                guard let mesh = document.meshes?[safe: instance.mesh] else {
                    throw FilamentError.malformedMesh("glTF node references missing mesh \(instance.mesh).")
                }
                for primitive in mesh.primitives {
                    if shouldCancel?() == true { throw FilamentError.cancelled }
                    try append(primitive: primitive, mesh: mesh, instance: instance)
                }
            }

            // A model whose only color is the default white shows in the
            // viewer's model color, like formats without materials.
            let onlyDefault = doubleSided.isEmpty && palette.allSatisfy { $0 == "#FFFFFF" }
            let hasColor = !onlyDefault && colors.contains { $0 != neutralPaletteIndex }
            let mesh = TriangleMesh(positions: positions, indices: indices, triangleColorIndices: hasColor ? colors : nil, normals: normals)
            return Result(mesh: mesh, palette: hasColor ? palette : [], doubleSidedPaletteIndices: doubleSided)
        }

        /// Every mesh instance of the displayed scene. With no scenes the file
        /// is a library: its root nodes are shown, or every mesh when no node
        /// places one.
        private mutating func meshInstances() throws -> [Instance] {
            let roots: [Int]
            if let scenes = document.scenes, !scenes.isEmpty {
                let sceneIndex = document.scene ?? 0
                guard let scene = scenes[safe: sceneIndex] else {
                    throw FilamentError.malformedMesh("glTF default scene \(sceneIndex) does not exist.")
                }
                roots = scene.nodes ?? []
            } else {
                roots = parents.indices.filter { parents[$0] < 0 }
            }

            let nodes = self.nodes
            var instances: [Instance] = []
            var queued = [Bool](repeating: false, count: nodes.count)
            // Only nodes with children keep their world matrix, in `frames`;
            // a queued node refers to its parent's frame (-1 for identity).
            var frames: [simd_double4x4] = []
            var stack: [(node: Int32, frame: Int32)] = []
            func push(_ node: Int, frame: Int) throws {
                guard nodes.indices.contains(node) else {
                    throw FilamentError.malformedMesh("glTF scene references missing node \(node).")
                }
                guard !queued[node] else {
                    throw FilamentError.malformedMesh("glTF node \(node) appears more than once in the scene hierarchy.")
                }
                queued[node] = true
                stack.append((Int32(node), Int32(frame)))
            }
            for root in roots.reversed() { try push(root, frame: -1) }
            while let entry = stack.popLast() {
                let node = nodes[Int(entry.node)]
                let parent = entry.frame < 0 ? matrix_identity_double4x4 : frames[Int(entry.frame)]
                let global = parent * (try node.localMatrix())
                if let mesh = node.mesh {
                    instances.append(Instance(mesh: mesh, node: Int(entry.node), global: global))
                }
                if let children = node.children, !children.isEmpty {
                    frames.append(global)
                    for child in children.reversed() {
                        try push(child, frame: frames.count - 1)
                    }
                }
            }

            if instances.isEmpty, document.scenes?.isEmpty ?? true {
                return (document.meshes ?? []).indices.map { Instance(mesh: $0, node: -1, global: matrix_identity_double4x4) }
            }
            return instances
        }

        /// World transform of a skin joint, which need not be in the displayed
        /// scene. Results are kept for the joints' ancestors only.
        private mutating func globalMatrix(_ index: Int) throws -> simd_double4x4 {
            if let known = globals[index] { return known }
            var chain: [Int] = []
            var current = index
            while current >= 0, globals[current] == nil {
                guard nodes.indices.contains(current) else {
                    throw FilamentError.malformedMesh("glTF skin references missing node \(current).")
                }
                guard chain.count < nodes.count else {
                    throw FilamentError.malformedMesh("glTF node \(index) is part of a cycle.")
                }
                chain.append(current)
                current = parents[current]
            }
            var matrix = current >= 0 ? globals[current]! : matrix_identity_double4x4
            for node in chain.reversed() {
                matrix = matrix * (try nodes[node].localMatrix())
                globals[node] = matrix
            }
            return matrix
        }

        private mutating func append(primitive: Primitive, mesh: Mesh, instance: Instance) throws {
            let mode = primitive.mode ?? 4
            guard (4...6).contains(mode), let positionIndex = primitive.attributes["POSITION"] else { return }
            let material = try primitive.material.map { index -> Material in
                guard let material = document.materials?[safe: index] else {
                    throw FilamentError.malformedMesh("glTF primitive references missing material \(index).")
                }
                return material
            }
            let appearance = Self.appearance(material, hasVertexColors: primitive.attributes["COLOR_0"] != nil)
            guard appearance.visible else { return }

            let positionReader = try reader(positionIndex, types: ["VEC3"])
            let indexReader = try primitive.indices.map { try reader($0, types: ["SCALAR"], componentTypes: [5121, 5123, 5125], allowNormalized: false) }
            let cornerCount = indexReader?.count ?? positionReader.count
            let triangleCount = mode == 4 ? cornerCount / 3 : max(cornerCount - 2, 0)
            guard triangleCount > 0 else { return }
            let (total, overflow) = (indices.count / 3).addingReportingOverflow(triangleCount)
            guard !overflow, total <= triangleLimit else {
                throw FilamentError.meshTooLarge(triangles: overflow ? Int.max : total, limit: triangleLimit)
            }

            let usedCorners = mode == 4 ? triangleCount * 3 : cornerCount
            let corners: [UInt32] = try indexReader.map { try $0.integers(0..<usedCorners) } ?? (0..<UInt32(usedCorners)).map { $0 }
            if let bad = corners.first(where: { Int($0) >= positionReader.count }) {
                throw FilamentError.malformedMesh("glTF index \(bad) is out of range for \(positionReader.count) vertices.")
            }
            var triangles = [UInt32](repeating: 0, count: triangleCount * 3)
            for t in 0..<triangleCount {
                switch mode {
                case 4: (triangles[t * 3], triangles[t * 3 + 1], triangles[t * 3 + 2]) = (corners[t * 3], corners[t * 3 + 1], corners[t * 3 + 2])
                case 5: (triangles[t * 3], triangles[t * 3 + 1], triangles[t * 3 + 2]) = (corners[t], corners[t + 1 + t % 2], corners[t + 2 - t % 2])
                default: (triangles[t * 3], triangles[t * 3 + 1], triangles[t * 3 + 2]) = (corners[t + 1], corners[t + 2], corners[0])
                }
            }

            // Only vertices that a triangle uses are read, so memory is
            // bounded by the triangle count; they are processed in blocks so
            // cancellation is checked during long work inside one primitive.
            var used: [Int] = []
            let vertexCount = Self.compact(&triangles, vertexCount: positionReader.count, used: &used)

            let normalReader = try primitive.attributes["NORMAL"].map { try reader($0, types: ["VEC3"]) }
            if let normalReader, normalReader.count != positionReader.count {
                throw FilamentError.malformedMesh("glTF NORMAL and POSITION accessors have different counts.")
            }
            let morphs = try morphTargets(primitive: primitive, mesh: mesh, instance: instance, vertexCount: positionReader.count)
            var skin = try skinning(primitive: primitive, instance: instance, vertexCount: positionReader.count)
            let passes = 1 + morphs.count + (skin?.sets.count ?? 0)
            let (work, workOverflow) = vertexCount.multipliedReportingOverflow(by: passes)
            let (totalWork, totalOverflow) = vertexWork.addingReportingOverflow(work)
            let (allowed, allowedOverflow) = triangleLimit.multipliedReportingOverflow(by: 3 * GLTFParser.maxPassesPerVertex)
            guard !workOverflow, !totalOverflow, allowedOverflow || totalWork <= allowed else {
                throw FilamentError.malformedMesh("glTF morph targets and skins need more work than the triangle limit allows.")
            }
            vertexWork = totalWork
            let rigid = Self.toFilamentSpace * instance.global
            let rigidLinear = Self.linear(rigid)
            let rigidNormalMatrix = Self.normalMatrix(rigidLinear)

            var world: [SIMD3<Float>] = []
            var worldNormals: [SIMD3<Float>] = []
            // For skinned vertices: the morphed local position and the normal
            // matrix, to tell each triangle's front after skinning.
            var local: [SIMD3<Float>] = []
            var localToWorldNormal: [simd_float3x3] = []
            world.reserveCapacity(vertexCount)
            if normalReader != nil { worldNormals.reserveCapacity(vertexCount) }
            let block = 1 << 15
            for blockStart in stride(from: 0, to: vertexCount, by: block) {
                if shouldCancel?() == true { throw FilamentError.cancelled }
                let ids = Array(used[blockStart ..< min(blockStart + block, vertexCount)])
                var points = try positionReader.vectors(ids)
                var directions = try normalReader?.vectors(ids)
                for morph in morphs {
                    if shouldCancel?() == true { throw FilamentError.cancelled }
                    if let offsets = try morph.positions?.vectors(ids) {
                        for i in ids.indices { points[i] += morph.weight * offsets[i] }
                    }
                    if directions != nil, let offsets = try morph.normals?.vectors(ids) {
                        for i in ids.indices { directions![i] += morph.weight * offsets[i] }
                    }
                }
                let matrices = try skin?.matrices(ids, builder: &self, fallback: rigid)
                for i in ids.indices {
                    let matrix = matrices?[i] ?? rigid
                    let p = points[i]
                    let w = matrix * SIMD4(p.x, p.y, p.z, 1)
                    world.append(SIMD3<Float>(Float(w.x), Float(w.y), Float(w.z)).finiteOrZero)
                    let normalMatrix = matrices == nil ? rigidNormalMatrix : Self.normalMatrix(Self.linear(matrix))
                    if matrices != nil {
                        local.append(SIMD3<Float>(p).finiteOrZero)
                        localToWorldNormal.append(simd_float3x3(
                            SIMD3<Float>(normalMatrix.columns.0), SIMD3<Float>(normalMatrix.columns.1), SIMD3<Float>(normalMatrix.columns.2)
                        ))
                    }
                    if let n = directions?[i] {
                        worldNormals.append(Self.unit(normalMatrix * n))
                    }
                }
            }

            // A skinned triangle keeps its front where its corners' normal
            // matrices send the local face normal; a rigid one flips with a
            // mirroring transform.
            for t in 0..<triangleCount {
                let (a, b, c) = (Int(triangles[t * 3]), Int(triangles[t * 3 + 1]), Int(triangles[t * 3 + 2]))
                let flip: Bool
                if local.isEmpty {
                    flip = rigidLinear.determinant < 0
                } else {
                    let localFace = simd_cross(local[b] - local[a], local[c] - local[a])
                    let front = (localToWorldNormal[a] + localToWorldNormal[b] + localToWorldNormal[c]) * localFace
                    flip = simd_dot(simd_cross(world[b] - world[a], world[c] - world[a]), front) < 0
                }
                if flip { triangles.swapAt(t * 3 + 1, t * 3 + 2) }
            }

            let color = paletteIndex(appearance)
            if normalReader != nil {
                let base = positions.count
                guard base + vertexCount <= Int(UInt32.max) else {
                    throw FilamentError.malformedMesh("glTF scene exceeds the 32-bit vertex index range.")
                }
                positions.append(contentsOf: world)
                normals.append(contentsOf: worldNormals)
                indices.append(contentsOf: triangles.map { $0 + UInt32(base) })
            } else {
                guard positions.count + triangles.count <= Int(UInt32.max) else {
                    throw FilamentError.malformedMesh("glTF scene exceeds the 32-bit vertex index range.")
                }
                // The spec requires flat shading when a primitive has no normals.
                for t in 0..<triangleCount {
                    let a = world[Int(triangles[t * 3])]
                    let b = world[Int(triangles[t * 3 + 1])]
                    let c = world[Int(triangles[t * 3 + 2])]
                    let n = Self.unit(SIMD3<Double>(simd_cross(b - a, c - a)))
                    let first = UInt32(positions.count)
                    positions += [a, b, c]
                    normals += [n, n, n]
                    indices += [first, first + 1, first + 2]
                }
            }
            colors.append(contentsOf: repeatElement(color, count: triangleCount))
        }

        /// Renumbers `triangles` to 0..<n in first-use order and fills `used`
        /// with the source vertex of each new number. Returns n.
        private static func compact(_ triangles: inout [UInt32], vertexCount: Int, used: inout [Int]) -> Int {
            if vertexCount <= triangles.count * 4 {
                var map = [Int32](repeating: -1, count: vertexCount)
                for i in triangles.indices {
                    let v = Int(triangles[i])
                    if map[v] < 0 {
                        map[v] = Int32(used.count)
                        used.append(v)
                    }
                    triangles[i] = UInt32(map[v])
                }
            } else {
                var map: [UInt32: UInt32] = [:]
                for i in triangles.indices {
                    let v = triangles[i]
                    if let known = map[v] {
                        triangles[i] = known
                    } else {
                        let next = UInt32(used.count)
                        map[v] = next
                        used.append(Int(v))
                        triangles[i] = next
                    }
                }
            }
            return used.count
        }

        private struct Morph {
            let weight: Double
            let positions: AccessorReader?
            let normals: AccessorReader?
        }

        private mutating func morphTargets(primitive: Primitive, mesh: Mesh, instance: Instance, vertexCount: Int) throws -> [Morph] {
            guard let targets = primitive.targets, !targets.isEmpty else { return [] }
            let weights = (instance.node >= 0 ? nodes[instance.node].weights : nil) ?? mesh.weights ?? []
            var morphs: [Morph] = []
            for (t, target) in targets.enumerated() {
                guard t < weights.count, weights[t] != 0, weights[t].isFinite else { continue }
                let positions = try target["POSITION"].map { try reader($0, types: ["VEC3"], count: vertexCount) }
                let normals = try target["NORMAL"].map { try reader($0, types: ["VEC3"], count: vertexCount) }
                morphs.append(Morph(weight: weights[t], positions: positions, normals: normals))
            }
            return morphs
        }

        /// Joint data for a skinned instance. A skinned mesh ignores its
        /// node's transform and follows its joints (glTF 3.7.3.2).
        private mutating func skinning(primitive: Primitive, instance: Instance, vertexCount: Int) throws -> Skinning? {
            guard instance.node >= 0, let skinIndex = nodes[instance.node].skin, primitive.attributes["JOINTS_0"] != nil else {
                return nil
            }
            guard let skin = document.skins?[safe: skinIndex], !skin.joints.isEmpty else {
                throw FilamentError.malformedMesh("glTF node \(instance.node) references missing skin \(skinIndex).")
            }
            let inverseBind = try skin.inverseBindMatrices.map { try reader($0, types: ["MAT4"], componentTypes: [5126], count: skin.joints.count) }
            var sets: [(joints: AccessorReader, weights: AccessorReader)] = []
            while let jointsIndex = primitive.attributes["JOINTS_\(sets.count)"], let weightsIndex = primitive.attributes["WEIGHTS_\(sets.count)"] {
                sets.append((
                    try reader(jointsIndex, types: ["VEC4"], componentTypes: [5121, 5123], allowNormalized: false, count: vertexCount),
                    try reader(weightsIndex, types: ["VEC4"], componentTypes: [5121, 5123, 5126], count: vertexCount)
                ))
            }
            return Skinning(joints: skin.joints, inverseBind: inverseBind, sets: sets)
        }

        /// Matrices of the joints a primitive uses are built on first use, so
        /// the cost does not grow with the size of the skin.
        struct Skinning {
            let joints: [Int]
            let inverseBind: AccessorReader?
            let sets: [(joints: AccessorReader, weights: AccessorReader)]
            var jointMatrices: [Int: simd_double4x4] = [:]

            mutating func matrices(_ ids: [Int], builder: inout Builder, fallback: simd_double4x4) throws -> [simd_double4x4] {
                var result = [simd_double4x4](repeating: simd_double4x4(), count: ids.count)
                var totals = [Double](repeating: 0, count: ids.count)
                for set in sets {
                    if builder.shouldCancel?() == true { throw FilamentError.cancelled }
                    let jointValues = try set.joints.values(ids)
                    let weightValues = try set.weights.values(ids)
                    for i in ids.indices {
                        for k in 0..<4 {
                            let weight = weightValues[i * 4 + k]
                            guard weight != 0 else { continue }
                            result[i] += weight * (try jointMatrix(Int(jointValues[i * 4 + k]), builder: &builder))
                            totals[i] += weight
                        }
                    }
                }
                for i in ids.indices {
                    result[i] = totals[i] > 0 && totals[i].isFinite ? result[i] * (1 / totals[i]) : fallback
                }
                return result
            }

            private mutating func jointMatrix(_ joint: Int, builder: inout Builder) throws -> simd_double4x4 {
                if let known = jointMatrices[joint] { return known }
                guard joint < joints.count else {
                    throw FilamentError.malformedMesh("glTF vertex uses joint \(joint) of a \(joints.count)-joint skin.")
                }
                var inverse = matrix_identity_double4x4
                if let inverseBind {
                    let m = try inverseBind.values([joint])
                    inverse = simd_double4x4(columns: (
                        SIMD4(m[0], m[1], m[2], m[3]), SIMD4(m[4], m[5], m[6], m[7]),
                        SIMD4(m[8], m[9], m[10], m[11]), SIMD4(m[12], m[13], m[14], m[15])
                    ))
                }
                let matrix = Builder.toFilamentSpace * (try builder.globalMatrix(joints[joint])) * inverse
                jointMatrices[joint] = matrix
                return matrix
            }
        }

        static func linear(_ m: simd_double4x4) -> simd_double3x3 {
            simd_double3x3(
                SIMD3(m.columns.0.x, m.columns.0.y, m.columns.0.z),
                SIMD3(m.columns.1.x, m.columns.1.y, m.columns.1.z),
                SIMD3(m.columns.2.x, m.columns.2.y, m.columns.2.z)
            )
        }

        /// Cofactor matrix: the inverse transpose scaled by the determinant,
        /// which stays defined when a scale of zero flattens the mesh.
        static func normalMatrix(_ m: simd_double3x3) -> simd_double3x3 {
            let cofactor = simd_double3x3(columns: (
                simd_cross(m.columns.1, m.columns.2),
                simd_cross(m.columns.2, m.columns.0),
                simd_cross(m.columns.0, m.columns.1)
            ))
            return m.determinant < 0 ? -cofactor : cofactor
        }

        // MARK: Materials

        struct Appearance {
            /// nil when the color depends on data the viewer does not read.
            var hex: String?
            var doubleSided: Bool
            var visible: Bool
        }

        /// A primitive without a material uses the default material, which
        /// is the same as an empty one (glTF 3.9.6).
        static func appearance(_ material: Material?, hasVertexColors: Bool) -> Appearance {
            let material = material ?? Material()
            let specularGlossiness = material.extensions?.specularGlossiness
            let factor = specularGlossiness.map { $0.diffuseFactor ?? [1, 1, 1, 1] } ?? material.pbrMetallicRoughness?.baseColorFactor ?? [1, 1, 1, 1]
            let textured = specularGlossiness.map { $0.diffuseTexture != nil } ?? (material.pbrMetallicRoughness?.baseColorTexture != nil)
            func channel(_ i: Int) -> Double { factor.count > i && factor[i].isFinite ? min(max(factor[i], 0), 1) : 1 }

            let doubleSided = material.doubleSided ?? false
            let alphaMode = material.alphaMode ?? "OPAQUE"
            // Texture and vertex alpha only multiply the factor's alpha, so a
            // factor below the cutoff hides the surface whatever they hold.
            if alphaMode == "MASK", channel(3) < (material.alphaCutoff ?? 0.5) {
                return Appearance(hex: nil, doubleSided: doubleSided, visible: false)
            }
            guard !textured, !hasVertexColors else {
                return Appearance(hex: nil, doubleSided: doubleSided, visible: true)
            }
            func srgbByte(_ linear: Double) -> Int {
                let encoded = linear <= 0.0031308 ? 12.92 * linear : 1.055 * pow(linear, 1 / 2.4) - 0.055
                return Int((encoded * 255).rounded())
            }
            var hex = String(format: "#%02X%02X%02X", srgbByte(channel(0)), srgbByte(channel(1)), srgbByte(channel(2)))
            if alphaMode == "BLEND" {
                hex += String(format: "%02X", Int((channel(3) * 255).rounded()))
            }
            return Appearance(hex: hex, doubleSided: doubleSided, visible: true)
        }

        private mutating func paletteIndex(_ appearance: Appearance) -> UInt8 {
            let key = PaletteKey(hex: appearance.hex, doubleSided: appearance.doubleSided)
            if let existing = paletteIndexByKey[key] { return existing }
            let index: UInt8
            if let hex = appearance.hex {
                if palette.count < maxPaletteCount {
                    index = UInt8(palette.count)
                    palette.append(hex)
                    if appearance.doubleSided { doubleSided.insert(index) }
                } else {
                    index = Self.nearestPaletteIndex(to: hex, in: palette, doubleSided: appearance.doubleSided, doubleSidedIndices: doubleSided)
                        ?? (appearance.doubleSided ? neutralDoubleSidedPaletteIndex : neutralPaletteIndex)
                    if index >= neutralDoubleSidedPaletteIndex, appearance.doubleSided { doubleSided.insert(index) }
                }
            } else {
                index = appearance.doubleSided ? neutralDoubleSidedPaletteIndex : neutralPaletteIndex
                if appearance.doubleSided { doubleSided.insert(index) }
            }
            paletteIndexByKey[key] = index
            return index
        }

        /// Nearest RGBA color among entries with the same sidedness and the
        /// same opacity mode, so overflow never changes which faces are
        /// culled; without such an entry the caller falls back to the opaque
        /// neutral color.
        private static func nearestPaletteIndex(to hex: String, in palette: [String], doubleSided: Bool, doubleSidedIndices: Set<UInt8>) -> UInt8? {
            func rgba(_ s: String) -> SIMD4<Int> {
                let digits = s.dropFirst()
                let v = Int(digits.prefix(6), radix: 16) ?? 0
                let a = digits.count == 8 ? Int(digits.suffix(2), radix: 16) ?? 255 : 255
                return SIMD4(v >> 16 & 0xFF, v >> 8 & 0xFF, v & 0xFF, a)
            }
            let target = rgba(hex)
            var best: UInt8?
            var bestDistance = Int.max
            for (i, candidate) in palette.enumerated()
            where doubleSidedIndices.contains(UInt8(i)) == doubleSided && candidate.count == hex.count {
                let d = rgba(candidate) &- target
                let distance = d.x * d.x + d.y * d.y + d.z * d.z + d.w * d.w
                if distance < bestDistance { best = UInt8(i); bestDistance = distance }
            }
            return best
        }

        private static func unit(_ v: SIMD3<Double>) -> SIMD3<Float> {
            let length = simd_length(v)
            guard length > 0, length.isFinite else { return SIMD3<Float>(0, 0, 1) }
            return SIMD3<Float>(v / length)
        }

        // MARK: Accessors

        /// A validated accessor. Construction checks every element fits its
        /// buffer view; it reads only sparse substitutions, never the bulk.
        private mutating func reader(
            _ index: Int, types: Set<String>, componentTypes: Set<Int>? = nil,
            allowNormalized: Bool = true, count expectedCount: Int? = nil
        ) throws -> AccessorReader {
            if let cached = readers[index] {
                try cached.check(index: index, types: types, componentTypes: componentTypes, allowNormalized: allowNormalized, count: expectedCount)
                return cached
            }
            guard let accessor = document.accessors?[safe: index] else {
                throw FilamentError.malformedMesh("glTF accessor \(index) does not exist.")
            }
            guard accessor.count >= 0 else {
                throw FilamentError.malformedMesh("glTF accessor \(index) has a negative count.")
            }
            guard let componentSize = Self.componentSize[accessor.componentType] else {
                throw FilamentError.malformedMesh("glTF accessor \(index) has unknown component type \(accessor.componentType).")
            }
            guard let componentCount = Self.componentCount[accessor.type] else {
                throw FilamentError.malformedMesh("glTF accessor \(index) has unknown type \(accessor.type).")
            }
            let elementSize = componentSize * componentCount
            var bytes: Data?
            var stride = elementSize
            let offset = accessor.byteOffset ?? 0
            if let viewIndex = accessor.bufferView {
                (bytes, stride) = try view(viewIndex, elementSize: elementSize, accessorIndex: index)
                try Self.checkFits(bytes!, offset: offset, stride: stride, count: accessor.count, elementSize: elementSize, accessorIndex: index)
            }
            var result = AccessorReader(
                bytes: bytes, offset: offset, stride: stride, count: accessor.count,
                componentType: accessor.componentType, componentSize: componentSize, componentCount: componentCount,
                normalized: accessor.normalized ?? false, type: accessor.type
            )
            try result.check(index: index, types: types, componentTypes: componentTypes, allowNormalized: allowNormalized, count: expectedCount)

            if let sparse = accessor.sparse {
                if shouldCancel?() == true { throw FilamentError.cancelled }
                guard sparse.count >= 0, sparse.count <= accessor.count else {
                    throw FilamentError.malformedMesh("glTF sparse accessor \(index) has an invalid count.")
                }
                let (entries, entriesOverflow) = sparseEntries.addingReportingOverflow(sparse.count)
                guard !entriesOverflow, entries <= triangleLimit else {
                    throw FilamentError.meshTooLarge(triangles: entriesOverflow ? Int.max : entries, limit: triangleLimit)
                }
                sparseEntries = entries
                guard let indexSize = Self.componentSize[sparse.indices.componentType], [5121, 5123, 5125].contains(sparse.indices.componentType) else {
                    throw FilamentError.malformedMesh("glTF sparse accessor \(index) has invalid index type.")
                }
                let (indexBytes, _) = try view(sparse.indices.bufferView, elementSize: indexSize, accessorIndex: index)
                let targets = AccessorReader(
                    bytes: indexBytes, offset: sparse.indices.byteOffset ?? 0, stride: indexSize, count: sparse.count,
                    componentType: sparse.indices.componentType, componentSize: indexSize, componentCount: 1, normalized: false, type: "SCALAR"
                )
                try Self.checkFits(indexBytes, offset: targets.offset, stride: indexSize, count: sparse.count, elementSize: indexSize, accessorIndex: index)
                let (valueBytes, _) = try view(sparse.values.bufferView, elementSize: elementSize, accessorIndex: index)
                var values = result
                values.bytes = valueBytes
                values.offset = sparse.values.byteOffset ?? 0
                values.stride = elementSize
                values.count = sparse.count
                try Self.checkFits(valueBytes, offset: values.offset, stride: elementSize, count: sparse.count, elementSize: elementSize, accessorIndex: index)

                let elements = try targets.integers(0..<sparse.count)
                let replacements = try values.values(Array(0..<sparse.count))
                var map: [Int: Int] = [:]
                map.reserveCapacity(sparse.count)
                for (i, element) in elements.enumerated() {
                    guard Int(element) < accessor.count else {
                        throw FilamentError.malformedMesh("glTF sparse accessor \(index) replaces element \(element) of \(accessor.count).")
                    }
                    map[Int(element)] = i
                }
                result.sparse = map
                result.sparseValues = replacements
            }
            readers[index] = result
            return result
        }

        private mutating func view(_ index: Int, elementSize: Int, accessorIndex: Int) throws -> (Data, Int) {
            guard let view = document.bufferViews?[safe: index] else {
                throw FilamentError.malformedMesh("glTF buffer view \(index) does not exist.")
            }
            let buffer = try bufferData(view.buffer)
            let offset = view.byteOffset ?? 0
            guard offset >= 0, view.byteLength >= 0, offset <= buffer.count, view.byteLength <= buffer.count - offset else {
                throw FilamentError.malformedMesh("glTF buffer view \(index) lies outside buffer \(view.buffer).")
            }
            let stride = view.byteStride ?? elementSize
            guard stride >= elementSize else {
                throw FilamentError.malformedMesh("glTF buffer view \(index) has a stride smaller than accessor \(accessorIndex)'s element.")
            }
            let start = buffer.startIndex + offset
            return (buffer[start ..< start + view.byteLength], stride)
        }

        private mutating func bufferData(_ index: Int) throws -> Data {
            if let cached = buffers[index] { return cached }
            guard let buffer = document.buffers?[safe: index] else {
                throw FilamentError.malformedMesh("glTF buffer \(index) does not exist.")
            }
            let data: Data
            if let uri = buffer.uri {
                if uri.hasPrefix("data:") {
                    guard let decoded = Self.decodeDataURI(uri) else {
                        throw FilamentError.malformedMesh("glTF buffer \(index) has an unreadable data URI.")
                    }
                    data = decoded
                } else {
                    guard let resourceLoader else {
                        throw FilamentError.malformedMesh("glTF buffer \(index) is stored in a separate file ('\(uri)'), which cannot be read here.")
                    }
                    guard let path = Self.relativePath(uri) else {
                        throw FilamentError.malformedMesh("glTF buffer \(index) URI '\(uri)' is not a path inside the model's folder.")
                    }
                    do {
                        data = try resourceLoader(path)
                    } catch {
                        let reason = (error as? FilamentError)?.description ?? error.localizedDescription
                        throw FilamentError.malformedMesh("Could not read glTF buffer file '\(path)': \(reason)")
                    }
                }
            } else if index == 0, let binaryChunk {
                data = binaryChunk
            } else {
                throw FilamentError.malformedMesh("glTF buffer \(index) has no data.")
            }
            guard buffer.byteLength >= 0, data.count >= buffer.byteLength else {
                throw FilamentError.malformedMesh("glTF buffer \(index) is shorter than its declared \(buffer.byteLength) bytes.")
            }
            let trimmed = data.prefix(buffer.byteLength)
            buffers[index] = trimmed
            return trimmed
        }

        /// `data:[<media type>][;base64],<data>` (RFC 2397); the data part may
        /// be percent-encoded in either form.
        static func decodeDataURI(_ uri: String) -> Data? {
            guard let comma = uri.firstIndex(of: ",") else { return nil }
            guard let payload = percentDecoded(uri[uri.index(after: comma)...]) else { return nil }
            guard uri[..<comma].hasSuffix(";base64") else { return payload }
            return Data(base64Encoded: payload, options: .ignoreUnknownCharacters)
        }

        /// The file path of a relative URI reference, or nil when it has a
        /// scheme, is absolute, or climbs out of the model's folder.
        static func relativePath(_ uri: String) -> String? {
            let reference = uri.prefix { $0 != "?" && $0 != "#" }
            if reference.hasPrefix("/") { return nil }
            if let colon = reference.firstIndex(of: ":"), !reference[..<colon].contains("/") { return nil }
            guard let bytes = percentDecoded(reference), let path = String(data: bytes, encoding: .utf8), !path.isEmpty else { return nil }
            if path.hasPrefix("/") || path.utf8.split(separator: UInt8(ascii: "/")).contains(where: { $0.elementsEqual("..".utf8) }) {
                return nil
            }
            return path
        }

        private static func percentDecoded(_ text: Substring) -> Data? {
            var out = Data()
            out.reserveCapacity(text.utf8.count)
            var iterator = text.utf8.makeIterator()
            while let byte = iterator.next() {
                guard byte == UInt8(ascii: "%") else {
                    out.append(byte)
                    continue
                }
                guard let high = iterator.next().flatMap(hexValue), let low = iterator.next().flatMap(hexValue) else { return nil }
                out.append(high << 4 | low)
            }
            return out
        }

        private static func hexValue(_ byte: UInt8) -> UInt8? {
            switch byte {
            case UInt8(ascii: "0")...UInt8(ascii: "9"): return byte - UInt8(ascii: "0")
            case UInt8(ascii: "a")...UInt8(ascii: "f"): return byte - UInt8(ascii: "a") + 10
            case UInt8(ascii: "A")...UInt8(ascii: "F"): return byte - UInt8(ascii: "A") + 10
            default: return nil
            }
        }

        static let componentSize: [Int: Int] = [5120: 1, 5121: 1, 5122: 2, 5123: 2, 5125: 4, 5126: 4]
        static let componentCount: [String: Int] = ["SCALAR": 1, "VEC2": 2, "VEC3": 3, "VEC4": 4, "MAT2": 4, "MAT3": 9, "MAT4": 16]

        private static func checkFits(_ bytes: Data, offset: Int, stride: Int, count: Int, elementSize: Int, accessorIndex: Int) throws {
            guard offset >= 0 else {
                throw FilamentError.malformedMesh("glTF accessor \(accessorIndex) has a negative offset.")
            }
            guard count > 0 else { return }
            let (span, spanOverflow) = stride.multipliedReportingOverflow(by: count - 1)
            let (tail, tailOverflow) = offset.addingReportingOverflow(elementSize)
            let (end, endOverflow) = span.addingReportingOverflow(tail)
            guard !spanOverflow, !tailOverflow, !endOverflow, end <= bytes.count else {
                throw FilamentError.malformedMesh("glTF accessor \(accessorIndex) does not fit its buffer view.")
            }
        }
    }

    /// Reads elements of one accessor on demand: from its buffer view (or
    /// zeros when it has none), with sparse substitutions applied.
    private struct AccessorReader {
        var bytes: Data?
        var offset: Int
        var stride: Int
        var count: Int
        let componentType: Int
        let componentSize: Int
        let componentCount: Int
        let normalized: Bool
        let type: String
        var sparse: [Int: Int] = [:]
        var sparseValues: [Double] = []

        func check(index: Int, types: Set<String>, componentTypes: Set<Int>?, allowNormalized: Bool, count expected: Int?) throws {
            guard types.contains(type) else {
                throw FilamentError.malformedMesh("glTF accessor \(index) is \(type), expected \(types.sorted().joined(separator: " or ")).")
            }
            if let componentTypes, !componentTypes.contains(componentType) {
                throw FilamentError.malformedMesh("glTF accessor \(index) has component type \(componentType), which is not valid here.")
            }
            if !allowNormalized, normalized {
                throw FilamentError.malformedMesh("glTF accessor \(index) must not be normalized.")
            }
            if let expected, count < expected {
                throw FilamentError.malformedMesh("glTF accessor \(index) has \(count) elements, expected \(expected).")
            }
        }

        /// Components of `elements`, flattened, with normalization applied.
        func values(_ elements: [Int]) throws -> [Double] {
            var out = [Double](repeating: 0, count: elements.count * componentCount)
            if let bytes {
                bytes.withUnsafeBytes { raw in
                    for (i, element) in elements.enumerated() {
                        let start = offset + element * stride
                        for c in 0..<componentCount {
                            out[i * componentCount + c] = decode(raw, at: start + c * componentSize)
                        }
                    }
                }
            }
            if !sparse.isEmpty {
                for (i, element) in elements.enumerated() {
                    guard let s = sparse[element] else { continue }
                    for c in 0..<componentCount {
                        out[i * componentCount + c] = sparseValues[s * componentCount + c]
                    }
                }
            }
            return out
        }

        func vectors(_ elements: [Int]) throws -> [SIMD3<Double>] {
            let flat = try values(elements)
            return (0..<elements.count).map { SIMD3(flat[$0 * 3], flat[$0 * 3 + 1], flat[$0 * 3 + 2]) }
        }

        func integers(_ range: Range<Int>) throws -> [UInt32] {
            try values(Array(range)).map { UInt32($0) }
        }

        private func decode(_ raw: UnsafeRawBufferPointer, at: Int) -> Double {
            switch componentType {
            case 5120:
                let v = Double(raw.loadUnaligned(fromByteOffset: at, as: Int8.self))
                return normalized ? max(v / 127, -1) : v
            case 5121:
                let v = Double(raw.loadUnaligned(fromByteOffset: at, as: UInt8.self))
                return normalized ? v / 255 : v
            case 5122:
                let v = Double(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: at, as: Int16.self)))
                return normalized ? max(v / 32767, -1) : v
            case 5123:
                let v = Double(UInt16(littleEndian: raw.loadUnaligned(fromByteOffset: at, as: UInt16.self)))
                return normalized ? v / 65535 : v
            case 5125:
                return Double(UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: at, as: UInt32.self)))
            default:
                let bits = UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: at, as: UInt32.self))
                let v = Double(Float(bitPattern: bits))
                return v.isFinite ? v : 0
            }
        }
    }

    // MARK: - JSON schema (only the parts the viewer uses)

    struct Document: Decodable {
        var asset: Asset
        var scene: Int?
        var scenes: [Scene]?
        var nodes: [Node]?
        var meshes: [Mesh]?
        var skins: [Skin]?
        var accessors: [Accessor]?
        var bufferViews: [BufferView]?
        var buffers: [Buffer]?
        var materials: [Material]?
        var extensionsRequired: [String]?
    }

    struct Asset: Decodable {
        var version: String
        var minVersion: String?
    }

    struct Scene: Decodable {
        var nodes: [Int]?
    }

    struct Node: Decodable {
        var children: [Int]?
        var mesh: Int?
        var skin: Int?
        var weights: [Double]?
        var matrix: [Double]?
        var translation: [Double]?
        var rotation: [Double]?
        var scale: [Double]?

        func localMatrix() throws -> simd_double4x4 {
            if let m = matrix {
                guard m.count == 16, m.allSatisfy(\.isFinite) else {
                    throw FilamentError.malformedMesh("glTF node matrix must have 16 finite numbers.")
                }
                return simd_double4x4(columns: (
                    SIMD4(m[0], m[1], m[2], m[3]),
                    SIMD4(m[4], m[5], m[6], m[7]),
                    SIMD4(m[8], m[9], m[10], m[11]),
                    SIMD4(m[12], m[13], m[14], m[15])
                ))
            }
            let t = try vector(translation, count: 3, default: [0, 0, 0], name: "translation")
            let r = try vector(rotation, count: 4, default: [0, 0, 0, 1], name: "rotation")
            let s = try vector(scale, count: 3, default: [1, 1, 1], name: "scale")
            var quaternion = simd_quatd(ix: r[0], iy: r[1], iz: r[2], r: r[3])
            if simd_length(quaternion.vector) > 0 { quaternion = simd_normalize(quaternion) }
            let rotationMatrix = simd_double4x4(quaternion)
            let scaleMatrix = simd_double4x4(diagonal: SIMD4(s[0], s[1], s[2], 1))
            var translationMatrix = matrix_identity_double4x4
            translationMatrix.columns.3 = SIMD4(t[0], t[1], t[2], 1)
            return translationMatrix * rotationMatrix * scaleMatrix
        }

        private func vector(_ values: [Double]?, count: Int, default fallback: [Double], name: String) throws -> [Double] {
            guard let values else { return fallback }
            guard values.count == count, values.allSatisfy(\.isFinite) else {
                throw FilamentError.malformedMesh("glTF node \(name) must have \(count) finite numbers.")
            }
            return values
        }
    }

    struct Mesh: Decodable {
        var primitives: [Primitive]
        var weights: [Double]?
    }

    struct Primitive: Decodable {
        var attributes: [String: Int]
        var indices: Int?
        var material: Int?
        var mode: Int?
        var targets: [[String: Int]]?
    }

    struct Skin: Decodable {
        var inverseBindMatrices: Int?
        var joints: [Int]
    }

    struct Accessor: Decodable {
        var bufferView: Int?
        var byteOffset: Int?
        var componentType: Int
        var normalized: Bool?
        var count: Int
        var type: String
        var sparse: Sparse?
    }

    struct Sparse: Decodable {
        var count: Int
        var indices: SparseIndices
        var values: SparseValues
    }

    struct SparseIndices: Decodable {
        var bufferView: Int
        var byteOffset: Int?
        var componentType: Int
    }

    struct SparseValues: Decodable {
        var bufferView: Int
        var byteOffset: Int?
    }

    struct BufferView: Decodable {
        var buffer: Int
        var byteOffset: Int?
        var byteLength: Int
        var byteStride: Int?
    }

    struct Buffer: Decodable {
        var uri: String?
        var byteLength: Int
    }

    struct Material: Decodable {
        var pbrMetallicRoughness: PBR?
        var alphaMode: String?
        var alphaCutoff: Double?
        var doubleSided: Bool?
        var extensions: MaterialExtensions?
    }

    struct PBR: Decodable {
        var baseColorFactor: [Double]?
        var baseColorTexture: TextureInfo?
    }

    struct TextureInfo: Decodable {
        var index: Int?
    }

    struct MaterialExtensions: Decodable {
        var specularGlossiness: SpecularGlossiness?

        enum CodingKeys: String, CodingKey {
            case specularGlossiness = "KHR_materials_pbrSpecularGlossiness"
        }
    }

    struct SpecularGlossiness: Decodable {
        var diffuseFactor: [Double]?
        var diffuseTexture: TextureInfo?
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
