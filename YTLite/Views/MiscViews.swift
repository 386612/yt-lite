import SwiftUI
import UIKit
import AVFoundation
import WidgetKit
import WebKit

/// キーボードを閉じる（数値欄・リンク入力等、
/// リターンで閉じられない欄のツールバー用）
private func ytDismissKeyboard() {
    UIApplication.shared.sendAction(
        #selector(UIResponder.resignFirstResponder),
        to: nil, from: nil, for: nil)
}

/// キーボード上の「完了」ボタン
private struct KeyboardDoneToolbar: ToolbarContent {
    var body: some ToolbarContent {
        ToolbarItemGroup(placement: .keyboard) {
            Spacer()
            Button(L("完了")) { ytDismissKeyboard() }
        }
    }
}

/// 診断エクスポート用の共有シート。システムの
/// 共有シートをそのまま出し、共有／キャンセルが
/// 終わったら onComplete で元のシートも閉じる
/// （小さい中継シートが残らないようにする）
struct ExportShareSheet: UIViewControllerRepresentable {
    var url: URL
    var onComplete: () -> Void

    func makeUIViewController(
        context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(
            activityItems: [url], applicationActivities: nil)
        controller.completionWithItemsHandler = {
            _, _, _, _ in onComplete()
        }
        return controller
    }

    func updateUIViewController(
        _ controller: UIActivityViewController,
        context: Context) {}
}

/// 設定の説明文。常時出さずⓘからシートで出す
private struct SettingsInfo: Identifiable {
    var title: String
    var message: String
    var id: String { title + message }
}

private struct PulsingDot: View {
    @State private var pulsing = false
    @Environment(\.accessibilityReduceMotion)
    private var reduceMotion
    var body: some View {
        ZStack {
            if !reduceMotion {
                Circle().fill(Color.green.opacity(0.5))
                    .frame(width: 8, height: 8)
                    .scaleEffect(pulsing ? 2.2 : 1)
                    .opacity(pulsing ? 0 : 0.7)
            }
            Circle().fill(Color.green)
                .frame(width: 8, height: 8)
        }
        .frame(width: 12, height: 12)
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeOut(duration: 1.4)
                .repeatForever(autoreverses: false)) {
                pulsing = true
            }
        }
        .onDisappear {
            // 無限アニメーションを画面外に残さない
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { pulsing = false }
        }
    }
}

struct SettingsInfoButton: View {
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
        // Toggleのラベル内にある時、ⓘのタップで
        // トグルまで切り替わらないよう、タップを
        // 先に奪う。Button側も発火した場合は同じ
        // 設定をもう一度入れるだけ（冪等）で無害
        .highPriorityGesture(
            TapGesture().onEnded { action() })
        .accessibilityLabel(L("詳細"))
    }
}

/// 歌詞提供元の説明シート。設定とプレーヤーの
/// 提供元シートで共通
struct LyricsProviderInfoSheet: View {
    var provider: LyricsProvider
    var onClose: () -> Void
    var body: some View {
        // 横画面のmedium（約196pt）では本文が切れるため
        // スクロール可能にし、largeへも広げられるようにする
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(provider.displayName)
                        .font(.headline)
                        .foregroundColor(YTColor.primaryText)
                    Spacer()
                    Button(L("閉じる")) { onClose() }
                        .font(.subheadline.weight(.semibold))
                }
                Text(provider.detail)
                    .font(.caption)
                    .foregroundColor(.gray)
                Text(verbatim: provider.infoText)
                    .font(.subheadline)
                    .foregroundColor(YTColor.secondaryText)
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .presentationDetents([.medium, .large])
        .ytSheetBackground()
    }
}

// MARK: - 作成シート（＋ボタン、公式方式）

struct CreateSheetView: View {
    @Environment(\.dismiss) private var dismiss
    // アラート文は閉じるアニメーション中も残すため、
    // 表示フラグと分けて保持する（nil化で空にしない）
    @State private var alertMessage = ""
    @State private var showAlert = false
    @State private var showCreatePlaylist = false
    // 子シートを閉じてから親を閉じる／アラートを
    // 出すまでの競合回避中か
    @State private var finishingPlaylist = false
    @State private var newTitle = ""
    @State private var newPrivacy = "PRIVATE"
    @State private var creating = false

    var body: some View {
        // Dynamic Type拡大・横画面で中身が切れないよう
        // スクロール可能にする
        ScrollView {
        VStack(alignment: .leading, spacing: 0) {
            Text(verbatim: L("作成"))
                .font(.headline)
                .foregroundColor(YTColor.primaryText)
                .padding(.horizontal, 20)
                .padding(.top, 20)
                .padding(.bottom, 12)

            createRow(icon: "bolt.fill", label: L("ショート動画を作成"))
            createRow(icon: "arrow.up.circle", label: L("動画をアップロード"))
            createRow(icon: "dot.radiowaves.left.and.right", label: L("ライブ配信を開始"))
            createRow(icon: "square.and.pencil", label: L("投稿を作成"))
            createRow(icon: "list.bullet.rectangle",
                      label: L("再生リストを作成")) {
                if Settings.isLoggedIn {
                    newTitle = ""
                    showCreatePlaylist = true
                } else {
                    showAlertMessage(L("ログインが必要です"))
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        }
        .ytSheetInnerBackground()
        .sheet(isPresented: $showCreatePlaylist) {
            NavigationStack {
                Form {
                    TextField(L("新しい再生リスト名"),
                              text: $newTitle)
                        .submitLabel(.done)
                        .onSubmit { ytDismissKeyboard() }
                    Picker(L("公開範囲"),
                           selection: $newPrivacy) {
                        Text(verbatim: L("公開"))
                            .tag("PUBLIC")
                        Text(verbatim: L("限定公開"))
                            .tag("UNLISTED")
                        Text(verbatim: L("非公開"))
                            .tag("PRIVATE")
                    }
                    .pickerStyle(.segmented)
                }
                .navigationTitle(LK("新しい再生リスト"))
                .navigationBarTitleDisplayMode(.inline)
                // 横画面＋キーボードで公開範囲が隠れても、
                // キーボードを閉じる／スクロールで届くように
                .scrollDismissesKeyboard(.interactively)
                .toolbar {
                    KeyboardDoneToolbar()
                    ToolbarItem(
                        placement: .topBarLeading) {
                        Button(L("キャンセル")) {
                            showCreatePlaylist = false
                        }
                    }
                    ToolbarItem(
                        placement: .topBarTrailing) {
                        Button(L("作成")) {
                            Task { @MainActor in await createPlaylist() }
                        }
                        .disabled(creating || newTitle
                            .trimmingCharacters(
                                in: .whitespaces)
                            .isEmpty)
                    }
                }
            }
            .ytSheetContentWidth()
            .ytSheetBackground()
            // 横画面＋キーボードで固定220ptだと画面いっぱいに
            // なり公開範囲等が隠れるため、medium/largeにする
            .presentationDetents([.medium, .large])
        }
        .alert("YTLite", isPresented: $showAlert) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(alertMessage)
        }
    }

    private func showAlertMessage(_ message: String) {
        alertMessage = message
        showAlert = true
    }

    private func createPlaylist() async {
        let title = newTitle.trimmingCharacters(
            in: .whitespaces)
        guard !title.isEmpty, !creating else { return }
        creating = true
        defer { creating = false }
        let created = await InnerTubeData().createPlaylist(
            title: title, privacy: newPrivacy) != nil
        // 子シートの閉じアニメーションと親のdismiss／
        // アラート提示が競合しないよう、閉じ終わるまで
        // 待ってから次を出す
        finishingPlaylist = true
        showCreatePlaylist = false
        try? await Task.sleep(nanoseconds: 400_000_000)
        finishingPlaylist = false
        if created {
            dismiss()
        } else {
            showAlertMessage(
                L("再生リストの作成に失敗しました。"))
        }
    }

    private func createRow(icon: String, label: String,
                           action: (() -> Void)? = nil) -> some View {
        Button {
            // 子シートを閉じている最中の連打で
            // 提示が競合しないようにする
            guard !finishingPlaylist else { return }
            if let action {
                action()
            } else {
                showAlertMessage(
                    Lf("「%@」は未対応です。", "\(label)"))
            }
        } label: {
            HStack(spacing: 18) {
                Image(systemName: icon)
                    .font(.title3)
                    .foregroundColor(YTColor.primaryText)
                    .frame(width: 28)
                Text(label)
                    .font(.subheadline)
                    .foregroundColor(YTColor.primaryText)
                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - 登録チャンネル

struct SubscriptionsView: View {
    @Binding var selectedTab: Int
    /// 左上ロゴタップでMusic専用UIへ切り替える（ホームと同じ）
    var onLogoTap: () -> Void = {}
    var scrollTopSignal: Int = 0
    @State private var showSearch = false
    @EnvironmentObject private var session: PlaybackSession
    @Environment(\.ytCustomTabBarBottomInset)
    private var tabBarBottomInset
    @State private var videos: [VideoItem] = FeedCache.load("subscriptions")
    @State private var continuation: String?
    @State private var isLoading = false
    /// 取得世代。アカウント切替等で新しい取得が始まったら、
    /// 古い取得の結果で一覧を書き戻さない
    @State private var loadGeneration = 0
    @State private var isLoadingMore = false
    @State private var errorMessage: String?
    /// オフライン時は脚注の生エラー文を出さない
    @ObservedObject private var offlineState = OfflineState.shared
    @State private var path: [Route] = []
    @State private var selectedFilter = "すべて"
    @State private var selectedChannelID: String? = nil
    /// 続きを読み込んでも絞り込み結果が増えなかった状態。
    /// 最下部が見えたまま自動で読み込み続けると、該当動画が
    /// 無いチャンネルで延々と通信してしまうため止め、
    /// 「続きを読み込む」ボタンで手動に切り替える
    @State private var bottomLoadStalled = false
    /// 登録チャンネル全一覧（横並びアイコンを全部出すため。
    /// フィードに現れるチャンネルだけでは新着が無いチャンネルが
    /// 出てこなかった）。取得失敗時はフィード分だけで表示する
    @State private var allChannels: [ChannelItem] = []
    @State private var allChannelsLoaded = false
    /// チャンネル選択時にそのチャンネルから直接読み込んだ動画。
    /// フィードに無いチャンネルでも選べば動画が出るようにする。
    /// チャンネルIDごとに保持し、再選択時は取り直さない
    @State private var channelVideos: [String: [VideoItem]] = [:]
    /// 選択チャンネルのライブ中動画（ライブタブから。動画タブや
    /// フィードに現れないライブを「ライブ」絞り込みで出すため）
    @State private var channelLiveVideos: [String: [VideoItem]] = [:]
    @State private var channelContinuations: [String: String] = [:]
    /// チャンネル別保持の利用順（上限を超えたら古い順に捨てる。
    /// 再選択時に取り直さないための保持なので、捨てた分は
    /// 次回選択時に取り直すだけ）
    @State private var channelCacheOrder: [String] = []
    /// 全登録チャンネルライブ確認の結果。タブ表示時と
    /// 「ライブ」チップ押下時に確認する。
    /// 登録フィードは開始時刻順のため、数ヶ月前から続く長期
    /// ライブは初期ページに現れない。各チャンネルのライブタブを
    /// 直接確認して拾い、絞り込み一覧とアバター赤丸へ統合する
    @State private var allLiveVideos: [VideoItem] = []
    /// Cookieログイン時のWEB guide赤バッジ分（第1段階）
    @State private var cookieLiveIDs: Set<String> = []
    @State private var liveSweepAt: Date?
    @State private var isLiveSweeping = false
    /// 全確認のキャッシュ時間。タブ表示・チップ押下のたびに
    /// 再確認しない（全チャンネル分の通信を繰り返さないため）
    private static let liveSweepCacheSeconds: TimeInterval = 600
    @State private var loadingChannelIDs: Set<String> = []
    @State private var channelLoadFailed: Set<String> = []
    @ObservedObject private var avatarStore = AvatarStore.shared
    /// アバター行＋チップ行の一体畳み用（共通部品）。
    /// 境目はチップ行と一覧の間で、プル時は一覧だけ
    /// 下がり、スピナーがチップの下に出る
    // 購読するとスクロール量の変化で一覧全体が
    // 再評価されるため、保持だけして購読しない
    @State private var headerState =
        CollapsingHeaderState()

    /// 青バッジ（新着の青い点）用。チャンネルごとに最後に
    /// アバター選択で見た時刻（epoch秒）をローカル保存し、
    /// それより新しい動画がフィードにあるチャンネルに付ける
    private static let channelLastSeenKey = "ytlite.subsChannelLastSeenAt"
    private static let channelSeenInitializedKey =
        "ytlite.subsChannelSeenInitialized"
    @State private var channelLastSeenAt: [String: Double] =
        SubscriptionsView.loadChannelLastSeenAt()
    /// 初回初期化が済んだか。済むまではバッジを出さない
    /// （初回に全部へ付くのを防ぐ）
    @State private var channelSeenInitialized =
        UserDefaults.standard.bool(
            forKey: SubscriptionsView.channelSeenInitializedKey)

    private static func loadChannelLastSeenAt() -> [String: Double] {
        guard let data = UserDefaults.standard.data(
                forKey: channelLastSeenKey),
              let decoded = try? JSONDecoder().decode(
                [String: Double].self, from: data) else { return [:] }
        return decoded
    }

    private func saveChannelLastSeenAt() {
        // 永続化する記録に上限を付ける（古い順に落とす。
        // 落ちたチャンネルは記録なし＝新着扱いに戻るが、
        // 1000チャンネルを超えた場合だけ）
        if channelLastSeenAt.count > 1000 {
            channelLastSeenAt = Dictionary(
                uniqueKeysWithValues: channelLastSeenAt
                    .sorted { $0.value < $1.value }
                    .suffix(1000)
                    .map { ($0.key, $0.value) })
        }
        if let data = try? JSONEncoder().encode(channelLastSeenAt) {
            UserDefaults.standard.set(data, forKey: Self.channelLastSeenKey)
        }
    }

    /// アバター選択でそのチャンネルを見たら新着扱いを消す
    private func markChannelSeen(_ channelID: String) {
        channelLastSeenAt[channelID] = Date().timeIntervalSince1970
        saveChannelLastSeenAt()
    }

    /// フィード内のチャンネルごとの最新投稿日時（推定）。
    /// 投稿時刻は相対表記中心のため推定値で比べる
    private var latestPublishedAtByChannel: [String: Date] {
        var result: [String: Date] = [:]
        for video in videos
        where !video.channelID.isEmpty || !video.channelTitle.isEmpty {
            guard let date = video.publishedAt
                ?? Format.estimatedPublishedDate(
                    text: video.publishedText) else { continue }
            let key = video.channelID.isEmpty
                ? "title:" + video.channelTitle : video.channelID
            if let current = result[key], current >= date {
                continue
            }
            result[key] = date
        }
        return result
    }

    private func hasNewVideos(channelID: String,
                              title: String,
                              latest: [String: Date]) -> Bool {
        // フィード動画にchannelIDが無い場合は最新投稿時刻が
        // title:キーで入っているため、名前でも引く
        guard channelSeenInitialized,
              selectedChannelID != channelID,
              let latestDate = latest[channelID]
                ?? latest["title:" + title] else { return false }
        let lastSeen = channelLastSeenAt[channelID] ?? 0
        return latestDate.timeIntervalSince1970 > lastSeen
    }

    private let api = InnerTubeData()
    private let filters = ["すべて", "今日", "動画", "ショート", "ライブ",
                           "続きを見る", "未視聴"]

    private var filteredVideos: [VideoItem] {
        var result = videos
        if selectedChannelID == nil {
            // 登録フィードは「関連度順」の棚が先頭に来るため、
            // そのまま並べると数時間前の新着が1日前の動画より
            // 下に埋もれる。チャンネル選択で直接取った分も
            // 合わせて、投稿時刻の新しい順に並べ替える
            var seen = Set<String>()
            result = (videos
                + allLiveVideos
                + channelLiveVideos.values.flatMap { $0 }
                + channelVideos.values.flatMap { $0 })
                .filter { seen.insert($0.id).inserted }
            // 比較のたびに相対時刻を解析しないよう、
            // 投稿時刻は動画ごとに1回だけ求めて並べる
            // （ライブ開始時刻も投稿時刻と同じ扱い）
            result = result.map { video in
                (video: video,
                 date: video.publishedAt
                     ?? Format.estimatedPublishedDate(
                         text: video.publishedText)
                     ?? .distantPast)
            }.sorted { $0.date > $1.date }.map { $0.video }
        }
        if let selectedChannelID {
            // そのチャンネルから直接読み込んだ分（ライブ中→新着順）を
            // 先に、フィード内にだけある分を後ろに足す。
            // フィード動画にchannelIDが無い場合は名前で照合する
            let selectedTitle = allChannels
                .first { $0.id == selectedChannelID }?.title ?? ""
            var seen = Set<String>()
            result = ((channelLiveVideos[selectedChannelID] ?? [])
                + (channelVideos[selectedChannelID] ?? [])
                + videos.filter {
                    $0.channelID == selectedChannelID
                        || ($0.channelID.isEmpty
                            && !selectedTitle.isEmpty
                            && $0.channelTitle == selectedTitle)
                })
                .filter { seen.insert($0.id).inserted }
        }
        // 手元データでの絞り込み（視聴済みIDの集合は
        // 「未視聴」の時だけ作る。履歴500件分の集合構築を
        // 他の絞り込み・再描画のたびに繰り返さない）
        func isShort(_ video: VideoItem) -> Bool {
            !video.isLive && (video.durationSeconds ?? .max) <= 180
        }
        func isToday(_ video: VideoItem) -> Bool {
            if let publishedAt = video.publishedAt {
                return Calendar.current.isDateInToday(publishedAt)
            }
            let text = video.publishedText ?? ""
            return text.contains("秒前") || text.contains("分前")
                || text.contains("時間前")
        }
        switch selectedFilter {
        case "今日": return result.filter(isToday)
        case "ライブ":
            // フィード内のライブに、全確認で拾った分（長期ライブ
            // 含む）を足す。チャンネル選択中はその分だけ
            var seen = Set<String>()
            let swept = allLiveVideos.filter {
                selectedChannelID == nil
                    || $0.channelID == selectedChannelID
            }
            return (result.filter(\.isLive) + swept)
                .filter { seen.insert($0.id).inserted }
        case "動画": return result.filter { !$0.isLive && !isShort($0) }
        case "ショート": return result.filter(isShort)
        case "続きを見る":
            // サーバー視聴進捗％が0超〜95%未満のものだけ
            return result.filter {
                guard let percent = $0.watchedPercent else { return false }
                return percent > 0 && percent < 95
            }
        case "未視聴":
            let watchedIDs = Set(
                LocalWatchHistory.records.map(\.video.id))
            return result.filter { !watchedIDs.contains($0.id) }
        default: return result
        }
    }

    /// フィードに現れるチャンネル（公式の上部アバター行用、出現順）
    private var feedChannels: [(id: String, title: String, avatar: URL?, isLive: Bool)] {
        // 既出チャンネルの位置を辞書で引く（動画ごとに
        // 結果一覧を線形探索すると動画数×チャンネル数になる）
        var indexByChannelID: [String: Int] = [:]
        var result: [(id: String, title: String, avatar: URL?, isLive: Bool)] = []
        for video in videos
        where !video.channelID.isEmpty || !video.channelTitle.isEmpty {
            let key = video.channelID.isEmpty
                ? "title:" + video.channelTitle : video.channelID
            if let index = indexByChannelID[key] {
                // 後からライブ動画が現れたら、そのチャンネルをライブ中にする
                if video.isLive {
                    result[index].isLive = true
                }
            } else {
                indexByChannelID[key] = result.count
                result.append((key, video.channelTitle,
                               video.channelAvatarURL, video.isLive))
            }
        }
        return result
    }

    /// 横並びアイコン用。フィードに現れるチャンネルを出現順で先に
    /// （ライブ中表示のため）、残りの登録チャンネルを一覧順に足して
    /// 全部出す。ただしフィード（FEsubscriptions）にはおすすめ等の
    /// 未登録チャンネルの動画が混ざることがあり、無条件に並べると
    /// 登録してないチャンネルのアイコンが出てしまうため、登録一覧が
    /// 取れている時は一覧に含まれるチャンネルだけを出す。
    /// 一覧取得に失敗した時だけ従来通りフィード分で表示する
    private func displayChannels(
        latest: [String: Date]
    ) -> [(id: String, title: String, avatar: URL?, isLive: Bool)] {
        // 全確認・選択時取得でライブ中と分かったチャンネル
        // （フィードに現れない長期ライブの赤丸用）
        var liveIDs = Set(allLiveVideos.map(\.channelID))
            .union(cookieLiveIDs)
        for (channelID, live) in channelLiveVideos where !live.isEmpty {
            liveIDs.insert(channelID)
        }
        let listed = Dictionary(allChannels.map { ($0.id, $0) },
                                uniquingKeysWith: { first, _ in first })
        let filterByList = allChannelsLoaded && !allChannels.isEmpty
        var seen = Set<String>()
        var result: [(id: String, title: String, avatar: URL?, isLive: Bool)] = []
        let listedByTitle = Dictionary(
            allChannels.filter { !$0.title.isEmpty }
                .map { ($0.title, $0) },
            uniquingKeysWith: { first, _ in first })
        for channel in feedChannels {
            // channelIDが取れない動画はタイトルで一覧と照合する
            let resolvedID = channel.id.hasPrefix("title:")
                ? (listedByTitle[channel.title]?.id ?? channel.id)
                : channel.id
            if filterByList && listed[resolvedID] == nil { continue }
            seen.insert(resolvedID)
            let item = listed[resolvedID]
            result.append((resolvedID,
                           channel.title.isEmpty ? (item?.title ?? "") : channel.title,
                           channel.avatar ?? item?.avatarURL,
                           channel.isLive
                               || liveIDs.contains(resolvedID)
                               || liveIDs.contains(channel.id)))
        }
        // タイトルが取れない項目はID照合用に含めているだけなので、
        // アイコン行には出さない（フィード側で名前が取れていれば
        // 上のループで出る）
        for item in allChannels
        where !item.id.isEmpty && !item.title.isEmpty
            && !seen.contains(item.id) {
            seen.insert(item.id)
            result.append((item.id, item.title, item.avatarURL,
                           liveIDs.contains(item.id)))
        }
        // フィード出現順は厳密な新着順ではないため、
        // 各チャンネルの最新動画時刻で並べ替える。
        // ライブ開始時刻も通常動画の投稿時刻と同じ扱いで、
        // 新しい方をそのチャンネルの時刻にする
        func latestDate(_ channel: (id: String, title: String,
                                    avatar: URL?, isLive: Bool)) -> Date {
            latest[channel.id]
                ?? latest["title:" + channel.title]
                ?? .distantPast
        }
        var liveStart: [String: Date] = [:]
        for video in allLiveVideos
            + channelLiveVideos.values.flatMap({ $0 })
            + videos.filter(\.isLive)
        where !video.channelID.isEmpty {
            guard let date = video.publishedAt
                ?? Format.estimatedPublishedDate(
                    text: video.publishedText) else { continue }
            if let current = liveStart[video.channelID],
               current >= date { continue }
            liveStart[video.channelID] = date
        }
        // 比較のたびに辞書引きを繰り返さないよう、
        // 活動時刻はチャンネルごとに1回だけ求める
        return result.map { channel in
            (channel: channel,
             date: max(latestDate(channel),
                       liveStart[channel.id] ?? .distantPast))
        }.sorted { $0.date > $1.date }.map { $0.channel }
    }

    /// 最下部で続きを読み込めるか（選択チャンネルの続き優先）
    private var hasMoreToLoad: Bool {
        if let selectedChannelID, selectedFilter != "ライブ",
           channelContinuations[selectedChannelID] != nil {
            return true
        }
        return continuation != nil
    }

    /// 検索・遷移先では横画面ヘッダーミニをやめて
    /// 右下ミニに戻すようRootViewへ知らせる
    private func reportHeaderMiniContext() {
        NotificationCenter.default.post(
            name: .ytHeaderMiniContextChanged,
            object: nil,
            userInfo: ["tab": 3,
                       "eligible": !showSearch && path.isEmpty])
    }

    var body: some View {
        NavigationStack(path: $path) {
            // 固定上部はホームと同じロゴ＋虫眼鏡＋歯車
            // （カテゴリチップは付けない）。safeAreaInsetで
            // 浮かせ、フィードがその下をスクロールする形。
            // 背景はホーム上部と同じすりガラスで、デザインに
            // よらず同じ質感。アバター横並び・絞り込みチップは
            // content側で固定表示し、動画一覧だけスクロールする
            VStack(spacing: 0) {
                content
            }
            .ytModeSwitchContentFade()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .safeAreaInset(edge: .top, spacing: 0) {
                YTLogoSearchBar(onLogoTap: onLogoTap,
                                onSearchTap: { showSearch = true },
                                onLoginScopeChanged: {
                    // 全画面へ知らせる（登録タブ自身も
                    // 通知で取り直す。直接取り直すだけだと
                    // ホームとMusicに旧アカウントの表示が残る）
                    NotificationCenter.default.post(
                        name: .ytLoginScopeChanged,
                        object: nil)
                })
                .background {
                    YTFrostedBackground()
                        .ignoresSafeArea(edges: [.top, .leading, .trailing])
                }
            }
            // 検索はホームと同じ同一階層オーバーレイ
            // （タブバーは残る、アニメーションなし）
            .overlay {
                if showSearch {
                    SearchView(path: $path) {
                        showSearch = false
                    }
                    .transition(.identity)
                }
            }
            .animation(nil, value: showSearch)
            .onChange(of: scrollTopSignal) { _, _ in
                if showSearch { showSearch = false }
            }
            .onAppear { reportHeaderMiniContext() }
            .onChange(of: showSearch) { _, _ in
                reportHeaderMiniContext()
            }
            .onChange(of: path) { _, _ in
                reportHeaderMiniContext()
            }
            .background(YTColor.background)
            .navigationBarHidden(true)
            .navigationDestination(for: Route.self) { route in
                RouteDestination(route: route, path: $path)
            }
            .task {
                if Settings.isLoggedIn
                    && (videos.isEmpty || (allChannels.isEmpty && !allChannelsLoaded)) {
                    await load()
                }
                // 起動直後からこのタブなら赤丸用に確認する
                if selectedTab == 3 {
                    await sweepLiveOnTabShown()
                }
            }
            .onChange(of: selectedTab) { _, tab in
                if tab == 3 {
                    Task { @MainActor in await sweepLiveOnTabShown() }
                }
            }
            // 表示中は60秒ごとに赤丸を確認し直す
            // （Cookie時はguide1回、全確認時は
            // 600秒キャッシュで実質通信しない）
            .task(id: selectedTab) {
                guard selectedTab == 3 else { return }
                while !Task.isCancelled {
                    try? await Task.sleep(
                        nanoseconds: 60_000_000_000)
                    guard !Task.isCancelled,
                          selectedTab == 3 else { return }
                    await sweepAllLive()
                }
            }
            // どの画面の設定でログイン状態が変わっても
            // 取り直す（自分の歯車経由もこの通知で受ける。
            // これが無いと旧アカウントの登録一覧が残る）
            .onReceive(NotificationCenter.default.publisher(
                for: .ytLoginScopeChanged)) { _ in
                handleLoginScopeChanged()
            }
        }
    }

    /// ログイン状態が変わったら、旧アカウントの保持分
    /// （チャンネル別動画・ライブ確認等）を捨てて取り直す
    /// （Music側の歯車と同じ扱い）。実行中の取得は
    /// スコープ照合で結果を捨てる
    private func handleLoginScopeChanged() {
        selectedChannelID = nil
        channelVideos = [:]
        channelLiveVideos = [:]
        channelContinuations = [:]
        channelCacheOrder = []
        channelLoadFailed = []
        allLiveVideos = []
        cookieLiveIDs = []
        liveSweepAt = nil
        if Settings.isLoggedIn {
            Task { @MainActor in await load(forceRefresh: true) }
        } else {
            // 実行中の取得が後から書き戻さないよう世代を進める
            loadGeneration += 1
            videos = []
            allChannels = []
            allChannelsLoaded = false
            continuation = nil
            isLoading = false
        }
    }

    @ViewBuilder
    private var content: some View {
        if !Settings.isLoggedIn {
            Spacer()
            VStack(spacing: 14) {
                Image(systemName: "rectangle.stack")
                    .font(.largeTitle)
                    .foregroundColor(.gray)
                Text(verbatim: L("登録チャンネルの新着"))
                    .font(.headline)
                    .foregroundColor(YTColor.primaryText)
                Text(verbatim: L("ログインすると、登録チャンネルの新着動画がここに表示されます。\nマイページからログインしてください。"))
                    .font(.footnote)
                    .foregroundColor(YTColor.secondaryText)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 40)
                Button(L("マイページで設定する")) { selectedTab = 4 }
                    .font(.subheadline.bold())
                    .foregroundColor(YTColor.background)
                    .padding(.horizontal, 24)
                    .padding(.vertical, 10)
                    .background(YTColor.primaryText)
                    .cornerRadius(20)
            }
            Spacer()
        } else if isLoading && videos.isEmpty && allChannels.isEmpty {
            // アバター行が無いとヘッダーが縮んで、読み込み後に
            // 跳ねるため、スケルトンで同じ高さを確保する
            loadingHeader
            Spacer()
            ProgressView().tint(YTColor.primaryText)
            Spacer()
        } else if allChannelsLoaded && allChannels.isEmpty
            && videos.isEmpty && !isLoading {
            // 登録が無いだけの状態。取得失敗のエラー表示と分ける
            Spacer()
            VStack(spacing: 14) {
                Image(systemName: "rectangle.stack")
                    .font(.largeTitle)
                    .foregroundColor(.gray)
                Text(verbatim: L("登録チャンネルがありません"))
                    .font(.headline)
                    .foregroundColor(YTColor.primaryText)
            }
            Spacer()
        } else if videos.isEmpty && allChannels.isEmpty && !isLoading {
            loadingHeader
            Spacer()
            ErrorStateView(message: errorMessage ?? L("登録チャンネルの動画を取得できませんでした。")) {
                Task { @MainActor in await load() }
            }
            Spacer()
        } else {
            ZStack(alignment: .top) {
            ScrollViewReader { proxy in
            ScrollView {
                // アンカーはLazyVStackの外に置く。内側だと
                // 画面外判定で位置更新が止まり、ヘッダーが
                // 畳まなくなることがある
                VStack(spacing: 0) {
                // ヘッダーを重ねるための余白
                CollapsingHeaderSpacer(state: headerState)
                    .id("subs-top")
                LazyVStack(spacing: 6) {
                    if selectedFilter == "ライブ" && isLiveSweeping {
                        HStack(spacing: 8) {
                            ProgressView()
                                .tint(YTColor.primaryText)
                            Text(verbatim: L("ライブを確認中…"))
                                .font(.footnote)
                                .foregroundColor(YTColor.secondaryText)
                        }
                        .padding(.vertical, 8)
                    }
                    let filtered = filteredVideos
                    // 末尾判定はID集合で持つ（enumerated配列を
                    // 再描画のたびに作り直さないため。絞り込み後の
                    // 末尾で判定する点は従来通り）
                    let tailIDs = Set(filtered.suffix(5).map(\.id))
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 320),
                                                 spacing: 12, alignment: .top)],
                              spacing: 6) {
                    ForEach(filtered) { video in
                        VideoCardView(video: video,
                                      onVideoTap: { session.open(video) },
                                      onLiveVideoTap: { session.open($0) }) { channelID in
                            path.append(.channel(channelID))
                        }
                        .onAppear {
                            if tailIDs.contains(video.id) {
                                Task { @MainActor in await loadMore() }
                            }
                        }
                    }
                    }
                    if filtered.isEmpty && !hasMoreToLoad
                        && !isLiveSweeping
                        && !(selectedChannelID.map {
                            loadingChannelIDs.contains($0)
                        } ?? false) {
                        Text(selectedChannelID != nil
                             && channelLoadFailed.contains(selectedChannelID!)
                             ? L("このチャンネルの動画を取得できませんでした")
                             : (offlineState.isOffline
                                ? L(Settings.offlineModeEnabled
                                    ? "オフラインモードです"
                                    : "オフラインです")
                                : (selectedChannelID == nil
                                   && videos.isEmpty
                                   ? (errorMessage
                                      ?? L("該当する動画がありません"))
                                   : L("該当する動画がありません"))))
                            .font(.footnote)
                            .foregroundColor(YTColor.secondaryText)
                            .padding(.vertical, 32)
                    }
                    if hasMoreToLoad && bottomLoadStalled {
                        let loading = isLoadingMore
                            || (selectedChannelID.map {
                                loadingChannelIDs.contains($0)
                            } ?? false)
                        Button {
                            bottomLoadStalled = false
                            Task { @MainActor in await loadMore(fromBottom: true) }
                        } label: {
                            HStack(spacing: 8) {
                                if loading {
                                    ProgressView()
                                        .tint(YTColor.primaryText)
                                }
                                Text(verbatim: L("続きを読み込む"))
                            }
                            .font(.subheadline.bold())
                            .foregroundColor(YTColor.primaryText)
                            .padding(.horizontal, 20)
                            .padding(.vertical, 10)
                            .background(YTColor.surfaceDim)
                            .cornerRadius(20)
                        }
                        .disabled(loading)
                        .opacity(loading ? 0.6 : 1)
                        .padding(.vertical, 12)
                    }
                }
                .padding(.top, 6)
                .padding(.bottom, 16 + tabBarBottomInset)
                }
            }
            .scrollBounceBehavior(.always)
            .collapsingHeaderScroll(headerState) {
                await load(forceRefresh: true)
            }
            .onChange(of: scrollTopSignal) { _, _ in
                // 別ページを開いた状態でタブを押したらまずルートへ
                // 戻る（マイページと同じ公式方式）
                if !path.isEmpty {
                    path = []
                } else {
                    withAnimation(.easeInOut(duration: 0.35)) {
                        proxy.scrollTo("subs-top", anchor: .top)
                    }
                    // スクロールの慣性が残っていると1回目の
                    // scrollToが打ち消されることがあるため、
                    // 少し置いてもう一度寄せる（既に最上部なら
                    // 見た目は変わらない）
                    Task { @MainActor in
                        try? await Task.sleep(
                            nanoseconds: 300_000_000)
                        withAnimation(.easeInOut(duration: 0.35)) {
                            proxy.scrollTo("subs-top",
                                           anchor: .top)
                        }
                    }
                }
            }
            }
            CollapsingHeader(state: headerState) {
                // キャッシュ動画があると上のスケルトン分岐に
                // 入らず、アバター行だけフィード分で出て
                // 後から増えて跳ねる。登録一覧が来るまでは
                // ここでもスケルトンを出す
                if isLoading && !allChannelsLoaded {
                    loadingHeader
                } else {
                    VStack(spacing: 0) {
                        channelAvatarRow
                            .padding(.top, 7)
                            .padding(.bottom, 6)
                        filterChipsRow
                    }
                }
            }
            }
        }
    }

    /// 読み込み中・エラー時のヘッダー。アバター行は
    /// スケルトンで実物と同じ高さ（64＋名前＋余白）を
    /// 確保し、絞り込みチップは実物を出す
    private var loadingHeader: some View {
        VStack(spacing: 0) {
            // 実物と同じ横スクロール＋右端「すべて」の形にする。
            // 素のHStackだと6件分（478pt）が画面幅を超えて
            // はみ出し、レイアウトが崩れる
            HStack(spacing: 0) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 16) {
                        ForEach(0..<6, id: \.self) { _ in
                            VStack(spacing: 4) {
                                Circle()
                                    .fill(YTColor.surfaceDim)
                                    .frame(width: 56, height: 56)
                                    .frame(width: 64, height: 64)
                                Capsule()
                                    .fill(YTColor.surfaceDim)
                                    .frame(width: 40, height: 10)
                                    .frame(width: 64, height: 13)
                            }
                        }
                    }
                    .padding(.leading, 14)
                    .padding(.trailing, 4)
                    .padding(.vertical, 8)
                }
                .scrollDisabled(true)
                Text(verbatim: L("すべて"))
                    .font(.system(size: 13))
                    .foregroundColor(.blue)
                    .fixedSize()
                    .padding(.leading, 4)
                    .padding(.trailing, 4)
                    .padding(.vertical, 8)
            }
            .padding(.top, 7)
            .padding(.bottom, 6)
            filterChipsRow
        }
    }

    /// 公式方式：上部に登録チャンネルのアバター横スクロール。
    /// 右端の青文字「すべて」は公式iOS同様、横スクロール
    /// しても右端に固定表示され、タップで全一覧へ行く
    private var channelAvatarRow: some View {
        let latestPublished = latestPublishedAtByChannel
        let channels = displayChannels(latest: latestPublished)
        return HStack(spacing: 0) {
        ScrollView(.horizontal, showsIndicators: false) {
            // 登録チャンネル全部を出すため、画面外まで全部作らない
            LazyHStack(spacing: 16) {
                ForEach(channels, id: \.id) { channel in
                    Button {
                        // 公式方式：タップでそのチャンネルの動画だけに絞り込む。
                        // フィードに無いチャンネルでも、そのチャンネルの
                        // 動画を直接読み込む
                        if selectedChannelID == channel.id {
                            selectedChannelID = nil
                            // 見終わって外す時も既読時刻を進める
                            markChannelSeen(channel.id)
                        } else {
                            selectedChannelID = channel.id
                            markChannelSeen(channel.id)
                            Task { @MainActor in await loadChannelVideos(channel.id) }
                        }
                        bottomLoadStalled = false
                    } label: {
                        VStack(spacing: 4) {
                            AvatarView(
                                url: channel.avatar
                                    ?? avatarStore.avatarURL(for: channel.id),
                                size: 56,
                                initial: channel.title
                            )
                            .onAppear { avatarStore.request(channel.id) }
                            // 公式方式：選択枠はアイコンぴったりではなく少し離して太めに
                            .frame(width: 64, height: 64)
                            .overlay {
                                if selectedChannelID == channel.id {
                                    Circle()
                                        .stroke(YTColor.primaryText, lineWidth: 3)
                                        .frame(width: 64, height: 64)
                                }
                            }
                            // 右下の点は同じ場所で1つだけ。
                            // ライブ中は赤丸を優先し、新着の青丸は出さない
                            .overlay(alignment: .bottomTrailing) {
                                if channel.isLive {
                                    Circle()
                                        .fill(Color.red)
                                        .frame(width: 12, height: 12)
                                        .overlay {
                                            Circle().stroke(
                                                YTColor.background,
                                                lineWidth: 2)
                                        }
                                        .padding(.bottom, 6)
                                        .padding(.trailing, 6)
                                } else if hasNewVideos(
                                    channelID: channel.id,
                                    title: channel.title,
                                    latest: latestPublished) {
                                    Circle()
                                        .fill(YTColor.blue)
                                        .frame(width: 12, height: 12)
                                        .overlay {
                                            Circle().stroke(
                                                YTColor.background,
                                                lineWidth: 2)
                                        }
                                        .padding(.bottom, 6)
                                        .padding(.trailing, 6)
                                }
                            }
                            Text(channel.title)
                                .font(.caption2)
                                .foregroundColor(YTColor.primaryText)
                                .lineLimit(1)
                                .frame(width: 64)
                        }
                    }
                    // 押下時にラベルが半透明になるとアバター画像が
                    // 薄くなって一瞬ちらつくため、無変化スタイルにする
                    .buttonStyle(YTNoDimButtonStyle())
                }
            }
            .padding(.leading, 14)
            .padding(.trailing, 4)
            .padding(.vertical, 8)
        }
        Button {
            path.append(.subscribedChannels)
        } label: {
            Text(verbatim: L("すべて"))
                .font(.system(size: 13))
                .foregroundColor(.blue)
                .fixedSize()
                .padding(.leading, 4)
                .padding(.trailing, 4)
                .padding(.vertical, 8)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        }
        // アバター選択の切り替わりで軽く振動させる
        .sensoryFeedback(.selection, trigger: selectedChannelID)
    }

    /// 公式方式：絞り込みチップ
    /// 当たり判定がピルの高さ（約32pt）だけだと押しにくく、
    /// 真下の動画を押してしまうため、見た目のピルと間隔は
    /// 保ったまま上下左右へ広げる（左右2ptずつ＋間隔4ptで
    /// 従来の8pt、上下6ptずつで高さ約44pt）。下余白も
    /// その分広がり、ピルから動画まで約20pt空く
    private var filterChipsRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(filters, id: \.self) { filter in
                    Button {
                        selectedFilter = filter
                        bottomLoadStalled = false
                        // ライブ押下でも確認する（5分キャッシュ内は
                        // 再通信しない）
                        if filter == "ライブ" {
                            Task { @MainActor in await sweepAllLive() }
                        }
                    } label: {
                        Text(verbatim: L(filter))
                            .font(.subheadline.bold())
                            .foregroundColor(selectedFilter == filter ? YTColor.background : YTColor.primaryText)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(selectedFilter == filter
                                        ? YTColor.primaryText : YTColor.surfaceDim)
                            .cornerRadius(8)
                            .padding(.horizontal, 2)
                            .padding(.vertical, 6)
                            .contentShape(Rectangle())
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
        }
    }

    private func load(forceRefresh: Bool = false) async {
        // 取得中にアカウントが切り替わっても、旧アカウントの
        // 登録フィードを新アカウントのキャッシュへ保存しない
        let scope = Auth.loginScope
        loadGeneration += 1
        let generation = loadGeneration
        isLoading = true
        errorMessage = nil
        continuation = nil
        bottomLoadStalled = false
        // 登録チャンネル全一覧はフィードと並行に取る。
        // 失敗してもフィード分だけで表示を続ける
        // タイトルが取れない登録チャンネルもID照合に使うため含める
        // （含めないと、そのチャンネルがフィードにあっても
        // 未登録扱いでアイコン行から消えてしまう）
        let channelsTask = Task {
            try? await api.subscribedChannels(
                includeTitleless: true, forceRefresh: forceRefresh)
        }
        var feedLoaded = false
        do {
            let page = try await api.subscriptions(
                forceRefresh: forceRefresh)
            // 新しい取得が始まっていたらそちらに任せる
            // （アカウント切替時の取り直し等）
            guard generation == loadGeneration else {
                channelsTask.cancel()
                return
            }
            // 取得中にアカウントが切り替わっていたら、通信は
            // 新アカウントで送られた可能性もあるため、表示も
            // 保存もせずに現在の状態で取り直す
            guard Auth.loginScope == scope else {
                channelsTask.cancel()
                await load(forceRefresh: forceRefresh)
                return
            }
            feedLoaded = true
            withAnimation(.easeOut(duration: 0.3)) {
                videos = page.videos
            }
            FeedCache.save("subscriptions", page.videos,
                           scope: scope)
            continuation = page.continuation
            avatarStore.seedFromVideos(page.videos)
            avatarStore.requestAll(feedChannels.map(\.id))
        } catch {
            guard generation == loadGeneration else {
                channelsTask.cancel()
                return
            }
            if Auth.loginScope != scope {
                channelsTask.cancel()
                await load(forceRefresh: forceRefresh)
                return
            }
            errorMessage = (error as? LocalizedError)?.errorDescription
                ?? error.localizedDescription
        }
        let fetchedChannels = await channelsTask.value
        guard generation == loadGeneration else { return }
        if let channels = fetchedChannels {
            // 登録一覧の取得中に切り替わっていた場合も、
            // 旧アカウントの一覧を表示へ反映しない
            guard Auth.loginScope == scope else {
                await load(forceRefresh: forceRefresh)
                return
            }
            allChannels = channels
            allChannelsLoaded = true
            // アバター行が名前順になる原因切り分け用。
            // フィード側チャンネルが一覧と照合できているか
            let listedIDs = Set(channels.map(\.id))
            let feed = feedChannels
            InnerTubeData.recordDiagLine(
                key: Diag.data, label: "subsAvatar",
                line: "subsAvatar: videos=\(videos.count)"
                    + " channelID有=\(videos.filter { !$0.channelID.isEmpty }.count)"
                    + " feedChannels=\(feed.count)"
                    + " 一覧一致=\(feed.filter { listedIDs.contains($0.id) }.count)"
                    + " 一覧=\(channels.count)")
            avatarStore.seedFromChannels(channels)
            // 選択中チャンネルが登録一覧に無ければ絞り込みを外す
            // （アイコンが消えたまま絞り込みだけ残らないように）
            if let selectedChannelID, !channels.isEmpty,
               !channels.contains(where: { $0.id == selectedChannelID }) {
                self.selectedChannelID = nil
            }
        } else {
            InnerTubeData.recordDiagLine(
                key: Diag.data, label: "subsAvatar",
                line: "subsAvatar: 一覧取得失敗 videos=\(videos.count)"
                    + " channelID有=\(videos.filter { !$0.channelID.isEmpty }.count)")
        }
        // 青バッジの初回初期化。フィードと登録一覧に出ている
        // 全チャンネルを今の時刻で既読扱いにし、初回に全部へ
        // 青い点が付かないようにする。以後に現れたチャンネルは
        // 記録が無い＝新着ありとして扱う
        if feedLoaded && !channelSeenInitialized && !videos.isEmpty {
            let now = Date().timeIntervalSince1970
            for channel in displayChannels(
                latest: latestPublishedAtByChannel) {
                channelLastSeenAt[channel.id] = now
            }
            saveChannelLastSeenAt()
            channelSeenInitialized = true
            UserDefaults.standard.set(
                true, forKey: Self.channelSeenInitializedKey)
        }
        isLoading = false
        // プル更新時は選択中チャンネルの動画も取り直す
        if forceRefresh, let selectedChannelID {
            await loadChannelVideos(selectedChannelID, force: true)
        }
        // プル更新時はライブ全確認のキャッシュも捨てて
        // 確認し直す（赤丸を最新にするため絞り込みによらない）。
        // 途中で新しい取得が始まっていたらそちらに任せる
        if forceRefresh, generation == loadGeneration {
            liveSweepAt = nil
            await sweepAllLive()
        }
    }

    /// タブ表示時のライブ全確認。赤丸を最初から出すため、
    /// 登録一覧がまだ無ければ先に読み込んでから確認する。
    /// 5分キャッシュ内は sweepAllLive 側で再通信しない
    private func sweepLiveOnTabShown() async {
        guard Settings.isLoggedIn else { return }
        // 読み込み中なら終わるまで待つ（一部だけ確認して
        // キャッシュ時刻を進めてしまうのを防ぐ）
        while isLoading && !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        guard !Task.isCancelled else { return }
        if videos.isEmpty || (allChannels.isEmpty && !allChannelsLoaded) {
            await load()
        }
        await sweepAllLive()
    }

    /// 全登録チャンネルのライブタブを確認し、ライブ中動画を
    /// 集める。タブ表示時と「ライブ」チップ押下時に呼ぶ。
    /// 並列は5件までに制限し（ゲストMWEBの連打を避ける）、
    /// 結果は5分キャッシュする。失敗したチャンネルは既存
    /// 表示を壊さず飛ばし、1件も成功しなければ前回結果を保持する
    private func sweepAllLive() async {
        guard !isLiveSweeping else { return }
        // 取得中にアカウントが切り替わったら、旧アカウントの
        // 登録チャンネル分を書き戻さない
        let scope = Auth.loginScope
        // Cookieのguideバッジは1回1通信で軽いので
        // 抑制を60秒にし、ライブ開始直後でも
        // 赤丸が遅れないようにする。全確認は600秒
        let cacheSeconds = CookieAuth.isLoggedIn
            ? 60 : Self.liveSweepCacheSeconds
        if let liveSweepAt,
           Date().timeIntervalSince(liveSweepAt)
               < cacheSeconds {
            return
        }
        // 登録一覧が取れていれば全件、無ければアバター行の分
        var ids = allChannels.map(\.id).filter { !$0.isEmpty }
        if ids.isEmpty {
            // title:擬似IDのままbrowseしないよう実IDだけに絞る
            ids = displayChannels(
                latest: latestPublishedAtByChannel).map(\.id)
                .filter { ITParse.isValidChannelID($0) }
        }
        var seenIDs = Set<String>()
        ids = ids.filter { seenIDs.insert($0).inserted }
        guard !ids.isEmpty else { return }
        // Cookieログイン中はWEB guideの赤バッジだけ。
        // 失敗しても全チャンネル確認には落とさず、
        // 60秒後の再確認に任せる
        if CookieAuth.isLoggedIn {
            let badgeIDs = await api.cookieGuideLiveIDs()
            guard Auth.loginScope == scope else { return }
            if let badgeIDs {
                cookieLiveIDs = badgeIDs
            }
            liveSweepAt = Date()
            return
        }
        isLiveSweeping = true
        defer { isLiveSweeping = false }
        let api = self.api
        var collected: [String: [VideoItem]] = [:]
        var succeeded = 0
        // 1件終わるごとに次を投入し、同時実行を5件までに保つ
        let fetchLive: @Sendable (String) async -> (String, [VideoItem]?) = {
            channelID in
            guard let page = try? await api.channel(
                id: channelID, tab: .live) else {
                return (channelID, nil)
            }
            return (channelID, page.videos.filter(\.isLive))
        }
        await withTaskGroup(
            of: (String, [VideoItem]?).self
        ) { group in
            var index = 0
            while index < min(3, ids.count) {
                let channelID = ids[index]
                index += 1
                group.addTask { await fetchLive(channelID) }
            }
            for await (channelID, live) in group {
                if let live {
                    succeeded += 1
                    collected[channelID] = live
                }
                if index < ids.count {
                    let nextID = ids[index]
                    index += 1
                    group.addTask { await fetchLive(nextID) }
                }
            }
        }
        // 取得中にアカウントが切り替わっていたら捨てる
        // （liveSweepAtも進めず、新アカウント側で確認し直す）
        guard Auth.loginScope == scope else { return }
        // 全滅時は前回結果とキャッシュ時刻を保持し、
        // 次のタブ表示・チップ押下で再試行できるようにする
        guard succeeded > 0 else { return }
        var seen = Set<String>()
        allLiveVideos = ids
            .flatMap { collected[$0] ?? [] }
            .filter { seen.insert($0.id).inserted }
        // 選択時取得の保持分にも反映する（赤丸・選択時一覧用）。
        // 失敗したチャンネルは既存分を上書きしない
        for (channelID, live) in collected {
            channelLiveVideos[channelID] = live
            if live.isEmpty {
                LiveChannelStore.shared.markNotLive(channelID)
            } else {
                LiveChannelStore.shared.markLive(
                    channelID, video: live.first)
            }
        }
        liveSweepAt = Date()
    }

    /// 選択したチャンネルの動画（動画タブ＋ライブ中）を直接読み込む。
    /// フィードに新着が無いチャンネルでも動画が出るようにする
    private func loadChannelVideos(_ channelID: String,
                                   force: Bool = false) async {
        if !force && channelVideos[channelID] != nil {
            trimChannelCache(keeping: channelID)
            return
        }
        if loadingChannelIDs.contains(channelID) { return }
        // 取得中にアカウントが切り替わったら書き戻さない
        let scope = Auth.loginScope
        loadingChannelIDs.insert(channelID)
        channelLoadFailed.remove(channelID)
        let videosTask = Task {
            try? await api.channel(id: channelID, forceRefresh: force)
        }
        let liveTask = Task {
            try? await api.channel(id: channelID, tab: .live,
                                   forceRefresh: force)
        }
        let page = await videosTask.value
        let livePage = await liveTask.value
        loadingChannelIDs.remove(channelID)
        guard Auth.loginScope == scope else { return }
        guard let page else {
            channelLoadFailed.insert(channelID)
            return
        }
        var seen = Set<String>()
        channelVideos[channelID] = page.videos
            .filter { seen.insert($0.id).inserted }
        if let token = page.continuation {
            channelContinuations[channelID] = token
        } else {
            channelContinuations.removeValue(forKey: channelID)
        }
        channelLiveVideos[channelID] = (livePage?.videos ?? [])
            .filter(\.isLive)
        if channelLiveVideos[channelID]?.isEmpty == false {
            LiveChannelStore.shared.markLive(
                channelID,
                video: channelLiveVideos[channelID]?.first)
        } else if livePage != nil {
            LiveChannelStore.shared.markNotLive(channelID)
        }
        trimChannelCache(keeping: channelID)
    }

    /// チャンネル別保持は24チャンネルまで。選択中と
    /// 今使ったチャンネルは捨てない（ライブ全確認で入った
    /// channelLiveVideosの他チャンネル分は登録数で
    /// 頭打ちになるため対象外）
    private func trimChannelCache(keeping channelID: String) {
        channelCacheOrder.removeAll { $0 == channelID }
        channelCacheOrder.append(channelID)
        while channelCacheOrder.count > 24 {
            guard let evict = channelCacheOrder.first(
                where: { $0 != selectedChannelID
                    && $0 != channelID }) else { break }
            channelCacheOrder.removeAll { $0 == evict }
            channelVideos.removeValue(forKey: evict)
            channelContinuations.removeValue(forKey: evict)
            channelLiveVideos.removeValue(forKey: evict)
        }
    }

    private func loadMore(fromBottom: Bool = false) async {
        guard !isLoadingMore, !isLoading else { return }
        // 取得中にアカウントが切り替わったら、旧アカウントの
        // 続きを書き戻さない（失敗時のトークン破棄もしない）
        let scope = Auth.loginScope
        // チャンネル選択中はそのチャンネルの続きを先に読み込む
        // （「ライブ」絞り込み時はフィード側でライブを探す）
        if let selectedChannelID, selectedFilter != "ライブ",
           let token = channelContinuations[selectedChannelID] {
            isLoadingMore = true
            let filteredCountBefore = filteredVideos.count
            let fetched = try? await api.channel(
                id: selectedChannelID, continuation: token)
            guard Auth.loginScope == scope else {
                isLoadingMore = false
                return
            }
            if let page = fetched {
                let known = Set((channelVideos[selectedChannelID] ?? [])
                    .map(\.id))
                let fresh = page.videos.filter { !known.contains($0.id) }
                channelVideos[selectedChannelID, default: []] += fresh
                if (channelVideos[selectedChannelID]?.count ?? 0) >= 600 {
                    // 無制限に溜めない
                    channelContinuations.removeValue(forKey: selectedChannelID)
                } else if fresh.isEmpty && page.continuation == token {
                    channelContinuations.removeValue(forKey: selectedChannelID)
                } else if let next = page.continuation {
                    channelContinuations[selectedChannelID] = next
                } else {
                    channelContinuations.removeValue(forKey: selectedChannelID)
                }
                bottomLoadStalled = fromBottom
                    && filteredVideos.count == filteredCountBefore
            } else {
                channelContinuations.removeValue(forKey: selectedChannelID)
                bottomLoadStalled = fromBottom && continuation != nil
            }
            isLoadingMore = false
            return
        }
        guard let token = continuation else { return }
        isLoadingMore = true
        let filteredCountBefore = filteredVideos.count
        let fetched = try? await api.subscriptions(
            continuation: token)
        guard Auth.loginScope == scope else {
            isLoadingMore = false
            return
        }
        if let page = fetched {
            let known = Set(videos.map(\.id))
            let fresh = page.videos.filter { !known.contains($0.id) }
            videos += fresh
            continuation = (fresh.isEmpty && page.continuation == token)
                || videos.count >= 600
                ? nil : page.continuation
            // 絞り込み結果が増えなければ自動読み込みは止める
            // （最下部の目印が見えたまま連鎖しないように）
            bottomLoadStalled = fromBottom
                && filteredVideos.count == filteredCountBefore
        } else {
            continuation = nil
        }
        isLoadingMore = false
    }
}

