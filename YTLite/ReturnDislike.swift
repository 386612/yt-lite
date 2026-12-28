import Foundation

/// Return YouTube Dislike（returnyoutubedislikeapi.com）の
/// 低評価数取得。YouTube公式が非表示にした低評価数を、
/// 拡張機能利用者等の統計から推定した値を返す外部サービス。
///
/// キャッシュはSponsorBlockと同じ方式: セッション内メモリのみ
/// （動画IDをディスクへ残さない）。成功は6時間、取得失敗は
/// 60秒だけ保持して再試行可能にする。同一動画の同時取得は
/// 1リクエストにまとめる。上限200件。
/// 失敗時はnilで、画面は件数なしの従来表示に戻るだけ。
enum ReturnDislike {

    private struct Entry {
        var count: Int64?
        var expiresAt: Date
        var storedAt: Date
    }

    private static var cache: [String: Entry] = [:]
    private static var inFlight:
        [String: Task<Int64?, Never>] = [:]
    private static let lock = NSLock()
    private static let maxEntries = 200
    private static let successTTL: TimeInterval = 6 * 60 * 60
    private static let failureTTL: TimeInterval = 60

    static func count(videoID: String) async -> Int64? {
        guard Settings.returnDislikeEnabled,
              !Settings.dataSaverEnabled else { return nil }
        lock.lock()
        if let entry = cache[videoID],
           entry.expiresAt > Date() {
            let hit = entry.count
            lock.unlock()
            return hit
        }
        if let task = inFlight[videoID] {
            lock.unlock()
            return await task.value
        }
        let task = Task<Int64?, Never> {
            await fetchAndStore(videoID: videoID)
        }
        inFlight[videoID] = task
        lock.unlock()
        let result = await task.value
        lock.lock()
        inFlight[videoID] = nil
        lock.unlock()
        return result
    }

    private static func fetchAndStore(videoID: String)
        async -> Int64? {
        var components = URLComponents(
            string: "https://returnyoutubedislikeapi.com/votes")
        components?.queryItems = [
            URLQueryItem(name: "videoId", value: videoID),
        ]
        var result: Int64?
        var success = false
        if let url = components?.url {
            var request = AppNetwork.request(url: url)
            request.timeoutInterval = 10
            if let (data, response) =
                try? await AppNetwork.data(for: request),
               let http = response as? HTTPURLResponse,
               http.statusCode == 200,
               let object = try? JSONSerialization
                   .jsonObject(with: data) as? [String: Any],
               let dislikes = object["dislikes"] as? NSNumber {
                result = max(0, dislikes.int64Value)
                success = true
            }
        }
        let now = Date()
        lock.lock()
        cache[videoID] = Entry(
            count: result,
            expiresAt: now.addingTimeInterval(
                success ? successTTL : failureTTL),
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
        return result
    }
}
