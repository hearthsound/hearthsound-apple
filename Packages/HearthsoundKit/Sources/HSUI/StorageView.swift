// SPDX-License-Identifier: MPL-2.0
// StorageView: the storage settings for downloads and played songs.
import Foundation
import HSDesign
import HSModel
import HSScreens
import HSStore
import SwiftUI

/// The Storage screen: downloads at the top, played songs below.
struct StorageView: View {
    /// The signed-in session.
    let session: SessionModel

    @State private var confirmingRemoveAll = false

    /// The download limits offered, in bytes; zero is No Limit.
    private static let downloadLimits: [Int64] = [
        5_000_000_000,
        10_000_000_000,
        20_000_000_000,
        50_000_000_000,
        100_000_000_000,
        0,
    ]

    /// The screen.
    var body: some View {
        let used = session.downloadBytes ?? 0
        Form {
            Section {
                LabeledContent {
                    Text(verbatim: Self.sizeText(used))
                } label: {
                    Text("Used", bundle: #bundle)
                }
                .accessibilityIdentifier("storage.downloadsUsed")
                Picker(selection: Binding(
                    get: { session.downloadLimit },
                    set: { limit in
                        Task { await session.setDownloadLimit(limit) }
                    }
                )) {
                    ForEach(Self.downloadLimits, id: \.self) { limit in
                        Text(Self.limitLabel(limit), bundle: #bundle).tag(limit)
                    }
                } label: {
                    Text("Download Limit", bundle: #bundle)
                }
                .accessibilityIdentifier("storage.downloadLimit")
                Picker(selection: Binding(
                    get: { session.downloadQuality },
                    set: { quality in
                        Task { await session.setDownloadQuality(quality) }
                    }
                )) {
                    Text("Original", bundle: #bundle).tag(DownloadQuality.original)
                    Text("Smaller", bundle: #bundle).tag(DownloadQuality.smaller)
                } label: {
                    Text("Download Quality", bundle: #bundle)
                }
                .accessibilityIdentifier("storage.downloadQuality")
                Toggle(isOn: Binding(
                    get: { session.downloadCellular },
                    set: { allowed in
                        Task { await session.setDownloadCellular(allowed) }
                    }
                )) {
                    Text("Use Cellular Data", bundle: #bundle)
                }
                .tint(Color.hsRunning)
                .accessibilityIdentifier("storage.cellular")
                Button(role: .destructive) {
                    confirmingRemoveAll = true
                } label: {
                    Text("Remove All Downloads", bundle: #bundle)
                }
                .accessibilityIdentifier("storage.removeAll")
            } header: {
                Text("Downloads", bundle: #bundle)
            } footer: {
                Text(
                    "Smaller files use Opus at 256 kbit/s. A change applies to new downloads.",
                    bundle: #bundle
                )
            }
            Section {
                Picker(
                    selection: Binding(
                        get: { session.songCacheLimit },
                        set: { limit in
                            Task { await session.setSongCacheLimit(limit) }
                        }
                    )
                ) {
                    ForEach(SongFiles.limits, id: \.self) { limit in
                        Text(Self.playedLimitLabel(limit), bundle: #bundle).tag(limit)
                    }
                } label: {
                    Text("Keep Played Songs", bundle: #bundle)
                }
                .accessibilityIdentifier("account.songCacheLimit")
                LabeledContent {
                    if let used = session.songCacheUsed {
                        Text(verbatim: used.formatted(.byteCount(style: .file)))
                    } else {
                        Text(verbatim: "0 MB").redacted(reason: .placeholder)
                    }
                } label: {
                    Text("Used", bundle: #bundle)
                }
                .accessibilityIdentifier("account.songCacheUsed")
            } header: {
                Text("Played Songs", bundle: #bundle)
            }
        }
        .navigationTitle(Text("Storage", bundle: #bundle))
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await session.refreshDownloadUsage()
            await session.refreshSongCacheUsage()
        }
        .confirmationDialog(
            Text("Remove All Downloads?", bundle: #bundle),
            isPresented: $confirmingRemoveAll,
            titleVisibility: .visible
        ) {
            Button(role: .destructive) {
                Task {
                    await session.removeAllDownloads()
                    await session.refreshDownloadUsage()
                }
            } label: {
                Text("Remove All Downloads", bundle: #bundle)
            }
            .accessibilityIdentifier("storage.confirmRemoveAll")
            Button(role: .cancel) {
            } label: {
                Text("Cancel", bundle: #bundle)
            }
        } message: {
            Text(
                verbatim: String(
                    format: String(localized: "This deletes %@ of downloads.", bundle: #bundle),
                    Self.sizeText(used)
                )
            )
        }
    }

    /// A size in words, such as 20 MB.
    ///
    /// - Parameter bytes: The size in bytes.
    /// - Returns: The formatted size.
    static func sizeText(_ bytes: Int64) -> String {
        Int64(bytes).formatted(.byteCount(style: .file))
    }

    /// The name of one download limit.
    ///
    /// - Parameter limit: The limit in bytes; zero is No Limit.
    /// - Returns: The localized name.
    private static func limitLabel(_ limit: Int64) -> LocalizedStringKey {
        switch limit {
        case 5_000_000_000: "5 GB"
        case 10_000_000_000: "10 GB"
        case 20_000_000_000: "20 GB"
        case 50_000_000_000: "50 GB"
        case 100_000_000_000: "100 GB"
        default: "No Limit"
        }
    }

    /// The name of one played-songs limit.
    ///
    /// - Parameter limit: The limit in bytes; zero is Off.
    /// - Returns: The localized name.
    private static func playedLimitLabel(_ limit: Int64) -> LocalizedStringKey {
        switch limit {
        case 0: "Off"
        case 500_000_000: "500 MB"
        case 1_000_000_000: "1 GB"
        case 2_000_000_000: "2 GB"
        case 5_000_000_000: "5 GB"
        case 10_000_000_000: "10 GB"
        case 20_000_000_000: "20 GB"
        default: "Off"
        }
    }
}

