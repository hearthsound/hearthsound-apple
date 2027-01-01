// SPDX-License-Identifier: MPL-2.0
// CredentialsModelTests: the credential list's phases, revoke and create, and the create form's name rules.
import Foundation
import HSModel
import HSScreens
import HSTestSupport
import Testing

@Suite("Credentials Model")
struct CredentialsModelTests {
    /// A credential for the tests.
    ///
    /// - Parameters:
    ///   - id: The credential's client id.
    ///   - name: What the credential is for.
    ///   - prefix: The API key's prefix, or nil for an app password.
    /// - Returns: The credential.
    private func credential(_ id: String, name: String? = nil, prefix: String? = "hs_abcdefgh") -> Credential {
        Credential(
            id: id,
            name: name ?? id,
            prefix: prefix,
            createdAt: Date(timeIntervalSince1970: 1_800_000_000)
        )
    }

    /// Checks loading fills the list, and a failed reload keeps it with the error below.
    @MainActor
    @Test func loadKeepsTheListOnAFailedReload() async {
        let answer = Locked<Result<[Credential], HSError>>(.success([credential("ak_1")]))
        let model = CredentialsModel(
            kind: .apiKey,
            list: { try answer.get().get() },
            create: { _ in throw HSError.cancelled },
            revoke: { _ in }
        )
        await model.load()
        #expect(model.phase == .loaded)
        #expect(model.credentials.map(\.id) == ["ak_1"])
        #expect(model.failure == nil)

        answer.set(.failure(.server(status: 500)))
        await model.load()
        #expect(model.phase == .loaded, "a failed reload dropped the list")
        #expect(model.credentials.map(\.id) == ["ak_1"])
        #expect(model.failure == .server(status: 500))

        answer.set(.success([credential("ak_1"), credential("ak_2")]))
        await model.load()
        #expect(model.credentials.map(\.id) == ["ak_1", "ak_2"])
        #expect(model.failure == nil)
    }

    /// A failure with nothing loaded is the failure phase, and a refused key opens Sign In.
    @MainActor
    @Test func firstFailureShowsTheFailurePhase() async {
        let answer = Locked<HSError>(.server(status: 500))
        let unauthorized = Locked(false)
        let model = CredentialsModel(
            kind: .appPassword,
            list: { throw answer.get() },
            create: { _ in throw HSError.cancelled },
            revoke: { _ in },
            onUnauthorized: { unauthorized.set(true) }
        )
        await model.load()
        #expect(model.phase == .failed(.server(status: 500)))
        #expect(model.failure == .server(status: 500))
        #expect(!unauthorized.get())

        answer.set(.unauthorized)
        await model.load()
        #expect(model.phase == .failed(.unauthorized))
        #expect(unauthorized.get(), "a refused key did not ask for sign in")
    }

    /// Revoking removes the row, and a credential the server no longer has counts as revoked.
    @MainActor
    @Test func revokeRemovesTheRowAndNotFoundCountsAsDone() async {
        let model = CredentialsModel(
            kind: .apiKey,
            list: { [credential("ak_1"), credential("ak_gone"), credential("ak_fail")] },
            create: { _ in throw HSError.cancelled },
            revoke: { id in
                if id == "ak_gone" {
                    throw HSError.notFound
                }
                if id == "ak_fail" {
                    throw HSError.server(status: 500)
                }
            }
        )
        await model.load()

        let failed = await model.revoke(credential("ak_fail"))
        #expect(failed == .server(status: 500))
        #expect(model.credentials.map(\.id) == ["ak_1", "ak_gone", "ak_fail"], "a failed revoke dropped the row")
        #expect(model.failure == .server(status: 500))

        let first = await model.revoke(credential("ak_1"))
        #expect(first == nil)
        #expect(model.credentials.map(\.id) == ["ak_gone", "ak_fail"])
        #expect(model.failure == nil)

        let gone = await model.revoke(credential("ak_gone"))
        #expect(gone == nil)
        #expect(model.credentials.map(\.id) == ["ak_fail"])
        #expect(model.phase == .loaded)
    }

