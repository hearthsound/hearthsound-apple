// SPDX-License-Identifier: MPL-2.0
// ServerEventTests: decoding playlist and library change events.
import Foundation
import HSEvents
import Testing

@Suite("ServerEvent")
struct ServerEventTests {
    /// Checks a playlist change event carries the playlist id.
    @Test func playlistChangedDecodes() {
        let frame = SSEFrame(
            id: "1",
            event: "playlist.changed",
            data: #"{"id":1,"at":"2026-01-01T00:00:00Z","type":"playlist.changed","data":{"playlistId":"pl_1","change":"updated","unknown":true}}"#
        )
        #expect(ServerEvent.decode(frame: frame) == .playlistChanged(id: "pl_1"))

        let missing = SSEFrame(
            id: "2",
            event: "playlist.changed",
            data: #"{"id":2,"at":"2026-01-01T00:00:00Z","type":"playlist.changed","data":{"change":"deleted"}}"#
        )
        #expect(ServerEvent.decode(frame: missing) == nil)
    }

    /// Checks a library change event decodes without needing its payload fields.
    @Test func libraryChangedDecodes() {
        let frame = SSEFrame(
            id: "3",
            event: "library.changed",
            data: #"{"id":3,"at":"2026-01-01T00:00:00Z","type":"library.changed","data":{"entityKind":"track","entityId":"tr_1","change":"added","futureField":42}}"#
        )
        #expect(ServerEvent.decode(frame: frame) == .libraryChanged)
    }

    /// Checks an entity update event carries its id and kind, and that a
    /// payload without them is dropped.
    @Test func entityUpdatedDecodes() {
        let frame = SSEFrame(
            id: "5",
            event: "entity.updated",
            data: #"{"id":5,"at":"2026-01-01T00:00:00Z","type":"entity.updated","data":{"id":"al_1","kind":"album","futureField":true}}"#
        )
        #expect(ServerEvent.decode(frame: frame) == .entityUpdated(id: "al_1", kind: "album"))

        let incomplete = SSEFrame(
            id: "6",
            event: "entity.updated",
            data: #"{"id":6,"at":"2026-01-01T00:00:00Z","type":"entity.updated","data":{"kind":"album"}}"#
        )
        #expect(ServerEvent.decode(frame: incomplete) == nil)
    }

    /// Checks a type this app does not know stays an unknown event.
    @Test func unknownTypeStaysOther() {
        let frame = SSEFrame(
            id: "4",
            event: "radio.updated",
            data: #"{"id":4,"at":"2026-01-01T00:00:00Z","type":"radio.updated","data":{}}"#
        )
        #expect(ServerEvent.decode(frame: frame) == .other(type: "radio.updated"))
    }
}
