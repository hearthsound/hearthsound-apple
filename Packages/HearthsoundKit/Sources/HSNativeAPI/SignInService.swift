// SPDX-License-Identifier: MPL-2.0
// SignInService: signs in with a password, creates a device API key, changes the password and ends the web session.
package import Foundation
import HSModel
import HSTransport

/// What went wrong when changing the account's password.
package enum PasswordChangeError: Error, Equatable {
    /// The current password is wrong.
    case wrongPassword
    /// The password did not change; the error says why.
    case notChanged(HSError)
    /// The password changed, but no device key could be created for this phone.
    case changedWithoutKey
}

/// Signs in with a password, creates a device API key and changes the account's password.
///
/// The password is sent once to `/auth/login` and never stored or logged. The
/// temporary web session is logged out after the key is created or the password
/// is changed, and also when either fails.
package struct SignInService: Sendable {
    private let http: HTTPClient

    /// One open temporary web session on the server.
    private struct WebSession {
        /// The signed-in user.
        let user: SignedInUser
        /// The cookie and CSRF headers every request in this session carries.
        let headers: [String: String]
        /// The logout request ending the session.
        let logout: URLRequest
        /// The connection the session's requests go through.
        let connection: ServerConnection
    }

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
        let session = try await openSession(address: address, username: username, password: password)
        do {
            let created = try await createKey(session: session, keyName: keyName)
            await logout(session.logout)
            return (session.user, key: created.secret, keyID: created.id)
        } catch let error as HSError {
            await logout(session.logout)
            throw error
        } catch {
            await logout(session.logout)
            throw HSError.decoding
        }
    }

    /// Changes the account's password in a temporary web session and creates a device key there.
    ///
    /// The session that changes the password survives it, so the key is created in the same session,
    /// after `willChange` ran and before the session is logged out. The logout is attempted on every path,
    /// and is sent without waiting once the new key exists.
    ///
    /// - Parameters:
    ///   - address: The server base address, which may include a path prefix.
    ///   - username: The account's sign-in name.
    ///   - current: The account's current password.
    ///   - new: The password to store.
    ///   - keyName: The name shown for the created key.
    ///   - willChange: Called after the current password was accepted and before the password is changed.
    /// - Returns: The signed-in user, the new key secret and the key id.
    /// - Throws: A `PasswordChangeError` when the password did not change or no key could be created.
    package func changePassword(
        address: URL,
        username: String,
        current: String,
        new: String,
        keyName: String,
        willChange: @Sendable () async -> Void
    ) async throws -> (SignedInUser, key: String, keyID: String) {
        let session: WebSession
        do {
            session = try await openSession(address: address, username: username, password: current)
        } catch let error as HSError {
            if error == .unauthorized {
                throw PasswordChangeError.wrongPassword
            }
            throw PasswordChangeError.notChanged(error)
        } catch {
            throw PasswordChangeError.notChanged(.unreachable)
        }
        let payload: Data
        do {
            payload = try JSONEncoder().encode(
                Components.Schemas.PasswordChange(currentPassword: current, newPassword: new)
            )
        } catch {
            await logout(session.logout)
            throw PasswordChangeError.notChanged(.decoding)
        }
        let request = session.connection.native(
            "/me/password",
            method: "POST",
            headers: session.headers,
            body: payload
        )
        do {
            await willChange()
            let (data, response) = try await http.data(for: request)
            guard response.statusCode == 204 else {
                let mapped = NativeProblemMapping.error(
                    status: response.statusCode,
                    body: data,
                    retryAfter: HTTPHeaderLookup.retryAfter(in: response)
                )
                await logout(session.logout)
                if mapped == .forbidden(reason: "wrong-password") {
                    throw PasswordChangeError.wrongPassword
                }
                throw PasswordChangeError.notChanged(mapped)
            }
        } catch let error as PasswordChangeError {
            throw error
        } catch let error as HSError {
            await logout(session.logout)
            throw PasswordChangeError.notChanged(error)
        } catch {
            await logout(session.logout)
            throw PasswordChangeError.notChanged(.decoding)
        }
        var created: (secret: String, id: String)?
        for _ in 0..<2 {
            if let key = try? await createKey(session: session, keyName: keyName) {
                created = key
                break
            }
        }
        guard let created else {
            await logout(session.logout)
            throw PasswordChangeError.changedWithoutKey
        }
        // The new key works now: signing the temporary web session out must not hold the change up,
        // since a dropped connection would otherwise keep the phone without a usable key.
        logoutInBackground(session.logout)
        return (session.user, key: created.secret, keyID: created.id)
    }

    /// Signs in with a password and keeps the temporary web session open.
    ///
    /// - Parameters:
    ///   - address: The server base address, which may include a path prefix.
    ///   - username: The account's sign-in name.
    ///   - password: The account's password; only sent in the login body.
    /// - Returns: The open session.
    /// - Throws: An `HSError` when login fails.
    private func openSession(address: URL, username: String, password: String) async throws -> WebSession {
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
        let headers = [
            "Cookie": "hs_session=\(sessionValue)",
            "X-Hearthsound-CSRF": login.csrfToken,
        ]
        let logoutRequest = connection.native(
            "/auth/logout",
            method: "POST",
            headers: headers
        )
        return WebSession(
            user: NativeAPI.user(from: login.user),
            headers: headers,
            logout: logoutRequest,
            connection: connection
        )
    }

    /// Creates a device key in an open web session.
    ///
    /// - Parameters:
    ///   - session: The open session.
    ///   - keyName: The name shown for the created key.
    /// - Returns: The key secret and the key id.
    /// - Throws: An `HSError` when creating the key fails.
    private func createKey(session: WebSession, keyName: String) async throws -> (secret: String, id: String) {
        let createPayload: Data
        do {
            createPayload = try JSONEncoder().encode(
                Components.Schemas.NewCredential(name: keyName)
            )
        } catch {
            throw HSError.decoding
        }
        let createRequest = session.connection.native(
            "/me/api-keys",
            method: "POST",
            headers: session.headers,
            body: createPayload
        )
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
        return (created.value2.secret, created.value1.id)
    }

    /// Sends a logout in its own task so caller cancellation cannot drop it.
    private func logout(_ request: URLRequest) async {
        let http = self.http
        await Task {
            _ = try? await http.data(for: request)
        }.value
    }

    /// Sends a logout without waiting for its answer, for when the caller already has a working key.
    ///
    /// - Parameter request: The logout request of the temporary web session.
    private func logoutInBackground(_ request: URLRequest) {
        let http = self.http
        Task.detached {
            _ = try? await http.data(for: request)
        }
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
