// SPDX-License-Identifier: MPL-2.0
// SignInService: signs in with a password, creates a device API key and ends the web session.
package import Foundation
import HSModel
import HSTransport

/// Signs in with a password and creates a device API key.
///
/// The password is sent once to `/auth/login` and never stored or logged. The
/// temporary web session is logged out after the key is created, and also when
/// creating the key fails.
package struct SignInService: Sendable {
    private let http: HTTPClient

    /// Creates a sign-in service over an HTTP client.
    ///
    /// - Parameter http: The client that sends every request.
    package init(http: HTTPClient) {
        self.http = http
    }

    /// Signs in, creates a device key and logs the temporary session out.
    ///
    /// The flow is: `POST /auth/login` (taking the `hs_session` cookie and
    /// `csrfToken`), then `POST /me/api-keys` with the session cookie and CSRF
    /// header, then `POST /auth/logout` with the same two headers. The logout
    /// is always attempted and its failure is ignored.
    ///
    /// - Parameters:
    ///   - address: The server base address, which may include a path prefix.
    ///   - username: The account's sign-in name.
    ///   - password: The account's password; only sent in the login body.
    ///   - keyName: The name shown for the created key, such as "Hearthsound on iPhone".
    /// - Returns: The signed-in user, the key secret and the key id.
    /// - Throws: An `HSError` when login or key creation fails.
    package func signIn(
        address: URL,
        username: String,
        password: String,
        keyName: String
    ) async throws -> (SignedInUser, key: String, keyID: String) {
        let connection = ServerConnection(
            address: address,
            apiKey: nil,
            clientName: "hearthsound-ios"
        )

        let loginPayload: Data
        do {
            loginPayload = try JSONEncoder().encode(
                Components.Schemas.LoginRequest(password: password, username: username)
            )
        } catch {
            throw HSError.decoding
        }
        let loginRequest = connection.native("/auth/login", method: "POST", body: loginPayload)
        let (loginData, loginResponse) = try await http.data(for: loginRequest)
        guard loginResponse.statusCode == 200 else {
            throw NativeProblemMapping.error(
                status: loginResponse.statusCode,
                body: loginData,
                retryAfter: HTTPHeaderLookup.retryAfter(in: loginResponse)
            )
        }
        let login: Components.Schemas.LoginResponse
        do {
            login = try JSONDecoder().decode(Components.Schemas.LoginResponse.self, from: loginData)
        } catch {
            throw HSError.decoding
        }
        guard let setCookie = HTTPHeaderLookup.value("Set-Cookie", in: loginResponse),
              let sessionValue = Self.cookieValue(named: "hs_session", in: setCookie)
        else {
            throw HSError.decoding
        }

        let sessionHeaders = [
            "Cookie": "hs_session=\(sessionValue)",
            "X-Hearthsound-CSRF": login.csrfToken,
        ]

        let createPayload: Data
        do {
            createPayload = try JSONEncoder().encode(
                Components.Schemas.NewCredential(name: keyName)
            )
        } catch {
            throw HSError.decoding
        }
        let createRequest = connection.native(
            "/me/api-keys",
            method: "POST",
            headers: sessionHeaders,
            body: createPayload
        )
        let logoutRequest = connection.native(
            "/auth/logout",
            method: "POST",
            headers: sessionHeaders
        )

        let createdKey: (secret: String, id: String)
        do {
            let (createData, createResponse) = try await http.data(for: createRequest)
            guard createResponse.statusCode == 201 else {
                throw NativeProblemMapping.error(
                    status: createResponse.statusCode,
                    body: createData,
                    retryAfter: HTTPHeaderLookup.retryAfter(in: createResponse)
                )
            }
            let created: Components.Schemas.CreatedApiKey
            do {
                created = try JSONDecoder().decode(Components.Schemas.CreatedApiKey.self, from: createData)
            } catch {
                throw HSError.decoding
            }
            createdKey = (created.value2.secret, created.value1.id)
        } catch let error as HSError {
            await logout(logoutRequest)
            throw error
        } catch {
            await logout(logoutRequest)
            throw HSError.decoding
        }

        await logout(logoutRequest)
        return (NativeAPI.user(from: login.user), key: createdKey.secret, keyID: createdKey.id)
    }

    /// Sends a logout in its own task so caller cancellation cannot drop it.
    private func logout(_ request: URLRequest) async {
        let http = self.http
        await Task {
            _ = try? await http.data(for: request)
        }.value
    }

    /// Extracts a named cookie value from a `Set-Cookie` header value.
    ///
    /// - Parameters:
    ///   - name: The cookie name, such as `hs_session`.
    ///   - header: The joined `Set-Cookie` header text.
    /// - Returns: The cookie value, or nil when the cookie is absent or empty.
    static func cookieValue(named name: String, in header: String) -> String? {
        let marker = "\(name)="
        var searchStart = header.startIndex
        while searchStart < header.endIndex,
              let range = header.range(of: marker, range: searchStart..<header.endIndex) {
            let boundary = range.lowerBound == header.startIndex
                || {
                    let previous = header[header.index(before: range.lowerBound)]
                    return previous == " " || previous == ";" || previous == ","
                }()
            if boundary {
                let rest = header[range.upperBound...]
                let end = rest.firstIndex { character in
                    character == ";" || character == "," || character == " "
                        || character == "\r" || character == "\n"
                } ?? rest.endIndex
                let value = String(rest[..<end])
                if !value.isEmpty { return value }
            }
            searchStart = range.upperBound
        }
        return nil
    }
}
