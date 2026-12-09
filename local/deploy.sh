#!/bin/bash
#
# github-deploy を手元（mac）から実行する
#
# IP 制限などで GitHub Actions から接続できないサーバー向け。
# 設定（DEP_* 変数）・.depignore・include ファイルは GitHub Actions 版と共通。
# 説明: https://github.com/karappo/github-deploy/blob/main/local/README.md
#
# サイトの deploy.sh（local/project-deploy.sh をもとに作る）が取得して実行する。
#   ./deploy.sh <ブランチ> [--dry-run] [--full] [--yes]

# ------------------------------------------------------------------
# bash 4 以上で実行し直す
#
# include ファイルは bash 4 と GNU 版のコマンドを前提に書かれている（GitHub Actions 用のため）。
# macOS 標準の bash は 3.2 なので、Homebrew の bash があればそちらで動かし直す。
# ここより上に bash 4 の書き方を置かないこと（3.2 で読まれるため）。
if [ "${BASH_VERSINFO[0]:-0}" -lt 4 ]; then
  for b in /opt/homebrew/bin/bash /usr/local/bin/bash; do
    if [ -x "$b" ]; then exec "$b" "$0" "$@"; fi
  done
  echo "[DEPLOY] [ERROR] bash 4 以上が必要です。次のコマンドで入れてください" >&2
  echo "[DEPLOY]         brew install bash coreutils gnu-sed grep rsync lftp" >&2
  echo "[DEPLOY]         （この mac で最初の1回だけ。PATH などの設定は変えなくてよい）" >&2
  echo "[DEPLOY]         説明: https://github.com/karappo/github-deploy/blob/main/local/README.md" >&2
  exit 1
fi

log_label="[DEPLOY] "
log(){ echo "$log_label$1"; }
# die "見出し" ["補足の行" ...]
die(){
  log "[ERROR] $1"
  shift
  local l
  for l in "$@"; do log "        $l"; done
  exit 1
}

usage(){
  cat <<'EOF'
使い方: ./deploy.sh <ブランチ> [オプション]

  <ブランチ>   origin のこのブランチの内容を、DEP_<ブランチ>_* の送り先へ送る
  --dry-run    送る・消すファイルを表示するだけ。サーバーには何も書き込まない
  --full       （lftp のみ）前回との差分ではなく、すべてのファイルを上げる。サーバーのファイルは消さない
  --yes        確認せずに反映する（古い書き出しフォルダの削除も聞かずに残す）
  --keep       （--dry-run と使う）書き出した中身を「(dry-run)」フォルダに残す

例: ./deploy.sh main --dry-run → ./deploy.sh main
説明: https://github.com/karappo/github-deploy/blob/main/local/README.md
EOF
}

# ------------------------------------------------------------------
# 引数

branch=""
dry_run=0
full=0
assume_yes=0
keep_dry=0
for a in "$@"; do
  case "$a" in
    --dry-run) dry_run=1 ;;
    --full) full=1 ;;
    --yes|-y) assume_yes=1 ;;
    --keep) keep_dry=1 ;;
    -h|--help) usage; exit 0 ;;
    -*) usage; die "知らないオプションです: $a" ;;
    *)
      [ -z "$branch" ] || die "ブランチは1つだけ指定してください: $branch $a"
      branch="$a"
      ;;
  esac
done
if [ -z "$branch" ]; then
  usage
  exit 1
fi
# `npm run deploy main --dry-run` では、npm が --dry-run を自分の設定として受け取り、
# こちらには届かない（代わりに npm_config_dry_run=true が立つ）。一覧だけのつもりで
# 確認まで進まないよう、--dry-run が付いたものとして扱う
if [ "$dry_run" = 0 ] && [ "${npm_config_dry_run:-}" = true ]; then
  dry_run=1
  log "- npm が --dry-run を受け取ったので、--dry-run として扱います"
fi

# ------------------------------------------------------------------
# Homebrew の GNU 版のコマンドを先に使う

brew_prefix=""
for p in /opt/homebrew /usr/local /home/linuxbrew/.linuxbrew; do
  if [ -x "$p/bin/brew" ]; then brew_prefix="$p"; break; fi
done
if [ -n "$brew_prefix" ]; then
  # rsync・lftp は Homebrew のものを使う（macOS の /usr/bin/rsync は互換品の openrsync）
  PATH="$brew_prefix/bin:$PATH"
  for f in coreutils gnu-sed grep; do
    if [ -d "$brew_prefix/opt/$f/libexec/gnubin" ]; then
      PATH="$brew_prefix/opt/$f/libexec/gnubin:$PATH"
    fi
  done
  export PATH
fi

# ------------------------------------------------------------------
# 設定（GitHub Actions 版の deploy.sh と同じ読み方）
#
# DEP_<ブランチ>_XXX があればそれを、なければ DEP_REMOTE_XXX を使う。
# 手元版だけの設定:
#   DEP_BRANCHES       デプロイしてよいブランチ（空白区切り）。deploy.yml の on.push.branches に当たる
#   DEP_[BRANCH]_VPN   接続してから送る VPN の名前（メニューバーの VPN のメニューに出る名前）
#   DEP_[BRANCH]_TAG_PREFIX  記録のタグの頭。既定は main / master が ship、それ以外は deploy-<ブランチ>

