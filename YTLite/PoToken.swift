import Foundation
import UIKit
import WebKit
import CryptoKit

/// PO Token（Proof of Origin Token）生成。
/// 隠しWKWebView（youtube.comオリジン）の中でBotGuardを実行し、
/// integrity tokenを取得してセッション／コンテンツ束縛トークンを発行する。
/// フローはVMで実測検証済み（2026-12-14）:
///   POST youtube.com/api/jnn/v1/Create [requestKey] → BotGuard VM実行
///   → snapshot → POST /api/jnn/v1/GenerateIT → integrity token
///   → minter(identifier) でトークン発行（integrity tokenは約12時間有効）
///
/// 生成文脈はゲストとCookieログインで分ける。WEB＋Cookieの
/// playerリクエストへ、未ログインWebViewで発行したトークンを
/// 付けるとセッションが食い違うため、Cookie候補用は保存済み
/// Cookieを入れたWebViewでBotGuard（Create/GenerateIT）を実行し、
/// ログイン状態に紐づいたトークンを使う。ゲスト文脈用は
/// 従来通りCookie無しのWebViewで発行する。トークンを付ける
/// のはWEB＋Cookie候補だけで、VISIONOSへは付けない。

/// PO Token生成WebViewと、そのトークンを使うWEB player・
/// CDN取得で共有するUser-Agent。生成環境と使用側で
/// UAが食い違わないよう、文字列はここだけで定義する。
/// （VISIONOSのUAは同文字列だがクライアント定義側で持つ）
enum PoTokenBrowserEnvironment {
    static let userAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15"
}

/// 診断スナップショット用のミラー。PoTokenGenerator／Sessionは
/// @MainActor隔離だが、Diagnostics.liveSnapshotは非isolated
/// 文脈から同期で読むため、発行結果・抑制期限・キャッシュ
/// 期限（値・識別子は含めない）だけをロック付きで写す。
/// 抑制残り・キャッシュ件数・最古経過は表示時点で計算する
private final class PoTokenSnapshotBox: @unchecked Sendable {
    private struct State {
        var lastDiagnostic = "未発行"
        var suppressedUntil = Date.distantPast
        var cacheExpiries: [Date] = []
    }

    private let lock = NSLock()
    private var guest = State()
    private var cookie = State()

    func update(isCookie: Bool, lastDiagnostic: String,
                suppressedUntil: Date, cacheExpiries: [Date]) {
        lock.lock()
        let state = State(lastDiagnostic: lastDiagnostic,
                          suppressedUntil: suppressedUntil,
                          cacheExpiries: cacheExpiries)
        if isCookie {
            cookie = state
        } else {
            guest = state
        }
        lock.unlock()
    }

    func text() -> String {
        lock.lock()
        let states = [("guest", guest), ("cookie", cookie)]
        lock.unlock()
        let now = Date()
        return states.map { label, state in
            let remaining = state.suppressedUntil > now
                ? Int(ceil(state.suppressedUntil
                    .timeIntervalSince(now))) : 0
            let valid = state.cacheExpiries.filter { $0 > now }
            // キャッシュ期限は発行+20分。最古の経過は
            // 期限までの残りから逆算する
            let oldest: String
            if let earliest = valid.min() {
                let ageMinutes = max(
                    0, Int((20 * 60
                        - earliest.timeIntervalSince(now)) / 60))
                oldest = "\(ageMinutes)分"
            } else {
                oldest = "なし"
            }
            return "PO発行 \(label): 直近=\(state.lastDiagnostic)"
                + " 抑制残り=\(remaining)秒"
                + " キャッシュ=\(valid.count)件"
                + " 最古経過=\(oldest)"
        }.joined(separator: "\n")
    }
}

private let poTokenSnapshotBox = PoTokenSnapshotBox()

@MainActor
final class PoTokenGenerator {
    static let shared = PoTokenGenerator()

    /// トークンを発行するWebViewのログイン状態。
    /// 候補の認証方式と必ず揃える（ゲスト候補へCookie文脈の
    /// トークン、Cookie候補へゲスト文脈のトークンを付けない）
    enum Context {
        case guest
        case cookie
    }

