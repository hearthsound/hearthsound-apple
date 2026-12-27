// SPDX-License-Identifier: MPL-2.0
// HSModelTests: address parsing, versions, tolerant enums and model helpers.
import Foundation
import HSModel
import Testing

@Suite("HSModel")
struct HSModelTests {
    /// Checks the candidate URLs for a typed address.
    @Test func addressCandidates() {
        #expect(ServerAddress.candidates(for: "192.168.1.5:4399").map(\.absoluteString) == [
            "https://192.168.1.5:4399",
            "http://192.168.1.5:4399",
        ])
        #expect(ServerAddress.candidates(for: "myserver.local:4399").map(\.absoluteString) == [
            "https://myserver.local:4399",
            "http://myserver.local:4399",
        ])
        #expect(ServerAddress.candidates(for: "music.example.com").map(\.absoluteString) == [
            "https://music.example.com",
        ])
        #expect(ServerAddress.candidates(for: "music.example.com:4399").map(\.absoluteString) == [
            "https://music.example.com:4399",
        ])
        #expect(ServerAddress.candidates(for: "http://192.168.1.5:4399").map(\.absoluteString) == [
            "http://192.168.1.5:4399",
        ])
        #expect(ServerAddress.candidates(for: "https://music.example.com/music/").map(\.absoluteString) == [
            "https://music.example.com/music",
        ])
        #expect(ServerAddress.candidates(for: "  https://music.example.com/music//?x=1#y  ").map(\.absoluteString) == [
            "https://music.example.com/music",
        ])
        #expect(ServerAddress.candidates(for: "https://user:pass@music.example.com:8443/p/").map(\.absoluteString) == [
            "https://music.example.com:8443/p",
        ])
        #expect(ServerAddress.candidates(for: "10.0.0.5/prefix").map(\.absoluteString) == [
            "https://10.0.0.5/prefix",
            "http://10.0.0.5/prefix",
        ])
        #expect(ServerAddress.candidates(for: "[::1]:4399").map(\.absoluteString) == [
            "https://[::1]:4399",
            "http://[::1]:4399",
        ])
        #expect(ServerAddress.candidates(for: "localhost:4399").count == 2)
        #expect(ServerAddress.candidates(for: "music.example.com/").map(\.absoluteString) == [
            "https://music.example.com",
        ])
        #expect(ServerAddress.candidates(for: "ftp://music.example.com").isEmpty)
        #expect(ServerAddress.candidates(for: "").isEmpty)
        #expect(ServerAddress.candidates(for: "   ").isEmpty)
        #expect(ServerAddress.candidates(for: "https://").isEmpty)
    }

    /// Checks local host detection across the documented ranges.
    @Test func localHosts() {
        let local = [
            "localhost", "hearthsound", "studio.local", "10.1.2.3", "172.16.0.1",
            "172.31.255.255", "192.168.0.1", "127.0.0.1", "169.254.1.1",
            "100.64.0.1", "100.127.255.255", "::1", "[::1]", "fc00::1",
            "fd12:3456::1", "fe80::1", "FE80::1%en0",
        ]
        for host in local {
            #expect(ServerAddress.isLocal(host: host), "\(host) should be local")
        }
        let remote = [
            "music.example.com", "172.32.0.1", "100.128.0.1", "8.8.8.8",
            "2001:db8::1", "fec0::1", "",
        ]
        for host in remote {
            #expect(!ServerAddress.isLocal(host: host), "\(host) should be remote")
        }
    }

    /// Checks version parsing and ordering.
    @Test func serverVersions() throws {
        let minimum = try #require(ServerVersion("0.7.2"))
        #expect(minimum == ServerVersion.minimum)
        #expect(minimum.description == "0.7.2")
        #expect(try #require(ServerVersion("0.7.10")) > minimum)
        #expect(try #require(ServerVersion("0.10.0")) > minimum)
        #expect(try #require(ServerVersion("1.0.0-rc.1")) > minimum)
        #expect(try #require(ServerVersion("0.7.1+abc")) < minimum)
        #expect(ServerVersion("0.7") == nil)
        #expect(ServerVersion("garbage") == nil)
        #expect(ServerVersion("") == nil)
    }

    /// Checks that an unknown wire value decodes and round-trips unchanged.
    @Test func unknownEnumValuesSurvive() throws {
        let availability = try JSONDecoder().decode(Availability.self, from: Data("\"future\"".utf8))
        #expect(availability == Availability(rawValue: "future"))
        #expect(availability.isStored == false)
        #expect(Availability.local.isStored)
        #expect(Availability.cached.isStored)
        #expect(!Availability.remote.isStored)
        #expect(!Availability.unavailable.isStored)
        #expect(Availability(rawValue: "local") == .local)

        let state = try JSONDecoder().decode(AcquisitionState.self, from: Data("\"paused\"".utf8))
        #expect(state.rawValue == "paused")
        #expect(!state.isTerminal)
        #expect(AcquisitionState.completed.isTerminal)
        #expect(AcquisitionState.failed.isTerminal)
        #expect(AcquisitionState.cancelled.isTerminal)
        #expect(!AcquisitionState.downloading.isTerminal)

        let reason = try JSONDecoder().decode(FailureReason.self, from: Data("\"new-reason\"".utf8))
        #expect(reason.rawValue == "new-reason")
        #expect(FailureReason(rawValue: "no-candidates") == .noCandidates)

        let song = Song(
            id: "tr_1",
            title: "Song",
            artists: [ArtistCredit(id: "ar_1", name: "One"), ArtistCredit(id: "ar_2", name: "Two")],
            duration: 180,
            availability: availability
        )
        #expect(song.artistLine == "One, Two")
        let encoded = try JSONEncoder().encode(song)
        let decoded = try JSONDecoder().decode(Song.self, from: encoded)
        #expect(decoded.availability == Availability(rawValue: "future"))
        #expect(decoded.duration == 180)
    }

    /// Checks the error descriptions stay safe for logs.
    @Test func errorDescriptions() {
        #expect(HSError.unauthorized.description == "unauthorized")
        #expect(HSError.server(status: 500).description == "server(500)")
        #expect(HSError.forbidden(reason: "quota-exceeded") == .forbidden(reason: "quota-exceeded"))
        #expect(HSError.rateLimited(after: 5) != .rateLimited(after: nil))
    }
}
