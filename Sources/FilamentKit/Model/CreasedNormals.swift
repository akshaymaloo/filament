import simd

/// Per-vertex normals that stay smooth across gently curved surfaces but keep
/// sharp edges sharp, plus the positions/indices they apply to.
struct CreasedNormalMesh {
    /// Source vertex of each output vertex; storing the index instead of a
    /// copied position saves 12 bytes per vertex on large meshes.
    var sourceVertices: [UInt32]
    var normals: [SIMD3<Float>]
    /// Same triangle order as the source mesh, so per-triangle data
    /// (`triangleColorIndices`) still lines up.
    var indices: [UInt32]
}

extension TriangleMesh {
    /// Adjacent faces on curved CAD surfaces rarely differ by more than 20°,
    /// while edges, chamfers and fillet boundaries are usually 30° or more.
    static let defaultCreaseAngle: Float = 25 * .pi / 180

    /// Below this height-to-longest-edge ratio a face is a needle or a
    /// T-junction cap: its plane is set by rounding, not by the surface.
    static let unreliableFaceQuality: Double = 1e-4
    /// Faces at least this well shaped (aspect ratio up to 50) get full weight.
    static let fullWeightFaceQuality: Double = 0.02
    /// Sliver clusters touching more reliable faces than this are not
    /// treated as transparent; real meshes have two or three.
    static let maxBridgedNeighbours = 8