branch_uc="${branch^^}"
[[ "$branch_uc" =~ ^[A-Z0-9_]+$ ]] || die "このブランチ名は使えません（英数字と _ だけ）: $branch"

case " ${DEP_BRANCHES:-} " in
  *" $branch "*) ;;
  *) die "ブランチ $branch はデプロイ先に入っていません" "deploy.sh の DEP_BRANCHES: ${DEP_BRANCHES:-（未設定）}" ;;
esac

for param in COMMAND FTPS PORT HOST USER PASSWORD HOST_DIR INCLUDE_FILE IGNORE_FILE VPN TAG_PREFIX; do
  b="DEP_${branch_uc}_$param"
  r="DEP_REMOTE_$param"
  if [ -n "${!b:-}" ]; then
    printf -v "DEP_$param" '%s' "${!b}"
  elif [ -n "${!r:-}" ]; then
    printf -v "DEP_$param" '%s' "${!r}"
  fi
done

missing=()
for param in COMMAND HOST USER HOST_DIR; do
  v="DEP_$param"
  [ -n "${!v:-}" ] || missing+=("DEP_${branch_uc}_$param または DEP_REMOTE_$param")
done
[ ${#missing[@]} -eq 0 ] || die "必要な設定がありません" "${missing[@]}"

case "$DEP_COMMAND" in
  rsync|lftp) ;;
  *) die "DEP_COMMAND は rsync か lftp にしてください: $DEP_COMMAND" ;;
esac
if [ "$DEP_COMMAND" = rsync ] && [ "${DEP_HOST_DIR:0:1}" != "/" ]; then
  die "rsync では DEP_HOST_DIR を絶対パスにしてください: $DEP_HOST_DIR"
fi
DEP_FTPS="${DEP_FTPS:-yes}"
DEP_PORT="${DEP_PORT:-}"
DEP_PASSWORD="${DEP_PASSWORD:-}"
DEP_VPN="${DEP_VPN:-}"
if [ -z "${DEP_TAG_PREFIX:-}" ]; then
  case "$branch" in
    main|master) DEP_TAG_PREFIX=ship ;;
    *) DEP_TAG_PREFIX="deploy-$branch" ;;
  esac
fi

# include ファイルは GitHub Actions の変数名でブランチを読む
GITHUB_REF_NAME="$branch"
export GITHUB_REF_NAME DEP_COMMAND DEP_FTPS DEP_PORT DEP_HOST DEP_USER DEP_PASSWORD DEP_HOST_DIR

# ------------------------------------------------------------------
# 必要なコマンド

formulas=()
add_formula(){ case " ${formulas[*]} " in *" $1 "*) ;; *) formulas+=("$1") ;; esac; }
for c in sed grep stat touch; do
  if ! "$c" --version 2>/dev/null | head -1 | grep -q GNU; then
    case "$c" in
      sed) add_formula gnu-sed ;;
      grep) add_formula grep ;;
      *) add_formula coreutils ;;
    esac
  fi
