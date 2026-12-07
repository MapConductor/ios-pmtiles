import Foundation
import XCTest
import zlib
@testable import MapConductorPMTiles

/**
 Spec version 2 archives, written here byte by byte from the spec
 (https://github.com/protomaps/PMTiles/blob/main/spec/v2/spec.md) and read back
 through ``PMTilesArchive``. android-pmtiles' `PMTilesV2Test` is the same set.
 */
final class PMTilesV2Tests: XCTestCase {
    private typealias ZXY = (Int, Int, Int)

    func testRootOnlyArchiveReadsTilesAndHeaderFromMetadata() throws {
        let tiles: [(ZXY, String)] = [((0, 0, 0), "world"), ((1, 1, 0), "ne"), ((2, 3, 1), "deep")]
        let path = try v2Archive(
            metadata: #"{"name":"t","format":"pbf","compression":"gzip","minzoom":"0","maxzoom":"2","bounds":"-10.5,20,30,40.25","center":"1,2,1"}"#,
            rootTiles: try tiles.map { ($0.0, try gzip(Data($0.1.utf8))) }
        )
        let archive = try PMTilesArchive.open(path)
        defer { archive.close() }
        let header = archive.header
        XCTAssertEqual(header.specVersion, 2)
        XCTAssertEqual(header.tileType, .mvt)
        XCTAssertEqual(header.tileCompression, .gzip)
        XCTAssertEqual(header.minZoom, 0)
        XCTAssertEqual(header.maxZoom, 2)
        XCTAssertEqual(header.minLongitude, -10.5)
        XCTAssertEqual(header.maxLatitude, 40.25)
        XCTAssertEqual(header.centerZoom, 1)
        for ((z, x, y), text) in tiles {
            XCTAssertEqual(try archive.getTile(z: z, x: x, y: y), Data(text.utf8))
        }
        XCTAssertNil(try archive.getTile(z: 1, x: 0, y: 0))
        XCTAssertNil(try archive.getTile(z: 3, x: 0, y: 0)) // past maxzoom
        XCTAssertEqual(try archive.metadata().first, "{")
    }

    func testTilesBelowTheLeafZoomAreFoundThroughLeafDirectories() throws {
        // Root: z0 and z1 tiles, then leaves at z2. Each leaf holds the z2
        // tile and its four z3 children.
        let root: [(ZXY, Data)] = [((0, 0, 0), Data("z0".utf8)), ((1, 0, 1), Data("z1".utf8))]
        var leaves: [(ZXY, [(ZXY, Data)])] = []
        for (lx, ly) in [(0, 0), (2, 3)] {
            var leaf: [(ZXY, Data)] = [((2, lx, ly), Data("2/\(lx)/\(ly)".utf8))]
            for dx in 0...1 {
                for dy in 0...1 {
                    leaf.append(((3, lx * 2 + dx, ly * 2 + dy), Data("3/\(lx * 2 + dx)/\(ly * 2 + dy)".utf8)))
                }
            }
            leaves.append(((2, lx, ly), leaf))
        }
        let path = try v2Archive(
            metadata: #"{"format":"png","minzoom":0,"maxzoom":3,"bounds":[-180,-85,180,85]}"#,
            rootTiles: root,
            leaves: leaves
        )
        let archive = try PMTilesArchive.open(path)
        defer { archive.close() }
        XCTAssertEqual(archive.header.tileType, .png)
        XCTAssertEqual(archive.header.tileCompression, PMTilesCompression.none)
        XCTAssertEqual(archive.header.minLongitude, -180)
        XCTAssertEqual(try archive.getTile(z: 1, x: 0, y: 1), Data("z1".utf8))
        XCTAssertEqual(try archive.getTile(z: 2, x: 2, y: 3), Data("2/2/3".utf8))
        XCTAssertEqual(try archive.getTile(z: 3, x: 5, y: 7), Data("3/5/7".utf8))
        XCTAssertEqual(try archive.getTile(z: 3, x: 0, y: 1), Data("3/0/1".utf8))
        XCTAssertNil(try archive.getTile(z: 3, x: 2, y: 2)) // its leaf (2/1/1) does not exist
        XCTAssertNil(try archive.getTile(z: 2, x: 0, y: 1))
        // The raw tile by Hilbert id goes through the same z/x/y lookup.
        XCTAssertEqual(try archive.getRawTile(tileId: PMTilesArchive.zxyToTileId(z: 3, x: 5, y: 7)), Data("3/5/7".utf8))
    }

    func testVersion1IsRefused() throws {
        var bytes = [UInt8](repeating: 0, count: 16)
        bytes[0] = 0x50
        bytes[1] = 0x4D
        bytes[2] = 1
        let path = temporaryPath()
        try Data(bytes).write(to: URL(fileURLWithPath: path))
        XCTAssertThrowsError(try PMTilesArchive.open(path)) { error in
            XCTAssertEqual((error as? PMTilesError)?.message, "PMTiles version 1 is not supported; only versions 2 and 3 are")
        }
    }

