import Foundation

/// オフライン保存（プログレッシブ形式をファイル保存して再生）
@MainActor
final class DownloadManager: ObservableObject {
    static let shared = DownloadManager()

    struct Item: Identifiable, Codable, Hashable {
        var id: String // videoID
        var title: String
        var channelTitle: String
        var thumbnailURL: URL?
        var fileName: String
        var savedAt: Date
    }

    @Published private(set) var items: [Item] = []
    @Published private(set) var downloadingIDs: Set<String> = []
    @Published var lastError: String?

    private let defaultsKey = "ytlite.downloads"

    private init() {
        if let data = UserDefaults.standard.data(forKey: defaultsKey),
           let decoded = try? JSONDecoder().decode([Item].self, from: data) {
            items = decoded.filter {
                FileManager.default.fileExists(atPath: fileURL(for: $0).path)
            }
        }
    }

    private var directory: URL {
        let base = FileManager.default.urls(for: .documentDirectory,
                                            in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("Downloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir,
                                                 withIntermediateDirectories: true)
        return dir
    }

    func fileURL(for item: Item) -> URL {
        directory.appendingPathComponent(item.fileName)
    }

    func isDownloaded(_ videoID: String) -> Bool {
        items.contains { $0.id == videoID }
    }

    func download(video: VideoItem) async {
        guard !isDownloaded(video.id), !downloadingIDs.contains(video.id) else { return }
        downloadingIDs.insert(video.id)
        lastError = nil
        defer { downloadingIDs.remove(video.id) }
        guard let candidate = await InnerTube.progressiveCandidate(
            videoID: video.id,
            preferHigh: Settings.downloadQuality == "high") else {
            lastError = "ダウンロード可能な形式が見つかりませんでした。"
            return
        }
        var request = URLRequest(url: candidate.url)
        request.setValue(candidate.userAgent, forHTTPHeaderField: "User-Agent")
        do {
            let (tempURL, response) = try await URLSession.shared.download(for: request)
            if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
                lastError = "ダウンロードに失敗しました (HTTP \(http.statusCode))。"
                return
            }
            let fileName = "\(video.id).mp4"
            let destination = directory.appendingPathComponent(fileName)
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: tempURL, to: destination)
            items.insert(Item(id: video.id, title: video.title,
                              channelTitle: video.channelTitle,
                              thumbnailURL: video.thumbnailURL,
                              fileName: fileName, savedAt: Date()), at: 0)
            persist()
        } catch {
            lastError = "ダウンロードに失敗しました: \(error.localizedDescription)"
        }
    }

    func delete(_ item: Item) {
        try? FileManager.default.removeItem(at: fileURL(for: item))
        items.removeAll { $0.id == item.id }
        persist()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(items) {
            UserDefaults.standard.set(data, forKey: defaultsKey)
        }
    }
}
