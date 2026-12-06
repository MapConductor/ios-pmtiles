import Foundation
import MapConductorCore

/**
 Serves the image tiles of a raster archive through the local tile server.

 The tile goes out as it is stored -- PNG, JPEG or WebP -- so nothing is
 decoded or drawn here. Where the archive has no tile the server answers with
 a transparent one; a read that failed is thrown, which the server answers
 with 503 so the map asks again.
 */
public final class PMTilesTileProvider: TileProvider {
    private let archive: PMTilesArchive

    /// - Throws: ``PMTilesError`` when the archive holds no images.
    public init(archive: PMTilesArchive) throws {
        let type = archive.header.tileType
        guard type.isRaster else {
            throw PMTilesError("a \(type) archive has no images to show; draw it with a vector tile layer")
        }
        self.archive = archive
    }

    public func renderTile(request: TileRequest) -> Data? {
        try? archive.getTile(z: request.z, x: request.x, y: request.y)
    }

    public func renderTile(request: TileRequest, isCancelled _: () -> Bool) throws -> Data? {
        try archive.getTile(z: request.z, x: request.x, y: request.y)
    }
}
