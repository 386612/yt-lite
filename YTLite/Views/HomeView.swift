import SwiftUI

/// ホーム：InnerTube のホームフィード（ゲストでもおすすめ風、ログイン時は個人向け）。
/// カテゴリチップは固定クエリ検索で代替。
struct HomeView: View {
    /// 左上ロゴタップでMusic専用UIへ切り替える
    var onLogoTap: () -> Void = {}
    @EnvironmentObject private var session: PlaybackSession
    @Environment(\.ytCustomTabBarBottomInset)
    private var tabBarBottomInset
    @State private var videos: [VideoItem] = FeedCache.load("home")
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var selectedChip = "すべて"
    /// 選択中チップのガラスカプセルを切替時に
    /// スライドさせるための名前空間
    @Namespace private var chipGlassNamespace
    @State private var showSearch = false
    @State private var path: [Route] = []

    private let api = InnerTubeData()
    @State private var continuation: String?
    @State private var continuationSource: String?
    @State private var isLoadingMore = false
    /// 取得世代。チップ切替・プル更新で新しい取得が
    /// 始まったら、古い応答で一覧やcontinuation、
    /// FeedCache保存先を上書きしない
    @State private var loadGeneration = 0
    var scrollTopSignal: Int = 0

    /// チップ名 -> 検索クエリ（nil はホームフィード、"live" はライブ絞り込み検索）
    private let chips: [(name: String, query: String?)] = [
        ("すべて", nil),
        ("音楽", "音楽"),
        ("ゲーム", "ゲーム実況"),
        ("ライブ", "live"),
        ("ニュース", "ニュース"),
        ("スポーツ", "スポーツ"),
        ("エンターテイメント", "エンターテイメント"),
        ("コメディ", "お笑い"),
        ("教育", "教育"),
        ("科学技術", "科学技術"),
    ]

