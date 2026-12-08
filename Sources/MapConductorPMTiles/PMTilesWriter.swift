import CryptoKit
import Foundation
import zlib

/**
 Writes a PMTiles v3 archive: tiles are added in any order, from any thread,
 and ``finish(minZoom:maxZoom:bounds:metadata:)`` lays out the header,
 directories, metadata and data.

 Tile bytes go to a scratch file as they arrive, so memory holds only the
 directory entries, never the tiles. Identical tiles are stored once (the
 ocean, an empty sea of imagery), and consecutive tile ids that share
 content become one run-length entry.

 Tiles are stored exactly as given: pass them already compressed the way
 `tileCompression` says.
 */
public final class PMTilesWriter: @unchecked Sendable {
    /// Degrees: the area the archive says it covers.
    public struct Bounds: Equatable, Sendable {
        public var west: Double
        public var south: Double
        public var east: Double
        public var north: Double

        public init(west: Double, south: Double, east: Double, north: Double) {
            self.west = west
            self.south = south
            self.east = east
            self.north = north
        }
    }

    private struct Entry {
        let tileId: Int64
        let offset: Int64
        let length: Int
    }

    private let output: URL
    private let tileType: PMTilesTileType
    private let tileCompression: PMTilesCompression
    private let scratch: URL
    private let data: FileHandle
    private let lock = NSLock()
    /// Guarded by `lock`.
    private var offsetsByHash: [Data: Int64] = [:]
    private var entries: [Entry] = []
    private var dataLength: Int64 = 0
    private var closed = false

    /**
     - Parameters:
       - output: where the archive goes; replaced by ``finish(minZoom:maxZoom:bounds:metadata:)``
     - Throws: when the scratch file beside `output` cannot be made
     */
    public init(output: URL, tileType: PMTilesTileType, tileCompression: PMTilesCompression) throws {
        self.output = output
        self.tileType = tileType
        self.tileCompression = tileCompression
        let directory = output.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        scratch = directory.appendingPathComponent("\(output.lastPathComponent).tiles.tmp")
        guard FileManager.default.createFile(atPath: scratch.path, contents: nil) else {
            throw PMTilesError("\(scratch.path) could not be created")
        }
        data = try FileHandle(forUpdating: scratch)
    }

    /// Adds the tile at `z`/`x`/`y`. Adding a tile twice keeps both; do not.
    public func addTile(z: Int, x: Int, y: Int, bytes: Data) throws {
        let tileId = PMTilesArchive.zxyToTileId(z: z, x: x, y: y)
        let hash = Data(SHA256.hash(data: bytes))
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { throw PMTilesError("the archive has been finished") }
        let offset: Int64
        if let known = offsetsByHash[hash] {
            offset = known
        } else {
            offset = dataLength
            try data.seek(toOffset: UInt64(offset))
            try data.write(contentsOf: bytes)
            dataLength += Int64(bytes.count)
            offsetsByHash[hash] = offset
        }
        entries.append(Entry(tileId: tileId, offset: offset, length: bytes.count))
    }

