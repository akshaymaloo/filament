import XCTest
import simd
@testable import FilamentKit

private struct Creased {
    var positions: [SIMD3<Float>]
    var normals: [SIMD3<Float>]
    var indices: [UInt32]
}

private func creased(_ mesh: TriangleMesh, creaseAngle: Float = TriangleMesh.defaultCreaseAngle) -> Creased {
    let result = try! mesh.creasedNormalMesh(creaseAngle: creaseAngle)
    return Creased(positions: result.sourceVertices.map { mesh.positions[Int($0)] }, normals: result.normals, indices: result.indices)
}

final class CreasedNormalsTests: XCTestCase {
    private func cube() -> TriangleMesh {
        let p: [SIMD3<Float>] = [
            [0, 0, 0], [1, 0, 0], [1, 1, 0], [0, 1, 0],
            [0, 0, 1], [1, 0, 1], [1, 1, 1], [0, 1, 1],
        ]
        let i: [UInt32] = [
            0, 2, 1, 0, 3, 2, // -z
            4, 5, 6, 4, 6, 7, // +z
            0, 1, 5, 0, 5, 4, // -y
            3, 7, 6, 3, 6, 2, // +y
            0, 4, 7, 0, 7, 3, // -x
            1, 2, 6, 1, 6, 5, // +x
        ]
        return TriangleMesh(positions: p, indices: i)
    }

    private func assertValid(_ result: Creased, triangles: Int, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(result.positions.count, result.normals.count, file: file, line: line)
        XCTAssertEqual(result.indices.count, triangles * 3, file: file, line: line)
        XCTAssertTrue(result.indices.allSatisfy { Int($0) < result.positions.count }, file: file, line: line)
        for n in result.normals {
            XCTAssertEqual(simd_length(n), 1, accuracy: 1e-5, file: file, line: line)
        }
    }

