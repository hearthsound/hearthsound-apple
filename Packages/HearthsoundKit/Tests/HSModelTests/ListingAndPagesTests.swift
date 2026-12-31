// SPDX-License-Identifier: MPL-2.0
// ListingAndPagesTests: song list sectioning, album card labels and the Home layout.
import Foundation
import HSModel
import Testing

/// A song with a title, nothing else.
private func song(_ id: String, title: String) -> Song {
    Song(id: id, title: title)
}

/// An album with a title, artist, edition and year.
private func album(
    _ id: String,
    title: String,
    artist: String = "Band",
    edition: String? = nil,
    year: Int? = nil
) -> Album {
    Album(id: id, title: title, artistLine: artist, edition: edition, year: year)
}

@Suite("SongList")
struct SongListTests {
    /// Leading digits form a leading section and letters follow.
    @Test func leadingDigits() {
        let list = SongList(
            songs: [song("tr_1", title: "123 Intro"), song("tr_2", title: "Alpha")],
            indexed: true
        )
        #expect(list.sections.map(\.id) == ["#", "A"])
        #expect(list.sections[0].entries.map(\.song.id) == ["tr_1"])
        #expect(list.sections[1].entries.map(\.song.id) == ["tr_2"])
    }

    /// An accent folds to its plain letter, so Édith files under E and not
    /// after Z.
    @Test func accentedLetterFolds() {
        let list = SongList(
            songs: [song("tr_1", title: "Édith"), song("tr_2", title: "Zebra")],
            indexed: true
        )
        #expect(list.sections.map(\.id) == ["E", "Z"])
        #expect(list.sections[0].entries.map(\.song.id) == ["tr_1"])
    }

    /// One song out of order stays in the section it lands in.
    @Test func mixedOrderStaysInCurrentSection() {
        let list = SongList(
            songs: [
                song("tr_1", title: "Apple"),
                song("tr_2", title: "Banana"),
                song("tr_3", title: "Cherry"),
                song("tr_4", title: "Berry"),
                song("tr_5", title: "Date"),
            ],
            indexed: true
        )
        #expect(list.sections.map(\.id) == ["A", "B", "C", "D"])
        #expect(list.sections[2].entries.map(\.song.id) == ["tr_3", "tr_4"])
    }

    /// Songs after the last letter that was not lower than every earlier one
    /// form one trailing section.
    @Test func trailingNonLettersFormEndSection() {
        let list = SongList(
            songs: [
                song("tr_1", title: "Apple"),
                song("tr_2", title: "Banana"),
                song("tr_3", title: "123"),
                song("tr_4", title: "???"),
            ],
            indexed: true
        )
        #expect(list.sections.map(\.id) == ["A", "B", "#end"])
        #expect(list.sections[2].entries.map(\.song.id) == ["tr_3", "tr_4"])
    }

    /// A list with no letter at all is one `#` section, and an empty list has
    /// no sections.
    @Test func allNonLettersAndEmpty() {
        let nonLetters = SongList(
            songs: [song("tr_1", title: "01"), song("tr_2", title: "02")],
            indexed: true
        )
        #expect(nonLetters.sections.map(\.id) == ["#"])
        #expect(nonLetters.sections[0].entries.count == 2)
        #expect(SongList(songs: [], indexed: true).sections.isEmpty)
        #expect(SongList(songs: [], indexed: false).sections.isEmpty)
    }

    /// A repeated song keeps every entry, with a unique id for each repeat.
    @Test func repeatedSongIDs() {
        let first = song("tr_1", title: "One")
        let second = song("tr_2", title: "Two")
        let list = SongList(songs: [first, second, first, first], indexed: false)
        #expect(list.sections.count == 1)
        #expect(list.sections[0].id == "")
        #expect(list.sections[0].entries.map(\.id) == ["tr_1", "tr_2", "tr_1#2", "tr_1#3"])
        #expect(list.sections[0].entries.map(\.index) == [0, 1, 2, 3])

        let indexed = SongList(songs: [first, first, second], indexed: true)
        #expect(indexed.sections.map(\.id) == ["O", "T"])
        #expect(indexed.sections[0].entries.map(\.id) == ["tr_1", "tr_1#2"])
        #expect(indexed.sections[1].entries.map(\.id) == ["tr_2"])
    }

