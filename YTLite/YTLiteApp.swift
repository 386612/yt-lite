import SwiftUI
import AVFoundation

@main
struct YTLiteApp: App {
    init() {
        // 画像等のHTTPキャッシュを拡大（既定は小さく再取得が多い）。
        // ディスク256MBはサムネイル約20KB換算で1万枚超分。
        URLCache.shared = URLCache(memoryCapacity: 32 * 1024 * 1024,
                                   diskCapacity: 256 * 1024 * 1024)
        // バックグラウンド再生用。Info.plist の UIBackgroundModes=audio と対。
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
    }

    @AppStorage(Settings.themeModeKey) private var themeMode = "dark"

    var body: some Scene {
        WindowGroup {
            RootView()
                .preferredColorScheme(themeMode == "light" ? .light
                                      : themeMode == "system" ? nil : .dark)
        }
    }
}
