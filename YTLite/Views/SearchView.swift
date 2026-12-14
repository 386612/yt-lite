import SwiftUI

/// 検索画面（公式の検索ページに寄せた構成）。InnerTube search。
struct SearchView: View {
    @Binding var path: [Route]
    @Environment(\.dismiss) private var dismiss

    @State private var query = ""
    @State private var results: [VideoItem] = []
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var hasSearched = false
    @FocusState private var fieldFocused: Bool

    private let api = InnerTubeData()
    @State private var continuation: String?
    @State private var isLoadingMore = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                searchBar
                content
            }
            .background(Color.black)
            .navigationBarHidden(true)
        }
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
                    .foregroundColor(.gray)
                TextField("YouTubeを検索", text: $query)
                    .foregroundColor(.white)
                    .submitLabel(.search)
                    .focused($fieldFocused)
                    .onSubmit { Task { await runSearch() } }
                if !query.isEmpty {
                    Button {
                        query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundColor(.gray)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(Color(white: 0.16))
            .cornerRadius(10)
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
                Task { await runSearch() }
            }
            Spacer()
        } else if hasSearched && results.isEmpty {
            Spacer()
            Text("結果が見つかりませんでした")
                .font(.footnote)
                .foregroundColor(.gray)
            Spacer()
        } else {
            ScrollView {
                LazyVStack(spacing: 14) {
                    ForEach(results) { video in
                        VideoRowView(video: video)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                dismiss()
                                path.append(.video(video))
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
    }

    private func runSearch() async {
        let text = query.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return }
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
