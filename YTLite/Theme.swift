import SwiftUI
import UIKit

extension Notification.Name {
    /// 設定でログイン状態（アカウント）が変わった。
    /// ホーム／登録タブ／Musicが個人向け表示を
    /// 取り直すための通知。開いた画面自身もこの通知で
    /// 取り直す（Musicの歯車だけは直接取り直すため、
    /// 自分発の通知をuserInfoのsourceで見分けて除く）
    static let ytLoginScopeChanged =
        Notification.Name("ytlite.loginScopeChanged")
}

/// 公式アプリの配色（ライト/ダーク両対応、システム追従）
enum YTColor {
    /// QLEDテーマ（有機EL向けの純黒基調で、黒い画素を
    /// 消灯して消費電力を抑える配色）かどうか。色の取得の
    /// たびにUserDefaultsを読まないようキャッシュし、
    /// UserDefaults変更通知で無効化する（テーマ変更は
    /// @AppStorage経由で書き込まれるため通知で拾える）
    private static let qledLock = NSLock()
    private static var cachedIsQLED: Bool?
    private static var defaultsObserver: NSObjectProtocol?

    private static var isQLED: Bool {
        qledLock.lock()
        if let cachedIsQLED {
            qledLock.unlock()
            return cachedIsQLED
        }
        let value = UserDefaults.standard.string(
            forKey: Settings.themeModeKey) == "qled"
        cachedIsQLED = value
        if defaultsObserver == nil {
            defaultsObserver = NotificationCenter.default
                .addObserver(
                    forName: UserDefaults.didChangeNotification,
                    object: nil, queue: nil) { _ in
                    YTColor.qledLock.lock()
                    YTColor.cachedIsQLED = nil
                    YTColor.qledLock.unlock()
                }
        }
        qledLock.unlock()
        return value
    }

    /// 配色一式。dynamic Colorの生成は初回だけにし、
    /// 以降は同じColorを返す（取得ごとの生成を避ける）
    private struct Palette {
        var background: Color
        var surface: Color
        var surfaceDim: Color
        var primaryText: Color
        var secondaryText: Color
        var divider: Color
        var creatorPill: Color
        var placeholder: Color
    }

    private static func dynamic(light: UIColor,
                                dark: UIColor) -> Color {
        Color(UIColor { traits in
            traits.userInterfaceStyle == .dark ? dark : light
        })
    }

    private static let standardPalette = Palette(
        // 背景 ダーク #0f0f0f / ライト #ffffff
        background: dynamic(
            light: .white,
            dark: UIColor(red: 0.059, green: 0.059,
                          blue: 0.059, alpha: 1)),
        // チップ・ピル・検索欄などの面
        surface: dynamic(
            light: UIColor(red: 0.95, green: 0.95,
                           blue: 0.95, alpha: 1),
            dark: UIColor(red: 0.153, green: 0.153,
                          blue: 0.153, alpha: 1)),
        // 説明欄などの面
        surfaceDim: dynamic(
            light: UIColor(red: 0.96, green: 0.96,
                           blue: 0.96, alpha: 1),
            dark: UIColor(red: 0.122, green: 0.122,
                          blue: 0.122, alpha: 1)),
        primaryText: dynamic(
            light: UIColor(red: 0.06, green: 0.06,
                           blue: 0.06, alpha: 1),
            dark: .white),
        // 補助テキスト
        secondaryText: dynamic(
            light: UIColor(red: 0.38, green: 0.38,
                           blue: 0.38, alpha: 1),
            dark: UIColor(red: 0.667, green: 0.667,
                          blue: 0.667, alpha: 1)),
        divider: dynamic(
            light: UIColor(white: 0.88, alpha: 1),
            dark: UIColor(white: 0.2, alpha: 1)),
        // 投稿主コメントの名前ピル背景（公式風）
        creatorPill: dynamic(
            light: UIColor(white: 0.90, alpha: 1),
            dark: UIColor(white: 0.24, alpha: 1)),
        placeholder: dynamic(
            light: UIColor(white: 0.9, alpha: 1),
            dark: UIColor(white: 0.18, alpha: 1)))

    /// QLEDは純黒基調（ライト／ダークによらず固定）
    private static let qledPalette = Palette(
        background: Color(.black),
        surface: Color(UIColor(white: 0.08, alpha: 1)),
        surfaceDim: Color(UIColor(white: 0.06, alpha: 1)),
        primaryText: Color(.white),
        secondaryText: Color(
            UIColor(red: 0.667, green: 0.667,
                    blue: 0.667, alpha: 1)),
        divider: Color(UIColor(white: 0.14, alpha: 1)),
        creatorPill: Color(UIColor(white: 0.14, alpha: 1)),
        placeholder: Color(UIColor(white: 0.10, alpha: 1)))

    private static var palette: Palette {
        isQLED ? qledPalette : standardPalette
    }

