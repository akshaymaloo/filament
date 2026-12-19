import Foundation

/// Small adversarial inputs (crafted metadata, amplification, non-finite
/// values, odd line endings) used by the robustness tests and
/// `filament-validate`.
public enum HostileFixtures {
    static let relsXML = """
    <?xml version="1.0" encoding="UTF-8"?>
    <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
      <Relationship Id="rel-1" Type="http://schemas.microsoft.com/3dmanufacturing/2013/01/3dmodel" Target="/3D/3dmodel.model"/>
    </Relationships>
    """

    static let triangleObject = """
    <mesh><vertices><vertex x="0" y="0" z="0"/><vertex x="1" y="0" z="0"/><vertex x="0" y="1" z="0"/></vertices>\
    <triangles><triangle v1="0" v2="1" v3="2"/></triangles></mesh>
    """

    static func modelXML(resources: String, build: String, extraNamespaces: String = "") -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <model unit="millimeter" xmlns="http://schemas.microsoft.com/3dmanufacturing/core/2015/02" \
        xmlns:p="http://schemas.microsoft.com/3dmanufacturing/production/2015/06"\(extraNamespaces)>
        <resources>\(resources)</resources>
        <build>\(build)</build>
        </model>
        """
    }

    /// Packs a root model part plus optional `model_settings.config`, a
    /// three-colour `project_settings.config` palette, and extra entries.
    public static func package(model: String, modelSettings: String? = nil, palette: Bool = false, extraEntries: [(String, Data)] = []) -> Data {
        var writer = ZipWriter()
        writer.addEntry(path: "_rels/.rels", data: Data(relsXML.utf8), method: .deflate)
        writer.addEntry(path: "3D/3dmodel.model", data: Data(model.utf8), method: .deflate)
        if let modelSettings {
            writer.addEntry(path: "Metadata/model_settings.config", data: Data(modelSettings.utf8), method: .deflate)
        }
        if palette {
            let project = ##"{"filament_colour":["#FF0000","#00FF00","#0000FF"]}"##
            writer.addEntry(path: "Metadata/project_settings.config", data: Data(project.utf8), method: .deflate)
        }
        for (path, data) in extraEntries {
            writer.addEntry(path: path, data: data, method: .deflate)
        }
        return writer.finalize()
    }

    // MARK: - Extruder metadata

    /// One triangle object whose base extruder is `extruder` (as text, so
    /// out-of-range and overflowing values can be expressed).
    public static func objectWithExtruder(_ extruder: String) -> Data {
        let model = modelXML(resources: "<object id=\"1\" type=\"model\">\(triangleObject)</object>", build: "<item objectid=\"1\"/>")
        let settings = """
        <config><object id="1"><metadata key="extruder" value="\(extruder)"/></object></config>
        """
        return package(model: model, modelSettings: settings, palette: true)
    }

    /// Bambu-style layout: root object 2 is a component pointing into an
    /// external part whose object id is 1. `model_settings.config` gives
    /// object 2 extruder `objectExtruder` and, when `partExtruder` is set,
    /// its part 1 that extruder. A decoy top-level object 1 with extruder 2
    /// must not be applied to the external leaf.
    public static func componentObjectWithExtruders(objectExtruder: Int, partExtruder: Int?) -> Data {
        let root = modelXML(
            resources: "<object id=\"2\" type=\"model\"><components><component p:path=\"/3D/Objects/object_1.model\" objectid=\"1\"/></components></object>",
            build: "<item objectid=\"2\"/>"
        )
        let part = modelXML(resources: "<object id=\"1\" type=\"model\">\(triangleObject)</object>", build: "")
        let partBlock = partExtruder.map {
            "<part id=\"1\" subtype=\"normal_part\"><metadata key=\"extruder\" value=\"\($0)\"/></part>"
        } ?? ""
        let settings = """
        <config>
          <object id="2"><metadata key="extruder" value="\(objectExtruder)"/>\(partBlock)</object>
          <object id="1"><metadata key="extruder" value="2"/></object>
          <plate><metadata key="plater_id" value="1"/><model_instance><metadata key="object_id" value="2"/></model_instance></plate>
        </config>
        """
        return package(model: root, modelSettings: settings, palette: true, extraEntries: [
            ("3D/Objects/object_1.model", Data(part.utf8))
        ])
    }

    /// A mesh object whose `<part>` entry (listed after the object's own
    /// extruder) names a different extruder; the part must not override
    /// the object's base extruder.
    public static func meshObjectWithPartMetadata() -> Data {
        let model = modelXML(resources: "<object id=\"1\" type=\"model\">\(triangleObject)</object>", build: "<item objectid=\"1\"/>")
        let settings = """
        <config><object id="1"><metadata key="extruder" value="3"/>\
        <part id="7" subtype="normal_part"><metadata key="extruder" value="2"/></part></object></config>
        """
        return package(model: model, modelSettings: settings, palette: true)
    }

    // MARK: - Plates

    /// Three plates that all claim `plater_id` 1.
    public static func duplicatePlateIds() -> Data {
        let model = modelXML(resources: "<object id=\"1\" type=\"model\">\(triangleObject)</object>", build: "<item objectid=\"1\"/>")
        let plate = "<plate><metadata key=\"plater_id\" value=\"1\"/><model_instance><metadata key=\"object_id\" value=\"1\"/></model_instance></plate>"
        return package(model: model, modelSettings: "<config>\(plate)\(plate)\(plate)</config>")
    }

    // MARK: - Component graphs

    /// An acyclic chain: object `length` -> `length - 1` -> ... -> 1, where
    /// object 1 is a single triangle.
    public static func componentChain(length: Int) -> Data {
        var resources = "<object id=\"1\" type=\"model\">\(triangleObject)</object>"
        for id in 2...max(2, length) {
            resources += "<object id=\"\(id)\" type=\"model\"><components><component objectid=\"\(id - 1)\"/></components></object>"
        }
        return package(model: modelXML(resources: resources, build: "<item objectid=\"\(max(2, length))\"/>"))
    }

    // MARK: - Amplification

    /// A strip of `triangles` disjoint triangles as one mesh object.
    static func stripObject(id: Int, triangles: Int) -> String {
        var vertices = "", tris = ""
        for i in 0..<triangles {
            vertices += "<vertex x=\"\(i)\" y=\"0\" z=\"0\"/><vertex x=\"\(i)\" y=\"1\" z=\"0\"/><vertex x=\"\(i)\" y=\"0\" z=\"1\"/>"
            tris += "<triangle v1=\"\(3 * i)\" v2=\"\(3 * i + 1)\" v3=\"\(3 * i + 2)\"/>"
        }
        return "<object id=\"\(id)\" type=\"model\"><mesh><vertices>\(vertices)</vertices><triangles>\(tris)</triangles></mesh></object>"
    }

    /// One `triangles`-triangle object listed `instances` times on each of
    /// `plates` plates in `model_settings.config`.
    public static func plateAmplification(triangles: Int, instances: Int, plates: Int = 1) -> Data {
        let model = modelXML(resources: stripObject(id: 1, triangles: triangles), build: "<item objectid=\"1\"/>")
        let instance = "<model_instance><metadata key=\"object_id\" value=\"1\"/></model_instance>"
        let repeated = String(repeating: instance, count: instances)
        var settings = "<config>"
        for plate in 1...plates {
            settings += "<plate><metadata key=\"plater_id\" value=\"\(plate)\"/>\(repeated)</plate>"
        }
        settings += "</config>"
        return package(model: model, modelSettings: settings)
    }

    /// An object with `vertices` vertices but one triangle, instanced
    /// `instances` times through components.
    public static func vertexAmplification(vertices: Int, instances: Int) -> Data {
        let leaf = "<object id=\"1\" type=\"model\"><mesh><vertices>"
            + String(repeating: "<vertex x=\"0\" y=\"0\" z=\"0\"/>", count: max(3, vertices - 2))
            + "<vertex x=\"1\" y=\"0\" z=\"0\"/><vertex x=\"0\" y=\"1\" z=\"0\"/>"
            + "</vertices><triangles><triangle v1=\"0\" v2=\"\(max(3, vertices - 2))\" v3=\"\(max(3, vertices - 2) + 1)\"/></triangles></mesh></object>"
        let parent = "<object id=\"2\" type=\"model\"><components>"
            + String(repeating: "<component objectid=\"1\"/>", count: instances)
            + "</components></object>"
        return package(model: modelXML(resources: leaf + parent, build: "<item objectid=\"2\"/>"))
    }

    /// Padding entries make every uncached lookup of the missing part scan a
    /// long entry list.
    public static func missingExternalPart(references: Int, paddingEntries: Int) -> Data {
        let missing = String(repeating: "<component p:path=\"/3D/Objects/missing.model\" objectid=\"1\"/>", count: references)
        let resources = "<object id=\"1\" type=\"model\">\(triangleObject)</object>"
            + "<object id=\"2\" type=\"model\"><components><component objectid=\"1\"/>\(missing)</components></object>"
        let settings = "<config><plate><metadata key=\"plater_id\" value=\"1\"/><model_instance><metadata key=\"object_id\" value=\"2\"/></model_instance></plate></config>"
        var extra: [(String, Data)] = (0..<paddingEntries).map { ("Padding/entry_\($0).bin", Data()) }
        extra.append(("metadata/PLATE_1.PNG", TinyPNGFixture.data))
        return package(model: modelXML(resources: resources, build: "<item objectid=\"2\"/>"), modelSettings: settings, extraEntries: extra)
    }

    public static func itemWithTransform(_ transform: String) -> Data {
        let model = modelXML(resources: "<object id=\"1\" type=\"model\">\(triangleObject)</object>",
                             build: "<item objectid=\"1\" transform=\"\(transform)\"/>")
        return package(model: model)
    }

    /// Two components whose finite scales multiply past `Float.greatestFiniteMagnitude`.
    public static func overflowingComposedTransform() -> Data {
        let resources = "<object id=\"1\" type=\"model\">\(triangleObject)</object>"
            + "<object id=\"2\" type=\"model\"><components><component objectid=\"1\" transform=\"1e30 0 0 0 1 0 0 0 1 0 0 0\"/></components></object>"
        return package(model: modelXML(resources: resources, build: "<item objectid=\"2\" transform=\"1e30 0 0 0 1 0 0 0 1 0 0 0\"/>"))
    }

    public static let nonFiniteASCIISTL = Data("""
    solid x
    facet normal 0 0 0
    outer loop
    vertex 0 0 0
    vertex 1 0 0
    vertex nan 1 inf
    endloop
    endfacet
    endsolid x

