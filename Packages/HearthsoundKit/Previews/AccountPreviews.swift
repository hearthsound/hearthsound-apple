// SPDX-License-Identifier: MPL-2.0
// AccountPreviews: the account sheet with its storage setting.
import SwiftUI
@testable import HSUI

#Preview("Account") {
    PreviewSession(server: .silent) { session in
        AccountView(session: session)
    }
}
