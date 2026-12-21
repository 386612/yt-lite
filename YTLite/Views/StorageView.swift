import SwiftUI
import WebKit

// MARK: - ストレージ実測
//
// 以前の設定表示は URLCache.currentDiskUsage＋メモリ分だけを数えており、
// WebKit（Cookieログイン／公式ページ表示）のデータやキャッシュフォルダの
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
            + otherLibrary + temporary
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
    static var webKitURL: URL? {
        libraryURL?.appendingPathComponent("WebKit", isDirectory: true)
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

    static func scan() async -> StorageSnapshot {
        await Task.detached(priority: .utility) {
            var snapshot = StorageSnapshot()
            let documents = documentsURL
            let downloads = documents?
                .appendingPathComponent("Downloads", isDirectory: true)
            snapshot.downloads = size(of: downloads)
            let musicCache = documents?
                .appendingPathComponent("MusicCache", isDirectory: true)
            snapshot.musicCache = size(of: musicCache)
            snapshot.otherDocuments = max(size(of: documents)
                                          - snapshot.downloads
                                          - snapshot.musicCache, 0)
            snapshot.caches = size(of: cachesURL)
            snapshot.webKit = size(of: webKitURL)
            snapshot.otherLibrary = max(size(of: libraryURL)
                                        - snapshot.caches
                                        - snapshot.webKit, 0)
            snapshot.temporary = size(
                of: FileManager.default.temporaryDirectory)
            if let cachesURL,
               let names = try? FileManager.default
                   .contentsOfDirectory(atPath: cachesURL.path) {
                snapshot.cacheEntries = names.map { name in
                    StorageSnapshot.CacheEntry(
                        name: name,
                        bytes: size(of: cachesURL
                            .appendingPathComponent(name)))
                }
                .filter { $0.bytes > 0 }
                .sorted { $0.bytes > $1.bytes }
            }
            if let documents {
                snapshot.freeBytes = try? documents.resourceValues(
                    forKeys: [.volumeAvailableCapacityForImportantUsageKey])
                    .volumeAvailableCapacityForImportantUsage
            }
            return snapshot
        }.value
    }

    /// 設定行の合計表示用（内訳なし）
    static func totalSize() async -> Int64 {
        await Task.detached(priority: .utility) {
            size(of: documentsURL) + size(of: libraryURL)
                + size(of: FileManager.default.temporaryDirectory)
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

    /// ディレクトリの中身だけ消す（フォルダ自体は残す）
    static func clearContents(of url: URL?) {
        guard let url,
              let names = try? FileManager.default
                  .contentsOfDirectory(atPath: url.path) else { return }
        for name in names {
            try? FileManager.default.removeItem(
                at: url.appendingPathComponent(name))
        }
    }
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
    @State private var measuring = false
    @State private var busy = false
    @State private var confirm: ConfirmAction?

    private enum ConfirmAction: Identifiable {
        case allCaches, allDownloads, allMusicCache, webAll, history
        var id: Int { hashValue }
        var title: String {
            switch self {
            case .allCaches: return L("キャッシュをすべてクリアしますか？")
            case .allDownloads: return L("ダウンロードをすべて削除しますか？")
            case .allMusicCache:
                return L("Musicキャッシュをすべて削除しますか？")
            case .webAll: return L("Webサイトデータをすべて削除しますか？")
            case .history: return L("視聴履歴をクリアしますか？")
            }
        }
        var message: String {
            switch self {
            case .allCaches:
                return L("ダウンロード・Musicキャッシュ・履歴・設定・ログイン情報は消えません。再表示時に取り直すため一時的に遅くなります。")
            case .allDownloads:
                return L("保存済みの動画ファイルがすべて消えます。")
            case .allMusicCache:
                return L("キャッシュ済みのプレイリスト曲がすべて消えます。再生すればまた貯まります。")
            case .webAll:
                return L("Cookieを含むWebView側のデータが消えます。アプリ内に保存したログイン情報は消えませんが、次回のCookie取得時に再ログインが必要になる場合があります。")
            case .history:
                return L("このアプリで記録した履歴が消えます。サーバー側の履歴は消えません。")
            }
        }
    }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 20) {
                totalSection
                diskSection
                downloadsSection
                musicCacheSection
                memorySection
                appDataSection
                bulkSection
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 16)
        }
        .background(YTColor.background)
        .tint(YTColor.blue)
        .navigationTitle(LK("ストレージ管理"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(YTColor.background, for: .navigationBar)
        .task { await measure() }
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

    // MARK: 合計

    private var totalSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: L("使用量（実測）"))
                .font(.subheadline).foregroundColor(YTColor.secondaryText)
            HStack(alignment: .firstTextBaseline) {
                if measuring {
                    ProgressView()
                } else {
                    Text(Format.fileSize(snapshot?.total ?? 0))
                        .font(.system(size: 34, weight: .bold, design: .rounded))
                        .foregroundColor(YTColor.primaryText)
                }
                Spacer()
                Button(L("再計測")) { Task { await measure() } }
                    .font(.subheadline.weight(.semibold))
                    .disabled(measuring || busy)
            }
            if let free = snapshot?.freeBytes {
                Text(verbatim: L("端末の空き容量") + "  " + Format.fileSize(free))
                    .font(.caption).foregroundColor(YTColor.secondaryText)
            }
            Text(verbatim: L("アプリ内ファイルの実測値。iOS設定の表示とはアプリ本体分などでずれる。LiveContainer等のゲスト実行ではホスト側の集計と一致しない場合がある。"))
                .font(.caption).foregroundColor(YTColor.secondaryText)
                .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .background(YTColor.surface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    @ViewBuilder
    private func card<Content: View>(title: String? = nil,
                                     footer: String? = nil,
                                     @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title {
                Text(title).font(.headline)
                    .foregroundColor(YTColor.primaryText)
                    .padding(.horizontal, 4)
            }
            VStack(spacing: 0) { content() }
                .padding(.horizontal, 16).padding(.vertical, 6)
                .background(YTColor.surface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            if let footer {
                Text(footer).font(.caption)
                    .foregroundColor(YTColor.secondaryText)
                    .padding(.horizontal, 4)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var rowDivider: some View {
        Divider().overlay(YTColor.divider).padding(.leading, 0)
    }

    // MARK: ディスク内訳

    private var diskSection: some View {
        card(title: L("ディスク内訳")) {
            row(Lf("ダウンロード（%@件）", "\(downloads.items.count)"),
                bytes: snapshot?.downloads)
            row(L("Musicキャッシュ（プレイリスト曲・")
                + Lf("%@件）", "\(musicCache.items.count)"),
                bytes: snapshot?.musicCache)
            row(L("その他ドキュメント"), bytes: snapshot?.otherDocuments)
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: L("キャッシュフォルダ"))
                    Text(verbatim: L("画像等のHTTPキャッシュ（上限128MB）"))
                        .font(.caption).foregroundColor(YTColor.secondaryText)
                }
                Spacer()
                Text(Format.fileSize(snapshot?.caches ?? 0))
                    .foregroundColor(YTColor.secondaryText)
                deleteButton { clearCacheFolder() }
            }
            ForEach(snapshot?.cacheEntries ?? []) { entry in
                HStack {
                    Text(entry.name)
                        .font(.caption)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Text(Format.fileSize(entry.bytes))
                        .font(.caption).foregroundColor(YTColor.secondaryText)
                    deleteButton { clearCacheEntry(entry.name) }
                }
                .padding(.leading, 16)
            }
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: L("Webサイトデータ"))
                    Text(verbatim: L("Cookieログイン・公式ページ表示のWebView分"))
                        .font(.caption).foregroundColor(YTColor.secondaryText)
                }
                Spacer()
                Text(Format.fileSize(snapshot?.webKit ?? 0))
                    .foregroundColor(YTColor.secondaryText)
            }
            Button(L("Webキャッシュのみ削除")) { clearWebCache() }
                .disabled(busy)
            Button(L("Webサイトデータをすべて削除"), role: .destructive) {
                confirm = .webAll
            }
            .disabled(busy)
            HStack {
                Text(verbatim: L("一時ファイル"))
                Spacer()
                Text(Format.fileSize(snapshot?.temporary ?? 0))
                    .foregroundColor(YTColor.secondaryText)
                deleteButton { clearTemporary() }
            }
            row(L("その他ライブラリ"), bytes: snapshot?.otherLibrary)
            Text(verbatim: L("その他ドキュメント／その他ライブラリには設定・ログイン情報が含まれるため、ここでは削除できない。"))
                .font(.caption).foregroundColor(YTColor.secondaryText)
        }
    }

    // MARK: ダウンロード個別

    @ViewBuilder
    private var downloadsSection: some View {
        if !downloads.items.isEmpty {
            card(title: L("ダウンロード済み")) {
                ForEach(downloads.items) { item in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title).lineLimit(2)
                            Text(item.channelTitle)
                                .font(.caption).foregroundColor(YTColor.secondaryText)
                                .lineLimit(1)
                        }
                        Spacer()
                        Text(Format.fileSize(downloads.fileSize(for: item)))
                            .font(.caption).foregroundColor(YTColor.secondaryText)
                        deleteButton {
                            downloads.delete(item)
                            Task { await measure() }
                        }
                    }
                    .padding(.vertical, 8)
                }
                Button(L("ダウンロードをすべて削除"), role: .destructive) {
                    confirm = .allDownloads
                }
            }
        }
    }

    // MARK: Musicキャッシュ（プレイリスト曲のみ）

    private var musicCacheSection: some View {
        card(title: L("Musicキャッシュ"),
             footer: L("プレイリスト（いいねした曲を含む）内の曲だけ、再生した時に音声とアートワーク（設定画質）を保存して次回からキャッシュで再生・表示する。プレイリスト全曲の一括取得はしない（曲数分のリクエストでbot判定を悪化させるため）。上限を超えたら最後に再生したのが古い順に消す。OFFにすると保存もキャッシュ再生もしない（保存済みは残る）。「キャッシュをすべてクリア」の対象外。")) {
            Toggle(LK("プレイリスト曲をキャッシュ"),
                   isOn: $musicCacheEnabled)
            .onChange(of: musicCacheEnabled) { _, enabled in
                if enabled {
                    MusicCacheStore.shared
                        .refreshArtworkIfNeeded()
                }
            }
            if musicCacheEnabled {
            Picker(LK("上限"), selection: $musicCacheLimitMB) {
                Text("256MB").tag(256)
                Text("512MB").tag(512)
                Text("1GB").tag(1024)
                Text("2GB").tag(2048)
            }
            .onChange(of: musicCacheLimitMB) { _, _ in
                // 上限を下げたら超過分を古い順に消す
                musicCache.enforceLimit()
                Task { await measure() }
            }
            }
            HStack {
                Text(verbatim: Lf("使用量（%@曲）", "\(musicCache.items.count)"))
                Spacer()
                if !musicCache.downloadingIDs.isEmpty {
                    Text(verbatim: Lf("取得中%@件", "\(musicCache.downloadingIDs.count)"))
                        .font(.caption).foregroundColor(YTColor.secondaryText)
                }
                Text(Format.fileSize(musicCache.totalBytes)
                     + " / "
                     + Format.fileSize(
                         Settings.musicCacheLimitBytes))
                    .foregroundColor(YTColor.secondaryText)
            }
            NavigationLink {
                MusicCacheListView()
            } label: {
                HStack {
                    Text(verbatim: L("キャッシュ済みの曲"))
                        .foregroundColor(YTColor.primaryText)
                    Spacer()
                    Text(verbatim: Lf("%@曲", "\(musicCache.items.count)"))
                        .foregroundColor(YTColor.secondaryText)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(YTColor.secondaryText)
                }
                .padding(.vertical, 10)
                .contentShape(Rectangle())
            }
            .disabled(musicCache.items.isEmpty)
            if musicCache.items.isEmpty {
                Text(verbatim: L("まだキャッシュがありません"))
                    .font(.caption).foregroundColor(YTColor.secondaryText)
            } else {
                Button(L("Musicキャッシュをすべて削除"),
                       role: .destructive) {
                    confirm = .allMusicCache
                }
            }
        }
    }


    // MARK: メモリキャッシュ

    private var memorySection: some View {
        card(title: L("メモリキャッシュ"),
             footer: L("メモリ上のキャッシュはディスク使用量に含まれない。消すと再取得が増える。")) {
            HStack {
                Text(verbatim: L("画像（デコード済み）"))
                Spacer()
                Text(Format.fileSize(Int64(ImageCache.shared.currentBytes)))
                    .foregroundColor(YTColor.secondaryText)
                deleteButton {
                    ImageCache.shared.clear()
                    Task { await measure() }
                }
            }
            HStack {
                Text(verbatim: L("HTTPメモリ"))
                Spacer()
                Text(Format.fileSize(
                    Int64(URLCache.shared.currentMemoryUsage)))
                    .foregroundColor(YTColor.secondaryText)
                deleteButton {
                    URLCache.shared.removeAllCachedResponses()
                    Task { await measure() }
                }
            }
            HStack {
                Text(verbatim: Lf("応答キャッシュ（%@件）", "\(ResponseCache.shared.cachedCount)"))
                Spacer()
                deleteButton {
                    ResponseCache.shared.clearAll()
                    Task { await measure() }
                }
            }
            HStack {
                Text(verbatim: Lf("SponsorBlock（%@件）", "\(SponsorBlock.cachedCount)"))
                Spacer()
                deleteButton {
                    SponsorBlock.clearCache()
                    Task { await measure() }
                }
            }
        }
    }

    // MARK: アプリ内データ（UserDefaults）

    private var appDataSection: some View {
        card(title: L("アプリ内データ"),
             footer: L("設定ファイル内に保存される分で、合計には既に含まれている（二重計上していない）。")) {
            appDataRow(L("フィードキャッシュ"),
                       keys: ["ytlite.feedCache.home",
                              "ytlite.feedCache.subscriptions"]) {
                FeedCache.clear()
            }
            appDataRow(L("アバター解決キャッシュ"),
                       keys: ["ytlite.avatarURLs",
                              "ytlite.videoChannelIDs",
                              "ytlite.videoChannelTitles"]) {
                AvatarStore.shared.clearAll()
            }
            appDataRow(L("DeArrowキャッシュ"), keys: ["ytlite.dearrow"]) {
                DeArrowStore.shared.clearAll()
            }
            HStack {
                Text(verbatim: L("視聴履歴"))
                Spacer()
                Text(Format.fileSize(StorageScanner.defaultsBytes(
                    keys: ["ytlite.watchHistory",
                           "ytlite.hiddenHistoryIDs"])))
                    .foregroundColor(YTColor.secondaryText)
                deleteButton { confirm = .history }
            }
            appDataRow(L("検索履歴"), keys: ["ytlite.searchHistory"]) {
                Settings.searchHistory = []
            }
            appDataRow(L("視聴済みショート"), keys: ["ytlite.seenShorts"]) {
                SeenShorts.clear()
            }
        }
    }

    private var bulkSection: some View {
        card(footer: L("キャッシュフォルダ・Webキャッシュ・一時ファイル・メモリ／フィード／アバター／DeArrowキャッシュが対象。ダウンロード・Musicキャッシュ・履歴・設定・ログイン情報は消えない。")) {
            Button(L("キャッシュをすべてクリア"), role: .destructive) {
                confirm = .allCaches
            }
            .disabled(busy)
        }
    }

    // MARK: 部品

    private func row(_ title: String, bytes: Int64?) -> some View {
        HStack {
            Text(title).foregroundColor(YTColor.primaryText)
            Spacer()
            Text(Format.fileSize(bytes ?? 0))
                .foregroundColor(YTColor.secondaryText)
        }
        .padding(.vertical, 10)
    }

    private func appDataRow(_ title: String, keys: [String],
                            clear: @escaping () -> Void) -> some View {
        HStack {
            Text(title).foregroundColor(YTColor.primaryText)
            Spacer()
            Text(Format.fileSize(StorageScanner.defaultsBytes(keys: keys)))
                .foregroundColor(YTColor.secondaryText)
            deleteButton {
                clear()
                Task { await measure() }
            }
        }
    }

    private func deleteButton(_ action: @escaping () -> Void) -> some View {
        Button(role: .destructive, action: action) {
            Image(systemName: "trash")
        }
        .buttonStyle(.borderless)
        .disabled(busy)
    }

    // MARK: 操作

    private func measure() async {
        measuring = true
        snapshot = await StorageScanner.scan()
        measuring = false
    }

    /// 削除後に少し待って再計測（WebKit等は反映が遅れる）
    private func remeasureAfterDelay() {
        // WebKitの完了ハンドラ等、メイン以外から呼ばれる場合がある
        DispatchQueue.main.async {
            Task {
                try? await Task.sleep(nanoseconds: 600_000_000)
                await measure()
                busy = false
            }
        }
    }

    private func clearCacheFolder() {
        busy = true
        URLCache.shared.removeAllCachedResponses()
        Task.detached(priority: .utility) {
            StorageScanner.clearContents(of: StorageScanner.cachesURL)
            await MainActor.run { remeasureAfterDelay() }
        }
    }

    private func clearCacheEntry(_ name: String) {
        busy = true
        URLCache.shared.removeAllCachedResponses()
        Task.detached(priority: .utility) {
            if let url = StorageScanner.cachesURL?
                .appendingPathComponent(name) {
                try? FileManager.default.removeItem(at: url)
            }
            await MainActor.run { remeasureAfterDelay() }
        }
    }

    private func clearTemporary() {
        busy = true
        Task.detached(priority: .utility) {
            StorageScanner.clearContents(
                of: FileManager.default.temporaryDirectory)
            await MainActor.run { remeasureAfterDelay() }
        }
    }

    private func clearWebCache() {
        busy = true
        let types: Set<String> = [WKWebsiteDataTypeDiskCache,
                                  WKWebsiteDataTypeMemoryCache,
                                  WKWebsiteDataTypeOfflineWebApplicationCache]
        WKWebsiteDataStore.default().removeData(
            ofTypes: types, modifiedSince: .distantPast) {
            remeasureAfterDelay()
        }
    }

    private func perform(_ action: ConfirmAction) {
        switch action {
        case .allDownloads:
            downloads.deleteAll()
            Task { await measure() }
        case .allMusicCache:
            musicCache.deleteAll()
            Task { await measure() }
        case .history:
            LocalWatchHistory.clear()
            Settings.hiddenHistoryIDs = []
            Task { await measure() }
        case .webAll:
            busy = true
            WKWebsiteDataStore.default().removeData(
                ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(),
                modifiedSince: .distantPast) {
                remeasureAfterDelay()
            }
        case .allCaches:
            busy = true
            ImageCache.shared.clear()
            ResponseCache.shared.clearAll()
            SponsorBlock.clearCache()
            FeedCache.clear()
            AvatarStore.shared.clearAll()
            DeArrowStore.shared.clearAll()
            URLCache.shared.removeAllCachedResponses()
            let types: Set<String> = [WKWebsiteDataTypeDiskCache,
                                      WKWebsiteDataTypeMemoryCache,
                                      WKWebsiteDataTypeOfflineWebApplicationCache]
            WKWebsiteDataStore.default().removeData(
                ofTypes: types, modifiedSince: .distantPast) {
                Task.detached(priority: .utility) {
                    StorageScanner.clearContents(
                        of: StorageScanner.cachesURL)
                    StorageScanner.clearContents(
                        of: FileManager.default.temporaryDirectory)
                    await MainActor.run { remeasureAfterDelay() }
                }
            }
        }
    }
}

