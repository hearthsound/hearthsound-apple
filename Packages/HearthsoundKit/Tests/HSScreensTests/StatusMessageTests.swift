// SPDX-License-Identifier: MPL-2.0
// StatusMessageTests: every acquisition state and reason, failure and error mapping.
import Foundation
import HSModel
import HSPlayback
import HSScreens
import Testing

@Suite("StatusMessage")
struct StatusMessageTests {
    /// Checks every acquisition state maps to its progress or failure text.
    @Test func acquisitionStateMapping() {
        let cases: [(AcquisitionState, StatusMessage)] = [
            (.queued, .searchingSources),
            (.resolving, .searchingSources),
            (.searching, .searchingSources),
            (.downloading, .downloading(percent: nil)),
            (.verifying, .verifying),
            (.importing, .verifying),
            (.completed, .done),
            (.cancelled, .cancelled),
        ]
        for (state, expected) in cases {
            let acquisition = Acquisition(id: "ac", targetID: "tr", state: state)
            #expect(StatusMessage(acquisition: acquisition) == expected, "\(state)")
        }
        let downloading = Acquisition(id: "ac", targetID: "tr", state: .downloading, percent: 42)
        #expect(StatusMessage(acquisition: downloading) == .downloading(percent: 42))

        let noSource = Acquisition(
            id: "ac",
            targetID: "tr",
            state: .queued,
            awaitingSource: true,
            parkReason: .noSource
        )
        #expect(StatusMessage(acquisition: noSource) == .waitingForSource)
        let unavailable = Acquisition(
            id: "ac",
            targetID: "tr",
            state: .queued,
            awaitingSource: true,
            parkReason: .sourceUnavailable
        )
        #expect(StatusMessage(acquisition: unavailable) == .waitingForSourceToAnswer)
        let parked = Acquisition(id: "ac", targetID: "tr", state: .queued, awaitingSource: true)
        #expect(StatusMessage(acquisition: parked) == .waitingForSource)
    }

    /// Checks every failure reason maps to the failure text carrying it.
    @Test func failureReasonMapping() {
        let reasons: [FailureReason] = [
            .noCandidates,
            .noAcceptableQuality,
            .allCandidatesFailed,
            .verificationFailed,
            .backendUnavailable,
            .quotaExceeded,
            .permissionDenied,
            .timeout,
            .cancelled,
            FailureReason(rawValue: "future-reason"),
        ]
        for reason in reasons {
            let failed = Acquisition(
                id: "ac",
                targetID: "tr",
                state: .failed,
                failureReason: reason
            )
            #expect(StatusMessage(acquisition: failed) == .acquisitionFailed(reason: reason))
            #expect(StatusMessage(failure: .acquisition(reason: reason, detail: "detail")) == .acquisitionFailed(reason: reason))
        }
        let cancelled = Acquisition(id: "ac", targetID: "tr", state: .cancelled)
        #expect(StatusMessage(acquisition: cancelled) == .cancelled, "a cancelled fetch is not a failure")
        let failedWithoutReason = Acquisition(id: "ac", targetID: "tr", state: .failed)
        #expect(StatusMessage(acquisition: failedWithoutReason) == .acquisitionFailed(reason: nil))

        #expect(StatusMessage(failure: .playback(.unreachable)) == .playbackFailed)
        #expect(StatusMessage(failure: .playback(.unauthorized)) == .playbackFailed)
        #expect(StatusMessage(failure: .playback(.offline)) == .playbackFailed)
    }

    /// Checks every error case maps to its status message.
    @Test func errorMapping() {
        let details = CertificateDetails(
            name: "cert",
            validFrom: Date(timeIntervalSince1970: 0),
            validUntil: Date(timeIntervalSince1970: 1),
            fingerprintSHA256: "aa",
            publicKeySHA256: "bb"
        )
        let cases: [(HSError, StatusMessage)] = [
            (.offline, .offline),
            (.unreachable, .unreachable),
            (.untrustedCertificate(details, changed: false), .untrustedCertificate),
            (.untrustedCertificate(details, changed: true), .certificateChanged),
            (.localNetworkDenied, .localNetworkDenied),
            (.unauthorized, .unauthorized),
            (.forbidden(reason: "quota-exceeded"), .forbidden(reason: "quota-exceeded")),
            (.notFound, .server),
            (.rateLimited(after: 30), .rateLimited(after: 30)),
            (.conflict(detail: "c"), .server),
            (.invalid(detail: "d"), .server),
            (.unavailable(after: 5), .server),
            (.server(status: 500), .server),
            (.notHearthsound, .notHearthsound),
            (.serverTooOld("0.7.1"), .serverTooOld("0.7.1")),
            (.decoding, .server),
            (.sourceReplaced, .server),
            (.cancelled, .server),
        ]
        for (error, expected) in cases {
            #expect(StatusMessage(error: error) == expected, "\(error)")
        }
    }
}
