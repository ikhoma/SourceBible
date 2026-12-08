// VerseTabContent.swift
// SourceBible
//
// Вміст вкладки "Вірш" у VerseBottomSheetView.
// Типи: VerseTabView · VersePill · PillSection · CrossRefsView ·
//       TranslationsView · OriginalWordsView · CommentariesView · CommentaryDetailView
//
// Shared helpers (internal — доступні WordTabContent у тому ж таргеті):
//   PillSection, sectionHeader(_:)

import SwiftUI

// MARK: - Verse Tab

struct VerseTabView: View {

    let verse: BibleVerse
    let pill: VersePill
    @EnvironmentObject var vm: ReaderViewModel
    @Environment(\.sessionTracker) private var tracker

    @State private var refs: [CrossReference] = []
    @State private var parallels: [VerseTranslation] = []

    var body: some View {
        Group {
            switch pill {
            case .crossRefs:
                CrossRefsView(refs: refs)
                    .onAppear { tracker.recordFeatureUse(.crossReference) }
            case .translations:
                TranslationsView(parallels: parallels)
                    .onAppear { tracker.recordFeatureUse(.parallelTranslation) }
            case .original:
                OriginalWordsView().environmentObject(vm)
                    .onAppear { tracker.recordFeatureUse(.original) }
            case .commentaries:
                CommentariesView(verseId: verse.id, translationId: vm.currentTranslation.id)
            }
        }
        .padding(.horizontal, 20).padding(.top, 16).padding(.bottom, 20)
        .onAppear        { loadData() }
        .onChange(of: verse.id)                 { _, _ in loadData() }
        .onChange(of: vm.currentTranslation.id) { _, _ in loadData() }
    }

    private func loadData() {
        // bug-052: Cross References is the pill the sheet opens on (VerseBottomSheetView
        // .versePill default) — load it eagerly so it's what's actually on screen the
        // moment the sheet appears, no flash of empty state. Translations isn't shown
        // until the user switches pills, so it can trail by a tick without anyone
        // noticing; on a cold-cache first tap after (re)install that keeps its read
        // from competing with the content the user is actually looking at.
        refs = vm.loadCrossReferences()
        Task {
            await Task.yield()
            parallels = vm.loadParallelVerses()
        }
    }
}

// MARK: - Verse Pill

enum VersePill: CaseIterable {
    case crossRefs, translations, original, commentaries
    // LocalizedStringKey so Text(p.label) responds to .environment(\.locale)
    var label: LocalizedStringKey {
        switch self {
        case .crossRefs:    return "verse.pill.cross_refs"
        case .translations: return "verse.pill.translations"
        case .original:     return "verse.pill.original"
        case .commentaries: return "verse.pill.commentaries"
        }
    }
}

// MARK: - Pill Section Container
// Single source of truth for header + content spacing across all pill views.
// Internal (not private) so WordTabContent can reuse it.

struct PillSection<Content: View>: View {
    // Stored as AnyView so we can support both LocalizedStringKey (static keys)
    // and String (pre-formatted runtime strings like "Used 5 times") without a
    // localization lookup for the latter.
    private let headerView: AnyView
    @ViewBuilder let content: () -> Content

    /// Use for static localized section titles passed as string literals.
    init(title: LocalizedStringKey, @ViewBuilder content: @escaping () -> Content) {
        self.headerView = AnyView(sectionHeader(title))
        self.content = content
    }

    /// Use for dynamically-composed strings that are already localized
    /// (e.g. built with String(format:…)). Uses Text(verbatim:) to skip lookup.
    /// NOTE: Use `verbatimTitle:` label explicitly so string literals always resolve to
    /// the LocalizedStringKey overload above (Swift prefers String for bare literals).
    init(verbatimTitle title: String, @ViewBuilder content: @escaping () -> Content) {
        self.headerView = AnyView(sectionHeader(verbatim: title))
        self.content = content
    }

