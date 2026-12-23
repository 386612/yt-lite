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
    /// 内訳表示用にまとめた区分
    var cacheTotal: Int64 { caches + temporary }
    var otherTotal: Int64 { otherDocuments + otherLibrary }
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
                // Snapshotsはシステム管理（アプリスイッチャー用）で
                // 削除できず（NSCocoaErrorDomain 513）、
                // 個別削除の対象として出さない
                snapshot.cacheEntries = names
                    .filter { !systemManagedCacheEntries.contains($0) }
                    .map { name in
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
            if let failure = removeEntry(
                at: url.appendingPathComponent(name)) {
                failures.append(failure)
            }
        }
        return failures
    }

    // MARK: 削除操作（画面側は完了後に再計測する）

    static func clearCacheFolder() async -> [String] {
        URLCache.shared.removeAllCachedResponses()
        return await Task.detached(priority: .utility) {
            StorageScanner.clearContents(
                of: StorageScanner.cachesURL,
                excluding: StorageScanner
                    .systemManagedCacheEntries)
        }.value
    }

    static func clearCacheEntry(_ name: String) async -> [String] {
        URLCache.shared.removeAllCachedResponses()
        return await Task.detached(priority: .utility) {
            // システム管理項目は消せないため対象外
            // （一覧にも出していない）
            guard !StorageScanner.systemManagedCacheEntries
                .contains(name)
            else { return [] }
            guard let url = StorageScanner.cachesURL?
                .appendingPathComponent(name)
            else { return ["対象フォルダ不明"] }
            if let failure = StorageScanner.removeEntry(at: url) {
                return [failure]
            }
            return []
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
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(item.title)
                        .font(.headline)
                        .foregroundColor(YTColor.primaryText)
                    Spacer()
                    Button(L("閉じる")) { info.wrappedValue = nil }
                        .font(.subheadline.weight(.semibold))
                }
                Text(item.message)
                    .font(.subheadline)
                    .foregroundColor(YTColor.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(YTColor.background)
            .presentationDetents([.medium])
            .presentationDragIndicator(.visible)
        }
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

/// UserDefaultsへ永続化された記録の件数（JSON配列）。
/// ストア側persistのエンコード失敗は古い記録が残る形に
/// なるため、メモリ上の件数と照合して検出する
private func persistedRecordCount(key: String) -> Int? {
    guard let data = UserDefaults.standard.data(forKey: key),
          let array = try? JSONSerialization
              .jsonObject(with: data) as? [Any]
    else { return nil }
    return array.count
}

private func deleteButton(disabled: Bool,
                          action: @escaping () -> Void) -> some View {
    Button(role: .destructive, action: action) {
        Image(systemName: "trash")
            .frame(width: 32, height: 32)
            .contentShape(Rectangle())
    }
    .buttonStyle(.borderless)
    .disabled(disabled)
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
    @State private var busy = false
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
        .background(YTColor.background)
        .tint(YTColor.blue)
        .navigationTitle(LK("ストレージ管理"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(YTColor.background, for: .navigationBar)
        .task { await measure() }
        .onAppear {
            // 詳細ページで削除して戻った時に合計を合わせ直す
            if snapshot != nil && !measuring {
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
            storageDivider().padding(.leading, 21)
            HStack(spacing: 0) {
                breakdownRow(color: StoragePalette.other,
                             title: L("その他"),
                             subtitle: nil,
                             bytes: snapshot?.otherTotal ?? 0,
                             chevron: false)
                InfoButton {
                    info = StorageInfo(
                        title: L("その他"),
                        message: L("その他ドキュメント／その他ライブラリには設定・ログイン情報が含まれるため、ここでは削除できない。"))
                }
            }
        }
    }

    private func breakdownRow(color: Color, title: String,
                              subtitle: String?, bytes: Int64,
                              chevron: Bool) -> some View {
        HStack(spacing: 12) {
            Circle().fill(color).frame(width: 9, height: 9)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).foregroundColor(YTColor.primaryText)
                if let subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundColor(YTColor.secondaryText)
                }
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 1) {
                Text(Format.fileSize(bytes))
                    .foregroundColor(YTColor.primaryText)
                Text(percentText(bytes))
                    .font(.caption)
                    .foregroundColor(YTColor.secondaryText)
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
                    Text(Format.fileSize(AppDataKind.totalBytes))
                        .foregroundColor(YTColor.secondaryText)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(YTColor.secondaryText.opacity(0.6))
                }
                .padding(.vertical, 12)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: Musicキャッシュ設定

    private var musicCacheSection: some View {
        StorageCard(title: L("Musicキャッシュ")) {
            info = StorageInfo(
                title: L("Musicキャッシュ"),
                message: L("プレイリスト（いいねした曲を含む）内の曲だけ、再生した時に音声とアートワーク（設定画質）を保存して次回からキャッシュで再生・表示する。「保存しないプレイリスト」に指定した分から再生した曲は保存しない。プレイリスト全曲の一括取得はしない（曲数分のリクエストでbot判定を悪化させるため）。上限を超えたら最後に再生したのが古い順に消す。OFFにすると保存もキャッシュ再生もしない（保存済みは残る）。「キャッシュをすべてクリア」の対象外。"))
        } content: {
            Toggle(LK("プレイリスト曲をキャッシュ"),
                   isOn: $musicCacheEnabled)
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
                .padding(.vertical, 4)
                .onChange(of: musicCacheLimitMB) { _, _ in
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
                    Text(Format.fileSize(musicCache.totalBytes)
                         + " / "
                         + Format.fileSize(Settings.musicCacheLimitBytes))
                        .foregroundColor(YTColor.secondaryText)
                }
                ProgressView(value: musicCacheFraction)
                    .tint(StoragePalette.music)
            }
            .padding(.vertical, 12)
            storageDivider()
            NavigationLink {
                CacheExcludedPlaylistsView()
            } label: {
                HStack(spacing: 12) {
                    Text(verbatim: L("保存しないプレイリスト"))
                        .foregroundColor(YTColor.primaryText)
                    Spacer()
                    if !musicCache.cacheExcludedPlaylistIDs.isEmpty {
                        Text(verbatim: Lf(
                            "%@件",
                            "\(musicCache.cacheExcludedPlaylistIDs.count)"))
                            .foregroundColor(YTColor.secondaryText)
                    }
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(
                            YTColor.secondaryText.opacity(0.6))
                }
                .padding(.vertical, 12)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if !musicCache.items.isEmpty {
                storageDivider()
                Button(L("Musicキャッシュをすべて削除"),
                       role: .destructive) {
                    confirm = .allMusicCache
                }
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var musicCacheFraction: Double {
        let limit = Settings.musicCacheLimitBytes
        guard limit > 0 else { return 0 }
        return min(Double(musicCache.totalBytes) / Double(limit), 1)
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
                Spacer()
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
        measuring = true
        snapshot = await StorageScanner.scan()
        measuring = false
    }

    private func perform(_ action: ConfirmAction) {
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
            let persisted = persistedRecordCount(
                key: "ytlite.musicCache.items")
            if persisted != musicCache.items.count {
                problems.append(
                    "Musicキャッシュ記録の永続化不整合"
                        + "（メモリ\(musicCache.items.count)件"
                        + " 保存\(persisted.map(String.init) ?? "読取不可")件）")
            }
            if !problems.isEmpty {
                let message = problems.joined(separator: "／")
                deleteError = message
                Diag.record(Diag.storage, message)
            }
            Task { await measure() }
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
            // 永続記録が消えたか直後に照合する
            // （遅延永続化が後から書き戻す分と区別するため）
            let remainingKeys = [
                "ytlite.dearrow", "ytlite.avatarURLs",
                "ytlite.videoChannelIDs",
                "ytlite.videoChannelTitles",
            ].filter {
                UserDefaults.standard.object(forKey: $0) != nil
            }
            Task {
                await StorageScanner.clearWebCache()
                let failures = await Task.detached(
                    priority: .utility) {
                    StorageScanner.clearContents(
                        of: StorageScanner.cachesURL,
                        excluding: StorageScanner
                            .systemManagedCacheEntries)
                        + StorageScanner.clearContents(
                            of: FileManager.default
                                .temporaryDirectory)
                }.value
                // WebKit等は反映が遅れるため少し待って再計測
                try? await Task.sleep(nanoseconds: 600_000_000)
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
    @State private var confirmDeleteAll = false
    @State private var deleteError: String?

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 20) {
                if let deleteError {
                    storageErrorBanner(deleteError)
                }
                if downloads.items.isEmpty {
                    Text(verbatim: L("ダウンロードした動画はありません"))
                        .foregroundColor(YTColor.secondaryText)
                        .padding(.top, 40)
                } else {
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
                                Text(Format.fileSize(
                                    downloads.fileSize(for: item)))
                                    .font(.caption)
                                    .foregroundColor(YTColor.secondaryText)
                                deleteButton(disabled: false) {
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
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 16)
        }
        .background(YTColor.background)
        .tint(YTColor.blue)
        .navigationTitle(LK("ダウンロード済み"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(YTColor.background, for: .navigationBar)
        .confirmationDialog(L("ダウンロードをすべて削除しますか？"),
                            isPresented: $confirmDeleteAll,
                            titleVisibility: .visible) {
            Button(L("削除"), role: .destructive) {
                downloads.deleteAll()
                checkDeleteResult(
                    stillPresent: !downloads.items.isEmpty)
            }
            Button(L("キャンセル"), role: .cancel) {}
        } message: {
            Text(verbatim: L("保存済みの動画ファイルがすべて消えます。"))
        }
    }

    /// 削除失敗（lastError）と記録の永続化不整合を
    /// 画面と診断へ出す。タイトル・IDは含めない
    private func checkDeleteResult(stillPresent: Bool) {
        var problems: [String] = []
        if stillPresent {
            problems.append(
                "ダウンロード削除後も"
                    + "\(downloads.items.count)件残存"
                    + " lastError="
                    + (downloads.lastError ?? "なし"))
        }
        let persisted = persistedRecordCount(
            key: "ytlite.downloads")
        if persisted != downloads.items.count {
            problems.append(
                "ダウンロード記録の永続化不整合"
                    + "（メモリ\(downloads.items.count)件"
                    + " 保存\(persisted.map(String.init) ?? "読取不可")件）")
        }
        guard !problems.isEmpty else {
            deleteError = nil
            return
        }
        let message = problems.joined(separator: "／")
        deleteError = message
        Diag.record(Diag.storage, message)
    }
}

// MARK: - キャッシュ詳細

private struct CacheDetailView: View {
    @State private var snapshot: StorageSnapshot?
    @State private var busy = false
    @State private var info: StorageInfo?
    @State private var deleteError: String?

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 20) {
                if let deleteError {
                    storageErrorBanner(deleteError)
                }
                StorageCard(title: L("キャッシュ")) {
                    info = StorageInfo(
                        title: L("キャッシュ"),
                        message: L("画像等のHTTPキャッシュ（上限128MB）と一時ファイルの合計。消すと再表示時に取り直すため一時的に遅くなる。"))
                } content: {
                    HStack(spacing: 12) {
                        Text(verbatim: L("キャッシュフォルダ"))
                            .foregroundColor(YTColor.primaryText)
                        Spacer()
                        Text(Format.fileSize(snapshot?.caches ?? 0))
                            .foregroundColor(YTColor.secondaryText)
                        deleteButton(disabled: busy) {
                            run { await StorageScanner.clearCacheFolder() }
                        }
                    }
                    .padding(.vertical, 12)
                    ForEach(snapshot?.cacheEntries ?? []) { entry in
                        storageDivider().padding(.leading, 16)
                        HStack(spacing: 12) {
                            Text(entry.name)
                                .font(.caption)
                                .foregroundColor(YTColor.secondaryText)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Text(Format.fileSize(entry.bytes))
                                .font(.caption)
                                .foregroundColor(YTColor.secondaryText)
                            deleteButton(disabled: busy) {
                                run {
                                    await StorageScanner
                                        .clearCacheEntry(entry.name)
                                }
                            }
                        }
                        .padding(.leading, 16)
                        .padding(.vertical, 6)
                    }
                    storageDivider()
                    HStack(spacing: 12) {
                        Text(verbatim: L("一時ファイル"))
                            .foregroundColor(YTColor.primaryText)
                        Spacer()
                        Text(Format.fileSize(snapshot?.temporary ?? 0))
                            .foregroundColor(YTColor.secondaryText)
                        deleteButton(disabled: busy) {
                            run { await StorageScanner.clearTemporary() }
                        }
                    }
                    .padding(.vertical, 12)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 16)
        }
        .background(YTColor.background)
        .tint(YTColor.blue)
        .navigationTitle(LK("キャッシュ"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(YTColor.background, for: .navigationBar)
        .task { await measure() }
        .storageInfoSheet($info)
    }

    private func measure() async {
        snapshot = await StorageScanner.scan()
    }

    private func run(
        _ operation: @escaping () async -> [String]) {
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
    @State private var confirmDeleteAll = false
    @State private var info: StorageInfo?

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 20) {
                StorageCard(title: L("Webサイトデータ")) {
                    info = StorageInfo(
                        title: L("Webサイトデータ"),
                        message: L("Cookieログイン・公式ページ表示のWebView分。「Webキャッシュのみ削除」ではログイン状態は残り、「すべて削除」ではCookieも消える。"))
                } content: {
                    HStack(spacing: 12) {
                        Text(verbatim: L("Webサイトデータ"))
                            .foregroundColor(YTColor.primaryText)
                        Spacer()
                        Text(Format.fileSize(snapshot?.webKit ?? 0))
                            .foregroundColor(YTColor.secondaryText)
                    }
                    .padding(.vertical, 12)
                    storageDivider()
                    Button(L("Webキャッシュのみ削除")) {
                        run { await StorageScanner.clearWebCache() }
                    }
                    .disabled(busy)
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    storageDivider()
                    Button(L("Webサイトデータをすべて削除"),
                           role: .destructive) {
                        confirmDeleteAll = true
                    }
                    .disabled(busy)
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 16)
        }
        .background(YTColor.background)
        .tint(YTColor.blue)
        .navigationTitle(LK("Webサイトデータ"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(YTColor.background, for: .navigationBar)
        .task { await measure() }
        .storageInfoSheet($info)
        .confirmationDialog(L("Webサイトデータをすべて削除しますか？"),
                            isPresented: $confirmDeleteAll,
                            titleVisibility: .visible) {
            Button(L("削除"), role: .destructive) {
                run { await StorageScanner.clearAllWebData() }
            }
            Button(L("キャンセル"), role: .cancel) {}
        } message: {
            Text(verbatim: L("Cookieを含むWebView側のデータが消えます。アプリ内に保存したログイン情報は消えませんが、次回のCookie取得時に再ログインが必要になる場合があります。"))
        }
    }

    private func measure() async {
        snapshot = await StorageScanner.scan()
    }

    private func run(_ operation: @escaping () async -> Void) {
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
            return ["ytlite.feedCache.home",
                    "ytlite.feedCache.subscriptions"]
        case .avatar:
            return ["ytlite.avatarURLs",
                    "ytlite.videoChannelIDs",
                    "ytlite.videoChannelTitles"]
        case .dearrow:
            return ["ytlite.dearrow"]
        case .history:
            return ["ytlite.watchHistory", "ytlite.hiddenHistoryIDs"]
        case .search:
            return ["ytlite.searchHistory"]
        case .seenShorts:
            return ["ytlite.seenShorts"]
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
        case .search: Settings.searchHistory = []
        case .seenShorts: SeenShorts.clear()
        }
    }
}

private struct AppDataDetailView: View {
    @State private var confirmHistory = false
    @State private var info: StorageInfo?
    @State private var deleteError: String?
    /// 削除後に容量表示を計算し直すためのトリガー
    @State private var refresh = 0

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 20) {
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
                        HStack(spacing: 12) {
                            Text(kind.title)
                                .foregroundColor(YTColor.primaryText)
                            Spacer()
                            // refreshの変化で再計算させる
                            Text(Format.fileSize(
                                refresh >= 0 ? kind.bytes : 0))
                                .foregroundColor(YTColor.secondaryText)
                            deleteButton(disabled: false) {
                                if kind == .history {
                                    confirmHistory = true
                                } else {
                                    kind.clear()
                                    checkCleared(kind)
                                    refresh += 1
                                }
                            }
                        }
                        .padding(.vertical, 12)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 16)
        }
        .background(YTColor.background)
        .tint(YTColor.blue)
        .navigationTitle(LK("アプリ内データ"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(YTColor.background, for: .navigationBar)
        .storageInfoSheet($info)
        .confirmationDialog(L("視聴履歴をクリアしますか？"),
                            isPresented: $confirmHistory,
                            titleVisibility: .visible) {
            Button(L("削除"), role: .destructive) {
                AppDataKind.history.clear()
                checkCleared(.history)
                refresh += 1
            }
            Button(L("キャンセル"), role: .cancel) {}
        } message: {
            Text(verbatim: L("このアプリで記録した履歴が消えます。サーバー側の履歴は消えません。"))
        }
    }

    /// 削除後に記録キーが残っていないか照合する。
    /// 空配列を書き戻す種類（履歴・検索・視聴済み）は
    /// キーが残るのが正常なため対象外
    private func checkCleared(_ kind: AppDataKind) {
        guard kind == .avatar || kind == .dearrow
                || kind == .feed else {
            deleteError = nil
            return
        }
        let remaining = kind.keys.filter {
            UserDefaults.standard.object(forKey: $0) != nil
        }
        guard !remaining.isEmpty else {
            deleteError = nil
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

    private var artworkSignature: String {
        musicCache.items.map {
            "\($0.id)|\($0.artworkFileName ?? "")"
                + "|\($0.artworkBytes ?? 0)"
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
                            Text(item.title).lineLimit(2)
                                .foregroundColor(YTColor.primaryText)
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
                        Text(Format.fileSize(musicCache.fileSize(for: item)))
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
        .task(id: artworkSignature) {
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
            // メインスレッドでは測らない
            let measured = await Task.detached(
                priority: .utility) { () -> [String: String] in
                var result: [String: String] = [:]
                for (key, url) in targets {
                    if Task.isCancelled { break }
                    if let size = MusicCacheStore
                        .artworkPixelSize(at: url) {
                        result[key] =
                            "\(size.width)×\(size.height)px"
                    }
                }
                return result
            }.value
            guard !Task.isCancelled else { return }
            artworkSizes = measured
        }
    }

    /// 削除失敗（lastError）と記録の永続化不整合を
    /// 画面と診断へ出す。曲名・IDは含めない
    private func checkDeleteResult(stillPresent: Bool) {
        var problems: [String] = []
        if stillPresent {
            problems.append(
                "Musicキャッシュ削除後も残存"
                    + "（再生中の曲の可能性） lastError="
                    + (musicCache.lastError ?? "なし"))
        }
        let persisted = persistedRecordCount(
            key: "ytlite.musicCache.items")
        if persisted != musicCache.items.count {
            problems.append(
                "Musicキャッシュ記録の永続化不整合"
                    + "（メモリ\(musicCache.items.count)件"
                    + " 保存\(persisted.map(String.init) ?? "読取不可")件）")
        }
        guard !problems.isEmpty else {
            deleteError = nil
            return
        }
        let message = problems.joined(separator: "／")
        deleteError = message
        Diag.record(Diag.storage, message)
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
        if let kbps = musicCache.audioBitrateKbps(for: item) {
            parts.append(Lf("約%@kbps", "\(kbps)"))
        }
        if item.artworkFileName == nil {
            parts.append(L("アートワークなし"))
        } else if let size = artworkSizes[artworkKey(item)] {
            parts.append(size)
        }
        return parts.joined(separator: " / ")
    }
}

// MARK: - 保存しないプレイリスト（別ページ）

/// オンにしたプレイリスト（いいねした曲を含む）から
/// 再生した曲は自動キャッシュ保存しない。一覧は自分の
/// プレイリスト＋リンクから追加した分（myPlaylistsが
/// 統合済み）で、取得できない時はリンク追加分だけ出す。
/// 指定済みだが一覧に無い分も、解除できるよう末尾に出す。
/// ただしMusicライブラリで手動非表示にした分は出さない
/// （指定自体は保持し、再表示すればトグルも戻る）
private struct CacheExcludedPlaylistsView: View {
    @ObservedObject private var musicCache = MusicCacheStore.shared
    @State private var playlists: [PlaylistItem] =
        LinkedPlaylists.all()
    @State private var isLoading = true
    @State private var saveError: String?

    private struct Row: Identifiable {
        var browseID: String
        var title: String
        var subtitle: String?
        var thumbnailURL: URL?
        var isLiked: Bool = false
        var id: String { browseID }
    }

    private var rows: [Row] {
        var rows = [Row(browseID: MusicCacheStore.likedBrowseID,
                        title: L("いいねした曲"),
                        subtitle: nil, thumbnailURL: nil,
                        isLiked: true)]
        rows += playlists.map {
            Row(browseID: "VL\($0.id)", title: $0.title,
                subtitle: $0.videoCountText,
                thumbnailURL: $0.thumbnailURL)
        }
        // 指定済みだが今の一覧に無い分（削除された・
        // 取得できなかった等）も解除できるよう出す
        let represented = Set(
            rows.map {
                MusicCacheStore.canonicalPlaylistID($0.browseID)
            })
        for id in musicCache.cacheExcludedPlaylistIDs.sorted()
        where !represented.contains(id) {
            rows.append(Row(
                browseID: id,
                title: musicCache.knownPlaylistTitle(browseID: id)
                    ?? L("プレイリスト"),
                subtitle: nil, thumbnailURL: nil))
        }
        // Musicライブラリで手動非表示にした分は出さない。
        // 非表示IDはVL接頭辞なし（いいねした曲は
        // FEmusic_liked_videos）で保存されているため、
        // 行側もcanonical化して比べる。指定済み分を
        // 末尾へ足した後で除くことで、指定済みでも
        // 非表示なら出ない
        let manuallyHidden = Set(
            UserDefaults.standard.stringArray(
                forKey: "ytlite.musicManuallyHiddenPlaylistIDs")
                ?? [])
        guard !manuallyHidden.isEmpty else { return rows }
        return rows.filter {
            !manuallyHidden.contains(
                MusicCacheStore.canonicalPlaylistID($0.browseID))
        }
    }

    var body: some View {
        List {
            if let saveError {
                Section {
                    storageErrorBanner(saveError)
                        .listRowBackground(Color.clear)
                }
            }
            Section {
                ForEach(rows) { row in
                    Toggle(isOn: Binding(
                        get: {
                            musicCache.isCacheExcluded(
                                browseID: row.browseID)
                        },
                        set: {
                            musicCache.setCacheExcluded(
                                $0, browseID: row.browseID)
                            // 永続化照合（プレイリストIDは
                            // 含めず件数だけ）
                            let saved = UserDefaults.standard
                                .stringArray(
                                    forKey: "ytlite.musicCache"
                                        + ".excludedPlaylists")?
                                .count
                            if saved != musicCache
                                .cacheExcludedPlaylistIDs.count {
                                let message =
                                    "保存しないプレイリスト指定の"
                                    + "永続化不整合（メモリ"
                                    + "\(musicCache.cacheExcludedPlaylistIDs.count)件"
                                    + " 保存\(saved.map(String.init) ?? "読取不可")件）"
                                saveError = message
                                Diag.record(Diag.storage, message)
                            } else {
                                saveError = nil
                            }
                        })) {
                        HStack(spacing: 12) {
                            if row.isLiked {
                                Image(systemName: "heart.fill")
                                    .foregroundColor(.white)
                                    .frame(width: 44, height: 44)
                                    .background(
                                        LinearGradient(
                                            colors: [
                                                Color(red: 0.35,
                                                      green: 0.2,
                                                      blue: 0.85),
                                                Color(red: 0.75,
                                                      green: 0.8,
                                                      blue: 0.95)],
                                            startPoint: .topLeading,
                                            endPoint: .bottomTrailing),
                                        in: RoundedRectangle(
                                            cornerRadius: 6))
                            } else {
                                CachedImage(
                                    url: row.thumbnailURL,
                                    maxPixelSize: 256)
                                    .frame(width: 44, height: 44)
                                    .background(YTColor.surfaceDim)
                                    .cornerRadius(6)
                                    .clipped()
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text(row.title)
                                    .foregroundColor(
                                        YTColor.primaryText)
                                    .lineLimit(2)
                                if let subtitle = row.subtitle,
                                   !subtitle.isEmpty {
                                    Text(subtitle)
                                        .font(.caption)
                                        .foregroundColor(
                                            YTColor.secondaryText)
                                        .lineLimit(1)
                                }
                            }
                        }
                    }
                    .listRowBackground(YTColor.surface)
                }
                if isLoading {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text(verbatim: L("読み込み中…"))
                            .font(.footnote)
                            .foregroundColor(YTColor.secondaryText)
                    }
                    .listRowBackground(YTColor.surface)
                }
            } footer: {
                Text(verbatim: L("オンにしたプレイリストから再生した曲は自動で保存しません。保存済みの曲は消えません。手動の「キャッシュに追加」は保存されます。"))
            }
        }
        .scrollContentBackground(.hidden)
        .background(YTColor.background)
        .tint(YTColor.blue)
        .navigationTitle(LK("保存しないプレイリスト"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(YTColor.background, for: .navigationBar)
        .task {
            // 自分のプレイリスト＋リンク追加分。取得でき
            // なければリンク追加分だけの一覧のままにする
            if let fetched = await InnerTubeData().myPlaylists() {
                playlists = fetched
            }
            isLoading = false
        }
    }
}