    static var background: Color { palette.background }
    static var surface: Color { palette.surface }
    static var surfaceDim: Color { palette.surfaceDim }
    static var primaryText: Color { palette.primaryText }
    static var secondaryText: Color { palette.secondaryText }
    static var divider: Color { palette.divider }
    static var creatorPill: Color { palette.creatorPill }
    static var placeholder: Color { palette.placeholder }
    /// Music用。ダークでは白、ライトでは黒の重ね色
    static func musicOverlay(_ opacity: Double) -> Color {
        dynamic(light: UIColor(white: 0, alpha: opacity),
                dark: UIColor(white: 1, alpha: opacity))
    }
    /// Music用。ダークでは指定の白さ、ライトでは薄い黒
    static func musicSurface(darkWhite: Double) -> Color {
        dynamic(light: UIColor(white: 0, alpha: 0.08),
                dark: UIColor(white: darkWhite, alpha: 1))
    }
    static let red = Color(red: 1.0, green: 0.0, blue: 0.2)
    /// 公式のリンク・トグルON色（#3ea6ff）
    static let blue = Color(red: 0.243, green: 0.651, blue: 1.0)
}

/// 実験設定（公式風タブバー24項目＋マイページ
/// グラデーション14項目）の初期値の定義。
/// MiscViews内の@AppStorage初期値・設定画面の「初期値」表示・
/// 変更項目コピーの比較・初期値リセットは全てここを参照する
/// （以前は各所に同じ数値が重複し、片方だけ変えると
/// 表示とリセットがずれる形だった）。RootViewの公式風
/// タブバー用@AppStorage初期値もここを参照する。
/// 保存キーはModels.swiftのSettings.*Keyのまま変えていない
enum YTExperimentDefaults {
    // 公式風タブバー（ダーク）
    static let officialTabDarkTint = 0.75
    static let officialTabDarkGlossTop = 0.00
    static let officialTabDarkGlossMiddle = 0.00
    static let officialTabDarkGlossBottom = 0.00
    static let officialTabDarkRimTop = 0.05
    static let officialTabDarkRimMiddle = 0.05
    static let officialTabDarkRimBottom = 0.05
    static let officialTabDarkPill = 0.20
    static let officialTabDarkPillRim = 0.12
    static let officialTabDarkShadow = 0.00
    // 公式風タブバー（ライト）
    static let officialTabLightTint = 0.30
    static let officialTabLightGlossTop = 0.00
    static let officialTabLightGlossMiddle = 0.00
    static let officialTabLightGlossBottom = 0.00
    static let officialTabLightRimTop = 0.05
    static let officialTabLightRimMiddle = 0.05
    static let officialTabLightRimBottom = 0.05
    static let officialTabLightPill = 0.20
    static let officialTabLightPillRim = 0.12
    static let officialTabLightShadow = 0.00
    // 公式風タブバー（共通）
    static let officialTabSaturation = 1.35
    static let officialTabRimWidth = 0.8
    static let officialTabPillRimWidth = 0.7
    static let officialTabInactiveIconOpacity = 0.92
    // マイページグラデーション（ダーク／ライト／共通）
    static let myPageGradientDarkCenter = 0.55
    static let myPageGradientDarkMiddle = 0.18
    static let myPageGradientDarkOuter = 0.05
    static let myPageGradientLightCenter = 0.32
    static let myPageGradientLightMiddle = 0.10
    static let myPageGradientLightOuter = 0.03
    static let myPageGradientMiddleLocation = 0.45
    static let myPageGradientOuterLocation = 0.65
    static let myPageGradientRadius = 450.0
    static let myPageGradientHeight = 800.0
    static let myPageGradientTopOverflow = 300.0
    static let myPageGradientCenterX = 45.0
    static let myPageGradientCenterY = 49.0
    static let myPageGradientSaturation = 2.0
}

/// Liquid Glass（iOS 26）対応。軽量のため適用先は小さいボタン・
/// ピル・タブバーとホーム上部バーだけに絞る。映像全体や広い
/// パネルに掛けると動く映像の屈折計算が常時走って重くなるため
/// 使わない。
/// 常時アニメーションも付けない（interactiveの押下反応のみ）。
/// Xcode 26 SDK未満でビルドされた場合はコンパイル時に外れ、
/// 従来の半透明黒で表示される（旧iOSでも同じフォールバック）。
/// 設定「デザイン」で既存デザインに切り替えると、iOS 26でも
/// 全て従来の半透明黒＋従来型タブバーに戻る。切り替えを即時
/// 反映するため、設定値はYTLiteAppの@AppStorageからEnvironmentで
/// 全体へ配る（ViewModifier内の@AppStorage監視だけでは、設定画面
/// 側で変えても既存ビューのモディファイアが再評価されず、
/// ガラスのまま戻らないことがあった）。
private struct YTLiquidGlassKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    var ytLiquidGlass: Bool {
        get { self[YTLiquidGlassKey.self] }
        set { self[YTLiquidGlassKey.self] = newValue }
    }
}

/// Liquid Glassの透明感設定（Settings.liquidGlassTransparencyKey
/// の値）。デザイン設定と同じくYTLiteAppの@AppStorageから
/// Environmentで配り、設定画面で変えたら即時反映させる
private struct YTLiquidGlassTransparencyKey: EnvironmentKey {
    static let defaultValue = "standard"
}

extension EnvironmentValues {
    var ytLiquidGlassTransparency: String {
        get { self[YTLiquidGlassTransparencyKey.self] }
        set { self[YTLiquidGlassTransparencyKey.self] = newValue }
    }
}

