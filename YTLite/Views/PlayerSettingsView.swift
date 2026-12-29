import SwiftUI
import Darwin
import Combine
import AVFoundation
import AVKit
import UIKit
import UniformTypeIdentifiers
import WebKit


/// 縦画面の歯車メニュー（画面端まで広がるボトムパネル）。
/// iOS 26の部分シートは浮遊形で端が空くため使わない。
/// 暗幕タップ／つまみの下ドラッグで閉じる。
struct PlayerSettingsBottomPanel: View {
    @ObservedObject var controller: PlayerController
    var danmakuEnabled: Binding<Bool>? = nil
    var onClose: () -> Void
    @State private var dragOffset: CGFloat = 0
    @State private var appeared = false

    // 暗幕はフェードのみ、パネルだけ下からスライドする。
    // fullScreenCoverの既定遷移だと暗幕ごと伸びて見えるため、
    // 表示側で遷移アニメーションを切ってここで動かす
    private func closeAnimated() {
        withAnimation(.easeIn(duration: 0.22)) { appeared = false }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.24) {
            onClose()
        }
    }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .bottom) {
                Color.black.opacity(appeared ? 0.35 : 0)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture { closeAnimated() }
                VStack(spacing: 0) {
                    Capsule()
                        .fill(Color.secondary.opacity(0.5))
                        .frame(width: 36, height: 5)
                        .padding(.top, 8)
                        .padding(.bottom, 2)
                        .frame(maxWidth: .infinity)
                        .contentShape(Rectangle())
                        .gesture(
                            // グローバル座標で測る：ローカル座標だと
                            // パネル自体が指に付いて下がる分だけ
                            // 移動量が減ってパネルが戻り、戻った分
                            // 移動量が増えてまた下がる、を繰り返して
                            // ガクガク振動していた
                            DragGesture(coordinateSpace: .global)
                                .onChanged { value in
                                    dragOffset = max(
                                        value.translation.height, 0)
                                }
                                .onEnded { value in
                                    if value.translation.height > 80 {
                                        closeAnimated()
                                    } else {
                                        withAnimation(.spring(
                                            response: 0.3,
                                            dampingFraction: 0.85)) {
                                            dragOffset = 0
                                        }
                                    }
                                }
                        )
                    PlayerSettingsSheet(controller: controller,
                                        danmakuEnabled: danmakuEnabled,
                                        onClose: closeAnimated)
                }
                .frame(height: min(geo.size.height * 0.68, 600))
                .frame(maxWidth: .infinity)
                // 内容はホームインジケーターを避け、背景は下端まで
                .padding(.bottom, geo.safeAreaInsets.bottom)
                .background(YTColor.background)
                .clipShape(UnevenRoundedRectangle(
                    topLeadingRadius: 16, topTrailingRadius: 16))
                .offset(y: appeared
                        ? dragOffset
                        : min(geo.size.height * 0.68, 600)
                            + geo.safeAreaInsets.bottom)
            }
            .ignoresSafeArea(edges: .bottom)
        }
        .onAppear {
            withAnimation(.spring(response: 0.38,
                                  dampingFraction: 0.9)) {
                appeared = true
            }
        }
    }
}

