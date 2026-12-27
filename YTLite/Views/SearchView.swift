import SwiftUI

/// 検索画面（公式寄せ：入力中は候補、未入力時は検索履歴）。InnerTube search。
struct SearchView: View {
    @Binding var path: [Route]
    /// オーバーレイ表示時の閉じ方（nilならdismiss）
    var onClose: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss

    private func close() {
        // 画面を閉じる時に録音を止める（許可確認中含む）
        voice.stop()
        if let onClose { onClose() } else { dismiss() }
    }
    @Environment(\.ytLiquidGlass) private var liquidGlass
    @Environment(\.ytCustomTabBarBottomInset)
    private var tabBarBottomInset
    @EnvironmentObject private var session: PlaybackSession
    /// オフライン時（圏外／オフラインモード）はエラー文の
    /// 代わりにMusicホームと同じオフライン表示を出す
    @ObservedObject private var offlineState = OfflineState.shared

    @State private var query = ""
    @State private var suggestions: [String] = []
    @State private var results: [VideoItem] = []
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var hasSearched = false
    /// 初回表示だけ入力欄へフォーカスする。別タブへ移動して
    /// 戻るとonAppearが再度来るため、そのたびにキーボードが
    /// 検索結果の上へ出てこないようにする
    @State private var didAutoFocus = false
    @FocusState private var fieldFocused: Bool

    private let api = InnerTubeData()
    @State private var continuation: String?
    @State private var isLoadingMore = false
    /// 検索世代。再検索・フィルタ適用・入力し直しで
    /// 新しい状態になったら、古い応答で結果や
    /// continuationを上書きしない
    @State private var searchGeneration = 0
    /// 表示中結果に対応するクエリとフィルタ。入力欄の
    /// 現在値とは切り離し、追加読み込みで混ぜない
    @State private var searchedQuery = ""
    @State private var searchedParams: String?
    @State private var suggestionTask: Task<Void, Never>?
    @StateObject private var voice = VoiceSearchController()
    @State private var showFilters = false
    @State private var uploadFilter: Int? = nil // 2=今日 3=今週 4=今月 5=今年
    @State private var typeFilter: Int? = nil // 1=動画 2=チャンネル 3=再生リスト
    @State private var durationFilter: Int? = nil // 2=4分未満 3=20分超
    @State private var liveOnly = false
    @State private var sortOrder: String? = nil // nil=関連度

    /// InnerTube 検索フィルタ params（protobuf を組み立てて base64 化）
    private var filterParams: String? {
        if let sortOrder, uploadFilter == nil, typeFilter == nil,
           durationFilter == nil, !liveOnly {
            return sortOrder
        }
        var inner: [UInt8] = []
        func field(_ number: UInt8, _ value: Int?) {
            guard let value else { return }
            inner.append(number << 3)
            inner.append(UInt8(value))
        }
        field(1, uploadFilter)
        field(2, typeFilter)
        field(3, durationFilter)
        if liveOnly { field(8, 1) }
        guard !inner.isEmpty else { return sortOrder }
        let outer: [UInt8] = [0x12, UInt8(inner.count)] + inner
        return Data(outer).base64EncodedString()
    }

    private var hasActiveFilter: Bool {
        uploadFilter != nil || typeFilter != nil || durationFilter != nil
            || liveOnly || sortOrder != nil
    }

