import Combine
import Foundation
import ImageIO
import MapConductorCore
import SwiftUI

/**
 Shows a raster PMTiles archive (PNG, JPEG or WebP tiles) as a raster layer.

 Works on every map: the archive is read here and its tiles are handed to the
 map through the local tile server, like any other raster layer. Only the
 ranges a visible tile needs are read, so a remote archive can be any size;
 the server has to support HTTP `Range`.

 ```swift
 MapLibreMapView(state: state) {
     PMTilesRasterLayer(url: "https://example.com/terrain.pmtiles")
 }
 ```

 Or, to keep the layer across content rebuilds yourself, hold a
 ``PMTilesRasterLayerState`` and pass that.

 A vector archive (MVT tiles) has nothing to show here; give it to a vector
 tile layer as a `pmtiles://` source instead.
 */
public struct PMTilesRasterLayer: ViewBasedMapOverlay, Identifiable {
    public let id: String
    private let overlayState: PMTilesRasterLayerState
    /// What this declaration asked for, applied to the state from the view
    /// rather than while the content is being built.
    private let settings: Settings?
    /// Set when the state belongs to this declaration rather than the app.
    private let sharedKey: String?

    private struct Settings: Equatable {
        let opacity: Double
        let visible: Bool
        let zIndex: Int
    }

    public init(_ state: PMTilesRasterLayerState) {
        overlayState = state
        settings = nil
        sharedKey = nil
        id = state.rasterLayerState.id
    }

    public init(state: PMTilesRasterLayerState) {
        self.init(state)
    }

    /**
     - Parameters:
       - url: an `http(s)://` URL, a `file://` URL or a path on the device
       - headers: sent with every request for the archive
       - tileSize: the tiles' width in pixels; nil reads it from a tile
       - attribution: the credit to show; nil uses the archive's own
         `attribution` metadata
       - onError: told when the archive cannot be opened
     */
    public init(
        url: String,
        headers: [String: String] = [:],
        tileSize: Int? = nil,
        opacity: Double = 1.0,
        visible: Bool = true,
        zIndex: Int = 0,
        attribution: String? = nil,
        onError: ((Error) -> Void)? = nil
    ) {
        // The content is rebuilt on every change of the view around it; the
        // archive must not be reopened each time. The same arguments find the
        // same state for as long as a layer showing it is on screen.
        let key = SharedStates.key(url: url, headers: headers, tileSize: tileSize, attribution: attribution)
        let state = SharedStates.state(for: key) {
            PMTilesRasterLayerState(
                url: url,
                headers: headers,
                tileSize: tileSize,
                opacity: opacity,
                visible: visible,
                zIndex: zIndex,
                attribution: attribution
            )
        }
        state.onError = onError
        overlayState = state
        settings = Settings(opacity: opacity, visible: visible, zIndex: zIndex)
        sharedKey = key
        id = state.rasterLayerState.id
    }

    public var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onAppear {
                if let sharedKey { SharedStates.retain(sharedKey) }
                apply()
            }
            .onDisappear {
                if let sharedKey { SharedStates.release(sharedKey) }
            }
            .onChange(of: settings) { _ in apply() }
            .id(sharedKey ?? id)
    }

    private func apply() {
        guard let settings else { return }
        overlayState.opacity = settings.opacity
        overlayState.visible = settings.visible
        overlayState.zIndex = settings.zIndex
    }

    public func append(to content: inout MapViewContent) {
        content.rasterLayers.append(RasterLayer(state: overlayState.rasterLayerState))
    }
}

/**
 A raster PMTiles archive on a map: opens it off the main thread, serves its
 tiles through the local tile server, and shows them as a raster layer whose
 zoom range and credit come from the archive.
 */
public final class PMTilesRasterLayerState: ObservableObject {
    public let url: String
    public let headers: [String: String]

    /// The archive's header once it is open.
    @Published public private(set) var header: PMTilesHeader?
    /// Why the archive could not be opened, if it could not.
    @Published public private(set) var error: Error?

    public var onError: ((Error) -> Void)?

    public var opacity: Double {
        didSet { rasterLayerState.opacity = min(1.0, max(0.0, opacity)) }
    }

    public var visible: Bool {
        didSet { rasterLayerState.visible = visible && header != nil }
    }

    public var zIndex: Int {
        didSet { rasterLayerState.zIndex = zIndex }
    }

    let rasterLayerState: RasterLayerState

    private let routeId = "pmtiles-\(UUID().uuidString)"
    private let tileServer: LocalTileServer
    private let lock = NSLock()
    private var archive: PMTilesArchive?
    private var closed = false

