import SwiftUI
import UIKit
import NaturalLanguage

/// 全画面回転・プルで枠を動かすプレーヤーだけを切り出したビュー。
/// 進行度はFullscreenTransitionStateだけが持ち、このビューと
/// PlayerViewだけが購読する。動画ページ下部・ホーム・Musicは
/// ドラッグや回転補間のたびに再評価されず、枠・オフセット・
/// 不透明度の補間はCore Animation側の変換で進む
private struct UnifiedPlayerView: View {
    @EnvironmentObject private var session: PlaybackSession
    @ObservedObject var fullscreenTransition: FullscreenTransitionState
    let geo: GeometryProxy

    /// インライン／横全画面共通の単一プレーヤー。
    /// 同じPlayerView（＝同じAVPlayerLayer）を常駐させ、
    /// 全画面時は枠だけ画面いっぱいへ広げる。回転でレイヤーを
    /// 張り替えないため、黒点滅・サムネイル／静止画の繋ぎが不要で、
    /// 映像が動きながら回転する（公式方式）。
    /// 枠の補間（進行度・プル開始位置・上下プル）は従来の
    /// 全画面オーバーレイと同じ計算を使い、動きを変えない
    var body: some View {
        // 画面全体の寸法はウィンドウ実寸から取る。geoはセーフエリア
        // 内側の寸法で、geo.safeAreaInsetsも内側基準では0になるため
        // 全画面の枠計算には使えない（横向きで左右が欠ける）
        let window = UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
        let fullSize = window?.bounds.size ?? geo.size
        let windowTopInset = window?.safeAreaInsets.top ?? 0
        let origin = geo.frame(in: .global).origin

        // インライン配置（セーフエリア下の16:9）
        var frameWidth = geo.size.width
        var frameHeight = geo.size.width * 9.0 / 16.0
        var frameX: CGFloat = 0
        var frameY: CGFloat = 0
        var backdropOpacity: Double = 0
        var dragScale: CGFloat = 1

        if session.isFullscreen {
            // 枠の高さ・上端位置は進行度で連続補間する。進行度0では
            // インライン位置と完全に一致し、1では全面になる
            let progress = fullscreenTransition.progress
            // 上下プル中は回転させず垂直にだけずらす（公式方式）
            let dragOffset = fullscreenTransition.dragOffset
            let dragAmount = min(abs(dragOffset) / 500, 1)
            // インライン高さは短辺基準で固定する。現在の幅基準だと
            // 回転途中で幅と高さが入れ替わる瞬間に高さが跳ぶ
            let shortSide = min(fullSize.width, fullSize.height)
            let inlineHeight = shortSide * 9.0 / 16.0
            let baseHeight = inlineHeight
                + (fullSize.height - inlineHeight) * progress
            // 上プルで入った時の開始倍率（インライン側の下端固定拡大
            // 1+プル量*0.27と一致させる）
            let pullScale = 1 + fullscreenTransition.startPull * 0.27
            // 縦→横の間、枠の大きさは進行度ではなくインターフェースの
            // 実寸に追従させる。開始時の大きさを下限にし、実寸が
            // それを超えた分だけ広げることで、縮む区間を無くす
            frameWidth = fullscreenTransition.entering
                ? max(fullSize.width, shortSide * pullScale)
                : fullSize.width
            frameHeight = max(
                fullscreenTransition.entering
                    ? min(frameWidth * 9.0 / 16.0,
                          max(baseHeight, inlineHeight * pullScale))
                    : baseHeight, 1)
            // 着地位置はステータスバー表示中に記録したセーフエリアを
            // 使う。全画面中はステータスバー非表示でその場の値が
            // 変わり、インライン位置とずれてワープするため
            let topInset = max(windowTopInset, session.portraitSafeTop)
            // 縦→横では下端をインラインの下端に固定したまま枠を
            // 広げる（上プル拡大と同じ下端固定）
            let portraitTop = topInset
                - fullscreenTransition.startPull * 60
            let frameTop = fullscreenTransition.entering
                ? max(0, topInset + inlineHeight - frameHeight)
                : portraitTop * (1 - progress)
            // 画面座標からgeo座標へ変換（geo原点はセーフエリア内側）
            frameX = (fullSize.width - frameWidth) / 2 - origin.x
            frameY = frameTop + dragOffset * progress - origin.y
            dragScale = 1 - dragAmount * 0.08 * progress
            // プル中は少し透けて裏の動画ページが見える
            backdropOpacity = Double(progress)
                * (1 - Double(dragAmount) * 0.55)
        }

        return ZStack(alignment: .topLeading) {
            // 全画面時の黒背景（インライン時は透明＋タッチ透過で
            // 下のコンテンツを塞がない）
            Color.black
                .opacity(backdropOpacity)
                .frame(width: fullSize.width, height: fullSize.height)
                .offset(x: -origin.x, y: -origin.y)
                .allowsHitTesting(session.isFullscreen)
            PlayerView(
                controller: session.player,
                transition: session.transition,
                fullscreenTransition: session.fullscreenTransition,
                onMinimize: { session.minimize(initialVelocity: $0) },
                danmakuEnabled: $session.danmakuOn,
                interfaceLandscape: fullSize.width > fullSize.height
            )
            .frame(width: frameWidth, height: frameHeight)
            .offset(x: frameX, y: frameY)
            .scaleEffect(dragScale)
        }
        .frame(width: geo.size.width, height: geo.size.height,
               alignment: .topLeading)
    }
}

/// コメント／チャットリプレイの横ページャ状態。
/// VideoView本体の@Stateに置くと、ドラッグのたびに
/// 動画ページ全体（タイトル・関連動画等）が再評価されるため、
/// ずれを付けるモディファイアとインジケータだけが購読する
/// （CommentPanelLayoutStateと同じ方式）
@MainActor
private final class CommentPagerState: ObservableObject {
    @Published var page = 0 // 0=コメント 1=チャットリプレイ
    @Published var drag: CGFloat = 0
}

/// ページャの横ずれ。isReplayCard側は1ページ分右に置く
private struct CommentPagerOffsetModifier: ViewModifier {
    @ObservedObject var pager: CommentPagerState
    let width: CGFloat
    let isReplayCard: Bool

    func body(content: Content) -> some View {
        let offset = -CGFloat(pager.page) * width + pager.drag
            + (isReplayCard ? width : 0)
        content.offset(x: offset)
    }
}

/// 右上の丸印インジケータ（公式方式）。現在のページだけ
/// 横長の丸になり、もう一方は小さい丸
private struct CommentPagerIndicator: View {
    @ObservedObject var pager: CommentPagerState

    var body: some View {
        HStack(spacing: 5) {
            ForEach(0..<2, id: \.self) { page in
                Capsule()
                    .fill(page == pager.page
                          ? YTColor.primaryText
                          : YTColor.secondaryText.opacity(0.5))
                    .frame(width: page == pager.page ? 16 : 6,
                           height: 6)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: pager.page)
    }
}

/// 動画ページ：上部プレーヤー固定＋下スクロール（公式の構成）
struct VideoView: View {
    let video: VideoItem
    @Binding var path: [Route]
    @EnvironmentObject private var session: PlaybackSession

    @State private var detail: VideoItem?
    @State private var channel: ChannelItem?
    @State private var comments: [CommentItem] = []
    @State private var upNext: [VideoItem] = []
    // 読み込み中表示用。取得が終わるまで動画一覧・コメント欄が
    // 空欄のままだった（再生開始を優先して詳細取得を遅らせる分、
    // 空欄の時間も長かった）
    @State private var detailLoading = true
    @State private var loadDetailsRunning = false
    @State private var commentsLoading = true
    @State private var showDescription = false
    @State private var showCommentsSheet = false

    @State private var isSubscribed = false
    @State private var subscribeTouched = false
    @State private var likeState = 0 // 0=なし 1=いいね 2=低評価
    @State private var actionBusy = false
    @State private var alertMessage: String?

    @State private var timedToken: String?
    @State private var commentsToken: String?
    @State private var commentsNextToken: String?
    @State private var commentsSortTokens: CommentSortTokens?
    @State private var createCommentParams: String?
    @State private var liveChatContinuation: String?
    @State private var liveChatTopContinuation: String?
    @State private var liveChatAllContinuation: String?
    @State private var liveChatStartsWithTop: Bool?
    // 配信終了後のチャットリプレイかどうか。公式同様、終了後は
    // コメントプレビューが先に出て、カード全体を横スライドすると
    // 「チャットのリプレイ」のカードへ切り替わる
    // （右上の丸印インジケータで現在位置を表示）
    @State private var liveChatIsReplay = false
    @State private var liveChatSendParams: String?
    @State private var chatReplayShown = false
    /// ページャ状態は購読しない形で持つ（@StateObjectにすると
    /// ドラッグのたびに動画ページ全体が再評価される。
    /// 購読はずれモディファイアとインジケータだけ）
    @State private var commentPager = CommentPagerState()
    @State private var commentPagerWidth: CGFloat = 0
    @State private var commentPagerHeight: CGFloat = 0
    @State private var commentSwipeMoved = false
    @State private var commentSwipeEndedAt: Date?
    // ライブ中はコメント欄のスペースが「ライブ」になり、
    // 押すとコメントと同じパネルでチャットが開く
    @State private var showLiveChatSheet = false
    // 横全画面ではチャットアイコンで右側パネルを開く（公式方式）
    @State private var fullscreenChatOpen = false
    @State private var showSaveSheet = false
    @State private var downloadPlan: DownloadManager.Plan?
    @State private var preparingDownload = false
    @ObservedObject private var downloads = DownloadManager.shared
    // DeArrowストア全体を購読すると、関連動画など他動画の
    // エントリが1件届くたび動画ページ全体が再評価される。
    // カード側と同じく自動画の分だけ個別に待って @State に持つ
    @State private var dearrowTitle: String?

    private let api = InnerTubeData()
    private var current: VideoItem { detail ?? video }

    init(video: VideoItem, path: Binding<[Route]>) {
        self.video = video
        _path = path
        // キャッシュ済みなら初回描画から置き換えタイトルを出す
        _dearrowTitle = State(
            initialValue: DeArrowStore.shared.title(for: video.id))
    }

