import SwiftUI
import UIKit

/// サーバー視聴進捗の赤バー（公式同様、サムネイル下端）。
/// 進捗がある場合だけ呼び出し側で重ねる
struct WatchedProgressBar: View {
    let percent: Int

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Rectangle().fill(Color.white.opacity(0.3))
                Rectangle().fill(Color.red)
                    .frame(width: geo.size.width
                           * CGFloat(min(max(percent, 0), 100)) / 100)
            }
        }
        .frame(height: 3)
        .allowsHitTesting(false)
    }
}

/// メンバー限定バッジ（サムネイル左上、公式同様の緑）。
/// 大カード以外（横型カード・棚・履歴等）でも同じ見た目で重ねる
struct MembersOnlyBadge: View {
    var padding: CGFloat = 6

    var body: some View {
        Text(verbatim: L("メンバー限定"))
            .font(.caption2.bold())
            .foregroundColor(.white)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Color.green)
            .cornerRadius(4)
            .padding(padding)
            .allowsHitTesting(false)
    }
}

/// サムネイル右下バッジ（ライブ／配信予定／再生時間）。
/// 大カード・横型カード・履歴プレビュー・チャンネル棚で
/// 共通。寸法だけstyleで変え、文字は黒地に白で統一する
/// （横型・履歴はライトモードで黒文字になっていた）
struct ThumbnailBadge: View {
    enum Style { case large, row, shelf }

    let video: VideoItem
    var style: Style = .large
    /// 履歴・棚は従来通り再生時間だけ出す
    var includeStatus = true

    private var outerPadding: CGFloat {
        switch style {
        case .large: return 6
        case .row: return 4
        case .shelf: return 5
        }
    }
    private var statusHorizontal: CGFloat {
        style == .large ? 6 : 5
    }
    private var durationHorizontal: CGFloat {
        style == .shelf ? 5 : 4
    }
    private var statusVertical: CGFloat {
        style == .large ? 2 : 1
    }
    private var durationVertical: CGFloat {
        style == .shelf ? 2 : 1
    }

    var body: some View {
        if includeStatus, video.isLive {
            label(L("ライブ"), bold: true,
                  horizontal: statusHorizontal,
                  vertical: statusVertical,
                  background: .red)
        } else if includeStatus, video.isUpcoming {
            label(L("配信予定"), bold: true,
                  horizontal: statusHorizontal,
                  vertical: statusVertical,
                  background: Color.black.opacity(0.8))
        } else if let duration = video.durationText
                    ?? Format.duration(video.durationSeconds) {
            label(duration, bold: style == .shelf,
                  horizontal: durationHorizontal,
                  vertical: durationVertical,
                  background: Color.black.opacity(
                    style == .shelf ? 0.75 : 0.8))
        }
    }

    private func label(_ text: String, bold: Bool,
                       horizontal: CGFloat,
                       vertical: CGFloat,
                       background: Color) -> some View {
        Text(verbatim: text)
            .font(bold ? .caption2.bold()
                       : .caption2.monospacedDigit())
            .foregroundColor(.white)
            .padding(.horizontal, horizontal)
            .padding(.vertical, vertical)
            .background(background)
            .cornerRadius(4)
            .padding(outerPadding)
    }
}

extension VideoItem {
    /// カードのメタ行（チャンネル名・再生回数・投稿時期。
    /// 配信予定は開始時刻）。大カード・横型カード共通
    var cardMetaLine: String {
        var parts = [channelTitle]
        if isUpcoming, let start = scheduledStartAt {
            parts.append(Format.scheduledStartText(start))
            return parts.joined(separator: "  ")
        }
        if let views = Format.viewCountDisplay(
            text: viewCountText, value: viewCount) {
            parts.append(views)
        }
        if let age = Format.normalizePublishedText(publishedText)
            ?? Format.relativeTime(publishedAt) {
            parts.append(age)
        }
        return parts.joined(separator: "  ")
    }
}

/// 長押し（0.3秒以上）した後のタップを1回だけ無効化する。
/// ボタンは長押しして離しても通常タップとして発火するため、
/// 長押し成立時点で期限を記録し、開く側が期限内なら捨てる。
/// 外へずらして離した場合は期限切れで次のタップに影響しない
struct LongPressTapSuppressor: ViewModifier {
    @Binding var suppressUntil: Date

    func body(content: Content) -> some View {
        // SwiftUIのLongPressGestureを付けるとサムネから
        // スクロールを始められなくなるため、タッチを
        // 奪わないUIKitの長押し判定で観測だけする
        content.background {
            LongPressObserver {
                suppressUntil =
                    Date().addingTimeInterval(1)
            }
        }
    }
}

