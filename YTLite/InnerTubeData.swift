import Foundation

/// InnerTube（youtubei/v1）データクライアント。全部非公式、APIキー不要。
///
/// - ホーム: browse FEwhat_to_watch（ゲストでもおすすめ風フィードが返る。
///   ログイン時は個人向けフィードになる）
/// - 検索: search（continuation で追加読み込み）
/// - 動画ページ: next（詳細・チャンネル・関連・コメント用トークン）
/// - コメント: next + continuation
/// - チャンネル: browse（動画タブ params 付き）
/// - 登録チャンネル / 履歴: browse FEsubscriptions / FEhistory（要ログイン）
///
/// レスポンス形状は YouTube 側の都合で変わるため、パースは防御的に行い、
/// 形が合わない部分は空リスト等に劣化させる（クラッシュさせない）。

struct FeedPage {
    var videos: [VideoItem]
    var continuation: String?
    /// continuation の取得元（"tv" / "guest" / "search:<query>"）。
    /// トークンは取得元エンドポイント・文脈でしか使えないため保持する。
    var continuationSource: String? = nil
}

struct WatchPage {
    var video: VideoItem?
    var channel: ChannelItem?
    var upNext: [VideoItem]
    var commentsContinuation: String?
    /// コメント「時刻に合わせて」並び替え用トークン（弾幕用、取れた場合）
    var commentsTimedContinuation: String?
    var isSubscribed: Bool = false
    /// 0=なし 1=いいね 2=低評価（取れた場合）
    var likeState: Int = 0
    /// コメント投稿用パラメータ（取れた場合）
    var createCommentParams: String? = nil
    /// ライブチャット継続トークン（ライブ時のみ）
    var liveChatContinuation: String? = nil
    /// 「トップチャット」／「すべてのチャット」切替用トークン
    /// （応答の表示モードメニューから取れた場合のみ）
    var liveChatTopContinuation: String? = nil
    var liveChatAllContinuation: String? = nil
    /// 初期表示モードがトップチャットかどうか（メニューで判定できた場合）
    var liveChatStartsWithTop: Bool? = nil
    /// チャット投稿用パラメータ（取れた場合のみ）
    var liveChatSendParams: String? = nil
    /// 配信終了後のチャットリプレイかどうか
    /// （liveChatRenderer.isReplay。終了済みライブのみ true）
    var liveChatIsReplay: Bool = false
}

/// ショートの音源情報（reel_item_watch応答の
/// pivotButtonViewModel＋音源パネルの継続トークン）
struct ShortsAudioInfo {
    var title: String
    var thumbnailURL: URL?
    /// 音源パネル（engagement-panel-shorts-audio-pivot）の
    /// browse継続トークン。取れない場合はnilでWeb表示へ落とす
    var continuation: String?
}

struct ChannelPage {
    var channel: ChannelItem?
    var videos: [VideoItem]
    var continuation: String?
    var playlists: [PlaylistItem] = []
    /// 再生リスト一覧専用のcontinuation。動画一覧の
    /// continuation（feedVideos由来）とは混ぜない。
    /// 棚が複数ある応答では複数本返ることがある
    var playlistContinuations: [String] = []
    /// 登録状態。認証付き取得でボタン状態が読めた場合のみ入り、
    /// ゲスト取得や形状不一致では nil（不明）
    var isSubscribed: Bool? = nil
}

struct InnerTubeData {

    enum APIError: LocalizedError {
        case network(String)
        case http(Int, String?)
        case badResponse
        case loginRequired
        case notificationsUnavailable

        var errorDescription: String? {
            switch self {
            case .network(let message):
                return Lf("通信エラー: %@", "\(message)")
            case .http(let code, let message):
                if let message, !message.isEmpty {
                    return Lf("取得に失敗しました (%@): %@", "\(code)", "\(message)")
                }
                return Lf("取得に失敗しました (HTTP %@)", "\(code)")
            case .badResponse:
                return L("応答を読み取れませんでした。YouTube側の仕様変更の可能性があります。")
            case .loginRequired:
                return L("ログインが必要です。マイページからログインしてください。")
            case .notificationsUnavailable:
                return L("通知を取得できませんでした")
            }
        }
    }

    // MARK: - フィード

    func home(continuation: String? = nil,
              source: String? = nil,
              forceRefresh: Bool = false) async throws -> FeedPage {
        // 前回成功した取得元を覚えて、無駄なフォールバック連鎖を省く。
        // 実測(2026-12-14 VM): guest browse 0.5s(空) / search 1.3s・1.1MB。
        // ゲストの FEwhat_to_watch は空が確定しているので最初から検索へ。
        let lastSourceKey = "ytlite.homeSource"
        if continuation != nil, source == "tv" {
            let tvPage = try await feed(browseID: "FEwhat_to_watch",
                                        continuation: continuation,
                                        authenticated: true,
                                        forceRefresh: forceRefresh)
            return FeedPage(videos: tvPage.videos.filter { !$0.title.isEmpty },
                            continuation: tvPage.continuation,
                            continuationSource: "tv")
        }
        if continuation == nil {
            let last = UserDefaults.standard.string(forKey: lastSourceKey)
            if Settings.isLoggedIn && last != "search" {
                if let tvPage = try? await feed(browseID: "FEwhat_to_watch",
                                                continuation: nil,
                                                authenticated: true,
                                                forceRefresh: forceRefresh) {
                    let usable = tvPage.videos.filter { !$0.title.isEmpty }
                    Settings.homeDebug = "TVホーム: 取得\(tvPage.videos.count)件 有効\(usable.count)件"
                    if !usable.isEmpty {
                        UserDefaults.standard.set("tv", forKey: lastSourceKey)
                        return FeedPage(videos: usable,
                                        continuation: tvPage.continuation,
                                        continuationSource: "tv")
                    }
                }
                UserDefaults.standard.set("search", forKey: lastSourceKey)
                if Settings.homeDebug.isEmpty || !Settings.homeDebug.hasPrefix("TVホーム: 取得") {
                    Settings.homeDebug = "TVホーム: 取得失敗→検索代替"
                } else {
                    Settings.homeDebug += "→検索代替"
                }
            } else if !Settings.isLoggedIn {
                Settings.homeDebug = "未ログイン→検索代替"
            } else {
                Settings.homeDebug = "前回TV空のため検索代替（再試行は次回起動時）"
                UserDefaults.standard.removeObject(forKey: lastSourceKey)
            }
            // ゲスト / TVが空だった場合は検索フィード直行
            // （従来の guest browse 0.5s 分の空振りを削除）
            return try await search(query: "人気動画",
                                    forceRefresh: forceRefresh)
        }
        // continuation（guest/search以外）: 従来経路
        let page = try await feed(browseID: "FEwhat_to_watch",
                                  continuation: continuation,
                                  authenticated: false,
                                  forceRefresh: forceRefresh)
        return FeedPage(videos: page.videos.filter { !$0.title.isEmpty },
                        continuation: page.continuation,
                        continuationSource: "guest")
    }

    func subscriptions(continuation: String? = nil,
                       forceRefresh: Bool = false) async throws -> FeedPage {
        guard Settings.isLoggedIn else { throw APIError.loginRequired }
        return try await feed(browseID: "FEsubscriptions", continuation: continuation, authenticated: true, forceRefresh: forceRefresh)
    }

    func history(continuation: String? = nil,
                 forceRefresh: Bool = false) async throws -> FeedPage {
        guard Settings.isLoggedIn else { throw APIError.loginRequired }
        return try await feed(browseID: "FEhistory", continuation: continuation, authenticated: true, forceRefresh: forceRefresh)
    }

    private func feed(browseID: String, continuation: String?, authenticated: Bool = false, forceRefresh: Bool = false) async throws -> FeedPage {
        var body: [String: Any] = [:]
        if let continuation {
            body["continuation"] = continuation
        } else {
            body["browseId"] = browseID
        }
        let json = try await post("browse", body: body, authenticated: authenticated,
                                  forceRefresh: forceRefresh)
        let parsed = ITParse.feedVideos(in: json)
        return FeedPage(videos: parsed.videos,
                        continuation: parsed.continuation)
    }

    // MARK: - 検索

    /// params は検索フィルタ（例: ライブのみ "EgJAAQ=="）。通常は nil。
    func search(query: String, params: String? = nil,
                continuation: String? = nil,
                forceRefresh: Bool = false) async throws -> FeedPage {
        var body: [String: Any] = [:]
        if let continuation {
            body["continuation"] = continuation
        } else {
            body["query"] = query
            if let params { body["params"] = params }
        }
        let json = try await post("search", body: body, lightweight: true,
                                  forceRefresh: forceRefresh)
        let parsed = ITParse.feedVideos(in: json)
        return FeedPage(videos: parsed.videos,
                        continuation: parsed.continuation,
                        continuationSource: "search:\(query)")
    }

    // MARK: - 動画ページ / コメント

    /// 動画ページ。MWEB文脈が大幅に軽い（VM実測2026-12-15:
    /// wire 59KB/展開825KB vs WEB 115KB/1.35MB）ためMWEBを優先し、
    /// 形が合わない場合だけ従来のWEBへフォールバックする。
    /// Cookieログイン時はMWEBにもCookie認証を付ける（登録/いいね状態の
    /// 反映用。OAuthトークンはMWEBと組み合わせられないため付けない）。
    /// createCommentParamsはMWEB応答に無いため、投稿時に
    /// createCommentParams(videoID:) で遅延取得する
    func watch(videoID: String) async throws -> WatchPage {
        var mwebPage: WatchPage?
        if let json = try? await post("next", body: ["videoId": videoID],
                                      lightweight: true,
                                      mwebCookieAuth: true) {
            let page = ITParse.watchPage(in: json, videoID: videoID)
            mwebPage = page
            let title = page.video?.title ?? ""
            // ライブ判定は視聴中表記だけでなく配信開始表記も見る
            // （形状によって視聴中が取れないライブがあるため）
            let looksLive =
                (page.video?.viewCountText?.contains("視聴中") ?? false)
                || (page.video?.publishedText?.contains("配信開始") ?? false)
            // 配信終了後のアーカイブ（「◯◯ にライブ配信」
            // 「◯時間前 に配信済み」）もMWEB応答にはチャット
            // リプレイ（liveChatRenderer）が含まれない
            // （VM実測2026-12-19）。コメント欄をスライドして
            // リプレイを出す公式方式のため、WEBで取り直す
            let published = page.video?.publishedText ?? ""
            let looksEndedLive =
                published.contains("にライブ配信")
                || published.contains("に配信済み")
                || published.contains("Streamed live")
            // MWEBのライブ応答にはライブチャットもコメント欄も
            // 含まれない（VM実測2026-12-19）。チャットトークンが
            // ある場合か、ライブらしくなくコメントトークンがある
            // 場合だけMWEBで確定し、それ以外はWEBで取り直す
            // （コメント無効の通常動画も一度だけWEB取得になる）
            if !title.isEmpty, !page.upNext.isEmpty,
               page.liveChatContinuation != nil
                || (!looksLive && !looksEndedLive
                    && page.commentsContinuation != nil) {
                return page
            }
        }
        let json = try await post("next", body: ["videoId": videoID])
        let page = ITParse.watchPage(in: json, videoID: videoID)
        // WEB側が空振りしたらMWEBで取れていた分を返す
        if (page.video?.title ?? "").isEmpty, let mwebPage,
           !(mwebPage.video?.title ?? "").isEmpty {
            return mwebPage
        }
        return page
    }

    /// コメント投稿用パラメータの遅延取得（WEB文脈）。
    /// MWEBのnext応答には含まれないため、実際に投稿する時だけ取る
    func createCommentParams(videoID: String) async -> String? {
        guard let json = try? await post("next",
                                         body: ["videoId": videoID])
        else { return nil }
        return ITParse.findText(in: json, key: "createCommentParams")
    }

    /// コメント＋次ページトークン（弾幕の複数ページ取得用）。
    /// コメント数はMWEBのwatch応答に無いため、ここで一緒に返す
    func commentsPage(continuation: String) async throws
        -> (comments: [CommentItem], continuation: String?,
            commentCount: Int64?) {
        if let json = try? await post("next",
                                      body: ["continuation": continuation],
                                      lightweight: true,
                                      mwebCookieAuth: true) {
            let parsed = ITParse.comments(in: json)
            if !parsed.isEmpty {
                return (parsed, ITParse.feedContinuation(in: json),
                        ITParse.commentCount(in: json))
            }
        }
        let json = try await post("next", body: ["continuation": continuation])
        return (ITParse.comments(in: json), ITParse.feedContinuation(in: json),
                ITParse.commentCount(in: json))
    }

    // MARK: - チャンネル

    /// Cookie認証が実際に付く条件（performPostのMWEB分岐と一致させる）。
    /// 付いていない取得の登録状態はゲスト表示なので信用しない
    private var mwebCookieAuthApplied: Bool {
        // performPostと同じ判定。アクセストークンの有無で
        // 決めると、refreshだけ残っている状態でCookie認証の
        // 付かない取得を認証済みと誤認する
        Settings.hasCookies && !OAuth.isLoggedIn
    }

    /// チャンネル取得。Cookie認証付きが弾かれたらゲストで取り直す
    /// （登録状態が取れないだけで、ページ自体は開けるようにする。
    /// 認証エラーでチャンネルページが開けなくなる事故の再発防止）。
    /// 戻り値のBoolは登録状態を信用してよいか
    private func channelBrowse(body: [String: Any],
                               forceRefresh: Bool = false)
        async throws -> (json: [String: Any], cookieAuth: Bool) {
        do {
            let json = try await post("browse", body: body,
                                      lightweight: true,
                                      mwebCookieAuth: true,
                                      forceRefresh: forceRefresh)
            return (json, mwebCookieAuthApplied)
        } catch {
            let json = try await post("browse", body: body,
                                      lightweight: true,
                                      forceRefresh: forceRefresh)
            return (json, false)
        }
    }

    func channel(id: String, continuation: String? = nil,
                 forceRefresh: Bool = false) async throws -> ChannelPage {
        var body: [String: Any] = [:]
        if let continuation {
            body["continuation"] = continuation
        } else {
            body["browseId"] = id
            // 「動画」タブの params
            body["params"] = "EgZ2aWRlb3PyBgQKAjoA"
        }
        // 登録状態を取るためCookie認証を付ける（動画ページと同じ方式。
        // OAuthのみの場合は付かず、状態は不明として返す）
        var (json, cookieAuth) = try await channelBrowse(
            body: body, forceRefresh: forceRefresh)
        var page = ITParse.channelPage(in: json, channelID: id)
        // 動画タブで取れなければトップ（ホームタブ）で再試行
        if continuation == nil && page.videos.isEmpty {
            (json, cookieAuth) = try await channelBrowse(
                body: ["browseId": id], forceRefresh: forceRefresh)
            let retry = ITParse.channelPage(in: json, channelID: id)
            if !retry.videos.isEmpty || page.channel == nil {
                page = retry
            }
        }
        if !cookieAuth { page.isSubscribed = nil }
        return page
    }

    // MARK: - 通信

    private static let clientVersion = "2.20251101.00.00"
    private static let tvClientVersion = "7.20260213.00.00"
    private static let userAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.4 Safari/605.1.15"
    private static let mwebUserAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"

    /// authenticated=true の取得（登録チャンネル/履歴/通知/書き込み等）。
    /// OAuth トークン（TVクライアント発行）は WEB 文脈と組み合わせると
    /// 400 "request contain an invalid argument" になるため、
    /// 認証が要る取得は TVHTML5 文脈、公開フィードはゲスト WEB 文脈で送る。
    /// 読み取り系エンドポイントは短時間キャッシュ＋同時重複リクエスト合流。
    /// 再訪・タブ切替・先読みと表示の重なりで同じ1MB級応答を何度も取らないため。
    /// 鮮度トレードオフ: 最大TTL分だけ古い一覧/関連動画が出る（再生自体は別経路）。
    /// プレイリスト取得診断用に、直近の取得結果（HTTP状態・
    /// 応答サイズ・文脈・認証が実際に付いたか）をラベル別に
    /// 覚える。タイトル・ID・認証情報は含めない
    struct PostMeta {
        var status: Int
        var bytes: Int
        var context: String
        var authApplied: Bool
        var cacheHit: Bool = false
    }

    /// デバイスコードOAuth BearerをTVHTML5以外の文脈で
    /// 送るためのクライアント定義。実機診断（2026-12-22）で
    /// TVHTML5では自分のプレイリストは返るが別アカウントの
    /// 共有プレイリストが返らないことが確定したため、結果が
    /// 少ない時だけ他文脈でもbrowseを試す受け皿に使う。
    /// 文脈によっては400で弾かれる想定で、診断に残して次へ
    struct OAuthBrowseContext {
        var name: String
        var version: String
        var headerID: String
        var userAgent: String
        var host: String = "www.youtube.com"
        var browseIDs: [String] = [
            "FEplaylist_aggregation", "FElibrary",
        ]
        var extraClient: [String: Any] = [:]
    }

    /// 試す順はBearerが通りそうなTV系→モバイル系→WEB系。
    /// WEB_REMIXだけMusic用browseId（FEmusic_library_playlists）
    /// をmusic.youtube.comで叩く
    private static var oauthPlaylistContexts:
        [OAuthBrowseContext] {
        [
            OAuthBrowseContext(
                name: "ANDROID_TV", version: "2.16.032",
                headerID: "23",
                userAgent: "com.google.android.youtube.tv/2.16.032 (Linux; U; Android 12) gzip",
                extraClient: [
                    "osName": "Android", "osVersion": "12",
                    "androidSdkVersion": 31,
                ]),
            OAuthBrowseContext(
                name: "TVHTML5_SIMPLY", version: "1.0",
                headerID: "75",
                userAgent: "Mozilla/5.0 (ChromiumStylePlatform) Cobalt/25.lts.30.1034943-gold (unlike Gecko), Unknown_TV_Unknown_0/Unknown (Unknown, Unknown)"),
            OAuthBrowseContext(
                name: "ANDROID", version: "20.10.38",
                headerID: "3",
                userAgent: "com.google.android.youtube/20.10.38 (Linux; U; Android 14) gzip",
                extraClient: [
                    "osName": "Android", "osVersion": "14",
                    "androidSdkVersion": 34,
                ]),
            OAuthBrowseContext(
                name: "IOS", version: "21.03.1",
                headerID: "5",
                userAgent: "com.google.ios.youtube/21.03.1 (iPhone16,2; U; CPU iOS 18_2 like Mac OS X;)",
                extraClient: [
                    "deviceModel": "iPhone16,2",
                    "osName": "iOS", "osVersion": "18.2.22C152",
                ]),
            OAuthBrowseContext(
                name: "MWEB", version: clientVersion,
                headerID: "2", userAgent: mwebUserAgent,
                host: "m.youtube.com"),
            OAuthBrowseContext(
                name: "WEB_CREATOR",
                version: "1.20240101.00.00", headerID: "62",
                userAgent: "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Safari/537.36"),
            OAuthBrowseContext(
                name: "WEB", version: clientVersion,
                headerID: "1", userAgent: userAgent),
            OAuthBrowseContext(
                name: "WEB_REMIX",
                version: "1.20241202.01.00", headerID: "67",
                userAgent: userAgent,
                host: "music.youtube.com",
                browseIDs: ["FEmusic_library_playlists"]),
        ]
    }

