// SPDX-License-Identifier: MPL-2.0
// CarPlayController: owns the CarPlay tabs, list screens, Now Playing and row actions.
#if os(iOS)
import CarPlay
import Foundation
import HSCarModel
import HSModel
import HSPlayback
import HSScreens
import HSStore
import Observation
import UIKit

/// Owns the CarPlay interface for one connected car.
///
/// The root tabs stay installed for the whole connection. A signed-in session
/// binds Home and Library to live screens; signed-out, failed and update states
/// show a placeholder. Pushed lists, Now Playing and Up Next follow the car's
/// five-template limit.
@MainActor
public final class CarPlayController: NSObject {
    private let model: AppModel
    private let interface: CPInterfaceController
    private var isStarted = false

    private var homeTemplate = CPListTemplate(title: "", sections: [])
    private var libraryTemplate = CPListTemplate(title: "", sections: [])
    private var rootTabBar: CPTabBarTemplate?
    private var placeholderContent: CarContent?

    private var currentSession: SessionModel?
    private var shownSessionID: ObjectIdentifier?
    private var observedSession: SessionModel?
    private var stateTask: Task<Void, Never>?
    private var sessionFlagsTask: Task<Void, Never>?
    private var nowPlayingTask: Task<Void, Never>?
    private var configuration: CPSessionConfiguration?

    private var entries: [ObjectIdentifier: ScreenEntry] = [:]
    private var shuffleButton: CPNowPlayingShuffleButton?
    private var repeatButton: CPNowPlayingRepeatButton?

    /// A CarPlay list screen bound to its model.
    private final class ScreenEntry {
        let model: CarScreenModel
        let template: CPListTemplate
        let isRootTab: Bool
        var content: CarContent?
        var items: [String: CPListItem] = [:]
        var rowArtwork: [String: String] = [:]
        var observation: Task<Void, Never>?
        var artworkTask: Task<Void, Never>?

        /// Creates an entry.
        init(model: CarScreenModel, template: CPListTemplate, isRootTab: Bool) {
            self.model = model
            self.template = template
            self.isRootTab = isRootTab
        }
    }

    /// The app-level state the controller reacts to.
    private enum AppStateKey: Equatable, Sendable {
        case launching
        case signedOut
        case failed
        case signedIn(ObjectIdentifier)

        /// Reads the key of one app state.
        @MainActor
        init(_ state: AppModel.State) {
            switch state {
            case .launching:
                self = .launching
            case .signedOut:
                self = .signedOut
            case .failed:
                self = .failed
            case .signedIn(let session):
                self = .signedIn(ObjectIdentifier(session))
            }
        }
    }

    /// The session-level flags the controller reacts to.
    private struct SessionFlags: Equatable, Sendable {
        var reauthenticating: Bool
        var requiresUpdate: Bool
        var signingOut: Bool

        /// Reads the flags of one session.
        @MainActor
        init(session: SessionModel) {
            reauthenticating = session.reauthentication != nil
            requiresUpdate = session.requiresUpdate
            signingOut = session.isSigningOut
        }
    }

    /// The Now Playing flags the controller reacts to.
    private struct NowPlayingFlags: Equatable, Sendable {
        var isShuffled: Bool
        var repeatMode: RepeatMode

        /// Reads the flags of one playback controller.
        @MainActor
        init(playback: PlaybackController) {
            isShuffled = playback.isShuffled
            repeatMode = playback.repeatMode
        }
    }

    /// Creates a CarPlay controller.
    ///
    /// - Parameters:
    ///   - model: The app model.
    ///   - interface: The interface controller handed to the scene delegate.
    public init(model: AppModel, interface: CPInterfaceController) {
        self.model = model
        self.interface = interface
    }

    /// Sets the root tabs and starts following the app model. Call inside the
    /// scene delegate's connect callback.
    public func start() {
        guard !isStarted else { return }
        isStarted = true
        interface.delegate = self
        configureNowPlaying()
        configuration = CPSessionConfiguration(delegate: self)
        installRootTabBar()
        apply(stateKey: AppStateKey(model.state))
        stateTask = Task { [weak self] in
            guard let self else { return }
            let changes = Observations { AppStateKey(self.model.state) }
            for await key in changes {
                if Task.isCancelled { return }
                self.apply(stateKey: key)
            }
        }
    }