// MARK: - 動画リスト画面（履歴・再生リスト共通）

struct VideoListView: View {
    let title: String
    @Binding var path: [Route]
    /// 自分の再生リストの時だけ、そのIDを渡すとスワイプ削除可
    var removablePlaylistID: String? = nil
    var fetch: (String?, Bool) async throws -> FeedPage
    private let api = InnerTubeData()
    // 閉じるアニメーション中も文を残すため分けて保持
    @State private var removeAlert = ""
    @State private var showRemoveAlert = false
    @State private var showRename = false
    @State private var renameTitle = ""
    @State private var showDelete = false
    @State private var headerDescription: String?
    @State private var currentPrivacy: String?
    @State private var showEditDescription = false
    @State private var editDescription = ""

    @Environment(\.playbackSessionRef) private var sessionRef
    private var session: PlaybackSession {
        // RootViewが必ず注入する。無い場合は開けないだけ
        sessionRef ?? PlaybackSession()
    }
    @Environment(\.ytCustomTabBarBottomInset)
    private var tabBarBottomInset
    @State private var videos: [VideoItem] = []
    @State private var continuation: String?
    @State private var isLoading = true
    @State private var isLoadingMore = false
    @State private var errorMessage: String?

    var body: some View {
        Group {
            if isLoading && videos.isEmpty {
                ProgressView().tint(YTColor.primaryText)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let errorMessage, videos.isEmpty {
                ErrorStateView(message: errorMessage) {
                    Task { @MainActor in await load() }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if videos.isEmpty {
                Text(verbatim: L("動画がありません"))
                    .font(.footnote)
                    .foregroundColor(YTColor.secondaryText)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                // スワイプ削除（swipeActions）はListでしか効かないため
                // ScrollView+LazyVStackからListへ。見た目は区切り線なし・
                // 余白を従来に寄せて変えない
                List {
                    if let headerDescription,
                       !headerDescription.isEmpty {
                        Text(headerDescription)
                            .font(.subheadline)
                            .foregroundColor(
                                YTColor.secondaryText)
                            .lineLimit(2)
                            .listRowSeparator(.hidden)
                            .listRowBackground(
                                YTColor.background)
                    }
                    ForEach(videos) { video in
                        VideoRowView(video: video,
                                     onTap: { session.open(video) })
                            .onAppear {
                                if video.id == videos.last?.id {
                                    Task { @MainActor in await loadMore() }
                                }
                            }
                            .listRowInsets(EdgeInsets(
                                top: 7, leading: 12,
                                bottom: 7, trailing: 12))
                            .listRowSeparator(.hidden)
                            .listRowBackground(YTColor.background)
                            .swipeActions(edge: .trailing,
                                          allowsFullSwipe: true) {
                                if removablePlaylistID != nil {
                                    Button(role: .destructive) {
                                        remove(video)
                                    } label: {
                                        Label(L("削除"),
                                              systemImage: "trash")
                                    }
                                    // 全体のtint（白）がdestructiveの
                                    // 赤背景を上書きして真っ白になるため
                                    // 赤背景・白文字を明示する
                                    .tint(.red)
                                }
                            }
                    }
                    if isLoadingMore {
                        ProgressView().tint(YTColor.primaryText)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .listRowSeparator(.hidden)
                            .listRowBackground(YTColor.background)
                    }
                    if tabBarBottomInset > 0 {
                        Color.clear
                            .frame(height: tabBarBottomInset)
                            .listRowInsets(EdgeInsets())
                            .listRowSeparator(.hidden)
                            .listRowBackground(YTColor.background)
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .refreshable { await load(forceRefresh: true) }
            }
        }
        .background(YTColor.background)
        .navigationTitle(title)
        .ytLegacyBackButton(path: $path, forcePlain: true)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(YTColor.background, for: .navigationBar)
        .toolbar {
            if let removablePlaylistID {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        if let url = URL(string:
                            "https://www.youtube.com/playlist?list="
                            + (removablePlaylistID
                                .hasPrefix("VL")
                               ? String(removablePlaylistID
                                   .dropFirst(2))
                               : removablePlaylistID)) {
                            ShareLink(item: url) {
                                Label(L("共有"),
                                      systemImage:
                                        "square.and.arrow.up")
                            }
                        }
                        Button(L("説明文を編集")) {
                            editDescription =
                                headerDescription ?? ""
                            showEditDescription = true
                        }
                        Button(L("名前を変更")) {
                            renameTitle = title
                            showRename = true
                        }
                        Button(L("再生リストを削除"),
                               role: .destructive) {
                            showDelete = true
                        }
                        Menu(L("公開範囲")) {
                            Button {
                                setPrivacy(
                                    removablePlaylistID,
                                    "PUBLIC")
                            } label: {
                                if currentPrivacy == "PUBLIC" {
                                    Label(L("公開"),
                                          systemImage:
                                            "checkmark")
                                } else {
                                    Text(L("公開"))
                                }
                            }
                            Button {
                                setPrivacy(
                                    removablePlaylistID,
                                    "UNLISTED")
                            } label: {
                                if currentPrivacy == "UNLISTED" {
                                    Label(L("限定公開"),
                                          systemImage:
                                            "checkmark")
                                } else {
                                    Text(L("限定公開"))
                                }
                            }
                            Button {
                                setPrivacy(
                                    removablePlaylistID,
                                    "PRIVATE")
                            } label: {
                                if currentPrivacy == "PRIVATE" {
                                    Label(L("非公開"),
                                          systemImage:
                                            "checkmark")
                                } else {
                                    Text(L("非公開"))
                                }
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                    }
                }
            }
        }
        .confirmationDialog(
            L("再生リストを削除しますか？"),
            isPresented: $showDelete,
            titleVisibility: .visible) {
            Button(L("削除"), role: .destructive) {
                if let removablePlaylistID {
                    deletePlaylist(removablePlaylistID)
                }
            }
            Button(L("キャンセル"), role: .cancel) {}
        }
        .alert(L("説明文を編集"),
               isPresented: $showEditDescription) {
            TextField(L("説明文"),
                      text: $editDescription)
            Button(L("キャンセル"), role: .cancel) {}
            Button(L("保存")) {
                if let removablePlaylistID {
                    saveDescription(removablePlaylistID)
                }
            }
        }
        .alert(L("名前を変更"),
               isPresented: $showRename) {
            TextField(L("新しい再生リスト名"),
                      text: $renameTitle)
            Button(L("キャンセル"), role: .cancel) {}
            Button(L("保存")) {
                if let removablePlaylistID {
                    rename(removablePlaylistID)
                }
            }
            .disabled(renameTitle.trimmingCharacters(
                in: .whitespaces).isEmpty)
        }
        .alert(LK("削除できませんでした"),
               isPresented: $showRemoveAlert) {
            Button("OK", role: .cancel) { }
        } message: {
            Text(removeAlert)
        }
        .task {
            await load()
            // 説明文は自分の再生リストだけ。
            // 後で見る／高評価は対象外で通信しない
            if let removablePlaylistID,
               removablePlaylistID.hasPrefix("PL")
                || removablePlaylistID.hasPrefix("VLPL") {
                let metadata = await api
                    .playlistMetadata(
                        id: removablePlaylistID)
                headerDescription =
                    metadata?.description
                currentPrivacy = metadata?.privacy
            }
        }
    }

    private func showRemoveAlertMessage(_ message: String) {
        removeAlert = message
        showRemoveAlert = true
    }

    private func saveDescription(_ playlistID: String) {
        let value = editDescription
        Task { @MainActor in
            let ok = await api.setPlaylistDescription(
                playlistID: playlistID,
                description: value)
            if ok {
                headerDescription = value
            } else {
                showRemoveAlertMessage(
                    L("説明文を変更できませんでした。"))
            }
        }
    }

    private func deletePlaylist(_ playlistID: String) {
        Task { @MainActor in
            let ok = await api.deletePlaylist(
                playlistID: playlistID)
            if ok {
                if !path.isEmpty { path.removeLast() }
            } else {
                showRemoveAlertMessage(
                    L("再生リストを削除できませんでした。"))
            }
        }
    }

    private func rename(_ playlistID: String) {
        let newTitle = renameTitle.trimmingCharacters(
            in: .whitespaces)
        guard !newTitle.isEmpty else { return }
        Task { @MainActor in
            let ok = await api.renamePlaylist(
                playlistID: playlistID, title: newTitle)
            if !ok {
                showRemoveAlertMessage(
                    L("名前を変更できませんでした。"))
            }
        }
    }

    private func setPrivacy(_ playlistID: String,
                            _ privacy: String) {
        Task { @MainActor in
            let ok = await api.setPlaylistPrivacy(
                playlistID: playlistID, privacy: privacy)
            if ok {
                currentPrivacy = privacy
            } else {
                showRemoveAlertMessage(
                    L("公開範囲を変更できませんでした。"))
            }
        }
    }

    /// スワイプ削除。先に一覧から消し、サーバー側で失敗したら
    /// 元の位置へ戻して知らせる
    private func remove(_ video: VideoItem) {
        guard let playlistID = removablePlaylistID,
              let index = videos.firstIndex(where: { $0.id == video.id })
        else { return }
        withAnimation { _ = videos.remove(at: index) }
        Task { @MainActor in
            let ok = await api.removeFromPlaylist(
                playlistID: playlistID, video: video)
            if !ok {
                withAnimation {
                    videos.insert(video,
                                  at: min(index, videos.count))
                }
                showRemoveAlertMessage(
                    L("再生リストから削除できませんでした。"))
            }
        }
    }

    private func load(forceRefresh: Bool = false) async {
        isLoading = true
        errorMessage = nil
        continuation = nil
        do {
            let page = try await fetch(nil, forceRefresh)
            videos = page.videos
            AvatarStore.shared.seedFromVideos(page.videos)
            continuation = page.continuation
        } catch {
            errorMessage = (error as? LocalizedError)?.errorDescription
                ?? error.localizedDescription
        }
        isLoading = false
    }

    private func loadMore() async {
        guard let token = continuation, !isLoadingMore, !isLoading else { return }
        isLoadingMore = true
        if let page = try? await fetch(token, false) {
            let known = Set(videos.map(\.id))
            videos += page.videos.filter { !known.contains($0.id) }
            AvatarStore.shared.seedFromVideos(page.videos)
            continuation = videos.count >= 1000
                ? nil : page.continuation
        } else {
            continuation = nil
        }
        isLoadingMore = false
    }
}

struct HistoryView: View {
    @Environment(\.ytCustomTabBarBottomInset)
    private var tabBarBottomInset
    @Binding var path: [Route]
    @Environment(\.playbackSessionRef) private var sessionRef
    private var session: PlaybackSession {
        // RootViewが必ず注入する。無い場合は開けないだけ
        sessionRef ?? PlaybackSession()
    }
    private let api = InnerTubeData()
    @State private var videos: [VideoItem] = []
    @State private var continuation: String?
    @State private var isLoading = true
    @State private var isLoadingMore = false
    @State private var errorMessage: String?
    @State private var kindFilter = "すべて"
    @State private var loadGeneration = 0

    private let kinds = ["すべて", "動画", "ショート", "ライブ"]

    /// 動画ID→ローカル記録。動画ごとに記録一覧を走査しないよう
    /// 1回だけ辞書を作って引く
    private var recordMap: [String: WatchRecord] {
        Dictionary(LocalWatchHistory.records.map { ($0.video.id, $0) },
                   uniquingKeysWith: { first, _ in first })
    }

    private func kind(of video: VideoItem,
                      recordMap: [String: WatchRecord]) -> String {
        if video.isLive { return "ライブ" }
        if video.isShort == true { return "ショート" }
        if let record = recordMap[video.id], record.isShort {
            return "ショート"
        }
        // 長さだけでは判定しない（60秒以下の通常動画が
        // ショートに混ざるため）
        return "動画"
    }

    private func filteredVideos(
        recordMap: [String: WatchRecord]) -> [VideoItem] {
        kindFilter == "すべて" ? videos
            : videos.filter { kind(of: $0, recordMap: recordMap) == kindFilter }
    }

    /// 公式方式の日付グループ。視聴日時はローカル記録から引く
    /// （サーバー履歴は日時を返さないため、記録が無い分は「それ以前」）。
    private var groups: [(title: String, videos: [VideoItem])] {
        let calendar = Calendar.current
        let now = Date()
        // 境界日は動画ごとに計算し直さず1回だけ求める
        let weekAgo = calendar.date(byAdding: .day, value: -7, to: now)
        let monthAgo = calendar.date(byAdding: .month, value: -1, to: now)
        func bucket(_ date: Date?) -> String {
            guard let date else { return "それ以前" }
            if calendar.isDateInToday(date) { return "今日" }
            if calendar.isDateInYesterday(date) { return "昨日" }
            if let weekAgo, date >= weekAgo { return "今週" }
            if let monthAgo, date >= monthAgo { return "今月" }
            return "それ以前"
        }
        let map = recordMap
        var order: [String] = []
        var grouped: [String: [VideoItem]] = [:]
        for video in filteredVideos(recordMap: map) {
            // サーバーの日付セクションを優先し、
            // 無い分だけローカル記録で分ける
            let title = video.historySection
                ?? bucket(map[video.id]?.watchedAt)
            if grouped[title] == nil {
                order.append(title)
            }
            grouped[title, default: []].append(video)
        }
        return order.compactMap { title in
            grouped[title].map { (title, $0) }
        }
    }

    var body: some View {
        Group {
            if isLoading && videos.isEmpty {
                ProgressView().tint(YTColor.primaryText)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let errorMessage, videos.isEmpty {
                ErrorStateView(message: errorMessage) {
                    Task { @MainActor in await load() }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                // グループ化（記録辞書の構築含む）は
                // body評価ごとに1回だけ行う
                let currentGroups = groups
                VStack(spacing: 0) {
                    kindChips
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 14,
                                   pinnedViews: [.sectionHeaders]) {
                            ForEach(currentGroups, id: \.title) { group in
                                Section {
                                    // 日付ごとにショートを
                                    // 横並び、通常動画を縦に
                                    let shorts = group.videos.filter {
                                        kind(of: $0,
                                             recordMap: recordMap)
                                            == "ショート"
                                    }
                                    let normals = group.videos.filter {
                                        kind(of: $0,
                                             recordMap: recordMap)
                                            != "ショート"
                                    }
                                    if !shorts.isEmpty {
                                        ScrollView(
                                            .horizontal,
                                            showsIndicators: false) {
                                            LazyHStack(
                                                alignment: .top,
                                                spacing: 12) {
                                                ForEach(shorts) { short in
                                                    historyShortCard(short)
                                                }
                                            }
                                        }
                                    }
                                    ForEach(normals) { video in
                                        VideoRowView(
                                            video: video,
                                            onTap: { session.open(video) })
                                            .onAppear {
                                                if video.id == videos.last?.id {
                                                    Task { @MainActor in await loadMore() }
                                                }
                                            }
                                    }
                                } header: {
                                    Text(verbatim: L(group.title))
                                        .font(.headline)
                                        .foregroundColor(YTColor.primaryText)
                                        .frame(maxWidth: .infinity,
                                               alignment: .leading)
                                        .padding(.vertical, 6)
                                        .background(YTColor.background)
                                }
                            }
                            if currentGroups.isEmpty {
                                Text(verbatim: L("該当する履歴がありません"))
                                    .font(.footnote)
                                    .foregroundColor(YTColor.secondaryText)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 32)
                            }
                            if isLoadingMore {
                                ProgressView()
                                    .tint(YTColor.primaryText)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 12)
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.top, 10)
                        .padding(.bottom, 10 + tabBarBottomInset)
                    }
                    .refreshable { await load(forceRefresh: true) }
                }
            }
        }
        .background(YTColor.background)
        .navigationTitle(LK("履歴"))
        .ytLegacyBackButton(path: $path, forcePlain: true)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(YTColor.background, for: .navigationBar)
        .task {
            await load()
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button(L("表示中の履歴をすべて非表示"), role: .destructive) {
                        Settings.hideHistoryItems(videos.map(\.id))
                        videos = []
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .foregroundColor(YTColor.primaryText)
                        .accessibilityLabel(L("その他"))
                }
            }
            .ytToolbarGlass(false)
        }
    }

    private func historyShortCard(
        _ short: VideoItem) -> some View {
        ZStack(alignment: .bottomLeading) {
            Rectangle()
                .fill(YTColor.placeholder)
                .overlay {
                    CachedImage(
                        url: short.thumbnailURL,
                        maxPixelSize: 640)
                }
            Text(short.title)
                .font(.caption2.bold())
                .foregroundColor(.white)
                .lineLimit(2)
                .shadow(color: .black, radius: 2)
                .padding(6)
        }
        .frame(width: 110, height: 196)
        .clipped()
        .cornerRadius(10)
        .contentShape(Rectangle())
        .onTapGesture { session.open(short) }
        .onAppear {
            if short.id == videos.last?.id {
                Task { @MainActor in await loadMore() }
            }
        }
    }

    /// 公式方式の種類フィルタチップ
    private var kindChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(kinds, id: \.self) { kind in
                    Button {
                        kindFilter = kind
                    } label: {
                        Text(verbatim: L(kind))
                            .font(.subheadline.bold())
                            .foregroundColor(kindFilter == kind
                                             ? YTColor.background
                                             : YTColor.primaryText)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(kindFilter == kind
                                        ? YTColor.primaryText
                                        : YTColor.surfaceDim)
                            .cornerRadius(8)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
    }

    private func merged(serverVideos: [VideoItem]) -> [VideoItem] {
        // ローカル記録分を先頭に統合（サーバー履歴に無い分も日付付きで出す）
        let hidden = Set(Settings.hiddenHistoryIDs)
        var seen = Set<String>()
        var result: [VideoItem] = []
        for record in LocalWatchHistory.records
        where !hidden.contains(record.video.id) {
            if seen.insert(record.video.id).inserted {
                result.append(record.video)
            }
        }
        for video in serverVideos where !hidden.contains(video.id) {
            if seen.insert(video.id).inserted {
                result.append(video)
            }
        }
        return result
    }

    private func load(forceRefresh: Bool = false) async {
        isLoading = true
        errorMessage = nil
        continuation = nil
        // ローカル分は即表示、サーバー履歴で裏更新。
        // ただし更新時（既に表示中）にローカル分だけへ戻すと
        // サーバー分が一瞬消えて一覧が急に変わるため、
        // 初回表示の時だけ即表示し、更新時は新着が来るまで
        // 現在の一覧をそのまま残す
        if videos.isEmpty {
            videos = merged(serverVideos: [])
        }
        loadGeneration += 1
        let generation = loadGeneration
        do {
            let page = try await api.history(forceRefresh: forceRefresh)
            guard generation == loadGeneration else { return }
            videos = merged(serverVideos: page.videos)
            continuation = page.continuation
        } catch {
            guard generation == loadGeneration else { return }
            if videos.isEmpty {
                errorMessage = (error as? LocalizedError)?.errorDescription
                    ?? error.localizedDescription
            }
        }
        isLoading = false
    }

    private func loadMore() async {
        guard let token = continuation, !isLoadingMore, !isLoading else { return }
        isLoadingMore = true
        if let page = try? await api.history(continuation: token) {
            let known = Set(videos.map(\.id))
            let hidden = Set(Settings.hiddenHistoryIDs)
            videos += page.videos.filter {
                !known.contains($0.id) && !hidden.contains($0.id)
            }
            continuation = videos.count >= 1000
                ? nil : page.continuation
        } else {
            continuation = nil
        }
        isLoadingMore = false
    }
}

/// ダウンロード一覧（オフライン）
struct DownloadsView: View {
    @Binding var path: [Route]
    @Environment(\.playbackSessionRef) private var sessionRef
    private var session: PlaybackSession {
        // RootViewが必ず注入する。無い場合は開けないだけ
        sessionRef ?? PlaybackSession()
    }
    @Environment(\.ytCustomTabBarBottomInset)
    private var tabBarBottomInset
    @ObservedObject private var downloads = DownloadManager.shared

    var body: some View {
        Group {
            if downloads.items.isEmpty {
                VStack(spacing: 14) {
                    Image(systemName: "arrow.down.to.line")
                        .font(.largeTitle)
                        .foregroundColor(.gray)
                    Text(verbatim: L("ダウンロードした動画はありません"))
                        .font(.footnote)
                        .foregroundColor(YTColor.secondaryText)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(downloads.items) { item in
                        HStack(spacing: 12) {
                            CachedImage(url: item.thumbnailURL, maxPixelSize: 360)
                                .frame(width: 120, height: 68)
                                .overlay(alignment: .topLeading) {
                                    if item.isMembersOnly == true {
                                        MembersOnlyBadge(padding: 4)
                                    }
                                }
                                .clipped()
                                .cornerRadius(8)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(item.title)
                                    .font(.subheadline)
                                    .foregroundColor(YTColor.primaryText)
                                    .lineLimit(2)
                                Text(item.channelTitle)
                                    .font(.caption)
                                    .foregroundColor(YTColor.secondaryText)
                                    .lineLimit(1)
                            }
                            Spacer()
                        }
                        .contentShape(Rectangle())
                        .onTapGesture {
                            let video = VideoItem(
                                id: item.id, title: item.title,
                                channelID: "", channelTitle: item.channelTitle,
                                thumbnailURL: item.thumbnailURL,
                                isMembersOnly:
                                    item.isMembersOnly == true)
                            session.openLocal(video: video,
                                              fileURL: downloads.fileURL(for: item))
                        }
                        .swipeActions {
                            Button(L("削除"), role: .destructive) {
                                downloads.delete(item)
                            }
                            .tint(.red)
                        }
                    }
                    if tabBarBottomInset > 0 {
                        Color.clear
                            .frame(height: tabBarBottomInset)
                            .listRowInsets(EdgeInsets())
                            .listRowSeparator(.hidden)
                            .listRowBackground(YTColor.background)
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
            }
        }
        .background(YTColor.background)
        .navigationTitle(LK("オフライン"))
        .ytLegacyBackButton(path: $path, forcePlain: true)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(YTColor.background, for: .navigationBar)
    }
}

/// 登録チャンネル全一覧（公式の「すべて表示」）
struct SubscribedChannelsView: View {
    @Binding var path: [Route]
    @Environment(\.ytCustomTabBarBottomInset)
    private var tabBarBottomInset
    @State private var channels: [ChannelItem] = []
    @State private var isLoading = true
    @State private var errorMessage: String?
    private let api = InnerTubeData()

    var body: some View {
        Group {
            if isLoading && channels.isEmpty {
                ProgressView().tint(YTColor.primaryText)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let errorMessage, channels.isEmpty {
                ErrorStateView(message: errorMessage) {
                    Task { @MainActor in await load() }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if channels.isEmpty {
                Text(verbatim: L("登録チャンネルを取得できませんでした"))
                    .font(.footnote)
                    .foregroundColor(YTColor.secondaryText)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(channels) { channel in
                            HStack(spacing: 14) {
                                AvatarView(url: channel.avatarURL, size: 48,
                                           initial: channel.title)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(channel.title)
                                        .font(.subheadline.bold())
                                        .foregroundColor(YTColor.primaryText)
                                        .lineLimit(1)
                                    if let subs = Format.normalizeCountText(channel.subscriberText) {
                                        Text(subs)
                                            .font(.caption)
                                            .foregroundColor(YTColor.secondaryText)
                                    }
                                }
                                Spacer()
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .contentShape(Rectangle())
                             .onTapGesture {
                                if ITParse.isValidChannelID(channel.id) {
                                    path.append(.channel(channel.id))
                                }
                            }
                        }
                    }
                    .padding(.bottom, tabBarBottomInset)
                }
                .refreshable { await load(forceRefresh: true) }
            }
        }
        .background(YTColor.background)
        .navigationTitle(LK("登録チャンネル"))
        .ytLegacyBackButton(path: $path, forcePlain: true)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(YTColor.background, for: .navigationBar)
        .task { await load() }
    }

    private func load(forceRefresh: Bool = false) async {
        isLoading = true
        errorMessage = nil
        do {
            channels = try await api.subscribedChannels(
                forceRefresh: forceRefresh)
        } catch {
            errorMessage = (error as? LocalizedError)?.errorDescription
                ?? error.localizedDescription
        }
        isLoading = false
    }
}

struct PlaylistView: View {
    let playlistID: String
    let title: String
    var removable: Bool = false
    @Binding var path: [Route]
    private let api = InnerTubeData()

    var body: some View {
        VideoListView(title: title, path: $path,
                      removablePlaylistID: removable ? playlistID : nil) {
            continuation, forceRefresh in
            try await api.playlist(id: playlistID,
                                   continuation: continuation,
                                   forceRefresh: forceRefresh)
        }
    }
}

// MARK: - マイページ（公式レイアウト寄せ）

struct MyPageView: View {
    var scrollTopSignal: Int = 0
    /// 自前従来型タブバーの高さ。safeAreaInsetはTabView内へ
    /// 伝わらないため、RootViewから渡す（ショートと同じ方式）。
    /// これが無いと最下部（設定行・バージョン表示）がタブバーの
    /// 後ろに隠れて、スクロールしても出し切れない
    var bottomInset: CGFloat = 0
    @Environment(\.playbackSessionRef) private var sessionRef
    private var session: PlaybackSession {
        // RootViewが必ず注入する。無い場合は開けないだけ
        sessionRef ?? PlaybackSession()
    }
    @State private var path: [Route] = []
    @State private var account: AccountInfo?
    @State private var historyPreview: [VideoItem] = []
    @State private var historyLoading = true
    @State private var myPlaylists: [PlaylistItem] = []
    @State private var playlistsLoading = true
    @State private var showSettings = false
    /// 設定を開いた時点のログイン状態。閉じた時に
    /// 変わっていたらホーム／登録タブへ知らせる
    @State private var settingsLoginScope: String?
    @State private var alertMessage = ""
    @State private var showAlert = false
    /// アカウントアイコン由来の代表色（公式のマイページ上部
    /// グラデーション用）。アイコン未取得・未ログイン時はnil
    @State private var headerTint: Color?
    @State private var loadGeneration = 0
    @Environment(\.colorScheme) private var colorScheme
    // マイページグラデーション実験設定（設定→その他→実験）
    @AppStorage(Settings.myPageGradientDarkCenterKey)
    private var gradientDarkCenter =
        YTExperimentDefaults.myPageGradientDarkCenter
    @AppStorage(Settings.myPageGradientDarkMiddleKey)
    private var gradientDarkMiddle =
        YTExperimentDefaults.myPageGradientDarkMiddle
    @AppStorage(Settings.myPageGradientDarkOuterKey)
    private var gradientDarkOuter = YTExperimentDefaults.myPageGradientDarkOuter
    @AppStorage(Settings.myPageGradientLightCenterKey)
    private var gradientLightCenter =
        YTExperimentDefaults.myPageGradientLightCenter
    @AppStorage(Settings.myPageGradientLightMiddleKey)
    private var gradientLightMiddle =
        YTExperimentDefaults.myPageGradientLightMiddle
    @AppStorage(Settings.myPageGradientLightOuterKey)
    private var gradientLightOuter =
        YTExperimentDefaults.myPageGradientLightOuter
    @AppStorage(Settings.myPageGradientMiddleLocationKey)
    private var gradientMiddleLocation =
        YTExperimentDefaults.myPageGradientMiddleLocation
    @AppStorage(Settings.myPageGradientOuterLocationKey)
    private var gradientOuterLocation =
        YTExperimentDefaults.myPageGradientOuterLocation
    @AppStorage(Settings.myPageGradientRadiusKey)
    private var gradientRadius = YTExperimentDefaults.myPageGradientRadius
    @AppStorage(Settings.myPageGradientHeightKey)
    private var gradientHeight = YTExperimentDefaults.myPageGradientHeight
    @AppStorage(Settings.myPageGradientTopOverflowKey)
    private var gradientTopOverflow =
        YTExperimentDefaults.myPageGradientTopOverflow
    @AppStorage(Settings.myPageGradientCenterXKey)
    private var gradientCenterX = YTExperimentDefaults.myPageGradientCenterX
    @AppStorage(Settings.myPageGradientCenterYKey)
    private var gradientCenterY = YTExperimentDefaults.myPageGradientCenterY
    @AppStorage(Settings.myPageGradientSaturationKey)
    private var gradientSaturation =
        YTExperimentDefaults.myPageGradientSaturation

    private let api = InnerTubeData()

    /// 実験設定の値を表示範囲内へ収める（保存値が範囲外でも
    /// グラデーションのstop順序や寸法を壊さない）
    private func gradientClamped(_ value: Double,
                                 _ range: ClosedRange<Double>) -> Double {
        min(max(value, range.lowerBound), range.upperBound)
    }

    private var gradientCenterOpacity: Double {
        gradientClamped(colorScheme == .dark
                        ? gradientDarkCenter : gradientLightCenter,
                        0...1)
    }

    private var gradientMiddleOpacity: Double {
        gradientClamped(colorScheme == .dark
                        ? gradientDarkMiddle : gradientLightMiddle,
                        0...1)
    }

    private var gradientOuterOpacity: Double {
        gradientClamped(colorScheme == .dark
                        ? gradientDarkOuter : gradientLightOuter,
                        0...1)
    }

    private var gradientMiddleStop: CGFloat {
        CGFloat(gradientClamped(gradientMiddleLocation, 0...1))
    }

    private var gradientOuterStop: CGFloat {
        max(gradientMiddleStop,
            CGFloat(gradientClamped(gradientOuterLocation, 0...1)))
    }

    private var gradientRadiusValue: CGFloat {
        CGFloat(gradientClamped(gradientRadius, 50...1000))
    }

    private var gradientHeightValue: CGFloat {
        CGFloat(gradientClamped(gradientHeight, 100...1200))
    }

    private var gradientTopOverflowValue: CGFloat {
        CGFloat(gradientClamped(gradientTopOverflow, 0...400))
    }

    private var gradientCenterXValue: CGFloat {
        CGFloat(gradientClamped(gradientCenterX, 0...200))
    }

    private var gradientCenterYValue: CGFloat {
        CGFloat(gradientClamped(gradientCenterY, -100...300))
    }

    private var gradientSaturationValue: Double {
        gradientClamped(gradientSaturation, 0...2)
    }

    private var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
    }

    var body: some View {
        NavigationStack(path: $path) {
            ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Color.clear.frame(height: 1).id("mypage-top")
                    accountHeader
                    if Settings.isLoggedIn {
                        historySection
                        librarySection
                    } else {
                        loginPrompt
                    }
                    settingsSection
                }
                .frame(maxWidth: 640)
                .frame(maxWidth: .infinity)
                .padding(.bottom, 24 + bottomInset)
                // 公式同様、アカウントアイコン周りに色が集まり
                // 放射状に溶けるグラデーション。スクロールと一緒に
                // 流れるようコンテンツ側の背景に敷き、ステータス
                // バー下まで届くよう上へはみ出させる。濃さ・減衰
                // 位置・半径・高さ・上はみ出し・中心位置は
                // 設定→その他→実験で変えられる（初期値は中心が
                // アイコン中心、半径400ptで消え切る）
                .background(alignment: .top) {
                    if let headerTint {
                        GeometryReader { geo in
                            RadialGradient(
                                stops: [
                                    .init(color: headerTint.opacity(
                                        gradientCenterOpacity),
                                          location: 0),
                                    .init(color: headerTint.opacity(
                                        gradientMiddleOpacity),
                                          location: gradientMiddleStop),
                                    .init(color: headerTint.opacity(
                                        gradientOuterOpacity),
                                          location: gradientOuterStop),
                                    .init(color: headerTint.opacity(0),
                                          location: 1),
                                ],
                                center: UnitPoint(
                                    x: geo.size.width > 0
                                        ? (gradientCenterXValue
                                           // 640ptカラムの中央寄せ分。
                                           // これが無いと横画面で中心が
                                           // アイコンから約47pt左へずれる
                                           + max(0, (geo.size.width
                                                      - 640) / 2)
                                           + geo.size.width / 2)
                                            / (geo.size.width * 2)
                                        : 0.12,
                                    y: (gradientCenterYValue
                                        + gradientTopOverflowValue)
                                        / gradientHeightValue),
                                startRadius: 0,
                                endRadius: gradientRadiusValue)
                            // 横画面で最大幅の外や左右
                            // セーフエリアで途切れないよう
                            // 左右へ広げて敷く
                            .frame(width: geo.size.width * 2,
                                   height: gradientHeightValue)
                            .offset(x: -geo.size.width / 2,
                                    y: -gradientTopOverflowValue)
                            .saturation(gradientSaturationValue)
                        }
                        .allowsHitTesting(false)
                    }
                }
            }
            .onChange(of: scrollTopSignal) { _, _ in
                // 別ページ（履歴等）を開いた状態でマイページタブを
                // 押したら、公式同様まずマイページへ戻る。
                // 以前は裏のルート画面だけスクロールしていて
                // 戻らなかった
                if !path.isEmpty {
                    path = []
                } else {
                    withAnimation(.easeInOut(duration: 0.35)) {
                        proxy.scrollTo("mypage-top", anchor: .top)
                    }
                    // スクロールの慣性が残っていると1回目の
                    // scrollToが打ち消されることがあるため、
                    // 少し置いてもう一度寄せる（既に最上部なら
                    // 見た目は変わらない）
                    Task { @MainActor in
                        try? await Task.sleep(
                            nanoseconds: 300_000_000)
                        withAnimation(.easeInOut(duration: 0.35)) {
                            proxy.scrollTo("mypage-top",
                                           anchor: .top)
                        }
                    }
                }
            }
            // プル更新。アカウント（名前・アイコン）・履歴
            // プレビュー・自分の再生リスト一覧を取り直す。
            // 後で見る等の固定行は開いた先で取得するので対象外
            .refreshable { await loadAccount(forceRefresh: true) }
            }
            .background(YTColor.background)
            .navigationBarHidden(true)
            .navigationDestination(for: Route.self) { route in
                RouteDestination(route: route, path: $path)
            }
            .task { await loadAccount() }
            .task(id: headerAvatarURL) { await updateHeaderTint() }
            .onChange(of: showSettings) { _, shown in
                // 開く直前のログイン状態を覚えておく
                // （歯車・ログイン誘導のどちらから開いても同じ）
                if shown {
                    settingsLoginScope = Auth.loginScope
                }
            }
            .sheet(isPresented: $showSettings, onDismiss: {
                // ログイン状態が変わっていたら、ホーム／
                // 登録タブ／Musicにも取り直しを知らせる
                // （マイページ自身は設定内の変更ごとに
                // loadAccount済み）
                let scopeAtOpen = settingsLoginScope
                settingsLoginScope = nil
                guard scopeAtOpen != Auth.loginScope else {
                    return
                }
                NotificationCenter.default.post(
                    name: .ytLoginScopeChanged, object: nil)
            }) {
                SettingsSheetView {
                    Task { @MainActor in await loadAccount() }
                }
                .ytSheetContentWidth()
                .ytSheetBackground()
            }
            .alert("YTLite", isPresented: $showAlert) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(alertMessage)
            }
        }
    }

    /// グラデーション色の元になるアイコン。アカウント取得前は
    /// 保持済みURL（タブバー用）で先に色を出す
    private var headerAvatarURL: URL? {
        if let url = account?.avatarURL { return url }
        guard Settings.isLoggedIn,
              !Settings.accountAvatarURL.isEmpty else { return nil }
        return URL(string: Settings.accountAvatarURL)
    }

    private func updateHeaderTint() async {
        guard let url = headerAvatarURL else {
            headerTint = nil
            return
        }
        guard let image = await ImageCache.shared.image(
            for: url, maxPixelSize: 128) else { return }
        // 無彩色アイコンでは前の色を残さず消す
        let tint = image.ytRepresentativeColor
        // 取得中にアイコンが変わっていたら古い色を当てない
        guard headerAvatarURL == url else { return }
        withAnimation(.easeInOut(duration: 0.4)) {
            headerTint = tint
        }
    }

    private var accountHeader: some View {
        HStack(spacing: 14) {
            AvatarView(url: account?.avatarURL, size: 64, initial: account?.name)
            VStack(alignment: .leading, spacing: 2) {
                Text(account?.name
                     ?? (OAuth.isLoggedIn ? L("ログイン中（Googleアカウント）")
                         : L("ゲスト")))
                    .font(.title3.bold())
                    .foregroundColor(YTColor.primaryText)
                    .lineLimit(1)
                if let handle = account?.handle {
                    Text(handle)
                        .font(.caption)
                        .foregroundColor(YTColor.secondaryText)
                }
                Text(Settings.isLoggedIn
                     ? L("チャンネルを表示")
                     : L("ログインすると登録チャンネル・履歴が使えます"))
                    .font(.caption)
                    .foregroundColor(YTColor.secondaryText)
            }
            Spacer()
            Button {
                showSettings = true
            } label: {
                Image(systemName: "gearshape")
                    .font(.title3)
                    .foregroundColor(YTColor.primaryText)
            }
            .accessibilityLabel(L("設定"))
        }
        .padding(.horizontal, 16)
        .padding(.top, 16)
        .padding(.bottom, 8)
    }

    private var loginPrompt: some View {
        VStack(spacing: 12) {
            Text(verbatim: L("ログインすると、登録チャンネル・履歴が使えます。"))
                .font(.footnote)
                .foregroundColor(YTColor.secondaryText)
                .multilineTextAlignment(.center)
            Button(L("ログインする")) { showSettings = true }
                .font(.subheadline.bold())
                .foregroundColor(YTColor.background)
                .padding(.horizontal, 24)
                .padding(.vertical, 10)
                .background(YTColor.primaryText)
                .cornerRadius(20)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 24)
    }

    private var historySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            // 公式同様「履歴 ›」見出し自体がタップで履歴一覧へ
            Button { path.append(.history) } label: {
                HStack(spacing: 4) {
                    Text(verbatim: L("履歴"))
                        .font(.headline)
                        .foregroundColor(YTColor.primaryText)
                    Image(systemName: "chevron.right")
                        .font(.subheadline.bold())
                        .foregroundColor(YTColor.secondaryText)
                }
                .padding(.vertical, 2)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 16)

            if historyPreview.isEmpty, historyLoading {
                // 履歴プレビュー（横スクロールのカード）と同じ寸法の
                // スケルトン。取得完了時のレイアウト跳ねを小さくする
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: 10) {
                        ForEach(0..<3, id: \.self) { _ in
                            VStack(alignment: .leading, spacing: 4) {
                                RoundedRectangle(cornerRadius: 8)
                                    .fill(YTColor.placeholder)
                                    .frame(width: 160, height: 90)
                                RoundedRectangle(cornerRadius: 4)
                                    .fill(YTColor.placeholder)
                                    .frame(width: 160, height: 14)
                                RoundedRectangle(cornerRadius: 4)
                                    .fill(YTColor.placeholder)
                                    .frame(width: 120, height: 14)
                                RoundedRectangle(cornerRadius: 4)
                                    .fill(YTColor.placeholder)
                                    .frame(width: 90, height: 11)
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            } else if historyPreview.isEmpty {
                Text(verbatim: L("履歴がありません"))
                    .font(.footnote)
                    .foregroundColor(YTColor.secondaryText)
                    .padding(.horizontal, 16)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: 10) {
                        ForEach(historyPreview) { video in
                            VStack(alignment: .leading, spacing: 4) {
                                ZStack(alignment: .bottomTrailing) {
                                    // AsyncImageは共有セッションでCookie自動処理を
                                    // するため使わず、自前キャッシュ経由にする
                                    ZStack {
                                        Rectangle().fill(YTColor.placeholder)
                                        CachedImage(url: video.thumbnailURL, maxPixelSize: 480)
                                    }
                                    .frame(width: 160, height: 90)
                                    .overlay(alignment: .topLeading) {
                                        if video.isMembersOnly {
                                            MembersOnlyBadge(padding: 4)
                                        }
                                    }
                                    .clipped()
                                    .cornerRadius(8)
                                    .overlay(alignment: .bottom) {
                                        if let percent = video.watchedPercent,
                                           percent > 0 {
                                            WatchedProgressBar(percent: percent)
                                        }
                                    }
                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                                    ThumbnailBadge(
                                        video: video, style: .row,
                                        includeStatus: false)
                                }
                                Text(video.title)
                                    .font(.caption)
                                    .foregroundColor(YTColor.primaryText)
                                    .lineLimit(2)
                                    .frame(width: 160, alignment: .leading)
                                Text(video.channelTitle)
                                    .font(.caption2)
                                    .foregroundColor(YTColor.secondaryText)
                                    .lineLimit(1)
                            }
                            .contentShape(Rectangle())
                            .onTapGesture { session.open(video) }
                        }
                    }
                    .padding(.horizontal, 16)
                }
            }
        }
        .padding(.vertical, 12)
    }

    private var librarySection: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(verbatim: L("再生リスト"))
                .font(.headline)
                .foregroundColor(YTColor.primaryText)
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 4)

            libraryRow(icon: "clock", label: L("後で見る")) {
                path.append(.playlist(id: "WL", title: L("後で見る"), removable: true))
            }
            libraryRow(icon: "hand.thumbsup", label: L("高く評価した動画")) {
                path.append(.playlist(id: "LL", title: L("高く評価した動画"), removable: true))
            }
            // 自分で作った再生リスト。以前はここが固定行だけで
            // myPlaylists() を呼んでおらず、「後で見る」等しか
            // 出ていなかった
            if myPlaylists.isEmpty, playlistsLoading {
                ForEach(0..<2, id: \.self) { _ in
                    playlistSkeletonRow
                }
            } else {
                ForEach(myPlaylists) { playlist in
                    playlistLibraryRow(playlist)
                }
            }
            libraryRow(icon: "arrow.down.to.line", label: L("オフライン")) {
                path.append(.downloads)
            }
        }
    }

    private func libraryRow(icon: String, label: String,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 18) {
                Image(systemName: icon)
                    .font(.title3)
                    .foregroundColor(YTColor.primaryText)
                    .frame(width: 28)
                Text(label)
                    .font(.subheadline)
                    .foregroundColor(YTColor.primaryText)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundColor(YTColor.secondaryText)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 13)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// 自分の再生リスト行（サムネイル＋名前＋本数）
    private func playlistLibraryRow(_ playlist: PlaylistItem) -> some View {
        Button {
            path.append(.playlist(id: playlist.id, title: playlist.title,
                                removable: true))
        } label: {
            HStack(spacing: 14) {
                ZStack(alignment: .bottomTrailing) {
                    // AsyncImageは共有セッションでCookie自動処理を
                    // するため使わず、自前キャッシュ経由にする
                    ZStack {
                        Rectangle().fill(YTColor.placeholder)
                        // 86pt枠×3倍で足りる（480pxデコードは過大。
                        // 256はMusicアートワーク寸法として黒帯
                        // 切り抜き対象になるため258にする）
                        CachedImage(url: playlist.thumbnailURL, maxPixelSize: 258)
                    }
                    .frame(width: 86, height: 48)
                    .clipped()
                    .cornerRadius(6)
                    Image(systemName: "list.bullet.rectangle.fill")
                        .foregroundColor(YTColor.primaryText)
                        .font(.caption2)
                        .padding(3)
                        .background(Color.black.opacity(0.7))
                        .cornerRadius(3)
                        .padding(3)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(playlist.title)
                        .font(.subheadline)
                        .foregroundColor(YTColor.primaryText)
                        .lineLimit(2)
                    if let count = playlist.videoCountText {
                        Text(count)
                            .font(.caption2)
                            .foregroundColor(YTColor.secondaryText)
                    }
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundColor(YTColor.secondaryText)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// 再生リスト行と同じ寸法のスケルトン（取得完了時の跳ね防止）
    private var playlistSkeletonRow: some View {
        HStack(spacing: 14) {
            RoundedRectangle(cornerRadius: 6)
                .fill(YTColor.placeholder)
                .frame(width: 86, height: 48)
            VStack(alignment: .leading, spacing: 6) {
                RoundedRectangle(cornerRadius: 4)
                    .fill(YTColor.placeholder)
                    .frame(width: 160, height: 14)
                RoundedRectangle(cornerRadius: 4)
                    .fill(YTColor.placeholder)
                    .frame(width: 80, height: 11)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var settingsSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            Divider().background(YTColor.divider)
                .padding(.vertical, 8)
            libraryRow(icon: "gearshape", label: L("設定")) {
                showSettings = true
            }
            Text(verbatim: Lf("YTLite %@ — データ取得・再生ともInnerTube（非公式）の軽量クライアント。個人利用向け。", "\(appVersion)"))
                .font(.caption2)
                .foregroundColor(YTColor.secondaryText)
                .padding(.horizontal, 16)
                .padding(.top, 8)
        }
    }

    private func loadAccount(forceRefresh: Bool = false) async {
        loadGeneration += 1
        let generation = loadGeneration
        if Settings.isLoggedIn {
            if historyPreview.isEmpty { historyLoading = true }
            if myPlaylists.isEmpty { playlistsLoading = true }
        }
        // アカウント・自分の再生リストは並行取得（直列だと
        // マイページ表示がその分遅れる）。プル更新時は
        // 応答キャッシュを読まず取り直す
        async let accountTask = api.account(forceRefresh: forceRefresh)
        async let playlistsTask = api.myPlaylists(forceRefresh: forceRefresh)
        // 取得失敗時は既存表示を消さない（プル更新で一瞬
        // ゲスト表示・空一覧に戻らないように）。未ログイン時は
        // account()がnil・myPlaylists()が空を返すのでそのまま反映
        if let fetched = await accountTask,
           generation == loadGeneration {
            account = fetched
        } else if !Settings.isLoggedIn {
            account = nil
        }
        if Settings.isLoggedIn {
            if let page = try? await api.history(forceRefresh: forceRefresh),
               generation == loadGeneration {
                // 履歴一覧と同じ並び（ローカル記録を先頭に、
                // サーバー履歴を重複なしで続ける）。プレビュー
                // だけサーバー順だと一覧と順番が食い違う
                let hidden = Set(Settings.hiddenHistoryIDs)
                var seen = Set<String>()
                var merged: [VideoItem] = []
                for record in LocalWatchHistory.records
                where !hidden.contains(record.video.id) {
                    if seen.insert(record.video.id).inserted {
                        merged.append(record.video)
                    }
                }
                for video in page.videos
                where !hidden.contains(video.id) {
                    if seen.insert(video.id).inserted {
                        merged.append(video)
                    }
                }
                historyPreview = Array(merged.prefix(10))
            }
        } else {
            historyPreview = []
        }
        historyLoading = false
        if let fetched = await playlistsTask,
           generation == loadGeneration,
           (!fetched.isEmpty || myPlaylists.isEmpty
            || !Settings.isLoggedIn) {
            // 空応答で既存一覧を消さない
            myPlaylists = fetched
        }
        playlistsLoading = false
    }
}

extension UIImage {
    /// マイページ上部グラデーション用の代表色。16×16へ縮小して
    /// 彩度の高い画素を重く平均する（単色アイコンはその色、
    /// 写真アイコンは目立つ色に寄る）。ほぼ無彩色ならnilで
    /// グラデーション自体を出さない
    var ytRepresentativeColor: Color? {
        let side = 16
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        guard let context = CGContext(
            data: &pixels, width: side, height: side,
            bitsPerComponent: 8, bytesPerRow: side * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let cgImage else { return nil }
        context.draw(cgImage, in: CGRect(x: 0, y: 0,
                                         width: side, height: side))
        var r = 0.0, g = 0.0, b = 0.0, total = 0.0
        for i in stride(from: 0, to: pixels.count, by: 4) {
            let alpha = Double(pixels[i + 3]) / 255
            guard alpha > 0.5 else { continue }
            let pr = Double(pixels[i]) / 255 / alpha
            let pg = Double(pixels[i + 1]) / 255 / alpha
            let pb = Double(pixels[i + 2]) / 255 / alpha
            let saturation = max(pr, pg, pb) - min(pr, pg, pb)
            let weight = 0.05 + saturation * saturation
            r += pr * weight
            g += pg * weight
            b += pb * weight
            total += weight
        }
        guard total > 0 else { return nil }
        r /= total; g /= total; b /= total
        guard max(r, g, b) - min(r, g, b) > 0.08 else { return nil }
        return Color(red: r, green: g, blue: b)
    }
}

/// 実験設定の1行。スライダーと数値入力のどちらでも
/// 変えられ、数値は範囲内へ収めて保存する
private struct OfficialTabBarValueRow: View {
    var title: String
    @Binding var value: Double
    var defaultValue: Double
    var range: ClosedRange<Double>
    var step: Double
    @State private var text = ""
    @State private var draft: Double?
    @FocusState private var focused: Bool

    /// スライド中は下書きだけ動かし、止めた時に保存・反映する
    /// （連続したUserDefaults書き込みと再描画を避ける）
    private var clampedValue: Binding<Double> {
        Binding(
            get: {
                // 過去にnan/infが保存されていても
                // スライダーが壊れないよう初期値へ寄せる
                let current = draft ?? value
                guard current.isFinite else {
                    return min(max(defaultValue,
                                   range.lowerBound),
                               range.upperBound)
                }
                return min(max(current, range.lowerBound),
                           range.upperBound)
            },
            set: { if $0.isFinite { draft = $0 } })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: title)
                    Text(verbatim: String(
                        format: L("初期値 %@"),
                        formatted(defaultValue)))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                TextField("0.00", text: $text)
                    .keyboardType(.decimalPad)
                    .multilineTextAlignment(.trailing)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 76)
                    .focused($focused)
                    .accessibilityLabel(title)
                    .onSubmit { commit() }
            }
            Slider(value: clampedValue, in: range, step: step) {
                editing in
                if !editing, let draft {
                    value = draft
                    self.draft = nil
                }
            }
        }
        .onAppear { text = formatted(value) }
        .onChange(of: value) { _, newValue in
            text = formatted(newValue)
        }
        .onChange(of: focused) { _, isFocused in
            if !isFocused { commit() }
        }
        .onDisappear {
            // ドラッグ中に離脱しても下書きを保存する
            if let draft {
                value = draft
                self.draft = nil
            }
            if focused { commit() }
        }
    }

    private func formatted(_ number: Double) -> String {
        String(format: "%.2f", number)
    }

    private func commit() {
        let normalized = text
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ",", with: ".")
        // "nan" / "inf" の貼り付けはDoubleとして
        // 読めてしまうため、有限値だけ受け付ける
        if let number = Double(normalized), number.isFinite {
            value = min(max(number, range.lowerBound),
                        range.upperBound)
        }
        text = formatted(value)
    }
}


