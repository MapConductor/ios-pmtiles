import CryptoKit
import Foundation
import XCTest
@testable import MapConductorPMTiles

final class PMTilesArchiveTests: XCTestCase {
    func testTileIdsFollowTheSpec() {
        // The values the reference implementation's tests use.
        XCTAssertEqual(PMTilesArchive.zxyToTileId(z: 0, x: 0, y: 0), 0)
        XCTAssertEqual(PMTilesArchive.zxyToTileId(z: 1, x: 0, y: 0), 1)
        XCTAssertEqual(PMTilesArchive.zxyToTileId(z: 1, x: 0, y: 1), 2)
        XCTAssertEqual(PMTilesArchive.zxyToTileId(z: 1, x: 1, y: 1), 3)
        XCTAssertEqual(PMTilesArchive.zxyToTileId(z: 1, x: 1, y: 0), 4)
        XCTAssertEqual(PMTilesArchive.zxyToTileId(z: 2, x: 0, y: 0), 5)
        XCTAssertEqual(PMTilesArchive.zxyToTileId(z: 12, x: 3423, y: 1763), 19_078_479)
    }

    func testTileIdsAtTheDeepestZoomDoNotOverflow() {
        let max = (1 << 26) - 1
        let first = PMTilesArchive.zxyToTileId(z: 26, x: 0, y: 0)
        let last = PMTilesArchive.zxyToTileId(z: 26, x: max, y: 0)
        XCTAssertEqual(first, ((Int64(1) << 52) - 1) / 3)
        XCTAssertEqual(last, first + (Int64(1) << 52) - 1)
    }

    func testDirectoryEntriesDecodeWithRunsAndContiguousOffsets() throws {
        // Three entries: ids 0, 1, 10; runs 1, 1, 0 (a leaf); lengths 10, 20, 30;
        // the second offset written as 0 = "right after the previous one".
        let directory = try Directory.parse(varints([
            3,
            0, 1, 9,
            1, 1, 0,
            10, 20, 30,
            1, 0, 101,
        ]))
        XCTAssertEqual(directory.count, 3)
        let second = try XCTUnwrap(directory.find(1))
        XCTAssertEqual(second.offset, 10)
        XCTAssertEqual(second.length, 20)
        XCTAssertNil(directory.find(2)) // past the run of id 1
        let leaf = try XCTUnwrap(directory.find(50)) // after the leaf entry: it may hold the id
        XCTAssertEqual(leaf.runLength, 0)
        XCTAssertEqual(leaf.offset, 100)
    }

    func testRunLengthCoversFollowingIds() throws {
        let directory = try Directory.parse(varints([1, 5, 3, 7, 1]))
        XCTAssertEqual(directory.find(7)?.offset, 0)
        XCTAssertNil(directory.find(8))
        XCTAssertNil(directory.find(4))
    }

    func testTruncatedDirectoryThrows() {
        XCTAssertThrowsError(try Directory.parse(Data([0x03, 0x80])))
    }

    func testHeaderRejectsOtherFiles() {
        XCTAssertThrowsError(try PMTilesHeader.parse(Data(repeating: 0, count: 127)))
        XCTAssertThrowsError(try PMTilesHeader.parse(Data("PMTiles".utf8)))
    }

    func testOutOfRangeTilesAreNil() throws {
        let archive = try fixture()
        defer { archive.close() }
        XCTAssertNil(try archive.getTile(z: -1, x: 0, y: 0))
        XCTAssertNil(try archive.getTile(z: 1, x: 2, y: 0))
        XCTAssertNil(try archive.getTile(z: archive.header.maxZoom + 1, x: 0, y: 0))
    }

    /**
     Every tile of a real archive against the same data from its MBTiles
     twin. Runs when `PMTILES_FIXTURE` names a directory holding
     `school.pmtiles` and `school-expected.txt` (lines of `z/x/y md5`).
     */
    func testEveryTileMatchesTheMbtilesTwin() throws {
        let archive = try fixture()
        defer { archive.close() }
        let text = try String(contentsOf: try fixtureDirectory().appendingPathComponent("school-expected.txt"))
        var expectedIds = Set<String>()
        var compared = 0
        for line in text.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: " ")
            guard parts.count == 2 else { continue }
            let zxy = String(parts[0])
            expectedIds.insert(zxy)
            let numbers = zxy.split(separator: "/").compactMap { Int($0) }
            let tile = try XCTUnwrap(try archive.getTile(z: numbers[0], x: numbers[1], y: numbers[2]), "missing \(zxy)")
            let actual = Insecure.MD5.hash(data: tile).map { String(format: "%02x", $0) }.joined()
            XCTAssertEqual(actual, String(parts[1]), zxy)
            compared += 1
        }
        print("PMTiles fixture: compared \(compared) tiles")
        XCTAssertGreaterThan(compared, 0)
        // And nothing where the twin has nothing, at the zooms it covers.
        for z in 0...min(archive.header.maxZoom, 6) {
            for x in 0..<(1 << z) {
                for y in 0..<(1 << z) where !expectedIds.contains("\(z)/\(x)/\(y)") {
                    XCTAssertNil(try archive.getTile(z: z, x: x, y: y), "\(z)/\(x)/\(y)")
                }
            }
        }
    }

    func testHeaderOfTheFixture() throws {
        let archive = try fixture()
        defer { archive.close() }
        let header = archive.header
        XCTAssertEqual(header.tileType, .mvt)
        XCTAssertEqual(header.tileCompression, .gzip)
        XCTAssertEqual(header.minZoom, 0)
        XCTAssertEqual(header.maxZoom, 10)
        XCTAssertEqual(try archive.metadata().first, "{")
    }

    /**
     A remote archive large enough to have leaf directories, read over HTTP
     Range. Runs when `PMTILES_REMOTE` names one (a Protomaps planet build,
     say).
     */
    func testRemoteArchiveReadsThroughLeafDirectories() throws {
        let url = ProcessInfo.processInfo.environment["PMTILES_REMOTE"] ?? ""
        try XCTSkipIf(url.isEmpty, "set PMTILES_REMOTE to run")
        let archive = try PMTilesArchive.open(url)
        defer { archive.close() }
        XCTAssertGreaterThan(archive.header.leafDirectoryLength, 0, "the archive has no leaf directories")
        // Tokyo Station at z14, and the world tile.
        let tile = try XCTUnwrap(try archive.getTile(z: 14, x: 14552, y: 6451), "no tile at Tokyo")
        XCTAssertGreaterThan(tile.count, 1000)
        // Plain MVT after decompression: a protobuf field 3 (layer), wire type 2.
        XCTAssertEqual(tile.first, 0x1A)
        XCTAssertNotNil(try archive.getTile(z: 0, x: 0, y: 0))
    }

    private func fixtureDirectory() throws -> URL {
        let path = ProcessInfo.processInfo.environment["PMTILES_FIXTURE"] ?? ""
        var isDirectory: ObjCBool = false
        try XCTSkipUnless(
            !path.isEmpty && FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue,
            "set PMTILES_FIXTURE to run"
        )
        return URL(fileURLWithPath: path)
    }

    private func fixture() throws -> PMTilesArchive {
        try PMTilesArchive.open(fixtureDirectory().appendingPathComponent("school.pmtiles").path)
    }

    private func varints(_ values: [UInt64]) -> Data {
        var out = Data()
        for value in values {
            var v = value
            while v >= 0x80 {
                out.append(UInt8(v & 0x7F) | 0x80)
                v >>= 7
            }
            out.append(UInt8(v))
        }
        return out
    }
}
