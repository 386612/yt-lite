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
}

struct MusicWidgetProvider: TimelineProvider {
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
                                artwork: artwork)
    }
}

struct MusicWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: MusicWidgetEntry

    private var state: MusicWidgetState { entry.state }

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
                } else if let artwork = entry.artwork {
                    Image(uiImage: artwork)
                        .resizable()
                        .scaledToFill()
                        .frame(width: geo.size.width,
                               height: geo.size.height)
                        .overlay(Color.black.opacity(0.45))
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
        VStack(alignment: .leading, spacing: 6) {
            artworkView(size: 44, corner: 8)
            titleText(size: 14)
            artistText(size: 12)
            Spacer(minLength: 0)
            HStack {
                Spacer()
                toggleButton(size: 30)
            }
        }
        .foregroundStyle(.white)
    }

    private var mediumView: some View {
        HStack(spacing: 14) {
            artworkView(size: 104, corner: 12)
            VStack(alignment: .leading, spacing: 4) {
                titleText(size: 16)
                artistText(size: 13)
                Spacer(minLength: 0)
                transportButtons(size: 28)
            }
            Spacer(minLength: 0)
        }
        .foregroundStyle(.white)
    }

    private var largeView: some View {
        VStack(alignment: .leading, spacing: 10) {
            artworkView(size: 168, corner: 16)
                .frame(maxWidth: .infinity)
            titleText(size: 19)
            artistText(size: 15)
            progressView
            transportButtons(size: 34)
                .frame(maxWidth: .infinity)
        }
        .foregroundStyle(.white)
    }

    private var rectangularView: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                titleText(size: 14)
                artistText(size: 12)
            }
            Spacer(minLength: 0)
            toggleButton(size: 24)
            nextButton(size: 20)
        }
    }

    private var circularView: some View {
        ZStack {
            AccessoryWidgetBackground()
            toggleButton(size: 26)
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
    private var progressView: some View {
        if state.hasTrack, state.duration > 0 {
            let elapsed = state.estimatedElapsed(at: entry.date)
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
            HStack {
                Text(timeText(elapsed))
                Spacer()
                Text(timeText(state.duration))
            }
            .font(.system(size: 11))
            .opacity(0.75)
        }
    }

    private func timeText(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        return "\(total / 60):"
            + String(format: "%02d", total % 60)
    }

    private func transportButtons(size: CGFloat) -> some View {
        HStack(spacing: 26) {
            Button(intent: MusicWidgetPreviousIntent()) {
                Image(systemName: "backward.fill")
                    .font(.system(size: size * 0.8))
            }
            .buttonStyle(.plain)
            toggleButton(size: size)
            nextButton(size: size * 0.8)
        }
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
    let kind = "YTLiteMusicWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind,
                            provider: MusicWidgetProvider()) {
            entry in
            MusicWidgetView(entry: entry)
        }
        .configurationDisplayName("Music")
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
        MusicWidget()
    }
}