    /// Stops following the app and releases the screens. The car already
    /// cleared the interface.
    public func stop() {
        guard isStarted else { return }
        isStarted = false
        stateTask?.cancel()
        stateTask = nil
        stopObservingSession()
        teardownSession()
        configuration?.delegate = nil
        configuration = nil
        let nowPlaying = CPNowPlayingTemplate.shared
        nowPlaying.remove(self)
        nowPlaying.isUpNextButtonEnabled = false
        nowPlaying.updateNowPlayingButtons([])
        shuffleButton = nil
        repeatButton = nil
        interface.delegate = nil
    }

    // MARK: - App and session states

    /// Applies the app-level state.
    private func apply(stateKey: AppStateKey) {
        switch stateKey {
        case .launching:
            stopObservingSession()
            showPlaceholder(.loading)
        case .signedOut:
            stopObservingSession()
            showPlaceholder(.empty(.notSignedIn))
        case .failed:
            stopObservingSession()
            showPlaceholder(.empty(.couldNotReadSavedAccount))
        case .signedIn:
            guard case .signedIn(let session) = model.state else { return }
            observeSessionIfNeeded(session)
            apply(sessionFlags: SessionFlags(session: session), on: session)
        }
    }

    /// Shows a placeholder on both root tabs.
    private func showPlaceholder(_ content: CarContent) {
        if currentSession == nil, placeholderContent == content {
            return
        }
        teardownSession()
        placeholderContent = content
        installRootTabBar()
        renderPlaceholder(content, on: homeTemplate)
        renderPlaceholder(content, on: libraryTemplate)
    }

    /// Binds the root tabs to a signed-in session's screens.
    private func bind(_ session: SessionModel) {
        if currentSession === session, placeholderContent == nil {
            return
        }
        teardownSession()
        placeholderContent = nil
        currentSession = session
        shownSessionID = ObjectIdentifier(session)
        installRootTabBar()
        attach(
            CarScreenModel(route: .home, session: session, limits: limitsReader),
            to: homeTemplate,
            isRootTab: true
        )
        attach(
            CarScreenModel(route: .library, session: session, limits: limitsReader),
            to: libraryTemplate,
            isRootTab: true
        )
        observeNowPlayingControls(session)
        updateNowPlayingButtons()
    }

    /// Tears down the screens and per-session playback observations, keeping
    /// the session flags observation for rebinding after re-authentication.
    private func teardownSession() {
        for entry in entries.values {
            entry.model.stop()
            entry.observation?.cancel()
            entry.artworkTask?.cancel()
        }
        entries.removeAll()
        nowPlayingTask?.cancel()
        nowPlayingTask = nil
        currentSession = nil
        shownSessionID = nil
    }

    /// Replaces the root template with fresh tabs, returning to the root.
    private func installRootTabBar() {
        let home = CPListTemplate(title: CarText.home.text, sections: [])
        let library = CPListTemplate(title: CarText.library.text, sections: [])
        home.tabImage = UIImage(systemName: "house.fill")
        library.tabImage = UIImage(systemName: "square.stack.fill")
        home.tabTitle = CarText.home.text
        library.tabTitle = CarText.library.text
        homeTemplate = home
        libraryTemplate = library
        let bar = CPTabBarTemplate(templates: [home, library])
        rootTabBar = bar
        interface.setRootTemplate(bar, animated: false, completion: { _, _ in })
    }

    /// Follows the session's authentication and update flags.
    ///
    /// The observation lives while the app state holds this session, even
    /// while a placeholder replaces the screens during re-authentication.
    private func observeSessionIfNeeded(_ session: SessionModel) {
        if observedSession === session { return }
        stopObservingSession()
        observedSession = session
        sessionFlagsTask = Task { [weak self] in
            guard let self else { return }
            let changes = Observations { SessionFlags(session: session) }
            for await flags in changes {
                if Task.isCancelled { return }
                guard self.observedSession === session else { return }
                self.apply(sessionFlags: flags, on: session)
            }
        }
    }

    /// Stops watching the session flags.
    private func stopObservingSession() {
        sessionFlagsTask?.cancel()
        sessionFlagsTask = nil
        observedSession = nil
    }

    /// Applies the session's authentication and update flags.
    private func apply(sessionFlags: SessionFlags, on session: SessionModel) {
        if sessionFlags.requiresUpdate {
            showPlaceholder(.empty(.updateRequired))
        } else if sessionFlags.reauthenticating || sessionFlags.signingOut {
            showPlaceholder(.empty(.notSignedIn))
        } else if currentSession !== session {
            bind(session)
        }
    }

