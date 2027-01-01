// SPDX-License-Identifier: MPL-2.0
// PasswordView: the change-password page of Settings.
import Foundation
import HSDesign
import HSModel
import HSScreens
import SwiftUI

/// The Change Password page: the three password fields, their checks and the result.
///
/// Changing the password signs out every other device and stops every API key and app password;
/// this device stays signed in with a new key. While the change runs there is no way back.
struct PasswordView: View {
    /// The signed-in session.
    let session: SessionModel

    @State private var model: PasswordModel
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focus: PasswordModel.Field?

    /// Creates the page over the session.
    ///
    /// - Parameter session: The signed-in session.
    init(session: SessionModel) {
        self.session = session
        _model = State(initialValue: PasswordModel { current, new in
            await session.changePassword(current: current, new: new)
        })
    }

    /// Creates the page with a form of its own, for previews and tests.
    ///
    /// - Parameters:
    ///   - session: The signed-in session.
    ///   - model: The form to show.
    init(session: SessionModel, model: PasswordModel) {
        self.session = session
        _model = State(initialValue: model)
    }

    /// Whether the device is offline, which disables the button.
    private var isOffline: Bool {
        session.connectionStatus == .offline
    }

    /// The page.
    var body: some View {
        @Bindable var model = model
        Form {
            Section {
                LabeledContent {
                    Text(verbatim: session.account.username)
                } label: {
                    Text("Username", bundle: #bundle)
                }
            }
            if model.phase == .changed {
                Section {
                    Text("Password Changed", bundle: #bundle)
                        .font(.headline)
                    Text(
                        "Your other devices are signed out and every API key and app password stopped working. This device stays signed in.",
                        bundle: #bundle
                    )
                    .foregroundStyle(.secondary)
                }
            } else {
                fields(model: $model)
            }
        }
        .disabled(model.phase == .changing)
        .formActions {
            if model.phase == .changed {
                AccentButton(Text("Done", bundle: #bundle)) {
                    dismiss()
                }
                .primaryPill()
                .accessibilityIdentifier("password.done")
            } else {
                AccentButton(
                    Text("Change Password", bundle: #bundle),
                    isBusy: model.phase == .changing
                ) {
                    focus = nil
                    model.submit()
                }
                .primaryPill()
                .disabled(!model.canSubmit || isOffline)
                .accessibilityIdentifier("password.submit")
            }
        }
        .navigationTitle(Text("Password", bundle: #bundle))
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(model.phase == .changing)
        .interactiveDismissDisabled(model.phase == .changing)
        .onChange(of: model.focusRequest) { _, request in
            if let request {
                focus = request.field
            }
        }
    }

    /// The three password fields, their messages, the failure and the offline note.
    ///
    /// - Parameter model: The bound form.
    /// - Returns: The sections of the form.
    @ViewBuilder
    private func fields(model: Bindable<PasswordModel>) -> some View {
        let bound = model.wrappedValue
        Section {
            SecureField(
                text: model.current,
                prompt: Text("Current Password", bundle: #bundle)
            ) {
                Text("Current Password", bundle: #bundle)
            }
            .textContentType(.password)
            .focused($focus, equals: .current)
            .submitLabel(.next)
            .onSubmit { focus = .new }
            .accessibilityIdentifier("password.current")
            if let error = bound.currentError {
                Text(error.text)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
        }
        Section {
            SecureField(
                text: model.new,
                prompt: Text("New Password", bundle: #bundle)
            ) {
                Text("New Password", bundle: #bundle)
            }
            .textContentType(.newPassword)
            .focused($focus, equals: .new)
            .submitLabel(.next)
            .onSubmit { focus = .repeatNew }
            .accessibilityIdentifier("password.new")
            if let error = bound.newError {
                Text(error.text)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
        }
        Section {
            SecureField(
                text: model.repeatNew,
                prompt: Text("Repeat New Password", bundle: #bundle)
            ) {
                Text("Repeat New Password", bundle: #bundle)
            }
            .textContentType(.newPassword)
            .focused($focus, equals: .repeatNew)
            .submitLabel(.done)
            .onSubmit {
                if !isOffline {
                    bound.submit()
                }
            }
            .accessibilityIdentifier("password.repeat")
            if let error = bound.repeatError {
                Text(error.text)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
        } footer: {
            Text(
                "Changing the password signs out your other devices and stops every API key and app password. This device stays signed in.",
                bundle: #bundle
            )
        }
        if case .failed(let error) = bound.phase {
            Section {
                Text(accountFailureText(error))
                    .foregroundStyle(.red)
                    .accessibilityIdentifier("password.failure")
            }
        }
        if isOffline {
            Section {
                Text("You are offline", bundle: #bundle)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
