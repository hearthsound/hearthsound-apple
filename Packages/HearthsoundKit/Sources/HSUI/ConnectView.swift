// SPDX-License-Identifier: MPL-2.0
// ConnectView: the onboarding screen for connecting to a Hearthsound server.
import Foundation
import HSDesign
import HSModel
import HSScreens
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// The onboarding screen: server address, Connect, progress, errors, the
/// certificate sheet and the plain-HTTP confirmation.
struct ConnectView: View {
    /// The onboarding model.
    let model: ConnectModel

    @Environment(\.openURL) private var openURL

    /// The screen switches to Sign In once the server is accepted.
    var body: some View {
        NavigationStack {
            Group {
                if model.phase == .signingIn, let signIn = model.signIn {
                    SignInView(model: signIn, onCancel: { model.cancelSignIn() })
                } else {
                    connectForm
                }
            }
        }
    }

    /// The address form with progress, errors, setup link and confirmations.
    private var connectForm: some View {
        Form {
            if let notice = model.notice {
                Section {
                    Text(notice.text)
                        .foregroundStyle(.secondary)
                }
            }
            Section {
                TextField(
                    text: Binding(
                        get: { model.address },
                        set: { model.address = $0 }
                    ),
                    prompt: Text("Server address", bundle: #bundle)
                ) {
                    Text("Server address", bundle: #bundle)
                }
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .accessibilityIdentifier("connect.address")
                AccentButton(Text("Connect", bundle: #bundle)) {
                    model.connect()
                }
                .accessibilityIdentifier("connect.button")
                .disabled(
                    model.address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || model.phase == .probing
                )
            } footer: {
                Text("Enter your server's address on your local network.", bundle: #bundle)
            }
            if model.phase == .probing {
                Section {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("Connecting...", bundle: #bundle)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            if case .failed(let message) = model.phase {
                Section {
                    Text(message.text)
                        .foregroundStyle(.red)
                    if message == .localNetworkDenied {
                        Button {
                            openSettings()
                        } label: {
                            Text("Open Settings", bundle: #bundle)
                        }
                    }
                }
            }
            if model.phase == .needsSetup, let address = model.needsSetupAddress {
                Section {
                    Text("This server is not set up yet", bundle: #bundle)
                    Link(destination: address) {
                        Text("Open Server Setup", bundle: #bundle)
                    }
                }
            }
        }
        .navigationTitle(Text("Hearthsound", bundle: #bundle))
        .sheet(isPresented: certificatePresented) {
            if let details = model.certificate {
                CertificateSheet(
                    details: details,
                    changed: model.certificateChanged,
                    onTrust: { model.trustCertificate() },
                    onCancel: { model.cancelCertificate() }
                )
            }
        }
        .alert(Text("Use Plain HTTP?", bundle: #bundle), isPresented: plainHTTPPresented) {
            Button(role: .cancel) {
                model.cancelPlainHTTP()
            } label: {
                Text("Cancel", bundle: #bundle)
            }
            Button {
                model.confirmPlainHTTP()
            } label: {
                Text("Continue", bundle: #bundle)
            }
        } message: {
            Text(
                "This server is not on your local network. The connection will not be encrypted, so your password and API key could be read by others.",
                bundle: #bundle
            )
        }
    }

    /// Whether the certificate sheet is shown.
    private var certificatePresented: Binding<Bool> {
        Binding(
            get: { model.phase == .certificate && model.certificate != nil },
            set: { presented in
                if !presented, model.phase == .certificate {
                    model.cancelCertificate()
                }
            }
        )
    }

    /// Whether the plain-HTTP confirmation is shown.
    private var plainHTTPPresented: Binding<Bool> {
        Binding(
            get: { model.phase == .plainHTTPWarning },
            set: { presented in
                if !presented, model.phase == .plainHTTPWarning {
                    model.cancelPlainHTTP()
                }
            }
        )
    }

    /// Opens this app's page in Settings.
    private func openSettings() {
        #if canImport(UIKit)
        if let url = URL(string: UIApplication.openSettingsURLString) {
            openURL(url)
        }
        #endif
    }
}

/// The certificate details sheet shown before trusting a server's public key.
private struct CertificateSheet: View {
    /// The certificate details to show.
    let details: CertificateDetails
    /// Whether the public key changed from the saved pin.
    let changed: Bool
    /// The action for the Trust button.
    let onTrust: () -> Void
    /// The action for the Cancel button.
    let onCancel: () -> Void

    /// The certificate form with name, dates, fingerprint and actions.
    var body: some View {
        NavigationStack {
            Form {
                if changed {
                    Section {
                        Text(StatusMessage.certificateChanged.text)
                            .foregroundStyle(.red)
                    }
                }
                Section {
                    LabeledContent {
                        Text(details.name)
                    } label: {
                        Text("Name", bundle: #bundle)
                    }
                    LabeledContent {
                        Text(details.validFrom.formatted(date: .abbreviated, time: .shortened))
                    } label: {
                        Text("Valid from", bundle: #bundle)
                    }
                    LabeledContent {
                        Text(details.validUntil.formatted(date: .abbreviated, time: .shortened))
                    } label: {
                        Text("Valid until", bundle: #bundle)
                    }
                }
                Section {
                    Text(formattedFingerprint)
                        .font(.footnote.monospaced())
                        .textSelection(.enabled)
                } header: {
                    Text("SHA-256 Fingerprint", bundle: #bundle)
                } footer: {
                    Text("Compare this fingerprint with the one shown by your server before trusting it.", bundle: #bundle)
                }
                Section {
                    AccentButton(Text("Trust", bundle: #bundle)) {
                        onTrust()
                    }
                    .accessibilityIdentifier("certificate.trust")
                    Button(role: .cancel) {
                        onCancel()
                    } label: {
                        Text("Cancel", bundle: #bundle)
                    }
                }
            }
            .navigationTitle(Text("Certificate", bundle: #bundle))
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    /// The fingerprint in uppercase two-character groups separated by spaces.
    private var formattedFingerprint: String {
        let characters = Array(details.fingerprintSHA256.uppercased())
        return stride(from: 0, to: characters.count, by: 2).map { start in
            String(characters[start..<min(start + 2, characters.count)])
        }.joined(separator: " ")
    }
}
