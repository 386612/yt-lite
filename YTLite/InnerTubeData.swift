import Foundation

/// InnerTube（youtubei/v1）データクライアント。全部非公式、APIキー不要。
///
/// - ホーム: browse FEwhat_to_watch（ゲストでもおすすめ風フィードが返る。
///   Cookie ログイン時は個人向けフィードになる）
/// - 検索: search（continuation で追加読み込み）
/// - 動画ページ: next（詳細・チャンネル・関連・コメント用トークン）
/// - コメント: next + continuation
/// - チャンネル: browse（動画タブ params 付き）
/// - 登録チャンネル / 履歴: browse FEsubscriptions / FEhistory（要Cookie）
///
/// レスポンス形状は YouTube 側の都合で変わるため、パースは防御的に行い、
/// 形が合わない部分は空リスト等に劣化させる（クラッシュさせない）。

struct FeedPage {
    var videos: [VideoItem]
    var continuation: String?
}

struct WatchPage {
    var video: VideoItem?
    var channel: ChannelItem?
    var upNext: [VideoItem]
    var commentsContinuation: String?
}

struct ChannelPage {
    var channel: ChannelItem?
    var videos: [VideoItem]
    var continuation: String?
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
                return "通信エラー: \(message)"
            case .http(let code, let message):
                if let message, !message.isEmpty {
                    return "取得に失敗しました (\(code)): \(message)"
                }
                return "取得に失敗しました (HTTP \(code))"
            case .badResponse:
                return "応答を読み取れませんでした。YouTube側の仕様変更の可能性があります。"
            case .loginRequired:
                return "ログインが必要です。マイページでCookieを設定してください。"
            }
        }
    }

    // MARK: - フィード

    func home(continuation: String? = nil) async throws -> FeedPage {
        try await feed(browseID: "FEwhat_to_watch", continuation: continuation)
    }

    func subscriptions(continuation: String? = nil) async throws -> FeedPage {
        guard Settings.hasCookies else { throw APIError.loginRequired }
        return try await feed(browseID: "FEsubscriptions", continuation: continuation)
    }

    func history(continuation: String? = nil) async throws -> FeedPage {
        guard Settings.hasCookies else { throw APIError.loginRequired }
        return try await feed(browseID: "FEhistory", continuation: continuation)
    }

    private func feed(browseID: String, continuation: String?) async throws -> FeedPage {
        var body: [String: Any] = [:]
        if let continuation {
            body["continuation"] = continuation
        } else {
            body["browseId"] = browseID
        }
        let json = try await post("browse", body: body)
        return FeedPage(videos: ITParse.videos(in: json),
                        continuation: ITParse.feedContinuation(in: json))
    }

    // MARK: - 検索

    /// params は検索フィルタ（例: ライブのみ "EgJAAQ=="）。通常は nil。
    func search(query: String, params: String? = nil,
                continuation: String? = nil) async throws -> FeedPage {
        var body: [String: Any] = [:]
        if let continuation {
            body["continuation"] = continuation
        } else {
            body["query"] = query
            if let params { body["params"] = params }
        }
        let json = try await post("search", body: body)
        return FeedPage(videos: ITParse.videos(in: json),
                        continuation: ITParse.feedContinuation(in: json))
    }

    // MARK: - 動画ページ / コメント

    func watch(videoID: String) async throws -> WatchPage {
        let json = try await post("next", body: ["videoId": videoID])
        return ITParse.watchPage(in: json, videoID: videoID)
    }

    func comments(continuation: String) async throws -> [CommentItem] {
        let json = try await post("next", body: ["continuation": continuation])
        return ITParse.comments(in: json)
    }

    // MARK: - チャンネル

    func channel(id: String, continuation: String? = nil) async throws -> ChannelPage {
        var body: [String: Any] = [:]
        if let continuation {
            body["continuation"] = continuation
        } else {
            body["browseId"] = id
            // 「動画」タブの params
            body["params"] = "EgZ2aWRlb3PyBgQKAjoA"
        }
        var json = try await post("browse", body: body)
        var page = ITParse.channelPage(in: json, channelID: id)
        // 動画タブで取れなければトップ（ホームタブ）で再試行
        if continuation == nil && page.videos.isEmpty {
            json = try await post("browse", body: ["browseId": id])
            let retry = ITParse.channelPage(in: json, channelID: id)
            if !retry.videos.isEmpty || page.channel == nil {
                page = retry
            }
        }
        return page
    }

    // MARK: - 通信

    private static let clientVersion = "2.20241201.00.00"
    private static let userAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.4 Safari/605.1.15"

    private func post(_ endpoint: String, body: [String: Any]) async throws -> [String: Any] {
        guard let url = URL(string: "https://www.youtube.com/youtubei/v1/\(endpoint)") else {
            throw APIError.badResponse
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("1", forHTTPHeaderField: "X-Youtube-Client-Name")
        request.setValue(Self.clientVersion, forHTTPHeaderField: "X-Youtube-Client-Version")
        request.setValue("https://www.youtube.com/", forHTTPHeaderField: "Referer")
        Auth.apply(to: &request)

        var client: [String: Any] = [
            "clientName": "WEB",
            "clientVersion": Self.clientVersion,
            "hl": "ja",
            "gl": "JP",
        ]
        if !Settings.visitorData.isEmpty {
            client["visitorData"] = Settings.visitorData
        }
        var payload = body
        payload["context"] = ["client": client]
        request.httpBody = try? JSONSerialization.data(withJSONObject: payload)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            throw APIError.network(error.localizedDescription)
        }

        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]

        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            let message = ((json?["error"] as? [String: Any])?["message"] as? String)
            throw APIError.http(http.statusCode, message)
        }
        guard let json else { throw APIError.badResponse }

        if let visitor = (json["responseContext"] as? [String: Any])?["visitorData"] as? String,
           !visitor.isEmpty {
            Settings.visitorData = visitor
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
        let best = candidates.max {
            (($0["width"] as? Int) ?? 0) < (($1["width"] as? Int) ?? 0)
        }
        guard var urlText = string(best?["url"]) else { return nil }
        if urlText.hasPrefix("//") { urlText = "https:" + urlText }
        return URL(string: urlText)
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
        walk(node) { d in
            if found == nil, let browse = dict(d["browseEndpoint"]),
               let id = string(browse["browseId"]), id.hasPrefix("UC") {
                found = id
            }
        }
        return found
    }

    // MARK: 動画リスト収集

    static func videos(in json: JDict) -> [VideoItem] {
        var result: [VideoItem] = []
        var seen = Set<String>()
        collectVideos(node: json, into: &result, seen: &seen)
        return result
    }

    private static func collectVideos(node: Any?, into result: inout [VideoItem],
                                      seen: inout Set<String>) {
        if let d = dict(node) {
            for key in ["videoRenderer", "compactVideoRenderer",
                        "gridVideoRenderer", "playlistVideoRenderer"] {
                if let renderer = dict(d[key]) {
                    if let video = parseVideoRenderer(renderer), !seen.contains(video.id) {
                        seen.insert(video.id)
                        result.append(video)
                    }
                    return // レンダラー内部は再帰しない
                }
            }
            if let lockup = dict(d["lockupViewModel"]) {
                if let video = parseLockup(lockup), !seen.contains(video.id) {
                    seen.insert(video.id)
                    result.append(video)
                }
                return
            }
            for value in d.values {
                collectVideos(node: value, into: &result, seen: &seen)
            }
        } else if let a = node as? [Any] {
            for value in a {
                collectVideos(node: value, into: &result, seen: &seen)
            }
        }
    }

    private static func parseVideoRenderer(_ r: JDict) -> VideoItem? {
        guard let videoID = string(r["videoId"]), !videoID.isEmpty else { return nil }
        let title = text(r["title"]) ?? ""
        let ownerNode = r["ownerText"] ?? r["shortBylineText"] ?? r["longBylineText"]
        let channelTitle = text(ownerNode) ?? ""
        let channelID = channelID(in: ownerNode) ?? ""
        let avatarNode = findValue(in: r["channelThumbnailSupportedRenderers"],
                                   key: "thumbnail")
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
            publishedText: text(r["publishedTimeText"]),
            viewCountText: viewText,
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
        let channelTitle = uniqueParts.first ?? ""
        let viewText = uniqueParts.first { $0.contains("回視聴") || $0.contains("視聴中") }
        let publishedText = uniqueParts.first { $0.hasSuffix("前") || $0.contains("配信") }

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
            if let item = dict(d["continuationItemRenderer"]),
               let endpoint = dict(item["continuationEndpoint"]),
               let command = dict(endpoint["continuationCommand"]),
               let t = string(command["token"]) {
                token = t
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

        // 関連動画（secondaryResults 配下を優先、無ければ全体から自分以外）
        var upNext: [VideoItem] = []
        if let secondaryResults = findValue(in: json, key: "secondaryResults") {
            var seen = Set<String>()
            collectVideos(node: secondaryResults, into: &upNext, seen: &seen)
        }
        if upNext.isEmpty {
            upNext = videos(in: json).filter { $0.id != videoID }
        } else {
            upNext = upNext.filter { $0.id != videoID }
        }

        return WatchPage(video: video, channel: channel, upNext: upNext,
                         commentsContinuation: commentsToken(in: json))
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

    private static func parseCommentRenderer(_ r: JDict) -> CommentItem? {
        guard let id = string(r["commentId"]), !id.isEmpty else { return nil }
        return CommentItem(
            id: id,
            authorName: text(r["authorText"]) ?? "",
            authorAvatarURL: imageURL(r["authorThumbnail"]),
            text: text(r["contentText"]) ?? "",
            likeCountText: text(r["voteCount"]),
            publishedText: text(r["publishedTimeText"]),
            replyCount: 0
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
        return ChannelPage(channel: hasChannel ? channel : nil,
                           videos: videos(in: json),
                           continuation: feedContinuation(in: json))
    }
}