    private static let postMetaLock = NSLock()
    private static var postMetas: [String: PostMeta] = [:]

    private static func recordPostMeta(_ label: String?,
                                       _ meta: PostMeta) {
        guard let label else { return }
        postMetaLock.lock()
        // continuation等で同じラベルへ複数回記録される場合は
        // サイズを合算し、状態・文脈・認証は最後のものを残す
        if var existing = postMetas[label] {
            existing.status = meta.status
            existing.bytes += meta.bytes
            existing.context = meta.context
            existing.authApplied = meta.authApplied
            existing.cacheHit = existing.cacheHit
                || meta.cacheHit
            postMetas[label] = existing
        } else {
            postMetas[label] = meta
        }
        postMetaLock.unlock()
    }

    private static func clearPostMetas(_ labels: [String]) {
        postMetaLock.lock()
        for label in labels { postMetas[label] = nil }
        postMetaLock.unlock()
    }

    private static func postMeta(_ label: String) -> PostMeta? {
        postMetaLock.lock()
        defer { postMetaLock.unlock() }
        return postMetas[label]
    }

    private static func recordCacheHit(_ label: String?,
                                       json: [String: Any]) {
        guard let label else { return }
        let bytes = (try? JSONSerialization.data(
            withJSONObject: json))?.count ?? 0
        postMetaLock.lock()
        if var meta = postMetas[label] {
            meta.cacheHit = true
            meta.bytes = bytes
            postMetas[label] = meta
        } else {
            postMetas[label] = PostMeta(
                status: 200, bytes: bytes, context: "cache",
                authApplied: false, cacheHit: true)
        }
        postMetaLock.unlock()
    }

    private func post(_ endpoint: String, body: [String: Any],
                      authenticated: Bool = false,
                      lightweight: Bool = false,
                      forceWebAuth: Bool = false,
                      mwebCookieAuth: Bool = false,
                      cacheTTL: TimeInterval? = nil,
                      forceRefresh: Bool = false,
                      diagnosticLabel: String? = nil,
                      oauthContext: OAuthBrowseContext? = nil,
                      resultTTL: (([String: Any]) -> TimeInterval)? = nil) async throws -> [String: Any] {
        var ttl: TimeInterval
        switch endpoint {
        case "search", "browse": ttl = 120
        case "next", "reel/reel_item_watch": ttl = 180
        case "guide", "account/account_menu": ttl = 600
        default: ttl = 0 // 書き込み系はキャッシュも合流もしない
        }
        if let cacheTTL { ttl = cacheTTL }
        guard ttl > 0 else {
            return try await performPost(endpoint, body: body,
                                         authenticated: authenticated,
                                         lightweight: lightweight,
                                         forceWebAuth: forceWebAuth,
                                         mwebCookieAuth: mwebCookieAuth,
                                         diagnosticLabel: diagnosticLabel,
                                         oauthContext: oauthContext)
        }
        let bodyData = (try? JSONSerialization.data(
            withJSONObject: body, options: [.sortedKeys])) ?? Data()
        // アカウント状態をキーに含める。含めないとログイン／
        // ログアウト／切替直後も最大TTL（guide・account_menuは
        // 600秒）だけ切替前の応答が返り、旧アカウント表示が残る
        let key = "\(Auth.responseCacheScope)|\(endpoint)|\(authenticated)|\(lightweight)|\(forceWebAuth)|\(mwebCookieAuth)|\(oauthContext?.name ?? "")|"
            + String(data: bodyData, encoding: .utf8)!
        // プル更新時はキャッシュを読まず取り直す。取得結果は
        // 下でキャッシュへ書き戻すので、直後の通常表示も
        // 古い応答に戻らない。判定と取得中登録はResponseCache
        // 側で原的に行い、同時呼び出しで取得が二重化したり、
        // 古い取得が新しいキャッシュを上書きしたりしない
        switch ResponseCache.shared.begin(
            key, forceRefresh: forceRefresh,
            makeTask: {
                Task<[String: Any], Error> {
                    try await performPost(
                        endpoint, body: body,
                        authenticated: authenticated,
                        lightweight: lightweight,
                        forceWebAuth: forceWebAuth,
                        mwebCookieAuth: mwebCookieAuth,
                        diagnosticLabel: diagnosticLabel,
                        oauthContext: oauthContext)
                }
            }) {
        case .hit(let json):
            Self.recordCacheHit(diagnosticLabel, json: json)
            return json
        case .join(let task):
            return try await task.value
        case .owner(let id, let task):
            do {
                let json = try await task.value
                // 空結果だけ短いTTLにする等の判定を呼び出し側に
                // 任せる（空のまま120〜600秒固定されないため）
                ResponseCache.shared.finish(
                    key, id: id, json: json,
                    ttl: resultTTL?(json) ?? ttl)
                return json
            } catch {
                ResponseCache.shared.fail(key, id: id)
                throw error
            }
        }
    }

    private func performPost(_ endpoint: String, body: [String: Any],
                             authenticated: Bool = false,
                             lightweight: Bool = false,
                             forceWebAuth: Bool = false,
                             mwebCookieAuth: Bool = false,
                             diagnosticLabel: String? = nil,
                             oauthContext: OAuthBrowseContext? = nil) async throws -> [String: Any] {
        // 応答visitorData保存用に、取得開始時のCookieアカウントを
        // 控える。取得中に切替わっていたら保存側で弾く
        let accountScope = Auth.cookieScope
        // OAuthログイン判定はrefresh tokenの有無（OAuth.isLoggedIn）。
        // アクセストークンが空・期限切れでもrefreshで更新できるため、
        // アクセスの有無で文脈を決めると「WEB文脈なのに更新後の
        // TV発行Bearerを付ける」食い違いが起きる
        let hasOAuth = OAuth.isLoggedIn
        let useTV = oauthContext == nil
            && hasOAuth && authenticated && !forceWebAuth
        // 公開読み取りはMWEB文脈が大幅に軽い（VM実測2026-12-14、wire/展開後）:
        // search 31KB/381KB vs WEB 88KB/1.31MB、channel動画タブ 25KB/416KB vs 132KB/1.44MB。
        let useMWEB = oauthContext == nil
            && lightweight && !authenticated
        // MWEB＋Cookie認証は接続先・Referer・SAPISIDHASHのoriginを
        // すべてm.youtube.comに揃える。www宛てにmのRefererと
        // wwwのX-Originを混ぜると "Origin doesn't match Host for
        // XD3" で弾かれる（チャンネルページで実機発生、2026-12-17）。
        // ゲストMWEBは従来通りwww宛て（認証が無ければ弾かれない）
        let mwebCookie = useMWEB && mwebCookieAuth && !hasOAuth
            && Settings.hasCookies
        let host = oauthContext?.host
            ?? (mwebCookie ? "m.youtube.com" : "www.youtube.com")
        guard let url = URL(string: "https://\(host)/youtubei/v1/\(endpoint)") else {
            throw APIError.badResponse
        }
        var request = AppNetwork.request(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // gzip圧縮を明示（URLSessionは通常自動付与するが、応答が1MB級なので保証する。
        // 実測: 検索応答 wire 85KB vs 無圧縮1.35MB）
        request.setValue("gzip, deflate, br", forHTTPHeaderField: "Accept-Encoding")
        if let oauthContext {
            request.setValue(oauthContext.userAgent,
                             forHTTPHeaderField: "User-Agent")
            request.setValue(oauthContext.headerID,
                             forHTTPHeaderField: "X-Youtube-Client-Name")
            request.setValue(oauthContext.version,
                             forHTTPHeaderField: "X-Youtube-Client-Version")
            request.setValue("https://\(host)/",
                             forHTTPHeaderField: "Referer")
            if oauthContext.name.hasPrefix("WEB")
                || oauthContext.name == "MWEB" {
                request.setValue("https://\(host)",
                                 forHTTPHeaderField: "Origin")
            }
        } else if useMWEB {
            request.setValue(Self.mwebUserAgent, forHTTPHeaderField: "User-Agent")
            request.setValue("2", forHTTPHeaderField: "X-Youtube-Client-Name")
            request.setValue(Self.clientVersion, forHTTPHeaderField: "X-Youtube-Client-Version")
            request.setValue("https://m.youtube.com/", forHTTPHeaderField: "Referer")
        } else if useTV {
            request.setValue("Mozilla/5.0(SMART-TV; Linux; Tizen 4.0.0.2) AppleWebkit/605.1.15 (KHTML, like Gecko) SamsungBrowser/9.2 TV Safari/605.1.15",
                             forHTTPHeaderField: "User-Agent")
            request.setValue("7", forHTTPHeaderField: "X-Youtube-Client-Name")
            request.setValue(Self.tvClientVersion, forHTTPHeaderField: "X-Youtube-Client-Version")
        } else {
            request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
            request.setValue("1", forHTTPHeaderField: "X-Youtube-Client-Name")
            request.setValue(Self.clientVersion, forHTTPHeaderField: "X-Youtube-Client-Version")
            request.setValue("https://www.youtube.com/", forHTTPHeaderField: "Referer")
            // 公式WEBと同じOrigin（末尾スラッシュ無し）。
            // SAPISIDHASHのoriginと揃える。書き込み系は
            // Origin不一致で弾かれることがある
            request.setValue("https://www.youtube.com",
                             forHTTPHeaderField: "Origin")
        }
        // visitorDataの文脈は、実際に認証が付いたかで決める。
        // Cookie保存済みでもSAPISIDが無ければゲスト扱い
        var authApplied = false
        if oauthContext != nil {
            // 他文脈でも認証はOAuth Bearerだけ。Cookie・
            // visitorDataは混ぜない（文脈違いで400になる場合は
            // 呼び出し側が診断に残して次の文脈へ進む）
            authApplied = await Auth.applyOAuth(to: &request)
        } else if useMWEB {
            // MWEB＋Cookie認証（動画ページ/コメント/チャンネル用）。
            // OAuthトークンはWEB/MWEB文脈と組み合わせると400になる
            // ため付けない。originは接続先のm.youtube.comに合わせる
            if mwebCookie {
                authApplied = Auth.applyCookie(
                    to: &request, origin: "https://m.youtube.com")
                request.setValue("https://m.youtube.com",
                                 forHTTPHeaderField: "Origin")
            }
        } else if useTV {
            // TVHTML5文脈はBearerだけ。トークン更新に失敗しても
            // Cookieへ落とさない（TV＋SAPISIDHASHは認証が
            // 通らない組み合わせ）。失敗時はゲストTVで送る
            authApplied = await Auth.applyOAuth(to: &request)
        } else if !hasOAuth || forceWebAuth {
            // WEB文脈はCookieだけ。TV発行Bearer＋WEB文脈は
            // 400になるため付けない。WEB文脈を強制する経路
            // （通知・Musicいいね再送等）でCookieが無い場合も、
            // Bearerで代用せずゲストWEBで送る
            authApplied = Auth.applyCookie(to: &request)
        }
        // OAuthログイン中の公開WEB取得（authenticated=false）は
        // 従来通りゲストで送り、Cookie側アカウントと混ぜない

        var client: [String: Any]
        if let oauthContext {
            client = [
                "clientName": oauthContext.name,
                "clientVersion": oauthContext.version,
                "hl": "ja",
                "gl": "JP",
            ]
            for (key, value) in oauthContext.extraClient {
                client[key] = value
            }
        } else if useMWEB {
            client = [
                "clientName": "MWEB",
                "clientVersion": Self.clientVersion,
                "hl": "ja",
                "gl": "JP",
            ]
            // 認証が付いた時だけアカウント用、無ければゲスト用。
            // アカウント用が無い場合の取得は、実際にアカウント
            // 経路を使うここでのみ行う
            let visitorData = authApplied
                ? await InnerTube.ensureVisitorData(account: true)
                : Settings.guestVisitorData
            if !visitorData.isEmpty {
                client["visitorData"] = visitorData
            }
        } else if useTV {
            client = [
                "clientName": "TVHTML5",
                "clientVersion": Self.tvClientVersion,
                "hl": "ja",
                "gl": "JP",
            ]
        } else {
            client = [
                "clientName": "WEB",
                "clientVersion": Self.clientVersion,
                "hl": "ja",
                "gl": "JP",
            ]
            // 公式WEBは認証時もvisitorDataを併送する。forceWebAuth
            // （通知取得）ではそれに合わせ、通常の認証取得では従来通り外す。
            // 付ける場合は認証の実適用で文脈を分ける
            if !hasOAuth || forceWebAuth {
                let visitorData = authApplied
                    ? await InnerTube.ensureVisitorData(account: true)
                    : Settings.guestVisitorData
                if !visitorData.isEmpty {
                    client["visitorData"] = visitorData
                }
            }
        }
        var payload = body
        payload["context"] = [
            "client": client,
            "user": ["lockedSafetyMode": false],
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: payload)

        let contextName = oauthContext?.name
            ?? (useTV ? "TVHTML5"
                : (useMWEB ? "MWEB" : "WEB"))
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await AppNetwork.session.data(for: request)
        } catch {
            Self.recordPostMeta(diagnosticLabel, PostMeta(
                status: 0, bytes: 0, context: contextName,
                authApplied: authApplied))
            throw APIError.network(error.localizedDescription)
        }
        Self.recordPostMeta(diagnosticLabel, PostMeta(
            status: (response as? HTTPURLResponse)?.statusCode ?? 0,
            bytes: data.count, context: contextName,
            authApplied: authApplied))

        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]

        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            let message = ((json?["error"] as? [String: Any])?["message"] as? String)
            throw APIError.http(http.statusCode, message.map { "\(endpoint): \($0)" })
        }
        guard let json else { throw APIError.badResponse }

        // 応答のvisitorDataは取得文脈に一致する側だけへ、
        // 空の場合のみ保存する（各文脈で最初に取得した1つを
        // 使い続ける。応答のたびに上書きすると同一IPから大量の
        // 別visitorに見え、bot判定やPO Tokenの束縛ずれの原因に
        // なる）。TV＋OAuth応答では保存しない
        if !useTV, oauthContext == nil,
           let visitor = (json["responseContext"]
               as? [String: Any])?["visitorData"] as? String {
            Settings.storeVisitorDataIfEmpty(
                visitor, account: authApplied,
                expectedAccountScope: authApplied
                    ? accountScope : nil)
        }
        return json
    }
}

// MARK: - パース（防御的 JSON 走査）

enum ITParse {

    typealias JDict = [String: Any]

    // MARK: 基本ヘルパー

    static func dict(_ value: Any?) -> JDict? { value as? JDict }
    static func array(_ value: Any?) -> [Any] { (value as? [Any]) ?? [] }
    static func string(_ value: Any?) -> String? { value as? String }

    /// InnerTube のテキスト表現（simpleText / runs / content / 素の文字列）を平文化
    static func text(_ node: Any?) -> String? {
        if let s = node as? String { return s.isEmpty ? nil : s }
        guard let d = dict(node) else { return nil }
        if let s = string(d["simpleText"]), !s.isEmpty { return s }
        if let s = string(d["content"]), !s.isEmpty { return s }
        if let runs = d["runs"] as? [Any] {
            let joined = runs.compactMap { string(dict($0)?["text"]) }.joined()
            if !joined.isEmpty { return joined }
        }
        if let label = string(dict(dict(d["accessibility"])?["accessibilityData"])?["label"]),
           !label.isEmpty {
            return label
        }
        return nil
    }

    /// サブツリーから指定キーの最初の値を探す
    static func findValue(in node: Any?, key: String) -> Any? {
        if let d = dict(node) {
            if let v = d[key] { return v }
            for value in d.values {
                if let found = findValue(in: value, key: key) { return found }
            }
        } else if let a = node as? [Any] {
            for value in a {
                if let found = findValue(in: value, key: key) { return found }
            }
        }
        return nil
    }

    static func findText(in node: Any?, key: String) -> String? {
        text(findValue(in: node, key: key))
    }

    /// サブツリー内の全辞書を走査
    static func walk(_ node: Any?, _ visit: (JDict) -> Void) {
        if let d = dict(node) {
            visit(d)
            for value in d.values { walk(value, visit) }
        } else if let a = node as? [Any] {
            for value in a { walk(value, visit) }
        }
    }

    /// 早期終了付き走査。visit が true を返したら打ち切る。
    /// 見つけた後も全走査していた channelID 取得等で使う
    /// （カードごとにレンダラー全体を歩いていた）。
    @discardableResult
    static func walkUntil(_ node: Any?, _ visit: (JDict) -> Bool) -> Bool {
        if let d = dict(node) {
            if visit(d) { return true }
            for value in d.values {
                if walkUntil(value, visit) { return true }
            }
        } else if let a = node as? [Any] {
            for value in a {
                if walkUntil(value, visit) { return true }
            }
        }
        return false
    }

    /// thumbnails / sources 配列から最大幅のURL
    static func imageURL(_ node: Any?) -> URL? {
        var candidates: [JDict] = []
        if let d = dict(node) {
            for key in ["thumbnails", "sources"] {
                candidates += array(d[key]).compactMap { dict($0) }
            }
            if candidates.isEmpty, string(d["url"]) != nil {
                candidates = [d]
            }
        } else if let a = node as? [Any] {
            candidates = a.compactMap { dict($0) }
        }
        // 最大幅のものを選ぶ。MWEB応答のサムネイル候補は最大でも
        // 686幅しか無く（2026-12-14 VM実測）、カード幅約390pt×3倍
        // Retinaではぼやけるため、i.ytimg.com/vi/ 形式は
        // maxresdefault(1280x720、約63KB)へ書き換える。
        // 存在しない動画では取得側が sddefault→hqdefault へ落とす。
        // 1280幅以下で最大のもの（無ければ最小）。ソートせず1回走査
        var best: JDict?
        var smallest: JDict?
        for candidate in candidates {
            let width = (candidate["width"] as? Int) ?? 0
            if width <= 1280,
               width >= ((best?["width"] as? Int) ?? -1) { best = candidate }
            if smallest == nil
                || width < ((smallest?["width"] as? Int) ?? Int.max) {
                smallest = candidate
            }
        }
        guard var urlText = string((best ?? smallest)?["url"]) else { return nil }
        if urlText.hasPrefix("//") { urlText = "https:" + urlText }
        if urlText.contains("i.ytimg.com/vi/") {
            for name in ["hqdefault", "mqdefault", "sddefault",
                         "hq720", "default"] {
                if let range = urlText.range(of: "/\(name).jpg") {
                    urlText.replaceSubrange(range, with: "/maxresdefault.jpg")
                    break
                }
            }
        }
        return URL(string: urlText)
    }

