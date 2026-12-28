#!/bin/bash

# for WordPress website deploy（rsync(SSH) / lftp(FTP) 両対応）
#
# 機能:
#  - デプロイ前にサーバ側の WP コアのバージョンを確認し、サーバの方が新しければ中断する
#    （サーバ側で入った自動更新を mirror --delete で巻き戻さないため）。
#  - デプロイ中だけ WordPress 標準の .maintenance を設置してメンテナンス画面を表示
#    （同期中の不整合をユーザに見せない）。rsync(SSH) でも lftp(FTP) でも動作する。
#  - .htaccess / robots.txt / *.php の #DEP_*_RM / //DEP_*_RM マーカーを除去（後述の
#    通り mtime を保存して差分転送を維持）。
#  - rsync の場合のみ、同期後にパーミッションを設定する（FTP では実施不可のため skip）。
#  - サイト固有の処理を差し込むフックを提供する（後述）。
#
# サイト固有の処理（フック）:
#   リポジトリ直下に `.depinc-extra.sh` があれば読み込む。そこで下記の関数を定義すると、
#   標準処理のあとに呼ばれる。定義しなければ何も起きない。
#
#     before_sync_extra   マーカー除去・メンテ ON のあと、同期の直前
#     after_sync_extra    パーミッション設定のあと、同期の直後
#
#   _dep_ssh / _dep_lftp / $DEP_HOST_DIR など、本ファイルの関数・変数をそのまま使える。
#
#   例）さくらで PHP バージョンを php.cgi で切り替えているサイト:
#
#     # .depinc-extra.sh
#     after_sync_extra(){
#       _dep_ssh "cd '$DEP_HOST_DIR' && find ./ -name php.cgi -exec chmod 705 {} \;"
#     }
#
#   【必須】.depignore に `.depinc-extra.sh` を追加すること（サーバへ転送しないため）。
#   デフォルトの .depignore には追加済み。
#
# 必要に応じて調整する環境変数:
#   DEP_WP_DIR                  WP コアのディレクトリ（HOST_DIR からの相対）。既定 "wp"
#   DEP_WP_SKIP_VERSION_CHECK   1 にするとコアのバージョン照合を飛ばす（意図的なダウン
#       グレード等、巻き戻しを承知で配信したいときの緊急避難用）
#   DEP_MAINTENANCE_MAX_MINUTES メンテ表示を維持する最大時間（分）。既定 15
#       .maintenance の $upgrading を「現在時刻 + この分数」に設定する。WordPress は
#       $upgrading から 10 分でメンテを自動解除するため、time() のままだと長時間デプロイ
#       の途中で解除されてしまう。未来時刻にすることで解除を防ぎつつ、万一 teardown が
#       走らなかった場合でもこの時間で自動復帰する（永久ロック防止）。
#       つまりこの値は「解除に失敗したときサイトが 503 のままになる時間」とほぼ同じ
#       （正確には この値 + 10 分）なので、短いほど事故が小さい。一方、同期が終わる前に
#       $upgrading を過ぎるとメンテが解除され、同期途中の状態がユーザに見えてしまう。
#       同期に時間がかかるサイトでは、ワークフローの env で伸ばすこと:
#         env:
#           DEP_MAINTENANCE_MAX_MINUTES: 30
#   DEP_MAINTENANCE_RETRIES     メンテ ON / OFF とパーミッション設定の試行回数。既定 6（5 秒間隔）
#       ホストによっては SSH/FTP の連続接続が弾かれたり、デプロイ先が一時的に見えなく
#       なったりすることがあるため、間隔を空けてやり直す。
#   DEP_MAINTENANCE_SKIP        1 にするとメンテ表示を一切行わない。
#       メンテ ON に失敗するとデプロイは中断するため、どうしても設置できないサイトを
#       それでも配信したいときの逃げ道。同期中の壊れた状態がユーザに見えるのを承知で
#       使うこと。
#
# 【必須】.depignore に `.maintenance` を追加すること。
#   mirror は --delete 付きで動作するため、除外しないと設置した .maintenance が同期中に
#   削除されてしまう。
#
# メンテ ON/OFF のタイミング:
#   before_sync : .maintenance を設置（メンテ ON）。残骸が残っていても消してから書く。
#                 設置できたことをサーバ側で確認し、置けていなければリトライする。
#                 それでも置けなければデプロイを中断する（メンテ表示を出せないまま同期
#                 すると、同期途中の壊れた状態がそのままユーザに見えるため）。中断は同期
#                 より前なので、サイトには何も配信されない。
#   on_teardown : .maintenance を削除（メンテ OFF）。deploy.sh の EXIT trap から呼ばれ、
#                 同期の成功・失敗・中断いずれでも必ず実行される。
#                 削除できたことをサーバ側で確認し、消えていなければリトライする。
#                 それでも消えなければ復旧手順を出してジョブを失敗させる
#                 （サイトが 503 のまま放置されるのを見逃さないため）。
#
# 削除・設置とその確認は、いずれも 1 接続にまとめている。確認のために接続を増やすと、
# SSH/FTP の連続接続を制限するホストで弾かれやすくなり、確認そのものが失敗の原因に
# なってしまうため。

