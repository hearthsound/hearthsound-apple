// SPDX-License-Identifier: MPL-2.0
// ByteSources: ranged, linear and local-file sources for the audio decoder.
import Darwin
import Foundation
import HSModel
import HSRestAPI
import HSTransport

/// A source for a stored file, fetched in 1 MiB range requests into a local file.
package final class RangedSource: ByteSource, @unchecked Sendable {
    /// Random access over a known total length.
    package let isRandomAccess = true

    private static let chunkSize: Int64 = 1 << 20

    private let http: HTTPClient
    private let request: URLRequest
    private let file: SparseFile
    private let onComplete: (@Sendable (URL) -> Void)?
    private let lock = NSLock()
    private var fetchTask: Task<Void, Never>?
    private var currentStream: HTTPStream?
    private var jumpTarget: Int64?
    private var closed = false
    private var etag: String?
    private var hasReceivedResponse = false
    private var didComplete = false

    /// Creates a ranged source and starts its fetcher.
    ///
    /// - Parameters:
    ///   - request: The stream request; range headers are added per request.
    ///   - http: The HTTP client used to fetch ranges.
    ///   - file: The local file holding the received ranges.
    ///   - onComplete: Called once with the file's URL when every byte arrived, before the file can be removed.
    package init(
        request: URLRequest,
        http: HTTPClient,
        file: SparseFile,
        onComplete: (@Sendable (URL) -> Void)? = nil
    ) {
        self.request = request
        self.http = http
        self.file = file
        self.onComplete = onComplete
        file.onDemand = { [weak self] offset in
            self?.requestJump(to: offset)
        }
        fetchTask = Task { [weak self] in
            await self?.run()
        }
    }

    /// The number of received bytes.
    package var receivedBytes: Int64 { file.receivedBytes }

    /// Whether every byte of the file was received.
    package var isComplete: Bool { file.isComplete }

    /// Blocks until the total length is known and returns it.
    package func length() throws -> Int64 {
        try file.waitForLength()
    }

    /// Reads bytes at a song offset, waiting for the fetcher when needed.
    package func read(
        at offset: Int64,
        into buffer: UnsafeMutableRawBufferPointer,
        isCancelled: @Sendable () -> Bool
    ) throws -> Int {
        try file.read(at: offset, into: buffer, isCancelled: isCancelled)
    }

    /// Wakes blocked readers so they can recheck cancellation.
    package func wakeReaders() {
        file.wakeReaders()
    }

    /// Wakes blocked readers with `HSError.cancelled` and removes the file.
    package func close() {
        lock.lock()
        if closed {
            lock.unlock()
            file.close()
            return
        }
        closed = true
        let task = fetchTask
        fetchTask = nil
        let stream = currentStream
        currentStream = nil
        lock.unlock()
        task?.cancel()
        stream?.cancel()
        file.close()
    }

    /// Whether the source was closed.
    private var isClosed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return closed
    }

    /// Records that a reader wants a different offset fetched next.
    private func requestJump(to offset: Int64) {
        lock.lock()
        if !closed {
            jumpTarget = offset
        }
        lock.unlock()
    }

    /// Takes the next requested jump, when one is pending.
    private func takeJumpTarget() -> Int64? {
        lock.lock()
        defer { lock.unlock() }
        let target = jumpTarget
        jumpTarget = nil
        return target
    }

    /// Runs the fetch loop until the file is complete, a failure is recorded,
    /// or the source is closed.
    private func run() async {
        var cursor: Int64 = 0
        while !isClosed {
            if let target = takeJumpTarget() {
                if let total = file.knownTotal(), target >= total { continue }
                if file.isCovered(offset: target) { continue }
                guard let next = await fetch(startingAt: target) else { return }
                cursor = next
                continue
            }
            var total = file.knownTotal()
            if let start = file.nextMissingOffset(from: cursor, limit: total) {
                guard let next = await fetch(startingAt: start) else { return }
                cursor = next
                continue
            }
            cursor = 0
            total = file.knownTotal()
            if let start = file.nextMissingOffset(from: cursor, limit: total) {
                guard let next = await fetch(startingAt: start) else { return }
                cursor = next
                continue
            }
            file.markCompleteIfCovered()
            if file.isComplete {
                reportComplete()
            }
            return
        }
    }

    /// Tells the owner once that every byte arrived, before the source can remove the file.
    private func reportComplete() {
        lock.lock()
        let callback = didComplete ? nil : onComplete
        didComplete = true
        lock.unlock()
        callback?(file.url)
    }

    /// Fetches one range starting at an offset; returns the next cursor, or nil to stop.
    private func fetch(startingAt start: Int64) async -> Int64? {
        if isClosed { return nil }
        var request = self.request
        request.setValue(
            "bytes=\(start)-\(start + Self.chunkSize - 1)",
            forHTTPHeaderField: "Range"
        )
        let state = requestState()
        if !state.first, let currentETag = state.etag {
            request.setValue(currentETag, forHTTPHeaderField: "If-Range")
        }

        do {
            let stream = try await http.stream(for: request)
            guard attachStream(stream) else {
                stream.cancel()
                return nil
            }
            defer { clearCurrentStream(stream) }

            let response = stream.response
            switch response.statusCode {
            case 206:
                guard let range = Self.contentRange(from: response) else {
                    stream.cancel()
                    file.markFailure(.decoding)
                    return nil
                }
                noteResponse(etag: HTTPHeaderLookup.value("ETag", in: response))
                guard file.setTotal(range.total) else {
                    stream.cancel()
                    file.markFailure(.sourceReplaced)
                    return nil
                }
                var offset = range.start
                for try await chunk in stream.chunks {
                    if chunk.isEmpty { continue }
                    try file.write(chunk, at: offset)
                    offset += Int64(chunk.count)
                }
                return offset
            case 200:
                if !state.first {
                    stream.cancel()
                    file.markFailure(.sourceReplaced)
                    return nil
                }
                guard let lengthText = HTTPHeaderLookup.value("Content-Length", in: response),
                      let total = Int64(lengthText.trimmingCharacters(in: .whitespaces)),
                      total >= 0
                else {
                    stream.cancel()
                    file.markFailure(.decoding)
                    return nil
                }
                noteResponse(etag: nil)
                guard file.setTotal(total) else {
                    stream.cancel()
                    file.markFailure(.sourceReplaced)
                    return nil
                }
                var offset: Int64 = 0
                for try await chunk in stream.chunks {
                    if chunk.isEmpty { continue }
                    try file.write(chunk, at: offset)
                    offset += Int64(chunk.count)
                }
                return offset
            default:
                stream.cancel()
                file.markFailure(RestClient.failure(for: response))
                return nil
            }
        } catch let error as HSError {
            if error == .cancelled && isClosed { return nil }
            file.markFailure(error)
            return nil
        } catch {
            if isClosed { return nil }
            file.markFailure(.unreachable)
            return nil
        }
    }

    /// Returns whether this is the first response and the stored ETag.
    private func requestState() -> (first: Bool, etag: String?) {
        lock.lock()
        defer { lock.unlock() }
        return (!hasReceivedResponse, etag)
    }

    /// Records that a response arrived and keeps the first ETag.
    private func noteResponse(etag newETag: String?) {
        lock.lock()
        if etag == nil, let newETag {
            etag = newETag
        }
        hasReceivedResponse = true
        lock.unlock()
    }

    /// Attaches the active stream unless the source closed meanwhile.
    private func attachStream(_ stream: HTTPStream) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if closed { return false }
        currentStream = stream
        return true
    }

    /// Clears the tracked stream once a fetch finishes.
    private func clearCurrentStream(_ stream: HTTPStream) {
        lock.lock()
        if currentStream === stream {
            currentStream = nil
        }
        lock.unlock()
    }

    /// One parsed `Content-Range` header.
    private struct ContentRange {
        let start: Int64
        let end: Int64
        let total: Int64
    }

    /// Parses `Content-Range: bytes start-end/total`.
    private static func contentRange(from response: HTTPURLResponse) -> ContentRange? {
        guard let header = HTTPHeaderLookup.value("Content-Range", in: response) else {
            return nil
        }
        let parts = header.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        guard parts.count == 2, parts[0].lowercased() == "bytes" else { return nil }
        let rangeAndTotal = parts[1].split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard rangeAndTotal.count == 2, let total = Int64(rangeAndTotal[1]) else { return nil }
        let bounds = rangeAndTotal[0].split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard bounds.count == 2, let start = Int64(bounds[0]), let end = Int64(bounds[1]) else {
            return nil
        }
        return ContentRange(start: start, end: end, total: total)
    }
}

