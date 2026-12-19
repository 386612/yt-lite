import Foundation
import AVFoundation
import Network

/// Musicの曲キャッシュ。
///
/// 自動ではプレイリスト（いいねした曲を含む）内の曲だけを
/// 対象に、実際に再生した曲の音声ファイルを保存し、次回から
/// キャッシュで再生する。プレイリスト全曲を一括で解決・取得
/// すると曲数分のplayerリクエストが飛んでbot判定を悪化させる
/// ため、再生時に解決済みの音声URLをそのまま使って
/// 1曲ずつ貯める（追加のplayerリクエストは出さない）。
/// 曲行「…」からの手動追加はプレイリスト外の曲も対象で、
/// その曲だけ解決して同じ直列キューで保存する。
/// 上限を超えたら最後に再生したのが古い順に消す。
@MainActor
final class MusicCacheStore: ObservableObject {
    static let shared = MusicCacheStore()

    struct Item: Identifiable, Codable, Hashable {
        var id: String // videoID
        var title: String
        var artist: String
        var thumbnailURL: URL?
        var fileName: String
        var bytes: Int64
        var cachedAt: Date
        var lastPlayedAt: Date
        /// 所属プレイリスト名（表示用）
        var playlistTitles: [String]
        /// 曲の実長（秒）。音声のみ断片化MP4はAVPlayerが
        /// 長さを約2倍に誤認するため、ファイルからは
        /// 取らず保存時に実長を覚える（旧キャッシュはnilで、
        /// 起動時にファイル長から補う）
        var durationSeconds: Int? = nil
    }

    @Published private(set) var items: [Item] = [] {
        didSet {
            // 「オフライン」の有無が変わった時だけ
            // Siri／ショートカットの候補へ反映する
            // （曲数だけの変化で毎回取り直させると、
            // キャッシュ保存のたびに取得が走るため）
            if (oldValue.isEmpty) != (items.isEmpty) {
                SiriShortcutUpdater.refresh()
            }
        }
    }
    @Published private(set) var downloadingIDs: Set<String> = []
    /// 圏外（機内モード等）かどうか。NWPathMonitorで監視し、
    /// オフライン時はプレイリスト／いいねした曲を
    /// キャッシュ済み曲だけで再生するために使う。
    /// 起動直後は判定前でfalseのため、取得失敗時の
    /// キャッシュ代替（MusicView側）と併用する
    @Published private(set) var isOffline = false
    private let pathMonitor = NWPathMonitor()

    /// 再生中の曲（上限超過の自動削除で消さない）
    var protectedID: String?

    /// プレイリストID→曲ID一覧。プレイリストを開く／
    /// シャッフル再生するたびにマージして覚える。
    /// 一覧取得は続き（continuation）を取っていないため
    /// 部分的な場合があり、消えた曲の判定には使わない
    /// （マージのみ。プレイリストから外した曲のキャッシュは
    /// 上限超過の自動削除か手動削除まで残る）
    private var memberships: [String: [String]] = [:]
    private var playlistTitles: [String: String] = [:]
    private var playlistTrackIDs: Set<String> = []

    /// 取得を1曲ずつ直列化する（再生中の帯域を取り合わない）
    private var downloadChain: Task<Void, Never>?

    private let itemsKey = "ytlite.musicCache.items"
    private let membershipsKey = "ytlite.musicCache.playlists"
    private let titlesKey = "ytlite.musicCache.playlistTitles"

