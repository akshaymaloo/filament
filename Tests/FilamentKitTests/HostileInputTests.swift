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

    // MARK: - Component graphs

    func testLongComponentChainResolvesOnSmallStack() async throws {
        let data = HostileFixtures.componentChain(length: 50_000)
        // Cooperative-pool threads have a 512 KB stack, where the old
        // recursive resolver crashed at ~1,300 levels.
        let triangles = try await Task.detached {
            try ThreeMFLoader().load(data: data).plates.first?.mesh.triangleCount
        }.value
        XCTAssertEqual(triangles, 1)
    }

    func testCyclicComponentsStillRejected() throws {
        let model = """
        <?xml version="1.0"?><model unit="millimeter" xmlns="http://schemas.microsoft.com/3dmanufacturing/core/2015/02"><resources>\
        <object id="1" type="model"><components><component objectid="2"/></components></object>\
        <object id="2" type="model"><components><component objectid="1"/></components></object>\
        </resources><build><item objectid="1"/></build></model>
        """
        XCTAssertThrowsError(try ThreeMFLoader().load(data: HostileFixtures.package(model: model))) { error in
            guard case FilamentError.malformedXML = error else { return XCTFail("\(error)") }
        }
    }
}
