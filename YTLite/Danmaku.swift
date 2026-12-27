import SwiftUI

/// 弾幕コメント（ニコニコ風）。右から左へ流す。取得元は
/// 時刻付きコメント（通常動画）／ライブチャット（配信中）／
/// チャットリプレイ（配信終了後）の3種。デフォルトOFF、
/// 設定メニューで切替。
struct DanmakuComment: Identifiable {
    let id = UUID()
    var time: Double // 動画内の秒（ライブは流し始めた時点の再生位置）
    var text: String
    /// 画像なし絵文字表示OFF時の本文（画像が引けない
    /// カスタム絵文字を落とした分）。nilならtextと同じ。
    /// 空文字はOFF時に表示しない（絵文字だけのコメント）。
    /// トグル切替で取得済み分も即切り替わるよう両方持つ
    var filteredText: String? = nil
    /// 移動距離の概算用。毎フレームtext.countを数え直さない
    let characterCount: Int
    let filteredCharacterCount: Int
    /// OFF時本文が空白だけか。毎フレームtrimmingCharacters
    /// しないよう生成時に判定しておく
    let filteredIsBlank: Bool
    /// 表示行。チャット由来は追加時に割り当てる（後から配列が
    /// 増減しても行が跳ばない）。時刻付きコメントは nil で、
    /// 表示側が並び順から決める
    var lane: Int? = nil
    /// メンバー（メンバーバッジ付き）かどうか。
    /// ライブチャット／リプレイ由来のみで、表示は緑色。
    /// 時刻付きコメントは判定が無いため常にfalse
    var isMember: Bool = false
    /// スパチャの背景色／文字色（ARGB整数）。スパチャで
    /// なければnil。背景色で色分けし、文字は白／黒にする
    /// （メンバーの緑文字とは被らない）。ライブチャット／
    /// リプレイ由来のみ
    var superChatBackground: UInt32? = nil
    var superChatText: UInt32? = nil

    init(time: Double, text: String,
         filteredText: String? = nil, lane: Int? = nil,
         isMember: Bool = false,
         superChatBackground: UInt32? = nil,
         superChatText: UInt32? = nil) {
        self.time = time
        self.text = text
        self.filteredText = filteredText
        self.characterCount = text.count
        self.filteredCharacterCount =
            (filteredText ?? text).count
        self.filteredIsBlank = (filteredText ?? text)
            .trimmingCharacters(
                in: .whitespacesAndNewlines).isEmpty
        self.lane = lane
        self.isMember = isMember
        self.superChatBackground = superChatBackground
        self.superChatText = superChatText
    }
}

/// ライブチャットの共有ポーリング。
/// 以前は弾幕とチャット欄（LiveChatView）が同じ継続
/// トークンから別々にポーリングし、両方表示中は取得が
/// 二重（最大30回/分×2）になっていた。初期トークンが
/// 同じ購読者は1本のポーリングを共有し、後から参加した
/// 購読者には保持分（直近300件）を初回分として渡す。
/// トップ／すべての切替など初期トークンが違う場合は
/// 別セッションになる。購読者がいなくなったら取得を
/// 止め、保持分と継続トークンだけ10分残して再開に使う
/// （弾幕OFF＋チャット欄を閉じている間は取得しない）。
/// リプレイは下のLiveChatReplayHub
@MainActor
final class LiveChatHub {
    static let shared = LiveChatHub()

    /// (新着メッセージ, 初回分かどうか, 継続トークンが
    /// 無くなって終了したかどうか)
    typealias Handler = ([InnerTubeData.LiveChatMessage],
                         Bool, Bool) -> Void

    private final class Session {
        var token: String?
        var history: [InnerTubeData.LiveChatMessage] = []
        var subscribers: [UUID: Handler] = [:]
        var deliveredFirst = Set<UUID>()
        var task: Task<Void, Never>?
        var retentionTask: Task<Void, Never>?
        /// 停止・再開で古いポーリングの結果を捨てる世代
        var pollGeneration = 0
    }

    private var sessions: [String: Session] = [:]
    private let api = InnerTubeData()

    private init() {}

    func subscribe(initialToken: String,
                   handler: @escaping Handler) -> UUID {
        let id = UUID()
        if let session = sessions[initialToken] {
            session.retentionTask?.cancel()
            session.retentionTask = nil
            session.subscribers[id] = handler
            if !session.history.isEmpty {
                session.deliveredFirst.insert(id)
                handler(session.history, true, false)
            }
            // 自動再購読の待ち中（トークン無し）に
            // 離れて戻った場合は初期トークンへ戻す
            if session.token == nil {
                session.token = initialToken
            }
            // 購読者ゼロで止めていた分を再開する
            if session.subscribers[id] != nil,
               sessions[initialToken] === session,
               session.task == nil
                || session.task?.isCancelled == true {
                startPoll(initialToken: initialToken,
                          session: session)
            }
            return id
        }
        let session = Session()
        session.token = initialToken
        session.subscribers[id] = handler
        sessions[initialToken] = session
        startPoll(initialToken: initialToken, session: session)
        return id
    }

    private func startPoll(initialToken: String,
                           session: Session) {
        session.pollGeneration += 1
        let generation = session.pollGeneration
        session.task = Task { [weak self] in
            await self?.poll(initialToken: initialToken,
                             session: session,
                             generation: generation)
        }
    }

    /// 保持分と継続トークンを捨てて初期トークンから
    /// 取り直す。購読者は残したままポーリングだけ
    /// 再開する（以前はセッションごと消していたため、
    /// チャット欄の再購読に乗らない弾幕側が孤児化し、
    /// 購読中扱いのまま二度と届かなくなっていた。
    /// チャット欄は再購読で新しい購読を足すが、古い
    /// 購読はタスク終了時のunsubscribeで外れる）
    func reset(initialToken: String) {
        guard let session = sessions[initialToken] else { return }
        session.pollGeneration += 1
        session.task?.cancel()
        session.task = nil
        session.retentionTask?.cancel()
        session.retentionTask = nil
        session.history = []
        session.token = initialToken
        if session.subscribers.isEmpty {
            sessions.removeValue(forKey: initialToken)
        } else {
            startPoll(initialToken: initialToken,
                      session: session)
        }
    }

