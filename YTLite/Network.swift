import Foundation

/// アプリ内の全URLSession取得で共有する、Cookie自動処理を
/// しないセッション。認証は手動ヘッダー（Bearer）だけで付ける。
///
/// 以前はURLSession.shared（共有Cookieストレージ付き）を
/// 使っていたため、認証応答のSet-Cookieが保存され、後の
/// ゲストリクエストへ自動送信されてゲスト活動とアカウントが
/// 結び付き得た。ここではephemeral設定を土台にCookie
/// ストレージ自体を持たせず、保存も送信も自動では行わない。
enum AppNetwork {

    /// 通常取得用（player／データ／Music／ダウンロード等）。
    /// 接続プールを全経路で共有し、事前接続もこのプールへ
    /// 効かせる（再生開始速度を落とさないため）
    static let session: URLSession = makeSession()

    /// 起動時に呼ぶ。共有セッションを最初の取得より前に生成する
    static func prepare() {
        _ = session
    }

    /// Cookie自動処理をしない設定。プロキシローダー等、
    /// デリゲートが要るセッションも同じ設定から作る
    static func configuration(
        timeoutIntervalForRequest: TimeInterval? = nil,
        httpMaximumConnectionsPerHost: Int? = nil
    ) -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        // HTTPキャッシュは従来通り共有する（画像の
        // returnCacheDataElseLoad等）。Cookieとは別物で、
        // 認証応答はCache-Controlに従って扱われる
        configuration.urlCache = URLCache.shared
        if let timeoutIntervalForRequest {
            configuration.timeoutIntervalForRequest =
                timeoutIntervalForRequest
        }
        if let httpMaximumConnectionsPerHost {
            configuration.httpMaximumConnectionsPerHost =
                httpMaximumConnectionsPerHost
        }
        return configuration
    }

    static func makeSession(
        delegate: URLSessionDelegate? = nil,
        delegateQueue: OperationQueue? = nil,
        timeoutIntervalForRequest: TimeInterval? = nil,
        httpMaximumConnectionsPerHost: Int? = nil
    ) -> URLSession {
        URLSession(
            configuration: configuration(
                timeoutIntervalForRequest:
                    timeoutIntervalForRequest,
                httpMaximumConnectionsPerHost:
                    httpMaximumConnectionsPerHost),
            delegate: delegate,
            delegateQueue: delegateQueue)
    }

    /// Cookie自動処理をしないリクエストを作る。
    /// セッション側の設定と二重に対策する
    static func request(url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpShouldHandleCookies = false
        return request
    }

    // MARK: - ヘッダーだけ見るprobe（共有セッション）

    /// 応答ヘッダーで即キャンセルしてステータスだけ返す
    /// probe用。以前はprobeのたびに新規セッションを作って
    /// いたため、同じホストへの接続（TLS含む）を再利用
    /// できなかった。ここではデリゲート付きセッションを
    /// 1つだけ共有し、タスクIDで継続を振り分ける。
    /// Range無視の200でも本文を落とさない性質は従来通り。
    /// 判定不能（通信エラー／キャンセル）はnil。
    /// InnerTubeのAAC末尾probeもここを使う。
    static func probeStatus(request: URLRequest) async -> Int? {
        await HeaderProbe.shared.run(request: request)
    }

    private final class HeaderProbe:
        NSObject, URLSessionDataDelegate {
        static let shared = HeaderProbe()

        private let lock = NSLock()
        private var continuations:
            [Int: CheckedContinuation<Int?, Never>] = [:]
        // static letの初期化はスレッドセーフ。lazy varだと
        // 同時probeの初回に競合し得るため使わない
        private static let sharedSession: URLSession =
            AppNetwork.makeSession(
                delegate: HeaderProbe.shared,
                delegateQueue: nil)

        func run(request: URLRequest) async -> Int? {
            // キャンセル時に止めるタスク。継続の登録と
            // 競合しないようロックで受け渡す
            final class TaskBox {
                var task: URLSessionDataTask?
                var cancelled = false
            }
            let box = TaskBox()
            return await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    let task = Self.sharedSession.dataTask(
                        with: request)
                    self.lock.lock()
                    self.continuations[task.taskIdentifier] =
                        continuation
                    box.task = task
                    let cancelled = box.cancelled
                    self.lock.unlock()
                    if cancelled {
                        task.cancel()
                    } else {
                        task.resume()
                    }
                }
            } onCancel: {
                self.lock.lock()
                box.cancelled = true
                let task = box.task
                self.lock.unlock()
                task?.cancel()
            }
        }

        private func finish(taskID: Int, status: Int?) {
            lock.lock()
            let continuation = continuations
                .removeValue(forKey: taskID)
            lock.unlock()
            continuation?.resume(returning: status)
        }

        func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler:
                @escaping (URLSession.ResponseDisposition)
                -> Void) {
            let status = (response as? HTTPURLResponse)?
                .statusCode
            completionHandler(.cancel)
            finish(taskID: dataTask.taskIdentifier,
                   status: status)
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            didCompleteWithError error: Error?) {
            // ヘッダーで完了済みなら継続は無く何もしない。
            // セッションは共有のためinvalidateしない
            finish(taskID: task.taskIdentifier, status: nil)
        }
    }

}

