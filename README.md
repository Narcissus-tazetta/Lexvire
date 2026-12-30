# Lexvire

Appleの日本語入力の誤変換を、端末内の小さなAIで補うmacOSアプリです。Appleの日本語入力はそのまま使います。

- **候補におすすめを出す:** 変換候補の中に文に合う語があれば「Tab」の印を付けます。Tabキーで選べます。
- **確定した後に直す:** 確信の高い誤変換は、Returnで確定したときに自動で直します。⌘Zで戻せて、戻した直しは以後出しません。自動修正は設定でオフにできます。
- **候補を開いていないときも知らせる:** 打つ手が止まったときや確定した後に、「高生 → 恒星 Tab」のように文の近くに出します。
- **固有名詞の辞書(任意):** 人名・地名・会社名・作品名などを追加で取得できます。いつでも消せます。

Dockにもメニューバーにも出ません。もう一度アプリを開くと設定ウインドウが出ます。

## Google日本語入力との違い

どちらが上というより、役割が違います。Google日本語入力は日本語入力そのものを置き換え、LexvireはAppleの日本語入力に後から直しを足します。

| | Lexvire | [Google日本語入力](https://www.google.co.jp/ime/) |
| --- | --- | --- |
| 使い方 | Appleの日本語入力のまま使う | 入力方法を切り替えて使う |
| 得意なこと | 前後の文に合わない変換を見つけて直す | 豊富な語彙と、数文字からの補完 |
| 確定した後の自動修正 | あり | 公式ページに記載なし |
| 語彙 | Appleの辞書+任意の固有名詞の辞書(手動で取得) | Webから作った辞書(自動で更新) |
| 入力した文章の送信 | しない | しない |
| 対応 | macOS(Apple Silicon) | macOS、Windows |
| 完成度 | 個人が作ったベータ版 | 長く使われている製品 |

### 変換の正しさ(自分調べ)

調整に使っていない119文を変換し、文ごとに決めた大事な語がすべて正しかった数です(2026年12月)。

| 変換のしかた | 正しい文 |
| --- | --- |
| Appleの日本語入力だけ | 104 / 119 |
| Apple+Lexvireの自動修正 | 105 / 119 |
| Apple+Lexvire(おすすめもTabで選ぶ) | **109 / 119** |
| Googleの公開変換サービス | 86 / 119 |

- **Google日本語入力そのものは測っていません。** 比べたのは、Webで公開されている変換サービス(google.com/transliterate)の第1候補です。Google日本語入力なら結果は変わる可能性があります。
- Appleの結果には、測ったMacでの学習が含まれます。Googleには読みだけを渡しています。
- 問題文はAIで作ったもので、ふだんの文章とは傾向が違うかもしれません。

## 必要なもの

- Apple SiliconのMac
- macOS 14以降(動作を確認したのはM5のmacOS 27.2.1だけです。ほかの環境では動かない可能性があります)
- Appleの日本語入力(ローマ字入力)

## 入れ方

ベータ版です。

1. [Releases](https://github.com/Narcissus-tazetta/Lexvire/releases)からzipをダウンロードして開き、`Lexvire.app` を「アプリケーション」に移します。
2. 開きます。Appleの公証を受けていないため、最初は警告が出ます。「システム設定 → プライバシーとセキュリティ」で「このまま開く」を選びます。
3. 設定ウインドウの案内に従って、アクセシビリティを許可し、変換モデル(約74MB)を取得します。

自動更新はまだありません。新しい版はReleasesから入れ直してください。

## 自分でビルドする

XcodeとCMakeが必要です(確認したのはmacOS SDK 27.3、Swift 6.4.4)。

```zsh
brew install cmake
git clone https://github.com/Narcissus-tazetta/Lexvire.git
cd Lexvire
zsh local-signing.sh   # 最初の1回だけ
zsh build-app.sh 0.1.0
ditto .build/app/Lexvire.app /Applications/Lexvire.app
open /Applications/Lexvire.app
```

`local-signing.sh` は、このMacだけで使う署名用の証明書を専用のキーチェーンに作ります。省いてもビルドできますが、作り直すたびにアクセシビリティの許可をやり直すことがあります。

## 読み取る内容

- 変換候補が開いているとき、日本語を打ち始めたとき、打つ手が止まったとき、確定した直後に、カーソルの前後の文章(おおむね2000文字まで)を読みます。その範囲だけを読めないアプリでは、入力欄全体を読みます。
- 打ったキーは、変換した範囲と読みを知るためだけに使い、文を見直したら捨てます。
- 文章は端末内だけで処理し、送信しません。通信するのは、変換モデルと辞書を取得するときだけです。
- 保存するのは、使わなかったおすすめの語の組(「案同士→安藤氏」など)だけです。
- パスワード欄では動きません。設定の「使わないアプリ」に入れたアプリでは何も読みません。ターミナル類は最初から入っています。

## 苦手なこと

- 読みが同じ語の使い分け(「対象」と「対称」、「暑い」と「厚い」など)は直せないことがあります。
- わざとひらがなで書いた語に漢字をすすめることがあり、まれに自動で漢字に直します。
- 誤ったおすすめを出すことがあります。同じものを3回続けて使わないと、出なくなります。
- かな入力では確認していません。
- 入力欄の文章をほかのアプリに見せないアプリでは動きません。VS Codeでは設定 `editor.accessibilitySupport` を `on` にしてください。

## ライセンス

ソースコードは[MIT License](LICENSE)です。次のものはリポジトリに含まれません。llama.cppとSparkleはビルド時に取得してアプリに組み込み、モデルと辞書はアプリの中で取得します。

| 名前 | 用途 | ライセンス |
| --- | --- | --- |
| [llama.cpp](https://github.com/ggml-org/llama.cpp) | モデルの実行 | MIT |
| [Sparkle](https://github.com/sparkle-project/Sparkle) | アプリの更新(配布元が未設定のため無効) | MIT |
| [zenz-v3.2-small](https://huggingface.co/Miwa-Keita/zenz-v3.2-small-gguf) | 変換モデル | CC BY-SA 4.0 |
| [mozcdic-ut-personal-names](https://github.com/utuhiro78/mozcdic-ut-personal-names) | 人名の辞書 | Apache License 2.0 |
| [mozcdic-ut-place-names](https://github.com/utuhiro78/mozcdic-ut-place-names) | 地名の辞書 | パブリックドメイン(日本郵便のデータ) |
| [mozcdic-ut-sudachidict](https://github.com/utuhiro78/mozcdic-ut-sudachidict) | 会社名・作品名などの辞書 | Apache License 2.0 |
| [mozcdic-ut-jawiki](https://github.com/utuhiro78/mozcdic-ut-jawiki) | Wikipediaの見出し語の辞書 | CC BY-SA |

LexvireはApple Inc.とは関係ありません。
