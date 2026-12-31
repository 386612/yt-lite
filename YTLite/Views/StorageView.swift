import SwiftUI
import WebKit

// MARK: - ストレージ実測
//
// 以前の設定表示は URLCache.currentDiskUsage＋メモリ分だけを数えており、
// WebKit（公式ページ表示）のデータやキャッシュフォルダの
// 実ファイル分が漏れて、iOS側の表示（140MB級）と大きくずれていた。
// ここではアプリコンテナ内の実ファイルを走査して内訳を出す。

struct StorageSnapshot {
    var downloads: Int64 = 0
    /// Musicのプレイリスト曲キャッシュ（Documents/MusicCache）
    var musicCache: Int64 = 0
    var otherDocuments: Int64 = 0
    var caches: Int64 = 0
    var webKit: Int64 = 0
    var otherLibrary: Int64 = 0
    var temporary: Int64 = 0
    /// Library/Caches直下のシステム管理分（Snapshots等）。
    /// 削除できないためキャッシュ行には含めず「その他」へ入れる
    var systemCache: Int64 = 0
    /// Library/Caches直下のファイル（フォルダでない分）
    var cacheLooseFiles: Int64 = 0
    /// App Group共有コンテナ分（ウィジェット用アートワーク等）
    var appGroup: Int64 = 0
    /// Library/Caches 直下の内訳（大きい順）
    var cacheEntries: [CacheEntry] = []

    struct CacheEntry: Identifiable {
        var name: String
        var bytes: Int64
        var id: String { name }
    }
    var freeBytes: Int64?

    var total: Int64 {
        downloads + musicCache + otherDocuments + caches + webKit
            + otherLibrary + temporary + systemCache + appGroup
    }
    /// 内訳表示用にまとめた区分。cacheTotalは削除可能な分
    /// （歌詞・システム管理分は含まない）だけを数える
    var cacheTotal: Int64 { caches + temporary }
    var otherTotal: Int64 {
        otherDocuments + otherLibrary + systemCache + appGroup
    }
}

enum StorageScanner {
    static var documentsURL: URL? {
        FileManager.default.urls(for: .documentDirectory,
                                 in: .userDomainMask).first
    }
    static var libraryURL: URL? {
        FileManager.default.urls(for: .libraryDirectory,
                                 in: .userDomainMask).first
    }
    static var cachesURL: URL? {
        FileManager.default.urls(for: .cachesDirectory,
                                 in: .userDomainMask).first
    }
    /// ディレクトリ配下の実ファイル容量（割り当てサイズ優先）
    static func size(of url: URL?) -> Int64 {
        guard let url else { return 0 }
        let keys: [URLResourceKey] = [.isRegularFileKey,
                                      .totalFileAllocatedSizeKey,
                                      .fileAllocatedSizeKey, .fileSizeKey]
        guard let enumerator = FileManager.default.enumerator(
            at: url, includingPropertiesForKeys: keys) else { return 0 }
        var total: Int64 = 0
        for case let file as URL in enumerator {
            let values = try? file.resourceValues(forKeys: Set(keys))
            guard values?.isRegularFile == true else { continue }
            total += Int64(values?.totalFileAllocatedSize
                           ?? values?.fileAllocatedSize
                           ?? values?.fileSize ?? 0)
        }
        return total
    }