    var body: some View {
        // スクロール領域はプレーヤーの下だけに限定する。
        // 以前はScrollView自体が画面上端まで広がり、先頭にプレーヤー分の
        // 余白を置く形だったため、スクロールしたコンテンツがプレーヤーの
        // 裏を通ってステータスバー付近まで出てきていた。
        // プレーヤーはoverlayで重ねる（対象ビューより常に手前に描かれる。
        // ZStackの兄弟＋zIndexでは下ドラッグで滑り降りたプレーヤーの上に
        // UIKit層のScrollViewコンテンツが被って隠れることがあった）
        GeometryReader { geo in
            let playerHeight = geo.size.width * 9.0 / 16.0
            VStack(spacing: 0) {
                // プレーヤーの高さ分の余白（16:9）。この下だけがスクロール領域
                Color.clear
                    .frame(height: playerHeight)
                ScrollView {
                    // 関連動画を画面外分まで一斉生成しないようLazy化。
                    // LazyVStackの中にVStackで包むとその塊が1項目として
                    // 全件生成されるため、関連カードはここへ直接並べる
                    LazyVStack(alignment: .leading, spacing: 0) {
                        titleBlock
                        channelRow
                        actionRow
                        descriptionBlock
                        commentsBlock
                        if upNext.isEmpty, detailLoading {
                            // 動画一覧のスケルトン（大カードと同じ寸法で、
                            // 取得完了時のレイアウト跳ねを小さくする）
                            Color.clear.frame(height: 4)
                            ForEach(0..<3, id: \.self) { _ in
                                upNextSkeletonCard
                                    .padding(.top, 6)
                            }
                        } else if !upNext.isEmpty {
                            // ホームと同じ大カード（サムネイル全幅16:9）。
                            // カード全体へonTapGesture/contentShapeを付けると
                            // 中の「…」メニューやアバターが反応しなくなるため、
                            // 開く操作はVideoCardView側のサムネイル／情報行
                            // ボタンに任せ、ここでは外側に判定を足さない。
                            // サムネイル判定は表示枠（16:9）に一致済み
                            Color.clear.frame(height: 4)
                            ForEach(upNext) { next in
                                VideoCardView(video: next,
                                              onVideoTap: { session.open(next) },
                                              onLiveVideoTap: { session.open($0) }) { channelID in
                                    path.append(.channel(channelID))
                                }
                                .padding(.top, 6)
                            }
                        }
                    }
                    .padding(.bottom, 24)
                }
                .scrollContentBackground(.hidden)
                // 最小化ドラッグに連動して下部コンテンツがだんだん消える（公式方式。
                // 途中で一気に消えず、進行度いっぱいまで緩やかにフェード）。
                // 進行度はモディファイア側だけが購読し、ドラッグのたびに
                // 下部コンテンツ全体を再評価しない
                .modifier(PageTransitionFadeModifier(
                    transition: session.transition))
            }
            .frame(width: geo.size.width, height: geo.size.height)
            // コメント欄は公式同様、プレーヤーの下から出るパネル。
            // シートだとプレーヤーに被ってヘッダーが崩れることがあったため
            // 自前パネルにし、高さ変更は上のバーのドラッグだけに限定する。
            // 上端がプレーヤーの下端より上に行かないよう高さもそこで止める
            .overlay {
                if showCommentsSheet {
                    let defaultHeight = max(geo.size.height - playerHeight, 200)
                    CommentsSheetView(comments: comments,
                                      countText: current.commentCount.map {
                                          Format.compactCount($0)
                                      },
                                      createCommentParams: createCommentParams,
                                      videoID: current.id,
                                      continuation: commentsNextToken,
                                      initialContinuation: commentsToken,
                                      initialSortTokens: commentsSortTokens,
                                      onSeek: { session.player.seek(to: $0) },
                                      defaultHeight: defaultHeight,
                                      maxHeight: defaultHeight,
                                      onClose: {
                                          withAnimation(.easeInOut(duration: 0.25)) {
                                              showCommentsSheet = false
                                          }
                                      })
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    // 最小化ドラッグに連動してコンテンツと同じくフェードする。
                    // 残したままだとミニプレーヤー遷移中もコメントが残り、
                    // プレーヤーを隠してしまう
                    .modifier(PageTransitionFadeModifier(
                        transition: session.transition,
                        hitTestingOnlyAtRest: true))
                    // キーボードでパネル自体が持ち上がって下に背景が
                    // 見えないよう、キーボードのセーフエリアは無視する。
                    // 入力欄の持ち上げはパネル側でキーボード高さ分だけ行う
                    .ignoresSafeArea(.keyboard, edges: .bottom)
                    .transition(.move(edge: .bottom))
                }
            }
            // ライブチャットもコメントと同じく、プレーヤーの下から
            // 出るパネルで開く（「ライブ」のスペースを押した時だけ）
            .overlay {
                if showLiveChatSheet, let liveChatContinuation,
                   !liveChatIsReplay {
                    let panelHeight = max(geo.size.height - playerHeight, 200)
                    LiveChatView(
                        initialContinuation: liveChatContinuation,
                        topContinuation: liveChatTopContinuation,
                        allContinuation: liveChatAllContinuation,
                        startsWithTop: liveChatStartsWithTop,
                        initialSendParams: liveChatSendParams,
                        viewerCountText: current.viewCountText,
                        player: session.player,
                        defaultHeight: panelHeight,
                        maxHeight: panelHeight,
                        onHide: {
                            withAnimation(.easeInOut(duration: 0.25)) {
                                showLiveChatSheet = false
                            }
                        })
                    .frame(maxWidth: .infinity, maxHeight: .infinity,
                           alignment: .bottom)
                    .modifier(PageTransitionFadeModifier(
                        transition: session.transition,
                        hitTestingOnlyAtRest: true))
                    // コメントパネルと同じく、キーボードでパネル自体が
                    // 持ち上がらないようセーフエリアは無視する
                    .ignoresSafeArea(.keyboard, edges: .bottom)
                    .transition(.move(edge: .bottom))
                }
            }
            // チャットリプレイもコメント・ライブチャットと同じく、
            // プレーヤーの下から出るパネルで開く（リプレイの
            // カードを押した時だけ。上のバーのプルで下げて閉じられる）
            .overlay {
                if chatReplayShown, hasChatReplay,
                   let liveChatContinuation {
                    let panelHeight = max(geo.size.height - playerHeight, 200)
                    LiveChatView(
                        initialContinuation: liveChatContinuation,
                        isReplay: true,
                        player: session.player,
                        defaultHeight: panelHeight,
                        maxHeight: panelHeight,
                        onHide: {
                            withAnimation(.easeInOut(duration: 0.25)) {
                                chatReplayShown = false
                                commentPager.page = 0
                                commentPager.drag = 0
                            }
                        })
                    .id("replay-" + liveChatContinuation)
                    .frame(maxWidth: .infinity, maxHeight: .infinity,
                           alignment: .bottom)
                    .modifier(PageTransitionFadeModifier(
                        transition: session.transition,
                        hitTestingOnlyAtRest: true))
                    .ignoresSafeArea(.keyboard, edges: .bottom)
                    .transition(.move(edge: .bottom))
                }
            }
            .modifier(PageTransitionBackgroundModifier(
                transition: session.transition))
            .overlay(alignment: .top) {
                UnifiedPlayerView(
                    fullscreenTransition: session.fullscreenTransition,
                    geo: geo)
            }
            // 横全画面のライブチャット（公式同様、右上のチャット
            // アイコンで右側パネルを開閉する）
            .overlay(alignment: .trailing) {
                if session.isFullscreen, fullscreenChatOpen,
                   let liveChatContinuation {
                    LiveChatView(
                        initialContinuation: liveChatContinuation,
                        topContinuation: liveChatTopContinuation,
                        allContinuation: liveChatAllContinuation,
                        startsWithTop: liveChatStartsWithTop,
                        initialSendParams: liveChatSendParams,
                        viewerCountText: current.viewCountText,
                        isReplay: liveChatIsReplay,
                        player: session.player,
                        onHide: {
                            withAnimation(
                                .easeInOut(duration: 0.25)) {
                                fullscreenChatOpen = false
                            }
                        })
                        .frame(width: min(340, geo.size.width * 0.42))
                        .frame(maxHeight: .infinity)
                        .background(Color.black)
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
            .overlay(alignment: .topTrailing) {
                if session.isFullscreen, !fullscreenChatOpen,
                   liveChatContinuation != nil {
                    Button {
                        withAnimation(.easeInOut(duration: 0.25)) {
                            fullscreenChatOpen = true
                        }
                    } label: {
                        Image(systemName: "text.bubble")
                            .foregroundColor(.white)
                            .font(.title3)
                            .frame(width: 44, height: 44)
                            .ytFrostedCircle()
                            .contentShape(Circle())
                    }
                    .opacity(session.fullscreenControlsVisible
                             ? 1 : 0)
                    .allowsHitTesting(
                        session.fullscreenControlsVisible)
                    .animation(.easeInOut(duration: 0.15),
                               value: session
                                   .fullscreenControlsVisible)
                    // 歯車はセーフエリア無視の画面端基準のため、
                    // こちらも無視して歯車の左6ptに置く
                    // （歯車の円左端は右端から56pt）
                    .padding(.trailing, 62)
                    .padding(.top, 10)
                    .ignoresSafeArea(.container,
                                     edges: [.top, .trailing])
                }
            }
        }
        // 下端は画面いっぱいまで（タブバーを覆う）。上端はセーフエリア内。
        // キーボードも無視する。無視しないとGeometryReader自体が
        // キーボード分縮み、geoから計算するコメントパネル高さも
        // 一緒に縮んで、プレーヤーとの間に動画ページが透ける。
        // 入力欄の持ち上げはパネル側のキーボード高さ加算で行う
        .ignoresSafeArea(.container, edges: .bottom)
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .navigationBarHidden(true)
        .onAppear {
            // 関連一覧は保持分を先に出し、再取得で差し替えない
            if upNext.isEmpty, session.currentVideo?.id == video.id,
               !session.upNext.isEmpty {
                upNext = session.upNext
            }
            // 詳細保持分があれば復元する（10分以内の間引き用。
            // チャットトークンもここで戻る）
            if detail == nil,
               let snapshot = session.detailSnapshot,
               snapshot.videoID == video.id {
                detail = snapshot.detail
                channel = snapshot.channel
                comments = snapshot.comments
                if upNext.isEmpty {
                    upNext = snapshot.upNext
                }
                commentsNextToken = snapshot.commentsNextToken
                isSubscribed = snapshot.isSubscribed
                likeState = snapshot.likeState
                timedToken = snapshot.timedToken
                commentsToken = snapshot.commentsToken
                commentsSortTokens = snapshot.commentsSortTokens
                createCommentParams = snapshot.createCommentParams
                liveChatContinuation = snapshot.liveChatContinuation
                liveChatTopContinuation =
                    snapshot.liveChatTopContinuation
                liveChatAllContinuation =
                    snapshot.liveChatAllContinuation
                liveChatStartsWithTop = snapshot.liveChatStartsWithTop
                liveChatIsReplay = snapshot.liveChatIsReplay
                liveChatSendParams = snapshot.liveChatSendParams
                detailLoading = false
                commentsLoading = false
            }
            if current.isLive, liveChatContinuation == nil,
               !detailLoading {
                Task { await loadDetails() }
            }
        }
        .task {
            // 詳細・関連・コメント取得は再生解決と帯域を取り合うため、
            // 再生開始を優先して少し遅らせる（タイトル等はカードの
            // 情報で先に表示される）
            // 再生が実際に始まるまで（最大2秒）詳細取得を待たせ、
            // 候補解決・初回セグメントと帯域を取り合わない。
            // 準備完了（isLoading解除）時点では初回セグメント取得の
            // 最中なので、そこで始めると競合して開始が遅れる
            for _ in 0..<20 {
                if session.player.playbackStarted
                    || session.player.errorMessage != nil { break }
                try? await Task.sleep(nanoseconds: 100_000_000)
                guard !Task.isCancelled else { return }
            }
            guard !Task.isCancelled else { return }
            // ミニ拡大遷移中は状態更新でアニメーションが
            // 中断されやすいため、詳細反映を少し遅らせる
            try? await Task.sleep(nanoseconds: 450_000_000)
            guard !Task.isCancelled else { return }
            await loadDetails()
        }
        .task(id: video.id) {
            // 自動画のDeArrowタイトルだけ個別に待つ（ストア全体の
            // 購読をやめた代わり。詳細取得の遅延とは独立に進める）
            dearrowTitle = DeArrowStore.shared.title(for: video.id)
            if await DeArrowStore.shared.entry(for: video.id) != nil,
               !Task.isCancelled {
                dearrowTitle = DeArrowStore.shared.title(for: video.id)
            }
        }
        .onReceive(session.player.$ended) { ended in
            // 自動再生：終了後少し待って次の動画へ（公式方式）
            guard ended, Settings.autoplayNext,
                  session.player.currentVideoID == video.id,
                  let next = upNext.first else { return }
            Task {
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                guard session.player.ended,
                      session.player.currentVideoID == video.id,
                      Settings.autoplayNext else { return }
                session.open(next)
            }
        }
        .onChange(of: session.danmakuOn) { _, on in
            Settings.danmakuEnabled = on
            if on {
                Task {
                    await session.danmaku.load(
                        videoID: video.id,
                        timedToken: timedToken,
                        fallbackToken: commentsToken,
                        liveChatContinuation: liveChatContinuation,
                        isReplay: liveChatIsReplay,
                        player: session.player)
                }
            } else {
                session.danmaku.stop()
            }
        }
        .sheet(isPresented: $showSaveSheet) {
            SaveToPlaylistSheet(video: current)
                .ytSheetBackground()
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .alert("YTLite", isPresented: Binding(
            get: { alertMessage != nil },
            set: { if !$0 { alertMessage = nil } }
        )) {
            Button("OK", role: .cancel) { alertMessage = nil }
        } message: {
            Text(alertMessage ?? "")
        }
        .confirmationDialog(LK("オフラインに保存"), isPresented: Binding(
            get: { downloadPlan != nil },
            set: { if !$0 { downloadPlan = nil } }
        ), titleVisibility: .visible) {
            Button(L("ダウンロード")) {
                let plan = downloadPlan
                let target = current
                downloadPlan = nil
                Task {
                    await downloads.download(video: target, plan: plan)
                    alertMessage = downloads.lastError
                        ?? (downloads.isDownloaded(target.id)
                            ? L("オフラインに保存しました。") : nil)
                }
            }
            .disabled(!(downloadPlan?.hasEnoughSpace ?? true))
            Button(L("キャンセル"), role: .cancel) { downloadPlan = nil }
        } message: {
            Text(downloadPlan?.summary ?? "")
        }
    }

    // MARK: - 各ブロック

    private var titleBlock: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(dearrowTitle ?? current.title)
                .font(.headline)
                .foregroundColor(YTColor.primaryText)
                .lineLimit(1)
                .truncationMode(.tail)
            HStack(spacing: 4) {
                Text(metaLine)
                    .font(.caption)
                    .foregroundColor(YTColor.secondaryText)
                    .lineLimit(1)
                if !current.descriptionText.isEmpty {
                    Text(verbatim: L("…続きを読む"))
                        .font(.caption.bold())
                        .foregroundColor(YTColor.primaryText)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .onTapGesture {
                withAnimation { showDescription.toggle() }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.top, 10)
    }

    private var metaLine: String {
        var parts: [String] = []
        if let views = Format.viewCountDisplay(text: current.viewCountText, value: current.viewCount) { parts.append(views) }
        if let age = Format.normalizePublishedText(current.publishedText) ?? Format.relativeTime(current.publishedAt) { parts.append(age) }
        return parts.joined(separator: " • ")
    }

    private var channelRow: some View {
        HStack(spacing: 10) {
            Button {
                // ライブ中は公式同様そのままライブへ切り替える
                if let live = LiveChannelStore.shared
                    .liveVideos[current.channelID],
                   live.id != current.id {
                    session.open(live)
                } else if ITParse.isValidChannelID(
                    current.channelID) {
                    path.append(.channel(current.channelID))
                }
            } label: {
                HStack(spacing: 10) {
                    AvatarView(url: channel?.avatarURL ?? current.channelAvatarURL,
                               size: 36,
                               isLive: current.isLive,
                               channelID: current.channelID)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(current.channelTitle)
                            .font(.subheadline.bold())
                            .foregroundColor(YTColor.primaryText)
                            .lineLimit(1)
                        if let subs = Format.normalizeCountText(channel?.subscriberText) {
                            Text(subs)
                                .font(.caption2)
                                .foregroundColor(YTColor.secondaryText)
                        }
                    }
                }
            }
            .buttonStyle(.plain)

            Spacer()

            SubscribeButton(isSubscribed: isSubscribed, isBusy: actionBusy) {
                Task { await toggleSubscribe() }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private var actionRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                // いいね/低評価は公式と同じ連結ピル
                HStack(spacing: 0) {
                    Button {
                        Task { await toggleLike(1) }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: likeState == 1
                                  ? "hand.thumbsup.fill" : "hand.thumbsup")
                            Text(Format.normalizeCountText(current.likeCountText)
                                 ?? current.likeCount.map { Format.compactCount($0) }
                                 ?? L("いいね"))
                                .font(.footnote.bold())
                        }
                        .foregroundColor(YTColor.primaryText)
                        .padding(.leading, 14)
                        .padding(.trailing, 10)
                        .padding(.vertical, 8)
                    }
                    Rectangle()
                        .fill(Color(white: 0.35))
                        .frame(width: 1, height: 18)
                    Button {
                        Task { await toggleLike(2) }
                    } label: {
                        Image(systemName: likeState == 2
                              ? "hand.thumbsdown.fill" : "hand.thumbsdown")
                            .foregroundColor(YTColor.primaryText)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                    }
                }
                .background(YTColor.surface)
                .cornerRadius(18)

                // ライブチャットはアクション行には無く、コメント欄の
                // スペースが「ライブ」になってそこから開く（commentsBlock）
                if let url = URL(string: "https://www.youtube.com/watch?v=\(current.id)") {
                    ShareLink(item: url) {
                        pillLabel(icon: "arrowshape.turn.up.right", label: L("共有"))
                    }
                }
                Button {
                    if requireLogin() { showSaveSheet = true }
                } label: {
                    pillLabel(icon: "bookmark", label: L("保存"))
                }
                Button {
                    // 開始前に容量・画質を確認表示する。候補は確認用に
                    // 先に取得し、実行時もそのまま使う
                    if downloads.isDownloaded(current.id) {
                        alertMessage = L("オフラインに保存済みです。")
                    } else if !preparingDownload,
                              !downloads.downloadingIDs.contains(current.id) {
                        preparingDownload = true
                        let target = current
                        Task {
                            let plan = await downloads.prepare(video: target)
                            preparingDownload = false
                            if let plan {
                                downloadPlan = plan
                            } else {
                                alertMessage = downloads.lastError
                            }
                        }
                    }
                } label: {
                    pillLabel(
                        icon: downloads.isDownloaded(current.id)
                            ? "checkmark.circle.fill" : "arrow.down.to.line",
                        label: preparingDownload ? L("確認中…")
                            : downloads.downloadingIDs.contains(current.id)
                            ? L("保存中…") : L("オフライン"))
                }
            }
            .padding(.horizontal, 12)
        }
        .padding(.bottom, 6)
    }

    private func pillLabel(icon: String, label: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
            Text(label).font(.footnote.bold())
        }
        .foregroundColor(YTColor.primaryText)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(YTColor.surface)
        .cornerRadius(18)
    }

    @ViewBuilder
    private var descriptionBlock: some View {
        if showDescription && !current.descriptionText.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text(current.title)
                    .font(.subheadline.bold())
                    .foregroundColor(YTColor.primaryText)
                Text(metaLine)
                    .font(.caption)
                    .foregroundColor(YTColor.secondaryText)
                // SwiftUI TextのtextSelectionはiOSでは
                // 全文コピーのみで範囲選択できないため、
                // 概要欄は常にUITextView方式で出す
                // （外部リンクの角丸チップも兼ねる）
                DescriptionTextView(
                    text: current.descriptionText,
                    mentions:
                        current.descriptionMentions ?? [],
                    onSeek: {
                        session.player.seek(to: $0)
                    },
                    onChannelTap:
                        handleDescriptionChannelTap)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(YTColor.surfaceDim)
            .cornerRadius(12)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
    }

    /// 概要欄メンションのタップ。@handle形式は
    /// IDへ解決してから遷移する
    private func handleDescriptionChannelTap(
        _ target: String) {
        if target.hasPrefix("@") {
            Task {
                if let id = await api
                    .resolveChannelHandle(target) {
                    path.append(.channel(id))
                }
            }
        } else {
            path.append(.channel(target))
        }
    }

    /// 配信終了後でチャットリプレイが使えるか
    private var hasChatReplay: Bool {
        liveChatIsReplay && liveChatContinuation != nil
    }

    private func showChatReplay() {
        withAnimation(.easeInOut(duration: 0.25)) {
            chatReplayShown = true
            commentPager.drag = 0
        }
    }

