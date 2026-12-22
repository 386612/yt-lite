import Foundation
import AVFoundation
import Network
import UIKit

/// Musicの曲キャッシュ。
///
/// 自動ではプレイリスト（いいねした曲を含む）内の曲だけを
/// 対象に、実際に再生した曲の音声ファイルと、設定画質
/// （Musicアートワーク画質）のアートワークを保存し、次回から
/// キャッシュで再生・表示する。プレイリスト全曲を一括で解決・取得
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
        /// 保存済みアートワークのファイル名（MusicCache配下。
        /// 旧キャッシュ・取得失敗時はnilで、後から補う）
        var artworkFileName: String? = nil
        /// 保存済みアートワークの容量（上限判定に含める）
        var artworkBytes: Int64? = nil
        /// 保存時の設定画質（長辺px）。設定が変わったら
        /// その画質で取り直す判定に使う
        var artworkQuality: Int? = nil
    }

    @Published private(set) var items: [Item] = [] {
        didSet {
            rebuildArtworkLookup()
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

    /// 既存キャッシュへのアートワーク補完・画質変更時の
    /// 取り直し（直列。失敗分はセッション内では繰り返さず、
    /// オフライン→オンライン復帰時に再試行する）
    private var artworkRefreshTask: Task<Void, Never>?
    /// 補完の実行中に再度補完が要るようになった印
    /// （画質変更・保存完了等）。実行中の対象一覧には
    /// 入っていない分を取りこぼさないよう、完了後に
    /// もう一度対象を数え直す
    private var artworkRefreshPending = false
    private var artworkAttempted: Set<String> = []

    /// リモートのアートワークURL（寸法指定を除いた形）→
    /// 保存済みファイル。表示側がURLだけから保存済みを
    /// 引けるようにする
    private var artworkByRemoteKey:
        [String: (fileName: String, quality: Int)] = [:]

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
            }.map { item in
                // アートワークだけ消えていたら未保存に戻し、
                // 補完の対象にする
                var item = item
                if let artworkFileName = item.artworkFileName,
                   !FileManager.default.fileExists(
                       atPath: directory
                           .appendingPathComponent(
                               artworkFileName).path) {
                    item.artworkFileName = nil
                    item.artworkBytes = nil
                    item.artworkQuality = nil
                }
                return item
            }
            // 参照されていないアートワークの残骸を消す
            // （削除途中の終了等。記録自体が読めなかった
            // 場合は消さない）
            let referenced = Set(items.compactMap {
                $0.artworkFileName
            })
            if let names = try? FileManager.default
                .contentsOfDirectory(atPath: directory.path) {
                for name in names
                where name.hasSuffix(".artwork")
                    && !referenced.contains(name) {
                    try? FileManager.default.removeItem(
                        at: directory.appendingPathComponent(name))
                }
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
        rebuildArtworkLookup()
        backfillDurations()
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let offline = path.status == .unsatisfied
            Task { @MainActor [weak self] in
                guard let self else { return }
                let wasOffline = self.isOffline
                self.isOffline = offline
                if wasOffline, !offline {
                    // 圏外で失敗したアートワーク補完を
                    // オンライン復帰時に再試行する
                    self.artworkAttempted = []
                    self.refreshArtworkIfNeeded()
                }
            }
        }
        pathMonitor.start(queue: .main)
        // 旧キャッシュ（アートワーク未保存）と、設定画質が
        // 変わった分を補う
        refreshArtworkIfNeeded()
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
        items.reduce(0) { $0 + $1.bytes + ($1.artworkBytes ?? 0) }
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

    /// 保存済みアートワークのファイルURLと保存時画質
    func artworkFileURL(
        for item: Item) -> (url: URL, quality: Int)? {
        guard let artworkFileName = item.artworkFileName,
              let quality = item.artworkQuality else { return nil }
        let url = directory
            .appendingPathComponent(artworkFileName)
        return FileManager.default.fileExists(atPath: url.path)
            ? (url, quality) : nil
    }

    /// 曲IDから保存済みアートワークを引く
    func artworkFileURL(
        forVideoID videoID: String) -> (url: URL, quality: Int)? {
        guard let item = items.first(where: { $0.id == videoID })
        else { return nil }
        return artworkFileURL(for: item)
    }

    /// 表示用サムネイルURL。保存済みアートワークがあれば
    /// ローカルファイルを返し、オフラインでも表示できる。
    /// 一覧描画のたびに呼ばれるためファイル存在確認はしない
    /// （起動時に確認済みで、削除時は記録も一緒に消える）
    func displayThumbnailURL(for item: Item) -> URL? {
        guard let artworkFileName = item.artworkFileName,
              item.artworkQuality != nil else {
            return item.thumbnailURL
        }
        return directory.appendingPathComponent(artworkFileName)
    }

    /// リモートURLから保存済みアートワークを引く。
    /// 寸法指定だけ違うURL（棚544px／曲行120px等）でも
    /// 同じ画像として当たるよう、キーは寸法指定を除いて作る
    func localArtwork(
        forRemoteURL url: URL) -> (url: URL, quality: Int)? {
        guard !url.isFileURL,
              let entry = artworkByRemoteKey[
                  Self.artworkRemoteKey(url)] else { return nil }
        // 表示のたびに呼ばれるためファイル存在確認はしない
        // （起動時に確認済みで、削除時は記録も一緒に消える）
        return (directory.appendingPathComponent(entry.fileName),
                entry.quality)
    }

    private func rebuildArtworkLookup() {
        var lookup: [String: (fileName: String, quality: Int)] = [:]
        for item in items {
            guard let thumbnailURL = item.thumbnailURL,
                  let artworkFileName = item.artworkFileName,
                  let quality = item.artworkQuality else { continue }
            lookup[Self.artworkRemoteKey(thumbnailURL)] =
                (artworkFileName, quality)
        }
        artworkByRemoteKey = lookup
    }

    private static func artworkRemoteKey(_ url: URL) -> String {
        let text = url.absoluteString
        if text.contains("i.ytimg.com/vi/") {
            // 形式名（maxresdefault等）が違っても同じ動画の
            // サムネイルとして当てる
            let parts = url.pathComponents
            if let viIndex = parts.firstIndex(of: "vi"),
               viIndex + 1 < parts.count {
                return "ytimg:" + parts[viIndex + 1]
            }
        }
        if text.contains("googleusercontent.com") {
            // 末尾の寸法指定（=w120-h120-...）を除く
            if let equal = text.lastIndex(of: "="),
               !text[text.index(after: equal)...].contains("/") {
                return String(text[..<equal])
            }
            return text
        }
        var components = URLComponents(url: url,
                                       resolvingAgainstBaseURL: false)
        components?.query = nil
        components?.fragment = nil
        return components?.string ?? text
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
        // 保存済みでもアートワーク未保存・画質変更分は補う
        if isCached(video.id) {
            refreshArtworkIfNeeded()
            return
        }
        guard Settings.musicCacheEnabled,
              candidate.audioOnlyFormat,
              isPlaylistTrack(video.id),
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
        if isCached(video.id) {
            refreshArtworkIfNeeded()
            return true
        }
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
        var request = AppNetwork.request(url: url)
        request.setValue(candidate.userAgent,
                         forHTTPHeaderField: "User-Agent")
        // 再生経路と同じくRange付きで取る（無しだと403の場合がある）
        request.setValue("bytes=0-", forHTTPHeaderField: "Range")
        do {
            let (tempURL, response) = try await AppNetwork.session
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
        // アートワークも設定画質で一緒に保存する。
        // 取れなくても音声の保存は成功とし、後から補う
        let artworkQuality = Settings.musicArtworkQuality
        let artwork = await Self.fetchArtwork(
            sourceURL: video.thumbnailURL, quality: artworkQuality)
        var artworkFileName: String? = nil
        var artworkBytes: Int64? = nil
        if let artwork {
            let name = Self.artworkFileName(
                videoID: video.id, quality: artworkQuality)
            let artworkURL = directory
                .appendingPathComponent(name)
            if (try? artwork.write(to: artworkURL,
                                   options: .atomic)) != nil {
                artworkFileName = name
                artworkBytes = fileSize(at: artworkURL)
            }
        }
        guard Settings.musicCacheEnabled else {
            try? FileManager.default.removeItem(at: destination)
            if let artworkFileName {
                try? FileManager.default.removeItem(
                    at: directory
                        .appendingPathComponent(artworkFileName))
            }
            return false
        }
        let bytes = fileSize(at: destination)
        // 同IDの旧記録が残っていたら旧アートワークも消す
        for old in items where old.id == video.id {
            if let oldArtwork = old.artworkFileName,
               oldArtwork != artworkFileName {
                try? FileManager.default.removeItem(
                    at: directory
                        .appendingPathComponent(oldArtwork))
            }
        }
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
                              ?? video.durationSeconds,
                          artworkFileName: artworkFileName,
                          artworkBytes: artworkBytes,
                          artworkQuality: artworkFileName == nil
                              ? nil : artworkQuality),
                     at: 0)
        persistItems()
        enforceLimit()
        // アートワーク取得中に画質設定が変わっていたら、
        // 保存した旧画質のままにせず新しい画質で補う
        // （補完が実行中なら完了後の数え直しに回る）
        if Settings.musicArtworkQuality != artworkQuality {
            refreshArtworkIfNeeded()
        }
        // 上限超過で今入れた曲自体が消えた場合は失敗扱い
        return isCached(video.id)
    }

    private static func artworkFileName(videoID: String,
                                        quality: Int) -> String {
        // 画質をファイル名に含める。設定変更で取り直した時に
        // URLが変わり、メモリ上の旧画像が残らない
        "\(videoID)-\(quality).artwork"
    }

    /// アートワーク未保存・設定画質と違う保存済み曲を補う。
    /// 旧キャッシュ分と画質設定変更分が対象。取得は直列で、
    /// 失敗した曲はセッション内では繰り返さない
    /// （オンライン復帰時に再試行する）
    func refreshArtworkIfNeeded() {
        guard Settings.musicCacheEnabled, !isOffline
        else { return }
        // 実行中なら対象を数え直す印だけ付ける。画質変更や
        // 保存完了が実行中の対象一覧に入っていない分も、
        // 完了後の数え直しで拾えるようにする
        guard artworkRefreshTask == nil else {
            artworkRefreshPending = true
            return
        }
        let quality = Settings.musicArtworkQuality
        let targets = items.filter { item in
            guard item.thumbnailURL != nil else { return false }
            let needsArtwork = item.artworkFileName == nil
                || item.artworkQuality != quality
                || artworkFileURL(for: item) == nil
            guard needsArtwork else { return false }
            return !artworkAttempted.contains(
                "\(item.id)|\(quality)|"
                    + (item.thumbnailURL?.absoluteString ?? ""))
        }
        guard !targets.isEmpty else { return }
        artworkRefreshTask = Task { [weak self] in
            guard let self else { return }
            var qualityChanged = false
            for target in targets {
                guard Settings.musicCacheEnabled, !self.isOffline
                else { break }
                // 設定が途中で変わったら新しい画質でやり直す
                guard Settings.musicArtworkQuality == quality
                else {
                    qualityChanged = true
                    break
                }
                let attemptKey = "\(target.id)|\(quality)|"
                    + (target.thumbnailURL?.absoluteString ?? "")
                self.artworkAttempted.insert(attemptKey)
                let data = await Self.fetchArtwork(
                    sourceURL: target.thumbnailURL,
                    quality: quality)
                // 取得中に画質が変わっていたら旧画質は
                // 保存せず、新しい画質でやり直す（最後の
                // 1曲で変わった場合も取りこぼさない）
                guard Settings.musicArtworkQuality == quality
                else {
                    qualityChanged = true
                    break
                }
                guard let data,
                      self.items.contains(where: {
                          $0.id == target.id
                              && $0.thumbnailURL
                                  == target.thumbnailURL
                      })
                else { continue }
                let name = Self.artworkFileName(
                    videoID: target.id, quality: quality)
                let artworkURL = self.directory
                    .appendingPathComponent(name)
                guard (try? data.write(to: artworkURL,
                                       options: .atomic)) != nil
                else { continue }
                // 取得中に削除・差し替えされていたら残さない
                guard let currentIndex = self.items.firstIndex(
                          where: { $0.id == target.id }),
                      self.items[currentIndex].thumbnailURL
                          == target.thumbnailURL
                else {
                    try? FileManager.default
                        .removeItem(at: artworkURL)
                    continue
                }
                let oldArtwork = self.items[currentIndex]
                    .artworkFileName
                self.items[currentIndex].artworkFileName = name
                self.items[currentIndex].artworkBytes =
                    self.fileSize(at: artworkURL)
                self.items[currentIndex].artworkQuality = quality
                if let oldArtwork, oldArtwork != name {
                    try? FileManager.default.removeItem(
                        at: self.directory
                            .appendingPathComponent(oldArtwork))
                }
                self.persistItems()
                // アートワーク分も上限に含める
                self.enforceLimit()
            }
            // 最後の取得の後・完了直前に画質が変わった分や、
            // 実行中に補完が要るようになった分も拾う。
            // ここから下は同期区間なので、判定と後始末の
            // 間に画質変更（メインスレッド）が割り込まない
            if Settings.musicArtworkQuality != quality {
                qualityChanged = true
            }
            self.artworkRefreshTask = nil
            let shouldRerun = qualityChanged
                || self.artworkRefreshPending
            self.artworkRefreshPending = false
            if shouldRerun {
                self.refreshArtworkIfNeeded()
            }
        }
    }

    /// 設定画質のアートワークを取得し、長辺が設定画質を
    /// 超えない形で保存用データにする。取得先の決め方は
    /// 表示時（ImageCache）と同じで、googleusercontent系は
    /// 寸法指定を書き換え、i.ytimg系は16:9形式だけを使う
    /// （256pxはmqdefault、それ以外はmaxresdefault→
    /// hq720→mqdefault。4:3黒帯入りのsd/hqは使わない）
    private static func fetchArtwork(sourceURL: URL?,
                                     quality: Int) async -> Data? {
        guard let sourceURL, !sourceURL.isFileURL else {
            return nil
        }
        let candidates: [URL]
        let transformed = MusicArtworkURL.transform(
            sourceURL, size: quality)
        if transformed.absoluteString.contains("i.ytimg.com/vi/") {
            let names = quality == 256
                ? ["mqdefault", "hq720", "maxresdefault"]
                : ["maxresdefault", "hq720", "mqdefault"]
            candidates = names.compactMap { name in
                URL(string: transformed.absoluteString
                    .replacingOccurrences(
                        of: "/maxresdefault.jpg",
                        with: "/\(name).jpg"))
            }
        } else {
            candidates = [transformed]
        }
        for candidate in candidates {
            var request = AppNetwork.request(url: candidate)
            // 表示時に取得済みならHTTPキャッシュから使う
            request.cachePolicy = .returnCacheDataElseLoad
            request.timeoutInterval = 15
            guard let (data, response) = try? await AppNetwork
                    .session.data(for: request),
                  (response as? HTTPURLResponse)?.statusCode == 200,
                  !data.isEmpty, data.count <= 12 * 1024 * 1024
            else { continue }
            // デコードと再圧縮はメインスレッドを塞がない
            let encoded = await Task.detached(
                priority: .utility) { () -> Data? in
                guard let image = ImageCache.decode(
                    data, maxPixelSize: quality),
                    image.size.width >= 16,
                    image.size.height >= 16 else { return nil }
                // maxresdefaultが無い動画の代替小画像
                // （120x90）は失敗扱いにして次を試す
                if candidate.absoluteString
                    .contains("maxresdefault"),
                   image.size.width < 320 { return nil }
                let alpha = image.cgImage?.alphaInfo
                let hasAlpha = alpha == .first || alpha == .last
                    || alpha == .premultipliedFirst
                    || alpha == .premultipliedLast
                return hasAlpha
                    ? image.pngData()
                    : image.jpegData(compressionQuality: 0.92)
            }.value
            if let encoded, !encoded.isEmpty {
                return encoded
            }
        }
        return nil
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
            removeFiles(of: item)
            items.removeAll { $0.id == item.id }
            removed = true
        }
        if removed { persistItems() }
    }

    /// 音声とアートワークの両方を消す
    private func removeFiles(of item: Item) {
        try? FileManager.default.removeItem(
            at: directory.appendingPathComponent(item.fileName))
        if let artworkFileName = item.artworkFileName {
            try? FileManager.default.removeItem(
                at: directory
                    .appendingPathComponent(artworkFileName))
        }
    }

    func delete(_ item: Item) {
        removeFiles(of: item)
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
            removeFiles(of: item)
        }
        items = []
        persistItems()
    }

    /// ストレージ管理用（音声＋アートワーク）
    func fileSize(for item: Item) -> Int64 {
        var total = fileSize(
            at: directory.appendingPathComponent(item.fileName))
        if let artworkFileName = item.artworkFileName {
            total += fileSize(
                at: directory
                    .appendingPathComponent(artworkFileName))
        }
        return total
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