DEP_WP_DIR="${DEP_WP_DIR:-wp}"
_dep_maint_file="$DEP_HOST_DIR/$DEP_WP_DIR/.maintenance"
# 実際にメンテを ON にできたか。teardown のメッセージを実態に合わせるために使う
_dep_maint_is_on=0

# サイト固有のフックを読み込む（無ければ何もしない）。
# 本ファイルの関数を上書きしないよう、定義するのは *_extra 関数に限ること。
if [ -f "./.depinc-extra.sh" ]; then
  # shellcheck source=/dev/null
  . "./.depinc-extra.sh"
fi

# lftp をワンショット実行（FTPS 設定を吸収）
_dep_lftp(){
  local opt="set ftp:ssl-allow off;"
  if [ "$DEP_FTPS" != "no" ]; then
    opt="set ftp:ssl-auth TLS;set ftp:ssl-force true;set ftp:ssl-protect-data yes;"
  fi
  lftp -u "$DEP_USER,$DEP_PASSWORD" -e "$opt $1;bye" "$DEP_HOST"
}

# ssh をワンショット実行（ポート指定を吸収）
#
# コマンドは引数ではなく標準入力で渡し、リモートの sh に実行させる。
# 引数で渡すとリモートのログインシェルが解釈するため、ログインシェルが csh のホスト
# （さくらのレンタルサーバーの初期設定）では f=... の代入や $(...) が通らず失敗する。
#
# DEP_TARGET_GUARD は deploy.sh が用意する「目印の確認」。別の場所につながったときは、
# コマンドを実行せずに終了コード 97 を返す（手元版など、用意されていないときは何もしない）。
_dep_ssh(){
  if [ "${DEP_PORT:+x}" = "x" ]; then
    printf '%s\n' "${DEP_TARGET_GUARD:-}" "$1" | ssh "$DEP_USER@$DEP_HOST" -p "$DEP_PORT" 'sh -s'
  else
    printf '%s\n' "${DEP_TARGET_GUARD:-}" "$1" | ssh "$DEP_USER@$DEP_HOST" 'sh -s'
  fi
}

# 複数行の出力を、原因の手がかりとして1行ずつログに残す
_dep_log_lines(){
  [ -n "$1" ] || return 0
  printf '%s\n' "$1" | while IFS= read -r l; do
    log "  | $l"
  done
}