    /// 1回の走査で配下ファイルを分類して合計する。
    /// 分類はルート直下のフォルダ名で行い、戻り値は
    /// フォルダ名→容量（直下ファイルは空キー）。
    /// excludingTopLevelの直下フォルダは中へ入らない
    /// （別途走査する分を二重に数えないため）
    private static func classifiedSizes(
        of root: URL?,
        excludingTopLevel: Set<String> = []
    ) -> [String: Int64] {
        guard let root else { return [:] }
        let keys: [URLResourceKey] = [.isRegularFileKey,
                                      .isDirectoryKey,
                                      .totalFileAllocatedSizeKey,
                                      .fileAllocatedSizeKey, .fileSizeKey]
        guard let enumerator = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: keys) else {
            return [:]
        }
        let rootPath = root.standardizedFileURL.path
        var sizes: [String: Int64] = [:]
        for case let file as URL in enumerator {
            let path = file.standardizedFileURL.path
            let relative = path.hasPrefix(rootPath + "/")
                ? String(path.dropFirst(rootPath.count + 1))
                : file.lastPathComponent
            // 直下ファイルは空キー、直下フォルダ配下は
            // フォルダ名で分類する（コメント通りの振り分け。
            // 以前は直下ファイルもファイル名キーになり、
            // 内訳行や「その他」へ紛れ込んでいた）
            let top = relative.contains("/")
                ? String(relative.split(separator: "/").first
                    ?? "")
                : ""
            let values = try? file.resourceValues(forKeys: Set(keys))
            if excludingTopLevel.contains(top) {
                if values?.isDirectory == true {
                    enumerator.skipDescendants()
                }
                continue
            }
            guard values?.isRegularFile == true else { continue }
            let bytes = Int64(values?.totalFileAllocatedSize
                              ?? values?.fileAllocatedSize
                              ?? values?.fileSize ?? 0)
            sizes[top, default: 0] += bytes
        }
        return sizes
    }

    static func scan() async -> StorageSnapshot {
        await Task.detached(priority: .utility) {
            var snapshot = StorageSnapshot()
            // Documents／Library／Temporaryを各1回だけ走査し、
            // 直下フォルダ名で振り分ける（以前は区分ごとに
            // 走査し直していて、大きいキャッシュほど多重だった）
            let documents = documentsURL
            let documentSizes = classifiedSizes(of: documents)
            snapshot.downloads = documentSizes["Downloads"] ?? 0
            snapshot.musicCache = documentSizes["MusicCache"] ?? 0
            snapshot.otherDocuments = documentSizes
                .filter { $0.key != "Downloads"
                    && $0.key != "MusicCache" }
                .values.reduce(0, +)
            // Cachesは直後に内訳付きで走査するため、
            // Library側では中へ入らない（二重走査回避）
            let librarySizes = classifiedSizes(
                of: libraryURL, excludingTopLevel: ["Caches"])
            snapshot.webKit = librarySizes["WebKit"] ?? 0
            snapshot.otherLibrary = librarySizes
                .filter { $0.key != "Caches" && $0.key != "WebKit" }
                .values.reduce(0, +)
            let cacheSizes = classifiedSizes(of: cachesURL)
            // 歌詞キャッシュはMusicキャッシュ管理に含める。
            // システム管理分（Snapshots）は削除できないため
            // キャッシュ行から外し「その他」へ入れる
            // （消しても残量が出続ける表示にしない）
            let lyricsBytes = cacheSizes["LyricsCache"] ?? 0
            snapshot.musicCache += lyricsBytes
            snapshot.systemCache = cacheSizes
                .filter {
                    StorageScanner.systemManagedCacheEntries
                        .contains($0.key)
                }
                .values.reduce(0, +)
            snapshot.cacheLooseFiles = cacheSizes[""] ?? 0
            snapshot.caches = cacheSizes.values.reduce(0, +)
                - lyricsBytes - snapshot.systemCache
            snapshot.appGroup = StorageScanner.size(
                of: MusicWidgetStore.containerURL)
            // Snapshotsはシステム管理（アプリスイッチャー用）で
            // 削除できず（NSCocoaErrorDomain 513）、
            // 個別削除の対象として出さない
            snapshot.cacheEntries = cacheSizes
                .filter { !$0.key.isEmpty
                    && $0.key != "LyricsCache"
                    && !systemManagedCacheEntries.contains($0.key)
                    && $0.value > 0 }
                .map { StorageSnapshot.CacheEntry(
                    name: $0.key, bytes: $0.value) }
                .sorted { $0.bytes > $1.bytes }
            snapshot.temporary = classifiedSizes(
                of: FileManager.default.temporaryDirectory)
                .values.reduce(0, +)
            if let documents {
                snapshot.freeBytes = try? documents.resourceValues(
                    forKeys: [.volumeAvailableCapacityForImportantUsageKey])
                    .volumeAvailableCapacityForImportantUsage
            }
            return snapshot
        }.value
    }

    /// 設定行の合計表示用（内訳なし）。詳細ページの
    /// 合計（scan().total）と一致させるためApp Group
    /// 共有コンテナ分も含める
    static func totalSize() async -> Int64 {
        await Task.detached(priority: .utility) {
            size(of: documentsURL) + size(of: libraryURL)
                + size(of: FileManager.default.temporaryDirectory)
                + size(of: MusicWidgetStore.containerURL)
        }.value
    }

    /// Musicキャッシュ実ファイル容量（MusicCache＋歌詞）。
    /// 記録値（MusicCacheStore.totalBytes）ではなく実測で、
    /// 孤児ファイル分も含む。内訳・設定欄・一覧ヘッダーを
    /// 同じ値にそろえるために使う
    static func musicCacheActualBytes() async -> Int64 {
        await Task.detached(priority: .utility) {
            size(of: documentsURL?
                .appendingPathComponent("MusicCache",
                                        isDirectory: true))
                + size(of: cachesURL?
                    .appendingPathComponent("LyricsCache",
                                            isDirectory: true))
        }.value
    }

    /// 1ファイルの実容量（行容量の非同期計測用）
    nonisolated static func fileBytes(at url: URL) -> Int64 {
        let values = try? url.resourceValues(forKeys: [
            .totalFileAllocatedSizeKey, .fileAllocatedSizeKey,
            .fileSizeKey])
        return Int64(values?.totalFileAllocatedSize
                     ?? values?.fileAllocatedSize
                     ?? values?.fileSize ?? 0)
    }

    // MARK: 孤児ファイル（記録から参照されていない実ファイル）

    /// 記録に無いファイルの一覧（名前→容量）。
    /// protectedSubstringsを含む名前（取得中・再生中）と、
    /// 直近30秒以内に更新された分（登録直前・取得途中の
    /// 可能性がある）は対象にしない
    private static func orphanEntries(
        in directory: URL?, referenced: Set<String>,
        protectedSubstrings: Set<String>
    ) -> [(name: String, bytes: Int64)] {
        guard let directory,
              let names = try? FileManager.default
                  .contentsOfDirectory(atPath: directory.path)
        else { return [] }
        var result: [(String, Int64)] = []
        for name in names where !referenced.contains(name) {
            if protectedSubstrings.contains(where: {
                !$0.isEmpty && name.contains($0)
            }) { continue }
            let url = directory.appendingPathComponent(name)
            let values = try? url.resourceValues(forKeys: [
                .contentModificationDateKey, .isDirectoryKey])
            if let modified = values?.contentModificationDate,
               Date().timeIntervalSince(modified) < 30 {
                continue
            }
            let bytes = values?.isDirectory == true
                ? size(of: url) : fileBytes(at: url)
            if bytes > 0 { result.append((name, bytes)) }
        }
        return result
    }

    /// Musicキャッシュの孤児（音声・アートワーク・歌詞）。
    /// keepLyricsIDsは残す曲のID、protectedIDsは取得中・
    /// 再生中の曲ID
    static func musicOrphanBytes(
        referenced: Set<String>, keepLyricsIDs: Set<String>,
        protectedIDs: Set<String>) async -> Int64 {
        await Task.detached(priority: .utility) {
            let music = orphanEntries(
                in: documentsURL?.appendingPathComponent(
                    "MusicCache", isDirectory: true),
                referenced: referenced,
                protectedSubstrings: protectedIDs)
            let lyricsReferenced = Set(
                keepLyricsIDs.map { $0 + ".json" })
            let lyrics = orphanEntries(
                in: cachesURL?.appendingPathComponent(
                    "LyricsCache", isDirectory: true),
                referenced: lyricsReferenced,
                protectedSubstrings: protectedIDs)
            return (music + lyrics).reduce(Int64(0)) {
                $0 + $1.bytes
            }
        }.value
    }

    static func deleteMusicOrphans(
        referenced: Set<String>, keepLyricsIDs: Set<String>,
        protectedIDs: Set<String>) async -> [String] {
        await Task.detached(priority: .utility) {
            var failures: [String] = []
            let targets: [(URL?, [(name: String, bytes: Int64)])] = [
                (documentsURL?.appendingPathComponent(
                    "MusicCache", isDirectory: true),
                 orphanEntries(
                    in: documentsURL?.appendingPathComponent(
                        "MusicCache", isDirectory: true),
                    referenced: referenced,
                    protectedSubstrings: protectedIDs)),
                (cachesURL?.appendingPathComponent(
                    "LyricsCache", isDirectory: true),
                 orphanEntries(
                    in: cachesURL?.appendingPathComponent(
                        "LyricsCache", isDirectory: true),
                    referenced: Set(
                        keepLyricsIDs.map { $0 + ".json" }),
                    protectedSubstrings: protectedIDs)),
            ]
            for (directory, entries) in targets {
                guard let directory else { continue }
                for entry in entries {
                    if let failure = removeEntry(
                        at: directory
                            .appendingPathComponent(entry.name)) {
                        failures.append(failure)
                    }
                }
            }
            return failures
        }.value
    }

    static func downloadsOrphanBytes(
        referenced: Set<String>,
        protectedIDs: Set<String>) async -> Int64 {
        await Task.detached(priority: .utility) {
            orphanEntries(
                in: documentsURL?.appendingPathComponent(
                    "Downloads", isDirectory: true),
                referenced: referenced,
                protectedSubstrings: protectedIDs)
                .reduce(Int64(0)) { $0 + $1.bytes }
        }.value
    }

    static func deleteDownloadsOrphans(
        referenced: Set<String>,
        protectedIDs: Set<String>) async -> [String] {
        await Task.detached(priority: .utility) {
            let directory = documentsURL?
                .appendingPathComponent("Downloads",
                                        isDirectory: true)
            var failures: [String] = []
            for entry in orphanEntries(
                in: directory, referenced: referenced,
                protectedSubstrings: protectedIDs) {
                guard let directory else { break }
                if let failure = removeEntry(
                    at: directory
                        .appendingPathComponent(entry.name)) {
                    failures.append(failure)
                }
            }
            return failures
        }.value
    }

    /// UserDefaults内の指定キーの概算サイズ（設定ファイル内に含まれる）
    static func defaultsBytes(keys: [String]) -> Int64 {
        var total: Int64 = 0
        for key in keys {
            guard let value = UserDefaults.standard.object(forKey: key)
            else { continue }
            if let data = value as? Data {
                total += Int64(data.count)
            } else if let plist = try? PropertyListSerialization.data(
                fromPropertyList: value, format: .binary, options: 0) {
                total += Int64(plist.count)
            }
        }
        return total
    }

    /// Library/Caches直下のシステム管理項目。
    /// Snapshots（アプリスイッチャー用）は削除しようとすると
    /// NSCocoaErrorDomain 513（権限なし）で必ず失敗し、
    /// 消す必要もないため、削除・個別表示の対象から外す
    static let systemManagedCacheEntries: Set<String> = ["Snapshots"]

    /// 1項目を消す。失敗時は中身を先に消してから再試行し、
    /// 空のフォルダだけ残る・既に無い場合は成功扱いにする
    /// （システムが即座に作り直す項目や、フォルダ自体だけ
    /// 保護されている項目で513を失敗として出さないため）。
    /// 戻り値は失敗時の「domain code」（ファイル名は含めない）
    static func removeEntry(at url: URL) -> String? {
        do {
            try FileManager.default.removeItem(at: url)
            return nil
        } catch {
            if let names = try? FileManager.default
                .contentsOfDirectory(atPath: url.path) {
                for name in names {
                    _ = removeEntry(
                        at: url.appendingPathComponent(name))
                }
            }
            do {
                try FileManager.default.removeItem(at: url)
                return nil
            } catch {
                if !FileManager.default
                    .fileExists(atPath: url.path)
                    || remainingBytes(of: url) == 0 {
                    return nil
                }
                let nsError = error as NSError
                return "\(nsError.domain) \(nsError.code)"
            }
        }
    }

    /// 削除後に残っている実ファイル容量
    private static func remainingBytes(of url: URL) -> Int64 {
        let values = try? url.resourceValues(
            forKeys: [.isRegularFileKey, .fileSizeKey])
        if values?.isRegularFile == true {
            return Int64(values?.fileSize ?? 0)
        }
        return size(of: url)
    }

    /// ディレクトリの中身だけ消す（フォルダ自体は残す）。
    /// 失敗は「domain code」の列で返す（ファイル名は
    /// 含めない。呼び出し側で診断・画面表示に使う）。
    /// excludingはシステム管理項目など消さない名前
    static func clearContents(
        of url: URL?, excluding: Set<String> = []) -> [String] {
        guard let url else { return ["対象フォルダ不明"] }
        let names: [String]
        do {
            names = try FileManager.default
                .contentsOfDirectory(atPath: url.path)
        } catch {
            let nsError = error as NSError
            return ["一覧取得失敗 \(nsError.domain) \(nsError.code)"]
        }
        var failures: [String] = []
        for name in names where !excluding.contains(name) {
            let entryURL = url.appendingPathComponent(name)
            // URLCacheのフォルダ自体を消すと、保持中の
            // URLCacheが書き込み先を失って再生成されない
            // ことがある。中身だけ消してフォルダは残す
            if isURLCacheEntry(name) {
                failures += clearContents(of: entryURL)
                continue
            }
            if let failure = removeEntry(at: entryURL) {
                failures.append(failure)
            }
        }
        return failures
    }

    /// URLCacheが使うフォルダか。アプリ専用分
    /// （AppNetworkURLCache）と、URLCache.sharedの
    /// 既定分（バンドルID名フォルダ）が対象
    static func isURLCacheEntry(_ name: String) -> Bool {
        name == "AppNetworkURLCache"
            || name.contains("URLCache")
            || name == Bundle.main.bundleIdentifier
    }

    /// URLCache用フォルダを（無ければ）作り直す。
    /// 削除後にURLCacheが書き込み先を失わないため
    private static func recreateURLCacheDirectory() {
        guard let caches = cachesURL else { return }
        try? FileManager.default.createDirectory(
            at: caches.appendingPathComponent(
                "AppNetworkURLCache", isDirectory: true),
            withIntermediateDirectories: true)
    }

    // MARK: 削除操作（画面側は完了後に再計測する）

    static func clearCacheFolder() async -> [String] {
        // フォルダ全体の削除なのでHTTPキャッシュも対象
        URLCache.shared.removeAllCachedResponses()
        AppNetwork.clearURLCache()
        let failures = await Task.detached(priority: .utility) {
            StorageScanner.clearContents(
                of: StorageScanner.cachesURL,
                excluding: StorageScanner
                    .systemManagedCacheEntries
                    .union(["LyricsCache"]))
        }.value
        recreateURLCacheDirectory()
        return failures
    }

    /// 個別項目の削除。URLCache以外の項目ではHTTP
    /// キャッシュ全体を消さない（個別削除の表示と
    /// 実際の削除範囲を一致させる）。URLCacheの
    /// フォルダは中身だけ消してフォルダを残し、
    /// 対応するURLCacheも空にする
    static func clearCacheEntry(_ name: String) async -> [String] {
        let isURLCache = isURLCacheEntry(name)
        if isURLCache {
            URLCache.shared.removeAllCachedResponses()
            AppNetwork.clearURLCache()
        }
        let failures = await Task.detached(priority: .utility) {
            // システム管理項目は消せないため対象外
            guard !StorageScanner.systemManagedCacheEntries
                .contains(name)
            else { return [String]() }
            guard let url = StorageScanner.cachesURL?
                .appendingPathComponent(name)
            else { return ["対象フォルダ不明"] }
            if isURLCache {
                return StorageScanner.clearContents(of: url)
            }
            if let failure = StorageScanner.removeEntry(at: url) {
                return [failure]
            }
            return []
        }.value
        if isURLCache { recreateURLCacheDirectory() }
        return failures
    }

    /// Library/Caches直下のファイルだけ消す
    /// （フォルダ項目とは別に計上している分）
    static func clearCacheLooseFiles() async -> [String] {
        await Task.detached(priority: .utility) {
            guard let caches = StorageScanner.cachesURL
            else { return ["対象フォルダ不明"] }
            let names = (try? FileManager.default
                .contentsOfDirectory(atPath: caches.path)) ?? []
            var failures: [String] = []
            for name in names {
                let url = caches.appendingPathComponent(name)
                let values = try? url.resourceValues(
                    forKeys: [.isRegularFileKey])
                guard values?.isRegularFile == true else {
                    continue
                }
                if let failure = StorageScanner
                    .removeEntry(at: url) {
                    failures.append(failure)
                }
            }
            return failures
        }.value
    }

    static func clearTemporary() async -> [String] {
        await Task.detached(priority: .utility) {
            StorageScanner.clearContents(
                of: FileManager.default.temporaryDirectory)
        }.value
    }

    // WKWebsiteDataStoreはメインスレッド専用。呼び出し側の
    // Taskが背景で走っても（@StateだけのViewのヘルパー経由等）
    // WebKitを背景スレッドで触らないようMainActorに固定する。
    // 背景から呼ぶとクラッシュする
    @MainActor
    static func clearWebCache() async {
        let types: Set<String> = [WKWebsiteDataTypeDiskCache,
                                  WKWebsiteDataTypeMemoryCache,
                                  WKWebsiteDataTypeOfflineWebApplicationCache]
        await withCheckedContinuation { continuation in
            WKWebsiteDataStore.default().removeData(
                ofTypes: types, modifiedSince: .distantPast) {
                continuation.resume()
            }
        }
    }

    @MainActor
    static func clearAllWebData() async {
        await withCheckedContinuation { continuation in
            WKWebsiteDataStore.default().removeData(
                ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(),
                modifiedSince: .distantPast) {
                continuation.resume()
            }
        }
    }
}

