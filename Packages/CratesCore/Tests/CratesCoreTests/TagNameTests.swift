import Foundation
import Testing
@testable import CratesCore

/// The 18 approved naming cases (ARCHITECTURE.md, D4). Cases 1–11 are rules of `TagName`; cases
/// 12–18 need a library and run against `Library`'s tag operations.
struct TagNameTests {
    private func same(_ a: String, _ b: String) throws -> Bool {
        try TagName.key(TagName.normalize(a)) == TagName.key(TagName.normalize(b))
    }

    private func scalars(_ text: String) -> [UInt32] { text.unicodeScalars.map(\.value) }

    // 1
    @Test func canonicalEquivalentFormsAreOneNameStoredAsNFC() throws {
        let nfc = "Caf\u{E9}", nfd = "Cafe\u{301}"
        #expect(try same(nfc, nfd))
        #expect(scalars(try TagName.normalize(nfd)) == scalars(nfc))
    }

    // 2
    @Test func caseIsIgnored() throws {
        #expect(try same("Beach", "beach"))
        #expect(try same("Beach", "BEACH"))
    }

    // 3
    @Test func fullCaseFoldingMatchesSharpS() throws {
        #expect(try same("Straße", "STRASSE"))
        #expect(try same("Straße", "strasse"))
        #expect(try same("STRASSE", "strasse"))
    }

    // 4
    @Test func foldingIsTheSameOnEveryLocale() throws {
        #expect(try same("Istanbul", "istanbul"))
        #expect(try !same("\u{130}stanbul", "istanbul")) // İ, dotted capital I
        #expect(try !same("\u{131}stanbul", "istanbul")) // ı, dotless small i
        #expect(try !same("\u{130}stanbul", "\u{131}stanbul"))
        // The key is computed with one fixed locale whatever the user's: a Turkish locale would fold
        // "I" to "ı" and "İ" to "i".
        #expect(TagName.key("I") == "i")
        #expect(TagName.key("\u{130}") != "i")
    }

    // 5
    @Test func widthIsIgnored() throws {
        #expect(try same("ＡＢＣ", "ABC"))
        #expect(try same("ｶﾒﾗ", "カメラ"))
        #expect(try same("ｶﾞ", "ガ")) // half-width voiced mark composes after folding
    }

    // 6
    @Test func otherCompatibilityFormsStayDistinct() throws {
        #expect(try !same("ﬁle", "file"))
        #expect(try !same("x²", "x2"))
        #expect(try !same("ﬀ", "ff"))
        #expect(try same("ﬁle", "ﬁLE")) // the letters around a ligature still fold
    }

    // 7
    @Test func accentsStayDistinctButAutocompleteFindsBoth() throws {
        #expect(try !same("Café", "Cafe"))
        #expect(try !same("Résumé", "Resume"))
        #expect(TagName.searchKey("Café") == TagName.searchKey("cafe"))
        let graph = TagGraph(tags: [
            1: tag(1, "Café"), 2: tag(2, "Cafe"), 3: tag(3, "Résumé"), 4: tag(4, "Resume"), 5: tag(5, "Beach"),
        ], edges: [])
        #expect(Set(graph.search("cafe").map(\.id)) == [1, 2])
        #expect(Set(graph.search("RESU").map(\.id)) == [3, 4])
    }

    // 8
    @Test func whitespaceIsTrimmedAndCollapsed() throws {
        #expect(try TagName.normalize("  Summer   Holiday  ") == "Summer Holiday")
        #expect(try TagName.normalize("Summer\u{A0}\u{3000}Holiday") == "Summer Holiday") // no-break, ideographic
        #expect(try TagName.normalize("Beach\n") == "Beach") // a pasted trailing newline
        #expect(try same(" Summer Holiday", "Summer  Holiday"))
        #expect(throws: TagName.Problem.empty) { try TagName.normalize("   ") }
        #expect(throws: TagName.Problem.empty) { try TagName.normalize("") }
    }

