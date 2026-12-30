import AppIntents
import Network
import SwiftUI
import UIKit
import WidgetKit

/// Music再生ウィジェット（小・中・大・ロック画面）。
/// 表示は本体がApp Groupへ書いたスナップショット
/// （MusicWidgetState）とアートワークファイルを読むだけ。
/// 操作ボタンはAudioPlaybackIntentで本体プロセス側に
/// 実行されるため、アプリを開かずに再生操作できる。
/// App Groupが署名時に剥がされた環境では状態を読めず
/// プレースホルダ表示になる（操作だけ効く場合がある）。

struct MusicWidgetEntry: TimelineEntry {
    let date: Date
    let state: MusicWidgetState
    let artwork: UIImage?
    var config = MusicWidgetConfig()
    /// ウィジェット1／2のどちらか（設定・一覧フラグ用）
    var slot = 1
    /// 一覧に出すプレイリスト（解決済み・小2/中3/大6件）
    var playlists: [MusicWidgetPlaylist] = []
    /// プレイリストID→アートワーク（小・中・大の時だけ読む。
    /// 表示のたびにファイルを読まないよう入口で済ませる）
    var playlistArtwork: [String: UIImage] = [:]
    /// オフライン（圏外またはオフラインモード）か
    var isOffline = false
}

struct MusicWidgetProvider: AppIntentTimelineProvider {
    typealias Intent = MusicWidgetConfigurationIntent
    typealias Entry = MusicWidgetEntry

    var slot = 1

    func placeholder(in context: Context) -> MusicWidgetEntry {
        MusicWidgetEntry(
            date: Date(),
            state: MusicWidgetState(
                hasTrack: true, title: "曲名",
                artist: "アーティスト", isPlaying: true,
                duration: 240, elapsed: 60,
                updatedAt: Date(), artworkFileName: nil),
            artwork: nil, slot: slot,
            playlists: MusicWidgetStore.resolvedPlaylists(
                selectedIDs: []))
    }

    func snapshot(
        for configuration: MusicWidgetConfigurationIntent,
        in context: Context
    ) async -> MusicWidgetEntry {
        await currentEntry(configuration: configuration,
                           family: context.family)
    }

    func timeline(
        for configuration: MusicWidgetConfigurationIntent,
        in context: Context
    ) async -> Timeline<MusicWidgetEntry> {
        let entry = await currentEntry(
            configuration: configuration,
            family: context.family)
        // 状態変化は本体がreloadAllTimelinesで知らせる。
        // 念のため再生中は曲終わり頃、停止中は1時間後に
        // 取り直す（進捗バー自体はtimerIntervalで進む）。
        // オフライン表示の切替もこの再取得に乗る
        var refresh = Date().addingTimeInterval(3600)
        if entry.state.hasTrack, entry.state.isPlaying,
           entry.state.duration > 0 {
            let remaining = entry.state.duration
                - entry.state.estimatedElapsed(at: entry.date)
            // 曲終わり＋失効判定（30秒）の後に取り直す。
            // 次曲が始まれば本体の更新が先に来るため、
            // この再取得が効くのはタスクキル時だけ
            refresh = entry.date.addingTimeInterval(
                max(30, remaining + 35))
        }
        return Timeline(entries: [entry],
                        policy: .after(refresh))
    }

    private func currentEntry(
        configuration: MusicWidgetConfigurationIntent,
        family: WidgetFamily
    ) async -> MusicWidgetEntry {
        var state = MusicWidgetStore.load()
            ?? MusicWidgetState()
        // 再生中表示のまま曲長を大きく過ぎていたら失効と
        // みなして一覧へ戻す。タスクキルされると状態を
        // 消す側がいないため。次曲の解決待ちやバッファ
        // 停止で一時的に過ぎる分は30秒の猶予で吸収する
        if state.hasTrack, state.isPlaying,
           state.duration > 0,
           state.elapsed
               + Date().timeIntervalSince(state.updatedAt)
               > state.duration + 30 {
            state = MusicWidgetState(updatedAt: Date())
        }
        var artwork: UIImage?
        if let name = state.artworkFileName,
           let container = MusicWidgetStore.containerURL {
            let url = container.appendingPathComponent(name)
            if let data = try? Data(contentsOf: url) {
                artwork = UIImage(data: data)
            }
        }
        let limit: Int
        switch family {
        case .systemMedium: limit = 3
        case .systemLarge: limit = 6
        default: limit = 2
        }
        let playlists = MusicWidgetStore.resolvedPlaylists(
            selectedIDs: configuration.playlists?
                .map { $0.id } ?? [],
            limit: limit)
        var playlistArtwork: [String: UIImage] = [:]
        if family == .systemSmall || family == .systemMedium
            || family == .systemLarge {
            for playlist in playlists {
                guard let fileName = playlist.artworkFileName,
                      let url = MusicWidgetStore
                          .playlistArtworkURL(
                              fileName: fileName),
                      let image = UIImage(
                          contentsOfFile: url.path)
                else { continue }
                playlistArtwork[playlist.id] = image
            }
        }
        return MusicWidgetEntry(
            date: Date(), state: state, artwork: artwork,
            config: MusicWidgetStore.loadConfig(slot: slot),
            slot: slot, playlists: playlists,
            playlistArtwork: playlistArtwork,
            isOffline: await Self.isOfflineNow())
    }

