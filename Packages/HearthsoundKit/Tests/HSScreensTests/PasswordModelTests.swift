// SPDX-License-Identifier: MPL-2.0
// PasswordModelTests: the order of the field checks, the phases and the results of the change.
import Foundation
import HSModel
import HSScreens
import Testing

@Suite("Password Model")
struct PasswordModelTests {
    /// What the form sent to the change action.
    private final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [(String, String)] = []

        /// Appends one call.
        func append(_ current: String, _ new: String) {
            lock.withLock { items.append((current, new)) }
        }

        /// The calls so far.
        var all: [(String, String)] {
            lock.withLock { items }
        }
    }

    /// A model whose change action records what it was given and answers the given result.
    @MainActor
    private func makeModel(
        result: PasswordChangeResult,
        calls: Calls
    ) -> PasswordModel {
        PasswordModel { current, new in
            calls.append(current, new)
            return result
        }
    }

    /// Checks the fields in the web client's order and stops at the first wrong one.
    @MainActor
    @Test func checksInOrderAndFocusesFirstWrongField() {
        let calls = Calls()
        let model = makeModel(result: .changed, calls: calls)

        model.submit()
        #expect(model.currentError == .currentEmpty)
        #expect(model.newError == nil)
        #expect(model.repeatError == nil)
        #expect(model.focusRequest?.field == .current)
        #expect(model.phase == .editing)

        model.current = "old-one-1"
        model.submit()
        #expect(model.currentError == nil)
        #expect(model.newError == .newEmpty)
        #expect(model.focusRequest?.field == .new)
        #expect(model.phase == .editing)

        model.new = "1234567"
        model.submit()
        #expect(model.newError == .tooShort)
        #expect(model.focusRequest?.field == .new)
        #expect(model.phase == .editing)

        model.new = "12345678"
        model.repeatNew = "12345679"
        model.submit()
        #expect(model.newError == nil)
        #expect(model.repeatError == .mismatch)
        #expect(model.focusRequest?.field == .repeatNew)
        #expect(model.phase == .editing)

        #expect(calls.all.isEmpty, "a wrong field still sent the change")
    }

    /// A new password is counted in characters, so eight of them are accepted.
    @MainActor
    @Test func countsCharactersNotUTF16Units() async {
        let calls = Calls()
        let model = makeModel(result: .changed, calls: calls)
        model.current = "old-one-1"
        // Seven letters and one emoji: 8 characters, 11 UTF-16 units.
        model.new = "abcdefg\u{1F600}"
        model.repeatNew = "abcdefg\u{1F600}"
        model.submit()
        #expect(model.newError == nil)
        await poll { model.phase == .changed }
        #expect(calls.all.map(\.1) == ["abcdefg\u{1F600}"])
    }

    /// A successful change empties the fields and keeps the button off.
    @MainActor
    @Test func changedEmptiesTheFields() async {
        let calls = Calls()
        let model = makeModel(result: .changed, calls: calls)
        model.current = "old-one-1"
        model.new = "new-one-22"
        model.repeatNew = "new-one-22"
        model.submit()
        #expect(model.phase == .changing)
        #expect(!model.canSubmit)
        await poll { model.phase == .changed }
        #expect(model.current.isEmpty)
        #expect(model.new.isEmpty)
        #expect(model.repeatNew.isEmpty)
        #expect(!model.canSubmit)
        #expect(calls.all.map(\.0) == ["old-one-1"])
        #expect(calls.all.map(\.1) == ["new-one-22"])
    }

    /// A wrong current password marks its field, empties it and keeps the new ones.
    @MainActor
    @Test func wrongPasswordEmptiesOnlyTheCurrentField() async {
        let calls = Calls()
        let model = makeModel(result: .wrongPassword, calls: calls)
        model.current = "old-one-1"
        model.new = "new-one-22"
        model.repeatNew = "new-one-22"
        model.submit()
        await poll { model.phase == .editing && model.currentError == .wrongPassword }
        #expect(model.currentError == .wrongPassword)
        #expect(model.current.isEmpty)
        #expect(model.new == "new-one-22")
        #expect(model.repeatNew == "new-one-22")
        #expect(model.focusRequest?.field == .current)
        #expect(model.canSubmit)
    }

    /// A failed change shows the error and can be tried again.
    @MainActor
    @Test func failedShowsTheErrorAndAllowsRetry() async {
        let calls = Calls()
        let model = makeModel(result: .failed(.offline), calls: calls)
        model.current = "old-one-1"
        model.new = "new-one-22"
        model.repeatNew = "new-one-22"
        model.submit()
        await poll { model.phase == .failed(.offline) }
        #expect(model.phase == .failed(.offline))
        #expect(model.current == "old-one-1")
        #expect(model.canSubmit)
        model.submit()
        await poll { calls.all.count == 2 }
    }

    /// A change that left Sign In open still counts as changed.
    @MainActor
    @Test func signInNeededCountsAsChanged() async {
        let calls = Calls()
        let model = makeModel(result: .signInNeeded, calls: calls)
        model.current = "old-one-1"
        model.new = "new-one-22"
        model.repeatNew = "new-one-22"
        model.submit()
        await poll { model.phase == .changed }
        #expect(model.phase == .changed)
        #expect(model.current.isEmpty)
    }
}
