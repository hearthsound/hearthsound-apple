// SPDX-License-Identifier: MPL-2.0
// SignInView: the username/password and API key sign-in form.
import Foundation
import HSScreens
import Observation
import SwiftUI

/// The sign-in form shown after connecting to a server and for re-authentication.
struct SignInView: View {
    /// The sign-in model.
    @Bindable var model: SignInModel
    /// The optional cancel action for the re-authentication sheet.
    let onCancel: (() -> Void)?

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
                    .accessibilityIdentifier("signin.apiKey")
                    Button {
                        model.signInWithAPIKey()
                    } label: {
                        Text("Sign In", bundle: #bundle)
                    }
                    .disabled(!model.canSubmit)
                    .accessibilityIdentifier("signin.button")
                    if model.isSubmitting {
                        ProgressView()
                    }
                }
                Section {
                    Button {
                        model.useAPIKey(false)
                    } label: {
                        Text("Use Username and Password", bundle: #bundle)
                    }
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
                    .accessibilityIdentifier("signin.username")
                    SecureField(
                        text: $model.password,
                        prompt: Text("Password", bundle: #bundle)
                    ) {
                        Text("Password", bundle: #bundle)
                    }
                    .textContentType(.password)
                    .accessibilityIdentifier("signin.password")
                    Button {
                        model.signIn()
                    } label: {
                        Text("Sign In", bundle: #bundle)
                    }
                    .disabled(!model.canSubmit)
                    .accessibilityIdentifier("signin.button")
                    if model.isSubmitting {
                        ProgressView()
                    }
                }
                Section {
                    Button {
                        model.useAPIKey(true)
                    } label: {
                        Text("Use an API Key Instead", bundle: #bundle)
                    }
                }
            }
            if let error = model.error {
                Section {
                    Text(error.text)
                        .foregroundStyle(.red)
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
}
