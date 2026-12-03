#!/bin/bash
# 手元からデプロイする（IP 制限などで GitHub Actions から接続できないサーバー向け）
#
#   ./deploy.sh main --dry-run   送る・消すファイルを表示するだけ
#   ./deploy.sh main             確認のあと反映する
#
# - 送るのは origin に push 済みの内容。手元の未コミット・未 push の変更は送らない
# - 終わると記録のタグ（main は ship-YYYYMMDD）を付けて push する
# - 必要なもの: brew install bash coreutils gnu-sed grep rsync lftp
#
# 仕組みと設定の説明: https://github.com/karappo/github-deploy/blob/main/local/README.md
# 設定の書き方は GitHub Actions 版（.github/workflows/deploy.yml の env）と同じ。
# パスワードはここに書かない（lftp は実行時に聞かれる。rsync は SSH 鍵を使う）

# デプロイしてよいブランチ（空白区切り。deploy.yml の on.push.branches に当たる）
export DEP_BRANCHES="main"

export DEP_REMOTE_COMMAND=rsync              # rsync または lftp
export DEP_REMOTE_HOST=example.com           # rsync なら ~/.ssh/config の Host 名でもよい
export DEP_REMOTE_USER=username
# export DEP_REMOTE_PORT=2222                # rsync で 22 番以外のとき
# export DEP_REMOTE_FTPS=no                  # lftp で FTPS に対応していないサーバーのとき
export DEP_REMOTE_IGNORE_FILE=./.depignore   # 省略しないこと
# export DEP_REMOTE_INCLUDE_FILE=https://raw.githubusercontent.com/karappo/github-deploy/main/include-files/wordpress/.depinc.sh
# export DEP_REMOTE_VPN=MyVPN                # 接続してから送る VPN（メニューバーの VPN のメニューに出る名前）

export DEP_MAIN_HOST_DIR=/home/username/www  # rsync は絶対パス、lftp は FTP のログイン先からのパス
# export DEP_STAGING_HOST_DIR=/home/username/stg

# ---- ここから下は変えない ----
runner_url="${DEP_LOCAL_RUNNER_URL:-https://raw.githubusercontent.com/karappo/github-deploy/main/local/deploy.sh}"
runner="$(mktemp "${TMPDIR:-/tmp}/github-deploy-runner.XXXXXX")" || exit 1
trap 'rm -f "$runner"' EXIT
curl -fsSL "$runner_url" -o "$runner" || { echo "[DEPLOY] [ERROR] 取得できませんでした: $runner_url" >&2; exit 1; }
cd "$(dirname "$0")" && bash "$runner" "$@"