    /// ショート用サムネイル。応答内の候補は横長（16:9）画像を
    /// 拾うことがあり、全画面fillで敷くと縦動画と拡大率・中心が
    /// 合わず、再生開始の瞬間に位置がずれて見える。縦長（9:16）の
    /// oardefaultを使い、無い動画は取得側が横長へ落とす
    /// （ImageCacheのフォールバック）
    static func shortsThumbnailURL(videoID: String) -> URL? {
        URL(string: "https://i.ytimg.com/vi/\(videoID)/oardefault.jpg")
    }

    /// ショート再生開始前の静止画用。oar1は縦長の開始付近
    /// フレームで、カバー画像（oardefault）より0秒目に近いため、
    /// スワイプで次が覗いた時や再生開始の差し替えで絵が跳ねにくい。
    /// 無い動画は取得側がoardefault→横長へ落とす
    /// （ImageCacheのフォールバック）
    static func shortsFirstFrameURL(videoID: String) -> URL? {
        URL(string: "https://i.ytimg.com/vi/\(videoID)/oar1.jpg")
    }

    /// "12:34" / "1:02:03" -> 秒
    static func parseDurationText(_ text: String?) -> Int? {
        guard let text else { return nil }
        let parts = text.split(separator: ":").compactMap { Int($0) }
        guard parts.count == 2 || parts.count == 3 else { return nil }
        return parts.reduce(0) { $0 * 60 + $1 }
    }

    /// runs 内の browseEndpoint からチャンネルID（UC...）を取る
    static func channelID(in node: Any?) -> String? {
        var found: String?
        walkUntil(node) { d in
            if let browse = dict(d["browseEndpoint"]),
               let id = string(browse["browseId"]), id.hasPrefix("UC") {
                found = id
            } else if let id = string(d["channelId"]) ?? string(d["browseId"]),
                      id.hasPrefix("UC") {
                found = id
            }
            return found != nil
        }
        return found
    }

    static func isValidChannelID(_ id: String) -> Bool {
        id.hasPrefix("UC") && id.count >= 20
    }

    // MARK: 動画リスト収集

    static func videos(in json: JDict) -> [VideoItem] {
        feedVideos(in: json).videos
    }

    /// 動画一覧と continuation を1回の走査で取る。
    /// 以前は videos() と feedContinuation() で応答全体を2回歩いていた。
    static func feedVideos(in json: JDict)
        -> (videos: [VideoItem], continuation: String?) {
        var result: [VideoItem] = []
        var seen = Set<String>()
        var continuation: String?
        var fallback: String?
        collectVideos(node: json, into: &result, seen: &seen,
                      continuation: &continuation, fallback: &fallback)
        return (result, continuation ?? fallback)
    }

    /// continuation トークンの拾い方（feedContinuation と同じ優先順位:
    /// 標準形式の最後のもの、無ければ変形形式の最初のもの）
    private static func captureContinuation(_ d: JDict,
                                            continuation: inout String?,
                                            fallback: inout String?) {
        if let item = dict(d["continuationItemRenderer"]),
           let endpoint = dict(item["continuationEndpoint"]),
           let command = dict(endpoint["continuationCommand"]),
           let t = string(command["token"]) {
            continuation = t
            return
        }
        guard fallback == nil else { return }
        if let command = dict(d["continuationCommand"]),
           let t = string(command["token"]) {
            fallback = t
            return
        }
        for key in ["nextContinuationData", "reloadContinuationData"] {
            if let data = dict(d[key]),
               let t = string(data["continuation"]) {
                fallback = t
                return
            }
        }
    }

    private static func collectVideos(node: Any?, into result: inout [VideoItem],
                                      seen: inout Set<String>,
                                      continuation: inout String?,
                                      fallback: inout String?) {
        if let d = dict(node) {
            captureContinuation(d, continuation: &continuation,
                                fallback: &fallback)
            for key in ["videoRenderer", "compactVideoRenderer",
                        "gridVideoRenderer", "playlistVideoRenderer",
                        "videoWithContextRenderer"] {
                if let renderer = dict(d[key]) {
                    if let video = parseVideoRenderer(renderer), !seen.contains(video.id) {
                        seen.insert(video.id)
                        result.append(video)
                    }
                    return // レンダラー内部は再帰しない
                }
            }
            if let tile = dict(d["tileRenderer"]) {
                if let video = parseTile(tile), !seen.contains(video.id) {
                    seen.insert(video.id)
                    result.append(video)
                }
                return
            }
            if let lockup = dict(d["lockupViewModel"]) {
                if let video = parseLockup(lockup), !seen.contains(video.id) {
                    seen.insert(video.id)
                    result.append(video)
                }
                return
            }
            for value in d.values {
                collectVideos(node: value, into: &result, seen: &seen,
                              continuation: &continuation, fallback: &fallback)
            }
        } else if let a = node as? [Any] {
            for value in a {
                collectVideos(node: value, into: &result, seen: &seen,
                              continuation: &continuation, fallback: &fallback)
            }
        }
    }

    private static func parseVideoRenderer(_ r: JDict) -> VideoItem? {
        guard let videoID = string(r["videoId"]), !videoID.isEmpty else { return nil }
        // MWEB形式は title ではなく headline
        let title = text(r["title"]) ?? text(r["headline"]) ?? ""
        let ownerNode = r["ownerText"] ?? r["shortBylineText"] ?? r["longBylineText"]
        let channelTitle = text(ownerNode) ?? ""
        // ownerTextに無い場合はレンダラー全体から拾う
        // （MWEBのchannelThumbnail内navigationEndpoint等）
        let channelID = channelID(in: ownerNode) ?? channelID(in: r) ?? ""
        // MWEB形式は channelThumbnail にアバターが直接入る（別途取得が不要になる）
        let avatarNode = findValue(in: r["channelThumbnailSupportedRenderers"],
                                   key: "thumbnail")
            ?? findValue(in: r["channelThumbnail"], key: "thumbnail")
            ?? r["channelThumbnail"]
        let durationText = text(r["lengthText"])
        let viewText = text(r["viewCountText"]) ?? text(r["shortViewCountText"])

        var isLive = false
        for badge in array(r["badges"]) {
            if let label = string(dict(dict(badge)?["metadataBadgeRenderer"])?["label"]),
               label.contains("ライブ") || label.uppercased().contains("LIVE") {
                isLive = true
            }
        }
        walk(r["thumbnailOverlays"]) { d in
            if let status = dict(d["thumbnailOverlayTimeStatusRenderer"]) {
                if string(status["style"]) == "LIVE" { isLive = true }
                if let t = text(status["text"]),
                   t.contains("ライブ") || t.uppercased().contains("LIVE") {
                    isLive = true
                }
            }
        }
        if let viewText, viewText.contains("視聴中") { isLive = true }

        return VideoItem(
            id: videoID,
            title: title,
            channelID: channelID,
            channelTitle: channelTitle,
            thumbnailURL: imageURL(r["thumbnail"]),
            channelAvatarURL: imageURL(avatarNode),
            publishedText: text(r["publishedTimeText"])
                ?? text(r["publishedTime"]) ?? text(r["relativeDateText"]),
            viewCountText: viewText,
            durationSeconds: parseDurationText(durationText),
            durationText: durationText,
            isLive: isLive,
            // 再生リスト項目の削除用ID。直下に無い形式では
            // メニューの削除エンドポイント内から拾う
            playlistSetVideoID: string(r["setVideoId"])
                ?? string(findValue(in: r["menu"], key: "setVideoId"))
        )
    }


    /// TVHTML5 文脈の tileRenderer（登録チャンネル/履歴等）
    private static func parseTile(_ r: JDict) -> VideoItem? {
        let contentType = string(r["contentType"]) ?? ""
        guard contentType.isEmpty || contentType.contains("VIDEO") else { return nil }
        var videoID = string(r["contentId"]) ?? ""
        if videoID.count != 11 {
            if let watch = findValue(in: r["onSelectCommand"], key: "watchEndpoint") as? JDict,
               let id = string(watch["videoId"]) {
                videoID = id
            }
        }
        guard videoID.count == 11 else { return nil }
        let header = dict(r["header"]) ?? [:]
        let metadata = dict(dict(r["metadata"])?["tileMetadataRenderer"]) ?? [:]
        // メタ行: 1行目=チャンネル名、2行目=再生数・投稿時期など
        var channelTitle = ""
        var metaParts: [String] = []
        let lines = array(metadata["lines"])
        for (index, line) in lines.enumerated() {
            guard let renderer = dict(dict(line)?["lineRenderer"]) else { continue }
            // lineRenderer > items[] > lineItemRenderer > text の形と
            // simpleText 直下の形の両方から部品テキストを集める
            var texts: [String] = []
            for item in array(renderer["items"]) {
                if let t = findText(in: item, key: "simpleText")
                    ?? findText(in: item, key: "text") {
                    texts.append(t)
                }
            }
            if texts.isEmpty, let t = findText(in: renderer, key: "simpleText") {
                texts = [t]
            }
            if index == 0 {
                channelTitle = texts.first ?? ""
            } else {
                metaParts.append(contentsOf: texts)
            }
        }
        // 「146万回視聴 • 3日前」のような結合行も部品に割る
        let splitParts = metaParts.flatMap {
            $0.components(separatedBy: CharacterSet(charactersIn: "•・"))
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
        }
        let metaLine = splitParts.joined(separator: " ")
        let tileViewText = splitParts.first {
            $0.contains("回視聴") || $0.contains("視聴中")
        }
        let tilePublishedText = splitParts.first {
            $0.hasSuffix("前") || $0.contains("配信") || $0.contains("公開")
        }
        let durationText = findText(in: header["thumbnailOverlays"], key: "simpleText")
        let isLive = metaLine.contains("視聴中")
            || (findText(in: header["thumbnailOverlays"], key: "style") == "LIVE")
        return VideoItem(
            id: videoID,
            title: text(metadata["title"]) ?? "",
            channelID: channelID(in: r) ?? "",
            channelTitle: channelTitle,
            thumbnailURL: imageURL(findValue(in: header, key: "thumbnail"))
                ?? URL(string: "https://i.ytimg.com/vi/\(videoID)/maxresdefault.jpg"),
            channelAvatarURL: nil,
            publishedText: tilePublishedText
                ?? (metaLine.isEmpty || tileViewText != nil ? nil : metaLine),
            viewCountText: tileViewText,
            durationSeconds: parseDurationText(durationText),
            durationText: durationText,
            isLive: isLive
        )
    }

    /// 新形式 lockupViewModel（ホームフィードで多用される）
    private static func parseLockup(_ r: JDict) -> VideoItem? {
        let contentType = string(r["contentType"]) ?? ""
        guard contentType.isEmpty || contentType.contains("VIDEO") else { return nil }
        guard let videoID = string(r["contentId"]), videoID.count == 11 else { return nil }

        let metadata = dict(dict(r["metadata"])?["lockupMetadataViewModel"])
        let title = text(metadata?["title"]) ?? ""

        // メタ行の部品テキスト（チャンネル名 / 再生数 / 投稿時期 など）
        var parts: [String] = []
        walk(metadata?["metadata"]) { d in
            if let partText = text(d["text"]) {
                parts.append(partText)
            }
        }
        // 重複とタイトル混入を除去
        var uniqueParts: [String] = []
        for part in parts where part != title && !uniqueParts.contains(part) {
            uniqueParts.append(part)
        }
        let viewText = uniqueParts.first { $0.contains("回視聴") || $0.contains("視聴中") }
        let publishedText = uniqueParts.first {
            $0.hasSuffix("前") || $0.contains("配信") || $0.contains("公開")
        }
        // チャンネル行が無い形式（チャンネルページ等）では再生数を
        // チャンネル名にしない
        let channelTitle = uniqueParts.first {
            $0 != viewText && $0 != publishedText
        } ?? ""

        // サムネイルと長さバッジ
        let thumbnailNode = findValue(in: r["contentImage"], key: "image")
        var durationText: String?
        var isLive = false
        walk(r["contentImage"]) { d in
            if let badge = dict(d["thumbnailBadgeViewModel"]),
               let badgeText = string(badge["text"]) {
                if parseDurationText(badgeText) != nil {
                    durationText = badgeText
                } else if badgeText.contains("ライブ")
                            || badgeText.uppercased().contains("LIVE") {
                    isLive = true
                }
            }
        }
        if let viewText, viewText.contains("視聴中") { isLive = true }

        // チャンネルアバターとID
        let avatarNode = findValue(in: metadata?["image"], key: "image")
        let channelID = channelID(in: metadata) ?? ""

        return VideoItem(
            id: videoID,
            title: title,
            channelID: channelID,
            channelTitle: channelTitle,
            thumbnailURL: imageURL(thumbnailNode),
            channelAvatarURL: imageURL(avatarNode),
            publishedText: publishedText,
            viewCountText: viewText,
            durationSeconds: parseDurationText(durationText),
            durationText: durationText,
            isLive: isLive
        )
    }

    /// フィード末尾の continuation トークン（最後のものを採用）
    static func feedContinuation(in json: JDict) -> String? {
        var token: String?
        walk(json) { d in
            // 標準: continuationItemRenderer > continuationEndpoint > continuationCommand
            if let item = dict(d["continuationItemRenderer"]),
               let endpoint = dict(item["continuationEndpoint"]),
               let command = dict(endpoint["continuationCommand"]),
               let t = string(command["token"]) {
                token = t
            }
            // TV等の変形: continuationCommand 直下
            if token == nil,
               let command = dict(d["continuationCommand"]),
               let t = string(command["token"]) {
                token = t
            }
            // 旧形式: nextContinuationData / reloadContinuationData
            if token == nil {
                for key in ["nextContinuationData", "reloadContinuationData"] {
                    if let data = dict(d[key]),
                       let t = string(data["continuation"]) {
                        token = t
                    }
                }
            }
        }
        return token
    }

    // MARK: 動画ページ（next）

    static func watchPage(in json: JDict, videoID: String) -> WatchPage {
        let primary = dict(findValue(in: json, key: "videoPrimaryInfoRenderer"))
        let secondary = dict(findValue(in: json, key: "videoSecondaryInfoRenderer"))
        let owner = dict(findValue(in: secondary, key: "videoOwnerRenderer"))

        var video: VideoItem?
        if let primary {
            let viewNode = findValue(in: primary, key: "videoViewCountRenderer")
            let viewText = text(dict(viewNode)?["viewCount"])
                ?? text(dict(viewNode)?["shortViewCount"])
            let description = findText(in: secondary, key: "attributedDescriptionBodyText")
                ?? text(secondary?["description"])
                ?? findText(in: json, key: "attributedDescriptionBodyText")
                ?? ""
            video = VideoItem(
                id: videoID,
                title: text(primary["title"]) ?? "",
                channelID: channelID(in: owner) ?? "",
                channelTitle: text(owner?["title"]) ?? "",
                channelAvatarURL: imageURL(owner?["thumbnail"]),
                publishedText: text(primary["dateText"]) ?? text(primary["relativeDateText"]),
                viewCountText: viewText,
                likeCountText: likeCountText(in: primary),
                descriptionText: description
            )
        }

        var channel: ChannelItem?
        if let owner {
            channel = ChannelItem(
                id: channelID(in: owner) ?? "",
                title: text(owner["title"]) ?? "",
                descriptionText: "",
                avatarURL: imageURL(owner["thumbnail"]),
                bannerURL: nil,
                subscriberText: text(owner["subscriberCountText"])
            )
        }

        // MWEB形式（videoPrimaryInfoRenderer等が無い）。
        // VM実測2026-12-15の形状: videoMetadataViewModel（タイトル・
        // 再生数・投稿時期）、channelBarHeaderViewModel（チャンネル名・
        // 登録者数・アバター・チャンネルID）、説明は
        // attributedDescriptionBodyText、いいね数はfactoid
        if video == nil,
           let metadata = dict(findValue(in: json,
                                         key: "videoMetadataViewModel")) {
            let subtitle = dict(findValue(in: metadata,
                                          key: "videoSubtitleViewModel"))
            let header = dict(findValue(in: json,
                                        key: "channelBarHeaderViewModel"))
            let avatarNode = findValue(in: header?["avatar"], key: "image")
            let factoid = dict(findValue(in: json,
                                         key: "factoidIfIndifferent"))
            let likeText = text(dict(dict(factoid?["factoidRenderer"])?["value"]))
            video = VideoItem(
                id: videoID,
                title: text(metadata["title"]) ?? "",
                channelID: channelID(in: header) ?? "",
                channelTitle: text(header?["title"]) ?? "",
                channelAvatarURL: smallAvatarURL(imageURL(avatarNode)),
                publishedText: text(subtitle?["date"]),
                viewCountText: text(subtitle?["viewCount"]),
                likeCountText: likeText,
                descriptionText: findText(
                    in: json, key: "attributedDescriptionBodyText") ?? ""
            )
            if channel == nil, let header {
                channel = ChannelItem(
                    id: channelID(in: header) ?? "",
                    title: text(header["title"]) ?? "",
                    descriptionText: "",
                    avatarURL: smallAvatarURL(imageURL(avatarNode)),
                    bannerURL: nil,
                    subscriberText: text(header["subtitle"]).map {
                        Lf("チャンネル登録者数 %@人", "\($0)")
                    }
                )
            }
        }

        // 関連動画（secondaryResults 配下を優先、無ければ全体から自分以外）
        var upNext: [VideoItem] = []
        if let secondaryResults = findValue(in: json, key: "secondaryResults") {
            var seen = Set<String>()
            var ignoredContinuation: String?
            var ignoredFallback: String?
            collectVideos(node: secondaryResults, into: &upNext, seen: &seen,
                          continuation: &ignoredContinuation,
                          fallback: &ignoredFallback)
        }
        if upNext.isEmpty {
            // MWEB形式: related-itemsセクション配下を順序通りに取る
            // （全体走査だと辞書の順序で関連動画の並びが崩れる）
            var seen = Set<String>()
            var ignoredContinuation: String?
            var ignoredFallback: String?
            walk(json) { d in
                guard let section = dict(d["itemSectionRenderer"]),
                      string(section["sectionIdentifier"])
                        == "related-items" else { return }
                collectVideos(node: section["contents"], into: &upNext,
                              seen: &seen,
                              continuation: &ignoredContinuation,
                              fallback: &ignoredFallback)
            }
            upNext = upNext.filter { $0.id != videoID }
        }
        if upNext.isEmpty {
            upNext = videos(in: json).filter { $0.id != videoID }
        } else {
            upNext = upNext.filter { $0.id != videoID }
        }

        // コメント数（見出しテキストから数字だけ拾う。
        // MWEBのwatch応答には無いためコメント取得時に補う）
        if video != nil {
            video?.commentCount = commentCount(in: json)
        }

        let chat = liveChatInfo(in: json)
        return WatchPage(video: video, channel: channel, upNext: upNext,
                         commentsContinuation: commentsToken(in: json),
                         commentsTimedContinuation: timedCommentsToken(in: json),
                         isSubscribed: subscribedState(in: json) ?? false,
                         likeState: likeState(in: json),
                         createCommentParams: findText(in: json, key: "createCommentParams"),
                         liveChatContinuation: chat.continuation,
                         liveChatTopContinuation: chat.top,
                         liveChatAllContinuation: chat.all,
                         liveChatStartsWithTop: chat.startsWithTop,
                         liveChatSendParams: chat.sendParams,
                         liveChatIsReplay: chat.isReplay)
    }

