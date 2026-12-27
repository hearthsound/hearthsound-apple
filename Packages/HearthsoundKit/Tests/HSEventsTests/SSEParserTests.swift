// SPDX-License-Identifier: MPL-2.0
// SSEParserTests: verifies the SSE parser across every byte split and line ending.
import Foundation
import HSEvents
import Testing

@Suite("SSEParser")
struct SSEParserTests {
    /// Feeds one stream of three frames split at every possible byte, plus one
    /// byte at a time, and checks the frames never change.
    @Test func parserHandlesEverySplit() {
        let first = Data("id: 1\nevent: acquisition.updated\ndata: {\"a\":1}\n\n".utf8)
        let second = Data(
            ": comment\r\nid: 2\r\nevent: system.notice\r\ndata: line one\r\ndata: line two\r\n\r\n".utf8
        )
        let thirdPrefix = Data("id: 3\revent: track.availability\rdata: caf".utf8)
        let thirdSuffix = Data("\r\r".utf8)
        let bom = Data([0xEF, 0xBB, 0xBF])
        let stream = bom + first + second + thirdPrefix + Data([0xC3, 0xA9]) + thirdSuffix

        let expected = [
            SSEFrame(id: "1", event: "acquisition.updated", data: "{\"a\":1}"),
            SSEFrame(id: "2", event: "system.notice", data: "line one\nline two"),
            SSEFrame(id: "3", event: "track.availability", data: "caf\u{E9}"),
        ]

        for split in 0...stream.count {
            var parser = SSEParser()
            var frames = parser.feed(Data(stream.prefix(split)))
            frames.append(contentsOf: parser.feed(Data(stream.dropFirst(split))))
            #expect(frames == expected, "split at \(split)")
        }

        var parser = SSEParser()
        var frames: [SSEFrame] = []
        for byte in stream {
            frames.append(contentsOf: parser.feed(Data([byte])))
        }
        #expect(frames == expected)
    }

    /// Checks that comments and blank lines without fields dispatch nothing.
    @Test func ignoresCommentsAndBlankLines() {
        var parser = SSEParser()
        let frames = parser.feed(Data(": ping\n\n\n:another\n".utf8))
        #expect(frames.isEmpty)
    }

    /// Checks that a colon without a space keeps the leading character of data
    /// and that a field without a colon has an empty value.
    @Test func fieldParsingDetails() {
        var parser = SSEParser()
        let frames = parser.feed(Data("data:  two spaces\nid\nevent\ndata:last\n\n".utf8))
        #expect(frames == [
            SSEFrame(id: "", event: "", data: " two spaces\nlast"),
        ])
    }
}