// MARK: - 共通部品

/// 内訳バーの色（行のドットと対応）
private enum StoragePalette {
    static let music = Color(red: 0.98, green: 0.18, blue: 0.28)
    static let downloads = Color(red: 0.04, green: 0.52, blue: 1.0)
    static let cache = Color(red: 1.0, green: 0.62, blue: 0.04)
    static let web = Color(red: 0.69, green: 0.32, blue: 0.87)
    static let other = Color(red: 0.56, green: 0.56, blue: 0.58)
}

/// 説明は常時出さず、目立たないiボタンからシートで出す
private struct StorageInfo: Identifiable {
    var title: String
    var message: String
    var id: String { title + message }
}

private struct InfoButton: View {
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "info.circle")
                .font(.footnote)
                .foregroundColor(YTColor.secondaryText.opacity(0.55))
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(L("詳細"))
    }
}

private extension View {
    func storageInfoSheet(_ info: Binding<StorageInfo?>) -> some View {
        sheet(item: info) { item in
            // 横画面のmediumでは長文が切れるためスクロール
            // 可能にし、largeへも広げられるようにする
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text(item.title)
                            .font(.headline)
                            .foregroundColor(YTColor.primaryText)
                        Spacer()
                        Button(L("閉じる")) {
                            info.wrappedValue = nil
                        }
                        .font(.subheadline.weight(.semibold))
                    }
                    Text(item.message)
                        .font(.subheadline)
                        .foregroundColor(YTColor.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .ytSheetInnerBackground()
            .ytSheetContentWidth()
            .ytSheetBackground()
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
    }
}

/// ストレージ詳細ページの土台（スクロール＋余白＋
/// ナビゲーションバー）。キャッシュ／Webサイトデータ／
/// アプリ内データ詳細で共通
private struct StorageDetailPage<Content: View>: View {
    let title: LocalizedStringKey
    @ViewBuilder var content: () -> Content

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 20) { content() }
                .padding(.horizontal, 16)
                .padding(.vertical, 16)
        }
        .ytSheetInnerBackground()
        .tint(YTColor.blue)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(YTColor.background,
                           for: .navigationBar)
    }
}

/// 容量行（名前＋容量＋任意の削除ボタン）
private struct StorageSizeRow: View {
    let title: String
    let bytes: Int64
    var caption = false
    var leadingPadding: CGFloat = 0
    var verticalPadding: CGFloat = 12
    var deleteDisabled = false
    /// 計測中は「0」と出さずスピナーを出し、削除も止める
    var measuring = false
    var onDelete: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 12) {
            Text(title)
                .font(caption ? .caption : .body)
                .foregroundColor(caption
                    ? YTColor.secondaryText
                    : YTColor.primaryText)
                .lineLimit(caption ? 1 : nil)
                .truncationMode(.middle)
            Spacer()
            if measuring {
                ProgressView()
                    .controlSize(.small)
            } else {
                Text(Format.fileSize(bytes))
                    .font(caption ? .caption : .body)
                    .foregroundColor(YTColor.secondaryText)
            }
            if let onDelete {
                deleteButton(
                    disabled: deleteDisabled || measuring,
                    action: onDelete)
            }
        }
        .padding(.leading, leadingPadding)
        .padding(.vertical, verticalPadding)
    }
}

/// 見出し（任意でiボタン）＋角丸カード
private struct StorageCard<Content: View>: View {
    var title: String? = nil
    var info: (() -> Void)? = nil
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title {
                HStack(spacing: 2) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(YTColor.primaryText)
                    if let info {
                        InfoButton(action: info)
                    }
                    Spacer()
                }
                .padding(.horizontal, 4)
            }
            VStack(spacing: 0) { content() }
                .padding(.horizontal, 16).padding(.vertical, 6)
                .background(YTColor.surface,
                            in: RoundedRectangle(cornerRadius: 20,
                                                 style: .continuous))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private func storageDivider() -> some View {
    Divider().overlay(YTColor.divider)
}

/// 削除・永続化の失敗を画面にも出す（従来はlastErrorが
/// どこにも表示されず無言だった）
private func storageErrorBanner(_ message: String) -> some View {
    HStack(alignment: .top, spacing: 8) {
        Image(systemName: "exclamationmark.triangle.fill")
            .foregroundColor(.red)
        Text(message)
            .font(.caption)
            .foregroundColor(YTColor.primaryText)
            .fixedSize(horizontal: false, vertical: true)
        Spacer(minLength: 0)
    }
    .padding(12)
    .background(Color.red.opacity(0.12),
                in: RoundedRectangle(cornerRadius: 12,
                                     style: .continuous))
}

/// 永続化された記録のID集合。件数だけの照合だと、
/// 削除と新規登録が重なった時に件数が偶然一致して
/// 不整合を見逃したり、逆に誤報したりするためIDで見る
private func persistedRecordIDs(key: String) -> Set<String>? {
    guard let data = UserDefaults.standard.data(forKey: key),
          let array = try? JSONSerialization
              .jsonObject(with: data) as? [[String: Any]]
    else { return nil }
    return Set(array.compactMap { $0["id"] as? String })
}

private func deleteButton(disabled: Bool,
                          action: @escaping () -> Void) -> some View {
    Button(role: .destructive, action: action) {
        Image(systemName: "trash")
            // 誤タップ対策にタップ領域は44pt。負のパディングで
            // 行の高さ・見た目の位置は従来通り保つ
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
            .padding(.vertical, -6)
            .padding(.horizontal, -6)
    }
    .buttonStyle(.borderless)
    .disabled(disabled)
    .accessibilityLabel(L("削除"))
}

// MARK: - ストレージ管理画面

struct StorageManagementView: View {
    @ObservedObject private var downloads = DownloadManager.shared
    @ObservedObject private var musicCache = MusicCacheStore.shared
    @AppStorage(Settings.musicCacheEnabledKey)
    private var musicCacheEnabled = true
    @AppStorage(Settings.musicCacheLimitMBKey)
    private var musicCacheLimitMB = 512
    @State private var snapshot: StorageSnapshot?
    @State private var measuring = true
    /// 計測世代。重なった計測が古い順に終わっても、
    /// 古いスナップショットで新しい表示を上書きしない
    @State private var measureGeneration = 0
    /// アプリ内データ容量。body評価のたびにUserDefaults全件の
    /// 直列化で計算し直さず、計測時に1回だけ求める
    @State private var appDataBytes: Int64 = 0
    @State private var appDataMeasured = false
    @State private var busy = false
    /// Music永続化照合の世代。連続削除・照合中の新規登録で
    /// 古い照合が誤報しないよう、最新世代だけが報告する
    @State private var musicCheckGeneration = 0
    @Environment(\.scenePhase) private var scenePhase
    @State private var confirm: ConfirmAction?
    @State private var info: StorageInfo?
    @State private var deleteError: String?

    private enum ConfirmAction: Identifiable {
        case allCaches, allMusicCache
        var id: Int { hashValue }
        var title: String {
            switch self {
            case .allCaches: return L("キャッシュをすべてクリアしますか？")
            case .allMusicCache:
                return L("Musicキャッシュをすべて削除しますか？")
            }
        }
        var message: String {
            switch self {
            case .allCaches:
                return L("ダウンロード・Musicキャッシュ・履歴・設定・ログイン情報は消えません。再表示時に取り直すため一時的に遅くなります。")
            case .allMusicCache:
                return L("キャッシュ済みのプレイリスト曲がすべて消えます。再生すればまた貯まります。")
            }
        }
    }

