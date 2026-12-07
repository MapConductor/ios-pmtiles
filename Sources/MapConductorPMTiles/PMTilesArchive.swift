import Foundation
import zlib

/**
 A PMTiles archive, spec version 3 or 2, read a range at a time.

 ``open(_:headers:)`` reads the header and the root directory; after that a
 tile costs one read, or two the first time its leaf directory is needed.
 Directories are kept, so a session of panning settles into one read per tile.

 Version 2 (deprecated, see `PMTilesV2`) is read the same way: its root
 directory sits in the first 512,000 bytes, and its zooms, bounds, tile type
 and compression come from the metadata JSON into the same ``header``.

 Tiles come back decompressed: a vector tile is plain MVT, an image is the
 image. Safe to use from several threads.
 */
public final class PMTilesArchive: @unchecked Sendable {
    private let source: PMTilesByteSource

    private struct State {
        let header: PMTilesHeader
        /// A v3 root directory, or nil for v2.
        let root: Directory?
        /// A v2 root directory and metadata, or nil for v3.
        var v2Root: V2Directory? = nil
        var v2Metadata: String? = nil
    }

    private let lock = NSLock()
    /// Guarded by `lock`.
    private var state: State
    /// Guarded by `lock`. Leaf directories by offset, most recently used last.
    private var leaves: [Int64: Directory] = [:]
    /// Guarded by `lock`. v2 leaf directories, sharing `leafOrder`.
    private var v2Leaves: [Int64: V2Directory] = [:]
    private var leafOrder: [Int64] = []

    private init(source: PMTilesByteSource) throws {
        self.source = source
        self.state = try Self.load(source)
    }

    /// The archive's header, as read when it was opened.
    public var header: PMTilesHeader {
        lock.lock()
        defer { lock.unlock() }
        return state.header
    }

    private var current: State {
        lock.lock()
        defer { lock.unlock() }
        return state
    }

    private static func load(_ source: PMTilesByteSource) throws -> State {
        // The spec keeps the header and the root directory in the first
        // 16 KiB, so one read brings both.
        let start = try source.read(offset: 0, length: initialReadBytes)
        let startBytes = [UInt8](start.prefix(16))
        if PMTilesV2.recognises(startBytes) { return try loadV2(source, start: start) }
        let header = try PMTilesHeader.parse(start)
        guard header.internalCompression == .none || header.internalCompression == .gzip else {
            throw PMTilesError("PMTiles directories compressed with \(header.internalCompression) are not supported")
        }
        let rootEnd = header.rootDirectoryOffset + header.rootDirectoryLength
        let rootBytes: Data
        if rootEnd <= Int64(start.count) {
            rootBytes = start.subdata(in: Int(header.rootDirectoryOffset)..<Int(rootEnd))
        } else {
            rootBytes = try source.read(offset: header.rootDirectoryOffset, length: Int(header.rootDirectoryLength))
        }
        return State(header: header, root: try Directory.parse(decompress(rootBytes, header.internalCompression)))
    }

    /// v2: the root directory follows the metadata, both near the start.
    private static func loadV2(_ source: PMTilesByteSource, start: Data) throws -> State {
        let startBytes = [UInt8](start)
        if PMTilesV2.version(startBytes) == 1 {
            throw PMTilesError("PMTiles version 1 is not supported; only versions 2 and 3 are")
        }
        let needed = try PMTilesV2.prefixLength(startBytes)
        let prefix = needed <= startBytes.count ? startBytes : [UInt8](try source.read(offset: 0, length: needed))
        let opened = try PMTilesV2.open(prefix)
        return State(header: opened.header, root: nil, v2Root: opened.root, v2Metadata: opened.metadata)
    }

    /// The JSON metadata the archive carries: layers, attribution, and so on.
    public func metadata() throws -> String {
        try retryingOnChange {
            if let metadata = current.v2Metadata { return metadata.isEmpty ? "{}" : metadata }
            let header = current.header
            guard header.metadataLength > 0 else { return "{}" }
            let bytes = try source.read(offset: header.metadataOffset, length: Int(header.metadataLength))
            return String(decoding: try Self.decompress(bytes, header.internalCompression), as: UTF8.self)
        }
    }