    """.utf8)

    public static var nonFiniteBinarySTL: Data {
        var data = Data(count: 80)
        data.append(contentsOf: [1, 0, 0, 0])
        data.append(contentsOf: [UInt8](repeating: 0, count: 12))
        for value in [Float.nan, .infinity, -.infinity, 1, 0, 0, 0, 1, 0] {
            withUnsafeBytes(of: value.bitPattern.littleEndian) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: [0, 0])
        return data
    }

    public static let nonFiniteOBJ = Data("v nan inf -inf\nv 1 0 0\nv 0 1 0\nf 1 2 3\n".utf8)

    /// `1e39` is a finite double that overflows `Float`.
    public static let nonFinitePLY = Data("""
    ply
    format ascii 1.0
    element vertex 3
    property double x
    property double y
    property double z
    element face 1
    property list uchar int vertex_indices
    end_header
    1e39 nan 0
    1 0 0
    0 1 0
    3 0 1 2

    """.utf8)

    /// Elements without properties consume no body bytes, so their
    /// declared counts are free to the attacker.
    public static var plyEmptyElements: Data {
        Data(("ply\nformat ascii 1.0\n" + String(repeating: "element junk 50000000\n", count: 400) + "end_header\n").utf8)
    }

    public static var plyCountsExceedBody: Data {
        Data("ply\nformat binary_little_endian 1.0\nelement junk 40000000\nproperty uchar a\nend_header\n\u{1}\u{2}".utf8)
    }

    /// Converts LF line endings to CRLF up to and including the `end_header`
    /// line when `headerOnly` is set (binary PLY bodies must stay intact).
    public static func crlf(_ data: Data, headerOnly: Bool = false) -> Data {
        var bytes = [UInt8](data)
        var tail: [UInt8] = []
        if headerOnly, let range = data.range(of: Data("end_header\n".utf8)) {
            tail = Array(bytes[range.upperBound...])
            bytes = Array(bytes[..<range.upperBound])
        }
        var out: [UInt8] = []
        for byte in bytes {
            if byte == 0x0A { out.append(0x0D) }
            out.append(byte)
        }
        return Data(out + tail)
    }
}