    /// チャットリプレイ側のカード。コメントプレビューと
    /// 同じ寸法・見た目で、押すとリプレイが開く
    private var chatReplayCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(verbatim: L("チャットのリプレイ"))
                    .font(.subheadline.bold())
                    .foregroundColor(YTColor.primaryText)
                Spacer()
            }
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "bubble.left.and.bubble.right")
                    .font(.title3)
                    .foregroundColor(YTColor.primaryText)
                    .frame(width: 24, height: 24)
                Text(verbatim: L("この動画のライブ配信時のコメントを見る。"))
                    .font(.footnote)
                    .foregroundColor(YTColor.secondaryText)
                    .lineLimit(2)
                    .padding(.top, 3)
                Spacer(minLength: 0)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(YTColor.surfaceDim)
        .cornerRadius(12)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        // コメントプレビューと高さを揃える（実測値）。
        // 上端もコメント側と揃える
        .frame(height: commentPagerHeight > 0
               ? commentPagerHeight : nil, alignment: .top)
        .contentShape(Rectangle())
        .onTapGesture {
            // スライド直後のタップ判定で開かないように
            if let endedAt = commentSwipeEndedAt,
               Date().timeIntervalSince(endedAt) < 0.35 {
                return
            }
            showChatReplay()
        }
    }

    /// 公式同様、配信終了後はコメントプレビューと
    /// 「チャットのリプレイ」のカードが横並びになっていて、
    /// カード全体を横スライドして切り替える。
    /// 右上の丸印インジケータは固定表示
    @ViewBuilder
    private func commentSwipeContainer<Content: View>(
        @ViewBuilder content: () -> Content) -> some View {
        if hasChatReplay {
            let width = commentPagerWidth > 0
                ? commentPagerWidth : UIScreen.main.bounds.width
            // 横ずれは専用モディファイアだけが購読する。
            // ここでdragを読むとドラッグのたびに動画ページ
            // 全体が再評価されてしまう
            ZStack(alignment: .topLeading) {
                content()
                    .background {
                        GeometryReader { geo in
                            Color.clear
                                .onAppear {
                                    commentPagerHeight = geo.size.height
                                }
                                .onChange(of: geo.size.height) {
                                    _, newHeight in
                                    commentPagerHeight = newHeight
                                }
                        }
                    }
                    .modifier(CommentPagerOffsetModifier(
                        pager: commentPager, width: width,
                        isReplayCard: false))
                chatReplayCard
                    .modifier(CommentPagerOffsetModifier(
                        pager: commentPager, width: width,
                        isReplayCard: true))
            }
            .clipped()
            .overlay(alignment: .topTrailing) {
                CommentPagerIndicator(pager: commentPager)
                    .padding(.top, 24)
                    .padding(.trailing, 24)
            }
            .background {
                GeometryReader { geo in
                    Color.clear
                        .onAppear {
                            commentPagerWidth = geo.size.width
                        }
                        .onChange(of: geo.size.width) { _, newWidth in
                            commentPagerWidth = newWidth
                        }
                }
            }
            .gesture(
                DragGesture(minimumDistance: 14)
                    .onChanged { value in
                        // 縦スクロールを邪魔しないよう横優位の時だけ追従
                        guard abs(value.translation.width)
                                > abs(value.translation.height) else {
                            return
                        }
                        commentSwipeMoved = true
                        // 端のページでは外側へ引けないようにする
                        if commentPager.page == 0 {
                            commentPager.drag = min(
                                0, max(-width, value.translation.width))
                        } else {
                            commentPager.drag = max(
                                0, min(width, value.translation.width))
                        }
                    }
                    .onEnded { value in
                        if commentSwipeMoved {
                            commentSwipeEndedAt = Date()
                        }
                        commentSwipeMoved = false
                        let threshold = width * 0.25
                        let predicted = value.predictedEndTranslation.width
                        var target = commentPager.page
                        if commentPager.page == 0,
                           value.translation.width < -threshold
                            || predicted < -width * 0.5 {
                            target = 1
                        } else if commentPager.page == 1,
                                  value.translation.width > threshold
                                    || predicted > width * 0.5 {
                            target = 0
                        }
                        withAnimation(.easeInOut(duration: 0.25)) {
                            commentPager.page = target
                            commentPager.drag = 0
                        }
                    })
        } else {
            content()
        }
    }

    @ViewBuilder
    private var commentsBlock: some View {
        if !liveChatIsReplay,
           current.isLive
            || (liveChatContinuation != nil
                && comments.isEmpty && !commentsLoading) {
            // ライブ中はコメント専用スペースが「ライブ」になり、
            // 押すとコメントと同じパネルでチャットが開く。
            // 開くまではチャットの取得もしない。
            // 高さはコメントプレビューに合わせて少し詰める
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text(verbatim: L("ライブ"))
                        .font(.subheadline.bold())
                        .foregroundColor(YTColor.primaryText)
                    Spacer()
                    if liveChatContinuation == nil {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.caption)
                            .foregroundColor(YTColor.secondaryText)
                    }
                }
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "text.bubble")
                        .font(.footnote)
                        .foregroundColor(YTColor.secondaryText)
                        .frame(width: 24, height: 24)
                        .background(YTColor.surface)
                        .clipShape(Circle())
                    Text(verbatim: L("ライブチャット"))
                        .font(.footnote)
                        .foregroundColor(YTColor.secondaryText)
                        .lineLimit(2)
                        .padding(.top, 3)
                    Spacer(minLength: 0)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(YTColor.surfaceDim)
            .cornerRadius(12)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
            .onTapGesture {
                // continuation未取得で開いた扱いにすると、
                // 後から取得完了した時に突然パネルが出る
                guard liveChatContinuation != nil else {
                    // 未取得なら取り直す
                    Task { await loadDetails() }
                    return
                }
                withAnimation(.easeInOut(duration: 0.25)) {
                    showLiveChatSheet = true
                }
            }
        } else if comments.isEmpty, commentsLoading {
            commentSwipeContainer {
                // 見出しはそのまま出し、取得中のプレビュー1件分だけ
                // スケルトンにする（CommentRowView previewと同じ寸法で、
                // 取得完了時のレイアウト跳ねを小さくする）
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        Text(verbatim: L("コメント"))
                            .font(.subheadline.bold())
                            .foregroundColor(YTColor.primaryText)
                        if let count = current.commentCount {
                            Text(Format.compactCount(count))
                                .font(.caption)
                                .foregroundColor(YTColor.secondaryText)
                        }
                        Spacer()
                        // リプレイがある時は右上の丸印インジケータに置き換わる
                        if !hasChatReplay {
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.caption)
                                .foregroundColor(YTColor.secondaryText)
                        }
                    }
                    // プレビューはアイコン＋本文2行（名前・時刻無し）
                    HStack(alignment: .top, spacing: 10) {
                        Circle()
                            .fill(YTColor.placeholder)
                            .frame(width: 24, height: 24)
                        VStack(alignment: .leading, spacing: 6) {
                            RoundedRectangle(cornerRadius: 4)
                                .fill(YTColor.placeholder)
                                .frame(height: 16)
                            RoundedRectangle(cornerRadius: 4)
                                .fill(YTColor.placeholder)
                                .frame(width: 180, height: 16)
                        }
                        .padding(.top, 1)
                        Spacer(minLength: 0)
                    }
                }
                .padding(12)
                .background(YTColor.surfaceDim)
                .cornerRadius(12)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
            }
        } else if !comments.isEmpty {
            commentSwipeContainer {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        Text(verbatim: L("コメント"))
                            .font(.subheadline.bold())
                            .foregroundColor(YTColor.primaryText)
                        if let count = current.commentCount {
                            Text(Format.compactCount(count))
                                .font(.caption)
                                .foregroundColor(YTColor.secondaryText)
                        }
                        Spacer()
                        // リプレイがある時は右上の丸印インジケータに置き換わる
                        if !hasChatReplay {
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.caption)
                                .foregroundColor(YTColor.secondaryText)
                        }
                    }
                    // 公式はプレビュー1件＋タップでシート。
                    // 取得済みの中に固定／投稿主コメントがあれば
                    // それをプレビューにも出す
                    CommentRowView(
                        comment: comments.pinnedThenCreatorFirst[0],
                        preview: true)
                }
                .padding(12)
                .background(YTColor.surfaceDim)
                .cornerRadius(12)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .contentShape(Rectangle())
                .onTapGesture {
                    // スライド直後のタップ判定でシートが開かないように
                    if let endedAt = commentSwipeEndedAt,
                       Date().timeIntervalSince(endedAt) < 0.35 {
                        return
                    }
                    if commentPager.drag != 0 {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            commentPager.drag = 0
                        }
                        return
                    }
                    withAnimation(.easeInOut(duration: 0.25)) {
                        showCommentsSheet = true
                    }
                }
            }
        } else if hasChatReplay {
            // コメントが無い終了済みライブはリプレイ入口だけ出す
            HStack(spacing: 8) {
                Image(systemName: "text.bubble")
                Text(verbatim: L("チャットのリプレイ"))
                    .font(.subheadline.bold())
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundColor(YTColor.secondaryText)
            }
            .foregroundColor(YTColor.primaryText)
            .padding(12)
            .background(YTColor.surfaceDim)
            .cornerRadius(12)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
            .onTapGesture { showChatReplay() }
        }
    }

    /// 関連動画の読み込み中スケルトン1件分（大カードと同じ寸法）
    private var upNextSkeletonCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            Rectangle()
                .fill(YTColor.placeholder)
                .aspectRatio(16.0 / 9.0, contentMode: .fit)
            HStack(alignment: .top, spacing: 12) {
                Circle()
                    .fill(YTColor.placeholder)
                    .frame(width: 36, height: 36)
                VStack(alignment: .leading, spacing: 6) {
                    RoundedRectangle(cornerRadius: 4)
                        .fill(YTColor.placeholder)
                        .frame(height: 14)
                    RoundedRectangle(cornerRadius: 4)
                        .fill(YTColor.placeholder)
                        .frame(width: 120, height: 11)
                }
                .padding(.top, 2)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
        }
    }

    // MARK: - 操作

    private func requireLogin() -> Bool {
        if Settings.isLoggedIn { return true }
        alertMessage = L("この操作にはログインが必要です。マイページからログインしてください。")
        return false
    }

    private func toggleLike(_ target: Int) async {
        guard requireLogin(), !actionBusy else { return }
        actionBusy = true
        let newState = (likeState == target) ? 0 : target
        let action: InnerTubeData.RateAction =
            newState == 0 ? .remove : (newState == 1 ? .like : .dislike)
        if await api.rate(videoID: current.id, action: action) {
            likeState = newState
        } else {
            alertMessage = L("操作に失敗しました。ログイン状態を確認してください。")
        }
        actionBusy = false
    }

    private func toggleSubscribe() async {
        guard requireLogin(), !actionBusy else { return }
        guard !current.channelID.isEmpty else { return }
        actionBusy = true
        subscribeTouched = true
        let target = !isSubscribed
        if await api.setSubscribed(channelID: current.channelID, subscribed: target) {
            isSubscribed = target
        } else {
            alertMessage = L("操作に失敗しました。ログイン状態を確認してください。")
        }
        actionBusy = false
    }


    // MARK: - 読み込み

    private func loadDetails() async {
        await loadDetails(retry: 0)
    }

    private func loadDetails(retry: Int) async {
        // 同じ動画の詳細を10分以内に取得済みで保持分を
        // 復元できている場合は取得を省く（通信と差し替え削減）
        if retry == 0, detail != nil, !upNext.isEmpty,
           let snapshot = session.detailSnapshot,
           snapshot.videoID == video.id,
           Date().timeIntervalSince(snapshot.fetchedAt) < 600 {
            detailLoading = false
            commentsLoading = false
            return
        }
        if retry == 0 {
            guard !loadDetailsRunning else { return }
            loadDetailsRunning = true
        }
        defer {
            if retry == 0 { loadDetailsRunning = false }
        }
        guard let page = try? await api.watch(videoID: video.id) else {
            // 失敗時も読み込み中表示を残さない
            detailLoading = false
            commentsLoading = false
            return
        }
        if let fetched = page.video {
            var merged = fetched
            if merged.thumbnailURL == nil { merged.thumbnailURL = video.thumbnailURL }
            if merged.channelAvatarURL == nil { merged.channelAvatarURL = video.channelAvatarURL }
            if merged.channelID.isEmpty { merged.channelID = video.channelID }
            if merged.channelTitle.isEmpty { merged.channelTitle = video.channelTitle }
            if merged.title.isEmpty { merged.title = video.title }
            // watch応答のVideoItemはisLive未設定（常にfalse）のため、
            // フィード側の判定と、リプレイでないチャットトークンの
            // 有無で引き継ぐ。これが無いとdetail差し替え後に
            // current.isLiveがfalseへ落ち、コメント取得が終わって
            // 空と分かるまでライブカードが出なかった
            merged.isLive = video.isLive
                || (page.liveChatContinuation != nil
                    && !page.liveChatIsReplay)
            detail = merged
            // ミニプレーヤーの表示も最新化
            if session.currentVideo?.id == video.id {
                session.currentVideo = merged
            }
        }
        if let fetchedChannel = page.channel {
            channel = fetchedChannel
        }
        // 関連一覧は一度出したら保持し、再取得で差し替えない
        // （並びの変化より位置が跳ぶ害の方が大きい）
        if upNext.isEmpty {
            upNext = page.upNext
        }
        AvatarStore.shared.seedFromVideos(page.upNext)
        if let fetchedChannel = page.channel {
            AvatarStore.shared.seedFromChannels([fetchedChannel])
        }
        detailLoading = false
        // 横全画面の上プル「その他の動画」欄用にセッションへ渡す
        if session.currentVideo?.id == video.id,
           session.upNext.isEmpty {
            session.upNext = page.upNext
        }
        // チャプター（概要欄タイムスタンプ）
        let description = page.video?.descriptionText ?? video.descriptionText
        if session.player.currentVideoID == video.id {
            session.player.chapters = Chapter.parse(from: description)
        }
        isSubscribed = page.isSubscribed
        // 動画ページ応答の登録状態は、取得経路や
        // 応答形状によって登録済みでも false になることがある。
        // 登録チャンネル一覧に含まれていれば登録済みとして上書きする
        // （一覧で見つからない場合は、一覧が途中で切れている
        // 可能性があるため現在の表示を覆さない）
        let subscribedChannelID = current.channelID
        if Settings.isLoggedIn, !page.isSubscribed,
           !subscribedChannelID.isEmpty, !subscribeTouched {
            Task {
                if let state = await api.subscriptionState(
                    channelID: subscribedChannelID),
                   state, !subscribeTouched,
                   current.channelID == subscribedChannelID {
                    isSubscribed = true
                }
            }
        }
        likeState = page.likeState
        commentsToken = page.commentsContinuation
        commentsSortTokens = page.commentsSortTokens
        timedToken = page.commentsTimedContinuation
        createCommentParams = page.createCommentParams
        // 応答にチャット情報が無い回でも、取得済みなら消さない
        if page.liveChatContinuation != nil {
            liveChatContinuation = page.liveChatContinuation
            liveChatTopContinuation = page.liveChatTopContinuation
            liveChatAllContinuation = page.liveChatAllContinuation
            liveChatStartsWithTop = page.liveChatStartsWithTop
            liveChatIsReplay = page.liveChatIsReplay
            if page.liveChatSendParams != nil {
                liveChatSendParams = page.liveChatSendParams
            }
        }
        // ライブなのにチャット情報が無い応答は、少し待って
        // 取り直す（最大3回）
        if current.isLive, liveChatContinuation == nil, retry < 3 {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            await loadDetails(retry: retry + 1)
            return
        }
        chatReplayShown = false
        commentPager.page = 0
        commentPager.drag = 0
        // コメント取得と弾幕取得は並行（直列だと弾幕開始が遅れる）
        let danmakuTask: Task<Void, Never>? = session.danmakuOn
            ? Task {
                await session.danmaku.load(
                    videoID: video.id,
                    timedToken: timedToken,
                    fallbackToken: commentsToken,
                    liveChatContinuation: liveChatContinuation,
                    isReplay: liveChatIsReplay,
                    player: session.player)
            }
            : nil
        if let token = page.commentsContinuation,
           let fetched = try? await api.commentsPage(continuation: token) {
            comments = fetched.comments
            commentsNextToken = fetched.continuation
            commentsSortTokens = fetched.sortTokens
                ?? commentsSortTokens
            if let count = fetched.commentCount {
                detail?.commentCount = count
            }
        }
        commentsLoading = false
        session.detailSnapshot = VideoDetailSnapshot(
            videoID: video.id, fetchedAt: Date(),
            detail: detail, channel: channel,
            comments: comments, upNext: upNext,
            commentsNextToken: commentsNextToken,
            isSubscribed: isSubscribed, likeState: likeState,
            timedToken: timedToken, commentsToken: commentsToken,
            commentsSortTokens: commentsSortTokens,
            createCommentParams: createCommentParams,
            liveChatContinuation: liveChatContinuation,
            liveChatTopContinuation: liveChatTopContinuation,
            liveChatAllContinuation: liveChatAllContinuation,
            liveChatStartsWithTop: liveChatStartsWithTop,
            liveChatIsReplay: liveChatIsReplay,
            liveChatSendParams: liveChatSendParams)
        await danmakuTask?.value
    }
}

/// 最小化ドラッグに連動する下部コンテンツのフェード＋下降。
/// 進行度（PageTransitionState）はこのモディファイアだけが購読し、
/// 指追従ドラッグのたびに動画ページ全体（タイトル・関連動画一覧
/// など）を再評価しないための切り分け。見た目の式は従来通り
private struct PageTransitionFadeModifier: ViewModifier {
    @ObservedObject private var drag: PageDragProgressState
    @ObservedObject private var flags: PageTransitionFlagsState
    /// コメントパネル用：ドラッグ中はタッチを受け付けない
    var hitTestingOnlyAtRest = false

    init(transition: PageTransitionState,
         hitTestingOnlyAtRest: Bool = false) {
        _drag = ObservedObject(wrappedValue: transition.drag)
        _flags = ObservedObject(wrappedValue: transition.flags)
        self.hitTestingOnlyAtRest = hitTestingOnlyAtRest
    }

    func body(content: Content) -> some View {
        // 完全透明の間は描画自体を止める（遷移の重さ対策）。
        // ミニからの拡大中は進行度が開始時点で0になるため、
        // 後半まで復帰を遅らせるフラグでも止める
        if drag.value >= 0.25
            || flags.openProgress == 0
            || flags.lowerContentDeferred {
            Color.clear
        } else {
        content
            .opacity((1.0 - min(drag.value * 4.0, 1.0))
                     * Double(flags.openProgress))
            .offset(y: drag.value * 60)
            .allowsHitTesting(!hitTestingOnlyAtRest
                              || drag.value == 0)
        }
    }
}

/// 最小化ドラッグに連動する動画ページ背景のフェード（同上）
private struct PageTransitionBackgroundModifier: ViewModifier {
    @ObservedObject private var drag: PageDragProgressState

    init(transition: PageTransitionState) {
        _drag = ObservedObject(wrappedValue: transition.drag)
    }

    func body(content: Content) -> some View {
        content.background(YTColor.background.opacity(
            1.0 - min(drag.value * 3.0, 1.0)))
    }
}

/// タイムスタンプ（12:34 / 1:02:03）とURLをリンク色にして
/// タップ可能にするテキスト。タイムスタンプはシーク、URLは
/// ブラウザで開く。概要欄の外部リンク（X等）は公式風に
/// アイコン付きチップで表示する
struct LinkedTextView: View {
    let text: String
    /// 概要欄のリンク区間（チャンネル・外部。コメント等では空）
    var mentions: [DescriptionMention] = []
    var onSeek: ((Double) -> Void)? = nil
    var onChannelTap: ((String) -> Void)? = nil

    /// リンク化結果は本文ごとに保持する。コメントパネルの
    /// リサイズやスクロールで同じ行が再評価されるたびに
    /// 正規表現を2本生成して全文走査していたCPU処理を無くす
    @MainActor private static var attributedCache:
        [String: AttributedString] = [:]
    private static let urlRegex = try? NSRegularExpression(
        pattern: "https?://[^\\s]+|www\\.[^\\s]+")
    private static let timeRegex = try? NSRegularExpression(
        pattern: "(?<![0-9:])(?:[0-9]{1,2}:)?[0-9]{1,2}:[0-5][0-9](?![0-9:])")

    /// 本文にタイムスタンプ（0:12 / 1:23:45等）が含まれるか。
    /// 秒は2桁必須のため16:9等の比率は拾わない。URL内の
    /// 時刻っぽい並びも対象外にする
    static func hasTimestamp(_ text: String) -> Bool {
        guard let regex = timeRegex else { return false }
        var stripped = text
        if let urlRegex {
            stripped = urlRegex.stringByReplacingMatches(
                in: stripped,
                range: NSRange(location: 0,
                               length: (stripped as NSString).length),
                withTemplate: " ")
        }
        return regex.firstMatch(
            in: stripped,
            range: NSRange(location: 0,
                           length: (stripped as NSString).length)) != nil
    }

    var body: some View {
        Text(attributed)
            .environment(\.openURL, OpenURLAction { url in
                if url.scheme == "ytlite-seek",
                   let seconds = Double(url.host ?? "") {
                    onSeek?(seconds)
                    return .handled
                }
                // チャンネルIDは大文字小文字を区別するため
                // host（小文字化される）でなくpathに入れる
                if url.scheme == "ytlite-channel" {
                    let channelID = String(
                        url.path.dropFirst())
                    if !channelID.isEmpty {
                        onChannelTap?(channelID)
                    }
                    return .handled
                }
                return .systemAction
            })
    }

    private var attributed: AttributedString {
        Self.attributed(text, mentions: mentions)
    }

    /// リンク区間1件（概要欄専用表示と共有する）
    struct LinkRange {
        var range: NSRange
        var url: URL
        var mention: DescriptionMention?
    }

    /// 本文中のリンク区間を位置順に返す。概要欄リンク
    /// 区間（メンション・外部）を先に確定し、重なる
    /// URL／タイムスタンプ判定は除外する
    static func linkRanges(
        _ text: String,
        mentions: [DescriptionMention] = []
    ) -> [LinkRange] {
        let ns = text as NSString
        // URLを先に拾い、その範囲内のタイムスタンプは対象外にする
        var links: [LinkRange] = []
        // 概要欄リンク区間を先に確定し、重なる
        // URL／タイムスタンプ判定は後段で除外する
        for mention in mentions {
            guard let range = mentionRange(
                      mention, in: ns),
                  !links.contains(where: {
                      NSIntersectionRange($0.range, range)
                          .length > 0
                  })
            else { continue }
            let url: URL?
            if let external = mention.externalURL {
                url = URL(string: external)
            } else if !mention.channelID.isEmpty {
                url = URL(string: "ytlite-channel:///"
                          + mention.channelID)
            } else {
                url = nil
            }
            guard let url else { continue }
            links.append(LinkRange(
                range: range, url: url,
                mention: mention))
        }
        if let regex = urlRegex {
            for match in regex.matches(
                in: text, range: NSRange(location: 0, length: ns.length)) {
                var raw = ns.substring(with: match.range)
                // 文末の句読点・括弧はURLに含めない
                while let last = raw.last,
                      "。、）)】」".contains(last) {
                    raw.removeLast()
                }
                let href = raw.hasPrefix("www.") ? "https://\(raw)" : raw
                if links.contains(where: {
                    NSIntersectionRange($0.range, match.range)
                        .length > 0
                }) { continue }
                if let url = URL(string: href) {
                    links.append(LinkRange(
                        range: NSRange(
                            location: match.range.location,
                            length:
                                (raw as NSString).length),
                        url: url, mention: nil))
                }
            }
        }
        if let regex = timeRegex {
            for match in regex.matches(
                in: text, range: NSRange(location: 0, length: ns.length)) {
                if links.contains(where: {
                    NSIntersectionRange($0.range, match.range).length > 0
                }) { continue }
                let raw = ns.substring(with: match.range)
                let parts = raw.split(separator: ":").compactMap { Int($0) }
                guard parts.count == 2 || parts.count == 3 else { continue }
                let seconds = parts.reduce(0) { $0 * 60 + $1 }
                if let url = URL(string: "ytlite-seek://\(seconds)") {
                    links.append(LinkRange(
                        range: match.range, url: url,
                        mention: nil))
                }
            }
        }
        links.sort { $0.range.location < $1.range.location }
        return links
    }

    @MainActor static func attributed(
        _ text: String,
        mentions: [DescriptionMention] = []
    ) -> AttributedString {
        // メンション有無で結果が変わるためキーに含める
        let cacheKey = mentions.isEmpty ? text
            : text + "\u{1}" + mentions.map {
                "\($0.location):\($0.channelID)"
                    + ":\($0.externalURL ?? "")"
                    + ":\($0.iconURL?.absoluteString ?? "")"
            }.joined(separator: ",")
        if let cached = attributedCache[cacheKey] {
            return cached
        }
        var result = AttributedString()
        let ns = text as NSString
        let links = linkRanges(text, mentions: mentions)
        var cursor = 0
        for link in links {
            if link.range.location > cursor {
                let plain = ns.substring(with: NSRange(
                    location: cursor,
                    length: link.range.location - cursor))
                result += AttributedString(plain)
            }
            let original = ns.substring(with: link.range)
            var segment: AttributedString
            if let mention = link.mention,
               mention.externalURL != nil {
                // 公式の外部リンクチップ風に、背景ピル＋
                // プラットフォーム文字アイコンで表示する
                // （AttributedStringでは角丸にできないため
                // 背景色＋前後空白で近づける）
                let label = original.trimmingCharacters(
                    in: .whitespacesAndNewlines)
                segment = AttributedString(
                    " \(platformIcon(for: link.url)) "
                        + label + " ")
                segment.link = link.url
                segment.foregroundColor = YTColor.primaryText
                segment.backgroundColor = YTColor.primaryText.opacity(0.12)
                segment.font = .footnote.weight(.semibold)
            } else {
                segment = AttributedString(original)
                segment.link = link.url
                segment.foregroundColor = YTColor.blue
            }
            result += segment
            cursor = link.range.location + link.range.length
        }
        if cursor < ns.length {
            result += AttributedString(ns.substring(from: cursor))
        }
        if attributedCache.count > 800 {
            attributedCache.removeAll()
        }
        attributedCache[cacheKey] = result
        return result
    }

    /// 外部リンクのプラットフォーム文字アイコン。
    /// アイコン画像が取れない時の代用として
    /// ドメイン判定の文字で表示する
    static func platformIcon(
        for url: URL) -> String {
        let host = url.host?.lowercased() ?? ""
        func matches(_ domains: [String]) -> Bool {
            domains.contains {
                host == $0 || host.hasSuffix("." + $0)
            }
        }
        if matches(["x.com", "twitter.com"]) {
            return "𝕏"
        }
        if matches(["instagram.com"]) { return "◎" }
        if matches(["tiktok.com"]) { return "♪" }
        if matches(["twitch.tv"]) { return "▣" }
        if matches(["github.com"]) { return "◐" }
        if matches(["discord.com", "discord.gg"]) {
            return "💬"
        }
        if matches(["facebook.com"]) { return "f" }
        if matches(["nicovideo.jp"]) { return "n" }
        if matches(["pixiv.net"]) { return "P" }
        if matches(["youtube.com", "youtu.be"]) {
            return "▶"
        }
        return "↗"
    }

