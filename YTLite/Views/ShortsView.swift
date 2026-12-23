import SwiftUI
import WebKit

/// ショートタブ：縦スワイプの全画面フィード（公式方式）
struct ShortsView: View {
    var isActive: Bool
    /// 既存デザインの自前タブバーの高さ。0なら従来通り全画面。
    /// safeAreaInsetがTabView内へ伝わらないため、RootViewから渡す
    var bottomInset: CGFloat = 0
    /// Liquid Glass時だけ下端（シークバー）とタブバーの間に空ける
    /// 隙間。0なら従来通り（既存デザイン・旧iOS）
    var tabBarGap: CGFloat = 0
    @EnvironmentObject private var session: PlaybackSession

    @State private var shorts: [VideoItem] = []
    @State private var currentID: String?
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var continuation: String?
    @State private var toastMessage: String?
    @State private var toastToken = 0
    /// コメントパネルを開いているページのID。開いている間は
    /// 外側のページングスクロールを止める（コメント欄の最下部で
    /// さらにスクロールすると、その動きが外側へ伝わって
    /// 次のショートへ進んでしまうため）
    @State private var commentsOpenID: String?
    @StateObject private var player = PlayerController()

    private let api = InnerTubeData()

    var body: some View {
        ZStack {
            // 既存デザインでは下端をタブバー直上で止める
            // （全方向ignoresSafeAreaだと映像・背景がバーの後ろまで伸びる）
            Color.black.ignoresSafeArea(edges: bottomInset > 0 ? .top : .all)

            if isLoading && shorts.isEmpty {
                ProgressView().tint(.white)
            } else if let errorMessage, shorts.isEmpty {
                ErrorStateView(message: errorMessage) {
                    Task { await load() }
                }
            } else if shorts.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "bolt.square")
                        .font(.largeTitle)
                        .foregroundColor(.gray)
                    Text(verbatim: L("ショートを取得できませんでした"))
                        .font(.headline)
                        .foregroundColor(.white)
                    Button(L("再試行")) { Task { await load() } }
                        .font(.subheadline.bold())
                        .foregroundColor(.black)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 10)
                        .background(Color.white)
                        .cornerRadius(20)
                }
            } else {
                ScrollView(.vertical, showsIndicators: false) {
                    LazyVStack(spacing: 0) {
                        ForEach(shorts) { short in
                            ShortPageView(short: short,
                                          player: player,
                                          isCurrent: short.id == currentID,
                                          bottomInset: bottomInset,
                                          tabBarGap: tabBarGap,
                                          onNotInterested: {
                                              markNotInterested(short.id)
                                          },
                                          onSelectAudioShort: { video in
                                              selectAudioShort(video,
                                                               after: short.id)
                                          },
                                          onCommentsChange: { open in
                                              if open {
                                                  commentsOpenID = short.id
                                              } else if commentsOpenID
                                                            == short.id {
                                                  commentsOpenID = nil
                                              }
                                          })
                                .containerRelativeFrame([.horizontal, .vertical])
                                .id(short.id)
                                .onAppear {
                                    // 末尾3件で先読みしてスワイプを止めない
                                    if let index = shorts.firstIndex(where: { $0.id == short.id }),
                                       index >= shorts.count - 3 {
                                        Task { await loadMore() }
                                    }
                                }
                        }
                    }
                    .scrollTargetLayout()
                }
                .scrollTargetBehavior(.paging)
                .scrollPosition(id: $currentID)
                .scrollDisabled(commentsOpenID != nil)
                .ignoresSafeArea(edges: .top)
            }

            if let toastMessage {
                VStack {
                    Spacer()
                    Text(toastMessage)
                        .font(.subheadline.bold())
                        .foregroundColor(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(Color.black.opacity(0.75))
                        .cornerRadius(20)
                        .padding(.bottom, 84)
                }
                .transition(.opacity)
                .animation(.easeInOut(duration: 0.2),
                           value: toastMessage != nil)
                .allowsHitTesting(false)
            }

        }
        // 自前タブバーの分だけ画面全体を縮め、ページ下端
        // （プログレスバー・タイトル・レール）がバーに隠れないようにする。
        // Liquid Glass時はさらに隙間分を縮め、シークバーとタブバーの
        // 間を少し空ける（映像もタブバーにかからない）
        .padding(.bottom, bottomInset + tabBarGap)
        // 隙間とタブバーの後ろは黒（公式方式。映像は伸ばさない）
        .background {
            if tabBarGap > 0 {
                Color.black.ignoresSafeArea()
            }
        }
        .task {
            // ショートは別プレーヤーのため、Now Playingに
            // 止めた通常動画／曲の表示を残さない
            session.nowPlayingSuppressed = isActive
            player.sponsorBlockEnabled = false
            player.setRate(1.0)
            player.loopEnabled = !Settings.shortsAutoScroll
            // タブが選択されるまで取得しない（起動直後にホームと
            // 帯域を取り合わないため）
            if isActive, shorts.isEmpty { await load() }
        }
        .onChange(of: currentID) { _, id in
            guard isActive, let id else { return }
            SeenShorts.record(id)
            if let short = shorts.first(where: { $0.id == id }) {
                LocalWatchHistory.record(short, isShort: true)
            }
            player.load(videoID: id)
            prefetchNext(after: id)
        }
        .onChange(of: player.ended) { _, ended in
            // 自動スクロールONなら終了時に次のショートへ
            guard ended, isActive, Settings.shortsAutoScroll,
                  let id = currentID,
                  let index = shorts.firstIndex(where: { $0.id == id })
            else { return }
            if index + 1 < shorts.count {
                withAnimation { currentID = shorts[index + 1].id }
            } else {
                Task {
                    await loadMore()
                    if index + 1 < shorts.count {
                        withAnimation { currentID = shorts[index + 1].id }
                    }
                }
            }
        }
        .onChange(of: isActive) { _, active in
            player.loopEnabled = !Settings.shortsAutoScroll
            session.nowPlayingSuppressed = active
            if active {
                session.player.pause()
                if shorts.isEmpty {
                    Task { await load() }
                } else if let id = currentID ?? shorts.first?.id {
                    currentID = id
                    player.load(videoID: id)
                }
            } else {
                player.pause()
            }
        }
        .onDisappear {
            player.pause()
            session.nowPlayingSuppressed = false
        }
        // アニメーションは上部アイコン／トースト側に限定する。
        // ここ全体に付けると再生開始（isPlaying変化）の瞬間に
        // スクロールのスナップ位置までアニメーション対象になり、
        // 次のショートが下へガタッとずれて見える
        .task(id: toastToken) {
            guard toastMessage != nil else { return }
            try? await Task.sleep(nanoseconds: 1_600_000_000)
            if !Task.isCancelled { toastMessage = nil }
        }
    }

    private func load() async {
        isLoading = true
        errorMessage = nil
        continuation = nil
        do {
            var page = try await api.shorts()
            var videos = page.videos
            continuation = page.continuation
            // 再起動のたび同じショートが流れないよう、視聴済みを除外する。
            // 除外で足りなくなったらcontinuationを辿って補充する（最大3ページ）
            var fresh = videos.filter {
                !SeenShorts.contains($0.id)
                    && !NotInterestedShorts.contains($0.id)
            }
            var hops = 0
            while fresh.count < 5, let token = continuation, hops < 3 {
                hops += 1
                page = try await api.shorts(continuation: token)
                continuation = page.continuation
                let known = Set(videos.map(\.id))
                videos += page.videos.filter { !known.contains($0.id) }
                fresh = videos.filter {
                    !SeenShorts.contains($0.id)
                        && !NotInterestedShorts.contains($0.id)
                }
            }
            // 検索の並びは毎回ほぼ同じなので、初回ページは混ぜて変化をつける。
            // 全部視聴済みなら除外なしで出す（空にしない）
            shorts = (fresh.isEmpty
                ? videos.filter { !NotInterestedShorts.contains($0.id) }
                : fresh).shuffled()
            currentID = shorts.first?.id
            if isActive, let id = currentID {
                player.load(videoID: id)
                prefetchNext(after: id)
            }
        } catch {
            errorMessage = (error as? LocalizedError)?.errorDescription
                ?? error.localizedDescription
            let nsError = error as NSError
            Diag.record(
                Diag.shorts,
                "フィード取得失敗: \(nsError.domain) \(nsError.code)")
        }
        isLoading = false
    }

    /// 次の1件だけ読み込んで0秒で再生停止しておく
    /// （スクロール時にすぐ再生できる形。凌の指示）。
    /// 以前は4件並行でplayerリクエストが飛び、botフラグの
    /// 原因になった可能性があるため1件に絞り、解決の
    /// bot対策ガード（遅延・間隔）はprefetch側のまま使う。
    private func prefetchNext(after id: String) {
        guard let index = shorts.firstIndex(where: { $0.id == id })
        else {
            Diag.record(Diag.shorts,
                        "先読み見送り: 現在位置が一覧に無い")
            return
        }
        guard index + 1 < shorts.count else {
            Diag.record(
                Diag.shorts,
                "先読み見送り: 次が無い（末尾、continuation="
                    + (continuation == nil ? "無" : "有") + "）")
            return
        }
        let next = shorts[index + 1]
        let cooldown = InnerTube.cooldownRemainingMinutes
        if cooldown > 0 {
            Diag.record(
                Diag.shorts,
                "先読み: クールダウン残り\(cooldown)分"
                    + "（解決済みキャッシュが無ければ見送り）")
        }
        player.prefetch(videoID: next.id, standby: true)
        // ショート項目はチャンネル情報を持たないので先に解決しておく
        AvatarStore.shared.request(videoID: next.id,
                                   channelID: next.channelID)
        // 静止画はカバーではなく開始フレームを先に取っておく
        if let url = ITParse.shortsFirstFrameURL(videoID: next.id) {
            Task { _ = await ImageCache.shared.image(for: url) }
        }
        // 抑制ガード（3秒遅延・先読み間隔10秒・同時実行・
        // クールダウン・直近playerリクエスト5秒）と解決失敗は
        // Player内部で無言のため、8秒後に待機アイテムが
        // 出来ているかで結果だけ確認する。成功時は記録しない
        let nextID = next.id
        Task { [player] in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard !Task.isCancelled,
                  player.currentVideoID == id else { return }
            if player.standbyVideoID == nextID,
               player.standbyReady {
                return
            }
            let standbyState: String
            if player.standbyVideoID == nextID {
                standbyState = "作成済み未ready"
            } else if player.standbyVideoID == nil {
                standbyState = "無し"
            } else {
                standbyState = "別動画"
            }
            let sinceRequest = min(
                InnerTube.secondsSinceLastPlayerRequest, 9999)
            Diag.record(
                Diag.shorts,
                "先読み未完了（8秒時点）: standby=\(standbyState)"
                    + " 抑制="
                    + (Settings.prefetchSuppressionEnabled
                       ? "ON" : "OFF")
                    + " クールダウン残り="
                    + "\(InnerTube.cooldownRemainingMinutes)分"
                    + " 直近playerリクエスト=\(Int(sinceRequest))秒前"
                    + " ※見送り／解決失敗／遅延の区別は"
                    + "Player内部のため不可")
        }
    }

    /// 「興味なし」: ショート取得元（検索）にはサーバーへ送れる
    /// feedbackトークンが無いため、ローカルに記録して今後出さず、
    /// その場で次のショートへ進む
    private func markNotInterested(_ id: String) {
        NotInterestedShorts.record(id)
        SeenShorts.record(id)
        guard let index = shorts.firstIndex(where: { $0.id == id }) else {
            return
        }
        let wasCurrent = currentID == id
        let nextID = index + 1 < shorts.count
            ? shorts[index + 1].id
            : (index > 0 ? shorts[index - 1].id : nil)
        withAnimation(.easeInOut(duration: 0.2)) {
            shorts.remove(at: index)
            if wasCurrent { currentID = nextID }
        }
        if wasCurrent, nextID == nil { player.pause() }
        toastMessage = L("興味なしにしました")
        toastToken += 1
        if shorts.isEmpty {
            Task {
                await loadMore()
                if shorts.isEmpty { await load() }
            }
        }
    }

    /// 音源一覧で選んだショートへ移動する。一覧に無ければ
    /// 現在の次へ差し込んでから移動する
    private func selectAudioShort(_ video: VideoItem, after id: String) {
        if shorts.contains(where: { $0.id == video.id }) {
            if currentID != video.id {
                withAnimation { currentID = video.id }
            }
            return
        }
        if let index = shorts.firstIndex(where: { $0.id == id }) {
            shorts.insert(video, at: index + 1)
        } else {
            shorts.append(video)
        }
        withAnimation { currentID = video.id }
    }

    private func loadMore() async {
        guard let token = continuation else { return }
        continuation = nil
        do {
            let page = try await api.shorts(continuation: token)
            let known = Set(shorts.map(\.id))
            shorts += page.videos.filter {
                !known.contains($0.id) && !SeenShorts.contains($0.id)
                    && !NotInterestedShorts.contains($0.id)
            }
            continuation = page.continuation
        } catch {
            // continuationは破棄済みのため、このフィードでは
            // 末尾固定になる（再取得はタブ再表示等から）
            let nsError = error as NSError
            Diag.record(
                Diag.shorts,
                "continuation取得失敗: \(nsError.domain)"
                    + " \(nsError.code) → 末尾固定")
        }
    }
}

