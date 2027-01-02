import SwiftUI
import UIKit

/// 公式アプリと同じ5タブ構成。動画ページは全面表示し、
/// 閉じるとフローティングミニプレーヤーになる。
struct RootView: View {
    @StateObject private var session = PlaybackSession()
    /// ショートカット（App Intents）からの操作の受け口
    @ObservedObject private var shortcutCenter =
        MusicShortcutCenter.shared
    @State private var selectedTab = 0
    @State private var previousTab = 0
    @State private var showCreateSheet = false
    /// Music専用UI表示中か（ホーム左上ロゴで切替）。
    /// 起動時は設定→表示の「起動画面」に従う
    @State private var musicMode = Settings.startScreenIsMusic
    /// 一度でもMusicを開いたら階層に残す（キュー再生の次曲送りを
    /// 通常UIへ戻っても続けるため。表示はopacityで切り替える）。
    /// 起動画面がMusicの時は最初から開いた扱いにする
    @State private var musicOpened = Settings.startScreenIsMusic
    /// 一度でもYTLiteを開いたら階層に残す（musicOpenedの
    /// 対称形）。起動画面がMusicの時は、初回切替まで
    /// YTLite各タブの中身を作らず、裏での取得を避ける
    @State private var ytliteOpened =
        !Settings.startScreenIsMusic
    /// Musicのナビゲーション状態だけを購読する（タブ選択・
    /// 詳細表示をタブバーへ反映するため）。検索入力や再生画面
    /// プルでRoot全体が再評価されないよう、MusicState全体は
    /// 購読しない入れ物として保持する
    @StateObject private var musicNav: MusicNavigationState
    /// Musicの共有状態（タブ中身と再生バー等で共有）
    @State private var musicState: MusicState

    init() {
        let nav = MusicNavigationState()
        _musicNav = StateObject(wrappedValue: nav)
        _musicState = State(initialValue: MusicState(nav: nav))
    }
    /// 現在タブ再タップで増える信号（各タブが最上部へスクロール）
    @State private var scrollTopSignals = [0, 0, 0, 0, 0]
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(Settings.liquidGlassKey) private var liquidGlass = true
    @AppStorage(Settings.leftHandedKey) private var leftHanded = false
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    /// Music⇔YTLite切替アニメーション（設定→表示→フィードと起動）
    @AppStorage(Settings.modeSwitchAnimationKey)
    private var modeSwitchAnimation = "none"
    /// 切替アニメーションの進行度（0→1）と方向
    /// （Musicへ=+1、YTLiteへ=-1）
    @State private var modeSwitchPhase: CGFloat = 1
    @State private var modeSwitchGeneration = 0
    /// 切替直前の画面スナップショット。旧画面を
    /// フェードアウトさせてクロスフェードにする
    @State private var modeSwitchSnapshot: UIImage?
    @State private var modeSwitchSnapshotOpacity: Double = 0
    /// マイページタブのアカウントアイコンURL（全デザイン共通。
    /// アカウント取得時に更新され、次回起動時も保持分を出す）
    @AppStorage(Settings.accountAvatarURLKey)
    private var accountAvatarURLString = ""
    /// 通信量HUD（設定→診断）。最前面に重ねる
    @AppStorage(Settings.trafficHUDEnabledKey)
    private var trafficHUDEnabled = false
    @AppStorage(Settings.requestTickerEnabledKey)
    private var requestTickerEnabled = false
    /// システムタブバー用に円形へ切り抜いたアカウント画像。
    /// tabItemは任意のビューをそのまま出せないため、
    /// 画像として渡す（自前タブバーはAvatarViewで直接出す）
    @State private var accountAvatarImage: UIImage?
    @Environment(\.colorScheme) private var colorScheme
    /// 自前タブバー（従来型／公式風）の実測高さ
    /// （ショート画面・マイページ・ミニプレーヤーの下端余白に使う）
    @State private var customTabBarHeight: CGFloat = 42
    /// 公式風タブバーのタップ確定の重複防止。タップは
    /// Button、スライド確定はDragGestureで受けるため、
    /// 小さく滑らせて離すと両方が同じタブで発火し得る
    @State private var lastCustomTabTapIndex = -1
    @State private var lastCustomTabTapAt = Date.distantPast
    /// ソフトウェアキーボード表示中か。自前タブバーは
    /// safeAreaInsetに置くため、そのままだとキーボードで
    /// 縮んだセーフエリアに追従してキーボード上へ浮く。
    /// 表示中はバーを隠す（検索・コメント入力時）
    @State private var keyboardVisible = false
    /// タブごとのヘッダーミニ可否。ホーム・登録の
    /// ルートだけ可で、検索・遷移先では右下に戻す。
    /// マイページ・ショートはヘッダーが無いため常に不可
    @State private var headerMiniEligibleByTab: [Int: Bool] =
        [0: true, 3: true]
    @State private var playerRateWarning: String?

