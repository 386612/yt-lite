import Foundation

/// Google デバイスコード方式ログイン（テレビアプリ方式、非公式）。
///
/// アプリがコードを表示し、ユーザーが google.com/device で入力すると
/// OAuth トークンが発行される。期限切れの貼り直しが
/// 不要（refresh token で自動更新）。取得した Bearer トークンを
/// InnerTube リクエストの Authorization ヘッダーに付ける。
///
/// client_id / client_secret は YouTube TV クライアントの公開資格情報
/// （全ての TV アプリに埋め込まれている周知の値）。

enum OAuth {

    // YouTube TV クライアントの公開資格情報
    private static let clientID =
        "861556708454-d6dlm3lh05idd8npek18k6be8ba3oc68.apps.googleusercontent.com"
    private static let clientSecret = "SboVhoG9s0rNafixCSGGKXAT"
    private static let scope = "https://www.googleapis.com/auth/youtube"

    enum OAuthError: LocalizedError {
        case network(String)
        case server(String)
        case expired
        case denied

        var errorDescription: String? {
            switch self {
            case .network(let message):
                return Lf("通信エラー: %@", "\(message)")
            case .server(let message):
                return Lf("ログインに失敗しました: %@", "\(message)")
            case .expired:
                return L("コードの有効期限が切れました。もう一度お試しください。")
            case .denied:
                return L("ログインが拒否されました。")
            }
        }
    }

    struct DeviceCode {
        var deviceCode: String
        var userCode: String
        var verificationURL: String
        var expiresIn: Int
        var interval: Int
    }

    /// OAuth ログイン済みか（refresh token を保持しているか）
    static var isLoggedIn: Bool {
        !Settings.oauthRefreshToken.isEmpty
    }

    /// ログイン世代。ログアウトのたびに進め、通信中だった
    /// ログイン／トークン更新が、完了時に古いトークンを
    /// 保存してログイン状態を復活させないようにする。
    /// refreshLockで守る（保存側も同じロック内で確認する）
    private static var loginGeneration = 0

    private static func currentLoginGeneration() -> Int {
        refreshLock.withLock { loginGeneration }
    }

    static func logout() {
        refreshLock.withLock {
            loginGeneration += 1
            refreshTask?.cancel()
            refreshTask = nil
            // 世代確認と保存を同じロックで直列化している
            // ため、ここで消せば後から保存されることはない
            Settings.clearOAuthTokens()
        }
        Diag.record(Diag.auth, "OAuthログアウト")
    }

    // MARK: - デバイスコード取得

    static func requestDeviceCode() async throws -> DeviceCode {
        let json = try await postForm(
            url: "https://oauth2.googleapis.com/device/code",
            fields: [
                "client_id": clientID,
                "scope": scope,
            ])
        guard let deviceCode = json["device_code"] as? String,
              let userCode = json["user_code"] as? String else {
            throw OAuthError.server(L("コードを取得できませんでした。"))
        }
        return DeviceCode(
            deviceCode: deviceCode,
            userCode: userCode,
            verificationURL: (json["verification_url"] as? String)
                ?? "https://www.google.com/device",
            expiresIn: (json["expires_in"] as? NSNumber)?.intValue ?? 1800,
            interval: (json["interval"] as? NSNumber)?.intValue ?? 5)
    }

    // MARK: - トークン取得ポーリング

