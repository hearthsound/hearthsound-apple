// SPDX-License-Identifier: MPL-2.0
// ByteSourceTests: ranged reads out of order, If-Range replacement, and close waking a reader.
import Foundation
import HSModel
import HSPlayback
import HSTestSupport
import HSTransport
import Testing

/// Runs blocking work on its own thread and returns its result.
///
/// Byte source reads block until a download delivers the bytes. The download
/// needs a thread of Swift's shared pool, so blocking a pool thread can
/// deadlock on machines with few cores.
///
/// - Parameter work: The blocking work to run.
/// - Returns: The value returned by `work`.
/// - Throws: The error thrown by `work`.
private func onOwnThread<Value: Sendable>(
    _ work: @escaping @Sendable () throws -> Value
) async throws -> Value {
    try await withCheckedThrowingContinuation { continuation in
        Thread.detachNewThread {
            continuation.resume(with: Result { try work() })
        }
    }
}

/// Reads exactly `count` bytes (or less at the end) through the byte source.
private func readBytes(
    _ source: any ByteSource,
    offset: Int64,
    count: Int
) async throws -> Data {
    try await onOwnThread {
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: count, alignment: 1)
        defer { buffer.deallocate() }
        var read = 0
        while read < count {
            let slice = UnsafeMutableRawBufferPointer(
                start: buffer.baseAddress!.advanced(by: read),
                count: count - read
            )
            let result = try source.read(at: offset + Int64(read), into: slice)
            if result == 0 { break }
            read += result
        }
        return Data(bytes: buffer.baseAddress!, count: read)
    }
}

/// Parses a `Range: bytes=start-end` header.
private func parseRange(_ header: String?) -> (Int64, Int64)? {
    guard let header, header.hasPrefix("bytes=") else { return nil }
    let spec = header.dropFirst("bytes=".count)
    let parts = spec.split(separator: "-", maxSplits: 1)
    guard parts.count == 2, let start = Int64(parts[0]), let end = Int64(parts[1]) else {
        return nil
    }
    return (start, end)
}

/// A deterministic byte pattern.
private func makePattern(count: Int) -> Data {
    var bytes = [UInt8](repeating: 0, count: count)
    for index in 0..<count {
        bytes[index] = UInt8(truncatingIfNeeded: (index &* 31) &+ 7)
    }
    return Data(bytes)
}

/// A thread-safe result of a detached read.
private final class ReadProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Data?
    private var failure: HSError?

    /// The read bytes, when the read succeeded.
    var data: Data? {
        lock.withLock { value }
    }

    /// The read error, when the read failed.
    var error: HSError? {
        lock.withLock { failure }
    }

    /// Records a successful read.
    func set(data: Data) {
        lock.withLock { value = data }
    }

    /// Records a failed read.
    func set(error: HSError) {
        lock.withLock { failure = error }
    }
}

/// Records the completions reported by a source.
private final class CompletionProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [URL] = []

    /// The files reported complete, in order.
    var files: [URL] {
        lock.withLock { urls }
    }

    /// Records one completion.
    func record(_ url: URL) {
        lock.withLock { urls.append(url) }
    }
}

@Suite("ByteSources")
struct ByteSourceTests {
    /// Checks a linear source closed while its stream is still arriving is not reported complete.
    @Test func closedLinearSourceReportsNoCompletion() async throws {
        let original = makePattern(count: 200_000)
        let chunks = stride(from: 0, to: original.count, by: 40_000).map { offset in
            StubResponse.Chunk(
                original.subdata(in: offset..<min(offset + 40_000, original.count)),
                delay: .milliseconds(60)
            )
        }
        let server = StubServer { _ in
            StubResponse.chunks(chunks, status: 200, headers: ["Content-Type": "audio/ogg"])
        }
        defer { server.stop() }
        let client = HTTPClient(log: HSLog { _, _ in })
        defer { client.invalidate() }
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("hs-linear-\(UUID().uuidString)")
        let sparse = try SparseFile(url: fileURL)
        let probe = CompletionProbe()
        let source = LinearSource(
            request: URLRequest(url: server.baseURL.appendingPathComponent("stream")),
            http: client,
            file: sparse,
            onComplete: { url in probe.record(url) }
        )
        let deadline = ContinuousClock.now.advanced(by: .seconds(20))
        while source.receivedBytes == 0 && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(source.receivedBytes > 0)
        #expect(source.receivedBytes < Int64(original.count))
        source.close()
        try? await Task.sleep(for: .milliseconds(300))
        #expect(probe.files.isEmpty, "a cut-off stream was reported complete")
    }