    struct MintResult {
        var token: String? = nil
        var diagnostic: String = ""
    }

    /// 発行結果＋potが無い場合の理由の区別（診断用）。
    /// 理由は設定OFF等の呼び出し側判定ではなく、発行側で
    /// 分かる範囲（抑制中／発行失敗／タイムアウト／
    /// 列待ち期限切れ／Cookie無し／キャンセル）だけを持つ。
    /// トークン値・識別子は含めない
    struct MintOutcome {
        var token: String? = nil
        var reason: String = ""
    }

    private let guestSession = Session(context: .guest)
    private let cookieSession = Session(context: .cookie)

    private init() {}

    private func session(for context: Context) -> Session {
        context == .cookie ? cookieSession : guestSession
    }

    /// WebViewだけ用意しておく（最初のmintを速くする）。
    /// BotGuard初期化（Create/GenerateIT）までバックグラウンドで
    /// 済ませる。Cookie文脈はアカウント汚染を減らすため
    /// 温めず、WEB＋Cookie候補を実際に使う時点でのみ発行する
    func warmUp() {
        Task {
            _ = await mintQuick(identifier: "warmup",
                                timeoutSeconds: 25)
        }
    }

    /// 発行済みキャッシュだけを返す（待たない）。
    /// HLS再生開始をトークン発行待ちで止めないための確認用
    func cachedToken(identifier: String,
                     context: Context = .guest) -> String? {
        session(for: context).cachedToken(identifier: identifier)
    }

    /// cachedTokenの理由付き版（診断用）
    func cachedTokenDetailed(identifier: String,
                             context: Context = .guest)
        -> MintOutcome {
        session(for: context).cachedTokenDetailed(
            identifier: identifier)
    }

    /// 現在状態のスナップショット（診断ページ表示用）。
    /// Diagnostics.liveSnapshotが非isolated文脈から同期で
    /// 呼ぶため、@MainActor隔離のSession状態を直接読まず、
    /// ロック付きミラー（poTokenSnapshotBox）だけを読む。
    /// ゲスト／Cookie文脈ごとに直近発行結果・5分抑制の
    /// 残り秒・トークンキャッシュ件数と最古の経過分を出す
    /// （トークン値・識別子は含めない）
    nonisolated static func snapshotText() -> String {
        poTokenSnapshotBox.text()
    }

    /// 通常再生用: timeoutSecondsまで待って発行する。
    /// 間に合わなければnilで進むが、発行自体は裏で続けて
    /// 完了したらキャッシュへ入れる（短い待ちで諦めた
    /// だけで5分間抑制し、HDR取得が403になる形を避ける）。
    /// minter初期化済みならローカル発行で高速。
    func mintQuick(identifier: String,
                   timeoutSeconds: TimeInterval = 1,
                   context: Context = .guest) async -> String? {
        await mintQuickDetailed(
            identifier: identifier,
            timeoutSeconds: timeoutSeconds,
            context: context).token
    }

    /// mintQuickの理由付き版（診断用。挙動はmintQuickと同じ）
    func mintQuickDetailed(identifier: String,
                           timeoutSeconds: TimeInterval = 1,
                           context: Context = .guest)
        async -> MintOutcome {
        await session(for: context).mintQuickDetailed(
            identifier: identifier, timeoutSeconds: timeoutSeconds)
    }

    /// 発行完了まで待つ版（Musicキャッシュ取得と、Music
    /// 音声の再生開始前用）。
    /// mintQuickと違い、生成失敗後の5分抑制中でも発行を
    /// 試み、発行中タスクがあればその完了を待ってから
    /// 自分の分を発行する。通常動画・ショートの再生開始
    /// には使わず、待てる経路だけで使う。
    /// timeoutSecondsを超えたらnilで進む（発行自体は裏で
    /// 続いてキャッシュへ入る）。
    func mintWaiting(identifier: String,
                     timeoutSeconds: TimeInterval = 30,
                     context: Context = .guest) async -> String? {
        await mintWaitingDetailed(
            identifier: identifier,
            timeoutSeconds: timeoutSeconds,
            context: context).token
    }