    /// コメント数（commentsHeaderRendererのcountTextから）
    static func commentCount(in json: JDict) -> Int64? {
        guard let header = findValue(in: json,
                                     key: "commentsHeaderRenderer"),
              let headerText = findText(in: header, key: "countText")
        else { return nil }
        let digits = headerText.filter { $0.isNumber }
        return Int64(digits)
    }

    /// ショートのコメント数（reel_item_watch応答のコメントボタンから）。
    /// accessibilityText「5,450 件のコメントを表示」の数字を拾う。
    /// titleは短縮表記（「1.2万」等）の可能性があるため使わない
    static func shortsCommentCount(in json: JDict) -> Int64? {
        var count: Int64?
        walk(json) { d in
            guard count == nil,
                  string(d["accessibilityId"]) == "id.reel_comment_button",
                  let label = string(d["accessibilityText"])
            else { return }
            let digits = label.filter { $0.isNumber }
            count = Int64(digits)
        }
        return count
    }

    /// ショートのいいね数（reel_item_watch応答のいいねボタンから）。
    /// titleが表示用表記（「5408」「2.7万」等、VM実測2026-12-17）
    static func shortsLikeCountText(in json: JDict) -> String? {
        var title: String?
        walk(json) { d in
            guard title == nil,
                  string(d["accessibilityId"]) == "id.reel_like_button",
                  let value = string(d["title"]), !value.isEmpty
            else { return }
            title = value
        }
        return title
    }

    /// ショートの音源情報。曲名・サムネイルは
    /// pivotButtonViewModel、一覧用トークンは
    /// engagement-panel-shorts-audio-pivot パネル内の
    /// continuationItemRenderer から取る
    /// （VM実測2026-12-19: WEB文脈reel_item_watch応答。
    /// browse継続でshortsLockupViewModel一覧が返る）。
    /// 形状が合わなければnil（呼び出し側でWeb表示へ落とす）
    static func shortsAudioInfo(in json: JDict) -> ShortsAudioInfo? {
        guard let pivot = dict(findValue(in: json,
                                         key: "pivotButtonViewModel"))
        else { return nil }
        let title = text(pivot["soundAttributionTitle"]) ?? L("オリジナル音源")
        var continuation: String?
        walk(json["engagementPanels"]) { d in
            guard continuation == nil,
                  let panel = dict(d["engagementPanelSectionListRenderer"]),
                  string(panel["targetId"])
                    == "engagement-panel-shorts-audio-pivot"
            else { return }
            continuation = feedContinuation(in: panel)
        }
        return ShortsAudioInfo(title: title,
                               thumbnailURL: imageURL(pivot["thumbnail"]),
                               continuation: continuation)
    }

    /// ライブチャットの継続トークン・表示モード切替トークン・
    /// 投稿用パラメータを liveChatRenderer からまとめて読む。
    /// 形状が合わない部分は nil のまま劣化させる
    private static func liveChatInfo(in json: JDict)
        -> (continuation: String?, top: String?, all: String?,
            startsWithTop: Bool?, sendParams: String?,
            isReplay: Bool) {
        guard let renderer = dict(findValue(in: json, key: "liveChatRenderer")) else {
            return (nil, nil, nil, nil, nil, false)
        }
        var top: String?
        var all: String?
        var startsWithTop: Bool?
        // ヘッダーの表示モードメニュー（トップチャット／すべてのチャット）
        walk(renderer) { d in
            guard let item = dict(d["sortFilterSubMenuItemRenderer"]),
                  let title = text(item["title"]),
                  let token = findText(in: item, key: "continuation")
            else { return }
            let isTop = title.contains("トップ") || title.contains("Top")
            let isAll = title.contains("すべて") || title.contains("All")
                || title.contains("ライブチャット")
                || title.contains("Live chat")
            if isTop, top == nil { top = token }
            if isAll, !isTop, all == nil { all = token }
            if item["selected"] as? Bool == true {
                if isTop { startsWithTop = true }
                if isAll, !isTop { startsWithTop = false }
            }
        }
        var sendParams: String?
        if let endpoint = dict(findValue(
            in: renderer, key: "sendLiveChatMessageEndpoint")) {
            sendParams = string(endpoint["params"])
        }
        return (findText(in: renderer, key: "continuation"),
                top, all, startsWithTop, sendParams,
                renderer["isReplay"] as? Bool ?? false)
    }

    /// subscribeButtonRenderer の subscribed フラグ。
    /// ボタン自体が見つからなければ nil（不明）
    private static func subscribedState(in json: JDict) -> Bool? {
        if let button = dict(findValue(in: json, key: "subscribeButtonRenderer")),
           let subscribed = button["subscribed"] as? Bool {
            return subscribed
        }
        // MWEB形式: subscribeButtonViewModel > subscribeState.subscribed
        if let state = dict(findValue(in: json, key: "subscribeState")),
           let subscribed = state["subscribed"] as? Bool {
            return subscribed
        }
        return nil
    }

    /// いいね状態（新形式 toggleButtonViewModel の isToggled をベストエフォートで読む）
    private static func likeState(in json: JDict) -> Int {
        guard let likeButton = findValue(in: json, key: "likeButtonViewModel") else {
            return 0
        }
        var toggled: Bool?
        walk(likeButton) { d in
            if toggled == nil, let value = d["isToggled"] as? Bool {
                toggled = value
            }
        }
        return (toggled == true) ? 1 : 0
    }

    /// コメント並び替えメニューから「時刻に合わせて」のトークンを探す
    private static func timedCommentsToken(in json: JDict) -> String? {
        var token: String?
        walk(json) { d in
            if token != nil { return }
            guard let item = dict(d["sortFilterSubMenuItemRenderer"]) else { return }
            let title = text(item["title"]) ?? ""
            if title.contains("時刻") || title.lowercased().contains("timestamp") {
                token = feedContinuation(in: item)
                    ?? string(dict(dict(item["serviceEndpoint"])?["continuationCommand"])?["token"])
            }
        }
        return token
    }

    private static func likeCountText(in primary: JDict) -> String? {
        // 新形式: likeButtonViewModel 配下の buttonViewModel.title
        if let likeButton = findValue(in: primary, key: "likeButtonViewModel"),
           let title = findText(in: likeButton, key: "title"),
           !title.isEmpty {
            return title
        }
        // 旧形式: segmentedLikeDislikeButtonRenderer の defaultText
        if let segmented = findValue(in: primary, key: "segmentedLikeDislikeButtonRenderer"),
           let defaultText = findText(in: segmented, key: "defaultText") {
            return defaultText
        }
        return nil
    }

    private static func commentsToken(in json: JDict) -> String? {
        var token: String?
        walk(json) { d in
            if token != nil { return }
            // コメント用 itemSectionRenderer
            if let section = dict(d["itemSectionRenderer"]),
               let identifier = string(section["sectionIdentifier"]),
               identifier.contains("comment") {
                token = feedContinuation(in: section)
                return
            }
            // engagement panel 形式
            if let panel = dict(d["engagementPanelSectionListRenderer"]),
               let target = string(panel["targetId"]),
               target.contains("comment") {
                token = feedContinuation(in: panel)
            }
        }
        return token
    }

    // MARK: コメント

    static func comments(in json: JDict) -> [CommentItem] {
        var result: [CommentItem] = []
        var seen = Set<String>()

        // commentThreadRenderer（返信数テキスト付き）
        walk(json) { d in
            guard let thread = dict(d["commentThreadRenderer"]) else { return }
            let commentNode = findValue(in: thread["comment"], key: "commentRenderer")
            guard let renderer = dict(commentNode),
                  let comment = parseCommentRenderer(renderer),
                  !seen.contains(comment.id) else { return }
            var item = comment
            if let viewReplies = findValue(in: thread["replies"], key: "viewReplies"),
               let replyText = findText(in: viewReplies, key: "text") {
                item.replyCountText = replyText
            }
            item.repliesToken = repliesToken(in: thread)
            seen.insert(item.id)
            result.append(item)
        }
        if !result.isEmpty { return result }

        // 単体の commentRenderer
        walk(json) { d in
            guard let renderer = dict(d["commentRenderer"]),
                  let comment = parseCommentRenderer(renderer),
                  !seen.contains(comment.id) else { return }
            seen.insert(comment.id)
            result.append(comment)
        }
        if !result.isEmpty { return result }

        // 新形式: entity payload
        walk(json) { d in
            guard let payload = dict(d["commentEntityPayload"]),
                  let comment = parseCommentEntity(payload),
                  !seen.contains(comment.id) else { return }
            seen.insert(comment.id)
            result.append(comment)
        }
        return result
    }

    /// 返信一覧の継続トークン。commentRepliesRenderer.contents の
    /// continuationItemRenderer を優先し、無ければ viewReplies ボタン
    /// 配下のトークンを使う（hideReplies 側を拾わないよう範囲を絞る）
    private static func repliesToken(in thread: JDict) -> String? {
        if let renderer = dict(findValue(in: thread["replies"],
                                         key: "commentRepliesRenderer")),
           let contents = renderer["contents"] {
            var token: String?
            walk(contents) { d in
                guard token == nil,
                      let item = dict(d["continuationItemRenderer"]),
                      let endpoint = dict(item["continuationEndpoint"]),
                      let command = dict(endpoint["continuationCommand"])
                else { return }
                token = string(command["token"])
            }
            if let token { return token }
        }
        if let viewReplies = findValue(in: thread["replies"],
                                       key: "viewReplies"),
           let dict = dict(viewReplies) {
            return feedContinuation(in: dict)
        }
        return nil
    }

    private static func parseCommentRenderer(_ r: JDict) -> CommentItem? {
        guard let id = string(r["commentId"]), !id.isEmpty else { return nil }
        return CommentItem(
            id: id,
            authorName: text(r["authorText"]) ?? "",
            authorAvatarURL: imageURL(r["authorThumbnail"]),
            text: text(r["contentText"]) ?? "",
            likeCountText: text(r["voteCount"]),
            publishedText: text(r["publishedTimeText"]),
            replyCount: 0,
            replyParams: findText(in: r, key: "createReplyParams")
        )
    }

    private static func parseCommentEntity(_ payload: JDict) -> CommentItem? {
        let properties = dict(payload["properties"])
        guard let id = string(properties?["commentId"]), !id.isEmpty else { return nil }
        let author = dict(payload["author"])
        let toolbar = dict(payload["toolbar"])
        let avatarText = string(author?["avatarThumbnailUrl"])
        return CommentItem(
            id: id,
            authorName: string(author?["displayName"]) ?? "",
            authorAvatarURL: avatarText.flatMap { URL(string: $0) },
            text: text(properties?["content"]) ?? "",
            likeCountText: string(toolbar?["likeCountNotliked"]),
            publishedText: string(properties?["publishedTime"]),
            replyCount: 0,
            replyCountText: string(toolbar?["replyCount"])
        )
    }

    // MARK: チャンネルページ

    static func channelPage(in json: JDict, channelID: String) -> ChannelPage {
        let metadata = dict(findValue(in: json, key: "channelMetadataRenderer"))
        var channel = ChannelItem(
            id: string(metadata?["externalId"]) ?? channelID,
            title: string(metadata?["title"]) ?? "",
            descriptionText: string(metadata?["description"]) ?? "",
            avatarURL: imageURL(metadata?["avatar"]),
            bannerURL: nil
        )
        if let vanity = string(metadata?["vanityChannelUrl"]),
           let handle = vanity.split(separator: "/").last {
            channel.customURL = String(handle)
        }

        // 旧ヘッダー
        if let header = dict(findValue(in: json, key: "c4TabbedHeaderRenderer")) {
            if channel.title.isEmpty { channel.title = text(header["title"]) ?? "" }
            channel.avatarURL = imageURL(header["avatar"]) ?? channel.avatarURL
            channel.bannerURL = imageURL(header["banner"]) ?? imageURL(header["tvBanner"])
            channel.subscriberText = text(header["subscriberCountText"])
            channel.videoCountText = text(header["videosCountText"])
            if channel.customURL == nil {
                channel.customURL = text(header["channelHandleText"])
                    ?? text(header["handleText"])
            }
        }

        // 新ヘッダー（pageHeaderRenderer）
        if let header = dict(findValue(in: json, key: "pageHeaderRenderer")) {
            if channel.title.isEmpty {
                channel.title = string(header["pageTitle"]) ?? channel.title
            }
            let viewModel = dict(dict(header["content"])?["pageHeaderViewModel"])
            if let bannerNode = findValue(in: viewModel?["banner"], key: "image") {
                channel.bannerURL = imageURL(bannerNode) ?? channel.bannerURL
            }
            if let avatarNode = findValue(in: viewModel?["image"], key: "image") {
                channel.avatarURL = imageURL(avatarNode) ?? channel.avatarURL
            }
            // メタ行: @handle / 登録者数 / 動画本数
            var parts: [String] = []
            walk(viewModel?["metadata"]) { d in
                if let partText = text(d["text"]) {
                    parts.append(partText)
                }
            }
            for part in parts {
                if part.hasPrefix("@"), channel.customURL == nil {
                    channel.customURL = part
                } else if part.contains("登録者"), channel.subscriberText == nil {
                    channel.subscriberText = part
                } else if part.contains("本の動画") || part.contains("動画"),
                          channel.videoCountText == nil {
                    channel.videoCountText = part
                }
            }
        }

        let hasChannel = !channel.title.isEmpty || metadata != nil
        // MWEBのチャンネル動画一覧は各動画にチャンネル情報が無いのでヘッダーから補う
        let parsed = feedVideos(in: json)
        var pageVideos = parsed.videos
        for index in pageVideos.indices {
            if pageVideos[index].channelID.isEmpty {
                pageVideos[index].channelID = channel.id
            }
            if pageVideos[index].channelTitle.isEmpty {
                pageVideos[index].channelTitle = channel.title
            }
            if pageVideos[index].channelAvatarURL == nil {
                pageVideos[index].channelAvatarURL = smallAvatarURL(channel.avatarURL)
            }
        }
        return ChannelPage(channel: hasChannel ? channel : nil,
                           videos: pageVideos,
                           continuation: parsed.continuation,
                           isSubscribed: subscribedState(in: json))
    }
}

// MARK: - 追加エンドポイント（候補・ショート・通知・操作・アカウント）

extension InnerTubeData {

    // MARK: 検索候補

    /// suggestqueries から検索候補を取る。失敗時は空配列。
    func suggestions(query: String) async -> [String] {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty,
              let encoded = trimmed.addingPercentEncoding(
                withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "https://suggestqueries-clients6.youtube.com/complete/search?client=youtube&ds=yt&hl=ja&q=\(encoded)")
        else { return [] }
        var request = AppNetwork.request(url: url)
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        guard let (data, _) = try? await AppNetwork.session.data(for: request),
              let text = String(data: data, encoding: .utf8) else { return [] }
        return ITParse.suggestions(from: text)
    }

    // MARK: ショート

    /// ショートフィード。FEshorts → ホームのショート棚 → 検索フィルタの順に試す。
    func shorts(continuation: String? = nil) async throws -> FeedPage {
        // 実測(2026-12-14 VM): FEshortsは400、ゲストFEwhat_to_watchはショート0件。
        // 空振り2段（約1秒）を省き、最初からショート絞り込み検索へ。
        // 同じクエリ固定だと再起動のたび同じ並びが流れるため、
        // クエリを毎回変え、応答キャッシュも使わない。
        let json: [String: Any]
        if let continuation {
            json = try await post("browse", body: ["continuation": continuation],
                                  lightweight: true, cacheTTL: 0)
        } else {
            let queries = ["ショート", "人気ショート", "おすすめショート",
                           "面白いショート", "話題のショート", "バズりショート",
                           "shorts", "おすすめ動画 ショート"]
            let query = queries.randomElement() ?? "ショート"
            json = try await post("search",
                                  body: ["query": query, "params": "EgIYAQ=="],
                                  lightweight: true, cacheTTL: 0)
        }
        return FeedPage(videos: ITParse.shorts(in: json),
                        continuation: ITParse.feedContinuation(in: json))
    }

    /// ショートのコメント数といいね数。フィード項目（検索の
    /// lockup）には件数が無いため、表示中の1件だけ
    /// reel_item_watchで取る（VM実測2026-12-17: WEB文脈・
    /// player応答なしで約150KB、コメントボタンの
    /// accessibilityTextに「368 件のコメントを表示」形式、
    /// いいねボタンのtitleに「5408」「2.7万」形式で入る。
    /// MWEB文脈は約666KBと重いため使わない）。
    /// 取得できない場合はnil（表示は文字のまま）
    func shortsCounts(videoID: String)
        async -> (commentCount: Int64?, likeCountText: String?,
                  audio: ShortsAudioInfo?) {
        guard let json = try? await post(
            "reel/reel_item_watch",
            body: ["videoId": videoID,
                   "playerRequest": ["videoId": videoID],
                   "disablePlayerResponse": true])
        else { return (nil, nil, nil) }
        return (ITParse.shortsCommentCount(in: json),
                ITParse.shortsLikeCountText(in: json),
                ITParse.shortsAudioInfo(in: json))
    }

    /// ショートの音源情報だけ取る（件数取得済みで
    /// 音源アイコンを押した場合用。reel_item_watch応答は
    /// 180秒キャッシュされるため、直近表示分は通信なし）
    func shortsAudio(videoID: String) async -> ShortsAudioInfo? {
        guard let json = try? await post(
            "reel/reel_item_watch",
            body: ["videoId": videoID,
                   "playerRequest": ["videoId": videoID],
                   "disablePlayerResponse": true])
        else { return nil }
        return ITParse.shortsAudioInfo(in: json)
    }