    // MARK: - Now Playing

    /// Configures the shared Now Playing template and its buttons.
    private func configureNowPlaying() {
        let nowPlaying = CPNowPlayingTemplate.shared
        nowPlaying.add(self)
        nowPlaying.isUpNextButtonEnabled = true
        nowPlaying.upNextTitle = CarText.upNext.text
        let shuffle = CPNowPlayingShuffleButton(handler: { [weak self] _ in
            guard let self, let session = self.currentSession else { return }
            session.playback.setShuffle(!session.playback.isShuffled)
            self.updateNowPlayingButtons()
        })
        let repeatChoice = CPNowPlayingRepeatButton(handler: { [weak self] _ in
            guard let self, let session = self.currentSession else { return }
            let next: RepeatMode
            switch session.playback.repeatMode {
            case .off: next = .all
            case .all: next = .one
            case .one: next = .off
            }
            session.playback.setRepeatMode(next)
            self.updateNowPlayingButtons()
        })
        shuffleButton = shuffle
        repeatButton = repeatChoice
        nowPlaying.updateNowPlayingButtons([shuffle, repeatChoice])
    }

    /// Follows the playback controller's shuffle and repeat choices.
    private func observeNowPlayingControls(_ session: SessionModel) {
        nowPlayingTask?.cancel()
        nowPlayingTask = Task { [weak self] in
            guard let self else { return }
            let changes = Observations { NowPlayingFlags(playback: session.playback) }
            for await _ in changes {
                if Task.isCancelled { return }
                guard self.currentSession === session else { return }
                self.updateNowPlayingButtons()
            }
        }
    }

    /// Reflects the playback controller's shuffle and repeat choices on the buttons.
    private func updateNowPlayingButtons() {
        guard let session = currentSession else {
            shuffleButton?.isSelected = false
            repeatButton?.isSelected = false
            return
        }
        shuffleButton?.isSelected = session.playback.isShuffled
        repeatButton?.isSelected = session.playback.repeatMode != .off
    }

    /// Shows the shared Now Playing template.
    private func showNowPlaying() {
        Task { @MainActor in
            await showNowPlayingNow()
        }
    }

    /// Pushes or pops to the shared Now Playing template, keeping room above it.
    private func showNowPlayingNow() async {
        let nowPlaying = CPNowPlayingTemplate.shared
        if let existing = interface.templates.first(where: { $0 === nowPlaying }) {
            await pop(to: existing)
            return
        }
        if interface.templates.count > 3, interface.templates.indices.contains(2) {
            await pop(to: interface.templates[2])
        }
        await push(nowPlaying)
    }

    /// Shows the Up Next list on top of Now Playing.
    private func showUpNext() {
        Task { @MainActor in
            let nowPlaying = CPNowPlayingTemplate.shared
            if interface.templates.count >= 5 {
                if interface.templates.indices.contains(2) {
                    await pop(to: interface.templates[2])
                }
                if !interface.templates.contains(where: { $0 === nowPlaying }) {
                    await showNowPlayingNow()
                }
            }
            if !interface.templates.contains(where: { $0 === nowPlaying }) {
                await showNowPlayingNow()
            }
            guard interface.templates.last === nowPlaying, interface.templates.count < 5 else { return }
            await pushQueueList()
        }
    }

    /// Creates and pushes the Up Next list.
    private func pushQueueList() async {
        guard let session = currentSession else { return }
        let model = CarScreenModel(route: .queue, session: session, limits: limitsReader)
        let template = CPListTemplate(title: model.title.text, sections: [])
        attach(model, to: template, isRootTab: false)
        await push(template)
    }

    // MARK: - Screens

    /// The car's current list limits.
    private var limitsReader: @MainActor () -> CarLimits {
        { [weak self] in
            self?.currentLimits() ?? CarLimits()
        }
    }

    /// Reads the car's list limits every time.
    private func currentLimits() -> CarLimits {
        CarLimits(
            maximumItemCount: Int(CPListTemplate.maximumItemCount),
            maximumSectionCount: Int(CPListTemplate.maximumSectionCount)
        )
    }

