// BookmarksListView.swift
// SourceBible
//
// Bookmarks are pure navigation — tapping a card switches to the Bible tab at that verse.
// No editor sheet, no categories.

import SwiftUI

struct BookmarksListView: View {

    @EnvironmentObject private var bookmarksVM: BookmarksViewModel
    @EnvironmentObject private var router:      AppNavigationRouter
    @EnvironmentObject private var readerVM:    ReaderViewModel

    /// Текст для системного Share Sheet (свайп «Поділитись»).
    @State private var shareItem: EntryShareItem?

    /// Фільтри вкладки Entries (період / книга / сортування).
    var filter = EntriesFilter()

    private var filteredBookmarks: [BookmarkWithVerses] {
        filter.apply(to: bookmarksVM.bookmarks)
    }

    var body: some View {
        Group {
            if bookmarksVM.bookmarks.isEmpty {
                emptyState
            } else if filteredBookmarks.isEmpty {
                filteredEmptyState
            } else {
                List {
                    ForEach(filteredBookmarks, id: \.bookmark.id) { item in
                        BookmarkCardView(item: item)
                            .contentShape(RoundedRectangle(cornerRadius: AppCornerRadius.card, style: .continuous))
                            .onTapGesture {
                                if let verseId = item.verseIds.first {
                                    router.requestNavigation(
                                        to: verseId, numberedIn: item.verseTranslations[verseId])
                                }
                            }
                            .listRowBackground(Color.clear)
                            .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                            .listRowSeparator(.hidden)
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) {
                                    bookmarksVM.deleteBookmark(id: item.bookmark.id)
                                } label: {
                                    Label("action.delete", systemImage: "trash")
                                        .labelStyle(.iconOnly)   // round icon button on iOS 26; title stays for VoiceOver
                                }
                                .tint(.red)
                                Button {
                                    if let text = EntryShareFormatter.format(bookmark: item, readerVM: readerVM) {
                                        shareItem = EntryShareItem(text: text)
                                    }
                                } label: {
                                    Label("action.share", systemImage: "square.and.arrow.up")
                                        .labelStyle(.iconOnly)   // round icon button on iOS 26; title stays for VoiceOver
                                }
                                .tint(Color.appBlue)
                            }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
            }
        }
        .sheet(item: $shareItem) { item in
            ActivityShareSheet(activityItems: [item.text])
        }
    }

    /// Записи є, але фільтри сховали всі — окремий стан, щоб не плутати з
    /// «закладок ще немає».
    private var filteredEmptyState: some View {
        VStack(spacing: 0) {
            Spacer()
            EmptyStateStack {
                Image(systemName: "line.3.horizontal.decrease")
                    .font(.system(size: 48)).foregroundStyle(.quaternary)
            } content: {
                Text("entries.filter.empty")
                    .font(.callout).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            Spacer()
        }
    }

    private var emptyState: some View {
        VStack(spacing: 0) {
            Spacer()
            EmptyStateStack {
                Image(systemName: "bookmark")
                    .font(.system(size: 48)).foregroundStyle(.quaternary)
            } content: {
                VStack(spacing: 4) {
                    Text("bookmarks.empty.title").font(.headline).foregroundStyle(.primary)
                    Text("bookmarks.empty.body")
                        .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
            }
            Spacer()
        }
    }
}

#Preview {
    BookmarksListView()
        .environmentObject(BookmarksViewModel(store: InMemoryUserDataStore(), authService: LocalAuthService.shared))
        .environmentObject(ReaderViewModel(store: InMemoryUserDataStore()))
        .environmentObject(AppNavigationRouter())
        .background(Color(.systemGroupedBackground))
}