    /// Checks a kept file stays readable after the file is deleted, and closing it leaves the file.
    @Test func fileSourceReadsAfterDeletion() async throws {
        let original = makePattern(count: 1000)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("hs-kept-\(UUID().uuidString)")
        try original.write(to: url)
        let source = try FileSource(url: url)
        try FileManager.default.removeItem(at: url)
        let head = try await readBytes(source, offset: 0, count: 100)
        #expect(head == original.subdata(in: 0..<100))
        let length = try await onOwnThread { try source.length() }
        #expect(length == 1000)
        #expect(source.isComplete)
        #expect(source.receivedBytes == 1000)
        source.close()

        let other = FileManager.default.temporaryDirectory
            .appendingPathComponent("hs-kept-\(UUID().uuidString)")
        try original.write(to: other)
        let second = try FileSource(url: other)
        second.close()
        #expect(FileManager.default.fileExists(atPath: other.path), "closing deleted the kept file")
    }

    /// Checks a ranged source reports its file complete once when every byte arrived.
    @MainActor
    @Test func rangedSourceReportsCompletionOnce() async throws {
        let original = makePattern(count: 150_000)
        let server = StubServer { request in
            guard let (requestedStart, requestedEnd) = parseRange(request.header("range")) else {
                return StubResponse.data(original, status: 200, headers: ["Content-Type": "audio/flac"])
            }
            let end = min(min(requestedEnd, requestedStart + 999_999), Int64(original.count - 1))
            let body = original.subdata(in: Int(requestedStart)..<Int(end + 1))
            return StubResponse.data(body, status: 206, headers: [
                "Content-Type": "audio/flac",
                "Content-Range": "bytes \(requestedStart)-\(end)/\(original.count)",
                "ETag": "\"v1\"",
                "Accept-Ranges": "bytes",
            ])
        }
        defer { server.stop() }
        let client = HTTPClient(log: HSLog { _, _ in })
        defer { client.invalidate() }
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("hs-complete-\(UUID().uuidString)")
        let sparse = try SparseFile(url: fileURL)
        let probe = CompletionProbe()
        let source = RangedSource(
            request: URLRequest(url: server.baseURL.appendingPathComponent("stream")),
            http: client,
            file: sparse,
            onComplete: { url in probe.record(url) }
        )
        defer { source.close() }
        _ = try await readBytes(source, offset: 0, count: 10)

        let deadline = ContinuousClock.now.advanced(by: .seconds(20))
        while !source.isComplete && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(source.isComplete)
        while probe.files.isEmpty && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(probe.files.count == 1)
        #expect(probe.files.first?.lastPathComponent == fileURL.lastPathComponent)
        #expect(FileManager.default.fileExists(atPath: fileURL.path))
        try? await Task.sleep(for: .milliseconds(60))
        #expect(probe.files.count == 1, "completion was reported more than once")
    }

    /// Checks out-of-order ranged reads equal the original bytes.
    @Test func rangedReadsOutOfOrderMatchOriginal() async throws {
        let original = makePattern(count: 200_000)
        let server = StubServer { request in
            guard let (requestedStart, requestedEnd) = parseRange(request.header("range")) else {
                return StubResponse.data(original, status: 200, headers: ["Content-Type": "audio/flac"])
            }
            let start = min(requestedStart, Int64(original.count))
            let end = min(min(requestedEnd, requestedStart + 49_999), Int64(original.count - 1))
            let body = original.subdata(in: Int(start)..<Int(end + 1))
            return StubResponse.data(
                body,
                status: 206,
                headers: [
                    "Content-Type": "audio/flac",
                    "Content-Range": "bytes \(start)-\(end)/\(original.count)",
                    "ETag": "\"v1\"",
                    "Accept-Ranges": "bytes",
                ]
            )
        }
        defer { server.stop() }
        let client = HTTPClient(log: HSLog { _, _ in })
        defer { client.invalidate() }
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("hs-ranged-\(UUID().uuidString)")
        let sparse = try SparseFile(url: fileURL)
        let request = URLRequest(url: server.baseURL.appendingPathComponent("stream"))
        let source = RangedSource(request: request, http: client, file: sparse)
        defer { source.close() }

        let length = try await onOwnThread { try source.length() }
        #expect(length == Int64(original.count))

        let tail = try await readBytes(source, offset: 150_000, count: 10_000)
        #expect(tail == original.subdata(in: 150_000..<160_000))

        let middle = try await readBytes(source, offset: 20_000, count: 70_000)
        #expect(middle == original.subdata(in: 20_000..<90_000))

        for offset in stride(from: 0, to: original.count, by: 30_000) {
            let count = min(30_000, original.count - offset)
            let chunk = try await readBytes(source, offset: Int64(offset), count: count)
            #expect(chunk == original.subdata(in: offset..<(offset + count)), "offset \(offset)")
        }

        await poll { source.isComplete }
        #expect(source.isComplete)
        #expect(source.receivedBytes == Int64(original.count))
    }

