# YTLite

軽量な iOS 向け YouTube / YouTube Music クライアント（非公式・無料・非商用）。
SwiftUI 製、サードパーティ依存なし。バージョンは 0.4.\<CI 実行番号\> 形式（ビルド番号も CI 実行番号）。

> **非公式アプリです。** YouTube / Google とは無関係で、承認・提携も受けていません。
> データ取得・再生には非公式の InnerTube を使用しているため、YouTube の利用規約への
> 適合は保証されず、仕様変更により予告なく動作しなくなる場合があります。利用は自己責任です。

## 主要機能

- ホーム／検索／登録チャンネル／履歴、ショート、チャンネルページ
- 動画再生（画質・速度・字幕・チャプター、全画面、ミニプレーヤー、PiP、Now Playing）
- コメント、ライブチャット／チャットリプレイ、弾幕
- YouTube Music 専用 UI（音声のみ再生、同期歌詞、円形波形、曲キャッシュ）
- ダウンロード（オフライン再生）、DeArrow、SponsorBlock、低評価数表示
- ログイン（デバイスコード）、テーマ・Liquid Glass 切替

アップロード・ライブ配信・投稿作成・通知・プレイリスト作成は未対応。

## データ取得

- TV文脈＋OAuth：個人向け取得・書き込み（いいね、登録、コメント等）
- MWEB文脈：公開読み取り
- WEB文脈：未ログイン時の個人向け取得（空応答）
- ゲスト：visitorDataによる未ログイン取得
- 再生：InnerTubeで候補解決し、HLS／直接ストリームをAVPlayerで再生

更新履歴は [CHANGELOG.md](CHANGELOG.md) にまとめています。

## ビルド

GitHub Actions で未署名 IPA をビルドし、固定リリース `ytlite-latest` に上書き公開する。
LiveContainer／サイドロードで再署名して使う。

Music ウィジェットを使う場合は、SideStore／AltStore のインストール時に
**Keep App Extensions (Register App ID for Each Extension)** を選ぶこと。
Use Main Profile や拡張の削除を選ぶと、App Group が共有されず
ウィジェットに再生中の曲が表示されない（拡張分の App ID を追加で消費する）。

```sh
brew install xcodegen
xcodegen generate
open YTLite.xcodeproj
```

## ライセンス・出典

- 本体のソースコード: **MIT License**（[LICENSE](LICENSE)）
- 第三者データ・コンテンツの出典と条件: [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)
  - DeArrow／SponsorBlock のデータは **CC BY-NC-SA 4.0**（表示・非営利・継承）。
    **商用利用はできません。** 本アプリは無料・非商用です。
  - 同期歌詞は Unison / SimpMusic / lrc.red / BiniLyrics /
    BetterLyrics / LyricsPlus / PaxSenix /
    [LRCLIB](https://lrclib.net/) / Musixmatch / KuGou /
    Megalobiz / YouTube字幕等から取得し、取得できた提供元名を
    アプリ内に表示します。歌詞の著作権は各権利者に帰属します。
  - 動画・音楽・サムネイル等のコンテンツ、および YouTube / YouTube Music の
    名称・ロゴの権利は各権利者（Google LLC 等）に帰属します。
    本リポジトリにコンテンツは同梱していません。
