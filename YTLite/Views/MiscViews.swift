import SwiftUI

// MARK: - プレースホルダ系タブ

struct ShortsPlaceholderView: View {
    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 12) {
                Image(systemName: "bolt.square")
                    .font(.largeTitle)
                    .foregroundColor(.gray)
                Text("ショートは未実装です")
                    .font(.headline)
                    .foregroundColor(.white)
                Text("InnerTube のショートフィード対応は後段で検討します。")
                    .font(.footnote)
                    .foregroundColor(.gray)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 40)
            }
        }
    }
}

struct CreatePlaceholderView: View {
    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 12) {
                Image(systemName: "plus.circle")
                    .font(.largeTitle)
                    .foregroundColor(.gray)
                Text("作成は未実装です")
                    .font(.headline)
                    .foregroundColor(.white)
                Text("アップロードには対応していません。")
                    .font(.footnote)
                    .foregroundColor(.gray)
            }
        }
    }
}

// MARK: - 登録チャンネル

struct SubscriptionsView: View {
    @Binding var selectedTab: Int
    @State private var videos: [VideoItem] = []
    @State private var continuation: String?
    @State private var isLoading = false
    @State private var isLoadingMore = false
    @State private var errorMessage: String?
    @State private var path: [Route] = []

    private let api = InnerTubeData()

