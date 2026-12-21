import Foundation
import UIKit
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

    struct MintResult {
        var token: String? = nil
        var diagnostic: String = ""
    }

    private var webView: WKWebView?
    private var loadContinuation: CheckedContinuation<Bool, Never>?
    private var minting = false
    /// 発行中のタスク。呼び出し側が短時間で諦めても
    /// BotGuard初期化自体は裏で続け、完了したら
    /// キャッシュへ入れる（次の再生・HDR取得で使う）。
    /// 以前は1秒タイムアウトで呼び出しを打ち切り、
    /// さらに5分間発行自体を抑制していたため、初回再生で
    /// GVS PO Tokenがほぼ付かず、HDR／2160pの取得が
    /// 先頭約60秒分を超えた所で403になってSDRへ
    /// 落ちる形になっていた
    private var mintTask: Task<String?, Never>? = nil
    private var lastLoadError = ""
    /// 発行済みトークンのキャッシュ（identifier別）。
    /// GVS用セッション束縛トークンは同じvisitorDataで再利用できるため、
    /// 動画ごとに発行し直して再生開始を待たせない
    private var tokenCache: [String: (token: String, expires: Date)] = [:]
    /// 生成失敗後の抑制期限。失敗し続けている環境で動画を開くたび
    /// タイムアウトまで待つと再生開始が毎回数秒遅れるため、
    /// 一度失敗したらしばらく生成自体を試みない（詳細診断経路は除く）
    private var mintSuppressedUntil = Date.distantPast

    private override init() { super.init() }


    /// 起動時にWebViewだけ用意しておく（最初のmintを速くする）。
    /// BotGuard実行（Create/GenerateIT）は最初のmintまで遅らせる。
    func warmUp() {
        // WebView用意だけでなくBotGuard初期化（Create/GenerateIT）まで
        // バックグラウンドで済ませる。初回mintが再生開始を数秒止めるため
        Task {
            _ = await mintQuick(identifier: "warmup",
                                timeoutSeconds: 25)
        }
    }

    /// 発行済みキャッシュだけを返す（待たない）。
    /// HLS再生開始をトークン発行待ちで止めないための確認用
    func cachedToken(identifier: String) -> String? {
        guard let cached = tokenCache[identifier],
              cached.expires > Date() else { return nil }
        return cached.token
    }

    /// 通常再生用: timeoutSecondsまで待って発行する。
    /// 間に合わなければnilで進むが、発行自体は裏で続けて
    /// 完了したらキャッシュへ入れる（短い待ちで諦めた
    /// だけで5分間抑制し、HDR取得が403になる形を避ける）。
    /// minter初期化済みならローカル発行で高速。
    func mintQuick(identifier: String,
                   timeoutSeconds: TimeInterval = 1) async -> String? {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while !Task.isCancelled {
            if let token = cachedToken(identifier: identifier) {
                return token
            }
            // 生成失敗が続いている間は即座に諦める
            // （再生開始を止めない）
            guard Date() >= mintSuppressedUntil else { return nil }
            if mintTask == nil, !minting {
                minting = true
                mintTask = Task { [weak self] in
                    guard let self else { return nil }
                    let result = await self.mintOnce(
                        identifier: identifier, kind: "束縛",
                        timeoutSeconds: 25)
                    if let token = result.token, !token.isEmpty {
                        self.tokenCache[identifier] = (
                            token,
                            Date().addingTimeInterval(20 * 60))
                    } else {
                        self.mintSuppressedUntil =
                            Date().addingTimeInterval(5 * 60)
                    }
                    self.minting = false
                    self.mintTask = nil
                    return result.token
                }
            }
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { return nil }
            // 他のidentifierの発行が終わったら、自分の分を
            // 改めて発行する（minter初期化済みなら高速）
            do {
                try await Task.sleep(
                    nanoseconds: UInt64(min(remaining, 0.05)
                                        * 1_000_000_000))
            } catch {
                // 呼び出し側の取消しでは待ちだけ止める。
                // 発行本体（mintTask）は裏で続け、完了したら
                // キャッシュへ入る
                return nil
            }
        }
        return nil
    }

    /// 失敗理由まで返す版。実機では生成失敗と「生成できたがbot判定が
    /// 解けない」を切り分ける必要があるため、理由を診断文へ出す。
    func mintDetailed(identifier: String, kind: String) async -> MintResult {
        // 同時発行は直列化（WebViewは1つ）
        while minting {
            if Task.isCancelled {
                return MintResult(diagnostic: "キャンセル")
            }
            do {
                try await Task.sleep(nanoseconds: 200_000_000)
            } catch {
                return MintResult(diagnostic: "キャンセル")
            }
        }
        if Task.isCancelled {
            return MintResult(diagnostic: "キャンセル")
        }
        minting = true
        defer { minting = false }

        var failures: [String] = []
        // 初回失敗時はWebViewを作り直して1回だけ再試行する
        // （隠しWebViewの初期化失敗・BotGuard側の一時失敗対策）。
        for attempt in 1...2 {
            let result = await mintOnce(identifier: identifier, kind: kind)
            if Task.isCancelled {
                return MintResult(diagnostic: "キャンセル")
            }
            if let token = result.token, !token.isEmpty {
                tokenCache[identifier] = (
                    token, Date().addingTimeInterval(20 * 60))
                let retry = attempt > 1 ? "（再試行で成功）" : ""
                return MintResult(
                    token: token,
                    diagnostic: "\(kind)生成成功 len=\(token.count)\(retry)")
            }
            failures.append("\(attempt)回目: \(result.diagnostic)")
            resetWebView()
        }
        return MintResult(
            diagnostic: "\(kind)生成失敗（" + failures.joined(separator: " / ") + "）")
    }

    private func mintOnce(identifier: String, kind: String, timeoutSeconds: UInt64 = 25) async -> MintResult {
        guard await ensureWebView() else {
            return MintResult(diagnostic: lastLoadError.isEmpty
                ? "WebView初期化失敗" : "WebView初期化失敗: \(lastLoadError)")
        }
        guard let webView else {
            return MintResult(diagnostic: "WebView無し")
        }
        do {
            let result = try await withThrowingTaskGroup(of: Any?.self) { group in
                group.addTask { @MainActor in
                    try await webView.callAsyncJavaScript(
                        "return await __poMint(identifier);",
                        arguments: ["identifier": identifier],
                        in: nil, contentWorld: .page)
                }
                group.addTask {
                    try await Task.sleep(nanoseconds: timeoutSeconds * 1_000_000_000)
                    throw CancellationError()
                }
                let value = try await group.next() ?? nil
                group.cancelAll()
                return value
            }
            // JS側は {ok, token, stage, error} のJSON文字列を返す
            guard let text = result as? String,
                  let data = text.data(using: .utf8),
                  let json = (try? JSONSerialization.jsonObject(with: data))
                    as? [String: Any] else {
                return MintResult(
                    diagnostic: "JS応答が不正（\(String(describing: result))）")
            }
            if (json["ok"] as? Bool) == true,
               let token = json["token"] as? String, !token.isEmpty {
                return MintResult(token: token, diagnostic: "生成成功")
            }
            let stage = (json["stage"] as? String) ?? "不明"
            let error = (json["error"] as? String) ?? "詳細無し"
            return MintResult(diagnostic: "\(stage)で失敗: \(error)")
        } catch is CancellationError {
            return MintResult(diagnostic: "\(timeoutSeconds)秒タイムアウト")
        } catch {
            let nsError = error as NSError
            var message = nsError.localizedDescription
            if let jsMessage = nsError.userInfo["WKJavaScriptExceptionMessage"]
                as? String, !jsMessage.isEmpty {
                message = jsMessage
            }
            return MintResult(
                diagnostic: "JS例外（\(nsError.domain) \(nsError.code)）: \(message)")
        }
    }

    private func resetWebView() {
        webView?.stopLoading()
        webView?.removeFromSuperview()
        webView = nil
        loadContinuation?.resume(returning: false)
        loadContinuation = nil
    }

    private func ensureWebView() async -> Bool {
        if webView != nil { return true }
        lastLoadError = ""
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 240),
                             configuration: config)
        view.navigationDelegate = self
        view.isUserInteractionEnabled = false
        view.alpha = 0.01
        // BotGuardはブラウザ環境を見る。WKWebView実体（WebKit）と
        // 食い違うChrome UAは避け、Safari UAで実行する。
        view.customUserAgent =
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) "
            + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15"
        webView = view
        // 階層外のWKWebViewはJSタイマー等が止まることがあるため、
        // ほぼ透明でウィンドウへ載せる。
        if let window = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .flatMap(\.windows)
            .first(where: \.isKeyWindow) {
            window.addSubview(view)
        }
        // loadHTMLString+baseURLでは実オリジンにならず、youtube.comへの
        // fetchがCORSで落ちる可能性がある。実在するyoutube.comの
        // 軽いページを読み込んでからスクリプトを注入する。
        return await withCheckedContinuation { continuation in
            loadContinuation = continuation
            if let url = URL(string: "https://www.youtube.com/robots.txt") {
                view.load(URLRequest(url: url))
            } else {
                loadContinuation?.resume(returning: false)
                loadContinuation = nil
            }
            // 読み込みが終わらない場合の保険
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                guard let self, self.loadContinuation != nil else { return }
                self.lastLoadError = "ページ読み込み15秒タイムアウト"
                self.loadContinuation?.resume(returning: false)
                self.loadContinuation = nil
                self.resetWebView()
            }
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor [weak self] in
            guard let self, self.loadContinuation != nil else { return }
            do {
                _ = try await webView.evaluateJavaScript(Self.script)
                self.loadContinuation?.resume(returning: true)
            } catch {
                let nsError = error as NSError
                self.lastLoadError =
                    "スクリプト注入失敗: \(nsError.localizedDescription)"
                self.loadContinuation?.resume(returning: false)
            }
            self.loadContinuation = nil
        }
    }

    func webView(_ webView: WKWebView,
                 didFail navigation: WKNavigation!, withError error: Error) {
        lastLoadError = error.localizedDescription
        loadContinuation?.resume(returning: false)
        loadContinuation = nil
    }

    func webView(_ webView: WKWebView,
                 didFailProvisionalNavigation navigation: WKNavigation!,
                 withError error: Error) {
        lastLoadError = error.localizedDescription
        loadContinuation?.resume(returning: false)
        loadContinuation = nil
    }

    /// BotGuard実行フロー。VM（Node+jsdom）で実測検証したJSをそのまま使う。
    private static let script = #"""
    window.__po = { minter: null, expires: 0, stage: 'init' };
    async function __poInit() {
      if (window.__po.minter && Date.now() < window.__po.expires) return;
      window.__po.stage = 'Create';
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
      window.__po.stage = 'VM実行';
      new Function(script)();
      const vm = window[globalName] || globalThis[globalName];
      let resolveFns;
      const fnsPromise = new Promise(r => resolveFns = r);
      const setup = (asyncSnapshot) => resolveFns({ asyncSnapshot });
      const noop = () => {};
      await vm.a(program, setup, true, undefined, noop, [[], []],
                 undefined, false, [noop, noop, noop, noop, noop]);
      window.__po.stage = 'snapshot待ち';
      const fns = await fnsPromise;
      const webPoSignalOutput = [];
      const botguardResponse = await new Promise((resolve, reject) => {
        fns.asyncSnapshot(resolve, [undefined, undefined, webPoSignalOutput, undefined]);
        setTimeout(() => reject(new Error('snapshot timeout')), 10000);
      });
      window.__po.stage = 'GenerateIT';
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
      window.__po.stage = 'minter生成';
      window.__po.minter = await webPoSignalOutput[0](b64ToU8(integrityToken));
      window.__po.expires = Date.now() + ((ttl || 3600) - 300) * 1000;
    }
    async function __poVisitor() {
      try {
        const res = await fetch('https://www.youtube.com/youtubei/v1/visitor_id', {
          method: 'POST',
          headers: { 'content-type': 'application/json' },
          body: JSON.stringify({ context: { client: {
            clientName: 'WEB', clientVersion: '2.20261123.08.00',
            hl: 'ja', gl: 'JP' } } })
        });
        const json = await res.json();
        return (json.responseContext && json.responseContext.visitorData) || '';
      } catch (e) { return ''; }
    }
    async function __poMint(identifier) {
      try {
        await __poInit();
        window.__po.stage = 'mint';
        const result = await window.__po.minter(new TextEncoder().encode(identifier));
        let bin = '';
        result.forEach(b => bin += String.fromCharCode(b));
        const token = btoa(bin).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
        return JSON.stringify({ ok: true, token, stage: '完了' });
      } catch (e) {
        return JSON.stringify({
          ok: false,
          stage: window.__po.stage || '不明',
          error: String((e && e.message) || e)
        });
      }
    }
    """#
}
