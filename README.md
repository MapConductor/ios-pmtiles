# MapConductor PMTiles

`ios-pmtiles` reads [PMTiles](https://github.com/protomaps/PMTiles) archives, spec versions 3 and 2
(v2 is deprecated upstream but still found; version 1 is refused) -- on the device
or straight from a server with HTTP `Range` requests -- and shows raster archives on any
MapConductor map view. It is the iOS counterpart of android-sdk's `android-pmtiles`.

## Features

- Reads the 127-byte v3 header, the root directory and leaf directories (kept in a 64-entry
  cache), so a session of panning settles into one range read per tile. A v2 archive's root
  directory sits in its first 512,000 bytes, and its zooms, bounds, tile type and compression
  come from its metadata JSON into the same `PMTilesHeader` (`specVersion` says which).
- Remote archives are read a range at a time; a server that ignores `Range` is refused rather
  than downloaded whole. The first answer's `ETag` is sent back with `If-Match`, so an archive
  replaced on the server is noticed and re-read instead of mixed with the old one.
- gzip-compressed directories and tiles are inflated with zlib.
- `PMTilesRasterLayer` serves PNG, JPEG or WebP tiles through the SDK's local tile server, with
  the zoom range from the header and the credit from the archive's `attribution` metadata.
- Vector (MVT) archives are drawn by `ios-vectortile`: name them in a style as
  `"url": "pmtiles://https://…/file.pmtiles"` or `"tiles": ["pmtiles://<archive>/{z}/{x}/{y}"]`.

## Installation

When developing inside the MapConductor SDK repository, add the local package:

```swift
dependencies: [
    .package(path: "../ios-pmtiles"),
]
```

For published artifacts:

```swift
dependencies: [
    .package(url: "https://github.com/MapConductor/ios-pmtiles", from: "1.5.0"),
]
```

Or with CocoaPods:

```ruby
pod "MapConductorPMTiles"
```

The module depends on `MapConductorCore` and links zlib.

## Basic Usage

A raster archive on any map:

```swift
import MapConductorPMTiles

GoogleMapView(state: state) {
    PMTilesRasterLayer(
        url: "https://pmtiles.io/usgs-mt-whitney-8-15-webp-512.pmtiles",
        attribution: "USGS"
    )
}
```

To own the layer's lifetime, keep a `PMTilesRasterLayerState` (for example as a `@StateObject`)
and pass it with `PMTilesRasterLayer(state:)`.

Reading tiles directly:

```swift
let archive = try PMTilesArchive.open("https://example.com/basemap.pmtiles") // does I/O
let tile = try archive.getTile(z: 14, x: 14552, y: 6451) // decompressed; nil = no tile
archive.close()
```

`getTile` returns nil where the archive has no tile and throws when the bytes cannot be read now
(the network), which callers should treat as "try again". Implement `PMTilesByteSource` to read
through your own HTTP stack.

## Tests

```bash
xcodebuild test -scheme mapconductor-pmtiles \
  -destination "platform=iOS Simulator,name=iPhone 17 Pro"
```

The fixture test compares every tile of an archive with its MBTiles twin. It runs when
`TEST_RUNNER_PMTILES_FIXTURE` names a directory holding `school.pmtiles` and
`school-expected.txt` (lines of `z/x/y md5` of the decompressed tile); a remote test runs when
`TEST_RUNNER_PMTILES_REMOTE` names an archive with leaf directories.