    func unsubscribe(initialToken: String, id: UUID) {
        guard let session = sessions[initialToken],
              session.subscribers.removeValue(forKey: id) != nil
        else { return }
        session.deliveredFirst.remove(id)
        if session.subscribers.isEmpty {
            // 誰も見ていない間は取得しない。保持分と
            // 継続トークンだけ10分残し、再購読で再開する
            session.pollGeneration += 1
            session.task?.cancel()
            session.task = nil
            session.retentionTask?.cancel()
            session.retentionTask = Task {
                [weak self, weak session] in
                // 保持10分は前面にいる間だけ数える。
                // バックグラウンドでは取得も止まるため、
                // 戻ってきた時に保持分をそのまま使える
                var remaining = 600
                while remaining > 0, !Task.isCancelled {
                    // 5秒刻みで数える（1秒ごとの起床を避ける。
                    // 保持時間の精度は数秒ずれても問題ない）
                    try? await Task.sleep(
                        nanoseconds: 5_000_000_000)
                    if AppVisibility.isActive {
                        remaining -= 5
                    }
                }
                guard let self, let session,
                      session.subscribers.isEmpty,
                      self.sessions[initialToken] === session
                else { return }
                self.sessions.removeValue(forKey: initialToken)
            }
        }
    }

    /// 新着だけ保持分へ足して購読者へ配る
    private func deliver(session: Session,
                         messages: [InnerTubeData.LiveChatMessage],
                         ended: Bool) {
        let known = Set(session.history.map(\.id))
        let fresh = messages.filter { !known.contains($0.id) }
        session.history += fresh
        if session.history.count > 300 {
            session.history = Array(session.history.suffix(300))
        }
        for (id, handler) in Array(session.subscribers) {
            let isFirst = !session.deliveredFirst.contains(id)
            if !fresh.isEmpty {
                session.deliveredFirst.insert(id)
            }
            handler(fresh, isFirst, ended)
        }
    }

    private func poll(initialToken: String,
                      session: Session,
                      generation: Int) async {
        var failures = 0
        var restartedFromInitial = false
        var resubscribes = 0
        while !Task.isCancelled,
              session.pollGeneration == generation,
              let current = session.token {
            // バックグラウンドでは取得しない（PiP中も
            // チャットは見えない）。復帰したら即取得し、
            // 古いトークンでも再試行回数を数え直す
            if !AppVisibility.isActive {
                await AppVisibility.waitUntilActive()
                failures = 0
                continue
            }
            let result = await api.liveChat(continuation: current)
            guard !Task.isCancelled,
                  session.pollGeneration == generation
            else { return }
            // 取得失敗で即終了すると読み込み中のまま固まるため、
            // 数回は間隔を空けて同じトークンで再試行する
            if result.continuation == nil, failures < 5 {
                // 継続トークンだけ読めなくても、来た
                // メッセージは捨てずに配る
                if !result.messages.isEmpty {
                    deliver(session: session,
                            messages: result.messages,
                            ended: false)
                }
                failures += 1
                try? await Task.sleep(
                    nanoseconds: UInt64(failures) * 2_000_000_000)
                continue
            }
            if result.continuation != nil {
                failures = 0
                resubscribes = 0
            }
            // 止めている間に継続トークンが古くなった等で
            // 進めなくなったら、初期トークンから1回だけ
            // 取り直す（重複は保持分・購読者側で除かれる）
            if result.continuation == nil, failures >= 5,
               current != initialToken, !restartedFromInitial {
                if !result.messages.isEmpty {
                    deliver(session: session,
                            messages: result.messages,
                            ended: false)
                }
                restartedFromInitial = true
                failures = 0
                session.token = initialToken
                continue
            }
            guard !Task.isCancelled,
                  session.pollGeneration == generation
            else { return }
            session.token = result.continuation
            let ended = result.continuation == nil
            // 取得失敗と配信終了は同じ形で区別できない。
            // 一時的な失敗で止まったままにならないよう、
            // 購読者がいる間は間隔を空けて初期トークン
            // から最大3回だけ自動で取り直す（配信終了
            // 後でも無駄取得はその3回まで）
            if ended, resubscribes < 3,
               !session.subscribers.isEmpty {
                deliver(session: session,
                        messages: result.messages, ended: false)
                resubscribes += 1
                failures = 0
                restartedFromInitial = false
                let waitSec = [30, 45, 60][resubscribes - 1]
                try? await Task.sleep(
                    nanoseconds: UInt64(waitSec) * 1_000_000_000)
                guard !Task.isCancelled,
                      session.pollGeneration == generation,
                      sessions[initialToken] === session,
                      !session.subscribers.isEmpty
                else { return }
                session.token = initialToken
                continue
            }
            deliver(session: session,
                    messages: result.messages, ended: ended)
            if ended {
                if sessions[initialToken] === session {
                    sessions.removeValue(forKey: initialToken)
                }
                return
            }
            // サーバー指定の間隔をそのまま使う（公式方式）。
            // 自前で短くはしないので制限の心配は小さい。
            // 下限は暴走防止の0.5秒だけ
            let custom = UserDefaults.standard.double(
                forKey: Settings.liveChatIntervalKey)
            let waitMs = custom > 0
                ? Int(custom * 1000)
                : min(max(result.timeoutMs, 500), 15000)
            // 待機中にバックグラウンドへ行ったら、復帰時に
            // 残り時間を待たずすぐ取得する
            var waitedMs = 0
            while waitedMs < waitMs, !Task.isCancelled {
                if !AppVisibility.isActive {
                    await AppVisibility.waitUntilActive()
                    failures = 0
                    break
                }
                let chunk = min(500, waitMs - waitedMs)
                try? await Task.sleep(
                    nanoseconds: UInt64(chunk) * 1_000_000)
                waitedMs += chunk
            }
        }
    }
}

/// チャットリプレイの共有取得。以前は弾幕とチャット欄
/// （LiveChatView）が同じ初期トークンから別々に取得し、
/// 両方表示中は取得が二重になっていた。購読者は再生位置
/// の取得方法と受け取り口を渡し、取得は初期トークンごとに
/// 1本だけ回す。シーク（前後への大きな移動）では初期
/// トークン＋新しい位置で取り直し、購読者へリセットを
/// 通知する。後から参加した購読者には保持分を渡す
@MainActor
final class LiveChatReplayHub {
    static let shared = LiveChatReplayHub()

    /// (新着メッセージ, リセットかどうか)。リセット時は
    /// 購読者側の保持分を捨ててから受け取ること
    typealias Handler = ([InnerTubeData.LiveChatMessage],
                         Bool) -> Void

