import SwiftUI
import UIKit
import Combine
import NaturalLanguage

/// インラインプレーヤーの寸法。縦画面は全幅16:9。
/// 横画面は全幅だと高さが画面高を超えてシークバーが
/// 画面外に出るため、下にコメントパネル分（200pt）を
/// 残せる高さまで縮め、幅も16:9で連動させる
private func inlinePlayerSize(_ geoSize: CGSize) -> CGSize {
    if geoSize.width > geoSize.height {
        let height = min(geoSize.width * 9.0 / 16.0,
                         max(geoSize.height - 200, 160))
        return CGSize(width: height * 16.0 / 9.0, height: height)
    }
    return CGSize(width: geoSize.width,
                  height: geoSize.width * 9.0 / 16.0)
}

/// 全画面回転・プルで枠を動かすプレーヤーだけを切り出したビュー。
/// 進行度はFullscreenTransitionStateだけが持ち、このビューと
/// PlayerViewだけが購読する
private struct UnifiedPlayerView: View {
    @EnvironmentObject private var session: PlaybackSession
    @ObservedObject var fullscreenTransition: FullscreenTransitionState
    let geo: GeometryProxy
    /// 横全画面のライブチャット吹き出しを出すか。吹き出し自体は
    /// 歯車と同じプレーヤー内コントロール層に置くため、
    /// 表示可否とタップ時の開閉だけを動画ページから渡す
    var showsFullscreenChatButton = false
    var onFullscreenChatTap: (() -> Void)? = nil
    /// 横全画面のライブチャット欄。設定パネルと同じ
    /// プレーヤー内層へ置くため、表示内容だけを渡す
    var fullscreenChatPanel: FullscreenLiveChatPanel? = nil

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
        // チャット欄の右端は従来の動画ページ側オーバーレイと
        // 同じ位置に保つ。プレーヤー内層は画面端基準のため、
        // geo右端から画面右端までの分を余白として渡す
        let fullscreenChatTrailingInset = max(
            0, fullSize.width - (origin.x + geo.size.width))

        // インライン配置（セーフエリア下の16:9。横画面は
        // 画面内に収まる寸法で中央寄せ）
        let inlineSize = inlinePlayerSize(geo.size)
        var frameWidth = inlineSize.width
        var frameHeight = inlineSize.height
        var frameX: CGFloat = (geo.size.width - inlineSize.width) / 2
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
            // 解除時は横画面のインライン寸法へ着地させる。
            // 入る時は回転途中の跳ね防止で従来通り短辺基準
            let inlineHeight = fullscreenTransition.entering
                ? shortSide * 9.0 / 16.0 : inlineSize.height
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
                : inlineSize.width
                    + (fullSize.width - inlineSize.width) * progress
            frameHeight = max(
                fullscreenTransition.entering
                    ? min(frameWidth * 9.0 / 16.0,
                          max(baseHeight, inlineHeight * pullScale))
                    : baseHeight, 1)
            // 着地位置はステータスバー表示中に記録したセーフエリアを
            // 使う。全画面中はステータスバー非表示でその場の値が
            // 変わり、インライン位置とずれてワープするため
            // 横のまま解除する時はインライン上端（geo原点）へ
            // 着地させる。縦画面のセーフエリアを使うと
            // その分下へずれて跳ねる
            let topInset = !fullscreenTransition.entering
                    && fullSize.width > fullSize.height
                ? origin.y
                : max(windowTopInset, session.portraitSafeTop)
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
                interfaceLandscape: fullSize.width > fullSize.height,
                showsFullscreenChatButton: showsFullscreenChatButton,
                onFullscreenChatTap: onFullscreenChatTap,
                fullscreenChatPanel: fullscreenChatPanel,
                fullscreenChatTrailingInset:
                    fullscreenChatTrailingInset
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
    /// 方向ロック。nil=未判定、true=横で確定、
    /// false=このドラッグでは横追従しない（縦優勢）。
    /// 一度決めたらドラッグ終了まで変えない（横スワイプ中に
    /// 指が縦へ逃げても追従が止まらないように）。
    /// 購読不要なので@Publishedにしない
    var swipeLockedHorizontal: Bool?
    /// 1ページ分を越えて引き過ぎた分の基準付け替え量。
    /// これが無いと、行き過ぎた分だけ指を戻しても
    /// カードが動かない死に区間になる
    var swipeRebase: CGFloat = 0
    /// 進行中ドラッグの開始位置。onEndedが来ないまま
    /// キャンセルされた場合に、次のドラッグの開始位置が
    /// 変わったことでロックと基準付け替えを捨てるため
    var swipeStartLocation: CGPoint?
}

/// ページャの横ずれ。isReplayCard側は1ページ分右に置く
private struct CommentPagerOffsetModifier: ViewModifier {
    @ObservedObject var pager: CommentPagerState
    let width: CGFloat
    let isReplayCard: Bool

    func body(content: Content) -> some View {
        let offset = -CGFloat(pager.page) * width + pager.drag
            + (isReplayCard ? width : 0)
        content
            .offset(x: offset)
            // 枠外へはみ出した側の端が枠内に残っても
            // タップを受けないよう、表示中ページだけ有効
            .allowsHitTesting(pager.page == (isReplayCard ? 1 : 0))
    }
}

