// SPDX-License-Identifier: MPL-2.0
// SignInView: the username/password and API key sign-in form.
import Foundation
import HSDesign
import HSScreens
import Observation
import SwiftUI

/// The sign-in form shown after connecting to a server and for re-authentication.
struct SignInView: View {
    /// The sign-in model.
    @Bindable var model: SignInModel
    /// The optional cancel action for the re-authentication sheet.
    let onCancel: (() -> Void)?

    /// The field with the keyboard focus.
    private enum Field: Hashable {
        case username
        case password
        case apiKey
    }

    @FocusState private var focus: Field?

    /// The sign-in form.
    var body: some View {
        Form {
            Section {
                LabeledContent {
                    Text(model.address.absoluteString)
                } label: {
                    Text("Server", bundle: #bundle)
                }
                LabeledContent {
                    Text(model.serverVersion.description)
                } label: {
                    Text("Version", bundle: #bundle)
                }
            }
            if model.isUsingAPIKey {
                Section {
                    SecureField(
                        text: $model.apiKey,
                        prompt: Text("API Key", bundle: #bundle)
                    ) {
                        Text("API Key", bundle: #bundle)
                    }
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($focus, equals: .apiKey)
                    .submitLabel(.go)
                    .onSubmit { submit() }
                    .accessibilityIdentifier("signin.apiKey")
                }
            } else {
                Section {
                    TextField(
                        text: $model.username,
                        prompt: Text("Username", bundle: #bundle)
                    ) {
                        Text("Username", bundle: #bundle)
                    }
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .textContentType(.username)
                    .focused($focus, equals: .username)
                    .submitLabel(model.password.isEmpty ? .next : .go)
                    .onSubmit { submit() }
                    .accessibilityIdentifier("signin.username")
                    SecureField(
                        text: $model.password,
                        prompt: Text("Password", bundle: #bundle)
                    ) {
                        Text("Password", bundle: #bundle)
                    }
                    .textContentType(.password)
                    .focused($focus, equals: .password)
                    .submitLabel(
                        model.username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            ? .next
                            : .go
                    )
                    .onSubmit { submit() }
                    .accessibilityIdentifier("signin.password")
                }
            }
            if let error = model.error {
                Section {
                    Text(error.text)
                        .foregroundStyle(.red)
                }
            }
        }
        .formActions {
            AccentButton(
                Text("Sign In", bundle: #bundle),
                isBusy: model.isSubmitting
            ) {
                submit()
            }
            .primaryPill()
            .disabled(!model.canSubmit)
            .accessibilityIdentifier("signin.button")
            if focus == nil {
                if model.isUsingAPIKey {
                    Button {
                        model.useAPIKey(false)
                    } label: {
                        Text("Use Username and Password", bundle: #bundle)
                    }
                    .secondaryPill()
                } else {
                    Button {
                        model.useAPIKey(true)
                    } label: {
                        Text("Use an API Key Instead", bundle: #bundle)
                    }
                    .secondaryPill()
                }
            }
        }
        .navigationTitle(Text("Sign In", bundle: #bundle))
        .toolbar {
            if let onCancel {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        onCancel()
                    } label: {
                        Text("Cancel", bundle: #bundle)
                    }
                }
            }
        }
    }

    /// Handles the Return key and the Sign In button: moves the focus to the
    /// first empty field of the current form, or submits when every field is filled.
    private func submit() {
        guard !model.isSubmitting else { return }
        if model.isUsingAPIKey {
            if model.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                focus = .apiKey
                return
            }
            focus = nil
            model.signInWithAPIKey()
            return
        }
        if model.username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            focus = .username
            return
        }
        if model.password.isEmpty {
            focus = .password
            return
        }
        focus = nil
        model.signIn()
    }
}