/// 公式風タブバー（自前浮遊カプセル）の占有高さ。
/// スクロール末尾がバーの後ろに隠れないよう、各画面が
/// 末尾余白へ足す。通常／既存デザインでは0
private struct YTCustomTabBarBottomInsetKey: EnvironmentKey {
    static let defaultValue: CGFloat = 0
}

extension EnvironmentValues {
    var ytCustomTabBarBottomInset: CGFloat {
        get { self[YTCustomTabBarBottomInsetKey.self] }
        set { self[YTCustomTabBarBottomInsetKey.self] = newValue }
    }
}

#if compiler(>=6.2)
/// 透明感設定からガラス素材を作る。未知の値は従来の
/// regular＋黒0.3 tintに戻す
@available(iOS 26.0, *)
private func ytGlass(transparency: String,
                     dark: Bool = true,
                     interactive: Bool = false,
                     officialTabBar: Bool = false,
                     officialTabBarTintOpacity: Double =
                         YTExperimentDefaults.officialTabDarkTint)
    -> Glass {
    // 公式風タブバーだけは提示画像に寄せてclearガラス＋
    // tintにし、後ろのサムネイルの色と粒を透かしつつ
    // 明るい背景でも白アイコンが埋もれないようしっかり
    // トーンダウンする（乗算ブレンドの重ねはバーが
    // 真っ白になったため使わない）。tint濃さは設定→
    // その他→実験で変えられる（初期値ダーク黒0.70／
    // ライト白0.30）
    if officialTabBar {
        let glass = Glass.clear.tint(
            dark ? Color.black.opacity(
                       officialTabBarTintOpacity)
                 : Color.white.opacity(
                       officialTabBarTintOpacity))
        return interactive ? glass.interactive() : glass
    }
    let glass: Glass
    switch transparency {
    case "black015":
        glass = .regular.tint(.black.opacity(0.15))
    case "black01":
        glass = .regular.tint(.black.opacity(0.1))
    case "none":
        glass = .regular
    case "clear":
        glass = .clear
    default:
        glass = .regular.tint(.black.opacity(0.3))
    }
    return interactive ? glass.interactive() : glass
}
#endif

/// デザイン設定がLiquid Glassでも、実際にシステムガラスが
/// 出るのはiOS 26以降（かつXcode 26 SDKでビルドした場合）
/// だけ。iOS 18〜25でLiquid Glass ONのままシート背景を
/// システム任せにすると、従来の半透明素材のままになり
/// 既存デザインの不透明背景に戻らないため、シート背景の
/// 判定は必ずこの有効判定を通す。他ファイルでシート中身の
/// 背景を切り替える場合も、ytLiquidGlass単体ではなく
/// この判定（またはytSheetInnerBackground）を使うこと
func ytEffectiveLiquidGlass(_ liquidGlass: Bool) -> Bool {
    #if compiler(>=6.2)
    if liquidGlass, #available(iOS 26.0, *) { return true }
    #endif
    return false
}

/// 一瞬で終わる読み込みでスピナーがちらつかないよう、
/// 表示を少し遅らせる。遅延内に読み込みが終われば
/// 何も出ないまま中身に替わる
struct YTDelayedProgressView: View {
    var delay: Duration = .milliseconds(350)
    @State private var shown = false
    var body: some View {
        Group {
            if shown {
                ProgressView().tint(YTColor.primaryText)
                    .transition(.opacity)
            } else {
                Color.clear.frame(width: 20, height: 20)
            }
        }
        .task {
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.15)) {
                shown = true
            }
        }
    }
}

/// ホーム／Music上部バー用のすりガラス背景。既存デザインの
/// タブバー（RootViewのclassicTabBar、通常表示時）と
/// 同じ素材・同じ被せ濃さにする。clearガラス＋薄い
/// 被せでは透明すぎてすりガラスに見えなかったため戻した。
/// デザインによらず同じ質感。被せ色は全画面共通で背景色
/// （Musicだけ黒被せだと他より暗く見えたため揃えた）
struct YTFrostedBackground: View {
    var overlay: Color = YTColor.background
    var overlayOpacity: Double = 0.65
    var body: some View {
        ZStack {
            Rectangle().fill(.ultraThinMaterial)
            overlay.opacity(overlayOpacity)
        }
        .animation(.easeInOut(duration: 0.6), value: overlayOpacity)
    }
}

/// 動画ページ側の自前スタック（RoutePage）の中かどうか。
/// 自前スタックではRoutePage自身がタイトルバー＋戻るボタンを
/// 持つため、各ページ側で戻るボタンを二重に出さないための印
private struct YTInCustomStackKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var ytInCustomStack: Bool {
        get { self[YTInCustomStackKey.self] }
        set { self[YTInCustomStackKey.self] = newValue }
    }
}
extension View {
    /// 円形ボタン用ガラス。fallbackは旧iOS／旧SDK／既存デザインでの背景色
    func ytFrostedCircle(interactive: Bool = true,
                         fallback: Color = Color.black.opacity(0.55))
        -> some View {
        modifier(YTGlassCircleModifier(interactive: interactive,
                                       fallback: fallback,
                                       frosted: true))
    }

    func ytFrostedCapsule(fallback: Color = Color.black.opacity(0.65))
        -> some View {
        modifier(YTGlassCapsuleModifier(fallback: fallback,
                                        frosted: true))
    }

