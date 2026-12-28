#!/bin/bash

# ----------------
# methods


log_label="[DEPLOY] "
log()
{
  echo "$log_label$1"
}

# $1 の URL を $2 に保存する
#
# raw.githubusercontent.com は、混雑していると一時的に 503 などを返す（実際に起きた）。
# 一時的なエラー（408・429・500・502・503・504、接続の拒否、時間切れ）なら 5 秒おきに 6 回までやり直す。
# -f は、エラーのときに返ってきた本文を保存させないため。
# curl 8.14.1 は --retry を付けると 404 でも終了コード 0 を返すので、保存できたことも確かめる
download()
{
  rm -f "$2"
  curl -fsSL --retry 6 --retry-delay 5 --retry-connrefused -o "$2" "$1" && [ -s "$2" ]
}

# rsync を実行し、サーバーの一時的な不調とみられる失敗なら間隔を空けてやり直す
#
# あるはずのデプロイ先が、接続によって一時的に見えなくなるホストがある（Heteml で実際に起きた。
# 'mkdir "…" failed: No such file or directory' で終了コード 11）。何度実行しても結果は同じなので、やり直してよい。
#   11  ファイルの入出力のエラー（デプロイ先が見えない、など）
#   12  通信の途中で切れた
#   97  目印がなく、別の場所につながったとみられる（下の「デプロイ先の確認」）
#   255 ssh で接続できない
#   DEP_SYNC_RETRIES=6  試行回数（5 秒間隔）
rsync_with_retry()
{
  local attempts="${DEP_SYNC_RETRIES:-6}" i=1 rc
  while :; do
    "$@"
    rc=$?
    case "$rc" in
      11|12|97|255) ;;
      *) return "$rc" ;;
    esac
    log "- sync -> 失敗 ($i/$attempts、rsync の終了コード $rc)"
    [ "$i" -lt "$attempts" ] || return "$rc"
    i=$((i + 1))
    sleep 5
  done
}

# ----------------
# デプロイ先の確認（rsync のみ）
#
# 同じホストの同じパスなのに、接続によって別のディレクトリにつながるホストがある（Heteml で約30回に1回。
# https://github.com/karappo/github-deploy/issues/13）。そこに書き込むと、公開されていないのにデプロイは成功してしまう。
# そこで、その回だけの名前の目印をデプロイ先に置き、以後の処理（rsync と include の _dep_ssh）は、
# 同じ接続の中で目印を確かめてから行う。目印が無ければ終了コード 97 で止まり、つなぎ直す。
#
# 目印そのものを別の場所に置いてしまわないよう、置いた後にも確かめる。
#   DEP_[BRANCH]_URL があるとき  公開側から目印を読めるか（確実）
#   ないとき                     別の接続2回でも目印が見えるか
#
#   DEP_[BRANCH]_URL=https://example.com  デプロイ先ディレクトリに対応する公開 URL
#   DEP_[BRANCH]_URL_AUTH=user:pass       その URL の Basic 認証
#   DEP_TARGET_RETRIES=6                  目印を置く試行回数（5 秒間隔）
#   DEP_TARGET_CHECK=false                この確認をしない

# include の _dep_ssh が、送るコマンドの先頭に付ける。目印を置けるまでは空
DEP_TARGET_GUARD=""
target_marker=""
target_markers=""

# DEP_[BRANCH]_$1、無ければ DEP_REMOTE_$1 の値を出す（記号を含む値もそのまま扱う）
target_param()
{
  local name="DEP_${GITHUB_REF_NAME^^}_$1" remote="DEP_REMOTE_$1" val=""
  [[ "$name" =~ ^[A-Z0-9_]+$ ]] && val="${!name:-}"
  printf '%s' "${val:-${!remote:-}}"
}

