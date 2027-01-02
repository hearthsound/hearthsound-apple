// SPDX-License-Identifier: MPL-2.0
// SessionTests: re-authentication keeps audio and replaces the key,
// and sign-out with the server down still clears local state and warns.
import Foundation
import HSEvents
import HSModel
import HSNativeAPI
import HSPlayback
import HSRestAPI
import HSScreens
import HSStore
import HSTestSupport
import HSTransport
import Testing

@Suite("SessionModel")
struct SessionTests {
    /// Checks an unauthorized answer opens re-authentication, success replaces
    /// the key, restarts the event stream and leaves playing audio alone.
    @MainActor
    @Test func reauthenticationReplacesKeyAndRestartsEvents() async throws {
        let newKeyJSON = """
        {
          "id": "ak_2",
          "name": "Hearthsound on iPhone",
          "prefix": "hs_new",
          "createdAt": 1700000000002,
          "secret": "hs_new_key"
        }
        """
        let harness = try ScreensHarness { request in
            switch request.path {
            case "/rest/getSong":
                return restEnvelope(
                    "\"song\":{\"id\":\"tr_1\",\"title\":\"Stored\",\"contentType\":\"audio/flac\",\"suffix\":\"flac\",\"size\":123,\"duration\":120,\"hearthsound\":{\"availability\":\"local\",\"inLibrary\":true}}"
                )
            case "/rest/stream":
                return StubResponse.data(
                    Data(repeating: 1, count: 1024),
                    status: 200,
                    headers: ["Content-Type": "audio/flac"]
                )
            case "/api/v1/auth/session":
                if request.header("authorization") == "Bearer hs_new_key" {
                    return json(sessionResponseJSON)
                }
                return json(
                    #"{"type":"https://hearthsound.app/problems/unauthenticated","title":"Unauthenticated","status":401,"code":"unauthenticated"}"#,
                    status: 401,
                    headers: ["Content-Type": "application/problem+json"]
                )
            case "/api/v1/auth/login":
                return StubResponse.data(
                    Data(loginSuccessJSON.utf8),
                    status: 200,
                    headers: [
                        "Content-Type": "application/json",
                        "Set-Cookie": "hs_session=sess123; Path=/; HttpOnly",
                    ]
                )
            case "/api/v1/me/api-keys":
                return json(newKeyJSON, status: 201)
            case "/api/v1/auth/logout":
                return StubResponse(status: 204, headers: [:], body: .data(Data()))
            case "/api/v1/me/api-keys/ak_2":
                return StubResponse(status: 204, headers: [:], body: .data(Data()))
            case "/api/v1/events":
                return StubResponse(
                    status: 200,
                    headers: ["Content-Type": "text/event-stream"],
                    body: .chunks([
                        .init(Data(": keepalive\n\n".utf8)),
                        .init(Data(": keepalive\n\n".utf8), delay: .seconds(10)),
                    ])
                )
            case "/api/v1/system/info":
                return json(systemInfoJSON())
            default:
                return json("{}", status: 404)
            }
        }
        defer { harness.shutdown() }

        let account = sampleAccount(address: harness.server.baseURL, keyID: "ak_old")
        _ = try await harness.accountStore.save(account)
        try harness.secrets.setSecret("hs_old_key", for: account.id)
        let session = SessionModel(
            account: account,
            key: "hs_old_key",
            clientName: "hearthsound-ios-test",
            dependencies: harness.dependencies,
            http: harness.client,
            trustPolicy: harness.trustPolicy,
            accountStore: harness.accountStore,
            clock: harness.clock
        )
        session.start()
        await poll { session.reauthentication != nil }
        let signIn = try #require(session.reauthentication)
        #expect(signIn.username == "admin")

        // Load and play a stored song before the key is rejected.
        let song = Song(id: "tr_1", title: "Stored", artists: [], duration: 120, availability: .local)
        session.playback.play([song], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let token = try #require(harness.engine.loadRecords.first).item.token
        harness.engine.emit(.playing, token: token)
        await poll { session.playback.phase == .playing }
        let stopsBefore = harness.engine.stopCount

        // Re-authenticate with the password.
        signIn.password = "pw"
        signIn.signIn()
        await poll { session.reauthentication == nil }

        #expect(try harness.secrets.secret(for: account.id) == "hs_new_key")
        #expect(session.account.keyID == "ak_2")
        await poll {
            harness.server.requests.contains {
                $0.path == "/api/v1/events" && $0.header("authorization") == "Bearer hs_new_key"
            }
        }
        #expect(harness.server.requests.contains {
            $0.path == "/api/v1/events" && $0.header("authorization") == "Bearer hs_old_key"
        })
        #expect(harness.server.requests.contains {
            $0.path == "/api/v1/events" && $0.header("authorization") == "Bearer hs_new_key"
        })
        #expect(session.playback.phase == .playing)
        #expect(harness.engine.stopCount == stopsBefore)
        let revisionBefore = session.libraryRevision
        await poll {
            harness.server.requests.contains {
                $0.path == "/api/v1/auth/session" && $0.header("authorization") == "Bearer hs_new_key"
            }
        }
        #expect(harness.server.requests.contains {
            $0.path == "/api/v1/auth/session" && $0.header("authorization") == "Bearer hs_new_key"
        })
        #expect(session.reauthentication == nil)
        await poll { session.libraryRevision > revisionBefore }

        await session.signOut()
    }

    /// Checks a newly granted acquire permission reaches playback without relaunching.
    @MainActor
    @Test func refreshedAcquirePermissionIsUsedByPlayback() async throws {
        let acquireCalls = Locked(0)
        let harness = try ScreensHarness { request in
            switch request.path {
            case "/api/v1/events":
                return StubResponse(
                    status: 200,
                    headers: ["Content-Type": "text/event-stream"],
                    body: .chunks([.init(Data(": keepalive\n\n".utf8), delay: .seconds(10))])
                )
            case "/api/v1/auth/session":
                return json(sessionResponseJSON)
            case "/api/v1/system/info":
                return json(systemInfoJSON())
            case "/rest/getSong":
                return restEnvelope(
                    "\"song\":{\"id\":\"tr_r\",\"title\":\"Remote\",\"contentType\":\"\",\"suffix\":\"\",\"size\":0,\"duration\":0,\"hearthsound\":{\"availability\":\"remote\",\"inLibrary\":false}}"
                )
            case "/rest/hsAcquire":
                acquireCalls.update { $0 += 1 }
                return restEnvelope(
                    "\"acquisitions\":{\"acquisition\":[{\"id\":\"ac_r\",\"targetId\":\"tr_r\",\"state\":\"queued\"}]}"
                )
            default:
                return json("{}", status: 404)
            }
        }
        defer { harness.shutdown() }
        let account = sampleAccount(address: harness.server.baseURL, canAcquire: false)
        _ = try await harness.accountStore.save(account)
        try harness.secrets.setSecret("hs_key", for: account.id)
        let session = SessionModel(
            account: account,
            key: "hs_key",
            clientName: "hearthsound-ios-test",
            dependencies: harness.dependencies,
            http: harness.client,
            trustPolicy: harness.trustPolicy,
            accountStore: harness.accountStore,
            clock: harness.clock
        )
        session.start()
        await poll { session.playback.canAcquire }
        #expect(session.playback.canAcquire)
        #expect(session.search.canAcquire)

        let song = Song(id: "tr_r", title: "Remote", artists: [], duration: 120, availability: .remote)
        session.playback.play([song], startingAt: 0)
        await poll { acquireCalls.get() == 1 }
        #expect(acquireCalls.get() == 1)
        await session.signOut()
    }

    /// Checks sign-out stops and invalidates the downloads before it deletes the store.
    @MainActor
    @Test func signOutWaitsForTransfers() async throws {
        let harness = try ScreensHarness { _ in
            json("{}", status: 200)
        }
        defer { harness.shutdown() }
        let account = sampleAccount(address: harness.server.baseURL)
        _ = try await harness.accountStore.save(account)
        try harness.secrets.setSecret("hs_key", for: account.id)
        let session = SessionModel(
            account: account,
            key: "hs_key",
            clientName: "hearthsound-ios-test",
            dependencies: harness.dependencies,
            http: harness.client,
            trustPolicy: harness.trustPolicy,
            accountStore: harness.accountStore,
            clock: harness.clock
        )
        let song = Song(
            id: "tr_1",
            title: "One",
            artists: [],
            duration: 30,
            availability: .local,
            inLibrary: true,
            isExplicit: false,
            hasImage: true
        )
        try await session.library.saveDownloadSource(key: "liked", songs: [song])
        let library = session.library
        let sawSource = Locked(false)
        harness.transfers.onInvalidate = {
            sawSource.set((try? library.downloadSources())?.isEmpty == false)
        }

        harness.server.stop()
        await session.signOut()

        #expect(harness.transfers.invalidated)
        #expect(sawSource.get(), "the downloads were stopped after the store was erased")
        #expect(harness.transfers.cancels.isEmpty || harness.transfers.invalidated)
    }

    /// Checks sign-out with the server down removes local state and reports the key.
    @MainActor
    @Test func signOutWithServerDown() async throws {
        let harness = try ScreensHarness { _ in
            json("{}", status: 200)
        }
        defer { harness.shutdown() }
        let account = sampleAccount(address: harness.server.baseURL)
        _ = try await harness.accountStore.save(account)
        try harness.secrets.setSecret("hs_key", for: account.id)
        let media = MediaDirectory(accountID: account.id, cachesDirectory: harness.cachesDirectory)
        _ = try media.createFile()
        let session = SessionModel(
            account: account,
            key: "hs_key",
            clientName: "hearthsound-ios-test",
            dependencies: harness.dependencies,
            http: harness.client,
            trustPolicy: harness.trustPolicy,
            accountStore: harness.accountStore,
            clock: harness.clock
        )
        let called = Locked(false)
        let notice = Locked<StatusMessage?>(nil)
        session.onSignedOut = { value in
            called.set(true)
            notice.set(value)
        }

        try FileManager.default.createDirectory(at: session.songFiles.directory, withIntermediateDirectories: true)
        let kept = session.songFiles.directory.appendingPathComponent("kept-1")
        try Data(count: 100).write(to: kept)
        await session.songFiles.keep(
            linkedFile: kept,
            songID: "tr_1",
            file: StoredFile(contentType: "audio/flac", suffix: "flac", size: 100, duration: 30)
        )
        let downloads = session.songFiles.downloadsDirectory
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        try Data(count: 100).write(to: downloads.appendingPathComponent("download-1"))

        harness.server.stop()
        await session.signOut()

        #expect(called.get())
        #expect(notice.get() == .keyNotRevoked(keyName: "Hearthsound on iPhone"))
        #expect(try harness.secrets.secret(for: account.id) == nil)
        let remaining = await harness.accountStore.accounts
        #expect(remaining.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: media.url.path))
        #expect(!FileManager.default.fileExists(atPath: session.songFiles.directory.path), "kept songs were left behind")
        #expect(!FileManager.default.fileExists(atPath: downloads.path), "downloads were left behind")
    }

    /// Checks a successful sign-out has no notice.
    @MainActor
    @Test func signOutWithServerUpHasNoNotice() async throws {
        let harness = try ScreensHarness { request in
            if request.path == "/api/v1/me/api-keys/ak_1" {
                return StubResponse(status: 204, headers: [:], body: .data(Data()))
            }
            return json("{}", status: 404)
        }
        defer { harness.shutdown() }
        let account = sampleAccount(address: harness.server.baseURL)
        _ = try await harness.accountStore.save(account)
        try harness.secrets.setSecret("hs_key", for: account.id)
        let session = SessionModel(
            account: account,
            key: "hs_key",
            clientName: "hearthsound-ios-test",
            dependencies: harness.dependencies,
            http: harness.client,
            trustPolicy: harness.trustPolicy,
            accountStore: harness.accountStore,
            clock: harness.clock
        )
        let called = Locked(false)
        let notice = Locked<StatusMessage?>(.server)
        session.onSignedOut = { value in
            called.set(true)
            notice.set(value)
        }
        await session.signOut()
        #expect(called.get())
        #expect(notice.get() == nil)
        #expect(harness.server.requests.contains { $0.path == "/api/v1/me/api-keys/ak_1" })
        #expect(session.playback.queue.isEmpty)
        #expect(session.playback.queue.currentIndex == nil)
        #expect(harness.media.commands == nil)

        // The library sync starts no request after sign-out.
        session.sync.refreshAll()
        try? await Task.sleep(for: .milliseconds(80))
        #expect(!harness.server.requests.contains { $0.path == "/rest/getPlaylists" })
    }

    /// Checks re-authenticating as a different user keeps the account unchanged.
    @MainActor
    @Test func reauthenticationDifferentUserKeepsAccount() async throws {
        let otherLogin = loginSuccessJSON.replacingOccurrences(
            of: "\"id\": \"us_1\"",
            with: "\"id\": \"us_2\""
        )
        let harness = try ScreensHarness { request in
            switch request.path {
            case "/api/v1/events":
                return StubResponse(
                    status: 200,
                    headers: ["Content-Type": "text/event-stream"],
                    body: .chunks([.init(Data(": keepalive\n\n".utf8), delay: .seconds(10))])
                )
            case "/api/v1/auth/session":
                return json(
                    #"{"type":"https://hearthsound.app/problems/unauthenticated","title":"Unauthenticated","status":401,"code":"unauthenticated"}"#,
                    status: 401,
                    headers: ["Content-Type": "application/problem+json"]
                )
            case "/api/v1/auth/login":
                return StubResponse.data(
                    Data(otherLogin.utf8),
                    status: 200,
                    headers: [
                        "Content-Type": "application/json",
                        "Set-Cookie": "hs_session=sess123; Path=/; HttpOnly",
                    ]
                )
            case "/api/v1/me/api-keys":
                return json(createdKeyJSON, status: 201)
            case "/api/v1/auth/logout":
                return StubResponse(status: 204, headers: [:], body: .data(Data()))
            case "/api/v1/me/api-keys/ak_1":
                return StubResponse(status: 204, headers: [:], body: .data(Data()))
            default:
                return json("{}", status: 404)
            }
        }
        defer { harness.shutdown() }
        let account = sampleAccount(address: harness.server.baseURL, keyID: "ak_old")
        _ = try await harness.accountStore.save(account)
        try harness.secrets.setSecret("hs_old_key", for: account.id)
        let session = SessionModel(
            account: account,
            key: "hs_old_key",
            clientName: "hearthsound-ios-test",
            dependencies: harness.dependencies,
            http: harness.client,
            trustPolicy: harness.trustPolicy,
            accountStore: harness.accountStore,
            clock: harness.clock
        )
        session.start()
        await poll { session.reauthentication != nil }
        let signIn = try #require(session.reauthentication)
        signIn.password = "pw"
        signIn.signIn()
        await poll { session.reauthentication?.error == .differentUser(username: "admin") }
        await poll {
            harness.server.requests.contains {
                $0.path == "/api/v1/me/api-keys/ak_1" && $0.method == "DELETE"
            }
        }
        #expect(session.account.userID == "us_1")
        #expect(session.account.keyID == "ak_old")
        #expect(try harness.secrets.secret(for: account.id) == "hs_old_key")
        #expect(session.reauthentication?.error == .differentUser(username: "admin"))
    }

    /// Checks a key save failure during re-authentication discards the new key.
    @MainActor
    @Test func reauthenticationKeySaveFailureDiscardsKey() async throws {
        let harness = try ScreensHarness { request in
            switch request.path {
            case "/api/v1/events":
                return StubResponse(
                    status: 200,
                    headers: ["Content-Type": "text/event-stream"],
                    body: .chunks([.init(Data(": keepalive\n\n".utf8), delay: .seconds(10))])
                )
            case "/api/v1/auth/session":
                return json(
                    #"{"type":"https://hearthsound.app/problems/unauthenticated","title":"Unauthenticated","status":401,"code":"unauthenticated"}"#,
                    status: 401,
                    headers: ["Content-Type": "application/problem+json"]
                )
            case "/api/v1/auth/login":
                return StubResponse.data(
                    Data(loginSuccessJSON.utf8),
                    status: 200,
                    headers: [
                        "Content-Type": "application/json",
                        "Set-Cookie": "hs_session=sess123; Path=/; HttpOnly",
                    ]
                )
            case "/api/v1/me/api-keys":
                return json(createdKeyJSON, status: 201)
            case "/api/v1/auth/logout":
                return StubResponse(status: 204, headers: [:], body: .data(Data()))
            case "/api/v1/me/api-keys/ak_1":
                return StubResponse(status: 204, headers: [:], body: .data(Data()))
            default:
                return json("{}", status: 404)
            }
        }
        defer { harness.shutdown() }
        let account = sampleAccount(address: harness.server.baseURL, keyID: "ak_old")
        _ = try await harness.accountStore.save(account)
        try harness.secrets.setSecret("hs_old_key", for: account.id)
        harness.secrets.failsOnSet = true
        let session = SessionModel(
            account: account,
            key: "hs_old_key",
            clientName: "hearthsound-ios-test",
            dependencies: harness.dependencies,
            http: harness.client,
            trustPolicy: harness.trustPolicy,
            accountStore: harness.accountStore,
            clock: harness.clock
        )
        session.start()
        await poll { session.reauthentication != nil }
        let signIn = try #require(session.reauthentication)
        signIn.password = "pw"
        signIn.signIn()
        await poll { session.reauthentication?.error == .keyNotSaved }
        await poll {
            harness.server.requests.contains {
                $0.path == "/api/v1/me/api-keys/ak_1" && $0.method == "DELETE"
            }
        }
        #expect(session.reauthentication?.error == .keyNotSaved)
        #expect(session.account.keyID == "ak_old")
        #expect(try harness.secrets.secret(for: account.id) == "hs_old_key")
    }

    /// Checks sign-out ignores scene activation, removes an unshared pin and guards repeat calls.
    @MainActor
    @Test func signOutGuardAndPinRemoval() async throws {
        let gate = DispatchSemaphore(value: 0)
        let revokeSeen = Locked(false)
        let harness = try ScreensHarness { request in
            if request.path == "/api/v1/me/api-keys/ak_1" {
                revokeSeen.set(true)
                gate.wait()
                return StubResponse(status: 204, headers: [:], body: .data(Data()))
            }
            return json("{}", status: 404)
        }
        defer {
            gate.signal()
            harness.shutdown()
        }
        let account = sampleAccount(address: harness.server.baseURL, keyID: "ak_1")
        _ = try await harness.accountStore.save(account)
        try harness.secrets.setSecret("hs_key", for: account.id)
        harness.trustPolicy.setPin("pin", for: account.address)
        let session = SessionModel(
            account: account,
            key: "hs_key",
            clientName: "hearthsound-ios-test",
            dependencies: harness.dependencies,
            http: harness.client,
            trustPolicy: harness.trustPolicy,
            accountStore: harness.accountStore,
            clock: harness.clock
        )
        let signOutTask = Task { await session.signOut() }
        await poll { revokeSeen.get() }
        #expect(session.isSigningOut)
        let eventsBefore = harness.server.requests.filter { $0.path == "/api/v1/events" }.count
        session.sceneBecameActive()
        try? await Task.sleep(for: .milliseconds(80))
        let eventsAfter = harness.server.requests.filter { $0.path == "/api/v1/events" }.count
        #expect(eventsAfter == eventsBefore)
        gate.signal()
        await signOutTask.value
        #expect(harness.trustPolicy.pin(
            host: account.address.host ?? "",
            port: TrustPolicy.port(of: account.address)
        ) == nil)
    }

    /// Checks an unauthorized revoke answer produces no removal notice.
    @MainActor
    @Test func signOutUnauthorizedRevokeHasNoNotice() async throws {
        let harness = try ScreensHarness { request in
            if request.path == "/api/v1/me/api-keys/ak_1" {
                return json(
                    #"{"type":"https://hearthsound.app/problems/unauthenticated","title":"Unauthenticated","status":401,"code":"unauthenticated"}"#,
                    status: 401,
                    headers: ["Content-Type": "application/problem+json"]
                )
            }
            return json("{}", status: 404)
        }
        defer { harness.shutdown() }
        let account = sampleAccount(address: harness.server.baseURL, keyID: "ak_1")
        _ = try await harness.accountStore.save(account)
        try harness.secrets.setSecret("hs_key", for: account.id)
        let session = SessionModel(
            account: account,
            key: "hs_key",
            clientName: "hearthsound-ios-test",
            dependencies: harness.dependencies,
            http: harness.client,
            trustPolicy: harness.trustPolicy,
            accountStore: harness.accountStore,
            clock: harness.clock
        )
        let notice = Locked<StatusMessage?>(.server)
        session.onSignedOut = { notice.set($0) }
        await session.signOut()
        #expect(notice.get() == nil)
    }

    /// Checks sign-out keeps a certificate pin shared with another stored account.
    @MainActor
    @Test func signOutKeepsSharedPin() async throws {
        let harness = try ScreensHarness { request in
            if request.path == "/api/v1/me/api-keys/ak_1" {
                return StubResponse(status: 204, headers: [:], body: .data(Data()))
            }
            return json("{}", status: 404)
        }
        defer { harness.shutdown() }
        let account = sampleAccount(id: "account-1", address: harness.server.baseURL, keyID: "ak_1")
        let other = sampleAccount(
            id: "account-2", address: harness.server.baseURL, keyID: "ak_2", userID: "us_2", username: "listener"
        )
        _ = try await harness.accountStore.save(account, makeActive: false)
        _ = try await harness.accountStore.save(other)
        try harness.secrets.setSecret("hs_key", for: account.id)
        harness.trustPolicy.setPin("pin", for: account.address)
        let session = SessionModel(
            account: account,
            key: "hs_key",
            clientName: "hearthsound-ios-test",
            dependencies: harness.dependencies,
            http: harness.client,
            trustPolicy: harness.trustPolicy,
            accountStore: harness.accountStore,
            clock: harness.clock
        )
        await session.signOut()
        let host = account.address.host ?? ""
        let port = TrustPolicy.port(of: account.address)
        #expect(harness.trustPolicy.pin(host: host, port: port) == "pin")
    }

    /// Checks a first failed refresh retries when the event stream connects.
    @MainActor
    @Test func refreshRetriesAfterConnected() async throws {
        let firstDone = DispatchSemaphore(value: 0)
        let sessionCalls = Locked(0)
        let harness = try ScreensHarness { request in
            switch request.path {
            case "/api/v1/events":
                firstDone.wait()
                Thread.sleep(forTimeInterval: 0.2)
                return StubResponse(
                    status: 200,
                    headers: ["Content-Type": "text/event-stream"],
                    body: .chunks([
                        .init(Data(": keepalive\n\n".utf8), delay: .zero),
                        .init(Data(": keepalive\n\n".utf8), delay: .seconds(10)),
                    ])
                )
            case "/api/v1/auth/session":
                let call = sessionCalls.update { value -> Int in
                    value += 1
                    return value
                }
                if call == 1 {
                    firstDone.signal()
                    return json("{}", status: 500)
                }
                return json(sessionResponseJSON)
            case "/api/v1/system/info":
                return json(systemInfoJSON())
            default:
                return json("{}", status: 404)
            }
        }
        defer {
            firstDone.signal()
            harness.shutdown()
        }
        let account = sampleAccount(address: harness.server.baseURL)
        _ = try await harness.accountStore.save(account)
        try harness.secrets.setSecret("hs_key", for: account.id)
        let session = SessionModel(
            account: account,
            key: "hs_key",
            clientName: "hearthsound-ios-test",
            dependencies: harness.dependencies,
            http: harness.client,
            trustPolicy: harness.trustPolicy,
            accountStore: harness.accountStore,
            clock: harness.clock
        )
        session.start()
        await poll { sessionCalls.get() == 2 }
        #expect(sessionCalls.get() == 2, "paths: \(harness.server.requests.map(\.path))")
        await poll { harness.server.requests.contains { $0.path == "/api/v1/system/info" } }
        try? await Task.sleep(for: .milliseconds(80))
        await session.signOut()
    }

    /// Checks a paused catalog song still receives events after entering the background.
    @MainActor
    @Test func backgroundKeepsEventsForPausedCatalogSong() async throws {
        let stored = Locked(false)
        let eventData = Data("event: acquisition.updated\ndata: {\"id\":1,\"type\":\"acquisition.updated\",\"data\":{\"acquisitionId\":\"ac_1\",\"targetId\":\"tr_1\",\"state\":\"completed\"}}\n\n".utf8)
        let harness = try ScreensHarness { request in
            switch request.path {
            case "/api/v1/events":
                return StubResponse(
                    status: 200,
                    headers: ["Content-Type": "text/event-stream"],
                    body: .chunks([
                        .init(eventData, delay: .seconds(5)),
                        .init(Data(": keepalive\n\n".utf8), delay: .seconds(10)),
                    ])
                )
            case "/api/v1/auth/session":
                return json(sessionResponseJSON)
            case "/api/v1/system/info":
                return json(systemInfoJSON())
            case "/rest/getSong":
                if stored.get() {
                    return restEnvelope(
                        "\"song\":{\"id\":\"tr_1\",\"title\":\"Song\",\"contentType\":\"audio/flac\",\"suffix\":\"flac\",\"size\":123,\"duration\":120,\"hearthsound\":{\"availability\":\"local\",\"inLibrary\":true}}"
                    )
                }
                return restEnvelope(
                    "\"song\":{\"id\":\"tr_1\",\"title\":\"Song\",\"contentType\":\"\",\"suffix\":\"\",\"size\":0,\"duration\":0,\"hearthsound\":{\"availability\":\"remote\",\"inLibrary\":false}}"
                )
            case "/rest/hsAcquire":
                return restEnvelope(
                    "\"acquisitions\":{\"acquisition\":[{\"id\":\"ac_1\",\"targetId\":\"tr_1\",\"state\":\"searching\"}]}"
                )
            case "/rest/stream":
                return StubResponse.data(
                    Data(repeating: 1, count: 1024),
                    status: 200,
                    headers: ["Content-Type": "audio/flac"]
                )
            default:
                return json("{}", status: 404)
            }
        }
        defer { harness.shutdown() }
        let account = sampleAccount(address: harness.server.baseURL)
        _ = try await harness.accountStore.save(account)
        try harness.secrets.setSecret("hs_key", for: account.id)
        let session = SessionModel(
            account: account,
            key: "hs_key",
            clientName: "hearthsound-ios-test",
            dependencies: harness.dependencies,
            http: harness.client,
            trustPolicy: harness.trustPolicy,
            accountStore: harness.accountStore,
            clock: harness.clock
        )
        session.start()
        let song = Song(id: "tr_1", title: "Song", artists: [], duration: 120, availability: .remote)
        session.playback.play([song], startingAt: 0)
        await poll {
            if case .waiting(let acquisition) = session.playback.phase {
                return acquisition.id == "ac_1"
            }
            return false
        }
        session.playback.pause()
        session.sceneEnteredBackground()
        stored.set(true)
        await poll { harness.engine.loadRecords.count == 1 }
        #expect(harness.engine.loadRecords.count == 1)
        await session.signOut()
    }

    /// Checks that a new session still delivers the stored playlist songs when
    /// the server is stopped.
    @MainActor
    @Test func storedPlaylistSongsArriveWithServerStopped() async throws {
        let harness = try ScreensHarness { _ in
            json("{}", status: 503)
        }
        defer { harness.shutdown() }
        let account = sampleAccount(address: harness.server.baseURL)
        _ = try await harness.accountStore.save(account)
        try harness.secrets.setSecret("hs_key", for: account.id)

        let playlist = Playlist(id: "pl_1", name: "Mix", songCount: 1, duration: 10, changed: "c1")
        let stored = Song(
            id: "tr_1",
            title: "Stored",
            artists: [ArtistCredit(id: "ar_1", name: "Artist")],
            availability: .local
        )
        do {
            let store = LibraryStore(
                accountID: account.id,
                supportDirectory: harness.supportDirectory,
                log: HSLog { _, _ in }
            )
            await store.replacePlaylists([playlist])
            await store.replaceSongs([stored], in: .playlist("pl_1"), revision: "c1")
        }
        harness.server.stop()

        let session = SessionModel(
            account: account,
            key: "hs_key",
            clientName: "hearthsound-ios-test",
            dependencies: harness.dependencies,
            http: harness.client,
            trustPolicy: harness.trustPolicy,
            accountStore: harness.accountStore,
            clock: harness.clock
        )
        session.start()

        var playlists = session.library.playlists().makeAsyncIterator()
        let firstPlaylists = await playlists.next()
        #expect(firstPlaylists ?? nil == [playlist])
        var songs = session.library.songStream(in: .playlist("pl_1")).makeAsyncIterator()
        let firstSongs = await songs.next()
        #expect(firstSongs ?? nil == [stored])
        await session.signOut()
    }

    /// Checks a stored pending play is sent once the event stream connects.
    @MainActor
    @Test func pendingPlaySentWhenStreamConnects() async throws {
        let connected = Locked(false)
        let harness = try ScreensHarness { request in
            switch request.path {
            case "/api/v1/auth/session":
                return json(sessionResponseJSON)
            case "/api/v1/system/info":
                return json(systemInfoJSON())
            case "/api/v1/events":
                connected.set(true)
                return StubResponse(
                    status: 200,
                    headers: ["Content-Type": "text/event-stream"],
                    body: .chunks([
                        .init(Data(": keepalive\n\n".utf8)),
                        .init(Data(": keepalive\n\n".utf8), delay: .seconds(10)),
                    ])
                )
            case "/rest/scrobble":
                if connected.get() {
                    return restEnvelope("")
                }
                return json("{}", status: 503)
            default:
                return json("{}", status: 404)
            }
        }
        defer { harness.shutdown() }
        let account = sampleAccount(address: harness.server.baseURL)
        _ = try await harness.accountStore.save(account)
        try harness.secrets.setSecret("hs_key", for: account.id)
        let session = SessionModel(
            account: account,
            key: "hs_key",
            clientName: "hearthsound-ios-test",
            dependencies: harness.dependencies,
            http: harness.client,
            trustPolicy: harness.trustPolicy,
            accountStore: harness.accountStore,
            clock: harness.clock
        )
        await session.library.addPlay(PendingPlay(
            id: "play-1",
            songID: "tr_1",
            startedAt: Date(),
            attempts: 0
        ))
        session.start()
        await poll { session.library.pendingPlays().isEmpty }
        #expect(connected.get())
        let sent = harness.server.requests.filter {
            $0.path == "/rest/scrobble" && $0.formValues.contains { $0.name == "submission" && $0.value == "true" }
        }
        #expect(sent.contains { $0.formValues.contains { $0.name == "id" && $0.value == "tr_1" } })
        await session.signOut()
    }

    /// Checks a live paged search list sees an optimistic like made through
    /// the session's actions.
    @MainActor
    @Test func liveSearchListSeesChanges() async throws {
        let harness = try ScreensHarness { request in
            switch request.path {
            case "/api/v1/search":
                return json("""
                {"tracks":[{"id":"tr_1","title":"Song","artists":[],"availability":"local","inLibrary":true,"liked":false,"disliked":false,"hasImage":false,"score":1.0}],"albums":[],"artists":[],"incomplete":false}
                """)
            case "/rest/hsSetFeedback":
                return restEnvelope("")
            default:
                return json("{}", status: 404)
            }
        }
        defer { harness.shutdown() }
        let account = sampleAccount(address: harness.server.baseURL)
        let session = SessionModel(
            account: account,
            key: "hs_key",
            clientName: "hearthsound-ios-test",
            dependencies: harness.dependencies,
            http: harness.client,
            trustPolicy: harness.trustPolicy,
            accountStore: harness.accountStore,
            clock: harness.clock
        )
        let list = session.searchList(kind: .tracks, query: "song")
        await list.loadNextIfNeeded()
        #expect(list.songs.map(\.id) == ["tr_1"])
        session.actions.toggleLike(id: "tr_1", feedback: Feedback())
        #expect(list.songs[0].feedback.isLiked)
        await poll { harness.server.requests.contains { $0.path == "/rest/hsSetFeedback" } }
    }

    /// Checks a like reaches the playing queue's copy and a stale lookup does not undo it.
    @MainActor
    @Test func likeReachesTheQueueAndStaleLookupIsIgnored() async throws {
        let harness = try ScreensHarness { request in
            switch request.path {
            case "/rest/getSong":
                return restEnvelope(
                    "\"song\":{\"id\":\"tr_1\",\"title\":\"Stored\",\"contentType\":\"audio/flac\",\"suffix\":\"flac\",\"size\":123,\"duration\":120,\"hearthsound\":{\"availability\":\"local\",\"inLibrary\":true,\"disliked\":false,\"quality\":{\"format\":\"flac\",\"bitrateKbps\":900,\"sampleRate\":44100,\"bitDepth\":16,\"lossless\":true}}}"
                )
            case "/rest/stream":
                return StubResponse.data(
                    Data(repeating: 1, count: 1024),
                    status: 200,
                    headers: ["Content-Type": "audio/flac"]
                )
            case "/rest/hsSetFeedback":
                return restEnvelope("")
            case "/api/v1/events":
                return StubResponse(
                    status: 200,
                    headers: ["Content-Type": "text/event-stream"],
                    body: .chunks([.init(Data(": keepalive\n\n".utf8), delay: .seconds(10))])
                )
            case "/api/v1/auth/session":
                return json(sessionResponseJSON)
            case "/api/v1/system/info":
                return json(systemInfoJSON())
            default:
                return json("{}", status: 404)
            }
        }
        defer { harness.shutdown() }
        let account = sampleAccount(address: harness.server.baseURL)
        _ = try await harness.accountStore.save(account)
        try harness.secrets.setSecret("hs_key", for: account.id)
        let session = SessionModel(
            account: account,
            key: "hs_key",
            clientName: "hearthsound-ios-test",
            dependencies: harness.dependencies,
            http: harness.client,
            trustPolicy: harness.trustPolicy,
            accountStore: harness.accountStore,
            clock: harness.clock
        )
        let song = Song(id: "tr_1", title: "Stored", artists: [], duration: 120, availability: .local)
        session.playback.play([song], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let token = try #require(harness.engine.loadRecords.first).item.token
        harness.engine.emit(.playing, token: token)
        await poll { session.playback.phase == .playing }
        #expect(session.playback.queue.songs.first?.feedback.isLiked == false)

        session.actions.toggleLike(id: "tr_1", feedback: Feedback())
        #expect(session.playback.queue.songs.first?.feedback.isLiked == true)

        let stale = Song(
            id: "tr_1",
            title: "Stored",
            artists: [],
            duration: 120,
            availability: .local,
            inLibrary: true,
            feedback: Feedback()
        )
        session.playback.onSongRead?(stale)
        #expect(session.playback.queue.songs.first?.feedback.isLiked == true)

        await poll { harness.server.requests.contains { $0.path.hasSuffix("/rest/hsSetFeedback") } }
        session.playback.onSongRead?(stale)
        #expect(session.playback.queue.songs.first?.feedback.isLiked == true)

        // The quiet time counts from the moment the write finished, so the clock may only move after that.
        await poll { !session.actions.hasPendingWrite("tr_1") }
        harness.clock.advance(by: .seconds(LibraryActions.settleWindow + 0.5))
        #expect(session.actions.isSettled("tr_1"))
        session.playback.onSongRead?(stale)
        #expect(session.playback.queue.songs.first?.feedback.isLiked == false)
    }

    /// A launch reads the fetches once, however many reasons it has to, reads them again after lost events while the
    /// screen is closed, and forgets them on sign-out; the Fetches row follows the account's permissions.
    @MainActor
    @Test func fetchesLoadOnConnectAndClearOnSignOut() async throws {
        // The first frame only opens the stream; the second one reports lost events.
        let lost = Data(
            "event: system.notice\ndata: {\"at\":1,\"type\":\"system.notice\",\"data\":{\"level\":\"warn\",\"message\":\"Events were lost.\",\"code\":\"events-lost\"}}\n\n".utf8
        )
        let harness = try ScreensHarness { request in
            switch request.path {
            case "/api/v1/events":
                return StubResponse(
                    status: 200,
                    headers: ["Content-Type": "text/event-stream"],
                    body: .chunks([
                        .init(lost),
                        .init(lost, delay: .milliseconds(500)),
                        .init(Data(": keepalive\n\n".utf8), delay: .seconds(10)),
                    ])
                )
            case "/rest/hsGetAcquisitions":
                return restEnvelope(
                    "\"acquisitions\":{\"acquisition\":[{\"id\":\"ac_1\",\"targetId\":\"tr_1\",\"state\":\"downloading\",\"percent\":40}]}"
                )
            case "/api/v1/auth/session":
                return json(sessionResponseJSON)
            case "/api/v1/system/info":
                return json(systemInfoJSON())
            default:
                return json("{}", status: 404)
            }
        }
        defer { harness.shutdown() }
        let account = sampleAccount(address: harness.server.baseURL)
        _ = try await harness.accountStore.save(account)
        try harness.secrets.setSecret("hs_key", for: account.id)
        let session = SessionModel(
            account: account,
            key: "hs_key",
            clientName: "hearthsound-ios-test",
            dependencies: harness.dependencies,
            http: harness.client,
            trustPolicy: harness.trustPolicy,
            accountStore: harness.accountStore,
            clock: harness.clock
        )
        #expect(session.showsFetches)
        session.start()
        session.sceneBecameActive()
        session.networkChanged(NetworkPath(isSatisfied: true, isExpensive: false))
        await poll { session.fetches.rows.count == 1 && session.fetches.count == 1 }
        #expect(session.fetches.rows[0].id == "ac_1")
        #expect(session.fetches.rows[0].status == .downloading(percent: 40))
        let reads = { harness.server.requests.filter { $0.path == "/rest/hsGetAcquisitions" }.count }
        await poll { reads() >= 2 }
        #expect(reads() == 2, "one read for the launch and one for the lost events, not \(reads())")

        await session.signOut()
        #expect(session.fetches.rows.isEmpty)
        #expect(session.fetches.count == 0)
        let after = harness.server.requests.filter { $0.path == "/rest/hsGetAcquisitions" }.count
        harness.clock.advance(by: .seconds(3))
        try? await Task.sleep(for: .milliseconds(60))
        #expect(harness.server.requests.filter { $0.path == "/rest/hsGetAcquisitions" }.count == after)

        // An account that may not acquire and is no administrator gets no Fetches row.
        let limited = Account(
            id: "account-2",
            address: harness.server.baseURL,
            userID: "us_2",
            username: "listener",
            displayName: "Listener",
            keyID: nil,
            isAdmin: false,
            canAcquire: false,
            canDownload: false,
            pinnedKeySHA256: nil,
            serverVersion: .minimum
        )
        let other = SessionModel(
            account: limited,
            key: "hs_key",
            clientName: "hearthsound-ios-test",
            dependencies: harness.dependencies,
            http: harness.client,
            trustPolicy: harness.trustPolicy,
            accountStore: harness.accountStore,
            clock: harness.clock
        )
        #expect(!other.showsFetches)
    }

    /// The content is read without the event stream when the server is slow to accept it.
    @MainActor
    @Test func contentIsReadWhileTheEventStreamHangs() async throws {
        let gate = DispatchSemaphore(value: 0)
        let harness = try ScreensHarness { request in
            if request.path == "/api/v1/events" {
                gate.wait()
            }
            return json("{}", status: 404)
        }
        defer {
            gate.signal()
            harness.shutdown()
        }
        let account = sampleAccount(address: harness.server.baseURL)
        _ = try await harness.accountStore.save(account)
        try harness.secrets.setSecret("hs_key", for: account.id)
        let session = SessionModel(
            account: account,
            key: "hs_key",
            clientName: "hearthsound-ios-test",
            dependencies: harness.dependencies,
            http: harness.client,
            trustPolicy: harness.trustPolicy,
            accountStore: harness.accountStore,
            clock: harness.clock
        )
        session.start()
        await poll {
            harness.clock.advance(by: .seconds(1))
            return harness.server.requests.contains { $0.path == "/rest/hsGetAcquisitions" }
        }
        #expect(harness.server.requests.contains { $0.path == "/rest/hsGetAcquisitions" })
        gate.signal()
        await session.signOut()
    }
    /// The connection check reports offline without a path, unreachable for a server that never
    /// answers, and online again when it answers.
    @MainActor
    @Test func connectionCheckStatuses() async throws {
        let answers = Locked(true)
        let harness = try ScreensHarness { request in
            if request.path.hasSuffix("/rest/getOpenSubsonicExtensions") {
                if answers.get() {
                    return restEnvelope(#""type":"hearthsound","version":"1.16.1","serverVersion":"0.7.2""#)
                }
                return StubResponse(
                    status: 200,
                    headers: ["Content-Type": "application/json"],
                    body: .chunks([.init(Data("{\"subsonic-response\":".utf8), delay: .seconds(30))])
                )
            }
            return json("{}", status: 404)
        }
        defer { harness.shutdown() }
        let account = sampleAccount(address: harness.server.baseURL)
        _ = try await harness.accountStore.save(account)
        try harness.secrets.setSecret("hs_key", for: account.id)
        let session = SessionModel(
            account: account,
            key: "hs_key",
            clientName: "hearthsound-ios-test",
            dependencies: harness.dependencies,
            http: harness.client,
            trustPolicy: harness.trustPolicy,
            accountStore: harness.accountStore,
            clock: harness.clock
        )
        #expect(session.connectionStatus == .checking)

        session.networkChanged(NetworkPath(isSatisfied: false, isExpensive: false))
        #expect(session.connectionStatus == .offline)

        session.networkChanged(NetworkPath(isSatisfied: true, isExpensive: false))
        await poll { session.connectionStatus == .online }

        // A server that never answers is unreachable after the five second limit.
        answers.set(false)
        session.networkChanged(NetworkPath(isSatisfied: false, isExpensive: false))
        #expect(session.connectionStatus == .offline)
        session.networkChanged(NetworkPath(isSatisfied: true, isExpensive: false))
        await poll { session.connectionStatus == .unreachable }

        // A pull to refresh checks again and comes back online.
        answers.set(true)
        await session.reconnectIfNeeded()
        #expect(session.connectionStatus == .online)
    }

    /// A downloaded album starts from the stored list without asking the server for it.
    @MainActor
    @Test func downloadedAlbumStartsWithoutRequest() async throws {
        let albumRequests = Locked(0)
        let harness = try ScreensHarness { request in
            switch request.path {
            case "/api/v1/albums/al_1":
                albumRequests.update { $0 += 1 }
                return json("{}", status: 404)
            case "/api/v1/auth/session":
                return json(sessionResponseJSON)
            case "/api/v1/system/info":
                return json(systemInfoJSON())
            case "/api/v1/events":
                return StubResponse(
                    status: 200,
                    headers: ["Content-Type": "text/event-stream"],
                    body: .chunks([
                        .init(Data(": keepalive\n\n".utf8)),
                        .init(Data(": keepalive\n\n".utf8), delay: .seconds(30)),
                    ])
                )
            case "/rest/getSong":
                return restEnvelope(
                    #""song":{"id":"tr_1","title":"One","contentType":"audio/flac","suffix":"flac","size":123,"duration":120,"hearthsound":{"availability":"local","inLibrary":true}}"#
                )
            case "/rest/stream":
                return StubResponse.data(
                    Data(repeating: 1, count: 1024),
                    status: 200,
                    headers: ["Content-Type": "audio/flac"]
                )
            default:
                return restEnvelope("")
            }
        }
        defer { harness.shutdown() }
        let account = sampleAccount(address: harness.server.baseURL)
        _ = try await harness.accountStore.save(account)
        try harness.secrets.setSecret("hs_key", for: account.id)
        let session = SessionModel(
            account: account,
            key: "hs_key",
            clientName: "hearthsound-ios-test",
            dependencies: harness.dependencies,
            http: harness.client,
            trustPolicy: harness.trustPolicy,
            accountStore: harness.accountStore,
            clock: harness.clock
        )
        let song = Song(id: "tr_1", title: "One", artists: [], duration: 30, availability: .local)
        await session.library.replaceSongs([song], in: .album("al_1"), revision: nil, keepsDetails: true)
        try await session.library.saveDownloadSource(key: "album:al_1", songs: [song])
        session.start()
        await poll { session.connectionStatus == .online }

        let error = await session.play(.album("al_1"), shuffled: false)
        #expect(error == nil)
        #expect(session.playback.queue.songs.map(\.id) == ["tr_1"])
        #expect(albumRequests.get() == 0)
        await session.signOut()
    }

    /// Closing a session keeps the database, files, secret and account, revokes no key and lets the session go.
    @MainActor
    @Test func closeKeepsDataAndReleasesSession() async throws {
        let harness = try ScreensHarness { _ in
            json("{}", status: 200)
        }
        defer { harness.shutdown() }
        let account = sampleAccount(address: harness.server.baseURL)
        _ = try await harness.accountStore.save(account)
        try harness.secrets.setSecret("hs_key", for: account.id)
        let media = MediaDirectory(accountID: account.id, cachesDirectory: harness.cachesDirectory)
        let song = Song(
            id: "tr_1",
            title: "One",
            artists: [],
            duration: 30,
            availability: .local,
            inLibrary: true,
            isExplicit: false,
            hasImage: true
        )
        weak var reference: SessionModel?
        var library: LibraryStore?
        var mediaFile: URL?
        do {
            let session = SessionModel(
                account: account,
                key: "hs_key",
                clientName: "hearthsound-ios-test",
                dependencies: harness.dependencies,
                http: harness.client,
                trustPolicy: harness.trustPolicy,
                accountStore: harness.accountStore,
                clock: harness.clock
            )
            reference = session
            library = session.library
            mediaFile = try media.createFile()
            try await session.library.saveDownloadSource(key: "liked", songs: [song])
            await session.library.setSetting("kept", key: "probe")
            await session.close()
        }
        await poll { reference == nil }
        #expect(reference == nil, "the session was not released")
        #expect(harness.transfers.invalidated)
        #expect(try harness.secrets.secret(for: account.id) == "hs_key")
        let accounts = await harness.accountStore.accounts
        #expect(accounts.map(\.id) == [account.id])
        #expect(try FileManager.default.fileExists(atPath: #require(mediaFile).path))
        #expect(!harness.server.requests.contains { $0.method == "DELETE" }, "closing revoked a key")
        let databaseFile = harness.supportDirectory
            .appendingPathComponent("accounts/\(account.id)/library.sqlite")
        #expect(FileManager.default.fileExists(atPath: databaseFile.path))

        // A write through the closed store does nothing, and the stored data is still there.
        await library?.setSetting("changed", key: "probe")
        let reopened = LibraryStore(
            accountID: account.id,
            supportDirectory: harness.supportDirectory,
            log: HSLog { _, _ in }
        )
        defer { reopened.close() }
        #expect(reopened.setting(String.self, key: "probe") == "kept")
        #expect((try reopened.downloadSources()).isEmpty == false)
    }

    /// What the password change stub answers and whether the old key still works.
    private struct PasswordPlan: Sendable {
        /// Whether the sign-in refuses the password.
        var refusesSignIn = false
        /// The answer of the password change; nil answers 204.
        var passwordAnswer: StubResponse?
        /// How long the password change answer takes, when set.
        var passwordDelay: Duration?
        /// How many key creations fail before one succeeds.
        var keyFailures = 0
        /// Whether the session endpoint refuses the old key.
        var oldKeyDead = false
        /// Whether the session endpoint refuses the new key.
        var newKeyDead = false
        /// The answer of the feedback endpoint.
        var feedbackAnswer: StubResponse = restEnvelope("")
    }

    /// Builds the stub handler of the password change tests.
    ///
    /// - Parameters:
    ///   - plan: The answers.
    ///   - onPassword: Called when the password change request arrives.
    /// - Returns: The handler for the harness.
    private func passwordHandler(
        _ plan: Locked<PasswordPlan>,
        onPassword: @escaping @Sendable () -> Void = {}
    ) -> @Sendable (StubRequest) -> StubResponse {
        { request in
            switch request.path {
            case "/api/v1/auth/login":
                if plan.get().refusesSignIn {
                    return json(
                        #"{"type":"https://hearthsound.app/problems/unauthenticated","title":"Unauthenticated","status":401,"code":"unauthenticated"}"#,
                        status: 401,
                        headers: ["Content-Type": "application/problem+json"]
                    )
                }
                return StubResponse.data(
                    Data(loginSuccessJSON.utf8),
                    status: 200,
                    headers: [
                        "Content-Type": "application/json",
                        "Set-Cookie": "hs_session=sess123; Path=/; HttpOnly",
                    ]
                )
            case "/api/v1/me/password":
                onPassword()
                let current = plan.get()
                if let answer = current.passwordAnswer {
                    return answer
                }
                if let delay = current.passwordDelay {
                    return StubResponse.chunks([.init(Data("".utf8), delay: delay)], status: 204)
                }
                return StubResponse(status: 204, headers: [:], body: .data(Data()))
            case "/api/v1/me/api-keys":
                if request.method == "POST" {
                    let fails = plan.update { value -> Bool in
                        guard value.keyFailures > 0 else { return false }
                        value.keyFailures -= 1
                        return true
                    }
                    if fails {
                        return StubResponse(status: 500, headers: [:], body: .data(Data("{}".utf8)))
                    }
                    return json(
                        #"{"id":"ak_new","name":"Hearthsound on iPhone","prefix":"hs_new","createdAt":1700000000001,"secret":"hs_new_key"}"#,
                        status: 201
                    )
                }
                return json("{}", status: 404)
            case "/api/v1/auth/logout":
                return StubResponse(status: 204, headers: [:], body: .data(Data()))
            case "/api/v1/auth/session":
                let bearer = request.header("authorization")
                let current = plan.get()
                if bearer == "Bearer hs_new_key", !current.newKeyDead {
                    return json(sessionResponseJSON)
                }
                if bearer == "Bearer hs_key", !current.oldKeyDead {
                    return json(sessionResponseJSON)
                }
                return json(
                    #"{"type":"https://hearthsound.app/problems/unauthenticated","title":"Unauthenticated","status":401,"code":"unauthenticated"}"#,
                    status: 401,
                    headers: ["Content-Type": "application/problem+json"]
                )
            case "/api/v1/system/info":
                return json(systemInfoJSON())
            case "/api/v1/events":
                return StubResponse(
                    status: 200,
                    headers: ["Content-Type": "text/event-stream"],
                    body: .chunks([.init(Data(": keepalive\n\n".utf8), delay: .seconds(10))])
                )
            case "/rest/getSong":
                return restEnvelope(
                    #""song":{"id":"tr_1","title":"One","contentType":"audio/flac","suffix":"flac","size":400,"duration":120,"hearthsound":{"availability":"local","inLibrary":true}}"#
                )
            case "/rest/stream":
                return StubResponse.data(
                    Data(repeating: 1, count: 1024),
                    status: 200,
                    headers: ["Content-Type": "audio/flac"]
                )
            case "/rest/hsSetFeedback":
                return plan.get().feedbackAnswer
            default:
                if request.method == "DELETE", request.path.hasPrefix("/api/v1/me/api-keys/") {
                    return StubResponse(status: 204, headers: [:], body: .data(Data()))
                }
                return restEnvelope("")
            }
        }
    }

    /// Builds a started session over a harness with the password change stub.
    @MainActor
    private func makeStartedSession(_ harness: ScreensHarness) async throws -> SessionModel {
        let account = sampleAccount(address: harness.server.baseURL, keyID: "ak_old")
        _ = try await harness.accountStore.save(account)
        try harness.secrets.setSecret("hs_key", for: account.id)
        let session = SessionModel(
            account: account,
            key: "hs_key",
            clientName: "hearthsound-ios-test",
            dependencies: harness.dependencies,
            http: harness.client,
            trustPolicy: harness.trustPolicy,
            accountStore: harness.accountStore,
            clock: harness.clock
        )
        session.start()
        await poll { session.connectionStatus == .online }
        return session
    }

    /// A password change takes over the new key without a sign-in sheet, while the old key answers 401.
    @MainActor
    @Test func changePasswordAdoptsNewKeyWithoutSignIn() async throws {
        let plan = Locked(PasswordPlan())
        let harness = try ScreensHarness(handler: passwordHandler(plan, onPassword: {
            plan.update { $0.oldKeyDead = true }
        }))
        defer { harness.shutdown() }
        let session = try await makeStartedSession(harness)
        await poll {
            harness.server.requests.contains {
                $0.path == "/api/v1/events" && $0.header("authorization") == "Bearer hs_key"
            }
        }

        let result = await session.changePassword(current: "old-one-1", new: "new-one-22")
        #expect(result == .changed)
        #expect(session.reauthentication == nil, "a sign-in sheet opened after the change")
        #expect(session.account.keyID == "ak_new")
        #expect(try harness.secrets.secret(for: session.account.id) == "hs_new_key")
        await poll { harness.server.requests.contains { $0.path == "/api/v1/auth/logout" } }
        let paths = harness.server.requests.map(\.path)
        let login = try #require(paths.firstIndex(of: "/api/v1/auth/login"))
        let change = try #require(paths.firstIndex(of: "/api/v1/me/password"))
        let create = try #require(paths[change...].firstIndex(of: "/api/v1/me/api-keys"))
        let logout = try #require(paths[create...].firstIndex(of: "/api/v1/auth/logout"))
        #expect(login < change)
        #expect(change < create)
        #expect(create < logout)
        await poll {
            harness.server.requests.contains {
                $0.path == "/api/v1/events" && $0.header("authorization") == "Bearer hs_new_key"
            }
        }
        #expect(harness.server.requests.contains {
            $0.path == "/api/v1/events" && $0.header("authorization") == "Bearer hs_new_key"
        }, "the event stream did not restart with the new key")
        await poll { session.connectionStatus == .online }
        #expect(session.reauthentication == nil)
    }

    /// Running downloads are cancelled before the change is sent and start again with the new key.
    @MainActor
    @Test func changePasswordRestartsTransfersWithTheNewKey() async throws {
        let plan = Locked(PasswordPlan())
        let box = Locked<FakeTransfers?>(nil)
        let cancelsAtPassword = Locked<Int?>(nil)
        let harness = try ScreensHarness(handler: passwordHandler(plan, onPassword: {
            cancelsAtPassword.set(box.get()?.cancels.count)
            plan.update { $0.oldKeyDead = true }
        }))
        defer { harness.shutdown() }
        box.set(harness.transfers)
        let session = try await makeStartedSession(harness)
        let song = Song(id: "tr_1", title: "One", artists: [], duration: 120, availability: .local)
        try await session.library.saveDownloadSource(key: "liked", songs: [song])
        session.downloads.connected()
        await poll { harness.transfers.starts.count == 1 }
        let firstURL = try #require(harness.transfers.starts.first?.0.url?.absoluteString)
        #expect(firstURL.contains("apiKey=hs_key"))

        let result = await session.changePassword(current: "old-one-1", new: "new-one-22")
        #expect(result == .changed)
        #expect(cancelsAtPassword.get() == 1, "the running transfer was not cancelled before the change")
        #expect(harness.transfers.cancels.first == ["tr_1"])
        await poll { harness.transfers.starts.count >= 2 }
        let restarted = try #require(harness.transfers.starts.last?.0.url?.absoluteString)
        #expect(restarted.contains("apiKey=hs_new_key"), "the download restarted with the old key")
    }

    /// A song refused with 401 while the password changes goes on with the new key at its position.
    @MainActor
    @Test func changePasswordKeepsTheSongPlaying() async throws {
        let plan = Locked(PasswordPlan())
        plan.update { $0.passwordDelay = .milliseconds(400) }
        let harness = try ScreensHarness(handler: passwordHandler(plan, onPassword: {
            plan.update { $0.oldKeyDead = true }
        }))
        defer { harness.shutdown() }
        let session = try await makeStartedSession(harness)
        let song = Song(id: "tr_1", title: "One", artists: [], duration: 120, availability: .local)
        session.playback.play([song], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let first = try #require(harness.engine.loadRecords.first)
        harness.engine.emit(.playing, token: first.item.token)
        await poll { session.playback.phase == .playing }
        harness.engine.emit(.position(30, received: nil), token: first.item.token)
        await poll { session.playback.position == 30 }

        let change = Task { await session.changePassword(current: "old-one-1", new: "new-one-22") }
        await poll { harness.server.requests.contains { $0.path == "/api/v1/me/password" } }
        harness.engine.emit(.failed(.unauthorized), token: first.item.token)
        let result = await change.value
        #expect(result == .changed)
        #expect(session.reauthentication == nil)
        await waitForDeadline(harness.clock, after: 0.5)
        harness.clock.advance(by: .seconds(0.51))
        await poll { harness.engine.loadRecords.count == 2 }
        let second = try #require(harness.engine.loadRecords.last)
        #expect(second.position == 30)
        #expect(session.playback.phase != .failed(.playback(.unauthorized)))
    }

    /// A late 401 of the old key opens nothing, while a 401 of the new key opens Sign In.
    @MainActor
    @Test func lateUnauthorizedChecksTheCurrentKey() async throws {
        let plan = Locked(PasswordPlan())
        plan.update {
            $0.feedbackAnswer = StubResponse.chunks(
                [.init(Data("".utf8), delay: .milliseconds(400))],
                status: 401
            )
        }
        let harness = try ScreensHarness(handler: passwordHandler(plan, onPassword: {
            plan.update { $0.oldKeyDead = true }
        }))
        defer { harness.shutdown() }
        let session = try await makeStartedSession(harness)

        // A like sent with the old key is refused while the change runs; its 401 arrives after the swap.
        session.actions.toggleLike(id: "tr_1", feedback: Feedback())
        let result = await session.changePassword(current: "old-one-1", new: "new-one-22")
        #expect(result == .changed)
        await poll {
            harness.server.requests.contains {
                $0.path == "/api/v1/auth/session" && $0.header("authorization") == "Bearer hs_new_key"
            }
        }
        try? await Task.sleep(for: .milliseconds(100))
        #expect(session.reauthentication == nil, "a late 401 of the old key opened Sign In")

        // A 401 of the new key opens Sign In once the session endpoint refuses the new key.
        plan.update { $0.newKeyDead = true }
        session.actions.toggleLike(id: "tr_2", feedback: Feedback())
        await poll { session.reauthentication != nil }
        #expect(session.reauthentication != nil)
    }

    /// A wrong password keeps the old key and touches neither downloads nor the event stream.
    @MainActor
    @Test func wrongPasswordLeavesEverythingAlone() async throws {
        let plan = Locked(PasswordPlan())
        plan.update { $0.refusesSignIn = true }
        let passwordRequests = Locked(0)
        let harness = try ScreensHarness(handler: passwordHandler(plan, onPassword: {
            passwordRequests.update { $0 += 1 }
        }))
        defer { harness.shutdown() }
        let session = try await makeStartedSession(harness)
        await poll {
            harness.server.requests.contains { $0.path == "/api/v1/events" }
        }
        let eventsBefore = harness.server.requests.filter { $0.path == "/api/v1/events" }.count

        let result = await session.changePassword(current: "wrong", new: "new-one-22")
        #expect(result == .wrongPassword)
        #expect(passwordRequests.get() == 0)
        #expect(try harness.secrets.secret(for: session.account.id) == "hs_key")
        #expect(session.account.keyID == "ak_old")
        #expect(harness.transfers.cancels.isEmpty)
        #expect(!harness.server.requests.contains { $0.path == "/api/v1/auth/logout" })
        try? await Task.sleep(for: .milliseconds(100))
        #expect(harness.server.requests.filter { $0.path == "/api/v1/events" }.count == eventsBefore)
    }

    /// A password change that creates no key opens Sign In and answers signInNeeded.
    @MainActor
    @Test func passwordChangeWithoutKeyOpensSignIn() async throws {
        let plan = Locked(PasswordPlan())
        plan.update { $0.keyFailures = 2 }
        let harness = try ScreensHarness(handler: passwordHandler(plan, onPassword: {
            plan.update { $0.oldKeyDead = true }
        }))
        defer { harness.shutdown() }
        let session = try await makeStartedSession(harness)

        let result = await session.changePassword(current: "old-one-1", new: "new-one-22")
        #expect(result == .signInNeeded)
        #expect(session.reauthentication != nil)
        #expect(try harness.secrets.secret(for: session.account.id) == "hs_key")
        let creations = harness.server.requests.filter { $0.path == "/api/v1/me/api-keys" && $0.method == "POST" }
        #expect(creations.count == 2)
    }

    /// A Sign In sheet that opened while the old key was dead closes when the change brings a new key.
    @MainActor
    @Test func changePasswordClosesAnOpenSignIn() async throws {
        let plan = Locked(PasswordPlan())
        plan.update {
            $0.feedbackAnswer = StubResponse.chunks([.init(Data("".utf8), delay: .zero)], status: 401)
        }
        let harness = try ScreensHarness(handler: passwordHandler(plan))
        defer { harness.shutdown() }
        let session = try await makeStartedSession(harness)
        plan.update { $0.oldKeyDead = true }
        session.actions.toggleLike(id: "tr_1", feedback: Feedback())
        await poll { session.reauthentication != nil }

        let result = await session.changePassword(current: "old-one-1", new: "new-one-22")
        #expect(result == .changed)
        #expect(session.reauthentication == nil, "the sign-in sheet stayed open after the change")
        #expect(try harness.secrets.secret(for: session.account.id) == "hs_new_key")
    }

    /// A new key the Keychain refuses is revoked at once, and Sign In opens for a key that can be kept.
    @MainActor
    @Test func passwordChangeKeychainRefusalOpensSignIn() async throws {
        let plan = Locked(PasswordPlan())
        let harness = try ScreensHarness(handler: passwordHandler(plan, onPassword: {
            plan.update { $0.oldKeyDead = true }
        }))
        defer { harness.shutdown() }
        let session = try await makeStartedSession(harness)
        harness.secrets.failsOnSet = true

        let result = await session.changePassword(current: "old-one-1", new: "new-one-22")
        #expect(result == .signInNeeded)
        #expect(session.reauthentication != nil)
        #expect(session.account.keyID == "ak_old")
        #expect(try harness.secrets.secret(for: session.account.id) == "hs_key")
        let revoke = harness.server.requests.first {
            $0.method == "DELETE" && $0.path == "/api/v1/me/api-keys/ak_new"
        }
        let request = try #require(revoke)
        #expect(request.header("authorization") == "Bearer hs_new_key", "the stored key was revoked instead of the new one")
    }

    /// A lost answer with a dead old key leaves the downloads paused until the listener signs in again.
    @MainActor
    @Test func lostPasswordAnswerDoesNotResumeDownloadsWithDeadKey() async throws {
        let plan = Locked(PasswordPlan())
        plan.update {
            $0.passwordAnswer = StubResponse(status: 500, headers: [:], body: .data(Data("{}".utf8)))
        }
        let harness = try ScreensHarness(handler: passwordHandler(plan, onPassword: {
            plan.update { $0.oldKeyDead = true }
        }))
        defer { harness.shutdown() }
        let session = try await makeStartedSession(harness)
        let song = Song(id: "tr_1", title: "One", artists: [], duration: 120, availability: .local)
        try await session.library.saveDownloadSource(key: "liked", songs: [song])
        session.downloads.connected()
        await poll { harness.transfers.starts.count == 1 }

        let result = await session.changePassword(current: "old-one-1", new: "new-one-22")
        #expect(result == .failed(.server(status: 500)))
        await poll { session.reauthentication != nil }
        try? await Task.sleep(for: .milliseconds(200))
        #expect(harness.transfers.starts.count == 1, "a download started again with the dead key")
        #expect(harness.transfers.cancels == [["tr_1"]])
    }

    /// A lost answer opens Sign In when the old key is dead, and runs downloads and events when it still works.
    @MainActor
    @Test func lostPasswordAnswerChecksTheKey() async throws {
        let serverError = StubResponse(status: 500, headers: [:], body: .data(Data("{}".utf8)))
        // The change happened although the answer was lost: the old key is dead.
        let deadPlan = Locked(PasswordPlan())
        deadPlan.update { $0.passwordAnswer = serverError }
        let deadHarness = try ScreensHarness(handler: passwordHandler(deadPlan, onPassword: {
            deadPlan.update { $0.oldKeyDead = true }
        }))
        defer { deadHarness.shutdown() }
        let deadSession = try await makeStartedSession(deadHarness)
        let deadResult = await deadSession.changePassword(current: "old-one-1", new: "new-one-22")
        #expect(deadResult == .failed(.server(status: 500)))
        await poll { deadSession.reauthentication != nil }
        #expect(deadSession.reauthentication != nil)

        // The change did not happen: the old key still works, so no Sign In opens and everything goes on.
        let alivePlan = Locked(PasswordPlan())
        alivePlan.update { $0.passwordAnswer = serverError }
        let aliveHarness = try ScreensHarness(handler: passwordHandler(alivePlan))
        defer { aliveHarness.shutdown() }
        let aliveSession = try await makeStartedSession(aliveHarness)
        await poll { aliveHarness.server.requests.contains { $0.path == "/api/v1/events" } }
        let aliveResult = await aliveSession.changePassword(current: "old-one-1", new: "new-one-22")
        #expect(aliveResult == .failed(.server(status: 500)))
        await poll {
            aliveHarness.server.requests.filter { $0.path == "/api/v1/events" }.count >= 2
        }
        await poll { aliveSession.connectionStatus == .online }
        #expect(aliveSession.reauthentication == nil)
        #expect(try aliveHarness.secrets.secret(for: aliveSession.account.id) == "hs_key")
    }

    /// The account's own key is recognized by its id and by the prefix of the key in use.
    @MainActor
    @Test func ownKeyIsRecognizedByIdAndPrefix() async throws {
        let plan = Locked(PasswordPlan())
        let harness = try ScreensHarness(handler: passwordHandler(plan))
        defer { harness.shutdown() }
        let session = try await makeStartedSession(harness)
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        #expect(session.isOwnKey(Credential(id: "ak_old", name: "By id", prefix: "hs_other", createdAt: now)))
        #expect(session.isOwnKey(Credential(id: "ak_other", name: "By prefix", prefix: "hs_k", createdAt: now)))
        #expect(!session.isOwnKey(Credential(id: "ak_other", name: "Empty prefix", prefix: "", createdAt: now)))
        #expect(!session.isOwnKey(Credential(id: "ak_other", name: "App password", createdAt: now)))
        #expect(!session.isOwnKey(Credential(id: "ak_other", name: "Other key", prefix: "hs_zzzzzzzz", createdAt: now)))
    }

    /// The credentials page asks with the session's key, and a refused key opens Sign In.
    @MainActor
    @Test func credentialsModelUsesTheSessionKey() async throws {
        let plan = Locked(PasswordPlan())
        let base = passwordHandler(plan, onPassword: {
            plan.update { $0.oldKeyDead = true }
        })
        let serverError = Locked(false)
        let harness = try ScreensHarness(handler: { request in
            if request.path == "/api/v1/me/api-keys", request.method == "GET" {
                if serverError.get() {
                    return json(
                        #"{"type":"https://hearthsound.app/problems/unauthenticated","title":"Unauthenticated","status":401,"code":"unauthenticated"}"#,
                        status: 401,
                        headers: ["Content-Type": "application/problem+json"]
                    )
                }
                return json(
                    #"[{"id":"ak_1","name":"This device","prefix":"hs_k","createdAt":1798792346634}]"#
                )
            }
            return base(request)
        })
        defer { harness.shutdown() }
        let session = try await makeStartedSession(harness)

        let model = session.credentialsModel(.apiKey)
        await model.load()
        #expect(model.phase == .loaded)
        #expect(model.credentials.map(\.id) == ["ak_1"])
        let listed = harness.server.requests.last { $0.path == "/api/v1/me/api-keys" }
        #expect(listed?.header("authorization") == "Bearer hs_key")
        #expect(model.credentials.first.map(session.isOwnKey) == true)

        // The page goes on with the new key when the password changes while it is open.
        let changed = await session.changePassword(current: "old-one-1", new: "new-one-22")
        #expect(changed == .changed)
        await model.load()
        let reloaded = harness.server.requests.last { $0.path == "/api/v1/me/api-keys" }
        #expect(reloaded?.header("authorization") == "Bearer hs_new_key", "the page kept the old key")

        // Once a key was adopted the page's 401 checks the current key, and Sign In opens when it is refused.
        serverError.set(true)
        plan.update { $0.newKeyDead = true }
        await model.load()
        await poll { session.reauthentication != nil }
        #expect(session.reauthentication != nil, "a 401 of the credentials page did not open Sign In")
    }

}