/// コメント⇄チャットリプレイの固定枠（公式方式）。
/// 枠は一つで固定し、中身だけが枠内で横スライドする。
/// 外側余白（横12・縦6）の内側が枠の範囲
private struct CommentPagerFrameShape: Shape {
    func path(in rect: CGRect) -> Path {
        RoundedRectangle(cornerRadius: 12)
            .path(in: rect.insetBy(dx: 12, dy: 6))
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
    /// 詳細取得がオフラインで失敗した時の種別
    /// （true=オフラインモード、false=圏外、nil=失敗なし）。
    /// 復旧後も再試行できるよう、失敗時点の種別を保持する
    @State private var detailOfflineFailure: Bool?
    /// プレーヤー側にオフライン注意文が出ているか
    /// （下部に同じ表示を二重に出さないため）
    @State private var playerShowsOfflineNotice = false
    @ObservedObject private var offlineState = OfflineState.shared
    @State private var showDescription = false
    /// 下部スクロール位置（ミニから戻った時の復元用）
    @State private var pageScrollPosition = ScrollPosition()
    /// スクロール量の保持箱（@Stateにするとスクロールの
    /// たびにページ全体が再評価されるため箱で持つ）
    @State private var pageScrollBox = ScrollOffsetBox()
    @State private var showCommentsSheet = false
    /// スクロール位置の復元中か。復元が当たる前に
    /// 生成直後のoffset=0を拾って保存済み位置を
    /// 上書きしないためのガード
    @State private var restoringPageScroll = false
    // コメント表示状態・下書きはセッション側で保持する
    // （最小化でVideoViewが破棄されても戻れるように）

    @State private var isSubscribed = false
    @State private var subscribeTouched = false
    @State private var likeState = 0 // 0=なし 1=いいね 2=低評価
    /// いいね／低評価を自分で操作したか。詳細取得の完了が
    /// 操作後の表示を古い応答で上書きしないための照合用
    /// （登録側のsubscribeTouchedと同じ役割）
    @State private var likeTouched = false
    /// Return YouTube Dislikeの推定低評価数（取得前・失敗・OFFはnil）
    @State private var dislikeCount: Int64?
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

    /// 横全画面チャット欄の表示内容。欄自体は設定パネルと
    /// 同じプレーヤー内層で描くため、ここでは条件と値だけを
    /// まとめる（幅・開閉・下書きは従来通り）
    private func fullscreenChatPanel(
        width: CGFloat
    ) -> FullscreenLiveChatPanel? {
        // 解除アニメーション中（isFullscreenは着地までtrue）も
        // 全高で残さない。遷移開始のonChangeで閉じるのが主で、
        // これは取りこぼし時の保険
        guard session.isFullscreen, !session.fullscreenExiting,
              fullscreenChatOpen,
              let liveChatContinuation else { return nil }
        return FullscreenLiveChatPanel(
            initialContinuation: liveChatContinuation,
            topContinuation: liveChatTopContinuation,
            allContinuation: liveChatAllContinuation,
            startsWithTop: liveChatStartsWithTop,
            initialSendParams: liveChatSendParams,
            viewerCountText: current.viewCountText,
            isReplay: liveChatIsReplay,
            width: width,
            onHide: {
                withAnimation(.easeInOut(duration: 0.25)) {
                    fullscreenChatOpen = false
                }
            },
            externalDraft: session.chatDraftBox.binding)
    }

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
            let playerHeight = inlinePlayerSize(geo.size).height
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
                        if showsOfflineDetailNotice {
                            offlineDetailNotice
                        }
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
                .scrollPosition($pageScrollPosition)
                .onScrollGeometryChange(for: CGFloat.self) {
                    $0.contentOffset.y
                } action: { _, offset in
                    // 復元中は生成直後のoffset=0等で
                    // 保存済み位置を上書きしない
                    guard !restoringPageScroll else { return }
                    if abs(offset - pageScrollBox.offset) > 1 {
                        pageScrollBox.offset = offset
                        savePageUIState()
                    }
                }
                // 最小化ドラッグに連動して下部コンテンツがだんだん消える（公式方式。
                // 途中で一気に消えず、進行度いっぱいまで緩やかにフェード）。
                // 進行度はモディファイア側だけが購読し、ドラッグのたびに
                // 下部コンテンツ全体を再評価しない
                .modifier(PageTransitionFadeModifier(
                    transition: session.transition))
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .modifier(PageTransitionBackgroundModifier(
                transition: session.transition))
            .overlay(alignment: .top) {
                UnifiedPlayerView(
                    fullscreenTransition: session.fullscreenTransition,
                    geo: geo,
                    showsFullscreenChatButton:
                        !fullscreenChatOpen
                        && !session.fullscreenExiting
                        && liveChatContinuation != nil,
                    onFullscreenChatTap: {
                        withAnimation(.easeInOut(duration: 0.25)) {
                            fullscreenChatOpen = true
                        }
                    },
                    // 横全画面のライブチャット欄も、吹き出しと
                    // 同じく設定パネルと同じプレーヤー内層で描く
                    fullscreenChatPanel: fullscreenChatPanel(
                        width: min(340, geo.size.width * 0.42)))
            }
            // パネルはプレーヤーより前面に置く。横画面で
            // キーボードを開くと小さいパネルが上へ伸びるが、
            // プレーヤーが前面だと伸びた分（ハンドル・
            // ヘッダー・一覧上部）が映像の裏に隠れてしまう。
            // 通常時はパネル上端がプレーヤー下端で止まるため
            // 映像には被らない。全画面中は上の条件で描かず、
            // 全画面プレーヤーの操作も塞がない
            // コメント欄は公式同様、プレーヤーの下から出るパネル。
            // シートだとプレーヤーに被ってヘッダーが崩れることがあったため
            // 自前パネルにし、高さ変更は上のバーのドラッグだけに限定する。
            // 上端がプレーヤーの下端より上に行かないよう高さもそこで止める
            .overlay {
                if showCommentsSheet, !session.isFullscreen {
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
                                      },
                                      externalDraft:
                                          session.commentDraftBox.binding,
                                      externalReplyTarget:
                                          session.commentReplyBox.binding,
                                      externalRetained:
                                          session.commentsRetained)
                    .frame(maxWidth: 393)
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
                if showLiveChatSheet, !session.isFullscreen,
                   let liveChatContinuation,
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
                        },
                        externalDraft: session.chatDraftBox.binding)
                    .ytSheetContentWidth()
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
                if chatReplayShown, !session.isFullscreen, hasChatReplay,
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
                    .ytSheetContentWidth()
                    .frame(maxWidth: .infinity, maxHeight: .infinity,
                           alignment: .bottom)
                    .modifier(PageTransitionFadeModifier(
                        transition: session.transition,
                        hitTestingOnlyAtRest: true))
                    .ignoresSafeArea(.keyboard, edges: .bottom)
                    .transition(.move(edge: .bottom))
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
        // 全画面を解除したら横全画面チャット欄も閉じる
        // （再び横にしても開いたまま復活させない）。
        // 入る時も下部パネルを閉じる（counter側の取りこぼし保険）
        .onChange(of: session.isFullscreen) { _, fullscreen in
            if fullscreen {
                showCommentsSheet = false
                showLiveChatSheet = false
                chatReplayShown = false
            } else {
                fullscreenChatOpen = false
            }
        }
        // 全画面遷移の開始時点で畳む。isFullscreenは入る時は
        // 少し遅れてtrue、解除時は着地までtrueのままなので、
        // それだけ見ると下部パネルと入力欄が全画面の裏に残り
        // キーボードだけ前面に出たり、解除中も全画面チャット欄が
        // 全高で残って着地で突然消えたりする。下書きは
        // セッション側の保持箱に残るため、閉じても消えない。
        // ライブチャットは下部パネルと全画面欄の2つが同時に
        // 生きると下書きが分かれて上書き・消失・再送の元になるため、
        // ここで下部側を必ず落として1つだけにする
        .onChange(of: session.fullscreenTransitionCounter) { _, _ in
            withAnimation(.easeInOut(duration: 0.25)) {
                showCommentsSheet = false
                showLiveChatSheet = false
                chatReplayShown = false
                if session.fullscreenExiting {
                    fullscreenChatOpen = false
                }
            }
            // 入力欄が裏／消えた先に残ったままキーボードだけ
            // 前面に出ないよう、遷移開始で下ろす
            UIApplication.shared.sendAction(
                #selector(UIResponder.resignFirstResponder),
                to: nil, from: nil, for: nil)
        }
        .onAppear {
            // 別動画ならコメント状態・下書きを初期化する
            // （パネル復元より前に行う）
            session.prepareCommentsRetained(videoID: video.id)
            // 概要欄・パネル開閉・スクロール位置を復元する
            // （最小化でページが破棄されても状態を保つ）
            if let ui = session.pageUIState,
               ui.videoID == video.id {
                showDescription = ui.showDescription
                // パネルは排他。複数trueで保存されていたら、
                // 一番上に重なって見えていたものだけ残す
                // （リプレイ＞ライブチャット＞コメントの順）。
                // 残すと閉じた時に下のパネルが現れてしまう
                chatReplayShown = ui.chatReplayShown
                showLiveChatSheet = ui.showLiveChatSheet
                    && !ui.chatReplayShown
                showCommentsSheet = ui.showCommentsSheet
                    && !ui.chatReplayShown
                    && !ui.showLiveChatSheet
                pageScrollBox.offset = ui.scrollOffset
                if ui.scrollOffset > 0 {
                    // 内容が並んだ後に当てる（生成直後は
                    // 高さが足りず先頭へ丸められるため）。
                    // 下部コンテンツの透明期間（拡大後半まで）
                    // を過ぎてからもう一度当て直す
                    let target = ui.scrollOffset
                    restoringPageScroll = true
                    Task { @MainActor in
                        pageScrollPosition.scrollTo(y: target)
                        try? await Task.sleep(
                            nanoseconds: 700_000_000)
                        pageScrollPosition.scrollTo(y: target)
                        restoringPageScroll = false
                    }
                }
            }
            // 関連一覧は保持分を先に出し、再取得で差し替えない
            if upNext.isEmpty, session.currentVideo?.id == video.id,
               !session.upNext.isEmpty {
                upNext = session.upNext
            }
            // 詳細保持分があれば復元する（10分以内の間引き用。
            // チャットトークンもここで戻る）
            if detail == nil,
               let snapshot = session.detailSnapshot,
               snapshot.videoID == video.id,
               // 古い保持分（いいね・登録・チャットトークン等が
               // 変わっている可能性）は復元せず取り直す
               Date().timeIntervalSince(snapshot.fetchedAt) < 600 {
                detail = snapshot.detail
                channel = snapshot.channel
                comments = snapshot.comments
                if upNext.isEmpty {
                    upNext = snapshot.upNext
                }
                // 横全画面「その他の動画」欄はセッション側を
                // 読むため、保持分復元時も渡しておく。渡さないと
                // 詳細取得を省く経路で欄が読み込み中のままになる
                if session.currentVideo?.id == video.id,
                   session.upNext.isEmpty, !upNext.isEmpty {
                    session.upNext = upNext
                }
                commentsNextToken = snapshot.commentsNextToken
                // 自分で操作済みの分は保持分で上書きしない
                // （詳細取得完了時の照合と揃える）
                if !subscribeTouched {
                    isSubscribed = snapshot.isSubscribed
                }
                if !likeTouched {
                    likeState = snapshot.likeState
                }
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
                // コメント取得失敗回の保持分は、コメントだけ
                // 取り直す（詳細・概要はそのまま出す）
                commentsLoading = !snapshot.commentsFetched
            }
            if current.isLive, liveChatContinuation == nil,
               !detailLoading {
                Task { await loadDetails() }
            }
        }
        .onDisappear { savePageUIState() }
        .onChange(of: showDescription) { _, _ in savePageUIState() }
        .onChange(of: showCommentsSheet) { _, _ in savePageUIState() }
        .onChange(of: showLiveChatSheet) { _, _ in savePageUIState() }
        .onChange(of: chatReplayShown) { _, _ in savePageUIState() }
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
        .onReceive(NotificationCenter.default.publisher(
            for: .ytDeArrowSettingChanged)) { _ in
            dearrowTitle = DeArrowStore.shared.title(for: video.id)
        }
        .task(id: video.id) {
            // 自動画のDeArrowタイトルだけ個別に待つ（ストア全体の
            // 購読をやめた代わり。詳細取得の遅延とは独立に進める）
            // 低評価数も同じタスクで並行取得する（OFF・失敗はnilのまま）
            async let fetchedDislikes =
                ReturnDislike.count(videoID: video.id)
            dearrowTitle = DeArrowStore.shared.title(for: video.id)
            if await DeArrowStore.shared.entry(for: video.id) != nil,
               !Task.isCancelled {
                dearrowTitle = DeArrowStore.shared.title(for: video.id)
            }
            if let count = await fetchedDislikes,
               !Task.isCancelled {
                dislikeCount = count
            }
        }
        .onReceive(session.player.$ended) { ended in
            // 自動再生：終了後少し待って次の動画へ（公式方式）。
            // 動画ページが全面表示中の時だけ始める
            guard ended, Settings.autoplayNext,
                  session.player.currentVideoID == video.id,
                  session.presentedVideo?.id == video.id,
                  !session.isMinimizing,
                  let next = upNext.first else { return }
            Task {
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                // 待機中に閉じる／最小化する／別の動画へ
                // 移った場合は開かない。このTaskはビューが
                // 消えてもキャンセルされないため、表示状態を
                // ここで再確認する（最小化遷移中は
                // presentedVideoが残るのでisMinimizingも見る）
                guard session.player.ended,
                      session.player.currentVideoID == video.id,
                      session.currentVideo?.id == video.id,
                      session.presentedVideo?.id == video.id,
                      !session.isMinimizing,
                      !session.isMusicTrack,
                      Settings.autoplayNext,
                      // チャンネル等の遷移先を見ている間、
                      // コメント／チャット入力中（下書き・
                      // 返信先が残っている場合含む）、保存
                      // シート・保存確認・アラート表示中は
                      // 割り込まない。この回は自動再生せず、
                      // 下書きを消さない（次は手動で開く）
                      path.isEmpty,
                      !showCommentsSheet,
                      !showLiveChatSheet,
                      !chatReplayShown,
                      !fullscreenChatOpen,
                      !showSaveSheet,
                      downloadPlan == nil,
                      !preparingDownload,
                      alertMessage == nil,
                      session.commentDraftBox.text
                          .trimmingCharacters(
                              in: .whitespacesAndNewlines)
                          .isEmpty,
                      session.chatDraftBox.text
                          .trimmingCharacters(
                              in: .whitespacesAndNewlines)
                          .isEmpty,
                      session.commentReplyBox.target == nil
                else { return }
                session.open(next)
            }
        }
        .onReceive(session.player.$errorMessage) { error in
            // プレーヤー側の注意文判定（PlayerViews）と同じ条件。
            // 出ている間は下部のオフライン表示を出さない
            let text = error ?? ""
            playerShowsOfflineNotice =
                session.player.currentVideoID == video.id
                && (text.contains("オフライン")
                    || text.lowercased().contains("offline"))
        }
        .onChange(of: session.danmakuOn) { _, on in
            Settings.danmakuEnabled = on
            if on {
                Task {
                    guard session.currentVideo?.id == video.id,
                          !session.isMusicTrack else { return }
                    await session.danmaku.load(
                        videoID: video.id,
                        timedToken: timedToken,
                        fallbackToken: commentsToken,
                        sortTokens: commentsSortTokens,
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
                .ytSheetContentWidth()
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
                    AvatarStackView(
                        urls: (current.collaborators ?? [])
                            .compactMap(\.avatarURL),
                        fallbackURL: channel?.avatarURL
                            ?? current.channelAvatarURL,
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
                    .accessibilityLabel(L("いいね"))
                    .accessibilityAddTraits(
                        likeState == 1 ? .isSelected : [])
                    Rectangle()
                        .fill(Color(white: 0.35))
                        .frame(width: 1, height: 18)
                    Button {
                        Task { await toggleLike(2) }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: likeState == 2
                                  ? "hand.thumbsdown.fill"
                                  : "hand.thumbsdown")
                            if let dislikeCount {
                                Text(Format.compactCount(dislikeCount))
                                    .font(.footnote.bold())
                            }
                        }
                        .foregroundColor(YTColor.primaryText)
                        .padding(.leading, 10)
                        .padding(.trailing, 14)
                        .padding(.vertical, 8)
                    }
                    .accessibilityLabel(L("低評価"))
                    .accessibilityAddTraits(
                        likeState == 2 ? .isSelected : [])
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
                // 最下部右下の^で折りたたむ
                HStack {
                    Spacer()
                    Button {
                        withAnimation {
                            showDescription = false
                        }
                    } label: {
                        Image(systemName: "chevron.up")
                            .font(.subheadline.bold())
                            .foregroundColor(
                                YTColor.primaryText)
                            .frame(width: 32, height: 32)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L("概要欄を閉じる"))
                }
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
            // パネルは排他（閉じた時に下のパネルを出さない）
            showCommentsSheet = false
            showLiveChatSheet = false
            chatReplayShown = true
            commentPager.drag = 0
        }
    }

    /// チャットリプレイ側の中身。枠は固定側が描くので
    /// 背景は持たず、押すとリプレイが開く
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

    /// 公式同様、配信終了後は枠が一つで固定され、
    /// コメントプレビューと「チャットのリプレイ」の
    /// 中身だけが枠内で横スライドして切り替わる。
    /// 右上の丸印インジケータも固定表示
    @ViewBuilder
    private func commentSwipeContainer<Content: View>(
        @ViewBuilder content: () -> Content) -> some View {
        if hasChatReplay {
            // 移動量は固定枠の内幅（外側余白の横12×2を引く）
            let width = max(0, (commentPagerWidth > 0
                ? commentPagerWidth
                : UIScreen.main.bounds.width) - 24)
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
            // 枠は固定で一つだけ描き、中身は枠の形で
            // 切り抜く（背景ごと滑らせない）
            .background {
                CommentPagerFrameShape()
                    .fill(YTColor.surfaceDim)
            }
            .clipShape(CommentPagerFrameShape())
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
                        if commentPager.swipeStartLocation
                            != value.startLocation {
                            commentPager.swipeStartLocation =
                                value.startLocation
                            commentPager.swipeLockedHorizontal = nil
                            commentPager.swipeRebase = 0
                        }
                        // 方向ロック：最初に横／縦どちらが優勢かで
                        // このドラッグの扱いを固定する（Music詳細の
                        // 戻りスワイプと同じ1.15倍判定。判定が付く
                        // までは追従しない）。横で確定したら、途中で
                        // 指が縦へ逃げても追従を止めない。縦で確定
                        // したらこのドラッグでは横追従しない
                        if commentPager.swipeLockedHorizontal == nil {
                            let horizontal = abs(value.translation.width)
                            let vertical = abs(value.translation.height)
                            if horizontal > vertical * 1.15 {
                                commentPager.swipeLockedHorizontal = true
                            } else if vertical > horizontal * 1.15 {
                                commentPager.swipeLockedHorizontal = false
                            } else {
                                return
                            }
                        }
                        guard commentPager.swipeLockedHorizontal == true
                        else { return }
                        commentSwipeMoved = true
                        // 端のページでは外側へ引けないようにする。
                        // 1ページ分を越えて引き過ぎたら基準を
                        // 付け替え、指を戻した瞬間から追従を
                        // 再開させる（行き過ぎ分の死に区間を無くす）。
                        // 外側（原点の向こう）への引き過ぎは付け替え
                        // ない。付け替えると原点へ戻しただけで
                        // 反対側へ動き出してしまうため
                        let raw = value.translation.width
                            + commentPager.swipeRebase
                        if commentPager.page == 0 {
                            if raw < -width {
                                commentPager.swipeRebase += -width - raw
                            } else if raw > 0 {
                                // 付け替え分だけ原点側へ戻す
                                // （0を越えて負にはしない）
                                commentPager.swipeRebase = max(
                                    0, commentPager.swipeRebase - raw)
                            }
                            commentPager.drag = min(0, max(-width, raw))
                        } else {
                            if raw > width {
                                commentPager.swipeRebase += width - raw
                            } else if raw < 0 {
                                commentPager.swipeRebase = min(
                                    0, commentPager.swipeRebase - raw)
                            }
                            commentPager.drag = max(0, min(width, raw))
                        }
                    }
                    .onEnded { value in
                        if commentSwipeMoved {
                            commentSwipeEndedAt = Date()
                        }
                        commentSwipeMoved = false
                        // 確定判定は方向ロック後の実効量で行う
                        // （基準付け替え分を反映し、縦で確定した
                        // ドラッグではページを変えない）
                        let wasHorizontal =
                            commentPager.swipeLockedHorizontal == true
                        let effective = commentPager.drag
                        let predicted = value.predictedEndTranslation.width
                            + commentPager.swipeRebase
                        commentPager.swipeLockedHorizontal = nil
                        commentPager.swipeRebase = 0
                        commentPager.swipeStartLocation = nil
                        let threshold = width * 0.25
                        var target = commentPager.page
                        if wasHorizontal, commentPager.page == 0,
                           effective < -threshold
                            || predicted < -width * 0.5 {
                            target = 1
                        } else if wasHorizontal, commentPager.page == 1,
                                  effective > threshold
                                    || predicted > width * 0.5 {
                            target = 0
                        }
                        withAnimation(.easeInOut(duration: 0.25)) {
                            commentPager.page = target
                            commentPager.drag = 0
                        }
                    })
        } else {
            // リプレイが無い時も同じ固定枠だけ描く
            content()
                .background {
                    CommentPagerFrameShape()
                        .fill(YTColor.surfaceDim)
                }
        }
    }

    /// 詳細が取れず関連・コメントが空のままの時だけ出す。
    /// プレーヤー側のオフライン注意文とは二重に出さない
    private var showsOfflineDetailNotice: Bool {
        detailOfflineFailure != nil
            && detail == nil
            && upNext.isEmpty
            && comments.isEmpty
            && !playerShowsOfflineNotice
    }

    /// Musicホーム・検索と同じ形のオフライン表示
    /// （wifi.slash＋見出し＋説明＋再試行）
    private var offlineDetailNotice: some View {
        OfflineNoticeView(
            offlineMode: detailOfflineFailure ?? false,
            onRetry: { Task { await loadDetails() } })
            .frame(maxWidth: .infinity)
            .padding(.vertical, 24)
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
                    // パネルは排他（閉じた時に下のパネルを出さない）
                    showCommentsSheet = false
                    chatReplayShown = false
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
                    CommentPreviewRowView(comments: comments)
                }
                .padding(12)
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
                        // パネルは排他（閉じた時に下のパネルを出さない）
                        showLiveChatSheet = false
                        chatReplayShown = false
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
        // 送信前から立てる。送信中に詳細取得が完了しても
        // 古い応答で操作結果を上書きさせない
        likeTouched = true
        let newState = (likeState == target) ? 0 : target
        let action: InnerTubeData.RateAction =
            newState == 0 ? .remove : (newState == 1 ? .like : .dislike)
        if await api.rate(videoID: current.id, action: action) {
            // 推定低評価数も自分の操作分だけ即時反映する
            if let count = dislikeCount {
                if newState == 2, likeState != 2 {
                    dislikeCount = count + 1
                } else if newState != 2, likeState == 2 {
                    dislikeCount = max(0, count - 1)
                }
            }
            likeState = newState
            // 詳細保持分にも反映し、開き直した時に
            // 操作前の状態へ戻らないようにする
            if session.detailSnapshot?.videoID == video.id {
                session.detailSnapshot?.likeState = newState
            }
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
            if session.detailSnapshot?.videoID == video.id {
                session.detailSnapshot?.isSubscribed = target
            }
        } else {
            alertMessage = L("操作に失敗しました。ログイン状態を確認してください。")
        }
        actionBusy = false
    }

    // MARK: - 読み込み

    /// 概要欄・パネル開閉・スクロール位置をセッションへ保存
    private func savePageUIState() {
        session.pageUIState = VideoPageUIState(
            videoID: video.id,
            showDescription: showDescription,
            showCommentsSheet: showCommentsSheet,
            showLiveChatSheet: showLiveChatSheet,
            chatReplayShown: chatReplayShown,
            scrollOffset: pageScrollBox.offset)
    }

    private func loadDetails() async {
        await loadDetails(retry: 0)
    }

    private func loadDetails(retry: Int) async {
        // 取得中に別動画へ移ったら結果を捨てる。非構造化Task
        // 経路（再試行・ライブ入口タップ等）はビューが消えても
        // キャンセルされず、遅れて完了した古い動画の取得が
        // 新動画の保持分（detailSnapshot）・関連・弾幕を
        // 上書きしてしまうため、各awaitの後で照合する
        func stillCurrent() -> Bool {
            !Task.isCancelled
                && session.currentVideo?.id == video.id
                && !session.isMusicTrack
        }
        guard stillCurrent() else { return }
        // 同じ動画の詳細を10分以内に取得済みで保持分を
        // 復元できている場合は取得を省く（通信と差し替え削減）
        if retry == 0, detail != nil, !upNext.isEmpty,
           let snapshot = session.detailSnapshot,
           snapshot.commentsFetched,
           snapshot.videoID == video.id,
           Date().timeIntervalSince(snapshot.fetchedAt) < 600 {
            if session.currentVideo?.id == video.id,
               session.upNext.isEmpty {
                session.upNext = upNext
            }
            detailOfflineFailure = nil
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
        // チャット欠落の再試行は180秒キャッシュを
        // 読むと同じ応答になるため、再試行だけ取り直す
        guard let page = try? await api.watch(
            videoID: video.id, forceRefresh: retry > 0) else {
            guard stillCurrent() else { return }
            // 失敗時も読み込み中表示を残さない。
            // オフライン起因なら無言で空にせず表示を出す
            // （通常の失敗は従来通り無言）
            detailOfflineFailure = offlineState.isOffline
                ? Settings.offlineModeEnabled : nil
            detailLoading = false
            commentsLoading = false
            return
        }
        guard stillCurrent() else { return }
        detailOfflineFailure = nil
        if let fetched = page.video {
            var merged = fetched
            if merged.thumbnailURL == nil { merged.thumbnailURL = video.thumbnailURL }
            if merged.channelAvatarURL == nil { merged.channelAvatarURL = video.channelAvatarURL }
            if merged.collaborators == nil { merged.collaborators = video.collaborators }
            if merged.channelID.isEmpty { merged.channelID = video.channelID }
            if merged.channelTitle.isEmpty { merged.channelTitle = video.channelTitle }
            if merged.title.isEmpty { merged.title = video.title }
            // watch応答で拾えない形でも入口カード側の判定を落とさない
            merged.isMembersOnly = merged.isMembersOnly
                || video.isMembersOnly
                || detail?.isMembersOnly == true
            // watch応答のVideoItemはisLive未設定（常にfalse）のため、
            // フィード側の判定と、リプレイでないチャットトークンの
            // 有無で引き継ぐ。これが無いとdetail差し替え後に
            // current.isLiveがfalseへ落ち、コメント取得が終わって
            // 空と分かるまでライブカードが出なかった。
            // 前回detailの判定と保持済みの非リプレイトークンでも
            // 維持する（チャット情報の無い応答が1回返っただけで
            // 入口がコメント枠へ戻らないよう、トークン保持と対に
            // する）。リプレイ判定が返った時だけライブ扱いを落とす
            let retainedLive = !liveChatIsReplay
                && (detail?.isLive == true
                    || liveChatContinuation != nil)
            merged.isLive = !page.liveChatIsReplay
                && (video.isLive || retainedLive
                    || page.liveChatContinuation != nil)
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
        // 自分で登録／解除した後は、取得開始時点の古い応答で
        // 上書きしない（下の二次確認も同じ照合を持つ）
        if !subscribeTouched {
            isSubscribed = page.isSubscribed
        }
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
                   session.currentVideo?.id == video.id,
                   current.channelID == subscribedChannelID {
                    isSubscribed = true
                }
            }
        }
        if !likeTouched {
            likeState = page.likeState
        }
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
        } else if page.liveChatIsReplay {
            // トークンが取れなくてもリプレイ判定だけは反映する
            // （isLiveを落としたのにライブ枠が残らないように）
            liveChatIsReplay = true
        }
        // ライブなのにチャット情報が無い応答は、少し待って
        // 取り直す（最大3回）
        if current.isLive, liveChatContinuation == nil, retry < 3 {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard stillCurrent() else { return }
            await loadDetails(retry: retry + 1)
            return
        }
        // リプレイパネルは開いたままにする（ミニから戻った時の
        // 復元や再取得で閉じない）。ページャだけ初期化する
        if !chatReplayShown {
            commentPager.page = 0
            commentPager.drag = 0
        }
        // コメント取得と弾幕取得は並行（直列だと弾幕開始が遅れる）
        let danmakuTask: Task<Void, Never>? =
            session.danmakuOn && stillCurrent()
            ? Task {
                // 開始直前に別動画へ移っていたら古い動画の
                // 弾幕で上書きしない
                guard session.currentVideo?.id == video.id,
                      !session.isMusicTrack else { return }
                await session.danmaku.load(
                    videoID: video.id,
                    timedToken: timedToken,
                    fallbackToken: commentsToken,
                    sortTokens: commentsSortTokens,
                    liveChatContinuation: liveChatContinuation,
                    isReplay: liveChatIsReplay,
                    player: session.player)
            }
            : nil
        var commentsFetched = page.commentsContinuation == nil
        if let token = page.commentsContinuation,
           let fetched = try? await api.commentsPage(continuation: token) {
            guard stillCurrent() else { return }
            commentsFetched = true
            comments = fetched.comments
            commentsNextToken = fetched.continuation
            commentsSortTokens = fetched.sortTokens
                ?? commentsSortTokens
            if let count = fetched.commentCount {
                detail?.commentCount = count
            }
        }
        // 保持分は新動画の分を上書きしないよう、保存直前にも照合
        guard stillCurrent() else { return }
        commentsLoading = false
        // コメント取得に失敗した回も詳細・概要は保存する
        // （戻った時に下部が空にならないよう）。ただし
        // commentsFetched=falseとして、再取得は省かない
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
            liveChatSendParams: liveChatSendParams,
            commentsFetched: commentsFetched)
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
        // 完全透明の間もColor.clearへ差し替えない。差し替えると
        // 配下が破棄・再生成され、スクロール位置・コメントの
        // チップ選択・返信展開・ライブチャットの表示状態が
        // 初期化されてしまう。透明化＋タッチ無効で残す。
        // 条件分岐でcontentの置き場所を変えると同一性が変わって
        // 同じく再生成されるため、単一のチェーンで値だけ変える
        let hidden = flags.isFadeTransition
            ? flags.openProgress == 0
            : drag.value >= 0.25
                || flags.openProgress == 0
                || flags.lowerContentDeferred
        // フェード遷移（遷移アニメーションOFF）：位置は
        // 動かさず、ページ全体のフェードに任せる
        // （ここでも薄くすると二重にフェードする）
        let opacity = hidden ? 0.0
            : flags.isFadeTransition
                ? Double(flags.openProgress)
                : (1.0 - min(drag.value * 4.0, 1.0))
                    * Double(flags.openProgress)
        content
            .opacity(opacity)
            .offset(y: flags.isFadeTransition
                    ? 0 : drag.value * 60)
            .allowsHitTesting(!hidden
                              && (!hitTestingOnlyAtRest
                                  || drag.value == 0))
            .accessibilityHidden(hidden)
    }
}