target_ssh()
{
  local cmd=(ssh)
  [ "${DEP_PASSWORD:+x}" = "x" ] && cmd=(sshpass -p "$DEP_PASSWORD" ssh)
  [ "${DEP_PORT:+x}" = "x" ] && cmd+=(-p "$DEP_PORT")
  printf '%s\n' "$1" | "${cmd[@]}" "$DEP_USER@$DEP_HOST" 'sh -s'
}

# 置いた目印が、公開されている場所にあるかを確かめる（0 = 確かめられた / 1 = 違う場所 / 2 = 確かめられない）
target_verify()
{
  local url auth i res code
  url="$(target_param URL)"

  if [ -z "$url" ]; then
    for i in 1 2; do
      target_ssh "[ -f '$DEP_HOST_DIR/$target_marker' ]" || return 1
    done
    return 0
  fi

  auth="$(target_param URL_AUTH)"
  local opts=(-sL --max-time 15 -w '\n%{http_code}')
  [ -n "$auth" ] && opts+=(-u "$auth")
  for i in 1 2 3; do
    # ?$i は、1回目の 404 がキャッシュされていても読み直すため
    res="$(curl "${opts[@]}" "${url%/}/$target_marker?$i")"
    code="${res##*$'\n'}"
    [ "$code" = "200" ] && [ "${res%$'\n'*}" = "$target_marker" ] && return 0
    [ "$i" -lt 3 ] && sleep 2
  done
  log "- target -> 公開側で目印を読めません（HTTP $code）: ${url%/}/"
  case "$code" in
    200|404) return 1 ;;
    *) return 2 ;;
  esac
}

target_mark()
{
  [ "$DEP_COMMAND" = "rsync" ] || return 0
  if [ "${DEP_TARGET_CHECK:-true}" = "false" ]; then
    log "- target -> skipped (DEP_TARGET_CHECK=false)"
    return 0
  fi

  local attempts="${DEP_TARGET_RETRIES:-6}" i rc missing=0
  for (( i = 1; i <= attempts; i++ )); do
    # 名前は毎回変える。同じ名前だと、別の場所と本来の場所の両方に目印ができ、見分けられなくなる
    target_marker="dep-check-$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n').txt"
    target_markers="$target_markers $target_marker"

    # 前に消しそこねた1日以上前の目印は、ここで片付ける
    target_ssh "
      cd '$DEP_HOST_DIR' 2>/dev/null || exit 96
      find . -maxdepth 1 -type f -name 'dep-check-*.txt' -mtime +0 -exec rm -f {} \;
      printf '%s' '$target_marker' > '$target_marker' && chmod 644 '$target_marker' && [ -s '$target_marker' ]
    "
    rc=$?

    if [ $rc -eq 0 ]; then
      target_verify
      rc=$?
      if [ $rc -eq 0 ]; then
        DEP_TARGET_GUARD="[ -f '$DEP_HOST_DIR/$target_marker' ] || { echo '目印がありません（本来とは別の場所につながった可能性）'; exit 97; }"
        log "- target -> OK"
        return 0
      fi
      [ $rc -eq 2 ] && break
      log "- target -> 失敗 ($i/$attempts): 本来とは別の場所につながった可能性があります"
    elif [ $rc -eq 96 ]; then
      missing=$((missing + 1))
      log "- target -> 失敗 ($i/$attempts): デプロイ先が見えません"
    else
      log "- target -> 失敗 ($i/$attempts): 目印を置けません（終了コード $rc）"
    fi
    [ "$i" -lt "$attempts" ] && sleep 5
  done

  # 毎回見えないなら、まだ無い（初回のデプロイ）とみなす。rsync が作るので先に進む
  if [ "$missing" -eq "$attempts" ]; then
    log "- target -> skipped (デプロイ先がまだありません。初回のデプロイでなければ HOST_DIR を確認してください)"
    return 0
  fi

  log "- target -> [ERROR] デプロイ先を確かめられないため中断します。サイトにはまだ何も配信していません"
  log "  | まず再実行してください。続くときは DEP_[BRANCH]_URL（デプロイ先に対応する公開 URL）と DEP_[BRANCH]_URL_AUTH（Basic 認証）を確認してください"
  log "  | 確認せずに配信してよい場合のみ、DEP_TARGET_CHECK: false を指定してください"
  exit 1
}