/// ショート1ページ
private struct ShortPageView: View {
    let short: VideoItem
    @ObservedObject var player: PlayerController
    var isCurrent: Bool
    var bottomInset: CGFloat = 0
    var tabBarGap: CGFloat = 0
    var onNotInterested: () -> Void = {}
    /// 音源一覧でショートを選んだ時（親のフィードへ移動）
    var onSelectAudioShort: (VideoItem) -> Void = { _ in }
    /// コメントパネルの開閉を親へ伝える（開いている間は
    /// 親のページングスクロールを止めてもらう）
    var onCommentsChange: (Bool) -> Void = { _ in }

    @State private var likeState = 0
    @State private var alertMessage: String?
    /// シークバー操作中の位置（0〜1、nilなら通常表示）
    @State private var scrubFraction: Double? = nil
    /// 相対シークの基準（ドラッグ判定時点の再生位置割合と
    /// 横移動量）。指の位置へ跳ばず、移動量だけ動かす
    @State private var scrubBaseFraction: Double = 0
    @State private var scrubStartOffset: CGFloat = 0
    /// 縦ドラッグと判定して無視中か（ページ送りを邪魔しない）
    @State private var scrubIgnored = false
    @State private var showComments = false
    @State private var showSaveSheet = false
    @State private var showReportSheet = false
    @State private var showAudioSheet = false
    @State private var resumeAfterReport = false
    @State private var shortComments: [CommentItem] = []
    @State private var shortCreateParams: String?
    @State private var shortCommentsToken: String?
    @State private var shortCommentCount: Int64?
    @State private var shortLikeCountText: String?
    /// 音源名・サムネイル（reel_item_watch応答から。
    /// 取れるまでは「オリジナル音源」＋チャンネルアイコン表示）
    @State private var audioInfo: ShortsAudioInfo?
    @ObservedObject private var avatarStore = AvatarStore.shared
    private let api = InnerTubeData()

