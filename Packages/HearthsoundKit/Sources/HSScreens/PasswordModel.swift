// SPDX-License-Identifier: MPL-2.0
// PasswordModel: the change-password form, its field checks and its phases.
import Foundation
import HSModel
import Observation

/// What changing the password did.
package enum PasswordChangeResult: Equatable, Sendable {
    /// The password changed and this phone has a new key.
    case changed
    /// The password changed, but this phone has no new key yet and Sign In opens.
    case signInNeeded
    /// The current password is wrong.
    case wrongPassword
    /// The change failed; the error says why.
    case failed(HSError)
}

/// The change-password form: its three fields, the check of each field and the phase of the change.
@MainActor
@Observable
package final class PasswordModel {
    /// Which password field.
    package enum Field: Hashable, Sendable {
        /// The current password.
        case current
        /// The new password.
        case new
        /// The new password again.
        case repeatNew
    }

    /// A message a field shows.
    package enum FieldMessage: Equatable, Sendable {
        /// The current password is missing.
        case currentEmpty
        /// The current password is wrong.
        case wrongPassword
        /// The new password is missing.
        case newEmpty
        /// The new password is shorter than 8 characters.
        case tooShort
        /// The repeated password differs from the new one.
        case mismatch
    }

    /// What the form is doing.
    package enum Phase: Equatable, Sendable {
        /// Waiting for input.
        case editing
        /// The change is running.
        case changing
        /// The password changed.
        case changed
        /// The last attempt failed; the error says why.
        case failed(HSError)
    }

    /// A request to move the focus to one field.
    package struct FocusRequest: Equatable, Sendable {
        /// The field to focus.
        package let field: Field
        /// A counter, so focusing the same field twice counts as a new request.
        package let id: Int
    }

    /// The current password.
    package var current = ""
    /// The new password.
    package var new = ""
    /// The new password again.
    package var repeatNew = ""
    /// The error at the current password field.
    package private(set) var currentError: FieldMessage?
    /// The error at the new password field.
    package private(set) var newError: FieldMessage?
    /// The error at the repeated password field.
    package private(set) var repeatError: FieldMessage?
    /// The phase of the form.
    package private(set) var phase: Phase = .editing
    /// Where the form should move the focus next.
    package private(set) var focusRequest: FocusRequest?

    private let change: @MainActor (String, String) async -> PasswordChangeResult
    private var focusCount = 0

    /// Creates the form over the action that changes the password.
    ///
    /// - Parameter change: Changes the password, given the current password and the new one.
    package init(change: @escaping @MainActor (String, String) async -> PasswordChangeResult) {
        self.change = change
    }

    /// Whether the Change Password button may be tapped: not while changing and not after the change.
    package var canSubmit: Bool {
        phase != .changing && phase != .changed
    }

    /// Checks the fields in the web client's order, then changes the password.
    ///
    /// The first wrong field shows its message and gets the focus. A whole check stops at the first
    /// wrong field, in this order: current empty, new empty, new shorter than 8 characters, repeated
    /// password different.
    package func submit() {
        guard phase != .changing, phase != .changed else { return }
        phase = .editing
        currentError = nil
        newError = nil
        repeatError = nil
        guard validate() else { return }
        phase = .changing
        let current = self.current
        let new = self.new
        Task { [weak self] in
            guard let self else { return }
            let result = await self.change(current, new)
            self.apply(result)
        }
    }

    /// Checks the fields and marks the first wrong one.
    ///
    /// - Returns: True when every field is right.
    private func validate() -> Bool {
        if current.isEmpty {
            currentError = .currentEmpty
            focus(.current)
            return false
        }
        if new.isEmpty {
            newError = .newEmpty
            focus(.new)
            return false
        }
        if new.count < 8 {
            newError = .tooShort
            focus(.new)
            return false
        }
        if repeatNew != new {
            repeatError = .mismatch
            focus(.repeatNew)
            return false
        }
        return true
    }

    /// Applies the result of the change.
    ///
    /// - Parameter result: What changing the password did.
    private func apply(_ result: PasswordChangeResult) {
        switch result {
        case .changed, .signInNeeded:
            current = ""
            new = ""
            repeatNew = ""
            phase = .changed
        case .wrongPassword:
            currentError = .wrongPassword
            current = ""
            phase = .editing
            focus(.current)
        case .failed(let error):
            phase = .failed(error)
        }
    }

    /// Asks the form to move the focus to a field.
    ///
    /// - Parameter field: The field to focus.
    private func focus(_ field: Field) {
        focusCount += 1
        focusRequest = FocusRequest(field: field, id: focusCount)
    }
}