    public init(
        url: String,
        headers: [String: String] = [:],
        tileSize: Int? = nil,
        opacity: Double = 1.0,
        visible: Bool = true,
        zIndex: Int = 0,
        attribution: String? = nil,
        onError: ((Error) -> Void)? = nil
    ) {
        self.url = url
        self.headers = headers
        self.opacity = opacity
        self.visible = visible
        self.zIndex = zIndex
        self.onError = onError
        let server = TileServerRegistry.get()
        tileServer = server
        let placeholderSize = tileSize ?? RasterLayerSource.defaultTileSize
        // Hidden until the archive says what it holds.
        rasterLayerState = RasterLayerState(
            source: .urlTemplate(
                template: server.urlTemplate(routeId: routeId, tileSize: placeholderSize),
                tileSize: placeholderSize,
                scheme: .XYZ
            ),
            opacity: min(1.0, max(0.0, opacity)),
            visible: false,
            zIndex: zIndex,
            id: "pmtiles-\(routeId)"
        )
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try Opened.open(url: url, headers: headers, tileSize: tileSize, attribution: attribution) }
            DispatchQueue.main.async {
                guard let self else {
                    if case .success(let opened) = result { opened.archive.close() }
                    return
                }
                self.finish(result)
            }
        }
    }

    deinit {
        close()
    }

    private func finish(_ result: Result<Opened, Error>) {
        switch result {
        case .failure(let failure):
            error = failure
            onError?(failure)
        case .success(let opened):
            lock.lock()
            if closed {
                lock.unlock()
                opened.archive.close()
                return
            }
            archive = opened.archive
            lock.unlock()
            tileServer.register(routeId: routeId, provider: opened.provider)
            let header = opened.archive.header
            rasterLayerState.source = .urlTemplate(
                template: tileServer.urlTemplate(routeId: routeId, tileSize: opened.tileSize),
                tileSize: opened.tileSize,
                minZoom: header.minZoom,
                maxZoom: header.maxZoom,
                attributionRules: opened.attribution.map { [AttributionRule(attribution: $0)] } ?? [],
                scheme: .XYZ
            )
            self.header = header
            rasterLayerState.visible = visible
        }
    }

    /// Stops serving the archive and closes it. The layer shows nothing after.
    public func close() {
        lock.lock()
        guard !closed else {
            lock.unlock()
            return
        }
        closed = true
        let opened = archive
        archive = nil
        lock.unlock()
        tileServer.unregister(routeId: routeId)
        opened?.close()
    }
}

/// An archive opened for a raster layer, with what the layer needs to know about it.
private struct Opened {
    let archive: PMTilesArchive
    let provider: PMTilesTileProvider
    let tileSize: Int
    let attribution: String?

    static func open(url: String, headers: [String: String], tileSize: Int?, attribution: String?) throws -> Opened {
        let archive = try PMTilesArchive.open(url, headers: headers)
        do {
            let provider = try PMTilesTileProvider(archive: archive)
            let credit = attribution ?? {
                guard
                    let text = try? archive.metadata(),
                    let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
                    let value = object["attribution"] as? String,
                    !value.trimmingCharacters(in: .whitespaces).isEmpty
                else { return nil }
                return value
            }()
            return Opened(
                archive: archive,
                provider: provider,
                tileSize: tileSize ?? measureTileSize(archive) ?? defaultTileSize,
                attribution: credit
            )
        } catch {
            archive.close()
            throw error
        }
    }

    /// The width of the tile at the archive's centre, or of the world tile.
    private static func measureTileSize(_ archive: PMTilesArchive) -> Int? {
        let header = archive.header
        let z = header.minZoom
        let n = 1 << z
        let x = min(n - 1, max(0, Int(((header.centerLongitude + 180.0) / 360.0) * Double(n))))
        let latRad = min(85.0511, max(-85.0511, header.centerLatitude)) * .pi / 180
        let y = min(n - 1, max(0, Int(((1.0 - log(tan(latRad) + 1.0 / cos(latRad)) / .pi) / 2.0) * Double(n))))
        guard
            let bytes = (try? archive.getTile(z: z, x: x, y: y)) ?? nil,
            let image = CGImageSourceCreateWithData(bytes as CFData, nil),
            let properties = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any],
            let width = properties[kCGImagePropertyPixelWidth] as? Int,
            width > 0
        else { return nil }
        return width
    }

    private static let defaultTileSize = 256
}

/// The states ``PMTilesRasterLayer/init(url:headers:tileSize:opacity:visible:zIndex:attribution:onError:)``
/// shares between rebuilds of the same declaration.
private enum SharedStates {
    private static let lock = NSLock()
    private static var states: [String: (state: PMTilesRasterLayerState, users: Int)] = [:]

    static func key(url: String, headers: [String: String], tileSize: Int?, attribution: String?) -> String {
        let headerText = headers.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "&")
        return "\(url)|\(headerText)|\(tileSize.map(String.init) ?? "-")|\(attribution ?? "-")"
    }

    static func state(for key: String, make: () -> PMTilesRasterLayerState) -> PMTilesRasterLayerState {
        lock.lock()
        defer { lock.unlock() }
        if let existing = states[key] { return existing.state }
        let created = make()
        states[key] = (created, 0)
        return created
    }

    static func retain(_ key: String) {
        lock.lock()
        defer { lock.unlock() }
        states[key]?.users += 1
    }

    /// The last layer showing it went: the archive is closed and forgotten.
    static func release(_ key: String) {
        lock.lock()
        guard var entry = states[key] else {
            lock.unlock()
            return
        }
        entry.users -= 1
        if entry.users > 0 {
            states[key] = entry
            lock.unlock()
            return
        }
        states.removeValue(forKey: key)
        lock.unlock()
        entry.state.close()
    }
}
