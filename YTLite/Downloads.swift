import Foundation
import AVFoundation

/// オフライン保存（プログレッシブ形式をファイル保存して再生）
@MainActor
final class DownloadManager: ObservableObject {
    static let shared = DownloadManager()

    struct Item: Identifiable, Codable, Hashable {
        var id: String // videoID
        var title: String
        var channelTitle: String
        var thumbnailURL: URL?
        // 旧記録に無いためOptional（無い分はバッジなし）
        var isMembersOnly: Bool?
        var fileName: String
        var savedAt: Date
    }

    /// ダウンロード開始前の確認表示用。候補を先に取得しておき、
    /// 確認後にそのまま使う（確認用と実行用でplayerリクエストを
    /// 2回飛ばすとbot判定を悪化させるため）。
    struct Plan {
        var videoID: String
        var candidates: [InnerTube.StreamCandidate]
        /// bot判定で他候補を試さず止めたか
        var botStopped: Bool
        var qualityLabel: String?
        var estimatedBytes: Int64?
        var freeBytes: Int64?
        var durationText: String?
        /// 候補取得時刻。確認表示を開いたまま放置すると
        /// 候補URLが失効するため、実行時に
        /// 古ければ候補を取り直す
        var createdAt = Date()

        var requiredBytes: Int64? { estimatedBytes }

        var isStale: Bool {
            if Date().timeIntervalSince(createdAt) > 600 {
                return true
            }
            let urls = candidates.map(\.url)
            return urls.contains {
                DownloadManager.isExpiredCandidateURL($0)
            }
        }

        /// 推定容量・空き容量が不明な場合は「十分」とは
        /// 断定せず、確認表示にその旨を出す（spaceUnknown）。
        /// 不明だけで保存を禁止すると推定の取れない動画が
        /// 一切保存できなくなるため、実行時は取得中にも
        /// 空き容量を見て足りなくなれば中断する。ここでは
        /// 既知の不足と、空きが極端に少ない場合だけを
        /// 不足とする
        var hasEnoughSpace: Bool {
            guard let freeBytes else { return true }
            if freeBytes < 50 * 1024 * 1024 { return false }
            guard let requiredBytes else { return true }
            return requiredBytes <= freeBytes
        }

        var spaceUnknown: Bool {
            requiredBytes == nil || freeBytes == nil
        }

        var summary: String {
            var lines: [String] = []
            if let qualityLabel {
                lines.append(Lf("画質: %@", "\(qualityLabel)"))
            }
            if let estimatedBytes {
                lines.append(Lf("容量: 約%@", "\(Format.fileSize(estimatedBytes))"))
            } else {
                lines.append(L("容量: 不明"))
            }
            if let durationText {
                lines.append(Lf("長さ: %@", "\(durationText)"))
            }
            lines.append(L("形式: MP4"))
            if let freeBytes {
                lines.append(Lf("端末の空き容量: %@", "\(Format.fileSize(freeBytes))"))
            }
            if !hasEnoughSpace {
                lines.append(L("空き容量が不足しているため保存できません。"))
            } else if spaceUnknown {
                lines.append(L("必要容量を確認できないため、空き容量が足りなくなった時点で中断します。"))
            }
            return lines.joined(separator: "\n")
        }
    }

    @Published private(set) var items: [Item] = []
    @Published private(set) var downloadingIDs: Set<String> = []
    @Published var lastError: String?

    /// 共有プレーヤー（MusicViewのchrome表示時に登録）。
    /// 再生中のダウンロード動画を削除させない判定に使う
    weak var playbackPlayer: PlayerController?

    /// この項目のファイルを今まさに再生中か。同じ動画を
    /// ストリーム再生中（候補あり）やMusicの音声のみ再生中は
    /// ローカルファイルを使っていないため対象外にする
    private func isPlayingLocalFile(_ item: Item) -> Bool {
        guard let player = playbackPlayer else { return false }
        return player.currentVideoID == item.id
            && !player.currentAudioOnly
            && player.currentStreamCandidate == nil
    }