    /**
     The tile at `z`/`x`/`y` (XYZ, y down), decompressed; nil when the
     archive has no tile there.

     - Throws: when it cannot be read now -- the network, not the archive.
       Callers retry that; nil is final.
     */
    public func getTile(z: Int, x: Int, y: Int) throws -> Data? {
        guard z >= 0, z <= Self.maxZoom else { return nil }
        let n = 1 << z
        guard x >= 0, y >= 0, x < n, y < n else { return nil }
        let header = current.header
        guard z >= header.minZoom, z <= header.maxZoom else { return nil }
        guard let raw = try getRawTile(z: z, x: x, y: y) else { return nil }
        return try Self.decompress(raw, current.header.tileCompression)
    }

    /// The tile at `z`/`x`/`y` as stored, still compressed; nil when there is none.
    public func getRawTile(z: Int, x: Int, y: Int) throws -> Data? {
        if current.v2Root != nil { return try getRawTileV2(z: z, x: x, y: y) }
        return try getRawTile(tileId: Self.zxyToTileId(z: z, x: x, y: y))
    }

    /// The tile with Hilbert id `tileId` as stored, still compressed.
    public func getRawTile(tileId: Int64) throws -> Data? {
        if current.v2Root != nil {
            let (z, x, y) = Self.tileIdToZxy(tileId)
            return try getRawTileV2(z: z, x: x, y: y)
        }
        return try retryingOnChange {
            let snapshot = current
            let header = snapshot.header
            guard var directory = snapshot.root else { return try getRawTile(tileId: tileId) }
            for _ in 0..<Self.maxDirectoryDepth {
                guard let entry = directory.find(tileId) else { return nil }
                if entry.runLength > 0 {
                    return try source.read(offset: header.tileDataOffset + entry.offset, length: entry.length)
                }
                directory = try leaf(header, offset: header.leafDirectoryOffset + entry.offset, length: entry.length)
            }
            throw PMTilesError("PMTiles directories nest deeper than \(Self.maxDirectoryDepth) levels")
        }
    }

    private func getRawTileV2(z: Int, x: Int, y: Int) throws -> Data? {
        try retryingOnChange {
            guard var directory = current.v2Root else { return try getRawTile(z: z, x: x, y: y) }
            for _ in 0..<Self.maxDirectoryDepth {
                guard let found = directory.find(z, x, y) else { return nil }
                if !found.isLeaf { return try source.read(offset: found.offset, length: found.length) }
                directory = try leafV2(offset: found.offset, length: found.length)
            }
            throw PMTilesError("PMTiles directories nest deeper than \(Self.maxDirectoryDepth) levels")
        }
    }

    private func leafV2(offset: Int64, length: Int) throws -> V2Directory {
        lock.lock()
        if let cached = v2Leaves[offset] {
            if let index = leafOrder.firstIndex(of: offset) { leafOrder.remove(at: index) }
            leafOrder.append(offset)
            lock.unlock()
            return cached
        }
        lock.unlock()
        let parsed = try V2Directory.parse(try source.read(offset: offset, length: length))
        lock.lock()
        if v2Leaves.updateValue(parsed, forKey: offset) == nil {
            leafOrder.append(offset)
            while leafOrder.count > Self.leafCacheEntries {
                let evicted = leafOrder.removeFirst()
                v2Leaves.removeValue(forKey: evicted)
                leaves.removeValue(forKey: evicted)
            }
        }
        lock.unlock()
        return parsed
    }

    private func leaf(_ header: PMTilesHeader, offset: Int64, length: Int) throws -> Directory {
        lock.lock()
        if let cached = leaves[offset] {
            if let index = leafOrder.firstIndex(of: offset) { leafOrder.remove(at: index) }
            leafOrder.append(offset)
            lock.unlock()
            return cached
        }
        lock.unlock()
        // Read outside the lock: two threads may fetch the same leaf once
        // each, which is cheaper than every tile waiting behind one fetch.
        let parsed = try Directory.parse(
            Self.decompress(try source.read(offset: offset, length: length), header.internalCompression)
        )
        lock.lock()
        if leaves.updateValue(parsed, forKey: offset) == nil {
            leafOrder.append(offset)
            while leafOrder.count > Self.leafCacheEntries {
                leaves.removeValue(forKey: leafOrder.removeFirst())
            }
        }
        lock.unlock()
        return parsed
    }

