import Combine
import Foundation
import Network
import WidgetKit

/// 圏外（機内モード等）とオフラインモード設定の合成。
/// ヘッダーの虫眼鏡をwifi.slashへ替える表示判定用で、
/// MusicCacheStore.isOfflineと同じ合成を軽量に行う
/// （YTLite起動時にMusic側ストアを生成しないため別に持つ）
@MainActor
final class OfflineState: ObservableObject {
    static let shared = OfflineState()

    @Published private(set) var isOffline =
        Settings.offlineModeEnabled
    private var pathOffline = false
    private let pathMonitor = NWPathMonitor()

    private init() {
        // 小ウィジェットのオフライン表示用に、現在の
        // オフラインモード設定をApp Groupへ公開しておく
        MusicWidgetStore.saveOfflineMode(
            Settings.offlineModeEnabled)
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let offline = path.status == .unsatisfied
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.pathOffline = offline
                self.refresh()
            }
        }
        pathMonitor.start(queue: .main)
        // オフラインモードの切替を即反映する
        NotificationCenter.default.addObserver(
            forName: .ytOfflineModeChanged,
            object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refresh()
            }
        }
    }

    private func refresh() {
        let newValue = pathOffline
            || Settings.offlineModeEnabled
        // 小ウィジェットへオフラインモード設定を公開し、
        // 状態が変わったら表示（圏外判定の再取得含む）を
        // 更新させる
        let modeChanged = MusicWidgetStore.saveOfflineMode(
            Settings.offlineModeEnabled)
        if newValue != isOffline {
            isOffline = newValue
            WidgetCenter.shared.reloadAllTimelines()
        } else if modeChanged {
            WidgetCenter.shared.reloadAllTimelines()
        }
    }
}

/// アプリ内の全URLSession取得で共有する、Cookie自動処理を
/// しないセッション。認証は手動ヘッダー（Bearer）だけで付ける。
///
/// 以前はURLSession.shared（共有Cookieストレージ付き）を
/// 使っていたため、認証応答のSet-Cookieが保存され、後の
/// ゲストリクエストへ自動送信されてゲスト活動とアカウントが
/// 結び付き得た。ここではephemeral設定を土台にCookie
/// ストレージ自体を持たせず、保存も送信も自動では行わない。
enum AppNetwork {
    static let userAgentHeader = "User-Agent"

    /// 通常取得用（player／データ／Music／ダウンロード等）。
    /// 接続プールを全経路で共有し、事前接続もこのプールへ
    /// 効かせる（再生開始速度を落とさないため）
    static let session: URLSession = makeSession()

    /// 起動時に呼ぶ。共有セッションを最初の取得より前に生成する
    static func prepare() {
        _ = session
    }

    /// 通常取得の入口。オフラインモード中は送信せず、
    /// 圏外時と同じURLErrorを投げて既存のオフライン
    /// 対処（キャッシュ代替・警告表示）に乗せる。
    /// 直接session.dataを呼ぶ経路はここへ寄せる
    static func data(for request: URLRequest)
        async throws -> (Data, URLResponse) {
        if Settings.offlineModeEnabled {
            throw URLError(.notConnectedToInternet)
        }
        return try await session.data(for: request)
    }

    /// サイズ上限付き取得。上限を超えたら受信途中で
    /// 打ち切ってURLErrorを投げる（本文を全量メモリへ
    /// 載せてから測るのでは上限の意味が無いため、
    /// デリゲートで数えながら受ける）
    static func data(for request: URLRequest,
                     maxBytes: Int)
        async throws -> (Data, URLResponse) {
        if Settings.offlineModeEnabled {
            throw URLError(.notConnectedToInternet)
        }
        return try await CappedFetcher.shared.run(
            request: request, maxBytes: maxBytes)
    }