    /// Binds a screen model to a list template and starts rendering.
    private func attach(_ model: CarScreenModel, to template: CPListTemplate, isRootTab: Bool) {
        let entry = ScreenEntry(model: model, template: template, isRootTab: isRootTab)
        entries[ObjectIdentifier(template)] = entry
        render(model.content, for: entry)
        entry.observation = Task { [weak self, weak entry] in
            guard let self, let entry else { return }
            let changes = Observations { model.content }
            for await content in changes {
                if Task.isCancelled { return }
                guard self.entries[ObjectIdentifier(template)] === entry else { return }
                self.render(content, for: entry)
            }
        }
        model.start()
    }

    /// Releases entries whose templates left the navigation stack.
    private func pruneEntries() {
        let live = interface.templates
        let stale = entries.filter { _, entry in
            !entry.isRootTab && !live.contains(where: { $0 === entry.template })
        }
        for (key, entry) in stale {
            entry.model.stop()
            entry.observation?.cancel()
            entry.artworkTask?.cancel()
            entries.removeValue(forKey: key)
        }
    }

    /// Reloads every open list after the car's limits or configuration change.
    private func reloadOpenLists() {
        for entry in entries.values {
            entry.model.reload()
        }
    }

    /// Pushes a route's screen.
    private func pushRoute(_ route: CarRoute) {
        guard let session = currentSession else { return }
        let model = CarScreenModel(route: route, session: session, limits: limitsReader)
        let template = CPListTemplate(title: model.title.text, sections: [])
        attach(model, to: template, isRootTab: false)
        Task { @MainActor in
            await push(template)
        }
    }

    /// Handles one row's action.
    private func handle(
        action: CarAction,
        in entry: ScreenEntry,
        completion: @escaping () -> Void
    ) {
        switch action {
        case .open(let route):
            completion()
            pushRoute(route)
        case .play, .shuffle, .queueIndex:
            Task { @MainActor [weak self] in
                let outcome = await entry.model.perform(action)
                completion()
                guard let self, outcome == .started else { return }
                await self.showNowPlayingNow()
            }
        }
    }

    // MARK: - Rendering

    /// Renders placeholder content on a root template.
    private func renderPlaceholder(_ content: CarContent, on template: CPListTemplate) {
        switch content.state {
        case .loading:
            template.showsSpinnerWhileEmpty = true
            template.emptyViewTitleVariants = []
            template.emptyViewSubtitleVariants = []
            template.updateSections([])
        case .empty(let text):
            template.showsSpinnerWhileEmpty = false
            template.emptyViewTitleVariants = [text.text]
            template.emptyViewSubtitleVariants = []
            template.updateSections([])
        case .sections:
            template.showsSpinnerWhileEmpty = false
            template.emptyViewTitleVariants = []
            template.updateSections([])
        }
    }

    /// Renders content for one screen entry.
    private func render(_ content: CarContent, for entry: ScreenEntry) {
        if entry.content == content { return }
        let old = entry.content
        entry.content = content
        let template = entry.template
        switch content.state {
        case .loading:
            cancelArtwork(for: entry)
            entry.items.removeAll()
            entry.rowArtwork.removeAll()
            template.showsSpinnerWhileEmpty = true
            template.emptyViewTitleVariants = []
            template.updateSections([])
        case .empty(let text):
            cancelArtwork(for: entry)
            entry.items.removeAll()
            entry.rowArtwork.removeAll()
            template.showsSpinnerWhileEmpty = false
            template.emptyViewTitleVariants = [text.text]
            template.emptyViewSubtitleVariants = []
            template.updateSections([])
        case .sections(let sections):
            template.showsSpinnerWhileEmpty = false
            template.emptyViewTitleVariants = []
            template.emptyViewSubtitleVariants = []
            if let old, old.hasSameRowStructure(as: content) {
                for section in sections {
                    for row in section.rows {
                        if let item = entry.items[row.id] {
                            configure(item, from: row)
                        }
                    }
                }
                return
            }
            cancelArtwork(for: entry)
            entry.items.removeAll()
            entry.rowArtwork.removeAll()
            var carSections: [CPListSection] = []
            for section in sections {
                var items: [CPListItem] = []
                for row in section.rows {
                    let item = makeItem(row, entry: entry)
                    entry.items[row.id] = item
                    if case .remote(let id, _) = row.artwork {
                        entry.rowArtwork[row.id] = id
                    }
                    items.append(item)
                }
                carSections.append(CPListSection(
                    items: items,
                    header: section.header?.text,
                    sectionIndexTitle: section.indexTitle
                ))
            }
            template.updateSections(carSections)
            loadArtwork(for: entry)
        }
    }

