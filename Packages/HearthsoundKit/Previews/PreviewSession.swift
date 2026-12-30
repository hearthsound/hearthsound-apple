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

/// How the server behaves in a preview. Content comes from the local store, so no preview needs answers.
enum PreviewServer {
    /// Requests never finish: a screen without stored content stays in its loading state.
    case silent
    /// Requests fail at once: a screen without stored content shows its failure.
    case unreachable

    /// An address with that behavior: a reserved documentation address, or a closed port on this Mac.
    var address: URL {
        switch self {
        case .silent: URL(string: "http://192.0.2.1")!
        case .unreachable: URL(string: "http://127.0.0.1:9")!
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
    private let content: (SessionModel) -> Content

    @State private var session: SessionModel?
    @State private var router = Router()

    /// Creates the preview.
    ///
    /// - Parameters:
    ///   - server: How requests end.
    ///   - starts: Whether the session refreshes itself as after a real sign-in.
    ///   - fill: Stores the content the screen shows.
    ///   - content: The screen.
    init(
        server: PreviewServer,
        starts: Bool = false,
        fill: @escaping @MainActor (LibraryStore) async -> Void = { _ in },
        @ViewBuilder content: @escaping (SessionModel) -> Content
    ) {
        self.server = server
        self.starts = starts
        self.fill = fill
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
            let created = makeSession()
            await fill(created.library)
            if starts { created.start() }
            session = created
        }
        .environment(router)
    }

    /// Builds a session with fakes and its own temporary folder.
    private func makeSession() -> SessionModel {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("hs-preview-\(UUID().uuidString)", isDirectory: true)
        let log = HSLog { _, _ in }
        let trustPolicy = TrustPolicy()
        let support = folder.appendingPathComponent("support", isDirectory: true)
        let caches = folder.appendingPathComponent("caches", isDirectory: true)
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: caches, withIntermediateDirectories: true)
        return SessionModel(
            account: Account(
                id: "preview",
                address: server.address,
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
                engine: FakeEngine(),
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
    }
}
