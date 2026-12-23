import SwiftUI

/// 弾幕コメント（ニコニコ風）。右から左へ流す。取得元は
/// 時刻付きコメント（通常動画）／ライブチャット（配信中）／
/// チャットリプレイ（配信終了後）の3種。デフォルトOFF、
/// 設定メニューで切替。
struct DanmakuComment: Identifiable {
    let id = UUID()
    var time: Double // 動画内の秒（ライブは流し始めた時点の再生位置）
    var text: String
    /// 移動距離の概算用。毎フレームtext.countを数え直さない
    let characterCount: Int
    /// 表示行。チャット由来は追加時に割り当てる（後から配列が
    /// 増減しても行が跳ばない）。時刻付きコメントは nil で、
    /// 表示側が並び順から決める
    var lane: Int? = nil

    init(time: Double, text: String, lane: Int? = nil) {
        self.time = time
        self.text = text
        self.characterCount = text.count
        self.lane = lane
    }
}

@MainActor
final class DanmakuController: ObservableObject {
    @Published private(set) var comments: [DanmakuComment] = []
    @Published private(set) var isLoaded = false

    private let api = InnerTubeData()
    private var loadedVideoID: String?

    private enum Source {
        case none
        case timedComments
        case liveChat
        case chatReplay
    }
    private var loadedSource: Source = .none
    /// 動画切替・停止で古い取得タスクの結果を捨てるための世代
    private var generation = 0
    private var pollTask: Task<Void, Never>?
    private var releaseTask: Task<Void, Never>?
    /// ライブの流し始め位置・一時停止判定と、リプレイの
    /// 再生位置同期に使う
    private weak var player: PlayerController?

    /// ライブチャットの待ち行列。ポーリングは数秒分の
    /// メッセージが塊で返るため、そのまま流すと一気に
    /// 画面を埋める。キューに入れて間隔を空けて1件ずつ流す
    private struct QueuedMessage {
        var text: String
        var enqueuedAt: Date
    }
    private var liveQueue: [QueuedMessage] = []
    private var seenMessageIDs = Set<String>()
    private var nextLane = 0

    /// 弾幕の取得を開始する。ライブ／リプレイの継続トークンが
    /// あればそちらを優先し（終了済みライブは通常コメントも
    /// あるが、弾幕はチャットリプレイを流す）、無ければ
    /// 時刻付きコメントを取る。
    /// timedToken が無い場合は通常トークンで代用（時刻付きが混ざっていれば拾う）。
    func load(videoID: String, timedToken: String?, fallbackToken: String?,
              liveChatContinuation: String? = nil, isReplay: Bool = false,
              player: PlayerController? = nil) async {
        let source: Source
        if liveChatContinuation != nil {
            source = isReplay ? .chatReplay : .liveChat
        } else if timedToken ?? fallbackToken != nil {
            source = .timedComments
        } else {
            source = .none
        }
        if loadedVideoID == videoID, loadedSource == source, source != .none {
            // 同じ取得元で取得済み／取得中。ただし停止後の
            // ライブ／リプレイはポーリングを再開する
            if source == .timedComments || pollTask != nil { return }
        }
        generation += 1
        let gen = generation
        cancelTasks()
        loadedVideoID = videoID
        loadedSource = source
        self.player = player
        comments = []
        liveQueue = []
        seenMessageIDs = []
        nextLane = 0
        isLoaded = false

        switch source {
        case .none:
            // トークンがどれも無いと弾幕は無言で出ない
            Diag.record(
                Diag.liveChat,
                "弾幕取得元なし（liveChat/timed/fallback"
                    + "トークン全て無し）→ 表示なし")
            isLoaded = true
        case .liveChat:
            if let liveChatContinuation {
                startLive(continuation: liveChatContinuation,
                          videoID: videoID, generation: gen)
            }
        case .chatReplay:
            if let liveChatContinuation {
                startReplay(continuation: liveChatContinuation,
                            videoID: videoID, generation: gen)
            }
        case .timedComments:
            guard let token = timedToken ?? fallbackToken else {
                isLoaded = true
                return
            }
            var collected: [DanmakuComment] = []
            var seen = Set<String>()
            // 最大4ページまで（負荷抑制）
            var nextToken: String? = token
            var pagesFetched = 0
            for _ in 0..<4 {
                guard let current = nextToken else { break }
                let page: (comments: [CommentItem],
                           continuation: String?,
                           commentCount: Int64?,
                           sortTokens: CommentSortTokens?)
                do {
                    page = try await api.commentsPage(
                        continuation: current)
                } catch {
                    let nsError = error as NSError
                    Diag.record(
                        Diag.liveChat,
                        "時刻付きコメント取得失敗: "
                            + "\(nsError.domain) \(nsError.code)"
                            + "（\(pagesFetched + 1)ページ目、"
                            + "取得済み\(collected.count)件で打ち切り）")
                    break
                }
                pagesFetched += 1
                for comment in page.comments where !seen.contains(comment.id) {
                    seen.insert(comment.id)
                    if let parsed = Self.parseTimed(comment.text) {
                        collected.append(parsed)
                    }
                }
                nextToken = page.continuation
                if nextToken == nil { break }
            }
            if collected.isEmpty, pagesFetched > 0 {
                Diag.record(
                    Diag.liveChat,
                    "時刻付きコメント0件"
                        + "（\(pagesFetched)ページ取得、"
                        + "時刻付きが無い動画の可能性）")
            }
            guard generation == gen else { return }
            comments = collected.sorted { $0.time < $1.time }
            isLoaded = true
        }
    }