    /// ショート項目自体はチャンネル情報を持たないため、解決済みの値を使う
    private var resolvedChannelID: String {
        avatarStore.resolvedChannelID(videoID: short.id,
                                      channelID: short.channelID)
    }
    private var channelTitle: String {
        short.channelTitle.isEmpty
            ? avatarStore.channelTitle(videoID: short.id) : short.channelTitle
    }
    private var channelAvatarURL: URL? {
        short.channelAvatarURL ?? avatarStore.avatarURL(for: resolvedChannelID)
    }

    var body: some View {
        ZStack {
            Color.black

            // 開始フレームの静止画を常時下に敷き、この動画の再生が
            // 始まるまで前の動画のフレームが見えないようにする。
            // カバー画像だと0秒目と絵が違い、差し替えで跳ねて見える。
            // 映像は静止画のoverlayとして同じ枠に重ねる
            // （別々に配置すると差し替え時に中心がずれて
            // 再生開始の瞬間にガタッと動いて見える）
            GeometryReader { geo in
                CachedImage(url: ITParse.shortsFirstFrameURL(
                                videoID: short.id)
                            ?? short.thumbnailURL)
                    .frame(width: geo.size.width, height: geo.size.height)
                    .clipped()
                    .overlay {
                        if isCurrent, player.currentVideoID == short.id,
                           !player.isLoading {
                            // 公式ショートは全画面fill（上下黒帯なし）。
                            // 枠はサムネイルと寸法を明示的に一致させる
                            // （overlay任せだと映像側の寸法がずれ、
                            // 再生開始の瞬間に位置が跳んで見える）
                            PlayerLayerView(player: player.player,
                                            zoomed: true)
                                .frame(width: geo.size.width,
                                       height: geo.size.height)
                        } else if player.standbyVideoID == short.id,
                                  player.standbyReady {
                            // 次の動画は読み込み済みで0秒停止中。
                            // スクロールで覗いた時も静止画ではなく
                            // 実際の0秒目フレームを見せる
                            PlayerLayerView(player: player.standbyPlayer,
                                            zoomed: true)
                                .frame(width: geo.size.width,
                                       height: geo.size.height)
                        }
                    }
                    // 差し替えにアニメーションを付けない
                    // （スクロールのスナップと干渉して跳ねる）
                    .transaction { $0.animation = nil }
            }
            // 既存デザインでは映像・サムネイルもタブバー直上で止める。
            // Liquid Glass時も隙間を空けるためタブバー手前で止める
            // （後ろは黒背景のみ）
            .ignoresSafeArea(edges: bottomInset > 0 || tabBarGap > 0
                             ? .top : .all)
            // 最初の読み込みではサムネイルのまま繋ぎ、くるくるは
            // 途中のバッファ待ちの時だけ出す（通常動画と同じ）
            if isCurrent, player.isBuffering {
                ProgressView().tint(.white)
            }
            if isCurrent, let error = player.errorMessage {
                Text(error)
                    .font(.footnote)
                    .foregroundColor(.white)
                    .multilineTextAlignment(.center)
                    .padding(24)
            }

            // 一時停止中は中央に再生アイコン（公式方式）
            if isCurrent, !player.isPlaying, !player.isLoading,
               player.errorMessage == nil {
                Image(systemName: "play.fill")
                    .font(.system(size: 64))
                    .foregroundColor(.white.opacity(0.9))
                    .shadow(color: .black.opacity(0.5), radius: 8)
                    .allowsHitTesting(false)
            }

            // 下部: 左にチャンネル行＋タイトル＋音源、右にアクションレール（公式配置）
            VStack(spacing: 0) {
                Spacer()
                HStack(alignment: .bottom, spacing: 12) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 8) {
                            AvatarView(url: channelAvatarURL, size: 32,
                                       initial: channelTitle)
                            Text(channelTitle.isEmpty ? " " : channelTitle)
                                .font(.subheadline.bold())
                                .foregroundColor(.white)
                                .lineLimit(1)
                                .shadow(color: .black.opacity(0.6), radius: 3)
                        }
                        Text(short.title)
                            .font(.subheadline)
                            .foregroundColor(.white)
                            .lineLimit(2)
                            .shadow(color: .black.opacity(0.6), radius: 3)
                        Button {
                            openAudioSheet()
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "music.note")
                                    .font(.caption)
                                Text(audioInfo?.title ?? L("オリジナル音源"))
                                    .font(.caption)
                                    .lineLimit(1)
                            }
                            .foregroundColor(.white)
                            .shadow(color: .black.opacity(0.6), radius: 3)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    Spacer(minLength: 0)
                    actionRail
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 10)
                .background(
                    LinearGradient(colors: [.clear, .black.opacity(0.55)],
                                   startPoint: .top, endPoint: .bottom)
                )
                // 下端プログレスバー（Liquid Glass時はタブバーとの間に
                // 少し隙間を空ける。既存デザインは従来通り直上）
                progressBar
            }
        }
        .task {
            avatarStore.request(videoID: short.id, channelID: short.channelID)
        }
        // コメント数といいね数はフィード項目に無いため、表示中に
        // なった1件だけ取得してアイコン下に出す（高速スワイプ時は
        // isCurrent変化でタスクがキャンセルされる）
        .task(id: isCurrent) {
            guard isCurrent,
                  (shortCommentCount ?? short.commentCount) == nil
                    || (shortLikeCountText ?? short.likeCountText) == nil
            else { return }
            let counts = await api.shortsCounts(videoID: short.id)
            if shortCommentCount == nil {
                shortCommentCount = counts.commentCount
            }
            if shortLikeCountText == nil {
                shortLikeCountText = counts.likeCountText
            }
            if audioInfo == nil {
                audioInfo = counts.audio
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            if isCurrent { player.togglePlayPause() }
        }
        // コメントは通常動画と同じ下から出るパネル（シートだと
        // 見た目・操作が通常動画と違っていた）
        .overlay {
            if showComments {
                GeometryReader { geo in
                    let panelHeight = geo.size.height * 0.65
                    ZStack(alignment: .bottom) {
                        Color.black.opacity(0.35)
                            .ignoresSafeArea()
                            .onTapGesture {
                                withAnimation(.easeInOut(duration: 0.25)) {
                                    showComments = false
                                }
                            }
                        CommentsSheetView(
                            comments: shortComments,
                            countText: (shortCommentCount
                                        ?? short.commentCount).map {
                                Format.compactCount($0)
                            },
                            createCommentParams: shortCreateParams,
                            videoID: short.id,
                            continuation: shortCommentsToken,
                            onSeek: { player.seek(to: $0) },
                            defaultHeight: panelHeight,
                            maxHeight: geo.size.height * 0.9,
                            onClose: {
                                withAnimation(.easeInOut(duration: 0.25)) {
                                    showComments = false
                                }
                            })
                        .frame(maxWidth: .infinity)
                        .ignoresSafeArea(.keyboard, edges: .bottom)
                        .transition(.move(edge: .bottom))
                    }
                }
            }
        }
        .onChange(of: showComments) { _, open in
            onCommentsChange(open)
        }
        // タブ切替等でページが消えて戻った時も、パネルの開閉と
        // 親のスクロール停止がずれないようにする
        .onAppear {
            if showComments { onCommentsChange(true) }
        }
        .onDisappear {
            if showComments { onCommentsChange(false) }
        }
        .task(id: showComments) {
            guard showComments, shortComments.isEmpty else { return }
            if let page = try? await api.watch(videoID: short.id) {
                shortCreateParams = page.createCommentParams
                if let token = page.commentsContinuation,
                   let fetched = try? await api.commentsPage(
                       continuation: token) {
                    shortComments = fetched.comments
                    shortCommentsToken = fetched.continuation
                    shortCommentCount = fetched.commentCount
                }
            }
        }
        .sheet(isPresented: $showSaveSheet) {
            SaveToPlaylistSheet(video: short)
                .ytSheetBackground()
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showReportSheet, onDismiss: {
            if resumeAfterReport, isCurrent { player.play() }
            resumeAfterReport = false
        }) {
            ShortReportView(videoID: short.id)
        }
        .sheet(isPresented: $showAudioSheet, onDismiss: {
            if resumeAfterReport, isCurrent { player.play() }
            resumeAfterReport = false
        }) {
            // 音源ページ（この音源を使ったショート一覧）は
            // reel_item_watch応答の音源パネルトークンから
            // 自前表示する。取れない場合は公式ページへ落とす
            ShortAudioView(videoID: short.id,
                           initialInfo: audioInfo,
                           onSelect: { video in
                               showAudioSheet = false
                               resumeAfterReport = video.id == short.id
                               onSelectAudioShort(video)
                           })
        }
        .alert("YTLite", isPresented: Binding(
            get: { alertMessage != nil },
            set: { if !$0 { alertMessage = nil } }
        )) {
            Button("OK", role: .cancel) { alertMessage = nil }
        } message: {
            Text(alertMessage ?? "")
        }
    }

    private var actionRail: some View {
        VStack(spacing: 16) {
            railButton(icon: likeState == 1 ? "heart.fill" : "heart",
                       label: Format.normalizeCountText(
                           shortLikeCountText ?? short.likeCountText)
                           ?? L("いいね")) {
                Task { await toggleLike() }
            }
            railButton(icon: "text.bubble.fill",
                       label: (shortCommentCount ?? short.commentCount)
                           .map { Format.compactCount($0) }
                           ?? L("コメント")) {
                showComments = true
            }
            if let url = URL(string: "https://www.youtube.com/shorts/\(short.id)") {
                ShareLink(item: url) {
                    railLabel(icon: "arrowshape.turn.up.right.fill", label: L("共有"))
                }
            }
            Menu {
                Button {
                    if Settings.isLoggedIn {
                        showSaveSheet = true
                    } else {
                        alertMessage = L("この操作にはログインが必要です。マイページからログインしてください。")
                    }
                } label: {
                    Label(L("保存"), systemImage: "bookmark")
                }
                Button {
                    onNotInterested()
                } label: {
                    Label(L("興味なし"), systemImage: "eye.slash")
                }
                Button(role: .destructive) {
                    // 公式ページ側の音声と重ならないよう止めてから開く
                    resumeAfterReport = player.isPlaying
                    player.pause()
                    showReportSheet = true
                } label: {
                    Label(L("報告"), systemImage: "flag")
                }
            } label: {
                railLabel(icon: "ellipsis", label: "")
            }
            .buttonStyle(.plain)
            // レール最下部は曲のアイコン（角丸四角、公式方式）。
            // タップで音源ページを開く（下の音源行と同じ）
            Button {
                openAudioSheet()
            } label: {
                ZStack {
                    RoundedRectangle(cornerRadius: 9)
                        .fill(Color(white: 0.25))
                    if !channelTitle.isEmpty {
                        Text(String(channelTitle.prefix(1)))
                            .font(.system(size: 15, weight: .bold))
                            .foregroundColor(.white)
                    }
                    CachedImage(url: audioInfo?.thumbnailURL
                                    ?? channelAvatarURL,
                                maxPixelSize: 128)
                }
                .frame(width: 36, height: 36)
                .clipShape(RoundedRectangle(cornerRadius: 9))
                .overlay(
                    RoundedRectangle(cornerRadius: 9)
                        .stroke(Color.white.opacity(0.8), lineWidth: 1.5)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }


    private var progressBar: some View {
        // 再生位置の更新でページ全体が再描画されないよう分離。
        // 下端の線自体は細いが、判定は上下に広げて掴めるようにする
        // （以前は表示だけでジェスチャーが無く反応しなかった）。
        // 操作中もバーは太くしない（凌の指示）。白丸だけ出し、
        // 中心をバーの中心に正確に合わせる
        GeometryReader { geo in
            let width = max(geo.size.width, 1)
            let barHeight: CGFloat = 2.5
            ZStack(alignment: .bottomLeading) {
                Rectangle().fill(Color.white.opacity(0.3))
                    .frame(height: barHeight)
                if let scrubFraction {
                    Rectangle().fill(YTColor.red)
                        .frame(width: width * scrubFraction,
                               height: barHeight)
                    Circle().fill(Color.white)
                        .frame(width: 11, height: 11)
                        // 下端揃えのままだと中心がバー中心より
                        // (11-2.5)/2=4.25pt上にずれる。下へ4.25pt
                        // ずらして白丸中心＝バー中心に合わせる。
                        // バー自体は持ち上げない（浮き上がって見える）
                        .offset(x: min(max(width * scrubFraction - 5.5, 0),
                                       width - 11),
                                y: 4.25)
                } else {
                    MiniProgressLineView(controller: player,
                                         clock: player.clock,
                                         isCurrent: isCurrent)
                        .frame(height: barHeight)
                }
            }
            // バーの下端はページ下端ぴったりに置く（既存デザインでは
            // タブバー直上、Liquid Glass時は隙間分だけ上）。
            // 操作中も位置は変えない
            .frame(maxWidth: .infinity, maxHeight: .infinity,
                   alignment: .bottomLeading)
            .contentShape(Rectangle())
            // ページ全体のタップ（一時停止切替）より優先させる。
            // 相対シーク（動画ページと同じ公式方式）：指の位置へ
            // 跳ばず、触れた時点の再生位置から横移動量だけ動かす。
            // 縦方向が支配的ならページ送りとして無視する
            .highPriorityGesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard isCurrent, player.duration > 0,
                              !scrubIgnored else { return }
                        if scrubFraction == nil {
                            // 方向が決まるまでは動かさない
                            let w = abs(value.translation.width)
                            let h = abs(value.translation.height)
                            guard max(w, h) > 6 else { return }
                            guard w > h else {
                                scrubIgnored = true
                                return
                            }
                            scrubStartOffset = value.translation.width
                            scrubBaseFraction = min(max(
                                player.clock.currentTime
                                    / player.duration, 0), 1)
                            scrubFraction = scrubBaseFraction
                        }
                        scrubFraction = min(max(
                            scrubBaseFraction
                                + Double((value.translation.width
                                          - scrubStartOffset) / width),
                            0), 1)
                    }
                    .onEnded { _ in
                        let fraction = scrubFraction
                        scrubFraction = nil
                        scrubIgnored = false
                        scrubStartOffset = 0
                        // タップだけ・縦スワイプではシークしない
                        guard let fraction, isCurrent,
                              player.duration > 0 else { return }
                        // 終端ちょうどだと終了判定になるため少し手前へ
                        player.seek(to: min(fraction * player.duration,
                                            max(player.duration - 0.1, 0)))
                    }
            )
        }
        .frame(height: 20)
        // 見た目の線は下端のまま、レイアウト高さは従来通り2.5pt分だけ
        // 占有し、判定帯は上へはみ出させる（タイトル位置を変えない）
        .padding(.top, -17.5)
    }

    private func openAudioSheet() {
        // 公式ページ側の音声と重ならないよう止めてから開く
        resumeAfterReport = player.isPlaying
        player.pause()
        showAudioSheet = true
    }


    private func railButton(icon: String, label: String,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            railLabel(icon: icon, label: label)
        }
        .buttonStyle(.plain)
    }

    private func railLabel(icon: String, label: String) -> some View {
        VStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 20))
                .foregroundColor(.white)
                .frame(width: 40, height: 40)
                .ytGlassCircle(fallback: Color.black.opacity(0.45))
            if !label.isEmpty {
                Text(label)
                    .font(.caption2.bold())
                    .foregroundColor(.white)
                    .lineLimit(1)
            }
        }
    }

    private func toggleLike() async {
        guard Settings.isLoggedIn else {
            alertMessage = L("この操作にはログインが必要です。マイページからログインしてください。")
            return
        }
        let newState = (likeState == 1) ? 0 : 1
        let action: InnerTubeData.RateAction =
            newState == 0 ? .remove : .like
        if await api.rate(videoID: short.id, action: action) {
            likeState = newState
        } else {
            alertMessage = L("操作に失敗しました。")
        }
    }
}