    /// mintWaitingの理由付き版（診断用。挙動は同じ）
    func mintWaitingDetailed(identifier: String,
                             timeoutSeconds: TimeInterval = 30,
                             context: Context = .guest)
        async -> MintOutcome {
        await session(for: context).mintWaitingDetailed(
            identifier: identifier, timeoutSeconds: timeoutSeconds)
    }

    /// キャッシュを捨てて発行し直す版。403で古いトークンが
    /// 弾かれた場合用。mintWaitingは20分キャッシュが
    /// 残っていると同じトークンを返して再試行が発火しないため、
    /// 取り直しでは先にキャッシュを無効化する
    func mintFresh(identifier: String,
                   timeoutSeconds: TimeInterval = 30,
                   context: Context = .guest) async -> String? {
        await mintFreshDetailed(
            identifier: identifier,
            timeoutSeconds: timeoutSeconds,
            context: context).token
    }

    /// mintFreshの理由付き版（診断用。挙動は同じ）
    func mintFreshDetailed(identifier: String,
                           timeoutSeconds: TimeInterval = 30,
                           context: Context = .guest)
        async -> MintOutcome {
        await session(for: context).mintFreshDetailed(
            identifier: identifier, timeoutSeconds: timeoutSeconds)
    }

    /// 失敗理由まで返す版。実機では生成失敗と「生成できたがbot判定が
    /// 解けない」を切り分ける必要があるため、理由を診断文へ出す。
    func mintDetailed(identifier: String, kind: String,
                      context: Context = .guest) async -> MintResult {
        await session(for: context).mintDetailed(
            identifier: identifier, kind: kind)
    }

    /// 直近の発行結果（診断用。トークン値・識別子は含めない）
    func lastDiagnostic(context: Context) -> String {
        session(for: context).lastMintDiagnostic
    }

    /// 文脈1つ分のWebView・minter・トークンキャッシュ。
    /// ゲストとCookieでWebViewを共有すると、Cookieを入れた
    /// 時点からゲスト用トークンまでログイン状態に紐づいて
    /// しまうため、完全に分離する
    @MainActor
    private final class Session: NSObject, WKNavigationDelegate {
        let context: Context

        private var webView: WKWebView?
        /// スクリプト注入まで完了したか。webViewが存在する
        /// だけでは初期化済みとみなさない（読み込み・注入に
        /// 失敗したWebViewを使い続けると__poMintが無く
        /// 失敗が固定化するため、失敗時は破棄して作り直す）
        private var webViewReady = false
        private var loadContinuation: CheckedContinuation<Bool, Never>?
        private var loadGeneration = 0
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
        /// 直近の発行結果（診断用。成功／失敗理由だけ）
        private(set) var lastMintDiagnostic = "未発行"
        /// 発行済みトークンのキャッシュ（identifier別）。
        /// GVS用セッション束縛トークンは文脈ごとのvisitorDataで
        /// 再利用できるため、
        /// 動画ごとに発行し直して再生開始を待たせない
        private var tokenCache: [String: (token: String, expires: Date)] = [:]
        /// 生成失敗後の抑制期限。失敗し続けている環境で動画を開くたび
        /// タイムアウトまで待つと再生開始が毎回数秒遅れるため、
        /// 一度失敗したらしばらく生成自体を試みない（詳細診断経路は除く）
        private var mintSuppressedUntil = Date.distantPast
        /// Cookie文脈でWebViewへ入れたCookie文字列の指紋。
        /// ログイン／ログアウト／アカウント切替で変わったら
        /// WebView・minter・キャッシュを捨て、旧アカウントに
        /// 紐づいたトークンを新しいCookie候補へ付けない。
        /// 認証情報そのものは保持しない
        private var cookieScope: String? = nil
        /// Cookie変更で無効化するたびに進む世代。旧Cookieで
        /// 発行中だったタスクが完了しても、新しい文脈の
        /// キャッシュ・抑制・発行中フラグへ触らせない
        private var generation = 0