    /// Checks a 200 answer after If-Range fails the source with sourceReplaced
    /// while already received bytes stay readable.
    @Test func ifRange200IsSourceReplaced() async throws {
        let original = makePattern(count: 1000)
        let server = StubServer { request in
            if request.header("if-range") != nil {
                return StubResponse.data(original, status: 200, headers: ["Content-Type": "audio/flac"])
            }
            let body = original.subdata(in: 0..<100)
            return StubResponse.data(
                body,
                status: 206,
                headers: [
                    "Content-Type": "audio/flac",
                    "Content-Range": "bytes 0-99/\(original.count)",
                    "ETag": "\"v1\"",
                ]
            )
        }
        defer { server.stop() }
        let client = HTTPClient(log: HSLog { _, _ in })
        defer { client.invalidate() }
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("hs-ifrange-\(UUID().uuidString)")
        let sparse = try SparseFile(url: fileURL)
        let request = URLRequest(url: server.baseURL.appendingPathComponent("stream"))
        let source = RangedSource(request: request, http: client, file: sparse)
        defer { source.close() }

        let first = try await readBytes(source, offset: 0, count: 100)
        #expect(first == original.subdata(in: 0..<100))

        var caught: HSError?
        do {
            _ = try await readBytes(source, offset: 200, count: 10)
        } catch let error as HSError {
            caught = error
        }
        #expect(caught == .sourceReplaced)

        // Already received bytes stay readable after the failure.
        let retained = try await readBytes(source, offset: 10, count: 10)
        #expect(retained == original.subdata(in: 10..<20))

        let requests = server.requests
        #expect(requests.count >= 2)
        #expect(requests[0].header("if-range") == nil)
        #expect(requests[1].header("if-range") == "\"v1\"")
    }

    /// Checks close wakes a blocked read with HSError.cancelled and removes the file.
    @Test func closeWakesBlockedRead() async throws {
        let server = StubServer { _ in
            StubResponse(
                status: 206,
                headers: [
                    "Content-Type": "audio/flac",
                    "Content-Range": "bytes 0-99/1000",
                    "ETag": "\"v1\"",
                ],
                body: .chunks([
                    .init(Data(repeating: 7, count: 100), delay: .seconds(60)),
                ])
            )
        }
        defer { server.stop() }
        let client = HTTPClient(log: HSLog { _, _ in })
        defer { client.invalidate() }
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("hs-close-\(UUID().uuidString)")
        let sparse = try SparseFile(url: fileURL)
        let request = URLRequest(url: server.baseURL.appendingPathComponent("stream"))
        let source = RangedSource(request: request, http: client, file: sparse)

        let probe = ReadProbe()
        let reader = Task.detached {
            do {
                let data = try await readBytes(source, offset: 0, count: 10)
                probe.set(data: data)
            } catch let error as HSError {
                probe.set(error: error)
            } catch {
                probe.set(error: .unreachable)
            }
        }

        await poll { !server.requests.isEmpty }
        try? await Task.sleep(for: .milliseconds(40))
        #expect(probe.data == nil)
        #expect(probe.error == nil)

        source.close()
        await poll { probe.error != nil }
        #expect(probe.error == .cancelled)
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
        reader.cancel()
    }

    /// A read at the known total returns 0 before the rest of the file arrives.
    @Test func readAtKnownTotalReturnsZeroWhileIncomplete() throws {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("hs-end-\(UUID().uuidString)")
        let sparse = try SparseFile(url: fileURL)
        defer { sparse.close() }
        #expect(sparse.setTotal(1000))
        #expect(!sparse.isComplete)
        var buffer = [UInt8](repeating: 0, count: 16)
        let count = try buffer.withUnsafeMutableBytes { raw in
            try sparse.read(at: 1000, into: raw)
        }
        #expect(count == 0)
    }

