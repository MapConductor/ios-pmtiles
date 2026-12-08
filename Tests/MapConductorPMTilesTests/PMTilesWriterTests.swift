import Foundation
import XCTest
@testable import MapConductorPMTiles

final class PMTilesWriterTests: XCTestCase {
    private var folder: URL!

    private let world = PMTilesWriter.Bounds(west: -180, south: -85, east: 180, north: 85)

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("pmtiles-writer-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    func testWhatIsWrittenReadsBack() throws {
        let file = folder.appendingPathComponent("out.pmtiles")
        let writer = try PMTilesWriter(output: file, tileType: .png, tileCompression: .none)
        // Out of order, and from more than one zoom.
        try writer.addTile(z: 1, x: 1, y: 0, bytes: Data([4]))
        try writer.addTile(z: 0, x: 0, y: 0, bytes: Data([0]))
        try writer.addTile(z: 1, x: 0, y: 1, bytes: Data([2, 2]))
        let header = try writer.finish(minZoom: 0, maxZoom: 1, bounds: world, metadata: #"{"name":"test"}"#)
        XCTAssertEqual(header.tileType, .png)

        let archive = try PMTilesArchive.open(file.path)
        defer { archive.close() }
        XCTAssertEqual(archive.header, header)
        XCTAssertEqual(try archive.getTile(z: 0, x: 0, y: 0), Data([0]))
        XCTAssertEqual(try archive.getTile(z: 1, x: 0, y: 1), Data([2, 2]))
        XCTAssertEqual(try archive.getTile(z: 1, x: 1, y: 0), Data([4]))
        XCTAssertNil(try archive.getTile(z: 1, x: 0, y: 0))
        XCTAssertEqual(try archive.metadata(), #"{"name":"test"}"#)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: folder.appendingPathComponent("out.pmtiles.tiles.tmp").path),
            "the scratch file is gone"
        )
    }

    func testIdenticalTilesAreStoredOnceAndConsecutiveOnesBecomeARun() throws {
        let file = folder.appendingPathComponent("sea.pmtiles")
        let writer = try PMTilesWriter(output: file, tileType: .png, tileCompression: .none)
        let sea = Data(repeating: 7, count: 100)
        for x in 0..<4 { for y in 0..<4 { try writer.addTile(z: 2, x: x, y: y, bytes: sea) } }
        let header = try writer.finish(minZoom: 2, maxZoom: 2, bounds: world)
        XCTAssertEqual(header.addressedTilesCount, 16)
        XCTAssertEqual(header.tileEntriesCount, 1) // one run covers the zoom
        XCTAssertEqual(header.tileContentsCount, 1)
        XCTAssertEqual(header.tileDataLength, 100)
        let archive = try PMTilesArchive.open(file.path)
        defer { archive.close() }
        for x in 0..<4 { for y in 0..<4 { XCTAssertEqual(try archive.getTile(z: 2, x: x, y: y), sea) } }
    }

    func testManyEntriesSpillIntoLeafDirectories() throws {
        let file = folder.appendingPathComponent("big.pmtiles")
        let writer = try PMTilesWriter(output: file, tileType: .png, tileCompression: .none)
        // Distinct contents, so nothing folds into runs.
        let z = 8
        var count: UInt32 = 0
        for x in 0..<256 {
            for y in 0..<128 {
                try writer.addTile(z: z, x: x, y: y, bytes: bytes(of: count))
                count += 1
            }
        }
        let header = try writer.finish(minZoom: z, maxZoom: z, bounds: world)
        XCTAssertGreaterThan(header.leafDirectoryLength, 0, "leaves were written")
        XCTAssertLessThanOrEqual(header.rootDirectoryOffset + header.rootDirectoryLength, 16_384, "the root fits the first 16 KiB")
        let archive = try PMTilesArchive.open(file.path)
        defer { archive.close() }
        var expected: UInt32 = 0
        for x in 0..<256 {
            for y in 0..<128 {
                XCTAssertEqual(try archive.getTile(z: z, x: x, y: y), bytes(of: expected), "\(z)/\(x)/\(y)")
                expected += 1
            }
        }
        XCTAssertNil(try archive.getTile(z: z, x: 0, y: 200))
    }

    func testAbortLeavesNothingBehind() throws {
        let file = folder.appendingPathComponent("gone.pmtiles")
        let writer = try PMTilesWriter(output: file, tileType: .png, tileCompression: .none)
        try writer.addTile(z: 0, x: 0, y: 0, bytes: Data([1]))
        writer.abort()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
    }

    func testTilesCoveringAnAreaIncludeItsEdges() {
        let tokyo = PMTilesWriter.Bounds(west: 139.70, south: 35.65, east: 139.80, north: 35.70)
        let tiles = PMTilesExtract.tilesCovering(tokyo, minZoom: 14, maxZoom: 14)
        // Tokyo Station's z14 tile is inside.
        XCTAssertTrue(tiles.contains(PMTilesExtract.Tile(z: 14, x: 14552, y: 6451)))
        XCTAssertEqual(PMTilesExtract.tilesCovering(tokyo, minZoom: 0, maxZoom: 0).count, 1)
    }

    /**
     An area of the fixture copied out tile for tile. Runs when
     `PMTILES_FIXTURE` names a directory holding `school.pmtiles`, like
     PMTilesArchiveTests.
     */
    func testAnExtractCopiesTheAreaExactly() async throws {
        let path = ProcessInfo.processInfo.environment["PMTILES_FIXTURE"] ?? ""
        var isDirectory: ObjCBool = false
        try XCTSkipUnless(
            !path.isEmpty && FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue,
            "set PMTILES_FIXTURE to run"
        )
        let source = URL(fileURLWithPath: path).appendingPathComponent("school.pmtiles").path
        let kanto = PMTilesWriter.Bounds(west: 138.5, south: 34.8, east: 140.9, north: 36.9)
        let output = folder.appendingPathComponent("kanto.pmtiles")
        let header = try await PMTilesExtract.extract(source: source, area: kanto, minZoom: 0, maxZoom: 8, output: output)
        XCTAssertEqual(header.maxZoom, 8)
        let original = try PMTilesArchive.open(source)
        defer { original.close() }
        let copy = try PMTilesArchive.open(output.path)
        defer { copy.close() }
        XCTAssertEqual(try copy.metadata(), try original.metadata())
        var compared = 0
        for tile in PMTilesExtract.tilesCovering(kanto, minZoom: 0, maxZoom: 8) {
            let expected = try original.getTile(z: tile.z, x: tile.x, y: tile.y)
            XCTAssertEqual(try copy.getTile(z: tile.z, x: tile.x, y: tile.y), expected, "\(tile.z)/\(tile.x)/\(tile.y)")
            if expected != nil { compared += 1 }
        }
        print("PMTiles extract: compared \(compared) tiles")
        XCTAssertGreaterThan(compared, 10, "compared \(compared) tiles")
        // Outside the area: not copied.
        XCTAssertNil(try copy.getTile(z: 8, x: 200, y: 120))
    }

    private func bytes(of value: UInt32) -> Data {
        Data([UInt8(value >> 24 & 0xFF), UInt8(value >> 16 & 0xFF), UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF)])
    }
}
