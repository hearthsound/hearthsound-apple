// SPDX-License-Identifier: MPL-2.0
// CredentialsView: the API Keys and App Passwords pages and the sheet that creates one.
import Foundation
import HSDesign
import HSModel
import HSScreens
import SwiftUI
import UIKit

/// The API Keys or App Passwords page: the list, revoking and the plus button.
///
/// Takes plain values so every state can be previewed and tested without a session.
struct CredentialsView: View {
    /// Which kind of credential the page shows.
    let kind: CredentialKind
    /// The list's phase.
    let phase: CredentialsModel.Phase
    /// The credentials to list, newest first.
    let credentials: [Credential]
    /// Why the last reload or revoke failed, shown below the list.
    let failure: HSError?
    /// Whether a credential is the key this device is signed in with.
    let isOwn: (Credential) -> Bool
    /// Reloads the list.
    let onRefresh: () async -> Void
    /// Revokes one credential.
    let onRevoke: (Credential) -> Void
    /// Opens the create sheet.
    let onAdd: () -> Void

    /// The credential the listener asked to revoke.
    @State private var confirming: Credential?

    /// The page.
    var body: some View {
        List {
            content
            if let failure, phase == .loaded {
                Section {
                    Text(accountFailureText(failure))
                        .foregroundStyle(.red)
                        .accessibilityIdentifier("credentials.failure")
                }
            }
        }
        .refreshable {
            await onRefresh()
        }
        .navigationTitle(Text(title, bundle: #bundle))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    onAdd()
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel(Text(createTitle, bundle: #bundle))
                .accessibilityIdentifier("credentials.add")
            }
        }
        .confirmationDialog(
            Text(confirmationTitle, bundle: #bundle),
            isPresented: Binding(
                get: { confirming != nil },
                set: { presented in
                    if !presented {
                        confirming = nil
                    }
                }
            ),
            titleVisibility: .visible,
            presenting: confirming
        ) { credential in
            Button(role: .destructive) {
                confirming = nil
                onRevoke(credential)
            } label: {
                Text("Revoke", bundle: #bundle)
            }
            Button(role: .cancel) {
            } label: {
                Text("Cancel", bundle: #bundle)
            }
        } message: { _ in
            Text("Anything using it stops working immediately.", bundle: #bundle)
        }
    }

    /// The list's content for its phase: a spinner, the failure with Try Again, or the rows.
    @ViewBuilder
    private var content: some View {
        switch phase {
        case .loading:
            Section {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .accessibilityIdentifier("credentials.loading")
            }
        case .failed(let error):
            Section {
                Text(accountFailureText(error))
                    .foregroundStyle(.red)
                    .accessibilityIdentifier("credentials.failure")
                Button {
                    Task { await onRefresh() }
                } label: {
                    Text("Try Again", bundle: #bundle)
                }
                .accessibilityIdentifier("credentials.retry")
            }
        case .loaded:
            if credentials.isEmpty {
                Section {
                    Text(emptyText, bundle: #bundle)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("credentials.empty")
                } footer: {
                    Text(footerText, bundle: #bundle)
                }
            } else {
                Section {
                    ForEach(credentials) { credential in
                        row(for: credential)
                    }
                } footer: {
                    Text(footerText, bundle: #bundle)
                }
            }
        }
    }

    /// One credential row with its revoke swipe and menu, unless it is this device's own key.
    ///
    /// - Parameter credential: The credential to show.
    /// - Returns: The row.
    private func row(for credential: Credential) -> some View {
        let own = isOwn(credential)
        return CredentialRow(credential: credential, isOwn: own)
            .accessibilityIdentifier("credentials.row.\(credential.id)")
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                if !own {
                    Button {
                        confirming = credential
                    } label: {
                        Text("Revoke", bundle: #bundle)
                    }
                    .tint(.red)
                }
            }
            .contextMenu {
                if !own {
                    Button(role: .destructive) {
                        confirming = credential
                    } label: {
                        Label {
                            Text("Revoke", bundle: #bundle)
                        } icon: {
                            Image(systemName: "trash")
                        }
                    }
                    .tint(.red)
                }
            }
    }

    /// The page title.
    private var title: LocalizedStringKey {
        kind == .apiKey ? "API Keys" : "App Passwords"
    }

    /// The name of the create action, for the plus button's label and the sheet's title.
    private var createTitle: LocalizedStringKey {
        kind == .apiKey ? "Create API Key" : "Create App Password"
    }

    /// The sentence shown when the account has no credential of this kind.
    private var emptyText: LocalizedStringKey {
        kind == .apiKey ? "No API Keys" : "No App Passwords"
    }

    /// The footer explaining what a credential of this kind is for.
    private var footerText: LocalizedStringKey {
        kind == .apiKey
            ? "An API key lets another program use your account. The key of this device goes away when you sign out."
            : "Other music apps sign in with an app password instead of your account password."
    }

    /// The question the revoke confirmation asks.
    private var confirmationTitle: LocalizedStringKey {
        kind == .apiKey ? "Revoke This API Key?" : "Revoke This App Password?"
    }
}

/// One credential row: the name, the prefix of a key, when it was created and when it was last used.
struct CredentialRow: View {
    /// The credential to show.
    let credential: Credential
    /// Whether the credential is the key this device is signed in with.
    let isOwn: Bool

    /// The row.
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(credential.name)
                if isOwn {
                    Text("This Device", bundle: #bundle)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("credentials.thisDevice")
                }
            }
            if let prefix = credential.prefix, !prefix.isEmpty {
                Text(verbatim: startsWith(prefix))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Text(verbatim: createdText)
                .font(.footnote)
                .foregroundStyle(.secondary)
            Text(verbatim: lastUsedText)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    /// The sentence naming the key's first characters.
    ///
    /// - Parameter prefix: The key's prefix.
    /// - Returns: The localized sentence.
    private func startsWith(_ prefix: String) -> String {
        String(format: String(localized: "Starts with %@", bundle: #bundle), prefix)
    }

    /// The sentence naming the day the credential was created.
    private var createdText: String {
        String(
            format: String(localized: "Created %@", bundle: #bundle),
            credential.createdAt.formatted(date: .abbreviated, time: .omitted)
        )
    }

    /// The sentence naming the day the credential last signed a request in, or that it never has.
    private var lastUsedText: String {
        guard let lastUsedAt = credential.lastUsedAt else {
            return String(localized: "Never used", bundle: #bundle)
        }
        return String(
            format: String(localized: "Last used %@", bundle: #bundle),
            lastUsedAt.formatted(date: .abbreviated, time: .omitted)
        )
    }
}

/// One presented create sheet: its form and the id that presents it.
private struct CreateSheetItem: Identifiable {
    /// The sheet's identity.
    let id = UUID()
    /// The form of the sheet.
    let model: CredentialFormModel
}

/// The API Keys or App Passwords page of Settings, with its model and the create sheet.
struct CredentialsScreen: View {
    /// Which kind of credential the page shows.
    let kind: CredentialKind
    /// The signed-in session.
    let session: SessionModel

    @State private var model: CredentialsModel
    @State private var sheet: CreateSheetItem?
    @Environment(\.scenePhase) private var scenePhase

    /// Creates the page over the session.
    ///
    /// - Parameters:
    ///   - kind: Whether the page lists API keys or app passwords.
    ///   - session: The signed-in session.
    init(kind: CredentialKind, session: SessionModel) {
        self.kind = kind
        self.session = session
        _model = State(initialValue: session.credentialsModel(kind))
    }

    /// The page.
    var body: some View {
        CredentialsView(
            kind: kind,
            phase: model.phase,
            credentials: model.credentials,
            failure: model.failure,
            isOwn: { credential in
                session.isOwnKey(credential)
            },
            onRefresh: {
                await model.load()
            },
            onRevoke: { credential in
                Task { _ = await model.revoke(credential) }
            },
            onAdd: {
                openCreate()
            }
        )
        .task {
            await model.load()
        }
        .onChange(of: scenePhase) { _, new in
            guard new == .active else { return }
            Task { await model.load() }
        }
        .sheet(item: $sheet, onDismiss: {
            Task { await model.load() }
        }) { item in
            CreateCredentialSheet(
                kind: kind,
                serverAddress: session.account.address.absoluteString,
                username: session.account.username,
                model: item.model,
                onDone: {
                    sheet = nil
                }
            )
        }
    }

    /// Opens the create sheet with a form of its own.
    private func openCreate() {
        let page = model
        sheet = CreateSheetItem(model: CredentialFormModel { name in
            await page.create(name: name)
        })
    }
}

/// The sheet that names a new credential, creates it and shows its secret once.
struct CreateCredentialSheet: View {
    /// Which kind of credential it creates.
    let kind: CredentialKind
    /// The server address shown with an app password.
    let serverAddress: String
    /// The username shown with an app password.
    let username: String
    /// The form and its phases.
    let model: CredentialFormModel
    /// Closes the sheet.
    let onDone: () -> Void

    /// Whether the secret was just copied.
    @State private var copied = false

    /// The sheet.
    var body: some View {
        @Bindable var model = model
        NavigationStack {
            Form {
                if case .created(let created) = model.phase {
                    createdSections(created)
                } else {
                    namingSections(model: $model)
                }
            }
            .disabled(model.phase == .creating)
            .formActions {
                actions(model: model)
            }
            .navigationTitle(Text(title, bundle: #bundle))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !model.isCreated {
                    ToolbarItem(placement: .topBarLeading) {
                        Button {
                            onDone()
                        } label: {
                            Text("Cancel", bundle: #bundle)
                        }
                        .disabled(model.phase == .creating)
                        .accessibilityIdentifier("credentials.cancel")
                    }
                }
            }
        }
        .interactiveDismissDisabled(model.phase == .creating || model.isCreated)
    }

    /// The name field with its check and the failure of the last create.
    ///
    /// - Parameter model: The bound form.
    /// - Returns: The sections of the form.
    @ViewBuilder
    private func namingSections(model: Bindable<CredentialFormModel>) -> some View {
        let bound = model.wrappedValue
        Section {
            TextField(
                text: model.name,
                prompt: Text("Name", bundle: #bundle)
            ) {
                Text("Name", bundle: #bundle)
            }
            .submitLabel(.done)
            .onSubmit { bound.submit() }
            .accessibilityIdentifier("credentials.name")
            if let problem = bound.nameProblem {
                Text(problem.text)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
        }
        if case .failed(let error) = bound.phase {
            Section {
                Text(accountFailureText(error))
                    .foregroundStyle(.red)
                    .accessibilityIdentifier("credentials.createFailure")
            }
        }
    }

    /// The secret, the Copy button and, for an app password, what to enter with it.
    ///
    /// - Parameter created: The new credential and its secret.
    /// - Returns: The sections of the form.
    @ViewBuilder
    private func createdSections(_ created: CreatedCredential) -> some View {
        Section {
            Text(createdTitle, bundle: #bundle)
                .font(.headline)
            Text(created.secret)
                .font(.system(.body, design: .monospaced))
                .textSelection(.enabled)
                .privacySensitive()
                .accessibilityIdentifier("credentials.secret")
            Button {
                copy(created.secret)
            } label: {
                Text(copied ? "Copied" : "Copy", bundle: #bundle)
            }
            .accessibilityIdentifier("credentials.copy")
        } footer: {
            Text("Copy it now. It is not shown again.", bundle: #bundle)
        }
        if kind == .appPassword {
            Section {
                LabeledContent {
                    Text(verbatim: serverAddress)
                } label: {
                    Text("Server", bundle: #bundle)
                }
                LabeledContent {
                    Text(verbatim: username)
                } label: {
                    Text("Username", bundle: #bundle)
                }
            } footer: {
                Text("Enter these with the app password in the other app.", bundle: #bundle)
            }
        }
    }

    /// The Create button while naming, or Done once the secret is shown.
    ///
    /// - Parameter model: The form.
    /// - Returns: The bottom action.
    @ViewBuilder
    private func actions(model: CredentialFormModel) -> some View {
        if model.isCreated {
            AccentButton(Text("Done", bundle: #bundle)) {
                onDone()
            }
            .primaryPill()
            .accessibilityIdentifier("credentials.done")
        } else {
            AccentButton(
                Text("Create", bundle: #bundle),
                isBusy: model.phase == .creating
            ) {
                model.submit()
            }
            .primaryPill()
            .disabled(!model.canCreate)
            .accessibilityIdentifier("credentials.create")
        }
    }

    /// Copies the secret so it can be pasted on another device or on a Mac, for ten minutes.
    ///
    /// - Parameter secret: The secret to copy.
    private func copy(_ secret: String) {
        let expiration = Date().addingTimeInterval(10 * 60)
        if #available(iOS 27.3, *) {
            let items: [any NSItemProviderWriting] = [secret as NSString]
            UIPasteboard.general.setObjects(
                items,
                localOnly: false,
                expirationDate: expiration,
                concealed: true
            )
        } else {
            UIPasteboard.general.setObjects([secret], localOnly: false, expirationDate: expiration)
        }
        copied = true
    }

    /// The sheet's title.
    private var title: LocalizedStringKey {
        switch kind {
        case .apiKey:
            model.isCreated ? "API Key Created" : "Create API Key"
        case .appPassword:
            model.isCreated ? "App Password Created" : "Create App Password"
        }
    }

    /// The heading above the secret.
    private var createdTitle: LocalizedStringKey {
        kind == .apiKey ? "API Key Created" : "App Password Created"
    }
}

extension CredentialFormModel.NameProblem {
    /// The localized message the name field shows.
    var text: String {
        switch self {
        case .empty:
            return String(localized: "Choose a name.", bundle: #bundle)
        case .tooLong:
            return String(localized: "A name is at most 64 characters long.", bundle: #bundle)
        }
    }
}
