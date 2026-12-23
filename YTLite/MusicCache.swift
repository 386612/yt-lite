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
/// ストレージ管理で「保存しないプレイリスト」に指定した
/// プレイリスト（いいねした曲を含む）から再生した曲は
/// 自動保存しない（再生元で判定。同じ曲を除外していない
/// プレイリストから再生すれば保存し、手動追加も保存する。
/// 保存済みの曲は指定しても消さない）。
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
    /// 自動保存しないプレイリストのID（VL接頭辞を除いた
    /// 形。いいねした曲はFEmusic_liked_videos）。
    /// ストレージ管理の一覧で指定し、端末に保存する
    @Published private(set) var cacheExcludedPlaylistIDs:
        Set<String> = []
    @Published var lastError: String?

    /// 取得中タスクの世代。削除・全削除で世代を進め、
    /// 完了した旧タスクが記録を復活させないようにする
    private var generation = 0
    private var itemGenerations: [String: Int] = [:]
    /// 曲ごとの現行取得タスク識別子。旧タスクの後始末が
    /// 新タスクのdownloadingIDsを消さないようにする
    private var activeTokens: [String: UUID] = [:]
    /// 403で失敗した曲の再取得抑制期限。再生のたびに
    /// 取得を繰り返さない（手動追加は抑制を無視する）
    private var failureSuppression: [String: Date] = [:]
    /// 自動キャッシュ予約診断の直近履歴。Diagは直近1件
    /// 上書きのため、早期終了の理由が次の記録（予約成功
    /// 等）で潰れないよう、ここで直近分を束ねてから
    /// 記録する。タイトル・曲ID・プレイリストIDは含めない
    private var cacheReserveDiagLines: [String] = []
    private var cacheReserveDiagSeq = 0
    /// 直列キューの上限。これを超えた自動キャッシュは
    /// 候補が古くなるため予約しない
    private static let maxQueuedDownloads = 32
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
    private let excludedKey =
        "ytlite.musicCache.excludedPlaylists"

    private init() {
        let defaults = UserDefaults.standard
        var recordsReadable = true
        if let data = defaults.data(forKey: itemsKey) {
            if let decoded = try? JSONDecoder()
                .decode([Item].self, from: data) {
                items = decoded.compactMap { item in
                    var item = item
                    let url = directory
                        .appendingPathComponent(item.fileName)
                    let size = (try? FileManager.default
                        .attributesOfItem(atPath: url.path)[.size]
                        as? Int) ?? 0
                    // 消えた・空のファイルの記録は残さない
                    // （オンライン再生へ落ちられるようにする）
                    guard size > 0 else { return nil }
                    // 容量記録を実ファイルへ合わせる
                    item.bytes = fileSize(at: url)
                    // アートワークだけ消えていたら未保存に
                    // 戻し、補完の対象にする
                    if let artworkFileName = item.artworkFileName {
                        let artworkURL = directory
                            .appendingPathComponent(artworkFileName)
                        if FileManager.default.fileExists(
                            atPath: artworkURL.path) {
                            item.artworkBytes =
                                fileSize(at: artworkURL)
                        } else {
                            item.artworkFileName = nil
                            item.artworkBytes = nil
                            item.artworkQuality = nil
                        }
                    }
                    return item
                }
            } else {
                // 記録自体が読めない場合は実ファイルを消さない
                recordsReadable = false
            }
        }
        if recordsReadable {
            cleanupOrphanFiles()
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
        if let excluded = defaults.stringArray(
            forKey: excludedKey) {
            cacheExcludedPlaylistIDs = Set(excluded)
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

    /// 記録から参照されていないファイル（取得途中・
    /// 削除途中で終了した.m4a／アートワーク／部分取得の
    /// 残骸）を掃除し、容量管理と実ファイルを一致させる
    private func cleanupOrphanFiles() {
        var referenced = Set(items.map(\.fileName))
        referenced.formUnion(items.compactMap(\.artworkFileName))
        guard let names = try? FileManager.default
            .contentsOfDirectory(atPath: directory.path)
        else { return }
        for name in names where !referenced.contains(name) {
            try? FileManager.default.removeItem(
                at: directory.appendingPathComponent(name))
        }
    }

    private func isCurrent(videoID: String, token: UUID,
                           generation: Int,
                           itemGeneration: Int) -> Bool {
        generation == self.generation
            && itemGeneration == (itemGenerations[videoID] ?? 0)
            && activeTokens[videoID] == token
    }

    /// 候補URLが失効している／間近か、予約から時間が
    /// 経ちすぎていないか
    private static func isStaleCandidate(
        _ candidate: InnerTube.StreamCandidate,
        enqueuedAt: Date) -> Bool {
        if Date().timeIntervalSince(enqueuedAt) > 600 {
            return true
        }
        guard let components = URLComponents(
                  url: candidate.url,
                  resolvingAgainstBaseURL: false),
              let expireText = components.queryItems?
                  .first(where: { $0.name == "expire" })?.value,
              let expire = TimeInterval(expireText)
        else { return false }
        return expire < Date().timeIntervalSince1970 + 60
    }

    /// 候補失効診断用（予約からの経過とURL期限までの残り。
    /// URL自体・トークン値は含めない）
    private static func staleCandidateDetail(
        _ candidate: InnerTube.StreamCandidate,
        enqueuedAt: Date) -> String {
        let elapsed = Int(Date().timeIntervalSince(enqueuedAt))
        var expireIn = "none"
        if let components = URLComponents(
               url: candidate.url,
               resolvingAgainstBaseURL: false),
           let expireText = components.queryItems?
               .first(where: { $0.name == "expire" })?.value,
           let expire = TimeInterval(expireText) {
            expireIn = "\(Int(expire - Date().timeIntervalSince1970))s"
        }
        return "elapsed=\(elapsed)s expireIn=\(expireIn)"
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

    /// いいねした曲のbrowseID（除外指定のIDも兼ねる）
    nonisolated static let likedBrowseID = "FEmusic_liked_videos"

    /// browseID（VL…／PL…／いいねした曲）を除外指定の
    /// IDへそろえる。開き方でVL接頭辞の有無が変わっても
    /// 同じプレイリストとして判定するため
    nonisolated static func canonicalPlaylistID(_ browseID: String) -> String {
        if browseID.hasPrefix("VL"), browseID.count > 2 {
            return String(browseID.dropFirst(2))
        }
        return browseID
    }

    /// プレイリスト（いいねした曲を含む）のbrowseIDか。
    /// アルバム／アーティストは対象にしない
    nonisolated static func isPlaylistBrowseID(_ browseID: String) -> Bool {
        browseID.hasPrefix("VL") || browseID.hasPrefix("PL")
            || browseID.hasPrefix("OLAK")
            || browseID == likedBrowseID
    }

    func isCacheExcluded(browseID: String) -> Bool {
        cacheExcludedPlaylistIDs.contains(
            Self.canonicalPlaylistID(browseID))
    }

    /// ストレージ管理の一覧からの除外指定（保存される）
    func setCacheExcluded(_ excluded: Bool, browseID: String) {
        let id = Self.canonicalPlaylistID(browseID)
        if excluded {
            cacheExcludedPlaylistIDs.insert(id)
        } else {
            cacheExcludedPlaylistIDs.remove(id)
        }
        UserDefaults.standard.set(
            Array(cacheExcludedPlaylistIDs).sorted(),
            forKey: excludedKey)
    }

    /// 覚えているプレイリスト名（除外一覧で、取得でき
    /// なかった指定済み分を表示するため）
    func knownPlaylistTitle(browseID: String) -> String? {
        playlistTitles[browseID]
            ?? playlistTitles["VL" + browseID]
    }

    /// 自動保存の対象か。再生元プレイリストが分かる場合は
    /// 再生元で判定する（除外中なら保存せず、除外して
    /// いなければ所属記録が無くても保存する）。再生元が
    /// 不明・プレイリスト以外（クイックピック／検索／
    /// アルバム等）は従来通り所属記録で判定する
    func shouldAutoCache(videoID: String,
                         sourceBrowseID: String?) -> Bool {
        autoCacheSkipReason(videoID: videoID,
                            sourceBrowseID: sourceBrowseID) == nil
    }

    /// 自動保存しない理由コード（対象ならnil）。予約診断で
    /// 「除外プレイリスト」と「所属記録なし」を区別する
    /// ため、判定本体をここへ一本化する
    func autoCacheSkipReason(videoID: String,
                             sourceBrowseID: String?) -> String? {
        if let sourceBrowseID,
           Self.isPlaylistBrowseID(sourceBrowseID) {
            return isCacheExcluded(browseID: sourceBrowseID)
                ? "excluded-playlist" : nil
        }
        // 再生元不明（検索・クイックピック・キュー追加等）
        // でも、所属記録があるプレイリストが全部
        // 「保存しない」指定なら保存しない。除外していない
        // プレイリストにも属していれば従来通り保存する
        let owners = memberships.filter {
            $0.value.contains(videoID)
        }.map { $0.key }
        guard !owners.isEmpty else { return "no-membership" }
        return owners.contains {
            !isCacheExcluded(browseID: $0)
        } ? nil : "all-owners-excluded"
    }

    /// 自動キャッシュ予約診断へ1行追加する（直近16件を
    /// 束ねてDiag.cacheReserveへ記録し、理由を潰さない）。
    /// 手動追加分は呼び出し側でmanual=を付ける
    func recordCacheReserveDiagnostic(_ text: String) {
        cacheReserveDiagSeq += 1
        cacheReserveDiagLines.append(
            "#\(cacheReserveDiagSeq) \(text)")
        if cacheReserveDiagLines.count > 16 {
            cacheReserveDiagLines.removeFirst(
                cacheReserveDiagLines.count - 16)
        }
        Diag.record(Diag.cacheReserve,
                    cacheReserveDiagLines
                        .joined(separator: "\n"))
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
                         candidate: InnerTube.StreamCandidate,
                         sourceBrowseID: String? = nil) {
        // 保存済みでもアートワーク未保存・画質変更分は補う
        if isCached(video.id) {
            refreshArtworkIfNeeded()
            recordCacheReserveDiagnostic(
                "reason=already-cached")
            return
        }
        // 早期終了は全部、理由コードで予約診断へ残す
        // （無言で終わると「なぜ保存されないか」が
        // 切り分けられないため。ID・タイトルは含めない）
        guard Settings.musicCacheEnabled else {
            recordCacheReserveDiagnostic("reason=cache-off")
            return
        }
        guard candidate.audioOnlyFormat else {
            recordCacheReserveDiagnostic(
                "reason=not-audio-format kind="
                    + "\(String(describing: candidate.streamKind))")
            return
        }
        if let skipReason = autoCacheSkipReason(
            videoID: video.id, sourceBrowseID: sourceBrowseID) {
            // 再生元プレイリストID自体は含めず、種別だけ出す
            let sourceKind: String
            if let sourceBrowseID {
                sourceKind = Self.isPlaylistBrowseID(sourceBrowseID)
                    ? "playlist" : "non-playlist"
            } else {
                sourceKind = "none"
            }
            recordCacheReserveDiagnostic(
                "reason=\(skipReason) source=\(sourceKind)")
            return
        }
        guard !downloadingIDs.contains(video.id) else {
            recordCacheReserveDiagnostic(
                "reason=already-queued"
                    + " queued=\(downloadingIDs.count)")
            return
        }
        guard downloadingIDs.count < Self.maxQueuedDownloads
        else {
            recordCacheReserveDiagnostic(
                "reason=queue-full"
                    + " queued=\(downloadingIDs.count)"
                    + " limit=\(Self.maxQueuedDownloads)")
            return
        }
        // 403で失敗した曲は抑制期間中、再生のたびに
        // 取得を繰り返さない
        if let until = failureSuppression[video.id],
           until > Date() {
            recordCacheReserveDiagnostic(
                "reason=403-suppressed remaining="
                    + "\(Int(until.timeIntervalSinceNow))s")
            return
        }
        // 上限より大きい曲は保存しない（他曲を消して
        // 場所を作らない）
        if let estimated = candidate.estimatedBytes,
           estimated > Settings.musicCacheLimitBytes {
            recordCacheReserveDiagnostic(
                "reason=estimated-over-limit"
                    + " estimated=\(estimated)"
                    + " limit=\(Settings.musicCacheLimitBytes)")
            return
        }
        let token = UUID()
        let enqueuedAt = Date()
        let startGeneration = generation
        let startItemGeneration = itemGenerations[video.id] ?? 0
        activeTokens[video.id] = token
        downloadingIDs.insert(video.id)
        // 位置は取得中＋待ち行列の中の順番（1始まり）
        recordCacheReserveDiagnostic(
            "result=reserved"
                + " position=\(downloadingIDs.count)"
                + " queued=\(downloadingIDs.count)")
        let previous = downloadChain
        downloadChain = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            defer {
                if self.activeTokens[video.id] == token {
                    self.activeTokens[video.id] = nil
                    self.downloadingIDs.remove(video.id)
                }
            }
            guard self.isCurrent(
                videoID: video.id, token: token,
                generation: startGeneration,
                itemGeneration: startItemGeneration)
            else {
                self.recordCacheReserveDiagnostic(
                    "reason=superseded stage=queue-start"
                        + " elapsed="
                        + "\(Int(Date().timeIntervalSince(enqueuedAt)))s")
                return
            }
            // 長待ちで候補が古くなったら捨てる。自動
            // キャッシュで再解決すると追加のplayer
            // リクエストが出るため、次回再生時に再予約する
            guard !Self.isStaleCandidate(candidate,
                                         enqueuedAt: enqueuedAt)
            else {
                self.recordCacheReserveDiagnostic(
                    "reason=stale-candidate "
                        + Self.staleCandidateDetail(
                            candidate, enqueuedAt: enqueuedAt))
                return
            }
            _ = await self.download(
                video: video, candidate: candidate, token: token,
                generation: startGeneration,
                itemGeneration: startItemGeneration,
                // 再生元不明の自動取得も空文字で渡し、
                // 手動追加（nil）と区別して除外再判定する
                autoSourceBrowseID: sourceBrowseID ?? "")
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
        guard Settings.musicCacheEnabled else {
            Settings.musicCacheDebug = "stage=manual reason=cache-off"
            recordCacheReserveDiagnostic("manual=cache-off")
            return false
        }
        if isCached(video.id) {
            refreshArtworkIfNeeded()
            recordCacheReserveDiagnostic("manual=already-cached")
            return true
        }
        guard !downloadingIDs.contains(video.id) else {
            Settings.musicCacheDebug =
                "stage=manual reason=already-queued"
                + " queued=\(downloadingIDs.count)"
            recordCacheReserveDiagnostic(
                "manual=already-queued"
                    + " queued=\(downloadingIDs.count)")
            return false
        }
        guard downloadingIDs.count < Self.maxQueuedDownloads
        else {
            Settings.musicCacheDebug =
                "stage=manual reason=queue-full"
                + " queued=\(downloadingIDs.count)"
            recordCacheReserveDiagnostic(
                "manual=queue-full"
                    + " queued=\(downloadingIDs.count)"
                    + " limit=\(Self.maxQueuedDownloads)")
            return false
        }
        // 手動追加は403抑制を無視して試す
        failureSuppression[video.id] = nil
        let token = UUID()
        let enqueuedAt = Date()
        let startGeneration = generation
        let startItemGeneration = itemGenerations[video.id] ?? 0
        activeTokens[video.id] = token
        downloadingIDs.insert(video.id)
        recordCacheReserveDiagnostic(
            "manual=reserved"
                + " position=\(downloadingIDs.count)"
                + " queued=\(downloadingIDs.count)"
                + " candidate=\(candidate != nil)")
        let previous = downloadChain
        let task = Task { [weak self] () -> Bool in
            await previous?.value
            guard let self else { return false }
            defer {
                if self.activeTokens[video.id] == token {
                    self.activeTokens[video.id] = nil
                    self.downloadingIDs.remove(video.id)
                }
            }
            guard self.isCurrent(
                videoID: video.id, token: token,
                generation: startGeneration,
                itemGeneration: startItemGeneration)
            else {
                self.recordCacheReserveDiagnostic(
                    "manual=superseded stage=queue-start"
                        + " elapsed="
                        + "\(Int(Date().timeIntervalSince(enqueuedAt)))s")
                return false
            }
            var resolved = candidate
            // 渡された候補が長待ちで古くなったら再解決する
            if let current = resolved,
               Self.isStaleCandidate(current,
                                     enqueuedAt: enqueuedAt) {
                self.recordCacheReserveDiagnostic(
                    "manual=stale-reresolve "
                        + Self.staleCandidateDetail(
                            current, enqueuedAt: enqueuedAt))
                resolved = nil
            }
            if resolved == nil {
                let resolution = await InnerTube.resolvePlayback(
                    videoID: video.id, audioOnly: true)
                resolved = resolution.candidates.first
            }
            guard let resolved, resolved.audioOnlyFormat,
                  self.isCurrent(
                      videoID: video.id, token: token,
                      generation: startGeneration,
                      itemGeneration: startItemGeneration)
            else {
                Settings.musicCacheDebug =
                    "stage=manual reason="
                    + (resolved == nil
                        ? "resolve-nil"
                        : "format kind="
                            + "\(String(describing: resolved?.streamKind))")
                // 解決できても取得開始直前に無効化されていた
                // 場合は形式理由と区別する
                if let resolved, resolved.audioOnlyFormat {
                    self.recordCacheReserveDiagnostic(
                        "manual=superseded stage=resolve-end")
                } else {
                    self.recordCacheReserveDiagnostic(
                        resolved == nil
                            ? "manual=resolve-nil"
                            : "manual=not-audio-format kind="
                                + "\(String(describing: resolved?.streamKind))")
                }
                return false
            }
            if let estimated = resolved.estimatedBytes,
               estimated > Settings.musicCacheLimitBytes {
                Settings.musicCacheDebug =
                    "stage=manual reason=estimated-over-limit"
                    + " estimated=\(estimated)"
                    + " limit=\(Settings.musicCacheLimitBytes)"
                self.recordCacheReserveDiagnostic(
                    "manual=estimated-over-limit"
                        + " estimated=\(estimated)"
                        + " limit=\(Settings.musicCacheLimitBytes)")
                return false
            }
            return await self.download(
                video: video, candidate: resolved, token: token,
                generation: startGeneration,
                itemGeneration: startItemGeneration)
        }
        downloadChain = Task { _ = await task.value }
        return await task.value
    }

    /// autoSourceBrowseIDがnilの取得は手動追加で、
    /// 除外指定より優先して保存する。自動取得は順番待ち・
    /// 取得の途中で除外指定されたら保存しない
    private func download(video: VideoItem,
                          candidate: InnerTube.StreamCandidate,
                          token: UUID, generation: Int,
                          itemGeneration: Int,
                          autoSourceBrowseID: String? = nil)
        async -> Bool {
        func autoSkipReason() -> String? {
            // 手動追加（autoSourceBrowseID=nilで呼ばれる
            // 経路）は除外指定より優先する。自動取得は
            // cacheIfEligibleが再生元（不明含む）を渡すため、
            // ここでもshouldAutoCacheで再判定する
            guard let autoSourceBrowseID else { return nil }
            return autoCacheSkipReason(
                videoID: video.id,
                sourceBrowseID: autoSourceBrowseID.isEmpty
                    ? nil : autoSourceBrowseID)
        }
        func isExcludedAutoSource() -> Bool {
            autoSkipReason() != nil
        }
        // 取得開始直前・登録直前の再判定で外れた理由
        // （世代切替等の無効化と、除外指定への変更を区別）
        func rejudgeReason() -> String {
            if !self.isCurrent(videoID: video.id, token: token,
                               generation: generation,
                               itemGeneration: itemGeneration) {
                return "superseded"
            }
            return autoSkipReason() ?? "superseded"
        }
        let manual = autoSourceBrowseID == nil
        let reasonPrefix = manual ? "manual=" : "reason="
        func isCurrent() -> Bool {
            self.isCurrent(videoID: video.id, token: token,
                      generation: generation,
                      itemGeneration: itemGeneration)
                && !isExcludedAutoSource()
        }
        // 順番待ちの間にOFF／削除されていたらやめる。
        // 再判定で外れた理由は予約診断へ残す
        guard Settings.musicCacheEnabled else {
            recordCacheReserveDiagnostic(
                "\(reasonPrefix)cache-off stage=download-start")
            return isCached(video.id)
        }
        guard !isCached(video.id) else {
            recordCacheReserveDiagnostic(
                "\(reasonPrefix)already-cached"
                    + " stage=download-start")
            return true
        }
        guard isCurrent() else {
            recordCacheReserveDiagnostic(
                "\(reasonPrefix)\(rejudgeReason())"
                    + " stage=download-start-rejudge")
            return isCached(video.id)
        }
        let fileName = "\(video.id).m4a"
        let destination = directory.appendingPathComponent(fileName)
        let expectedDuration = candidate.expectedDuration
            ?? video.durationSeconds.map { Double($0) }
        // 全体長が上限を超える曲は取得を始めない
        if let contentLength = candidate.contentLength,
           contentLength > Settings.musicCacheLimitBytes {
            Settings.musicCacheDebug =
                "stage=limit reason=content-length-over-limit"
                + " contentLength=\(contentLength)"
                + " limit=\(Settings.musicCacheLimitBytes)"
            recordCacheReserveDiagnostic(
                "\(reasonPrefix)content-length-over-limit"
                    + " stage=download-start"
                    + " contentLength=\(contentLength)"
                    + " limit=\(Settings.musicCacheLimitBytes)")
            return false
        }
        var fetchCandidate = candidate
        // トークンは通常再生と全く同じ共通経路
        // （InnerTube.gvsPoToken）で、取得直前に取り直す。
        // 候補に付いている分が古い／識別子が変わっていた
        // 場合も現在の文脈・識別子のトークンに揃う。
        // pot無しでは先頭約60秒分を超える範囲取得が403に
        // なる（VM実測）ため、キャッシュ取得は発行完了まで
        // 最大30秒待つ。発行できなければ候補の既存トークン
        // （無ければ無し）のまま進む。playerリクエストは
        // 増えない
        if let token = await mintGvsPoToken(
            for: fetchCandidate) {
            fetchCandidate.gvsPoToken = token
        }
        guard isCurrent() else {
            recordCacheReserveDiagnostic(
                "\(reasonPrefix)\(rejudgeReason())"
                    + " stage=download-start-rejudge"
                    + " after=token")
            return false
        }
        var result = await fetchAudio(
            fetchCandidate, to: destination,
            expectedDuration: expectedDuration,
            isCurrent: isCurrent)
        if !result.ok, result.status == 403, isCurrent(),
           let token = await mintGvsPoToken(
               for: fetchCandidate, fresh: true),
           token != fetchCandidate.gvsPoToken {
            // 403時はキャッシュを捨てて発行し直し、新しい
            // トークンで1回だけ取り直す。従来は20分
            // キャッシュの同じトークンが返って再試行が
            // 発火しなかった
            fetchCandidate.gvsPoToken = token
            if isCurrent() {
                result = await fetchAudio(
                    fetchCandidate, to: destination,
                    expectedDuration: expectedDuration,
                    isCurrent: isCurrent)
            }
        }
        guard result.ok else {
            Settings.musicCacheDebug =
                "stage=fetch reason=\(result.detail)"
                + " status=\(result.status.map(String.init) ?? "none")"
                + " pot=\(fetchCandidate.gvsPoToken != nil)"
                + " potContext=\(fetchCandidate.gvsPoTokenContext)"
                + " poEnabled=\(Settings.poTokenEnabled)"
                + " mint="
                + PoTokenGenerator.shared.lastDiagnostic(
                    context: fetchCandidate.gvsPoTokenContext)
            recordCacheReserveDiagnostic(
                "\(reasonPrefix)fetch-failed \(result.detail)"
                    + " status="
                    + "\(result.status.map(String.init) ?? "none")")
            if result.status == 403 {
                // 再生のたびに取得を繰り返さないよう抑制する
                failureSuppression[video.id] =
                    Date().addingTimeInterval(30 * 60)
            }
            // 失敗時は記録を作らないため、次回は
            // オンライン再生へ落ちられる
            return false
        }
        failureSuppression[video.id] = nil
        // エラーページ等を掴んでいないか、音声として
        // 読めるか確かめてから登録する。実長が分かる
        // 場合は、断片化MP4の約2倍表示も含めて
        // 大きく外れた取得（部分取得等）を成功にしない
        let asset = AVURLAsset(url: destination)
        let audioTracks = (try? await asset
            .loadTracks(withMediaType: .audio)) ?? []
        let duration = (try? await asset.load(.duration))?.seconds ?? 0
        var durationOK = duration > 0
        if let expectedDuration, expectedDuration > 0,
           duration > 0 {
            let ratio = duration / expectedDuration
            durationOK = (0.8...1.25).contains(ratio)
                || (1.6...2.5).contains(ratio)
        }
        // 検証失敗の理由を区別する（音声トラック無し／
        // 長さ比が範囲外／再判定で外れた等）
        let durationRatio: Double? = {
            guard let expectedDuration, expectedDuration > 0,
                  duration > 0 else { return nil }
            return duration / expectedDuration
        }()
        let verifyReason: String
        if audioTracks.isEmpty {
            verifyReason = "no-audio-track"
        } else if duration <= 0 {
            verifyReason = "duration-zero"
        } else if !durationOK {
            verifyReason = "duration-ratio"
        } else if !Settings.musicCacheEnabled {
            verifyReason = "cache-off"
        } else {
            verifyReason = rejudgeReason()
        }
        guard !audioTracks.isEmpty, durationOK,
              Settings.musicCacheEnabled, isCurrent() else {
            Settings.musicCacheDebug =
                "stage=verify reason=\(verifyReason)"
                + " tracks=\(audioTracks.count)"
                + " duration=\(Int(duration))"
                + " expected="
                + "\(expectedDuration.map { String(Int($0)) } ?? "none")"
                + " ratio="
                + (durationRatio.map {
                    String(format: "%.2f", $0)
                } ?? "none")
                + " pot=\(fetchCandidate.gvsPoToken != nil)"
            recordCacheReserveDiagnostic(
                "\(reasonPrefix)verify-failed"
                    + " reason=\(verifyReason)"
                    + " ratio="
                    + (durationRatio.map {
                        String(format: "%.2f", $0)
                    } ?? "none"))
            try? FileManager.default.removeItem(at: destination)
            return false
        }
        // 上限より大きい曲は保存せず、他曲も消さない
        let bytes = fileSize(at: destination)
        guard bytes <= Settings.musicCacheLimitBytes else {
            Settings.musicCacheDebug =
                "stage=limit reason=bytes-over-limit"
                + " bytes=\(bytes)"
                + " limit=\(Settings.musicCacheLimitBytes)"
            recordCacheReserveDiagnostic(
                "\(reasonPrefix)bytes-over-limit"
                    + " bytes=\(bytes)"
                    + " limit=\(Settings.musicCacheLimitBytes)")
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
        if let artwork, isCurrent() {
            let name = Self.artworkFileName(
                videoID: video.id, quality: artworkQuality)
            let artworkURL = directory
                .appendingPathComponent(name)
            if (try? artwork.write(to: artworkURL,
                                   options: .atomic)) != nil {
                let size = fileSize(at: artworkURL)
                if bytes + size
                    <= Settings.musicCacheLimitBytes {
                    artworkFileName = name
                    artworkBytes = size
                } else {
                    // アートワークで上限を超える場合は
                    // アートワークだけ諦める
                    try? FileManager.default
                        .removeItem(at: artworkURL)
                }
            }
        }
        guard Settings.musicCacheEnabled, isCurrent() else {
            let registerReason = Settings.musicCacheEnabled
                ? rejudgeReason() : "cache-off"
            Settings.musicCacheDebug =
                "stage=register reason=\(registerReason)"
            recordCacheReserveDiagnostic(
                "\(reasonPrefix)\(registerReason)"
                    + " stage=register")
            try? FileManager.default.removeItem(at: destination)
            if let artworkFileName {
                try? FileManager.default.removeItem(
                    at: directory
                        .appendingPathComponent(artworkFileName))
            }
            return false
        }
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
        let saved = isCached(video.id)
        Settings.musicCacheDebug =
            "stage=done ok=\(saved)"
            + " bytes=\(bytes)"
            + " pot=\(fetchCandidate.gvsPoToken != nil)"
        recordCacheReserveDiagnostic(
            saved
                ? "\(manual ? "manual=saved" : "result=saved")"
                    + " bytes=\(bytes)"
                    + " queued=\(downloadingIDs.count)"
                : "\(reasonPrefix)evicted-by-limit"
                    + " bytes=\(bytes)"
                    + " limit=\(Settings.musicCacheLimitBytes)")
        // 上限超過で今入れた曲自体が消えた場合は失敗扱い
        return saved
    }

    /// 通常再生と同じ共通経路でGVS PO Tokenを取る。
    /// 識別子（文脈別visitorData、無ければ取得）・文脈・
    /// 発行方法はInnerTube.gvsPoTokenに一本化してあり、
    /// ここではキャッシュ取得が待てる分だけ待ち時間を
    /// 長くする（最大30秒、抑制中でも発行を試みる）。
    /// fresh=trueは403時の発行し直し用
    private func mintGvsPoToken(
        for candidate: InnerTube.StreamCandidate,
        fresh: Bool = false) async -> String? {
        await InnerTube.gvsPoToken(
            context: candidate.gvsPoTokenContext,
            timeoutSeconds: 30, waiting: true, fresh: fresh)
    }

    /// 音声ファイルを区切って取得する。開いた範囲
    /// （bytes=0-）は長尺で403／部分応答になり得るため、
    /// 時間換算で約25秒分ずつ取り、Content-Rangeの
    /// 全体長と実長が一致した場合だけ成功とする。
    private func fetchAudio(
        _ candidate: InnerTube.StreamCandidate,
        to destination: URL,
        expectedDuration: Double?,
        isCurrent: () -> Bool)
        async -> (ok: Bool, status: Int?, detail: String) {
        let url = StreamProxyLoader.appendingPoToken(
            candidate.url, token: candidate.gvsPoToken)
        // 区切り幅。長さが分かれば音声ビットレート上限
        // （256kbps想定）から約25秒分を見込む。分から
        // なければ1MBから始めて403で半減する
        var chunkBytes: Int64 = 1024 * 1024
        if let contentLength = candidate.contentLength,
           let expectedDuration, expectedDuration > 0 {
            // 合成経路のローダー（fetchChunkLimit）と同じ
            // 時間換算。候補に全体長が入るようになったため、
            // 固定800KB（低ビットレートでは約60秒分の上限を
            // 超えて403になる）で始める形を避ける
            let perSecond = Double(contentLength)
                / expectedDuration
            chunkBytes = min(8 * 1024 * 1024,
                             max(256 * 1024,
                                 Int64(perSecond * 25)))
        } else if let estimated = candidate.estimatedBytes,
           let expectedDuration, expectedDuration > 0 {
            let perSecond = Double(estimated) / expectedDuration
            chunkBytes = min(8 * 1024 * 1024,
                             max(256 * 1024,
                                 Int64(perSecond * 25)))
        } else if expectedDuration != nil {
            chunkBytes = 800 * 1024
        }
        let partialURL = directory.appendingPathComponent(
            ".\(destination.lastPathComponent).partial-"
                + UUID().uuidString)
        FileManager.default.createFile(atPath: partialURL.path,
                                       contents: nil)
        defer {
            try? FileManager.default.removeItem(at: partialURL)
        }
        guard let handle = try? FileHandle(
            forWritingTo: partialURL) else {
            return (false, nil, "reason=write-file-handle")
        }
        defer { try? handle.close() }

        var offset: Int64 = 0
        var totalBytes: Int64? = nil
        var lastStatus: Int? = nil
        // 失敗理由を種別ごとに区別して診断へ残す
        // （通信／Range無視200／Content-Range不一致／
        // 全体長不明／書き込み失敗等。URL・IDは含めない）
        func detail(_ reason: String,
                    _ extra: String = "") -> String {
            "reason=\(reason) offset=\(offset)"
                + " total="
                + "\(totalBytes.map(String.init) ?? "unknown")"
                + " chunk=\(chunkBytes)"
                + (extra.isEmpty ? "" : " \(extra)")
        }
        func writeErrorDetail(_ error: Error) -> String {
            let nsError = error as NSError
            return "writeError=\(nsError.domain):\(nsError.code)"
        }
        while totalBytes == nil || offset < (totalBytes ?? 0) {
            guard isCurrent(), Settings.musicCacheEnabled
            else {
                return (false, lastStatus,
                        detail(Settings.musicCacheEnabled
                            ? "superseded-or-excluded"
                            : "cache-off"))
            }
            // 上限を大きく超える取得は途中で止める
            // （アートワーク分を残すため上限そのもので切る）
            if offset > Settings.musicCacheLimitBytes {
                return (false, lastStatus,
                        detail("over-limit",
                               "limit="
                                   + "\(Settings.musicCacheLimitBytes)"))
            }
            let end = totalBytes.map {
                min(offset + chunkBytes, $0) - 1
            } ?? (offset + chunkBytes - 1)
            var request = AppNetwork.request(url: url)
            request.setValue(candidate.userAgent,
                             forHTTPHeaderField: "User-Agent")
            request.setValue("bytes=\(offset)-\(end)",
                             forHTTPHeaderField: "Range")
            let data: Data
            let response: URLResponse
            do {
                (data, response) = try await AppNetwork.session
                    .data(for: request)
            } catch {
                let code: String
                if let urlError = error as? URLError {
                    code = "urlError=\(urlError.code.rawValue)"
                } else {
                    let nsError = error as NSError
                    code = "error=\(nsError.domain):\(nsError.code)"
                }
                return (false, lastStatus,
                        detail("network", code))
            }
            let http = response as? HTTPURLResponse
            let status = http?.statusCode
            lastStatus = status
            if status == 403, chunkBytes > 256 * 1024 {
                chunkBytes = max(256 * 1024, chunkBytes / 2)
                continue
            }
            guard let status, status < 400 else {
                return (false, status, detail("http"))
            }
            if status == 200 {
                // Rangeが無視された。全体を1回で受け取れた
                // 場合だけ成功とし、途中からの200は失敗
                let declared = http?.expectedContentLength ?? -1
                guard offset == 0 else {
                    return (false, status,
                            detail("range-ignored-200",
                                   "declared=\(declared)"
                                       + " data=\(data.count)"))
                }
                guard declared > 0 else {
                    return (false, status,
                            detail("range-ignored-200-unknown-length",
                                   "declared=\(declared)"
                                       + " data=\(data.count)"))
                }
                guard Int64(data.count) == declared else {
                    return (false, status,
                            detail("range-ignored-200-length-mismatch",
                                   "declared=\(declared)"
                                       + " data=\(data.count)"))
                }
                guard declared <= Settings.musicCacheLimitBytes
                else {
                    return (false, status,
                            detail("over-limit",
                                   "declared=\(declared)"
                                       + " limit="
                                       + "\(Settings.musicCacheLimitBytes)"))
                }
                totalBytes = declared
                do { try handle.write(contentsOf: data) }
                catch {
                    return (false, status,
                            detail("write-failed",
                                   writeErrorDetail(error)))
                }
                offset = declared
                break
            }
            guard status == 206 else {
                return (false, status,
                        detail("unexpected-status"))
            }
            let rangeHeader = http?.value(
                forHTTPHeaderField: "Content-Range")
            guard let range = Self.parseContentRange(rangeHeader)
            else {
                return (false, status,
                        detail("content-range-invalid",
                               "header=\(rangeHeader != nil)"))
            }
            guard range.start == offset else {
                return (false, status,
                        detail("content-range-start-mismatch",
                               "rangeStart=\(range.start)"
                                   + " rangeEnd=\(range.end)"))
            }
            guard range.end >= range.start else {
                return (false, status,
                        detail("content-range-invalid-bounds",
                               "rangeStart=\(range.start)"
                                   + " rangeEnd=\(range.end)"))
            }
            guard Int64(data.count)
                    == range.end - range.start + 1 else {
                return (false, status,
                        detail("content-range-length-mismatch",
                               "rangeStart=\(range.start)"
                                   + " rangeEnd=\(range.end)"
                                   + " data=\(data.count)"))
            }
            if let knownTotal = totalBytes,
               let rangeTotal = range.total,
               knownTotal != rangeTotal {
                return (false, status,
                        detail("content-range-total-mismatch",
                               "rangeTotal=\(rangeTotal)"))
            }
            if totalBytes == nil {
                totalBytes = range.total
            }
            // 全体長が分からない応答では完全性を
            // 確認できないため成功にしない
            guard let knownTotal = totalBytes else {
                return (false, status, detail("total-unknown"))
            }
            // 上限より大きい曲は他曲を消さずに諦める
            guard knownTotal <= Settings.musicCacheLimitBytes
            else {
                return (false, status,
                        detail("over-limit",
                               "limit="
                                   + "\(Settings.musicCacheLimitBytes)"))
            }
            do { try handle.write(contentsOf: data) }
            catch {
                return (false, status,
                        detail("write-failed",
                               writeErrorDetail(error)))
            }
            offset = range.end + 1
        }
        guard let totalBytes, offset == totalBytes, totalBytes > 0
        else {
            return (false, lastStatus, detail("incomplete"))
        }
        if let estimated = candidate.estimatedBytes,
           estimated > 0,
           abs(totalBytes - estimated) > max(1024 * 1024,
                                             estimated / 10) {
            return (false, lastStatus,
                    detail("estimated-mismatch",
                           "estimated=\(estimated)"
                               + " diff="
                               + "\(abs(totalBytes - estimated))"))
        }
        do {
            try handle.synchronize()
            try handle.close()
        } catch {
            return (false, lastStatus,
                    detail("write-sync-failed",
                           writeErrorDetail(error)))
        }
        let size = (try? FileManager.default
            .attributesOfItem(atPath: partialURL.path)[.size]
            as? Int) ?? 0
        guard Int64(size) == totalBytes else {
            return (false, lastStatus,
                    detail("write-size-mismatch",
                           "fileSize=\(size)"))
        }
        guard isCurrent() else {
            return (false, lastStatus,
                    detail("superseded-or-excluded"))
        }
        do {
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: partialURL,
                                             to: destination)
        } catch {
            return (false, lastStatus,
                    detail("write-move-failed",
                           writeErrorDetail(error)))
        }
        return (true, lastStatus,
                "reason=ok offset=\(offset) total=\(totalBytes)")
    }

    /// "bytes 0-1023/4096" 形式のContent-Rangeを読む
    private static func parseContentRange(
        _ text: String?) -> (start: Int64, end: Int64,
                             total: Int64?)? {
        guard let text, text.hasPrefix("bytes ") else {
            return nil
        }
        let body = text.dropFirst(6)
        let halves = body.split(separator: "/")
        guard halves.count == 2 else { return nil }
        let bounds = halves[0].split(separator: "-")
        guard bounds.count == 2,
              let start = Int64(bounds[0]),
              let end = Int64(bounds[1]) else { return nil }
        let total = halves[1] == "*" ? nil : Int64(halves[1])
        if halves[1] != "*", total == nil { return nil }
        return (start, end, total)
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
                if data == nil {
                    // 試行済みとしてセッション内固定されるため、
                    // 失敗した事実を診断に残す
                    Diag.record(Diag.dearrow,
                        "アートワーク補完失敗 quality=\(quality)"
                            + "（試行済み固定）")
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
                else {
                    Diag.record(Diag.dearrow,
                        "アートワーク保存失敗 quality=\(quality)"
                            + "（試行済み固定）")
                    continue
                }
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
        var removed = false
        // 1曲だけで上限を超える曲は、他曲を全部消しても
        // 上限内に収まらないため、その曲自体を先に消す
        // （再生中の曲は消さず、他曲も巻き添えにしない）
        for item in items
        where item.id != protectedID
            && item.bytes + (item.artworkBytes ?? 0) > limit {
            if removeFiles(of: item) {
                items.removeAll { $0.id == item.id }
                removed = true
            }
        }
        if totalBytes > limit {
            // 再生中の曲だけで上限を超えている場合は、
            // 他曲を消しても収まらないため何も消さない
            let protectedBytes = items
                .filter { $0.id == protectedID }
                .reduce(Int64(0)) {
                    $0 + $1.bytes + ($1.artworkBytes ?? 0)
                }
            if protectedBytes <= limit {
                let evictable = items
                    .filter { $0.id != protectedID }
                    .sorted { $0.lastPlayedAt < $1.lastPlayedAt }
                for item in evictable where totalBytes > limit {
                    if removeFiles(of: item) {
                        items.removeAll { $0.id == item.id }
                        removed = true
                    }
                }
            }
        }
        if removed { persistItems() }
    }

    /// 音声とアートワークの両方を消す。消せなかった
    /// ファイルが残る場合はfalseを返し、呼び出し側は
    /// 記録を残して実ファイルと一致させる
    @discardableResult
    private func removeFiles(of item: Item) -> Bool {
        var ok = true
        let audioURL = directory
            .appendingPathComponent(item.fileName)
        do {
            try FileManager.default.removeItem(at: audioURL)
        } catch {
            if FileManager.default
                .fileExists(atPath: audioURL.path) {
                ok = false
            }
        }
        if let artworkFileName = item.artworkFileName {
            let artworkURL = directory
                .appendingPathComponent(artworkFileName)
            do {
                try FileManager.default.removeItem(at: artworkURL)
            } catch {
                if FileManager.default
                    .fileExists(atPath: artworkURL.path) {
                    ok = false
                }
            }
        }
        return ok
    }

    func delete(_ item: Item) {
        // 取得中の同IDタスクが完了しても復活させない
        itemGenerations[item.id, default: 0] += 1
        // 再生中の曲のファイルは消さない（再生が壊れる
        // ため）。停止後に改めて削除してもらう
        guard item.id != protectedID else {
            lastError = L("再生中の曲は削除できません。")
            return
        }
        guard removeFiles(of: item) else {
            lastError = L("削除できませんでした。")
            return
        }
        items.removeAll { $0.id == item.id }
        persistItems()
    }

    /// 曲行「…」からの手動削除。まだ保存されておらず
    /// 取得中の場合も、完了後に復活しないよう無効化する
    func delete(videoID: String) {
        itemGenerations[videoID, default: 0] += 1
        guard let item = items.first(where: { $0.id == videoID })
        else { return }
        // delete(_:)側でも世代を進めるが、二重に進んでも
        // 取得中タスクが無効になるだけで問題ない
        delete(item)
    }

    func deleteAll() {
        // 取得中・待ち行列のタスクを無効化し、完了しても
        // 記録・ファイルが復活しないようにする
        generation += 1
        var remaining: [Item] = []
        for item in items {
            if item.id == protectedID || !removeFiles(of: item) {
                remaining.append(item)
            }
        }
        items = remaining
        if remaining.contains(where: { $0.id == protectedID }) {
            lastError = L("再生中の曲は削除できません。")
        } else if !remaining.isEmpty {
            lastError = L("削除できませんでした。")
        }
        persistItems()
        // 部分取得等の残骸も掃除する（再生中の曲の
        // ファイルは記録が残るため掃除対象にならない）
        cleanupOrphanFiles()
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