    var body: some View {
        // Spacing 0 (Іван, 2026-10-16): every child owns its vertical rhythm — list rows
        // carry 16 top/bottom, non-row content (empty states, spinners) its own 16 top.
        // So title → first row = 16 and row ↔ divider = 16 everywhere, one rule.
        VStack(alignment: .leading, spacing: 0) {
            headerView
            content()
        }
        // Full-width anchor prevents the VStack from shrinking to content width
        // in the empty-state (narrow text), which would mis-center the section
        // header relative to where it sits when content fills the panel.
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Shared section header
// Internal — used by PillSection init(title: LocalizedStringKey).

func sectionHeader(_ text: LocalizedStringKey) -> some View {
    Text(text)
        .font(.caption).foregroundStyle(.secondary).textCase(.uppercase)
}

/// Same style for an already-localized runtime string ("Used 5 times", Word → Meaning
/// section titles). One style for every section title in the bottom sheet.
func sectionHeader(verbatim text: String) -> some View {
    Text(verbatim: text)
        .font(.caption).foregroundStyle(.secondary).textCase(.uppercase)
}

// MARK: - Reference Label
// Single source of truth for scripture-place labels ("Book Chapter:Verse")
// in cards across cross-refs and word-usage. Internal so WordTabContent reuses it.

struct ReferenceLabel: View {
    private let text: Text

    init(_ string: String) { self.text = Text(string) }
    init(_ key: LocalizedStringKey) { self.text = Text(key) }

    var body: some View {
        text
            .font(.footnote)
            .fontWeight(.semibold)
            .foregroundStyle(.primary)
    }
}

// MARK: - Cross Refs

struct CrossRefsView: View {
    let refs: [CrossReference]

    @EnvironmentObject private var vm: ReaderViewModel
    @EnvironmentObject private var router: AppNavigationRouter

    var body: some View {
        if refs.isEmpty {
            // Full-height centered empty state — Spacers need the container to
            // have a defined height, which .containerRelativeFrame provides by
            // sizing against the scroll view's visible frame (iOS 17+).
            VStack(spacing: 0) {
                Spacer()
                EmptyStateStack {
                    Image(systemName: "link")
                        .font(.system(size: 48)).foregroundStyle(.quaternary)
                } content: {
                    VStack(spacing: 4) {
                        Text("verse.cross_refs.empty")
                            .font(.callout).foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: 200)
                }
                Spacer()
            }
            .frame(maxWidth: .infinity)
            .containerRelativeFrame([.vertical])
        } else {
            PillSection(title: "verse.section.cross_refs") {
                ForEach(refs) { ref in
                    HStack(alignment: .center, spacing: 12) {
                        VStack(alignment: .leading, spacing: 6) {
                            ReferenceLabel(ref.targetReference)
                            // bug-007: never print the fallback (English) text next to
                            // the active translation. Versification is resolved in
                            // DatabaseService.loadCrossReferences, so isFallback here
                            // means the translation genuinely has no text for the verse
                            // — show the placeholder rather than silently mixing languages.
                            if ref.targetText.isEmpty || ref.isFallback {
                                Text("verse.text_unavailable")
                                    .font(.callout).foregroundStyle(.tertiary).italic()
                            } else {
                                Text(ref.targetText)
                                    .font(.callout)
                            }
                        }
                        Spacer(minLength: 8)
                        RowChevron()
                    }
                    .contentShape(Rectangle())
                    .onTapGesture {
                        // ADR-024: use followCrossReference (direct VM call, pushes back stack)
                        // instead of router.requestNavigation (cross-tab hop, not needed here).
                        vm.followCrossReference(to: "\(ref.bookId)|\(ref.chapter)|\(ref.verse)")
                    }
                    .padding(.vertical, 16)
                    if ref.id != refs.last?.id {
                        Divider()
                    }
                }
            }
        }
    }
}

// MARK: - Translations

struct TranslationsView: View {
    let parallels: [VerseTranslation]

    @EnvironmentObject private var vm: ReaderViewModel

    var body: some View {
        PillSection(title: "verse.section.translations") {
            if parallels.isEmpty {
                Text("verse.translations.empty")
                    .font(.callout).foregroundStyle(.secondary)
                    .padding(.top, 16)
            } else {
                ForEach(parallels) { vt in
                    // Idea A (1.0.2): a row of ANOTHER translation opens the reader in it on
                    // the same passage, «‹ Назад» returns — same affordance as cross-refs
                    // (RowChevron + whole-row tap). The open translation's own row is inert.
                    let isOpen = vt.translation.id == vm.currentTranslation.id
                    HStack(alignment: .center, spacing: 12) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(vt.translation.name)
                                .font(.footnote).fontWeight(.semibold).foregroundStyle(.primary)
                            Text(vt.text)
                                .font(.callout)
                        }
                        if !isOpen {
                            Spacer(minLength: 8)
                            RowChevron()
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        guard !isOpen else { return }
                        vm.openInTranslation(vt.translation.id)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(isOpen ? [] : .isButton)
                    .padding(.vertical, 16)
                    if vt.id != parallels.last?.id {
                        Divider()
                    }
                }
            }
        }
    }
}

// MARK: - Original Words

struct OriginalWordsView: View {
    @EnvironmentObject var vm: ReaderViewModel

    /// All Macula tokens for the verse (raw; use `displayWords` for rendering).
    private var words: [BibleWord] {
        vm.selectedVerse?.words ?? []
    }

    private var sectionTitleKey: LocalizedStringKey {
        vm.currentBook.testament == .old
            ? "verse.section.original.hebrew"
            : "verse.section.original.greek"
    }

    // MARK: – Slot combining

    /// Words grouped by Macula slot -> one display row per Hebrew word. Greek verses
    /// (slot == nil for all tokens) are returned unchanged.
    ///
    /// bug-054: the merge itself now lives in `BibleWord.slotMerged` (Models/BibleModels.swift)
    /// -- NOT here -- so long-press in the verse text, chevron word navigation and
    /// auto-select-first-word (all in ReaderViewModel) share the exact same composed word
    /// this view shows, instead of each falling back to raw un-merged Macula tokens.
    private var displayWords: [BibleWord] {
        BibleWord.slotMerged(words)
    }

    // MARK: – Body

    var body: some View {
        // Compute the clickable-id set ONCE per body evaluation. `clickableWordIDs`
        // rebuilds the whole verseWordSegmentPairs mapping on each access, so calling
        // vm.isClickable(word) per row was O(words²·segments) on every re-render.
        let clickableIDs = vm.clickableWordIDs
        return PillSection(title: sectionTitleKey) {
            if displayWords.isEmpty {
                Text("verse.original.empty")
                    .font(.callout).foregroundStyle(.secondary)
                    .padding(.top, 16).padding(.bottom, 8)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(displayWords.enumerated()), id: \.element.id) { i, word in
                        WordRow(
                            word: word,
                            isSelected: vm.selectedWord?.id == word.id,
                            isClickable: clickableIDs.contains(word.id)
                        ) {
                            if let verse = vm.selectedVerse {
                                vm.tapWord(word, in: verse)
                            }
                        }
                        if i < displayWords.count - 1 {
                            Divider()
                        }
                    }
                }
            }
        }
    }
}