/// 視聴済みショートIDの永続記録。再起動後に同じものが
/// 先頭から流れてこないよう、取得時に除外する。
enum SeenShorts {
    private static let key = "ytlite.seenShorts"
    private static let cap = 600
    private static var cached: [String]?
    private static var cachedSet: Set<String>?

    private static var ids: [String] {
        if let cached { return cached }
        let saved = UserDefaults.standard.stringArray(forKey: key) ?? []
        cached = saved
        cachedSet = Set(saved)
        return saved
    }

    static func contains(_ id: String) -> Bool {
        _ = ids
        return cachedSet?.contains(id) ?? false
    }

    static func clear() {
        cached = []
        cachedSet = []
        UserDefaults.standard.removeObject(forKey: key)
    }

    static func record(_ id: String) {
        var list = ids
        list.removeAll { $0 == id }
        list.append(id)
        if list.count > cap { list.removeFirst(list.count - cap) }
        cached = list
        cachedSet = Set(list)
        UserDefaults.standard.set(list, forKey: key)
    }
}

/// 「興味なし」にしたショートIDの永続記録。
/// ショート取得元（検索）の応答にはサーバーへ送れるfeedback
/// トークンが含まれないため、ローカルで除外し続ける。
enum NotInterestedShorts {
    private static let key = "ytlite.notInterestedShorts"
    private static let cap = 1000
    private static var cached: [String]?
    private static var cachedSet: Set<String>?