    private final class Session {
        var token: String?
        var history: [InnerTubeData.LiveChatMessage] = []
        var subscribers: [UUID: (position: () -> Double,
                                  handler: Handler)] = [:]
        var task: Task<Void, Never>?
        var started = false
        var lastPosition: Double = -1
        var endDiagRecorded = false
        /// 初回取得が空＋継続トークン無し（取得失敗の
        /// 可能性）だった時の再試行回数と次回時刻
        var emptyRetries = 0
        var nextEmptyRetryAt: Date?
    }

    private var sessions: [String: Session] = [:]
    private let api = InnerTubeData()

    private init() {}

    func subscribe(initialToken: String,
                   position: @escaping () -> Double,
                   handler: @escaping Handler) -> UUID {
        let id = UUID()
        if let session = sessions[initialToken] {
            session.subscribers[id] = (position, handler)
            if !session.history.isEmpty {
                handler(session.history, false)
            }
            return id
        }
        let session = Session()
        session.subscribers[id] = (position, handler)
        sessions[initialToken] = session
        session.task = Task { [weak self] in
            await self?.loop(initialToken: initialToken,
                             session: session)
        }
        return id
    }

    func unsubscribe(initialToken: String, id: UUID) {
        guard let session = sessions[initialToken],
              session.subscribers.removeValue(forKey: id) != nil
        else { return }
        if session.subscribers.isEmpty {
            session.task?.cancel()
            sessions.removeValue(forKey: initialToken)
        }
    }

    private func notify(_ session: Session,
                        _ messages: [InnerTubeData.LiveChatMessage],
                        reset: Bool) {
        // 配信中に購読解除されても安全なよう写しを回す
        for subscriber in Array(session.subscribers.values) {
            subscriber.handler(messages, reset)
        }
    }

    private func loop(initialToken: String,
                      session: Session) async {
        while !Task.isCancelled {
            // バックグラウンドでは取得しない。復帰時は
            // 再生位置の跳びでシーク扱いになり取り直す
            await AppVisibility.waitUntilActive()
            guard sessions[initialToken] === session,
                  !session.subscribers.isEmpty else { return }
            // 購読者は同じ再生位置を見る想定。ずれても
            // 先行している方に合わせて先読みする
            let position = session.subscribers.values
                .map { $0.position() }.max() ?? 0
            let positionMs = Int64(max(position, 0) * 1000)
            let bufferedEnd = session.history.last?.offsetMs ?? 0
            let seeked = session.lastPosition >= 0
                && (position < session.lastPosition - 10
                    || (position > session.lastPosition + 10
                        && positionMs > bufferedEnd + 60_000))
            // 初回取得が失敗（空＋継続トークン無し）した
            // まま固定されないよう、間隔を空けて最大3回
            // 取り直す（本当に末尾・空でも無駄取得は3回まで）
            let retryDue = session.started
                && session.token == nil
                && session.history.isEmpty
                && session.emptyRetries < 3
                && (session.nextEmptyRetryAt.map {
                    Date() >= $0
                } ?? false)
            if !session.started || seeked || retryDue {
                session.started = true
                if seeked {
                    session.endDiagRecorded = false
                    session.emptyRetries = 0
                    session.nextEmptyRetryAt = nil
                }
                let result = await api.liveChatReplay(
                    continuation: initialToken,
                    offsetMs: positionMs)
                guard !Task.isCancelled,
                      sessions[initialToken] === session
                else { return }
                var seen = Set<String>()
                session.history = result.messages.filter {
                    seen.insert($0.id).inserted
                }.sorted {
                    ($0.offsetMs ?? 0) < ($1.offsetMs ?? 0)
                }
                session.token = result.continuation
                if result.continuation == nil,
                   result.messages.isEmpty {
                    session.emptyRetries += 1
                    let waitSec = [15.0, 30.0, 60.0][
                        min(session.emptyRetries, 3) - 1]
                    session.nextEmptyRetryAt =
                        Date().addingTimeInterval(waitSec)
                } else {
                    session.emptyRetries = 0
                    session.nextEmptyRetryAt = nil
                }
                recordEndDiagIfNeeded(session,
                                      count: result.messages.count)
                notify(session, session.history, reset: true)
            } else if let current = session.token,
                      bufferedEnd - positionMs < 15_000 {
                // 先読みが残り15秒分を切ったら次の塊を取る
                let result = await api.liveChatReplay(
                    continuation: current, offsetMs: positionMs)
                guard !Task.isCancelled,
                      sessions[initialToken] === session
                else { return }
                let known = Set(session.history.map(\.id))
                let fresh = result.messages.filter {
                    !known.contains($0.id)
                }
                session.history += fresh
                session.history.sort {
                    ($0.offsetMs ?? 0) < ($1.offsetMs ?? 0)
                }
                if session.history.count > 600 {
                    session.history = Array(
                        session.history.suffix(600))
                }
                session.token = result.continuation
                recordEndDiagIfNeeded(session,
                                      count: result.messages.count)
                if !fresh.isEmpty {
                    notify(session, fresh, reset: false)
                }
            }
            session.lastPosition = position
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
    }

    private func recordEndDiagIfNeeded(_ session: Session,
                                       count: Int) {
        guard session.token == nil, !session.endDiagRecorded
        else { return }
        session.endDiagRecorded = true
        Diag.record(
            Diag.liveChat,
            "チャットリプレイ継続トークン無し"
                + "（messages=\(count)件"
                + "、取得失敗か末尾か区別不可）")
    }
}

@MainActor
final class DanmakuController: ObservableObject {
    @Published private(set) var comments: [DanmakuComment] = []

    private let api = InnerTubeData()
    private var loadedVideoID: String?

    private enum Source {
        case none
        case timedComments
        case liveChat
        case chatReplay
    }
    private var loadedSource: Source = .none
    /// 時刻付きコメントの取得が完了したか。取得中に
    /// stopされた分を「取得済み」として固定しないため
    private var timedLoadCompleted = false
    /// 動画切替・停止で古い取得タスクの結果を捨てるための世代
    private var generation = 0
    private var pollTask: Task<Void, Never>?
    private var releaseTask: Task<Void, Never>?
    /// ライブチャット共有ポーリングの購読（チャット欄と共有）
    private var liveSubscription: (token: String, id: UUID)?
    /// 継続トークン終了を受けたか。購読登録前に終了が
    /// 届いた場合も、後から購読を残さないため
    private var liveEnded = false
    /// チャットリプレイ共有取得の購読（チャット欄と共有）
    private var replaySubscription: (token: String, id: UUID)?
    /// ライブの流し始め位置・一時停止判定と、リプレイの
    /// 再生位置同期に使う
    private weak var player: PlayerController?