    func ytFrostedRounded(_ radius: CGFloat,
                          fallback: Color = Color.black.opacity(0.65))
        -> some View {
        modifier(YTGlassRoundedModifier(radius: radius,
                                        fallback: fallback,
                                        frosted: true))
    }

    func ytFrostedCircleOnly(size: CGFloat = 36,
                             fallback: Color? = nil) -> some View {
        modifier(YTGlassCircleOnlyModifier(size: size,
                                           fallback: fallback,
                                           frosted: true))
    }

    /// ピル（カプセル）用ガラス。既存デザイン・旧iOSでは半透明黒
    /// カプセルになる（左下の時間表示など、明るい映像上でも
    /// 読めるよう背景が要る箇所用）。interactiveは押下・
    /// スライド時にガラスが反応する公式風タブバー用
    func ytGlassCapsule(fallback: Color = Color.black.opacity(0.65),
                        interactive: Bool = false,
                        officialTabBar: Bool = false,
                        officialTabBarTintOpacity: Double =
                            YTExperimentDefaults.officialTabDarkTint)
        -> some View {
        modifier(YTGlassCapsuleModifier(
            fallback: fallback, interactive: interactive,
            officialTabBar: officialTabBar,
            officialTabBarTintOpacity:
                officialTabBarTintOpacity))
    }

    /// 角丸矩形用ガラス（通知ピル・スクラブ表示など小さい面だけ）
    func ytGlassRounded(_ radius: CGFloat,
                        fallback: Color = Color.black.opacity(0.65))
        -> some View {
        modifier(YTGlassRoundedModifier(radius: radius,
                                        fallback: fallback))
    }

    /// シート背景。iOS 26ではシステムがシート自体をガラス化する
    /// ため、既存デザイン（およびiOS 26未満）では不透明背景を
    /// 敷いて戻す。有効なLiquid Glass時は透明にしてシステムの
    /// ガラスをそのまま見せる。横画面で中身393ptの両脇を
    /// タップしたら閉じる判定もここで付ける（中身側の
    /// ytSheetContentWidthはシート以外のオーバーレイにも
    /// 使われるため、dismiss判定はシート専用のこちらに置く）
    func ytSheetBackground() -> some View {
        modifier(YTSheetBackgroundModifier())
    }

    /// シートの中身自体の背景（List／Form／VStack等に敷く分）。
    /// 有効なLiquid Glass時は透明にしてシート全面のシステム
    /// ガラスに統一し、既存デザイン／iOS 26未満では従来通り
    /// 不透明にする。シート中身に直接
    /// .background(YTColor.background)を敷くと、横画面で
    /// 中央393ptだけ不透明・両脇ガラスの継ぎ目になるため、
    /// シート中身の背景はこれを使うこと。分岐は背景色の
    /// 値だけに寄せ、中身のidentityは変えない
    func ytSheetInnerBackground() -> some View {
        modifier(YTSheetInnerBackgroundModifier())
    }

    /// シートの中身の幅。横画面でも縦画面（393pt）と同じ幅で
    /// 中央に寄せる。シート自体の背景は全面のまま。
    /// なお中身の内側で敷かれた不透明背景はこの枠の内側
    /// （393pt）で止まるため、継ぎ目を消すには中身側の背景を
    /// ytSheetInnerBackgroundにする必要がある（外側の
    /// モディファイアからは内側の背景色を消せない）
    func ytSheetContentWidth() -> some View {
        frame(maxWidth: 393)
            .frame(maxWidth: .infinity)
    }

    /// pushされたページの戻るボタン統一。iOS 26のシステム戻る
    /// ボタンは既存デザインでもLiquid Glassのまま戻らず、
    /// スライドで閉じる時にガラスのモーフィングでガタつくため、
    /// 既存デザインではシステムボタンを隠して素のシェブロンに
    /// 替える（チャンネルページ・RoutePageと同じ形）。
    /// Liquid Glass時はシステムのガラスボタンのまま。
    /// forcePlain時はLiquid Glass時も素のシェブロンにする。
    /// 自前スタック（RoutePage）内ではRoutePage側のバーが
    /// あるため何もしない
    func ytLegacyBackButton(path: Binding<[Route]>,
                            forcePlain: Bool = false) -> some View {
        modifier(YTLegacyBackButtonModifier(path: path,
                                            forcePlain: forcePlain))
    }
}

private struct YTLegacyBackButtonModifier: ViewModifier {
    @Binding var path: [Route]
    var forcePlain: Bool = false
    @Environment(\.ytLiquidGlass) private var liquidGlass
    @Environment(\.ytInCustomStack) private var inCustomStack

    @ViewBuilder
    func body(content: Content) -> some View {
        if (forcePlain || !liquidGlass) && !inCustomStack {
            content
                .navigationBarBackButtonHidden(true)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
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
                    }
                    .ytToolbarGlass(false)
                }
                // 戻るボタンを隠すとスライドで閉じるジェスチャーも
                // 無効化されるため、UIKit側で再度有効にする
                .background(InteractivePopEnabler())
        } else {
            content
        }
    }
}

