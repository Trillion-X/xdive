import AppKit
import MomentMaker
import MomentStage
import SwiftUI
import Testing
@testable import XdiveApp

/// Verifies the place for fun: Games first (Snake in 2 presses), all 23 games solo vs company note,
/// 45 songs (play, next, stop, loudness, Escape), and zero idle cost.
@Suite(.serialized) @MainActor struct FunPlaceTests {
    private final class MockSounds: MomentSounds {
        var level: Double = 1
        var active: [Int: (file: URL, loud: Double, loops: Bool)] = [:]
        var ids: Set<Int> { Set(active.keys) }
        var heldCalls = 0
        var setLoudCalls: [(Int, Double)] = []
        var letGoCalls: [Int] = []

        func hold(_ id: Int, file: URL, from: Double, to: Double?, back: Double, loud: Double, speed: Double, loops: Bool, round: Double?) -> Bool {
            heldCalls += 1
            active[id] = (file, loud, loops)
            return true
        }

        func setLoud(_ id: Int, loud: Double) {
            setLoudCalls.append((id, loud))
            if var cur = active[id] {
                cur.loud = loud
                active[id] = cur
            }
        }

        func letGo(_ id: Int) {
            letGoCalls.append(id)
            active[id] = nil
        }

        func letGo() {
            active = [:]
        }
    }

    @Test func all23GamesExistAndSoloVsMultiplayerNotesAreAccurate() throws {
        let packs = try #require(Moments.rows["packs"] as? [String: [String: Any]])
        let gamesPack = try #require(packs["games"])
        let gameIDs = try #require(gamesPack["moments"] as? [String])
        let moments = try #require(Moments.rows["moments"] as? [String: [String: Any]])

        #expect(gameIDs.count == 23, "expected 23 games, found \(gameIDs.count)")
        #expect(gameIDs.first == "window-snake", "Window snake must be first in Games")

        var soloCount = 0
        var multiplayerCount = 0
        for id in gameIDs {
            let raw = try #require(moments[id], "missing game row \(id)")
            let value = MomentValue(any: raw)
            let aloneNote = Moments.companyNote(for: value, hasCompany: false)
            let togetherNote = Moments.companyNote(for: value, hasCompany: true)
            #expect(togetherNote == nil, "\(id) should not warn when company is already here")

            let isMulti = raw["who"] as? String == "together" && ((raw["people"] as? [NSNumber])?.first?.intValue ?? 1) >= 2
            if isMulti {
                multiplayerCount += 1
                let note = try #require(aloneNote, "\(id) needs a one-sentence company note when alone")
                #expect(note.contains("friend") && note.contains("AI"), "\(id) note must mention friend or AI: \(note)")
                #expect(!note.contains("—"), "\(id) note must not use a long dash: \(note)")
                #expect(!note.contains("\n"), "\(id) note must be one plain sentence")
            } else {
                soloCount += 1
                #expect(aloneNote == nil, "solo game \(id) must not show a multiplayer note")
            }
        }
        #expect(soloCount == 15)
        #expect(multiplayerCount == 8)
    }

    @Test func gamesGroupComesFirstAndUnfoldedSoSnakeIsTwoPresses() async throws {
        let app = MadeUpApp()
        defer { app.forget() }
        app.answer = { question in
            if question["op"] as? String == "moments_find" {
                return [
                    "ok": true,
                    "groups": [
                        ["id": "wins", "name": "Wins", "home": false, "items": [["id": "cha-ching", "name": "Cha-ching", "words": "Sale"]]],
                        ["id": "games", "name": "Games", "home": false, "items": [
                            ["id": "window-snake", "name": "Window snake", "words": "Snake over your desktop"],
                            ["id": "sea-pong", "name": "Sea pong", "words": "Sea pong"],
                        ]],
                    ],
                ]
            }
            return ["ok": true]
        }
        let found = await app.moments.host.find(.moments(""))
        #expect(found.first?.id == "games", "Games must be the first group in the place for fun")
        #expect(found.first?.folded == false, "Games must be unfolded on open")
        #expect(found.first?.items.first?.id == "window-snake", "Window snake must be the first tile")
    }

    @Test func songsCatalogHas45PlayableFilesAndPlayerSupportsPlayNextStopLoudnessAndIdleZeroCost() throws {
        let playerDir = try #require(Moments.player)
        let tables = MomentTables(files: playerDir)
        let sounds = MockSounds()
        var changedCount = 0
        let songPlayer = MomentSongPlayer(
            sounds: sounds,
            onChanged: { changedCount += 1 },
            loadSongs: { MomentSongPlayer.catalog(rows: Moments.rows, tables: tables) }
        )

        // Idle before use: zero sounds, zero state changes.
        #expect(!songPlayer.isPlaying)
        #expect(sounds.heldCalls == 0)
        #expect(sounds.active.isEmpty)
        #expect(changedCount == 0)

        let all = songPlayer.songs
        #expect(all.count == 45, "expected 45 songs, found \(all.count)")
        for song in all {
            #expect(FileManager.default.fileExists(atPath: song.file.path), "missing song file for \(song.id)")
        }

        // Play first song
        songPlayer.togglePlay()
        #expect(songPlayer.isPlaying)
        #expect(songPlayer.current == all[0])
        #expect(sounds.active[MomentSongPlayer.pieceID]?.loops == true)
        #expect(sounds.active[MomentSongPlayer.pieceID]?.loud == 0.6)

        // Loudness updates live without restarting
        let beforeHoldCount = sounds.heldCalls
        songPlayer.loudness = 0.25
        #expect(sounds.heldCalls == beforeHoldCount)
        #expect(sounds.active[MomentSongPlayer.pieceID]?.loud == 0.25)

        // Next advances to second song
        let second = songPlayer.next()
        #expect(second == all[1])
        #expect(songPlayer.current == all[1])

        // Wrapping at end goes back to index 0
        #expect(songPlayer.play(all[44]))
        #expect(songPlayer.next() == all[0])

        // Stop clears everything
        songPlayer.stop()
        #expect(!songPlayer.isPlaying)
        #expect(songPlayer.current == nil)
        #expect(sounds.active.isEmpty)
    }

    @Test func escapeAndStopEndPlayingSongsToo() throws {
        let playerDir = try #require(Moments.player)
        let tables = MomentTables(files: playerDir, own: FileManager.default.temporaryDirectory)
        let song = try #require(MomentSongPlayer.catalog(rows: Moments.rows, tables: tables).first)
        let app = MadeUpApp()
        defer { app.forget() }
        #expect(!app.moments.isOn)
        #expect(app.moments.songs.play(song))
        #expect(app.moments.isOn, "isOn must be true while a song plays so Escape stops it")
        #expect(app.moments.stops(escape(50)), "Escape must stop a playing song")
        #expect(!app.moments.songs.isPlaying)
        #expect(!app.moments.isOn)
    }
}