    /// ライブチャットの待ち行列。ポーリングは数秒分の
    /// メッセージが塊で返るため、そのまま流すと一気に
    /// 画面を埋める。キューに入れて間隔を空けて1件ずつ流す
    private struct QueuedMessage {
        var text: String
        var filteredText: String?
        var isMember: Bool
        var superChatBackground: UInt32?
        var superChatText: UInt32?
        var enqueuedAt: Date
    }
    private var liveQueue: [QueuedMessage] = []
    private var seenMessageIDs = Set<String>()
    /// 既読IDの到着順（LRU）。上限超過で全消しすると
    /// 再送分が重複弾幕になるため、古い方から落とす
    private var seenMessageOrder: [String] = []

    /// 未読なら既読にしてtrue。既読集合は直近3000件だけ
    /// 保持し、溢れたら古い1000件を落とす
    private func markSeen(_ id: String) -> Bool {
        guard seenMessageIDs.insert(id).inserted else {
            return false
        }
        seenMessageOrder.append(id)
        if seenMessageOrder.count > 3000 {
            let drop = seenMessageOrder.count - 2000
            for old in seenMessageOrder.prefix(drop) {
                seenMessageIDs.remove(old)
            }
            seenMessageOrder.removeFirst(drop)
        }
        return true
    }

    private func resetSeen() {
        seenMessageIDs = []
        seenMessageOrder = []
    }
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
            if source == .timedComments || pollTask != nil
                || liveSubscription != nil
                || replaySubscription != nil { return }
        }
        generation += 1
        let gen = generation
        cancelTasks()
        loadedVideoID = videoID
        loadedSource = source
        timedLoadCompleted = false
        self.player = player
        comments = []
        liveQueue = []
        resetSeen()
        nextLane = 0

        switch source {
        case .none:
            // トークンがどれも無いと弾幕は無言で出ない
            Diag.record(
                Diag.liveChat,
                "弾幕取得元なし（liveChat/timed/fallback"
                    + "トークン全て無し）→ 表示なし")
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
                return
            }
            var collected: [DanmakuComment] = []
            var seen = Set<String>()
            var fetchFailed = false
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
                    fetchFailed = true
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
                // ページ内で対応を覚えてから判定する
                // （画像付き断片が後のコメントにあっても
                // ショートカットだけの分を落とさない）
                for comment in page.comments {
                    EmojiImageStore.shared
                        .learnShortcuts(comment.segments)
                }
                for comment in page.comments where !seen.contains(comment.id) {
                    seen.insert(comment.id)
                    if let parsed = Self.parseTimed(comment.text) {
                        if let filteredRaw = Self.filteredRawText(
                            segments: comment.segments) {
                            // 時刻判定は通常本文側で済んでいる。
                            // 落とした側も同じ時刻で本文だけ
                            // 差し替える（時刻表記は通常テキスト
                            // 断片なので落ちない）
                            collected.append(DanmakuComment(
                                time: parsed.time,
                                text: parsed.text,
                                filteredText: Self
                                    .parseTimed(filteredRaw)?
                                    .text ?? ""))
                        } else {
                            collected.append(parsed)
                        }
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
            timedLoadCompleted = true
            comments = collected.sorted { $0.time < $1.time }
            if fetchFailed, collected.isEmpty {
                // 何も取れていないのに「取得済み」として
                // 固定しない。次回load（弾幕ONし直し等）で
                // 再取得できるようloadedを戻す。一部でも
                // 取れていればその分を保持し、再取得で
                // 消したり重複させたりしない
                loadedVideoID = nil
                loadedSource = .none
            }
        }
    }

    /// 弾幕OFF時などにポーリングを止める。取得済みコメントは
    /// 残す（再度ONにした時、時刻付きはそのまま使える）
    func stop() {
        generation += 1
        cancelTasks()
        liveQueue = []
        if loadedSource == .timedComments, !timedLoadCompleted {
            // 取得完了前に止めた分は取得済みにしない
            // （次回ONで取り直す）
            loadedVideoID = nil
            loadedSource = .none
        }
    }

    private func cancelTasks() {
        pollTask?.cancel()
        pollTask = nil
        releaseTask?.cancel()
        releaseTask = nil
        if let liveSubscription {
            LiveChatHub.shared.unsubscribe(
                initialToken: liveSubscription.token,
                id: liveSubscription.id)
            self.liveSubscription = nil
        }
        if let replaySubscription {
            LiveChatReplayHub.shared.unsubscribe(
                initialToken: replaySubscription.token,
                id: replaySubscription.id)
            self.replaySubscription = nil
        }
    }