    /// ユーザーがコード入力を終えるまでポーリングし、成功したら
    /// トークンを保存して戻る。Task キャンセルで中断できる。
    static func pollForToken(_ code: DeviceCode) async throws {
        // 開始後にログアウト／アカウント切替が起きたら、
        // このログイン結果は保存しない
        let generation = currentLoginGeneration()
        var interval = max(code.interval, 1)
        let deadline = Date().addingTimeInterval(TimeInterval(code.expiresIn))
        while Date() < deadline {
            try Task.checkCancellation()
            try await Task.sleep(nanoseconds: UInt64(interval) * 1_000_000_000)
            try Task.checkCancellation()

            let json: [String: Any]
            let status: Int
            do {
                (json, status) = try await postFormRaw(
                    url: "https://oauth2.googleapis.com/token",
                    fields: [
                        "client_id": clientID,
                        "client_secret": clientSecret,
                        "device_code": code.deviceCode,
                        "grant_type": "urn:ietf:params:oauth:grant-type:device_code",
                    ])
            } catch {
                if !(error is CancellationError) {
                    Diag.record(
                        Diag.auth,
                        "OAuthログイン失敗: "
                            + error.localizedDescription)
                }
                throw error
            }
            if status == 200 {
                try Task.checkCancellation()
                if storeTokens(
                    from: json, expectedGeneration: generation) != nil {
                    Diag.record(Diag.auth, "OAuthログイン成功")
                    return
                }
                // 世代が進んでいた（ログアウト／切替）場合は
                // 保存せずに中断する。トークンが入っていない
                // 応答は従来通り下のerror判定へ回す
                if generation != currentLoginGeneration() {
                    Diag.record(
                        Diag.auth,
                        "OAuthログイン中止: ログアウト／切替後")
                    throw CancellationError()
                }
            }
            switch json["error"] as? String {
            case "authorization_pending":
                continue
            case "slow_down":
                interval += 5
                continue
            case "expired_token":
                Diag.record(
                    Diag.auth,
                    "OAuthログイン失敗: コード期限切れ"
                        + " (HTTP \(status))")
                throw OAuthError.expired
            case "access_denied":
                Diag.record(
                    Diag.auth,
                    "OAuthログイン失敗: 拒否 (HTTP \(status))")
                throw OAuthError.denied
            default:
                // 診断にはエラーコードとHTTPだけを残す
                // （error_description等の本文は含めない）
                Diag.record(
                    Diag.auth,
                    "OAuthログイン失敗: "
                        + ((json["error"] as? String)
                            ?? "不明なエラー")
                        + " (HTTP \(status))")
                let message = (json["error_description"] as? String)
                    ?? (json["error"] as? String)
                    ?? Lf("不明なエラー (HTTP %@)", "\(status)")
                throw OAuthError.server(message)
            }
        }
        Diag.record(Diag.auth, "OAuthログイン失敗: コード期限切れ")
        throw OAuthError.expired
    }

    // MARK: - アクセストークン確保（期限切れなら自動更新）

    /// 直近のリフレッシュ失敗理由（診断表示用。成功で消える）
    static private(set) var lastRefreshError: String? = nil
    private static var refreshTask: Task<String?, Never>? = nil
    private static var refreshGeneration = 0
    private static let refreshLock = NSLock()

    /// 診断表示用の一行（トークン自体は出さない）
    static var diagnostic: String {
        if !isLoggedIn { return L("未ログイン") }
        let remain = Int(Settings.oauthTokenExpiry.timeIntervalSinceNow / 60)
        var text = remain > 0 ? Lf("ログイン済み（トークン残り約%@分）", "\(remain)")
                              : L("ログイン済み（トークン期限切れ）")
        if let lastRefreshError {
            text += Lf(" / 更新失敗: %@", "\(lastRefreshError)")
        }
        return text
    }

    /// 有効なアクセストークンを返す。期限切れ（60秒以内に切れる場合含む）
    /// なら refresh token で更新する。未ログイン・更新失敗時は nil
    /// （呼び出し側はゲストとして扱う）。
    /// 並行呼び出しでリフレッシュが競合しないよう1本にまとめる
    /// （再生候補解決は認証付きを複数並行で試すため）。
    static func ensureValidToken(forceRefresh: Bool = false) async -> String? {
        let access = Settings.oauthAccessToken
        if !forceRefresh, !access.isEmpty,
           Settings.oauthTokenExpiry > Date().addingTimeInterval(60) {
            return access
        }
        guard !Settings.oauthRefreshToken.isEmpty else {
            Diag.record(
                Diag.auth,
                "OAuth更新不可: 未ログイン"
                    + "（refresh token無し）")
            return nil
        }
        let (task, generation): (Task<String?, Never>, Int) =
            refreshLock.withLock {
                if let refreshTask { return (refreshTask, refreshGeneration) }
                refreshGeneration += 1
                let created = Task { await performRefresh() }
                refreshTask = created
                return (created, refreshGeneration)
            }
        let token = await task.value
        refreshLock.withLock {
            if refreshGeneration == generation { refreshTask = nil }
        }
        return token
    }

