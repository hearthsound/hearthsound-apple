// SPDX-License-Identifier: MPL-2.0
// FetchesTests: hsGetAcquisitions and hsCancelAcquisition mapping with answers from the test server.
import Foundation
import HSModel
import HSRestAPI
import HSTestSupport
import HSTransport
import Testing

/// A REST client over a stub server answering one body.
///
/// - Parameters:
///   - body: The JSON answer.
///   - status: The HTTP status code.
/// - Returns: The client, its server and its HTTP client, to stop after the test.
private func fetchClient(_ body: String, status: Int = 200) -> (RestClient, StubServer, HTTPClient) {
    let server = StubServer { _ in
        StubResponse.data(
            Data(body.utf8),
            status: status,
            headers: ["Content-Type": "application/json"]
        )
    }
    let client = HTTPClient(log: HSLog { _, _ in })
    let rest = RestClient(
        connection: ServerConnection(address: server.baseURL, apiKey: "k", clientName: "c"),
        http: client
    )
    return (rest, server, client)
}

/// The mapping of `hsGetAcquisitions` and `hsCancelAcquisition`.
@Suite("Fetches REST")
struct FetchesRestTests {
    /// The real answer for a downloading row maps in full; unknown fields are ignored and the request asks for the
    /// active list.
    @Test func acquisitionsFromTheTestServer() async throws {
        let body = """
        {"subsonic-response":{"status":"ok","version":"1.16.1","type":"hearthsound","serverVersion":"0.7.2","openSubsonic":true,"acquisitions":{"acquisition":[{"id":"ac_01mb3dmygre5r8t3tht03gq5tf","targetId":"tr_01mb3dmarkegfrb1qff70xnq9h","state":"downloading","priority":"play","percent":40,"etaSecs":3,"instance":"fixacq"}]}}}
        """
        let (rest, server, client) = fetchClient(body)
        defer {
            server.stop()
            client.invalidate()
        }
        let rows = try await rest.acquisitions(count: 500, offset: 0)
        #expect(rows == [
            Acquisition(
                id: "ac_01mb3dmygre5r8t3tht03gq5tf",
                targetID: "tr_01mb3dmarkegfrb1qff70xnq9h",
                state: .downloading,
                percent: 40
            ),
        ])
        let request = try #require(server.requests.first)
        #expect(request.path == "/rest/hsGetAcquisitions")
        #expect(request.formValues.first { $0.name == "state" }?.value == "active")
        #expect(request.formValues.first { $0.name == "count" }?.value == "500")
        #expect(request.formValues.first { $0.name == "offset" }?.value == "0")
        #expect(request.formValues.first { $0.name == "hearthsound" }?.value == "1")
    }

    /// The real empty answer is an empty list; a page asks for the rows after the offset.
    @Test func emptyListAndOffset() async throws {
        let body = #"{"subsonic-response":{"status":"ok","version":"1.16.1","type":"hearthsound","serverVersion":"0.7.2","openSubsonic":true,"acquisitions":{"acquisition":[]}}}"#
        let (rest, server, client) = fetchClient(body)
        defer {
            server.stop()
            client.invalidate()
        }
        let rows = try await rest.acquisitions(count: 500, offset: 500)
        #expect(rows.isEmpty)
        #expect(server.requests.first?.path == "/rest/hsGetAcquisitions")
        #expect(server.requests.first?.formValues.first { $0.name == "offset" }?.value == "500")
    }

    /// Cancelling sends the id and accepts the real empty success.
    @Test func cancelSendsTheIdAndAcceptsSuccess() async throws {
        let body = #"{"subsonic-response":{"status":"ok","version":"1.16.1","type":"hearthsound","serverVersion":"0.7.2","openSubsonic":true}}"#
        let (rest, server, client) = fetchClient(body)
        defer {
            server.stop()
            client.invalidate()
        }
        try await rest.cancelAcquisition(id: "ac_1")
        let request = try #require(server.requests.first)
        #expect(request.path == "/rest/hsCancelAcquisition")
        #expect(request.formValues.first { $0.name == "id" }?.value == "ac_1")
    }

    /// A refused cancellation is forbidden, an unknown one is not found, and a refused key is unauthorized.
    @Test func cancelFailures() async throws {
        let forbidden = """
        {"subsonic-response":{"status":"failed","version":"1.16.1","type":"hearthsound","serverVersion":"0.7.2","openSubsonic":true,"error":{"code":50,"message":"The request is not authorized."}}}
        """
        let (first, firstServer, firstClient) = fetchClient(forbidden)
        defer {
            firstServer.stop()
            firstClient.invalidate()
        }
        await #expect(throws: HSError.forbidden(reason: nil)) {
            try await first.cancelAcquisition(id: "ac_1")
        }

        let notFound = #"{"subsonic-response":{"status":"failed","version":"1.16.1","error":{"code":70,"message":"The requested data was not found."}}}"#
        let (second, secondServer, secondClient) = fetchClient(notFound)
        defer {
            secondServer.stop()
            secondClient.invalidate()
        }
        await #expect(throws: HSError.notFound) {
            try await second.cancelAcquisition(id: "ac_1")
        }

        let unauthorized = #"{"subsonic-response":{"status":"failed","version":"1.16.1","error":{"code":40,"message":"Wrong username or password."}}}"#
        let (third, thirdServer, thirdClient) = fetchClient(unauthorized)
        defer {
            thirdServer.stop()
            thirdClient.invalidate()
        }
        await #expect(throws: HSError.unauthorized) {
            try await third.cancelAcquisition(id: "ac_1")
        }
    }
}