    private final class CappedFetcher:
        NSObject, URLSessionDataDelegate {
        static let shared = CappedFetcher()

        private struct Entry {
            var data = Data()
            var response: URLResponse?
            var maxBytes: Int
            var continuation:
                CheckedContinuation<
                    (Data, URLResponse), Error>
        }
        private let lock = NSLock()
        private var entries: [Int: Entry] = [:]
        private static let sharedSession: URLSession =
            AppNetwork.makeSession(
                delegate: CappedFetcher.shared,
                delegateQueue: nil)

        func run(request: URLRequest, maxBytes: Int)
            async throws -> (Data, URLResponse) {
            final class TaskBox {
                var task: URLSessionDataTask?
                var cancelled = false
            }
            let box = TaskBox()
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation {
                    continuation in
                    let task = Self.sharedSession.dataTask(
                        with: request)
                    self.lock.lock()
                    self.entries[task.taskIdentifier] = Entry(
                        maxBytes: maxBytes,
                        continuation: continuation)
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

        private func finish(
            taskID: Int,
            result: Result<(Data, URLResponse), Error>) {
            lock.lock()
            let entry = entries.removeValue(forKey: taskID)
            lock.unlock()
            entry?.continuation.resume(with: result)
        }

        func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler:
                @escaping (URLSession.ResponseDisposition)
                -> Void) {
            lock.lock()
            var entry = entries[dataTask.taskIdentifier]
            entry?.response = response
            if let entry {
                entries[dataTask.taskIdentifier] = entry
            }
            let overLimit = entry.map {
                response.expectedContentLength
                    > Int64($0.maxBytes)
            } ?? false
            lock.unlock()
            if overLimit {
                completionHandler(.cancel)
                finish(
                    taskID: dataTask.taskIdentifier,
                    result: .failure(
                        URLError(.dataLengthExceedsMaximum)))
            } else {
                completionHandler(.allow)
            }
        }

        func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            didReceive data: Data) {
            lock.lock()
            guard var entry =
                    entries[dataTask.taskIdentifier]
            else {
                lock.unlock()
                return
            }
            entry.data.append(data)
            let overLimit = entry.data.count > entry.maxBytes
            if overLimit {
                entries[dataTask.taskIdentifier] = nil
            } else {
                entries[dataTask.taskIdentifier] = entry
            }
            lock.unlock()
            if overLimit {
                dataTask.cancel()
                entry.continuation.resume(
                    throwing:
                        URLError(.dataLengthExceedsMaximum))
            }
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            didCompleteWithError error: Error?) {
            lock.lock()
            let entry = entries.removeValue(
                forKey: task.taskIdentifier)
            lock.unlock()
            guard let entry else { return }
            if let error {
                entry.continuation.resume(throwing: error)
            } else if let response = entry.response {
                entry.continuation.resume(
                    returning: (entry.data, response))
            } else {
                entry.continuation.resume(
                    throwing: URLError(.badServerResponse))
            }
        }
    }

    /// アプリ専用HTTPキャッシュ。URLCache.sharedを
    /// 共有すると、認証付き応答や個人向け画像が
    /// 他のURLSession利用箇所と混ざり、ストレージ
    /// 管理の消去対象も曖昧になるため、専用
    /// ディレクトリで持つ
    static let urlCache: URLCache = {
        let directory = FileManager.default.urls(
            for: .cachesDirectory, in: .userDomainMask)
            .first?.appendingPathComponent(
                "AppNetworkURLCache", isDirectory: true)
        return URLCache(
            memoryCapacity: 16 * 1024 * 1024,
            diskCapacity: 128 * 1024 * 1024,
            directory: directory)
    }()