    /// メンション文字列の本文内位置。応答の索引単位が
    /// UTF-16と違う場合に備え、目安位置で一致しなければ
    /// 同じ文字列の出現のうち目安に最も近いものを採る
    private static func mentionRange(
        _ mention: DescriptionMention,
        in ns: NSString) -> NSRange? {
        let length = (mention.text as NSString).length
        guard length > 0, length <= ns.length else {
            return nil
        }
        if mention.location >= 0,
           mention.location + length <= ns.length,
           ns.substring(with: NSRange(
               location: mention.location,
               length: length)) == mention.text {
            return NSRange(location: mention.location,
                           length: length)
        }
        var best: NSRange?
        var searchFrom = 0
        while searchFrom + length <= ns.length {
            let found = ns.range(
                of: mention.text,
                range: NSRange(
                    location: searchFrom,
                    length: ns.length - searchFrom))
            if found.location == NSNotFound { break }
            if best == nil
                || abs(found.location - mention.location)
                    < abs(best!.location - mention.location) {
                best = found
            }
            searchFrom = found.location + 1
        }
        return best
    }
}

/// 概要欄専用表示。外部リンク区間を公式風の
/// 角丸チップ（アイコン画像／文字アイコン＋ラベル）
/// で出す。AttributedStringでは角丸背景と画像埋め込み
/// ができないため、TextKit（UITextView）で描く。
/// 折り返し・範囲選択・リンクタップは標準の
/// テキスト表示に任せる。外部リンクが無い概要欄では
/// 使わず、従来のLinkedTextViewのままにする
private struct DescriptionTextView: View {
    let text: String
    var mentions: [DescriptionMention] = []
    var onSeek: ((Double) -> Void)? = nil
    var onChannelTap: ((String) -> Void)? = nil
    @Environment(\.openURL) private var openURL
    /// アイコン画像取得完了で再レイアウトさせる
    @State private var iconRevision = 0

    var body: some View {
        DescriptionChipTextView(
            text: text,
            mentions: mentions,
            iconRevision: iconRevision,
            onSeek: onSeek,
            onChannelTap: onChannelTap,
            onOpenExternal: { openURL($0) },
            onIconsLoaded: { iconRevision += 1 })
    }
}

/// チップ背景の属性キー。値のUIColorで
/// 角丸背景を描く（DescriptionChipLayoutManager）
private extension NSAttributedString.Key {
    static let ytChipBackground =
        NSAttributedString.Key("ytlite.chipBackground")
}

/// チップ背景を角丸で描くレイアウトマネージャ。
/// 選択ハイライトはsuper側で上に描かれる
private final class DescriptionChipLayoutManager:
    NSLayoutManager {
    override func drawBackground(
        forGlyphRange glyphsToShow: NSRange,
        at origin: CGPoint) {
        drawChips(forGlyphRange: glyphsToShow, at: origin)
        super.drawBackground(
            forGlyphRange: glyphsToShow, at: origin)
    }

    private func drawChips(
        forGlyphRange glyphsToShow: NSRange,
        at origin: CGPoint) {
        guard let textStorage,
              let container = textContainers.first
        else { return }
        let charRange = characterRange(
            forGlyphRange: glyphsToShow,
            actualGlyphRange: nil)
        guard charRange.length > 0 else { return }
        textStorage.enumerateAttribute(
            .ytChipBackground, in: charRange,
            options: []
        ) { value, range, _ in
            guard let color = value as? UIColor
            else { return }
            let glyphRange = glyphRange(
                forCharacterRange: range,
                actualCharacterRange: nil)
            // チップが折り返したら行ごとに描く
            enumerateLineFragments(
                forGlyphRange: glyphRange
            ) { _, _, _, lineGlyphRange, _ in
                let segment = NSIntersectionRange(
                    lineGlyphRange, glyphRange)
                guard segment.length > 0 else { return }
                var rect = self.boundingRect(
                    forGlyphRange: segment,
                    in: container)
                rect.origin.x += origin.x
                rect.origin.y += origin.y
                // 前後の空白が横の余白になる。縦は
                // 文字の高さより少し広げてピルらしくする
                rect = rect.insetBy(dx: 0, dy: -2)
                let path = UIBezierPath(
                    roundedRect: rect,
                    cornerRadius: rect.height / 2)
                color.setFill()
                path.fill()
            }
        }
    }
}

/// チップ内アイコン画像の添付。タップ時に
/// 飛び先URLを引けるよう保持する
private final class DescriptionChipIconAttachment:
    NSTextAttachment {
    var url: URL?
}

/// 選択可能テキストの断片（通常文字 or 絵文字画像）
private struct RichTextPiece {
    var text: String
    var image: UIImage?
}

/// コメント本文用の選択可能表示。SwiftUI Textの
/// textSelectionはiOSでは全文コピーのみで範囲選択
/// できないため、概要欄と同じUITextView方式を使う。
/// 絵文字画像の取得・反映はEmojiImageStoreに任せ、
/// 取得済み画像だけを断片として渡す
private struct SelectableEmojiTextView: View {
    let segments: [EmojiTextSegment]
    let text: String
    var linkify: Bool = false
    var lineLimit: Int = 0
    var selectable: Bool = true
    var onSeek: ((Double) -> Void)? = nil
    @ObservedObject private var store = EmojiImageStore.shared

    private var requestKey: [String] {
        segments.map {
            $0.emojiURL?.absoluteString ?? $0.text
        }
    }

    private var pieces: [RichTextPiece] {
        if segments.isEmpty {
            return [RichTextPiece(text: text, image: nil)]
        }
        var result: [RichTextPiece] = []
        for segment in segments {
            if let image = store.image(for: segment) {
                result.append(RichTextPiece(
                    text: segment.text, image: image))
            } else if store.resolvedURL(for: segment) == nil,
                      let split = store
                          .splitKnownShortcuts(segment.text) {
                for piece in split {
                    let image = piece.url.flatMap {
                        store.image(for: $0)
                    }
                    result.append(RichTextPiece(
                        text: piece.text, image: image))
                }
            } else {
                result.append(RichTextPiece(
                    text: segment.text, image: nil))
            }
        }
        return result
    }

    var body: some View {
        DescriptionChipTextView(
            text: text,
            pieces: pieces,
            fontPointSize: 14,
            lineLimit: lineLimit,
            linkify: linkify,
            selectable: selectable,
            emojiRevision: store.revision,
            onSeek: onSeek)
            .task(id: requestKey) {
                store.request(segments)
            }
    }
}

