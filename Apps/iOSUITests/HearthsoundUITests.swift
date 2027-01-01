// SPDX-License-Identifier: MPL-2.0
// HearthsoundUITests: end-to-end UI checks for the M1 thin slice.
import XCTest

/// The UI test for milestone M1: connect, sign in, search, play, acquire,
/// fail, relaunch, sign out and optionally the TLS proxy with a path prefix.
@MainActor
final class HearthsoundUITests: XCTestCase {
    private let app = XCUIApplication()

    /// Runs the thin-slice flow and attaches a screenshot at each state.
    func testThinSlice() throws {
        continueAfterFailure = false
        guard let serverURL = environment("HS_URL"), !serverURL.isEmpty else {
            XCTFail("HS_URL is not set")
            return
        }
        let user = environment("HS_USER") ?? "admin"
        let password = environment("HS_PASSWORD") ?? ""
        let proxyURL = environment("HS_PROXY_URL")

        app.launchEnvironment = try signInEnvironment(serverURL: serverURL, user: user, password: password)
        app.launch()
        app.launchEnvironment = [:]
        ensureSignedOut()
        attach("01-connect")

        connectAndSignIn(serverURL: serverURL, user: user, password: password)
        attach("02-signed-in-search")

        // (a) Stored tone: search, play, elapsed advances, pause, seek, next.
        search("Tone flac")
        let flacRow = songRow(titled: "Tone flac")
        XCTAssertTrue(flacRow.waitForExistence(timeout: 15), "Tone flac row did not appear")
        attach("03-search-results")
        flacRow.tap()
        openNowPlaying()
        XCTAssertTrue(waitForElapsedToAdvance(timeout: 15), "elapsed time did not advance")
        attach("04-playing")

        let playPause = app.buttons["player.playPause"]
        XCTAssertTrue(playPause.waitForExistence(timeout: 5))
        playPause.tap()
        waitUntil(timeout: 5) { playPause.exists && playPause.label == "Play" }
        attach("05-paused")

        let slider = app.sliders.firstMatch
        XCTAssertTrue(slider.waitForExistence(timeout: 5), "scrubber did not appear")
        let beforeSeek = elapsedLabel()
        slider.adjust(toNormalizedSliderPosition: 0.6)
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertTrue(
            waitUntil(timeout: 10) { self.elapsedLabel() != beforeSeek },
            "seek did not move the position"
        )
        Thread.sleep(forTimeInterval: 0.5)

        app.buttons["player.next"].tap()
        let playerTitle = app.staticTexts["player.title"]
        let movedToNext = waitUntil(timeout: 15) {
            playerTitle.exists && playerTitle.label == "Tone flac 96"
        }
        XCTAssertTrue(movedToNext, "next did not move to the next tone")
        Thread.sleep(forTimeInterval: 1)
        attach("05b-after-next")
        XCTAssertTrue(
            waitForElapsedToAdvance(timeout: 15),
            "next song did not play: elapsed=\(elapsedLabel())"
        )
        dismissPlayer()

        // A 5.1 song plays, mixed down to stereo by the server.
        search("Tone surround")
        let surroundRow = songRow(titled: "Tone surround")
        XCTAssertTrue(surroundRow.waitForExistence(timeout: 15), "Tone surround row did not appear")
        surroundRow.tap()
        openNowPlaying()
        XCTAssertTrue(waitForElapsedToAdvance(timeout: 15), "5.1 song did not play")
        pauseInPlayer()
        dismissPlayer()

        // (b) Fixture Song 1: shows acquisition progress, then plays.
        search("Fixture Song 1")
        let firstRow = songRow(titled: "Fixture Song 1")
        XCTAssertTrue(firstRow.waitForExistence(timeout: 15), "Fixture Song 1 row did not appear")
        firstRow.tap()
        openNowPlaying()
        checkAcquisitionProgressAndPlayback()
        pauseInPlayer()

        // (c) Fixture Song 2: the acquisition fails with a reason and Try Again.
        dismissPlayer()
        search("Fixture Song 2")
        let secondRow = songRow(titled: "Fixture Song 2")
        XCTAssertTrue(secondRow.waitForExistence(timeout: 15), "Fixture Song 2 row did not appear")
        secondRow.tap()
        openNowPlaying()
        let failed = waitUntil(timeout: 30) {
            self.playerStatusShows(anyOf: ["Could not get this song"])
        }
        XCTAssertTrue(failed, "Fixture Song 2 did not fail")
        attach("08-acquisition-failed")
        let retry = app.buttons["player.playPause"]
        XCTAssertTrue(retry.exists)
        XCTAssertEqual(retry.label, "Try Again")
        dismissPlayer()

        // (d) Relaunching keeps the signed-in account.
        app.terminate()
        app.launch()
        XCTAssertTrue(
            app.buttons["account.button"].waitForExistence(timeout: 30),
            "relaunch did not stay signed in"
        )
        attach("09-relaunch-signed-in")

        // (e) Signing out returns to Connect.
        signOut()
        attach("10-signed-out")

        // (f) Optional TLS proxy, with the root and a /music path prefix.
        if let proxyURL, !proxyURL.isEmpty {
            let rootURL = proxyURL.hasSuffix("/") ? String(proxyURL.dropLast()) : proxyURL
            let musicURL = rootURL + "/music"
            runProxyFlow(address: rootURL, name: "root", user: user, password: password)
            runProxyFlow(address: musicURL, name: "music", user: user, password: password)
        }
    }

