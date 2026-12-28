# Third-party notices / 出典・第三者ライセンス

YTLite 本体のソースコードは MIT License（[LICENSE](LICENSE)）です。
ただし、アプリが実行時に取得する第三者のデータ・コンテンツには
それぞれの権利・条件が適用され、MIT License の対象には含まれません。

## DeArrow / SponsorBlock

- プロジェクト: [DeArrow](https://dearrow.ajay.app/) /
  [SponsorBlock](https://sponsor.ajay.app/)
- 用途: 釣りサムネイル／タイトルの置き換え候補（DeArrow）、
  スポンサー等の区間情報（SponsorBlock）の取得
- データのライセンス: **CC BY-NC-SA 4.0**
  （Creative Commons Attribution-NonCommercial-ShareAlike 4.0 International）
  <https://creativecommons.org/licenses/by-nc-sa/4.0/>
- データの権利は DeArrow / SponsorBlock とその貢献者に帰属します。
- **商用利用はできません。** 本アプリは無料・非商用です。
  広告・有料機能等の収益化を行う場合は、データ利用条件を
  再確認し、必要な許可を得てください。
- 派生データベースを作成・配布する場合は、CC BY-NC-SA 4.0 の
  表示（BY）・非営利（NC）・継承（SA）条件に従ってください。
- アプリ内でも設定画面（DeArrow・SponsorBlock）に同旨を表示しています。

## Return YouTube Dislike

- プロジェクト: [Return YouTube Dislike](https://returnyoutubedislike.com/)
  （API: <https://returnyoutubedislikeapi.com/>）
- 用途: 動画ページの低評価ボタンへの低評価数の表示
  （設定→表示でオン／オフ可能）。
- 数は Return YouTube Dislike の推定値で、YouTube 公式の
  実数ではありません。動画を開いた時に動画IDを送って取得し、
  取得できない時は数なしで表示します。
- データの権利は Return YouTube Dislike とその貢献者に帰属します。
- アプリ内でも設定画面（DeArrow・SponsorBlock・低評価数）に
  同旨を表示しています。

## 歌詞提供元（同期・プレーン）

- 用途: YouTube Music 再生画面での歌詞（同期・文字追従表示）の取得。
  取得できた提供元名を歌詞画面の末尾に表示します。
- 提供元（取得順）: [Unison](https://unison.betterlyrics.org/)
  （投稿者名も表示）、SimpMusic、[lrc.red](https://lrc.red/)、
  BiniLyrics、BetterLyrics、LyricsPlus、PaxSenix、
  [LRCLIB](https://lrclib.net/)（API 利用条件:
  <https://lrclib.net/developers/terms>）、Musixmatch、KuGou、
  [Megalobiz](https://megalobiz.com/developers)
  （公式API、非商用・歌詞ページへのリンク表示が条件）、
  YouTube字幕、YouTube Music 公式歌詞、Genius。
- アプリは User-Agent で自身を識別します（lrc.red / Megalobiz の利用条件）。
- 一部の提供元は非公式の経路で取得しており、仕様変更や
  アクセス制限により予告なく取得できなくなる場合があります。
- 歌詞そのものの著作権は各権利者（作者・出版社等）に帰属します。
  各提供元の API 利用許可は歌詞の著作権の許諾を意味しません。
  歌詞の表示・配布等については利用者／配布者が責任を負います。
- 本リポジトリに歌詞データは同梱していません。

## YouTube Music 公式歌詞

- 同期歌詞が取得できない曲では、YouTube Music の歌詞タブの
  プレーンテキスト歌詞を表示する場合があります。
- 提供元表記（Musixmatch 等）が応答に含まれる場合は、歌詞画面の
  末尾にそのまま表示します。歌詞の権利は各提供元・権利者に帰属します。

## YouTube / Google

- 本アプリは YouTube / Google の公式アプリではなく、両社とは
  無関係で、承認・提携も受けていません。
- データ取得・再生には非公式の InnerTube を使用しています。
  YouTube の利用規約への適合は保証されず、仕様変更により
  予告なく動作しなくなる場合があります。利用は自己責任です。
- 外国語コメントの翻訳には Google 翻訳の非公式エンドポイントを
  使用しています（翻訳ボタンを押したコメント本文のみ送信）。
  仕様変更により予告なく動作しなくなる場合があります。
- YouTube、YouTube Music、その他の名称・ロゴは Google LLC の
  商標です。動画・音楽・サムネイル等のコンテンツの権利は
  各権利者に帰属します。本リポジトリにコンテンツは同梱していません。
- ログイン用の OAuth client_id / client_secret は、YouTube TV
  クライアントに埋め込まれている周知の公開資格情報です。
  個人のアカウント情報・トークンはリポジトリに含まれません
  （アプリ内では Keychain 等に保存され、外部へ送信されるのは
  YouTube / Google への認証用途のみです）。

## NCS4JS

- プロジェクト: [NCS4JS](https://github.com/androidprod/NCS4JS)
  （androidprod、MIT License）
- 用途: Music再生画面の円形波形表示「膜」。WebGL2で
  NCS風ビジュアライザを再現する `ncs-visualizer.js` の
  方式と定義値（Perlinフラクタルノイズでずらした
  322×322個の粒子を球面へ投影し、分離ガウスぼかしと
  合成する描画、低音振幅の重み付けとスプリング）を
  Metal Shading Languageへ移植しています。入力
  （帯域レベル）と色（アートワークの代表色）は本アプリの
  ものを使います。
- MIT License の条件に従い、ここに出典とライセンスを
  表示します。

> MIT License
>
> Permission is hereby granted, free of charge, to any person
> obtaining a copy of this software and associated
> documentation files (the "Software"), to deal in the
> Software without restriction, including without limitation
> the rights to use, copy, modify, merge, publish, distribute,
> sublicense, and/or sell copies of the Software, and to
> permit persons to whom the Software is furnished to do so,
> subject to the following conditions:
>
> The above copyright notice and this permission notice shall
> be included in all copies or substantial portions of the
> Software.
>
> THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY
> KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE
> WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR
> PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS
> OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR
> OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR
> OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE
> SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.

## 参考にしたプロジェクト

- [Flow](https://github.com/Flow-Tube/Flow)（GPL-3.0）:
  再生候補クライアントの考え方・定義値を参考にしました。
  Flow のコードは移植していません（本アプリは Swift で独自実装）。
- その他、InnerTube の挙動については公開されている
  非公式クライアント界隈の知見を参考にしています。
  コードを流用した場合は、その箇所に個別の出典を記載します。

## 依存ライブラリ

- サードパーティ製ライブラリへの依存はありません
  （Apple の標準フレームワークのみ）。
