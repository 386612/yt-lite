import SwiftUI
import AVFoundation

@main
struct YTLiteApp: App {
    init() {
        // 廃止したCookieログインの保存値を掃除
        Settings.purgeLegacyCookies()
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

    var body: some Scene {
        WindowGroup {
            RootView()
                .task { PoTokenGenerator.shared.warmUp() }
                .preferredColorScheme(themeMode == "light" ? .light
                                      : themeMode == "system" ? nil : .dark)
        }
    }
}
