import Foundation

/// Parses Wavefront OBJ files (positions + face indices only; normals,
/// texture coordinates, materials, and groups are ignored).
public enum OBJParser {
    public static func parse(data: Data, maxTriangles: Int? = nil, shouldCancel: (() -> Bool)? = nil, maxTextBytes: Int? = nil) throws -> TriangleMesh {
        try FilamentError.checkTextSize(data.count, limit: maxTextBytes)

        var positions: [SIMD3<Float>] = []
        var indices: [UInt32] = []
        var triangleCount = 0
        var linePollCounter = 0
        var faceIndices: [UInt32] = []

        try data.withUnsafeBytes { raw in
            var lineStart = 0
            while lineStart < raw.count {
                var lineEnd = lineStart
                while lineEnd < raw.count, !ByteTokenizer.isLineEnd(raw[lineEnd]) { lineEnd += 1 }
                defer { lineStart = lineEnd + 1 }

                linePollCounter += 1
                if linePollCounter & 0xFFFF == 0, let shouldCancel, shouldCancel() {
                    throw FilamentError.cancelled
                }
                var contentEnd = lineStart
                while contentEnd < lineEnd, raw[contentEnd] != UInt8(ascii: "#") { contentEnd += 1 }
                var tokens = ByteTokenizer(raw, from: lineStart, to: contentEnd)
                guard let keyword = tokens.next() else { continue }
                let line = { ByteTokenizer.string(raw[lineStart..<contentEnd]) }

                if ByteTokenizer.equals(keyword, lowercase: "v") {
                    guard let x = tokens.next().flatMap(ByteTokenizer.float),
                          let y = tokens.next().flatMap(ByteTokenizer.float),
                          let z = tokens.next().flatMap(ByteTokenizer.float) else {
                        throw FilamentError.malformedMesh("OBJ 'v' line missing numeric components: \(line())")
                    }
                    positions.append(SIMD3<Float>(x, y, z).finiteOrZero)
                } else if ByteTokenizer.equals(keyword, lowercase: "f") {
                    faceIndices.removeAll(keepingCapacity: true)
                    while let token = tokens.next() {
                        faceIndices.append(try resolvePositionIndex(token: token, vertexCount: positions.count))
                    }
                    guard faceIndices.count >= 3 else {
                        throw FilamentError.malformedMesh("OBJ 'f' line needs at least 3 vertices: \(line())")
                    }
                    triangleCount += faceIndices.count - 2
                    if let maxTriangles, triangleCount > maxTriangles {
                        throw FilamentError.meshTooLarge(triangles: triangleCount, limit: maxTriangles)
                    }
                    for i in 1..<(faceIndices.count - 1) {
                        indices.append(faceIndices[0])
                        indices.append(faceIndices[i])
                        indices.append(faceIndices[i + 1])
                    }
                }
                // vt, vn, g, o, usemtl, mtllib, s, etc. are ignored.
            }
        }

        return TriangleMesh(positions: positions, indices: indices)
    }

    /// Parses a face vertex token of the form `v`, `v/vt`, `v//vn`, or
    /// `v/vt/vn`, returning only the (0-based, resolved) position index.
    /// Negative indices are relative to the current vertex count. `Int(...)`
    /// parsing and the arithmetic below can't trap: `vertexCount` is a
    /// non-negative array count, so `vertexCount + raw + 1` stays well within
    /// `Int`'s range even for `raw == Int.min`.
    private static func resolvePositionIndex(token: ByteTokenizer.Token, vertexCount: Int) throws -> UInt32 {
        let first = token.prefix { $0 != UInt8(ascii: "/") }
        guard let raw = Int(ByteTokenizer.string(first)) else {
            throw FilamentError.malformedMesh("OBJ face token has no vertex index: \(ByteTokenizer.string(token))")
        }
        let oneBasedIndex: Int
        if raw < 0 {
            oneBasedIndex = vertexCount + raw + 1
        } else {
            oneBasedIndex = raw
        }
        guard oneBasedIndex >= 1, oneBasedIndex <= vertexCount else {
            throw FilamentError.malformedMesh("OBJ face vertex index \(raw) out of range (vertex count \(vertexCount)).")
        }
        return UInt32(oneBasedIndex - 1)
    }
}