    /// この音源を使ったショート一覧（音源パネルの
    /// 継続トークンをbrowseで辿る。VM実測2026-12-19:
    /// 1ページ15件程度、shortsLockupViewModel形式）
    func shortsAudioPage(continuation: String) async throws -> FeedPage {
        let json = try await post("browse",
                                  body: ["continuation": continuation])
        return FeedPage(videos: ITParse.shorts(in: json),
                        continuation: ITParse.feedContinuation(in: json))
    }

    // MARK: 通知

    func notifications(continuation: String? = nil) async throws -> [NotificationItem] {
        guard Settings.isLoggedIn else { throw APIError.loginRequired }
        // 実測(2026-12-14 VM): browse FEnotifications は TV/WEB とも
        // 400 "Request contains an invalid argument"（無効なbrowseId）。
        // notification/get_notification_menu は WEB/WEB_CREATOR 文脈専用で、
        // MWEB/TVHTML5/IOS/ANDROID 文脈はゲストでも全て
        // 400 "Precondition check failed."（同日VM実測）。
        // 以前は最後にTV文脈を試していたため、そのpreconditionエラーが
        // そのまま表示されていた。TV発行OAuthトークン＋WEB文脈は
        // 他エンドポイント同様に弾かれる可能性が高く、通る組み合わせは
        // 未確認のため、WEB文脈＋認証（visitorData併送）の1回だけ試し、
        // ダメなら穏やかな文面で失敗させる。
        var body: [String: Any] = [
            "notificationsMenuRequestType": "NOTIFICATIONS_MENU_REQUEST_TYPE_INBOX",
        ]
        if let continuation {
            body["continuation"] = continuation
        }
        do {
            let json = try await post("notification/get_notification_menu",
                                      body: body,
                                      authenticated: true,
                                      forceWebAuth: true)
            let items = ITParse.notifications(in: json)
            if !items.isEmpty { return items }
            let tiles = ITParse.notificationsFromTiles(in: json)
            if !tiles.isEmpty { return tiles }
            // 空でも成功応答なら「通知なし」として返す
            return []
        } catch {
            throw APIError.notificationsUnavailable
        }
    }

    // MARK: 再生リスト（後で見る VLWL / 高く評価 VLLL / チャンネルの再生リスト）

    func playlist(id: String, continuation: String? = nil,
                  forceRefresh: Bool = false) async throws -> FeedPage {
        var body: [String: Any] = [:]
        if let continuation {
            body["continuation"] = continuation
        } else {
            body["browseId"] = id.hasPrefix("VL") ? id : "VL" + id
        }
        // 自分で作った再生リストは非公開（createPlaylist が PRIVATE）
        // なので PL 系もログイン時は認証付きで開く。ゲストだと
        // 中身が返らない
        let bareID = id.hasPrefix("VL") ? String(id.dropFirst(2)) : id
        let needsAuth = ["WL", "LL"].contains(bareID)
            || (Settings.isLoggedIn && bareID.hasPrefix("PL"))
        let json = try await post("browse", body: body, authenticated: needsAuth,
                                  forceRefresh: forceRefresh)
        let parsed = ITParse.feedVideos(in: json)
        return FeedPage(videos: parsed.videos,
                        continuation: parsed.continuation)
    }

    /// チャンネルのタブ別取得（ホーム/動画/ショート/ライブ/再生リスト）
    func channel(id: String, tab: ChannelTab,
                 continuation: String? = nil,
                 forceRefresh: Bool = false) async throws -> ChannelPage {
        var body: [String: Any] = [:]
        if let continuation {
            body["continuation"] = continuation
        } else {
            body["browseId"] = id
            if let params = tab.params { body["params"] = params }
        }
        let (json, cookieAuth) = try await channelBrowse(
            body: body, forceRefresh: forceRefresh)
        var page = ITParse.channelPage(in: json, channelID: id)
        if tab == .shorts {
            page.videos = ITParse.shorts(in: json)
        }
        if tab == .playlists {
            page.playlists = ITParse.playlists(in: json)
            // channelPageのcontinuationは動画一覧由来のため、
            // 再生リストタブでは一覧と同じ棚／グリッド内にある
            // continuationだけを使う。動画側トークンで再生
            // リストを辿ると別棚の続きを拾い得る
            page.playlistContinuations =
                ITParse.playlistContinuations(in: json)
            page.continuation = nil
        }
        if !cookieAuth { page.isSubscribed = nil }
        return page
    }

    // MARK: 書き込み操作（要ログイン）

    /// いいね/低評価/取り消し。成功したら true。
    func rate(videoID: String, action: RateAction,
              forceWebAuth: Bool = false) async -> Bool {
        guard Settings.isLoggedIn else { return false }
        let endpoint: String
        switch action {
        case .like: endpoint = "like/like"
        case .dislike: endpoint = "like/dislike"
        case .remove: endpoint = "like/removelike"
        }
        guard let json = try? await post(
            endpoint, body: ["target": ["videoId": videoID]],
            authenticated: true,
            forceWebAuth: forceWebAuth) else { return false }
        // 拒否でもHTTP 200で返る場合がある（edit_playlistで
        // 確認済み）ため、応答内の STATUS_FAILED も失敗扱い
        var failed = false
        ITParse.walk(json) { dict in
            if (dict["status"] as? String) == "STATUS_FAILED" {
                failed = true
            }
        }
        if failed { return false }
        // 一覧の応答キャッシュ（120秒）に変更前が残らないように
        ResponseCache.shared.clearAll()
        return true
    }

    enum RateAction { case like, dislike, remove }

    /// チャンネル登録/解除。成功したら true。
    func setSubscribed(channelID: String, subscribed: Bool) async -> Bool {
        guard Settings.isLoggedIn, !channelID.isEmpty else { return false }
        let endpoint = subscribed ? "subscription/subscribe" : "subscription/unsubscribe"
        let ok = (try? await post(endpoint, body: ["channelIds": [channelID]], authenticated: true)) != nil
        // 応答キャッシュ（チャンネル/動画ページ最大180秒）に
        // 変更前の登録状態が残らないようにする
        if ok { ResponseCache.shared.clearAll() }
        return ok
    }

    /// 登録状態の照合（登録チャンネル一覧に含まれるかで判定する）。
    /// ページ応答の登録状態は取得経路（Cookie/OAuth）や応答形状に
    /// よって登録済みでも false になることがあるため、チャンネル
    /// ページ・動画ページの表示を一覧で補正する。タイトルが取れず
    /// 一覧表示から除かれる項目もIDだけで照合する。取得失敗時は nil
    func subscriptionState(channelID: String) async -> Bool? {
        guard Settings.isLoggedIn, !channelID.isEmpty else { return nil }
        guard let channels = try? await subscribedChannels(
            includeTitleless: true) else { return nil }
        return channels.contains { $0.id == channelID }
    }

    /// 「後で見る」に追加（ベストエフォート）。成功したら true。
    func saveToWatchLater(videoID: String) async -> Bool {
        guard Settings.isLoggedIn else { return false }
        let body: [String: Any] = [
            "playlistId": "WL",
            "actions": [["action": "ACTION_ADD_VIDEO", "addedVideoId": videoID]],
        ]
        return (try? await post("browse/edit_playlist", body: body, authenticated: true)) != nil
    }

    // MARK: アカウント

    /// ログイン中アカウントの名前/ハンドル/アバター（取れた場合）
    /// チャンネルアバターだけ取得（登録チャンネルの上部行用）
    /// 動画IDからチャンネルIDとチャンネル名を解決（ショート等、項目に
    /// チャンネル情報が無い形式用）。oEmbedのauthor_name/author_urlを使う。
    func channelInfo(forVideo videoID: String)
        async -> (channelID: String, channelTitle: String)? {
        let oembed = "https://www.youtube.com/oembed?url="
            + "https%3A%2F%2Fwww.youtube.com%2Fwatch%3Fv%3D\(videoID)&format=json"
        guard let url = URL(string: oembed),
              let (data, _) = try? await AppNetwork.session.data(
                  for: AppNetwork.request(url: url)),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let authorURL = json["author_url"] as? String,
              let resolved = try? await post("navigation/resolve_url",
                                             body: ["url": authorURL],
                                             lightweight: true),
              let channelID = ITParse.channelID(in: resolved)
        else { return nil }
        return (channelID, json["author_name"] as? String ?? "")
    }

    func channelAvatar(id: String) async -> URL? {
        guard ITParse.isValidChannelID(id) else { return nil }
        // トップ取得は実測5.5MB/2.3sと重い。動画タブ指定で1.4MB/1.3sに抑える
        // MWEB文脈だと実測25KB/0.43s（WEBは132KB/0.71s、wire・VM実測2026-12-14）
        guard let result = try? await channelBrowse(body: [
            "browseId": id, "params": "EgZ2aWRlb3PyBgQKAjoA",
        ]) else { return nil }
        let json = result.json
        let metadata = ITParse.dict(ITParse.findValue(in: json, key: "channelMetadataRenderer"))
        return smallAvatarURL(ITParse.imageURL(metadata?["avatar"]))
    }

    // MARK: 再生リスト作成・編集 / 登録チャンネル一覧 / コメント投稿 / ライブチャット

    /// 自分の再生リスト一覧（ライブラリ）。
    /// FElibraryとFEplaylist_aggregationは含まれる一覧が
    /// 一致しないことがあるため、片方で取れた時点で打ち切らず
    /// 両方を取得してIDで統合する。各取得先のcontinuationも
    /// ここで辿る。呼び出し側（マイページ／Music／保存先
    /// 選択／ショートカット候補）は全件前提で、表示側に
    /// 追加読み込みの仕組みが無いため。
    /// 並びは従来表示していたFElibrary順を優先し、
    /// FEplaylist_aggregationにしか無いものを後ろへ足す
    /// （統合で既存の並びが入れ替わらないようにするため）。
    /// forceRefresh時は応答キャッシュ（browse 120秒）を
    /// 使わず取り直す（プル更新用）。空結果のキャッシュは
    /// 15秒だけにし、前回空だった場合は15秒経過後の通常
    /// 呼び出しでも取り直す（空で固定されないため）。
    /// guideも並行に統合する。デバイスコード（TV OAuth）
    /// ログイン時はTV文脈で自分のプレイリストは返るが、
    /// 別アカウントの共有プレイリストが返らない実機結果
    /// （2026-12-22）のため、結果が1件以下の時だけ
    /// OAuth Bearerを他クライアント文脈（ANDROID_TV／
    /// TVHTML5_SIMPLY／ANDROID／IOS／MWEB／WEB_CREATOR／
    /// WEB／WEB_REMIX）でも送って統合する。新規が増えた
    /// 文脈は成功文脈としてアカウント単位で覚え、次回以降は
    /// 結果件数に関わらずその文脈でも取得して統合する
    /// （自分のプレイリストが2件以上あっても共有分が出る
    /// ようにするため）。成功文脈で新規が増えなくなったら
    /// 記録を消し、結果1件以下時の探索に戻す。共有分が
    /// 返る文脈は未確定のため、他文脈試行と文脈別診断を残す。
    /// それでも少なければ、OAuth＋Cookie併用時の
    /// WEB＋Cookie取得を試す。
    /// それでも空なら、認証が通っている証拠（guideに後で
    /// 見る／高く評価が含まれる）がある時だけ本当に空として
    /// [] を返し、それ以外は nil
    /// （空と区別し、既存の一覧を空で上書きしない）。
    /// 未ログインの場合は []。
    /// 取得の内訳は Settings.playlistDebug へ残す（設定→
    /// その他→診断。タイトル・IDは含めない）。
    func myPlaylists(forceRefresh: Bool = false) async -> [PlaylistItem]? {
        guard Settings.isLoggedIn else { return [] }
        let effectiveForce = forceRefresh
            || Self.shouldRetryEmptyPlaylists()
        Self.clearPostMetas([
            "browse:FElibrary", "browse:FEplaylist_aggregation",
            "browse:FElibrary:web",
            "browse:FEplaylist_aggregation:web",
            "guide",
        ] + Self.oauthPlaylistContexts.flatMap { context in
            context.browseIDs.map {
                "browse:\($0):\(context.name)"
            }
        })
        let savedContext = OAuth.isLoggedIn
            ? Self.savedPlaylistSuccessContext() : nil
        var diagnostics: [String] = [
            "login=\(OAuth.isLoggedIn ? "device-code(OAuth)" : "cookie")"
                + " cookieAuth=\(Auth.hasCookieAuth)"
                + " force=\(effectiveForce)"
                + " successContext=\(savedContext?.name ?? "none")",
        ]
        async let libraryTask = playlistSource(
            browseID: "FElibrary", forceRefresh: effectiveForce)
        async let aggregationTask = playlistSource(
            browseID: "FEplaylist_aggregation",
            forceRefresh: effectiveForce)
        async let guideTask = guidePlaylists(
            forceRefresh: effectiveForce)
        let library = await libraryTask
        let aggregation = await aggregationTask
        let guide = await guideTask
        diagnostics.append(library.diagnostic)
        diagnostics.append(aggregation.diagnostic)
        diagnostics.append(guide.diagnostic)

        var result: [PlaylistItem] = []
        var indexByID: [String: Int] = [:]
        func merge(_ items: [PlaylistItem]) {
            for item in items
            where !["WL", "LL"].contains(item.id) {
                if let index = indexByID[item.id] {
                    if result[index].title.isEmpty
                        || result[index].title == L("再生リスト"),
                       !item.title.isEmpty,
                       item.title != L("再生リスト") {
                        result[index].title = item.title
                    }
                    if result[index].videoCountText == nil {
                        result[index].videoCountText =
                            item.videoCountText
                    }
                    if result[index].thumbnailURL == nil {
                        result[index].thumbnailURL =
                            item.thumbnailURL
                    }
                } else {
                    indexByID[item.id] = result.count
                    result.append(item)
                }
            }
        }
        merge(library.items)
        merge(aggregation.items)
        merge(guide.items)

        var clearedContextName: String?
        if OAuth.isLoggedIn, let savedContext {
            // 覚えた成功文脈は結果件数に関わらず毎回使う。
            // 自分のプレイリストが2件以上あっても、TV文脈で
            // 返らない共有分をこの文脈から統合するため
            var added = 0
            for browseID in savedContext.browseIDs {
                let before = result.count
                let source = await playlistSource(
                    browseID: browseID,
                    forceRefresh: effectiveForce,
                    oauthContext: savedContext)
                diagnostics.append(source.diagnostic)
                merge(source.items)
                added += result.count - before
            }
            if added > 0 {
                diagnostics.append(
                    "successContext: used(\(savedContext.name))"
                        + " added=\(added)")
            } else {
                // 失敗・新規0件なら記録を消し、下の探索
                // （結果1件以下時）に戻す
                Self.clearPlaylistSuccessContext()
                clearedContextName = savedContext.name
                diagnostics.append(
                    "successContext: cleared(\(savedContext.name))")
            }
        }

        if OAuth.isLoggedIn, result.count <= 1,
           Self.savedPlaylistSuccessContext() == nil {
            // TV文脈で返らない共有プレイリストの受け皿。
            // 他文脈を順に試し、新規が2件以上増えた
            // 文脈で打ち切る（共有分が返る文脈は通常
            // まとめて返るため）。新規が増えた文脈は
            // 成功文脈として覚える。全滅時の再試行は120秒
            // 空けて通常取得の通信量を増やさない。
            // 強制取得時は常に試す
            if forceRefresh
                || Self.shouldTryAltPlaylistContexts() {
                Self.recordAltPlaylistContextAttempt()
                var bestContext: OAuthBrowseContext?
                var bestAdded = 0
                contextLoop: for context
                    in Self.oauthPlaylistContexts
                    where context.name != clearedContextName {
                    var contextAdded = 0
                    for browseID in context.browseIDs {
                        let before = result.count
                        let source = await playlistSource(
                            browseID: browseID,
                            forceRefresh: effectiveForce,
                            oauthContext: context)
                        diagnostics.append(source.diagnostic)
                        merge(source.items)
                        contextAdded += result.count - before
                        if result.count - before >= 2 {
                            break
                        }
                    }
                    if contextAdded > bestAdded {
                        bestAdded = contextAdded
                        bestContext = context
                    }
                    if contextAdded >= 2 {
                        break contextLoop
                    }
                }
                if let bestContext {
                    Self.recordPlaylistSuccessContext(bestContext)
                    diagnostics.append(
                        "successContext: saved(\(bestContext.name))"
                            + " added=\(bestAdded)")
                }
            } else {
                diagnostics.append(
                    "altContexts: skipped(recent)")
            }
        }

        if result.count <= 1, OAuth.isLoggedIn, Auth.hasCookieAuth {
            // Cookieも保存されている場合にWEB＋Cookie文脈で
            // 取り直す（通常経路はOAuth優先でCookieを使わない
            // ため、TV側で返らない共有分も拾える）
            async let webLibraryTask = playlistSource(
                browseID: "FElibrary",
                forceRefresh: effectiveForce,
                forceWebAuth: true)
            async let webAggregationTask = playlistSource(
                browseID: "FEplaylist_aggregation",
                forceRefresh: effectiveForce,
                forceWebAuth: true)
            let webLibrary = await webLibraryTask
            let webAggregation = await webAggregationTask
            diagnostics.append(webLibrary.diagnostic)
            diagnostics.append(webAggregation.diagnostic)
            merge(webLibrary.items)
            merge(webAggregation.items)
        }

        diagnostics.append("result=\(result.count)")
        Settings.playlistDebug = diagnostics.joined(separator: "\n")
        if !result.isEmpty {
            Self.recordPlaylistResult(empty: false)
            return result
        }
        Self.recordPlaylistResult(empty: true)
        // 認証が通っている証拠が無い空は、認証不成立・
        // 形式不一致の可能性があるため空と断定しない
        let authProven = guide.provesAuth
        return library.succeeded && aggregation.succeeded
            && authProven ? [] : nil
    }

    // MARK: プレイリスト取得の空再試行・診断

    private static let playlistEmptyLock = NSLock()
    private static var playlistEmptyAt: Date?
    private static var playlistEmptyScope = ""

    /// 前回空だった取得から15秒以上経っていたら、通常
    /// 呼び出しでもキャッシュを読まず取り直す。ログイン
    /// 直後はキャッシュキーのアカウント識別子が変わるため
    /// 古い空応答は返らないが、同一アカウントで形式・認証の
    /// 一時的な問題で空になった場合の受け皿
    private static func shouldRetryEmptyPlaylists() -> Bool {
        playlistEmptyLock.lock()
        defer { playlistEmptyLock.unlock() }
        guard let at = playlistEmptyAt,
              playlistEmptyScope == Auth.loginScope else {
            return false
        }
        return Date().timeIntervalSince(at) > 15
    }

