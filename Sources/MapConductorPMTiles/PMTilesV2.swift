import Foundation

/**
 PMTiles spec version 2 (https://github.com/protomaps/PMTiles/blob/main/spec/v2/spec.md).

 Deprecated by version 3 but still found in the wild. Read only: nothing here
 writes it. The differences from v3 that matter to a reader:

 - The header is `"PM"`, a 2-byte version, a 4-byte metadata length and a
   2-byte root entry count, then the metadata JSON, then the root directory --
   all in the first 512,000 bytes. Integers are little-endian.
 - There is no binary header of zooms, bounds, tile type or compression: they
   live in the metadata JSON, which v2 requires to carry `bounds`, `minzoom`
   and `maxzoom`. Type and compression come from the MBTiles-style `format`
   and `compression` keys when present.
 - A directory is a run of 17-byte entries (z 1, x 3, y 3, offset 6,
   length 4), sorted by z, x, y. The top bit of z marks a leaf directory
   rather than a tile. Leaf entries come after tile entries and share one z.
   Offsets are absolute positions in the archive.
 - Nothing is compressed but the tiles.

 android-pmtiles' `PMTilesV2` is the same code.
 */
enum PMTilesV2 {
    /// The fixed header section; the root directory is inside it.
    static let headerSectionBytes = 512_000

    private static let prefixBytes = 10
    private static let entryBytes = 17

    /// True when `bytes` start like a v1 or v2 archive (and not like v3).
    static func recognises(_ bytes: [UInt8]) -> Bool {
        bytes.count >= prefixBytes && bytes[0] == 0x50 && bytes[1] == 0x4D && (1...2).contains(version(bytes))
    }

    static func version(_ bytes: [UInt8]) -> Int { Int(uLE(bytes, 2, 2)) }

    /// How many bytes from the start hold the metadata and the root directory.
    static func prefixLength(_ bytes: [UInt8]) throws -> Int {
        let metadataLength = Int(uLE(bytes, 4, 4))
        let rootEntries = Int(uLE(bytes, 8, 2))
        let end = prefixBytes + metadataLength + rootEntries * entryBytes
        guard end <= headerSectionBytes else {
            throw PMTilesError("PMTiles v2 header section overruns \(headerSectionBytes) bytes")
        }
        return end
    }

    struct Opened {
        let header: PMTilesHeader
        let metadata: String
        let root: V2Directory
    }

    /// Reads `bytes`, which hold at least ``prefixLength(_:)`` bytes from the start.
    static func open(_ bytes: [UInt8]) throws -> Opened {
        let version = version(bytes)
        guard version == 2 else {
            throw PMTilesError("PMTiles version \(version) is not supported; only versions 2 and 3 are")
        }
        let metadataLength = Int(uLE(bytes, 4, 4))
        let rootEntries = Int(uLE(bytes, 8, 2))
        let end = try prefixLength(bytes)
        guard bytes.count >= end else { throw PMTilesError("PMTiles v2 header section is cut short") }
        let metadata = String(decoding: bytes[prefixBytes..<(prefixBytes + metadataLength)], as: UTF8.self)
        let root = try V2Directory.parse(bytes, start: prefixBytes + metadataLength, count: rootEntries)
        return Opened(
            header: header(metadata, root: root, metadataLength: metadataLength, rootEntries: rootEntries),
            metadata: metadata,
            root: root
        )
    }

    private static func header(_ metadata: String, root: V2Directory, metadataLength: Int, rootEntries: Int) -> PMTilesHeader {
        let json = FlatJson(metadata)
        let tileType: PMTilesTileType
        switch json.string("format")?.lowercased() {
        case "pbf", "mvt": tileType = .mvt
        case "png": tileType = .png
        case "jpg", "jpeg": tileType = .jpeg
        case "webp": tileType = .webp
        case "avif": tileType = .avif
        default: tileType = .unknown
        }
        // MBTiles practice: vector tiles are gzipped unless said otherwise.
        // Decompression looks for the gzip magic first, so a wrong guess
        // costs nothing.
        let tileCompression: PMTilesCompression
        switch json.string("compression")?.lowercased() {
        case "gzip": tileCompression = .gzip
        case "none": tileCompression = .none
        case "br", "brotli": tileCompression = .brotli
        case "zstd": tileCompression = .zstd
        default: tileCompression = (tileType == .mvt || tileType == .unknown) ? .gzip : .none
        }
        let bounds = json.numbers("bounds")
        let center = json.numbers("center")
        let minZoom = json.number("minzoom").map { Int($0) } ?? root.lowestZoom() ?? 0
        let maxZoom = json.number("maxzoom").map { Int($0) } ?? PMTilesArchive.maxZoom
        let west = bounds?[safe: 0] ?? -180
        let south = bounds?[safe: 1] ?? -85.05112878
        let east = bounds?[safe: 2] ?? 180
        let north = bounds?[safe: 3] ?? 85.05112878
        return PMTilesHeader(
            rootDirectoryOffset: Int64(prefixBytes + metadataLength),
            rootDirectoryLength: Int64(rootEntries * entryBytes),
            metadataOffset: Int64(prefixBytes),
            metadataLength: Int64(metadataLength),
            leafDirectoryOffset: 0,
            leafDirectoryLength: 0,
            tileDataOffset: 0,
            tileDataLength: 0,
            addressedTilesCount: 0,
            tileEntriesCount: 0,
            tileContentsCount: 0,
            clustered: false,
            internalCompression: .none,
            tileCompression: tileCompression,
            tileType: tileType,
            minZoom: minZoom,
            maxZoom: maxZoom,
            minLongitude: west,
            minLatitude: south,
            maxLongitude: east,
            maxLatitude: north,
            centerZoom: center?[safe: 2].map { Int($0) } ?? minZoom,
            centerLongitude: center?[safe: 0] ?? (west + east) / 2,
            centerLatitude: center?[safe: 1] ?? (south + north) / 2,
            specVersion: 2
        )
    }

