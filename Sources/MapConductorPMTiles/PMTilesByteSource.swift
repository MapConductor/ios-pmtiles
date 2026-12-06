import Foundation

/// An archive could not be read, or is not one this reader understands.
///
/// Thrown both for a malformed archive and for a read that failed now (the
/// network); callers treat a thrown read as "try again", never as "no tile".
public struct PMTilesError: Error, CustomStringConvertible, LocalizedError {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }

    public var description: String { message }
    public var errorDescription: String? { message }
}

/// The archive on the server is no longer the one whose directories were read.
public struct PMTilesChangedError: Error, CustomStringConvertible, LocalizedError {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }

    public var description: String { message }
    public var errorDescription: String? { message }
}

/**
 Where the bytes of an archive come from: a range of it at a time.

 An archive is read in pieces -- the header and root directory once, then a
 leaf directory or a tile per request -- so a source never has to hold the
 whole file. Implement it to read through the app's own HTTP stack.
 */
public protocol PMTilesByteSource: AnyObject, Sendable {
    /// Identifies the archive, for caches shared between sources.
    var key: String { get }

    /**
     Reads `length` bytes starting at `offset`.

     - Throws: when the bytes cannot be read now; callers treat that as
       "try again", not as "no such tile"
     */
    func read(offset: Int64, length: Int) throws -> Data

    func close()
}

public extension PMTilesByteSource {
    func close() {}
}

/// Makes the source for a location.
public enum PMTilesByteSources {
    /**
     A source for `location`: an `http(s)://` URL, a `file://` URL, or a
     path on the device.

     - Parameter headers: sent with every HTTP request, for auth tokens
     */
    public static func of(_ location: String, headers: [String: String] = [:]) -> PMTilesByteSource {
        if location.hasPrefix("http://") || location.hasPrefix("https://") {
            return HttpRangeSource(url: location, headers: headers)
        }
        if location.hasPrefix("file://"), let url = URL(string: location) {
            return FileSource(url: url)
        }
        return FileSource(url: URL(fileURLWithPath: location))
    }
}

/// Reads an archive on the device.
public final class FileSource: PMTilesByteSource, @unchecked Sendable {
    private let url: URL
    public let key: String

    private let lock = NSLock()
    private var handle: FileHandle?
    private var size: UInt64 = 0

    public init(url: URL) {
        self.url = url
        self.key = url.standardizedFileURL.path
    }

    public func read(offset: Int64, length: Int) throws -> Data {
        lock.lock()
        defer { lock.unlock() }
        let file: FileHandle
        if let handle {
            file = handle
        } else {
            do {
                file = try FileHandle(forReadingFrom: url)
                size = try file.seekToEnd()
            } catch {
                throw PMTilesError("\(url.path) could not be opened: \(error.localizedDescription)")
            }
            handle = file
        }
        guard offset >= 0, UInt64(offset) < size, length > 0 else { return Data() }
        let available = Int(min(UInt64(length), size - UInt64(offset)))
        do {
            try file.seek(toOffset: UInt64(offset))
            let data = try file.read(upToCount: available) ?? Data()
            guard data.count == available else {
                throw PMTilesError("\(url.path) ended early at \(offset + Int64(data.count))")
            }
            return data
        } catch let error as PMTilesError {
            throw error
        } catch {
            throw PMTilesError("\(url.path) could not be read: \(error.localizedDescription)")
        }
    }

    public func close() {
        lock.lock()
        defer { lock.unlock() }
        try? handle?.close()
        handle = nil
    }
}

/**
 Reads an archive over HTTP with `Range` requests.

 The server has to honour ranges -- most object stores and CDNs do. One that
 answers 200 with the whole file is refused rather than downloaded: a basemap
 archive is tens of gigabytes.
 */
public final class HttpRangeSource: PMTilesByteSource, @unchecked Sendable {
    private let url: String
    private let headers: [String: String]
    private let timeout: TimeInterval
    public var key: String { url }

    private let lock = NSLock()
    /**
     The archive's ETag from the first answer. Later reads ask for the same
     version with `If-Match`, so a file replaced on the server is noticed
     rather than read as a mixture of the two.
     */
    private var etag: String?

    /// Ranges are never worth caching by URL: every request names the same
    /// URL with a different range.
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpMaximumConnectionsPerHost = 8
        return URLSession(configuration: configuration)
    }()

    public init(url: String, headers: [String: String] = [:], timeout: TimeInterval = 15) {
        self.url = url
        self.headers = headers
        self.timeout = timeout
    }

    /// Starts over with whatever version the server has now.
    func forgetVersion() {
        lock.lock()
        etag = nil
        lock.unlock()
    }

    public func read(offset: Int64, length: Int) throws -> Data {
        guard length > 0 else { return Data() }
        guard let target = URL(string: url) ?? url
            .addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed)
            .flatMap(URL.init(string:))
        else { throw PMTilesError("not a URL: \(url)") }
        var request = URLRequest(url: target, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        request.setValue("bytes=\(offset)-\(offset + Int64(length) - 1)", forHTTPHeaderField: "Range")
        // The ranges are compressed already (or are images); asking for gzip
        // only makes some servers drop Range.
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        lock.lock()
        let known = etag
        lock.unlock()
        if let known { request.setValue(known, forHTTPHeaderField: "If-Match") }

        let (body, response) = try Self.send(request)
        switch response.statusCode {
        case 206:
            lock.lock()
            if etag == nil,
               let tag = response.value(forHTTPHeaderField: "ETag"),
               !tag.hasPrefix("W/")
            {
                etag = tag
            }
            lock.unlock()
            return body
        case 200:
            // A file shorter than the range asked for comes back whole from
            // some servers; anything longer means the server ignored the range.
            let total = response.expectedContentLength >= 0
                ? response.expectedContentLength
                : Int64(body.count)
            if total <= offset + Int64(length) {
                guard offset < Int64(body.count) else { return Data() }
                let end = min(body.count, Int(offset) + length)
                return body.subdata(in: Int(offset)..<end)
            }
            throw PMTilesError("\(url) does not support HTTP Range requests")
        case 416:
            return Data()
        case 412:
            throw PMTilesChangedError("\(url) changed on the server while it was being read")
        default:
            throw PMTilesError("HTTP \(response.statusCode) for \(url)")
        }
    }

    private static func send(_ request: URLRequest) throws -> (Data, HTTPURLResponse) {
        let done = DispatchSemaphore(value: 0)
        var result: Result<(Data, HTTPURLResponse), Error> = .failure(PMTilesError("no answer"))
        let task = session.dataTask(with: request) { data, response, error in
            if let error {
                result = .failure(PMTilesError("\(request.url?.absoluteString ?? "") could not be read: \(error.localizedDescription)"))
            } else if let http = response as? HTTPURLResponse {
                result = .success((data ?? Data(), http))
            } else {
                result = .failure(PMTilesError("not an HTTP answer from \(request.url?.absoluteString ?? "")"))
            }
            done.signal()
        }
        task.resume()
        done.wait()
        return try result.get()
    }
}
