import SwiftUI
import UIKit
import ImageIO
import AVFoundation

/// 曲ごとに「アートワークの黒帯を残す」設定。
/// 既定は黒帯を切り抜く。残す曲だけIDを保存する
enum ArtworkBlackBars {
    private static let key = "ytlite.artworkKeepBlackBarIDs"

    static func keeps(videoID: String) -> Bool {
        let ids = UserDefaults.standard
            .stringArray(forKey: key) ?? []
        return ids.contains(videoID)
    }

    /// 黒帯を検出した曲ID。メニューを黒帯のある
    /// 曲だけに出すための記録
    private static let detectedKey =
        "ytlite.artworkBlackBarDetectedIDs"

    static func detected(videoID: String) -> Bool {
        let ids = UserDefaults.standard
            .stringArray(forKey: detectedKey) ?? []
        return ids.contains(videoID)
    }

    static func setDetected(_ detected: Bool,
                            videoID: String) {
        var ids = UserDefaults.standard
            .stringArray(forKey: detectedKey) ?? []
        ids.removeAll { $0 == videoID }
        if detected { ids.append(videoID) }
        if ids.count > 1000 {
            ids.removeFirst(ids.count - 1000)
        }
        UserDefaults.standard.set(ids, forKey: detectedKey)
    }

    /// オフライン中に切り替えて、保存分の上書きが
    /// まだ済んでいない曲ID
    private static let pendingRewriteKey =
        "ytlite.artworkBlackBarPendingRewriteIDs"

    static var pendingRewriteIDs: [String] {
        UserDefaults.standard
            .stringArray(forKey: pendingRewriteKey) ?? []
    }

    static func setPendingRewrite(_ pending: Bool,
                                  videoID: String) {
        var ids = pendingRewriteIDs
        ids.removeAll { $0 == videoID }
        if pending { ids.append(videoID) }
        UserDefaults.standard.set(
            ids, forKey: pendingRewriteKey)
    }

    static func setKeeps(_ keeps: Bool, videoID: String) {
        var ids = UserDefaults.standard
            .stringArray(forKey: key) ?? []
        ids.removeAll { $0 == videoID }
        if keeps { ids.append(videoID) }
        // 無制限に溜めない。古い順に落とす
        if ids.count > 500 {
            ids.removeFirst(ids.count - 500)
        }
        UserDefaults.standard.set(ids, forKey: key)
    }
}

/// MusicアートワークURLの寸法指定書き換え。
/// 表示（MusicView）・Now Playing・オフライン保存
/// （MusicCacheStore）で同じ取得先を使うため共通化する。
///
/// Musicの画像URLは応答時点で小さい寸法指定になっている
/// （検索の曲行は120px、棚は544px。2026-12-17 VM実測）ため、
/// そのまま表示するとRetinaでぼやける。googleusercontent系は
/// 末尾の寸法指定（=w120-h120-p-l90-rj等）を指定寸法へ
/// 書き換えて取り直す（1080px指定が通ることも実測済み）。
/// ただし動画サムネイル（16:9等、正方形でないもの）のw/hを
/// 両方とも同じ値にすると、サーバーが正方形へ黒帯で埋めた
/// 画像を返し、正方形枠の上下に黒帯が見える。そのため元の
/// 縦横比を保ち、横長なら横幅＝指定寸法、縦長なら高さ＝
/// 指定寸法になるよう比例させ、埋め草指定（p）も外す。
/// 正方形アートワークは従来通り正方形で取る。
/// i.ytimg系は全寸法でmaxresdefaultへ寄せる（256pxでも
/// hqdefaultの4:3黒帯入りを掴まないため。実際の取得先の
/// 振り分けはImageCache／保存側で寸法ごとに行う）
enum MusicArtworkURL {
    static func transform(_ url: URL, size: Int) -> URL {
        guard !url.isFileURL else { return url }
        var text = url.absoluteString
        if text.contains("googleusercontent.com") {
            guard let equal = text.lastIndex(of: "="),
                  !text[text.index(after: equal)...].contains("/")
            else {
                // 縦横比が分からない時は横幅だけ指定し、
                // 正方形への黒帯埋めを起こさせない
                return URL(string: text + "=w\(size)-l90-rj") ?? url
            }
            let head = String(text[...equal])
            let rawParts = text[text.index(after: equal)...]
                .split(separator: "-").map(String.init)
            func dimension(_ key: Character) -> Int? {
                for part in rawParts where part.first == key {
                    let digits = part.dropFirst()
                    if !digits.isEmpty,
                       digits.allSatisfy(\.isNumber) {
                        return Int(digits)
                    }
                }
                return nil
            }
            let originalWidth = dimension("w")
            let originalHeight = dimension("h")
            let isSquare = originalWidth == nil
                || originalHeight == nil
                || originalWidth == originalHeight
            var targetWidth = size
            var targetHeight = size
            if let originalWidth, let originalHeight,
               originalWidth > 0, originalHeight > 0,
               originalWidth != originalHeight {
                if originalWidth > originalHeight {
                    targetHeight = max(
                        1, (size * originalHeight
                            + originalWidth / 2) / originalWidth)
                } else {
                    targetWidth = max(
                        1, (size * originalWidth
                            + originalHeight / 2) / originalHeight)
                }
            }
            let parts = rawParts.compactMap { part -> String? in
                let digits = part.dropFirst()
                guard let first = part.first,
                      "whs".contains(first),
                      !digits.isEmpty,
                      digits.allSatisfy(\.isNumber) else {
                    // 正方形でない画像では黒帯で埋める
                    // 指定（p）を外す
                    return (!isSquare && part == "p") ? nil : part
                }
                switch first {
                case "w": return "w\(targetWidth)"
                case "h": return "h\(targetHeight)"
                default: return "s\(size)"
                }
            }
            return URL(string: head + parts.joined(separator: "-"))
                ?? url
        }
        if text.contains("i.ytimg.com/vi/") {
            for name in ["hqdefault", "mqdefault", "sddefault",
                         "hq720", "default"] {
                if let range = text.range(of: "/\(name).jpg") {
                    text.replaceSubrange(
                        range, with: "/maxresdefault.jpg")
                    if let query = text.firstIndex(of: "?") {
                        text = String(text[..<query])
                    }
                    break
                }
            }
            return URL(string: text) ?? url
        }
        return url
    }
}

extension MusicArtworkURL {
    /// Musicアートワーク候補（表示時・保存時共通）。
    /// 16:9形式だけを使い、256pxはmqdefault先行、
    /// それ以外はmaxresdefault→hq720→mqdefault。
    /// 既知の形式名が無いURLはそのまま1件
    static func candidates(_ url: URL, size: Int) -> [URL] {
        let names = size == 256
            ? ["mqdefault", "hq720", "maxresdefault"]
            : ["maxresdefault", "hq720", "mqdefault"]
        let urls = names.compactMap { name -> URL? in
            for known in ["maxresdefault", "hq720",
                          "mqdefault", "sddefault",
                          "hqdefault", "default"] {
                if url.absoluteString
                    .contains("/\(known).jpg") {
                    return URL(string: url.absoluteString
                        .replacingOccurrences(
                            of: "/\(known).jpg",
                            with: "/\(name).jpg"))
                }
            }
            return nil
        }
        return urls.isEmpty ? [url] : urls
    }

    /// その寸法が無い動画の代替小画像（120x90）か。
    /// includeShortsは表示側だけショート形式も対象にする
    static func isSmallPlaceholder(
        candidate: URL, width: CGFloat,
        includeShorts: Bool) -> Bool {
        let text = candidate.absoluteString
        let targeted = text.contains("maxresdefault")
            || (includeShorts
                && (text.contains("/oar1.jpg")
                    || text.contains("oardefault")))
        return targeted && width < 320
    }
}

