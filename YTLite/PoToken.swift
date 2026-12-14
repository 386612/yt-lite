import Foundation
import WebKit

/// PO Token（Proof of Origin Token）生成。
/// ゲスト経路がbot判定（LOGIN_REQUIRED）された時の最終手段。
/// 隠しWKWebView（youtube.comオリジン）の中でBotGuardを実行し、
/// integrity tokenを取得してセッション／コンテンツ束縛トークンを発行する。
/// フローはVMで実測検証済み（2026-12-14）:
///   POST youtube.com/api/jnn/v1/Create [requestKey] → BotGuard VM実行
///   → snapshot → POST /api/jnn/v1/GenerateIT → integrity token
///   → minter(identifier) でトークン発行（integrity tokenは約12時間有効）
@MainActor
final class PoTokenGenerator: NSObject, WKNavigationDelegate {
    static let shared = PoTokenGenerator()

    private var webView: WKWebView?
    private var loadContinuation: CheckedContinuation<Bool, Never>?
    private var minting = false

    private override init() { super.init() }

    /// identifier（visitorDataまたはvideoId）に束縛したPO Tokenを発行する。
    /// 失敗時はnil（呼び出し側は埋め込みフォールバックへ）。
    func mint(identifier: String) async -> String? {
        // 同時発行は直列化（WebViewは1つ）
        while minting {
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        minting = true
        defer { minting = false }

        guard await ensureWebView() else { return nil }
        guard let webView else { return nil }
        do {
            let result = try await withThrowingTaskGroup(of: Any?.self) { group in
                group.addTask { @MainActor in
                    try await webView.callAsyncJavaScript(
                        "return await __poMint(identifier);",
                        arguments: ["identifier": identifier],
                        in: nil, contentWorld: .page)
                }
                group.addTask {
                    try await Task.sleep(nanoseconds: 25_000_000_000)
                    throw CancellationError()
                }
                let value = try await group.next() ?? nil
                group.cancelAll()
                return value
            }
            if let token = result as? String, !token.isEmpty {
                return token
            }
            return nil
        } catch {
            // 失敗したらWebViewを作り直して次回に備える
            resetWebView()
            return nil
        }
    }

    private func resetWebView() {
        webView?.stopLoading()
        webView = nil
        loadContinuation?.resume(returning: false)
        loadContinuation = nil
    }

    private func ensureWebView() async -> Bool {
        if webView != nil { return true }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 240),
                             configuration: config)
        view.navigationDelegate = self
        // BotGuardはブラウザ環境を見る。デスクトップUAで実行する
        view.customUserAgent =
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) "
            + "AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
        webView = view
        let html = "<html><head><meta charset=\"utf-8\"></head><body>"
            + "<script>\(Self.script)</script></body></html>"
        return await withCheckedContinuation { continuation in
            loadContinuation = continuation
            view.loadHTMLString(html, baseURL: URL(string: "https://www.youtube.com/"))
            // 読み込みが終わらない場合の保険
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                guard let self, self.loadContinuation != nil else { return }
                self.loadContinuation?.resume(returning: false)
                self.loadContinuation = nil
                self.resetWebView()
            }
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loadContinuation?.resume(returning: true)
        loadContinuation = nil
    }

    func webView(_ webView: WKWebView,
                 didFail navigation: WKNavigation!, withError error: Error) {
        loadContinuation?.resume(returning: false)
        loadContinuation = nil
    }

    func webView(_ webView: WKWebView,
                 didFailProvisionalNavigation navigation: WKNavigation!,
                 withError error: Error) {
        loadContinuation?.resume(returning: false)
        loadContinuation = nil
    }

    /// BotGuard実行フロー。VM（Node+jsdom）で実測検証したJSをそのまま使う。
    private static let script = #"""
    window.__po = { minter: null, expires: 0 };
    async function __poInit() {
      if (window.__po.minter && Date.now() < window.__po.expires) return;
      const requestKey = 'O43z0dpjhgX20SCx4KAo';
      const headers = {
        'content-type': 'application/json+protobuf',
        'x-goog-api-key': 'AIzaSyDyT5W0Jh49F30Pqqtyfdf7pDLFKLJoAnw',
        'x-user-agent': 'grpc-web-javascript/0.1'
      };
      const createRes = await fetch('https://www.youtube.com/api/jnn/v1/Create', {
        method: 'POST', headers, body: JSON.stringify([requestKey])
      });
      if (!createRes.ok) throw new Error('Create HTTP ' + createRes.status);
      const raw = await createRes.json();
      let data;
      if (raw.length > 1 && typeof raw[1] === 'string') {
        const bin = atob(raw[1]);
        const bytes = new Uint8Array(bin.length);
        for (let i = 0; i < bin.length; i++) bytes[i] = (bin.charCodeAt(i) + 97) & 0xff;
        data = JSON.parse(new TextDecoder().decode(bytes));
      } else {
        data = raw[0];
      }
      const wrappedScript = data[1], wrappedUrl = data[2];
      const program = data[4], globalName = data[5];
      let script = Array.isArray(wrappedScript)
        ? wrappedScript.find(v => typeof v === 'string') : null;
      if (!script && Array.isArray(wrappedUrl)) {
        const url = wrappedUrl.find(v => typeof v === 'string');
        script = await (await fetch(url.startsWith('http') ? url : 'https:' + url)).text();
      }
      new Function(script)();
      const vm = window[globalName] || globalThis[globalName];
      let resolveFns;
      const fnsPromise = new Promise(r => resolveFns = r);
      const setup = (asyncSnapshot) => resolveFns({ asyncSnapshot });
      const noop = () => {};
      await vm.a(program, setup, true, undefined, noop, [[], []],
                 undefined, false, [noop, noop, noop, noop, noop]);
      const fns = await fnsPromise;
      const webPoSignalOutput = [];
      const botguardResponse = await new Promise((resolve, reject) => {
        fns.asyncSnapshot(resolve, [undefined, undefined, webPoSignalOutput, undefined]);
        setTimeout(() => reject(new Error('snapshot timeout')), 10000);
      });
      const itRes = await fetch('https://www.youtube.com/api/jnn/v1/GenerateIT', {
        method: 'POST', headers,
        body: JSON.stringify([requestKey, botguardResponse])
      });
      if (!itRes.ok) throw new Error('GenerateIT HTTP ' + itRes.status);
      const itJson = await itRes.json();
      const integrityToken = itJson[0], ttl = itJson[1];
      const b64ToU8 = s => {
        s = s.replace(/-/g, '+').replace(/_/g, '/');
        while (s.length % 4) s += '=';
        const bin = atob(s);
        const u = new Uint8Array(bin.length);
        for (let i = 0; i < bin.length; i++) u[i] = bin.charCodeAt(i);
        return u;
      };
      window.__po.minter = await webPoSignalOutput[0](b64ToU8(integrityToken));
      window.__po.expires = Date.now() + ((ttl || 3600) - 300) * 1000;
    }
    async function __poMint(identifier) {
      await __poInit();
      const result = await window.__po.minter(new TextEncoder().encode(identifier));
      let bin = '';
      result.forEach(b => bin += String.fromCharCode(b));
      return btoa(bin).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
    }
    """#
}