    /// オフラインかどうか。オフラインモード設定は
    /// 本体がApp Groupへ公開した値を読み、圏外は
    /// NWPathMonitorで一回だけ確認する（ウィジェットは
    /// 常駐しないため、接続変化そのものでは起こされない。
    /// 切替は次回タイムライン生成か本体の更新に乗る）
    private static func isOfflineNow() async -> Bool {
        if MusicWidgetStore.loadOfflineMode() {
            return true
        }
        let monitor = NWPathMonitor()
        return await withCheckedContinuation { continuation in
            let box = OfflineCheckBox(
                monitor: monitor, continuation: continuation)
            monitor.pathUpdateHandler = { path in
                box.resume(path.status == .unsatisfied)
            }
            monitor.start(
                queue: DispatchQueue.global(qos: .utility))
            // 最初の通知が来ない環境でも表示を止めない
            DispatchQueue.global(qos: .utility)
                .asyncAfter(deadline: .now() + 1) {
                    box.resume(false)
                }
        }
    }
}

/// NWPathMonitorの一回確認用。最初の通知か
/// タイムアウトのどちらか早い方で一度だけ再開する
private final class OfflineCheckBox: @unchecked Sendable {
    private let lock = NSLock()
    private var resumed = false
    private let monitor: NWPathMonitor
    private let continuation: CheckedContinuation<Bool, Never>

    init(monitor: NWPathMonitor,
         continuation: CheckedContinuation<Bool, Never>) {
        self.monitor = monitor
        self.continuation = continuation
    }

    func resume(_ value: Bool) {
        lock.lock()
        let shouldResume = !resumed
        resumed = true
        lock.unlock()
        if shouldResume {
            monitor.cancel()
            continuation.resume(returning: value)
        }
    }
}

