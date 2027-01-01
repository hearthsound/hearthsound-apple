// SPDX-License-Identifier: MPL-2.0
// SampleServer: the shared stub server answers for previews, for the song lookup, stream, lyrics, session, system info and events.
import Foundation
import HSModel
import HSTestSupport

/// The answers the preview stub server gives.
enum SampleServer {
    /// A synced lyrics answer: ten lines, one every three seconds.
    static let syncedLyricsAnswer = """
    "lyricsList":{"structuredLyrics":[{"synced":true,"line":[\
    {"start":0,"value":"The morning opens on a quiet street"},\
    {"start":3000,"value":"A kettle sings and the curtains lift"},\
    {"start":6000,"value":"Somebody calls from the bottom of the stairs"},\
    {"start":9000,"value":"And the day begins with a borrowed song"},\
    {"start":12000,"value":"We carry the light like water in our hands"},\
    {"start":15000,"value":"We carry the light like water in our hands"},\
    {"start":18000,"value":"The evening settles on a slower road"},\
    {"start":21000,"value":"A window glows and the kettle sings"},\
    {"start":24000,"value":"Somebody calls from the bottom of the stairs"},\
    {"start":27000,"value":"And the day ends with a borrowed song"}]}]}
    """

    /// A plain lyrics answer: two verses separated by a blank line.
    static let plainLyricsAnswer = """
    "lyricsList":{"structuredLyrics":[{"synced":false,"line":[\
    {"value":"The first verse is a long way from here"},\
    {"value":"The second line keeps close behind"},\
    {"value":""},\
    {"value":"The second verse is a short walk away"},\
    {"value":"And the last line finds the door"}]}]}
    """

    /// A lyrics answer with no lyrics at all.
    static let noLyricsAnswer = #""lyricsList":{"structuredLyrics":[]}"#

    /// One `subsonic-response` answer with the given members.
    ///
    /// - Parameter body: The members inside `subsonic-response`.
    /// - Returns: The stub answer.
    static func envelope(_ body: String) -> StubResponse {
        json("{\"subsonic-response\":{\"status\":\"ok\",\(body)}}")
    }

    /// A JSON answer.
    ///
    /// - Parameters:
    ///   - text: The JSON body.
    ///   - status: The HTTP status code.
    /// - Returns: The stub answer.
    static func json(_ text: String, status: Int = 200) -> StubResponse {
        StubResponse.data(
            Data(text.utf8),
            status: status,
            headers: ["Content-Type": "application/json"]
        )
    }

    /// The native API's 404 problem answer.
    static let notFoundAnswer = StubResponse.data(
        Data(
            #"{"type":"https://hearthsound.app/problems/not-found","title":"Not Found","status":404,"code":"not-found"}"#.utf8
        ),
        status: 404,
        headers: ["Content-Type": "application/problem+json"]
    )

    /// A failed subsonic answer with the given message.
    ///
    /// - Parameter message: The error message.
    /// - Returns: The stub answer.
    static func failure(_ message: String) -> StubResponse {
        json("{\"subsonic-response\":{\"status\":\"failed\",\"error\":{\"code\":0,\"message\":\"\(message)\"}}}")
    }

    /// The signed-in user answer of `/api/v1/auth/session`.
    static let sessionAnswer = """
    {
      "credential": "apiKey",
      "user": {
        "id": "us_1",
        "username": "sam",
        "displayName": "Sam",
        "isAdmin": true,
        "permissions": {"acquire": true, "download": true, "upload": false},
        "createdAt": 1,
        "updatedAt": 2
      }
    }
    """

    /// The system information answer of `/api/v1/system/info`.
    ///
    /// - Parameters:
    ///   - apiVersion: The native API version the server speaks.
    ///   - version: The server version.
    /// - Returns: The JSON body.
    static func systemInfoJSON(apiVersion: Int = 1, version: String = "0.7.2") -> String {
        """
        {
          "apiVersion": \(apiVersion),
          "serverType": "hearthsound",
          "version": "\(version)",
          "features": {"acquireOnPlaylistAdd": false, "acquireOnSave": false, "serverBrowse": true, "uploads": false},
          "layers": [{"layer": "catalog", "instances": ["fixcat"]}]
        }
        """
    }

