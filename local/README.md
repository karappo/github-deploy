# 手元（mac）から実行するデプロイ

IP 制限などで GitHub Actions から接続できないサーバー向けに、github-deploy を手元の mac から実行する仕組みです。

- 設定（`DEP_*` 変数）・[ignore file](../README.md#ignore-file)・[include file](../README.md#include-file) は GitHub Actions 版と共通です。Actions 版から移るとき、または Actions 版へ戻すときは、変数をそのまま書き写せます
- 送るのは **origin に push 済みのコミット**です。手元の未コミット・未 push の変更や、未追跡のファイルは送りません（Actions と同じ中身になります）
- 送る中身は、リポジトリの隣のフォルダ（例: `~/Sites/example.com(deployed-20261203)`）に書き出し、送り終えたあとも残します（[書き出しフォルダ](#書き出しフォルダ)）
- 送る前に、上げる・消すファイルの一覧を出し、確認してから反映します
- 終わると記録のタグを付けて push します

GitHub Actions から接続できるサーバーなら、Actions 版（[README](../README.md)）を使ってください。

手元でビルドしてから送るサイト（Nuxt の `generate` で書き出した `dist/` を送るものなど）は対象外です。手元版は Git の中身（origin に push 済みのコミット）を送る仕組みのためです。

## 準備

```sh
brew install bash coreutils gnu-sed grep rsync lftp
```

include file は GitHub Actions（Linux）向けに、bash 4 と GNU 版のコマンドを前提に書かれています。手元版は、Homebrew で入れたこれらを優先して使います（`PATH` を変えるのはこのスクリプトの中だけです）。macOS の `/usr/bin/rsync` は互換品の openrsync なので、rsync も Homebrew のものを使います。

本体と include file を mac 標準のコマンドでも動く書き方にする件は [#12](https://github.com/karappo/github-deploy/issues/12) で検討しています。

## サイトへの導入

1. [`project-deploy.sh`](project-deploy.sh) をサイトのリポジトリ直下に `deploy.sh` として置き、設定を書き換える（実行権限を付ける）
2. `.depignore` を置く（[標準のもの](../.depignore)から作る）。`deploy.sh` は標準の `.depignore` で除外済み
3. コミットして push する

```sh
./deploy.sh main --dry-run   # 上げる・消すファイルを確かめる（サーバーには書き込まない）
./deploy.sh main             # 確認のあと反映する
```

| オプション | 説明 |
|:--|:--|
| `--dry-run` | 上げる・消すファイルを表示するだけ。`npm run deploy main --dry-run` のように npm が受け取ってしまった場合（`npm_config_dry_run=true`）も、付いたものとして扱う |
| `--full` | （lftp のみ）前回との差分ではなく、すべてのファイルを上げる。サーバーのファイルは消さない |
| `--yes` | 確認せずに反映する。古い書き出しフォルダは聞かずに残す |
| `--keep` | （`--dry-run` と使う）書き出した中身を `(dry-run)` フォルダに残す。送る前に中身を開いて確かめたいときに |

## 設定

[GitHub Actions 版の環境変数](../README.md#環境変数)と同じものを、`deploy.sh` の中で `export` します。`DEP_[BRANCH]_XXX` がなければ `DEP_REMOTE_XXX` を使う点も同じです。

手元版だけの設定:

| 変数名 | 説明 |
|:--|:--|
| `DEP_BRANCHES` | **必須**。デプロイしてよいブランチ（空白区切り）。deploy.yml の `on.push.branches` に当たる。ここにないブランチを指定すると止まる |
| `DEP_[BRANCH]_VPN` | 送る前に接続する VPN の名前（メニューバーの VPN のメニューに出る名前。例: `MyVPN`）。サーバーに届かなければメニューバーから接続し、届くまで待ってから送る。終わったら切断する（もともと届いていたら接続も切断もしない）。下の「VPN」を参照 |
| `DEP_[BRANCH]_TAG_PREFIX` | 記録のタグの頭。既定は `main` / `master` が `ship`、それ以外が `deploy-<ブランチ>`。タグは `<頭>-YYYYMMDD`（同じ日の2回目からは `-2`, `-3`…） |

パスワードは `deploy.sh` に書きません。lftp は実行時に聞かれます。rsync は SSH 鍵を使います（鍵がなければ ssh がパスワードを聞きます。接続は1本にまとめるので、聞かれるのは1回です）。`DEP_HOST` には `~/.ssh/config` の `Host` 名も使えます。

### VPN

`DEP_[BRANCH]_VPN` を指定すると、メニューバーの VPN のメニューから「接続: <名前>」「接続解除: <名前>」を選びます（AppleScript）。`scutil --nc` からは操作できない VPN もあるためです。次の2つを一度だけ設定してください。

- システム設定 > VPN で「メニューバーに VPN の状況を表示」をオン
- システム設定 > プライバシーとセキュリティ > アクセシビリティ で、使っているターミナル（ターミナル.app、iTerm など）を許可

IP 制限を免除された場所（事務所など）からは VPN なしで、それ以外からは VPN ありで実行したいときは、`deploy.sh` で `DEP_REMOTE_VPN` を条件つきで設定します（例: `[ "${VPN:-}" = 1 ] && export DEP_REMOTE_VPN=MyVPN` として、`VPN=1 ./deploy.sh main` で実行）。

`DEP_[BRANCH]_VPN` を指定していないときも、送る前にサーバーに届くかを確かめ、届かなければすぐに止まります（VPN が要る場所から VPN なしで実行したとき、ssh や lftp が長く待ったあとに分かりにくいエラーで止まるのを避けるため）。踏み台（ProxyJump など）を通す設定では確かめません。

## 書き出しフォルダ

送る中身は、手元の作業フォルダではなく、origin のコミットから書き出したものです（サブモジュールも記録されたコミットで書き出します。サブモジュールの方を push し忘れていると止まります）。書き出し先はリポジトリの隣です。

| フォルダ | いつできるか |
|:--|:--|
| `<フォルダ名>(deploying)` | 実行中 |
| `<フォルダ名>(deployed-20261203)` | 送り終えたとき。末尾は記録のタグにそろえる（`ship-20261203-2` なら `(deployed-20261203-2)`、`deploy-staging-20261203` なら `(deployed-staging-20261203)`） |
| `<フォルダ名>(deploy-failed-20261203-153012)` | 送っている途中で失敗したとき（どこまで送ったか確かめるため） |
| `<フォルダ名>(dry-run)` | `--dry-run --keep` のとき（毎回作り直す） |

- 中身は、include で書き換えたあと（マーカーを除いたあと）の、実際に送った形です。ただし `.depignore` で除外したファイルも入っています（送っていないものも含む）
- `--dry-run`（`--keep` なし）や確認で N と答えたとき、送る前のエラーでは、何も送っていないので消します
- 送り終えたあと、前回までの `(deployed-…)` `(deploy-failed-…)` を一覧で出し、消してよいか聞きます（Enter だけなら残す。`--yes` のときは聞かずに残す）。今回の分は残るので、手元には常に直近のものがあります
- 消してしまっても、記録のタグからいつでも同じ中身を作り直せます
- 手元版が作った印（`.github-deploy-export`。サーバーには送らない）が入っているフォルダにしか触りません。同じ名前のフォルダがほかにあれば、何も消さずに止まります。今までの `xxx(deploy)` クローンにも触りません（使わなくなったら手で消してください）
- 書き出しやサーバーとの比較に使う一時ファイルは `$TMPDIR` に作り、終わると消します

## GitHub Actions 版との違い

| | GitHub Actions 版 | 手元版 |
|:--|:--|:--|
| rsync | `-aIzh --delete`（毎回すべてのファイルを送り直す） | `-rlpzh --checksum --delete`。中身が同じファイルは送らないので、事前の一覧に本当に変わったものだけが出る。日時は保たない（書き出したファイルの日時はすべてコミットの日時になるため） |
| lftp | `mirror -R --delete`（日時で比べるため、ほぼすべてを送り直す） | **前回のタグとの差分だけ**を送り、Git で消したファイルだけを消す。Git で管理していないサーバーのファイルには触らない。フォルダが空になれば消す |
| `.depignore` の読み方 | rsync は rsync の書き方、lftp は `-X` に変換 | どちらも rsync の書き方（lftp で消すファイルも同じ判定） |
| `.htaccess` | — | lftp では最後に上げる（ページより先に書き換わらないように） |
| 前処理（`before_sync`） | 1回 | 一覧を作る前に1回（メンテ表示は出さない）、反映の直前にもう1回。マーカーの除去は2回目には何もしない |

### lftp の差分の起点

lftp では、前回のデプロイのタグ（`ship-YYYYMMDD` など）から今回のコミットまでに変わったファイルだけを送ります。サブモジュールの中の変更もたどります。

タグがない（初めて手元版を使う）ときは止まります。サーバーの今の中身と同じコミットが分かれば、そこにタグを付けてから実行してください。

```sh
git tag -a ship-20261202 <コミット> -m 'デプロイの起点' && git push origin ship-20261202
```

分からなければ `--full` で全ファイルを上げてください（サーバーのファイルは消しません）。そのあとは差分で送れます。

タグは push して共有します。ほかの人が手元でデプロイしたあとも、正しい起点から差分を取れるようにするためです。

## include file を使うとき

- 一覧を作る前に `before_sync` を1回呼びます。このときは `DEP_MAINTENANCE_SKIP=1` にしているので、WordPress 用 include はメンテ表示を出しません（バージョンの照合だけ行います）
- `after_sync` は反映したときだけ呼びます。`--dry-run` では呼びません
- `.depinc-extra.sh` の `before_sync_extra` は一覧を作る前にも呼ばれます。サーバーに書き込む処理は `after_sync_extra` に書いてください
- include file のメッセージに「deploy.yml に `DEP_WP_SKIP_VERSION_CHECK: 1` などを足す」とあるときは、`deploy.sh` に `export DEP_WP_SKIP_VERSION_CHECK=1` を足すと読み替えてください（用が済んだら消す）
- WordPress 用 include の `after_sync`（rsync のとき）は、全ファイルのパーミッションを 705 / 604 にそろえます。サーバーの決まりが違うサイトでは、php 用 include か、サイト独自の include を使ってください