    /// How many tiles have been added.
    public var tileCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return entries.count
    }

    /**
     Writes the archive to the output file and removes the scratch file.

     - Parameter metadata: the JSON metadata to carry, `{}` for none
     */
    @discardableResult
    public func finish(minZoom: Int, maxZoom: Int, bounds: Bounds, metadata: String = "{}") throws -> PMTilesHeader {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { throw PMTilesError("the archive has been finished") }
        closed = true
        defer {
            try? data.close()
            try? FileManager.default.removeItem(at: scratch)
        }
        return try write(minZoom: minZoom, maxZoom: maxZoom, bounds: bounds, metadata: metadata)
    }

    /// Gives up: removes the scratch file and writes nothing.
    public func abort() {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        closed = true
        try? data.close()
        try? FileManager.default.removeItem(at: scratch)
    }

    private func write(minZoom: Int, maxZoom: Int, bounds: Bounds, metadata: String) throws -> PMTilesHeader {
        entries.sort { $0.tileId < $1.tileId }
        let runs = Self.runs(entries)
        let (root, leaves) = try Self.directories(runs)
        let metadataBytes = try Self.gzip(Data(metadata.utf8))

        let rootOffset = Int64(PMTilesHeader.length)
        let metadataOffset = rootOffset + Int64(root.count)
        let leafOffset = metadataOffset + Int64(metadataBytes.count)
        let dataOffset = leafOffset + Int64(leaves.count)
        let header = PMTilesHeader(
            rootDirectoryOffset: rootOffset,
            rootDirectoryLength: Int64(root.count),
            metadataOffset: metadataOffset,
            metadataLength: Int64(metadataBytes.count),
            leafDirectoryOffset: leafOffset,
            leafDirectoryLength: Int64(leaves.count),
            tileDataOffset: dataOffset,
            tileDataLength: dataLength,
            addressedTilesCount: Int64(entries.count),
            tileEntriesCount: Int64(runs.count),
            tileContentsCount: Int64(offsetsByHash.count),
            // Tile data is in arrival order, not tile-id order.
            clustered: false,
            internalCompression: .gzip,
            tileCompression: tileCompression,
            tileType: tileType,
            minZoom: minZoom,
            maxZoom: maxZoom,
            minLongitude: bounds.west,
            minLatitude: bounds.south,
            maxLongitude: bounds.east,
            maxLatitude: bounds.north,
            centerZoom: minZoom,
            centerLongitude: (bounds.west + bounds.east) / 2,
            centerLatitude: (bounds.south + bounds.north) / 2,
            specVersion: 3
        )

        let files = FileManager.default
        let partial = output.deletingLastPathComponent().appendingPathComponent("\(output.lastPathComponent).part")
        try? files.removeItem(at: partial)
        guard files.createFile(atPath: partial.path, contents: nil) else {
            throw PMTilesError("\(partial.path) could not be created")
        }
        do {
            let out = try FileHandle(forWritingTo: partial)
            defer { try? out.close() }
            try out.write(contentsOf: header.toBytes())
            try out.write(contentsOf: root)
            try out.write(contentsOf: metadataBytes)
            try out.write(contentsOf: leaves)
            try data.seek(toOffset: 0)
            var remaining = dataLength
            while remaining > 0 {
                let chunk = try data.read(upToCount: Int(min(Int64(Self.copyBuffer), remaining))) ?? Data()
                if chunk.isEmpty { throw PMTilesError("scratch file ended early") }
                try out.write(contentsOf: chunk)
                remaining -= Int64(chunk.count)
            }
        } catch {
            try? files.removeItem(at: partial)
            throw error
        }
        // Only a complete archive takes the output's name.
        if files.fileExists(atPath: output.path) {
            do {
                try files.removeItem(at: output)
            } catch {
                try? files.removeItem(at: partial)
                throw PMTilesError("could not replace \(output.path)")
            }
        }
        do {
            try files.moveItem(at: partial, to: output)
        } catch {
            try? files.removeItem(at: partial)
            throw PMTilesError("could not move the archive to \(output.path)")
        }
        return header
    }

    private static let copyBuffer = 64 * 1024

    /// The space the spec gives the header and the root directory together.
    private static let rootBudget = 16_384 - PMTilesHeader.length

    /// Folds consecutive ids that point at the same bytes into one entry.
    private static func runs(_ sorted: [Entry]) -> [DirectoryEntry] {
        var result: [DirectoryEntry] = []
        result.reserveCapacity(sorted.count)
        for entry in sorted {
            if let last = result.last,
               last.offset == entry.offset,
               last.tileId + Int64(last.runLength) == entry.tileId
            {
                result[result.count - 1].runLength += 1
            } else {
                result.append(DirectoryEntry(tileId: entry.tileId, offset: entry.offset, length: entry.length, runLength: 1))
            }
        }
        return result
    }

    /**
     The root directory, and the leaf directories when the entries do not fit
     in the root: the root then points at leaves of a size that makes it fit.
     */
    static func directories(_ entries: [DirectoryEntry]) throws -> (root: Data, leaves: Data) {
        let whole = try gzip(serialize(entries))
        if whole.count <= rootBudget { return (whole, Data()) }
        var leafSize = 4096
        while true {
            var leaves = Data()
            var pointers: [DirectoryEntry] = []
            var start = 0
            while start < entries.count {
                let chunk = Array(entries[start..<min(entries.count, start + leafSize)])
                let bytes = try gzip(serialize(chunk))
                pointers.append(DirectoryEntry(tileId: chunk[0].tileId, offset: Int64(leaves.count), length: bytes.count, runLength: 0))
                leaves.append(bytes)
                start += leafSize
            }
            let root = try gzip(serialize(pointers))
            if root.count <= rootBudget { return (root, leaves) }
            leafSize *= 2
        }
    }

    /// The directory encoding of the spec: four columns of varints.
    static func serialize(_ entries: [DirectoryEntry]) -> Data {
        var out = Data()
        writeVarint(&out, UInt64(entries.count))
        var last: Int64 = 0
        for entry in entries {
            writeVarint(&out, UInt64(entry.tileId - last))
            last = entry.tileId
        }
        for entry in entries { writeVarint(&out, UInt64(entry.runLength)) }
        for entry in entries { writeVarint(&out, UInt64(entry.length)) }
        for (i, entry) in entries.enumerated() {
            if i > 0, entry.offset == entries[i - 1].offset + Int64(entries[i - 1].length) {
                writeVarint(&out, 0)
            } else {
                writeVarint(&out, UInt64(entry.offset + 1))
            }
        }
        return out
    }

    private static func writeVarint(_ out: inout Data, _ value: UInt64) {
        var v = value
        while v >= 0x80 {
            out.append(UInt8(v & 0x7F) | 0x80)
            v >>= 7
        }
        out.append(UInt8(v))
    }

    static func gzip(_ input: Data) throws -> Data {
        var stream = z_stream()
        // 16 + MAX_WBITS: a gzip wrapper, as the archive's readers expect.
        var status = deflateInit2_(
            &stream, Z_DEFAULT_COMPRESSION, Z_DEFLATED, 16 + MAX_WBITS, 8, Z_DEFAULT_STRATEGY,
            ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)
        )
        guard status == Z_OK else { throw PMTilesError("gzip could not start (\(status))") }
        defer { deflateEnd(&stream) }
        var output = Data()
        let chunk = 64 * 1024
        var buffer = [UInt8](repeating: 0, count: chunk)
        try input.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            stream.next_in = raw.baseAddress.map { UnsafeMutablePointer(mutating: $0.assumingMemoryBound(to: Bytef.self)) }
            stream.avail_in = uInt(raw.count)
            repeat {
                status = buffer.withUnsafeMutableBufferPointer { out -> Int32 in
                    stream.next_out = out.baseAddress
                    stream.avail_out = uInt(chunk)
                    return deflate(&stream, Z_FINISH)
                }
                guard status == Z_OK || status == Z_STREAM_END || status == Z_BUF_ERROR else {
                    throw PMTilesError("gzip failed (\(status))")
                }
                output.append(buffer, count: chunk - Int(stream.avail_out))
            } while status != Z_STREAM_END
        }
        return output
    }
}

