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
        var fileName: String
        var savedAt: Date
    }

    /// ダウンロード開始前の確認表示用。候補を先に取得しておき、
    /// 確認後にそのまま使う（確認用と実行用でplayerリクエストを
    /// 2回飛ばすとbot判定を悪化させるため）。
    struct Plan {
        var videoID: String
        var candidates: [InnerTube.StreamCandidate]
        var adaptive: InnerTube.AdaptiveDownload?
        /// bot判定で他候補を試さず止めたか。実行時に候補取得が
        /// 失敗しても、adaptive取得でplayerを叩き直さないため保持する
        var botStopped: Bool
        var qualityLabel: String?
        var estimatedBytes: Int64?
        var freeBytes: Int64?
        var durationText: String?
        /// 候補取得時刻。確認表示を開いたまま放置すると
        /// 候補URL／PO Tokenが失効するため、実行時に
        /// 古ければ候補を取り直す
        var createdAt = Date()

        /// 合成経路は映像・音声の一時ファイルと出力が
        /// 同時に要るため、最終容量の約2倍を見込む
        var requiredBytes: Int64? {
            guard let estimatedBytes else { return nil }
            return adaptive != nil && candidates.isEmpty
                ? estimatedBytes * 2 : estimatedBytes
        }

        var isStale: Bool {
            if Date().timeIntervalSince(createdAt) > 600 {
                return true
            }
            let urls = candidates.map(\.url)
                + [adaptive?.video.url, adaptive?.audio.url]
                    .compactMap { $0 }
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

    private let defaultsKey = "ytlite.downloads"

    /// 取得中タスクの世代。削除・全削除で世代を進め、
    /// 完了した旧タスクが記録を復活させないようにする
    private var generation = 0
    private var itemGenerations: [String: Int] = [:]

    private init() {
        var recordsReadable = true
        if let data = UserDefaults.standard.data(forKey: defaultsKey) {
            if let decoded = try? JSONDecoder()
                .decode([Item].self, from: data) {
                items = decoded.filter { item in
                    let url = fileURL(for: item)
                    let size = (try? FileManager.default
                        .attributesOfItem(atPath: url.path)[.size]
                        as? Int) ?? 0
                    return size > 0
                }
            } else {
                // 記録が読めない時は実ファイルを消さない
                recordsReadable = false
            }
        }
        if recordsReadable {
            cleanupOrphanFiles()
        }
    }

    /// 記録から参照されていないファイル（合成途中・
    /// 取得途中で終了した残骸）を掃除する
    private func cleanupOrphanFiles() {
        let referenced = Set(items.map(\.fileName))
        guard let names = try? FileManager.default
            .contentsOfDirectory(atPath: directory.path)
        else { return }
        for name in names where !referenced.contains(name) {
            try? FileManager.default.removeItem(
                at: directory.appendingPathComponent(name))
        }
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

    private func isCurrent(videoID: String,
                           generation: Int,
                           itemGeneration: Int) -> Bool {
        generation == self.generation
            && itemGeneration == (itemGenerations[videoID] ?? 0)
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

    private func freeBytes() -> Int64? {
        let values = try? directory.resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }

    /// 確認表示用に候補と容量・画質を先に取得する。
    /// プログレッシブ候補があれば合成用（adaptive）はまだ取らない
    /// （余分なplayerリクエストを避ける。必要な時だけ実行時に取る）。
    func prepare(video: VideoItem) async -> Plan? {
        guard !isDownloaded(video.id),
              !downloadingIDs.contains(video.id) else { return nil }
        lastError = nil
        let cooldown = InnerTube.cooldownRemainingMinutes
        guard cooldown == 0 else {
            lastError = Lf("bot判定のため、あと%@分間", "\(cooldown)")
                + L("ダウンロードできません。")
            return nil
        }
        let preferHigh = Settings.downloadQuality == "high"
        // ユーザー操作で始めた取得。bot判定後に他候補へ
        // 進む前は確認を出す
        let fetched = await InnerTube.progressiveCandidates(
            videoID: video.id, preferHigh: preferHigh,
            interactive: true)
        let candidates = fetched.candidates
        var adaptive: InnerTube.AdaptiveDownload? = nil
        if candidates.isEmpty, !fetched.botStopped {
            adaptive = await InnerTube.adaptiveDownloadCandidate(
                videoID: video.id, preferHigh: preferHigh)
        }
        guard !candidates.isEmpty || adaptive != nil else {
            lastError = fetched.botStopped
                ? L("bot判定のため、他の候補は試していません。")
                : L("ダウンロード可能な形式が見つかりませんでした。")
            return nil
        }
        return Plan(
            videoID: video.id,
            candidates: candidates,
            adaptive: adaptive,
            botStopped: fetched.botStopped,
            qualityLabel: candidates.first?.qualityLabel
                ?? adaptive?.qualityLabel,
            estimatedBytes: candidates.first?.estimatedBytes
                ?? adaptive?.estimatedBytes,
            freeBytes: freeBytes(),
            durationText: Format.duration(video.durationSeconds)
                ?? video.durationText)
    }

    func download(video: VideoItem, plan: Plan? = nil) async {
        guard !isDownloaded(video.id), !downloadingIDs.contains(video.id) else { return }
        downloadingIDs.insert(video.id)
        lastError = nil
        defer { downloadingIDs.remove(video.id) }
        let startGeneration = generation
        let startItemGeneration = itemGenerations[video.id] ?? 0
        func isCurrent() -> Bool {
            self.isCurrent(videoID: video.id,
                      generation: startGeneration,
                      itemGeneration: startItemGeneration)
        }
        // 確認表示を開いたまま放置されたPlanは候補が
        // 失効しているため捨てて取り直す
        var plan = (plan?.videoID == video.id) ? plan : nil
        if let currentPlan = plan, currentPlan.isStale {
            plan = nil
        }
        if let plan {
            // 空き容量は確認時点の値でなく今の値で見る
            let free = freeBytes()
            if let required = plan.requiredBytes, let free,
               required > free {
                lastError = L("空き容量が不足しているため保存できません。")
                return
            }
            if !plan.hasEnoughSpace {
                lastError = L("空き容量が不足しているため保存できません。")
                return
            }
        }
        let preferHigh = Settings.downloadQuality == "high"
        let fileName = "\(video.id).mp4"
        let destination = directory.appendingPathComponent(fileName)
        var lastStatus: Int? = nil
        var saved = false

        // プログレッシブ候補を順に試す。以前は1本目（WEB Cookie候補）が
        // 403だと即失敗していた。確認表示で取得済みの候補があれば使う。
        let candidates: [InnerTube.StreamCandidate]
        var botStopped = plan?.botStopped ?? false
        if let plan {
            candidates = plan.candidates
        } else {
            let fetched = await InnerTube.progressiveCandidates(
                videoID: video.id, preferHigh: preferHigh,
                interactive: true)
            candidates = fetched.candidates
            botStopped = fetched.botStopped
        }
        for candidate in candidates {
            guard isCurrent() else { return }
            let result = await fetchFile(
                candidate, to: destination,
                expectedDuration: video.durationSeconds.map {
                    Double($0)
                },
                isCurrent: isCurrent)
            if let status = result.status { lastStatus = status }
            // 部分取得・エラーページを掴んでいないか、
            // 映像として読めるか確かめてから成功とする
            if result.ok,
               await Self.isPlayableVideoFile(destination) {
                saved = true
                break
            }
            if result.ok {
                try? FileManager.default.removeItem(at: destination)
            }
        }

        // 全滅したらVISIONOSの映像+音声を別々に取って合成する。
        // bot判定で止めた場合は追加のplayerリクエストを出さない
        var adaptive = plan?.adaptive
        if !saved, adaptive == nil, !botStopped, isCurrent() {
            adaptive = await InnerTube.adaptiveDownloadCandidate(
                videoID: video.id, preferHigh: preferHigh)
        }
        // 合成は一時ファイル＋出力で最終容量の約2倍要る
        if !saved, let adaptive,
           let estimated = adaptive.estimatedBytes,
           let free = freeBytes(), estimated * 2 > free {
            lastError = L("空き容量が不足しているため保存できません。")
            return
        }
        if !saved, let adaptive, isCurrent() {
            let videoTemp = directory.appendingPathComponent(
                "\(video.id).video.mp4")
            let audioTemp = directory.appendingPathComponent(
                "\(video.id).audio.m4a")
            defer {
                try? FileManager.default.removeItem(at: videoTemp)
                try? FileManager.default.removeItem(at: audioTemp)
            }
            let duration = video.durationSeconds.map { Double($0) }
            let videoResult = await fetchFile(
                adaptive.video, to: videoTemp,
                expectedDuration: duration, isCurrent: isCurrent)
            if let status = videoResult.status { lastStatus = status }
            if videoResult.ok, isCurrent() {
                let audioResult = await fetchFile(
                    adaptive.audio, to: audioTemp,
                    expectedDuration: duration,
                    isCurrent: isCurrent)
                if let status = audioResult.status { lastStatus = status }
                if audioResult.ok, isCurrent() {
                    saved = await mux(videoURL: videoTemp,
                                      audioURL: audioTemp,
                                      destination: destination)
                    if saved,
                       !(await Self.isPlayableVideoFile(
                           destination)) {
                        try? FileManager.default
                            .removeItem(at: destination)
                        saved = false
                    }
                }
            }
        }

        guard saved else {
            if let lastStatus {
                lastError = Lf("ダウンロードに失敗しました (HTTP %@)。", "\(lastStatus)")
            } else if botStopped {
                lastError = L("bot判定のため、他の候補は試していません。")
            } else if candidates.isEmpty {
                lastError = L("ダウンロード可能な形式が見つかりませんでした。")
            } else {
                lastError = L("ダウンロードに失敗しました。")
            }
            return
        }
        // 取得中に削除・全削除されていたら復活させない
        guard isCurrent() else {
            try? FileManager.default.removeItem(at: destination)
            return
        }
        items.removeAll { $0.id == video.id }
        items.insert(Item(id: video.id, title: video.title,
                          channelTitle: video.channelTitle,
                          thumbnailURL: video.thumbnailURL,
                          fileName: fileName, savedAt: Date()), at: 0)
        persist()
    }

    /// 候補URLをファイルへ取得する。googlevideoはRange無しの
    /// 全体取得やPO Token無しで403になることがあるため、
    /// 再生経路と同じUA・pot=付与＋Rangeで取る。
    /// 開いた範囲（bytes=0-）は長尺で403／部分応答に
    /// なり得るため、時間換算で約25秒分ずつ区切って取り、
    /// Content-Rangeの全体長と実長が一致した場合だけ
    /// 成功とする（部分取得を保存成功として登録しない）。
    private func fetchFile(
        _ candidate: InnerTube.StreamCandidate,
        to destination: URL,
        expectedDuration: Double?,
        isCurrent: () -> Bool) async -> (ok: Bool, status: Int?) {
        let url = StreamProxyLoader.appendingPoToken(
            candidate.url, token: candidate.gvsPoToken)
        // 区切り幅。全体長と長さが分かれば約25秒分、
        // 分からなければ4MBから始めて403で半減する
        var chunkBytes: Int64 = 4 * 1024 * 1024
        if let estimated = candidate.estimatedBytes,
           let expectedDuration, expectedDuration > 0 {
            let perSecond = Double(estimated) / expectedDuration
            chunkBytes = min(8 * 1024 * 1024,
                             max(256 * 1024,
                                 Int64(perSecond * 25)))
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
            forWritingTo: partialURL) else { return (false, nil) }
        defer { try? handle.close() }

        var offset: Int64 = 0
        var totalBytes: Int64? = nil
        var lastStatus: Int? = nil
        while totalBytes == nil || offset < (totalBytes ?? 0) {
            guard isCurrent() else { return (false, lastStatus) }
            // 推定容量不明でも空きが尽きる前に止める
            if let free = freeBytes(),
               free < chunkBytes + 10 * 1024 * 1024 {
                return (false, lastStatus)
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
                return (false, lastStatus)
            }
            let http = response as? HTTPURLResponse
            let status = http?.statusCode
            lastStatus = status
            if status == 403, chunkBytes > 256 * 1024 {
                // 区切りが大きすぎて403の場合は半減して
                // 同じ位置から取り直す
                chunkBytes = max(256 * 1024, chunkBytes / 2)
                continue
            }
            guard let status, status < 400 else {
                return (false, status)
            }
            if status == 200 {
                // Rangeが無視された。全体を1回で受け取れた
                // 場合だけ成功とし、途中からの200は失敗
                guard offset == 0 else { return (false, status) }
                let declared = http?.expectedContentLength ?? -1
                guard declared > 0,
                      Int64(data.count) == declared else {
                    return (false, status)
                }
                totalBytes = declared
                do { try handle.write(contentsOf: data) }
                catch { return (false, status) }
                offset = declared
                break
            }
            guard status == 206,
                  let range = Self.parseContentRange(
                      http?.value(forHTTPHeaderField:
                                      "Content-Range")),
                  range.start == offset,
                  range.end >= range.start,
                  Int64(data.count) == range.end - range.start + 1
            else { return (false, status) }
            if let knownTotal = totalBytes,
               let rangeTotal = range.total,
               knownTotal != rangeTotal {
                return (false, status)
            }
            if totalBytes == nil {
                totalBytes = range.total
            }
            // 全体長が分からない応答では完全性を
            // 確認できないため成功にしない
            guard totalBytes != nil else {
                return (false, status)
            }
            do { try handle.write(contentsOf: data) }
            catch { return (false, status) }
            offset = range.end + 1
        }
        guard let totalBytes, offset == totalBytes, totalBytes > 0
        else { return (false, lastStatus) }
        // 期待サイズが分かっている場合は大きく外れた
        // 取得を成功にしない（contentLength由来は正確、
        // ビットレート概算でも通常は数%以内）
        if let estimated = candidate.estimatedBytes,
           estimated > 0,
           abs(totalBytes - estimated) > max(1024 * 1024,
                                             estimated / 10) {
            return (false, lastStatus)
        }
        do {
            try handle.synchronize()
            try handle.close()
        } catch { return (false, lastStatus) }
        let size = (try? FileManager.default
            .attributesOfItem(atPath: partialURL.path)[.size]
            as? Int) ?? 0
        guard Int64(size) == totalBytes, isCurrent() else {
            return (false, lastStatus)
        }
        do {
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: partialURL,
                                             to: destination)
        } catch { return (false, lastStatus) }
        return (true, lastStatus)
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

    /// 保存したファイルが映像として読めるか
    private static func isPlayableVideoFile(_ url: URL) async -> Bool {
        let asset = AVURLAsset(url: url)
        let tracks = (try? await asset
            .loadTracks(withMediaType: .video)) ?? []
        let duration = (try? await asset.load(.duration))?.seconds ?? 0
        return !tracks.isEmpty && duration > 0
    }

    /// 映像のみ+音声のみのファイルを1本のmp4へ合成する（再エンコード無し）
    private func mux(videoURL: URL, audioURL: URL,
                     destination: URL) async -> Bool {
        let videoAsset = AVURLAsset(url: videoURL)
        let audioAsset = AVURLAsset(url: audioURL)
        guard let videoTrack = (try? await videoAsset
                .loadTracks(withMediaType: .video))?.first,
              let audioTrack = (try? await audioAsset
                .loadTracks(withMediaType: .audio))?.first,
              let videoDuration = try? await videoAsset.load(.duration),
              videoDuration.seconds > 0 else { return false }
        let composition = AVMutableComposition()
        guard let compVideo = composition.addMutableTrack(
                withMediaType: .video,
                preferredTrackID: kCMPersistentTrackID_Invalid),
              let compAudio = composition.addMutableTrack(
                withMediaType: .audio,
                preferredTrackID: kCMPersistentTrackID_Invalid)
        else { return false }
        compVideo.preferredTransform =
            (try? await videoTrack.load(.preferredTransform)) ?? .identity
        do {
            try compVideo.insertTimeRange(
                CMTimeRange(start: .zero, duration: videoDuration),
                of: videoTrack, at: .zero)
            let audioDuration = (try? await audioAsset.load(.duration))
                ?? videoDuration
            try compAudio.insertTimeRange(
                CMTimeRange(start: .zero,
                            duration: CMTimeMinimum(audioDuration,
                                                    videoDuration)),
                of: audioTrack, at: .zero)
        } catch {
            return false
        }
        guard let export = AVAssetExportSession(
            asset: composition,
            presetName: AVAssetExportPresetPassthrough) else { return false }
        try? FileManager.default.removeItem(at: destination)
        export.outputURL = destination
        export.outputFileType = .mp4
        await withCheckedContinuation { continuation in
            export.exportAsynchronously { continuation.resume() }
        }
        if export.status != .completed {
            try? FileManager.default.removeItem(at: destination)
            return false
        }
        return true
    }

    func delete(_ item: Item) {
        // 取得中の同IDタスクが完了しても復活させない
        itemGenerations[item.id, default: 0] += 1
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
        // 取得中・合成中のタスクを無効化し、完了しても
        // 記録・ファイルが復活しないようにする
        generation += 1
        var remaining: [Item] = []
        for item in items {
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
        if !remaining.isEmpty {
            lastError = L("削除できませんでした。")
        }
        persist()
        // 一時ファイル等の残骸も掃除する
        cleanupOrphanFiles()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(items) {
            UserDefaults.standard.set(data, forKey: defaultsKey)
        }
    }
}