    private static var ids: [String] {
        if let cached { return cached }
        let saved = UserDefaults.standard.stringArray(forKey: key) ?? []
        cached = saved
        cachedSet = Set(saved)
        return saved
    }

    static func contains(_ id: String) -> Bool {
        _ = ids
        return cachedSet?.contains(id) ?? false
    }

    static func clear() {
        cached = []
        cachedSet = []
        UserDefaults.standard.removeObject(forKey: key)
    }

    static func record(_ id: String) {
        var list = ids
        list.removeAll { $0 == id }
        list.append(id)
        if list.count > cap { list.removeFirst(list.count - cap) }
        cached = list
        cachedSet = Set(list)
        UserDefaults.standard.set(list, forKey: key)
    }
}

/// 音源ページ（この音源を使ったショート一覧）の自前表示。
/// reel_item_watch応答の音源パネルトークンをbrowseで辿る。
/// トークンが取れない・一覧が空の場合は従来の公式ページ
/// （Webシート）へ落とす
private struct ShortAudioView: View {
    let videoID: String
    var initialInfo: ShortsAudioInfo?
    var onSelect: (VideoItem) -> Void = { _ in }
    @Environment(\.dismiss) private var dismiss
    @Environment(\.ytLiquidGlass) private var liquidGlass
    @State private var info: ShortsAudioInfo?
    @State private var videos: [VideoItem] = []
    @State private var continuation: String?
    @State private var loading = true
    @State private var loadingMore = false
    @State private var failed = false
    private let api = InnerTubeData()

