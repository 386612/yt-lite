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
        guard let url = components?.url else { return [] }
        var request = AppNetwork.request(url: url)
        request.timeoutInterval = 10
        var result: [Segment] = []
        if let (data, response) = try? await AppNetwork.session.data(for: request),
           let http = response as? HTTPURLResponse, http.statusCode == 200,
           let array = try? JSONSerialization.jsonObject(with: data)
               as? [[String: Any]] {
            for item in array {
                guard (item["actionType"] as? String ?? "skip") == "skip",
                      let range = item["segment"] as? [Double],
                      range.count == 2, range[1] > range[0] else { continue }
                result.append(Segment(
                    start: range[0], end: range[1],
                    category: item["category"] as? String ?? "sponsor"))
            }
            result.sort { $0.start < $1.start }
        }
        lock.lock()
        if cache.count > 200 { cache.removeAll() }
        cache[cacheKey] = result
        lock.unlock()
        return result
    }
}
