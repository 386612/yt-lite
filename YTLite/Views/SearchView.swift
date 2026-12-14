import SwiftUI

/// 検索画面（公式寄せ：入力中は候補、未入力時は検索履歴）。InnerTube search。
struct SearchView: View {
    @Binding var path: [Route]
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var session: PlaybackSession

    @State private var query = ""
    @State private var suggestions: [String] = []
    @State private var results: [VideoItem] = []
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var hasSearched = false
    @FocusState private var fieldFocused: Bool

    private let api = InnerTubeData()
    @State private var continuation: String?
    @State private var isLoadingMore = false
    @State private var suggestionTask: Task<Void, Never>?

    var body: some View {
        VStack(spacing: 0) {
            searchBar
            content
        }
        .background(YTColor.background)
        .preferredColorScheme(.dark)
        .onAppear { fieldFocused = true }
    }

    private var searchBar: some View {
        HStack(spacing: 10) {
            Button {
                dismiss()
            } label: {
                Image(systemName: "chevron.left")
                    .foregroundColor(.white)
                    .font(.title3)
            }

            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundColor(YTColor.secondaryText)
                TextField("YouTubeを検索", text: $query)
                    .foregroundColor(.white)
                    .submitLabel(.search)
                    .focused($fieldFocused)
                    .autocorrectionDisabled()
                    .onSubmit { Task { await runSearch(query) } }
                    .onChange(of: query) { _, newValue in
                        scheduleSuggestions(for: newValue)
                    }
                if !query.isEmpty {
                    Button {
                        query = ""
                        suggestions = []
                        hasSearched = false
                        results = []
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundColor(YTColor.secondaryText)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(YTColor.surface)
            .cornerRadius(10)

            Image(systemName: "mic.fill")
                .foregroundColor(.white)
                .font(.title3)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private var content: some View {
        if isLoading {
            Spacer()
            ProgressView().tint(.white)
            Spacer()
        } else if let errorMessage {
            Spacer()
            ErrorStateView(message: errorMessage) {
                Task { await runSearch(query) }
            }
            Spacer()
        } else if hasSearched {
            if results.isEmpty {
                Spacer()
                Text("結果が見つかりませんでした")
                    .font(.footnote)
                    .foregroundColor(YTColor.secondaryText)
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(spacing: 14) {
                        ForEach(results) { video in
                            VideoRowView(video: video)
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    dismiss()
                                    session.open(video)
                                }
                                .onAppear {
                                    if video.id == results.last?.id {
                                        Task { await loadMore() }
                                    }
                                }
                        }
                        if isLoadingMore {
                            ProgressView().tint(.white).padding(.vertical, 12)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                }
            }
        } else if query.trimmingCharacters(in: .whitespaces).isEmpty {
            // 検索履歴（公式の未入力状態）
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Settings.searchHistory, id: \.self) { history in
                        suggestionRow(icon: "clock.arrow.circlepath", text: history)
                    }
                }
                .padding(.top, 4)
            }
        } else {
            // 検索候補
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(suggestions, id: \.self) { suggestion in
                        suggestionRow(icon: "magnifyingglass", text: suggestion)
                    }
                }
                .padding(.top, 4)
            }
        }
    }

    private func suggestionRow(icon: String, text: String) -> some View {
        HStack(spacing: 16) {
            Image(systemName: icon)
                .foregroundColor(.white)
                .frame(width: 22)
            Text(text)
                .font(.subheadline.bold())
                .foregroundColor(.white)
                .lineLimit(1)
            Spacer()
            Image(systemName: "arrow.up.left")
                .font(.caption)
                .foregroundColor(YTColor.secondaryText)
                .onTapGesture { query = text }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .contentShape(Rectangle())
        .onTapGesture {
            query = text
            Task { await runSearch(text) }
        }
    }

    private func scheduleSuggestions(for text: String) {
        suggestionTask?.cancel()
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else {
            suggestions = []
            return
        }
        hasSearched = false
        suggestionTask = Task {
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            let fetched = await api.suggestions(query: trimmed)
            guard !Task.isCancelled else { return }
            suggestions = fetched
        }
    }

    private func runSearch(_ rawQuery: String) async {
        let text = rawQuery.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return }
        fieldFocused = false
        Settings.addSearchHistory(text)
        isLoading = true
        errorMessage = nil
        hasSearched = true
        continuation = nil
        do {
            let page = try await api.search(query: text)
            results = page.videos
            continuation = page.continuation
        } catch {
            errorMessage = (error as? LocalizedError)?.errorDescription
                ?? error.localizedDescription
        }
        isLoading = false
    }

    private func loadMore() async {
        guard let token = continuation, !isLoadingMore, !isLoading else { return }
        isLoadingMore = true
        if let page = try? await api.search(query: query, continuation: token) {
            let known = Set(results.map(\.id))
            results += page.videos.filter { !known.contains($0.id) }
            continuation = page.continuation
        } else {
            continuation = nil
        }
        isLoadingMore = false
    }
}
