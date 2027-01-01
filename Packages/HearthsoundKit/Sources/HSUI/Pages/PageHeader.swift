// SPDX-License-Identifier: MPL-2.0
// PageHeader: the centred cover, title, credits and Play and Shuffle of a page.
import Foundation
import HSDesign
import HSModel
import HSScreens
import SwiftUI

/// The shared header of page screens: a centred cover, the title, an optional
/// linked artist, the detail lines, Play and Shuffle, and a message under them.
struct PageHeader<Cover: View>: View {
    /// The title.
    let title: String
    /// The linked artist, when the page belongs to one.
    var artist: ArtistCredit? = nil
    /// The detail line, when known.
    var subtitle: String? = nil
    /// A note line under the detail line, when any.
    var note: String? = nil
    /// The message shown under the buttons, when the last action failed.
    var message: String? = nil
    /// The Radio button between Play and Shuffle, when the page offers one.
    var radio: StartRadioButton? = nil
    /// Whether Play and Shuffle may start playback.
    let playable: Bool
    /// The Play action.
    let onPlay: () -> Void
    /// The Shuffle action.
    let onShuffle: () -> Void
    /// The cover view, sized by the page.
    let cover: () -> Cover

    @Environment(Router.self) private var router

    /// Creates a page header.
    ///
    /// - Parameters:
    ///   - title: The title.
    ///   - artist: The linked artist, when any.
    ///   - subtitle: The detail line, when known.
    ///   - note: The note line, when any.
    ///   - message: The message under the buttons, when any.
    ///   - radio: The Radio button between Play and Shuffle, when any.
    ///   - playable: Whether Play and Shuffle may start playback.
    ///   - onPlay: The Play action.
    ///   - onShuffle: The Shuffle action.
    ///   - cover: The cover view.
    init(
        title: String,
        artist: ArtistCredit? = nil,
        subtitle: String? = nil,
        note: String? = nil,
        message: String? = nil,
        radio: StartRadioButton? = nil,
        playable: Bool,
        onPlay: @escaping () -> Void,
        onShuffle: @escaping () -> Void,
        @ViewBuilder cover: @escaping () -> Cover
    ) {
        self.title = title
        self.artist = artist
        self.subtitle = subtitle
        self.note = note
        self.message = message
        self.radio = radio
        self.playable = playable
        self.onPlay = onPlay
        self.onShuffle = onShuffle
        self.cover = cover
    }

    /// The centred header.
    var body: some View {
        VStack(spacing: 16) {
            cover()
            VStack(spacing: 4) {
                Text(verbatim: title)
                    .font(.title2)
                    .fontWeight(.semibold)
                    .multilineTextAlignment(.center)
                if let artist, !artist.id.isEmpty, !artist.name.isEmpty {
                    Button {
                        router.open(.artist(artist.id))
                    } label: {
                        Text(verbatim: artist.name)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
                if let subtitle, !subtitle.isEmpty {
                    Text(verbatim: subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                if let note, !note.isEmpty {
                    Text(verbatim: note)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
            }
            VStack(spacing: 12) {
                buttons
                    .controlSize(.large)
                if let message, !message.isEmpty {
                    Text(verbatim: message)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 8)
    }

    /// The Play, Radio and Shuffle buttons. When their names do not fit, the last two show their symbols alone,
    /// and with the largest text sizes all of them do.
    private var buttons: some View {
        ViewThatFits(in: .horizontal) {
            buttonRow(namesPlay: true)
            buttonRow(namesPlay: true)
                .labelStyle(.iconOnly)
            buttonRow(namesPlay: false)
                .labelStyle(.iconOnly)
        }
    }

    /// The buttons in one row.
    ///
    /// - Parameter namesPlay: Whether Play shows its name also where the other buttons show symbols alone.
    /// - Returns: The row.
    private func buttonRow(namesPlay: Bool) -> some View {
        HStack(spacing: radio == nil ? 12 : 8) {
            Group {
                let play = AccentButton(Text("Play", bundle: #bundle), systemImage: "play.fill", action: onPlay)
                if namesPlay {
                    play.labelStyle(.titleAndIcon)
                } else {
                    play
                }
            }
            .disabled(!playable)
            if let radio {
                radio
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("page.radio")
            }
            Button(action: onShuffle) {
                BorderedButtonLabel(title: Text("Shuffle", bundle: #bundle), systemImage: "shuffle")
            }
            .buttonStyle(.bordered)
            .disabled(!playable)
        }
    }
}

/// The label inside a bordered button, which dims when the button is disabled.
struct BorderedButtonLabel: View {
    /// The name of the button.
    let title: Text
    /// The SF Symbol before the name.
    let systemImage: String

    @Environment(\.isEnabled) private var isEnabled

    /// The symbol with the name, in primary or secondary color.
    var body: some View {
        Label {
            title
        } icon: {
            Image(systemName: systemImage)
        }
        .foregroundStyle(isEnabled ? Color.primary : Color.secondary)
    }
}

/// The trailing toolbar of an album or artist page: a like toggle and a menu
/// with Play Next, Play Last, the rating and Add to or Remove from Library.
struct EntityToolbar: ToolbarContent {
    /// The signed-in session.
    let session: SessionModel
    /// The entity's client id.
    let id: String
    /// The opinion shown before the tap.
    let feedback: Feedback
    /// Whether the library holds the entity.
    let inLibrary: Bool
    /// The collection the page holds, for Play Next and Play Last; nil to leave them out.
    var collection: SongCollection?
    /// Called with the failure of Play Next or Play Last, or nil on success.
    var onFailure: ((HSError?) -> Void)?

    /// The download button of an album page, the heart button and the more menu.
    var body: some ToolbarContent {
        ToolbarItemGroup(placement: .topBarTrailing) {
            if case .album(let albumID) = collection {
                DownloadButton(session: session, source: .album(albumID))
            }
            Button {
                session.actions.toggleLike(id: id, feedback: feedback)
            } label: {
                Image(systemName: feedback.isLiked ? "heart.fill" : "heart")
                    .foregroundStyle(feedback.isLiked ? Color.red : Color.primary)
            }
            .accessibilityLabel(
                Text(feedback.isLiked ? "Remove Like" : "Like", bundle: #bundle)
            )
            .accessibilityIdentifier("page.like")
            Menu {
                EntityMenu(
                    session: session,
                    id: id,
                    feedback: feedback,
                    inLibrary: inLibrary,
                    collection: collection,
                    onFailure: onFailure
                )
            } label: {
                Image(systemName: "ellipsis")
            }
            .accessibilityLabel(Text("More", bundle: #bundle))
            .accessibilityIdentifier("page.more")
        }
    }
}