        init(context: Context) {
            self.context = context
            super.init()
        }

        /// 現在のCookieで発行できる状態か確認し、変わって
        /// いれば旧文脈を捨てる。ゲスト文脈は常に使える
        @discardableResult
        private func prepareForUse() -> Bool {
            guard context == .cookie else { return true }
            let scope = Self.fingerprint(Settings.cookies)
            if cookieScope != scope {
                invalidate()
                cookieScope = scope
            }
            return Self.hasSAPISID(in: Settings.cookies)
        }

        private func invalidate() {
            generation += 1
            resetWebView()
            tokenCache.removeAll()
            mintSuppressedUntil = .distantPast
            minting = false
            mintTask = nil
            // 旧Cookie文脈の発行結果を新しい文脈の
            // 直近結果として残さない（診断用）
            lastMintDiagnostic = "未発行"
            publishSnapshot()
        }

        /// 診断スナップショット用ミラーへ現在状態を写す。
        /// トークン値・識別子は写さず、期限だけを渡す
        private func publishSnapshot() {
            poTokenSnapshotBox.update(
                isCookie: context == .cookie,
                lastDiagnostic: lastMintDiagnostic,
                suppressedUntil: mintSuppressedUntil,
                cacheExpiries: tokenCache.values.map(\.expires))
        }

        /// 5分抑制の残り秒（抑制中でなければ0）
        private var suppressionRemainingSeconds: Int {
            mintSuppressedUntil > Date()
                ? Int(ceil(mintSuppressedUntil
                    .timeIntervalSinceNow)) : 0
        }

        func cachedToken(identifier: String) -> String? {
            cachedTokenDetailed(identifier: identifier).token
        }

        func cachedTokenDetailed(identifier: String)
            -> MintOutcome {
            guard prepareForUse() else {
                return MintOutcome(
                    reason: "Cookie無し（SAPISID無し）")
            }
            guard let cached = tokenCache[identifier],
                  cached.expires > Date() else {
                let remaining = suppressionRemainingSeconds
                return MintOutcome(
                    reason: remaining > 0
                        ? "キャッシュ無し・抑制中（残り\(remaining)秒）"
                        : "キャッシュ無し")
            }
            return MintOutcome(token: cached.token,
                               reason: "キャッシュ")
        }

        func mintQuickDetailed(identifier: String,
                               timeoutSeconds: TimeInterval)
            async -> MintOutcome {
            guard prepareForUse() else {
                return MintOutcome(
                    reason: "Cookie無し（SAPISID無し）")
            }
            let deadline = Date().addingTimeInterval(timeoutSeconds)
            // 自分で発行を開始したか。期限切れ・抑制入りの
            // 理由を「自分の発行が間に合わない／失敗した」と
            // 「他の発行の列待ち・抑制」で分けるため（診断用）
            var startedOwn = false
            while !Task.isCancelled {
                if let token = cachedToken(identifier: identifier) {
                    return MintOutcome(
                        token: token,
                        reason: startedOwn ? "発行成功" : "キャッシュ")
                }
                // 生成失敗が続いている間は即座に諦める
                // （再生開始を止めない）
                guard Date() >= mintSuppressedUntil else {
                    return MintOutcome(
                        reason: startedOwn
                            ? "発行失敗: \(lastMintDiagnostic)"
                            : "抑制中（残り"
                                + "\(suppressionRemainingSeconds)秒）")
                }
                if mintTask == nil, !minting {
                    startedOwn = true
                    startMintTask(identifier: identifier)
                }
                let remaining = deadline.timeIntervalSinceNow
                if remaining <= 0 {
                    return MintOutcome(
                        reason: startedOwn
                            ? "タイムアウト（発行は裏で継続）"
                            : "列待ち期限切れ（他の発行待ち）")
                }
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
                    return MintOutcome(reason: "キャンセル")
                }
            }
            return MintOutcome(reason: "キャンセル")
        }

