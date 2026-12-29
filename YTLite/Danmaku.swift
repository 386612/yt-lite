import SwiftUI
import UIKit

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
    /// 絵文字画像付き表示用の断片（無ければ平文表示）。
    /// 画像化できる断片は表示幅が絵文字1個分になるため、
    /// 移動距離の概算も断片から数える
    var segments: [EmojiTextSegment] = []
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
         filteredText: String? = nil,
         segments: [EmojiTextSegment] = [],
         lane: Int? = nil,
         isMember: Bool = false,
         superChatBackground: UInt32? = nil,
         superChatText: UInt32? = nil) {
        self.time = time
        self.text = text
        self.filteredText = filteredText
        self.segments = segments
        if segments.isEmpty {
            self.characterCount = text.count
            self.filteredCharacterCount =
                (filteredText ?? text).count
            self.filteredIsBlank = (filteredText ?? text)
                .trimmingCharacters(
                    in: .whitespacesAndNewlines).isEmpty
        } else {
            // 画像化できる断片はショートカット表記の
            // 長さでなく絵文字1個分で数える（表記のまま
            // 数えると移動距離が長くなり速度がずれる）。
            // 画像なし絵文字OFF時は、画像URLが引けない
            // カスタム絵文字断片を落とした分で数える
            func effectiveCount(
                _ list: [EmojiTextSegment]) -> Int {
                list.reduce(0) {
                    $0 + ($1.emojiURL != nil
                        ? 1 : $1.text.count)
                }
            }
            self.characterCount = effectiveCount(segments)
            let kept = segments.filter {
                !($0.isCustomEmoji && $0.emojiURL == nil)
            }
            self.filteredCharacterCount =
                effectiveCount(kept)
            self.filteredIsBlank = kept.allSatisfy {
                $0.emojiURL == nil
                    && $0.text.trimmingCharacters(
                        in: .whitespacesAndNewlines).isEmpty
            }
        }
        self.lane = lane
        self.isMember = isMember
        self.superChatBackground = superChatBackground
        self.superChatText = superChatText
    }
}

/// 時刻付きコメントの適応型取得（弾幕・時間指定チップ共通。
/// Musicコメントも同じCommentsSheetView経由でこれを使う）。
///
/// まず時刻順の自作トークン（並び順2・Android名義）を試し、
/// 成功すれば1ページで全件取れる。失敗したら適応型へ
/// フォールバックし、そのセッションでは再試行しない。
/// サーバーの「時刻に合わせて」順トークンは一部動画にしか
/// 無いため、無い場合は人気順から時刻付きだけ拾う。
/// 人気順4ページで時刻付きが少なければ（15件未満）最大
/// 10ページまで深掘りし、新着順4ページも並行して併用する。
/// 30件溜まれば打ち切る。ページごとに逐次公開するので
/// 深掘り中も取得済み分から表示・弾幕が始まる。
/// 複数タイムスタンプのコメントは分割後の件数で数える。
@MainActor
enum TimedCommentFetcher {
    /// 自作トークンが失敗したらセッション内は再試行しない
    /// （形状変更・拒否時に毎回Android名義を送らない）。
    /// オフライン・キャンセルでは立てない
    private static var craftedDisabled = false

    struct Result {
        var comments: [CommentItem] = []
        /// 分割後の時刻付き件数（閾値判定用）
        var entries = 0
        var scanned = 0
        var pagesTimed = 0
        var pagesTop = 0
        var pagesNewest = 0
        var nextTimedToken: String?
        var nextTopToken: String?
        var nextNewestToken: String?
        var sortTokens: CommentSortTokens?
        var failed = false
        var totalPages: Int { pagesTimed + pagesTop + pagesNewest }
    }

    private enum Kind { case timed, top, newest }