    /// After a high offset read, later Range headers move forward before filling the gap.
    @Test func forwardSeekFetchesAheadBeforeGap() async throws {
        let original = makePattern(count: 500_000)
        let server = StubServer { request in
            guard let (requestedStart, requestedEnd) = parseRange(request.header("range")) else {
                return StubResponse.data(original, status: 200, headers: ["Content-Type": "audio/flac"])
            }
            let start = min(requestedStart, Int64(original.count))
            let end = min(min(requestedEnd, requestedStart + 49_999), Int64(original.count - 1))
            let body = original.subdata(in: Int(start)..<Int(end + 1))
            let delay: Duration = start == 0 ? .milliseconds(120) : .zero
            return StubResponse.chunks(
                [.init(body, delay: delay)],
                status: 206,
                headers: [
                    "Content-Type": "audio/flac",
                    "Content-Range": "bytes \(start)-\(end)/\(original.count)",
                    "ETag": "\"v1\"",
                    "Accept-Ranges": "bytes",
                ]
            )
        }
        defer { server.stop() }
        let client = HTTPClient(log: HSLog { _, _ in })
        defer { client.invalidate() }
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("hs-forward-\(UUID().uuidString)")
        let sparse = try SparseFile(url: fileURL)
        let request = URLRequest(url: server.baseURL.appendingPathComponent("stream"))
        let source = RangedSource(request: request, http: client, file: sparse)
        defer { source.close() }

        let probe = ReadProbe()
        let reader = Task.detached {
            do {
                let data = try await readBytes(source, offset: 400_000, count: 1000)
                probe.set(data: data)
            } catch let error as HSError {
                probe.set(error: error)
            } catch {
                probe.set(error: .unreachable)
            }
        }
        // The source starts at 0 by itself, before or after the read asks for 400,000. Either way the part after that comes next, not the gap.
        let starts = { @Sendable in server.requests.compactMap { parseRange($0.header("range"))?.0 } }
        await poll { starts().contains(450_000) }
        await poll { probe.data != nil }
        #expect(Array(starts().drop { $0 != 400_000 }.prefix(2)) == [400_000, 450_000])
        #expect(probe.data == original.subdata(in: 400_000..<401_000))
        reader.cancel()
    }

    /// A cancelled blocked reader wakes but the sparse file stays usable.
    @Test func cancelledReadWakesAndKeepsSourceUsable() async throws {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("hs-cancel-\(UUID().uuidString)")
        let sparse = try SparseFile(url: fileURL)
        defer { sparse.close() }
        let cancelled = Locked(false)
        let probe = ReadProbe()
        let reader = Task.detached {
            do {
                let data = try await onOwnThread {
                    var buffer = [UInt8](repeating: 0, count: 4)
                    let count = try buffer.withUnsafeMutableBytes { raw in
                        try sparse.read(at: 0, into: raw, isCancelled: { cancelled.get() })
                    }
                    return Data(buffer.prefix(count))
                }
                probe.set(data: data)
            } catch let error as HSError {
                probe.set(error: error)
            } catch {
                probe.set(error: .unreachable)
            }
        }
        try? await Task.sleep(for: .milliseconds(40))
        cancelled.set(true)
        sparse.wakeReaders()
        await poll { probe.error != nil }
        #expect(probe.error == .cancelled)
        #expect(probe.data == nil)

        cancelled.set(false)
        try sparse.write(Data([1, 2, 3, 4]), at: 0)
        var output = [UInt8](repeating: 0, count: 4)
        let count = try output.withUnsafeMutableBytes { raw in
            try sparse.read(at: 0, into: raw)
        }
        #expect(count == 4)
        #expect(output == [1, 2, 3, 4])
        reader.cancel()
    }

    /// Checks a first 200 without a Content-Length fails with decoding.
    @Test func first200WithoutLengthFails() async throws {
        let server = StubServer { _ in
            StubResponse(
                status: 200,
                headers: ["Content-Type": "audio/flac"],
                body: .chunks([.init(Data([1, 2, 3]), delay: .zero)])
            )
        }
        defer { server.stop() }
        let client = HTTPClient(log: HSLog { _, _ in })
        defer { client.invalidate() }
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("hs-nolength-\(UUID().uuidString)")
        let sparse = try SparseFile(url: fileURL)
        let request = URLRequest(url: server.baseURL.appendingPathComponent("stream"))
        let source = RangedSource(request: request, http: client, file: sparse)
        defer { source.close() }

        var caught: HSError?
        do {
            _ = try await onOwnThread { try source.length() }
        } catch let error as HSError {
            caught = error
        }
        #expect(caught == .decoding)
    }
}