    /// A `getSong` answer for one song, with a stored flac file or without one.
    ///
    /// - Parameters:
    ///   - song: The song described.
    ///   - stored: Whether the server holds the file.
    /// - Returns: The stub answer.
    static func songAnswer(_ song: Song, stored: Bool = true) -> StubResponse {
        let artists = song.artists
            .map { "{\"id\":\"\($0.id)\",\"name\":\"\($0.name)\"}" }
            .joined(separator: ",")
        let albumID = song.albumID ?? ""
        let album = song.albumTitle ?? ""
        let duration = Int(song.duration ?? 0)
        let file: String
        if stored {
            file = """
            "contentType":"audio/flac","suffix":"flac","size":123456,"channelCount":2,\
            "hearthsound":{"availability":"local","inLibrary":true,"disliked":false,\
            "quality":{"format":"flac","bitrateKbps":850,"sampleRate":44100,"bitDepth":16,"lossless":true}}
            """
        } else {
            file = """
            "contentType":"","suffix":"","size":0,\
            "hearthsound":{"availability":"remote","inLibrary":true,"disliked":false}
            """
        }
        return envelope(
            """
            "song":{"id":"\(song.id)","title":"\(song.title)","album":"\(album)","albumId":"\(albumID)",\
            "artists":[\(artists)],"duration":\(duration),\(file)}
            """
        )
    }

    /// A stream answer: bytes of a flac file.
    static let streamAnswer = StubResponse.data(
        Data(repeating: 1, count: 4096),
        status: 200,
        headers: ["Content-Type": "audio/flac"]
    )

    /// An events answer: one keepalive, then silence.
    static let eventsAnswer = StubResponse(
        status: 200,
        headers: ["Content-Type": "text/event-stream"],
        body: .chunks([
            .init(Data(": keepalive\n\n".utf8)),
            .init(Data(": keepalive\n\n".utf8), delay: .seconds(10)),
        ])
    )

    /// A remote sample song that the server has not fetched yet.
    static let remoteSong = Song(
        id: "tr_remote",
        title: "Sample Song",
        artists: [ArtistCredit(id: "ar_1", name: "Sample Artist")],
        albumID: "al_1",
        albumTitle: "Sample Album 1",
        duration: 214,
        availability: .remote,
        inLibrary: true,
        hasImage: true
    )

    /// The acquisition row of the remote sample song while downloading at 42 percent.
    static let downloadingAcquisition = """
    {"id":"ac_1","targetId":"tr_remote","state":"downloading","percent":42}
    """

    /// One acquisition row as the acquisition list sends it.
    ///
    /// - Parameters:
    ///   - id: The acquisition id.
    ///   - target: The target's client id, a song or an album.
    ///   - state: The lifecycle state.
    ///   - extra: Further members, each followed by a comma when more follow.
    /// - Returns: The JSON object.
    static func acquisition(_ id: String, target: String, state: String, extra: String = "") -> String {
        let separator = extra.isEmpty ? "" : ","
        return "{\"id\":\"\(id)\",\"targetId\":\"\(target)\",\"state\":\"\(state)\"\(separator)\(extra)}"
    }

    /// An `hsGetAcquisitions` answer with the given rows, newest first.
    ///
    /// - Parameter rows: The acquisition row objects.
    /// - Returns: The stub answer.
    static func acquisitionsAnswer(_ rows: [String]) -> StubResponse {
        envelope("\"acquisitions\":{\"acquisition\":[\(rows.joined(separator: ","))]}")
    }

    /// The acquisition row of the remote sample song after a failed fetch.
    static let failedAcquisition = """
    {"id":"ac_1","targetId":"tr_remote","state":"failed",\
    "failureReason":"no-candidates","failureDetail":"Nothing found"}
    """