    private init() {
        let defaults = UserDefaults.standard
        if let data = defaults.data(forKey: itemsKey),
           let decoded = try? JSONDecoder().decode([Item].self,
                                                    from: data) {
            items = decoded.filter {
                FileManager.default.fileExists(
                    atPath: directory
                        .appendingPathComponent($0.fileName).path)
            }
        }
        if let data = defaults.data(forKey: membershipsKey),
           let decoded = try? JSONDecoder().decode(
               [String: [String]].self, from: data) {
            memberships = decoded
        }
        if let data = defaults.data(forKey: titlesKey),
           let decoded = try? JSONDecoder().decode(
               [String: String].self, from: data) {
            playlistTitles = decoded
        }
        rebuildTrackIDSet()
        backfillDurations()
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let offline = path.status == .unsatisfied
            Task { @MainActor [weak self] in
                self?.isOffline = offline
            }
        }
        pathMonitor.start(queue: .main)
    }

    /// 実長が無い旧キャッシュ分をファイルから補う。
    /// 断片化MP4（moof/mvex入り）はAVPlayerの長さが
    /// 約2倍になるため半分を実長とし、それ以外は
    /// ファイルの長さをそのまま使う。曲情報から実長が
    /// 分かった時点でrecordDurationが正確な値へ上書きする
    private func backfillDurations() {
        let missing = items.filter { $0.durationSeconds == nil }
        guard !missing.isEmpty else { return }
        Task { [weak self] in
            for item in missing {
                guard let self else { return }
                let url = self.directory
                    .appendingPathComponent(item.fileName)
                let asset = AVURLAsset(url: url)
                let raw = (try? await asset.load(.duration))?
                    .seconds ?? 0
                guard raw.isFinite, raw > 0 else { continue }
                let seconds = Self.isFragmentedMP4(url)
                    ? raw / 2 : raw
                if let index = self.items.firstIndex(
                    where: { $0.id == item.id }),
                   self.items[index].durationSeconds == nil {
                    self.items[index].durationSeconds =
                        Int(seconds.rounded())
                    self.persistItems()
                }
            }
        }
    }

    private static func isFragmentedMP4(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url)
        else { return false }
        defer { try? handle.close() }
        let head = (try? handle.read(upToCount: 1_048_576))
            ?? Data()
        return head.range(of: Data("moof".utf8)) != nil
            || head.range(of: Data("mvex".utf8)) != nil
    }

    /// 曲情報側で分かった実長を覚える（補正表示用）
    func recordDuration(videoID: String, seconds: Int) {
        guard seconds > 0,
              let index = items.firstIndex(
                  where: { $0.id == videoID }),
              items[index].durationSeconds != seconds
        else { return }
        items[index].durationSeconds = seconds
        persistItems()
    }

    func durationSeconds(for videoID: String) -> Int? {
        items.first { $0.id == videoID }?.durationSeconds
    }

    private var directory: URL {
        let base = FileManager.default.urls(for: .documentDirectory,
                                            in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("MusicCache",
                                              isDirectory: true)
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        return dir
    }

    var totalBytes: Int64 {
        items.reduce(0) { $0 + $1.bytes }
    }

    func isCached(_ videoID: String) -> Bool {
        items.contains { $0.id == videoID }
    }

    func isPlaylistTrack(_ videoID: String) -> Bool {
        playlistTrackIDs.contains(videoID)
    }

    /// プレイリスト（いいねした曲を含む）に属する
    /// キャッシュ済み曲を、覚えた曲順で返す。
    /// オフラインで曲一覧を取得できない時の代替用。
    /// 所属はマージのみで覚えているため、プレイリストから
    /// 外した曲が混ざる場合がある
    func cachedItems(forPlaylistID id: String) -> [Item] {
        let byID = Dictionary(items.map { ($0.id, $0) },
                              uniquingKeysWith: { first, _ in first })
        return (memberships[id] ?? []).compactMap { byID[$0] }
    }

    /// キャッシュ済みなら再生用ファイルURLを返す
    func fileURL(for videoID: String) -> URL? {
        guard Settings.musicCacheEnabled,
              let item = items.first(where: { $0.id == videoID })
        else { return nil }
        let url = directory.appendingPathComponent(item.fileName)
        return FileManager.default.fileExists(atPath: url.path)
            ? url : nil
    }

    /// プレイリストの曲一覧を覚える（キャッシュ対象の判定用）
    func registerPlaylist(id: String, title: String,
                          trackIDs: [String]) {
        guard !trackIDs.isEmpty else { return }
        var merged = memberships[id] ?? []
        var seen = Set(merged)
        for trackID in trackIDs where seen.insert(trackID).inserted {
            merged.append(trackID)
        }
        memberships[id] = Array(merged.prefix(1000))
        if !title.isEmpty {
            playlistTitles[id] = title
        }
        rebuildTrackIDSet()
        // 既存キャッシュの所属表示も追いつかせる
        var changed = false
        for index in items.indices
        where trackIDs.contains(items[index].id)
            && !title.isEmpty
            && !items[index].playlistTitles.contains(title) {
            items[index].playlistTitles.append(title)
            changed = true
        }
        persistMemberships()
        if changed { persistItems() }
    }

    private func rebuildTrackIDSet() {
        playlistTrackIDs = Set(memberships.values.flatMap { $0 })
    }

    private func titles(for videoID: String) -> [String] {
        memberships.compactMap { id, trackIDs in
            trackIDs.contains(videoID) ? playlistTitles[id] : nil
        }
        .sorted()
    }

    /// 再生中の曲がプレイリスト内なら、解決済みの音声URLで
    /// キャッシュ取得を予約する。音声のみ形式でない候補
    /// （HLS／映像一体）は保存しない（ライブ等）。
    func cacheIfEligible(video: VideoItem,
                         candidate: InnerTube.StreamCandidate) {
        guard Settings.musicCacheEnabled,
              candidate.audioOnlyFormat,
              isPlaylistTrack(video.id),
              !isCached(video.id),
              !downloadingIDs.contains(video.id) else { return }
        downloadingIDs.insert(video.id)
        let previous = downloadChain
        downloadChain = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            _ = await self.download(video: video,
                                    candidate: candidate)
            self.downloadingIDs.remove(video.id)
        }
    }

    /// 曲行「…」からの手動追加。プレイリスト外の曲も対象。
    /// 再生中の曲なら解決済み候補を渡してもらい、追加の
    /// playerリクエストを出さない。それ以外はこの曲だけ
    /// 音声のみで解決する。解決も保存も既存の直列キューに
    /// 並べ、同時に何曲も叩かない。保存できたらtrue
    func cacheManually(
        video: VideoItem,
        candidate: InnerTube.StreamCandidate? = nil) async -> Bool {
        guard Settings.musicCacheEnabled else { return false }
        if isCached(video.id) { return true }
        guard !downloadingIDs.contains(video.id) else { return false }
        downloadingIDs.insert(video.id)
        let previous = downloadChain
        let task = Task { [weak self] () -> Bool in
            await previous?.value
            guard let self else { return false }
            defer { self.downloadingIDs.remove(video.id) }
            var resolved = candidate
            if resolved == nil {
                let resolution = await InnerTube.resolvePlayback(
                    videoID: video.id, audioOnly: true)
                resolved = resolution.candidates.first
            }
            guard let resolved, resolved.audioOnlyFormat
            else { return false }
            return await self.download(video: video,
                                       candidate: resolved)
        }
        downloadChain = Task { _ = await task.value }
        return await task.value
    }

    private func download(video: VideoItem,
                          candidate: InnerTube.StreamCandidate) async -> Bool {
        // 順番待ちの間にOFF／削除されていたらやめる
        guard Settings.musicCacheEnabled, !isCached(video.id)
        else { return isCached(video.id) }
        let fileName = "\(video.id).m4a"
        let destination = directory.appendingPathComponent(fileName)
        let url = StreamProxyLoader.appendingPoToken(
            candidate.url, token: candidate.gvsPoToken)
        var request = URLRequest(url: url)
        request.setValue(candidate.userAgent,
                         forHTTPHeaderField: "User-Agent")
        // 再生経路と同じくRange付きで取る（無しだと403の場合がある）
        request.setValue("bytes=0-", forHTTPHeaderField: "Range")
        do {
            let (tempURL, response) = try await URLSession.shared
                .download(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode
            let size = (try? FileManager.default
                .attributesOfItem(atPath: tempURL.path)[.size]
                as? Int) ?? 0
            guard (status ?? 200) < 400, size > 0 else {
                try? FileManager.default.removeItem(at: tempURL)
                return false
            }
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: tempURL,
                                             to: destination)
        } catch {
            return false
        }
        // エラーページ等を掴んでいないか、音声として
        // 読めるか確かめてから登録する
        let asset = AVURLAsset(url: destination)
        let audioTracks = (try? await asset
            .loadTracks(withMediaType: .audio)) ?? []
        let duration = (try? await asset.load(.duration))?.seconds ?? 0
        guard !audioTracks.isEmpty, duration > 0,
              Settings.musicCacheEnabled else {
            try? FileManager.default.removeItem(at: destination)
            return false
        }
        let bytes = fileSize(at: destination)
        items.removeAll { $0.id == video.id }
        items.insert(Item(id: video.id, title: video.title,
                          artist: video.channelTitle,
                          thumbnailURL: video.thumbnailURL,
                          fileName: fileName, bytes: bytes,
                          cachedAt: Date(), lastPlayedAt: Date(),
                          playlistTitles: titles(for: video.id),
                          durationSeconds:
                              candidate.expectedDuration
                                  .map { Int($0.rounded()) }
                              ?? video.durationSeconds),
                     at: 0)
        persistItems()
        enforceLimit()
        // 上限超過で今入れた曲自体が消えた場合は失敗扱い
        return isCached(video.id)
    }

    /// キャッシュ再生した曲の最終再生時刻を更新する
    /// （上限超過時に古い順で消す判定用）
    func touch(_ videoID: String) {
        guard let index = items.firstIndex(where: { $0.id == videoID })
        else { return }
        items[index].lastPlayedAt = Date()
        persistItems()
    }

    /// 上限超過分を、最後に再生したのが古い順に消す
    func enforceLimit() {
        let limit = Settings.musicCacheLimitBytes
        guard totalBytes > limit else { return }
        let evictable = items
            .filter { $0.id != protectedID }
            .sorted { $0.lastPlayedAt < $1.lastPlayedAt }
        var removed = false
        for item in evictable where totalBytes > limit {
            try? FileManager.default.removeItem(
                at: directory.appendingPathComponent(item.fileName))
            items.removeAll { $0.id == item.id }
            removed = true
        }
        if removed { persistItems() }
    }

    func delete(_ item: Item) {
        try? FileManager.default.removeItem(
            at: directory.appendingPathComponent(item.fileName))
        items.removeAll { $0.id == item.id }
        persistItems()
    }

    /// 曲行「…」からの手動削除
    func delete(videoID: String) {
        guard let item = items.first(where: { $0.id == videoID })
        else { return }
        delete(item)
    }

    func deleteAll() {
        for item in items {
            try? FileManager.default.removeItem(
                at: directory.appendingPathComponent(item.fileName))
        }
        items = []
        persistItems()
    }

    /// ストレージ管理用
    func fileSize(for item: Item) -> Int64 {
        fileSize(at: directory.appendingPathComponent(item.fileName))
    }

    private func fileSize(at url: URL) -> Int64 {
        let values = try? url.resourceValues(
            forKeys: [.totalFileAllocatedSizeKey, .fileSizeKey])
        return Int64(values?.totalFileAllocatedSize
                     ?? values?.fileSize ?? 0)
    }

    private func persistItems() {
        if let data = try? JSONEncoder().encode(items) {
            UserDefaults.standard.set(data, forKey: itemsKey)
        }
    }

    private func persistMemberships() {
        if let data = try? JSONEncoder().encode(memberships) {
            UserDefaults.standard.set(data, forKey: membershipsKey)
        }
        if let data = try? JSONEncoder().encode(playlistTitles) {
            UserDefaults.standard.set(data, forKey: titlesKey)
        }
    }
}
