import Foundation

/// アプリ内の全URLSession取得で共有する、Cookie自動処理を
/// しないセッション。認証は手動ヘッダー（Cookie文字列／
/// SAPISIDHASH／Bearer）だけで付ける。
///
/// 以前はURLSession.shared（共有Cookieストレージ付き）を
/// 使っていたため、認証応答のSet-Cookieが保存され、後の
/// ゲストリクエストへ自動送信されてゲスト活動とアカウントが
/// 結び付き得た。ここではephemeral設定を土台にCookie
/// ストレージ自体を持たせず、保存も送信も自動では行わない。
/// 手動で付けたCookieヘッダーはそのまま送れる。
/// 代わりに、応答でCookieが更新されても保存済み手動Cookieは
/// 自動更新されない（古くなったら再ログインが必要）。
enum AppNetwork {

    /// 通常取得用（player／データ／Music／ダウンロード等）。
    /// 接続プールを全経路で共有し、事前接続もこのプールへ
    /// 効かせる（再生開始速度を落とさないため）
    static let session: URLSession = {
        clearLegacySharedCookiesIfNeeded()
        return makeSession()
    }()

    /// 起動時に呼ぶ。共有セッション生成と、旧共有Cookie
    /// ストレージに溜まったYouTube/Google系Cookieの削除を
    /// 最初の取得より前に済ませる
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
    /// セッション側の設定と二重に対策する（手動Cookie
    /// ヘッダーはこの設定でも送れる）
    static func request(url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpShouldHandleCookies = false
        return request
    }

    /// 移行時に1回だけ、旧URLSession.sharedの共有Cookie
    /// ストレージへ溜まったYouTube/Google系Cookieを消す。
    /// 保存済み手動Cookie（Keychain/UserDefaults）は消さない。
    /// WKWebView側の保存領域は対象外（埋め込み・報告画面は
    /// 非永続ストアを使う）
    private static func clearLegacySharedCookiesIfNeeded() {
        let key = "ytlite.cookieAutoHandlingDisabled.v2"
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: key) else { return }
        let suffixes = [
            "youtube.com", "youtube-nocookie.com",
            "google.com", "googlevideo.com",
            "googleapis.com", "googleusercontent.com",
            "ytimg.com", "ggpht.com",
        ]
        let storage = HTTPCookieStorage.shared
        for cookie in storage.cookies ?? [] {
            var domain = cookie.domain.lowercased()
            if domain.hasPrefix(".") {
                domain.removeFirst()
            }
            if suffixes.contains(where: {
                domain == $0 || domain.hasSuffix("." + $0)
            }) {
                storage.deleteCookie(cookie)
            }
        }
        defaults.set(true, forKey: key)
    }
}

/// googlevideoファイル取得の共通Fetcher（ダウンロード／
/// Musicキャッシュ）。Range区切り・403半減・pot発行し直し・
/// 厳密検証を1箇所に寄せる。再生用StreamProxyLoaderは
/// AVPlayerのランダムアクセス／HLS書き換え用で別物。
enum GoogleVideoFetcher {
    struct Result {
        var ok: Bool
        var status: Int?
        var detail: String
        var candidate: InnerTube.StreamCandidate
    }

