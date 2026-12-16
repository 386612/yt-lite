import SwiftUI
import UIKit

/// 公式アプリと同じ5タブ構成。動画ページは全面表示し、
/// 閉じるとフローティングミニプレーヤーになる。
struct RootView: View {
    @StateObject private var session = PlaybackSession()
    @State private var selectedTab = 0
    @State private var previousTab = 0
    @State private var showCreateSheet = false
    /// 現在タブ再タップで増える信号（各タブが最上部へスクロール）
    @State private var scrollTopSignals = [0, 0, 0, 0, 0]
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(Settings.liquidGlassKey) private var liquidGlass = true
    /// 自前従来型タブバーの実測高さ（ショート画面の下端余白に使う）
    @State private var classicTabBarHeight: CGFloat = 51

    /// iOS 26で既存デザインの時だけ、システムの浮遊カプセル型
    /// タブバーを隠して自前の従来型タブバーに替える。
    /// toolbarBackgroundを不透明にしても形は戻らないため。
    private var useClassicTabBar: Bool {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            return !liquidGlass
        }
        #endif
        return false
    }

    /// Liquid Glass（iOS 26の浮遊タブバー）時だけ、ショート下端と
    /// タブバーの間に空ける隙間。シークバーがタブバーに近すぎて
    /// 掴みにくいため。既存デザイン・旧iOSでは従来通り0
    private var shortsTabBarGap: CGFloat {
        #if compiler(>=6.2)
        if liquidGlass, #available(iOS 26.0, *) {
            return 10
        }
        #endif
        return 0
    }

    private var tabSelection: Binding<Int> {
        Binding(
            get: { selectedTab },
            set: { newValue in
                if newValue == selectedTab, newValue != 2 {
                    scrollTopSignals[newValue] += 1
                } else {
                    selectedTab = newValue
                }
            }
        )
    }

    /// 既存デザイン用の従来型タブバー（全幅・上端に区切り線）。
    /// 常にすりガラスで、後ろのコンテンツがぼけて透ける。
    /// ショート表示中だけ、すりガラスの後ろは黒にする
    /// （ショート映像はバーの後ろへ伸ばさず、見えないようにする）。
    /// タップはtabSelection経由で、再タップ最上部スクロールと
    /// ＋の作成シートもシステムタブバー時と同じ挙動になる。
    private var classicTabBar: some View {
        let isShorts = selectedTab == 1
        let items: [(icon: String, label: String)] = [
            ("house", "ホーム"),
            ("bolt.square", "ショート"),
            ("plus.circle", ""),
            ("rectangle.stack", "登録チャンネル"),
            ("person.crop.circle", "マイページ"),
        ]
        return VStack(spacing: 0) {
            Divider().overlay(isShorts
                              ? Color.white.opacity(0.18)
                              : YTColor.divider)
            HStack(spacing: 0) {
                ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                    Button {
                        tabSelection.wrappedValue = index
                    } label: {
                        VStack(spacing: 2) {
                            Image(systemName: item.icon)
                                .font(.system(size: index == 2 ? 28 : 20))
                                .frame(height: 28)
                            if !item.label.isEmpty {
                                Text(item.label)
                                    .font(.system(size: 10))
                                    .lineLimit(1)
                            }
                        }
                        // ショート時は黒地のすりガラス上なので、
                        // テーマによらず白系で読めるようにする
                        .foregroundColor(isShorts
                                         ? (selectedTab == index
                                            ? Color.white
                                            : Color.white.opacity(0.6))
                                         : (selectedTab == index
                                            ? YTColor.primaryText
                                            : YTColor.secondaryText))
                        .frame(maxWidth: .infinity)
                        .padding(.top, 6)
                        .padding(.bottom, 2)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .background {
            ZStack {
                if isShorts {
                    // ショート時はすりガラスの後ろを黒にする
                    // （ライトテーマでもショートの黒背景が途切れず、
                    // 映像はタブバーの手前で止まったまま見えない）
                    Color.black
                    Rectangle().fill(.ultraThinMaterial)
                    Color.black.opacity(0.4)
                } else {
                    // すりガラス＋テーマ色の薄い被せ。後ろの
                    // コンテンツがぼけて透けつつ、文字が読める濃さ
                    Rectangle().fill(.ultraThinMaterial)
                    YTColor.background.opacity(0.65)
                }
            }
            .ignoresSafeArea(edges: .bottom)
            .animation(.easeInOut(duration: 0.2), value: isShorts)
        }
    }

    private func updateMiniRestingFrame(_ frame: CGRect) {
        guard frame.width > 0, frame.height > 0 else { return }
        let current = session.miniRestingFrame
        if abs(current.minX - frame.minX) > 0.5
            || abs(current.minY - frame.minY) > 0.5
            || abs(current.width - frame.width) > 0.5
            || abs(current.height - frame.height) > 0.5 {
            session.miniRestingFrame = frame
        }
    }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            TabView(selection: tabSelection) {
                HomeView(selectedTab: $selectedTab, scrollTopSignal: scrollTopSignals[0])
                    .tabItem { Label("ホーム", systemImage: "house") }
                    .tag(0)
                    .modifier(YTHideSystemTabBar(hidden: useClassicTabBar))

                // safeAreaInsetはTabView自体に付けてもタブ内コンテンツへ
                // 伝わらず、自前タブバーが下部に重なる。ショートは
                // ページ下端にUIが固定されるため、バーの高さ分を
                // 明示的に空ける
                ShortsView(isActive: selectedTab == 1,
                           bottomInset: useClassicTabBar
                               ? classicTabBarHeight : 0,
                           tabBarGap: shortsTabBarGap)
                    .tabItem { Label("ショート", systemImage: "bolt.square") }
                    .tag(1)
                    .modifier(YTHideSystemTabBar(hidden: useClassicTabBar))

                Color.clear
                    .tabItem { Label("", systemImage: "plus.circle") }
                    .tag(2)
                    .modifier(YTHideSystemTabBar(hidden: useClassicTabBar))

                SubscriptionsView(selectedTab: $selectedTab, scrollTopSignal: scrollTopSignals[3])
                    .tabItem { Label("登録チャンネル", systemImage: "rectangle.stack") }
                    .tag(3)
                    .modifier(YTHideSystemTabBar(hidden: useClassicTabBar))

                MyPageView(scrollTopSignal: scrollTopSignals[4])
                    .tabItem { Label("マイページ", systemImage: "person.crop.circle") }
                    .tag(4)
                    .modifier(YTHideSystemTabBar(hidden: useClassicTabBar))
            }
            .tint(YTColor.primaryText)
            // iOS 26はシステムのLiquid Glassタブバー、旧iOSは不透明
            // （映像が透けて茶色っぽくなるのを防ぐ）
            .modifier(YTTabBarStyle(liquidGlass: liquidGlass))
            // 既存デザイン（iOS 26）では自前の従来型タブバーを
            // 下端に敷き、その分コンテンツのセーフエリアを縮める
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if useClassicTabBar {
                    classicTabBar
                        .background {
                            GeometryReader { geo in
                                Color.clear
                                    .onAppear {
                                        classicTabBarHeight = geo.size.height
                                    }
                                    .onChange(of: geo.size.height) { _, height in
                                        classicTabBarHeight = height
                                    }
                            }
                        }
                }
            }

            // ミニプレーヤーは動画ページ表示中も階層に残す（表示中は
            // 透明＋操作無効）。最小化・拡大は動画ページ側プレーヤー自体が
            // 進行度補間で実位置まで移動し、着地でこちらへ差し替わる。
            // 動画ページ（zIndex 10）より手前に置く：差し替えの
            // クロスフェード中にフェードアウト側へ被って隠れないため
            if session.currentVideo != nil {
                MiniPlayerView(session: session)
                    // 定位置の実測フレームをセッションへ渡す。
                    // 最小化遷移の着地位置を計算値で求めると
                    // タブバー実高さと食い違い、侵入して戻る動きになる。
                    // 内部のoffset（スナップ位置）はレイアウトに
                    // 影響しないため、ここでは定位置が測れる
                    .background {
                        GeometryReader { geo in
                            Color.clear
                                .onAppear {
                                    updateMiniRestingFrame(
                                        geo.frame(in: .global))
                                }
                                .onChange(of: geo.frame(in: .global)) {
                                    _, frame in
                                    updateMiniRestingFrame(frame)
                                }
                        }
                    }
                    .padding(.trailing, 10)
                    .padding(.bottom, 58) // タブバーの上
                    // 差し替え直前（miniRevealed）から先に表示して
                    // 動画ページ側プレーヤーに重ねる。差し替えと同時に
                    // 出すと初回フレーム待ちで黒く点滅する。
                    // opacity変化にアニメーションを付けない
                    // （親の.animationが効くとフェードインして
                    // 明滅して見える）
                    // 消去時はminiClosingでフェードアウトしてから
                    // 階層から外れる（いきなり消えない）
                    .opacity((session.showsMiniPlayer || session.miniRevealed)
                             && !session.miniClosing ? 1 : 0)
                    .animation(nil, value: session.showsMiniPlayer)
                    .animation(nil, value: session.miniRevealed)
                    .animation(.easeOut(duration: 0.25),
                               value: session.miniClosing)
                    .allowsHitTesting(session.showsMiniPlayer
                                      && !session.miniClosing)
                    .transition(.identity)
                    .zIndex(20)
            }

            // 最小化遷移中のタッチ吸収。遷移中に触ると動画ページ側の
            // ドラッグ判定が進行度を0へ戻し、急に動画ページが
            // 再表示されてしまうため、完了までタッチを受け付けない
            if session.isMinimizing {
                Color.clear
                    .contentShape(Rectangle())
                    .zIndex(15)
            }

            // 動画ページは全面オーバーレイ（fullScreenCoverの既定遷移より
            // ミニプレーヤーとの拡大/縮小が自然につながる）
            if let video = session.presentedVideo {
                VideoPageContainer(video: video)
                    .environmentObject(session)
                    // 背景はVideoView側の1枚だけ（ここにも重ねると
                    // フェードしても黒が残り、裏のフィードが透けない）
                    .modifier(OpenFromThumbnail(session: session))
                    .transition(.opacity)
                    .zIndex(10)
            }

        }
        // 全画面は同一階層のオーバーレイ。インターフェース自体が
        // 横向きに回転し、解除時は縦に戻る（公式方式。
        // fullScreenCoverのジャンプは使わない）
        .overlay {
            if session.isFullscreen {
                GeometryReader { geo in
                    fullscreenOverlay(size: geo.size,
                                      safeTop: geo.safeAreaInsets.top)
                }
                .ignoresSafeArea()
                // 挿入・除去にフェードを付けない（回転アニメーションの
                // トランザクションに乗ると一回黒く点滅して見える）
                .transition(.identity)
                .animation(nil, value: session.isFullscreen)
            }
        }
        .statusBarHidden(session.isFullscreen)
        // インターフェースが実際に横向きかを実寸でセッションへ伝える
        // （ジェスチャー座標変換と全画面解除の完了判定に使う）
        .background {
            GeometryReader { geo in
                Color.clear
                    .onAppear {
                        session.interfaceIsLandscape =
                            geo.size.width > geo.size.height
                        session.capturePortraitSafeTop()
                    }
                    .onChange(of: geo.size) { _, size in
                        let landscape = size.width > size.height
                        if session.interfaceIsLandscape != landscape {
                            session.interfaceIsLandscape = landscape
                        }
                        session.capturePortraitSafeTop()
                    }
            }
        }
        .background(YTColor.background)
        .environmentObject(session)
        .animation(.spring(response: 0.45, dampingFraction: 0.86),
                   value: session.presentedVideo?.id)
        .onChange(of: selectedTab) { _, tab in
            if tab == 2 {
                // ＋はタブ遷移ではなく作成シート（公式方式）
                selectedTab = previousTab
                showCreateSheet = true
            } else {
                previousTab = tab
            }
        }
        .onAppear {
            // 端末の物理的な向きの変化を受け取る（手動全画面中に
            // 横→縦と回した時の自動解除と、手動解除の抑止解除に使う）
            UIDevice.current.beginGeneratingDeviceOrientationNotifications()
        }
        .onReceive(NotificationCenter.default.publisher(
            for: UIDevice.orientationDidChangeNotification)) { _ in
            session.handleDeviceOrientation()
        }
        .onChange(of: scenePhase) { _, phase in
            // 自動PiPの判定が効く前に、現在設定をコントローラへ
            // 再適用する（設定変更の反映漏れでOFFでも始まっていた）
            if phase == .inactive || phase == .background {
                session.refreshAutoPiPSetting()
            }
            guard phase == .background else { return }
            if !Settings.backgroundPlayback {
                // バックグラウンド再生OFFなら一時停止
                session.player.pause()
            } else if Settings.autoPiP {
                // ホームに戻ったら再生中動画をPiPへ（公式方式）
                session.startPiPIfPlaying()
            }
            // バックグラウンド再生ON・自動PiP OFFなら音声だけ継続
        }
        .sheet(isPresented: $showCreateSheet) {
            CreateSheetView()
                .ytSheetBackground()
                .presentationDetents([.height(280)])
                .presentationDragIndicator(.visible)
        }
    }
}