# .maintenance を設置する（0 = 置けた）。失敗の手がかりは $_dep_maint_out に入れて持ち帰る。
#
# 削除・設置・設置できたことの確認を 1 接続で行う。
#   - 先に rm するのは、読み取り専用などで残っていた場合に > だけでは上書きできないため。
#   - 接続を分けないのは、連続接続を制限するホスト（ロリポップ等）で弾かれやすくなるため。
_dep_maint_put(){
  _dep_maint_out=""

  # $upgrading は書き込む直前の時刻を基準にする（リトライで待った分ずれないように）
  local ts=$(( $(date +%s) + ${DEP_MAINTENANCE_MAX_MINUTES:-15} * 60 ))
  local content="<?php \$upgrading = $ts; ?>"

  if [ "$DEP_COMMAND" = "lftp" ]; then
    local tmp err out rc=0
    tmp="$(mktemp)"; err="$(mktemp)"
    printf '%s' "$content" > "$tmp"
    # put の成否は終了ステータスに出ないことがあるため、ls に出てくるかどうかで判断する
    out="$(_dep_lftp "rm -f \"$_dep_maint_file\"; put \"$tmp\" -o \"$_dep_maint_file\"; ls \"$_dep_maint_file\"" 2>"$err")"
    if [ -z "$out" ]; then rc=1; _dep_maint_out="$(cat "$err")"; fi
    rm -f "$tmp" "$err"
    return $rc
  fi

  # 書けなかった場合に原因が分かるよう、親ディレクトリのパーミッションを持ち帰る。
  # ssh はリモートコマンドの終了ステータスをそのまま返す（接続自体に失敗すれば 255）。
  # サーバーに WordPress のディレクトリがまだない（初回のデプロイなど）ときは、守るべき表示が
  # ないので置かずに成功扱いにし、目印を返す（コアのバージョン確認が初回を素通りさせるのと
  # 揃える）。確認のために接続は増やさない。
  _dep_maint_skipped=0
  _dep_maint_out="$(_dep_ssh "
    f='$_dep_maint_file'
    [ -d \"\$(dirname \"\$f\")\" ] || { echo __DEP_NO_WP_DIR__; exit 0; }
    rm -f \"\$f\"
    printf '%s' '$content' > \"\$f\"
    [ -s \"\$f\" ] || { ls -ld \"\$(dirname \"\$f\")\"; exit 1; }
  " 2>&1)"
  local rc=$?
  if [ $rc -eq 0 ] && [ "$_dep_maint_out" = "__DEP_NO_WP_DIR__" ]; then
    # 直前のバージョン確認でサーバーの WordPress を読めていたなら、初回のデプロイではない。
    # 一時的に見えていないだけ（Heteml で実際に起きた）なので、失敗として再試行させる
    if [ "${_dep_remote_wp_seen:-0}" = "1" ]; then
      _dep_maint_out="直前に読めた $DEP_WP_DIR が見えません（サーバーの一時的な不調の可能性）"
      return 1
    fi
    _dep_maint_skipped=1
    _dep_maint_out=""
  fi
  return $rc
}

# .maintenance を削除し、消えたことまで確認する（0 = 消えた / 1 = まだ残っている）。
# 失敗の手がかりは $_dep_maint_out に入れて持ち帰る。
#
# 消す前に、中身を期限切れの時刻（$upgrading = 0）で書き直す。消えたことを確かめた後も、
# ウェブ側の WordPress が消す前の .maintenance を読み続け、書いた時刻の期限が切れるまで
# （DEP_MAINTENANCE_MAX_MINUTES ＋ WordPress の 10 分。既定で 25 分）503 のままになったことが
# あるため（あるサイトのステージング、2026-11-27。PHP のキャッシュか、
# 共有ストレージの反映の遅れが疑われるが未確認）。古い中身が見えても、期限切れの時刻を読めば
# WordPress はメンテが終わったと判断する。書き直せなくても、そのまま消しに進む。
_dep_maint_rm(){
  _dep_maint_out=""
  local expired='<?php $upgrading = 0; ?>'

  if [ "$DEP_COMMAND" = "lftp" ]; then
    # lftp の rm は失敗しても 0 を返すことがあるため、同じセッションで ls を実行し、
    # 出力が空である（= 残っていない）ことをもって成功と判断する。
    # stderr は捨てる。ファイルが無いときの "not found" や、書き直しの put の失敗が出るため。
    local tmp
    tmp="$(mktemp)"
    printf '%s' "$expired" > "$tmp"
    _dep_maint_out="$(_dep_lftp "put \"$tmp\" -o \"$_dep_maint_file\"; rm -f \"$_dep_maint_file\"; ls \"$_dep_maint_file\"" 2>/dev/null)"
    rm -f "$tmp"
    [ -z "$_dep_maint_out" ]
    return
  fi

  # 消えなかった場合に備えて、rm のエラーとファイル・親ディレクトリのパーミッションを
  # 持ち帰る。「なぜ消えないのか」が分かるのはこの瞬間だけで、後から SSH で見に行っても
  # 状況（特にパーミッション）は after_sync の chmod で変わってしまっている。
  # 書き直すのはファイルがあるときだけ（無いときに作らない）。書けなくても黙って消しに進む。
  # メンテを ON にしたのに親ディレクトリごと見えないときは、消えたのではなく一時的に見えていないだけ
  # （Heteml で実際に起き、解除したつもりで 503 のまま残った）なので、失敗として再試行させる。
  _dep_maint_out="$(_dep_ssh "
    f='$_dep_maint_file'
    if [ '$_dep_maint_is_on' = 1 ] && [ ! -d \"\$(dirname \"\$f\")\" ]; then
      echo '$DEP_WP_DIR が見えないため、消えたか確かめられません（サーバーの一時的な不調の可能性）'
      exit 1
    fi
    [ -e \"\$f\" ] && printf '%s' '$expired' 2>/dev/null > \"\$f\"
    rm -f \"\$f\"
    [ -e \"\$f\" ] || exit 0
    ls -ld \"\$f\" \"\$(dirname \"\$f\")\"
    exit 1
  " 2>&1)"
}

# $1 の関数を、成功するまで最大 DEP_MAINTENANCE_RETRIES 回試す（$2 はログ用のラベル）。
#
# 失敗のたびに理由を必ずログに残す。以前は 2>/dev/null || true で成功も失敗も無言のまま
# 常に成功扱いにしており、実際に .maintenance が消えずサイトが 503 で止まったとき、
# ログに手がかりが一切なく原因を追えなかった。
#
# リトライの主目的は、SSH/FTP の接続が一時的に弾かれるホストへの対策。間隔を空けて試す。
_dep_maint_retry(){
  local fn="$1" label="$2"
  local attempts="${DEP_MAINTENANCE_RETRIES:-6}"
  local i

  for (( i = 1; i <= attempts; i++ )); do
    if "$fn"; then
      return 0
    fi
    log "- maintenance -> $label に失敗 ($i/$attempts): $_dep_maint_file"
    _dep_log_lines "$_dep_maint_out"
    if [ "$i" -lt "$attempts" ]; then
      sleep 5
    fi
  done

  return 1
}

# メンテ ON。置けなければデプロイを中断する。
#
# 中断するのは、メンテ表示を出せないまま同期すると、同期途中の壊れた状態がそのまま
# ユーザに見えるため。中断は同期の前なのでサイトには何も起きない（配信されないだけ）。
#
# 中断は exit で行う。deploy.sh は before_sync の戻り値を見ないため return 1 では止まらない。
maintenance_on(){
  [ "${DEP_MAINTENANCE_SKIP:-}" = "1" ] && return 0

  # before_sync は改行なし（echo -n）でログ出力している最中なので、先に改行を入れる
  printf '\n'

  if _dep_maint_retry _dep_maint_put on; then
    # サーバーに WordPress のディレクトリがない。書き間違いにも気づけるよう、確かめ方を添える
    if [ "${_dep_maint_skipped:-0}" = "1" ]; then
      log "- maintenance -> skipped (サーバーに $DEP_WP_DIR がありません。初回のデプロイでなければ DEP_WP_DIR を確認してください)"
      return 0
    fi
    _dep_maint_is_on=1
    log "- maintenance -> on ($_dep_maint_file)"
    return 0
  fi

  cat <<EOF

${log_label}==================================================================
${log_label} デプロイを中断しました
${log_label} メンテナンス表示を設置できないため、同期を行いません
${log_label}
${log_label}   設置先 : $_dep_maint_file
${log_label}
${log_label} 同期中の壊れた状態をユーザに見せないために .maintenance を置いていますが、
${log_label} それができませんでした。サイトにはまだ何も配信していません。
${log_label}
${log_label} まず Actions の画面右上 "Re-run jobs" で再実行してください。
${log_label} SSH/FTP の接続が一時的に弾かれただけであれば、これで解消します。
${log_label} 解消しない場合は、上に出ているエラーとパーミッションを確認してください。
${log_label}
${log_label} ------------------------------------------------------------------
${log_label} どうしても設置できず、メンテナンス表示なしで配信してよい場合のみ、
${log_label} .github/workflows/deploy.yml の Deploy ステップに1行足して push する。
${log_label}
${log_label}      - name: Deploy
${log_label}        env:
${log_label}          DEP_MAINTENANCE_SKIP: 1
${log_label}
${log_label} 同期中の壊れた状態がそのままユーザに見えます。一時的な措置として使い、
${log_label} 原因が解消したら必ず元に戻してください。
${log_label}==================================================================

EOF
  exit 1
}

# メンテ解除。消えたら 0、消しきれなければ 1 を返す。
maintenance_off(){
  _dep_maint_retry _dep_maint_rm off || return 1
  log "- maintenance -> off ($_dep_maint_file)"
  return 0
}

# 指定ファイルに sed をかけるが mtime は元の値に復元する（GNU coreutils 前提）
# sed -i は置換が無くてもファイルを書き直して mtime を更新するため、未変更ファイルが
# mirror で再送されてしまう。grep で対象を絞り、mtime を保存して差分転送を維持する。
dep_sed_keep_mtime(){
  local f="$1"; shift
  local t; t="$(stat -c %Y "$f")"
  local args=(); local e
  for e in "$@"; do args+=(-e "$e"); done
  sed -i "${args[@]}" "$f"
  touch -d "@$t" "$f"
}

# サーバ側の WP コアのバージョンを確認し、サーバの方が新しければデプロイを中断する。
#
# WP コアを git 管理して mirror（--delete 付き）で配信する構成では、サーバ側で自動更新が
# 走るとデプロイのたびにコアが古いバージョンへ巻き戻る。巻き戻り＝セキュリティ修正の消失
# なので、検知したらデプロイを止めて手元での更新を促す。
# これにより wp-config.php で WP_AUTO_UPDATE_CORE を有効にしたまま運用できる。
#
# 中断は exit で行う。deploy.sh は before_sync の戻り値を見ないため return 1 では止まらない。
# 呼び出しはメンテ ON より前に置くこと（中断時にメンテ画面を残さないため）。
check_wp_core_version(){
  [ "${DEP_WP_SKIP_VERSION_CHECK:-}" = "1" ] && return 0

  local local_file="./$DEP_WP_DIR/wp-includes/version.php"
  # コアを含まない構成（テーマのみのリポジトリ等）では何もしない
  [ -f "$local_file" ] || return 0

  local remote_file="$DEP_HOST_DIR/$DEP_WP_DIR/wp-includes/version.php"
  local remote_raw
  if [ "$DEP_COMMAND" = "lftp" ]; then
    remote_raw="$(_dep_lftp "cat \"$remote_file\"" 2>/dev/null)"
  else
    # 別の場所につながった（97）ときや接続できない（255）ときは、確認を飛ばさずやり直す
    local attempts="${DEP_MAINTENANCE_RETRIES:-6}" i rc
    for (( i = 1; i <= attempts; i++ )); do
      remote_raw="$(_dep_ssh "cat '$remote_file'" 2>/dev/null)"
      rc=$?
      case "$rc" in 97|255) ;; *) break ;; esac
      printf '\n'
      log "- WP core version -> 失敗 ($i/$attempts、終了コード $rc)"
      if [ "$i" -eq "$attempts" ]; then
        log "- WP core version -> [ERROR] サーバーのバージョンを確かめられないため中断します。サイトにはまだ何も配信していません"
        exit 1
      fi
      sleep 5
    done
  fi

  local local_ver remote_ver
  local_ver="$(grep -m1 '^\$wp_version = ' "$local_file" | cut -d"'" -f2)"
  remote_ver="$(printf '%s\n' "$remote_raw" | grep -m1 '^\$wp_version = ' | cut -d"'" -f2)"

  # 判定結果は必ず1行ログに出す。無言で素通りすると、抽出が壊れて実質無効化されていても
  # 気づけないため（before_sync は改行なしでログ出力中なので、先に改行を入れる）。

  # version.php はあるのに抽出できない = 想定外。中断はせず警告だけ出す
  if [ -z "$local_ver" ]; then
    printf '\n'
    log "- WP core version -> skipped (リポジトリの version.php からバージョンを取得できませんでした)"
    return 0
  fi

  # 初回デプロイ等でサーバ側に WP が無い場合や、取得に失敗した場合は素通りさせる
  if [ -z "$remote_ver" ]; then
    printf '\n'
    log "- WP core version -> skipped (サーバ側の version.php を取得できませんでした / repo: $local_ver)"
    return 0
  fi

  # サーバーに WordPress があることを覚えておく（_dep_maint_put が初回のデプロイかどうかの判断に使う）
  _dep_remote_wp_seen=1

  if [ "$local_ver" = "$remote_ver" ]; then
    printf '\n'
    log "- WP core version -> OK (server: $remote_ver / repo: $local_ver)"
    return 0
  fi

  # リポジトリの方が新しい = これから更新を配信する（正常な更新デプロイ）
  if [ "$(printf '%s\n%s\n' "$local_ver" "$remote_ver" | sort -V | tail -1)" = "$local_ver" ]; then
    printf '\n'
    log "- WP core version -> OK (server: $remote_ver -> repo: $local_ver に更新します)"
    return 0
  fi

  # サーバ側の方が新しい = サーバで自動更新が走った
  #
  # stderr ではなく stdout に出す。before_sync は改行なし（echo -n）でログ出力中のため、
  # stderr に出すと先に flush されて "- before_sync -> Processing..." より前に表示され、
  # 出力順が入れ替わって読みにくくなる。
  cat <<EOF

${log_label}==================================================================
${log_label} デプロイを中断しました
${log_label} サーバ側の WordPress の方が新しいため、このまま配信すると巻き戻ります
${log_label}
${log_label}   サーバ側   : $remote_ver
${log_label}   リポジトリ : $local_ver
${log_label}
${log_label} サーバ側で WordPress の自動更新が実行されています。
${log_label} このまま同期するとコアが $local_ver に戻り、$remote_ver で入った
${log_label} セキュリティ修正が失われます。
${log_label}
${log_label} 手元で下記を実行し、コミットして push し直してください。
${log_label}
${log_label}   wp core update --version=$remote_ver --force
${log_label}
${log_label} （wp-cli が無い場合は WordPress $remote_ver を公式サイトから取得し、
${log_label}   $DEP_WP_DIR/ 配下を差し替える）
${log_label}
${log_label} ------------------------------------------------------------------
${log_label} 巻き戻りを承知でこのまま配信する場合のみ、
${log_label} .github/workflows/deploy.yml の Deploy ステップに1行足して push する。
${log_label}
${log_label}      - name: Deploy
${log_label}        env:
${log_label}          DEP_WP_SKIP_VERSION_CHECK: 1
${log_label}
${log_label} 上記のとおりコアが巻き戻ります。一時的な措置として使い、用が済んだら
${log_label} 必ず元に戻してください。
${log_label}==================================================================

EOF
  exit 1
}

