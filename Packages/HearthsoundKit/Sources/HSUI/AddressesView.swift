// SPDX-License-Identifier: MPL-2.0
// AddressesView: the server's addresses, in the order the app tries them, with the add sheet.
import Foundation
import HSModel
import HSScreens
import SwiftUI

/// The Addresses screen: the server addresses, drag to reorder, swipe to delete, and Add Address.
struct AddressesView: View {
    /// The signed-in session.
    let session: SessionModel

    @State private var showsAdd = false

    /// The screen.
    var body: some View {
        let addresses = session.addresses
        Form {
            Section {
                ForEach(Array(addresses.enumerated()), id: \.element.address) { _, endpoint in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: endpoint.address.absoluteString)
                            if endpoint.address == session.account.address {
                                Text("In Use", bundle: #bundle)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        if endpoint.address == session.account.address {
                            Image(systemName: "checkmark")
                                .foregroundStyle(.tint)
                        }
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("address.\(endpoint.address.absoluteString)")
                    .deleteDisabled(addresses.count <= 1)
                }
                .onMove { source, destination in
                    Task { await session.moveAddresses(fromOffsets: source, toOffset: destination) }
                }
                .onDelete { offsets in
                    Task { await session.deleteAddresses(at: offsets) }
                }
                Button {
                    showsAdd = true
                } label: {
                    Text("Add Address", bundle: #bundle)
                }
                .accessibilityIdentifier("addresses.add")
            } footer: {
                Text(
                    "The app uses the first address that answers. Over plain HTTP, another device on a network you do not trust could pretend to be your server.",
                    bundle: #bundle
                )
            }
        }
        .navigationTitle(Text("Addresses", bundle: #bundle))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            EditButton()
        }
        .sheet(isPresented: $showsAdd) {
            AddAddressSheet(session: session)
        }
    }
}

/// The sheet that probes a new address and adds it when the same user answers there.
struct AddAddressSheet: View {
    /// The signed-in session.
    let session: SessionModel

    @Environment(\.dismiss) private var dismiss
    @State private var model: AddAddressModel

    /// Creates the sheet.
    ///
    /// - Parameter session: The signed-in session the address is added to.
    init(session: SessionModel) {
        self.session = session
        _model = State(initialValue: AddAddressModel(session: session))
    }

    /// The sheet.
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(
                        text: $model.address,
                        prompt: Text("http://192.168.1.10:4399", bundle: #bundle)
                    ) {
                        Text("Address", bundle: #bundle)
                    }
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .accessibilityIdentifier("addresses.field")
                } footer: {
                    if let failure = model.failure {
                        Text(verbatim: failureText(failure))
                            .foregroundStyle(.red)
                            .accessibilityIdentifier("addresses.failure")
                    }
                }
                Section {
                    Button {
                        model.probe()
                    } label: {
                        HStack(spacing: 8) {
                            Text("Add", bundle: #bundle)
                            if model.phase == .probing {
                                ProgressView()
                            }
                        }
                    }
                    .disabled(model.address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.phase == .probing)
                    .accessibilityIdentifier("addresses.addConfirm")
                }
            }
            .navigationTitle(Text("Add Address", bundle: #bundle))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        dismiss()
                    } label: {
                        Text("Cancel", bundle: #bundle)
                    }
                }
            }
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
            .onDisappear {
                model.stop()
            }
        }
        .task {
            model.onAdded = { dismiss() }
        }
    }

    /// Whether the certificate sheet is shown.
    private var certificatePresented: Binding<Bool> {
        Binding(
            get: { model.certificate != nil },
            set: { shown in
                if !shown { model.cancelCertificate() }
            }
        )
    }

    /// Whether the plain HTTP warning is shown.
    private var plainHTTPPresented: Binding<Bool> {
        Binding(
            get: { model.phase == .plainHTTPWarning },
            set: { shown in
                if !shown { model.cancelPlainHTTP() }
            }
        )
    }

    /// The words of one failure.
    private func failureText(_ failure: AddAddressFailure) -> String {
        switch failure {
        case .duplicate:
            return String(localized: "This address is already in the list.", bundle: #bundle)
        case .differentServer:
            return String(localized: "This is a different server.", bundle: #bundle)
        case .message(let message):
            return message.text
        }
    }
}
