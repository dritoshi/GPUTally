<p align="center"><img src="docs/icon.png" width="128" alt=""></p>
<h1 align="center">GPUTally</h1>
<p align="center">GPUスパコンの使用量を、macOSのメニューバーに。</p>
<p align="center">
  <a href="https://github.com/dritoshi/GPUTally/releases/latest"><img src="https://img.shields.io/github/v/release/dritoshi/GPUTally?style=flat-square&amp;color=0a0a0c" alt="最新のリリース"></a>
  <a href="https://github.com/dritoshi/GPUTally/actions/workflows/ci.yml"><img src="https://img.shields.io/github/actions/workflow/status/dritoshi/GPUTally/ci.yml?branch=main&amp;style=flat-square&amp;label=build%20%26%20test" alt="ビルドとテストの結果"></a>
  <a href="#インストール"><img src="https://img.shields.io/badge/macOS-14%2B-0a0a0c?style=flat-square" alt="macOS 14以降"></a>
  <a href="https://github.com/dritoshi/homebrew-tap"><img src="https://img.shields.io/badge/brew-dritoshi%2Ftap%2Fgputally-orange?style=flat-square" alt="Homebrew: dritoshi/tap/gputally"></a>
  <a href="LICENSE"><img src="https://img.shields.io/github/license/dritoshi/GPUTally?style=flat-square&amp;color=6e5aff" alt="ライセンス: MIT"></a>
</p>
<p align="center"><a href="README.md">English</a> | 日本語</p>

<p align="center">
  <img src="docs/popover-light.ja.png" width="300" alt="メニューバーから開く画面（ライト）">
  <img src="docs/popover-dark.ja.png" width="300" alt="メニューバーから開く画面（ダーク）">
</p>

SSHでスパコンにログインし、Slurmのコマンドで使用量を取得します。表示はMacの言語に合わせて、日本語か英語になります。画像の数字と名前は架空のものです。

表示する内容:

- 期間（年度・月・指定日から）の累積GPU時間。自分の分とaccount全体を並べて表示
- 今日・今月のGPU時間、実行中のGPU数、待機中のジョブ数（自分と全体）
- 日別・月別のグラフと、GPUの種類・account・ユーザーごとの内訳（自分とほかの人を色分け）
- 上限に対する割合と、期間の経過との比較。上限に達すると、メニューバーのアイコンが変わります
- 更新できる状態か、最終更新の時刻、次回の更新予定

## インストール