    private var total: Int64 { snapshot?.total ?? 0 }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 20) {
                if let deleteError {
                    storageErrorBanner(deleteError)
                }
                totalSection
                breakdownSection
                appDataSection
                musicCacheSection
                bulkSection
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 16)
        }
        .ytSheetInnerBackground()
        .tint(YTColor.blue)
        .navigationTitle(LK("ストレージ管理"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(YTColor.background, for: .navigationBar)
        .task { await measure() }
        .onAppear {
            // 詳細ページで削除して戻った時に合計を合わせ直す
            if snapshot != nil && !measuring && !busy {
                Task { await measure() }
            }
        }
        .onChange(of: scenePhase) { _, phase in
            // 背面復帰時も鮮度を合わせ直す（再生等で
            // キャッシュが増えている場合がある）
            if phase == .active, snapshot != nil,
               !measuring, !busy {
                Task { await measure() }
            }
        }
        .storageInfoSheet($info)
        .confirmationDialog(confirm?.title ?? "",
                            isPresented: Binding(
                                get: { confirm != nil },
                                set: { if !$0 { confirm = nil } }),
                            titleVisibility: .visible) {
            Button(L("削除"), role: .destructive) {
                if let confirm { perform(confirm) }
                confirm = nil
            }
            Button(L("キャンセル"), role: .cancel) { confirm = nil }
        } message: {
            Text(confirm?.message ?? "")
        }
    }

    // MARK: 合計＋積み上げバー

    private var totalSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 2) {
                Text(verbatim: L("使用量（実測）"))
                    .font(.subheadline)
                    .foregroundColor(YTColor.secondaryText)
                InfoButton {
                    info = StorageInfo(
                        title: L("使用量（実測）"),
                        message: L("アプリ内ファイルの実測値。iOS設定の表示とはアプリ本体分などでずれる。LiveContainer等のゲスト実行ではホスト側の集計と一致しない場合がある。"))
                }
                Spacer()
                Button {
                    Task { await measure() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.footnote.weight(.semibold))
                        .foregroundColor(YTColor.secondaryText.opacity(0.7))
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(measuring || busy)
                .accessibilityLabel(L("再計測"))
            }
            // 合計・空き容量の高さを先に予約し、測定完了でバーが下へずれないようにする
            Group {
                if measuring && snapshot == nil {
                    ProgressView()
                } else {
                    Text(Format.fileSize(total))
                        .font(.system(size: 34, weight: .bold,
                                      design: .rounded))
                        .foregroundColor(YTColor.primaryText)
                }
            }
            .frame(height: 41, alignment: .leading)
            Text(verbatim: L("端末の空き容量") + "  "
                 + Format.fileSize(snapshot?.freeBytes ?? 0))
                .font(.caption).foregroundColor(YTColor.secondaryText)
                .frame(height: 15, alignment: .leading)
                .opacity(snapshot?.freeBytes == nil ? 0 : 1)
            stackedBar
                .padding(.top, 8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .background(YTColor.surface,
                    in: RoundedRectangle(cornerRadius: 20,
                                         style: .continuous))
    }

    private var barSegments: [(bytes: Int64, color: Color)] {
        [(snapshot?.musicCache ?? 0, StoragePalette.music),
         (snapshot?.downloads ?? 0, StoragePalette.downloads),
         (snapshot?.cacheTotal ?? 0, StoragePalette.cache),
         (snapshot?.webKit ?? 0, StoragePalette.web),
         (snapshot?.otherTotal ?? 0, StoragePalette.other)]
    }

    private var stackedBar: some View {
        GeometryReader { geometry in
            HStack(spacing: 0) {
                ForEach(Array(barSegments.enumerated()), id: \.offset) {
                    _, segment in
                    segment.color
                        .frame(width: total > 0
                               ? geometry.size.width
                                   * CGFloat(segment.bytes) / CGFloat(total)
                               : 0)
                }
            }
        }
        .frame(height: 10)
        .background(YTColor.surfaceDim)
        .clipShape(Capsule())
        .animation(.easeInOut(duration: 0.3), value: total)
    }

    // MARK: 内訳（タップで詳細へ）

    private var breakdownSection: some View {
        StorageCard {
            NavigationLink {
                MusicCacheListView()
            } label: {
                breakdownRow(color: StoragePalette.music,
                             title: L("Musicキャッシュ"),
                             subtitle: Lf("%@曲",
                                          "\(musicCache.items.count)"),
                             bytes: snapshot?.musicCache ?? 0,
                             chevron: true)
            }
            .buttonStyle(.plain)
            .disabled(busy)
            storageDivider().padding(.leading, 21)
            NavigationLink {
                DownloadsListView()
            } label: {
                breakdownRow(color: StoragePalette.downloads,
                             title: L("ダウンロード"),
                             subtitle: Lf("%@件",
                                          "\(downloads.items.count)"),
                             bytes: snapshot?.downloads ?? 0,
                             chevron: true)
            }
            .buttonStyle(.plain)
            .disabled(busy)
            storageDivider().padding(.leading, 21)
            NavigationLink {
                CacheDetailView()
            } label: {
                breakdownRow(color: StoragePalette.cache,
                             title: L("キャッシュ"),
                             subtitle: nil,
                             bytes: snapshot?.cacheTotal ?? 0,
                             chevron: true)
            }
            .buttonStyle(.plain)
            .disabled(busy)
            storageDivider().padding(.leading, 21)
            NavigationLink {
                WebDataDetailView()
            } label: {
                breakdownRow(color: StoragePalette.web,
                             title: L("Webサイトデータ"),
                             subtitle: nil,
                             bytes: snapshot?.webKit ?? 0,
                             chevron: true)
            }
            .buttonStyle(.plain)
            .disabled(busy)
            storageDivider().padding(.leading, 21)
            breakdownRow(color: StoragePalette.other,
                         title: L("その他"),
                         subtitle: nil,
                         bytes: snapshot?.otherTotal ?? 0,
                         chevron: false,
                         info: {
                             info = StorageInfo(
                                 title: L("その他"),
                                 message: L("その他ドキュメント／その他ライブラリには設定・ログイン情報が含まれるため、ここでは削除できない。システム管理のキャッシュ（Snapshots）とウィジェット用共有データもここに含まれる。"))
                         })
        }
    }

    private func breakdownRow(color: Color, title: String,
                              subtitle: String?, bytes: Int64,
                              chevron: Bool,
                              info: (() -> Void)? = nil) -> some View {
        HStack(spacing: 12) {
            Circle().fill(color).frame(width: 9, height: 9)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 2) {
                    Text(title).foregroundColor(YTColor.primaryText)
                    if let info {
                        InfoButton(action: info)
                    }
                }
                if let subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundColor(YTColor.secondaryText)
                }
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 1) {
                if snapshot == nil {
                    // 計測前に「0」と出さない
                    ProgressView().controlSize(.small)
                    Text(verbatim: "—")
                        .font(.caption)
                        .foregroundColor(YTColor.secondaryText)
                } else {
                    Text(Format.fileSize(bytes))
                        .foregroundColor(YTColor.primaryText)
                    Text(percentText(bytes))
                        .font(.caption)
                        .foregroundColor(YTColor.secondaryText)
                }
            }
            if chevron {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(YTColor.secondaryText.opacity(0.6))
            }
        }
        .padding(.vertical, 12)
        .contentShape(Rectangle())
    }

    private func percentText(_ bytes: Int64) -> String {
        guard total > 0 else { return "0%" }
        let percent = Double(bytes) / Double(total) * 100
        if percent >= 9.95 {
            return String(format: "%.0f%%", percent)
        }
        return String(format: "%.1f%%", percent)
    }

    // MARK: アプリ内データ（詳細ページへ）

    private var appDataSection: some View {
        StorageCard {
            NavigationLink {
                AppDataDetailView()
            } label: {
                HStack(spacing: 12) {
                    Text(verbatim: L("アプリ内データ"))
                        .foregroundColor(YTColor.primaryText)
                    Spacer()
                    if appDataMeasured {
                        Text(Format.fileSize(appDataBytes))
                            .foregroundColor(YTColor.secondaryText)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(YTColor.secondaryText.opacity(0.6))
                }
                .padding(.vertical, 12)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(busy)
        }
    }

    // MARK: Musicキャッシュ設定

    private var musicCacheSection: some View {
        StorageCard(title: L("Musicキャッシュ")) {
            info = StorageInfo(
                title: L("Musicキャッシュ"),
                message: L("プレイリスト（いいねした曲を含む）内の曲だけ、再生した時に音声とアートワーク（設定画質）を保存して次回からキャッシュで再生・表示する。Musicライブラリのプレイリスト選択でキャッシュ保存を無効にした分から再生した曲は保存しない。プレイリスト全曲の一括取得はしない（曲数分のリクエストでbot判定を悪化させるため）。上限を超えたら最後に再生したのが古い順に消す。OFFにすると保存もキャッシュ再生もしない（保存済みは残る）。「キャッシュをすべてクリア」の対象外。"))
        } content: {
            Toggle(LK("プレイリスト曲をキャッシュ"),
                   isOn: $musicCacheEnabled)
                .disabled(busy)
                .padding(.vertical, 8)
                .onChange(of: musicCacheEnabled) { _, enabled in
                    if enabled {
                        MusicCacheStore.shared.refreshArtworkIfNeeded()
                    }
                }
            if musicCacheEnabled {
                storageDivider()
                Picker(LK("上限"), selection: $musicCacheLimitMB) {
                    Text("256MB").tag(256)
                    Text("512MB").tag(512)
                    Text("1GB").tag(1024)
                    Text("2GB").tag(2048)
                }
                .disabled(busy)
                .padding(.vertical, 4)
                .onChange(of: musicCacheLimitMB) { _, _ in
                    guard !busy else { return }
                    // 上限を下げたら超過分を古い順に消す
                    musicCache.enforceLimit()
                    Task { await measure() }
                }
            }
            storageDivider()
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(verbatim: Lf("使用量（%@曲）",
                                      "\(musicCache.items.count)"))
                        .foregroundColor(YTColor.primaryText)
                    Spacer()
                    if !musicCache.downloadingIDs.isEmpty {
                        Text(verbatim: Lf(
                            "取得中%@件",
                            "\(musicCache.downloadingIDs.count)"))
                            .font(.caption)
                            .foregroundColor(YTColor.secondaryText)
                    }
                    // 内訳行と同じ実測値（孤児・歌詞込み）。
                    // 計測前だけ記録値で代用する
                    Text(Format.fileSize(
                            snapshot?.musicCache
                                ?? musicCache.totalBytes)
                         + " / "
                         + Format.fileSize(Settings.musicCacheLimitBytes))
                        .foregroundColor(YTColor.secondaryText)
                }
                ProgressView(value: musicCacheFraction)
                    .tint(StoragePalette.music)
            }
            .padding(.vertical, 12)
            // 孤児ファイルだけ残っている場合も削除手段を出す
            if !musicCache.items.isEmpty
                || (snapshot?.musicCache ?? 0) > 0 {
                storageDivider()
                Button(L("Musicキャッシュをすべて削除"),
                       role: .destructive) {
                    confirm = .allMusicCache
                }
                .disabled(busy)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var musicCacheFraction: Double {
        let limit = Settings.musicCacheLimitBytes
        guard limit > 0 else { return 0 }
        let used = snapshot?.musicCache ?? musicCache.totalBytes
        return min(Double(used) / Double(limit), 1)
    }

    // MARK: 一括削除

    private var bulkSection: some View {
        StorageCard {
            HStack(spacing: 0) {
                Button(L("キャッシュをすべてクリア"),
                       role: .destructive) {
                    confirm = .allCaches
                }
                .disabled(busy)
                .padding(.vertical, 12)
                InfoButton {
                    info = StorageInfo(
                        title: L("キャッシュをすべてクリア"),
                        message: L("キャッシュフォルダ・Webキャッシュ・一時ファイル・メモリ／フィード／アバター／DeArrowキャッシュが対象。ダウンロード・Musicキャッシュ・履歴・設定・ログイン情報は消えない。"))
                }
            }
        }
    }

    // MARK: 操作

    private func measure() async {
        measureGeneration += 1
        let generation = measureGeneration
        measuring = true
        // アプリ内データ容量の直列化もメインスレッドでしない
        async let scanned = StorageScanner.scan()
        async let appBytes = Task.detached(priority: .utility) {
            AppDataKind.totalBytes
        }.value
        let (snapshotValue, appBytesValue) =
            await (scanned, appBytes)
        guard generation == measureGeneration else { return }
        snapshot = snapshotValue
        appDataBytes = appBytesValue
        appDataMeasured = true
        measuring = false
    }

    private func perform(_ action: ConfirmAction) {
        guard !busy else { return }
        deleteError = nil
        switch action {
        case .allMusicCache:
            musicCache.deleteAll()
            var problems: [String] = []
            if !musicCache.items.isEmpty {
                problems.append(
                    "Musicキャッシュ全削除後も"
                        + "\(musicCache.items.count)曲残存"
                        + " lastError="
                        + (musicCache.lastError ?? "なし"))
            }
            // 永続化照合はID集合で、照合時点のメモリ状態と
            // 比べる。連続削除・照合中の新規登録があっても
            // 誤報しないよう、世代が進んだら古い照合は捨て、
            // ずれていたら少し待って再照合する
            musicCheckGeneration += 1
            let generation = musicCheckGeneration
            Task { @MainActor in
                var problems = problems
                var mismatch: String?
                for attempt in 0..<4 {
                    await Task.detached(priority: .utility) {
                        MusicCacheStore.shared
                            .flushPersistedItems()
                    }.value
                    guard generation == musicCheckGeneration
                    else { return }
                    let currentIDs = Set(
                        musicCache.items.map(\.id))
                    let persisted = persistedRecordIDs(
                        key: "ytlite.musicCache.items")
                    if persisted == currentIDs {
                        mismatch = nil
                        break
                    }
                    mismatch =
                        "Musicキャッシュ記録の永続化不整合"
                        + "（メモリ\(currentIDs.count)件"
                        + " 保存\(persisted.map { String($0.count) } ?? "読取不可")件）"
                    if attempt < 3 {
                        try? await Task.sleep(
                            nanoseconds: 300_000_000)
                        guard generation
                            == musicCheckGeneration
                        else { return }
                    }
                }
                if let mismatch { problems.append(mismatch) }
                if !problems.isEmpty {
                    let message = problems
                        .joined(separator: "／")
                    deleteError = message
                    Diag.record(Diag.storage, message)
                }
                await measure()
            }
        case .allCaches:
            busy = true
            // メモリ上のキャッシュも対象（表示はしていない）
            ImageCache.shared.clear()
            ResponseCache.shared.clearAll()
            SponsorBlock.clearCache()
            FeedCache.clear()
            AvatarStore.shared.clearAll()
            DeArrowStore.shared.clearAll()
            URLCache.shared.removeAllCachedResponses()
            AppNetwork.clearURLCache()
            Task { @MainActor in
                await StorageScanner.clearWebCache()
                // キャッシュフォルダ分はURLCacheフォルダの
                // 再生成まで含む共通処理を使う
                var failures =
                    await StorageScanner.clearCacheFolder()
                failures += await StorageScanner
                    .clearTemporary()
                // WebKit等は反映が遅れるため少し待って再計測。
                // フィードキャッシュは取得中の保存が後から
                // 書き戻すことがあるため、待ちの後にもう一度
                // 消してから照合する（それより後に完了した
                // 取得分は新規保存として残り得る）
                try? await Task.sleep(nanoseconds: 600_000_000)
                FeedCache.clear()
                let remainingKeys = [
                    "ytlite.dearrow", "ytlite.avatarURLs",
                    "ytlite.avatarURLOrder",
                    "ytlite.videoChannelIDs",
                    "ytlite.videoChannelTitles",
                ].filter {
                    UserDefaults.standard
                        .object(forKey: $0) != nil
                } + UserDefaults.standard
                    .dictionaryRepresentation().keys
                    .filter {
                        $0.hasPrefix("ytlite.feedCache.")
                    }
                await measure()
                busy = false
                var problems: [String] = []
                if !failures.isEmpty {
                    problems.append(
                        "キャッシュ削除失敗\(failures.count)件"
                            + "（\(failures.prefix(3).joined(separator: ", "))）")
                }
                if !remainingKeys.isEmpty {
                    problems.append(
                        "アプリ内データ記録が削除後も残存: "
                            + remainingKeys.joined(separator: ", "))
                }
                if !problems.isEmpty {
                    let message = problems
                        .joined(separator: "／")
                    deleteError = message
                    Diag.record(Diag.storage, message)
                }
            }
        }
    }
}

// MARK: - ダウンロード一覧（詳細ページ）

private struct DownloadsListView: View {
    @ObservedObject private var downloads = DownloadManager.shared
    @EnvironmentObject private var session: PlaybackSession
    @State private var confirmDeleteAll = false
    @State private var confirmOrphans = false
    @State private var deleteError: String?
    /// 行容量の実測キャッシュ。描画のたびにstatしない
    @State private var rowSizes: [String: Int64] = [:]
    @State private var orphanBytes: Int64 = 0
    @State private var measuring = true
    @State private var measureGeneration = 0
    @State private var checkGeneration = 0

    /// 再生中（読み込み中含む）のダウンロードか。
    /// Music側のprotectedIDと同様、再生中のファイルは
    /// 消さない（再生が壊れるため）
    private func isPlaying(_ item: DownloadManager.Item) -> Bool {
        session.currentVideo?.id == item.id
    }

    private var playingDownloadPresent: Bool {
        downloads.items.contains { isPlaying($0) }
    }

    private var signature: String {
        downloads.items.map { "\($0.id)|\($0.fileName)" }
            .joined(separator: ",")
            + "|"
            + downloads.downloadingIDs.sorted()
                .joined(separator: ",")
    }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 20) {
                if let deleteError {
                    storageErrorBanner(deleteError)
                }
                if downloads.items.isEmpty && orphanBytes == 0
                    && !measuring {
                    Text(verbatim: L("ダウンロードした動画はありません"))
                        .foregroundColor(YTColor.secondaryText)
                        .padding(.top, 40)
                }
                if !downloads.items.isEmpty {
                    StorageCard {
                        ForEach(downloads.items) { item in
                            if item.id != downloads.items.first?.id {
                                storageDivider()
                            }
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.title)
                                        .foregroundColor(YTColor.primaryText)
                                        .lineLimit(2)
                                    Text(item.channelTitle)
                                        .font(.caption)
                                        .foregroundColor(
                                            YTColor.secondaryText)
                                        .lineLimit(1)
                                }
                                Spacer()
                                if let size = rowSizes[item.id] {
                                    Text(Format.fileSize(size))
                                        .font(.caption)
                                        .foregroundColor(
                                            YTColor.secondaryText)
                                } else {
                                    ProgressView()
                                        .controlSize(.small)
                                }
                                // 再生中はタップで理由を出す
                                deleteButton(disabled: false) {
                                    guard !isPlaying(item) else {
                                        deleteError = L(
                                            "再生中の動画は削除できません。")
                                        return
                                    }
                                    downloads.delete(item)
                                    checkDeleteResult(
                                        stillPresent: downloads
                                            .items.contains {
                                                $0.id == item.id
                                            })
                                }
                            }
                            .padding(.vertical, 10)
                        }
                    }
                    StorageCard {
                        Button(L("ダウンロードをすべて削除"),
                               role: .destructive) {
                            confirmDeleteAll = true
                        }
                        .padding(.vertical, 12)
                        .frame(maxWidth: .infinity,
                               alignment: .leading)
                    }
                }
                if orphanBytes > 0 {
                    // 記録に無い実ファイルだけ残っている場合の
                    // 削除手段（取得中・再生中・直近更新分は除く）
                    StorageCard {
                        StorageSizeRow(
                            title: L("記録にないファイル"),
                            bytes: orphanBytes,
                            measuring: measuring) {
                            confirmOrphans = true
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 16)
        }
        .ytSheetInnerBackground()
        .tint(YTColor.blue)
        .navigationTitle(LK("ダウンロード済み"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(YTColor.background, for: .navigationBar)
        .task(id: signature) { await measure() }
        .confirmationDialog(L("ダウンロードをすべて削除しますか？"),
                            isPresented: $confirmDeleteAll,
                            titleVisibility: .visible) {
            Button(L("削除"), role: .destructive) {
                if playingDownloadPresent {
                    // 全削除APIは再生中分だけ残せないため、
                    // 再生中は全削除自体を行わない
                    deleteError = L(
                        "再生中の動画があるため、すべて削除はできません。再生を止めてから削除してください。")
                } else {
                    downloads.deleteAll()
                    checkDeleteResult(
                        stillPresent: !downloads.items.isEmpty)
                }
            }
            Button(L("キャンセル"), role: .cancel) {}
        } message: {
            Text(verbatim: L("保存済みの動画ファイルがすべて消えます。"))
        }
        .confirmationDialog(L("記録にないファイルを削除しますか？"),
                            isPresented: $confirmOrphans,
                            titleVisibility: .visible) {
            Button(L("削除"), role: .destructive) {
                Task { @MainActor in
                    let failures = await StorageScanner
                        .deleteDownloadsOrphans(
                            referenced: Set(
                                downloads.items.map(\.fileName)),
                            protectedIDs: protectedIDs)
                    if !failures.isEmpty {
                        let message = "孤児ファイル削除失敗"
                            + "\(failures.count)件（"
                            + failures.prefix(3)
                                .joined(separator: ", ") + "）"
                        deleteError = message
                        Diag.record(Diag.storage, message)
                    }
                    await measure()
                }
            }
            Button(L("キャンセル"), role: .cancel) {}
        } message: {
            Text(verbatim: L("ダウンロード記録から参照されていないファイルだけを消します。"))
        }
    }

    private var protectedIDs: Set<String> {
        var ids = downloads.downloadingIDs
        if let current = session.currentVideo?.id {
            ids.insert(current)
        }
        return ids
    }

    private func measure() async {
        measureGeneration += 1
        let generation = measureGeneration
        measuring = true
        let targets = downloads.items.map {
            ($0.id, downloads.fileURL(for: $0))
        }
        let referenced = Set(downloads.items.map(\.fileName))
        let protected = protectedIDs
        async let sizes = Task.detached(priority: .utility) {
            Dictionary(
                targets.map {
                    ($0.0, StorageScanner.fileBytes(at: $0.1))
                },
                uniquingKeysWith: { first, _ in first })
        }.value
        async let orphans = StorageScanner
            .downloadsOrphanBytes(referenced: referenced,
                                  protectedIDs: protected)
        let (sizeValue, orphanValue) = await (sizes, orphans)
        guard generation == measureGeneration,
              !Task.isCancelled else { return }
        rowSizes = sizeValue
        orphanBytes = orphanValue
        measuring = false
    }

    /// 削除失敗（lastError）と記録の永続化不整合を
    /// 画面と診断へ出す。タイトル・IDは含めない。
    /// 照合はID集合で照合時点の状態と比べ、連続削除・
    /// 照合中の新規登録では誤報しない（世代ガード＋再照合）
    private func checkDeleteResult(stillPresent: Bool) {
        var problems: [String] = []
        if stillPresent {
            problems.append(
                "ダウンロード削除後も"
                    + "\(downloads.items.count)件残存"
                    + " lastError="
                    + (downloads.lastError ?? "なし"))
        }
        checkGeneration += 1
        let generation = checkGeneration
        Task { @MainActor in
            var problems = problems
            var mismatch: String?
            for attempt in 0..<4 {
                guard generation == checkGeneration
                else { return }
                let currentIDs = Set(downloads.items.map(\.id))
                let persisted = persistedRecordIDs(
                    key: "ytlite.downloads")
                if persisted == currentIDs {
                    mismatch = nil
                    break
                }
                mismatch = "ダウンロード記録の永続化不整合"
                    + "（メモリ\(currentIDs.count)件"
                    + " 保存\(persisted.map { String($0.count) } ?? "読取不可")件）"
                if attempt < 3 {
                    try? await Task.sleep(
                        nanoseconds: 300_000_000)
                }
            }
            guard generation == checkGeneration else { return }
            if let mismatch { problems.append(mismatch) }
            guard !problems.isEmpty else {
                deleteError = nil
                return
            }
            let message = problems.joined(separator: "／")
            deleteError = message
            Diag.record(Diag.storage, message)
        }
    }
}

// MARK: - キャッシュ詳細

private struct CacheDetailView: View {
    @State private var snapshot: StorageSnapshot?
    @State private var busy = false
    @State private var measuring = true
    @State private var measureGeneration = 0
    @State private var info: StorageInfo?
    @State private var deleteError: String?
    @State private var confirm: ConfirmAction?

    private enum ConfirmAction: Identifiable {
        case folder, temporary, looseFiles
        case urlCacheEntry(String)
        var id: String {
            switch self {
            case .folder: return "folder"
            case .temporary: return "temporary"
            case .looseFiles: return "loose"
            case .urlCacheEntry(let name): return "url:" + name
            }
        }
        var title: String {
            switch self {
            case .folder:
                return L("キャッシュフォルダをすべて削除しますか？")
            case .temporary:
                return L("一時ファイルをすべて削除しますか？")
            case .looseFiles:
                return L("直下のファイルを削除しますか？")
            case .urlCacheEntry:
                return L("HTTPキャッシュを削除しますか？")
            }
        }
        var message: String {
            switch self {
            case .folder:
                return L("歌詞キャッシュとシステム管理分（Snapshots）を除く、キャッシュフォルダの中身がすべて消えます。HTTPキャッシュも消えます。再表示時に取り直すため一時的に遅くなります。")
            case .temporary:
                return L("一時ファイルがすべて消えます。")
            case .looseFiles:
                return L("キャッシュフォルダ直下のファイルだけを消します。")
            case .urlCacheEntry:
                return L("この項目はHTTPキャッシュです。消すと画像等のHTTPキャッシュ全体が消えます。")
            }
        }
    }

    var body: some View {
        StorageDetailPage(title: LK("キャッシュ")) {
                if let deleteError {
                    storageErrorBanner(deleteError)
                }
                StorageCard(title: L("キャッシュ")) {
                    info = StorageInfo(
                        title: L("キャッシュ"),
                        message: L("画像等のHTTPキャッシュ（上限128MB）と一時ファイルの合計。歌詞キャッシュとシステム管理分（Snapshots）は含まない。消すと再表示時に取り直すため一時的に遅くなる。"))
                } content: {
                    StorageSizeRow(
                        title: L("キャッシュフォルダ"),
                        bytes: snapshot?.caches ?? 0,
                        deleteDisabled: busy,
                        measuring: measuring) {
                        confirm = .folder
                    }
                    ForEach(snapshot?.cacheEntries ?? []) { entry in
                        storageDivider().padding(.leading, 16)
                        StorageSizeRow(
                            title: entry.name,
                            bytes: entry.bytes,
                            caption: true,
                            leadingPadding: 16,
                            verticalPadding: 6,
                            deleteDisabled: busy,
                            measuring: measuring) {
                            // URLCache項目は全体が消えるため確認。
                            // それ以外の個別項目はその項目だけ消える
                            if StorageScanner
                                .isURLCacheEntry(entry.name) {
                                confirm = .urlCacheEntry(entry.name)
                            } else {
                                run {
                                    await StorageScanner
                                        .clearCacheEntry(entry.name)
                                }
                            }
                        }
                    }
                    if (snapshot?.cacheLooseFiles ?? 0) > 0 {
                        storageDivider().padding(.leading, 16)
                        StorageSizeRow(
                            title: L("直下のファイル"),
                            bytes: snapshot?.cacheLooseFiles ?? 0,
                            caption: true,
                            leadingPadding: 16,
                            verticalPadding: 6,
                            deleteDisabled: busy,
                            measuring: measuring) {
                            confirm = .looseFiles
                        }
                    }
                    if (snapshot?.systemCache ?? 0) > 0 {
                        // 削除できない分は「その他」計上だが、
                        // 内訳としてここにも出す（削除ボタンなし）
                        storageDivider().padding(.leading, 16)
                        StorageSizeRow(
                            title: L("システム管理分（削除不可）"),
                            bytes: snapshot?.systemCache ?? 0,
                            caption: true,
                            leadingPadding: 16,
                            verticalPadding: 6,
                            measuring: measuring)
                    }
                    storageDivider()
                    StorageSizeRow(
                        title: L("一時ファイル"),
                        bytes: snapshot?.temporary ?? 0,
                        deleteDisabled: busy,
                        measuring: measuring) {
                        confirm = .temporary
                    }
                }
        }
        .task { await measure() }
        .onAppear {
            if snapshot != nil && !measuring && !busy {
                Task { await measure() }
            }
        }
        .storageInfoSheet($info)
        .confirmationDialog(confirm?.title ?? "",
                            isPresented: Binding(
                                get: { confirm != nil },
                                set: { if !$0 { confirm = nil } }),
                            titleVisibility: .visible) {
            Button(L("削除"), role: .destructive) {
                if let confirm { perform(confirm) }
                confirm = nil
            }
            Button(L("キャンセル"), role: .cancel) {
                confirm = nil
            }
        } message: {
            Text(confirm?.message ?? "")
        }
    }

    private func perform(_ action: ConfirmAction) {
        switch action {
        case .folder:
            run { await StorageScanner.clearCacheFolder() }
        case .temporary:
            run { await StorageScanner.clearTemporary() }
        case .looseFiles:
            run { await StorageScanner.clearCacheLooseFiles() }
        case .urlCacheEntry(let name):
            run { await StorageScanner.clearCacheEntry(name) }
        }
    }

    private func measure() async {
        measureGeneration += 1
        let generation = measureGeneration
        measuring = true
        let scanned = await StorageScanner.scan()
        guard generation == measureGeneration else { return }
        snapshot = scanned
        measuring = false
    }

    private func run(
        _ operation: @escaping () async -> [String]) {
        guard !busy else { return }
        busy = true
        deleteError = nil
        // @State更新を背景スレッドで行わないようMainActor固定
        // （ファイル削除自体はdetached側で走る）
        Task { @MainActor in
            let failures = await operation()
            try? await Task.sleep(nanoseconds: 600_000_000)
            await measure()
            busy = false
            if !failures.isEmpty {
                let message = "キャッシュ削除失敗"
                    + "\(failures.count)件（"
                    + failures.prefix(3)
                        .joined(separator: ", ") + "）"
                deleteError = message
                Diag.record(Diag.storage, message)
            }
        }
    }
}

// MARK: - Webサイトデータ詳細

private struct WebDataDetailView: View {
    @State private var snapshot: StorageSnapshot?
    @State private var busy = false
    @State private var measuring = true
    @State private var measureGeneration = 0
    @State private var confirmDeleteAll = false
    @State private var info: StorageInfo?

    var body: some View {
        StorageDetailPage(title: LK("Webサイトデータ")) {
                StorageCard(title: L("Webサイトデータ")) {
                    info = StorageInfo(
                        title: L("Webサイトデータ"),
                        message: L("公式ページ表示のWebView分。「Webキャッシュのみ削除」ではキャッシュだけ、「すべて削除」では全データが消える。"))
                } content: {
                    StorageSizeRow(
                        title: L("Webサイトデータ"),
                        bytes: snapshot?.webKit ?? 0,
                        measuring: measuring)
                    storageDivider()
                    Button(L("Webキャッシュのみ削除")) {
                        run { await StorageScanner.clearWebCache() }
                    }
                    .disabled(busy || measuring)
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    storageDivider()
                    Button(L("Webサイトデータをすべて削除"),
                           role: .destructive) {
                        confirmDeleteAll = true
                    }
                    .disabled(busy || measuring)
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
        }
        .task { await measure() }
        .onAppear {
            if snapshot != nil && !measuring && !busy {
                Task { await measure() }
            }
        }
        .storageInfoSheet($info)
        .confirmationDialog(L("Webサイトデータをすべて削除しますか？"),
                            isPresented: $confirmDeleteAll,
                            titleVisibility: .visible) {
            Button(L("削除"), role: .destructive) {
                run { await StorageScanner.clearAllWebData() }
            }
            Button(L("キャンセル"), role: .cancel) {}
        } message: {
            Text(verbatim: L("WebView側のデータが消えます。アプリ内に保存したログイン情報は消えません。"))
        }
    }

    private func measure() async {
        measureGeneration += 1
        let generation = measureGeneration
        measuring = true
        let scanned = await StorageScanner.scan()
        guard generation == measureGeneration else { return }
        snapshot = scanned
        measuring = false
    }

    private func run(_ operation: @escaping () async -> Void) {
        guard !busy else { return }
        busy = true
        // @StateだけのViewではヘルパー経由のTaskが背景で走り、
        // WebKit削除と@State更新が背景スレッドになるため
        // MainActorに固定する
        Task { @MainActor in
            await operation()
            // WebKitは反映が遅れるため少し待って再計測
            try? await Task.sleep(nanoseconds: 600_000_000)
            await measure()
            busy = false
        }
    }
}

// MARK: - アプリ内データ詳細

private enum AppDataKind: CaseIterable {
    case feed, avatar, dearrow, history, search, seenShorts

    var title: String {
        switch self {
        case .feed: return L("フィードキャッシュ")
        case .avatar: return L("アバター解決キャッシュ")
        case .dearrow: return L("DeArrowキャッシュ")
        case .history: return L("視聴履歴")
        case .search: return L("検索履歴")
        case .seenShorts: return L("視聴済みショート")
        }
    }

    var keys: [String] {
        switch self {
        case .feed:
            // アカウント分離後はキーがログイン状態ごとに
            // 増えるため、接頭辞で全て拾う
            return UserDefaults.standard
                .dictionaryRepresentation().keys
                .filter { $0.hasPrefix("ytlite.feedCache.") }
        case .avatar:
            // LRU順（avatarURLOrder）も計上・削除対象に含める
            // （clearAll側でも消える）
            return ["ytlite.avatarURLs",
                    "ytlite.avatarURLOrder",
                    "ytlite.videoChannelIDs",
                    "ytlite.videoChannelTitles"]
        case .dearrow:
            return ["ytlite.dearrow"]
        case .history:
            return ["ytlite.watchHistory", "ytlite.hiddenHistoryIDs"]
        case .search:
            // Music側の検索履歴も同じ行で計上・削除する
            return ["ytlite.searchHistory",
                    "ytlite.musicSearchHistory"]
        case .seenShorts:
            // 「興味なし」記録も同じ行で計上・削除する
            return ["ytlite.seenShorts",
                    "ytlite.notInterestedShorts"]
        }
    }

    var bytes: Int64 { StorageScanner.defaultsBytes(keys: keys) }

    static var totalBytes: Int64 {
        allCases.reduce(0) { $0 + $1.bytes }
    }

    func clear() {
        switch self {
        case .feed: FeedCache.clear()
        // 呼び出しはUI操作（メインスレッド）だけ
        case .avatar:
            MainActor.assumeIsolated { AvatarStore.shared.clearAll() }
        case .dearrow:
            MainActor.assumeIsolated { DeArrowStore.shared.clearAll() }
        case .history:
            LocalWatchHistory.clear()
            Settings.hiddenHistoryIDs = []
        case .search:
            Settings.searchHistory = []
            UserDefaults.standard.removeObject(
                forKey: "ytlite.musicSearchHistory")
        case .seenShorts:
            SeenShorts.clear()
            NotInterestedShorts.clear()
        }
    }
}

private struct AppDataDetailView: View {
    @State private var confirmKind: AppDataKind?
    @State private var info: StorageInfo?
    @State private var deleteError: String?
    /// 容量はbody評価のたびに直列化せず、計測時に求める
    @State private var bytesByKind: [String: Int64] = [:]
    @State private var measuring = true
    @State private var measureGeneration = 0

    var body: some View {
        StorageDetailPage(title: LK("アプリ内データ")) {
                if let deleteError {
                    storageErrorBanner(deleteError)
                }
                StorageCard(title: L("アプリ内データ")) {
                    info = StorageInfo(
                        title: L("アプリ内データ"),
                        message: L("設定ファイル内に保存される分で、合計には既に含まれている（二重計上していない）。"))
                } content: {
                    ForEach(Array(AppDataKind.allCases.enumerated()),
                            id: \.offset) { index, kind in
                        if index > 0 { storageDivider() }
                        StorageSizeRow(
                            title: kind.title,
                            bytes: bytesByKind[kind.title] ?? 0,
                            measuring: measuring) {
                            // 履歴系は一括削除と同等の範囲のため
                            // 確認を挟む。キャッシュ系は即削除
                            if kind == .history || kind == .search
                                || kind == .seenShorts {
                                confirmKind = kind
                            } else {
                                kind.clear()
                                checkCleared(kind)
                                Task { await measure() }
                            }
                        }
                    }
                }
        }
        .task { await measure() }
        .onAppear {
            if !bytesByKind.isEmpty && !measuring {
                Task { await measure() }
            }
        }
        .storageInfoSheet($info)
        .confirmationDialog(confirmTitle,
                            isPresented: Binding(
                                get: { confirmKind != nil },
                                set: {
                                    if !$0 { confirmKind = nil }
                                }),
                            titleVisibility: .visible) {
            Button(L("削除"), role: .destructive) {
                if let kind = confirmKind {
                    kind.clear()
                    checkCleared(kind)
                    Task { await measure() }
                }
                confirmKind = nil
            }
            Button(L("キャンセル"), role: .cancel) {
                confirmKind = nil
            }
        } message: {
            Text(confirmMessage)
        }
    }

    private var confirmTitle: String {
        switch confirmKind {
        case .some(.history):
            return L("視聴履歴をクリアしますか？")
        case .some(.search):
            return L("検索履歴をクリアしますか？")
        case .some(.seenShorts):
            return L("視聴済みショートの記録をクリアしますか？")
        default: return ""
        }
    }

    private var confirmMessage: String {
        switch confirmKind {
        case .some(.history):
            return L("このアプリで記録した履歴が消えます。サーバー側の履歴は消えません。")
        case .some(.search):
            return L("動画とMusicの検索履歴が消えます。")
        case .some(.seenShorts):
            return L("視聴済みと「興味なし」の記録が消え、見たショートが再び表示される場合があります。")
        default: return ""
        }
    }

    private func measure() async {
        measureGeneration += 1
        let generation = measureGeneration
        measuring = true
        let measured = await Task.detached(priority: .utility) {
            Dictionary(
                AppDataKind.allCases.map {
                    ($0.title, $0.bytes)
                },
                uniquingKeysWith: { first, _ in first })
        }.value
        guard generation == measureGeneration else { return }
        bytesByKind = measured
        measuring = false
    }

    /// 削除後に記録が残っていないか照合する。
    /// 空配列を書き戻す種類は中身が空かで見る。
    /// フィードは取得中の保存が書き戻すことがあるため、
    /// 残っていたら少し待ってもう一度消してから判定する
    private func checkCleared(_ kind: AppDataKind) {
        func remainingKeys() -> [String] {
            switch kind {
            case .history, .search:
                return kind.keys.filter { key in
                    if let array = UserDefaults.standard
                        .array(forKey: key) {
                        return !array.isEmpty
                    }
                    return UserDefaults.standard
                        .object(forKey: key) != nil
                }
            default:
                return kind.keys.filter {
                    UserDefaults.standard.object(forKey: $0) != nil
                }
            }
        }
        let remaining = remainingKeys()
        guard !remaining.isEmpty else {
            deleteError = nil
            return
        }
        if kind == .feed {
            Task { @MainActor in
                try? await Task.sleep(
                    nanoseconds: 1_500_000_000)
                FeedCache.clear()
                await measure()
                let still = remainingKeys()
                guard !still.isEmpty else {
                    deleteError = nil
                    return
                }
                let message =
                    "アプリ内データ削除後も記録が残存: "
                    + still.joined(separator: ", ")
                deleteError = message
                Diag.record(Diag.storage, message)
            }
            return
        }
        let message = "アプリ内データ削除後も記録が残存: "
            + remaining.joined(separator: ", ")
        deleteError = message
        Diag.record(Diag.storage, message)
    }
}

// MARK: - Musicキャッシュ曲一覧（別ページ）

struct MusicCacheListView: View {
    @ObservedObject private var musicCache = MusicCacheStore.shared
    @State private var deleteError: String?
    /// アートワーク実寸法の測定結果（キー→"720×720px"）。
    /// 描画のたびにファイルを読まないよう一覧表示時に
    /// まとめて測り、画質変更でファイルが替わったら測り直す
    @State private var artworkSizes: [String: String] = [:]
    /// 行の実ファイル容量と歌詞提供元。描画のたびに行ごとに
    /// statし直さず、上と同じ測定でまとめて求める。
    /// 提供元はキー無し=歌詞なし、空文字=提供元不明、
    /// それ以外はLyricsProviderのrawValueか保存済み提供元名
    @State private var rowFileSizes: [String: Int64] = [:]
    @State private var rowLyricsProvider: [String: String] = [:]
    /// ヘッダーの実測合計（孤児・歌詞込み）。内訳行と一致させる
    @State private var actualBytes: Int64?
    @State private var orphanBytes: Int64 = 0
    @State private var confirmOrphans = false
    /// 測定・照合の世代。detachedはキャンセルが伝わらない
    /// ため、古い測定結果は世代で捨てる
    @State private var measureGeneration = 0
    @State private var totalsGeneration = 0
    @State private var checkGeneration = 0

    /// 歌詞キャッシュJSONから提供元だけ読むための軽量形
    private struct LyricsCacheProvider: Decodable {
        var providerName: String?
        var provider: LyricsProvider?
    }

    /// 歌詞キャッシュがあれば提供元（不明なら空文字）、
    /// 無ければnil
    nonisolated private static func lyricsProvider(
        videoID: String) -> String? {
        let url = MusicCacheStore
            .lyricsCacheFileURL(videoID: videoID)
        guard FileManager.default
            .fileExists(atPath: url.path) else { return nil }
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(
                LyricsCacheProvider.self, from: data)
        else { return "" }
        return decoded.provider?.rawValue
            ?? decoded.providerName ?? ""
    }

    private var artworkSignature: String {
        musicCache.items.map {
            "\($0.id)|\($0.artworkFileName ?? "")"
                + "|\($0.artworkBytes ?? 0)|\($0.bytes)"
        }.joined(separator: ",")
    }

    private func artworkKey(
        _ item: MusicCacheStore.Item) -> String {
        "\(item.id)|\(item.artworkFileName ?? "")"
            + "|\(item.artworkBytes ?? 0)"
    }

    var body: some View {
        List {
            if let deleteError {
                Section {
                    storageErrorBanner(deleteError)
                        .listRowBackground(Color.clear)
                }
            }
            Section {
                ForEach(musicCache.items) { item in
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(alignment: .firstTextBaseline,
                                   spacing: 8) {
                                Text(item.title).lineLimit(2)
                                    .foregroundColor(
                                        YTColor.primaryText)
                                if let lyrics = lyricsLabel(item) {
                                    Spacer(minLength: 0)
                                    Text(lyrics)
                                        .font(.caption)
                                        .foregroundColor(
                                            YTColor.secondaryText)
                                        .lineLimit(1)
                                        .fixedSize()
                                }
                            }
                            Text(subtitle(item))
                                .font(.caption)
                                .foregroundColor(YTColor.secondaryText)
                                .lineLimit(1)
                            if !qualityText(item).isEmpty {
                                Text(qualityText(item))
                                    .font(.caption)
                                    .foregroundColor(
                                        YTColor.secondaryText)
                                    .lineLimit(1)
                            }
                        }
                        Spacer()
                        Text(Format.fileSize(
                            rowFileSizes[item.id]
                                ?? item.bytes
                                    + (item.artworkBytes ?? 0)))
                            .font(.caption)
                            .foregroundColor(YTColor.secondaryText)
                    }
                    .listRowBackground(YTColor.surface)
                    .swipeActions(edge: .trailing) {
                        Button(L("削除"), role: .destructive) {
                            musicCache.delete(item)
                            checkDeleteResult(
                                stillPresent: musicCache.items
                                    .contains { $0.id == item.id })
                        }
                        .tint(.red)
                    }
                }
            } header: {
                Text(verbatim: Lf(
                    "%@曲・%@", "\(musicCache.items.count)",
                    Format.fileSize(
                        actualBytes ?? musicCache.totalBytes)))
            }
            if orphanBytes > 0 {
                Section {
                    HStack(spacing: 12) {
                        Text(verbatim: L("記録にないファイル"))
                            .foregroundColor(YTColor.primaryText)
                        Spacer()
                        Text(Format.fileSize(orphanBytes))
                            .font(.caption)
                            .foregroundColor(YTColor.secondaryText)
                        deleteButton(disabled: false) {
                            confirmOrphans = true
                        }
                    }
                    .listRowBackground(YTColor.surface)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .ytSheetInnerBackground()
        .navigationTitle(LK("キャッシュ済みの曲"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(YTColor.background, for: .navigationBar)
        .overlay {
            if musicCache.items.isEmpty && orphanBytes == 0
                    && actualBytes != nil {
                Text(verbatim: L("まだキャッシュがありません"))
                    .foregroundColor(YTColor.secondaryText)
            }
        }
        .confirmationDialog(L("記録にないファイルを削除しますか？"),
                            isPresented: $confirmOrphans,
                            titleVisibility: .visible) {
            Button(L("削除"), role: .destructive) {
                Task { @MainActor in
                    let failures = await StorageScanner
                        .deleteMusicOrphans(
                            referenced: referencedFileNames,
                            keepLyricsIDs: Set(
                                musicCache.items.map(\.id)),
                            protectedIDs: protectedIDs)
                    musicCache.invalidateLyricsCacheBytes()
                    if !failures.isEmpty {
                        let message = "孤児ファイル削除失敗"
                            + "\(failures.count)件（"
                            + failures.prefix(3)
                                .joined(separator: ", ") + "）"
                        deleteError = message
                        Diag.record(Diag.storage, message)
                    }
                    await refreshTotals()
                }
            }
            Button(L("キャンセル"), role: .cancel) {}
        } message: {
            Text(verbatim: L("キャッシュ記録から参照されていない音声・アートワーク・歌詞ファイルだけを消します。取得中・再生中の分は除きます。"))
        }
        .task(id: artworkSignature) {
            await measureRows()
        }
        .task {
            // 表示中に歌詞が保存・更新された分や、実ファイル
            // 容量の変化を反映する（署名は曲一覧しか見ない
            // ため、定期的に裏で測り直す）
            while !Task.isCancelled {
                try? await Task.sleep(
                    nanoseconds: 5_000_000_000)
                guard !Task.isCancelled else { break }
                await refreshLyricsAndTotals()
            }
        }
    }

    private var referencedFileNames: Set<String> {
        Set(musicCache.items.map(\.fileName))
            .union(musicCache.items.compactMap(
                \.artworkFileName))
    }

    private var protectedIDs: Set<String> {
        var ids = musicCache.downloadingIDs
        if let protected = musicCache.protectedID {
            ids.insert(protected)
        }
        return ids
    }

    private func refreshTotals() async {
        totalsGeneration += 1
        let generation = totalsGeneration
        async let actual = StorageScanner
            .musicCacheActualBytes()
        async let orphans = StorageScanner.musicOrphanBytes(
            referenced: referencedFileNames,
            keepLyricsIDs: Set(musicCache.items.map(\.id)),
            protectedIDs: protectedIDs)
        let (actualValue, orphanValue) =
            await (actual, orphans)
        guard generation == totalsGeneration else { return }
        actualBytes = actualValue
        orphanBytes = orphanValue
    }

    private func refreshLyricsAndTotals() async {
        let lyricsIDs = musicCache.items.map(\.id)
        let providers = await Task.detached(
            priority: .utility) { () -> [String: String] in
            var result: [String: String] = [:]
            for id in lyricsIDs {
                if let provider = Self.lyricsProvider(
                    videoID: id) {
                    result[id] = provider
                }
            }
            return result
        }.value
        guard !Task.isCancelled else { return }
        if providers != rowLyricsProvider {
            rowLyricsProvider = providers
        }
        await refreshTotals()
    }

    private func measureRows() async {
        measureGeneration += 1
        let generation = measureGeneration
        // 行容量はパスだけ組み立てて裏でstatする
        // （メインスレッドで曲数分statしない）
        let musicDirectory = StorageScanner.documentsURL?
            .appendingPathComponent("MusicCache",
                                    isDirectory: true)
        let rowTargets: [(String, [URL])] =
            musicCache.items.map { item in
                var urls: [URL] = []
                if let musicDirectory {
                    urls.append(musicDirectory
                        .appendingPathComponent(item.fileName))
                    if let artwork = item.artworkFileName {
                        urls.append(musicDirectory
                            .appendingPathComponent(artwork))
                    }
                }
                urls.append(MusicCacheStore
                    .lyricsCacheFileURL(videoID: item.id))
                return (item.id, urls)
            }
        let lyricsIDs = musicCache.items.map(\.id)
        async let sizes = Task.detached(
            priority: .utility) { () -> [String: Int64] in
            Dictionary(
                rowTargets.map { target in
                    (target.0, target.1.reduce(Int64(0)) {
                        $0 + StorageScanner.fileBytes(at: $1)
                    })
                },
                uniquingKeysWith: { first, _ in first })
        }.value
        async let providers = Task.detached(
            priority: .utility) { () -> [String: String] in
            var result: [String: String] = [:]
            for id in lyricsIDs {
                if let provider = Self.lyricsProvider(
                    videoID: id) {
                    result[id] = provider
                }
            }
            return result
        }.value
        let (sizeValue, providerValue) =
            await (sizes, providers)
        guard generation == measureGeneration,
              !Task.isCancelled else { return }
        rowFileSizes = sizeValue
        rowLyricsProvider = providerValue
        await refreshTotals()
        guard generation == measureGeneration,
              !Task.isCancelled else { return }
        let targets: [(String, URL)] =
            musicCache.items.compactMap { item in
                guard let url = musicCache
                    .artworkFileURL(for: item)?.url
                else { return nil }
                return (artworkKey(item), url)
            }
        guard !targets.isEmpty else {
            artworkSizes = [:]
            return
        }
        // ヘッダー読みだけとはいえ曲数分あるため
        // メインスレッドでは測らない。detachedへは
        // キャンセルが伝わらないため世代で捨てる
        let artworkGeneration = measureGeneration
        let measured = await Task.detached(
            priority: .utility) { () -> [String: String] in
            var result: [String: String] = [:]
            for (key, url) in targets {
                if let size = MusicCacheStore
                    .artworkPixelSize(at: url) {
                    result[key] =
                        "\(size.width)×\(size.height)px"
                }
            }
            return result
        }.value
        guard artworkGeneration == measureGeneration,
              !Task.isCancelled else { return }
        artworkSizes = measured
    }

    /// 削除失敗（lastError）と記録の永続化不整合を
    /// 画面と診断へ出す。曲名・IDは含めない。
    /// 照合はID集合で照合時点の状態と比べ、連続削除・
    /// 照合中の新規登録では誤報しない（世代ガード＋再照合）
    private func checkDeleteResult(stillPresent: Bool) {
        var problems: [String] = []
        if stillPresent {
            problems.append(
                "Musicキャッシュ削除後も残存"
                    + "（再生中の曲の可能性） lastError="
                    + (musicCache.lastError ?? "なし"))
        }
        checkGeneration += 1
        let generation = checkGeneration
        Task { @MainActor in
            var problems = problems
            var mismatch: String?
            for attempt in 0..<4 {
                await Task.detached(priority: .utility) {
                    MusicCacheStore.shared
                        .flushPersistedItems()
                }.value
                guard generation == checkGeneration
                else { return }
                let currentIDs = Set(musicCache.items.map(\.id))
                let persisted = persistedRecordIDs(
                    key: "ytlite.musicCache.items")
                if persisted == currentIDs {
                    mismatch = nil
                    break
                }
                mismatch =
                    "Musicキャッシュ記録の永続化不整合"
                    + "（メモリ\(currentIDs.count)件"
                    + " 保存\(persisted.map { String($0.count) } ?? "読取不可")件）"
                if attempt < 3 {
                    try? await Task.sleep(
                        nanoseconds: 300_000_000)
                    guard generation == checkGeneration
                    else { return }
                }
            }
            if let mismatch { problems.append(mismatch) }
            guard !problems.isEmpty else {
                deleteError = nil
                return
            }
            let message = problems.joined(separator: "／")
            deleteError = message
            Diag.record(Diag.storage, message)
        }
    }

    private func subtitle(_ item: MusicCacheStore.Item) -> String {
        var parts: [String] = []
        if !item.artist.isEmpty { parts.append(item.artist) }
        if !item.playlistTitles.isEmpty {
            parts.append(item.playlistTitles.joined(separator: "・"))
        }
        return parts.joined(separator: " / ")
    }

    /// 音質（実ファイル容量÷実長の平均ビットレート）と
    /// アートワーク実寸法。どちらも取れない間は空
    private func qualityText(
        _ item: MusicCacheStore.Item) -> String {
        var parts: [String] = []
        if let codec = item.audioCodec {
            parts.append(codec)
        }
        if let rate = item.audioSampleRate, rate > 0 {
            let khz = Double(rate) / 1000
            parts.append(khz == khz.rounded()
                         ? "\(Int(khz))kHz"
                         : String(format: "%.1fkHz", khz))
        }
        if let kbps = musicCache.audioBitrateKbps(for: item) {
            // 直接記録した値はそのまま、逆算分だけ「約」を付ける
            parts.append(item.audioBitrateKbps != nil
                         ? "\(kbps)kbps"
                         : Lf("約%@kbps", "\(kbps)"))
        }
        if item.artworkFileName == nil {
            parts.append(L("アートワークなし"))
        } else if let size = artworkSizes[artworkKey(item)] {
            parts.append(size)
        }
        return parts.joined(separator: " / ")
    }

    /// 曲名の横に出す歌詞提供元。歌詞が無い曲は出さない
    private func lyricsLabel(
        _ item: MusicCacheStore.Item) -> String? {
        guard let provider = rowLyricsProvider[item.id]
        else { return nil }
        if provider.isEmpty {
            return L("歌詞あり")
        }
        let name = LyricsProvider(rawValue: provider)?
            .displayName ?? provider
        return Lf("歌詞: %@", name)
    }
}

