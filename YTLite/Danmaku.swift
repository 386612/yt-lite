import SwiftUI

/// 弾幕コメント（ニコニコ風）。コメント欄の時刻付きコメントを
/// 再生位置に合わせて右から左へ流す。デフォルトOFF、設定メニューで切替。
struct DanmakuComment: Identifiable {
    let id = UUID()
    var time: Double // 動画内の秒
    var text: String
    /// 移動距離の概算用。毎フレームtext.countを数え直さない
    let characterCount: Int

    init(time: Double, text: String) {
        self.time = time
        self.text = text
        self.characterCount = text.count
    }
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

/// プレーヤー上に重ねる弾幕レイヤー。
/// player.currentTime は0.25秒間隔でしか更新されないため、そのまま使うと
/// 4fpsでガタガタになる。壁時計で補間して滑らかに流す。
struct DanmakuOverlayView: View {
    @ObservedObject var danmaku: DanmakuController
    @ObservedObject var player: PlayerController
    @ObservedObject var clock: PlaybackClock

    @AppStorage(Settings.danmakuFontSizeKey)
    private var fontSize = 15.0
    @AppStorage(Settings.danmakuDurationKey)
    private var flowDuration = 6.0
    @AppStorage(Settings.danmakuOpacityKey)
    private var opacity = 1.0
    @AppStorage(Settings.danmakuFPSKey)
    private var fps = 30
    @AppStorage(Settings.danmakuLaneCountKey)
    private var laneCount = 8

    private var clampedFontSize: Double { min(max(fontSize, 10), 30) }
    private var clampedDuration: Double { min(max(flowDuration, 3), 12) }
    private var clampedOpacity: Double { min(max(opacity, 0.2), 1) }
    // 倍速時は1フレームの移動量が速度分だけ増えるため、
    // 設定30fpsでも60fpsで描いて歩幅を通常時に揃える
    private var clampedFPS: Int {
        (fps == 60 || player.effectiveRate > 1) ? 60 : 30
    }
    private var clampedLaneCount: Int { min(max(laneCount, 4), 12) }

    // 補間アンカー: (メディア時刻, その時点の壁時計, その時点の実速度)
    // 実速度は長押し2倍速も含む effectiveRate。選択速度（rate）で
    // 補間すると倍速中に進みが半分になり、0.25秒ごとの位置補正で
    // 跳んでガタガタになっていた
    @State private var anchorMedia: Double = 0
    @State private var anchorWall: Date = Date()
    @State private var anchorRate: Double = 1

    var body: some View {
        GeometryReader { geo in
            // 一時停止中は回し続けない（電池対策）。fpsは設定で30/60を選べる
            TimelineView(.animation(minimumInterval: 1.0 / Double(clampedFPS),
                                    paused: !player.isPlaying)) { context in
                let now = interpolatedTime(at: context.date)
                ZStack(alignment: .topLeading) {
                    ForEach(activeComments(at: now), id: \.comment.id) { item in
                        // テキスト＋影は一度だけラスタライズし、
                        // 毎フレームはoffsetの変換だけにする。
                        // 影付きTextをそのまま動かすと、移動の
                        // たびに文字と影の描画がCPU側で走る
                        DanmakuTextView(text: item.comment.text,
                                        fontSize: clampedFontSize)
                            .equatable()
                            .opacity(clampedOpacity)
                            .offset(x: xPosition(for: item,
                                                 width: geo.size.width) - 4,
                                    y: CGFloat(item.lane)
                                        * CGFloat(clampedFontSize + 7) + 3)
                    }
                }
            }
        }
        .clipped()
        .onChange(of: clock.currentTime) { _, newValue in
            // シーク等の大きな跳びは即アンカー更新、通常は緩やかに寄せる。
            // 補正を強くすると補間との差がそのまま跳びとして見えるため
            // 寄せは弱め（実速度で補間すれば差自体が小さい）
            let predicted = interpolatedTime(at: Date())
            if abs(newValue - predicted) > 0.6 || !player.isPlaying {
                anchorMedia = newValue
            } else {
                anchorMedia = predicted + (newValue - predicted) * 0.25
            }
            anchorWall = Date()
            anchorRate = Double(player.effectiveRate)
        }
        .onChange(of: player.effectiveRate) { _, newRate in
            // 速度が変わった瞬間に現在位置でアンカーを取り直す。
            // 取り直さないと新しい速度がアンカー以降の全経過時間に
            // 遡って掛かり、位置が一気に跳ぶ
            anchorMedia = interpolatedTime(at: Date())
            anchorWall = Date()
            anchorRate = Double(newRate)
        }
        .onChange(of: player.isPlaying) { _, _ in
            anchorMedia = player.currentTime
            anchorWall = Date()
            anchorRate = Double(player.effectiveRate)
        }
        .onAppear {
            anchorMedia = player.currentTime
            anchorWall = Date()
            anchorRate = Double(player.effectiveRate)
        }
    }

    private func interpolatedTime(at date: Date) -> Double {
        guard player.isPlaying else { return player.currentTime }
        let elapsed = date.timeIntervalSince(anchorWall)
        return anchorMedia + elapsed * anchorRate
    }

    private struct Active {
        var comment: DanmakuComment
        var lane: Int
        var progress: Double // 0...1
    }

    private func activeComments(at now: Double) -> [Active] {
        guard player.isPlaying || now > 0 else { return [] }
        let comments = danmaku.comments
        // 時刻順なので表示窓 [now-clampedDuration, now] だけ二分探索で切り出す
        var lo = 0
        var hi = comments.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if comments[mid].time < now - clampedDuration {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        var result: [Active] = []
        var index = lo
        while index < comments.count, comments[index].time <= now {
            let comment = comments[index]
            let elapsed = now - comment.time
            if elapsed >= 0, elapsed < clampedDuration {
                result.append(Active(comment: comment,
                                     lane: index % clampedLaneCount,
                                     progress: elapsed / clampedDuration))
            }
            index += 1
        }
        return result
    }

    private func xPosition(for item: Active, width: CGFloat) -> CGFloat {
        // 右端の外から左端の外へ等速移動（文字幅は概算）
        let textWidth = CGFloat(item.comment.characterCount)
            * CGFloat(clampedFontSize + 1)
        let total = width + textWidth
        return width - total * CGFloat(item.progress)
    }
}

/// 弾幕1件分のテキスト。drawingGroupでMetal側のオフスクリーン
/// 画像に一度だけ描き、以降の移動はその画像の変換だけになる。
/// Equatableにして、TimelineViewの再評価でも本文・文字サイズが
/// 同じ間は作り直さない。余白は影が画像の端で切れない分で、
/// 配置側で同じ分だけ戻して従来の位置に合わせる
private struct DanmakuTextView: View, Equatable {
    let text: String
    let fontSize: Double

    var body: some View {
        Text(text)
            .font(.system(size: fontSize, weight: .bold))
            .foregroundColor(.white)
            .shadow(color: .black, radius: 1.5, x: 1, y: 1)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 4)
            .padding(.vertical, 3)
            .drawingGroup()
    }
}