    private func degrees(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> Float {
        acos(min(1, max(-1, simd_dot(simd_normalize(a), simd_normalize(b))))) * 180 / .pi
    }

    private func outputVertices(at position: SIMD3<Float>, in result: Creased) -> Int {
        result.positions.filter { $0 == position }.count
    }

    func testCubeCornersGetOneVertexPerFace() {
        let mesh = cube()
        let result = creased(mesh)
        assertValid(result, triangles: mesh.triangleCount)
        XCTAssertEqual(result.positions.count, 24)

        for t in 0..<mesh.triangleCount {
            let a = result.positions[Int(result.indices[t * 3])]
            let b = result.positions[Int(result.indices[t * 3 + 1])]
            let c = result.positions[Int(result.indices[t * 3 + 2])]
            let face = simd_normalize(simd_cross(b - a, c - a))
            for k in 0..<3 {
                let n = result.normals[Int(result.indices[t * 3 + k])]
                XCTAssertEqual(simd_dot(n, face), 1, accuracy: 1e-5)
            }
        }
    }

    func testFinelyTessellatedCylinderStaysSmooth() {
        let segments = 32
        var positions: [SIMD3<Float>] = []
        for s in 0..<segments {
            let a = Float(s) / Float(segments) * 2 * .pi
            positions.append([cos(a), sin(a), 0])
            positions.append([cos(a), sin(a), 1])
        }
        var indices: [UInt32] = []
        for s in 0..<segments {
            let b0 = UInt32(s * 2), t0 = b0 + 1
            let b1 = UInt32(((s + 1) % segments) * 2), t1 = b1 + 1
            indices += [b0, b1, t1, b0, t1, t0]
        }
        let mesh = TriangleMesh(positions: positions, indices: indices)
        let result = creased(mesh)
        assertValid(result, triangles: mesh.triangleCount)
        XCTAssertEqual(result.positions.count, positions.count)
        for (p, n) in zip(result.positions, result.normals) {
            let radial = simd_normalize(SIMD3<Float>(p.x, p.y, 0))
            XCTAssertGreaterThan(simd_dot(n, radial), 0.99)
        }
    }

    func testDegenerateTriangleJoinsItsNeighbourInEitherOrder() {
        // The real face is tilted, so its normal differs from the +Z fallback.
        let positions: [SIMD3<Float>] = [[0, 0, 0], [1, 0, 0], [0, 1, 1]]
        let face = simd_normalize(simd_cross(positions[1] - positions[0], positions[2] - positions[0]))
        for indices: [UInt32] in [[0, 1, 2, 0, 1, 1], [0, 1, 1, 0, 1, 2]] {
            let result = creased(TriangleMesh(positions: positions, indices: indices))
            assertValid(result, triangles: 2)
            XCTAssertEqual(result.positions.count, 3, "\(indices)")
            for n in result.normals { XCTAssertLessThan(degrees(n, face), 0.01) }
        }
    }

    func testVertexSplitsOnlyAlongSharpEdges() {
        // Three faces fan around the origin; neighbours meet at 19.8° and
        // 21.9°, but the first and last differ by 40.6°. No edge is sharp,
        // so the origin must stay one vertex.
        let rim: [SIMD3<Float>] = [[1, 0, -0.36], [0, 1, 0], [-1, -2, 0], [1, 0, 0.36]]
        let mesh = TriangleMesh(positions: [[0, 0, 0]] + rim, indices: [0, 1, 2, 0, 2, 3, 0, 3, 4])
        let result = creased(mesh)
        assertValid(result, triangles: 3)
        XCTAssertEqual(outputVertices(at: [0, 0, 0], in: result), 1)
    }

    private func cornerNormals(_ result: Creased) -> [SIMD3<Float>] {
        result.indices.map { result.normals[Int($0)] }
    }

    func testResultDoesNotDependOnTriangleOrder() {
        var positions: [SIMD3<Float>] = [[0, 0, 0], [1, 0, 0], [0, 1, 0], [0, 0.94, 0.34], [0, 0.77, 0.64]]
        var indices: [UInt32] = [0, 1, 2, 0, 3, 1, 0, 4, 1]
        let o = UInt32(positions.count)
        positions += [[10, 0, 0], [10, -1, 0], [11, 0, 0], [11, 0, 0.00001], [10, 0, 1]]
        indices += [o, o + 1, o + 2, o, o + 2, o + 3, o, o + 3, o + 4]
        let segments = 12
        let c = UInt32(positions.count)
        for k in 0..<segments {
            let a = Float(k) / Float(segments) * 2 * .pi
            positions += [[20 + cos(a), sin(a), 0], [20 + cos(a), sin(a), 1]]
        }
        for k in 0..<segments {
            let b0 = c + UInt32(k * 2), b1 = c + UInt32(((k + 1) % segments) * 2)
            indices += [b0, b1, b1 + 1, b0, b1 + 1, b0 + 1]
            indices += [c + 1, b0 + 1, b1 + 1]
        }
        let mesh = TriangleMesh(positions: positions, indices: indices)
        let expected = cornerNormals(creased(mesh))

        let count = mesh.triangleCount
        var shuffled = mesh
        shuffled.indices = (0..<count).reversed().flatMap { t in
            [mesh.indices[t * 3 + 1], mesh.indices[t * 3 + 2], mesh.indices[t * 3]]
        }
        let normals = cornerNormals(creased(shuffled))
        for t in 0..<count {
            let source = count - 1 - t
            for k in 0..<3 {
                XCTAssertEqual(degrees(normals[t * 3 + k], expected[source * 3 + (k + 1) % 3]), 0, accuracy: 0.1, "triangle \(source)")
            }
        }
        XCTAssertEqual(creased(mesh).positions.count, creased(shuffled).positions.count)
    }

    func testEdgeSharedByThreeFacesIsSharp() {
        let mesh = TriangleMesh(
            positions: [[0, 0, 0], [1, 0, 0], [0, 1, 0], [0, 0.94, 0.34], [0, 0.77, 0.64]],
            indices: [0, 3, 1, 0, 4, 1, 0, 1, 2]
        )
        XCTAssertEqual(outputVertices(at: [0, 0, 0], in: creased(mesh)), 3)
    }

    func testHighValenceVerticesStaySmoothOrSplitPerFace() {
        let blades = 2000
        // A flat disc: every face around the hub is coplanar.
        var disc: [SIMD3<Float>] = [[0, 0, 0]]
        var discIndices: [UInt32] = []
        for b in 0..<blades {
            let a = Float(b) / Float(blades) * 2 * .pi
            disc.append([cos(a), sin(a), 0])
            discIndices += [0, UInt32(b + 1), UInt32((b + 1) % blades + 1)]
        }
        let flat = creased(TriangleMesh(positions: disc, indices: discIndices))
        assertValid(flat, triangles: blades)
        XCTAssertEqual(outputVertices(at: [0, 0, 0], in: flat), 1)

        // Separate blades that each stand at their own angle around the hub.
        var spikes: [SIMD3<Float>] = [[0, 0, 0]]
        var spikeIndices: [UInt32] = []
        for b in 0..<blades {
            let a = Float(b) / Float(blades) * 2 * .pi
            let base = UInt32(spikes.count)
            spikes.append([cos(a), sin(a), 0])
            spikes.append([0, 0, 1])
            spikeIndices += [0, base, base + 1]
        }
        let sharp = creased(TriangleMesh(positions: spikes, indices: spikeIndices))
        assertValid(sharp, triangles: blades)
        XCTAssertEqual(outputVertices(at: [0, 0, 0], in: sharp), blades)
    }

    func testSmallCreaseAngleSplitsGentleCurve() {
        let mesh = TriangleMesh(
            positions: [[0, 0, 0], [1, 0, 0], [0, 1, 0], [1, 1, 0.2]],
            indices: [0, 1, 2, 1, 3, 2]
        )
        XCTAssertEqual(creased(mesh).positions.count, 4)
        XCTAssertEqual(creased(mesh, creaseAngle: 1 * .pi / 180).positions.count, 6)
    }

    func testSliverDoesNotOutweighNeighbour() {
        // Vertex 0 joins a face tilted 10° and, across their shared edge to
        // (10, 0, 0), a flat sliver with ten times its area; with area
        // weighting the sliver would win.
        let tilt: Float = 10 * .pi / 180
        let mesh = TriangleMesh(
            positions: [[0, 0, 0], [10, 0, 0], [0, 10 * cos(tilt), 10 * sin(tilt)], [1000, -1, 0]],
            indices: [0, 1, 2, 0, 3, 1]
        )
        let result = creased(mesh)
        assertValid(result, triangles: 2)
        XCTAssertEqual(outputVertices(at: [0, 0, 0], in: result), 1)
        let big = SIMD3<Float>(0, -sin(tilt), cos(tilt))
        XCTAssertLessThan(degrees(result.normals[Int(result.indices[0])], big), 2)
    }

    func testCapSliverDoesNotTiltNeighbour() {
        // The cap's vertex 0 sits almost on the line through its other two
        // vertices, so its angle there is nearly 180°. Its plane is tilted 20°.
        let e: Float = 1e-3
        let tilt: Float = 20 * .pi / 180
        let offset = SIMD3<Float>(0, -e * cos(tilt), -e * sin(tilt))
        let q = SIMD3<Float>(1, 0, 0) + offset
        let mesh = TriangleMesh(
            positions: [[0, 0, 0], q, [0, 1, 0], SIMD3<Float>(-1, 0, 0) + offset],
            indices: [0, 1, 2, 0, 3, 1]
        )
        let result = creased(mesh)
        assertValid(result, triangles: 2)
        let main = simd_normalize(simd_cross(q, SIMD3<Float>(0, 1, 0)))
        XCTAssertLessThan(degrees(result.normals[Int(result.indices[0])], main), 1)
    }

    func testNeedleTrianglesAreWeightedByTheirTinyAngles() {
        // Two needles share the edge from the origin to (1, 0, 0) and meet at
        // 10°. At the origin their angles are 2e-4 and 8e-4 rad, so the wider
        // one must dominate; equal weights would give the 5° bisector.
        let tilt: Float = 10 * .pi / 180
        let mesh = TriangleMesh(
            positions: [[0, 0, 0], [1, 0, 0], [1, 0.0002, 0], [1, -0.0008 * cos(tilt), -0.0008 * sin(tilt)]],
            indices: [0, 1, 2, 0, 3, 1]
        )
        let result = creased(mesh)
        assertValid(result, triangles: 2)
        XCTAssertEqual(outputVertices(at: [0, 0, 0], in: result), 1)
        let wide = SIMD3<Float>(0, -sin(tilt), cos(tilt))
        XCTAssertLessThan(degrees(result.normals[Int(result.indices[0])], wide), 0.3)
    }

    func testUnreliableCapAddsNoWeight() {
        let tilt: Float = 20 * .pi / 180
        let mesh = TriangleMesh(
            positions: [[0, 0, 0], [1, 0, 0], [1, 0.001, 0], [-1, -0.0002 * cos(tilt), -0.0002 * sin(tilt)]],
            indices: [0, 1, 2, 0, 3, 1]
        )
        let result = creased(mesh)
        assertValid(result, triangles: 2)
        XCTAssertLessThan(degrees(result.normals[Int(result.indices[0])], [0, 0, 1]), 0.1)
    }

    func testCancellation() {
        XCTAssertThrowsError(try cube().creasedNormalMesh(shouldCancel: { true })) { error in
            XCTAssertTrue(LoadFailureMessage.isCancellation(error))
        }
    }

    #if canImport(SceneKit)
    func testSceneBuildingCanBeCancelled() {
        let plate = BuildPlate(id: 1, name: "c", thumbnail: nil, mesh: cube(), stats: nil)
        XCTAssertThrowsError(try plate.makeScene(shouldCancel: { true })) { error in
            XCTAssertTrue(LoadFailureMessage.isCancellation(error))
        }
        XCTAssertNoThrow(try plate.makeScene(shouldCancel: { false }))
    }
    #endif

    func testNeedleAlongSharpEdgeDoesNotSmoothIt() {
        // Around the origin: a +Z face, a needle, then a -Y face. The needle
        // shares an edge with each, and those two faces meet at 90°.
        let mesh = TriangleMesh(
            positions: [[0, 0, 0], [0, -1, 0], [1, 0, 0], [1, 0, 0.00001], [0, 0, 1]],
            indices: [0, 1, 2, 0, 2, 3, 0, 3, 4]
        )
        let result = creased(mesh)
        assertValid(result, triangles: 3)
        XCTAssertEqual(outputVertices(at: [0, 0, 0], in: result), 2)
    }

    func testSliverBetweenSmoothFacesDoesNotSplitThem() {
        // Faces A and B meet at about 10° but touch only through a sliver.
        let mesh = TriangleMesh(
            positions: [[0, 0, 0], [1, -1, 0], [1, 0, 0], [1, 0.00001, 0.000002], [0, 1, 0.17]],
            indices: [0, 1, 2, 0, 2, 3, 0, 3, 4]
        )
        let result = creased(mesh)
        assertValid(result, triangles: 3)
        XCTAssertEqual(outputVertices(at: [0, 0, 0], in: result), 1)
    }

    func testSliverAttachmentDoesNotDependOnOrderWhenNeighboursTie() {
        // Faces 0 and 1 at the origin have equal weight and the same plane,
        // but only face 0 is smooth with face 4.
        let positions: [SIMD3<Float>] = [[0, 0, 0], [1, 0, 0], [0, 1, 0], [0, 2, 0], [1, -1, 0], [2, 0, 0.00001], [-1, 0, 0.36]]
        let forward = TriangleMesh(positions: positions, indices: [0, 1, 2, 0, 1, 3, 0, 1, 4, 0, 1, 5, 0, 2, 6])
        let swapped = TriangleMesh(positions: positions, indices: [0, 1, 3, 0, 1, 2, 0, 1, 4, 0, 1, 5, 0, 2, 6])
        let a = creased(forward), b = creased(swapped)
        XCTAssertEqual(degrees(a.normals[Int(a.indices[9])], b.normals[Int(b.indices[9])]), 0, accuracy: 0.1)
    }
}
