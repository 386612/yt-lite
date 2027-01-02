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

/// コメント並び替え（人気順／新しい順／時刻に合わせて）の
/// 継続トークン。WEB応答の並び替えメニュー
/// （sortFilterSubMenuRenderer）から拾う。
/// MWEB応答にはメニューが無いため、切り替え時にWEBで取り直す
struct CommentSortTokens {
    var top: String?
    var newest: String?
    /// 「時刻に合わせて」順（弾幕・時間指定チップ用）
    var timed: String? = nil
}

struct WatchPage {
    var video: VideoItem?
    var channel: ChannelItem?
    var upNext: [VideoItem]
    var commentsContinuation: String?
    /// コメント並び替えトークン（WEB watch応答のメニューから。
    /// MWEB watch応答には無いためnilのことがある）
    var commentsSortTokens: CommentSortTokens? = nil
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
    /// 配信終了後のチャットリプレイかどうか
    /// （liveChatRenderer.isReplay。終了済みライブのみ true）
    var liveChatIsReplay: Bool = false
    /// ライブチャット投稿params（watch応答の入力欄から
    /// 取れた場合。ポーリング応答には入っていない）
    var liveChatSendParams: String? = nil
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

/// チャンネルホームの棚（人気の動画／ショート／
/// チャンネル一覧など）。公式のホームタブと同じく
/// 横スクロールのセクションとして表示する
struct ChannelHomeSection: Identifiable {
    var id: String
    var title: String
    var videos: [VideoItem] = []
    var shorts: [VideoItem] = []
    var channels: [ChannelItem] = []
    var playlists: [PlaylistItem] = []

    var isEmpty: Bool {
        videos.isEmpty && shorts.isEmpty
            && channels.isEmpty && playlists.isEmpty
    }
}

struct ChannelPage {
    var channel: ChannelItem?
    var videos: [VideoItem]
    var continuation: String?
    var playlists: [PlaylistItem] = []
    /// ホームタブのセクション棚（取れた場合のみ）
    var sections: [ChannelHomeSection] = []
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
        // 記憶はアカウントごとに分け6時間で期限切れ。
        // 以前はアカウント非依存で"search"記憶を次回
        // 消していたため二重取得が1回おきに再発していた
        func rememberedSource() -> String? {
            guard let raw = UserDefaults.standard
                    .string(forKey: lastSourceKey)
            else { return nil }
            let parts = raw.split(separator: "|", maxSplits: 2)
            guard parts.count == 3,
                  String(parts[1]) == Auth.loginScope,
                  let at = Double(parts[2]),
                  Date().timeIntervalSince1970 - at < 6 * 3600
            else { return nil }
            return String(parts[0])
        }
        func rememberSource(_ value: String) {
            UserDefaults.standard.set(
                value + "|" + Auth.loginScope + "|"
                    + String(Date().timeIntervalSince1970),
                forKey: lastSourceKey)
        }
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
            let last = rememberedSource()
            if Settings.isLoggedIn && last != "search" {
                do {
                    let tvPage = try await feed(browseID: "FEwhat_to_watch",
                                                continuation: nil,
                                                authenticated: true,
                                                forceRefresh: forceRefresh)
                    let usable = tvPage.videos.filter { !$0.title.isEmpty }
                    Settings.homeDebug = "TVホーム: 取得\(tvPage.videos.count)件 有効\(usable.count)件"
                    if !usable.isEmpty {
                        rememberSource("tv")
                        return FeedPage(videos: usable,
                                        continuation: tvPage.continuation,
                                        continuationSource: "tv")
                    }
                    Self.recordDiagLine(
                        key: Diag.data, label: "home:fallback",
                        line: "home: TV取得\(tvPage.videos.count)件"
                            + " 有効0件→検索代替")
                } catch {
                    // キャンセルで検索代替へ落とすと取得元の
                    // 記録まで汚れるため、そのまま投げる
                    if error is CancellationError { throw error }
                    Self.recordDiagLine(
                        key: Diag.data, label: "home:fallback",
                        line: "home: TV取得失敗"
                            + " \(Self.diagErrorText(error))"
                            + "→検索代替")
                }
                rememberSource("search")
                if Settings.homeDebug.isEmpty || !Settings.homeDebug.hasPrefix("TVホーム: 取得") {
                    Settings.homeDebug = "TVホーム: 取得失敗→検索代替"
                } else {
                    Settings.homeDebug += "→検索代替"
                }
            } else if !Settings.isLoggedIn {
                Settings.homeDebug = "未ログイン→検索代替"
            } else {
                Settings.homeDebug = "前回TV空のため検索代替（6時間後に再試行）"
            }
            if Task.isCancelled { throw CancellationError() }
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
        guard Settings.isLoggedIn else {
            Self.recordDiagLine(
                key: Diag.data, label: "browse:FEsubscriptions",
                line: "browse:FEsubscriptions: 未ログインで中止")
            throw APIError.loginRequired
        }
        return try await feed(browseID: "FEsubscriptions", continuation: continuation, authenticated: true, forceRefresh: forceRefresh, cacheScope: "subscriptions")
    }

    func history(continuation: String? = nil,
                 forceRefresh: Bool = false) async throws -> FeedPage {
        guard Settings.isLoggedIn else {
            Self.recordDiagLine(
                key: Diag.data, label: "browse:FEhistory",
                line: "browse:FEhistory: 未ログインで中止")
            throw APIError.loginRequired
        }
        return try await feed(browseID: "FEhistory", continuation: continuation, authenticated: true, forceRefresh: forceRefresh, includeShorts: true)
    }

    private func feed(browseID: String, continuation: String?, authenticated: Bool = false, forceRefresh: Bool = false, cacheScope: String? = nil, includeShorts: Bool = false) async throws -> FeedPage {
        var body: [String: Any] = [:]
        if let continuation {
            body["continuation"] = continuation
        } else {
            body["browseId"] = browseID
        }
        let json = try await post("browse", body: body, authenticated: authenticated,
                                  forceRefresh: forceRefresh,
                                  cacheScope: cacheScope)
        if browseID == "FEhistory" {
            Self.recordHistorySections(json: json)
        }
        var parsed = ITParse.feedVideos(in: json, includeShorts: includeShorts)
        if browseID == "FEhistory" {
            Self.applyHistorySections(
                json: json, videos: &parsed.videos)
        }
        if parsed.videos.isEmpty {
            Self.recordDataZero(
                label: "browse:\(browseID)"
                    + (continuation != nil ? ":cont" : ""),
                json: json,
                detail: "continuation有無="
                    + "\(parsed.continuation != nil)")
        }
        return FeedPage(videos: parsed.videos,
                        continuation: parsed.continuation)
    }

    /// 履歴の日付セクションを動画へ割り当てる
    static func applyHistorySections(
        json: [String: Any],
        videos: inout [VideoItem]) {
        var sectionByID: [String: String] = [:]
        func text(of node: Any?) -> String {
            guard let dict = node as? [String: Any]
            else { return "" }
            if let simple = dict["simpleText"] as? String {
                return simple
            }
            if let runs = dict["runs"] as? [[String: Any]] {
                return runs.compactMap {
                    $0["text"] as? String
                }.joined()
            }
            return ""
        }
        func walk(_ node: Any, depth: Int) {
            guard depth < 14 else { return }
            if let dict = node as? [String: Any] {
                if let section = dict["itemSectionRenderer"]
                    as? [String: Any],
                   let header = section["header"]
                    as? [String: Any] {
                    var title = ""
                    for value in header.values {
                        if let inner = value
                            as? [String: Any] {
                            let candidate = text(
                                of: inner["title"])
                            if !candidate.isEmpty {
                                title = candidate
                            }
                        }
                    }
                    if !title.isEmpty {
                        let page = ITParse.feedVideos(
                            in: section,
                            includeShorts: true)
                        for video in page.videos
                        where sectionByID[video.id] == nil {
                            sectionByID[video.id] = title
                        }
                    }
                }
                for value in dict.values {
                    walk(value, depth: depth + 1)
                }
            } else if let array = node as? [Any] {
                for value in array {
                    walk(value, depth: depth + 1)
                }
            }
        }
        walk(json, depth: 0)
        for index in videos.indices {
            videos[index].historySection =
                sectionByID[videos[index].id]
        }
    }

    /// 履歴応答の日付セクション見出し診断。
    /// itemSectionRenderer等のheader文字列を数える
    static func recordHistorySections(json: [String: Any]) {
        var titles: [String] = []
        func text(of node: Any?) -> String {
            guard let dict = node as? [String: Any]
            else { return "" }
            if let simple = dict["simpleText"] as? String {
                return simple
            }
            if let runs = dict["runs"] as? [[String: Any]] {
                return runs.compactMap {
                    $0["text"] as? String
                }.joined()
            }
            return ""
        }
        func walk(_ node: Any, depth: Int) {
            guard depth < 14, titles.count < 20 else { return }
            if let dict = node as? [String: Any] {
                for key in ["itemSectionRenderer",
                            "sectionListRenderer",
                            "richSectionRenderer",
                            "shelfRenderer"] {
                    if let section = dict[key]
                        as? [String: Any],
                       let header = section["header"]
                        as? [String: Any] {
                        for value in header.values {
                            if let inner = value
                                as? [String: Any] {
                                let title = text(
                                    of: inner["title"])
                                if !title.isEmpty {
                                    titles.append(title)
                                }
                            }
                        }
                    }
                }
                for value in dict.values {
                    walk(value, depth: depth + 1)
                }
            } else if let array = node as? [Any] {
                for value in array {
                    walk(value, depth: depth + 1)
                }
            }
        }
        walk(json, depth: 0)
        recordDiagLine(
            key: Diag.data, label: "historySections",
            line: "historySections: "
                + (titles.isEmpty
                   ? "見出しなし"
                   : titles.joined(separator: " / ")))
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
        if parsed.videos.isEmpty {
            Self.recordDataZero(
                label: "search"
                    + (continuation != nil ? ":cont" : ""),
                json: json,
                detail: "continuation有無="
                    + "\(parsed.continuation != nil)")
        }
        return FeedPage(videos: parsed.videos,
                        continuation: parsed.continuation,
                        continuationSource: "search:\(query)")
    }

    // MARK: - 動画ページ / コメント

    /// 動画ページはWEBゲスト取得に統一。MWEB応答には古い
    /// プレミア由来を示す情報が無く、チャットリプレイを
    /// 判定できない（2026-12-26実測: gkubheGDwiE）。
    /// 読み取りはゲスト固定のため、登録/いいね初期状態は
    /// ゲスト表示になる（登録状態はFEchannels照合）
    func watch(videoID: String,
               forceRefresh: Bool = false) async throws -> WatchPage {
        let json = try await post("next", body: ["videoId": videoID],
                                  forceRefresh: forceRefresh,
                                  diagName: "watch:web")
        let page = ITParse.watchPage(in: json, videoID: videoID)
        if (page.video?.title ?? "").isEmpty
            || page.upNext.isEmpty {
            Self.recordDataZero(
                label: "watch:web", json: json,
                detail: "title有無="
                    + "\(!(page.video?.title ?? "").isEmpty)"
                    + " upNext=\(page.upNext.count)"
                    + " chat有無="
                    + "\(page.liveChatContinuation != nil)"
                    + " comments有無="
                    + "\(page.commentsContinuation != nil)")
        }
        return page
    }

    /// コメント投稿用パラメータの構築。
    /// createCommentParamsは認証済みコメント欄
    /// （commentsHeaderRenderer.createRenderer.
    /// commentSimpleboxRenderer）にだけ入るため、WEBゲスト
    /// 応答には含まれない（実機で取得失敗を確認）。
    /// 以前は毎回WEB next（約115KB wire）を取得して捨てて
    /// いたため、取得せずvideoIDからprotobuf形式で直接
    /// 構築する。構築形式はYouTube.jsの
    /// encodeCommentParams準拠:
    /// CreateCommentParams{video_id=2, params{index=1}=5,
    /// number=10}、index=0、number=7、base64を
    /// percent-encodeした文字列。投稿自体はTV＋OAuth。
    func createCommentParams(videoID: String) async -> String? {
        let constructed = Self.constructedCommentParams(
            videoID: videoID)
        Self.recordDiagLine(
            key: Diag.write, label: "commentParams",
            line: "commentParams: route=構築"
                + "（protobuf生成・取得なし）")
        return constructed
    }

    /// createCommentParamsをvideoIDから構築する
    static func constructedCommentParams(
        videoID: String) -> String {
        var data = Data()
        data.append(protoString(field: 2, value: videoID))
        data.append(protoNested(
            field: 5, value: protoVarint(field: 1, value: 0)))
        data.append(protoVarint(field: 10, value: 7))
        return percentEncodedBase64(data)
    }

    /// createReplyParamsをvideoID＋親コメントIDから構築する。
    /// 形式はyt-localのpost_comment準拠:
    /// {video_id=2, parent_id=4, params{index=1}=5,
    /// field6=0, number=10}、index=0、number=1
    static func constructedReplyParams(
        videoID: String, parentID: String) -> String {
        var data = Data()
        data.append(protoString(field: 2, value: videoID))
        data.append(protoString(field: 4, value: parentID))
        data.append(protoNested(
            field: 5, value: protoVarint(field: 1, value: 0)))
        data.append(protoVarint(field: 6, value: 0))
        data.append(protoVarint(field: 10, value: 1))
        return percentEncodedBase64(data)
    }

    private static func protoVarint(
        field: Int, value: UInt64) -> Data {
        var data = Data([UInt8(field << 3)])
        var v = value
        repeat {
            var byte = UInt8(v & 0x7f)
            v >>= 7
            if v > 0 { byte |= 0x80 }
            data.append(byte)
        } while v > 0
        return data
    }

    private static func protoString(
        field: Int, value: String) -> Data {
        let bytes = Data(value.utf8)
        var data = Data([UInt8((field << 3) | 2)])
        data.append(protoLength(bytes.count))
        data.append(bytes)
        return data
    }

    private static func protoNested(
        field: Int, value: Data) -> Data {
        var data = Data([UInt8((field << 3) | 2)])
        data.append(protoLength(value.count))
        data.append(value)
        return data
    }

    private static func protoLength(_ length: Int) -> Data {
        var data = Data()
        var v = length
        repeat {
            var byte = UInt8(v & 0x7f)
            v >>= 7
            if v > 0 { byte |= 0x80 }
            data.append(byte)
        } while v > 0
        return data
    }

