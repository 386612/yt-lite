# YTLite

軽量な iOS 向け YouTube クライアント（個人利用）。SwiftUI 製、サードパーティ依存なし。

- **データ取得・再生**: 全部 InnerTube（`youtubei/v1`、非公式）。**APIキー不要**
- **再生**: InnerTube から取得したストリームを AVPlayer で再生（ハードウェアデコード、バックグラウンド再生対応）
- **UI**: 公式アプリの見た目・流れに寄せた構成（ダークテーマ、5タブ）
- **ログイン**: 任意。Cookie 貼り付け方式（下記）

## できること（現状）

- ホーム: InnerTube ホームフィード（ゲストでもおすすめ風、ログイン時は個人向け）
  - 上部バー（ロゴ/キャスト/通知ベル/検索/アバター）、カテゴリチップ、追加読み込み
- 検索: 入力中の候補表示（suggestqueries）、検索履歴、追加読み込み
- 動画ページ: 再生（ダブルタップ10秒送り/戻し、再生速度0.25〜2倍、画質はHLS自動）、
  横向き全画面、PiP、タイトル/再生回数、チャンネル行、説明欄、
  コメント（プレビュー＋シート表示）、次の動画
  - いいね/低評価、チャンネル登録、「後で見る」保存、共有（書き込みは要Cookie）
  - 弾幕コメント（設定メニューでON/OFF、時刻付きコメントを流す）
- ミニプレーヤー: 動画ページを閉じるとフローティング表示（再生/一時停止、閉じる、
  赤プログレス、タップで動画ページへ戻る）
- ショート: 縦スワイプの全画面フィード、ループ再生、右側アクションレール
  （いいね/低評価は要Cookie、コメントは未対応）
- チャンネルページ: バナー/アイコン/登録者数、登録ボタン、
  タブ（ホーム/動画/ショート/ライブ/再生リスト）
- 通知（要Cookie）、登録チャンネル・履歴・後で見る・高く評価した動画（要Cookie）
- マイページ: アカウント表示、履歴プレビュー、再生リスト、設定（Cookie管理）
- ＋ボタン: 作成シート（中身は未対応の案内のみ）

## まだできないこと

- アップロード・ライブ配信・ショート作成（作成シートは見た目のみ）
- オフライン保存、報告、ショートのコメント
- 画質の手動選択（HLS自動のみ）

## ログイン（Cookie）の設定

ログインしなくてもホーム・検索・再生・コメントは使えます。
登録チャンネルの新着と履歴を使いたい場合だけ設定してください。

1. PCブラウザで [youtube.com](https://www.youtube.com/) にログイン
2. 開発者ツール（F12）→ Network タブを開き、ページを再読み込み
3. `youtubei/v1/...` などのリクエストを選び、Request Headers の
   `Cookie:` の値をまるごとコピー
4. アプリの「マイページ」タブに貼り付けて保存

Cookie は端末内（UserDefaults）にのみ保存され、コードには含まれません。
有効期限が切れたら貼り直してください。

### リスクについて

- InnerTube は非公式APIです。**YouTube側の仕様変更で突然動かなくなる**場合があります
  （フィードが空になる、再生できない、等）。
- Cookie ログインは公式の認証方式ではありません。**アカウントへの警告等の
  リスクは自己責任**です。メインアカウントでの利用は推奨しません。
- Cookie はログインセッションそのものです。他人に渡さないでください。

## ビルド

GitHub Actions（`.github/workflows/build.yml`）で未署名 IPA をビルドし、
プレリリースに添付します（古いプレリリースは自動削除、最新のみ保持）。
LiveContainer / サイドロードで再署名して使ってください。

ローカル（macOS）:

```sh
brew install xcodegen
xcodegen generate
open YTLite.xcodeproj
```

## 構成

```
project.yml                  XcodeGen 定義
YTLite/
  YTLiteApp.swift            エントリ、AVAudioSession 設定
  Models.swift               ドメインモデル、設定（Cookie / visitorData）
  Format.swift               日本語表記（万/億、〜前、再生時間）
  Auth.swift                 Cookie 認証（SAPISIDHASH）
  InnerTubeData.swift        データ取得（browse/search/next/通知/操作、防御的パース）
  InnerTube.swift            再生ストリーム解決（HLS優先）
  Player.swift               共有再生セッション、ミニプレーヤー、全画面、PiP
  Danmaku.swift              弾幕コメント
  Theme.swift                公式寄せ配色・共通部品
  Views/
    RootView.swift           5タブ
    HomeView.swift           ホーム（フィード＋チップ）
    SearchView.swift         検索
    VideoView.swift          動画ページ
    ChannelView.swift        チャンネルページ
    VideoCardView.swift      動画カード／横型行
    ShortsView.swift         ショート（縦フィード）
    MiscViews.swift          作成シート/登録チャンネル/通知/履歴/マイページ/設定
```

## 注意

- 本アプリは YouTube / Google とは無関係の個人用クライアントです。
- 取得した表示テキスト（再生回数・投稿時期など）は InnerTube の
  ローカライズ済み文字列をそのまま表示します。