    var body: some View {
        NavigationStack(path: $path) {
            // 上部バーはsafeAreaInsetで浮かせ、フィードがその下を
            // スクロールする形にする。デザインによらず既存
            // タブバーと同じすりガラスで、後ろのフィードが透ける
            VStack(spacing: 0) {
                content
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .safeAreaInset(edge: .top, spacing: 0) {
                VStack(spacing: 0) {
                    topBar
                    chipsRow
                }
                .background {
                    // 既存タブバーと同じすりガラス
                    // （Theme.swiftのYTFrostedBackground）。
                    // Liquid Glass／公式風／既存で同じ質感
                    YTFrostedBackground()
                        .ignoresSafeArea(edges: .top)
                }
            }
            .background(YTColor.background)
            .navigationBarHidden(true)
            .navigationDestination(for: Route.self) { route in
                RouteDestination(route: route, path: $path)
            }
            // 検索画面は下からスライドさせずパッと出す（公式方式）。
            // fullScreenCoverの既定遷移だと下から上がってきて
            // タブバーも覆うため、同一階層のオーバーレイで
            // アニメーションなしに差し替える。タブバーは残る
            .overlay {
                if showSearch {
                    SearchView(path: $path) {
                        showSearch = false
                    }
                    .transition(.identity)
                }
            }
            .animation(nil, value: showSearch)
            // 検索表示中にホームタブを再タップしたら検索を閉じて
            // ホームフィードへ戻る。検索は同一階層のオーバーレイ
            // なので、タブ再タップ信号（scrollTopSignal）を受けても
            // 自分では閉じず、裏のフィードがスクロールするだけだった。
            // 別タブへ移動して戻ってきた時は検索（クエリ・結果・
            // スクロール位置）を残す。selectedTabの変化で閉じると、
            // 別タブ間の移動を挟んでホームへ戻るだけでも検索が
            // 消えてしまう（＋タブ経由でselectedTabが0へ戻る場合も
            // 同じ）ため、タブ移動では閉じない
            .onChange(of: scrollTopSignal) { _, _ in
                if showSearch { showSearch = false }
            }
            .task {
                // キャッシュ表示中でも裏で更新する（初回のみ全画面ローディング）
                await load()
            }
        }
    }

    // MARK: - 上部バー

    private var topBar: some View {
        YTLogoSearchBar(onLogoTap: onLogoTap) {
            showSearch = true
        }
    }

    private var chipsRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(chips, id: \.name) { chip in
                    Button {
                        withAnimation(.spring(response: 0.32, dampingFraction: 0.85)) {
                            selectedChip = chip.name
                        }
                        Task { await load(forceReplace: true) }
                    } label: {
                        chipLabel(chip.name)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
    }

    /// カテゴリチップ（公式ホーム寄せ）。文字は大きめで、
    /// 選択中だけすりガラス＋薄い赤グラデーションの
    /// カプセル背景を敷き、未選択は背景なしで文字のみ
    private func chipLabel(_ name: String) -> some View {
        let selected = selectedChip == name
        return Text(verbatim: L(name))
            .font(.system(size: 15, weight: .medium))
            .foregroundColor(YTColor.primaryText)
            .padding(.horizontal, 15)
            .padding(.vertical, 9)
            .contentShape(Capsule())
            .background {
                if selected {
                    // 背景側にmatchedGeometryEffectを付け、
                    // 切替時にカプセルが次のチップへ
                    // スライドして移動する
                    Capsule()
                        .fill(.ultraThinMaterial)
                        .overlay {
                            Capsule().fill(
                                LinearGradient(
                                    colors: [
                                        Color.red.opacity(0.22),
                                        YTColor.primaryText
                                            .opacity(0.10),
                                        YTColor.primaryText
                                            .opacity(0.04)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing))
                        }
                        .matchedGeometryEffect(
                            id: "homeChipGlass",
                            in: chipGlassNamespace)
                }
            }
    }

    // MARK: - 本文

    @ViewBuilder
    private var content: some View {
        if isLoading && videos.isEmpty {
            Spacer()
            ProgressView().tint(YTColor.primaryText)
            Spacer()
        } else if videos.isEmpty && !isLoading {
            Spacer()
            ErrorStateView(message: errorMessage ?? L("動画を取得できませんでした。")) {
                Task { await load() }
            }
            Spacer()
        } else if let errorMessage, videos.isEmpty {
            Spacer()
            ErrorStateView(message: errorMessage) {
                Task { await load() }
            }
            Spacer()
        } else {
            ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 6) {
                    Color.clear.frame(height: 1).id("home-top")
                    ForEach(videos) { video in
                        VideoCardView(video: video,
                                      onVideoTap: { session.open(video) },
                                      onLiveVideoTap: { session.open($0) }) { channelID in
                            path.append(.channel(channelID))
                        }
                        .onAppear {
                            // 末尾5件以内で先読み（最後の1件だけだと止まりやすい）
                            if let index = videos.firstIndex(where: { $0.id == video.id }),
                               index >= videos.count - 5 {
                                Task { await loadMore() }
                            }
                        }
                    }
                    if isLoadingMore {
                        ProgressView().tint(YTColor.primaryText).padding(.vertical, 12)
                    }
                }
                .padding(.bottom, 16 + tabBarBottomInset)
            }
            .refreshable { await load(forceReplace: true, forceRefresh: true) }
            .onChange(of: scrollTopSignal) { _, _ in
                // 別ページを開いた状態でタブを押したらまずルートへ
                // 戻る（マイページと同じ公式方式）
                if !path.isEmpty {
                    path = []
                } else {
                    withAnimation(.easeInOut(duration: 0.35)) {
                        proxy.scrollTo("home-top", anchor: .top)
                    }
                    // スクロールの慣性が残っていると1回目の
                    // scrollToが打ち消されることがあるため、
                    // 少し置いてもう一度寄せる（既に最上部なら
                    // 見た目は変わらない）
                    Task {
                        try? await Task.sleep(
                            nanoseconds: 300_000_000)
                        withAnimation(.easeInOut(duration: 0.35)) {
                            proxy.scrollTo("home-top",
                                           anchor: .top)
                        }
                    }
                }
            }
            }
        }
    }