    /// Checks browsing: Home's Recently Played and a playlist playing, the
    /// Songs sort, liking from a row menu and the Home layout after relaunch.
    func testBrowse() throws {
        continueAfterFailure = false
        guard let serverURL = environment("HS_URL"), !serverURL.isEmpty else {
            XCTFail("HS_URL is not set")
            return
        }
        let user = environment("HS_USER") ?? "admin"
        let password = environment("HS_PASSWORD") ?? ""

        try launchSignedIn(serverURL: serverURL, user: user, password: password)

        // Home shows Recently Played with Test Playlist, which opens and plays.
        let homeTab = tabButton("Home")
        XCTAssertTrue(homeTab.waitForExistence(timeout: 20), "Home tab missing")
        homeTab.tap()
        XCTAssertTrue(
            scrollTo(app.staticTexts["Recently Played"], maxSwipes: 3),
            "Recently Played shelf missing"
        )
        let playlistCard = app.buttons.matching(
            NSPredicate(format: "label BEGINSWITH 'Test Playlist'")
        ).firstMatch
        XCTAssertTrue(playlistCard.waitForExistence(timeout: 20), "Test Playlist card missing")
        var shelfDrags = 0
        while !playlistCard.isHittable && shelfDrags < 4 {
            let y = playlistCard.frame.midY
            let origin = app.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0))
            let from = origin.withOffset(CGVector(dx: app.frame.width - 60, dy: y))
            let to = origin.withOffset(CGVector(dx: 40, dy: y))
            from.press(forDuration: 0.05, thenDragTo: to)
            shelfDrags += 1
        }
        XCTAssertTrue(playlistCard.isHittable, "Test Playlist card stayed off the shelf's screen")
        playlistCard.tap()
        let flacRow = songRow(titled: "Tone flac")
        XCTAssertTrue(flacRow.waitForExistence(timeout: 15), "playlist songs did not load")
        let play = app.buttons["Play"].firstMatch
        XCTAssertTrue(play.waitForExistence(timeout: 10), "Play button missing")
        play.tap()
        openNowPlaying()
        XCTAssertTrue(waitForElapsedToAdvance(timeout: 15), "playlist did not play")
        dismissPlayer()

        // Library > Songs > sort by Artist drops the A-Z letter sections.
        let libraryTab = tabButton("Library")
        XCTAssertTrue(libraryTab.waitForExistence(timeout: 10), "Library tab missing")
        libraryTab.tap()
        let songsLink = app.buttons["Songs"].firstMatch
        XCTAssertTrue(songsLink.waitForExistence(timeout: 10), "Songs row missing")
        songsLink.tap()
        let firstRow = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH 'song.row.'")
        ).firstMatch
        XCTAssertTrue(firstRow.waitForExistence(timeout: 30), "songs did not load")
        XCTAssertTrue(
            app.staticTexts["A"].firstMatch.waitForExistence(timeout: 10),
            "A-Z order did not show letter sections"
        )
        let sortButton = app.buttons["Sort"].firstMatch
        XCTAssertTrue(sortButton.waitForExistence(timeout: 10), "Sort button missing")
        sortButton.tap()
        let artistSort = app.buttons["Artist A-Z"].firstMatch
        XCTAssertTrue(artistSort.waitForExistence(timeout: 10), "Artist A-Z menu item missing")
        artistSort.tap()
        XCTAssertTrue(
            waitUntil(timeout: 15) { !self.app.staticTexts["A"].firstMatch.exists },
            "letter sections still shown after sorting by artist"
        )
        let back = app.navigationBars.buttons["Library"].firstMatch
        if back.exists {
            back.tap()
        }

        // Like "Tone aac" from its row menu and see it under Liked.
        search("Tone aac")
        let aacRow = songRow(titled: "Tone aac")
        XCTAssertTrue(aacRow.waitForExistence(timeout: 15), "Tone aac row did not appear in search")
        let menuButton = app.buttons.matching(
            NSPredicate(format: "identifier BEGINSWITH 'song.menu.'")
        ).firstMatch
        XCTAssertTrue(menuButton.waitForExistence(timeout: 5), "row menu button missing")
        menuButton.tap()
        if app.buttons["Remove Like"].firstMatch.waitForExistence(timeout: 2) {
            app.buttons["Remove Like"].firstMatch.tap()
            Thread.sleep(forTimeInterval: 1.5)
            menuButton.tap()
        }
        let like = app.buttons["Like"].firstMatch
        XCTAssertTrue(like.waitForExistence(timeout: 5), "Like menu item missing")
        like.tap()
        Thread.sleep(forTimeInterval: 1.5)

        libraryTab.tap()
        let likedLink = app.buttons["Liked"].firstMatch
        XCTAssertTrue(likedLink.waitForExistence(timeout: 10), "Liked row missing")
        likedLink.tap()
        XCTAssertTrue(
            scrollTo(songRow(titled: "Tone aac"), maxSwipes: 6),
            "liked song did not show under Liked"
        )

        // Switch on Most Played in Customize Home, inside Settings; it stays on after relaunch.
        homeTab.tap()
        let homeBack = app.navigationBars.buttons.firstMatch
        if homeBack.waitForExistence(timeout: 5) {
            homeBack.tap()
        }
        accountButton.tap()
        let customize = app.buttons["account.customizeHome"].firstMatch
        XCTAssertTrue(customize.waitForExistence(timeout: 10), "Customize Home row missing")
        customize.tap()
        let mostPlayedSwitch = app.switches["Most Played"].firstMatch
        XCTAssertTrue(mostPlayedSwitch.waitForExistence(timeout: 10), "Most Played toggle missing")
        let switchKnob = CGVector(dx: 0.78, dy: 0.5)
        if (mostPlayedSwitch.value as? String) == "1" {
            mostPlayedSwitch.coordinate(withNormalizedOffset: switchKnob).tap()
            XCTAssertTrue(
                waitUntil(timeout: 5) { (mostPlayedSwitch.value as? String) == "0" },
                "Most Played toggle did not turn off first"
            )
        }
        mostPlayedSwitch.coordinate(withNormalizedOffset: switchKnob).tap()
        XCTAssertTrue(
            waitUntil(timeout: 5) { (mostPlayedSwitch.value as? String) == "1" },
            "Most Played toggle did not turn on"
        )
        let settingsBack = app.navigationBars["Customize Home"].buttons.firstMatch
        XCTAssertTrue(settingsBack.waitForExistence(timeout: 5), "Customize Home back button missing")
        settingsBack.tap()
        let done = app.buttons["Done"].firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 5), "Done button missing")
        done.tap()
        for _ in 0..<8 {
            app.swipeDown(velocity: .fast)
        }
        let mostPlayedTitle = app.staticTexts["Most Played"].firstMatch
        XCTAssertTrue(
            scrollTo(mostPlayedTitle, maxSwipes: 14),
            "Most Played shelf did not appear"
        )

        app.terminate()
        app.launch()
        XCTAssertTrue(tabButton("Home").waitForExistence(timeout: 30), "relaunch did not reach Home")
        XCTAssertTrue(
            scrollTo(mostPlayedTitle, maxSwipes: 14),
            "Most Played shelf not kept after relaunch"
        )

        // Player, queue and lyrics: play the Test Playlist from Tone flac and pause it, add Long mp3 with Play Next
        // from its menu, remove it from the queue, open lyrics on Tone flac, and find the restored mini player after
        // a relaunch.
        for _ in 0..<10 {
            app.swipeDown(velocity: .fast)
        }
        XCTAssertTrue(playlistCard.waitForExistence(timeout: 10), "Test Playlist card missing after relaunch")
        var revisitDrags = 0
        while !playlistCard.isHittable && revisitDrags < 4 {
            let y = playlistCard.frame.midY
            let origin = app.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0))
            let from = origin.withOffset(CGVector(dx: app.frame.width - 60, dy: y))
            let to = origin.withOffset(CGVector(dx: 40, dy: y))
            from.press(forDuration: 0.05, thenDragTo: to)
            revisitDrags += 1
        }
        XCTAssertTrue(playlistCard.isHittable, "Test Playlist card stayed off the shelf's screen after relaunch")
        playlistCard.tap()
        let toneRow = songRow(titled: "Tone flac")
        XCTAssertTrue(toneRow.waitForExistence(timeout: 15), "playlist songs did not load again")
        toneRow.tap()
        openNowPlaying()
        XCTAssertTrue(
            app.staticTexts["player.title"].waitForExistence(timeout: 10),
            "player did not open on Tone flac"
        )
        pauseInPlayer()
        let queueButton = app.buttons["player.queue"]
        XCTAssertTrue(queueButton.waitForExistence(timeout: 5), "queue button missing")
        queueButton.tap()
        XCTAssertTrue(
            app.staticTexts["Playing Next"].firstMatch.waitForExistence(timeout: 5),
            "queue panel did not open"
        )
        attach("13-queue")
        dismissPlayer()

        search("Long mp3")
        let longRow = songRow(titled: "Long mp3")
        XCTAssertTrue(longRow.waitForExistence(timeout: 15), "Long mp3 row did not appear")
        let longID = String(longRow.identifier.dropFirst("song.row.".count))
        let longMenu = app.buttons["song.menu.\(longID)"].firstMatch
        XCTAssertTrue(longMenu.waitForExistence(timeout: 5), "row menu button missing")
        longMenu.tap()
        let playNext = app.buttons["Play Next"].firstMatch
        XCTAssertTrue(playNext.waitForExistence(timeout: 5), "Play Next menu item missing")
        playNext.tap()
        Thread.sleep(forTimeInterval: 0.6)

        openNowPlaying()
        queueButton.tap()
        // The queue row carries the duration as well as the title and artist, unlike the search row behind the player.
        let upcoming = app.buttons.matching(
            NSPredicate(format: "label BEGINSWITH 'Long mp3, Long Test,'")
        ).firstMatch
        XCTAssertTrue(upcoming.waitForExistence(timeout: 10), "Long mp3 did not show under Playing Next")
        attach("14-queue-with-long-mp3")
        upcoming.swipeLeft()
        let remove = app.buttons["Remove"].firstMatch
        if remove.waitForExistence(timeout: 2) {
            remove.tap()
        }
        XCTAssertTrue(
            waitUntil(timeout: 10) { !upcoming.exists },
            "Long mp3 stayed in the queue after Remove"
        )

        let lyricsButton = app.buttons["player.lyrics"]
        XCTAssertTrue(lyricsButton.waitForExistence(timeout: 5), "lyrics button missing")
        lyricsButton.tap()
        let lyricLine = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH 'lyrics.line.'")
        ).firstMatch
        XCTAssertTrue(lyricLine.waitForExistence(timeout: 15), "synced lyrics did not appear for Tone flac")
        attach("15-lyrics")
        dismissPlayer()

        app.terminate()
        app.launch()
        let miniPlayer = app.buttons["mini.open"]
        XCTAssertTrue(miniPlayer.waitForExistence(timeout: 30), "mini player did not come back after relaunch")
        XCTAssertTrue(
            miniPlayer.label.contains("Tone flac"),
            "mini player shows \(miniPlayer.label) after relaunch"
        )
        attach("16-mini-player-restored")
        signOut()
    }

    /// Tapping one album on an artist page opens only that album.
    func testArtistAlbumOpensOnce() throws {
        continueAfterFailure = false
        guard let serverURL = environment("HS_URL"), !serverURL.isEmpty else {
            XCTFail("HS_URL is not set")
            return
        }
        let user = environment("HS_USER") ?? "admin"
        let password = environment("HS_PASSWORD") ?? ""

        try launchSignedIn(serverURL: serverURL, user: user, password: password)

        search("Blue Band 2")
        let artist = app.buttons.matching(
            NSPredicate(format: "label BEGINSWITH 'Blue Band 2,'")
        ).firstMatch
        XCTAssertTrue(artist.waitForExistence(timeout: 15), "Blue Band 2 card missing")
        artist.tap()

        let album = app.buttons.matching(
            NSPredicate(format: "label BEGINSWITH 'Grove Album 7'")
        ).firstMatch
        XCTAssertTrue(scrollTo(album, maxSwipes: 8), "Grove Album 7 card missing")
        var drags = 0
        while !album.isHittable && drags < 6 {
            app.swipeUp(velocity: .fast)
            drags += 1
        }
        XCTAssertTrue(album.isHittable, "Grove Album 7 card stayed off screen")
        album.tap()

        let albumBar = app.navigationBars["Album"]
        XCTAssertTrue(albumBar.waitForExistence(timeout: 10), "album page did not open")
        XCTAssertTrue(
            app.staticTexts["Grove Album 7"].waitForExistence(timeout: 10),
            "wrong album opened"
        )
        let back = albumBar.buttons["Artist"].firstMatch
        XCTAssertTrue(back.exists, "album back button missing")
        back.tap()
        XCTAssertTrue(
            app.navigationBars["Artist"].waitForExistence(timeout: 10),
            "did not return to the artist page"
        )
        XCTAssertFalse(
            app.navigationBars["Album"].exists,
            "an album page still shows after going back"
        )
    }

    /// Long-pressing an album card offers its own menu, and a like made there
    /// shows on the album page.
    func testCardMenu() throws {
        continueAfterFailure = false
        guard let serverURL = environment("HS_URL"), !serverURL.isEmpty else {
            XCTFail("HS_URL is not set")
            return
        }
        let user = environment("HS_USER") ?? "admin"
        let password = environment("HS_PASSWORD") ?? ""

        try launchSignedIn(serverURL: serverURL, user: user, password: password)

        search("Blue Band 2")
        let artist = app.buttons.matching(
            NSPredicate(format: "label BEGINSWITH 'Blue Band 2,'")
        ).firstMatch
        XCTAssertTrue(artist.waitForExistence(timeout: 15), "Blue Band 2 card missing")
        artist.tap()

        let album = app.buttons.matching(
            NSPredicate(format: "label BEGINSWITH 'Grove Album 7'")
        ).firstMatch
        XCTAssertTrue(scrollTo(album, maxSwipes: 8), "Grove Album 7 card missing")
        var drags = 0
        while !album.isHittable && drags < 6 {
            app.swipeUp(velocity: .fast)
            drags += 1
        }
        XCTAssertTrue(album.isHittable, "Grove Album 7 card stayed off screen")

        let cardFrame = album.frame
        album.press(forDuration: 1)
        XCTAssertTrue(
            app.buttons["Play Next"].waitForExistence(timeout: 5),
            "card menu did not open"
        )
        let lifted = app.otherElements["Preview"]
        XCTAssertTrue(lifted.exists, "the pressed card is hidden while its menu is open")
        XCTAssertLessThan(
            lifted.frame.width,
            cardFrame.width * 1.3,
            "more than the pressed card lifted"
        )
        XCTAssertLessThan(
            abs(lifted.frame.midX - cardFrame.midX),
            30,
            "another card lifted"
        )
        // The artist page's own heart carries the same labels as the menu entry.
        let menuEntry = { (label: String) in
            self.app.buttons.matching(
                NSPredicate(format: "label == %@ AND identifier != 'page.like'", label)
            ).firstMatch
        }
        let like = menuEntry("Like")
        let removeLike = menuEntry("Remove Like")
        if removeLike.exists && !like.exists {
            removeLike.tap()
            XCTAssertTrue(
                waitUntil(timeout: 5) { !app.buttons["Play Next"].exists },
                "card menu stayed open"
            )
            album.press(forDuration: 1)
            XCTAssertTrue(
                app.buttons["Play Next"].waitForExistence(timeout: 5),
                "card menu did not reopen"
            )
        }
        XCTAssertTrue(like.exists, "Like missing from the card menu")
        like.tap()
        XCTAssertTrue(
            waitUntil(timeout: 5) { !app.buttons["Play Next"].exists },
            "card menu stayed open"
        )
        album.press(forDuration: 1)
        let rating = app.buttons.matching(
            NSPredicate(format: "label BEGINSWITH 'Rating'")
        ).firstMatch
        XCTAssertTrue(rating.waitForExistence(timeout: 5), "Rating missing from the card menu")
        let star = rating.label == "Rating: 4 of 5" ? 5 : 4
        rating.tap()
        let starButton = app.buttons["\(star) stars"]
        XCTAssertTrue(starButton.waitForExistence(timeout: 5), "\(star) stars missing from the rating menu")
        starButton.tap()
        XCTAssertTrue(
            waitUntil(timeout: 5) { !app.buttons["Play Next"].exists },
            "the menu stayed open after a star"
        )
        album.press(forDuration: 1)
        let rated = app.buttons["Rating: \(star) of 5"]
        XCTAssertTrue(rated.waitForExistence(timeout: 5), "the rating did not reach the card menu")
        rated.tap()
        let sameStar = app.buttons["\(star) stars"]
        XCTAssertTrue(sameStar.waitForExistence(timeout: 5), "\(star) stars missing from the rating menu")
        sameStar.tap()
        XCTAssertTrue(
            waitUntil(timeout: 5) { !app.buttons["Play Next"].exists },
            "the menu stayed open after clearing the rating"
        )
        album.tap()

        let albumBar = app.navigationBars["Album"]
        XCTAssertTrue(albumBar.waitForExistence(timeout: 10), "album page did not open")
        XCTAssertTrue(
            app.staticTexts["Grove Album 7"].waitForExistence(timeout: 10),
            "wrong album opened"
        )
        let pageLike = app.buttons["page.like"]
        XCTAssertTrue(pageLike.waitForExistence(timeout: 10), "album page like button missing")
        XCTAssertTrue(
            waitUntil(timeout: 10) { pageLike.label == "Remove Like" },
            "album page did not show the like from the card menu"
        )
        pageLike.tap()
        XCTAssertTrue(
            waitUntil(timeout: 10) { pageLike.label == "Like" },
            "album page did not clear the like"
        )
    }

    // MARK: - Steps

    /// Starts a station from a song, opens the Radio tab, creates a playlist
    /// with a song in it, renames it in the edit sheet and deletes it.
    func testRadioAndPlaylists() throws {
        continueAfterFailure = false
        guard let serverURL = environment("HS_URL"), !serverURL.isEmpty else {
            XCTFail("HS_URL is not set")
            return
        }
        let user = environment("HS_USER") ?? "admin"
        let password = environment("HS_PASSWORD") ?? ""
        try launchSignedIn(serverURL: serverURL, user: user, password: password)

        // A station started from a song shows its line in the player.
        search("Amber 0001")
        let row = songRow(titled: "Amber 0001")
        XCTAssertTrue(row.waitForExistence(timeout: 15), "Amber 0001 row did not appear")
        let songID = row.identifier.replacingOccurrences(of: "song.row.", with: "")
        let menu = app.buttons["song.menu.\(songID)"]
        XCTAssertTrue(menu.waitForExistence(timeout: 5), "song menu missing")
        menu.tap()
        let startRadio = app.buttons["Start Radio"]
        XCTAssertTrue(startRadio.waitForExistence(timeout: 5), "Start Radio missing")
        startRadio.tap()
        openNowPlaying()
        let station = app.staticTexts["player.station"]
        XCTAssertTrue(station.waitForExistence(timeout: 20), "station line did not appear")
        XCTAssertEqual(station.label, "Amber 0001 Radio")
        dismissPlayer()

        // The Radio tab shows Recommended Stations and Genres.
        tabButton("Radio").tap()
        XCTAssertTrue(
            app.buttons["Recommended Stations"].waitForExistence(timeout: 20),
            "Radio tab did not load"
        )

        // Add a song to a new playlist from the song menu.
        search("Tone flac")
        let tone = songRow(titled: "Tone flac")
        XCTAssertTrue(tone.waitForExistence(timeout: 15), "Tone flac row did not appear")
        let toneID = tone.identifier.replacingOccurrences(of: "song.row.", with: "")
        let toneMenu = app.buttons["song.menu.\(toneID)"]
        XCTAssertTrue(toneMenu.waitForExistence(timeout: 5))
        toneMenu.tap()
        let add = app.buttons["Add to Playlist"]
        XCTAssertTrue(add.waitForExistence(timeout: 5), "Add to Playlist missing")
        add.tap()
        let newButton = app.buttons["addToPlaylist.new"]
        XCTAssertTrue(newButton.waitForExistence(timeout: 10), "Add to Playlist sheet did not open")
        newButton.tap()
        let nameField = app.textFields["newPlaylist.name"]
        XCTAssertTrue(nameField.waitForExistence(timeout: 10), "New Playlist form did not open")
        nameField.tap()
        nameField.typeText("Road Mix")
        let create = app.buttons["newPlaylist.create"]
        XCTAssertTrue(create.waitForExistence(timeout: 5), "Create missing")
        create.tap()
        XCTAssertTrue(waitUntil(timeout: 15) { !nameField.exists }, "the New Playlist form stayed open")

        // Open the playlist from the Library tab.
        tabButton("Library").tap()
        let playlists = app.buttons["Playlists"]
        XCTAssertTrue(playlists.waitForExistence(timeout: 15), "Playlists row missing")
        playlists.tap()
        let playlistRow = app.buttons.matching(
            NSPredicate(format: "label CONTAINS 'Road Mix'")
        ).firstMatch
        XCTAssertTrue(playlistRow.waitForExistence(timeout: 20), "Road Mix did not appear")
        playlistRow.tap()
        XCTAssertTrue(app.buttons["page.more"].waitForExistence(timeout: 10), "playlist page did not open")

        // Rename in the edit sheet.
        app.buttons["page.more"].tap()
        let edit = app.buttons["playlist.edit"]
        XCTAssertTrue(edit.waitForExistence(timeout: 5), "Edit missing from the playlist menu")
        edit.tap()
        let editName = app.textFields["playlistEdit.name"]
        XCTAssertTrue(editName.waitForExistence(timeout: 10), "edit sheet did not open")
        replaceText(in: editName, with: "Road Mix Two", placeholder: "Name")
        let done = app.buttons["playlistEdit.done"]
        XCTAssertTrue(done.waitForExistence(timeout: 5), "Done missing")
        done.tap()
        XCTAssertTrue(waitUntil(timeout: 15) { !editName.exists }, "the edit sheet stayed open")

        // Delete it from the page menu.
        app.buttons["page.more"].tap()
        let delete = app.buttons["Delete Playlist"]
        XCTAssertTrue(delete.waitForExistence(timeout: 5), "Delete Playlist missing")
        delete.tap()
        let confirm = app.buttons["playlist.confirmDelete"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 5), "delete question missing")
        confirm.tap()
        XCTAssertTrue(
            waitUntil(timeout: 20) {
                !self.app.buttons.matching(NSPredicate(format: "label CONTAINS 'Road Mix'")).firstMatch.exists
            },
            "Road Mix was still listed after deleting it"
        )
    }

    /// Runs connect, certificate trust when shown, sign-in and a tone playback
    /// against one proxy URL, then signs out.
    private func runProxyFlow(address: String, name: String, user: String, password: String) {
        connect(to: address)
        let outcome = waitForSignInOrCertificate(timeout: 30)
        if outcome == .certificate {
            attach("11-certificate-\(name)")
            let trust = app.buttons["certificate.trust"]
            XCTAssertTrue(trust.exists, "certificate Trust button missing")
            trust.tap()
            waitForSignIn(timeout: 30)
        }
        signIn(username: user, password: password)
        search("Tone flac")
        let row = songRow(titled: "Tone flac")
        XCTAssertTrue(row.waitForExistence(timeout: 15), "tone row did not appear through \(name)")
        row.tap()
        openNowPlaying()
        XCTAssertTrue(waitForElapsedToAdvance(timeout: 20), "proxy \(name) playback did not start")
        attach("12-proxy-\(name)-playing")
        dismissPlayer()
        app.terminate()
        app.launch()
        XCTAssertTrue(
            app.buttons["account.button"].waitForExistence(timeout: 30),
            "proxy relaunch did not stay signed in"
        )
        signOut()
    }

    /// Waits for acquisition status text while finding out when playback starts.
    private func checkAcquisitionProgressAndPlayback() {
        var sawStatus = false
        var captured = false
        var firstElapsed: String?
        var advanced = false
        let deadline = Date().addingTimeInterval(45)
        while Date() < deadline {
            if playerStatusShows(anyOf: ["Searching sources", "Downloading", "Verifying"]) {
                sawStatus = true
                if !captured {
                    attach("06-acquiring")
                    captured = true
                }
            }
            let elapsed = app.staticTexts["player.elapsed"]
            if elapsed.exists {
                if let firstElapsed {
                    if elapsed.label != firstElapsed {
                        advanced = true
                        break
                    }
                } else {
                    firstElapsed = elapsed.label
                }
            }
            Thread.sleep(forTimeInterval: 0.2)
        }
        XCTAssertTrue(sawStatus, "never saw acquisition progress status")
        XCTAssertTrue(advanced, "Fixture Song 1 never started playing")
        attach("07-fixture-playing")
    }

    // MARK: - Connection and sign-in helpers

    /// Connects to the address typed into the Connect form.
    private func connect(to address: String) {
        let field = app.textFields["connect.address"]
        replaceText(in: field, with: address, placeholder: "Server address")
        dismissSystemPromptIfNeeded()
        field.typeText("\n")
    }

    /// Replaces any existing text in a field by tapping at its right edge and deleting first.
    private func replaceText(in field: XCUIElement, with text: String, placeholder: String) {
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        let current = (field.value as? String) ?? ""
        if current.isEmpty || current == placeholder {
            field.tap()
            field.typeText(text)
            return
        }
        field.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.5)).tap()
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: current.count))
        field.typeText(text)
    }

    /// The result of tapping Connect.
    private enum ConnectOutcome {
        case signIn
        case certificate
        case timeout
    }

    /// Waits for either the sign-in form or the certificate sheet.
    private func waitForSignInOrCertificate(timeout: TimeInterval = 25) -> ConnectOutcome {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            dismissSystemPromptIfNeeded()
            if app.buttons["certificate.trust"].exists {
                return .certificate
            }
            if app.textFields["signin.username"].exists {
                return .signIn
            }
            Thread.sleep(forTimeInterval: 0.2)
        }
        return .timeout
    }

    /// Waits until the sign-in form appears.
    private func waitForSignIn(timeout: TimeInterval = 25) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            dismissSystemPromptIfNeeded()
            if app.textFields["signin.username"].exists {
                return
            }
            Thread.sleep(forTimeInterval: 0.2)
        }
        XCTFail("Sign In form did not appear")
    }

    /// Signs in with a username and password on the sign-in form, using the
    /// keyboard's Next and Go keys.
    private func signIn(username: String, password: String) {
        let usernameField = app.textFields["signin.username"]
        replaceText(in: usernameField, with: username, placeholder: "Username")
        usernameField.typeText("\n")
        let passwordField = app.secureTextFields["signin.password"]
        XCTAssertTrue(passwordField.waitForExistence(timeout: 5), "password field missing")
        XCTAssertTrue(
            waitUntil(timeout: 5) { passwordField.value(forKey: "hasKeyboardFocus") as? Bool == true },
            "username Return did not move to the password field"
        )
        passwordField.typeText(password)
        passwordField.typeText("\n")
        XCTAssertTrue(
            accountButton.waitForExistence(timeout: 25),
            "sign-in did not reach Home"
        )
    }

    /// The account toolbar button on the root screens.
    private var accountButton: XCUIElement {
        app.buttons["account.button"].firstMatch
    }

    /// The tab bar button with the given title.
    private func tabButton(_ title: String) -> XCUIElement {
        app.tabBars.buttons[title].firstMatch
    }

    /// Brings a launched app to Connect, signing out whatever account it was left with.
    private func ensureSignedOut() {
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline {
            dismissSystemPromptIfNeeded()
            if app.textFields["connect.address"].exists {
                return
            }
            let cancel = app.buttons["Cancel"].firstMatch
            if cancel.exists {
                cancel.tap()
                Thread.sleep(forTimeInterval: 0.5)
                continue
            }
            if accountButton.exists {
                signOut()
                return
            }
            Thread.sleep(forTimeInterval: 0.2)
        }
        XCTFail("app did not reach Connect or a signed-in screen")
    }

    /// Launches the app signed in to the test server, whatever account it was left with.
    ///
    /// It opens on the test server through the app's debug sign-in, clears the sign-in from later launches, then
    /// signs out and in through the screens. A signed-in screen does not tell which server it belongs to, and a
    /// test may not read or change another server's library.
    private func launchSignedIn(serverURL: String, user: String, password: String) throws {
        app.launchEnvironment = try signInEnvironment(serverURL: serverURL, user: user, password: password)
        app.launch()
        app.launchEnvironment = [:]
        ensureSignedOut()
        connectAndSignIn(serverURL: serverURL, user: user, password: password)
    }

    /// The app's debug sign-in variables for the test server.
    ///
    /// The key is made through the server's sign-in API with the test account's password, so the app opens on the
    /// test server whatever account it was left with: another account is neither read nor changed.
    private func signInEnvironment(serverURL: String, user: String, password: String) throws -> [String: String] {
        ["HS_SIGN_IN_URL": serverURL, "HS_SIGN_IN_KEY": try makeKey(serverURL: serverURL, user: user, password: password)]
    }

    /// Signs in to the server through its API, creates a device key and ends the temporary web session.
    private func makeKey(serverURL: String, user: String, password: String) throws -> String {
        struct Login: Decodable { let csrfToken: String }
        struct Created: Decodable { let secret: String }
        let base = URL(string: serverURL.trimmingCharacters(in: CharacterSet(charactersIn: "/")))!
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }

        let login = try send(session, to: base.appendingPathComponent("api/v1/auth/login"),
                              body: ["username": user, "password": password])
        guard login.response.statusCode == 200 else {
            throw failure("sign-in answered \(login.response.statusCode)")
        }
        let csrf = try JSONDecoder().decode(Login.self, from: login.body).csrfToken
        guard let cookie = login.response.value(forHTTPHeaderField: "Set-Cookie")?
            .split(separator: ";").first.map(String.init), cookie.hasPrefix("hs_session=") else {
            throw failure("sign-in answer had no hs_session cookie")
        }
        let headers = ["Cookie": cookie, "X-Hearthsound-CSRF": csrf]
        let created = try send(session, to: base.appendingPathComponent("api/v1/me/api-keys"),
                               headers: headers, body: ["name": "Hearthsound UI tests"])
        guard created.response.statusCode == 201 else {
            throw failure("creating a key answered \(created.response.statusCode)")
        }
        _ = try? send(session, to: base.appendingPathComponent("api/v1/auth/logout"), headers: headers)
        return try JSONDecoder().decode(Created.self, from: created.body).secret
    }

    /// One answer of the server's HTTP API.
    private struct Answer: Sendable {
        let response: HTTPURLResponse
        let body: Data
    }

    /// A box for the answer of one request sent from a test.
    private final class AnswerBox: @unchecked Sendable {
        var value: Result<Answer, Error>?
    }

    /// Sends one request to the server from the test runner and waits for its answer.
    private func send(
        _ session: URLSession,
        to url: URL,
        headers: [String: String] = [:],
        body: [String: String]? = nil
    ) throws -> Answer {
        var request = URLRequest(url: url, timeoutInterval: 20)
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
        let box = AnswerBox()
        let done = DispatchSemaphore(value: 0)
        session.dataTask(with: request) { data, response, error in
            if let error {
                box.value = .failure(error)
            } else if let response = response as? HTTPURLResponse {
                box.value = .success(Answer(response: response, body: data ?? Data()))
            } else {
                box.value = .failure(NSError(domain: "HearthsoundUITests", code: 1,
                                             userInfo: [NSLocalizedDescriptionKey: "no HTTP answer" + url.absoluteString]))
            }
            done.signal()
        }.resume()
        if done.wait(timeout: .now() + 25) == .timedOut {
            throw failure("no answer from \(url.absoluteString)")
        }
        return try box.value!.get()
    }

    /// An error for a test-side request that did not work.
    private func failure(_ message: String) -> NSError {
        NSError(domain: "HearthsoundUITests", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    /// Connects to the server from the Connect form and signs in, typing the address without its scheme.
    private func connectAndSignIn(serverURL: String, user: String, password: String) {
        let bareAddress = serverURL
            .replacingOccurrences(of: "https://", with: "")
            .replacingOccurrences(of: "http://", with: "")
        connect(to: bareAddress)
        waitForSignIn()
        signIn(username: user, password: password)
    }

    /// Signs out through the account sheet and returns to Connect.
    private func signOut() {
        let home = tabButton("Home")
        if home.exists {
            home.tap()
        }
        let account = accountButton
        XCTAssertTrue(account.waitForExistence(timeout: 15), "account button missing")
        account.tap()
        let signOutButton = app.buttons["account.signOut"]
        XCTAssertTrue(signOutButton.waitForExistence(timeout: 10), "Sign Out row missing")
        signOutButton.tap()
        let sheet = app.sheets["Sign Out?"]
        XCTAssertTrue(sheet.waitForExistence(timeout: 10), "Sign Out confirmation missing")
        let confirm = sheet.buttons["Sign Out"].firstMatch
        XCTAssertTrue(confirm.exists, "Sign Out confirm button missing")
        confirm.tap()
        XCTAssertTrue(
            app.textFields["connect.address"].waitForExistence(timeout: 25),
            "sign-out did not return to Connect"
        )
    }

    // MARK: - Search and player helpers

    /// Types a query into the search field and clears any old text.
    private func search(_ text: String) {
        let searchTab = tabButton("Search")
        if searchTab.exists {
            searchTab.tap()
        }
        let field = app.searchFields.firstMatch
        replaceText(in: field, with: text, placeholder: "Songs, Albums and Artists")
        dismissKeyboard()
    }

    /// Finds the song row whose accessibility label contains the title.
    private func songRow(titled title: String) -> XCUIElement {
        let predicate = NSPredicate(
            format: "identifier BEGINSWITH 'song.row.' AND label CONTAINS %@",
            title
        )
        return app.descendants(matching: .any).matching(predicate).firstMatch
    }

    /// Opens the full player from the mini player.
    private func openNowPlaying() {
        dismissKeyboard()
        let open = app.buttons["mini.open"]
        XCTAssertTrue(open.waitForExistence(timeout: 20), "mini player did not appear")
        open.tap()
        XCTAssertTrue(
            app.staticTexts["player.elapsed"].waitForExistence(timeout: 10),
            "full player did not open"
        )
    }

    /// Presses the keyboard's submit key to dismiss it when it is visible.
    private func dismissKeyboard() {
        let keyboard = app.keyboards.firstMatch
        guard keyboard.exists else { return }
        let buttons = keyboard.buttons
        for label in ["search", "Search", "return", "Return", "done", "Done", "go", "Go"] {
            let button = buttons[label]
            if button.exists {
                button.tap()
                waitUntil(timeout: 2) { !self.app.keyboards.firstMatch.exists }
                return
            }
        }
    }

    /// Pauses the current song in the open player, so the next pick from a list starts its own queue at once.
    private func pauseInPlayer() {
        let button = app.buttons["player.playPause"].firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 10), "play button missing")
        if button.label == "Pause" {
            button.tap()
            XCTAssertTrue(
                waitUntil(timeout: 5) { button.exists && button.label == "Play" },
                "playback did not pause"
            )
        }
    }

    /// Dismisses the full player.
    private func dismissPlayer() {
        let close = app.buttons["player.close"]
        if close.exists {
            close.tap()
        }
        waitUntil(timeout: 5) { !self.app.staticTexts["player.elapsed"].exists }
    }

    /// Whether the open player's status line contains one of the texts.
    ///
    /// Finds the line and reads it in one query. The line disappears when the song starts, so reading its label after
    /// a separate `exists` check fails when the song starts in between.
    private func playerStatusShows(anyOf texts: [String]) -> Bool {
        let line = NSPredicate(format: "identifier == 'player.status'")
        let text = NSCompoundPredicate(orPredicateWithSubpredicates: texts.map { text in
            NSPredicate(format: "label CONTAINS %@", text)
        })
        let predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [line, text])
        return app.staticTexts.matching(predicate).firstMatch.exists
    }

    /// Returns the elapsed time label while the player is open.
    private func elapsedLabel() -> String {
        let element = app.staticTexts["player.elapsed"]
        return element.exists ? element.label : ""
    }

    /// Waits until the elapsed time label changes from its first value.
    private func waitForElapsedToAdvance(timeout: TimeInterval) -> Bool {
        let elapsed = app.staticTexts["player.elapsed"]
        guard elapsed.waitForExistence(timeout: 10) else { return false }
        let initial = elapsed.label
        return waitUntil(timeout: timeout) { elapsed.exists && elapsed.label != initial }
    }

    // MARK: - Diagnostics helpers

    /// Reads a test-runner environment value from the process environment.
    private func environment(_ name: String) -> String? {
        ProcessInfo.processInfo.environment[name]
    }

    /// Taps the local-network permission alert's Allow button when it appears.
    private func dismissSystemPromptIfNeeded() {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let allow = springboard.buttons["Allow"]
        if allow.exists {
            allow.tap()
            return
        }
        let appAllow = app.alerts.buttons["Allow"]
        if appAllow.exists {
            appAllow.tap()
        }
    }

    /// Polls a condition with a real-time deadline.
    @discardableResult
    private func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() {
                return true
            }
            Thread.sleep(forTimeInterval: 0.2)
        }
        return condition()
    }

    /// Scrolls down until the element appears, at most the given swipes.
    private func scrollTo(_ element: XCUIElement, maxSwipes: Int) -> Bool {
        if element.waitForExistence(timeout: 2) {
            return true
        }
        for _ in 0..<maxSwipes {
            app.swipeUp(velocity: .fast)
            if element.exists {
                return true
            }
            Thread.sleep(forTimeInterval: 0.2)
        }
        return element.exists
    }

    /// Attaches a full-screen screenshot to the test result.
    private func attach(_ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// Adds the limited account, changes its password, checks its keys, switches back to admin, signs
    /// out and returns through Saved Accounts.
    func testAccounts() throws {
        continueAfterFailure = false
        guard let serverURL = environment("HS_URL"), !serverURL.isEmpty else {
            XCTFail("HS_URL is not set")
            return
        }
        let user = environment("HS_USER") ?? "admin"
        let password = environment("HS_PASSWORD") ?? ""
        try launchSignedIn(serverURL: serverURL, user: user, password: password)
        attach("accounts-admin-home")

        // Settings, Accounts, Add Account, sign in as limited.
        openAccounts()
        let add = app.buttons["accounts.add"].firstMatch
        scrollToHittable(add, maxSwipes: 10)
        XCTAssertTrue(add.exists, "Add Account row missing")
        add.tap()
        connect(to: serverURL)
        _ = waitForSignInOrCertificate()
        signIn(username: "limited", password: "hearthsound-test")
        XCTAssertTrue(accountButton.waitForExistence(timeout: 30), "adding limited did not sign in")
        attach("accounts-limited-home")

        // Change limited's password.
        openSettings()
        let passwordRow = app.buttons["account.password"].firstMatch
        XCTAssertTrue(passwordRow.waitForExistence(timeout: 10), "Password row missing")
        passwordRow.tap()
        let current = app.secureTextFields["password.current"]
        XCTAssertTrue(current.waitForExistence(timeout: 10), "password form missing")
        current.tap()
        current.typeText("hearthsound-test")
        app.secureTextFields["password.new"].tap()
        app.secureTextFields["password.new"].typeText("hearthsound-test-2")
        app.secureTextFields["password.repeat"].tap()
        app.secureTextFields["password.repeat"].typeText("hearthsound-test-2")
        app.buttons["password.submit"].tap()
        XCTAssertTrue(app.buttons["password.done"].waitForExistence(timeout: 20), "the password did not change")
        attach("accounts-password-changed")
        app.buttons["password.done"].tap()

        // The account has one API key, the app's own.
        let apiKeys = app.buttons["account.apiKeys"].firstMatch
        scrollToHittable(apiKeys, maxSwipes: 6)
        XCTAssertTrue(apiKeys.exists, "API Keys row missing")
        apiKeys.tap()
        let ownKeys = app.staticTexts.matching(
            NSPredicate(format: "identifier BEGINSWITH 'credentials.row.' AND label CONTAINS 'This Device'")
        )
        XCTAssertTrue(ownKeys.firstMatch.waitForExistence(timeout: 15), "no key is marked This Device")
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertEqual(ownKeys.count, 1, "expected exactly one key marked This Device")
        let allKeys = app.staticTexts.matching(NSPredicate(format: "identifier BEGINSWITH 'credentials.row.'"))
        XCTAssertEqual(allKeys.count, 1, "expected exactly one API key after the password change")
        attach("accounts-api-keys")
        app.navigationBars.buttons.element(boundBy: 0).tap()

        // Switch back to admin and find its playlist.
        let accounts = app.buttons["account.accounts"].firstMatch
        scrollToHittable(accounts, maxSwipes: 6)
        XCTAssertTrue(accounts.exists, "Accounts row missing")
        accounts.tap()
        // Accounts of earlier test runs stay listed, and a new account joins the end of the list, so
        // the admin of this run is the last admin row.
        for _ in 0..<12 {
            app.swipeUp(velocity: .fast)
            Thread.sleep(forTimeInterval: 0.2)
        }
        let adminRows = app.buttons.matching(
            NSPredicate(format: "identifier BEGINSWITH 'accounts.row.' AND label CONTAINS %@", user)
        )
        XCTAssertGreaterThan(adminRows.count, 0, "admin row missing")
        let admin = adminRows.element(boundBy: adminRows.count - 1)
        scrollToHittable(admin, maxSwipes: 12)
        admin.tap()
        XCTAssertTrue(accountButton.waitForExistence(timeout: 30), "switching back to admin did not finish")
        tabButton("Library").tap()
        let playlists = app.buttons["Playlists"].firstMatch
        XCTAssertTrue(playlists.waitForExistence(timeout: 15), "Playlists row missing")
        playlists.tap()
        let playlist = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS 'Test Playlist'")).firstMatch
        XCTAssertTrue(playlist.waitForExistence(timeout: 20), "Test Playlist missing for admin")
        attach("accounts-admin-library")

        // Sign out, pick limited under Saved Accounts, and arrive signed in.
        signOut()
        let saved = app.buttons.matching(
            NSPredicate(format: "identifier BEGINSWITH 'connect.saved.' AND label CONTAINS 'limited'")
        ).firstMatch
        for _ in 0..<12 {
            if saved.exists, saved.isHittable {
                break
            }
            app.swipeUp(velocity: .fast)
            Thread.sleep(forTimeInterval: 0.2)
        }
        XCTAssertTrue(saved.exists, "limited missing under Saved Accounts")
        saved.tap()
        XCTAssertTrue(accountButton.waitForExistence(timeout: 30), "picking limited did not sign in")
        attach("accounts-limited-again")
    }

    /// Scrolls down until the element can be tapped, up to the given number of swipes.
    private func scrollToHittable(_ element: XCUIElement, maxSwipes: Int = 8) {
        for _ in 0..<maxSwipes {
            if element.exists, element.isHittable {
                return
            }
            app.swipeUp(velocity: .fast)
            Thread.sleep(forTimeInterval: 0.2)
        }
    }

    /// Opens Settings from the tabs.
    private func openSettings() {
        let home = tabButton("Home")
        if home.exists {
            home.tap()
        }
        let account = accountButton
        XCTAssertTrue(account.waitForExistence(timeout: 15), "account button missing")
        account.tap()
    }

    /// Opens Settings, then Accounts.
    private func openAccounts() {
        openSettings()
        let accounts = app.buttons["account.accounts"].firstMatch
        scrollToHittable(accounts, maxSwipes: 6)
        XCTAssertTrue(accounts.exists, "Accounts row missing")
        accounts.tap()
    }
    /// Downloads a song, waits for its mark and removes the download again.
    func testDownload() throws {
        continueAfterFailure = false
        guard let serverURL = environment("HS_URL"), !serverURL.isEmpty else {
            XCTFail("HS_URL is not set")
            return
        }
        let user = environment("HS_USER") ?? "admin"
        let password = environment("HS_PASSWORD") ?? ""

        app.launchEnvironment = try signInEnvironment(serverURL: serverURL, user: user, password: password)
        app.launch()
        app.launchEnvironment = [:]
        ensureSignedOut()
        connectAndSignIn(serverURL: serverURL, user: user, password: password)

        search("Tone flac")
        let row = songRow(titled: "Tone flac")
        XCTAssertTrue(row.waitForExistence(timeout: 15), "Tone flac row did not appear")
        let menu = app.buttons.matching(
            NSPredicate(format: "identifier BEGINSWITH %@", "song.menu.")
        ).firstMatch
        XCTAssertTrue(menu.waitForExistence(timeout: 5), "song menu missing")
        menu.tap()
        let download = app.buttons["song.download"]
        XCTAssertTrue(download.waitForExistence(timeout: 5), "Download entry missing")
        download.tap()

        let mark = app.images.matching(
            NSPredicate(format: "identifier BEGINSWITH %@", "song.downloaded.")
        ).firstMatch
        XCTAssertTrue(mark.waitForExistence(timeout: 30), "downloaded mark did not appear")
        attach("download-mark")

        menu.tap()
        let remove = app.buttons["Remove Download"]
        XCTAssertTrue(remove.waitForExistence(timeout: 5), "Remove Download entry missing")
        remove.tap()
        XCTAssertTrue(waitUntil(timeout: 15) { !mark.exists }, "downloaded mark did not clear")
        attach("download-removed")

        tabButton("Library").tap()
        let downloadedRow = app.buttons["library.downloaded"]
        XCTAssertTrue(downloadedRow.waitForExistence(timeout: 10), "Downloaded row missing")
        downloadedRow.tap()
        XCTAssertTrue(
            app.staticTexts["No Downloads"].waitForExistence(timeout: 10),
            "Downloaded screen did not empty"
        )
        attach("download-empty")
    }

}