    /// 標準絵文字のショートカット表記→実絵文字。
    /// 弾幕は平文表示のため、断片が無い平文形式や
    /// 時刻付きコメントで :star: 等のまま来た分を
    /// 絵文字文字に置換する（絵文字run由来の分は
    /// 解析側で実絵文字になっている）。カスタム絵文字の
    /// ショートカット（:_名前:等）は対象外で、未知の
    /// 表記はそのまま残す
    private static let standardEmojiShortcuts:
        [String: String] = [
        "star": "⭐", "glowing_star": "🌟",
        "star2": "🌟", "sparkles": "✨",
        "dizzy": "💫", "boom": "💥", "fire": "🔥",
        "heart": "❤️", "red_heart": "❤️",
        "broken_heart": "💔", "two_hearts": "💕",
        "sparkling_heart": "💖", "heartpulse": "💗",
        "heartbeat": "💓", "revolving_hearts": "💞",
        "cupid": "💘", "love_letter": "💌",
        "blue_heart": "💙", "green_heart": "💚",
        "yellow_heart": "💛", "purple_heart": "💜",
        "black_heart": "🖤", "white_heart": "🤍",
        "orange_heart": "🧡", "brown_heart": "🤎",
        "pink_heart": "🩷", "light_blue_heart": "🩵",
        "grey_heart": "🩶", "gray_heart": "🩶",
        "grinning": "😀", "smiley": "😃",
        "smile": "😄", "grin": "😁",
        "laughing": "😆", "satisfied": "😆",
        "sweat_smile": "😅", "rofl": "🤣",
        "joy": "😂", "slightly_smiling_face": "🙂",
        "upside_down_face": "🙃", "wink": "😉",
        "blush": "😊", "innocent": "😇",
        "smiling_face_with_hearts": "🥰",
        "heart_eyes": "😍", "star_struck": "🤩",
        "kissing_heart": "😘", "kissing": "😗",
        "relaxed": "☺️", "yum": "😋",
        "stuck_out_tongue": "😛",
        "stuck_out_tongue_winking_eye": "😜",
        "zany_face": "🤪",
        "stuck_out_tongue_closed_eyes": "😝",
        "money_mouth_face": "🤑", "hugs": "🤗",
        "face_with_hand_over_mouth": "🤭",
        "shushing_face": "🤫", "thinking": "🤔",
        "zipper_mouth_face": "🤐",
        "raised_eyebrow": "🤨", "neutral_face": "😐",
        "expressionless": "😑", "no_mouth": "😶",
        "smirk": "😏", "unamused": "😒",
        "roll_eyes": "🙄", "grimacing": "😬",
        "lying_face": "🤥", "relieved": "😌",
        "pensive": "😔", "sleepy": "😪",
        "drooling_face": "🤤", "sleeping": "😴",
        "mask": "😷", "face_with_thermometer": "🤒",
        "face_with_head_bandage": "🤕",
        "nauseated_face": "🤢", "vomiting_face": "🤮",
        "sneezing_face": "🤧", "hot_face": "🥵",
        "cold_face": "🥶", "woozy_face": "🥴",
        "dizzy_face": "😵", "exploding_head": "🤯",
        "cowboy_hat_face": "🤠", "partying_face": "🥳",
        "sunglasses": "😎", "nerd_face": "🤓",
        "monocle_face": "🧐", "confused": "😕",
        "worried": "😟", "slightly_frowning_face": "🙁",
        "frowning_face": "☹️", "open_mouth": "😮",
        "hushed": "😯", "astonished": "😲",
        "flushed": "😳", "pleading_face": "🥺",
        "frowning": "😦", "anguished": "😧",
        "fearful": "😨", "cold_sweat": "😰",
        "disappointed_relieved": "😥", "cry": "😢",
        "sob": "😭", "scream": "😱",
        "confounded": "😖", "persevere": "😣",
        "disappointed": "😞", "sweat": "😓",
        "weary": "😩", "tired_face": "😫",
        "yawning_face": "🥱", "triumph": "😤",
        "rage": "😡", "angry": "😠",
        "cursing_face": "🤬", "smiling_imp": "😈",
        "imp": "👿", "skull": "💀", "poop": "💩",
        "shit": "💩", "clown_face": "🤡",
        "japanese_ogre": "👹", "japanese_goblin": "👺",
        "ghost": "👻", "alien": "👽",
        "space_invader": "👾", "robot": "🤖",
        "smiley_cat": "😺", "heart_eyes_cat": "😻",
        "crying_cat_face": "😿", "scream_cat": "🙀",
        "wave": "👋", "raised_back_of_hand": "🤚",
        "raised_hand_with_fingers_splayed": "🖐️",
        "hand": "✋", "raised_hand": "✋",
        "vulcan_salute": "🖖", "ok_hand": "👌",
        "pinched_fingers": "🤌", "pinching_hand": "🤏",
        "v": "✌️", "crossed_fingers": "🤞",
        "love_you_gesture": "🤟", "metal": "🤘",
        "call_me_hand": "🤙", "point_left": "👈",
        "point_right": "👉", "point_up": "👆",
        "point_up_2": "👆", "point_down": "👇",
        "middle_finger": "🖕", "thumbsup": "👍",
        "+1": "👍", "thumbsdown": "👎", "-1": "👎",
        "fist": "👊", "facepunch": "👊", "punch": "👊",
        "fist_left": "🤛", "fist_right": "🤜",
        "clap": "👏", "raised_hands": "🙌",
        "palms_up_together": "🤲", "handshake": "🤝",
        "pray": "🙏", "writing_hand": "✍️",
        "nail_care": "💅", "selfie": "🤳",
        "muscle": "💪", "eyes": "👀", "eye": "👁️",
        "tongue": "👅", "lips": "👄",
        "100": "💯", "anger": "💢",
        "speech_balloon": "💬", "thought_balloon": "💭",
        "zzz": "💤", "musical_note": "🎵",
        "notes": "🎶", "tada": "🎉",
        "confetti_ball": "🎊", "balloon": "🎈",
        "gift": "🎁", "trophy": "🏆",
        "sports_medal": "🏅", "crown": "👑",
        "gem": "💎", "moneybag": "💰",
        "dollar": "💵", "yen": "💴", "bulb": "💡",
        "bomb": "💣", "knife": "🔪", "gun": "🔫",
        "camera": "📷", "video_camera": "📹",
        "tv": "📺", "computer": "💻", "iphone": "📱",
        "phone": "☎️", "email": "📧", "lock": "🔒",
        "key": "🔑", "hammer": "🔨", "wrench": "🔧",
        "gear": "⚙️", "link": "🔗", "scissors": "✂️",
        "pencil": "✏️", "memo": "📝", "book": "📖",
        "newspaper": "📰", "calendar": "📅",
        "chart_with_upwards_trend": "📈",
        "chart_with_downwards_trend": "📉",
        "sunny": "☀️", "cloud": "☁️",
        "umbrella": "☂️", "snowman": "☃️",
        "snowflake": "❄️", "zap": "⚡",
        "droplet": "💧", "ocean": "🌊",
        "earth_americas": "🌎", "rainbow": "🌈",
        "cherry_blossom": "🌸", "rose": "🌹",
        "sunflower": "🌻", "tulip": "🌷",
        "seedling": "🌱", "evergreen_tree": "🌲",
        "palm_tree": "🌴", "cactus": "🌵",
        "maple_leaf": "🍁", "fallen_leaf": "🍂",
        "leaves": "🍃", "cat": "🐱", "dog": "🐶",
        "mouse": "🐭", "hamster": "🐹",
        "rabbit": "🐰", "fox_face": "🦊",
        "bear": "🐻", "panda_face": "🐼",
        "koala": "🐨", "tiger": "🐯", "lion": "🦁",
        "cow": "🐮", "pig": "🐷", "frog": "🐸",
        "monkey_face": "🐵", "see_no_evil": "🙈",
        "hear_no_evil": "🙉", "speak_no_evil": "🙊",
        "chicken": "🐔", "penguin": "🐧",
        "bird": "🐦", "fish": "🐟", "whale": "🐳",
        "butterfly": "🦋", "bee": "🐝", "bug": "🐛",
        "apple": "🍎", "green_apple": "🍏",
        "banana": "🍌", "grapes": "🍇",
        "strawberry": "🍓", "peach": "🍑",
        "cherries": "🍒", "pizza": "🍕",
        "hamburger": "🍔", "fries": "🍟",
        "ramen": "🍜", "sushi": "🍣", "bento": "🍱",
        "rice": "🍚", "curry": "🍛", "cake": "🍰",
        "birthday": "🎂", "candy": "🍬",
        "chocolate_bar": "🍫", "coffee": "☕",
        "tea": "🍵", "beer": "🍺", "beers": "🍻",
        "wine_glass": "🍷", "sake": "🍶",
    ]

