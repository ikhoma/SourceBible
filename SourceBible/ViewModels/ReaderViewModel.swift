// ReaderViewModel.swift
// SourceBible

import Foundation
import Combine
import UIKit   // UIWindowScene — bottom safe-area inset for studySheetHeight

@MainActor
class ReaderViewModel: ObservableObject {

    // MARK: - Published State

    // Placeholder until init() Task loads real books from DB.
    // Uses BibleBookNames so the placeholder respects the active locale even before DB loads.
    @Published var currentBook: BibleBook = BibleBook(
        id: "GEN",
        name:      BibleBookNames.full(for: "GEN"),
        nameShort: BibleBookNames.short(for: "GEN"),
        testament: .old,
        chapterCount: 50
    )
    @Published var currentChapter: Int = 1
    @Published var currentTranslation: Translation = .defaultTranslation

    @Published var verses: [BibleVerse] = []
    @Published var isLoading: Bool = false
    /// Перший розділ після холодного старту вже показано. На відміну від `isLoading`
    /// (вмикається на КОЖЕН розділ) — перемикається один раз і назавжди. Його слухає
    /// LaunchGate, щоб прибрати лого запуску.
    @Published private(set) var hasLoadedInitialChapter: Bool = false
    @Published var errorMessage: String? = nil

    // Bottom Sheet
    @Published var selectedVerse: BibleVerse? = nil
    @Published var selectedWord: BibleWord? = nil
    @Published var selectedSegment: VerseSegment? = nil // segment from VerseTextView long press
    @Published var bottomSheetMode: BottomSheetMode = .verse

    /// Set by navigateToPreviousVerse / navigateToNextVerse before changing selectedVerse.
    /// ReaderView reads this to choose the scroll animation:
    ///   .tap      → .snappy spring (direct manipulation feel)
    ///   .chevron  → .easeInOut    (sequential traversal feel)
    /// Reset to .tap after each scroll so taps always get the spring.
    var verseScrollIntent: VerseScrollIntent = .tap

    /// Incremented on every tapVerse() call and every chevron navigation, even when
    /// selectedVerse.id is unchanged (re-tap of the same verse).
    /// ReaderView observes this instead of selectedVerse.id so re-tapping a verse
    /// always re-scrolls it back above the sheet if the user has scrolled away.
    @Published var verseScrollTrigger: Int = 0


    // Pickers — use a single sheet slot to avoid "only one sheet supported" warning
    @Published var activeSheet: ActiveSheet? = nil

    var isBookPickerPresented: Bool {
        get { activeSheet == .bookPicker }
        set { activeSheet = newValue ? .bookPicker : nil }
    }
    var isTranslationPickerPresented: Bool {
        get { activeSheet == .translationPicker }
        set { activeSheet = newValue ? .translationPicker : nil }
    }
    var isBottomSheetPresented: Bool {
        get { activeSheet == .verse }
        set { activeSheet = newValue ? .verse : nil }
    }

    // Strong's
    @Published var strongsEntry: StrongsEntry? = nil
    @Published var isLoadingStrongs: Bool = false

    // Highlights (via unified UserDataStore)
    let store: UserDataStoreProtocol
    /// verseId → HighlightColor.rawValue for the current chapter + translation.
    @Published var highlightColors: [String: String] = [:] {
        didSet {
            // ⛔ bug-044 — THIS is the only thing that can make a cached page stale.
            //
            // `pageVersesCache` is keyed "book|chapter|translation", so a chapter or
            // translation change cannot invalidate anything: entries for other keys are
            // simply never read. The one value baked into the cached `BibleVerse` but
            // absent from the key is `highlightColor` — so the cache must die exactly
            // when the highlight map changes, and at no other time.
            //
            // Hooking the property (not the call sites) makes this hold for EVERY source
            // of change — the reader's own palette, and edits arriving from the Notes or
            // Bookmarks screens.
            //
            // The `!=` guard is what makes it work: `loadChapter()` reassigns this map on
            // every page settle, and without the comparison every settle would still wipe
            // the cache — the original bug under a new name.
            if highlightColors != oldValue {
                pageVersesCache.removeAll()
                pageVersesCacheOrder.removeAll()
            }
        }
    }

    // Reading-position persistence (spec-reader-resume-position.md).
    private let positionStore: ReadingPositionStore
    /// Armed by init() on launch when a saved position / last bookmark should be
    /// restored. ReaderView scrolls the matching verse to the top once verses load,
    /// then clears it. nil → no restore pending (scroll stays at chapter top).
    @Published var pendingRestoreAnchorId: String?
    /// Last verse recorded as the reading anchor; flushed to positionStore (debounced).
    private var lastReadingAnchorId: String?
    /// Reading-mode capture sink: each verse row reports its GLOBAL top (window Y) here as
    /// the user scrolls. Plain (NOT @Published) so continuous scroll never re-evaluates the
    /// heavy reader body. `captureTopVerseUnderToolbar()` reduces this to the single verse
    /// sitting just under the toolbar when scrolling settles.
    private var verseGlobalTops: [String: CGFloat] = [:]
    private var positionSaveTask: Task<Void, Never>?

    // MARK: - Analytics (injected from view layer on appear)
    var sessionTracker: SessionTracker = .noop
    /// Analytics service — injected in ReaderView .task (Slice 3: translationSwitched, highlights).
    var analytics: any AnalyticsService = NoopAnalytics.shared

    // MARK: - Data

    // Computed — DatabaseService.shared is NOT accessed until first method call,
    // so Preview init doesn't trigger sqlite3_open_v2 on launch
    private var db: DatabaseService { DatabaseService.shared }
    @Published var allBooks: [BibleBook] = []
    @Published var availableTranslations: [Translation] = []
    /// Translation-native book names: bookId → (long, short, sortOrder).
    /// Loaded on init and whenever the translation changes.
    @Published var translationBookNames: [String: (long: String, short: String, order: Int)] = [:]

    // MARK: - Init

    init(store: UserDataStoreProtocol,
         positionStore: ReadingPositionStore = UserDefaultsReadingPositionStore()) {
        self.store         = store
        self.positionStore = positionStore
        self.highlightColors = store.highlightColors(translation: Translation.defaultTranslation.id)

        // Previews: use sample data instantly, no DB access
        #if DEBUG
        if ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1" {
            allBooks             = BibleBook.sampleBooks
            availableTranslations = [.kjv]
            verses               = BibleVerse.sampleVerses
            isLoading            = false
            hasLoadedInitialChapter = true
            return
        }
        #endif

