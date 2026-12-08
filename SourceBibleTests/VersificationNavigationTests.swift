// VersificationNavigationTests.swift
// SourceBibleTests
//
// 1.0.2 «правильне місце» — a verse NUMBER is not a key across translations (ADR-028):
// RST/UBIO number the Psalter like the LXX (Ps 22 = Heb/KJV Ps 23), and KJV/ASV/NASB fold
// the psalm title into verse 1. Every surface that crosses translations must hop through
// verse_org. These tests pin the hops the 1.0.2 fixes rely on:
//   • F02 — commentaries (index in ORG coordinates, ADR-027 Інваріант 1);
//   • F01 — translation switch, bookmark/note taps, reading position;
//   • quote note blocks keep their translation and still decode 1.0/1.0.1 data.
//
// Runs against the BUNDLED databases (test host = the app). A missing DB must FAIL, not
// skip — a check that silently doesn't run reports a false "all good".
// Expected values measured 2026-12-03 on the 1.0.1 bundle DBs; the same cases gate the
// data build in scripts/verify_commentary_alignment.py and verify_parallel_alignment.py.

import Foundation
import Testing
@testable import SourceBible

@MainActor
struct VersificationNavigationTests {

    private let db = DatabaseService.shared

    // MARK: F02 — commentary anchor (reader verse → org)

