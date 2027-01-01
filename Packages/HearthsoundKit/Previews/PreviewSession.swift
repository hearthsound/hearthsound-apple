// SPDX-License-Identifier: MPL-2.0
// PreviewSession: shows a screen with the app's look, a signed-in session, fake audio and a chosen server, for previews.
import Foundation
import HSDesign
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
    /// The phone has no network connection.
    case offline
    /// A local stub server answers with the shared sample answers of `SampleServer`.
    case sample
    /// A local stub server answers every request through the given handler, for screens whose content comes only from
    /// the server.
    case answering(@Sendable (StubRequest) -> StubResponse)

    /// The handler of the stub server, when the server is a stub.
    var handler: (@Sendable (StubRequest) -> StubResponse)? {
        switch self {
        case .silent:
            // A request that never finishes: the local stub server accepts it and never answers.
            return { _ in
                DispatchSemaphore(value: 0).wait()
                return StubResponse.data(Data(), status: 500)
            }
        case .unreachable, .offline:
            return nil
        case .sample:
            return SampleServer.answer
        case .answering(let handler):
            return handler
        }
    }

    /// A stub server for the answering and sample cases, which the preview world holds as long as it lives.
    var stub: StubServer? {
        guard let handler else { return nil }
        return StubServer(handler: handler)
    }

    /// The address the session or connect screen talks to: the stub server's own address, or a closed port on this
    /// Mac for the unreachable case.
    ///
    /// - Parameter stub: The stub server of the silent, sample or answering case, when there is one.
    /// - Returns: The server address.
    func address(stub: StubServer?) -> URL {
        switch self {
        case .unreachable, .offline:
            return URL(string: "http://127.0.0.1:9")!
        case .silent, .sample, .answering:
            return stub?.baseURL ?? URL(string: "http://127.0.0.1:9")!
        }
    }
}

/// The navigation chrome around a previewed screen.
enum PreviewChrome: Equatable {
    /// The screen is wrapped in a navigation stack, as most screens are inside a tab.
    case stack
    /// The screen brings its own navigation stack or covers the whole screen.
    case none
}

/// A state a screen can be shown in. The raw value is the state's title in the preview canvas.
protocol PreviewScene: RawRepresentable, CaseIterable, CustomStringConvertible where RawValue == String {}

extension PreviewScene {
    /// The item's title in the preview canvas.
    var description: String {
        rawValue
    }
}

/// What a preview needs: its own temporary folders, fakes and a server.
///
/// One world lives as long as the preview it was made for. Its caches folder holds generated sample covers, so
/// every cover appears without asking a server.
@MainActor
final class PreviewWorld {
    /// How the server behaves.
    let server: PreviewServer
    /// The temporary root of this preview.
    let folder: URL
    /// The support folder holding the stored library and account.
    let support: URL
    /// The caches folder holding images and files.
    let caches: URL
    /// The silent log of the preview.
    let log: HSLog
    /// The certificate trust policy shared by the HTTP client and the session.
    let trustPolicy: TrustPolicy
    /// The HTTP client the preview talks to its server with.
    let http: HTTPClient
    /// The stored accounts.
    let accountStore: AccountStore
    /// Whether the local network permission is reported as denied.
    let isLocalNetworkDenied: Bool
    /// The stub server, when the server is a stub.
    let stub: StubServer?

