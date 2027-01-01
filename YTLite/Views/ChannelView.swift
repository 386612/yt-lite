import SwiftUI
import UIKit

/// チャンネルページ：バナー＋アイコン＋名前＋登録者数＋タブ（ホーム/動画/ショート/ライブ/再生リスト）
struct ChannelView: View {
    let channelID: String
    @Binding var path: [Route]
    @EnvironmentObject private var session: PlaybackSession
    @Environment(\.ytCustomTabBarBottomInset)
    private var tabBarBottomInset
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    /// 横画面か。ヘッダーが画面高を埋めて動画が見えなく
    /// なるため、バナー・アバター等を小さくする
    private var isLandscape: Bool {
        verticalSizeClass == .compact
    }

    @State private var channel: ChannelItem?
    @State private var selectedTab: ChannelTab = .videos
    @State private var videos: [VideoItem] = []
    @State private var playlists: [PlaylistItem] = []
    /// ホームタブのセクション棚（取れない場合は動画一覧表示）
    @State private var sections: [ChannelHomeSection] = []
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var isSubscribed = false
    /// ユーザーが登録ボタンを操作したら、後から届く状態照合で上書きしない
    @State private var subscribeTouched = false
    @State private var actionBusy = false
    @State private var alertMessage: String?

    private let api = InnerTubeData()
    @State private var continuation: String?
    /// 再生リストタブ専用の続きトークン待ち行列と、
    /// 使用済みトークン（同じ続きを繰り返し辿らないため）
    @State private var playlistContinuations: [String] = []
    @State private var seenContinuationTokens: Set<String> = []
    @State private var isLoadingMore = false
    /// タブ切替・再読み込みの世代。古い取得が後から
    /// 届いて今のタブの一覧を上書きしないようにする
    @State private var loadGeneration = 0
    /// タブごとの取得済み一覧（ライブ以外）。タブを切り替えて
    /// 戻った時に取り直さない。ライブは状態が変わるため保持せず、
    /// 開くたび取得する
    private struct TabCache {
        var videos: [VideoItem] = []
        var playlists: [PlaylistItem] = []
        var sections: [ChannelHomeSection] = []
        var continuation: String?
        var playlistContinuations: [String] = []
        var seenContinuationTokens: Set<String> = []
    }
    @State private var tabCaches: [ChannelTab: TabCache] = [:]
    /// 取得に成功したタブ。取得中・失敗したタブの一覧
    /// （空のまま）を「取得済み」として保持しないための印
    @State private var loadedTabs: Set<ChannelTab> = []
    /// プロフィール＋タブ行の一体畳み用（共通部品）。
    /// 境目はタブ行と一覧の間で、プル時は一覧だけ
    /// 下がり、くるくるがタブと動画の間に出る
    // 購読するとスクロール量の変化で一覧全体が
    // 再評価されるため、保持だけして購読しない
    @State private var headerState =
        CollapsingHeaderState()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let channel {
                ZStack(alignment: .topLeading) {
                ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        // ヘッダーを重ねるための余白。スクロール時は
                        // ヘッダーと一覧が同じ一枚として動く
                        CollapsingHeaderSpacer(state: headerState)
                            .id("channel-top")
                        tabContent
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                // 一覧が短くてもプル更新できるよう、常に
                // バウンスさせる。containerRelativeFrameで
                // 高さを固定すると、スクロール範囲自体が
                // 表示領域分に制限されてスクロールできない
                .scrollBounceBehavior(.always)
                // プル更新は自前判定。スピナーは境目に出る
                .collapsingHeaderScroll(headerState) {
                    await refresh()
                }
                .onChange(of: selectedTab) { _, _ in
                    proxy.scrollTo("channel-top", anchor: .top)
                }
                }
                channelHeader(channel)
                }
            } else if isLoading {
                channelHeaderSkeleton
                Spacer(minLength: 0)
            } else if let errorMessage {
                ErrorStateView(message: errorMessage) {
                    Task { await load(tab: selectedTab) }
                }
                .padding(.top, 80)
                Spacer(minLength: 0)
            }
        }
        .background(YTColor.background)
        // 本家同様、上部にすりガラスのヘッダーバーを置く。
        // safeAreaInsetで浮かせるため、バナーはバーの下から
        // 始まり、スクロール時はバーの下を透けて通る。
        // 高さ・質感はホーム／登録チャンネル共通ヘッダー
        // （YTLogoSearchBar＋YTFrostedBackground）に合わせる。
        // 戻るボタンは自前で置く。ホーム等から開いた時は
        // システムの戻るボタンになり、iOS 26では既存デザインでも
        // Liquid Glassのまま戻らず、スライドで閉じる（インタラクティブ
        // pop）時にガラスのモーフィングでボタンがガタついていた。
        // 自前ボタンならページと一緒に滑らかにスライドする。
        // 動画ページ側の自前スタック（RoutePage）でも同じバーが
        // 1つだけ出るよう、ここに集約する
        .safeAreaInset(edge: .top, spacing: 0) {
            headerBar
                .background {
                    YTFrostedBackground()
                        .ignoresSafeArea(edges: [.top, .leading, .trailing])
                }
        }
        .toolbar(.hidden, for: .navigationBar)
        .navigationBarBackButtonHidden(true)
        // 戻るボタンを隠すとスライドで閉じるジェスチャーも
        // 無効化されるため、UIKit側で再度有効にする
        .background(InteractivePopEnabler())
        .task { await load(tab: .videos) }
        .alert("YTLite", isPresented: Binding(
            get: { alertMessage != nil },
            set: { if !$0 { alertMessage = nil } }
        )) {
            Button("OK", role: .cancel) { alertMessage = nil }
        } message: {
            Text(alertMessage ?? "")
        }
    }

    /// すりガラスヘッダーバー。左に戻る矢印だけを置き、
    /// 右側要素は増やさない。高さ41ptは共通ヘッダー
    /// （上下8pt余白＋title3の行高約25pt）に合わせた値で、
    /// 矢印の中心は左から28pt・バー上端から20.5ptに来る
    /// （従来のバナー上ボタンの中心位置と同じ）
    private var headerBar: some View {
        HStack(spacing: 0) {
            backButton
            Spacer(minLength: 0)
        }
        .padding(.leading, 10)
        .frame(height: 41)
    }

    /// ヘッダーバー左の戻る矢印。バー自体がすりガラス
    /// なので円は敷かず、共通ヘッダーの虫眼鏡と同じく
    /// 素のアイコンにする。色はテーマ追従（バナー上の
    /// 白固定だとライトテーマで見えなくなるため）
    private var backButton: some View {
        Button {
            if !path.isEmpty { path.removeLast() }
        } label: {
            Image(systemName: "chevron.left")
                .font(.system(size: 16, weight: .semibold))
                // シェブロンは字形の重心が右寄りのため、
                // 当たり判定の中心に合って見えるよう少し左へ寄せる
                .offset(x: -1)
                .foregroundColor(YTColor.primaryText)
                .frame(width: 36, height: 36)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(L("戻る"))
    }

    /// 読み込み中のヘッダースケルトン。実物
    /// （collapsibleHeader）と同じ寸法で高さを確保し、
    /// 取得完了時の跳ねを無くす
    private var channelHeaderSkeleton: some View {
        VStack(alignment: .leading,
               spacing: isLandscape ? 6 : 10) {
            Rectangle()
                .fill(YTColor.placeholder)
                .frame(height: isLandscape ? 36 : 90)
                .frame(maxWidth: .infinity)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .padding(.horizontal, 12)
            HStack(alignment: .top, spacing: 14) {
                Circle()
                    .fill(YTColor.placeholder)
                    .frame(width: isLandscape ? 44 : 72,
                           height: isLandscape ? 44 : 72)
                VStack(alignment: .leading, spacing: 8) {
                    RoundedRectangle(cornerRadius: 4)
                        .fill(YTColor.placeholder)
                        .frame(width: 160, height: 20)
                    RoundedRectangle(cornerRadius: 4)
                        .fill(YTColor.placeholder)
                        .frame(width: 110, height: 12)
                    RoundedRectangle(cornerRadius: 4)
                        .fill(YTColor.placeholder)
                        .frame(width: 140, height: 12)
                }
                .padding(.top, 4)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            // 説明文（実物は横1行・縦2行）の分も確保し、
            // 取得完了時にヘッダーが伸びないようにする
            VStack(alignment: .leading, spacing: 4) {
                RoundedRectangle(cornerRadius: 4)
                    .fill(YTColor.placeholder)
                    .frame(height: 14)
                    .frame(maxWidth: .infinity,
                           alignment: .leading)
                if !isLandscape {
                    RoundedRectangle(cornerRadius: 4)
                        .fill(YTColor.placeholder)
                        .frame(width: 180, height: 14)
                }
            }
            .padding(.horizontal, 12)
            RoundedRectangle(cornerRadius: 20)
                .fill(YTColor.placeholder)
                .frame(height: 38)
                .frame(maxWidth: isLandscape ? 280 : .infinity,
                       alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.bottom, isLandscape ? 8 : 10)
        }
    }

    /// プロフィール＋タブ行を一体のヘッダーとして畳む。
    /// 境目はタブ行と一覧の間で、スクロール時は全体が
    /// 上へずれながら高さが縮み、チップもプロフィールと
    /// 同じく畳み切って消える（登録タブのアバター行＋
    /// チップ行と同じ処理）。プル時は畳み量0のため
    /// ヘッダーは半分追従し、境目が開く
    private func channelHeader(_ channel: ChannelItem) -> some View {
        CollapsingHeader(state: headerState) {
            VStack(alignment: .leading, spacing: 0) {
                collapsibleHeader(channel)
                tabRow
            }
        }
    }

    /// バナー〜登録ボタン。内側は自然な高さのまま固定し、
    /// 畳みはchannelHeader側で一体に行う
    private func collapsibleHeader(_ channel: ChannelItem) -> some View {
        VStack(alignment: .leading,
               spacing: isLandscape ? 6 : 10) {
            // バナー（AsyncImageのfillは画像の実寸で横に広がり、
            // ページ全体が画面幅を超えて左右が切れるため固定枠＋オーバーレイ）
            Rectangle()
                .fill(YTColor.placeholder)
                .frame(height: isLandscape ? 36 : 90)
                .frame(maxWidth: .infinity)
                .overlay {
                    CachedImage(url: channel.bannerURL)
                }
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .padding(.horizontal, 12)

            HStack(alignment: .top, spacing: 14) {
                AvatarView(url: channel.avatarURL,
                           size: isLandscape ? 44 : 72,
                           channelID: channel.id)

                VStack(alignment: .leading, spacing: 3) {
                    Text(channel.title)
                        .font(isLandscape
                              ? .headline.bold() : .title3.bold())
                        .foregroundColor(YTColor.primaryText)
                        .lineLimit(2)
                    if let handle = channel.customURL {
                        Text(handle.hasPrefix("@") ? handle : "@" + handle)
                            .font(.caption)
                            .foregroundColor(YTColor.secondaryText)
                    }
                    HStack(spacing: 6) {
                        if let subs = Format.normalizeCountText(channel.subscriberText) {
                            Text(subs)
                        }
                        if let countText = channel.videoCountText {
                            Text("• \(countText)")
                        }
                    }
                    .font(.caption)
                    .foregroundColor(YTColor.secondaryText)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)

            if !channel.descriptionText.isEmpty {
                Text(channel.descriptionText)
                    .font(.footnote)
                    .foregroundColor(YTColor.secondaryText)
                    .lineLimit(isLandscape ? 1 : 2)
                    .padding(.horizontal, 12)
            }

            SubscribeButton(isSubscribed: isSubscribed,
                            isBusy: actionBusy,
                            fullWidth: true) {
                Task { await toggleSubscribe() }
            }
            // 横画面で全幅の横長ボタンにしない
            .frame(maxWidth: isLandscape ? 280 : .infinity,
                   alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.bottom, isLandscape ? 8 : 10)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    /// タブ行（プロフィールと一体で畳み切って消える）
    private var tabRow: some View {
        VStack(alignment: .leading, spacing: 0) {
            // タブ（公式の ホーム/動画/ショート/ライブ/再生リスト）
            // 当たり判定は文字の大きさだけだと押しにくく、真下の
            // 動画を押してしまうため、見た目の間隔は保ったまま
            // 上下左右へ広げる（左右8ptずつ＋間隔6ptで従来の22pt）
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(ChannelTab.allCases, id: \.self) { tab in
                        Button {
                            switchTab(tab)
                        } label: {
                            Text(verbatim: L(tab.rawValue))
                                .font(.subheadline.bold())
                                .foregroundColor(tab == selectedTab
                                                 ? YTColor.primaryText
                                                 : YTColor.secondaryText)
                                .padding(.horizontal, 8)
                                .padding(.top, 12)
                                .padding(.bottom, 8)
                                .contentShape(Rectangle())
                                .overlay(alignment: .bottom) {
                                    if tab == selectedTab {
                                        Rectangle().fill(YTColor.primaryText)
                                            .frame(height: 2)
                                            .padding(.horizontal, 8)
                                    }
                                }
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 4)
            }
            Divider().background(YTColor.divider)
        }
    }

    @ViewBuilder
    private var tabContent: some View {
        if isLoading && videos.isEmpty && playlists.isEmpty {
            ProgressView().tint(YTColor.primaryText)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 40)
        } else if selectedTab == .home && !sections.isEmpty {
            homeSections
        } else if selectedTab == .playlists {
            if playlists.isEmpty {
                if playlistContinuations.isEmpty {
                    emptyText(L("再生リストがありません"))
                } else {
                    // 初回ページに項目が無く続きだけある形。
                    // 空表示で止めず続きを取りに行く
                    ProgressView().tint(YTColor.primaryText)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 40)
                        .onAppear {
                            Task { await loadMore() }
                        }
                }
            } else {
                LazyVStack(spacing: 14) {
                    ForEach(playlists) { playlist in
                        PlaylistRowView(playlist: playlist)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                path.append(.playlist(id: playlist.id,
                                                      title: playlist.title,
                                                      removable: false))
                            }
                            .onAppear {
                                if playlist.id == playlists.last?.id {
                                    Task { await loadMore() }
                                }
                            }
                    }
                    if isLoadingMore {
                        ProgressView().tint(YTColor.primaryText)
                            .padding(.vertical, 12)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 12)
                .padding(.bottom, 12 + tabBarBottomInset)
            }
        } else if selectedTab == .shorts {
            if videos.isEmpty {
                if continuation == nil {
                    emptyText(L("ショートがありません"))
                } else {
                    // 初回ページに項目が無く続きだけある形。
                    // 空表示で止めず続きを取りに行く
                    // （再生リストタブと同じ扱い）
                    ProgressView().tint(YTColor.primaryText)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 40)
                        .onAppear {
                            Task { await loadMore() }
                        }
                }
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 140),
                                         spacing: 4, alignment: .top)],
                          spacing: 4) {
                    ForEach(videos) { short in
                        ZStack(alignment: .bottomLeading) {
                            Rectangle()
                                .fill(YTColor.placeholder)
                                .aspectRatio(9.0 / 16.0, contentMode: .fit)
                                .overlay {
                                    CachedImage(url: short.thumbnailURL, maxPixelSize: 640)
                                }
                                .clipped()
                                .cornerRadius(8)
                                .overlay(alignment: .topLeading) {
                                    if short.isMembersOnly {
                                        MembersOnlyBadge(padding: 4)
                                    }
                                }
                            if let views = Format.normalizeViewCountText(short.viewCountText) {
                                Text(views)
                                    .font(.caption2.bold())
                                    .foregroundColor(YTColor.primaryText)
                                    .shadow(color: .black, radius: 2)
                                    .padding(6)
                            }
                        }
                        .contentShape(Rectangle())
                        .onTapGesture { session.open(short) }
                        .onAppear {
                            // 末尾2行以内で続きを先読みする
                            // （他タブと違い追加読み込みが
                            // 発火していなかった）。enumerated
                            // 配列は描画のたびに作り直しになる
                            // ため、末尾6件のID照合で判定する
                            if videos.suffix(6).contains(
                                where: { $0.id == short.id }) {
                                Task { await loadMore() }
                            }
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.top, 12)
                if isLoadingMore {
                    ProgressView().tint(YTColor.primaryText)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                }
                Color.clear.frame(height: 8 + tabBarBottomInset)
            }
        } else {
            if videos.isEmpty {
                emptyText(L("動画がありません"))
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 320),
                                             spacing: 12, alignment: .top)],
                          spacing: 6) {
                    ForEach(videos) { video in
                        VideoCardView(
                            video: video,
                            onVideoTap: { session.open(video) },
                            onLiveVideoTap: { session.open($0) })
                            .onAppear {
                                if video.id == videos.last?.id {
                                    Task { await loadMore() }
                                }
                            }
                    }
                    if isLoadingMore {
                        ProgressView().tint(YTColor.primaryText).padding(.vertical, 12)
                    }
                }
                // タブ直下に動画が張り付くと誤タップするため少し空ける
                .padding(.top, 12)
                .padding(.bottom, 16 + tabBarBottomInset)
            }
        }
    }

    /// ホームタブのセクション棚。公式と同じく、棚ごとに
    /// 横スクロールで並べる
    private var homeSections: some View {
        LazyVStack(alignment: .leading, spacing: 24) {
            ForEach(sections) { section in
                VStack(alignment: .leading, spacing: 10) {
                    Text(section.title)
                        .font(.headline)
                        .foregroundColor(YTColor.primaryText)
                        .padding(.horizontal, 12)
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(alignment: .top, spacing: 12) {
                            ForEach(section.videos) { video in
                                homeVideoCard(video)
                            }
                            ForEach(section.shorts) { short in
                                homeShortCard(short)
                            }
                            ForEach(section.channels) { item in
                                homeChannelCard(item)
                            }
                            ForEach(section.playlists) { playlist in
                                homePlaylistCard(playlist)
                            }
                        }
                        .padding(.horizontal, 12)
                    }
                }
                .onAppear {
                    if section.id == sections.last?.id {
                        Task { await loadMore() }
                    }
                }
            }
            if isLoadingMore {
                ProgressView().tint(YTColor.primaryText)
                    .frame(maxWidth: .infinity)
            }
        }
        .padding(.top, 12)
        .padding(.bottom, 16 + tabBarBottomInset)
    }

    private func homeVideoCard(_ video: VideoItem) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .bottomTrailing) {
                Rectangle().fill(YTColor.placeholder)
                CachedImage(url: video.thumbnailURL, maxPixelSize: 640)
                ThumbnailBadge(video: video, style: .shelf,
                               includeStatus: false)
            }
            .frame(width: 240, height: 135)
            .overlay(alignment: .topLeading) {
                if video.isMembersOnly {
                    MembersOnlyBadge(padding: 5)
                }
            }
            .clipped()
            .cornerRadius(10)
            Text(video.title)
                .font(.footnote.bold())
                .foregroundColor(YTColor.primaryText)
                .lineLimit(2)
                .frame(width: 240, alignment: .leading)
            let meta = [Format.normalizeViewCountText(
                            video.viewCountText),
                        Format.normalizePublishedText(
                            video.publishedText)
                            ?? Format.relativeTime(video.publishedAt)]
                .compactMap { $0 }.joined(separator: "  ")
            if !meta.isEmpty {
                Text(meta)
                    .font(.caption2)
                    .foregroundColor(YTColor.secondaryText)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { session.open(video) }
    }

    private func homeShortCard(_ short: VideoItem) -> some View {
        ZStack(alignment: .bottomLeading) {
            Rectangle()
                .fill(YTColor.placeholder)
                .overlay {
                    CachedImage(url: short.thumbnailURL,
                                maxPixelSize: 640)
                }
            if let views = Format.normalizeViewCountText(
                short.viewCountText) {
                Text(views)
                    .font(.caption2.bold())
                    .foregroundColor(YTColor.primaryText)
                    .shadow(color: .black, radius: 2)
                    .padding(6)
            }
        }
        .frame(width: 110, height: 196)
        .overlay(alignment: .topLeading) {
            if short.isMembersOnly {
                MembersOnlyBadge(padding: 4)
            }
        }
        .clipped()
        .cornerRadius(10)
        .contentShape(Rectangle())
        .onTapGesture { session.open(short) }
    }

    private func homeChannelCard(_ item: ChannelItem) -> some View {
        VStack(spacing: 6) {
            AvatarView(url: item.avatarURL, size: 72)
            Text(item.title)
                .font(.caption.bold())
                .foregroundColor(YTColor.primaryText)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .frame(width: 96)
            if let subs = Format.normalizeCountText(
                item.subscriberText) {
                Text(subs)
                    .font(.caption2)
                    .foregroundColor(YTColor.secondaryText)
                    .lineLimit(1)
            }
        }
        .frame(width: 96)
        .contentShape(Rectangle())
        .onTapGesture {
            if item.id != channelID {
                path.append(.channel(item.id))
            }
        }
    }

    private func homePlaylistCard(_ playlist: PlaylistItem) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .bottomTrailing) {
                ZStack {
                    Rectangle().fill(YTColor.placeholder)
                    CachedImage(url: playlist.thumbnailURL,
                                maxPixelSize: 480)
                }
                .frame(width: 200, height: 113)
                .clipped()
                .cornerRadius(10)
                Image(systemName: "list.bullet.rectangle.fill")
                    .foregroundColor(YTColor.primaryText)
                    .font(.footnote)
                    .padding(5)
                    .background(Color.black.opacity(0.7))
                    .cornerRadius(4)
                    .padding(4)
            }
            Text(playlist.title)
                .font(.footnote.bold())
                .foregroundColor(YTColor.primaryText)
                .lineLimit(2)
                .frame(width: 200, alignment: .leading)
            if let count = playlist.videoCountText {
                Text(count)
                    .font(.caption2)
                    .foregroundColor(YTColor.secondaryText)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            path.append(.playlist(id: playlist.id,
                                  title: playlist.title,
                                  removable: false))
        }
    }

    private func emptyText(_ text: String) -> some View {
        Text(text)
            .font(.footnote)
            .foregroundColor(YTColor.secondaryText)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 40)
    }

    private func toggleSubscribe() async {
        guard Settings.isLoggedIn else {
            alertMessage = L("この操作にはログインが必要です。マイページからログインしてください。")
            return
        }
        guard !actionBusy else { return }
        actionBusy = true
        subscribeTouched = true
        let target = !isSubscribed
        if await api.setSubscribed(channelID: channelID, subscribed: target) {
            isSubscribed = target
        } else {
            alertMessage = L("操作に失敗しました。ログイン状態を確認してください。")
        }
        actionBusy = false
    }

    /// 現在タブの一覧を保持する（ライブ以外）。
    /// 取得中・失敗直後・未取得のタブは保持しない
    /// （空一覧を「取得済み」として固定し、戻ってきても
    /// 取り直さなくなるため。失敗したタブは戻った時に
    /// 再取得される）
    private func saveCurrentTabCache() {
        guard selectedTab != .live, !isLoading,
              errorMessage == nil,
              loadedTabs.contains(selectedTab) else { return }
        tabCaches[selectedTab] = TabCache(
            videos: videos,
            playlists: playlists,
            sections: sections,
            continuation: continuation,
            playlistContinuations: playlistContinuations,
            seenContinuationTokens: seenContinuationTokens)
    }

    private func switchTab(_ tab: ChannelTab) {
        guard tab != selectedTab else { return }
        saveCurrentTabCache()
        selectedTab = tab
        if tab != .live, let cache = tabCaches[tab] {
            // 取得済みタブは取り直さず保持分を表示する。
            // 進行中の取得が後から届いて上書きしないよう
            // 世代を進める
            loadGeneration += 1
            videos = cache.videos
            playlists = cache.playlists
            sections = cache.sections
            continuation = cache.continuation
            playlistContinuations = cache.playlistContinuations
            seenContinuationTokens = cache.seenContinuationTokens
            isLoading = false
            isLoadingMore = false
            errorMessage = nil
        } else {
            // 未取得タブ（ライブ含む）は前タブの一覧を
            // 見せたままにせず、読み込み表示にする
            videos = []
            playlists = []
            sections = []
            continuation = nil
            playlistContinuations = []
            seenContinuationTokens = []
            Task { await load(tab: tab) }
        }
    }

    /// プル更新。現在タブを取り直し、保持分も更新する
    private func refresh() async {
        await load(tab: selectedTab, forceRefresh: true)
    }

    private func load(tab: ChannelTab,
                      forceRefresh: Bool = false) async {
        // 不正なIDでbrowseすると400になるため、ここで止める
        guard ITParse.isValidChannelID(channelID) else {
            isLoading = false
            errorMessage = L("チャンネル情報を取得できませんでした。")
            return
        }
        loadGeneration += 1
        let generation = loadGeneration
        isLoading = true
        isLoadingMore = false
        errorMessage = nil
        continuation = nil
        playlistContinuations = []
        seenContinuationTokens = []
        do {
            let page: ChannelPage
            if tab == .videos && channel == nil {
                // 初回は既存経路（動画タブ→トップ再試行フォールバック付き）
                page = try await api.channel(
                    id: channelID, forceRefresh: forceRefresh)
            } else {
                page = try await api.channel(
                    id: channelID, tab: tab,
                    forceRefresh: forceRefresh)
            }
            // タブ切替等で新しい取得が始まっていたら、
            // 古い応答で今の表示を上書きしない
            guard generation == loadGeneration else { return }
            let isInitial = channel == nil
            if let fetched = page.channel {
                channel = fetched
            }
            // 登録状態は初回取得時だけ反映する（タブ切替の再取得で
            // 操作直後の表示を古い応答に戻さないため）
            if isInitial, !subscribeTouched {
                if let state = page.isSubscribed {
                    isSubscribed = state
                }
                if Settings.isLoggedIn, page.isSubscribed != true {
                    // ページ応答の登録状態は、取得経路や
                    // 応答形状によって登録済みでも false になることがある。
                    // 登録チャンネル一覧に含まれていれば登録済みとして
                    // 上書きする。逆に一覧で見つからなくても、一覧側が
                    // 途中で切れている可能性があるため、ページ応答の
                    // true は覆さない。ページ応答が不明な場合だけ
                    // 一覧の有無をそのまま使う。表示は待たせない
                    Task {
                        if let state = await api.subscriptionState(
                            channelID: channelID),
                           !subscribeTouched,
                           state || page.isSubscribed == nil {
                            isSubscribed = state
                        }
                    }
                }
            }
            videos = page.videos
            playlists = page.playlists
            sections = page.sections
            seedAvatarStore(from: page)
            continuation = page.continuation
            playlistContinuations = page.playlistContinuations
            if channel == nil {
                // チャンネル情報が取れていない応答は成功扱いに
                // せず、保持もしない（戻った時に取り直す）
                errorMessage = L("チャンネル情報を取得できませんでした。")
            } else if tab == selectedTab {
                loadedTabs.insert(tab)
                // saveCurrentTabCacheは取得中を弾くため、
                // 保持の前に読み込み表示を下ろす
                isLoading = false
                saveCurrentTabCache()
            }
        } catch {
            guard generation == loadGeneration else { return }
            errorMessage = (error as? LocalizedError)?.errorDescription
                ?? error.localizedDescription
        }
        if generation == loadGeneration {
            isLoading = false
        }
    }

    /// 取得済み応答のアバター・動画→チャンネル対応を
    /// 共通キャッシュへ流用する。他画面のカードが
    /// 解決待ちなしで表示できるようにするため
    private func seedAvatarStore(from page: ChannelPage) {
        var avatarPairs: [(channelID: String, avatarURL: URL)] = []
        if let fetched = page.channel,
           let avatarURL = fetched.avatarURL {
            avatarPairs.append((fetched.id, avatarURL))
        }
        for section in page.sections {
            for item in section.channels {
                if let avatarURL = item.avatarURL {
                    avatarPairs.append((item.id, avatarURL))
                }
            }
        }
        if !avatarPairs.isEmpty {
            AvatarStore.shared.seed(avatarPairs)
        }
        var videoPairs: [(videoID: String, channelID: String,
                          channelTitle: String)] = []
        for video in page.videos where !video.channelID.isEmpty {
            videoPairs.append((video.id, video.channelID,
                               video.channelTitle))
        }
        for section in page.sections {
            for video in section.videos + section.shorts
            where !video.channelID.isEmpty {
                videoPairs.append((video.id, video.channelID,
                                   video.channelTitle))
            }
        }
        if !videoPairs.isEmpty {
            AvatarStore.shared.seedVideoChannels(videoPairs)
        }
    }

    private func loadMore() async {
        guard !isLoadingMore, !isLoading else { return }
        let tab = selectedTab
        let generation = loadGeneration
        if tab == .playlists {
            guard !playlistContinuations.isEmpty else { return }
        } else {
            guard continuation != nil else { return }
        }
        isLoadingMore = true
        defer {
            // タブ切替後の新しい取得が所有する表示状態を、
            // 古い追加読み込みの終了で戻さない
            if generation == loadGeneration {
                isLoadingMore = false
                // 続き読み込み分もタブ保持へ反映する
                saveCurrentTabCache()
            }
        }
        // 新規追加が無いページが続いても末尾表示で止まらない
        // よう、次のトークンまで最大5ページ辿る。失敗・
        // トークン繰り返しでは続きを止める
        for _ in 0..<5 {
            guard generation == loadGeneration,
                  tab == selectedTab else { return }
            let token: String
            if tab == .playlists {
                guard !playlistContinuations.isEmpty else {
                    return
                }
                token = playlistContinuations.removeFirst()
            } else {
                guard let current = continuation else { return }
                token = current
                continuation = nil
            }
            guard seenContinuationTokens.insert(token).inserted
            else {
                if tab == .playlists {
                    playlistContinuations = []
                }
                return
            }
            guard let page = try? await api.channel(
                id: channelID, tab: tab, continuation: token)
            else {
                if tab == .playlists {
                    playlistContinuations = []
                }
                return
            }
            guard generation == loadGeneration,
                  tab == selectedTab else { return }
            if tab == .playlists {
                var added = 0
                for item in page.playlists {
                    if let index = playlists.firstIndex(
                        where: { $0.id == item.id }) {
                        if playlists[index].title.isEmpty
                            || playlists[index].title
                                == L("再生リスト"),
                           !item.title.isEmpty,
                           item.title != L("再生リスト") {
                            playlists[index].title = item.title
                        }
                        if playlists[index].videoCountText == nil {
                            playlists[index].videoCountText =
                                item.videoCountText
                        }
                        if playlists[index].thumbnailURL == nil {
                            playlists[index].thumbnailURL =
                                item.thumbnailURL
                        }
                    } else {
                        playlists.append(item)
                        added += 1
                    }
                }
                for next in page.playlistContinuations
                where !seenContinuationTokens.contains(next)
                    && !playlistContinuations.contains(next) {
                    playlistContinuations.append(next)
                }
                if added > 0 { return }
            } else {
                let known = Set(videos.map(\.id))
                let fresh = page.videos.filter {
                    !known.contains($0.id)
                }
                videos += fresh
                if tab == .home {
                    let knownSections = Set(sections.map(\.id))
                    sections += page.sections.filter {
                        !knownSections.contains($0.id)
                    }
                    seedAvatarStore(from: page)
                }
                continuation = page.continuation
                if !fresh.isEmpty { return }
            }
        }
        // 上限まで辿って新規追加が無ければ続きを止める
        if tab == .playlists {
            playlistContinuations = []
        } else {
            continuation = nil
        }
    }
}

/// 再生リスト行
struct PlaylistRowView: View {
    let playlist: PlaylistItem

    var body: some View {
        HStack(spacing: 12) {
            ZStack(alignment: .bottomTrailing) {
                // AsyncImageは共有セッションでCookie自動処理を
                // するため使わず、自前キャッシュ経由にする
                ZStack {
                    Rectangle().fill(YTColor.placeholder)
                    CachedImage(url: playlist.thumbnailURL, maxPixelSize: 480)
                }
                .frame(width: 160, height: 90)
                .clipped()
                .cornerRadius(8)
                Image(systemName: "list.bullet.rectangle.fill")
                    .foregroundColor(YTColor.primaryText)
                    .font(.footnote)
                    .padding(5)
                    .background(Color.black.opacity(0.7))
                    .cornerRadius(4)
                    .padding(4)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(playlist.title)
                    .font(.footnote.bold())
                    .foregroundColor(YTColor.primaryText)
                    .lineLimit(2)
                if let count = playlist.videoCountText {
                    Text(count)
                        .font(.caption2)
                        .foregroundColor(YTColor.secondaryText)
                }
            }
            Spacer(minLength: 0)
        }
    }
}
