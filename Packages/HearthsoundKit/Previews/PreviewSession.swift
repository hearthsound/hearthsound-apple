// SPDX-License-Identifier: MPL-2.0
// PreviewSession: shows a screen with a signed-in session, fake audio and a server that never helps, for previews.
import Foundation
import HSModel
import HSScreens
import HSStore
import HSTestSupport
import HSTransport
import SwiftUI
@testable import HSUI

/// How the server behaves in a preview. Content usually comes from the local store, so most previews need no answers.
enum PreviewServer {
    /// Requests never finish: a screen without stored content stays in its loading state.
    case silent
    /// Requests fail at once: a screen without stored content shows its failure.
    case unreachable
    /// A local stub server answers every request through the given handler, for screens whose content comes only from
    /// the server.
    case answering(@Sendable (StubRequest) -> StubResponse)

    /// A stub server for the answering case, which the preview session holds as long as it lives.
    var stub: StubServer? {
        guard case .answering(let handler) = self else { return nil }
        return StubServer(handler: handler)
    }

    /// The address the session talks to: a reserved documentation address, a closed port on this Mac, or the stub
    /// server's own address.
    ///
    /// - Parameter stub: The stub server of the answering case, when there is one.
    /// - Returns: The server address.
    func address(stub: StubServer?) -> URL {
        switch self {
        case .silent:
            return URL(string: "http://192.0.2.1")!
        case .unreachable:
            return URL(string: "http://127.0.0.1:9")!
        case .answering:
            return stub?.baseURL ?? URL(string: "http://127.0.0.1:9")!
        }
    }
}

/// Shows a screen inside a navigation stack with a fresh signed-in session and the router that screens navigate with.
///
/// ```swift
/// #Preview("Loading") {
///     PreviewSession(server: .silent) { HomeScreen(session: $0) }
/// }
/// ```
struct PreviewSession<Content: View>: View {
    private let server: PreviewServer
    private let starts: Bool
    private let fill: @MainActor (LibraryStore) async -> Void
    private let prepare: @MainActor (SessionModel, FakeEngine) async -> Void
    private let content: (SessionModel) -> Content

    @State private var session: SessionModel?
    @State private var stub: StubServer?
    @State private var router = Router()

    /// Creates the preview.
    ///
    /// - Parameters:
    ///   - server: How requests end.
    ///   - starts: Whether the session refreshes itself as after a real sign-in.
    ///   - fill: Stores the content the screen shows.
    ///   - prepare: Starts a queue or reports engine events once the content is stored.
    ///   - content: The screen.
    init(
        server: PreviewServer,
        starts: Bool = false,
        fill: @escaping @MainActor (LibraryStore) async -> Void = { _ in },
        prepare: @escaping @MainActor (SessionModel, FakeEngine) async -> Void = { _, _ in },
        @ViewBuilder content: @escaping (SessionModel) -> Content
    ) {
        self.server = server
        self.starts = starts
        self.fill = fill
        self.prepare = prepare
        self.content = content
    }

    /// The screen, once its content is stored.
    var body: some View {
        Group {
            if let session {
                NavigationStack { content(session) }
            } else {
                Color.clear
            }
        }
        .task {
            guard session == nil else { return }
            let createdStub = server.stub
            stub = createdStub
            let (created, engine) = makeSession(address: server.address(stub: createdStub))
            await fill(created.library)
            await prepare(created, engine)
            if starts { created.start() }
            session = created
        }
        .environment(router)
    }

    /// Builds a session with fakes and its own temporary folder, and returns the fake engine it was given.
    ///
    /// - Parameter address: The server the account is signed in to.
    /// - Returns: The session and its fake audio engine.
    private func makeSession(address: URL) -> (SessionModel, FakeEngine) {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("hs-preview-\(UUID().uuidString)", isDirectory: true)
        let log = HSLog { _, _ in }
        let trustPolicy = TrustPolicy()
        let support = folder.appendingPathComponent("support", isDirectory: true)
        let caches = folder.appendingPathComponent("caches", isDirectory: true)
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: caches, withIntermediateDirectories: true)
        let engine = FakeEngine()
        let session = SessionModel(
            account: Account(
                id: "preview",
                address: address,
                userID: "us_1",
                username: "sam",
                displayName: "Sam",
                keyID: nil,
                isAdmin: true,
                canAcquire: true,
                canDownload: true,
                canUpload: true,
                pinnedKeySHA256: nil,
                serverVersion: .minimum
            ),
            key: "preview",
            clientName: "hearthsound-preview",
            dependencies: AppDependencies(
                engine: engine,
                session: FakeSession(),
                media: FakeMediaPublisher(),
                secrets: MemorySecretStore(),
                supportDirectory: support,
                cachesDirectory: caches,
                keyName: "Preview",
                isLocalNetworkDenied: { _, _ in false },
                networkChanges: AsyncStream { _ in }
            ),
            http: HTTPClient(trustPolicy: trustPolicy, log: log),
            trustPolicy: trustPolicy,
            accountStore: AccountStore(directory: support, log: log),
            log: log
        )
        return (session, engine)
    }
}
