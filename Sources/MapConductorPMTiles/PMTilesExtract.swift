import Foundation

/**
 Copies an area of an archive into a new archive on the device, for use
 without the network.

 Only the tiles that cover the area at the chosen zooms are read, so a city
 can be taken out of a planet-sized archive on a server. The copy is an
 ordinary PMTiles archive: show it with ``PMTilesRasterLayer``, or name it in
 a style as `pmtiles://<path>`.

 ```swift
 try await PMTilesExtract.extract(
     source: "https://example.com/imagery.pmtiles",
     area: PMTilesWriter.Bounds(west: -118.32, south: 36.56, east: -118.26, north: 36.59),
     minZoom: 8,
     maxZoom: 15,
     output: documents.appendingPathComponent("whitney.pmtiles")
 )
 ```

 android-pmtiles' `PMTilesExtract` is the same.
 */
public enum PMTilesExtract {
    /// How far an extract has got.
    public struct Progress: Equatable, Sendable, CustomStringConvertible {
        public let done: Int
        public let total: Int

        public var description: String { "\(done)/\(total)" }
    }

    /// The most tiles one extract will copy.
    public static let maxTiles = 100_000

    /**
     Copies the tiles of `source` that cover `area` at `minZoom`...`maxZoom`
     into `output`, replacing it. The zooms are narrowed to the ones the
     archive has. Tiles stay compressed as they were; the metadata is carried
     over. Nothing is left at `output` if this fails or is cancelled.

     - Returns: the header of the archive written
     - Throws: when a tile cannot be read (tiles the archive does not have
       are simply left out), when the zooms or the area miss the archive, or
       when the area needs more than ``maxTiles`` tiles
     */
    @discardableResult
    public static func extract(
        source: String,
        area: PMTilesWriter.Bounds,
        minZoom: Int,
        maxZoom: Int,
        output: URL,
        headers: [String: String] = [:],
        parallelism: Int = 8,
        onProgress: @escaping @Sendable (Progress) -> Void = { _ in }
    ) async throws -> PMTilesHeader {
        let archive = try PMTilesArchive.open(source, headers: headers)
        defer { archive.close() }
        return try await extract(
            archive: archive, area: area, minZoom: minZoom, maxZoom: maxZoom,
            output: output, parallelism: parallelism, onProgress: onProgress
        )
    }

    /// ``extract(source:area:minZoom:maxZoom:output:headers:parallelism:onProgress:)``
    /// from an archive already open.
    @discardableResult
    public static func extract(
        archive: PMTilesArchive,
        area: PMTilesWriter.Bounds,
        minZoom: Int,
        maxZoom: Int,
        output: URL,
        parallelism: Int = 8,
        onProgress: @escaping @Sendable (Progress) -> Void = { _ in }
    ) async throws -> PMTilesHeader {
        let header = archive.header
        let from = max(minZoom, header.minZoom)
        let to = min(maxZoom, header.maxZoom)
        guard from <= to else {
            throw PMTilesError("zooms \(minZoom)...\(maxZoom) miss the archive's \(header.minZoom)...\(header.maxZoom)")
        }
        // The archive cannot have tiles outside its own bounds.
        let clipped = PMTilesWriter.Bounds(
            west: max(area.west, header.minLongitude),
            south: max(area.south, header.minLatitude),
            east: min(area.east, header.maxLongitude),
            north: min(area.north, header.maxLatitude)
        )
        guard clipped.west < clipped.east, clipped.south < clipped.north else {
            throw PMTilesError("the area is outside the archive")
        }
        let tiles = tilesCovering(clipped, minZoom: from, maxZoom: to)
        guard tiles.count <= maxTiles else {
            throw PMTilesError("\(tiles.count) tiles; shrink the area or the zoom range (at most \(maxTiles))")
        }

        let writer = try PMTilesWriter(output: output, tileType: header.tileType, tileCompression: header.tileCompression)
        do {
            let counter = Counter()
            let total = tiles.count
            onProgress(Progress(done: 0, total: total))
            let width = max(1, parallelism)
            try await withThrowingTaskGroup(of: Void.self) { group in
                var next = 0
                var running = 0
                func launch(_ tile: Tile) {
                    group.addTask {
                        try Task.checkCancellation()
                        if let bytes = try archive.getRawTile(tileId: PMTilesArchive.zxyToTileId(z: tile.z, x: tile.x, y: tile.y)) {
                            try writer.addTile(z: tile.z, x: tile.x, y: tile.y, bytes: bytes)
                        }
                        onProgress(Progress(done: counter.increment(), total: total))
                    }
                }
                while next < tiles.count, running < width {
                    launch(tiles[next]); next += 1; running += 1
                }
                while running > 0 {
                    try await group.next()
                    running -= 1
                    if next < tiles.count { launch(tiles[next]); next += 1; running += 1 }
                }
            }
            try Task.checkCancellation()
            let metadata = (try? archive.metadata()) ?? "{}"
            return try writer.finish(minZoom: from, maxZoom: to, bounds: clipped, metadata: metadata)
        } catch {
            writer.abort()
            throw error
        }
    }

    /// One tile of an extract.
    struct Tile: Hashable, Sendable {
        let z: Int
        let x: Int
        let y: Int
    }

    /// Every z/x/y at `minZoom`...`maxZoom` that touches `area`.
    static func tilesCovering(_ area: PMTilesWriter.Bounds, minZoom: Int, maxZoom: Int) -> [Tile] {
        var result: [Tile] = []
        for z in minZoom...maxZoom {
            let n = 1 << z
            let x0 = min(max(tileX(area.west, z), 0), n - 1)
            let x1 = min(max(tileX(area.east, z), 0), n - 1)
            let y0 = min(max(tileY(area.north, z), 0), n - 1)
            let y1 = min(max(tileY(area.south, z), 0), n - 1)
            guard x0 <= x1, y0 <= y1 else { continue }
            for x in x0...x1 {
                for y in y0...y1 { result.append(Tile(z: z, x: x, y: y)) }
                if result.count > maxTiles { return result }
            }
        }
        return result
    }

    private static func tileX(_ longitude: Double, _ z: Int) -> Int {
        Int(floor((longitude + 180.0) / 360.0 * Double(1 << z)))
    }

    private static func tileY(_ latitude: Double, _ z: Int) -> Int {
        let lat = min(max(latitude, -85.0511), 85.0511) * .pi / 180
        return Int(floor((1.0 - log(tan(lat) + 1.0 / cos(lat)) / .pi) / 2.0 * Double(1 << z)))
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0

        func increment() -> Int {
            lock.lock()
            defer { lock.unlock() }
            value += 1
            return value
        }
    }
}