    private static var altPlaylistContextAt: Date?
    private static var altPlaylistContextScope = ""

    /// 他文脈の試行が全滅した場合に、通常取得のたびに
    /// 全文脈を叩き直さないための間隔（120秒）
    private static func shouldTryAltPlaylistContexts() -> Bool {
        playlistEmptyLock.lock()
        defer { playlistEmptyLock.unlock() }
        guard let at = altPlaylistContextAt,
              altPlaylistContextScope == Auth.loginScope else {
            return true
        }
        return Date().timeIntervalSince(at) > 120
    }

    private static func recordAltPlaylistContextAttempt() {
        playlistEmptyLock.lock()
        altPlaylistContextAt = Date()
        altPlaylistContextScope = Auth.loginScope
        playlistEmptyLock.unlock()
    }

    // 共有プレイリストが返った成功文脈の記録。
    // アカウント（OAuthトークンのハッシュ）と組で保存し、
    // アカウントが変わったら無効化する
    private static let playlistSuccessContextNameKey =
        "ytlite.playlistSuccessContext.name"
    private static let playlistSuccessContextScopeKey =
        "ytlite.playlistSuccessContext.scope"

    private static func savedPlaylistSuccessContext()
        -> OAuthBrowseContext? {
        let defaults = UserDefaults.standard
        guard let name = defaults.string(
                forKey: playlistSuccessContextNameKey),
              defaults.string(
                forKey: playlistSuccessContextScopeKey)
                == Auth.oauthScope,
              let context = oauthPlaylistContexts.first(
                where: { $0.name == name }) else {
            // 記録なし・アカウント不一致・未知の文脈名は
            // 記録を消して探索に戻す
            clearPlaylistSuccessContext()
            return nil
        }
        return context
    }

    private static func recordPlaylistSuccessContext(
        _ context: OAuthBrowseContext) {
        let defaults = UserDefaults.standard
        defaults.set(context.name,
                     forKey: playlistSuccessContextNameKey)
        defaults.set(Auth.oauthScope,
                     forKey: playlistSuccessContextScopeKey)
    }

    private static func clearPlaylistSuccessContext() {
        let defaults = UserDefaults.standard
        defaults.removeObject(
            forKey: playlistSuccessContextNameKey)
        defaults.removeObject(
            forKey: playlistSuccessContextScopeKey)
    }

    private static func recordPlaylistResult(empty: Bool) {
        playlistEmptyLock.lock()
        playlistEmptyAt = empty ? Date() : nil
        playlistEmptyScope = Auth.loginScope
        playlistEmptyLock.unlock()
    }

    /// 診断1行。HTTP状態・応答サイズ・文脈・認証適用・
    /// 拾えた件数・renderer集計だけを出し、タイトルや
    /// プレイリストIDは出さない
    private static func playlistDiagnostic(
        source: String, label: String, itemCount: Int,
        json: [String: Any]?, extra: String = "") -> String {
        let meta = postMeta(label)
        var line = "\(source): "
        if let meta {
            line += "HTTP \(meta.status) \(meta.bytes)B"
                + " ctx=\(meta.context)"
                + " auth=\(meta.authApplied ? "yes" : "no")"
                + (meta.cacheHit ? " cache" : "")
        } else {
            line += "HTTP ?"
        }
        line += " items=\(itemCount)"
        if let json {
            let counts = ITParse.rendererCounts(in: json)
            if !counts.isEmpty {
                line += " renderers=["
                    + counts.map { "\($0.key):\($0.value)" }
                        .joined(separator: ",")
                    + "]"
            }
            if let tiles = ITParse.tileDiagnostic(in: json) {
                line += " " + tiles
            }
        }
        if !extra.isEmpty { line += " " + extra }
        return line
    }

    /// guide（左ナビ相当）のプレイリスト項目。空結果の
    /// キャッシュは15秒だけにする（通常は600秒）。
    /// guide項目の形式（guideEntryRenderer等）だけを拾い、
    /// 汎用スキャンはしない。WL／LLの有無は認証が通って
    /// いる証拠として使う
    private func guidePlaylists(forceRefresh: Bool) async
        -> (items: [PlaylistItem], provesAuth: Bool,
            diagnostic: String) {
        let label = "guide"
        guard let json = try? await post(
            "guide", body: [:], authenticated: true,
            forceRefresh: forceRefresh,
            diagnosticLabel: label,
            resultTTL: { json in
                ITParse.playlists(
                    in: json, includeGuideEntries: true)
                    .isEmpty ? 15 : 600
            }) else {
            return ([], false, Self.playlistDiagnostic(
                source: "guide", label: label, itemCount: 0,
                json: nil))
        }
        let items = ITParse.playlists(
            in: json, includeGuideEntries: true)
        return (items,
                items.contains { ["WL", "LL"].contains($0.id) },
                Self.playlistDiagnostic(
                    source: "guide", label: label,
                    itemCount: items.count, json: json))
    }

    /// 再生リスト一覧の取得先1つ分。初回ページ＋
    /// continuation（最大10ページ）まで辿る。
    /// 同じトークンの繰り返し、新規追加なしのページでは
    /// その先を辿らない。continuation取得に失敗した場合は
    /// 取れた分までを成功として返す（初回失敗だけ失敗扱い）。
    /// 空結果の応答キャッシュは15秒だけにする
    private func playlistSource(browseID: String,
                                forceRefresh: Bool,
                                forceWebAuth: Bool = false,
                                oauthContext: OAuthBrowseContext? = nil)
        async -> (items: [PlaylistItem], succeeded: Bool,
                  diagnostic: String) {
        let maxPages = 10
        let label = "browse:\(browseID)"
            + (forceWebAuth ? ":web" : "")
            + (oauthContext.map { ":\($0.name)" } ?? "")
        let sourceName = browseID
            + (forceWebAuth ? "(WEB)" : "")
            + (oauthContext.map { "(\($0.name))" } ?? "")
        var result: [PlaylistItem] = []
        var seenIDs = Set<String>()
        func merge(_ items: [PlaylistItem]) -> Int {
            var added = 0
            for item in items
            where !["WL", "LL"].contains(item.id) {
                if seenIDs.insert(item.id).inserted {
                    result.append(item)
                    added += 1
                } else if let index = result.firstIndex(
                    where: { $0.id == item.id }) {
                    if result[index].title.isEmpty
                        || result[index].title == L("再生リスト"),
                       !item.title.isEmpty,
                       item.title != L("再生リスト") {
                        result[index].title = item.title
                    }
                    if result[index].videoCountText == nil {
                        result[index].videoCountText =
                            item.videoCountText
                    }
                    if result[index].thumbnailURL == nil {
                        result[index].thumbnailURL =
                            item.thumbnailURL
                    }
                }
            }
            return added
        }

        let firstJSON: [String: Any]
        do {
            firstJSON = try await post(
                "browse", body: ["browseId": browseID],
                authenticated: true,
                forceWebAuth: forceWebAuth,
                forceRefresh: forceRefresh,
                diagnosticLabel: label,
                oauthContext: oauthContext,
                resultTTL: { json in
                    ITParse.playlists(
                        in: json, genericScan: true)
                        .isEmpty ? 15 : 120
                })
        } catch {
            return ([], false, Self.playlistDiagnostic(
                source: sourceName,
                label: label, itemCount: 0, json: nil))
        }
        _ = merge(ITParse.playlists(in: firstJSON,
                                    genericScan: true))

        var queue = ITParse.playlistContinuations(in: firstJSON)
        var seenTokens = Set<String>()
        var pages = 1
        while pages < maxPages, !queue.isEmpty {
            let token = queue.removeFirst()
            guard seenTokens.insert(token).inserted else {
                continue
            }
            pages += 1
            guard let json = try? await post(
                "browse", body: ["continuation": token],
                authenticated: true,
                forceWebAuth: forceWebAuth,
                forceRefresh: forceRefresh,
                diagnosticLabel: label,
                oauthContext: oauthContext,
                resultTTL: { json in
                    ITParse.playlists(
                        in: json, genericScan: true)
                        .isEmpty ? 15 : 120
                }) else {
                break
            }
            let added = merge(ITParse.playlists(
                in: json, genericScan: true))
            // 新規追加が無いページの先は辿らない。
            // 別棚由来のトークンが混ざっていても、
            // ここで連鎖を止められる
            guard added > 0 else { continue }
            for next in ITParse.playlistContinuations(in: json)
            where !seenTokens.contains(next)
                && !queue.contains(next) {
                queue.append(next)
            }
        }
        return (result, true, Self.playlistDiagnostic(
            source: sourceName,
            label: label, itemCount: result.count,
            json: firstJSON, extra: "pages=\(pages)"))
    }

    /// 再生リスト新規作成（動画を1件入れて作る）
    func createPlaylist(title: String, videoID: String) async -> Bool {
        guard Settings.isLoggedIn else { return false }
        let body: [String: Any] = [
            "title": title,
            "privacyStatus": "PRIVATE",
            "videoIds": [videoID],
        ]
        return (try? await post("playlist/create", body: body,
                                authenticated: true)) != nil
    }

    /// 既存再生リストへ追加
    func addToPlaylist(playlistID: String, videoID: String) async -> Bool {
        guard Settings.isLoggedIn else { return false }
        if playlistID == "WL" { return await saveToWatchLater(videoID: videoID) }
        let body: [String: Any] = [
            "playlistId": playlistID,
            "actions": [["action": "ACTION_ADD_VIDEO", "addedVideoId": videoID]],
        ]
        return (try? await post("browse/edit_playlist", body: body,
                                authenticated: true)) != nil
    }

    /// 再生リストから動画を削除。成功したら true。
    /// setVideoIdが取れている項目はそれで、取れていない項目
    /// （TV文脈のtile形式等）は動画ID指定の削除アクションで消す。
    /// 高く評価（LL）はいいね取り消しが削除に当たる
    func removeFromPlaylist(playlistID: String,
                            video: VideoItem) async -> Bool {
        guard Settings.isLoggedIn else { return false }
        let bareID = playlistID.hasPrefix("VL")
            ? String(playlistID.dropFirst(2)) : playlistID
        if bareID == "LL" {
            let ok = await rate(videoID: video.id, action: .remove)
            if ok { ResponseCache.shared.clearAll() }
            return ok
        }
        let action: [String: Any]
        if let setVideoID = video.playlistSetVideoID, !setVideoID.isEmpty {
            action = ["action": "ACTION_REMOVE_VIDEO",
                      "setVideoId": setVideoID,
                      "removedVideoId": video.id]
        } else {
            action = ["action": "ACTION_REMOVE_VIDEO_BY_VIDEO_ID",
                      "removedVideoId": video.id]
        }
        let body: [String: Any] = [
            "playlistId": bareID,
            "actions": [action],
        ]
        guard let json = try? await post("browse/edit_playlist",
                                         body: body,
                                         authenticated: true)
        else { return false }
        // edit_playlistは拒否でもHTTP 200で返り、statusで分かる
        if (json["status"] as? String) == "STATUS_FAILED" {
            return false
        }
        // 一覧の応答キャッシュ（120秒）に削除済みが残らないように
        ResponseCache.shared.clearAll()
        return true
    }

    /// 登録チャンネル全一覧。includeTitleless は登録状態の照合用で、
    /// タイトルが取れない項目もID照合のため残す
    func subscribedChannels(includeTitleless: Bool = false,
                            forceRefresh: Bool = false)
        async throws -> [ChannelItem] {
        guard Settings.isLoggedIn else { throw APIError.loginRequired }
        let json = try await post("browse", body: ["browseId": "FEchannels"],
                                  authenticated: true,
                                  forceRefresh: forceRefresh)
        return ITParse.channels(in: json,
                                requireTitle: !includeTitleless)
    }

    /// コメント投稿
    func postComment(params: String, text: String) async -> Bool {
        guard Settings.isLoggedIn else { return false }
        let body: [String: Any] = [
            "createCommentParams": params,
            "commentText": text,
        ]
        return (try? await post("comment/create_comment", body: body,
                                authenticated: true)) != nil
    }

    /// コメント返信
    func postReply(params: String, text: String) async -> Bool {
        guard Settings.isLoggedIn else { return false }
        let body: [String: Any] = [
            "createReplyParams": params,
            "commentText": text,
        ]
        return (try? await post("comment/create_comment_reply", body: body,
                                authenticated: true)) != nil
    }

    /// コメントいいね
    func likeComment(commentID: String) async -> Bool {
        guard Settings.isLoggedIn else { return false }
        let body: [String: Any] = ["target": ["commentId": commentID]]
        return (try? await post("like/like", body: body,
                                authenticated: true)) != nil
    }

    struct LiveChatMessage: Identifiable, Hashable {
        var id: String
        var author: String
        var text: String
        var avatarURL: URL?
        /// チャットリプレイでの動画内時刻（ミリ秒）。
        /// ライブ中のメッセージでは nil
        var offsetMs: Int64? = nil
    }

    /// ライブチャット取得（継続トークンでポーリング）
    func liveChat(continuation: String) async
        -> (messages: [LiveChatMessage], continuation: String?, timeoutMs: Int) {
        guard let json = try? await post("live_chat/get_live_chat",
                                         body: ["continuation": continuation])
        else { return ([], nil, 5000) }
        var messages: [LiveChatMessage] = []
        ITParse.walk(json) { d in
            guard let r = ITParse.dict(d["liveChatTextMessageRenderer"]) else { return }
            let id = ITParse.string(r["id"]) ?? UUID().uuidString
            messages.append(LiveChatMessage(
                id: id,
                author: ITParse.text(r["authorName"]) ?? "",
                text: ITParse.text(r["message"]) ?? "",
                avatarURL: ITParse.imageURL(r["authorPhoto"])))
        }
        var next: String?
        var timeout = 5000
        if let contents = ITParse.dict(json["continuationContents"]),
           let chat = ITParse.dict(contents["liveChatContinuation"]),
           let continuations = chat["continuations"] as? [[String: Any]] {
            for entry in continuations {
                for key in ["timedContinuationData", "invalidationContinuationData",
                            "liveChatReplayContinuationData"] {
                    if let data = ITParse.dict(entry[key]) {
                        next = ITParse.string(data["continuation"]) ?? next
                        if let ms = data["timeoutMs"] as? Int { timeout = ms }
                    }
                }
            }
        }
        return (messages, next, timeout)
    }

    /// チャットリプレイ取得（配信終了後のアーカイブ用）。
    /// ライブ中とは別エンドポイントで、再生位置（playerOffsetMs）を
    /// 渡すとその前後のメッセージが動画内時刻付きで返る
    /// （VM実測2026-12-19: 位置0で約52秒分、続きトークンで
    /// 次の塊が取れる。get_live_chat では400になる）。
    /// シーク時は初期トークン＋新しい位置で取り直せる
    func liveChatReplay(continuation: String, offsetMs: Int64) async
        -> (messages: [LiveChatMessage], continuation: String?) {
        let body: [String: Any] = [
            "continuation": continuation,
            "currentPlayerState": ["playerOffsetMs": String(offsetMs)],
        ]
        guard let json = try? await post("live_chat/get_live_chat_replay",
                                         body: body)
        else { return ([], nil) }
        var messages: [LiveChatMessage] = []
        ITParse.walk(json) { d in
            guard let action = ITParse.dict(d["replayChatItemAction"])
            else { return }
            let offset = Int64(ITParse.string(
                action["videoOffsetTimeMsec"]) ?? "")
            ITParse.walk(action) { inner in
                guard let r = ITParse.dict(
                    inner["liveChatTextMessageRenderer"]) else { return }
                messages.append(LiveChatMessage(
                    id: ITParse.string(r["id"]) ?? UUID().uuidString,
                    author: ITParse.text(r["authorName"]) ?? "",
                    text: ITParse.text(r["message"]) ?? "",
                    avatarURL: ITParse.imageURL(r["authorPhoto"]),
                    offsetMs: offset))
            }
        }
        var next: String?
        if let contents = ITParse.dict(json["continuationContents"]),
           let chat = ITParse.dict(contents["liveChatContinuation"]),
           let continuations = chat["continuations"] as? [[String: Any]] {
            for entry in continuations {
                if let data = ITParse.dict(
                    entry["liveChatReplayContinuationData"]) {
                    next = ITParse.string(data["continuation"]) ?? next
                }
            }
        }
        return (messages, next)
    }

    /// ライブチャット投稿。投稿用パラメータは動画ページ応答の
    /// liveChatRenderer から取れた場合のみ使える。認証はWEB文脈＋
    /// Cookie（TV文脈のOAuthトークンでは送れない）
    func sendLiveChat(params: String, text: String) async -> Bool {
        guard Settings.hasCookies else { return false }
        let body: [String: Any] = [
            "params": params,
            "clientMessageId": UUID().uuidString,
            "richMessage": ["textSegments": [["text": text]]],
        ]
        return (try? await post("live_chat/send_message", body: body,
                                authenticated: true,
                                forceWebAuth: true)) != nil
    }

    func account(forceRefresh: Bool = false) async -> AccountInfo? {
        guard Settings.isLoggedIn else { return nil }
        var debug: [String] = []
        // 1) account_menu（TV文脈認証）。応答キャッシュは
        // 600秒あるため、プル更新時はforceRefreshで取り直す
        if let json = try? await post("account/account_menu", body: [:],
                                      authenticated: true,
                                      forceRefresh: forceRefresh) {
            let info = ITParse.account(in: json)
            debug.append(Lf("menu: 名前%@", "\(info?.name.isEmpty == false ? L("有") : L("無"))")
                         + Lf(" アイコン%@", "\(info?.avatarURL != nil ? L("有") : L("無"))")
                         + " keys=[\(json.keys.sorted().joined(separator: ","))]")
            if let info, info.avatarURL != nil {
                Settings.accountAvatarURL =
                    info.avatarURL?.absoluteString ?? ""
                Settings.accountDebug = debug.joined(separator: " / ")
                return info
            }
            // 名前だけ取れた場合は guide でアイコンを補う
            if let info {
                if let guideInfo = await accountFromGuide(
                    debug: &debug, forceRefresh: forceRefresh),
                   guideInfo.avatarURL != nil {
                    Settings.accountAvatarURL =
                        guideInfo.avatarURL?.absoluteString ?? ""
                    Settings.accountDebug = debug.joined(separator: " / ")
                    return AccountInfo(name: info.name,
                                       handle: info.handle ?? guideInfo.handle,
                                       avatarURL: guideInfo.avatarURL)
                }
                // アイコンが取れなかったアカウントでは、前の
                // アカウントのアイコンをタブに残さない
                Settings.accountAvatarURL = ""
                Settings.accountDebug = debug.joined(separator: " / ")
                return info
            }
        } else {
            debug.append(L("menu: 取得失敗"))
        }
        // 2) guide（認証あり）
        if let info = await accountFromGuide(debug: &debug,
                                             forceRefresh: forceRefresh) {
            Settings.accountAvatarURL =
                info.avatarURL?.absoluteString ?? ""
            Settings.accountDebug = debug.joined(separator: " / ")
            return info
        }
        Settings.accountDebug = debug.joined(separator: " / ")
        return nil
    }