before_sync(){
  # サーバ側で自動更新が入っていないか確認する。メンテ ON より前に行うこと
  check_wp_core_version

  # メンテ ON（直前の失敗等で残った .maintenance の掃除も maintenance_on の中で行う）
  maintenance_on

  local branch="${GITHUB_REF_NAME^^}"

  # .htaccess / robots.txt（# プレフィックス）
  while IFS= read -r -d '' f; do
    dep_sed_keep_mtime "$f" "s|#DEP_REMOTE_RM ||" "s|#DEP_${branch}_RM ||"
  done < <(grep -rlZ --exclude-dir=.git --include='*.htaccess' --include='*robots.txt' \
             -e "#DEP_REMOTE_RM " -e "#DEP_${branch}_RM " . 2>/dev/null)

  # *.php（// プレフィックス）
  while IFS= read -r -d '' f; do
    dep_sed_keep_mtime "$f" "s|//DEP_REMOTE_RM ||" "s|//DEP_${branch}_RM ||"
  done < <(grep -rlZ --exclude-dir=.git --include='*.php' \
             -e "//DEP_REMOTE_RM " -e "//DEP_${branch}_RM " . 2>/dev/null)

  # サイト固有の処理（.depinc-extra.sh で定義。無ければ何もしない）
  type before_sync_extra >/dev/null 2>&1 && before_sync_extra

  return 0
}

