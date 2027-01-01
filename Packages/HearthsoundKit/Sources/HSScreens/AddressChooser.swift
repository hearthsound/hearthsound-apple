// SPDX-License-Identifier: MPL-2.0
// AddressChooser: picks the first address of a server that answers as Hearthsound for the account.
import Foundation
import HSModel
import HSNativeAPI
import HSRestAPI
import HSTransport

/// Chooses which of a server's addresses the app uses now.
package enum AddressChooser {
    /// Asks every address at once which answers as Hearthsound without the key.
    ///
    /// The first address in list order that identifies as Hearthsound and whose session endpoint
    /// answers with the account's own user id wins.
    ///
    /// - Parameters:
    ///   - endpoints: The server's addresses in the order to try.
    ///   - userID: The account's server user id.
    ///   - key: The account's API key, used only against an address that identified as Hearthsound.
    ///   - http: The HTTP client.
    ///   - clientName: The Subsonic client name for this install.
    /// - Returns: The chosen endpoint, or nil when none answered.
    package static func choose(
        _ endpoints: [ServerEndpoint],
        userID: String,
        key: String,
        http: HTTPClient,
        clientName: String
    ) async -> ServerEndpoint? {
        guard !endpoints.isEmpty else { return nil }
        var identified = [Bool](repeating: false, count: endpoints.count)
        await withTaskGroup(of: (Int, Bool).self) { group in
            for (index, endpoint) in endpoints.enumerated() {
                group.addTask {
                    do {
                        let outcome = try await RestClient.identifyDetailed(
                            address: endpoint.address,
                            http: http,
                            timeout: 2
                        )
                        return (index, outcome.type == "hearthsound")
                    } catch {
                        return (index, false)
                    }
                }
            }
            for await (index, ok) in group {
                identified[index] = ok
            }
        }
        for (index, endpoint) in endpoints.enumerated() where identified[index] {
            let connection = ServerConnection(address: endpoint.address, apiKey: key, clientName: clientName)
            let native = NativeAPI(connection: connection, http: http)
            if let user = try? await native.session(), user.id == userID {
                return endpoint
            }
        }
        return nil
    }
}

/// Why an address could not be added to the account.
package enum AddressAddError: Error, Equatable, Sendable {
    /// The address is already in the list.
    case duplicate
    /// Another server, or another user, answers at the address.
    case differentServer
}