private struct DescriptionChipTextView:
    UIViewRepresentable {
    let text: String
    var mentions: [DescriptionMention] = []
    /// コメント本文用。nilならtext＋mentionsで構築
    var pieces: [RichTextPiece]? = nil
    /// nilならfootnote（概要欄）
    var fontPointSize: CGFloat? = nil
    var lineLimit: Int = 0
    var linkify: Bool = true
    var selectable: Bool = true
    var emojiRevision: Int = 0
    var iconRevision: Int = 0
    var onSeek: ((Double) -> Void)? = nil
    var onChannelTap: ((String) -> Void)? = nil
    var onOpenExternal: ((URL) -> Void)? = nil
    var onIconsLoaded: (() -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> UITextView {
        let storage = NSTextStorage()
        let layoutManager =
            DescriptionChipLayoutManager()
        storage.addLayoutManager(layoutManager)
        let container = NSTextContainer()
        container.lineFragmentPadding = 0
        layoutManager.addTextContainer(container)
        let view = UITextView(
            frame: .zero, textContainer: container)
        view.isEditable = false
        view.isSelectable = selectable
        view.isUserInteractionEnabled = selectable
        view.isScrollEnabled = false
        view.backgroundColor = .clear
        // チップ背景が上下2pt広がる分だけ余白を取る
        // （コメント本文はチップが無いので余白なし）
        let inset: CGFloat = pieces == nil ? 2 : 0
        view.textContainerInset = UIEdgeInsets(
            top: inset, left: 0, bottom: inset, right: 0)
        container.maximumNumberOfLines = lineLimit
        container.lineBreakMode = .byTruncatingTail
        view.dataDetectorTypes = []
        // 既定の下線付き青で上書きされないよう明示する
        view.linkTextAttributes = [
            .foregroundColor: UIColor(YTColor.blue),
        ]
        view.delegate = context.coordinator
        context.coordinator.textView = view
        return view
    }

    func updateUIView(
        _ uiView: UITextView, context: Context) {
        context.coordinator.parent = self
        uiView.textContainer.maximumNumberOfLines =
            lineLimit
        context.coordinator.refresh(uiView)
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        uiView: UITextView,
        context: Context) -> CGSize? {
        guard let width = proposal.width,
              width > 0 else { return nil }
        return context.coordinator.fittedSize(
            uiView, width: width)
    }

    final class Coordinator: NSObject,
        UITextViewDelegate {
        var parent: DescriptionChipTextView
        weak var textView: UITextView?
        /// 構築済み本文のキー（本文・メンション・
        /// アイコン取得状況・文字サイズ・外観）。
        /// 同じなら再構築しない（長文の再走査回避）
        private var contentKey: String?
        private var iconImages: [String: UIImage] = [:]
        private var iconInFlight: Set<String> = []
        private var fittedCache:
            (key: String, width: CGFloat,
             height: CGFloat)?

        init(parent: DescriptionChipTextView) {
            self.parent = parent
        }

        func refresh(_ uiView: UITextView) {
            preloadCachedIcons()
            let key = makeContentKey(uiView)
            guard key != contentKey else { return }
            contentKey = key
            fittedCache = nil
            let selection = uiView.selectedRange
            uiView.attributedText = buildAttributedText()
            // アイコン差し替え等で再構築しても
            // 選択範囲はできるだけ保つ
            let length = uiView.attributedText.length
            if selection.location <= length {
                uiView.selectedRange = NSRange(
                    location: selection.location,
                    length: min(
                        selection.length,
                        length - selection.location))
            }
            requestIcons()
        }

        func fittedSize(
            _ uiView: UITextView,
            width: CGFloat) -> CGSize {
            if let fittedCache,
               fittedCache.key == contentKey,
               abs(fittedCache.width - width) < 0.5 {
                return CGSize(
                    width: width,
                    height: fittedCache.height)
            }
            let size = uiView.sizeThatFits(CGSize(
                width: width,
                height: .greatestFiniteMagnitude))
            let height = ceil(size.height)
            if let contentKey {
                fittedCache = (contentKey, width, height)
            }
            return CGSize(width: width, height: height)
        }

        private func makeContentKey(
            _ uiView: UITextView) -> String {
            let icons = parent.mentions.compactMap {
                mention -> String? in
                guard let iconURL = mention.iconURL
                else { return nil }
                let key = iconURL.absoluteString
                return key
                    + (iconImages[key] != nil
                       ? ":img" : ":txt")
            }.joined(separator: ",")
            let mentionsKey = parent.mentions.map {
                "\($0.location):\($0.channelID)"
                    + ":\($0.externalURL ?? "")"
            }.joined(separator: ",")
            let style = uiView.traitCollection
                .userInterfaceStyle.rawValue
            let category = uiView.traitCollection
                .preferredContentSizeCategory.rawValue
            let theme = UserDefaults.standard.string(
                forKey: Settings.themeModeKey) ?? ""
            let piecesKey = parent.pieces?.map {
                $0.text
                    + ($0.image != nil ? ":img" : ":txt")
            }.joined(separator: "\u{2}") ?? ""
            return parent.text + "\u{1}" + mentionsKey
                + "\u{1}" + icons
                + "\u{1}" + piecesKey
                + "\u{1}\(style):\(category):\(theme)"
                + ":\(parent.iconRevision)"
                + ":\(parent.emojiRevision)"
                + ":\(parent.fontPointSize ?? 0)"
                + ":\(parent.lineLimit)"
                + ":\(parent.linkify)"
        }

        private func buildAttributedText()
            -> NSAttributedString {
            let baseFont = parent.fontPointSize.map {
                UIFont.systemFont(ofSize: $0)
            } ?? UIFont.preferredFont(
                forTextStyle: .footnote)
            let chipFont = UIFont.systemFont(
                ofSize: baseFont.pointSize,
                weight: .semibold)
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = 2
            let baseAttributes:
                [NSAttributedString.Key: Any] = [
                    .font: baseFont,
                    .foregroundColor:
                        UIColor(YTColor.primaryText),
                    .paragraphStyle: paragraph,
                ]
            let result = NSMutableAttributedString()
            if let pieces = parent.pieces {
                appendPieces(
                    pieces, to: result,
                    baseAttributes: baseAttributes)
                return result
            }
            let ns = parent.text as NSString
            let links = LinkedTextView.linkRanges(
                parent.text, mentions: parent.mentions)
            var cursor = 0
            for link in links {
                if link.range.location > cursor {
                    result.append(NSAttributedString(
                        string: ns.substring(with: NSRange(
                            location: cursor,
                            length: link.range.location
                                - cursor)),
                        attributes: baseAttributes))
                }
                let original = ns.substring(
                    with: link.range)
                if let mention = link.mention,
                   mention.externalURL != nil {
                    result.append(chipString(
                        label: original
                            .trimmingCharacters(
                                in:
                                .whitespacesAndNewlines),
                        url: link.url,
                        iconURL: mention.iconURL,
                        font: chipFont,
                        paragraph: paragraph))
                } else {
                    var attributes = baseAttributes
                    attributes[.link] = link.url
                    attributes[.foregroundColor] =
                        UIColor(YTColor.blue)
                    result.append(NSAttributedString(
                        string: original,
                        attributes: attributes))
                }
                cursor = link.range.location
                    + link.range.length
            }
            if cursor < ns.length {
                result.append(NSAttributedString(
                    string: ns.substring(from: cursor),
                    attributes: baseAttributes))
            }
            return result
        }

        /// コメント本文の断片列。絵文字は添付画像、
        /// 通常文字はリンク化（URL・タイムスタンプ）
        /// して追加する
        private func appendPieces(
            _ pieces: [RichTextPiece],
            to result: NSMutableAttributedString,
            baseAttributes: [NSAttributedString.Key: Any]
        ) {
            for piece in pieces {
                if let image = piece.image {
                    let attachment = NSTextAttachment()
                    attachment.image = image
                    attachment.bounds = CGRect(
                        x: 0, y: -3,
                        width: 16, height: 16)
                    let emoji = NSMutableAttributedString(
                        attachment: attachment)
                    emoji.addAttributes(
                        baseAttributes,
                        range: NSRange(
                            location: 0,
                            length: emoji.length))
                    result.append(emoji)
                    continue
                }
                guard parent.linkify else {
                    result.append(NSAttributedString(
                        string: piece.text,
                        attributes: baseAttributes))
                    continue
                }
                let ns = piece.text as NSString
                let links = LinkedTextView.linkRanges(
                    piece.text)
                var cursor = 0
                for link in links {
                    if link.range.location > cursor {
                        result.append(NSAttributedString(
                            string: ns.substring(with: NSRange(
                                location: cursor,
                                length: link.range.location
                                    - cursor)),
                            attributes: baseAttributes))
                    }
                    var attributes = baseAttributes
                    attributes[.link] = link.url
                    attributes[.foregroundColor] =
                        UIColor(YTColor.blue)
                    result.append(NSAttributedString(
                        string: ns.substring(
                            with: link.range),
                        attributes: attributes))
                    cursor = link.range.location
                        + link.range.length
                }
                if cursor < ns.length {
                    result.append(NSAttributedString(
                        string: ns.substring(from: cursor),
                        attributes: baseAttributes))
                }
            }
        }

        /// 外部リンク1件分のチップ文字列。
        /// 前後の空白がピルの横余白になる
        private func chipString(
            label: String, url: URL, iconURL: URL?,
            font: UIFont,
            paragraph: NSParagraphStyle
        ) -> NSAttributedString {
            let attributes:
                [NSAttributedString.Key: Any] = [
                    .font: font,
                    .foregroundColor:
                        UIColor(YTColor.primaryText),
                    .paragraphStyle: paragraph,
                    .ytChipBackground:
                        UIColor(YTColor.primaryText
                            .opacity(0.12)),
                    // リンク色に上書きされないよう、
                    // .linkでなくタグでタップを受ける
                    .textItemTag: url.absoluteString,
                ]
            let chip = NSMutableAttributedString(
                string: " ", attributes: attributes)
            if let iconURL,
               let image =
                   iconImages[iconURL.absoluteString] {
                let attachment =
                    DescriptionChipIconAttachment()
                attachment.image = image
                attachment.url = url
                let side = font.pointSize
                attachment.bounds = CGRect(
                    x: 0, y: -2,
                    width: side, height: side)
                let icon = NSMutableAttributedString(
                    attachment: attachment)
                icon.addAttributes(
                    attributes,
                    range: NSRange(
                        location: 0,
                        length: icon.length))
                chip.append(icon)
            } else {
                chip.append(NSAttributedString(
                    string: LinkedTextView
                        .platformIcon(for: url),
                    attributes: attributes))
            }
            chip.append(NSAttributedString(
                string: " " + label + " ",
                attributes: attributes))
            return chip
        }

        /// キャッシュ済みアイコンは構築前に読み込み、
        /// 初回から画像で出す
        private func preloadCachedIcons() {
            for mention in parent.mentions {
                guard let iconURL = mention.iconURL
                else { continue }
                let key = iconURL.absoluteString
                guard iconImages[key] == nil,
                      let cached = ImageCache.shared
                          .cached(
                              iconURL,
                              maxPixelSize: 48)
                else { continue }
                iconImages[key] = cached
            }
        }

        /// アイコン画像の取得。取れたら親へ知らせて
        /// 再構築・再レイアウトさせる。失敗時は
        /// 文字アイコンのまま（再試行はしない）
        private func requestIcons() {
            for mention in parent.mentions {
                guard let iconURL = mention.iconURL
                else { continue }
                let key = iconURL.absoluteString
                guard iconImages[key] == nil,
                      !iconInFlight.contains(key)
                else { continue }
                iconInFlight.insert(key)
                Task { @MainActor [weak self] in
                    let fetched = await ImageCache.shared
                        .image(
                            for: iconURL,
                            maxPixelSize: 48)
                    guard let self else { return }
                    self.iconInFlight.remove(key)
                    guard let fetched else { return }
                    self.iconImages[key] = fetched
                    self.parent.onIconsLoaded?()
                }
            }
        }

        // MARK: リンクタップ

        func textView(
            _ textView: UITextView,
            primaryActionFor textItem: UITextItem,
            defaultAction: UIAction) -> UIAction? {
            switch textItem.content {
            case .link(let url):
                if url.scheme == "ytlite-seek",
                   let seconds =
                       Double(url.host ?? "") {
                    return UIAction { [weak self] _ in
                        self?.parent.onSeek?(seconds)
                    }
                }
                if url.scheme == "ytlite-channel" {
                    let channelID = String(
                        url.path.dropFirst())
                    guard !channelID.isEmpty else {
                        return nil
                    }
                    return UIAction { [weak self] _ in
                        self?.parent
                            .onChannelTap?(channelID)
                    }
                }
                return defaultAction
            case .tag(let tag):
                guard let url = URL(string: tag)
                else { return nil }
                return UIAction { [weak self] _ in
                    self?.parent.onOpenExternal?(url)
                }
            case .textAttachment(let attachment):
                guard let chip = attachment
                        as? DescriptionChipIconAttachment,
                      let url = chip.url
                else { return defaultAction }
                return UIAction { [weak self] _ in
                    self?.parent.onOpenExternal?(url)
                }
            @unknown default:
                return defaultAction
            }
        }
    }
}

/// コメント1件の行
struct CommentRowView: View {
    let comment: CommentItem
    var videoID: String? = nil
    var preview: Bool = false
    /// 返信として表示中（返信件数・返信欄は出さない）
    var isReply: Bool = false
    var onSeek: ((Double) -> Void)? = nil
    /// 吹き出し押下時。インライン返信欄は出さず、
    /// 下部入力欄を返信モードにする（シート側が受ける）
    var onReply: ((CommentItem) -> Void)? = nil
    @State private var liked = false
    @State private var showReplies = false
    @State private var replies: [CommentItem] = []
    @State private var repliesNextToken: String?
    @State private var loadingReplies = false
    @State private var translatedText: String?
    /// translatedTextの翻訳先言語（設定変更後に古い訳を
    /// そのまま出さず、取り直すため）
    @State private var translatedLanguage: String?
    @State private var showTranslated = false
    @State private var translating = false
    /// 設定→表示のコメント翻訳言語。変更で翻訳ボタンの
    /// 出し分けも追随させるため購読する
    @AppStorage(Settings.commentTranslationLanguageKey)
    private var translationLanguage =
        Settings.defaultCommentTranslationLanguage
    @AppStorage(Settings.commentPretranslateKey)
    private var pretranslate = true
    private let api = InnerTubeData()

    /// 表示中の本文（翻訳表示中は選択言語の訳に置き換わる）
    private var displayText: String {
        showTranslated ? (translatedText ?? comment.text) : comment.text
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            AvatarView(url: comment.authorAvatarURL,
                       size: preview ? 24 : (isReply ? 24 : 32))

            VStack(alignment: .leading, spacing: 3) {
                // プレビューはアイコン＋本文2行だけ（名前・時刻は出さない）
                if !preview {
                    HStack(spacing: 6) {
                        // 投稿主は公式風に名前をグレーの丸ピルで強調
                        if comment.isCreator {
                            Text(comment.authorName)
                                .font(.caption.bold())
                                .foregroundColor(YTColor.primaryText)
                                .lineLimit(1)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(YTColor.creatorPill,
                                            in: Capsule())
                        } else {
                            Text(comment.authorName)
                                .font(.caption.bold())
                                .foregroundColor(YTColor.secondaryText)
                                .lineLimit(1)
                        }
                        if let age = comment.publishedText ?? Format.relativeTime(comment.publishedAt) {
                            Text(age)
                                .font(.caption2)
                                .foregroundColor(YTColor.secondaryText)
                        }
                        if comment.isEdited {
                            Text("（" + L("編集済み") + "）")
                                .font(.caption2)
                                .foregroundColor(YTColor.secondaryText)
                        }
                    }
                }
                if preview {
                    // プレビューはタップでシートを開くため
                    // 選択無効にしてタップを透過させる
                    SelectableEmojiTextView(
                        segments: comment.segments,
                        text: comment.text,
                        lineLimit: 2, selectable: false)
                } else if showTranslated, translatedText != nil {
                    // 翻訳表示時は訳文をそのまま出す
                    SelectableEmojiTextView(
                        segments: [],
                        text: displayText,
                        linkify: true, onSeek: onSeek)
                } else {
                    SelectableEmojiTextView(
                        segments: comment.segments,
                        text: comment.text,
                        linkify: true, onSeek: onSeek)
                }
                if !preview {
                    HStack(spacing: 18) {
                        Button {
                            Task {
                                if await api.likeComment(commentID: comment.id) {
                                    liked = true
                                }
                            }
                        } label: {
                            Label(Format.normalizeCountText(comment.likeCountText)
                                      ?? comment.likeCount.map { Format.compactCount($0) }
                                      ?? "0",
                                  systemImage: liked
                                      ? "hand.thumbsup.fill" : "hand.thumbsup")
                        }
                        .buttonStyle(.plain)
                        Image(systemName: "hand.thumbsdown")
                        if !isReply {
                            Button {
                                onReply?(comment)
                            } label: {
                                Image(systemName: "text.bubble")
                            }
                            .buttonStyle(.plain)
                        }
                        // 投稿者ハート（公式はいいね行に
                        // 投稿者アイコン＋右下ハート）
                        if comment.isCreatorHearted {
                            if let url =
                                comment.creatorHeartAvatarURL {
                                AvatarView(url: url, size: 20)
                                    .overlay(alignment:
                                                .bottomTrailing) {
                                        Image(systemName:
                                                "heart.fill")
                                            .font(.system(size: 10))
                                            .foregroundColor(.red)
                                            .offset(x: 4, y: 3)
                                    }
                            } else {
                                Image(systemName: "heart.fill")
                                    .foregroundColor(.red)
                            }
                        }
                        if CommentTranslator.isForeign(
                            id: comment.id, text: comment.text,
                            targetLanguage: translationLanguage) {
                            Button {
                                Task { await toggleTranslation() }
                            } label: {
                                Text(translating ? L("翻訳中…")
                                     : showTranslated ? L("原文を表示") : L("翻訳"))
                            }
                            .buttonStyle(.plain)
                            .disabled(translating)
                        }
                        if !isReply,
                           let replyText = replyCountLabel {
                            if comment.repliesToken != nil {
                                Button {
                                    Task { await toggleReplies() }
                                } label: {
                                    HStack(spacing: 2) {
                                        Text(replyText)
                                        Image(systemName: showReplies
                                              ? "chevron.up" : "chevron.down")
                                            .font(.system(size: 9, weight: .bold))
                                    }
                                    .foregroundColor(YTColor.blue)
                                }
                                .buttonStyle(.plain)
                            } else {
                                Text(replyText)
                            }
                        }
                    }
                    .font(.caption2)
                    .foregroundColor(YTColor.secondaryText)
                    .padding(.top, 3)
                }
                if showReplies {
                    if loadingReplies && replies.isEmpty {
                        ProgressView()
                            .controlSize(.small)
                            .padding(.top, 8)
                    }
                    ForEach(replies) { reply in
                        CommentRowView(comment: reply, isReply: true,
                                       onSeek: onSeek)
                            .padding(.top, 10)
                    }
                    if repliesNextToken != nil {
                        Button {
                            Task { await loadMoreReplies() }
                        } label: {
                            Text(loadingReplies ? L("読み込み中…") : L("さらに返信を表示"))
                                .font(.caption.bold())
                                .foregroundColor(YTColor.blue)
                        }
                        .buttonStyle(.plain)
                        .disabled(loadingReplies)
                        .padding(.top, 10)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        // 翻訳言語を変えたら古い訳の表示をやめる
        // （次に「翻訳」を押すと新しい言語で取り直す）
        .onChange(of: translationLanguage) { _, _ in
            showTranslated = false
        }
        // 事前に翻訳：行が画面に出た時点で訳をキャッシュへ
        // 入れておき、「翻訳」を押した時に即時表示する
        .onAppear {
            guard pretranslate, !preview,
                  CommentTranslator.isForeign(
                    id: comment.id, text: comment.text,
                    targetLanguage: translationLanguage) else { return }
            Task {
                _ = await CommentTranslator.translate(
                    id: comment.id, text: comment.text,
                    targetLanguage: translationLanguage)
            }
        }
    }

    private var replyCountLabel: String? {
        if let replyText = comment.replyCountText {
            // WEB entity形式は件数だけ（"795"）で来る
            if !replyText.isEmpty,
               replyText.allSatisfy({ $0.isNumber || $0 == "," }) {
                return Lf("返信 %@ 件", replyText)
            }
            return replyText
        }
        if comment.replyCount > 0 { return Lf("返信 %@ 件", "\(comment.replyCount)") }
        return nil
    }

    private func toggleReplies() async {
        if showReplies {
            showReplies = false
            return
        }
        showReplies = true
        if replies.isEmpty { await loadMoreReplies(first: true) }
    }

    private func loadMoreReplies(first: Bool = false) async {
        guard !loadingReplies else { return }
        let token = first ? comment.repliesToken : repliesNextToken
        guard let token else { return }
        loadingReplies = true
        if let fetched = try? await api.commentsPage(continuation: token) {
            let known = Set(replies.map(\.id))
            replies += fetched.comments.filter { !known.contains($0.id) }
            repliesNextToken = (fetched.continuation == token
                                || fetched.comments.isEmpty)
                ? nil : fetched.continuation
        }
        loadingReplies = false
    }

    private func toggleTranslation() async {
        if showTranslated {
            showTranslated = false
            return
        }
        if translatedText == nil
            || translatedLanguage != translationLanguage {
            translating = true
            translatedText = await CommentTranslator.translate(
                id: comment.id, text: comment.text,
                targetLanguage: translationLanguage)
            translatedLanguage = translatedText == nil
                ? nil : translationLanguage
            translating = false
        }
        // 失敗時は原文のまま（ボタンは「翻訳」のままで再試行できる）
        if translatedText != nil { showTranslated = true }
    }

}

/// コメント翻訳（翻訳先は設定→表示で選択、デフォルト日本語）。
/// 判定は端末内の言語識別、翻訳はGoogle翻訳の非公式エンドポイント
/// （キー不要）。結果はコメントID＋翻訳先言語で保持し、行の再表示・
/// 原文切替で再取得しない。言語を変えると判定・訳とも取り直す。
@MainActor
enum CommentTranslator {
    private static var foreignCache: [String: Bool] = [:]
    private static var translationCache: [String: String] = [:]
    private static var inFlight: [String: Task<String?, Never>] = [:]

    /// 未知の言語コードは日本語に落とす
    private static func normalized(_ targetLanguage: String) -> String {
        Settings.commentTranslationLanguages.contains(targetLanguage)
            ? targetLanguage : "ja"
    }

    /// 翻訳先言語以外らしいコメントか（翻訳ボタンを出すか）
    static func isForeign(id: String, text: String,
                          targetLanguage: String) -> Bool {
        let target = normalized(targetLanguage)
        let key = "\(target)|\(id)"
        if let cached = foreignCache[key] { return cached }
        let result = detectForeign(text, targetLanguage: target)
        // 無制限に溜めない（コメントを延々スクロールした場合）
        if foreignCache.count > 2000 { foreignCache.removeAll() }
        foreignCache[key] = result
        return result
    }

    /// Google翻訳の言語コード→端末内言語識別の言語
    private static func nlLanguage(for target: String) -> NLLanguage {
        switch target {
        case "en": return .english
        case "ko": return .korean
        case "zh-CN": return .simplifiedChinese
        case "zh-TW": return .traditionalChinese
        case "es": return .spanish
        case "fr": return .french
        case "de": return .german
        case "pt": return .portuguese
        case "it": return .italian
        case "ru": return .russian
        case "id": return .indonesian
        case "th": return .thai
        case "vi": return .vietnamese
        case "hi": return .hindi
        case "ar": return .arabic
        default: return .japanese
        }
    }

    private static func detectForeign(_ text: String,
                                      targetLanguage: String) -> Bool {
        // URLだけ・絵文字だけ等は対象外
        let stripped = text.split(whereSeparator: { $0.isWhitespace })
            .filter { !$0.hasPrefix("http://") && !$0.hasPrefix("https://") }
            .joined(separator: " ")
        let letters = stripped.unicodeScalars.filter {
            CharacterSet.letters.contains($0)
        }
        guard letters.count >= 2 else { return false }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(stripped)
        if let language = recognizer.dominantLanguage {
            return language != nlLanguage(for: targetLanguage)
        }
        // 識別できない短文：日本語が翻訳先なら、かなを含まなければ
        // 外国語とみなす（漢字だけの中国語コメントも拾う）。
        // それ以外は翻訳を試せるよう対象にする
        guard targetLanguage == "ja" else { return true }
        let hasKana = letters.contains {
            (0x3040...0x30FF).contains($0.value)
                || (0x31F0...0x31FF).contains($0.value)
        }
        return !hasKana
    }

    /// 選択言語への訳を返す。失敗時はnil
    static func translate(id: String, text: String,
                          targetLanguage: String) async -> String? {
        let target = normalized(targetLanguage)
        let key = "\(target)|\(id)"
        if let cached = translationCache[key] { return cached }
        if let running = inFlight[key] { return await running.value }
        let task = Task<String?, Never> {
            await fetchTranslation(id: id, text: text,
                                   target: target, key: key)
        }
        inFlight[key] = task
        let result = await task.value
        inFlight[key] = nil
        return result
    }

    private static func fetchTranslation(
        id: String, text: String, target: String,
        key: String) async -> String? {
        var request = AppNetwork.request(
            url: URL(string: "https://translate.googleapis.com/translate_a/single")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded",
                         forHTTPHeaderField: "Content-Type")
        let allowed = CharacterSet.alphanumerics
            .union(CharacterSet(charactersIn: "-._~"))
        let encoded = text.addingPercentEncoding(withAllowedCharacters: allowed)
            ?? ""
        request.httpBody = "client=gtx&sl=auto&tl=\(target)&dt=t&q=\(encoded)"
            .data(using: .utf8)
        guard let (data, response) = try? await AppNetwork.session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let root = try? JSONSerialization.jsonObject(with: data) as? [Any],
              let segments = root.first as? [Any] else { return nil }
        // [[["訳文","原文",...],...],null,"en",...] の訳文を連結
        let translated = segments.compactMap {
            ($0 as? [Any])?.first as? String
        }.joined()
        guard !translated.isEmpty else { return nil }
        if translationCache.count > 500 { translationCache.removeAll() }
        translationCache[key] = translated
        return translated
    }
}

/// コメントパネルの高さ・下ずれ。CommentsSheetView本体の
/// @Stateに置くと、ドラッグのたびにコメント一覧全体が
/// 再評価されるため、枠を付けるモディファイアだけが購読する
@MainActor
private final class CommentPanelLayoutState: ObservableObject {
    @Published var height: CGFloat? = nil
    @Published var offset: CGFloat = 0
}

/// ライブチャットの最下部追従判定。スクロールのたびに
/// 状態を更新して一覧全体を再評価しないよう、購読されない
/// 保持物に置く（末尾センチネルの位置で判定する）
@MainActor
private final class LiveChatScrollTracker {
    /// 最下部付近にいるか（新着で追従してよいか）
    var isNearBottom = true
    /// 一覧末尾・表示枠の下端（画面座標）
    var contentBottomY: CGFloat = 0
    var viewportBottomY: CGFloat = 0
    /// 新着で内容が伸びた時刻。伸びた直後のセンチネル消失は
    /// ユーザーが上へスクロールしたのではなく押し出された
    /// だけなので、追従を切らない
    var lastGrowthAt = Date.distantPast
    /// 内容が伸びる直前に最下部付近にいたか。伸びた直後は
    /// 末尾位置だけ見ると離れたように見えるため、追従判定は
    /// こちらを使う
    var wasNearBottomAtGrowth = true

    /// 新着へ追従してよいか
    var shouldFollow: Bool {
        Date().timeIntervalSince(lastGrowthAt) < 1
            ? wasNearBottomAtGrowth : isNearBottom
    }

    func update() {
        isNearBottom = contentBottomY - viewportBottomY <= 80
    }
}

private struct CommentPanelFrameModifier: ViewModifier {
    @ObservedObject var layout: CommentPanelLayoutState
    let defaultHeight: CGFloat?
    let maxHeight: CGFloat?
    let keyboardHeight: CGFloat
    /// パネル下端から画面下端までの距離。ショートではタブバー分
    /// パネル下端が画面下端より上にあるため、画面下端基準の
    /// キーボード高さをそのまま持ち上げ量にすると、その分だけ
    /// 入力欄がキーボードより上へ行きすぎる
    let panelBottomOffset: CGFloat

    func body(content: Content) -> some View {
        let currentHeight = layout.height ?? defaultHeight
        let keyboardLift = max(0, keyboardHeight - panelBottomOffset)
        content
            // パネル表示時：キーボードが出たら入力欄だけをその高さ分
            // 持ち上げる（パネル自体は動かさず、下に背景を見せない）。
            // キーボードが無い時はホームインジケータ分を空ける
            .padding(.bottom, defaultHeight == nil ? 0
                     : (keyboardHeight > 0 ? keyboardLift : 24))
            .frame(height: defaultHeight == nil ? nil : currentHeight)
            .background(alignment: .top) {
                if let defaultHeight {
                    // 角丸は上だけ。下まで丸めると画面下端の角に隙間が
                    // できて背景が見える。背景と影は最大高さで固定し、
                    // ドラッグ中は形を作り直さず移動だけにする
                    // （高さに合わせて伸縮させると、大きな影の
                    // ラスタライズが毎フレーム走っていた）。
                    // 上端はパネル上端に揃い、下は画面外へ余分に伸びる
                    UnevenRoundedRectangle(topLeadingRadius: 16,
                                           topTrailingRadius: 16,
                                           style: .continuous)
                        .fill(YTColor.background)
                        .frame(height: (maxHeight ?? defaultHeight) + 80)
                        .shadow(color: .black.opacity(0.35),
                                radius: 12, y: -2)
                } else {
                    YTColor.background
                }
            }
            .offset(y: layout.offset)
    }
}

/// コメントシート（公式の下から出るコメント欄）
struct CommentsSheetView: View {
    let comments: [CommentItem]
    var countText: String?
    var createCommentParams: String? = nil
    /// 投稿パラメータが無い場合の遅延取得用（MWEB取得時は無い）
    var videoID: String? = nil
    /// 次ページの継続トークン（末尾までスクロールしたら追加取得）
    var continuation: String? = nil
    /// 初回コメント取得用トークン（並び替えメニューを
    /// WEBで取り直す時に使う。MWEB応答にメニューが無いため）
    var initialContinuation: String? = nil
    /// 初回取得で拾えた並び替えトークン（WEB取得時のみ）
    var initialSortTokens: CommentSortTokens? = nil
    var onSeek: ((Double) -> Void)? = nil
    /// パネル表示時の初期高さ（プレーヤーの下から画面下部まで）。
    /// nil の場合は従来のシート表示として全高を使う
    var defaultHeight: CGFloat? = nil
    var maxHeight: CGFloat? = nil
    var onClose: (() -> Void)? = nil
    /// 高さ・下ずれは専用状態に置き、枠モディファイアだけが
    /// 購読する（ドラッグでコメント一覧を再評価しない）
    // 購読するとドラッグで一覧全体が再評価されるため保持のみ
    @State private var panelLayout = CommentPanelLayoutState()
    @State private var dragStartHeight: CGFloat? = nil
    @State private var dragStartOffset: CGFloat = 0
    @State private var keyboardHeight: CGFloat = 0
    /// パネル下端から画面下端までの距離（キーボード無し・
    /// プル下げ無しの静止時に実測する）。入力欄の持ち上げ量から
    /// 差し引く。通常動画はパネル下端が画面下端なので0になる
    @State private var panelBottomOffset: CGFloat = 0
    @State private var draft = ""
    /// 返信モードの対象コメント。nilなら通常コメント。
    /// 吹き出し押下で入り、キャンセル・送信成功で戻る
    @State private var replyTarget: CommentItem?
    @State private var replySent = false
    @FocusState private var inputFocused: Bool
    @State private var posting = false
    @State private var postError: String?
    @State private var postedTexts: [String] = []
    /// 継続取得で追加したコメント（初回分は引数のcomments）
    @State private var extraComments: [CommentItem] = []
    @State private var nextToken: String?
    @State private var loadingMore = false
    @State private var loadMoreFailed = false
    /// 並び替え（初期は人気順＝現行の取得順）。
    /// 切り替え後はsortedBaseが初回分に代わる
    @State private var sortNewest = false
    /// いいね順（取得済みをいいね数順に並べ替えるだけ。
    /// サーバー取得は人気順のまま）
    @State private var sortLikes = false
    @State private var sortTokens: CommentSortTokens?
    @State private var sortedBase: [CommentItem]?
    @State private var sorting = false
    /// 並び替え世代。切り替え中に始まった追加取得の
    /// 結果を、新しい並びへ混ぜないための判定用
    @State private var sortGeneration = 0
    @State private var sortFailed = false
    /// タイムスタンプ付きコメントだけに絞る
    @State private var timestampOnly = false

    private var allComments: [CommentItem] {
        var seen = Set<String>()
        // 追加ページ・並び替え取得分も含め、表示直前に
        // 固定→投稿主→その他の順へ寄せる（各グループ内は
        // 取得順を維持）
        let deduped = ((sortedBase ?? comments) + extraComments)
            .filter { seen.insert($0.id).inserted }
        // いいね順でも固定→投稿主の優先は維持し、
        // 各グループ内をいいね数の多い順にする
        // （同数は取得順を保つ安定ソート）
        let ordered = sortLikes
            ? deduped.enumerated().sorted { a, b in
                let av = a.element.likeCount
                    ?? Format.countValue(a.element.likeCountText)
                let bv = b.element.likeCount
                    ?? Format.countValue(b.element.likeCountText)
                return av != bv ? av > bv : a.offset < b.offset
            }.map(\.element)
            : deduped
        return ordered.pinnedThenCreatorFirst
    }
    /// 表示分のキャッシュ。以前はbody評価のたびに重複除去と
    /// タイムスタンプ判定（正規表現）を全件やり直しており、
    /// 入力欄に1文字打つたびに走っていた。入力が変わった
    /// 時だけrefreshDisplayedCacheで作り直す
    @State private var displayedCache: [CommentItem] = []
    @State private var displayedPostedCache: [String] = []
    @State private var displayedCacheReady = false

    private func refreshDisplayedCache() {
        let all = allComments
        displayedCache = timestampOnly
            ? all.filter { LinkedTextView.hasTimestamp($0.text) }
            : all
        displayedPostedCache = timestampOnly
            ? postedTexts.filter { LinkedTextView.hasTimestamp($0) }
            : postedTexts
        displayedCacheReady = true
    }

    /// 表示分。絞り込み中は本文にタイムスタンプを含むものだけ。
    /// キャッシュ準備前（初回描画）だけその場で計算する
    private var displayedComments: [CommentItem] {
        if displayedCacheReady { return displayedCache }
        return timestampOnly
            ? allComments.filter { LinkedTextView.hasTimestamp($0.text) }
            : allComments
    }
    private var displayedPostedTexts: [String] {
        if displayedCacheReady { return displayedPostedCache }
        return timestampOnly
            ? postedTexts.filter { LinkedTextView.hasTimestamp($0) }
            : postedTexts
    }
    private let api = InnerTubeData()

    var body: some View {
        VStack(spacing: 0) {
            // 上のバー（ハンドル）＋ヘッダー。サイズ変更はここの
            // ドラッグだけ。コメントのスクロールでは高さは変わらない
            VStack(spacing: 0) {
                if defaultHeight != nil {
                    Capsule()
                        .fill(YTColor.secondaryText.opacity(0.5))
                        .frame(width: 36, height: 4)
                        .padding(.top, 8)
                }
                HStack(spacing: 8) {
                    Text(verbatim: L("コメント"))
                        .font(.headline)
                        .foregroundColor(YTColor.primaryText)
                    if let countText {
                        Text(countText)
                            .font(.subheadline)
                            .foregroundColor(YTColor.secondaryText)
                    }
                    // 並び替え（人気順／新しい順）。取得順自体を
                    // サーバー側で切り替える。タイムスタンプ絞り込みも
                    // 同じ列に置き、狭い幅では横スクロールする
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            sortChip(title: L("人気順"), newest: false)
                            sortChip(title: L("新しい順"), newest: true)
                            likesChip
                            timestampChip
                        }
                    }
                    if sorting {
                        ProgressView().controlSize(.small)
                    }
                    Spacer()
                    if let onClose {
                        Button(action: onClose) {
                            Image(systemName: "xmark")
                                .font(.subheadline.bold())
                                .foregroundColor(YTColor.primaryText)
                                .frame(width: 32, height: 32)
                                .contentShape(Rectangle())
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .contentShape(Rectangle())
            .gesture(panelDragGesture)

            Divider().background(YTColor.divider)

            ScrollViewReader { scrollProxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 20) {
                    Color.clear.frame(height: 1)
                        .id("commentsTop")
                    ForEach(Array(displayedPostedTexts.enumerated()), id: \.offset) { _, text in
                        HStack(alignment: .top, spacing: 10) {
                            AvatarView(url: nil, size: 32, initial: "あ")
                            VStack(alignment: .leading, spacing: 3) {
                                Text(verbatim: L("あなた"))
                                    .font(.caption.bold())
                                    .foregroundColor(YTColor.secondaryText)
                                Text(text)
                                    .font(.footnote)
                                    .foregroundColor(YTColor.primaryText)
                            }
                            Spacer()
                        }
                    }
                    ForEach(displayedComments) { comment in
                        CommentRowView(comment: comment, videoID: videoID,
                                       onSeek: onSeek,
                                       onReply: { target in
                                           replyTarget = target
                                           replySent = false
                                           postError = nil
                                           inputFocused = true
                                       })
                            .onAppear {
                                // 末尾付近で次ページを先読みする
                                // （以前は初回ページだけでコメントが
                                // 少なく見えていた）
                                if comment.id == displayedComments.last?.id {
                                    Task { await loadMore() }
                                }
                            }
                    }
                    if timestampOnly, displayedComments.isEmpty,
                       displayedPostedTexts.isEmpty, !loadingMore {
                        Text(verbatim: L("タイムスタンプ付きコメントはありません"))
                            .font(.caption)
                            .foregroundColor(YTColor.secondaryText)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 16)
                    }
                    if loadingMore {
                        HStack {
                            Spacer()
                            ProgressView().controlSize(.small)
                            Spacer()
                        }
                    } else if loadMoreFailed {
                        Button {
                            Task { await loadMore() }
                        } label: {
                            Text(verbatim: L("さらに読み込む"))
                                .font(.caption.bold())
                                .foregroundColor(YTColor.blue)
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(16)
            }
            // 一覧スクロールでキーボードを閉じる。入力途中の
            // draftと返信モードは状態として保持される
            .scrollDismissesKeyboard(.immediately)
            .onChange(of: sortNewest) { _, _ in
                scrollProxy.scrollTo("commentsTop", anchor: .top)
            }
            .onChange(of: timestampOnly) { _, _ in
                scrollProxy.scrollTo("commentsTop", anchor: .top)
            }
            }

            Divider().background(YTColor.divider)
            if sortFailed {
                Text(verbatim: L("並び替えできませんでした。"))
                    .font(.caption)
                    .foregroundColor(.orange)
                    .padding(.horizontal, 16)
                    .padding(.top, 6)
            }
            if let postError {
                Text(postError)
                    .font(.caption)
                    .foregroundColor(.orange)
                    .padding(.horizontal, 16)
                    .padding(.top, 6)
            }
            if let replyTarget {
                HStack(spacing: 8) {
                    Image(systemName: "arrowshape.turn.up.left")
                        .font(.caption)
                    Text(verbatim: Lf("%@への返信",
                                      replyTarget.authorName))
                        .font(.caption)
                        .lineLimit(1)
                    Spacer()
                    Button {
                        self.replyTarget = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption.bold())
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L("キャンセル"))
                }
                .foregroundColor(YTColor.secondaryText)
                .padding(.horizontal, 16)
                .padding(.top, 6)
            }
            if replySent {
                Text(verbatim: L("返信しました"))
                    .font(.caption)
                    .foregroundColor(.green)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.top, 6)
            }
            HStack(spacing: 10) {
                TextField(Settings.isLoggedIn
                          ? (replyTarget != nil ? L("返信を追加…")
                             : L("コメントを追加…"))
                          : L("ログインするとコメントできます"),
                          text: $draft)
                    .focused($inputFocused)
                    .font(.subheadline)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(YTColor.surface)
                    .cornerRadius(18)
                    .disabled(!Settings.isLoggedIn || posting)
                Button {
                    Task { await post() }
                } label: {
                    Image(systemName: "paperplane.fill")
                        .foregroundColor(draft.isEmpty
                                         ? YTColor.secondaryText : YTColor.primaryText)
                }
                .disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty || posting)
                .accessibilityLabel(L("送信"))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
        }
        .modifier(CommentPanelFrameModifier(
            layout: panelLayout,
            defaultHeight: defaultHeight,
            maxHeight: maxHeight,
            keyboardHeight: keyboardHeight,
            panelBottomOffset: panelBottomOffset))
        // パネル下端の画面内位置を実測する。表示遷移中は下端が
        // 画面外から上がってくるため、変化のたびに測り直す。
        // キーボード表示中・プル下げ中は静止位置ではないので測らない
        .background {
            GeometryReader { geo in
                Color.clear
                    .onAppear { measurePanelBottomOffset(geo) }
                    .onChange(of: geo.frame(in: .global).maxY) { _, _ in
                        measurePanelBottomOffset(geo)
                    }
            }
        }
        .onReceive(NotificationCenter.default.publisher(
            for: UIResponder.keyboardWillChangeFrameNotification)) { note in
            guard defaultHeight != nil,
                  let frame = note.userInfo?[
                    UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
            else { return }
            let screenHeight = UIScreen.main.bounds.height
            let height = max(0, screenHeight - frame.minY)
            let duration = note.userInfo?[
                UIResponder.keyboardAnimationDurationUserInfoKey] as? Double ?? 0.25
            withAnimation(.easeOut(duration: duration)) {
                keyboardHeight = height
            }
        }
        .onAppear {
            if nextToken == nil { nextToken = continuation }
            refreshDisplayedCache()
        }
        // ショート等、表示後にトークンが届く場合に追従する
        .onChange(of: continuation) { _, token in
            if nextToken == nil { nextToken = token }
        }
        // 親から初回分が差し替わった場合の追従
        // （通常の追加・並び替え・絞り込みは各処理側で
        // 即座に作り直す）
        .onChange(of: comments) { _, _ in
            refreshDisplayedCache()
        }
    }

    private func measurePanelBottomOffset(_ geo: GeometryProxy) {
        guard defaultHeight != nil, keyboardHeight == 0,
              panelLayout.offset == 0 else { return }
        let offset = max(0, UIScreen.main.bounds.height
                         - geo.frame(in: .global).maxY)
        if abs(offset - panelBottomOffset) > 0.5 {
            panelBottomOffset = offset
        }
    }

    private func sortChip(title: String, newest: Bool) -> some View {
        let selected = !sortLikes && sortNewest == newest
        return Button {
            if sortLikes, sortNewest == newest {
                // いいね順を外すだけ。取得順に戻る
                sortLikes = false
                refreshDisplayedCache()
            } else {
                sortLikes = false
                Task { await switchSort(newest: newest) }
            }
        } label: {
            Text(title)
                .font(.caption.bold())
                .foregroundColor(selected
                                 ? YTColor.background
                                 : YTColor.primaryText)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(selected
                            ? YTColor.primaryText : YTColor.surface)
                .cornerRadius(12)
        }
        .buttonStyle(.plain)
        .disabled(sorting)
    }

    /// いいね順チップ。取得済みコメントをいいね数順に
    /// 並べ替えるだけ（追加取得分も含む）。新しい順表示中は
    /// 人気順を取り直してから並べ替える
    private var likesChip: some View {
        Button {
            guard !sortLikes, !sorting else { return }
            Task {
                if sortNewest {
                    await switchSort(newest: false)
                    guard !sortNewest else { return }
                }
                sortLikes = true
                refreshDisplayedCache()
                if timestampOnly {
                    await fillTimestampComments()
                }
            }
        } label: {
            Text(verbatim: L("いいね順"))
                .font(.caption.bold())
                .foregroundColor(sortLikes
                                 ? YTColor.background
                                 : YTColor.primaryText)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(sortLikes
                            ? YTColor.primaryText : YTColor.surface)
                .cornerRadius(12)
        }
        .buttonStyle(.plain)
        .disabled(sorting)
    }

    /// タイムスタンプ付きだけに絞るトグル。並び替えチップと
    /// 同じ見た目で、選択中は白地に黒文字
    private var timestampChip: some View {
        Button {
            timestampOnly.toggle()
            refreshDisplayedCache()
            if timestampOnly {
                Task { await fillTimestampComments() }
            }
        } label: {
            Text(verbatim: L("時間指定"))
                .font(.caption.bold())
                .foregroundColor(timestampOnly
                                 ? YTColor.background
                                 : YTColor.primaryText)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(timestampOnly
                            ? YTColor.primaryText : YTColor.surface)
                .cornerRadius(12)
        }
        .buttonStyle(.plain)
    }

    /// 絞り込み中の表示が少ない時は続きを自動で追加取得する
    /// （最大5ページ、表示10件で打ち切り）。末尾到達後の
    /// 追加取得は従来通りスクロール末尾のonAppearが担う
    private func fillTimestampComments() async {
        var pages = 0
        while timestampOnly, displayedComments.count < 10,
              nextToken != nil, !loadMoreFailed, pages < 5 {
            await loadMore()
            pages += 1
        }
    }

    /// 並び替え切り替え。トークンが無ければ初回トークンを
    /// WEBで取り直してメニューを拾い（MWEB応答に無い）、
    /// 対象順のトークンで先頭から取得し直す。
    /// 続き取得はその応答の継続トークンで同じ順序が続く
    private func switchSort(newest: Bool) async {
        guard sortNewest != newest, !sorting else { return }
        sorting = true
        sortGeneration += 1
        sortFailed = false
        var tokens = sortTokens ?? initialSortTokens
        var target = newest ? tokens?.newest : tokens?.top
        // MWEB由来の初回トークンではWEB取得でもメニューが
        // 付かないため、WEB watch応答から取り直す
        if target == nil, let videoID {
            tokens = await api.commentSortTokens(videoID: videoID)
            sortTokens = tokens
            target = newest ? tokens?.newest : tokens?.top
        }
        if target == nil, let initialContinuation,
           let menu = try? await api.commentsPage(
               continuation: initialContinuation, forceWeb: true) {
            tokens = menu.sortTokens
            sortTokens = tokens
            target = newest ? tokens?.newest : tokens?.top
        }
        guard let target,
              let fetched = try? await api.commentsPage(
                  continuation: target),
              !fetched.comments.isEmpty else {
            sortFailed = true
            sorting = false
            return
        }
        if let fetchedTokens = fetched.sortTokens {
            sortTokens = fetchedTokens
        }
        sortedBase = fetched.comments
        extraComments = []
        refreshDisplayedCache()
        nextToken = fetched.continuation
        loadMoreFailed = false
        sortNewest = newest
        sorting = false
        if timestampOnly {
            await fillTimestampComments()
        }
    }

    private func loadMore() async {
        guard !loadingMore, !sorting,
              let token = nextToken else { return }
        loadingMore = true
        loadMoreFailed = false
        let generation = sortGeneration
        if let fetched = try? await api.commentsPage(continuation: token),
           generation == sortGeneration {
            let known = Set(allComments.map(\.id))
            let added = fetched.comments.filter { !known.contains($0.id) }
            extraComments += added
            refreshDisplayedCache()
            nextToken = (fetched.continuation == token || added.isEmpty)
                ? nil : fetched.continuation
        } else {
            loadMoreFailed = true
        }
        loadingMore = false
    }

    /// 上のバーのドラッグでだけ高さを変える。
    /// 初期高さより下へ引いた分はパネル全体が指に追従して下がり、
    /// 大きく下げて離したら閉じる
    private var panelDragGesture: some Gesture {
        // 座標系はglobal必須。既定のローカル座標だと、ドラッグで
        // パネル自体が動くたびにtranslationの基準も動いてしまい、
        // 高さが振動してガクガクする
        DragGesture(minimumDistance: 4, coordinateSpace: .global)
            .onChanged { value in
                guard let defaultHeight else { return }
                if dragStartHeight == nil {
                    dragStartHeight = panelLayout.height ?? defaultHeight
                    dragStartOffset = panelLayout.offset
                }
                let base = dragStartHeight ?? defaultHeight
                let upper = maxHeight ?? defaultHeight
                // 戻るアニメーション中に掴み直しても跳ばないよう、
                // 開始時点のずれも含めた実効高さで計算する
                let proposed = base - dragStartOffset
                    - value.translation.height
                // ドラッグ中の変更にアニメーションを付けない
                // （付くと指への追従が遅れてガクつく）
                var transaction = Transaction()
                transaction.animation = nil
                withTransaction(transaction) {
                    if proposed >= defaultHeight {
                        panelLayout.height = min(proposed, upper)
                        panelLayout.offset = 0
                    } else {
                        // 初期高さより下は高さを縮めず、パネル全体を
                        // 下へずらす。高さの下限で途中で止まらず、
                        // 画面下まで指に追従して閉じられる
                        panelLayout.height = defaultHeight
                        panelLayout.offset = min(defaultHeight - proposed,
                                          defaultHeight)
                    }
                }
            }
            .onEnded { _ in
                guard defaultHeight != nil else { return }
                dragStartHeight = nil
                dragStartOffset = 0
                if panelLayout.offset > 60 {
                    // panelLayout.offsetはリセットしない。0に戻すとパネルが
                    // 一瞬元の位置へ跳ねてから閉じるモーションになる。
                    // 閉じればビューごと破棄され、次回は初期位置で開く
                    onClose?()
                } else if panelLayout.offset > 0 {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        panelLayout.offset = 0
                    }
                }
            }
    }

    private func post() async {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        posting = true
        postError = nil
        // 返信モード: 既存の返信経路で送る
        if let replyTarget {
            // replyParamsは認証済み応答にしか入らないため、
            // 無ければvideoID＋親コメントIDから構築する
            let params = replyTarget.replyParams
                ?? videoID.map {
                    InnerTubeData.constructedReplyParams(
                        videoID: $0, parentID: replyTarget.id)
                }
            guard let params else {
                postError = L("コメント投稿用の情報を取得できませんでした。")
                posting = false
                return
            }
            if await api.postReply(params: params, text: text) {
                draft = ""
                self.replyTarget = nil
                replySent = true
            } else {
                postError = L("投稿に失敗しました。ログイン状態を確認してください。")
            }
            posting = false
            return
        }
        replySent = false
        // MWEB取得時は投稿パラメータが無いので、投稿時にだけWEBで取る
        var params = createCommentParams
        if params == nil, let videoID {
            params = await api.createCommentParams(videoID: videoID)
        }
        guard let params else {
            postError = L("コメント投稿用の情報を取得できませんでした。")
            posting = false
            return
        }
        if await api.postComment(params: params, text: text) {
            postedTexts.insert(text, at: 0)
            refreshDisplayedCache()
            draft = ""
        } else {
            postError = L("投稿に失敗しました。ログイン状態を確認してください。")
        }
        posting = false
    }
}

/// 保存先再生リスト選択シート（公式の「保存」）
struct SaveToPlaylistSheet: View {
    let video: VideoItem
    @Environment(\.dismiss) private var dismiss
    @State private var playlists: [PlaylistItem] = []
    @State private var isLoading = true
    @State private var busy = false
    @State private var message: String?
    private let api = InnerTubeData()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(verbatim: L("再生リストに保存"))
                .font(.headline)
                .foregroundColor(YTColor.primaryText)
                .padding(.horizontal, 20)
                .padding(.top, 20)
                .padding(.bottom, 12)
            if let message {
                Text(message)
                    .font(.caption)
                    .foregroundColor(.orange)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 8)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    playlistRow(id: "WL", title: L("後で見る"), icon: "clock")
                    if isLoading {
                        ProgressView().tint(YTColor.primaryText)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 16)
                    }
                    ForEach(playlists) { playlist in
                        playlistRow(id: playlist.id, title: playlist.title,
                                    icon: "list.bullet.rectangle")
                    }
                }
            }
        }
        .background(YTColor.background)
        .task {
            playlists = (await api.myPlaylists()) ?? []
            isLoading = false
        }
    }

    private func playlistRow(id: String, title: String, icon: String) -> some View {
        Button {
            Task { await save(to: id, title: title) }
        } label: {
            HStack(spacing: 16) {
                Image(systemName: icon)
                    .font(.title3)
                    .foregroundColor(YTColor.primaryText)
                    .frame(width: 28)
                Text(title)
                    .font(.subheadline)
                    .foregroundColor(YTColor.primaryText)
                    .lineLimit(1)
                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 13)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(busy)
    }

    private func save(to playlistID: String, title: String) async {
        busy = true
        if await api.addToPlaylist(playlistID: playlistID, videoID: video.id) {
            dismiss()
        } else {
            message = Lf("「%@」への保存に失敗しました。", "\(title)")
        }
        busy = false
    }

}