after_sync(){
  # パーミッション設定は SSH 前提。lftp(FTP) では実施できないため skip。
  if [ "$DEP_COMMAND" != "lftp" ]; then
    # サーバーが返す行にも [DEPLOY] を付けて、ほかのログとそろえる
    # 移動できないまま進むと、ログイン直後の場所（ほかのサイトも入っている）の権限を変えてしまうので、必ず止める。
    # デプロイ先が一時的に見えないだけのことがあるので、間隔を空けてやり直す
    local attempts="${DEP_MAINTENANCE_RETRIES:-6}" i
    for (( i = 1; i <= attempts; i++ )); do
      _dep_ssh "
      cd '$DEP_HOST_DIR' || exit 1
      echo '--- Set Permissions -------------'
      find ./ -type d -exec chmod 705 {} \;
      find ./ -type f -exec chmod 604 {} \;
      find ./ -name .htaccess -exec chmod 604 {} \;
      find ./ -name wp-config.php -exec chmod 400 {} \;
      echo '---------------------------------'
      " 2>&1 | while IFS= read -r l; do log "$l"; done
      [ "${PIPESTATUS[0]}" -eq 0 ] && break
      log "- permissions -> 失敗 ($i/$attempts)"
      if [ "$i" -lt "$attempts" ]; then
        sleep 5
      else
        # 配信は済んでいるので、デプロイは失敗にしない
        log "- permissions -> [WARNING] パーミッションを設定できませんでした。wp-config.php などの権限を確認してください"
      fi
    done
  fi

  # サイト固有の処理（.depinc-extra.sh で定義。無ければ何もしない）
  # lftp でも呼ぶ。SSH が使えない環境向けの処理を書けるようにするため。
  type after_sync_extra >/dev/null 2>&1 && after_sync_extra

  return 0
}