    private func load(forceReplace: Bool = false,
                      forceRefresh: Bool = false) async {
        loadGeneration += 1
        let generation = loadGeneration
        // 完了時点のselectedChipで判定すると、切替前の
        // 結果を別チップのものとして保存・表示してしまう
        // ため、開始時点のチップで固定する
        let chip = selectedChip
        let scope = Auth.loginScope
        isLoadingMore = false
        if videos.isEmpty { isLoading = true }
        errorMessage = nil
        continuation = nil
        continuationSource = nil
        do {
            let page = try await fetchPage(chip: chip,
                                           continuation: nil,
                                           source: nil,
                                           forceRefresh: forceRefresh)
            guard generation == loadGeneration else { return }
            // 取得中にアカウントが切り替わっていたら、通信は
            // 新アカウントで送られた可能性もあるため、表示も
            // 保存もせずに現在の状態で取り直す
            guard Auth.loginScope == scope else {
                await load(forceReplace: true)
                return
            }
            if forceReplace || videos.isEmpty || chip != "すべて" {
                withAnimation(.easeOut(duration: 0.3)) {
                    videos = page.videos
                }
            } else {
                // 裏更新では既存の表示順を維持し、新規だけ末尾へ足す。
                // 検索/TVの取得順は毎回変わるため、丸ごと差し替えると
                // 一覧の順番が入れ替わって見えるのが原因だった。
                // 既存分は順序を保ったままメタデータだけ最新化する
                // （日付等が欠けた古いキャッシュ表示のままにならないように）
                let freshByID = Dictionary(
                    page.videos.map { ($0.id, $0) },
                    uniquingKeysWith: { first, _ in first })
                videos = videos.map { freshByID[$0.id] ?? $0 }
                let known = Set(videos.map(\.id))
                videos += page.videos.filter { !known.contains($0.id) }
            }
            if chip == "すべて" {
                FeedCache.save("home", page.videos, scope: scope)
            }
            continuation = page.continuation
            continuationSource = page.continuationSource
            AvatarStore.shared.seedFromVideos(page.videos)
            AvatarStore.shared.requestAll(
                page.videos.filter { $0.channelAvatarURL == nil }.map(\.channelID))
        } catch {
            guard generation == loadGeneration else { return }
            if Auth.loginScope != scope {
                await load(forceReplace: true)
                return
            }
            errorMessage = (error as? LocalizedError)?.errorDescription
                ?? error.localizedDescription
        }
        // 新しい取得が始まっていたら、読み込み表示は
        // そちらが所有する
        if generation == loadGeneration {
            isLoading = false
        }
    }

    private func loadMore() async {
        guard let token = continuation, !isLoadingMore, !isLoading else { return }
        // 開始時点の世代・チップ・取得元で固定し、途中で
        // チップ切替やプル更新が起きたら結果を捨てる
        let generation = loadGeneration
        let chip = selectedChip
        let source = continuationSource
        isLoadingMore = true
        defer {
            if generation == loadGeneration {
                isLoadingMore = false
            }
        }
        if let page = try? await fetchPage(chip: chip,
                                           continuation: token,
                                           source: source) {
            guard generation == loadGeneration else { return }
            let known = Set(videos.map(\.id))
            let fresh = page.videos.filter { !known.contains($0.id) }
            videos += fresh
            AvatarStore.shared.seedFromVideos(fresh)
            AvatarStore.shared.requestAll(
                fresh.filter { $0.channelAvatarURL == nil }.map(\.channelID))
            // 新規0件かつ同じトークンなら無限ループ回避で止める
            if fresh.isEmpty && page.continuation == token {
                continuation = nil
            } else {
                continuation = page.continuation
                continuationSource = page.continuationSource
            }
        }
        // 失敗時はトークンを保持（次回スクロールで再試行できる）
    }

