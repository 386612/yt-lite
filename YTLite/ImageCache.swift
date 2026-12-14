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
            } else {
                Color.clear
            }
        }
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
@MainActor
final class AvatarStore: ObservableObject {
    static let shared = AvatarStore()
    @Published private(set) var urls: [String: URL] = [:]
    private var requested = Set<String>()
    private let api = InnerTubeData()

    func avatarURL(for channelID: String) -> URL? {
        urls[channelID]
    }

    func request(_ channelID: String) {
        guard !channelID.isEmpty, urls[channelID] == nil,
              !requested.contains(channelID) else { return }
        requested.insert(channelID)
        Task {
            if let url = await api.channelAvatar(id: channelID) {
                urls[channelID] = url
            }
        }
    }
}
