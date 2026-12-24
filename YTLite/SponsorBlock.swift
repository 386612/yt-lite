import Foundation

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

    private struct Entry {
        var segments: [Segment]
        var expiresAt: Date
        var storedAt: Date
    }

    private static var cache: [String: Entry] = [:]
    private static var inFlight:
        [String: (generation: Int,
                  task: Task<[Segment], Never>)] = [:]
    /// clearCacheの世代。取得中だった結果が、消去後に
    /// キャッシュへ復活しないようにする
    private static var generation = 0
    private static let lock = NSLock()
    private static let maxEntries = 200
    private static let successTTL: TimeInterval = 6 * 60 * 60
    private static let failureTTL: TimeInterval = 60

    /// ストレージ管理用
    static var cachedCount: Int {
        lock.lock(); defer { lock.unlock() }
        return cache.count
    }

    static func clearCache() {
        lock.lock(); defer { lock.unlock() }
        cache.removeAll()
        generation += 1
        // 消去前に始まった取得へ相乗りさせない。
        // 取得自体はキャンセルしないが、完了時に世代が
        // 進んでいたらキャッシュへ入れない
        inFlight.removeAll()
    }

    static func segments(videoID: String) async -> [Segment] {
        let categories = Settings.sponsorBlockCategories
        guard Settings.sponsorBlockEnabled, !categories.isEmpty else { return [] }
        let cacheKey = videoID + "|" + categories.joined(separator: ",")
        lock.lock()
        if let entry = cache[cacheKey],
           entry.expiresAt > Date() {
            let hit = entry.segments
            lock.unlock()
            return hit
        }
        if let entry = inFlight[cacheKey] {
            lock.unlock()
            return await entry.task.value
        }
        let gen = generation
        let task = Task<[Segment], Never> {
            await fetchAndStore(cacheKey: cacheKey,
                                videoID: videoID,
                                categories: categories,
                                generation: gen)
        }
        inFlight[cacheKey] = (generation: gen, task: task)
        lock.unlock()
        let result = await task.value
        lock.lock()
        // clear後に登録された新タスクを消さないよう、
        // 自分の世代の登録だけを外す
        if inFlight[cacheKey]?.generation == gen {
            inFlight[cacheKey] = nil
        }
        lock.unlock()
        return result
    }

    private static func fetchAndStore(
        cacheKey: String, videoID: String,
        categories: [String], generation gen: Int)
        async -> [Segment] {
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
            return []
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
                try await AppNetwork.session.data(for: request)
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
        let now = Date()
        lock.lock()
        // clearCache後に完了した取得は保存しない
        // （呼び出し側への結果返却はそのまま）
        guard generation == gen else {
            lock.unlock()
            return result
        }
        cache[cacheKey] = Entry(
            segments: result,
            expiresAt: now.addingTimeInterval(
                failure == nil ? successTTL : failureTTL),
            storedAt: now)
        if cache.count > maxEntries {
            // 期限切れを先に捨て、残れば古い順に捨てる
            cache = cache.filter { $0.value.expiresAt > now }
            while cache.count > maxEntries,
                  let oldest = cache.min(by: {
                      $0.value.storedAt < $1.value.storedAt
                  })?.key {
                cache[oldest] = nil
            }
        }
        lock.unlock()
        return result
    }
}
