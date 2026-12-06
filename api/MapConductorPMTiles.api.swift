import Combine
import Foundation
import ImageIO
import MapConductorCore
import Swift
import SwiftUI
import _Concurrency
import _StringProcessing
import _SwiftConcurrencyShims
import zlib
@_hasMissingDesignatedInitializers final public class PMTilesArchive : @unchecked Swift::Sendable {
  final public var header: MapConductorPMTiles::PMTilesHeader {
    get
  }
  final public func metadata() throws -> Swift::String
  final public func getTile(z: Swift::Int, x: Swift::Int, y: Swift::Int) throws -> Foundation::Data?
  final public func getRawTile(tileId: Swift::Int64) throws -> Foundation::Data?
  final public func close()
  public static let maxZoom: Swift::Int
  public static func open(_ location: Swift::String, headers: [Swift::String : Swift::String] = [:]) throws -> MapConductorPMTiles::PMTilesArchive
  public static func open(source: any MapConductorPMTiles::PMTilesByteSource) throws -> MapConductorPMTiles::PMTilesArchive
  public static func zxyToTileId(z: Swift::Int, x: Swift::Int, y: Swift::Int) -> Swift::Int64
  @objc deinit
}
public struct PMTilesError : Swift::Error, Swift::CustomStringConvertible, Foundation::LocalizedError {
  public let message: Swift::String
  public init(_ message: Swift::String)
  public var description: Swift::String {
    get
  }
  public var errorDescription: Swift::String? {
    get
  }
}
public struct PMTilesChangedError : Swift::Error, Swift::CustomStringConvertible, Foundation::LocalizedError {
  public let message: Swift::String
  public init(_ message: Swift::String)
  public var description: Swift::String {
    get
  }
  public var errorDescription: Swift::String? {
    get
  }
}
public protocol PMTilesByteSource : AnyObject, Swift::Sendable {
  var key: Swift::String { get }
  func read(offset: Swift::Int64, length: Swift::Int) throws -> Foundation::Data
  func close()
}
extension MapConductorPMTiles::PMTilesByteSource {
  public func close()
}
public enum PMTilesByteSources {
  public static func of(_ location: Swift::String, headers: [Swift::String : Swift::String] = [:]) -> any MapConductorPMTiles::PMTilesByteSource
}
final public class FileSource : MapConductorPMTiles::PMTilesByteSource, @unchecked Swift::Sendable {
  final public let key: Swift::String
  public init(url: Foundation::URL)
  final public func read(offset: Swift::Int64, length: Swift::Int) throws -> Foundation::Data
  final public func close()
  @objc deinit
}
final public class HttpRangeSource : MapConductorPMTiles::PMTilesByteSource, @unchecked Swift::Sendable {
  final public var key: Swift::String {
    get
  }
  public init(url: Swift::String, headers: [Swift::String : Swift::String] = [:], timeout: Foundation::TimeInterval = 15)
  final public func read(offset: Swift::Int64, length: Swift::Int) throws -> Foundation::Data
  @objc deinit
}
public enum PMTilesTileType : Swift::UInt8, Swift::Sendable {
  case unknown
  case mvt
  case png
  case jpeg
  case webp
  case avif
  public var isRaster: Swift::Bool {
    get
  }
  public init?(rawValue: Swift::UInt8)
  public typealias RawValue = Swift::UInt8
  public var rawValue: Swift::UInt8 {
    get
  }
}
public enum PMTilesCompression : Swift::UInt8, Swift::Sendable {
  case unknown
  case none
  case gzip
  case brotli
  case zstd
  public init?(rawValue: Swift::UInt8)
  public typealias RawValue = Swift::UInt8
  public var rawValue: Swift::UInt8 {
    get
  }
}
public struct PMTilesHeader : Swift::Equatable, Swift::Sendable {
  public let rootDirectoryOffset: Swift::Int64
  public let rootDirectoryLength: Swift::Int64
  public let metadataOffset: Swift::Int64
  public let metadataLength: Swift::Int64
  public let leafDirectoryOffset: Swift::Int64
  public let leafDirectoryLength: Swift::Int64
  public let tileDataOffset: Swift::Int64
  public let tileDataLength: Swift::Int64
  public let addressedTilesCount: Swift::Int64
  public let tileEntriesCount: Swift::Int64
  public let tileContentsCount: Swift::Int64
  public let clustered: Swift::Bool
  public let internalCompression: MapConductorPMTiles::PMTilesCompression
  public let tileCompression: MapConductorPMTiles::PMTilesCompression
  public let tileType: MapConductorPMTiles::PMTilesTileType
  public let minZoom: Swift::Int
  public let maxZoom: Swift::Int
  public let minLongitude: Swift::Double
  public let minLatitude: Swift::Double
  public let maxLongitude: Swift::Double
  public let maxLatitude: Swift::Double
  public let centerZoom: Swift::Int
  public let centerLongitude: Swift::Double
  public let centerLatitude: Swift::Double
  public static let length: Swift::Int
  public static func parse(_ data: Foundation::Data) throws -> MapConductorPMTiles::PMTilesHeader
  public static func == (a: MapConductorPMTiles::PMTilesHeader, b: MapConductorPMTiles::PMTilesHeader) -> Swift::Bool
}
@_Concurrency::MainActor @preconcurrency public struct PMTilesRasterLayer : MapConductorCore::ViewBasedMapOverlay, Swift::Identifiable {
  @_Concurrency::MainActor @preconcurrency public let id: Swift::String
  @_Concurrency::MainActor @preconcurrency public init(_ state: MapConductorPMTiles::PMTilesRasterLayerState)
  @_Concurrency::MainActor @preconcurrency public init(state: MapConductorPMTiles::PMTilesRasterLayerState)
  @_Concurrency::MainActor @preconcurrency public init(url: Swift::String, headers: [Swift::String : Swift::String] = [:], tileSize: Swift::Int? = nil, opacity: Swift::Double = 1.0, visible: Swift::Bool = true, zIndex: Swift::Int = 0, attribution: Swift::String? = nil, onError: ((any Swift::Error) -> Swift::Void)? = nil)
  @_Concurrency::MainActor @preconcurrency public var body: some SwiftUICore::View {
    get
  }
  @_Concurrency::MainActor @preconcurrency public func append(to content: inout MapConductorCore::MapViewContent)
  public typealias Body = @_opaqueReturnTypeOf("$s19MapConductorPMTiles0C11RasterLayerV4bodyQrvp", 0) __
  public typealias ID = Swift::String
}
final public class PMTilesRasterLayerState : Combine::ObservableObject {
  final public let url: Swift::String
  final public let headers: [Swift::String : Swift::String]
  @Combine::Published<MapConductorPMTiles::PMTilesHeader?> @_projectedValueProperty($header) final public var header: MapConductorPMTiles::PMTilesHeader? {
    get
  }
  final public var $header: Combine::Published<MapConductorPMTiles::PMTilesHeader?>.Combine::Publisher {
    get
  }
  @Combine::Published<(any Swift::Error)?> @_projectedValueProperty($error) final public var error: (any Swift::Error)? {
    get
  }
  final public var $error: Combine::Published<(any Swift::Error)?>.Combine::Publisher {
    get
  }
  final public var onError: ((any Swift::Error) -> Swift::Void)?
  final public var opacity: Swift::Double {
    get
    set
  }
  final public var visible: Swift::Bool {
    get
    set
  }
  final public var zIndex: Swift::Int {
    get
    set
  }
  public init(url: Swift::String, headers: [Swift::String : Swift::String] = [:], tileSize: Swift::Int? = nil, opacity: Swift::Double = 1.0, visible: Swift::Bool = true, zIndex: Swift::Int = 0, attribution: Swift::String? = nil, onError: ((any Swift::Error) -> Swift::Void)? = nil)
  @objc deinit
  final public func close()
  public typealias ObjectWillChangePublisher = Combine::ObservableObjectPublisher
}
final public class PMTilesTileProvider : MapConductorCore::TileProvider {
  public init(archive: MapConductorPMTiles::PMTilesArchive) throws
  final public func renderTile(request: MapConductorCore::TileRequest) -> Foundation::Data?
  final public func renderTile(request: MapConductorCore::TileRequest, isCancelled _: () -> Swift::Bool) throws -> Foundation::Data?
  @objc deinit
}
extension MapConductorPMTiles::PMTilesTileType : Swift::Equatable {}
extension MapConductorPMTiles::PMTilesTileType : Swift::Hashable {}
extension MapConductorPMTiles::PMTilesTileType : Swift::RawRepresentable {}
extension MapConductorPMTiles::PMTilesCompression : Swift::Equatable {}
extension MapConductorPMTiles::PMTilesCompression : Swift::Hashable {}
extension MapConductorPMTiles::PMTilesCompression : Swift::RawRepresentable {}
extension MapConductorPMTiles::PMTilesRasterLayer : Swift::Sendable {}