/// 祖先ビューに長押し判定を付け、自分の枠内での
/// 長押しだけを知らせる。cancelsTouchesInViewを切って
/// スクロールやボタンのタッチを奪わない
private struct LongPressObserver: UIViewRepresentable {
    var onLongPress: () -> Void

    func makeUIView(context: Context) -> ObserverView {
        let view = ObserverView()
        view.onLongPress = onLongPress
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: ObserverView,
                      context: Context) {
        view.onLongPress = onLongPress
    }

    static func dismantleUIView(_ view: ObserverView,
                                coordinator: ()) {
        view.detach()
    }

    final class ObserverView: UIView,
        UIGestureRecognizerDelegate {
        var onLongPress: (() -> Void)?
        private var recognizer: UILongPressGestureRecognizer?
        private weak var hostView: UIView?

        override func didMoveToSuperview() {
            super.didMoveToSuperview()
            attach()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            attach()
        }

        private func attach() {
            // backgroundの直接の親はボタンのタッチを
            // 受けない場合があるため、スクロールビュー
            // （無ければ最上位の祖先）へ付ける
            var host = superview
            var ancestor = superview
            while let current = ancestor {
                if current is UIScrollView {
                    host = current
                    break
                }
                host = current
                ancestor = current.superview
            }
            guard let host else { return }
            if hostView === host, recognizer != nil {
                return
            }
            detach()
            let gesture = UILongPressGestureRecognizer(
                target: self,
                action: #selector(handleLongPress(_:)))
            gesture.minimumPressDuration = 0.3
            gesture.cancelsTouchesInView = false
            gesture.delaysTouchesBegan = false
            gesture.delaysTouchesEnded = false
            gesture.delegate = self
            host.addGestureRecognizer(gesture)
            recognizer = gesture
            hostView = host
        }

        func detach() {
            if let recognizer, let hostView {
                hostView.removeGestureRecognizer(recognizer)
            }
            recognizer = nil
            hostView = nil
        }

        @objc private func handleLongPress(
            _ gesture: UILongPressGestureRecognizer) {
            // 長く押し続けても期限切れにならないよう、
            // 押している間と離した時点で期限を延ばす
            guard gesture.state == .began
                || gesture.state == .changed
                || gesture.state == .ended else { return }
            let location = gesture.location(in: self)
            guard bounds.contains(location) else { return }
            onLongPress?()
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith
                otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            true
        }
    }
}

extension View {
    func suppressTapAfterLongPress(
        _ suppressUntil: Binding<Date>) -> some View {
        modifier(LongPressTapSuppressor(
            suppressUntil: suppressUntil))
    }
}

/// 公式アプリの動画カード（サムネイル16:9＋下に情報行）
struct VideoCardView: View {
    let video: VideoItem
    // sessionは購読しない（使うのはタップ時のサムネイル位置だけ。
    // 購読するとセッション発行のたび全カードが再描画される）
    @StateObject private var frameBox = ThumbnailFrameBox()
    @AppStorage(Settings.feedDensityKey) private var feedDensity = "standard"
    private var compact: Bool { feedDensity == "compact" }
    var onVideoTap: (() -> Void)? = nil
    var onLiveVideoTap: ((VideoItem) -> Void)? = nil
    var onChannelTap: ((String) -> Void)? = nil
    // ストア全体を購読すると1件届くたび全カードが再描画されるため、
    // 自分の分だけを個別に待って @State に持つ
    @State private var dearrowTitle: String?
    @State private var dearrowThumbnail: URL?
    @State private var resolvedChannelID: String
    @State private var avatarURL: URL?
    @State private var showSaveSheet = false
    @State private var suppressTapUntil = Date.distantPast

    init(video: VideoItem, onVideoTap: (() -> Void)? = nil,
         onLiveVideoTap: ((VideoItem) -> Void)? = nil,
         onChannelTap: ((String) -> Void)? = nil) {
        self.video = video
        self.onVideoTap = onVideoTap
        self.onLiveVideoTap = onLiveVideoTap
        self.onChannelTap = onChannelTap
        _dearrowTitle = State(initialValue: DeArrowStore.shared.title(for: video.id))
        _dearrowThumbnail = State(
            initialValue: DeArrowStore.shared.thumbnailURL(for: video.id))
        let resolved = AvatarStore.shared.resolvedChannelID(
            videoID: video.id, channelID: video.channelID)
        _resolvedChannelID = State(initialValue: resolved)
        _avatarURL = State(initialValue: video.channelAvatarURL
                           ?? AvatarStore.shared.avatarURL(for: resolved))
    }

