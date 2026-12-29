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

    private static let cache =
        SessionFetchCache<Int64?>()
    private static let successTTL: TimeInterval = 6 * 60 * 60
    private static let failureTTL: TimeInterval = 60

    static func count(videoID: String) async -> Int64? {
        guard Settings.returnDislikeEnabled,
              !Settings.dataSaverEnabled else { return nil }
        return await cache.value(key: videoID) {
            await fetch(videoID: videoID)
        }
    }

    private static func fetch(videoID: String)
        async -> SessionFetchCache<Int64?>.Outcome {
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
        return .init(
            value: result,
            ttl: success ? successTTL : failureTTL)
    }
}