    /// Builds one row's list item.
    private func makeItem(_ row: CarContent.Row, entry: ScreenEntry?) -> CPListItem {
        let item = CPListItem(
            text: row.title.text,
            detailText: row.detail?.text,
            image: placeholderImage(row.artwork),
            accessoryImage: nil,
            accessoryType: row.opensList ? .disclosureIndicator : (row.isCloud ? .cloud : .none)
        )
        configure(item, from: row)
        if let entry {
            item.handler = { [weak self, weak entry] _, completion in
                guard let self, let entry else {
                    completion()
                    return
                }
                self.handle(action: row.action, in: entry, completion: completion)
            }
        }
        return item
    }

    /// Applies the row's mutable details to a list item.
    private func configure(_ item: CPListItem, from row: CarContent.Row) {
        item.setDetailText(row.detail?.text)
        item.isEnabled = row.isEnabled
        item.isPlaying = row.isPlaying
        item.accessoryType = row.opensList ? .disclosureIndicator : (row.isCloud ? .cloud : .none)
    }

    /// The image shown until a row's artwork loads.
    private func placeholderImage(_ artwork: CarArtwork) -> UIImage? {
        switch artwork {
        case .none:
            return nil
        case .symbol(let name):
            return UIImage(systemName: name)
        case .remote(_, let placeholder):
            return UIImage(systemName: placeholder)
        }
    }

    // MARK: - Artwork

    /// Starts loading the entry's row artwork, four requests at a time.
    private func loadArtwork(for entry: ScreenEntry) {
        entry.artworkTask?.cancel()
        let wanted = Array(Set(entry.rowArtwork.values))
        guard !wanted.isEmpty else { return }
        let loader = entry.model.artwork
        entry.artworkTask = Task { [weak self, weak entry] in
            var index = 0
            while index < wanted.count {
                if Task.isCancelled { return }
                let batch = Array(wanted[index..<min(index + 4, wanted.count)])
                await withTaskGroup(of: (String, Data?).self) { group in
                    for id in batch {
                        group.addTask {
                            (id, await loader.image(for: id, size: 300))
                        }
                    }
                    for await (id, data) in group {
                        if Task.isCancelled { return }
                        guard let self, let entry, let data, let image = UIImage(data: data) else {
                            continue
                        }
                        self.applyArtwork(image, id: id, to: entry)
                    }
                }
                index += batch.count
            }
        }
    }

    /// Cancels the entry's artwork loading.
    private func cancelArtwork(for entry: ScreenEntry) {
        entry.artworkTask?.cancel()
        entry.artworkTask = nil
    }

    /// Sets a loaded image on every item showing that artwork id.
    private func applyArtwork(_ image: UIImage, id: String, to entry: ScreenEntry) {
        for (rowID, artworkID) in entry.rowArtwork where artworkID == id {
            entry.items[rowID]?.setImage(image)
        }
    }

    // MARK: - Interface calls

    /// Pushes a template and releases anything it replaced.
    private func push(_ template: CPTemplate) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            interface.pushTemplate(template, animated: true) { _, _ in
                continuation.resume()
            }
        }
        pruneEntries()
    }

    /// Pops to a template and releases what was popped.
    private func pop(to template: CPTemplate) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            interface.pop(to: template, animated: true) { _, _ in
                continuation.resume()
            }
        }
        pruneEntries()
    }
}

extension CarPlayController: CPInterfaceControllerDelegate {
    /// The interface showed a template.
    public func templateDidAppear(_ aTemplate: CPTemplate, animated: Bool) {
        pruneEntries()
    }

    /// A template left the screen; release it when it is no longer on the stack.
    public func templateDidDisappear(_ aTemplate: CPTemplate, animated: Bool) {
        pruneEntries()
    }
}

extension CarPlayController: CPNowPlayingTemplateObserver {
    /// The Up Next button was tapped: push the following songs on top of Now Playing.
    public nonisolated func nowPlayingTemplateUpNextButtonTapped(_ nowPlayingTemplate: CPNowPlayingTemplate) {
        Task { @MainActor [weak self] in
            self?.showUpNext()
        }
    }
}

extension CarPlayController: CPSessionConfigurationDelegate {
    /// The car changed its interface limits: rebuild the open lists.
    public func sessionConfiguration(
        _ sessionConfiguration: CPSessionConfiguration,
        limitedUserInterfacesChanged limitedUserInterfaces: CPLimitableUserInterface
    ) {
        reloadOpenLists()
    }
}
#endif
