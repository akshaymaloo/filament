import Foundation
import simd

/// Resolves the 3MF object/component graph into world-space meshes.
///
/// The 3MF Production Extension allows `<component>` elements to reference
/// objects defined in a completely separate model part (a different zip
/// entry), via the `p:path` attribute. Resolution therefore has to track
/// *which part* an object id is being looked up in, not just the id itself.
enum MeshResolver {
    /// Supplies the object table for a given model part. `partPath == nil`
    /// means the root model part; otherwise it is a normalized (no leading
    /// `/`) zip entry path to an external model part.
    typealias PartProvider = (_ partPath: String?) throws -> [Int: ObjectDefinition]

    /// Hard ceilings applied even when the caller sets no `maxTriangles`, so
    /// a tiny malicious package can't expand into an out-of-memory crash.
    static let absoluteTriangleCeiling = 50_000_000
    static let maxComponentVisits = 1_000_000

    /// Per-load resolution state shared across every build item.
    struct ResolutionContext {
        var visiting = Set<String>()
        var visitedNodes = 0
        var resolvedTriangles = 0
        let triangleLimit: Int
        let shouldCancel: (() -> Bool)?

        init(triangleLimit: Int, shouldCancel: (() -> Bool)?) {
            self.triangleLimit = triangleLimit
            self.shouldCancel = shouldCancel
        }
    }

    /// Strips a single leading `/` from a Production Extension `p:path`
    /// value, turning the package-root-absolute path into a plain zip entry
    /// path (e.g. `/3D/Objects/object_25.model` -> `3D/Objects/object_25.model`).
    static func normalizePartPath(_ path: String) -> String {
        path.hasPrefix("/") ? String(path.dropFirst()) : path
    }

    /// An object with components whose children are still being visited.
    private struct Frame {
        let key: String
        let partPath: String?
        let transform: Matrix4
        let extruder: Int
        let partExtruders: [Int: Int]
        let components: [(objectId: Int, transform: Matrix4, path: String?)]
        var next = 0
    }

    /// Resolves the mesh for a single object within `partPath`, composing
    /// component transforms and following cross-part component references.
    /// `accumulated` is the transform to apply to this object's own vertex
    /// data (already including everything above it, e.g. the build item
    /// transform). `extruder` is the 1-based extruder inherited from the
    /// build item's root object; `partExtruders` (non-empty only for the
    /// root object) overrides it per direct component object id.
    ///
    /// The traversal uses an explicit stack: a long acyclic component chain
    /// would otherwise overflow the small stacks of Quick Look and
    /// cooperative-pool threads.
    static func resolveMesh(
        provider: PartProvider,
        partPath: String?,
        objectId: Int,
        accumulated: Matrix4,
        extruder: Int,
        partExtruders: [Int: Int] = [:],
        context: inout ResolutionContext
    ) throws -> TriangleMesh {
        var combined = TriangleMesh()
        var stack: [Frame] = []

        // A small file can describe an exponentially large mesh through a
        // component DAG (A = 10x B, B = 10x C, ...); the cycle guard alone
        // doesn't stop that, so bound both the node visits and the triangles
        // produced, and poll cancellation as we go.
        func visit(partPath: String?, objectId: Int, transform: Matrix4, extruder: Int, partExtruders: [Int: Int]) throws {
            context.visitedNodes += 1
            guard context.visitedNodes <= Self.maxComponentVisits else {
                throw FilamentError.malformedXML("component graph expands to more than \(Self.maxComponentVisits) object references")
            }
            if context.visitedNodes & 0xFFF == 0, let shouldCancel = context.shouldCancel, shouldCancel() {
                throw FilamentError.cancelled
            }

            // The cycle-guard key must include the part, since the same object
            // id can legitimately exist independently in different parts.
            let key = "\(partPath ?? "")#\(objectId)"
            guard !context.visiting.contains(key) else {
                throw FilamentError.malformedXML("cyclic component reference involving object \(objectId) in part \(partPath ?? "<root>")")
            }

            // A missing referenced object degrades gracefully to no geometry.
            guard let definition = try provider(partPath)[objectId] else { return }

            switch definition {
            case .excluded:
                // "support"/"other" objects are excluded from the rendered
                // mesh, triangle count, and dimensions (but Bambu plate
                // assignment referencing this object id still works).
                return
            case .mesh(let mesh, let paintStates):
                guard !mesh.isEmpty else { return }
                context.resolvedTriangles += mesh.triangleCount
                guard context.resolvedTriangles <= context.triangleLimit else {
                    throw FilamentError.meshTooLarge(triangles: context.resolvedTriangles, limit: context.triangleLimit)
                }
                // Finite transforms can still compose or apply to ±inf.
                let transformed = mesh.positions.map { transform.apply(to: $0).finiteOrZero }
                // Per-triangle palette index: a painted triangle (paintState >= 1)
                // uses its own decoded extruder; otherwise it falls back to the
                // inherited extruder (default 1, i.e. palette index 0).
                let colorIndices: [UInt8] = (0..<mesh.triangleCount).map { i in
                    let paintState = i < paintStates.count ? paintStates[i] : 0
                    return Self.paletteIndex(forExtruder: paintState >= 1 ? paintState : extruder)
                }
                try combined.append(TriangleMesh(positions: transformed, indices: mesh.indices, triangleColorIndices: colorIndices))
            case .components(let components):
                context.visiting.insert(key)
                stack.append(Frame(key: key, partPath: partPath, transform: transform, extruder: extruder,
                                   partExtruders: partExtruders, components: components))
            }
        }

        try visit(partPath: partPath, objectId: objectId, transform: accumulated, extruder: extruder, partExtruders: partExtruders)
        while let top = stack.last {
            guard top.next < top.components.count else {
                context.visiting.remove(top.key)
                stack.removeLast()
                continue
            }
            let component = top.components[top.next]
            stack[stack.count - 1].next += 1
            // An explicit p:path switches lookup to that external part;
            // otherwise the component stays within the current part.
            try visit(
                partPath: component.path.map(Self.normalizePartPath) ?? top.partPath,
                objectId: component.objectId,
                transform: component.transform.compose(top.transform),
                extruder: top.partExtruders[component.objectId] ?? top.extruder,
                partExtruders: [:]
            )
        }
        return combined
    }

