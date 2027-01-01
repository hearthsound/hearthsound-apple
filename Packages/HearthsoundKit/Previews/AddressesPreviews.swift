// SPDX-License-Identifier: MPL-2.0
// AddressesPreviews: the server addresses screen and the add-address sheet.
import Foundation
import HSScreens
import SwiftUI
@testable import HSUI

#Preview("Addresses") {
    PreviewSession(server: .silent, starts: false) { session in
        NavigationStack {
            AddressesView(session: session)
        }
    }
}

#Preview("Add Address") {
    PreviewSession(server: .silent, starts: false) { session in
        AddAddressSheet(session: session)
    }
}