    /// One sample song as a radio queue item, always stored.
    ///
    /// - Parameter number: The sample song's number.
    /// - Returns: The JSON object.
    static func radioItem(_ number: Int) -> String {
        "{\"id\":\"tr_\(number)\",\"title\":\"Sample Song \(number)\",\"artist\":\"Sample Artist\","
            + "\"artistId\":\"ar_1\",\"album\":\"Sample Album \(number)\",\"albumId\":\"al_\(number)\","
            + "\"duration\":186,\"coverArt\":\"al_\(number)\",\"availability\":\"local\","
            + "\"liked\":false,\"disliked\":false}"
    }

    /// A radio start answer with the given sample songs.
    ///
    /// - Parameters:
    ///   - kind: The seed kind.
    ///   - title: The station title.
    ///   - seedID: The seed's client id.
    ///   - genre: The seed genre, for a genre station.
    ///   - numbers: The sample song numbers in the first batch.
    /// - Returns: The stub answer.
    static func radioStart(
        kind: String = "track",
        title: String = "Sample Song 1 Radio",
        seedID: String = "tr_1",
        genre: String? = nil,
        numbers: [Int]
    ) -> StubResponse {
        let items = numbers.map(radioItem).joined(separator: ",")
        let genreValue = genre.map { "\"\($0)\"" } ?? "null"
        let body = "{\"id\":\"rs_preview\",\"kind\":\"\(kind)\",\"title\":\"\(title)\","
            + "\"seedId\":\"\(seedID)\",\"genre\":\(genreValue),\"items\":[\(items)]}"
        return json(body)
    }

    /// A radio next-batch answer built directly from the item objects.
    ///
    /// - Parameter numbers: The sample song numbers, empty when the station ran out.
    /// - Returns: The stub answer.
    static func radioBatchItems(_ numbers: [Int]) -> StubResponse {
        json("{\"items\":[\(numbers.map(radioItem).joined(separator: ","))]}")
    }

    /// A server answering the remote sample song's lookup without a stored file and its `hsAcquire` with the given
    /// acquisition row, and everything else like the default sample server.
    ///
    /// - Parameter acquisition: The acquisition row inside `acquisitions.acquisition`.
    /// - Returns: The server behavior.
    static func remoteAnswer(_ acquisition: String) -> @Sendable (StubRequest) -> StubResponse {
        { request in
            if request.path.hasSuffix("/rest/getSong"),
               request.formValues.first(where: { $0.name == "id" })?.value == remoteSong.id {
                return songAnswer(remoteSong, stored: false)
            }
            if request.path.hasSuffix("/rest/hsAcquire") {
                return envelope("\"acquisitions\":{\"acquisition\":[\(acquisition)]}")
            }
            return answer(request)
        }
    }

    /// The default answer of the sample server: song lookups, the stream, synced lyrics, the session, system info,
    /// the event stream, the server's extensions and setup, and an empty envelope for anything else.
    ///
    /// - Parameter request: The request to answer.
    /// - Returns: The stub answer.
    static let answer: @Sendable (StubRequest) -> StubResponse = { request in
        switch request.path {
        case "/rest/getSong":
            let id = request.formValues.first { $0.name == "id" }?.value ?? "tr_1"
            let song = Samples.song(id: id)
            return songAnswer(song, stored: true)
        case "/rest/stream":
            return streamAnswer
        case "/rest/getLyricsBySongId":
            return envelope(syncedLyricsAnswer)
        case "/rest/hsGetAcquisitions":
            return acquisitionsAnswer([])
        case "/rest/getOpenSubsonicExtensions":
            return envelope("\"type\":\"hearthsound\",\"serverVersion\":\"0.7.2\"")
        case "/api/v1/setup":
            return json(#"{"required":false}"#)
        case "/api/v1/auth/session":
            return json(sessionAnswer)
        case "/api/v1/system/info":
            return json(systemInfoJSON())
        case "/api/v1/events":
            return eventsAnswer
        case "/api/v1/radio":
            return radioStart(numbers: [1, 2, 4, 5, 6])
        default:
            if request.path.hasPrefix("/api/v1/radio/"), request.path.hasSuffix("/tracks") {
                return radioBatchItems(Array(7...12))
            }
            return envelope("")
        }
    }
}