// MARK: - Musicキャッシュ曲一覧（別ページ）

struct MusicCacheListView: View {
    @ObservedObject private var musicCache = MusicCacheStore.shared

    var body: some View {
        List {
            Section {
                ForEach(musicCache.items) { item in
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title).lineLimit(2)
                                .foregroundColor(YTColor.primaryText)
                            Text(subtitle(item))
                                .font(.caption)
                                .foregroundColor(YTColor.secondaryText)
                                .lineLimit(1)
                        }
                        Spacer()
                        Text(Format.fileSize(musicCache.fileSize(for: item)))
                            .font(.caption)
                            .foregroundColor(YTColor.secondaryText)
                    }
                    .listRowBackground(YTColor.surface)
                    .swipeActions(edge: .trailing) {
                        Button(L("削除"), role: .destructive) {
                            musicCache.delete(item)
                        }
                        .tint(.red)
                    }
                }
            } header: {
                Text(verbatim: Lf("%@曲・%@", "\(musicCache.items.count)",
                                   Format.fileSize(musicCache.totalBytes)))
            }
        }
        .scrollContentBackground(.hidden)
        .background(YTColor.background)
        .navigationTitle(LK("キャッシュ済みの曲"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(YTColor.background, for: .navigationBar)
        .overlay {
            if musicCache.items.isEmpty {
                Text(verbatim: L("まだキャッシュがありません"))
                    .foregroundColor(YTColor.secondaryText)
            }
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
}