/// 背景アートワークへ重ねる黒幕の濃さ（0〜0.8）。
/// スライド中は下書きだけ動かし、離した時に保存・反映する
/// （連続した保存とウィジェット再読込を避ける）
private struct WidgetBackgroundDimRow: View {
    @Binding var config: MusicWidgetConfig
    let sizeKey: String
    @State private var draft: Double?

    private var value: Binding<Double> {
        Binding(
            get: {
                draft ?? config.backgroundDimOpacity(
                    sizeKey: sizeKey)
            },
            set: { draft = $0 })
    }

    var body: some View {
        HStack(spacing: 12) {
            Text(verbatim: L("黒幕"))
            Slider(value: value, in: 0...0.8, step: 0.01) {
                editing in
                if !editing, let draft {
                    config.setBackgroundDimOpacity(
                        draft, sizeKey: sizeKey)
                    self.draft = nil
                }
            }
            Text(verbatim:
                "\(Int((value.wrappedValue * 100).rounded()))%")
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 44, alignment: .trailing)
        }
        .disabled(!config.blurredBackground(
            sizeKey: sizeKey))
        .opacity(config.blurredBackground(
            sizeKey: sizeKey) ? 1 : 0.4)
        .onDisappear {
            // ドラッグ中に離脱しても下書きを保存する
            if let draft {
                config.setBackgroundDimOpacity(
                    draft, sizeKey: sizeKey)
                self.draft = nil
            }
        }
    }
}


