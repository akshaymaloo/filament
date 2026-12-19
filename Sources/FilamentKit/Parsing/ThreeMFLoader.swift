import Foundation

/// Loads `.3mf` packages (OPC/ZIP archives) into a `ModelDocument`.
public struct ThreeMFLoader {
    public struct Options {
        public var parseMesh: Bool
        public var parsePlates: Bool
        public var maxModelPartBytes: Int
        public var maxThumbnailBytes: Int
        /// Per-load cap on total triangles across every resolved build item
        /// (a single part under budget can still balloon after resolution,
        /// e.g. many build items referencing the same heavy object). `nil`
        /// means unlimited. Also enforced incrementally while scanning each
        /// model part, so an oversized single part fails fast without
        /// finishing the parse.
        public var maxTriangles: Int?
        /// Polled periodically (not on every element) during XML scanning,
        /// STL/OBJ/PLY parsing, and build-item resolution; return `true` to
        /// abort the load with `FilamentError.cancelled`.
        public var shouldCancel: (() -> Bool)?
        /// Cap on the sum of every extracted (uncompressed) ZIP entry across
        /// the whole load, guarding against a zip bomb assembled from many
        /// small-looking entries (or one entry with a lying header). Charged
        /// against the *declared* size before allocation.
        public var maxTotalUncompressedBytes: Int
        /// Per-entry cap applied to metadata/config/rels reads
        /// (`_rels/.rels`, `Metadata/model_settings.config`,
        /// `Metadata/project_settings.config`, `Metadata/plate_N.json`),
        /// which previously had no size limit at all.
        public var maxMetadataBytes: Int
        /// Cap on the size of a text mesh file (ASCII STL, OBJ, ASCII PLY),
        /// checked before tokenizing. `nil` means unlimited. Not used for 3MF.
        public var maxTextMeshBytes: Int?

        public init(
            parseMesh: Bool = true,
            parsePlates: Bool = true,
            maxModelPartBytes: Int = 500 * 1024 * 1024,
            maxThumbnailBytes: Int = 20 * 1024 * 1024,
            maxTriangles: Int? = nil,
            shouldCancel: (() -> Bool)? = nil,
            maxTotalUncompressedBytes: Int = 1024 * 1024 * 1024,
            maxMetadataBytes: Int = 64 * 1024 * 1024,
            maxTextMeshBytes: Int? = nil
        ) {
            self.parseMesh = parseMesh
            self.parsePlates = parsePlates
            self.maxModelPartBytes = maxModelPartBytes
            self.maxThumbnailBytes = maxThumbnailBytes
            self.maxTriangles = maxTriangles
            self.shouldCancel = shouldCancel
            self.maxTotalUncompressedBytes = maxTotalUncompressedBytes
            self.maxMetadataBytes = maxMetadataBytes
            self.maxTextMeshBytes = maxTextMeshBytes
        }

        public static var `default`: Options { Options() }
        public static var thumbnailOnly: Options { Options(parseMesh: false) }
    }

    private let options: Options

    public init(options: Options = .default) {
        self.options = options
    }

    public func load(url: URL) throws -> ModelDocument {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        return try load(data: data)
    }

