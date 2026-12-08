// ContentView.swift
// SourceBible

import SwiftUI

@MainActor
struct ContentView: View {

    @StateObject private var readerVM:     ReaderViewModel
    @StateObject private var notesVM:      NotesViewModel
    @StateObject private var bookmarksVM:  BookmarksViewModel
    @StateObject private var router:       AppNavigationRouter = AppNavigationRouter()
    @State private var selectedTab: AppTab = .bible

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.analytics) private var analytics
    @Environment(\.sessionTracker) private var sessionTracker
    @EnvironmentObject private var launchGate: LaunchGate

    @MainActor
    init(store: UserDataStoreProtocol) {
        let auth     = LocalAuthService.shared
        _readerVM    = StateObject(wrappedValue: ReaderViewModel(store: store))
        _notesVM     = StateObject(wrappedValue: NotesViewModel(store: store, authService: auth))
        _bookmarksVM = StateObject(wrappedValue: BookmarksViewModel(store: store, authService: auth))
    }

    var body: some View {
        tabView
            // Оверлей запуску — див. LaunchOverlay.swift / LaunchGate.swift.
            // Сигнал — одноразовий `hasLoadedInitialChapter`, а не `isLoading`
            // (той вмикається на кожен розділ). В'ю лише передає його в гейт.
            .overlay {
                if launchGate.isOverlayVisible { LaunchOverlay() }
            }
            .onAppear {
                if readerVM.hasLoadedInitialChapter { dismissLaunchOverlay() }
            }
            .onChange(of: readerVM.hasLoadedInitialChapter) { _, loaded in
                if loaded { dismissLaunchOverlay() }
            }
            // Wire analytics + tracker into annotation VMs so note/highlight/bookmark
            // events fire discrete events and increment the session counter (Slice 3 §D).
            .task {
                notesVM.analytics      = analytics
                notesVM.sessionTracker = sessionTracker
                bookmarksVM.analytics      = analytics
                bookmarksVM.sessionTracker = sessionTracker
            }
            // Cross-tab navigation: any view sets router.pendingVerseId to jump to Reader
            .onChange(of: router.pendingVerseId) { _, verseId in
                guard let verseId else { return }
                // Switch to Bible tab first, then navigate on the next runloop tick
                // so the tab's view hierarchy is fully mounted before we scroll.
                selectedTab = .bible
                let numberedIn = router.pendingVerseTranslationId
                Task { @MainActor in
                    readerVM.navigateToVerse(id: verseId, numberedIn: numberedIn)
                    router.pendingVerseId = nil
                }
            }
            // Persist reading position immediately when leaving the foreground so a
            // background kill doesn't lose the last position (spec-reader-resume-position).
            .onChange(of: scenePhase) { _, phase in
                if phase == .background || phase == .inactive {
                    readerVM.flushReadingPosition()
                }
            }
    }

    /// Один тік затримки: `verses` уже опубліковано, але читанці треба кадр,
    /// щоб змонтуватись під оверлеєм — інакше перший видимий кадр порожній.
    private func dismissLaunchOverlay() {
        Task { @MainActor in launchGate.dismissOverlay() }
    }

    // MARK: - Tab view (split out to keep body concise)

    // .tint(.accentColor) on the TabView sets the selected-tab icon colour to blue.
    // Each tab's root content overrides back to .tint(.primary) so navigation bar
    // buttons and other interactive elements stay in the primary (black/white) colour
    // and are not affected by the tab bar tint.

    @ViewBuilder
    private var tabView: some View {
        if #available(iOS 18, *) {
            TabView(selection: $selectedTab) {
                Tab("tab.bible", systemImage: "book.fill", value: AppTab.bible) {
                    ReaderView()
                        .environmentObject(readerVM)
                        .environmentObject(notesVM)
                        .environmentObject(bookmarksVM)
                        .environmentObject(router)
                        .tint(.primary)
                }
                Tab("tab.entries", systemImage: "bookmark.fill", value: AppTab.entries) {
                    EntriesView()
                        .environmentObject(readerVM)
                        .environmentObject(notesVM)
                        .environmentObject(bookmarksVM)
                        .environmentObject(router)
                        .tint(.primary)
                }
                Tab("tab.menu", systemImage: "ellipsis.circle.fill", value: AppTab.menu) {
                    MenuView()
                        .environmentObject(readerVM)
                        .tint(.primary)
                }
                Tab("tab.search", systemImage: "magnifyingglass", value: AppTab.search, role: .search) {
                    SearchView(isSelectedTab: selectedTab == .search)
                        .environmentObject(readerVM)
                        .environmentObject(router)
                        .tint(.primary)
                }
            }
            .tint(.accentColor)
        } else {
            TabView(selection: $selectedTab) {
                ReaderView()
                    .environmentObject(readerVM)
                    .environmentObject(notesVM)
                    .environmentObject(bookmarksVM)
                    .environmentObject(router)
                    .tint(.primary)
                    .tabItem { Label("tab.bible", systemImage: "book.fill") }
                    .tag(AppTab.bible)

                EntriesView()
                    .environmentObject(readerVM)
                    .environmentObject(notesVM)
                    .environmentObject(bookmarksVM)
                    .environmentObject(router)
                    .tint(.primary)
                    .tabItem { Label("tab.entries", systemImage: "bookmark.fill") }
                    .tag(AppTab.entries)

                MenuView()
                    .environmentObject(readerVM)
                    .tint(.primary)
                    .tabItem { Label("tab.menu", systemImage: "ellipsis.circle.fill") }
                    .tag(AppTab.menu)

                SearchView(isSelectedTab: selectedTab == .search)
                    .environmentObject(readerVM)
                    .environmentObject(router)
                    .tint(.primary)
                    .tabItem { Label("tab.search", systemImage: "magnifyingglass") }
                    .tag(AppTab.search)
            }
            .tint(.accentColor)
        }
    }
}

enum AppTab {
    case bible, entries, menu, search
}

#Preview {
    @MainActor in
    ContentView(store: InMemoryUserDataStore())
        .environmentObject(LaunchGate())
}
