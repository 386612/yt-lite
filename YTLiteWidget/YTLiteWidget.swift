import AppIntents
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
}

struct MusicWidgetProvider: TimelineProvider {
    var slot = 1
    func placeholder(in context: Context) -> MusicWidgetEntry {
        MusicWidgetEntry(
            date: Date(),
            state: MusicWidgetState(
                hasTrack: true, title: "曲名",
                artist: "アーティスト", isPlaying: true,
                duration: 240, elapsed: 60,
                updatedAt: Date(), artworkFileName: nil),
            artwork: nil)
    }

    func getSnapshot(in context: Context,
                     completion: @escaping (MusicWidgetEntry) -> Void) {
        completion(currentEntry())
    }

    func getTimeline(in context: Context,
                     completion: @escaping (Timeline<MusicWidgetEntry>) -> Void) {
        let entry = currentEntry()
        // 状態変化は本体がreloadAllTimelinesで知らせる。
        // 念のため再生中は曲終わり頃、停止中は1時間後に
        // 取り直す（進捗バー自体はtimerIntervalで進む）
        var refresh = Date().addingTimeInterval(3600)
        if entry.state.hasTrack, entry.state.isPlaying,
           entry.state.duration > 0 {
            let remaining = entry.state.duration
                - entry.state.estimatedElapsed(at: entry.date)
            refresh = entry.date.addingTimeInterval(
                max(30, remaining + 5))
        }
        completion(Timeline(entries: [entry],
                            policy: .after(refresh)))
    }

    private func currentEntry() -> MusicWidgetEntry {
        let state = MusicWidgetStore.load()
            ?? MusicWidgetState()
        var artwork: UIImage?
        if let name = state.artworkFileName,
           let container = MusicWidgetStore.containerURL {
            let url = container.appendingPathComponent(name)
            if let data = try? Data(contentsOf: url) {
                artwork = UIImage(data: data)
            }
        }
        return MusicWidgetEntry(date: Date(), state: state,
                                artwork: artwork,
                                config: MusicWidgetStore.loadConfig(slot: slot))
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
    private var background: some View {
        GeometryReader { geo in
            ZStack {
                if family == .accessoryCircular
                    || family == .accessoryInline
                    || family == .accessoryRectangular {
                    Color.clear
                } else if config.blurredBackground, let artwork = entry.artwork {
                    Image(uiImage: artwork)
                        .resizable()
                        .scaledToFill()
                        .frame(width: geo.size.width,
                               height: geo.size.height)
                        .overlay(Color.black.opacity(
                            config.backgroundDimOpacity))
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

    private var smallView: some View {
        gridView(sizeKey: "small", artworkSize: 40,
                 artworkCorner: 8, titleSize: 14,
                 artistSize: 12, controlSize: 24)
    }

    private var mediumView: some View {
        gridView(sizeKey: "medium", artworkSize: 104,
                 artworkCorner: 12, titleSize: 16,
                 artistSize: 13, controlSize: 28)
    }

    private var largeView: some View {
        gridView(sizeKey: "large", artworkSize: 168,
                 artworkCorner: 16, titleSize: 19,
                 artistSize: 15, controlSize: 34)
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
                    if isVisible(part) {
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

    private func isVisible(_ part: MusicWidgetPart) -> Bool {
        switch part {
        case .artwork: return config.showArtwork
        case .title: return config.showTitle
        case .artist: return config.showArtist
        case .previous: return config.showPrevious
        case .playPause: return config.showPlayPause
        case .next: return config.showNext
        case .progress: return config.showProgress
        }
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
                    Text(timeText(elapsed))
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
        StaticConfiguration(kind: kind,
                            provider: MusicWidgetProvider(slot: slot)) {
            entry in
            MusicWidgetView(entry: entry)
        }
        .configurationDisplayName(slot == 1 ? "Music 1" : "Music 2")
        .description("再生中の曲を表示し、再生／一時停止・前後の曲へ操作できます。")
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
