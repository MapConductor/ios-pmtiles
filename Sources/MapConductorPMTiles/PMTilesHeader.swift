import Foundation

/// What the tiles in an archive are.
public enum PMTilesTileType: UInt8, Sendable {
    case unknown = 0
    case mvt = 1
    case png = 2
    case jpeg = 3
    case webp = 4
    case avif = 5

    /// Raster images, which a raster layer can show as they are.
    public var isRaster: Bool {
        self == .png || self == .jpeg || self == .webp || self == .avif
    }

    static func of(_ code: UInt8) -> PMTilesTileType {
        PMTilesTileType(rawValue: code) ?? .unknown
    }
}

/// How the directories, or the tiles, of an archive are compressed.
public enum PMTilesCompression: UInt8, Sendable {
    case unknown = 0
    case none = 1
    case gzip = 2
    case brotli = 3
    case zstd = 4

    static func of(_ code: UInt8) -> PMTilesCompression {
        PMTilesCompression(rawValue: code) ?? .unknown
    }
}

/**
 What an archive says about itself: zooms, bounds, tile type, compression.

 For a v3 archive this is the fixed 127-byte header at its start; offsets are
 absolute positions in the archive. A v2 archive has no such header -- the same
 facts come from its metadata JSON, and the v3-only offsets and counts are 0.
 ``specVersion`` says which. The bounds and centre are in degrees; the zooms
 are tile zooms.
 */
public struct PMTilesHeader: Equatable, Sendable {
    public let rootDirectoryOffset: Int64
    public let rootDirectoryLength: Int64
    public let metadataOffset: Int64
    public let metadataLength: Int64
    public let leafDirectoryOffset: Int64
    public let leafDirectoryLength: Int64
    public let tileDataOffset: Int64
    public let tileDataLength: Int64
    public let addressedTilesCount: Int64
    public let tileEntriesCount: Int64
    public let tileContentsCount: Int64
    public let clustered: Bool
    public let internalCompression: PMTilesCompression
    public let tileCompression: PMTilesCompression
    public let tileType: PMTilesTileType
    public let minZoom: Int
    public let maxZoom: Int
    public let minLongitude: Double
    public let minLatitude: Double
    public let maxLongitude: Double
    public let maxLatitude: Double
    public let centerZoom: Int
    public let centerLongitude: Double
    public let centerLatitude: Double
    /// The PMTiles spec version of the archive: 2 or 3.
    public let specVersion: Int

    /// Bytes the header takes.
    public static let length = 127

    /**
     Reads a header from the first ``length`` bytes of an archive.

     - Throws: ``PMTilesError`` if the bytes are not a PMTiles v3 header (v2
       archives have none; ``PMTilesArchive`` reads them from their metadata)
     */
    public static func parse(_ data: Data) throws -> PMTilesHeader {
        let bytes = [UInt8](data.prefix(length))
        guard bytes.count >= length else {
            throw PMTilesError("PMTiles header is \(bytes.count) bytes, expected \(length)")
        }
        guard String(bytes: bytes[0..<7], encoding: .ascii) == "PMTiles" else {
            throw PMTilesError("not a PMTiles archive")
        }
        let version = Int(bytes[7])
        guard version == 3 else {
            throw PMTilesError("PMTiles version \(version) is not supported; only versions 2 and 3 are")
        }
        func int64(_ at: Int) -> Int64 {
            var value: UInt64 = 0
            for i in 0..<8 { value |= UInt64(bytes[at + i]) << (8 * UInt64(i)) }
            return Int64(bitPattern: value)
        }
        func int32(_ at: Int) -> Int32 {
            var value: UInt32 = 0
            for i in 0..<4 { value |= UInt32(bytes[at + i]) << (8 * UInt32(i)) }
            return Int32(bitPattern: value)
        }
        let longs = (0..<11).map { int64(8 + $0 * 8) }
        // 8 + 88 = 96: the single-byte fields, then the bounds and centre.
        return PMTilesHeader(
            rootDirectoryOffset: longs[0],
            rootDirectoryLength: longs[1],
            metadataOffset: longs[2],
            metadataLength: longs[3],
            leafDirectoryOffset: longs[4],
            leafDirectoryLength: longs[5],
            tileDataOffset: longs[6],
            tileDataLength: longs[7],
            addressedTilesCount: longs[8],
            tileEntriesCount: longs[9],
            tileContentsCount: longs[10],
            clustered: bytes[96] == 1,
            internalCompression: .of(bytes[97]),
            tileCompression: .of(bytes[98]),
            tileType: .of(bytes[99]),
            minZoom: Int(bytes[100]),
            maxZoom: Int(bytes[101]),
            minLongitude: Double(int32(102)) / 1e7,
            minLatitude: Double(int32(106)) / 1e7,
            maxLongitude: Double(int32(110)) / 1e7,
            maxLatitude: Double(int32(114)) / 1e7,
            centerZoom: Int(bytes[118]),
            centerLongitude: Double(int32(119)) / 1e7,
            centerLatitude: Double(int32(123)) / 1e7,
            specVersion: 3
        )
    }
}
