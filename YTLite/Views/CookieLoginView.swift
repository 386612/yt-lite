import SwiftUI
import WebKit

/// アプリ内Cookieログイン。
/// WKWebViewでYouTube/Googleのログイン画面を開き、ログイン後に
/// youtube.comへ戻った時点でCookie（SAPISID等）を自動取得して保存する。
/// Googleは埋め込みWebViewでのログインをブロックすることがあるため
/// デスクトップUAを使う。ブロックされた場合は貼り付け方式に誘導する。
struct CookieLoginView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.ytLiquidGlass) private var liquidGlass
    @State private var status = L("Googleアカウントでログインしてください。")
    @State private var blocked = false
    /// 取得したCookie文字列を受け取る
    var onSuccess: (String) -> Void

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                CookieLoginWebView(status: $status, blocked: $blocked) { cookies in
                    onSuccess(cookies)
                    dismiss()
                }
                Divider()
                Text(blocked
                     ? L("この画面ではログインがブロックされました。設定画面の貼り付け方式（PCブラウザのCookie）を使ってください。")
                     : status)
                    .font(.caption)
                    .foregroundColor(blocked ? .red : .gray)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            }
            .navigationTitle(LK("Cookieログイン"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(L("キャンセル")) { dismiss() }
                }
                .ytToolbarGlass(liquidGlass)
            }
        }
    }
}

private struct CookieLoginWebView: UIViewRepresentable {
    @Binding var status: String
    @Binding var blocked: Bool
    var onSuccess: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(status: $status, blocked: $blocked, onSuccess: onSuccess)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.preferences.javaScriptCanOpenWindowsAutomatically = true
        let webView = WKWebView(frame: .zero, configuration: config)
        // 埋め込みWebView判定を避けるためデスクトップSafariのUAにする
        webView.customUserAgent =
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) "
            + "AppleWebKit/605.1.15 (KHTML, like Gecko) "
            + "Version/17.4 Safari/605.1.15"
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = true
        let url = URL(string:
            "https://www.youtube.com/signin?action_handle_signin=true"
            + "&app=desktop&hl=ja"
            + "&next=https%3A%2F%2Fwww.youtube.com%2F")!
        webView.load(URLRequest(url: url))
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        private let status: Binding<String>
        private let blocked: Binding<Bool>
        private let onSuccess: (String) -> Void
        private var captured = false

        init(status: Binding<String>, blocked: Binding<Bool>,
             onSuccess: @escaping (String) -> Void) {
            self.status = status
            self.blocked = blocked
            self.onSuccess = onSuccess
        }

        // ポップアップは同じWebViewで開く
        func webView(_ webView: WKWebView,
                     createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction,
                     windowFeatures: WKWindowFeatures) -> WKWebView? {
            if navigationAction.targetFrame == nil {
                webView.load(navigationAction.request)
            }
            return nil
        }

        func webView(_ webView: WKWebView,
                     didFinish navigation: WKNavigation!) {
            guard let url = webView.url, let host = url.host else { return }
            if host.hasSuffix("youtube.com") {
                captureCookies(from: webView)
            } else if host.hasSuffix("google.com") {
                detectBlockedPage(in: webView)
            }
        }

        func webView(_ webView: WKWebView,
                     didFail navigation: WKNavigation!,
                     withError error: Error) {
            status.wrappedValue = Lf("読み込みに失敗しました: %@", "\(error.localizedDescription)")
        }

        func webView(_ webView: WKWebView,
                     didFailProvisionalNavigation navigation: WKNavigation!,
                     withError error: Error) {
            status.wrappedValue = Lf("読み込みに失敗しました: %@", "\(error.localizedDescription)")
        }

        /// youtube.comに戻ったらCookieを確認し、SAPISIDがあれば取得完了。
        private func captureCookies(from webView: WKWebView) {
            guard !captured else { return }
            let store = webView.configuration.websiteDataStore.httpCookieStore
            store.getAllCookies { [weak self] cookies in
                guard let self, !self.captured else { return }
                let youtubeCookies = cookies.filter {
                    $0.domain.hasSuffix("youtube.com")
                }
                let hasSAPISID = youtubeCookies.contains {
                    $0.name == "SAPISID" || $0.name == "__Secure-3PAPISID"
                }
                guard hasSAPISID else {
                    self.status.wrappedValue =
                        L("ログインが完了すると自動で取得します。")
                    return
                }
                self.captured = true
                // 同名が複数ある場合はyoutube.com側を優先して1つに絞る
                var seen = Set<String>()
                var pairs: [String] = []
                for cookie in youtubeCookies.sorted(by: {
                    $0.domain.count > $1.domain.count
                }) where !seen.contains(cookie.name) {
                    seen.insert(cookie.name)
                    pairs.append("\(cookie.name)=\(cookie.value)")
                }
                self.status.wrappedValue = L("Cookieを取得しました。")
                self.onSuccess(pairs.joined(separator: "; "))
            }
        }

        /// Googleの「安全でないブラウザ」ブロック画面を検出する。
        private func detectBlockedPage(in webView: WKWebView) {
            webView.evaluateJavaScript(
                "document.body ? document.body.innerText.slice(0, 4000) : ''"
            ) { [weak self] result, _ in
                guard let self, let text = result as? String else { return }
                let markers = [
                    "安全でないブラウザ",
                    "not be secure",
                    "Couldn't sign in",
                    "ログインできませんでした",
                    "disallowed_useragent",
                ]
                if markers.contains(where: { text.contains($0) }) {
                    self.blocked.wrappedValue = true
                }
            }
        }
    }
}

/// Cookie削除時にWebView側のログイン状態も消す。
enum CookieLoginStore {
    static func clearWebViewCookies() {
        let store = WKWebsiteDataStore.default()
        store.httpCookieStore.getAllCookies { cookies in
            for cookie in cookies where cookie.domain.hasSuffix("youtube.com")
                || cookie.domain.hasSuffix("google.com") {
                store.httpCookieStore.delete(cookie)
            }
        }
    }
}
