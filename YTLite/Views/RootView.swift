import SwiftUI

/// 公式アプリと同じ5タブ構成
struct RootView: View {
    @State private var selectedTab = 0

    var body: some View {
        TabView(selection: $selectedTab) {
            HomeView(selectedTab: $selectedTab)
                .tabItem { Label("ホーム", systemImage: "house") }
                .tag(0)

            ShortsPlaceholderView()
                .tabItem { Label("ショート", systemImage: "bolt.square") }
                .tag(1)

            CreatePlaceholderView()
                .tabItem { Label("", systemImage: "plus.circle") }
                .tag(2)

            SubscriptionsView(selectedTab: $selectedTab)
                .tabItem { Label("登録チャンネル", systemImage: "rectangle.stack") }
                .tag(3)

            MyPageView()
                .tabItem { Label("マイページ", systemImage: "person.crop.circle") }
                .tag(4)
        }
        .tint(.white)
        .background(Color.black)
    }
}