struct MusicWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: MusicWidgetEntry

    private var state: MusicWidgetState { entry.state }
    private var config: MusicWidgetConfig { entry.config }

    var body: some View {
        content
            .widgetURL(URL(string: "ytlite://music"))
            .containerBackground(for: .widget) {
                background
            }
    }

    @ViewBuilder
    private var content: some View {
        switch family {
        case .systemSmall:
            smallView
        case .systemMedium:
            mediumView
        case .systemLarge:
            largeView
        case .accessoryRectangular:
            rectangularView
        case .accessoryCircular:
            circularView
        case .accessoryInline:
            inlineView
        default:
            mediumView
        }
    }

    // 枠をウィジェット寸法に固定して切り抜く。固定しないと
    // scaledToFillのはみ出し量がアートワークの縦横比で変わり、
    // 曲切替の遷移アニメーションで背景が伸びて見える。
    // 枠が一定なら遷移はフェードだけになる。
    private var sizeKey: String {
        switch family {
        case .systemSmall: return "small"
        case .systemLarge: return "large"
        default: return "medium"
        }
    }

    private var background: some View {
        GeometryReader { geo in
            ZStack {
                if family == .accessoryCircular
                    || family == .accessoryInline
                    || family == .accessoryRectangular {
                    Color.clear
                } else if config.blurredBackground(
                    sizeKey: sizeKey), let artwork = entry.artwork {
                    Image(uiImage: artwork)
                        .resizable()
                        .scaledToFill()
                        .frame(width: geo.size.width,
                               height: geo.size.height)
                        .overlay(Color.black.opacity(
                            config.backgroundDimOpacity(
                                sizeKey: sizeKey)))
                } else {
                    LinearGradient(
                        colors: [Color(red: 0.98, green: 0.18,
                                       blue: 0.34),
                                 Color(red: 0.49, green: 0.23,
                                       blue: 1.0)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing)
                }
            }
            .frame(width: geo.size.width,
                   height: geo.size.height)
            .clipped()
        }
    }

    // MARK: サイズ別

    /// 曲が無い時と一覧フラグが立っている時は
    /// プレイリスト一覧画面になる。再生中画面には
    /// 右上に一覧ボタンを重ねる（配置カスタムとは別枠）
    private var showsList: Bool {
        !state.hasTrack || config.showsPlaylistList
    }

    private var listButton: some View {
        Button(intent: MusicWidgetShowListIntent(
            slot: entry.slot, show: true)) {
            Image(systemName: "list.bullet")
                .font(.system(size: 12, weight: .semibold))
                .frame(width: 28, height: 28)
                .background(
                    Color.white.opacity(0.2),
                    in: Circle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white)
    }

    @ViewBuilder
    private var smallView: some View {
        if showsList {
            playlistListView
        } else {
            gridView(sizeKey: "small", artworkSize: 40,
                     artworkCorner: 8, titleSize: 14,
                     artistSize: 12, controlSize: 24)
                .overlay(alignment: .topTrailing) {
                    listButton
                }
        }
    }

    // MARK: プレイリスト一覧（小・中・大）

    @ViewBuilder
    /// 中でプレイリスト1件の時だけ、左に大きな
    /// アイコン、右列にヘッダー・名前・曲数・ピルを
    /// 置くレイアウトにする
    private var isMediumSingle: Bool {
        family == .systemMedium && entry.playlists.count == 1
    }

    @ViewBuilder
    private var playlistListView: some View {
        if isMediumSingle, let playlist = entry.playlists.first {
            mediumSingleView(playlist)
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity,
                       maxHeight: .infinity,
                       alignment: .topLeading)
        } else {
            playlistListBody
        }
    }

    private var playlistListBody: some View {
        VStack(alignment: .leading,
               spacing: family == .systemLarge ? 6 : 8) {
            listHeader(symbolOnly: false)
            if entry.playlists.count == 1,
               let playlist = entry.playlists.first {
                singlePlaylistView(playlist)
            } else if family == .systemMedium {
                // 中は縦が狭いため3件を横並びタイルにする
                HStack(alignment: .top, spacing: 8) {
                    ForEach(entry.playlists) { playlist in
                        playlistTile(playlist)
                    }
                }
                Spacer(minLength: 0)
            } else {
                ForEach(entry.playlists) { playlist in
                    playlistRow(playlist)
                }
                Spacer(minLength: 0)
            }
        }
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, maxHeight: .infinity,
               alignment: .topLeading)
    }

    /// 一覧上部。再生中は曲名バー、そうでなければ
    /// 「プレイリスト」ヘッダー。どちらも高さ22で、
    /// 切り替えで下の位置がずれない
    @ViewBuilder
    private func listHeader(
        symbolOnly: Bool,
        showsTitle: Bool = true) -> some View {
        if state.hasTrack {
            nowPlayingBar(symbolOnly: symbolOnly)
        } else {
            HStack(spacing: 4) {
                if showsTitle {
                    Text("プレイリスト")
                        .font(.system(size: 11,
                                      weight: .bold))
                        .opacity(0.9)
                }
                Spacer()
                if entry.isOffline {
                    offlineBadge(symbolOnly: symbolOnly)
                }
            }
            .frame(height: 22)
        }
    }

    /// 一覧画面から再生中画面へ戻るバー
    /// （再生は止めない）
    private func nowPlayingBar(symbolOnly: Bool) -> some View {
        Button(intent: MusicWidgetShowListIntent(
            slot: entry.slot, show: false)) {
            HStack(spacing: 5) {
                Image(systemName: state.isPlaying
                      ? "waveform" : "pause.fill")
                    .font(.system(size: 10, weight: .semibold))
                Text(state.title)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
                Spacer(minLength: 0)
                if entry.isOffline {
                    offlineBadge(symbolOnly: symbolOnly)
                }
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .bold))
                    .opacity(0.7)
            }
            .padding(.horizontal, 8)
            .frame(height: 22)
            .background(Color.black.opacity(0.28),
                        in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    /// オフライン表示。小と中1件（右列が狭い）は
    /// アイコンだけ
    private func offlineBadge(symbolOnly: Bool) -> some View {
        HStack(spacing: 2) {
            Image(systemName: "wifi.slash")
                .font(.system(size: 9, weight: .semibold))
            if family != .systemSmall && !symbolOnly {
                Text("オフライン")
                    .font(.system(size: 9,
                                  weight: .semibold))
            }
        }
        .opacity(0.85)
    }

    /// 曲数表示。キャッシュ済み曲数はダウンロード済み
    /// アイコン＋曲数で短く出す。オンライン時は
    /// 総曲数＋キャッシュ済み、オフライン時は
    /// キャッシュ済み曲数だけにする
    private func countLabel(
        _ playlist: MusicWidgetPlaylist) -> Text {
        let icon = Image(systemName: "arrow.down.circle")
        if entry.isOffline {
            return Text(
                "\(icon)\(playlist.cachedCount)曲")
        }
        if let countText = playlist.countText,
           !countText.isEmpty {
            // "38本の動画"のような表記は数字だけ拾って
            // "38曲"に短縮する（タイルで見切れるため）
            let digits = countText.prefix(
                while: { $0.isNumber || $0 == "," })
            let total = digits.isEmpty
                ? countText : "\(digits)曲"
            return Text(
                "\(total) · \(icon)\(playlist.cachedCount)曲")
        }
        return Text("\(icon)\(playlist.cachedCount)曲")
    }

    /// オフラインでキャッシュが無い行は薄くする
    /// （押しても再生できないことが先に分かるように）
    private func rowOpacity(
        _ playlist: MusicWidgetPlaylist) -> Double {
        entry.isOffline && playlist.cachedCount == 0
            ? 0.45 : 1
    }

    /// プレイリストのアートワーク。本体がキャッシュ済み曲の
    /// 保存済み画像（無ければサムネイル）を共有コンテナへ
    /// 置いた分を読む。無い時はアイコン表示
    private func playlistIcon(
        _ playlist: MusicWidgetPlaylist,
        size: CGFloat,
        cornerRadius: CGFloat? = nil) -> some View {
        let radius = cornerRadius ?? size * 0.28
        Group {
            if let image = entry.playlistArtwork[playlist.id] {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .clipShape(RoundedRectangle(
                        cornerRadius: radius,
                        style: .continuous))
            } else {
                RoundedRectangle(cornerRadius: radius,
                                 style: .continuous)
                    .fill(Color.white.opacity(0.22))
                    .frame(width: size, height: size)
                    .overlay {
                        Image(systemName: playlist.iconName)
                            .font(.system(size: size * 0.48))
                    }
            }
        }
    }

    /// 2件表示の1行。行タップで通常再生、
    /// 右の丸ボタンでシャッフル再生
    private func playlistRow(
        _ playlist: MusicWidgetPlaylist) -> some View {
        // 行全体の通常再生ボタンは下に敷き、内容は
        // その上に重ねる。ボタンのラベル内にSpacerや
        // maxWidthを入れてもボタン自体が中身の最小
        // サイズで決まってしまい、タイトルが潰れるため
        ZStack {
            Button(intent: MusicWidgetPlayPlaylistIntent(
                playlistID: playlist.id, shuffle: false,
                slot: entry.slot)) {
                Color.clear
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            HStack(spacing: family == .systemSmall ? 5 : 8) {
                playlistIcon(
                    playlist,
                    size: family == .systemLarge
                        ? 32
                        : (family == .systemSmall
                            ? 22
                            : (state.hasTrack ? 26 : 30)))
                    .allowsHitTesting(false)
                VStack(alignment: .leading, spacing: 1) {
                    Text(playlist.title)
                        .font(.system(
                            size: family == .systemLarge
                                ? 14
                                : (family == .systemSmall
                                    ? 11 : 13),
                            weight: .bold))
                        .lineLimit(1)
                        .frame(maxWidth: .infinity,
                               alignment: .leading)
                    countLabel(playlist)
                        .font(.system(
                            size: family == .systemLarge
                                ? 11
                                : (family == .systemSmall
                                    ? 9 : 10)))
                        .opacity(0.75)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity,
                               alignment: .leading)
                }
                .frame(maxWidth: .infinity,
                       alignment: .leading)
                .allowsHitTesting(false)
                Button(intent: MusicWidgetPlayPlaylistIntent(
                    playlistID: playlist.id, shuffle: true,
                    slot: entry.slot)) {
                    Image(systemName: "shuffle")
                        .font(.system(
                            size: family == .systemSmall
                                ? 12 : 14,
                            weight: .semibold))
                        .foregroundStyle(
                            Color(red: 0.78, green: 0.12,
                                  blue: 0.3))
                        .frame(
                            width: family == .systemSmall
                                ? 26 : 32,
                            height: family == .systemSmall
                                ? 26 : 32)
                        .background(Color.white, in: Circle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal,
                     family == .systemSmall ? 6 : 9)
            .padding(.vertical,
                     family == .systemLarge
                         ? 4 : (state.hasTrack ? 5 : 7))
        }
        .background(
            Color.black.opacity(0.28),
            in: RoundedRectangle(cornerRadius: 14,
                                 style: .continuous))
        .opacity(rowOpacity(playlist))
    }

    /// 中サイズの横並びタイル。タイル全体タップで
    /// 通常再生、右上の丸ボタンでシャッフル再生。
    /// 行と同じく全体ボタンを下に敷いて内容を重ねる
    /// （アイコンや余白のタップでアプリが開かないよう）
    private func playlistTile(
        _ playlist: MusicWidgetPlaylist) -> some View {
        ZStack {
            Button(intent: MusicWidgetPlayPlaylistIntent(
                playlistID: playlist.id, shuffle: false,
                slot: entry.slot)) {
                Color.clear
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .top) {
                    playlistIcon(playlist, size: 34)
                        .allowsHitTesting(false)
                    Spacer(minLength: 0)
                    Button(intent: MusicWidgetPlayPlaylistIntent(
                        playlistID: playlist.id, shuffle: true,
                        slot: entry.slot)) {
                        Image(systemName: "shuffle")
                            .font(.system(
                                size: 12, weight: .semibold))
                            .foregroundStyle(
                                Color(red: 0.78, green: 0.12,
                                      blue: 0.3))
                            .frame(width: 28, height: 28)
                            .background(
                                Color.white, in: Circle())
                    }
                    .buttonStyle(.plain)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(playlist.title)
                        .font(.system(
                            size: 12, weight: .bold))
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity,
                               alignment: .leading)
                    countLabel(playlist)
                        .font(.system(size: 9))
                        .opacity(0.75)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity,
                       alignment: .leading)
                .allowsHitTesting(false)
            }
            .padding(8)
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(
            Color.black.opacity(0.28),
            in: RoundedRectangle(cornerRadius: 14,
                                 style: .continuous))
        .opacity(rowOpacity(playlist))
    }

    /// 1件だけ選ばれている時は大きく表示し、
    /// 下に「再生」「シャッフル」のピルボタンを置く
    /// 中1件：左に再生中画面と同じ104ptアイコン、
    /// 右列にヘッダー／
    /// 再生中バー・名前・曲数・再生／シャッフルピル。
    /// 右列が狭いためオフライン表示は記号だけ
    private func mediumSingleView(
        _ playlist: MusicWidgetPlaylist) -> some View {
        HStack(spacing: 12) {
            playlistIcon(playlist, size: 104,
                         cornerRadius: 12)
                .opacity(rowOpacity(playlist))
            VStack(alignment: .leading, spacing: 0) {
                // 再生中バーは右列の中にあるが、
                // オフライン0曲の薄表示には含めない
                // （戻れることが分かるように）
                listHeader(symbolOnly: true,
                           showsTitle: false)
                Group {
                    Text(playlist.title)
                        .font(.system(size: 15,
                                      weight: .bold))
                        .lineLimit(2)
                        .padding(.top, 4)
                    countLabel(playlist)
                        .font(.system(size: 11))
                        .opacity(0.78)
                        .lineLimit(1)
                        .padding(.top, 2)
                    Spacer(minLength: 4)
                    singlePills(playlist)
                }
                .opacity(rowOpacity(playlist))
            }
        }
    }

    private func singlePlaylistView(
        _ playlist: MusicWidgetPlaylist) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if state.hasTrack {
                // 再生中バーと同居する分、横並びで詰める
                HStack(spacing: 9) {
                    playlistIcon(
                        playlist,
                        size: family == .systemLarge ? 52
                            : family == .systemMedium ? 44
                            : 36)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(playlist.title)
                            .font(.system(
                                size: 15, weight: .bold))
                            .lineLimit(2)
                        countLabel(playlist)
                            .font(.system(size: 11))
                            .opacity(0.78)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
            } else {
                playlistIcon(
                    playlist,
                    size: family == .systemLarge ? 76
                        : family == .systemMedium ? 52
                        : 44)
                Text(playlist.title)
                    .font(.system(size: 16, weight: .bold))
                    .lineLimit(2)
                    .padding(.top, 8)
                countLabel(playlist)
                    .font(.system(size: 11))
                    .opacity(0.78)
                    .lineLimit(1)
                    .padding(.top, 2)
            }
            Spacer(minLength: 4)
            singlePills(playlist)
        }
        .opacity(rowOpacity(playlist))
    }

    /// 1件表示の再生／シャッフルピル
    private func singlePills(
        _ playlist: MusicWidgetPlaylist) -> some View {
        HStack(spacing: 8) {
            Button(intent: MusicWidgetPlayPlaylistIntent(
                playlistID: playlist.id, shuffle: false,
                slot: entry.slot)) {
                HStack(spacing: 4) {
                    Image(systemName: "play.fill")
                        .font(.system(size: 10))
                    Text("再生")
                        .font(.system(
                            size: family == .systemSmall
                                ? 11 : 13,
                            weight: .bold))
                        .lineLimit(1)
                        .fixedSize(
                            horizontal: true,
                            vertical: false)
                }
                .frame(maxWidth: .infinity)
                .frame(height: 34)
                .background(Color.white.opacity(0.22),
                            in: Capsule())
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            Button(intent: MusicWidgetPlayPlaylistIntent(
                playlistID: playlist.id, shuffle: true,
                slot: entry.slot)) {
                HStack(spacing: 4) {
                    Image(systemName: "shuffle")
                        .font(.system(
                            size: 10, weight: .semibold))
                    Text("シャッフル")
                        .font(.system(
                            size: family == .systemSmall
                                ? 11 : 13,
                            weight: .bold))
                        .lineLimit(1)
                        .fixedSize(
                            horizontal: true,
                            vertical: false)
                }
                .foregroundStyle(
                    Color(red: 0.78, green: 0.12,
                          blue: 0.3))
                .frame(maxWidth: .infinity)
                .frame(height: 34)
                .background(Color.white, in: Capsule())
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
        }

    }

    @ViewBuilder
    private var mediumView: some View {
        if showsList {
            playlistListView
        } else {
            gridView(sizeKey: "medium", artworkSize: 104,
                     artworkCorner: 12, titleSize: 16,
                     artistSize: 13, controlSize: 28)
                .overlay(alignment: .topTrailing) {
                    listButton
                }
        }
    }

    @ViewBuilder
    private var largeView: some View {
        if showsList {
            playlistListView
        } else {
            gridView(sizeKey: "large", artworkSize: 168,
                     artworkCorner: 16, titleSize: 19,
                     artistSize: 15, controlSize: 34)
                .overlay(alignment: .topTrailing) {
                    listButton
                }
        }
    }

    /// 部品を設定の区切り枠（5列×9行）へ置く。
    /// 枠の中心を基準に、部品がはみ出さない範囲へ寄せる
    private func gridView(sizeKey: String,
                          artworkSize: CGFloat,
                          artworkCorner: CGFloat,
                          titleSize: CGFloat,
                          artistSize: CGFloat,
                          controlSize: CGFloat) -> some View {
        GeometryReader { geo in
            ZStack {
                ForEach(MusicWidgetPart.allCases,
                        id: \.rawValue) { part in
                    if config.isVisible(
                        part: part, sizeKey: sizeKey) {
                        partView(part, sizeKey: sizeKey,
                                 artworkSize: artworkSize,
                                 artworkCorner: artworkCorner,
                                 titleSize: titleSize,
                                 artistSize: artistSize,
                                 controlSize: controlSize,
                                 width: geo.size.width)
                            .position(
                                anchor(part: part,
                                       sizeKey: sizeKey,
                                       geoSize: geo.size,
                                       artworkSize: artworkSize,
                                       titleSize: titleSize,
                                       artistSize: artistSize,
                                       controlSize: controlSize))
                    }
                }
            }
            .frame(width: geo.size.width,
                   height: geo.size.height)
        }
        .foregroundStyle(.white)
    }

    @ViewBuilder
    private func partView(_ part: MusicWidgetPart,
                          sizeKey: String,
                          artworkSize: CGFloat,
                          artworkCorner: CGFloat,
                          titleSize: CGFloat,
                          artistSize: CGFloat,
                          controlSize: CGFloat,
                          width: CGFloat) -> some View {
        switch part {
        case .artwork:
            artworkView(size: artworkSize,
                        corner: artworkCorner)
        case .title:
            titleText(size: titleSize)
                .frame(width: textWidth(sizeKey: sizeKey,
                                        width: width),
                       alignment: .leading)
        case .artist:
            artistText(size: artistSize)
                .frame(width: textWidth(sizeKey: sizeKey,
                                        width: width),
                       alignment: .leading)
        case .previous:
            previousButton(size: controlSize * 0.8)
        case .playPause:
            toggleButton(size: controlSize)
        case .next:
            nextButton(size: controlSize * 0.8)
        case .progress:
            progressView(sizeKey: sizeKey)
                .frame(width: progressWidth(sizeKey: sizeKey,
                                            width: width),
                       height: sizeKey == "small" ? 12 : 24)
        }
    }

    private func textWidth(sizeKey: String,
                           width: CGFloat) -> CGFloat {
        switch sizeKey {
        case "small": return width
        case "large": return min(width * 0.78, 240)
        default: return width * 0.58
        }
    }

    /// 進捗バーの幅。中はアートワークに被らない
    /// よう右列（曲名と同じ幅）に収める
    private func progressWidth(sizeKey: String,
                               width: CGFloat) -> CGFloat {
        sizeKey == "medium"
            ? textWidth(sizeKey: sizeKey, width: width)
            : max(0, width - 16)
    }

    /// 部品の概算サイズ。枠中心への配置で
    /// はみ出しを抑えるために使う
    private func partSize(_ part: MusicWidgetPart,
                          sizeKey: String,
                          geoSize: CGSize,
                          artworkSize: CGFloat,
                          titleSize: CGFloat,
                          artistSize: CGFloat,
                          controlSize: CGFloat) -> CGSize {
        switch part {
        case .artwork:
            return CGSize(width: artworkSize,
                          height: artworkSize)
        case .title:
            return CGSize(
                width: textWidth(sizeKey: sizeKey,
                                 width: geoSize.width),
                height: titleSize * 2.6)
        case .artist:
            return CGSize(
                width: textWidth(sizeKey: sizeKey,
                                 width: geoSize.width),
                height: artistSize * 1.5)
        case .previous, .playPause, .next:
            return CGSize(width: controlSize,
                          height: controlSize)
        case .progress:
            return CGSize(
                width: progressWidth(sizeKey: sizeKey,
                                     width: geoSize.width),
                height: sizeKey == "small" ? 12 : 24)
        }
    }

    private func anchor(part: MusicWidgetPart,
                        sizeKey: String,
                        geoSize: CGSize,
                        artworkSize: CGFloat,
                        titleSize: CGFloat,
                        artistSize: CGFloat,
                        controlSize: CGFloat) -> CGPoint {
        let cell = config.placement(part: part,
                                    sizeKey: sizeKey)
        let column = cell % MusicWidgetConfig.gridColumns
        let row = cell / MusicWidgetConfig.gridColumns
        let size = partSize(part, sizeKey: sizeKey,
                            geoSize: geoSize,
                            artworkSize: artworkSize,
                            titleSize: titleSize,
                            artistSize: artistSize,
                            controlSize: controlSize)
        var x = geoSize.width
            * (CGFloat(column) + 0.5)
            / CGFloat(MusicWidgetConfig.gridColumns)
        var y = geoSize.height
            * (CGFloat(row) + 0.5)
            / CGFloat(MusicWidgetConfig.gridRows)
        if size.width < geoSize.width {
            x = min(max(x, size.width / 2),
                    geoSize.width - size.width / 2)
        } else {
            x = geoSize.width / 2
        }
        if size.height < geoSize.height {
            y = min(max(y, size.height / 2),
                    geoSize.height - size.height / 2)
        } else {
            y = geoSize.height / 2
        }
        let off = config.offset(part: part, sizeKey: sizeKey)
        return CGPoint(x: x + off.x, y: y + off.y)
    }

    private var rectangularView: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                if config.showTitle { titleText(size: 14) }
                if config.showArtist { artistText(size: 12) }
            }
            Spacer(minLength: 0)
            if config.showPrevious {
                previousButton(size: 20)
            }
            if config.showPlayPause {
                toggleButton(size: 24)
            }
            if config.showNext {
                nextButton(size: 20)
            }
        }
    }

    private var circularView: some View {
        ZStack {
            AccessoryWidgetBackground()
            if config.showPlayPause {
                toggleButton(size: 26)
            }
        }
    }

    private var inlineView: some View {
        Text(state.hasTrack
             ? "\(state.title) — \(state.artist)"
             : "YTLite Music")
            .lineLimit(1)
    }

    // MARK: 部品

    @ViewBuilder
    private func artworkView(size: CGFloat,
                             corner: CGFloat) -> some View {
        if let artwork = entry.artwork {
            Image(uiImage: artwork)
                .resizable()
                .scaledToFill()
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(
                    cornerRadius: corner, style: .continuous))
        } else {
            RoundedRectangle(cornerRadius: corner,
                             style: .continuous)
                .fill(Color.white.opacity(0.22))
                .frame(width: size, height: size)
                .overlay {
                    Image(systemName: "music.note")
                        .font(.system(size: size * 0.4))
                        .foregroundStyle(.white)
                }
        }
    }

    private func titleText(size: CGFloat) -> some View {
        Text(state.hasTrack ? state.title
             : "再生中の曲はありません")
            .font(.system(size: size, weight: .bold))
            .lineLimit(2)
    }

    private func artistText(size: CGFloat) -> some View {
        Text(state.hasTrack ? state.artist : "YTLite Music")
            .font(.system(size: size))
            .opacity(0.75)
            .lineLimit(1)
    }

    @ViewBuilder
    private func progressView(sizeKey: String) -> some View {
        if state.hasTrack, state.duration > 0 {
            let elapsed = state.estimatedElapsed(at: entry.date)
            VStack(spacing: 2) {
            if state.isPlaying, elapsed < state.duration {
                // 再生中はシステムが進めてくれる表示にする
                ProgressView(
                    timerInterval: entry.date.addingTimeInterval(
                        -elapsed)
                        ... entry.date.addingTimeInterval(
                            state.duration - elapsed),
                    countsDown: false)
                    .progressViewStyle(.linear)
                    .tint(.white)
                    .labelsHidden()
            } else {
                ProgressView(
                    value: min(elapsed, state.duration),
                    total: state.duration)
                    .progressViewStyle(.linear)
                    .tint(.white)
            }
            // 小は時刻まで出すと操作ボタンと重なる
            // ため、バーだけにする
            if sizeKey != "small" {
                HStack {
                    // 経過時間もバーと同じくシステムに
                    // 進めてもらう（静的Textだと次の
                    // タイムライン更新まで止まって見える）
                    if state.isPlaying,
                       elapsed < state.duration {
                        Text(
                            timerInterval:
                                entry.date.addingTimeInterval(
                                    -elapsed)
                                ... entry.date.addingTimeInterval(
                                    state.duration - elapsed),
                            countsDown: false,
                            showsHours: false)
                    } else {
                        Text(timeText(elapsed))
                    }
                    Spacer()
                    Text(timeText(state.duration))
                }
                .font(.system(size: 11))
                .opacity(0.75)
            }
            }
        }
    }

    private func timeText(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        return "\(total / 60):"
            + String(format: "%02d", total % 60)
    }

    private func previousButton(size: CGFloat) -> some View {
        Button(intent: MusicWidgetPreviousIntent()) {
            Image(systemName: "backward.fill")
                .font(.system(size: size))
        }
        .buttonStyle(.plain)
    }

    private func toggleButton(size: CGFloat) -> some View {
        Button(intent: MusicWidgetToggleIntent()) {
            Image(systemName: state.isPlaying
                  ? "pause.fill" : "play.fill")
                .font(.system(size: size))
        }
        .buttonStyle(.plain)
    }

    private func nextButton(size: CGFloat) -> some View {
        Button(intent: MusicWidgetNextIntent()) {
            Image(systemName: "forward.fill")
                .font(.system(size: size))
        }
        .buttonStyle(.plain)
    }
}

struct MusicWidget: Widget {
    var slot = 1
    var kind: String {
        slot == 1 ? "YTLiteMusicWidget" : "YTLiteMusicWidget2"
    }

    var body: some WidgetConfiguration {
        AppIntentConfiguration(
            kind: kind,
            intent: MusicWidgetConfigurationIntent.self,
            provider: MusicWidgetProvider(slot: slot)) {
            entry in
            MusicWidgetView(entry: entry)
        }
        .configurationDisplayName(slot == 1 ? "Music 1" : "Music 2")
        .description("再生中の曲を表示し、再生／一時停止・前後の曲へ操作できます。小ではプレイリスト一覧から再生もできます。")
        .supportedFamilies([
            .systemSmall, .systemMedium, .systemLarge,
            .accessoryRectangular, .accessoryCircular,
            .accessoryInline,
        ])
    }
}

@main
struct YTLiteWidgetBundle: WidgetBundle {
    var body: some Widget {
        MusicWidget(slot: 1)
        MusicWidget(slot: 2)
    }
}