    /// A list answer that arrives after a revoke does not bring the row back.
    @MainActor
    @Test func lateLoadAfterRevokeDoesNotBringTheRowBack() async {
        let listed = Locked(false)
        let release = Locked(false)
        let model = CredentialsModel(
            kind: .apiKey,
            list: {
                listed.set(true)
                while !release.get() {
                    try? await Task.sleep(for: .milliseconds(5))
                }
                return [credential("ak_1"), credential("ak_2")]
            },
            create: { _ in throw HSError.cancelled },
            revoke: { _ in }
        )
        let load = Task { await model.load() }
        await poll { listed.get() }
        _ = await model.revoke(credential("ak_1"))
        release.set(true)
        await load.value
        #expect(model.credentials.map(\.id) == ["ak_2"], "the late list answer brought the revoked row back")
    }

    /// The newest load wins: an older list answer or an older failure changes nothing.
    @MainActor
    @Test func newestLoadWins() async {
        let calls = Locked(0)
        let releaseFirst = Locked(false)
        let releaseThird = Locked(false)
        let newest = Locked([credential("ak_new")])
        let model = CredentialsModel(
            kind: .apiKey,
            list: {
                let call = calls.update { value -> Int in
                    value += 1
                    return value
                }
                switch call {
                case 1:
                    while !releaseFirst.get() {
                        try? await Task.sleep(for: .milliseconds(5))
                    }
                    return [credential("ak_old")]
                case 3:
                    while !releaseThird.get() {
                        try? await Task.sleep(for: .milliseconds(5))
                    }
                    throw HSError.server(status: 500)
                default:
                    return newest.get()
                }
            },
            create: { _ in throw HSError.cancelled },
            revoke: { _ in }
        )
        let first = Task { await model.load() }
        await poll { calls.get() == 1 }
        await model.load()
        #expect(model.credentials.map(\.id) == ["ak_new"])
        releaseFirst.set(true)
        await first.value
        #expect(model.credentials.map(\.id) == ["ak_new"], "an older list replaced a newer one")

        newest.set([credential("ak_newer")])
        let third = Task { await model.load() }
        await poll { calls.get() == 3 }
        await model.load()
        await poll { model.credentials.map(\.id) == ["ak_newer"] }
        releaseThird.set(true)
        await third.value
        #expect(model.phase == .loaded)
        #expect(model.failure == nil, "an older load's failure showed under a newer list")
        #expect(model.credentials.map(\.id) == ["ak_newer"])
    }

    /// A successful reload does not hide a failed revoke, which stays until that credential is gone.
    @MainActor
    @Test func failedRevokeSurvivesASuccessfulReload() async {
        let refuse = Locked(true)
        let model = CredentialsModel(
            kind: .apiKey,
            list: { [credential("ak_1"), credential("ak_2")] },
            create: { _ in throw HSError.cancelled },
            revoke: { _ in
                if refuse.get() {
                    throw HSError.server(status: 500)
                }
            }
        )
        await model.load()
        let failed = await model.revoke(credential("ak_2"))
        #expect(failed == .server(status: 500))
        await model.load()
        #expect(model.failure == .server(status: 500), "a successful reload hid the failed revoke")
        #expect(model.credentials.map(\.id) == ["ak_1", "ak_2"])

        refuse.set(false)
        let revoked = await model.revoke(credential("ak_2"))
        #expect(revoked == nil)
        #expect(model.failure == nil)
        #expect(model.credentials.map(\.id) == ["ak_1"])
    }

    /// A refused key on revoke asks for sign in and keeps the row.
    @MainActor
    @Test func revokeUnauthorizedAsksForSignIn() async {
        let unauthorized = Locked(false)
        let model = CredentialsModel(
            kind: .appPassword,
            list: { [] },
            create: { _ in throw HSError.cancelled },
            revoke: { _ in throw HSError.unauthorized },
            onUnauthorized: { unauthorized.set(true) }
        )
        await model.load()
        let error = await model.revoke(credential("ap_1", prefix: nil))
        #expect(error == .unauthorized)
        #expect(unauthorized.get(), "a refused key did not ask for sign in")
        #expect(model.revokeFailure == CredentialsModel.RevokeFailure(id: "ap_1", error: .unauthorized))
    }

