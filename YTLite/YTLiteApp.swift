import SwiftUI
import AVFoundation

@main
struct YTLiteApp: App {
    init() {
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
