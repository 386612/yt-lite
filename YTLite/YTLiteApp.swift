import SwiftUI
import Darwin
import AVFoundation
import CoreMedia
import VideoToolbox

/// VP9／AV1の補助デコーダ登録とHWデコード対応の確認。
/// VTRegisterSupplementalVideoDecoderIfAvailableは
/// iOS 26.2以降で追加された関数で、登録しないと
/// 補助デコーダを使えない（未登録の間は
/// VTIsHardwareDecodeSupportedも非対応と答える）。
/// CIのSDKが26.2未満でもビルドできるよう、直接呼ばず
/// dlsymで引く。シンボルが無いOS（26.2未満）では
/// 何もしない。凌の端末はiPhone 16／iOS 27.3なので
/// 登録経路に入る想定だが、実際にHWデコードになるか・
/// AVPlayerのVP9再生に効くかは実機未確認。
enum VideoDecoderSupport {
    // kCMVideoCodecType_VP9 / _AV1。定数自体のSDK世代に
    // 依存しないようFourCCを直接書く
    private static let vp9Codec: CMVideoCodecType = 0x7670_3039 // 'vp09'
    private static let av1Codec: CMVideoCodecType = 0x6176_3031 // 'av01'

    private static var registered = false

    /// 起動時に1回だけ呼ぶ。再生（AVPlayer／VideoToolbox）が
    /// デコーダを選ぶ前に登録しておく必要があるため、
    /// Appのinitから呼ぶ
    static func registerSupplementalDecoders() {
        guard !registered else { return }
        registered = true
        // RTLD_DEFAULT（-2）でプロセス全体から引く。
        // VideoToolboxをimportしてVTIsHardwareDecodeSupportedを
        // 使っているため、フレームワーク自体は読み込まれている
        guard let symbol = dlsym(
            UnsafeMutableRawPointer(bitPattern: -2),
            "VTRegisterSupplementalVideoDecoderIfAvailable")
        else { return }
        typealias Register = @convention(c) (CMVideoCodecType) -> Void
        let register = unsafeBitCast(symbol, to: Register.self)
        register(vp9Codec)
        register(av1Codec)
    }

    // 登録後に確認した結果を保持する（統計表示や候補選択の
    // たびに問い合わせ直さない。対応可否は起動中に
    // 変わらない）。AV1側は統計表示だけでなく、非対応
    // 端末でAV1合成候補を外す判定にも使う
    static let vp9HardwareSupported: Bool = {
        registerSupplementalDecoders()
        return VTIsHardwareDecodeSupported(vp9Codec)
    }()
    static let av1HardwareSupported: Bool = {
        registerSupplementalDecoders()
        return VTIsHardwareDecodeSupported(av1Codec)
    }()
}

/// 対応向きを動的に切り替えるためのAppDelegate。
/// 通常時は縦のみ、横全画面中だけ横のみにすることで、
/// 回転ロック中でも公式同様にインターフェース自体が回転する。
/// Info.plist側は縦・横両方を許可しておく必要がある。
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        OrientationController.mask
    }
}

@main
struct YTLiteApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    init() {
        // VP9／AV1の補助デコーダを、再生が始まる前に登録する
        VideoDecoderSupport.registerSupplementalDecoders()
        // 画像等のHTTPキャッシュ。デコード済み画像はImageCache側で
        // 持つため、こちらは二重保持を避けて控えめにする
        // （メモリ16MB／ディスク128MB）。
        URLCache.shared = URLCache(memoryCapacity: 16 * 1024 * 1024,
                                   diskCapacity: 128 * 1024 * 1024)
        // Cookie自動処理をしない共有セッションを用意し、
        // 旧共有CookieストレージのYouTube/Google系Cookieを
        // 最初の取得より前に消す（ゲストとアカウントの
        // 結び付け防止。手動Cookieは消さない）
        AppNetwork.prepare()
        // バックグラウンド再生用。Info.plist の UIBackgroundModes=audio と対。
        // 有効化（setActive）は再生開始時まで遅らせる。起動時に有効化すると
        // 他アプリで再生中の音楽を止めてしまうため。
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
    }

    @AppStorage(Settings.themeModeKey) private var themeMode = "dark"
    @AppStorage(Settings.liquidGlassKey) private var liquidGlass = true
    @AppStorage(Settings.officialLiquidGlassKey)
    private var officialLiquidGlass = false
    @AppStorage(Settings.liquidGlassTransparencyKey)
    private var liquidGlassTransparency = "standard"
    @AppStorage(Settings.appLanguageKey) private var appLanguage = "ja"
    @Environment(\.scenePhase) private var scenePhase

    /// 公式風タブバー（自前浮遊カプセル）の占有高さ。
    /// safeAreaInsetはTabView内へ伝わらないため、各スクロール
    /// 画面の末尾余白用にEnvironmentで配る。旧iOSでは自前
    /// バーにならないため0
    private var customTabBarBottomInset: CGFloat {
        #if compiler(>=6.2)
        if liquidGlass, officialLiquidGlass,
           #available(iOS 26.0, *) {
            return 54
        }
        #endif
        return 0
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(\.ytLiquidGlass, liquidGlass)
                .environment(\.ytOfficialLiquidGlass,
                             liquidGlass && officialLiquidGlass)
                .environment(\.ytCustomTabBarBottomInset,
                             customTabBarBottomInset)
                .environment(\.ytLiquidGlassTransparency,
                             liquidGlassTransparency)
                // 表示言語に合わせて日付・数値書式も切り替える。
                // UI文字列自体はL10n辞書で切り替わる
                .environment(\.locale,
                             Locale(identifier: appLanguage == "en"
                                    ? "en_US" : "ja_JP"))
                .task {
                    // Siriのパラメータ付きフレーズ
                    // （「YTLiteで◯◯を再生」）用に、
                    // プレイリスト名の候補をシステムへ渡す
                    SiriShortcutUpdater.refresh()
                    // 初回再生のマニフェスト取得を速くするため事前接続
                    StreamProxyLoader.preconnect()
                    // PO Tokenのウォームアップ（隠しWebView＋BotGuard初期化）は
                    // 起動時には行わない。初回再生時のmintで初期化される
                    // （起動直後のメモリ/CPUを減らすため）
                }
                .preferredColorScheme(themeMode == "light" ? .light
                                      : themeMode == "system" ? nil : .dark)
                .onChange(of: scenePhase) { _, phase in
                    // 接続は放置すると切れるため、前面復帰のたびに
                    // 事前接続し直して初回タップの解決・マニフェスト
                    // 取得からDNS+TLSを外す
                    if phase == .active {
                        StreamProxyLoader.preconnect()
                    }
                }
        }
    }
}