    private var thumbnail: some View {
        ZStack(alignment: .bottomTrailing) {
            Rectangle()
                .fill(YTColor.placeholder)
                .aspectRatio(16.0 / 9.0, contentMode: .fit)
                .overlay {
                    CachedImage(url: dearrowThumbnail ?? video.thumbnailURL)
                }
                .clipped()
                .background(ThumbnailFrameReporter(box: frameBox))
            ThumbnailBadge(video: video)
        }
        .overlay(alignment: .topLeading) {
            if video.isMembersOnly {
                MembersOnlyBadge()
            }
        }
        .overlay(alignment: .bottom) {
            if let percent = video.watchedPercent, percent > 0 {
                WatchedProgressBar(percent: percent)
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // カード全体へ onTapGesture を付けると中の「…」メニューが
            // 反応しなくなるため、開く操作はサムネイルと情報行の
            // ボタンに分け、メニューはその外に置く
            Button {
                guard Date() >= suppressTapUntil else {
                    suppressTapUntil = .distantPast
                    return
                }
                recordThumbnailFrame()
                onVideoTap?()
            } label: {
                thumbnail
            }
            .buttonStyle(.plain)
            .suppressTapAfterLongPress($suppressTapUntil)
            infoRow
        }
        .sheet(isPresented: $showSaveSheet) {
            SaveToPlaylistSheet(video: video)
                .ytSheetContentWidth()
                .ytSheetBackground()
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .onReceive(NotificationCenter.default.publisher(
            for: .ytDeArrowSettingChanged)) { _ in
            dearrowTitle = DeArrowStore.shared.title(for: video.id)
            dearrowThumbnail = DeArrowStore.shared
                .thumbnailURL(for: video.id)
        }
        .task(id: video.id) {
            if await DeArrowStore.shared.entry(for: video.id) != nil {
                dearrowTitle = DeArrowStore.shared.title(for: video.id)
                dearrowThumbnail = DeArrowStore.shared
                    .thumbnailURL(for: video.id)
            }
        }
    }

    private var infoRow: some View {
        HStack(alignment: .top, spacing: 12) {
            Button {
                // 赤縁（ライブ中）は公式同様ライブ配信へ直接。
                // それ以外はチャンネルページへ
                if let live = LiveChannelStore.shared
                    .liveVideos[resolvedChannelID],
                   let onLiveVideoTap {
                    onLiveVideoTap(live)
                } else if video.isLive {
                    onVideoTap?()
                } else if ITParse.isValidChannelID(
                    resolvedChannelID) {
                    onChannelTap?(resolvedChannelID)
                }
            } label: {
                // コラボ動画は公式同様に重なったアイコン
                AvatarStackView(
                    urls: (video.collaborators ?? [])
                        .compactMap(\.avatarURL),
                    fallbackURL: avatarURL,
                    size: compact ? 28 : 36,
                    initial: video.channelTitle,
                    isLive: video.isLive,
                    channelID: resolvedChannelID
                )
            }
            .buttonStyle(.plain)
            .disabled(onChannelTap == nil && onLiveVideoTap == nil)

            Button {
                guard Date() >= suppressTapUntil else {
                    suppressTapUntil = .distantPast
                    return
                }
                recordThumbnailFrame()
                onVideoTap?()
            } label: {
                HStack(alignment: .top, spacing: 0) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(dearrowTitle ?? video.title)
                            .font(.subheadline.weight(.medium))
                            .foregroundColor(YTColor.primaryText)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                        Text(video.cardMetaLine)
                            .font(.caption)
                            .foregroundColor(YTColor.secondaryText)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .suppressTapAfterLongPress($suppressTapUntil)

            Menu {
                Button {
                    Task { _ = await InnerTubeData().saveToWatchLater(videoID: video.id) }
                } label: {
                    Label(L("後で見るに保存"), systemImage: "clock")
                }
                Button {
                    showSaveSheet = true
                } label: {
                    Label(L("再生リストに保存"),
                          systemImage: "list.bullet.rectangle")
                }
                if let url = URL(string: "https://www.youtube.com/watch?v=\(video.id)") {
                    ShareLink(item: url) {
                        Label(L("共有"), systemImage: "arrowshape.turn.up.right")
                    }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .rotationEffect(.degrees(90))
                    .foregroundColor(YTColor.primaryText)
                    .font(.footnote)
                    .frame(width: 36, height: 36, alignment: .top)
                    .padding(.top, 4)
                    .contentShape(Rectangle())
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, compact ? 6 : 10)
    }

    /// タップ時点のサムネイル位置を記録してから開く
    /// （拡大遷移の起点。スクロール中の常時記録はしない）
    private func recordThumbnailFrame() {
        if let frame = frameBox.frame {
            ThumbnailFrameStore.shared.record(frame, for: video.id)
        }
    }

}

/// 一覧の横型カード（履歴・再生リスト等の小カード用。
/// 検索結果・関連動画はホームと同じ大カードVideoCardView）
struct VideoRowView: View {
    let video: VideoItem
    var onTap: (() -> Void)? = nil
    @StateObject private var frameBox = ThumbnailFrameBox()
    @State private var dearrowTitle: String?
    @State private var dearrowThumbnail: URL?
    @State private var suppressTapUntil = Date.distantPast

    init(video: VideoItem, onTap: (() -> Void)? = nil) {
        self.video = video
        self.onTap = onTap
        _dearrowTitle = State(initialValue: DeArrowStore.shared.title(for: video.id))
        _dearrowThumbnail = State(
            initialValue: DeArrowStore.shared.thumbnailURL(for: video.id))
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            ZStack(alignment: .bottomTrailing) {
                Rectangle().fill(YTColor.placeholder)
                    .overlay {
                        CachedImage(url: dearrowThumbnail ?? video.thumbnailURL,
                                        maxPixelSize: 480)
                    }
                    .frame(width: 160, height: 90)
                .clipped()
                .cornerRadius(8)
                .background(ThumbnailFrameReporter(box: frameBox))

                ThumbnailBadge(video: video, style: .row)
            }
            .overlay(alignment: .topLeading) {
                if video.isMembersOnly {
                    MembersOnlyBadge(padding: 4)
                }
            }
            .overlay(alignment: .bottom) {
                if let percent = video.watchedPercent, percent > 0 {
                    WatchedProgressBar(percent: percent)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8))
            // 大カードと同じく、fillではみ出した画像の当たり判定を
            // 表示枠（160x90）に一致させる
            .clipped()
            .contentShape(Rectangle())

            VStack(alignment: .leading, spacing: 3) {
                Text(dearrowTitle ?? video.title)
                    .font(.footnote.weight(.medium))
                    .foregroundColor(YTColor.primaryText)
                    .lineLimit(3)
                    .multilineTextAlignment(.leading)
                Text(video.cardMetaLine)
                    .font(.caption2)
                    .foregroundColor(YTColor.secondaryText)
                    .lineLimit(2)
            }

            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            guard Date() >= suppressTapUntil else {
                suppressTapUntil = .distantPast
                return
            }
            if let frame = frameBox.frame {
                ThumbnailFrameStore.shared.record(frame, for: video.id)
            }
            onTap?()
        }
        .suppressTapAfterLongPress($suppressTapUntil)
        .onReceive(NotificationCenter.default.publisher(
            for: .ytDeArrowSettingChanged)) { _ in
            dearrowTitle = DeArrowStore.shared.title(for: video.id)
            dearrowThumbnail = DeArrowStore.shared
                .thumbnailURL(for: video.id)
        }
        .task(id: video.id) {
            if await DeArrowStore.shared.entry(for: video.id) != nil {
                dearrowTitle = DeArrowStore.shared.title(for: video.id)
                dearrowThumbnail = DeArrowStore.shared.thumbnailURL(for: video.id)
            }
        }
    }

}


/// サムネイルの画面上の位置をタップ時にだけ取得するための箱。
/// 以前はGeometryReader＋onChangeでスクロール中も毎フレーム
/// 辞書へ書き込み、辞書も無制限に溜まっていた。実ビューへの
/// 弱参照だけ持ち、タップ時点で実測する（常時書き込みなし・
/// 購読なし）。メインスレッドからのみ触る
final class ThumbnailFrameBox: ObservableObject {
    weak var view: UIView?

    /// 現在の画面座標フレーム（未表示ならnil）
    var frame: CGRect? {
        guard let view, view.window != nil else { return nil }
        return view.convert(view.bounds, to: nil)
    }
}

/// タップ時に記録したサムネイル位置の受け渡し先。
/// 開く側（PlaybackSession.open）が1回だけ消費する。
/// 上限付きで、古いものから捨てる。メインスレッド専用
final class ThumbnailFrameStore {
    static let shared = ThumbnailFrameStore()
    private var frames: [String: CGRect] = [:]
    private var order: [String] = []
    private let limit = 32

    func record(_ frame: CGRect, for videoID: String) {
        if frames[videoID] == nil {
            order.append(videoID)
            if order.count > limit {
                frames.removeValue(forKey: order.removeFirst())
            }
        }
        frames[videoID] = frame
    }

    /// 記録を取り出して消す（古い位置を後から再利用しない）
    func consume(for videoID: String) -> CGRect? {
        order.removeAll { $0 == videoID }
        return frames.removeValue(forKey: videoID)
    }
}

/// サムネイル枠に重ねる透明ビュー。位置は箱経由でタップ時に実測する
struct ThumbnailFrameReporter: UIViewRepresentable {
    let box: ThumbnailFrameBox

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        box.view = view
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        box.view = uiView
    }
}
