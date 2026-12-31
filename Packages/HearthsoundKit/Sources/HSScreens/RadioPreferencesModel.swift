// SPDX-License-Identifier: MPL-2.0
// RadioPreferencesModel: Autoplay and artist spacing, read from the server and saved optimistically.
import Foundation
import HSNativeAPI
import HSModel
import HSPlayback
import HSStore
import HSTransport
import Observation

/// Keeps the listener's Autoplay choice and artist spacing in step with the server.
///
/// The player owns the Autoplay state; this model saves changes optimistically,
/// puts the old value back when the server refuses, and applies the server's
/// values when they are read, unless a newer change was made meanwhile.
@MainActor
@Observable
package final class RadioPreferencesModel {
    /// How many songs play on a station before the same artist comes back, 1 to 10.
    package private(set) var artistSpacing: Int
    /// Whether the last Autoplay save was refused, until the next attempt.
    package private(set) var autoplayFailed = false
    /// Whether the last artist-spacing save was refused, until the next attempt.
    package private(set) var spacingFailed = false
    /// Called when the server asks for a new sign-in.
    package var onUnauthorized: (() -> Void)?

    /// The library setting key holding the copy kept on the phone.
    package static let settingKey = "radio"

    private let playback: PlaybackController
    private let library: LibraryStore
    private var native: NativeAPI
    private var autoplayToken = 0
    private var spacingToken = 0

    /// Creates the model, applying the copy stored on the phone at launch.
    ///
    /// - Parameters:
    ///   - playback: The player whose Autoplay state it follows.
    ///   - library: The library store holding the stored copy.
    ///   - native: The native API client for the server's settings.
    package init(playback: PlaybackController, library: LibraryStore, native: NativeAPI) {
        self.playback = playback
        self.library = library
        self.native = native
        let preferences = library.setting(RadioPreferences.self, key: Self.settingKey) ?? RadioPreferences()
        self.artistSpacing = RadioPreferences.clampedSpacing(preferences.artistSpacing)
        playback.applyAutoplay(preferences.isAutoplayOn)
    }

    /// Replaces the API client after the connection changes.
    ///
    /// - Parameter native: The client for the new connection.
    package func update(native: NativeAPI) {
        self.native = native
    }

    /// Stops for sign-out: cancels the failure marks and drops late answers.
    package func stop() {
        autoplayToken += 1
        spacingToken += 1
        autoplayFailed = false
        spacingFailed = false
    }

    /// Reads the server's settings and applies them when no newer change was made meanwhile.
    package func read() async {
        let autoplaySeen = autoplayToken
        let spacingSeen = spacingToken
        let native = self.native
        do {
            let read = try await native.radioPreferences()
            if autoplayToken == autoplaySeen {
                playback.applyAutoplay(read.isAutoplayOn)
            }
            if spacingToken == spacingSeen {
                artistSpacing = read.artistSpacing
            }
            persist()
        } catch let error as HSError {
            if error == .unauthorized {
                onUnauthorized?()
            }
        } catch {
            // The stored copy stays.
        }
    }

    /// Turns Autoplay on or off, saving at once and putting the old value back
    /// when the server refuses.
    ///
    /// - Parameter isAutoplayOn: The new choice.
    package func setAutoplay(_ isAutoplayOn: Bool) {
        guard isAutoplayOn != playback.isAutoplayOn else { return }
        autoplayToken += 1
        let token = autoplayToken
        autoplayFailed = false
        playback.setAutoplay(isAutoplayOn)
        persist()
        let native = self.native
        Task { [weak self] in
            do {
                try await native.setAutoplay(isAutoplayOn)
            } catch {
                guard let self, self.autoplayToken == token else { return }
                self.playback.setAutoplay(!isAutoplayOn)
                self.autoplayFailed = true
                self.persist()
                if error as? HSError == .unauthorized {
                    self.onUnauthorized?()
                }
            }
        }
    }

    /// Saves the artist spacing at once and puts the old value back when the
    /// server refuses.
    ///
    /// - Parameter spacing: How many songs play before the same artist comes back.
    package func setArtistSpacing(_ spacing: Int) {
        let clamped = RadioPreferences.clampedSpacing(spacing)
        guard clamped != artistSpacing else { return }
        let previous = artistSpacing
        spacingToken += 1
        let token = spacingToken
        spacingFailed = false
        artistSpacing = clamped
        persist()
        let native = self.native
        Task { [weak self] in
            do {
                try await native.setArtistSpacing(clamped)
            } catch {
                guard let self, self.spacingToken == token else { return }
                self.artistSpacing = previous
                self.spacingFailed = true
                self.persist()
                if error as? HSError == .unauthorized {
                    self.onUnauthorized?()
                }
            }
        }
    }

    /// Writes the current choices to the stored copy on the phone.
    private func persist() {
        let preferences = RadioPreferences(isAutoplayOn: playback.isAutoplayOn, artistSpacing: artistSpacing)
        let library = self.library
        Task {
            await library.setSetting(preferences, key: Self.settingKey)
        }
    }
}