        // Don't block the main thread at launch — schedule DB load after app becomes responsive
        isLoading = true
        Task { [weak self] in
            guard let self else { return }
            self.allBooks              = self.db.loadBooks()
            self.availableTranslations = self.db.loadTranslations()
            // A stored id may name a translation this build doesn't ship (NASB after a
            // TestFlight → App Store update). Forget it, so the launch falls back to the
            // language default (UK → UBIO, else KJV) and Settings shows no dead id.
            // Only with a real DB — without one loadTranslations() is just [KJV].
            if self.db.isAvailable {
                self.positionStore.forgetTranslationIds(
                    notIn: Set(self.availableTranslations.map(\.id)))
            }
            // Restore the launch translation. The store resolves WHICH id to use
            // from `translationLaunchBehavior` — the Settings pick (.fixed, the
            // default) or the last translation the user switched to (.lastUsed).
            // An unknown id (translation removed from the DB between builds) falls
            // through to `Translation.defaultTranslation`, same as before.
            if let savedId = self.positionStore.launchTranslationId(),
               let match = self.availableTranslations.first(where: { $0.id == savedId }) {
                self.currentTranslation = match
            }
            self.translationBookNames  = self.db.loadBookNames(for: self.currentTranslation.id)
            self.restoreLaunchPosition()
            self.loadChapter()
        }
    }

    // MARK: - Reading position (resume)

    /// Resolves the launch target from the saved behavior and applies it to
    /// currentBook/currentChapter, arming pendingRestoreAnchorId. Falls back to
    /// Genesis 1:1 when there is nothing to restore. Runs inside init on MainActor.
    private func restoreLaunchPosition() {
        func genesis() {
            currentBook = allBooks.first { $0.id == "GEN" } ?? allBooks.first ?? currentBook
            currentChapter = 1
            pendingRestoreAnchorId = nil
        }

        let target: ReadingPosition?
        switch positionStore.launchBehavior {
        case .resume:       target = positionStore.load()
        case .lastBookmark: target = mostRecentBookmarkPosition() ?? positionStore.load()
        }

        guard var t = target else { genesis(); return }
        // F01: the position (or bookmark) is numbered in the translation it was saved
        // under; the launch translation may differ (`.fixed` mode, a bookmark from another
        // translation). Hop through verse_org. nil source = legacy → as-is, no guessing.
        if let src = t.translationId, src != currentTranslation.id {
            let probe = t.verseAnchorId ?? "\(t.bookId)|\(t.chapter)|1"
            if let ref = Self.hop(probe, from: src, to: currentTranslation.id) {
                t = ReadingPosition(bookId: ref.bookId, chapter: ref.chapter,
                                    verseAnchorId: t.verseAnchorId == nil ? nil : ref.verseId,
                                    translationId: currentTranslation.id)
            }
        }
        guard let book = allBooks.first(where: { $0.id == t.bookId }) else {
            genesis(); return
        }
        currentBook = book
        currentChapter = max(1, min(t.chapter, book.chapterCount))
        // Restore the anchor only if it belongs to the (possibly clamped) chapter.
        if let anchor = t.verseAnchorId, anchor.hasPrefix("\(book.id)|\(currentChapter)|") {
            // Cover exception: if the target is the very top of a chapter that shows a
            // book cover (chapter 1, covers enabled), resume like a fresh chapter open —
            // leave the scroll at the natural top so the cover is shown, rather than
            // pinning verse 1 under the toolbar. Only verse 1 triggers this; any deeper
            // verse still pins under the toolbar as usual.
            let coverShown = currentChapter == 1
                && !UserDefaults.standard.bool(forKey: AppStorageKeys.hideBookCovers)
            if coverShown && anchor == "\(book.id)|1|1" {
                pendingRestoreAnchorId = nil
            } else {
                pendingRestoreAnchorId = anchor
            }
        } else {
            pendingRestoreAnchorId = nil
        }
    }

    /// Most-recently-created bookmark → its first verse as a ReadingPosition.
    /// `store.bookmarks()` is ordered created_at DESC, so `.first` is the newest.
    private func mostRecentBookmarkPosition() -> ReadingPosition? {
        guard let bm = store.bookmarks().first,
              let vid = bm.verseIds.first,
              let parsed = Self.parseVerseId(vid) else { return nil }
        return ReadingPosition(bookId: parsed.bookId, chapter: parsed.chapter, verseAnchorId: vid,
                               translationId: bm.verseTranslations[vid])
    }

    /// Parse a compound verse ID "BOOK|chapter|verse" → (bookId, chapter).
    static func parseVerseId(_ id: String) -> (bookId: String, chapter: Int)? {
        let parts = id.split(separator: "|")
        guard parts.count == 3, let ch = Int(parts[1]) else { return nil }
        return (String(parts[0]), ch)
    }

    /// Record the reading anchor (top-visible verse in reading mode, or the focused
    /// verse in Study Mode) and persist it (debounced). No-ops for a verse outside the
    /// current chapter — guards stale scroll callbacks fired during a chapter switch.
    func noteReadingAnchor(_ verseId: String) {
        guard verseId.hasPrefix("\(currentBook.id)|\(currentChapter)|") else { return }
        lastReadingAnchorId = verseId
        let book = currentBook.id, chapter = currentChapter, tid = currentTranslation.id
        positionSaveTask?.cancel()
        positionSaveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled, let self else { return }
            self.positionStore.save(ReadingPosition(bookId: book, chapter: chapter,
                                                    verseAnchorId: verseId, translationId: tid))
        }
    }

    /// Reading-mode row-top sink. Cheap by design: it only stores the row's global top.
    /// The reduction to a single anchor happens on scroll-idle (or flush), NOT per frame,
    /// so the heavy reader body is never re-evaluated by scrolling.
    func noteVerseTopFrame(_ minY: CGFloat, for verseId: String) {
        verseGlobalTops[verseId] = minY
    }

    /// Record the verse the reader currently sees at the top and persist it.
    /// Winner = the verse CROSSING the toolbar line (top at/above the line, bottom still
    /// below it) — i.e. the verse still visible at the top stays "current" until it has
    /// scrolled off entirely, at which point the next one takes over. Falls back to the
    /// first verse below the line when none crosses it (e.g. at the very top, where the
    /// cover/heading occupies the line). Restore then pins that verse's TOP to the same
    /// line, so a slightly-scrolled verse comes back as itself, not the next one.
    /// No-ops in Study Mode (anchor there is `selectedVerse`) and while a restore is pending.
    func captureTopVerseUnderToolbar() {
        guard activeSheet != .verse,
              pendingRestoreAnchorId == nil,
              toolbarBottomY > 0 else { return }
        let line = toolbarBottomY
        var bestId: String?

        // Preferred: the verse straddling the toolbar line. Among any straddlers pick the
        // lowest one (largest top) — the verse actually at the top of the reading area.
        var straddleTop = -CGFloat.greatestFiniteMagnitude
        for verse in verses {
            guard let minY = verseGlobalTops[verse.id] else { continue }
            let bottom = minY + (verseHeights[verse.id] ?? 0)
            if minY <= line, bottom > line, minY > straddleTop {
                straddleTop = minY
                bestId = verse.id
            }
        }

        // Fallback: nothing crosses the line → first verse below it.
        if bestId == nil {
            var bestMinY = CGFloat.greatestFiniteMagnitude
            for verse in verses {
                guard let minY = verseGlobalTops[verse.id], minY >= line, minY < bestMinY else { continue }
                bestMinY = minY
                bestId = verse.id
            }
        }

        if let id = bestId { noteReadingAnchor(id) }
    }

    /// Immediately persist the last known reading position (e.g. on scenePhase
    /// background), bypassing the debounce so a background kill doesn't lose it.
    func flushReadingPosition() {
        captureTopVerseUnderToolbar()   // fold in the current on-screen top before saving
        positionSaveTask?.cancel()
        positionStore.save(ReadingPosition(bookId: currentBook.id,
                                           chapter: currentChapter,
                                           verseAnchorId: lastReadingAnchorId,
                                           translationId: currentTranslation.id))
    }

    // MARK: - Computed

    /// Short book abbreviation for the toolbar pill — uses translation-native short name when available.
    var currentBookShortName: String {
        BibleBookNames.spacedShort(
            translationBookNames[currentBook.id]?.short ?? BibleBookNames.short(for: currentBook.id)
        )
    }

    /// Translation-native short name for any book ID, falling back to BibleBookNames.
    func shortBookName(for bookId: String) -> String {
        BibleBookNames.spacedShort(
            translationBookNames[bookId]?.short ?? BibleBookNames.short(for: bookId)
        )
    }

    var chapterTitle: String { "\(currentBookShortName) \(currentChapter)" }

    /// Full chapter heading shown at the top of the reader — "Psalm 23" for Psalms, "Chapter 5" for everything else.
    /// Derives the heading word from the current translation's language so it's always native to the translation.
    var chapterHeading: String { chapterHeading(for: currentChapterRef) }

    /// Heading for an arbitrary chapter page. Takes a `ChapterRef`, not a bare chapter
    /// number: since the pager crosses book boundaries (ADR-026 amendment 2026-08-17) an
    /// adjacent page may belong to ANOTHER book, and the Psalms special case has to follow
    /// that page's book — not `currentBook`.
    func chapterHeading(for ref: ChapterRef) -> String {
        let lang = currentTranslation.language
        if ref.book.id == "PSA" {
            switch lang {
            case "ru", "uk": return "Псалом \(ref.chapter)"
            default:         return "Psalm \(ref.chapter)"
            }
        } else {
            switch lang {
            case "ru": return "Глава \(ref.chapter)"
            case "uk": return "Розділ \(ref.chapter)"
            default:   return "Chapter \(ref.chapter)"
            }
        }
    }

    var oldTestamentBooks: [BibleBook] { allBooks.filter { $0.testament == .old } }
    var newTestamentBooks: [BibleBook] { allBooks.filter { $0.testament == .new } }

    // MARK: - Canonical word↔segment mapping & clickability (ADR-016 amendment 2026-06-22)

    /// Extracts the numeric part from a Strong's ID: "H835a" → "835", "G2316" → "2316".
    func baseStrongsNumber(_ id: String) -> String {
        let s = id.drop(while: { !$0.isNumber })
        return String(s.prefix(while: { $0.isNumber }))
    }

    /// Resolves a segment Strong's ID to the Macula base number, applying the NASB extended
    /// override map when needed. e.g. "S9238" → "3887" (nasbExtendedOverride["9238"] = "3887").
    /// Falls back to the plain base number when no override exists.
    func resolvedMaculaBase(_ segStrongsId: String) -> String {
        let base = baseStrongsNumber(segStrongsId)
        #if APPSTORE
        return base     // no NASB in this build → no H9000+ numbers to translate
        #else
        return Self.nasbExtendedOverride[base] ?? base
        #endif
    }

    /// True when this Macula word is clickable in the Original pill.
    ///
    /// Per-translation gate (ADR-016 amendment 2026-06-22): a word is clickable iff it
    /// participates in the canonical word↔segment mapping for the DISPLAYED translation,
    /// i.e. the translation tags its Strong's number. Particles/affixes fall out naturally
    /// (their own Strong's is never tagged by a translation). Replaces the NASB-set + morph
    /// fallback gate — measurement showed NASB gives no coverage advantage.
    func isClickable(_ word: BibleWord) -> Bool {
        clickableWordIDs.contains(word.id)
    }

    /// One tagged translation segment matched to its Macula word.
    struct WordSegmentPair {
        let word: BibleWord
        let segment: VerseSegment
    }

    /// Canonical per-verse mapping — single source of truth for clickability, navigation,
    /// highlight and the Word-tab title. Tagged segments of the displayed translation matched
    /// to Macula words, in translation reading order, occurrence-indexed (consume-in-order by
    /// resolvedMaculaBase, which still applies nasbExtendedOverride so NASB H9000+ numbers
    /// resolve). Words whose Strong's the translation never tags (particles/affixes) are absent.
    var verseWordSegmentPairs: [WordSegmentPair] {
        guard let segments = selectedVerse?.parsed?.segments,
              let words = selectedVerse?.words else { return [] }

        // Pool Macula words by base number, preserving original order for consume-in-order.
        var pool: [String: [BibleWord]] = [:]
        for word in words {
            guard let sid = word.strongsId else { continue }
            pool[baseStrongsNumber(sid), default: []].append(word)
        }

        var cursor: [String: Int] = [:]
        var pairs: [WordSegmentPair] = []
        var seen: Set<String> = []
        for seg in segments where !seg.strongs.isEmpty {
            for rawId in seg.strongs {
                let base = resolvedMaculaBase(rawId)
                let idx = cursor[base, default: 0]
                if let bucket = pool[base], idx < bucket.count {
                    let word = bucket[idx]
                    cursor[base] = idx + 1
                    if !seen.contains(word.id) {
                        pairs.append(WordSegmentPair(word: word, segment: seg))
                        seen.insert(word.id)
                    }
                }
            }
        }
        return pairs
    }

    /// Ids of clickable words in the Original pill.
    ///
    /// Normal path: words the DISPLAYED translation tags with a Strong's number
    /// (canonical word↔segment mapping, ADR-016). Particles/affixes fall out.
    ///
    /// CHEAT MODE (ADR-016 amendment): when the translation tags NOTHING for this
    /// verse — e.g. a Strong's-less translation like UBIO (Ohienko) — the gate has
    /// no input, so instead of leaving every word dead, fall back to making every
    /// original word that HAS a lexicon entry (non-nil strongsId) directly tappable.
    /// Tap opens the lexicon from Macula's own Strong's; cross-highlight of the
    /// translation word is simply absent (no pairing possible) — acceptable.
    /// Triggers only when the pair set is empty, so translations WITH Strong's
    /// (KJV/ASV/NASB/RST) are unaffected — no regression on their tuned Original screen.
    var clickableWordIDs: Set<String> {
        let paired = Set(verseWordSegmentPairs.map { $0.word.id })
        guard paired.isEmpty else { return paired }
        guard let words = selectedVerse?.words else { return [] }
        return Set(words.filter { $0.strongsId != nil }.map { $0.id })
    }

    /// Clickable words in translation reading order — drives <> word navigation.
    var translationOrderedClickableWords: [BibleWord] {
        verseWordSegmentPairs.map { $0.word }
    }

    /// Words the ‹ › chevrons traverse in word mode.
    ///
    /// Normal path: canonical word↔segment pairs in TRANSLATION order (ADR-016).
    /// CHEAT-MODE fallback (ADR-016 amendment, mirrors `clickableWordIDs`): when the
    /// displayed translation tags nothing for this verse (Strong's-less UBIO/Ohienko),
    /// traverse the Macula words that have a lexicon entry in ORIGINAL-language order —
    /// so a word page opened from the Original pill can still be walked word-by-word.
    var wordNavSequence: [BibleWord] {
        let pairs = verseWordSegmentPairs
        let raw = pairs.isEmpty ? verseWordsWithStrongs : pairs.map { $0.word }
        // bug-054: upgrade each raw token to its slot-merged word so ‹› navigation shows the
        // same composed word OriginalWordsView/long-press do, not a bare un-merged morpheme.
        // Dedup by merged id — two raw tokens of the same slot could in principle each carry
        // a Strong's tag and would otherwise show up as two identical stops.
        let lookup = BibleWord.slotMergedLookup(selectedVerse?.words ?? [])
        var seen: Set<String> = []
        var merged: [BibleWord] = []
        for w in raw {
            let m = lookup[w.id] ?? w
            if seen.insert(m.id).inserted { merged.append(m) }
        }
        return merged
    }

    /// True when the DISPLAYED translation has no Strong's tagging for the focused
    /// verse (e.g. UBIO/Ohienko) while the original words are loaded. Gates the
    /// Word-tab support CTA. Requires words to be loaded so tagged translations
    /// don't flash the CTA while `loadWordsForSelectedVerse()` is in flight.
    var translationLacksStrongsMapping: Bool {
        guard let v = selectedVerse, !v.words.isEmpty else { return false }
        return verseWordSegmentPairs.isEmpty
    }

    /// Kept for backward compatibility — prefer translationOrderedClickableWords for navigation.
    var verseWordsWithStrongs: [BibleWord] {
        selectedVerse?.words.filter { $0.strongsId != nil } ?? []
    }

    /// Translation text for the currently selected word/segment — shown as the Word tab header title.
    /// Priority: (1) selectedSegment.text (already translation text), (2) lookup matching ParsedVerse
    /// segment by base Strong's number (handles H835a ↔ H835 sub-entry mismatch),
    /// (3) fallback to BibleWord.text.
    var selectedWordDisplayText: String? {
        if let seg = selectedSegment {
            let t = seg.text.trimmingCharacters(in: .whitespaces)
            if !t.isEmpty { return t }
        }
        if let word = selectedWord,
           let seg = verseWordSegmentPairs.first(where: { $0.word.id == word.id })?.segment {
            let t = seg.text.trimmingCharacters(in: .whitespaces)
            if !t.isEmpty { return t }
        }
        return selectedWord?.text.trimmingCharacters(in: .whitespaces)
    }

    var isCurrentVerseHighlighted: Bool {
        guard let v = selectedVerse else { return false }
        return highlightColors[v.id] != nil
    }

    // MARK: - Study Mode geometry (spec-study-mode-redesign.md R1/R3)
    //
    // Lives in the VM (not ReaderView @State) because the sheet detent must be
    // applied INSIDE VerseBottomSheetView: presentation-modifier arguments
    // captured in the presenting view's .sheet content closure go stale (the
    // closure is not re-evaluated when the presenter's @State changes), while
    // the sheet's own body re-renders on every vm change.

    /// **Джерело правди для обох зазорів навколо припнутої картки.**
    /// Дорівнює внутрішньому вертикальному падінгу рядка вірша
    /// (`VerseRow`: `.padding(.vertical, 12)`). Рядки стоять у `VStack(spacing: 0)`,
    /// тож увесь вертикальний ритм дає цей падінг — а отже над карткою лежить рівно
    /// стільки ж порожнечі (нижній падінг попереднього рядка), скільки й під нею
    /// (верхній падінг наступного).
    ///
    /// Наслідок: зазор ≤ цього значення показує ЛИШЕ порожнечу; більший — починає
    /// відкривати ТЕКСТ сусіднього вірша. Це кількісно пояснює емпіричну нотатку
    /// ADR-021 «при 16 визирав сливер ~4 pt»: 16 − 12 = 4.
    /// ⛔ Міняти лише разом із падінгом у `VerseRow` — інакше зв'язок розсинхронізується.
    ///
    /// ⚠️ На iOS 18 зазори сидять РІВНО на цій межі. Стара нотатка ADR-021 згадує
    /// ще й ±1 px хитавицю висоти, через яку сливер мигтів: теоретично вона може
    /// дати субпіксельний проблиск і тут. На iPhone 16 Pro / iOS 18 не відтворилось,
    /// але це перше місце для підозри, якщо десь помітиш мигтіння під карткою.
    static let verseRowVerticalPadding: CGFloat = 12

    /// Видимий зазор між НИЗОМ картки припнутого вірша і реальним верхом sheet'а.
    static var sheetGap: CGFloat {
        if #available(iOS 26, *) { return 8 } else { return verseRowVerticalPadding }
    }
    /// Visible gap between the bottom of the toolbar and the pinned verse top.
    /// Separate from `sheetGap` because the references differ: the sheet's frame
    /// top is exact, but `toolbarBottomY` (NavBarBottomReader) is the nav-bar
    /// FRAME bottom, which sits ~4 pt below the visible floating capsule. So a
    /// 16-below-frame gap reads as ~20 below the visible toolbar. With the
    /// deterministic StudyScrollApplier this knob now maps 1:1 to on-screen pt.
    /// (debug 2026-06-16: [SCROLL] confirmed the card lands exactly at
    /// toolbarBottom+gap; perceived gap was ~4 pt larger → 16−4 = 12.)
    ///
    /// ⚠️ Значення нижче вже НЕ те, що описано вище — воно розділене по платформах.
    /// iOS 26 лишається 0: тулбар ПЛАВАЮЧИЙ, його фрейм лежить ~4 pt нижче видимої
    /// капсули (тобто 0 уже читається як зазор), а scroll-edge блюр ховає те, що
    /// проїжджає під ним. iOS 18: бар СУЦІЛЬНИЙ, фрейм == видимий край, блюру немає —
    /// тому зазор задається явно й дорівнює тому самому падінгу рядка, що й знизу.
    static var toolbarGap: CGFloat {
        if #available(iOS 26, *) { return 0 } else { return verseRowVerticalPadding }
    }
    /// Поправка UIKit: sheet із кастомним detent'ом лягає ВИЩЕ, ніж
    /// `containerHeight − detentHeight`, тобто виходить вищим за задане значення.
    /// Видимий зазор = `sheetGap + detentTopOffset − Δ`, тож щоб зазор дорівнював
    /// `sheetGap`, тут має стояти рівно Δ.
    ///
    /// ⚠️ Значення НЕ константа платформи — заміряно 2026-08-01 (bug-031):
    /// iOS 26.5/iPhone 17 = 16.8, iOS 18.0/iPhone 16 Pro = 34.0. Тому воно більше
    /// не хардкодиться, а вимірюється в рантаймі — див. `SheetDetentCalibration`.
    static var detentTopOffset: CGFloat { SheetDetentCalibration.offset }

    /// Global (window) Y of the navigation bar's BOTTOM edge, read from UIKit.
    /// The iOS 26 floating toolbar does NOT reduce the SwiftUI safe area, so a
    /// SwiftUI GeometryReader only ever saw the status bar and the pinned verse
    /// landed UNDER the toolbar. Reading the real `UINavigationBar` frame is the
    /// ground truth (mirrors the web prototype's explicit `headerHeight`).
    @Published var toolbarBottomY: CGFloat = 0

    /// Where the pinned verse's TOP lands: `toolbarGap` below the toolbar bottom.
    var pinnedTopAnchorY: CGFloat { toolbarBottomY + Self.toolbarGap }

    /// Measured intrinsic heights of verse rows, keyed by verse id. Each row writes
    /// its height once (it doesn't change with scroll). Stored PER-ID — not as a
    /// single "selected height" — because `onGeometryChange` does NOT re-fire when a
    /// row becomes selected (its height is unchanged), so a selection-gated single
    /// value never updated on tap and the sheet stayed at the fallback size.
    /// Plain (not @Published) to avoid a re-render storm on long chapters; the read
    /// below is driven by `selectedVerse` (which IS @Published) instead.
    private var verseHeights: [String: CGFloat] = [:]

    /// Record a row's measured height. Cheap, idempotent.
    ///
    /// `verseHeights` is intentionally NOT @Published (avoids a re-render storm on
    /// long chapters). The design relied on `selectedVerse` (which IS @Published)
    /// to drive the `studySheetHeight` recompute — which works only when the row is
    /// already measured BEFORE selection (the in-reader tap and warm cross-ref
    /// paths). When the verse is selected BEFORE its row is laid out — opening a
    /// verse from Search in another chapter/book, where a tab switch + deferred
    /// Task present the sheet before the freshly-loaded rows measure — the late
    /// height write published nothing, so the sheet stayed stuck at the
    /// `screenH * 0.45` pre-measurement fallback (the "~50% snap" bug; worst on
    /// huge chapters like Ps 119 where the layout pass is slow).
    ///
    /// Fix: when the row that just measured IS the selected verse, publish once so
    /// `studySheetHeight` recomputes and the detent applier resizes to the real
    /// height. Gated to the selected id → at most one extra render per selection,
    /// so the no-@Published rationale above still holds.
    func setVerseHeight(_ height: CGFloat, for id: String) {
        guard height > 0, abs((verseHeights[id] ?? 0) - height) > 0.5 else { return }
        verseHeights[id] = height
        if id == selectedVerse?.id {
            objectWillChange.send()
        }
    }

    /// Intrinsic height of the currently selected verse (0 until measured). Combined
    /// with `pinnedTopAnchorY` it yields the verse's pinned bottom with NO feedback
    /// loop, so `studySheetHeight` resolves once to its final value.
    var pinnedVerseHeight: CGFloat {
        guard let id = selectedVerse?.id else { return 0 }
        return verseHeights[id] ?? 0
    }

    /// Full screen height in points.
    private var screenHeight: CGFloat {
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }.first
        return scene?.screen.bounds.height ?? 874
    }

    /// Single detent height for the Study Mode sheet, measured from the very
    /// bottom of the screen (matches UIKit custom-detent semantics observed
    /// on device): sheet top lands `sheetGap` below the pinned verse bottom.
    /// Clamped: never below 30% (very long verse) nor above 85% of the screen.
    var studySheetHeight: CGFloat {
        let screenH = screenHeight
        // Intrinsic geometry: pinned verse bottom = fixed top anchor + verse height.
        // Neither input depends on the live scroll offset, so this resolves ONCE to
        // its final value — no feedback loop, no chasing a moving target.
        guard toolbarBottomY > 0, pinnedVerseHeight > 0 else { return screenH * 0.45 }  // pre-measurement
        let verseBottom = pinnedTopAnchorY + pinnedVerseHeight
        let h = screenH - verseBottom - Self.sheetGap - Self.detentTopOffset
        return min(max(h, screenH * 0.30), screenH * 0.85)
    }

    /// Bottom scroll inset for Study Mode — the room reserved BELOW the pin point.
    /// This is NOT the sheet height: it must be large enough that even the chapter's
    /// LAST verse (no content beneath it) can scroll up until its top reaches
    /// `pinnedTopAnchorY`. The whole area below the pin (`screenH − anchor`) is always
    /// enough; the surplus over the sheet is invisible (scroll is locked and it sits
    /// behind the sheet). Using `studySheetHeight` here was the bug — roughly half the
    /// room the last verses need, so they could not reach the top.
    var studyScrollRoom: CGFloat {
        let screenH = screenHeight
        guard toolbarBottomY > 0 else { return screenH }   // generous pre-measurement
        return screenH - pinnedTopAnchorY
    }

    // MARK: - Study Mode navigation state
    //
    // Single source of truth for the toolbar <> chevrons in Study Mode
    // (spec-study-mode-redesign.md R5). Mirrors what used to live in
    // VerseBottomSheetView (isPrevDisabled / isNextDisabled).
    // No cross-chapter traversal: disabled at chapter boundaries (N2).

    /// True when the toolbar "previous" chevron should be disabled in Study Mode.
    var navPrevDisabled: Bool {
        if bottomSheetMode == .verse {
            guard let v = selectedVerse else { return true }
            return verses.first?.id == v.id
        } else {
            guard let w = selectedWord else { return true }
            return wordNavSequence.first?.id == w.id
        }
    }

    /// True when the toolbar "next" chevron should be disabled in Study Mode.
    var navNextDisabled: Bool {
        if bottomSheetMode == .verse {
            guard let v = selectedVerse else { return true }
            return verses.last?.id == v.id
        } else {
            guard let w = selectedWord else { return true }
            return wordNavSequence.last?.id == w.id
        }
    }

    var currentVerseHighlightColor: HighlightColor? {
        guard let v = selectedVerse, let raw = highlightColors[v.id] else { return nil }
        return HighlightColor(rawValue: raw)
    }

    // MARK: - Navigation

    func navigateTo(book: BibleBook, chapter: Int) {
        currentBook = book
        currentChapter = chapter
        isBookPickerPresented = false
        loadChapter()
    }

    func selectTranslation(_ translation: Translation, source: String = "picker") {
        // Capture `from` BEFORE assignment so we can compare (spec §C: fire only if from != to).
        let fromId = currentTranslation.id
        // F01: where the reader is, in the OLD numbering, before anything changes.
        // Study Mode → the focused verse; reading mode → the verse under the toolbar.
        let studyVerseId = activeSheet == .verse ? selectedVerse?.id : nil
        if studyVerseId == nil { captureTopVerseUnderToolbar() }
        let chapterPrefix = "\(currentBook.id)|\(currentChapter)|"
        let readingAnchor = lastReadingAnchorId.flatMap { $0.hasPrefix(chapterPrefix) ? $0 : nil }
        let anchorId = studyVerseId ?? readingAnchor ?? "\(chapterPrefix)1"

        applyTranslation(translation)
        isTranslationPickerPresented = false

        // F01: the same NUMBER in another translation can be another passage (RST/UBIO
        // Ps 22 = KJV Ps 23) — hop through verse_org instead of keeping book/chapter.
        let target: BookmarkVerseResolver.Ref? = fromId == translation.id
            ? nil
            : Self.hop(anchorId, from: fromId, to: translation.id)
                ?? Self.hop(chapterPrefix + "1", from: fromId, to: translation.id)
        if let target, let book = allBooks.first(where: { $0.id == target.bookId }) {
            currentBook = book
            currentChapter = max(1, min(target.chapter, book.chapterCount))
        }
        loadChapter()

        if let studyVerseId {
            // Study Mode: re-focus the same passage (also refreshes the verse text and
            // the Original words for the new translation). Word selection belonged to
            // the old translation's segments, so it is dropped like on any re-focus.
            let focusId = target?.verseId ?? studyVerseId
            navigateToVerse(id: focusId, source: .translationSwitch)
        } else if let target, target.verseId != anchorId {
            // Reading mode: pin the mapped verse under the toolbar, the same mechanism as
            // the launch restore. Verse 1 of a covered chapter stays at the natural top.
            let coverShown = target.verse == 1 && currentChapter == 1
                && !UserDefaults.standard.bool(forKey: AppStorageKeys.hideBookCovers)
            pendingRestoreAnchorId = coverShown ? nil : target.verseId
        }
        // Analytics: discrete translation_switched (low-volume, high-value; via analytics directly).
        if fromId != translation.id {
            analytics.track(.translationSwitched(from: fromId, to: translation.id, source: source))
        }
    }

    /// Translations pill (idea A, 1.0.2): open the reader in another translation on the
    /// same passage, with «‹ Назад» back to where the user was. The back entry carries
    /// the OLD translation; `crossRefBack()` restores it.
    func openInTranslation(_ translationId: String) {
        guard activeSheet == .verse,
              let current = selectedVerse,
              translationId != currentTranslation.id,
              let translation = availableTranslations.first(where: { $0.id == translationId })
        else { return }
        crossRefBackStack.append(CrossRefBackEntry(verseId: current.id,
                                                   translationId: currentTranslation.id))
        Haptics.lightTransition()
        selectTranslation(translation, source: "parallels")
    }

    /// Current translation + names + the `.lastUsed` launch record. Shared by the picker
    /// path and the back-stack restore. The on-screen translation is what reopens.
    private func applyTranslation(_ translation: Translation) {
        currentTranslation = translation
        translationBookNames = db.loadBookNames(for: translation.id)
        // Record for TranslationLaunchBehavior.lastUsed. Written unconditionally
        // (not only when fromId != id) so the very first launch after flipping the
        // mode still has a value even if the user re-picks the same translation.
        positionStore.saveLastUsedTranslation(translation.id)
    }

    /// One verse id from `from`'s numbering into `to`'s (verse_org, ADR-028), via the
    /// shared resolver. nil when unparseable or when `to` has no counterpart (merge gap).
    static func hop(_ verseId: String, from: String, to: String) -> BookmarkVerseResolver.Ref? {
        guard case let .verse(ref)? = BookmarkVerseResolver.resolve(
            verseId: verseId, savedIn: from, activeTranslation: to) else { return nil }
        return ref
    }

    // MARK: - Chapter sequence across the whole canon (ADR-026 amendment 2026-08-17)
    //
    // ux-020: reading straight through used to stop at the last chapter of a book — the
    // reader then had to open the picker and hunt for the next one. The page unit is no
    // longer "chapter number inside the current book" but a `ChapterRef` addressed by a
    // GLOBAL chapter ordinal over the canon, so Mal 4 → Mat 1 is just the next page.
    //
    // Order comes from `allBooks` (`ORDER BY num`, canonical). ⛔ Not `book_name.sort_order`
    // (ADR-018) — all five shipped translations are the same Protestant canon and that
    // column feeds search ordering. If a translation with a DIFFERENT book order is ever
    // added, this sequence must switch to `sort_order`, or the pager will walk the wrong way.

    /// One page of the reader: which book, which chapter of it.
    struct ChapterRef: Equatable {
        let book: BibleBook
        let chapter: Int
    }

    /// Books that form the paging sequence.
    ///
    /// ⛔ Falls back to the CURRENT book alone while `allBooks` is still empty — it loads
    /// asynchronously after init, and the reader renders before that lands. Without this
    /// fallback the cold-launch pager asks for a page the sequence cannot yet describe,
    /// `hosting(for:)` returns nil, `setViewControllers` is never called, and the reader
    /// shows a BLANK page with both chevrons disabled until an unrelated state change
    /// happens to re-run `updateUIViewController` (caught in review 2026-08-17, before
    /// merge). The fallback is exactly the pre-ux-020 behaviour: bounds = this book.
    private var sequenceBooks: [BibleBook] {
        allBooks.contains(where: { $0.id == currentBook.id }) ? allBooks : [currentBook]
    }

    /// Cached prefix sums of `chapterCount`, rebuilt when the sequence changes identity.
    private var chapterOffsetsCache: (bookIds: [String], offsets: [Int], total: Int)?

    private var chapterOffsets: (offsets: [Int], total: Int) {
        let ids = sequenceBooks.map(\.id)
        if let cache = chapterOffsetsCache, cache.bookIds == ids {
            return (cache.offsets, cache.total)
        }
        var offsets: [Int] = []
        var running = 0
        offsets.reserveCapacity(sequenceBooks.count)
        for book in sequenceBooks {
            offsets.append(running)
            running += book.chapterCount
        }
        chapterOffsetsCache = (ids, offsets, running)
        return (offsets, running)
    }

    /// Every chapter of the canon, in order (1 189 for the Protestant 66).
    var totalChapterCount: Int { chapterOffsets.total }

    var currentChapterRef: ChapterRef { ChapterRef(book: currentBook, chapter: currentChapter) }

    /// Position of a chapter in the canon-wide sequence; nil for an unknown book.
    func globalChapterIndex(bookId: String, chapter: Int) -> Int? {
        let books = sequenceBooks
        guard let bookIdx = books.firstIndex(where: { $0.id == bookId }) else { return nil }
        let book = books[bookIdx]
        guard chapter >= 1, chapter <= book.chapterCount else { return nil }
        return chapterOffsets.offsets[bookIdx] + (chapter - 1)
    }

    var currentGlobalChapterIndex: Int {
        if let index = globalChapterIndex(bookId: currentBook.id, chapter: currentChapter) {
            return index
        }
        // Transient inconsistency only: `currentBook` and `currentChapter` are two separate
        // @Published properties, so a commit that changes both is observable for an instant
        // as (new book, old chapter) — e.g. Matthew/150 while leaving Ps 150. Clamp INTO the
        // current book. ⛔ Never fall back to 0: index 0 is a VALID page (Genesis 1), so the
        // pager would quietly slide the reader to the start of the Bible and the next swipe
        // would persist that as the reading position (caught in review 2026-08-17).
        return globalChapterIndex(bookId: currentBook.id, chapter: 1) ?? 0
    }

    /// Inverse hop: which book+chapter sits at this position. nil outside the canon —
    /// that nil is what makes the pager stop cleanly at Gen 1 and Rev 22.
    func chapterRef(atGlobalIndex index: Int) -> ChapterRef? {
        let books = sequenceBooks
        let (offsets, total) = chapterOffsets
        guard index >= 0, index < total, !books.isEmpty else { return nil }
        // Binary search for the last book whose offset is <= index.
        var low = 0, high = books.count - 1, found = 0
        while low <= high {
            let mid = (low + high) / 2
            if offsets[mid] <= index { found = mid; low = mid + 1 } else { high = mid - 1 }
        }
        let book = books[found]
        return ChapterRef(book: book, chapter: index - offsets[found] + 1)
    }

    /// Canon ends are hard stops (product decision 2026-08-17): no Rev 22 → Gen 1 wrap,
    /// because an accidental swipe landing in Genesis costs more than the yearly-plan
    /// convenience it would buy.
    var canGoPrevChapter: Bool { currentGlobalChapterIndex > 0 }
    var canGoNextChapter:  Bool { currentGlobalChapterIndex < totalChapterCount - 1 }

    /// Jump to a page by its canon-wide position — the single entry point the pager and
    /// the chevrons share, so crossing a book boundary works identically on both paths
    /// (and on the iOS 18 legacy reader, which has no pager at all).
    func goToChapter(globalIndex index: Int) {
        guard let ref = chapterRef(atGlobalIndex: index) else { return }
        if ref.book.id != currentBook.id { currentBook = ref.book }
        currentChapter = ref.chapter
        loadChapter()
    }

    /// State-only commit of a page the pager has ALREADY rendered (ADR-026 hard rule:
    /// `loadChapter()`'s `@Published` re-map is deferred one runloop tick by the caller,
    /// never run during the settle). Carries the book because a swipe can settle in the
    /// next one (ux-020).
    func commitPagedChapter(_ ref: ChapterRef) {
        if ref.book.id != currentBook.id { currentBook = ref.book }
        currentChapter = ref.chapter
    }

    func prevChapter() {
        guard canGoPrevChapter else { return }
        goToChapter(globalIndex: currentGlobalChapterIndex - 1)
    }

    func nextChapter() {
        guard canGoNextChapter else { return }
        goToChapter(globalIndex: currentGlobalChapterIndex + 1)
    }

    // MARK: - Cross-Reference Back Stack (ADR-024)

    /// Stack of verse IDs representing the cross-ref navigation history.
    /// Top of the stack (last element) is the most recent origin.
    /// Session-scoped: cleared when the sheet is dismissed.
    @Published private(set) var crossRefBackStack: [CrossRefBackEntry] = []

    /// Stacked sheet «усі входження» (ADR-041 частина 3–4). Живе у VM, а не у View,
    /// бо «‹ Назад» з читанки мусить відкрити його знову з тим самим станом.
    @Published var renderingsSheet: RenderingsSheetState?

    /// True when the back stack has at least one entry (i.e. user followed at least one cross-ref).
    var canCrossRefBack: Bool { !crossRefBackStack.isEmpty }

    /// Follow a cross-reference link from within the open bottom sheet.
    /// Pushes the current verse onto the back stack before navigating.
    func followCrossReference(to verseId: String) {
        navigateToVerse(id: verseId, source: .crossRef)
    }

    /// Navigate back one step in the cross-ref history.
    /// Pops the previous verse from the stack and navigates to it.
    func crossRefBack() {
        guard let previous = crossRefBackStack.popLast() else { return }
        // The step away switched translation (Translations pill) → switch back first.
        // `previous.verseId` is numbered in that translation, so no hop is needed: set
        // it directly and reload, then navigate.
        if let tid = previous.translationId, tid != currentTranslation.id,
           let translation = availableTranslations.first(where: { $0.id == tid }) {
            let fromId = currentTranslation.id
            applyTranslation(translation)
            loadChapter()
            analytics.track(.translationSwitched(from: fromId, to: tid, source: "back"))
        }
        navigateToVerse(id: previous.verseId, source: .back)
        // ADR-041 ч.4: перехід був з аркуша входжень — повертаємо слово і сам аркуш
        // з тим самим фільтром і прокруткою.
        if let ord = previous.wordSegOrd { reselectWord(taggedOrdinal: ord) }
        if let sheet = previous.renderingsSheet {
            Task { [weak self] in
                await Task.yield()   // дати Study Mode завершити перехід до презентації
                self?.renderingsSheet = RenderingsSheetState(reopening: sheet)
            }
        }
    }

    /// Тап по вірші в аркуші входжень (ADR-041 ч.4): аркуш закривається, читанка
    /// переходить на вірш, а в back-stack кладеться поточний вірш РАЗОМ зі станом
    /// аркуша — «‹ Назад» відкриє його знову.
    func followRenderingOccurrence(to verseId: String, returnTo sheet: RenderingsSheetState) {
        var ord: Int?
        if let seg = selectedSegment, let segments = selectedVerse?.parsed?.segments {
            ord = segments.filter { !$0.strongs.isEmpty }.firstIndex(where: { $0.id == seg.id })
        }
        renderingsSheet = nil
        navigateToVerse(id: verseId, source: .crossRef,
                        returnSheet: sheet, returnWordOrd: ord)
    }

    /// Знову вибирає слово у поточному вірші за № сегмента з Strong's (seg_ord).
    private func reselectWord(taggedOrdinal: Int) {
        guard let verse = selectedVerse,
              let tagged = verse.parsed?.segments.filter({ !$0.strongs.isEmpty }),
              taggedOrdinal < tagged.count else { return }
        tapWord(tagged[taggedOrdinal], in: verse)
    }

    /// Clear the back stack — called from onDismiss so the next sheet entry starts fresh.
    func resetCrossRefStack() {
        crossRefBackStack.removeAll()
        renderingsSheet = nil
    }

    /// Navigate to a specific verse by its compound ID "BOOK|chapter|verse" (e.g. "ROM|5|1").
    /// Switches book/chapter if needed, then scrolls to the verse and opens the bottom sheet.
    func navigateToVerse(id verseId: String) {
        navigateToVerse(id: verseId, source: .fresh)
    }

    /// Cross-tab entry (bookmarks, notes) with the translation the id is numbered in (F01).
    /// - Same / unknown translation → as before.
    /// - Counterpart exists in the open translation → go there (same passage).
    /// - Merge gap (the open translation has no such verse) → open it in its own
    ///   translation rather than the neighbouring verse at the same number.
    func navigateToVerse(id verseId: String, numberedIn translationId: String?) {
        guard let translationId, translationId != currentTranslation.id else {
            navigateToVerse(id: verseId, source: .fresh); return
        }
        if let ref = Self.hop(verseId, from: translationId, to: currentTranslation.id) {
            navigateToVerse(id: ref.verseId, source: .fresh); return
        }
        if let own = availableTranslations.first(where: { $0.id == translationId }) {
            let fromId = currentTranslation.id
            applyTranslation(own)
            loadChapter()
            analytics.track(.translationSwitched(from: fromId, to: own.id, source: "gap"))
        }
        navigateToVerse(id: verseId, source: .fresh)
    }

    /// Navigate to a specific verse by its compound ID "BOOK|chapter|verse" (e.g. "ROM|5|1").
    /// Switches book/chapter if needed, then scrolls to the verse and opens the bottom sheet.
    private func navigateToVerse(id verseId: String, source: VerseNavSource,
                                 returnSheet: RenderingsSheetState? = nil,
                                 returnWordOrd: Int? = nil) {
        let parts = verseId.split(separator: "|")
        guard parts.count == 3,
              let chapter = Int(parts[1]) else { return }
        let bookId = String(parts[0])

        var needsLoad = false

        // Switch book if needed
        if bookId != currentBook.id {
            if let book = allBooks.first(where: { $0.id == bookId }) {
                currentBook = book
                needsLoad = true   // book changed → verses belong to different book
            }
        }
        // Switch chapter if needed
        if chapter != currentChapter {
            currentChapter = chapter
            needsLoad = true
        }
        if needsLoad {
            loadChapter()
        }

        // Select the target verse, load Macula words, and open the bottom sheet.
        // loadWordsForSelectedVerse() is required here — navigateToVerse() skips
        // the normal tapVerse() path that loads words for the Original tab.
        if let verse = verses.first(where: { $0.id == verseId }) {
            // ADR-024: manage back stack BEFORE updating selectedVerse, using the
            // success branch only (so a failed lookup doesn't pollute the stack).
            switch source {
            case .fresh:
                // New entry point — reset the back stack for a clean session.
                crossRefBackStack.removeAll()
            case .crossRef:
                // Push the current verse (if the sheet is open and a verse is selected)
                // so the user can navigate back to it.
                if activeSheet == .verse, let current = selectedVerse, current.id != verseId {
                    crossRefBackStack.append(CrossRefBackEntry(
                        verseId: current.id,
                        renderingsSheet: returnSheet,
                        wordSegOrd: returnSheet == nil ? nil : returnWordOrd))
                }
                // Хаптика: перехід по перехресному — це стрибок в інше місце Біблії,
                // а не крок по сусідніх віршах. Тому impact, а не selection: те саме
                // трактування, що й у «тап по вірші → Study Mode» — зміна контексту.
                Haptics.lightTransition()
            case .back:
                // Stack was already popped by crossRefBack() — nothing to do here.
                // Хаптика така сама, як і на шляху «вперед»: повернення — теж стрибок.
                Haptics.lightTransition()
            case .translationSwitch:
                // Same passage, other numbering — the stack (if any) stays valid.
                break
            }

            // An explicit focus supersedes a pending reading-mode pin (e.g. search switches
            // translation — which arms a pin — and then navigates to the result).
            pendingRestoreAnchorId = nil
            selectedVerse = verse
            selectedWord = nil
            selectedSegment = nil
            bottomSheetMode = .verse
            loadWordsForSelectedVerse()
            noteReadingAnchor(verse.id)   // Study Mode anchor = focused verse
            isBottomSheetPresented = true
            // Trigger scroll-above-sheet so the selected verse is visible when
            // navigating from search. When the chapter changed (needsLoad = true)
            // the scroll view was reset via .id(currentChapter) — defer one RunLoop
            // tick so the new layout is committed before scrollTo fires.
            verseScrollTrigger += 1
            // Analytics: record unique verse read.
            // Skip incVersesOpened on .back — the verse was already counted when first opened.
            if source != .back && source != .translationSwitch {
                sessionTracker.incVersesOpened(verseId: verseId)
            }
        }
    }

    func previousChapter() {
        guard currentChapter > 1 else { return }
        currentChapter -= 1
        loadChapter()
    }

    // MARK: - Load Data

    /// ADR-026 spike prefetch cache: verses for adjacent pager pages, keyed
    /// "book|chapter|translation". Intentionally NOT @Published — pages read it
    /// during body evaluation; a publish would re-render the heavy reader body.
    /// Invalidated ONLY when `highlightColors` actually changes (see its `didSet`) —
    /// chapter and translation are part of the key, so they need no clearing (bug-044).
    private var pageVersesCache: [String: [BibleVerse]] = [:]

    /// Insertion order for `pageVersesCache`, oldest first — used to bound it.
    private var pageVersesCacheOrder: [String] = []

    /// How many chapter pages to keep. The pager itself needs current ± 1; the rest is
    /// headroom for paging back and forth without re-reading. Bounded because bug-044
    /// removed the blanket clear on every settle — without a cap, a long reading session
    /// would accumulate every chapter it passed through.
    private static let pageVersesCacheLimit = 12

    /// Verses for one pager page WITHOUT touching @Published state (ADR-026 hard
    /// rule: no loadChapter()/@Published re-map during the page transition).
    /// The current chapter returns the live `verses` (so highlight changes render);
    /// adjacent pages get a cached direct DB read.
    ///
    /// Takes a `ChapterRef`: a neighbouring page may live in another book since the pager
    /// crosses book boundaries (ADR-026 amendment 2026-08-17). Reading `currentBook` here
    /// would render the next book's chapter 1 with THIS book's verses.
    func versesForPage(_ ref: ChapterRef) -> [BibleVerse] {
        if ref.book.id == currentBook.id, ref.chapter == currentChapter,
           let first = verses.first, first.bookId == ref.book.id, first.chapter == ref.chapter {
            return verses
        }
        #if DEBUG
        // Previews run on sample data — never touch DatabaseService for adjacent pages.
        if ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1" {
            return (ref.book.id == currentBook.id && ref.chapter == currentChapter) ? verses : []
        }
        #endif
        let key = "\(ref.book.id)|\(ref.chapter)|\(currentTranslation.id)"
        if let cached = pageVersesCache[key] { return cached }
        let loaded = db.loadChapter(bookId: ref.book.id,
                                    chapter: ref.chapter,
                                    translation: currentTranslation.id)
            .map { v in
                BibleVerse(id: v.id, bookId: v.bookId, chapter: v.chapter,
                           number: v.number, text: v.text, words: v.words,
                           highlightColor: highlightColors[v.id],
                           parsed: v.parsed,
                           footnotes: v.footnotes, footnoteLabels: v.footnoteLabels)
            }
        pageVersesCache[key] = loaded
        pageVersesCacheOrder.append(key)
        if pageVersesCacheOrder.count > Self.pageVersesCacheLimit {
            let evicted = pageVersesCacheOrder.removeFirst()
            pageVersesCache.removeValue(forKey: evicted)
        }
        return loaded
    }

    func loadChapter() {
        isLoading = true
        errorMessage = nil
        // ⛔ bug-044 — no blanket cache clear here.
        //
        // This runs after EVERY page settle (deferred one runloop tick), so the old
        // `pageVersesCache.removeAll()` killed the neighbours' entries exactly when the
        // neighbours had just been mounted and were about to be shown: the cache never
        // survived to serve the case it exists for. Invalidation now lives in
        // `highlightColors.didSet`, which is the only state that can actually stale an
        // entry.
        // SQLite reads with in-memory cache take <1ms — no background thread needed.
        // Avoids all Swift 6 actor-isolation issues with Task.detached.
        highlightColors = store.highlightColors(translation: currentTranslation.id)
        verses = db.loadChapter(bookId: currentBook.id,
                                chapter: currentChapter,
                                translation: currentTranslation.id)
            .map { v in
                BibleVerse(id: v.id, bookId: v.bookId, chapter: v.chapter,
                           number: v.number, text: v.text, words: v.words,
                           highlightColor: highlightColors[v.id],
                           parsed: v.parsed,
                           footnotes: v.footnotes, footnoteLabels: v.footnoteLabels)
            }
        isLoading = false
        if !hasLoadedInitialChapter { hasLoadedInitialChapter = true }
    }

    /// Load original-language words for the selected verse on demand (Original pill).
    ///
    /// ADR-028: resolves the verse's original text through `verse_org` (curated,
    /// build-time, O2-verified), replacing the old `findBestMaculaVerse` heuristic.
    /// Handles cross-chapter shifts (RST Psalter, 1Chr 6, Daniel 6, Isa 64), the NT
    /// (Macula Greek), merged N:M verses, and "no original" verses (empty result).
    func loadWordsForSelectedVerse() {
        guard let verse = selectedVerse else { return }
        let words = db.loadOriginalWords(bookId: verse.bookId, chapter: verse.chapter,
                                         verse: verse.number, translation: currentTranslation.id)
        if let idx = verses.firstIndex(where: { $0.id == verse.id }) {
            let v = verses[idx]
            verses[idx] = BibleVerse(id: v.id, bookId: v.bookId, chapter: v.chapter,
                                     number: v.number, text: v.text, words: words,
                                     highlightColor: v.highlightColor, parsed: v.parsed,
                                     footnotes: v.footnotes, footnoteLabels: v.footnoteLabels)
            selectedVerse = verses[idx]
        }
    }

    /// Returns verse text in all available translations, aligned by versification.
    ///
    /// ADR-028 / bug-036: the number of the verse on screen is NOT a valid key in a
    /// translation with another scheme, so this goes through `verse_org` (reader verse →
    /// original ref → that translation's own verse) instead of reading the same number
    /// out of every translation. Identity lookup put the neighbouring verse in the RST
    /// and UBIO rows (Song 1:15, Ecc 5:1, Dan 4:1) and the wrong psalm entirely in both.
    ///
    /// Display order stays `availableTranslations`; a translation with no verse for this
    /// original ref is omitted rather than shown with someone else's text.
    func loadParallelVerses() -> [VerseTranslation] {
        guard let verse = selectedVerse else { return [] }
        let texts = db.loadParallelVerseTexts(bookId: verse.bookId, chapter: verse.chapter,
                                              verse: verse.number,
                                              source: currentTranslation.id,
                                              targets: availableTranslations.map(\.id))
        return availableTranslations.compactMap { t in
            guard let text = texts[t.id] else { return nil }
            return VerseTranslation(id: t.id, translation: t, text: text)
        }
    }

    /// Load cross-references for the selected verse in the currently selected translation.
    func loadCrossReferences() -> [CrossReference] {
        guard let verse = selectedVerse else { return [] }
        return db.loadCrossReferences(bookId: verse.bookId,
                                       chapter: verse.chapter,
                                       verse: verse.number,
                                       translation: currentTranslation.id,
                                       bookShortNames: translationBookNames.mapValues { $0.short })
    }

    // MARK: - Bottom Sheet

    func tapVerse(_ verse: BibleVerse) {
        Haptics.lightTransition()
        // TapVerseTip (spec-minimal-tap-onboarding.md §5): dismiss forever on
        // the FIRST tap of ANY verse, not just the anchor verse (Gen 1:1).
        // Guarded so the dismissed event fires once, on the real transition.
        if !TapVerseTip.hasTappedAnyVerse {
            TapVerseTip.hasTappedAnyVerse = true
            analytics.track(.onboardingTapHintDismissed(reason: "verse_tapped"))
        }
        selectedVerse = verse
        selectedWord = nil
        selectedSegment = nil
        strongsEntry = nil   // stale lexicon must not survive a verse change
        bottomSheetMode = .verse
        activeSheet = .verse
        verseScrollTrigger += 1
        noteReadingAnchor(verse.id)   // Study Mode anchor = focused verse
        // Analytics: record unique verse read.
        sessionTracker.incVersesOpened(verseId: verse.id)

        // bug-052: `loadWordsForSelectedVerse()` used to run synchronously right here,
        // before the sheet-presentation state change above even had a chance to reach
        // SwiftUI. It feeds the "Оригінал" pill only — NOT the pill the sheet opens on
        // (Cross References is, see VerseBottomSheetView.versePill) — so on a freshly
        // (re)installed app, where `word`/`strongs` haven't been touched by anything
        // else on the launch path, that first cold read delayed the sheet's own
        // invocation, not just its content. One tick is enough to let the sheet's
        // presentation transaction actually start before this runs.
        Task { [weak self] in
            await Task.yield()
            self?.loadWordsForSelectedVerse()
        }
    }

    /// Called from VerseTextView long press — receives a VerseSegment with strongs: [String].
    /// Bridges to the matching BibleWord so WordMeaningView shows full morphology/xlit/greek.
    func tapWord(_ segment: VerseSegment, in verse: BibleVerse) {
        // TapVerseTip (code-review fix): long-press is also a valid first
        // discovery of Study Mode -- same guarded donation as tapVerse(_:),
        // so a user whose first interaction is a long-press doesn't leave
        // the tip armed forever. See spec-minimal-tap-onboarding.md §6.
        if !TapVerseTip.hasTappedAnyVerse {
            TapVerseTip.hasTappedAnyVerse = true
            analytics.track(.onboardingTapHintDismissed(reason: "word_long_pressed"))
        }
        selectedVerse = verse
        selectedSegment = segment
        bottomSheetMode = .word
        activeSheet = .verse

        // Ensure Macula words are loaded
        // bug-054 follow-up: `verse` is a value-type snapshot from BEFORE this load — it
        // stays empty even after loadWordsForSelectedVerse() populates `self.selectedVerse`
        // (which IS updated in place). The first long-press on a freshly-opened verse used
        // to build the slot-merge lookup from this stale, still-empty `verse.words`, so ONLY
        // the very first tap fell back to the raw un-merged word again — every tap after that
        // worked because `verse.words` was no longer empty by then. Read `selectedVerse?.words`
        // (same source `verseWordSegmentPairs` below already uses) instead of the parameter.
        if verse.words.isEmpty { loadWordsForSelectedVerse() }
        let wordsForLookup = selectedVerse?.words ?? verse.words

        // Bridge to the exact Macula word paired with THIS segment instance in the canonical
        // mapping — handles repeated words (e.g. לֹא…לֹא…לֹא) without jumping to a prior instance.
        // bug-054: upgrade the raw paired token to its slot-merged form (the same composed
        // word OriginalWordsView shows) — otherwise a compound Hebrew word opened by long-press
        // loses its composition row and part of its own surface form vs. opening it from
        // "Оригінал".
        if let raw = verseWordSegmentPairs.first(where: { $0.segment.id == segment.id })?.word {
            selectedWord = BibleWord.slotMergedLookup(wordsForLookup)[raw.id] ?? raw
        } else {
            selectedWord = nil
        }

        // Prefer the Macula word's strongsId (e.g. H3887a) over the segment ID (e.g. H3887).
        // The strongs table is backfilled from Macula, so bare OpenScriptures IDs like H3887
        // may have no row at all — only the sub-entry H3887a exists. Using the Macula ID
        // ensures loadStrongs finds a row and the sub-entry fallback can kick in.
        if let word = selectedWord {
            loadStrongs(for: word)
        } else {
            loadStrongs(for: segment, bookId: verse.bookId)
        }
    }

    /// Called from OriginalWordsView (bottom sheet) — receives a Macula BibleWord.
    /// syncSegment sets selectedSegment so the verse text highlights the word.
    func tapWord(_ word: BibleWord, in verse: BibleVerse) {
        selectedVerse = verse
        selectedWord = word
        bottomSheetMode = .word
        activeSheet = .verse
        syncSegment(for: word)
        loadStrongs(for: word)
    }

    /// Called when the bottom sheet is dismissed — clears word/segment selection
    /// so the verse text no longer shows a highlight after the sheet closes.
    /// Also drops the loaded lexicon entry: a stale `strongsEntry` from the
    /// previous word otherwise keeps rendering in the Word tab on the next verse
    /// (masking the empty/CTA states for Strong's-less translations).
    func clearWordSelection() {
        selectedWord = nil
        selectedSegment = nil
        strongsEntry = nil
    }

    func navigateToPreviousVerse() {
        guard let current = selectedVerse,
              let idx = verses.firstIndex(where: { $0.id == current.id }),
              idx > 0 else { return }
        Haptics.selectionChanged()
        verseScrollIntent = .chevron
        selectedVerse = verses[idx - 1]
        selectedWord = nil
        selectedSegment = nil
        strongsEntry = nil   // stale lexicon must not survive a verse change
        verseScrollTrigger += 1
        loadWordsForSelectedVerse()
        // Analytics: verse chevron nav + unique verse read.
        sessionTracker.incVerseNav()
        if let newId = selectedVerse?.id { sessionTracker.incVersesOpened(verseId: newId) }
    }

    func navigateToNextVerse() {
        guard let current = selectedVerse,
              let idx = verses.firstIndex(where: { $0.id == current.id }),
              idx < verses.count - 1 else { return }
        Haptics.selectionChanged()
        verseScrollIntent = .chevron
        selectedVerse = verses[idx + 1]
        selectedWord = nil
        selectedSegment = nil
        strongsEntry = nil   // stale lexicon must not survive a verse change
        verseScrollTrigger += 1
        loadWordsForSelectedVerse()
        // Analytics: verse chevron nav + unique verse read.
        sessionTracker.incVerseNav()
        if let newId = selectedVerse?.id { sessionTracker.incVersesOpened(verseId: newId) }
    }

    /// Navigate to the previous meaningful word in the focused verse.
    /// Sequence: translation order, or Macula order for Strong's-less translations
    /// (see `wordNavSequence`). Segment sync is a no-op in the Macula fallback —
    /// there is nothing to highlight in an untagged translation.
    func navigateToPreviousWord() {
        let seq = wordNavSequence
        guard let word = selectedWord,
              let idx = seq.firstIndex(where: { $0.id == word.id }),
              idx > 0 else { return }
        Haptics.selectionChanged()
        let prev = seq[idx - 1]
        selectedWord = prev
        syncSegment(for: prev)
        loadStrongs(for: prev)
        // Analytics: word chevron nav.
        sessionTracker.incWordNav()
    }

    /// Navigate to the next meaningful word in the focused verse (see above).
    func navigateToNextWord() {
        let seq = wordNavSequence
        guard let word = selectedWord,
              let idx = seq.firstIndex(where: { $0.id == word.id }),
              idx < seq.count - 1 else { return }
        Haptics.selectionChanged()
        let next = seq[idx + 1]
        selectedWord = next
        syncSegment(for: next)
        loadStrongs(for: next)
        // Analytics: word chevron nav.
        sessionTracker.incWordNav()
    }

    /// Sets selectedSegment to the segment paired with `word` in the canonical mapping, so the
    /// verse-text highlight tracks chevron navigation and Original-pill taps — including repeated
    /// words (each occurrence is a distinct pair, so no jumping to a previous instance).
    private func syncSegment(for word: BibleWord) {
        selectedSegment = verseWordSegmentPairs.first { $0.word.id == word.id }?.segment
    }

    /// Switch to word mode; if no word is selected, auto-select the first word with a Strong's number.
    /// Called from tap handlers (also sets the mode).
    func switchToWordMode() {
        bottomSheetMode = .word
        autoSelectFirstWordIfNeeded()
    }

    /// Auto-select the first word with a Strong's number if nothing is currently selected.
    /// Called from the Picker's onChange so the mode is already set — avoids re-triggering the binding.
    func autoSelectFirstWordIfNeeded() {
        guard selectedWord == nil && selectedSegment == nil else { return }
        if let first = verseWordSegmentPairs.first {
            // bug-054: show the composed slot word, not the bare raw token, the moment the
            // sheet auto-opens on the first word — mirrors the tapWord(_ segment:) fix.
            let merged = BibleWord.slotMergedLookup(selectedVerse?.words ?? [])[first.word.id] ?? first.word
            selectedWord = merged
            selectedSegment = first.segment
            loadStrongs(for: merged)
        }
    }

    // MARK: - Strong's

    /// Load Strong's entry for a VerseSegment (from VerseTextView long press).
    /// bookId is used to resolve "S1234" placeholders → "H1234" (OT) or "G1234" (NT).
    func loadStrongs(for segment: VerseSegment, bookId: String = "") {
        guard let raw = segment.strongs.first else { strongsEntry = nil; return }
        let strongsId = resolveStrongsId(raw, bookId: bookId)
        loadStrongs(strongsId: strongsId)
    }

    /// Converts "S1234" placeholder → "H1234" (Old Testament) or "G1234" (New Testament).
    /// Already-prefixed ids ("H…" / "G…") pass through unchanged.
    ///
    /// ⛔ bug-048 — do NOT route NASB extended numbers (9000+) through
    /// `nasbExtendedOverride` here. Tried 2026-08-19, REVERTED.
    ///
    /// That map exists for word↔segment MATCHING (`resolvedMaculaBase`), not for
    /// lexicon lookup. Measured over the whole NASB module: of 2 555 places where the
    /// mapped target has a definition, only 384 (15%) share a word with the English
    /// term next to the tag — 85% disagree, and not subtly: «villages» → H871
    /// «Atharim», «equipped» → H3641 «Calneh», «Edom» → H1886 «Dothan».
    ///
    /// The same wrongness is harmless in matching (a number that fits nothing just
    /// leaves the word non-clickable — a soft, invisible failure) and toxic here
    /// (the user reads a confident, wrong meaning). Applying it would have undone
    /// exactly what bug-046 fixed: empty is honest, plausible-and-wrong is not.
    ///
    /// The H9000+ gap therefore needs DATA — a real extended→Macula correspondence —
    /// not a reuse of this map. See bug-048.
    private func resolveStrongsId(_ raw: String, bookId: String) -> String {
        guard raw.hasPrefix("S") else { return raw }
        let testament = allBooks.first(where: { $0.id == bookId })?.testament ?? .old
        return (testament == .old ? "H" : "G") + raw.dropFirst()
    }

    // MARK: - Word renderings (ADR-041 «Translated as»)

    /// Нижче цієї частки зіставлених входжень графік брехав би: σύ (G4771) у KJV має
    /// передачу лише для 6% вживань (займенник часто не тегується окремим словом).
    static let renderingCoverageThreshold = 0.8

    /// Як поточний переклад читанки передає слово `entry` — для секції в Meaning.
    /// `nil` = секцію не показуємо: переклад без Strong's-розмітки (UBIO), NASB (ADR-041
    /// Amendment — рядків немає), стара база без таблиці, або покриття нижче порогу.
    func renderingSummary(for entry: StrongsEntry) -> RenderingSummary? {
        var current: (bookId: String, chapter: Int, verse: Int, segOrd: Int)?
        if let verse = selectedVerse, let seg = selectedSegment,
           let segments = verse.parsed?.segments {
            // seg_ord = № серед сегментів З Strong's — так само рахує build-скрипт.
            let tagged = segments.filter { !$0.strongs.isEmpty }
            if let ord = tagged.firstIndex(where: { $0.id == seg.id }) {
                current = (verse.bookId, verse.chapter, verse.number, ord)
            }
        }
        guard let summary = db.loadRenderingSummary(strongsId: entry.id,
                                                    translation: currentTranslation.id,
                                                    current: current),
              summary.coverage >= Self.renderingCoverageThreshold
        else { return nil }
        return summary
    }

    /// Усі входження слова в перекладі для stacked sheet (ADR-041 частина 3).
    /// Поза головним потоком — до 8 624 рядків з текстом віршів (καί у KJV).
    func renderingOccurrences(strongsId: String, translation: String) async -> [RenderingOccurrence] {
        await RenderingOccurrenceLoader.shared.load(
            strongsKey: StrongsMergeMap.canonical(strongsId), translation: translation)
    }

    /// Вірші-приклади для Usage (ADR-041 ч.5), ключ — rendering.id.
    func renderingExamples(strongsId: String, translation: String) -> [Int: RenderingOccurrence] {
        db.loadRenderingExamples(strongsId: strongsId, translation: translation)
    }

    /// Підсумок передач для аркуша — без позначки поточного вірша й без порогу
    /// (аркуш відкривається лише з секції, яка поріг уже пройшла).
    func renderingSummaryForSheet(strongsId: String, translation: String) -> RenderingSummary? {
        db.loadRenderingSummary(strongsId: strongsId, translation: translation, current: nil)
    }

    /// Load Strong's entry for a Macula BibleWord (future — called once word table is populated).
    func loadStrongs(for word: BibleWord) {
        guard let strongsId = word.strongsId else {
            strongsEntry = nil
            return
        }
        loadStrongs(strongsId: strongsId)
    }

    private func loadStrongs(strongsId: String) {
        isLoadingStrongs = true
        // Strong's lookups are fast indexed reads — stay on MainActor.
        // Usage (concordance) data is NOT loaded here anymore: loadBookUsageGroups
        // (Queries A+B+C, incl. N per-book verse fetches) was the heavy part of the
        // Word-tab switch lag, and it feeds only the Usage sub-tab while the default
        // sub-tab is Meaning. It loads lazily via loadUsageIfNeeded().
        strongsEntry = db.loadStrongs(id: strongsId)
        isLoadingStrongs = false
    }

    /// Lazily loads Usage (concordance) data into the current Strong's entry.
    /// Called from ConcordanceView on appear and on entry change — the first open
    /// of the Usage sub-tab per word pays the cost (Queries A+B+C: total count,
    /// per-book group-by, N per-book verse fetches; < 50ms even for יהוה with
    /// 6 512 occurrences). Repeat visits are free (usageLoaded guard).
    func loadUsageIfNeeded() {
        guard var entry = strongsEntry, !entry.usageLoaded else { return }
        let result = db.loadBookUsageGroups(strongsId: entry.id,
                                            translation: currentTranslation.id,
                                            bookShortNames: translationBookNames.mapValues { $0.short },
                                            bookLongNames:  translationBookNames.mapValues { $0.long })
        entry.totalCount  = result.total
        entry.bookGroups  = result.groups
        entry.usageLoaded = true
        strongsEntry = entry
    }

    // MARK: - Highlights

    /// Apply or change a highlight color. Always results in an active highlight of the given color.
    func setHighlightColor(_ color: HighlightColor, for verse: BibleVerse) {
        // Єдина дія в мапі, що лишає слід у даних — тому відчутніша за решту.
        Haptics.meaningfulAction()
        if let existing = highlightColors[verse.id] {
            if existing != color.rawValue {
                // Change color in-place — avoids fragile double-toggle sequencing
                store.updateHighlightColor(verseId: verse.id,
                                           translation: currentTranslation.id,
                                           color: color.rawValue)
            }
            // Same color → already applied, no-op
        } else {
            // no-highlight → highlighted: this is a new annotation (Slice 3 §C).
            store.toggleHighlight(verseId: verse.id,
                                  translation: currentTranslation.id,
                                  color: color.rawValue)
            analytics.track(.highlightCreated(color: color.rawValue))
            sessionTracker.incAnnotation()
        }
        refreshHighlightInList(verseId: verse.id)
    }

    /// Remove any active highlight from the verse. No-op if not highlighted.
    func removeHighlight(for verse: BibleVerse) {
        guard let existing = highlightColors[verse.id] else { return }
        // Скасування слабше за створення — навмисно.
        Haptics.selectionChanged()
        store.toggleHighlight(verseId: verse.id, translation: currentTranslation.id, color: existing)
        refreshHighlightInList(verseId: verse.id)
    }

    /// Legacy convenience — toggles using default yellow color (used by action bar for quick toggle).
    func toggleHighlight(for verse: BibleVerse, color: HighlightColor = .yellow) {
        if highlightColors[verse.id] != nil {
            removeHighlight(for: verse)
        } else {
            setHighlightColor(color, for: verse)
        }
    }

    private func refreshHighlightInList(verseId: String) {
        highlightColors = store.highlightColors(translation: currentTranslation.id)
        if let idx = verses.firstIndex(where: { $0.id == verseId }) {
            let v = verses[idx]
            verses[idx] = BibleVerse(
                id: v.id, bookId: v.bookId, chapter: v.chapter, number: v.number,
                text: v.text, words: v.words,
                highlightColor: highlightColors[v.id],
                parsed: v.parsed,
                footnotes: v.footnotes, footnoteLabels: v.footnoteLabels
            )
            if selectedVerse?.id == v.id {
                selectedVerse = verses[idx]
            }
        }
    }
}

