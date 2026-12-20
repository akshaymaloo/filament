import Foundation

/// One `<plate>` block parsed from `Metadata/model_settings.config`.
struct BambuPlateAssignment {
    let id: Int
    let name: String
    /// Build-item object ids (`model_instance/metadata[@key="object_id"]`) assigned to this plate.
    let objectIds: [Int]
}

/// Result of parsing `Metadata/model_settings.config`.
struct BambuModelSettings {
    let plates: [BambuPlateAssignment]
    /// Maps object id -> 1-based base extruder, from top-level
    /// `<object id="N"><metadata key="extruder" value="E"/></object>` blocks.
    /// Objects absent from this map default to extruder 1.
    let objectExtruder: [Int: Int]
    /// Maps object id -> part id -> 1-based extruder, from
    /// `<object id="N"><part id="P"><metadata key="extruder" .../></part></object>`.
    /// A part id is the `objectid` of one of the object's direct components.
    var partExtruder: [Int: [Int: Int]] = [:]

    /// Extruder numbers outside this range can't index a palette and are ignored.
    static let validExtruders = 1...255
}

/// Parses Bambu/Orca `Metadata/model_settings.config` (an XML `<config>` document).
enum BambuModelSettingsParser {
    static func parse(data: Data) throws -> BambuModelSettings {
        let delegate = ModelSettingsXMLParser()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.shouldProcessNamespaces = false
        guard parser.parse() else {
            let message = parser.parserError.map { "\($0)" } ?? "unknown XML parse failure"
            throw FilamentError.malformedXML(message)
        }
        return BambuModelSettings(plates: delegate.plates, objectExtruder: delegate.objectExtruder, partExtruder: delegate.partExtruder)
    }
}

private final class ModelSettingsXMLParser: NSObject, XMLParserDelegate {
    var plates: [BambuPlateAssignment] = []
    var objectExtruder: [Int: Int] = [:]
    var partExtruder: [Int: [Int: Int]] = [:]
    private var usedPlateIds = Set<Int>()
    private var maxPlateId = Int.min

    private var inPlate = false
    private var inModelInstance = false
    private var platerId: Int?
    private var platerName: String = ""
    private var objectIds: [Int] = []
    private var seenObjectIds = Set<Int>()

    // Top-level `<object id="N">` blocks (siblings of `<plate>`) carry
    // per-object metadata such as the base extruder.
    private var inObject = false
    private var currentObjectId: Int?
    private var currentPartId: Int?
    private var partDepth = 0

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        switch elementName {
        case "plate":
            inPlate = true
            platerId = nil
            platerName = ""
            objectIds = []
            seenObjectIds = []
        case "part":
            partDepth += 1
            if inObject, partDepth == 1, let idString = attributeDict["id"] {
                currentPartId = Int(idString)
            }
        case "object":
            guard let idString = attributeDict["id"], let id = Int(idString) else { return }
            inObject = true
            currentObjectId = id
        case "model_instance":
            inModelInstance = true
        case "metadata":
            guard let key = attributeDict["key"] else { return }
            let value = attributeDict["value"] ?? ""
            if inPlate {
                if inModelInstance {
                    if key == "object_id", let id = Int(value), seenObjectIds.insert(id).inserted {
                        objectIds.append(id)
                    }
                } else {
                    if key == "plater_id", let id = Int(value) {
                        platerId = id
                    } else if key == "plater_name" {
                        platerName = value
                    }
                }
            } else if inObject, let objectId = currentObjectId, key == "extruder",
                      let extruder = Int(value), BambuModelSettings.validExtruders.contains(extruder) {
                if partDepth == 0 {
                    objectExtruder[objectId] = extruder
                } else if partDepth == 1, let partId = currentPartId {
                    partExtruder[objectId, default: [:]][partId] = extruder
                }
            }
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        switch elementName {
        case "model_instance":
            inModelInstance = false
        case "part":
            partDepth = max(0, partDepth - 1)
            if partDepth == 0 { currentPartId = nil }
        case "plate":
            // Plate ids are the app's identity for plate switching, so a
            // repeated `plater_id` gets the next unused id instead.
            if var id = platerId, !(usedPlateIds.contains(id) && maxPlateId == .max) {
                if usedPlateIds.contains(id) {
                    id = maxPlateId + 1
                }
                usedPlateIds.insert(id)
                maxPlateId = max(maxPlateId, id)
                let name = platerName.trimmingCharacters(in: .whitespaces).isEmpty ? "Plate \(id)" : platerName
                plates.append(BambuPlateAssignment(id: id, name: name, objectIds: objectIds))
            }
            inPlate = false
        case "object":
            inObject = false
            currentObjectId = nil
        default:
            break
        }
    }
}