/// 画像キャッシュ（AsyncImage はキャッシュが弱く再取得が多いため自前で持つ）
final class ImageCache {
    static let shared = ImageCache()
    // キーはURL＋デコード寸法。小さいカード用に落とした画像と
    // 大きいカード用の画像を別々に持つ（小さい表示で1280pxを
    // デコードしてメモリを浪費しないため）
    private let cache = NSCache<NSString, UIImage>()
    private var inFlight: [String: Task<UIImage?, Never>] = [:]
    /// 取得失敗の負キャッシュ（キー→再試行可能時刻）。
    /// 以前は失敗を覚えず、カードが表示されるたびに最大3候補
    /// （maxres→sd→hq）のリクエストを繰り返していた。
    /// 恒久的失敗（404・代替小画像・デコード失敗）は長く、
    /// 通信エラーは短く抑える
    private var failures: [String: Date] = [:]
    /// 寸法違いの二重保持を避けるための既知寸法一覧。
    /// 大きい寸法があれば小さい表示でも流用し、大きい寸法を
    /// 保存したら小さい寸法の分は捨てる
    private static let knownSizes =
        [128, 256, 258, 360, 480, 512, 544, 640, 720, 1024,
         1080, 1280]
    /// デコード済み画像キャッシュの上限（32MB）
    static let byteLimit = 32 * 1024 * 1024
    private let lock = NSLock()

    private init() {
        cache.countLimit = 200
        cache.totalCostLimit = Self.byteLimit
    }

    /// 画像取得失敗の診断記録用（30秒に1回へ間引く。
    /// 失敗はカード表示のたびに起き得るため）
    private static let diagLock = NSLock()
    private static var lastFailureDiagAt = Date.distantPast
    private static var suppressedFailureCount = 0

    static func recordImageFailure(host: String, size: Int,
                                   candidates: Int,
                                   reason: String) {
        diagLock.lock()
        let shouldRecord =
            Date().timeIntervalSince(lastFailureDiagAt) > 30
        let suppressed = suppressedFailureCount
        if shouldRecord {
            lastFailureDiagAt = Date()
            suppressedFailureCount = 0
        } else {
            suppressedFailureCount += 1
        }
        diagLock.unlock()
        guard shouldRecord else { return }
        Diag.record(
            Diag.data,
            "画像取得失敗: host=\(host) size=\(size)"
                + " 候補\(candidates)件 理由=\(reason)"
                + "（間引き中\(suppressed)件）")
    }

    /// clearの世代。取得中にclearされた画像を、完了時に
    /// キャッシュへ入れ直して復活させないため
    private var generation = 0

    func clear() {
        lock.lock()
        generation += 1
        failures = [:]
        lock.unlock()
        cache.removeAllObjects()
    }

    private func key(_ url: URL, _ maxPixelSize: Int,
                     cropsBlackBars: Bool) -> NSString {
        // 黒帯切り抜き済みと未切り抜きは別画像として持つ
        // （同じURL・寸法をMusic正方形枠と通常表示で
        // 使い回しても、切り抜きが通常表示へ漏れない）
        ("\(url.absoluteString)|\(maxPixelSize)"
            + (cropsBlackBars ? "|crop" : "")) as NSString
    }

    /// Musicアートワークの寸法（再生画面256/544/720/1080、
    /// ミニ512）。正方形枠で使うため、4:3黒帯入りの
    /// sddefault/hqdefaultを掴むと上下に黒帯が見える
    static let musicArtworkSizes: Set<Int> =
        [256, 512, 544, 720, 1080]

    /// 別寸法のキャッシュ流用可否。Music寸法では、カード用に
    /// 取得した4:3黒帯入り（sd/hq由来。通信量節約時や小さい
    /// カード用にmaxresdefaultのキーで入っている）を流用すると
    /// 黒帯が復活するため、その縦横比のものだけ弾いて取り直す。
    /// 正方形アートワーク（1:1）と16:9サムネイルは流用可
    private func reusable(_ image: UIImage,
                          for maxPixelSize: Int,
                          cropsBlackBars: Bool) -> Bool {
        // 切り抜き済みは4:3黒帯入りでも帯が消えているため
        // 縦横比で弾かない
        guard !cropsBlackBars,
              Self.musicArtworkSizes.contains(maxPixelSize),
              image.size.height > 0 else { return true }
        let aspect = image.size.width / image.size.height
        return !(aspect > 1.2 && aspect < 1.45)
    }

    func cached(_ url: URL, maxPixelSize: Int = 1280,
                allowSmaller: Bool = false,
                cropsBlackBars: Bool? = nil) -> UIImage? {
        // 既定はMusicアートワーク寸法だけ黒帯を切り抜く
        // （正方形枠で使う寸法として既に扱っているため）
        let crops = cropsBlackBars
            ?? Self.musicArtworkSizes.contains(maxPixelSize)
        if let hit = cache.object(
            forKey: key(url, maxPixelSize, cropsBlackBars: crops)) {
            return hit
        }
        // 小さい表示で大きい画像が既にあればそれを使う
        // （取り直すより速く、メモリも既に払い済み）。
        // 以前は1280px分だけ見ていたため、720px取得済みでも
        // 480px表示で取り直して寸法違いを二重に持っていた。
        // 要求寸法に一番近い大きい寸法から探す
        for size in Self.knownSizes where size > maxPixelSize {
            if let hit = cache.object(
                forKey: key(url, size, cropsBlackBars: crops)),
               reusable(hit, for: maxPixelSize,
                        cropsBlackBars: crops) {
                return hit
            }
        }
        // 下敷き表示では、カード用に小さい寸法で取得済みの
        // 画像でも即座に出す方が真っ黒よりよい。呼び出し側は
        // 必要なら後から本来の寸法を取り直す
        if allowSmaller {
            for size in Self.knownSizes.reversed()
            where size < maxPixelSize {
                if let hit = cache.object(
                    forKey: key(url, size, cropsBlackBars: crops)),
                   reusable(hit, for: maxPixelSize,
                            cropsBlackBars: crops) {
                    return hit
                }
            }
        }
        return nil
    }