    private static func performRefresh() async -> String? {
        let refresh = Settings.oauthRefreshToken
        guard !refresh.isEmpty else { return nil }
        // 通信中にログアウト／アカウント切替が起きたら、
        // 開始時点のrefresh tokenで得た結果を保存しない
        let generation = currentLoginGeneration()
        do {
            let (json, status) = try await postFormRaw(
                url: "https://oauth2.googleapis.com/token",
                fields: [
                    "client_id": clientID,
                    "client_secret": clientSecret,
                    "refresh_token": refresh,
                    "grant_type": "refresh_token",
                ])
            if status == 200, let token = storeTokens(
                from: json, expectedGeneration: generation,
                expectedRefreshToken: refresh) {
                lastRefreshError = nil
                let remainMinutes = Int(
                    Settings.oauthTokenExpiry
                        .timeIntervalSinceNow / 60)
                Diag.record(
                    Diag.auth,
                    "OAuth更新成功（トークン残り約"
                        + "\(remainMinutes)分）")
                // 保存後に読み直すと、直後の切替で別アカウントの
                // トークンを返し得るため、保存した値をそのまま返す
                return token
            }
            // ログアウト／切替後の結果は、失敗理由の記録や
            // invalid_grantでの破棄も含め、現在のログイン
            // 状態へ反映しない
            guard generation == currentLoginGeneration(),
                  Settings.oauthRefreshToken == refresh else {
                Diag.record(
                    Diag.auth,
                    "OAuth更新中止: ログアウト／切替後")
                return nil
            }
            // HTTP 200でもトークンが入っていなければ
            // 形式違いとして区別する
            let code = status == 200
                ? "HTTP200だがトークン無し"
                : ((json["error"] as? String) ?? "HTTP \(status)")
            lastRefreshError = code
            // refresh token が無効化されていたらログイン状態を破棄する。
            // 照合と破棄は同じロック内で行い、間に挟まった
            // 再ログインのトークンを消さない
            if code == "invalid_grant" {
                let cleared = refreshLock.withLock { () -> Bool in
                    guard loginGeneration == generation,
                          Settings.oauthRefreshToken == refresh
                    else { return false }
                    Settings.clearOAuthTokens()
                    return true
                }
                Diag.record(
                    Diag.auth,
                    "OAuth更新失敗: invalid_grant"
                        + " (HTTP \(status))"
                        + (cleared ? " ログイン状態を破棄"
                           : " 切替後のため破棄しない"))
            } else {
                Diag.record(
                    Diag.auth,
                    "OAuth更新失敗: \(code) (HTTP \(status))")
            }
            return nil
        } catch {
            // ログアウトでキャンセルされた分は失敗として
            // 記録しない
            guard generation == currentLoginGeneration(),
                  Settings.oauthRefreshToken == refresh else {
                return nil
            }
            lastRefreshError = error.localizedDescription
            Diag.record(
                Diag.auth,
                "OAuth更新失敗: \(error.localizedDescription)")
            return nil
        }
    }

    // MARK: - 内部

    /// トークンレスポンスを保存する。refresh_token が含まれない
    /// （更新時の通常応答）場合は既存のものを保持する。
    /// 世代確認と保存はrefreshLock内で行い、ログアウト
    /// （世代加算＋破棄）との間で保存が割り込まないようにする
    /// 保存できたら保存したaccess tokenを返す
    @discardableResult
    private static func storeTokens(
        from json: [String: Any],
        expectedGeneration: Int,
        expectedRefreshToken: String? = nil) -> String? {
        guard let access = json["access_token"] as? String, !access.isEmpty else {
            return nil
        }
        return refreshLock.withLock {
            guard loginGeneration == expectedGeneration else {
                return nil
            }
            if let expectedRefreshToken,
               Settings.oauthRefreshToken != expectedRefreshToken {
                return nil
            }
            Settings.oauthAccessToken = access
            if let refresh = json["refresh_token"] as? String, !refresh.isEmpty {
                Settings.oauthRefreshToken = refresh
            }
            let expiresIn = (json["expires_in"] as? NSNumber)?.doubleValue ?? 3600
            Settings.oauthTokenExpiry = Date().addingTimeInterval(expiresIn)
            return access
        }
    }

    private static func postForm(url: String,
                                 fields: [String: String]) async throws -> [String: Any] {
        let (json, status) = try await postFormRaw(url: url, fields: fields)
        guard status == 200 else {
            let message = (json["error_description"] as? String)
                ?? (json["error"] as? String)
                ?? "HTTP \(status)"
            throw OAuthError.server(message)
        }
        return json
    }

    private static func postFormRaw(url: String,
                                    fields: [String: String]) async throws
        -> (json: [String: Any], status: Int) {
        guard let endpoint = URL(string: url) else {
            throw OAuthError.server(L("URLが不正です。"))
        }
        var request = AppNetwork.request(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded",
                         forHTTPHeaderField: "Content-Type")
        request.httpBody = formBody(fields).data(using: .utf8)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await AppNetwork.session.data(for: request)
        } catch {
            throw OAuthError.network(error.localizedDescription)
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = ((try? JSONSerialization.jsonObject(with: data))
            as? [String: Any]) ?? [:]
        return (json, status)
    }

    private static func formBody(_ fields: [String: String]) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+")
        return fields
            .sorted { $0.key < $1.key }
            .map { key, value in
                let k = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
                let v = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
                return "\(k)=\(v)"
            }
            .joined(separator: "&")
    }
}