// MARK: - Commentaries

struct CommentariesView: View {
    let verseId: String
    /// Reader translation of `verseId` — the commentary index is in ORG coordinates and
    /// the verse must be hopped through `verse_org` first (ADR-027 Інваріант 1).
    let translationId: String
    @Environment(\.colorTheme) private var colorTheme
    @State private var selectedTheologian: Theologian? = nil
    @State private var availableSources: Set<String> = []

    /// Book ID parsed from verseId "BOOK|chapter|verse"
    private var bookId: String {
        String(verseId.split(separator: "|").first ?? "")
    }

    /// (bookId, chapter, verse) parsed from verseId "BOOK|chapter|verse".
    private var verseComponents: (bookId: String, chapter: Int, verse: Int)? {
        let parts = verseId.split(separator: "|")
        guard parts.count == 3, let ch = Int(parts[1]), let vs = Int(parts[2]) else { return nil }
        return (String(parts[0]), ch, vs)
    }

    /// bug-016: only show theologians that have a NON-EMPTY section for THIS verse —
    /// not merely somewhere in the book. Calvin's modules are patchy (ADR-027), so a
    /// book-level check offered him on verses he does not cover, opening an empty page.
    private var visibleTheologians: [Theologian] {
        Theologian.all.filter { t in
            t.works.contains { availableSources.contains($0.sourceKey) }
        }
    }