    private static func percentEncodedBase64(
        _ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "%2B")
            .replacingOccurrences(of: "/", with: "%2F")
            .replacingOccurrences(of: "=", with: "%3D")
    }

    /// コメント並び替えトークンをWEB watch応答から取る。
    /// 初回トークンがMWEB由来だと、WEBでコメントを取り直しても
    /// 並び替えメニューが付かない（VM実測2026-12-24）。
    /// メニューはWEB watch応答のcommentsHeaderRendererにある
    func commentSortTokens(videoID: String) async
        -> CommentSortTokens? {
        do {
            let json = try await post(
                "next", body: ["videoId": videoID],
                diagName: "comments:sort")
            let tokens = ITParse.commentSortTokens(in: json)
            return tokens
        } catch {
            Self.recordDiagLine(
                key: Diag.data, label: "comments:sort",
                line: "comments:sort: WEB watch取得失敗"
                    + " \(Self.diagErrorText(error))")
            return nil
        }
    }

    /// コメント＋次ページトークン（弾幕の複数ページ取得用）。
    /// コメント数はMWEBのwatch応答に無いため、ここで一緒に返す
    func commentsPage(continuation: String,
                      forceWeb: Bool = false) async throws
        -> (comments: [CommentItem], continuation: String?,
            commentCount: Int64?, sortTokens: CommentSortTokens?) {
        // forceWebは並び替えメニューを拾う時だけ使う
        // （MWEB応答にメニューが無いため）
        if !forceWeb {
        do {
            let json = try await post(
                "next", body: ["continuation": continuation],
                lightweight: true,
                diagName: "comments:mweb")
            Self.recordGIFKeyDiag(json: json, route: "mweb")
            let parsed = ITParse.comments(in: json)
            if parsed.isEmpty,
               Self.emptyFallbackSuppressed("comments") {
                let meta = ITParse.commentsPageMeta(in: json)
                return ([], meta.continuation,
                        meta.commentCount, meta.sortTokens)
            }
            if !parsed.isEmpty {
                let meta = ITParse.commentsPageMeta(in: json)
                // GIF添付はMWEB応答にURLが無く
                // プレースホルダだけ返る（実機診断
                // 2026-12-28）。添付あり・URL無しの
                // ページだけ同じトークンをWEBで
                // 取り直し、コメントIDでURLをマージ
                // する。通常ページは通信が増えない。
                // 通信量節約時は取り直さない
                if parsed.contains(
                    where: \.hasAttachmentWithoutURL),
                   !Settings.dataSaverEnabled {
                    let merged = try await
                        mergingWebAttachmentURLs(
                            into: parsed,
                            continuation: continuation)
                    return (merged, meta.continuation,
                            meta.commentCount,
                            meta.sortTokens)
                }
                return (parsed, meta.continuation,
                        meta.commentCount, meta.sortTokens)
            }
            Self.recordDiagLine(
                key: Diag.data, label: "comments:fallback",
                line: "comments: MWEB解析0件→WEB")
        } catch {
            if error is CancellationError { throw error }
            Self.recordDiagLine(
                key: Diag.data, label: "comments:fallback",
                line: "comments: MWEB取得失敗"
                    + " \(Self.diagErrorText(error))→WEB")
        }
        }
        if Task.isCancelled { throw CancellationError() }
        let json = try await post(
            "next", body: ["continuation": continuation],
            diagName: "comments:web")
        Self.recordGIFKeyDiag(json: json, route: "web")
        let comments = ITParse.comments(in: json)
        let meta = ITParse.commentsPageMeta(in: json)
        if !forceWeb {
            Self.recordEmptyFallback(
                "comments", bothEmpty: comments.isEmpty)
        }
        if comments.isEmpty {
            Self.recordDataZero(
                label: "comments:web", json: json,
                detail: "continuation有無="
                    + "\(meta.continuation != nil)")
        }
        return (comments, meta.continuation,
                meta.commentCount, meta.sortTokens)
    }

    /// GIF投稿対応の調査用。コメント応答の中で
    /// キー名にgifを含む場所を診断へ残す（値自体は
    /// 残さず、キー名と階層だけ。最大12件）
    private static func recordGIFKeyDiag(
        json: [String: Any], route: String) {
        var found: [String] = []
        func walk(_ value: Any, _ path: String, _ depth: Int) {
            guard found.count < 12, depth < 14 else { return }
            if let dict = value as? [String: Any] {
                for (key, child) in dict {
                    if key.lowercased().contains("gif") {
                        found.append(path + "." + key)
                    }
                    walk(child, path + "." + key, depth + 1)
                }
            } else if let array = value as? [Any] {
                for child in array.prefix(40) {
                    walk(child, path + "[]", depth + 1)
                }
            }
        }
        walk(json, route, 0)
        recordDiagLine(
            key: Diag.data, label: "comments:gifKeys",
            line: "comments:gifKeys \(route): "
                + (found.isEmpty
                    ? "無し"
                    : found.joined(separator: ", ")))
    }

    /// GIF添付URL無しページをWEBで取り直し、
    /// コメントIDが一致する分だけ添付URL・縦横比を
    /// マージする。本文・順序・継続トークンはMWEB側を
    /// そのまま使う。同じトークンでもMWEBとWEBで
    /// ページ境界がずれ、対象コメントがWEB側の
    /// 次ページへ回ることがある（実機診断2026-12-28:
    /// URL無し3件→マージ2件）ため、未マージ分が
    /// 残る時だけWEB次ページを1回だけ引いて探す。
    /// WEB取得に失敗してもMWEB分（次ページ失敗時は
    /// 1ページ目でマージできた分）を返し、コメント
    /// 表示自体は落とさない（キャンセルだけは投げる）。
    /// WEB応答は通常の応答キャッシュ（180秒）に乗る
    /// ため、同じページの再表示では実通信にならない
    private func mergingWebAttachmentURLs(
        into comments: [CommentItem],
        continuation: String) async throws
        -> [CommentItem] {
        let missing = comments.filter(
            \.hasAttachmentWithoutURL).count
        var merged = comments
        var filled = 0
        var token: String? = continuation
        var fetchedPages = 0
        while let current = token, fetchedPages < 2,
              merged.contains(
                where: \.hasAttachmentWithoutURL) {
            let json: [String: Any]
            do {
                json = try await post(
                    "next",
                    body: ["continuation": current],
                    diagName: fetchedPages == 0
                        ? "comments:web"
                        : "comments:webNext")
            } catch {
                if error is CancellationError {
                    throw error
                }
                Self.recordDiagLine(
                    key: Diag.data,
                    label: "comments:gifMerge",
                    line: "comments:gifMerge: WEB"
                        + (fetchedPages == 0
                            ? "取り直し" : "次ページ")
                        + "失敗"
                        + " \(Self.diagErrorText(error))"
                        + " URL無し\(missing)件"
                        + "→WEBマージ\(filled)件のまま")
                return merged
            }
            fetchedPages += 1
            var byID: [String: CommentItem] = [:]
            for comment in ITParse.comments(in: json)
            where comment.attachmentURL != nil {
                byID[comment.id] = comment
            }
            for index in merged.indices
            where merged[index].hasAttachmentWithoutURL {
                guard let web = byID[merged[index].id]
                else { continue }
                merged[index].attachmentURL =
                    web.attachmentURL
                merged[index].attachmentAspectRatio =
                    web.attachmentAspectRatio
                merged[index].hasAttachmentWithoutURL =
                    false
                filled += 1
            }
            // 未マージ分が残る時だけ次ページへ。
            // 同じトークンが返ったら打ち切る
            let next = ITParse.commentsPageMeta(
                in: json).continuation
            token = next == current ? nil : next
        }
        Self.recordDiagLine(
            key: Diag.data, label: "comments:gifMerge",
            line: "comments:gifMerge: URL無し\(missing)件"
                + "→WEBマージ\(filled)件"
                + (fetchedPages > 1
                    ? "（次ページ含む）" : ""))
        return merged
    }

    /// 時刻順コメントを自作トークンで取る。
    /// サーバーの並び替えメニューに「時刻に合わせて」は
    /// 返らない（実機診断で人気順／新しい順のみ・
    /// chipCloudも無しを確認）が、モバイルアプリ向けの
    /// 並び順2自体は生きているため、continuationを
    /// protobufで構築しAndroid名義で送る
    /// （OpenTubeX getCommentsContinuation準拠）。
    /// 応答は通常のコメント一覧ではなく
    /// frameworkUpdatesのentity群＋時刻マーカーで、
    /// 1ページで全件返る（継続トークン無し）。
    /// markersPresent=falseは形状不一致として呼び出し側が
    /// 適応型取得へフォールバックする
    func timedComments(videoID: String) async throws
        -> (comments: [CommentItem], markersPresent: Bool) {
        guard let url = URL(
            string: "https://www.youtube.com/youtubei/v1/next")
        else { throw APIError.badResponse }
        let visitorData = Settings.guestVisitorData
        let request = InnerTubeTransport.makePost(
            url: url, profile: .android,
            body: ["continuation":
                Self.constructedTimedContinuation(
                    videoID: videoID)],
            visitorData: visitorData.isEmpty
                ? nil : visitorData)
        let (data, response, json) = try await
            InnerTubeTransport.sendJSON(request)
        let httpStatus =
            (response as? HTTPURLResponse)?.statusCode ?? 0
        guard httpStatus == 200, let json,
              json["error"] == nil else {
            let errorStatus = ((json?["error"]
                as? [String: Any])?["status"] as? String)
                .map {
                    String($0.filter {
                        $0.isLetter || $0.isNumber || $0 == "_"
                    }.prefix(40))
                } ?? ""
            Self.recordDiagLine(
                key: Diag.data, label: "comments:timedAndroid",
                line: "comments:timedAndroid: 失敗"
                    + " http=\(httpStatus) \(data.count / 1024)KB"
                    + " ctx=ANDROID"
                    + (errorStatus.isEmpty
                       ? "" : " errorStatus=\(errorStatus)"))
            throw APIError.http(httpStatus, nil)
        }
        let parsed = ITParse.timedComments(in: json)
        return parsed
    }

    /// 時刻順continuationの構築。形式は
    /// GetCommentsSectionParams:
    /// {2:{2:videoId}, 3:6,
    ///  6:{4:{4:videoId, 6:2(時刻順), 15:2},
    ///     8:"comments-section"}}
    /// base64をpercent-encodeした文字列
    static func constructedTimedContinuation(
        videoID: String) -> String {
        let options = protoString(field: 4, value: videoID)
            + protoVarint(field: 6, value: 2)
            + protoVarint(field: 15, value: 2)
        let section = protoNested(field: 4, value: options)
            + protoString(field: 8, value: "comments-section")
        var data = Data()
        data.append(protoNested(
            field: 2,
            value: protoString(field: 2, value: videoID)))
        data.append(protoVarint(field: 3, value: 6))
        data.append(protoNested(field: 6, value: section))
        return percentEncodedBase64(data)
    }

    // MARK: - チャンネル

    /// チャンネル取得はMWEBゲスト固定。
    /// 読み取りには付けないため、登録状態は不明として返す
    /// （呼び出し側がFEchannels照合で補う）
    private func channelBrowse(body: [String: Any],
                               forceRefresh: Bool = false,
                               diagName: String = "channel")
        async throws -> [String: Any] {
        try await post("browse", body: body,
                       lightweight: true,
                       forceRefresh: forceRefresh,
                       diagName: diagName)
    }

    /// @handleをチャンネルID（UC…）へ解決する。
    /// 概要欄の「/ ハンドル」形式等、IDが取れず
    /// ハンドルだけの場合に遷移前に使う
    func resolveChannelHandle(_ handle: String) async -> String? {
        let name = handle.hasPrefix("@")
            ? String(handle.dropFirst()) : handle
        guard !name.isEmpty,
              let json = try? await post(
                  "navigation/resolve_url",
                  body: ["url":
                      "https://www.youtube.com/@\(name)"],
                  lightweight: true,
                  diagName: "resolveHandle")
        else { return nil }
        return ITParse.channelID(in: json)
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
        var json = try await channelBrowse(
            body: body, forceRefresh: forceRefresh)
        var page = ITParse.channelPage(in: json, channelID: id)
        // 動画タブで取れなければトップ（ホームタブ）で再試行。
        // 両方空だったチャンネルは一定時間省略する
        if continuation == nil && page.videos.isEmpty,
           forceRefresh
               || !Self.emptyFallbackSuppressed(
                   "channel:\(id)") {
            json = try await channelBrowse(
                body: ["browseId": id], forceRefresh: forceRefresh)
            let retry = ITParse.channelPage(in: json, channelID: id)
            Self.recordEmptyFallback(
                "channel:\(id)",
                bothEmpty: retry.videos.isEmpty)
            if !retry.videos.isEmpty || page.channel == nil {
                page = retry
            }
        }
        if page.videos.isEmpty {
            Self.recordDataZero(
                label: "channel", json: json,
                detail: "channel有無=\(page.channel != nil)"
                    + " cont=\(continuation != nil)")
        }
        page.isSubscribed = nil
        return page
    }

    // MARK: - 通信

    // クライアント定義（版・UA・ヘッダー）は
    // InnerTubeTransport.Profileへ集約済み。ここでは
    // 経路選択（TV／MWEB／WEB）と診断だけを持つ

    /// authenticated=true の取得（登録チャンネル/履歴/書き込み等）。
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

    private static let postMetaLock = NSLock()
    private static var postMetas: [String: PostMeta] = [:]

    /// 検索候補キャッシュ。入力の往復（削除して打ち直し等）で
    /// 同じクエリを何度も取りに行かないため、成功分だけ
    /// 5分・最大64件保持する。失敗・空は保持しない
    /// （一時的な失敗で候補が出ないまま固定されないため）。
    /// クエリ文字列自体は診断へ出さない
    private static let suggestionsCacheLock = NSLock()
    private static var suggestionsCache:
        [String: (expires: Date, values: [String])] = [:]
    private static var suggestionsCacheOrder: [String] = []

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
            if postMetas.count >= 64 {
                postMetas.removeAll()
            }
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

    /// 応答キャッシュ命中を記録する。バイト数は測らない
    /// （1MB級JSONの再シリアライズは命中時の利点を消す。
    /// 診断でもcache命中時はサイズを出さず「cache」だけ
    /// 表示するため、既存metaのbytesはそのまま残し、
    /// 無ければ0のままにする）
    private static func recordCacheHit(_ label: String?) {
        guard let label else { return }
        postMetaLock.lock()
        if var meta = postMetas[label] {
            meta.cacheHit = true
            postMetas[label] = meta
        } else {
            postMetas[label] = PostMeta(
                status: 200, bytes: 0, context: "cache",
                authApplied: false, cacheHit: true)
        }
        postMetaLock.unlock()
    }

    // MARK: 診断記録（Diag.data / write / liveChat）

    /// 診断はラベル別の直近行を数行だけ保持する。単一行だと
    /// 後続の取得（検索候補・コメント等）で本命の失敗が
    /// 上書きされて消えるため。タイトル・ID・クエリ・
    /// トークン値は行に含めない（呼び出し側も同じ）
    private static let diagLock = NSLock()
    private static var diagLines:
        [String: [(label: String, line: String)]] = [:]
    private static var diagLastAt: [String: Date] = [:]
    /// ライブチャット取得失敗が続いているか（復旧を
    /// 状態変化として1回だけ記録するため）
    private static var liveChatFailureActive = false
    private static var liveChatReplayFailureActive = false

    /// 診断行を記録する。minInterval>0 の場合は同じ
    /// ラベルの再記録をその間隔まで間引く（成功行など
    /// 頻度の高いもの用。失敗・0件は間引かない）
    static func recordDiagLine(key: String, label: String,
                               line: String,
                               minInterval: TimeInterval = 0) {
        diagLock.lock()
        defer { diagLock.unlock() }
        let throttleKey = key + "|" + label
        if minInterval > 0,
           let last = diagLastAt[throttleKey],
           Date().timeIntervalSince(last) < minInterval {
            return
        }
        diagLastAt[throttleKey] = Date()
        if diagLastAt.count > 256 {
            let cutoff = Date().addingTimeInterval(-3600)
            diagLastAt = diagLastAt.filter {
                $0.value > cutoff
            }
        }
        var lines = diagLines[key] ?? []
        lines.removeAll { $0.label == label }
        lines.append((label, line))
        let cap = key == Diag.data ? 10 : 6
        if lines.count > cap {
            lines = Array(lines.suffix(cap))
        }
        diagLines[key] = lines
        Diag.record(key, lines.map { $0.line }
            .joined(separator: "\n"))
    }

    /// 診断クリア時、メモリ内の蓄積行も消す
    /// （残すと次の記録で旧行が復活するため）
    static func clearDiagLines() {
        diagLock.lock()
        defer { diagLock.unlock() }
        diagLines = [:]
        diagLastAt = [:]
        liveChatFailureActive = false
        liveChatReplayFailureActive = false
    }

    /// 書き込み系エンドポイントか（Diag.write へ分ける）
    private static func isWriteEndpoint(_ endpoint: String)
        -> Bool {
        endpoint.hasPrefix("like/")
            || endpoint.hasPrefix("subscription/")
            || endpoint.hasPrefix("comment/")
            || endpoint == "browse/edit_playlist"
            || endpoint == "playlist/create"
            || endpoint == "playlist/delete"
            || endpoint == "live_chat/send_message"
    }

    /// 診断用ラベル。browseIdはFE系（画面名）だけ出し、
    /// チャンネルID・プレイリストIDは種別だけにする。
    /// 検索クエリ・動画ID・continuation値は出さない
    private static func diagSurface(endpoint: String,
                                    body: [String: Any])
        -> String {
        if let browseID = body["browseId"] as? String {
            if browseID.hasPrefix("FE") {
                return "\(endpoint):\(browseID)"
            }
            if browseID == "VLWL" { return "browse:watchLater" }
            if browseID == "VLLL" { return "browse:liked" }
            if browseID.hasPrefix("VL") {
                return "browse:playlist"
            }
            return "browse:channel"
        }
        if body["continuation"] != nil {
            return "\(endpoint):cont"
        }
        if endpoint == "next", body["videoId"] != nil {
            return "next:watch"
        }
        return endpoint
    }

    /// エラーを診断用の短い分類にする（メッセージ本文は
    /// IDやURLを含み得るため出さない）
    static func diagErrorText(_ error: Error) -> String {
        guard let apiError = error as? APIError else {
            return "other"
        }
        switch apiError {
        case .network: return "network"
        case .http(let code, _): return "http\(code)"
        case .badResponse: return "badResponse"
        case .loginRequired: return "loginRequired"
        }
    }

    /// 解析件数0の記録。本当に空なのか形式不一致なのかを
    /// renderer集計とトップレベルキーで切り分けられる形にする
    /// （集計の走査は0件時だけ行い、通常取得には掛けない）
    static func recordDataZero(label: String,
                               json: [String: Any],
                               detail: String = "") {
        let counts = ITParse.rendererCounts(in: json)
        let renderers = counts.prefix(8)
            .map { "\($0.key):\($0.value)" }
            .joined(separator: ",")
        let keys = json.keys.sorted().prefix(8)
            .joined(separator: ",")
        recordDiagLine(
            key: Diag.data, label: label + ":zero",
            line: "\(label): 解析0件/不足"
                + (detail.isEmpty ? "" : " \(detail)")
                + " keys=[\(keys)]"
                + " renderers=[\(renderers)]")
    }

    /// 書き込みを送る前に中止した理由（未ログイン等）。
    /// Boolのfalseに潰れてサーバー拒否と区別できなかった分
    static func recordWriteGuard(action: String,
                                 reason: String) {
        recordDiagLine(
            key: Diag.write, label: action,
            line: "\(action): 中止 \(reason)"
                + " route=TVHTML5+OAuth"
                + " login=\(Settings.isLoggedIn)"
                + " oauth=\(OAuth.isLoggedIn)")
    }

    // MARK: 空結果フォールバックの抑制

    /// 空結果で別経路へ落とすフォールバックが、対象が
    /// 本当に空の場合に毎回二重取得になるのを抑える
    /// 記憶。両経路とも空だった回数を数え、閾値に
    /// 達したら一定時間省略する。片方で取れたら消す
    private static let emptyFallbackLock = NSLock()
    private static var emptyFallbacks:
        [String: (count: Int, until: Date)] = [:]

    private static func emptyFallbackSuppressed(
        _ key: String) -> Bool {
        emptyFallbackLock.lock()
        defer { emptyFallbackLock.unlock() }
        guard let entry = emptyFallbacks[key] else {
            return false
        }
        if entry.until <= Date() {
            emptyFallbacks[key] = nil
            return false
        }
        return entry.count >= 2
    }

    private static func recordEmptyFallback(
        _ key: String, bothEmpty: Bool,
        suppressFor: TimeInterval = 1800) {
        emptyFallbackLock.lock()
        defer { emptyFallbackLock.unlock() }
        if !bothEmpty {
            emptyFallbacks[key] = nil
            return
        }
        let count = (emptyFallbacks[key]?.count ?? 0) + 1
        emptyFallbacks[key] = (
            count, Date().addingTimeInterval(suppressFor))
        if emptyFallbacks.count > 128 {
            let now = Date()
            emptyFallbacks = emptyFallbacks.filter {
                $0.value.until > now
            }
            if emptyFallbacks.count > 128 {
                emptyFallbacks.removeAll()
                emptyFallbacks[key] = (
                    count,
                    Date().addingTimeInterval(suppressFor))
            }
        }
    }

    private static func jsonContainsKey(
        _ value: Any, _ key: String) -> Bool {
        jsonContainsAnyKey(value, [key])
    }

    /// 複数キーのいずれかを含むかを1回走査・早期終了で見る
    private static func jsonContainsAnyKey(
        _ value: Any, _ keys: Set<String>) -> Bool {
        var found = false
        ITParse.walkUntil(value) { dict in
            found = !keys.isDisjoint(with: dict.keys)
            return found
        }
        return found
    }

    private func post(_ endpoint: String, body: [String: Any],
                      authenticated: Bool = false,
                      lightweight: Bool = false,
                      cacheTTL: TimeInterval? = nil,
                      forceRefresh: Bool = false,
                      diagnosticLabel: String? = nil,
                      diagName: String? = nil,
                      resultTTL: (([String: Any]) -> TimeInterval)? = nil,
                      cacheScope: String? = nil,
                      mwebAuthenticated: Bool = false,
                      cookieAuthenticated: Bool = false)
        async throws -> [String: Any] {
        // 個人向け読み取りはCookie→TVの順。書き込みと
        // プレイリスト取得（明示的に順序制御済み）は除く
        let browseID = body["browseId"] as? String
        if authenticated, !cookieAuthenticated,
           !mwebAuthenticated, CookieAuth.isLoggedIn,
           browseID != "FElibrary",
           browseID != "FEplaylist_aggregation",
           endpoint != "playlist/get_add_to_playlist",
           diagnosticLabel != "guide" {
            do {
                return try await post(
                    endpoint, body: body,
                    authenticated: false,
                    lightweight: lightweight,
                    cacheTTL: cacheTTL,
                    forceRefresh: forceRefresh,
                    diagnosticLabel: diagnosticLabel,
                    diagName: diagName,
                    resultTTL: resultTTL,
                    cacheScope: cacheScope,
                    cookieAuthenticated: true)
            } catch {
                if Task.isCancelled || !OAuth.isLoggedIn {
                    throw error
                }
                // TVへフォールバック
            }
        }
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
                                         diagnosticLabel: diagnosticLabel,
                                         diagName: diagName,
                                         mwebAuthenticated: mwebAuthenticated,
                                         cookieAuthenticated:
                                            cookieAuthenticated).json
        }
        let diagLabel = diagName
            ?? Self.diagSurface(endpoint: endpoint, body: body)
        let bodyData = (try? JSONSerialization.data(
            withJSONObject: body, options: [.sortedKeys])) ?? Data()
        // アカウント状態をキーに含める。含めないとログイン／
        // ログアウト／切替直後も最大TTL（guide・account_menuは
        // 600秒）だけ切替前の応答が返り、旧アカウント表示が残る
        var key = "\(Auth.responseCacheScope)|\(endpoint)|\(authenticated)|\(lightweight)|\(mwebAuthenticated)|\(cookieAuthenticated)|"
            + (String(data: bodyData, encoding: .utf8)
                ?? bodyData.base64EncodedString())
        // 世代スコープ付き取得（いいね全件・プレイリスト詳細・
        // 登録フィード等）は世代をキーへ含める。continuation
        // 取得のキーはトークンのみで対象を特定できないため、
        // 書き込み時に世代を進めて続きページごと孤児化する
        if let cacheScope {
            key += "|gen:\(cacheScope)=\(Self.cacheGeneration(cacheScope))"
        }
        // プル更新時はキャッシュを読まず、取得中へも合流せず
        // 新規取得する（合流するとプル前の結果が返るため）。
        // 通常取得は取得中へ合流して二重取得しない。取得結果は
        // タスク自身がキャッシュへ書き戻すので、直後の通常表示
        // も古い応答に戻らない。判定と取得中登録はResponseCache
        // 側で原的に行い、同時呼び出しで取得が二重化したり、
        // 古い取得が新しいキャッシュを上書きしたりしない
        switch ResponseCache.shared.begin(
            key, forceRefresh: forceRefresh,
            makeTask: { id in
                Task<[String: Any], Error> {
                    do {
                        let result = try await performPost(
                            endpoint, body: body,
                            authenticated: authenticated,
                            lightweight: lightweight,
                            diagnosticLabel: diagnosticLabel,
                            diagName: diagName,
                            mwebAuthenticated: mwebAuthenticated,
                            cookieAuthenticated:
                                cookieAuthenticated)
                        let json = result.json
                        // 認証を要求したのにBearerが付かなかった
                        // 応答（トークン更新失敗時のゲスト応答等）と
                        // error形状の応答はキャッシュしない。
                        // 待ち手へは今回分だけ返し、次回取り直す
                        // （認証が回復してもTTL内ゲスト応答で
                        // 固定されないため）
                        guard result.cacheable else {
                            ResponseCache.shared.fail(key, id: id)
                            return json
                        }
                        // 空結果だけ短いTTLにする等の判定を
                        // 呼び出し側に任せる（空のまま
                        // 120〜600秒固定されないため）
                        ResponseCache.shared.finish(
                            key, id: id, json: json,
                            ttl: resultTTL?(json) ?? ttl)
                        return json
                    } catch {
                        ResponseCache.shared.fail(key, id: id)
                        throw error
                    }
                }
            }) {
        case .hit(let json):
            Self.recordCacheHit(diagnosticLabel)
            // 応答キャッシュ命中も記録する（古い応答を
            // 見ているのか新規取得なのかの切り分け用）。
            // 頻度が高いため成功行と同じく間引く
            Self.recordDiagLine(
                key: Diag.data, label: diagLabel,
                line: "\(diagLabel): cache=hit"
                    + " ttl=\(Int(ttl))s",
                minInterval: 5)
            return json
        case .join(let id, let task):
            // 取得中タスクへの合流。結果の成否は取得タスク側の
            // performPostが記録する
            Self.recordDiagLine(
                key: Diag.data, label: diagLabel,
                line: "\(diagLabel): cache=join",
                minInterval: 5)
            return try await Self.awaitShared(
                task, key: key, id: id)
        case .owner(let id, let task):
            return try await Self.awaitShared(
                task, key: key, id: id)
        }
    }

    /// 共有取得タスクを待つ。呼び出し元がキャンセルされたら
    /// 待つのをやめて即座に投げ、待ち手から離れる（最後の
    /// 待ち手ならResponseCacheが取得自体を止める）。
    /// 非構造化Taskのvalueを直接待つと、呼び出し元の
    /// キャンセルでは目覚めず取得が完走してしまう
    static func awaitShared(
        _ task: Task<[String: Any], Error>,
        key: String, id: UUID) async throws -> [String: Any] {
        defer { ResponseCache.shared.leave(key, id: id) }
        final class Box {
            let lock = NSLock()
            var continuation:
                CheckedContinuation<[String: Any], Error>?
            var result: Result<[String: Any], Error>?
            func resume(
                with result: Result<[String: Any], Error>) {
                lock.lock()
                if self.result != nil {
                    lock.unlock()
                    return
                }
                self.result = result
                let continuation = self.continuation
                self.continuation = nil
                lock.unlock()
                continuation?.resume(with: result)
            }
        }
        let box = Box()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<
                    [String: Any], Error>) in
                box.lock.lock()
                if let result = box.result {
                    box.lock.unlock()
                    continuation.resume(with: result)
                    return
                }
                box.continuation = continuation
                box.lock.unlock()
                Task {
                    box.resume(with: await task.result)
                }
            }
        } onCancel: {
            box.resume(with: .failure(CancellationError()))
        }
    }

    /// cacheableは応答キャッシュへ入れてよいか。認証を
    /// 要求したのにBearerが付かなかった応答と、HTTP 200でも
    /// error形状の応答はfalse（post側でキャッシュしない）。
    /// Bearerを付ける文脈はTVHTML5とMWEB（ライブチャット
    /// 投稿params取得・取得フォールバック）だけに限る。
    /// WEB／VISIONOS文脈へTV発行Bearerを送る試行はしない
    private func performPost(_ endpoint: String, body: [String: Any],
                             authenticated: Bool = false,
                             lightweight: Bool = false,
                             diagnosticLabel: String? = nil,
                             diagName: String? = nil,
                             mwebAuthenticated: Bool = false,
                             cookieAuthenticated: Bool = false)
        async throws -> (json: [String: Any], cacheable: Bool) {
        let diagStartedAt = Date()
        let diagLabel = diagName
            ?? Self.diagSurface(endpoint: endpoint, body: body)
        // OAuthログイン判定はrefresh tokenの有無（OAuth.isLoggedIn）。
        // アクセストークンが空・期限切れでもrefreshで更新できるため、
        // アクセスの有無で文脈を決めると「WEB文脈なのに更新後の
        // TV発行Bearerを付ける」食い違いが起きる
        let hasOAuth = OAuth.isLoggedIn
        let useTV = hasOAuth && authenticated
            && !mwebAuthenticated
        // 書き込みはTVHTML5＋OAuth固定。未ログインでは送らない
        if Self.isWriteEndpoint(endpoint), !useTV,
            !mwebAuthenticated, !cookieAuthenticated {
            Self.recordWriteGuard(
                action: diagLabel,
                reason: "デバイスコード未ログイン")
            throw APIError.loginRequired
        }
        // 公開読み取りはMWEB文脈が大幅に軽い（VM実測2026-12-14、wire/展開後）:
        // search 31KB/381KB vs WEB 88KB/1.31MB、channel動画タブ 25KB/416KB vs 132KB/1.44MB。
        let useMWEB = (lightweight && !authenticated)
            || mwebAuthenticated
        // MWEB読み取りはゲスト固定でwww宛て。
        // 経路選択だけここで行い、定義・ヘッダー・context・
        // visitorData対・圧縮・タイムアウト（15秒。以前は
        // 未設定で既定60秒だった）はtransportに任せる
        guard let url = URL(
            string: "https://www.youtube.com/youtubei/v1/\(endpoint)")
        else {
            throw APIError.badResponse
        }
        // Cookie認証はWEB文脈固定（第1段階はguideだけ）
        let profile: InnerTubeTransport.Profile =
            cookieAuthenticated ? .webData
            : (useMWEB ? .mweb : (useTV ? .tv : .webData))
        // MWEB／WEB読み取りはゲスト固定でゲスト用visitorData
        // だけを使う。TVではtransport側でも落とされる
        // （個人向け取得はTV＋OAuth、書き込みもTV固定。
        // 未ログインの個人向け取得はゲストWEBで空が返る）
        // Cookie認証にゲストvisitorDataを混ぜると
        // セッション不整合で未ログイン扱いになる
        let visitorData = cookieAuthenticated
            ? "" : Settings.guestVisitorData
        var request = InnerTubeTransport.makePost(
            url: url, profile: profile, body: body,
            visitorData: visitorData.isEmpty ? nil : visitorData)
        var authApplied = false
        let authRequested = useTV || mwebAuthenticated
            || cookieAuthenticated
        if cookieAuthenticated {
            authApplied = CookieAuth.apply(to: &request)
        } else if authRequested {
            // TVHTML5文脈はBearerだけ。失敗時はゲストTVで送る。
            // サーバー履歴用TV取得と同じPS4名乗り（profile.tv）で、
            // 同じOAuthが2台に見えないようにする
            authApplied = await Auth.applyOAuth(to: &request)
        }
        let contextName = profile.clientName
        // 共通診断記録。読み取りはDiag.data、書き込みは
        // Diag.write、ライブチャット取得はDiag.liveChatへ。
        // 認証が実際に付いたか（authApplied）を含めることで、
        // 未ログイン・認証未適用・HTTP失敗・サーバー拒否を
        // Boolや空一覧に潰れずに区別できる
        func recordDiag(ok: Bool, http: Int, bytes: Int,
                        extra: String = "") {
            let elapsed = Int(
                Date().timeIntervalSince(diagStartedAt) * 1000)
            let line = "\(diagLabel): \(ok ? "ok" : "失敗")"
                + " http=\(http) \(bytes / 1024)KB"
                + " ctx=\(contextName)"
                + (Self.isWriteEndpoint(endpoint)
                   ? " route=\(contextName)+"
                       + (cookieAuthenticated ? "Cookie" : "OAuth")
                   : "")
                + " auth=\(authApplied ? "yes" : "no")"
                + (authenticated && !authApplied
                   ? "（認証要求だが未適用）" : "")
                // 成功の経過は遅い時だけ（通常は切り分けに
                // 使わず、行が長くなるだけ）
                + (!ok || elapsed >= 1000
                   ? " 経過\(elapsed)ms" : "")
                + (extra.isEmpty ? "" : " " + extra)
            if endpoint == "live_chat/get_live_chat"
                || endpoint == "live_chat/get_live_chat_replay" {
                // ポーリング経路は失敗時と復旧時だけ記録する
                let replay = endpoint.hasSuffix("_replay")
                Self.diagLock.lock()
                let wasFailing = replay
                    ? Self.liveChatReplayFailureActive
                    : Self.liveChatFailureActive
                if replay {
                    Self.liveChatReplayFailureActive = !ok
                } else {
                    Self.liveChatFailureActive = !ok
                }
                Self.diagLock.unlock()
                if !ok {
                    Self.recordDiagLine(
                        key: Diag.liveChat,
                        label: replay ? "replay" : "liveChat",
                        line: line)
                } else if wasFailing {
                    Self.recordDiagLine(
                        key: Diag.liveChat,
                        label: replay ? "replay" : "liveChat",
                        line: "\(diagLabel): 復旧"
                            + " http=\(http) ctx=\(contextName)"
                            + " auth=\(authApplied ? "yes" : "no")")
                }
            } else if Self.isWriteEndpoint(endpoint) {
                Self.recordDiagLine(key: Diag.write,
                                    label: diagLabel,
                                    line: line)
            } else if ok,
                      endpoint == "reel/reel_item_watch"
                        || endpoint == "guide"
                        || endpoint == "account/account_menu" {
                // ショート表示ごとの取得と、専用診断がある
                // guide/accountは成功時記録しない（失敗は記録）
            } else {
                Self.recordDiagLine(
                    key: Diag.data, label: diagLabel,
                    line: line,
                    minInterval: ok ? 5 : 0)
            }
        }
        let data: Data
        let response: URLResponse
        let json: [String: Any]?
        do {
            try Task.checkCancellation()
            (data, response, json) = try await InnerTubeTransport
                .sendJSON(request)
        } catch {
            // キャンセル（画面遷移で待ち手が全員離れた等）は
            // 取得失敗として記録せず、そのまま投げる
            if error is CancellationError
                || (error as? URLError)?.code == .cancelled {
                // 診断で「HTTP ?」にならないよう、
                // キャンセルも記録する（status=-1）
                Self.recordPostMeta(diagnosticLabel, PostMeta(
                    status: -1, bytes: 0, context: contextName,
                    authApplied: authApplied))
                throw CancellationError()
            }
            Self.recordPostMeta(diagnosticLabel, PostMeta(
                status: 0, bytes: 0, context: contextName,
                authApplied: authApplied))
            recordDiag(ok: false, http: 0, bytes: 0,
                       extra: "network")
            throw APIError.network(error.localizedDescription)
        }
        let httpStatus =
            (response as? HTTPURLResponse)?.statusCode ?? 0
        Self.recordPostMeta(diagnosticLabel, PostMeta(
            status: httpStatus,
            bytes: data.count, context: contextName,
            authApplied: authApplied))

        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            let message = ((json?["error"] as? [String: Any])?["message"] as? String)
            // error.statusは列挙値（FAILED_PRECONDITION等）
            // だけを出す。message本文は出さない
            let errorStatus = ((json?["error"]
                as? [String: Any])?["status"] as? String)
                .map {
                    String($0.filter {
                        $0.isLetter || $0.isNumber || $0 == "_"
                    }.prefix(40))
                } ?? ""
            recordDiag(ok: false, http: http.statusCode,
                       bytes: data.count,
                       extra: errorStatus.isEmpty
                           ? "" : "errorStatus=\(errorStatus)")
            throw APIError.http(http.statusCode, message.map { "\(endpoint): \($0)" })
        }
        guard let json else {
            recordDiag(ok: false, http: httpStatus,
                       bytes: data.count,
                       extra: "badResponse（JSONでない）")
            throw APIError.badResponse
        }
        if Self.isWriteEndpoint(endpoint) {
            // HTTP 200でもSTATUS_FAILEDで拒否される形がある。
            // トップレベルキーも添えて形状不一致と区別する
            var rejected = false
            ITParse.walkUntil(json) { dict in
                rejected = (dict["status"] as? String)
                    == "STATUS_FAILED"
                return rejected
            }
            // keysは拒否時の形状切り分け用だけ
            let keys = rejected
                ? " keys=[" + json.keys.sorted().prefix(8)
                    .joined(separator: ",") + "]"
                : ""
            recordDiag(ok: !rejected, http: httpStatus,
                       bytes: data.count,
                       extra: (rejected
                           ? "STATUS_FAILED（サーバー拒否）"
                           : "")
                           + keys)
        } else {
            recordDiag(ok: true, http: httpStatus,
                       bytes: data.count)
        }

        // 応答のvisitorDataはゲスト用へ、空の場合のみ保存する
        // （最初に取得した1つを使い続ける。応答のたびに
        // 上書きすると同一IPから大量の別visitorに見え、
        // bot判定の原因になる）。TV＋OAuth応答では保存しない
        if !useTV,
           let visitor = (json["responseContext"]
               as? [String: Any])?["visitorData"] as? String {
            Settings.storeVisitorDataIfEmpty(visitor)
        }
        let cacheable = !(authRequested && !authApplied)
            && json["error"] == nil
        return (json, cacheable)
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
    static func text(_ node: Any?,
                     includeFallbacks: Bool = true) -> String? {
        if let s = node as? String { return s.isEmpty ? nil : s }
        guard let d = dict(node) else { return nil }
        if let s = string(d["simpleText"]), !s.isEmpty { return s }
        if includeFallbacks,
           let s = string(d["content"]), !s.isEmpty { return s }
        if let runs = d["runs"] as? [Any] {
            let joined = runs.compactMap { string(dict($0)?["text"]) }.joined()
            if !joined.isEmpty { return joined }
        }
        if includeFallbacks,
           let label = string(dict(dict(d["accessibility"])?["accessibilityData"])?["label"]),
           !label.isEmpty {
            return label
        }
        return nil
    }

    /// 概要欄ノードからリンク区間を拾う。
    /// 形式は2つ:
    /// - attributed形式: content＋commandRuns
    ///   （startIndex/length＋onTap.innertubeCommand）
    /// - runs形式: 各runのtext＋navigationEndpoint
    /// @名前形式に加え、「/ ハンドル」のように@が無い
    /// 表示でも、飛び先がチャンネル（browseEndpointの
    /// UC…／@handle、urlEndpointのyoutube.com/@handle・
    /// /channel/UC…）ならチャンネルメンション、
    /// urlEndpoint等が外部URLなら外部リンクとして
    /// 対象にする（公式の𝕏チップ等）。表示文字列が
    /// URLそのもの・ハッシュタグ・動画リンクは
    /// 拾わない。取れなければ空。
    /// channelIDにはUC…のほか@handleが入る場合がある
    /// （表示側で解決してから遷移する）
    static func descriptionMentions(
        in node: Any?) -> [DescriptionMention] {
        guard let d = dict(node) else { return [] }
        var mentions: [DescriptionMention] = []
        if let content = string(d["content"]) {
            let contentViews = MentionContentViews(content)
            for raw in array(d["commandRuns"]) {
                guard let run = dict(raw),
                      let start = (run["startIndex"]
                          as? NSNumber)?.intValue,
                      let length = (run["length"]
                          as? NSNumber)?.intValue,
                      length > 0
                else { continue }
                let channelID = channelTarget(in: run)
                let externalURL = channelID == nil
                    ? externalTarget(in: run) : nil
                guard channelID != nil
                        || externalURL != nil,
                      let text = mentionText(
                        in: contentViews, start: start,
                        length: length,
                        target: channelID
                            ?? externalURL?.absoluteString
                            ?? "")
                else { continue }
                mentions.append(DescriptionMention(
                    text: text,
                    channelID: channelID ?? "",
                    location: start,
                    externalURL:
                        externalURL?.absoluteString,
                    iconURL: descriptionLinkIconURL(
                        in: run)))
            }
            return mentions
        }
        var location = 0
        for raw in array(d["runs"]) {
            guard let run = dict(raw) else { continue }
            let runText = string(run["text"]) ?? ""
            if isDescriptionLinkText(runText) {
                let channelID = channelTarget(in: run)
                let externalURL = channelID == nil
                    ? externalTarget(in: run) : nil
                if channelID != nil || externalURL != nil {
                    mentions.append(DescriptionMention(
                        text: runText,
                        channelID: channelID ?? "",
                        location: location,
                        externalURL:
                            externalURL?.absoluteString,
                        iconURL: descriptionLinkIconURL(
                            in: run)))
                }
            }
            location += runText.utf16.count
        }
        return mentions
    }

    /// commandRunsの区間文字列。索引単位（UTF-16／
    /// スカラー／書記素）が不明なため、3通りの解釈から
    /// メンションらしいもの（@始まり・/始まり・
    /// ハンドルを含む）を優先して採用する。
    /// ハッシュタグ・URL・空白だけの区間は対象外
    private struct MentionContentViews {
        let ns: NSString
        let scalars: [Unicode.Scalar]
        let chars: [Character]
        init(_ content: String) {
            ns = content as NSString
            scalars = Array(content.unicodeScalars)
            chars = Array(content)
        }
    }

    private static func mentionText(
        in views: MentionContentViews, start: Int,
        length: Int, target: String) -> String? {
        guard start >= 0, length > 0 else { return nil }
        var candidates: [String] = []
        if start <= views.ns.length,
           length <= views.ns.length - start {
            candidates.append(views.ns.substring(
                with: NSRange(location: start,
                              length: length)))
        }
        if start <= views.scalars.count,
           length <= views.scalars.count - start {
            var text = ""
            text.unicodeScalars.append(contentsOf:
                views.scalars[start..<(start + length)])
            candidates.append(text)
        }
        if start <= views.chars.count,
           length <= views.chars.count - start {
            candidates.append(String(
                views.chars[start..<(start + length)]))
        }
        let handle: String?
        if target.hasPrefix("@") {
            handle = String(target.dropFirst())
        } else if let url = URL(string: target),
                  let last = url.pathComponents
                      .filter({ $0 != "/" }).last,
                  !last.isEmpty {
            // 外部URLでは末尾パス（ハンドル等）を
            // 区間文字列の手がかりにする
            handle = last.removingPercentEncoding ?? last
        } else {
            handle = nil
        }
        // 正しい解釈がURLそのもの・ハッシュタグなら
        // 区間ごと対象外にする。索引単位の解釈違いで
        // ずれた候補（例: https://…の途中から始まる
        // ps://…）が除外判定をすり抜けてチップ化
        // されるのを防ぐ
        if candidates.contains(where: {
            !isDescriptionLinkText($0)
                && !$0.trimmingCharacters(
                    in: .whitespacesAndNewlines).isEmpty
        }) {
            return nil
        }
        for text in candidates
        where isDescriptionLinkText(text) {
            let trimmed = text.trimmingCharacters(
                in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("@")
                || trimmed.hasPrefix("/")
                || (handle.map { trimmed.contains($0) }
                    ?? false) {
                return text
            }
        }
        return candidates.first(where: isDescriptionLinkText)
    }

    /// リンク区間として拾ってよい表示文字列か。
    /// ハッシュタグ・URLそのもの・空白だけは除く
    /// （URLそのものは従来の青リンク表示に任せる）
    private static func isDescriptionLinkText(
        _ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(
            in: .whitespacesAndNewlines)
        return !trimmed.isEmpty
            && !trimmed.hasPrefix("#")
            && !trimmed.hasPrefix("http://")
            && !trimmed.hasPrefix("https://")
            && !trimmed.hasPrefix("www.")
            // 途中から切り取られたURL（ps://…等）も除く。
            // チップのラベルにスキームは入らない
            && !trimmed.contains("://")
    }

    /// リンク先がチャンネルならUC…または@handleを返す。
    /// browseEndpoint（browseIdがUC…／@handle）と
    /// urlEndpoint（youtube.com/@handle・/channel/UC…）
    /// の両形式を見る。動画・プレイリスト・外部URLはnil
    private static func channelTarget(
        in node: Any?) -> String? {
        var found: String?
        walkUntil(node) { d in
            if let browse = dict(d["browseEndpoint"]),
               let id = string(browse["browseId"]) {
                if id.hasPrefix("UC") || id.hasPrefix("@") {
                    found = id
                }
            } else if let urlEndpoint =
                        dict(d["urlEndpoint"]),
                      let url = string(urlEndpoint["url"]) {
                found = channelTarget(fromURL: url)
            }
            return found != nil
        }
        return found
    }

    /// youtube.com/@handle・/channel/UC… 形式のURLから
    /// チャンネル宛先を取り出す。それ以外はnil
    private static func isHost(_ host: String,
                               domain: String) -> Bool {
        host == domain || host.hasSuffix("." + domain)
    }

    private static func channelTarget(
        fromURL urlText: String,
        depth: Int = 0) -> String? {
        guard depth < 5 else { return nil }
        // 相対パス（/@handle等）やリダイレクト経由
        // （google.com/url?q=…）の形にも備える
        var text = urlText
        if text.hasPrefix("/") {
            text = "https://www.youtube.com" + text
        }
        guard let url = URL(string: text) else {
            return nil
        }
        if let host = url.host?.lowercased(),
           isHost(host, domain: "google.com")
            || isHost(host, domain: "youtube.com"),
           url.path.contains("redirect")
            || isHost(host, domain: "google.com"),
           let query = URLComponents(
               url: url, resolvingAgainstBaseURL: false)?
               .queryItems?
               .first(where: { $0.name == "q" })?.value {
            return channelTarget(fromURL: query,
                                 depth: depth + 1)
        }
        guard let host = url.host?.lowercased(),
              isHost(host, domain: "youtube.com")
                || host == "youtu.be"
        else { return nil }
        let parts = url.pathComponents.filter { $0 != "/" }
        guard let first = parts.first else { return nil }
        if first.hasPrefix("@"), first.count > 1 {
            return first
        }
        if first == "channel", parts.count > 1,
           parts[1].hasPrefix("UC") {
            return parts[1]
        }
        return nil
    }

    /// リンク先が外部URLなら正規化して返す。
    /// urlEndpointを優先し、commandMetadataのURLも
    /// 見る。YouTube／googleのリダイレクト
    /// （/redirect?q=…）は飛び先へ展開する。
    /// YouTube内部リンク（動画・ハッシュタグ等）はnil
    private static func externalTarget(
        in node: Any?) -> URL? {
        var endpointURLs: [String] = []
        var metadataURLs: [String] = []
        walk(node) { d in
            if let endpoint = dict(d["urlEndpoint"]),
               let url = string(endpoint["url"]) {
                endpointURLs.append(url)
            }
            if let metadata = dict(
                   d["webCommandMetadata"]),
               let url = string(metadata["url"]) {
                metadataURLs.append(url)
            }
        }
        for candidate in endpointURLs + metadataURLs {
            if let url = normalizedExternalURL(
                   from: candidate) {
                return url
            }
        }
        return nil
    }

    private static func normalizedExternalURL(
        from urlText: String, depth: Int = 0) -> URL? {
        guard depth < 5 else { return nil }
        var text = urlText.trimmingCharacters(
            in: .whitespacesAndNewlines)
        if text.hasPrefix("//") {
            text = "https:" + text
        } else if text.hasPrefix("/") {
            text = "https://www.youtube.com" + text
        }
        guard let url = URL(string: text),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host?.lowercased(),
              !host.isEmpty
        else { return nil }
        // リダイレクト経由は実際の飛び先へ展開
        if isHost(host, domain: "google.com")
            || isHost(host, domain: "youtube.com"),
           url.path.contains("redirect")
            || isHost(host, domain: "google.com"),
           let query = URLComponents(
               url: url, resolvingAgainstBaseURL: false)?
               .queryItems?
               .first(where: { $0.name == "q" })?.value,
           !query.isEmpty {
            return normalizedExternalURL(
                from: query, depth: depth + 1)
        }
        // YouTube内部は外部リンクにしない
        if isHost(host, domain: "youtube.com")
            || host == "youtu.be" {
            return nil
        }
        return url
    }

    /// 応答にプラットフォームアイコン画像が
    /// 含まれる場合に拾う。無ければnil
    /// （表示側はドメインから文字アイコンを出す）
    private static func descriptionLinkIconURL(
        in node: Any?) -> URL? {
        var found: URL?
        walkUntil(node) { d in
            for key in ["icon", "image", "thumbnail",
                        "favicon", "serviceIcon",
                        "platformIcon", "linkIcon",
                        "badgeIcon"] {
                if let value = d[key],
                   let url = imageURL(value) {
                    found = url
                    return true
                }
            }
            return false
        }
        return found
    }

    /// 表示できない文字か。私用領域（メンバー絵文字の
    /// プレースホルダがここに入る形がある）・置換文字・
    /// 豆腐プレースホルダの□を対象にする
    private static func isUndisplayable(
        _ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0xE000...0xF8FF, 0xF0000...0xFFFFD,
             0x100000...0x10FFFD, 0xFFFD, 0x25A1:
            return true
        default:
            return false
        }
    }

    private static func hasUndisplayable(_ text: String) -> Bool {
        text.unicodeScalars.contains(where: isUndisplayable)
    }

    /// 表示不可文字を除去。emoji情報が取れない
    /// メンバー絵文字等を□のまま出さないため
    /// （平文・ダンマク含む）
    static func sanitizedText(_ text: String) -> String {
        guard hasUndisplayable(text) else { return text }
        var result = ""
        for scalar in text.unicodeScalars {
            if !isUndisplayable(scalar) {
                result.unicodeScalars.append(scalar)
            }
        }
        return result
    }

    /// 画像URLが取れない表示不可文字runの形を診断へ。
    /// カスタム絵文字runはtextが□等のプレースホルダで
    /// 画像URL付きが正常形のため、URLが取れた分は
    /// 記録しない（記録すると正常な絵文字まで異常に
    /// 見え、本当に取れない形が間引きで埋もれる）。
    /// 本文・IDは含めず、キー一覧と文字コードだけ。
    /// 文脈（ライブ／リプレイ／コメント）ごとに
    /// 1時間に1回まで記録する
    private static func recordUndisplayableDiag(
        run: [String: Any], emoji: [String: Any]?,
        text: String, emojiURL: URL?, source: String) {
        guard emojiURL == nil else { return }
        let codes = text.unicodeScalars.prefix(8).map {
            String(format: "U+%04X", $0.value)
        }.joined(separator: ",")
        let runKeys: String = run.keys.sorted()
            .joined(separator: ",")
        let emojiKeys: String = emoji?.keys.sorted()
            .joined(separator: ",") ?? ""
        let emojiText: String = emoji == nil ? "無" : "有"
        let urlText: String = emojiURL == nil ? "無" : "有"
        let textLen: Int = text.unicodeScalars.count
        var line = "emojiRun(" + source + "): keys=["
            + runKeys + "]"
        line += " emoji=" + emojiText
        line += " emojiKeys=[" + emojiKeys + "]"
        line += " codes=[" + codes + "]"
        line += " textLen=\(textLen)"
        line += " url=" + urlText
        if let emojiID = string(emoji?["emojiId"]) {
            line += " emojiId=" + emojiID
        }
        if let shortcut = array(emoji?["shortcuts"])
            .compactMap({ string($0) }).first {
            line += " shortcut=" + shortcut
        }
        line += "（画像URL無しの形・文脈ごとに1時間1回まで）"
        InnerTubeData.recordDiagLine(
            key: Diag.liveChat,
            label: "emoji:undisplayable:" + source,
            line: line, minInterval: 3600)
    }

    /// 標準絵文字だけのtextか（平文・ダンマクでは
    /// ショートカット表記より実絵文字を優先するため）
    private static func isEmojiLikeText(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        var hasEmoji = false
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x1F000...0x1FAFF, 0x2600...0x27BF,
                 0x2B00...0x2BFF, 0xFE0F, 0x200D, 0x20E3:
                hasEmoji = true
            default:
                return false
            }
        }
        return hasEmoji
    }

    /// emojiId→画像URL対応表。コメント本文の絵文字runは
    /// emojiIdのみで画像URLが無く、emojiId後半ハッシュと
    /// 画像URLのIDは別物で組み立てられないため、応答内の
    /// customEmojis一覧（emojiId＋image）や画像付きrunから
    /// 学習して補う。上限付きで古い順に捨てる
    private static let emojiImageLock = NSLock()
    private static var emojiImages:
        [String: (url: URL, shortcut: String)] = [:]
    private static var emojiImageOrder: [String] = []
    private static let emojiImageCap = 512

    private static func registerEmojiImage(
        id: String, url: URL, shortcut: String) {
        emojiImageLock.lock()
        defer { emojiImageLock.unlock() }
        emojiImageOrder.removeAll { $0 == id }
        emojiImageOrder.append(id)
        let keptShortcut = shortcut.isEmpty
            ? (emojiImages[id]?.shortcut ?? "") : shortcut
        emojiImages[id] = (url: url, shortcut: keptShortcut)
        while emojiImageOrder.count > emojiImageCap {
            let oldest = emojiImageOrder.removeFirst()
            emojiImages[oldest] = nil
        }
    }

    private static func registeredEmojiImage(
        id: String) -> (url: URL, shortcut: String)? {
        emojiImageLock.lock()
        defer { emojiImageLock.unlock() }
        guard let found = emojiImages[id] else { return nil }
        emojiImageOrder.removeAll { $0 == id }
        emojiImageOrder.append(id)
        return found
    }

    /// 辞書1件がemojiId＋画像を持てば対応表へ登録する。
    /// watchPageの統合走査からも使う
    @discardableResult
    private static func registerEmojiImageIfPresent(
        in d: JDict) -> Bool {
        guard let id = string(d["emojiId"]),
              !id.isEmpty,
              d["image"] != nil
                || d["thumbnail"] != nil
                || d["thumbnails"] != nil,
              let url = emojiImageURL(emoji: d, run: [:])
        else { return false }
        registerEmojiImage(
            id: id, url: url,
            shortcut: emojiShortcut(emoji: d, run: [:]))
        return true
    }

    /// 平文を断片へ。表示不可文字（□・私用領域等）は
    /// □に揃えた画像なしカスタム絵文字の断片にし、
    /// 通常文字はそのままの断片にする（順序維持）
    private static func plainTextSegments(
        _ text: String) -> [EmojiTextSegment] {
        guard hasUndisplayable(text) else {
            return text.isEmpty ? [] : [.init(text: text)]
        }
        var segments: [EmojiTextSegment] = []
        var normal = ""
        var placeholder = ""
        func flushNormal() {
            if !normal.isEmpty {
                segments.append(.init(text: normal))
                normal = ""
            }
        }
        func flushPlaceholder() {
            if !placeholder.isEmpty {
                segments.append(.init(
                    text: placeholder, isCustomEmoji: true))
                placeholder = ""
            }
        }
        for scalar in text.unicodeScalars {
            if isUndisplayable(scalar) {
                flushNormal()
                placeholder += "□"
            } else {
                flushPlaceholder()
                normal.unicodeScalars.append(scalar)
            }
        }
        flushNormal()
        flushPlaceholder()
        return segments
    }

    /// 本文runsを断片へ。カスタム絵文字runはtextが
    /// プレースホルダ（□・私用領域等）で、そのまま出すと
    /// 豆腐になるため、emoji画像のURLとショートカット
    /// 表記に置き換える（チャット・コメント共通）。
    /// emoji情報が無い表示不可文字は画像なしカスタム
    /// 絵文字の断片にする。runsが無く表示不可文字も
    /// 無ければ空（平文はtext()側で取る）。
    /// sourceは診断の文脈表示用（ライブ／リプレイ／
    /// コメント）
    static func emojiSegments(
        _ node: Any?,
        source: String = "不明") -> [EmojiTextSegment] {
        guard let runs = dict(node)?["runs"] as? [Any]
        else {
            // runs無し（simpleText等）に表示不可文字が
            // 入る形も診断に残す。表示不可文字は
            // 画像なしカスタム絵文字の断片として残し、
            // トグルOFF時の行非表示判定に掛ける
            if let plain = text(node), hasUndisplayable(plain) {
                recordUndisplayableDiag(
                    run: dict(node) ?? [:], emoji: nil,
                    text: plain, emojiURL: nil,
                    source: source)
                return plainTextSegments(plain)
            }
            return []
        }
        var segments: [EmojiTextSegment] = []
        for run in runs {
            guard let run = dict(run) else { continue }
            let text = string(run["text"]) ?? ""
            // emojiの置き場所は形式で揺れるため防御的に拾う
            let emoji = dict(run["emoji"])
                ?? dict(run["customEmoji"])
                ?? dict(dict(run["emojiRenderer"])?["emoji"])
                ?? dict(run["emojiRenderer"])
            var emojiURL = emojiImageURL(emoji: emoji, run: run)
            // 画像付きrunは対応表へ学習し、emojiIdのみの
            // run（コメント等）は対応表から補う
            let emojiID = string(emoji?["emojiId"])
                ?? string(run["emojiId"])
            var registeredShortcut = ""
            if let emojiID, !emojiID.isEmpty {
                if let emojiURL {
                    registerEmojiImage(
                        id: emojiID, url: emojiURL,
                        shortcut: emojiShortcut(
                            emoji: emoji, run: run))
                } else if let registered =
                    registeredEmojiImage(id: emojiID) {
                    emojiURL = registered.url
                    registeredShortcut = registered.shortcut
                }
            }
            let undisplayable = hasUndisplayable(text)
            if undisplayable {
                recordUndisplayableDiag(
                    run: run, emoji: emoji, text: text,
                    emojiURL: emojiURL, source: source)
            }
            // emojiキーが無くても、画像付きでtextが
            // 表示不可／空のrunは絵文字として扱う
            let isEmojiRun = emoji != nil
                || (emojiURL != nil
                    && (undisplayable || text.isEmpty))
            if isEmojiRun {
                var shortcut = emojiShortcut(emoji: emoji, run: run)
                if shortcut.isEmpty {
                    shortcut = registeredShortcut
                }
                // カスタム判定はisCustomEmojiが正。無ければ
                // emojiId・画像URL・表示不可文字の有無で見る
                // （画像なし表示OFFで落とす対象の判定用）。
                // ただし標準絵文字はemojiId自体が実絵文字
                // （⭐等）なので、その形はカスタムとしない
                let standardEmojiID = emojiID.flatMap {
                    isEmojiLikeText($0) ? $0 : nil
                }
                let isCustom = (emoji?["isCustomEmoji"]
                    as? Bool)
                    ?? (standardEmojiID == nil
                        && (emojiID != nil || emojiURL != nil
                            || undisplayable))
                let fallback: String
                if isEmojiLikeText(text) {
                    fallback = text
                } else if !isCustom,
                          let standardEmojiID {
                    // 標準絵文字はショートカット表記
                    // （:star:等）でなく実絵文字を残す。
                    // チャット欄は画像表示のまま、弾幕等の
                    // 平文表示でも絵文字として流れる
                    fallback = standardEmojiID
                } else if !shortcut.isEmpty {
                    fallback = shortcut
                } else if !text.isEmpty, !undisplayable {
                    fallback = text
                } else {
                    fallback = ""
                }
                segments.append(.init(
                    text: fallback, emojiURL: emojiURL,
                    isCustomEmoji: isCustom))
            } else if !text.isEmpty {
                // emoji情報が無い表示不可文字（リプレイの
                // □等）は通常文字として除去せず、画像なし
                // カスタム絵文字の断片にする。除去すると
                // 本文が空のまま行だけ残り、トグルOFFでも
                // 行非表示判定に掛からない
                segments.append(
                    contentsOf: plainTextSegments(text))
            }
        }
        return segments
    }

    /// 絵文字のショートカット表記。shortcuts配列・
    /// shortcut文字列・searchTerms・アクセシビリティ
    /// ラベルの順に防御的に拾う
    private static func emojiShortcut(
        emoji: [String: Any]?, run: [String: Any]) -> String {
        if let emoji {
            if let shortcut = array(emoji["shortcuts"])
                .compactMap({ string($0) }).first,
               !shortcut.isEmpty {
                return shortcut
            }
            if let shortcut = string(emoji["shortcut"]),
               !shortcut.isEmpty {
                return shortcut
            }
            if let term = array(emoji["searchTerms"])
                .compactMap({ string($0) }).first,
               !term.isEmpty {
                return term.hasPrefix(":") ? term : ":\(term):"
            }
        }
        func accessibilityLabel(
            _ owner: [String: Any]?) -> String? {
            guard let owner else { return nil }
            return string(
                dict(dict(owner["accessibility"])?["accessibilityData"])?["label"])
        }
        let label = accessibilityLabel(run)
            ?? accessibilityLabel(emoji)
        if let label, !label.isEmpty, !hasUndisplayable(label) {
            return label
        }
        return ""
    }

    /// 絵文字画像URL。表示は16pt程度なので、
    /// 幅48以上の最小候補（無ければ最大）を選ぶ。
    /// image／thumbnail／thumbnails直下、URL文字列直下など
    /// 形式の揺れを防御的に拾う
    private static func emojiImageURL(
        emoji: [String: Any]?, run: [String: Any]) -> URL? {
        var sources: [Any] = []
        if let emoji {
            sources.append(emoji)
            if let image = emoji["image"] { sources.append(image) }
            if let thumbnail = emoji["thumbnail"] {
                sources.append(thumbnail)
            }
        }
        if let image = run["image"] { sources.append(image) }
        if let thumbnail = run["thumbnail"] {
            sources.append(thumbnail)
        }
        var thumbnails: [[String: Any]] = []
        for source in sources {
            if let dict = dict(source) {
                thumbnails += array(dict["thumbnails"])
                    .compactMap { ITParse.dict($0) }
                if string(dict["url"]) != nil {
                    thumbnails.append(dict)
                }
            } else if let list = source as? [Any] {
                thumbnails += list.compactMap { dict($0) }
            } else if let urlText = string(source),
                      urlText.hasPrefix("http")
                        || urlText.hasPrefix("//") {
                thumbnails.append(["url": urlText])
            }
        }
        var best: [String: Any]?
        var largest: [String: Any]?
        for candidate in thumbnails {
            let width = (candidate["width"] as? NSNumber)?
                .intValue ?? 0
            if width >= 48,
               best == nil
                || width < ((best?["width"] as? NSNumber)?
                    .intValue ?? Int.max) {
                best = candidate
            }
            if largest == nil
                || width > ((largest?["width"] as? NSNumber)?
                    .intValue ?? -1) {
                largest = candidate
            }
        }
        guard var urlText = string(
            (best ?? largest)?["url"]) else { return nil }
        if urlText.hasPrefix("//") { urlText = "https:" + urlText }
        return URL(string: urlText)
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

    /// 複数キーの最初の値を1回走査でまとめて拾う。
    /// watch応答（1MB級）で項目ごとに全体走査していた分を
    /// 1回に減らす。全キー見つかれば打ち切る
    static func findFirstValues(
        in node: Any?, keys: Set<String>) -> [String: Any] {
        var found: [String: Any] = [:]
        walkUntil(node) { d in
            for key in keys where found[key] == nil {
                if let value = d[key] { found[key] = value }
            }
            return found.count == keys.count
        }
        return found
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

    /// 剪定付き走査。visitがtrueを返した辞書の配下は辿らない
    static func walkPruning(_ node: Any?,
                            _ visit: (JDict) -> Bool) {
        if let d = dict(node) {
            if visit(d) { return }
            for value in d.values { walkPruning(value, visit) }
        } else if let a = node as? [Any] {
            for value in a { walkPruning(value, visit) }
        }
    }

    /// thumbnails / sources 配列から表示サイズに見合う幅のURL
    static func imageURL(_ node: Any?,
                         maxWidth: Int = 1280) -> URL? {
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
            if width <= maxWidth,
               width >= ((best?["width"] as? Int) ?? -1) { best = candidate }
            if smallest == nil
                || width < ((smallest?["width"] as? Int) ?? Int.max) {
                smallest = candidate
            }
        }
        guard var urlText = string((best ?? smallest)?["url"]) else { return nil }
        if urlText.hasPrefix("//") { urlText = "https:" + urlText }
        if maxWidth >= 1280,
           urlText.contains("i.ytimg.com/vi/") {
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
        let segments = text.split(separator: ":")
        // 異常な桁数で乗算が溢れて落ちないよう上限を置く
        guard segments.count == 2 || segments.count == 3,
              segments.allSatisfy({ $0.count <= 6 })
        else { return nil }
        let parts = segments.compactMap { Int($0) }
        guard parts.count == segments.count,
              parts.allSatisfy({ $0 >= 0 }) else { return nil }
        return parts.reduce(0) { $0 * 60 + $1 }
    }

    /// サーバー側の視聴進捗％（0〜100）をサムネイル
    /// オーバーレイ配下から拾う。形式は3つ:
    /// 旧形式 thumbnailOverlayResumePlaybackRenderer
    /// .percentDurationWatched、lockup形式
    /// thumbnailOverlayProgressBarViewModel.startPercent、
    /// TV tile形式ヘッダーオーバーレイの
    /// percentDurationWatched。0以下・無しはnil
    static func watchedPercent(in node: Any?) -> Int? {
        var found: Int?
        walkUntil(node) { d in
            for key in ["thumbnailOverlayResumePlaybackRenderer",
                        "thumbnailOverlayProgressBarViewModel"] {
                if let overlay = dict(d[key]) {
                    found = percentValue(overlay["percentDurationWatched"])
                        ?? percentValue(overlay["startPercent"])
                    if found != nil { return true }
                }
            }
            if let value = percentValue(d["percentDurationWatched"]) {
                found = value
                return true
            }
            return false
        }
        guard let found, found > 0 else { return nil }
        return min(found, 100)
    }

    private static func percentValue(_ value: Any?) -> Int? {
        if let number = value as? NSNumber {
            let double = number.doubleValue
            guard double.isFinite, abs(double) < 1e9
            else { return nil }
            return Int(double)
        }
        if let text = value as? String {
            return Int(text) ?? Double(text).flatMap {
                $0.isFinite && abs($0) < 1e9 ? Int($0) : nil
            }
        }
        return nil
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
    static func feedVideos(in json: JDict, includeShorts: Bool = false)
        -> (videos: [VideoItem], continuation: String?) {
        var result: [VideoItem] = []
        var seen = Set<String>()
        var continuation: String?
        var fallback: String?
        collectVideos(node: json, into: &result, seen: &seen,
                      continuation: &continuation, fallback: &fallback,
                      includeShorts: includeShorts)
        return (result, continuation ?? fallback)
    }

    /// プレイリスト詳細の中身だけ。応答全体を走査すると
    /// サーバーが一緒に返す候補／おすすめ欄まで混ざるため、
    /// playlistVideoRenderer だけを拾い、続きトークンも
    /// プレイリスト一覧（playlistVideoListRenderer）の
    /// 中からだけ取る。中身形式が違う応答（1件も取れない）
    /// では従来の全体走査へ落とす
    static func playlistVideos(in json: JDict)
        -> (videos: [VideoItem], continuation: String?) {
        var result: [VideoItem] = []
        var seen = Set<String>()
        var continuation: String?
        var fallback: String?
        func walk(_ node: Any?, inList: Bool) {
            if let d = dict(node) {
                let inList = inList
                    || d["playlistVideoListRenderer"] != nil
                if inList {
                    captureContinuation(
                        d, continuation: &continuation,
                        fallback: &fallback)
                }
                if let renderer = dict(
                    d["playlistVideoRenderer"]),
                   let video = parseVideoRenderer(renderer),
                   !seen.contains(video.id) {
                    seen.insert(video.id)
                    result.append(video)
                    return
                }
                for value in d.values {
                    walk(value, inList: inList)
                }
            } else if let a = node as? [Any] {
                for value in a { walk(value, inList: inList) }
            }
        }
        walk(json, inList: false)
        if result.isEmpty {
            return feedVideos(in: json)
        }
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

    /// 広告／プロモーション枠のコンテナ。この配下の動画タイルは
    /// 通常動画として拾わない（ホームに名前「.」の広告が混ざる対策）
    private static let adContainerKeys: Set<String> = [
        "adSlotRenderer", "inFeedAdLayoutRenderer",
        "promotedVideoRenderer", "compactPromotedVideoRenderer",
        "promotedSparklesWebRenderer", "promotedSparklesTextSearchRenderer",
        "searchPyvRenderer", "bannerPromoRenderer",
        "statementBannerRenderer", "mealbarPromoRenderer",
        "brandVideoShelfRenderer", "brandVideoSingletonRenderer",
        "primetimePromoRenderer", "movieOfferModuleRenderer",
        "displayAdRenderer", "videoAdRenderer",
    ]

    /// 区切り文字だけの文字列（チャンネル名として採用しない）
    private static func isSeparatorOnly(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        return !trimmed.isEmpty
            && trimmed.allSatisfy { ".•・·-|/".contains($0) }
    }

    private static func collectVideos(node: Any?, into result: inout [VideoItem],
                                      seen: inout Set<String>,
                                      continuation: inout String?,
                                      fallback: inout String?,
                                      includeShorts: Bool = false) {
        if let d = dict(node) {
            captureContinuation(d, continuation: &continuation,
                                fallback: &fallback)
            // 広告／プロモーション枠はサブツリーごとスキップする
            if d.keys.contains(where: {
                adContainerKeys.contains($0)
                    || $0.hasPrefix("promoted")
                    || $0.hasSuffix("PromoRenderer")
            }) {
                return
            }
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
            if includeShorts {
                // 履歴等ではショート形式も収集し、印を付ける。
                // 通常フィードでは棚のショートを混ぜない
                if let reel = dict(d["reelItemRenderer"]) {
                    if let video = parseReelItem(reel),
                       !seen.contains(video.id) {
                        seen.insert(video.id)
                        result.append(video)
                    }
                    return
                }
                if let lockup = dict(d["shortsLockupViewModel"]) {
                    if let video = parseShortsLockup(lockup),
                       !seen.contains(video.id) {
                        seen.insert(video.id)
                        result.append(video)
                    }
                    return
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
                              continuation: &continuation, fallback: &fallback,
                              includeShorts: includeShorts)
            }
        } else if let a = node as? [Any] {
            for value in a {
                collectVideos(node: value, into: &result, seen: &seen,
                              continuation: &continuation, fallback: &fallback,
                              includeShorts: includeShorts)
            }
        }
    }

    private static let metaScanSkipKeys: Set<String> = [
        "title", "headline", "description",
        "attributedDescriptionBodyText", "ownerText",
        "shortBylineText", "longBylineText", "byline",
        "authorText", "accessibility",
        "accessibilityData", "channelTitle",
    ]

    /// 形式ごとに欠けるメタ表記の共通フォールバック。
    /// キー順に辿り最初に一致したものを採用する
    /// （以前は全走査で最後の一致が勝ち辞書順不定だった）。
    /// タイトル・概要欄等の配下は見ない
    private static func fallbackMetaText(
        in node: Any?, matching: (String) -> Bool) -> String? {
        var found: String?
        func scan(_ node: Any?) {
            if found != nil { return }
            if let d = dict(node) {
                for key in d.keys.sorted()
                where !metaScanSkipKeys.contains(key) {
                    let value = d[key]
                    if let t = string(value), matching(t) {
                        found = t
                        return
                    }
                    scan(value)
                    if found != nil { return }
                }
            } else if let a = node as? [Any] {
                for value in a {
                    scan(value)
                    if found != nil { return }
                }
            }
        }
        scan(node)
        return found
    }

    /// メンバー限定・配信予定・開始予定時刻を1回の走査で判定。
    /// タイトル・概要欄等の配下は見ない（本文中の文字列で
    /// 誤判定しないため）
    private static func videoFlags(in node: Any?)
        -> (isMembersOnly: Bool, isUpcoming: Bool,
            scheduledStartAt: Date?) {
        var membersOnly = false
        var upcoming = false
        var scheduled: Date?
        func scan(_ node: Any?) {
            if membersOnly, upcoming, scheduled != nil {
                return
            }
            if let d = dict(node) {
                if d["upcomingEventData"] != nil {
                    upcoming = true
                    if scheduled == nil,
                       let event = dict(d["upcomingEventData"]) {
                        if let text = string(event["startTime"]),
                           let epoch = Double(text), epoch > 0 {
                            scheduled = Date(
                                timeIntervalSince1970: epoch)
                        } else if let epoch =
                            event["startTime"] as? Double,
                                  epoch > 0 {
                            scheduled = Date(
                                timeIntervalSince1970: epoch)
                        }
                    }
                }
                if string(d["style"]) == "UPCOMING" {
                    upcoming = true
                }
                // バッジ種別での判定。文言がアクセシビリティ
                // ラベルにしか無い形や言語が違う応答でも拾える。
                // 旧形式metadataBadgeRenderer.styleは
                // BADGE_STYLE_TYPE_MEMBERS_ONLY、新形式
                // badgeViewModel.badgeStyleはBADGE_MEMBERS_ONLY。
                // メンバー先行（MEMBERS_FIRST）は限定ではない
                // ため含めない
                if !membersOnly,
                   let badgeStyle = string(d["style"])
                       ?? string(d["badgeStyle"]),
                   badgeStyle.contains("MEMBERS_ONLY") {
                    membersOnly = true
                }
                for key in d.keys.sorted()
                where !metaScanSkipKeys.contains(key) {
                    let value = d[key]
                    if let t = string(value) {
                        let lower = t.lowercased()
                        if !membersOnly,
                           t.contains("メンバー限定")
                            || lower.contains("members only")
                            || lower.contains("members-only") {
                            membersOnly = true
                        }
                        if !upcoming,
                           t.contains("配信予定")
                            || t.contains("公開予定")
                            || lower.contains("scheduled for")
                            || lower == "upcoming" {
                            upcoming = true
                        }
                    }
                    scan(value)
                    if membersOnly, upcoming,
                       scheduled != nil { return }
                }
            } else if let a = node as? [Any] {
                for value in a { scan(value) }
            }
        }
        scan(node)
        return (membersOnly, upcoming, scheduled)
    }

    /// コラボ動画かどうか（avatarStack形状の有無）。
    /// 通常カードでは余分な走査をしないための入口判定
    static func hasAvatarStack(in node: Any?) -> Bool {
        findValue(in: node, key: "avatarStack") != nil
            || findValue(in: node,
                         key: "avatarStackViewModel") != nil
    }

    /// コラボレーター一覧。動画ページのvideoOwnerRendererも
    /// カードのlockupMetadataViewModel.imageも、通常の
    /// title/thumbnailの代わりにattributedTitle＋avatarStack＋
    /// コラボレーター一覧ダイアログ（showDialogCommand）を
    /// 持つ。一覧（名前・チャンネルID・登録者数・アイコン）は
    /// ダイアログ内listItemsに同梱され追加通信は要らない。
    /// ダイアログが読めない形ではavatarStackの画像だけ拾う
    /// （ID・名前は空、先頭アイコン表示用）
    static func collaborators(in host: Any?) -> [ChannelItem] {
        var result: [ChannelItem] = []
        walkUntil(host) { d in
            guard let items = d["listItems"] as? [Any],
                  !items.isEmpty else { return false }
            var parsed: [ChannelItem] = []
            for raw in items {
                guard let item = dict(raw) else { continue }
                let vm = dict(item["listItemViewModel"]) ?? item
                let id = channelID(in: vm) ?? ""
                let avatar = imageURL(
                    findValue(in: vm["leadingAccessory"],
                              key: "image"),
                    maxWidth: 176)
                    ?? imageURL(vm["leadingAccessory"],
                                maxWidth: 176)
                guard !id.isEmpty || avatar != nil else {
                    continue
                }
                // subtitleは「@handle • 登録者数」形式。
                // bidi分離文字が混ざることがあるので落とす
                let subtitle = (text(vm["subtitle"]) ?? "")
                    .filter {
                        !$0.unicodeScalars.contains {
                            (0x2066...0x2069)
                                .contains($0.value)
                        }
                    }
                let parts = subtitle
                    .components(separatedBy: "•")
                    .map {
                        $0.trimmingCharacters(in: .whitespaces)
                    }
                    .filter { !$0.isEmpty }
                parsed.append(ChannelItem(
                    id: id,
                    title: text(vm["title"])
                        ?? text(vm["headline"]) ?? "",
                    descriptionText: "",
                    avatarURL: avatar,
                    subscriberText: parts.first {
                        $0.contains("登録者")
                            || $0.lowercased()
                                .contains("subscriber")
                    },
                    customURL: parts.first {
                        $0.hasPrefix("@")
                    }))
            }
            if parsed.count >= 2 {
                result = parsed
                return true
            }
            return false
        }
        if !result.isEmpty { return Array(result.prefix(5)) }
        // ダイアログが無い形: avatarStack配下の画像を
        // 配列順に拾う（辞書の走査順では並びが崩れるため
        // 順序付き再帰で辿り、ダイアログ側は辿らない）
        var urls: [URL] = []
        func collect(_ node: Any?) {
            guard urls.count < 5 else { return }
            if let d = dict(node) {
                if d["sources"] != nil
                    || d["thumbnails"] != nil {
                    if let url = imageURL(d, maxWidth: 176),
                       !urls.contains(url) {
                        urls.append(url)
                    }
                    return
                }
                let priority = ["avatars", "avatarStack",
                                "avatarStackViewModel",
                                "image", "avatarViewModel"]
                let skip: Set<String> = [
                    "rendererContext", "navigationEndpoint",
                    "showDialogCommand", "commandContext",
                    "onTap",
                ]
                for key in priority {
                    if let value = d[key] { collect(value) }
                }
                for (key, value) in d
                where !priority.contains(key)
                    && !skip.contains(key) {
                    collect(value)
                }
            } else if let a = node as? [Any] {
                for value in a { collect(value) }
            }
        }
        collect(findValue(in: host, key: "avatarStack")
                ?? findValue(in: host,
                             key: "avatarStackViewModel"))
        guard urls.count >= 2 else { return [] }
        return urls.map {
            ChannelItem(id: "", title: "",
                        descriptionText: "", avatarURL: $0)
        }
    }

    private static func parseVideoRenderer(_ r: JDict) -> VideoItem? {
        guard let videoID = string(r["videoId"]), !videoID.isEmpty else { return nil }
        // MWEB形式は title ではなく headline
        let title = text(r["title"]) ?? text(r["headline"]) ?? ""
        let ownerNode = r["ownerText"] ?? r["shortBylineText"] ?? r["longBylineText"]
        let rawChannelTitle = text(ownerNode) ?? ""
        let channelTitle = isSeparatorOnly(rawChannelTitle) ? "" : rawChannelTitle
        // ownerTextに無い場合はレンダラー全体から拾う
        // （MWEBのchannelThumbnail内navigationEndpoint等）
        let channelID = channelID(in: ownerNode) ?? channelID(in: r) ?? ""
        // MWEB形式は channelThumbnail にアバターが直接入る（別途取得が不要になる）
        let avatarNode = findValue(in: r["channelThumbnailSupportedRenderers"],
                                   key: "thumbnail")
            ?? findValue(in: r["channelThumbnail"], key: "thumbnail")
            ?? r["channelThumbnail"]
        let durationText = text(r["lengthText"])
        var viewText = text(r["viewCountText"]) ?? text(r["shortViewCountText"])
        if viewText == nil {
            viewText = fallbackMetaText(in: r) {
                ($0.contains("回視聴") || $0.contains("視聴中")
                    || (($0.contains("万") || $0.contains("億"))
                        && $0.contains(where: \.isNumber)
                        && $0.count <= 16))
            }
        }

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

        let flags = videoFlags(in: r)
        // コラボ動画はchannelThumbnailがavatarStack形状で
        // 通常のアバター・IDが取れない。一覧から先頭を
        // 主チャンネルにし、全員分を重なり表示用に持つ
        let collabs = hasAvatarStack(in: r)
            ? collaborators(in: r) : []
        return VideoItem(
            id: videoID,
            title: title,
            channelID: collabs.first.flatMap { $0.id.isEmpty ? nil : $0.id }
                ?? channelID,
            channelTitle: channelTitle.isEmpty
                ? (collabs.first?.title ?? "")
                : channelTitle,
            thumbnailURL: imageURL(r["thumbnail"]),
            channelAvatarURL: imageURL(avatarNode, maxWidth: 176)
                ?? collabs.first?.avatarURL,
            collaborators: collabs.count >= 2
                ? collabs : nil,
            publishedText: text(r["publishedTimeText"])
                ?? text(r["publishedTime"]) ?? text(r["relativeDateText"]),
            viewCountText: viewText,
            durationSeconds: parseDurationText(durationText),
            durationText: durationText,
            isLive: isLive,
            isMembersOnly: flags.isMembersOnly,
            isUpcoming: flags.isUpcoming,
            scheduledStartAt: flags.scheduledStartAt,
            watchedPercent: watchedPercent(in: r["thumbnailOverlays"]),
            // 再生リスト項目の削除用ID。直下に無い形式では
            // メニューの削除エンドポイント内から拾う
            playlistSetVideoID: string(r["setVideoId"])
                ?? string(findValue(in: r["menu"], key: "setVideoId"))
        )
    }

    /// TVHTML5 文脈の tileRenderer（登録チャンネル/履歴等）
    private static func parseTile(_ r: JDict) -> VideoItem? {
        let contentType = string(r["contentType"]) ?? ""
        let tileIsShort = contentType.contains("SHORT")
        guard contentType.isEmpty || contentType.contains("VIDEO")
                || tileIsShort else { return nil }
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
        var firstLineSeparatorOnly = false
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
                // 先頭が区切り文字（.／•）の枠では次の部品を名前とする
                channelTitle = texts.first { !isSeparatorOnly($0) } ?? ""
                firstLineSeparatorOnly = !texts.isEmpty && channelTitle.isEmpty
            } else {
                metaParts.append(contentsOf: texts)
            }
        }
        // チャンネル行が区切り文字だけのタイルは広告／プロモ枠として落とす
        if firstLineSeparatorOnly { return nil }
        // 「146万回視聴 • 3日前」のような結合行も部品に割る
        let splitParts = metaParts.flatMap {
            $0.components(separatedBy: CharacterSet(charactersIn: "•・"))
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
        }
        let metaLine = splitParts.joined(separator: " ")
        var tileViewText = splitParts.first {
            $0.contains("視聴") || $0.contains("回")
                || $0.hasSuffix("万") || $0.hasSuffix("億")
        }
        if tileViewText == nil {
            tileViewText = fallbackMetaText(in: r) {
                ($0.contains("回視聴") || $0.contains("視聴中")
                    || (($0.contains("万") || $0.contains("億"))
                        && $0.contains(where: \.isNumber)
                        && $0.count <= 16))
            }
        }
        var tilePublishedText = splitParts.first {
            $0.hasSuffix("前") || $0.contains("配信") || $0.contains("公開")
        }
        if tilePublishedText == nil {
            tilePublishedText = fallbackMetaText(in: r) {
                $0.hasSuffix("前") && $0.count <= 12
            }
        }
        var durationText = findText(in: header["thumbnailOverlays"], key: "simpleText")
        if durationText == nil || parseDurationText(durationText) == nil {
            // バッジ位置（thumbnailOverlays配下）だけを探し、
            // 最初に見つけた時間形式を採用する。全体走査の
            // 最後勝ちだと無関係な時間文字列を拾う
            durationText = nil
            walk(header["thumbnailOverlays"]) { d in
                guard durationText == nil else { return }
                for value in d.values {
                    if let t = string(value) ?? text(value),
                       parseDurationText(t.trimmingCharacters(
                           in: .whitespaces)) != nil {
                        durationText = t.trimmingCharacters(
                            in: .whitespaces)
                        break
                    }
                }
            }
        }
        let isLive = metaLine.contains("視聴中")
            || (findText(in: header["thumbnailOverlays"], key: "style") == "LIVE")
        let flags = videoFlags(in: r)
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
            isLive: isLive,
            isShort: tileIsShort ? true : nil,
            isMembersOnly: flags.isMembersOnly,
            isUpcoming: flags.isUpcoming,
            scheduledStartAt: flags.scheduledStartAt,
            watchedPercent: watchedPercent(in: header)
        )
    }

    /// 新形式 lockupViewModel（ホームフィードで多用される）
    private static func parseLockup(_ r: JDict) -> VideoItem? {
        let contentType = string(r["contentType"]) ?? ""
        let lockupIsShort = contentType.contains("SHORT")
        guard contentType.isEmpty || contentType.contains("VIDEO")
                || lockupIsShort else { return nil }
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
        // 部品が結合されている形式にも対応する
        let splitParts = uniqueParts.flatMap {
            $0.components(
                separatedBy: CharacterSet(charactersIn: "•・"))
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
        }
        var viewText = splitParts.first {
            $0.contains("視聴") || $0.contains("回")
                || $0.hasSuffix("万") || $0.hasSuffix("億")
        }
        if viewText == nil {
            viewText = fallbackMetaText(in: r) {
                ($0.contains("回視聴") || $0.contains("視聴中")
                    || (($0.contains("万") || $0.contains("億"))
                        && $0.contains(where: \.isNumber)
                        && $0.count <= 16))
            }
        }
        var publishedText = splitParts.first {
            $0.hasSuffix("前") || $0.contains("配信") || $0.contains("公開")
        }
        if publishedText == nil {
            publishedText = fallbackMetaText(in: r) {
                $0.hasSuffix("前") && $0.count <= 12
            }
        }
        // チャンネル行が無い形式（チャンネルページ等）では再生数を
        // チャンネル名にしない
        let channelTitle = splitParts.first {
            $0 != viewText && $0 != publishedText && !isSeparatorOnly($0)
        } ?? ""

        // サムネイルと長さバッジ
        let thumbnailNode = findValue(in: r["contentImage"], key: "image")
        var durationText: String?
        var isLive = false
        // バッジはサムネイル側（contentImage配下）だけを探し、
        // 最初に見つけた時間形式を採用する。全体走査の
        // 最後勝ちだとタイトル等の時間文字列を拾う
        walk(r["contentImage"]) { d in
            for value in d.values {
                guard let badgeText = string(value)
                        ?? text(value) else {
                    continue
                }
                let trimmed = badgeText.trimmingCharacters(
                    in: .whitespaces)
                if durationText == nil,
                   parseDurationText(trimmed) != nil {
                    durationText = trimmed
                } else if badgeText.contains("ライブ")
                            || badgeText.uppercased() == "LIVE" {
                    isLive = true
                }
            }
        }
        if let viewText, viewText.contains("視聴中") { isLive = true }

        // チャンネルアバターとID。コラボ動画は
        // image.avatarStackViewModel形状で、全体走査の
        // channelIDは誰を拾うか不定なため一覧の先頭を使う
        let avatarNode = findValue(in: metadata?["image"], key: "image")
        let collabs = hasAvatarStack(in: metadata?["image"])
            ? collaborators(in: metadata?["image"]) : []
        let channelID = collabs.first.flatMap { $0.id.isEmpty ? nil : $0.id }
            ?? channelID(in: metadata) ?? ""

        let flags = videoFlags(in: r)
        return VideoItem(
            id: videoID,
            title: title,
            channelID: channelID,
            channelTitle: channelTitle.isEmpty
                ? (collabs.first?.title ?? "")
                : channelTitle,
            thumbnailURL: imageURL(thumbnailNode),
            channelAvatarURL: collabs.first?.avatarURL
                ?? imageURL(avatarNode, maxWidth: 176),
            collaborators: collabs.count >= 2
                ? collabs : nil,
            publishedText: publishedText,
            viewCountText: viewText,
            durationSeconds: parseDurationText(durationText),
            durationText: durationText,
            isLive: isLive,
            isShort: lockupIsShort ? true : nil,
            isMembersOnly: flags.isMembersOnly,
            isUpcoming: flags.isUpcoming,
            scheduledStartAt: flags.scheduledStartAt,
            watchedPercent: watchedPercent(in: r["contentImage"])
        )
    }

    /// フィード末尾の continuation トークン。優先順位は
    /// captureContinuationと同じ（標準形式の最後、無ければ
    /// 変形形式の最初）
    static func feedContinuation(in json: JDict) -> String? {
        var continuation: String?
        var fallback: String?
        walk(json) { d in
            captureContinuation(
                d, continuation: &continuation,
                fallback: &fallback)
        }
        return continuation ?? fallback
    }

    // MARK: 動画ページ（next）

    static func watchPage(in json: JDict, videoID: String) -> WatchPage {
        // 応答全体（1MB級）の走査は1回だけにし、必要な
        // キー・トークン・絵文字登録をまとめて拾う。
        // 各キーは最初に見つけた値を採用する（従来の
        // 個別走査と同じ先勝ち）。createCommentParamsは
        // ゲスト応答に無く常に空振りだったため探索しない
        // （投稿時は別途構築／取得する）。
        // sendLiveChatMessageEndpointはライブ時のみ後追い
        let keys: Set<String> = [
            "videoPrimaryInfoRenderer",
            "videoSecondaryInfoRenderer",
            "videoMetadataViewModel",
            "channelBarHeaderViewModel",
            "factoidIfIndifferent",
            "secondaryResults",
            "attributedDescriptionBodyText",
            "commentsHeaderRenderer",
            "liveChatRenderer",
            "subscribeButtonRenderer",
            "subscribeState",
            "likeButtonViewModel",
        ]
        var found: [String: Any] = [:]
        var sortItems: [JDict] = []
        var timedToken: String?
        var commentsContinuation: String?
        walk(json) { d in
            // customEmojis一覧がwatch応答側にある形に備え、
            // コメント取得より先に対応表へ登録しておく
            registerEmojiImageIfPresent(in: d)
            for key in keys where found[key] == nil {
                if let value = d[key] { found[key] = value }
            }
            collectSortItems(from: d, into: &sortItems)
            if let item = dict(d["sortFilterSubMenuItemRenderer"]) {
                // 「時刻に合わせて」のトークン（先勝ち）
                if timedToken == nil {
                    let title = text(item["title"]) ?? ""
                    if title.contains("時刻")
                        || title.lowercased()
                            .contains("timestamp") {
                        timedToken = feedContinuation(in: item)
                            ?? string(dict(dict(
                                item["serviceEndpoint"])?[
                                    "continuationCommand"])?["token"])
                    }
                }
            }
            // コメント継続トークン（先勝ち）
            if commentsContinuation == nil {
                if let section = dict(d["itemSectionRenderer"]),
                   let identifier =
                    string(section["sectionIdentifier"]),
                   identifier.contains("comment") {
                    commentsContinuation =
                        feedContinuation(in: section)
                } else if let panel = dict(
                    d["engagementPanelSectionListRenderer"]),
                          let target = string(panel["targetId"]),
                          target.contains("comment") {
                    commentsContinuation =
                        feedContinuation(in: panel)
                }
            }
        }
        let primary = dict(found["videoPrimaryInfoRenderer"])
        let secondary = dict(found["videoSecondaryInfoRenderer"])
        let owner = dict(findValue(in: secondary, key: "videoOwnerRenderer"))
        // コラボ動画のownerはtitle/thumbnailを持たず
        // attributedTitle（「○○ と他N件」）＋avatarStack＋
        // 一覧ダイアログだけ。先頭を主チャンネルにする
        let ownerCollabs = hasAvatarStack(in: owner)
            ? collaborators(in: owner) : []
        let ownerTitle = text(owner?["title"])
            ?? text(owner?["attributedTitle"])
            ?? ownerCollabs.first?.title ?? ""
        let ownerID = ownerCollabs.first
            .flatMap { $0.id.isEmpty ? nil : $0.id }
            ?? channelID(in: owner) ?? ""

        var video: VideoItem?
        if let primary {
            let viewNode = findValue(in: primary, key: "videoViewCountRenderer")
            let viewText = text(dict(viewNode)?["viewCount"])
                ?? text(dict(viewNode)?["shortViewCount"])
            // 説明文とメンションは同じノードから取る
            // （別ノードだと位置がずれる）
            let descriptionCandidates: [Any?] = [
                findValue(in: secondary,
                          key: "attributedDescriptionBodyText"),
                secondary?["description"],
                found["attributedDescriptionBodyText"],
            ]
            let descriptionNode: Any? =
                descriptionCandidates.first {
                    text($0) != nil
                } ?? nil
            let description = text(descriptionNode) ?? ""
            let mentions = descriptionMentions(
                in: descriptionNode)
            video = VideoItem(
                id: videoID,
                title: text(primary["title"]) ?? "",
                channelID: ownerID,
                channelTitle: ownerTitle,
                channelAvatarURL: imageURL(owner?["thumbnail"], maxWidth: 176)
                    ?? ownerCollabs.first?.avatarURL,
                collaborators: ownerCollabs.count >= 2
                    ? ownerCollabs : nil,
                publishedText: text(primary["dateText"]) ?? text(primary["relativeDateText"]),
                viewCountText: viewText,
                likeCountText: likeCountText(in: primary),
                descriptionText: description,
                descriptionMentions: mentions.isEmpty
                    ? nil : mentions,
                isMembersOnly: videoFlags(in: primary)
                    .isMembersOnly
            )
        }

        var channel: ChannelItem?
        if let owner {
            channel = ChannelItem(
                id: ownerID,
                title: ownerTitle,
                descriptionText: "",
                avatarURL: imageURL(owner["thumbnail"], maxWidth: 352)
                    ?? ownerCollabs.first?.avatarURL,
                bannerURL: nil,
                subscriberText: text(owner["subscriberCountText"])
                    ?? ownerCollabs.first?.subscriberText
            )
        }

        // MWEB形式（videoPrimaryInfoRenderer等が無い）。
        // VM実測2026-12-15の形状: videoMetadataViewModel（タイトル・
        // 再生数・投稿時期）、channelBarHeaderViewModel（チャンネル名・
        // 登録者数・アバター・チャンネルID）、説明は
        // attributedDescriptionBodyText、いいね数はfactoid
        if video == nil,
           let metadata = dict(found["videoMetadataViewModel"]) {
            let subtitle = dict(findValue(in: metadata,
                                          key: "videoSubtitleViewModel"))
            let header = dict(found["channelBarHeaderViewModel"])
            let avatarNode = findValue(in: header?["avatar"], key: "image")
            let headerCollabs = hasAvatarStack(in: header)
                ? collaborators(in: header) : []
            let headerID = headerCollabs.first
                .flatMap { $0.id.isEmpty ? nil : $0.id }
                ?? channelID(in: header) ?? ""
            let headerTitle = text(header?["title"])
                ?? text(header?["attributedTitle"])
                ?? headerCollabs.first?.title ?? ""
            let factoid = dict(found["factoidIfIndifferent"])
            let likeText = text(dict(dict(factoid?["factoidRenderer"])?["value"]))
            video = VideoItem(
                id: videoID,
                title: text(metadata["title"]) ?? "",
                channelID: headerID,
                channelTitle: headerTitle,
                channelAvatarURL: smallAvatarURL(imageURL(avatarNode))
                    ?? headerCollabs.first?.avatarURL,
                collaborators: headerCollabs.count >= 2
                    ? headerCollabs : nil,
                publishedText: text(subtitle?["date"]),
                viewCountText: text(subtitle?["viewCount"]),
                likeCountText: likeText,
                descriptionText: text(
                    found["attributedDescriptionBodyText"]) ?? "",
                descriptionMentions: {
                    let mentions = descriptionMentions(
                        in: found["attributedDescriptionBodyText"])
                    return mentions.isEmpty ? nil : mentions
                }(),
                isMembersOnly: videoFlags(in: metadata)
                    .isMembersOnly
            )
            if channel == nil, let header {
                channel = ChannelItem(
                    id: headerID,
                    title: headerTitle,
                    descriptionText: "",
                    avatarURL: smallAvatarURL(imageURL(avatarNode))
                        ?? headerCollabs.first?.avatarURL,
                    bannerURL: nil,
                    subscriberText: text(header["subtitle"]).map {
                        Lf("チャンネル登録者数 %@人", "\($0)")
                    }
                )
            }
        }

        // 関連動画（secondaryResults 配下を優先、無ければ全体から自分以外）
        var upNext: [VideoItem] = []
        if let secondaryResults = found["secondaryResults"] {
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
            video?.commentCount = commentCount(
                header: found["commentsHeaderRenderer"])
        }

        let chat = liveChatInfo(
            renderer: dict(found["liveChatRenderer"]))
        // 投稿用paramsはライブ／リプレイ時のみ後追いで探す
        // （通常動画では全体走査の空振りになるため）
        var liveChatSendParams: String?
        if found["liveChatRenderer"] != nil {
            liveChatSendParams = ITParse.findText(
                in: findValue(
                    in: json,
                    key: "sendLiveChatMessageEndpoint"),
                key: "params")
        }
        return WatchPage(video: video, channel: channel, upNext: upNext,
                         commentsContinuation: commentsContinuation,
                         commentsSortTokens: commentSortTokens(
                             items: sortItems),
                         commentsTimedContinuation: timedToken,
                         isSubscribed: subscribedState(found: found)
                             ?? false,
                         likeState: likeState(
                             button: found["likeButtonViewModel"]),
                         createCommentParams: nil,
                         liveChatContinuation: chat.continuation,
                         liveChatTopContinuation: chat.top,
                         liveChatAllContinuation: chat.all,
                         liveChatStartsWithTop: chat.startsWithTop,
                         liveChatIsReplay: chat.isReplay,
                         liveChatSendParams: liveChatSendParams)
    }

    /// 「12 本の動画」「0曲」等の件数表現だけを抜き出す
    static func countPhrase(in raw: String?) -> String? {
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
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if !trimmed.isEmpty,
           trimmed.allSatisfy({ $0.isNumber || $0 == "," }) {
            return trimmed
        }
        return nil
    }

    /// 件数表記を数値にする。「1.2万件」等に対応
    /// （以前は数字だけ拾い12になっていた）
    static func parseCountText(_ text: String?) -> Int64? {
        guard let text else { return nil }
        let normalized = text.replacingOccurrences(
            of: ",", with: "")
        var numberText = ""
        var multiplier: Double = 1
        var started = false
        for character in normalized {
            if character.isNumber || character == "." {
                numberText.append(character)
                started = true
                continue
            }
            if started {
                switch character {
                case "万": multiplier = 10_000
                case "億": multiplier = 100_000_000
                case "千": multiplier = 1_000
                case "K", "k": multiplier = 1_000
                case "M", "m": multiplier = 1_000_000
                case "B", "b": multiplier = 1_000_000_000
                default: break
                }
                break
            }
        }
        guard let value = Double(numberText), value >= 0,
              value * multiplier < 9.0e18
        else { return nil }
        return Int64((value * multiplier).rounded())
    }

    static func commentCount(in json: JDict) -> Int64? {
        commentCount(header: findValue(
            in: json, key: "commentsHeaderRenderer"))
    }

    private static func commentCount(header: Any?) -> Int64? {
        guard let header,
              let headerText = findText(in: header, key: "countText")
        else { return nil }
        return parseCountText(headerText)
    }

    /// コメントページ付随情報を1回走査で取る
    static func commentsPageMeta(in json: JDict)
        -> (continuation: String?, commentCount: Int64?,
            sortTokens: CommentSortTokens?) {
        var continuation: String?
        var fallback: String?
        var header: Any?
        var sortItems: [JDict] = []
        walk(json) { d in
            captureContinuation(
                d, continuation: &continuation,
                fallback: &fallback)
            if header == nil,
               let value = d["commentsHeaderRenderer"] {
                header = value
            }
            collectSortItems(from: d, into: &sortItems)
        }
        return (continuation ?? fallback,
                commentCount(header: header),
                commentSortTokens(items: sortItems))
    }

    /// ショートのコメント数・いいね数・音源情報を1回走査で取る
    static func shortsMeta(in json: JDict)
        -> (commentCount: Int64?, likeCountText: String?,
            audio: ShortsAudioInfo?) {
        var commentCount: Int64?
        var likeTitle: String?
        var pivot: JDict?
        var audioContinuation: String?
        walk(json) { d in
            if commentCount == nil,
               string(d["accessibilityId"])
                   == "id.reel_comment_button",
               let label = string(d["accessibilityText"]) {
                commentCount = parseCountText(label)
            }
            if likeTitle == nil,
               string(d["accessibilityId"])
                   == "id.reel_like_button",
               let value = string(d["title"]),
               !value.isEmpty {
                likeTitle = value
            }
            if pivot == nil,
               let value = dict(d["pivotButtonViewModel"]) {
                pivot = value
            }
            if audioContinuation == nil,
               let panel = dict(
                   d["engagementPanelSectionListRenderer"]),
               string(panel["targetId"])
                   == "engagement-panel-shorts-audio-pivot" {
                audioContinuation =
                    feedContinuation(in: panel)
            }
        }
        let audio = pivot.map {
            ShortsAudioInfo(
                title: text($0["soundAttributionTitle"])
                    ?? L("オリジナル音源"),
                thumbnailURL: imageURL($0["thumbnail"]),
                continuation: audioContinuation)
        }
        return (commentCount, likeTitle, audio)
    }

    static func shortsAudioInfo(in json: JDict) -> ShortsAudioInfo? {
        shortsMeta(in: json).audio
    }

    /// ライブチャットの継続トークン・表示モード切替トークンを
    /// liveChatRenderer からまとめて読む。
    /// 形状が合わない部分は nil のまま劣化させる
    private static func liveChatInfo(renderer: JDict?)
        -> (continuation: String?, top: String?, all: String?,
            startsWithTop: Bool?, isReplay: Bool) {
        guard let renderer else {
            return (nil, nil, nil, nil, false)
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
        // 本体の継続トークンは continuations[0] 配下。
        // renderer全体の走査は辞書順不定で、メニュー側の
        // トークンを拾うことがあるため後回しにする
        let primary = array(renderer["continuations"]).first
            .flatMap { findText(in: $0, key: "continuation") }
        return (primary
                    ?? findText(in: renderer, key: "continuation"),
                top, all, startsWithTop,
                renderer["isReplay"] as? Bool ?? false)
    }

    /// subscribeButtonRenderer の subscribed フラグ。
    /// ボタン自体が見つからなければ nil（不明）
    private static func subscribedState(in json: JDict) -> Bool? {
        subscribedState(found: findFirstValues(in: json, keys: [
            "subscribeButtonRenderer", "subscribeState",
        ]))
    }

    private static func subscribedState(
        found: [String: Any]) -> Bool? {
        if let button = dict(found["subscribeButtonRenderer"]),
           let subscribed = button["subscribed"] as? Bool {
            return subscribed
        }
        // MWEB形式: subscribeButtonViewModel > subscribeState.subscribed
        if let state = dict(found["subscribeState"]),
           let subscribed = state["subscribed"] as? Bool {
            return subscribed
        }
        return nil
    }

    /// いいね状態（新形式 toggleButtonViewModel の isToggled をベストエフォートで読む）
    private static func likeState(button: Any?) -> Int {
        guard let likeButton = button else {
            return 0
        }
        var toggled: Bool?
        walkUntil(likeButton) { d in
            if let value = d["isToggled"] as? Bool {
                toggled = value
            }
            return toggled != nil
        }
        return (toggled == true) ? 1 : 0
    }

    /// 並び替えメニュー項目の収集（watchPage／
    /// commentsPageMeta／commentSortTokens共通）。
    /// 実形状はsortFilterSubMenuRenderer.subMenuItemsの
    /// 直接の辞書。旧来想定の
    /// sortFilterSubMenuItemRenderer包みも受ける
    private static func collectSortItems(
        from d: JDict, into items: inout [JDict]) {
        if let menu = dict(d["sortFilterSubMenuRenderer"]) {
            for entry in array(menu["subMenuItems"]) {
                if let item = dict(entry) {
                    items.append(
                        dict(item["sortFilterSubMenuItemRenderer"])
                            ?? item)
                }
            }
        }
        if let item = dict(d["sortFilterSubMenuItemRenderer"]) {
            items.append(item)
        }
    }

    /// コメント並び替えメニューから人気順／新しい順のトークンを拾う。
    /// ライブチャットの表示モードメニュー（トップチャット等）と
    /// 混ざらないよう、チャット系タイトルは除外する。
    /// 初期順は人気順（WEB応答でselected。VM実測2026-12-24）
    static func commentSortTokens(in json: JDict)
        -> CommentSortTokens? {
        var items: [JDict] = []
        walk(json) { d in
            collectSortItems(from: d, into: &items)
        }
        return commentSortTokens(items: items)
    }

    private static func commentSortTokens(items: [JDict])
        -> CommentSortTokens? {
        var top: String?
        var newest: String?
        var timed: String?
        for item in items {
            let title = text(item["title"]) ?? ""
            if title.contains("チャット")
                || title.lowercased().contains("chat") { continue }
            let isTimed = title.contains("時刻")
                || title.lowercased().contains("timestamp")
            // 時刻順は弾幕側（watchPageのtimedToken）と同じ
            // 拾い方に揃える
            let token = isTimed
                ? (feedContinuation(in: item)
                   ?? string(dict(dict(item["serviceEndpoint"])?["continuationCommand"])?["token"]))
                : (string(dict(dict(item["serviceEndpoint"])?["continuationCommand"])?["token"])
                   ?? findText(in: item, key: "continuation"))
            guard let token else { continue }
            if title.contains("人気") || title == "Top"
                || title.lowercased().contains("top comments") {
                if top == nil { top = token }
            } else if title.contains("新しい")
                || title.lowercased().contains("newest") {
                if newest == nil { newest = token }
            } else if isTimed {
                if timed == nil { timed = token }
            }
        }
        if top == nil, newest == nil, timed == nil { return nil }
        return CommentSortTokens(top: top, newest: newest,
                                 timed: timed)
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

    // MARK: コメント

    static func comments(in json: JDict) -> [CommentItem] {
        // 走査は1回だけ。絵文字登録と3形式の素材を集め、
        // 解析は登録後に行う（以前は最大5回全体走査）
        var threads: [JDict] = []
        var singles: [JDict] = []
        var payloads: [(payload: JDict, entityKey: String?)] = []
        var surfaces: [JDict] = []
        var heartStates: [String: Bool] = [:]
        walk(json) { d in
            registerEmojiImageIfPresent(in: d)
            if let thread = dict(d["commentThreadRenderer"]) {
                threads.append(thread)
            }
            if let renderer = dict(d["commentRenderer"]) {
                singles.append(renderer)
            }
            if let payload = dict(d["commentEntityPayload"]) {
                payloads.append(
                    (payload, string(d["entityKey"])))
            }
            if let surface = dict(
                d["commentSurfaceEntityPayload"]) {
                surfaces.append(surface)
            }
            if let state = dict(
                d["engagementToolbarStateEntityPayload"]),
               let heartState = string(state["heartState"]) {
                let hearted =
                    heartState == "TOOLBAR_HEART_STATE_HEARTED"
                if let key = string(state["key"]) {
                    heartStates[key] = hearted
                }
                if let key = string(d["entityKey"]) {
                    heartStates[key] = hearted
                }
            }
        }
        var result: [CommentItem] = []
        var seen = Set<String>()
        for thread in threads {
            let commentNode = findValue(
                in: thread["comment"], key: "commentRenderer")
            guard let renderer = dict(commentNode),
                  let comment = parseCommentRenderer(renderer),
                  !seen.contains(comment.id) else { continue }
            var item = comment
            if let viewReplies = findValue(
                in: thread["replies"], key: "viewReplies"),
               let replyText = findText(
                   in: viewReplies, key: "text") {
                item.replyCountText = replyText
            }
            item.repliesToken = repliesToken(in: thread)
            applyCommentActions(to: &item, in: thread)
            seen.insert(item.id)
            result.append(item)
        }
        if !result.isEmpty {
            fillAttachmentFromPayloads(
                &result, payloads: payloads,
                surfaces: surfaces)
            return result
        }
        for renderer in singles {
            guard var comment = parseCommentRenderer(renderer),
                  !seen.contains(comment.id) else { continue }
            applyCommentActions(to: &comment, in: renderer)
            seen.insert(comment.id)
            result.append(comment)
        }
        if !result.isEmpty {
            fillAttachmentFromPayloads(
                &result, payloads: payloads,
                surfaces: surfaces)
            return result
        }
        var threadInfos: [(text: String?, token: String?,
                           isPinned: Bool)] = []
        for thread in threads {
            var replyText: String?
            if let viewReplies = findValue(
                in: thread["replies"], key: "viewReplies") {
                replyText = findText(in: viewReplies, key: "text")
            }
            let isPinned = findValue(
                in: thread["commentViewModel"],
                key: "pinnedText") != nil
            threadInfos.append((replyText,
                                repliesToken(in: thread),
                                isPinned))
        }
        for entry in payloads {
            guard let comment = parseCommentEntity(
                      entry.payload,
                      heartStates: heartStates),
                  !seen.contains(comment.id) else { continue }
            var item = comment
            applySurfaceAttachment(
                to: &item, payload: entry.payload,
                entityKey: entry.entityKey,
                surfaces: surfaces)
            let index = result.count
            if index < threads.count {
                applyCommentActions(
                    to: &item, in: threads[index])
            }
            if index < threadInfos.count {
                if let replyText = threadInfos[index].text {
                    item.replyCountText = replyText
                }
                item.repliesToken = threadInfos[index].token
                item.isPinned = threadInfos[index].isPinned
            }
            seen.insert(item.id)
            result.append(item)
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
                // WEBはcontinuationEndpoint配下、MWEBは
                // button.command配下にcontinuationCommandが
                // ある（VM実測2026-12-24）。どちらも拾う
                guard token == nil,
                      let command = dict(d["continuationCommand"])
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

    /// コメント時刻文字列から編集済み判定を取り出す。
    /// 応答では「3日前（編集済み）」のように時刻末尾へ
    /// 付く形が正（旧形式publishedTimeText・新形式
    /// publishedTimeとも）。判定できた分は時刻側から
    /// 外し、表示側で「編集済み」を別に出す（二重防止）。
    /// 知らない表記はそのまま残し、編集済みとはしない
    private static func commentPublished(
        _ raw: String?) -> (text: String?, isEdited: Bool) {
        guard let raw else { return (nil, false) }
        let markers = ["（編集済み）", "(編集済み)",
                       " (edited)", "(edited)"]
        for marker in markers where raw.hasSuffix(marker) {
            let trimmed = String(raw.dropLast(marker.count))
                .trimmingCharacters(in: .whitespaces)
            return (trimmed.isEmpty ? nil : trimmed, true)
        }
        return (raw, false)
    }

    /// 旧形式の投稿者ハート。actionButtons配下の
    /// creatorHeart.creatorHeartRendererが正で、
    /// creatorThumbnailに投稿者アイコンが入る。
    /// isHearted等のBoolがあればそれを優先し、
    /// 無ければrendererの存在自体をハート済みとみなす
    private static func creatorHeart(
        in r: JDict) -> (hearted: Bool, avatarURL: URL?) {
        guard let heart = dict(findValue(
            in: r, key: "creatorHeartRenderer"))
        else { return (false, nil) }
        let hearted = (heart["isHearted"] as? Bool)
            ?? (heart["hearted"] as? Bool) ?? true
        let avatarURL = imageURL(heart["creatorThumbnail"])
            ?? string(heart["creatorThumbnailUrl"])
                .flatMap { URL(string: $0) }
        return (hearted, avatarURL)
    }

    /// 時刻順（Android名義）応答の解析。コメント本体は
    /// frameworkUpdates.entityBatchUpdate.mutationsの
    /// commentEntityPayload、動画内時刻は
    /// timedMarkersListSyncEntityのマーカー
    /// （syncItemId=commentId、videoTimeMs）で対応付ける
    /// （OpenTubeX getTimedCommentPayloads準拠）。
    /// マーカー一覧にはコメントの無い歓迎／終了メッセージも
    /// 混ざるため、対応するpayloadがある分だけ返す。
    /// markersPresentはマーカーentity自体の有無で、
    /// 時刻付き0件の動画と形状不一致を区別する
    static func timedComments(in json: JDict)
        -> (comments: [CommentItem], markersPresent: Bool) {
        var payloads: [String: JDict] = [:]
        var payloadEntityKeys: [String: String] = [:]
        var surfaces: [JDict] = []
        var heartStates: [String: Bool] = [:]
        var markers: [(seconds: Double, id: String)] = []
        var markersPresent = false
        walk(json) { d in
            registerEmojiImageIfPresent(in: d)
            if let payload = dict(d["commentEntityPayload"]),
               let id = string(
                   dict(payload["properties"])?["commentId"]),
               payloads[id] == nil {
                payloads[id] = payload
                if let entityKey = string(d["entityKey"]) {
                    payloadEntityKeys[id] = entityKey
                }
            }
            if let surface = dict(
                d["commentSurfaceEntityPayload"]) {
                surfaces.append(surface)
            }
            if let state = dict(
                d["engagementToolbarStateEntityPayload"]),
               let heartState = string(state["heartState"]) {
                let hearted =
                    heartState == "TOOLBAR_HEART_STATE_HEARTED"
                if let key = string(state["key"]) {
                    heartStates[key] = hearted
                }
                if let key = string(d["entityKey"]) {
                    heartStates[key] = hearted
                }
            }
            if let entity = dict(
                d["timedMarkersListSyncEntity"]) {
                markersPresent = true
                let sections = array(
                    dict(entity["timedListData"])?["sections"])
                for section in sections {
                    let items = array(
                        dict(section)?["timedSyncDataList"])
                    for raw in items {
                        guard let item = dict(raw),
                              let id = string(item["syncItemId"])
                        else { continue }
                        let ms = (item["videoTimeMs"]
                            as? NSNumber)?.doubleValue
                            ?? Double(string(
                                item["videoTimeMs"]) ?? "")
                        guard let ms else { continue }
                        markers.append((ms / 1000, id))
                    }
                }
            }
        }
        var result: [CommentItem] = []
        var seen = Set<String>()
        for marker in markers.sorted(
            by: { $0.seconds < $1.seconds }) {
            guard seen.insert(marker.id).inserted,
                  let payload = payloads[marker.id],
                  var comment = parseCommentEntity(
                      payload, heartStates: heartStates)
            else { continue }
            applySurfaceAttachment(
                to: &comment, payload: payload,
                entityKey: payloadEntityKeys[marker.id],
                surfaces: surfaces)
            comment.timedSeconds = marker.seconds
            result.append(comment)
        }
        return (result, markersPresent)
    }

    /// GIF／画像添付のURLと縦横比。所在は
    /// imageAttachmentViewModel.commentImageAttachmentViewModel
    /// （実機診断2026-12-28、MWEBで3件確認。gifURLは
    /// 空だったためURLに.gifやtenor/giphyは含まれない）。
    /// 配下のキー形式は未確定なので、添付サブツリー内の
    /// http(s) URL候補（url系キー＋width/height）を
    /// 防御的に集め、表示寸法（幅約200pt）に見合う
    /// 候補を選ぶ。アバター等、添付外のURLは拾わない
    /// 添付ノード自体があるか（URLの有無は問わない）。
    /// MWEBはexternalImageId＋unsupportedTextだけの
    /// プレースホルダを返しURL・寸法が無いため、
    /// 「添付あり・URL無し」の検出に使う
    private static func hasCommentAttachment(
        in node: Any?) -> Bool {
        findValue(in: node,
                  key: "imageAttachmentViewModel") != nil
            || findValue(
                in: node,
                key: "commentImageAttachmentViewModel")
                != nil
    }

    private static func commentAttachment(
        in node: Any?) -> (url: URL, aspectRatio: Double?)? {
        guard let subtree = dict(findValue(
            in: node, key: "imageAttachmentViewModel"))
            ?? dict(findValue(
                in: node,
                key: "commentImageAttachmentViewModel"))
        else { return nil }
        func number(_ value: Any?) -> Double? {
            (value as? NSNumber)?.doubleValue
                ?? Double(string(value) ?? "")
        }
        var candidates: [(url: URL, width: Double,
                          height: Double)] = []
        var seen = Set<String>()
        var aspectRatio: Double?
        walk(subtree) { d in
            if aspectRatio == nil,
               let ratio = number(d["aspectRatio"]),
               ratio > 0.2, ratio < 5 {
                aspectRatio = ratio
            }
            for key in ["url", "imageUrl", "imageURL",
                        "uri", "src"] {
                guard let text = string(d[key]),
                      text.hasPrefix("http"),
                      seen.insert(text).inserted,
                      let url = URL(string: text)
                else { continue }
                candidates.append((
                    url,
                    number(d["width"]) ?? 0,
                    number(d["height"]) ?? 0))
            }
        }
        guard !candidates.isEmpty else { return nil }
        // 幅200pt表示×Retinaで足りる最小候補を優先し、
        // 無ければ最大候補。寸法不明（0）は最後の手段
        let sized = candidates.filter { $0.width > 0 }
        let chosen = sized
            .filter { $0.width >= 400 }
            .min { $0.width < $1.width }
            ?? sized.max { $0.width < $1.width }
            ?? candidates[0]
        if aspectRatio == nil, chosen.width > 0,
           chosen.height > 0 {
            aspectRatio = chosen.width / chosen.height
        }
        return (chosen.url, aspectRatio)
    }

    /// WEB／Android新形式では添付がコメント本体ではなく
    /// commentSurfaceEntityPayload側に入る形があり得る
    /// ため、キー・コメントIDの一致で対応付ける。
    /// 一致が取れない場合は付けない（別コメントのGIFを
    /// 誤って出すより出さない方がよい）
    private static func applySurfaceAttachment(
        to item: inout CommentItem, payload: JDict?,
        entityKey: String?, surfaces: [JDict]) {
        guard item.attachmentURL == nil,
              !surfaces.isEmpty else { return }
        var keys: Set<String> = [item.id]
        if let entityKey { keys.insert(entityKey) }
        if let payload {
            if let key = string(payload["key"]) {
                keys.insert(key)
            }
            // properties内のキー系文字列（toolbarStateKey等）。
            // 本文等の文章を誤ってキーにしないよう
            // 空白なし・8文字以上だけを候補にする
            if let properties = dict(payload["properties"]) {
                for value in properties.values {
                    if let text = value as? String,
                       text.count >= 8,
                       !text.contains(" ") {
                        keys.insert(text)
                    }
                }
            }
        }
        for surface in surfaces {
            // URL無しプレースホルダでも対応付けだけは
            // 確認し、印を付けてWEB取り直しの対象にする
            let attachment =
                commentAttachment(in: surface)
            guard attachment != nil
                    || hasCommentAttachment(in: surface)
            else { continue }
            var surfaceKeys = Set<String>()
            func collect(_ node: Any?) {
                if let d = dict(node) {
                    for (key, value) in d
                    where key != "imageAttachmentViewModel" {
                        collect(value)
                    }
                } else if let a = node as? [Any] {
                    for value in a { collect(value) }
                } else if let text = node as? String,
                          text.count >= 8,
                          !text.contains(" ") {
                    surfaceKeys.insert(text)
                }
            }
            collect(surface)
            if !keys.isDisjoint(with: surfaceKeys) {
                if let attachment {
                    item.attachmentURL = attachment.url
                    item.attachmentAspectRatio =
                        attachment.aspectRatio
                    item.hasAttachmentWithoutURL = false
                } else {
                    item.hasAttachmentWithoutURL = true
                }
                return
            }
        }
    }

    /// 旧形式（commentRenderer）で取れたコメントに
    /// URL無し添付がある場合、新形式payload／surface側に
    /// URLが入っていないかコメントID一致で補う。
    /// WEB応答が両形式を併せ持つ形への備え
    private static func fillAttachmentFromPayloads(
        _ items: inout [CommentItem],
        payloads: [(payload: JDict, entityKey: String?)],
        surfaces: [JDict]) {
        guard items.contains(
            where: \.hasAttachmentWithoutURL),
              !payloads.isEmpty || !surfaces.isEmpty
        else { return }
        for index in items.indices
        where items[index].hasAttachmentWithoutURL {
            let entry = payloads.first {
                let properties = dict($0.payload["properties"])
                return string(properties?["commentId"])
                    == items[index].id
            }
            if let entry,
               let attachment = commentAttachment(
                   in: entry.payload) {
                items[index].attachmentURL =
                    attachment.url
                items[index].attachmentAspectRatio =
                    attachment.aspectRatio
                items[index].hasAttachmentWithoutURL =
                    false
                continue
            }
            applySurfaceAttachment(
                to: &items[index],
                payload: entry?.payload,
                entityKey: entry?.entityKey,
                surfaces: surfaces)
        }
    }

    /// 自分のコメントの編集params／削除actionを
    /// アクションメニューから拾う。ラベルで
    /// 編集・削除を判別し、他人の通報等は拾わない
    private static func applyCommentActions(
        to item: inout CommentItem, in node: Any?) {
        guard let node else { return }
        walk(node) { d in
            if item.editParams == nil {
                for key in ["updateCommentParams",
                            "editCommentParams"] {
                    if let value = string(d[key]),
                       !value.isEmpty {
                        item.editParams = value
                        item.editParamsKey = key
                    }
                }
            }
            let label = text(d["text"]) ?? ""
            let isDelete = label == "削除"
                || label.lowercased() == "delete"
            let isEdit = label == "編集"
                || label.lowercased() == "edit"
            guard isDelete || isEdit else { return }
            if isDelete, item.deleteAction == nil,
               let endpoint = dict(findValue(
                   in: d,
                   key: "performCommentActionEndpoint")),
               let action = string(endpoint["action"]),
               !action.isEmpty {
                item.deleteAction = action
            }
            if isEdit, item.editParams == nil {
                for key in ["updateCommentParams",
                            "editCommentParams"] {
                    if let value = findText(in: d, key: key),
                       !value.isEmpty {
                        item.editParams = value
                        item.editParamsKey = key
                    }
                }
            }
        }
    }

    private static func parseCommentRenderer(_ r: JDict) -> CommentItem? {
        guard let id = string(r["commentId"]), !id.isEmpty else { return nil }
        let segments = emojiSegments(
            r["contentText"], source: "コメント")
        let published = commentPublished(
            text(r["publishedTimeText"]))
        let heart = creatorHeart(in: r)
        let attachment = commentAttachment(in: r)
        return CommentItem(
            id: id,
            authorName: text(r["authorText"]) ?? "",
            authorAvatarURL: imageURL(r["authorThumbnail"], maxWidth: 176),
            // 平文は絵文字をショートカット表記に
            // （翻訳・弾幕で豆腐にしない）
            text: segments.isEmpty
                ? sanitizedText(text(r["contentText"]) ?? "")
                : segments.map(\.text).joined(),
            segments: segments,
            likeCountText: text(r["voteCount"]),
            publishedText: published.text,
            // MWEB形式は件数が数値で入る（viewRepliesの
            // 件数テキストはMWEB応答に無い。VM実測2026-12-24）
            replyCount: (r["replyCount"] as? NSNumber)?.intValue
                ?? Int(string(r["replyCount"]) ?? "") ?? 0,
            replyParams: findText(in: r, key: "createReplyParams"),
            // 投稿主判定。authorCommentBadgeRendererは
            // MWEB／WEB実測では返らず、このBoolが正
            isCreator: (r["authorIsChannelOwner"] as? Bool ?? false)
                || findValue(in: r,
                             key: "authorCommentBadgeRenderer") != nil,
            isPinned: findValue(in: r,
                                key: "pinnedCommentBadge") != nil,
            isEdited: published.isEdited,
            isCreatorHearted: heart.hearted,
            creatorHeartAvatarURL: heart.avatarURL,
            attachmentURL: attachment?.url,
            attachmentAspectRatio: attachment?.aspectRatio,
            hasAttachmentWithoutURL: attachment == nil
                && hasCommentAttachment(in: r)
        )
    }

    private static func parseCommentEntity(
        _ payload: JDict,
        heartStates: [String: Bool] = [:]) -> CommentItem? {
        let properties = dict(payload["properties"])
        guard let id = string(properties?["commentId"]), !id.isEmpty else { return nil }
        let author = dict(payload["author"])
        let toolbar = dict(payload["toolbar"])
        let avatarText = string(author?["avatarThumbnailUrl"])
        // contentがruns形式なら絵文字断片も取る。
        // 平文形式（:shortcut:入り文字列）はそのまま
        let segments = emojiSegments(
            properties?["content"], source: "コメント")
        let published = commentPublished(
            string(properties?["publishedTime"]))
        // ハート判定はtoolbarStateKeyで引いた別entityの
        // heartStateが正。payload内に直接入る形にも
        // 防御的に備える（heartActiveTooltipの存在だけでは
        // ハート済みとしない）
        let toolbarStateKey = string(
            properties?["toolbarStateKey"])
        let stateHearted: Bool? = toolbarStateKey
            .flatMap { heartStates[$0] }
        let toolbarHearted: Bool =
            string(toolbar?["heartState"])
                == "TOOLBAR_HEART_STATE_HEARTED"
            || string(properties?["heartState"])
                == "TOOLBAR_HEART_STATE_HEARTED"
            || (toolbar?["isHearted"] as? Bool ?? false)
            || (toolbar?["hearted"] as? Bool ?? false)
        let hearted: Bool = stateHearted ?? toolbarHearted
        let heartAvatarURL = string(
            toolbar?["creatorThumbnailUrl"])
            .flatMap { URL(string: $0) }
            ?? imageURL(toolbar?["creatorThumbnail"])
        let attachment = commentAttachment(in: payload)
        return CommentItem(
            id: id,
            authorName: string(author?["displayName"]) ?? "",
            authorAvatarURL: avatarText.flatMap { URL(string: $0) },
            text: segments.isEmpty
                ? sanitizedText(text(properties?["content"]) ?? "")
                : segments.map(\.text).joined(),
            segments: segments,
            likeCountText: string(toolbar?["likeCountNotliked"]),
            publishedText: published.text,
            replyCount: 0,
            replyCountText: string(toolbar?["replyCount"]),
            isCreator: author?["isCreator"] as? Bool ?? false,
            isEdited: published.isEdited,
            isCreatorHearted: hearted,
            creatorHeartAvatarURL: heartAvatarURL,
            attachmentURL: attachment?.url,
            attachmentAspectRatio: attachment?.aspectRatio,
            hasAttachmentWithoutURL: attachment == nil
                && hasCommentAttachment(in: payload)
        )
    }

    // MARK: チャンネルページ

    static func channelPage(in json: JDict, channelID: String) -> ChannelPage {
        // 項目ごとの全体走査を1回に集約
        let found = findFirstValues(in: json, keys: [
            "channelMetadataRenderer",
            "c4TabbedHeaderRenderer",
            "pageHeaderRenderer",
            "subscribeButtonRenderer",
            "subscribeState",
        ])
        let metadata = dict(found["channelMetadataRenderer"])
        var channel = ChannelItem(
            id: string(metadata?["externalId"]) ?? channelID,
            title: string(metadata?["title"]) ?? "",
            descriptionText: string(metadata?["description"]) ?? "",
            avatarURL: imageURL(metadata?["avatar"], maxWidth: 352),
            bannerURL: nil
        )
        if let vanity = string(metadata?["vanityChannelUrl"]),
           let handle = vanity.split(separator: "/").last {
            channel.customURL = String(handle)
        }

        // 旧ヘッダー
        if let header = dict(found["c4TabbedHeaderRenderer"]) {
            if channel.title.isEmpty { channel.title = text(header["title"]) ?? "" }
            channel.avatarURL = imageURL(header["avatar"], maxWidth: 352) ?? channel.avatarURL
            channel.bannerURL = imageURL(header["banner"]) ?? imageURL(header["tvBanner"])
            channel.subscriberText = text(header["subscriberCountText"])
            channel.videoCountText = text(header["videosCountText"])
            if channel.customURL == nil {
                channel.customURL = text(header["channelHandleText"])
                    ?? text(header["handleText"])
            }
        }

        // 新ヘッダー（pageHeaderRenderer）
        if let header = dict(found["pageHeaderRenderer"]) {
            if channel.title.isEmpty {
                channel.title = string(header["pageTitle"]) ?? channel.title
            }
            let viewModel = dict(dict(header["content"])?["pageHeaderViewModel"])
            if let bannerNode = findValue(in: viewModel?["banner"], key: "image") {
                channel.bannerURL = imageURL(bannerNode) ?? channel.bannerURL
            }
            if let avatarNode = findValue(in: viewModel?["image"], key: "image") {
                channel.avatarURL = imageURL(avatarNode, maxWidth: 352) ?? channel.avatarURL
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
                           isSubscribed: subscribedState(found: found))
    }

    /// チャンネルホームの棚をセクション単位で拾う。
    /// shelfRenderer／itemSectionRenderer／richShelfRenderer
    /// のうち、タイトルと中身（動画・ショート・チャンネル・
    /// 再生リスト）が取れたものだけを、外側の棚優先で集める。
    /// 形状が合わなければ空配列で、呼び出し側は従来の
    /// 動画一覧表示へ落とす
    static func channelHomeSections(in json: JDict,
                                    channel: ChannelItem?)
        -> [ChannelHomeSection] {
        var sections: [ChannelHomeSection] = []
        var seenKeys = Set<String>()

        func shelfTitle(_ shelf: JDict) -> String? {
            if let title = text(shelf["title"]) {
                return title
            }
            if let header = dict(shelf["header"]) {
                if let title = text(header["title"]) {
                    return title
                }
                if let renderer = dict(
                    header["shelfHeaderRenderer"]
                        ?? header["itemSectionHeaderRenderer"]) {
                    return text(renderer["title"])
                }
            }
            return nil
        }

        func collect(node: Any?) {
            if let d = dict(node) {
                for key in ["shelfRenderer",
                            "richShelfRenderer",
                            "itemSectionRenderer"] {
                    guard let shelf = dict(d[key]),
                          let title = shelfTitle(shelf),
                          !title.isEmpty else { continue }
                    let contents: JDict = ["contents": shelf]
                    // 棚ごとに4回全体走査しないよう、まず
                    // 1回走査で入っている種別だけ確認し、
                    // 無い種別の解析は省く
                    var hasShorts = false
                    var hasChannels = false
                    var hasPlaylists = false
                    walkUntil(contents) { d in
                        if d["reelItemRenderer"] != nil
                            || d["shortsLockupViewModel"] != nil {
                            hasShorts = true
                        }
                        if d["channelRenderer"] != nil
                            || d["gridChannelRenderer"] != nil
                            || d["tileRenderer"] != nil {
                            hasChannels = true
                        }
                        if d["playlistRenderer"] != nil
                            || d["gridPlaylistRenderer"] != nil
                            || d["compactPlaylistRenderer"] != nil
                            || d["lockupViewModel"] != nil
                            || d["tileRenderer"] != nil {
                            hasPlaylists = true
                        }
                        return hasShorts && hasChannels
                            && hasPlaylists
                    }
                    let shelfShorts = hasShorts
                        ? shorts(in: contents) : []
                    let shortIDs = Set(shelfShorts.map(\.id))
                    var shelfVideos = feedVideos(in: contents).videos
                        .filter { !shortIDs.contains($0.id) }
                    for index in shelfVideos.indices {
                        if shelfVideos[index].channelID.isEmpty {
                            shelfVideos[index].channelID =
                                channel?.id ?? ""
                        }
                        if shelfVideos[index].channelTitle.isEmpty {
                            shelfVideos[index].channelTitle =
                                channel?.title ?? ""
                        }
                    }
                    let shelfChannels = hasChannels
                        ? channels(in: contents,
                                   includeUnsubscribed: true)
                            .filter { $0.id != channel?.id }
                        : []
                    let shelfPlaylists = hasPlaylists
                        ? playlists(in: contents) : []
                    var section = ChannelHomeSection(
                        id: title, title: title)
                    section.videos = shelfVideos
                    section.shorts = shelfShorts
                    section.channels = shelfChannels
                    section.playlists = shelfPlaylists
                    guard !section.isEmpty else { continue }
                    let firstID = section.videos.first?.id
                        ?? section.shorts.first?.id
                        ?? section.channels.first?.id
                        ?? section.playlists.first?.id
                        ?? ""
                    let dedupeKey = title + "|" + firstID
                    guard seenKeys.insert(dedupeKey).inserted
                    else { continue }
                    section.id = dedupeKey
                    sections.append(section)
                    // 外側の棚を採用したら内側は辿らない
                    return
                }
                for value in d.values {
                    collect(node: value)
                }
            } else if let a = node as? [Any] {
                for value in a {
                    collect(node: value)
                }
            }
        }
        collect(node: json)
        return sections
    }
}

// MARK: - 追加エンドポイント（候補・ショート・操作・アカウント）

extension InnerTubeData {

    // MARK: 検索候補

    /// suggestqueries から検索候補を取る。失敗時は空配列。
    /// 成功分は5分キャッシュし、タイムアウトは5秒
    /// （入力途中の候補は古くなると無意味なため長く待たない）
    func suggestions(query: String) async -> [String] {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return [] }
        if let cached = Self.cachedSuggestions(trimmed) {
            return cached
        }
        // .urlQueryAllowedは & = + ? 等を通すため、クエリに
        // それらが入るとqが途中で切れたり別パラメータに
        // 化けたりしていた（例: "a&b" は q=a になる）。
        // 非予約文字（英数字と -._~）だけを通し、他は全て
        // パーセントエンコードする。CharacterSet.alphanumericsは
        // 日本語も通してしまうため使わない
        let unreserved = CharacterSet(charactersIn:
            "ABCDEFGHIJKLMNOPQRSTUVWXYZ"
                + "abcdefghijklmnopqrstuvwxyz"
                + "0123456789-._~")
        guard let encoded = trimmed.addingPercentEncoding(
                withAllowedCharacters: unreserved),
              let url = URL(string: "https://suggestqueries-clients6.youtube.com/complete/search?client=youtube&ds=yt&hl=ja&q=\(encoded)")
        else { return [] }
        var request = AppNetwork.request(url: url)
        request.timeoutInterval = 5
        request.setValue(
            InnerTubeTransport.Profile.webData.userAgent,
            forHTTPHeaderField: AppNetwork.userAgentHeader)
        request.setValue("gzip, deflate, br",
                         forHTTPHeaderField: "Accept-Encoding")
        guard let (data, response) = try? await AppNetwork.data(
                  for: request, maxBytes: 1024 * 1024),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let text = String(data: data, encoding: .utf8)
        else { return [] }
        let values = ITParse.suggestions(from: text)
        if !values.isEmpty {
            Self.storeSuggestions(trimmed, values: values)
        }
        return values
    }

    private static func cachedSuggestions(
        _ query: String) -> [String]? {
        suggestionsCacheLock.lock()
        defer { suggestionsCacheLock.unlock() }
        guard let entry = suggestionsCache[query] else {
            return nil
        }
        guard entry.expires > Date() else {
            suggestionsCache[query] = nil
            suggestionsCacheOrder.removeAll { $0 == query }
            return nil
        }
        suggestionsCacheOrder.removeAll { $0 == query }
        suggestionsCacheOrder.append(query)
        return entry.values
    }

    private static func storeSuggestions(
        _ query: String, values: [String]) {
        suggestionsCacheLock.lock()
        defer { suggestionsCacheLock.unlock() }
        suggestionsCacheOrder.removeAll { $0 == query }
        suggestionsCacheOrder.append(query)
        suggestionsCache[query] = (
            expires: Date().addingTimeInterval(300),
            values: values)
        while suggestionsCacheOrder.count > 64 {
            suggestionsCache[
                suggestionsCacheOrder.removeFirst()] = nil
        }
    }

    // MARK: ショート

    /// ショートフィード。FEshorts → ホームのショート棚 → 検索フィルタの順に試す。
    func shorts(continuation: String? = nil,
                allowHome: Bool = true) async throws -> FeedPage {
        if Task.isCancelled { throw CancellationError() }
        // 実測(2026-12-14 VM): FEshortsは400、ゲストFEwhat_to_watchはショート0件。
        // 空振り2段（約1秒）を省き、最初からショート絞り込み検索へ。
        // 同じクエリ固定だと再起動のたび同じ並びが流れるため、
        // クエリを毎回変え、応答キャッシュも使わない。
        // ログイン中は個人向けホームのショート棚を優先する
        // （検索だけだと同じチャンネルに偏るため）。
        // 続きはhome:接頭辞で区別し、尽きたら検索へ落とす
        if continuation == nil, allowHome, Settings.isLoggedIn,
           let homeJSON = try? await post(
               "browse", body: ["browseId": "FEwhat_to_watch"],
               authenticated: true, lightweight: true,
               cacheTTL: 0, diagName: "shorts:home") {
            let homeShorts = ITParse.shorts(in: homeJSON)
            if homeShorts.count >= 5 {
                return FeedPage(
                    videos: homeShorts,
                    continuation: ITParse.feedContinuation(in: homeJSON)
                        .map { "home:" + $0 })
            }
        }
        // try?でキャンセルを握り潰して検索代替へ落とさない
        if Task.isCancelled { throw CancellationError() }
        if let continuation, continuation.hasPrefix("home:") {
            let token = String(continuation.dropFirst(5))
            if let homeJSON = try? await post(
                "browse", body: ["continuation": token],
                authenticated: true, lightweight: true,
                cacheTTL: 0, diagName: "shorts:home:cont") {
                let homeShorts = ITParse.shorts(in: homeJSON)
                if !homeShorts.isEmpty {
                    return FeedPage(
                        videos: homeShorts,
                        continuation: ITParse.feedContinuation(
                            in: homeJSON).map { "home:" + $0 })
                }
            }
            // ホームが尽きたら検索の初回へ
            return try await shorts(allowHome: false)
        }
        let json: [String: Any]
        if let continuation {
            json = try await post("browse", body: ["continuation": continuation],
                                  lightweight: true, cacheTTL: 0,
                                  diagName: "shorts:cont")
        } else {
            let queries = ["ショート", "人気ショート", "おすすめショート",
                           "面白いショート", "話題のショート", "バズりショート",
                           "shorts", "おすすめ動画 ショート"]
            let query = queries.randomElement() ?? "ショート"
            json = try await post("search",
                                  body: ["query": query, "params": "EgIYAQ=="],
                                  lightweight: true, cacheTTL: 0,
                                  diagName: "shorts")
        }
        let videos = ITParse.shorts(in: json)
        if videos.isEmpty {
            Self.recordDataZero(label: "shorts", json: json)
        }
        return FeedPage(videos: videos,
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
        return ITParse.shortsMeta(in: json)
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
                                  body: ["continuation": continuation],
                                  diagName: "shortsAudio:cont")
        let videos = ITParse.shorts(in: json)
        if videos.isEmpty {
            Self.recordDataZero(label: "shortsAudio:cont",
                                json: json)
        }
        return FeedPage(videos: videos,
                        continuation: ITParse.feedContinuation(in: json))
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
        let isLinked = LinkedPlaylists.contains(bareID)
        let kind = ["WL", "LL", "LM"].contains(bareID)
            ? bareID : (isLinked ? "linked" : "playlist")
        let diagName = "playlist:\(kind)"
            + (continuation != nil ? ":cont" : "")
        if isLinked {
            // リンクから追加した分は限定公開前提で、まず
            // ゲストWEBで開く。空・失敗でOAuthログイン中なら
            // TVHTML5＋OAuthでも試す（非公開の共同制作者分は
            // TVで返るか未確認）。
            // continuationも同じ順で試す（トークンの発行元
            // 文脈と合わない場合は空・失敗になり、次へ進む）
            var guestPage: FeedPage?
            let skipGuest = Settings.isLoggedIn
                && !forceRefresh
                && Self.emptyFallbackSuppressed(
                    "playlistRoute:\(bareID)")
            if !skipGuest {
            do {
                let json = try await post(
                    "browse", body: body, authenticated: false,
                    forceRefresh: forceRefresh,
                    diagName: diagName,
                    cacheScope: "playlist:\(bareID)")
                let parsed = ITParse.playlistVideos(in: json)
                if !parsed.videos.isEmpty {
                    Self.recordEmptyFallback(
                        "playlistRoute:\(bareID)",
                        bothEmpty: false)
                    return FeedPage(
                        videos: parsed.videos,
                        continuation: parsed.continuation)
                }
                guestPage = FeedPage(
                    videos: parsed.videos,
                    continuation: parsed.continuation)
            } catch {
                if error is CancellationError { throw error }
                if !Settings.isLoggedIn { throw error }
            }
            }
            if Task.isCancelled { throw CancellationError() }
            if Settings.isLoggedIn {
                let json = try await post(
                    "browse", body: body, authenticated: true,
                    forceRefresh: forceRefresh,
                    diagName: diagName,
                    cacheScope: "playlist:\(bareID)")
                let parsed = ITParse.playlistVideos(in: json)
                if !skipGuest {
                    Self.recordEmptyFallback(
                        "playlistRoute:\(bareID)",
                        bothEmpty: true,
                        suppressFor: 6 * 3600)
                }
                if parsed.videos.isEmpty {
                    Self.recordDataZero(
                        label: "playlist:\(kind)", json: json,
                        detail: "linked=true route=guest→TV"
                            + " continuation有無="
                            + "\(parsed.continuation != nil)")
                }
                return FeedPage(videos: parsed.videos,
                                continuation: parsed.continuation)
            }
            return guestPage
                ?? FeedPage(videos: [], continuation: nil)
        }
        let needsAuth = ["WL", "LL", "LM"].contains(bareID)
            || (Settings.isLoggedIn && bareID.hasPrefix("PL"))
        let json = try await post(
            "browse", body: body, authenticated: needsAuth,
            forceRefresh: forceRefresh,
            diagName: diagName,
            cacheScope: "playlist:\(bareID)")
        let parsed = ITParse.playlistVideos(in: json)
        if parsed.videos.isEmpty {
            Self.recordDataZero(
                label: "playlist:\(kind)", json: json,
                detail: "needsAuth=\(needsAuth)"
                    + " linked=\(isLinked)"
                    + " continuation有無="
                    + "\(parsed.continuation != nil)")
        }
        return FeedPage(videos: parsed.videos,
                        continuation: parsed.continuation)
    }

    /// リンクから追加する時のタイトル・サムネイル・件数。
    /// 限定公開はゲストWEBで取れる。取れずOAuthログイン中
    /// ならTV認証でも試す。
    /// タイトルが取れなければ nil
    /// （呼び出し側は追加せず失敗表示にする）
    func playlistMetadata(id: String) async -> PlaylistItem? {
        let bareID = id.hasPrefix("VL")
            ? String(id.dropFirst(2)) : id
        // ログイン中はTVを先に試す。ゲスト応答だと
        // 公開範囲が取れず、現在値チェックが出ない
        var fallback: PlaylistItem?
        for authenticated in [true, false]
        where !authenticated || Settings.isLoggedIn {
            if Task.isCancelled { return fallback }
            guard let json = try? await post(
                "browse", body: ["browseId": "VL" + bareID],
                authenticated: authenticated)
            else { continue }
            if let item = ITParse.playlistHeader(
                in: json, id: bareID),
               !item.title.isEmpty {
                if item.privacy != nil {
                    return item
                }
                fallback = fallback ?? item
            }
        }
        return fallback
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
        let json = try await channelBrowse(
            body: body, forceRefresh: forceRefresh,
            diagName: "channelTab:\(tab.rawValue)")
        var page = ITParse.channelPage(in: json, channelID: id)
        if tab == .home {
            page.sections = ITParse.channelHomeSections(
                in: json, channel: page.channel)
        }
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
        if page.videos.isEmpty, page.playlists.isEmpty {
            Self.recordDataZero(
                label: "channelTab:\(tab.rawValue)",
                json: json,
                detail: "channel有無=\(page.channel != nil)"
                    + " cont=\(continuation != nil)")
        }
        page.isSubscribed = nil
        return page
    }

    // MARK: 書き込み操作（要デバイスコードログイン）
    // 全書き込みはTVHTML5＋OAuth固定。
    // 未ログインでは実行しない（performPost中央ガードでも
    // 同じ判定をする）。TVで実際に通るかは実機検証待ち。

    /// HTTP 200でもSTATUS_FAILEDで拒否される形を失敗にする
    private static func writeSucceeded(_ json: [String: Any]) -> Bool {
        var failed = false
        ITParse.walkUntil(json) { dict in
            failed = (dict["status"] as? String)
                == "STATUS_FAILED"
            return failed
        }
        return !failed
    }

    /// 書き込み後、関係する応答キャッシュだけ無効化する。
    /// 以前は全破棄（無関係な画面まで再取得）か破棄なし
    /// （最大120〜600秒変更前が残る）が混在していた。
    /// キーは scope|endpoint|認証|軽量|MWEB認証|bodyJSON の形で、
    /// browseIdはbody内のJSON文字列で照合する。
    /// continuation取得のキーはトークンのみで対象を特定
    /// できないため残る（続きページは初回ページ再取得後の
    /// 新トークンで辿るため実害は小さい）
    private static func invalidateBrowse(_ browseIDs: [String]) {
        ResponseCache.shared.invalidate { key in
            browseIDs.contains {
                key.contains("\"browseId\":\"\($0)\"")
            }
        }
    }

    private static let cacheGenerationLock = NSLock()
    private static var cacheGenerations: [String: Int] = [:]

    private static func cacheGeneration(_ scope: String) -> Int {
        cacheGenerationLock.lock(); defer { cacheGenerationLock.unlock() }
        return cacheGenerations[scope] ?? 0
    }

    private static func bumpCacheGeneration(_ scope: String) {
        cacheGenerationLock.lock()
        cacheGenerations[scope] =
            (cacheGenerations[scope] ?? 0) + 1
        let overflow = cacheGenerations.count > 256
        if overflow {
            cacheGenerations = [scope: cacheGenerations[scope] ?? 1]
        }
        cacheGenerationLock.unlock()
        if overflow {
            ResponseCache.shared.invalidate {
                $0.contains("|gen:")
            }
        }
    }

    private static func invalidateEndpoint(_ endpoint: String) {
        ResponseCache.shared.invalidate { key in
            let parts = key.split(separator: "|", maxSplits: 5)
            return parts.count > 2
                && parts[2] == Substring(endpoint)
        }
    }

    /// いいね/低評価/取り消し。成功したら true。
    func rate(videoID: String, action: RateAction) async -> Bool {
        let actionName: String
        switch action {
        case .like: actionName = "like"
        case .dislike: actionName = "dislike"
        case .remove: actionName = "removeLike"
        }
        guard OAuth.isLoggedIn || CookieAuth.isLoggedIn else {
            Self.recordWriteGuard(
                action: actionName,
                reason: "デバイスコード未ログイン")
            return false
        }
        let endpoint: String
        switch action {
        case .like: endpoint = "like/like"
        case .dislike: endpoint = "like/dislike"
        case .remove: endpoint = "like/removelike"
        }
        guard let json = try? await post(
            endpoint, body: ["target": ["videoId": videoID]],
            authenticated: true,
            diagName: actionName) else { return false }
        if !Self.writeSucceeded(json) { return false }
        // いいね一覧（動画／Music）とguideの件数だけ無効化。
        // Music「いいねした曲」全件キャッシュ（120秒）も
        // ここで消えるため、ハート直後の再訪で反映される
        Self.invalidateBrowse(
            ["VLLL", "VLLM", MusicCacheStore.likedBrowseID,
             "FEhistory", "FEwhat_to_watch"])
        Self.invalidateEndpoint("guide")
        Self.invalidateEndpoint("next")
        Self.bumpCacheGeneration("liked")
        Self.bumpCacheGeneration("playlist:LL")
        MusicAPI.invalidateDetailCache()
        return true
    }

    enum RateAction { case like, dislike, remove }

    /// チャンネル登録/解除。成功したら true。
    func setSubscribed(channelID: String, subscribed: Bool) async -> Bool {
        let actionName = subscribed ? "subscribe" : "unsubscribe"
        guard OAuth.isLoggedIn || CookieAuth.isLoggedIn else {
            Self.recordWriteGuard(
                action: actionName,
                reason: "デバイスコード未ログイン")
            return false
        }
        guard !channelID.isEmpty else {
            Self.recordWriteGuard(action: actionName,
                                  reason: "チャンネルID空")
            return false
        }
        let endpoint = subscribed ? "subscription/subscribe" : "subscription/unsubscribe"
        guard let json = try? await post(
            endpoint, body: ["channelIds": [channelID]],
            authenticated: true, diagName: actionName)
        else { return false }
        let ok = Self.writeSucceeded(json)
        if ok {
            // 登録一覧・登録フィード・当該チャンネル・guide
            // だけ無効化し、照合用ID集合も即時更新する
            Self.invalidateBrowse(
                ["FEchannels", "FEsubscriptions", channelID,
                 "FEwhat_to_watch"])
            Self.invalidateEndpoint("guide")
            Self.invalidateEndpoint("next")
            Self.bumpCacheGeneration("subscriptions")
            Self.updateSubscribedIDs(
                channelID: channelID, subscribed: subscribed)
        }
        return ok
    }

    /// 登録状態の照合（登録チャンネル一覧に含まれるかで判定する）。
    /// ページ応答の登録状態は取得経路や応答形状に
    /// よって登録済みでも false になることがあるため、チャンネル
    /// ページ・動画ページの表示を一覧で補正する。タイトルが取れず
    /// 一覧表示から除かれる項目もIDだけで照合する。取得失敗時は nil
    /// 登録チャンネルID集合の保持（照合用）。応答キャッシュ
    /// （120秒）がLRUで追い出されても、動画／チャンネルを
    /// 開くたびFEchannels全件を取り直さないためのもの。
    /// 鮮度は応答キャッシュと同じ120秒で、登録／解除の
    /// 書き込み成功時は即時更新する。アカウント切替は
    /// loginScopeで分ける
    private static let subscribedIDsLock = NSLock()
    private static var subscribedIDsCache:
        (scope: String, expires: Date, ids: Set<String>)?

    private static func cachedSubscribedIDs() -> Set<String>? {
        subscribedIDsLock.lock(); defer { subscribedIDsLock.unlock() }
        guard let cache = subscribedIDsCache,
              cache.scope == Auth.loginScope,
              cache.expires > Date() else { return nil }
        return cache.ids
    }

    private static func storeSubscribedIDs(_ ids: Set<String>) {
        subscribedIDsLock.lock(); defer { subscribedIDsLock.unlock() }
        subscribedIDsCache = (Auth.loginScope,
                              Date().addingTimeInterval(120), ids)
    }

    private static func updateSubscribedIDs(
        channelID: String, subscribed: Bool) {
        subscribedIDsLock.lock(); defer { subscribedIDsLock.unlock() }
        guard var cache = subscribedIDsCache,
              cache.scope == Auth.loginScope else { return }
        if subscribed {
            cache.ids.insert(channelID)
        } else {
            cache.ids.remove(channelID)
        }
        subscribedIDsCache = cache
    }

    func subscriptionState(channelID: String) async -> Bool? {
        guard OAuth.isLoggedIn || CookieAuth.isLoggedIn, !channelID.isEmpty else { return nil }
        if let ids = Self.cachedSubscribedIDs() {
            return ids.contains(channelID)
        }
        guard let channels = try? await subscribedChannels(
            includeTitleless: true) else { return nil }
        let ids = Set(channels.map(\.id))
        Self.storeSubscribedIDs(ids)
        return ids.contains(channelID)
    }

    /// プレイリスト編集（edit_playlist）共通経路。
    /// TVHTML5＋OAuth固定。
    /// TVで実際に通るかは実機未確認。共同制作者
    /// プレイリストの編集も含め、拒否（HTTP 200＋
    /// STATUS_FAILED）も失敗として返す
    private func editPlaylist(body: [String: Any],
                              action: String = "editPlaylist")
        async -> Bool {
        guard OAuth.isLoggedIn || CookieAuth.isLoggedIn else {
            Self.recordWriteGuard(
                action: action,
                reason: "デバイスコード未ログイン")
            return false
        }
        guard let json = try? await post(
            "browse/edit_playlist", body: body,
            authenticated: true,
            diagName: action) else {
            return false
        }
        if !Self.writeSucceeded(json) { return false }
        // 当該プレイリスト詳細（続きページ含む）と一覧だけ
        // 無効化する
        let playlistID = body["playlistId"] as? String ?? ""
        let bareID = playlistID.hasPrefix("VL")
            ? String(playlistID.dropFirst(2)) : playlistID
        Self.invalidateBrowse(
            ["FElibrary", "FEplaylist_aggregation",
             "VL" + bareID])
        Self.invalidateEndpoint("guide")
        Self.bumpCacheGeneration("playlist:\(bareID)")
        Self.bumpCacheGeneration("myPlaylists")
        MusicAPI.invalidateDetailCache()
        return true
    }

    /// 「後で見る」に追加（ベストエフォート）。成功したら true。
    func saveToWatchLater(videoID: String) async -> Bool {
        guard OAuth.isLoggedIn || CookieAuth.isLoggedIn else {
            Self.recordWriteGuard(
                action: "saveToWatchLater",
                reason: "デバイスコード未ログイン")
            return false
        }
        let body: [String: Any] = [
            "playlistId": "WL",
            "actions": [["action": "ACTION_ADD_VIDEO", "addedVideoId": videoID]],
        ]
        return await editPlaylist(body: body,
                                  action: "saveToWatchLater")
    }

    // MARK: アカウント

    /// ログイン中アカウントの名前/ハンドル/アバター（取れた場合）
    /// チャンネルアバターだけ取得（登録チャンネルの上部行用）
    /// 動画IDからチャンネルIDとチャンネル名を解決（ショート等、項目に
    /// チャンネル情報が無い形式用）。oEmbedのauthor_name/author_urlを使う。
    func channelInfo(forVideo videoID: String)
        async -> (channelID: String, channelTitle: String)? {
        await channelInfoDetailed(forVideo: videoID).info
    }

    /// 失敗段階も返す版（診断ログ用）。oEmbedは埋め込み
    /// 無効・非公開・削除済み動画で返らないため、段階が
    /// 分からないと単発失敗の切り分けができない
    func channelInfoDetailed(forVideo videoID: String)
        async -> (info: (channelID: String, channelTitle: String)?,
                  failure: String?) {
        let oembed = "https://www.youtube.com/oembed?url="
            + "https%3A%2F%2Fwww.youtube.com%2Fwatch%3Fv%3D\(videoID)&format=json"
        guard let url = URL(string: oembed) else {
            return (nil, "oEmbed URL不正")
        }
        var oembedRequest = AppNetwork.request(url: url)
        oembedRequest.timeoutInterval =
            InnerTubeTransport.defaultTimeout
        oembedRequest.setValue(
            "gzip, deflate, br",
            forHTTPHeaderField: "Accept-Encoding")
        guard let (data, response) = try? await AppNetwork.data(
            for: oembedRequest, maxBytes: 256 * 1024) else {
            return (nil, "oEmbed通信失敗")
        }
        if let http = response as? HTTPURLResponse,
           http.statusCode != 200 {
            return (nil, "oEmbed HTTP \(http.statusCode)")
        }
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let authorURL = json["author_url"] as? String else {
            return (nil, "oEmbed応答不正")
        }
        guard let resolved = try? await post("navigation/resolve_url",
                                             body: ["url": authorURL],
                                             lightweight: true) else {
            return (nil, "resolve_url失敗")
        }
        guard let channelID = ITParse.channelID(in: resolved) else {
            return (nil, "チャンネルID抽出失敗")
        }
        return ((channelID, json["author_name"] as? String ?? ""), nil)
    }

    func channelAvatar(id: String) async -> URL? {
        guard ITParse.isValidChannelID(id) else { return nil }
        // トップ取得は実測5.5MB/2.3sと重い。動画タブ指定で1.4MB/1.3sに抑える
        // MWEB文脈だと実測25KB/0.43s（WEBは132KB/0.71s、wire・VM実測2026-12-14）
        guard let json = try? await channelBrowse(body: [
            "browseId": id, "params": "EgZ2aWRlb3PyBgQKAjoA",
        ], diagName: "channelAvatar") else { return nil }
        let metadata = ITParse.dict(ITParse.findValue(in: json, key: "channelMetadataRenderer"))
        return smallAvatarURL(ITParse.imageURL(metadata?["avatar"]))
    }

    // MARK: 再生リスト作成・編集 / 登録チャンネル一覧 / コメント投稿 / ライブチャット

    /// TVHTML5＋OAuth Bearerでbrowseする（Music「いいねした
    /// 曲」用）。post(authenticated: true) はOAuthがあれば
    /// TV文脈になる。タブ切替のたび全件（最大20ページ）を
    /// 取り直さないよう120秒キャッシュし、いいね／ハート
    /// 書き込み時は世代を進めて全ページ無効化する。
    /// 空応答だけ15秒にし、認証不成立の空で固定しない
    func tvBrowse(browseID: String,
                  params: String? = nil,
                  continuation: String? = nil)
        async throws -> [String: Any] {
        // 続き取得はbrowseIdの代わりにcontinuationだけを
        // 送る（他経路のcontinuation取得と同じ形）
        var body: [String: Any]
        if let continuation, !continuation.isEmpty {
            body = ["continuation": continuation]
        } else {
            body = ["browseId": browseID]
            if let params, !params.isEmpty {
                body["params"] = params
            }
        }
        return try await post(
            "browse", body: body,
            authenticated: true,
            diagnosticLabel: "browse:\(browseID):tv",
            resultTTL: { json in
                Self.jsonContainsAnyKey(
                    json, ["videoRenderer", "lockupViewModel"])
                    ? 120 : 15
            },
            cacheScope: "liked")
    }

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
    /// guideも並行に統合する。一覧はTVHTML5＋OAuth固定
    /// TV文脈では自分の
    /// プレイリストは返るが、別アカウントの共有・共同
    /// 制作者プレイリストは返らない実機結果（2026-12-22。
    /// 他文脈へOAuth Bearerを送る試行もANDROID_TV空・
    /// 他400で全滅したため削除済み）。共有分が一覧に
    /// 出ないのは許容し、リンクから追加した分で補う。
    /// OAuth未ログインでは
    /// サーバー分は取らず、リンク追加分だけ返す。
    /// それでも空なら、認証が通っている証拠（guideに後で
    /// 見る／高く評価が含まれる）がある時だけ本当に空として
    /// [] を返し、それ以外は nil
    /// （空と区別し、既存の一覧を空で上書きしない）。
    /// リンクから追加した分（設定→その他）はサーバー
    /// 取得分へID重複なしで統合する。未ログインでも
    /// その分だけ返す（限定公開はIDだけで開けるため）。
    /// 取得の内訳は Settings.playlistDebug へ残す（設定→
    /// 設定→診断。タイトル・IDは含めない）。
    func myPlaylists(forceRefresh: Bool = false) async -> [PlaylistItem]? {
        guard OAuth.isLoggedIn || CookieAuth.isLoggedIn else {
            return LinkedPlaylists.all()
        }
        // Cookie→TVの順。Cookieで取れればTVは使わない
        if CookieAuth.isLoggedIn,
           let cookieResult = await fetchMyPlaylists(
                cookie: true, forceRefresh: forceRefresh),
           !cookieResult.isEmpty {
            return cookieResult
        }
        guard OAuth.isLoggedIn else {
            // Cookie取得が空・失敗。空一覧で上書き
            // しないようnil（リンク追加分だけなら返す）
            let linked = LinkedPlaylists.all()
            return linked.isEmpty ? nil : linked
        }
        return await fetchMyPlaylists(
            cookie: false, forceRefresh: forceRefresh)
    }

    private func fetchMyPlaylists(cookie: Bool,
                                  forceRefresh: Bool)
        async -> [PlaylistItem]? {
        let effectiveForce = forceRefresh
            || Self.shouldRetryEmptyPlaylists()
        Self.clearPostMetas([
            "browse:FElibrary", "browse:FEplaylist_aggregation",
            "guide",
        ])
        var diagnostics: [String] = [
            (cookie ? "login=cookie" : "login=device-code(OAuth)")
                + " force=\(effectiveForce)"
                + (cookie ? " route=WEB+Cookie"
                   : " route=TVHTML5+OAuth"),
        ]
        async let libraryTask = playlistSource(
            browseID: "FElibrary", forceRefresh: effectiveForce,
            cookie: cookie)
        async let aggregationTask = playlistSource(
            browseID: "FEplaylist_aggregation",
            forceRefresh: effectiveForce, cookie: cookie)
        async let guideTask = guidePlaylists(
            forceRefresh: effectiveForce, cookie: cookie)
        let library = await libraryTask
        let aggregation = await aggregationTask
        let guide = await guideTask
        // キャンセル時は部分結果で診断・空再試行状態を
        // 上書きしない
        if Task.isCancelled { return nil }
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

        // 空判定は「取得成功＋認証証拠あり」で行う。
        // 認証が通っていない空を本当に空と誤判定しない
        let emptyProven = library.succeeded
            && aggregation.succeeded && guide.provesAuth

        // リンクから追加した分を統合する。サーバー分と
        // IDが重なれば二重表示せず、欠けた表示項目だけ補う
        let serverCount = result.count
        merge(LinkedPlaylists.all())
        diagnostics.append(
            "linked=\(LinkedPlaylists.all().count)")
        diagnostics.append("result=\(result.count)")
        Settings.playlistDebug = diagnostics.joined(separator: "\n")
        if serverCount > 0 {
            Self.recordPlaylistResult(empty: false)
            return result
        }
        Self.recordPlaylistResult(empty: true)
        // 認証が通っている証拠が無い空は取得失敗として
        // nilを返す。リンク追加分だけを返すと、呼び出し側が
        // 保存済み一覧をそれで置換・永続化してしまうため。
        // 本当に空と証明できた時だけリンク分を返す
        if emptyProven { return result }
        return nil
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
        if let meta, meta.cacheHit {
            // キャッシュ命中時はHTTP・文脈・認証が実態を
            // 表さない（ctx=cache auth=no cacheの三重表示に
            // なっていた）ため cache だけ出す
            line += "cache"
        } else if let meta {
            line += "HTTP \(meta.status) \(meta.bytes / 1024)KB"
                + " ctx=\(meta.context)"
                + " auth=\(meta.authApplied ? "yes" : "no")"
        } else {
            line += "HTTP ?"
        }
        line += " items=\(itemCount)"
        if let json {
            // renderer集計は0件の切り分け用。取れている時は
            // 全列挙が診断の大半を占めるだけなので出さない
            if itemCount == 0 {
                let counts = ITParse.rendererCounts(in: json)
                if !counts.isEmpty {
                    line += " renderers=["
                        + counts.prefix(6)
                            .map { "\($0.key):\($0.value)" }
                            .joined(separator: ",")
                        + "]"
                }
            }
            if itemCount == 0,
               let tiles = ITParse.tileDiagnostic(in: json) {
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
    private func guidePlaylists(forceRefresh: Bool,
                                cookie: Bool = false) async
        -> (items: [PlaylistItem], provesAuth: Bool,
            diagnostic: String) {
        let label = "guide"
        let sourceName = "guide"
        guard let json = try? await post(
            "guide", body: [:], authenticated: !cookie,
            forceRefresh: forceRefresh,
            diagnosticLabel: label,
            resultTTL: { json in
                Self.jsonContainsKey(json, "guideEntryRenderer")
                    ? 600 : 15
            },
            cookieAuthenticated: cookie) else {
            return ([], false, Self.playlistDiagnostic(
                source: sourceName, label: label, itemCount: 0,
                json: nil))
        }
        let items = ITParse.playlists(
            in: json, includeGuideEntries: true)
        return (items,
                items.contains { ["WL", "LL"].contains($0.id) },
                Self.playlistDiagnostic(
                    source: sourceName, label: label,
                    itemCount: items.count, json: json))
    }

    /// 再生リスト一覧の取得先1つ分。初回ページ＋
    /// continuation（最大50ページ）まで辿る。
    /// 同じトークンの繰り返し、新規追加なしのページでは
    /// その先を辿らない。continuation取得に失敗した場合は
    /// 取れた分までを成功として返す（初回失敗だけ失敗扱い）。
    /// 空結果の応答キャッシュは15秒だけにする
    private func playlistSource(browseID: String,
                                forceRefresh: Bool,
                                cookie: Bool = false)
        async -> (items: [PlaylistItem], succeeded: Bool,
                  diagnostic: String) {
        let maxPages = 50
        let label = "browse:\(browseID)"
        let sourceName = browseID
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
                authenticated: !cookie,
                forceRefresh: forceRefresh,
                diagnosticLabel: label,
                resultTTL: { json in
                    Self.jsonContainsAnyKey(
                        json,
                        ["playlistRenderer", "lockupViewModel"])
                        ? 120 : 15
                },
                cacheScope: "myPlaylists",
                cookieAuthenticated: cookie)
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
            if Task.isCancelled { break }
            let token = queue.removeFirst()
            guard seenTokens.insert(token).inserted else {
                continue
            }
            pages += 1
            let json: [String: Any]
            do {
                json = try await post(
                    "browse", body: ["continuation": token],
                    authenticated: !cookie,
                    forceRefresh: forceRefresh,
                    diagnosticLabel: label,
                    diagName: "browse:\(browseID):cont",
                    resultTTL: { json in
                        Self.jsonContainsAnyKey(
                            json,
                            ["playlistRenderer",
                             "lockupViewModel"])
                            ? 120 : 15
                    },
                    cacheScope: "myPlaylists",
                    cookieAuthenticated: cookie)
            } catch {
                if Task.isCancelled { break }
                // continuation途中失敗は部分取得として返す
                // （従来は無言で打ち切られ、全件取れた形と
                // 区別できなかった）
                Self.recordDiagLine(
                    key: Diag.data,
                    label: "browse:\(browseID):partial",
                    line: "browse:\(browseID):"
                        + " continuation途中失敗"
                        + " \(Self.diagErrorText(error))"
                        + " pages=\(pages)"
                        + " 取得済み=\(result.count)件"
                        + "（部分取得で返却）")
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

    /// 既存再生リストへ追加。リンクから追加した
    /// 共同制作者プレイリストも保存先候補に入り、
    /// 同じ経路で編集を試す
    /// 再生リストを作成して動画を入れる。
    /// 成功したら新しいプレイリストID
    func createPlaylist(title: String,
                        videoID: String? = nil,
                        privacy: String = "PRIVATE")
        async -> String? {
        guard Settings.isLoggedIn else { return nil }
        var body: [String: Any] = [
            "title": title,
            "privacyStatus": privacy,
        ]
        if let videoID {
            body["videoIds"] = [videoID]
        }
        do {
            let json = try await post(
                "playlist/create", body: body,
                authenticated: true,
                diagnosticLabel: "createPlaylist")
            var found: String?
            ITParse.walk(json) { dict in
                if found == nil,
                   let id = dict["playlistId"] as? String,
                   !id.isEmpty {
                    found = id
                }
            }
            return found
        } catch {
            return nil
        }
    }

    /// 別アカウント等のプレイリストを、自分の
    /// プレイリストとしてコピーする。中身を全部取り、
    /// 同じ名前で新規作成して曲を入れる（50件ずつ）。
    /// 戻り値は (入った件数, 全件数)。作成自体に
    /// 失敗したらnil
    func copyPlaylist(id: String, title: String)
        async -> (added: Int, total: Int)? {
        guard Settings.isLoggedIn else { return nil }
        var videoIDs: [String] = []
        var continuation: String?
        for _ in 0..<100 {
            guard let page = try? await playlist(
                id: id, continuation: continuation)
            else { break }
            videoIDs += page.videos.map(\.id)
            guard let next = page.continuation
            else { break }
            continuation = next
        }
        return await copyPlaylist(
            title: title, videoIDs: videoIDs)
    }

    /// 曲ID一覧から自分のプレイリストとしてコピーする
    func copyPlaylist(title: String, videoIDs: [String])
        async -> (added: Int, total: Int)? {
        guard Settings.isLoggedIn,
              let first = videoIDs.first,
              let newID = await createPlaylist(
                  title: title, videoID: first)
        else { return nil }
        var added = 1
        let rest = Array(videoIDs.dropFirst())
        for start in stride(from: 0, to: rest.count,
                            by: 50) {
            let chunk = rest[start..<min(
                start + 50, rest.count)]
            let actions: [[String: Any]] = chunk.map {
                ["action": "ACTION_ADD_VIDEO",
                 "addedVideoId": $0]
            }
            let ok = await editPlaylist(
                body: ["playlistId": newID,
                       "actions": actions],
                action: "copyPlaylist")
            if ok { added += chunk.count }
        }
        return (added, videoIDs.count)
    }

    /// 公開範囲を変更（PUBLIC／UNLISTED／PRIVATE）
    func setPlaylistPrivacy(playlistID: String,
                            privacy: String) async -> Bool {
        let bareID = playlistID.hasPrefix("VL")
            ? String(playlistID.dropFirst(2)) : playlistID
        return await editPlaylist(
            body: [
                "playlistId": bareID,
                "actions": [[
                    "action":
                        "ACTION_SET_PLAYLIST_PRIVACY",
                    "playlistPrivacy": privacy,
                ]],
            ],
            action: "setPlaylistPrivacy")
    }

    /// プレイリスト名を変更
    func renamePlaylist(playlistID: String,
                        title: String) async -> Bool {
        let bareID = playlistID.hasPrefix("VL")
            ? String(playlistID.dropFirst(2)) : playlistID
        return await editPlaylist(
            body: [
                "playlistId": bareID,
                "actions": [[
                    "action": "ACTION_SET_PLAYLIST_NAME",
                    "playlistName": title,
                ]],
            ],
            action: "renamePlaylist")
    }

    /// プレイリスト自体を削除
    func deletePlaylist(playlistID: String) async -> Bool {
        guard Settings.isLoggedIn else { return false }
        let bareID = playlistID.hasPrefix("VL")
            ? String(playlistID.dropFirst(2)) : playlistID
        do {
            let json = try await post(
                "playlist/delete",
                body: ["playlistId": bareID],
                authenticated: true,
                diagName: "deletePlaylist")
            return Self.writeSucceeded(json)
        } catch {
            return false
        }
    }

    /// 説明文を変更
    func setPlaylistDescription(playlistID: String,
                                description: String)
        async -> Bool {
        let bareID = playlistID.hasPrefix("VL")
            ? String(playlistID.dropFirst(2)) : playlistID
        return await editPlaylist(
            body: [
                "playlistId": bareID,
                "actions": [[
                    "action":
                        "ACTION_SET_PLAYLIST_DESCRIPTION",
                    "playlistDescription": description,
                ]],
            ],
            action: "setPlaylistDescription")
    }

    func addToPlaylist(playlistID: String, videoID: String) async -> Bool {
        guard OAuth.isLoggedIn || CookieAuth.isLoggedIn else {
            Self.recordWriteGuard(
                action: "addToPlaylist",
                reason: "デバイスコード未ログイン")
            return false
        }
        if playlistID == "WL" { return await saveToWatchLater(videoID: videoID) }
        let bareID = playlistID.hasPrefix("VL")
            ? String(playlistID.dropFirst(2)) : playlistID
        let body: [String: Any] = [
            "playlistId": bareID,
            "actions": [["action": "ACTION_ADD_VIDEO", "addedVideoId": videoID]],
        ]
        return await editPlaylist(body: body,
                                  action: "addToPlaylist")
    }

    /// 再生リストから動画を削除。成功したら true。
    /// setVideoIdが取れている項目はそれで、取れていない項目
    /// （TV文脈のtile形式等）は動画ID指定の削除アクションで消す。
    /// 高く評価（LL）はいいね取り消しが削除に当たる
    func removeFromPlaylist(playlistID: String,
                            video: VideoItem) async -> Bool {
        guard OAuth.isLoggedIn || CookieAuth.isLoggedIn else {
            Self.recordWriteGuard(
                action: "removeFromPlaylist",
                reason: "デバイスコード未ログイン")
            return false
        }
        let bareID = playlistID.hasPrefix("VL")
            ? String(playlistID.dropFirst(2)) : playlistID
        if bareID == "LL" {
            // いいね取り消しもプレイリスト編集として
            // TVHTML5＋OAuth固定にする
            // 無効化はrate側（いいね一覧＋世代）で行う
            return await rate(
                videoID: video.id, action: .remove)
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
        return await editPlaylist(
            body: body, action: "removeFromPlaylist")
    }

    /// 保存シート用。公式の保存シート専用エンドポイントで
    /// 再生リスト一覧と「対象動画が入っているか」を1回で取る。
    /// TV＋OAuthで通るかは実機未確認のため、失敗・0件なら
    /// nilを返して呼び出し側が従来取得へ落とす。
    /// 状態が古くならないようキャッシュしない
    /// （postのTTL対象外エンドポイント）
    func savePlaylistOptions(videoID: String)
        async -> [SavePlaylistOption]? {
        // Cookie→TVの順
        if CookieAuth.isLoggedIn,
           let cookieOptions = await fetchSavePlaylistOptions(
                videoID: videoID, cookie: true) {
            return cookieOptions
        }
        guard OAuth.isLoggedIn else { return nil }
        return await fetchSavePlaylistOptions(
            videoID: videoID, cookie: false)
    }

    private func fetchSavePlaylistOptions(videoID: String,
                                          cookie: Bool)
        async -> [SavePlaylistOption]? {
        let body: [String: Any] = [
            "videoIds": [videoID],
            "excludeWatchLater": false,
        ]
        guard let json = try? await post(
            "playlist/get_add_to_playlist", body: body,
            authenticated: !cookie,
            diagName: "get_add_to_playlist",
            cookieAuthenticated: cookie) else {
            Self.recordDiagLine(
                key: Diag.playlist, label: "saveOptions",
                line: "saveOptions: 取得失敗 フォールバック")
            return nil
        }
        var options: [SavePlaylistOption] = []
        var seenIDs = Set<String>()
        ITParse.walkPruning(json) { dict in
            guard let renderer = ITParse.dict(
                dict["playlistAddToOptionRenderer"]),
                  let playlistID = ITParse.string(
                    renderer["playlistId"]),
                  !playlistID.isEmpty,
                  seenIDs.insert(playlistID).inserted
            else { return false }
            let containsText = ITParse.string(
                renderer["containsSelectedVideos"])
            let contains = containsText == "ALL"
                || containsText == "SOME"
                || containsText == "true"
                || (renderer["isSelected"] as? Bool) == true
            options.append(SavePlaylistOption(
                playlist: PlaylistItem(
                    id: playlistID,
                    title: ITParse.text(renderer["title"]) ?? "",
                    videoCountText: ITParse.text(
                        renderer["subtitle"]),
                    thumbnailURL: ITParse.imageURL(
                        renderer["thumbnailRenderer"],
                        maxWidth: 320)),
                contains: contains))
            return true
        }
        // 欠けた分が別rendererで入っていないか数える診断
        var rendererCounts: [String: Int] = [:]
        ITParse.walk(json) { dict in
            for key in dict.keys
            where key.hasSuffix("Renderer") {
                rendererCounts[key, default: 0] += 1
            }
        }
        let rendererText = rendererCounts
            .sorted { $0.value > $1.value }.prefix(6)
            .map { "\($0.key):\($0.value)" }
            .joined(separator: ",")
        Self.recordDiagLine(
            key: Diag.playlist, label: "saveOptions",
            line: "saveOptions: 件数=\(options.count)"
                + " 保存済み=\(options.filter { $0.contains == true }.count)"
                + " renderers=[\(rendererText)]")
        return options.isEmpty ? nil : options
    }

    /// Cookieログイン時の赤バッジ取得。
    /// WEB guideを1回取り、ライブバッジ付きチャンネルIDを返す。
    /// 取得失敗ならnil（呼び出し側は全確認へ戻る）
    func cookieGuideLiveIDs() async -> Set<String>? {
        guard CookieAuth.isLoggedIn else { return nil }
        guard let json = try? await post(
            "guide", body: [:], cacheTTL: 0,
            diagName: "guide-cookie",
            cookieAuthenticated: true) else {
            return nil
        }
        var liveIDs = Set<String>()
        var entries = 0
        ITParse.walk(json) { dict in
            guard let entry = ITParse.dict(
                dict["guideEntryRenderer"]) else { return }
            entries += 1
            let browseID = ITParse.string(
                ITParse.dict(ITParse.dict(
                    entry["navigationEndpoint"])?[
                        "browseEndpoint"])?["browseId"])
            // バッジ配下にLIVE系の文字列があるか探す
            var hasLiveBadge = false
            ITParse.walk(entry) { inner in
                for (_, value) in inner {
                    if let text = value as? String,
                       text.contains("LIVE")
                        || text == "ライブ" {
                        hasLiveBadge = true
                    }
                }
            }
            if hasLiveBadge, let browseID,
               ITParse.isValidChannelID(browseID) {
                liveIDs.insert(browseID)
            }
        }
        // 項目自体が取れていなければ認証切れ等として
        // 全確認へ戻す。項目がありライブ0件は正常結果
        return entries > 0 ? liveIDs : nil
    }

    /// 登録チャンネル全一覧。includeTitleless は登録状態の照合用で、
    /// タイトルが取れない項目もID照合のため残す
    func subscribedChannels(includeTitleless: Bool = false,
                            forceRefresh: Bool = false)
        async throws -> [ChannelItem] {
        guard Settings.isLoggedIn else {
            Self.recordDiagLine(
                key: Diag.data, label: "browse:FEchannels",
                line: "browse:FEchannels: 未ログインで中止")
            throw APIError.loginRequired
        }
        // 登録数が多いと初回ページだけでは照合で誤判定
        // するためcontinuationを辿る（最大50ページ）
        var channels: [ChannelItem] = []
        var seenIDs = Set<String>()
        var seenTokens = Set<String>()
        var body: [String: Any] = ["browseId": "FEchannels"]
        var pages = 0
        while pages < 50 {
            if Task.isCancelled {
                throw CancellationError()
            }
            let json = try await post(
                "browse", body: body,
                authenticated: true,
                forceRefresh: forceRefresh,
                cacheScope: "subscriptions")
            pages += 1
            var added = 0
            for channel in ITParse.channels(
                in: json, requireTitle: !includeTitleless)
            where seenIDs.insert(channel.id).inserted {
                channels.append(channel)
                added += 1
            }
            if channels.isEmpty {
                Self.recordDataZero(
                    label: "browse:FEchannels", json: json,
                    detail: "includeTitleless=\(includeTitleless)")
                break
            }
            guard added > 0,
                  let token = ITParse.feedContinuation(in: json),
                  seenTokens.insert(token).inserted
            else { break }
            body = ["continuation": token]
        }
        return channels
    }

    /// コメント投稿
    func postComment(params: String, text: String) async -> Bool {
        guard OAuth.isLoggedIn || CookieAuth.isLoggedIn else {
            Self.recordWriteGuard(
                action: "postComment",
                reason: "デバイスコード未ログイン")
            return false
        }
        let body: [String: Any] = [
            "createCommentParams": params,
            "commentText": text,
        ]
        guard let json = try? await post(
            "comment/create_comment", body: body,
            authenticated: true, diagName: "postComment")
        else { return false }
        let ok = Self.writeSucceeded(json)
        // コメント一覧（next継続取得）だけ無効化し、投稿が
        // 最大180秒出ない状態を避ける
        if ok { Self.invalidateEndpoint("next") }
        return ok
    }

    /// コメント返信
    func postReply(params: String, text: String) async -> Bool {
        guard OAuth.isLoggedIn || CookieAuth.isLoggedIn else {
            Self.recordWriteGuard(
                action: "postReply",
                reason: "デバイスコード未ログイン")
            return false
        }
        let body: [String: Any] = [
            "createReplyParams": params,
            "commentText": text,
        ]
        guard let json = try? await post(
            "comment/create_comment_reply", body: body,
            authenticated: true, diagName: "postReply")
        else { return false }
        let ok = Self.writeSucceeded(json)
        if ok { Self.invalidateEndpoint("next") }
        return ok
    }

    /// コメントいいね
    func likeComment(commentID: String) async -> Bool {
        guard OAuth.isLoggedIn || CookieAuth.isLoggedIn else {
            Self.recordWriteGuard(
                action: "likeComment",
                reason: "デバイスコード未ログイン")
            return false
        }
        let body: [String: Any] = ["target": ["commentId": commentID]]
        guard let json = try? await post(
            "like/like", body: body,
            authenticated: true, diagName: "likeComment")
        else { return false }
        let ok = Self.writeSucceeded(json)
        if ok { Self.invalidateEndpoint("next") }
        return ok
    }

    /// コメントいいね取り消し（動画いいねと同じ
    /// like/removelike＋commentId target）
    func unlikeComment(commentID: String) async -> Bool {
        guard OAuth.isLoggedIn || CookieAuth.isLoggedIn else {
            Self.recordWriteGuard(
                action: "unlikeComment",
                reason: "デバイスコード未ログイン")
            return false
        }
        let body: [String: Any] = ["target": ["commentId": commentID]]
        guard let json = try? await post(
            "like/removelike", body: body,
            authenticated: true, diagName: "unlikeComment")
        else { return false }
        let ok = Self.writeSucceeded(json)
        if ok { Self.invalidateEndpoint("next") }
        return ok
    }

    /// コメント編集
    func editComment(params: String, paramsKey: String?,
                     text: String) async -> Bool {
        guard Settings.isLoggedIn else { return false }
        let body: [String: Any] = [
            paramsKey ?? "updateCommentParams": params,
            "commentText": text,
        ]
        guard let json = try? await post(
            "comment/update_comment", body: body,
            authenticated: true, diagName: "editComment")
        else { return false }
        let ok = Self.writeSucceeded(json)
        if ok { Self.invalidateEndpoint("next") }
        return ok
    }

    /// コメント削除
    func deleteComment(action: String) async -> Bool {
        guard Settings.isLoggedIn else { return false }
        guard let json = try? await post(
            "comment/perform_comment_action",
            body: ["actions": [action]],
            authenticated: true, diagName: "deleteComment")
        else { return false }
        let ok = Self.writeSucceeded(json)
        if ok { Self.invalidateEndpoint("next") }
        return ok
    }

    /// ライブチャット投稿用のparamsを取得する。
    /// get_live_chat応答の入力欄（sendLiveChatMessageEndpoint）
    /// に入っている。認証済みでないと入力欄自体が出ない
    func liveChatSendParams(continuation: String) async
        -> (params: String?, restriction: String?) {
        guard OAuth.isLoggedIn || CookieAuth.isLoggedIn else { return (nil, nil) }
        // TVHTML5で入力欄が返らなければMWEBでも試す2段だけ。
        // WEB／VISIONOS文脈へTV発行Bearerを送る試行はしない
        // （文脈不一致で400になる経路を増やすだけのため。
        // 投稿paramsが取れる可能性はTV／MWEBで残す）
        for mweb in [false, true] {
            if Task.isCancelled { return (nil, nil) }
            guard let json = try? await post(
                "live_chat/get_live_chat",
                body: ["continuation": continuation],
                authenticated: !mweb,
                diagName: "liveChatSendParams",
                mwebAuthenticated: mweb)
            else { continue }
            // 投稿制限（メンバー限定・スローモード等）の文言
            var restriction: String?
            ITParse.walk(json) { d in
                for key in d.keys where key.lowercased()
                    .contains("restriction") {
                    if let text = ITParse.text(d[key]),
                       !text.isEmpty {
                        restriction = text
                    }
                }
            }
            if let endpoint = ITParse.findValue(
                in: json, key: "sendLiveChatMessageEndpoint"),
               let params = ITParse.findText(
                   in: endpoint, key: "params") {
                return (params, restriction)
            }
            if restriction != nil {
                return (nil, restriction)
            }
        }
        do {
            Self.recordDiagLine(
                key: Diag.liveChat, label: "liveChat:sendParams",
                line: "liveChat: 投稿paramsなし"
                    + "（入力欄が応答に無い）",
                minInterval: 30)
            return (nil, nil)
        }
    }

    /// ライブチャットへ投稿する
    func postLiveChat(params: String, text: String) async -> Bool {
        guard OAuth.isLoggedIn || CookieAuth.isLoggedIn else {
            Self.recordWriteGuard(
                action: "postLiveChat",
                reason: "デバイスコード未ログイン")
            return false
        }
        let body: [String: Any] = [
            "params": params,
            "clientMessageId": UUID().uuidString,
            "richMessage": [
                "textSegments": [["text": text]],
            ],
        ]
        guard let json = try? await post(
            "live_chat/send_message", body: body,
            authenticated: true, diagName: "postLiveChat")
        else { return false }
        return Self.writeSucceeded(json)
    }

    struct LiveChatMessage: Identifiable, Hashable {
        /// スパチャ（liveChatPaidMessageRenderer）の
        /// 金額と公式色指定（ARGB整数）
        struct SuperChat: Hashable {
            var amount: String
            var headerBackground: UInt32?
            var headerText: UInt32?
            var bodyBackground: UInt32?
            var bodyText: UInt32?
            var authorNameText: UInt32?
            /// 上部に残る時間（秒）。ticker指定が無ければnil
            var tickerDurationSec: Double? = nil
        }
        var id: String
        var author: String
        /// 平文（絵文字はショートカット表記）。
        /// ダンマク・空判定用
        var text: String
        var segments: [EmojiTextSegment] = []
        var avatarURL: URL?
        /// authorBadgesのOWNER判定（投稿主）
        var isOwner: Bool = false
        /// authorBadgesのMODERATOR判定
        var isModerator: Bool = false
        /// authorBadgesのカスタムサムネイル判定（メンバー）
        var isMember: Bool = false
        var superChat: SuperChat? = nil
        /// 固定メッセージ（バナー）かどうか
        var isPinned: Bool = false
        /// チャットリプレイでの動画内時刻（ミリ秒）。
        /// ライブ中のメッセージでは nil
        var offsetMs: Int64? = nil
    }

    /// ライブチャットのテキスト／スパチャrendererを
    /// 共通で解析する。バッジはauthorBadgesの
    /// liveChatAuthorBadgeRenderer.icon.iconType
    /// （OWNER／MODERATOR）とcustomThumbnail（メンバー）
    private static func liveChatMessage(
        from r: [String: Any], paid: Bool,
        offsetMs: Int64? = nil) -> LiveChatMessage {
        var isOwner = false
        var isModerator = false
        var isMember = false
        for badge in ITParse.array(r["authorBadges"]) {
            guard let renderer = ITParse.dict(
                ITParse.dict(badge)?["liveChatAuthorBadgeRenderer"])
            else { continue }
            switch ITParse.string(
                ITParse.dict(renderer["icon"])?["iconType"]) {
            case "OWNER": isOwner = true
            case "MODERATOR": isModerator = true
            default: break
            }
            if renderer["customThumbnail"] != nil {
                isMember = true
            }
        }
        func color(_ key: String) -> UInt32? {
            (r[key] as? NSNumber)?.uint32Value
        }
        let segments = ITParse.emojiSegments(
            r["message"],
            source: offsetMs == nil ? "ライブ" : "リプレイ")
        return LiveChatMessage(
            id: ITParse.string(r["id"]) ?? UUID().uuidString,
            author: ITParse.text(r["authorName"]) ?? "",
            text: segments.isEmpty
                ? ITParse.sanitizedText(
                    ITParse.text(r["message"]) ?? "")
                : segments.map(\.text).joined(),
            segments: segments,
            avatarURL: ITParse.imageURL(r["authorPhoto"], maxWidth: 176),
            isOwner: isOwner,
            isModerator: isModerator,
            isMember: isMember,
            superChat: paid ? LiveChatMessage.SuperChat(
                amount: ITParse.text(r["purchaseAmountText"]) ?? "",
                headerBackground: color("headerBackgroundColor"),
                headerText: color("headerTextColor"),
                bodyBackground: color("bodyBackgroundColor"),
                bodyText: color("bodyTextColor"),
                authorNameText: color("authorNameTextColor")) : nil,
            offsetMs: offsetMs)
    }

    /// ライブチャット取得（継続トークンでポーリング）
    func liveChat(continuation: String) async
        -> (messages: [LiveChatMessage], continuation: String?, timeoutMs: Int) {
        // 取得失敗（HTTP・通信・形状）はperformPostが
        // Diag.liveChatへ記録する。ここでは成功応答なのに
        // 継続トークンが無くポーリングが止まる形を記録する
        var json = try? await post(
            "live_chat/get_live_chat",
            body: ["continuation": continuation],
            diagName: "liveChat")
        if json == nil, !Task.isCancelled {
            json = try? await post(
                "live_chat/get_live_chat",
                body: ["continuation": continuation],
                diagName: "liveChat",
                mwebAuthenticated: true)
        }
        guard let json else { return ([], nil, 5000) }
        var messages: [LiveChatMessage] = []
        var seenIDs = Set<String>()
        var pinnedIDs = Set<String>()
        var tickerDurations: [String: Double] = [:]
        // 固定・ticker・本文を1回走査で集める
        // （固定/tickerの反映は走査後にまとめて行う）
        ITParse.walk(json) { d in
            if let banner = ITParse.dict(d["liveChatBannerRenderer"]),
               let contents = ITParse.dict(banner["contents"]),
               let r = ITParse.dict(
                   contents["liveChatTextMessageRenderer"]),
               let id = ITParse.string(r["id"]) {
                pinnedIDs.insert(id)
            }
            if let ticker = ITParse.dict(
                d["liveChatTickerPaidMessageItemRenderer"]),
               let duration = (ticker["duration"] as? NSNumber)?
                   .doubleValue {
                ITParse.walk(ticker) { inner in
                    if let r = ITParse.dict(
                        inner["liveChatPaidMessageRenderer"]),
                       let id = ITParse.string(r["id"]) {
                        tickerDurations[id] = duration
                    }
                }
            }
            // バナー内などに同じrendererが重複して
            // 入る場合があるためidで重複を除く
            let message: LiveChatMessage?
            if let r = ITParse.dict(d["liveChatTextMessageRenderer"]) {
                message = Self.liveChatMessage(from: r, paid: false)
            } else if let r = ITParse.dict(
                d["liveChatPaidMessageRenderer"]) {
                message = Self.liveChatMessage(from: r, paid: true)
            } else {
                message = nil
            }
            if let message, seenIDs.insert(message.id).inserted {
                messages.append(message)
            }
        }
        for index in messages.indices {
            // 代入先（特にオプショナル連鎖）と右辺で
            // messagesへ重なってアクセスしないよう
            // idを先にローカルへコピーする
            let id = messages[index].id
            messages[index].isPinned = pinnedIDs.contains(id)
            if messages[index].superChat != nil {
                messages[index].superChat?.tickerDurationSec =
                    tickerDurations[id]
            }
        }
        var next: String?
        var timeout = 5000
        if let contents = ITParse.dict(json["continuationContents"]),
           let chat = ITParse.dict(contents["liveChatContinuation"]),
           let continuations = chat["continuations"] as? [[String: Any]] {
            // timedを優先し、他形式は無い時だけ使う
            // （最後のエントリが勝つ形だとinvalidation等で
            // 次を取ることになる）
            for key in ["timedContinuationData",
                        "invalidationContinuationData",
                        "reloadContinuationData",
                        "playerSeekContinuationData",
                        "liveChatReplayContinuationData"] {
                for entry in continuations {
                    if let data = ITParse.dict(entry[key]),
                       let token = ITParse.string(
                           data["continuation"]) {
                        next = token
                        if let ms = data["timeoutMs"] as? Int {
                            timeout = ms
                        }
                        break
                    }
                }
                if next != nil { break }
            }
        }
        if next == nil {
            let hasContents =
                ITParse.dict(json["continuationContents"]) != nil
            let hasChat = ITParse.dict(
                ITParse.dict(json["continuationContents"])?[
                    "liveChatContinuation"]) != nil
            Self.recordDiagLine(
                key: Diag.liveChat, label: "liveChat:stop",
                line: "liveChat: 継続トークン無しで"
                    + "ポーリング停止 msgs=\(messages.count)"
                    + " continuationContents有無=\(hasContents)"
                    + " liveChatContinuation有無=\(hasChat)"
                    + "（配信終了か形状不一致）",
                minInterval: 30)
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
        guard let json = try? await post(
            "live_chat/get_live_chat_replay", body: body,
            diagName: "liveChatReplay")
        else { return ([], nil) }
        var messages: [LiveChatMessage] = []
        var seenIDs = Set<String>()
        var tickerDurations: [String: Double] = [:]
        ITParse.walk(json) { d in
            if let ticker = ITParse.dict(
                d["liveChatTickerPaidMessageItemRenderer"]),
               let duration = (ticker["duration"] as? NSNumber)?
                   .doubleValue {
                ITParse.walk(ticker) { inner in
                    if let r = ITParse.dict(
                        inner["liveChatPaidMessageRenderer"]),
                       let id = ITParse.string(r["id"]) {
                        tickerDurations[id] = duration
                    }
                }
            }
            guard let action = ITParse.dict(d["replayChatItemAction"])
            else { return }
            let offset = Int64(ITParse.string(
                action["videoOffsetTimeMsec"]) ?? "")
            ITParse.walk(action) { inner in
                let message: LiveChatMessage?
                if let r = ITParse.dict(
                    inner["liveChatTextMessageRenderer"]) {
                    message = Self.liveChatMessage(
                        from: r, paid: false, offsetMs: offset)
                } else if let r = ITParse.dict(
                    inner["liveChatPaidMessageRenderer"]) {
                    message = Self.liveChatMessage(
                        from: r, paid: true, offsetMs: offset)
                } else {
                    message = nil
                }
                if let message, seenIDs.insert(message.id).inserted {
                    messages.append(message)
                }
            }
        }
        for i in messages.indices {
            let id = messages[i].id
            messages[i].superChat?.tickerDurationSec =
                tickerDurations[id]
        }
        var next: String?
        if let contents = ITParse.dict(json["continuationContents"]),
           let chat = ITParse.dict(contents["liveChatContinuation"]),
           let continuations = chat["continuations"] as? [[String: Any]] {
            for key in ["liveChatReplayContinuationData",
                        "reloadContinuationData",
                        "playerSeekContinuationData",
                        "timedContinuationData"] {
                for entry in continuations {
                    if let data = ITParse.dict(entry[key]),
                       let token = ITParse.string(
                           data["continuation"]) {
                        next = token
                        break
                    }
                }
                if next != nil { break }
            }
        }
        if messages.isEmpty, next == nil,
           ITParse.dict(json["continuationContents"]) == nil {
            Self.recordDiagLine(
                key: Diag.liveChat, label: "replay:shape",
                line: "liveChatReplay: 成功応答だが"
                    + "continuationContents無し・msgs=0"
                    + "（形状不一致） keys=["
                    + json.keys.sorted().prefix(8)
                        .joined(separator: ",") + "]",
                minInterval: 30)
        }
        return (messages, next)
    }

    func account(forceRefresh: Bool = false) async -> AccountInfo? {
        guard Settings.isLoggedIn else { return nil }
        var debug: [String] = []
        // account/account_menuはTV文脈では種別を付けても
        // HTTP 400 INVALID_ARGUMENTのため使わず、guideで取る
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
        let guideKeys = (info?.name.isEmpty != false
                         || info?.avatarURL == nil)
            ? " keys=[" + json.keys.sorted().prefix(8)
                .joined(separator: ",") + "]"
            : ""
        debug.append(Lf("guide: 名前%@", "\(info?.name.isEmpty == false ? L("有") : L("無"))")
                     + Lf(" アイコン%@", "\(info?.avatarURL != nil ? L("有") : L("無"))")
                     + guideKeys)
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

    /// ショート形式用。タイトル文言（overlayMetadata等）を
    /// 走査すると「メンバー限定」を含む題名で誤判定するため、
    /// バッジ種別とバッジ配下の文言だけを見る
    private static func shortsMembersOnly(in r: JDict) -> Bool {
        var found = false
        walk(r) { d in
            guard !found else { return }
            if let badgeStyle = string(d["style"])
                ?? string(d["badgeStyle"]),
               badgeStyle.contains("MEMBERS_ONLY") {
                found = true
                return
            }
            for key in ["badges", "badge", "thumbnailBadges"] {
                guard d[key] != nil else { continue }
                walk(d[key]) { badge in
                    guard !found else { return }
                    for value in badge.values {
                        guard let t = string(value) else {
                            continue
                        }
                        let lower = t.lowercased()
                        if t.contains("メンバー限定")
                            || lower.contains("members only")
                            || lower.contains("members-only") {
                            found = true
                        }
                    }
                }
            }
        }
        return found
    }

    private static func parseReelItem(_ r: JDict) -> VideoItem? {
        guard let videoID = string(r["videoId"]), !videoID.isEmpty else { return nil }
        return VideoItem(
            id: videoID,
            title: text(r["headline"]) ?? "",
            channelID: "",
            channelTitle: "",
            thumbnailURL: shortsThumbnailURL(videoID: videoID),
            viewCountText: text(r["viewCountText"]),
            isShort: true,
            isMembersOnly: shortsMembersOnly(in: r)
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
            viewCountText: viewText,
            isShort: true,
            isMembersOnly: shortsMembersOnly(in: r)
        )
    }

    /// 登録チャンネル一覧（channelRenderer / gridChannelRenderer / tile）。
    /// requireTitle=false は登録状態のID照合用
    static func channels(in json: JDict,
                         requireTitle: Bool = true,
                         includeUnsubscribed: Bool = false)
        -> [ChannelItem] {
        var result: [ChannelItem] = []
        var seen = Set<String>()
        walk(json) { d in
            for key in ["channelRenderer", "gridChannelRenderer"] {
                // 応答全体を歩くため、おすすめ等の棚に混ざった
                // 未登録チャンネルも拾ってしまう。登録ボタンの状態が
                // 明示的に未登録のものは除く（不明なものは残す）
                guard let r = dict(d[key]),
                      includeUnsubscribed
                          || subscribedState(in: r) != false,
                      let id = string(r["channelId"]) ?? channelID(in: r),
                      !seen.contains(id) else { continue }
                seen.insert(id)
                result.append(ChannelItem(
                    id: id,
                    title: text(r["title"]) ?? "",
                    descriptionText: "",
                    avatarURL: imageURL(r["thumbnail"], maxWidth: 352),
                    subscriberText: text(r["subscriberCountText"])
                        ?? text(r["videoCountText"])))
            }
            if let tile = dict(d["tileRenderer"]),
               includeUnsubscribed
                   || subscribedState(in: tile) != false,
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
                    avatarURL: imageURL(findValue(in: tile["header"], key: "thumbnail"), maxWidth: 352)))
            }
        }
        return requireTitle
            ? result.filter { !$0.title.isEmpty }
            : result
    }

    /// プレイリストページ（browse VL…）のヘッダーから
    /// タイトル・サムネイル・件数を拾う。リンクから追加
    /// する時の表示用。形式はWEB／TVで違うため、既知の
    /// ヘッダー系rendererとmicroformatを防御的に見る。
    /// 件数はヘッダー内の件数表現だけを使い、動画項目の
    /// 再生回数等と混ざらないようヘッダー範囲に限る
    static func playlistHeader(in json: JDict, id: String)
        -> PlaylistItem? {
        var title: String?
        var thumbnailURL: URL?
        var countText: String?
        var description: String?
        var privacy: String?

        walkUntil(json) { d in
            for key in ["playlistHeaderRenderer",
                        "playlistSidebarPrimaryInfoRenderer",
                        "microformatDataRenderer"] {
                guard let r = dict(d[key]) else { continue }
                if title == nil {
                    title = text(r["title"])
                }
                if description == nil {
                    let value = text(r["description"]) ?? ""
                    if !value.isEmpty {
                        description = value
                    }
                }
                if thumbnailURL == nil {
                    thumbnailURL =
                        imageURL(r["thumbnail"])
                        ?? imageURL(findValue(
                            in: r["playlistHeaderBanner"],
                            key: "thumbnail"))
                        ?? imageURL(findValue(
                            in: r["heroPlaylistThumbnailRenderer"],
                            key: "thumbnail"))
                }
                if countText == nil {
                    countText =
                        countPhrase(in: text(r["numVideosText"]))
                        ?? countPhrase(in: text(r["videoCountText"]))
                    if countText == nil,
                       let stats = r["stats"] as? [Any] {
                        for stat in stats where countText == nil {
                            countText = countPhrase(
                                in: text(stat))
                        }
                    }
                }
            }
            if privacy == nil {
                for key in ["privacy", "privacyStatus"] {
                    if let value = d[key] as? String,
                       ["PUBLIC", "UNLISTED", "PRIVATE"]
                        .contains(value) {
                        privacy = value
                    }
                }
            }
            return title != nil && thumbnailURL != nil
                && countText != nil && privacy != nil
        }
        // ヘッダー形式が合わなければ、一覧形式で同じIDの
        // 項目が拾えるかも見る（サイドバー等）
        if title == nil || thumbnailURL == nil
            || countText == nil {
            let listed = playlists(in: json, genericScan: true)
                .first { $0.id == id }
            title = title ?? listed?.title
            thumbnailURL = thumbnailURL ?? listed?.thumbnailURL
            countText = countText ?? listed?.videoCountText
        }
        guard let title, !title.isEmpty,
              title != L("再生リスト") else { return nil }
        return PlaylistItem(id: id, title: title,
                            videoCountText: countText,
                            thumbnailURL: thumbnailURL,
                            description: description,
                            privacy: privacy)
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
        // 汎用スキャン（自分のプレイリスト一覧取得時だけ）。
        // 既存renderer形式で拾えない応答でも、プレイリスト
        // IDらしい値と近傍のタイトルが同じ辞書にあれば拾う。
        // 動画項目（videoId持ち）と、watchEndpoint内の
        // playlistId（再生中リスト）は拾わない。チャンネル
        // 項目（UC…／CHANNEL）もID形で除外される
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
            func genericCandidate(_ d: JDict) {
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
            // 汎用スキャンも同じ走査で判定する
            // （応答全体を2回歩かない）
            if genericScan {
                genericCandidate(d)
            }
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
        var text = "tiles=[playlist:\(picked),video:\(video),"
            + "unknown:\(unknown)]"
        // contentType内訳は判定不能がある時だけ
        // （tilesと重複し、名前も長い）
        if unknown > 0 {
            let typeText = types.sorted {
                $0.value != $1.value
                    ? $0.value > $1.value : $0.key < $1.key
            }.prefix(6).map { entry in
                entry.key.replacingOccurrences(
                    of: "TILE_CONTENT_TYPE_", with: "")
                    + ":\(entry.value)"
            }.joined(separator: ",")
            text += " types=[\(typeText)]"
        }
        return text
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
        // アカウント画像用。352幅以下で最大のものを選ぶ
        var best: (width: Int, url: URL)?
        var smallest: (width: Int, url: URL)?
        walk(json) { d in
            for thumb in array(d["thumbnails"]).compactMap({ dict($0) }) {
                guard let urlText = string(thumb["url"]),
                      urlText.contains("yt3.") || urlText.contains("googleusercontent")
                else { continue }
                let width = (thumb["width"] as? Int) ?? 0
                let normalized = urlText.hasPrefix("//") ? "https:" + urlText : urlText
                guard let url = URL(string: normalized)
                else { continue }
                if width <= 352,
                   width >= (best?.width ?? -1) {
                    best = (width, url)
                }
                if smallest == nil
                    || width < (smallest?.width ?? Int.max) {
                    smallest = (width, url)
                }
            }
        }
        return (best ?? smallest)?.url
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
        let avatar = imageURL(header["accountPhoto"], maxWidth: 352)
            ?? imageURL(findValue(in: header, key: "accountPhoto"), maxWidth: 352)
            ?? imageURL(findValue(in: header, key: "avatar"), maxWidth: 352)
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
/// 件数を絞る（最大12件、最近使われていないものから破棄＝LRU）。
final class ResponseCache {
    static let shared = ResponseCache()
    private let lock = NSLock()
    private var entries: [String: (expires: Date, json: [String: Any])] = [:]
    /// LRU順（先頭が最も長く使われていない）。ヒットでも末尾へ移す
    private var order: [String] = []
    /// 取得中タスクは世代ID付きで保持する。無効化や
    /// clearAllで外された古い取得が後から完了しても、
    /// 世代が合わなければキャッシュへ書き戻さない。
    /// waitersは結果を待っている呼び出し元の数で、全員が
    /// 離れた（画面遷移等でキャンセルされた）ら取得自体を
    /// 止める。合流者が残っている間は止めない
    private var tasks: [String: (id: UUID,
                                 task: Task<[String: Any], Error>,
                                 waiters: Int)] = [:]

    enum Begin {
        case hit([String: Any])
        case join(UUID, Task<[String: Any], Error>)
        case owner(UUID, Task<[String: Any], Error>)
    }

    /// キャッシュ参照・取得中への合流・新規取得の登録を
    /// 1回のロックで決める。参照と登録が分かれていると
    /// 同時呼び出しで同じ取得が二重に走り、後から終わった
    /// 古い方が新しいキャッシュを上書きし得る。
    /// forceRefresh（プル更新）時は取得中へ合流せず新規取得
    /// する（合流するとプル前の取得結果が返り、更新したのに
    /// 古いままに見えるため）。通常取得の合流は維持する。
    /// 合流しなかった旧取得は登録を外れて孤児化し、待って
    /// いる呼び出し元へは結果を返すが、完了しても世代不一致
    /// でキャッシュへ書き戻さない（invalidateと同じ扱い）。
    /// 書き込み前の取得へ合流しないよう、書き込み時は
    /// invalidateで登録を外す。
    /// makeTaskは新規取得が確定した時だけロック内で呼ばれる
    /// （Task生成自体は即時実行ではなく、取得本体は
    /// ResponseCacheへ触れないためロック保持で詰まらない）。
    /// 世代IDを渡すのは、取得タスク自身が完了時に
    /// finish／failでキャッシュへ書き戻すため（ownerが
    /// 先に離れても合流者のために書き戻しが要る）
    func begin(_ key: String, forceRefresh: Bool,
               makeTask: (UUID) -> Task<[String: Any], Error>)
        -> Begin {
        lock.lock(); defer { lock.unlock() }
        if !forceRefresh, let entry = entries[key] {
            if entry.expires > Date() {
                // LRU: ヒットしたものを最近使用へ移す
                order.removeAll { $0 == key }
                order.append(key)
                return .hit(entry.json)
            }
            entries[key] = nil
            order.removeAll { $0 == key }
        }
        if !forceRefresh, var inFlight = tasks[key] {
            inFlight.waiters += 1
            tasks[key] = inFlight
            return .join(inFlight.id, inFlight.task)
        }
        // forceRefresh時は取得中があっても合流せず、登録を
        // 新規取得へ差し替える。旧取得は孤児化するが、待って
        // いる呼び出し元はそのまま結果を受け取る
        let id = UUID()
        let task = makeTask(id)
        tasks[key] = (id, task, 1)
        return .owner(id, task)
    }

    /// 待ち手が1人離れた。最後の1人なら取得を止める
    /// （誰も結果を使わない取得を完走させない）。
    /// 完了済み・無効化済み（世代不一致）は何もしない
    func leave(_ key: String, id: UUID) {
        lock.lock()
        guard var inFlight = tasks[key],
              inFlight.id == id else {
            lock.unlock()
            return
        }
        inFlight.waiters -= 1
        if inFlight.waiters > 0 {
            tasks[key] = inFlight
            lock.unlock()
            return
        }
        tasks[key] = nil
        let task = inFlight.task
        lock.unlock()
        task.cancel()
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

    /// 条件に合うキャッシュだけ無効化する（書き込み後の
    /// 選択的無効化）。取得中の登録も外し、書き込み前の
    /// 取得へ後続が合流したり、その完了で古い応答が
    /// キャッシュへ復活したりしないようにする。取得自体は
    /// 止めない（既に待っている呼び出し元は結果を受け取る）
    func invalidate(where matches: (String) -> Bool) {
        lock.lock(); defer { lock.unlock() }
        for key in entries.keys.filter(matches) {
            entries[key] = nil
        }
        order.removeAll { entries[$0] == nil }
        for key in tasks.keys.filter(matches) {
            tasks[key] = nil
        }
    }

    /// 全破棄＋取得中も停止する（ストレージ管理の手動
    /// クリア用。書き込み後はinvalidateを使う）
    func clearAll() {
        lock.lock()
        entries.removeAll()
        order.removeAll()
        let inFlight = tasks.values.map(\.task)
        tasks.removeAll()
        lock.unlock()
        for task in inFlight { task.cancel() }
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
