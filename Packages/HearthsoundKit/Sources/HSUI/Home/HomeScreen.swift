// SPDX-License-Identifier: MPL-2.0
// HomeScreen: the customizable Home shelves, the empty and failure views and the Customize Home sheet.
import Foundation
import HSModel
import HSScreens
import SwiftUI

/// The Home tab: the user's shelves in their order, or the empty, failed or
/// first-load state.
struct HomeScreen: View {
    /// The signed-in session.
    let session: SessionModel

    @State private var showCustomize = false

    /// A slot drawn on Home: a section with content, or one still loading.
    private struct Slot: Identifiable {
        enum State {
            case pending
            case content(HomeModel.Content)
        }

        let section: HomeSection
        let state: State
        var id: HomeSection { section }
    }

    /// The screen body.
    var body: some View {
        Group {
            if allFailed {
                failureView
            } else if slots.isEmpty {
                emptyView
            } else {
                contentView
            }
        }
        .navigationTitle(Text("Home", bundle: #bundle))
        .sessionChrome(session)
        .connectionStatus(session)
        .sheet(isPresented: $showCustomize) {
            CustomizeHomeView(model: session.home)
        }
    }

    /// The sections to draw: content with items, or pending placeholders.
    private var slots: [Slot] {
        let model = session.home
        var result: [Slot] = []
        for section in model.layout.shownSections {
            if let content = model.contents[section] {
                if !content.isEmpty {
                    result.append(Slot(section: section, state: .content(content)))
                }
            } else if !model.failed.contains(section) {
                result.append(Slot(section: section, state: .pending))
            }
        }
        return result
    }

    /// Whether every shown section failed and none has content.
    private var allFailed: Bool {
        let model = session.home
        let shown = model.layout.shownSections
        guard !shown.isEmpty else { return false }
        return shown.allSatisfy { section in
            model.failed.contains(section) && model.contents[section] == nil
        }
    }

    /// The scrollable shelves and the Customize Home button.
    private var contentView: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 24) {
                ForEach(slots) { slot in
                    switch slot.state {
                    case .pending:
                        HomeShelfPlaceholder(section: slot.section)
                    case .content(let content):
                        shelf(slot.section, content)
                    }
                }
                customizeAction
                    .padding(.horizontal)
            }
            .padding(.top, 12)
            .padding(.bottom, 24)
        }
        .refreshable {
            await session.home.refresh(includingRandom: true)
        }
    }

    /// The empty Home: nothing to show yet.
    private var emptyView: some View {
        ContentUnavailableView {
            Label {
                Text("Nothing to Show Yet", bundle: #bundle)
            } icon: {
                Image(systemName: "house")
            }
        } description: {
            Text("Music you add, play and like fills this page.", bundle: #bundle)
        } actions: {
            customizeAction
        }
    }

    /// The Home whose every shown section failed.
    private var failureView: some View {
        ContentUnavailableView {
            Label {
                Text("Could Not Load This Page", bundle: #bundle)
            } icon: {
                Image(systemName: "exclamationmark.triangle")
            }
        } description: {
            Text("The server did not answer. Try again in a moment.", bundle: #bundle)
        } actions: {
            Button {
                Task { await session.home.refresh(includingRandom: true) }
            } label: {
                Text("Try Again", bundle: #bundle)
            }
            customizeAction
        }
    }

    /// The button that opens the Customize Home sheet.
    private var customizeAction: some View {
        Button {
            showCustomize = true
        } label: {
            Label {
                Text("Customize Home", bundle: #bundle)
            } icon: {
                Image(systemName: "slider.horizontal.3")
            }
        }
        .buttonStyle(.bordered)
        .frame(maxWidth: .infinity)
    }

    /// One section's content: a card shelf, or a song shelf of five rows.
    @ViewBuilder
    private func shelf(_ section: HomeSection, _ content: HomeModel.Content) -> some View {
        switch content {
        case .items(let items, let seedName):
            Shelf(
                title: HomeText.title(section, seedName: seedName),
                route: HomeText.route(section)
            ) {
                ShelfCards(session: session, items: items)
            }
        case .songs(let songs):
            VStack(alignment: .leading, spacing: ShelfHeader.contentSpacing) {
                ShelfHeader(title: HomeText.title(section), route: HomeText.route(section))
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(songs.prefix(5).enumerated()), id: \.element.id) { index, song in
                        SongRow(song: song, session: session) {
                            session.playback.play(
                                songs,
                                startingAt: index,
                                shuffled: nil,
                                source: .track(song.id)
                            )
                        }
                        .padding(.horizontal)
                    }
                }
            }
        }
    }
}

/// The cards of one Home shelf.
private struct ShelfCards: View {
    let session: SessionModel
    let items: [ShelfItem]

    /// The cards, with the edition labels of all albums on the shelf.
    var body: some View {
        let albums = items.compactMap { item -> Album? in
            if case .album(let album) = item { return album }
            return nil
        }
        let labels = AlbumLabels(albums)
        ForEach(items) { item in
            switch item {
            case .album(let album):
                CardLink(to: Route.album(album.id)) {
                    AlbumCard(
                        album: album,
                        title: labels.titles[album.id] ?? album.title,
                        subtitle: labels.subtitles[album.id] ?? album.artistLine,
                        loader: session.artwork,
                        width: 160
                    )
                }
            case .artist(let artist):
                CardLink(to: Route.artist(artist.id)) {
                    ArtistCard(artist: artist, loader: session.artwork, width: 120)
                }
            case .playlist(let playlist):
                CardLink(to: Route.playlist(playlist.id)) {
                    PlaylistCard(playlist: playlist, loader: session.artwork, width: 160)
                }
            }
        }
    }
}

/// A shelf drawn while a section's first refresh runs: the shelf title, which
/// is known, above placeholder cards.
private struct HomeShelfPlaceholder: View {
    let section: HomeSection

    /// The placeholder shelf.
    var body: some View {
        VStack(alignment: .leading, spacing: ShelfHeader.contentSpacing) {
            ShelfHeader(
                title: HomeText.title(section),
                route: HomeText.route(section)
            )
            if section.kind == .song {
                VStack(spacing: 12) {
                    ForEach(0..<5, id: \.self) { _ in
                        RoundedRectangle(cornerRadius: ArtworkView.cornerRadius(side: 44))
                            .fill(.quaternary)
                            .frame(height: 44)
                    }
                }
                .padding(.horizontal)
            } else {
                ScrollView(.horizontal) {
                    HStack(alignment: .top, spacing: 12) {
                        ForEach(0..<4, id: \.self) { _ in
                            RoundedRectangle(cornerRadius: ArtworkView.cornerRadius(side: cardWidth))
                                .fill(.quaternary)
                                .frame(width: cardWidth, height: cardHeight)
                        }
                    }
                    .padding(.horizontal)
                }
                .scrollDisabled(true)
                .scrollIndicators(.hidden)
            }
        }
    }

    /// The placeholder card width.
    private var cardWidth: CGFloat {
        section.kind == .artist ? 120 : 160
    }

    /// The placeholder card height.
    private var cardHeight: CGFloat {
        section.kind == .artist ? 150 : 190
    }
}

/// The Customize Home sheet: reorder sections and switch each on or off.
struct CustomizeHomeView: View {
    /// The Home model edited in place.
    let model: HomeModel

    @Environment(\.dismiss) private var dismiss
    @State private var editMode: EditMode = .active

    /// The editable list and Done button.
    var body: some View {
        NavigationStack {
            List {
                ForEach(model.layout.sections, id: \.self) { section in
                    Toggle(isOn: binding(for: section)) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: HomeText.title(section))
                            if section.isDiscovery {
                                Text("Shown when it has something to show", bundle: #bundle)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .onMove { source, destination in
                    model.move(fromOffsets: source, toOffset: destination)
                }
            }
            .environment(\.editMode, $editMode)
            .navigationTitle(Text("Customize Home", bundle: #bundle))
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        dismiss()
                    } label: {
                        Text("Done", bundle: #bundle)
                    }
                }
            }
        }
    }

    /// The toggle binding of one section.
    private func binding(for section: HomeSection) -> Binding<Bool> {
        Binding(
            get: { !model.layout.hidden.contains(section.rawValue) },
            set: { model.setShown(section, $0) }
        )
    }
}