done
rsync --version 2>/dev/null | head -1 | grep -qE '^rsync +version' || add_formula rsync
if [ "$DEP_COMMAND" = lftp ]; then command -v lftp >/dev/null || add_formula lftp; fi
if [ ${#formulas[@]} -gt 0 ]; then
  die "GNU 版などのコマンドが足りません。次のコマンドで入れてください" "brew install ${formulas[*]}" "（この mac で最初の1回だけ。PATH などの設定は変えなくてよい）" "説明: https://github.com/karappo/github-deploy/blob/main/local/README.md"
fi
for c in git curl tar; do
  command -v "$c" >/dev/null || die "$c がありません"
done

# ------------------------------------------------------------------
# 後片付け（成功・失敗・中断のいずれでも実行する）

work=""
ssh_ctl_dir=""
real_ssh="$(command -v ssh || true)"
vpn_started=0
teardown_armed=0
# 書き出しフォルダ（リポジトリの隣の「<フォルダ名>(…)」）
export_marker=".github-deploy-export"
export_base=""
export_state=""   # pre: 送る前 / syncing: 送っている途中 / sent: 送り終えた
src=""

cleanup(){
  local rc=$?
  trap - EXIT INT TERM

  # メンテ表示の解除など（include の on_teardown）。
  # on_teardown は失敗すると exit するので、ほかの後片付けが飛ばないようサブシェルで呼ぶ
  if [ "$teardown_armed" = 1 ] && type on_teardown >/dev/null 2>&1; then
    ( on_teardown ) || rc=1
  fi

  if [ -n "$ssh_ctl_dir" ]; then
    local sock
    for sock in "$ssh_ctl_dir"/*; do
      [ -S "$sock" ] && "$real_ssh" -o ControlPath="$sock" -O exit _ >/dev/null 2>&1
    done
    rm -rf "$ssh_ctl_dir"
  fi

  vpn_disconnect

  case "$export_state" in
    pre)
      # 何も送っていないので「deployed」は付けない
      if [ "$dry_run" = 1 ] && [ "$keep_dry" = 1 ]; then
        export_move "$export_base(dry-run)" && log "- 書き出した中身: $export_base(dry-run)"
      else
        export_rm "$src"
      fi
      ;;
    syncing)
      local failed
      failed="$export_base(deploy-failed-$(date +%Y%m%d-%H%M%S))"
      export_move "$failed" && log "- 送ろうとした中身を残しました: $failed"
      ;;
  esac

  if [ -n "$work" ]; then
    rm -rf "$work"
  fi
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

work="$(mktemp -d "${TMPDIR:-/tmp}/github-deploy.XXXXXX")" || die "作業用のフォルダを作れませんでした"

# 書き出しフォルダを消す・移す。手元版が作った印（$export_marker）があるフォルダにしか触らない
is_export_dir(){ [ -d "$1" ] && [ -f "$1/$export_marker" ] && [ "${1#"$export_base("}" != "$1" ]; }
export_rm(){ is_export_dir "$1" && rm -rf "$1"; }
export_move(){
  local to="$1"
  if [ -e "$to" ]; then
    is_export_dir "$to" || { log "- $to がすでにあるので、名前を変えずに残します: $src"; return 1; }
    rm -rf "$to"
  fi
  mv "$src" "$to" || return 1
  src="$to"
}

# ------------------------------------------------------------------
# VPN（DEP_VPN を指定したときだけ）

# メニューバーの VPN のメニューから「接続: <名前>」「接続解除: <名前>」を選ぶ。
# scutil からは操作できない VPN もあるため、メニューを操作する。
# 前提: システム設定 > VPN で「メニューバーに VPN の状況を表示」をオン、
#       システム設定 > プライバシーとセキュリティ > アクセシビリティ でターミナルを許可
# 引数: connect|disconnect。メニューの項目を選べたら "clicked" を出す
vpn_menu(){
  local verb_ja verb_en
  if [ "$1" = connect ]; then verb_ja="接続"; verb_en="Connect"; else verb_ja="接続解除"; verb_en="Disconnect"; fi
  osascript - "$verb_ja: $DEP_VPN" "$verb_en $DEP_VPN" 2>/dev/null <<'APPLESCRIPT'
on run argv
  tell application "System Events"
    tell application process "SystemUIServer"
      repeat with barItem in menu bar items of menu bar 1
        try
          click barItem
          delay 0.3
          repeat with label in argv
            if exists menu item (label as text) of menu 1 of barItem then
              click menu item (label as text) of menu 1 of barItem
              return "clicked"
            end if
          end repeat
          key code 53
        end try
      end repeat
    end tell
  end tell
  return "notfound"
end run
APPLESCRIPT
}

vpn_disconnect(){
  [ "$vpn_started" = 1 ] || return 0
  vpn_started=0
  if [ "$(vpn_menu disconnect)" = clicked ]; then
    log "- VPN -> 切断しました ($DEP_VPN)"
  else
    log "- VPN -> 切断できませんでした。メニューバーから切断してください ($DEP_VPN)"
  fi
}

# 送り先のホストとポート（ssh の別名なら実際のホスト名に直す。nc は ~/.ssh/config を読まないため）
server_host_port(){
  local host="$DEP_HOST" port
  if [ "$DEP_COMMAND" = rsync ]; then
    local resolved
    resolved="$("$real_ssh" -G ${DEP_PORT:+-p "$DEP_PORT"} "$DEP_USER@$DEP_HOST" 2>/dev/null)"
    host="$(awk '/^hostname /{print $2; exit}' <<<"$resolved")"
    port="$(awk '/^port /{print $2; exit}' <<<"$resolved")"
    echo "${host:-$DEP_HOST} ${port:-${DEP_PORT:-22}}"
  else
    host="${host#*://}"
    echo "${host%%/*} 21"
  fi
}

# サーバーのポートに届くまで待つ（引数: 回数。2 秒おき）
wait_server(){
  local hp host port i
  hp="$(server_host_port)"
  host="${hp% *}"
  port="${hp##* }"
  for (( i = 0; i < $1; i++ )); do
    nc -z -w 3 "$host" "$port" >/dev/null 2>&1 && { server_hp="$host:$port"; return 0; }
    [ $((i + 1)) -lt "$1" ] && sleep 2
  done
  server_hp="$host:$port"
  return 1
}

vpn_connect(){
  if [ -z "$DEP_VPN" ]; then
    # VPN を使わない設定でも、届かないことを先に知らせる。IP 制限のある場所から VPN なしで
    # 実行すると、ssh・lftp が長く待ったあとに分かりにくいエラーで止まるため。
    # 踏み台（ProxyJump など）を通す設定や、lftp の file://（試験用）では、nc で直接確かめられないので確かめない
    case "$DEP_HOST" in file://*) return 0 ;; esac
    if [ "$DEP_COMMAND" = rsync ] && "$real_ssh" -G ${DEP_PORT:+-p "$DEP_PORT"} "$DEP_USER@$DEP_HOST" 2>/dev/null | grep -qiE '^(proxyjump|proxycommand) '; then
      return 0
    fi
    wait_server 2 || die "サーバー ($server_hp) に届きません" \
      "IP 制限のあるサーバーなら、許可された場所から実行するか、VPN に接続してから実行してください。" \
      "（VPN に自動で接続する設定や、そのためのコマンドがあるサイトでは、それを使ってください）"
    return 0
  fi
  command -v osascript >/dev/null || die "VPN の接続は macOS でだけ使えます（DEP_VPN: $DEP_VPN）"

  # すでに届くなら（VPN に接続済みなど）そのまま使い、終わっても切断しない
  if wait_server 1; then
    log "- VPN -> サーバーに届いています。接続はそのままにします ($server_hp)"
    return 0
  fi

  log "- VPN -> 接続します ($DEP_VPN)"
  if [ "$(vpn_menu connect)" = clicked ]; then
    vpn_started=1
  else
    log "- VPN -> メニューバーに「接続: $DEP_VPN」が見つかりませんでした（接続済みかもしれません）"
  fi
  wait_server 15 || die "VPN 経由でサーバー ($server_hp) に届きません" \
    "メニューバーから「$DEP_VPN」に接続できるか確かめてください。自動で接続するには次の2つが要ります:" \
    "- システム設定 > VPN で「メニューバーに VPN の状況を表示」をオン" \
    "- システム設定 > プライバシーとセキュリティ > アクセシビリティ で、使っているターミナルを許可"
  log "- VPN -> サーバーに届きました ($server_hp)"
}

# ------------------------------------------------------------------
# 送る中身を作る（origin のブランチを書き出す）
#
# 手元の作業ツリーではなく、push 済みのコミットを送る（GitHub Actions と同じ中身にするため）。
# 未コミット・未追跡のファイルが紛れ込まない。サブモジュールも記録されたコミットで書き出す。

cd "$(git rev-parse --show-toplevel 2>/dev/null)" || die "git のリポジトリの中で実行してください"
repo_root="$PWD"

log "- git fetch origin $branch"
git fetch -q origin "refs/heads/$branch" || die "origin から $branch を取得できませんでした"
sha="$(git rev-parse --verify -q 'FETCH_HEAD^{commit}')" || die "origin/$branch のコミットが分かりません"
# 前回のデプロイのタグを他の人と共有するため、タグも取る（手元のタグと食い違っていても止めない）
git fetch -q origin "refs/tags/$DEP_TAG_PREFIX-*:refs/tags/$DEP_TAG_PREFIX-*" 2>/dev/null || log "- タグを取得できませんでした（続けます）"

# サブモジュールのコミットが手元になければ取ってくる
ensure_commit(){
  local repo="$1" commit="$2"
  git -C "$repo" cat-file -e "$commit^{commit}" 2>/dev/null && return 0
  git -C "$repo" fetch -q origin 2>/dev/null
  git -C "$repo" cat-file -e "$commit^{commit}" 2>/dev/null && return 0
  git -C "$repo" fetch -q origin "$commit" 2>/dev/null
  git -C "$repo" cat-file -e "$commit^{commit}" 2>/dev/null
}

# export_tree <リポジトリ> <コミット> <書き出し先>
export_tree(){
  local repo="$1" commit="$2" dest="$3"

  # export-ignore / export-subst があると、git archive の中身がチェックアウトと変わってしまう
  local attr
  while IFS= read -r -d '' attr; do
    if git -C "$repo" show "$commit:$attr" 2>/dev/null | grep -qE 'export-(ignore|subst)'; then
      die "$repo の $attr に export-ignore / export-subst があり、正しく書き出せません"
    fi
  done < <(git -C "$repo" ls-tree -r -z --name-only "$commit" | grep -zE '(^|/)\.gitattributes$')

  mkdir -p "$dest"
  git -C "$repo" archive --format=tar "$commit" | tar -x -C "$dest" || die "$repo を書き出せませんでした"

  local line meta path sub_sha
  while IFS= read -r -d '' line; do
    meta="${line%%$'\t'*}"
    path="${line#*$'\t'}"
    sub_sha="${meta##* }"
    [ -e "$repo/$path/.git" ] || die "サブモジュール $path が手元にありません" "git submodule update --init --recursive を実行してから、やり直してください"
    ensure_commit "$repo/$path" "$sub_sha" || die "サブモジュール $path のコミット $sub_sha を取得できませんでした"
    # 手元にしかないコミットを送らない（サブモジュールの push 忘れ）
    git -C "$repo/$path" fetch -q origin || die "サブモジュール $path の origin に接続できませんでした"
    if [ -z "$(git -C "$repo/$path" for-each-ref --count=1 --contains "$sub_sha" refs/remotes/origin refs/tags)" ]; then
      die "サブモジュール $path のコミット ${sub_sha:0:7} が、サブモジュールの origin にありません（push し忘れ？）" \
          "サブモジュールの方を push してから、やり直してください:" \
          "  git -C $path push origin HEAD:<ブランチ>" \
          "このまま送ると、ほかの人の手元や GitHub Actions では同じものを取り出せなくなります"
    fi
    export_tree "$repo/$path" "$sub_sha" "$dest/$path"
  done < <(git -C "$repo" ls-tree -r -z "$commit" | grep -z '^160000 ')
}

# 書き出し先はリポジトリの隣（例: ~/Sites/example.com(deploying)）。送り終えたら「(deployed-…)」に名前を変えて残す
export_base="$(dirname "$repo_root")/$(basename "$repo_root")"
src="$export_base(deploying)"
if [ -e "$src" ]; then
  is_export_dir "$src" || die "$src がすでにあります（手元版が作ったものではないので消しません）" "中身を確かめて、要らなければ消してからやり直してください"
  rm -rf "$src"   # 前回、途中で止まったときの残り
fi
if ! mkdir "$src" || ! touch "$src/$export_marker"; then die "$src を作れませんでした"; fi
export_state=pre

log "- 送る中身を書き出します -> $src"
export_tree "$repo_root" "$sha" "$src"

# 手元に push していないコミットがあれば知らせる（送るのは origin の内容）
if git rev-parse -q --verify "refs/heads/$branch" >/dev/null; then
  ahead="$(git rev-list --count "$sha..refs/heads/$branch" 2>/dev/null || echo 0)"
  if [ "$ahead" -gt 0 ]; then
    log "- [注意] 手元の $branch に push していないコミットが $ahead 件あります。それらは送りません"
  fi
fi

# ------------------------------------------------------------------
# .depignore と include ファイル

if [ -z "${DEP_IGNORE_FILE:-}" ]; then
  ignore_abs="$work/depignore"
  log "- ignore file -> 指定がないので github-deploy の標準のものを使います"
  curl -fsSL https://raw.githubusercontent.com/karappo/github-deploy/refs/heads/main/.depignore -o "$ignore_abs" \
    || die "標準の .depignore を取得できませんでした"
elif [[ "$DEP_IGNORE_FILE" =~ ^https?:// ]]; then
  ignore_abs="$work/depignore"
  curl -fsSL "$DEP_IGNORE_FILE" -o "$ignore_abs" || die "ignore file を取得できませんでした: $DEP_IGNORE_FILE"
else
  ignore_abs="$src/${DEP_IGNORE_FILE#./}"
  [ -f "$ignore_abs" ] || die "ignore file がコミットされていません: $DEP_IGNORE_FILE"
fi
log "- ignore file -> $DEP_IGNORE_FILE"

if [ -n "${DEP_INCLUDE_FILE:-}" ]; then
  if [[ "$DEP_INCLUDE_FILE" =~ ^https?:// ]]; then
    # 送る中身（$src）には置かない。.depignore の書き方によっては送られてしまうため
    include_abs="$work/depinc.sh"
    curl -fsSL "$DEP_INCLUDE_FILE" -o "$include_abs" || die "include file を取得できませんでした: $DEP_INCLUDE_FILE"
  else
    include_abs="$src/${DEP_INCLUDE_FILE#./}"
    [ -f "$include_abs" ] || die "include file がコミットされていません: $DEP_INCLUDE_FILE"
  fi
  log "- include file -> $DEP_INCLUDE_FILE"
fi

# ------------------------------------------------------------------
# 前回のデプロイ

prev_tag="$(git tag -l "$DEP_TAG_PREFIX-[0-9]*" --sort=-v:refname --sort=-creatordate | head -1)"
prev_sha=""
if [ -n "$prev_tag" ]; then
  prev_sha="$(git rev-parse "$prev_tag^{commit}")"
fi

echo
log "送り先:   $branch -> $DEP_COMMAND $DEP_USER@$DEP_HOST:$DEP_HOST_DIR"
log "今回:     $(git log -1 --format='%h %s' "$sha")"
if [ -n "$prev_tag" ]; then
  log "前回:     $prev_tag ($(git log -1 --format='%h %s' "$prev_sha"))"
  if [ "$prev_sha" = "$sha" ]; then
    log "          （前回と同じコミットです）"
  else
    git log --format='%h %s' "$prev_sha..$sha" 2>/dev/null | head -20 | while IFS= read -r l; do log "            $l"; done
  fi
else
  log "前回:     記録なし（$DEP_TAG_PREFIX-YYYYMMDD のタグがありません）"
fi
echo

# 前回送ったコミットが今回のコミットに含まれていなければ止める。
# 前回の人が push し忘れた・origin を巻き戻した、などで古い内容に戻してしまうのを防ぐ
if [ -n "$prev_sha" ] && ! git merge-base --is-ancestor "$prev_sha" "$sha"; then
  die "前回デプロイしたコミット（$prev_tag）が、今回送る origin/$branch に含まれていません" \
      "このまま送ると、前回のデプロイより古い内容に戻ってしまいます。" \
      "前回デプロイした人が $branch を push し忘れていないか確かめ、push してからやり直してください。" \
      "（git log --oneline origin/$branch..$prev_tag で、含まれていないコミットが分かります）"
fi

# ------------------------------------------------------------------
# 接続の準備

ask_password(){
  [ "$DEP_COMMAND" = lftp ] || return 0
  [ -n "$DEP_PASSWORD" ] && return 0
  read -r -s -p "${log_label}FTP のパスワード（$DEP_USER@$DEP_HOST）: " DEP_PASSWORD </dev/tty
  echo
  [ -n "$DEP_PASSWORD" ] || die "パスワードが空です"
  export DEP_PASSWORD
}

if [ "$DEP_COMMAND" = rsync ]; then
  # ssh の接続を1本にまとめる（パスワードを聞かれるのも1回で済み、連続接続を弾くホストでも通りやすい）。
  # rsync も include も PATH の ssh を呼ぶので、ここで差し込む。
  # ControlPath は長さの上限（104 文字）があるので短い場所に置く。
  # 接続先ごとに分ける（%C）。分けないと、最後のタグの push（GitHub への ssh）が
  # サーバーへの接続に乗ってしまい、失敗する
  [ -n "$real_ssh" ] || die "ssh がありません"
  ssh_ctl_dir="$(mktemp -d /tmp/gdssh.XXXXXX 2>/dev/null || mktemp -d "$work/ssh.XXXXXX")"
  mkdir -p "$work/bin"
  cat > "$work/bin/ssh" <<EOF
#!/bin/sh
exec "$real_ssh" -o ControlMaster=auto -o ControlPath="$ssh_ctl_dir/%C" -o ControlPersist=300 "\$@"
EOF
  chmod +x "$work/bin/ssh"
  PATH="$work/bin:$PATH"
fi

vpn_connect

cd "$src" || die "$src に移動できません"

if [ -n "${include_abs:-}" ]; then
  # shellcheck source=/dev/null
  source "$include_abs"
fi

run_before_sync(){
  type before_sync >/dev/null 2>&1 || return 0
  ask_password
  echo -n "$log_label- before_sync -> Processing..."
  before_sync
  echo " -> Done."
}

# ------------------------------------------------------------------
# 送る・消すファイルを調べる

# .depignore で除外されないファイルの一覧（$1 のフォルダの中。NUL 区切り）。
# .depignore の読み方を rsync と揃えるため、rsync 自身に判定させる
list_included(){
  rsync -an -8 "--exclude=/$export_marker" --exclude-from="$ignore_abs" --out-format='%n' "$1/" "$work/nowhere/" \
    | grep -v -e '/$' -e '^created directory ' \
    | tr '\n' '\0'
}

uploads=()
deletes=()
rmdirs=()

# 前処理を先に済ませる（マーカーの除去などで中身が変わるため）。
# この時点ではサーバーに書き込まないよう、メンテ表示は止めておく
saved_skip="${DEP_MAINTENANCE_SKIP-__unset__}"
export DEP_MAINTENANCE_SKIP=1
run_before_sync
if [ "$saved_skip" = __unset__ ]; then unset DEP_MAINTENANCE_SKIP; else export DEP_MAINTENANCE_SKIP="$saved_skip"; fi

rsync_args=(-rlpzh -8 --checksum --delete -e ssh "--exclude=/$export_marker" "--exclude-from=$ignore_abs")
[ -n "$DEP_PORT" ] && rsync_args=(-rlpzh -8 --checksum --delete -e "ssh -p $DEP_PORT" "--exclude=/$export_marker" "--exclude-from=$ignore_abs")
rsync_target="$DEP_USER@$DEP_HOST:$DEP_HOST_DIR"

if [ "$DEP_COMMAND" = rsync ]; then
  [ "$full" = 1 ] && log "- --full は lftp 用です。rsync では使いません"
  log "- サーバーとの差分を調べます"
  listing="$(rsync "${rsync_args[@]}" --dry-run --itemize-changes --out-format='%i %n%L' . "$rsync_target")" \
    || die "サーバーとの差分を調べられませんでした"
  while IFS= read -r l; do
    case "$l" in
      '<f'*|'<L'*|'cL'*) uploads+=("${l#* }") ;;
      '*deleting '*) deletes+=("$(sed -E 's/^\*deleting +//' <<<"$l")") ;;
    esac
  done <<<"$listing"

else
  declare -A keep=()
  while IFS= read -r -d '' f; do keep["$f"]=1; done < <(list_included "$src")

  if [ "$full" = 1 ]; then
    log "- --full: すべてのファイルを上げます（サーバーのファイルは消しません）"
    if [ ${#keep[@]} -gt 0 ]; then
      while IFS= read -r -d '' f; do uploads+=("$f"); done < <(printf '%s\0' "${!keep[@]}" | sort -z)
    fi
  else
    [ -n "$prev_tag" ] || die "前回のデプロイの記録（$DEP_TAG_PREFIX-YYYYMMDD のタグ）がありません" \
      "lftp では前回との差分だけを送るため、起点が要ります。" \
      "サーバーの今の中身と同じコミットが分かれば、そこにタグを付けてから実行してください:" \
      "  git tag -a $DEP_TAG_PREFIX-$(date +%Y%m%d) <コミット> -m 'デプロイの起点' && git push origin $DEP_TAG_PREFIX-$(date +%Y%m%d)" \
      "分からなければ --full ですべてのファイルを上げられます（サーバーのファイルは消しません）。"

    # list_tree <リポジトリ> <コミット> <頭に付けるパス> <U|D>: コミットの全ファイルを足す（サブモジュールの追加・削除用）
    list_tree(){
      local repo="$1" commit="$2" prefix="$3" kind="$4" line meta path
      while IFS= read -r -d '' line; do
        meta="${line%%$'\t'*}"
        path="${line#*$'\t'}"
        if [[ "$meta" == 160000* ]]; then
          if [ -e "$repo/$path/.git" ] && ensure_commit "$repo/$path" "${meta##* }"; then
            list_tree "$repo/$path" "${meta##* }" "$prefix$path/" "$kind"
          else
            log "- [注意] サブモジュール $prefix$path の中身が分からないため、差分に入れていません"
          fi
        elif [ "$kind" = U ]; then
          raw_up+=("$prefix$path")
        else
          raw_del+=("$prefix$path")
        fi
      done < <(git -C "$repo" ls-tree -r -z "$commit")
    }

    # diff_tree <リポジトリ> <前回> <今回> <頭に付けるパス>: 変わったファイルを足す。サブモジュールの中までたどる
    diff_tree(){
      local repo="$1" old="$2" new="$3" prefix="$4" meta path omode nmode osha nsha st
      while IFS= read -r -d '' meta && IFS= read -r -d '' path; do
        read -r omode nmode osha nsha st <<<"${meta#:}"
        if [ "$omode" = 160000 ] && [ "$nmode" = 160000 ]; then
          if ensure_commit "$repo/$path" "$osha" && ensure_commit "$repo/$path" "$nsha"; then
            diff_tree "$repo/$path" "$osha" "$nsha" "$prefix$path/"
          else
            die "サブモジュール $prefix$path のコミットを取得できませんでした" "--full で全ファイルを上げることもできます"
          fi
        elif [ "$nmode" = 160000 ]; then
          [ "$omode" = 000000 ] || raw_del+=("$prefix$path")
          ensure_commit "$repo/$path" "$nsha" || die "サブモジュール $prefix$path のコミットを取得できませんでした"
          list_tree "$repo/$path" "$nsha" "$prefix$path/" U
        elif [ "$omode" = 160000 ]; then
          if [ -e "$repo/$path/.git" ] && ensure_commit "$repo/$path" "$osha"; then
            list_tree "$repo/$path" "$osha" "$prefix$path/" D
          else
            log "- [注意] 消えたサブモジュール $prefix$path の中身が分からないため、サーバーからは消していません"
          fi
          [ "$nmode" = 000000 ] || raw_up+=("$prefix$path")
        elif [ "$st" = D ]; then
          raw_del+=("$prefix$path")
        else
          raw_up+=("$prefix$path")
        fi
      done < <(git -C "$repo" diff --raw -z --no-renames --no-abbrev "$old" "$new")
    }

    raw_up=()
    raw_del=()
    diff_tree "$repo_root" "$prev_sha" "$sha" ""

    for f in "${raw_up[@]}"; do
      [ -n "${keep[$f]:-}" ] && uploads+=("$f")
    done

    # 消すファイルも .depignore に従う（除外したものはサーバーでも触らない）。
    # 判定は rsync にさせたいので、同じパスの空のファイルを作って調べる
    if [ ${#raw_del[@]} -gt 0 ]; then
      skel="$work/deleted"
      for f in "${raw_del[@]}"; do
        mkdir -p "$skel/$(dirname "$f")" && : > "$skel/$f"
      done
      while IFS= read -r -d '' f; do deletes+=("$f"); done < <(list_included "$skel" | sort -z)

      # 空になったフォルダも消す（今回の中身にないフォルダだけ。中にサーバーのファイルがあれば rmdir が失敗して残る）
      declare -A seen=()
      for f in "${deletes[@]}"; do
        d="$(dirname "$f")"
        while [ "$d" != . ] && [ ! -d "$src/$d" ] && [ -z "${seen[$d]:-}" ]; do
          seen["$d"]=1
          d="$(dirname "$d")"
        done
      done
      while IFS= read -r d; do [ -n "$d" ] && rmdirs+=("$d"); done < <(printf '%s\n' "${!seen[@]}" | awk -F/ '{print NF"\t"$0}' | sort -rn | cut -f2-)
    fi
  fi

  # .htaccess は最後に上げる（ページより先に書き換わらないように）
  sorted=()
  for f in "${uploads[@]}"; do [ "$(basename "$f")" != .htaccess ] && sorted+=("$f"); done
  for f in "${uploads[@]}"; do [ "$(basename "$f")" = .htaccess ] && sorted+=("$f"); done
  uploads=("${sorted[@]}")
fi

log "上げる: ${#uploads[@]} 件"
for f in "${uploads[@]}"; do log "  + $f"; done
log "消す:   ${#deletes[@]} 件"
for f in "${deletes[@]}"; do log "  - $f"; done
for d in "${rmdirs[@]}"; do log "  - $d/（空なら）"; done
echo

if [ ${#uploads[@]} -eq 0 ] && [ ${#deletes[@]} -eq 0 ]; then
  log "サーバーに反映する変更はありません"
  exit 0
fi

if [ "$dry_run" = 1 ]; then
  log "（--dry-run なので、ここで終わります）"
  exit 0
fi

if [ "$assume_yes" != 1 ]; then
  read -r -p "${log_label}サーバーに反映しますか？ [y/N] " answer </dev/tty
  case "$answer" in
    y|Y) ;;
    *) log "やめました"; exit 1 ;;
  esac
fi

# ------------------------------------------------------------------
# 反映する

# ここから先はメンテ表示を出すことがあるので、終わるときに必ず on_teardown を呼ぶ
teardown_armed=1
run_before_sync

# 記録のタグの名前（書き出しフォルダの名前にも使う）
tag="$DEP_TAG_PREFIX-$(date +%Y%m%d)"
if git -C "$repo_root" rev-parse -q --verify "refs/tags/$tag" >/dev/null; then
  n=2
  while git -C "$repo_root" rev-parse -q --verify "refs/tags/$tag-$n" >/dev/null; do n=$((n + 1)); done
  tag="$tag-$n"
fi
deployed_name="${tag#ship-}"
deployed_name="${deployed_name#deploy-}"
deployed_dir="$export_base(deployed-$deployed_name)"

export_state=syncing
log "- sync -> Start with $DEP_COMMAND. This could take a while..."

if [ "$DEP_COMMAND" = rsync ]; then
  rsync "${rsync_args[@]}" --stats . "$rsync_target" || die "sync -> 失敗しました"

else
  # lftp に渡すパスを "..." で囲む（日本語や空白を含むため）
  q(){ printf '"%s"' "$(printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g')"; }

  script="$work/sync.lftp"
  {
    if [ "$DEP_FTPS" = no ]; then
      echo "set ftp:ssl-allow off"
    else
      echo "set ftp:ssl-auth TLS; set ftp:ssl-force true; set ftp:ssl-allow yes; set ftp:ssl-protect-list yes; set ftp:ssl-protect-data yes; set ftp:ssl-protect-fxp yes"
    fi
    echo "set cmd:fail-exit yes"
    echo "open --env-password -u $(q "$DEP_USER") $(q "$DEP_HOST")"
    echo "cd $(q "$DEP_HOST_DIR")"
    echo "lcd $(q "$src")"
    # フォルダを作る（すでにあれば失敗するので、ここだけ失敗を無視する）
    echo "set cmd:fail-exit no"
    for f in "${uploads[@]}"; do
      d="$(dirname "$f")"
      [ "$d" != . ] && echo "mkdir -p -f $(q "$d")"
    done | sort -u
    echo "set cmd:fail-exit yes"
    for f in "${uploads[@]}"; do echo "put $(q "$f") -o $(q "$f")"; done
    # 消す（もともとサーバーに無いファイルもあるので、失敗しても止めない）
    echo "set cmd:fail-exit no"
    for f in "${deletes[@]}"; do echo "rm $(q "$f")"; done
    for d in "${rmdirs[@]}"; do echo "rmdir $(q "$d")"; done
    echo "bye"
  } > "$script"

  ask_password
  LFTP_PASSWORD="$DEP_PASSWORD" lftp -f "$script" || die "sync -> 失敗しました（途中まで反映されている可能性があります）"
fi
log "- sync -> done."

# 送った中身を「(deployed-…)」として残す
# 名前を変えられなかったときも、送ったものなので消さずに残す
export_state=sent
export_move "$deployed_dir" && { cd "$src" || die "$src に移動できません"; }

if type after_sync >/dev/null 2>&1; then
  # after_sync が出すログ（パーミッション設定など）を次の行から始められるよう、ここで改行する（GitHub Actions 版と同じ）
  log "- after_sync -> Processing..."
  after_sync
  log " -> Done."
fi

# メンテ表示をすぐに解除する（タグの push を待たせない）。失敗したらジョブを失敗にする
teardown_failed=0
if type on_teardown >/dev/null 2>&1; then
  ( on_teardown ) || teardown_failed=1
fi
teardown_armed=0

# ------------------------------------------------------------------
# 記録のタグ（次回の lftp の差分の起点にもなる）

echo
if git -C "$repo_root" tag -a "$tag" -m "$branch を $DEP_HOST にデプロイ" "$sha"; then
  if git -C "$repo_root" push -q origin "refs/tags/$tag"; then
    log "完了しました。タグ $tag を付けて push しました"
  else
    log "完了しました。タグ $tag を付けましたが、push できませんでした。次のコマンドで push してください"
    log "  git push origin $tag"
  fi
else
  log "完了しました。ただしタグ $tag を付けられませんでした（次回の lftp の差分の起点になるので、付けておいてください）"
  log "  git tag -a $tag -m 'デプロイ' $sha && git push origin $tag"
fi
log "送った中身: $src"

# 前回までの書き出しフォルダを片付けるか聞く（今回の分は残す）
old_dirs=()
for d in "$export_base(deployed-"*")" "$export_base(deploy-failed-"*")"; do
  [ "$d" != "$src" ] && is_export_dir "$d" && old_dirs+=("$d")
done
if [ ${#old_dirs[@]} -gt 0 ]; then
  echo
  log "前回までの書き出しフォルダが ${#old_dirs[@]} 件あります"
  for d in "${old_dirs[@]}"; do log "  $(basename "$d")"; done
  if [ "$assume_yes" = 1 ]; then
    log "（--yes なので残します）"
  else
    read -r -p "${log_label}これらを消してよいですか？ [y/N] " answer </dev/tty || answer=""
    case "$answer" in
      y|Y) for d in "${old_dirs[@]}"; do export_rm "$d"; done; log "消しました" ;;
      *) log "残しました" ;;
    esac
  fi
fi

[ "$teardown_failed" = 0 ] || exit 1