    /// Around each vertex, faces that share a manifold edge (one used by
    /// exactly two reliable faces) whose dihedral angle is below `creaseAngle`
    /// form one smoothing group, and each group becomes one output vertex.
    /// Edges used by three or more reliable faces are treated as sharp, as
    /// are faces that touch only at the vertex. The grouping does not depend
    /// on triangle order.
    ///
    /// A group's normal averages its faces weighted by the face's angle at
    /// the vertex, so long thin faces do not outweigh their neighbours the way
    /// area weighting lets them. That weight falls off with the square of the
    /// face's shape quality below `fullWeightFaceQuality`. A face below
    /// `unreliableFaceQuality` has a direction that is noise: it has no
    /// weight and never creates a crease. Reliable faces on either side of
    /// such slivers join when they are within `creaseAngle` of each other,
    /// and the slivers join the group of the heaviest reliable face they
    /// share an edge with.
    ///
    /// Work and memory are linear in the triangle count. Throws
    /// `FilamentError.cancelled` once `shouldCancel` returns true. Assumes
    /// every index is `< positions.count`.
    func creasedNormalMesh(
        creaseAngle: Float = TriangleMesh.defaultCreaseAngle,
        shouldCancel: (() -> Bool)? = nil
    ) throws -> CreasedNormalMesh {
        let triangles = triangleCount
        let cornerCount = triangles * 3
        guard cornerCount > 0, cornerCount < Int(Int32.max), positions.count < Int(Int32.max) else {
            return CreasedNormalMesh(
                sourceVertices: (0..<UInt32(min(positions.count, Int(UInt32.max)))).map { $0 },
                normals: Array(repeating: SIMD3<Float>(0, 0, 1), count: positions.count),
                indices: indices
            )
        }
        let cosCrease = Double(cos(creaseAngle))
        let checkInterval = 1 << 16

        var directions = [SIMD3<Float>](repeating: .zero, count: triangles)
        var reliable = [Bool](repeating: false, count: triangles)
        var cornerWeights = [Float](repeating: 0, count: cornerCount)
        for t in 0..<triangles {
            if t % checkInterval == 0, shouldCancel?() == true { throw FilamentError.cancelled }
            let p0 = SIMD3<Double>(positions[Int(indices[t * 3])])
            let p1 = SIMD3<Double>(positions[Int(indices[t * 3 + 1])])
            let p2 = SIMD3<Double>(positions[Int(indices[t * 3 + 2])])
            let cross = simd_cross(p1 - p0, p2 - p0)
            let doubleArea = simd_length(cross)
            let longest = max(simd_length_squared(p1 - p0), simd_length_squared(p2 - p1), simd_length_squared(p0 - p2))
            guard doubleArea > 0, doubleArea.isFinite, longest > 0 else { continue }
            let quality = doubleArea / longest
            directions[t] = SIMD3<Float>(cross / doubleArea)
            guard quality >= Self.unreliableFaceQuality else { continue }
            reliable[t] = true
            let shape = min(1, quality / Self.fullWeightFaceQuality)
            let falloff = shape * shape
            cornerWeights[t * 3] = Float(Self.angle(p1 - p0, p2 - p0) * falloff)
            cornerWeights[t * 3 + 1] = Float(Self.angle(p2 - p1, p0 - p1) * falloff)
            cornerWeights[t * 3 + 2] = Float(Self.angle(p0 - p2, p1 - p2) * falloff)
        }

        // Corners grouped by vertex (CSR layout): cornersByVertex[start[v]..<start[v + 1]].
        var start = [Int32](repeating: 0, count: positions.count + 1)
        for corner in 0..<cornerCount { start[Int(indices[corner]) + 1] += 1 }
        for v in 0..<positions.count { start[v + 1] += start[v] }
        var fill = start
        var cornersByVertex = [UInt32](repeating: 0, count: cornerCount)
        for corner in 0..<cornerCount {
            let v = Int(indices[corner])
            cornersByVertex[Int(fill[v])] = UInt32(corner)
            fill[v] += 1
        }
        fill = []

        var outSources: [UInt32] = []
        var outNormals: [SIMD3<Float>] = []
        outSources.reserveCapacity(positions.count)
        outNormals.reserveCapacity(positions.count)
        var outIndices = [UInt32](repeating: 0, count: cornerCount)

        /// Corners (local indices at the current vertex) that use one edge.
        struct EdgeUse {
            var neighbour: UInt32
            var reliableCount: Int32 = 0
            var firstReliable: Int32 = -1
            var secondReliable: Int32 = -1
            var heaviestReliable: Int32 = -1
            var firstUnreliable: Int32 = -1
        }
        var parent: [Int32] = []
        var edges: [EdgeUse] = []
        var edgeIndex: [UInt32: Int32] = [:]
        var attachOfRoot: [Int32] = []
        var neighboursOfRoot: [Int32: [Int32]] = [:]
        var groupOfRoot: [Int32] = []
        var sums: [SIMD3<Float>] = []
        var fallbacks: [SIMD3<Float>] = []

        func find(_ i: Int32) -> Int32 {
            var i = Int(i)
            while parent[i] != Int32(i) {
                parent[i] = parent[Int(parent[i])]
                i = Int(parent[i])
            }
            return Int32(i)
        }

        func union(_ a: Int32, _ b: Int32) {
            let a = find(a), b = find(b)
            if a != b { parent[Int(max(a, b))] = min(a, b) }
        }

        for v in 0..<positions.count {
            if v % checkInterval == 0, shouldCancel?() == true { throw FilamentError.cancelled }
            let corners = cornersByVertex[Int(start[v])..<Int(start[v + 1])]
            let count = corners.count
            guard count > 0 else { continue }
            let first = corners.startIndex
            func face(_ local: Int32) -> Int { Int(corners[first + Int(local)]) / 3 }
            /// Order-independent preference among reliable corners.
            func heavier(_ a: Int32, than b: Int32) -> Bool {
                let wa = cornerWeights[Int(corners[first + Int(a)])], wb = cornerWeights[Int(corners[first + Int(b)])]
                if wa != wb { return wa > wb }
                let da = directions[face(a)], db = directions[face(b)]
                if da != db { return Self.lexicographicallyGreater(da, db) }
                // Same weight and plane: compare the other two corners'
                // positions, which no reordering of the mesh changes.
                let (a1, a2) = otherCorners(a), (b1, b2) = otherCorners(b)
                if a1 != b1 { return Self.lexicographicallyGreater(a1, b1) }
                return Self.lexicographicallyGreater(a2, b2)
            }
            func otherCorners(_ local: Int32) -> (SIMD3<Float>, SIMD3<Float>) {
                let c = Int(corners[first + Int(local)])
                let base = c / 3 * 3
                let p = positions[Int(indices[base + (c - base + 1) % 3])]
                let q = positions[Int(indices[base + (c - base + 2) % 3])]
                return Self.lexicographicallyGreater(p, q) ? (p, q) : (q, p)
            }

            parent.removeAll(keepingCapacity: true)
            parent.append(contentsOf: 0..<Int32(count))
            edges.removeAll(keepingCapacity: true)
            edgeIndex.removeAll(keepingCapacity: true)
            let useDictionary = count > 32

            for (offset, corner) in corners.enumerated() {
                let local = Int32(offset)
                let c = Int(corner)
                let t = c / 3
                let base = t * 3
                for step in 1...2 {
                    let neighbour = indices[base + (c - base + step) % 3]
                    guard Int(neighbour) != v else { continue }
                    var e: Int
                    if useDictionary {
                        e = edgeIndex[neighbour].map(Int.init) ?? -1
                    } else {
                        e = edges.firstIndex(where: { $0.neighbour == neighbour }) ?? -1
                    }
                    if e < 0 {
                        e = edges.count
                        edges.append(EdgeUse(neighbour: neighbour))
                        if useDictionary { edgeIndex[neighbour] = Int32(e) }
                    }
                    if reliable[t] {
                        edges[e].reliableCount += 1
                        if edges[e].firstReliable < 0 {
                            edges[e].firstReliable = local
                        } else if edges[e].secondReliable < 0 {
                            edges[e].secondReliable = local
                        }
                        if edges[e].heaviestReliable < 0 || heavier(local, than: edges[e].heaviestReliable) {
                            edges[e].heaviestReliable = local
                        }
                    } else if edges[e].firstUnreliable < 0 {
                        edges[e].firstUnreliable = local
                    } else {
                        union(local, edges[e].firstUnreliable)
                    }
                }
            }

            for edge in edges where edge.reliableCount == 2 {
                let a = edge.firstReliable, b = edge.secondReliable
                if Double(simd_dot(directions[face(a)], directions[face(b)])) >= cosCrease {
                    union(a, b)
                }
            }

            // An unreliable cluster is transparent: reliable faces on either
            // side of it join when they are within the crease angle of each
            // other. Past `maxBridgedNeighbours` it bridges nothing, which
            // keeps the pairwise test bounded.
            neighboursOfRoot.removeAll(keepingCapacity: true)
            for edge in edges where edge.firstUnreliable >= 0 && edge.reliableCount <= 2 {
                let root = find(edge.firstUnreliable)
                for local in [edge.firstReliable, edge.secondReliable] where local >= 0 {
                    neighboursOfRoot[root, default: []].append(local)
                }
            }
            for neighbours in neighboursOfRoot.values where neighbours.count <= Self.maxBridgedNeighbours {
                for i in neighbours.indices {
                    for j in neighbours.indices where j > i {
                        if Double(simd_dot(directions[face(neighbours[i])], directions[face(neighbours[j])])) >= cosCrease {
                            union(neighbours[i], neighbours[j])
                        }
                    }
                }
            }

            // Each cluster then joins one reliable neighbour, so it can never
            // connect two groups across a sharp edge.
            attachOfRoot.removeAll(keepingCapacity: true)
            attachOfRoot.append(contentsOf: repeatElement(-1, count: count))
            for edge in edges where edge.heaviestReliable >= 0 && edge.firstUnreliable >= 0 {
                let root = Int(find(edge.firstUnreliable))
                if attachOfRoot[root] < 0 || heavier(edge.heaviestReliable, than: attachOfRoot[root]) {
                    attachOfRoot[root] = edge.heaviestReliable
                }
            }
            for root in 0..<count where attachOfRoot[root] >= 0 {
                union(Int32(root), attachOfRoot[root])
            }

            groupOfRoot.removeAll(keepingCapacity: true)
            groupOfRoot.append(contentsOf: repeatElement(-1, count: count))
            sums.removeAll(keepingCapacity: true)
            fallbacks.removeAll(keepingCapacity: true)
            let firstOutput = outNormals.count
            for (offset, corner) in corners.enumerated() {
                let root = Int(find(Int32(offset)))
                var group = Int(groupOfRoot[root])
                if group < 0 {
                    group = sums.count
                    groupOfRoot[root] = Int32(group)
                    sums.append(.zero)
                    fallbacks.append(.zero)
                }
                let c = Int(corner)
                sums[group] += directions[c / 3] * cornerWeights[c]
                fallbacks[group] += directions[c / 3]
                outIndices[c] = UInt32(firstOutput + group)
            }
            for group in 0..<sums.count {
                outSources.append(UInt32(v))
                outNormals.append(Self.unit(sums[group]) ?? Self.unit(fallbacks[group]) ?? SIMD3<Float>(0, 0, 1))
            }
        }

        return CreasedNormalMesh(sourceVertices: outSources, normals: outNormals, indices: outIndices)
    }

    /// Angle between `a` and `b`; `atan2` keeps precision near 0 and π, where
    /// `acos` of a rounded cosine collapses to exactly 0 or π.
    private static func angle(_ a: SIMD3<Double>, _ b: SIMD3<Double>) -> Double {
        atan2(simd_length(simd_cross(a, b)), simd_dot(a, b))
    }

    private static func lexicographicallyGreater(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> Bool {
        if a.x != b.x { return a.x > b.x }
        if a.y != b.y { return a.y > b.y }
        return a.z > b.z
    }

    private static func unit(_ v: SIMD3<Float>) -> SIMD3<Float>? {
        let length = simd_length(v)
        return length > 0 && length.isFinite ? v / length : nil
    }
}
