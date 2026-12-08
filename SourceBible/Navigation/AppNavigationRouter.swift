// AppNavigationRouter.swift
// SourceBible
//
// Cross-tab navigation coordinator. Owned by ContentView, passed to all tabs
// via .environmentObject(router). Any view sets pendingVerseId to trigger navigation;
// ContentView.onChange switches the tab and calls readerVM.navigateToVerse(id:).
//
// Usage:
//   router.pendingVerseId = "ROM|5|1"   // triggers Reader navigation from any tab

import SwiftUI
import Combine

@MainActor
final class AppNavigationRouter: ObservableObject {

    /// Set to a verseId ("ROM|5|1") to navigate the Reader to that verse.
    /// ContentView resets this to nil after handling.
    @Published var pendingVerseId: String? = nil

    /// Translation whose numbering `pendingVerseId` is in (F01). Set together with it;
    /// nil = the reader's current translation (search, legacy data). A verse number is
    /// not a key across translations — RST/UBIO Ps 22 is KJV Ps 23 — so the reader hops
    /// through verse_org when this differs from the open translation.
    private(set) var pendingVerseTranslationId: String? = nil

    /// - Parameter translationId: translation the id was saved/numbered in (bookmark,
    ///   note block). Omit when the id is already in the reader's numbering.
    func requestNavigation(to verseId: String, numberedIn translationId: String? = nil) {
        pendingVerseTranslationId = translationId   // before the @Published write fires onChange
        pendingVerseId = verseId
    }
}