    private func accountFromGuide(debug: inout [String],
                                  forceRefresh: Bool = false) async -> AccountInfo? {
        guard let json = try? await post("guide", body: [:], authenticated: true,
                                         forceRefresh: forceRefresh) else {
            debug.append(L("guide: 取得失敗"))
            return nil
        }
        let info = ITParse.account(in: json)
        debug.append(Lf("guide: 名前%@", "\(info?.name.isEmpty == false ? L("有") : L("無"))")
                     + Lf(" アイコン%@", "\(info?.avatarURL != nil ? L("有") : L("無"))")
                     + " keys=[\(json.keys.sorted().joined(separator: ","))]")
        return info
    }
}

/// チャンネルページのタブ（params は InnerTube のタブ指定子、形状依存のためベストエフォート）
enum ChannelTab: String, CaseIterable {
    case home = "ホーム"
    case videos = "動画"
    case shorts = "ショート"
    case live = "ライブ"
    case playlists = "再生リスト"

    var params: String? {
        switch self {
        case .home: return nil
        case .videos: return "EgZ2aWRlb3PyBgQKAjoA"
        case .shorts: return "EgZzaG9ydHPyBgUKA5oBAA=="
        case .live: return "EgdzdHJlYW1z8gYECgJ6AA=="
        case .playlists: return "EglwbGF5bGlzdHPyBgQKAkIA"
        }
    }
}

// MARK: - 追加パーサー

extension ITParse {

    /// suggestqueries の JSONP 風応答 window.google.ac.h(["q",[["候補",0],...]])
    static func suggestions(from text: String) -> [String] {
        guard let start = text.firstIndex(of: "["),
              let end = text.lastIndex(of: "]"),
              start < end else { return [] }
        let jsonText = String(text[start...end])
        guard let data = jsonText.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data) as? [Any],
              parsed.count > 1,
              let items = parsed[1] as? [Any] else { return [] }
        return items.compactMap { item in
            if let pair = item as? [Any], let word = pair.first as? String {
                return word
            }
            return item as? String
        }
    }

    /// ショート項目の収集（reelItemRenderer / shortsLockupViewModel）
    static func shorts(in json: JDict) -> [VideoItem] {
        var result: [VideoItem] = []
        var seen = Set<String>()
        collectShorts(node: json, into: &result, seen: &seen)
        return result
    }

    private static func collectShorts(node: Any?, into result: inout [VideoItem],
                                      seen: inout Set<String>) {
        if let d = dict(node) {
            if let reel = dict(d["reelItemRenderer"]) {
                if let video = parseReelItem(reel), !seen.contains(video.id) {
                    seen.insert(video.id)
                    result.append(video)
                }
                return
            }
            if let lockup = dict(d["shortsLockupViewModel"]) {
                if let video = parseShortsLockup(lockup), !seen.contains(video.id) {
                    seen.insert(video.id)
                    result.append(video)
                }
                return
            }
            for value in d.values {
                collectShorts(node: value, into: &result, seen: &seen)
            }
        } else if let a = node as? [Any] {
            for value in a {
                collectShorts(node: value, into: &result, seen: &seen)
            }
        }
    }

    private static func parseReelItem(_ r: JDict) -> VideoItem? {
        guard let videoID = string(r["videoId"]), !videoID.isEmpty else { return nil }
        return VideoItem(
            id: videoID,
            title: text(r["headline"]) ?? "",
            channelID: "",
            channelTitle: "",
            thumbnailURL: shortsThumbnailURL(videoID: videoID),
            viewCountText: text(r["viewCountText"])
        )
    }

    private static func parseShortsLockup(_ r: JDict) -> VideoItem? {
        // videoId は onTap の reelWatchEndpoint か entityId 末尾から拾う
        var videoID: String?
        if let endpoint = dict(findValue(in: r, key: "reelWatchEndpoint")) {
            videoID = string(endpoint["videoId"])
        }
        if videoID == nil, let entityID = string(r["entityId"]) {
            // 例: "shorts-shelf-item-VIDEOID"
            let tail = entityID.split(separator: "-").last.map(String.init)
            if let tail, tail.count == 11 { videoID = tail }
        }
        guard let videoID, videoID.count == 11 else { return nil }

        let overlay = dict(r["overlayMetadata"])
        let title = text(overlay?["primaryText"]) ?? ""
        let viewText = text(overlay?["secondaryText"])
        return VideoItem(
            id: videoID,
            title: title,
            channelID: "",
            channelTitle: "",
            thumbnailURL: shortsThumbnailURL(videoID: videoID),
            viewCountText: viewText
        )
    }

    /// 通知リスト（notificationRenderer）
    static func notifications(in json: JDict) -> [NotificationItem] {
        var result: [NotificationItem] = []
        var seen = Set<String>()
        walk(json) { d in
            guard let r = dict(d["notificationRenderer"]) else { return }
            let message = text(r["shortMessage"]) ?? text(r["longMessage"]) ?? ""
            guard !message.isEmpty else { return }
            let id = string(r["notificationId"]) ?? message
            guard !seen.contains(id) else { return }
            seen.insert(id)

            var videoID: String?
            if let watch = dict(findValue(in: r["navigationEndpoint"],
                                          key: "watchEndpoint")) {
                videoID = string(watch["videoId"])
            }
            result.append(NotificationItem(
                id: id,
                message: message,
                timeText: text(r["sentTimeText"]),
                thumbnailURL: imageURL(r["thumbnail"]),
                videoID: videoID,
                channelID: channelID(in: r),
                isUnread: (r["read"] as? Bool) == false
            ))
        }
        return result
    }

    /// 通知のフォールバック（TV文脈 tile 形式）
    static func notificationsFromTiles(in json: JDict) -> [NotificationItem] {
        videos(in: json).map { video in
            NotificationItem(
                id: video.id,
                message: video.channelTitle.isEmpty
                    ? video.title
                    : "\(video.channelTitle): \(video.title)",
                timeText: video.publishedText,
                thumbnailURL: video.thumbnailURL,
                videoID: video.id,
                channelID: video.channelID.isEmpty ? nil : video.channelID,
                isUnread: false)
        }
    }

    /// 登録チャンネル一覧（channelRenderer / gridChannelRenderer / tile）。
    /// requireTitle=false は登録状態のID照合用
    static func channels(in json: JDict,
                         requireTitle: Bool = true) -> [ChannelItem] {
        var result: [ChannelItem] = []
        var seen = Set<String>()
        walk(json) { d in
            for key in ["channelRenderer", "gridChannelRenderer"] {
                // 応答全体を歩くため、おすすめ等の棚に混ざった
                // 未登録チャンネルも拾ってしまう。登録ボタンの状態が
                // 明示的に未登録のものは除く（不明なものは残す）
                guard let r = dict(d[key]),
                      subscribedState(in: r) != false,
                      let id = string(r["channelId"]) ?? channelID(in: r),
                      !seen.contains(id) else { continue }
                seen.insert(id)
                result.append(ChannelItem(
                    id: id,
                    title: text(r["title"]) ?? "",
                    descriptionText: "",
                    avatarURL: imageURL(r["thumbnail"]),
                    subscriberText: text(r["subscriberCountText"])
                        ?? text(r["videoCountText"])))
            }
            if let tile = dict(d["tileRenderer"]),
               subscribedState(in: tile) != false,
               let contentType = string(tile["contentType"]),
               contentType.contains("CHANNEL"),
               let id = string(tile["contentId"]),
               id.hasPrefix("UC"), !seen.contains(id) {
                seen.insert(id)
                let metadata = dict(dict(tile["metadata"])?["tileMetadataRenderer"])
                result.append(ChannelItem(
                    id: id,
                    title: text(metadata?["title"]) ?? "",
                    descriptionText: "",
                    avatarURL: imageURL(findValue(in: tile["header"], key: "thumbnail"))))
            }
        }
        return requireTitle
            ? result.filter { !$0.title.isEmpty }
            : result
    }

    /// 再生リスト項目（gridPlaylistRenderer / playlistRenderer /
    /// compactPlaylistRenderer（MWEBのチャンネル再生リストタブ）/
    /// lockup / TV文脈の tileRenderer）
    static func playlists(in json: JDict,
                          includeGuideEntries: Bool = false,
                          genericScan: Bool = false)
        -> [PlaylistItem] {
        var result: [PlaylistItem] = []
        var indexByID: [String: Int] = [:]
        // browseId 形式（VLPL…）で来ても素のID（PL…）に揃える。
        // 保存先指定など playlistId として使う箇所があるため
        func normalized(_ id: String) -> String {
            id.hasPrefix("VL") ? String(id.dropFirst(2)) : id
        }
        // playlistId／contentIdが無い形式では、遷移先
        // エンドポイント内のIDから拾う（browseIdはVL付き、
        // watch／playlistエンドポイントは素のID）
        func endpointPlaylistID(_ node: Any?) -> String? {
            var found: String?
            walkUntil(node) { d in
                if let browse = dict(d["browseEndpoint"]),
                   let id = string(browse["browseId"]),
                   id.hasPrefix("VL"), id.count > 2 {
                    found = String(id.dropFirst(2))
                } else if let watch = dict(d["watchEndpoint"]),
                          let id = string(watch["playlistId"]),
                          !id.isEmpty {
                    found = normalized(id)
                } else if let playlist = dict(
                            d["playlistEndpoint"]),
                          let id = string(playlist["playlistId"]),
                          !id.isEmpty {
                    found = normalized(id)
                } else if let watchPlaylist = dict(
                            d["watchPlaylistEndpoint"]),
                          let id = string(
                            watchPlaylist["playlistId"]),
                          !id.isEmpty {
                    found = normalized(id)
                }
                return found != nil
            }
            return found
        }
        // browse遷移先（VL…）だけから拾う版。動画タイルの
        // watchEndpoint内playlistId（再生中リスト）を
        // プレイリスト項目と誤認しないため、tile／guide系は
        // こちらを使う
        func browseEndpointPlaylistID(_ node: Any?) -> String? {
            var found: String?
            walkUntil(node) { d in
                if let browse = dict(d["browseEndpoint"]),
                   let id = string(browse["browseId"]),
                   id.hasPrefix("VL"), id.count > 2 {
                    found = String(id.dropFirst(2))
                }
                return found != nil
            }
            return found
        }
        // プレイリストIDらしい形か。contentTypeが欠ける／
        // 別表記になるTV応答でも、ID自体で判定できるように
        func isPlaylistLikeID(_ id: String?) -> Bool {
            guard let id else { return false }
            let bare = normalized(id)
            if ["WL", "LL"].contains(bare) { return true }
            // PL…（通常）／OLAK5uy_…（アルバム）／
            // RDCLAK5uy_…・RD…（ミックス）／UU…（アップロード）
            // 等。動画ID（11文字）・チャンネルID（UC…）と
            // 混ざらないよう、接頭辞・長さ・文字種で絞る
            guard bare.count >= 13, bare.count <= 64,
                  bare.allSatisfy({
                      $0.isLetter || $0.isNumber
                          || $0 == "_" || $0 == "-"
                  }) else { return false }
            return ["PL", "UU", "OL", "RD", "FL", "LP"]
                .contains(where: { bare.hasPrefix($0) })
        }
        // 同じプレイリストが複数の形式（lockup／renderer／tile）で
        // 返ることがあり、件数が片方にしか入っていない場合がある。
        // 先勝ちで捨てると件数不明のまま空判定できなくなるため、
        // 欠けている項目だけ後から補う
        func add(_ item: PlaylistItem) {
            if let index = indexByID[item.id] {
                if result[index].title.isEmpty {
                    result[index].title = item.title
                }
                if result[index].videoCountText == nil {
                    result[index].videoCountText = item.videoCountText
                }
                if result[index].thumbnailURL == nil {
                    result[index].thumbnailURL = item.thumbnailURL
                }
            } else {
                indexByID[item.id] = result.count
                result.append(item)
            }
        }
        // 「12 本の動画」「0曲」等の件数表現だけを抜き出す。
        // 数と単位が別々の部品に分かれている形式もあるため、
        // 呼び出し側で部品を結合してから渡す
        func countPhrase(in raw: String?) -> String? {
            guard var text = raw else { return nil }
            for (full, half) in zip("０１２３４５６７８９",
                                    "0123456789") {
                text = text.replacingOccurrences(
                    of: String(full), with: String(half))
            }
            let lower = text.lowercased()
            if lower.contains("動画なし") || lower.contains("曲なし")
                || lower.contains("no videos")
                || lower.contains("no songs") {
                return text
            }
            let units = ["本の動画", "videos", "video", "songs",
                         "song", "tracks", "track", "items",
                         "item", "episodes", "episode",
                         "本", "曲", "件", "個"]
            let chars = Array(lower)
            for i in chars.indices where chars[i].isNumber {
                if i > 0, chars[i - 1].isNumber
                    || chars[i - 1] == "," { continue }
                var j = i
                while j < chars.count,
                      chars[j].isNumber || chars[j] == "," {
                    j += 1
                }
                var k = j
                while k < chars.count, chars[k] == " " { k += 1 }
                guard k < chars.count else { continue }
                let rest = String(chars[k...])
                if let unit = units.first(
                    where: { rest.hasPrefix($0) }) {
                    return String(chars[i..<j]) + unit
                }
            }
            let trimmed = text.trimmingCharacters(
                in: .whitespaces)
            if !trimmed.isEmpty,
               trimmed.allSatisfy({ $0.isNumber || $0 == "," }) {
                return trimmed
            }
            return nil
        }
        // TV tileのプレイリスト判定。contentTypeが
        // TILE_CONTENT_TYPE_PLAYLIST等なら、contentIdの
        // 接頭辞・長さが既知の形でなくてもプレイリストとして
        // 拾う（実機診断2026-12-22: tileRendererが50/3件
        // あるのに各1件しか拾えていなかった）。重なり表示
        // （thumbnailOverlayStackingEffectRenderer）も
        // プレイリスト／アルバムの印として使う
        func tileIsPlaylist(_ tile: JDict) -> Bool {
            let type = string(tile["contentType"]) ?? ""
            if type.contains("CHANNEL") || type.contains("VIDEO") {
                return false
            }
            if ["PLAYLIST", "ALBUM", "PODCAST", "SHOW",
                "COURSE"].contains(where: { type.contains($0) }) {
                return true
            }
            if isPlaylistLikeID(string(tile["contentId"])) {
                return true
            }
            if browseEndpointPlaylistID(
                tile["onSelectCommand"]) != nil {
                return true
            }
            return findValue(
                in: tile["header"],
                key: "thumbnailOverlayStackingEffectRenderer")
                != nil
        }
        // TV tileのプレイリストID。contentIdを最優先し、
        // 無ければ遷移先（browse VL…／playlistEndpoint／
        // watchPlaylistEndpoint／watchEndpoint内playlistId）
        // から拾う。watchEndpoint内playlistIdは、動画タイルの
        // 再生中リスト誤認を避けるため、プレイリスト判定が
        // 付いたtileでのみ使う
        func tilePlaylistID(_ tile: JDict) -> String? {
            if let id = string(tile["contentId"]), !id.isEmpty,
               !id.hasPrefix("UC"),
               id.count != 11 || isPlaylistLikeID(id) {
                return normalized(id)
            }
            for key in ["onSelectCommand", "navigationEndpoint",
                        "onTap", "command", "endpoint"] {
                if let id = endpointPlaylistID(tile[key]) {
                    return id
                }
            }
            return nil
        }
        // サムネイルのバッジ／オーバーレイに入る件数。
        // lockup形式では件数はメタ行ではなく
        // collectionThumbnail のバッジ（「12 本の動画」等）側に
        // 入るため、メタ行だけ見ていると件数不明になる
        func badgeCountText(in node: Any?) -> String? {
            var found: String?
            walk(node) { d in
                guard found == nil else { return }
                if let badge = dict(d["thumbnailBadgeViewModel"]),
                   let phrase = countPhrase(
                       in: text(badge["text"])) {
                    found = phrase
                } else if let overlay = dict(
                    d["thumbnailOverlayTimeStatusRenderer"]),
                    let phrase = countPhrase(
                        in: text(overlay["text"])) {
                    found = phrase
                } else if let stacking = dict(
                    d["thumbnailOverlayStackingEffectRenderer"]),
                    let phrase = countPhrase(
                        in: text(stacking["text"])) {
                    found = phrase
                }
            }
            return found
        }
        // メタ行の部品テキストを結合して件数を拾う
        // （数と単位が別部品の形式に対応）
        func metadataCountText(in node: Any?) -> String? {
            var parts: [String] = []
            walk(node) { d in
                if let t = text(d["text"]) ?? text(d["simpleText"]),
                   !parts.contains(t) {
                    parts.append(t)
                }
            }
            return countPhrase(in: parts.joined(separator: " "))
        }
        walk(json) { d in
            // チャンネル取得はMWEB文脈のため、再生リストタブは
            // compactPlaylistRendererで返る（VM実測2026-12-21）。
            // これを拾えず全チャンネルで空になっていた
            for key in ["gridPlaylistRenderer", "playlistRenderer",
                        "compactPlaylistRenderer"] {
                guard let r = dict(d[key]),
                      let rawID = string(r["playlistId"])
                        ?? endpointPlaylistID(
                            r["navigationEndpoint"])
                        ?? endpointPlaylistID(r["onTap"])
                else { continue }
                let numericCount = (r["videoCount"] as? Int)
                    .map { String($0) } ?? string(r["videoCount"])
                add(PlaylistItem(
                    id: normalized(rawID),
                    title: text(r["title"])
                        ?? text(r["headline"])
                        ?? text(r["name"])
                        ?? text(r["accessibility"]) ?? "",
                    // compact形式のShortTextは数字だけ（「42」）で
                    // 単位が無いため、単位付きのvideoCountTextを先に見る
                    videoCountText: countPhrase(
                        in: text(r["videoCountText"]))
                        ?? countPhrase(in: text(r["videoCountShortText"]))
                        ?? countPhrase(in: numericCount)
                        ?? badgeCountText(in: r["thumbnailOverlays"]),
                    thumbnailURL: imageURL(r["thumbnail"])
                        ?? imageURL(findValue(in: r["thumbnails"], key: "thumbnails"))
                ))
            }
            if let lockup = dict(d["lockupViewModel"]),
               (string(lockup["contentType"])?
                    .contains("PLAYLIST") == true
                || isPlaylistLikeID(
                    string(lockup["contentId"]))),
               let rawID = string(lockup["contentId"])
                ?? endpointPlaylistID(lockup["rendererContext"])
                ?? endpointPlaylistID(lockup["onTap"]) {
                let metadata = dict(dict(lockup["metadata"])?["lockupMetadataViewModel"])
                add(PlaylistItem(
                    id: normalized(rawID),
                    title: text(metadata?["title"])
                        ?? text(lockup["title"])
                        ?? text(lockup["accessibility"]) ?? "",
                    videoCountText: badgeCountText(
                        in: lockup["contentImage"])
                        ?? metadataCountText(
                            in: metadata?["metadata"]),
                    thumbnailURL: imageURL(findValue(in: lockup["contentImage"],
                                                      key: "image"))
                ))
            }
            // TVHTML5 文脈（OAuthログイン時のライブラリ等）は
            // tileRenderer で返る。contentTypeが
            // TILE_CONTENT_TYPE_PLAYLIST等ならcontentIdの形を
            // 問わず拾い、重なり表示・browse遷移先VL…でも
            // 判定する。動画／チャンネルtileは拾わない
            if let tile = dict(d["tileRenderer"]),
               tileIsPlaylist(tile),
               let rawID = tilePlaylistID(tile) {
                let metadata = dict(dict(tile["metadata"])?["tileMetadataRenderer"])
                let header = dict(dict(tile["header"])?["tileHeaderRenderer"])
                add(PlaylistItem(
                    id: normalized(rawID),
                    title: text(metadata?["title"])
                        ?? text(tile["title"])
                        ?? text(tile["accessibility"]) ?? "",
                    videoCountText: badgeCountText(
                        in: header?["thumbnailOverlays"])
                        ?? metadataCountText(
                            in: metadata?["lines"]),
                    thumbnailURL: imageURL(findValue(in: tile["header"],
                                                      key: "thumbnail"))
                ))
            }
            // guide（左ナビ相当）の項目。遷移先がVL…のもの
            // だけをプレイリストとして拾う（登録チャンネル等は
            // browseIdがUC…のため混ざらない）。一覧取得の
            // フォールバック用
            for key in ["guideEntryRenderer",
                        "compactLinkRenderer"]
            where includeGuideEntries {
                guard let r = dict(d[key]),
                      let rawID = browseEndpointPlaylistID(
                        r["navigationEndpoint"])
                        ?? browseEndpointPlaylistID(r["endpoint"])
                        ?? browseEndpointPlaylistID(r["onTap"])
                else { continue }
                add(PlaylistItem(
                    id: normalized(rawID),
                    title: text(r["title"])
                        ?? text(r["formattedTitle"])
                        ?? text(r["accessibility"]) ?? "",
                    videoCountText: nil,
                    thumbnailURL: imageURL(r["thumbnail"])
                        ?? imageURL(findValue(
                            in: r["icon"], key: "thumbnails"))
                ))
            }
        }
        // 汎用スキャン（自分のプレイリスト一覧取得時だけ）。
        // 既存renderer形式で拾えない応答でも、プレイリスト
        // IDらしい値と近傍のタイトルが同じ辞書にあれば拾う。
        // 動画項目（videoId持ち）と、watchEndpoint内の
        // playlistId（再生中リスト）は拾わない。チャンネル
        // 項目（UC…／CHANNEL）もID形で除外される
        if genericScan {
            func genericTitle(_ d: JDict) -> String? {
                if let title = text(d["title"])
                    ?? text(d["headline"])
                    ?? text(d["name"])
                    ?? text(d["formattedTitle"])
                    ?? text(d["accessibility"]) {
                    return title
                }
                let metadata = dict(d["metadata"])
                return text(metadata?["title"])
                    ?? text(dict(metadata?[
                        "lockupMetadataViewModel"])?["title"])
                    ?? text(dict(metadata?[
                        "tileMetadataRenderer"])?["title"])
            }
            func endpointCandidate(_ node: Any?) -> String? {
                guard let d = dict(node) else { return nil }
                // browse遷移先VL…／playlistEndpointは
                // プレイリスト遷移そのものなので、IDの
                // 接頭辞が既知の形でなくても拾う
                if let browse = dict(d["browseEndpoint"]),
                   let id = string(browse["browseId"]),
                   id.hasPrefix("VL"), id.count > 2 {
                    return normalized(id)
                }
                for key in ["playlistEndpoint",
                            "watchPlaylistEndpoint"] {
                    if let playlist = dict(d[key]),
                       let id = string(playlist["playlistId"]),
                       !id.isEmpty {
                        return normalized(id)
                    }
                }
                // commandExecutorCommand.commands[*] の中に
                // 遷移先が入るTV形式
                if let executor = dict(
                    d["commandExecutorCommand"]) {
                    for command in array(executor["commands"]) {
                        if let found = endpointCandidate(command) {
                            return found
                        }
                    }
                }
                return nil
            }
            func scan(_ node: Any?) {
                if let array = node as? [Any] {
                    for element in array { scan(element) }
                    return
                }
                guard let d = dict(node) else { return }
                if d["videoId"] == nil,
                   string(d["contentType"])?
                       .contains("CHANNEL") != true {
                    var candidate: String?
                    for key in ["playlistId", "contentId"] {
                        if let id = string(d[key]),
                           isPlaylistLikeID(id) {
                            candidate = normalized(id)
                            break
                        }
                    }
                    if candidate == nil,
                       let id = string(d["browseId"]),
                       id.hasPrefix("VL"), id.count > 2 {
                        candidate = normalized(id)
                    }
                    // contentTypeがプレイリスト系なら
                    // contentIdの形を問わない
                    if candidate == nil,
                       let type = string(d["contentType"]),
                       ["PLAYLIST", "ALBUM", "PODCAST",
                        "SHOW", "COURSE"].contains(
                            where: { type.contains($0) }),
                       let id = string(d["contentId"]),
                       !id.isEmpty, !id.hasPrefix("UC") {
                        candidate = normalized(id)
                    }
                    if candidate == nil {
                        for key in ["navigationEndpoint", "onTap",
                                    "onSelectCommand", "command",
                                    "endpoint"] {
                            if let found = endpointCandidate(
                                d[key]) {
                                candidate = found
                                break
                            }
                        }
                    }
                    if let candidate,
                       let title = genericTitle(d),
                       !title.isEmpty,
                       !["再生リストに保存", "保存", "共有",
                         "Save to playlist", "Save", "Share"]
                           .contains(title) {
                        add(PlaylistItem(
                            id: candidate,
                            title: title,
                            videoCountText: countPhrase(
                                in: text(d["videoCountText"]))
                                ?? countPhrase(
                                    in: text(
                                        d["videoCountShortText"]))
                                ?? badgeCountText(
                                    in: d["thumbnailOverlays"])
                                ?? metadataCountText(
                                    in: dict(d["metadata"])?[
                                        "lines"]),
                            thumbnailURL: imageURL(d["thumbnail"])
                                ?? imageURL(findValue(
                                    in: d["contentImage"],
                                    key: "image"))
                                ?? imageURL(findValue(
                                    in: d["header"],
                                    key: "thumbnail"))))
                    }
                }
                for value in d.values { scan(value) }
            }
            scan(json)
        }
        // タイトルがどの経路でも取れない項目も落とさない。
        // 空表示のままでは保存先選択等で選べないため、
        // 汎用名で表示する
        for index in result.indices
        where result[index].title.isEmpty {
            result[index].title = L("再生リスト")
        }
        return result
    }

    /// 診断用に、tileRendererの内訳を集計する。
    /// プレイリスト判定で拾えた数／動画として除外した数／
    /// 判定不能数と、contentType別の件数だけを出し、
    /// タイトル・IDは含めない
    static func tileDiagnostic(in json: JDict) -> String? {
        var picked = 0
        var video = 0
        var unknown = 0
        var types: [String: Int] = [:]
        walk(json) { d in
            guard let tile = dict(d["tileRenderer"]) else {
                return
            }
            let type = string(tile["contentType"]) ?? "(none)"
            types[type, default: 0] += 1
            let contentID = string(tile["contentId"]) ?? ""
            let stacking = findValue(
                in: tile["header"],
                key: "thumbnailOverlayStackingEffectRenderer")
                != nil
            let playlistType = ["PLAYLIST", "ALBUM",
                                "PODCAST", "SHOW", "COURSE"]
                .contains(where: { type.contains($0) })
            if !type.contains("CHANNEL"),
               !type.contains("VIDEO"),
               playlistType || stacking
                || contentID.hasPrefix("PL")
                || contentID.hasPrefix("OL")
                || contentID.hasPrefix("RD")
                || contentID.hasPrefix("UU") {
                picked += 1
            } else if type.contains("VIDEO")
                        || contentID.count == 11 {
                video += 1
            } else {
                unknown += 1
            }
        }
        guard picked + video + unknown > 0 else { return nil }
        let typeText = types.sorted {
            $0.value != $1.value
                ? $0.value > $1.value : $0.key < $1.key
        }.prefix(6).map { "\($0.key):\($0.value)" }
            .joined(separator: ",")
        return "tiles=[playlist:\(picked),video:\(video),"
            + "unknown:\(unknown)] types=[\(typeText)]"
    }

    /// 診断用に、応答内のrenderer／viewModel種別を集計する
    /// （多い順に最大12種。タイトル・IDは含めない）
    static func rendererCounts(in json: JDict)
        -> [(key: String, value: Int)] {
        var counts: [String: Int] = [:]
        walk(json) { d in
            for key in d.keys
            where key.hasSuffix("Renderer")
                || key.hasSuffix("ViewModel") {
                counts[key, default: 0] += 1
            }
        }
        return counts.sorted {
            $0.value != $1.value
                ? $0.value > $1.value : $0.key < $1.key
        }.prefix(12).map { (key: $0.key, value: $0.value) }
    }

    /// 再生リスト一覧と同じ棚／グリッド内にある
    /// continuationトークンだけを拾う。応答全体から
    /// 最後のトークンを拾うfeedContinuationと違い、
    /// 履歴等の別棚の続きを再生リスト一覧の続きとして
    /// 辿らないためのもの。
    /// 判定は「再生リスト項目を含む配列の直下要素に
    /// continuation項目が並んでいる」形と、棚辞書直下に
    /// continuationsが付いている形に限る
    static func playlistContinuations(in json: JDict) -> [String] {
        var tokens: [String] = []
        func appendToken(_ token: String?) {
            guard let token, !token.isEmpty,
                  !tokens.contains(token) else { return }
            tokens.append(token)
        }
        func isPlaylistItem(_ d: JDict) -> Bool {
            for key in ["gridPlaylistRenderer", "playlistRenderer",
                        "compactPlaylistRenderer"] {
                if dict(d[key]) != nil { return true }
            }
            if let lockup = dict(d["lockupViewModel"]),
               string(lockup["contentType"])?
                   .contains("PLAYLIST") == true {
                return true
            }
            if let tile = dict(d["tileRenderer"]) {
                let type = string(tile["contentType"]) ?? ""
                if !type.contains("CHANNEL"),
                   !type.contains("VIDEO"),
                   ["PLAYLIST", "ALBUM", "PODCAST",
                    "SHOW", "COURSE"].contains(
                        where: { type.contains($0) })
                    || ["PL", "UU", "OL", "RD"].contains(
                        where: {
                            string(tile["contentId"])?
                                .hasPrefix($0) == true
                        })
                    || findValue(
                        in: tile["header"],
                        key: "thumbnailOverlayStackingEffectRenderer")
                        != nil {
                    return true
                }
            }
            return false
        }
        // continuation項目そのもの、または薄いラッパー
        // （richItemRenderer > content等）の中のトークン。
        // 棚辞書のように深い位置にあるものは拾わない
        func directToken(_ node: Any?, depth: Int = 0) -> String? {
            guard depth <= 2, let d = dict(node) else {
                return nil
            }
            if let item = dict(d["continuationItemRenderer"]),
               let endpoint = dict(item["continuationEndpoint"]),
               let command = dict(endpoint["continuationCommand"]),
               let token = string(command["token"]) {
                return token
            }
            for key in ["nextContinuationData",
                        "reloadContinuationData"] {
                if let data = dict(d[key]),
                   let token = string(data["continuation"]) {
                    return token
                }
            }
            for (key, value) in d
            where key != "contents" && key != "sections"
                && key != "tabs" {
                if let token = directToken(value, depth: depth + 1) {
                    return token
                }
            }
            return nil
        }
        func collect(_ node: Any?) -> Bool {
            if let array = node as? [Any] {
                var childHasPlaylist: [Bool] = []
                for element in array {
                    childHasPlaylist.append(collect(element))
                }
                if childHasPlaylist.contains(true) {
                    for (element, hasPlaylist)
                    in zip(array, childHasPlaylist)
                    where !hasPlaylist {
                        appendToken(directToken(element))
                    }
                }
                return childHasPlaylist.contains(true)
            }
            guard let d = dict(node) else { return false }
            if isPlaylistItem(d) { return true }
            var hasPlaylist = false
            for value in d.values {
                if collect(value) { hasPlaylist = true }
            }
            // 棚辞書直下のcontinuations（contentsの外に
            // 続きトークンが付く形）
            if hasPlaylist {
                if let item = dict(d["continuationItemRenderer"]) {
                    appendToken(directToken(
                        ["continuationItemRenderer": item]))
                }
                for entry in array(d["continuations"]) {
                    appendToken(directToken(entry))
                }
                for key in ["nextContinuationData",
                            "reloadContinuationData"] {
                    if let data = dict(d[key]) {
                        appendToken(string(data["continuation"]))
                    }
                }
            }
            return hasPlaylist
        }
        _ = collect(json)
        return tokens
    }

    /// レスポンス内の thumbnails 配列を汎用走査し、
    /// アカウント画像らしいホスト（yt3/googleusercontent）の最大画像を拾う
    static func largestThumbnail(in json: JDict) -> URL? {
        var best: (width: Int, url: URL)?
        walk(json) { d in
            for thumb in array(d["thumbnails"]).compactMap({ dict($0) }) {
                guard let urlText = string(thumb["url"]),
                      urlText.contains("yt3.") || urlText.contains("googleusercontent")
                else { continue }
                let width = (thumb["width"] as? Int) ?? 0
                let normalized = urlText.hasPrefix("//") ? "https:" + urlText : urlText
                if let url = URL(string: normalized),
                   width > (best?.width ?? -1) {
                    best = (width, url)
                }
            }
        }
        return best?.url
    }

    /// アカウント情報（activeAccountHeaderRenderer）
    static func account(in json: JDict) -> AccountInfo? {
        let header = dict(findValue(in: json, key: "activeAccountHeaderRenderer"))
            ?? dict(findValue(in: json, key: "accountHeaderRenderer"))
            ?? json
        let name = text(header["accountName"])
            ?? text(header["channelName"])
            ?? findText(in: header, key: "accountName")
            ?? ""
        let avatar = imageURL(header["accountPhoto"])
            ?? imageURL(findValue(in: header, key: "accountPhoto"))
            ?? imageURL(findValue(in: header, key: "avatar"))
            ?? largestThumbnail(in: json)
        guard !name.isEmpty || avatar != nil else { return nil }
        return AccountInfo(
            name: name.isEmpty ? L("アカウント") : name,
            handle: text(header["channelHandle"]) ?? findText(in: header, key: "channelHandle"),
            avatarURL: avatar
        )
    }
}