/// googlevideoファイル取得の共通Fetcher（ダウンロード／
/// Musicキャッシュ）。Range区切り・403半減・
/// 厳密検証を1箇所に寄せる。再生用StreamProxyLoaderは
/// AVPlayerのランダムアクセス／HLS書き換え用で別物。
///
/// 監査51対応:
/// - 再開: 部分ファイルを決定的な名前で残し、次回取得
///   （候補切替・再解決・アプリ再起動後）で同一形式と
///   確認できた場合だけ続きから取る
/// - チャンク再試行: 一時的な通信エラー／5xxは同じ
///   Rangeで最大3回まで試す（403半減・4xxは従来通り）
/// - メモリ: チャンクは最大8MB区切りだが、本文は
///   downloadタスクでファイルへ落とし、256KB単位で
///   追記コピーするため、Range無視200の全量でも
///   メモリに載らない
/// - キャンセル: チャンク取得中もisCurrent／タスク
///   キャンセルを監視し、無効化されたら取得中チャンク
///   も止める（部分ファイルは再開用に残す）
enum GoogleVideoFetcher {
    struct Result {
        var ok: Bool
        var status: Int?
        var detail: String
        var candidate: InnerTube.StreamCandidate
    }

    /// 部分ファイルの同一性確認用。候補URL自体は署名・
    /// 失効時刻が変わるため保存せず、形式（itag等）と
    /// 全体長だけを残す
    private struct PartialMeta: Codable {
        var fingerprint: String
        var totalBytes: Int64?
    }

    private static let maxChunkBytes: Int64 = 8 * 1024 * 1024
    private static let maxChunkAttempts = 3

    /// 再開用部分ファイル名（Downloads／MusicCacheの
    /// 孤児掃除がこの命名を残す前提。変える場合は両方直す）
    static func partialFileName(for destination: URL) -> String {
        ".\(destination.lastPathComponent).partial"
    }

    static func partialMetaFileName(
        for destination: URL) -> String {
        partialFileName(for: destination) + ".json"
    }