/// 最小化ドラッグに連動する動画ページ背景のフェード（同上）
private struct PageTransitionBackgroundModifier: ViewModifier {
    @ObservedObject private var drag: PageDragProgressState
    @ObservedObject private var flags: PageTransitionFlagsState

    init(transition: PageTransitionState) {
        _drag = ObservedObject(wrappedValue: transition.drag)
        _flags = ObservedObject(wrappedValue: transition.flags)
    }

    func body(content: Content) -> some View {
        // フェード遷移ではページ全体が薄れるため、背景は
        // 先に消さずそのままにする（二重フェード防止）
        content.background(YTColor.background.opacity(
            flags.isFadeTransition
                ? 1.0 : 1.0 - min(drag.value * 3.0, 1.0)))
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
    // 秒は00〜59、時:分:秒の分も00〜59。分:秒の分は
    // 90:00のような表記があるため2桁まで許す。数字や
    // コロンに隣接する並び（比率・版数等）は拾わない
    private static let timeRegex = try? NSRegularExpression(
        pattern: "(?<![0-9:])(?:[0-9]{1,3}:[0-5][0-9]"
            + "|[0-9]{1,2}):[0-5][0-9](?![0-9:])")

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
            if mention.externalURL != nil {
                let label = mention.text
                    .trimmingCharacters(
                        in: .whitespacesAndNewlines)
                if label.hasPrefix("#")
                    || label.hasPrefix("http://")
                    || label.hasPrefix("https://")
                    || label.hasPrefix("www.")
                    || label.contains("://") {
                    continue
                }
            }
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
            if link.mention != nil {
                // 公式のリンクチップ風に、背景ピル＋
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
    /// プラットフォーム判定表（ドメイン・文字アイコン・
    /// 描画アイコン）。文字版と画像版で共用する
    private static var platforms:
        [(domains: [String], glyph: String,
          image: () -> UIImage)] {
        [
            (["x.com", "twitter.com"], "𝕏", { xIconImage }),
            (["instagram.com"], "◎", { instagramIconImage }),
            (["tiktok.com"], "♪", { tiktokIconImage }),
            (["twitch.tv"], "▣", { twitchIconImage }),
            (["github.com"], "◐", { githubIconImage }),
            (["discord.com", "discord.gg"], "💬",
             { discordIconImage }),
            (["facebook.com"], "f", { facebookIconImage }),
            (["nicovideo.jp"], "n", { niconicoIconImage }),
            (["pixiv.net"], "P", { pixivIconImage }),
            (["youtube.com", "youtu.be"], "▶",
             { youtubeIconImage }),
        ]
    }

    private static func platform(
        for url: URL)
        -> (domains: [String], glyph: String,
            image: () -> UIImage)? {
        // チャンネルメンションのチップ用
        if url.scheme == "ytlite-channel" {
            return platforms.last
        }
        let host = url.host?.lowercased() ?? ""
        return platforms.first { platform in
            platform.domains.contains {
                host == $0 || host.hasSuffix("." + $0)
            }
        }
    }

    static func platformIcon(
        for url: URL) -> String {
        platform(for: url)?.glyph ?? "↗"
    }

    /// Twitch。円形画像
    static let twitchIconImage: UIImage = {
        let data = Data(base64Encoded:
            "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")!
        return UIImage(data: data)!
    }()

    /// Facebookの青丸＋白fアイコン（1回だけ生成）。
    /// 文字「f」の代わりにチップへ添付する
    static let facebookIconImage: UIImage = {
        let side: CGFloat = 48
        let format = UIGraphicsImageRendererFormat.default()
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(
            size: CGSize(width: side, height: side),
            format: format)
        return renderer.image { _ in
            // 24×24の座標系で形を作って拡大する
            let scale = side / 24
            func point(_ x: CGFloat,
                       _ y: CGFloat) -> CGPoint {
                CGPoint(x: x * scale, y: y * scale)
            }
            // 青丸 #1877F2
            UIColor(red: 24.0 / 255.0,
                    green: 119.0 / 255.0,
                    blue: 242.0 / 255.0,
                    alpha: 1).setFill()
            UIBezierPath(ovalIn: CGRect(
                x: 0, y: 0,
                width: side, height: side)).fill()
            // 白いf
            let f = UIBezierPath()
            f.move(to: point(16.5, 21))
            f.addLine(to: point(16.5, 14))
            f.addLine(to: point(18.9, 14))
            f.addLine(to: point(19.3, 11))
            f.addLine(to: point(16.5, 11))
            f.addLine(to: point(16.5, 9.1))
            f.addCurve(to: point(18.1, 7.6),
                       controlPoint1: point(16.5, 8.2),
                       controlPoint2: point(17.0, 7.6))
            f.addLine(to: point(19.5, 7.6))
            f.addLine(to: point(19.5, 4.9))
            f.addCurve(to: point(17.2, 4.8),
                       controlPoint1: point(19.2, 4.9),
                       controlPoint2: point(18.3, 4.8))
            f.addCurve(to: point(13.3, 8.8),
                       controlPoint1: point(14.9, 4.8),
                       controlPoint2: point(13.3, 6.2))
            f.addLine(to: point(13.3, 11))
            f.addLine(to: point(11, 11))
            f.addLine(to: point(11, 14))
            f.addLine(to: point(13.3, 14))
            f.addLine(to: point(13.3, 21))
            f.close()
            UIColor.white.setFill()
            f.fill()
        }.withRenderingMode(.alwaysOriginal)
    }()

    /// Xの黒丸＋白𝕏アイコン（1回だけ生成）。
    /// 文字「𝕏」の代わりにチップへ添付する
    static let xIconImage: UIImage = {
        let side: CGFloat = 48
        let format = UIGraphicsImageRendererFormat.default()
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(
            size: CGSize(width: side, height: side),
            format: format)
        return renderer.image { _ in
            // 黒丸
            UIColor.black.setFill()
            UIBezierPath(ovalIn: CGRect(
                x: 0, y: 0,
                width: side, height: side)).fill()
            // 白いX。24×24の座標系で形を作って
            // 黒丸の中に収まるよう縮小して配置する
            let inset = side * 0.24
            let scale = (side - inset * 2) / 24
            func point(_ x: CGFloat,
                       _ y: CGFloat) -> CGPoint {
                CGPoint(x: inset + x * scale,
                        y: inset + y * scale)
            }
            let path = UIBezierPath()
            path.move(to: point(18.9, 2))
            path.addLine(to: point(22, 2))
            path.addLine(to: point(15.2, 9.8))
            path.addLine(to: point(23.2, 22))
            path.addLine(to: point(16.9, 22))
            path.addLine(to: point(12, 15.6))
            path.addLine(to: point(6.4, 22))
            path.addLine(to: point(3.2, 22))
            path.addLine(to: point(10.5, 13.7))
            path.addLine(to: point(2.8, 2))
            path.addLine(to: point(9.2, 2))
            path.addLine(to: point(13.6, 7.9))
            path.close()
            path.move(to: point(17.8, 20))
            path.addLine(to: point(19.5, 20))
            path.addLine(to: point(7.1, 3.9))
            path.addLine(to: point(5.3, 3.9))
            path.close()
            path.usesEvenOddFillRule = true
            UIColor.white.setFill()
            path.fill()
        }.withRenderingMode(.alwaysOriginal)
    }()

    /// 描画アイコンがあるプラットフォームの画像。
    /// iconURLの画像が取れない時の代用
    static func platformIconImage(
        for url: URL) -> UIImage? {
        platform(for: url)?.image()
    }

    /// 48ptの描画アイコン生成の共通部
    private static func drawnIcon(
        _ draw: (CGFloat) -> Void) -> UIImage {
        let side: CGFloat = 48
        let format = UIGraphicsImageRendererFormat.default()
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(
            size: CGSize(width: side, height: side),
            format: format)
        return renderer.image { _ in
            draw(side)
        }.withRenderingMode(.alwaysOriginal)
    }

    /// Instagram。グラデーション角丸四角＋
    /// 白い枠・円・点（1回だけ生成）
    static let instagramIconImage: UIImage = {
        let data = Data(base64Encoded:
            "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")!
        return UIImage(data: data)!
    }()

    /// TikTok。円形画像
    static let tiktokIconImage: UIImage = {
        let data = Data(base64Encoded:
            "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")!
        return UIImage(data: data)!
    }()

    /// GitHub。公式形を円にくり抜いた画像
    static let githubIconImage: UIImage = {
        let data = Data(base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAAIAAAACACAYAAADDPmHLAAAD5UlEQVR4nO2d25KbMBBE5VT+/5fJS6h1iDEIzaWlOed5S6h7WgMIvLQGAAAAAAAAAFV4ZU/Ag23btterW9qSXlyxgujNefwVPDplRnHeBb9iRs9OmUVMdtHPmMW/U9QFqBb+iLqPp6hOfJbCH1H18xS1Cc9a+CNqvp6iMtFVCn9Exd9TfmVPoK1b/NYm0JaZUHlzjJHsBlkdoFrxWxPVHJ1KSRMSkOkGkR2A4v8g40VUAGQECyHhSUQAJISKku6NdwDSBU5AqkeeFyOXwrbt/z958BxfiqOmDj0pwr0OeivVnwLwzixhMNQRLtjjgCbFf0c1CE4aQsX+Nh7P5Xy2G60ShJ7CPxm+BYbAOgCuZAfBufApWDp52x0LI7+F4On4HmPeHf/Tnw8fMPAgXe5YraTdUK+VaT2+4pvKUwdgNh6eulxDYLERVLOaizAaAIrvj6vHCm8EQSIjAWD1x+HmdUoHUNnQiURV89MAsPrjcfE87RpAdUVU40kAWP15mHuf1gGqbgap0RsAk6pVLL6hZlPzwjtAxeLvKGpnI6g4PQEYjq/iCojGyAMzI+kAxQkLAKv/ByUv7gZAZ8ZgCqeAJAy6gMmiDAmAUsuDf6EDFIcAFMc9ALT/cxS8oQMU504A8mMKZwzXhg5QHAJQHAJQHAJQHAJQHAJQHAJQHAJQHPcA8AOQcxS8oQMUhwAU504AhvuUQqtblGFj6QBJqCyKsACoCFZAyQs6QHFCA6CU/CzUPKADFCc8AGorIBJj7SaD3Q2A7cwLhkBVM/8jKABlranXAMrGWKGusScALkrUDRrBUZvZwL0D+X4qQ+CHEhYEhNrsAFK3gSt0g9k0PJltyDKdrRsEFj79XrL70zAj5qgHIWHFpwegtYcfhWxtjTAktnnzA7sFoLXvBbMwMSoQQud1mQC0JhKCq2OMIFT41pxuw1NfClVp6ZUZCcD9b6FqraTbCAXUzcD0N4JGTRYq0pSMBsAkmRTxK/LfDTQ5FRCCj7ifO6W2grdtIwjBWAXA9ILwbhAWD0vIlbPl5+Nfzfg5weIF/kbYbRPfDdQj1BzrACy/N7AaHh2AEDwn3BCvUwAh6CfFCM9rgK4QFA9Cmnjvi8AuYUWDkCo46uBD93PH28E9JBG3ic6BTE975ARcquUdghle7R7BciPoil1w2d2dv0gUfidjI0jKgGDktGc9DJIzIgBJzZGngCNVTgmShd9ReBwsbdAg8toyO8A7q3UD+cLvKHSAd15NyLxX/z2g1PzvoD7Zq47wcf7bg82Bi2I/mscMzDLxTwWInrvCHAAAAAAAAAAAAAAAAAAAAAAAAADO+AMXS+vkFaK48gAAAABJRU5ErkJggg==")!
        return UIImage(data: data)!
    }()

    /// Discord。紫＋白いコントローラー型簡略形
    /// （1回だけ生成）
    static let discordIconImage: UIImage = drawnIcon { side in
        // #5865F2
        UIColor(red: 88.0 / 255.0,
                green: 101.0 / 255.0,
                blue: 242.0 / 255.0,
                alpha: 1).setFill()
        UIBezierPath(ovalIn: CGRect(
            x: 0, y: 0,
            width: side, height: side)).fill()
        // 白い形
        UIColor.white.setFill()
        let shape = UIBezierPath()
        shape.move(to: CGPoint(x: side * 0.24,
                               y: side * 0.34))
        shape.addQuadCurve(
            to: CGPoint(x: side * 0.76,
                        y: side * 0.34),
            controlPoint: CGPoint(x: side * 0.50,
                                  y: side * 0.24))
        shape.addQuadCurve(
            to: CGPoint(x: side * 0.82,
                        y: side * 0.68),
            controlPoint: CGPoint(x: side * 0.84,
                                  y: side * 0.50))
        shape.addQuadCurve(
            to: CGPoint(x: side * 0.68,
                        y: side * 0.74),
            controlPoint: CGPoint(x: side * 0.78,
                                  y: side * 0.76))
        shape.addQuadCurve(
            to: CGPoint(x: side * 0.58,
                        y: side * 0.66),
            controlPoint: CGPoint(x: side * 0.62,
                                  y: side * 0.72))
        shape.addLine(to: CGPoint(x: side * 0.42,
                                  y: side * 0.66))
        shape.addQuadCurve(
            to: CGPoint(x: side * 0.32,
                        y: side * 0.74),
            controlPoint: CGPoint(x: side * 0.38,
                                  y: side * 0.72))
        shape.addQuadCurve(
            to: CGPoint(x: side * 0.18,
                        y: side * 0.68),
            controlPoint: CGPoint(x: side * 0.22,
                                  y: side * 0.76))
        shape.addQuadCurve(
            to: CGPoint(x: side * 0.24,
                        y: side * 0.34),
            controlPoint: CGPoint(x: side * 0.16,
                                  y: side * 0.50))
        shape.close()
        shape.fill()
        // 目
        UIColor(red: 88.0 / 255.0,
                green: 101.0 / 255.0,
                blue: 242.0 / 255.0,
                alpha: 1).setFill()
        for x in [side * 0.36, side * 0.58] {
            UIBezierPath(ovalIn: CGRect(
                x: x, y: side * 0.46,
                width: side * 0.07,
                height: side * 0.10)).fill()
        }
    }

    /// ニコニコ。白円＋黒いテレビ型の円形画像
    static let niconicoIconImage: UIImage = {
        let data = Data(base64Encoded:
            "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")!
        return UIImage(data: data)!
    }()

    /// pixiv。青＋白P簡略形（1回だけ生成）
    static let pixivIconImage: UIImage = drawnIcon { side in
        // #0096FA
        UIColor(red: 0, green: 150.0 / 255.0,
                blue: 250.0 / 255.0,
                alpha: 1).setFill()
        UIBezierPath(ovalIn: CGRect(
            x: 0, y: 0,
            width: side, height: side)).fill()
        UIColor.white.setFill()
        let p = UIBezierPath()
        p.usesEvenOddFillRule = true
        p.move(to: CGPoint(x: side * 0.36,
                           y: side * 0.74))
        p.addLine(to: CGPoint(x: side * 0.36,
                              y: side * 0.26))
        p.addLine(to: CGPoint(x: side * 0.54,
                              y: side * 0.26))
        p.addQuadCurve(
            to: CGPoint(x: side * 0.54,
                        y: side * 0.54),
            controlPoint: CGPoint(x: side * 0.76,
                                  y: side * 0.40))
        p.addLine(to: CGPoint(x: side * 0.47,
                              y: side * 0.54))
        p.addLine(to: CGPoint(x: side * 0.47,
                              y: side * 0.74))
        p.close()
        // Pの穴
        p.move(to: CGPoint(x: side * 0.47,
                           y: side * 0.36))
        p.addLine(to: CGPoint(x: side * 0.52,
                              y: side * 0.36))
        p.addQuadCurve(
            to: CGPoint(x: side * 0.52,
                        y: side * 0.45),
            controlPoint: CGPoint(x: side * 0.63,
                                  y: side * 0.40))
        p.addLine(to: CGPoint(x: side * 0.47,
                              y: side * 0.45))
        p.close()
        p.fill()
    }

    /// YouTube。赤い角丸＋白い再生三角形
    /// （チャンネルメンションのチップ用、1回だけ生成）
    static let youtubeIconImage: UIImage = drawnIcon { side in
        UIColor(red: 1, green: 0, blue: 0,
                alpha: 1).setFill()
        UIBezierPath(
            roundedRect: CGRect(
                x: side * 0.02, y: side * 0.14,
                width: side * 0.96,
                height: side * 0.72),
            cornerRadius: side * 0.18).fill()
        UIColor.white.setFill()
        let triangle = UIBezierPath()
        triangle.move(to: CGPoint(
            x: side * 0.42, y: side * 0.35))
        triangle.addLine(to: CGPoint(
            x: side * 0.42, y: side * 0.65))
        triangle.addLine(to: CGPoint(
            x: side * 0.68, y: side * 0.50))
        triangle.close()
        triangle.fill()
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
                var segment = NSIntersectionRange(
                    lineGlyphRange, glyphRange)
                guard segment.length > 0 else { return }
                // 前後の空白・改行だけの部分は描かない。
                // 折り返した末尾空白の矩形が行いっぱいに
                // 広がり、空ピルや次行頭へのはみ出しに
                // なるため
                let storage = textStorage.string
                    as NSString
                var charRange = self.characterRange(
                    forGlyphRange: segment,
                    actualGlyphRange: nil)
                while charRange.length > 0,
                      storage.substring(with: NSRange(
                          location: charRange.location,
                          length: 1))
                          .trimmingCharacters(
                              in: .whitespacesAndNewlines)
                          .isEmpty {
                    charRange.location += 1
                    charRange.length -= 1
                }
                while charRange.length > 0,
                      storage.substring(with: NSRange(
                          location: charRange.location
                              + charRange.length - 1,
                          length: 1))
                          .trimmingCharacters(
                              in: .whitespacesAndNewlines)
                          .isEmpty {
                    charRange.length -= 1
                }
                guard charRange.length > 0 else {
                    return
                }
                segment = self.glyphRange(
                    forCharacterRange: charRange,
                    actualCharacterRange: nil)
                guard segment.length > 0 else { return }
                var rect = self.boundingRect(
                    forGlyphRange: segment,
                    in: container)
                rect.origin.x += origin.x
                rect.origin.y += origin.y
                // 空白を除いた分、横へ少し広げて余白を
                // 戻す。縦も文字の高さより少し広げて
                // ピルらしくする。行の外へは出さない
                rect = rect.insetBy(dx: -4, dy: -1)
                if rect.origin.x < origin.x {
                    rect.size.width -=
                        origin.x - rect.origin.x
                    rect.origin.x = origin.x
                }
                let maxX = origin.x + container.size.width
                if rect.maxX > maxX {
                    rect.size.width = maxX - rect.origin.x
                }
                guard rect.width > 0 else { return }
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
    private let store = EmojiImageStore.shared
    /// 自分の行の絵文字が変わった時だけ増える
    @State private var emojiRevision = 0
    @AppStorage(Settings.imagelessEmojiKey)
    private var imagelessEmojiOn = true

    private var requestKey: [String] {
        segments.map {
            $0.emojiURL?.absoluteString ?? $0.text
        } + [imagelessEmojiOn ? "on" : "off"]
    }

    private var pieces: [RichTextPiece] {
        if segments.isEmpty {
            // 平文形式。既知ショートカットは画像が
            // 出せる分なのでトグルに関係なく残す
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
                // 既知ショートカット（url有り）は画像が
                // 出せる分なので常時表示。url無しは平文
                for piece in split {
                    let image = piece.url.flatMap {
                        store.image(for: $0)
                    }
                    result.append(RichTextPiece(
                        text: piece.text, image: image))
                }
            } else if !imagelessEmojiOn,
                      segment.isCustomEmoji,
                      store.resolvedURL(for: segment) == nil {
                // 画像URLが引けない分（□になる分）だけ
                // トグルOFFで落とす。URL有りは取得中でも
                // ショートカット表記で残し、取得後に画像化
                continue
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
            emojiRevision: emojiRevision,
            onSeek: onSeek)
            .onReceive(store.changes(for: segments)) { _ in
                emojiRevision += 1
            }
            .task(id: requestKey) {
                // 画像が出せる分は常時表示のため、
                // トグルに関係なく取得・学習する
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
                if let iconURL = mention.iconURL {
                    let key = iconURL.absoluteString
                    return key
                        + (iconImages[key] != nil
                           ? ":img" : ":txt")
                }
                // チャンネルメンションで応答に
                // アイコンが無い場合はアバター取得
                // 状況をキーに含める
                guard mention.externalURL == nil,
                      !mention.channelID.isEmpty
                else { return nil }
                let key = "avatar:" + mention.channelID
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
            // チップがある概要欄は行間を広げ、ピルが
            // 上下の行と重ならないようにする。
            // 通常テキストだけ・コメントは従来通り
            let links = parent.pieces == nil
                ? LinkedTextView.linkRanges(
                    parent.text, mentions: parent.mentions)
                : []
            let hasChip = links.contains {
                $0.mention != nil
            }
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = hasChip ? 3 : 2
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
                if let mention = link.mention {
                    result.append(chipString(
                        label: original
                            .trimmingCharacters(
                                in:
                                .whitespacesAndNewlines),
                        url: link.url,
                        // チャンネルは応答のアイコン
                        // （アバター）を優先し、無ければ
                        // アバター取得分、それも無ければ
                        // YouTubeアイコンにフォールバック
                        iconURL: mention.iconURL,
                        avatarChannelID:
                            mention.externalURL == nil
                            ? mention.channelID : nil,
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

        /// チップ1件分の文字列（外部リンク・
        /// チャンネルメンション）。
        /// 前後の空白がピルの横余白になる
        private func chipString(
            label: String, url: URL, iconURL: URL?,
            avatarChannelID: String? = nil,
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
            // iconURLの画像を優先し、チャンネルは
            // アバター取得分、無ければ対応
            // プラットフォームの描画アイコンを使う
            var fetchedIcon = iconURL.flatMap {
                iconImages[$0.absoluteString]
            }
            if fetchedIcon == nil,
               let avatarChannelID {
                fetchedIcon = iconImages[
                    "avatar:" + avatarChannelID]
            }
            // チャンネルのアバターは円形に切り抜く
            if let fetched = fetchedIcon,
               avatarChannelID != nil {
                fetchedIcon = Self.circularIcon(fetched)
            }
            let iconImage = fetchedIcon
                ?? LinkedTextView.platformIconImage(for: url)
            if let image = iconImage {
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
                if let iconURL = mention.iconURL {
                    let key = iconURL.absoluteString
                    guard iconImages[key] == nil,
                          let cached = ImageCache.shared
                              .cached(
                                  iconURL,
                                  maxPixelSize: 48)
                    else { continue }
                    iconImages[key] = cached
                    continue
                }
                // チャンネルで応答にアイコンが無い
                // 場合は、解決済みアバターURLの
                // キャッシュ画像を先に読み込む
                guard mention.externalURL == nil,
                      ITParse.isValidChannelID(
                          mention.channelID)
                else { continue }
                let avatarURL = MainActor.assumeIsolated {
                    AvatarStore.shared.avatarURL(
                        for: mention.channelID)
                }
                guard let avatarURL else { continue }
                let key = "avatar:" + mention.channelID
                guard iconImages[key] == nil,
                      let cached = ImageCache.shared
                          .cached(
                              avatarURL,
                              maxPixelSize: 48)
                else { continue }
                iconImages[key] = cached
            }
        }

        /// アバター画像を円形に切り抜く
        private static func circularIcon(
            _ image: UIImage) -> UIImage {
            let side: CGFloat = 48
            let format =
                UIGraphicsImageRendererFormat.default()
            format.opaque = false
            let renderer = UIGraphicsImageRenderer(
                size: CGSize(width: side, height: side),
                format: format)
            return renderer.image { _ in
                UIBezierPath(ovalIn: CGRect(
                    x: 0, y: 0,
                    width: side, height: side)).addClip()
                // 中央を正方形に切り取る形で描く
                let scale = max(
                    side / image.size.width,
                    side / image.size.height)
                let width = image.size.width * scale
                let height = image.size.height * scale
                image.draw(in: CGRect(
                    x: (side - width) / 2,
                    y: (side - height) / 2,
                    width: width, height: height))
            }.withRenderingMode(.alwaysOriginal)
        }

        /// アイコン画像の取得。取れたら親へ知らせて
        /// 再構築・再レイアウトさせる。失敗時は
        /// 文字アイコンのまま（再試行はしない）
        private func requestIcons() {
            for mention in parent.mentions {
                if let iconURL = mention.iconURL {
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
                    continue
                }
                // チャンネルメンションで応答に
                // アイコンが無い場合は、その
                // チャンネルのアバターを取る。
                // 失敗時はYouTubeアイコンのまま
                guard mention.externalURL == nil,
                      !mention.channelID.isEmpty
                else { continue }
                let channelID = mention.channelID
                let key = "avatar:" + channelID
                guard iconImages[key] == nil,
                      !iconInFlight.contains(key)
                else { continue }
                iconInFlight.insert(key)
                Task { @MainActor [weak self] in
                    var resolved = channelID
                    if !ITParse.isValidChannelID(resolved) {
                        guard let id = await InnerTubeData()
                            .resolveChannelHandle(channelID)
                        else {
                            self?.iconInFlight.remove(key)
                            return
                        }
                        resolved = id
                    }
                    var avatarURL = AvatarStore.shared
                        .avatarURL(for: resolved)
                    if avatarURL == nil {
                        AvatarStore.shared.request(resolved)
                        // 解決完了を待つ（最大約15秒）。
                        // AvatarStore側で並列数・失敗時の
                        // 再試行間隔は制御されている
                        for _ in 0..<30 {
                            try? await Task.sleep(
                                nanoseconds: 500_000_000)
                            if let url = AvatarStore.shared
                                .avatarURL(for: resolved) {
                                avatarURL = url
                                break
                            }
                        }
                    }
                    guard let avatarURL else {
                        self?.iconInFlight.remove(key)
                        return
                    }
                    let fetched = await ImageCache.shared
                        .image(
                            for: avatarURL,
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

        /// チップのタップ先。チャンネルメンションは
        /// チャンネルへ、外部リンクはブラウザへ
        private func chipAction(
            for url: URL) -> UIAction? {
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
            return UIAction { [weak self] _ in
                self?.parent.onOpenExternal?(url)
            }
        }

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
                return chipAction(for: url)
            case .textAttachment(let attachment):
                guard let chip = attachment
                        as? DescriptionChipIconAttachment,
                      let url = chip.url
                else { return defaultAction }
                return chipAction(for: url)
            @unknown default:
                return defaultAction
            }
        }
    }
}

/// コメントいいねのローカル保持。行はスクロールや
/// パネル開閉で再生成されるため、@Stateだけだと塗りと
/// 件数が戻ってしまう。コメントIDごとに、操作時点の
/// 件数（baseCount）と現在のいいね状態を覚え、表示件数は
/// baseCount＋（いいね中なら1）で出す。再取得でサーバー
/// 件数が自分の分を含んでいても二重に増えない
@MainActor
private final class CommentLikeStore {
    static let shared = CommentLikeStore()
    private var entries:
        [String: (liked: Bool, baseCount: Int64)] = [:]

    func entry(for id: String)
        -> (liked: Bool, baseCount: Int64)? {
        entries[id]
    }

    func setLiked(_ liked: Bool, id: String,
                  baseCount: Int64) {
        if entries[id] == nil, entries.count >= 2000 {
            entries.removeAll()
        }
        entries[id] = (
            liked: liked,
            baseCount: entries[id]?.baseCount ?? baseCount)
    }
}

/// コメント1件の行
struct CommentRowView: View {
    let comment: CommentItem
    var videoID: String? = nil
    var preview: Bool = false
    /// 返信として表示中（返信件数・返信欄は出さない）
    var isReply: Bool = false
    /// 返信行の上余白。隠れる行に余白だけ残らないよう
    /// 行の内側で付ける
    var topPadding: CGFloat = 0
    var onSeek: ((Double) -> Void)? = nil
    /// 吹き出し押下時。インライン返信欄は出さず、
    /// 下部入力欄を返信モードにする（シート側が受ける）
    var onReply: ((CommentItem) -> Void)? = nil
    /// 下端の^で返信を閉じた時。一覧側が返信元の
    /// 主コメントへスクロールを追従させる
    var onCollapseReplies: (() -> Void)? = nil
    /// 閲覧のみ（Musicコメント用）。いいねは件数表示だけにし、
    /// 返信ボタンは出さない。返信一覧の閲覧・翻訳はそのまま
    var readOnly: Bool = false
    /// いいね状態は共有ストアが正で、行再生成でも残る。
    /// この行で操作した分はoverrideで即時反映する
    @State private var likedOverride: Bool? = nil
    @State private var likeBusy = false
    private var liked: Bool {
        likedOverride
            ?? CommentLikeStore.shared
                .entry(for: comment.id)?.liked
            ?? false
    }
    private var likeBaseCount: Int64 {
        CommentLikeStore.shared.entry(for: comment.id)?.baseCount
            ?? comment.likeCount
            ?? Format.countValue(comment.likeCountText)
    }
    private var likeCountText: String {
        if CommentLikeStore.shared.entry(for: comment.id) != nil {
            return Format.compactCount(
                max(0, likeBaseCount + (liked ? 1 : 0)))
        }
        return Format.normalizeCountText(comment.likeCountText)
            ?? comment.likeCount.map { Format.compactCount($0) }
            ?? "0"
    }
    /// GIFをタップで閉じた状態（文字だけ表示）
    @State private var attachmentHidden = false
    @State private var editedText: String?
    @State private var deleted = false
    @State private var showEditComment = false
    @State private var editDraft = ""
    @State private var showDeleteComment = false
    @State private var commentActionError: String?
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
        if deleted {
            EmptyView()
        } else {
        ImagelessEmojiOnlyHider(
            segments: comment.segments,
            enabled: !(showTranslated
                       && translatedText != nil)) {
            rowContent
                .padding(.top, topPadding)
        }
        .alert(L("コメントを編集"),
               isPresented: $showEditComment) {
            TextField(L("コメント"), text: $editDraft)
            Button(L("キャンセル"), role: .cancel) {}
            Button(L("保存")) {
                Task { await saveEdit() }
            }
            .disabled(editDraft.trimmingCharacters(
                in: .whitespaces).isEmpty)
        }
        .confirmationDialog(
            L("コメントを削除しますか？"),
            isPresented: $showDeleteComment,
            titleVisibility: .visible) {
            Button(L("削除"), role: .destructive) {
                Task { await deleteComment() }
            }
            Button(L("キャンセル"), role: .cancel) {}
        }
        .alert(L("エラー"),
               isPresented: Binding(
                   get: { commentActionError != nil },
                   set: { if !$0 {
                       commentActionError = nil
                   } })) {
            Button("OK", role: .cancel) {
                commentActionError = nil
            }
        } message: {
            Text(commentActionError ?? "")
        }
        }
    }

    private func toggleCommentLike() async {
        guard !likeBusy else { return }
        let baseCount = likeBaseCount
        if liked {
            // 再タップで取り消し、件数も戻す
            likeBusy = true
            if await api.unlikeComment(commentID: comment.id) {
                CommentLikeStore.shared.setLiked(
                    false, id: comment.id,
                    baseCount: baseCount)
                likedOverride = false
            }
            likeBusy = false
            return
        }
        likeBusy = true
        if await api.likeComment(commentID: comment.id) {
            CommentLikeStore.shared.setLiked(
                true, id: comment.id, baseCount: baseCount)
            likedOverride = true
        }
        likeBusy = false
    }

    private func saveEdit() async {
        guard let params = comment.editParams else { return }
        let text = editDraft.trimmingCharacters(
            in: .whitespaces)
        guard !text.isEmpty else { return }
        if await api.editComment(
            params: params,
            paramsKey: comment.editParamsKey,
            text: text) {
            editedText = text
        } else {
            commentActionError =
                L("コメントを編集できませんでした。")
        }
    }

    private func deleteComment() async {
        guard let action = comment.deleteAction else {
            return
        }
        if await api.deleteComment(action: action) {
            deleted = true
        } else {
            commentActionError =
                L("コメントを削除できませんでした。")
        }
    }

    private var rowContent: some View {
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
                        Spacer()
                        if !readOnly,
                           comment.editParams != nil
                            || comment.deleteAction != nil {
                            Menu {
                                if comment.editParams != nil {
                                    Button(L("編集")) {
                                        editDraft = editedText
                                            ?? comment.text
                                        showEditComment = true
                                    }
                                }
                                if comment.deleteAction != nil {
                                    Button(L("削除"),
                                           role: .destructive) {
                                        showDeleteComment = true
                                    }
                                }
                            } label: {
                                Image(systemName: "ellipsis")
                                    .foregroundColor(
                                        YTColor.secondaryText)
                                    .frame(width: 28,
                                           height: 20)
                                    .contentShape(Rectangle())
                            }
                        }
                    }
                }
                // GIFのみ（本文が空）のコメントでは
                // 空の本文行を出さず添付だけ表示する
                if preview,
                   !comment.text.isEmpty
                    || comment.attachmentURL == nil {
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
                } else if !(editedText ?? comment.text)
                            .isEmpty
                            || comment.attachmentURL == nil {
                    SelectableEmojiTextView(
                        segments: editedText == nil
                            ? comment.segments : [],
                        text: editedText ?? comment.text,
                        linkify: true, onSeek: onSeek)
                }
                if let attachmentURL = comment.attachmentURL {
                    if attachmentHidden {
                        // 閉じたGIFは小さな表示に戻し、
                        // タップで開き直せる
                        Button {
                            attachmentHidden = false
                        } label: {
                            Text("GIF")
                                .font(.caption2.bold())
                                .foregroundColor(
                                    YTColor.secondaryText)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(YTColor.surface,
                                            in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .padding(.top, 4)
                    } else {
                        CommentAttachmentImageView(
                            url: attachmentURL,
                            aspectRatio:
                                comment.attachmentAspectRatio,
                            maxWidth: preview ? 140 : 220,
                            onTap: {
                                attachmentHidden = true
                            })
                            // プレビューはタップでシートを
                            // 開くため添付側で吸わない
                            .allowsHitTesting(!preview)
                            .padding(.top, 4)
                    }
                }
                if !preview {
                    HStack(spacing: 18) {
                        if readOnly {
                            Label(likeCountText,
                                  systemImage: liked
                                      ? "hand.thumbsup.fill"
                                      : "hand.thumbsup")
                        } else {
                        Button {
                            Task { await toggleCommentLike() }
                        } label: {
                            Label(likeCountText,
                                  systemImage: liked
                                      ? "hand.thumbsup.fill" : "hand.thumbsup")
                        }
                        .buttonStyle(.plain)
                        .disabled(likeBusy)
                        .accessibilityLabel(L("いいね"))
                        .accessibilityAddTraits(
                            liked ? .isSelected : [])
                        Image(systemName: "hand.thumbsdown")
                        }
                        if !isReply, !readOnly {
                            Button {
                                onReply?(comment)
                            } label: {
                                Image(systemName: "text.bubble")
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(L("返信"))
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
                                       topPadding: 10,
                                       onSeek: onSeek,
                                       readOnly: readOnly)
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
                    // 縦線の下端。押すと返信を閉じて
                    // 返信元の主コメントへ戻る
                    Button {
                        showReplies = false
                        DispatchQueue.main.async {
                            onCollapseReplies?()
                        }
                    } label: {
                        Image(systemName: "chevron.up")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundColor(
                                YTColor.primaryText.opacity(0.6))
                            .frame(width: 32, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L("閉じる"))
                    // 主コメントのアイコン中心（左端から16pt）に
                    // 合わせる。本文列はアイコン32＋間隔10で
                    // 始まるため、その分だけ左へ寄せる
                    .offset(x: -42)
                    .padding(.top, 6)
                }
            }
            Spacer(minLength: 0)
        }
        // 返信がある主コメントは最初からアイコン下に
        // 縦線を出し、展開中は下端の^まで結んで
        // 返信の範囲を示す（次の主コメントの手前で
        // 終わる）。^は展開時だけ。
        // 色は白半透明（明るいテーマでは黒半透明に
        // なるようprimaryText基準）
        .overlay(alignment: .topLeading) {
            if !isReply, !preview,
               showReplies
                || (comment.repliesToken != nil
                    && replyCountLabel != nil) {
                Rectangle()
                    .fill(YTColor.primaryText.opacity(0.22))
                    .frame(width: 1)
                    .padding(.leading, 15.5)
                    .padding(.top, 36)
                    .padding(.bottom, showReplies ? 14 : 0)
            }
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
                    targetLanguage: translationLanguage,
                    isPretranslate: true)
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
            // 無制限に溜めない（表示・メモリ負荷の上限）
            repliesNextToken = (fetched.continuation == token
                                || fetched.comments.isEmpty
                                || replies.count >= 500)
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
    /// 翻訳失敗の記録（負キャッシュ）。事前翻訳は行が
    /// 出るたびに失敗を再試行しないよう、しばらく空ける。
    /// 手動の「翻訳」押下は対象外で即再試行できる
    private static var failureCache: [String: Date] = [:]
    private static let failureRetryInterval: TimeInterval = 300
    /// 事前翻訳の同時実行上限。表示された行を全件一斉に
    /// 先読みせず、溢れた分は手動押下時に取る
    private static var pretranslateInFlight = 0
    private static let pretranslateLimit = 3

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

    /// 選択言語への訳を返す。失敗時はnil。
    /// isPretranslate時は失敗直後の再試行と同時実行数を
    /// 抑える（溢れた分・失敗分は手動押下で取り直せる）
    static func translate(id: String, text: String,
                          targetLanguage: String,
                          isPretranslate: Bool = false) async -> String? {
        let target = normalized(targetLanguage)
        let key = "\(target)|\(id)"
        if let cached = translationCache[key] { return cached }
        if let running = inFlight[key] { return await running.value }
        if isPretranslate {
            if let failedAt = failureCache[key],
               Date().timeIntervalSince(failedAt)
                   < failureRetryInterval {
                return nil
            }
            guard pretranslateInFlight < pretranslateLimit
            else { return nil }
            pretranslateInFlight += 1
        }
        let task = Task<String?, Never> {
            await fetchTranslation(id: id, text: text,
                                   target: target, key: key)
        }
        inFlight[key] = task
        let result = await task.value
        inFlight[key] = nil
        if isPretranslate { pretranslateInFlight -= 1 }
        if result == nil {
            if failureCache.count > 500 { failureCache.removeAll() }
            failureCache[key] = Date()
        } else {
            failureCache[key] = nil
        }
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
        guard let (data, response) = try? await AppNetwork.data(for: request),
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

/// 入力中テキストの保持箱。コメント／チャットパネルは
/// 閉じるとビューごと破棄されるため、下書きをセッション側の
/// 購読されない保持物に置き、開き直しても消えないようにする
/// （@Stateで持つと1文字ごとに動画ページ全体が再評価される）
@MainActor
/// スクロール量の保持箱（再評価を起こさないため）
private final class ScrollOffsetBox {
    var offset: CGFloat = 0
}

final class InputDraftBox {
    var text = ""
    var binding: Binding<String> {
        Binding(get: { self.text }, set: { self.text = $0 })
    }
}

/// 返信先の保持箱。下書きだけ戻って返信モードが外れると
/// 通常コメントとして投稿されてしまうため、返信先も一緒に保つ
@MainActor
final class ReplyTargetBox {
    var target: CommentItem?
    var binding: Binding<CommentItem?> {
        Binding(get: { self.target },
                set: { self.target = $0 })
    }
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

/// 現在のキーボード高さの共有値。パネル側は通知でしか
/// 高さを知れないため、キーボード表示中に別パネルを開くと
/// フレームが変わらず通知が来ず、持ち上げ量0のまま入力欄が
/// キーボードの裏に隠れていた。常時監視する共有値を持ち、
/// パネル表示時にそこから初期化する。監視はパネルが
/// 一度でも表示された時点から始まる（それより前に開いて
/// いたキーボードの高さは公開APIでは取れない）
final class KeyboardHeightStore: @unchecked Sendable {
    static let shared = KeyboardHeightStore()
    private let lock = NSLock()
    private var storedHeight: CGFloat = 0
    private var observer: NSObjectProtocol?

    var height: CGFloat {
        lock.lock()
        defer { lock.unlock() }
        return storedHeight
    }

    private init() {
        observer = NotificationCenter.default.addObserver(
            forName:
                UIResponder.keyboardWillChangeFrameNotification,
            object: nil, queue: .main) { [weak self] note in
            guard let self,
                  let frame = note.userInfo?[
                    UIResponder.keyboardFrameEndUserInfoKey]
                    as? CGRect else { return }
            let height = max(
                0, UIScreen.main.bounds.height - frame.minY)
            self.lock.lock()
            self.storedHeight = height
            self.lock.unlock()
        }
    }
}

private struct CommentPanelFrameModifier: ViewModifier {
    @ObservedObject var layout: CommentPanelLayoutState
    let defaultHeight: CGFloat?
    let maxHeight: CGFloat?
    let keyboardHeight: CGFloat
    /// 背景を塗らない（Music再生画面へ歌詞のように
    /// 差し替えて出す時、アートワーク背景を透かす）
    var transparentBackground: Bool = false
    /// パネル下端から画面下端までの距離。ショートではタブバー分
    /// パネル下端が画面下端より上にあるため、画面下端基準の
    /// キーボード高さをそのまま持ち上げ量にすると、その分だけ
    /// 入力欄がキーボードより上へ行きすぎる
    let panelBottomOffset: CGFloat
    /// 埋め込み表示（横全画面チャット欄）で下端に空ける量。
    /// ホームインジケーターと入力欄が重ならないようにする
    var bottomSafePadding: CGFloat = 0

    func body(content: Content) -> some View {
        // 回転前に決めた高さが残っていても現在の上限で丸める
        // （縦で高くしたパネルが横画面で画面外へ出て
        // 閉じられなくなるのを防ぐ）
        let currentHeight = min(layout.height ?? defaultHeight ?? 0,
                                maxHeight ?? defaultHeight ?? 0)
        let keyboardLift = max(0, keyboardHeight - panelBottomOffset)
        // 横画面の小さいパネル（下限200pt）は、入力欄を
        // 持ち上げるだけだと一覧がほぼ消えるため、
        // キーボード分だけパネル自体を上へ伸ばす
        let keyboardExpand = keyboardHeight > 0
            && defaultHeight != nil && currentHeight < 320
            ? keyboardLift : 0
        content
            // パネル表示時：キーボードが出たら入力欄だけをその高さ分
            // 持ち上げる（パネル自体は動かさず、下に背景を見せない）。
            // キーボードが無い時はホームインジケータ分を空ける
            .padding(.bottom, keyboardHeight > 0 ? keyboardLift
                     : (defaultHeight == nil
                        ? bottomSafePadding : 24))
            .frame(height: defaultHeight == nil ? nil
                   : currentHeight + keyboardExpand)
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
                        .frame(height: (maxHeight ?? defaultHeight)
                               + 80 + keyboardExpand)
                        .shadow(color: .black.opacity(0.35),
                                radius: 12, y: -2)
                } else if transparentBackground {
                    Color.clear
                } else {
                    YTColor.background
                }
            }
            // 高さと同じく、下ずれも現在の上限で丸める。
            // 縦で大きく下げたまま横へ回ると、ずれが横の
            // パネル高さを超えてパネル全体が画面下へ消え、
            // ハンドルを掴めなくなるため
            .offset(y: defaultHeight == nil ? layout.offset
                    : min(max(layout.offset, 0), currentHeight))
    }
}

/// コメント一覧の表示状態の保持箱。Musicコメントは
/// 閉じるとビューごと破棄されるため、スクロール位置・
/// 追加取得分・チップ選択をここに置き、同じ曲で
/// 開き直したら最初からその位置・その並びで出す
/// （曲が変わったら呼び出し側がresetする）。
/// 購読されない保持物なので、スクロールのたびに
/// 一覧全体が再評価されることはない。Music側の
/// 状態クラス（非isolated）から生成するため
/// @MainActorは付けない（アクセスはUI側のみ）
final class CommentsRetainedState {
    var scrollPosition = ScrollPosition()
    /// 継続取得で追加したコメント（初回分は引数のcomments）
    var extraComments: [CommentItem] = []
    var nextToken: String?
    /// 続きが尽きた（nextTokenがnilでも初回トークンへ
    /// 戻さないための区別）
    var nextTokenExhausted = false
    var loadingMore = false
    var loadMoreFailed = false
    /// 並び替え（初期は人気順＝現行の取得順）。
    /// 切り替え後はsortedBaseが初回分に代わる
    var sortNewest = false
    /// いいね順（取得済みをいいね数順に並べ替えるだけ。
    /// サーバー取得は人気順のまま）
    var sortLikes = false
    var sortTokens: CommentSortTokens?
    var sortedBase: [CommentItem]?
    var sorting = false
    /// 並び替え世代。切り替え中に始まった追加取得の
    /// 結果を、新しい並びへ混ぜないための判定用
    var sortGeneration = 0
    /// タイムスタンプ付きコメントだけに絞る（時間指定チップ）。
    /// 取得は弾幕と共通の適応型（TimedCommentFetcher）
    var timestampOnly = false
    /// 適応型取得分。nilは未取得で、その間は取得済み分の
    /// 絞り込みを暫定表示する。並びは最初のタイムスタンプ順
    /// （固定・投稿主の優先寄せはしない）
    var timedComments: [CommentItem]?
    /// 適応型取得の各チェーンの続きトークン
    var timedNextTimedToken: String?
    var timedNextTopToken: String?
    var timedNextNewestToken: String?
    var timedLoadCompleted = false
    var timedLoading = false
    /// 時刻順取得の世代（取得の重なり防止用）
    var timedGeneration = 0
    /// 取得が全滅し、取得済み分の絞り込みで
    /// 代用している状態（続きは通常の追加取得で補う）
    var timedFallback = false

    /// 曲切替時の初期化。世代を進めて、前の曲で
    /// 走っていた取得の結果が後から混ざらないようにする
    func reset() {
        scrollPosition = ScrollPosition()
        extraComments = []
        nextToken = nil
        nextTokenExhausted = false
        loadingMore = false
        loadMoreFailed = false
        sortNewest = false
        sortLikes = false
        sortTokens = nil
        sortedBase = nil
        sorting = false
        sortGeneration += 1
        timestampOnly = false
        timedComments = nil
        timedNextTimedToken = nil
        timedNextTopToken = nil
        timedNextNewestToken = nil
        timedLoadCompleted = false
        timedLoading = false
        timedGeneration += 1
        timedFallback = false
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
    /// 入力中テキストの外部保持先（パネルを閉じても
    /// 下書きが消えないよう呼び出し側が持つ）
    var externalDraft: Binding<String>? = nil
    /// 返信先の外部保持先（下書きと一緒に保つ）
    var externalReplyTarget: Binding<CommentItem?>? = nil
    /// 閲覧のみ（Musicコメント用）。入力欄・返信・いいねを
    /// 出さず、一覧・並び替え・続き取得だけ効かせる
    var readOnly: Bool = false
    /// 背景を塗らない（Music再生画面への差し替え表示用）
    var transparentBackground: Bool = false
    /// 一覧の上下端を歌詞と同じグラデーションで
    /// フェードさせる（Musicコメント用。ヘッダーは対象外）
    var edgeFade: Bool = false
    /// 表示状態の外部保持先（Musicコメント用。閉じて
    /// 開き直してもスクロール位置・追加取得分・
    /// チップ選択を保つ）。nilなら従来通りビュー内だけ
    var externalRetained: CommentsRetainedState? = nil
    /// 高さ・下ずれは専用状態に置き、枠モディファイアだけが
    /// 購読する（ドラッグでコメント一覧を再評価しない）
    // 購読するとドラッグで一覧全体が再評価されるため保持のみ
    @State private var panelLayout = CommentPanelLayoutState()
    @State private var dragStartHeight: CGFloat? = nil
    @State private var dragStartOffset: CGFloat = 0
    /// 進行中ドラッグの開始位置。キャンセルでonEndedが
    /// 来なかった場合に、次のドラッグと区別するため
    @State private var dragStartLocation: CGPoint? = nil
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
    @State private var sortFailed = false
    /// 表示状態の保持先。外部保持が無ければビュー内の
    /// 箱を使う（従来通り閉じれば消える）
    @State private var fallbackRetained = CommentsRetainedState()
    private var retained: CommentsRetainedState {
        externalRetained ?? fallbackRetained
    }
    /// 保持箱は購読されないため、くるくる等の表示切替だけ
    /// この版数で再評価を促す（スクロールでは進めない）
    @State private var retainedRevision = 0
    private func touchRetained() { retainedRevision &+= 1 }
    private var extraComments: [CommentItem] {
        get { retained.extraComments }
        nonmutating set { retained.extraComments = newValue }
    }
    private var nextToken: String? {
        get { retained.nextToken }
        nonmutating set { retained.nextToken = newValue }
    }
    private var loadingMore: Bool {
        get { retained.loadingMore }
        nonmutating set { retained.loadingMore = newValue }
    }
    private var loadMoreFailed: Bool {
        get { retained.loadMoreFailed }
        nonmutating set { retained.loadMoreFailed = newValue }
    }
    private var sortNewest: Bool {
        get { retained.sortNewest }
        nonmutating set { retained.sortNewest = newValue }
    }
    private var sortLikes: Bool {
        get { retained.sortLikes }
        nonmutating set { retained.sortLikes = newValue }
    }
    private var sortTokens: CommentSortTokens? {
        get { retained.sortTokens }
        nonmutating set { retained.sortTokens = newValue }
    }
    private var sortedBase: [CommentItem]? {
        get { retained.sortedBase }
        nonmutating set { retained.sortedBase = newValue }
    }
    private var sorting: Bool {
        get { retained.sorting }
        nonmutating set { retained.sorting = newValue }
    }
    private var sortGeneration: Int {
        get { retained.sortGeneration }
        nonmutating set { retained.sortGeneration = newValue }
    }
    private var timestampOnly: Bool {
        get { retained.timestampOnly }
        nonmutating set { retained.timestampOnly = newValue }
    }
    private var timedComments: [CommentItem]? {
        get { retained.timedComments }
        nonmutating set { retained.timedComments = newValue }
    }
    private var timedNextTimedToken: String? {
        get { retained.timedNextTimedToken }
        nonmutating set { retained.timedNextTimedToken = newValue }
    }
    private var timedNextTopToken: String? {
        get { retained.timedNextTopToken }
        nonmutating set { retained.timedNextTopToken = newValue }
    }
    private var timedNextNewestToken: String? {
        get { retained.timedNextNewestToken }
        nonmutating set { retained.timedNextNewestToken = newValue }
    }
    private var timedLoadCompleted: Bool {
        get { retained.timedLoadCompleted }
        nonmutating set { retained.timedLoadCompleted = newValue }
    }
    private var timedLoading: Bool {
        get { retained.timedLoading }
        nonmutating set { retained.timedLoading = newValue }
    }
    private var timedGeneration: Int {
        get { retained.timedGeneration }
        nonmutating set { retained.timedGeneration = newValue }
    }
    private var timedFallback: Bool {
        get { retained.timedFallback }
        nonmutating set { retained.timedFallback = newValue }
    }
    /// スクロール位置は保持箱へ直接書く（再評価なし）。
    /// 開き直した時は初回描画からこの位置で始まる
    private var scrollPositionBinding: Binding<ScrollPosition> {
        Binding(get: { retained.scrollPosition },
                set: { retained.scrollPosition = $0 })
    }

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
        // いいね数は比較のたびに文字列解析し直さず、
        // 先に1回だけ数値化してから並べ替える
        let ordered: [CommentItem]
        if sortLikes {
            var scored: [(offset: Int, value: Int64,
                          element: CommentItem)] = []
            scored.reserveCapacity(deduped.count)
            for (offset, element) in deduped.enumerated() {
                let value: Int64 = element.likeCount
                    ?? Format.countValue(element.likeCountText)
                scored.append((offset: offset, value: value,
                               element: element))
            }
            scored.sort { a, b in
                if a.value != b.value {
                    return a.value > b.value
                }
                return a.offset < b.offset
            }
            ordered = scored.map { $0.element }
        } else {
            ordered = deduped
        }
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
        if timestampOnly, let timedComments {
            displayedCache = timedComments
        } else {
            let all = allComments
            displayedCache = timestampOnly
                ? all.filter { LinkedTextView.hasTimestamp($0.text) }
                : all
        }
        displayedPostedCache = timestampOnly
            ? postedTexts.filter { LinkedTextView.hasTimestamp($0) }
            : postedTexts
        displayedCacheReady = true
    }

    /// 表示分。絞り込み中は本文にタイムスタンプを含むものだけ。
    /// キャッシュ準備前（初回描画）だけその場で計算する
    private var displayedComments: [CommentItem] {
        if displayedCacheReady { return displayedCache }
        if timestampOnly, let timedComments { return timedComments }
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
        // 保持箱の表示切替（くるくる等）で再評価されるよう
        // 版数を読んでおく
        let _ = retainedRevision
        VStack(spacing: 0) {
            commentsHeader

            // Music（透明背景）では線だけ浮くので出さない
            if !transparentBackground {
                Divider().background(YTColor.divider)
            }

            commentsList
            commentsFooter
        }
        .modifier(CommentPanelFrameModifier(
            layout: panelLayout,
            defaultHeight: defaultHeight,
            maxHeight: maxHeight,
            keyboardHeight: keyboardHeight,
            transparentBackground: transparentBackground,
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
            // キーボード表示中に開かれた場合、フレーム不変で
            // 通知が来ないため共有値から初期化する
            // （埋め込み表示は入力欄が無い／枠側で扱うため0）
            keyboardHeight = defaultHeight == nil
                ? 0 : KeyboardHeightStore.shared.height
            if nextToken == nil, !retained.nextTokenExhausted {
                nextToken = continuation
            }
            // 前回閉じた時の下書きを戻す
            if draft.isEmpty,
               let saved = externalDraft?.wrappedValue,
               !saved.isEmpty {
                draft = saved
            }
            if replyTarget == nil {
                replyTarget = externalReplyTarget?.wrappedValue
            }
            refreshDisplayedCache()
        }
        .onChange(of: draft) { _, value in
            externalDraft?.wrappedValue = value
        }
        // 外部保持側で下書き・返信先が変わったら追従する
        // （別パネルと同時に生きても下書きが分かれない）
        .onChange(of: externalDraft?.wrappedValue) { _, value in
            if let value, draft != value { draft = value }
        }
        .onChange(of: replyTarget) { _, value in
            externalReplyTarget?.wrappedValue = value
        }
        .onChange(of: externalReplyTarget?.wrappedValue) {
            _, value in
            if replyTarget?.id != value?.id {
                replyTarget = value
            }
        }
        // 回転でパネル高さが変わった時、少し下げたまま
        // 残ったずれ（戻るアニメーションやドラッグ終了が
        // 回転で途切れた分）を戻す。ドラッグ中と、閉じる
        // 途中の大きなずれは触らない
        .onChange(of: defaultHeight) { _, _ in
            guard dragStartHeight == nil,
                  panelLayout.offset > 0,
                  panelLayout.offset <= 60 else { return }
            withAnimation(.easeInOut(duration: 0.2)) {
                panelLayout.offset = 0
            }
        }
        // ショート等、表示後にトークンが届く場合に追従する
        .onChange(of: continuation) { _, token in
            if nextToken == nil, !retained.nextTokenExhausted {
                nextToken = token
            }
        }
        // 親から初回分が差し替わった場合の追従
        // （通常の追加・並び替え・絞り込みは各処理側で
        // 即座に作り直す）
        .onChange(of: comments) { _, _ in
            refreshDisplayedCache()
        }
    }

    /// ヘッダー（ハンドル＋タイトル＋チップ）。bodyの
    /// 型推論が重くなりすぎないよう分割している
    private var commentsHeader: some View {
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
                Spacer()
                if let onClose {
                    Button(action: onClose) {
                        Image(systemName: "xmark")
                            .font(.subheadline.bold())
                            .foregroundColor(YTColor.primaryText)
                            .frame(width: 32, height: 32)
                            .contentShape(Rectangle())
                            .accessibilityLabel(L("閉じる"))
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .contentShape(Rectangle())
        .gesture(panelDragGesture)
    }

    /// コメント一覧（スクロール＋上下端フェード）
    private var commentsList: some View {
        let lastCommentID = displayedComments.last?.id
        return ScrollViewReader { scrollProxy in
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
                                   },
                                   onCollapseReplies: {
                                       withAnimation(
                                           .easeInOut(duration: 0.25)) {
                                           scrollProxy.scrollTo(
                                               comment.id,
                                               anchor: .top)
                                       }
                                   },
                                   readOnly: readOnly)
                        .id(comment.id)
                        .onAppear {
                            // 末尾付近で次ページを先読みする
                            // （以前は初回ページだけでコメントが
                            // 少なく見えていた）
                            if comment.id == lastCommentID {
                                Task { await loadMore() }
                            }
                        }
                }
                if timestampOnly, displayedComments.isEmpty,
                   displayedPostedTexts.isEmpty, !loadingMore,
                   !timedLoading {
                    Text(verbatim: L("タイムスタンプ付きコメントはありません"))
                        .font(.caption)
                        .foregroundColor(YTColor.secondaryText)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 16)
                }
                if loadingMore || timedLoading {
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
            .padding(.horizontal, 16)
            // フェード時（Music）は上余白を消して
            // 開いた直後とチップ押下後の先頭位置を
            // 揃える。下は末尾の行がフェードに
            // 掛からないよう余白を広げたままにする
            .padding(.top, edgeFade ? 0 : 16)
            .padding(.bottom, edgeFade ? 40 : 16)
        }
        // 一覧スクロールでキーボードを閉じる。入力途中の
        // draftと返信モードは状態として保持される
        .scrollPosition(scrollPositionBinding)
        .scrollDismissesKeyboard(.immediately)
        .onChange(of: sortNewest) { _, _ in
            scrollProxy.scrollTo("commentsTop", anchor: .top)
        }
        .onChange(of: timestampOnly) { _, _ in
            scrollProxy.scrollTo("commentsTop", anchor: .top)
        }
        // 上下端フェード（上4%・下10%。上余白を
        // 消した分、先頭行が薄くならないよう上だけ弱める）
        .mask {
            if edgeFade {
                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0),
                        .init(color: .black, location: 0.04),
                        .init(color: .black, location: 0.90),
                        .init(color: .clear, location: 1),
                    ],
                    startPoint: .top, endPoint: .bottom)
            } else {
                Color.black
            }
        }
        }
    }

    /// 下部（エラー表示・返信バー・入力欄）
    @ViewBuilder
    private var commentsFooter: some View {
        if !readOnly {
            Divider().background(YTColor.divider)
        }
        if sortFailed {
            Text(verbatim: L("並び替えできませんでした。"))
                .font(.caption)
                .foregroundColor(.orange)
                .padding(.horizontal, 16)
                .padding(.top, 6)
        }
        if !readOnly, let postError {
            Text(postError)
                .font(.caption)
                .foregroundColor(.orange)
                .padding(.horizontal, 16)
                .padding(.top, 6)
        }
        if !readOnly, let replyTarget {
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
        if !readOnly, replySent {
            Text(verbatim: L("返信しました"))
                .font(.caption)
                .foregroundColor(.green)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.top, 6)
        }
        if !readOnly {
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

    /// 未選択チップの背景。Musicコメント（透明背景）では
    /// アートワークぼかしの上に濃い灰色が浮くため白半透明。
    /// 通常動画・Shortsは従来通り
    private var chipUnselectedBackground: Color {
        transparentBackground
            ? Color.white.opacity(0.18) : YTColor.surface
    }

    private func sortChip(title: String, newest: Bool) -> some View {
        let selected = !timestampOnly && !sortLikes
            && sortNewest == newest
        return Button {
            // 時間指定は並び替えの一種として排他にする
            if timestampOnly {
                timestampOnly = false
                refreshDisplayedCache()
            }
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
                            ? YTColor.primaryText
                            : chipUnselectedBackground)
                .cornerRadius(12)
        }
        .buttonStyle(.plain)
        .disabled(sorting)
        .accessibilityAddTraits(
            selected ? .isSelected : [])
    }

    /// いいね順チップ。取得済みコメントをいいね数順に
    /// 並べ替えるだけ（追加取得分も含む）。新しい順表示中は
    /// 人気順を取り直してから並べ替える
    private var likesChip: some View {
        Button {
            guard !sortLikes, !sorting else { return }
            // 時間指定とは排他
            if timestampOnly {
                timestampOnly = false
                refreshDisplayedCache()
            }
            Task {
                if sortNewest {
                    await switchSort(newest: false)
                    guard !sortNewest else { return }
                }
                sortLikes = true
                refreshDisplayedCache()
            }
        } label: {
            Text(verbatim: L("いいね順"))
                .font(.caption.bold())
                .foregroundColor(sortLikes && !timestampOnly
                                 ? YTColor.background
                                 : YTColor.primaryText)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(sortLikes && !timestampOnly
                            ? YTColor.primaryText
                            : chipUnselectedBackground)
                .cornerRadius(12)
        }
        .buttonStyle(.plain)
        .disabled(sorting)
        .accessibilityAddTraits(
            sortLikes && !timestampOnly ? .isSelected : [])
    }

    /// タイムスタンプ付きだけに絞るトグル。並び替えチップと
    /// 同じ見た目で、選択中は白地に黒文字。オンで適応型取得
    /// （弾幕と共通。タイムスタンプ付きだけ残す）
    private var timestampChip: some View {
        Button {
            timestampOnly.toggle()
            if timestampOnly {
                sortLikes = false
                refreshDisplayedCache()
                Task { await loadTimedComments() }
            } else {
                refreshDisplayedCache()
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
                            ? YTColor.primaryText
                            : chipUnselectedBackground)
                .cornerRadius(12)
        }
        .buttonStyle(.plain)
        .disabled(sorting)
        .accessibilityAddTraits(
            timestampOnly ? .isSelected : [])
    }

    /// 時刻付きコメントの適応型取得（弾幕と共通）。
    /// 「時刻に合わせて」順があればそれを、無ければ
    /// 人気順4ページ→少なければ最大10ページ＋新着順
    /// 併用で取り、タイムスタンプ付きだけ残して時刻順に
    /// 表示する。取得済み分は母集団として再利用し、
    /// ページごとに逐次表示へ反映する。全滅した場合は
    /// 取得済み分の絞り込みで代用する（従来方式）
    private func loadTimedComments() async {
        guard timestampOnly, !timedLoadCompleted,
              !timedLoading else { return }
        timedLoading = true
        touchRetained()
        timedGeneration += 1
        let generation = timedGeneration
        // 並び替えトークンがどれも無ければ、並び替え
        // 切り替えと同じくWEB watch応答からメニューを
        // 取り直す（人気順／新着順だけでも適応型に使える）
        var tokens = sortTokens ?? initialSortTokens
        // videoIDがあれば自作トークンを先に試すため、
        // メニューの先行取得はしない（失敗して適応型に
        // 落ちた時だけsortTokenProviderで取り直す）
        if tokens?.top == nil, tokens?.newest == nil,
           tokens?.timed == nil, videoID == nil,
           let initialContinuation,
           let menu = try? await api.commentsPage(
               continuation: initialContinuation, forceWeb: true) {
            if let menuTokens = menu.sortTokens {
                tokens = menuTokens
                sortTokens = menuTokens
            }
        }
        // 世代が変わっていたら新しい取得／リセット側が
        // フラグを持つので、ここでは触らない
        guard generation == timedGeneration else { return }
        let result = await TimedCommentFetcher.fetch(
            api: api, label: "時間指定", videoID: videoID,
            timedToken: timedNextTimedToken ?? tokens?.timed,
            topToken: timedNextTopToken ?? tokens?.top
                ?? initialContinuation ?? continuation,
            newestToken: timedNextNewestToken ?? tokens?.newest,
            seed: timedComments ?? allComments,
            sortTokenProvider: { [api] in
                guard let videoID else { return nil }
                return await api.commentSortTokens(
                    videoID: videoID)
            },
            shouldContinue: { generation == timedGeneration },
            onPage: { collected in
                guard generation == timedGeneration else { return }
                timedComments = collected
                if timestampOnly { refreshDisplayedCache() }
            })
        guard generation == timedGeneration else { return }
        timedLoading = false
        touchRetained()
        if let fetchedTokens = result.sortTokens {
            sortTokens = fetchedTokens
        }
        if result.comments.isEmpty, result.failed {
            // 何も取れなければ取得済み分の絞り込みで代用し、
            // 次回オンで取り直せるよう未完了のままにする
            timedFallback = true
            timedComments = nil
            refreshDisplayedCache()
            await fillTimestampComments()
            return
        }
        timedFallback = false
        timedLoadCompleted = true
        timedComments = result.comments
        timedNextTimedToken = result.nextTimedToken
        timedNextTopToken = result.nextTopToken
        timedNextNewestToken = result.nextNewestToken
        loadMoreFailed = result.failed
        refreshDisplayedCache()
    }

    /// 代用（取得済み分の絞り込み）中、表示が少ない時は
    /// 続きを自動で追加取得する（最大5ページ、表示10件で
    /// 打ち切り）。末尾到達後の追加取得は従来通り
    /// スクロール末尾のonAppearが担う
    private func fillTimestampComments() async {
        var pages = 0
        while timestampOnly, timedFallback,
              displayedComments.count < 10,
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
        touchRetained()
        sortGeneration += 1
        let generation = sortGeneration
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
        // 曲切替でリセットされていたら捨てる（フラグは
        // リセット側／新しい処理が持つ）
        guard generation == sortGeneration else { return }
        guard let target,
              let fetched = try? await api.commentsPage(
                  continuation: target),
              !fetched.comments.isEmpty else {
            guard generation == sortGeneration else { return }
            sortFailed = true
            sorting = false
            loadingMore = false
            touchRetained()
            return
        }
        guard generation == sortGeneration else { return }
        if let fetchedTokens = fetched.sortTokens {
            sortTokens = fetchedTokens
        }
        sortedBase = fetched.comments
        extraComments = []
        refreshDisplayedCache()
        nextToken = fetched.continuation
        retained.nextTokenExhausted = fetched.continuation == nil
        loadMoreFailed = false
        loadingMore = false
        sortNewest = newest
        sorting = false
        touchRetained()
    }

    private func loadMore() async {
        // 時間指定の時刻順取得分は、その継続トークンで
        // 続きを取る（通常一覧のnextTokenは触らない）
        if timestampOnly, timedComments != nil {
            await loadMoreTimed()
            return
        }
        guard !loadingMore, !sorting,
              nextToken != nil else { return }
        loadingMore = true
        loadMoreFailed = false
        touchRetained()
        let generation = sortGeneration
        // 全件重複のページ（新規0件）を引いても、継続トークンが
        // 進んでいるなら続きがある。新規が増えるまで最大5ページ
        // 進める。同一トークンの繰り返し・トークン無し・
        // 件数上限では止める（無限ループ防止）
        var pages = 0
        while let token = nextToken, pages < 5 {
            pages += 1
            let fetched = try? await api.commentsPage(
                continuation: token)
            // 並び替え／曲切替を挟んだら捨てる。loadingMoreは
            // 並び替え完了時／リセット時に落とされる
            guard generation == sortGeneration else { return }
            guard let fetched else {
                loadMoreFailed = true
                break
            }
            let known = Set(allComments.map(\.id))
            let added = fetched.comments.filter {
                !known.contains($0.id)
            }
            extraComments += added
            refreshDisplayedCache()
            // 無制限に溜めない（表示・メモリ負荷の上限）
            nextToken = (fetched.continuation == token
                         || known.count + added.count >= 1000)
                ? nil : fetched.continuation
            retained.nextTokenExhausted = nextToken == nil
            if !added.isEmpty { break }
        }
        loadingMore = false
        touchRetained()
    }

    /// 時間指定（適応型取得分）の続き。各チェーンの
    /// 継続トークンから、タイムスタンプ付きが1件でも
    /// 増えるまで最大4ページ進める（通常一覧の
    /// nextTokenは触らない）
    private func loadMoreTimed() async {
        guard !loadingMore, !timedLoading, !sorting,
              timedNextTimedToken != nil
                || timedNextTopToken != nil
                || timedNextNewestToken != nil else { return }
        loadingMore = true
        loadMoreFailed = false
        touchRetained()
        let generation = timedGeneration
        let result = await TimedCommentFetcher.fetch(
            api: api, label: "時間指定",
            timedToken: timedNextTimedToken,
            topToken: timedNextTopToken,
            newestToken: timedNextNewestToken,
            seed: timedComments ?? [],
            moreOnly: true,
            shouldContinue: { generation == timedGeneration },
            onPage: { collected in
                guard generation == timedGeneration else { return }
                timedComments = collected
                if timestampOnly { refreshDisplayedCache() }
            })
        // 世代が変わっていたら捨てる（継続トークンは
        // 元のままなので再試行できる）
        if generation == timedGeneration {
            timedComments = result.comments
            timedNextTimedToken = result.comments.count >= 1000
                ? nil : result.nextTimedToken
            timedNextTopToken = result.comments.count >= 1000
                ? nil : result.nextTopToken
            timedNextNewestToken = result.comments.count >= 1000
                ? nil : result.nextNewestToken
            loadMoreFailed = result.failed
            refreshDisplayedCache()
            loadingMore = false
            touchRetained()
        }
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
                // キャンセルされるとonEndedが来ず基準が残る。
                // 開始位置が違うドラッグが来たら前回は
                // キャンセルされたとみなし、基準を現在値へ
                // 戻してから始める（古い基準のままだと
                // 次回ドラッグでパネルが跳ぶ）
                if dragStartHeight == nil
                    || dragStartLocation != value.startLocation {
                    dragStartHeight = min(
                        panelLayout.height ?? defaultHeight,
                        maxHeight ?? defaultHeight)
                    dragStartOffset = min(
                        max(panelLayout.offset, 0), defaultHeight)
                    dragStartLocation = value.startLocation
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
                dragStartLocation = nil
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
        let sentDraft = draft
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
                // 投稿中に書き足した分は消さない
                if draft == sentDraft { draft = "" }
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
            if draft == sentDraft { draft = "" }
        } else {
            postError = L("投稿に失敗しました。ログイン状態を確認してください。")
        }
        posting = false
    }
}

/// 保存先再生リスト選択シート（公式の「保存」）。
/// get_add_to_playlistで保存済み状態まで取り、チェックの
/// 付け外しで追加／解除する。取れなければ従来の一覧取得へ
/// 落とし、保存済み不明（チェックなし）で出す
struct SaveToPlaylistSheet: View {
    let video: VideoItem
    @Environment(\.dismiss) private var dismiss
    @State private var options: [SavePlaylistOption] = []
    @State private var isLoading = true
    @State private var busyIDs: Set<String> = []
    @State private var message: String?
    @State private var showCreate = false
    @State private var newTitle = ""
    @State private var creating = false
    @State private var newPrivacy = "PRIVATE"
    private let api = InnerTubeData()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(verbatim: L("再生リストに保存"))
                    .font(.headline)
                    .foregroundColor(YTColor.primaryText)
                Spacer()
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.subheadline.bold())
                        .foregroundColor(YTColor.primaryText)
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)
            .padding(.bottom, 8)
            if let message {
                Text(message)
                    .font(.caption)
                    .foregroundColor(.orange)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 8)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if isLoading {
                        ProgressView().tint(YTColor.primaryText)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 16)
                    }
                    ForEach(options) { option in
                        optionRow(option)
                    }
                    if !isLoading {
                        createRow
                    }
                }
            }
        }
        .background(YTColor.background)
        .task { await load() }
        .sheet(isPresented: $showCreate) {
            NavigationStack {
                Form {
                    TextField(L("新しい再生リスト名"),
                              text: $newTitle)
                    Picker(L("公開範囲"),
                           selection: $newPrivacy) {
                        Text(verbatim: L("公開"))
                            .tag("PUBLIC")
                        Text(verbatim: L("限定公開"))
                            .tag("UNLISTED")
                        Text(verbatim: L("非公開"))
                            .tag("PRIVATE")
                    }
                    .pickerStyle(.segmented)
                }
                .navigationTitle(LK("新しい再生リスト"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(
                        placement: .topBarLeading) {
                        Button(L("キャンセル")) {
                            showCreate = false
                        }
                    }
                    ToolbarItem(
                        placement: .topBarTrailing) {
                        Button(L("作成")) {
                            showCreate = false
                            Task { await create() }
                        }
                        .disabled(newTitle
                            .trimmingCharacters(
                                in: .whitespaces)
                            .isEmpty)
                    }
                }
            }
            .ytSheetContentWidth()
            .ytSheetBackground()
            // 横画面＋キーボードで固定220ptだと画面いっぱいに
            // なり公開範囲等が隠れるため、medium/largeにする
            .presentationDetents([.medium, .large])
        }
    }

    private var createRow: some View {
        Button {
            newTitle = ""
            showCreate = true
        } label: {
            HStack(spacing: 14) {
                Image(systemName: "plus")
                    .font(.title3)
                    .foregroundColor(YTColor.primaryText)
                    .frame(width: 56, height: 32)
                    .background(YTColor.surfaceDim)
                    .cornerRadius(6)
                Text(verbatim: L("新しい再生リスト"))
                    .font(.subheadline)
                    .foregroundColor(YTColor.primaryText)
                Spacer()
                if creating {
                    ProgressView()
                        .tint(YTColor.primaryText)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(creating)
    }

    private func create() async {
        let title = newTitle.trimmingCharacters(
            in: .whitespaces)
        guard !title.isEmpty else { return }
        creating = true
        defer { creating = false }
        if let id = await api.createPlaylist(
            title: title, videoID: video.id,
            privacy: newPrivacy) {
            message = nil
            options.append(SavePlaylistOption(
                playlist: PlaylistItem(
                    id: id, title: title),
                contains: true))
        } else {
            message = L("再生リストの作成に失敗しました。")
        }
    }

    private func load() async {
        // 曲用プレイリスト等はget_add_to_playlist応答に
        // 入らないことがあるため、自分のプレイリスト一覧も
        // 並行に取り、欠けた分を保存済み不明で足す
        async let mineTask = api.myPlaylists()
        async let musicTask = MusicAPI()
            .savePlaylistOptions(videoID: video.id)
        if let fetched = await api.savePlaylistOptions(
            videoID: video.id) {
            // 後で見るを先頭に
            var merged = fetched.sorted {
                ($0.id == "WL" ? 0 : 1) < ($1.id == "WL" ? 0 : 1)
            }
            var known = Set(merged.map(\.id))
            for playlist in (await mineTask) ?? []
            where !known.contains(playlist.id) {
                known.insert(playlist.id)
                merged.append(SavePlaylistOption(
                    playlist: playlist, contains: nil))
            }
            // Music側応答で保存済みが分かる分を埋める
            for music in await musicTask {
                if let index = merged.firstIndex(
                    where: { $0.id == music.id }) {
                    if merged[index].contains == nil {
                        merged[index].contains = music.contains
                    }
                } else {
                    known.insert(music.id)
                    merged.append(music)
                }
            }
            for linked in LinkedPlaylists.all()
            where !known.contains(linked.id) {
                merged.append(SavePlaylistOption(
                    playlist: linked, contains: nil))
            }
            options = merged
        } else {
            let playlists = (await mineTask) ?? []
            options = [SavePlaylistOption(
                playlist: PlaylistItem(
                    id: "WL", title: L("後で見る")),
                contains: nil)]
                + playlists.filter { $0.id != "WL" }.map {
                    SavePlaylistOption(
                        playlist: $0, contains: nil)
                }
        }
        isLoading = false
        await fillUnknownContains()
    }

    /// 保存済み不明（contains=nil）の分を、プレイリスト
    /// 中身と照合して埋める。曲用プレイリスト等は
    /// get_add_to_playlist応答に入らず、チェックが
    /// 付かないままになっていたため。続きページも
    /// 辿るが、際限なく取らないよう10ページまで
    private func fillUnknownContains() async {
        let unknown = options.filter { $0.contains == nil }
        guard !unknown.isEmpty else { return }
        let api = self.api
        let videoID = video.id
        await withTaskGroup(
            of: (String, Bool?).self
        ) { group in
            for option in unknown {
                group.addTask {
                    var continuation: String?
                    for _ in 0..<10 {
                        guard let page = try? await api
                            .playlist(
                                id: option.id,
                                continuation: continuation)
                        else { return (option.id, nil) }
                        if page.videos.contains(
                            where: { $0.id == videoID }) {
                            return (option.id, true)
                        }
                        guard let next = page.continuation
                        else { return (option.id, false) }
                        continuation = next
                    }
                    return (option.id, nil)
                }
            }
            for await (id, contains) in group {
                guard let contains,
                      let index = options.firstIndex(
                          where: { $0.id == id }),
                      options[index].contains == nil
                else { continue }
                options[index].contains = contains
            }
        }
    }

    private func optionRow(
        _ option: SavePlaylistOption) -> some View {
        let playlist = option.playlist
        return Button {
            Task { await toggle(option) }
        } label: {
            HStack(spacing: 14) {
                if playlist.id == "WL" {
                    Image(systemName: "clock")
                        .font(.title3)
                        .foregroundColor(YTColor.primaryText)
                        .frame(width: 56, height: 32)
                        .background(YTColor.surfaceDim)
                        .cornerRadius(6)
                } else {
                    CachedImage(url: playlist.thumbnailURL,
                                maxPixelSize: 168)
                        .frame(width: 56, height: 32)
                        .background(YTColor.surfaceDim)
                        .cornerRadius(6)
                        .clipped()
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(playlist.title)
                        .font(.subheadline)
                        .foregroundColor(YTColor.primaryText)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    if let count = playlist.videoCountText,
                       !count.isEmpty {
                        Text(count)
                            .font(.caption)
                            .foregroundColor(YTColor.secondaryText)
                            .lineLimit(1)
                    }
                }
                Spacer()
                if busyIDs.contains(playlist.id) {
                    ProgressView()
                        .tint(YTColor.primaryText)
                        .frame(width: 24, height: 24)
                } else {
                    Image(systemName: option.contains == true
                          ? "checkmark.square.fill" : "square")
                        .font(.title3)
                        .foregroundColor(
                            option.contains == true
                                ? YTColor.primaryText
                                : YTColor.secondaryText)
                        .frame(width: 24, height: 24)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(busyIDs.contains(playlist.id))
    }

    private func toggle(_ option: SavePlaylistOption) async {
        let playlist = option.playlist
        busyIDs.insert(playlist.id)
        defer { busyIDs.remove(playlist.id) }
        let removing = option.contains == true
        let ok = removing
            ? await api.removeFromPlaylist(
                playlistID: playlist.id, video: video)
            : await api.addToPlaylist(
                playlistID: playlist.id, videoID: video.id)
        if ok {
            message = nil
            if let index = options.firstIndex(
                where: { $0.id == playlist.id }) {
                options[index].contains = !removing
            }
        } else {
            message = removing
                ? Lf("「%@」からの削除に失敗しました。",
                     "\(playlist.title)")
                : Lf("「%@」への保存に失敗しました。",
                     "\(playlist.title)")
        }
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
/// Taskで持ち（行の寿命に依存しない）、完了を関係する
/// 行だけへ反映する。同じURLは1回だけ取得する。
/// ショートカット→URLの対応も覚え、画像URLが付いて
/// いない断片（ショートカット表記だけのrun）も、
/// 他の行で覚えた対応で画像化する。弾幕の画像なし
/// 絵文字判定（Danmaku.swift）も同じ対応表を使うため
/// internal
@MainActor
final class EmojiImageStore: ObservableObject {
    static let shared = EmojiImageStore()

    /// 絵文字ごとの変更通知。関係する行だけ再描画する
    private var changeSubjects:
        [String: PassthroughSubject<Void, Never>] = [:]
    /// 16ptへ縮小済み画像（キー=URL文字列）
    private var images: [String: UIImage] = [:]
    private var inFlight: Set<String> = []
    /// ショートカット表記（:_やーらし:等）→画像URL
    private var shortcutURLs: [String: URL] = [:]
    /// 覚えた順（上限を超えたら古い対応から落とすため）
    private var shortcutOrder: [String] = []
    /// 取得失敗したURLの再試行可能時刻と試行回数。
    /// ImageCache側の負キャッシュ（通信30秒・HTTP60秒等）
    /// が明ける頃に、ストア側で再試行する
    private var retryAfter: [String: Date] = [:]
    private var attempts: [String: Int] = [:]

    private init() {}

    /// segmentsに関係する絵文字の変更だけ流す。
    /// Subjectは絵文字キー（画像URL／カスタム絵文字の
    /// ショートカット／既知ショートカット）だけに作る。
    /// 通常テキスト断片ごとに作ると、チャットの全行分の
    /// 文字列が辞書に際限なく溜まるため。通常文中に
    /// 埋まった未知の :表記: は対象にしない（対応を
    /// 覚えた後の再描画で画像化される）
    func changes(for segments: [EmojiTextSegment])
        -> AnyPublisher<Void, Never> {
        var keys = Set<String>()
        for segment in segments {
            if let url = segment.emojiURL {
                keys.insert("url:" + url.absoluteString)
            }
            // 連結ショートカット中の各表記も対象にする。
            // ただしSubjectを作るのは、カスタム絵文字断片・
            // 画像URL付き断片の表記と、既に対応を覚えて
            // いる表記だけ（通常文中の任意の :文字列: や
            // 通常テキスト断片そのものでは増やさない）
            var rest = Substring(segment.text)
            while let open = rest.firstIndex(of: ":") {
                let afterOpen = rest.index(after: open)
                guard afterOpen < rest.endIndex,
                      let close = rest[afterOpen...]
                          .firstIndex(of: ":") else { break }
                let token = String(rest[open...close])
                if token.count > 2,
                   segment.isCustomEmoji
                       || segment.emojiURL != nil
                       || shortcutURLs[token] != nil {
                    keys.insert("text:" + token)
                }
                rest = rest[afterOpen...]
            }
        }
        if keys.isEmpty {
            return Empty<Void, Never>()
                .eraseToAnyPublisher()
        }
        let publishers = keys.map { key in
            subject(for: key).eraseToAnyPublisher()
        }
        return Publishers.MergeMany(publishers)
            .eraseToAnyPublisher()
    }

    private func subject(for key: String)
        -> PassthroughSubject<Void, Never> {
        if let existing = changeSubjects[key] {
            return existing
        }
        // 無制限に溜めない。落としたSubjectの購読者は
        // 次の再描画で作り直される（稀な全消し）
        if changeSubjects.count > 2048 {
            changeSubjects.removeAll()
        }
        let created = PassthroughSubject<Void, Never>()
        changeSubjects[key] = created
        return created
    }

    private func notify(_ keys: [String]) {
        for key in keys {
            changeSubjects[key]?.send(())
        }
    }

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

    /// 画像なし絵文字表示OFF時に本文が空になるか。
    /// 画像URLが引ける分（取得中含む）と通常文字が
    /// 残る場合はfalse。平文形式（断片なし）は
    /// 未知ショートカットと区別できないためfalse
    func isImagelessEmojiOnly(
        _ segments: [EmojiTextSegment]) -> Bool {
        guard !segments.isEmpty else { return false }
        var dropped = false
        for segment in segments {
            if resolvedURL(for: segment) != nil {
                return false
            }
            if !segment.isCustomEmoji {
                if !segment.text.trimmingCharacters(
                    in: .whitespacesAndNewlines).isEmpty {
                    return false
                }
                continue
            }
            if let pieces =
                splitKnownShortcuts(segment.text),
               pieces.contains(where: { piece in
                   piece.url != nil
                       || !piece.text.trimmingCharacters(
                           in: .whitespacesAndNewlines)
                           .isEmpty
               }) {
                // 既知分は画像が出せるため常時表示。
                // 平文分も現行表示では文字のまま残る
                return false
            }
            dropped = true
        }
        return dropped
    }

    /// ショートカット→URLの対応だけ覚える（画像取得は
    /// しない）。取得開始前の判定・学習用に使う
    func learnShortcuts(_ segments: [EmojiTextSegment]) {
        var learned: [String] = []
        for segment in segments {
            if let url = segment.emojiURL,
               segment.text.hasPrefix(":"),
               segment.text.hasSuffix(":"),
               segment.text.count > 2,
               shortcutURLs[segment.text] == nil {
                shortcutURLs[segment.text] = url
                shortcutOrder.append(segment.text)
                learned.append(segment.text)
            }
        }
        // 無制限に溜めない。古い対応から落とす（落とした分は
        // 次にその行が出た時に覚え直す。splitKnownShortcutsは
        // 全件走査のため、上限は性能面でも効く）
        if shortcutOrder.count > 512 {
            let drop = shortcutOrder.count - 384
            for shortcut in shortcutOrder.prefix(drop) {
                shortcutURLs[shortcut] = nil
            }
            shortcutOrder.removeFirst(drop)
        }
        if !learned.isEmpty {
            // そのショートカット表記を持つ行だけ反映する
            notify(learned.map { "text:" + $0 })
        }
    }

    /// 行が表示された時に呼ぶ。対応を覚え、未取得の
    /// 画像取得を開始する（取得自体はストアのTaskで
    /// 行い、行が消えても完了まで進む）
    func request(_ segments: [EmojiTextSegment]) {
        learnShortcuts(segments)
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
        // 失敗記録も無制限に溜めない（消えてもImageCache側の
        // 負キャッシュが再取得の間隔を守る）
        if attempts.count > 512 || retryAfter.count > 512 {
            attempts.removeAll()
            retryAfter.removeAll()
        }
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
        if images.count > 256 {
            images.removeAll()
            // 消えた画像の行も戻すため全通知（稀）
            for subject in changeSubjects.values {
                subject.send(())
            }
        }
        images[key] = Self.resized(image)
        var keys = ["url:" + key]
        for (shortcut, url) in shortcutURLs
        where url.absoluteString == key {
            keys.append("text:" + shortcut)
        }
        notify(keys)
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

/// 画像なし絵文字表示OFF時に本文が空になる行を
/// 行ごと隠す。後からショートカット対応を覚えたら
/// その行だけ戻るよう、関係する変更を購読する
private struct ImagelessEmojiOnlyHider<Content: View>: View {
    let segments: [EmojiTextSegment]
    var enabled = true
    @ViewBuilder let content: () -> Content
    private let store = EmojiImageStore.shared
    @State private var emojiRevision = 0
    @AppStorage(Settings.imagelessEmojiKey)
    private var imagelessEmojiOn = true

    var body: some View {
        let _ = emojiRevision
        Group {
            if enabled, !imagelessEmojiOn,
               store.isImagelessEmojiOnly(segments) {
                EmptyView()
            } else {
                content()
            }
        }
        .onReceive(store.changes(for: segments)) { _ in
            emojiRevision += 1
        }
    }
}

/// コメントプレビュー1件。画像なし絵文字表示OFF時に
/// 本文が空になる分は飛ばし、次の表示できる分を出す
private struct CommentPreviewRowView: View {
    let comments: [CommentItem]
    private let store = EmojiImageStore.shared
    @State private var emojiRevision = 0
    @AppStorage(Settings.imagelessEmojiKey)
    private var imagelessEmojiOn = true

    var body: some View {
        let _ = emojiRevision
        Group {
            if let comment = comments
                .pinnedThenCreatorFirst
                .first(where: {
                    // GIF付きはプレビューに出さず次を出す
                    $0.attachmentURL == nil
                        && (imagelessEmojiOn
                            || !store.isImagelessEmojiOnly(
                                $0.segments))
                }) {
                CommentRowView(comment: comment,
                               preview: true)
            }
        }
        .onReceive(store.changes(
            for: comments.flatMap(\.segments))) { _ in
            emojiRevision += 1
        }
    }
}

/// 絵文字断片付き本文（チャット・コメント共通）。
/// カスタム絵文字はEmojiImageStoreの画像をTextへ
/// 埋め込む。未取得の間はショートカット表記で出し、
/// 取得できたらその行だけ差し替わる。linkify時は
/// 通常テキスト断片にURL／タイムスタンプのリンク化も効く
private struct EmojiTextView: View {
    let segments: [EmojiTextSegment]
    /// 断片が無い時の平文
    let text: String
    var linkify: Bool = false
    var onSeek: ((Double) -> Void)? = nil
    private let store = EmojiImageStore.shared
    @State private var emojiRevision = 0
    @AppStorage(Settings.imagelessEmojiKey)
    private var imagelessEmojiOn = true

    /// 取得開始のきっかけ用。URL付き断片と
    /// ショートカット表記だけの断片の両方を見る
    private var requestKey: [String] {
        segments.map {
            $0.emojiURL?.absoluteString ?? $0.text
        } + [imagelessEmojiOn ? "on" : "off"]
    }

    var body: some View {
        let _ = emojiRevision
        return composedText
            .environment(\.openURL, OpenURLAction { url in
                if url.scheme == "ytlite-seek",
                   let seconds = Double(url.host ?? "") {
                    onSeek?(seconds)
                    return .handled
                }
                return .systemAction
            })
            .onReceive(store.changes(for: segments)) { _ in
                emojiRevision += 1
            }
            .task(id: requestKey) {
                // 取得はストア側Taskで行うため、この行の
                // taskがキャンセルされても完了まで進み、
                // 関係する行だけに反映される。
                // 画像が出せる分は常時表示のため、
                // トグルに関係なく取得・学習する
                store.request(segments)
            }
    }

    private var composedText: Text {
        var result = Text(verbatim: "")
        if segments.isEmpty {
            // 平文形式。既知ショートカットは画像が
            // 出せる分なのでトグルに関係なく残す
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
                // 既知分（url有り）は画像が出せるため
                // 常時表示し、画像未取得の間は表記のまま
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
            } else if !imagelessEmojiOn,
                      segment.isCustomEmoji,
                      store.resolvedURL(for: segment) == nil {
                // 画像URLが引けない分（□になる分）だけ
                // トグルOFFで落とす。URL有りは取得中でも
                // ショートカット表記で残し、取得後に画像化
                continue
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

/// ライブチャットのヘッダー（タイトル＋設定Menu）。
/// メッセージ更新のたびに親が再評価され、UIKit-backedな
/// Menuボタンまで更新されて点滅するため、表示入力が
/// 変わらない間はEquatableで再評価を止める。
/// クロージャが掴む値（modeToken・各continuation等）も
/// 比較に入れ、変わったら作り直して古いクロージャを
/// 使わせない
private struct LiveChatHeaderView: View, Equatable {
    let isReplay: Bool
    let showingTop: Bool
    let viewerCount: String?
    let showsReload: Bool
    let modeToken: String?
    let initialContinuation: String
    let topContinuation: String?
    let allContinuation: String?
    let liveChatInterval: Double
    let imagelessEmojiOn: Bool
    let showsHandle: Bool
    let showsClose: Bool
    /// テーマ（QLED等）・表示言語が変わったら色・文言を
    /// 作り直すためのキー
    let appearanceKey: String
    let onReload: () -> Void
    let onSwitchMode: (Bool) -> Void
    let onIntervalChange: (Double) -> Void
    let onImagelessChange: (Bool) -> Void
    let onHide: (() -> Void)?

    static func == (lhs: LiveChatHeaderView,
                    rhs: LiveChatHeaderView) -> Bool {
        lhs.isReplay == rhs.isReplay
            && lhs.showingTop == rhs.showingTop
            && lhs.viewerCount == rhs.viewerCount
            && lhs.showsReload == rhs.showsReload
            && lhs.modeToken == rhs.modeToken
            && lhs.initialContinuation
                == rhs.initialContinuation
            && lhs.topContinuation == rhs.topContinuation
            && lhs.allContinuation == rhs.allContinuation
            && lhs.liveChatInterval == rhs.liveChatInterval
            && lhs.imagelessEmojiOn == rhs.imagelessEmojiOn
            && lhs.showsHandle == rhs.showsHandle
            && lhs.showsClose == rhs.showsClose
            && lhs.appearanceKey == rhs.appearanceKey
    }

    var body: some View {
        VStack(spacing: 0) {
            if showsHandle {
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
                            Text(verbatim: showingTop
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
                if showsReload {
                    Button {
                        onReload()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.body)
                            .foregroundColor(YTColor.primaryText)
                            .frame(width: 36, height: 36)
                            .contentShape(Rectangle())
                            .accessibilityLabel(L("再読み込み"))
                    }
                }
                Menu {
                    Button {
                        onSwitchMode(true)
                    } label: {
                        if showingTop {
                            Label(L("上位のメッセージ"),
                                  systemImage: "checkmark")
                        } else {
                            Text(verbatim: L("上位のメッセージ"))
                        }
                    }
                    Button {
                        onSwitchMode(false)
                    } label: {
                        if !showingTop {
                            Label(L("すべてのメッセージ"),
                                  systemImage: "checkmark")
                        } else {
                            Text(verbatim: L("すべてのメッセージ"))
                        }
                    }
                    if !isReplay {
                        Divider()
                        Menu(L("更新間隔")) {
                            ForEach([0.0, 1, 2, 5],
                                    id: \.self) { sec in
                                Button {
                                    onIntervalChange(sec)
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
                    Divider()
                    Toggle(LK("画像なし絵文字を表示"),
                           isOn: Binding(
                               get: { imagelessEmojiOn },
                               set: onImagelessChange))
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .font(.body)
                        .foregroundColor(YTColor.primaryText)
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                        .accessibilityLabel(L("その他"))
                }
                if showsClose {
                    Button {
                        onHide?()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.body)
                            .foregroundColor(YTColor.primaryText)
                            .frame(width: 36, height: 36)
                            .contentShape(Rectangle())
                            .accessibilityLabel(L("閉じる"))
                    }
                }
            }
            .padding(.leading, 12)
            .padding(.trailing, 4)
            .padding(.vertical, 4)
        }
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
    /// 入力中テキストの外部保持先（縦／横パネルを
    /// 切り替えても下書きが消えないよう呼び出し側が持つ）
    var externalDraft: Binding<String>? = nil
    /// 高さ・下ずれはコメントパネルと同じ専用状態に置き、枠
    /// モディファイアだけが購読する（ドラッグで一覧を再評価しない）
    // 購読するとドラッグで一覧全体が再評価されるため保持のみ
    @State private var panelLayout = CommentPanelLayoutState()
    @State private var dragStartHeight: CGFloat? = nil
    @State private var dragStartOffset: CGFloat = 0
    /// 進行中ドラッグの開始位置。キャンセルでonEndedが
    /// 来なかった場合に、次のドラッグと区別するため
    @State private var dragStartLocation: CGPoint? = nil
    /// キーボード高さ（コメントパネルと同じ実測方式。
    /// 横全画面では画面の約半分を占めるため、入力欄を
    /// 持ち上げないとキーボードに完全に隠れる）
    @State private var keyboardHeight: CGFloat = 0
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
    @AppStorage(Settings.imagelessEmojiKey)
    private var imagelessEmojiOn = true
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
    private let emojiStore = EmojiImageStore.shared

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

    /// 上のバー＋ヘッダー（bodyの型検査が重くなりすぎたため分割）。
    /// 設定MenuはEquatable子ビューに切り出し、メッセージ
    /// 更新だけでは再評価しない（点滅防止）。ドラッグと
    /// スパチャ滞在の記録は外側に付け、従来通り効かせる
    private var chatHeader: some View {
        LiveChatHeaderView(
            isReplay: isReplay,
            showingTop: showingTop ?? startsWithTop ?? true,
            viewerCount: viewerCount,
            showsReload: messages.isEmpty,
            modeToken: modeToken,
            initialContinuation: initialContinuation,
            topContinuation: topContinuation,
            allContinuation: allContinuation,
            liveChatInterval: liveChatInterval,
            imagelessEmojiOn: imagelessEmojiOn,
            showsHandle: defaultHeight != nil,
            showsClose: onHide != nil,
            appearanceKey: (UserDefaults.standard.string(
                forKey: Settings.themeModeKey) ?? "")
                + (L10n.isEnglish ? "|en" : "|ja"),
            onReload: { reloadChat() },
            onSwitchMode: { switchMode(top: $0) },
            onIntervalChange: { liveChatInterval = $0 },
            onImagelessChange: { imagelessEmojiOn = $0 },
            onHide: onHide)
        .equatable()
        .contentShape(Rectangle())
        .gesture(panelDragGesture)
        .onChange(of: messages) { _, newMessages in
            for message in newMessages
            where message.superChat != nil
                && superChatSeenAt[message.id] == nil {
                superChatSeenAt[message.id] = Date()
            }
            // 滞在表示が終わった分・一覧から消えた分を
            // 溜め続けない（長時間配信での無期限成長防止）
            if superChatSeenAt.count > 100 {
                let currentIDs = Set(newMessages.map(\.id))
                let cutoff = Date()
                    .addingTimeInterval(-3600)
                superChatSeenAt = superChatSeenAt.filter {
                    currentIDs.contains($0.key)
                        && $0.value > cutoff
                }
            }
        }
    }

    /// スパチャ上部滞在（同上）
    @ViewBuilder
    private var superChatTicker: some View {
            // スパチャが無い間はTimelineView自体を置かず、
            // 0.5秒ごとの起床・全件filterを止める。
            // 滞在中の分がある時だけ指定時間残す
            if messages.contains(where: {
                $0.superChat?.tickerDurationSec != nil
                    && superChatSeenAt[$0.id] != nil
            }) {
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
    }

    private var pinnedID: String? {
        messages.last(where: { $0.isPinned })?.id
    }

    /// 固定コメント（同上）
    @ViewBuilder
    private var pinnedBanner: some View {
            if pinnedAppeared,
               let pinned = messages.last(where: { $0.isPinned }),
               pinned.id != dismissedPinnedID,
               imagelessEmojiOn
                   || !emojiStore.isImagelessEmojiOnly(
                       pinned.segments) {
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
                            .accessibilityLabel(L("閉じる"))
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
                // 一覧スクロールでキーボードを閉じる
                // （コメント一覧と同じ。下書きは保持される）
                .scrollDismissesKeyboard(.immediately)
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
            if !isReplay, Settings.isLoggedIn {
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
            // キーボード表示中に開かれた場合の初期化
            // （コメントパネルと同じ理由）
            keyboardHeight = KeyboardHeightStore.shared.height
            withAnimation(.easeOut(duration: 0.35).delay(0.1)) {
                pinnedAppeared = true
            }
            // 前回閉じた時の下書きを戻す
            if draft.isEmpty,
               let saved = externalDraft?.wrappedValue,
               !saved.isEmpty {
                draft = saved
            }
        }
        .onChange(of: draft) { _, value in
            externalDraft?.wrappedValue = value
        }
        // 外部保持側（下部パネル／全画面欄）で下書きが
        // 変わったら追従する。両方が同時に生きても
        // 下書きが分かれて上書き・消失・再送にならない
        .onChange(of: externalDraft?.wrappedValue) { _, value in
            if let value, draft != value { draft = value }
        }
        // 回転で残った小さい下ずれを戻す（コメントと同じ）
        .onChange(of: defaultHeight) { _, _ in
            guard dragStartHeight == nil,
                  panelLayout.offset > 0,
                  panelLayout.offset <= 60 else { return }
            withAnimation(.easeInOut(duration: 0.2)) {
                panelLayout.offset = 0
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
            keyboardHeight: keyboardHeight,
            panelBottomOffset: 0,
            bottomSafePadding: 24))
        .onReceive(NotificationCenter.default.publisher(
            for: UIResponder.keyboardWillChangeFrameNotification)) { note in
            guard let frame = note.userInfo?[
                    UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
            else { return }
            let screenHeight = UIScreen.main.bounds.height
            let height = max(0, screenHeight - frame.minY)
            let duration = note.userInfo?[
                UIResponder.keyboardAnimationDurationUserInfoKey]
                as? Double ?? 0.25
            withAnimation(.easeOut(duration: duration)) {
                keyboardHeight = height
            }
        }
        .task(id: (modeToken ?? initialContinuation) + "\(chatRefreshCounter)") {
            if isReplay {
                await pollReplay(from: modeToken ?? initialContinuation)
            } else {
                await poll(from: modeToken ?? initialContinuation)
            }
        }
        .task {
            if !isReplay, Settings.isLoggedIn {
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
        let sentDraft = draft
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
                if draft == sentDraft { draft = "" }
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
                if (!message.segments.isEmpty
                    || !message.text.isEmpty),
                   imagelessEmojiOn
                       || !emojiStore.isImagelessEmojiOnly(
                           message.segments) {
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
        } else if !imagelessEmojiOn,
                  emojiStore.isImagelessEmojiOnly(
                      message.segments) {
            // 画像なし絵文字だけの行は行ごと出さない
            EmptyView()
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
                // キャンセルされるとonEndedが来ず基準が残る。
                // 開始位置が違うドラッグが来たら前回は
                // キャンセルされたとみなし、基準を現在値へ
                // 戻してから始める（古い基準のままだと
                // 次回ドラッグでパネルが跳ぶ）
                if dragStartHeight == nil
                    || dragStartLocation != value.startLocation {
                    dragStartHeight = min(
                        panelLayout.height ?? defaultHeight,
                        maxHeight ?? defaultHeight)
                    dragStartOffset = min(
                        max(panelLayout.offset, 0), defaultHeight)
                    dragStartLocation = value.startLocation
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
                dragStartLocation = nil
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

    private func reloadChat() {
        LiveChatHub.shared.reset(
            initialToken: modeToken ?? initialContinuation)
        chatRefreshCounter += 1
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
            let fresh = batch.filter { !known.contains($0.id) }
            // 新着0件では書かない（再評価の無駄と点滅防止。
            // リセット時は上で既に空へ戻している）
            guard !fresh.isEmpty else { return }
            messages += fresh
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
            let known = Set(messages.map(\.id))
            let fresh = batch.filter { !known.contains($0.id) }
            // 新着0件の更新では何も書かない（空配列の追加でも
            // @State代入として全体が再評価され、ヘッダーの
            // 設定ボタンが点滅するため）
            guard !fresh.isEmpty else { return }
            let wasNearBottom = tracker.isNearBottom
            tracker.wasNearBottomAtGrowth = wasNearBottom
            tracker.lastGrowthAt = Date()
            messages += fresh
            // 読書中に新着が来たら「新着あり」を出す
            if initialScrollDone, !wasNearBottom,
               !hasNewMessages {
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
            // 自動切替の判定は最初の3秒だけ。以後は購読を
            // 保つだけなので長く眠る（1秒起床を続けない）
            try? await Task.sleep(
                nanoseconds: waited < 3
                    ? 1_000_000_000 : 60_000_000_000)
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