        /// 発行タスクを開始する。完了したらキャッシュへ入れ、
        /// 失敗したら5分抑制を付ける（mintWaitingは抑制を
        /// 無視して再発行できる）。発行中にCookieが変わって
        /// いたら、旧文脈の結果を新しい文脈へ入れない
        private func startMintTask(identifier: String) {
            minting = true
            let taskGeneration = generation
            mintTask = Task { [weak self] in
                guard let self else { return nil }
                let result = await self.mintOnce(
                    identifier: identifier, kind: "束縛",
                    timeoutSeconds: 25)
                guard self.generation == taskGeneration else {
                    return nil
                }
                self.lastMintDiagnostic = result.diagnostic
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
                self.publishSnapshot()
                return result.token
            }
        }

        /// 発行完了まで待つ。抑制中でも発行を試み、他の
        /// identifierの発行中なら完了を待ってから自分の分を
        /// 発行する。自分の発行が失敗したら繰り返さずnilを
        /// 返す（失敗し続ける環境で取得のたびに長時間
        /// 待たないため。次回の取得で改めて試みる）
        func mintWaitingDetailed(identifier: String,
                                 timeoutSeconds: TimeInterval)
            async -> MintOutcome {
            guard prepareForUse() else {
                return MintOutcome(
                    reason: "Cookie無し（SAPISID無し）")
            }
            let deadline = Date().addingTimeInterval(timeoutSeconds)
            var attempted = false
            while !Task.isCancelled {
                if let token = cachedToken(identifier: identifier) {
                    return MintOutcome(
                        token: token,
                        reason: attempted ? "発行成功" : "キャッシュ")
                }
                if mintTask == nil, !minting {
                    // 自分の発行が終わってトークンが無い＝失敗
                    if attempted {
                        return MintOutcome(
                            reason: "発行失敗: "
                                + lastMintDiagnostic)
                    }
                    attempted = true
                    startMintTask(identifier: identifier)
                }
                let remaining = deadline.timeIntervalSinceNow
                if remaining <= 0 {
                    return MintOutcome(
                        reason: attempted
                            ? "タイムアウト（発行は裏で継続）"
                            : "列待ち期限切れ（他の発行待ち）")
                }
                do {
                    try await Task.sleep(
                        nanoseconds: UInt64(min(remaining, 0.05)
                                            * 1_000_000_000))
                } catch {
                    return MintOutcome(reason: "キャンセル")
                }
            }
            return MintOutcome(reason: "キャンセル")
        }

        func mintFreshDetailed(identifier: String,
                               timeoutSeconds: TimeInterval)
            async -> MintOutcome {
            guard prepareForUse() else {
                return MintOutcome(
                    reason: "Cookie無し（SAPISID無し）")
            }
            tokenCache[identifier] = nil
            publishSnapshot()
            return await mintWaitingDetailed(
                identifier: identifier,
                timeoutSeconds: timeoutSeconds)
        }

        func mintDetailed(identifier: String,
                          kind: String) async -> MintResult {
            guard prepareForUse() else {
                return MintResult(diagnostic: "Cookie無し")
            }
            // 同時発行は直列化（文脈ごとにWebViewは1つ）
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
            // 待っている間にCookieが変わっていたら旧文脈の
            // トークンを発行しない
            guard prepareForUse() else {
                return MintResult(diagnostic: "Cookie無し")
            }
            minting = true
            let taskGeneration = generation
            defer {
                if generation == taskGeneration {
                    minting = false
                }
            }

            var failures: [String] = []
            // 初回失敗時はWebViewを作り直して1回だけ再試行する
            // （隠しWebViewの初期化失敗・BotGuard側の一時失敗対策）。
            for attempt in 1...2 {
                let result = await mintOnce(identifier: identifier,
                                            kind: kind)
                if Task.isCancelled {
                    return MintResult(diagnostic: "キャンセル")
                }
                guard generation == taskGeneration else {
                    return MintResult(
                        diagnostic: "Cookie変更のため中止")
                }
                if let token = result.token, !token.isEmpty {
                    tokenCache[identifier] = (
                        token, Date().addingTimeInterval(20 * 60))
                    let retry = attempt > 1 ? "（再試行で成功）" : ""
                    let diagnostic =
                        "\(kind)生成成功 len=\(token.count)\(retry)"
                    // 直近発行結果（診断用）にも反映する。
                    // 以前はmintTask経由の発行だけが残り、
                    // 詳細診断経由の成否が見えなかった
                    lastMintDiagnostic = diagnostic
                    publishSnapshot()
                    return MintResult(token: token,
                                      diagnostic: diagnostic)
                }
                failures.append("\(attempt)回目: \(result.diagnostic)")
                resetWebView()
            }
            let diagnostic = "\(kind)生成失敗（"
                + failures.joined(separator: " / ") + "）"
            lastMintDiagnostic = diagnostic
            publishSnapshot()
            return MintResult(diagnostic: diagnostic)
        }