// MARK: - Verse Navigation Source (ADR-024)

/// Крок історії переходів у Study Mode (ADR-024). `renderingsSheet` — якщо перехід
/// був з аркуша входжень (ADR-041 ч.4): «‹ Назад» тоді відкриває аркуш знову.
struct CrossRefBackEntry: Equatable {
    let verseId: String
    /// Translation `verseId` is numbered in, when the step away also switched translation
    /// (tap in the Translations pill). «‹ Назад» restores it before navigating. nil =
    /// same translation as the step that follows (cross-refs, occurrences).
    var translationId: String? = nil
    var renderingsSheet: RenderingsSheetState? = nil
    /// № сегмента з Strong's вибраного слова (seg_ord) — щоб повернутись на Word-таб.
    var wordSegOrd: Int? = nil
}

/// Стан stacked sheet «усі входження» — достатній, щоб відкрити його знову.
struct RenderingsSheetState: Identifiable, Equatable {
    let id = UUID()
    let strongsId: String
    let lemma: String
    /// Транслітерація леми — підзаголовок аркуша (та сама, що в шапці Word-вкладки).
    let transliteration: String
    let translationId: String
    var renderingFilter: Int?
    var bookFilter: String? = nil
    /// Вірш, з якого пішли в читанку, — до нього прокручуємо при поверненні.
    var anchorOccurrenceId: String? = nil

