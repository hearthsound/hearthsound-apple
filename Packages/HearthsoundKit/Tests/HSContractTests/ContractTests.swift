// SPDX-License-Identifier: MPL-2.0
// ContractTests: integration checks against a running Hearthsound test server.
import Foundation
import HSEvents
import HSModel
import HSNativeAPI
import HSPlayback
import HSRestAPI
import HSTransport
import Testing

/// The contract test environment, read once from the process environment.
private enum ContractEnvironment {
    /// The server URL, present only when contract tests are enabled.
    static let urlString = ProcessInfo.processInfo.environment["HS_URL"]
    /// The sign-in username.
    static let user = ProcessInfo.processInfo.environment["HS_USER"] ?? ""
    /// The sign-in password.
    static let password = ProcessInfo.processInfo.environment["HS_PASSWORD"] ?? ""
}

/// A quiet log for contract runs.
private func contractLog() -> HSLog {
    HSLog { _, _ in }
}

@Suite("HSContract", .enabled(if: ContractEnvironment.urlString != nil))
struct ContractTests {
    /// Runs the full contract against the configured server.
    @Test func fullContract() async throws {
        guard let urlString = ContractEnvironment.urlString,
              let address = URL(string: urlString)
        else {
            Issue.record("HS_URL is not a valid URL")
            return
        }
        let http = HTTPClient(log: contractLog())
        defer { http.invalidate() }
        let user = ContractEnvironment.user
        let password = ContractEnvironment.password

        // Wrong password maps to unauthorized.
        do {
            _ = try await SignInService(http: http).signIn(
                address: address,
                username: user,
                password: password + "-wrong",
                keyName: "contract-wrong"
            )
            Issue.record("wrong password was accepted")
        } catch let error as HSError {
            #expect(error == .unauthorized)
        }

        // Sign in and call every API surface.
        let keyName = "contract-\(UUID().uuidString.prefix(8))"
        let signedIn: SignedInUser
        let key: String
        let keyID: String
        do {
            let result = try await SignInService(http: http).signIn(
                address: address,
                username: user,
                password: password,
                keyName: keyName
            )
            signedIn = result.0
            key = result.1
            keyID = result.2
        } catch {
            Issue.record("sign-in failed: \(error)")
            return
        }
        #expect(signedIn.username == user)
        #expect(!key.isEmpty)
        #expect(!keyID.isEmpty)

        let connection = ServerConnection(address: address, apiKey: key, clientName: "hearthsound-contract")
        let native = NativeAPI(connection: connection, http: http)
        let rest = RestClient(connection: connection, http: http)
        #expect(try await native.setupRequired() == false)
        let sessionUser = try await native.session()
        #expect(sessionUser.id == signedIn.id)
        #expect(sessionUser.canAcquire)
        let info = try await native.systemInfo()
        #expect(info.apiVersion == 1)
        #expect(info.hasAcquisitionSource)
        let capabilities = try await rest.serverInfo()
        #expect(capabilities.acquisitionEnabled)
        try await rest.ping()

        // Search stored tones and catalog fixtures.
        let toneResults = try await native.search("Tone", kinds: [.tracks])
        let flacSong = try #require(toneResults.songs.first { $0.title == "Tone flac" })
        #expect(flacSong.availability.isStored)
        let wavpackSong = try #require(toneResults.songs.first { $0.title == "Tone wavpack" })
        #expect(wavpackSong.availability.isStored)

        let catalogResults = try await native.search("Fixture Song 1", kinds: [.tracks])
        let fixtureOne = try #require(catalogResults.songs.first { $0.title == "Fixture Song 1" })
        let secondResults = try await native.search("Fixture Song 2", kinds: [.tracks])
        let fixtureTwo = try #require(secondResults.songs.first { $0.title == "Fixture Song 2" })

        // Stored file lookup.
        let stored = try #require(try await rest.song(id: flacSong.id))
        #expect(stored.song.id == flacSong.id)
        #expect(stored.file?.contentType.contains("flac") == true)
        #expect((stored.file?.duration ?? 0) > 1)

        // A ranged read of the stored FLAC equals one whole GET.
        let rawRequest = rest.streamRequest(id: flacSong.id, delivery: .raw)
        let (wholeData, wholeResponse) = try await http.data(for: rawRequest)
        #expect(wholeResponse.statusCode == 200)
        #expect(wholeData.starts(with: Data("fLaC".utf8)))

        let temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("hs-contract-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
        let file = try SparseFile(url: temporaryDirectory.appendingPathComponent("tone.flac"))
        let source = RangedSource(request: rawRequest, http: http, file: file)
        defer { source.close() }
        #expect(try source.length() == Int64(wholeData.count))
        var rangedData = Data()
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 64 * 1024, alignment: 1)
        defer { buffer.deallocate() }
        while true {
            let count = try source.read(at: Int64(rangedData.count), into: buffer)
            if count <= 0 {
                break
            }
            rangedData.append(buffer.baseAddress!.assumingMemoryBound(to: UInt8.self), count: count)
        }
        #expect(rangedData == wholeData)

        // A wavpack tone plays through the transcoder as Ogg Opus.
        let transcodeRequest = rest.streamRequest(id: wavpackSong.id, delivery: .transcode)
        let (transcoded, transcodeResponse) = try await http.data(for: transcodeRequest)
        #expect(transcodeResponse.statusCode == 200)
        #expect(transcoded.starts(with: Data("OggS".utf8)))
        #expect(transcoded.count > 1000)

        // Acquire Fixture Song 1 while following events, then read its stored FLAC.
        let eventStream = EventStream(connection: connection, http: http, clock: SystemTiming(), log: contractLog())
        let signals = await eventStream.signals()
        await eventStream.start()
        let acquisition = await MainActor.run {
            AcquisitionService(rest: rest, clock: SystemTiming())
        }
        let consumer = Task { @MainActor in
            for await signal in signals {
                switch signal {
                case .event(let event):
                    acquisition.apply(event)
                case .resync:
                    acquisition.resync()
                default:
                    break
                }
            }
        }

        if !fixtureOne.availability.isStored {
            await MainActor.run {
                acquisition.request(id: fixtureOne.id)
            }
            let ready = try await waitForAcquisition(songID: fixtureOne.id, on: acquisition) { status in
                if case .ready(let songID, let mode) = status, songID == fixtureOne.id {
                    return mode == .stored
                }
                return false
            }
            #expect(ready, "Fixture Song 1 did not become stored")
        }
        let fixtureStored = try await rest.song(id: fixtureOne.id)
        #expect(fixtureStored?.file != nil)
        let (fixtureData, fixtureResponse) = try await http.data(
            for: rest.streamRequest(id: fixtureOne.id, delivery: .raw)
        )
        #expect(fixtureResponse.statusCode == 200)
        #expect(fixtureData.starts(with: Data("fLaC".utf8)))

        // Fixture Song 2 fails to acquire.
        if !fixtureTwo.availability.isStored {
            await MainActor.run {
                acquisition.request(id: fixtureTwo.id)
            }
            let failed = try await waitForAcquisition(songID: fixtureTwo.id, on: acquisition) { status in
                if case .failed(let songID, _, _) = status, songID == fixtureTwo.id {
                    return true
                }
                return false
            }
            #expect(failed, "Fixture Song 2 did not fail")
        }
        consumer.cancel()
        await eventStream.finishSignals()
        await eventStream.stop()

        // Library endpoints against the seeded library.
        let playlists = try await rest.playlists()
        let testPlaylist = try #require(playlists.first { $0.name == "Test Playlist" })
        #expect(testPlaylist.songCount == 11)
        #expect(!testPlaylist.changed.isEmpty)
        let toneOrder = [
            "Tone flac", "Tone mp3", "Tone aac", "Tone alac", "Tone vorbis",
            "Tone opus", "Tone wav", "Tone aiff", "Tone wavpack", "Tone flac 96", "Tone surround",
        ]
        let playlistSongs = try await native.songs(in: .playlist(testPlaylist.id))
        #expect(playlistSongs.map(\.title) == toneOrder)
        #expect(playlistSongs.allSatisfy { $0.availability.isStored && $0.hasImage })

        let albums = try await rest.albums(offset: 0, count: 500).albums
        let formats = try #require(albums.first { $0.title == "Formats" })
        #expect(!formats.artistIDs.isEmpty)
        #expect(formats.sortName != nil)
        let formatSongs = try await native.songs(in: .album(formats.id))
        #expect(Set(formatSongs.map(\.title)) == Set(toneOrder))

        let artists = try await rest.artists().artists
        let testTones = try #require(artists.first { $0.name == "Test Tones" })
        #expect(!testTones.indexTitle.isEmpty)
        let artistSongs = try await native.songs(in: .artist(testTones.id))
        #expect(artistSongs.count >= 11)
        #expect(artistSongs.contains { $0.title == "Tone flac" })

        let liked = try await native.songs(in: .liked)
        #expect(liked.contains { $0.title == "Tone flac" })
        #expect(liked.contains { $0.title == "Tone mp3" })

        let recent = try await native.recentItems()
        #expect(recent.contains { $0.kind == .playlist && $0.itemID == testPlaylist.id })
        let fixtureAlbumID = try #require(fixtureOne.albumID)
        #expect(recent.contains { $0.kind == .album && $0.itemID == fixtureAlbumID })

        // Recording a recent item adds it to the list.
        try await native.recordRecent(.artist(testTones.id))
        let recentAfterRecord = try await native.recentItems()
        #expect(recentAfterRecord.contains { $0.kind == .artist && $0.itemID == testTones.id })

        // A station from Tone flac begins with it, and the next batch repeats nothing.
        let started = try await native.startRadio(.station(.track(flacSong.id)), excluding: [])
        #expect(started.session.title.contains("Tone flac"))
        #expect(started.session.seed == .track(flacSong.id))
        #expect(started.songs.first?.id == flacSong.id)
        let nextBatch = try await native.nextRadioSongs(
            session: started.session.id,
            count: 10,
            excluding: started.songs.map(\.id)
        )
        #expect(!nextBatch.isEmpty)
        let served = Set(started.songs.map(\.id))
        #expect(!nextBatch.contains { served.contains($0.id) })
        #expect(nextBatch.count == Set(nextBatch.map(\.id)).count)

        // Autoplay and artist spacing survive a round trip and are put back.
        let originalPreferences = try await native.radioPreferences()
        try await native.setAutoplay(!originalPreferences.isAutoplayOn)
        try await native.setArtistSpacing(6)
        let changedPreferences = try await native.radioPreferences()
        #expect(changedPreferences.isAutoplayOn == !originalPreferences.isAutoplayOn)
        #expect(changedPreferences.artistSpacing == 6)
        try await native.setAutoplay(originalPreferences.isAutoplayOn)
        try await native.setArtistSpacing(originalPreferences.artistSpacing)
        let restoredPreferences = try await native.radioPreferences()
        #expect(restoredPreferences == originalPreferences)

        // Playback reports succeed without recording plays; a submitted scrobble
        // raises the song's play count by one.
        try await rest.reportPlayback(id: flacSong.id, state: .starting, position: 0, ignoresScrobble: true)
        try await rest.reportPlayback(id: flacSong.id, state: .playing, position: 5, ignoresScrobble: true)
        try await rest.reportPlayback(id: flacSong.id, state: .stopped, position: 6, ignoresScrobble: true)
        let countBefore = try await playCount(songID: flacSong.id, connection: connection, http: http)
        try await rest.scrobble(id: flacSong.id, submission: false, at: Date())
        let countAfterStart = try await playCount(songID: flacSong.id, connection: connection, http: http)
        #expect(countAfterStart == countBefore)
        try await rest.scrobble(id: flacSong.id, submission: true, at: Date())
        let countAfterPlay = try await playCount(songID: flacSong.id, connection: connection, http: http)
        #expect(countAfterPlay == countBefore + 1)

        // Declaring the queue with a following song is accepted.
        let mp3Song = try #require(toneResults.songs.first { $0.title == "Tone mp3" })
        try await rest.setQueue(current: flacSong.id, next: [mp3Song.id])

        // Lyrics: Tone flac has ten synced lines; Tone mp3 has plain lines.
        let flacLyrics = try #require(try await rest.lyrics(id: flacSong.id))
        #expect(flacLyrics.isSynced)
        #expect(flacLyrics.lines.count == 10)
        #expect(flacLyrics.lines.first?.text == "Line one of the tone")
        let mp3Lyrics = try #require(try await rest.lyrics(id: mp3Song.id))
        #expect(!mp3Lyrics.isSynced)
        #expect(mp3Lyrics.lines.first?.text == "First verse, line one")

        // Saving a queue stores its songs, place and position; reading it back gives the same.
        try await rest.savePlayQueueByIndex(ids: [flacSong.id, mp3Song.id], currentIndex: 1, position: 12.5)
        let savedQueue = try #require(try await rest.savedQueue())
        #expect(savedQueue.songs.map(\.id) == [flacSong.id, mp3Song.id])
        #expect(savedQueue.currentIndex == 1)
        #expect(savedQueue.position == 12.5)
        #expect(savedQueue.changedBy == "hearthsound-contract")

        // The active acquisition list reads; ended fetches are not in it, and cancelling one the server never had is
        // not found.
        let activeAcquisitions = try await rest.acquisitions(count: 500)
        #expect(!activeAcquisitions.contains { $0.targetID == fixtureOne.id || $0.targetID == fixtureTwo.id })
        do {
            try await rest.cancelAcquisition(id: "ac_01mb3835m0ewrr8pzz1etmtrrp")
            Issue.record("cancelling an acquisition the server never had succeeded")
        } catch let error as HSError {
            #expect(error == .notFound)
        }

        // A station recorded in Recently Played comes back with its card.
        try await native.recordRecent(.station(.track(flacSong.id)))
        let recentWithStation = try await native.recentItems()
        #expect(recentWithStation.contains { item in
            item.kind == .station && item.itemID == flacSong.id && item.station != nil
        })

        // A playlist is created, filled, reordered, shared and deleted.
        let created = try await rest.createPlaylist(name: "Contract Mix", songIDs: [flacSong.id])
        #expect(created.name == "Contract Mix")
        try await native.addToPlaylist(id: created.id, collection: .album(formats.id))
        let songsBefore = try await native.songs(in: .playlist(created.id))
        #expect(songsBefore.map(\.id) == [flacSong.id] + formatSongs.map(\.id))
        let reordered = [songsBefore.count - 1] + Array(0..<(songsBefore.count - 1))
        try await native.reorderPlaylist(id: created.id, order: reordered)
        let songsAfter = try await native.songs(in: .playlist(created.id))
        #expect(songsAfter.map(\.id) == reordered.map { songsBefore[$0].id })
        try await rest.updatePlaylist(id: created.id, name: "Contract Mix Two", isPublic: true, removing: [0])
        let shared = try #require(try await rest.playlists().first { $0.id == created.id })
        #expect(shared.name == "Contract Mix Two")
        #expect(shared.isPublic)
        #expect(shared.songCount == songsBefore.count - 1)
        try await rest.updatePlaylist(id: created.id, isPublic: false)
        let unshared = try #require(try await rest.playlists().first { $0.id == created.id })
        #expect(unshared.isPublic == false)
        try await rest.keepPlaylist(id: created.id)
        try await rest.deletePlaylist(id: created.id)
        #expect(try await rest.playlists().contains { $0.id == created.id } == false)
        do {
            try await rest.deletePlaylist(id: created.id)
            Issue.record("deleting a playlist twice succeeded")
        } catch let error as HSError {
            #expect(error == .notFound)
        }

        // Revoking the key invalidates it.
        try await native.revokeCredential(.apiKey, id: keyID)
        do {
            _ = try await native.session()
            Issue.record("revoked key was still accepted")
        } catch let error as HSError {
            #expect(error == .unauthorized)
        }
    }

    /// Reads a song's play count from the REST `getSong` answer.
    ///
    /// - Parameters:
    ///   - songID: The song's client id.
    ///   - connection: The server connection.
    ///   - http: The HTTP client.
    /// - Returns: The song's play count.
    private func playCount(
        songID: String,
        connection: ServerConnection,
        http: HTTPClient
    ) async throws -> Int {
        let request = connection.rest("getSong", [("id", songID)])
        let (data, response) = try await http.data(for: request)
        #expect(response.statusCode == 200)
        struct Envelope: Decodable {
            struct Body: Decodable {
                struct Song: Decodable {
                    let playCount: Int?
                }
                let song: Song?
            }
            let response: Body

            enum CodingKeys: String, CodingKey {
                case response = "subsonic-response"
            }
        }
        let envelope = try JSONDecoder().decode(Envelope.self, from: data)
        return envelope.response.song?.playCount ?? 0
    }

    /// Checks that a real background session downloads a stored file, reports a 404 for a
    /// song that is not stored and a 403 for the user without download permission.
    @Test func backgroundDownloads() async throws {
        guard let urlString = ContractEnvironment.urlString,
              let address = URL(string: urlString)
        else { return }
        let http = HTTPClient(log: contractLog())
        defer { http.invalidate() }
        let admin = try await SignInService(http: http).signIn(
            address: address,
            username: ContractEnvironment.user,
            password: ContractEnvironment.password,
            keyName: "contract-dl-\(UUID().uuidString.prefix(8))"
        )
        let connection = ServerConnection(address: address, apiKey: admin.1, clientName: "hearthsound-contract")
        let native = NativeAPI(connection: connection, http: http)
        let rest = RestClient(connection: connection, http: http)
        let results = try await native.search("Tone", kinds: [.tracks])
        let flac = try #require(results.songs.first { $0.title == "Tone flac" })
        let stored = try #require(try await rest.song(id: flac.id))
        let size = try #require(stored.file?.size)
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("hs-contract-downloads-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let policy = TrustPolicy()
        let downloads = BackgroundDownloads(
            identifier: "app.hearthsound.downloads.contract-\(UUID().uuidString)",
            directory: directory,
            trustPolicy: policy,
            log: contractLog()
        )
        let events = downloads.events()
        let collector = EventCollector()
        let consumer = Task {
            for await event in events { collector.append(event) }
        }

        let job = TransferJob(
            songID: flac.id,
            fileName: "\(flac.id)-\(size).flac",
            expectedBytes: size,
            revision: 0
        )
        downloads.start(rest.downloadRequest(id: flac.id), job: job)
        let finished = await waitForEvent(collector) { event in
            if case .finished(let got, _, _) = event { return got.songID == flac.id }
            return false
        }
        guard case .finished(_, let status, let byteCount)? = finished else {
            Issue.record("no finished event for the stored tone")
            await downloads.invalidate()
            consumer.cancel()
            return
        }
        #expect(status == 200)
        #expect(byteCount == size)
        let file = directory.appendingPathComponent(job.fileName)
        #expect(FileManager.default.fileExists(atPath: file.path))

        // A song that is not stored answers 404.
        let missing = TransferJob(songID: "tr_missing", fileName: "missing.flac", expectedBytes: nil, revision: 0)
        downloads.start(rest.downloadRequest(id: "tr_missing"), job: missing)
        let missingEvent = await waitForEvent(collector) { event in
            if case .finished(let got, _, _) = event { return got.songID == "tr_missing" }
            return false
        }
        if case .finished(_, let missingStatus, _)? = missingEvent {
            #expect(missingStatus == 404)
        } else {
            Issue.record("no 404 event for the missing song")
        }
        await downloads.invalidate()
        consumer.cancel()

        // The limited user may not download.
        let limited = try await SignInService(http: http).signIn(
            address: address,
            username: "limited",
            password: "hearthsound-test",
            keyName: "contract-limited-\(UUID().uuidString.prefix(8))"
        )
        let limitedConnection = ServerConnection(address: address, apiKey: limited.1, clientName: "hearthsound-contract")
        let limitedRest = RestClient(connection: limitedConnection, http: http)
        let limitedDownloads = BackgroundDownloads(
            identifier: "app.hearthsound.downloads.contract-\(UUID().uuidString)",
            directory: directory,
            trustPolicy: policy,
            log: contractLog()
        )
        let limitedEvents = limitedDownloads.events()
        let limitedCollector = EventCollector()
        let limitedConsumer = Task {
            for await event in limitedEvents { limitedCollector.append(event) }
        }
        limitedDownloads.start(limitedRest.downloadRequest(id: flac.id), job: missing)
        let refused = await waitForEvent(limitedCollector) { event in
            if case .finished(let got, _, _) = event { return got.songID == "tr_missing" }
            return false
        }
        if case .finished(_, let refusedStatus, _)? = refused {
            #expect(refusedStatus == 403)
        } else {
            Issue.record("no 403 event for the limited user")
        }
        await limitedDownloads.invalidate()
        limitedConsumer.cancel()
    }

    /// Checks the account settings against the live server: app passwords, the password change and the
    /// connected services an administrator sees.
    @Test func accountSettings() async throws {
        guard let urlString = ContractEnvironment.urlString, let address = URL(string: urlString) else {
            Issue.record("HS_URL is not a valid URL")
            return
        }
        let http = HTTPClient(log: contractLog())
        defer { http.invalidate() }
        let admin = try await SignInService(http: http).signIn(
            address: address,
            username: ContractEnvironment.user,
            password: ContractEnvironment.password,
            keyName: "contract-admin-\(UUID().uuidString.prefix(8))"
        )
        let adminConnection = ServerConnection(address: address, apiKey: admin.1, clientName: "hearthsound-contract")
        let adminAPI = NativeAPI(connection: adminConnection, http: http)

        // A user of the test's own.
        let username = "m7-\(UUID().uuidString.prefix(8).lowercased())"
        let password = "pw-\(UUID().uuidString.prefix(12).lowercased())"
        let createBody = try JSONSerialization.data(withJSONObject: [
            "username": username,
            "password": password,
            "isAdmin": false,
        ])
        let createRequest = adminConnection.native("/admin/users", method: "POST", body: createBody)
        let (createData, createResponse) = try await http.data(for: createRequest)
        #expect(
            createResponse.statusCode == 201,
            "creating a user answered \(createResponse.statusCode): \(String(decoding: createData, as: UTF8.self))"
        )

        let signedIn = try await SignInService(http: http).signIn(
            address: address,
            username: username,
            password: password,
            keyName: "contract-user-\(UUID().uuidString.prefix(8))"
        )
        let connection = ServerConnection(address: address, apiKey: signedIn.1, clientName: "hearthsound-contract")
        let native = NativeAPI(connection: connection, http: http)

        // An app password is created, listed and revoked.
        let created = try await native.createCredential(.appPassword, name: "Contract App")
        #expect(created.credential.prefix == nil)
        #expect(!created.secret.isEmpty)
        let listed = try await native.credentials(.appPassword)
        #expect(listed.contains { $0.id == created.credential.id })
        try await native.revokeCredential(.appPassword, id: created.credential.id)
        let afterRevoke = try await native.credentials(.appPassword)
        #expect(!afterRevoke.contains { $0.id == created.credential.id })

        // A wrong current password changes nothing.
        do {
            _ = try await SignInService(http: http).changePassword(
                address: address,
                username: username,
                current: password + "-wrong",
                new: password + "-2",
                keyName: "contract-change",
                willChange: {}
            )
            Issue.record("a wrong current password was accepted")
        } catch let error as PasswordChangeError {
            #expect(error == .wrongPassword)
        }

        // The password changes: the new key works and the old one is refused.
        let changed = try await SignInService(http: http).changePassword(
            address: address,
            username: username,
            current: password,
            new: password + "-2",
            keyName: "contract-changed",
            willChange: {}
        )
        #expect(changed.key != signedIn.1)
        let newConnection = ServerConnection(address: address, apiKey: changed.key, clientName: "hearthsound-contract")
        #expect(try await NativeAPI(connection: newConnection, http: http).session().username == username)
        do {
            _ = try await native.session()
            Issue.record("the old key still works after the password change")
        } catch let error as HSError {
            #expect(error == .unauthorized)
        }

        // As an administrator: the fixture service decodes with its form, and a wrong token is refused.
        let services = try await adminAPI.services()
        let fixture = try #require(services.first { $0.slug == "fixdisc" })
        let form = try #require(fixture.form)
        #expect(!form.fields.isEmpty)
        do {
            _ = try await adminAPI.saveService(slug: "fixdisc", config: ["token": .string("bad")])
            Issue.record("the fixture service accepted a wrong token")
        } catch let error as HSError {
            guard case .invalid(let detail) = error else {
                Issue.record("a wrong token answered \(error)")
                return
            }
            #expect(detail?.isEmpty == false)
        }
    }

    /// Polls an acquisition until the predicate matches or the timeout passes.
    @MainActor
    private func waitForAcquisition(
        songID: String,
        on service: AcquisitionService,
        timeout: TimeInterval = 30,
        predicate: (AcquisitionService.Status) -> Bool
    ) async throws -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(timeout))
        while clock.now < deadline {
            if predicate(service.status) {
                return true
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        return predicate(service.status)
    }
}

/// Collects transfer events a background session emits.
private final class EventCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [TransferEvent] = []

    /// Appends one event.
    func append(_ event: TransferEvent) {
        lock.withLock { items.append(event) }
    }

    /// Every event received so far.
    var all: [TransferEvent] {
        lock.withLock { items }
    }
}

/// Waits up to 30 seconds for an event matching the predicate.
private func waitForEvent(
    _ collector: EventCollector,
    matching predicate: (TransferEvent) -> Bool
) async -> TransferEvent? {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: .seconds(30))
    while clock.now < deadline {
        if let found = collector.all.first(where: predicate) { return found }
        try? await Task.sleep(for: .milliseconds(50))
    }
    return collector.all.first(where: predicate)
}