    /// 既知の標準絵文字ショートカット（:star:等）を
    /// 実絵文字に置換する。連結（:star::glowing_star:）
    /// にも効く。未知の表記・時刻・URL等はそのまま
    private static func replacingStandardEmojiShortcuts(
        _ text: String) -> String {
        guard text.contains(":") else { return text }
        var result = ""
        result.reserveCapacity(text.count)
        var index = text.startIndex
        while index < text.endIndex {
            if text[index] == ":" {
                let nameStart = text.index(after: index)
                var nameEnd = nameStart
                while nameEnd < text.endIndex
                    && (text[nameEnd].isASCII
                        && (text[nameEnd].isLetter
                            || text[nameEnd].isNumber
                            || text[nameEnd] == "_"
                            || text[nameEnd] == "+"
                            || text[nameEnd] == "-")) {
                    nameEnd = text.index(after: nameEnd)
                }
                if nameEnd > nameStart,
                   nameEnd < text.endIndex,
                   text[nameEnd] == ":",
                   let emoji = standardEmojiShortcuts[
                       String(text[nameStart..<nameEnd])] {
                    result += emoji
                    index = text.index(after: nameEnd)
                    continue
                }
            }
            result.append(text[index])
            index = text.index(after: index)
        }
        return result
    }

    /// チャット本文を弾幕用に整える（改行を潰し、標準
    /// 絵文字ショートカットを実絵文字にし、長すぎる
    /// ものは切り詰める。空なら nil）
    private static func chatText(_ raw: String) -> String? {
        let text = replacingStandardEmojiShortcuts(
            raw.replacingOccurrences(of: "\n", with: " "))
            .trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return nil }
        return text.count > 80 ? String(text.prefix(80)) : text
    }

    /// 画像なし絵文字表示OFF時の本文（整形前）。判定は
    /// チャット／コメントと同じで、EmojiImageStoreで
    /// 画像URLが引ける分（自身のURL・学習済み
    /// ショートカット）と既知ショートカット連結は残し、
    /// isCustomEmojiでURLが引けない分（□・未知
    /// ショートカット表記になる分）だけ落とす。
    /// 落とす分が無ければ nil（通常本文と同じ）。
    /// 平文形式（断片なし）はチャット側と同じく対象外
    private static func filteredRawText(
        segments: [EmojiTextSegment]) -> String? {
        guard !segments.isEmpty else { return nil }
        let store = EmojiImageStore.shared
        var dropped = false
        var result = ""
        for segment in segments {
            if store.resolvedURL(for: segment) == nil,
               store.splitKnownShortcuts(segment.text) != nil {
                result += segment.text
            } else if segment.isCustomEmoji,
                      store.resolvedURL(for: segment) == nil {
                dropped = true
            } else {
                result += segment.text
            }
        }
        return dropped ? result : nil
    }

    /// OFF時本文を弾幕用に整える。落とす分が無ければ
    /// nil、落として空になったら空文字（OFF時非表示）
    private static func filteredText(
        segments: [EmojiTextSegment]) -> String? {
        filteredRawText(segments: segments)
            .map { chatText($0) ?? "" }
    }

    /// スパチャの背景色／文字色（ARGB整数）。応答の
    /// 公式色指定（body→headerの順）を優先し、色情報が
    /// 無い時だけ金額帯から公式の色を判定する。文字色が
    /// 無ければ表示側が背景の明るさで白／黒を選ぶ
    private static func superChatColors(
        _ message: InnerTubeData.LiveChatMessage
    ) -> (background: UInt32, text: UInt32?)? {
        guard let paid = message.superChat else { return nil }
        let text = paid.bodyText ?? paid.headerText
        if let background = paid.bodyBackground
            ?? paid.headerBackground {
            return (background, text)
        }
        return (tierBackground(amount: paid.amount), text)
    }

    /// 金額帯→公式のスパチャ色。円表示は円の帯、
    /// それ以外（ドル等）はドルの帯で見る
    private static func tierBackground(amount: String) -> UInt32 {
        let digits = amount.filter {
            $0.isNumber || $0 == "." || $0 == ","
        }.replacingOccurrences(of: ",", with: "")
        let value = Double(digits) ?? 0
        let isYen = amount.contains("¥") || amount.contains("￥")
            || amount.contains("円") || amount.contains("JPY")
        // 青／水色／緑／黄／橙／マゼンタ／赤
        let colors: [UInt32] = [
            0xFF1565C0, 0xFF00B8D4, 0xFF00BFA5, 0xFFFFCA28,
            0xFFF57C00, 0xFFC2185B, 0xFFD00000,
        ]
        let thresholds: [Double] = isYen
            ? [200, 500, 1000, 2000, 5000, 10000]
            : [2, 5, 10, 20, 50, 100]
        var index = 0
        while index < thresholds.count,
              value >= thresholds[index] {
            index += 1
        }
        return colors[index]
    }

    private func assignLane() -> Int {
        let lane = nextLane % max(Settings.danmakuLaneCount, 1)
        nextLane += 1
        return lane
    }

    // MARK: ライブチャット

    private func startLive(continuation: String, videoID: String,
                           generation gen: Int) {
        liveEnded = false
        // チャット欄と共有ポーリングする（両方表示中の
        // 二重取得を止める）。後から参加した場合は保持分が
        // 初回分として渡り、直近だけ流す従来処理に乗る
        let id = LiveChatHub.shared.subscribe(
            initialToken: continuation
        ) { [weak self] messages, isFirst, ended in
            guard let self, self.generation == gen else { return }
            if let player = self.player,
               player.currentVideoID != videoID {
                self.stop()
                return
            }
            self.enqueueLive(messages, firstBatch: isFirst)
            if ended {
                // 取得失敗も配信終了も同じ形（継続トークン
                // 無し）で返るため区別できない。購読を片付け、
                // 同一動画の再読み込みで再開できるようにする
                // （待ち行列はreleaseLoopが流し切って止まる）
                self.liveEnded = true
                if let sub = self.liveSubscription {
                    LiveChatHub.shared.unsubscribe(
                        initialToken: sub.token, id: sub.id)
                    self.liveSubscription = nil
                }
                Diag.record(
                    Diag.liveChat,
                    "ライブチャット継続トークン無しで"
                        + "ポーリング終了（初回=\(isFirst)"
                        + " messages=\(messages.count)件"
                        + "、取得失敗か配信終了か区別不可）")
            }
        }
        // 保持分の初回配信中に停止された場合は購読を残さない
        guard generation == gen else {
            LiveChatHub.shared.unsubscribe(
                initialToken: continuation, id: id)
            return
        }
        if liveEnded {
            // 登録前に終了が届いていた分も購読を残さない
            LiveChatHub.shared.unsubscribe(
                initialToken: continuation, id: id)
        } else {
            liveSubscription = (token: continuation, id: id)
        }
        releaseTask = Task { [weak self] in
            await self?.releaseLoop(videoID: videoID, generation: gen)
        }
    }

    private func enqueueLive(_ messages: [InnerTubeData.LiveChatMessage],
                             firstBatch: Bool) {
        let unseen = messages.filter { markSeen($0.id) }
        // 塊の中で対応を覚えてから判定する
        for message in unseen {
            EmojiImageStore.shared
                .learnShortcuts(message.segments)
        }
        var fresh: [(text: String, filteredText: String?,
                     isMember: Bool,
                     superChatBackground: UInt32?,
                     superChatText: UInt32?)] = []
        for message in unseen {
            if let text = Self.chatText(message.text) {
                let colors = Self.superChatColors(message)
                fresh.append((
                    text,
                    Self.filteredText(segments: message.segments),
                    message.isMember,
                    colors?.background, colors?.text))
            }
        }
        if firstBatch, fresh.count > 6 {
            // 初回は過去分が塊で返るため直近だけ残す
            fresh = Array(fresh.suffix(6))
        }
        let now = Date()
        liveQueue += fresh.map {
            QueuedMessage(text: $0.text,
                          filteredText: $0.filteredText,
                          isMember: $0.isMember,
                          superChatBackground: $0.superChatBackground,
                          superChatText: $0.superChatText,
                          enqueuedAt: now)
        }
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
            // バックグラウンドでは流さない（古い待ちは
            // 復帰時に12秒超として捨てられる）
            await AppVisibility.waitUntilActive()
            guard generation == gen else { return }
            if let player, player.currentVideoID != videoID {
                stop()
                return
            }
            let now = Date()
            liveQueue.removeAll {
                now.timeIntervalSince($0.enqueuedAt) > 12
            }
            // 継続トークン終了後は待ち行列を流し切ったら止まる
            // （空キューで200ms確認を続けない）
            if liveEnded, liveQueue.isEmpty { return }
            guard let player, player.isPlaying, !liveQueue.isEmpty else {
                // 一時停止中・待ち無しは起床を粗くする
                // （再開・新着の反映は最大0.5秒遅れるだけ）
                try? await Task.sleep(nanoseconds: 500_000_000)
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
            comments.append(DanmakuComment(
                time: mediaNow, text: item.text,
                filteredText: item.filteredText,
                lane: assignLane(),
                isMember: item.isMember,
                superChatBackground: item.superChatBackground,
                superChatText: item.superChatText))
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

    /// 取得はチャット欄（LiveChatView）と共有する
    /// （LiveChatReplayHub）。シーク時の取り直しは
    /// リセット通知で受け、保持分を捨ててから取り込む
    private func startReplay(continuation: String, videoID: String,
                             generation gen: Int) {
        let id = LiveChatReplayHub.shared.subscribe(
            initialToken: continuation,
            position: { [weak self] in
                self?.player?.currentTime ?? 0
            }
        ) { [weak self] messages, isReset in
            guard let self, self.generation == gen else { return }
            if isReset {
                self.comments = []
                self.resetSeen()
            }
            self.appendReplay(messages)
        }
        // 保持分の初回配信中に停止された場合は購読を残さない
        guard generation == gen else {
            LiveChatReplayHub.shared.unsubscribe(
                initialToken: continuation, id: id)
            return
        }
        replaySubscription = (token: continuation, id: id)
        // 取得はハブ側。こちらは動画切替の検知と保持分の
        // 掃除だけを回す
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.generation == gen else { return }
                await AppVisibility.waitUntilActive()
                guard self.generation == gen else { return }
                if let player = self.player,
                   player.currentVideoID != videoID {
                    self.stop()
                    return
                }
                let position = self.player?.currentTime ?? 0
                if self.comments.count > 800 {
                    self.comments.removeAll { $0.time < position - 30 }
                    if self.comments.count > 800 {
                        self.comments.removeFirst(
                            self.comments.count - 800)
                    }
                }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    private func appendReplay(_ messages: [InnerTubeData.LiveChatMessage]) {
        let unseen = messages.filter { markSeen($0.id) }
        // 塊の中で対応を覚えてから判定する
        for message in unseen {
            EmojiImageStore.shared
                .learnShortcuts(message.segments)
        }
        var fresh: [DanmakuComment] = []
        for message in unseen {
            guard let offset = message.offsetMs,
                  let text = Self.chatText(message.text) else { continue }
            let colors = Self.superChatColors(message)
            fresh.append(DanmakuComment(
                time: Double(offset) / 1000,
                text: text,
                filteredText: Self.filteredText(
                    segments: message.segments),
                isMember: message.isMember,
                superChatBackground: colors?.background,
                superChatText: colors?.text))
        }
        guard !fresh.isEmpty else { return }
        fresh.sort { $0.time < $1.time }
        // 同じ秒に集中する分は間引く（最大3件/秒。既存分も
        // 数える）。混雑した配信でも画面が埋まらないように。
        // 既存分の集計は新規分の時刻範囲だけに絞る
        // （追加のたびに全件を数え直さない）
        var perSecond: [Int: Int] = [:]
        if let first = fresh.first, let last = fresh.last {
            let loSecond = Int(first.time)
            let hiSecond = Int(last.time)
            for comment in comments
            where Int(comment.time) >= loSecond
                && Int(comment.time) <= hiSecond {
                perSecond[Int(comment.time), default: 0] += 1
            }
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
        // 既存・新規とも時刻順のため、全体を並び直さず
        // マージする（追加のたびの全件ソートを避ける）
        var merged: [DanmakuComment] = []
        merged.reserveCapacity(comments.count + accepted.count)
        var existingIndex = 0
        var acceptedIndex = 0
        while existingIndex < comments.count,
              acceptedIndex < accepted.count {
            if comments[existingIndex].time
                <= accepted[acceptedIndex].time {
                merged.append(comments[existingIndex])
                existingIndex += 1
            } else {
                merged.append(accepted[acceptedIndex])
                acceptedIndex += 1
            }
        }
        merged += comments[existingIndex...]
        merged += accepted[acceptedIndex...]
        comments = merged
    }

    /// 時刻付きコメントの正規表現（毎回コンパイルしない）。
    /// 秒は00〜59、時:分:秒の分も00〜59に限り、数字や
    /// コロンに隣接する並び（比率・版数・IP等）は拾わない。
    /// 分:秒の分は90:00のような表記があるため2桁まで許す
    private static let timedRegex = try? NSRegularExpression(
        pattern: "(?<![0-9:])(?:(\\d{1,3}):([0-5]\\d)"
            + "|(\\d{1,2})):([0-5]\\d)(?![0-9:])")

    /// "12:34 ここ好き" / "1:02:03 ..." 形式から時刻と本文を抜く
    static func parseTimed(_ text: String) -> DanmakuComment? {
        guard let regex = timedRegex,
              let match = regex.firstMatch(
                in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range, in: text) else { return nil }

        func group(_ index: Int) -> Int {
            guard index < match.numberOfRanges,
                  let r = Range(match.range(at: index), in: text) else { return 0 }
            return Int(text[r]) ?? 0
        }
        // (時, 分, 秒) か (分, 秒) のどちらかで入る
        let seconds = group(1) * 3600
            + (group(2) + group(3)) * 60 + group(4)
        var body = text
        body.removeSubrange(range)
        body = replacingStandardEmojiShortcuts(body)
            .trimmingCharacters(in: CharacterSet(charactersIn: " 　-–—:："))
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
    /// 画像なし絵文字表示。OFFの間は取得済み分も
    /// filteredText側で流す（切替が即効く）
    @AppStorage(Settings.imagelessEmojiKey)
    private var imagelessEmojiOn = true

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
                        DanmakuTextView(
                            text: item.text,
                            fontSize: clampedFontSize,
                            isMember: item.comment.isMember,
                            superChatBackground:
                                item.comment.superChatBackground,
                            superChatText:
                                item.comment.superChatText)
                            .equatable()
                            .opacity(clampedOpacity)
                            .offset(x: xPosition(for: item,
                                                 width: geo.size.width)
                                - (item.comment.superChatBackground
                                    == nil ? 4 : 8),
                                    y: CGFloat(item.lane)
                                        * CGFloat(clampedFontSize + 7) + 3)
                    }
                }
            }
        }
        .clipped()
        // 流れるコメントはVoiceOverで辿れないため対象外にする
        // （コメント本文はコメント欄側で読める）
        .accessibilityHidden(true)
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
        /// トグルに応じた表示本文とその文字数
        var text: String
        var characterCount: Int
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
            let currentIndex = index
            index += 1
            let elapsed = now - comment.time
            guard elapsed >= 0, elapsed < clampedDuration
            else { continue }
            let text = imagelessEmojiOn
                ? comment.text
                : (comment.filteredText ?? comment.text)
            // OFFで絵文字だけ落ちて空（空白だけ含む）に
            // なった分は出さない（判定は生成時に済ませてある）
            guard imagelessEmojiOn || !comment.filteredIsBlank
            else { continue }
            result.append(Active(
                comment: comment,
                lane: (comment.lane ?? currentIndex)
                    % clampedLaneCount,
                progress: elapsed / clampedDuration,
                text: text,
                characterCount: imagelessEmojiOn
                    ? comment.characterCount
                    : comment.filteredCharacterCount))
        }
        return result
    }

    private func xPosition(for item: Active, width: CGFloat) -> CGFloat {
        // 右端の外から左端の外へ等速移動（文字幅は概算）
        let textWidth = CGFloat(item.characterCount)
            * CGFloat(clampedFontSize + 1)
            + (item.comment.superChatBackground == nil ? 0 : 8)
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
    /// メンバーは緑色。チャット欄のメンバー名と
    /// 同じ色相で、映像上でも読めるよう明るめにする
    let isMember: Bool
    /// スパチャの背景色／文字色（ARGB整数）。背景色が
    /// あれば角丸の帯を敷き、文字は指定色（無ければ
    /// 背景の明るさで白／黒）にする。メンバーでも
    /// 緑文字にはせず、背景色で区別する
    let superChatBackground: UInt32?
    let superChatText: UInt32?

    private func argbColor(_ value: UInt32) -> Color {
        let alpha = Double((value >> 24) & 0xFF) / 255
        return Color(
            red: Double((value >> 16) & 0xFF) / 255,
            green: Double((value >> 8) & 0xFF) / 255,
            blue: Double(value & 0xFF) / 255,
            opacity: alpha == 0 ? 1 : alpha)
    }

    private var textColor: Color {
        guard let background = superChatBackground else {
            return isMember
                ? Color(red: 0.30, green: 0.85, blue: 0.38)
                : .white
        }
        if let superChatText {
            return argbColor(superChatText)
        }
        let luminance = (0.299 * Double((background >> 16) & 0xFF)
            + 0.587 * Double((background >> 8) & 0xFF)
            + 0.114 * Double(background & 0xFF)) / 255
        return luminance > 0.4 ? .black : .white
    }

    var body: some View {
        Text(text)
            .font(.system(size: fontSize, weight: .bold))
            .foregroundColor(textColor)
            .shadow(color: superChatBackground == nil
                        ? .black : .clear,
                    radius: 1.5, x: 1, y: 1)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal,
                     superChatBackground == nil ? 4 : 8)
            .padding(.vertical, 3)
            .background(
                RoundedRectangle(
                    cornerRadius: CGFloat(fontSize) / 2 + 3)
                    .fill(superChatBackground.map {
                        argbColor($0)
                    } ?? .clear))
            .drawingGroup()
    }
}