        private func mintOnce(identifier: String, kind: String,
                              timeoutSeconds: UInt64 = 25)
            async -> MintResult {
            guard prepareForUse() else {
                return MintResult(diagnostic: "Cookie無し")
            }
            guard await ensureWebView() else {
                resetWebView()
                return MintResult(diagnostic: lastLoadError.isEmpty
                    ? "WebView初期化失敗"
                    : "WebView初期化失敗: \(lastLoadError)")
            }
            guard let webView else {
                return MintResult(diagnostic: "WebView無し")
            }
            do {
                let result = try await withThrowingTaskGroup(
                    of: Any?.self) { group in
                    group.addTask { @MainActor in
                        try await webView.callAsyncJavaScript(
                            "return await __poMint(identifier);",
                            arguments: ["identifier": identifier],
                            in: nil, contentWorld: .page)
                    }
                    group.addTask {
                        try await Task.sleep(
                            nanoseconds: timeoutSeconds
                                * 1_000_000_000)
                        throw CancellationError()
                    }
                    let value = try await group.next() ?? nil
                    group.cancelAll()
                    return value
                }
                // JS側は {ok, token, stage, error} のJSON文字列を返す
                guard let text = result as? String,
                      let data = text.data(using: .utf8),
                      let json = (try? JSONSerialization.jsonObject(
                        with: data)) as? [String: Any] else {
                    return MintResult(
                        diagnostic: "JS応答が不正（\(String(describing: result))）")
                }
                if (json["ok"] as? Bool) == true,
                   let token = json["token"] as? String,
                   !token.isEmpty {
                    return MintResult(token: token,
                                      diagnostic: "生成成功")
                }
                let stage = (json["stage"] as? String) ?? "不明"
                let error = (json["error"] as? String) ?? "詳細無し"
                return MintResult(
                    diagnostic: "\(stage)で失敗: \(error)")
            } catch is CancellationError {
                // Swift側のタイムアウトではJS側のBotGuard処理が
                // 止まる保証がない。同じWebViewで次のmintと
                // 重ならないよう、WebViewごと破棄して作り直す
                resetWebView()
                return MintResult(
                    diagnostic: "\(timeoutSeconds)秒タイムアウト")
            } catch {
                let nsError = error as NSError
                var message = nsError.localizedDescription
                if let jsMessage = nsError.userInfo[
                    "WKJavaScriptExceptionMessage"] as? String,
                   !jsMessage.isEmpty {
                    message = jsMessage
                }
                if message.contains("__poMint") {
                    resetWebView()
                }
                return MintResult(
                    diagnostic: "JS例外（\(nsError.domain) \(nsError.code)）: \(message)")
            }
        }

        private func resetWebView() {
            webView?.stopLoading()
            webView?.removeFromSuperview()
            webView = nil
            webViewReady = false
            loadContinuation?.resume(returning: false)
            loadContinuation = nil
        }

