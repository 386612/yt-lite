import SwiftUI

/// YouTube Music専用UI。ホーム左上のロゴタップで切り替わり、
/// 左上のロゴタップで通常UIへ戻る。
/// データはWEB_REMIX文脈（music.youtube.com）のInnerTube、
/// 再生は既存のPlaybackSession／PlayerControllerを流用する
/// （動画ページは開かず、Music内の再生バー／再生画面で操作）。
struct MusicView: View {
    @Binding var isPresented: Bool
    /// 再生状態（isPlaying／ended等）はPlayerController側で
    /// 公開されるため、セッションとは別に直接購読する
    @ObservedObject var player: PlayerController
    @EnvironmentObject private var session: PlaybackSession

    @State private var tab = 0 // 0=ホーム 1=探す 2=ライブラリ
    @State private var shelves: [MusicShelf] = []
    @State private var isLoadingHome = false
    @State private var homeError: String?
    @State private var didLoadHome = false

    @State private var query = ""
    @State private var searchResults: [MusicItem] = []
    @State private var isSearching = false
    @State private var searchError: String?
    @FocusState private var searchFocused: Bool

    @State private var myPlaylists: [PlaylistItem] = []
    @State private var isLoadingLibrary = false

    /// 開いているプレイリスト／アルバム
    @State private var openedList: MusicItem?
    @State private var openedTracks: [MusicItem] = []
    @State private var isLoadingList = false

    // 再生キュー
    @State private var queue: [VideoItem] = []
    @State private var queueIndex = 0
    @State private var shuffleOn = false
    @State private var repeatMode = 0 // 0=なし 1=全曲 2=1曲
    @State private var showNowPlaying = false

    private let api = MusicAPI()
    private let dataAPI = InnerTubeData()