    /// candidateをdestinationへ取得する。
    /// - fallbackChunk: 全体長不明時の区切り初期値
    /// - maxBytes: 超えたら諦める上限（Musicキャッシュ）
    /// - freeBytes: 空き容量（ダウンロード。不足で中断）
    /// - alwaysRefreshToken: 取得前にpotを取り直す（Music）
    static func fetch(
        _ candidate: InnerTube.StreamCandidate,
        to destination: URL,
        expectedDuration: Double?,
        fallbackChunk: Int64,
        maxBytes: Int64? = nil,
        freeBytes: (() -> Int64?)? = nil,
        alwaysRefreshToken: Bool = false,
        isCurrent: () -> Bool) async -> Result {
        var candidate = candidate
        var potDetail: String
        if !candidate.webPoTokenEligible {
            // 非WEB候補（VISIONOS／IOS_PRODUCER）へWeb製
            // potは付けない。付けても受理されず403になる
            candidate.gvsPoToken = nil
            potDetail = "pot=対象外（非WEB候補）"
        } else if alwaysRefreshToken {
            if let token = await InnerTube.gvsPoToken(
                context: candidate.gvsPoTokenContext,
                timeoutSeconds: 30, waiting: true) {
                candidate.gvsPoToken = token
                potDetail = "pot=取り直し成功"
            } else {
                potDetail = "pot=取り直し失敗（既存のまま）"
            }
        } else if candidate.gvsPoToken != nil {
            potDetail = "pot初期=有り"
        } else if !Settings.poTokenEnabled {
            potDetail = "pot初期=無し（設定OFF）"
        } else if !isCurrent() {
            potDetail = "pot初期=無し（中断のため発行せず）"
        } else if let token = await InnerTube.gvsPoToken(
                      context: candidate.gvsPoTokenContext,
                      timeoutSeconds: 15, waiting: true) {
            candidate.gvsPoToken = token
            potDetail = "pot初期=無し→発行待ち成功"
        } else {
            potDetail = "pot初期=無し→発行待ち失敗（pot無しで取得）"
        }
        var url = StreamProxyLoader.appendingPoToken(
            candidate.url, token: candidate.gvsPoToken)
        var freshRetried = false
        var freshDetail = "発行し直し=なし"
        var chunkHalvings = 0
        var chunkBytes = fallbackChunk
        let knownBytes = candidate.contentLength
            ?? candidate.estimatedBytes
        if let knownBytes, let expectedDuration,
           expectedDuration > 0 {
            let perSecond = Double(knownBytes) / expectedDuration
            chunkBytes = min(8 * 1024 * 1024,
                             max(256 * 1024,
                                 Int64(perSecond * 25)))
        }
        let directory = destination.deletingLastPathComponent()
        let partialURL = directory.appendingPathComponent(
            ".\(destination.lastPathComponent).partial-"
                + UUID().uuidString)
        FileManager.default.createFile(atPath: partialURL.path,
                                       contents: nil)
        defer {
            try? FileManager.default.removeItem(at: partialURL)
        }
        var offset: Int64 = 0
        var totalBytes: Int64? = nil
        var lastStatus: Int? = nil
        func detail(_ reason: String) -> String {
            "reason=\(reason) offset=\(offset)"
                + " total=\(totalBytes.map(String.init) ?? "unknown")"
                + " chunk=\(chunkBytes)"
                + " chunk半減=\(chunkHalvings)回"
                + " pot=\(candidate.gvsPoToken != nil)"
                + " potContext=\(candidate.gvsPoTokenContext)"
                + " \(potDetail) \(freshDetail)"
        }
        func fail(_ reason: String, _ status: Int?) -> Result {
            Result(ok: false, status: status,
                   detail: detail(reason), candidate: candidate)
        }
        guard let handle = try? FileHandle(
            forWritingTo: partialURL) else {
            return fail("write-file-handle", nil)
        }
        defer { try? handle.close() }
        while totalBytes == nil || offset < (totalBytes ?? 0) {
            guard isCurrent() else {
                return fail("superseded-or-excluded", lastStatus)
            }
            if let maxBytes, offset > maxBytes {
                return fail("over-limit limit=\(maxBytes)",
                            lastStatus)
            }
            if let free = freeBytes?(),
               free < chunkBytes + 10 * 1024 * 1024 {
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
                return fail("network \(code)", lastStatus)
            }
            let http = response as? HTTPURLResponse
            let status = http?.statusCode
            lastStatus = status
            if status == 403, chunkBytes > 256 * 1024 {
                chunkBytes = max(256 * 1024, chunkBytes / 2)
                chunkHalvings += 1
                continue
            }
            if status == 403, !freshRetried, isCurrent(),
               candidate.webPoTokenEligible {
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
                                "write-rewind-failed", status)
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
                return fail("http", status)
            }
            if status == 200 {
                let declared = http?.expectedContentLength ?? -1
                guard offset == 0 else {
                    return fail(
                        "range-ignored-200 declared=\(declared)"
                            + " data=\(data.count)", status)
                }
                guard declared > 0,
                      Int64(data.count) == declared else {
                    return fail(
                        "range-ignored-200-length-mismatch"
                            + " declared=\(declared)"
                            + " data=\(data.count)", status)
                }
                if let maxBytes, declared > maxBytes {
                    return fail("over-limit declared=\(declared)",
                                status)
                }
                totalBytes = declared
                do { try handle.write(contentsOf: data) }
                catch { return fail("write-failed", status) }
                offset = declared
                break
            }
            guard status == 206,
                  let range = parseContentRange(
                      http?.value(
                          forHTTPHeaderField: "Content-Range")),
                  range.start == offset,
                  range.end >= range.start,
                  Int64(data.count)
                      == range.end - range.start + 1
            else {
                return fail(
                    "content-range-invalid data=\(data.count)",
                    status)
            }
            if let knownTotal = totalBytes,
               let rangeTotal = range.total,
               knownTotal != rangeTotal {
                return fail("content-range-total-mismatch",
                            status)
            }
            if totalBytes == nil { totalBytes = range.total }
            guard let knownTotal = totalBytes else {
                return fail("total-unknown", status)
            }
            if let maxBytes, knownTotal > maxBytes {
                return fail("over-limit limit=\(maxBytes)",
                            status)
            }
            do { try handle.write(contentsOf: data) }
            catch { return fail("write-failed", status) }
            offset = range.end + 1
        }
        guard let totalBytes, offset == totalBytes,
              totalBytes > 0 else {
            return fail("incomplete", lastStatus)
        }
        if let estimated = candidate.estimatedBytes,
           estimated > 0,
           abs(totalBytes - estimated)
               > max(1024 * 1024, estimated / 10) {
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
            return fail("write-size-mismatch fileSize=\(size)",
                        lastStatus)
        }
        guard isCurrent() else {
            return fail("superseded-or-excluded", lastStatus)
        }
        do {
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: partialURL,
                                             to: destination)
        } catch {
            return fail("write-move-failed", lastStatus)
        }
        return Result(ok: true, status: lastStatus,
                      detail: detail("ok"), candidate: candidate)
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