    var body: some View {
        VStack(spacing: 0) {
            searchBar
            if voice.isRecording {
                Text(voice.transcript.isEmpty ? L("聞き取り中…") : voice.transcript)
                    .font(.subheadline)
                    .foregroundColor(.red)
                    .padding(.vertical, 6)
            }
            if let voiceError = voice.errorMessage {
                Text(voiceError)
                    .font(.caption)
                    .foregroundColor(.orange)
                    .padding(.vertical, 4)
            }
            if hasSearched {
                HStack {
                    Button {
                        showFilters = true
                    } label: {
                        Label(hasActiveFilter ? L("フィルタ（適用中）") : L("フィルタ"),
                              systemImage: "slider.horizontal.3")
                            .font(.subheadline.bold())
                            .foregroundColor(YTColor.primaryText)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(hasActiveFilter
                                        ? YTColor.surfaceDim : YTColor.surface)
                            .cornerRadius(8)
                    }
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
            }
            content
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sheet(isPresented: $showFilters) {
            filterSheet
                .ytSheetBackground()
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        // キーボード表示で枠が縮むと、背景色がキーボード下まで
        // 届かず、半透明のキーボード越しにホームのフィードが
        // 透けて見える（Liquid Glass）。背景だけセーフエリア
        // （キーボード含む）外まで広げて不透明に覆う
        .background {
            YTColor.background
                .ignoresSafeArea()
        }
        .onAppear {
            // 音声検索終了時、自アプリ再生中だけセッションを
            // 有効化したままにし、それ以外は他アプリ再開を通知
            voice.shouldKeepSessionActive = { [session] in
                session.player.isPlaybackActive
            }
            if !didAutoFocus {
                didAutoFocus = true
                fieldFocused = true
            }
        }
        .onDisappear {
            // スワイプで閉じた場合等も録音を残さない
            voice.stop()
        }
    }

    private var searchBar: some View {
        HStack(spacing: 10) {
            Button {
                close()
            } label: {
                Image(systemName: "chevron.left")
                    .foregroundColor(YTColor.primaryText)
                    .font(.title3)
            }
            .accessibilityLabel(L("戻る"))

            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundColor(YTColor.secondaryText)
                TextField(LK("YouTubeを検索"), text: $query)
                    .foregroundColor(YTColor.primaryText)
                    .submitLabel(.search)
                    .focused($fieldFocused)
                    .autocorrectionDisabled()
                    .onSubmit { Task { await runSearch(query) } }
                    .onChange(of: query) { _, newValue in
                        scheduleSuggestions(for: newValue)
                    }
                if !query.isEmpty {
                    Button {
                        // 進行中の検索結果が後から戻らないよう
                        // 世代を進めて無効化する
                        searchGeneration += 1
                        query = ""
                        suggestions = []
                        hasSearched = false
                        results = []
                        continuation = nil
                        isLoading = false
                        isLoadingMore = false
                        errorMessage = nil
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

            Button {
                voice.toggle { text in
                    query = text
                    Task { await runSearch(text) }
                }
            } label: {
                Image(systemName: voice.isRecording ? "mic.fill" : "mic")
                    .foregroundColor(voice.isRecording ? .red : YTColor.primaryText)
                    .font(.title3)
            }
            .accessibilityLabel(L("音声検索"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private var content: some View {
        if isLoading {
            Spacer()
            ProgressView().tint(YTColor.primaryText)
            Spacer()
        } else if let errorMessage {
            Spacer()
            if offlineState.isOffline {
                offlineErrorView(showRetry: true)
            } else {
                ErrorStateView(message: errorMessage) {
                    Task { await runSearch(query) }
                }
            }
            Spacer()
        } else if hasSearched {
            if results.isEmpty {
                Spacer()
                Text(verbatim: L("結果が見つかりませんでした"))
                    .font(.footnote)
                    .foregroundColor(YTColor.secondaryText)
                Spacer()
            } else {
                ScrollView {
                    // ホームと同じ大カード（サムネイル全幅16:9）。
                    // カード全体へonTapGesture/contentShapeを付けると
                    // 中の「…」メニューやアバターが反応しなくなるため、
                    // 開く操作はVideoCardView側のサムネイル／情報行
                    // ボタンに任せ、ここでは外側に判定を足さない。
                    // サムネイル判定は表示枠（16:9）に一致済み
                    LazyVStack(spacing: 6) {
                        ForEach(results) { video in
                            VideoCardView(video: video,
                                          onVideoTap: {
                                              close()
                                              session.open(video)
                                          },
                                          onLiveVideoTap: {
                                              close()
                                              session.open($0)
                                          }) { channelID in
                                close()
                                path.append(.channel(channelID))
                            }
                            .onAppear {
                                if video.id == results.last?.id {
                                    Task { await loadMore() }
                                }
                            }
                        }
                        if isLoadingMore {
                            ProgressView().tint(YTColor.primaryText).padding(.vertical, 12)
                        }
                    }
                    .padding(.top, 10)
                    .padding(.bottom, 10 + tabBarBottomInset)
                }
            }
        } else if query.trimmingCharacters(in: .whitespaces).isEmpty {
            if offlineState.isOffline
                && Settings.searchHistory.isEmpty {
                // 履歴が無い時は空白にせずオフライン表示
                Spacer()
                offlineErrorView(showRetry: false)
                Spacer()
            } else {
            // 検索履歴（公式の未入力状態）
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Settings.searchHistory, id: \.self) { history in
                        suggestionRow(icon: "clock.arrow.circlepath", text: history)
                    }
                }
                .padding(.top, 4)
                .padding(.bottom, tabBarBottomInset)
            }
            }
        } else if offlineState.isOffline
            && suggestions.isEmpty {
            // 候補が取れない時は空白にせずオフライン表示
            Spacer()
            offlineErrorView(showRetry: false)
            Spacer()
        } else {
            // 検索候補
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(suggestions, id: \.self) { suggestion in
                        suggestionRow(icon: "magnifyingglass", text: suggestion)
                    }
                }
                .padding(.top, 4)
                .padding(.bottom, tabBarBottomInset)
            }
        }
    }

    /// Musicホームと同じ形のオフライン表示
    /// （wifi.slash＋見出し＋説明）。色だけテーマに合わせる
    private func offlineErrorView(
        showRetry: Bool) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "wifi.slash")
                .font(.largeTitle)
                .foregroundColor(YTColor.primaryText)
            Text(verbatim: L(Settings.offlineModeEnabled
                ? "オフラインモードです" : "オフラインです"))
                .font(.subheadline.bold())
                .foregroundColor(YTColor.primaryText)
            Text(verbatim: L(Settings.offlineModeEnabled
                ? "オフラインモードのため表示できません"
                : "インターネット接続を確認してください"))
                .font(.footnote)
                .foregroundColor(YTColor.secondaryText)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            if showRetry {
                Button(L("再試行")) {
                    Task { await runSearch(query) }
                }
                .font(.subheadline.bold())
                .foregroundColor(YTColor.background)
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
                .background(YTColor.primaryText)
                .cornerRadius(20)
            }
        }
    }

    private func suggestionRow(icon: String, text: String) -> some View {
        HStack(spacing: 16) {
            Image(systemName: icon)
                .foregroundColor(YTColor.primaryText)
                .frame(width: 22)
            Text(text)
                .font(.subheadline.bold())
                .foregroundColor(YTColor.primaryText)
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
        // 表示中結果と違う入力になったら、進行中の検索／
        // 追加読み込みを無効化する。候補タップ等で検索
        // クエリそのものが入った場合は無効化しない
        if trimmed != searchedQuery {
            searchGeneration += 1
            continuation = nil
            isLoading = false
            isLoadingMore = false
        } else if hasSearched || isLoading {
            // 候補タップ・音声検索で検索クエリが入った分。
            // 結果表示を候補表示へ戻さない
            return
        }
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
        searchGeneration += 1
        let generation = searchGeneration
        // 開始時点のクエリとフィルタで固定する
        let params = filterParams
        searchedQuery = text
        searchedParams = params
        fieldFocused = false
        Settings.addSearchHistory(text)
        isLoading = true
        isLoadingMore = false
        errorMessage = nil
        hasSearched = true
        continuation = nil
        do {
            let page = try await api.search(query: text, params: params)
            guard generation == searchGeneration else { return }
            results = page.videos
            AvatarStore.shared.seedFromVideos(page.videos)
            continuation = page.continuation
        } catch {
            guard generation == searchGeneration else { return }
            errorMessage = (error as? LocalizedError)?.errorDescription
                ?? error.localizedDescription
        }
        if generation == searchGeneration {
            isLoading = false
        }
    }

    private var filterSheet: some View {
        NavigationStack {
            List {
                Section(LK("アップロード日")) {
                    filterRow(title: L("指定なし"), selected: uploadFilter == nil) {
                        uploadFilter = nil
                    }
                    filterRow(title: L("今日"), selected: uploadFilter == 2) { uploadFilter = 2 }
                    filterRow(title: L("今週"), selected: uploadFilter == 3) { uploadFilter = 3 }
                    filterRow(title: L("今月"), selected: uploadFilter == 4) { uploadFilter = 4 }
                    filterRow(title: L("今年"), selected: uploadFilter == 5) { uploadFilter = 5 }
                }
                Section(LK("タイプ")) {
                    filterRow(title: L("指定なし"), selected: typeFilter == nil && !liveOnly) {
                        typeFilter = nil
                        liveOnly = false
                    }
                    filterRow(title: L("動画"), selected: typeFilter == 1) {
                        typeFilter = 1
                        liveOnly = false
                    }
                    filterRow(title: L("チャンネル"), selected: typeFilter == 2) {
                        typeFilter = 2
                        liveOnly = false
                    }
                    filterRow(title: L("再生リスト"), selected: typeFilter == 3) {
                        typeFilter = 3
                        liveOnly = false
                    }
                    filterRow(title: L("ライブ配信中"), selected: liveOnly) {
                        liveOnly = true
                        typeFilter = nil
                    }
                }
                Section(LK("長さ")) {
                    filterRow(title: L("指定なし"), selected: durationFilter == nil) {
                        durationFilter = nil
                    }
                    filterRow(title: L("4分未満"), selected: durationFilter == 2) {
                        durationFilter = 2
                    }
                    filterRow(title: L("20分超"), selected: durationFilter == 3) {
                        durationFilter = 3
                    }
                }
                Section(LK("並び替え")) {
                    filterRow(title: L("関連度"), selected: sortOrder == nil) { sortOrder = nil }
                    filterRow(title: L("アップロード日"), selected: sortOrder == "EgISAhAB") {
                        sortOrder = "EgISAhAB"
                    }
                    filterRow(title: L("再生回数"), selected: sortOrder == "EgISAhAC") {
                        sortOrder = "EgISAhAC"
                    }
                    filterRow(title: L("評価"), selected: sortOrder == "EgISAhAD") {
                        sortOrder = "EgISAhAD"
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(YTColor.background)
            .navigationTitle(LK("検索フィルタ"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(L("適用")) {
                        showFilters = false
                        Task { await runSearch(query) }
                    }
                }
                .ytToolbarGlass(liquidGlass)
            }
        }
    }

    private func filterRow(title: String, selected: Bool,
                           action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title).foregroundColor(YTColor.primaryText)
                Spacer()
                if selected {
                    Image(systemName: "checkmark")
                        .foregroundColor(YTColor.primaryText)
                }
            }
        }
    }

    private func loadMore() async {
        guard let token = continuation, !isLoadingMore, !isLoading else { return }
        // 入力欄の現在値ではなく、表示中結果のクエリと
        // フィルタで続きを取る。途中で再検索や入力し直しが
        // 起きたら結果を捨てる
        let generation = searchGeneration
        let text = searchedQuery
        let params = searchedParams
        isLoadingMore = true
        defer {
            if generation == searchGeneration {
                isLoadingMore = false
            }
        }
        if let page = try? await api.search(query: text, params: params,
                                            continuation: token) {
            guard generation == searchGeneration else { return }
            let known = Set(results.map(\.id))
            results += page.videos.filter { !known.contains($0.id) }
            AvatarStore.shared.seedFromVideos(page.videos)
            continuation = page.continuation
        } else if generation == searchGeneration {
            continuation = nil
        }
    }
}
