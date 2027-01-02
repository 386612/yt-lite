import Combine
import Foundation
import AVFoundation
import ImageIO
import UIKit
import UniformTypeIdentifiers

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
/// Musicライブラリのプレイリスト選択でキャッシュ保存を
/// 無効にしたプレイリスト（いいねした曲を含む）から再生した曲は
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
        /// 保存した音声形式のビットレート（kbps）。
        /// 旧キャッシュはnilで、容量÷長さの逆算で表示する
        var audioBitrateKbps: Int? = nil
        /// 保存した音声形式のコーディックと
        /// サンプリングレート（オフライン音質表示用。
        /// 旧キャッシュはnilで、再生時に補う）
        var audioCodec: String? = nil
        var audioSampleRate: Int? = nil
        /// 音量均一化用のloudnessDb（旧キャッシュはnilで、
        /// 再生時に補う）
        var loudnessDb: Double? = nil
    }

    @Published private(set) var items: [Item] = [] {
        didSet {
            // 最終再生時刻・実長だけの更新（再生のたび）で
            // アートワーク引き当て表を全件作り直さない。
            // 曲の並びとアートワーク関連が同じなら表も同じ
            let artworkUnchanged = oldValue.count == items.count
                && zip(oldValue, items).allSatisfy {
                    $0.id == $1.id
                        && $0.thumbnailURL == $1.thumbnailURL
                        && $0.artworkFileName
                            == $1.artworkFileName
                        && $0.artworkQuality
                            == $1.artworkQuality
                }
            if !artworkUnchanged {
                rebuildArtworkLookup()
            }
            if oldValue.count != items.count
                || !zip(oldValue, items).allSatisfy({
                    $0.id == $1.id
                }) {
                rebuildItemIndex()
            }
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
    /// Musicライブラリのプレイリスト選択で指定し、端末に保存する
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

    /// 抑制期限を記録する。期限切れは掃除し、件数にも
    /// 上限を付けて無制限に溜めない
    private func noteFailureSuppression(videoID: String) {
        let now = Date()
        failureSuppression = failureSuppression.filter {
            $0.value > now
        }
        failureSuppression[videoID] =
            now.addingTimeInterval(30 * 60)
        while failureSuppression.count > 128,
              let oldest = failureSuppression.min(
                  by: { $0.value < $1.value })?.key {
            failureSuppression[oldest] = nil
        }
    }
    /// 再生取得の流用キャプチャ。曲IDごとに1件だけ持ち、
    /// 確認（再生開始5秒後の予約、または手動追加）と
    /// 全区間取得完了の両方が揃ったら登録する
    private struct PlaybackCapture {
        var video: VideoItem
        var candidate: InnerTube.StreamCandidate
        var sourceBrowseID: String?
        var token: UUID
        var generation: Int
        var itemGeneration: Int
        var writer: MusicCacheCaptureWriter
        var confirmed = false
        var manual = false
        var complete = false
        var registrationQueued = false
        var manualWaiters: [CheckedContinuation<Bool, Never>] = []
    }
    private var playbackCaptures: [String: PlaybackCapture] = [:]
    /// 自動キャッシュ予約診断の直近履歴。Diagは直近1件
    /// 上書きのため、早期終了の理由が次の記録（予約成功
    /// 等）で潰れないよう、ここで直近分を束ねてから
    /// 記録する。タイトル・曲ID・プレイリストIDは含めない
    /// 直列キューの上限。これを超えた自動キャッシュは
    /// 候補が古くなるため予約しない
    private static let maxQueuedDownloads = 32
    /// 圏外（機内モード等）か、オフラインモード
    /// （設定、YTLite／Music共通）かどうか。
    /// OfflineState（圏外判定と手動設定の合成）で、
    /// オフライン時はプレイリスト／いいねした曲を
    /// キャッシュ済み曲だけで再生するために使う。
    /// 起動直後は圏外判定前で手動設定分だけのため、
    /// 取得失敗時のキャッシュ代替（MusicView側）と併用する
    @Published private(set) var isOffline =
        Settings.offlineModeEnabled
    /// OfflineState（圏外＋手動設定の合成）の購読
    private var offlineCancellable: AnyCancellable?

    /// OfflineStateの変化をisOfflineへ反映する。
    /// オフライン→オンライン復帰時はアートワーク補完の
    /// 再試行も行う
    private func applyOfflineState(_ offline: Bool) {
        let wasOffline = isOffline
        isOffline = offline
        if wasOffline, !offline {
            // オフラインで失敗したアートワーク補完を
            // オンライン復帰時に再試行する
            artworkAttempted = []
            refreshArtworkIfNeeded()
        }
    }

    /// 再生中の曲（上限超過の自動削除で消さない）
    var protectedID: String?

    /// クロスフェード／ギャップレスの待機側（次曲）に
    /// 載せた曲。再生中と同様、ファイルが消えると昇格
    /// 時に再生が壊れるため削除保護の対象にする。
    /// 設定・解除はMusicView側（プリロード・昇格・
    /// 新規再生開始・設定オフ）が行う
    var standbyProtectedID: String?

    /// 再生中または待機側で、削除してはいけない曲か
    private func isProtected(_ videoID: String) -> Bool {
        videoID == protectedID
            || videoID == standbyProtectedID
    }

    /// プレイリストID→曲ID一覧。プレイリストを開く／
    /// シャッフル再生するたびにマージして覚える。
    /// 一覧取得は続き（continuation）を取っていないため
    /// 部分的な場合があり、消えた曲の判定には使わない
    /// （マージのみ。プレイリストから外した曲のキャッシュは
    /// 上限超過の自動削除か手動削除まで残る）
    private var memberships: [String: [String]] = [:]
    /// 曲ID→所属プレイリストID集合（逆引き）。
    /// 所属判定・タイトル取得のたびに全プレイリスト×
    /// 全曲を走査しないよう、memberships変更時に作り直す
    private var ownersByVideoID: [String: Set<String>] = [:]
    private var playlistTitles: [String: String] = [:]
    /// プレイリスト所属を最後に確認した時刻。長く開いて
    /// いないプレイリストの所属は期限で落とし、削除済み・
    /// 別アカウントの所属が無期限に残らないようにする
    private var membershipSeenAt: [String: Date] = [:]
    private static let membershipTTL: TimeInterval =
        180 * 24 * 3600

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

    /// 曲ID→items内の位置。保存済み判定は曲行の描画や
    /// キュー走査で繰り返し呼ばれるため、線形探索にしない
    private var itemIndexByID: [String: Int] = [:]

    /// 遅延保存（最終再生時刻・実長・アートワーク補完）の
    /// 予約。短時間の連続更新を1回の全件JSON保存へまとめる
    private var persistItemsTask: Task<Void, Never>?
    private var persistItemsPendingSince: Date?

    private let itemsKey = "ytlite.musicCache.items"
    private let membershipsKey = "ytlite.musicCache.playlists"
    private let titlesKey = "ytlite.musicCache.playlistTitles"
    private let membershipSeenAtKey =
        "ytlite.musicCache.playlistSeenAt"
    private let excludedKey =
        "ytlite.musicCache.excludedPlaylists"

    private init() {
        let defaults = UserDefaults.standard
        // 記録が存在して読めた場合だけ掃除する。記録自体が
        // 無い場合に実ファイルまで全削除しない。
        // 全曲のファイル存在・実サイズ確認と孤児掃除は
        // 起動・ショートカット再生開始を遅らせるため、
        // ここでは記録をそのまま読み、確認は後回しにする
        // （scheduleDeferredVerification）。消えたファイルの
        // 記録が短時間残っても、再生時はfileURLの存在確認で
        // オンライン再生へ落ちる
        var canCleanup = false
        var orphanCandidates: [String] = []
        if let data = defaults.data(forKey: itemsKey) {
            if let decoded = try? JSONDecoder()
                .decode([Item].self, from: data) {
                canCleanup = true
                items = decoded.filter {
                    DownloadManager.isSafeFileName($0.fileName)
                }
                // 孤児掃除の対象は初期化時点で存在した
                // ファイルだけに限る（遅延実行の間に始まった
                // 取得中ファイルを消さないため）。名前一覧の
                // 取得だけなら全曲のstatよりずっと軽い
                var referenced = Set(items.map(\.fileName))
                referenced.formUnion(
                    items.compactMap(\.artworkFileName))
                orphanCandidates = ((try? FileManager.default
                    .contentsOfDirectory(atPath: directory.path))
                    ?? []).filter { !referenced.contains($0) }
            } else {
                // 記録自体が読めない場合は実ファイルを消さず、
                // 上書きで失われる前に退避しておく
                PersistedDataGuard.backupCorrupt(
                    key: itemsKey, data: data)
            }
        }
        if let data = defaults.data(forKey: membershipsKey) {
            if let decoded = try? JSONDecoder().decode(
                [String: [String]].self, from: data) {
                memberships = decoded
            } else {
                PersistedDataGuard.backupCorrupt(
                    key: membershipsKey, data: data)
            }
        }
        if let data = defaults.data(forKey: titlesKey) {
            if let decoded = try? JSONDecoder().decode(
                [String: String].self, from: data) {
                playlistTitles = decoded
            } else {
                PersistedDataGuard.backupCorrupt(
                    key: titlesKey, data: data)
            }
        }
        loadMembershipSeenAt()
        pruneMemberships()
        rebuildMembershipIndex()
        if let excluded = defaults.stringArray(
            forKey: excludedKey) {
            cacheExcludedPlaylistIDs = Set(excluded)
        }
        rebuildArtworkLookup()
        rebuildItemIndex()
        // 遅延保存分はアプリが前面を離れる時に書き切る
        // （強制終了・クラッシュ時だけ直近分が残らない）
        NotificationCenter.default.addObserver(
            forName: UIApplication
                .willResignActiveNotification,
            object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self,
                      self.persistItemsTask != nil
                else { return }
                self.persistItems()
            }
        }
        offlineCancellable = OfflineState.shared.$isOffline
            .receive(on: DispatchQueue.main)
            .sink { [weak self] offline in
                self?.applyOfflineState(offline)
            }
        if canCleanup {
            // 実ファイル確認・孤児掃除・実長補完・
            // アートワーク補完は再生開始の後へ回す
            scheduleDeferredVerification(
                orphanCandidates: orphanCandidates)
        } else {
            backfillDurations()
            // 旧キャッシュ（アートワーク未保存）と、
            // 設定画質が変わった分を補う
            refreshArtworkIfNeeded()
        }
    }

    /// 起動時の実ファイル確認を遅延実行する。全曲の
    /// 存在・実サイズ確認は裏スレッドで行い、結果だけを
    /// メインへ戻して記録へ反映する。確認の間に再取得
    /// された曲（cachedAtが変わった分）は触らない。
    /// 孤児掃除は初期化時点の候補だけを、現在の参照と
    /// 取得中曲を除いて消す
    private func scheduleDeferredVerification(
        orphanCandidates: [String]) {
        let snapshot = items
        let dir = directory
        Task.detached(priority: .utility) {
            // 再生開始とIOを取り合わないよう少し置く
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            // 実容量が0以下はファイル消失・空として扱う
            var verified: [String: DeferredVerification] = [:]
            for item in snapshot {
                let url = dir.appendingPathComponent(
                    item.fileName)
                let size = (try? FileManager.default
                    .attributesOfItem(atPath: url.path)[.size]
                    as? Int) ?? 0
                var artworkBytes: Int64?
                if size > 0,
                   let artworkFileName = item.artworkFileName,
                   DownloadManager.isSafeFileName(
                       artworkFileName) {
                    let artworkURL = dir.appendingPathComponent(
                        artworkFileName)
                    if FileManager.default.fileExists(
                        atPath: artworkURL.path) {
                        artworkBytes = Self.fileSizeValue(
                            at: artworkURL)
                    }
                }
                verified[item.id] = DeferredVerification(
                    fileName: item.fileName,
                    cachedAt: item.cachedAt,
                    bytes: size > 0
                        ? Self.fileSizeValue(at: url) : 0,
                    artworkFileName: item.artworkFileName,
                    artworkBytes: artworkBytes)
            }
            await MainActor.run {
                Self.shared.applyDeferredVerification(
                    verified: verified,
                    orphanCandidates: orphanCandidates,
                    directory: dir)
            }
        }
    }

    /// 遅延確認の結果（曲ごと）
    private struct DeferredVerification {
        var fileName: String
        var cachedAt: Date
        var bytes: Int64
        var artworkFileName: String?
        var artworkBytes: Int64?
    }

    /// 遅延確認の結果を記録へ反映し、孤児掃除と
    /// 実長・アートワーク補完を始める
    private func applyDeferredVerification(
        verified: [String: DeferredVerification],
        orphanCandidates: [String], directory dir: URL) {
                var changed = false
                let updated = self.items.compactMap {
                    item -> Item? in
                    guard let result = verified[item.id],
                          result.fileName == item.fileName,
                          result.cachedAt == item.cachedAt
                    else { return item }
                    // 消えた・空のファイルの記録は残さない
                    // （オンライン再生へ落ちられるようにする）
                    guard result.bytes > 0 else {
                        changed = true
                        return nil
                    }
                    var item = item
                    // 容量記録を実ファイルへ合わせる
                    if item.bytes != result.bytes {
                        item.bytes = result.bytes
                        changed = true
                    }
                    if item.artworkFileName
                        == result.artworkFileName {
                        if let artworkBytes =
                            result.artworkBytes {
                            if item.artworkBytes
                                != artworkBytes {
                                item.artworkBytes =
                                    artworkBytes
                                changed = true
                            }
                        } else if item.artworkFileName != nil {
                            // アートワークだけ消えていたら
                            // 未保存に戻し、補完の対象にする
                            item.artworkFileName = nil
                            item.artworkBytes = nil
                            item.artworkQuality = nil
                            changed = true
                        }
                    }
                    return item
                }
                if changed {
                    self.items = updated
                    self.persistItems()
                }
                // 孤児掃除（初期化時点の候補のみ。現在の
                // 参照と取得中曲のファイルは消さない）
                var referenced = Set(
                    self.items.map(\.fileName))
                referenced.formUnion(
                    self.items.compactMap(\.artworkFileName))
                for name in orphanCandidates
                where !referenced.contains(name)
                    && !self.downloadingIDs.contains(
                        where: { name.contains($0) }) {
                    try? FileManager.default.removeItem(
                        at: dir.appendingPathComponent(name))
                }
                self.backfillDurations()
                // 旧キャッシュ（アートワーク未保存）と、
                // 設定画質が変わった分を補う
                self.refreshArtworkIfNeeded()
    }

    /// 記録から参照されていないファイル（取得途中・
    /// 削除途中で終了した.m4a／アートワーク／部分取得の
    /// 残骸、旧再開用の途中ファイル含む）を掃除し、
    /// 容量管理と実ファイルを一致させる
    private func cleanupOrphanFiles() {
        var referenced = Set(items.map(\.fileName))
        referenced.formUnion(items.compactMap(\.artworkFileName))
        OrphanFileCleanup.run(directory: directory,
                              referenced: referenced)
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
                // 先頭1MB読みはメインスレッドでやらない
                let fragmented = await Task.detached(
                    priority: .utility) {
                    Self.isFragmentedMP4(url)
                }.value
                let seconds = fragmented ? raw / 2 : raw
                if let index = self.itemIndexByID[item.id],
                   self.items.indices.contains(index),
                   self.items[index].id == item.id,
                   self.items[index].durationSeconds == nil {
                    self.items[index].durationSeconds =
                        Int(seconds.rounded())
                    self.persistItemsDebounced()
                }
            }
        }
    }

    private nonisolated static func isFragmentedMP4(_ url: URL) -> Bool {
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
              let index = itemIndexByID[videoID],
              items.indices.contains(index),
              items[index].durationSeconds != seconds
        else { return }
        items[index].durationSeconds = seconds
        persistItemsDebounced()
    }

    func durationSeconds(for videoID: String) -> Int? {
        guard let index = itemIndexByID[videoID],
              items.indices.contains(index) else { return nil }
        return items[index].durationSeconds
    }

    private func rebuildItemIndex() {
        var index: [String: Int] = [:]
        index.reserveCapacity(items.count)
        for (offset, item) in items.enumerated()
        where index[item.id] == nil {
            index[item.id] = offset
        }
        itemIndexByID = index
    }

    /// アクセスごとにcreateDirectoryしないよう一度だけ作る
    private lazy var directory: URL = {
        let base = FileManager.default.urls(for: .documentDirectory,
                                            in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("MusicCache",
                                              isDirectory: true)
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        return dir
    }()

    /// 歌詞キャッシュ（Caches/LyricsCache/<曲ID>.json）。
    /// Musicキャッシュ管理に含め、容量表示と削除を連動させる
    nonisolated static var lyricsCacheDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory,
                                 in: .userDomainMask)[0]
            .appendingPathComponent("LyricsCache",
                                    isDirectory: true)
    }

    nonisolated static func lyricsCacheFileURL(
        videoID: String) -> URL {
        lyricsCacheDirectory
            .appendingPathComponent(videoID + ".json")
    }

    private var lyricsBytesCache: (bytes: Int64, at: Date)?

    /// 歌詞キャッシュ全体の容量。表示のたびに走査しない
    /// よう数秒だけ覚える（保存・削除で無効化する）
    var lyricsCacheBytes: Int64 {
        if let cached = lyricsBytesCache,
           Date().timeIntervalSince(cached.at) < 5 {
            return cached.bytes
        }
        var total: Int64 = 0
        let dir = Self.lyricsCacheDirectory
        if let files = try? FileManager.default
            .contentsOfDirectory(
                at: dir, includingPropertiesForKeys: [
                    .totalFileAllocatedSizeKey, .fileSizeKey]) {
            for file in files {
                total += fileSize(at: file)
            }
        }
        lyricsBytesCache = (total, Date())
        return total
    }

    func invalidateLyricsCacheBytes() {
        lyricsBytesCache = nil
    }

    private func removeLyricsCache(videoID: String) -> Bool {
        invalidateLyricsCacheBytes()
        let url = Self.lyricsCacheFileURL(videoID: videoID)
        do {
            try FileManager.default.removeItem(at: url)
            return true
        } catch {
            return !FileManager.default
                .fileExists(atPath: url.path)
        }
    }

    var totalBytes: Int64 {
        items.reduce(0) { $0 + $1.bytes + ($1.artworkBytes ?? 0) }
            + lyricsCacheBytes
    }

    func isCached(_ videoID: String) -> Bool {
        itemIndexByID[videoID] != nil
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

    /// Musicライブラリのプレイリスト選択からの除外指定（保存される）
    func setCacheExcluded(_ excluded: Bool, browseID: String) {
        let id = Self.canonicalPlaylistID(browseID)
        guard cacheExcludedPlaylistIDs.contains(id) != excluded
        else { return }
        if excluded {
            cacheExcludedPlaylistIDs.insert(id)
        } else {
            cacheExcludedPlaylistIDs.remove(id)
        }
        UserDefaults.standard.set(
            Array(cacheExcludedPlaylistIDs).sorted(),
            forKey: excludedKey)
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
        let owners = Array(ownersByVideoID[videoID] ?? [])
        guard !owners.isEmpty else { return "no-membership" }
        return owners.contains {
            !isCacheExcluded(browseID: $0)
        } ? nil : "all-owners-excluded"
    }

    /// プレイリスト（いいねした曲を含む）に属する
    /// キャッシュ済み曲を、覚えた曲順で返す。
    /// オフラインで曲一覧を取得できない時の代替用。
    /// 部分取得ではマージのみのため外した曲が混ざり得るが、
    /// 全件取得時は置き換えて掃除する（registerPlaylist）
    func cachedItems(forPlaylistID id: String) -> [Item] {
        // 全件辞書を毎回作らず、既存の曲ID索引で引く
        (memberships[id] ?? []).compactMap { videoID in
            guard let index = itemIndexByID[videoID],
                  items.indices.contains(index),
                  items[index].id == videoID else { return nil }
            return items[index]
        }
    }

    /// キャッシュ済みなら再生用ファイルURLを返す
    func fileURL(for videoID: String) -> URL? {
        guard Settings.musicCacheEnabled,
              let index = itemIndexByID[videoID],
              items.indices.contains(index)
        else { return nil }
        let item = items[index]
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

    /// キャッシュ済み曲を、曲名・アーティスト・
    /// アートワークを埋め込んだm4aとして書き出す。
    /// 音声自体は変換しない（パススルー）。
    /// 失敗時はそのままコピーしたファイルを返す
    func exportFile(for videoID: String) async -> URL? {
        guard let index = itemIndexByID[videoID],
              items.indices.contains(index)
        else { return nil }
        let item = items[index]
        let source = directory
            .appendingPathComponent(item.fileName)
        guard FileManager.default.fileExists(
            atPath: source.path) else { return nil }
        // ファイル名に使えない文字を落とす
        let safeTitle = item.title
            .components(separatedBy:
                CharacterSet(charactersIn: "/:\\?%*|\"<>"))
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        let name = (safeTitle.isEmpty ? item.id : safeTitle)
            + ".m4a"
        let destination = FileManager.default
            .temporaryDirectory
            .appendingPathComponent(name)
        try? FileManager.default.removeItem(at: destination)
        let asset = AVURLAsset(url: source)
        if let session = AVAssetExportSession(
            asset: asset,
            presetName: AVAssetExportPresetPassthrough) {
            session.outputURL = destination
            session.outputFileType = .m4a
            var metadata: [AVMetadataItem] = []
            func textItem(
                _ identifier: AVMetadataIdentifier,
                _ value: String
            ) -> AVMutableMetadataItem {
                let entry = AVMutableMetadataItem()
                entry.identifier = identifier
                entry.value = value as NSString
                entry.extendedLanguageTag = "und"
                return entry
            }
            metadata.append(textItem(
                .commonIdentifierTitle, item.title))
            if !item.artist.isEmpty {
                metadata.append(textItem(
                    .commonIdentifierArtist, item.artist))
            }
            if let artwork = artworkFileURL(for: item),
               let data = try? Data(
                   contentsOf: artwork.url) {
                let entry = AVMutableMetadataItem()
                entry.identifier = .commonIdentifierArtwork
                entry.value = data as NSData
                // 保存形式はJPEG／PNGのどちらか
                entry.dataType = (data.starts(
                    with: [0x89, 0x50, 0x4E, 0x47])
                    ? kCMMetadataBaseDataType_PNG
                    : kCMMetadataBaseDataType_JPEG) as String
                metadata.append(entry)
            }
            session.metadata = metadata
            await session.export()
            if session.status == .completed {
                return destination
            }
            try? FileManager.default.removeItem(
                at: destination)
        }
        // 埋め込みに失敗したら素のコピーを出す
        do {
            try FileManager.default.copyItem(
                at: source, to: destination)
            return destination
        } catch {
            return nil
        }
    }

    /// 保存済み音声の平均ビットレート（kbps）。
    /// 候補の申告値ではなく実ファイル容量÷実長で出すため、
    /// 旧キャッシュでも表示できる。実長が未補完の間はnil
    func audioBitrateKbps(for item: Item) -> Int? {
        if let stored = item.audioBitrateKbps, stored > 0 {
            return stored
        }
        guard item.bytes > 0,
              let duration = item.durationSeconds,
              duration > 0 else { return nil }
        let kbps = Double(item.bytes) * 8
            / Double(duration) / 1000
        guard (8...2000).contains(kbps) else { return nil }
        return Int(kbps.rounded())
    }

    /// 旧キャッシュのビットレート補完。再保存しなくても、
    /// 再生時に解決した形式が保存済みファイルと同程度
    /// （逆算値と15%以内）なら、その値を記録する。
    /// 音質設定が変わって別形式を解決した場合は記録しない
    func backfillBitrate(videoID: String,
                         candidate: InnerTube.StreamCandidate) {
        guard let rate = candidate.audioBitrateKbps, rate > 0,
              let index = items.firstIndex(where: {
                  $0.id == videoID
              }), items[index].audioBitrateKbps == nil
                || items[index].audioCodec == nil
                || items[index].audioSampleRate == nil
                || items[index].loudnessDb == nil,
              let estimated = audioBitrateKbps(for: items[index]),
              abs(Double(estimated - rate)) <= Double(rate) * 0.15
        else { return }
        items[index].audioBitrateKbps = rate
        items[index].audioCodec = candidate.audioCodec
        items[index].audioSampleRate = candidate.audioSampleRate
        items[index].loudnessDb = candidate.loudnessDb
        persistItems()
    }

    /// 保存済みアートワークの実ピクセル寸法。
    /// artworkQualityは保存時の設定値（長辺の上限）で、
    /// 元画像が小さい場合は実寸法とずれるため、
    /// 画像ヘッダーから実寸法を読む（全体はデコードしない）
    nonisolated static func artworkPixelSize(
        at url: URL) -> (width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithURL(
                  url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(
                  source, 0, nil) as NSDictionary?,
              let width = properties.object(
                  forKey: kCGImagePropertyPixelWidth) as? Int,
              let height = properties.object(
                  forKey: kCGImagePropertyPixelHeight) as? Int,
              width > 0, height > 0 else { return nil }
        return (width, height)
    }

    /// 曲IDから保存済みアートワークを引く
    func artworkFileURL(
        forVideoID videoID: String) -> (url: URL, quality: Int)? {
        guard let index = itemIndexByID[videoID],
              items.indices.contains(index)
        else { return nil }
        return artworkFileURL(for: items[index])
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

    /// プレイリストの曲一覧を覚える（キャッシュ対象の判定用）。
    /// replace=trueは全件取得できた場合だけ渡す。部分取得を
    /// 置き換えに使うと未取得分の所属が消えるため、通常は
    /// マージのみ。全件が空の場合もreplaceなら旧所属を消す
    func registerPlaylist(id: String, title: String,
                          trackIDs: [String],
                          replace: Bool = false) {
        guard replace || !trackIDs.isEmpty else { return }
        let newMembership: [String]
        if replace || trackIDs.count >= 1000 {
            // 全件（または上限以上の全件）が渡された場合は、
            // その先頭1000件を正とする。マージ＋末尾切り捨て
            // だと、押し出された曲が次回「新規」として戻り、
            // 開くたびに入れ替わる。外した曲・過去の混入も
            // ここで所属から消える
            var seen = Set<String>()
            newMembership = Array(trackIDs.filter {
                seen.insert($0).inserted
            }.prefix(1000))
        } else {
            // 部分取得の場合は従来通りマージのみ
            var merged = memberships[id] ?? []
            var seen = Set(merged)
            for trackID in trackIDs
            where seen.insert(trackID).inserted {
                merged.append(trackID)
            }
            newMembership = Array(merged.suffix(1000))
        }
        let membershipChanged = memberships[id] != newMembership
        if membershipChanged {
            memberships[id] = newMembership
            rebuildMembershipIndex()
        }
        // 確認時刻は1日単位でだけ更新し、開くたびの
        // 全件JSON保存を増やさない
        var seenAtChanged = false
        if let seenAt = membershipSeenAt[id] {
            if Date().timeIntervalSince(seenAt) > 24 * 3600 {
                membershipSeenAt[id] = Date()
                seenAtChanged = true
            }
        } else {
            membershipSeenAt[id] = Date()
            seenAtChanged = true
        }
        var titleChanged = false
        if !title.isEmpty, playlistTitles[id] != title {
            playlistTitles[id] = title
            titleChanged = true
        }
        // 既存キャッシュの所属表示も追いつかせる。
        // 要素ごとに代入するとdidSetの全件確認が件数分
        // 走るため、まとめて1回だけ代入する
        var changed = false
        if !title.isEmpty {
            // 全キャッシュ走査ではなく、渡された曲IDから
            // 索引で当たる分だけ見る
            var updated = items
            for trackID in trackIDs {
                guard let index = itemIndexByID[trackID],
                      updated.indices.contains(index),
                      updated[index].id == trackID,
                      !updated[index].playlistTitles
                          .contains(title)
                else { continue }
                updated[index].playlistTitles.append(title)
                // 改名のたびに旧名が増え続けないよう上限を付ける
                if updated[index].playlistTitles.count > 20 {
                    updated[index].playlistTitles.removeFirst(
                        updated[index].playlistTitles.count - 20)
                }
                changed = true
            }
            if changed { items = updated }
        }
        if replace, !title.isEmpty {
            // 置き換えで外れた曲の所属表示（曲ごとの
            // playlistTitles）も消す。同名の別プレイリストに
            // まだ属している場合はその表示を残す
            let memberIDs = Set(newMembership)
            var updated = items
            var removedTitle = false
            for index in updated.indices
            where !memberIDs.contains(updated[index].id)
                && updated[index].playlistTitles.contains(title) {
                let stillOwnedBySameTitle =
                    (ownersByVideoID[updated[index].id] ?? [])
                    .contains {
                        $0 != id && playlistTitles[$0] == title
                    }
                guard !stillOwnedBySameTitle else { continue }
                updated[index].playlistTitles.removeAll {
                    $0 == title
                }
                removedTitle = true
            }
            if removedTitle {
                items = updated
                changed = true
            }
        }
        // 変化が無い再登録（プレイリストを開くたび等）では
        // 全件JSON保存を繰り返さない
        if membershipChanged || titleChanged || seenAtChanged {
            pruneMemberships()
            persistMemberships()
        }
        if changed { persistItems() }
    }

    /// いいね成功時に所属記録の先頭へ入れる（棚・詳細は
    /// 新しい順のため、末尾追加だとオフライン表示の順序が
    /// 次回全件取得までずれる）
    func addLikedMembership(trackID: String) {
        let id = Self.likedBrowseID
        var members = memberships[id] ?? []
        if members.first != trackID {
            members.removeAll { $0 == trackID }
            members.insert(trackID, at: 0)
            memberships[id] = Array(members.prefix(1000))
            rebuildMembershipIndex()
            membershipSeenAt[id] = Date()
            playlistTitles[id] = "いいねした曲"
            persistMemberships()
        }
        // 所属表示も付ける
        if let index = itemIndexByID[trackID],
           items.indices.contains(index),
           items[index].id == trackID,
           !items[index].playlistTitles
               .contains("いいねした曲") {
            var updated = items
            updated[index].playlistTitles
                .append("いいねした曲")
            items = updated
            persistItems()
        }
    }

    /// いいね取り消し成功時に、オフライン代替用の所属
    /// 記録からも即座に除去する。全件取得を待たないと
    /// オフラインで外した曲が出続けるため
    func removeLikedMembership(trackID: String) {
        removeMembership(id: Self.likedBrowseID,
                         trackID: trackID)
    }

    private func removeMembership(id: String,
                                  trackID: String) {
        var membershipChanged = false
        if var members = memberships[id],
           members.contains(trackID) {
            members.removeAll { $0 == trackID }
            memberships[id] = members
            rebuildMembershipIndex()
            membershipChanged = true
        }
        // 所属記録に無くても、曲ごとの所属表示だけ
        // 残っている汚染分は下で消す
        // 所属表示も合わせる（同名の別プレイリストに
        // まだ属していれば残す）
        let storedTitle = playlistTitles[id]
            ?? (id == Self.likedBrowseID
                ? "いいねした曲" : nil)
        if let title = storedTitle, !title.isEmpty,
           let index = itemIndexByID[trackID],
           items.indices.contains(index),
           items[index].id == trackID,
           items[index].playlistTitles.contains(title),
           !(ownersByVideoID[trackID] ?? []).contains(where: {
               $0 != id && playlistTitles[$0] == title
           }) {
            var updated = items
            updated[index].playlistTitles.removeAll {
                $0 == title
            }
            items = updated
            persistItems()
        }
        if membershipChanged {
            persistMemberships()
        }
    }

    /// アカウント切替／ログアウト時に所属記録を全部消す。
    /// いいね・自分のプレイリスト所属が前アカウント分
    /// としてオフライン表示に残るのを防ぐ。キャッシュ
    /// 済み曲ファイル自体は消さない
    func clearPlaylistMemberships() {
        guard !memberships.isEmpty
                || !playlistTitles.isEmpty
                || !membershipSeenAt.isEmpty
                || items.contains(where: {
                    !$0.playlistTitles.isEmpty
                }) else { return }
        memberships = [:]
        playlistTitles = [:]
        membershipSeenAt = [:]
        rebuildMembershipIndex()
        if items.contains(where: {
            !$0.playlistTitles.isEmpty
        }) {
            var updated = items
            for index in updated.indices {
                updated[index].playlistTitles = []
            }
            items = updated
            persistItems()
        }
        persistMemberships()
    }

    private func rebuildMembershipIndex() {
        var index: [String: Set<String>] = [:]
        for (playlistID, trackIDs) in memberships {
            for trackID in trackIDs {
                index[trackID, default: []].insert(playlistID)
            }
        }
        ownersByVideoID = index
    }

    private func titles(for videoID: String) -> [String] {
        (ownersByVideoID[videoID] ?? [])
            .compactMap { playlistTitles[$0] }
            .sorted()
    }

    /// 再生開始時にキャプチャを始める。対象外ならnilを返し
    /// 従来の直接取得になる。対象判定はcacheIfEligibleと
    /// 同じだが、予約診断は5秒後の確認側で出すため
    /// ここでは対象外の理由を記録しない。待ち行列上限と
    /// 403抑制は、追加取得をしない流用では適用しない
    func beginPlaybackCapture(
        video: VideoItem,
        candidate: InnerTube.StreamCandidate,
        sourceBrowseID: String?) -> MusicCacheCaptureWriter? {
        if let existing = playbackCaptures[video.id] {
            return existing.writer
        }
        guard Settings.musicCacheEnabled,
              !isCached(video.id),
              candidate.audioOnlyFormat,
              !downloadingIDs.contains(video.id),
              autoCacheSkipReason(
                  videoID: video.id,
                  sourceBrowseID: sourceBrowseID) == nil
        else { return nil }
        if let total = candidate.contentLength
            ?? candidate.estimatedBytes,
           total > Settings.musicCacheLimitBytes {
            return nil
        }
        let token = UUID()
        let tempURL = directory.appendingPathComponent(
            ".\(video.id).capture.partial")
        let writer = MusicCacheCaptureWriter(
            tempURL: tempURL,
            totalBytes: candidate.contentLength,
            limitBytes: Settings.musicCacheLimitBytes)
        guard !writer.isFailed else {
            writer.discard()
            return nil
        }
        writer.onComplete = { [weak self] in
            Task { @MainActor [weak self] in
                self?.playbackCaptureDidComplete(
                    videoID: video.id, token: token)
            }
        }
        writer.onFailure = { [weak self] status in
            Task { @MainActor [weak self] in
                self?.playbackCaptureDidFail(
                    videoID: video.id, token: token,
                    status: status)
            }
        }
        activeTokens[video.id] = token
        downloadingIDs.insert(video.id)
        playbackCaptures[video.id] = PlaybackCapture(
            video: video, candidate: candidate,
            sourceBrowseID: sourceBrowseID, token: token,
            generation: generation,
            itemGeneration: itemGenerations[video.id] ?? 0,
            writer: writer)
        return writer
    }

    /// スキップ・停止・候補落下でキャプチャを捨てる。
    /// 確認済みで全区間取得済みの分は登録を続ける。
    /// 手動追加の待ちがある場合は、キャプチャ未完了でも
    /// 失敗で終わらせず通常ダウンロードへ切り替える
    /// （fallbackManual=falseは削除・全削除からの取消で、
    /// その場合は復活させない）
    func cancelPlaybackCapture(videoID: String,
                               fallbackManual: Bool = true) {
        guard let capture = playbackCaptures[videoID] else {
            return
        }
        if capture.confirmed, capture.complete {
            return
        }
        playbackCaptures[videoID] = nil
        capture.writer.discard()
        if activeTokens[videoID] == capture.token {
            activeTokens[videoID] = nil
            downloadingIDs.remove(videoID)
        }
        resumeManualWaiters(of: capture,
                            fallback: fallbackManual)
    }

    /// 手動追加の待ちを終わらせる。fallback時は
    /// キャプチャの候補を使って通常の手動ダウンロードを
    /// 開始し、その結果で待ちを解く。削除・全削除で
    /// 世代が進んでいたら復活させず失敗にする
    private func resumeManualWaiters(
        of capture: PlaybackCapture, fallback: Bool) {
        let waiters = capture.manualWaiters
        guard !waiters.isEmpty else { return }
        guard fallback, capture.manual,
              capture.generation == generation,
              capture.itemGeneration
                  == (itemGenerations[capture.video.id] ?? 0)
        else {
            for waiter in waiters {
                waiter.resume(returning: false)
            }
            return
        }
        // 開始処理（取得中登録）は同期で行い、待ちの解除
        // だけを完了後に回す（開始前に再度手動追加されても
        // 二重取得にならないように）
        let task = startManualDownload(
            video: capture.video,
            candidate: capture.candidate)
        Task {
            let ok = await task.value
            for waiter in waiters {
                waiter.resume(returning: ok)
            }
        }
    }

    private func playbackCaptureDidComplete(
        videoID: String, token: UUID) {
        guard var capture = playbackCaptures[videoID],
              capture.token == token else { return }
        capture.complete = true
        playbackCaptures[videoID] = capture
        if capture.confirmed {
            enqueueCaptureRegistration(videoID: videoID)
        }
    }

    private func playbackCaptureDidFail(
        videoID: String, token: UUID, status: Int?) {
        guard let capture = playbackCaptures[videoID],
              capture.token == token else { return }
        playbackCaptures[videoID] = nil
        capture.writer.discard()
        if activeTokens[videoID] == token {
            activeTokens[videoID] = nil
            downloadingIDs.remove(videoID)
        }
        if status == 403 {
            noteFailureSuppression(videoID: videoID)
        }
        // 手動追加の待ちは失敗で終わらせず、通常
        // ダウンロード（403時は再解決も含む）へ切り替える
        resumeManualWaiters(of: capture, fallback: true)
    }

    /// 確認済み・完了済みキャプチャを直列キューで登録する。
    /// 別途ダウンロードはせず、一時ファイルを最終名へ移して
    /// 既存の検証・登録経路へ渡す
    private func enqueueCaptureRegistration(videoID: String) {
        guard var capture = playbackCaptures[videoID],
              capture.confirmed, capture.complete,
              !capture.registrationQueued else { return }
        capture.registrationQueued = true
        playbackCaptures[videoID] = capture
        let previous = downloadChain
        downloadChain = Task { [weak self] in
            await previous?.value
            guard let self,
                  let current = self.playbackCaptures[videoID],
                  current.token == capture.token else { return }
            let fileName = "\(videoID).m4a"
            let destination = self.directory
                .appendingPathComponent(fileName)
            current.writer.closeForRegistration()
            try? FileManager.default.removeItem(at: destination)
            var saved = false
            do {
                try FileManager.default.moveItem(
                    at: current.writer.tempURL, to: destination)
                saved = await self.registerFetchedFile(
                    video: current.video,
                    candidate: current.candidate,
                    destination: destination,
                    fileName: fileName,
                    expectedDuration:
                        current.candidate.expectedDuration
                        ?? current.video.durationSeconds
                            .map { Double($0) },
                    token: current.token,
                    generation: current.generation,
                    itemGeneration: current.itemGeneration,
                    autoSourceBrowseID: current.manual
                        ? nil : (current.sourceBrowseID ?? ""))
            } catch {
                current.writer.discard()
            }
            // 登録待ちの間に手動追加された分も拾う
            var finished = current
            if let live = self.playbackCaptures[videoID],
               live.token == current.token {
                finished.manual = live.manual
                finished.manualWaiters = live.manualWaiters
                self.playbackCaptures[videoID] = nil
            }
            if self.activeTokens[videoID] == current.token {
                self.activeTokens[videoID] = nil
                self.downloadingIDs.remove(videoID)
            }
            if saved {
                for waiter in finished.manualWaiters {
                    waiter.resume(returning: true)
                }
            } else {
                // 登録に失敗しても手動追加は通常
                // ダウンロードへ切り替える（削除・全削除で
                // 世代が進んでいたら切り替えない）
                self.resumeManualWaiters(
                    of: finished, fallback: true)
            }
        }
    }

    /// 再生中の曲がプレイリスト内なら、解決済みの音声URLで
    /// キャッシュ取得を予約する。音声のみ形式でない候補
    /// （HLS／映像一体）は保存しない（ライブ等）。
    func cacheIfEligible(video: VideoItem,
                         candidate: InnerTube.StreamCandidate,
                         sourceBrowseID: String? = nil) {
        // 保存済みでもアートワーク未保存・画質変更分は補う
        if isCached(video.id) {
            backfillBitrate(videoID: video.id,
                            candidate: candidate)
            refreshArtworkIfNeeded()
            return
        }
        // 早期終了は全部、理由コードで予約診断へ残す
        // （無言で終わると「なぜ保存されないか」が
        // 切り分けられないため。ID・タイトルは含めない）
        guard Settings.musicCacheEnabled else {
            cancelPlaybackCapture(videoID: video.id)
            return
        }
        guard candidate.audioOnlyFormat else {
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
            // 手動追加済みのキャプチャは自動保存の除外より
            // 優先する。取消して別途取得し直すのではなく、
            // そのまま確認扱いにして完了を待つ
            if var capture = playbackCaptures[video.id],
               capture.manual {
                capture.confirmed = true
                playbackCaptures[video.id] = capture
                if capture.complete {
                    enqueueCaptureRegistration(
                        videoID: video.id)
                }
                return
            }
            cancelPlaybackCapture(videoID: video.id)
            return
        }
        // 再生取得の流用キャプチャがあれば、別途
        // ダウンロードせず確認だけして完了を待つ
        if var capture = playbackCaptures[video.id] {
            capture.confirmed = true
            capture.sourceBrowseID = sourceBrowseID
            capture.video = video
            playbackCaptures[video.id] = capture
            if capture.complete {
                enqueueCaptureRegistration(videoID: video.id)
            }
            return
        }
        guard !downloadingIDs.contains(video.id) else {
            return
        }
        guard downloadingIDs.count < Self.maxQueuedDownloads
        else {
            return
        }
        // 403で失敗した曲は抑制期間中、再生のたびに
        // 取得を繰り返さない
        if let until = failureSuppression[video.id],
           until > Date() {
            return
        }
        // 上限より大きい曲は保存しない（他曲を消して
        // 場所を作らない）
        if let estimated = candidate.estimatedBytes,
           estimated > Settings.musicCacheLimitBytes {
            return
        }
        let token = UUID()
        let enqueuedAt = Date()
        let startGeneration = generation
        let startItemGeneration = itemGenerations[video.id] ?? 0
        activeTokens[video.id] = token
        downloadingIDs.insert(video.id)
        // 位置は取得中＋待ち行列の中の順番（1始まり）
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
                return
            }
            // 長待ちで候補が古くなったら捨てる。自動
            // キャッシュで再解決すると追加のplayer
            // リクエストが出るため、次回再生時に再予約する
            guard !Self.isStaleCandidate(candidate,
                                         enqueuedAt: enqueuedAt)
            else {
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
            return false
        }
        if isCached(video.id) {
            if let candidate {
                backfillBitrate(videoID: video.id,
                                candidate: candidate)
            }
            refreshArtworkIfNeeded()
            return true
        }
        if var capture = playbackCaptures[video.id] {
            capture.confirmed = true
            capture.manual = true
            capture.video = video
            playbackCaptures[video.id] = capture
            failureSuppression[video.id] = nil
            if capture.complete {
                enqueueCaptureRegistration(videoID: video.id)
            }
            return await withCheckedContinuation { waiter in
                playbackCaptures[video.id]?
                    .manualWaiters.append(waiter)
            }
        }
        return await startManualDownload(
            video: video, candidate: candidate).value
    }

    /// 手動ダウンロードを開始し、直列キューへ並べる。
    /// 取得中登録までの開始処理は同期で行う（キャプチャ
    /// 取消からの切替でも、開始前に再度手動追加されて
    /// 二重取得にならないように）。結果はタスクで返す
    private func startManualDownload(
        video: VideoItem,
        candidate: InnerTube.StreamCandidate?)
        -> Task<Bool, Never> {
        guard Settings.musicCacheEnabled else {
            Settings.musicCacheDebug =
                "stage=manual reason=cache-off"
            return Task { false }
        }
        if isCached(video.id) {
            return Task { true }
        }
        guard !downloadingIDs.contains(video.id) else {
            Settings.musicCacheDebug =
                "stage=manual reason=already-queued"
                + " queued=\(downloadingIDs.count)"
            return Task { false }
        }
        guard downloadingIDs.count < Self.maxQueuedDownloads
        else {
            Settings.musicCacheDebug =
                "stage=manual reason=queue-full"
                + " queued=\(downloadingIDs.count)"
            return Task { false }
        }
        // 手動追加は403抑制を無視して試す
        failureSuppression[video.id] = nil
        let token = UUID()
        let enqueuedAt = Date()
        let startGeneration = generation
        let startItemGeneration = itemGenerations[video.id] ?? 0
        activeTokens[video.id] = token
        downloadingIDs.insert(video.id)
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
                return false
            }
            var resolved = candidate
            // 渡された候補が長待ちで古くなったら再解決する
            if let current = resolved,
               Self.isStaleCandidate(current,
                                     enqueuedAt: enqueuedAt) {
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
                            + "\(resolved.map { String(describing: $0.streamKind) } ?? "none")")
                // 解決できても取得開始直前に無効化されていた
                // 場合は形式理由と区別する
                return false
            }
            if let estimated = resolved.estimatedBytes,
               estimated > Settings.musicCacheLimitBytes {
                Settings.musicCacheDebug =
                    "stage=manual reason=estimated-over-limit"
                    + " estimated=\(estimated)"
                    + " limit=\(Settings.musicCacheLimitBytes)"
                return false
            }
            return await self.download(
                video: video, candidate: resolved, token: token,
                generation: startGeneration,
                itemGeneration: startItemGeneration)
        }
        downloadChain = Task { _ = await task.value }
        return task
    }

    /// 取得・登録の再判定（世代切替等の無効化と、
    /// 除外指定への変更を区別する）。手動追加
    /// （autoSourceBrowseID=nil）は除外指定より優先し、
    /// 自動取得は除外指定されたら保存しない
    private func cacheJudge(
        videoID: String, token: UUID,
        generation: Int, itemGeneration: Int,
        autoSourceBrowseID: String?)
        -> (autoSkipReason: @MainActor () -> String?,
            isCurrent: @MainActor () -> Bool,
            rejudgeReason: @MainActor () -> String) {
        func autoSkipReason() -> String? {
            guard let autoSourceBrowseID else { return nil }
            return autoCacheSkipReason(
                videoID: videoID,
                sourceBrowseID: autoSourceBrowseID.isEmpty
                    ? nil : autoSourceBrowseID)
        }
        func generationCurrent() -> Bool {
            isCurrent(videoID: videoID, token: token,
                      generation: generation,
                      itemGeneration: itemGeneration)
        }
        return (
            autoSkipReason: { autoSkipReason() },
            isCurrent: {
                generationCurrent()
                    && autoSkipReason() == nil
            },
            rejudgeReason: {
                if !generationCurrent() {
                    return "superseded"
                }
                return autoSkipReason() ?? "superseded"
            })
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
        let judge = cacheJudge(
            videoID: video.id, token: token,
            generation: generation,
            itemGeneration: itemGeneration,
            autoSourceBrowseID: autoSourceBrowseID)
        func rejudgeReason() -> String {
            judge.rejudgeReason()
        }
        func isCurrent() -> Bool { judge.isCurrent() }
        // 順番待ちの間にOFF／削除されていたらやめる。
        // 再判定で外れた理由は予約診断へ残す
        guard Settings.musicCacheEnabled else {
            return isCached(video.id)
        }
        guard !isCached(video.id) else {
            return true
        }
        guard isCurrent() else {
            return isCached(video.id)
        }
        let fileName = "\(video.id).m4a"
        let destination = directory.appendingPathComponent(fileName)
        var expectedDuration = candidate.expectedDuration
            ?? video.durationSeconds.map { Double($0) }
        // 全体長が上限を超える曲は取得を始めない
        if let contentLength = candidate.contentLength,
           contentLength > Settings.musicCacheLimitBytes {
            Settings.musicCacheDebug =
                "stage=limit reason=content-length-over-limit"
                + " contentLength=\(contentLength)"
                + " limit=\(Settings.musicCacheLimitBytes)"
            return false
        }
        var fetchCandidate = candidate
        var fetchResult = await GoogleVideoFetcher.fetch(
            fetchCandidate, to: destination,
            expectedDuration: expectedDuration,
            fallbackChunk: expectedDuration != nil
                ? 800 * 1024 : 1024 * 1024,
            maxBytes: Settings.musicCacheLimitBytes,
            isCurrent: { isCurrent()
                && Settings.musicCacheEnabled })
        fetchCandidate = fetchResult.candidate
        var recoveryDetail = ""
        if !fetchResult.ok, fetchResult.status == 403,
           isCurrent(), Settings.musicCacheEnabled {
            // 再生候補をそのまま使った自動取得や、解決直後でも
            // visitor割当で403になる場合の受け皿。再解決側で
            // AAC末尾probe・visitor引き直しを行い、候補が
            // 変わった場合だけ1回取り直す
            let resolution = await InnerTube.resolvePlayback(
                videoID: video.id, audioOnly: true)
            if let retry = resolution.candidates.first,
               retry.audioOnlyFormat,
               retry.url != fetchCandidate.url
                   || retry.routeSource?.clientName
                       != fetchCandidate.routeSource?.clientName,
               isCurrent(), Settings.musicCacheEnabled {
                if let contentLength = retry.contentLength,
                   contentLength
                       > Settings.musicCacheLimitBytes {
                    recoveryDetail =
                        " recovery=over-limit client="
                        + "\(retry.routeSource?.clientName ?? "不明")"
                } else {
                    recoveryDetail =
                        " recovery=reresolved client="
                        + "\(retry.routeSource?.clientName ?? "不明")"
                    fetchCandidate = retry
                    expectedDuration =
                        retry.expectedDuration
                        ?? expectedDuration
                    fetchResult = await GoogleVideoFetcher.fetch(
                        fetchCandidate, to: destination,
                        expectedDuration: expectedDuration,
                        fallbackChunk: expectedDuration != nil
                            ? 800 * 1024 : 1024 * 1024,
                        maxBytes:
                            Settings.musicCacheLimitBytes,
                                    isCurrent: { isCurrent()
                            && Settings.musicCacheEnabled })
                    fetchCandidate = fetchResult.candidate
                }
            } else {
                recoveryDetail = " recovery=same-or-no-candidate"
            }
        }
        let result = (ok: fetchResult.ok,
                      status: fetchResult.status,
                      detail: fetchResult.detail
                          + recoveryDetail)
        guard result.ok else {
            Settings.musicCacheDebug =
                "stage=fetch reason=\(result.detail)"
                + " status=\(result.status.map(String.init) ?? "none")"
            if result.status == 403 {
                // 再生のたびに取得を繰り返さないよう抑制する
                noteFailureSuppression(videoID: video.id)
            }
            // 失敗時は記録を作らないため、次回は
            // オンライン再生へ落ちられる
            return false
        }
        return await registerFetchedFile(
            video: video, candidate: fetchCandidate,
            destination: destination, fileName: fileName,
            expectedDuration: expectedDuration, token: token,
            generation: generation,
            itemGeneration: itemGeneration,
            autoSourceBrowseID: autoSourceBrowseID)
    }

    /// 取得済みファイルの検証・アートワーク保存・登録。
    /// 別途ダウンロードした分と、再生取得を流用した
    /// キャプチャ分で共通に使う
    private func registerFetchedFile(
        video: VideoItem,
        candidate fetchCandidate: InnerTube.StreamCandidate,
        destination: URL, fileName: String,
        expectedDuration: Double?, token: UUID,
        generation: Int, itemGeneration: Int,
        autoSourceBrowseID: String?) async -> Bool {
        let judge = cacheJudge(
            videoID: video.id, token: token,
            generation: generation,
            itemGeneration: itemGeneration,
            autoSourceBrowseID: autoSourceBrowseID)
        func rejudgeReason() -> String {
            judge.rejudgeReason()
        }
        func isCurrent() -> Bool { judge.isCurrent() }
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
            try? FileManager.default.removeItem(at: destination)
            return false
        }
        // アートワークも設定画質で一緒に保存する。
        // 取れなくても音声の保存は成功とし、後から補う
        let artworkQuality = Settings.musicArtworkQuality
        let artwork = await Self.fetchArtwork(
            sourceURL: video.thumbnailURL,
            quality: artworkQuality, videoID: video.id)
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
                              fetchCandidate.expectedDuration
                                  .map { Int($0.rounded()) }
                              ?? video.durationSeconds,
                          artworkFileName: artworkFileName,
                          artworkBytes: artworkBytes,
                          artworkQuality: artworkFileName == nil
                              ? nil : artworkQuality,
                          audioBitrateKbps:
                              fetchCandidate.audioBitrateKbps,
                          audioCodec: fetchCandidate.audioCodec,
                          audioSampleRate:
                              fetchCandidate.audioSampleRate,
                          loudnessDb:
                              fetchCandidate.loudnessDb),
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
        // 上限超過で今入れた曲自体が消えた場合は失敗扱い
        return saved
    }

    private static func artworkFileName(videoID: String,
                                        quality: Int) -> String {
        // 画質をファイル名に含める。設定変更で取り直した時に
        // URLが変わり、メモリ上の旧画像が残らない
        "\(videoID)-\(quality).artwork"
    }

    /// アートワーク未保存・保存画質が設定画質より低い
    /// 保存済み曲を補う。画質設定を下げた時は保存済みの
    /// 高い画質をそのまま残し、取り直さない（上げる時は
    /// 従来通り取り直す）。取得は直列で、
    /// 失敗した曲はセッション内では繰り返さない
    /// （オンライン復帰時に再試行する）
    /// 黒帯設定の切替時に、保存済みアートワークを
    /// 設定通りの形で取り直して上書きする。
    /// キャッシュに無い曲・オフライン中は何もしない
    /// （次回保存時に設定が効く）
    func rewriteArtwork(videoID: String) {
        guard Settings.musicCacheEnabled,
              let item = items.first(where: {
                  $0.id == videoID
              }),
              let thumbnailURL = item.thumbnailURL
        else { return }
        // オフライン中はオンライン復帰時に上書きする
        guard !isOffline else {
            ArtworkBlackBars.setPendingRewrite(
                true, videoID: videoID)
            return
        }
        ArtworkBlackBars.setPendingRewrite(
            false, videoID: videoID)
        let quality = item.artworkQuality
            ?? Settings.musicArtworkQuality
        Task { [weak self] in
            guard let self,
                  let data = await Self.fetchArtwork(
                      sourceURL: thumbnailURL,
                      quality: quality, videoID: videoID),
                  let index = self.items.firstIndex(where: {
                      $0.id == videoID
                          && $0.thumbnailURL == thumbnailURL
                  })
            else { return }
            let name = Self.artworkFileName(
                videoID: videoID, quality: quality)
            let artworkURL = self.directory
                .appendingPathComponent(name)
            guard (try? data.write(to: artworkURL,
                                   options: .atomic)) != nil
            else { return }
            let oldArtwork = self.items[index]
                .artworkFileName
            var updatedItem = self.items[index]
            updatedItem.artworkFileName = name
            updatedItem.artworkBytes =
                self.fileSize(at: artworkURL)
            updatedItem.artworkQuality = quality
            self.items[index] = updatedItem
            if let oldArtwork, oldArtwork != name {
                try? FileManager.default.removeItem(
                    at: self.directory
                        .appendingPathComponent(oldArtwork))
            }
            self.persistItems()
            self.enforceLimit()
        }
    }

    func refreshArtworkIfNeeded() {
        guard Settings.musicCacheEnabled, !isOffline
        else { return }
        // オフライン中に切り替えた黒帯設定の上書き分
        for videoID in ArtworkBlackBars.pendingRewriteIDs {
            rewriteArtwork(videoID: videoID)
        }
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
                || (item.artworkQuality ?? 0) < quality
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
                // 無制限に溜めない。上限を超えたら試行済みを
                // 忘れて再試行を許す（失敗固定より安全側）
                if self.artworkAttempted.count > 512 {
                    self.artworkAttempted = []
                }
                self.artworkAttempted.insert(attemptKey)
                let data = await Self.fetchArtwork(
                    sourceURL: target.thumbnailURL,
                    quality: quality, videoID: target.id)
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
                    Diag.record(Diag.musicCache,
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
                    Diag.record(Diag.musicCache,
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
                // 3項目をまとめて1回だけ代入する
                // （didSetの全件確認を3回走らせない）
                var updatedItem = self.items[currentIndex]
                updatedItem.artworkFileName = name
                updatedItem.artworkBytes =
                    self.fileSize(at: artworkURL)
                updatedItem.artworkQuality = quality
                self.items[currentIndex] = updatedItem
                if let oldArtwork, oldArtwork != name {
                    try? FileManager.default.removeItem(
                        at: self.directory
                            .appendingPathComponent(oldArtwork))
                }
                // 全件取り直し中は1曲ごとに全件JSONを書かず
                // まとめる（完了時に書き切る）
                self.persistItemsDebounced()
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
            if self.persistItemsTask != nil {
                self.persistItems()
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
                                     quality: Int,
                                     videoID: String) async -> Data? {
        guard let sourceURL, !sourceURL.isFileURL else {
            return nil
        }
        let candidates: [URL]
        let transformed = MusicArtworkURL.transform(
            sourceURL, size: quality)
        if transformed.absoluteString.contains("i.ytimg.com/vi/") {
            candidates = MusicArtworkURL.candidates(
                transformed, size: quality)
        } else {
            candidates = [transformed]
        }
        for candidate in candidates {
            var request = AppNetwork.request(url: candidate)
            // 表示時に取得済みならHTTPキャッシュから使う。
            // オフラインモード中はキャッシュ分だけ使う
            request.cachePolicy =
                Settings.offlineModeEnabled
                ? .returnCacheDataDontLoad
                : .returnCacheDataElseLoad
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
                    data, maxPixelSize: quality,
                    cropsBlackBars: !ArtworkBlackBars.keeps(
                        videoID: videoID)),
                    image.size.width >= 16,
                    image.size.height >= 16 else { return nil }
                // maxresdefaultが無い動画の代替小画像
                // （120x90）は失敗扱いにして次を試す
                if MusicArtworkURL.isSmallPlaceholder(
                    candidate: candidate,
                    width: image.size.width,
                    includeShorts: false) { return nil }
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
        guard let index = itemIndexByID[videoID],
              items.indices.contains(index)
        else { return }
        items[index].lastPlayedAt = Date()
        persistItemsDebounced()
    }

    /// この曲を消した時に上限判定の合計から減る分。
    /// totalBytesは歌詞キャッシュも含むため、音声と
    /// アートワークだけ引くと歌詞分が残ったまま数えられ、
    /// 上限内に収まった後も余分に他曲まで消してしまう
    private func evictableBytes(of item: Item) -> Int64 {
        item.bytes + (item.artworkBytes ?? 0)
            + fileSize(
                at: Self.lyricsCacheFileURL(videoID: item.id))
    }

    /// 上限超過分を、最後に再生したのが古い順に消す
    func enforceLimit() {
        let limit = Settings.musicCacheLimitBytes
        // 合計は1回だけ数え、消した分を引いていく
        // （削除のたびに全件を数え直さない）
        var total = totalBytes
        guard total > limit else { return }
        var removed = false
        // 削除のたびにitemsを全件走査し直さず、消えたIDを
        // 集めて最後に1回だけ外す
        var removedIDs = Set<String>()
        // 1曲だけで上限を超える曲は、他曲を全部消しても
        // 上限内に収まらないため、その曲自体を先に消す
        // （再生中・待機側の曲は消さず、他曲も巻き添えにしない）
        for item in items where !isProtected(item.id) {
            let bytes = evictableBytes(of: item)
            guard bytes > limit else { continue }
            if removeFiles(of: item) {
                removedIDs.insert(item.id)
                total -= bytes
                removed = true
            }
        }
        if !removedIDs.isEmpty {
            items.removeAll { removedIDs.contains($0.id) }
            removedIDs = []
        }
        if total > limit {
            // 保護中の曲だけで上限を超えている場合は、
            // 他曲を消しても収まらないため何も消さない
            let protectedBytes = items
                .filter { isProtected($0.id) }
                .reduce(Int64(0)) {
                    $0 + evictableBytes(of: $1)
                }
            if protectedBytes <= limit {
                let evictable = items
                    .filter { !isProtected($0.id) }
                    .sorted { $0.lastPlayedAt < $1.lastPlayedAt }
                for item in evictable where total > limit {
                    let bytes = evictableBytes(of: item)
                    if removeFiles(of: item) {
                        removedIDs.insert(item.id)
                        total -= bytes
                        removed = true
                    }
                }
                if !removedIDs.isEmpty {
                    items.removeAll {
                        removedIDs.contains($0.id)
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
        if ok, !removeLyricsCache(videoID: item.id) {
            ok = false
        }
        return ok
    }

    @discardableResult
    func delete(_ item: Item) -> Bool {
        // 再生中・待機側（次曲）のファイルは消さない
        // （再生・昇格が壊れるため）。終わってから
        // 改めて削除してもらう
        guard !isProtected(item.id) else {
            lastError = item.id == protectedID
                ? L("再生中の曲は削除できません。")
                : L("次に再生する曲は削除できません。")
            return false
        }
        // 取得中の同IDタスクが完了しても復活させない
        itemGenerations[item.id, default: 0] += 1
        guard removeFiles(of: item) else {
            lastError = L("削除できませんでした。")
            return false
        }
        items.removeAll { $0.id == item.id }
        persistItems()
        return true
    }

    /// 曲行「…」からの手動削除。まだ保存されておらず
    /// 取得中の場合も、完了後に復活しないよう無効化する。
    /// 再生中・待機側は拒否してfalseを返す
    @discardableResult
    func delete(videoID: String) -> Bool {
        guard !isProtected(videoID) else {
            lastError = videoID == protectedID
                ? L("再生中の曲は削除できません。")
                : L("次に再生する曲は削除できません。")
            return false
        }
        itemGenerations[videoID, default: 0] += 1
        // 削除による取消では手動追加を復活させない
        cancelPlaybackCapture(videoID: videoID,
                              fallbackManual: false)
        guard let item = items.first(where: { $0.id == videoID })
        else {
            _ = removeLyricsCache(videoID: videoID)
            return true
        }
        // delete(_:)側でも世代を進めるが、二重に進んでも
        // 取得中タスクが無効になるだけで問題ない
        return delete(item)
    }

    func deleteAll() {
        // 取得中・待ち行列のタスクを無効化し、完了しても
        // 記録・ファイルが復活しないようにする
        generation += 1
        for videoID in Array(playbackCaptures.keys) {
            // 全削除による取消では手動追加を復活させない
            cancelPlaybackCapture(videoID: videoID,
                                  fallbackManual: false)
        }
        var remaining: [Item] = []
        for item in items {
            if isProtected(item.id) || !removeFiles(of: item) {
                remaining.append(item)
            }
        }
        items = remaining
        // キャッシュ曲でない分の歌詞も含め、残った曲以外は
        // 歌詞キャッシュも全部消す
        let keepIDs = Set(remaining.map(\.id))
        if let files = try? FileManager.default
            .contentsOfDirectory(
                at: Self.lyricsCacheDirectory,
                includingPropertiesForKeys: nil) {
            for file in files
            where file.pathExtension == "json" {
                let id = file.deletingPathExtension()
                    .lastPathComponent
                if !keepIDs.contains(id) {
                    try? FileManager.default.removeItem(at: file)
                }
            }
        }
        invalidateLyricsCacheBytes()
        if remaining.contains(where: { $0.id == protectedID }) {
            lastError = L("再生中の曲は削除できません。")
        } else if remaining.contains(
            where: { $0.id == standbyProtectedID }) {
            lastError = L("次に再生する曲は削除できません。")
        } else if !remaining.isEmpty {
            lastError = L("削除できませんでした。")
        }
        PersistedDataGuard.removeBackup(key: itemsKey)
        persistItems()
        // 部分取得等の残骸も掃除する（保護中の曲の
        // ファイルは記録が残るため掃除対象にならない）。
        // 対象の洗い出しは今この時点で済ませ、削除だけ
        // 裏で行う。洗い出しまで裏に回すと、掃除が始まる
        // までの間に始まった取得（キャプチャ途中ファイルや
        // 登録直前の最終ファイル）まで消してしまう
        let referenced = Set(items.map(\.fileName))
            .union(items.compactMap(\.artworkFileName))
        let dir = directory
        let orphans = ((try? FileManager.default
            .contentsOfDirectory(atPath: dir.path)) ?? [])
            .filter { !referenced.contains($0) }
        Task.detached(priority: .utility) {
            for name in orphans {
                try? FileManager.default.removeItem(
                    at: dir.appendingPathComponent(name))
            }
        }
    }

    /// ストレージ管理用（音声＋アートワーク＋歌詞）
    func fileSize(for item: Item) -> Int64 {
        var total = fileSize(
            at: directory.appendingPathComponent(item.fileName))
        if let artworkFileName = item.artworkFileName {
            total += fileSize(
                at: directory
                    .appendingPathComponent(artworkFileName))
        }
        total += fileSize(
            at: Self.lyricsCacheFileURL(videoID: item.id))
        return total
    }

    private func fileSize(at url: URL) -> Int64 {
        Self.fileSizeValue(at: url)
    }

    /// 実ファイル容量（遅延確認の裏スレッドからも使う）
    nonisolated static func fileSizeValue(at url: URL)
        -> Int64 {
        let values = try? url.resourceValues(
            forKeys: [.totalFileAllocatedSizeKey, .fileSizeKey])
        return Int64(values?.totalFileAllocatedSize
                     ?? values?.fileSize ?? 0)
    }

    /// 保存用直列キュー。全件JSONのエンコードと
    /// UserDefaults書き込みをメインスレッドでやらない。
    /// 直列なので、後から予約した新しい内容が古い内容に
    /// 追い越されて上書きされることはない
    private static let persistQueue = DispatchQueue(
        label: "ytlite.music-cache-persist",
        qos: .userInitiated)

    /// 即時保存。保存・削除等の確定操作はこちらを使い、
    /// 予約中の遅延保存は取り消す（古い内容で上書きしない）
    private func persistItems() {
        persistItemsTask?.cancel()
        persistItemsTask = nil
        persistItemsPendingSince = nil
        let snapshot = items
        let key = itemsKey
        Self.persistQueue.async {
            if let data = try? JSONEncoder().encode(snapshot) {
                UserDefaults.standard.set(data, forKey: key)
            }
        }
    }

    /// 遅延保存。最終再生時刻・実長・アートワーク補完の
    /// ような、直近分が失われても次回補える更新用。
    /// 最後の更新から2秒後、遅くとも最初の予約から
    /// 10秒後にまとめて書く。前面を離れる時も書き切る
    /// 永続化キューに溜まった書き込みの完了を待つ。
    /// 削除直後の照合が古い保存件数を読まないため
    nonisolated func flushPersistedItems() {
        Self.persistQueue.sync {}
    }

    private func persistItemsDebounced() {
        let now = Date()
        if persistItemsPendingSince == nil {
            persistItemsPendingSince = now
        }
        if let since = persistItemsPendingSince,
           now.timeIntervalSince(since) >= 10 {
            persistItems()
            return
        }
        persistItemsTask?.cancel()
        persistItemsTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled, let self else { return }
            self.persistItems()
        }
    }

    private func loadMembershipSeenAt() {
        if let data = UserDefaults.standard.data(
            forKey: membershipSeenAtKey) {
            if let decoded = try? JSONDecoder().decode(
                [String: Date].self, from: data) {
                membershipSeenAt = decoded
            } else {
                PersistedDataGuard.backupCorrupt(
                    key: membershipSeenAtKey, data: data)
            }
        }
        // 期限管理導入前の所属は、導入時点を確認時刻として
        // 猶予を与える（即座に全部落とさない）。補完分は
        // 保存しないと起動のたびに期限が延び続けるため、
        // その場で書き切る
        let now = Date()
        var backfilled = false
        for id in memberships.keys
        where membershipSeenAt[id] == nil {
            membershipSeenAt[id] = now
            backfilled = true
        }
        if backfilled {
            persistMemberships()
        }
    }

    /// 期限切れのプレイリスト所属を落とす。
    /// キャッシュ済み曲ファイル自体は消さない。
    /// 件数上限は付けない（確認時刻が同点の既存分を
    /// 任意に落とす形になるため、期限だけで管理する）
    private func pruneMemberships() {
        let now = Date()
        let kept = memberships.filter { id, _ in
            guard let seenAt = membershipSeenAt[id]
            else { return false }
            return now.timeIntervalSince(seenAt)
                < Self.membershipTTL
        }
        guard kept.count != memberships.count else { return }
        memberships = kept
        rebuildMembershipIndex()
        playlistTitles = playlistTitles.filter {
            kept[$0.key] != nil
        }
        membershipSeenAt = membershipSeenAt.filter {
            kept[$0.key] != nil
        }
        persistMemberships()
    }

    private func persistMemberships() {
        let membershipsSnapshot = memberships
        let titlesSnapshot = playlistTitles
        let seenAtSnapshot = membershipSeenAt
        let membershipsKey = self.membershipsKey
        let titlesKey = self.titlesKey
        let seenAtKey = membershipSeenAtKey
        Self.persistQueue.async {
            if let data = try? JSONEncoder()
                .encode(membershipsSnapshot) {
                UserDefaults.standard.set(
                    data, forKey: membershipsKey)
            }
            if let data = try? JSONEncoder()
                .encode(titlesSnapshot) {
                UserDefaults.standard.set(data, forKey: titlesKey)
            }
            if let data = try? JSONEncoder()
                .encode(seenAtSnapshot) {
                UserDefaults.standard.set(
                    data, forKey: seenAtKey)
            }
        }
    }
}

/// 再生取得データのキャッシュ流用ライター。
/// AVPlayerが要求した範囲をそのまま一時ファイルへ書き、
/// 取得済み区間を記録する。全区間が揃った時だけ完了を
/// 通知し、欠けがある分は登録させない。書き込み失敗・
/// 上限超過では流用だけを諦め、再生自体は止めない
final class MusicCacheCaptureWriter {
    let tempURL: URL
    private let limitBytes: Int64
    private let lock = NSLock()
    private var handle: FileHandle?
    private var intervals: [(start: Int64, end: Int64)] = []
    private var totalBytes: Int64?
    private var failed = false
    private var completed = false
    private var discarded = false
    var onComplete: (() -> Void)?
    var onFailure: ((Int?) -> Void)?

    init(tempURL: URL, totalBytes: Int64?, limitBytes: Int64) {
        self.tempURL = tempURL
        self.totalBytes = totalBytes
        self.limitBytes = limitBytes
        try? FileManager.default.removeItem(at: tempURL)
        FileManager.default.createFile(
            atPath: tempURL.path, contents: nil)
        handle = try? FileHandle(forUpdating: tempURL)
        if handle == nil { failed = true }
        if let totalBytes, totalBytes > limitBytes {
            failed = true
        }
    }

    var isFailed: Bool {
        lock.lock(); defer { lock.unlock() }
        return failed || discarded
    }

    /// 全体長を応答ヘッダー等から確定する。
    /// 既知の全体長と食い違う場合は流用を諦める
    func noteTotalBytes(_ total: Int64) {
        var failure = false
        lock.lock()
        if let known = totalBytes, known != total {
            failure = !failed && !discarded
            failed = true
        } else {
            totalBytes = total
            if total > limitBytes {
                failure = !failed && !discarded
                failed = true
            }
        }
        lock.unlock()
        if failure { onFailure?(nil) }
        checkCompletion()
    }

    /// 取得した範囲を書き込む。offsetはファイル先頭基準
    func write(_ data: Data, at offset: Int64) {
        guard !data.isEmpty, offset >= 0 else { return }
        var failure = false
        lock.lock()
        if !failed, !discarded, let handle {
            let end = offset + Int64(data.count)
            if end > limitBytes
                || (totalBytes.map { end > $0 } ?? false) {
                failed = true
                failure = true
            } else {
                do {
                    try handle.seek(toOffset: UInt64(offset))
                    try handle.write(contentsOf: data)
                    addInterval(start: offset, end: end)
                } catch {
                    failed = true
                    failure = true
                }
            }
        }
        lock.unlock()
        if failure { onFailure?(nil) }
        checkCompletion()
    }

    /// 区間は常に開始順・統合済みで保つ。書き込みのたびに
    /// 全区間をsort＋再構築せず、挿入位置の前後だけ統合する
    private func addInterval(start: Int64, end: Int64) {
        var newStart = start
        var newEnd = end
        // 挿入位置（開始がnewStart以下で最後の区間の次）
        var insertAt = intervals.count
        for index in intervals.indices
        where intervals[index].start > newStart {
            insertAt = index
            break
        }
        // 前の区間と重なる／接するなら取り込む
        if insertAt > 0,
           intervals[insertAt - 1].end >= newStart {
            insertAt -= 1
            newStart = min(newStart, intervals[insertAt].start)
            newEnd = max(newEnd, intervals[insertAt].end)
            intervals.remove(at: insertAt)
        }
        // 後ろの区間と重なる／接する分も取り込む
        while insertAt < intervals.count,
              intervals[insertAt].start <= newEnd {
            newEnd = max(newEnd, intervals[insertAt].end)
            intervals.remove(at: insertAt)
        }
        intervals.insert((newStart, newEnd), at: insertAt)
    }

    private func checkCompletion() {
        var shouldNotify = false
        lock.lock()
        if !failed, !discarded, !completed,
           let totalBytes, totalBytes > 0,
           intervals.count == 1,
           intervals[0].start == 0,
           intervals[0].end >= totalBytes {
            completed = true
            shouldNotify = true
            try? handle?.close()
            handle = nil
        }
        lock.unlock()
        if shouldNotify { onComplete?() }
    }

    /// 途中ファイルを捨てる。完了済みでも登録前なら捨てる
    func discard() {
        lock.lock()
        discarded = true
        try? handle?.close()
        handle = nil
        lock.unlock()
        try? FileManager.default.removeItem(at: tempURL)
    }

    /// 登録へ渡す前にファイルを閉じる
    func closeForRegistration() {
        lock.lock()
        try? handle?.close()
        handle = nil
        lock.unlock()
    }
}

/// Musicキャッシュ対象曲の再生用ローダー。
/// AVPlayerの範囲要求をそのままgooglevideoへ中継し、
/// 応答データを再生へ渡しながらキャプチャへも書く。
/// 直接取得と違いRange要求の形はAVPlayer任せのままで、
/// 追加の取得はしない。取得失敗は通常通り
/// loadingRequestの失敗として返し、候補フォールバック
/// （AAC→HLS）に任せる
final class MusicCacheCaptureLoader: NSObject,
    AVAssetResourceLoaderDelegate, URLSessionDataDelegate {
    static let scheme = "ytmusiccache"
    static let queue = DispatchQueue(
        label: "ytlite.music-cache-capture")
    private let candidate: InnerTube.StreamCandidate
    private let writer: MusicCacheCaptureWriter
    var onStatus: ((String) -> Void)?

    private struct Pending {
        let loadingRequest: AVAssetResourceLoadingRequest
        var task: URLSessionDataTask
        /// 応答データのファイル先頭基準オフセット
        var nextOffset: Int64
        /// Range無視200で先頭から来た場合に捨てる分
        var skipBytes: Int64
        /// AVPlayerへ渡すべき残りバイト数（nilは終端まで）
        var remaining: Int64?
        var status: Int?
    }
    private var pending: [Int: Pending] = [:]
    /// URLSessionはdelegate（このローダー自身）を強く
    /// 保持するため、ローダーがsessionを強く持つと循環
    /// 参照で解放されず、再生を離れても取得が止まらない。
    /// 再生側が手放す時にinvalidate()で必ず切る。
    /// 未使用のまま終わる場合にsessionを作らないよう、
    /// 最初のデータ要求で生成する（pending・session・
    /// invalidatedへのアクセスは全てSelf.queue上）
    private var session: URLSession?
    private var invalidated = false

    init(candidate: InnerTube.StreamCandidate,
         writer: MusicCacheCaptureWriter) {
        self.candidate = candidate
        self.writer = writer
    }

    /// 再生側がこのローダーを手放す時の後始末。進行中の
    /// 取得は止め、sessionとdelegateの循環を切る。
    /// pendingはキャンセル完了通知（didComplete）で
    /// loadingRequestを閉じさせるため残す。以後の要求は
    /// 受け付けない（捨てたアセットからの要求でsessionを
    /// 作り直すと再びリークするため）
    func invalidate() {
        Self.queue.async { [self] in
            guard !invalidated else { return }
            invalidated = true
            session?.invalidateAndCancel()
            session = nil
        }
    }

    static func proxied(_ url: URL) -> URL {
        var components = URLComponents(
            url: url, resolvingAgainstBaseURL: false)
        components?.scheme = scheme
        return components?.url ?? url
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource
            loadingRequest: AVAssetResourceLoadingRequest)
        -> Bool {
        guard !invalidated else {
            loadingRequest.finishLoading(
                with: NSError(
                    domain: "YTLiteStream", code: -6,
                    userInfo: [NSLocalizedDescriptionKey:
                                "Capture loader invalidated"]))
            return true
        }
        guard let dataRequest = loadingRequest.dataRequest
        else {
            // 種別・全体長だけの要求。候補の全体長で答える
            if let info = loadingRequest
                .contentInformationRequest {
                info.contentType = UTType(
                    mimeType: "audio/mp4")?.identifier
                info.isByteRangeAccessSupported = true
                if let total = candidate.contentLength {
                    info.contentLength = total
                }
            }
            loadingRequest.finishLoading()
            return true
        }
        let start = dataRequest.currentOffset
        let length = dataRequest.requestsAllDataToEndOfResource
            ? nil : Int64(dataRequest.requestedLength)
        var request = AppNetwork.request(url: candidate.url)
        request.networkServiceType = .responsiveAV
        request.setValue(candidate.userAgent,
                         forHTTPHeaderField:
                            AppNetwork.userAgentHeader)
        if let length, length > 0 {
            request.setValue(
                "bytes=\(start)-\(start + length - 1)",
                forHTTPHeaderField: "Range")
        } else if start > 0 {
            request.setValue("bytes=\(start)-",
                             forHTTPHeaderField: "Range")
        }
        let activeSession: URLSession
        if let session {
            activeSession = session
        } else {
            let queue = OperationQueue()
            queue.maxConcurrentOperationCount = 4
            queue.underlyingQueue = Self.queue
            activeSession = AppNetwork.makeSession(
                delegate: self, delegateQueue: queue,
                timeoutIntervalForRequest: 20,
                httpMaximumConnectionsPerHost: 4)
            session = activeSession
        }
        let task = activeSession.dataTask(with: request)
        pending[task.taskIdentifier] = Pending(
            loadingRequest: loadingRequest, task: task,
            nextOffset: start, skipBytes: 0,
            remaining: length, status: nil)
        task.resume()
        return true
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        didCancel loadingRequest:
            AVAssetResourceLoadingRequest) {
        for (id, entry) in pending
        where entry.loadingRequest === loadingRequest {
            pending[id] = nil
            entry.task.cancel()
        }
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping
            (URLSession.ResponseDisposition) -> Void) {
        guard var entry = pending[dataTask.taskIdentifier],
              let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            return
        }
        entry.status = http.statusCode
        onStatus?("HTTP \(http.statusCode) "
                  + "\(candidate.url.host ?? "")")
        if http.statusCode >= 400 {
            pending[dataTask.taskIdentifier] = nil
            writer.onFailure?(http.statusCode)
            entry.loadingRequest.finishLoading(
                with: NSError(
                    domain: "YTLiteStream",
                    code: http.statusCode,
                    userInfo: [NSLocalizedDescriptionKey:
                                "HTTP \(http.statusCode)"]))
            completionHandler(.cancel)
            return
        }
        // 全体長と開始位置を応答で確定する
        var total = candidate.contentLength
        if http.statusCode == 206,
           let range = http.value(
               forHTTPHeaderField: "Content-Range") {
            // bytes start-end/total
            let parts = range
                .replacingOccurrences(of: "bytes ", with: "")
                .split(separator: "/")
            if parts.count == 2 {
                if let totalValue = Int64(parts[1]) {
                    total = totalValue
                }
                let bounds = parts[0].split(separator: "-")
                if let startValue = bounds.first
                    .flatMap({ Int64($0) }),
                   startValue != entry.nextOffset {
                    pending[dataTask.taskIdentifier] = nil
                    writer.onFailure?(nil)
                    entry.loadingRequest.finishLoading(
                        with: NSError(
                            domain: "YTLiteStream", code: -5,
                            userInfo: [
                                NSLocalizedDescriptionKey:
                                    "Range mismatch"]))
                    completionHandler(.cancel)
                    return
                }
            }
        } else if http.statusCode == 200 {
            // Range無視で先頭から来た。要求位置までは
            // キャプチャへ書きながら読み捨てる
            entry.skipBytes = entry.nextOffset
            entry.nextOffset = 0
            if http.expectedContentLength > 0 {
                total = http.expectedContentLength
            }
        }
        if let total {
            writer.noteTotalBytes(total)
        }
        if let info = entry.loadingRequest
            .contentInformationRequest {
            if let mime = http.mimeType,
               let uti = UTType(mimeType: mime)?.identifier {
                info.contentType = uti
            } else {
                info.contentType = UTType(
                    mimeType: "audio/mp4")?.identifier
            }
            info.isByteRangeAccessSupported = true
            if let total {
                info.contentLength = total
            }
        }
        pending[dataTask.taskIdentifier] = entry
        completionHandler(.allow)
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask,
        didReceive data: Data) {
        guard var entry = pending[dataTask.taskIdentifier]
        else { return }
        var chunk = data
        // キャプチャへは要求位置より前の分も含めて書く
        writer.write(chunk, at: entry.nextOffset)
        entry.nextOffset += Int64(chunk.count)
        if entry.skipBytes > 0 {
            let skip = min(entry.skipBytes,
                           Int64(chunk.count))
            entry.skipBytes -= skip
            chunk = chunk.dropFirst(Int(skip))
        }
        if let remaining = entry.remaining {
            if remaining <= 0 {
                pending[dataTask.taskIdentifier] = entry
                dataTask.cancel()
                return
            }
            if Int64(chunk.count) > remaining {
                chunk = chunk.prefix(Int(remaining))
            }
            entry.remaining = remaining - Int64(chunk.count)
        }
        if !chunk.isEmpty {
            entry.loadingRequest.dataRequest?
                .respond(with: chunk)
        }
        pending[dataTask.taskIdentifier] = entry
        if entry.remaining == 0 {
            // 要求分を渡し切ったら取得を止める。
            // 完了通知側でfinishLoadingする
            dataTask.cancel()
        }
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        didCompleteWithError error: Error?) {
        guard let entry = pending.removeValue(
            forKey: task.taskIdentifier) else { return }
        if let error,
           (error as NSError).code != NSURLErrorCancelled {
            entry.loadingRequest.finishLoading(with: error)
            return
        }
        entry.loadingRequest.finishLoading()
    }
}