# 目印を消す。残っても害はなく、次のデプロイ以降に片付くので、失敗しても何もしない
target_unmark()
{
  [ -n "$target_markers" ] || return 0
  target_ssh "cd '$DEP_HOST_DIR' 2>/dev/null && rm -f $target_markers" >/dev/null 2>&1
  return 0
}

do_sync()
{
  # ----------------
  # Before Sync

  if type before_sync 1>/dev/null 2>/dev/null; then
    # detect before_sync method
    echo -n "$log_label- before_sync -> Processing..."
    before_sync
    log " -> Done."
  fi

  # ----------------
  # Sync

  log "- sync -> Start with $DEP_COMMAND. This could take a while..."

  # download defaults if ignore file isn't exists
  if [ ${DEP_IGNORE_FILE:-isnil} = "isnil" -o ! -f "$DEP_IGNORE_FILE" ]; then
    log "| Downloading default ignore file..."
    if download https://raw.githubusercontent.com/karappo/github-deploy/refs/heads/main/.depignore .depignore; then
      log "| -> Done."
      DEP_IGNORE_FILE=$PWD/.depignore
    else
      log "| -> [ERROR]"
      exit 1
    fi
  fi

  log "- ignore file -> $DEP_IGNORE_FILE"

  if [ "$DEP_COMMAND" = "rsync" ]; then

    # ------
    # rsync

    opt_exclude=''
    if [ -f "$DEP_IGNORE_FILE" ]; then
      opt_exclude="--exclude-from=$DEP_IGNORE_FILE"
    fi

    # 目印を確かめてから、同じ接続のまま rsync を動かす。目印は --delete で消さない。
    # sh -c で包むのは、ログインシェルが csh のホストでも通るようにするため
    opt_target=()
    if [ -n "$DEP_TARGET_GUARD" ]; then
      opt_target=(
        --exclude='/dep-check-*.txt'
        --rsync-path="sh -c 'test -f \"$DEP_HOST_DIR/$target_marker\" || { echo \"no marker: connected to another directory\" >&2; exit 97; }; exec rsync \"\$@\"' rsync"
      )
    fi

    if [ "${DEP_PASSWORD:+isexists}" = "isexists" ]; then
      log '- rsync with password'
      if rsync_with_retry sshpass -p "$DEP_PASSWORD" rsync -aIzh --perms --owner --group --stats --delete -e ssh "${opt_target[@]}" "$opt_exclude" . "$DEP_USER@$DEP_HOST:$DEP_HOST_DIR"; then
        log "- sync -> done."
      else
        log "- sync -> [ERROR]"
        exit 1
      fi
    else
      log '- rsync without password'

      # MEMO
      # 下記の場合わけで差分は'-e "ssh -p $DEP_PORT"'の部分だけだが、事前に文字列にして変数に入れて実行時に展開するやり方（$opt_excludeのような）だと、うまく動かなかった。
      # 変数展開したときにクォート系がちゃんと処理されていない？とにかく、どうしようもないので、実行部分を２つに分けた。
      if [ "${DEP_PORT:+isexists}" = "isexists" ]; then
        # Specific port
        log "- rsync port: $DEP_PORT"
        if rsync_with_retry rsync -aIzh --perms --owner --group --stats --delete -e "ssh -p $DEP_PORT" "${opt_target[@]}" "$opt_exclude" . "$DEP_USER@$DEP_HOST:$DEP_HOST_DIR"; then
          log "- sync -> done."
        else
          log "- sync -> [ERROR]"
          exit 1
        fi
      else
        # Default port
        log '- rsync default port'
        if rsync_with_retry rsync -aIzh --perms --owner --group --stats --delete "${opt_target[@]}" "$opt_exclude" . "$DEP_USER@$DEP_HOST:$DEP_HOST_DIR"; then
          log "- sync -> done."
        else
          log "- sync -> [ERROR]"
          exit 1
        fi
      fi
    fi

  else

    # ------
    # lftp

    opt_exclude=""
    while read line; do
      # TODO: allow commentout in the middle of line

      if [ "${line:0:1}" = "/" ]; then
        # /xxx/yyy -> xxx/yyy
        opt_exclude="$opt_exclude -X ${line:1}"
      elif [ "${line:0:1}" != "#" -a "$line" != "" ]; then
        opt_exclude="$opt_exclude -X $line"
      fi
    done<$DEP_IGNORE_FILE

    opt_setting=""
    if [ "$DEP_FTPS" = "no" ]; then
      log "- sync -> via FTP"
      opt_setting="set ftp:ssl-allow off;"
    else
      # TODO: chanto FTPS ni natteruka kakunin
      log "- sync -> via FTPS"
      opt_setting="set ftp:ssl-auth TLS;set ftp:ssl-force true;set ftp:ssl-allow yes;set ftp:ssl-protect-list yes;set ftp:ssl-protect-data yes;set ftp:ssl-protect-fxp yes;"
    fi

    if lftp -u "$DEP_USER,$DEP_PASSWORD" -e "$opt_setting;pwd;mirror -evR --parallel=10 $opt_exclude ./ $DEP_HOST_DIR;exit" "$DEP_HOST"; then
      log "- sync -> done."
    else
      log "- sync -> [ERROR]"
      exit 1
    fi

  fi

  # ----------------
  # After Sync

  if type after_sync 1>/dev/null 2>/dev/null; then
    # detect after_sync method
    # after_sync が出すログ（パーミッション設定など）を次の行から始められるよう、ここで改行する
    log "- after_sync -> Processing..."
    after_sync
    log " -> Done."
  fi
}

