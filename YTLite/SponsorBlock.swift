import Foundation

/// SponsorBlock（sponsor.ajay.app）の区間取得。
/// DeArrowと同じ基盤。候補が無い動画は404で空を返す。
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

    private static var cache: [String: [Segment]] = [:]
    private static let lock = NSLock()

    /// ストレージ管理用
    static var cachedCount: Int {
        lock.lock(); defer { lock.unlock() }
        return cache.count
    }

    static func clearCache() {
        lock.lock(); defer { lock.unlock() }
        cache.removeAll()
    }

    static func segments(videoID: String) async -> [Segment] {
        let categories = Settings.sponsorBlockCategories
        guard Settings.sponsorBlockEnabled, !categories.isEmpty else { return [] }
        let cacheKey = videoID + "|" + categories.joined(separator: ",")
        lock.lock()
        let hit = cache[cacheKey]
        lock.unlock()
        if let hit { return hit }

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
        // 失敗も空としてセッション内キャッシュされるため、
        // 「区間なし（404）」と「取得失敗」が画面上区別
        // できない。失敗時だけ理由を診断へ残す（404は正常）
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
                    + " → 空としてセッション内キャッシュ"
                    + "（カテゴリ\(categories.count)件、"
                    + "再試行はカテゴリ変更／キャッシュクリアまで無し）")
        }
        lock.lock()
        if cache.count > 200 { cache.removeAll() }
        cache[cacheKey] = result
        lock.unlock()
        return result
    }
}
