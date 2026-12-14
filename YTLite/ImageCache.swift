import SwiftUI
import UIKit

/// 画像キャッシュ（AsyncImage はキャッシュが弱く再取得が多いため自前で持つ）
final class ImageCache {
    static let shared = ImageCache()
    private let cache = NSCache<NSURL, UIImage>()
    private var inFlight: [URL: Task<UIImage?, Never>] = [:]
    private let lock = NSLock()

    private init() {
        cache.countLimit = 300
        cache.totalCostLimit = 64 * 1024 * 1024
    }

    func cached(_ url: URL) -> UIImage? {
        cache.object(forKey: url as NSURL)
    }

    func image(for url: URL) async -> UIImage? {
        if let hit = cached(url) { return hit }
        lock.lock()
        if let task = inFlight[url] {
            lock.unlock()
            return await task.value
        }
        let task = Task<UIImage?, Never> {
            var request = URLRequest(url: url)
            request.cachePolicy = .returnCacheDataElseLoad
            guard let (data, _) = try? await URLSession.shared.data(for: request),
                  let image = UIImage(data: data) else { return nil }
            cache.setObject(image, forKey: url as NSURL, cost: data.count)
            return image
        }
        inFlight[url] = task
        lock.unlock()
        let result = await task.value
        lock.lock()
        inFlight[url] = nil
        lock.unlock()
        return result
    }
}

/// キャッシュ付き画像ビュー
struct CachedImage: View {
    let url: URL?
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().aspectRatio(contentMode: .fill)
                    .transition(.opacity)
            } else {
                Color.clear
            }
        }
        .animation(.easeOut(duration: 0.25), value: image != nil)
        .task(id: url) {
            guard let url else { image = nil; return }
            if let hit = ImageCache.shared.cached(url) {
                image = hit
                return
            }
            image = await ImageCache.shared.image(for: url)
        }
    }
}

/// チャンネルID→アバターURLの解決とキャッシュ（tile形式はアバターを持たないため）
/// URLはUserDefaultsに永続化し、再起動後も即表示。取得は同時8件まで並列。
@MainActor
final class AvatarStore: ObservableObject {
    static let shared = AvatarStore()
    @Published private(set) var urls: [String: URL] = [:]
    /// 動画ID→チャンネルID（tile形式等でchannelIDが取れなかった動画用、永続化）
    @Published private(set) var channelIDByVideo: [String: String] = [:]
    /// 動画ID→チャンネル名（ショート項目は名前を持たないため、永続化）
    @Published private(set) var channelTitleByVideo: [String: String] = [:]
    private var requested = Set<String>()
    private var requestedVideos = Set<String>()
    private var queue: [String] = []
    private var activeCount = 0
    private let maxConcurrent = 4
    private let api = InnerTubeData()
    private static let defaultsKey = "ytlite.avatarURLs"

    private static let videoChannelKey = "ytlite.videoChannelIDs"
    private static let videoChannelTitleKey = "ytlite.videoChannelTitles"

    init() {
        if let saved = UserDefaults.standard.dictionary(forKey: Self.defaultsKey)
            as? [String: String] {
            urls = saved.compactMapValues { URL(string: $0) }
        }
        if let saved = UserDefaults.standard.dictionary(forKey: Self.videoChannelKey)
            as? [String: String] {
            channelIDByVideo = saved
        }
        if let saved = UserDefaults.standard.dictionary(
            forKey: Self.videoChannelTitleKey) as? [String: String] {
            channelTitleByVideo = saved
        }
    }

    /// カード用: channelIDが空なら動画IDから解決してアバターまで取る
    func request(videoID: String, channelID: String) {
        if ITParse.isValidChannelID(channelID) {
            request(channelID)
            return
        }
        if let resolved = channelIDByVideo[videoID] {
            request(resolved)
            return
        }
        guard !requestedVideos.contains(videoID) else { return }
        requestedVideos.insert(videoID)
        Task {
            if let info = await api.channelInfo(forVideo: videoID) {
                channelIDByVideo[videoID] = info.channelID
                UserDefaults.standard.set(channelIDByVideo,
                                          forKey: Self.videoChannelKey)
                if !info.channelTitle.isEmpty {
                    channelTitleByVideo[videoID] = info.channelTitle
                    UserDefaults.standard.set(channelTitleByVideo,
                                              forKey: Self.videoChannelTitleKey)
                }
                request(info.channelID)
            }
        }
    }

    func resolvedChannelID(videoID: String, channelID: String) -> String {
        ITParse.isValidChannelID(channelID)
            ? channelID : (channelIDByVideo[videoID] ?? "")
    }

    func avatarURL(for channelID: String) -> URL? {
        urls[channelID]
    }

    func channelTitle(videoID: String) -> String {
        channelTitleByVideo[videoID] ?? ""
    }

    func request(_ channelID: String) {
        guard ITParse.isValidChannelID(channelID), urls[channelID] == nil,
              !requested.contains(channelID) else { return }
        requested.insert(channelID)
        queue.append(channelID)
        pump()
    }

    func requestAll(_ channelIDs: [String]) {
        // 先頭だけ先読み（残りはカード表示時の request で取る）。
        // アバター取得は1件1.4MB級なので一斉取得は回線を圧迫する
        for id in channelIDs.prefix(12) { request(id) }
    }

    private func pump() {
        while activeCount < maxConcurrent, !queue.isEmpty {
            let channelID = queue.removeFirst()
            activeCount += 1
            Task {
                let url = await api.channelAvatar(id: channelID)
                activeCount -= 1
                if let url {
                    urls[channelID] = url
                    persist()
                    // 画像自体も先読みして表示を速くする
                    _ = await ImageCache.shared.image(for: url)
                }
                pump()
            }
        }
    }

    private func persist() {
        let dict = urls.mapValues { $0.absoluteString }
        UserDefaults.standard.set(dict, forKey: Self.defaultsKey)
    }
}

/// アバターURLのサイズ指定を小さく書き換える（取得を速くする）
func smallAvatarURL(_ url: URL?) -> URL? {
    guard let url else { return nil }
    var text = url.absoluteString
    // ...=s176-c-k-... / ...=s176 形式
    if let range = text.range(of: "=s[0-9]+", options: .regularExpression) {
        text.replaceSubrange(range, with: "=s88")
        return URL(string: text) ?? url
    }
    return url
}