    init(strongsId: String, lemma: String, transliteration: String = "", translationId: String,
         renderingFilter: Int?, bookFilter: String? = nil, anchorOccurrenceId: String? = nil) {
        self.strongsId = strongsId
        self.lemma = lemma
        self.transliteration = transliteration
        self.translationId = translationId
        self.renderingFilter = renderingFilter
        self.bookFilter = bookFilter
        self.anchorOccurrenceId = anchorOccurrenceId
    }

    /// Та сама копія з новим `id`, щоб `.sheet(item:)` презентував її як новий аркуш.
    init(reopening s: RenderingsSheetState) {
        self.init(strongsId: s.strongsId, lemma: s.lemma, transliteration: s.transliteration,
                  translationId: s.translationId,
                  renderingFilter: s.renderingFilter, bookFilter: s.bookFilter,
                  anchorOccurrenceId: s.anchorOccurrenceId)
    }
}

/// Describes what triggered a `navigateToVerse(id:source:)` call.
/// Controls how the cross-ref back stack is updated.
enum VerseNavSource: Equatable {
    /// Fresh tap (verse row, search, bookmarks, notes, pendingVerseId).
    /// Clears the back stack — this is a new entry point.
    case fresh
    /// Cross-reference tap from within an open bottom sheet.
    /// Pushes the current verse onto the back stack before navigating.
    case crossRef
    /// «‹ Назад» button — back stack was already popped by the caller.
    /// No push/clear needed.
    case back
    /// The reader switched translation and re-focuses the SAME passage in the new
    /// numbering (F01). Not a new entry point and not a jump: the back stack is left
    /// as is, no haptic, and the verse is not counted as newly opened.
    case translationSwitch
}

// MARK: - Bottom Sheet Mode

enum BottomSheetMode: Hashable {
    case verse, word
}

enum VerseScrollIntent {
    case tap     // direct tap → spring (.snappy)
    case chevron // chevron navigation → easeInOut (calm, sequential)
}

// MARK: - Active Sheet (single slot to avoid multi-sheet conflicts)

enum ActiveSheet: Identifiable {
    case bookPicker
    case translationPicker
    case verse

    var id: Self { self }
}