/// One row of a directory as it is written.
struct DirectoryEntry: Equatable {
    let tileId: Int64
    let offset: Int64
    let length: Int
    /// 0 for a pointer to a leaf directory.
    var runLength: Int
}

extension PMTilesHeader {
    /// The header as the 127 bytes the spec lays out.
    func toBytes() -> Data {
        var out = Data(capacity: Self.length)
        out.append(contentsOf: Array("PMTiles".utf8))
        out.append(3)
        func int64(_ value: Int64) {
            var v = UInt64(bitPattern: value)
            for _ in 0..<8 {
                out.append(UInt8(v & 0xFF))
                v >>= 8
            }
        }
        func int32(_ degrees: Double) {
            // Rounded half up, as Math.round does on android.
            var v = UInt32(bitPattern: Int32((degrees * 1e7 + 0.5).rounded(.down)))
            for _ in 0..<4 {
                out.append(UInt8(v & 0xFF))
                v >>= 8
            }
        }
        [
            rootDirectoryOffset, rootDirectoryLength, metadataOffset, metadataLength,
            leafDirectoryOffset, leafDirectoryLength, tileDataOffset, tileDataLength,
            addressedTilesCount, tileEntriesCount, tileContentsCount,
        ].forEach(int64)
        out.append(clustered ? 1 : 0)
        out.append(internalCompression.rawValue)
        out.append(tileCompression.rawValue)
        out.append(tileType.rawValue)
        out.append(UInt8(truncatingIfNeeded: minZoom))
        out.append(UInt8(truncatingIfNeeded: maxZoom))
        int32(minLongitude)
        int32(minLatitude)
        int32(maxLongitude)
        int32(maxLatitude)
        out.append(UInt8(truncatingIfNeeded: centerZoom))
        int32(centerLongitude)
        int32(centerLatitude)
        return out
    }
}