    public func load(data: Data) throws -> ModelDocument {
        let budget = ExtractionBudget(limit: options.maxTotalUncompressedBytes)
        let zip = try ZipArchive(data: data, budget: budget)

        let modelPath = try resolveModelPartPath(in: zip)
        guard let modelData = try zip.dataCaseInsensitive(for: modelPath, sizeLimit: options.maxModelPartBytes) else {
            throw FilamentError.missingModelPart
        }

        let model = try ModelXMLParser.parse(data: modelData, parseMesh: options.parseMesh, maxTriangles: options.maxTriangles, shouldCancel: options.shouldCancel)

        var plateAssignments: [BambuPlateAssignment] = []
        var objectExtruder: [Int: Int] = [:]
        var partExtruder: [Int: [Int: Int]] = [:]
        if options.parsePlates, let settingsData = try zip.dataCaseInsensitive(for: "Metadata/model_settings.config", sizeLimit: options.maxMetadataBytes) {
            if let parsed = try? BambuModelSettingsParser.parse(data: settingsData) {
                plateAssignments = parsed.plates
                objectExtruder = parsed.objectExtruder
                partExtruder = parsed.partExtruder
            }
        }

        // Production Extension packages keep object geometry in separate
        // model parts, referenced from `<component p:path="...">`. Lazily
        // parse and cache those external parts as the resolver requests them.
        // Missing parts are cached too: a component graph can reference one
        // up to `MeshResolver.maxComponentVisits` times.
        let entries = EntryIndex(zip: zip)
        var partCache: [String: [Int: ObjectDefinition]] = [:]
        let provider: MeshResolver.PartProvider = { partPath in
            guard let partPath else { return model.objects } // root part
            if let cached = partCache[partPath] { return cached }
            guard let partData = try entries.data(for: partPath, sizeLimit: options.maxModelPartBytes) else {
                partCache[partPath] = [:]
                return [:]
            }
            let parsed = try ModelXMLParser.parse(data: partData, parseMesh: options.parseMesh, maxTriangles: options.maxTriangles, shouldCancel: options.shouldCancel)
            partCache[partPath] = parsed.objects
            return parsed.objects
        }
        let resolvedItems = try MeshResolver.resolveBuildItems(buildItems: model.buildItems, provider: provider, objectExtruder: objectExtruder, partExtruder: partExtruder, maxTriangles: options.maxTriangles, shouldCancel: options.shouldCancel)

        let packageThumbnail = try loadPackageThumbnail(zip: zip)

        var projectColors: [String]? = nil
        var projectTypes: [String]? = nil
        if let projectData = try zip.dataCaseInsensitive(for: "Metadata/project_settings.config", sizeLimit: options.maxMetadataBytes) {
            let parsed = BambuPlateStatsParser.parseProjectSettings(data: projectData)
            projectColors = parsed.colors
            projectTypes = parsed.types
        }
        let palette = projectColors ?? []

        let plates: [BuildPlate]
        if !plateAssignments.isEmpty {
            plates = try buildBambuPlates(
                assignments: plateAssignments,
                resolvedItems: resolvedItems,
                entries: entries,
                projectColors: projectColors,
                projectTypes: projectTypes,
                palette: palette
            )
        } else {
            plates = [try buildImplicitPlate(resolvedItems: resolvedItems, zip: zip, packageThumbnail: packageThumbnail, palette: palette)]
        }

        return ModelDocument(unit: model.unit, plates: plates.sorted { $0.id < $1.id }, packageThumbnail: packageThumbnail)
    }

    // MARK: - Thumbnails

    public func extractPrimaryThumbnail(url: URL) throws -> Data? {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        return try extractPrimaryThumbnail(data: data)
    }

    public func extractPrimaryThumbnail(data: Data) throws -> Data? {
        let budget = ExtractionBudget(limit: options.maxTotalUncompressedBytes)
        let zip = try ZipArchive(data: data, budget: budget)
        let candidates = [
            "Metadata/plate_1.png",
            "Metadata/thumbnail.png",
            "Metadata/top_1.png",
            "thumbnail/thumbnail.png",
            "3D/Metadata/thumbnail.png"
        ]
        for candidate in candidates {
            if let data = try zip.dataCaseInsensitive(for: candidate, sizeLimit: options.maxThumbnailBytes) {
                return data
            }
        }
        return nil
    }

    // MARK: - Internals

    /// Case-insensitive entry lookup with the lowercased path table built
    /// once, for lookups repeated per plate or per external part.
    struct EntryIndex {
        let zip: ZipArchive
        private let pathByLowercased: [String: String]

        init(zip: ZipArchive) {
            self.zip = zip
            var index: [String: String] = [:]
            for path in zip.entryPaths where index[path.lowercased()] == nil {
                index[path.lowercased()] = path
            }
            pathByLowercased = index
        }

        func data(for path: String, sizeLimit: Int) throws -> Data? {
            if let data = try zip.data(for: path, sizeLimit: sizeLimit) { return data }
            guard let match = pathByLowercased[path.lowercased()] else { return nil }
            return try zip.data(for: match, sizeLimit: sizeLimit)
        }
    }

    private func resolveModelPartPath(in zip: ZipArchive) throws -> String {
        if let relsData = try zip.data(for: "_rels/.rels", sizeLimit: options.maxMetadataBytes),
           let rels = try? OPCRelationships.parse(data: relsData),
           let modelPath = rels.modelPartPath {
            return modelPath
        }
        let fallbacks = ["3D/3dmodel.model", "3D/3DModel.model", "3d/3dmodel.model"]
        for fallback in fallbacks {
            let lower = fallback.lowercased()
            if zip.entryPaths.contains(where: { $0.lowercased() == lower }) {
                return fallback
            }
        }
        throw FilamentError.missingModelPart
    }