    @Test func commentaryAnchorHopsTheLXXPsalterByAChapter() throws {
        try #require(db.isAvailable)
        let a = try #require(db.commentaryAnchor(bookId: "PSA", chapter: 51, verse: 3,
                                                 translation: "UBIO"))
        #expect(a.bookId == "PSA" && a.chapter == 52 && a.verse == 3)   // «Чого хвалишся злом»
        let r = try #require(db.commentaryAnchor(bookId: "PSA", chapter: 22, verse: 1,
                                                 translation: "RST"))
        #expect(r.chapter == 23 && r.verse == 1)                         // «Господь — Пастырь мой»
    }

    @Test func commentaryAnchorSkipsAFoldedSuperscription() throws {
        try #require(db.isAvailable)
        // KJV Ps 51:1 maps to Heb 51:1–2 (title) AND 51:3 (text): the anchor is the text.
        let a = try #require(db.commentaryAnchor(bookId: "PSA", chapter: 51, verse: 1,
                                                 translation: "KJV"))
        #expect(a.chapter == 51 && a.verse == 3)
    }

    @Test func commentaryAnchorDoesNotShiftUnshiftedVerses() throws {
        try #require(db.isAvailable)
        // Opposite-error controls: a rule that shifts everything fails here.
        let ps = try #require(db.commentaryAnchor(bookId: "PSA", chapter: 23, verse: 1,
                                                  translation: "KJV"))
        #expect(ps.chapter == 23 && ps.verse == 1)
        let jn = try #require(db.commentaryAnchor(bookId: "JHN", chapter: 3, verse: 16,
                                                  translation: "UBIO"))
        #expect(jn.bookId == "JHN" && jn.chapter == 3 && jn.verse == 16)
    }

    @Test func loadCommentaryReturnsThePsalmTheReaderIsReading() throws {
        try #require(db.isCommentaryDbAvailable)
        let ubio = try #require(db.loadCommentary(bookId: "PSA", chapter: 51, verse: 3,
                                                  translation: "UBIO", source: "Spurgeon-TOD"))
        #expect(ubio.text.hasPrefix("Why boastest thou"),
                "UBIO Ps 51:3 = Heb 52:3; got: \(ubio.text.prefix(40))")
        let rst = try #require(db.loadCommentary(bookId: "PSA", chapter: 50, verse: 3,
                                                 translation: "RST", source: "Calvin"))
        #expect(rst.text.hasPrefix("Have mercy upon me"),
                "RST Ps 50:3 = Heb 51:3; got: \(rst.text.prefix(40))")
        let kjv = try #require(db.loadCommentary(bookId: "PSA", chapter: 51, verse: 1,
                                                 translation: "KJV", source: "Spurgeon-TOD"))
        #expect(kjv.text.hasPrefix("Have mercy upon me"))
    }

    @Test func availableSourcesFollowTheHop() throws {
        try #require(db.isCommentaryDbAvailable)
        // Raw RST 22:1 has no Spurgeon section (Heb 22:1 is the title of another psalm's
        // numbering); through verse_org it is Heb 23:1 — «The Lord is my shepherd».
        let sources = db.commentarySourcesAvailable(bookId: "PSA", chapter: 22, verse: 1,
                                                    translation: "RST")
        #expect(sources.contains("Spurgeon-TOD"))
    }

    @Test func sectionRangeIsShownInTheReadersNumbering() throws {
        try #require(db.isAvailable)
        // Header label: a section stored at Heb 52:3 must read "51:3" for an UBIO reader.
        let r = try #require(db.readerRef(orgBookId: "PSA", orgChapter: 52, orgVerse: 3,
                                          translation: "UBIO"))
        #expect(r.chapter == 51 && r.verse == 3)
    }

    // MARK: F01 — verse hop between translations (switch, bookmarks, notes, position)

    @Test func hopMovesTheLXXPsalterToTheEnglishNumbering() throws {
        try #require(db.isAvailable)
        #expect(ReaderViewModel.hop("PSA|22|1", from: "UBIO", to: "KJV")?.verseId == "PSA|23|1")
        #expect(ReaderViewModel.hop("PSA|51|1", from: "KJV", to: "RST")?.verseId == "PSA|50|3")
        #expect(ReaderViewModel.hop("PSA|50|3", from: "RST", to: "KJV")?.verseId == "PSA|51|1")
    }

    @Test func hopLeavesUnshiftedVersesAlone() throws {
        try #require(db.isAvailable)
        #expect(ReaderViewModel.hop("JHN|3|16", from: "KJV", to: "UBIO")?.verseId == "JHN|3|16")
        #expect(ReaderViewModel.hop("GEN|1|1", from: "UBIO", to: "KJV")?.verseId == "GEN|1|1")
        #expect(ReaderViewModel.hop("PSA|23|1", from: "KJV", to: "ASV")?.verseId == "PSA|23|1")
    }

    // MARK: F01 — reading position keeps its translation

    @Test func readingPositionRoundTripsItsTranslation() throws {
        let suite = "VersificationNavigationTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = UserDefaultsReadingPositionStore(defaults: defaults)

        store.save(ReadingPosition(bookId: "PSA", chapter: 22, verseAnchorId: "PSA|22|1",
                                   translationId: "UBIO"))
        #expect(store.load()?.translationId == "UBIO")

        // A position saved by 1.0/1.0.1 has no translation key → nil (restored as-is).
        defaults.removeObject(forKey: AppStorageKeys.lastReadTranslationId)
        #expect(store.load()?.translationId == nil)
        #expect(store.load()?.verseAnchorId == "PSA|22|1")
    }

    // MARK: Quote note blocks — translation stored, old data still decodes

    @Test func quoteBlockKeepsItsTranslation() throws {
        let q = QuoteBlockContent(theologianId: "calvin", verseId: "PSA|50|3",
                                  text: "Have mercy upon me.", translationId: "RST")
        let data = try JSONEncoder().encode(q)
        let back = try JSONDecoder().decode(QuoteBlockContent.self, from: data)
        #expect(back.translationId == "RST")
    }

    @Test func quoteBlockFromOneZeroOneDecodesWithoutTranslation() throws {
        // Exact shape 1.0/1.0.1 wrote (no translationId key) — must not fail to decode,
        // or the note editor would drop the quote card.
        let legacy = #"{"theologianId":"calvin","verseId":"PSA|50|3","text":"Have mercy"}"#
        let q = try JSONDecoder().decode(QuoteBlockContent.self, from: Data(legacy.utf8))
        #expect(q.translationId == nil)
        #expect(q.verseId == "PSA|50|3")
    }
}