    var body: some View {
        if failed {
            ShortReportView(videoID: videoID, title: L("音源"),
                            message: L("公式ページの音源アイコンから、")
                                + L("この音源を使ったショートを見られます。"))
        } else {
            NavigationStack {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        HStack(spacing: 12) {
                            CachedImage(url: info?.thumbnailURL,
                                        maxPixelSize: 256)
                                .frame(width: 56, height: 56)
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                            VStack(alignment: .leading, spacing: 4) {
                                Text(info?.title ?? L("音源"))
                                    .font(.headline)
                                    .foregroundColor(YTColor.primaryText)
                                    .lineLimit(2)
                                Text(verbatim: L("この音源を使ったショート"))
                                    .font(.caption)
                                    .foregroundColor(YTColor.secondaryText)
                            }
                            Spacer(minLength: 0)
                        }
                        if loading {
                            HStack {
                                Spacer()
                                ProgressView()
                                Spacer()
                            }
                            .padding(.vertical, 32)
                        } else {
                            LazyVGrid(
                                columns: Array(
                                    repeating: GridItem(.flexible(),
                                                        spacing: 4),
                                    count: 3),
                                spacing: 12) {
                                ForEach(videos) { video in
                                    Button {
                                        onSelect(video)
                                    } label: {
                                        VStack(alignment: .leading,
                                               spacing: 4) {
                                            Rectangle()
                                                .fill(YTColor.placeholder)
                                                .aspectRatio(9.0 / 16.0,
                                                             contentMode: .fit)
                                                .overlay {
                                                    CachedImage(
                                                        url: video.thumbnailURL,
                                                        maxPixelSize: 360)
                                                }
                                                .clipped()
                                                .cornerRadius(8)
                                            Text(video.title)
                                                .font(.caption)
                                                .foregroundColor(
                                                    YTColor.primaryText)
                                                .lineLimit(2)
                                                .multilineTextAlignment(
                                                    .leading)
                                            if let views = Format.normalizeViewCountText(video.viewCountText) {
                                                Text(views)
                                                    .font(.caption2)
                                                    .foregroundColor(
                                                        YTColor.secondaryText)
                                                    .lineLimit(1)
                                            }
                                        }
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .onAppear {
                                        if video.id == videos.last?.id {
                                            Task { await loadMore() }
                                        }
                                    }
                                }
                            }
                            if loadingMore {
                                HStack {
                                    Spacer()
                                    ProgressView()
                                    Spacer()
                                }
                            }
                        }
                    }
                    .padding(16)
                }
                .background(YTColor.background)
                .navigationTitle(LK("音源"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(L("閉じる")) { dismiss() }
                    }
                    .ytToolbarGlass(liquidGlass)
                }
            }
            .ytSheetBackground()
            .task { await load() }
        }
    }

    private func load() async {
        var resolved = initialInfo
        if resolved?.continuation == nil {
            resolved = await api.shortsAudio(videoID: videoID) ?? resolved
        }
        info = resolved
        guard let token = resolved?.continuation,
              let page = try? await api.shortsAudioPage(
                  continuation: token),
              !page.videos.isEmpty
        else {
            failed = true
            loading = false
            return
        }
        videos = page.videos
        continuation = page.continuation
        loading = false
    }

    private func loadMore() async {
        guard let token = continuation, !loadingMore else { return }
        loadingMore = true
        continuation = nil
        if let page = try? await api.shortsAudioPage(
            continuation: token) {
            let known = Set(videos.map(\.id))
            videos += page.videos.filter { !known.contains($0.id) }
            continuation = page.continuation
        }
        loadingMore = false
    }
}