        private func ensureWebView() async -> Bool {
            if webView != nil, webViewReady { return true }
            if webView != nil {
                // 初期化途中で失敗したWebViewは使い回さない
                resetWebView()
            }
            lastLoadError = ""
            let taskGeneration = generation
            let config = WKWebViewConfiguration()
            // ゲスト／Cookieとも永続ストアは使わない。Cookie文脈は
            // 保存済みCookieをこの非永続ストアへ入れてから読み込み、
            // BotGuardのCreate/GenerateITへログイン状態を付ける。
            // 永続ストアを共有すると、ゲスト文脈や公式ページ表示の
            // ログイン状態と混ざる
            config.websiteDataStore = .nonPersistent()
            if context == .cookie {
                let installed = await Self.installCookies(
                    Settings.cookies,
                    into: config.websiteDataStore.httpCookieStore)
                guard installed else {
                    // SAPISIDを実際に入れられなければ、実質
                    // ゲスト状態で発行したトークンをCookie文脈
                    // として使わない
                    lastLoadError = "SAPISIDをWebViewへ入れられませんでした"
                    return false
                }
                // Cookieを入れている間にアカウントが変わったら、
                // 旧CookieのWebViewを使わない
                guard generation == taskGeneration,
                      prepareForUse() else {
                    lastLoadError = "Cookie変更のため中止"
                    return false
                }
            }
            let view = WKWebView(
                frame: CGRect(x: 0, y: 0, width: 320, height: 240),
                configuration: config)
            view.navigationDelegate = self
            view.isUserInteractionEnabled = false
            view.alpha = 0.01
            // BotGuardはブラウザ環境を見る。WKWebView実体（WebKit）と
            // 食い違うChrome UAは避け、WEBのplayer・
            // CDN取得と同じSafari UAで実行する。
            view.customUserAgent =
                PoTokenBrowserEnvironment.userAgent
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
            // Cookie文脈ではこの読み込み自体もログイン状態で行われる
            loadGeneration += 1
            let currentLoadGeneration = loadGeneration
            return await withCheckedContinuation { continuation in
                loadContinuation = continuation
                if let url = URL(
                    string: "https://www.youtube.com/robots.txt") {
                    view.load(URLRequest(url: url))
                } else {
                    loadContinuation?.resume(returning: false)
                    loadContinuation = nil
                }
                // 読み込みが終わらない場合の保険。作り直した後の
                // 新しいWebViewを旧読み込みの期限で消さないよう
                // 世代で見分ける
                Task { @MainActor [weak self] in
                    try? await Task.sleep(
                        nanoseconds: 15_000_000_000)
                    guard let self,
                          self.loadGeneration
                            == currentLoadGeneration,
                          self.loadContinuation != nil else { return }
                    self.lastLoadError =
                        "ページ読み込み15秒タイムアウト"
                    self.loadContinuation?.resume(returning: false)
                    self.loadContinuation = nil
                    self.resetWebView()
                }
            }
        }

        func webView(_ webView: WKWebView,
                     didFinish navigation: WKNavigation!) {
            guard webView === self.webView,
                  loadContinuation != nil else { return }
            let currentLoadGeneration = loadGeneration
            Task { @MainActor [weak self] in
                guard let self, webView === self.webView,
                      self.loadGeneration == currentLoadGeneration,
                      self.loadContinuation != nil else { return }
                do {
                    _ = try await webView.evaluateJavaScript(
                        PoTokenGenerator.script)
                    guard webView === self.webView,
                          self.loadGeneration
                            == currentLoadGeneration,
                          self.loadContinuation != nil else { return }
                    self.webViewReady = true
                    self.loadContinuation?.resume(returning: true)
                    self.loadContinuation = nil
                } catch {
                    guard webView === self.webView,
                          self.loadGeneration
                            == currentLoadGeneration,
                          self.loadContinuation != nil else { return }
                    let nsError = error as NSError
                    self.lastLoadError =
                        "スクリプト注入失敗: \(nsError.localizedDescription)"
                    self.resetWebView()
                }
            }
        }

        func webView(_ webView: WKWebView,
                     didFail navigation: WKNavigation!,
                     withError error: Error) {
            guard webView === self.webView else { return }
            lastLoadError = error.localizedDescription
            resetWebView()
        }

        func webView(_ webView: WKWebView,
                     didFailProvisionalNavigation
                        navigation: WKNavigation!,
                     withError error: Error) {
            guard webView === self.webView else { return }
            lastLoadError = error.localizedDescription
            resetWebView()
        }

        // MARK: - Cookie文字列の取り込み