    // 9
    @Test func invisibleAndControlCharactersAreRefused() {
        #expect(throws: TagName.Problem.invalidCharacter("U+200B")) { try TagName.normalize("Ca\u{200B}t") }
        #expect(throws: TagName.Problem.invalidCharacter("U+FEFF")) { try TagName.normalize("\u{FEFF}Cat") }
        #expect(throws: TagName.Problem.invalidCharacter("U+202E")) { try TagName.normalize("Cat\u{202E}") }
        #expect(throws: TagName.Problem.invalidCharacter("U+000A")) { try TagName.normalize("Two\nLines") }
        #expect(throws: TagName.Problem.invalidCharacter("U+0009")) { try TagName.normalize("Tab\tInside") }
        #expect(throws: TagName.Problem.invalidCharacter("U+2028")) { try TagName.normalize("A\u{2028}B") }
        #expect(throws: TagName.Problem.invalidCharacter("U+00AD")) { try TagName.normalize("soft\u{AD}hyphen") }
        #expect(throws: TagName.Problem.invalidCharacter("U+FFFF")) { try TagName.normalize("non\u{FFFF}char") }
        // Joiners stay allowed (Persian and Indic text need ZWNJ).
        #expect(TagName.isValid("می\u{200C}خواهم"))
    }

    // 10
    @Test func emojiAreAcceptedAndCountedInScalars() throws {
        #expect(try TagName.normalize("👩‍💻") == "👩‍💻")
        #expect(try TagName.normalize("🏳️‍🌈") == "🏳️‍🌈")
        #expect(TagName.isValid("🏴\u{E0067}\u{E0062}\u{E0073}\u{E0063}\u{E0074}\u{E007F}")) // Scotland: tag characters
        #expect("👩‍💻".unicodeScalars.count == 3)
        #expect(TagName.isValid(String(repeating: "👩‍💻", count: 40)))              // 120 scalars
        #expect(throws: TagName.Problem.tooLong(length: 123)) { try TagName.normalize(String(repeating: "👩‍💻", count: 41)) }
    }

    // 11
    @Test func lengthIsLimitedTo120ScalarsAfterNFC() {
        #expect(TagName.isValid(String(repeating: "a", count: 120)))
        #expect(throws: TagName.Problem.tooLong(length: 121)) { try TagName.normalize(String(repeating: "a", count: 121)) }
        // 240 scalars as typed (NFD), 120 once composed: accepted.
        #expect(TagName.isValid(String(repeating: "e\u{301}", count: 120)))
        #expect(!TagName.isValid(String(repeating: "e\u{301}", count: 121)))
    }

    private func tag(_ id: Int64, _ name: String) -> CratesCore.Tag {
        CratesCore.Tag(id: id, name: name, color: nil, disambiguationParentID: nil, sortOrder: nil, createdAt: .now,
            aliases: [], shortName: nil, icon: nil, isCategory: false, isHidden: false)
    }
}