    /// 専用HTTPキャッシュの消去（ストレージ管理用）
    static func clearURLCache() {
        urlCache.removeAllCachedResponses()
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
        // HTTPキャッシュはアプリ専用キャッシュを使う
        // （画像のreturnCacheDataElseLoad等）。
        // URLCache.sharedとは共有しない
        configuration.urlCache = urlCache
        configuration.requestCachePolicy =
            .useProtocolCachePolicy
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
        // オフラインモード中は判定不能（nil）として送らない
        if Settings.offlineModeEnabled { return nil }
        return await HeaderProbe.shared.run(request: request)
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
/// - チャンク再試行: 一時的な通信エラー／5xxは同じ
///   Rangeで最大3回まで試す（403半減・4xxは従来通り）
/// - メモリ: チャンクは最大8MB区切りだが、本文は
///   downloadタスクでファイルへ落とし、256KB単位で
///   追記コピーするため、Range無視200の全量でも
///   メモリに載らない
/// - キャンセル: チャンク取得中もisCurrent／タスク
///   キャンセルを監視し、無効化されたら取得中チャンク
///   も止める。失敗・中断時は取得途中のファイルは
///   捨て、次回は最初から取る（再開はしない）
enum GoogleVideoFetcher {
    struct Result {
        var ok: Bool
        var status: Int?
        var detail: String
        var candidate: InnerTube.StreamCandidate
    }

    private static let maxChunkBytes: Int64 = 8 * 1024 * 1024
    private static let maxChunkAttempts = 3

    /// 取得中の一時ファイル名。完了したらdestinationへ
    /// 移し、失敗・中断したら捨てる。再開用の旧メタ
    /// （.partial.json）も次回取得時に一緒に掃除する
    static func partialFileName(for destination: URL) -> String {
        ".\(destination.lastPathComponent).partial"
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
        // オフラインモード中は取得を始めない
        // （途中ファイルも作らない）
        if Settings.offlineModeEnabled {
            return Result(ok: false, status: nil,
                          detail: "reason=offline-mode",
                          candidate: candidate)
        }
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
        // 再開用だった旧メタ。既存分は取得開始時に掃除する
        let metaURL = directory.appendingPathComponent(
            partialFileName(for: destination) + ".json")

        var offset: Int64 = 0
        var totalBytes: Int64? = nil
        var lastStatus: Int? = nil
        func detail(_ reason: String) -> String {
            "reason=\(reason) offset=\(offset)"
                + " total=\(totalBytes.map(String.init) ?? "unknown")"
                + " chunk=\(chunkBytes)"
                + " chunk半減=\(chunkHalvings)回"
                + " chunk再試行=\(chunkRetries)回"
        }
        func discardPartial() {
            try? FileManager.default.removeItem(at: partialURL)
            try? FileManager.default.removeItem(at: metaURL)
        }
        func fail(_ reason: String, _ status: Int?) -> Result {
            // 失敗時は取得途中のファイルを残さない
            discardPartial()
            return Result(ok: false, status: status,
                          detail: detail(reason),
                          candidate: candidate)
        }

        // 既存の途中ファイル（旧再開用含む）は掃除して
        // 最初から取る
        discardPartial()
        FileManager.default.createFile(
            atPath: partialURL.path, contents: nil)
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
            // チャンク取得の無通信タイムアウト。既定60秒
            // のままだと詰まったチャンクの再試行開始が
            // 遅れるため30秒にする（全体の上限は
            // downloadChunk側のウォッチドッグで見る）
            request.timeoutInterval = 30
            request.setValue(candidate.userAgent,
                             forHTTPHeaderField: AppNetwork.userAgentHeader)
            request.setValue("bytes=\(offset)-\(end)",
                             forHTTPHeaderField: "Range")

            // 同じRangeの再試行。検証（Range一致等）は
            // 再試行でも毎回行い、緩めない
            var attempt = 0
            var chunkDone = false
            while !chunkDone {
                attempt += 1
                let outcome = await downloadChunk(
                    request: request, isCurrent: isCurrent,
                    chunkBytes: chunkBytes)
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
                            // 別エンコードが混ざっている可能性
                            discardPartial()
                            return fail(
                                "content-range-total-mismatch",
                                status)
                        }
                        if totalBytes == nil {
                            totalBytes = range.total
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
            // 旧ファイルを先に消してから移すと、move失敗
            // 時に旧ファイルまで失う。退避してから移し、
            // 失敗したら退避分を戻す
            let backupURL = directory.appendingPathComponent(
                ".\(destination.lastPathComponent)"
                    + ".backup-\(UUID().uuidString)")
            let hadDestination = FileManager.default
                .fileExists(atPath: destination.path)
            if hadDestination {
                try FileManager.default.moveItem(
                    at: destination, to: backupURL)
            }
            do {
                try FileManager.default.moveItem(
                    at: partialURL, to: destination)
            } catch {
                if hadDestination {
                    try? FileManager.default.moveItem(
                        at: backupURL, to: destination)
                }
                throw error
            }
            if hadDestination {
                try? FileManager.default.removeItem(
                    at: backupURL)
            }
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
        isCurrent: @escaping () -> Bool,
        chunkBytes: Int64) async -> ChunkOutcome {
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
            group.addTask {
                // 全体ウォッチドッグ。細く流れ続けて
                // 無通信タイムアウトに掛からないまま
                // 際限なく待つチャンクを、サイズ比例の
                // 上限（最低60秒・最大300秒）で再試行へ
                // 回す
                let limit = min(
                    300.0,
                    max(60.0,
                        Double(chunkBytes) / 65536.0))
                do {
                    try await Task.sleep(
                        nanoseconds: UInt64(
                            limit * 1_000_000_000))
                } catch {
                    return .superseded
                }
                return .failed(code: "chunk-timeout",
                               retryable: true)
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
            if case .downloaded = first {
            } else {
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
