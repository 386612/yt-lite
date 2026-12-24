import Foundation
import SwiftUI

/// DeArrow（SponsorBlockのブランディングAPI）による
/// 釣りサムネイル／釣りタイトルの置き換え。
///
/// - 取得: https://sponsor.ajay.app/api/branding?videoID=<id>
///   （候補が無い動画は404）
/// - サムネイル画像: https://dearrow-thumb.ajay.app/api/v1/getThumbnail
///   ?videoID=<id>&time=<秒>（動画フレーム、WebP 1280x720）
///
/// 一覧表示をブロックしないよう非同期で取り、結果は永続キャッシュ。
/// 404（候補なし）も記録して再取得を抑える。失敗時は通常表示に
/// フォールバックする。
@MainActor
final class DeArrowStore: ObservableObject {
    static let shared = DeArrowStore()

    struct Entry: Codable {
        var title: String?
        var thumbnailTime: Double?
        var fetchedAt: Date
    }

    @Published private(set) var entries: [String: Entry] = [:]
    /// 取得中・キュー待ちの分だけ。完了で外れる
    private var requested = Set<String>()
    /// 取得失敗の時刻。一定時間後に再試行できる
    /// （以前は試行済み固定で再起動まで再取得されなかった）
    private var failedAt: [String: Date] = [:]
    private static let failureRetryInterval: TimeInterval = 300
    /// clearAllの世代。取得中の結果を消去後に書き戻さないため
    private var generation = 0
    private var pending = Set<String>()
    private var waiters: [String: [CheckedContinuation<Entry?, Never>]] = [:]
    private var queue: [String] = []
    private var activeCount = 0
    private var persistTask: Task<Void, Never>?
    /// キュー溢れ破棄の診断記録の間引き用
    private var lastDropDiagAt = Date.distantPast
    private var suppressedDropCount = 0
    private let maxConcurrent = 4
    private static let defaultsKey = "ytlite.dearrow"
    /// キャッシュ有効期間（候補は後から増えるので1週間で再取得）
    private static let ttl: TimeInterval = 7 * 24 * 3600

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.defaultsKey),
           let decoded = try? JSONDecoder().decode([String: Entry].self,
                                                   from: data) {
            // 旧版で上限を超えて保存されていた分は古い方から落とす
            if decoded.count > 1000 {
                let sorted = decoded.sorted {
                    $0.value.fetchedAt > $1.value.fetchedAt
                }
                entries = Dictionary(
                    uniqueKeysWithValues: Array(sorted.prefix(1000)))
            } else {
                entries = decoded
            }
        }
    }

    // MARK: - 表示用

    /// DeArrowタイトル（設定ONで候補がある場合のみ）
    func title(for videoID: String) -> String? {
        guard Settings.dearrowTitleEnabled else { return nil }
        return entries[videoID]?.title
    }

    /// DeArrowサムネイルURL（設定ONで候補がある場合のみ）
    func thumbnailURL(for videoID: String) -> URL? {
        guard Settings.dearrowThumbnailEnabled,
              !Settings.dataSaverEnabled,
              let time = entries[videoID]?.thumbnailTime else { return nil }
        return URL(string: "https://dearrow-thumb.ajay.app/api/v1/getThumbnail"
                   + "?videoID=\(videoID)&time=\(time)")
    }

    // MARK: - 取得

    func request(_ videoID: String) {
        // 通信量節約時はカードごとの取得自体を止める
        guard !Settings.dataSaverEnabled else { return }
        guard Settings.dearrowThumbnailEnabled
                || Settings.dearrowTitleEnabled else { return }
        guard videoID.count == 11, !requested.contains(videoID) else { return }
        if let entry = entries[videoID],
           Date().timeIntervalSince(entry.fetchedAt) < Self.ttl {
            return
        }
        // 前回失敗から一定時間は再試行しない
        if let failed = failedAt[videoID],
           Date().timeIntervalSince(failed)
               < Self.failureRetryInterval {
            return
        }
        requested.insert(videoID)
        pending.insert(videoID)
        queue.append(videoID)
        // 高速スクロールで溜まった古い待ちは捨てる（表示済みカード分の
        // 取得を無駄にしない）。待っているカードはnilで起こす
        while queue.count > 24 {
            let dropped = queue.removeFirst()
            // 破棄分は記録を残さず、再表示時に取り直せる
            // ようにする（以前は試行済み固定で再起動まで
            // 取得されなかった）。高速スクロールで連続する
            // ため記録は30秒に1回へ間引く
            if Date().timeIntervalSince(lastDropDiagAt) > 30 {
                Diag.record(
                    Diag.dearrow,
                    "DeArrow取得をキュー溢れで破棄"
                        + "（待ち24件超、再表示時に再試行"
                        + "、間引き中\(suppressedDropCount)件）")
                lastDropDiagAt = Date()
                suppressedDropCount = 0
            } else {
                suppressedDropCount += 1
            }
            requested.remove(dropped)
            pending.remove(dropped)
            let droppedWaiters = waiters.removeValue(forKey: dropped) ?? []
            for waiter in droppedWaiters {
                waiter.resume(returning: entries[dropped])
            }
        }
        pump()
    }

    /// カードが個別に待てる取得API（ストア全体の購読による
    /// 全カード再描画を避ける。AvatarStore.resolveChannel と同じ方式）。
    func entry(for videoID: String) async -> Entry? {
        if let entry = entries[videoID],
           Date().timeIntervalSince(entry.fetchedAt) < Self.ttl {
            return entry
        }
        request(videoID)
        guard pending.contains(videoID) else { return entries[videoID] }
        return await withCheckedContinuation { continuation in
            waiters[videoID, default: []].append(continuation)
        }
    }

    private func pump() {
        while activeCount < maxConcurrent, !queue.isEmpty {
            let videoID = queue.removeFirst()
            activeCount += 1
            let startGeneration = generation
            Task {
                let entry = await Self.fetch(videoID)
                activeCount -= 1
                // clearAllを挟んだら書き戻さず、消去後の
                // 新しい待ち手も起こさない（待ち手はclearAll
                // 側で起こし済み）
                if generation == startGeneration {
                    requested.remove(videoID)
                    pending.remove(videoID)
                    if let entry {
                        failedAt.removeValue(forKey: videoID)
                        entries[videoID] = entry
                        schedulePersist()
                    } else {
                        if failedAt.count >= 2000 {
                            failedAt = [:]
                        }
                        failedAt[videoID] = Date()
                    }
                    let pendingWaiters = waiters
                        .removeValue(forKey: videoID) ?? []
                    for waiter in pendingWaiters {
                        waiter.resume(
                            returning: entry ?? entries[videoID])
                    }
                }
                // 次の取得を先に開始する。サムネイル先読みの完了待ちで
                // キューが止まると、並列枠が空いたままになる
                pump()
                // サムネイル画像の先読みはしない（1280x720を、もう
                // 表示されていないカード分まで取る無駄を避ける）。
                // 表示中のカードは差し替え時にCachedImageが取る
            }
        }
    }

    /// 永続化はまとめて遅延実行（1件ごとに最大1000件をJSON化して
    /// 書いていたのを避ける）
    private func schedulePersist() {
        persistTask?.cancel()
        persistTask = Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            persist()
        }
    }

    private func persist() {
        // 古いものから落として最大1000件
        if entries.count > 1000 {
            let sorted = entries.sorted { $0.value.fetchedAt > $1.value.fetchedAt }
            entries = Dictionary(uniqueKeysWithValues: Array(sorted.prefix(1000)))
        }
        if let data = try? JSONEncoder().encode(entries) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        } else {
            Diag.record(
                Diag.dearrow,
                "DeArrowキャッシュの永続化失敗"
                    + "（JSONエンコード失敗、\(entries.count)件）")
        }
    }

    /// ストレージ管理用: 永続キャッシュを消す（次回表示時に再取得）。
    /// 取得待ち・待ち手も解除する（以前はキューが残り、
    /// 消去直後に取得完了分が書き戻されて復活していた）
    func clearAll() {
        persistTask?.cancel()
        generation += 1
        entries = [:]
        requested = []
        failedAt = [:]
        queue = []
        pending = []
        let waiters = self.waiters
        self.waiters = [:]
        for pendingWaiters in waiters.values {
            for waiter in pendingWaiters {
                waiter.resume(returning: nil)
            }
        }
        UserDefaults.standard.removeObject(forKey: Self.defaultsKey)
    }

    // MARK: - API

    private struct Branding: Decodable {
        struct Title: Decodable {
            var title: String
            var original: Bool
            var votes: Int
            var locked: Bool
        }
        struct Thumbnail: Decodable {
            var timestamp: Double?
            var original: Bool
            var votes: Int
            var locked: Bool
        }
        var titles: [Title]
        var thumbnails: [Thumbnail]
    }

    /// 404は「候補なし」として空エントリを返す。通信失敗はnilで、
    /// 300秒後に再試行できる。失敗理由を診断へ残す
    /// （404は正常なので記録しない）
    private static func fetch(_ videoID: String) async -> Entry? {
        guard let url = URL(string:
            "https://sponsor.ajay.app/api/branding?videoID=\(videoID)")
        else {
            Diag.record(Diag.dearrow,
                        "DeArrow取得失敗: URL生成失敗"
                            + "（300秒後に再試行可）")
            return nil
        }
        var request = AppNetwork.request(url: url)
        request.timeoutInterval = 10
        let data: Data
        let http: HTTPURLResponse
        do {
            let (loaded, response) =
                try await AppNetwork.session.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse
            else {
                Diag.record(Diag.dearrow,
                            "DeArrow取得失敗: HTTP応答でない"
                                + "（300秒後に再試行可）")
                return nil
            }
            data = loaded
            http = httpResponse
        } catch {
            let nsError = error as NSError
            Diag.record(
                Diag.dearrow,
                "DeArrow取得失敗: 通信エラー "
                    + "\(nsError.domain) \(nsError.code)"
                    + "（300秒後に再試行可）")
            return nil
        }
        if http.statusCode == 404 {
            return Entry(title: nil, thumbnailTime: nil, fetchedAt: Date())
        }
        guard http.statusCode == 200 else {
            Diag.record(
                Diag.dearrow,
                "DeArrow取得失敗: HTTP \(http.statusCode)"
                    + "（300秒後に再試行可）")
            return nil
        }
        guard let branding = try? JSONDecoder()
            .decode(Branding.self, from: data)
        else {
            Diag.record(Diag.dearrow,
                        "DeArrow取得失敗: HTTP 200だが"
                            + "JSON解析失敗（300秒後に再試行可）")
            return nil
        }
        return Entry(title: pickTitle(branding.titles),
                     thumbnailTime: pickThumbnail(branding.thumbnails),
                     fetchedAt: Date())
    }

    /// locked優先、次に票数。マイナス票の候補は使わない。
    private static func pickTitle(_ titles: [Branding.Title]) -> String? {
        let candidates = titles.filter { !$0.original && $0.votes >= 0 }
        guard let best = candidates.max(by: {
            ($0.locked ? 1 : 0, $0.votes) < ($1.locked ? 1 : 0, $1.votes)
        }) else { return nil }
        // DeArrowのタイトル形式では ">" が大文字化マーカー。表示用に除去する
        let cleaned = best.title
            .replacingOccurrences(of: ">", with: "")
            .trimmingCharacters(in: .whitespaces)
        return cleaned.isEmpty ? nil : cleaned
    }

    /// locked優先、次に票数。オリジナルが圧倒的に支持されている場合は
    /// 置き換えない（locked候補がある場合を除く）。
    private static func pickThumbnail(
        _ thumbnails: [Branding.Thumbnail]) -> Double? {
        let candidates = thumbnails.filter {
            !$0.original && $0.timestamp != nil && $0.votes >= 0
        }
        guard let best = candidates.max(by: {
            ($0.locked ? 1 : 0, $0.votes) < ($1.locked ? 1 : 0, $1.votes)
        }), let time = best.timestamp else { return nil }
        if !best.locked {
            let originalVotes = thumbnails.first { $0.original }?.votes ?? 0
            if best.votes < 1 || originalVotes > best.votes { return nil }
        }
        return time
    }
}
