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
            Diag.record(
                Diag.download,
                "結果=候補取得不可 理由=クールダウン"
                    + " 残り約\(cooldown)分")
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
            Diag.record(
                Diag.download,
                "結果=候補なし botStopped=\(fetched.botStopped)"
                    + " 候補取得=[\(InnerTube.lastDownloadAttemptDiag)]")
            return nil
        }
        Diag.record(
            Diag.download,
            "確認表示用候補取得: 候補数=\(candidates.count)"
                + " adaptive=\(adaptive != nil)"
                + " botStopped=\(fetched.botStopped)"
                + " 候補取得=[\(InnerTube.lastDownloadAttemptDiag)]")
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
        // 取得・検証・合成の段階（診断用。タイトル・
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
        // 成功しても検証／合成で落ちた場合に、表示が
        // 「HTTP 206」になって実因が隠れる問題への対策で、
        // 検証・合成等の実因をHTTP表示より優先する
        var lastFailureMessage: String? = nil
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
            diagLines.append(
                "合成用空き容量不足 estimated=\(estimated)"
                    + " free=\(free)")
            recordDownloadDiag(result: "失敗")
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
            diagLines.append(
                "合成映像取得=\(videoResult.ok ? "成功" : "失敗")"
                    + " [\(InnerTube.downloadCandidateSummary(adaptive.video))]"
                    + " \(videoResult.detail)")
            if !videoResult.ok,
               videoResult.status == nil
                   || (videoResult.status ?? 0) < 400 {
                lastFailureMessage =
                    L("ダウンロードに失敗しました。")
            }
            if videoResult.ok, isCurrent() {
                let audioResult = await fetchFile(
                    adaptive.audio, to: audioTemp,
                    expectedDuration: duration,
                    isCurrent: isCurrent)
                if let status = audioResult.status { lastStatus = status }
                diagLines.append(
                    "合成音声取得=\(audioResult.ok ? "成功" : "失敗")"
                        + " [\(InnerTube.downloadCandidateSummary(adaptive.audio))]"
                        + " \(audioResult.detail)")
                if !audioResult.ok,
                   audioResult.status == nil
                       || (audioResult.status ?? 0) < 400 {
                    lastFailureMessage =
                        L("ダウンロードに失敗しました。")
                }
                if audioResult.ok, isCurrent() {
                    let muxResult = await mux(
                        videoURL: videoTemp,
                        audioURL: audioTemp,
                        destination: destination)
                    saved = muxResult.ok
                    diagLines.append(
                        "合成=\(muxResult.ok ? "成功" : "失敗")"
                            + " \(muxResult.detail)")
                    if !muxResult.ok {
                        lastFailureMessage =
                            L("映像と音声の合成に失敗しました。")
                    }
                    if saved {
                        let verification = await Self
                            .isPlayableVideoFile(destination)
                        diagLines.append(
                            "合成後検証="
                                + "\(verification.ok ? "成功" : "失敗")"
                                + " \(verification.detail)")
                        if !verification.ok {
                            try? FileManager.default
                                .removeItem(at: destination)
                            saved = false
                            lastFailureMessage = L(
                                "ダウンロードしたファイルを再生できませんでした（検証失敗）。")
                        }
                    }
                }
            }
        }

        guard saved else {
            // 実因（検証・合成・非HTTP取得失敗）を優先し、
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
                    + " adaptive=\(adaptive != nil)")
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
        isCurrent: () -> Bool)
        async -> (ok: Bool, status: Int?, detail: String) {
        var candidate = candidate
        // 候補にpotが付いていない場合は取得前に発行完了を
        // 待つ（Musicキャッシュと同じ共通経路）。pot無しでは
        // 先頭約60秒分を超える範囲取得が403になる。
        // pot初期状態と発行待ち結果は診断へ残す
        var potWaitDetail: String
        if candidate.gvsPoToken != nil {
            potWaitDetail = "pot初期=有り"
        } else if !Settings.poTokenEnabled {
            potWaitDetail = "pot初期=無し（設定OFF）"
        } else if !isCurrent() {
            potWaitDetail = "pot初期=無し（中断のため発行せず）"
        } else if let token = await InnerTube.gvsPoToken(
                      context: candidate.gvsPoTokenContext,
                      timeoutSeconds: 15, waiting: true) {
            candidate.gvsPoToken = token
            potWaitDetail = "pot初期=無し→発行待ち成功"
        } else {
            potWaitDetail = "pot初期=無し→発行待ち失敗"
                + "（pot無しで取得）"
        }
        var url = StreamProxyLoader.appendingPoToken(
            candidate.url, token: candidate.gvsPoToken)
        var freshRetried = false
        var freshDetail = "発行し直し=なし"
        var chunkHalvings = 0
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
            forWritingTo: partialURL) else {
            return (false, nil,
                    "理由=一時ファイルを開けない offset=0"
                        + " total=不明"
                        + " pot=\(candidate.gvsPoToken != nil)"
                        + " potContext=\(candidate.gvsPoTokenContext)"
                        + " \(potWaitDetail) \(freshDetail)")
        }
        defer { try? handle.close() }

        var offset: Int64 = 0
        var totalBytes: Int64? = nil
        var lastStatus: Int? = nil
        // 失敗・成功とも offset/total・pot有無と文脈・
        // 発行し直し成否を診断へ残す（URL・トークン値は
        // 含めない）
        func detailText(reason: String) -> String {
            "理由=\(reason) offset=\(offset)"
                + " total=\(totalBytes.map { "\($0)" } ?? "不明")"
                + " pot=\(candidate.gvsPoToken != nil)"
                + " potContext=\(candidate.gvsPoTokenContext)"
                + " \(potWaitDetail) \(freshDetail)"
                + " chunk=\(chunkBytes)"
                + " chunk半減=\(chunkHalvings)回"
        }
        func fail(reason: String, status: Int?)
            -> (ok: Bool, status: Int?, detail: String) {
            (false, status, detailText(reason: reason))
        }
        while totalBytes == nil || offset < (totalBytes ?? 0) {
            guard isCurrent() else {
                return fail(reason: "中断（削除等）",
                            status: lastStatus)
            }
            // 推定容量不明でも空きが尽きる前に止める
            if let free = freeBytes(),
               free < chunkBytes + 10 * 1024 * 1024 {
                return fail(
                    reason: "空き容量不足 free=\(free)",
                    status: lastStatus)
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
                return fail(
                    reason: "通信エラー "
                        + error.localizedDescription,
                    status: lastStatus)
            }
            let http = response as? HTTPURLResponse
            let status = http?.statusCode
            lastStatus = status
            if status == 403, chunkBytes > 256 * 1024 {
                // 区切りが大きすぎて403の場合は半減して
                // 同じ位置から取り直す
                chunkBytes = max(256 * 1024, chunkBytes / 2)
                chunkHalvings += 1
                continue
            }
            if status == 403, !freshRetried, isCurrent() {
                // 区切り下限でも403なら、古いpotが弾かれて
                // いる可能性がある。キャッシュを捨てて発行
                // し直し、違うトークンが取れた場合だけ
                // 最初から1回取り直す（Musicキャッシュと
                // 同じ受け皿）
                freshRetried = true
                if let token = await InnerTube.gvsPoToken(
                    context: candidate.gvsPoTokenContext,
                    timeoutSeconds: 30, fresh: true) {
                    if token != candidate.gvsPoToken {
                        freshDetail =
                            "発行し直し=成功（別トークンで再取得）"
                        candidate.gvsPoToken = token
                        url = StreamProxyLoader.appendingPoToken(
                            candidate.url, token: token)
                        offset = 0
                        totalBytes = nil
                        do {
                            try handle.truncate(atOffset: 0)
                            try handle.seek(toOffset: 0)
                        } catch {
                            return fail(
                                reason: "一時ファイル巻き戻し失敗 "
                                    + error.localizedDescription,
                                status: status)
                        }
                        continue
                    }
                    freshDetail =
                        "発行し直し=同じトークンのため再取得せず"
                } else {
                    freshDetail = "発行し直し=失敗（トークン無し）"
                }
            }
            guard let status, status < 400 else {
                return fail(
                    reason: status.map { "HTTPエラー \($0)" }
                        ?? "HTTPステータス不明",
                    status: status)
            }
            if status == 200 {
                // Rangeが無視された。全体を1回で受け取れた
                // 場合だけ成功とし、途中からの200は失敗
                guard offset == 0 else {
                    return fail(
                        reason: "Range無視の200（途中から）",
                        status: status)
                }
                let declared = http?.expectedContentLength ?? -1
                guard declared > 0,
                      Int64(data.count) == declared else {
                    return fail(
                        reason: "200全体取得の長さ不一致"
                            + " declared=\(declared)"
                            + " data=\(data.count)",
                        status: status)
                }
                totalBytes = declared
                do { try handle.write(contentsOf: data) }
                catch {
                    return fail(
                        reason: "書き込み失敗 "
                            + error.localizedDescription,
                        status: status)
                }
                offset = declared
                break
            }
            let range = Self.parseContentRange(
                http?.value(forHTTPHeaderField: "Content-Range"))
            guard status == 206,
                  let range,
                  range.start == offset,
                  range.end >= range.start,
                  Int64(data.count) == range.end - range.start + 1
            else {
                let rangeText = range.map {
                    "\($0.start)-\($0.end)/"
                        + ($0.total.map { "\($0)" } ?? "*")
                } ?? "無し/不正"
                return fail(
                    reason: "206検証失敗 status=\(status)"
                        + " contentRange=\(rangeText)"
                        + " data=\(data.count)",
                    status: status)
            }
            if let knownTotal = totalBytes,
               let rangeTotal = range.total,
               knownTotal != rangeTotal {
                return fail(
                    reason: "Content-Range全体長が途中で変化"
                        + " known=\(knownTotal)"
                        + " rangeTotal=\(rangeTotal)",
                    status: status)
            }
            if totalBytes == nil {
                totalBytes = range.total
            }
            // 全体長が分からない応答では完全性を
            // 確認できないため成功にしない
            guard totalBytes != nil else {
                return fail(
                    reason: "全体長不明"
                        + "（Content-Rangeにtotal無し）",
                    status: status)
            }
            do { try handle.write(contentsOf: data) }
            catch {
                return fail(
                    reason: "書き込み失敗 "
                        + error.localizedDescription,
                    status: status)
            }
            offset = range.end + 1
        }
        guard let totalBytes, offset == totalBytes, totalBytes > 0
        else {
            return fail(reason: "取得完了検証失敗",
                        status: lastStatus)
        }
        // 期待サイズが分かっている場合は大きく外れた
        // 取得を成功にしない（contentLength由来は正確、
        // ビットレート概算でも通常は数%以内）
        if let estimated = candidate.estimatedBytes,
           estimated > 0,
           abs(totalBytes - estimated) > max(1024 * 1024,
                                             estimated / 10) {
            return fail(
                reason: "推定サイズと大きく不一致"
                    + " estimated=\(estimated)",
                status: lastStatus)
        }
        do {
            try handle.synchronize()
            try handle.close()
        } catch {
            return fail(
                reason: "ファイル確定失敗 "
                    + error.localizedDescription,
                status: lastStatus)
        }
        let size = (try? FileManager.default
            .attributesOfItem(atPath: partialURL.path)[.size]
            as? Int) ?? 0
        guard Int64(size) == totalBytes else {
            return fail(
                reason: "ファイルサイズ不一致 size=\(size)",
                status: lastStatus)
        }
        guard isCurrent() else {
            return fail(reason: "中断（削除等）",
                        status: lastStatus)
        }
        do {
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: partialURL,
                                             to: destination)
        } catch {
            return fail(
                reason: "ファイル移動失敗 "
                    + error.localizedDescription,
                status: lastStatus)
        }
        return (true, lastStatus,
                detailText(reason: "取得成功"))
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

    /// 映像のみ+音声のみのファイルを1本のmp4へ合成する
    /// （再エンコード無し）。失敗理由も診断用に返す
    private func mux(videoURL: URL, audioURL: URL,
                     destination: URL) async
        -> (ok: Bool, detail: String) {
        let videoAsset = AVURLAsset(url: videoURL)
        let audioAsset = AVURLAsset(url: audioURL)
        let videoTrack: AVAssetTrack
        do {
            guard let track = (try await videoAsset
                    .loadTracks(withMediaType: .video)).first
            else {
                return (false, "映像トラック無し")
            }
            videoTrack = track
        } catch {
            return (false,
                    "映像トラック読み込みエラー: "
                        + error.localizedDescription)
        }
        let audioTrack: AVAssetTrack
        do {
            guard let track = (try await audioAsset
                    .loadTracks(withMediaType: .audio)).first
            else {
                return (false, "音声トラック無し")
            }
            audioTrack = track
        } catch {
            return (false,
                    "音声トラック読み込みエラー: "
                        + error.localizedDescription)
        }
        let videoDuration: CMTime
        do {
            videoDuration = try await videoAsset.load(.duration)
        } catch {
            return (false,
                    "映像の長さ読み込みエラー: "
                        + error.localizedDescription)
        }
        guard videoDuration.seconds > 0 else {
            return (false,
                    "映像の長さ不正 "
                        + "\(videoDuration.seconds)秒")
        }
        let composition = AVMutableComposition()
        guard let compVideo = composition.addMutableTrack(
                withMediaType: .video,
                preferredTrackID: kCMPersistentTrackID_Invalid),
              let compAudio = composition.addMutableTrack(
                withMediaType: .audio,
                preferredTrackID: kCMPersistentTrackID_Invalid)
        else { return (false, "合成トラック追加失敗") }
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
            return (false,
                    "トラック挿入失敗: "
                        + error.localizedDescription)
        }
        guard let export = AVAssetExportSession(
            asset: composition,
            presetName: AVAssetExportPresetPassthrough)
        else { return (false, "エクスポート作成失敗") }
        try? FileManager.default.removeItem(at: destination)
        export.outputURL = destination
        export.outputFileType = .mp4
        await withCheckedContinuation { continuation in
            export.exportAsynchronously { continuation.resume() }
        }
        if export.status != .completed {
            try? FileManager.default.removeItem(at: destination)
            return (false,
                    "エクスポート失敗 status="
                        + "\(export.status.rawValue)"
                        + (export.error.map {
                            " " + $0.localizedDescription
                          } ?? ""))
        }
        return (true, "エクスポート完了")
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
