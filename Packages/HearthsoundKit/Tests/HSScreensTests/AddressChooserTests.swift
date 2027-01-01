// SPDX-License-Identifier: MPL-2.0
// AddressChooserTests: which address of a server is chosen, in list order, checking the user id.
import Foundation
import HSModel
import HSRestAPI
import HSScreens
import HSTestSupport
import HSTransport
import Testing

/// A stub answering identification and sessions for a server that is Hearthsound or not.
private func server(
    hearthsound: Bool = true,
    userID: String = "us_1",
    delay: Duration? = nil
) -> (StubServer, @Sendable (StubRequest) -> StubResponse) {
    let handler: @Sendable (StubRequest) -> StubResponse = { request in
        if request.path.hasSuffix("/getOpenSubsonicExtensions") {
            if !hearthsound {
                return restEnvelope(#""type":"other","version":"1.16.1""#)
            }
            return restEnvelope(#""type":"hearthsound","version":"1.16.1","serverVersion":"0.7.2""#)
        }
        if request.path == "/api/v1/auth/session" {
            return json(chooserSessionJSON(userID: userID))
        }
        return restEnvelope("")
    }
    return (StubServer(handler: handler), handler)
}

/// A session answer for one user id.
private func chooserSessionJSON(userID: String) -> String {
    """
    {
      "credential": "apiKey",
      "user": {
        "id": "\(userID)",
        "username": "admin",
        "displayName": "Admin",
        "isAdmin": false,
        "permissions": {"acquire": false, "download": false, "upload": false},
        "createdAt": 1,
        "updatedAt": 2
      }
    }
    """
}

/// The chooser's order, user check and key handling.
@Suite("Address chooser")
struct AddressChooserTests {
    /// The first address in list order that answers for the account wins.
    @Test func listOrderWins() async throws {
        let (firstServer, _) = server()
        let (secondServer, _) = server()
        defer {
            firstServer.stop()
            secondServer.stop()
        }
        let client = HTTPClient(log: HSLog { _, _ in })
        defer { client.invalidate() }
        let endpoints = [
            ServerEndpoint(address: firstServer.baseURL),
            ServerEndpoint(address: secondServer.baseURL),
        ]
        let chosen = await AddressChooser.choose(
            endpoints,
            userID: "us_1",
            key: "k",
            http: client,
            clientName: "c"
        )
        #expect(chosen?.address == firstServer.baseURL)
    }

    /// An address that answers as another user is skipped for the next one.
    @Test func differentUserIsSkipped() async throws {
        let (wrongUser, _) = server(userID: "us_other")
        let (rightUser, _) = server(userID: "us_1")
        defer {
            wrongUser.stop()
            rightUser.stop()
        }
        let client = HTTPClient(log: HSLog { _, _ in })
        defer { client.invalidate() }
        let endpoints = [
            ServerEndpoint(address: wrongUser.baseURL),
            ServerEndpoint(address: rightUser.baseURL),
        ]
        let chosen = await AddressChooser.choose(
            endpoints,
            userID: "us_1",
            key: "k",
            http: client,
            clientName: "c"
        )
        #expect(chosen?.address == rightUser.baseURL)
    }

    /// An address that does not identify as Hearthsound gets no request carrying the key.
    @Test func keyIsNotSentToOtherServers() async throws {
        let (otherServer, _) = server(hearthsound: false)
        let (ourServer, _) = server()
        defer {
            otherServer.stop()
            ourServer.stop()
        }
        let client = HTTPClient(log: HSLog { _, _ in })
        defer { client.invalidate() }
        let endpoints = [
            ServerEndpoint(address: otherServer.baseURL),
            ServerEndpoint(address: ourServer.baseURL),
        ]
        _ = await AddressChooser.choose(
            endpoints,
            userID: "us_1",
            key: "SECRET_KEY",
            http: client,
            clientName: "c"
        )
        let leaked = otherServer.requests.contains { request in
            request.target.contains("SECRET_KEY")
                || request.formValues.contains { $0.value.contains("SECRET_KEY") }
                || request.body.range(of: Data("SECRET_KEY".utf8)) != nil
        }
        #expect(!leaked)
    }
}