    func image(for url: URL, maxPixelSize: Int = 1280,
               cropsBlackBars: Bool? = nil) async -> UIImage? {
        let crops = cropsBlackBars
            ?? Self.musicArtworkSizes.contains(maxPixelSize)
        if let hit = cached(url, maxPixelSize: maxPixelSize,
                            cropsBlackBars: crops) { return hit }
        let cacheKey = key(url, maxPixelSize,
                           cropsBlackBars: crops) as String
        lock.lock()
        if let retryAfter = failures[cacheKey],
           retryAfter > Date() {
            // 負キャッシュ期間中は表示のたびに再試行しない
            lock.unlock()
            return nil
        }
        if let task = inFlight[cacheKey] {
            lock.unlock()
            return await task.value
        }
        let startGeneration = generation
        let task = Task<UIImage?, Never> {
            // maxresdefault が無い動画（404や120x90の代替画像）では
            // sddefault→hqdefault へ順に落とす
            var urls = [url]
            if url.absoluteString.contains("/oar1.jpg") {
                // ショート開始フレームが無い動画はカバー→横長へ落とす。
                // 置換はファイル名部分だけ（動画IDに同文字列が
                // 含まれても壊さないため）
                for name in ["oardefault", "maxresdefault",
                             "sddefault", "hqdefault"] {
                    if let fallback = URL(string: url.absoluteString
                        .replacingOccurrences(of: "/oar1.jpg",
                                              with: "/\(name).jpg")) {
                        urls.append(fallback)
                    }
                }
            } else if url.absoluteString.contains("/oardefault.jpg") {
                // ショート用縦長サムネイルが無い動画は横長へ落とす
                for name in ["maxresdefault", "sddefault", "hqdefault"] {
                    if let fallback = URL(string: url.absoluteString
                        .replacingOccurrences(of: "/oardefault.jpg",
                                              with: "/\(name).jpg")) {
                        urls.append(fallback)
                    }
                }
            } else if Self.musicArtworkSizes.contains(maxPixelSize),
               url.absoluteString.contains("i.ytimg.com/vi/") {
                // Musicアートワークは全寸法（256/512/544/720/
                // 1080）で16:9の形式だけを使う。4:3黒帯入りの
                // sddefault/hqdefaultへは落とさない（正方形枠で
                // 上下に黒帯が見えるため）。通信量節約や小さい
                // 寸法の都合でhqdefaultへ寄せる下の分岐より
                // 先に判定する。256pxはmqdefault（320x180）で
                // 足りるため大きい形式の取得自体を避け、それ以外は
                // maxresdefault→hq720→mqdefaultの順
                urls = MusicArtworkURL.candidates(
                    url, size: maxPixelSize)
            } else if maxPixelSize <= 480,
               url.absoluteString.contains("maxresdefault"),
               let smaller = URL(string: url.absoluteString
                    .replacingOccurrences(of: "maxresdefault",
                                          with: "hqdefault")) {
                // 小さいカード（横160pt等）は480x360で足りる。
                // maxresdefault（1280x720）の取得自体を避ける
                urls = [smaller]
            } else if Settings.dataSaverEnabled,
               url.absoluteString.contains("maxresdefault"),
               let smaller = URL(string: url.absoluteString
                    .replacingOccurrences(of: "maxresdefault",
                                          with: "hqdefault")) {
                // 通信量節約: 1280x720ではなく480x360で取る
                urls = [smaller]
            } else if url.absoluteString.contains("maxresdefault") {
                // 通常カード等。maxresdefaultが無い動画は
                // sddefault→hqdefaultへ落とす（16:9枠では
                // 黒帯は枠外へ切り抜かれる）。Music寸法は
                // 上の分岐で処理済みでここへは来ない
                for name in ["sddefault", "hqdefault"] {
                    if let fallback = URL(string: url.absoluteString
                        .replacingOccurrences(of: "maxresdefault", with: name)) {
                        urls.append(fallback)
                    }
                }
            }
            var image: UIImage? = nil
            var lastFailure = "候補なし"
            // 負キャッシュの長さ。候補ごとに上書きし、
            // 最後の候補の性質で決める（恒久的失敗は長く、
            // 通信エラーは短く）
            var failureRetry: TimeInterval = 60
            for candidate in urls {
                // オフライン曲の保存済みアートワーク等の
                // ローカルファイルは直接読む（URLSessionの
                // file URL取得に頼らない）
                let data: Data?
                if candidate.isFileURL {
                    data = try? Data(contentsOf: candidate)
                    if data == nil {
                        lastFailure = "ローカルファイル読込失敗"
                        // 後から保存される場合があるため短く
                        failureRetry = 30
                    }
                } else {
                    var request = AppNetwork.request(url: candidate)
                    // オフラインモード中は通信せず、保存済み
                    // キャッシュにある画像だけ表示する
                    request.cachePolicy =
                        Settings.offlineModeEnabled
                        ? .returnCacheDataDontLoad
                        : .returnCacheDataElseLoad
                    do {
                        let (loaded, response) = try await AppNetwork
                            .session.data(for: request)
                        let status = (response as? HTTPURLResponse)?
                            .statusCode
                        if status == 200 {
                            data = loaded
                        } else {
                            data = nil
                            lastFailure = "HTTP \(status ?? -1)"
                            // 404/410はその寸法が無い恒久的失敗
                            failureRetry = (status == 404
                                            || status == 410)
                                ? 600 : 60
                        }
                    } catch {
                        data = nil
                        let nsError = error as NSError
                        lastFailure = "通信エラー "
                            + "\(nsError.domain) \(nsError.code)"
                        // オフラインモード解除後にすぐ取り直せる
                        // よう、負キャッシュは短くする
                        failureRetry =
                            Settings.offlineModeEnabled ? 5 : 30
                    }
                }
                guard let data,
                      let decoded = Self.decode(data, maxPixelSize: maxPixelSize,
                                          cropsBlackBars: crops) else {
                    if data != nil {
                        lastFailure = "デコード失敗"
                        // 途中で切れた取得の可能性もあるため中間
                        failureRetry = 120
                    }
                    continue
                }
                // 代替の小さい画像（120x90）は失敗扱いにして次を試す
                if MusicArtworkURL.isSmallPlaceholder(
                    candidate: candidate,
                    width: decoded.size.width,
                    includeShorts: true) {
                    lastFailure = "代替小画像を棄却"
                        + "（幅\(Int(decoded.size.width))px）"
                    // その寸法が無い動画の代替画像は恒久的
                    failureRetry = 600
                    continue
                }
                image = decoded
                break
            }
            guard let image else {
                // 全候補失敗。負キャッシュに入れ、期間中は
                // 表示のたびの再試行を止める（clearを挟んだ
                // 場合は消去後の再試行を妨げないよう入れない）
                lock.lock()
                if generation == startGeneration {
                    if failures.count > 500 {
                        let now = Date()
                        failures = failures.filter {
                            $0.value > now
                        }
                    }
                    failures[cacheKey] = Date()
                        .addingTimeInterval(failureRetry)
                }
                lock.unlock()
                // 表示側はプレースホルダのまま無言で終わる
                // ため理由を残す（URLは含めない）
                Self.recordImageFailure(
                    host: url.host ?? "?", size: maxPixelSize,
                    candidates: urls.count, reason: lastFailure)
                return nil
            }
            // cost は圧縮後ではなくデコード後の実メモリ量で数える。
            // 以前は data.count（約20KB）で数えていたため上限が
            // ほぼ効かず、デコード済み画像が際限なく溜まっていた
            let cost = (image.cgImage?.bytesPerRow ?? 0)
                * (image.cgImage?.height ?? 0)
            lock.lock()
            if generation == startGeneration {
                failures.removeValue(forKey: cacheKey)
                cache.setObject(
                    image,
                    forKey: key(url, maxPixelSize,
                                cropsBlackBars: crops),
                    cost: max(cost, 1))
                // 小さい寸法の分は大きい寸法で流用できるため
                // 捨て、同じ画像を寸法違いで二重に持たない
                // （大きい寸法が上限で追い出された場合は
                // 次回表示時に取り直す）
                for size in Self.knownSizes
                where size < maxPixelSize {
                    cache.removeObject(
                        forKey: key(url, size,
                                    cropsBlackBars: crops))
                }
            }
            lock.unlock()
            return image
        }
        inFlight[cacheKey] = task
        lock.unlock()
        let result = await task.value
        lock.lock()
        inFlight[cacheKey] = nil
        lock.unlock()
        return result
    }
}