    /// Creates a world with its own folders, HTTP client and server.
    ///
    /// - Parameters:
    ///   - server: How requests end.
    ///   - isLocalNetworkDenied: Whether the local network permission is reported as denied.
    init(server: PreviewServer = .silent, isLocalNetworkDenied: Bool = false) {
        self.server = server
        self.isLocalNetworkDenied = isLocalNetworkDenied
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("hs-preview-\(UUID().uuidString)", isDirectory: true)
        let support = folder.appendingPathComponent("support", isDirectory: true)
        let caches = folder.appendingPathComponent("caches", isDirectory: true)
        let log = HSLog { _, _ in }
        let trustPolicy = TrustPolicy()
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: caches, withIntermediateDirectories: true)
        self.folder = folder
        self.support = support
        self.caches = caches
        self.log = log
        self.trustPolicy = trustPolicy
        self.http = HTTPClient(trustPolicy: trustPolicy, log: log)
        self.accountStore = AccountStore(directory: support, log: log)
        self.stub = server.stub
        SampleCovers.store(in: imagesDirectory)
    }

    /// The image cache directory of the signed-in preview account.
    var imagesDirectory: URL {
        caches
            .appendingPathComponent("accounts", isDirectory: true)
            .appendingPathComponent("preview", isDirectory: true)
            .appendingPathComponent("images", isDirectory: true)
    }

    /// The address the server answers at.
    var address: URL {
        server.address(stub: stub)
    }

    /// The runtime services the app injects, with fakes for audio and the system.
    ///
    /// - Parameters:
    ///   - engine: The fake audio engine.
    ///   - secrets: The key store.
    /// - Returns: The dependencies.
    func dependencies(engine: FakeEngine = FakeEngine(), secrets: any SecretStore = MemorySecretStore()) -> AppDependencies {
        let denied = isLocalNetworkDenied
        var dependencies = AppDependencies(
            engine: engine,
            session: FakeSession(),
            media: FakeMediaPublisher(),
            secrets: secrets,
            supportDirectory: support,
            cachesDirectory: caches,
            keyName: "Preview",
            localNetworkAccess: { _, _ in denied ? .denied : .notBlocked },
            networkChanges: AsyncStream<NetworkPath> { _ in }
        )
        dependencies.makeTransfers = { _, _, _ in FakeTransfers() }
        return dependencies
    }

    /// A connect model that talks to this world's server.
    ///
    /// - Parameters:
    ///   - address: The address shown in the field, when any.
    ///   - notice: The notice shown above the field, when any.
    ///   - savedAccounts: The saved accounts listed under the address field.
    /// - Returns: The connect model.
    func connectModel(
        address: String? = nil,
        notice: StatusMessage? = nil,
        savedAccounts: [Account] = []
    ) -> ConnectModel {
        ConnectModel(
            dependencies: dependencies(),
            http: http,
            trustPolicy: trustPolicy,
            accountStore: accountStore,
            clientName: "hearthsound-preview",
            initialAddress: address,
            notice: notice,
            savedAccounts: savedAccounts
        )
    }

    /// A sign-in model that talks to this world's server.
    ///
    /// - Parameter address: The server address, or this world's server when nil.
    /// - Returns: The sign-in model.
    func signInModel(address: URL? = nil) -> SignInModel {
        SignInModel(
            address: address ?? self.address,
            serverVersion: .minimum,
            clientName: "hearthsound-preview",
            http: http,
            keyName: "Preview"
        )
    }

    /// A signed-in session for the preview account, with its fake audio engine.
    ///
    /// - Parameter transfers: The fake transfers to give the session's download manager, when a preview sets download state.
    /// - Returns: The session and the fake engine it was given.
    func session(transfers: FakeTransfers? = nil) -> (SessionModel, FakeEngine) {
        let engine = FakeEngine()
        var sessionDependencies = dependencies(engine: engine)
        if let transfers {
            sessionDependencies.makeTransfers = { _, _, _ in transfers }
        }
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
                pinnedKeySHA256: nil,
                serverVersion: .minimum
            ),
            key: "preview",
            clientName: "hearthsound-preview",
            dependencies: sessionDependencies,
            http: http,
            trustPolicy: trustPolicy,
            accountStore: accountStore,
            log: log
        )
        switch server {
        case .unreachable:
            session.applyConnectionStatus(.unreachable)
        case .offline:
            session.applyConnectionStatus(.offline)
        case .silent, .sample, .answering:
            break
        }
        return (session, engine)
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
    private let chrome: PreviewChrome
    private let server: PreviewServer
    private let starts: Bool
    private let fill: @MainActor (LibraryStore) async -> Void
    private let prepare: @MainActor (SessionModel, FakeEngine) async -> Void
    private let prepareDownloads: @MainActor (SessionModel, FakeTransfers) async -> Void
    private let content: (SessionModel) -> Content

    @State private var session: SessionModel?
    @State private var world: PreviewWorld?
    @State private var router = Router()

    /// Creates the preview.
    ///
    /// - Parameters:
    ///   - chrome: Whether the screen sits inside a navigation stack.
    ///   - server: How requests end.
    ///   - starts: Whether the session refreshes itself as after a real sign-in.
    ///   - fill: Stores the content the screen shows.
    ///   - prepare: Starts a queue or reports engine events once the content is stored.
    ///   - prepareDownloads: Sets up download states with the session's fake transfers.
    ///   - content: The screen.
    init(
        chrome: PreviewChrome = .stack,
        server: PreviewServer,
        starts: Bool = false,
        fill: @escaping @MainActor (LibraryStore) async -> Void = { _ in },
        prepare: @escaping @MainActor (SessionModel, FakeEngine) async -> Void = { _, _ in },
        prepareDownloads: @escaping @MainActor (SessionModel, FakeTransfers) async -> Void = { _, _ in },
        @ViewBuilder content: @escaping (SessionModel) -> Content
    ) {
        self.chrome = chrome
        self.server = server
        self.starts = starts
        self.fill = fill
        self.prepare = prepare
        self.prepareDownloads = prepareDownloads
        self.content = content
    }

    /// The screen, once its content is stored.
    var body: some View {
        Group {
            if let session {
                if chrome == .stack {
                    NavigationStack { content(session) }
                } else {
                    content(session)
                }
            } else {
                Color.clear
            }
        }
        .appStyle()
        .task {
            guard session == nil else { return }
            let created = PreviewWorld(server: server)
            world = created
            let transfers = FakeTransfers()
            let (made, engine) = created.session(transfers: transfers)
            await fill(made.library)
            await prepare(made, engine)
            await prepareDownloads(made, transfers)
            if starts { made.start() }
            session = made
        }
        .environment(router)
    }
}

