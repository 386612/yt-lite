import SwiftUI

/// ホーム：InnerTube のホームフィード（ゲストでもおすすめ風、ログイン時は個人向け）。
/// カテゴリチップは固定クエリ検索で代替。
struct HomeView: View {
    /// 左上ロゴタップでMusic専用UIへ切り替える
    var onLogoTap: () -> Void = {}
    @EnvironmentObject private var session: PlaybackSession
    @Environment(\.ytCustomTabBarBottomInset)
    private var tabBarBottomInset
    @Environment(\.verticalSizeClass)
    private var verticalSizeClass
    @State private var videos: [VideoItem] = FeedCache.load("home")
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var selectedChip = "すべて"
    /// 選択中チップのガラスカプセルを切替時に
    /// スライドさせるための名前空間
    @Namespace private var chipGlassNamespace
    @State private var showSearch = false
    @State private var chromeHidden = false
    @State private var lastScrollY: CGFloat = 0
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

    /// 検索・遷移先では横画面ヘッダーミニをやめて
    /// 右下ミニに戻すようRootViewへ知らせる
    private func reportHeaderMiniContext() {
        NotificationCenter.default.post(
            name: .ytHeaderMiniContextChanged,
            object: nil,
            userInfo: ["tab": 0,
                       "eligible": !showSearch && path.isEmpty])
    }