/// ライブチャット欄（表示のみ。投稿は削除に
/// 伴い廃止）。
/// 縦画面ではコメント欄のスペース（「ライブ」）を押すと
/// コメントと同じパネルで開き、ヘッダー左の表示モード
/// （トップチャット／すべてのチャット）切替と右の×（閉じる）
/// を持つ。横全画面では右側パネルとして同じものを出す
/// 絵文字画像の共有ストア。以前は行ごとの.taskで取得し
/// その行だけ再描画していたため、チャットの高頻度更新や
/// スクロールで行のtaskがキャンセル／再生成されると
/// 取得完了が反映されず、同じ絵文字でも画像の行と
/// ショートカット表記の行が混在した。取得はストア側の
/// Taskで持ち（行の寿命に依存しない）、完了を購読中の
/// 全行へ反映する。同じURLは1回だけ取得する。
/// ショートカット→URLの対応も覚え、画像URLが付いて
/// いない断片（ショートカット表記だけのrun）も、
/// 他の行で覚えた対応で画像化する
@MainActor
private final class EmojiImageStore: ObservableObject {
    static let shared = EmojiImageStore()

    /// 画像取得・対応学習のたびに増える。全行の再描画用
    @Published private(set) var revision = 0
    /// 16ptへ縮小済み画像（キー=URL文字列）
    private var images: [String: UIImage] = [:]
    private var inFlight: Set<String> = []
    /// ショートカット表記（:_やーらし:等）→画像URL
    private var shortcutURLs: [String: URL] = [:]
    /// 取得失敗したURLの再試行可能時刻と試行回数。
    /// ImageCache側の負キャッシュ（通信30秒・HTTP60秒等）
    /// が明ける頃に、ストア側で再試行する
    private var retryAfter: [String: Date] = [:]
    private var attempts: [String: Int] = [:]