    private var currentTrack: VideoItem? {
        guard queue.indices.contains(queueIndex),
              session.currentVideo?.id == queue[queueIndex].id
        else { return nil }
        return queue[queueIndex]
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            VStack(spacing: 0) {
                header
                if let openedList {
                    listView(openedList)
                } else {
                    switch tab {
                    case 1: searchView
                    case 2: libraryView
                    default: homeView
                    }
                }
                tabBar
            }
            .background(Color.black)
            .foregroundColor(.white)

            if currentTrack != nil, !showNowPlaying {
                nowPlayingBar
                    .padding(.horizontal, 8)
                    // タブバー高さ51＋隙間8（タブバーをYTLite側と
                    // 同じ高さにしたため、従来の64から詰める）
                    .padding(.bottom, 59)
            }
            if showNowPlaying, let track = currentTrack {
                nowPlayingView(track)
                    .transition(.move(edge: .bottom))
                    .zIndex(2)
            }
        }
        .animation(.easeInOut(duration: 0.25), value: showNowPlaying)
        .onChange(of: isPresented) { _, presented in
            if presented, !didLoadHome {
                didLoadHome = true
                Task { await loadHome() }
            }
        }
        .onChange(of: player.ended) { _, ended in
            // Musicのキュー再生中だけ次曲へ（通常動画の終了で
            // 勝手にMusicが鳴り出さないよう現在曲一致を条件にする）
            guard ended, currentTrack != nil else { return }
            if repeatMode == 2 {
                player.play()
            } else {
                playNext(auto: true)
            }
        }
    }

    // MARK: - ヘッダー／タブ

    /// 高さはYTLite側ホーム上部バー（HomeView.topBar）と揃える。
    /// あちらは最大28pt（アバター）＋上下padding 8ずつで44pt。
    /// こちらもロゴ円を28ptにし、検索アイコンに36pt枠を付けず
    /// title3のまま、上下padding 8で同じ44ptにする
    /// （従来は円30＋検索枠36＋上下10で56ptあり、切り替え時に
    /// タイトルの位置がずれていた）。
    /// 戻るのは左上ロゴタップのみ（「YTLiteへ」ボタンは置かない）
    private var header: some View {
        HStack(spacing: 18) {
            Button {
                if openedList != nil {
                    openedList = nil
                    openedTracks = []
                } else {
                    isPresented = false
                }
            } label: {
                HStack(spacing: 5) {
                    ZStack {
                        Circle().fill(YTColor.red)
                            .frame(width: 28, height: 28)
                        Image(systemName: "play.fill")
                            .font(.system(size: 12))
                            .foregroundColor(.white)
                            .offset(x: 1)
                    }
                    Text("Music")
                        .font(.title3.bold())
                        .foregroundColor(.white)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Spacer()
            if openedList == nil {
                Button {
                    tab = 1
                    searchFocused = true
                } label: {
                    Image(systemName: "magnifyingglass")
                        .font(.title3)
                        .foregroundColor(.white)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    /// 高さはYTLite側タブバー（RootView.classicTabBar）と揃える。
    /// あちらは区切り線1＋アイコン枠28＋間隔2＋ラベル10pt＋
    /// 上padding 6・下2で51pt。こちらも同じ寸法にし、背景は
    /// ホームインジケータ側まで伸ばす（従来は間隔3＋上下8で
    /// 約55ptあり、背景もセーフエリア下端で切れていた）
    private var tabBar: some View {
        VStack(spacing: 0) {
            Divider().overlay(Color.white.opacity(0.18))
            HStack(spacing: 0) {
                ForEach(Array([(0, "house.fill", "ホーム"),
                               (1, "safari.fill", "探す"),
                               (2, "music.note.list", "ライブラリ")]
                                .enumerated()),
                        id: \.offset) { _, entry in
                    let (index, icon, label) = entry
                    Button {
                        openedList = nil
                        openedTracks = []
                        tab = index
                        if index == 2 {
                            Task { await loadLibrary() }
                        }
                    } label: {
                        VStack(spacing: 2) {
                            Image(systemName: icon)
                                .font(.system(size: 20))
                                .frame(height: 28)
                            Text(label)
                                .font(.system(size: 10))
                                .lineLimit(1)
                        }
                        .foregroundColor(tab == index && openedList == nil
                                         ? .white : .gray)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 6)
                        .padding(.bottom, 2)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .background {
            Color(white: 0.08)
                .ignoresSafeArea(edges: .bottom)
        }
    }

    // MARK: - ホーム

    @ViewBuilder
    private var homeView: some View {
        if isLoadingHome && shelves.isEmpty {
            Spacer()
            ProgressView().tint(.white)
            Spacer()
        } else if shelves.isEmpty {
            Spacer()
            VStack(spacing: 12) {
                Text(homeError ?? "取得できませんでした")
                    .font(.footnote).foregroundColor(.gray)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
                Button("再試行") { Task { await loadHome() } }
                    .font(.subheadline.bold()).foregroundColor(.black)
                    .padding(.horizontal, 18).padding(.vertical, 10)
                    .background(Color.white).cornerRadius(20)
            }
            Spacer()
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 26) {
                    ForEach(shelves) { shelf in
                        VStack(alignment: .leading, spacing: 12) {
                            Text(shelf.title)
                                .font(.title3.bold())
                                .padding(.horizontal, 14)
                            ScrollView(.horizontal, showsIndicators: false) {
                                LazyHStack(alignment: .top, spacing: 14) {
                                    ForEach(shelf.items) { item in
                                        shelfCard(item, in: shelf.items)
                                    }
                                }
                                .padding(.horizontal, 14)
                            }
                        }
                    }
                }
                .padding(.vertical, 14)
                .padding(.bottom, currentTrack == nil ? 0 : 72)
            }
            .refreshable { await loadHome() }
        }
    }

    private func shelfCard(_ item: MusicItem,
                           in items: [MusicItem]) -> some View {
        Button {
            open(item, siblings: items)
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                CachedImage(url: item.thumbnailURL, maxPixelSize: 544)
                    .frame(width: 150, height: 150)
                    .background(Color(white: 0.15))
                    .cornerRadius(8)
                    .clipped()
                Text(item.title)
                    .font(.subheadline.bold())
                    .foregroundColor(.white)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                if !item.subtitle.isEmpty {
                    Text(item.subtitle)
                        .font(.caption)
                        .foregroundColor(.gray)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
            }
            .frame(width: 150, alignment: .leading)
        }
        .buttonStyle(.plain)
    }

    // MARK: - 検索

    private var searchView: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundColor(.gray)
                TextField("曲、アーティスト、アルバムを検索", text: $query)
                    .foregroundColor(.white)
                    .submitLabel(.search)
                    .focused($searchFocused)
                    .onSubmit { Task { await runSearch() } }
                if !query.isEmpty {
                    Button {
                        query = ""
                        searchResults = []
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundColor(.gray)
                    }
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 44)
            .background(Color(white: 0.15))
            .cornerRadius(10)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            if isSearching {
                Spacer()
                ProgressView().tint(.white)
                Spacer()
            } else if searchResults.isEmpty {
                Spacer()
                Text(searchError ?? "曲名やアーティスト名で検索")
                    .font(.footnote).foregroundColor(.gray)
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(searchResults) { item in
                            trackRow(item, siblings: searchResults)
                        }
                    }
                    .padding(.bottom, currentTrack == nil ? 8 : 80)
                }
            }
        }
    }

    // MARK: - ライブラリ

    @ViewBuilder
    private var libraryView: some View {
        if isLoadingLibrary && myPlaylists.isEmpty {
            Spacer()
            ProgressView().tint(.white)
            Spacer()
        } else if myPlaylists.isEmpty {
            Spacer()
            Text(Settings.isLoggedIn
                 ? "プレイリストがありません"
                 : "ログインすると自分のプレイリストが表示されます")
                .font(.footnote).foregroundColor(.gray)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            Spacer()
        } else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(myPlaylists) { playlist in
                        Button {
                            open(MusicItem(
                                id: "VL\(playlist.id)",
                                title: playlist.title,
                                subtitle: playlist.videoCountText ?? "",
                                thumbnailURL: playlist.thumbnailURL,
                                videoID: nil,
                                browseID: "VL\(playlist.id)"),
                                 siblings: [])
                        } label: {
                            HStack(spacing: 12) {
                                CachedImage(url: playlist.thumbnailURL,
                                            maxPixelSize: 256)
                                    .frame(width: 56, height: 56)
                                    .background(Color(white: 0.15))
                                    .cornerRadius(6)
                                    .clipped()
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(playlist.title)
                                        .font(.subheadline.bold())
                                        .foregroundColor(.white)
                                        .lineLimit(1)
                                    if let count = playlist.videoCountText {
                                        Text(count)
                                            .font(.caption)
                                            .foregroundColor(.gray)
                                    }
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption).foregroundColor(.gray)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.bottom, currentTrack == nil ? 8 : 80)
            }
        }
    }

    // MARK: - プレイリスト／アルバム詳細

    private func listView(_ list: MusicItem) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                CachedImage(url: list.thumbnailURL, maxPixelSize: 544)
                    .frame(width: 110, height: 110)
                    .background(Color(white: 0.15))
                    .cornerRadius(8)
                    .clipped()
                VStack(alignment: .leading, spacing: 6) {
                    Text(list.title)
                        .font(.headline)
                        .foregroundColor(.white)
                        .lineLimit(3)
                    if !list.subtitle.isEmpty {
                        Text(list.subtitle)
                            .font(.caption).foregroundColor(.gray)
                            .lineLimit(2)
                    }
                    if !openedTracks.isEmpty {
                        HStack(spacing: 10) {
                            Button {
                                playQueue(openedTracks, startAt: 0)
                            } label: {
                                Label("再生", systemImage: "play.fill")
                                    .font(.subheadline.bold())
                                    .foregroundColor(.black)
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 8)
                                    .background(Color.white)
                                    .cornerRadius(18)
                            }
                            Button {
                                shuffleOn = true
                                playQueue(openedTracks,
                                          startAt: Int.random(
                                            in: 0..<openedTracks.count))
                            } label: {
                                Image(systemName: "shuffle")
                                    .foregroundColor(.white)
                                    .frame(width: 36, height: 36)
                                    .background(Color(white: 0.18))
                                    .clipShape(Circle())
                            }
                        }
                    }
                }
                Spacer()
            }
            .padding(14)

            if isLoadingList {
                Spacer()
                ProgressView().tint(.white)
                Spacer()
            } else if openedTracks.isEmpty {
                Spacer()
                Text("曲を取得できませんでした")
                    .font(.footnote).foregroundColor(.gray)
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(openedTracks) { item in
                            trackRow(item, siblings: openedTracks)
                        }
                    }
                    .padding(.bottom, currentTrack == nil ? 8 : 80)
                }
            }
        }
    }

    private func trackRow(_ item: MusicItem,
                          siblings: [MusicItem]) -> some View {
        let isCurrent = item.videoID != nil
            && session.currentVideo?.id == item.videoID
            && currentTrack != nil
        return Button {
            open(item, siblings: siblings)
        } label: {
            HStack(spacing: 12) {
                CachedImage(url: item.thumbnailURL, maxPixelSize: 256)
                    .frame(width: 52, height: 52)
                    .background(Color(white: 0.15))
                    .cornerRadius(6)
                    .clipped()
                    .overlay {
                        if isCurrent {
                            Image(systemName: player.isPlaying
                                  ? "speaker.wave.2.fill" : "pause.fill")
                                .foregroundColor(.white)
                                .shadow(radius: 3)
                        }
                    }
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.title)
                        .font(.subheadline)
                        .foregroundColor(isCurrent ? YTColor.red : .white)
                        .lineLimit(1)
                    if !item.subtitle.isEmpty {
                        Text(item.subtitle)
                            .font(.caption).foregroundColor(.gray)
                            .lineLimit(1)
                    }
                }
                Spacer()
                if let duration = item.durationText {
                    Text(duration).font(.caption).foregroundColor(.gray)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - 再生バー／再生画面

    private var nowPlayingBar: some View {
        let track = currentTrack
        return HStack(spacing: 10) {
            CachedImage(url: track?.thumbnailURL, maxPixelSize: 256)
                .frame(width: 44, height: 44)
                .cornerRadius(5)
                .clipped()
            VStack(alignment: .leading, spacing: 2) {
                Text(track?.title ?? "")
                    .font(.subheadline.bold()).foregroundColor(.white)
                    .lineLimit(1)
                Text(track?.channelTitle ?? "")
                    .font(.caption).foregroundColor(.gray)
                    .lineLimit(1)
            }
            Spacer()
            Button {
                player.togglePlayPause()
            } label: {
                Image(systemName: player.isPlaying
                      ? "pause.fill" : "play.fill")
                    .font(.title2).foregroundColor(.white)
                    .frame(width: 40, height: 44)
            }
            Button {
                playNext(auto: false)
            } label: {
                Image(systemName: "forward.fill")
                    .font(.title3).foregroundColor(.white)
                    .frame(width: 40, height: 44)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color(white: 0.16))
        .cornerRadius(10)
        .contentShape(Rectangle())
        .onTapGesture { showNowPlaying = true }
    }

    private func nowPlayingView(_ track: VideoItem) -> some View {
        VStack(spacing: 0) {
            HStack {
                Button {
                    showNowPlaying = false
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.title3.bold()).foregroundColor(.white)
                        .frame(width: 40, height: 40)
                }
                Spacer()
                Text("再生中").font(.subheadline.bold())
                Spacer()
                Color.clear.frame(width: 40, height: 40)
            }
            .padding(.horizontal, 10)
            .padding(.top, 8)

            Spacer()
            CachedImage(url: track.thumbnailURL, maxPixelSize: 1080)
                .aspectRatio(1, contentMode: .fit)
                .frame(maxWidth: 340)
                .background(Color(white: 0.15))
                .cornerRadius(12)
                .clipped()
                .padding(.horizontal, 28)
            Spacer()

            VStack(spacing: 4) {
                Text(track.title)
                    .font(.title3.bold()).foregroundColor(.white)
                    .lineLimit(2).multilineTextAlignment(.center)
                Text(track.channelTitle)
                    .font(.subheadline).foregroundColor(.gray)
                    .lineLimit(1)
            }
            .padding(.horizontal, 24)

            MusicSeekBar(player: player)
                .padding(.horizontal, 24)
                .padding(.top, 18)

            HStack(spacing: 0) {
                Button {
                    shuffleOn.toggle()
                } label: {
                    Image(systemName: "shuffle")
                        .foregroundColor(shuffleOn ? YTColor.red : .gray)
                        .frame(maxWidth: .infinity)
                }
                Button { playPrevious() } label: {
                    Image(systemName: "backward.fill")
                        .font(.title).foregroundColor(.white)
                        .frame(maxWidth: .infinity)
                }
                Button {
                    player.togglePlayPause()
                } label: {
                    ZStack {
                        Circle().fill(Color.white)
                            .frame(width: 68, height: 68)
                        Image(systemName: player.isPlaying
                              ? "pause.fill" : "play.fill")
                            .font(.title).foregroundColor(.black)
                            .offset(x: player.isPlaying ? 0 : 2)
                    }
                    .frame(maxWidth: .infinity)
                }
                Button { playNext(auto: false) } label: {
                    Image(systemName: "forward.fill")
                        .font(.title).foregroundColor(.white)
                        .frame(maxWidth: .infinity)
                }
                Button {
                    repeatMode = (repeatMode + 1) % 3
                } label: {
                    Image(systemName: repeatMode == 2
                          ? "repeat.1" : "repeat")
                        .foregroundColor(repeatMode == 0
                                         ? .gray : YTColor.red)
                        .frame(maxWidth: .infinity)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 22)

            if let error = player.errorMessage {
                Text(error)
                    .font(.caption).foregroundColor(.gray)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                    .padding(.bottom, 10)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black)
    }

    // MARK: - 操作

    private func open(_ item: MusicItem, siblings: [MusicItem]) {
        if item.videoID != nil {
            // 同じ棚・一覧の曲をキューにして、選んだ曲から再生
            let songs = siblings.filter { $0.videoID != nil }
            let start = songs.firstIndex { $0.id == item.id } ?? 0
            playQueue(songs.isEmpty ? [item] : songs, startAt: start)
        } else if let browseID = item.browseID {
            openedList = item
            openedTracks = []
            isLoadingList = true
            Task {
                let tracks = await api.tracks(browseID: browseID)
                // 別のリストを開き直していたら古い結果を捨てる
                if openedList?.id == item.id {
                    openedTracks = tracks
                    isLoadingList = false
                }
            }
        }
    }

    private func playQueue(_ items: [MusicItem], startAt: Int) {
        let videos = items.compactMap { $0.asVideoItem }
        guard videos.indices.contains(startAt) else { return }
        queue = videos
        queueIndex = startAt
        startCurrent()
    }

    private func startCurrent() {
        guard queue.indices.contains(queueIndex) else { return }
        let video = queue[queueIndex]
        session.presentedVideo = nil
        session.currentVideo = video
        // 曲にSponsorBlockは不要（区間スキップで曲が飛ばないように）
        player.sponsorBlockEnabled = false
        player.loopEnabled = false
        player.load(videoID: video.id)
        // 次曲を先読み（既存の先読み機構を流用）
        if queue.indices.contains(queueIndex + 1) {
            player.prefetch(videoID: queue[queueIndex + 1].id)
        }
    }

    private func playNext(auto: Bool) {
        guard !queue.isEmpty else { return }
        if shuffleOn, queue.count > 1 {
            var next = queueIndex
            while next == queueIndex {
                next = Int.random(in: 0..<queue.count)
            }
            queueIndex = next
        } else if queueIndex + 1 < queue.count {
            queueIndex += 1
        } else if repeatMode == 1 || !auto {
            queueIndex = 0
        } else {
            return // キュー末尾で停止
        }
        startCurrent()
    }

    private func playPrevious() {
        // 3秒以上進んでいたら曲頭へ（公式方式）
        if player.currentTime > 3 || queueIndex == 0 {
            player.seek(to: 0)
            if !player.isPlaying { player.play() }
            return
        }
        queueIndex -= 1
        startCurrent()
    }

    private func loadHome() async {
        isLoadingHome = true
        homeError = nil
        do {
            shelves = try await api.homeShelves()
            if shelves.isEmpty { homeError = "取得できませんでした" }
        } catch {
            homeError = (error as? LocalizedError)?.errorDescription
                ?? error.localizedDescription
        }
        isLoadingHome = false
    }

    private func runSearch() async {
        let text = query.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return }
        isSearching = true
        searchError = nil
        searchFocused = false
        do {
            searchResults = try await api.search(text)
            if searchResults.isEmpty {
                searchError = "見つかりませんでした"
            }
        } catch {
            searchError = (error as? LocalizedError)?.errorDescription
                ?? error.localizedDescription
        }
        isSearching = false
    }

    private func loadLibrary() async {
        guard !isLoadingLibrary else { return }
        isLoadingLibrary = true
        myPlaylists = await dataAPI.myPlaylists()
        isLoadingLibrary = false
    }
}

/// 再生画面のシークバー（位置更新はPlaybackClockだけを購読し、
/// 画面全体を再描画しない）
private struct MusicSeekBar: View {
    @ObservedObject var player: PlayerController
    @ObservedObject private var clock: PlaybackClock
    @State private var scrubbing: Double?

    init(player: PlayerController) {
        self.player = player
        _clock = ObservedObject(wrappedValue: player.clock)
    }

    var body: some View {
        let duration = max(player.duration, 0)
        let position = scrubbing ?? min(clock.currentTime, duration)
        VStack(spacing: 4) {
            Slider(
                value: Binding(
                    get: { duration > 0 ? position / duration : 0 },
                    set: { scrubbing = $0 * duration }),
                in: 0...1,
                onEditingChanged: { editing in
                    if !editing, let target = scrubbing {
                        player.seek(to: target)
                        scrubbing = nil
                    }
                })
                .tint(.white)
            HStack {
                Text(Format.timeLabel(position))
                Spacer()
                Text(Format.timeLabel(duration))
            }
            .font(.caption).foregroundColor(.gray)
        }
    }
}

// MARK: - Musicデータ

struct MusicItem: Identifiable, Hashable {
    var id: String
    var title: String
    var subtitle: String
    var thumbnailURL: URL?
    var videoID: String?
    var browseID: String?
    var durationText: String? = nil

    var asVideoItem: VideoItem? {
        guard let videoID else { return nil }
        return VideoItem(id: videoID, title: title, channelID: "",
                         channelTitle: subtitle,
                         thumbnailURL: thumbnailURL)
    }
}

struct MusicShelf: Identifiable {
    var id: String { title }
    var title: String
    var items: [MusicItem]
}

/// WEB_REMIX文脈のInnerTube（music.youtube.com）。
/// ゲストでホーム／検索／プレイリストが取れる（VM実測2026-12-16）。
/// 認証付き（個人向け・ライブラリのMusic側）は未対応で、
/// ライブラリは既存のmyPlaylists()を流用する。
struct MusicAPI {
    private static let clientVersion = "1.20241202.01.00"

    func homeShelves() async throws -> [MusicShelf] {
        let json = try await post("browse", body: ["browseId": "FEmusic_home"])
        var shelves: [MusicShelf] = []
        Self.walk(json) { dict in
            guard let shelf = dict["musicCarouselShelfRenderer"]
                    as? [String: Any] else { return }
            let header = ((shelf["header"] as? [String: Any])?[
                "musicCarouselShelfBasicHeaderRenderer"]
                as? [String: Any])
            let title = Self.text(header?["title"]) ?? ""
            var items: [MusicItem] = []
            Self.walk(shelf["contents"]) { inner in
                if let item = Self.twoRowItem(inner) {
                    items.append(item)
                }
            }
            if !title.isEmpty, !items.isEmpty {
                shelves.append(MusicShelf(title: title, items: items))
            }
        }
        return shelves
    }

    func search(_ query: String) async throws -> [MusicItem] {
        let json = try await post("search", body: ["query": query])
        var items: [MusicItem] = []
        var seen = Set<String>()
        Self.walk(json) { dict in
            if let item = Self.listItem(dict), !seen.contains(item.id) {
                seen.insert(item.id)
                items.append(item)
            }
        }
        // 曲（videoIDあり）を先に、アルバム／プレイリストを後ろに
        return items.sorted {
            ($0.videoID == nil ? 1 : 0) < ($1.videoID == nil ? 1 : 0)
        }
    }

    func tracks(browseID: String) async -> [MusicItem] {
        guard let json = try? await post(
            "browse", body: ["browseId": browseID]) else { return [] }
        var items: [MusicItem] = []
        var seen = Set<String>()
        Self.walk(json) { dict in
            if let item = Self.listItem(dict),
               item.videoID != nil, !seen.contains(item.id) {
                seen.insert(item.id)
                items.append(item)
            }
        }
        return items
    }

    private func post(_ endpoint: String,
                      body: [String: Any]) async throws -> [String: Any] {
        guard let url = URL(
            string: "https://music.youtube.com/youtubei/v1/\(endpoint)")
        else { throw InnerTubeData.APIError.badResponse }
        var payload = body
        payload["context"] = ["client": [
            "clientName": "WEB_REMIX",
            "clientVersion": Self.clientVersion,
            "hl": "ja", "gl": "JP",
        ]]
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json",
                         forHTTPHeaderField: "Content-Type")
        request.setValue("gzip, deflate, br",
                         forHTTPHeaderField: "Accept-Encoding")
        request.setValue("67", forHTTPHeaderField: "X-Youtube-Client-Name")
        request.setValue(Self.clientVersion,
                         forHTTPHeaderField: "X-Youtube-Client-Version")
        request.setValue("https://music.youtube.com/",
                         forHTTPHeaderField: "Origin")
        request.setValue("https://music.youtube.com/",
                         forHTTPHeaderField: "Referer")
        request.httpBody = try? JSONSerialization.data(
            withJSONObject: payload)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            throw InnerTubeData.APIError.network(error.localizedDescription)
        }
        let json = (try? JSONSerialization.jsonObject(with: data))
            as? [String: Any]
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw InnerTubeData.APIError.http(http.statusCode, nil)
        }
        guard let json else { throw InnerTubeData.APIError.badResponse }
        return json
    }

    // MARK: パース

    private static func walk(_ node: Any?,
                             _ visit: ([String: Any]) -> Void) {
        if let dict = node as? [String: Any] {
            visit(dict)
            for value in dict.values { walk(value, visit) }
        } else if let array = node as? [Any] {
            for value in array { walk(value, visit) }
        }
    }

    private static func text(_ node: Any?) -> String? {
        if let s = node as? String { return s.isEmpty ? nil : s }
        guard let dict = node as? [String: Any] else { return nil }
        if let s = dict["simpleText"] as? String, !s.isEmpty { return s }
        if let runs = dict["runs"] as? [Any] {
            let joined = runs.compactMap {
                ($0 as? [String: Any])?["text"] as? String
            }.joined()
            if !joined.isEmpty { return joined }
        }
        return nil
    }

    private static func thumbnailURL(in renderer: [String: Any]) -> URL? {
        var found: URL?
        walk(renderer["thumbnailRenderer"] ?? renderer["thumbnail"]) { dict in
            guard found == nil,
                  let thumbnails = dict["thumbnails"] as? [Any]
            else { return }
            // 最大のものを選ぶ
            var best: (width: Int, url: URL)?
            for entry in thumbnails {
                guard let d = entry as? [String: Any],
                      let urlString = d["url"] as? String,
                      let url = URL(string: urlString) else { continue }
                let width = d["width"] as? Int ?? 0
                if best == nil || width > best!.width {
                    best = (width, url)
                }
            }
            found = best?.url
        }
        return found
    }

    /// navigationEndpointからvideoId／browseIdを取り出す
    private static func endpointIDs(
        in renderer: [String: Any]) -> (videoID: String?, browseID: String?) {
        var videoID: String?
        var browseID: String?
        if let endpoint = renderer["navigationEndpoint"] as? [String: Any] {
            videoID = (endpoint["watchEndpoint"] as? [String: Any])?[
                "videoId"] as? String
            browseID = (endpoint["browseEndpoint"] as? [String: Any])?[
                "browseId"] as? String
        }
        if videoID == nil {
            // オーバーレイの再生ボタン側に入っている場合
            walk(renderer["overlay"]) { dict in
                if videoID == nil,
                   let endpoint = dict["playNavigationEndpoint"]
                       as? [String: Any] {
                    videoID = (endpoint["watchEndpoint"]
                               as? [String: Any])?["videoId"] as? String
                }
            }
        }
        return (videoID, browseID)
    }

    private static func twoRowItem(
        _ dict: [String: Any]) -> MusicItem? {
        guard let renderer = dict["musicTwoRowItemRenderer"]
                as? [String: Any],
              let title = text(renderer["title"]) else { return nil }
        let ids = endpointIDs(in: renderer)
        guard ids.videoID != nil || ids.browseID != nil else { return nil }
        return MusicItem(
            id: ids.videoID ?? ids.browseID ?? title,
            title: title,
            subtitle: text(renderer["subtitle"]) ?? "",
            thumbnailURL: thumbnailURL(in: renderer),
            videoID: ids.videoID,
            browseID: ids.browseID)
    }

    private static func listItem(
        _ dict: [String: Any]) -> MusicItem? {
        guard let renderer = dict["musicResponsiveListItemRenderer"]
                as? [String: Any] else { return nil }
        // flexColumns: 0=タイトル 1=アーティスト等 2=長さ等
        let columns = (renderer["flexColumns"] as? [Any]) ?? []
        func columnText(_ index: Int) -> String? {
            guard columns.indices.contains(index),
                  let column = (columns[index] as? [String: Any])?[
                    "musicResponsiveListItemFlexColumnRenderer"]
                      as? [String: Any]
            else { return nil }
            return text(column["text"])
        }
        guard let title = columnText(0) else { return nil }
        let ids = endpointIDs(in: renderer)
        guard ids.videoID != nil || ids.browseID != nil else { return nil }
        // 長さはfixedColumns側にあることが多い
        var duration: String?
        if let fixed = renderer["fixedColumns"] as? [Any],
           let first = fixed.first as? [String: Any],
           let column = first[
               "musicResponsiveListItemFixedColumnRenderer"]
               as? [String: Any] {
            duration = text(column["text"])
        }
        return MusicItem(
            id: ids.videoID ?? ids.browseID ?? title,
            title: title,
            subtitle: columnText(1) ?? "",
            thumbnailURL: thumbnailURL(in: renderer),
            videoID: ids.videoID,
            browseID: ids.browseID,
            durationText: duration)
    }
}