extension ImageCache {
    /// 表示に必要な大きさ（既定は長辺1280px、小さいカードは
    /// 呼び出し側が小さい値を渡す）へ落としてデコードする。
    /// DeArrowサムネイル1280x720やチャンネルバナー等の大きい画像を
    /// 原寸デコードするとメモリとデコード時間を浪費するため。
    /// デコード自体もここ（バックグラウンド）で済ませ、描画時の
    /// メインスレッドデコードによるカクつきを避ける。
    static func decode(_ data: Data,
                       maxPixelSize: Int = 1280,
                       cropsBlackBars: Bool = false) -> UIImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        let image: UIImage?
        if let source = CGImageSourceCreateWithData(data as CFData, nil),
           let cgImage = CGImageSourceCreateThumbnailAtIndex(
               source, 0, options as CFDictionary) {
            image = UIImage(cgImage: cgImage)
        } else if let source = CGImageSourceCreateWithData(
                      data as CFData, nil),
                  let properties = CGImageSourceCopyPropertiesAtIndex(
                      source, 0, nil) as? [CFString: Any],
                  let width = (properties[kCGImagePropertyPixelWidth]
                      as? NSNumber)?.intValue,
                  let height = (properties[
                      kCGImagePropertyPixelHeight]
                      as? NSNumber)?.intValue,
                  max(width, height) <= maxPixelSize {
            // サムネイル生成に失敗した場合の予備。原寸が
            // 上限以下と分かる時だけ読む（大きい画像を
            // 原寸デコードしてメモリを浪費しないため。
            // 上限超・寸法不明は失敗として次の候補へ回す）
            image = UIImage(data: data)
        } else {
            image = nil
        }
        // Musicアートワークは画像自体に上下黒帯が焼き込まれて
        // いる場合がある（正方形指定へのサーバー埋め草、
        // レターボックスMV、旧保存分）。デコード直後に
        // 検出して切り抜き、切り抜き後をキャッシュ／保存する
        guard cropsBlackBars, let image,
              image.imageOrientation == .up,
              let cgImage = image.cgImage,
              let cropped = croppingBlackBars(cgImage)
        else { return image }
        return UIImage(cgImage: cropped, scale: image.scale,
                       orientation: .up)
    }

    /// 上下対称の黒帯（レターボックス）を検出して切り抜く。
    /// 誤検出を避けるため、帯は上下両方にあり、ほぼ対称で、
    /// 各帯が全高の2〜31%、残りが40%以上ある場合だけ切る
    /// （正方形に16:9を埋めた帯は各約21.9%）。
    /// 走査は幅320px以下へ縮めたグレースケールで行い、
    /// デコード済み画像1枚につき1回だけ
    /// 黒帯があるか（切り抜き対象になるか）
    static func hasBlackBars(_ image: UIImage) -> Bool {
        guard image.imageOrientation == .up,
              let cgImage = image.cgImage else { return false }
        return croppingBlackBars(cgImage) != nil
    }

    /// 黒帯を切り抜いた画像。無ければnil
    static func croppingBlackBars(
        _ image: UIImage) -> UIImage? {
        guard image.imageOrientation == .up,
              let cgImage = image.cgImage,
              let cropped = croppingBlackBars(cgImage)
        else { return nil }
        return UIImage(cgImage: cropped, scale: image.scale,
                       orientation: .up)
    }

    private static func croppingBlackBars(
        _ cgImage: CGImage) -> CGImage? {
        let width = cgImage.width
        let height = cgImage.height
        guard width >= 32, height >= 32 else { return nil }
        let scanWidth = min(width, 320)
        let scanHeight = max(
            32, height * scanWidth / width)
        let bytesPerRow = (scanWidth + 15) / 16 * 16
        var pixels = [UInt8](
            repeating: 0, count: bytesPerRow * scanHeight)
        guard let context = CGContext(
            data: &pixels, width: scanWidth, height: scanHeight,
            bitsPerComponent: 8, bytesPerRow: bytesPerRow,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { return nil }
        context.interpolationQuality = .medium
        context.draw(cgImage, in: CGRect(
            x: 0, y: 0, width: scanWidth, height: scanHeight))
        // 輝度16未満の画素が98%以上の行を黒帯とみなす
        func isBlackRow(_ row: Int) -> Bool {
            let base = row * bytesPerRow
            var black = 0
            for x in 0..<scanWidth where pixels[base + x] < 16 {
                black += 1
            }
            return black * 100 >= scanWidth * 98
        }
        var top = 0
        while top < scanHeight, isBlackRow(top) { top += 1 }
        var bottom = 0
        while bottom < scanHeight - top,
              isBlackRow(scanHeight - 1 - bottom) {
            bottom += 1
        }
        let minBar = max(2, scanHeight / 50)
        let maxBar = scanHeight * 31 / 100
        guard top >= minBar, bottom >= minBar,
              top <= maxBar, bottom <= maxBar,
              abs(top - bottom) <= max(2, scanHeight / 100),
              scanHeight - top - bottom >= scanHeight * 2 / 5
        else { return nil }
        // 上下の平均で対称に切り、中心をずらさない
        let bar = Int((Double(top + bottom) / 2
            / Double(scanHeight) * Double(height)).rounded())
        guard bar > 0, height - bar * 2 >= 16 else { return nil }
        return cgImage.cropping(to: CGRect(
            x: 0, y: bar, width: width,
            height: height - bar * 2))
    }
}

/// キャッシュ付き画像ビュー
struct CachedImage: View {
    let url: URL?
    /// デコードする長辺の上限px。小さいカードは表示寸法×3程度を渡す
    var maxPixelSize: Int = 1280
    /// キャッシュ済み画像がある場合は追加取得しない。
    /// 再生開始直後のサムネイル下敷きで、大きい寸法の
    /// 取り直しが初回セグメント取得と競合しないようにする
    var usesCachedImageOnly: Bool = false
    /// falseだとフェードインしない。アバターのように下に
    /// プレースホルダ（頭文字）を敷く表示では、フェード中
    /// それが透けて見えるため即時表示にする
    var fadesIn: Bool = true
    /// 本来の画像が届くまでの代わり（小さい寸法の同一画像）。
    /// 1枚のビューで粗い→綺麗へ差し替えるためのもので、
    /// 2枚重ねにしなくても切替中に空白にならない
    var fallbackURL: URL? = nil
    var fallbackMaxPixelSize: Int = 256
    /// 上下黒帯の切り抜き。nilならMusicアートワーク寸法
    /// （256/512/544/720/1080）だけ有効。通常表示で
    /// 同じ寸法を使う場合はfalseを渡して止める
    var cropsBlackBars: Bool? = nil
    @State private var image: UIImage?
    @State private var loadedURL: URL?

    init(url: URL?, maxPixelSize: Int = 1280,
         usesCachedImageOnly: Bool = false,
         fadesIn: Bool = true,
         fallbackURL: URL? = nil,
         fallbackMaxPixelSize: Int = 256,
         cropsBlackBars: Bool? = nil) {
        self.url = url
        self.maxPixelSize = maxPixelSize
        self.usesCachedImageOnly = usesCachedImageOnly
        self.fadesIn = fadesIn
        self.fallbackURL = fallbackURL
        self.fallbackMaxPixelSize = fallbackMaxPixelSize
        self.cropsBlackBars = cropsBlackBars
        // キャッシュ済みなら初回描画から出す。task開始後に
        // 入れると、再生開始直後の下敷きが一瞬真っ黒になる。
        // カード用に小さい寸法で取得済みの場合もそれを使う
        let cached = url.flatMap {
            ImageCache.shared.cached(
                $0, maxPixelSize: maxPixelSize,
                allowSmaller: true,
                cropsBlackBars: cropsBlackBars)
        } ?? fallbackURL.flatMap {
            ImageCache.shared.cached(
                $0, maxPixelSize: fallbackMaxPixelSize,
                allowSmaller: true,
                cropsBlackBars: cropsBlackBars)
        }
        _image = State(initialValue: cached)
        _loadedURL = State(initialValue: cached == nil ? nil : url)
    }

    var body: some View {
        // ビューが作り直されて@Stateが空でも、キャッシュ済みなら
        // task開始を待たず初回描画から出す（プレースホルダが
        // 一瞬見えるのを防ぐ）
        let displayed = (loadedURL == url ? image : nil)
            ?? url.flatMap {
                ImageCache.shared.cached(
                    $0, maxPixelSize: maxPixelSize,
                    allowSmaller: true,
                    cropsBlackBars: cropsBlackBars)
            }
            ?? fallbackURL.flatMap {
                ImageCache.shared.cached(
                    $0, maxPixelSize: fallbackMaxPixelSize,
                    allowSmaller: true,
                    cropsBlackBars: cropsBlackBars)
            }
        Group {
            if let displayed {
                Image(uiImage: displayed).resizable().aspectRatio(contentMode: .fill)
                    // フェード無効時は挿入トランジションも付けない。
                    // 親のアニメーション（選択時のリスト差分等）に
                    // 乗ると、即時表示のはずの画像が一瞬半透明になり
                    // 下のプレースホルダが透けて見えていた
                    .transition(fadesIn ? .opacity : .identity)
            } else {
                Color.clear
            }
        }
        .animation(fadesIn ? .easeOut(duration: 0.25) : nil,
                   value: displayed != nil)
        .task(id: url) {
            guard let url else {
                image = nil
                loadedURL = nil
                return
            }
            if let hit = ImageCache.shared.cached(
                url, maxPixelSize: maxPixelSize,
                cropsBlackBars: cropsBlackBars) {
                image = hit
                loadedURL = url
                return
            }
            // 小さい寸法の取得済み画像があれば先に出し、
            // 本来の寸法は後から差し替える
            if let smaller = ImageCache.shared.cached(
                url, maxPixelSize: maxPixelSize,
                allowSmaller: true,
                cropsBlackBars: cropsBlackBars) {
                image = smaller
                loadedURL = url
                if usesCachedImageOnly { return }
            } else if let fallbackURL,
                      let fallback = ImageCache.shared.cached(
                        fallbackURL,
                        maxPixelSize: fallbackMaxPixelSize,
                        allowSmaller: true,
                        cropsBlackBars: cropsBlackBars) {
                // 代わり（小さい寸法）を先に出し、本来の寸法は
                // 後から同じ1枚の中で差し替える
                image = fallback
                loadedURL = url
                if usesCachedImageOnly { return }
            } else {
                if loadedURL != url {
                    image = nil
                    loadedURL = nil
                }
                // 代わりも未取得なら先に小さい方を取りに行く
                // （大きい方の取得待ちで空白にしない）
                if let fallbackURL, !usesCachedImageOnly {
                    let fallback = await ImageCache.shared.image(
                        for: fallbackURL,
                        maxPixelSize: fallbackMaxPixelSize,
                        cropsBlackBars: cropsBlackBars)
                    guard !Task.isCancelled else { return }
                    if let fallback {
                        image = fallback
                        loadedURL = url
                    }
                }
            }
            // キャッシュ済みだけ使う下敷きでは、未取得でも
            // 取りに行かない（再生開始直後のセグメント取得と
            // 競合させないための指定で、未取得時は黒のまま）
            guard !usesCachedImageOnly else { return }
            let fetched = await ImageCache.shared.image(
                for: url, maxPixelSize: maxPixelSize,
                cropsBlackBars: cropsBlackBars)
            guard !Task.isCancelled, let fetched else { return }
            image = fetched
            loadedURL = url
        }
    }
}