    private init() {}

    /// 断片に対応する画像（取得済みの時だけ同期で返す。
    /// bodyから呼ばれるため状態は変えない）
    func image(for segment: EmojiTextSegment) -> UIImage? {
        guard let url = resolvedURL(for: segment)
        else { return nil }
        return images[url.absoluteString]
    }

    /// 断片の画像URL。自身に無ければショートカット表記
    /// から引く
    func resolvedURL(
        for segment: EmojiTextSegment) -> URL? {
        segment.emojiURL ?? shortcutURLs[segment.text]
    }

    /// テキスト中に含まれる既知ショートカットを切り分ける。
    /// ショートカットだけのtext runが連結されて来る形
    /// （:_やーらし:: _やーらし:等）への対応。
    /// 既知が無ければnil（通常テキストとして出す）
    func splitKnownShortcuts(
        _ text: String) -> [(text: String, url: URL?)]? {
        guard !shortcutURLs.isEmpty, text.contains(":")
        else { return nil }
        var pieces: [(text: String, url: URL?)] = []
        var rest = Substring(text)
        var found = false
        while !rest.isEmpty {
            // 残りの中で最も早く現れる既知ショートカット
            var best: (range: Range<Substring.Index>,
                       shortcut: String, url: URL)?
            for (shortcut, url) in shortcutURLs {
                guard let range = rest.range(of: shortcut)
                else { continue }
                let better: Bool
                if let current = best {
                    better = range.lowerBound
                        < current.range.lowerBound
                        || (range.lowerBound
                            == current.range.lowerBound
                            && shortcut.count
                                > current.shortcut.count)
                } else {
                    better = true
                }
                if better {
                    best = (range, shortcut, url)
                }
            }
            guard let best else {
                pieces.append((String(rest), nil))
                break
            }
            found = true
            if best.range.lowerBound > rest.startIndex {
                pieces.append(
                    (String(rest[..<best.range.lowerBound]), nil))
            }
            pieces.append((best.shortcut, best.url))
            rest = rest[best.range.upperBound...]
        }
        return found ? pieces : nil
    }

    func image(for url: URL) -> UIImage? {
        images[url.absoluteString]
    }

    /// 行が表示された時に呼ぶ。対応を覚え、未取得の
    /// 画像取得を開始する（取得自体はストアのTaskで
    /// 行い、行が消えても完了まで進む）
    func request(_ segments: [EmojiTextSegment]) {
        var learned = false
        for segment in segments {
            if let url = segment.emojiURL,
               segment.text.hasPrefix(":"),
               segment.text.hasSuffix(":"),
               segment.text.count > 2,
               shortcutURLs[segment.text] == nil {
                shortcutURLs[segment.text] = url
                learned = true
            }
        }
        if learned {
            // ショートカット表記だけの行も画像化できる
            // ようになったため全行へ反映する
            revision += 1
        }
        var urls = Set<URL>()
        for segment in segments {
            if let url = resolvedURL(for: segment) {
                urls.insert(url)
            } else if let pieces =
                        splitKnownShortcuts(segment.text) {
                for piece in pieces {
                    if let url = piece.url { urls.insert(url) }
                }
            }
        }
        for url in urls { startFetch(url) }
    }

    private func startFetch(_ url: URL) {
        let key = url.absoluteString
        guard images[key] == nil, !inFlight.contains(key)
        else { return }
        if let after = retryAfter[key], after > Date() {
            return
        }
        // 他経路で取得済みなら即反映（通信なし）
        if let cached = ImageCache.shared.cached(
            url, maxPixelSize: 48) {
            store(cached, for: key)
            return
        }
        inFlight.insert(key)
        Task { [weak self] in
            let fetched = await ImageCache.shared.image(
                for: url, maxPixelSize: 48)
            guard let self else { return }
            self.inFlight.remove(key)
            if let fetched {
                self.attempts[key] = nil
                self.retryAfter[key] = nil
                self.store(fetched, for: key)
            } else {
                self.scheduleRetry(url, key: key)
            }
        }
    }

    /// 失敗時の再試行予約。負キャッシュが明ける頃に
    /// 2回まで（約35秒後・約130秒後）。それでも駄目なら
    /// 新しい行のrequestが来た時に再開できるよう
    /// retryAfterだけ残す
    private func scheduleRetry(_ url: URL, key: String) {
        let count = (attempts[key] ?? 0) + 1
        attempts[key] = count
        let delays: [TimeInterval] = [35, 130]
        guard count <= delays.count else {
            retryAfter[key] = Date()
                .addingTimeInterval(600)
            attempts[key] = nil
            return
        }
        let delay = delays[count - 1]
        retryAfter[key] = Date().addingTimeInterval(delay)
        Task { [weak self] in
            try? await Task.sleep(
                nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self else { return }
            self.retryAfter[key] = nil
            self.startFetch(url)
        }
    }

    private func store(_ image: UIImage, for key: String) {
        // 絵文字の種類は限られるが、際限なく溜めない
        if images.count > 256 { images.removeAll() }
        images[key] = Self.resized(image)
        revision += 1
    }

    /// 16ptへ縮小（Textへ埋め込む表示寸法）
    private static func resized(_ image: UIImage) -> UIImage {
        let side: CGFloat = 16
        let format = UIGraphicsImageRendererFormat.default()
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(
            size: CGSize(width: side, height: side),
            format: format)
        return renderer.image { _ in
            let scale = min(side / max(image.size.width, 1),
                            side / max(image.size.height, 1))
            let width = image.size.width * scale
            let height = image.size.height * scale
            image.draw(in: CGRect(
                x: (side - width) / 2, y: (side - height) / 2,
                width: width, height: height))
        }.withRenderingMode(.alwaysOriginal)
    }
}

/// 絵文字断片付き本文（チャット・コメント共通）。
/// カスタム絵文字はEmojiImageStoreの画像をTextへ
/// 埋め込む。未取得の間はショートカット表記で出し、
/// 取得できたら全行まとめて差し替わる。linkify時は
/// 通常テキスト断片にURL／タイムスタンプのリンク化も効く
private struct EmojiTextView: View {
    let segments: [EmojiTextSegment]
    /// 断片が無い時の平文
    let text: String
    var linkify: Bool = false
    var onSeek: ((Double) -> Void)? = nil
    @ObservedObject private var store = EmojiImageStore.shared

    /// 取得開始のきっかけ用。URL付き断片と
    /// ショートカット表記だけの断片の両方を見る
    private var requestKey: [String] {
        segments.map {
            $0.emojiURL?.absoluteString ?? $0.text
        }
    }

    var body: some View {
        let _ = store.revision
        return composedText
            .environment(\.openURL, OpenURLAction { url in
                if url.scheme == "ytlite-seek",
                   let seconds = Double(url.host ?? "") {
                    onSeek?(seconds)
                    return .handled
                }
                return .systemAction
            })
            .task(id: requestKey) {
                // 取得はストア側Taskで行うため、この行の
                // taskがキャンセルされても完了まで進み、
                // revision経由で全行に反映される
                store.request(segments)
            }
    }

    private var composedText: Text {
        var result = Text(verbatim: "")
        if segments.isEmpty {
            return linkify
                ? Text(LinkedTextView.attributed(text))
                : Text(verbatim: text)
        }
        for segment in segments {
            if let image = store.image(for: segment) {
                result = result + Text(Image(uiImage: image))
                    .baselineOffset(-3)
            } else if store.resolvedURL(for: segment) == nil,
                      let pieces =
                        store.splitKnownShortcuts(segment.text) {
                // ショートカット連結テキストの切り分け。
                // 画像未取得の分は表記のまま出す
                for piece in pieces {
                    if let url = piece.url,
                       let image = store.image(for: url) {
                        result = result
                            + Text(Image(uiImage: image))
                                .baselineOffset(-3)
                    } else {
                        result = result + plainText(piece.text)
                    }
                }
            } else {
                result = result + plainText(segment.text)
            }
        }
        return result
    }

    private func plainText(_ text: String) -> Text {
        linkify
            ? Text(LinkedTextView.attributed(text))
            : Text(verbatim: text)
    }
}

struct LiveChatView: View {
    let initialContinuation: String
    var topContinuation: String? = nil
    var allContinuation: String? = nil
    var startsWithTop: Bool? = nil
    /// watch応答から取れた投稿params（あれば先読み不要）
    var initialSendParams: String? = nil
    var viewerCountText: String? = nil
    /// 配信終了後のチャットリプレイ（再生位置に合わせて表示）
    var isReplay: Bool = false
    /// リプレイの再生位置同期用
    var player: PlayerController? = nil
    /// 縦画面パネル表示時の初期高さ（プレーヤーの下から画面下部まで）。
    /// nil の場合は埋め込み／右側パネルとして枠の高さに従う。
    /// パネル表示時はコメント欄と同じく上のバー＋ヘッダーの
    /// ドラッグ（プル）で下げて閉じられる
    var defaultHeight: CGFloat? = nil
    var maxHeight: CGFloat? = nil
    var onHide: (() -> Void)? = nil
    /// 高さ・下ずれはコメントパネルと同じ専用状態に置き、枠
    /// モディファイアだけが購読する（ドラッグで一覧を再評価しない）
    // 購読するとドラッグで一覧全体が再評価されるため保持のみ
    @State private var panelLayout = CommentPanelLayoutState()
    @State private var dragStartHeight: CGFloat? = nil
    @State private var dragStartOffset: CGFloat = 0
        @State private var messages: [InnerTubeData.LiveChatMessage] = []
    @State private var dismissedPinnedID: String? = nil
    /// 開いた瞬間から固定コメントが出ていると遷移が効かないため、
    /// 表示直後は隠しておいてスライドインさせる
    @State private var pinnedAppeared = false
    @State private var chatRefreshCounter = 0
    @State private var superChatSeenAt: [String: Date] = [:]
    @State private var jumpToMessageID: String? = nil
    @AppStorage(Settings.liveChatIntervalKey)
    private var liveChatInterval = 0.0
    /// リプレイで再生位置までに表示する件数（取得済み全件のうち）
    @State private var replayVisibleCount: Int = 0
    /// 初回表示で最下部への位置決めが済んだか。済むまでは一覧を
    /// 隠し、最上部が一瞬見えてから下へ流れるのを防ぐ
    @State private var initialScrollDone = false
    /// 読書中（最下部から離れている間）に新着が来たか。
    /// 「新着あり」ボタンの表示に使う
    @State private var hasNewMessages = false
    @State private var modeToken: String?
    @State private var showingTop: Bool?
    /// 最下部追従の判定（購読されない保持物。スクロールで
    /// 一覧全体を再評価しないため）
    @State private var scrollTracker = LiveChatScrollTracker()
    @State private var draft = ""
    @State private var sending = false
    @State private var sendError: String?
    @State private var sendParams: String?
    @State private var sendRestriction: String?
    private let api = InnerTubeData()

    private var canSwitchMode: Bool {
        topContinuation != nil && allContinuation != nil
    }

    private var viewerCount: String? {
        guard let text = viewerCountText, !text.isEmpty else {
            return nil
        }
        let cleaned = text
            .replacingOccurrences(of: "視聴中", with: "")
            .replacingOccurrences(of: "人が", with: "")
            .trimmingCharacters(in: .whitespaces)
        return cleaned.isEmpty ? nil : cleaned
    }

    private var headerTitle: String {
        if isReplay { return L("チャットのリプレイ") }
        if canSwitchMode {
            return (showingTop ?? startsWithTop ?? true)
                ? L("トップチャット") : L("すべてのチャット")
        }
        return L("ライブチャット")
    }