    /// 弾幕OFF時などにポーリングを止める。取得済みコメントは
    /// 残す（再度ONにした時、時刻付きはそのまま使える）
    func stop() {
        generation += 1
        cancelTasks()
        liveQueue = []
    }

    private func cancelTasks() {
        pollTask?.cancel()
        pollTask = nil
        releaseTask?.cancel()
        releaseTask = nil
    }

    /// チャット本文を弾幕用に整える（改行を潰し、長すぎる
    /// ものは切り詰める。空なら nil）
    private static func chatText(_ raw: String) -> String? {
        let text = raw
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return nil }
        return text.count > 80 ? String(text.prefix(80)) : text
    }

    private func assignLane() -> Int {
        let lane = nextLane % max(Settings.danmakuLaneCount, 1)
        nextLane += 1
        return lane
    }

    // MARK: ライブチャット

    private func startLive(continuation: String, videoID: String,
                           generation gen: Int) {
        isLoaded = true
        pollTask = Task { [weak self] in
            var token: String? = continuation
            var firstBatch = true
            while !Task.isCancelled, let current = token {
                guard let self, self.generation == gen else { return }
                if let player = self.player,
                   player.currentVideoID != videoID {
                    self.stop()
                    return
                }
                let result = await self.api.liveChat(continuation: current)
                guard !Task.isCancelled, self.generation == gen else { return }
                self.enqueueLive(result.messages, firstBatch: firstBatch)
                if result.continuation == nil {
                    // 取得失敗も配信終了も同じ形（継続トークン
                    // 無し）で返るため区別できない。ここで
                    // ポーリングが無言停止する
                    Diag.record(
                        Diag.liveChat,
                        "ライブチャット継続トークン無しで"
                            + "ポーリング終了（初回=\(firstBatch)"
                            + " messages=\(result.messages.count)件"
                            + "、取得失敗か配信終了か区別不可）")
                }
                firstBatch = false
                token = result.continuation
                // サーバー指定の間隔を尊重しつつ上下限を付ける
                let waitMs = min(max(result.timeoutMs, 2000), 15000)
                try? await Task.sleep(
                    nanoseconds: UInt64(waitMs) * 1_000_000)
            }
        }
        releaseTask = Task { [weak self] in
            await self?.releaseLoop(videoID: videoID, generation: gen)
        }
    }

    private func enqueueLive(_ messages: [InnerTubeData.LiveChatMessage],
                             firstBatch: Bool) {
        var fresh: [String] = []
        for message in messages where !seenMessageIDs.contains(message.id) {
            seenMessageIDs.insert(message.id)
            if let text = Self.chatText(message.text) {
                fresh.append(text)
            }
        }
        if seenMessageIDs.count > 3000 {
            // 長時間配信で際限なく増やさない。消した分が
            // 再送されても待ち行列の上限で吸収する
            seenMessageIDs.removeAll()
        }
        if firstBatch, fresh.count > 6 {
            // 初回は過去分が塊で返るため直近だけ残す
            fresh = Array(fresh.suffix(6))
        }
        let now = Date()
        liveQueue += fresh.map { QueuedMessage(text: $0, enqueuedAt: now) }
        if liveQueue.count > 48 {
            // 滞留上限。溢れたら古い方から捨てて鮮度を保ち、
            // 混雑配信でも表示流量は間隔制御の上限に収める
            liveQueue.removeFirst(liveQueue.count - 48)
        }
    }

    /// 待ち行列から間隔を空けて1件ずつ流す流量制御。
    /// 待ちが多いほど間隔を詰めるが下限0.35秒
    /// （最大約2.9件/秒）、画面上の同時表示は行数×2まで。
    /// 一時停止中は流さず、古くなった待ちは捨てる
    private func releaseLoop(videoID: String, generation gen: Int) async {
        while !Task.isCancelled {
            guard generation == gen else { return }
            if let player, player.currentVideoID != videoID {
                stop()
                return
            }
            let now = Date()
            liveQueue.removeAll {
                now.timeIntervalSince($0.enqueuedAt) > 12
            }
            guard let player, player.isPlaying, !liveQueue.isEmpty else {
                try? await Task.sleep(nanoseconds: 200_000_000)
                continue
            }
            let duration = Settings.danmakuDuration
            let mediaNow = player.currentTime
            let active = comments.filter {
                $0.time > mediaNow - duration && $0.time <= mediaNow
            }.count
            if active >= Settings.danmakuLaneCount * 2 {
                try? await Task.sleep(nanoseconds: 200_000_000)
                continue
            }
            let item = liveQueue.removeFirst()
            // 巻き戻し等で再生位置が戻っていると時刻順が
            // 崩れるため、表示側の二分探索が成り立つよう
            // 追加後に並び直す
            let outOfOrder = (comments.last?.time ?? 0) > mediaNow
            comments.append(DanmakuComment(time: mediaNow, text: item.text,
                                           lane: assignLane()))
            if outOfOrder {
                comments.sort { $0.time < $1.time }
            }
            if comments.count > 120 {
                comments.removeAll { $0.time < mediaNow - duration - 5 }
            }
            let interval = min(
                max(3.0 / Double(max(liveQueue.count, 1)), 0.35), 1.2)
            try? await Task.sleep(
                nanoseconds: UInt64(interval * 1_000_000_000))
        }
    }

    // MARK: チャットリプレイ

    /// 再生位置の少し先まで先読みし、シーク（前後への大きな
    /// 移動）では初期トークン＋新しい位置で取り直す。
    /// チャット欄（LiveChatView）とは別に取得するため、
    /// 両方表示中は取得が二重になる
    private func startReplay(continuation: String, videoID: String,
                             generation gen: Int) {
        isLoaded = true
        pollTask = Task { [weak self] in
            var token: String? = nil
            var started = false
            var lastPosition: Double = -1
            var endDiagRecorded = false
            while !Task.isCancelled {
                guard let self, self.generation == gen else { return }
                if let player = self.player,
                   player.currentVideoID != videoID {
                    self.stop()
                    return
                }
                let position = self.player?.currentTime ?? 0
                let positionMs = Int64(max(position, 0) * 1000)
                let bufferedEnd = self.comments.last?.time ?? 0
                let seeked = lastPosition >= 0
                    && (position < lastPosition - 10
                        || (position > lastPosition + 10
                            && position > bufferedEnd + 60))
                if !started || seeked {
                    started = true
                    if seeked {
                        self.comments = []
                        self.seenMessageIDs = []
                        endDiagRecorded = false
                    }
                    let result = await self.api.liveChatReplay(
                        continuation: continuation, offsetMs: positionMs)
                    guard !Task.isCancelled, self.generation == gen
                    else { return }
                    self.appendReplay(result.messages)
                    token = result.continuation
                    if token == nil, !endDiagRecorded {
                        endDiagRecorded = true
                        Diag.record(
                            Diag.liveChat,
                            "チャットリプレイ継続トークン無し"
                                + "（開始/シーク時 messages="
                                + "\(result.messages.count)件"
                                + "、取得失敗か末尾か区別不可）")
                    }
                } else if let current = token,
                          bufferedEnd - position < 15 {
                    // 先読みが残り15秒分を切ったら次の塊を取る
                    let result = await self.api.liveChatReplay(
                        continuation: current, offsetMs: positionMs)
                    guard !Task.isCancelled, self.generation == gen
                    else { return }
                    self.appendReplay(result.messages)
                    token = result.continuation
                    if token == nil, !endDiagRecorded {
                        endDiagRecorded = true
                        Diag.record(
                            Diag.liveChat,
                            "チャットリプレイ継続トークン無し"
                                + "（先読み時 messages="
                                + "\(result.messages.count)件"
                                + "、取得失敗か末尾か区別不可）")
                    }
                }
                if self.comments.count > 800 {
                    self.comments.removeAll { $0.time < position - 30 }
                    if self.comments.count > 800 {
                        self.comments.removeFirst(
                            self.comments.count - 800)
                    }
                }
                lastPosition = position
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    private func appendReplay(_ messages: [InnerTubeData.LiveChatMessage]) {
        var fresh: [DanmakuComment] = []
        for message in messages where !seenMessageIDs.contains(message.id) {
            seenMessageIDs.insert(message.id)
            guard let offset = message.offsetMs,
                  let text = Self.chatText(message.text) else { continue }
            fresh.append(DanmakuComment(time: Double(offset) / 1000,
                                        text: text))
        }
        if seenMessageIDs.count > 5000 {
            seenMessageIDs.removeAll()
        }
        guard !fresh.isEmpty else { return }
        fresh.sort { $0.time < $1.time }
        // 同じ秒に集中する分は間引く（最大3件/秒。既存分も
        // 数える）。混雑した配信でも画面が埋まらないように
        var perSecond: [Int: Int] = [:]
        for comment in comments {
            perSecond[Int(comment.time), default: 0] += 1
        }
        var accepted: [DanmakuComment] = []
        for var comment in fresh {
            let second = Int(comment.time)
            let count = perSecond[second, default: 0]
            if count >= 3 { continue }
            perSecond[second] = count + 1
            comment.lane = assignLane()
            accepted.append(comment)
        }
        comments += accepted
        comments.sort { $0.time < $1.time }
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
                result.append(Active(
                    comment: comment,
                    lane: (comment.lane ?? index) % clampedLaneCount,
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