# deploy.sh の EXIT trap から呼ばれ、成功・失敗・中断いずれでもメンテを解除する。
#
# ここで消しそこねるとサイトは 503 のまま放置される。黙って終わると誰も気づけないので、
# 復旧手順を出したうえで exit 1 し、ジョブを失敗させる。
# 解除できた場合は exit を呼ばない。EXIT trap 内で exit しなければ bash が本来の終了
# ステータスを保つため、同期に失敗したデプロイを成功扱いにしてしまわない。
on_teardown(){
  [ "${DEP_MAINTENANCE_SKIP:-}" = "1" ] && return 0

  # メンテを ON にできていない（= サイトは通常表示のまま）なら、残骸の掃除だけ試して
  # 静かに終わる。ここで「503 のままです」と出すと嘘になるうえ、中断の本当の理由
  # （メンテを置けなかった件）がこのメッセージに埋もれる。
  if [ "$_dep_maint_is_on" != "1" ]; then
    _dep_maint_rm || true
    return 0
  fi

  maintenance_off && return 0

  local hint
  if [ "$DEP_COMMAND" = "lftp" ]; then
    hint="FTP クライアントで $_dep_maint_file を削除する"
  elif [ "${DEP_PORT:+x}" = "x" ]; then
    hint="ssh $DEP_USER@$DEP_HOST -p $DEP_PORT \"rm -f '$_dep_maint_file'\""
  else
    hint="ssh $DEP_USER@$DEP_HOST \"rm -f '$_dep_maint_file'\""
  fi

  cat <<EOF

${log_label}==================================================================
${log_label} メンテナンス表示を解除できませんでした
${log_label} サイトはメンテナンス画面（503）のままです
${log_label}
${log_label}   残っているファイル : $_dep_maint_file
${log_label}
${log_label} 手動で削除してください。
${log_label}
${log_label}   $hint
${log_label}
${log_label} 放置した場合も、WordPress が .maintenance の \$upgrading から 10 分後に
${log_label} 自動で解除します（最長で デプロイ開始 + ${DEP_MAINTENANCE_MAX_MINUTES:-15} 分 + 10 分）。
${log_label}==================================================================

EOF
  exit 1
}