        private static func fingerprint(_ value: String) -> String {
            guard !value.isEmpty else { return "-" }
            return SHA256.hash(data: Data(value.utf8))
                .map { String(format: "%02x", $0) }.joined()
        }

        private static func cookiePairs(
            in cookies: String) -> [(name: String, value: String)] {
            var seen = Set<String>()
            var pairs: [(name: String, value: String)] = []
            for part in cookies.split(separator: ";") {
                let pair = part.split(separator: "=",
                                      maxSplits: 1)
                guard pair.count == 2 else { continue }
                let name = pair[0].trimmingCharacters(
                    in: .whitespaces)
                let value = pair[1].trimmingCharacters(
                    in: .whitespaces)
                guard !name.isEmpty, !value.isEmpty,
                      !name.contains(" "),
                      seen.insert(name).inserted else { continue }
                pairs.append((name, value))
            }
            return pairs
        }

        private static func hasSAPISID(in cookies: String) -> Bool {
            cookiePairs(in: cookies).contains {
                $0.name == "SAPISID"
                    || $0.name == "__Secure-3PAPISID"
            }
        }

        /// 保存済みCookie（youtube.com分）をWebViewの
        /// 非永続ストアへ入れる。貼り付け方式の文字列には
        /// ドメイン・パス・期限が無いため、youtube.comの
        /// ルートパス・Secureとして入れる（BotGuardの
        /// 接続先はwww.youtube.comのみ）。__Host-接頭辞は
        /// Domain属性があると弾かれるため、オリジン指定で入れる
        /// SAPISID（または__Secure-3PAPISID）を実際に
        /// ストアへ入れられた場合だけtrueを返す
        private static func installCookies(
            _ cookies: String,
            into store: WKHTTPCookieStore) async -> Bool {
            let expires = Date().addingTimeInterval(
                365 * 24 * 60 * 60)
            for pair in cookiePairs(in: cookies) {
                var properties: [HTTPCookiePropertyKey: Any] = [
                    .name: pair.name,
                    .value: pair.value,
                    .path: "/",
                    .secure: "TRUE",
                    .expires: expires,
                ]
                if pair.name.hasPrefix("__Host-") {
                    properties[.originURL] =
                        "https://www.youtube.com/"
                } else {
                    properties[.domain] = ".youtube.com"
                }
                guard let cookie = HTTPCookie(
                    properties: properties) else { continue }
                await withCheckedContinuation { continuation in
                    store.setCookie(cookie) {
                        continuation.resume()
                    }
                }
            }
            let stored = await withCheckedContinuation {
                (continuation:
                    CheckedContinuation<[HTTPCookie], Never>) in
                store.getAllCookies { cookies in
                    continuation.resume(returning: cookies)
                }
            }
            return stored.contains {
                $0.name == "SAPISID"
                    || $0.name == "__Secure-3PAPISID"
            }
        }
    }

    /// BotGuard実行フロー。VM（Node+jsdom）で実測検証したJSをそのまま使う。
    private static let script = #"""
    window.__po = { minter: null, expires: 0, stage: 'init', initPromise: null };
    async function __poInit() {
      if (window.__po.minter && Date.now() < window.__po.expires) return;
      if (window.__po.initPromise) return window.__po.initPromise;
      window.__po.initPromise = (async () => {
      window.__po.stage = 'Create';
      const requestKey = 'O43z0dpjhgX20SCx4KAo';
      const headers = {
        'content-type': 'application/json+protobuf',
        'x-goog-api-key': 'AIzaSyDyT5W0Jh49F30Pqqtyfdf7pDLFKLJoAnw',
        'x-user-agent': 'grpc-web-javascript/0.1'
      };
      const createRes = await fetch('https://www.youtube.com/api/jnn/v1/Create', {
        method: 'POST', headers, credentials: 'include',
        body: JSON.stringify([requestKey])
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
        method: 'POST', headers, credentials: 'include',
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
      })();
      try {
        await window.__po.initPromise;
      } catch (e) {
        window.__po.initPromise = null;
        throw e;
      }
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