/// コメント添付（GIF／画像）の表示。CachedImageは
/// 静止画デコードのためアニメーションが止まるので、
/// フレームを展開してUIImageViewで再生する。
/// 負荷配慮：表示幅約220ptに合わせ長辺440pxで
/// デコード、フレームは最大240枚へ間引き、画面外では
/// アニメーションを止め、取得は行が表示された時だけ
/// （通信量節約時はタップするまで取得しない）。
/// 形式が動画（mp4等）の場合は無音ループ再生に落とす
struct CommentAttachmentImageView: View {
    let url: URL
    var aspectRatio: Double? = nil
    var maxWidth: CGFloat = 220
    /// 通常タップ時（取得・再試行でない時）
    var onTap: (() -> Void)? = nil
    @State private var image: UIImage?
    @State private var isVideo = false
    @State private var failed = false
    @State private var visible = false
    @Environment(\.scenePhase) private var scenePhase
    @State private var userRequested = false
    @State private var retryToken = 0

    /// 220×260ptの枠に収まる表示寸法。縦横比が
    /// 分からない時は4:3で枠を確保し、跳びを防ぐ
    private var displaySize: CGSize {
        let ratio = min(max(aspectRatio ?? 4.0 / 3.0, 0.4), 3.0)
        var width = maxWidth
        var height = width / ratio
        if height > 260 {
            height = 260
            width = height * ratio
        }
        return CGSize(width: width, height: max(height, 60))
    }

    /// 画面外に加え、バックグラウンド再生で
    /// アプリが生きている間も止める
    private var shouldAnimate: Bool {
        visible && scenePhase == .active
    }

    private var needsTapToLoad: Bool {
        Settings.dataSaverEnabled && !userRequested
            && image == nil && !isVideo
    }

    var body: some View {
        Group {
            if isVideo {
                CommentAttachmentVideoView(
                    url: url, playing: shouldAnimate)
            } else if let image {
                AnimatedUIImageView(
                    image: image, animating: shouldAnimate)
            } else {
                ZStack {
                    YTColor.surface
                    Image(systemName: failed
                          ? "photo.badge.exclamationmark"
                          : needsTapToLoad
                          ? "play.circle" : "photo")
                        .font(.title3)
                        .foregroundColor(YTColor.secondaryText)
                }
            }
        }
        .frame(width: displaySize.width,
               height: displaySize.height)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .contentShape(Rectangle())
        .onTapGesture {
            if needsTapToLoad {
                userRequested = true
            } else if failed {
                failed = false
                retryToken += 1
            } else {
                onTap?()
            }
        }
        .onAppear { visible = true }
        .onDisappear { visible = false }
        .task(id: "\(url.absoluteString)|\(retryToken)"
              + "|\(userRequested)") {
            await load()
        }
        .accessibilityLabel("GIF")
    }

    private func load() async {
        if image != nil || isVideo || needsTapToLoad {
            return
        }
        // 拡張子で動画と分かるものは取得せず直接再生
        if ["mp4", "mov", "m4v"].contains(
            url.pathExtension.lowercased()) {
            isVideo = true
            return
        }
        if let hit = Self.cache.object(
            forKey: url.absoluteString as NSString) {
            image = hit
            return
        }
        var request = AppNetwork.request(url: url)
        request.cachePolicy = Settings.offlineModeEnabled
            ? .returnCacheDataDontLoad
            : .returnCacheDataElseLoad
        guard let (data, response) = try? await AppNetwork
            .session.data(for: request),
              (response as? HTTPURLResponse)?
                .statusCode == 200,
              !Task.isCancelled
        else {
            if !Task.isCancelled { failed = true }
            return
        }
        // 巨大な添付でメモリを圧迫しない上限
        guard data.count <= 16 * 1024 * 1024 else {
            failed = true
            return
        }
        // 拡張子なしで動画が来た場合（ftypボックス）
        if data.count > 12,
           String(bytes: data[4..<8],
                  encoding: .ascii) == "ftyp" {
            isVideo = true
            return
        }
        let decoded = await Task.detached(
            priority: .utility) {
            Self.decodeAnimated(data, maxPixelSize: 440)
        }.value
        guard !Task.isCancelled else { return }
        guard let decoded else {
            failed = true
            return
        }
        let cost = (decoded.images ?? [decoded])
            .reduce(0) {
                $0 + ($1.cgImage?.bytesPerRow ?? 0)
                    * ($1.cgImage?.height ?? 0)
            }
        Self.cache.setObject(
            decoded, forKey: url.absoluteString as NSString,
            cost: max(cost, 1))
        image = decoded
    }

    /// デコード済みアニメーションのキャッシュ。
    /// フレーム展開後の実メモリで数え、48MB上限
    private static let cache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 16
        cache.totalCostLimit = 48 * 1024 * 1024
        return cache
    }()

    /// GIF／アニメーションWebP／APNGをフレーム展開する。
    /// 240枚を超えるものは間引いて総再生時間を保つ
    private static func decodeAnimated(
        _ data: Data, maxPixelSize: Int) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(
            data as CFData, nil) else { return nil }
        let count = CGImageSourceGetCount(source)
        guard count > 1 else {
            return ImageCache.decode(
                data, maxPixelSize: maxPixelSize)
        }
        let stride = max(1, (count + 239) / 240)
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        var frames: [UIImage] = []
        var duration = 0.0
        for index in Swift.stride(
            from: 0, to: count, by: stride) {
            guard let cgImage =
                CGImageSourceCreateThumbnailAtIndex(
                    source, index, options as CFDictionary)
            else { continue }
            frames.append(UIImage(cgImage: cgImage))
            // 間隔は形式ごとの辞書に入る。GIFだけ見ると
            // アニメーションWebP（コメント添付の実体）が
            // 常に既定0.1秒＝10fps固定になる
            var delay = 0.1
            if let properties =
                CGImageSourceCopyPropertiesAtIndex(
                    source, index, nil) as NSDictionary? {
                let specs: [(CFString, CFString, CFString)] = [
                    (kCGImagePropertyGIFDictionary,
                     kCGImagePropertyGIFUnclampedDelayTime,
                     kCGImagePropertyGIFDelayTime),
                    (kCGImagePropertyWebPDictionary,
                     kCGImagePropertyWebPUnclampedDelayTime,
                     kCGImagePropertyWebPDelayTime),
                    (kCGImagePropertyPNGDictionary,
                     kCGImagePropertyAPNGUnclampedDelayTime,
                     kCGImagePropertyAPNGDelayTime),
                ]
                for (dictKey, unclampedKey, delayKey) in specs {
                    guard let dict = properties.object(
                        forKey: dictKey) as? NSDictionary
                    else { continue }
                    if let value = (dict.object(
                        forKey: unclampedKey) as? NSNumber)?
                        .doubleValue
                        ?? (dict.object(forKey: delayKey)
                            as? NSNumber)?.doubleValue {
                        delay = value
                        break
                    }
                }
            }
            duration += min(max(delay, 0.02), 2.0)
                * Double(stride)
        }
        guard frames.count > 1 else {
            return frames.first ?? ImageCache.decode(
                data, maxPixelSize: maxPixelSize)
        }
        return UIImage.animatedImage(
            with: frames, duration: max(duration, 0.1))
    }
}

/// アニメーションUIImageの表示。画面外では止める
private struct AnimatedUIImageView: UIViewRepresentable {
    let image: UIImage
    let animating: Bool

    final class Coordinator {
        var timer: Timer?
        var index = 0
        var frames: [UIImage] = []
        var interval: TimeInterval = 0.1
        func stop() { timer?.invalidate(); timer = nil }
    }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIImageView {
        let view = UIImageView()
        view.contentMode = .scaleAspectFill
        view.clipsToBounds = true
        setup(view, context.coordinator)
        return view
    }

