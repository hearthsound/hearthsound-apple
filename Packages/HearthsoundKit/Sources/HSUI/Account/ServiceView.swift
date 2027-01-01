// SPDX-License-Identifier: MPL-2.0
// ServiceView: the page of one connected service, its form, playlist schedule and disconnect.
import Foundation
import HSDesign
import HSModel
import HSScreens
import SwiftUI

/// The page of one connected service: its status, its linking form, its playlist schedule and Disconnect.
///
/// Takes plain values and a draft binding so every state can be previewed and tested without a session.
struct ServiceView: View {
    /// The service as the list holds it.
    let service: ConnectedService
    /// The form being edited, when the service has a usable form.
    @Binding var draft: ServiceDraft?
    /// Why the last save failed, shown below the fields.
    let saveFailure: HSError?
    /// Why the last schedule change failed, shown below the schedule.
    let scheduleFailure: HSError?
    /// Why the last disconnect failed, shown below the list.
    let disconnectFailure: HSError?
    /// Whether a save is running.
    let isSaving: Bool
    /// Whether a disconnect is running.
    let isDisconnecting: Bool
    /// Whether the device has no network connection.
    let isOffline: Bool
    /// Saves the form's configuration.
    let onSave: () -> Void
    /// Opens the web client's services page to connect in the browser.
    let onOpenBrowser: () -> Void
    /// Changes the playlist schedule.
    let onSetSchedule: (ScheduleFrequency, Int, Int) -> Void
    /// Disconnects the account from the service.
    let onDisconnect: () -> Void

    @State private var confirmingDisconnect = false