    @MainActor
    private final class Session {
        let api: InnerTubeData
        var collected: [CommentItem] = []
        var seen = Set<String>()
        var entries = 0
        var scanned = 0
        var pagesTimed = 0
        var pagesTop = 0
        var pagesNewest = 0
        var failed = false
        var sortTokens: CommentSortTokens?
        let shouldContinue: @MainActor () -> Bool
        let onPage: @MainActor ([CommentItem]) -> Void

        init(api: InnerTubeData, seed: [CommentItem],
             shouldContinue: @escaping @MainActor () -> Bool,
             onPage: @escaping @MainActor ([CommentItem]) -> Void) {
            self.api = api
            self.shouldContinue = shouldContinue
            self.onPage = onPage
            // 取得済み分（コメント欄の表示分等）は通信ゼロで
            // 再利用し、重複除去の母集団にもする
            for comment in seed where seen.insert(comment.id).inserted {
                scanned += 1
                if comment.timedSeconds != nil
                    || DanmakuController
                        .hasTimestamp(comment.text) {
                    collected.append(comment)
                    entries += DanmakuController
                        .hasTimestamp(comment.text)
                        ? DanmakuController
                            .timedEntryCount(comment.text)
                        : 1
                }
            }
        }

        var totalPages: Int { pagesTimed + pagesTop + pagesNewest }

        func sortedCollected() -> [CommentItem] {
            collected.enumerated().sorted { a, b in
                let at = a.element.timedSeconds
                    ?? DanmakuController
                        .firstTimestamp(a.element.text)
                    ?? .infinity
                let bt = b.element.timedSeconds
                    ?? DanmakuController
                        .firstTimestamp(b.element.text)
                    ?? .infinity
                if at != bt { return at < bt }
                return a.offset < b.offset
            }.map { $0.element }
        }

        /// 1つの並び順の継続チェーンを進める。entriesが
        /// stopEntriesに達したら次ページを取らず、継続
        /// トークンをそのまま返す（続き取得用）。
        /// 失敗時は失敗したトークンを返して再試行できるようにする
        func chain(_ kind: Kind, start: String?,
                   maxPages: Int, stopEntries: Int) async -> String? {
            var next = start
            var fetched = 0
            while let token = next, fetched < maxPages,
                  entries < stopEntries, shouldContinue() {
                let page: (comments: [CommentItem],
                           continuation: String?,
                           commentCount: Int64?,
                           sortTokens: CommentSortTokens?)
                do {
                    page = try await api.commentsPage(
                        continuation: token)
                } catch {
                    failed = true
                    return token
                }
                fetched += 1
                // 別チェーンで回復したら失敗表示を残さない
                failed = false
                switch kind {
                case .timed: pagesTimed += 1
                case .top: pagesTop += 1
                case .newest: pagesNewest += 1
                }
                scanned += page.comments.count
                if let tokens = page.sortTokens {
                    // 欠けた種別は前回分を残す
                    sortTokens = CommentSortTokens(
                        top: tokens.top ?? sortTokens?.top,
                        newest: tokens.newest ?? sortTokens?.newest,
                        timed: tokens.timed ?? sortTokens?.timed)
                }
                // ページ内で対応を覚えてから判定する
                // （画像付き断片が後のコメントにあっても
                // ショートカットだけの分を落とさない）
                for comment in page.comments {
                    EmojiImageStore.shared
                        .learnShortcuts(comment.segments)
                }
                for comment in page.comments
                where seen.insert(comment.id).inserted {
                    if comment.timedSeconds != nil
                        || DanmakuController
                            .hasTimestamp(comment.text) {
                        collected.append(comment)
                        entries += DanmakuController
                            .hasTimestamp(comment.text)
                            ? DanmakuController
                                .timedEntryCount(comment.text)
                            : 1
                    }
                }
                next = page.continuation == token
                    ? nil : page.continuation
                // ページごと逐次公開（深掘り中も表示が始まる）
                onPage(sortedCollected())
            }
            return next
        }