    /**
     Runs `block`; if the archive on the server was replaced meanwhile, reads
     the new one's header and directories and runs it once more.
     */
    private func retryingOnChange<T>(_ block: () throws -> T) throws -> T {
        do {
            return try block()
        } catch is PMTilesChangedError {
            (source as? HttpRangeSource)?.forgetVersion()
            let reloaded = try Self.load(source)
            lock.lock()
            leaves.removeAll()
            v2Leaves.removeAll()
            leafOrder.removeAll()
            state = reloaded
            lock.unlock()
            return try block()
        }
    }

    public func close() {
        source.close()
    }

    /// The deepest zoom a Hilbert tile id can address in 64 bits.
    public static let maxZoom = 26

    private static let initialReadBytes = 16_384
    private static let maxDirectoryDepth = 4
    private static let leafCacheEntries = 64

    /**
     Opens the archive at `location` -- an `http(s)://` URL, a `file://` URL
     or a path -- and reads its header and root directory. Does I/O: call it
     off the main thread.
     */
    public static func open(_ location: String, headers: [String: String] = [:]) throws -> PMTilesArchive {
        try open(source: PMTilesByteSources.of(location, headers: headers))
    }

    /// Opens an archive read through `source`. Does I/O.
    public static func open(source: PMTilesByteSource) throws -> PMTilesArchive {
        try PMTilesArchive(source: source)
    }

    /**
     The Hilbert tile id of `z`/`x`/`y`: tiles of lower zooms first, then
     along a Hilbert curve within the zoom.
     */
    public static func zxyToTileId(z: Int, x: Int, y: Int) -> Int64 {
        precondition(z >= 0 && z <= maxZoom, "zoom \(z) is outside 0...\(maxZoom)")
        let n = Int64(1) << Int64(z)
        precondition(x >= 0 && Int64(x) < n && y >= 0 && Int64(y) < n, "tile \(z)/\(x)/\(y) is outside the zoom")
        // Tiles in all lower zooms: (4^z - 1) / 3.
        let acc = ((Int64(1) << Int64(2 * z)) - 1) / 3
        var tx = Int64(x)
        var ty = Int64(y)
        var d: Int64 = 0
        var s = n / 2
        while s > 0 {
            let rx: Int64 = (tx & s) > 0 ? 1 : 0
            let ry: Int64 = (ty & s) > 0 ? 1 : 0
            d += s * s * ((3 * rx) ^ ry)
            if ry == 0 {
                if rx == 1 {
                    tx = s - 1 - tx
                    ty = s - 1 - ty
                }
                swap(&tx, &ty)
            }
            s /= 2
        }
        return acc + d
    }

    /// The `z`/`x`/`y` of Hilbert id `tileId`: the inverse of ``zxyToTileId(z:x:y:)``.
    public static func tileIdToZxy(_ tileId: Int64) -> (z: Int, x: Int, y: Int) {
        precondition(tileId >= 0, "tile id \(tileId) is negative")
        var acc: Int64 = 0
        for z in 0...maxZoom {
            let count = Int64(1) << Int64(2 * z)
            if tileId < acc + count {
                var d = tileId - acc
                var tx: Int64 = 0
                var ty: Int64 = 0
                var s: Int64 = 1
                let n = Int64(1) << Int64(z)
                while s < n {
                    let rx = 1 & (d / 2)
                    let ry = 1 & (d ^ rx)
                    if ry == 0 {
                        if rx == 1 {
                            tx = s - 1 - tx
                            ty = s - 1 - ty
                        }
                        swap(&tx, &ty)
                    }
                    tx += s * rx
                    ty += s * ry
                    d /= 4
                    s *= 2
                }
                return (z, Int(tx), Int(ty))
            }
            acc += count
        }
        preconditionFailure("tile id \(tileId) is beyond zoom \(maxZoom)")
    }

    static func decompress(_ bytes: Data, _ compression: PMTilesCompression) throws -> Data {
        switch compression {
        case .none, .unknown:
            return bytes
        case .gzip:
            // Some archives mark gzip yet store a tile as is.
            guard bytes.count >= 2, bytes[bytes.startIndex] == 0x1F, bytes[bytes.startIndex + 1] == 0x8B else {
                return bytes
            }
            return try gunzip(bytes)
        default:
            throw PMTilesError("PMTiles compression \(compression) is not supported")
        }
    }

