// SPDX-License-Identifier: MPL-2.0
// FetchesPreviews: the Fetches screen in each state.
import Foundation
import HSModel
import HSScreens
import HSTestSupport
import SwiftUI
@testable import HSUI

/// An album page answer for the album one preview row finances.
private let fetchAlbumPage = """
{"id":"al_1","title":"Sample Album 1","displayArtist":"Sample Artist",\
"artists":[{"id":"ar_1","name":"Sample Artist"}],"genres":[],"hasImage":true,"inLibrary":true,\
"liked":false,"disliked":false,"moreByArtist":[],"complete":true,"tracks":[]}
"""

/// A thread-safe counter for a server answer that changes after its first call.
private final class FetchCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    /// Returns the count before this call, then adds one.
    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        let value = count
        count += 1
        return value
    }
}

/// One `acquisition.updated` frame of the event stream, in wire format.
///
/// - Parameters:
///   - id: The frame's event id.
///   - acquisitionID: The acquisition's client id.
///   - targetID: The target's client id.
///   - state: The new lifecycle state.
///   - extra: Further payload members, each followed by a comma when more follow.
/// - Returns: The frame text.
private func fetchEventFrame(
    id: Int,
    acquisitionID: String,
    targetID: String,
    state: String,
    extra: String = ""
) -> String {
    let separator = extra.isEmpty ? "" : ","
    let payload = "{\"acquisitionId\":\"\(acquisitionID)\",\"targetId\":\"\(targetID)\",\"state\":\"\(state)\"\(separator)\(extra)}"
    let envelope = "{\"id\":\(id),\"type\":\"acquisition.updated\",\"data\":\(payload)}"
    return "id: \(id)\nevent: acquisition.updated\ndata: \(envelope)\n\n"
}

/// The states of the Fetches screen.
enum FetchesScene: String, PreviewScene {
    /// The first read is running.
    case loading = "Loading"
    /// Running fetches: downloading, searching, waiting for a download source and an album.
    case fetching = "Fetching"
    /// A row whose title lookup failed.
    case unknownTitle = "Unknown Title"
    /// A row whose cancellation is in flight.
    case cancelling = "Cancelling"
    /// A row whose cancellation failed.
    case cancelFailed = "Cancel Failed"
    /// A row the account may not cancel.
    case forbidden = "Forbidden"
    /// Rows that ended while the list was open: done, cancelled and failed.
    case ended = "Ended"
    /// Nothing is being fetched.
    case empty = "Empty"
    /// The first read failed.
    case failed = "Failed"
    /// Rows are shown and a later read failed: the rows without Cancel and the status line.
    case failedWithRows = "Failed With Rows"

    /// The rows of the server's active list for the scene.
    private var rows: [String] {
        switch self {
        case .loading, .empty, .failed:
            return []
        case .fetching:
            return [
                SampleServer.acquisition(
                    "ac_1",
                    target: "tr_1",
                    state: "downloading",
                    extra: "\"percent\":42,\"etaSecs\":3,\"instance\":\"fixacq\""
                ),
                SampleServer.acquisition("ac_2", target: "tr_2", state: "searching", extra: "\"priority\":\"queue\""),
                SampleServer.acquisition("ac_3", target: "al_1", state: "queued", extra: "\"awaitingSource\":true"),
                SampleServer.acquisition("ac_4", target: "tr_long", state: "downloading", extra: "\"percent\":8"),
            ]
        case .unknownTitle:
            return [SampleServer.acquisition("ac_5", target: "tr_missing", state: "searching")]
        case .cancelling, .cancelFailed, .forbidden:
            return [SampleServer.acquisition("ac_1", target: "tr_1", state: "downloading", extra: "\"percent\":42")]
        case .ended:
            return [
                SampleServer.acquisition("ac_1", target: "tr_1", state: "downloading", extra: "\"percent\":42"),
                SampleServer.acquisition("ac_2", target: "tr_2", state: "searching"),
                SampleServer.acquisition("ac_3", target: "tr_3", state: "searching"),
            ]
        case .failedWithRows:
            return [
                SampleServer.acquisition("ac_1", target: "tr_1", state: "downloading", extra: "\"percent\":42"),
                SampleServer.acquisition("ac_2", target: "tr_2", state: "searching"),
            ]
        }
    }