/// ウィジェット部品の配置編集。5列×9行の区切り枠へ
/// 部品をドラッグして移す（完全自由配置ではなく
/// 枠へ吸着する離散配置）。サイズごとに別配置で、
/// 移動先に部品が居たら入れ替わる。
/// プレビューはチップではなく実物と同じ部品・寸法・
/// 背景で描き、再生中の曲があればその曲名と
/// アートワークを使う
private struct WidgetLayoutEditor: View {
    @Binding var config: MusicWidgetConfig
    @Binding var sizeKey: String
    @State private var dragging: MusicWidgetPart?
    @State private var selected: MusicWidgetPart = .artwork
    @State private var dragTranslation = CGSize.zero
    @State private var previewState = MusicWidgetStore.load()
    @State private var previewArtwork: UIImage?
    @State private var repeatTask: Task<Void, Never>?
    // リピート中の矢印（古いジェスチャの終了で
    // 新しいリピートを止めないため）
    @State private var repeatOwner: String?

    private var aspect: CGFloat {
        switch sizeKey {
        case "small": return 1
        case "large": return 338.0 / 354.0
        default: return 338.0 / 158.0
        }
    }

    // 小は実物比（中・大の約47%幅）で中央に置く。
    // 全幅に広げると大とほぼ同じ大きさに見えるため
    private var widthFraction: CGFloat {
        sizeKey == "small" ? 158.0 / 338.0 : 1
    }

    // 部品寸法はウィジェット本体（YTLiteWidget）と
    // 同じ値。プレビュー幅も実物に近いため、
    // そのままのpt数で実物通りに見える
    private var artworkSize: CGFloat {
        switch sizeKey {
        case "small": return 40
        case "large": return 168
        default: return 104
        }
    }

    private var artworkCorner: CGFloat {
        switch sizeKey {
        case "small": return 8
        case "large": return 16
        default: return 12
        }
    }

    private var titleSize: CGFloat {
        switch sizeKey {
        case "small": return 14
        case "large": return 19
        default: return 16
        }
    }

    private var artistSize: CGFloat {
        switch sizeKey {
        case "small": return 12
        case "large": return 15
        default: return 13
        }
    }

    private var controlSize: CGFloat {
        switch sizeKey {
        case "small": return 24
        case "large": return 34
        default: return 28
        }
    }

    private func isVisible(_ part: MusicWidgetPart) -> Bool {
        config.isVisible(part: part, sizeKey: sizeKey)
    }

    private func cellCenter(_ cell: Int,
                            size: CGSize) -> CGPoint {
        let column = cell % MusicWidgetConfig.gridColumns
        let row = cell / MusicWidgetConfig.gridColumns
        return CGPoint(
            x: size.width * (CGFloat(column) + 0.5)
                / CGFloat(MusicWidgetConfig.gridColumns),
            y: size.height * (CGFloat(row) + 0.5)
                / CGFloat(MusicWidgetConfig.gridRows))
    }

    private var actualSize: CGSize {
        switch sizeKey {
        case "small": return CGSize(width: 158, height: 158)
        case "large": return CGSize(width: 338, height: 354)
        default: return CGSize(width: 338, height: 158)
        }
    }
    private func margin(_ size: CGSize) -> CGFloat {
        16 * size.width / actualSize.width
    }
    private func innerSize(_ size: CGSize) -> CGSize {
        CGSize(width: size.width - margin(size) * 2,
               height: size.height - margin(size) * 2)
    }
    private func scale(_ size: CGSize) -> CGFloat {
        size.width / (actualSize.width - 32)
    }

    private func textWidth(width: CGFloat) -> CGFloat {
        switch sizeKey {
        case "small": return width
        case "large": return min(width * 0.78, 240)
        default: return width * 0.58
        }
    }

    /// 進捗バーの幅。ウィジェット本体と同じく、
    /// 中は右列（曲名と同じ幅）に収める
    private func progressWidth(width: CGFloat) -> CGFloat {
        let k = width / (actualSize.width - 32)
        return sizeKey == "medium"
            ? textWidth(width: width)
            : max(0, width - 16 * k)
    }

    /// 部品の概算サイズ。ウィジェット本体と同じ計算で、
    /// 枠中心への配置ではみ出しを抑えるために使う
    private func partSize(_ part: MusicWidgetPart,
                          size: CGSize) -> CGSize {
        let k = scale(size)
        switch part {
        case .artwork:
            return CGSize(width: artworkSize * k,
                          height: artworkSize * k)
        case .title:
            return CGSize(
                width: textWidth(width: size.width),
                height: titleSize * 2.6 * k)
        case .artist:
            return CGSize(
                width: textWidth(width: size.width),
                height: artistSize * 1.5 * k)
        case .previous, .playPause, .next:
            return CGSize(width: controlSize * k,
                          height: controlSize * k)
        case .progress:
            return CGSize(
                width: progressWidth(width: size.width),
                height: (sizeKey == "small" ? 12 : 24) * k)
        }
    }

    /// 実物と同じ、はみ出さない範囲へ寄せた表示位置
    private func anchor(part: MusicWidgetPart,
                        size: CGSize) -> CGPoint {
        let center = cellCenter(
            config.placement(part: part, sizeKey: sizeKey),
            size: size)
        let partSize = partSize(part, size: size)
        var x = center.x
        var y = center.y
        if partSize.width < size.width {
            x = min(max(x, partSize.width / 2),
                    size.width - partSize.width / 2)
        } else {
            x = size.width / 2
        }
        if partSize.height < size.height {
            y = min(max(y, partSize.height / 2),
                    size.height - partSize.height / 2)
        } else {
            y = size.height / 2
        }
        let off = config.offset(part: part, sizeKey: sizeKey)
        // 既に画面外へ保存された値でも、編集画面では
        // 見える範囲へ寄せて掴み直せるようにする
        let clamped = clampedOffset(
            part: part, x: off.x, y: off.y)
        let k = scale(size)
        return CGPoint(x: x + clamped[0] * k,
                       y: y + clamped[1] * k)
    }

    /// 部品がウィジェット内（余白16ptを除いた内側）に
    /// 収まるオフセット範囲へクランプする。オフセットは
    /// 実物pt（プレビュー寸法÷実物寸法で換算済み）で、
    /// 内側寸法は実物寸法−32pt、部品寸法はk=1の値
    private func clampedOffset(
        part: MusicWidgetPart, x: Double, y: Double
    ) -> [Double] {
        let inner = CGSize(
            width: actualSize.width - 32,
            height: actualSize.height - 32)
        let center = cellCenter(
            config.placement(part: part, sizeKey: sizeKey),
            size: inner)
        let partSize = partSize(part, size: inner)
        var cx = center.x
        var cy = center.y
        if partSize.width < inner.width {
            cx = min(max(cx, partSize.width / 2),
                     inner.width - partSize.width / 2)
        } else {
            cx = inner.width / 2
        }
        if partSize.height < inner.height {
            cy = min(max(cy, partSize.height / 2),
                     inner.height - partSize.height / 2)
        } else {
            cy = inner.height / 2
        }
        let minX = Double(partSize.width / 2 - cx)
        let maxX = Double(
            inner.width - partSize.width / 2 - cx)
        let minY = Double(partSize.height / 2 - cy)
        let maxY = Double(
            inner.height - partSize.height / 2 - cy)
        let safeX = x.isFinite ? x : 0
        let safeY = y.isFinite ? y : 0
        // 内側より大きい部品は中央固定（ずれ0）
        let clampedX = partSize.width < inner.width
            ? min(max(safeX, minX), maxX) : 0
        let clampedY = partSize.height < inner.height
            ? min(max(safeY, minY), maxY) : 0
        return [clampedX, clampedY]
    }