# ----------------
# check parameters

ALL_PARAMS=(COMMAND FTPS PORT HOST USER PASSWORD HOST_DIR INCLUDE_FILE IGNORE_FILE)
NECESSARY_PARAMS=(COMMAND HOST USER HOST_DIR)

for param in ${NECESSARY_PARAMS[@]}; do
  branch_param="DEP_${GITHUB_REF_NAME^^}_$param"
  remote_param="DEP_REMOTE_$param"
  eval 'val=${'$branch_param'}'
  if [ ! $val ]; then
    eval 'val=${'$remote_param'}'
  fi
  if [ ! $val ]; then
    log "- ERROR -> Not defined necessary parameter: $branch_param or $remote_param"
    exit 1
  fi
done

# ----------------
# casting all parameters
# e.g. DEP_COMMAND=${DEP_MAIN_COMMAND}

for param in ${ALL_PARAMS[@]}; do
  branch_param="DEP_${GITHUB_REF_NAME^^}_$param"
  remote_param="DEP_REMOTE_$param"
  eval 'val=${'$branch_param'}'
  if [ $val ]; then
    eval "DEP_$param=$val"
  else
    eval 'val=${'$remote_param'}'
    if [ $val ]; then
      eval "DEP_$param=$val"
    fi
  fi
done


# ----------------
# default value

if [ "${DEP_FTPS:-isnil}" = "isnil" ]; then
  DEP_FTPS=yes
fi

# ----------------
# main

if [ "$DEP_COMMAND" = "rsync" -a "${DEP_HOST_DIR:0:1}" != "/" ]; then
  log "- ERROR -> DEP_HOST_DIR must be absolute path: $DEP_HOST_DIR"
  exit 1
fi

# include file