    private func fetchPage(chip: String,
                           continuation: String?,
                           source: String?,
                           forceRefresh: Bool = false) async throws -> FeedPage {
        let query = chips.first { $0.name == chip }?.query ?? nil
        if let query {
            if query == "live" {
                // ライブ絞り込みフィルタ
                return try await api.search(query: "ライブ配信",
                                            params: "EgJAAQ==",
                                            continuation: continuation,
                                            forceRefresh: forceRefresh)
            }
            return try await api.search(query: query, continuation: continuation,
                                        forceRefresh: forceRefresh)
        }
        // 検索フォールバックのトークンは search エンドポイントで使う
        if let continuation, let source,
           source.hasPrefix("search:") {
            return try await api.search(
                query: String(source.dropFirst("search:".count)),
                continuation: continuation,
                forceRefresh: forceRefresh)
        }
        return try await api.home(continuation: continuation,
                                  source: source,
                                  forceRefresh: forceRefresh)
    }
}

/// ホーム／登録チャンネル共通の上部バー（ロゴ＋虫眼鏡だけ）。
/// アバターはタブバーにあるため置かない。すりガラス背景は
/// 呼び出し側で付ける（ホームはチップ行も含めて一体）
struct YTLogoSearchBar: View {
    var onLogoTap: () -> Void = {}
    var onSearchTap: () -> Void = {}
    @State private var notificationProbe: String?
    @AppStorage(Settings.logoTextKey) private var logoText = ""

    var body: some View {
        HStack(spacing: 18) {
            // 左上ロゴタップでMusic専用UIへ切り替わる
            Button {
                onLogoTap()
            } label: {
                HStack(spacing: 5) {
                    // 公式ロゴ形状: 赤い角丸長方形（比率約1.43:1）＋
                    // 中央やや右の白い三角。SFシンボルだと比率が違う
                    ZStack {
                        RoundedRectangle(cornerRadius: 6)
                            .fill(Color(red: 1.0, green: 0.0, blue: 0.0))
                            .frame(width: 34, height: 24)
                        Image(systemName: "play.fill")
                            .font(.system(size: 12))
                            .foregroundColor(.white)
                            .offset(x: 1)
                    }
                    Text(verbatim: Settings.logoText(logoText))
                        // 公式ロゴ書体寄せ（専用書体は同梱できないため、
                        // 字間を詰めて近づける）
                        .font(.system(size: 22, weight: .bold))
                        .tracking(-0.5)
                        .foregroundColor(YTColor.primaryText)
                        .lineLimit(1)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Spacer()
            // 通知取得の実験用ベル（公式ホーム寄せ）。
            // 取得可否を診断へ残して結果を表示する
            Button {
                Task {
                    notificationProbe =
                        await InnerTubeData().probeNotifications()
                }
            } label: {
                Image(systemName: "bell")
                    .foregroundColor(YTColor.primaryText)
            }
            .accessibilityLabel(L("通知"))
            Button {
                onSearchTap()
            } label: {
                Image(systemName: "magnifyingglass")
                    .foregroundColor(YTColor.primaryText)
            }
            .accessibilityLabel(L("検索"))
        }
        .font(.title3)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .alert("YTLite", isPresented: Binding(
            get: { notificationProbe != nil },
            set: { if !$0 { notificationProbe = nil } }
        )) {
            Button("OK", role: .cancel) {
                notificationProbe = nil
            }
        } message: {
            Text(notificationProbe ?? "")
        }
    }
}

struct ErrorStateView: View {
    let message: String
    var onRetry: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "wifi.exclamationmark")
                .font(.largeTitle)
                .foregroundColor(.gray)
            Text(message)
                .font(.footnote)
                .foregroundColor(.gray)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            Button(L("再試行")) { onRetry() }
                .font(.subheadline.bold())
                .foregroundColor(YTColor.background)
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
                .background(YTColor.primaryText)
                .cornerRadius(20)
        }
    }
}