/// A linear source for a transcode or a growing stream, appended to a local file.
package final class LinearSource: ByteSource, @unchecked Sendable {
    /// Linear sources do not support random access.
    package let isRandomAccess = false

    private let http: HTTPClient
    private let request: URLRequest
    private let file: SparseFile
    private let onComplete: (@Sendable (URL) -> Void)?
    private let lock = NSLock()
    private var fetchTask: Task<Void, Never>?
    private var currentStream: HTTPStream?
    private var closed = false

    /// Creates a linear source and starts its fetcher.
    ///
    /// The request timeout is raised to 200 seconds, longer than the server
    /// holds a pending stream.
    ///
    /// - Parameters:
    ///   - request: The stream request.
    ///   - http: The HTTP client used to fetch the stream.
    ///   - file: The local file holding the appended bytes.
    ///   - onComplete: Called once with the file's URL when the stream ended cleanly, before the file can be removed.
    package init(
        request: URLRequest,
        http: HTTPClient,
        file: SparseFile,
        onComplete: (@Sendable (URL) -> Void)? = nil
    ) {
        var request = request
        request.timeoutInterval = 200
        self.request = request
        self.http = http
        self.file = file
        self.onComplete = onComplete
        fetchTask = Task { [weak self] in
            await self?.run()
        }
    }

    /// The number of appended bytes.
    package var receivedBytes: Int64 { file.receivedBytes }

    /// Whether the stream ended cleanly.
    package var isComplete: Bool { file.isComplete }

    /// Linear sources have no known length.
    package func length() throws -> Int64 {
        throw HSError.invalid(detail: "The source has no known length.")
    }

    /// Reads bytes up to the received end, waiting for more.
    package func read(
        at offset: Int64,
        into buffer: UnsafeMutableRawBufferPointer,
        isCancelled: @Sendable () -> Bool
    ) throws -> Int {
        try file.read(at: offset, into: buffer, isCancelled: isCancelled)
    }

    /// Wakes blocked readers so they can recheck cancellation.
    package func wakeReaders() {
        file.wakeReaders()
    }

    /// Wakes blocked readers with `HSError.cancelled` and removes the file.
    package func close() {
        lock.lock()
        if closed {
            lock.unlock()
            file.close()
            return
        }
        closed = true
        let task = fetchTask
        fetchTask = nil
        let stream = currentStream
        currentStream = nil
        lock.unlock()
        task?.cancel()
        stream?.cancel()
        file.close()
    }

    /// Whether the source was closed.
    private var isClosed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return closed
    }

    /// Fetches the stream once and appends its chunks until it ends or fails.
    private func run() async {
        do {
            let stream = try await http.stream(for: request)
            guard attachStream(stream) else {
                stream.cancel()
                return
            }
            defer { clearCurrentStream(stream) }

            guard (200..<300).contains(stream.response.statusCode) else {
                stream.cancel()
                file.markFailure(RestClient.failure(for: stream.response))
                return
            }
            var offset: Int64 = 0
            for try await chunk in stream.chunks {
                if chunk.isEmpty { continue }
                try file.write(chunk, at: offset)
                offset += Int64(chunk.count)
            }
            // A close or a cancelled task ends the stream cleanly; that file is cut off, not complete.
            guard !isClosed else { return }
            file.markComplete(total: offset)
            onComplete?(file.url)
        } catch let error as HSError {
            if error == .cancelled && isClosed { return }
            file.markFailure(error)
        } catch {
            if isClosed { return }
            file.markFailure(.unreachable)
        }
    }

    /// Attaches the active stream unless the source closed meanwhile.
    private func attachStream(_ stream: HTTPStream) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if closed { return false }
        currentStream = stream
        return true
    }

    /// Clears the tracked stream once the fetch finishes.
    private func clearCurrentStream(_ stream: HTTPStream) {
        lock.lock()
        if currentStream === stream {
            currentStream = nil
        }
        lock.unlock()
    }
}

