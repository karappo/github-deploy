# github-deploy

GitHub に push した内容を、rsync または lftp でサーバーに転送するデプロイスクリプト集です。ふだんは GitHub Actions から実行します。IP 制限などで Actions から接続できないサーバーには、手元の mac から実行します（[手元版](local/README.md)）。

## 動作フロー

```mermaid
flowchart LR
  subgraph Local
    A[1. 開発]
  end

  A -->|2. Push| B["GitHub<br/>engineer/their-work"]

  subgraph GA["GitHub Actions"]
    direction TB
    C[3. Clone]
    D["4. deploy.sh を取得<br/>karappo/github-deploy"]
    subgraph exec["5. 実行"]
      direction TB
      E["Before<br/><em>カスタマイズ可能</em><br/>置換処理など"]
      F["Sync<br/><strong>rsync or lftp</strong>"]
      G["After<br/><em>カスタマイズ可能</em><br/>キャッシュクリアなど"]
      E --> F --> G
    end
    C --> D --> exec
  end

  B --> GA

  subgraph Servers["デプロイ先"]
    H[本番サーバー]
    I[ステージングサーバー]
  end

  exec -->|配信| Servers
```

## 特徴

- **rsync または lftp** でファイルを転送
- **ブランチごとの環境切り替え** — 環境変数の命名規則で本番・ステージング等を自動判別
- **カスタマイズ可能な前後処理** — [include file](#include-file)で同期前後に任意のスクリプトを実行
- **除外ファイル指定** — [ignore file](#ignore-file)でデプロイ対象外を管理
- **本番へのデプロイにタグを付ける** — 成功したら `ship-YYYYMMDD` のタグを自動で付ける（[本番へのデプロイ後のタグ](#本番へのデプロイ後のタグ)）
- **手元からも実行できる** — IP 制限などで GitHub Actions から接続できないサーバーには、同じ設定・include file・ignore file のまま手元の mac から実行できる（[手元版](local/README.md)）

> **Note**
> このリポジトリは公開しています。クライアント名・サイトの URL・サーバーの情報は書かないでください（コミットメッセージや issue も同じです）。

## セットアップ

### 1. SSH鍵の作成

```sh
ssh-keygen -t rsa -b 4096 -f ~/Desktop/ssh_key -C '<project_name>@github-actions'
```

以下の2ファイルが作成されます。

- `~/Desktop/ssh_key` — 秘密鍵
- `~/Desktop/ssh_key.pub` — 公開鍵

### 2. デプロイ先サーバーの設定

デプロイ先サーバーに接続し、`~/.ssh/authorized_keys` に公開鍵（`ssh_key.pub`）の内容を追記します。

- ファイルが存在しない場合は作成し、パーミッションを `600` に設定
- ファイル末尾に空行があることを確認

### 3. GitHub Secrets の登録

リポジトリの **Settings > Secrets and variables > Actions** で以下を登録します。

| Secret 名 | 内容 |
|:--|:--|
| `SSH_KEY` | 秘密鍵（`ssh_key`）の内容をそのままペースト。末尾の空行を削除しないこと |
| `KNOWN_HOSTS` | ローカルでデプロイ先に SSH 接続後、`~/.ssh/known_hosts` から該当行をコピー。末尾の空行を含めること |

`KNOWN_HOSTS` の例:

```
[ssh-xxx.example.net]:XXXX,[XXX.XXX.XXX.XXX]:XXXX ssh-rsa AAAAB...Q==

```

`KNOWN_HOSTS`の取得には、[このような関数](https://github.com/naokazuterada/dotfiles/blob/main/functions/known-hosts-search)を用意しておくと便利。

### 4. deploy.yml の作成

`.github/workflows/deploy.yml` を作成します。

```yml
name: Deploy

on:
  push:
    branches: [main]

jobs:
  deploy:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
        with:
          submodules: recursive
          fetch-depth: 1

      - name: Setup SSH
        run: |
          mkdir -p ~/.ssh
          echo "${{ secrets.SSH_KEY }}" > ~/.ssh/id_rsa
          chmod 600 ~/.ssh/id_rsa
          echo "${{ secrets.KNOWN_HOSTS }}" > ~/.ssh/known_hosts

      - name: Deploy
        env:
          GITHUB_REF_NAME: ${{ github.ref_name }}
          DEP_MAIN_COMMAND: rsync
          DEP_MAIN_HOST: example.com
          DEP_MAIN_USER: username
          DEP_MAIN_HOST_DIR: /home/username/www
        run: |
          # GitHub の一時的なエラーでは取得をやり直す。ファイルに保存してから実行し、エラー画面などを実行しないようにする
          curl -fsSL --retry 6 --retry-delay 5 --retry-connrefused -o "$RUNNER_TEMP/deploy.sh" https://raw.githubusercontent.com/karappo/github-deploy/refs/heads/main/deploy.sh
          bash "$RUNNER_TEMP/deploy.sh"
```

> **Note**
> private なリポジトリを submodule として参照している場合、`submodules: recursive` では取得できません。
> `actions/checkout` が使うデフォルトの `GITHUB_TOKEN` は、そのワークフローが動いているリポジトリにしか
> 権限を持たないためです（403 になります）。
>
> その場合は、submodule 用のトークンを別途用意して取得するステップが必要です。

#### 複数ブランチへの対応

ステージング環境なども同時にデプロイする場合:

```yml
on:
  push:
    branches: [main, staging]

# ...

      - name: Deploy
        env:
          GITHUB_REF_NAME: ${{ github.ref_name }}
          # main ブランチ用
          DEP_MAIN_COMMAND: rsync
          DEP_MAIN_HOST: example.com
          DEP_MAIN_USER: username
          DEP_MAIN_HOST_DIR: /home/username/www
          # staging ブランチ用
          DEP_STAGING_COMMAND: rsync
          DEP_STAGING_HOST: stg.example.com
          DEP_STAGING_USER: username
          DEP_STAGING_HOST_DIR: /home/username/stg
        run: |
          # GitHub の一時的なエラーでは取得をやり直す。ファイルに保存してから実行し、エラー画面などを実行しないようにする
          curl -fsSL --retry 6 --retry-delay 5 --retry-connrefused -o "$RUNNER_TEMP/deploy.sh" https://raw.githubusercontent.com/karappo/github-deploy/refs/heads/main/deploy.sh
          bash "$RUNNER_TEMP/deploy.sh"
```

### 5. 動作確認

対象ブランチに push 後、リポジトリの **Actions** タブでワークフローの実行結果を確認します。

## 環境変数

`[BRANCH]` にはブランチ名を大文字で指定します（例: `main` → `MAIN`、`staging` → `STAGING`）。

`DEP_[BRANCH]_XXX` が見つからない場合は `DEP_REMOTE_XXX` がフォールバックとして使用されます。複数環境で共通の設定がある場合に便利です。

### 必須

| 変数名 | 値 | 説明 |
|:--|:--|:--|
| `DEP_[BRANCH]_COMMAND` | `rsync` または `lftp` | 同期コマンド（`rsync` 推奨） |
| `DEP_[BRANCH]_HOST` | 例: `example.com` | デプロイ先ホスト |
| `DEP_[BRANCH]_USER` | | SSH または FTP ユーザー名 |
| `DEP_[BRANCH]_HOST_DIR` | 例: `/home/user/www` | デプロイ先ディレクトリ。rsync の場合は**絶対パス**、lftp の場合は**相対パス** |

### オプション

| 変数名 | 値 | 説明 |
|:--|:--|:--|
| `DEP_[BRANCH]_PASSWORD` | | rsync で RSA 認証を使う場合は不要 |
| `DEP_[BRANCH]_FTPS` | `yes` / `no` | デフォルト `yes`。FTPS 非対応サーバーの場合のみ `no` に設定 |
| `DEP_[BRANCH]_PORT` | 例: `2222` | rsync で 22 番以外のポートを使用する場合 |
| `DEP_[BRANCH]_INCLUDE_FILE` | 例: `./.depinc.sh` | [include file](#include-file) のパスまたは URL |
| `DEP_[BRANCH]_IGNORE_FILE` | 例: `./.depignore` | [ignore file](#ignore-file) のパスまたは URL。未指定時は[デフォルト](https://raw.githubusercontent.com/karappo/github-deploy/refs/heads/main/.depignore)を使用 |
| `DEP_[BRANCH]_URL` | 例: `https://example.com` | `HOST_DIR` に対応する公開 URL。[デプロイ先の確認](#デプロイ先の確認)を公開側から行う。**Heteml では指定を推奨** |
| `DEP_[BRANCH]_URL_AUTH` | 例: `user:pass` | 上の URL に Basic 認証があるとき。Secrets から渡す |
| `DEP_TARGET_RETRIES` | 例: `3` | デプロイ先の確認の試行回数。既定 `6`（5 秒間隔） |
| `DEP_TARGET_CHECK` | `false` | デプロイ先の確認をしない |
| `DEP_SYNC_RETRIES` | 例: `3` | rsync の試行回数。既定 `6`（5 秒間隔）。デプロイ先が見えない・通信が切れた・別の場所につながった・接続できないとき（終了コード 11・12・97・255）だけやり直す |

#### デプロイ先の確認

同じホストの同じパスでも、接続によって公開されていない別のディレクトリにつながるホストがあります（Heteml。[#13](https://github.com/karappo/github-deploy/issues/13)）。そこに書き込んで成功扱いにしないよう、rsync では次の確認をします。

1. その回だけの名前の目印（`dep-check-xxxx.txt`）をデプロイ先に置く
2. 目印が正しい場所にあるかを確かめる。`DEP_[BRANCH]_URL` があれば公開側から読み、なければ別の接続2回で見えるかを調べる。違えば、名前を変えて置き直す
3. 以後の処理（rsync と、WordPress 用 include のサーバー側の処理）は、同じ接続の中で目印を確かめてから行う。目印がなければ何もせず、つなぎ直す
4. 最後に目印を消す

確かめられなければ、何も配信せずに中断します。デプロイ先のディレクトリがまだないとき（初回）は、確認を飛ばします。lftp では確認しません。

WordPress 用 include（`wordpress/`）を使う場合の追加変数:

| 変数名 | 値 | 説明 |
|:--|:--|:--|
| `DEP_WP_DIR` | 例: `wp` | WP コアのディレクトリ（HOST_DIR からの相対）。`.maintenance` の設置先に使う。既定 `wp`。サーバーにまだこのディレクトリがない（初回のデプロイなど）ときは、メンテ表示を飛ばしてログに `skipped` と出す（書き間違いのときも同じ表示になるので、初回でないのに出たら値を確かめる）。直前のバージョン確認でサーバーの WordPress を読めていたときは飛ばさず再試行し、それでも置けなければデプロイを中断する |
| `DEP_MAINTENANCE_MAX_MINUTES` | 例: `30` | デプロイ中のメンテ表示を維持する最大時間（分）。既定 `15`。WordPress の 10 分自動解除を避けつつ、解除に失敗したときの自動復帰上限（この値 + 10 分）にもなる。同期に時間がかかり、終わる前にメンテが解除されてしまうサイトでは伸ばす |
| `DEP_MAINTENANCE_RETRIES` | 例: `3` | メンテ ON / OFF とパーミッション設定の試行回数。既定 `6`（5 秒間隔）。SSH/FTP の連続接続を制限するホストや、デプロイ先が一時的に見えなくなるホスト向け |
| `DEP_MAINTENANCE_SKIP` | `1` | メンテ表示を一切行わない。メンテ ON に失敗するとデプロイは中断するため、どうしても設置できないサイトを配信するための逃げ道 |
| `DEP_WP_SKIP_VERSION_CHECK` | `1` | デプロイ前のコアバージョン照合を行わない。サーバ側の方が新しいと中断するため、巻き戻りを承知で配信するための逃げ道 |

## 本番へのデプロイ後のタグ

本番（`main` または `master`）へのデプロイが成功すると、デプロイしたコミットに `ship-YYYYMMDD`（日本時間の日付）のタグを付けて push します。いつ何を本番に出したかを、タグで追えるようにするためです。

- 同じ日の2回目以降は `ship-YYYYMMDD-2`、`ship-YYYYMMDD-3` …
- 同じコミットにその日のタグがもう付いていれば（ジョブの再実行など）、付けません
- タグを付けられなかったとき（権限がないなど）は、ログに `[WARNING]` を出すだけで、デプロイは成功のままにします
- GitHub Actions の外（[手元版](local/README.md)）では付けません

| 変数名 | 値 | 説明 |
|:--|:--|:--|
| `DEP_SHIP_TAG` | `false` | タグを付けない |
| `DEP_SHIP_TAG_PREFIX` | 例: `nouhin-` | タグの頭の部分。既定 `ship-` |

タグの push には、ワークフローのトークンに書き込みの権限が要ります。ログに `could not push tag` と出るときは、`deploy.yml` に次を足してください。

```yaml
permissions:
  contents: write
```

## Include file

同期の前後にカスタム処理を実行できるファイルです。

### 用途の例

- 環境ごとの DB 設定の切り替え
- ステージング環境のみ Basic 認証を有効化
- デプロイ後のパーミッション設定

### 使い方

`before_sync` と `after_sync` の2つの関数を定義します。

.depinc.sh

```sh
before_sync(){
  # 同期前の処理
}
after_sync(){
  # 同期後の処理
}
```

環境変数でパスを指定します。

```yml
env:
  DEP_REMOTE_INCLUDE_FILE: ./.depinc.sh
```

URL での指定も可能です。

```yml
env:
  DEP_REMOTE_INCLUDE_FILE: https://raw.githubusercontent.com/karappo/github-deploy/refs/heads/main/include-files/wordpress/.depinc.sh
```

### WordPress での例

wp-config.php で環境ごとの DB 設定を切り替える場合:

```php
// ローカル環境（デプロイ時に除去される）
//DEP_REMOTE_RM /*
define('DB_NAME', 'LOCAL_DATABASE');
define('DB_USER', 'root');
define('DB_PASSWORD', 'root');
define('DB_HOST', 'localhost');
//DEP_REMOTE_RM */

// 本番環境（main ブランチのデプロイ先でのみ有効化）
//DEP_MAIN_RM define('DB_NAME', 'PROD_DATABASE');
//DEP_MAIN_RM define('DB_USER', 'PROD_USER');
//DEP_MAIN_RM define('DB_PASSWORD', 'PROD_PASSWORD');
//DEP_MAIN_RM define('DB_HOST', 'PROD_HOST');

// ステージング環境
//DEP_STAGING_RM define('DB_NAME', 'STAGING_DATABASE');
//DEP_STAGING_RM define('DB_USER', 'STAGING_USER');
//DEP_STAGING_RM define('DB_PASSWORD', 'STAGING_PASSWORD');
//DEP_STAGING_RM define('DB_HOST', 'STAGING_HOST');
```

.htaccess でステージング環境のみ Basic 認証を有効化する場合:

```apache
# Basic Authentication
#DEP_STAGING_RM <Files ~ "^\.(htaccess|htpasswd)$">
#DEP_STAGING_RM deny from all
#DEP_STAGING_RM </Files>
#DEP_STAGING_RM AuthUserFile /home/example/www/.htpasswd
#DEP_STAGING_RM AuthGroupFile /dev/null
#DEP_STAGING_RM AuthName "Please enter your ID and password"
#DEP_STAGING_RM AuthType Basic
#DEP_STAGING_RM require valid-user
#DEP_STAGING_RM order deny,allow
```

### 用意済み include file

[`include-files`](https://github.com/karappo/github-deploy/tree/main/include-files) ディレクトリに以下のテンプレートがあります。

| ディレクトリ | 用途 |
|:--|:--|
| `php/` | PHP サイト向け（htaccess・robots.txt・PHP ファイルの置換処理） |
| `wordpress/` | WordPress 向け（置換処理 + デプロイ中のメンテナンス表示 + パーミッション設定）。rsync(SSH) / lftp(FTP) 両対応。lftp ではメンテ表示のみ行いパーミッション設定は skip する |
| `coreserver/` | CoreServer 向け（SSH 登録 + PHP の置換処理） |
| `modx-tmpl/` | MODX 向けテンプレート（要カスタマイズ） |

## Ignore file

同期時に転送から除外するファイルを指定します。

.depignore

```sh
.git/
.sass-cache/
.gitignore
README*

# github-deploy
.depignore
.depinc.sh
deploy.sh
```

環境変数でパスを指定します。

```yml
env:
  DEP_MAIN_IGNORE_FILE: ./.depignore
```

未指定の場合は[デフォルトの ignore file](https://raw.githubusercontent.com/karappo/github-deploy/refs/heads/main/.depignore) が自動的にダウンロードされます。

**注意:** コメントは行頭の `#` のみ対応。行中の `#` はコメントとして扱われません（lftp の制約）。

## FAQ

### `Fatal error: Certificate verification: Not trusted` が出る

デプロイ先サーバーが FTPS に対応していない可能性があります。`DEP_[BRANCH]_FTPS` を `no` に設定してください。

```
[DEPLOY] - sync -> via FTPS
ftp://user:password@host.com
mirror: Fatal error: Certificate verification: Not trusted
[DEPLOY] - sync -> [ERROR]
```

### 特定のタイミングでデプロイをスキップしたい

コミットメッセージに `[skip ci]` を含めると、GitHub Actions の実行がスキップされます。

```sh
git commit --allow-empty -m '[skip ci]'
```

参考: [GitHub Actions - ワークフローのスキップ](https://docs.github.com/ja/actions/managing-workflow-runs-and-deployments/managing-workflow-runs/skipping-workflow-runs)

## ライセンス

[MIT License](https://github.com/karappo/github-deploy/blob/main/LICENSE-MIT)