    /// Creating answers the secret, and its failure, without touching the list.
    @MainActor
    @Test func createReturnsTheSecretOrTheFailure() async {
        let unauthorized = Locked(false)
        let model = CredentialsModel(
            kind: .apiKey,
            list: { [] },
            create: { name in
                if name == "Refused" {
                    throw HSError.unauthorized
                }
                return CreatedCredential(
                    credential: Credential(
                        id: "ak_new",
                        name: name,
                        prefix: "hs_new",
                        createdAt: Date(timeIntervalSince1970: 1_800_000_100)
                    ),
                    secret: "hs_new_secret"
                )
            },
            revoke: { _ in },
            onUnauthorized: { unauthorized.set(true) }
        )
        let created = await model.create(name: "Studio laptop")
        #expect(created == .success(CreatedCredential(
            credential: Credential(
                id: "ak_new",
                name: "Studio laptop",
                prefix: "hs_new",
                createdAt: Date(timeIntervalSince1970: 1_800_000_100)
            ),
            secret: "hs_new_secret"
        )))
        #expect(model.credentials.isEmpty, "creating added the row without reading the list")

        let refused = await model.create(name: "Refused")
        #expect(refused == .failure(.unauthorized))
        #expect(unauthorized.get(), "a refused key did not ask for sign in")
    }

    /// The form refuses an empty name and one over 64 characters, and trims the name the server checks.
    @MainActor
    @Test func formTrimsTheNameAndRefusesEmptyAndLongOnes() async {
        let asked = Locked<[String]>([])
        let model = CredentialFormModel { name in
            asked.update { $0.append(name) }
            return .success(CreatedCredential(
                credential: Credential(id: "ak_new", name: name, createdAt: Date()),
                secret: "secret"
            ))
        }
        model.name = "   "
        model.submit()
        #expect(model.nameProblem == .empty)
        #expect(model.phase == .naming)
        #expect(asked.get().isEmpty)

        model.name = String(repeating: "x", count: 65)
        model.submit()
        #expect(model.nameProblem == .tooLong)
        #expect(model.phase == .naming)
        #expect(asked.get().isEmpty)

        model.name = "  " + String(repeating: "x", count: 64) + "  "
        model.submit()
        await poll { model.isCreated }
        #expect(asked.get() == [String(repeating: "x", count: 64)])
        #expect(model.canCreate == false)
    }

    /// The name is counted in Unicode scalars, as the server counts it.
    @MainActor
    @Test func formCountsNameInUnicodeScalars() async {
        let asked = Locked<[String]>([])
        let model = CredentialFormModel { name in
            asked.update { $0.append(name) }
            return .failure(.cancelled)
        }
        // One grapheme of seven scalars: ten of them are ten characters and seventy scalars.
        let family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}\u{200D}\u{1F466}"
        let name = String(repeating: family, count: 10)
        #expect(name.count == 10)
        #expect(name.unicodeScalars.count == 70)
        model.name = name
        model.submit()
        #expect(model.nameProblem == .tooLong)
        #expect(asked.get().isEmpty)
    }

    /// A failed create keeps the name and the button, and the second attempt can succeed.
    @MainActor
    @Test func formKeepsTheNameOnFailureAndCanTryAgain() async {
        let attempts = Locked(0)
        let model = CredentialFormModel { name in
            let attempt = attempts.update { value -> Int in
                value += 1
                return value
            }
            guard attempt > 1 else {
                return .failure(.server(status: 500))
            }
            return .success(CreatedCredential(
                credential: Credential(id: "ap_1", name: name, createdAt: Date()),
                secret: "secret"
            ))
        }
        model.name = "Phone player"
        model.submit()
        await poll { model.phase == .failed(.server(status: 500)) }
        #expect(model.name == "Phone player")
        #expect(model.canCreate)
        #expect(!model.isCreated)

        model.submit()
        await poll { model.isCreated }
        #expect(attempts.get() == 2)
    }
}