# from web
if [ "${DEP_INCLUDE_FILE:+isexists}" = "isexists" ]; then
  if [ "${DEP_INCLUDE_FILE:0:7}" = "http://" -o "${DEP_INCLUDE_FILE:0:8}" = "https://" ]; then
    log "| Downloading include file..."
    if download "$DEP_INCLUDE_FILE" .depinc.sh; then
      log "| -> Done."
      DEP_INCLUDE_FILE=$PWD/.depinc.sh
    else
      log "| -> [ERROR]"
      exit 1
    fi
  fi
fi

if [ "${DEP_INCLUDE_FILE:-isnil}" = "isnil" -o ! -f "$DEP_INCLUDE_FILE" ]; then
  log "- include file -> Detect failed..."
else
  log "- include file -> Detect : $DEP_INCLUDE_FILE"
  source "$DEP_INCLUDE_FILE"
fi

# teardown hook
# include で on_teardown が定義されていれば、スクリプト終了時（成功・失敗・中断の
# いずれでも）必ず実行する。同期失敗時は after_sync が呼ばれないため、メンテナンス
# 表示の解除などの後始末をここで保証する。
# on_teardown は失敗すると exit するので、その後の目印の片付けが飛ばないようサブシェルで呼ぶ
# （exit したときだけ失敗にする。戻り値は以前と同じく見ない）
finish()
{
  local rc=$?
  if type on_teardown >/dev/null 2>&1; then
    ( on_teardown; exit 0 ) || rc=1
  fi
  target_unmark
  exit "$rc"
}
trap finish EXIT

# ----------------
# ship tag
# 本番（main / master）へのデプロイが成功したら、デプロイしたコミットに ship-YYYYMMDD（日本時間）のタグを付けて push する。
# 同じ日の2回目以降は ship-YYYYMMDD-2、-3 …。同じコミットにその日のタグがもう付いていれば（ジョブの再実行など）付けない。
# タグを付けられなくても、デプロイはもう済んでいるので、警告を出すだけで失敗にはしない。
#   DEP_SHIP_TAG=false        付けない
#   DEP_SHIP_TAG_PREFIX=xxx-  頭の部分を変える（既定 ship-。クライアント納品の案件なら nouhin- など）
# GitHub Actions のトークンに書き込みの権限が要る（無ければ deploy.yml に permissions: contents: write を足す）

ship_tag()
{
  [ "${GITHUB_ACTIONS:-}" = "true" ] || return 0
  case "${GITHUB_REF_NAME:-}" in
    main|master) ;;
    *) return 0 ;;
  esac
  if [ "${DEP_SHIP_TAG:-true}" = "false" ]; then
    log "- ship tag -> skipped (DEP_SHIP_TAG=false)"
    return 0
  fi

  local base="${DEP_SHIP_TAG_PREFIX:-ship-}$(TZ=Asia/Tokyo date +%Y%m%d)"
  local sha="${GITHUB_SHA:-$(git rev-parse HEAD)}"
  local existing
  if ! existing=$(git ls-remote --tags origin "refs/tags/${base}*"); then
    log "- ship tag -> [WARNING] could not list tags. skipped."
    return 0
  fi

  # その日のタグ（base または base-数字）が、もうこのコミットに付いているか
  local found
  found=$(echo "$existing" | grep "^$sha" | sed 's#.*refs/tags/##; s#\^{}$##' | grep -E "^${base}(-[0-9]+)?$" | head -n 1)
  if [ -n "$found" ]; then
    log "- ship tag -> already tagged: $found"
    return 0
  fi

  local name="$base" n=2
  while echo "$existing" | grep -q "refs/tags/${name}$"; do
    name="${base}-${n}"
    n=$((n + 1))
  done

  if git tag "$name" "$sha" && git push origin "refs/tags/$name"; then
    log "- ship tag -> $name"
  else
    log "- ship tag -> [WARNING] could not push tag $name. skipped. (deploy.yml に permissions: contents: write が要るかもしれません)"
  fi
  return 0
}

target_mark

do_sync

ship_tag

exit 0
