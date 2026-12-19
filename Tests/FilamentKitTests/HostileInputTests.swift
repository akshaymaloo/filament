import XCTest
@testable import FilamentKit
import FilamentTestSupport

final class HostileInputTests: XCTestCase {
    private func onlyPlate(_ data: Data) throws -> BuildPlate {
        let doc = try ThreeMFLoader().load(data: data)
        return try XCTUnwrap(doc.plates.first)
    }

    // MARK: - Extruder metadata

    func testOutOfRangeExtruderFallsBackToFirstFilament() throws {
        for value in ["-9223372036854775808", "9223372036854775807", "0", "256", "-1"] {
            let plate = try onlyPlate(HostileFixtures.objectWithExtruder(value))
            XCTAssertEqual(plate.mesh.triangleColorIndices, [0], "extruder \(value)")
        }
        XCTAssertEqual(MeshResolver.paletteIndex(forExtruder: .min), 0)
        XCTAssertEqual(MeshResolver.paletteIndex(forExtruder: .max), 0)
        XCTAssertEqual(MeshResolver.paletteIndex(forExtruder: 255), 254)
    }

    func testComponentObjectUsesRootObjectExtruder() throws {
        let plate = try onlyPlate(HostileFixtures.componentObjectWithExtruders(objectExtruder: 3, partExtruder: nil))
        XCTAssertEqual(plate.mesh.triangleColorIndices, [2])
    }

    func testPartExtruderOverridesObjectExtruder() throws {
        let plate = try onlyPlate(HostileFixtures.componentObjectWithExtruders(objectExtruder: 3, partExtruder: 2))
        XCTAssertEqual(plate.mesh.triangleColorIndices, [1])
    }

    func testPartMetadataDoesNotOverwriteObjectExtruder() throws {
        let plate = try onlyPlate(HostileFixtures.meshObjectWithPartMetadata())
        XCTAssertEqual(plate.mesh.triangleColorIndices, [2])
    }

    // MARK: - Plates

    func testDuplicatePlateIdsAreRenumbered() throws {
        let doc = try ThreeMFLoader().load(data: HostileFixtures.duplicatePlateIds())
        XCTAssertEqual(doc.plates.map(\.id), [1, 2, 3])
        XCTAssertEqual(doc.plates.map(\.name), ["Plate 1", "Plate 2", "Plate 3"])
    }
}
