// SPDX-License-Identifier: MPL-2.0
// SSEParser: an incremental Server-Sent Events parser that tolerates any byte split.
import Foundation

/// One event parsed from a Server-Sent Events stream.
package struct SSEFrame: Sendable, Hashable {
    /// The `id:` field, when the frame carried one.
    package var id: String?
    /// The `event:` field, when the frame carried one.
    package var event: String?
    /// The `data:` lines joined with newlines.
    package var data: String

    /// Creates a frame.
    package init(id: String? = nil, event: String? = nil, data: String) {
        self.id = id
        self.event = event
        self.data = data
    }
}

/// An incremental parser for a `text/event-stream` body.
///
/// Feed it arbitrary byte slices with `feed(_:)`; it buffers partial lines and
/// partial UTF-8 sequences, accepts LF, CRLF and CR line endings, strips a
/// leading UTF-8 byte order mark, ignores comments, joins multi-line data with
/// newlines and returns one `SSEFrame` per blank-line-terminated block.
package struct SSEParser: Sendable {
    private var lineBytes: [UInt8] = []
    private var frameID: String?
    private var frameEvent: String?
    private var dataLines: [String] = []
    private var previousWasCarriageReturn = false
    private var bomSettled = false
    private var bomBuffer: [UInt8] = []

    /// Creates an empty parser.
    package init() {}

    /// Feeds a chunk of bytes and returns every frame completed by it.
    ///
    /// - Parameter data: The next bytes of the stream, split anywhere.
    /// - Returns: The frames completed by this chunk, in order.
    package mutating func feed(_ data: Data) -> [SSEFrame] {
        var frames: [SSEFrame] = []
        for byte in data {
            if !bomSettled {
                bomBuffer.append(byte)
                let bom: [UInt8] = [0xEF, 0xBB, 0xBF]
                if bomBuffer.count < 3, bom.prefix(bomBuffer.count).elementsEqual(bomBuffer) {
                    continue
                }
                bomSettled = true
                let buffered = bomBuffer
                bomBuffer = []
                if buffered == bom {
                    continue
                }
                for pending in buffered {
                    consume(byte: pending, into: &frames)
                }
                continue
            }
            consume(byte: byte, into: &frames)
        }
        return frames
    }

    /// Consumes one byte outside the byte order mark.
    private mutating func consume(byte: UInt8, into frames: inout [SSEFrame]) {
        if previousWasCarriageReturn {
            previousWasCarriageReturn = false
            if byte == 0x0A {
                return
            }
        }
        if byte == 0x0D || byte == 0x0A {
            if byte == 0x0D {
                previousWasCarriageReturn = true
            }
            finishLine(into: &frames)
            return
        }
        lineBytes.append(byte)
    }

    /// Processes one complete line, dispatching a frame on a blank line.
    private mutating func finishLine(into frames: inout [SSEFrame]) {
        let line = String(decoding: lineBytes, as: UTF8.self)
        lineBytes.removeAll(keepingCapacity: true)

        if line.isEmpty {
            if frameID != nil || frameEvent != nil || !dataLines.isEmpty {
                frames.append(SSEFrame(
                    id: frameID,
                    event: frameEvent,
                    data: dataLines.joined(separator: "\n")
                ))
                frameID = nil
                frameEvent = nil
                dataLines.removeAll(keepingCapacity: true)
            }
            return
        }
        if line.hasPrefix(":") {
            return
        }

        let field: String
        let value: String
        if let colon = line.firstIndex(of: ":") {
            field = String(line[..<colon])
            var rest = line[line.index(after: colon)...]
            if rest.hasPrefix(" ") {
                rest = rest.dropFirst()
            }
            value = String(rest)
        } else {
            field = line
            value = ""
        }

        switch field {
        case "data":
            dataLines.append(value)
        case "event":
            frameEvent = value
        case "id":
            if !value.contains("\0") {
                frameID = value
            }
        default:
            break
        }
    }
}
