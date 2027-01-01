// SPDX-License-Identifier: MPL-2.0
// PartView: draws one LibraryPart phase and keeps the part refreshed while shown.
import Foundation
import HSScreens
import SwiftUI

/// Draws one library part: progress while loading, the failure view with Try
/// Again, the not-found view, or the content with pull to refresh.
///
/// The part follows its stored value and refreshes once while the view is
/// shown. It refreshes again when the library changed and, when
/// `followsChanges` is true, when a failed request is retried after the
/// connection returns.
struct PartView<Value: Sendable, Content: View>: View {
    /// The signed-in session.
    let session: SessionModel
    /// The part shown.
    let part: LibraryPart<Value>
    /// The title of the not-found view.
    let notFoundTitle: LocalizedStringKey?
    /// The text of the not-found view.
    let notFoundMessage: LocalizedStringKey?
    /// Whether a library change refreshes the part.
    let followsChanges: Bool
    /// Draws the content of a loaded part.
    let content: (Value) -> Content

    /// Creates a part view.
    ///
    /// - Parameters:
    ///   - session: The signed-in session.
    ///   - part: The part shown.
    ///   - notFoundTitle: The title of the not-found view, when the part has one.
    ///   - notFoundMessage: The text of the not-found view.
    ///   - followsChanges: Whether a library change refreshes the part.
    ///   - content: Draws a loaded part.
    init(
        session: SessionModel,
        part: LibraryPart<Value>,
        notFoundTitle: LocalizedStringKey? = nil,
        notFoundMessage: LocalizedStringKey? = nil,
        followsChanges: Bool = true,
        @ViewBuilder content: @escaping (Value) -> Content
    ) {
        self.session = session
        self.part = part
        self.notFoundTitle = notFoundTitle
        self.notFoundMessage = notFoundMessage
        self.followsChanges = followsChanges
        self.content = content
    }

    /// The phase view.
    var body: some View {
        Group {
            switch part.phase {
            case .loading:
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .failed:
                failureView
            case .notFound:
                if let notFoundTitle, let notFoundMessage {
                    ContentUnavailableView {
                        Label {
                            Text(notFoundTitle, bundle: #bundle)
                        } icon: {
                            Image(systemName: "questionmark.folder")
                        }
                    } description: {
                        Text(notFoundMessage, bundle: #bundle)
                    }
                } else {
                    failureView
                }
            case .content(let value):
                content(value)
                    .refreshable {
                        await session.reconnectIfNeeded()
                        await part.refresh()
                    }
            }
        }
        .task {
            await part.follow()
        }
        .onChange(of: session.libraryRevision) { _, _ in
            guard followsChanges else { return }
            Task { await part.refresh() }
        }
        .onChange(of: session.connectionStatus) { old, new in
            guard new == .online, old != .online else { return }
            if part.refreshError != nil {
                Task { await part.refresh() }
            }
        }
    }

    /// The failure view with Try Again.
    private var failureView: some View {
        PartFailureView(session: session) {
            Task { await part.refresh() }
        }
    }
}

/// The failure view of a page whose load failed, with Try Again, and Show Downloads when the
/// server cannot be reached.
struct PartFailureView: View {
    /// The signed-in session.
    let session: SessionModel
    /// What Try Again does.
    let retry: () -> Void

    @Environment(Router.self) private var router

    /// The failure view.
    var body: some View {
        if session.isServerReachable {
            ContentUnavailableView {
                Label {
                    Text("Could Not Load This Page", bundle: #bundle)
                } icon: {
                    Image(systemName: "exclamationmark.triangle")
                }
            } description: {
                Text("The server did not answer. Try again in a moment.", bundle: #bundle)
            } actions: {
                Button(action: retry) {
                    Text("Try Again", bundle: #bundle)
                }
            }
        } else {
            ContentUnavailableView {
                Label {
                    Text(
                        session.connectionStatus == .offline ? "You Are Offline" : "Server Not Reachable",
                        bundle: #bundle
                    )
                } icon: {
                    Image(systemName: "wifi.slash")
                }
            } description: {
                Text("Connect to your server to see this page.", bundle: #bundle)
            } actions: {
                Button {
                    router.open(.downloaded)
                } label: {
                    Text("Show Downloads", bundle: #bundle)
                }
                Button(action: retry) {
                    Text("Try Again", bundle: #bundle)
                }
            }
        }
    }
}
