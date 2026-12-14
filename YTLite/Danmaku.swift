import SwiftUI

/// 弾幕コメント（ニコニコ風）。コメント欄の時刻付きコメントを
/// 再生位置に合わせて右から左へ流す。デフォルトOFF、設定メニューで切替。
struct DanmakuComment: Identifiable {
    let id = UUID()
    var time: Double // 動画内の秒
    var text: String
}

@MainActor
final class DanmakuController: ObservableObject {
    @Published private(set) var comments: [DanmakuComment] = []
    @Published private(set) var isLoaded = false

    private let api = InnerTubeData()
    private var loadedVideoID: String?

    /// 時刻順コメントを取得して時刻付きだけ抜く。
    /// timedToken が無い場合は通常トークンで代用（時刻付きが混ざっていれば拾う）。
    func load(videoID: String, timedToken: String?, fallbackToken: String?) async {
        guard loadedVideoID != videoID else { return }
        loadedVideoID = videoID
        comments = []
        isLoaded = false

        guard let token = timedToken ?? fallbackToken else {
            isLoaded = true
            return
        }
        var collected: [DanmakuComment] = []
        var seen = Set<String>()
        // 最大4ページまで（負荷抑制）
        var nextToken: String? = token
        for _ in 0..<4 {
            guard let current = nextToken,
                  let page = try? await api.commentsPage(continuation: current)
            else { break }
            for comment in page.comments where !seen.contains(comment.id) {
                seen.insert(comment.id)
                if let parsed = Self.parseTimed(comment.text) {
                    collected.append(parsed)
                }
            }
            nextToken = page.continuation
            if nextToken == nil { break }
        }
        guard loadedVideoID == videoID else { return }
        comments = collected.sorted { $0.time < $1.time }
        isLoaded = true
    }

    /// "12:34 ここ好き" / "1:02:03 ..." 形式から時刻と本文を抜く
    static func parseTimed(_ text: String) -> DanmakuComment? {
        let pattern = #"(?:(\d{1,2}):)?(\d{1,2}):(\d{2})"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(
                in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range, in: text) else { return nil }

        func group(_ index: Int) -> Int {
            guard index < match.numberOfRanges,
                  let r = Range(match.range(at: index), in: text) else { return 0 }
            return Int(text[r]) ?? 0
        }
        let seconds = group(1) * 3600 + group(2) * 60 + group(3)
        var body = text
        body.removeSubrange(range)
        body = body.trimmingCharacters(in: CharacterSet(charactersIn: " 　-–—:："))
        guard !body.isEmpty, body.count <= 80 else { return nil }
        return DanmakuComment(time: Double(seconds), text: body)
    }
}

/// プレーヤー上に重ねる弾幕レイヤー
struct DanmakuOverlayView: View {
    @ObservedObject var danmaku: DanmakuController
    @ObservedObject var player: PlayerController

    private let laneCount = 8
    private let flowDuration: Double = 6.0

    var body: some View {
        GeometryReader { geo in
            TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { _ in
                ZStack(alignment: .topLeading) {
                    ForEach(activeComments, id: \.comment.id) { item in
                        Text(item.comment.text)
                            .font(.system(size: 15, weight: .bold))
                            .foregroundColor(.white)
                            .shadow(color: .black, radius: 1.5, x: 1, y: 1)
                            .lineLimit(1)
                            .fixedSize()
                            .offset(x: xPosition(for: item, width: geo.size.width),
                                    y: CGFloat(item.lane) * 22 + 6)
                    }
                }
            }
        }
        .clipped()
    }

    private struct Active {
        var comment: DanmakuComment
        var lane: Int
        var progress: Double // 0...1
    }

    private var activeComments: [Active] {
        let now = player.currentTime
        guard player.isPlaying || now > 0 else { return [] }
        var result: [Active] = []
        for (index, comment) in danmaku.comments.enumerated() {
            let elapsed = now - comment.time
            guard elapsed >= 0, elapsed < flowDuration else { continue }
            result.append(Active(comment: comment,
                                 lane: index % laneCount,
                                 progress: elapsed / flowDuration))
        }
        return result
    }

    private func xPosition(for item: Active, width: CGFloat) -> CGFloat {
        // 右端の外から左端の外へ等速移動（文字幅は概算）
        let textWidth = CGFloat(item.comment.text.count) * 16
        let total = width + textWidth
        return width - total * CGFloat(item.progress)
    }
}