    var body: some View {
        NavigationStack(path: $path) {
            VStack(spacing: 0) {
                HStack {
                    Text("登録チャンネル")
                        .font(.title3.bold())
                        .foregroundColor(.white)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                content
            }
            .background(Color.black)
            .navigationBarHidden(true)
            .navigationDestination(for: Route.self) { route in
                switch route {
                case .video(let video):
                    VideoView(video: video, path: $path)
                case .channel(let channelID):
                    ChannelView(channelID: channelID, path: $path)
                }
            }
            .task {
                if Settings.hasCookies && videos.isEmpty { await load() }
            }
            .onChange(of: selectedTab) { _, tab in
                if tab == 3 && Settings.hasCookies && videos.isEmpty {
                    Task { await load() }
                }
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        if !Settings.hasCookies {
            Spacer()
            VStack(spacing: 14) {
                Image(systemName: "rectangle.stack")
                    .font(.largeTitle)
                    .foregroundColor(.gray)
                Text("登録チャンネルの新着")
                    .font(.headline)
                    .foregroundColor(.white)
                Text("ログインすると、登録チャンネルの新着動画がここに表示されます。\nマイページでCookieを貼り付けてください。")
                    .font(.footnote)
                    .foregroundColor(.gray)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 40)
                Button("マイページで設定する") { selectedTab = 4 }
                    .font(.subheadline.bold())
                    .foregroundColor(.black)
                    .padding(.horizontal, 24)
                    .padding(.vertical, 10)
                    .background(Color.white)
                    .cornerRadius(20)
            }
            Spacer()
        } else if isLoading && videos.isEmpty {
            Spacer()
            ProgressView().tint(.white)
            Spacer()
        } else if let errorMessage, videos.isEmpty {
            Spacer()
            ErrorStateView(message: errorMessage) {
                Task { await load() }
            }
            Spacer()
        } else {
            ScrollView {
                LazyVStack(spacing: 6) {
                    ForEach(videos) { video in
                        VideoCardView(video: video) {
                            path.append(.channel(video.channelID))
                        }
                        .contentShape(Rectangle())
                        .onTapGesture { path.append(.video(video)) }
                        .onAppear {
                            if video.id == videos.last?.id {
                                Task { await loadMore() }
                            }
                        }
                    }
                    if isLoadingMore {
                        ProgressView().tint(.white).padding(.vertical, 12)
                    }
                }
                .padding(.bottom, 16)
            }
            .refreshable { await load() }
        }
    }

    private func load() async {
        isLoading = true
        errorMessage = nil
        continuation = nil
        do {
            let page = try await api.subscriptions()
            videos = page.videos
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
        if let page = try? await api.subscriptions(continuation: token) {
            let known = Set(videos.map(\.id))
            videos += page.videos.filter { !known.contains($0.id) }
            continuation = page.continuation
        } else {
            continuation = nil
        }
        isLoadingMore = false
    }
}

// MARK: - 履歴

struct HistoryView: View {
    @Binding var path: [Route]
    @State private var videos: [VideoItem] = []
    @State private var continuation: String?
    @State private var isLoading = true
    @State private var isLoadingMore = false
    @State private var errorMessage: String?

    private let api = InnerTubeData()

    var body: some View {
        Group {
            if isLoading && videos.isEmpty {
                ProgressView().tint(.white)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let errorMessage, videos.isEmpty {
                ErrorStateView(message: errorMessage) {
                    Task { await load() }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 14) {
                        ForEach(videos) { video in
                            VideoRowView(video: video)
                                .contentShape(Rectangle())
                                .onTapGesture { path.append(.video(video)) }
                                .onAppear {
                                    if video.id == videos.last?.id {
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
        .background(Color.black)
        .navigationTitle("履歴")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(Color.black, for: .navigationBar)
        .task { await load() }
    }

    private func load() async {
        isLoading = true
        errorMessage = nil
        continuation = nil
        do {
            let page = try await api.history()
            videos = page.videos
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
        if let page = try? await api.history(continuation: token) {
            let known = Set(videos.map(\.id))
            videos += page.videos.filter { !known.contains($0.id) }
            continuation = page.continuation
        } else {
            continuation = nil
        }
        isLoadingMore = false
    }
}

// MARK: - マイページ（設定）

struct MyPageView: View {
    @State private var cookieInput = Settings.cookies
    @State private var savedMessage: String?
    @State private var path: [Route] = []

    var body: some View {
        NavigationStack(path: $path) {
            Form {
                Section {
                    HStack(spacing: 14) {
                        Circle()
                            .fill(Color(white: 0.25))
                            .frame(width: 56, height: 56)
                            .overlay(
                                Image(systemName: "person.fill")
                                    .foregroundColor(.gray)
                                    .font(.title2)
                            )
                        VStack(alignment: .leading, spacing: 2) {
                            Text(Settings.hasCookies ? "ログイン中（Cookie）" : "ゲスト")
                                .font(.headline)
                                .foregroundColor(.white)
                            Text(Settings.hasCookies
                                 ? "登録チャンネル・履歴が使えます"
                                 : "Cookieを設定すると登録チャンネル・履歴が使えます")
                                .font(.caption)
                                .foregroundColor(.gray)
                        }
                    }
                    .listRowBackground(Color.black)
                }

                if Settings.hasCookies {
                    Section {
                        NavigationLink {
                            HistoryView(path: $path)
                        } label: {
                            Label("履歴", systemImage: "clock.arrow.circlepath")
                        }
                    }
                }

                Section("ログイン（Cookie）") {
                    TextField("Cookie文字列を貼り付け", text: $cookieInput, axis: .vertical)
                        .lineLimit(3...6)
                        .font(.caption.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("保存") {
                        Settings.cookies = cookieInput
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        savedMessage = Settings.hasCookies
                            ? "保存しました。登録チャンネルタブで読み込みます。"
                            : "Cookieを削除しました。"
                    }
                    if Settings.hasCookies {
                        Button("ログアウト（Cookie削除）", role: .destructive) {
                            Settings.cookies = ""
                            cookieInput = ""
                            savedMessage = "Cookieを削除しました。"
                        }
                    }
                    if let savedMessage {
                        Text(savedMessage)
                            .font(.caption)
                            .foregroundColor(.gray)
                    }
                    Text("PCブラウザでYouTubeにログインし、開発者ツールのNetworkタブ等からCookie文字列をコピーして貼ってください（手順はREADME）。Cookieは端末内のみに保存されます。")
                        .font(.caption)
                        .foregroundColor(.gray)
                    Text("⚠️ これは非公式なログイン方式です。YouTube側の仕様変更で使えなくなる場合があり、アカウントへの警告等のリスクは自己責任です。メインアカウントでの利用は推奨しません。")
                        .font(.caption)
                        .foregroundColor(.orange)
                }

                Section("このアプリについて") {
                    LabeledContent("バージョン", value: "0.2.0")
                    Text("データ取得・再生ともInnerTube（非公式）を使う軽量クライアントです。APIキーは不要です。個人利用向け。")
                        .font(.caption)
                        .foregroundColor(.gray)
                }
            }
            .scrollContentBackground(.hidden)
            .background(Color.black)
            .navigationTitle("マイページ")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(Color.black, for: .navigationBar)
            .navigationDestination(for: Route.self) { route in
                switch route {
                case .video(let video):
                    VideoView(video: video, path: $path)
                case .channel(let channelID):
                    ChannelView(channelID: channelID, path: $path)
                }
            }
        }
    }
}