/// 戻るボタンを隠したページでも、左端スライドで閉じる
/// （インタラクティブpop）を効かせるための補助。
/// SwiftUIでnavigationBarBackButtonHidden(true)にすると
/// システムがジェスチャー自体を無効化するため、表示中だけ
/// デリゲートを差し替えて再度有効にする。スタックが1枚だけの
/// 時は開始させない（ルートで発火すると画面が固まるため）。
/// 動画ページ側の自前スタックではNavigationControllerが
/// 無いため何もしない
struct InteractivePopEnabler: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> EnablerViewController {
        EnablerViewController()
    }

    func updateUIViewController(_ controller: EnablerViewController,
                                context: Context) {
        controller.enableIfVisible()
    }

    final class EnablerViewController: UIViewController,
                                       UIGestureRecognizerDelegate {
        private var isVisible = false
        private weak var originalDelegate: AnyObject?
        // pop完了後はnavigationControllerがnilになるため保持しておく
        private weak var capturedNav: UINavigationController?

        /// 戻すべき元のdelegate。別のEnablerを掴んでいたら
        /// その先の元まで辿る（Enabler同士が重なると、
        /// 戻る時に下のページが上のEnablerを「元」として
        /// 覚えてしまい、破棄後にdelegateがnilになって
        /// 戻るジェスチャーが効かなくなるため）
        private var restoredDelegate:
            UIGestureRecognizerDelegate? {
            var candidate = originalDelegate
            while let enabler =
                    candidate as? EnablerViewController {
                guard enabler !== self else { return nil }
                candidate = enabler.originalDelegate
            }
            return candidate as? UIGestureRecognizerDelegate
        }

        private func restoreDelegate(
            in nav: UINavigationController?) {
            if let gesture = nav?
                .interactivePopGestureRecognizer,
               (gesture.delegate as AnyObject?) === self {
                gesture.delegate = restoredDelegate
            }
        }

        deinit {
            // viewDidDisappearを通らずに破棄された場合も、
            // 差し替えたdelegateを元へ戻す（delegateはweak
            // なので放置するとnilになり、元のdelegateが
            // 復活しないままになる）
            restoreDelegate(in: capturedNav)
        }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            isVisible = true
            enableIfVisible()
        }

        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            isVisible = false
            // 次のページ（システム戻るボタンのページ等）へ
            // 影響を持ち越さないよう元に戻す。スライドを
            // キャンセルした場合はviewDidDisappearが呼ばれず、
            // viewWillAppearで再度有効化される
            restoreDelegate(
                in: capturedNav ?? navigationController)
        }

        func enableIfVisible() {
            guard isVisible,
                  let nav = navigationController,
                  let gesture = nav
                      .interactivePopGestureRecognizer else { return }
            capturedNav = nav
            if (gesture.delegate as AnyObject?) !== self {
                // 現在のdelegateが別のEnablerなら、それ自体は
                // 「元」として覚えず、そのEnablerが覚えている
                // 本来のdelegateを引き継ぐ
                if let other = gesture.delegate
                    as? EnablerViewController {
                    originalDelegate =
                        other.restoredDelegate as AnyObject?
                } else {
                    originalDelegate =
                        gesture.delegate as AnyObject?
                }
                gesture.delegate = self
            }
            gesture.isEnabled = true
        }

        func gestureRecognizerShouldBegin(
            _ gestureRecognizer: UIGestureRecognizer) -> Bool {
            (navigationController?.viewControllers.count ?? 0) > 1
        }
    }
}

private struct YTGlassCircleOnlyModifier: ViewModifier {
    var size: CGFloat
    var fallback: Color?
    var frosted: Bool = false
    var enabled: Bool = true
    @Environment(\.ytLiquidGlass) private var liquidGlass
    @Environment(\.ytLiquidGlassTransparency)
    private var transparency
    @Environment(\.colorScheme) private var colorScheme

    @ViewBuilder
    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if enabled, liquidGlass, frosted {
            content.background {
                Circle().fill(.ultraThinMaterial)
                    .frame(width: size, height: size)
            }
        } else if enabled, liquidGlass, #available(iOS 26.0, *) {
            content.background {
                Color.clear
                    .frame(width: size, height: size)
                    .glassEffect(
                        ytGlass(transparency: transparency,
                                dark: colorScheme == .dark,
                                interactive: true),
                        in: Circle())
            }
        } else if enabled, let fallback {
            content.background {
                Circle()
                    .fill(fallback)
                    .frame(width: size, height: size)
            }
        } else {
            content
        }
        #else
        if enabled, let fallback {
            content.background {
                Circle()
                    .fill(fallback)
                    .frame(width: size, height: size)
            }
        } else {
            content
        }
        #endif
    }
}

private struct YTSheetInnerBackgroundModifier: ViewModifier {
    @Environment(\.ytLiquidGlass) private var liquidGlass

    func body(content: Content) -> some View {
        // if分岐で中身を包み替えるとデザイン切替時に
        // 中身のidentityが変わり、スクロール位置や@Stateが
        // 初期化されるため、モディファイアは常時付け
        // 背景色の値だけを切り替える
        content.background(
            ytEffectiveLiquidGlass(liquidGlass)
                ? Color.clear : YTColor.background)
    }
}

