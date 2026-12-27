// SPDX-License-Identifier: MPL-2.0
// SparseFile: a local cache file with received byte ranges shared by a fetcher and its readers.
import Darwin
import Foundation
import HSModel

/// A local file with received byte ranges, shared between a fetcher and its readers.
///
/// Writers append received spans with `write(_:at:)`; readers block until the
/// offset they ask for is received, the file is complete, a failure is
/// recorded, or the file is closed.
package final class SparseFile: @unchecked Sendable {
    /// The file's URL.
    package let url: URL
    /// Called under the condition lock when a reader asks for a missing offset.
    var onDemand: (@Sendable (Int64) -> Void)?

    private var fd: Int32 = -1
    private let condition = NSCondition()
    private var ranges: [Range<Int64>] = []
    private var total: Int64?
    private var complete = false
    private var closed = false
    private var failure: HSError?

    /// Opens or creates the file.
    ///
    /// - Parameters:
    ///   - url: The file URL.
    ///   - readOnly: Whether to open the existing file read-only.
    /// - Throws: `HSError.invalid` when the file cannot be opened.
    package init(url: URL, readOnly: Bool = false) throws {
        self.url = url
        let flags: Int32 = readOnly ? O_RDONLY : (O_RDWR | O_CREAT)
        let descriptor = open(url.path, flags, mode_t(0o600))
        guard descriptor >= 0 else {
            throw HSError.invalid(detail: "Could not open the audio file.")
        }
        self.fd = descriptor
    }

    deinit {
        if fd >= 0 {
            _ = Darwin.close(fd)
        }
    }

    /// Marks an existing file as completely received from offset zero.
    func initializeCompleteFile() throws {
        let size = lseek(fd, 0, SEEK_END)
        guard size >= 0 else {
            throw HSError.invalid(detail: "Could not read the audio file.")
        }
        condition.lock()
        total = Int64(size)
        if size > 0 {
            addRangeLocked(0..<Int64(size))
        }
        complete = true
        condition.broadcast()
        condition.unlock()
    }

    /// Writes bytes at an offset and marks that span received.
    package func write(_ data: Data, at offset: Int64) throws {
        guard offset >= 0 else {
            throw HSError.invalid(detail: "The write offset is negative.")
        }
        guard !data.isEmpty else { return }
        let isClosed = isClosedNow()
        if isClosed { throw HSError.cancelled }
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < raw.count {
                let result = pwrite(
                    fd,
                    base.advanced(by: written),
                    raw.count - written,
                    off_t(offset) + off_t(written)
                )
                if result < 0 {
                    if errno == EINTR { continue }
                    throw HSError.invalid(detail: "Could not write the audio file.")
                }
                if result == 0 {
                    throw HSError.invalid(detail: "Could not write the audio file.")
                }
                written += result
            }
        }
        condition.lock()
        if closed {
            condition.unlock()
            return
        }
        addRangeLocked(offset..<(offset + Int64(data.count)))
        condition.broadcast()
        condition.unlock()
    }

    /// Reads bytes at an offset, waiting for them when needed.
    ///
    /// Returns 0 at the end of the file or when the offset is at the known total.
    /// Throws `HSError.cancelled` when closed or cancelled, the recorded failure
    /// for a missing span, or the first failure that prevented the bytes from arriving.
    package func read(
        at offset: Int64,
        into buffer: UnsafeMutableRawBufferPointer,
        isCancelled: @Sendable () -> Bool = { false }
    ) throws -> Int {
        guard offset >= 0 else {
            throw HSError.invalid(detail: "The read offset is negative.")
        }
        guard buffer.count > 0, let base = buffer.baseAddress else { return 0 }
        condition.lock()
        defer { condition.unlock() }
        while true {
            if closed || isCancelled() { throw HSError.cancelled }
            if let range = ranges.first(where: { $0.contains(offset) }) {
                let end = min(range.upperBound, offset + Int64(buffer.count))
                let count = Int(end - offset)
                let result = pread(fd, base, count, off_t(offset))
                if result < 0 {
                    if errno == EINTR { continue }
                    throw HSError.invalid(detail: "Could not read the audio file.")
                }
                return result
            }
            if let total, offset >= total { return 0 }
            if complete { return 0 }
            if let failure {
                throw failure
            }
            onDemand?(offset)
            condition.wait()
        }
    }

    /// Wakes blocked readers so they can recheck cancellation.
    package func wakeReaders() {
        condition.lock()
        condition.broadcast()
        condition.unlock()
    }

    /// Blocks until the total length is known and returns it.
    func waitForLength() throws -> Int64 {
        condition.lock()
        defer { condition.unlock() }
        while true {
            if closed { throw HSError.cancelled }
            if let total { return total }
            if let failure { throw failure }
            if complete { return ranges.last?.upperBound ?? 0 }
            condition.wait()
        }
    }

    /// The number of received bytes, counting each span once.
    var receivedBytes: Int64 {
        condition.lock()
        defer { condition.unlock() }
        return ranges.reduce(0) { $0 + ($1.upperBound - $1.lowerBound) }
    }

    /// Whether the file is complete.
    package var isComplete: Bool {
        condition.lock()
        defer { condition.unlock() }
        return complete
    }

    /// The known total length, when a response has reported one.
    func knownTotal() -> Int64? {
        condition.lock()
        defer { condition.unlock() }
        return total
    }

    /// Whether the given offset is already received.
    func isCovered(offset: Int64) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        return ranges.contains { $0.contains(offset) }
    }

    /// Sets the total length once; returns false when a different one was known.
    package func setTotal(_ length: Int64) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        if let total {
            return total == length
        }
        total = max(0, length)
        condition.broadcast()
        return true
    }

    /// The first offset at or after `from` below `limit` that is not yet received.
    func nextMissingOffset(from start: Int64, limit: Int64?) -> Int64? {
        condition.lock()
        defer { condition.unlock() }
        var offset = max(0, start)
        for range in ranges {
            if range.upperBound <= offset { continue }
            if range.lowerBound > offset { return offset }
            offset = range.upperBound
        }
        if let limit {
            return offset < limit ? offset : nil
        }
        return offset
    }

    /// Marks the file complete when every byte of the known total was received.
    func markCompleteIfCovered() {
        condition.lock()
        if let total, coversLocked(total) {
            complete = true
            condition.broadcast()
        }
        condition.unlock()
    }

    /// Marks a growing source complete at its final length.
    func markComplete(total length: Int64) {
        condition.lock()
        total = max(0, length)
        complete = true
        condition.broadcast()
        condition.unlock()
    }

    /// Records a failure; received bytes stay readable.
    func markFailure(_ error: HSError) {
        condition.lock()
        if failure == nil && !closed {
            failure = error
            condition.broadcast()
        }
        condition.unlock()
    }

    /// Wakes blocked readers with `HSError.cancelled` and removes the file.
    package func close() {
        condition.lock()
        if !closed {
            closed = true
            condition.broadcast()
        }
        condition.unlock()
        _ = unlink(url.path)
    }

    /// Whether a close already happened.
    private func isClosedNow() -> Bool {
        condition.lock()
        defer { condition.unlock() }
        return closed
    }

    /// Whether the received ranges cover [0, total).
    private func coversLocked(_ length: Int64) -> Bool {
        if length == 0 { return true }
        guard ranges.count == 1, let range = ranges.first else { return false }
        return range.lowerBound == 0 && range.upperBound >= length
    }

    /// Merges a received span into the sorted, non-overlapping ranges.
    private func addRangeLocked(_ newRange: Range<Int64>) {
        guard !newRange.isEmpty else { return }
        var merged = newRange
        var result: [Range<Int64>] = []
        var inserted = false
        for range in ranges {
            if range.upperBound < merged.lowerBound {
                result.append(range)
            } else if merged.upperBound < range.lowerBound {
                if !inserted {
                    result.append(merged)
                    inserted = true
                }
                result.append(range)
            } else {
                merged = min(range.lowerBound, merged.lowerBound)..<max(range.upperBound, merged.upperBound)
            }
        }
        if !inserted {
            result.append(merged)
        }
        ranges = result
    }
}