    /// An unsectioned list keeps its order in one section.
    @Test func unsectionedList() {
        let list = SongList(
            songs: [song("tr_1", title: "Zebra"), song("tr_2", title: "Alpha")],
            indexed: false
        )
        #expect(list.sections.map(\.id) == [""])
        #expect(list.sections[0].entries.map(\.song.id) == ["tr_1", "tr_2"])
    }
}

@Suite("AlbumLabels")
struct AlbumLabelsTests {
    /// One release with an edition reads as its plain name.
    @Test func singleEditionStaysPlain() {
        let labels = AlbumLabels([album("al_1", title: "Record", edition: "Deluxe", year: 2001)])
        #expect(labels.titles["al_1"] == "Record")
        #expect(labels.subtitles["al_1"] == "Band")
    }

    /// Two editions of one title by one artist name their editions.
    @Test func twoEditionsShowEditions() {
        let labels = AlbumLabels([
            album("al_1", title: "Record", edition: "Deluxe", year: 2001),
            album("al_2", title: "Record", edition: "Standard", year: 2002),
        ])
        #expect(labels.titles["al_1"] == "Record (Deluxe)")
        #expect(labels.titles["al_2"] == "Record (Standard)")
        #expect(labels.subtitles["al_1"] == "Band")
        #expect(labels.subtitles["al_2"] == "Band")
    }

    /// Two editions with the same name and differ years add the year under the
    /// name as the last disambiguator.
    @Test func sameEditionDifferentYearsShowYears() {
        let labels = AlbumLabels([
            album("al_1", title: "Record", edition: "Deluxe", year: 2001),
            album("al_2", title: "Record", edition: "Deluxe", year: 2002),
        ])
        #expect(labels.titles["al_1"] == "Record (Deluxe)")
        #expect(labels.subtitles["al_1"] == "Band - 2001")
        #expect(labels.subtitles["al_2"] == "Band - 2002")
    }

    /// Versions without an edition and without a year say "No year".
    @Test func missingYearSaysNoYear() {
        let labels = AlbumLabels([
            album("al_1", title: "Record"),
            album("al_2", title: "Record", year: 2002),
        ])
        #expect(labels.titles["al_1"] == "Record")
        #expect(labels.subtitles["al_1"] == "Band - No year")
        #expect(labels.subtitles["al_2"] == "Band - 2002")
    }

    /// Albums of different artists with the same title stay apart without
    /// extra labels.
    @Test func otherArtistsStayApart() {
        let labels = AlbumLabels([
            album("al_1", title: "Record", artist: "One", edition: "Deluxe", year: 2001),
            album("al_2", title: "Record", artist: "Two", edition: "Standard", year: 2002),
        ])
        #expect(labels.titles["al_1"] == "Record")
        #expect(labels.titles["al_2"] == "Record")
        #expect(labels.subtitles["al_1"] == "One")
        #expect(labels.subtitles["al_2"] == "Two")
    }

    /// A card without an artist says the year alone.
    @Test func emptySubtitleGetsYearAlone() {
        let labels = AlbumLabels(
            [
                album("al_1", title: "Record", artist: "", year: 2001),
                album("al_2", title: "Record", artist: "", year: 2002),
            ]
        )
        #expect(labels.subtitles["al_1"] == "2001")
        #expect(labels.subtitles["al_2"] == "2002")
    }
}