extension RootView {
    /// 全画面プレーヤー。回転はインターフェース回転一本に統一する。
    /// 以前は回転アニメーション中を手動回転・拡大補間
    /// （fullscreenProgress）で繋いでいたが、映像が手動で90度
    /// 回った後にインターフェースも90度回り、2回回転して見えた。
    /// オーバーレイは現在の実寸いっぱいに置くだけで、システムの
    /// 回転アニメーションにそのまま乗る（公式方式）。
    @ViewBuilder
    func fullscreenOverlay(size: CGSize, safeTop: CGFloat) -> some View {
        // 枠の高さ・上端位置は進行度で連続補間する。以前は縦向きか
        // どうかの二値で切り替えていたため、回転途中で枠が跳び、
        // プレーヤーがダイナミックアイランドに隠れるくらい上がって
        // から下がり、最後に定位置へワープして見えた。
        // 進行度0ではインライン位置（セーフエリア下の16:9）と
        // 完全に一致し、1では全面になる
        let progress = session.fullscreenProgress
        // 上下プル中は回転させず垂直にだけずらす（公式方式）
        let dragOffset = session.fullscreenDragOffset
        let dragAmount = min(abs(dragOffset) / 500, 1)
        // インライン高さは短辺基準で固定する。現在の幅基準だと
        // 回転途中で幅と高さが入れ替わる瞬間に高さが跳び、
        // 拡大がガタつき、縦戻りで黒点滅して見えていた
        let shortSide = min(size.width, size.height)
        let inlineHeight = shortSide * 9.0 / 16.0
        let baseHeight = inlineHeight
            + (size.height - inlineHeight) * progress
        // 上プルで入った時の開始倍率（インライン側の下端固定拡大
        // 1+プル量*0.27と一致させる）
        let pullScale = 1 + session.fullscreenStartPull * 0.27
        // 縦→横の間、枠の大きさは進行度ではなくインターフェースの
        // 実寸に追従させる。進行度でプル倍率を消す形だと、回転開始が
        // 遅れた回だけ進行度が先に進んで枠が一回小さくなってから
        // 拡大していた。開始時の大きさを下限にし、実寸がそれを
        // 超えた分だけ広げることで、縮む区間を無くす。
        // 高さも16:9を保ちつつ開始時の高さを下限にする
        // その他の動画欄は映像の上に半透明の幕で重なる（公式方式）。
        // 枠は縮めない：スクショでも映像は全面のまま透けて見える
        let frameWidth = session.fullscreenEntering
            ? max(size.width, shortSide * pullScale)
            : size.width
        let playerHeight = max(
            session.fullscreenEntering
                ? min(frameWidth * 9.0 / 16.0,
                      max(baseHeight, inlineHeight * pullScale))
                : baseHeight, 1)
        // 着地位置はステータスバー表示中に記録したセーフエリアを使う。
        // 全画面中はステータスバー非表示でその場の値が変わり、
        // インライン位置とずれてワープするため
        let topInset = max(safeTop, session.portraitSafeTop)
        // 縦→横では下端をインラインの下端に固定したまま枠を広げる
        // （上プル拡大と同じ下端固定）。枠が画面高さを超える分は
        // 上端0で止まる。進行度でオフセットを消す形だと、回転が
        // 遅れた回に枠が先に上へ跳んでいた
        let portraitTop = topInset
            - session.fullscreenStartPull * 60
        let frameTop = session.fullscreenEntering
            ? max(0, topInset + inlineHeight - playerHeight)
            : portraitTop * (1 - progress)

        ZStack(alignment: .top) {
            // プル中は少し透けて裏の動画ページが見える。
            // インライン位置へ戻るにつれて背景も透明になる
            Color.black
                .opacity(Double(progress)
                         * (1 - Double(dragAmount) * 0.55))
            FullscreenPlayerView(controller: session.player,
                                 interfaceLandscape: size.width > size.height)
                .environmentObject(session)
                .frame(width: frameWidth,
                       height: playerHeight)
                .offset(y: frameTop
                        + dragOffset * progress)
                .scaleEffect(1 - dragAmount * 0.08 * progress)
        }
        .frame(width: size.width, height: size.height)
    }
}