/// A kept song's local file: random access over a file that stays on disk.
///
/// Closing the source closes its descriptor and leaves the file; a file removed while it plays stays readable.
package final class FileSource: ByteSource, @unchecked Sendable {
    /// Kept files support random access.
    package let isRandomAccess = true

    private let lock = NSLock()
    private let size: Int64
    private var descriptor: Int32

    /// Opens a kept file.
    ///
    /// - Parameter url: The kept file's location.
    /// - Throws: `HSError.invalid` when the file cannot be opened.
    package init(url: URL) throws {
        let opened = open(url.path, O_RDONLY)
        guard opened >= 0 else {
            throw HSError.invalid(detail: "The kept song could not be opened.")
        }
        var status = stat()
        guard fstat(opened, &status) == 0 else {
            _ = Darwin.close(opened)
            throw HSError.invalid(detail: "The kept song could not be read.")
        }
        descriptor = opened
        size = Int64(status.st_size)
    }

    deinit {
        if descriptor >= 0 {
            _ = Darwin.close(descriptor)
        }
    }

    /// The file's size in bytes.
    package var receivedBytes: Int64 { size }

    /// Every byte is present.
    package var isComplete: Bool { true }

    /// The file's size in bytes.
    package func length() throws -> Int64 {
        size
    }

    /// Reads bytes at an offset; returns 0 at the end of the file.
    package func read(
        at offset: Int64,
        into buffer: UnsafeMutableRawBufferPointer,
        isCancelled: @Sendable () -> Bool
    ) throws -> Int {
        guard offset >= 0 else {
            throw HSError.invalid(detail: "The read offset is negative.")
        }
        guard buffer.count > 0, let base = buffer.baseAddress else { return 0 }
        if offset >= size { return 0 }
        lock.lock()
        defer { lock.unlock() }
        guard descriptor >= 0 else { throw HSError.cancelled }
        let count = Int(min(Int64(buffer.count), size - offset))
        while true {
            if isCancelled() { throw HSError.cancelled }
            let result = pread(descriptor, base, count, off_t(offset))
            if result < 0 {
                if errno == EINTR { continue }
                throw HSError.decoding
            }
            return result
        }
    }

    /// Kept files never wait for more bytes.
    package func wakeReaders() {}

    /// Closes the descriptor and leaves the file.
    package func close() {
        lock.lock()
        let opened = descriptor
        descriptor = -1
        lock.unlock()
        if opened >= 0 {
            _ = Darwin.close(opened)
        }
    }
}
