import Foundation

/// セッション内メモリキャッシュ＋同一キー同時取得の合流。
/// SponsorBlock／ReturnDislike共通（動画IDをディスクへ
/// 残さない）。取得側は結果と保持秒数を返し、保持秒数が
/// nilなら保存しない。上限を超えたら期限切れ→古い順に
/// 捨てる（全消ししない）。clear後は、消去前に始まった
/// 取得へ相乗りさせず、その結果も保存しない。
final class SessionFetchCache<Value>: @unchecked Sendable {
    struct Outcome {
        var value: Value
        var ttl: TimeInterval?
    }

    private struct Entry {
        var value: Value
        var expiresAt: Date
        var storedAt: Date
    }

    private var cache: [String: Entry] = [:]
    private var inFlight:
        [String: (generation: Int,
                  task: Task<Value, Never>)] = [:]
    private var generation = 0
    private let lock = NSLock()
    private let maxEntries: Int

    init(maxEntries: Int = 200) {
        self.maxEntries = maxEntries
    }

    func clear() {
        lock.lock(); defer { lock.unlock() }
        cache.removeAll()
        generation += 1
        inFlight.removeAll()
    }

    func value(
        key: String,
        fetch: @escaping @Sendable () async -> Outcome)
        async -> Value {
        lock.lock()
        if let entry = cache[key],
           entry.expiresAt > Date() {
            let hit = entry.value
            lock.unlock()
            return hit
        }
        if let entry = inFlight[key] {
            lock.unlock()
            return await entry.task.value
        }
        let gen = generation
        let task = Task<Value, Never> {
            await self.fetchAndStore(
                key: key, generation: gen, fetch: fetch)
        }
        inFlight[key] = (generation: gen, task: task)
        lock.unlock()
        let result = await task.value
        lock.lock()
        // clear後に登録された新タスクを消さないよう、
        // 自分の世代の登録だけを外す
        if inFlight[key]?.generation == gen {
            inFlight[key] = nil
        }
        lock.unlock()
        return result
    }

    private func fetchAndStore(
        key: String, generation gen: Int,
        fetch: @Sendable () async -> Outcome)
        async -> Value {
        let outcome = await fetch()
        guard let ttl = outcome.ttl else {
            return outcome.value
        }
        let now = Date()
        lock.lock()
        // clear後に完了した取得は保存しない
        // （呼び出し側への結果返却はそのまま）
        guard generation == gen else {
            lock.unlock()
            return outcome.value
        }
        cache[key] = Entry(
            value: outcome.value,
            expiresAt: now.addingTimeInterval(ttl),
            storedAt: now)
        if cache.count > maxEntries {
            cache = cache.filter { $0.value.expiresAt > now }
            while cache.count > maxEntries,
                  let oldest = cache.min(by: {
                      $0.value.storedAt < $1.value.storedAt
                  })?.key {
                cache[oldest] = nil
            }
        }
        lock.unlock()
        return outcome.value
    }
}

/// SponsorBlock（sponsor.ajay.app）の区間取得。
/// DeArrowと同じ基盤。候補が無い動画は404で空を返す。
///
/// キャッシュ（監査52）: セッション内メモリのみ
/// （動画IDをディスクへ残さない）。成功（404の
/// 「区間なし」含む）は6時間、取得失敗の空は60秒だけ
/// 保持して再試行可能にする。同一動画の同時取得は
/// 1リクエストにまとめる。上限200件を超えたら
/// 期限切れ→古い順に捨てる（全消ししない）。
enum SponsorBlock {

    struct Segment: Hashable {
        var start: Double
        var end: Double
        var category: String

        var label: String {
            switch category {
            case "sponsor": return L("スポンサー")
            case "selfpromo": return L("自己宣伝")
            case "interaction": return L("登録・いいね誘導")
            case "intro": return L("イントロ")
            case "outro": return L("アウトロ")
            default: return category
            }
        }
    }

    private static let cache =
        SessionFetchCache<[Segment]>()
    private static let successTTL: TimeInterval = 6 * 60 * 60
    private static let failureTTL: TimeInterval = 60

    static func clearCache() {
        cache.clear()
    }

    static func segments(videoID: String) async -> [Segment] {
        let categories = Settings.sponsorBlockCategories
        guard Settings.sponsorBlockEnabled, !categories.isEmpty else { return [] }
        let cacheKey = videoID + "|" + categories.joined(separator: ",")
        return await cache.value(key: cacheKey) {
            await fetch(videoID: videoID,
                        categories: categories)
        }
    }

    private static func fetch(
        videoID: String, categories: [String])
        async -> SessionFetchCache<[Segment]>.Outcome {
        var components = URLComponents(
            string: "https://sponsor.ajay.app/api/skipSegments")
        let categoriesJSON = "[" + categories.map { "\"\($0)\"" }
            .joined(separator: ",") + "]"
        components?.queryItems = [
            URLQueryItem(name: "videoID", value: videoID),
            URLQueryItem(name: "categories", value: categoriesJSON),
        ]
        guard let url = components?.url else {
            Diag.record(Diag.sponsor,
                        "取得失敗: URL生成失敗（キャッシュせず空）")
            return .init(value: [], ttl: nil)
        }
        var request = AppNetwork.request(url: url)
        request.timeoutInterval = 10
        var result: [Segment] = []
        // 「区間なし（404）」と「取得失敗」は画面上
        // 区別できない。失敗時だけ理由を診断へ残す
        // （404は正常）。失敗の空は60秒だけ保持し、
        // 以前のようにセッション中ずっと固定しない
        var failure: String?
        do {
            let (data, response) =
                try await AppNetwork.data(for: request)
            if let http = response as? HTTPURLResponse {
                if http.statusCode == 200 {
                    if let array = try? JSONSerialization
                        .jsonObject(with: data)
                        as? [[String: Any]] {
                        for item in array {
                            guard (item["actionType"] as? String
                                       ?? "skip") == "skip",
                                  let range = item["segment"]
                                      as? [Double],
                                  range.count == 2,
                                  range[1] > range[0]
                            else { continue }
                            result.append(Segment(
                                start: range[0], end: range[1],
                                category: item["category"]
                                    as? String ?? "sponsor"))
                        }
                        result.sort { $0.start < $1.start }
                    } else {
                        failure = "HTTP 200だがJSON解析失敗"
                    }
                } else if http.statusCode != 404 {
                    failure = "HTTP \(http.statusCode)"
                }
            } else {
                failure = "HTTP応答でない"
            }
        } catch {
            let nsError = error as NSError
            failure = "通信エラー \(nsError.domain) \(nsError.code)"
        }
        if let failure {
            Diag.record(
                Diag.sponsor,
                "取得失敗: \(failure)"
                    + " → 空として60秒キャッシュ"
                    + "（カテゴリ\(categories.count)件、"
                    + "60秒後に再試行可能）")
        }
        return .init(
            value: result,
            ttl: failure == nil ? successTTL : failureTTL)
    }
}