private struct YTSheetBackgroundModifier: ViewModifier {
    @Environment(\.ytLiquidGlass) private var liquidGlass
    @Environment(\.dismiss) private var dismiss
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    func body(content: Content) -> some View {
        // YTSheetInnerBackgroundModifierと同じ理由で、
        // if分岐ではなくpresentationBackgroundの値だけを
        // 切り替える（設定シート内でデザインを切り替えた
        // 瞬間にシート中身が作り直されて初期化されるのを防ぐ）。
        // 有効なLiquid Glass時（iOS 26以降）の透明は
        // システムのガラス背景をそのまま見せるための値で、
        // iOS 26未満では有効判定がfalseになり既存デザインと
        // 同じ不透明背景になる
        content
            .presentationBackground(
                ytEffectiveLiquidGlass(liquidGlass)
                    ? Color.clear : YTColor.background)
            // 横画面では中身が中央393ptに寄り、両脇は
            // 背景だけの死に領域になるため、両脇タップで
            // 閉じられるようにする。判定は393ptの外側だけに
            // 置き、中身の操作には被せない。縦画面では
            // （幅430pt等の機種でも）従来の挙動を変えないよう
            // 横画面（verticalSizeClassがcompact）の時だけ効かせ、
            // それ以外は両脇の幅が0になり何もしない。
            // シート中身の内側でytSheetBackgroundが付いている
            // 場合は枠自体が393ptのため両脇は生まれず、
            // 呼び出し側で付けた分だけが効く
            .overlay {
                GeometryReader { geometry in
                    let sideWidth = verticalSizeClass == .compact
                        ? max(0, (geometry.size.width - 393) / 2)
                        : 0
                    HStack(spacing: 0) {
                        sideTapArea(width: sideWidth)
                        Spacer(minLength: 0)
                            .frame(width: min(
                                geometry.size.width, 393))
                        sideTapArea(width: sideWidth)
                    }
                }
                .accessibilityHidden(true)
            }
    }

    private func sideTapArea(width: CGFloat) -> some View {
        Color.clear
            .frame(width: width)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .onTapGesture { dismiss() }
    }
}

private struct YTGlassCircleModifier: ViewModifier {
    var interactive: Bool
    var fallback: Color
    var frosted: Bool = false
    @Environment(\.ytLiquidGlass) private var liquidGlass
    @Environment(\.ytLiquidGlassTransparency)
    private var transparency
    @Environment(\.colorScheme) private var colorScheme

    @ViewBuilder
    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if liquidGlass, frosted {
            content.background(.ultraThinMaterial)
                .clipShape(Circle())
        } else if liquidGlass, #available(iOS 26.0, *) {
            content.glassEffect(
                ytGlass(transparency: transparency,
                        dark: colorScheme == .dark,
                        interactive: interactive),
                in: Circle())
        } else {
            content.background(fallback).clipShape(Circle())
        }
        #else
        content.background(fallback).clipShape(Circle())
        #endif
    }
}

private struct YTGlassCapsuleModifier: ViewModifier {
    var fallback: Color
    var frosted: Bool = false
    var interactive: Bool = false
    var officialTabBar: Bool = false
    var officialTabBarTintOpacity: Double =
        YTExperimentDefaults.officialTabDarkTint
    @Environment(\.ytLiquidGlass) private var liquidGlass
    @Environment(\.ytLiquidGlassTransparency)
    private var transparency
    @Environment(\.colorScheme) private var colorScheme

    @ViewBuilder
    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if liquidGlass, frosted {
            content.background(.ultraThinMaterial)
                .clipShape(Capsule())
        } else if liquidGlass, #available(iOS 26.0, *) {
            content.glassEffect(
                ytGlass(transparency: transparency,
                        dark: colorScheme == .dark,
                        interactive: interactive,
                        officialTabBar: officialTabBar,
                        officialTabBarTintOpacity:
                            officialTabBarTintOpacity),
                in: Capsule())
        } else {
            content.background(fallback).clipShape(Capsule())
        }
        #else
        content.background(fallback).clipShape(Capsule())
        #endif
    }
}

private struct YTGlassRoundedModifier: ViewModifier {
    var radius: CGFloat
    var fallback: Color
    var frosted: Bool = false
    @Environment(\.ytLiquidGlass) private var liquidGlass
    @Environment(\.ytLiquidGlassTransparency)
    private var transparency
    @Environment(\.colorScheme) private var colorScheme

    @ViewBuilder
    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if liquidGlass, frosted {
            content.background(.ultraThinMaterial)
                .cornerRadius(radius)
        } else if liquidGlass, #available(iOS 26.0, *) {
            content.glassEffect(
                ytGlass(transparency: transparency,
                        dark: colorScheme == .dark),
                in: RoundedRectangle(cornerRadius: radius))
        } else {
            content.background(fallback).cornerRadius(radius)
        }
        #else
        content.background(fallback).cornerRadius(radius)
        #endif
    }
}

/// タブバーの見た目。Liquid Glass時はiOS 26で不透明背景を敷かず、
/// システムのLiquid Glassタブバー（浮遊カプセル）に任せる
/// （公式現行方式。自前描画より軽い）。旧iOSでは従来通り不透明に
/// して、映像が透けて茶色っぽくなるのを防ぐ。
/// iOS 26で既存デザインの時は、toolbarBackgroundを不透明にしても
/// 浮遊カプセルの形自体はシステム側で決まって戻らないため、
/// システムタブバーを隠してRootViewの自前従来型タブバーに替える。
struct YTTabBarStyle: ViewModifier {
    var liquidGlass: Bool

