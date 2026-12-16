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
    @State private var showSettings = false
    @State private var showQueue = false
    @State private var toast: String?
    @State private var likedIDs: Set<String> = []
    @State private var recentTracks: [MusicItem] = []
    @State private var musicSearchHistory: [String] = []
    @State private var showLyrics = false
    @State private var lyricsCache: [String: MusicLyrics] = [:]
    @State private var lyricsLoadingID: String?
    @State private var lyricsFailedIDs: Set<String> = []
    @State private var sleepMinutes = 0
    @State private var sleepTask: Task<Void, Never>?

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
            .background(
                LinearGradient(
                    colors: [Color(red: 0.16, green: 0.03, blue: 0.05),
                             Color.black, Color.black],
                    startPoint: .top, endPoint: .center)
                    .ignoresSafeArea())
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
        .overlay(alignment: .bottom) {
            if let toast {
                Text(toast)
                    .font(.footnote.bold()).foregroundColor(.white)
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(Color(white: 0.22))
                    .clipShape(Capsule())
                    .padding(.bottom, currentTrack == nil ? 64 : 132)
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: toast)
        .sheet(isPresented: $showSettings) {
            SettingsSheetView { }
                .ytSheetBackground()
        }
        .sheet(isPresented: $showQueue) { queueView }
        .onChange(of: isPresented) { _, presented in
            if presented {
                loadPersisted()
                if !didLoadHome {
                    didLoadHome = true
                    Task { await loadHome() }
                }
            }
        }
        .onChange(of: session.currentVideo?.id) { _, _ in
            if showLyrics, let track = currentTrack {
                loadLyrics(track)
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
                        Circle().fill(LinearGradient(
                            colors: [Color(red: 1, green: 0.25, blue: 0.3),
                                     YTColor.red],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing))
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
            // 旧「YTLiteへ」の場所に歯車（設定）
            Button {
                showSettings = true
            } label: {
                Image(systemName: "gearshape")
                    .font(.title3)
                    .foregroundColor(.white)
            }
            .buttonStyle(.plain)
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
                        .background {
                            if tab == index && openedList == nil {
                                Capsule()
                                    .fill(Color.white.opacity(0.14))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 1)
                            }
                        }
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
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 26) {
                    ForEach(0..<3, id: \.self) { _ in
                        VStack(alignment: .leading, spacing: 12) {
                            RoundedRectangle(cornerRadius: 4)
                                .fill(Color.white.opacity(0.12))
                                .frame(width: 160, height: 20)
                                .padding(.horizontal, 14)
                            HStack(spacing: 14) {
                                ForEach(0..<3, id: \.self) { _ in
                                    VStack(alignment: .leading,
                                           spacing: 6) {
                                        RoundedRectangle(cornerRadius: 12)
                                            .fill(Color.white.opacity(0.10))
                                            .frame(width: 150, height: 150)
                                        RoundedRectangle(cornerRadius: 4)
                                            .fill(Color.white.opacity(0.10))
                                            .frame(width: 120, height: 14)
                                        RoundedRectangle(cornerRadius: 4)
                                            .fill(Color.white.opacity(0.08))
                                            .frame(width: 80, height: 12)
                                    }
                                }
                            }
                            .padding(.horizontal, 14)
                        }
                    }
                }
                .padding(.vertical, 14)
            }
            .disabled(true)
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
                    moodChips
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
                CachedImage(url: artwork(item.thumbnailURL, size: 720),
                            maxPixelSize: 720)
                    .frame(width: 150, height: 150)
                    .background(Color(white: 0.15))
                    .cornerRadius(12)
                    .clipped()
                    .overlay(alignment: .bottomTrailing) {
                        if item.videoID != nil {
                            Image(systemName: "play.fill")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundColor(.black)
                                .frame(width: 34, height: 34)
                                .background(Color.white)
                                .clipShape(Circle())
                                .shadow(color: .black.opacity(0.35),
                                        radius: 4, y: 2)
                                .padding(8)
                        }
                    }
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
                if musicSearchHistory.isEmpty {
                    Spacer()
                    Text(searchError ?? "曲名やアーティスト名で検索")
                        .font(.footnote).foregroundColor(.gray)
                    Spacer()
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 14) {
                            HStack {
                                Text("最近の検索")
                                    .font(.subheadline.bold())
                                Spacer()
                                Button("すべて削除") {
                                    musicSearchHistory = []
                                    UserDefaults.standard.removeObject(
                                        forKey: Self.searchHistoryKey)
                                }
                                .font(.caption).foregroundColor(.gray)
                            }
                            ForEach(musicSearchHistory, id: \.self) { term in
                                Button {
                                    query = term
                                    Task { await runSearch() }
                                } label: {
                                    HStack(spacing: 12) {
                                        Image(systemName: "clock.arrow.circlepath")
                                            .foregroundColor(.gray)
                                        Text(term).foregroundColor(.white)
                                            .lineLimit(1)
                                        Spacer()
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                            if let searchError {
                                Text(searchError)
                                    .font(.footnote).foregroundColor(.gray)
                            }
                        }
                        .padding(14)
                    }
                }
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
        if isLoadingLibrary && myPlaylists.isEmpty && recentTracks.isEmpty {
            Spacer()
            ProgressView().tint(.white)
            Spacer()
        } else if myPlaylists.isEmpty && recentTracks.isEmpty {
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
                LazyVStack(alignment: .leading, spacing: 0) {
                    if !recentTracks.isEmpty {
                        Text("最近再生した曲")
                            .font(.title3.bold())
                            .padding(.horizontal, 14)
                            .padding(.top, 14)
                            .padding(.bottom, 6)
                        ForEach(recentTracks) { item in
                            trackRow(item, siblings: recentTracks)
                        }
                        if !myPlaylists.isEmpty {
                            Text("プレイリスト")
                                .font(.title3.bold())
                                .padding(.horizontal, 14)
                                .padding(.top, 18)
                                .padding(.bottom, 6)
                        }
                    }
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
                                CachedImage(
                                    url: artwork(playlist.thumbnailURL,
                                                 size: 256),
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
                CachedImage(url: artwork(list.thumbnailURL, size: 544),
                            maxPixelSize: 544)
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
        return HStack(spacing: 0) {
          Button {
            open(item, siblings: siblings)
          } label: {
            HStack(spacing: 12) {
                CachedImage(url: artwork(item.thumbnailURL, size: 256),
                            maxPixelSize: 256)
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
            .padding(.leading, 14)
            .padding(.vertical, 7)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        if item.videoID != nil {
            trackMenu(item)
        } else {
            Color.clear.frame(width: 14)
        }
        }
    }

    private func trackMenu(_ item: MusicItem) -> some View {
        Menu {
            Button {
                playNextInQueue(item)
            } label: {
                Label("次に再生", systemImage: "text.line.first.and.arrowtriangle.forward")
            }
            Button {
                addToQueue(item)
            } label: {
                Label("キューに追加", systemImage: "text.append")
            }
            Button {
                saveToWatchLater(item)
            } label: {
                Label("後で見るに保存", systemImage: "clock")
            }
            if let videoID = item.videoID,
               let url = URL(string: "https://music.youtube.com/watch?v=\(videoID)") {
                ShareLink(item: url) {
                    Label("共有", systemImage: "square.and.arrow.up")
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .foregroundColor(.gray)
                .frame(width: 36, height: 44)
                .contentShape(Rectangle())
        }
    }

    // MARK: - 再生バー／再生画面

    private var nowPlayingBar: some View {
        let track = currentTrack
        return HStack(spacing: 10) {
            CachedImage(url: artwork(track?.thumbnailURL, size: 256),
                        maxPixelSize: 256)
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
        .ytGlassRounded(14, fallback: Color(white: 0.16))
        .overlay(alignment: .bottom) {
            MusicBarProgress(player: player)
                .padding(.horizontal, 14)
                .padding(.bottom, 2)
        }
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

            if showLyrics {
                lyricsView(track)
            } else {
            Spacer()
            CachedImage(url: artwork(track.thumbnailURL, size: 1080),
                            maxPixelSize: 1080)
                .aspectRatio(1, contentMode: .fit)
                .frame(maxWidth: 340)
                .background(Color(white: 0.15))
                .cornerRadius(16)
                .clipped()
                .shadow(color: .black.opacity(0.55), radius: 24, y: 12)
                .scaleEffect(player.isPlaying ? 1 : 0.94)
                .animation(.easeInOut(duration: 0.35),
                           value: player.isPlaying)
                .padding(.horizontal, 28)
            Spacer()
            }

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
            HStack(spacing: 0) {
                Button { toggleLike(track) } label: {
                    Image(systemName: likedIDs.contains(track.id)
                          ? "heart.fill" : "heart")
                        .foregroundColor(likedIDs.contains(track.id)
                                         ? YTColor.red : .gray)
                        .frame(maxWidth: .infinity)
                }
                Button {
                    showLyrics.toggle()
                    if showLyrics { loadLyrics(track) }
                } label: {
                    Image(systemName: "quote.bubble")
                        .foregroundColor(showLyrics ? YTColor.red : .gray)
                        .frame(maxWidth: .infinity)
                }
                Button { showQueue = true } label: {
                    Image(systemName: "list.bullet")
                        .foregroundColor(.gray)
                        .frame(maxWidth: .infinity)
                }
                Menu {
                    ForEach([15, 30, 45, 60], id: \.self) { minutes in
                        Button("\(minutes)分") { setSleepTimer(minutes) }
                    }
                    if sleepMinutes > 0 {
                        Button("オフ", role: .destructive) {
                            setSleepTimer(0)
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "moon.zzz")
                        if sleepMinutes > 0 {
                            Text("\(sleepMinutes)分").font(.caption)
                        }
                    }
                    .foregroundColor(sleepMinutes > 0
                                     ? YTColor.red : .gray)
                    .frame(maxWidth: .infinity)
                }
                Menu {
                    ForEach([Float(0.5), 0.75, 1.0, 1.25, 1.5, 2.0],
                            id: \.self) { rate in
                        Button {
                            player.setRate(rate)
                        } label: {
                            if player.rate == rate {
                                Label(String(format: "%g倍", rate),
                                      systemImage: "checkmark")
                            } else {
                                Text(String(format: "%g倍", rate))
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "gauge.with.dots.needle.50percent")
                        if player.rate != 1 {
                            Text(String(format: "%g倍", player.rate))
                                .font(.caption)
                        }
                    }
                    .foregroundColor(player.rate != 1
                                     ? YTColor.red : .gray)
                    .frame(maxWidth: .infinity)
                }
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 18)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            LinearGradient(
                colors: [Color(red: 0.18, green: 0.04, blue: 0.06),
                         Color.black],
                startPoint: .top, endPoint: .center)
                .ignoresSafeArea())
    }

    // MARK: - キュー／補助

    @ViewBuilder
    private func lyricsView(_ track: VideoItem) -> some View {
        if let lyrics = lyricsCache[track.id],
           !lyrics.lines.isEmpty {
            SyncedLyricsView(player: player, lines: lyrics.lines,
                             footer: lyrics.footer)
                .frame(maxHeight: .infinity)
        } else if let lyrics = lyricsCache[track.id] {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text(lyrics.text)
                        .font(.body)
                        .foregroundColor(.white)
                        .lineSpacing(6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if let footer = lyrics.footer {
                        Text(footer)
                            .font(.caption).foregroundColor(.gray)
                    }
                }
                .padding(.horizontal, 28)
                .padding(.vertical, 20)
            }
            .frame(maxHeight: .infinity)
        } else if lyricsFailedIDs.contains(track.id) {
            Spacer()
            Text("歌詞がありません")
                .font(.footnote).foregroundColor(.gray)
            Spacer()
        } else {
            Spacer()
            ProgressView().tint(.white)
            Spacer()
        }
    }

    private var queueView: some View {
        NavigationStack {
            List {
                ForEach(Array(queue.enumerated()), id: \.offset) { index, video in
                    Button {
                        queueIndex = index
                        startCurrent()
                        showQueue = false
                    } label: {
                        HStack(spacing: 12) {
                            CachedImage(
                                url: artwork(video.thumbnailURL, size: 256),
                                maxPixelSize: 256)
                                .frame(width: 44, height: 44)
                                .background(Color(white: 0.15))
                                .cornerRadius(6)
                                .clipped()
                            VStack(alignment: .leading, spacing: 2) {
                                Text(video.title)
                                    .foregroundColor(index == queueIndex
                                                     ? YTColor.red : .white)
                                    .lineLimit(1)
                                Text(video.channelTitle)
                                    .font(.caption).foregroundColor(.gray)
                                    .lineLimit(1)
                            }
                            Spacer()
                            if index == queueIndex {
                                Image(systemName: player.isPlaying
                                      ? "speaker.wave.2.fill" : "pause.fill")
                                    .foregroundColor(YTColor.red)
                            }
                        }
                    }
                    .listRowBackground(Color.black)
                }
                .onDelete { offsets in
                    removeFromQueue(at: offsets)
                }
            }
            .listStyle(.plain)
            .background(Color.black)
            .scrollContentBackground(.hidden)
            .navigationTitle("キュー")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("閉じる") { showQueue = false }
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private var moodChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(["リラックス", "集中", "ワークアウト", "睡眠",
                         "ドライブ", "パーティー", "最新ヒット"],
                        id: \.self) { mood in
                    Button {
                        query = mood
                        tab = 1
                        Task { await runSearch() }
                    } label: {
                        Text(mood)
                            .font(.subheadline.bold())
                            .foregroundColor(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(Color.white.opacity(0.12))
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 14)
        }
    }

    private func showToast(_ message: String) {
        toast = message
        Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if toast == message { toast = nil }
        }
    }

    private func playNextInQueue(_ item: MusicItem) {
        guard let video = item.asVideoItem else { return }
        if currentTrack == nil || queue.isEmpty {
            playQueue([item], startAt: 0)
            return
        }
        let currentID = queue[queueIndex].id
        queue.removeAll { $0.id == video.id && $0.id != currentID }
        queue.insert(video, at: min(queueIndex + 1, queue.count))
        showToast("次に再生します")
    }

    private func addToQueue(_ item: MusicItem) {
        guard let video = item.asVideoItem else { return }
        if currentTrack == nil || queue.isEmpty {
            playQueue([item], startAt: 0)
            return
        }
        queue.append(video)
        showToast("キューに追加しました")
    }

    private func removeFromQueue(at offsets: IndexSet) {
        let currentID = queue.indices.contains(queueIndex)
            ? queue[queueIndex].id : nil
        queue.remove(atOffsets: offsets)
        if let currentID,
           let index = queue.firstIndex(where: { $0.id == currentID }) {
            queueIndex = index
        } else if !queue.isEmpty {
            queueIndex = min(queueIndex, queue.count - 1)
        }
    }

    private func saveToWatchLater(_ item: MusicItem) {
        guard let videoID = item.videoID else { return }
        guard Settings.isLoggedIn else {
            showToast("ログインが必要です")
            return
        }
        Task {
            let ok = await dataAPI.saveToWatchLater(videoID: videoID)
            showToast(ok ? "後で見るに保存しました" : "保存できませんでした")
        }
    }

    private func toggleLike(_ track: VideoItem) {
        guard Settings.isLoggedIn else {
            showToast("ログインが必要です")
            return
        }
        let liked = likedIDs.contains(track.id)
        if liked { likedIDs.remove(track.id) } else { likedIDs.insert(track.id) }
        UserDefaults.standard.set(Array(likedIDs), forKey: Self.likedKey)
        Task {
            let ok = await dataAPI.rate(
                videoID: track.id, action: liked ? .remove : .like)
            if !ok {
                if liked { likedIDs.insert(track.id) }
                else { likedIDs.remove(track.id) }
                UserDefaults.standard.set(Array(likedIDs),
                                          forKey: Self.likedKey)
                showToast("いいねできませんでした")
            }
        }
    }

    private func setSleepTimer(_ minutes: Int) {
        sleepTask?.cancel()
        sleepMinutes = minutes
        guard minutes > 0 else {
            showToast("スリープタイマーをオフにしました")
            return
        }
        showToast("\(minutes)分後に停止します")
        sleepTask = Task {
            try? await Task.sleep(
                nanoseconds: UInt64(minutes) * 60 * 1_000_000_000)
            guard !Task.isCancelled else { return }
            player.pause()
            sleepMinutes = 0
        }
    }

    private static let likedKey = "ytlite.musicLikedIDs"
    private static let recentKey = "ytlite.musicRecentTracks"
    private static let searchHistoryKey = "ytlite.musicSearchHistory"

    private func loadPersisted() {
        likedIDs = Set(UserDefaults.standard.stringArray(
            forKey: Self.likedKey) ?? [])
        musicSearchHistory = UserDefaults.standard.stringArray(
            forKey: Self.searchHistoryKey) ?? []
        if let data = UserDefaults.standard.data(forKey: Self.recentKey),
           let items = try? JSONDecoder().decode(
               [MusicItem].self, from: data) {
            recentTracks = items
        }
    }

    private func recordRecent(_ video: VideoItem) {
        let item = MusicItem(id: video.id, title: video.title,
                             subtitle: video.channelTitle,
                             thumbnailURL: video.thumbnailURL,
                             videoID: video.id, browseID: nil)
        recentTracks.removeAll { $0.id == item.id }
        recentTracks.insert(item, at: 0)
        recentTracks = Array(recentTracks.prefix(20))
        if let data = try? JSONEncoder().encode(recentTracks) {
            UserDefaults.standard.set(data, forKey: Self.recentKey)
        }
    }

    /// Musicの画像URLは応答時点で小さい寸法指定になっている
    /// （検索の曲行は120px、棚は544px。2026-12-17 VM実測）ため、
    /// そのまま表示するとRetinaでぼやける。googleusercontent系は
    /// 末尾の寸法指定（=w120-h120-p-l90-rj等）を表示寸法×3程度へ
    /// 書き換えて取り直す（1080px指定が通ることも実測済み）。
    /// i.ytimg系は大きい表示の時だけmaxresdefaultへ寄せる
    private func artwork(_ url: URL?, size: Int) -> URL? {
        guard let url else { return nil }
        var text = url.absoluteString
        if text.contains("googleusercontent.com") {
            guard let equal = text.lastIndex(of: "="),
                  !text[text.index(after: equal)...].contains("/") else {
                return URL(string: text + "=w\(size)-h\(size)-l90-rj")
            }
            let head = String(text[...equal])
            let parts = text[text.index(after: equal)...]
                .split(separator: "-").map { part -> String in
                    let part = String(part)
                    let digits = part.dropFirst()
                    guard let first = part.first,
                          "whs".contains(first),
                          !digits.isEmpty,
                          digits.allSatisfy(\.isNumber) else {
                        return part
                    }
                    return "\(first)\(size)"
                }
            return URL(string: head + parts.joined(separator: "-"))
        }
        if size >= 480, text.contains("i.ytimg.com/vi/") {
            for name in ["hqdefault", "mqdefault", "sddefault",
                         "hq720", "default"] {
                if let range = text.range(of: "/\(name).jpg") {
                    text.replaceSubrange(range, with: "/maxresdefault.jpg")
                    if let query = text.firstIndex(of: "?") {
                        text = String(text[..<query])
                    }
                    break
                }
            }
            return URL(string: text)
        }
        return url
    }

    private func loadLyrics(_ track: VideoItem) {
        let id = track.id
        guard lyricsCache[id] == nil,
              !lyricsFailedIDs.contains(id),
              lyricsLoadingID != id else { return }
        lyricsLoadingID = id
        let duration = player.duration > 0
            ? player.duration
            : Double(track.durationSeconds ?? 0)
        Task {
            let result = await api.lyrics(track: track,
                                          duration: duration)
            if let result {
                lyricsCache[id] = result
            } else {
                lyricsFailedIDs.insert(id)
            }
            if lyricsLoadingID == id { lyricsLoadingID = nil }
        }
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
        recordRecent(video)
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
        musicSearchHistory.removeAll { $0 == text }
        musicSearchHistory.insert(text, at: 0)
        musicSearchHistory = Array(musicSearchHistory.prefix(20))
        UserDefaults.standard.set(musicSearchHistory,
                                  forKey: Self.searchHistoryKey)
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

/// 再生バー下端の細い進捗線（PlaybackClockだけ購読）
private struct MusicBarProgress: View {
    @ObservedObject var player: PlayerController
    @ObservedObject private var clock: PlaybackClock

    init(player: PlayerController) {
        self.player = player
        _clock = ObservedObject(wrappedValue: player.clock)
    }

    var body: some View {
        GeometryReader { geo in
            let ratio = player.duration > 0
                ? min(max(clock.currentTime / player.duration, 0), 1) : 0
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.25))
                Capsule().fill(YTColor.red)
                    .frame(width: geo.size.width * ratio)
            }
        }
        .frame(height: 2.5)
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

struct MusicItem: Identifiable, Hashable, Codable {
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

struct SyncedLyricLine: Identifiable {
    var id: Int
    var time: Double
    var text: String
}

struct MusicLyrics {
    var text: String
    var footer: String?
    /// 同期歌詞（LRCLIB）。空ならプレーンテキスト表示
    var lines: [SyncedLyricLine] = []
}

/// 同期歌詞表示。再生位置の行をハイライトし自動スクロール。
/// 現在行は行の開始〜次行の時間から文字位置を推定し、
/// 歌い終わった分だけ色を進める（BitChord風の文字追従。
/// LRCLIBは行単位の時刻しか持たないため文字単位は推定）。
/// 行タップでその位置へシーク。位置更新はPlaybackClockだけ購読
private struct SyncedLyricsView: View {
    @ObservedObject var player: PlayerController
    @ObservedObject private var clock: PlaybackClock
    let lines: [SyncedLyricLine]
    let footer: String?
    /// 手動スクロール直後は自動スクロールを止める（秒）
    @State private var manualScrollAt: Date?

    init(player: PlayerController, lines: [SyncedLyricLine],
         footer: String?) {
        self.player = player
        _clock = ObservedObject(wrappedValue: player.clock)
        self.lines = lines
        self.footer = footer
    }

    private var currentIndex: Int {
        // linesは時刻昇順。二分探索で現在行を求める
        var lo = 0
        var hi = lines.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if lines[mid].time <= clock.currentTime {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        return lo - 1
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    ForEach(lines) { line in
                        let isCurrent = line.id == currentIndex
                        Group {
                            if isCurrent, !line.text.isEmpty {
                                KaraokeLyricLineView(
                                    player: player,
                                    text: line.text,
                                    start: line.time,
                                    end: line.id + 1 < lines.count
                                        ? lines[line.id + 1].time
                                        : line.time + 4)
                            } else {
                                Text(line.text.isEmpty ? "♪" : line.text)
                                    .font(isCurrent
                                          ? .title3.bold() : .body)
                                    .foregroundColor(
                                        isCurrent
                                            ? .white
                                            : Color.white.opacity(0.45))
                            }
                        }
                            .lineSpacing(4)
                            .frame(maxWidth: .infinity,
                                   alignment: .leading)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                player.seek(to: line.time)
                                if !player.isPlaying { player.play() }
                            }
                            .id(line.id)
                    }
                    if let footer {
                        Text(footer)
                            .font(.caption).foregroundColor(.gray)
                            .padding(.top, 8)
                    }
                }
                .padding(.horizontal, 28)
                .padding(.vertical, 24)
            }
            .simultaneousGesture(
                DragGesture(minimumDistance: 8)
                    .onChanged { _ in manualScrollAt = Date() })
            .onChange(of: currentIndex) { _, index in
                guard index >= 0 else { return }
                if let manualScrollAt,
                   Date().timeIntervalSince(manualScrollAt) < 5 {
                    return
                }
                withAnimation(.easeInOut(duration: 0.35)) {
                    proxy.scrollTo(index, anchor: .center)
                }
            }
            .onAppear {
                if currentIndex >= 0 {
                    proxy.scrollTo(currentIndex, anchor: .center)
                }
            }
        }
    }
}

/// 現在行の文字追従。行の開始〜次行開始の時間を文字数で
/// 割り、再生位置に応じて歌い終わった文字から白くしていく。
/// 位置は0.25秒ごとのPlaybackClock更新をアンカーに実速度で
/// 補間し（弾幕と同じ方式）、現在行だけ30fpsで描き直す。
/// 一時停止中はTimelineViewを止めるので負荷はほぼ無い
private struct KaraokeLyricLineView: View {
    @ObservedObject var player: PlayerController
    @ObservedObject private var clock: PlaybackClock
    let text: String
    let start: Double
    let end: Double

    // 補間アンカー: (メディア時刻, その時点の壁時計, 実速度)
    @State private var anchorMedia: Double = 0
    @State private var anchorWall: Date = Date()
    @State private var anchorRate: Double = 1

    init(player: PlayerController, text: String,
         start: Double, end: Double) {
        self.player = player
        _clock = ObservedObject(wrappedValue: player.clock)
        self.text = text
        self.start = start
        self.end = end
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0,
                                paused: !player.isPlaying)) { context in
            Text(attributed(at: interpolatedTime(at: context.date)))
                .font(.title3.bold())
        }
        .onChange(of: clock.currentTime) { _, newValue in
            // シーク等の大きな跳びは即アンカー更新、通常は緩やかに
            // 寄せる（補正を強くすると色の進みが跳んで見える）
            let predicted = interpolatedTime(at: Date())
            if abs(newValue - predicted) > 0.6 || !player.isPlaying {
                anchorMedia = newValue
            } else {
                anchorMedia = predicted + (newValue - predicted) * 0.25
            }
            anchorWall = Date()
            anchorRate = Double(player.effectiveRate)
        }
        .onChange(of: player.effectiveRate) { _, newRate in
            anchorMedia = interpolatedTime(at: Date())
            anchorWall = Date()
            anchorRate = Double(newRate)
        }
        .onChange(of: player.isPlaying) { _, _ in
            anchorMedia = player.currentTime
            anchorWall = Date()
            anchorRate = Double(player.effectiveRate)
        }
        .onAppear {
            anchorMedia = player.currentTime
            anchorWall = Date()
            anchorRate = Double(player.effectiveRate)
        }
    }

    private func interpolatedTime(at date: Date) -> Double {
        guard player.isPlaying else { return player.currentTime }
        return anchorMedia
            + date.timeIntervalSince(anchorWall) * anchorRate
    }

    /// 空白・句読点は短く、通常の文字は1として重み付けする
    private static func weight(of character: Character) -> Double {
        if character.isWhitespace { return 0.4 }
        if "。、！？!?.,…・「」『』（）()".contains(character) {
            return 0.4
        }
        return 1
    }

    private func attributed(at now: Double) -> AttributedString {
        let characters = Array(text)
        let weights = characters.map { Self.weight(of: $0) }
        let total = weights.reduce(0, +)
        guard total > 0 else { return AttributedString(text) }
        // 次行まで間奏等で長く空く行は、文字数から見た上限で
        // 歌い終わらせる（無音区間を色が這い続けないように）。
        // 上限より短い行は次行開始までの実時間で割る
        let span = max(end - start, 0.1)
        let duration = min(span, max(1.2, total * 0.4))
        let progress = min(max((now - start) / duration, 0), 1)
        let filled = progress * total
        var result = AttributedString()
        var cursor = 0.0
        for (character, weight) in zip(characters, weights) {
            let next = cursor + weight
            let opacity: Double
            if next <= filled {
                opacity = 1
            } else if cursor >= filled {
                opacity = 0.45
            } else {
                // 境界の文字は進んだ分だけ濃くして滑らかに繋ぐ
                opacity = 0.45 + 0.55 * (filled - cursor) / weight
            }
            var segment = AttributedString(String(character))
            segment.foregroundColor = Color.white.opacity(opacity)
            result += segment
            cursor = next
        }
        return result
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

    /// 歌詞取得。まず外部の同期歌詞（LRCLIB、BitChord等と
    /// 同じ方式）を取り、無ければ公式歌詞タブのプレーン
    /// テキストへフォールバックする。どちらも無ければnil
    func lyrics(track: VideoItem, duration: Double) async -> MusicLyrics? {
        let plainCandidate = await syncedLyrics(track: track,
                                                duration: duration)
        if let plainCandidate, !plainCandidate.lines.isEmpty {
            return plainCandidate
        }
        if let official = await officialLyrics(videoID: track.id) {
            return official
        }
        return plainCandidate
    }

    /// LRCLIB（lrclib.net）の同期歌詞。曲名＋アーティスト名で
    /// 検索し、長さが近い候補のsyncedLyrics（LRC形式）を採用。
    /// 同期が無い候補しか無ければプレーン歌詞を返す
    /// （呼び出し側で公式を優先する）
    private func syncedLyrics(track: VideoItem,
                              duration: Double) async -> MusicLyrics? {
        let candidates = Self.titleArtistCandidates(track: track)
        var plain: MusicLyrics?
        for (title, artist) in candidates {
            guard let results = await lrclibSearch(title: title,
                                                   artist: artist)
            else { continue }
            let ranked = results.sorted { a, b in
                Self.lrclibScore(a, title: title, artist: artist,
                                 duration: duration)
                    > Self.lrclibScore(b, title: title, artist: artist,
                                       duration: duration)
            }
            for result in ranked {
                // 長さが大きく違う候補は別バージョンとして除く
                if duration > 0,
                   let length = result["duration"] as? Double,
                   abs(length - duration) > 15 {
                    continue
                }
                if result["instrumental"] as? Bool == true {
                    continue
                }
                if let synced = result["syncedLyrics"] as? String,
                   !synced.isEmpty {
                    let lines = Self.parseLRC(synced)
                    if lines.count >= 3 {
                        return MusicLyrics(
                            text: lines.map(\.text)
                                .joined(separator: "\n"),
                            footer: "同期歌詞: LRCLIB",
                            lines: lines)
                    }
                }
                if plain == nil,
                   let text = result["plainLyrics"] as? String,
                   !text.isEmpty {
                    plain = MusicLyrics(text: text,
                                        footer: "歌詞: LRCLIB")
                }
            }
            if plain != nil { break }
        }
        return plain
    }

    private func lrclibSearch(title: String,
                              artist: String) async -> [[String: Any]]? {
        var components = URLComponents(
            string: "https://lrclib.net/api/search")
        var query = [URLQueryItem(name: "track_name", value: title)]
        if !artist.isEmpty {
            query.append(URLQueryItem(name: "artist_name",
                                      value: artist))
        }
        components?.queryItems = query
        guard let url = components?.url else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 12
        request.setValue("YTLite/0.4.0 (https://github.com/386612/yt-lite)",
                         forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await URLSession.shared
                .data(for: request),
              let http = response as? HTTPURLResponse,
              http.statusCode == 200,
              let json = (try? JSONSerialization.jsonObject(with: data))
                as? [[String: Any]]
        else { return nil }
        return json
    }

    /// 候補の採点。同期歌詞あり・曲名/アーティスト一致・
    /// 長さの近さを優先する
    private static func lrclibScore(_ result: [String: Any],
                                    title: String, artist: String,
                                    duration: Double) -> Double {
        var score = 0.0
        if let synced = result["syncedLyrics"] as? String,
           !synced.isEmpty {
            score += 100
        }
        let name = normalize(result["trackName"] as? String ?? "")
        if name == normalize(title) { score += 30 }
        else if name.contains(normalize(title))
                    || normalize(title).contains(name) { score += 10 }
        let resultArtist = normalize(result["artistName"] as? String ?? "")
        if !artist.isEmpty {
            if resultArtist == normalize(artist) { score += 30 }
            else if resultArtist.contains(normalize(artist))
                        || normalize(artist).contains(resultArtist) {
                score += 10
            }
        }
        if duration > 0, let length = result["duration"] as? Double {
            let diff = abs(length - duration)
            // 10秒以上ずれていたら別バージョンの可能性が高い
            score += max(0, 40 - diff * 4)
            if diff > 15 { score -= 60 }
        }
        if result["instrumental"] as? Bool == true { score -= 200 }
        return score
    }

    private static func normalize(_ text: String) -> String {
        text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics
                .union(CharacterSet(charactersIn: "ぁ-んァ-ヶ一-龠々ー"))
                .inverted)
            .joined()
    }

    /// 曲名・アーティスト名の候補を作る。タイトルは
    /// 「アーティスト - 曲名」形式や括弧付き注記を落とし、
    /// チャンネル名（subtitle）は「•」以降と「- Topic」を落とす
    private static func titleArtistCandidates(
        track: VideoItem) -> [(String, String)] {
        var artist = track.channelTitle
            .components(separatedBy: "•").first ?? ""
        artist = artist.trimmingCharacters(in: .whitespaces)
        if artist.hasSuffix("- Topic") {
            artist = String(artist.dropLast(8))
                .trimmingCharacters(in: .whitespaces)
        }
        let title = cleanTitle(track.title)
        var candidates: [(String, String)] = []
        // 「アーティスト - 曲名」形式
        for separator in [" - ", " – ", " — "] {
            if let range = title.range(of: separator) {
                let head = String(title[..<range.lowerBound])
                    .trimmingCharacters(in: .whitespaces)
                let tail = String(title[range.upperBound...])
                    .trimmingCharacters(in: .whitespaces)
                if !head.isEmpty, !tail.isEmpty {
                    candidates.append((tail, head))
                    candidates.append((head, tail))
                }
                break
            }
        }
        candidates.append((title, artist))
        if !artist.isEmpty {
            candidates.append((title, ""))
        }
        // 重複を除く
        var seen = Set<String>()
        return candidates.filter {
            seen.insert($0.0 + "\u{1}" + $0.1).inserted
        }
    }

    private static func cleanTitle(_ title: String) -> String {
        var result = title
        // 括弧内の注記（Official Video等）を落とす
        for (open, close) in [("(", ")"), ("[", "]"),
                              ("【", "】"), ("（", "）")] {
            while let start = result.range(of: open),
                  let end = result.range(
                    of: close,
                    range: start.upperBound..<result.endIndex) {
                let inner = result[start.upperBound..<end.lowerBound]
                    .lowercased()
                let keywords = ["official", "video", "audio", "mv",
                                "lyric", "歌詞", "字幕", "hd", "4k",
                                "full", "ver.", "version", "remaster",
                                "visualizer", "topic"]
                if keywords.contains(where: { inner.contains($0) }) {
                    result.removeSubrange(start.lowerBound..<end.upperBound)
                } else {
                    break
                }
            }
        }
        return result.trimmingCharacters(in: .whitespaces)
    }

    /// LRC形式（[mm:ss.xx] 本文）をパースする。
    /// 1行に複数タイムスタンプがある形式にも対応
    private static func parseLRC(_ text: String) -> [SyncedLyricLine] {
        var entries: [(Double, String)] = []
        for rawLine in text.components(separatedBy: "\n") {
            var rest = Substring(rawLine)
            var times: [Double] = []
            while rest.hasPrefix("["),
                  let close = rest.firstIndex(of: "]") {
                let tag = rest[rest.index(after: rest.startIndex)..<close]
                let parts = tag.split(separator: ":")
                guard parts.count == 2,
                      let minutes = Double(parts[0]),
                      let seconds = Double(parts[1]) else { break }
                times.append(minutes * 60 + seconds)
                rest = rest[rest.index(after: close)...]
            }
            guard !times.isEmpty else { continue }
            let body = rest.trimmingCharacters(in: .whitespaces)
            for time in times {
                entries.append((time, body))
            }
        }
        entries.sort { $0.0 < $1.0 }
        return entries.enumerated().map { index, entry in
            SyncedLyricLine(id: index, time: entry.0, text: entry.1)
        }
    }

    /// 公式歌詞。next応答の歌詞タブ（browseIdがMPLYt…）を
    /// browseするとmusicDescriptionShelfRendererに本文と
    /// 提供元（Musixmatch等）が入る（ゲスト取得可、2026-12-17
    /// VM実測）。同期歌詞ではなくプレーンテキストのみ。
    /// 歌詞が無い曲はnil
    private func officialLyrics(videoID: String) async -> MusicLyrics? {

        guard let next = try? await post(
            "next", body: ["videoId": videoID, "isAudioOnly": true])
        else { return nil }
        var browseID: String?
        Self.walk(next) { dict in
            if browseID == nil,
               let id = dict["browseId"] as? String,
               id.hasPrefix("MPLYt") {
                browseID = id
            }
        }
        guard let browseID,
              let json = try? await post(
                "browse", body: ["browseId": browseID])
        else { return nil }
        var result: MusicLyrics?
        Self.walk(json) { dict in
            guard result == nil,
                  let shelf = dict["musicDescriptionShelfRenderer"]
                      as? [String: Any],
                  let body = Self.text(shelf["description"])
            else { return }
            result = MusicLyrics(text: body,
                                 footer: Self.text(shelf["footer"]))
        }
        return result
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