macOS 14以降で動きます。[Homebrew](https://brew.sh/ja/)で入れます。

```bash
brew install dritoshi/tap/gputally
```

```bash
gputally
```

Dockには出ず、メニューバーに表示されます。インストールのときに、手元のMacでソースからビルドします（Command Line Toolsを使います）。

Finderの「アプリケーション」からも開けるようにするには、次を実行します。

```bash
ln -s "$(brew --prefix)/opt/gputally/GPUTally.app" /Applications/
```

Homebrewを使わない場合は、このレポジトリをクローンして `./scripts/build-app.sh` を実行し、できた `dist/GPUTally.app` を `/Applications` に移してください。

### 更新

設定の「情報」で、新しい版があるかを確認できます。1日に1回の自動確認は、同じ画面で止められます。

```bash
brew update && brew upgrade gputally
```

更新したら、もう一度 `gputally` を実行してください。開いたままの古い版は、新しい版を開くと自動で終了します。

### アンインストール

GPUTallyを終了してから実行します。設定も消すには、`~/Library/Application Support/GPUTally` を削除してください。

```bash
brew uninstall gputally
```

## 使い始める

![設定画面](docs/settings.ja.png)

### 接続の準備

GPUTallyは手元の `/usr/bin/ssh` をそのまま使います。鍵も `~/.ssh/config` も普段と同じもので、パスワードや鍵を預かることはありません。

1. 必要ならVPNに接続します。
2. ターミナルで `ssh 接続先` を実行し、パスワードなしで入れることを確かめます。
3. 鍵にパスフレーズがある場合は、`ssh-add --apple-use-keychain ~/.ssh/鍵` で登録します。再起動後も使うには、`~/.ssh/config` に次を加えます。

   ```
   Host *
     AddKeysToAgent yes
     UseKeychain yes
   ```

4. 設定画面で接続先を入力し、「接続テスト」を押します。設定・鍵・ネットワーク・ログイン・取得のどこで止まったかがわかります。
5. ログインまで成功すると、自分が所属するaccount（課題番号やグループ）を取得し、「集計」の「account」から選べるようになります。複数選べます。一覧に出ない名前は「直接入力する」で入れてください。

1Passwordなど別のssh-agentを使う場合は、`~/.ssh/config` の `IdentityAgent` に指定してください。シェルの設定ファイルに書いた `SSH_AUTH_SOCK` は、Finderから開いたアプリには伝わりません。

### パスワードやワンタイムパスワードが必要なスパコン

「ターミナルでログイン」を押し、ターミナルで認証します。その接続（SSHのControlMaster）が続く間、GPUTallyが使い回して自動更新します。GPUTallyを終了すると、この接続も切れます。`~/.ssh/config` で `ControlPath` を指定している場合はその接続を使い、終了しても切りません。接続の共有を禁止しているセンターでは使わないでください。

## 自分とaccount全体

1回の更新で、自分の分とaccountのほかの人の分を両方取得します。設定の「使う数字」は、メニューバーに出す数字と、上限と比べる数字を選ぶものです。

ほかの人のジョブを非公開にしているスパコン（slurmdbdの `PrivateData` に `jobs` がある）では、一般の利用者には自分のジョブしか見えません。その場合は、ほかの人の合計だけを `sreport` から求めます。非公開かどうかを確かめられず、ほかの人のジョブが1件も見つからないときも同じです。

- 「ほかの人」は、`sreport` の課題全体から `sreport` の自分の値を引いたものです。1時間ごとの集計なので、直近の分は入りません。
- 「account全体」は、`sacct` で数えた最新の自分の分に「ほかの人」を足したものです。`sreport` の課題全体の値とは、自分の直近の分だけ違います。
- 下位のaccountがあれば、その分も「account全体」に含みます。
- 今日・今月・グラフ・内訳・実行中・待機中は、自分の分だけです。
- 合計も非公開（`PrivateData` に `usage` がある）か、`sreport` を使えないときは、「account全体」を「—」にします。

accountを使っていないスパコン（所属accountがなく、自分のジョブのaccountもすべて空欄）では、全利用者のジョブを集計して「クラスタ全体」と表示します。ジョブが非公開なら「—」にして、理由を表示します。

accountを選ばずに「所属すべて」にすると、自分の分には、いまは所属していないaccountで使った分も含まれます。

## 設定と通信

設定画面の「表示」で、外観を「システムに合わせる」「ライト」「ダーク」から選べます。スパコンの設定を変えると、画面の下に「保存」と「元に戻す」が出ます。保存するまでは反映されません。

表示する言語はMacの設定に従います。優先する言語の一覧で、日本語と英語のうち先にあるほうを使い、どちらも無ければ英語にします。日付・時刻・数字の書き方は、Macの地域の設定に従います。

設定は `~/Library/Application Support/GPUTally/config.json` に保存されます。同じフォルダーの `history` には、終わったジョブの記録（利用者名・account・GPUの数・時刻）が入ります。ほかの人の分も含むので、自分だけが読めるようにしてあります。ジョブ名は残しません。スパコンの登録を消すと、その記録も消えます。

GPUTallyが通信する相手は、設定したスパコン（踏み台を含む）と、新しい版の確認に使うGitHubだけです。GitHubには、使用量や設定を送りません。

スパコンから使用量を取得する接続では、`~/.ssh/config` で有効にしていても、ssh-agent・X11・ポートの転送を使いません。

## 接続状態の見方

| 表示 | 意味 | 自動更新 |
|---|---|---|
| 更新できています | 前回の取得に成功 | 設定した間隔で更新 |
| スパコンに届きません | VPNが切れているなど | つながりしだい再開（1分ごとと、ネットワークが変わったときに確認） |
| スパコンの応答がありません | 接続はできたが、制限時間内に取得が終わらない | 設定した間隔で再試行 |
| 認証が必要です | 鍵が使えない、またはパスワードが必要 | 停止。失敗を繰り返して遮断されるのを防ぐため |
| ホスト鍵の確認が必要です / 変わっています | 初めてのホスト、または鍵が記録と違う | 停止 |
| 使用量を取得できません | ログインはできたがコマンドが失敗 | 設定した間隔で再試行 |

更新できない間は、メニューバーの表示が薄くなります。スパコンから確認できなかった値は、0ではなく「—」と表示します。

## 計算方法

GPU時間 = 割り当てられたGPUの数 × 実行時間。機種による重み付けや換算はしません。センターの課金ポイントとは一致しないことがあります。

- 全体 = 自分（`sacct -u 自分`）+ ほかの人（`sacct -a -A account` から自分を除いたもの）です。
- `sacct -X -D` の全ジョブを、期間の境界で切って合計します。再投入されたジョブは、実行した回ごとに数えます。
- GPUの数は `AllocTRES` の `gres/gpu` です。GPUを割り当てて使わなかった時間も含みます。
- MIGなどで分割したGPUは、Slurmの記録どおり1個と数えます。
- 一時停止していた時間は除きます。いつ止まっていたかはわからないので、日別と月別では、実行期間の全体に均等に割り振ります。
- 終了時刻が無いのに `squeue` にも無いジョブは除き、その件数を画面に出します。
- 日付の区切りはMacのタイムゾーンです。
- 「Slurmに設定された上限」は `sshare` の `GrpTRESMins` と `GrpTRESRaw` です。Slurmの設定によっては使用量が時間とともに減衰するため、累積の値とは一致しません。QOSに設定された上限には対応していません。

### スパコンの負荷を抑えるしくみ

- **自動更新の間隔**：標準は2時間、最短は1時間です。設定の「一般」で全体の間隔を、各スパコンの設定で個別の間隔を選べます。起動したときやスリープから戻ったときも、前回の取得から間隔が過ぎていなければ取得しません。「更新」ボタンを押したときは、すぐに取得します。
- **差分だけの取得**：終わったジョブの記録をMacに残し、2回目からは「前回の取得の24時間前」より後だけを `sacct` で読みます。24時間さかのぼるのは、記録が遅れて届いたジョブを拾うためです。
- **全部の読み直し**：週に1回、期間の初めから全部を読み直します。設定・所属・ジョブの公開範囲が変わったときと、前回動いていたジョブが見つからないときも読み直します。24時間より遅れて直された記録は、数字に入るまで最長で約1週間かかります。
- **圧縮**：ジョブの一覧は圧縮して受け取ります。

account全体の取得に60秒以上かかるときは打ち切り、自分の分だけを表示します。すべての取得を合わせて100秒を超えたときは、スパコン側で動いているコマンドも止めます。

スパコン側で実行するSlurmのコマンドは、`sacct` `squeue` `sshare` `sreport` `sacctmgr show` だけです。ほかに使うのは `date` `id` `awk` など標準のコマンドで、何も書き込みません。

## Slurm以外のスパコン

設定の「取得方法」で「その他」を選ぶと、任意のコマンドの出力から正規表現で数値を読み取れます。グループ名は「一覧を取得」を押すと、自分が所属するUnixグループから選べます。ABCI 3.0（`show_point`）とTSUBAME4.0（`t4-user-info group point`）のプリセットがあります。どちらも公式ドキュメントの出力例に合わせたもので、実機では確認していません。

「取得コマンド」と「事前コマンド」は、スパコン側で自分の権限のまま実行されます。人から受け取ったコマンドは、内容を確かめてから入力してください。

## 開発

```bash
./scripts/check.sh
```

ビルドとテストを実行し、英語の訳がそろっているかも調べます。Xcode本体は不要で、Command Line Toolsだけで動きます。テストは `Tests/Fixtures` の偽の `ssh` とSlurmコマンドを使い、スパコンには接続しません。`main` へのpushとプルリクエストのたびに、GitHub Actionsでも同じ検査を実行します。

画面の文字はソースコードに日本語で書き、英語の訳は `Resources/en.lproj/Localizable.strings` に置きます。

アイコンは `swift scripts/make-icon.swift Resources/AppIcon.icns` で描き直せます。版は `scripts/version.sh` で決めます。

## 謝辞

メニューバーで使用量を見る発想と画面の構成は、[CodexBar](https://github.com/steipete/CodexBar)を参考にしました。

## ライセンス

[MIT](LICENSE)