    private let defaultsKey = "ytlite.downloads"

    /// 取得中タスクの有効フラグ。削除・全削除で無効化し、
    /// 完了した旧タスクが記録を復活させないようにする。
    /// 監視側は協調プールから250msごとに読むため、
    /// MainActorの辞書を直接読まずロック付き箱で渡す
    /// （削除の瞬間の書き換えと競合しない）
    final class ValidityBox: @unchecked Sendable {
        private let lock = NSLock()
        private var valid = true
        var isValid: Bool {
            lock.lock(); defer { lock.unlock() }
            return valid
        }
        func invalidate() {
            lock.lock(); valid = false; lock.unlock()
        }
    }
    private var activeBoxes: [String: ValidityBox] = [:]

    /// fileNameは単一コンポーネントだけを許可する。
    /// "../"等を含む記録で保存先ディレクトリの外を
    /// 読み書き・削除しないため
    nonisolated static func isSafeFileName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".."
            && !name.contains("/")
    }

    private init() {
        // 記録が存在して読めた場合だけ掃除する。記録自体が
        // 無い場合（UserDefaultsだけ消えた等）に、実ファイル
        // まで全削除しない。「記録が空」とは区別する
        var canCleanup = false
        if let data = UserDefaults.standard.data(forKey: defaultsKey) {
            if let decoded = try? JSONDecoder()
                .decode([Item].self, from: data) {
                canCleanup = true
                items = decoded.filter { item in
                    guard Self.isSafeFileName(item.fileName)
                    else { return false }
                    let url = fileURL(for: item)
                    let size = (try? FileManager.default
                        .attributesOfItem(atPath: url.path)[.size]
                        as? Int) ?? 0
                    return size > 0
                }
            } else {
                // 記録が読めない時は実ファイルを消さず、
                // 上書きで失われる前に退避しておく
                PersistedDataGuard.backupCorrupt(
                    key: defaultsKey, data: data)
            }
        }
        if canCleanup {
            cleanupOrphanFiles()
        }
    }

    /// 記録から参照されていないファイル（取得途中で終了した残骸、
    /// 旧再開用の途中ファイル含む）を掃除する
    private func cleanupOrphanFiles() {
        OrphanFileCleanup.run(
            directory: directory,
            referenced: Set(items.map(\.fileName)))
    }

    /// googlevideo候補URLの失効時刻（expire=）を過ぎて
    /// いる／間近か
    nonisolated static func isExpiredCandidateURL(
        _ url: URL) -> Bool {
        guard let components = URLComponents(
                  url: url, resolvingAgainstBaseURL: false),
              let expireText = components.queryItems?
                  .first(where: { $0.name == "expire" })?.value,
              let expire = TimeInterval(expireText)
        else { return false }
        return expire < Date().timeIntervalSince1970 + 60
    }


    /// アクセスごとにcreateDirectoryしないよう一度だけ作る
    private lazy var directory: URL = {
        let base = FileManager.default.urls(for: .documentDirectory,
                                            in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("Downloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir,
                                                 withIntermediateDirectories: true)
        return dir
    }()

    func fileURL(for item: Item) -> URL {
        directory.appendingPathComponent(item.fileName)
    }

    func isDownloaded(_ videoID: String) -> Bool {
        items.contains { $0.id == videoID }
    }

    private func freeBytes() -> Int64? {
        let values = try? directory.resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }

    /// 確認表示用に候補と容量・画質を先に取得する。
    func prepare(video: VideoItem) async -> Plan? {
        guard !isDownloaded(video.id),
              !downloadingIDs.contains(video.id) else { return nil }
        lastError = nil
        let cooldown = InnerTube.cooldownRemainingMinutes
        guard cooldown == 0 else {
            lastError = Lf("bot判定のため、あと%@分間", "\(cooldown)")
                + L("ダウンロードできません。")
            Diag.record(
                Diag.download,
                "結果=候補取得不可 理由=クールダウン"
                    + " 残り約\(cooldown)分")
            return nil
        }
        let preferHigh = Settings.downloadQuality == "high"
        let fetched = await InnerTube.progressiveCandidates(
            videoID: video.id, preferHigh: preferHigh)
        let candidates = fetched.candidates
        guard !candidates.isEmpty else {
            lastError = fetched.botStopped
                ? L("bot判定のため、他の候補は試していません。")
                : L("ダウンロード可能な形式が見つかりませんでした。")
            Diag.record(
                Diag.download,
                "結果=候補なし botStopped=\(fetched.botStopped)"
                    + " 候補取得=[\(InnerTube.lastDownloadAttemptDiag)]")
            return nil
        }
        Diag.record(
            Diag.download,
            "確認表示用候補取得: 候補数=\(candidates.count)"
                + " botStopped=\(fetched.botStopped)"
                + " 候補取得=[\(InnerTube.lastDownloadAttemptDiag)]")
        return Plan(
            videoID: video.id,
            candidates: candidates,
            botStopped: fetched.botStopped,
            qualityLabel: candidates.first?.qualityLabel,
            estimatedBytes: candidates.first?.estimatedBytes,
            freeBytes: freeBytes(),
            durationText: Format.duration(video.durationSeconds)
                ?? video.durationText)
    }

    func download(video: VideoItem, plan: Plan? = nil) async {
        guard !isDownloaded(video.id), !downloadingIDs.contains(video.id) else { return }
        downloadingIDs.insert(video.id)
        lastError = nil
        defer { downloadingIDs.remove(video.id) }
        let box = ValidityBox()
        activeBoxes[video.id] = box
        defer {
            if activeBoxes[video.id] === box {
                activeBoxes[video.id] = nil
            }
        }
        func isCurrent() -> Bool { box.isValid }
        // 確認表示を開いたまま放置されたPlanは候補が
        // 失効しているため捨てて取り直す
        var plan = (plan?.videoID == video.id) ? plan : nil
        if let currentPlan = plan, currentPlan.isStale {
            plan = nil
        }
        // 取得・検証の段階（診断用。タイトル・
        // 動画ID・URL・トークン値は含めない）
        var diagLines: [String] = []
        func recordDownloadDiag(result: String) {
            Diag.record(
                Diag.download,
                "結果=\(result)"
                    + (diagLines.isEmpty
                        ? ""
                        : " 詳細=[\(diagLines.joined(separator: " / "))]")
                    + " 候補取得=[\(InnerTube.lastDownloadAttemptDiag)]")
        }
        if let plan {
            // 空き容量は確認時点の値でなく今の値で見る
            let free = freeBytes()
            if let required = plan.requiredBytes, let free,
               required > free {
                lastError = L("空き容量が不足しているため保存できません。")
                diagLines.append(
                    "空き容量不足 required=\(required)"
                        + " free=\(free)")
                recordDownloadDiag(result: "失敗")
                return
            }
            if !plan.hasEnoughSpace {
                lastError = L("空き容量が不足しているため保存できません。")
                diagLines.append("空き容量不足（確認時点判定）")
                recordDownloadDiag(result: "失敗")
                return
            }
        }
        let preferHigh = Settings.downloadQuality == "high"
        let fileName = "\(video.id).mp4"
        let destination = directory.appendingPathComponent(fileName)
        var lastStatus: Int? = nil
        // 実因を表す最終エラー文。取得自体はHTTP 206で
        // 成功しても検証で落ちた場合に、表示が
        // 「HTTP 206」になって実因が隠れる問題への対策で、
        // 検証等の実因をHTTP表示より優先する
        var lastFailureMessage: String? = nil
        var saved = false

        // プログレッシブ候補を順に試す。確認表示で取得済みの
        // 候補があれば使う。
        let candidates: [InnerTube.StreamCandidate]
        var botStopped = plan?.botStopped ?? false
        if let plan {
            candidates = plan.candidates
        } else {
            let fetched = await InnerTube.progressiveCandidates(
                videoID: video.id, preferHigh: preferHigh)
            candidates = fetched.candidates
            botStopped = fetched.botStopped
        }
        for (candidateIndex, candidate) in
            candidates.enumerated() {
            guard isCurrent() else {
                diagLines.append("中断（削除等）")
                recordDownloadDiag(result: "中断")
                return
            }
            let summary =
                InnerTube.downloadCandidateSummary(candidate)
            let result = await fetchFile(
                candidate, to: destination,
                expectedDuration: video.durationSeconds.map {
                    Double($0)
                },
                isCurrent: isCurrent)
            if let status = result.status { lastStatus = status }
            if !result.ok {
                diagLines.append(
                    "候補\(candidateIndex + 1)取得失敗 [\(summary)]"
                        + " \(result.detail)")
                if result.status == nil
                    || (result.status ?? 0) < 400 {
                    // HTTPエラーでない取得失敗は実因として
                    // 表示を優先する（206等の成功ステータスで
                    // 上書きしない）
                    lastFailureMessage =
                        L("ダウンロードに失敗しました。")
                }
                continue
            }
            // 部分取得・エラーページを掴んでいないか、
            // 映像として読めるか確かめてから成功とする
            let verification =
                await Self.isPlayableVideoFile(destination)
            if verification.ok {
                diagLines.append(
                    "候補\(candidateIndex + 1)取得成功 [\(summary)]"
                        + " \(result.detail)"
                        + " 検証=成功 \(verification.detail)")
                saved = true
                break
            }
            diagLines.append(
                "候補\(candidateIndex + 1)検証失敗 [\(summary)]"
                    + " \(result.detail)"
                    + " 検証=失敗 \(verification.detail)")
            lastFailureMessage =
                L("ダウンロードしたファイルを再生できませんでした（検証失敗）。")
            try? FileManager.default.removeItem(at: destination)
        }

        guard saved else {
            // 実因（検証・非HTTP取得失敗）を優先し、
            // HTTP表示はエラー応答（400以上）の時だけ使う。
            // 以前は検証失敗でも直近の成功ステータス
            // 「HTTP 206」が表示されていた
            if let lastFailureMessage {
                lastError = lastFailureMessage
            } else if let lastStatus, lastStatus >= 400 {
                lastError = Lf("ダウンロードに失敗しました (HTTP %@)。", "\(lastStatus)")
            } else if botStopped {
                lastError = L("bot判定のため、他の候補は試していません。")
            } else if candidates.isEmpty {
                lastError = L("ダウンロード可能な形式が見つかりませんでした。")
            } else {
                lastError = L("ダウンロードに失敗しました。")
            }
            diagLines.append(
                "botStopped=\(botStopped)"
                    + " 候補数=\(candidates.count)"
)
            recordDownloadDiag(result: "失敗")
            return
        }
        // 取得中に削除・全削除されていたら復活させない
        guard isCurrent() else {
            try? FileManager.default.removeItem(at: destination)
            diagLines.append("取得後に削除されていたため破棄")
            recordDownloadDiag(result: "中断")
            return
        }
        recordDownloadDiag(result: "成功")
        items.removeAll { $0.id == video.id }
        items.insert(Item(id: video.id, title: video.title,
                          channelTitle: video.channelTitle,
                          thumbnailURL: video.thumbnailURL,
                          isMembersOnly: video.isMembersOnly,
                          fileName: fileName, savedAt: Date()), at: 0)
        persist()
    }

    /// 候補URLをファイルへ取得する（共通Fetcher）。
    private func fetchFile(
        _ candidate: InnerTube.StreamCandidate,
        to destination: URL,
        expectedDuration: Double?,
        isCurrent: @escaping () -> Bool)
        async -> (ok: Bool, status: Int?, detail: String) {
        let result = await GoogleVideoFetcher.fetch(
            candidate, to: destination,
            expectedDuration: expectedDuration,
            fallbackChunk: 4 * 1024 * 1024,
            freeBytes: { [weak self] in self?.freeBytes() },
            isCurrent: isCurrent)
        return (result.ok, result.status, result.detail)
    }

    /// 保存したファイルが映像として読めるか。
    /// 失敗理由（映像トラック無し／長さ不正／読み込み
    /// エラー）も診断用に返す
    private static func isPlayableVideoFile(_ url: URL) async
        -> (ok: Bool, detail: String) {
        let asset = AVURLAsset(url: url)
        let tracks: [AVAssetTrack]
        do {
            tracks = try await asset
                .loadTracks(withMediaType: .video)
        } catch {
            return (false,
                    "映像トラック読み込みエラー: "
                        + error.localizedDescription)
        }
        let duration: Double
        do {
            duration = try await asset.load(.duration).seconds
        } catch {
            return (false,
                    "長さ読み込みエラー: "
                        + error.localizedDescription
                        + " 映像トラック数=\(tracks.count)")
        }
        let ok = !tracks.isEmpty && duration > 0
        return (ok,
                "映像トラック数=\(tracks.count)"
                    + " 長さ=\(String(format: "%.1f", duration))秒")
    }

    func delete(_ item: Item) {
        // 再生中のファイルは消さない（シーク・再読み込みで
        // 再生が壊れるため）。停止後に改めて削除してもらう
        guard !isPlayingLocalFile(item) else {
            lastError = L("再生中の動画は削除できません。")
            return
        }
        // 取得中の同IDタスクが完了しても復活させない
        activeBoxes[item.id]?.invalidate()
        let url = fileURL(for: item)
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            // 消せなかった場合は記録も残し、実ファイルと
            // 一致させる（次回起動時の掃除対象にもしない）
            if FileManager.default.fileExists(atPath: url.path) {
                lastError = L("削除できませんでした。")
                return
            }
        }
        items.removeAll { $0.id == item.id }
        persist()
    }

    /// ストレージ管理用
    func fileSize(for item: Item) -> Int64 {
        let values = try? fileURL(for: item).resourceValues(
            forKeys: [.totalFileAllocatedSizeKey, .fileSizeKey])
        return Int64(values?.totalFileAllocatedSize ?? values?.fileSize ?? 0)
    }

    func deleteAll() {
        // 取得中のタスクを無効化し、完了しても
        // 記録・ファイルが復活しないようにする
        for box in activeBoxes.values { box.invalidate() }
        var remaining: [Item] = []
        for item in items {
            // 再生中のファイルは残す（単体削除と同じ保護）
            if isPlayingLocalFile(item) {
                remaining.append(item)
                continue
            }
            let url = fileURL(for: item)
            do {
                try FileManager.default.removeItem(at: url)
            } catch {
                if FileManager.default
                    .fileExists(atPath: url.path) {
                    remaining.append(item)
                }
            }
        }
        items = remaining
        if remaining.contains(where: isPlayingLocalFile) {
            lastError = L("再生中の動画は削除できません。")
        } else if !remaining.isEmpty {
            lastError = L("削除できませんでした。")
        }
        PersistedDataGuard.removeBackup(key: defaultsKey)
        persist()
        cleanupOrphanFiles()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(items) {
            UserDefaults.standard.set(data, forKey: defaultsKey)
        }
    }
}


/// 記録から参照されていないファイルの掃除（共通）
enum OrphanFileCleanup {
    static func run(directory: URL, referenced: Set<String>) {
        guard let names = try? FileManager.default
            .contentsOfDirectory(atPath: directory.path)
        else { return }
        for name in names where !referenced.contains(name) {
            let url = directory.appendingPathComponent(name)
            try? FileManager.default.removeItem(at: url)
        }
    }
}