    /// An unsigned little-endian integer of `width` bytes.
    static func uLE(_ bytes: [UInt8], _ at: Int, _ width: Int) -> Int64 {
        var value: Int64 = 0
        for i in stride(from: width - 1, through: 0, by: -1) { value = (value << 8) | Int64(bytes[at + i]) }
        return value
    }
}

/// One v2 directory: tile entries sorted by z, x, y, then leaf entries, which all name the same zoom.
struct V2Directory {
    struct Found {
        let offset: Int64
        let length: Int
        let isLeaf: Bool
    }

    private let z: [Int]
    private let x: [Int]
    private let y: [Int]
    private let offsets: [Int64]
    private let lengths: [Int]
    /// Index of the first leaf entry; `count` when there are none.
    private let firstLeaf: Int

    var count: Int { z.count }

    func lowestZoom() -> Int? { firstLeaf > 0 ? z[0] : nil }

    /// The tile at `tz`/`tx`/`ty` if this directory has it; otherwise the leaf directory that would, if any.
    func find(_ tz: Int, _ tx: Int, _ ty: Int) -> Found? {
        if let i = search(0, firstLeaf, tz, tx, ty) { return Found(offset: offsets[i], length: lengths[i], isLeaf: false) }
        guard firstLeaf < count else { return nil }
        let leafZoom = z[firstLeaf]
        guard tz >= leafZoom else { return nil }
        let shift = tz - leafZoom
        guard let i = search(firstLeaf, count, leafZoom, tx >> shift, ty >> shift) else { return nil }
        return Found(offset: offsets[i], length: lengths[i], isLeaf: true)
    }

    private func search(_ from: Int, _ until: Int, _ tz: Int, _ tx: Int, _ ty: Int) -> Int? {
        var low = from
        var high = until - 1
        while low <= high {
            let mid = (low + high) >> 1
            let key = (z[mid], x[mid], y[mid])
            if key < (tz, tx, ty) {
                low = mid + 1
            } else if key > (tz, tx, ty) {
                high = mid - 1
            } else {
                return mid
            }
        }
        return nil
    }

    static func parse(_ data: Data) throws -> V2Directory {
        guard data.count % 17 == 0 else {
            throw PMTilesError("PMTiles v2 directory is \(data.count) bytes, not a multiple of 17")
        }
        return try parse([UInt8](data), start: 0, count: data.count / 17)
    }

    static func parse(_ bytes: [UInt8], start: Int, count: Int) throws -> V2Directory {
        var z = [Int](repeating: 0, count: count)
        var x = [Int](repeating: 0, count: count)
        var y = [Int](repeating: 0, count: count)
        var offsets = [Int64](repeating: 0, count: count)
        var lengths = [Int](repeating: 0, count: count)
        var firstLeaf = count
        for i in 0..<count {
            let at = start + i * 17
            let rawZ = Int(bytes[at])
            let leaf = rawZ & 0x80 != 0
            if leaf, firstLeaf == count { firstLeaf = i }
            if !leaf, firstLeaf != count {
                throw PMTilesError("PMTiles v2 directory has a tile entry after a leaf entry")
            }
            z[i] = rawZ & 0x7F
            x[i] = Int(PMTilesV2.uLE(bytes, at + 1, 3))
            y[i] = Int(PMTilesV2.uLE(bytes, at + 4, 3))
            offsets[i] = PMTilesV2.uLE(bytes, at + 7, 6)
            lengths[i] = Int(PMTilesV2.uLE(bytes, at + 13, 4))
        }
        return V2Directory(z: z, x: x, y: y, offsets: offsets, lengths: lengths, firstLeaf: firstLeaf)
    }
}

/**
 Reads the top-level keys of a JSON object that v2 metadata uses: strings,
 numbers, and number lists written either as a JSON array or as an
 MBTiles-style comma-separated string. Not a JSON parser; the same regular
 expressions as android-pmtiles' `FlatJson`, so both read a file alike.
 */
struct FlatJson {
    let text: String

    init(_ text: String) { self.text = text }

    func string(_ key: String) -> String? {
        firstMatch("\"\(NSRegularExpression.escapedPattern(for: key))\"\\s*:\\s*\"((?:[^\"\\\\]|\\\\.)*)\"").first ?? nil
    }

    func number(_ key: String) -> Double? {
        guard let text = firstMatch("\"\(NSRegularExpression.escapedPattern(for: key))\"\\s*:\\s*\"?\\s*(-?[0-9.eE+-]+)").first ?? nil else { return nil }
        return Double(text)
    }

    func numbers(_ key: String) -> [Double]? {
        let groups = firstMatch("\"\(NSRegularExpression.escapedPattern(for: key))\"\\s*:\\s*(?:\\[([^\\]]*)]|\"([^\"]*)\")")
        guard !groups.isEmpty else { return nil }
        let body = (groups[0] ?? "").isEmpty ? (groups[safe: 1] ?? nil) ?? "" : groups[0]!
        let list = body.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        return list.isEmpty ? nil : list
    }

    /// The capture groups of the first match; empty when nothing matches.
    private func firstMatch(_ pattern: String) -> [String?] {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let m = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text))
        else { return [] }
        return (1..<m.numberOfRanges).map { i in
            Range(m.range(at: i), in: text).map { String(text[$0]) }
        }
    }
}

fileprivate extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