        /// 自作トークン取得分を取り込む（1ページ全件）。
        /// 取得済み分と重複する場合は時刻付きの方を優先する
        func addCrafted(_ comments: [CommentItem]) {
            pagesTimed += 1
            scanned += comments.count
            for comment in comments {
                EmojiImageStore.shared
                    .learnShortcuts(comment.segments)
                if seen.insert(comment.id).inserted {
                    collected.append(comment)
                    entries += DanmakuController
                        .hasTimestamp(comment.text)
                        ? DanmakuController
                            .timedEntryCount(comment.text)
                        : 1
                } else if let index = collected.firstIndex(
                    where: { $0.id == comment.id }),
                    collected[index].timedSeconds == nil {
                    collected[index] = comment
                }
            }
            onPage(sortedCollected())
        }
    }

    /// 適応型取得。moreOnly時は続き取得として、時刻付きが
    /// 1件でも増えるまで最大4ページだけ進める。
    /// sortTokenProviderは新着順トークンが無く、かつ
    /// 時刻付きが少なかった時だけ呼ばれる（無駄な通信回避）
    static func fetch(
        api: InnerTubeData, label: String,
        videoID: String? = nil,
        timedToken: String?, topToken: String?,
        newestToken: String?, seed: [CommentItem],
        moreOnly: Bool = false,
        sortTokenProvider: (@MainActor () async
            -> CommentSortTokens?)? = nil,
        shouldContinue: @escaping @MainActor () -> Bool,
        onPage: @escaping @MainActor ([CommentItem]) -> Void
    ) async -> Result {
        let session = Session(api: api, seed: seed,
                              shouldContinue: shouldContinue,
                              onPage: onPage)
        var nextTimed = timedToken
        var nextTop = topToken
        var nextNewest = newestToken
        var craftedDone = false
        if !moreOnly, let videoID, !craftedDisabled,
           shouldContinue() {
            do {
                let crafted = try await api.timedComments(
                    videoID: videoID)
                if crafted.markersPresent {
                    // 時刻付き0件も成功として扱い、
                    // 適応型の深掘りをしない
                    session.addCrafted(crafted.comments)
                    craftedDone = true
                    // 自作トークンは1ページで全件のため、
                    // 人気順・新着順の継続トークンも消して
                    // 続き取得（適応型の深掘り）を止める
                    nextTimed = nil
                    nextTop = nil
                    nextNewest = nil
                } else {
                    // 形状不一致。以後セッション内は
                    // 再試行せず適応型へ落とす
                    craftedDisabled = true
                }
            } catch {
                if error is CancellationError
                    || (error as? URLError)?.code == .cancelled
                    || (error as? URLError)?.code
                        == .notConnectedToInternet
                    || (error as? URLError)?.code
                        == .networkConnectionLost {
                    // オフライン・キャンセルは自作トークンの
                    // 失敗ではないため無効化しない
                } else {
                    craftedDisabled = true
                }
            }
        }
        if moreOnly {
            let initialEntries = session.entries
            if session.entries == initialEntries {
                nextTimed = await session.chain(
                    .timed, start: nextTimed,
                    maxPages: 4 - session.totalPages,
                    stopEntries: initialEntries + 1)
            }
            if session.entries == initialEntries,
               session.totalPages < 4 {
                nextTop = await session.chain(
                    .top, start: nextTop,
                    maxPages: 4 - session.totalPages,
                    stopEntries: initialEntries + 1)
            }
            if session.entries == initialEntries,
               session.totalPages < 4 {
                nextNewest = await session.chain(
                    .newest, start: nextNewest,
                    maxPages: 4 - session.totalPages,
                    stopEntries: initialEntries + 1)
            }
        } else if !craftedDone, session.entries < 30 {
            if timedToken != nil {
                nextTimed = await session.chain(
                    .timed, start: nextTimed,
                    maxPages: 4, stopEntries: 30)
            }
            // 時刻順で15件以上取れていれば十分。無い／
            // 少ない場合だけ人気順で補う
            if timedToken == nil || session.entries < 15 {
                if topToken != nil {
                    nextTop = await session.chain(
                        .top, start: nextTop,
                        maxPages: 4, stopEntries: 30)
                }
                if session.entries < 15, shouldContinue() {
                    var newest = newestToken
                    if newest == nil, let sortTokenProvider,
                       let tokens = await sortTokenProvider() {
                        newest = tokens.newest
                        if nextTop == nil, topToken == nil,
                           tokens.top != nil {
                            nextTop = await session.chain(
                                .top, start: tokens.top,
                                maxPages: 4, stopEntries: 30)
                        }
                    }
                    // 人気順の深掘り（最大10ページ）と
                    // 新着順（最大4ページ）を並行する。
                    // どちらも母集団が違うため重複は除去済み
                    async let extendedTop = session.chain(
                        .top, start: nextTop,
                        maxPages: max(0, 10 - session.pagesTop),
                        stopEntries: 30)
                    async let newestChain = session.chain(
                        .newest, start: newest,
                        maxPages: 4, stopEntries: 15)
                    nextTop = await extendedTop
                    nextNewest = await newestChain
                }
            }
        }
        var result = Result()
        result.comments = session.sortedCollected()
        result.entries = session.entries
        result.scanned = session.scanned
        result.pagesTimed = session.pagesTimed
        result.pagesTop = session.pagesTop
        result.pagesNewest = session.pagesNewest
        result.nextTimedToken = nextTimed
        result.nextTopToken = nextTop
        result.nextNewestToken = nextNewest
        result.sortTokens = session.sortTokens
        result.failed = session.failed
        InnerTubeData.recordDiagLine(
            key: Diag.data,
            label: "comments:timed:\(label)",
            line: "comments:timed:\(label)"
                + (moreOnly ? "続き" : "")
                + " pages=時刻\(result.pagesTimed)"
                + "/人気\(result.pagesTop)"
                + "/新着\(result.pagesNewest)"
                + " 走査\(result.scanned)件"
                + " 時刻付き\(result.comments.count)件"
                + "（分割後\(result.entries)件）"
                + (result.failed ? " 失敗あり" : ""))
        return result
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
        var segments: [EmojiTextSegment] = []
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
              sortTokens: CommentSortTokens? = nil,
              liveChatContinuation: String? = nil, isReplay: Bool = false,
              player: PlayerController? = nil) async {
        let source: Source
        if liveChatContinuation != nil {
            source = isReplay ? .chatReplay : .liveChat
        } else {
            // 自作トークンはvideoIDだけで試せるため、
            // 通常トークンが無くても時刻付き取得へ進む
            // （失敗時は適応型、トークンも無ければ0件）
            source = .timedComments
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
            // 適応型取得（人気順4ページ→少なければ最大
            // 10ページ＋新着順併用、ページごと逐次公開）。
            // 新着順トークンが手元に無い場合は、少なかった
            // 時だけ並び替えメニューを取り直す
            let result = await TimedCommentFetcher.fetch(
                api: api, label: "弾幕", videoID: videoID,
                timedToken: timedToken ?? sortTokens?.timed,
                topToken: sortTokens?.top ?? fallbackToken,
                newestToken: sortTokens?.newest,
                seed: [],
                sortTokenProvider: { [api] in
                    await api.commentSortTokens(videoID: videoID)
                },
                shouldContinue: { [weak self] in
                    self?.generation == gen
                },
                onPage: { [weak self] collected in
                    guard let self, generation == gen else { return }
                    comments = Self.danmakuComments(from: collected)
                })
            guard generation == gen else { return }
            if result.comments.isEmpty, result.totalPages > 0 {
                Diag.record(
                    Diag.liveChat,
                    "時刻付きコメント0件"
                        + "（\(result.totalPages)ページ取得、"
                        + "時刻付きが無い動画の可能性）")
            }
            timedLoadCompleted = true
            comments = Self.danmakuComments(from: result.comments)
            if result.failed, result.comments.isEmpty {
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

    /// チャット断片を弾幕表示用に整える。学習済み
    /// ショートカットは画像URLを補い、連結表記は
    /// 切り分ける。通常テキストはchatTextと同じ整形
    /// （改行を潰し標準絵文字を実絵文字に）を行い、
    /// 全体で80文字までに切り詰める。画像化も
    /// 画像なし判定も無い分は空を返し平文表示にする
    private static func danmakuSegments(
        from raw: [EmojiTextSegment]) -> [EmojiTextSegment] {
        guard !raw.isEmpty else { return [] }
        let store = EmojiImageStore.shared
        var expanded: [EmojiTextSegment] = []
        for segment in raw {
            if segment.emojiURL == nil,
               let url = store.resolvedURL(for: segment) {
                expanded.append(.init(
                    text: segment.text, emojiURL: url,
                    isCustomEmoji: segment.isCustomEmoji))
            } else if segment.emojiURL == nil,
                      let pieces = store.splitKnownShortcuts(
                        segment.text) {
                for piece in pieces where !piece.text.isEmpty {
                    expanded.append(.init(
                        text: piece.text, emojiURL: piece.url,
                        isCustomEmoji: piece.url != nil))
                }
            } else {
                expanded.append(segment)
            }
        }
        guard expanded.contains(where: {
            $0.emojiURL != nil || $0.isCustomEmoji
        }) else { return [] }
        var result: [EmojiTextSegment] = []
        var budget = 80
        for segment in expanded {
            guard budget > 0 else { break }
            var text = segment.text
            if segment.emojiURL == nil {
                text = replacingStandardEmojiShortcuts(
                    text.replacingOccurrences(
                        of: "\n", with: " "))
            }
            if text.count > budget {
                // 画像断片は表記の途中で切らず丸ごと落とす
                if segment.emojiURL != nil { break }
                text = String(text.prefix(budget))
            }
            budget -= segment.text.count
            if !text.isEmpty || segment.emojiURL != nil {
                result.append(.init(
                    text: text, emojiURL: segment.emojiURL,
                    isCustomEmoji: segment.isCustomEmoji))
            }
        }
        return result
    }

    /// 時刻付きコメント本文中の既知ショートカットを
    /// 画像断片に切り分ける（本文は時刻を抜いた後の
    /// 文字列のため、元の断片とは位置が対応しない）。
    /// 対応はコメント断片から学習済みの分だけ使う
    private static func bodySegments(
        _ body: String,
        source: [EmojiTextSegment]) -> [EmojiTextSegment] {
        guard !source.isEmpty else { return [] }
        let store = EmojiImageStore.shared
        store.learnShortcuts(source)
        guard let pieces = store.splitKnownShortcuts(body),
              pieces.contains(where: { $0.url != nil })
        else { return [] }
        // 画像URLが引けないカスタム絵文字も、元の断片に
        // ある表記で切り分けて印を付ける（画像なし
        // 絵文字OFF時に落とせるように）
        let imageless = source.filter {
            $0.isCustomEmoji && $0.emojiURL == nil
                && $0.text.hasPrefix(":")
                && $0.text.hasSuffix(":")
                && $0.text.count > 2
        }.map(\.text)
        var result: [EmojiTextSegment] = []
        for piece in pieces where !piece.text.isEmpty {
            if piece.url != nil || imageless.isEmpty {
                result.append(.init(
                    text: piece.text, emojiURL: piece.url,
                    isCustomEmoji: piece.url != nil))
                continue
            }
            var rest = Substring(piece.text)
            while !rest.isEmpty {
                var best: (range: Range<Substring.Index>,
                           token: String)? = nil
                for token in imageless {
                    guard let range = rest.range(of: token)
                    else { continue }
                    if best == nil
                        || range.lowerBound
                            < best!.range.lowerBound {
                        best = (range, token)
                    }
                }
                guard let best else {
                    result.append(.init(text: String(rest)))
                    break
                }
                if best.range.lowerBound > rest.startIndex {
                    result.append(.init(text: String(
                        rest[..<best.range.lowerBound])))
                }
                result.append(.init(
                    text: best.token, isCustomEmoji: true))
                rest = rest[best.range.upperBound...]
            }
        }
        return result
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
                     segments: [EmojiTextSegment],
                     isMember: Bool,
                     superChatBackground: UInt32?,
                     superChatText: UInt32?)] = []
        for message in unseen {
            if let text = Self.chatText(message.text) {
                let colors = Self.superChatColors(message)
                let segments = Self.danmakuSegments(
                    from: message.segments)
                // 流れる前に画像取得を始めておく
                // （同じ絵文字はストア側で1回だけ取得）
                if !segments.isEmpty {
                    EmojiImageStore.shared.request(segments)
                }
                fresh.append((
                    text,
                    Self.filteredText(segments: message.segments),
                    segments,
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
                          segments: $0.segments,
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
                segments: item.segments,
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
            let segments = Self.danmakuSegments(
                from: message.segments)
            if !segments.isEmpty {
                EmojiImageStore.shared.request(segments)
            }
            fresh.append(DanmakuComment(
                time: Double(offset) / 1000,
                text: text,
                filteredText: Self.filteredText(
                    segments: message.segments),
                segments: segments,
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
    private static let timedURLRegex = try? NSRegularExpression(
        pattern: "https?://[^\\s]+|www\\.[^\\s]+")

    private static func timedSeconds(
        _ match: NSTextCheckingResult, in text: String) -> Int {
        func group(_ index: Int) -> Int {
            guard index < match.numberOfRanges,
                  let r = Range(match.range(at: index), in: text)
            else { return 0 }
            return Int(text[r]) ?? 0
        }
        // (時, 分, 秒) か (分, 秒) のどちらかで入る
        return group(1) * 3600 + (group(2) + group(3)) * 60
            + group(4)
    }

    /// 本文にタイムスタンプを含むか（URL内の時刻っぽい
    /// 並びは対象外）。長文でもtrue（表示側の絞り込み用。
    /// 弾幕本文の80文字制限はparseTimed側）
    static func hasTimestamp(_ text: String) -> Bool {
        firstTimestamp(text) != nil
    }

    /// 最初のタイムスタンプの秒。無ければnil
    static func firstTimestamp(_ text: String) -> Double? {
        guard let regex = timedRegex else { return nil }
        var stripped = text
        if let timedURLRegex {
            stripped = timedURLRegex.stringByReplacingMatches(
                in: stripped,
                range: NSRange(stripped.startIndex...,
                               in: stripped),
                withTemplate: " ")
        }
        guard let match = regex.firstMatch(
            in: stripped,
            range: NSRange(stripped.startIndex..., in: stripped))
        else { return nil }
        return Double(timedSeconds(match, in: stripped))
    }

    /// 分割後の時刻付き件数（適応型取得の閾値判定用）。
    /// 長文で弾幕本文にできない分も1件と数える
    static func timedEntryCount(_ text: String) -> Int {
        max(1, parseTimedAll(text).count)
    }

    private static func cleanedTimedBody(_ raw: String) -> String {
        replacingStandardEmojiShortcuts(raw)
            .trimmingCharacters(
                in: CharacterSet(
                    charactersIn: " \u{3000}-\u{2013}\u{2014}:\u{FF1A}|\n\r\t"))
    }

    /// "12:34 ここ好き" / "1:02:03 ..." 形式から時刻と本文を抜く
    static func parseTimed(_ text: String) -> DanmakuComment? {
        guard let regex = timedRegex,
              let match = regex.firstMatch(
                in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range, in: text) else { return nil }
        var body = text
        body.removeSubrange(range)
        body = cleanedTimedBody(body)
        guard !body.isEmpty, body.count <= 80 else { return nil }
        return DanmakuComment(
            time: Double(timedSeconds(match, in: text)), text: body)
    }

    /// 複数タイムスタンプ（トラックリスト等）を時刻ごとに
    /// 分割する。各時刻の本文は、同じ行の後ろ→同じ行の
    /// 前→次の行、の順で拾う。1つだけの場合は従来通り
    static func parseTimedAll(_ text: String) -> [DanmakuComment] {
        guard let regex = timedRegex else { return [] }
        let matches = regex.matches(
            in: text, range: NSRange(text.startIndex..., in: text))
        guard matches.count > 1 else {
            return parseTimed(text).map { [$0] } ?? []
        }
        var result: [DanmakuComment] = []
        var seenKeys = Set<String>()
        for (index, match) in matches.enumerated() {
            guard let range = Range(match.range, in: text)
            else { continue }
            let nextStart: String.Index
            if index + 1 < matches.count,
               let nextRange = Range(matches[index + 1].range,
                                     in: text) {
                nextStart = nextRange.lowerBound
            } else {
                nextStart = text.endIndex
            }
            let prevEnd: String.Index
            if index > 0,
               let prevRange = Range(matches[index - 1].range,
                                     in: text) {
                prevEnd = prevRange.upperBound
            } else {
                prevEnd = text.startIndex
            }
            let after = String(text[range.upperBound..<nextStart])
            let afterLines = after.split(
                separator: "\n", omittingEmptySubsequences: false)
            var body = cleanedTimedBody(
                afterLines.first.map(String.init) ?? "")
            if body.isEmpty {
                let before = String(text[prevEnd..<range.lowerBound])
                let beforeLines = before.split(
                    separator: "\n",
                    omittingEmptySubsequences: false)
                body = cleanedTimedBody(
                    beforeLines.last.map(String.init) ?? "")
            }
            if body.isEmpty {
                // 時刻だけの行で題名が次の行にある形式
                for line in afterLines.dropFirst() {
                    body = cleanedTimedBody(String(line))
                    if !body.isEmpty { break }
                }
            }
            guard !body.isEmpty, body.count <= 80 else { continue }
            let seconds = timedSeconds(match, in: text)
            let key = "\(seconds)\u{1}\(body)"
            guard seenKeys.insert(key).inserted else { continue }
            result.append(DanmakuComment(
                time: Double(seconds), text: body))
        }
        return result
    }

    /// コメント一覧→弾幕（複数タイムスタンプ分割＋
    /// 画像なし絵文字OFF用本文の時刻対応付け）
    static func danmakuComments(
        from comments: [CommentItem]) -> [DanmakuComment] {
        var collected: [DanmakuComment] = []
        for comment in comments {
            var entries = parseTimedAll(comment.text)
            if entries.isEmpty, let seconds = comment.timedSeconds {
                // 時刻順取得分は本文に時刻表記が無くても
                // マーカー時刻で流せる
                let body = cleanedTimedBody(comment.text)
                if !body.isEmpty, body.count <= 80 {
                    entries = [DanmakuComment(
                        time: seconds, text: body)]
                }
            }
            guard !entries.isEmpty else { continue }
            var filteredByTime: [Double: String]? = nil
            if let filteredRaw = filteredRawText(
                segments: comment.segments) {
                // 落とした側も同じ時刻で本文だけ差し替える
                // （時刻表記は通常テキスト断片なので落ちない）
                var byTime: [Double: String] = [:]
                for entry in parseTimedAll(filteredRaw)
                where byTime[entry.time] == nil {
                    byTime[entry.time] = entry.text
                }
                if byTime.isEmpty,
                   let seconds = comment.timedSeconds {
                    let body = cleanedTimedBody(filteredRaw)
                    if !body.isEmpty, body.count <= 80 {
                        byTime[seconds] = body
                    }
                }
                filteredByTime = byTime
            }
            for entry in entries {
                let segments = bodySegments(
                    entry.text, source: comment.segments)
                if !segments.isEmpty {
                    EmojiImageStore.shared.request(segments)
                }
                collected.append(DanmakuComment(
                    time: entry.time, text: entry.text,
                    filteredText: filteredByTime.map {
                        $0[entry.time] ?? ""
                    },
                    segments: segments))
            }
        }
        return collected.sorted { $0.time < $1.time }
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
                            segments: item.comment.segments,
                            imagelessEmojiOn: imagelessEmojiOn,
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
    /// 絵文字画像付き断片（無ければ平文textを表示）
    var segments: [EmojiTextSegment] = []
    /// 画像なし絵文字表示。OFF時は画像URLが引けない
    /// カスタム絵文字断片を落とす（チャット欄と同じ）
    var imagelessEmojiOn = true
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

    static func == (lhs: DanmakuTextView,
                    rhs: DanmakuTextView) -> Bool {
        lhs.text == rhs.text
            && lhs.segments == rhs.segments
            && lhs.imagelessEmojiOn == rhs.imagelessEmojiOn
            && lhs.fontSize == rhs.fontSize
            && lhs.isMember == rhs.isMember
            && lhs.superChatBackground
                == rhs.superChatBackground
            && lhs.superChatText == rhs.superChatText
    }

    private let store = EmojiImageStore.shared
    @State private var emojiRevision = 0

    /// 断片をTextへ合成する（チャット欄のEmojiTextView
    /// と同じ規則）。未取得の間はショートカット表記で
    /// 出し、取得できたらその弾幕だけ差し替わる
    private var composedText: Text {
        guard !segments.isEmpty else {
            return Text(verbatim: text)
        }
        var result = Text(verbatim: "")
        for segment in segments {
            if let image = store.image(for: segment) {
                result = result + emojiText(image)
            } else if store.resolvedURL(for: segment) == nil,
                      let pieces =
                        store.splitKnownShortcuts(segment.text) {
                for piece in pieces {
                    if let url = piece.url,
                       let image = store.image(for: url) {
                        result = result + emojiText(image)
                    } else {
                        result = result
                            + Text(verbatim: piece.text)
                    }
                }
            } else if !imagelessEmojiOn,
                      segment.isCustomEmoji,
                      store.resolvedURL(for: segment) == nil {
                continue
            } else {
                result = result + Text(verbatim: segment.text)
            }
        }
        return result
    }

    private func emojiText(_ image: UIImage) -> Text {
        // ストアの画像は16pt。弾幕の文字サイズに合わせて
        // 拡大縮小する（合成は画像到着・サイズ変更時だけ）
        let side = CGFloat(fontSize)
        let scaled: UIImage
        if abs(side - 16) < 0.5 {
            scaled = image
        } else {
            let format = UIGraphicsImageRendererFormat.default()
            format.opaque = false
            scaled = UIGraphicsImageRenderer(
                size: CGSize(width: side, height: side),
                format: format).image { _ in
                image.draw(in: CGRect(
                    x: 0, y: 0, width: side, height: side))
            }.withRenderingMode(.alwaysOriginal)
        }
        return Text(Image(uiImage: scaled))
            .baselineOffset(-side * 0.2)
    }

    var body: some View {
        let _ = emojiRevision
        return composedText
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
            .onReceive(store.changes(for: segments)) { _ in
                // 画像が届いた弾幕だけ作り直す
                emojiRevision += 1
            }
            .task(id: segments) {
                // 取得済みでない分の保険（通常は投入時に
                // 取得開始済み。同じ絵文字は1回だけ取得）
                if !segments.isEmpty {
                    store.request(segments)
                }
            }
    }
}