    var body: some View {
        Group {
            // 公式チップと同じ、選択中だけ反転する
            // セグメント。.borderedだと各ボタンに
            // 青い枠が付き、入れ物と二重になって見える
            HStack(spacing: 2) {
                ForEach([("small", L("小")),
                         ("medium", L("中")),
                         ("large", L("大"))],
                        id: \.0) { key, label in
                    let isSelected = sizeKey == key
                    Button {
                        withAnimation(
                            .easeInOut(duration: 0.18)) {
                            sizeKey = key
                        }
                    } label: {
                        Text(verbatim: label)
                            .font(.subheadline.weight(
                                isSelected
                                    ? .semibold : .medium))
                            .foregroundStyle(isSelected
                                ? YTColor.background
                                : YTColor.secondaryText)
                            .frame(maxWidth: .infinity)
                            .frame(height: 32)
                            .background(
                                isSelected
                                    ? YTColor.primaryText
                                    : Color.clear,
                                in: RoundedRectangle(
                                    cornerRadius: 8,
                                    style: .continuous))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(
                        isSelected ? .isSelected : [])
                }
            }
            .padding(3)
            .background(
                YTColor.background,
                in: RoundedRectangle(
                    cornerRadius: 11, style: .continuous))
            GeometryReader { outer in
              GeometryReader { geo in
                ZStack {
                    previewBackground(size: geo.size)
                    ForEach(MusicWidgetPart.allCases
                                .filter { isVisible($0) },
                            id: \.rawValue) { part in
                        previewPart(part, size: geo.size)
                    }
                }
                .foregroundStyle(.white)
                .clipShape(RoundedRectangle(
                    cornerRadius: 16, style: .continuous))
              }
              .frame(width: outer.size.width * widthFraction,
                     height: outer.size.height)
              .frame(maxWidth: .infinity,
                     maxHeight: .infinity)
            }
            .aspectRatio(aspect / widthFraction,
                         contentMode: .fit)
            HStack(spacing: 8) {
                Text(verbatim: L(
                    "部品をドラッグして移動"))
                    .font(.caption)
                    .foregroundStyle(YTColor.secondaryText)
                Spacer()
                Button {
                    var updated = config
                    for part in MusicWidgetPart.allCases {
                        updated.placements.removeValue(
                            forKey: "\(sizeKey).\(part.rawValue)")
                    }
                    // 旧形式の一括配置も消さないと
                    // 既定配置へ戻らない
                    updated.placements.removeValue(
                        forKey: "\(sizeKey).controls")
                    for part in MusicWidgetPart.allCases {
                        updated.offsets.removeValue(
                            forKey: "\(sizeKey).\(part.rawValue)")
                    }
                    config = updated
                } label: {
                    Label(L("配置を戻す"),
                          systemImage:
                            "arrow.counterclockwise")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(YTColor.primaryText)
                        .padding(.horizontal, 10)
                        .frame(height: 28)
                        .background(
                            YTColor.background,
                            in: Capsule())
                }
                .buttonStyle(.plain)
            }
            offsetControls
        }
        .padding(.vertical, 4)
        .task {
            // 再生中のアートワークがあれば実物で出す
            previewState = MusicWidgetStore.load()
            guard let name = previewState?.artworkFileName,
                  let container =
                    MusicWidgetStore.containerURL,
                  let data = try? Data(
                    contentsOf: container
                        .appendingPathComponent(name))
            else { return }
            previewArtwork = UIImage(data: data)
        }
        .onDisappear {
            // 長押しリピートが画面外で動き続けないよう止める
            repeatTask?.cancel()
            repeatTask = nil
            repeatOwner = nil
        }
    }

    /// 選択中部品の微調整。行の面より一段沈めた
    /// カードにまとめ、矢印は十字キー、中央は
    /// リセット、右に x / y の入力欄を積む
    private var offsetControls: some View {
        // 表示は既定配置からのずれ。既定のずれ自体は
        // 見せない（0が既定の位置）
        let base = config.baseOffset(
            part: selected, sizeKey: sizeKey)
        let absolute = config.offset(
            part: selected, sizeKey: sizeKey)
        let offset = (x: absolute.x - base.x,
                      y: absolute.y - base.y)
        let isReset = config.offsets[
            "\(sizeKey).\(selected.rawValue)"] == nil
        return VStack(spacing: 10) {
            HStack(spacing: 8) {
                Text(verbatim: partName(selected))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(YTColor.primaryText)
                Spacer()
                Text(verbatim:
                    "x \(Int(offset.x.rounded()))"
                    + " · y \(Int(offset.y.rounded()))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(YTColor.secondaryText)
            }
            HStack(spacing: 12) {
                VStack(spacing: 4) {
                    HStack(spacing: 4) {
                        Color.clear
                            .frame(width: 38, height: 38)
                        arrowButton("chevron.up") {
                            adjust(dx: 0, dy: -1)
                        }
                        Color.clear
                            .frame(width: 38, height: 38)
                    }
                    HStack(spacing: 4) {
                        arrowButton("chevron.left") {
                            adjust(dx: -1, dy: 0)
                        }
                        Button {
                            var updated = config
                            updated.offsets.removeValue(
                                forKey: "\(sizeKey).\(selected.rawValue)")
                            config = updated
                        } label: {
                            Image(systemName:
                                "arrow.counterclockwise")
                                .font(.system(
                                    size: 13,
                                    weight: .semibold))
                                .foregroundStyle(
                                    YTColor.primaryText)
                                .frame(
                                    width: 38, height: 38)
                                .background(
                                    YTColor.surface,
                                    in: RoundedRectangle(
                                        cornerRadius: 10,
                                        style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .disabled(isReset)
                        .opacity(isReset ? 0.35 : 1)
                        .accessibilityLabel(L("戻す"))
                        arrowButton("chevron.right") {
                            adjust(dx: 1, dy: 0)
                        }
                    }
                    HStack(spacing: 4) {
                        Color.clear
                            .frame(width: 38, height: 38)
                        arrowButton("chevron.down") {
                            adjust(dx: 0, dy: 1)
                        }
                        Color.clear
                            .frame(width: 38, height: 38)
                    }
                }
                VStack(spacing: 8) {
                    offsetField("x", isX: true)
                    offsetField("y", isX: false)
                }
            }
        }
        .padding(12)
        .background(
            YTColor.background,
            in: RoundedRectangle(
                cornerRadius: 14, style: .continuous))
    }

    private func offsetField(
        _ label: String, isX: Bool
    ) -> some View {
        HStack(spacing: 4) {
            Text(verbatim: label)
                .font(.caption.weight(.semibold))
                .foregroundStyle(YTColor.secondaryText)
            TextField("0", value: offsetBinding(isX: isX),
                      format: .number)
                .keyboardType(.numbersAndPunctuation)
                .submitLabel(.done)
                .onSubmit { ytDismissKeyboard() }
                .multilineTextAlignment(.trailing)
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(YTColor.primaryText)
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity)
        // 十字キー（38×3＋間隔4×2）の高さに
        // 2欄で合わせる
        .frame(height: 57)
        .background(
            YTColor.surface,
            in: RoundedRectangle(
                cornerRadius: 10, style: .continuous))
    }

    private func partName(_ part: MusicWidgetPart) -> String {
        switch part {
        case .artwork: return L("アートワーク")
        case .title: return L("曲名")
        case .artist: return L("アーティスト")
        case .previous: return L("前の曲")
        case .playPause: return L("再生")
        case .next: return L("次の曲")
        case .progress: return L("進捗バー")
        }
    }

    private func offsetBinding(isX: Bool) -> Binding<Double> {
        Binding(
            get: {
                // 既定配置からのずれとして見せる
                let base = config.baseOffset(
                    part: selected, sizeKey: sizeKey)
                let off = config.offset(
                    part: selected, sizeKey: sizeKey)
                return isX ? off.x - base.x : off.y - base.y
            },
            set: { value in
                guard value.isFinite else { return }
                var updated = config
                let base = updated.baseOffset(
                    part: selected, sizeKey: sizeKey)
                let off = updated.offset(
                    part: selected, sizeKey: sizeKey)
                // 画面外へ飛ばせないよう範囲内へ寄せる
                updated.offsets[
                    "\(sizeKey).\(selected.rawValue)"] =
                    clampedOffset(
                        part: selected,
                        x: isX ? value + base.x : off.x,
                        y: isX ? off.y : value + base.y)
                config = updated
            })
    }

    private func adjust(dx: Double, dy: Double) {
        var updated = config
        let off = updated.offset(part: selected, sizeKey: sizeKey)
        // 既に保存されている小数のずれも、
        // 十字キーを押した時点で整数に寄せる
        updated.offsets["\(sizeKey).\(selected.rawValue)"] =
            clampedOffset(
                part: selected,
                x: (off.x + dx).rounded(),
                y: (off.y + dy).rounded())
        config = updated
    }

    private func arrowButton(
        _ icon: String, action: @escaping () -> Void
    ) -> some View {
        // 十字キーの1マス。長押しリピートは
        // 下のドラッグ監視だけで行う（長押し
        // ジェスチャと重ねると二重に進む）
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(YTColor.primaryText)
                .frame(width: 38, height: 38)
                .background(
                    YTColor.surface,
                    in: RoundedRectangle(
                        cornerRadius: 10,
                        style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .simultaneousGesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    guard repeatTask == nil else { return }
                    repeatOwner = icon
                    repeatTask = Task { @MainActor in
                        try? await Task.sleep(
                            nanoseconds: 400_000_000)
                        while !Task.isCancelled {
                            action()
                            try? await Task.sleep(
                                nanoseconds: 100_000_000)
                        }
                    }
                }
                .onEnded { _ in
                    guard repeatOwner == icon else { return }
                    repeatTask?.cancel()
                    repeatTask = nil
                    repeatOwner = nil
                })
    }

    @ViewBuilder
    private func previewBackground(
        size: CGSize) -> some View {
        if config.blurredBackground(sizeKey: sizeKey),
           let previewArtwork {
            Image(uiImage: previewArtwork)
                .resizable()
                .scaledToFill()
                .frame(width: size.width,
                       height: size.height)
                .overlay(Color.black.opacity(
                    config.backgroundDimOpacity(
                        sizeKey: sizeKey)))
                .clipped()
        } else {
            LinearGradient(
                colors: [Color(red: 0.98, green: 0.18,
                               blue: 0.34),
                         Color(red: 0.49, green: 0.23,
                               blue: 1.0)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing)
        }
    }

    private var previewProgress: some View {
        let duration = previewState?.duration ?? 0
        let total = duration > 0 ? duration : 240
        let elapsed = previewState?.hasTrack == true
            ? min(previewState?.estimatedElapsed(
                at: Date()) ?? 60, total)
            : 60
        return VStack(spacing: 2) {
            ProgressView(value: elapsed, total: total)
                .progressViewStyle(.linear)
                .tint(.white)
            // 小は実物と同じくバーだけ
            if sizeKey != "small" {
                HStack {
                    Text(verbatim: timeText(elapsed))
                    Spacer()
                    Text(verbatim: timeText(total))
                }
                .font(.system(size: 11))
                .opacity(0.75)
            }
        }
    }

    private func timeText(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        return "\(total / 60):"
            + String(format: "%02d", total % 60)
    }

    /// 実物と同じ部品を、ドラッグできる形で出す。
    /// 非表示の部品は薄く＋破線枠で、配置だけ
    /// 先に変えられるようにする
    private func previewPart(_ part: MusicWidgetPart,
                             size: CGSize) -> some View {
        let center = anchor(part: part, size: innerSize(size))
        let isDragging = dragging == part
        let visible = isVisible(part)
        return partContent(part, size: innerSize(size))
            .opacity(visible ? 1 : 0.35)
            .overlay {
                if selected == part {
                    RoundedRectangle(
                        cornerRadius: 8, style: .continuous)
                        .stroke(Color.yellow, lineWidth: 2)
                } else if !visible || isDragging {
                    RoundedRectangle(
                        cornerRadius: 8, style: .continuous)
                        .stroke(
                            isDragging
                                ? Color.blue
                                : Color.white.opacity(0.7),
                            style: StrokeStyle(
                                lineWidth: 1.5,
                                dash: isDragging
                                    ? [] : [4, 3]))
                }
            }
            .scaleEffect(isDragging ? 1.05 : 1)
            .shadow(color: .black.opacity(
                        isDragging ? 0.4 : 0),
                    radius: 6)
            .contentShape(Rectangle())
            .onTapGesture { selected = part }
            .position(
                x: center.x + margin(size) + (isDragging
                    ? dragTranslation.width : 0),
                y: center.y + margin(size) + (isDragging
                    ? dragTranslation.height : 0))
            .zIndex(isDragging ? 1 : 0)
            // Formのスクロールよりドラッグを優先する
            .highPriorityGesture(
                DragGesture(minimumDistance: 3)
                    .onChanged { value in
                        dragging = part
                        dragTranslation = value.translation
                    }
                    .onEnded { value in
                        selected = part
                        var updated = config
                        let off = updated.offset(
                            part: part, sizeKey: sizeKey)
                        // ドラッグ量は連続値なので、そのまま
                        // 足すと小数だらけになる。十字キーと
                        // 同じ1pt刻みに丸めて保存する
                        updated.offsets[
                            "\(sizeKey).\(part.rawValue)"] =
                            clampedOffset(
                                part: part,
                                x: (off.x
                                    + value.translation.width
                                    / (size.width
                                       / actualSize.width))
                                    .rounded(),
                                y: (off.y
                                    + value.translation.height
                                    / (size.width
                                       / actualSize.width))
                                    .rounded())
                        config = updated
                        dragging = nil
                        dragTranslation = .zero
                    })
    }

    @ViewBuilder
    private func partContent(_ part: MusicWidgetPart,
                             size: CGSize) -> some View {
        let width = size.width
        let k = scale(size)
        switch part {
        case .artwork:
            if let previewArtwork {
                Image(uiImage: previewArtwork)
                    .resizable()
                    .scaledToFill()
                    .frame(width: artworkSize * k,
                           height: artworkSize * k)
                    .clipShape(RoundedRectangle(
                        cornerRadius: artworkCorner * k,
                        style: .continuous))
            } else {
                RoundedRectangle(
                    cornerRadius: artworkCorner * k,
                    style: .continuous)
                    .fill(Color.white.opacity(0.22))
                    .frame(width: artworkSize * k,
                           height: artworkSize * k)
                    .overlay {
                        Image(systemName: "music.note")
                            .font(.system(
                                size: artworkSize * 0.4 * k))
                    }
            }
        case .title:
            Text(verbatim: previewState?.hasTrack == true
                 ? previewState?.title ?? ""
                 : L("曲名"))
                .font(.system(size: titleSize * k,
                              weight: .bold))
                .lineLimit(2)
                .frame(width: textWidth(width: width),
                       alignment: .leading)
        case .artist:
            Text(verbatim: previewState?.hasTrack == true
                 ? previewState?.artist ?? ""
                 : L("アーティスト"))
                .font(.system(size: artistSize * k))
                .opacity(0.75)
                .lineLimit(1)
                .frame(width: textWidth(width: width),
                       alignment: .leading)
        case .previous:
            controlIcon("backward.fill",
                        size: controlSize * 0.8 * k)
        case .playPause:
            controlIcon(
                previewState?.isPlaying == true
                    ? "pause.fill" : "play.fill",
                size: controlSize * k)
        case .next:
            controlIcon("forward.fill",
                        size: controlSize * 0.8 * k)
        case .progress:
            previewProgress
                .frame(width: progressWidth(width: width),
                       height: (sizeKey == "small"
                           ? 12 : 24) * k)
        }
    }

    private func controlIcon(_ name: String,
                             size: CGFloat) -> some View {
        Image(systemName: name)
            .font(.system(size: size))
            // 見た目は実物通り、掴める範囲だけ広げる
            .frame(width: max(size, 36),
                   height: max(size, 36))
    }
}

// MARK: - 設定シート（カテゴリ分け、公式設定画面寄せのコンパクトな行）

struct SettingsSheetView: View {
    var onChange: () -> Void

    private var appVersion: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(build))"
    }
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var offlineMode = Settings.offlineModeEnabled
    @State private var widgetConfig1 =
        MusicWidgetStore.loadConfig(slot: 1)
    @State private var widgetConfig2 =
        MusicWidgetStore.loadConfig(slot: 2)
    // 表示チェック・背景・配置はサイズ別。編集中の
    // サイズをチェック欄とプレビューで共有する
    @State private var widgetSizeKey1 = "medium"
    @State private var widgetSizeKey2 = "medium"
    @State private var oauthLoggedIn = OAuth.isLoggedIn
    @State private var cookieLoggedIn = CookieAuth.isLoggedIn
    @State private var showCookieLogin = false
    @State private var accountInfo: AccountInfo?
    @State private var deviceCode: OAuth.DeviceCode?
    @State private var loginError: String?
    @State private var loginTask: Task<Void, Never>?
    // デバイスコードログインの世代。キャンセル後に
    // 新しく始めたTaskを、旧Taskの後始末で消さない
    @State private var loginGeneration = 0
    // アカウント再取得の世代（古い取得結果で
    // 新しいアカウント表示を上書きしない）
    @State private var accountGeneration = 0

    // 再生
    @State private var defaultQuality = Settings.defaultQualityHeight
    @State private var startupQualityCap = Settings.startupQualityCap
    @State private var musicAudioQuality = Settings.musicAudioQualityKbps
    @State private var defaultRate = Settings.defaultRate
    @State private var autoplayNext = Settings.autoplayNext
    @State private var backgroundPlayback = Settings.backgroundPlayback
    @State private var autoPiP = Settings.autoPiP
    @State private var mixWithOthers = Settings.mixWithOthers
    @State private var captionsDefault = Settings.captionsDefault
    @State private var danmakuDefault = Settings.danmakuEnabled
    @State private var danmakuFontSize = Settings.danmakuFontSize
    @State private var danmakuDuration = Settings.danmakuDuration
    @State private var danmakuOpacity = Settings.danmakuOpacity
    /// 弾幕スライダーをドラッグ中か。読み上げ等の
    /// 調整操作はonEditingChangedを通らないため、
    /// ドラッグ中でない値変化はその場で保存する
    @State private var danmakuSliderEditing = false
    @State private var danmakuFPS = Settings.danmakuFPS
    @State private var danmakuLaneCount = Settings.danmakuLaneCount
    // ライブチャットメニューと同じ保存キー
    @AppStorage(Settings.imagelessEmojiKey)
    private var imagelessEmojiOn = true
    // 表示
    @AppStorage(Settings.themeModeKey) private var themeMode = "dark"
    @AppStorage(Settings.liquidGlassKey) private var liquidGlass = true
    @AppStorage(Settings.leftHandedKey)
    private var leftHanded = false
    @AppStorage(Settings.skipDurationKey) private var skipDuration = 0.45
    @AppStorage(Settings.tapDelayKey) private var tapDelay = false
    @AppStorage(Settings.miniTransitionAnimationKey)
    private var miniTransitionAnimation = true
    @AppStorage(Settings.skipDelayKey) private var skipDelay = 0.65
    @AppStorage(Settings.skipSpacingKey) private var skipSpacing = 9.0
    @AppStorage(Settings.skipMoveDelayKey) private var skipMoveDelay = 0.0
    @AppStorage(Settings.skipMoveSpeedKey) private var skipMoveSpeed = 1.0
    @AppStorage(Settings.skipInnerFadeDurationKey) private var skipInnerFadeDuration = 0.35
    @AppStorage(Settings.skipEdgeFadeStartKey) private var skipEdgeFadeStart = 0.0
    @AppStorage(Settings.skipEdgeFadeDurationKey) private var skipEdgeFadeDuration = 0.08
    @AppStorage(Settings.liquidGlassTransparencyKey)
    private var liquidGlassTransparency = "standard"

    /// デザイン選択肢はLiquid Glass／既存の2つ。
    /// Liquid Glass時はタブバーだけ公式風の自前浮遊
    /// カプセルになり、他は通常のLiquid Glass
    private var designSelection: Binding<String> {
        Binding(
            get: { liquidGlass ? "liquid" : "classic" },
            set: { liquidGlass = $0 != "classic" })
    }
    @AppStorage(Settings.logoTextKey) private var logoText = ""
    @AppStorage(Settings.feedDensityKey) private var feedDensity = "standard"
    @AppStorage(Settings.startScreenKey) private var startScreen = "ytlite"
    @AppStorage(Settings.initialMusicTabIsLibraryKey)
    private var initialMusicTabIsLibrary = false
    @AppStorage(Settings.modeSwitchAnimationKey)
    private var modeSwitchAnimation = "none"
    @AppStorage(Settings.musicArtworkQualityKey)
    private var musicArtworkQuality = 720
    @AppStorage(Settings.musicArtworkMatchAspectKey)
    private var musicArtworkMatchAspect = false
    @AppStorage(Settings.musicAmbientBackgroundKey)
    private var musicAmbientBackground = true
    @AppStorage(Settings.musicArtworkAnimationKey)
    private var musicArtworkAnimation = true
    @AppStorage(Settings.artworkTransitionKey)
    private var artworkTransition = "shuffle"
    @AppStorage(Settings.musicPlaylistIconFollowTrackKey)
    private var playlistIconFollowTrack = false
    @AppStorage(Settings.musicCrossfadeKey)
    private var musicCrossfade = false
    @AppStorage(Settings.musicGaplessKey)
    private var musicGapless = false
    @AppStorage(Settings.musicCommentsKey)
    private var musicComments = true
    @AppStorage(Settings.musicAudioInfoKey)
    private var musicAudioInfo = true
    @AppStorage(Settings.musicVolumeBarKey)
    private var musicVolumeBar = false
    @AppStorage(Settings.musicRelativeSeekKey)
    private var musicRelativeSeek = false
    @AppStorage(Settings.musicFineVolumeKey)
    private var musicFineVolume = false
    @AppStorage(Settings.musicAppVolumeKey)
    private var musicAppVolume = false
    @AppStorage(Settings.musicLoudnessKey)
    private var musicLoudness = true
    @AppStorage(Settings.musicEqualizerKey)
    private var musicEqualizerEnabled = false
    @AppStorage(Settings.musicEqualizerPresetKey)
    private var musicEqualizerPreset = "フラット"
    @AppStorage(Settings.appLanguageKey)
    // YTLiteApp側のデフォルト（"ja"）と揃える。
    // 端末依存にすると未保存時に表示と実言語がずれる
    private var appLanguage = "ja"
    @AppStorage(Settings.commentTranslationLanguageKey)
    private var commentTranslationLanguage =
        Settings.defaultCommentTranslationLanguage
    @AppStorage(Settings.commentPretranslateKey)
    private var commentPretranslate = true
    @State private var dataSaver = Settings.dataSaverEnabled
    // アプリアイコン（実状態はシステム側が持つ）
    @State private var appIcon: String = {
        switch UIApplication.shared.alternateIconName {
        case "AppIconPulse": return "pulse"
        default: return "default"
        }
    }()
    @State private var appIconError: String?
    // ショート
    @State private var shortsAutoScroll = Settings.shortsAutoScroll
    @State private var prefetchSuppression = Settings.prefetchSuppressionEnabled
    // DeArrow・SponsorBlock
    @State private var dearrowThumbnail = Settings.dearrowThumbnailEnabled
    @State private var dearrowTitle = Settings.dearrowTitleEnabled
    @State private var sponsorBlock = Settings.sponsorBlockEnabled
    @State private var sbSponsor = Settings.sponsorCategoryEnabled("sponsor")
    @State private var sbSelfPromo = Settings.sponsorCategoryEnabled("selfpromo")
    @State private var sbInteraction = Settings.sponsorCategoryEnabled("interaction")
    @State private var sbIntroOutro = Settings.sponsorCategoryEnabled("introOutro")
    @State private var returnDislike = Settings.returnDislikeEnabled
    // bot対策
    @State private var rateLimit = Settings.rateLimitEnabled
    @State private var cooldown = Settings.cooldownEnabled
    // ダウンロード
    @State private var downloadQuality = Settings.downloadQuality
    @AppStorage(Settings.musicCacheEnabledKey)
    private var musicCacheEnabled = true
    // 履歴
    @State private var localHistory = Settings.localHistoryEnabled
    @State private var serverHistory = Settings.serverHistoryEnabled
    @State private var confirmClearHistory = false
    @AppStorage(Settings.metalHUDEnabledKey)
    private var metalHUD = false
    @AppStorage(Settings.requestHistoryEnabledKey)
    private var requestHistory = false
    @AppStorage(Settings.trafficHUDEnabledKey)
    private var trafficHUD = false
    @AppStorage(Settings.requestTickerEnabledKey)
    private var requestTicker = false
    // 公式風タブバー実験設定（設定→その他→実験）
    @AppStorage(Settings.officialTabDarkTintKey)
    private var officialTabDarkTint = YTExperimentDefaults.officialTabDarkTint
    @AppStorage(Settings.officialTabDarkGlossTopKey)
    private var officialTabDarkGlossTop =
        YTExperimentDefaults.officialTabDarkGlossTop
    @AppStorage(Settings.officialTabDarkGlossMiddleKey)
    private var officialTabDarkGlossMiddle =
        YTExperimentDefaults.officialTabDarkGlossMiddle
    @AppStorage(Settings.officialTabDarkGlossBottomKey)
    private var officialTabDarkGlossBottom =
        YTExperimentDefaults.officialTabDarkGlossBottom
    @AppStorage(Settings.officialTabDarkRimTopKey)
    private var officialTabDarkRimTop =
        YTExperimentDefaults.officialTabDarkRimTop
    @AppStorage(Settings.officialTabDarkRimMiddleKey)
    private var officialTabDarkRimMiddle =
        YTExperimentDefaults.officialTabDarkRimMiddle
    @AppStorage(Settings.officialTabDarkRimBottomKey)
    private var officialTabDarkRimBottom =
        YTExperimentDefaults.officialTabDarkRimBottom
    @AppStorage(Settings.officialTabDarkPillKey)
    private var officialTabDarkPill = YTExperimentDefaults.officialTabDarkPill
    @AppStorage(Settings.officialTabDarkPillRimKey)
    private var officialTabDarkPillRim =
        YTExperimentDefaults.officialTabDarkPillRim
    @AppStorage(Settings.officialTabDarkShadowKey)
    private var officialTabDarkShadow =
        YTExperimentDefaults.officialTabDarkShadow
    @AppStorage(Settings.officialTabLightTintKey)
    private var officialTabLightTint = YTExperimentDefaults.officialTabLightTint
    @AppStorage(Settings.officialTabLightGlossTopKey)
    private var officialTabLightGlossTop =
        YTExperimentDefaults.officialTabLightGlossTop
    @AppStorage(Settings.officialTabLightGlossMiddleKey)
    private var officialTabLightGlossMiddle =
        YTExperimentDefaults.officialTabLightGlossMiddle
    @AppStorage(Settings.officialTabLightGlossBottomKey)
    private var officialTabLightGlossBottom =
        YTExperimentDefaults.officialTabLightGlossBottom
    @AppStorage(Settings.officialTabLightRimTopKey)
    private var officialTabLightRimTop =
        YTExperimentDefaults.officialTabLightRimTop
    @AppStorage(Settings.officialTabLightRimMiddleKey)
    private var officialTabLightRimMiddle =
        YTExperimentDefaults.officialTabLightRimMiddle
    @AppStorage(Settings.officialTabLightRimBottomKey)
    private var officialTabLightRimBottom =
        YTExperimentDefaults.officialTabLightRimBottom
    @AppStorage(Settings.officialTabLightPillKey)
    private var officialTabLightPill = YTExperimentDefaults.officialTabLightPill
    @AppStorage(Settings.officialTabLightPillRimKey)
    private var officialTabLightPillRim =
        YTExperimentDefaults.officialTabLightPillRim
    @AppStorage(Settings.officialTabLightShadowKey)
    private var officialTabLightShadow =
        YTExperimentDefaults.officialTabLightShadow
    @AppStorage(Settings.officialTabSaturationKey)
    private var officialTabSaturation =
        YTExperimentDefaults.officialTabSaturation
    @AppStorage(Settings.officialTabRimWidthKey)
    private var officialTabRimWidth = YTExperimentDefaults.officialTabRimWidth
    @AppStorage(Settings.officialTabPillRimWidthKey)
    private var officialTabPillRimWidth =
        YTExperimentDefaults.officialTabPillRimWidth
    @AppStorage(Settings.officialTabInactiveIconOpacityKey)
    private var officialTabInactiveIconOpacity =
        YTExperimentDefaults.officialTabInactiveIconOpacity
    // マイページグラデーション実験設定（設定→その他→実験）
    @AppStorage(Settings.myPageGradientDarkCenterKey)
    private var myPageGradientDarkCenter =
        YTExperimentDefaults.myPageGradientDarkCenter
    @AppStorage(Settings.myPageGradientDarkMiddleKey)
    private var myPageGradientDarkMiddle =
        YTExperimentDefaults.myPageGradientDarkMiddle
    @AppStorage(Settings.myPageGradientDarkOuterKey)
    private var myPageGradientDarkOuter =
        YTExperimentDefaults.myPageGradientDarkOuter
    @AppStorage(Settings.myPageGradientLightCenterKey)
    private var myPageGradientLightCenter =
        YTExperimentDefaults.myPageGradientLightCenter
    @AppStorage(Settings.myPageGradientLightMiddleKey)
    private var myPageGradientLightMiddle =
        YTExperimentDefaults.myPageGradientLightMiddle
    @AppStorage(Settings.myPageGradientLightOuterKey)
    private var myPageGradientLightOuter =
        YTExperimentDefaults.myPageGradientLightOuter
    @AppStorage(Settings.myPageGradientMiddleLocationKey)
    private var myPageGradientMiddleLocation =
        YTExperimentDefaults.myPageGradientMiddleLocation
    @AppStorage(Settings.myPageGradientOuterLocationKey)
    private var myPageGradientOuterLocation =
        YTExperimentDefaults.myPageGradientOuterLocation
    @AppStorage(Settings.myPageGradientRadiusKey)
    private var myPageGradientRadius = YTExperimentDefaults.myPageGradientRadius
    @AppStorage(Settings.myPageGradientHeightKey)
    private var myPageGradientHeight = YTExperimentDefaults.myPageGradientHeight
    @AppStorage(Settings.myPageGradientTopOverflowKey)
    private var myPageGradientTopOverflow =
        YTExperimentDefaults.myPageGradientTopOverflow
    @AppStorage(Settings.myPageGradientCenterXKey)
    private var myPageGradientCenterX =
        YTExperimentDefaults.myPageGradientCenterX
    @AppStorage(Settings.myPageGradientCenterYKey)
    private var myPageGradientCenterY =
        YTExperimentDefaults.myPageGradientCenterY
    @AppStorage(Settings.myPageGradientSaturationKey)
    private var myPageGradientSaturation =
        YTExperimentDefaults.myPageGradientSaturation
    @State private var storageSizeText = ""
    // 完了メッセージはページごとに分ける（ショートの
    // 結果がその他ページ等に残って見えないように）
    @State private var shortsDoneMessage: String?
    @State private var otherDoneMessage: String?
    @State private var settingsInfo: SettingsInfo?
    @State private var playlistDebug = Settings.playlistDebug
    @State private var playlistDebugLoading = false
    // 診断／通信で共有すると提示が競合するため分ける
    @State private var diagExportURL: URL? = nil
    @State private var diagExportError: String?
    @State private var historyExportURL: URL? = nil
    @State private var historyExportError: String?
    // リンクから追加したプレイリスト（設定→その他）
    @State private var linkedPlaylists = LinkedPlaylists.all()
    @State private var linkedPlaylistInput = ""
    @State private var linkedPlaylistError: String?
    @State private var linkedPlaylistAdding = false
    @State private var linkedPlaylistCopyingID: String?
    @State private var linkedPlaylistMessage: String?
    @State private var experimentCopied = false
    @State private var skipPreviewTrigger = 0
    // その他（更新確認）
    @State private var updateChecking = false
    @State private var updateMessage: String?
    @State private var updateAvailable = false

    private let qualityOptions = [0, 144, 240, 360, 480, 720, 1080, 1440, 2160]
    private let rateOptions: [Double] = [0.25, 0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0]

    var body: some View {
        NavigationStack {
            Form {
                // オフラインモードはYTLite／Music共通のため、
                // カテゴリとは分けて設定トップの一番上に置く
                Section {
                    Toggle(isOn: $offlineMode) {
                        HStack(spacing: 2) {
                            Text(verbatim: L("オフラインモード"))
                            SettingsInfoButton {
                            settingsInfo = SettingsInfo(
                                title: L("オフラインモード"),
                                message: L("ONの間はYTLiteとMusicの通信を止め、キャッシュ済みの内容だけで表示・再生します。"))
                            }
                        }
                    }
                        .onChange(of: offlineMode) { _, value in
                            Settings.offlineModeEnabled = value
                        }
                }
                Section {
                    NavigationLink(L("アカウント")) { SettingsAccountPage(sheet: self) }
                    NavigationLink(L("再生")) { SettingsPlaybackPage(sheet: self) }
                    NavigationLink(L("表示")) { SettingsDisplayPage(sheet: self) }
                    NavigationLink(L("音楽")) { SettingsMusicPage(sheet: self) }
                    NavigationLink(L("その他")) { SettingsOtherPage(sheet: self) }
                }
                Section {
                    storageLink
                    NavigationLink(L("診断")) { SettingsDiagnosticsPage(sheet: self) }
                }
            }
            .frame(maxWidth: 393)
            .frame(maxWidth: .infinity)
            .scrollContentBackground(.hidden)
            .listRowBackground(YTColor.surface)
            .ytSheetInnerBackground()
            .tint(YTColor.blue)
            .navigationTitle(LK("設定"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(YTColor.background, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(L("完了")) { dismiss() }
                        .foregroundColor(YTColor.primaryText)
                }
                .ytToolbarGlass(liquidGlass)
            }
        }
        .onDisappear {
            // シートを閉じたらポーリングを止める
            cancelDeviceLogin()
        }
        .sheet(item: $settingsInfo) { info in
            // 横画面のmediumでは長文が切れるためスクロール
            // 可能にし、largeへも広げられるようにする
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text(info.title)
                            .font(.headline)
                            .foregroundColor(YTColor.primaryText)
                        Spacer()
                        Button(L("閉じる")) { settingsInfo = nil }
                            .font(.subheadline.weight(.semibold))
                    }
                    Text(info.message)
                        .font(.subheadline)
                        .foregroundColor(YTColor.secondaryText)
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .ytSheetContentWidth()
            .presentationDetents([.medium, .large])
            .ytSheetBackground()
        }
    }

    private func infoHeader(_ title: String,
                            _ message: String) -> some View {
        HStack(spacing: 2) {
            Text(verbatim: title)
            SettingsInfoButton {
                settingsInfo = SettingsInfo(title: title,
                                            message: message)
            }
        }
    }

    // MARK: カテゴリ別ページ

    fileprivate var playbackPage: some View {
        Form {
            playbackSection
            shortsSection
            danmakuSection
            botSection
        }
        .animation(.easeInOut(duration: 0.2), value: danmakuDefault)
        .animation(.easeInOut(duration: 0.2), value: backgroundPlayback)
        .frame(maxWidth: 393)
        .frame(maxWidth: .infinity)
        .scrollContentBackground(.hidden)
        .listRowBackground(YTColor.surface)
        .ytSheetInnerBackground()
        .tint(YTColor.blue)
        .navigationTitle(LK("再生"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(YTColor.background, for: .navigationBar)
        .onDisappear {
            // 弾幕スライダーのドラッグ中に離脱しても
            // 下書きを保存する
            if danmakuSliderEditing {
                Settings.danmakuFontSize = danmakuFontSize
                Settings.danmakuDuration = danmakuDuration
                Settings.danmakuOpacity = danmakuOpacity
                danmakuSliderEditing = false
            }
        }
    }

    fileprivate var displayPage: some View {
        Form {
            displaySection
            dearrowSponsorSection
        }
        .animation(.easeInOut(duration: 0.2), value: sponsorBlock)
        .animation(.easeInOut(duration: 0.2), value: liquidGlass)
        .frame(maxWidth: 393)
        .frame(maxWidth: .infinity)
        .scrollContentBackground(.hidden)
        .listRowBackground(YTColor.surface)
        .ytSheetInnerBackground()
        .tint(YTColor.blue)
        .navigationTitle(LK("表示"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(YTColor.background, for: .navigationBar)
        .scrollDismissesKeyboard(.interactively)
        .toolbar { KeyboardDoneToolbar() }
    }


    fileprivate var musicPage: some View {
        Form {
            musicSection
            volumeSection
            Section {
                NavigationLink(L("リンクから追加したプレイリスト")) {
                    SettingsLinkedPlaylistsPage(sheet: self)
                }
            }
            lyricsSection
            musicArtworkSection
        }
        .frame(maxWidth: 393)
        .frame(maxWidth: .infinity)
        .scrollContentBackground(.hidden)
        .listRowBackground(YTColor.surface)
        .ytSheetInnerBackground()
        .tint(YTColor.blue)
        .navigationTitle(LK("音楽"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(YTColor.background, for: .navigationBar)
    }


    fileprivate var widgetPage: some View {
        Form {
            widgetSection(slot: 1, config: $widgetConfig1,
                          sizeKey: $widgetSizeKey1)
            widgetSection(slot: 2, config: $widgetConfig2,
                          sizeKey: $widgetSizeKey2)
        }
        .frame(maxWidth: 393)
        .frame(maxWidth: .infinity)
        .scrollContentBackground(.hidden)
        .listRowBackground(YTColor.surface)
        .ytSheetInnerBackground()
        .tint(YTColor.blue)
        .navigationTitle(LK("ウィジェット"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(YTColor.background, for: .navigationBar)
        .onChange(of: widgetConfig1) { _, value in
            MusicWidgetStore.saveConfig(value, slot: 1)
            WidgetCenter.shared.reloadAllTimelines()
        }
        .onChange(of: widgetConfig2) { _, value in
            MusicWidgetStore.saveConfig(value, slot: 2)
            WidgetCenter.shared.reloadAllTimelines()
        }
        .scrollDismissesKeyboard(.interactively)
        .toolbar { KeyboardDoneToolbar() }
    }

    private func widgetSection(
        slot: Int,
        config: Binding<MusicWidgetConfig>,
        sizeKey: Binding<String>
    ) -> some View {
        Section(L("ウィジェット") + " \(slot)") {
            // 二列チェックマーク式で縦幅を抑える。
            LazyVGrid(
                columns: [GridItem(.flexible(), spacing: 18),
                          GridItem(.flexible(), spacing: 18)],
                alignment: .leading, spacing: 4
            ) {
                widgetCheck(
                    L("アートワーク"),
                    isOn: widgetPartBinding(
                        config, part: .artwork,
                        sizeKey: sizeKey.wrappedValue))
                widgetCheck(
                    L("曲名"),
                    isOn: widgetPartBinding(
                        config, part: .title,
                        sizeKey: sizeKey.wrappedValue))
                widgetCheck(
                    L("アーティスト"),
                    isOn: widgetPartBinding(
                        config, part: .artist,
                        sizeKey: sizeKey.wrappedValue))
                widgetCheck(
                    L("前の曲"),
                    isOn: widgetPartBinding(
                        config, part: .previous,
                        sizeKey: sizeKey.wrappedValue))
                widgetCheck(
                    L("再生"),
                    isOn: widgetPartBinding(
                        config, part: .playPause,
                        sizeKey: sizeKey.wrappedValue))
                widgetCheck(
                    L("次の曲"),
                    isOn: widgetPartBinding(
                        config, part: .next,
                        sizeKey: sizeKey.wrappedValue))
                widgetCheck(
                    L("進捗バー"),
                    isOn: widgetPartBinding(
                        config, part: .progress,
                        sizeKey: sizeKey.wrappedValue))
                widgetCheck(
                    L("ぼかし背景"),
                    isOn: Binding(
                        get: {
                            config.wrappedValue
                                .blurredBackground(
                                    sizeKey:
                                        sizeKey.wrappedValue)
                        },
                        set: {
                            config.wrappedValue
                                .setBlurredBackground(
                                    $0,
                                    sizeKey:
                                        sizeKey.wrappedValue)
                        }))
            }
            .padding(.vertical, 2)
            WidgetBackgroundDimRow(
                config: config,
                sizeKey: sizeKey.wrappedValue)
            WidgetLayoutEditor(config: config,
                               sizeKey: sizeKey)
        }
    }

    /// サイズ別の表示ON/OFFバインディング
    private func widgetPartBinding(
        _ config: Binding<MusicWidgetConfig>,
        part: MusicWidgetPart,
        sizeKey: String
    ) -> Binding<Bool> {
        Binding(
            get: {
                config.wrappedValue.isVisible(
                    part: part, sizeKey: sizeKey)
            },
            set: {
                config.wrappedValue.setVisible(
                    $0, part: part, sizeKey: sizeKey)
            })
    }

    private func widgetCheck(
        _ title: String,
        isOn: Binding<Bool>
    ) -> some View {
        Button {
            isOn.wrappedValue.toggle()
        } label: {
            HStack(spacing: 6) {
                Text(title)
                    .foregroundStyle(YTColor.primaryText)
                    .lineLimit(1)
                Spacer(minLength: 0)
                Image(systemName: "checkmark")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(YTColor.blue)
                    .opacity(isOn.wrappedValue ? 1 : 0.15)
            }
            .contentShape(Rectangle())
            .padding(.vertical, 5)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(
            isOn.wrappedValue ? .isSelected : [])
    }

    fileprivate var otherPage: some View {
        Form {
            Section {
                NavigationLink(L("実験")) { SettingsExperimentPage(sheet: self) }
                NavigationLink(L("ウィジェット")) { SettingsWidgetPage(sheet: self) }
            }
            downloadSection
            historySection
            otherSection
        }
        .frame(maxWidth: 393)
        .frame(maxWidth: .infinity)
        .scrollContentBackground(.hidden)
        .listRowBackground(YTColor.surface)
        .ytSheetInnerBackground()
        .tint(YTColor.blue)
        .navigationTitle(LK("その他"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(YTColor.background, for: .navigationBar)
        .confirmationDialog(LK("視聴履歴をクリアしますか？"),
                            isPresented: $confirmClearHistory,
                            titleVisibility: .visible) {
            Button(L("クリア"), role: .destructive) {
                LocalWatchHistory.clear()
                Settings.hiddenHistoryIDs = []
                otherDoneMessage = L("視聴履歴をクリアしました。")
                onChange()
            }
            Button(L("キャンセル"), role: .cancel) {}
        } message: {
            Text(verbatim: L("このアプリで記録した履歴が消えます。サーバー側の履歴は消えません。"))
        }
    }

    /// 診断。設定トップのストレージ管理の下に置く
    /// （その他の中だと階層が深く、実機確認のたびに
    /// 掘ることになるため）
    // 再描画用の版数はページ側の@StateからBindingで受ける。
    // sheet構造体をコピーして渡す形では、コピー側の@Stateを
    // 増やしてもページが再描画されないため
    fileprivate func diagnosticsPage(
        revision: Binding<Int>
    ) -> some View {
        Form {
            Section {
                NavigationLink(L("通信")) { SettingsNetworkPage(sheet: self) }
            }
            diagnosticsSection(revision: revision)
        }
        .frame(maxWidth: 393)
        .frame(maxWidth: .infinity)
        .scrollContentBackground(.hidden)
        .listRowBackground(YTColor.surface)
        .ytSheetInnerBackground()
        .tint(YTColor.blue)
        .navigationTitle(LK("診断"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(YTColor.background, for: .navigationBar)
        // 開いた時点で最新診断を読む
        .onAppear {
            revision.wrappedValue += 1
            playlistDebug = Settings.playlistDebug
        }
    }

    /// 通信。HUD・リクエスト履歴とそのプレビュー
    fileprivate func networkPage(
        revision: Binding<Int>
    ) -> some View {
        let _ = revision.wrappedValue
        // 未書き出し分も含むメモリ側の現在値を見る
        let snapshot = RequestHistory.snapshot()
        let history = snapshot.lines
        let polling = snapshot.polling
        return Form {
            Section {
                Toggle(LK("リクエスト履歴記録"),
                       isOn: $requestHistory)
                Toggle(LK("通信量HUD"), isOn: $trafficHUD)
                Toggle(LK("リアルタイム通信表示"),
                       isOn: $requestTicker)
            } header: {
                infoHeader(L("通信"), L("通信量HUDは指で移動できる。端末全体の通信量のため他アプリ分も混ざるが、加算はアプリ表示中とPiP／バックグラウンド再生中だけ。"))
            }
            Section {
                HStack {
                    Text(verbatim: Lf(
                        "履歴%@件・ポーリング%@件",
                        "\(history.count)", "\(polling)"))
                        .font(.caption)
                        .foregroundColor(.gray)
                    Spacer()
                    Button {
                        revision.wrappedValue += 1
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .accessibilityLabel(L("再読み込み"))
                    }
                }
                Button(L("履歴をコピー")) {
                    UIPasteboard.general.string =
                        RequestHistory.text()
                }
                Button(L("履歴をtxtでエクスポート")) {
                    let url = FileManager.default
                        .temporaryDirectory
                        .appendingPathComponent(
                            "ytlite-history.txt")
                    do {
                        try RequestHistory.text().write(
                            to: url, atomically: true,
                            encoding: .utf8)
                        historyExportError = nil
                        historyExportURL = url
                    } catch {
                        historyExportURL = nil
                        historyExportError =
                            L("エクスポートに失敗しました。")
                    }
                }
                .sheet(isPresented: Binding(
                    get: { historyExportURL != nil },
                    set: { if !$0 {
                        historyExportURL = nil
                    } })) {
                    if let historyExportURL {
                        ExportShareSheet(
                            url: historyExportURL) {
                            self.historyExportURL = nil
                        }
                    }
                }
                if let historyExportError {
                    Text(historyExportError)
                        .font(.caption)
                        .foregroundColor(.red)
                }
                Button(L("履歴をクリア"), role: .destructive) {
                    RequestHistory.clear()
                    revision.wrappedValue += 1
                }
            }
            Section(LK("プレビュー")) {
                if history.isEmpty {
                    Text(verbatim: L("記録なし"))
                        .font(.caption)
                        .foregroundColor(.gray)
                } else {
                    Text(verbatim: history
                        .joined(separator: "\n"))
                        .font(.system(size: 10,
                                      design: .monospaced))
                        .lineSpacing(1)
                        .foregroundColor(.gray)
                        .textSelection(.enabled)
                        .listRowInsets(EdgeInsets(
                            top: 6, leading: 12,
                            bottom: 6, trailing: 12))
                }
            }
        }
        .frame(maxWidth: 393)
        .frame(maxWidth: .infinity)
        .scrollContentBackground(.hidden)
        .listRowBackground(YTColor.surface)
        .ytSheetInnerBackground()
        .tint(YTColor.blue)
        .navigationTitle(LK("通信"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(YTColor.background,
                           for: .navigationBar)
    }

    /// リンクから追加したプレイリストの管理。
    /// 別アカウントの限定公開・共同制作者プレイリストは
    /// デバイスコードの一覧に返らないため、共有リンクの
    /// list= のIDだけを覚えて一覧へ統合する。追加時は
    /// タイトル等を取得できてから保存し、取得できない
    /// リンクは追加しない（誤ったIDを残さないため）
    fileprivate var linkedPlaylistsPage: some View {
        Form {
            Section {
                TextField(LK("共有リンクまたはプレイリストID"),
                          text: $linkedPlaylistInput,
                          axis: .vertical)
                    .lineLimit(1...3)
                    .font(.caption)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                Button {
                    addLinkedPlaylist()
                } label: {
                    HStack {
                        Text(verbatim: L("追加"))
                        if linkedPlaylistAdding {
                            ProgressView()
                        }
                    }
                }
                .disabled(linkedPlaylistAdding
                    || linkedPlaylistInput
                        .trimmingCharacters(
                            in: .whitespacesAndNewlines)
                        .isEmpty)
                // 追加せず、URLから直接自分のものにコピー
                Button {
                    copyLinkedPlaylistFromInput()
                } label: {
                    HStack {
                        Text(verbatim:
                            L("自分のものにコピー"))
                        if linkedPlaylistCopyingID == "input" {
                            ProgressView()
                        }
                    }
                }
                .disabled(linkedPlaylistCopyingID != nil
                    || !Settings.isLoggedIn
                    || linkedPlaylistInput
                        .trimmingCharacters(
                            in: .whitespacesAndNewlines)
                        .isEmpty)
                if let linkedPlaylistError {
                    Text(linkedPlaylistError)
                        .font(.caption)
                        .foregroundColor(.red)
                }
                if let linkedPlaylistMessage {
                    Text(linkedPlaylistMessage)
                        .font(.caption)
                        .foregroundColor(.gray)
                }
            } header: {
                infoHeader(L("リンクから追加したプレイリスト"),
                           L("共有リンクのlist=のIDだけを覚えます。追加したプレイリストはマイページとMusicライブラリの一覧に並びます。"))
            }
            Section {
                if linkedPlaylists.isEmpty {
                    Text(verbatim: L("追加したプレイリストはありません"))
                        .foregroundColor(.gray)
                } else {
                    ForEach(linkedPlaylists) { playlist in
                        HStack(spacing: 12) {
                            ZStack {
                                Rectangle()
                                    .fill(YTColor.placeholder)
                                // 86pt枠×3倍（マイページの
                                // プレイリスト行と同じ理由で258）
                                CachedImage(
                                    url: playlist.thumbnailURL,
                                    maxPixelSize: 258)
                            }
                            .frame(width: 86, height: 48)
                            .clipped()
                            .cornerRadius(6)
                            VStack(alignment: .leading,
                                   spacing: 2) {
                                Text(playlist.title)
                                    .lineLimit(2)
                                if let count =
                                    playlist.videoCountText {
                                    Text(count)
                                        .font(.caption2)
                                        .foregroundColor(.gray)
                                }
                            }
                            Spacer(minLength: 0)
                            if linkedPlaylistCopyingID
                                == playlist.id {
                                ProgressView()
                            }
                        }
                        .swipeActions(edge: .trailing,
                                      allowsFullSwipe: false) {
                            Button {
                                copyLinkedPlaylist(playlist)
                            } label: {
                                Label(L("自分のものにコピー"),
                                      systemImage: "doc.on.doc")
                            }
                            .tint(YTColor.blue)
                            .disabled(
                                linkedPlaylistCopyingID != nil
                                || !Settings.isLoggedIn)
                            Button(role: .destructive) {
                                LinkedPlaylists.remove(
                                    id: playlist.id)
                                linkedPlaylists =
                                    LinkedPlaylists.all()
                                onChange()
                            } label: {
                                Label(L("削除"),
                                      systemImage: "trash")
                            }
                            // 全体のtintがdestructiveの赤背景を
                            // 上書きするため赤を明示する
                            .tint(.red)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: 393)
        .frame(maxWidth: .infinity)
        .scrollContentBackground(.hidden)
        .listRowBackground(YTColor.surface)
        .ytSheetInnerBackground()
        .tint(YTColor.blue)
        .navigationTitle(LK("リンクから追加したプレイリスト"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(YTColor.background, for: .navigationBar)
        .scrollDismissesKeyboard(.interactively)
        .toolbar { KeyboardDoneToolbar() }
        .onAppear {
            linkedPlaylists = LinkedPlaylists.all()
        }
    }

    private func addLinkedPlaylist() {
        guard !linkedPlaylistAdding else { return }
        // 取得中に書き換えた入力を、完了時に消さない
        let requestedInput = linkedPlaylistInput
        guard let id = LinkedPlaylists.playlistID(
            from: linkedPlaylistInput) else {
            linkedPlaylistError =
                L("リンクからプレイリストIDを読み取れませんでした。")
            return
        }
        guard !LinkedPlaylists.contains(id) else {
            linkedPlaylistError =
                L("このプレイリストは追加済みです。")
            return
        }
        linkedPlaylistError = nil
        linkedPlaylistAdding = true
        Task { @MainActor in
            let item = await InnerTubeData()
                .playlistMetadata(id: id)
            linkedPlaylistAdding = false
            guard let item else {
                linkedPlaylistError =
                    L("プレイリストを取得できませんでした。リンクを確認してください。")
                return
            }
            guard LinkedPlaylists.add(item) else {
                linkedPlaylistError =
                    L("このプレイリストは追加済みです。")
                return
            }
            linkedPlaylists = LinkedPlaylists.all()
            if linkedPlaylistInput == requestedInput {
                linkedPlaylistInput = ""
            }
            onChange()
        }
    }

    private func copyLinkedPlaylistFromInput() {
        guard linkedPlaylistCopyingID == nil else { return }
        guard let id = LinkedPlaylists.playlistID(
            from: linkedPlaylistInput) else {
            linkedPlaylistError =
                L("リンクからプレイリストIDを読み取れませんでした。")
            return
        }
        linkedPlaylistCopyingID = "input"
        linkedPlaylistError = nil
        linkedPlaylistMessage = nil
        Task { @MainActor in
            let api = InnerTubeData()
            let title = await api.playlistMetadata(
                id: id)?.title ?? L("プレイリスト")
            let result = await api.copyPlaylist(
                id: id, title: title)
            linkedPlaylistCopyingID = nil
            if let result {
                linkedPlaylistMessage = Lf(
                    "コピーしました（%@/%@件）",
                    "\(result.added)", "\(result.total)")
                onChange()
            } else {
                linkedPlaylistError =
                    L("コピーできませんでした。ログイン状態と中身を確認してください。")
            }
        }
    }

    private func copyLinkedPlaylist(
        _ playlist: PlaylistItem) {
        guard linkedPlaylistCopyingID == nil else { return }
        linkedPlaylistCopyingID = playlist.id
        linkedPlaylistError = nil
        linkedPlaylistMessage = nil
        Task { @MainActor in
            let result = await InnerTubeData().copyPlaylist(
                id: playlist.id, title: playlist.title)
            linkedPlaylistCopyingID = nil
            if let result {
                linkedPlaylistMessage = Lf(
                    "コピーしました（%@/%@件）",
                    "\(result.added)", "\(result.total)")
                onChange()
            } else {
                linkedPlaylistError =
                    L("コピーできませんでした。ログイン状態と中身を確認してください。")
            }
        }
    }

    fileprivate var experimentPage: some View {
        Form {
            Section {
                Button {
                    UIPasteboard.general.string =
                        experimentChangedText
                    experimentCopied = true
                    Task { @MainActor in
                        try? await Task.sleep(
                            nanoseconds: 2_000_000_000)
                        experimentCopied = false
                    }
                } label: {
                    Label {
                        Text(verbatim: experimentCopied
                             ? L("コピーしました")
                             : experimentChangedCount == 0
                                ? L("変更した項目はありません")
                                : Lf("変更した項目だけコピー（%@件）",
                                     "\(experimentChangedCount)"))
                    } icon: {
                        Image(systemName: experimentCopied
                              ? "checkmark" : "doc.on.doc")
                    }
                }
                .disabled(experimentChangedCount == 0)
            } header: {
                infoHeader(L("実験"),
                           L("初期値と違う項目だけをコピーします。"))
            }
            Section {
                DisclosureGroup(L("スキップアニメーション")) {
                HStack {
                    Spacer()
                    SkipTrianglesView(direction: 1, trigger: skipPreviewTrigger)
                    Spacer()
                    Button(L("プレビュー")) { skipPreviewTrigger += 1 }
                }
                OfficialTabBarValueRow(title: L("間隔"), value: $skipSpacing, defaultValue: 9, range: 0...20, step: 0.1)
                OfficialTabBarValueRow(title: L("速度（秒）"), value: $skipDuration, defaultValue: 0.45, range: 0.1...1, step: 0.01)
                OfficialTabBarValueRow(title: L("端縮小開始"), value: $skipEdgeFadeStart, defaultValue: 0, range: 0...0.9, step: 0.01)
                OfficialTabBarValueRow(title: L("端縮小時間"), value: $skipEdgeFadeDuration, defaultValue: 0.08, range: 0.01...1, step: 0.01)
                OfficialTabBarValueRow(title: L("元内が進む遅れ"), value: $skipMoveDelay, defaultValue: 0, range: 0...0.9, step: 0.01)
                OfficialTabBarValueRow(title: L("元内が進む速さ"), value: $skipMoveSpeed, defaultValue: 1, range: 0.3...3, step: 0.05)
                OfficialTabBarValueRow(title: L("新内ズーム開始"), value: $skipDelay, defaultValue: 0.65, range: 0...0.9, step: 0.01)
                OfficialTabBarValueRow(title: L("新内ズーム時間"), value: $skipInnerFadeDuration, defaultValue: 0.35, range: 0.01...1, step: 0.01)
                }
            } header: {
                Text(verbatim: L("Music"))
            }
            if liquidGlass {
            Section {
                DisclosureGroup(L("公式風タブバー（ダーク）")) {
                OfficialTabBarValueRow(
                    title: L("黒tint濃さ"),
                    value: $officialTabDarkTint,
                    defaultValue: YTExperimentDefaults.officialTabDarkTint,
                    range: 0...0.9, step: 0.01)
                OfficialTabBarValueRow(
                    title: L("光沢・上（白）"),
                    value: $officialTabDarkGlossTop,
                    defaultValue: YTExperimentDefaults.officialTabDarkGlossTop,
                    range: 0...0.5, step: 0.01)
                OfficialTabBarValueRow(
                    title: L("光沢・中（白）"),
                    value: $officialTabDarkGlossMiddle,
                    defaultValue:
                        YTExperimentDefaults.officialTabDarkGlossMiddle,
                    range: 0...0.5, step: 0.01)
                OfficialTabBarValueRow(
                    title: L("光沢・下（黒）"),
                    value: $officialTabDarkGlossBottom,
                    defaultValue:
                        YTExperimentDefaults.officialTabDarkGlossBottom,
                    range: 0...0.5, step: 0.01)
                OfficialTabBarValueRow(
                    title: L("縁・上（白）"),
                    value: $officialTabDarkRimTop,
                    defaultValue: YTExperimentDefaults.officialTabDarkRimTop,
                    range: 0...0.9, step: 0.01)
                OfficialTabBarValueRow(
                    title: L("縁・中（白）"),
                    value: $officialTabDarkRimMiddle,
                    defaultValue: YTExperimentDefaults.officialTabDarkRimMiddle,
                    range: 0...0.9, step: 0.01)
                OfficialTabBarValueRow(
                    title: L("縁・下（白）"),
                    value: $officialTabDarkRimBottom,
                    defaultValue: YTExperimentDefaults.officialTabDarkRimBottom,
                    range: 0...0.9, step: 0.01)
                OfficialTabBarValueRow(
                    title: L("ピル（白）"),
                    value: $officialTabDarkPill,
                    defaultValue: YTExperimentDefaults.officialTabDarkPill,
                    range: 0...0.5, step: 0.01)
                OfficialTabBarValueRow(
                    title: L("ピル縁（白）"),
                    value: $officialTabDarkPillRim,
                    defaultValue: YTExperimentDefaults.officialTabDarkPillRim,
                    range: 0...0.5, step: 0.01)
                OfficialTabBarValueRow(
                    title: L("影（黒）"),
                    value: $officialTabDarkShadow,
                    defaultValue: YTExperimentDefaults.officialTabDarkShadow,
                    range: 0...0.6, step: 0.01)
                            }
            } header: {
                infoHeader(L("公式風タブバー（ダーク）"), L("Liquid Glass時のタブバーだけに効く。値は保存され、変更はすぐ反映される。"))
            }
            Section {
                DisclosureGroup(L("公式風タブバー（ライト）")) {
                OfficialTabBarValueRow(
                    title: L("白tint濃さ"),
                    value: $officialTabLightTint,
                    defaultValue: YTExperimentDefaults.officialTabLightTint,
                    range: 0...0.9, step: 0.01)
                OfficialTabBarValueRow(
                    title: L("光沢・上（白）"),
                    value: $officialTabLightGlossTop,
                    defaultValue: YTExperimentDefaults.officialTabLightGlossTop,
                    range: 0...0.5, step: 0.01)
                OfficialTabBarValueRow(
                    title: L("光沢・中（白）"),
                    value: $officialTabLightGlossMiddle,
                    defaultValue:
                        YTExperimentDefaults.officialTabLightGlossMiddle,
                    range: 0...0.5, step: 0.01)
                OfficialTabBarValueRow(
                    title: L("光沢・下（黒）"),
                    value: $officialTabLightGlossBottom,
                    defaultValue:
                        YTExperimentDefaults.officialTabLightGlossBottom,
                    range: 0...0.5, step: 0.01)
                OfficialTabBarValueRow(
                    title: L("縁・上（白）"),
                    value: $officialTabLightRimTop,
                    defaultValue: YTExperimentDefaults.officialTabLightRimTop,
                    range: 0...0.9, step: 0.01)
                OfficialTabBarValueRow(
                    title: L("縁・中（白）"),
                    value: $officialTabLightRimMiddle,
                    defaultValue:
                        YTExperimentDefaults.officialTabLightRimMiddle,
                    range: 0...0.9, step: 0.01)
                OfficialTabBarValueRow(
                    title: L("縁・下（白）"),
                    value: $officialTabLightRimBottom,
                    defaultValue:
                        YTExperimentDefaults.officialTabLightRimBottom,
                    range: 0...0.9, step: 0.01)
                OfficialTabBarValueRow(
                    title: L("ピル（黒）"),
                    value: $officialTabLightPill,
                    defaultValue: YTExperimentDefaults.officialTabLightPill,
                    range: 0...0.5, step: 0.01)
                OfficialTabBarValueRow(
                    title: L("ピル縁（白）"),
                    value: $officialTabLightPillRim,
                    defaultValue: YTExperimentDefaults.officialTabLightPillRim,
                    range: 0...0.5, step: 0.01)
                OfficialTabBarValueRow(
                    title: L("影（黒）"),
                    value: $officialTabLightShadow,
                    defaultValue: YTExperimentDefaults.officialTabLightShadow,
                    range: 0...0.6, step: 0.01)
                            }
            } header: {
                Text(verbatim: L("公式風タブバー（ライト）"))
            }
            Section {
                DisclosureGroup(L("公式風タブバー（共通）")) {
                OfficialTabBarValueRow(
                    title: L("彩度"),
                    value: $officialTabSaturation,
                    defaultValue: YTExperimentDefaults.officialTabSaturation,
                    range: 0.5...2, step: 0.01)
                OfficialTabBarValueRow(
                    title: L("縁の太さ"),
                    value: $officialTabRimWidth,
                    defaultValue: YTExperimentDefaults.officialTabRimWidth,
                    range: 0...3, step: 0.05)
                OfficialTabBarValueRow(
                    title: L("ピル縁の太さ"),
                    value: $officialTabPillRimWidth,
                    defaultValue: YTExperimentDefaults.officialTabPillRimWidth,
                    range: 0...3, step: 0.05)
                OfficialTabBarValueRow(
                    title: L("非選択アイコンの不透明度"),
                    value: $officialTabInactiveIconOpacity,
                    defaultValue:
                        YTExperimentDefaults.officialTabInactiveIconOpacity,
                    range: 0...1, step: 0.01)
                            }
            } header: {
                Text(verbatim: L("公式風タブバー（共通）"))
            }
            }
            Section {
                DisclosureGroup(L("マイページグラデーション（ダーク）")) {
                OfficialTabBarValueRow(
                    title: L("中心の濃さ"),
                    value: $myPageGradientDarkCenter,
                    defaultValue: YTExperimentDefaults.myPageGradientDarkCenter,
                    range: 0...1, step: 0.01)
                OfficialTabBarValueRow(
                    title: L("中間の濃さ"),
                    value: $myPageGradientDarkMiddle,
                    defaultValue: YTExperimentDefaults.myPageGradientDarkMiddle,
                    range: 0...1, step: 0.01)
                OfficialTabBarValueRow(
                    title: L("外側の濃さ"),
                    value: $myPageGradientDarkOuter,
                    defaultValue: YTExperimentDefaults.myPageGradientDarkOuter,
                    range: 0...1, step: 0.01)
                            }
            } header: {
                infoHeader(L("マイページグラデーション（ダーク）"), L("アカウントアイコンの代表色を使う放射グラデーション。値は保存され、変更はすぐ反映される。"))
            }
            Section {
                DisclosureGroup(L("マイページグラデーション（ライト）")) {
                OfficialTabBarValueRow(
                    title: L("中心の濃さ"),
                    value: $myPageGradientLightCenter,
                    defaultValue:
                        YTExperimentDefaults.myPageGradientLightCenter,
                    range: 0...1, step: 0.01)
                OfficialTabBarValueRow(
                    title: L("中間の濃さ"),
                    value: $myPageGradientLightMiddle,
                    defaultValue:
                        YTExperimentDefaults.myPageGradientLightMiddle,
                    range: 0...1, step: 0.01)
                OfficialTabBarValueRow(
                    title: L("外側の濃さ"),
                    value: $myPageGradientLightOuter,
                    defaultValue: YTExperimentDefaults.myPageGradientLightOuter,
                    range: 0...1, step: 0.01)
                            }
            } header: {
                Text(verbatim: L("マイページグラデーション（ライト）"))
            }
            Section {
                DisclosureGroup(L("マイページグラデーション（共通）")) {
                OfficialTabBarValueRow(
                    title: L("中間位置"),
                    value: $myPageGradientMiddleLocation,
                    defaultValue:
                        YTExperimentDefaults.myPageGradientMiddleLocation,
                    range: 0...1, step: 0.01)
                OfficialTabBarValueRow(
                    title: L("外側位置"),
                    value: $myPageGradientOuterLocation,
                    defaultValue:
                        YTExperimentDefaults.myPageGradientOuterLocation,
                    range: 0...1, step: 0.01)
                OfficialTabBarValueRow(
                    title: L("半径"),
                    value: $myPageGradientRadius,
                    defaultValue: YTExperimentDefaults.myPageGradientRadius,
                    range: 50...1000, step: 10)
                OfficialTabBarValueRow(
                    title: L("高さ"),
                    value: $myPageGradientHeight,
                    defaultValue: YTExperimentDefaults.myPageGradientHeight,
                    range: 100...1200, step: 10)
                OfficialTabBarValueRow(
                    title: L("上へのはみ出し"),
                    value: $myPageGradientTopOverflow,
                    defaultValue:
                        YTExperimentDefaults.myPageGradientTopOverflow,
                    range: 0...400, step: 10)
                OfficialTabBarValueRow(
                    title: L("中心X"),
                    value: $myPageGradientCenterX,
                    defaultValue: YTExperimentDefaults.myPageGradientCenterX,
                    range: 0...200, step: 1)
                OfficialTabBarValueRow(
                    title: L("中心Y"),
                    value: $myPageGradientCenterY,
                    defaultValue: YTExperimentDefaults.myPageGradientCenterY,
                    range: -100...300, step: 1)
                OfficialTabBarValueRow(
                    title: L("彩度"),
                    value: $myPageGradientSaturation,
                    defaultValue: YTExperimentDefaults.myPageGradientSaturation,
                    range: 0...2, step: 0.01)
                }
            } header: {
                infoHeader(L("マイページグラデーション（共通）"), L("中心X・中心Yはマイページ先頭からの位置（pt）。初期値はアカウントアイコンの中心。"))
            }
            Section {
                if liquidGlass {
                    Button(L("公式風タブバーを初期値に戻す"),
                           role: .destructive) {
                        resetOfficialTabBarValues()
                    }
                }
                Button(L("マイページグラデーションを初期値に戻す"),
                       role: .destructive) {
                    resetMyPageGradientValues()
                }
            }
        }
        .frame(maxWidth: 393)
        .frame(maxWidth: .infinity)
        .scrollContentBackground(.hidden)
        .listRowBackground(YTColor.surface)
        .ytSheetInnerBackground()
        .tint(YTColor.blue)
        .navigationTitle(LK("実験"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(YTColor.background, for: .navigationBar)
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button(L("完了")) {
                    UIApplication.shared.sendAction(
                        #selector(UIResponder.resignFirstResponder),
                        to: nil, from: nil, for: nil)
                }
            }
        }
    }

    /// 実験の全項目（セクション・項目名・現在値・初期値）。
    /// 変更した項目だけのコピー用で、項目名が重なる
    /// ダーク／ライト等もセクション名で区別できる形にする
    private var experimentValueGroups:
        [(section: String,
          items: [(title: String, value: Double,
                   defaultValue: Double)])] {
        [
            (L("スキップアニメーション"), [
                (L("間隔"), skipSpacing, 9),
                (L("速度（秒）"), skipDuration, 0.45),
                (L("端縮小開始"), skipEdgeFadeStart, 0),
                (L("端縮小時間"), skipEdgeFadeDuration, 0.08),
                (L("元内が進む遅れ"), skipMoveDelay, 0),
                (L("元内が進む速さ"), skipMoveSpeed, 1),
                (L("新内ズーム開始"), skipDelay, 0.65),
                (L("新内ズーム時間"), skipInnerFadeDuration, 0.35),
            ]),
            (L("公式風タブバー（ダーク）"), [
                (L("黒tint濃さ"), officialTabDarkTint,
                 YTExperimentDefaults.officialTabDarkTint),
                (L("光沢・上（白）"),
                 officialTabDarkGlossTop,
                 YTExperimentDefaults.officialTabDarkGlossTop),
                (L("光沢・中（白）"),
                 officialTabDarkGlossMiddle,
                 YTExperimentDefaults.officialTabDarkGlossMiddle),
                (L("光沢・下（黒）"),
                 officialTabDarkGlossBottom,
                 YTExperimentDefaults.officialTabDarkGlossBottom),
                (L("縁・上（白）"),
                 officialTabDarkRimTop,
                 YTExperimentDefaults.officialTabDarkRimTop),
                (L("縁・中（白）"),
                 officialTabDarkRimMiddle,
                 YTExperimentDefaults.officialTabDarkRimMiddle),
                (L("縁・下（白）"),
                 officialTabDarkRimBottom,
                 YTExperimentDefaults.officialTabDarkRimBottom),
                (L("ピル（白）"), officialTabDarkPill,
                 YTExperimentDefaults.officialTabDarkPill),
                (L("ピル縁（白）"),
                 officialTabDarkPillRim,
                 YTExperimentDefaults.officialTabDarkPillRim),
                (L("影（黒）"), officialTabDarkShadow,
                 YTExperimentDefaults.officialTabDarkShadow),
            ]),
            (L("公式風タブバー（ライト）"), [
                (L("白tint濃さ"), officialTabLightTint,
                 YTExperimentDefaults.officialTabLightTint),
                (L("光沢・上（白）"),
                 officialTabLightGlossTop,
                 YTExperimentDefaults.officialTabLightGlossTop),
                (L("光沢・中（白）"),
                 officialTabLightGlossMiddle,
                 YTExperimentDefaults.officialTabLightGlossMiddle),
                (L("光沢・下（黒）"),
                 officialTabLightGlossBottom,
                 YTExperimentDefaults.officialTabLightGlossBottom),
                (L("縁・上（白）"),
                 officialTabLightRimTop,
                 YTExperimentDefaults.officialTabLightRimTop),
                (L("縁・中（白）"),
                 officialTabLightRimMiddle,
                 YTExperimentDefaults.officialTabLightRimMiddle),
                (L("縁・下（白）"),
                 officialTabLightRimBottom,
                 YTExperimentDefaults.officialTabLightRimBottom),
                (L("ピル（黒）"), officialTabLightPill,
                 YTExperimentDefaults.officialTabLightPill),
                (L("ピル縁（白）"),
                 officialTabLightPillRim,
                 YTExperimentDefaults.officialTabLightPillRim),
                (L("影（黒）"), officialTabLightShadow,
                 YTExperimentDefaults.officialTabLightShadow),
            ]),
            (L("公式風タブバー（共通）"), [
                (L("彩度"), officialTabSaturation,
                 YTExperimentDefaults.officialTabSaturation),
                (L("縁の太さ"), officialTabRimWidth,
                 YTExperimentDefaults.officialTabRimWidth),
                (L("ピル縁の太さ"),
                 officialTabPillRimWidth,
                 YTExperimentDefaults.officialTabPillRimWidth),
                (L("非選択アイコンの不透明度"),
                 officialTabInactiveIconOpacity,
                 YTExperimentDefaults.officialTabInactiveIconOpacity),
            ]),
            (L("マイページグラデーション（ダーク）"), [
                (L("中心の濃さ"),
                 myPageGradientDarkCenter,
                 YTExperimentDefaults.myPageGradientDarkCenter),
                (L("中間の濃さ"),
                 myPageGradientDarkMiddle,
                 YTExperimentDefaults.myPageGradientDarkMiddle),
                (L("外側の濃さ"),
                 myPageGradientDarkOuter,
                 YTExperimentDefaults.myPageGradientDarkOuter),
            ]),
            (L("マイページグラデーション（ライト）"), [
                (L("中心の濃さ"),
                 myPageGradientLightCenter,
                 YTExperimentDefaults.myPageGradientLightCenter),
                (L("中間の濃さ"),
                 myPageGradientLightMiddle,
                 YTExperimentDefaults.myPageGradientLightMiddle),
                (L("外側の濃さ"),
                 myPageGradientLightOuter,
                 YTExperimentDefaults.myPageGradientLightOuter),
            ]),
            (L("マイページグラデーション（共通）"), [
                (L("中間位置"),
                 myPageGradientMiddleLocation,
                 YTExperimentDefaults.myPageGradientMiddleLocation),
                (L("外側位置"),
                 myPageGradientOuterLocation,
                 YTExperimentDefaults.myPageGradientOuterLocation),
                (L("半径"), myPageGradientRadius,
                 YTExperimentDefaults.myPageGradientRadius),
                (L("高さ"), myPageGradientHeight,
                 YTExperimentDefaults.myPageGradientHeight),
                (L("上へのはみ出し"),
                 myPageGradientTopOverflow,
                 YTExperimentDefaults.myPageGradientTopOverflow),
                (L("中心X"), myPageGradientCenterX,
                 YTExperimentDefaults.myPageGradientCenterX),
                (L("中心Y"), myPageGradientCenterY,
                 YTExperimentDefaults.myPageGradientCenterY),
                (L("彩度"), myPageGradientSaturation,
                 YTExperimentDefaults.myPageGradientSaturation),
            ]),
        ]
    }

    /// 初期値と違う項目だけ。表示（小数2桁）で同じに
    /// 見える微差は変更に数えない
    private var experimentChangedGroups:
        [(section: String,
          items: [(title: String, value: Double,
                   defaultValue: Double)])] {
        experimentValueGroups.compactMap { group in
            let changed = group.items.filter {
                experimentFormatted($0.value)
                    != experimentFormatted($0.defaultValue)
            }
            guard !changed.isEmpty else { return nil }
            return (section: group.section, items: changed)
        }
    }

    private var experimentChangedCount: Int {
        experimentChangedGroups.reduce(0) { $0 + $1.items.count }
    }

    private var experimentChangedText: String {
        experimentChangedGroups.map { group in
            ([group.section] + group.items.map { item in
                "\(item.title): "
                    + experimentFormatted(item.value)
                    + " (" + String(
                        format: L("初期値 %@"),
                        experimentFormatted(item.defaultValue))
                    + ")"
            }).joined(separator: "\n")
        }.joined(separator: "\n\n")
    }

    /// 小数2桁を基本に、数値入力でそれより細かく
    /// 入れた値は末尾の0だけ落として残す
    private func experimentFormatted(_ number: Double) -> String {
        var text = String(format: "%.4f", number)
        while text.hasSuffix("0"),
              let dot = text.lastIndex(of: "."),
              text.distance(from: dot, to: text.endIndex) > 3 {
            text.removeLast()
        }
        return text
    }

    private func resetOfficialTabBarValues() {
        officialTabDarkTint = YTExperimentDefaults.officialTabDarkTint
        officialTabDarkGlossTop = YTExperimentDefaults.officialTabDarkGlossTop
        officialTabDarkGlossMiddle =
            YTExperimentDefaults.officialTabDarkGlossMiddle
        officialTabDarkGlossBottom =
            YTExperimentDefaults.officialTabDarkGlossBottom
        officialTabDarkRimTop = YTExperimentDefaults.officialTabDarkRimTop
        officialTabDarkRimMiddle = YTExperimentDefaults.officialTabDarkRimMiddle
        officialTabDarkRimBottom = YTExperimentDefaults.officialTabDarkRimBottom
        officialTabDarkPill = YTExperimentDefaults.officialTabDarkPill
        officialTabDarkPillRim = YTExperimentDefaults.officialTabDarkPillRim
        officialTabDarkShadow = YTExperimentDefaults.officialTabDarkShadow
        officialTabLightTint = YTExperimentDefaults.officialTabLightTint
        officialTabLightGlossTop = YTExperimentDefaults.officialTabLightGlossTop
        officialTabLightGlossMiddle =
            YTExperimentDefaults.officialTabLightGlossMiddle
        officialTabLightGlossBottom =
            YTExperimentDefaults.officialTabLightGlossBottom
        officialTabLightRimTop = YTExperimentDefaults.officialTabLightRimTop
        officialTabLightRimMiddle =
            YTExperimentDefaults.officialTabLightRimMiddle
        officialTabLightRimBottom =
            YTExperimentDefaults.officialTabLightRimBottom
        officialTabLightPill = YTExperimentDefaults.officialTabLightPill
        officialTabLightPillRim = YTExperimentDefaults.officialTabLightPillRim
        officialTabLightShadow = YTExperimentDefaults.officialTabLightShadow
        officialTabSaturation = YTExperimentDefaults.officialTabSaturation
        officialTabRimWidth = YTExperimentDefaults.officialTabRimWidth
        officialTabPillRimWidth = YTExperimentDefaults.officialTabPillRimWidth
        officialTabInactiveIconOpacity =
            YTExperimentDefaults.officialTabInactiveIconOpacity
    }

    private func resetMyPageGradientValues() {
        myPageGradientDarkCenter = YTExperimentDefaults.myPageGradientDarkCenter
        myPageGradientDarkMiddle = YTExperimentDefaults.myPageGradientDarkMiddle
        myPageGradientDarkOuter = YTExperimentDefaults.myPageGradientDarkOuter
        myPageGradientLightCenter =
            YTExperimentDefaults.myPageGradientLightCenter
        myPageGradientLightMiddle =
            YTExperimentDefaults.myPageGradientLightMiddle
        myPageGradientLightOuter = YTExperimentDefaults.myPageGradientLightOuter
        myPageGradientMiddleLocation =
            YTExperimentDefaults.myPageGradientMiddleLocation
        myPageGradientOuterLocation =
            YTExperimentDefaults.myPageGradientOuterLocation
        myPageGradientRadius = YTExperimentDefaults.myPageGradientRadius
        myPageGradientHeight = YTExperimentDefaults.myPageGradientHeight
        myPageGradientTopOverflow =
            YTExperimentDefaults.myPageGradientTopOverflow
        myPageGradientCenterX = YTExperimentDefaults.myPageGradientCenterX
        myPageGradientCenterY = YTExperimentDefaults.myPageGradientCenterY
        myPageGradientSaturation = YTExperimentDefaults.myPageGradientSaturation
    }

    fileprivate var accountPage: some View {
        Form {
            accountSection
        }
        .frame(maxWidth: 393)
        .frame(maxWidth: .infinity)
        .scrollContentBackground(.hidden)
        .listRowBackground(YTColor.surface)
        .ytSheetInnerBackground()
        .tint(YTColor.blue)
        .navigationTitle(LK("アカウント"))
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showCookieLogin) {
            CookieLoginView {
                cookieLoggedIn = CookieAuth.isLoggedIn
                showCookieLogin = false
                // 旧アカウント表示を残さず取り直す
                refreshAccountInfo(clearFirst: true)
                onChange()
            }
            .ytSheetContentWidth()
            .ytSheetBackground()
        }
        .toolbarBackground(YTColor.background, for: .navigationBar)
        .task {
            refreshAccountInfo(clearFirst: false)
        }
    }

    /// アカウント表示の再取得。ログイン／ログアウト後は
    /// clearFirstで旧アカウント（名前・アイコン）を
    /// 先に消してから取り直し、未ログインなら消したまま。
    /// 世代が進んだ古い取得結果は捨てる
    private func refreshAccountInfo(clearFirst: Bool) {
        accountGeneration += 1
        let generation = accountGeneration
        if clearFirst || !(oauthLoggedIn || cookieLoggedIn) {
            accountInfo = nil
            if clearFirst || !Settings.isLoggedIn {
                Settings.accountAvatarURL = ""
            }
        }
        guard oauthLoggedIn || cookieLoggedIn else { return }
        Task { @MainActor in
            let info = await InnerTubeData().account()
            guard generation == accountGeneration,
                  oauthLoggedIn || cookieLoggedIn
            else { return }
            accountInfo = info
        }
    }

    /// デバイスコードログインを止める。世代を進めるので、
    /// 旧Taskの後始末が新しいTaskを消すことはない
    private func cancelDeviceLogin() {
        loginGeneration += 1
        loginTask?.cancel()
        loginTask = nil
        deviceCode = nil
    }

    // MARK: bot対策

    private var botSection: some View {
        Section {
            Toggle(LK("レート制限"), isOn: $rateLimit)
                .onChange(of: rateLimit) { _, value in
                    Settings.rateLimitEnabled = value
                }
            Toggle(LK("クールダウン"), isOn: $cooldown)
                .onChange(of: cooldown) { _, value in
                    Settings.cooldownEnabled = value
                }
        } header: {
            infoHeader(L("bot対策"), L("bot判定されにくくするための仕組み。OFFにすると再生開始は速くなる場合があるが、判定されやすくなる。"))
        }
    }

    // MARK: 再生

    private var playbackSection: some View {
        Section(LK("再生")) {
            Picker(LK("デフォルト画質"), selection: $defaultQuality) {
                ForEach(qualityOptions, id: \.self) { height in
                    Text(height == 0 ? L("自動") : "\(height)p").tag(height)
                }
            }
            .onChange(of: defaultQuality) { _, value in
                Settings.defaultQualityHeight = value
            }
            Toggle(isOn: $startupQualityCap) {
                HStack(spacing: 2) {
                    Text(verbatim: L("開始時の画質を下げる"))
                    SettingsInfoButton {
                    settingsInfo = SettingsInfo(
                        title: L("開始時の画質を下げる"),
                        message: L("動画の開始から2秒間は画質を480p30までに制限して、再生開始を速くします。その後は通常の画質に戻ります。ライブとMusicには適用されません。"))
                    }
                }
            }
                .onChange(of: startupQualityCap) { _, value in
                    Settings.startupQualityCap = value
                }
            Picker(LK("デフォルト速度"), selection: $defaultRate) {
                ForEach(rateOptions, id: \.self) { rate in
                    Text(rate == 1.0 ? L("標準") : "\(rate.formatted())x").tag(rate)
                }
            }
            .onChange(of: defaultRate) { _, value in
                Settings.defaultRate = value
            }
            Toggle(LK("自動再生"), isOn: $autoplayNext)
                .onChange(of: autoplayNext) { _, value in
                    Settings.autoplayNext = value
                }
            Toggle(LK("バックグラウンド再生"), isOn: $backgroundPlayback)
                .onChange(of: backgroundPlayback) { _, value in
                    Settings.backgroundPlayback = value
                }
            if backgroundPlayback {
                Toggle(LK("自動PiP"), isOn: $autoPiP)
                    .onChange(of: autoPiP) { _, value in
                        Settings.autoPiP = value
                    }
            }
            Toggle(isOn: $mixWithOthers) {
                HStack(spacing: 2) {
                    Text(verbatim: L("他アプリと同時再生"))
                    SettingsInfoButton {
                    settingsInfo = SettingsInfo(
                        title: L("他アプリと同時再生"),
                        message: L("ONにすると他アプリの音声と同時に再生できるが、ロック画面やコントロールセンターのNowPlaying表示とリモコン操作が出なくなる。"))
                    }
                }
            }
                .onChange(of: mixWithOthers) { _, value in
                    Settings.mixWithOthers = value
                    try? AVAudioSession.sharedInstance().setCategory(
                        .playback, mode: .moviePlayback,
                        options: value ? [.mixWithOthers] : [])
                }
            Toggle(LK("字幕"), isOn: $captionsDefault)
                .onChange(of: captionsDefault) { _, value in
                    Settings.captionsDefault = value
                }
            Toggle(LK("ボタン遅延表示方式"),
                   isOn: $tapDelay)
            Toggle(isOn: $miniTransitionAnimation) {
                HStack(spacing: 2) {
                    Text(verbatim: L("ミニプレーヤー遷移アニメーション"))
                    SettingsInfoButton {
                        settingsInfo = SettingsInfo(
                            title: L("ミニプレーヤー遷移アニメーション"),
                            message: L("OFFにすると、ミニプレーヤーへの縮小と動画ページへの拡大を、位置や大きさを動かさずフェードだけで切り替えます。遷移中の描画が減る分、軽くなります。"))
                    }
                }
            }
        }
    }

    // MARK: 音楽

    private var musicSection: some View {
        Section(LK("音楽")) {
            Toggle(isOn: $musicCrossfade) {
                HStack(spacing: 2) {
                    Text(verbatim: L("クロスフェード"))
                    SettingsInfoButton {
                        settingsInfo = SettingsInfo(
                            title: L("クロスフェード"),
                            message: L("ONにすると次曲を事前に読み込み、曲の終わり5秒で次曲の始まりと重ねてフェードします。手動スキップ・リピート1曲・終端へのシークでは通常通り切り替えます。"))
                    }
                }
            }
            Toggle(isOn: $musicGapless) {
                HStack(spacing: 2) {
                    Text(verbatim: L("ギャップレス再生"))
                    SettingsInfoButton {
                        settingsInfo = SettingsInfo(
                            title: L("ギャップレス再生"),
                            message: L("ONにすると次曲を事前に読み込み、曲の終端で重ねずにすぐ切り替えて曲間の無音を減らします。クロスフェードもONの場合はクロスフェードが優先されます。"))
                    }
                }
            }
            Toggle(isOn: $musicComments) {
                HStack(spacing: 2) {
                    Text(verbatim: L("コメントボタン"))
                    SettingsInfoButton {
                        settingsInfo = SettingsInfo(
                            title: L("コメントボタン"),
                            message: L("ONにすると、Music再生画面の下部にコメントボタンを出します。押すとアートワークと差し替えて、その曲のYouTubeコメントを表示します（閲覧のみ）。コメントの取得は開いた時だけ行います。"))
                    }
                }
            }
            Toggle(LK("音質表示"), isOn: $musicAudioInfo)
            Toggle(LK("相対シーク"), isOn: $musicRelativeSeek)
            Picker(LK("Music音質"), selection: $musicAudioQuality) {
                Text(verbatim: L("最高")).tag(0)
                Text(verbatim: L("256kbps以下")).tag(256)
                Text(verbatim: L("128kbps以下")).tag(128)
                Text(verbatim: L("64kbps以下")).tag(64)
            }
            // 保存はこのPickerに付ける（再生ページ側に
            // 付けると音楽ページで変えても保存されない）
            .onChange(of: musicAudioQuality) { _, value in
                Settings.musicAudioQualityKbps = value
            }
        }
    }

    private var volumeSection: some View {
        Section(LK("音量")) {
            Toggle(isOn: $musicLoudness) {
                HStack(spacing: 2) {
                    Text(verbatim: L("音量の均一化"))
                    SettingsInfoButton {
                        settingsInfo = SettingsInfo(
                            title: L("音量の均一化"),
                            message: L("ONにすると、音量が大きい曲だけ少し下げて、曲ごとの音量差を揃えます。小さい曲は上げません。公式YouTubeと同じ方式です。"))
                    }
                }
            }
            NavigationLink {
                EqualizerSettingsView()
            } label: {
                HStack {
                    Text(verbatim: L("イコライザ"))
                    Spacer()
                    Text(verbatim: musicEqualizerEnabled
                        ? L(musicEqualizerPreset) : L("オフ"))
                        .foregroundColor(.secondary)
                }
            }
            Toggle(LK("音量バー"), isOn: $musicVolumeBar)
            if musicVolumeBar {
                Toggle(isOn: $musicAppVolume) {
                    HStack(spacing: 2) {
                        Text(verbatim: L("アプリ内音量として使う"))
                        SettingsInfoButton {
                            settingsInfo = SettingsInfo(
                                title: L("アプリ内音量として使う"),
                                message: L("ONにすると音量バーはシステム音量ではなく、このアプリの音量だけを動かします。実際の音量はシステム音量との掛け算になります。"))
                        }
                    }
                }
                Toggle(isOn: $musicFineVolume) {
                    HStack(spacing: 2) {
                        Text(verbatim: L("細かい音量"))
                        SettingsInfoButton {
                            settingsInfo = SettingsInfo(
                                title: L("細かい音量"),
                                message: L("ONにするとアプリ側の音量も掛け合わせて、イヤホンの刻みより細かく、最低音量より下まで決められます。他のアプリへ切り替えるとシステム音量のままになるため、急に大きく聞こえることがあります。"))
                        }
                    }
                }
                .disabled(musicAppVolume)
            }
        }
    }

    private var musicArtworkSection: some View {
        Section(LK("Musicアートワーク")) {
            Toggle(LK("アートワーク背景"),
                   isOn: $musicAmbientBackground)
            Toggle(isOn: $playlistIconFollowTrack) {
                HStack(spacing: 2) {
                    Text(verbatim: L("アイコンを再生中の曲にする"))
                    SettingsInfoButton {
                        settingsInfo = SettingsInfo(
                            title: L("アイコンを再生中の曲にする"),
                            message: L("ONにすると、再生元プレイリストのアイコンが再生中の曲のアートワークにフェードで切り替わります。OFFでは元のプレイリストアイコンのままです。"))
                    }
                }
            }
            // 横長サムネ等は正方形枠へ中央切り抜きせず、
            // 再生画面の枠自体を画像の縦横比にする
            // （表示だけの切り替えでキャッシュは増えない）
            Toggle(LK("画像比率に合わせる"),
                   isOn: $musicArtworkMatchAspect)
            Toggle(L("アートワーク遷移アニメーション"),
                   isOn: $musicArtworkAnimation)
            Picker(L("切り替えアニメーション"),
                   selection: $artworkTransition) {
                Text(L("オフ")).tag("existing")
                Text(L("クロスフェード")).tag("crossfade")
                Text(L("スライド")).tag("slide")
                Text(L("シャッフル")).tag("shuffle")
            }
            Picker(LK("Musicアートワーク画質"),
                   selection: $musicArtworkQuality) {
                Text("256px").tag(256)
                Text("544px").tag(544)
                Text("720px").tag(720)
                Text("1080px").tag(1080)
            }
            .onChange(of: musicArtworkQuality) { _, _ in
                // オフライン曲の保存済みアートワークも
                // 新しい設定画質で取り直す
                MusicCacheStore.shared.refreshArtworkIfNeeded()
            }
        }
    }

    // MARK: 歌詞

    private var lyricsSection: some View {
        Section {
            NavigationLink {
                LyricsProviderSettingsView()
            } label: {
                Text(verbatim: L("歌詞の取得順"))
            }
        } header: {
            infoHeader(L("歌詞"), L("Musicの歌詞をどの提供元から取るかの順番と有効/無効。"))
        }
    }

    // MARK: 弾幕

    private var danmakuSection: some View {
        Section {
            Toggle(LK("弾幕コメント"), isOn: $danmakuDefault)
                .onChange(of: danmakuDefault) { _, value in
                    Settings.danmakuEnabled = value
                }
            // コメント／チャットにも効くため、弾幕の
            // オンオフに関係なく常時出す
            Toggle(isOn: $imagelessEmojiOn) {
                HStack(spacing: 2) {
                    Text(verbatim: L("画像なし絵文字を表示"))
                    SettingsInfoButton {
                        settingsInfo = SettingsInfo(
                            title: L("画像なし絵文字を表示"),
                            message: L("画像が出せるカスタム絵文字は常時表示します。OFFにすると、ライブチャット／リプレイ／コメント／弾幕で画像が取れず□になる分だけ表示しません。"))
                    }
                }
            }
            if danmakuDefault {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(verbatim: L("文字サイズ"))
                        Spacer()
                        Text("\(Int(danmakuFontSize))")
                            .foregroundColor(YTColor.secondaryText)
                    }
                    // ドラッグ中の刻みごとに保存せず、
                    // 指を離した時に1回だけ書く
                    Slider(value: $danmakuFontSize, in: 10...30, step: 1,
                           onEditingChanged: { editing in
                               danmakuSliderEditing = editing
                               if !editing { Settings.danmakuFontSize = danmakuFontSize }
                           })
                        .onChange(of: danmakuFontSize) { _, value in
                            if !danmakuSliderEditing {
                                Settings.danmakuFontSize = value
                            }
                        }
                }
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(verbatim: L("表示時間"))
                        Spacer()
                        Text(verbatim: Lf("%@秒", "\(danmakuDuration.formatted())"))
                            .foregroundColor(YTColor.secondaryText)
                    }
                    // ドラッグ中の刻みごとに保存せず、
                    // 指を離した時に1回だけ書く
                    Slider(value: $danmakuDuration, in: 3...12, step: 0.5,
                           onEditingChanged: { editing in
                               danmakuSliderEditing = editing
                               if !editing { Settings.danmakuDuration = danmakuDuration }
                           })
                        .onChange(of: danmakuDuration) { _, value in
                            if !danmakuSliderEditing {
                                Settings.danmakuDuration = value
                            }
                        }
                }
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(verbatim: L("不透明度"))
                        Spacer()
                        Text("\(Int((danmakuOpacity * 100).rounded()))%")
                            .foregroundColor(YTColor.secondaryText)
                    }
                    // ドラッグ中の刻みごとに保存せず、
                    // 指を離した時に1回だけ書く
                    Slider(value: $danmakuOpacity, in: 0.2...1, step: 0.05,
                           onEditingChanged: { editing in
                               danmakuSliderEditing = editing
                               if !editing { Settings.danmakuOpacity = danmakuOpacity }
                           })
                        .onChange(of: danmakuOpacity) { _, value in
                            if !danmakuSliderEditing {
                                Settings.danmakuOpacity = value
                            }
                        }
                }
                Picker(LK("描画fps"), selection: $danmakuFPS) {
                    Text("30fps").tag(30)
                    Text("60fps").tag(60)
                }
                .onChange(of: danmakuFPS) { _, value in
                    Settings.danmakuFPS = value
                }
                Stepper(LKf("表示行数: %@", "\(danmakuLaneCount)"),
                        value: $danmakuLaneCount, in: 4...12)
                    .onChange(of: danmakuLaneCount) { _, value in
                        Settings.danmakuLaneCount = value
                    }
            }
        } header: {
            infoHeader(L("弾幕"),
                       L("表示時間はコメントが画面を横切る時間。60fpsは滑らかだが描画負荷が増える。ライブ／チャットリプレイでも流れ、ライブは一気に流れないよう少しずつ表示する。"))
        }
    }

    // MARK: 表示

    // 表示ページは項目が多いため、外観／フィードと起動／
    // Musicアートワーク／言語／通信に分けて出す
    // （DeArrow・SponsorBlockは別セクションのまま）
    private var displaySection: some View {
        Group {
            Section(LK("外観")) {
                Picker(LK("テーマ"), selection: $themeMode) {
                    Text(verbatim: L("ダーク")).tag("dark")
                    Text("QLED").tag("qled")
                    Text(verbatim: L("ライト")).tag("light")
                    Text(verbatim: L("システム")).tag("system")
                }
                Toggle(LK("左利き"), isOn: $leftHanded)
                Picker(LK("デザイン"), selection: designSelection) {
                    Text("Liquid Glass").tag("liquid")
                    Text(verbatim: L("既存")).tag("classic")
                }
                if liquidGlass {
                    Picker(LK("Liquid Glass透明感"),
                           selection: $liquidGlassTransparency) {
                        Text(verbatim: L("標準（黒0.3）")).tag("standard")
                        Text(verbatim: L("黒0.15")).tag("black015")
                        Text(verbatim: L("黒0.1")).tag("black01")
                        Text(verbatim: L("tintなし")).tag("none")
                        Text("clear").tag("clear")
                    }
                }
                HStack {
                    Text(verbatim: L("左上ロゴ文字"))
                    Spacer()
                    TextField("YTLite", text: $logoText)
                        .multilineTextAlignment(.trailing)
                        .autocorrectionDisabled()
                        .submitLabel(.done)
                        .onSubmit { ytDismissKeyboard() }
                }
                Picker(LK("アプリアイコン"), selection: $appIcon) {
                    Text(verbatim: L("デフォルト")).tag("default")
                    Text(verbatim: L("パルス")).tag("pulse")
                }
                .disabled(!UIApplication.shared.supportsAlternateIcons)
                .onChange(of: appIcon) { oldValue, value in
                    let name: String?
                    switch value {
                    case "pulse": name = "AppIconPulse"
                    default: name = nil
                    }
                    // 失敗時の巻き戻しで再発火しても実状態と一致していれば何もしない
                    guard name != UIApplication.shared.alternateIconName else { return }
                    UIApplication.shared.setAlternateIconName(name) { error in
                        DispatchQueue.main.async {
                            if error != nil {
                                appIcon = oldValue
                                appIconError = L("アイコンを変更できませんでした")
                            } else {
                                appIconError = nil
                            }
                        }
                    }
                }
                if !UIApplication.shared.supportsAlternateIcons {
                    Text(verbatim: L("この環境ではアイコンを変更できません"))
                        .font(.caption).foregroundColor(.gray)
                } else if let appIconError {
                    Text(appIconError)
                        .font(.caption).foregroundColor(.gray)
                }
            }
            Section(LK("フィードと起動")) {
                Picker(LK("フィード密度"), selection: $feedDensity) {
                    Text(verbatim: L("標準")).tag("standard")
                    Text(verbatim: L("コンパクト")).tag("compact")
                }
                Picker(LK("起動画面"), selection: $startScreen) {
                    Text("YTLite").tag("ytlite")
                    Text("Music").tag("music")
                }
                Toggle(isOn: $initialMusicTabIsLibrary) {
                    HStack(spacing: 2) {
                        Text(verbatim: L("初期タブをライブラリにする"))
                        SettingsInfoButton {
                            settingsInfo = SettingsInfo(
                                title: L("初期タブをライブラリにする"),
                                message: L("ONにすると、次回起動時にMusicの初期タブがライブラリになります。Musicホームの取得はホームタブを開くまで行いません。"))
                        }
                    }
                }
                Picker(LK("切替アニメーション"),
                       selection: $modeSwitchAnimation) {
                    Text(verbatim: L("フェード")).tag("fade")
                    Text(verbatim: L("なし")).tag("none")
                }
            }
            Section(LK("言語")) {
                Picker(LK("言語"), selection: $appLanguage) {
                    Text(verbatim: L("日本語")).tag("ja")
                    Text("English").tag("en")
                }
                Picker(LK("コメント翻訳言語"),
                       selection: $commentTranslationLanguage) {
                    Text(verbatim: L("日本語")).tag("ja")
                    Text(verbatim: L("英語")).tag("en")
                    Text(verbatim: L("韓国語")).tag("ko")
                    Text(verbatim: L("中国語（簡体字）")).tag("zh-CN")
                    Text(verbatim: L("中国語（繁体字）")).tag("zh-TW")
                    Text(verbatim: L("スペイン語")).tag("es")
                    Text(verbatim: L("フランス語")).tag("fr")
                    Text(verbatim: L("ドイツ語")).tag("de")
                    Text(verbatim: L("ポルトガル語")).tag("pt")
                    Text(verbatim: L("イタリア語")).tag("it")
                    Text(verbatim: L("ロシア語")).tag("ru")
                    Text(verbatim: L("インドネシア語")).tag("id")
                    Text(verbatim: L("タイ語")).tag("th")
                    Text(verbatim: L("ベトナム語")).tag("vi")
                    Text(verbatim: L("ヒンディー語")).tag("hi")
                    Text(verbatim: L("アラビア語")).tag("ar")
                }
                Toggle(LK("事前に翻訳"), isOn: $commentPretranslate)
            }
            Section(LK("通信")) {
                Toggle(LK("サムネ解像度を下げる"), isOn: $dataSaver)
                    .onChange(of: dataSaver) { _, value in
                        Settings.dataSaverEnabled = value
                    }
            }
        }
    }

    // MARK: ショート

    private var shortsSection: some View {
        Section(LK("ショート")) {
            Toggle(LK("自動スクロール"), isOn: $shortsAutoScroll)
                .onChange(of: shortsAutoScroll) { _, value in
                    Settings.shortsAutoScroll = value
                }
            Toggle(LK("ショート先読み抑制"), isOn: $prefetchSuppression)
                .onChange(of: prefetchSuppression) { _, value in
                    Settings.prefetchSuppressionEnabled = value
                }
            Button(L("視聴済みをリセット")) {
                SeenShorts.clear()
                shortsDoneMessage =
                    L("視聴済みショートをリセットしました。")
            }
            Button(L("興味なしをリセット")) {
                NotInterestedShorts.clear()
                shortsDoneMessage =
                    L("興味なしショートをリセットしました。")
            }
            if let shortsDoneMessage {
                Text(shortsDoneMessage)
                    .font(.caption)
                    .foregroundColor(.gray)
            }
        }
    }

    // MARK: DeArrow・SponsorBlock

    private var dearrowSponsorSection: some View {
        Section {
            Toggle(LK("DeArrowサムネイル"), isOn: $dearrowThumbnail)
                .onChange(of: dearrowThumbnail) { _, value in
                    Settings.dearrowThumbnailEnabled = value
                }
            Toggle(LK("DeArrowタイトル"), isOn: $dearrowTitle)
                .onChange(of: dearrowTitle) { _, value in
                    Settings.dearrowTitleEnabled = value
                }
            Toggle("SponsorBlock", isOn: $sponsorBlock)
                .onChange(of: sponsorBlock) { _, value in
                    Settings.sponsorBlockEnabled = value
                }
            if sponsorBlock {
              Group {
                Toggle(LK("スポンサー"), isOn: $sbSponsor)
                    .onChange(of: sbSponsor) { _, value in
                        Settings.setSponsorCategory("sponsor", enabled: value)
                    }
                Toggle(LK("自己宣伝"), isOn: $sbSelfPromo)
                    .onChange(of: sbSelfPromo) { _, value in
                        Settings.setSponsorCategory("selfpromo", enabled: value)
                    }
                Toggle(LK("登録・いいね誘導"), isOn: $sbInteraction)
                    .onChange(of: sbInteraction) { _, value in
                        Settings.setSponsorCategory("interaction", enabled: value)
                    }
                Toggle(LK("イントロ／アウトロ"), isOn: $sbIntroOutro)
                    .onChange(of: sbIntroOutro) { _, value in
                        Settings.setSponsorCategory("introOutro", enabled: value)
                    }
              }
              .padding(.leading, 16)
            }
            Toggle(LK("低評価数を表示"), isOn: $returnDislike)
                .onChange(of: returnDislike) { _, value in
                    Settings.returnDislikeEnabled = value
                }
        } header: {
            infoHeader(L("DeArrow・SponsorBlock・低評価数"), L("釣りサムネ／タイトルの置き換え、スポンサー区間の自動スキップ、動画ページの低評価ボタンへの低評価数表示。低評価数はReturn YouTube Dislikeの推定値で、動画を開いた時に動画IDを送って取得し、取得できない時は数なしで表示します。データ提供: DeArrow / SponsorBlock（dearrow.ajay.app / sponsor.ajay.app、CC BY-NC-SA 4.0、商用利用不可）／Return YouTube Dislike（returnyoutubedislikeapi.com）。"))
        }
    }

    // MARK: ダウンロード

    private var downloadSection: some View {
        Section {
            Picker(LK("画質"), selection: $downloadQuality) {
                Text(verbatim: L("高画質")).tag("high")
                Text(verbatim: L("標準")).tag("standard")
            }
            .onChange(of: downloadQuality) { _, value in
                Settings.downloadQuality = value
            }
            Toggle(LK("プレイリスト曲をキャッシュ"),
                   isOn: $musicCacheEnabled)
            .onChange(of: musicCacheEnabled) { _, enabled in
                if enabled {
                    MusicCacheStore.shared
                        .refreshArtworkIfNeeded()
                }
            }
        } header: {
            infoHeader(L("ダウンロード"), L("Musicのプレイリスト（いいねした曲を含む）内の曲は再生した時に音声とアートワーク（設定画質）を保存し、曲行「…」の「キャッシュに追加」ではプレイリスト外の曲も保存して、次回からキャッシュで再生する。上限・容量・削除は設定→ストレージ管理。"))
        }
    }

    // MARK: 履歴とプライバシー

    private var historySection: some View {
        Section {
            Toggle(LK("ローカル履歴を保存"), isOn: $localHistory)
                .onChange(of: localHistory) { _, value in
                    Settings.localHistoryEnabled = value
                }
            Toggle(LK("サーバー履歴に記録"), isOn: $serverHistory)
                .onChange(of: serverHistory) { _, value in
                    Settings.serverHistoryEnabled = value
                }
            Button(L("視聴履歴をクリア"), role: .destructive) {
                confirmClearHistory = true
            }
            Button(L("検索履歴をクリア"), role: .destructive) {
                Settings.searchHistory = []
                otherDoneMessage = L("検索履歴をクリアしました。")
            }
        } header: {
            infoHeader(L("履歴とプライバシー"), L("再生はVISIONOSゲストのままでも、視聴記録を送ってYouTube側の履歴に残す。ローカル履歴をOFFにすると新規視聴はこのアプリに保存されず、日付分けもできない。既存のローカル履歴はクリアするまで残る。Musicの再生はサーバー履歴にもローカル履歴にも送らない。"))
        }
    }

    // MARK: その他

    // 設定トップ（最初のページ）に出すストレージ管理への入口
    private var storageLink: some View {
        NavigationLink {
            StorageManagementView()
        } label: {
            HStack {
                Text(verbatim: L("ストレージ管理"))
                Spacer()
                Text(storageSizeText)
                    .foregroundColor(.gray)
            }
        }
        .task {
            // 実ファイル走査の合計（以前のHTTP＋メモリのみの
            // 集計はWebKit分等が漏れて過少だった）
            storageSizeText = Format.fileSize(
                await StorageScanner.totalSize())
        }
    }

    private func diagnosticsSection(
        revision: Binding<Int>
    ) -> some View {
        // クリア後の再描画を促す
        let _ = revision.wrappedValue
        return Section {
            Toggle("Metal HUD", isOn: $metalHUD)
            // 現在状態（抑制・クールダウン残り等は記録ではなく
            // 表示時点の値を出す）
            Text(verbatim: Diag.liveSnapshot())
                .font(.caption2.monospaced())
                .foregroundColor(.gray)
                .textSelection(.enabled)
            Button(L("診断を全部コピー")) {
                UIPasteboard.general.string = Diag.allText()
            }
            Button(L("診断をtxtでエクスポート")) {
                let url = FileManager.default
                    .temporaryDirectory
                    .appendingPathComponent("ytlite-diag.txt")
                do {
                    try Diag.allText().write(
                        to: url, atomically: true,
                        encoding: .utf8)
                    diagExportError = nil
                    diagExportURL = url
                } catch {
                    diagExportURL = nil
                    diagExportError =
                        L("エクスポートに失敗しました。")
                }
            }
            .sheet(isPresented: Binding(
                get: { diagExportURL != nil },
                set: { if !$0 { diagExportURL = nil } })) {
                if let diagExportURL {
                    ExportShareSheet(url: diagExportURL) {
                        self.diagExportURL = nil
                    }
                }
            }
            if let diagExportError {
                Text(diagExportError)
                    .font(.caption)
                    .foregroundColor(.red)
            }
            Button(L("診断をクリア"), role: .destructive) {
                Diag.clearAll()
                InnerTubeData.clearDiagLines()
                playlistDebug = Settings.playlistDebug
                revision.wrappedValue += 1
            }
            // 全項目を常に出す。未記録は「未取得」と表示し、
            // 未実行・対象外・失敗を区別できるようにする。
            // 各値には記録時刻・版・認証形態が前置されている
            ForEach(Diag.entries, id: \.key) { entry in
                Text(verbatim: "\(entry.label): "
                    + Diag.value(entry.key))
                    .font(.caption2)
                    .foregroundColor(.gray)
                    .textSelection(.enabled)
            }
            // プレイリスト取得診断。デバイスコードログインで
            // 一覧が出ない場合の切り分け用に、ソースごとの
            // HTTP状態・応答サイズ・拾えた件数・renderer集計を
            // 出す（タイトル・IDは含めない）
            Button {
                playlistDebugLoading = true
                Task { @MainActor in
                    _ = await InnerTubeData().myPlaylists(
                        forceRefresh: true)
                    playlistDebug = Settings.playlistDebug
                    playlistDebugLoading = false
                }
            } label: {
                HStack {
                    Text(verbatim: L("プレイリスト取得診断"))
                    if playlistDebugLoading {
                        ProgressView()
                    }
                }
            }
            .disabled(playlistDebugLoading)
        } header: {
            infoHeader(L("診断"), L("通信量HUDは指で移動できる。端末全体の通信量のため他アプリ分も混ざるが、加算はアプリ表示中とPiP／バックグラウンド再生中だけ。"))
        }
    }

    private var otherSection: some View {
        Section(LK("その他")) {
            if let otherDoneMessage {
                Text(otherDoneMessage)
                    .font(.caption)
                    .foregroundColor(.gray)
            }
            LabeledContent(LK("バージョン"), value: appVersion)
            Button {
                checkForUpdate()
            } label: {
                HStack {
                    Text(verbatim: L("更新を確認"))
                    Spacer()
                    if updateChecking {
                        ProgressView()
                    }
                }
            }
            .disabled(updateChecking)
            if let updateMessage {
                Text(verbatim: updateMessage)
                    .font(.caption)
                    .foregroundColor(.gray)
            }
            if updateAvailable {
                Button(L("リリースページを開く")) {
                    if let url = URL(string:
                        "https://github.com/386612/yt-lite/releases/tag/ytlite-latest") {
                        openURL(url)
                    }
                }
            }
            Button {
                if let url = URL(string:
                    "https://github.com/386612/yt-lite") {
                    openURL(url)
                }
            } label: {
                HStack {
                    Text(verbatim: L("リポジトリ"))
                    Spacer()
                    Text(verbatim: "github.com/386612/yt-lite")
                        .font(.caption)
                        .foregroundColor(.gray)
                    Image(systemName: "arrow.up.right.square")
                        .font(.caption)
                        .foregroundColor(.gray)
                }
            }
            NavigationLink(L("ライセンス")) { SettingsLicensePage(sheet: self) }
            Text(verbatim: L("データ取得・再生ともInnerTube（非公式）を使う軽量クライアントです。YouTube / Google とは無関係の非公式アプリです。本体コードはMIT License、第三者データの出典はリポジトリのTHIRD_PARTY_NOTICES.mdを参照。"))
                .font(.caption)
                .foregroundColor(.gray)
        }
    }

    /// 固定リリースのapps.json（SideStore/AltStoreソースと
    /// 同じもの）を取り、ビルド番号（CIのrun_number）で
    /// 現在版と比較する。版形式は0.4.<run_number>なので
    /// ビルド番号の大小がそのまま新旧になる
    private func checkForUpdate() {
        guard !updateChecking else { return }
        updateChecking = true
        updateMessage = L("確認中…")
        updateAvailable = false
        Task { @MainActor in
            defer { updateChecking = false }
            guard let url = URL(string:
                "https://github.com/386612/yt-lite/releases/download/ytlite-latest/apps.json")
            else {
                updateMessage = L("更新を確認できませんでした。")
                return
            }
            var request = AppNetwork.request(url: url)
            // 固定リリースの上書き公開を古いキャッシュで
            // 見逃さないよう、毎回取り直す
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.timeoutInterval = 15
            guard let (data, response) = try? await
                    AppNetwork.data(for: request),
                  (response as? HTTPURLResponse)?.statusCode == 200,
                  let json = (try? JSONSerialization
                    .jsonObject(with: data)) as? [String: Any],
                  let apps = json["apps"] as? [[String: Any]],
                  let app = apps.first,
                  let versions = app["versions"]
                    as? [[String: Any]],
                  let latest = versions.first,
                  let latestVersion = latest["version"] as? String
            else {
                updateMessage = L("更新を確認できませんでした。")
                return
            }
            let currentBuild = Int(Bundle.main
                .infoDictionary?["CFBundleVersion"]
                as? String ?? "")
            let latestBuild = Int(latest["buildVersion"]
                as? String ?? "")
            let isNewer: Bool
            if let currentBuild, let latestBuild {
                isNewer = latestBuild > currentBuild
            } else {
                // ビルド番号が読めない場合は版の数値比較
                let current = (Bundle.main
                    .infoDictionary?["CFBundleShortVersionString"]
                    as? String ?? "0")
                    .split(separator: ".").map { Int($0) ?? 0 }
                let newest = latestVersion
                    .split(separator: ".").map { Int($0) ?? 0 }
                let count = max(current.count, newest.count)
                let paddedCurrent = current
                    + Array(repeating: 0,
                            count: count - current.count)
                let paddedNewest = newest
                    + Array(repeating: 0,
                            count: count - newest.count)
                isNewer = paddedCurrent
                    .lexicographicallyPrecedes(paddedNewest)
            }
            updateAvailable = isNewer
            updateMessage = isNewer
                ? Lf("新しいバージョン %@ があります。",
                     "\(latestVersion)")
                : L("最新です。")
        }
    }

    fileprivate var licensePage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(verbatim: L("本体コード（MIT License）"))
                    .font(.headline)
                Text(verbatim: Self.mitLicenseText)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                Text(verbatim: L("第三者データ・出典"))
                    .font(.headline)
                Text(verbatim: L("DeArrow / SponsorBlockのデータはCC BY-NC-SA 4.0で、商用利用はできません。歌詞・動画・音楽・サムネイル等の権利は各権利者に帰属します。Music再生画面の「膜」はNCS4JS（androidprod、MIT License）の方式を移植したものです。Flow（GPL-3.0）は方式・定義値の参考のみで、コードは移植していません。YouTube / Googleとは無関係の非公式アプリです。"))
                    .font(.caption)
                    .textSelection(.enabled)
                Button(L("LICENSEをGitHubで開く")) {
                    if let url = URL(string:
                        "https://github.com/386612/yt-lite/blob/main/LICENSE") {
                        openURL(url)
                    }
                }
                Button(L("THIRD_PARTY_NOTICES.mdをGitHubで開く")) {
                    if let url = URL(string:
                        "https://github.com/386612/yt-lite/blob/main/THIRD_PARTY_NOTICES.md") {
                        openURL(url)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
        }
        .ytSheetContentWidth()
        .ytSheetInnerBackground()
        .navigationTitle(LK("ライセンス"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(YTColor.background, for: .navigationBar)
    }

    private static let mitLicenseText = """
        MIT License

        Copyright (c) 2026 386612

        Permission is hereby granted, free of charge, to any person obtaining a copy
        of this software and associated documentation files (the "Software"), to deal
        in the Software without restriction, including without limitation the rights
        to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
        copies of the Software, and to permit persons to whom the Software is
        furnished to do so, subject to the following conditions:

        The above copyright notice and this permission notice shall be included in all
        copies or substantial portions of the Software.

        THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
        IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
        FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
        AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
        LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
        OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
        SOFTWARE.

        Note: This license covers the source code in this repository only. It does
        not grant any rights to third-party data or content obtained through the
        app (for example DeArrow / SponsorBlock data, song lyrics, videos, music,
        thumbnails, or trademarks). See THIRD_PARTY_NOTICES.md.
        """

    // MARK: アカウント（Googleログイン、デバイスコード方式）

    private var tokenExpiryText: String {
        let remaining = Settings.oauthTokenExpiry
            .timeIntervalSinceNow
        if remaining <= 0 { return L("期限切れ（次回更新）") }
        let hours = Int(remaining / 3600)
        if hours >= 1 { return Lf("あと%@時間", "\(hours)") }
        return Lf("あと%@分", "\(max(1, Int(remaining / 60)))")
    }

    /// アカウント（案A）。1セクションに2方式を並べる。
    /// 最終的にはどちらのログインだけでも全部使える形にする
    @ViewBuilder
    private var accountSection: some View {
        Section {
            if oauthLoggedIn || cookieLoggedIn {
                HStack(spacing: 14) {
                    ZStack {
                        Circle().fill(YTColor.surface)
                        CachedImage(url: accountInfo?.avatarURL
                                        ?? URL(string: Settings.accountAvatarURL),
                                    maxPixelSize: 168, fadesIn: false)
                            .scaledToFill()
                    }
                    .frame(width: 48, height: 48)
                    .clipShape(Circle())
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(verbatim: accountInfo?.name ?? L("アカウント"))
                                .font(.headline)
                            if let handle = accountInfo?.handle {
                                Text(verbatim: handle)
                                    .font(.subheadline)
                                    .foregroundColor(.gray)
                            }
                        }
                        HStack(spacing: 5) {
                            PulsingDot()
                            Text(verbatim: L("ログイン済み"))
                        }
                        .font(.caption)
                        .foregroundColor(.green)
                    }
                }
                .padding(.vertical, 4)
            }
            // デバイスコード行
            if let deviceCode {
                Text(verbatim: Lf("ブラウザで %@ を開き、下のコードを入力してください。", "\(deviceCode.verificationURL)"))
                    .font(.caption)
                    .foregroundColor(.gray)
                Text(deviceCode.userCode)
                    .font(.system(size: 34, weight: .bold, design: .monospaced))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                    .textSelection(.enabled)
                Button(L("コードをコピー")) {
                    UIPasteboard.general.string = deviceCode.userCode
                }
                Button(L("ブラウザで開く")) {
                    if let url = URL(string: deviceCode.verificationURL) {
                        openURL(url)
                    }
                }
                HStack(spacing: 10) {
                    ProgressView()
                    Text(verbatim: L("入力を待っています…"))
                        .font(.caption)
                        .foregroundColor(.gray)
                }
                Button(L("キャンセル"), role: .destructive) {
                    cancelDeviceLogin()
                }
            } else {
                HStack {
                    Text(verbatim: L("デバイスコード"))
                    Spacer()
                    if oauthLoggedIn {
                        Button(L("ログアウト"),
                               role: .destructive) {
                            OAuth.logout()
                            oauthLoggedIn = false
                            // 旧アカウントを消し、残りの
                            // 方式でログイン中なら取り直す
                            refreshAccountInfo(clearFirst: true)
                            onChange()
                        }
                    } else {
                        Button(L("ログイン")) {
                            startDeviceLogin()
                        }
                        // コード取得中（deviceCode未着）の
                        // 二重起動を防ぐ
                        .disabled(loginTask != nil)
                    }
                }
                if oauthLoggedIn {
                    LabeledContent(LK("トークン期限"),
                                   value: tokenExpiryText)
                }
            }
            // Cookie行
            HStack {
                Text(verbatim: L("Cookie"))
                Spacer()
                if cookieLoggedIn {
                    Button(L("ログアウト"),
                           role: .destructive) {
                        CookieAuth.logout()
                        cookieLoggedIn = false
                        // アバターURLも含め旧アカウントを
                        // 消し、残りの方式があれば取り直す
                        refreshAccountInfo(clearFirst: true)
                        onChange()
                    }
                } else {
                    Button(L("ログイン")) {
                        showCookieLogin = true
                    }
                }
            }
            if cookieLoggedIn, let expiry = CookieAuth.expiryDate {
                LabeledContent(LK("Cookie期限"),
                               value: expiry.formatted(
                                date: .abbreviated,
                                time: .omitted))
            }
            if let loginError {
                Text(loginError)
                    .font(.caption)
                    .foregroundColor(.red)
            }
        } header: {
            infoHeader(L("アカウント"), L("ログイン方法はデバイスコードとCookieの2つ。どちらか片方だけでも使えます。両方ログイン中はCookieを優先し、失敗したらデバイスコードへ切り替えます。再生はどちらでもゲスト取得のままです。"))
        }
    }

    private func startDeviceLogin() {
        // 二重起動防止（ボタン無効化と合わせて二重に守る）
        guard loginTask == nil else { return }
        loginError = nil
        loginGeneration += 1
        let generation = loginGeneration
        loginTask = Task { @MainActor in
            defer {
                // 自分の世代の時だけ後始末する。キャンセル後に
                // 始めた新しいTaskを旧Taskが消さない
                if generation == loginGeneration {
                    loginTask = nil
                }
            }
            do {
                let code = try await OAuth.requestDeviceCode()
                guard generation == loginGeneration,
                      !Task.isCancelled else { return }
                deviceCode = code
                try await OAuth.pollForToken(code)
                guard generation == loginGeneration,
                      !Task.isCancelled else { return }
                deviceCode = nil
                oauthLoggedIn = true
                // 旧アカウント表示を消して取り直す
                refreshAccountInfo(clearFirst: true)
                onChange()
            } catch is CancellationError {
                if generation == loginGeneration {
                    deviceCode = nil
                }
            } catch {
                guard generation == loginGeneration else {
                    return
                }
                deviceCode = nil
                if !Task.isCancelled {
                    // オフライン時は生のエラー文ではなく
                    // オフライン表示の文面にする
                    let urlCode = (error as? URLError)?.code
                    if Settings.offlineModeEnabled {
                        loginError = L("オフラインモードです")
                    } else if urlCode == .notConnectedToInternet
                        || urlCode == .dataNotAllowed
                        || urlCode == .internationalRoamingOff
                        || urlCode == .networkConnectionLost {
                        loginError = L("オフラインです")
                    } else {
                        loginError = (error as? LocalizedError)?
                            .errorDescription
                            ?? error.localizedDescription
                    }
                }
            }
        }
    }
}


/// 設定の各ページ。遷移先に計算プロパティの
/// `some View`を直接渡すと、設定トップ表示時に
/// 全ページ分の型メタデータを一度に解決して
/// スタックが溢れる（0.4.987で実機クラッシュ）。
/// 具体的なstructで受けて型を構造体名1つに潰す。
/// 中身は従来ページそのままで、見た目・保存先は
/// 不変。sheetは値コピーだが、@State／@AppStorage
/// の保存場所は元のものを指すため、ページ内の
/// 切替・保存は従来通り親へ反映される。
private struct SettingsAccountPage: View {
    let sheet: SettingsSheetView
    var body: some View { sheet.accountPage }
}

private struct SettingsPlaybackPage: View {
    let sheet: SettingsSheetView
    var body: some View { sheet.playbackPage }
}

private struct SettingsDisplayPage: View {
    let sheet: SettingsSheetView
    var body: some View { sheet.displayPage }
}


private struct SettingsMusicPage: View {
    let sheet: SettingsSheetView
    var body: some View { sheet.musicPage }
}

private struct SettingsWidgetPage: View {
    let sheet: SettingsSheetView
    var body: some View { sheet.widgetPage }
}

private struct SettingsOtherPage: View {
    let sheet: SettingsSheetView
    var body: some View { sheet.otherPage }
}

private struct SettingsDiagnosticsPage: View {
    let sheet: SettingsSheetView
    @State private var revision = 0
    var body: some View {
        sheet.diagnosticsPage(revision: $revision)
    }
}

private struct SettingsLinkedPlaylistsPage: View {
    let sheet: SettingsSheetView
    var body: some View { sheet.linkedPlaylistsPage }
}

private struct SettingsExperimentPage: View {
    let sheet: SettingsSheetView
    var body: some View { sheet.experimentPage }
}

private struct SettingsNetworkPage: View {
    let sheet: SettingsSheetView
    @State private var revision = 0
    var body: some View {
        sheet.networkPage(revision: $revision)
    }
}

private struct SettingsLicensePage: View {
    let sheet: SettingsSheetView
    var body: some View { sheet.licensePage }
}

/// 歌詞提供元の取得順・有効/無効。編集ボタンでドラッグ
/// 並び替え、トグルで有効/無効。変更は即保存され、
/// 取得済みの歌詞キャッシュは次に歌詞を開いた時に捨てて
/// 取り直す（MusicView側で設定の署名を見ている）
struct LyricsProviderSettingsView: View {
    @State private var showInfo = false
    @State private var infoProvider: LyricsProvider?
    @State private var providers = Settings.lyricsProviderOrder
    @State private var disabled = Settings.disabledLyricsProviders

    var body: some View {
        List {
            Section {
                ForEach(providers) { provider in
                    Toggle(isOn: enabledBinding(provider)) {
                        HStack(spacing: 2) {
                            VStack(alignment: .leading,
                                   spacing: 2) {
                                Text(provider.displayName)
                                    .foregroundColor(
                                        disabled.contains(provider)
                                            ? .gray
                                            : YTColor.primaryText)
                                Text(provider.detail)
                                    .font(.caption)
                                    .foregroundColor(.gray)
                            }
                            Spacer()
                            SettingsInfoButton {
                                infoProvider = provider
                            }
                        }
                    }
                }
                .onMove { source, destination in
                    providers.move(fromOffsets: source,
                                   toOffset: destination)
                    Settings.lyricsProviderOrder = providers
                }
            } header: {
                HStack(spacing: 2) {
                    Text(verbatim: L("歌詞の取得順"))
                    SettingsInfoButton { showInfo = true }
                }
            }
            Section {
                Button(L("デフォルトに戻す")) {
                    Settings.resetLyricsProviders()
                    providers = Settings.lyricsProviderOrder
                    disabled = Settings.disabledLyricsProviders
                }
            }
        }
        .frame(maxWidth: 393)
        .frame(maxWidth: .infinity)
        .scrollContentBackground(.hidden)
        .listRowBackground(YTColor.surface)
        .ytSheetInnerBackground()
        .tint(YTColor.blue)
        .navigationTitle(LK("歌詞の取得順"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(YTColor.background, for: .navigationBar)
        .sheet(isPresented: $showInfo) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text(verbatim: L("歌詞の取得順"))
                            .font(.headline)
                            .foregroundColor(YTColor.primaryText)
                        Spacer()
                        Button(L("閉じる")) { showInfo = false }
                            .font(.subheadline.weight(.semibold))
                    }
                    Text(verbatim: L("上から順に取得する。同期歌詞が見つかればプレーン（同期なし）より優先し、同種内では上の提供元を採用する。OFFの提供元は取得しない。"))
                        .font(.subheadline)
                        .foregroundColor(YTColor.secondaryText)
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .ytSheetContentWidth()
            .presentationDetents([.medium, .large])
            .ytSheetBackground()
        }
        .sheet(item: $infoProvider) { provider in
            LyricsProviderInfoSheet(provider: provider) {
                infoProvider = nil
            }
            .ytSheetContentWidth()
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                EditButton()
                    .foregroundColor(YTColor.primaryText)
            }
        }
    }

    private func enabledBinding(
        _ provider: LyricsProvider) -> Binding<Bool> {
        Binding(
            get: { !disabled.contains(provider) },
            set: { enabled in
                if enabled {
                    disabled.remove(provider)
                } else {
                    disabled.insert(provider)
                }
                Settings.disabledLyricsProviders = disabled
            })
    }
}

/// Cookieログイン用Web画面。ログイン完了でyoutube.comへ
/// 戻ったらCookieを保存して閉じる。手動の完了ボタンも置く
private final class CookieLoginModel: ObservableObject {
    weak var webView: WKWebView?
    // 完了は手動／自動どちらでも1回だけ
    private var finished = false
    // Cookie確認中の連打防止
    @Published var isChecking = false
    // 未ログインで「完了」を押した時のフィードバック
    @Published var message: String?

    var isFinished: Bool { finished }

    /// 完了を確定させる。既に確定済みならfalse
    func claimFinish() -> Bool {
        guard !finished else { return false }
        finished = true
        return true
    }

    func finish(onDone: @escaping () -> Void) {
        guard !finished, !isChecking else { return }
        guard let webView else {
            message = L("まだログインできていません。ログインしてから完了を押してください。")
            return
        }
        isChecking = true
        message = nil
        webView.configuration.websiteDataStore
            .httpCookieStore.getAllCookies { [weak self] cookies in
                guard let self else { return }
                self.isChecking = false
                guard !self.finished else { return }
                if CookieAuth.save(from: cookies) {
                    if self.claimFinish() { onDone() }
                } else if cookies.contains(where: {
                    $0.name == "SID" && !$0.value.isEmpty
                }), let url = URL(
                    string: "https://www.youtube.com/") {
                    // Google側はログイン済みだが
                    // youtube.com側のCookieがまだ無い。
                    // 開いて付けさせ、自動完了に任せる
                    // （サインイン画面は失わない）
                    self.message =
                        L("ログインを確認しています…")
                    webView.load(URLRequest(url: url))
                } else {
                    // 未ログイン。遷移せずフィードバックだけ出す
                    self.message =
                        L("まだログインできていません。ログインしてから完了を押してください。")
                }
            }
    }
}

private struct CookieLoginView: View {
    var onDone: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.verticalSizeClass)
    private var verticalSizeClass
    @StateObject private var model = CookieLoginModel()

    var body: some View {
        NavigationStack {
            CookieLoginWebView(
                model: model,
                // 横画面は393pt幅のまま中身だけ少し
                // 縮小して窮屈さを和らげる（縦は等倍）
                compactHeight: verticalSizeClass == .compact,
                onLoggedIn: onDone)
                .ignoresSafeArea(edges: .bottom)
                .navigationTitle(LK("Cookieでログイン"))
                .navigationBarTitleDisplayMode(.inline)
                .safeAreaInset(edge: .bottom) {
                    if let message = model.message {
                        Text(message)
                            .font(.caption)
                            .foregroundColor(YTColor.primaryText)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .frame(maxWidth: .infinity)
                            .background(YTColor.surface)
                    }
                }
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(L("キャンセル")) { dismiss() }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button(L("完了")) {
                            model.finish(onDone: onDone)
                        }
                        .disabled(model.isChecking)
                    }
                }
        }
    }
}

private struct CookieLoginWebView: UIViewRepresentable {
    var model: CookieLoginModel
    var compactHeight: Bool
    var onLoggedIn: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(model: model, onLoggedIn: onLoggedIn)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        // 非永続ストア。保存するのはCookieAuth側だけ
        config.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: .zero,
                             configuration: config)
        view.navigationDelegate = context.coordinator
        // Googleの埋め込みWebView拒否を避けるため
        // SafariのUAを名乗る
        // 旧実装と同じデスクトップUA（iPhone UAだと
        // youtube.com側のCookieが揃わないことがある）
        view.customUserAgent =
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7)"
            + " AppleWebKit/605.1.15 (KHTML, like Gecko)"
            + " Version/17.4 Safari/605.1.15"
        view.pageZoom = compactHeight ? 0.85 : 1
        model.webView = view
        if let url = URL(string:
            "https://www.youtube.com/signin"
            + "?action_handle_signin=true&app=desktop&hl=ja"
            + "&next=https%3A%2F%2Fwww.youtube.com%2F") {
            view.load(URLRequest(url: url))
        }
        return view
    }

    func updateUIView(_ view: WKWebView,
                      context: Context) {
        let zoom: CGFloat = compactHeight ? 0.85 : 1
        if view.pageZoom != zoom {
            view.pageZoom = zoom
        }
    }

    final class Coordinator: NSObject,
        WKNavigationDelegate {
        var model: CookieLoginModel
        var onLoggedIn: () -> Void
        // Cookie確認中か。didFinishが連続しても
        // 非同期確認を多重に走らせない（同期的に立てる）
        private var checking = false
        private var movedToYouTube = false

        init(model: CookieLoginModel,
             onLoggedIn: @escaping () -> Void) {
            self.model = model
            self.onLoggedIn = onLoggedIn
        }

        func webView(_ webView: WKWebView,
                     didFinish navigation: WKNavigation!) {
            guard !model.isFinished, !checking else { return }
            checking = true
            let host = webView.url?.host ?? ""
            webView.configuration.websiteDataStore
                .httpCookieStore.getAllCookies { cookies in
                    self.checking = false
                    guard !self.model.isFinished else { return }
                    if host.contains("youtube.com") {
                        guard CookieAuth.save(from: cookies)
                        else { return }
                        // 手動完了と競合しても1回だけ
                        if self.model.claimFinish() {
                            self.onLoggedIn()
                        }
                    } else if !self.movedToYouTube,
                              cookies.contains(where: {
                                  $0.name == "SID"
                                      && !$0.value.isEmpty
                              }),
                              let url = URL(string:
                                  "https://www.youtube.com/") {
                        // Google側ログイン完了。youtube.comを
                        // 開いてLOGIN_INFO等を付けさせる
                        self.movedToYouTube = true
                        webView.load(URLRequest(url: url))
                    }
                }
        }
    }
}
