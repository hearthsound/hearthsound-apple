// SPDX-License-Identifier: MPL-2.0
// ServicesPreviews: the connected services list and the service page in each of their states.
import Foundation
import HSModel
import HSScreens
import HSTestSupport
import SwiftUI
@testable import HSUI

/// A JSON value decoded from a literal for the previews.
///
/// - Parameter text: The JSON text.
/// - Returns: The decoded value.
private func previewJSON(_ text: String) -> JSONValue {
    (try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))) ?? .null
}

/// Sample services for the previews of the connected services screens.
enum SampleServices {
    /// The form of the fixture service: one required token.
    static let tokenForm = ServiceForm(
        schema: previewJSON("""
        {"type":"object","properties":{"token":{"type":"string","writeOnly":true,\
        "title":"Token","description":"Your user token, from https://listenbrainz.org/settings/."}},\
        "required":["token"]}
        """),
        uiSchema: previewJSON("""
        {"type":"VerticalLayout","elements":[{"type":"Control","scope":"#/properties/token"}]}
        """ )
    )

    /// A form with every kind of field and a group.
    static let everyKindForm = ServiceForm(
        schema: previewJSON("""
        {"type":"object","properties":{\
        "host":{"type":"string","title":"Host","description":"The server's host."},\
        "secret":{"type":"string","writeOnly":true,"title":"Secret"},\
        "homepage":{"type":"string","format":"uri","title":"Home Page"},\
        "mode":{"type":"string","enum":["fast","slow"],"title":"Mode"},\
        "port":{"type":"integer","minimum":1,"maximum":65535,"title":"Port"},\
        "ratio":{"type":"number","title":"Ratio"},\
        "enabled":{"type":"boolean","title":"Enabled"},\
        "tags":{"type":"array","items":{"type":"string"},"title":"Tags"},\
        "blob":{"type":"object","title":"Blob"}},\
        "required":["host","enabled"]}
        """),
        uiSchema: previewJSON("""
        {"type":"VerticalLayout","elements":[\
        {"type":"Group","label":"Account","elements":[\
        {"type":"Label","text":"Fill in the account."},\
        {"type":"Control","scope":"#/properties/host"},\
        {"type":"Control","scope":"#/properties/secret"},\
        {"type":"Control","scope":"#/properties/homepage"},\
        {"type":"Control","scope":"#/properties/mode"},\
        {"type":"Control","scope":"#/properties/port"},\
        {"type":"Control","scope":"#/properties/ratio"},\
        {"type":"Control","scope":"#/properties/enabled"},\
        {"type":"Control","scope":"#/properties/tags"},\
        {"type":"Control","scope":"#/properties/blob"}]}]}
        """)
    )

    /// An hourly schedule with an hour-precision time.
    static let hourly = PlaylistSchedule(
        frequency: .hourly,
        hour: 4,
        minute: 0,
        allowed: ScheduleFrequency.allCases,
        picksMinute: false
    )

    /// A daily schedule with an hour-precision time.
    static let daily = PlaylistSchedule(
        frequency: .daily,
        hour: 4,
        minute: 0,
        allowed: ScheduleFrequency.allCases,
        picksMinute: false
    )

    /// A weekly schedule at a minute the listener picks.
    static let weekly = PlaylistSchedule(
        frequency: .weekly,
        hour: 23,
        minute: 59,
        allowed: ScheduleFrequency.allCases,
        picksMinute: true
    )

    /// A linked service with a form and a schedule.
    static let linked = ConnectedService(
        slug: "fixdisc",
        name: "Scrobble fixture",
        layers: ["discovery", "scrobble"],
        linksInBrowser: false,
        form: tokenForm,
        isLinked: true,
        accountName: "fixture-user",
        config: ["token": .string("[sealed]")],
        schedule: daily
    )

    /// A service that has not been linked yet.
    static let unlinked = ConnectedService(
        slug: "listenbrainz",
        name: "ListenBrainz",
        layers: ["scrobble"],
        linksInBrowser: false,
        form: tokenForm,
        isLinked: false
    )

    /// A service that links through its own site.
    static let browser = ConnectedService(
        slug: "lastfm",
        name: "Last.fm",
        layers: ["scrobble"],
        linksInBrowser: true,
        form: nil,
        isLinked: false
    )

    /// A service linked through its own site.
    static let browserLinked = ConnectedService(
        slug: "lastfm",
        name: "Last.fm",
        layers: ["scrobble"],
        linksInBrowser: true,
        form: nil,
        isLinked: true,
        accountName: "browser-user"
    )

    /// A service whose plays could not be delivered.
    static let failing = ConnectedService(
        slug: "fixfail",
        name: "Snapshot Fixture",
        layers: ["scrobble"],
        linksInBrowser: false,
        form: tokenForm,
        isLinked: true,
        accountName: "fixture-user",
        config: ["token": .string("[sealed]")],
        waitingPlays: 2,
        failedPlays: 3,
        lastError: "The service refused the plays.",
        schedule: nil
    )
}

