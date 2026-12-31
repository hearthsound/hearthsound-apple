// SPDX-License-Identifier: MPL-2.0
// FormActions: the bottom bar of form buttons that sits above the keyboard.
import SwiftUI

extension View {
    /// Puts the form's action buttons in a bottom bar outside the list, which
    /// stays visible and rises with the keyboard.
    ///
    /// - Parameter actions: The buttons shown in the bar.
    /// - Returns: The form with the action bar and interactive keyboard dismissal.
    func formActions<Actions: View>(@ViewBuilder _ actions: () -> Actions) -> some View {
        scrollDismissesKeyboard(.interactively)
            .safeAreaBar(edge: .bottom) {
                VStack(spacing: 12) {
                    actions()
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 8)
            }
    }
}