    private static func gunzip(_ input: Data) throws -> Data {
        var stream = z_stream()
        // 16 + MAX_WBITS: a gzip wrapper, not raw deflate or zlib.
        var status = inflateInit2_(&stream, 16 + MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard status == Z_OK else { throw PMTilesError("gzip could not start (\(status))") }
        defer { inflateEnd(&stream) }
        var output = Data()
        let chunk = 64 * 1024
        var buffer = [UInt8](repeating: 0, count: chunk)
        try input.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.bindMemory(to: Bytef.self).baseAddress else { return }
            stream.next_in = UnsafeMutablePointer(mutating: base)
            stream.avail_in = uInt(raw.count)
            repeat {
                status = buffer.withUnsafeMutableBufferPointer { out -> Int32 in
                    stream.next_out = out.baseAddress
                    stream.avail_out = uInt(chunk)
                    return inflate(&stream, Z_NO_FLUSH)
                }
                guard status == Z_OK || status == Z_STREAM_END else {
                    throw PMTilesError("gzip data is corrupt (\(status))")
                }
                output.append(buffer, count: chunk - Int(stream.avail_out))
                if status == Z_OK, stream.avail_in == 0, stream.avail_out != 0 {
                    throw PMTilesError("gzip data ends early")
                }
            } while status != Z_STREAM_END
        }
        return output
    }
}

/// One directory: entries sorted by tile id.
struct Directory {
    struct Entry {
        let tileId: Int64
        let offset: Int64
        let length: Int
        /// 0 for a leaf directory, otherwise how many consecutive ids share the tile.
        let runLength: Int
    }

    private let tileIds: [Int64]
    private let runLengths: [Int]
    private let lengths: [Int]
    private let offsets: [Int64]

    var count: Int { tileIds.count }

    func find(_ tileId: Int64) -> Entry? {
        var low = 0
        var high = tileIds.count - 1
        while low <= high {
            let mid = (low + high) >> 1
            if tileId > tileIds[mid] {
                low = mid + 1
            } else if tileId < tileIds[mid] {
                high = mid - 1
            } else {
                return entry(mid)
            }
        }
        // `high` is now the last entry before the id: a leaf that may hold
        // it, or a run that may cover it.
        if high >= 0 {
            if runLengths[high] == 0 { return entry(high) }
            if tileId - tileIds[high] < Int64(runLengths[high]) { return entry(high) }
        }
        return nil
    }

    private func entry(_ i: Int) -> Entry {
        Entry(tileId: tileIds[i], offset: offsets[i], length: lengths[i], runLength: runLengths[i])
    }

    static func parse(_ data: Data) throws -> Directory {
        var reader = VarintReader(bytes: [UInt8](data))
        let count = Int(try reader.next())
        var tileIds = [Int64](repeating: 0, count: count)
        var last: Int64 = 0
        for i in 0..<count {
            last += Int64(bitPattern: try reader.next())
            tileIds[i] = last
        }
        var runLengths = [Int](repeating: 0, count: count)
        for i in 0..<count { runLengths[i] = Int(try reader.next()) }
        var lengths = [Int](repeating: 0, count: count)
        for i in 0..<count { lengths[i] = Int(try reader.next()) }
        var offsets = [Int64](repeating: 0, count: count)
        for i in 0..<count {
            let value = Int64(bitPattern: try reader.next())
            offsets[i] = value == 0 && i > 0 ? offsets[i - 1] + Int64(lengths[i - 1]) : value - 1
        }
        return Directory(tileIds: tileIds, runLengths: runLengths, lengths: lengths, offsets: offsets)
    }
}

private struct VarintReader {
    let bytes: [UInt8]
    var position = 0

    mutating func next() throws -> UInt64 {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while true {
            guard position < bytes.count else { throw PMTilesError("PMTiles directory ends inside a varint") }
            let b = bytes[position]
            position += 1
            result |= UInt64(b & 0x7F) << shift
            if b & 0x80 == 0 { return result }
            shift += 7
            if shift > 63 { throw PMTilesError("PMTiles directory has a varint longer than 64 bits") }
        }
    }
}