    func body(content: Content) -> some View {
        // 分岐で修飾子の有無を変えるとタブ内コンテンツの型が
        // 変わり、デザイン切替で画面が作り直されてUITabへの
        // 結び付け直し（共有クラッシュ）の元になるため、
        // 修飾子は常時付け、値だけを切り替える
        content
            .toolbarBackground(YTColor.background, for: .tabBar)
            .toolbarBackground(isLiquidGlass ? .hidden : .visible,
                               for: .tabBar)
    }

    private var isLiquidGlass: Bool {
        #if compiler(>=6.2)
        if liquidGlass, #available(iOS 26.0, *) { return true }
        #endif
        return false
    }
}

extension ToolbarContent {
    /// iOS 26はツールバー項目に共有ガラス背景が自動で付く。
    /// 既存デザインではそれを隠して従来の素のボタンに戻す。
    @ToolbarContentBuilder
    func ytToolbarGlass(_ liquidGlass: Bool) -> some ToolbarContent {
        #if compiler(>=6.2)
        if !liquidGlass, #available(iOS 26.0, *) {
            self.sharedBackgroundVisibility(.hidden)
        } else {
            self
        }
        #else
        self
        #endif
    }
}

/// 既存デザイン（iOS 26）でシステムタブバーを隠す。各タブの
/// ルートビューに付ける必要がある（TabView自体への指定は効かない）。
struct YTHideSystemTabBar: ViewModifier {
    var hidden: Bool

    func body(content: Content) -> some View {
        // YTTabBarStyleと同じ理由で、修飾子の有無ではなく
        // 値だけを切り替える（タブ内コンテンツの型を保つ）
        content.toolbar(hidden ? .hidden : .visible, for: .tabBar)
    }
}

/// 円形アバター（読み込み中はグレー円）
/// ライブ中と分かったチャンネルIDの共有記録。公式同様、
/// 赤縁は動画単位ではなくチャンネル単位で付けるため、
/// どこかでライブ中と分かったら他画面のカードにも反映する
final class LiveChannelStore: ObservableObject {
    static let shared = LiveChannelStore()
    @Published private(set) var liveChannelIDs: Set<String> = []
    /// チャンネルID→ライブ配信の動画（赤縁タップで開く用）
    private(set) var liveVideos: [String: VideoItem] = [:]
    /// 最後にライブ中と確認した時刻。終了を確認できない
    /// まま残った分（配信終了後に見に行かなかった等）が
    /// 赤縁を出し続けないよう、古い分は失効させる。
    /// ライブ中はカード表示・全確認のたびに再確認される
    private var markedAt: [String: Date] = [:]
    private static let expiry: TimeInterval = 2 * 60 * 60
    private static let capacity = 200

    func markLive(_ channelID: String,
                  video: VideoItem? = nil) {
        guard !channelID.isEmpty else { return }
        pruneExpired()
        markedAt[channelID] = Date()
        if let video { liveVideos[channelID] = video }
        if !liveChannelIDs.contains(channelID) {
            liveChannelIDs.insert(channelID)
        }
        // 上限を超えたら古い確認順に落とす
        while liveChannelIDs.count > Self.capacity,
              let oldest = markedAt.min(
                  by: { $0.value < $1.value })?.key {
            markNotLive(oldest)
        }
    }

    func markNotLive(_ channelID: String) {
        liveChannelIDs.remove(channelID)
        liveVideos.removeValue(forKey: channelID)
        markedAt.removeValue(forKey: channelID)
    }

    /// 失効した分を落とす。markLiveのたびに確認する
    /// （件数は上限200のため走査は軽い）
    private func pruneExpired() {
        let cutoff = Date().addingTimeInterval(-Self.expiry)
        for (channelID, at) in markedAt where at < cutoff {
            liveChannelIDs.remove(channelID)
            liveVideos.removeValue(forKey: channelID)
            markedAt.removeValue(forKey: channelID)
        }
    }
}

struct AvatarView: View {
    let url: URL?
    var size: CGFloat = 36
    var initial: String? = nil
    /// ライブ中は公式同様、アイコンの少し外側に赤い縁を付ける
    var isLive: Bool = false
    /// チャンネル単位のライブ判定用（分かっている場合）
    var channelID: String = ""

    private var maxPixelSize: Int { size > 64 ? 256 : 128 }

    var body: some View {
        // 画像がキャッシュ済みなら頭文字自体を描かない。
        // 以前は画像の下に敷いたままだったため、選択時の
        // 再描画・押下時の半透明化・挿入トランジションの
        // どれかで画像の不透明度が一瞬下がると、頭文字が
        // 透けて一瞬見えていた（plainボタン＋フェード無効化
        // だけでは直らなかった）。描かなければ透けようがない
        let hasCachedImage = url.map {
            ImageCache.shared.cached(
                $0, maxPixelSize: maxPixelSize,
                allowSmaller: true,
                cropsBlackBars: false) != nil
        } ?? false
        ZStack {
            Circle().fill(Color(white: 0.25))
            if !hasCachedImage, let initial, !initial.isEmpty {
                Text(String(initial.prefix(1)))
                    .font(.system(size: size * 0.42, weight: .bold))
                    .foregroundColor(.white)
            }
            CachedImage(url: url, maxPixelSize: maxPixelSize,
                        fadesIn: false, cropsBlackBars: false)
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        // レイアウトをずらさないよう、縁は枠の外側へ重ねるだけにする。
        // ライブ判定の購読はこの重ね表示だけに閉じ込め、
        // アバター本体が再評価されないようにする
        .overlay {
            LiveAvatarOverlay(isLive: isLive,
                              channelID: channelID, size: size)
        }
    }
}

/// コラボ動画の重なったアイコン（公式同様、左から
/// 少しずつずらして重ねる）。1件以下なら通常表示
struct AvatarStackView: View {
    let urls: [URL]
    /// 1件以下の時に使う通常アバター（解決済みURL等）
    var fallbackURL: URL? = nil
    var size: CGFloat = 36
    var initial: String? = nil
    var isLive: Bool = false
    var channelID: String = ""