/// プレーヤー設定シート（公式のボトムシート方式）
struct PlayerSettingsSheet: View {
    @ObservedObject var controller: PlayerController
    var danmakuEnabled: Binding<Bool>? = nil
    /// 横全画面の右側パネルでは、再読み込みを左へ移し、
    /// 右端に閉じるボタンを置く（縦画面は従来通り）
    var showsCloseButton = false
    /// シートではなくパネルとして埋め込む時の閉じ方（nilならdismiss）
    var onClose: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.ytLiquidGlass) private var liquidGlass

    private func close() {
        if let onClose { onClose() } else { dismiss() }
    }
    @State private var page: Page = .main
    /// 統計プレビュー（実解像度）。ABRで解像度が変わっても
    /// controllerの@Publishedは変化しないため、表示中だけ
    /// 1秒ごとに取り直す（統計ページと同じ間隔）
    @State private var statsPreview = ""
    /// 自動再生（動画終了後に次の動画へ）。設定に保存され、
    /// 終了判定側（VideoView）がその都度読み直す
    @State private var autoplayNext = Settings.autoplayNext
    /// 再生エラー文のコピー完了表示
    @State private var errorCopied = false

    private enum Page { case main, quality, speed, captions, audioTracks, chapters, stats }
    private let speeds: [Float] = [0.25, 0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0]

    var body: some View {
        NavigationStack {
            Group {
                switch page {
                case .main: mainList
                case .quality: qualityList
                case .speed: speedList
                case .captions: captionList
                case .audioTracks: audioTrackList
                case .chapters: chapterList
                case .stats: statsList
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if page != .main {
                    ToolbarItem(placement: .topBarLeading) {
                        Button {
                            withAnimation(.easeInOut(duration: 0.2)) { page = .main }
                        } label: {
                            Image(systemName: "chevron.left")
                        }
                    }
                    .ytToolbarGlass(liquidGlass)
                }
                if page == .main {
                    // 再読み込み。位置を保持してバッファを捨て、
                    // 再生し直す。押したら閉じて再生画面へ戻る。
                    // 横全画面パネルでは左端、それ以外は右端
                    ToolbarItem(placement: showsCloseButton
                                ? .topBarLeading : .topBarTrailing) {
                        Button {
                            controller.reloadCurrentPlayback()
                            close()
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .disabled(!controller.canReload)
                        .accessibilityLabel(LK("再読み込み"))
                    }
                    .ytToolbarGlass(liquidGlass)
                }
                if showsCloseButton {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            close()
                        } label: {
                            Image(systemName: "xmark")
                        }
                        .accessibilityLabel(L("閉じる"))
                    }
                    .ytToolbarGlass(liquidGlass)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private var title: String {
        switch page {
        case .main: return L("設定")
        case .quality: return L("画質")
        case .speed: return L("再生速度")
        case .captions: return L("字幕")
        case .audioTracks: return L("音声トラック")
        case .chapters: return L("チャプター")
        case .stats: return L("現在の統計情報")
        }
    }

    // 公式方式: アイコン＋項目名＋現在値＋› のリスト
    private var mainList: some View {
        List {
            if let error = controller.errorMessage {
                // 再生エラー文（プレーヤー上には出さずここに置く）。
                // 診断用にコピーできる
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 16) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.body)
                            .foregroundColor(.primary)
                            .frame(width: 24)
                        Text(verbatim: L("再生エラー"))
                            .foregroundColor(.primary)
                        Spacer()
                        Button {
                            UIPasteboard.general.string = error
                            errorCopied = true
                            Task {
                                try? await Task.sleep(
                                    nanoseconds: 2_000_000_000)
                                errorCopied = false
                            }
                        } label: {
                            Image(systemName: errorCopied
                                  ? "checkmark" : "doc.on.doc")
                                .foregroundColor(.secondary)
                                .frame(width: 36, height: 36)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(LK("コピー"))
                    }
                    Text(error)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.vertical, 4)
            }
            menuRow(icon: "slider.horizontal.3", label: L("画質"),
                    value: qualityValue) { page = .quality }
            menuRow(icon: "gauge.with.dots.needle.50percent", label: L("再生速度"),
                    value: speedLabel(controller.rate)) { page = .speed }
            if !controller.captionTracks.isEmpty {
                menuRow(icon: "captions.bubble", label: L("字幕"),
                        value: captionValue) { page = .captions }
            }
            if controller.audioTrackOptions.count > 1 {
                menuRow(icon: "speaker.wave.2", label: L("音声トラック"),
                        value: audioTrackValue) { page = .audioTracks }
            }
            if !controller.chapters.isEmpty {
                menuRow(icon: "list.bullet", label: L("チャプター"),
                        value: "") { page = .chapters }
            }
            menuRow(icon: "chart.bar", label: L("現在の統計情報"),
                    value: statsPreview.isEmpty
                        ? controller.currentResolutionLabel : statsPreview) {
                page = .stats
            }
            Toggle(isOn: $autoplayNext) {
                Label {
                    Text(verbatim: L("自動再生"))
                } icon: {
                    Image(systemName: "play.circle")
                        .foregroundColor(.primary)
                }
            }
            .onChange(of: autoplayNext) { _, on in
                Settings.autoplayNext = on
            }
            if let danmakuEnabled {
                Toggle(isOn: danmakuEnabled) {
                    Label {
                        Text(verbatim: L("弾幕コメント"))
                    } icon: {
                        Image(systemName: "text.bubble")
                            .foregroundColor(.primary)
                    }
                }
            }
        }
        .listStyle(.plain)
        .task {
            await controller.refreshAudioTracks()
            while !Task.isCancelled {
                controller.refreshHDRActiveHeightWithActualTrack()
                statsPreview = controller.currentResolutionLabel
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    private var qualityValue: String {
        let base: String
        if let height = controller.selectedQualityHeight {
            base = controller.qualities.first { $0.height == height }?.label
                ?? "\(height)p"
        } else {
            base = L("自動")
        }
        return controller.hdrActiveHeight != nil
            ? base + "・HDR" : base
    }

    private var captionValue: String {
        controller.captionTracks.first { $0.id == controller.selectedCaptionID }?.label
            ?? L("オフ")
    }

    private var audioTrackValue: String {
        controller.audioTrackOptions.first {
            $0.id == controller.selectedAudioTrackID
        }?.label ?? ""
    }

    private func menuRow(icon: String, label: String, value: String,
                         action: @escaping () -> Void) -> some View {
        Button {
            withAnimation(.easeInOut(duration: 0.2)) { action() }
        } label: {
            HStack(spacing: 16) {
                Image(systemName: icon)
                    .font(.body)
                    .foregroundColor(.primary)
                    .frame(width: 24)
                Text(label).foregroundColor(.primary)
                Spacer()
                if !value.isEmpty {
                    Text(value).foregroundColor(.secondary)
                }
                Image(systemName: "chevron.right")
                    .font(.footnote.bold())
                    .foregroundColor(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// HDRトグル（画質ページ内のみ、常時表示。
    /// HDR非対応時は押せない）
    private var hdrToggle: some View {
        Toggle(isOn: Binding(
            get: { controller.hdrEnabled },
            set: { controller.setHDR(enabled: $0) })) {
            Label {
                Text("HDR")
            } icon: {
                Image(systemName: "sun.max")
                    .foregroundColor(.primary)
            }
        }
        .disabled(!controller.hdrAvailable)
    }

    private var qualityList: some View {
        // HDRトグルはListの先頭行ではなく、画質ページ上部に
        // 固定して置く。縦画面のボトムパネルではList先頭行が
        // 見えない実機報告があったため、スクロール位置や
        // ナビゲーションバー下への潜り込みに左右されない形にする
        VStack(spacing: 0) {
            hdrToggle
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
            Divider()
            List {
                row(label: L("自動"), selected: controller.selectedQualityHeight == nil) {
                    controller.setQuality(height: nil)
                    close()
                }
                ForEach(controller.qualities) { quality in
                    // 例: 「1080p60・7.5Mbps・HDR」　右端「56 MB/分」
                    row(label: quality.listLabel(
                            hdr: controller.hdrQualityLabelEnabled),
                        detail: quality.dataPerMinuteLabel(
                            hdr: controller.hdrQualityLabelEnabled),
                        selected: controller.selectedQualityHeight == quality.height) {
                        controller.setQuality(height: quality.height)
                        close()
                    }
                }
            }
            .listStyle(.plain)
        }
    }

    private var speedList: some View {
        List {
            ForEach(speeds, id: \.self) { speed in
                row(label: speedLabel(speed),
                    selected: controller.rate == speed) {
                    controller.setRate(speed)
                    close()
                }
            }
        }
        .listStyle(.plain)
    }

    private var captionList: some View {
        List {
            row(label: L("オフ"), selected: controller.selectedCaptionID == nil) {
                controller.selectCaption(nil)
                close()
            }
            ForEach(controller.captionTracks) { track in
                row(label: track.label,
                    selected: controller.selectedCaptionID == track.id) {
                    controller.selectCaption(track)
                    close()
                }
            }
        }
        .listStyle(.plain)
    }

    private var audioTrackList: some View {
        List {
            ForEach(controller.audioTrackOptions) { track in
                row(label: track.label,
                    selected: controller.selectedAudioTrackID == track.id) {
                    controller.selectAudioTrack(track)
                    close()
                }
            }
        }
        .listStyle(.plain)
    }

    @State private var stats: [PlayerController.PlaybackStat] = []
    @State private var statsCopied = false

    /// 現在の統計情報。表示中だけ1秒ごとに更新する。
    /// 全項目一括コピーはページ上部に固定し、押した時点の
    /// 最新値を「項目名: 値」の1行ずつでコピーする
    /// （診断用にそのまま貼れる形）
    private var statsList: some View {
        VStack(spacing: 0) {
            Button {
                let rows = controller.playbackStats()
                stats = rows
                UIPasteboard.general.string = rows
                    .map { "\($0.label): \($0.value)" }
                    .joined(separator: "\n")
                statsCopied = true
                Task {
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    statsCopied = false
                }
            } label: {
                Label {
                    Text(verbatim: statsCopied
                         ? L("コピーしました") : L("全項目をコピー"))
                } icon: {
                    Image(systemName: statsCopied
                          ? "checkmark" : "doc.on.doc")
                }
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
            }
            .disabled(stats.isEmpty)
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            Divider()
            List {
                if stats.isEmpty {
                    Text(verbatim: L("取得中…")).foregroundColor(.secondary)
                }
                ForEach(stats) { stat in
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text(stat.label)
                            .foregroundColor(.secondary)
                        Spacer()
                        Text(stat.value)
                            .foregroundColor(.primary)
                            .font(.body.monospacedDigit())
                            .multilineTextAlignment(.trailing)
                            .textSelection(.enabled)
                    }
                }
            }
            .listStyle(.plain)
        }
        .task {
            while !Task.isCancelled {
                stats = controller.playbackStats()
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    private var chapterList: some View {
        List {
            ForEach(controller.chapters) { chapter in
                Button {
                    controller.seek(to: chapter.start, exact: true)
                    close()
                } label: {
                    HStack(spacing: 12) {
                        Text(Format.timeLabel(chapter.start))
                            .font(.caption.monospacedDigit())
                            .foregroundColor(.secondary)
                        Text(chapter.title)
                            .foregroundColor(.primary)
                            .lineLimit(1)
                    }
                }
                .buttonStyle(.plain)
            }
        }
        .listStyle(.plain)
    }

    private func row(label: String, detail: String? = nil,
                     selected: Bool,
                     action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(label)
                    .foregroundColor(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Spacer()
                if let detail {
                    Text(detail)
                        .foregroundColor(.secondary)
                        .font(.body.monospacedDigit())
                        .lineLimit(1)
                        .fixedSize()
                }
                if selected {
                    Image(systemName: "checkmark")
                        .foregroundColor(.primary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func speedLabel(_ speed: Float) -> String {
        speed == 1.0 ? L("標準") : String(format: L("%g倍"), speed)
    }
}


/// 公式埋め込みプレーヤー（youtube-nocookie）。ストリーム解決が
/// bot判定等で全滅した時のみ使うフォールバック。
struct EmbedPlayerView: UIViewRepresentable {
    let videoID: String

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        // ログイン状態を残さずアカウントと結び付けない
        config.websiteDataStore = .nonPersistent()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        let view = WKWebView(frame: .zero, configuration: config)
        view.isOpaque = false
        view.backgroundColor = .black
        view.scrollView.isScrollEnabled = false
        load(view)
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {
        if context.coordinator.videoID != videoID {
            context.coordinator.videoID = videoID
            load(view)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(videoID: videoID) }

    final class Coordinator {
        var videoID: String
        init(videoID: String) { self.videoID = videoID }
    }

    private func load(_ view: WKWebView) {
        let html = """
        <html><head><meta name="viewport" content="width=device-width,initial-scale=1">
        <style>body{margin:0;background:#000}iframe{width:100%;height:100%;border:0}</style>
        </head><body>
        <iframe src="https://www.youtube-nocookie.com/embed/\(videoID)?autoplay=1&playsinline=1&rel=0"
          allow="autoplay; encrypted-media; picture-in-picture" allowfullscreen></iframe>
        </body></html>
        """
        view.loadHTMLString(html, baseURL: URL(string: "https://www.youtube-nocookie.com/"))
    }
}
