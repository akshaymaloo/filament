import Foundation

/// Supported on-disk 3D model formats that `ModelLoader` can dispatch to.
public enum ModelFormat: String, CaseIterable {
    case threeMF = "3mf"
    case stl
    case obj
    case ply
    case gltf
    case glb

    /// Case-insensitive lookup by file extension (leading "." is stripped).
    public init?(fileExtension ext: String) {
        var normalized = ext.lowercased()
        if normalized.hasPrefix(".") {
            normalized.removeFirst()
        }
        guard let match = ModelFormat(rawValue: normalized) else { return nil }
        self = match
    }

    public static var supportedExtensions: [String] {
        allCases.map { $0.rawValue }
    }
}

/// Facade that dispatches loading to the right parser (3MF package, a
/// single-mesh STL/OBJ/PLY file, or a glTF scene) based on file extension,
/// falling back to content sniffing when the extension is missing or
/// unrecognized.
public struct ModelLoader {
    private let options: ThreeMFLoader.Options
    private let threeMFLoader: ThreeMFLoader

    public init(options: ThreeMFLoader.Options = .default) {
        self.options = options
        self.threeMFLoader = ThreeMFLoader(options: options)
    }

    public func load(url: URL) throws -> ModelDocument {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        let format = try ModelFormat(fileExtension: url.pathExtension) ?? sniffFormat(data: data)
        let name = url.deletingPathExtension().lastPathComponent
        let directory = url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        return try load(data: data, format: format, name: name) { relativePath in
            // The parser rejects "..", but a symlink can still point outside.
            let file = directory.appendingPathComponent(relativePath).resolvingSymlinksInPath().standardizedFileURL
            guard file.path.hasPrefix(directory.path + "/") else {
                throw FilamentError.malformedMesh("glTF buffer '\(relativePath)' is outside the model's folder.")
            }
            return try Data(contentsOf: file, options: .mappedIfSafe)
        }
    }

    /// In-memory variant used by tests/validate: parses `data` as `format`
    /// and wraps the result in a `ModelDocument`. For `.threeMF`, `name` is
    /// ignored (the document supplies its own plate names/metadata).
    /// `resourceLoader` reads files a `.gltf` references by relative path.
    public func load(data: Data, format: ModelFormat, name: String, resourceLoader: GLTFParser.ResourceLoader? = nil) throws -> ModelDocument {
        switch format {
        case .threeMF:
            return try threeMFLoader.load(data: data)
        case .gltf, .glb:
            var result = GLTFParser.Result(mesh: TriangleMesh(), palette: [])
            if options.parseMesh {
                result = try GLTFParser.parse(
                    data: data,
                    resourceLoader: resourceLoader,
                    maxTriangles: options.maxTriangles,
                    shouldCancel: options.shouldCancel,
                    maxTextBytes: options.maxTextMeshBytes
                )
            }
            let plate = BuildPlate(
                id: 1, name: name, thumbnail: nil, mesh: result.mesh, stats: nil,
                palette: result.palette, doubleSidedPaletteIndices: result.doubleSidedPaletteIndices
            )
            return ModelDocument(unit: .millimeter, plates: [plate], packageThumbnail: nil)
        case .stl, .obj, .ply:
            let mesh: TriangleMesh
            if options.parseMesh {
                mesh = try parseMesh(data: data, format: format)
            } else {
                mesh = TriangleMesh()
            }
            let plate = BuildPlate(id: 1, name: name, thumbnail: nil, mesh: mesh, stats: nil)
            return ModelDocument(unit: .millimeter, plates: [plate], packageThumbnail: nil)
        }
    }

    /// Mesh and glTF files carry no embedded thumbnail; 3MF packages may.
    public func extractPrimaryThumbnail(url: URL) throws -> Data? {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        let format = try ModelFormat(fileExtension: url.pathExtension) ?? sniffFormat(data: data)
        switch format {
        case .threeMF:
            return try threeMFLoader.extractPrimaryThumbnail(data: data)
        case .stl, .obj, .ply, .gltf, .glb:
            return nil
        }
    }

    private func parseMesh(data: Data, format: ModelFormat) throws -> TriangleMesh {
        switch format {
        case .stl:
            return try STLParser.parse(data: data, maxTriangles: options.maxTriangles, shouldCancel: options.shouldCancel, maxTextBytes: options.maxTextMeshBytes)
        case .obj:
            return try OBJParser.parse(data: data, maxTriangles: options.maxTriangles, shouldCancel: options.shouldCancel, maxTextBytes: options.maxTextMeshBytes)
        case .ply:
            return try PLYParser.parse(data: data, maxTriangles: options.maxTriangles, shouldCancel: options.shouldCancel, maxTextBytes: options.maxTextMeshBytes)
        case .threeMF, .gltf, .glb:
            // Unreachable: callers only route here for the mesh-only formats.
            return TriangleMesh()
        }
    }

    /// Best-effort content sniffing when the file extension is missing or
    /// unrecognized: 3MF packages are ZIP archives, GLB files start with
    /// "glTF", a glTF JSON file is an object with an "asset", PLY files declare
    /// themselves with a "ply" magic line, STL files are sniffed with
    /// `STLParser.looksLikeSTL` (binary or ascii), and OBJ files are plain
    /// text containing `v `/`f ` directives.
    private func sniffFormat(data: Data) throws -> ModelFormat {
        if data.count >= 4 {
            let signature = data.prefix(4)
            if signature.elementsEqual([0x50, 0x4B, 0x03, 0x04]) {
                return .threeMF
            }
        }
        if GLTFParser.looksLikeGLB(data: data) {
            return .glb
        }
        if looksLikeGLTFJSON(data: data) {
            return .gltf
        }
        if let prefix = String(data: data.prefix(3), encoding: .utf8), prefix.lowercased() == "ply" {
            return .ply
        }
        // OBJ before STL: the lenient binary-STL heuristics (e.g. body size a
        // multiple of 50) could otherwise claim an extensionless OBJ text file.
        // ASCII STL never has lines starting with "v " or "f ".
        if let text = String(data: data, encoding: .utf8) {
            let hasVertexLine = text.split(whereSeparator: \.isNewline).contains { line in
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                return trimmed.hasPrefix("v ") || trimmed.hasPrefix("f ")
            }
            if hasVertexLine {
                return .obj
            }
        }
        if STLParser.looksLikeSTL(data: data) {
            return .stl
        }
        throw FilamentError.malformedMesh("Unable to determine model format from file content.")
    }

    /// The `"asset"` key may come after large embedded buffers, so the whole
    /// file is searched.
    private func looksLikeGLTFJSON(data: Data) -> Bool {
        guard let first = data.first(where: { ![0x20, 0x09, 0x0A, 0x0D].contains($0) }), first == UInt8(ascii: "{") else {
            return false
        }
        return data.range(of: Data("\"asset\"".utf8)) != nil
    }
}
