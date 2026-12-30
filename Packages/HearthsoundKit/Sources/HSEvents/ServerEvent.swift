// SPDX-License-Identifier: MPL-2.0
// ServerEvent: the server event vocabulary carried by the SSE stream.
import Foundation
import HSModel

/// A server event the app understands, or the type of one it does not.
package enum ServerEvent: Sendable, Hashable {
    /// An acquisition changed state or progress.
    case acquisitionUpdated(Acquisition)
    /// A track's availability changed.
    case trackAvailability(songID: String, availability: Availability)
    /// A better file replaced a track's file. A moment of the song at `position` in the old file is at
    /// `position + shift` seconds in the new one.
    case trackUpgraded(songID: String, shift: TimeInterval, contentType: String?)
    /// A playlist was created, edited or deleted.
    case playlistChanged(id: String)
    /// The caller's library changed.
    case libraryChanged
    /// The indexer stored more about one entity.
    case entityUpdated(id: String, kind: String)
    /// A system notice, such as `events-lost`.
    case notice(level: String, message: String, code: String?)
    /// An event type this app does not handle, kept by its wire type.
    case other(type: String)

    /// Decodes one SSE frame's JSON event envelope.
    ///
    /// The envelope is `{"id"?, "at", "type", "data"}`. A frame whose data is
    /// not an envelope, or whose known-type payload is incomplete, returns nil.
    /// An unknown type returns `.other(type:)` without decoding its payload.
    ///
    /// - Parameter frame: The frame to decode.
    /// - Returns: The decoded event, or nil when it cannot be decoded.
    package static func decode(frame: SSEFrame) -> ServerEvent? {
        guard let data = frame.data.data(using: .utf8) else { return nil }
        let decoder = JSONDecoder()
        guard let head = try? decoder.decode(EventHead.self, from: data) else { return nil }

        switch head.type {
        case "acquisition.updated":
            guard let envelope = try? decoder.decode(PayloadEnvelope<AcquisitionPayload>.self, from: data) else {
                return nil
            }
            let payload = envelope.data
            guard let id = payload.acquisitionId,
                  let targetID = payload.targetId,
                  let state = payload.state
            else { return nil }
            return .acquisitionUpdated(Acquisition(
                id: id,
                targetID: targetID,
                state: AcquisitionState(rawValue: state),
                percent: payload.percent,
                awaitingSource: payload.awaitingSource ?? false,
                parkReason: payload.parkReason.map { ParkReason(rawValue: $0) },
                fastStart: payload.fastStart ?? false,
                progressive: payload.progressive ?? false,
                failureReason: payload.failureReason.map { FailureReason(rawValue: $0) },
                failureDetail: payload.failureDetail
            ))
        case "track.availability":
            guard let envelope = try? decoder.decode(PayloadEnvelope<TrackAvailabilityPayload>.self, from: data) else {
                return nil
            }
            let payload = envelope.data
            guard let trackID = payload.trackId, let availability = payload.availability else {
                return nil
            }
            return .trackAvailability(
                songID: trackID,
                availability: Availability(rawValue: availability)
            )
        case "track.upgraded":
            guard let envelope = try? decoder.decode(PayloadEnvelope<TrackUpgradedPayload>.self, from: data) else {
                return nil
            }
            let payload = envelope.data
            guard let trackID = payload.trackId else { return nil }
            return .trackUpgraded(
                songID: trackID,
                shift: Double(payload.alignOffsetMs ?? 0) / 1000,
                contentType: payload.contentType
            )
        case "playlist.changed":
            guard let envelope = try? decoder.decode(PayloadEnvelope<PlaylistChangedPayload>.self, from: data) else {
                return nil
            }
            guard let id = envelope.data.playlistId else { return nil }
            return .playlistChanged(id: id)
        case "library.changed":
            guard (try? decoder.decode(PayloadEnvelope<LibraryChangedPayload>.self, from: data)) != nil else {
                return nil
            }
            return .libraryChanged
        case "entity.updated":
            guard let envelope = try? decoder.decode(PayloadEnvelope<EntityUpdatedPayload>.self, from: data) else {
                return nil
            }
            let payload = envelope.data
            guard let id = payload.id, !id.isEmpty, let kind = payload.kind, !kind.isEmpty else {
                return nil
            }
            return .entityUpdated(id: id, kind: kind)
        case "system.notice":
            guard let envelope = try? decoder.decode(PayloadEnvelope<NoticePayload>.self, from: data) else {
                return nil
            }
            let payload = envelope.data
            return .notice(
                level: payload.level ?? "info",
                message: payload.message ?? "",
                code: payload.code
            )
        default:
            return .other(type: head.type)
        }
    }
}

/// The envelope members needed to tell the event type before decoding data.
private struct EventHead: Decodable {
    let id: UInt64?
    let type: String
}

/// An envelope with a typed payload.
private struct PayloadEnvelope<Payload: Decodable>: Decodable {
    let id: UInt64?
    let data: Payload
}

/// The payload of `acquisition.updated`.
private struct AcquisitionPayload: Decodable {
    let acquisitionId: String?
    let targetId: String?
    let state: String?
    let percent: Int?
    let failureReason: String?
    let failureDetail: String?
    let awaitingSource: Bool?
    let fastStart: Bool?
    let progressive: Bool?
    let parkReason: String?
}

/// The payload of `track.upgraded`; the offset is missing when the files line up or it is unknown.
private struct TrackUpgradedPayload: Decodable {
    let trackId: String?
    let alignOffsetMs: Int64?
    let contentType: String?
}

/// The payload of `track.availability`.
private struct TrackAvailabilityPayload: Decodable {
    let trackId: String?
    let availability: String?
}

/// The payload of `playlist.changed`.
private struct PlaylistChangedPayload: Decodable {
    let playlistId: String?
    let change: String?
}

/// The payload of `library.changed`.
private struct LibraryChangedPayload: Decodable {
    let entityKind: String?
    let entityId: String?
    let change: String?
}

/// The payload of `entity.updated`.
private struct EntityUpdatedPayload: Decodable {
    let id: String?
    let kind: String?
}

/// The payload of `system.notice`.
private struct NoticePayload: Decodable {
    let level: String?
    let message: String?
    let code: String?
}