    private func loadPackageThumbnail(zip: ZipArchive) throws -> Data? {
        if let relsData = try zip.data(for: "_rels/.rels", sizeLimit: options.maxMetadataBytes),
           let rels = try? OPCRelationships.parse(data: relsData),
           let thumbPath = rels.thumbnailPartPath {
            if let data = try zip.dataCaseInsensitive(for: thumbPath, sizeLimit: options.maxThumbnailBytes) {
                return data
            }
        }
        return try zip.dataCaseInsensitive(for: "Metadata/thumbnail.png", sizeLimit: options.maxThumbnailBytes)
    }

    private func buildImplicitPlate(resolvedItems: [(objectId: Int, mesh: TriangleMesh)], zip: ZipArchive, packageThumbnail: Data?, palette: [String]) throws -> BuildPlate {
        var mesh = TriangleMesh()
        for item in resolvedItems {
            try mesh.append(item.mesh)
        }
        mesh = Self.finalizeMesh(mesh, hasPalette: !palette.isEmpty)
        let thumbnail = try zip.dataCaseInsensitive(for: "Metadata/plate_1.png", sizeLimit: options.maxThumbnailBytes) ?? packageThumbnail
        var stats: PlateStats? = nil
        if let statsData = try zip.dataCaseInsensitive(for: "Metadata/plate_1.json", sizeLimit: options.maxMetadataBytes) {
            stats = BambuPlateStatsParser.parseStats(json: statsData, colors: nil, types: nil)
        }
        return BuildPlate(id: 1, name: "Plate 1", thumbnail: thumbnail, mesh: mesh, stats: stats, palette: palette)
    }

    private func buildBambuPlates(
        assignments: [BambuPlateAssignment],
        resolvedItems: [(objectId: Int, mesh: TriangleMesh)],
        entries: EntryIndex,
        projectColors: [String]?,
        projectTypes: [String]?,
        palette: [String]
    ) throws -> [BuildPlate] {
        var meshByObjectId: [Int: TriangleMesh] = [:]
        for item in resolvedItems {
            try meshByObjectId[item.objectId, default: TriangleMesh()].append(item.mesh)
        }

        // Plates copy resolved geometry, so a config listing one object on
        // many plates could multiply it past every resolution budget.
        let triangleLimit = options.maxTriangles ?? MeshResolver.absoluteTriangleCeiling
        var plateTriangles = 0
        var pollCounter = 0
        var plates: [BuildPlate] = []
        for assignment in assignments {
            var mesh = TriangleMesh()
            for objectId in assignment.objectIds {
                pollCounter += 1
                if pollCounter & 0xFF == 0, let shouldCancel = options.shouldCancel, shouldCancel() {
                    throw FilamentError.cancelled
                }
                guard let objMesh = meshByObjectId[objectId] else { continue }
                plateTriangles += objMesh.triangleCount
                guard plateTriangles <= triangleLimit else {
                    throw FilamentError.meshTooLarge(triangles: plateTriangles, limit: triangleLimit)
                }
                try mesh.append(objMesh)
            }
            mesh = Self.finalizeMesh(mesh, hasPalette: !palette.isEmpty)

            let thumbnail = try entries.data(for: "Metadata/plate_\(assignment.id).png", sizeLimit: options.maxThumbnailBytes)

            var stats: PlateStats? = nil
            if let statsData = try entries.data(for: "Metadata/plate_\(assignment.id).json", sizeLimit: options.maxMetadataBytes) {
                stats = BambuPlateStatsParser.parseStats(json: statsData, colors: projectColors, types: projectTypes)
            }

            plates.append(BuildPlate(id: assignment.id, name: assignment.name, thumbnail: thumbnail, mesh: mesh, stats: stats, palette: palette))
        }
        return plates
    }

    /// Clears `triangleColorIndices` back to `nil` (uncolored) when there is no
    /// real color information: no filament palette *and* every triangle's
    /// resolved index is the default `0` (i.e. no `paint_color` overrides and
    /// no non-default base extruder were involved). This keeps plain/non-Bambu
    /// packages rendering as a single neutral material, unchanged from before.
    private static func finalizeMesh(_ mesh: TriangleMesh, hasPalette: Bool) -> TriangleMesh {
        guard let colorIndices = mesh.triangleColorIndices else { return mesh }
        guard hasPalette || !colorIndices.allSatisfy({ $0 == 0 }) else {
            var uncolored = mesh
            uncolored.triangleColorIndices = nil
            return uncolored
        }
        return mesh
    }
}