    var body: some View {
        Group {
            if visibleTheologians.isEmpty {
                VStack(spacing: 0) {
                    Spacer()
                    EmptyStateStack {
                        Image(systemName: "books.vertical")
                            .font(.system(size: 48)).foregroundStyle(.quaternary)
                    } content: {
                        VStack(spacing: 4) {
                            Text("verse.commentary.unavailable")
                                .font(.callout).foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: 200)
                    }
                    Spacer()
                }
                .frame(maxWidth: .infinity)
                .containerRelativeFrame([.vertical])
            } else {
                PillSection(title: "verse.section.commentaries") {
                    ForEach(visibleTheologians) { t in
                    Button {
                        selectedTheologian = t
                    } label: {
                        HStack(spacing: 10) {
                            Image(t.imageName)
                                .resizable()
                                .scaledToFill()
                                .frame(width: 44, height: 44)
                                .clipShape(Circle())
                            VStack(alignment: .leading, spacing: 3) {
                                Text(LocalizedStringKey(t.nameKey))
                                    .font(.callout).fontWeight(.medium).foregroundStyle(.primary)
                                Text("\(Text(LocalizedStringKey(t.eraKey))) · \(Text(LocalizedStringKey(t.styleKey)))")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            RowChevron()
                        }
                    }
                    .foregroundStyle(.primary)
                    .padding(.vertical, 16)
                    if t.id != visibleTheologians.last?.id {
                        Divider()
                    }
                }
            }
        }
        }
        .task(id: "\(verseId)|\(translationId)") {
            if let vc = verseComponents {
                availableSources = DatabaseService.shared.commentarySourcesAvailable(
                    bookId: vc.bookId, chapter: vc.chapter, verse: vc.verse,
                    translation: translationId)
            } else {
                // Unparseable verseId — fall back to book-level so we never hide everything.
                availableSources = DatabaseService.shared.commentarySourcesAvailable(bookId: bookId)
            }
        }
        .sheet(item: $selectedTheologian) { t in
            // Close button lives INSIDE CommentaryDetailView now — grouped with
            // the avatar+title row, not a separate system toolbar item (Ivan,
            // 2026-09-01, Figma node-id=1512:9180: close X + portrait + title
            // are one row, not X-in-nav-bar above a second header row).
            NavigationStack {
                CommentaryDetailView(theologian: t, verseId: verseId, translationId: translationId)
            }
            // The stacked commentary sheet defaults to the system sheet surface
            // (white / systemBackground), which ignored the theme — it stayed cold
            // white under Incunable. presentationBackground paints the sheet itself
            // (not the content), so it also covers the area behind the nav bar and
            // the safe-area insets, matching VerseBottomSheetView's sheetBackground.
            .presentationBackground(colorTheme.sheetBackground)
        }
    }
}

// MARK: - Commentary Detail

struct CommentaryDetailView: View {
    let theologian: Theologian
    let verseId: String
    /// Reader translation of `verseId` (see `CommentariesView.translationId`).
    let translationId: String
    @Environment(\.sessionTracker) private var tracker
    @Environment(\.dismiss) private var dismiss
    // Code review 2026-09-02, Suggestion #4: SwiftU-native replacement for
    // `UIScreen.main.scale` (soft-deprecated for multi-scene contexts;
    // harmless here, single-scene iPhone app, but this is the documented
    // correct source going forward).
    @Environment(\.displayScale) private var displayScale
    @EnvironmentObject private var readerVM: ReaderViewModel
    @EnvironmentObject private var notesVM:  NotesViewModel
    @EnvironmentObject private var router:   AppNavigationRouter

    /// Parsed from verseId "BOOK|chapter|verse"
    private var verseComponents: (bookId: String, chapter: Int, verse: Int)? {
        let parts = verseId.split(separator: "|")
        guard parts.count == 3,
              let ch = Int(parts[1]),
              let vs = Int(parts[2]) else { return nil }
        return (String(parts[0]), ch, vs)
    }