    /// How the server behaves.
    var server: PreviewServer {
        switch self {
        case .loading:
            return .silent
        case .failed:
            return .unreachable
        case .empty:
            return .sample
        case .fetching:
            return .answering { request in
                Self.answers(request, rows: rows)
            }
        case .unknownTitle:
            return .answering { request in
                if request.path.hasSuffix("/rest/getSong"),
                   request.formValues.first { $0.name == "id" }?.value == "tr_missing" {
                    return SampleServer.notFoundAnswer
                }
                return Self.answers(request, rows: rows)
            }
        case .cancelling:
            return .answering { request in
                if request.path.hasSuffix("/rest/hsCancelAcquisition") {
                    DispatchSemaphore(value: 0).wait()
                    return SampleServer.envelope("")
                }
                return Self.answers(request, rows: rows)
            }
        case .cancelFailed:
            return .answering { request in
                if request.path.hasSuffix("/rest/hsCancelAcquisition") {
                    return SampleServer.json("{}", status: 500)
                }
                return Self.answers(request, rows: rows)
            }
        case .forbidden:
            return .answering { request in
                if request.path.hasSuffix("/rest/hsCancelAcquisition") {
                    return SampleServer.json(
                        #"{"subsonic-response":{"status":"failed","version":"1.16.1","type":"hearthsound","error":{"code":50,"message":"You may not cancel this acquisition."}}}"#
                    )
                }
                return Self.answers(request, rows: rows)
            }
        case .ended:
            let events = [
                fetchEventFrame(id: 1, acquisitionID: "ac_1", targetID: "tr_1", state: "completed"),
                fetchEventFrame(id: 2, acquisitionID: "ac_2", targetID: "tr_2", state: "cancelled"),
                fetchEventFrame(
                    id: 3,
                    acquisitionID: "ac_3",
                    targetID: "tr_3",
                    state: "failed",
                    extra: "\"failureReason\":\"no-candidates\""
                ),
            ].joined()
            return .answering { request in
                if request.path == "/api/v1/events" {
                    return StubResponse(
                        status: 200,
                        headers: ["Content-Type": "text/event-stream"],
                        body: .chunks([
                            .init(Data(": keepalive\n\n".utf8)),
                            .init(Data(events.utf8), delay: .milliseconds(300)),
                            .init(Data(": keepalive\n\n".utf8), delay: .seconds(10)),
                        ])
                    )
                }
                return Self.answers(request, rows: rows)
            }
        case .failedWithRows:
            let counter = FetchCounter()
            return .answering { request in
                if request.path.hasSuffix("/rest/hsGetAcquisitions") {
                    if counter.next() == 0 {
                        return SampleServer.acquisitionsAnswer(rows)
                    }
                    return SampleServer.json("{}", status: 500)
                }
                return Self.answers(request, rows: rows)
            }
        }
    }

    /// Whether the session starts as after a real sign-in, so the event stream runs.
    var starts: Bool {
        self == .ended
    }

    /// Sets up the state the scene shows once the session is made.
    var prepare: @MainActor (SessionModel, FakeEngine) async -> Void {
        switch self {
        case .cancelling:
            return { session, _ in
                await session.fetches.refresh()
                Task { await session.fetches.cancel("ac_1") }
            }
        case .cancelFailed, .forbidden:
            return { session, _ in
                await session.fetches.refresh()
                await session.fetches.cancel("ac_1")
            }
        case .failedWithRows:
            return { session, _ in
                await session.fetches.refresh()
            }
        case .loading, .fetching, .unknownTitle, .ended, .empty, .failed:
            return { _, _ in }
        }
    }

    /// Answers the acquisition list with the given rows, the album page, and everything else like the default
    /// sample server.
    ///
    /// - Parameters:
    ///   - request: The request to answer.
    ///   - rows: The acquisition rows of the active list.
    /// - Returns: The stub answer.
    private static func answers(_ request: StubRequest, rows: [String]) -> StubResponse {
        if request.path.hasSuffix("/rest/hsGetAcquisitions") {
            return SampleServer.acquisitionsAnswer(rows)
        }
        if request.path == "/api/v1/albums/al_1" {
            return SampleServer.json(fetchAlbumPage)
        }
        return SampleServer.answer(request)
    }
}

#Preview("Fetches", arguments: FetchesScene.allCases) { scene in
    PreviewSession(server: scene.server, starts: scene.starts, prepare: scene.prepare) { session in
        FetchesScreen(session: session)
    }
}