    /// 候補の形式同一性。itag／idが取れない候補は
    /// 同一性を保証できないため再開しない（nil）
    private static func fingerprint(
        _ candidate: InnerTube.StreamCandidate) -> String? {
        let items = URLComponents(
            url: candidate.url,
            resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? {
            items.first { $0.name == name }?.value
        }
        guard let itag = value("itag") ?? value("id") else {
            return nil
        }
        let length = candidate.contentLength
            .map(String.init) ?? "-"
        return "itag=\(itag) clen=\(length)"
    }

    /// candidateをdestinationへ取得する。
    /// - fallbackChunk: 全体長不明時の区切り初期値
    /// - maxBytes: 超えたら諦める上限（Musicキャッシュ）
    /// - freeBytes: 空き容量（ダウンロード。不足で中断）
    static func fetch(
        _ candidate: InnerTube.StreamCandidate,
        to destination: URL,
        expectedDuration: Double?,
        fallbackChunk: Int64,
        maxBytes: Int64? = nil,
        freeBytes: (() -> Int64?)? = nil,
        isCurrent: @escaping () -> Bool) async -> Result {
        let url = candidate.url
        var chunkHalvings = 0
        var chunkRetries = 0
        var chunkBytes = min(maxChunkBytes,
                             max(256 * 1024, fallbackChunk))
        let knownBytes = candidate.contentLength
            ?? candidate.estimatedBytes
        if let knownBytes, let expectedDuration,
           expectedDuration > 0 {
            let perSecond = Double(knownBytes) / expectedDuration
            chunkBytes = min(maxChunkBytes,
                             max(256 * 1024,
                                 Int64(perSecond * 25)))
        }
        let directory = destination.deletingLastPathComponent()
        let partialURL = directory.appendingPathComponent(
            partialFileName(for: destination))
        let metaURL = directory.appendingPathComponent(
            partialMetaFileName(for: destination))
        let fingerprintValue = fingerprint(candidate)

        var offset: Int64 = 0
        var totalBytes: Int64? = nil
        var resumedFrom: Int64 = 0
        var lastStatus: Int? = nil
        func detail(_ reason: String) -> String {
            "reason=\(reason) offset=\(offset)"
                + " total=\(totalBytes.map(String.init) ?? "unknown")"
                + " chunk=\(chunkBytes)"
                + " chunk半減=\(chunkHalvings)回"
                + " chunk再試行=\(chunkRetries)回"
                + " 再開=\(resumedFrom)"
        }
        func fail(_ reason: String, _ status: Int?) -> Result {
            Result(ok: false, status: status,
                   detail: detail(reason), candidate: candidate)
        }
        func discardPartial() {
            try? FileManager.default.removeItem(at: partialURL)
            try? FileManager.default.removeItem(at: metaURL)
        }
        func writeMeta() {
            guard let fingerprintValue else { return }
            let meta = PartialMeta(fingerprint: fingerprintValue,
                                   totalBytes: totalBytes)
            if let data = try? JSONEncoder().encode(meta) {
                try? data.write(to: metaURL, options: .atomic)
            }
        }

        // 再開判定: 同一形式・全体長が矛盾せず、部分
        // サイズが全体長以下なら続きから取る。それ以外は
        // 捨てて最初から（混ざった形式を成功にしない）
        var resume = false
        if let fingerprintValue,
           let metaData = try? Data(contentsOf: metaURL),
           let meta = try? JSONDecoder()
               .decode(PartialMeta.self, from: metaData),
           meta.fingerprint == fingerprintValue {
            let size = (try? FileManager.default
                .attributesOfItem(atPath: partialURL.path)[.size]
                as? Int) ?? 0
            let metaTotal = meta.totalBytes
            let lengthOK = candidate.contentLength == nil
                || metaTotal == nil
                || candidate.contentLength == metaTotal
            if size > 0, lengthOK,
               metaTotal == nil || Int64(size) <= (metaTotal ?? 0) {
                resume = true
                offset = Int64(size)
                resumedFrom = offset
                totalBytes = metaTotal
                    ?? candidate.contentLength
            }
        }
        if !resume {
            discardPartial()
            offset = 0
            totalBytes = nil
            FileManager.default.createFile(
                atPath: partialURL.path, contents: nil)
            writeMeta()
        }
        guard let handle = try? FileHandle(
            forUpdating: partialURL) else {
            return fail("write-file-handle", nil)
        }
        defer { try? handle.close() }
        do {
            try handle.seek(toOffset: UInt64(offset))
        } catch {
            return fail("write-seek-failed", nil)
        }

        /// 検証済み一時ファイルを部分ファイルへ追記する。
        /// メモリ上限はコピー単位（256KB）
        func appendFile(_ source: URL,
                        expectedBytes: Int64) -> Bool {
            guard let reader = try? FileHandle(
                forReadingFrom: source) else { return false }
            defer { try? reader.close() }
            var copied: Int64 = 0
            do {
                while let block = try reader
                    .read(upToCount: 256 * 1024),
                      !block.isEmpty {
                    try handle.write(contentsOf: block)
                    copied += Int64(block.count)
                    if copied > expectedBytes { return false }
                }
            } catch {
                return false
            }
            return copied == expectedBytes
        }

        while totalBytes == nil || offset < (totalBytes ?? 0) {
            guard isCurrent(), !Task.isCancelled else {
                return fail("superseded-or-excluded", lastStatus)
            }
            if let maxBytes, offset > maxBytes {
                return fail("over-limit limit=\(maxBytes)",
                            lastStatus)
            }
            let remaining = totalBytes.map { $0 - offset }
            let needed = remaining.map {
                min(chunkBytes, $0)
            } ?? chunkBytes
            if let free = freeBytes?(),
               free < needed + 10 * 1024 * 1024 {
                return fail("空き容量不足 free=\(free)",
                            lastStatus)
            }
            let end = totalBytes.map {
                min(offset + chunkBytes, $0) - 1
            } ?? (offset + chunkBytes - 1)
            var request = AppNetwork.request(url: url)
            request.setValue(candidate.userAgent,
                             forHTTPHeaderField: "User-Agent")
            request.setValue("bytes=\(offset)-\(end)",
                             forHTTPHeaderField: "Range")

            // 同じRangeの再試行。検証（Range一致等）は
            // 再試行でも毎回行い、緩めない
            var attempt = 0
            var chunkDone = false
            while !chunkDone {
                attempt += 1
                let outcome = await downloadChunk(
                    request: request, isCurrent: isCurrent)
                switch outcome {
                case .superseded:
                    return fail("superseded-or-excluded",
                                lastStatus)
                case .failed(let code, let retryable):
                    if Task.isCancelled || !isCurrent() {
                        return fail("superseded-or-excluded",
                                    lastStatus)
                    }
                    if retryable,
                       attempt < maxChunkAttempts {
                        chunkRetries += 1
                        let backoff = attempt == 1
                            ? 0.8 : 1.6
                        do {
                            try await Task.sleep(
                                nanoseconds:
                                    UInt64(backoff
                                           * 1_000_000_000))
                        } catch {
                            return fail(
                                "superseded-or-excluded",
                                lastStatus)
                        }
                        continue
                    }
                    return fail("network \(code)", lastStatus)
                case .downloaded(let tempURL, let response):
                    do {
                        defer {
                            try? FileManager.default
                                .removeItem(at: tempURL)
                        }
                        let http = response as? HTTPURLResponse
                        let status = http?.statusCode
                        lastStatus = status
                        let fileSize = Int64(
                            (try? FileManager.default
                                .attributesOfItem(
                                    atPath: tempURL.path)[.size]
                                as? Int) ?? 0)
                        if status == 403,
                           chunkBytes > 256 * 1024 {
                            chunkBytes = max(256 * 1024,
                                             chunkBytes / 2)
                            chunkHalvings += 1
                            chunkDone = true
                            continue
                        }
                        if let status,
                           [500, 502, 503, 504].contains(status),
                           attempt < maxChunkAttempts {
                            chunkRetries += 1
                            let backoff = attempt == 1
                                ? 0.8 : 1.6
                            do {
                                try await Task.sleep(
                                    nanoseconds:
                                        UInt64(backoff
                                               * 1_000_000_000))
                            } catch {
                                return fail(
                                    "superseded-or-excluded",
                                    lastStatus)
                            }
                            continue
                        }
                        guard let status, status < 400 else {
                            return fail("http", status)
                        }
                        if status == 200 {
                            // Range無視で全量が来た場合。従来は
                            // offset>0で失敗していたが、全量の
                            // 長さが宣言・既知全体長と一致する
                            // 場合だけ部分を置き換えて完了する
                            let declared =
                                http?.expectedContentLength ?? -1
                            guard declared > 0,
                                  fileSize == declared else {
                                return fail(
                                    "range-ignored-200-length-mismatch"
                                        + " declared=\(declared)"
                                        + " data=\(fileSize)",
                                    status)
                            }
                            if let totalBytes,
                               totalBytes != declared {
                                discardPartial()
                                return fail(
                                    "range-ignored-200-total-mismatch"
                                        + " declared=\(declared)",
                                    status)
                            }
                            if let maxBytes, declared > maxBytes {
                                return fail(
                                    "over-limit declared=\(declared)",
                                    status)
                            }
                            do {
                                try handle.truncate(atOffset: 0)
                                try handle.seek(toOffset: 0)
                            } catch {
                                return fail("write-failed", status)
                            }
                            guard appendFile(
                                tempURL,
                                expectedBytes: declared) else {
                                return fail("write-failed", status)
                            }
                            totalBytes = declared
                            offset = declared
                            writeMeta()
                            chunkDone = true
                            continue
                        }
                        guard status == 206,
                              let range = parseContentRange(
                                  http?.value(
                                      forHTTPHeaderField:
                                          "Content-Range")),
                              range.start == offset,
                              range.end >= range.start,
                              fileSize
                                  == range.end - range.start + 1
                        else {
                            return fail(
                                "content-range-invalid"
                                    + " data=\(fileSize)",
                                status)
                        }
                        if let knownTotal = totalBytes,
                           let rangeTotal = range.total,
                           knownTotal != rangeTotal {
                            // 別エンコードが混ざっている可能性。
                            // 部分を捨て、次回最初から取り直す
                            discardPartial()
                            return fail(
                                "content-range-total-mismatch",
                                status)
                        }
                        if totalBytes == nil {
                            totalBytes = range.total
                            if totalBytes != nil { writeMeta() }
                        }
                        guard let knownTotal = totalBytes else {
                            return fail("total-unknown", status)
                        }
                        if let maxBytes, knownTotal > maxBytes {
                            return fail(
                                "over-limit limit=\(maxBytes)",
                                status)
                        }
                        guard appendFile(
                            tempURL,
                            expectedBytes: fileSize) else {
                            return fail("write-failed", status)
                        }
                        offset = range.end + 1
                        chunkDone = true
                    }
                }
            }
        }
        guard let totalBytes, offset == totalBytes,
              totalBytes > 0 else {
            return fail("incomplete", lastStatus)
        }
        if let estimated = candidate.estimatedBytes,
           estimated > 0,
           abs(totalBytes - estimated)
               > max(1024 * 1024, estimated / 10) {
            // 完了済み部分を残すと再開のたび同じ判定で
            // 落ち続けるため捨てる
            discardPartial()
            return fail(
                "estimated-mismatch estimated=\(estimated)",
                lastStatus)
        }
        do {
            try handle.synchronize()
            try handle.close()
        } catch {
            return fail("write-sync-failed", lastStatus)
        }
        let size = (try? FileManager.default
            .attributesOfItem(atPath: partialURL.path)[.size]
            as? Int) ?? 0
        guard Int64(size) == totalBytes else {
            discardPartial()
            return fail("write-size-mismatch fileSize=\(size)",
                        lastStatus)
        }
        guard isCurrent(), !Task.isCancelled else {
            return fail("superseded-or-excluded", lastStatus)
        }
        do {
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: partialURL,
                                             to: destination)
            try? FileManager.default.removeItem(at: metaURL)
        } catch {
            return fail("write-move-failed", lastStatus)
        }
        return Result(ok: true, status: lastStatus,
                      detail: detail("ok"), candidate: candidate)
    }