/// The states of the Connected Services list.
enum ServicesScene: String, PreviewScene {
    /// Reading the list for the first time.
    case loading = "Loading"
    /// The server offers no service.
    case empty = "Empty"
    /// The list with linked, failing and unlinked services.
    case filled = "Filled"
    /// Reading the list failed.
    case failed = "Failed"

    /// The list's phase.
    var phase: ServicesModel.Phase {
        switch self {
        case .loading:
            return .loading
        case .failed:
            return .failed(.server(status: 500))
        case .empty, .filled:
            return .loaded
        }
    }

    /// The services to list.
    var services: [ConnectedService] {
        guard self == .filled else { return [] }
        return [SampleServices.linked, SampleServices.failing, SampleServices.unlinked, SampleServices.browser]
    }
}

#Preview("Connected Services", arguments: ServicesScene.allCases) { scene in
    NavigationStack {
        ServicesView(
            phase: scene.phase,
            services: scene.services,
            loadFailure: nil,
            onRefresh: {},
            destination: { _ in EmptyView() }
        )
    }
    .appStyle()
}

/// The states of the service page.
enum ServiceScene: String, PreviewScene {
    /// A service that has no token yet.
    case token = "Token"
    /// A linked service with its token saved.
    case connected = "Connected"
    /// The server refused the token that was typed.
    case refused = "Refused"
    /// A service that links through its own site.
    case browser = "Browser"
    /// A service linked through its own site.
    case browserConnected = "Browser Connected"
    /// A linked service with plays that wait and failed.
    case deliveryError = "Delivery Error"
    /// A linked service whose plays wait because it did not answer.
    case notAnswering = "Not Answering"
    /// An hourly schedule.
    case hourly = "Hourly"
    /// A daily schedule where the hour is picked and the minute is drawn by the server.
    case hourSchedule = "Hour Schedule"
    /// A weekly schedule where hour and minute are picked.
    case minuteSchedule = "Minute Schedule"
    /// A form with every kind of field.
    case everyFieldKind = "Every Field Kind"

    /// The service the page shows.
    var service: ConnectedService {
        switch self {
        case .token:
            return SampleServices.unlinked
        case .connected, .refused:
            return SampleServices.linked
        case .browser:
            return SampleServices.browser
        case .browserConnected:
            return SampleServices.browserLinked
        case .deliveryError:
            return SampleServices.failing
        case .notAnswering:
            return ConnectedService(
                slug: "unavailable",
                name: "Snapshot Fixture",
                layers: ["scrobble"],
                linksInBrowser: false,
                form: SampleServices.tokenForm,
                isLinked: true,
                accountName: "fixture-user",
                config: ["token": .string("[sealed]")],
                waitingPlays: 17,
                failedPlays: 14,
                lastError: "unavailable"
            )
        case .hourly:
            return SampleServices.linked.withSchedule(SampleServices.hourly)
        case .hourSchedule:
            return SampleServices.linked
        case .minuteSchedule:
            return SampleServices.linked.withSchedule(SampleServices.weekly)
        case .everyFieldKind:
            return ConnectedService(
                slug: "every",
                name: "Every Kind Fixture",
                layers: ["scrobble"],
                linksInBrowser: false,
                form: SampleServices.everyKindForm,
                isLinked: true,
                accountName: "fixture-user",
                config: [
                    "host": .string("music.example.com"),
                    "secret": .string("[sealed]"),
                    "homepage": .string("https://music.example.com"),
                    "mode": .string("fast"),
                    "port": .number(8080),
                    "enabled": .bool(true),
                ]
            )
        }
    }

    /// Why saving failed, when it did.
    var saveFailure: HSError? {
        self == .refused
            ? .invalid(detail: "The service did not accept the credentials. Check the token and try again.")
            : nil
    }
}

/// The service page over a draft of its own, as the screen holds it.
private struct ServicePagePreview<Content: View>: View {
    let scene: ServiceScene
    @ViewBuilder let content: (ServiceScene, Binding<ServiceDraft?>) -> Content
    @State private var draft: ServiceDraft?

    /// The page with its draft.
    var body: some View {
        let service = scene.service
        content(scene, $draft)
            .task(id: service.isLinked) {
                draft = service.form.map { form in
                    ServiceDraft(form: form, config: service.config, isLinked: service.isLinked)
                }
            }
    }
}

#Preview("Service Page", arguments: ServiceScene.allCases) { scene in
    NavigationStack {
        ServicePagePreview(scene: scene) { scene, draft in
            ServiceView(
                service: scene.service,
                draft: draft,
                saveFailure: scene.saveFailure,
                scheduleFailure: nil,
                disconnectFailure: nil,
                isSaving: false,
                isDisconnecting: false,
                isOffline: false,
                onSave: {},
                onOpenBrowser: {},
                onSetSchedule: { _, _, _ in },
                onDisconnect: {}
            )
        }
    }
    .appStyle()
}