/// 報告用に公式ショートページをアプリ内で開く。
/// 報告フォームの送信には応答内のgetReportFormEndpointパラメータと
/// 認証付きフォーム遷移が必要で、このアプリの取得経路では
/// 取り出せないため、公式ページの「…」→「報告」から行う。
/// Cookieログイン済みの場合は同じWebViewデータストアを共有する。
private struct ShortReportView: View {
    let videoID: String
    var title = L("報告")
    var message = L("公式ページの「…」から「報告」を選んでください。")
    @Environment(\.dismiss) private var dismiss
    @Environment(\.ytLiquidGlass) private var liquidGlass

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ShortReportWebView(videoID: videoID)
                Divider()
                Text(message)
                    .font(.caption)
                    .foregroundColor(.gray)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(L("閉じる")) { dismiss() }
                }
                .ytToolbarGlass(liquidGlass)
            }
        }
    }
}

private struct ShortReportWebView: UIViewRepresentable {
    let videoID: String

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        // ログイン状態を残さずアカウントと結び付けない
        config.websiteDataStore = .nonPersistent()
        config.preferences.javaScriptCanOpenWindowsAutomatically = true
        config.allowsInlineMediaPlayback = true
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = true
        if let url = URL(string:
            "https://www.youtube.com/shorts/\(videoID)?hl=ja") {
            webView.load(URLRequest(url: url))
        }
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        // ポップアップは同じWebViewで開く
        func webView(_ webView: WKWebView,
                     createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction,
                     windowFeatures: WKWindowFeatures) -> WKWebView? {
            if navigationAction.targetFrame == nil {
                webView.load(navigationAction.request)
            }
            return nil
        }
    }
}