    private enum ChunkOutcome {
        case downloaded(URL, URLResponse)
        case failed(code: String, retryable: Bool)
        case superseded
    }

    /// 1チャンクをファイルへ取得する。取得中に無効化
    /// （削除・除外・キャンセル）されたら、チャンク完了を
    /// 待たずに止める。共有セッションを使うため接続は
    /// チャンク間・他経路と再利用される
    private static func downloadChunk(
        request: URLRequest,
        isCurrent: @escaping () -> Bool) async -> ChunkOutcome {
        await withTaskGroup(of: ChunkOutcome.self) { group in
            group.addTask {
                do {
                    let (tempURL, response) =
                        try await AppNetwork.session
                            .download(for: request)
                    return .downloaded(tempURL, response)
                } catch {
                    if error is CancellationError
                        || (error as? URLError)?.code
                            == .cancelled {
                        return .superseded
                    }
                    if let urlError = error as? URLError {
                        let retryable: Bool
                        switch urlError.code {
                        case .timedOut,
                             .networkConnectionLost,
                             .cannotConnectToHost,
                             .cannotFindHost,
                             .dnsLookupFailed,
                             .notConnectedToInternet,
                             .secureConnectionFailed,
                             .resourceUnavailable:
                            retryable = true
                        default:
                            retryable = false
                        }
                        return .failed(
                            code: "urlError="
                                + "\(urlError.code.rawValue)",
                            retryable: retryable)
                    }
                    let nsError = error as NSError
                    return .failed(
                        code: "error=\(nsError.domain)"
                            + ":\(nsError.code)",
                        retryable: false)
                }
            }
            group.addTask {
                while !Task.isCancelled {
                    if !isCurrent() { return .superseded }
                    do {
                        try await Task.sleep(
                            nanoseconds: 250_000_000)
                    } catch {
                        return .superseded
                    }
                }
                return .superseded
            }
            let first = await group.next() ?? .superseded
            group.cancelAll()
            // 残りの子タスク（監視側／取得側）の終了を
            // 待ってから戻る。取得側が先に完了していた
            // 場合の一時ファイルは呼び出し側が消す
            var drained: [ChunkOutcome] = []
            while let outcome = await group.next() {
                drained.append(outcome)
            }
            // 監視側が先に無効化を返したが取得側も同時に
            // 完了していた場合、その一時ファイルは使わず
            // 消す（部分ファイルへは追記しない）
            if case .superseded = first {
                for outcome in drained {
                    if case .downloaded(let tempURL, _) =
                        outcome {
                        try? FileManager.default
                            .removeItem(at: tempURL)
                    }
                }
            }
            return first
        }
    }

    static func parseContentRange(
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
}