    func updateUIView(_ view: UIImageView,
                      context: Context) {
        if context.coordinator.frames.first !== image.images?.first
            && view.image !== image {
            setup(view, context.coordinator)
            return
        }
        if animating {
            start(view, context.coordinator)
        } else {
            context.coordinator.stop()
        }
    }

    static func dismantleUIView(
        _ view: UIImageView, coordinator: Coordinator) {
        coordinator.stop()
    }

    private func setup(_ view: UIImageView,
                       _ coordinator: Coordinator) {
        coordinator.stop()
        coordinator.frames = image.images ?? [image]
        coordinator.index = 0
        let count = max(coordinator.frames.count, 1)
        coordinator.interval = image.duration > 0
            ? image.duration / Double(count) : 0.1
        view.image = coordinator.frames.first
        if animating { start(view, coordinator) }
    }

    private func start(_ view: UIImageView,
                       _ coordinator: Coordinator) {
        guard coordinator.timer == nil,
              coordinator.frames.count > 1 else { return }
        let timer = Timer(
            timeInterval: coordinator.interval,
            repeats: true) { [weak view, weak coordinator] _ in
            guard let view, let coordinator else { return }
            coordinator.index =
                (coordinator.index + 1)
                % coordinator.frames.count
            view.image =
                coordinator.frames[coordinator.index]
        }
        RunLoop.main.add(timer, forMode: .common)
        coordinator.timer = timer
    }
}

/// 動画形式の添付を無音ループ再生する。画面外では止める
private struct CommentAttachmentVideoView:
    UIViewRepresentable {
    let url: URL
    let playing: Bool

    final class Coordinator {
        var player: AVPlayer?
        var observer: NSObjectProtocol?
        var shouldPlay = false
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        view.clipsToBounds = true
        let player = AVPlayer(url: url)
        player.isMuted = true
        player.actionAtItemEnd = .none
        context.coordinator.player = player
        context.coordinator.shouldPlay = playing
        context.coordinator.observer =
            NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime,
                object: player.currentItem, queue: .main) {
                    [weak player,
                     weak coordinator = context.coordinator] _ in
                    player?.seek(to: .zero)
                    if coordinator?.shouldPlay == true {
                        player?.play()
                    }
                }
        let layer = AVPlayerLayer(player: player)
        layer.videoGravity = .resizeAspectFill
        // CALayer.autoresizingMaskはiOS不可。
        // サイズ追従はupdateUIViewのframe設定で行う
        layer.frame = view.bounds
        view.layer.addSublayer(layer)
        if playing { player.play() }
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        view.layer.sublayers?.first?.frame = view.bounds
        guard let player = context.coordinator.player
        else { return }
        context.coordinator.shouldPlay = playing
        if playing {
            if player.timeControlStatus != .playing {
                player.play()
            }
        } else {
            player.pause()
        }
    }

    static func dismantleUIView(
        _ view: UIView, coordinator: Coordinator) {
        coordinator.player?.pause()
        if let observer = coordinator.observer {
            NotificationCenter.default
                .removeObserver(observer)
        }
        coordinator.player = nil
    }
}

/// チャンネルID→アバターURLの解決とキャッシュ（tile形式はアバターを持たないため）
/// URLはUserDefaultsに永続化し、再起動後も即表示。取得は同時4件まで並列。
/// 失敗は再起動まで固定せず、一定時間後に再試行できる。
/// 上限トリムは任意順でなく最近使った順（LRU）で落とす
@MainActor
final class AvatarStore: ObservableObject {
    static let shared = AvatarStore()
    @Published private(set) var urls: [String: URL] = [:]
    /// 動画ID→チャンネルID（tile形式等でchannelIDが取れなかった動画用、永続化）
    @Published private(set) var channelIDByVideo: [String: String] = [:]
    /// 動画ID→チャンネル名（ショート項目は名前を持たないため、永続化）
    @Published private(set) var channelTitleByVideo: [String: String] = [:]
    /// 解決失敗の時刻。再試行はfailureRetryInterval経過後
    /// （以前は試行済み固定で再起動まで空白のままだった）
    private var failedAt: [String: Date] = [:]
    private var failedVideosAt: [String: Date] = [:]
    private static let failureRetryInterval: TimeInterval = 300
    /// LRU順（古い順）。上限トリムで先頭から落とす。
    /// urls分は永続化し、再起動後も順序を保つ
    private var urlOrder: [String] = []
    private var videoOrder: [String] = []
    /// 取得中（キュー待ち含む）。完了待ちのカードを個別に起こすため
    private var pending = Set<String>()
    private var pendingVideos = Set<String>()
    private var avatarWaiters: [String: [CheckedContinuation<URL?, Never>]] = [:]
    private var videoWaiters: [String: [CheckedContinuation<String?, Never>]] = [:]
    private var queue: [String] = []
    private var activeCount = 0
    /// 動画→チャンネル解決（oEmbed＋resolve_urlの2リクエスト）も
    /// 無制限並列にせず同じ上限でキューする
    private var videoQueue: [String] = []
    private var activeVideoCount = 0
    private let maxConcurrent = 4
    private var persistTask: Task<Void, Never>?
    /// clearAllの世代。取得中の結果を消去後に書き戻して
    /// 復活させたり、消去後の新しい待ち手を古い結果で
    /// 起こしたりしないため
    private var generation = 0
    /// 保持件数の上限（永続化分も同じ）
    private static let entryLimit = 1000
    /// 失敗記録の上限。超えたら古い分を捨て、その分は
    /// 次回表示時に再試行できるようにする
    private static let failureLimit = 2000
    /// 取得待ちキューの上限。超えた分は記録せず、
    /// 次回表示時のrequestで取り直す
    private static let queueLimit = 200
    /// 解決失敗の診断記録の間引き用
    private var lastDiagAt = Date.distantPast
    private var suppressedDiagCount = 0
    private let api = InnerTubeData()
    private static let defaultsKey = "ytlite.avatarURLs"

    private static let videoChannelKey = "ytlite.videoChannelIDs"
    private static let videoChannelTitleKey = "ytlite.videoChannelTitles"
    private static let urlOrderKey = "ytlite.avatarURLOrder"

    init() {
        // 旧版で上限を超えて保存されていた分も読み込み時に収める。
        // LRU順が保存されていれば新しい方を残す
        if let saved = UserDefaults.standard.dictionary(forKey: Self.defaultsKey)
            as? [String: String] {
            let all = saved.compactMapValues { URL(string: $0) }
            let savedOrder = UserDefaults.standard
                .stringArray(forKey: Self.urlOrderKey) ?? []
            var order = savedOrder.filter { all[$0] != nil }
            let known = Set(order)
            order += all.keys.filter { !known.contains($0) }
            if order.count > Self.entryLimit {
                order = Array(order.suffix(Self.entryLimit))
            }
            urlOrder = order
            urls = Dictionary(
                uniqueKeysWithValues: order.compactMap { id in
                    all[id].map { (id, $0) }
                })
        }
        if let saved = UserDefaults.standard.dictionary(forKey: Self.videoChannelKey)
            as? [String: String] {
            channelIDByVideo = Dictionary(
                uniqueKeysWithValues: saved
                    .prefix(Self.entryLimit)
                    .map { ($0.key, $0.value) })
            videoOrder = Array(channelIDByVideo.keys)
        }
        if let saved = UserDefaults.standard.dictionary(
            forKey: Self.videoChannelTitleKey) as? [String: String] {
            channelTitleByVideo = Dictionary(
                uniqueKeysWithValues: saved
                    .prefix(Self.entryLimit)
                    .map { ($0.key, $0.value) })
        }
    }

    /// LRU順の末尾（最新）へ移す
    private func touchURL(_ channelID: String) {
        if let index = urlOrder.firstIndex(of: channelID) {
            urlOrder.remove(at: index)
        }
        urlOrder.append(channelID)
    }

    private func touchVideo(_ videoID: String) {
        if let index = videoOrder.firstIndex(of: videoID) {
            videoOrder.remove(at: index)
        }
        videoOrder.append(videoID)
    }