/// 動画ページのコンテナ（チャンネル等への遷移は自前スタック）。
/// NavigationStackで包むと、push遷移で下が透けないようSwiftUIが
/// 各画面のホスティングビューに不透明背景を敷くため、下ドラッグで
/// ページ背景を透明化しても黒が残り、裏のフィードが透けなかった。
/// 自前スタックなら動画ページの下にフィードがそのまま存在し続ける。
struct VideoPageContainer: View {
    let video: VideoItem
    @EnvironmentObject private var session: PlaybackSession
    @State private var path: [Route] = []

    var body: some View {
        ZStack {
            VideoView(video: video, path: $path)
                .id(video.id)

            ForEach(Array(path.enumerated()), id: \.offset) { index, route in
                RoutePage(route: route, path: $path)
                    .zIndex(Double(index + 1))
                    .transition(.move(edge: .trailing))
            }
        }
        .animation(.easeInOut(duration: 0.28), value: path.count)
        // チャンネル等のページ上で動画を選んだら、スタックを閉じて
        // 動画ページを見せる。閉じないと open() で下の動画が差し替わるだけで
        // チャンネルページが覆い続け、タップが無反応に見える
        .onChange(of: session.openCounter) { _, _ in
            if !path.isEmpty { path = [] }
        }
    }
}