/// Cases 12–18: aliases, disambiguation, merges and existing duplicates, through the library.
struct TagNamingInLibraryTests {
    // 12
    @Test func anAliasEqualToAnotherTagsNameIsRefused() async throws {
        try await TagFixture.run { fixture in
            let library = fixture.library
            let beach = try await fixture.create("Beach")
            let seaside = try await fixture.create("Seaside")
            await #expect(throws: TagError.aliasIsName(alias: "BEACH", of: beach, tagName: "Beach")) {
                try await library.setTagAliases(seaside, to: ["BEACH"])
            }
        }
    }

    // 13
    @Test func anAliasEqualToAnotherTagsAliasIsRefused() async throws {
        try await TagFixture.run { fixture in
            let library = fixture.library
            let beach = try await fixture.create("Beach")
            let coast = try await fixture.create("Coast")
            _ = try await library.setTagAliases(beach, to: ["Shore"])
            await #expect(throws: TagError.aliasIsAlias(alias: "ＳＨＯＲＥ", of: beach, tagName: "Beach")) {
                try await library.setTagAliases(coast, to: ["ＳＨＯＲＥ"])
            }
        }
    }

    // 14
    @Test func anAliasEqualToTheTagsOwnNameIsIgnored() async throws {
        try await TagFixture.run { fixture in
            let beach = try await fixture.create("Beach")
            _ = try await fixture.library.setTagAliases(beach, to: ["beach", "Shore", "SHORE"])
            #expect(try await fixture.library.tagGraph()[beach]?.aliases == ["Shore"])
            #expect(try await fixture.count("SELECT COUNT(*) FROM tag_aliases") == 1)
        }
    }

    // 15
    @Test func renamingOntoAnotherTagsAliasIsRefusedAndOffersMerge() async throws {
        try await TagFixture.run { fixture in
            let beach = try await fixture.create("Beach")
            let coast = try await fixture.create("Coast")
            _ = try await fixture.library.setTagAliases(beach, to: ["Shore"])
            do {
                _ = try await fixture.library.renameTag(coast, to: "shore")
                Issue.record("rename succeeded")
            } catch let error as TagError {
                #expect(error == .nameIsAlias(name: "shore", of: beach, tagName: "Beach"))
                #expect(error.mergeCandidate == beach)
            }
        }
    }

    // 16
    @Test func disambiguatedDuplicatesAreAllowedOncePerParent() async throws {
        try await TagFixture.run { fixture in
            let library = fixture.library
            let planets = try await fixture.create("Planets")
            let elements = try await fixture.create("Elements")
            let planet = try await library.createTag(named: "Mercury", parent: planets, disambiguatedBy: planets).tagID!
            _ = try await library.createTag(named: "Mercury", parent: elements, disambiguatedBy: elements)
            await #expect(throws: TagError.duplicateName(name: "MERCURY", existing: planet, existingName: "Mercury")) {
                try await library.createTag(named: "MERCURY", parent: planets, disambiguatedBy: planets)
            }
            let graph = try await library.tagGraph()
            #expect(graph.displayName(of: planet) == "Mercury (Planets)")
        }
    }

    // 17
    @Test func mergingTagsWithOverlappingAliasesKeepsOneAndUndoRestoresBoth() async throws {
        try await TagFixture.run { fixture in
            let library = fixture.library
            let beach = try await fixture.create("Beach")
            let shore = try await fixture.create("Seashore")
            _ = try await library.setTagAliases(beach, to: ["Coast", "Strand"])
            // Alias names are per namespace, so "COAST" can't be another tag's alias at the same time:
            // the overlap is made in the database, as another app could have written it.
            try await fixture.execute("INSERT INTO tag_aliases (tag_id, alias) VALUES (\(shore), 'COAST'), (\(shore), 'Sand')")
            try await fixture.assign([shore], to: [1, 2])
            try await fixture.assign([beach], to: [2, 3])
            let before = try await fixture.tagTables()
            let change = try await library.mergeTag(shore, into: beach)
            let graph = try await library.tagGraph()
            #expect(graph[shore] == nil)
            #expect(graph[beach]?.aliases.sorted() == ["Coast", "Sand", "Seashore", "Strand"])
            #expect(try await fixture.filesWith(beach) == [1, 2, 3])
            try await library.restore(change.undo)
            #expect(try await fixture.tagTables() == before)
            try await library.restore(change.redo)
            #expect(try await library.tagGraph()[shore] == nil)
        }
    }

    // 18
    @Test func existingDuplicatesOpenButNewCollisionsAreRefusedAndRenamingOffersMerge() async throws {
        try await TagFixture.run { fixture in
            let library = fixture.library
            try await fixture.execute("""
                INSERT INTO tags (id, name, created_at) VALUES (1, 'Beach', 1), (2, 'beach', 2);
                INSERT INTO tag_closure VALUES (1, 1, 0), (2, 2, 0);
                """)
            let graph = try await library.tagGraph()
            #expect(graph.roots == [1, 2] || graph.roots == [2, 1])
            await #expect(throws: TagError.duplicateName(name: "BEACH", existing: 1, existingName: "Beach")) {
                try await library.createTag(named: "BEACH")
            }
            do {
                _ = try await library.renameTag(1, to: "BEACH")
                Issue.record("rename succeeded")
            } catch let error as TagError {
                #expect(error.mergeCandidate == 2)
            }
            // Renaming either away from the clash is fine.
            _ = try await library.renameTag(2, to: "Shore")
            #expect(try await library.tagGraph()[2]?.name == "Shore")
        }
    }

    @Test func namesAreStoredNormalised() async throws {
        try await TagFixture.run { fixture in
            let id = try await fixture.create("  Cafe\u{301}   au  lait ")
            let stored = try #require(try await fixture.library.tagGraph()[id]?.name)
            #expect(Array(stored.unicodeScalars) == Array("Caf\u{E9} au lait".unicodeScalars))
            await #expect(throws: TagError.invalidName(.invalidCharacter("U+200B"))) {
                try await fixture.library.createTag(named: "Ca\u{200B}t")
            }
        }
    }
}