/// Shows a screen that builds its own model instead of taking a signed-in session, with a preview world made once.
///
/// ```swift
/// #Preview("Connect") {
///     PreviewHost(prepare: { $0.connectModel() }) { ConnectView(model: $0) }
/// }
/// ```
struct PreviewHost<Value, Content: View>: View {
    private let chrome: PreviewChrome
    private let server: PreviewServer
    private let isLocalNetworkDenied: Bool
    private let prepare: @MainActor (PreviewWorld) async -> Value
    private let content: (Value) -> Content

    @State private var world: PreviewWorld?
    @State private var value: Value?

    /// Creates the host.
    ///
    /// - Parameters:
    ///   - chrome: Whether the screen sits inside a navigation stack.
    ///   - server: How requests end.
    ///   - isLocalNetworkDenied: Whether the local network permission is reported as denied.
    ///   - prepare: Builds the model and sets its state before the screen appears.
    ///   - content: The screen.
    init(
        chrome: PreviewChrome = .stack,
        server: PreviewServer = .silent,
        isLocalNetworkDenied: Bool = false,
        prepare: @escaping @MainActor (PreviewWorld) async -> Value,
        @ViewBuilder content: @escaping (Value) -> Content
    ) {
        self.chrome = chrome
        self.server = server
        self.isLocalNetworkDenied = isLocalNetworkDenied
        self.prepare = prepare
        self.content = content
    }

    /// The screen, once its model is ready.
    var body: some View {
        Group {
            if let value {
                if chrome == .stack {
                    NavigationStack { content(value) }
                } else {
                    content(value)
                }
            } else {
                Color.clear
            }
        }
        .appStyle()
        .task {
            guard value == nil else { return }
            let created = PreviewWorld(server: server, isLocalNetworkDenied: isLocalNetworkDenied)
            let made = await prepare(created)
            world = created
            value = made
        }
    }
}
