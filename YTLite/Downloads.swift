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

        var hasEnoughSpace: Bool {
            guard let estimatedBytes, let freeBytes else { return true }
            return estimatedBytes <= freeBytes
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
            }
            return lines.joined(separator: "\n")
        }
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
        let plan = (plan?.videoID == video.id) ? plan : nil
        if let plan, !plan.hasEnoughSpace {
            lastError = L("空き容量が不足しているため保存できません。")
            return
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
            let result = await fetchFile(candidate, to: destination)
            if result.ok { saved = true; break }
            if let status = result.status { lastStatus = status }
        }

        // 全滅したらVISIONOSの映像+音声を別々に取って合成する。
        // bot判定で止めた場合は追加のplayerリクエストを出さない
        var adaptive = plan?.adaptive
        if !saved, adaptive == nil, !botStopped {
            adaptive = await InnerTube.adaptiveDownloadCandidate(
                videoID: video.id, preferHigh: preferHigh)
        }
        if !saved, let adaptive {
            let videoTemp = directory.appendingPathComponent(
                "\(video.id).video.mp4")
            let audioTemp = directory.appendingPathComponent(
                "\(video.id).audio.m4a")
            defer {
                try? FileManager.default.removeItem(at: videoTemp)
                try? FileManager.default.removeItem(at: audioTemp)
            }
            let videoResult = await fetchFile(adaptive.video, to: videoTemp)
            if let status = videoResult.status { lastStatus = status }
            if videoResult.ok {
                let audioResult = await fetchFile(adaptive.audio,
                                                  to: audioTemp)
                if let status = audioResult.status { lastStatus = status }
                if audioResult.ok {
                    saved = await mux(videoURL: videoTemp,
                                      audioURL: audioTemp,
                                      destination: destination)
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
        items.insert(Item(id: video.id, title: video.title,
                          channelTitle: video.channelTitle,
                          thumbnailURL: video.thumbnailURL,
                          fileName: fileName, savedAt: Date()), at: 0)
        persist()
    }

    /// 候補URLをファイルへ取得する。googlevideoはRange無しの
    /// 全体取得やPO Token無しで403になることがあるため、
    /// 再生経路と同じUA・pot=付与＋Rangeで取る。
    private func fetchFile(_ candidate: InnerTube.StreamCandidate,
                           to destination: URL) async
        -> (ok: Bool, status: Int?) {
        let url = StreamProxyLoader.appendingPoToken(
            candidate.url, token: candidate.gvsPoToken)
        var request = AppNetwork.request(url: url)
        request.setValue(candidate.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("bytes=0-", forHTTPHeaderField: "Range")
        do {
            let (tempURL, response) = try await AppNetwork.session
                .download(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode
            if let status, status >= 400 {
                try? FileManager.default.removeItem(at: tempURL)
                return (false, status)
            }
            let size = (try? FileManager.default
                .attributesOfItem(atPath: tempURL.path)[.size] as? Int) ?? 0
            guard size > 0 else {
                try? FileManager.default.removeItem(at: tempURL)
                return (false, status)
            }
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: tempURL, to: destination)
            return (true, status)
        } catch {
            return (false, nil)
        }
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
        try? FileManager.default.removeItem(at: fileURL(for: item))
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
        for item in items {
            try? FileManager.default.removeItem(at: fileURL(for: item))
        }
        items = []
        persist()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(items) {
            UserDefaults.standard.set(data, forKey: defaultsKey)
        }
    }
}