/// InnerTube読み取り応答の短時間メモリキャッシュ＋同時重複リクエスト合流。
/// 応答は展開後1MB級でオブジェクト化すると数MB級になり得るため
/// 件数を絞る（最大12件、古いものから破棄）。
final class ResponseCache {
    static let shared = ResponseCache()
    private let lock = NSLock()
    private var entries: [String: (expires: Date, json: [String: Any])] = [:]
    private var order: [String] = []
    /// 取得中タスクは世代ID付きで保持する。forceRefreshや
    /// clearAllで置き換えられた古い取得が後から完了しても、
    /// 世代が合わなければキャッシュへ書き戻さない
    private var tasks: [String: (id: UUID,
                                 task: Task<[String: Any], Error>)] = [:]

    enum Begin {
        case hit([String: Any])
        case join(Task<[String: Any], Error>)
        case owner(UUID, Task<[String: Any], Error>)
    }

    /// キャッシュ参照・取得中への合流・新規取得の登録を
    /// 1回のロックで決める。参照と登録が分かれていると
    /// 同時呼び出しで同じ取得が二重に走り、後から終わった
    /// 古い方が新しいキャッシュを上書きし得る。
    /// makeTaskは新規取得が確定した時だけロック内で呼ばれる
    /// （Task生成自体は即時実行ではなく、取得本体は
    /// ResponseCacheへ触れないためロック保持で詰まらない）
    func begin(_ key: String, forceRefresh: Bool,
               makeTask: () -> Task<[String: Any], Error>) -> Begin {
        lock.lock(); defer { lock.unlock() }
        if !forceRefresh {
            if let entry = entries[key] {
                if entry.expires > Date() { return .hit(entry.json) }
                entries[key] = nil
                order.removeAll { $0 == key }
            }
            if let inFlight = tasks[key] {
                return .join(inFlight.task)
            }
        }
        let id = UUID()
        let task = makeTask()
        tasks[key] = (id, task)
        return .owner(id, task)
    }

    func finish(_ key: String, id: UUID,
                json: [String: Any], ttl: TimeInterval) {
        lock.lock(); defer { lock.unlock() }
        guard tasks[key]?.id == id else { return }
        tasks[key] = nil
        order.removeAll { $0 == key }
        order.append(key)
        entries[key] = (Date().addingTimeInterval(ttl), json)
        while order.count > 12 {
            entries[order.removeFirst()] = nil
        }
    }

    func fail(_ key: String, id: UUID) {
        lock.lock(); defer { lock.unlock() }
        guard tasks[key]?.id == id else { return }
        tasks[key] = nil
    }

    func clearAll() {
        lock.lock(); defer { lock.unlock() }
        entries.removeAll()
        order.removeAll()
        // 取得中も外す。外さないと書き込み後の再取得が
        // 書き込み前の取得へ合流したり、その完了で
        // 古い応答がキャッシュへ復活したりする。
        // 既に合流済みの呼び出し元はタスク参照を持つので
        // 結果自体は従来通り受け取る
        tasks.removeAll()
    }

    /// ストレージ管理用
    var cachedCount: Int {
        lock.lock(); defer { lock.unlock() }
        let now = Date()
        entries = entries.filter { $0.value.expires > now }
        order = order.filter { entries[$0] != nil }
        return entries.count
    }
}