    /// "Ps 1:3" or "Ps 1:1–3" once the section is loaded — WITHOUT the
    /// theologian name. Single source of truth shared by `detailTitle`
    /// (rendered in `commentaryNavBar`) and `CommentaryQuoteShareFormatter`
    /// (Share attribution), so the reference string is computed exactly
    /// once (ADR-037 §3).
    private var refLabel: String {
        guard let vc = verseComponents else { return "" }
        let book = readerVM.shortBookName(for: vc.bookId)
        guard let sec = section else { return "\(book) \(vc.chapter):\(vc.verse)" }
        // Chapter/book-level overview sections are anchored to build-time sentinel
        // coordinates, not a real displayable range: startVerse == 0 always (a
        // book-level intro also has startChapter == 0) — see build_commentary_db.py
        // insert_section's N4 fan-out. Showing them raw produced "Ps 0:0" for a
        // Psalms book intro (Ivan, manual test, 2026-09-02) instead of the verse
        // the reader is actually looking at. The section's own heading text
        // already says "OVERVIEW"/"INTRODUCTION", so just show the reader's
        // real position here.
        if sec.startVerse == 0 {
            return "\(book) \(vc.chapter):\(vc.verse)"
        }
        // The section range is stored in ORG coordinates (ADR-027); show it in the
        // numbering of the translation being read — UBIO Ps 51:3 must not be labelled
        // "Ps 52:3". If either end has no verse in this translation, show the reader's
        // own verse rather than a mixed or foreign-numbered range.
        let db = DatabaseService.shared
        guard let start = db.readerRef(orgBookId: vc.bookId, orgChapter: sec.startChapter,
                                       orgVerse: sec.startVerse, translation: translationId),
              let end = db.readerRef(orgBookId: vc.bookId, orgChapter: sec.endChapter,
                                     orgVerse: sec.endVerse, translation: translationId)
        else { return "\(book) \(vc.chapter):\(vc.verse)" }
        if start.chapter == end.chapter {
            if start.verse == end.verse {
                return "\(book) \(start.chapter):\(start.verse)"
            }
            return "\(book) \(start.chapter):\(start.verse)–\(end.verse)"
        }
        return "\(book) \(start.chapter):\(start.verse)–\(end.chapter):\(end.verse)"
    }

    /// "Ps 1:3 — John Calvin" or "Ps 1:1–3 — John Calvin" once the section is
    /// loaded. Rendered as the title line INSIDE `commentaryNavBar` (grouped
    /// with the portrait, next to the close button) — this is the ONLY place
    /// the theologian's name is displayed; there is no separate system nav
    /// title text anymore (Ivan, 2026-09-01, Figma node-id=1512:9180: close X
    /// + portrait + ref+name + era/style are ONE grouped row, not a plain
    /// centered nav title above a second header). Full name, not `shortName`.
    /// Also set as `.navigationTitle` (bar hidden — kept for VoiceOver/system
    /// chrome only, not visually rendered).
    private var detailTitle: String {
        guard verseComponents != nil else { return theologian.fullName }
        return "\(refLabel) — \(theologian.fullName)"
    }

    @State private var section: CommentarySection? = nil
    /// The specific work (ADR-027 `CommentaryWork`) the loaded section came
    /// from — Spurgeon has two; `commentaryNavBar` shows its `titleKey`
    /// instead of repeating the "era · style" caption from the commentary list.
    @State private var loadedWork: CommentaryWork? = nil
    @State private var isLoaded = false
    /// 0 = шапка розгорнута (стан на відкритті), 1 = повністю колапснута.
    /// Керується scroll-offset-ом тіла коментаря — двостейтова анімована
    /// шапка (рішення Івана, ADR-037 Action Item 0).
    @State private var headerCollapseProgress: CGFloat = 0
    /// Дискретний стейт, похідний від `headerCollapseProgress` (progress
    /// доходить до 1). Continuous progress саме по собі не годиться для
    /// хаптики — вона мала б спрацьовувати щокадру скролу; цей прапорець
    /// фіксує лише сам ПЕРЕХІД між двома станами шапки (Іван, 2026-09-01).
    @State private var isHeaderCollapsed = false
    @State private var activeSheet: ActiveSheet? = nil

    private enum ActiveSheet: Identifiable {
        case share(String)
        case note(NoteWithBlocks)
        var id: String {
            switch self {
            case .share(let text): return "share-\(text.hashValue)"
            case .note(let note):  return "note-\(note.note.id)"
            }
        }
    }