/// 自前スタックで開くページ（戻るボタン＋タイトルバー付き、不透明背景）
struct RoutePage: View {
    let route: Route
    @Binding var path: [Route]

    private var title: String {
        switch route {
        case .channel: return ""
        case .notifications: return "通知"
        case .playlist(_, let title): return title
        case .history: return "履歴"
        case .downloads: return "オフライン"
        case .subscribedChannels: return "登録チャンネル"
        }
    }

    private var isChannel: Bool {
        if case .channel = route { return true }
        return false
    }

    var body: some View {
        VStack(spacing: 0) {
            if !isChannel {
                HStack(spacing: 12) {
                    backButton
                    Text(title)
                        .font(.headline)
                        .foregroundColor(YTColor.primaryText)
                        .lineLimit(1)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .frame(height: 48)
                .background(YTColor.background)
            }
            RouteDestination(route: route, path: $path)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(YTColor.background)
        // 自前スタック内であることを伝え、各ページ側で戻る
        // ボタンを二重に出させない（ここのバーが担当する）
        .environment(\.ytInCustomStack, true)
        // チャンネルページの戻るボタンはChannelView自身が
        // バナー上に持つ（ホーム等から開いた時と共通化するため）
    }

    private var backButton: some View {
        Button {
            if !path.isEmpty { path.removeLast() }
        } label: {
            Image(systemName: "chevron.left")
                .font(.body.bold())
                .foregroundColor(YTColor.primaryText)
                .frame(width: 32, height: 32)
                .contentShape(Rectangle())
        }
        // Liquid Glass時のみガラス円、既存デザインでは素のまま
        // （他ページの戻るボタンと見た目を揃える）
        .ytGlassCircleOnly(size: 36)
    }
}

/// Route の遷移先を共通化
struct RouteDestination: View {
    let route: Route
    @Binding var path: [Route]

    var body: some View {
        switch route {
        case .channel(let channelID):
            ChannelView(channelID: channelID, path: $path)
        case .notifications:
            NotificationsView(path: $path)
        case .playlist(let id, let title):
            PlaylistView(playlistID: id, title: title, path: $path)
        case .history:
            HistoryView(path: $path)
        case .downloads:
            DownloadsView(path: $path)
        case .subscribedChannels:
            SubscribedChannelsView(path: $path)
        }
    }
}

/// カードのサムネイル位置・大きさから動画ページへ拡大する遷移（公式方式）。
/// ページ上端のプレーヤーがサムネイルに重なる姿から始め、
/// 下部コンテンツはVideoView側でフェードインする。
struct OpenFromThumbnail: ViewModifier {
    @ObservedObject var session: PlaybackSession

    func body(content: Content) -> some View {
        if let frame = session.openSourceFrame, session.openProgress < 1 {
            let screen = UIScreen.main.bounds
            let progress = session.openProgress
            // サムネイル幅＝ページ幅×倍率になる倍率から1へ
            let startScale = frame.width / screen.width
            let scale = startScale + (1 - startScale) * progress
            // 縮小したページ上端がサムネイル上端に来るオフセットから0へ
            let startOffsetX = frame.midX - screen.width / 2
            let startOffsetY = frame.minY - (screen.height - screen.height * startScale) / 2
            content
                // 拡大中はサムネイル画像をプレーヤー位置に重ね、
                // 進行に応じて映像へ溶け込ませる（公式のモーフィング）
                .overlay(alignment: .top) {
                    CachedImage(url: session.currentThumbnailURL,
                                usesCachedImageOnly: true)
                        .frame(width: screen.width,
                               height: screen.width * 9.0 / 16.0)
                        .clipped()
                        .opacity(Double(1.0 - progress))
                        .allowsHitTesting(false)
                }
                .scaleEffect(scale)
                .offset(x: startOffsetX * (1 - progress),
                        y: startOffsetY * (1 - progress))
        } else {
            content
        }
    }
}