    /// The page.
    var body: some View {
        List {
            statusSection
            if let draft {
                formSections(draft)
                if let saveFailure {
                    Section {
                        Text(serviceFailureText(saveFailure))
                            .foregroundStyle(.red)
                            .accessibilityIdentifier("service.saveFailure")
                    }
                }
            }
            if showsBrowserSection {
                browserSection
            }
            if let schedule = service.schedule {
                scheduleSection(schedule)
                if let scheduleFailure {
                    Section {
                        Text(serviceFailureText(scheduleFailure))
                            .foregroundStyle(.red)
                            .accessibilityIdentifier("service.scheduleFailure")
                    }
                }
            }
            if let disconnectFailure {
                Section {
                    Text(serviceFailureText(disconnectFailure))
                        .foregroundStyle(.red)
                        .accessibilityIdentifier("service.disconnectFailure")
                }
            }
        }
        .formActions {
            actions
        }
        .navigationTitle(Text(verbatim: service.name))
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog(
            Text(verbatim: String(
                format: String(localized: "Disconnect %@?", bundle: #bundle),
                service.name
            )),
            isPresented: $confirmingDisconnect,
            titleVisibility: .visible
        ) {
            Button(role: .destructive) {
                onDisconnect()
            } label: {
                Text("Disconnect", bundle: #bundle)
            }
            .accessibilityIdentifier("service.confirmDisconnect")
            Button(role: .cancel) {
            } label: {
                Text("Cancel", bundle: #bundle)
            }
        } message: {
            Text(verbatim: String(
                format: String(
                    localized: "Your account is unlinked from %@ and plays that wait for delivery are discarded.",
                    bundle: #bundle
                ),
                service.name
            ))
        }
    }

    /// The connection state, the linked account, the plays that wait or failed and the last error.
    private var statusSection: some View {
        Section {
            LabeledContent {
                Text(service.isLinked ? "Connected" : "Not Connected", bundle: #bundle)
            } label: {
                Text("Status", bundle: #bundle)
            }
            .accessibilityIdentifier("service.status")
            if service.isLinked, let account = service.accountName, !account.isEmpty {
                Text(verbatim: String(
                    format: String(localized: "Connected as %@", bundle: #bundle),
                    account
                ))
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("service.account")
            }
            if service.waitingPlays > 0 {
                Text(verbatim: String(localized: "\(service.waitingPlays) plays waiting", bundle: #bundle))
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("service.waiting")
            }
            if service.failedPlays > 0 {
                Text(verbatim: String(
                    localized: "\(service.failedPlays) plays could not be delivered",
                    bundle: #bundle
                ))
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("service.failed")
            }
            if let problem = DeliveryProblem(service.lastError) {
                Text(verbatim: deliveryProblemText(
                    problem,
                    service: service.name,
                    isWaiting: service.waitingPlays > 0
                ))
                .foregroundStyle(.red)
                .accessibilityIdentifier("service.lastError")
            }
        }
    }

    /// The sections of the linking form with the listener's edits.
    ///
    /// - Parameter draft: The form being edited.
    /// - Returns: The sections of the list.
    @ViewBuilder
    private func formSections(_ draft: ServiceDraft) -> some View {
        ForEach(Array(draft.form.groups.enumerated()), id: \.offset) { _, group in
            Section {
                ForEach(Array(group.items.enumerated()), id: \.offset) { _, item in
                    switch item {
                    case .label(let text):
                        Text(verbatim: text)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    case .field(let field):
                        fieldRow(field, draft: draft)
                    }
                }
            } header: {
                if let label = group.label, !label.isEmpty {
                    Text(verbatim: label)
                }
            }
        }
    }

    /// One field of the form: the control its kind calls for, its description and an unsupported note.
    ///
    /// Text, secret, number and list fields show their label above the control, because a control that
    /// holds a value or the "Saved" prompt does not show its placeholder. A switch and a picker show it
    /// inline.
    ///
    /// - Parameters:
    ///   - field: The field to show.
    ///   - draft: The form being edited, read for the field's value.
    /// - Returns: The row.
    @ViewBuilder
    private func fieldRow(_ field: ServiceForm.Field, draft: ServiceDraft) -> some View {
        let state = draft
        switch field.kind {
        case .text:
            labeled(field) {
                TextField(text: textBinding(field)) {
                    Text(verbatim: field.label)
                }
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .accessibilityIdentifier("service.field.\(field.key)")
            }
        case .url:
            labeled(field) {
                TextField(text: textBinding(field)) {
                    Text(verbatim: field.label)
                }
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .accessibilityIdentifier("service.field.\(field.key)")
            }
        case .secret:
            labeled(field) {
                SecureField(
                    text: textBinding(field),
                    prompt: state.hasStoredValue(field) ? Text("Saved", bundle: #bundle) : nil
                ) {
                    Text(verbatim: field.label)
                }
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .accessibilityIdentifier("service.field.\(field.key)")
            }
        case .enumeration(let options):
            Picker(field.label, selection: choiceBinding(field)) {
                Text("Not Set", bundle: #bundle).tag(JSONValue?.none)
                ForEach(Array(listedChoices(options, stored: state.choice(for: field)).enumerated()), id: \.offset) { _, option in
                    Text(verbatim: option.text ?? "").tag(JSONValue?.some(option))
                }
            }
            .disabled(isSaving)
            .accessibilityIdentifier("service.field.\(field.key)")
        case .integer, .number:
            labeled(field) {
                TextField(text: textBinding(field)) {
                    Text(verbatim: field.label)
                }
                .keyboardType(.numbersAndPunctuation)
                .accessibilityIdentifier("service.field.\(field.key)")
            }
        case .toggle:
            Toggle(isOn: flagBinding(field)) {
                Text(verbatim: field.label)
            }
            .disabled(isSaving)
            .accessibilityIdentifier("service.field.\(field.key)")
        case .stringList:
            labeled(field) {
                TextField(text: textBinding(field), axis: .vertical) {
                    Text(verbatim: field.label)
                }
                .lineLimit(3...8)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .accessibilityIdentifier("service.field.\(field.key)")
            }
        case .unsupported:
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: field.label)
                Text("Change this in the web client.", bundle: #bundle)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        if let description = field.description, !description.isEmpty {
            Text(linkified(description))
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    /// A field with its label above its control, disabled while a save runs.
    ///
    /// - Parameters:
    ///   - field: The field, for its label.
    ///   - control: Draws the control.
    /// - Returns: The labelled control.
    private func labeled<Control: View>(
        _ field: ServiceForm.Field,
        @ViewBuilder control: () -> Control
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: field.label)
                .font(.footnote)
                .foregroundStyle(.secondary)
            control()
        }
        .disabled(isSaving)
    }

    /// The choices of a list field, with a stored value the schema no longer lists first.
    ///
    /// - Parameters:
    ///   - options: The values the schema allows.
    ///   - stored: The stored choice, when there is one.
    /// - Returns: The choices to show.
    private func listedChoices(_ options: [JSONValue], stored: JSONValue?) -> [JSONValue] {
        guard let stored, !options.contains(stored) else { return options }
        return [stored] + options
    }

    /// Whether the web client section shows: a service that links there and is not linked, or one
    /// whose form cannot be shown.
    private var showsBrowserSection: Bool {
        if service.linksInBrowser {
            return !service.isLinked
        }
        return service.form == nil
    }

    /// The note and the button for a service that links in the web client, or has no usable form.
    @ViewBuilder
    private var browserSection: some View {
        Section {
            if service.linksInBrowser, !service.isLinked {
                Text(verbatim: String(
                    format: String(
                        localized: "Sign in to the web client, connect %@ there, then close the page.",
                        bundle: #bundle
                    ),
                    service.name
                ))
            } else {
                Text("Change this in the web client.", bundle: #bundle)
            }
            Button {
                onOpenBrowser()
            } label: {
                Text("Connect in Browser", bundle: #bundle)
            }
            .accessibilityIdentifier("service.connectInBrowser")
        }
    }

    /// The Playlist Updates section: the frequency, and the time when the frequency is not hourly.
    ///
    /// - Parameter schedule: The schedule shown.
    /// - Returns: The section.
    @ViewBuilder
    private func scheduleSection(_ schedule: PlaylistSchedule) -> some View {
        Section {
            Picker(selection: frequencyBinding(schedule)) {
                ForEach(schedule.allowed, id: \.self) { frequency in
                    Text(frequencyText(frequency), bundle: #bundle).tag(frequency)
                }
            } label: {
                Text("Frequency", bundle: #bundle)
            }
            .accessibilityIdentifier("service.frequency")
            if schedule.frequency != .hourly {
                if schedule.picksMinute {
                    DatePicker(selection: timeBinding(schedule), displayedComponents: .hourAndMinute) {
                        Text("Time", bundle: #bundle)
                    }
                    .accessibilityIdentifier("service.time")
                } else {
                    Picker(selection: hourBinding(schedule)) {
                        ForEach(0..<24, id: \.self) { hour in
                            Text(verbatim: hourText(hour)).tag(hour)
                        }
                    } label: {
                        Text("Hour", bundle: #bundle)
                    }
                    .accessibilityIdentifier("service.hour")
                }
            }
        } header: {
            Text("Playlist Updates", bundle: #bundle)
        } footer: {
            if schedule.frequency != .hourly {
                VStack(alignment: .leading, spacing: 4) {
                    if !schedule.picksMinute {
                        Text("Runs at a random minute within this hour.", bundle: #bundle)
                    }
                    Text("Times are in the server's time zone.", bundle: #bundle)
                }
            }
        }
    }

    /// The bottom actions: Connect or Save for a usable form, and Disconnect for a linked service.
    @ViewBuilder
    private var actions: some View {
        if draft != nil {
            AccentButton(
                Text(service.isLinked ? "Save" : "Connect", bundle: #bundle),
                isBusy: isSaving
            ) {
                onSave()
            }
            .primaryPill()
            .disabled(!(draft?.canSave ?? false) || isSaving || isOffline)
            .accessibilityIdentifier("service.save")
        }
        if service.isLinked {
            Button(role: .destructive) {
                confirmingDisconnect = true
            } label: {
                BusyLabel(isBusy: isDisconnecting) {
                    Text("Disconnect", bundle: #bundle)
                }
            }
            .secondaryPill()
            .tint(.red)
            .disabled(isDisconnecting || isOffline)
            .accessibilityLabel(Text("Disconnect", bundle: #bundle))
            .accessibilityValue(isDisconnecting ? Text("In progress", bundle: #bundle) : Text(verbatim: ""))
            .accessibilityIdentifier("service.disconnect")
        }
    }

    /// The binding of a text, URL, secret, number or line-list field.
    ///
    /// - Parameter field: The field.
    /// - Returns: The binding into the draft.
    private func textBinding(_ field: ServiceForm.Field) -> Binding<String> {
        Binding(
            get: { draft?.text(for: field) ?? "" },
            set: { draft?.setText($0, for: field) }
        )
    }

    /// The binding of a toggle field.
    ///
    /// - Parameter field: The field.
    /// - Returns: The binding into the draft.
    private func flagBinding(_ field: ServiceForm.Field) -> Binding<Bool> {
        Binding(
            get: { draft?.flag(for: field) ?? false },
            set: { draft?.setFlag($0, for: field) }
        )
    }

    /// The binding of a list field.
    ///
    /// - Parameter field: The field.
    /// - Returns: The binding into the draft.
    private func choiceBinding(_ field: ServiceForm.Field) -> Binding<JSONValue?> {
        Binding(
            get: { draft?.choice(for: field) },
            set: { draft?.setChoice($0, for: field) }
        )
    }

    /// The binding of the frequency picker; a new frequency keeps the hour and minute shown.
    ///
    /// - Parameter schedule: The schedule shown.
    /// - Returns: The binding to the schedule's frequency.
    private func frequencyBinding(_ schedule: PlaylistSchedule) -> Binding<ScheduleFrequency> {
        Binding(
            get: { schedule.frequency },
            set: { frequency in
                onSetSchedule(frequency, schedule.hour, schedule.minute)
            }
        )
    }

    /// The binding of the hour picker of an hour-precision service.
    ///
    /// - Parameter schedule: The schedule shown.
    /// - Returns: The binding to the schedule's hour.
    private func hourBinding(_ schedule: PlaylistSchedule) -> Binding<Int> {
        Binding(
            get: { schedule.hour },
            set: { hour in
                onSetSchedule(schedule.frequency, hour, schedule.minute)
            }
        )
    }

    /// The binding of the time picker of a minute-precision service.
    ///
    /// - Parameter schedule: The schedule shown.
    /// - Returns: The binding to the schedule's hour and minute as a date today.
    private func timeBinding(_ schedule: PlaylistSchedule) -> Binding<Date> {
        Binding(
            get: {
                Calendar.current.date(bySettingHour: schedule.hour, minute: schedule.minute, second: 0, of: Date())
                    ?? Date()
            },
            set: { date in
                let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
                onSetSchedule(schedule.frequency, parts.hour ?? schedule.hour, parts.minute ?? schedule.minute)
            }
        )
    }

    /// The name of a frequency in words.
    ///
    /// - Parameter frequency: The frequency.
    /// - Returns: The localized name.
    private func frequencyText(_ frequency: ScheduleFrequency) -> LocalizedStringKey {
        switch frequency {
        case .hourly: "Hourly"
        case .daily: "Daily"
        case .weekly: "Weekly, on Mondays"
        case .monthly: "Monthly, on the 1st"
        case .yearly: "Yearly, on January 1"
        }
    }

    /// The hour of the day in the phone's 12 or 24 hour style.
    ///
    /// - Parameter hour: The hour, 0 to 23.
    /// - Returns: The formatted hour.
    private func hourText(_ hour: Int) -> String {
        let date = Calendar.current.date(bySettingHour: hour, minute: 0, second: 0, of: Date()) ?? Date()
        return date.formatted(date: .omitted, time: .shortened)
    }

    /// Makes the web addresses in a text tappable.
    ///
    /// - Parameter text: The text, such as a field's description.
    /// - Returns: The text with every web address as a link.
    private func linkified(_ text: String) -> AttributedString {
        var result = AttributedString(text)
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else {
            return result
        }
        let full = NSRange(location: 0, length: (text as NSString).length)
        for match in detector.matches(in: text, range: full) {
            guard let url = match.url,
                  let range = Range(match.range, in: text),
                  let attributedRange = Range<AttributedString.Index>(range, in: result)
            else {
                continue
            }
            result[attributedRange].link = url
        }
        return result
    }
}

/// The service page inside Settings, driving the session's services model.
struct ServiceScreen: View {
    /// The service's instance slug.
    let slug: String
    /// The signed-in session.
    let session: SessionModel

    @Environment(\.dismiss) private var dismiss
    @State private var draft: ServiceDraft?
    @State private var resetCount = 0
    @State private var isSaving = false
    @State private var saveFailure: HSError?
    @State private var isDisconnecting = false
    @State private var disconnectFailure: HSError?
    @State private var browserPage: BrowserPage?

    /// The service as the list holds it.
    private var service: ConnectedService? {
        session.services.services.first { $0.slug == slug }
    }

    /// The page.
    var body: some View {
        Group {
            if let service {
                ServiceView(
                    service: service,
                    draft: $draft,
                    saveFailure: saveFailure,
                    scheduleFailure: session.services.scheduleFailure(slug: slug),
                    disconnectFailure: disconnectFailure,
                    isSaving: isSaving,
                    isDisconnecting: isDisconnecting,
                    isOffline: session.connectionStatus == .offline,
                    onSave: {
                        Task { await save() }
                    },
                    onOpenBrowser: {
                        openBrowser()
                    },
                    onSetSchedule: { frequency, hour, minute in
                        session.services.setSchedule(
                            slug: slug,
                            frequency: frequency,
                            hour: hour,
                            minute: minute
                        )
                    },
                    onDisconnect: {
                        Task { await disconnect() }
                    }
                )
                .task(id: "\(slug)|\(service.isLinked)|\(service.linksInBrowser)|\(service.form == nil)|\(resetCount)") {
                    draft = service.form.map { form in
                        ServiceDraft(form: form, config: service.config, isLinked: service.isLinked)
                    }
                }
                .onChange(of: draft) { _, _ in
                    saveFailure = nil
                }
            } else {
                ProgressView()
            }
        }
        .onChange(of: service == nil) { _, gone in
            if gone {
                goBack()
            }
        }
        .onChange(of: session.services.scheduleFailure(slug: slug) == .notFound) { _, refused in
            if refused {
                goBack()
            }
        }
        .onDisappear {
            session.services.clearScheduleFailure(slug: slug)
        }
        .sheet(item: $browserPage, onDismiss: {
            Task { await session.services.load() }
        }) { page in
            SafariView(url: page.url)
                .ignoresSafeArea()
        }
    }

    /// Saves the form's configuration and starts the form again from the answer.
    private func save() async {
        guard let draft, !isSaving else { return }
        isSaving = true
        saveFailure = nil
        disconnectFailure = nil
        let result = await session.services.save(slug: slug, config: draft.config)
        isSaving = false
        switch result {
        case .success:
            resetCount += 1
        case .failure(let error):
            if error == .notFound {
                goBack()
            } else {
                saveFailure = error
            }
        }
    }

    /// Disconnects the account from the service, starting the form again once it is unlinked.
    private func disconnect() async {
        guard !isDisconnecting else { return }
        isDisconnecting = true
        saveFailure = nil
        disconnectFailure = nil
        let error = await session.services.disconnect(slug: slug)
        isDisconnecting = false
        if let error {
            disconnectFailure = error
        } else {
            resetCount += 1
        }
    }

    /// Opens the web client's services page, with the address's path prefix.
    private func openBrowser() {
        browserPage = BrowserPage(url: session.account.address.appendingPathComponent("account/services"))
    }

    /// Goes back to the list, which reloads because the service is gone.
    private func goBack() {
        dismiss()
        Task { await session.services.load() }
    }
}

/// One presented browser page: its address and the id that presents it.
private struct BrowserPage: Identifiable {
    /// The page's identity.
    let id = UUID()
    /// The address to open.
    let url: URL
}