    var body: some View {
        // commentaryNavBar replaces the system nav bar entirely (close X +
        // portrait + title grouped in one row, per Ivan's Figma reference) —
        // it sits outside the loading/content/empty switch because the
        // theologian + ref are known synchronously (refLabel falls back to
        // the raw verse when `section` isn't loaded yet), so the identity
        // row and close button are available immediately, not just once
        // commentary text has loaded.
        VStack(spacing: 0) {
            commentaryNavBar
            // Не системний Divider() — той на відкритті цього sheet-у на мить
            // рендериться помітно темнішим/насиченішим, ніж після (Ivan,
            // manual test, 2026-09-02, /engineering:debug): типова "миготлива"
            // поведінка Divider(), коли він опиняється в контексті, що
            // перемальовується одразу після появи (тут — новий SwiftUI
            // ScrollView тіла коментаря, що потребує зайвого layout-тіку).
            // Ручна волосяна лінія фіксованим кольором сепаратора цього не
            // має — колір не залежить від того самого трейт-кеша, що і
            // системний Divider().
            Rectangle()
                .fill(Color(uiColor: .separator))
                .frame(height: 1 / displayScale)
            Group {
                if !isLoaded {
                    // Loading spinner
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let sec = section {
                    // Has commentary — native-selectable commentary body filling
                    // the rest of the sheet. The body IS the scroll container
                    // (SelectableCommentaryTextView.isScrollEnabled = true) — no
                    // SwiftUI ScrollView wraps it (ADR-037 §1).
                    SelectableCommentaryTextView(
                        text: sec.text,
                        onShareRequested: { quote in
                            let formatted = CommentaryQuoteShareFormatter.format(
                                quote: quote,
                                theologianShortName: theologian.shortName,
                                ref: refLabel)
                            activeSheet = .share(formatted)
                        },
                        onAddToNoteRequested: { quote in
                            let note = notesVM.openNewNote(
                                attachedToQuote: quote,
                                theologianId: theologian.id,
                                verseId: verseId,
                                translationId: translationId)
                            activeSheet = .note(note)
                        },
                        onScroll: { offset in
                            let progress = min(max(offset / 60, 0), 1)
                            // Code review 2026-09-02, Suggestion #2: без цього guard'а
                            // кожен тік onScrollGeometryChange писав у @State навіть
                            // коли значення не змінилось, перемальовуючи весь body
                            // (і разом з ним — перебудовуючи чанки коментаря нижче,
                            // Critical #1) на кожен кадр скролу без потреби.
                            guard progress != headerCollapseProgress else { return }
                            headerCollapseProgress = progress
                            let collapsed = progress >= 1
                            if collapsed != isHeaderCollapsed {
                                isHeaderCollapsed = collapsed
                                // Легкий перехід стану шапки — той самий семантичний
                                // випадок, що відкриття Study Mode чи перемикання
                                // закладки (Haptics.swift), не continuous-скрол-шум.
                                Haptics.lightTransition()
                            }
                        }
                    )
                } else {
                    // No commentary for this verse — centered empty state
                    EmptyStateStack {
                        Image(systemName: "text.book.closed")
                            .font(.system(size: 48)).foregroundStyle(.quaternary)
                    } content: {
                        VStack(spacing: 4) {
                            Text("verse.commentary.unavailable")
                                .font(.callout).foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: 200)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        // Bar hidden — commentaryNavBar replaces it visually; navigationTitle
        // stays set for VoiceOver / system chrome (multitasking window title
        // etc.), it just isn't the thing rendering the text on screen anymore.
        .toolbar(.hidden, for: .navigationBar)
        .navigationTitle(detailTitle)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { tracker.recordFeatureUse(.commentary) }
        .task(id: "\(verseId)|\(translationId)") {
            await loadCommentary()
        }
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .share(let text):
                ActivityShareSheet(activityItems: [text])
            case .note(let note):
                // Явне re-injection — той самий патерн, що VerseBottomSheetView
                // використовує для NoteEditorView (ADR-037 Action Item 7): цей
                // sheet — ТРЕТІЙ рівень стеку (рідер → Study Mode sheet →
                // commentary sheet → note editor), і презентація не покладається
                // на автоматичне поширення environment крізь усі три межі.
                NoteEditorView(noteWithBlocks: note)
                    .environmentObject(notesVM)
                    .environmentObject(router)
                    .environmentObject(readerVM)
                    .presentationDetents([.large])
                    .onDisappear {
                        notesVM.isEditorPresented = false
                        notesVM.refresh()
                    }
            }
        }
    }

    // MARK: - Commentary nav bar (close X + portrait + title, grouped — 2-state, scroll-driven collapse)

    /// Replaces the system nav bar entirely: close button, portrait, and
    /// title are ONE grouped row (Ivan, 2026-09-01, Figma node-id=1512:9180)
    /// — not a plain centered `.navigationTitle` text with a separate
    /// avatar+name row underneath it (that read as a duplicate title).
    ///
    /// Two-state, continuous not discrete: avatar size / row padding /
    /// caption opacity+height interpolate by headerCollapseProgress (0…1)
    /// — same expanded/collapsed behavior as before (ADR-037 Action Item 0),
    /// just merged into one row. `detailTitle` (ref — full name) is the
    /// permanent element — it does the job a collapsed inline nav title
    /// would have done, so it never fades; only the portrait and the
    /// "era · style" caption animate away on scroll.
    private var commentaryNavBar: some View {
        let progress    = headerCollapseProgress
        // iOS 26: портрет = діаметру скляної кнопки закриття (32 + падінги .glass = 48 pt),
        // інакше на 4 pt більший виглядав як баг (Іван, 2026-10-06). iOS 18 — як було.
        let avatarBase: CGFloat
        if #available(iOS 26, *) { avatarBase = 48 } else { avatarBase = 52 }
        let avatarSize  = avatarBase * (1 - progress)
        let vPadding    = 14 - (14 - 8) * progress
        let captionH    = 15 * (1 - progress)

        return HStack(spacing: 14) {
            CommentaryCloseButton {
                Haptics.selectionChanged()
                dismiss()
            }

            Image(theologian.imageName)
                .resizable()
                .scaledToFill()
                .frame(width: avatarSize, height: avatarSize)
                .clipShape(Circle())
                .opacity(1 - progress)

            VStack(alignment: .leading, spacing: 2) {
                Text(detailTitle)
                    .font(.headline)
                    .lineLimit(1)
                Group {
                    if let workTitleKey = loadedWork?.titleKey {
                        Text(LocalizedStringKey(workTitleKey))
                    } else {
                        // Fallback before the section has loaded (or no coverage) —
                        // same caption the commentary list row shows.
                        Text("\(Text(LocalizedStringKey(theologian.eraKey))) · \(Text(LocalizedStringKey(theologian.styleKey)))")
                    }
                }
                .font(.caption).foregroundStyle(.secondary)
                .opacity(1 - progress)
                .frame(height: max(0, captionH))
                .clipped()
            }

            Spacer(minLength: 0)
        }
        .padding(.leading, 8)
        .padding(.trailing, 20)
        .padding(.vertical, vPadding)
    }

    @MainActor
    private func loadCommentary() async {
        isLoaded = false
        section = nil
        loadedWork = nil
        headerCollapseProgress = 0
        isHeaderCollapsed = false  // new verse — header opens fresh, no haptic on this reset
        defer { isLoaded = true }  // always mark loaded, even if guard/early-return fires
        guard let vc = verseComponents else { return }
        // A theologian may have more than one work (Spurgeon: Treasury of David +
        // Verse Expositions) — try each in turn and keep the first with actual
        // coverage for this verse, same "first match wins" policy the old
        // single-source query used (ORDER BY key LIMIT 1 within one work).
        for work in theologian.works {
            if let sec = DatabaseService.shared.loadCommentary(
                bookId: vc.bookId, chapter: vc.chapter, verse: vc.verse,
                translation: translationId,
                source: work.sourceKey
            ) {
                section = sec
                loadedWork = work
                return
            }
        }
    }
}

// MARK: - Commentary close button

/// Кнопка закриття у власному хедері коментаря (2026-10-06, консистентність з
/// аркушем Usage і навігацією по книгах). Хедер — не системний тулбар, тому
/// `SheetCloseButton` (Button(role: .close) у `.cancellationAction`) тут не дає
/// скляного кола; на iOS 26 той самий вигляд дає `.glass` + `.circle`.
/// iOS 18 — колишнє сіре коло (без змін).
private struct CommentaryCloseButton: View {
    let action: () -> Void

    var body: some View {
        if #available(iOS 26, *) {
            Button(action: action) {
                Label("action.close", systemImage: "xmark")
                    .labelStyle(.iconOnly)
                    .imageScale(.large)
                    .frame(width: 32, height: 32)
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
        } else {
            Button(action: action) {
                ZStack {
                    Circle().fill(Color(.systemGray5))
                    Image(systemName: "xmark")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color(.systemGray))
                }
                .frame(width: 30, height: 30)
            }
            .accessibilityLabel(Text("action.close"))
            .frame(width: 44, height: 44)
        }
    }
}