    /// Maps a 1-based extruder to a palette index; anything outside 1...255
    /// falls back to palette index 0.
    static func paletteIndex(forExtruder extruder: Int) -> UInt8 {
        (1...255).contains(extruder) ? UInt8(extruder - 1) : 0
    }

    /// Resolves every top-level build item, returning `(rootObjectId, mesh)` pairs
    /// in build-item order. `rootObjectId` is the item's own `objectid`, which is
    /// what Bambu plate metadata (`model_instance/@object_id`) refers to. Build
    /// items always start resolution in the root model part. `objectExtruder`
    /// maps a build item's object id -> 1-based base extruder, and
    /// `partExtruder` its per-part overrides, both from `model_settings.config`
    /// (default 1 when an object is absent from the map). Those ids live in
    /// the root part's id space, so they're applied to the build item's own
    /// object and its direct components only, then inherited downward.
    static func resolveBuildItems(
        buildItems: [BuildItem],
        provider: PartProvider,
        objectExtruder: [Int: Int] = [:],
        partExtruder: [Int: [Int: Int]] = [:],
        maxTriangles: Int? = nil,
        shouldCancel: (() -> Bool)? = nil
    ) throws -> [(objectId: Int, mesh: TriangleMesh)] {
        var results: [(objectId: Int, mesh: TriangleMesh)] = []
        var context = ResolutionContext(
            triangleLimit: maxTriangles ?? Self.absoluteTriangleCeiling,
            shouldCancel: shouldCancel
        )
        for item in buildItems {
            if let shouldCancel, shouldCancel() {
                throw FilamentError.cancelled
            }
            context.visiting.removeAll(keepingCapacity: true)
            let mesh = try resolveMesh(
                provider: provider,
                partPath: nil,
                objectId: item.objectId,
                accumulated: item.transform,
                extruder: objectExtruder[item.objectId] ?? 1,
                partExtruders: partExtruder[item.objectId] ?? [:],
                context: &context
            )
            results.append((objectId: item.objectId, mesh: mesh))
        }
        return results
    }
}