    func testTileIdToZxyInvertsZxyToTileId() {
        for z in 0...8 {
            let n = 1 << z
            for x in stride(from: 0, to: n, by: max(1, n / 7)) {
                for y in stride(from: 0, to: n, by: max(1, n / 5)) {
                    let back = PMTilesArchive.tileIdToZxy(PMTilesArchive.zxyToTileId(z: z, x: x, y: y))
                    XCTAssertTrue(back == (z, x, y), "\(z)/\(x)/\(y) came back as \(back)")
                }
            }
        }
        let deep = PMTilesArchive.tileIdToZxy(PMTilesArchive.zxyToTileId(z: 26, x: (1 << 26) - 1, y: 12345))
        XCTAssertTrue(deep == (26, (1 << 26) - 1, 12345))
    }

    func testFlatJsonReadsStringsNumbersAndBounds() {
        let json = FlatJson(#"{"a":"x\"y","n":12,"s":"3","b":"1, 2,3,4","c":[5,6.5,7],"o":{"n":99}}"#)
        XCTAssertEqual(json.string("a"), #"x\"y"#)
        XCTAssertEqual(json.number("n"), 12)
        XCTAssertEqual(json.number("s"), 3)
        XCTAssertEqual(json.numbers("b"), [1, 2, 3, 4])
        XCTAssertEqual(json.numbers("c"), [5, 6.5, 7])
        XCTAssertNil(json.string("missing"))
    }

    // MARK: - a v2 writer, straight from the spec

    private func v2Archive(metadata: String, rootTiles: [(ZXY, Data)], leaves: [(ZXY, [(ZXY, Data)])] = []) throws -> String {
        let headerSection = 512_000
        var body = Data()
        func place(_ bytes: Data) -> Int64 {
            let offset = Int64(headerSection + body.count)
            body.append(bytes)
            return offset
        }
        func sorted<T>(_ list: [(ZXY, T)]) -> [(ZXY, T)] {
            list.sorted { ($0.0.0, $0.0.1, $0.0.2) < ($1.0.0, $1.0.1, $1.0.2) }
        }
        var rootEntries: [Data] = []
        for (zxy, data) in sorted(rootTiles) {
            rootEntries.append(entry(zxy, offset: place(data), length: data.count, leaf: false))
        }
        for (leafZxy, tiles) in sorted(leaves) {
            var leafBytes = Data()
            for (zxy, data) in sorted(tiles) {
                leafBytes.append(entry(zxy, offset: place(data), length: data.count, leaf: false))
            }
            rootEntries.append(entry(leafZxy, offset: place(leafBytes), length: leafBytes.count, leaf: true))
        }
        let meta = Data(metadata.utf8)
        var head = Data("PM".utf8)
        head.append(le(2, 2))
        head.append(le(Int64(meta.count), 4))
        head.append(le(Int64(rootEntries.count), 2))
        head.append(meta)
        rootEntries.forEach { head.append($0) }
        head.append(Data(count: headerSection - head.count))
        let path = temporaryPath()
        try (head + body).write(to: URL(fileURLWithPath: path))
        return path
    }

    private func entry(_ zxy: ZXY, offset: Int64, length: Int, leaf: Bool) -> Data {
        var out = Data([UInt8(zxy.0 | (leaf ? 0x80 : 0))])
        out.append(le(Int64(zxy.1), 3))
        out.append(le(Int64(zxy.2), 3))
        out.append(le(offset, 6))
        out.append(le(Int64(length), 4))
        return out
    }

    private func le(_ value: Int64, _ width: Int) -> Data {
        Data((0..<width).map { UInt8((value >> (8 * Int64($0))) & 0xFF) })
    }

    private func temporaryPath() -> String {
        FileManager.default.temporaryDirectory.appendingPathComponent("pmtiles-v2-\(UUID().uuidString).pmtiles").path
    }

    private func gzip(_ input: Data) throws -> Data {
        var stream = z_stream()
        // 16 + MAX_WBITS: a gzip wrapper.
        guard deflateInit2_(&stream, Z_DEFAULT_COMPRESSION, Z_DEFLATED, 16 + MAX_WBITS, 8, Z_DEFAULT_STRATEGY,
                            ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw PMTilesError("gzip could not start")
        }
        defer { deflateEnd(&stream) }
        var output = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var source = [UInt8](input)
        source.withUnsafeMutableBufferPointer { inPtr in
            stream.next_in = inPtr.baseAddress
            stream.avail_in = uInt(inPtr.count)
            var status: Int32 = Z_OK
            repeat {
                status = buffer.withUnsafeMutableBufferPointer { out -> Int32 in
                    stream.next_out = out.baseAddress
                    stream.avail_out = uInt(out.count)
                    return deflate(&stream, Z_FINISH)
                }
                output.append(buffer, count: buffer.count - Int(stream.avail_out))
            } while status == Z_OK
        }
        return output
    }
}