    var body: some View {
        if urls.count <= 1 {
            AvatarView(url: urls.first ?? fallbackURL,
                       size: size,
                       initial: initial, isLive: isLive,
                       channelID: channelID)
        } else {
            HStack(spacing: -size * 0.38) {
                ForEach(Array(urls.prefix(5).enumerated()),
                        id: \.offset) { index, url in
                    AvatarView(url: url, size: size,
                               isLive: isLive && index == 0,
                               channelID: index == 0
                                   ? channelID : "")
                        .overlay {
                            Circle().stroke(
                                YTColor.background,
                                lineWidth: 2)
                        }
                        .zIndex(Double(urls.count - index))
                }
            }
        }
    }
}

/// 赤縁＋「ライブ」バッジ。購読は1アバター1つまで。
/// isLiveが確定している分・channelIDが無い分は購読しない
/// （ライブ状態が変わるたびに全アバターの重ね表示が
/// 再評価されるのを減らす）
private struct LiveAvatarOverlay: View {
    var isLive: Bool
    var channelID: String
    var size: CGFloat

    var body: some View {
        if isLive {
            LiveAvatarMark(size: size)
        } else if !channelID.isEmpty {
            LiveAvatarObservedMark(channelID: channelID,
                                   size: size)
        }
    }
}

private struct LiveAvatarObservedMark: View {
    var channelID: String
    var size: CGFloat
    @ObservedObject private var liveStore = LiveChannelStore.shared
    var body: some View {
        if liveStore.liveChannelIDs.contains(channelID) {
            LiveAvatarMark(size: size)
        }
    }
}

private struct LiveAvatarMark: View {
    var size: CGFloat
    var body: some View {
        ZStack {
            Circle()
                .stroke(Color.red, lineWidth: max(2, size * 0.055))
                .frame(width: size + 6, height: size + 6)
            VStack(spacing: 0) {
                Spacer(minLength: 0)
                Text(verbatim: L("ライブ"))
                    .font(.system(size: max(9, size * 0.3),
                                  weight: .bold))
                    .foregroundColor(.white)
                    .lineLimit(1)
                    .fixedSize()
                    .padding(.horizontal, 3)
                    .background(Color.red)
                    .cornerRadius(2)
                    .offset(y: size * 0.08)
            }
            .frame(width: size, height: size)
        }
    }
}

/// 押下時にラベルを半透明にしないボタンスタイル。
/// 既定／plainでも環境によって押下時に不透明度が下がり、
/// アバター画像の下のプレースホルダが透けて見えるため、
/// アバター行ではこれを使う
struct YTNoDimButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
    }
}

/// チャンネル登録ボタン（公式の白ピル / 登録済みはグレー＋ベル）
struct SubscribeButton: View {
    var isSubscribed: Bool
    var isBusy: Bool = false
    var fullWidth: Bool = false
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if isSubscribed {
                    Image(systemName: "bell")
                        .font(.footnote)
                }
                Text(isSubscribed ? L("登録済み") : L("チャンネル登録"))
                    .font(.footnote.bold())
                if isSubscribed {
                    Image(systemName: "chevron.down")
                        .font(.caption2)
                }
            }
            .foregroundColor(isSubscribed ? YTColor.primaryText : YTColor.background)
            .frame(maxWidth: fullWidth ? .infinity : nil)
            .padding(.horizontal, 14)
            .padding(.vertical, fullWidth ? 10 : 8)
            .background(isSubscribed ? YTColor.surface : YTColor.primaryText)
            .cornerRadius(20)
            .opacity(isBusy ? 0.5 : 1)
        }
        .buttonStyle(.plain)
        .disabled(isBusy)
    }
}


/// モード切替フェードの進行度（0→1）。ヘッダー行は
/// フェードさせず、中身だけに適用するため環境で渡す
private struct YTModeSwitchFadePhaseKey: EnvironmentKey {
    static let defaultValue: CGFloat = 1
}

extension EnvironmentValues {
    var ytModeSwitchFadePhase: CGFloat {
        get { self[YTModeSwitchFadePhaseKey.self] }
        set { self[YTModeSwitchFadePhaseKey.self] = newValue }
    }
}

private struct YTModeSwitchContentFade: ViewModifier {
    @Environment(\.ytModeSwitchFadePhase) private var phase
    func body(content: Content) -> some View {
        content
            .opacity(phase)
            .animation(.easeOut(duration: 0.35), value: phase)
    }
}

extension View {
    func ytModeSwitchContentFade() -> some View {
        modifier(YTModeSwitchContentFade())
    }
}