    /// 新規キーを入れる前に上限内へ収める。落とすのは
    /// 最も長く使われていない分（LRU）から。落とした分は
    /// 次回表示時に取り直せる（失敗記録は成功分には無い）
    private func trimURLsForInsert(_ channelID: String) {
        guard urls[channelID] == nil else { return }
        while urls.count >= Self.entryLimit,
              let evict = urlOrder.first(where: {
                  urls[$0] != nil && !pending.contains($0)
              }) ?? urls.keys.first(where: {
                  !pending.contains($0)
              }) {
            urls.removeValue(forKey: evict)
            urlOrder.removeAll { $0 == evict }
        }
    }

    private func trimVideoMapsForInsert(_ videoID: String) {
        if channelIDByVideo[videoID] == nil {
            while channelIDByVideo.count >= Self.entryLimit,
                  let evict = videoOrder.first(where: {
                      channelIDByVideo[$0] != nil
                          && !pendingVideos.contains($0)
                  }) ?? channelIDByVideo.keys.first(where: {
                      !pendingVideos.contains($0)
                  }) {
                channelIDByVideo.removeValue(forKey: evict)
                channelTitleByVideo.removeValue(forKey: evict)
                videoOrder.removeAll { $0 == evict }
            }
        }
        while channelTitleByVideo.count >= Self.entryLimit,
              let evict = videoOrder.first(where: {
                  channelTitleByVideo[$0] != nil
              }) ?? channelTitleByVideo.keys.first {
            channelTitleByVideo.removeValue(forKey: evict)
        }
    }

    /// 解決失敗は一定時間後に再試行できる。理由を診断へ
    /// 残すが、フィード表示で連続し得るため30秒に1回へ間引く
    private func recordAvatarFailure(_ reason: String) {
        guard Date().timeIntervalSince(lastDiagAt) > 30 else {
            suppressedDiagCount += 1
            return
        }
        Diag.record(
            Diag.data,
            "\(reason)（\(Int(Self.failureRetryInterval))秒後に"
                + "再試行可、間引き中\(suppressedDiagCount)件）")
        lastDiagAt = Date()
        suppressedDiagCount = 0
    }

    /// 既に分かっているアバターURLを種付けする。
    /// FEchannels（登録チャンネル一覧）の応答にはアバターが
    /// 含まれているのに、種付けされず表示のたびに
    /// チャンネルbrowse（約25KB/件）をしていた分を止める。
    /// 呼び出し側が一覧取得のたびに渡す想定
    func seed(_ pairs: [(channelID: String, avatarURL: URL)]) {
        var changed = false
        for pair in pairs
        where ITParse.isValidChannelID(pair.channelID) {
            let url = smallAvatarURL(pair.avatarURL)
                ?? pair.avatarURL
            if urls[pair.channelID] != url {
                trimURLsForInsert(pair.channelID)
                urls[pair.channelID] = url
                changed = true
            }
            touchURL(pair.channelID)
            failedAt.removeValue(forKey: pair.channelID)
            let waiters = avatarWaiters
                .removeValue(forKey: pair.channelID) ?? []
            for waiter in waiters {
                waiter.resume(returning: url)
            }
        }
        if changed { schedulePersist() }
    }

    /// 既に分かっている動画→チャンネル対応を種付けする。
    /// チャンネルホームの棚など、取得済み応答に含まれる
    /// 対応を流用し、後からカード表示で解決し直す
    /// （oEmbed＋resolve_url）のを止める
    func seedVideoChannels(
        _ items: [(videoID: String, channelID: String,
                   channelTitle: String)]
    ) {
        var changed = false
        for item in items
        where ITParse.isValidChannelID(item.channelID)
            && !item.videoID.isEmpty {
            if channelIDByVideo[item.videoID] != item.channelID {
                trimVideoMapsForInsert(item.videoID)
                channelIDByVideo[item.videoID] = item.channelID
                changed = true
            }
            if !item.channelTitle.isEmpty,
               channelTitleByVideo[item.videoID]
                   != item.channelTitle {
                trimVideoMapsForInsert(item.videoID)
                channelTitleByVideo[item.videoID] =
                    item.channelTitle
                changed = true
            }
            touchVideo(item.videoID)
            failedVideosAt.removeValue(forKey: item.videoID)
            let waiters = videoWaiters
                .removeValue(forKey: item.videoID) ?? []
            for waiter in waiters {
                waiter.resume(returning: item.channelID)
            }
        }
        if changed { schedulePersist() }
    }

    /// 取得済み動画一覧からアバターと動画→チャンネル対応を
    /// 種付けする。ホーム・検索・登録フィード等、応答に
    /// 既に含まれている情報を捨てずに流用するため
    func seedFromVideos(_ videos: [VideoItem]) {
        seed(videos.compactMap { video in
            video.channelAvatarURL.map {
                (channelID: video.channelID, avatarURL: $0)
            }
        })
        // コラボレーター全員分も種付け（後で単独カードに
        // 出た時に取り直さない）
        seed(videos.flatMap { video -> [(channelID: String, avatarURL: URL)] in
            (video.collaborators ?? []).compactMap { collab in
                collab.avatarURL.map {
                    (channelID: collab.id, avatarURL: $0)
                }
            }
        })
        seedVideoChannels(videos.compactMap { video in
            video.channelID.isEmpty
                ? nil
                : (videoID: video.id,
                   channelID: video.channelID,
                   channelTitle: video.channelTitle)
        })
    }

    /// 取得済みチャンネル一覧からアバターを種付けする
    /// （登録チャンネル一覧・検索のチャンネル結果など）
    func seedFromChannels(_ channels: [ChannelItem]) {
        seed(channels.compactMap { channel in
            channel.avatarURL.map {
                (channelID: channel.id, avatarURL: $0)
            }
        })
    }

    /// カード用: channelIDが空なら動画IDから解決してアバターまで取る
    func request(videoID: String, channelID: String) {
        Task { _ = await resolveChannel(videoID: videoID, channelID: channelID) }
    }

    struct ResolvedChannel {
        var channelID: String
        var avatarURL: URL?
    }

    /// カードが個別に待てる解決API。
    /// 以前はカードがストア全体（@Published辞書）を購読していたため、
    /// アバターが1件届くたび表示中の全カードが再描画されていた。
    /// ここで待てば、届いたカードだけが更新される。
    func resolveChannel(videoID: String, channelID: String) async -> ResolvedChannel? {
        let resolvedID: String?
        if ITParse.isValidChannelID(channelID) {
            resolvedID = channelID
        } else if let known = channelIDByVideo[videoID] {
            touchVideo(videoID)
            resolvedID = known
        } else {
            resolvedID = await channelIDAwait(videoID: videoID)
        }
        guard let resolvedID else { return nil }
        let url = await avatarURLAwait(resolvedID)
        return ResolvedChannel(channelID: resolvedID, avatarURL: url)
    }

    private func channelIDAwait(videoID: String) async -> String? {
        if let known = channelIDByVideo[videoID] {
            touchVideo(videoID)
            return known
        }
        if pendingVideos.contains(videoID) {
            return await withCheckedContinuation { continuation in
                videoWaiters[videoID, default: []].append(continuation)
            }
        }
        // 前回失敗から一定時間は再試行しない（過ぎれば再試行可）
        if let failed = failedVideosAt[videoID],
           Date().timeIntervalSince(failed)
               < Self.failureRetryInterval {
            return nil
        }
        // キュー溢れ分は記録せず、次回表示時に取り直す
        guard videoQueue.count < Self.queueLimit else { return nil }
        pendingVideos.insert(videoID)
        videoQueue.append(videoID)
        // 待ち手を先に登録してから開始する（開始直後の完了で
        // 起こし漏らさないため）
        return await withCheckedContinuation { continuation in
            videoWaiters[videoID, default: []].append(continuation)
            pumpVideos()
        }
    }