@Suite("HomeLayout")
struct HomeLayoutTests {
    /// Nothing stored yields the default order and default hidden set.
    @Test func nothingStored() throws {
        let layout = try JSONDecoder().decode(HomeLayout.self, from: Data("{}".utf8))
        #expect(layout.order == HomeSection.allCases.map(\.rawValue))
        #expect(layout.hidden == HomeSection.defaultHidden)
        #expect(layout.shownSections == HomeSection.allCases.filter(\.defaultOn))
    }

    /// Unknown and repeated ids are dropped; missing sections are appended in
    /// the default order.
    @Test func unknownAndMissingIds() throws {
        let raw = #"{"v":1,"order":["bogus","recently-added","recently-added"],"hidden":["nope","most-played"]}"#
        let layout = try JSONDecoder().decode(HomeLayout.self, from: Data(raw.utf8))
        #expect(layout.order.first == "recently-added")
        #expect(Set(layout.order) == Set(HomeSection.allCases.map(\.rawValue)))
        #expect(layout.order.count == HomeSection.allCases.count)
        #expect(layout.hidden == ["most-played"])
    }

    /// A stored layout from before stations gains Recommended Stations, third
    /// in the default order.
    @Test func storedLayoutGainsRecommendedStations() throws {
        let raw = #"{"v":1,"order":["recently-played","recommended-albums","recently-added"],"hidden":[]}"#
        let layout = try JSONDecoder().decode(HomeLayout.self, from: Data(raw.utf8))
        #expect(layout.order.contains(HomeSection.recommendedStations.rawValue))
        #expect(layout.shownSections.contains(.recommendedStations))
        let defaults = HomeSection.allCases.map(\.rawValue)
        #expect(defaults[2] == HomeSection.recommendedStations.rawValue)
        #expect(HomeSection.recommendedStations.kind == .station)
        #expect(HomeSection.recommendedStations.isDiscovery)
    }

    /// An empty hidden list is kept: turning every default off holds.
    @Test func emptyHiddenIsKept() throws {
        let raw = #"{"v":1,"order":[],"hidden":[]}"#
        let layout = try JSONDecoder().decode(HomeLayout.self, from: Data(raw.utf8))
        #expect(layout.hidden.isEmpty)
        #expect(layout.shownSections.count == HomeSection.allCases.count)
    }

    /// Showing and hiding a section only touches that id.
    @Test func setShown() {
        var layout = HomeLayout.standard
        layout.setShown(.mostPlayed, true)
        #expect(!layout.hidden.contains(HomeSection.mostPlayed.rawValue))
        layout.setShown(.mostPlayed, false)
        #expect(layout.hidden.contains(HomeSection.mostPlayed.rawValue))
        layout.setShown(.mostPlayed, false)
        #expect(layout.hidden.filter { $0 == HomeSection.mostPlayed.rawValue }.count == 1)
        layout.setShown(.recentlyPlayed, false)
        #expect(layout.hidden.contains(HomeSection.recentlyPlayed.rawValue))
    }

    /// Moving sections keeps every section exactly once.
    @Test func moveSections() {
        var layout = HomeLayout.standard
        let original = layout.order
        layout.move(fromOffsets: IndexSet(integer: 0), toOffset: 3)
        #expect(layout.order.first == original[1])
        #expect(layout.order[2] == original[0])
        #expect(Set(layout.order) == Set(original))
        #expect(layout.order.count == original.count)
        layout.move(fromOffsets: IndexSet(integer: layout.order.count - 1), toOffset: 0)
        #expect(layout.order.last == original[original.count - 2])
        #expect(layout.order.first == original.last)
    }

    /// Encoding and decoding keeps a customized layout intact.
    @Test func roundTrip() throws {
        var layout = HomeLayout.standard
        layout.setShown(.randomSongs, true)
        layout.setShown(.recentlyPlayed, false)
        layout.move(fromOffsets: IndexSet(integer: 2), toOffset: 0)
        let data = try JSONEncoder().encode(layout)
        let decoded = try JSONDecoder().decode(HomeLayout.self, from: data)
        #expect(decoded == layout)
    }
}
