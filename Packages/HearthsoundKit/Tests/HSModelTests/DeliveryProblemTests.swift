// SPDX-License-Identifier: MPL-2.0
// DeliveryProblemTests: mapping the server's last error text to a delivery problem.
import Foundation
import HSModel
import Testing

@Suite("DeliveryProblem")
struct DeliveryProblemTests {
    /// Checks every fixed word the server stores maps to its problem.
    @Test func serverWords() {
        #expect(DeliveryProblem("unavailable") == .notAnswering)
        #expect(DeliveryProblem("unauthorized") == .signInRefused)
        #expect(DeliveryProblem("not found") == .notRecognized)
        #expect(DeliveryProblem("invalid configuration") == .badSettings)
        #expect(DeliveryProblem("internal provider error") == .internalError)
    }

    /// Checks no text leaves the problem unreadable.
    @Test func emptyTextIsNil() {
        #expect(DeliveryProblem(nil) == nil)
        #expect(DeliveryProblem("") == nil)
        #expect(DeliveryProblem("   ") == nil)
    }

    /// Checks any other text is kept as it arrived, trimmed.
    @Test func unknownTextIsKept() {
        #expect(DeliveryProblem("a queued playback report is not valid JSON") == .other("a queued playback report is not valid JSON"))
        #expect(DeliveryProblem("  something else\n") == .other("something else"))
    }
}