    /// 動画→チャンネル解決の並列上限付き実行。
    /// 以前はカードごとに無制限並列でoEmbed＋resolve_urlの
    /// 2リクエストを出していた
    private func pumpVideos() {
        while activeVideoCount < maxConcurrent,
              !videoQueue.isEmpty {
            let videoID = videoQueue.removeFirst()
            activeVideoCount += 1
            let startGeneration = generation
            Task {
                let (info, failure) =
                    await api.channelInfoDetailed(forVideo: videoID)
                activeVideoCount -= 1
                // clearAllを挟んだら結果を書き戻さない。
                // 待ち手はclearAll側で起こし済みで、消去後に
                // 付いた新しい待ち手は新しい取得が起こす
                if generation == startGeneration {
                    pendingVideos.remove(videoID)
                    if let info {
                        failedVideosAt.removeValue(forKey: videoID)
                        trimVideoMapsForInsert(videoID)
                        channelIDByVideo[videoID] = info.channelID
                        if !info.channelTitle.isEmpty {
                            channelTitleByVideo[videoID] =
                                info.channelTitle
                        }
                        touchVideo(videoID)
                        schedulePersist()
                    } else {
                        if failedVideosAt.count
                            >= Self.failureLimit {
                            failedVideosAt = [:]
                        }
                        failedVideosAt[videoID] = Date()
                        recordAvatarFailure(
                            "動画→チャンネル解決失敗"
                            + "（\(videoID)"
                            + (failure.map { "、\($0)" } ?? "")
                            + "）")
                    }
                    let waiters = videoWaiters
                        .removeValue(forKey: videoID) ?? []
                    for waiter in waiters {
                        waiter.resume(
                            returning: info?.channelID)
                    }
                }
                pumpVideos()
            }
        }
    }

    private func avatarURLAwait(_ channelID: String) async -> URL? {
        if let url = urls[channelID] {
            touchURL(channelID)
            return url
        }
        request(channelID)
        guard pending.contains(channelID) else { return nil }
        return await withCheckedContinuation { continuation in
            avatarWaiters[channelID, default: []].append(continuation)
        }
    }

    func resolvedChannelID(videoID: String, channelID: String) -> String {
        ITParse.isValidChannelID(channelID)
            ? channelID : (channelIDByVideo[videoID] ?? "")
    }

    func avatarURL(for channelID: String) -> URL? {
        urls[channelID]
    }

    /// ストレージ管理用: 解決済みアバター／チャンネルの記録を消す
    func clearAll() {
        persistTask?.cancel()
        generation += 1
        urls = [:]
        channelIDByVideo = [:]
        channelTitleByVideo = [:]
        failedAt = [:]
        failedVideosAt = [:]
        urlOrder = []
        videoOrder = []
        // 取得待ち・待ち手も解除する。待ち手を起こさないと
        // カード側のawaitが終わらないまま残る。取得中の
        // 通信自体は止められないが、世代が変わるため
        // 完了しても書き戻されない
        queue = []
        videoQueue = []
        pending = []
        pendingVideos = []
        let avatarWaiters = self.avatarWaiters
        self.avatarWaiters = [:]
        for waiters in avatarWaiters.values {
            for waiter in waiters { waiter.resume(returning: nil) }
        }
        let videoWaiters = self.videoWaiters
        self.videoWaiters = [:]
        for waiters in videoWaiters.values {
            for waiter in waiters { waiter.resume(returning: nil) }
        }
        UserDefaults.standard.removeObject(forKey: Self.defaultsKey)
        UserDefaults.standard.removeObject(forKey: Self.urlOrderKey)
        UserDefaults.standard.removeObject(forKey: Self.videoChannelKey)
        UserDefaults.standard.removeObject(forKey: Self.videoChannelTitleKey)
    }

    func channelTitle(videoID: String) -> String {
        channelTitleByVideo[videoID] ?? ""
    }

    func request(_ channelID: String) {
        guard ITParse.isValidChannelID(channelID) else { return }
        if urls[channelID] != nil {
            // 表示された分はLRU順を更新する（onAppear経由）
            touchURL(channelID)
            return
        }
        guard !pending.contains(channelID),
              queue.count < Self.queueLimit else { return }
        // 前回失敗から一定時間は再試行しない
        if let failed = failedAt[channelID],
           Date().timeIntervalSince(failed)
               < Self.failureRetryInterval {
            return
        }
        pending.insert(channelID)
        queue.append(channelID)
        pump()
    }

    func requestAll(_ channelIDs: [String]) {
        // 先頭だけ先読み（残りはカード表示時の request で取る）。
        // 画面に見えるのは数枚なので先読みは6件まで。通信量節約時は
        // 先読み自体をしない（表示されたカード分だけ取る）
        guard !Settings.dataSaverEnabled else { return }
        var seen = Set<String>()
        var count = 0
        for id in channelIDs {
            guard count < 6 else { break }
            guard ITParse.isValidChannelID(id), urls[id] == nil,
                  !pending.contains(id), seen.insert(id).inserted
            else { continue }
            request(id)
            count += 1
        }
    }

    private func pump() {
        while activeCount < maxConcurrent, !queue.isEmpty {
            let channelID = queue.removeFirst()
            activeCount += 1
            let startGeneration = generation
            Task {
                let url = await api.channelAvatar(id: channelID)
                activeCount -= 1
                // clearAllを挟んだら結果を書き戻さず、
                // 消去後の新しい待ち手も起こさない
                // （並列枠の解放と次の開始だけ行う）
                if generation == startGeneration {
                    pending.remove(channelID)
                    if let url {
                        failedAt.removeValue(forKey: channelID)
                        trimURLsForInsert(channelID)
                        urls[channelID] = url
                        touchURL(channelID)
                        schedulePersist()
                    } else if urls[channelID] == nil {
                        // 種付けで既に入っている場合は失敗記録を
                        // 付けない（表示は種付け分で足りる）
                        if failedAt.count >= Self.failureLimit {
                            failedAt = [:]
                        }
                        failedAt[channelID] = Date()
                        recordAvatarFailure("アバターURL解決失敗")
                    }
                    let waiters = avatarWaiters
                        .removeValue(forKey: channelID) ?? []
                    for waiter in waiters {
                        waiter.resume(returning: url)
                    }
                }
                // 次の取得を先に開始する（画像先読み待ちで
                // 並列枠が空いたままになるのを防ぐ）
                pump()
                // 画像自体の先読みはしない。スクロールで過ぎたカード分の
                // 取得が無駄になるため、表示時にCachedImageが取る
            }
        }
    }

    /// 永続化はまとめて遅延実行する。以前は1件届くたび辞書全体を
    /// UserDefaultsへ書いており、フィード表示直後に書き込みが集中していた。
    /// 件数にも上限を付け、際限なく膨らまないようにする。
    private func schedulePersist() {
        persistTask?.cancel()
        persistTask = Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            // 上限超過分はLRU順の古い方から落とす
            // （以前は辞書の任意順で落としていた）
            urlOrder = urlOrder.filter { urls[$0] != nil }
            while urls.count > Self.entryLimit,
                  let evict = urlOrder.first {
                urlOrder.removeFirst()
                urls.removeValue(forKey: evict)
            }
            videoOrder = videoOrder.filter {
                channelIDByVideo[$0] != nil
                    || channelTitleByVideo[$0] != nil
            }
            while channelIDByVideo.count > Self.entryLimit,
                  let evict = videoOrder.first(where: {
                      channelIDByVideo[$0] != nil
                  }) {
                channelIDByVideo.removeValue(forKey: evict)
                channelTitleByVideo.removeValue(forKey: evict)
            }
            while channelTitleByVideo.count > Self.entryLimit,
                  let evict = videoOrder.first(where: {
                      channelTitleByVideo[$0] != nil
                  }) {
                channelTitleByVideo.removeValue(forKey: evict)
            }
            UserDefaults.standard.set(urls.mapValues { $0.absoluteString },
                                      forKey: Self.defaultsKey)
            UserDefaults.standard.set(urlOrder,
                                      forKey: Self.urlOrderKey)
            UserDefaults.standard.set(channelIDByVideo,
                                      forKey: Self.videoChannelKey)
            UserDefaults.standard.set(channelTitleByVideo,
                                      forKey: Self.videoChannelTitleKey)
        }
    }
}

/// アバターURLのサイズ指定を小さく書き換える（取得を速くする）
func smallAvatarURL(_ url: URL?) -> URL? {
    guard let url else { return nil }
    var text = url.absoluteString
    // ...=s176-c-k-... / ...=s176 形式（正規表現コンパイルを避けて手で探す）
    guard let marker = text.range(of: "=s") else { return url }
    var end = marker.upperBound
    while end < text.endIndex, text[end].isNumber {
        end = text.index(after: end)
    }
    guard end > marker.upperBound else { return url }
    text.replaceSubrange(marker.lowerBound..<end, with: "=s88")
    return URL(string: text) ?? url
}