    /// 公式風タブバーが実際に使えるか（Liquid Glass設定で
    /// iOS 26のみ。タブバー以外は通常のLiquid Glass）
    private var useOfficialTabBar: Bool {
        #if compiler(>=6.2)
        if liquidGlass, #available(iOS 26.0, *) {
            return true
        }
        #endif
        return false
    }

    /// iOS 26で既存デザイン／公式風の時、システムの浮遊
    /// カプセル型タブバーを隠して自前タブバーに替える。
    /// 既存はtoolbarBackgroundを不透明にしても形が戻らず、
    /// 公式風はシステム側のtintを濃くできないため。
    private var useCustomTabBar: Bool {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            return !liquidGlass || useOfficialTabBar
        }
        #endif
        return false
    }

    /// 自前タブバーを敷くか（既存／公式風）
    private var showCustomBar: Bool {
        useCustomTabBar
    }

    /// タブバーを下げている量（公式風は縦10pt・横15pt、
    /// 既存は横15ptのみ）。ミニプレーヤーも同じだけ下げて
    /// タブバーとの隙間を保つ。消えるゾーンは定位置基準
    /// のため一緒に下がる
    private var tabBarLowering: CGFloat {
        if useOfficialTabBar {
            return verticalSizeClass == .compact ? 15 : 10
        }
        if useCustomTabBar {
            return verticalSizeClass == .compact ? 15 : 0
        }
        return 0
    }


    /// 横画面YTLiteでMusicの曲をヘッダー中央の
    /// ミニで出すか。縦画面はヘッダー中央が狭いため
    /// 従来の右下ミニのまま。ショートはヘッダーが
    /// 無いため対象外
    private var showsLandscapeMusicHeaderMini: Bool {
        // YTLite／Music共通のヘッダーミニ。切り替えで
        // 消して出し直す意味が無いため、両モードで
        // 同じ実物を出し続ける。YTLite側は対象タブの
        // ルートだけ（他は右下ミニ）
        verticalSizeClass == .compact
            && (musicMode
                || headerMiniEligibleByTab[selectedTab] == true)
            && session.isMusicTrack
            && session.showsMiniPlayer
            // Music側はキーボード表示中も出す
            && (!keyboardVisible || musicMode)
            && !session.miniClosing
    }

    /// 右下ミニを抑えるか。マイページ・検索・遷移先では
    /// 抑えず右下に戻す
    private var suppressesBottomMiniForHeader: Bool {
        !musicMode
            && verticalSizeClass == .compact
            && headerMiniEligibleByTab[selectedTab] == true
            && session.isMusicTrack
            && session.showsMiniPlayer
            && !keyboardVisible
    }

    /// 各画面の末尾余白用タブバー占有高さ。下げた分だけ
    /// 占有も減るため差し引く（YTLiteApp側の初期値を
    /// ここで上書きして配る）
    private var adjustedTabBarBottomInset: CGFloat {
        guard showCustomBar else { return 0 }
        let base: CGFloat = useOfficialTabBar ? 54 : 42
        return max(0, base - tabBarLowering)
    }

    /// 通常Liquid Glassのシステムタブバーが実際に表示されるか
    /// （iOS 26で通常Liquid Glass設定の時だけ）。この時だけ
    /// タブバーのラベル文字を消してアイコンのみにする。
    /// 公式風・既存の自前タブバーと旧iOSのシステムタブバーは
    /// 対象外（公式風は自前側でラベル無し、既存はラベル付き）
    private var isLiquidGlassTabBar: Bool {
        #if compiler(>=6.2)
        if liquidGlass, !useOfficialTabBar,
           #available(iOS 26.0, *) {
            return true
        }
        #endif
        return false
    }

    /// 浮遊タブバー（通常／公式風）時だけ、ショート下端と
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

    /// TabViewの選択。0〜4がYTLite、5〜7がMusic
    /// （ホーム／探す／ライブラリ）。Music表示中は
    /// YTLite側タブを隠してMusic側だけを見せるため、
    /// 選択もMusic側を指す。表示切替と選択切替が同じ
    /// 更新で起きるので、隠れたタブが選択されたままに
    /// ならない
    private var tabSelection: Binding<Int> {
        Binding(
            get: { musicMode ? 5 + musicNav.tab : selectedTab },
            set: { newValue in
                var transaction = Transaction()
                transaction.disablesAnimations = true
                if newValue >= 5 {
                    // Musicタブを押したら開いている詳細は閉じる。
                    // 詳細が無く探すタブの再タップなら、検索結果を
                    // 消して最初の検索画面（履歴表示）へ戻す
                    if musicNav.openedList != nil {
                        musicNav.openedList = nil
                        musicNav.openedTracks = []
                    } else if newValue == 6, musicNav.tab == 1 {
                        musicState.search.resetSearch()
                    }
                    withTransaction(transaction) {
                        musicNav.tab = newValue - 5
                    }
                } else if newValue == selectedTab, newValue != 2 {
                    scrollTopSignals[newValue] += 1
                } else {
                    withTransaction(transaction) {
                        selectedTab = newValue
                    }
                }
            }
        )
    }

    /// 自前タブバーの項目（Music表示中はボタンだけ切り替わる）
    private var customTabBarItems: [(icon: String, label: String)] {
        musicMode
            ? [("house.fill", L("ホーム")),
               ("safari.fill", L("探す")),
               ("music.note.list", L("ライブラリ"))]
            : [("house", L("ホーム")),
               ("bolt.square", L("ショート")),
               ("plus.circle", ""),
               ("rectangle.stack", L("登録チャンネル")),
               ("person.crop.circle", L("マイページ"))]
    }

    private var customTabBarSelected: Int {
        musicMode ? musicNav.tab : selectedTab
    }

    private var accountAvatarURL: URL? {
        accountAvatarURLString.isEmpty
            ? nil : URL(string: accountAvatarURLString)
    }

    /// 自前タブバー（既存／公式風）のアイコン。マイページだけ
    /// アカウントアイコンに替え、未ログイン・未取得時は
    /// 従来の人物アイコンに戻す
    @ViewBuilder
    private func customTabIcon(index: Int, icon: String,
                               iconSize: CGFloat,
                               avatarSize: CGFloat,
                               selected: Bool = false,
                               weight: Font.Weight = .regular)
        -> some View {
        if !musicMode, index == 4, let url = accountAvatarURL {
            AvatarView(url: url, size: avatarSize)
        } else if index == 0 {
            templateTabIcon("HomeTabIcon",
                            size: iconSize + 6,
                            selected: selected)
        } else if !musicMode, index == 1 {
            templateTabIcon("ShortsTabIcon",
                            size: iconSize + 6,
                            selected: selected)
        } else {
            Image(systemName: icon)
                .font(.system(size: iconSize, weight: weight))
        }
    }

    /// ホーム／ショートのタブアイコン。公式の輪郭画像を
    /// テンプレート化したアセットを使い、色は
    /// 前景色（選択状態・テーマ）に追従させる
    private func templateTabIcon(
        _ name: String, size: CGFloat,
        selected: Bool = false) -> some View {
        // 選択中は輪郭の内側を塗った版に替える
        // （公式の選択時アイコンと同じ見せ方）
        Image(selected ? name + "Fill" : name)
            .renderingMode(.template)
            .resizable()
            .scaledToFit()
            .frame(width: size, height: size)
    }

    /// システムタブバー用にアカウント画像を円形へ切り抜く。
    /// テンプレート画像としてタブバーの色で塗られないよう
    /// 元の色のまま出す指定を付ける
    private static func circularTabAvatar(_ image: UIImage)
        -> UIImage {
        let side: CGFloat = 28
        let format = UIGraphicsImageRendererFormat.default()
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(
            size: CGSize(width: side, height: side),
            format: format)
        return renderer.image { _ in
            UIBezierPath(ovalIn: CGRect(
                x: 0, y: 0, width: side, height: side)).addClip()
            let scale = max(side / max(image.size.width, 1),
                            side / max(image.size.height, 1))
            let width = image.size.width * scale
            let height = image.size.height * scale
            image.draw(in: CGRect(
                x: (side - width) / 2, y: (side - height) / 2,
                width: width, height: height))
        }.withRenderingMode(.alwaysOriginal)
    }

    /// 自前タブバーのタップ処理。従来型・公式風で共通にし、
    /// 再タップ最上部スクロール・＋の作成シート・Musicの
    /// 詳細閉じ／検索リセット／ライブラリ再取得を揃える
    private func customTabBarTap(_ index: Int) {
        let now = Date()
        if index == lastCustomTabTapIndex,
           now.timeIntervalSince(lastCustomTabTapAt) < 0.25 {
            return
        }
        lastCustomTabTapIndex = index
        lastCustomTabTapAt = now
        if musicMode {
            // 詳細は閉じ、ライブラリは取り直す
            // （同じタブの再タップでも）。詳細が無く
            // 探すタブの再タップなら、検索結果を消して
            // 最初の検索画面（履歴表示）へ戻す
            if musicNav.openedList != nil {
                musicNav.openedList = nil
                musicNav.openedTracks = []
            } else if index == 1,
                      musicNav.tab == 1 {
                musicState.search.resetSearch()
            }
            if index == 2 {
                musicNav.libraryLoadRequest += 1
            }
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                musicNav.tab = index
            }
        } else {
            tabSelection.wrappedValue = index
        }
    }

    /// 公式風Liquid Glassの自前タブバー。凌提示の公式画像に
    /// 寄せて、clearガラスで後ろのサムネイルの色と粒が
    /// 透ける浮遊カプセル＋ラベル無しアイコン＋幅広で
    /// 明るい選択ピルにする（高さ約49pt・左右余白16pt・
    /// 下端はセーフエリア直上、は画像の実測）。
    /// Music表示中は同じカプセルのボタンだけが切り替わる。
    /// 指で押さえて横へスライドすると選択ピルが指に追従し、
    /// 離した位置のタブで確定する（タップはその場で確定と
    /// 同じ経路。再タップ最上部・＋の作成シート・Musicの
    /// 詳細閉じ等はcustomTabBarTap共通）。バー外へ大きく
    /// ずらして離した場合は確定しない。
    /// 縁は画像通り細く薄いリムライトだけにし、白枠に
    /// 見える強いストロークは付けない。選択ピルも縁なしの
    /// 明るい面にする
    /// 公式風タブバー本体はOfficialTabBarViewへ切り出す。
    /// ドラッグ状態・実験設定をRootViewの@State/@AppStorageに
    /// 置くと、指追従のたびにRoot全体（タブ中身含む）が
    /// 再評価されるため、購読範囲をバー自体に閉じる
    private var officialTabBar: some View {
        // ＋（index 2）は選択状態にならない（作成シートを
        // 開いて元のタブへ戻る）ため、ピルは元のタブに置く
        let displaySelected = !musicMode
            && customTabBarSelected == 2
            ? previousTab : customTabBarSelected
        return OfficialTabBarView(
            items: customTabBarItems,
            musicMode: musicMode,
            displaySelected: displaySelected,
            accountAvatarURL: accountAvatarURL,
            onTap: { customTabBarTap($0) })
            // 横画面は少し下げ、短くして右（左利きは左）に
            // 寄せる。ビュー自体の左右余白16ptずつがあるため
            // 枠は393+32=425ptにし、カプセル実幅を既存
            // デザインと同じ393ptに揃える
            .frame(maxWidth: verticalSizeClass == .compact
                   ? 425 : .infinity)
            .frame(maxWidth: .infinity,
                   alignment: verticalSizeClass == .compact
                   ? (leftHanded ? .leading : .trailing)
                   : .center)
            .padding(.horizontal,
                     verticalSizeClass == .compact ? 16 : 0)
            .offset(y: verticalSizeClass == .compact ? 15 : 10)
    }

    /// 既存デザイン用の従来型タブバー（全幅）。
    /// 常にすりガラスで、後ろのコンテンツがぼけて透ける。
    /// ショート表示中だけ、すりガラスの後ろは黒にする
    /// （ショート映像はバーの後ろへ伸ばさず、
    /// 見えないようにする）。Musicは常時黒地だが、
    /// 後ろのコンテンツは透かす。
    /// Music表示中は同じバーのボタンだけが
    /// ホーム／探す／ライブラリに切り替わり、上枠の
    /// 区切り線は付けない（従来のMusic側バーと同じ）。
    private var classicTabBar: some View {
        let isShorts = !musicMode && selectedTab == 1
        let dark = isShorts || musicMode
        let items = customTabBarItems
        let selected = customTabBarSelected
        return VStack(spacing: 0) {
            if !musicMode {
                // 区切り線は背景側で左右端まで引く（横画面で
                // セーフエリア分だけ短く切れないように）。
                // ここは高さだけ確保する
                Divider().opacity(0)
            }
            HStack(spacing: 0) {
                ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                    Button {
                        customTabBarTap(index)
                    } label: {
                        VStack(spacing: 1) {
                            customTabIcon(
                                index: index, icon: item.icon,
                                iconSize: !musicMode
                                    && index == 2 ? 24 : 19,
                                avatarSize: 24,
                                selected: selected == index)
                                .frame(height: 24)
                                // アカウント画像は文字色で
                                // 変わらないため、未選択時は
                                // 薄くして選択状態を分ける
                                .opacity(!musicMode && index == 4
                                         && accountAvatarURL != nil
                                         && selected != index
                                         ? 0.65 : 1)
                            if !item.label.isEmpty {
                                Text(item.label)
                                    .font(.system(size: 10))
                                    .lineLimit(1)
                            }
                        }
                        // 黒地のすりガラス上では、テーマによらず
                        // 白系で読めるようにする。選択時の
                        // 色変化はフェードさせる
                        .foregroundColor(dark
                                         ? (selected == index
                                            ? Color.white
                                            : Color.white.opacity(0.6))
                                         : (selected == index
                                            ? YTColor.primaryText
                                            : YTColor.secondaryText))
                        .animation(.easeInOut(duration: 0.2),
                                   value: selected)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 4)
                        .padding(.bottom, 1)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(
                        item.label.isEmpty
                            ? L("作成") : item.label)
                    .accessibilityAddTraits(
                        selected == index
                            ? .isSelected : [])
                }
            }
        }
        .background {
            ZStack {
                if dark {
                    // ショートだけ、すりガラスの後ろを黒にする
                    // （ライトテーマでも黒背景が途切れず、
                    // ショート映像はタブバーの手前で止まったまま
                    // 見えない）。Musicで黒を敷くと後ろの
                    // コンテンツが透けず、すりガラスに見えなく
                    // なるため敷かない（黒の被せだけ濃くする）
                    if isShorts {
                        Color.black
                    }
                    Rectangle().fill(.ultraThinMaterial)
                    Color.black.opacity(musicMode ? 0.65 : 0.4)
                } else {
                    // すりガラス＋テーマ色の薄い被せ。後ろの
                    // コンテンツがぼけて透けつつ、文字が読める濃さ
                    Rectangle().fill(.ultraThinMaterial)
                    YTColor.background.opacity(0.65)
                }
                if !musicMode {
                    VStack(spacing: 0) {
                        Rectangle()
                            .fill(isShorts
                                  ? Color.white.opacity(0.18)
                                  : YTColor.divider)
                            .frame(height: 0.5)
                        Spacer()
                    }
                }
            }
            // 縦画面では左右セーフエリア分も伸ばし、
            // すりガラスと区切り線が端で切れないようにする。
            // 横画面は公式風と揃えて393ptに短くするため、
            // 背景もバーの幅だけにし、左右へは伸ばさない
            .ignoresSafeArea(edges: verticalSizeClass == .compact
                             ? [.bottom]
                             : [.bottom, .leading, .trailing])
            .animation(.easeInOut(duration: 0.2), value: dark)
        }
        // 横画面は公式風タブバーと同じく最大幅393ptで
        // 右寄せ（左利き時は左寄せ）にし、少し下げる。
        // 全幅のままだと項目が大きく離れ、Musicミニバー側の
        // 空き配置とも揃わない
        .frame(maxWidth: verticalSizeClass == .compact
               ? 393 : .infinity)
        .frame(maxWidth: .infinity,
               alignment: verticalSizeClass == .compact
               ? (leftHanded ? .leading : .trailing)
               : .center)
        .padding(.horizontal,
                 verticalSizeClass == .compact ? 16 : 0)
        .offset(y: verticalSizeClass == .compact ? 15 : 0)
    }

    /// ショートカットの再生コマンドが来ていたら、Musicの
    /// 実行系を階層に入れる（コマンドの消費と再生開始は
    /// MusicView側が行う。次曲／前曲は画面を開かず
    /// MusicViewが信号で受ける）。「アプリを開く」が
    /// オフの再生ではMusic画面へは切り替えず、実行系だけ
    /// 入れて裏で再生を始める（表示はYTLite側のまま）
    /// ショートカットのコールド起動で再生開始まで
    /// タブ中身の生成を後回しにしているか。実行系
    /// （Music chrome）だけ先に入れ、YTLite／Musicの
    /// タブ中身は再生が始まってから作る
    private var tabContentDeferred: Bool {
        shortcutCenter.deferTabContent
    }

    /// モード切替。フェード時は切替前にphaseを0にして、
    /// 切替先が一瞬見えてから消える点滅を防ぐ
    private func switchMusicMode(_ toMusic: Bool) {
        // 既にそのモードなら何もしない。phaseを0にすると
        // musicModeが変わらずonChangeが来ないため、
        // 画面が透明なまま戻らなくなる（Music表示中に
        // ウィジェットやショートカットから開いた時など）
        guard toMusic != musicMode else { return }
        if modeSwitchAnimation != "none" {
            // 旧画面を撮って重ね、新画面の上で
            // フェードアウトさせる（クロスフェード）。
            // 新画面を透明から出す方式だと、背景が黒い
            // 間だけ画面全体が黒く見える
            modeSwitchSnapshot = Self.captureWindowSnapshot()
            modeSwitchSnapshotOpacity = 1
            modeSwitchPhase = 1
        }
        musicMode = toMusic
    }

    private static func captureWindowSnapshot() -> UIImage? {
        guard let scene = UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive }),
              let window = scene.windows.first(where: { $0.isKeyWindow })
                ?? scene.windows.first
        else { return nil }
        let renderer = UIGraphicsImageRenderer(
            bounds: window.bounds)
        return renderer.image { _ in
            window.drawHierarchy(in: window.bounds,
                                 afterScreenUpdates: false)
        }
    }

    private var musicModeBinding: Binding<Bool> {
        Binding(get: { musicMode },
                set: { switchMusicMode($0) })
    }

    private func openMusicForShortcutIfNeeded() {
        guard let command = shortcutCenter.pending,
              command.needsMusicExecution else { return }
        musicOpened = true
        guard command.opensMusic else { return }
        switchMusicMode(true)
    }

    private func updateMiniRestingFrame(_ frame: CGRect) {
        // キーボード表示中は定位置がずれて測れるため記録しない
        guard !keyboardVisible,
              frame.width > 0, frame.height > 0 else { return }
        let current = session.miniRestingFrame
        if abs(current.minX - frame.minX) > 0.5
            || abs(current.minY - frame.minY) > 0.5
            || abs(current.width - frame.width) > 0.5
            || abs(current.height - frame.height) > 0.5 {
            session.miniRestingFrame = frame
            // 回転で定位置が動いたら、左・上へ吸い付いたままの
            // ミニプレーヤーを新しい隅へ吸い付け直す。オフセットは
            // 回転前の画面寸法で決まっているため、そのままだと
            // 横画面でセーフエリア外へ出たり中央に残ったりする
            let window = UIApplication.shared.connectedScenes
                .compactMap { ($0 as? UIWindowScene)?.keyWindow }
                .first
            let safe = window?.safeAreaInsets ?? .zero
            var offset = session.miniBaseOffset
            if offset.width < 0 {
                offset.width = (safe.left + 10) - frame.minX
            }
            if offset.height < 0 {
                // 横画面の上セーフエリアは0のため、縦画面の
                // 値を流用すると上隅から約69pt下に浮く。
                // 横画面では現在の上セーフエリアを基準にする
                let landscape = (window?.bounds.width ?? 0)
                    > (window?.bounds.height ?? 0)
                let safeTop = landscape
                    ? safe.top
                    : (session.portraitSafeTop > 0
                       ? session.portraitSafeTop : safe.top)
                offset.height = (safeTop + 10) - frame.minY
            }
            if offset != session.miniBaseOffset {
                session.miniBaseOffset = offset
            }
        }
    }

    // MARK: - タブ中身

    @ViewBuilder
    private var homeTabContent: some View {
        if ytliteOpened, !tabContentDeferred {
            HomeView(onLogoTap: {
                     musicOpened = true
                     switchMusicMode(true)
                 },
                 scrollTopSignal: scrollTopSignals[0])
            .modifier(YTHideSystemTabBar(hidden: showCustomBar))
        } else {
            Color.clear
                .modifier(YTHideSystemTabBar(
                    hidden: showCustomBar))
        }
    }

    @ViewBuilder
    private var shortsTabContent: some View {
        if ytliteOpened, !tabContentDeferred {
        // safeAreaInsetはTabView自体に付けてもタブ内コンテンツへ
        // 伝わらず、自前タブバーが下部に重なる。ショートは
        // ページ下端にUIが固定されるため、バーの高さ分を
        // 明示的に空ける
        ShortsView(isActive: !musicMode && selectedTab == 1,
                   bottomInset: useCustomTabBar
                       ? max(0, customTabBarHeight
                             - tabBarLowering) : 0,
                   tabBarGap: shortsTabBarGap)
            .ytModeSwitchContentFade()
            .modifier(YTHideSystemTabBar(hidden: showCustomBar))
        } else {
            Color.clear
                .modifier(YTHideSystemTabBar(
                    hidden: showCustomBar))
        }
    }

    private var createTabContent: some View {
        Color.clear
            .modifier(YTHideSystemTabBar(hidden: showCustomBar))
    }

    @ViewBuilder
    private var subscriptionsTabContent: some View {
        if ytliteOpened, !tabContentDeferred {
            SubscriptionsView(selectedTab: $selectedTab,
                          onLogoTap: {
                              musicOpened = true
                              switchMusicMode(true)
                          },
                          scrollTopSignal: scrollTopSignals[3])
            .modifier(YTHideSystemTabBar(hidden: showCustomBar))
        } else {
            Color.clear
                .modifier(YTHideSystemTabBar(
                    hidden: showCustomBar))
        }
    }

    @ViewBuilder
    private var myPageTabContent: some View {
        if ytliteOpened, !tabContentDeferred {
            MyPageView(scrollTopSignal: scrollTopSignals[4],
                   bottomInset: useCustomTabBar
                       ? max(0, customTabBarHeight
                             - tabBarLowering) : 0)
            .ytModeSwitchContentFade()
            .modifier(YTHideSystemTabBar(hidden: showCustomBar))
        } else {
            Color.clear
                .modifier(YTHideSystemTabBar(
                    hidden: showCustomBar))
        }
    }

    @ViewBuilder
    private func musicTabContent(_ index: Int) -> some View {
        if tabContentDeferred {
            // 再生開始までタブ中身を作らない（実行系は
            // chrome側が担う）。背景だけ敷いておく
            Color.black
                .modifier(MusicPlayerTabBarHideModifier(
                    nowPlaying: musicState.nowPlaying,
                    baseHidden: showCustomBar))
        } else {
            MusicView(isPresented: musicModeBinding,
                      player: session.player,
                      state: musicState, part: .tab(index))
                // 再生画面の展開中はタブバーも隠す（再生画面の
                // 背景の上にタブバーだけ残らないように）
                .modifier(MusicPlayerTabBarHideModifier(
                    nowPlaying: musicState.nowPlaying,
                    baseHidden: showCustomBar))
        }
    }

    /// システムタブバーのボタン。Liquid Glass時はラベル文字を
    /// 消してアイコンのみにし（読み上げ名は残す）、
    /// それ以外は従来通りアイコン＋ラベル
    @ViewBuilder
    private func tabLabel(_ title: String,
                          icon: String) -> some View {
        if isLiquidGlassTabBar {
            // アイコンを小さくして浮遊カプセルの高さを詰める
            // （＋だけ少し大きく残す）。カプセル自体の高さは
            // システム側で決まるため、実際に細くなるかは実機次第
            Image(systemName: icon)
                .font(.system(size: title.isEmpty ? 22 : 17))
                .accessibilityLabel(title.isEmpty ? L("作成") : title)
        } else {
            Label(title, systemImage: icon)
        }
    }

    /// マイページのシステムタブバーボタン。アカウント画像が
    /// あればそれをアイコンにし（Liquid Glass時はラベル無しで
    /// 読み上げ名だけ残す）、無ければ従来の人物アイコン
    @ViewBuilder
    private var myPageTabLabel: some View {
        if let image = accountAvatarImage {
            if isLiquidGlassTabBar {
                Image(uiImage: image)
                    .renderingMode(.original)
                    .resizable()
                    .frame(width: 24, height: 24)
                    .accessibilityLabel(L("マイページ"))
            } else {
                Label {
                    Text(L("マイページ"))
                } icon: {
                    Image(uiImage: image)
                        .renderingMode(.original)
                        .resizable()
                        .frame(width: 25, height: 25)
                }
            }
        } else {
            tabLabel(L("マイページ"),
                     icon: "person.crop.circle")
        }
    }

    /// タブ構成。YTLite 5タブとMusic 3タブを
    /// 同じシステムTabViewに持ち、Music表示中はYTLite側を
    /// 隠してボタンだけを切り替える。.hiddenはタブ中身の
    /// 状態を保ったまま表示だけを切り替えるため、タブの
    /// 追加・削除やTabViewの作り直しは起きず、画面
    /// （UIViewController）が複数のUITabへ結び付け直される
    /// こともない
    private var modernTabView: some View {
        TabView(selection: tabSelection) {
            Tab(value: 0) {
                homeTabContent
            } label: {
                if isLiquidGlassTabBar {
                    templateTabIcon("HomeTabIcon", size: 23,
                                    selected: selectedTab == 0)
                        .accessibilityLabel(L("ホーム"))
                } else {
                    Label {
                        Text(L("ホーム"))
                    } icon: {
                        templateTabIcon(
                            "HomeTabIcon", size: 23,
                            selected: selectedTab == 0)
                    }
                }
            }
            .hidden(musicMode)
            Tab(value: 1) {
                shortsTabContent
            } label: {
                if isLiquidGlassTabBar {
                    templateTabIcon("ShortsTabIcon", size: 23,
                                    selected: selectedTab == 1)
                        .accessibilityLabel(L("ショート"))
                } else {
                    Label {
                        Text(L("ショート"))
                    } icon: {
                        templateTabIcon(
                            "ShortsTabIcon", size: 23,
                            selected: selectedTab == 1)
                    }
                }
            }
            .hidden(musicMode)
            Tab(value: 2) {
                createTabContent
            } label: {
                tabLabel("", icon: "plus.circle")
            }
            .hidden(musicMode)
            Tab(value: 3) {
                subscriptionsTabContent
            } label: {
                tabLabel(L("登録チャンネル"),
                         icon: "rectangle.stack")
            }
            .hidden(musicMode)
            Tab(value: 4) {
                myPageTabContent
            } label: {
                myPageTabLabel
            }
            .hidden(musicMode)
            Tab(value: 5) {
                musicTabContent(0)
            } label: {
                if isLiquidGlassTabBar {
                    templateTabIcon("HomeTabIcon", size: 23,
                                    selected: selectedTab == 5)
                        .accessibilityLabel(L("ホーム"))
                } else {
                    Label {
                        Text(L("ホーム"))
                    } icon: {
                        templateTabIcon(
                            "HomeTabIcon", size: 23,
                            selected: selectedTab == 5)
                    }
                }
            }
            .hidden(!musicMode)
            Tab(value: 6) {
                musicTabContent(1)
            } label: {
                tabLabel(L("探す"), icon: "safari.fill")
            }
            .hidden(!musicMode)
            Tab(value: 7) {
                musicTabContent(2)
            } label: {
                tabLabel(L("ライブラリ"),
                         icon: "music.note.list")
            }
            .hidden(!musicMode)
        }
    }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            // Musicの背景は各タブと再生画面側が持つ。
            // TabViewの背面に1枚置く形は、TabView自体の
            // 不透明描画に隠れて真っ暗なままになった
            modernTabView
            .tint(musicMode ? Color.white : YTColor.primaryText)
            .onReceive(NotificationCenter.default.publisher(
                for: .ytPlayerRateWarning)) { note in
                let count = note.userInfo?["count"] as? Int ?? 0
                playerRateWarning =
                    "直近1時間のplayerリクエストが\(count)回です。"
                    + "bot判定の目安（約1000回/時）に近づいています。"
            }
            .alert("botリスク警告",
                   isPresented: Binding(
                       get: { playerRateWarning != nil },
                       set: { if !$0 { playerRateWarning = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(playerRateWarning ?? "")
            }
            .modifier(ModeSwitchModifier(
                phase: modeSwitchPhase,
                style: modeSwitchAnimation,
                isMusic: musicMode))
            // TabViewは作り直さない。識別子を変えて作り直すと、
            // 前回のタブに結び付いた画面（UIViewController）が
            // SwiftUIに再利用され、新しいUITabへ結び付け直されて
            // 「cannot be shared between multiple UITab」で落ちる
            // （#166の.id(useCustomTabBar)がその形だった）。
            // デザイン切替・Music切替はタブの表示とタブバーの
            // 表示・背景の値だけを変える
            // iOS 26はシステムのLiquid Glassタブバー、旧iOSは不透明
            // （映像が透けて茶色っぽくなるのを防ぐ）
            .modifier(YTTabBarStyle(
                liquidGlass: liquidGlass && !useOfficialTabBar))
            // Liquid Glass時はタブバーのラベル文字を消す。
            // tabLabel側でアイコンのみにしても、UIKit側に
            // 一度作られたタブ項目のタイトルはデザイン切替で
            // 更新されず残ることがある（実機で消えなかった）ため、
            // 実物のタブバー項目のタイトルも直接消す
            .background {
                TabBarTitleHider(enabled: isLiquidGlassTabBar)
                    .frame(width: 0, height: 0)
            }
            // 既存／公式風（iOS 26）では自前タブバーを下端に
            // 敷く。safeAreaInsetはTabView内へ伝わらないため、
            // コンテンツはバーの後ろをスクロールし、末尾余白は
            // 各画面側で足す。Music表示中は同じバーのボタン
            // だけが切り替わる
            .overlay {
                if let modeSwitchSnapshot {
                    Image(uiImage: modeSwitchSnapshot)
                        .resizable()
                        .ignoresSafeArea()
                        .opacity(modeSwitchSnapshotOpacity)
                        .allowsHitTesting(false)
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if showCustomBar {
                    Group {
                        if useOfficialTabBar {
                            officialTabBar
                        } else {
                            classicTabBar
                        }
                    }
                        // 再生画面の展開中は自前タブバーも消す
                        // （再生画面の背景の上にバーだけ
                        // 残らないように）
                        // キーボード表示中もタブバーは見せ、
                        // ミニと一緒にキーボード上へ上がる
                        .modifier(MusicPlayerExpansionFadeModifier(
                            nowPlaying: musicState.nowPlaying,
                            enabled: musicMode
                                && session.isMusicTrack
                                && session.currentVideo != nil))
                        .background {
                            GeometryReader { geo in
                                Color.clear
                                    .onAppear {
                                        customTabBarHeight = geo.size.height
                                    }
                                    .onChange(of: geo.size.height) { _, height in
                                        customTabBarHeight = height
                                    }
                            }
                        }
                }
            }

            // Musicの再生バー／再生画面等（ホーム左上ロゴで
            // 切替）。タブ中身はTabView側にあり、ここは
            // その上に重ねる分だけ。一度開いたら階層に残し、
            // 通常UIへ戻ってもキュー再生を続ける。
            // 動画ページ（zIndex 10）より下、タブより上に置く
            if musicOpened {
                MusicView(isPresented: musicModeBinding,
                          player: session.player,
                          state: musicState,
                          part: .chrome)
                    .environmentObject(session)
                    .opacity(musicMode ? 1 : 0)
                    .animation(.easeInOut(duration: 0.25),
                               value: musicMode)
                    .allowsHitTesting(musicMode)
                    .zIndex(5)
            }

            // 横画面YTLiteのヘッダーミニ（Musicの曲のみ）。
            // Music側ヘッダーミニと同じ寸法で、背景は
            // 各タブのヘッダーのすりガラスに任せる
            if showsLandscapeMusicHeaderMini,
               let video = session.currentVideo {
                LandscapeMusicHeaderMini(
                    session: session, video: video,
                    musicMode: musicMode,
                    waveform: musicState.waveform,
                    lyricsState: musicState.lyricsState,
                    commentsState: musicState.commentsState,
                    onTap: {
                        musicOpened = true
                        switchMusicMode(true)
                        session.requestMusicNowPlaying()
                    })
                    .frame(maxWidth: 380)
                    .frame(maxWidth: .infinity,
                           maxHeight: .infinity,
                           alignment: .top)
                    .padding(.horizontal, 8)
                    // キーボード表示中はヘッダーが約6pt
                    // 上がるため、Music側ではミニも追従する
                    .offset(y: keyboardVisible && musicMode
                            ? -4 : 2)
                    .animation(.easeInOut(duration: 0.25),
                               value: keyboardVisible)
                    .modifier(HeaderMiniExpansionFadeModifier(
                        nowPlaying: musicState.nowPlaying))
                    .transition(.opacity)
                    // 復帰時の回転で横画面位置から
                    // 移動して見えないよう即時に切り替える
                    .animation(nil,
                               value: showsLandscapeMusicHeaderMini)
                    .zIndex(6)
            }

            // ミニプレーヤーは動画ページ表示中も階層に残す（表示中は
            // 透明＋操作無効）。最小化・拡大は動画ページ側プレーヤー自体が
            // 進行度補間で実位置まで移動し、着地でこちらへ差し替わる。
            // 動画ページ（zIndex 10）より手前に置く：差し替えの
            // クロスフェード中にフェードアウト側へ被って隠れないため
            if session.currentVideo != nil {
                MiniPlayerView(session: session, onMusicTap: {
                    // Musicの曲のミニタップ: Musicへ切り替えて
                    // 再生画面を開く（展開はMusicView側が信号で受ける）
                    musicOpened = true
                    switchMusicMode(true)
                    session.requestMusicNowPlaying()
                })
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
                    // キーボードのセーフエリアに追従して
                    // キーボード上へ浮かないよう定位置を保つ
                    // （キーボードの裏に隠れる）
                    .ignoresSafeArea(.keyboard, edges: .bottom)
                    .padding(.bottom, showCustomBar
                             ? customTabBarHeight + 7
                                 - tabBarLowering
                             : 58) // タブバーの上（下げ分も追従）
                    // 差し替え直前（miniRevealed）から先に表示して
                    // 動画ページ側プレーヤーに重ねる。差し替えと同時に
                    // 出すと初回フレーム待ちで黒く点滅する。
                    // opacity変化にアニメーションを付けない
                    // （親の.animationが効くとフェードインして
                    // 明滅して見える）
                    // 消去時はminiClosingでフェードアウトしてから
                    // 階層から外れる（いきなり消えない）
                    // Music表示中はMusic側の再生バーが出るため隠す
                    .modifier(MiniTransitionFadeModifier(
                        transition: session.transition,
                        isMiniPlayer: true,
                        suppressed: session.miniClosing || musicMode
                            || suppressesBottomMiniForHeader,
                        // キーボード表示中は検索結果等を覆わない
                        // よう隠す（定位置自体は変えない）
                        restingOpacity:
                            !keyboardVisible
                            && (session.showsMiniPlayer
                                || session.miniRevealed) ? 1 : 0))
                    .animation(nil, value: session.showsMiniPlayer)
                    .animation(nil, value: session.miniRevealed)
                    .animation(.easeOut(duration: 0.25),
                               value: session.miniClosing)
                    // miniRevealedで見えているのに
                    // presentedVideoが残ると、表示だけされて
                    // 操作が貫通し続けるため、その場合も受ける
                    .allowsHitTesting((session.showsMiniPlayer
                                       || (session.miniRevealed
                                           && !session.isMinimizing))
                                      && !keyboardVisible
                                      && !session.miniClosing && !musicMode
                                      && !suppressesBottomMiniForHeader)
                    .transition(.identity)
                    .zIndex(20)
            }

            // 背景タッチ吸収。動画ページ表示中・ドラッグ中・
            // 進行度が中間の間は、背景（ホーム等）のスクロールや
            // タップへ抜けないようにする。以前はフェード最小化中
            // だけ背景を触れるようにしていたが、ドラッグが
            // 境界で取りこぼされると半透明のまま背景だけ
            // スクロールできる状態になっていたため、フェード中も
            // 含めて止める（完了まで最大300ms背景は触れない）。
            // 吸収層は動画ページ（zIndex 10）より下に置くため、
            // ページ自体の操作は妨げない。ミニ表示中の定位置
            // （進行度1）は対象外で、背景は通常通り触れる
            BackgroundTouchAbsorber(session: session)
                .zIndex(6)

            // 最小化遷移中のタッチ吸収。遷移中に触ると動画ページ側の
            // ドラッグ判定が進行度を0へ戻し、急に動画ページが
            // 再表示されてしまうため、完了までタッチを受け付けない。
            // フェード最小化も含める（背景吸収と合わせて、
            // 遷移中に判定がどこかへ抜けないようにする）
            if session.isMinimizing {
                Color.clear
                    .frame(maxWidth: .infinity,
                           maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .zIndex(15)
            }

            // 動画ページは全面オーバーレイ（fullScreenCoverの既定遷移より
            // ミニプレーヤーとの拡大/縮小が自然につながる）
            if let video = session.presentedVideo {
                VideoPageContainer(video: video)
                    .environmentObject(session)
                    // 最小化中・除去遷移中は動画ページ全体の
                    // タッチを受け付けない。presentedVideoをnilに
                    // してもopacity遷移の間は階層に残る場合があり、
                    // 不可視の下部コンテンツやプレーヤーの
                    // ジェスチャー層がミニ表示中のタップを拾っていた
                    .allowsHitTesting(session.presentedVideo != nil
                                      && !session.isMinimizing)
                    // 背景はVideoView側の1枚だけ（ここにも重ねると
                    // フェードしても黒が残り、裏のフィードが透けない）
                    .modifier(OpenFromThumbnail(session: session,
                                            transition: session.transition))
                    .modifier(MiniTransitionFadeModifier(
                        transition: session.transition,
                        isMiniPlayer: false,
                        suppressed: false,
                        restingOpacity: 1))
                    .transition(.opacity)
                    .zIndex(10)
            }

            // 通信量HUDは動画ページ・ミニプレーヤーより
            // 手前に置く（再生中の通信量を見るため）。
            // 左上基準のoffsetで位置を持ち、指で移動できる
            if requestTickerEnabled {
                RequestTickerView()
                    .padding(.top, 44)
                    .padding(.leading, 8)
                    .frame(maxWidth: .infinity,
                           maxHeight: .infinity,
                           alignment: .topLeading)
                    .zIndex(31)
            }
            if trafficHUDEnabled {
                TrafficHUDView(player: session.player)
                    .frame(maxWidth: .infinity,
                           maxHeight: .infinity,
                           alignment: .topLeading)
                    .zIndex(30)
            }

        }
        .statusBarHidden(session.isFullscreen)
        .onReceive(NotificationCenter.default.publisher(
            for: UIResponder.keyboardWillShowNotification)) { note in
            let height = (note.userInfo?[
                UIResponder.keyboardFrameEndUserInfoKey]
                as? CGRect)?.height ?? 0
            // ハードウェアキーボードの小さなバーでは隠さない
            if height > 100 { keyboardVisible = true }
        }
        .onReceive(NotificationCenter.default.publisher(
            for: UIResponder.keyboardWillHideNotification)) { _ in
            keyboardVisible = false
        }
        .onReceive(NotificationCenter.default.publisher(
            for: UIResponder.keyboardWillChangeFrameNotification)) {
            note in
            let height = (note.userInfo?[
                UIResponder.keyboardFrameEndUserInfoKey]
                as? CGRect)?.height ?? 0
            if height <= 100 { keyboardVisible = false }
        }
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
        .environment(\.ytCustomTabBarBottomInset,
                     adjustedTabBarBottomInset)
        .environmentObject(session)
        .environment(\.playbackSessionRef, session)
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
            // ショートカットの再生／一時停止が直接触れるよう登録。
            // コールド起動でショートカットから開かれた場合は、
            // 未消費の再生コマンドが残っているのでMusicを開く
            // （実行自体はMusicView側が表示時に取りに来る）
            shortcutCenter.session = session
            shortcutCenter.noteRootAppeared()
            openMusicForShortcutIfNeeded()
        }
        .onChange(of: shortcutCenter.counter) { _, _ in
            openMusicForShortcutIfNeeded()
        }
        .onOpenURL { url in
            // Musicウィジェットのタップ（ytlite://music）。
            // Musicへ切り替え、曲があれば再生画面を開く
            guard url.scheme == "ytlite",
                  url.host == "music" else { return }
            musicOpened = true
            switchMusicMode(true)
            if session.isMusicTrack,
               session.currentVideo != nil {
                session.requestMusicNowPlaying()
            }
        }
        .onReceive(NotificationCenter.default.publisher(
            for: .ytHeaderMiniContextChanged)) { note in
            guard let tab = note.userInfo?["tab"] as? Int,
                  let eligible =
                    note.userInfo?["eligible"] as? Bool
            else { return }
            headerMiniEligibleByTab[tab] = eligible
        }
        .onChange(of: musicMode) { _, toMusic in
            if !toMusic { ytliteOpened = true }
            ModeSwitchTracker.lastSwitchAt = Date()
            guard modeSwitchAnimation != "none" else {
                modeSwitchPhase = 1
                return
            }
            modeSwitchGeneration += 1
            let generation = modeSwitchGeneration
            // 新画面が1フレーム描画されてから旧画面の
            // スナップショットをフェードアウトさせる
            DispatchQueue.main.asyncAfter(
                deadline: .now() + 0.05) {
                guard generation == modeSwitchGeneration
                else { return }
                withAnimation(.easeOut(duration: 0.35)) {
                    modeSwitchSnapshotOpacity = 0
                }
                DispatchQueue.main.asyncAfter(
                    deadline: .now() + 0.4) {
                    guard generation == modeSwitchGeneration
                    else { return }
                    modeSwitchSnapshot = nil
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(
            for: UIDevice.orientationDidChangeNotification)) { _ in
            session.handleDeviceOrientation()
        }
        .onChange(of: scenePhase) { _, phase in
            AppVisibility.setActive(phase == .active)
            if phase == .active {
                // キーボード通知を取りこぼしていた場合の保険。
                // テキスト入力がFirst Responderでなければ
                // 表示中フラグを戻す（タブバーが消えたままに
                // ならないように）
                if keyboardVisible,
                   !Self.hasTextFirstResponder() {
                    keyboardVisible = false
                }
                // 前面復帰で映像トラックを戻す
                session.restoreVideoTracksAfterForeground()
                // PiP中なら畳んで元の画面へ戻す
                session.stopPiPOnForeground()
            }
            // システム自動開始は常時false。念のため
            // 非アクティブ／バックグラウンド移行時にも
            // 全コントローラへfalseを再適用する
            if phase == .inactive || phase == .background {
                session.disableSystemAutoPiP()
                // PiP無しのバックグラウンド音声継続では、
                // 映像描画が止まる前に映像トラックだけ止める
                // （音声まで一瞬止まる切り替えを避ける）
                session.disableVideoTracksForBackgroundIfNeeded()
            }
            guard phase == .background else { return }
            if !Settings.backgroundPlayback {
                // バックグラウンド再生OFFなら一時停止
                session.player.pause()
            } else if Settings.autoPiP {
                // ホームに戻ったら再生中動画を明示的にPiPへ
                session.startPiPIfPlaying()
            }
            // バックグラウンド再生ON・自動PiP OFFなら音声だけ継続
        }
        // マイページタブ用のアカウントアイコン取得。ホーム右上の
        // アイコンを消した分、取得はここで行う（応答キャッシュ
        // 600秒）。ログイン・ログアウト後の更新はアカウント
        // 取得側と設定画面側で保持URLへ反映される
        .task(id: tabContentDeferred) {
            // ショートカット再生開始まではアカウント取得も
            // 後回しにする（解放後に取り直す）
            guard !tabContentDeferred else { return }
            if Settings.isLoggedIn {
                _ = await InnerTubeData().account()
            }
        }
        .task(id: shortcutCenter.deferTabContent) {
            // 再生が始まらないままタブ中身を出し続けない
            // よう、上限時間で生成を解放する
            guard shortcutCenter.deferTabContent else { return }
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled else { return }
            shortcutCenter.releaseTabDeferral()
        }
        .task(id: accountAvatarURLString) {
            guard let url = accountAvatarURL else {
                accountAvatarImage = nil
                return
            }
            let loaded = await ImageCache.shared.image(
                for: url, maxPixelSize: 128)
            guard !Task.isCancelled else { return }
            accountAvatarImage = loaded.map(
                Self.circularTabAvatar)
        }
        .sheet(isPresented: $showCreateSheet) {
            CreateSheetView()
                .ytSheetContentWidth()
                .ytSheetBackground()
                // Dynamic Type拡大時に5行目が切れないよう
                // 大きいdetentへも広げられるようにする
                .presentationDetents([.height(340),
                                      .medium, .large])
                .presentationDragIndicator(.visible)
        }
    }
}

extension RootView {
    /// テキスト入力系がFirst Responderか（キーボード表示中
    /// フラグの取りこぼし再判定用）
    static func hasTextFirstResponder() -> Bool {
        func search(_ view: UIView) -> Bool {
            if view.isFirstResponder,
               view is UITextField || view is UITextView
                || view is UISearchBar {
                return true
            }
            return view.subviews.contains(where: search)
        }
        return UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .contains(where: search)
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
                    // 全画面プレーヤーは動画ページ内の単一プレーヤーの
                    // 枠拡大で表示するため、そのままでは別ページの下に
                    // 隠れる。全画面中だけ別ページを隠し、解除で戻す
                    // （以前はRootのオーバーレイが別ページより手前だった）
                    .opacity(session.isFullscreen ? 0 : 1)
                    .allowsHitTesting(!session.isFullscreen)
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
    /// 詳細画面でもオフライン表示を出す（ホーム上部バーと同じ判定）
    @ObservedObject private var offlineState = OfflineState.shared

    private var title: String {
        switch route {
        case .channel: return ""
        case .playlist(_, let title, _): return title
        case .history: return L("履歴")
        case .downloads: return L("オフライン")
        case .subscribedChannels: return L("登録チャンネル")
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
                    if offlineState.isOffline {
                        // 濃さはホーム側の無効化ボタンに寄せて薄くする
                        Image(systemName: "wifi.slash")
                            .font(.title3)
                            .foregroundColor(YTColor.primaryText)
                            .opacity(0.5)
                            .accessibilityLabel(
                                L(Settings.offlineModeEnabled
                                    ? "オフラインモードです"
                                    : "オフラインです"))
                    }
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
        // すりガラスヘッダーに持つ（ホーム等から開いた時と
        // 共通化するため）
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
        .accessibilityLabel(L("戻る"))
        // ヘッダーボタンのガラス背景は付けない（素のまま）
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
        case .playlist(let id, let title, let removable):
            PlaylistView(playlistID: id, title: title,
                         removable: removable, path: $path)
        case .history:
            HistoryView(path: $path)
        case .downloads:
            DownloadsView(path: $path)
        case .subscribedChannels:
            SubscribedChannelsView(path: $path)
        }
    }
}

/// 背景（タブ中身・Music chrome）へのタッチを止める吸収層。
/// 進行度とフラグだけを購読し、RootView全体は再評価しない。
/// 動画ページ表示中・縦ドラッグ中・最小化中・進行度が
/// 中間（0と1の間）の間だけ置く
private struct BackgroundTouchAbsorber: View {
    @ObservedObject var session: PlaybackSession
    @ObservedObject private var drag: PageDragProgressState
    @ObservedObject private var flags: PageTransitionFlagsState

    init(session: PlaybackSession) {
        _session = ObservedObject(wrappedValue: session)
        _drag = ObservedObject(
            wrappedValue: session.transition.drag)
        _flags = ObservedObject(
            wrappedValue: session.transition.flags)
    }

    var body: some View {
        if session.presentedVideo != nil
            || session.verticalDragActive
            || session.isMinimizing
            || flags.dragActive
            || flags.isFadeTransition
            || (drag.value > 0 && drag.value < 1) {
            Color.clear
                .frame(maxWidth: .infinity,
                       maxHeight: .infinity)
                .contentShape(Rectangle())
        }
    }
}

/// カードのサムネイル位置・大きさから動画ページへ拡大する遷移（公式方式）。
/// ページ上端のプレーヤーがサムネイルに重なる姿から始め、
/// 下部コンテンツはVideoView側でフェードインする。
/// ミニプレーヤー遷移アニメーションOFF時のフェード。
/// Musicプレーヤーの進捗（nowPlayingProgress）と同じ形で、
/// 進行度から不透明度だけを決める：再生バー側は進捗0.6で
/// 消え、再生画面側は進捗0.9で出切る。ここでは進行度
/// pageDragProgress（0=動画ページ 1=ミニ）を反転して
/// Music側の進捗に合わせる。進行度だけを購読し、
/// RootView全体は再評価しない
/// 共通ヘッダーミニを再生画面の展開に合わせて消す。
/// 展開度だけを購読し、RootView全体は再評価しない
private struct HeaderMiniExpansionFadeModifier: ViewModifier {
    @ObservedObject private var nowPlaying: MusicNowPlayingState

    init(nowPlaying: MusicNowPlayingState) {
        _nowPlaying = ObservedObject(
            wrappedValue: nowPlaying)
    }

    func body(content: Content) -> some View {
        let t = min(max(
            nowPlaying.nowPlayingProgress / 0.6, 0), 1)
        content
            .opacity(1 - t * t * (3 - 2 * t))
            .animation(.spring(response: 0.55,
                               dampingFraction: 0.92),
                       value: nowPlaying.nowPlayingProgress)
            .allowsHitTesting(
                nowPlaying.nowPlayingProgress < 0.5)
    }
}

private struct MiniTransitionFadeModifier: ViewModifier {
    @ObservedObject private var drag: PageDragProgressState
    @ObservedObject private var flags: PageTransitionFlagsState
    var isMiniPlayer: Bool
    var suppressed: Bool
    var restingOpacity: Double

    init(transition: PageTransitionState,
         isMiniPlayer: Bool,
         suppressed: Bool,
         restingOpacity: Double) {
        _drag = ObservedObject(wrappedValue: transition.drag)
        _flags = ObservedObject(wrappedValue: transition.flags)
        self.isMiniPlayer = isMiniPlayer
        self.suppressed = suppressed
        self.restingOpacity = restingOpacity
    }

    /// Music側と同じsmoothstep（両端を緩やかにする）
    private func smoothStep(_ value: Double) -> Double {
        let t = min(max(value, 0), 1)
        return t * t * (3 - 2 * t)
    }

    func body(content: Content) -> some View {
        // 分岐でcontentの置き場所を変えると同一性が変わり
        // 配下が破棄・再生成される（OFFドラッグ開始・終了で
        // 動画ページ全体が作り直されていた）。単一チェーンで
        // 不透明度の値だけを条件計算する
        // Music側の進捗（0=ミニ 1=動画ページ）
        let progress = 1.0 - Double(min(max(drag.value, 0), 1))
        let fadeOpacity = isMiniPlayer
            ? 1 - smoothStep(progress / 0.6)
            : smoothStep(progress / 0.9)
        let opacity = flags.isFadeTransition && !suppressed
            ? fadeOpacity
            : (suppressed ? 0 : restingOpacity)
        content.opacity(opacity)
    }
}

struct OpenFromThumbnail: ViewModifier {
    @ObservedObject var session: PlaybackSession
    /// 拡大進行度だけを購読する（セッション全体の再評価を避ける）
    @ObservedObject private var flags: PageTransitionFlagsState

    init(session: PlaybackSession,
         transition: PageTransitionState) {
        _session = ObservedObject(wrappedValue: session)
        _flags = ObservedObject(wrappedValue: transition.flags)
    }

    func body(content: Content) -> some View {
        if let frame = session.openSourceFrame, flags.openProgress < 1 {
            let screen = UIScreen.main.bounds
            // ページ実幅はセーフエリア内幅。横画面で画面幅
            // （852pt）基準にすると倍率も重ねる画像も
            // 大きくなり、着地位置とずれる
            let safe = UIApplication.shared.connectedScenes
                .compactMap { ($0 as? UIWindowScene)?.keyWindow }
                .first?.safeAreaInsets ?? .zero
            let pageWidth = max(screen.width - safe.left
                                - safe.right, 1)
            let progress = flags.openProgress
            // サムネイル幅＝ページ幅×倍率になる倍率から1へ
            let startScale = frame.width / pageWidth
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
                        .frame(width: pageWidth,
                               height: pageWidth * 9.0 / 16.0)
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

/// Liquid Glass時にシステムタブバーのラベル文字を消す。
/// SwiftUI側のタブラベルをアイコンのみにしても、UIKit側に
/// 一度作られたタブ項目のタイトルは残ることがあるため、
/// 実物のUITabBarを探して項目のタイトルを直接消す。
/// 既存デザインではシステムタブバー自体を隠して自前バーに
/// 替えるので、タイトルを戻す必要はない。旧iOSでは
/// enabledが常にfalseで何もしない
private struct TabBarTitleHider: UIViewRepresentable {
    var enabled: Bool

    /// 予約中の走査。更新のたびに全階層走査を3回分
    /// 積まないよう、前回分を取り消してから予約する
    final class Coordinator {
        var pending: [DispatchWorkItem] = []

        func cancelPending() {
            pending.forEach { $0.cancel() }
            pending = []
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        apply(from: view, coordinator: context.coordinator)
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        apply(from: view, coordinator: context.coordinator)
    }

    static func dismantleUIView(_ view: UIView,
                                coordinator: Coordinator) {
        coordinator.cancelPending()
    }

    private func apply(from view: UIView,
                       coordinator: Coordinator) {
        coordinator.cancelPending()
        guard enabled else { return }
        // タブバーがまだ階層に入っていない／項目が作り直された
        // 直後の場合があるため、見つからない・タイトルが
        // 残っていた時だけ少し置いてもう一度当てる。
        // 既に消えている通常時は走査1回で終わる
        schedule(from: view, coordinator: coordinator,
                 delay: 0, retry: true)
    }

    private func schedule(from view: UIView,
                          coordinator: Coordinator,
                          delay: TimeInterval, retry: Bool) {
        let work = DispatchWorkItem { [weak view] in
            guard let view else { return }
            guard let window = view.window,
                  let tabBar = Self.findTabBar(in: window)
            else {
                if retry {
                    schedule(from: view,
                             coordinator: coordinator,
                             delay: 0.35, retry: false)
                }
                return
            }
            var hadTitle = false
            for item in tabBar.items ?? [] {
                if item.title != nil {
                    item.title = nil
                    hadTitle = true
                }
            }
            if retry, hadTitle {
                schedule(from: view, coordinator: coordinator,
                         delay: 0.35, retry: false)
            }
        }
        coordinator.pending.append(work)
        DispatchQueue.main.asyncAfter(
            deadline: .now() + delay, execute: work)
    }

    private static func findTabBar(in view: UIView) -> UITabBar? {
        if let tabBar = view as? UITabBar {
            return tabBar
        }
        for subview in view.subviews {
            if let tabBar = findTabBar(in: subview) {
                return tabBar
            }
        }
        return nil
    }
}

/// 公式風Liquid Glassタブバー本体。ドラッグ状態と実験設定の
/// 購読をこのビューに閉じ、指追従・設定変更でRootView全体
/// （タブ中身含む）が再評価されないようにする
private struct OfficialTabBarView: View {
    let items: [(icon: String, label: String)]
    let musicMode: Bool
    let displaySelected: Int
    let accountAvatarURL: URL?
    let onTap: (Int) -> Void
    @Environment(\.colorScheme) private var colorScheme
    // 公式風タブバー実験設定（設定→その他→実験）。
    // AppStorageで直接監視し、変更を即時反映する
    @AppStorage(Settings.officialTabDarkTintKey)
    private var officialTabDarkTint = YTExperimentDefaults.officialTabDarkTint
    @AppStorage(Settings.officialTabDarkGlossTopKey)
    private var officialTabDarkGlossTop = YTExperimentDefaults.officialTabDarkGlossTop
    @AppStorage(Settings.officialTabDarkGlossMiddleKey)
    private var officialTabDarkGlossMiddle = YTExperimentDefaults.officialTabDarkGlossMiddle
    @AppStorage(Settings.officialTabDarkGlossBottomKey)
    private var officialTabDarkGlossBottom = YTExperimentDefaults.officialTabDarkGlossBottom
    @AppStorage(Settings.officialTabDarkRimTopKey)
    private var officialTabDarkRimTop = YTExperimentDefaults.officialTabDarkRimTop
    @AppStorage(Settings.officialTabDarkRimMiddleKey)
    private var officialTabDarkRimMiddle = YTExperimentDefaults.officialTabDarkRimMiddle
    @AppStorage(Settings.officialTabDarkRimBottomKey)
    private var officialTabDarkRimBottom = YTExperimentDefaults.officialTabDarkRimBottom
    @AppStorage(Settings.officialTabDarkPillKey)
    private var officialTabDarkPill = YTExperimentDefaults.officialTabDarkPill
    @AppStorage(Settings.officialTabDarkPillRimKey)
    private var officialTabDarkPillRim = YTExperimentDefaults.officialTabDarkPillRim
    @AppStorage(Settings.officialTabDarkShadowKey)
    private var officialTabDarkShadow = YTExperimentDefaults.officialTabDarkShadow
    @AppStorage(Settings.officialTabLightTintKey)
    private var officialTabLightTint = YTExperimentDefaults.officialTabLightTint
    @AppStorage(Settings.officialTabLightGlossTopKey)
    private var officialTabLightGlossTop = YTExperimentDefaults.officialTabLightGlossTop
    @AppStorage(Settings.officialTabLightGlossMiddleKey)
    private var officialTabLightGlossMiddle = YTExperimentDefaults.officialTabLightGlossMiddle
    @AppStorage(Settings.officialTabLightGlossBottomKey)
    private var officialTabLightGlossBottom = YTExperimentDefaults.officialTabLightGlossBottom
    @AppStorage(Settings.officialTabLightRimTopKey)
    private var officialTabLightRimTop = YTExperimentDefaults.officialTabLightRimTop
    @AppStorage(Settings.officialTabLightRimMiddleKey)
    private var officialTabLightRimMiddle = YTExperimentDefaults.officialTabLightRimMiddle
    @AppStorage(Settings.officialTabLightRimBottomKey)
    private var officialTabLightRimBottom = YTExperimentDefaults.officialTabLightRimBottom
    @AppStorage(Settings.officialTabLightPillKey)
    private var officialTabLightPill = YTExperimentDefaults.officialTabLightPill
    @AppStorage(Settings.officialTabLightPillRimKey)
    private var officialTabLightPillRim = YTExperimentDefaults.officialTabLightPillRim
    @AppStorage(Settings.officialTabLightShadowKey)
    private var officialTabLightShadow = YTExperimentDefaults.officialTabLightShadow
    @AppStorage(Settings.officialTabSaturationKey)
    private var officialTabSaturation = YTExperimentDefaults.officialTabSaturation
    @AppStorage(Settings.officialTabRimWidthKey)
    private var officialTabRimWidth = YTExperimentDefaults.officialTabRimWidth
    @AppStorage(Settings.officialTabPillRimWidthKey)
    private var officialTabPillRimWidth = YTExperimentDefaults.officialTabPillRimWidth
    @AppStorage(Settings.officialTabInactiveIconOpacityKey)
    private var officialTabInactiveIconOpacity = YTExperimentDefaults.officialTabInactiveIconOpacity
    /// 公式風タブバーを指で押さえている／横スライド中か。
    /// 選択ピルが指位置へ追従し、離した位置のタブで確定する
    @State private var officialTabDragging = false
    /// スライド中の選択ピル中心x（バー内座標）。nilなら
    /// 選択中タブの中心に置く
    @State private var officialTabDragCenterX: CGFloat?
    /// 公式風タブバーの選択ピルが今置かれているタブ。
    /// 画面の中身はスライドさせず即時切替にし、ピルだけを
    /// 旧タブ位置から新タブ位置へタブ順の方向
    /// （右のタブへは右へ、左のタブへは左へ）滑らせるため、
    /// 選択状態とは分けて保持する
    @State private var officialPillIndex = 0

    init(items: [(icon: String, label: String)],
         musicMode: Bool,
         displaySelected: Int,
         accountAvatarURL: URL?,
         onTap: @escaping (Int) -> Void) {
        self.items = items
        self.musicMode = musicMode
        self.displaySelected = displaySelected
        self.accountAvatarURL = accountAvatarURL
        self.onTap = onTap
        // バーが作り直された時（デザイン切替等）もピルを
        // 現在の選択位置から始める
        _officialPillIndex = State(initialValue: displaySelected)
    }

    /// バーのアイコン。マイページだけアカウントアイコンに
    /// 替え、未ログイン・未取得時は人物アイコンに戻す
    @ViewBuilder
    private func tabIcon(index: Int, icon: String,
                         iconSize: CGFloat,
                         avatarSize: CGFloat,
                         selected: Bool = false,
                         weight: Font.Weight = .regular)
        -> some View {
        if !musicMode, index == 4, let url = accountAvatarURL {
            AvatarView(url: url, size: avatarSize)
        } else if index == 0 || (!musicMode && index == 1) {
            Image((index == 0
                   ? "HomeTabIcon" : "ShortsTabIcon")
                  + (selected ? "Fill" : ""))
                .renderingMode(.template)
                .resizable()
                .scaledToFit()
                .frame(width: iconSize + 6,
                       height: iconSize + 6)
        } else {
            Image(systemName: icon)
                .font(.system(size: iconSize, weight: weight))
        }
    }

    /// 実験設定の値を表示範囲内へ収める（保存値が範囲外でも
    /// 色や線幅が破綻しないようにする）
    private func officialTabValue(_ value: Double,
                                  _ range: ClosedRange<Double>)
        -> Double {
        min(max(value, range.lowerBound), range.upperBound)
    }

    var body: some View {
        let dark = colorScheme == .dark
        return GeometryReader { geo in
            let count = max(items.count, 1)
            let spacing: CGFloat = 2
            let itemWidth = (geo.size.width - 20
                - spacing * CGFloat(count - 1))
                / CGFloat(count)
            let step = itemWidth + spacing
            let firstCenter = 10 + itemWidth / 2
            let lastCenter = firstCenter
                + step * CGFloat(count - 1)
            // ピル位置は選択状態でなくofficialPillIndexで
            // 決める。選択切替はアニメーション無し（画面を
            // スライドさせない）でも、ピルだけ旧位置から
            // 新位置へタブ順の方向に滑る
            let pillIndex = min(max(officialPillIndex, 0),
                                count - 1)
            let pillCenterX = officialTabDragCenterX
                ?? (firstCenter
                    + step * CGFloat(pillIndex))
            // 指位置に一番近いタブ（スライド中の強調と
            // 離した時の確定先）
            let nearestIndex = min(
                max(Int(((pillCenterX - firstCenter) / step)
                            .rounded()), 0),
                count - 1)
            let activeIndex = officialTabDragging
                ? nearestIndex : displaySelected
            ZStack {
                // ガラス面＋光沢。アイコンの下に敷くため、
                // 光沢グラデーションでアイコンが洗われない
                Color.clear
                    .frame(maxWidth: .infinity)
                    .frame(height: 50)
                    .ytGlassCapsule(
                        fallback: Color.black.opacity(0.45),
                        interactive: true,
                        officialTabBar: true,
                        officialTabBarTintOpacity:
                            officialTabValue(
                                dark ? officialTabDarkTint
                                     : officialTabLightTint,
                                0...0.9))
                    .saturation(officialTabValue(
                        officialTabSaturation, 0.5...2))
                    // 乗算の薄いグレーを重ねたらバー全体が
                    // 真っ白になった（ガラスの背景ぼかしは
                    // 同じ合成グループに無く、乗算先が背景に
                    // ならなかった）ため外した。暗くするのは
                    // clearガラス＋tintだけに任せる
                    .overlay {
                        Capsule().fill(LinearGradient(
                            stops: [
                                .init(color: Color.white.opacity(
                                          officialTabValue(
                                              dark
                                              ? officialTabDarkGlossTop
                                              : officialTabLightGlossTop,
                                              0...0.5)),
                                      location: 0),
                                .init(color: Color.white.opacity(
                                          officialTabValue(
                                              dark
                                              ? officialTabDarkGlossMiddle
                                              : officialTabLightGlossMiddle,
                                              0...0.5)),
                                      location: 0.30),
                                .init(color: Color.clear,
                                      location: 0.60),
                                .init(color: Color.black.opacity(
                                          officialTabValue(
                                              dark
                                              ? officialTabDarkGlossBottom
                                              : officialTabLightGlossBottom,
                                              0...0.5)),
                                      location: 1),
                            ],
                            startPoint: .top,
                            endPoint: .bottom))
                    }
                    .overlay {
                        // 縁ハイライト（リムライト）。画像通り
                        // 細く薄くし、白枠に見せない
                        Capsule().stroke(LinearGradient(
                            stops: [
                                .init(color: Color.white.opacity(
                                          officialTabValue(
                                              dark
                                              ? officialTabDarkRimTop
                                              : officialTabLightRimTop,
                                              0...0.9)),
                                      location: 0),
                                .init(color: Color.white.opacity(
                                          officialTabValue(
                                              dark
                                              ? officialTabDarkRimMiddle
                                              : officialTabLightRimMiddle,
                                              0...0.9)),
                                      location: 0.45),
                                .init(color: Color.white.opacity(
                                          officialTabValue(
                                              dark
                                              ? officialTabDarkRimBottom
                                              : officialTabLightRimBottom,
                                              0...0.9)),
                                      location: 1),
                            ],
                            startPoint: .top,
                            endPoint: .bottom),
                            lineWidth: CGFloat(
                                officialTabValue(
                                    officialTabRimWidth, 0...3)))
                    }
                    .shadow(
                        color: Color.black.opacity(
                            officialTabValue(
                                dark ? officialTabDarkShadow
                                     : officialTabLightShadow,
                                0...0.6)),
                        radius: 10, y: 3)
                // 選択ピル。スライド中は指中心へそのまま
                // 追従し、少しだけ膨らむ。離すと確定先の
                // 中心へバネで収まる
                Capsule()
                    .fill(dark
                          ? Color.white.opacity(
                              officialTabValue(
                                  officialTabDarkPill, 0...0.5))
                          : Color.black.opacity(
                              officialTabValue(
                                  officialTabLightPill, 0...0.5)))
                    .overlay {
                        Capsule().stroke(
                            Color.white.opacity(
                                officialTabValue(
                                    dark
                                    ? officialTabDarkPillRim
                                    : officialTabLightPillRim,
                                    0...0.5)),
                            lineWidth: CGFloat(
                                officialTabValue(
                                    officialTabPillRimWidth,
                                    0...3)))
                    }
                    .frame(width: min(step * 1.16, 104),
                           height: 44)
                    .scaleEffect(
                        x: officialTabDragging ? 1.03 : 1,
                        y: officialTabDragging ? 1.05 : 1)
                    .offset(x: pillCenterX - geo.size.width / 2)
                    // 回転や復帰でバー幅が変わった時は
                    // ピルを滑らせず、選択が変わった時だけ滑らせる
                    .animation(
                        officialTabDragging
                            ? Animation?.none
                            : Animation.spring(
                                response: 0.35,
                                dampingFraction: 0.85),
                        value: pillIndex)
                    .allowsHitTesting(false)
                HStack(spacing: spacing) {
                    ForEach(Array(items.enumerated()),
                            id: \.offset) { index, item in
                        // タップ確定は既存デザインと同じButtonで
                        // 受ける。DragGestureのonEndedだけで受けると
                        // スクロール中の再タップを取りこぼし、
                        // 最上部へ戻らなかった。スライド確定は
                        // 下の同時DragGestureが受け、重複は
                        // タップ処理側で弾く
                        Button {
                            onTap(index)
                        } label: {
                        tabIcon(
                            index: index,
                            // 選択中は公式画像通り塗りアイコン
                            icon: !musicMode
                                && activeIndex == index
                                && index != 2
                                ? item.icon + ".fill"
                                : item.icon,
                            iconSize: !musicMode && index == 2
                                ? 25 : 20,
                            avatarSize: 27,
                            selected: activeIndex == index,
                            weight: .medium)
                            .foregroundColor(
                                dark ? Color.white
                                     : YTColor.primaryText)
                            .opacity(activeIndex == index
                                     ? 1
                                     : officialTabValue(
                                         officialTabInactiveIconOpacity,
                                         0...1))
                            .frame(maxWidth: .infinity)
                            .frame(height: 42)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(
                            item.label.isEmpty
                                ? L("作成") : item.label)
                        .accessibilityAddTraits(
                            displaySelected == index
                                ? .isSelected : [])
                    }
                }
                .padding(.horizontal, 10)
                .animation(.easeInOut(duration: 0.15),
                           value: activeIndex)
            }
            .frame(height: 50)
            .contentShape(Rectangle())
            .simultaneousGesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        // タップ（ほぼ動かない）ではピルを
                        // 指位置へ飛ばさない。離した時に旧タブ
                        // 位置から確定先へ滑らせる。実際に
                        // 横へ動かした時だけ指に追従する
                        guard abs(value.translation.width) > 6
                        else { return }
                        officialTabDragging = true
                        officialTabDragCenterX = min(
                            max(value.location.x, firstCenter),
                            lastCenter)
                    }
                    .onEnded { value in
                        // バーから大きく外れて離したら
                        // 確定せず、ピルは元のタブへ戻る
                        let cancelled = value.location.y < -24
                            || value.location.y > 74
                        let index = min(
                            max(Int(((value.location.x
                                      - firstCenter) / step)
                                        .rounded()), 0),
                            count - 1)
                        let wasDragging = officialTabDragging
                        officialTabDragging = false
                        officialTabDragCenterX = nil
                        // ほぼ動かないタップはButton側で確定済み。
                        // ここでは実際に滑らせた時だけ確定する
                        if !cancelled, wasDragging {
                            // ＋は選択にならないためピルは
                            // 元のタブへ戻し、それ以外は確定先へ
                            // タブ順の方向に滑らせる
                            let target = !musicMode && index == 2
                                ? displaySelected : index
                            withAnimation(.spring(
                                response: 0.35,
                                dampingFraction: 0.85)) {
                                officialPillIndex = target
                            }
                            onTap(index)
                        }
                    })
        }
        .frame(height: 50)
        .padding(.horizontal, 16)
        .padding(.bottom, 4)
        // Music切替で項目数が変わるため、スライド状態は
        // 持ち越さず、ピルは切替先の選択位置へ置き直す
        .onChange(of: musicMode) { _, _ in
            officialTabDragging = false
            officialTabDragCenterX = nil
            officialPillIndex = displaySelected
        }
        // バー以外の経路（システムタブバー等）で選択が
        // 変わった時も、ピルを旧位置から新位置へ滑らせる
        .onChange(of: displaySelected) { _, newValue in
            guard officialPillIndex != newValue else { return }
            withAnimation(.spring(response: 0.35,
                                  dampingFraction: 0.85)) {
                officialPillIndex = newValue
            }
        }
    }

}

/// Music⇔YTLite切替アニメーション。切替先の画面が
/// フェードで現れる（設定でなしも選択可）。
/// タブ中身は.hiddenで即時差し替えのため、旧画面との
/// クロスフェードではなく新画面の出現アニメーション
private struct ModeSwitchModifier: ViewModifier {
    var phase: CGFloat
    var style: String
    var isMusic: Bool

    func body(content: Content) -> some View {
        switch style {
        case "none":
            content
                .environment(\.ytModeSwitchFadePhase, 1)
        default:
            // フェードのみ。拡大を付けると、回転後の初回
            // 切り替えで旧画面寸法の中心を基準に拡大され、
            // 画面全体が右上へ寄って戻る動きになる
            // ヘッダー行・タブバー・ヘッダーミニは
            // フェードさせず、中身だけが環境値で
            // フェードする
            content
                .background {
                    // 背景もフェードさせる。即時切替だと
                    // YTLite→Musicで中身が透明な間だけ
                    // 真っ黒な画面が一瞬見える
                    ZStack {
                        YTColor.background
                        Color.black
                            .opacity(isMusic ? phase : 1 - phase)
                    }
                    .animation(.easeOut(duration: 0.35),
                               value: phase)
                    .ignoresSafeArea()
                }
                .environment(\.ytModeSwitchFadePhase, phase)
        }
    }
}

/// Music⇔YTLite切替の直後かどうか（ロゴ形状モーフ用）
enum ModeSwitchTracker {
    static var lastSwitchAt = Date.distantPast
    static var justSwitched: Bool {
        Date().timeIntervalSince(lastSwitchAt) < 1
    }
}

/// 超楕円（辺も少し膨らむ角丸）。指数2で楕円・円、
/// 大きいほど長方形に近づく
struct Superellipse: Shape {
    var exponent: CGFloat
    var animatableData: CGFloat {
        get { exponent }
        set { exponent = newValue }
    }
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let a = rect.width / 2
        let b = rect.height / 2
        let steps = 72
        for i in 0...steps {
            let t = 2 * CGFloat.pi * CGFloat(i) / CGFloat(steps)
            let c = cos(t)
            let s = sin(t)
            let x = a * pow(abs(c), 2 / exponent) * (c >= 0 ? 1 : -1)
            let y = b * pow(abs(s), 2 / exponent) * (s >= 0 ? 1 : -1)
            let point = CGPoint(x: rect.midX + x, y: rect.midY + y)
            if i == 0 { path.move(to: point) }
            else { path.addLine(to: point) }
        }
        path.closeSubpath()
        return path
    }
}

/// 左上ロゴ。切替直後だけ、相手側の形（超楕円34×24⇔
/// 円28）から自分の形へモーフする。ウィングの中心は固定
struct ModeLogoView: View {
    var isMusic: Bool
    @AppStorage(Settings.modeSwitchAnimationKey)
    private var modeSwitchAnimation = "none"
    @State private var phase: CGFloat = 1

    private func lerp(_ from: CGFloat, _ to: CGFloat) -> CGFloat {
        from + (to - from) * phase
    }

    var body: some View {
        let width = isMusic ? lerp(34, 28) : lerp(28, 34)
        let height = isMusic ? lerp(24, 28) : lerp(28, 24)
        // YTLite側は指数4.4の超楕円（辺も少し膨らむ）、
        // Music側は指数2＝正円
        let exponent = isMusic ? lerp(4.4, 2) : lerp(2, 4.4)
        ZStack {
            Superellipse(exponent: exponent)
                .fill(Color(red: 1.0, green: 0.0, blue: 0.0))
                .frame(width: width, height: height)
            Image("WingLogo")
                .resizable()
                .scaledToFit()
                .frame(height: 18)
                .foregroundColor(.white)
        }
        .frame(width: 34, height: 28)
        .onAppear {
            guard modeSwitchAnimation != "none",
                  ModeSwitchTracker.justSwitched else {
                phase = 1
                return
            }
            phase = 0
            withAnimation(.easeInOut(duration: 0.35)) {
                phase = 1
            }
        }
    }
}

/// 左上ロゴの文字（両モードで書体・位置を揃える）。
/// 切替時は前の文字とクロスフェードする
struct ModeLogoTextView: View {
    var text: String
    var previousText: String
    var color: Color
    @AppStorage(Settings.modeSwitchAnimationKey)
    private var modeSwitchAnimation = "none"
    @State private var phase: Double = 1

    private func crossfadeIfJustSwitched() {
        guard modeSwitchAnimation != "none",
              ModeSwitchTracker.justSwitched else {
            phase = 1
            return
        }
        var transaction = Transaction()
        transaction.animation = nil
        withTransaction(transaction) { phase = 0 }
        withAnimation(.easeInOut(duration: 0.35)) {
            phase = 1
        }
    }

    private func label(_ value: String) -> some View {
        Text(verbatim: value)
            .font(.system(size: 22, weight: .bold))
            .tracking(-0.5)
            .foregroundColor(color)
            .lineLimit(1)
    }

    var body: some View {
        ZStack(alignment: .leading) {
            label(text).opacity(0)
            label(previousText).opacity(1 - phase)
            label(text).opacity(phase)
        }
        .onAppear { crossfadeIfJustSwitched() }
        .onChange(of: text) { _, _ in
            crossfadeIfJustSwitched()
        }
    }
}

/// 横画面YTLiteのヘッダー中央に出すMusic曲ミニ。
/// Music側ヘッダーミニと同じ寸法（高さ40pt・
/// アートワーク32pt・最大幅380pt）で、進捗線は
/// ヘッダー44ptの下端内側に合わせる
private struct LandscapeMusicHeaderMini: View {
    @ObservedObject var session: PlaybackSession
    @ObservedObject private var controller: PlayerController
    @ObservedObject private var waveform: MusicWaveformState
    @ObservedObject private var lyricsState: MusicLyricsState
    @ObservedObject private var commentsState:
        MusicCommentsState
    @AppStorage(Settings.musicArtworkAnimationKey)
    private var musicArtworkAnimation = true
    let video: VideoItem
    let musicMode: Bool
    let onTap: () -> Void

    init(session: PlaybackSession, video: VideoItem,
         musicMode: Bool,
         waveform: MusicWaveformState,
         lyricsState: MusicLyricsState,
         commentsState: MusicCommentsState,
         onTap: @escaping () -> Void) {
        self.session = session
        _controller = ObservedObject(
            wrappedValue: session.player)
        _waveform = ObservedObject(wrappedValue: waveform)
        _lyricsState = ObservedObject(
            wrappedValue: lyricsState)
        _commentsState = ObservedObject(
            wrappedValue: commentsState)
        self.video = video
        self.musicMode = musicMode
        self.onTap = onTap
    }

    /// 左枠に静止画像を出すか。タブバーミニと同じ条件で、
    /// 移動レイヤーが出ている間は透明枠だけにして
    /// 遷移中に二重表示しない。YTLite側では移動レイヤーが
    /// Music側にあって見えないため静止画像を残す
    private var showsStaticArtwork: Bool {
        !musicMode
            || !musicArtworkAnimation
            || lyricsState.showLyrics
            || commentsState.showComments
            || (waveform.waveformStyle != .off
                && !waveform.waveformArtworkOn)
    }

    var body: some View {
        HStack(spacing: 10) {
            Color.clear
                .frame(width: 32, height: 32)
                .overlay {
                    if showsStaticArtwork {
                        CachedImage(
                            url: session.currentThumbnailURL
                                ?? video.thumbnailURL,
                            maxPixelSize: 256, fadesIn: false)
                            .frame(width: 32, height: 32)
                            .clipped()
                            .clipShape(RoundedRectangle(
                                cornerRadius: 5,
                                style: .circular))
                            .id(video.id)
                            .transition(.opacity)
                    }
                }
            VStack(alignment: .leading, spacing: 2) {
                Text(video.title)
                    .font(.footnote.bold())
                    .foregroundColor(YTColor.primaryText)
                    .lineLimit(1)
                Text(video.channelTitle)
                    .font(.caption2)
                    .foregroundColor(.gray)
                    .lineLimit(1)
            }
            .id(video.id)
            .transition(.opacity)
            Spacer()
            Button {
                controller.togglePlayPause()
            } label: {
                Image(systemName:
                    controller.isPlaybackActive
                    ? "pause.fill" : "play.fill")
                    .font(.title3)
                    .foregroundColor(YTColor.primaryText)
                    .frame(width: 36, height: 40)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L(
                controller.isPlaybackActive
                ? "一時停止" : "再生"))
            Button {
                session.musicNextHandler?()
            } label: {
                Image(systemName: "forward.fill")
                    .font(.title3)
                    .foregroundColor(YTColor.primaryText)
                    .frame(width: 36, height: 40)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L("次の曲"))
            Button {
                session.close()
            } label: {
                Image(systemName: "xmark")
                    .font(.footnote.bold())
                    .foregroundColor(YTColor.primaryText)
                    .frame(width: 30, height: 40)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L("閉じる"))
        }
        .padding(.horizontal, 4)
        // 曲替わりはアートワークと曲名を0.3秒クロスフェード
        .animation(.easeInOut(duration: 0.3), value: video.id)
        .overlay(alignment: .bottom) {
            MiniProgressLineView(
                controller: controller,
                clock: controller.clock,
                isLive: video.isLive,
                showsBuffer: false)
                .frame(height: 2.5)
                .offset(y: 2)
        }
        .contentShape(Rectangle())
        .onTapGesture { onTap() }
    }
}