    /// 上のバー＋ヘッダー（bodyの型検査が重くなりすぎたため分割）
    @ViewBuilder
    private var chatHeader: some View {
            // 上のバー（ハンドル）＋ヘッダー。コメント欄と同じく
            // ここのドラッグ（プル）でパネルを下げて閉じられる
            VStack(spacing: 0) {
                if defaultHeight != nil {
                    Capsule()
                        .fill(YTColor.secondaryText.opacity(0.5))
                        .frame(width: 36, height: 4)
                        .padding(.top, 8)
                }
                HStack(alignment: .top, spacing: 4) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: isReplay
                         ? L("チャットのリプレイ") : L("チャット"))
                        .font(.title3.bold())
                        .foregroundColor(YTColor.primaryText)
                    if !isReplay {
                        HStack(spacing: 6) {
                            Text(verbatim: (showingTop
                                             ?? startsWithTop ?? true)
                                 ? L("上位のメッセージ")
                                 : L("すべてのメッセージ"))
                            if let viewerCount {
                                Image(systemName: "person")
                                Text(viewerCount)
                            }
                        }
                        .font(.footnote)
                        .foregroundColor(YTColor.secondaryText)
                    }
                }
                Spacer()
                if messages.isEmpty {
                    Button {
                        LiveChatHub.shared.reset(
                            initialToken: modeToken
                                ?? initialContinuation)
                        chatRefreshCounter += 1
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.body)
                            .foregroundColor(YTColor.primaryText)
                            .frame(width: 36, height: 36)
                            .contentShape(Rectangle())
                    }
                }
                Menu {
                        Button {
                            switchMode(top: true)
                        } label: {
                            if showingTop ?? startsWithTop ?? true {
                                Label(L("上位のメッセージ"),
                                      systemImage: "checkmark")
                            } else {
                                Text(verbatim: L("上位のメッセージ"))
                            }
                        }
                        Button {
                            switchMode(top: false)
                        } label: {
                            if !(showingTop ?? startsWithTop ?? true) {
                                Label(L("すべてのメッセージ"),
                                      systemImage: "checkmark")
                            } else {
                                Text(verbatim: L("すべてのメッセージ"))
                            }
                        }
                        if !isReplay {
                        Divider()
                        Menu(L("更新間隔")) {
                            ForEach([0.0, 1, 2, 5], id: \.self) { sec in
                                Button {
                                    liveChatInterval = sec
                                } label: {
                                    if liveChatInterval == sec {
                                        Label(sec == 0
                                              ? L("サーバー指定")
                                              : "\(Int(sec))秒",
                                              systemImage: "checkmark")
                                    } else {
                                        Text(verbatim: sec == 0
                                             ? L("サーバー指定")
                                             : "\(Int(sec))秒")
                                    }
                                }
                            }
                        }
                        }
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                            .font(.body)
                            .foregroundColor(YTColor.primaryText)
                            .frame(width: 36, height: 36)
                            .contentShape(Rectangle())
                    }
                if let onHide {
                    Button {
                        onHide()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.body)
                            .foregroundColor(YTColor.primaryText)
                            .frame(width: 36, height: 36)
                            .contentShape(Rectangle())
                    }
                }
                }
                .padding(.leading, 12)
                .padding(.trailing, 4)
                .padding(.vertical, 4)
            }
            .contentShape(Rectangle())
            .gesture(panelDragGesture)
            .onChange(of: messages) { _, newMessages in
                for message in newMessages
                where message.superChat != nil
                    && superChatSeenAt[message.id] == nil {
                    superChatSeenAt[message.id] = Date()
                }
            }
    }

    /// スパチャ上部滞在（同上）
    @ViewBuilder
    private var superChatTicker: some View {
            // スパチャは指定時間だけ上部に残す
            TimelineView(.periodic(from: .now, by: 0.5)) { context in
                let active = messages.filter { message in
                    guard let paid = message.superChat,
                          let duration = paid.tickerDurationSec,
                          let seen = superChatSeenAt[message.id]
                    else { return false }
                    return context.date.timeIntervalSince(seen)
                        < duration
                }
                if !active.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(active) { message in
                                if let paid = message.superChat {
                                    HStack(spacing: 6) {
                                        AvatarView(
                                            url: message.avatarURL,
                                            size: 20,
                                            initial: message.author)
                                        Text(paid.amount)
                                            .font(.caption.bold())
                                            .foregroundColor(
                                                argbColor(paid.headerText)
                                                ?? .white)
                                    }
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background {
                                        // 残り時間で背景が減る
                                        GeometryReader { geo in
                                            let duration =
                                                paid.tickerDurationSec ?? 1
                                            let seen =
                                                superChatSeenAt[message.id]
                                                ?? context.date
                                            let remain = max(
                                                0, 1 - context.date
                                                    .timeIntervalSince(seen)
                                                    / max(duration, 1))
                                            ZStack(alignment: .leading) {
                                                Capsule().fill(
                                                    (argbColor(
                                                        paid.headerBackground)
                                                     ?? Color(
                                                        red: 0, green: 0.6,
                                                        blue: 0.8))
                                                    .opacity(0.35))
                                                Capsule().fill(
                                                    argbColor(
                                                        paid.headerBackground)
                                                    ?? Color(
                                                        red: 0, green: 0.6,
                                                        blue: 0.8))
                                                    .frame(
                                                        width: geo.size.width
                                                            * remain)
                                            }
                                        }
                                    }
                                    .contentShape(Capsule())
                                    .onTapGesture {
                                        jumpToMessageID = message.id
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                    }
                    Divider().background(YTColor.divider)
                }
            }
    }

    private var pinnedID: String? {
        messages.last(where: { $0.isPinned })?.id
    }

    /// 固定コメント（同上）
    @ViewBuilder
    private var pinnedBanner: some View {
            if pinnedAppeared,
               let pinned = messages.last(where: { $0.isPinned }),
               pinned.id != dismissedPinnedID {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "pin.fill")
                        .font(.caption)
                        .foregroundColor(.gray)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(pinned.author)
                            .font(.caption.bold())
                            .foregroundColor(.gray)
                        Text(pinned.text)
                            .font(.footnote)
                            .foregroundColor(.black)
                            .lineLimit(3)
                    }
                    Spacer(minLength: 0)
                    Button {
                        dismissedPinnedID = pinned.id
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption.bold())
                            .foregroundColor(.gray)
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(Color.white)
                .cornerRadius(12)
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                // 縦パネルは下から、横の右パネルは右から
                .transition(.move(
                    edge: defaultHeight != nil ? .bottom : .trailing)
                    .combined(with: .opacity))
            }
    }

    /// メッセージ一覧（同上）
    @ViewBuilder
    private var chatMessageList: some View {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        if messages.isEmpty {
                            Text(verbatim: L("チャットを取得中…"))
                                .font(.footnote)
                                .foregroundColor(YTColor.secondaryText)
                        }
                        ForEach(isReplay
                                ? Array(messages.prefix(replayVisibleCount))
                                : messages) { message in
                            chatRow(message)
                                .id(message.id)
                        }
                        // 末尾センチネル。表示枠の下端との距離で
                        // 「最下部付近にいるか」を判定し、読書中に
                        // 新着で最下部へ引き戻さないようにする
                        Color.clear.frame(height: 1)
                            .id("chatBottom")
                            .background {
                                GeometryReader { geo in
                                    Color.clear
                                        .onAppear {
                                            scrollTracker
                                                .contentBottomY =
                                                geo.frame(in: .global)
                                                    .maxY
                                            scrollTracker.update()
                                            hideNewButtonIfNearBottom()
                                        }
                                        .onChange(
                                            of: geo.frame(in: .global)
                                                .maxY
                                        ) { _, maxY in
                                            scrollTracker
                                                .contentBottomY = maxY
                                            scrollTracker.update()
                                            hideNewButtonIfNearBottom()
                                        }
                                }
                            }
                            .onDisappear {
                                // 新着で押し出された直後は切らない。
                                // 上へ大きくスクロールして末尾が
                                // 生成範囲外になった時だけ追従を切る
                                if Date().timeIntervalSince(
                                    scrollTracker.lastGrowthAt) > 0.6 {
                                    scrollTracker.isNearBottom = false
                                }
                            }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                }
                .background {
                    GeometryReader { geo in
                        Color.clear
                            .onAppear {
                                scrollTracker.viewportBottomY =
                                    geo.frame(in: .global).maxY
                                scrollTracker.update()
                            }
                            .onChange(
                                of: geo.frame(in: .global).maxY
                            ) { _, maxY in
                                scrollTracker.viewportBottomY = maxY
                                scrollTracker.update()
                            }
                    }
                }
                .onChange(of: jumpToMessageID) { _, target in
                    guard let target else { return }
                    withAnimation {
                        proxy.scrollTo(target, anchor: .center)
                    }
                    jumpToMessageID = nil
                }
                // 読書中に新着が来たら下部にボタンを出し、
                // 押すと最下部へ戻る（公式方式）
                .overlay(alignment: .bottom) {
                    if hasNewMessages {
                        Button {
                            hasNewMessages = false
                            scrollTracker.isNearBottom = true
                            scrollTracker.wasNearBottomAtGrowth = true
                            let target = isReplay
                                ? (replayVisibleCount > 0
                                   && replayVisibleCount
                                       <= messages.count
                                   ? messages[replayVisibleCount - 1].id
                                   : nil)
                                : messages.last?.id
                            if let target {
                                scrollToBottom(proxy, id: target)
                                // 末尾行が未生成で効かない時用に
                                // センチネルへも遅れてスクロール
                                DispatchQueue.main.asyncAfter(
                                    deadline: .now() + 0.35) {
                                    withAnimation {
                                        proxy.scrollTo(
                                            "chatBottom",
                                            anchor: .bottom)
                                    }
                                }
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Text(verbatim: L("新着あり"))
                                Image(systemName: "chevron.down")
                                    .font(.caption.bold())
                            }
                            .font(.footnote.bold())
                            .foregroundColor(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(YTColor.blue, in: Capsule())
                            .shadow(color: .black.opacity(0.3),
                                    radius: 6, y: 2)
                        }
                        .buttonStyle(.plain)
                        .padding(.bottom, 12)
                        .transition(.move(edge: .bottom)
                            .combined(with: .opacity))
                    }
                }
                .animation(.easeInOut(duration: 0.2),
                           value: hasNewMessages)
                // 初回は最下部に置いてから見せる（最上部から
                // アニメーションで下へ流れるのを防ぐ）。
                // 取得中（表示件数0）の間はプレースホルダを見せる
                .opacity(initialScrollDone
                         || (isReplay ? replayVisibleCount == 0
                                      : messages.isEmpty) ? 1 : 0)
                .onChange(of: messages.count) { _, count in
                    if count == 0 {
                        // モード切替・リプレイのシークで空になったら
                        // 次の初回表示も最下部から始める
                        initialScrollDone = false
                        hasNewMessages = false
                        scrollTracker.isNearBottom = true
                        return
                    }
                    // 最下部付近にいる時だけ新着へ追従する。
                    // 上へスクロールして読んでいる間は引き戻さない
                    if !isReplay, let last = messages.last,
                       !initialScrollDone
                           || scrollTracker.shouldFollow {
                        scrollToBottom(proxy, id: last.id)
                    }
                }
                .onChange(of: replayVisibleCount) { _, count in
                    if count == 0 {
                        initialScrollDone = false
                        hasNewMessages = false
                        scrollTracker.isNearBottom = true
                    } else if count <= messages.count,
                              !initialScrollDone
                                  || scrollTracker.shouldFollow {
                        scrollToBottom(proxy, id: messages[count - 1].id)
                    }
                }
            }
    }

    /// 投稿欄（同上）
    @ViewBuilder
    private var chatInputBar: some View {
            if !isReplay, OAuth.isLoggedIn {
                Divider().background(YTColor.divider)
                if let sendRestriction {
                    Text(sendRestriction)
                        .font(.caption)
                        .foregroundColor(YTColor.secondaryText)
                        .frame(maxWidth: .infinity,
                               alignment: .leading)
                        .padding(.horizontal, 12)
                        .padding(.top, 6)
                }
                if let sendError {
                    Text(sendError)
                        .font(.caption)
                        .foregroundColor(.orange)
                        .frame(maxWidth: .infinity,
                               alignment: .leading)
                        .padding(.horizontal, 12)
                        .padding(.top, 6)
                }
                HStack(spacing: 10) {
                    TextField(L("チャットに投稿"), text: $draft)
                        .font(.subheadline)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .background(YTColor.surface)
                        .cornerRadius(18)
                        .onSubmit { sendChat() }
                    Button {
                        sendChat()
                    } label: {
                        Image(systemName: "paperplane.fill")
                            .font(.title3)
                            .foregroundColor(
                                draft.trimmingCharacters(
                                    in: .whitespacesAndNewlines)
                                    .isEmpty || sending
                                    ? YTColor.secondaryText
                                    : YTColor.blue)
                            .frame(width: 36, height: 36)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(draft.trimmingCharacters(
                        in: .whitespacesAndNewlines).isEmpty
                        || sending)
                    .accessibilityLabel(L("送信"))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
    }

    var body: some View {
        VStack(spacing: 0) {
            chatHeader
            Divider().background(YTColor.divider)
            superChatTicker
            pinnedBanner
            chatMessageList
            chatInputBar
        }
        .onAppear {
            withAnimation(.easeOut(duration: 0.35).delay(0.1)) {
                pinnedAppeared = true
            }
        }
        // 固定コメントはパネルを開いた後に届くことがあり、
        // メッセージ更新自体はアニメーション無しのため、
        // そのままだと即表示になる。出現・切替だけ滑らかにする
        .animation(.easeOut(duration: 0.35), value: pinnedID)
        // パネル表示時は枠モディファイア側の角丸背景を使うため、
        // ここで四角い背景を敷かない（上端の角が四角く残る）
        .background {
            if defaultHeight == nil {
                YTColor.background
            }
        }
        .modifier(CommentPanelFrameModifier(
            layout: panelLayout,
            defaultHeight: defaultHeight,
            maxHeight: maxHeight,
            keyboardHeight: 0,
            panelBottomOffset: 0))
        .task(id: (modeToken ?? initialContinuation) + "\(chatRefreshCounter)") {
            if isReplay {
                await pollReplay(from: modeToken ?? initialContinuation)
            } else {
                await poll(from: modeToken ?? initialContinuation)
            }
        }
        .task {
            if !isReplay, OAuth.isLoggedIn {
                if let initialSendParams {
                    sendParams = initialSendParams
                } else {
                    let result = await api.liveChatSendParams(
                        continuation: initialContinuation)
                    sendParams = result.params
                    sendRestriction = result.restriction
                }
            }
        }
    }

    private func sendChat() {
        let text = draft.trimmingCharacters(
            in: .whitespacesAndNewlines)
        guard !text.isEmpty, !sending else { return }
        sending = true
        sendError = nil
        Task {
            if sendParams == nil {
                let result = await api.liveChatSendParams(
                    continuation: initialContinuation)
                sendParams = result.params
                sendRestriction = result.restriction
            }
            if let sendParams,
               await api.postLiveChat(params: sendParams,
                                      text: text) {
                draft = ""
            } else {
                sendError = L("投稿に失敗しました。ログイン状態を確認してください。")
            }
            sending = false
        }
    }

    /// チャット1件。スパチャは公式色指定の色付きカード、
    /// 通常はアバターの横に名前＋本文。投稿主は名前を
    /// グレーピル強調、モデレーターは青、メンバーは緑
    /// （公式の名前色）
    @ViewBuilder
    private func chatRow(
        _ message: InnerTubeData.LiveChatMessage) -> some View {
        if let paid = message.superChat {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .center, spacing: 8) {
                    AvatarView(url: message.avatarURL, size: 32,
                               initial: message.author)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(message.author)
                            .font(.footnote.bold())
                            .foregroundColor(argbColor(
                                paid.authorNameText ?? paid.headerText)
                                ?? .white)
                            .lineLimit(1)
                        Text(paid.amount)
                            .font(.subheadline.bold())
                            .foregroundColor(argbColor(paid.headerText)
                                             ?? .white)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(argbColor(paid.headerBackground)
                            ?? Color(red: 0, green: 0.6, blue: 0.8))
                if !message.segments.isEmpty
                    || !message.text.isEmpty {
                    EmojiTextView(
                        segments: message.segments,
                        text: message.text)
                        .font(.footnote)
                        .foregroundColor(argbColor(paid.bodyText)
                                         ?? .white)
                        .frame(maxWidth: .infinity,
                               alignment: .leading)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(argbColor(paid.bodyBackground)
                                    ?? Color(red: 0, green: 0.7,
                                             blue: 0.9))
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8))
        } else {
            HStack(alignment: .top, spacing: 8) {
                AvatarView(url: message.avatarURL, size: 24,
                           initial: message.author)
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    authorName(message)
                    EmojiTextView(
                        segments: message.segments,
                        text: message.text)
                        .font(.footnote)
                        .foregroundColor(YTColor.primaryText)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    @ViewBuilder
    private func authorName(
        _ message: InnerTubeData.LiveChatMessage) -> some View {
        if message.isOwner {
            Text(message.author)
                .font(.footnote.bold())
                .foregroundColor(YTColor.primaryText)
                .lineLimit(1)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(YTColor.creatorPill, in: Capsule())
        } else if message.isModerator {
            Text(message.author)
                .font(.footnote.bold())
                .foregroundColor(Color(red: 0.37, green: 0.52,
                                       blue: 0.95))
                .lineLimit(1)
        } else if message.isMember {
            Text(message.author)
                .font(.footnote.bold())
                .foregroundColor(Color(red: 0.17, green: 0.65,
                                       blue: 0.25))
                .lineLimit(1)
        } else {
            Text(message.author)
                .font(.footnote.bold())
                .foregroundColor(YTColor.secondaryText)
                .lineLimit(1)
        }
    }

    /// 応答のARGB整数色をColorへ
    private func argbColor(_ value: UInt32?) -> Color? {
        guard let value else { return nil }
        return Color(
            red: Double((value >> 16) & 0xFF) / 255,
            green: Double((value >> 8) & 0xFF) / 255,
            blue: Double(value & 0xFF) / 255,
            opacity: Double((value >> 24) & 0xFF) / 255)
    }

    /// 上のバー＋ヘッダーのドラッグ（プル）。コメント欄と同じ挙動で、
    /// 初期高さより下へ引いた分はパネル全体が指に追従して下がり、
    /// 大きく下げて離したら閉じる。埋め込み／右側パネルでは無効
    private var panelDragGesture: some Gesture {
        // 座標系はglobal必須（コメント欄と同じ理由。ローカルだと
        // パネルが動くたびに基準も動いて高さが振動する）
        DragGesture(minimumDistance: 4, coordinateSpace: .global)
            .onChanged { value in
                guard let defaultHeight else { return }
                if dragStartHeight == nil {
                    dragStartHeight = panelLayout.height ?? defaultHeight
                    dragStartOffset = panelLayout.offset
                }
                let base = dragStartHeight ?? defaultHeight
                let upper = maxHeight ?? defaultHeight
                let proposed = base - dragStartOffset
                    - value.translation.height
                var transaction = Transaction()
                transaction.animation = nil
                withTransaction(transaction) {
                    if proposed >= defaultHeight {
                        panelLayout.height = min(proposed, upper)
                        panelLayout.offset = 0
                    } else {
                        panelLayout.height = defaultHeight
                        panelLayout.offset = min(defaultHeight - proposed,
                                                  defaultHeight)
                    }
                }
            }
            .onEnded { _ in
                guard defaultHeight != nil else { return }
                dragStartHeight = nil
                dragStartOffset = 0
                if panelLayout.offset > 60 {
                    // offsetはリセットしない（コメント欄と同じ。
                    // 戻すと一瞬元の位置へ跳ねてから閉じる）。
                    // 閉じればビューごと破棄され、次回は初期位置で開く
                    onHide?()
                } else if panelLayout.offset > 0 {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        panelLayout.offset = 0
                    }
                }
            }
    }

    /// 最下部へスクロールする。初回だけアニメーション無しで
    /// 置いてから一覧を見せ、以降の新着は滑らかに追従する
    private func scrollToBottom(_ proxy: ScrollViewProxy, id: String) {
        if initialScrollDone {
            withAnimation(.easeOut(duration: 0.2)) {
                proxy.scrollTo("chatBottom", anchor: .bottom)
            }
            // レイアウト確定後にもう一度（追従遅れ防止）
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) {
                proxy.scrollTo("chatBottom", anchor: .bottom)
            }
        } else {
            proxy.scrollTo(id, anchor: .bottom)
            DispatchQueue.main.async { initialScrollDone = true }
        }
    }

    /// 自分で最下部付近まで戻ったら「新着あり」を消す
    private func hideNewButtonIfNearBottom() {
        if hasNewMessages, scrollTracker.isNearBottom {
            hasNewMessages = false
        }
    }

    private func switchMode(top: Bool) {
        guard let token = top ? topContinuation : allContinuation,
              token != (modeToken ?? initialContinuation) else {
            showingTop = top
            return
        }
        showingTop = top
        messages = []
        hasNewMessages = false
        scrollTracker.isNearBottom = true
        modeToken = token
    }

    /// チャットリプレイ：再生位置に合わせてメッセージを表示する。
    /// 取得は弾幕と共有する（LiveChatReplayHub）。シーク時の
    /// 取り直しはリセット通知で受け、こちらは表示件数の
    /// 追従だけを回す
    private func pollReplay(from start: String) async {
        let playerRef = player
        let id = LiveChatReplayHub.shared.subscribe(
            initialToken: start,
            position: { playerRef?.currentTime ?? 0 }
        ) { [self] batch, isReset in
            if isReset {
                messages = []
                replayVisibleCount = 0
                hasNewMessages = false
            }
            let known = Set(messages.map(\.id))
            messages += batch.filter { !known.contains($0.id) }
            messages.sort {
                ($0.offsetMs ?? 0) < ($1.offsetMs ?? 0)
            }
        }
        var lastPosition: Double = -1
        while !Task.isCancelled {
            // バックグラウンドでは追従を止める。復帰時は
            // 位置の跳びで新着扱いにならないようlastPosition
            // を合わせ直す
            if !AppVisibility.isActive {
                await AppVisibility.waitUntilActive()
                lastPosition = player?.currentTime ?? 0
                continue
            }
            let position = player?.currentTime ?? 0
            let positionMs = Int64(max(position, 0) * 1000)
            // シークで表示分が跳ぶのは新着ではない
            let seekJump = lastPosition >= 0
                && abs(position - lastPosition) > 10
            if seekJump { hasNewMessages = false }
            // 古い分は捨てる（後方シーク時は取り直すため問題ない）
            if messages.count > 600 {
                let drop = messages.count - 600
                messages = Array(messages.dropFirst(drop))
                replayVisibleCount = max(0, replayVisibleCount - drop)
            }
            let visible = messages.prefix {
                ($0.offsetMs ?? 0) <= positionMs
            }.count
            if visible != replayVisibleCount {
                if visible > replayVisibleCount {
                    scrollTracker.wasNearBottomAtGrowth =
                        scrollTracker.isNearBottom
                    scrollTracker.lastGrowthAt = Date()
                    if initialScrollDone, !seekJump,
                       !scrollTracker.isNearBottom {
                        hasNewMessages = true
                    }
                }
                replayVisibleCount = visible
            }
            lastPosition = position
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        LiveChatReplayHub.shared.unsubscribe(
            initialToken: start, id: id)
    }

    /// ライブチャット取得。弾幕と共有ポーリングする
    /// （LiveChatHub）。同じ初期トークンなら取得は1本で、
    /// 後から開いた場合は保持分が初回分として渡る
    private func poll(from start: String) async {
        let tracker = scrollTracker
        let id = LiveChatHub.shared.subscribe(
            initialToken: start
        ) { [self] batch, _, _ in
            // 新着で内容が伸びる前の追従状態と時刻を先に
            // 記録する（末尾センチネルの押し出し消失や、
            // 伸びた直後の距離判定と区別するため）
            let wasNearBottom = tracker.isNearBottom
            tracker.wasNearBottomAtGrowth = wasNearBottom
            tracker.lastGrowthAt = Date()
            let known = Set(messages.map(\.id))
            let fresh = batch.filter { !known.contains($0.id) }
            messages += fresh
            // 読書中に新着が来たら「新着あり」を出す
            if !fresh.isEmpty, initialScrollDone, !wasNearBottom {
                hasNewMessages = true
            }
            if messages.count > 300 {
                messages = Array(messages.suffix(300))
            }
        }
        // タスクが生きている間だけ購読する。モード切替・
        // パネルを閉じる等でタスクが終われば解除する
        // 上位モードで空のままなら全件モードへ自動切替
        var waited = 0
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            waited += 1
            if waited == 3, messages.isEmpty,
               showingTop ?? startsWithTop ?? true,
               let all = allContinuation, all != start {
                switchMode(top: false)
                break
            }
        }
        LiveChatHub.shared.unsubscribe(
            initialToken: start, id: id)
    }
}
