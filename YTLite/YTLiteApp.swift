import SwiftUI
import AVFoundation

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
        // 画像等のHTTPキャッシュを拡大（既定は小さく再取得が多い）。
        // ディスク256MBはサムネイル約20KB換算で1万枚超分。
        URLCache.shared = URLCache(memoryCapacity: 32 * 1024 * 1024,
                                   diskCapacity: 256 * 1024 * 1024)
        // バックグラウンド再生用。Info.plist の UIBackgroundModes=audio と対。
        // 有効化（setActive）は再生開始時まで遅らせる。起動時に有効化すると
        // 他アプリで再生中の音楽を止めてしまうため。
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
    }

    @AppStorage(Settings.themeModeKey) private var themeMode = "dark"
    @AppStorage(Settings.liquidGlassKey) private var liquidGlass = true
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(\.ytLiquidGlass, liquidGlass)
                .task {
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