    var body: some View {
        NavigationStack(path: $path) {
            // 上部バーはsafeAreaInsetで浮かせ、フィードがその下を
            // スクロールする形にする。デザインによらず既存
            // タブバーと同じすりガラスで、後ろのフィードが透ける
            VStack(spacing: 0) {
                content
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // safeAreaInsetだとチップ行を畳む時に
            // フィードの上端余白も変わってガクッと跳ねるため、
            // ヘッダーは重ねて置き、フィード側の余白は固定する
            .overlay(alignment: .top) {
                // 横画面スクロール時はチップ行だけ畳み、
                // ロゴ・検索・歯車の行（ヘッダーミニの
                // 置き場所）は残す
                VStack(spacing: 0) {
                    topBar
                    chipsRow
                        .frame(height: chromeHidden ? 0 : nil)
                        .opacity(chromeHidden ? 0 : 1)
                        .clipped()
                        .allowsHitTesting(!chromeHidden)
                }
                // 高さを明示して、すりガラス背景も
                // チップ行と同じアニメーションで畳む
                .frame(height: chromeHidden ? 44 : 92,
                       alignment: .top)
                .animation(.easeOut(duration: 0.25),
                           value: chromeHidden)
                .background(alignment: .top) {
                    // 既存タブバーと同じすりガラス
                    // （Theme.swiftのYTFrostedBackground）。
                    // Liquid Glass／公式風／既存で同じ質感。
                    // 高さを明示してチップ行と一緒に畳む
                    // （ignoresSafeAreaだと高さが即時に
                    // 切り替わり一瞬で隠れる）。上へ100pt
                    // 伸ばしてステータスバー側も覆う
                    GeometryReader { geo in
                        YTFrostedBackground()
                            .frame(width: geo.size.width + 200,
                                   height: (chromeHidden
                                            ? 44 : 92) + 100)
                            .offset(x: -100, y: -100)
                            .animation(.easeOut(duration: 0.25),
                                       value: chromeHidden)
                    }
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
            .onAppear { reportHeaderMiniContext() }
            .onChange(of: showSearch) { _, _ in
                reportHeaderMiniContext()
            }
            .onChange(of: path) { _, _ in
                reportHeaderMiniContext()
            }
            .onChange(of: verticalSizeClass) { _, sizeClass in
                if sizeClass != .compact, chromeHidden {
                    chromeHidden = false
                    NotificationCenter.default.post(
                        name: .ytChromeHiddenChanged,
                        object: nil,
                        userInfo: ["hidden": false])
                }
            }
            .task {
                // キャッシュ表示中でも裏で更新する（初回のみ全画面ローディング）
                await load()
            }
        }
    }

    // MARK: - 上部バー

    private var topBar: some View {
        YTLogoSearchBar(onLogoTap: onLogoTap,
                        onSearchTap: { showSearch = true },
                        onLoginScopeChanged: {
            // 設定でログイン状態が変わったら個人向け表示を
            // 取り直す（Music側の歯車と同じ扱い）
            Task {
                await load(forceReplace: true,
                           forceRefresh: true)
            }
        })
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
                    .accessibilityAddTraits(
                        selectedChip == chip.name
                            ? .isSelected : [])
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
        } else {
            ScrollViewReader { proxy in
            ScrollView {
                // ヘッダー（ロゴ行44＋チップ行48）分の固定余白
                Color.clear.frame(height: 92).id("home-top")
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 320),
                                             spacing: 12, alignment: .top)],
                          spacing: 6) {
                    ForEach(videos) { video in
                        VideoCardView(video: video,
                                      onVideoTap: { session.open(video) },
                                      onLiveVideoTap: { session.open($0) }) { channelID in
                            path.append(.channel(channelID))
                        }
                        .onAppear {
                            // 末尾5件以内で先読み（最後の1件だけだと止まりやすい）。
                            // 全件走査のfirstIndexではなく末尾5件だけを見る
                            if videos.suffix(5).contains(
                                where: { $0.id == video.id }) {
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
            .onScrollGeometryChange(for: CGFloat.self) {
                $0.contentOffset.y + $0.contentInsets.top
            } action: { _, y in
                let delta = y - lastScrollY
                lastScrollY = y
                // 縦画面はヘッダーを固定し、隠すのは
                // 高さの少ない横画面だけ
                let hidden = verticalSizeClass != .compact
                    ? false
                    : (y > 120 && delta > 2
                       ? true : (delta < -2 || y <= 120
                                 ? false : chromeHidden))
                if hidden != chromeHidden {
                    chromeHidden = hidden
                    NotificationCenter.default.post(
                        name: .ytChromeHiddenChanged,
                        object: nil,
                        userInfo: ["hidden": hidden])
                }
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
                // アニメーション付きで差し替えると、残った
                // カードの枠だけが新しい位置へ動き、サムネイル
                // 画像が追従せず置いていかれて見えるため即時差し替え
                videos = page.videos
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

/// ホーム／登録チャンネル共通の上部バー
/// （ロゴ＋虫眼鏡＋歯車。歯車はMusicヘッダーと同じ位置）。
/// アバターはタブバーにあるため置かない。すりガラス背景は
/// 呼び出し側で付ける（ホームはチップ行も含めて一体）
struct YTLogoSearchBar: View {
    var onLogoTap: () -> Void = {}
    var onSearchTap: () -> Void = {}
    /// 設定を閉じた時にログイン状態が変わっていた場合の通知
    /// （呼び出し側で個人向け表示を取り直す用）
    var onLoginScopeChanged: () -> Void = {}
    @AppStorage(Settings.logoTextKey) private var logoText = ""
    /// オフライン時（圏外／オフラインモード）は虫眼鏡を
    /// wifi.slashに替えて知らせる（Musicヘッダーと同じ）
    @ObservedObject private var offlineState = OfflineState.shared
    @State private var showSettings = false
    @State private var settingsLoginScope: String?

    var body: some View {
        HStack(spacing: 18) {
            // 左上ロゴタップでMusic専用UIへ切り替わる
            Button {
                onLogoTap()
            } label: {
                HStack(spacing: 5) {
                    // 公式ロゴ形状: 赤い角丸長方形（比率約1.43:1）＋
                    // 中央やや右の白い三角。SFシンボルだと比率が違う
                    ModeLogoView(isMusic: false)
                    ModeLogoTextView(
                        text: Settings.logoText(logoText),
                        color: YTColor.primaryText)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L("Musicへ切り替え"))
            Spacer()
            Button {
                onSearchTap()
            } label: {
                // オフライン時は検索が通信できないため、
                // 虫眼鏡の位置にwifi.slashを出して無効化する
                // （無効化で薄くなる濃さに詳細画面側を寄せる）
                Image(systemName: offlineState.isOffline
                      ? "wifi.slash" : "magnifyingglass")
                    .foregroundColor(YTColor.primaryText)
            }
            .buttonStyle(.plain)
            .disabled(offlineState.isOffline)
            .accessibilityLabel(offlineState.isOffline
                ? L(Settings.offlineModeEnabled
                    ? "オフラインモードです" : "オフラインです")
                : L("検索"))
            // Musicヘッダーと同じく虫眼鏡の右に歯車（設定）。
            // HStackのspacing 18・上下padding 8・title3は
            // Music側と揃えてあるため位置も同じになる
            Button {
                // 閉じた時にログイン変更があったか比べるため、
                // 開く直前のログイン状態を覚えておく
                settingsLoginScope = Auth.loginScope
                showSettings = true
            } label: {
                Image(systemName: "gearshape")
                    .foregroundColor(YTColor.primaryText)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L("設定"))
        }
        .font(.title3)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .sheet(isPresented: $showSettings, onDismiss: {
            // 設定を開いた時からログイン状態が変わった時だけ
            // 呼び出し側へ知らせる（Music側と同じ扱い）
            let scopeAtOpen = settingsLoginScope
            settingsLoginScope = nil
            guard scopeAtOpen != Auth.loginScope else { return }
            onLoginScopeChanged()
        }) {
            SettingsSheetView { }
                .ytSheetContentWidth()
                .ytSheetBackground()
        }
    }
}

/// オフライン表示（wifi.slash＋見出し＋説明＋任意の
/// 再試行）。ホーム・検索・動画詳細・Musicで共通。
/// 色だけ画面テーマに合わせて渡す
struct OfflineNoticeView: View {
    /// trueならオフラインモード、falseなら圏外の文言
    let offlineMode: Bool
    var primary: Color = YTColor.primaryText
    var secondary: Color = YTColor.secondaryText
    var spacing: CGFloat = 12
    var retryForeground: Color = YTColor.background
    var retryBackground: Color = YTColor.primaryText
    var onRetry: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: spacing) {
            Image(systemName: "wifi.slash")
                .font(.largeTitle)
                .foregroundColor(primary)
            Text(verbatim: L(offlineMode
                ? "オフラインモードです" : "オフラインです"))
                .font(.subheadline.bold())
                .foregroundColor(primary)
            Text(verbatim: L(offlineMode
                ? "オフラインモードのため表示できません"
                : "インターネット接続を確認してください"))
                .font(.footnote)
                .foregroundColor(secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            if let onRetry {
                Button(L("再試行")) { onRetry() }
                    .font(.subheadline.bold())
                    .foregroundColor(retryForeground)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    .background(retryBackground)
                    .cornerRadius(20)
            }
        }
    }
}

struct ErrorStateView: View {
    let message: String
    var onRetry: () -> Void
    /// オフライン時（圏外／オフラインモード）は生の
    /// エラー文ではなく、Musicホーム・検索と同じ
    /// オフライン表示に差し替える
    @ObservedObject private var offlineState = OfflineState.shared

    var body: some View {
        if offlineState.isOffline {
            OfflineNoticeView(
                offlineMode: Settings.offlineModeEnabled,
                spacing: 14, onRetry: onRetry)
        } else {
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
}
