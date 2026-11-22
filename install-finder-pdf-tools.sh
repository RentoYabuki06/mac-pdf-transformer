#!/bin/zsh
# =============================================================================
# Finder PDF ツール インストーラ（macOS 用）
#
# Finder で PDF を右クリック →「クイックアクション」に次の 3 つを追加します。
#   ・PDFを圧縮               標準150dpi／高画質300dpi／最小72dpi
#   ・PDFを画像に変換         PNG／JPEG × 150／300dpi
#   ・PDFのページを削除・抽出
#
# 使い方:
#   zsh install-finder-pdf-tools.sh              インストール（もう一度実行すると上書き更新）
#   zsh install-finder-pdf-tools.sh --uninstall  アンインストール
#   zsh install-finder-pdf-tools.sh --selftest   インストール済みのものを自動テスト
#
# 必要なもの: Homebrew の ghostscript と qpdf（brew install ghostscript qpdf）
#
# インストール先:
#   ~/Library/Application Support/FinderPDFTools/   本体・自動テスト・アンインストーラ
#   ~/Library/Services/<名前>.workflow              クイックアクション 3 つ
# =============================================================================
# sh や bash で起動されたときは zsh で起動し直す
if [ -z "${ZSH_VERSION:-}" ]; then exec /bin/zsh "$0" "$@"; fi
emulate -R zsh
setopt pipe_fail

readonly INSTALLER=${0:A}   # 関数の中では $0 が関数名になるため、ここで覚えておく
readonly APP_DIR="$HOME/Library/Application Support/FinderPDFTools"
readonly SERVICES_DIR="$HOME/Library/Services"
# このツールが作ったワークフローの目印。上書き・削除はこの目印があるものに限る
readonly MARKER="FinderPDFTools-managed"
# ワークフロー名（Finder のメニューに出る名前）と、本体に渡すサブコマンド
readonly -a WF_NAMES=("PDFを圧縮" "PDFを画像に変換" "PDFのページを削除・抽出")
readonly -a WF_ACTIONS=(compress image pages)

# -----------------------------------------------------------------------------
# 本体: pdftools.zsh
# -----------------------------------------------------------------------------
write_pdftools() {
cat > "$1" <<'__PDFTOOLS_ZSH__'
#!/bin/zsh
# =============================================================================
# FinderPDFTools 本体
#   Finder のクイックアクション（~/Library/Services/*.workflow）から呼ばれます。
#
#   pdftools.zsh compress PDF...   PDFを圧縮
#   pdftools.zsh image    PDF...   PDFを画像に変換
#   pdftools.zsh pages    PDF...   PDFのページを削除・抽出
#   pdftools.zsh doctor            動作環境を表示する
#   pdftools.zsh uninstall         アンインストールする
#
# 決まりごと
#   ・元のファイルには一切書き込まない。結果は一時フォルダで作り、元と同じフォルダへ
#     別名で移す。同名があれば「名前 (2)」のように番号を付け、上書きはしない
#   ・エラーは自前のダイアログで伝え、終了コードは 0 にする
#     （0 以外だと Automator が別のエラー画面を重ねて出すため）
#   ・AppleScript は ASCII だけで書き、日本語は引数で渡す
# =============================================================================
emulate -R zsh
setopt extended_glob pipe_fail
zmodload -F zsh/stat b:zstat
zmodload -F zsh/datetime b:strftime p:EPOCHSECONDS

# --- 実行環境 ----------------------------------------------------------------
# クイックアクションは PATH=/usr/bin:/bin:/usr/sbin:/sbin、LANG なしで起動される。
# 標準コマンドは常に macOS 標準（BSD 版）を使うため、Homebrew の場所は後ろに足す。
readonly ORIG_PATH=$PATH ORIG_LANG=${LANG-（未設定）}
path=(/usr/bin /bin /usr/sbin /sbin /opt/homebrew/bin /usr/local/bin)
export PATH
# zsh が日本語を 1 文字ずつ扱うために UTF-8 のロケールが要る
export LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8

readonly VERSION=1.0.0
readonly APP_TITLE="PDFツール"
readonly SELF=${0:A}
readonly APP_DIR=${SELF:h}
LOG_FILE=${PDFTOOLS_LOG_FILE:-$HOME/Library/Logs/FinderPDFTools.log}
readonly LOG_HINT="~/Library/Logs/FinderPDFTools.log"
GS=${commands[gs]:-}
QPDF=${commands[qpdf]:-}

WORK_ROOT=""   # この実行の一時フォルダ（終了時に消す）
WORK=""        # 1 ファイル分の作業フォルダ（WORK_ROOT の中）
FAIL=""        # 直前の失敗の理由（利用者向けの文）
PAGES=0        # 処理中の PDF の総ページ数
typeset -ga PAGES_SEL RES_LINES
typeset -gi N_OK=0 N_SKIP=0 N_ERR=0

# --- ログ ----------------------------------------------------------------------
init_log() {
  mkdir -p -- ${LOG_FILE:h} 2>/dev/null
  local -a st
  if zstat -A st +size -- $LOG_FILE 2>/dev/null && (( st[1] > 1000000 )); then
    mv -f -- $LOG_FILE $LOG_FILE.1 2>/dev/null
  fi
}
log() { print -r -- "$(strftime '%Y-%m-%d %H:%M:%S' $EPOCHSECONDS) [$$] $*" >> $LOG_FILE 2>/dev/null }
log_file() { [[ -s $1 ]] && sed 's/^/    | /' -- $1 >> $LOG_FILE 2>/dev/null }

# --- ダイアログ ------------------------------------------------------------------
# AppleScript は ASCII だけで書く。引数の 1 番目は常にタイトル（"-" で始まらない文字列）
readonly -a AS_MESSAGE=(
  'on run argv'
  'set theIcon to item 3 of argv'
  'activate'
  'try'
  'if theIcon is "stop" then'
  'display dialog (item 2 of argv) with title (item 1 of argv) buttons {"OK"} default button 1 with icon stop'
  'else if theIcon is "caution" then'
  'display dialog (item 2 of argv) with title (item 1 of argv) buttons {"OK"} default button 1 with icon caution'
  'else'
  'display dialog (item 2 of argv) with title (item 1 of argv) buttons {"OK"} default button 1 with icon note'
  'end if'
  'end try'
  'return ""'
  'end run'
)
readonly -a AS_CHOOSE=(
  'on run argv'
  'set theItems to items 5 thru -1 of argv'
  'activate'
  'set picked to choose from list theItems with title (item 1 of argv) with prompt (item 2 of argv) default items {item 1 of theItems} OK button name (item 3 of argv) cancel button name (item 4 of argv)'
  'if picked is false then return "0"'
  'repeat with i from 1 to count of theItems'
  'if (item i of theItems) is (item 1 of picked) then return (i as text)'
  'end repeat'
  'return "0"'
  'end run'
)
readonly -a AS_INPUT=(
  'on run argv'
  'set theButtons to items 4 thru -1 of argv'
  'activate'
  'try'
  'set r to display dialog (item 2 of argv) with title (item 1 of argv) default answer (item 3 of argv) buttons theButtons default button (count of theButtons) cancel button 1 with icon note'
  'on error number -128'
  'return "0"'
  'end try'
  'set b to button returned of r'
  'repeat with i from 1 to count of theButtons'
  'if (item i of theButtons) is b then return (i as text) & tab & (text returned of r)'
  'end repeat'
  'return "0"'
  'end run'
)

# run_applescript <配列名> <引数>...
run_applescript() {
  local -a src=("${(@P)1}") args=(); shift
  local l; for l in $src; do args+=(-e $l); done
  osascript $args "$@" 2>>$LOG_FILE
}

# 自動テスト用: PDFTOOLS_TEST_ANSWERS（回答を 1 行ずつ書いたファイル）があれば、
# ダイアログを出す代わりにそこから回答を読み、表示内容を PDFTOOLS_TEST_TRANSCRIPT に書く
test_mode() { [[ -n ${PDFTOOLS_TEST_ANSWERS:-} ]] }

# ワークフロー（Automator）経由では環境変数が本体まで届かないため、自動テストは
# 制御ファイル $APP_DIR/selftest-mode で回答ファイルの場所を渡す。
# 誤って実際の書類に効かないよう、次の条件をすべて満たすときだけテストモードにする:
#   ・制御ファイルが 1 時間以内に作られている
#   ・入力ファイルが「すべて」制御ファイルに書かれたテスト用フォルダの中にある
enable_test_mode_from_file() {
  local ctl=$APP_DIR/selftest-mode line a root
  local -a st
  local -A kv
  [[ -z ${PDFTOOLS_TEST_ANSWERS:-} && -f $ctl ]] || return 0
  zstat -A st +mtime -- $ctl 2>/dev/null && (( EPOCHSECONDS - st[1] < 3600 )) || return 0
  while IFS= read -r line; do kv[${line%%=*}]=${line#*=}; done < $ctl
  root=${kv[root]:-}
  [[ -n $root && -d $root ]] || return 0
  root=${root:A}
  (( $# )) || return 0
  for a in "$@"; do [[ ${a:A} == $root/* ]] || return 0; done
  export PDFTOOLS_TEST_ANSWERS=${kv[answers]:-} PDFTOOLS_TEST_TRANSCRIPT=${kv[transcript]:-}
  [[ -n ${kv[log]:-} ]] && LOG_FILE=$kv[log]
  return 0
}
test_record() { { print -r -- "### $1"; shift; print -rl -- "$@" } >> ${PDFTOOLS_TEST_TRANSCRIPT:-/dev/null} }
test_answer() {
  local f=$PDFTOOLS_TEST_ANSWERS
  local -a lines=()
  [[ -s $f ]] && lines=("${(@f)$(<$f)}")
  if (( $#lines == 0 )); then REPLY=cancel; return; fi
  REPLY=$lines[1]
  print -rn -- "${(F)lines[2,-1]}" > $f
}

# ui_message <stop|caution|note> <本文>
ui_message() {
  log "dialog($1): ${2//$'\n'/ / }"
  if test_mode; then test_record "message $1" "$2"; return 0; fi
  run_applescript AS_MESSAGE "$APP_TITLE" "$2" "$1" >/dev/null
  return 0
}

# ui_choose <本文> <項目>...  → 選ばれた項目の番号を出力。キャンセルなら 1 を返す
ui_choose() {
  local prompt=$1 r; shift
  if test_mode; then
    test_record choose "$prompt" "$@"; test_answer; r=$REPLY
  else
    r=$(run_applescript AS_CHOOSE "$APP_TITLE" "$prompt" "実行" "キャンセル" "$@")
  fi
  log "choose -> ${r:-（応答なし）}"
  [[ $r == <1-> ]] && (( r <= $# )) || return 1
  print -r -- $r
}

# ui_input <本文> <初期値> <キャンセルのボタン> <ボタン>...
#   → 「押したボタンの番号<TAB>入力した文字列」を出力。キャンセルなら 1 を返す
ui_input() {
  local prompt=$1 def=$2 r; shift 2
  if test_mode; then
    test_record input "$prompt" "初期値：$def"; test_answer
    if [[ $REPLY == <2->:* ]]; then r="${REPLY%%:*}"$'\t'"${REPLY#*:}"; else r=0; fi
  else
    r=$(run_applescript AS_INPUT "$APP_TITLE" "$prompt" "$def" "$@")
  fi
  log "input -> ${r//$'\t'/ | }"
  [[ ${r%%$'\t'*} == <2-> ]] || return 1
  print -r -- $r
}

# --- 小道具 ----------------------------------------------------------------------
# 濁点が分かれた名前（NFD）を、ふつうの形（NFC）にする
nfc() {
  local out
  if out=$(print -rn -- "$1" | iconv -f UTF-8-MAC -t UTF-8 2>/dev/null); then
    print -rn -- $out
  else
    print -rn -- "$1"
  fi
}
fsize() { local -a st; zstat -A st +size -- "$1" 2>/dev/null && print -r -- $st[1] }
# バイト数を Finder と同じ 1000 単位で表す
human_size() {
  local -i b=$1
  if (( b < 1000 )); then print -r -- "$b バイト"
  elif (( b < 1000000 )); then printf '%d KB' $(( (b + 500) / 1000 ))
  elif (( b < 1000000000 )); then printf '%.1f MB' $(( b / 1000000.0 ))
  else printf '%.1f GB' $(( b / 1000000000.0 ))
  fi
}
display_name() { nfc "${1:t}" }
# 出力名の元になる名前（拡張子を除き NFC にしたもの）
out_base() {
  local b=$(nfc "${${1:t}:r}")
  print -r -- ${b:-PDF}
}

# unique_path <フォルダ> <名前> <拡張子（なしならフォルダ用）>
#   同名がなければ「名前.拡張子」、あれば「名前 (2).拡張子」「名前 (3).拡張子」…
unique_path() {
  local dir=$1 base=$2 ext=$3 cand
  local -i n=1
  while (( n < 10000 )); do
    if (( n == 1 )); then cand="$dir/$base"; else cand="$dir/$base ($n)"; fi
    [[ -n $ext ]] && cand+=".$ext"
    if [[ ! -e $cand && ! -L $cand ]]; then print -r -- $cand; return 0; fi
    (( n++ ))
  done
  return 1
}

# ファイル操作のエラー出力を、利用者向けの説明にする
describe_fs_error() {
  case $1 in
    (*"Operation not permitted"*)
      print -r -- "macOS のプライバシー保護により、このフォルダのファイルを読み書きできませんでした。「システム設定」→「プライバシーとセキュリティ」→「ファイルとフォルダ」で、アクセスを許可してください。" ;;
    (*"Permission denied"*|*"Read-only file system"*)
      print -r -- "このフォルダには保存できません（書き込みの権限がないか、読み取り専用の場所です）。" ;;
    (*"No space left"*)
      print -r -- "ディスクの空き容量が足りません。" ;;
    (*)
      print -r -- "ファイルを保存できませんでした。" ;;
  esac
}

# place_file <一時ファイル> <フォルダ> <名前> <拡張子>
#   一時ファイルを保存先へ移し、保存したパスを出力する。上書きはしない。
#   失敗したら FAIL に理由を入れて 1 を返す
place_file() {
  local src=$1 dir=$2 base=$3 ext=$4 dest err
  local -i tries=0
  while (( tries++ < 20 )); do
    dest=$(unique_path "$dir" "$base" "$ext") || break
    err=$(mv -n -- $src $dest 2>&1)
    if [[ ! -e $src && -e $dest ]]; then print -r -- $dest; return 0; fi
    [[ -e $dest ]] && continue        # 直前に同名ができた。次の番号で試す
    log "mv failed: $err"
    FAIL=$(describe_fs_error $err)
    return 1
  done
  FAIL="保存するファイル名を決められませんでした。"
  return 1
}

# make_unique_dir <フォルダ> <名前>  → 新しく作ったフォルダのパスを出力
make_unique_dir() {
  local dir=$1 base=$2 cand err
  local -i tries=0
  while (( tries++ < 20 )); do
    cand=$(unique_path $dir $base "") || break
    if err=$(mkdir -- $cand 2>&1); then print -r -- $cand; return 0; fi
    [[ -e $cand ]] && continue
    log "mkdir failed: $err"
    FAIL=$(describe_fs_error $err)
    return 1
  done
  FAIL="保存するフォルダ名を決められませんでした。"
  return 1
}

# add_result <ok|skip|error> <ファイル名> <詳細の行>...
add_result() {
  local kind=$1 name=$2 label l block; shift 2
  case $kind in
    (ok)    label="【完了】";     (( N_OK++ )) ;;
    (skip)  label="【保存せず】"; (( N_SKIP++ )) ;;
    (*)     label="【エラー】";   (( N_ERR++ )) ;;
  esac
  block="$label$name"
  for l in "$@"; do block+=$'\n　'$l; done
  RES_LINES+=("$block")
  log "result $kind: $name | ${(j: | :)@}"
}

# show_summary <うまくいったときの見出し> <すべて失敗したときの見出し>
show_summary() {
  local head=$1 body="" icon=note
  local -i i max=8
  (( $#RES_LINES == 0 )) && return 0
  if (( N_OK == 0 && N_SKIP == 0 )); then head=$2 icon=stop
  elif (( N_ERR > 0 )); then icon=caution
  fi
  for (( i = 1; i <= $#RES_LINES && i <= max; i++ )); do body+=$'\n\n'$RES_LINES[i]; done
  if (( $#RES_LINES > max )); then
    body+=$'\n\n'"ほか $(( $#RES_LINES - max )) 件。すべての結果は記録ファイル（$LOG_HINT）にあります。"
  fi
  ui_message $icon "$head$body"
}

# prepare_input <PDF>
#   入力を確かめ、作業フォルダ WORK に in.pdf（元ファイルへのシンボリックリンク）を用意する。
#   ファイル名に % や記号があっても gs / qpdf が誤解しないよう、ツールには in.pdf を渡す。
#   成功すると PAGES に総ページ数を入れる。失敗すると FAIL に理由を入れて 1 を返す
prepare_input() {
  local f=$1 err
  FAIL="" PAGES=0
  rm -rf -- $WORK && mkdir -p -- $WORK || { FAIL="一時フォルダを作れませんでした。"; return 1 }
  if [[ ! -e $f ]]; then FAIL="ファイルが見つかりません。"; return 1; fi
  if [[ -d $f ]]; then FAIL="フォルダは処理できません。PDFファイルを選んでください。"; return 1; fi
  if ! err=$( { : < $f } 2>&1 ); then
    log "read failed: $err"
    case $err in
      (*"operation not permitted"*|*"Operation not permitted"*)
        FAIL="macOS のプライバシー保護により、このファイルを読み取れませんでした。「システム設定」→「プライバシーとセキュリティ」→「ファイルとフォルダ」で、アクセスを許可してください。" ;;
      (*) FAIL="ファイルを読み取れません（読み取りの権限がありません）。" ;;
    esac
    return 1
  fi
  ln -s -- $f $WORK/in.pdf || { FAIL="一時フォルダを準備できませんでした。"; return 1 }
  if ! PAGES=$($QPDF --warning-exit-0 --show-npages $WORK/in.pdf 2>$WORK/qpdf.err); then
    log "qpdf --show-npages failed:"; log_file $WORK/qpdf.err
    PAGES=0
    if $QPDF --requires-password $WORK/in.pdf >/dev/null 2>&1; then
      FAIL="パスワードで保護されたPDFは処理できません。パスワードを解除したPDFを用意してから、もう一度お試しください。"
    else
      FAIL="PDFとして読み込めませんでした。ファイルが壊れているか、PDFではない可能性があります。"
    fi
    return 1
  fi
  if [[ $PAGES != <1-> ]]; then FAIL="ページが 1 枚もないPDFです。"; return 1; fi
  return 0
}

# gs の出力に「元のPDFに不具合があったが修復した」旨があれば、注意書きを出す
gs_repair_note() {
  if grep -q -e '\*\*\*\*' -- $WORK/tool.log 2>/dev/null; then
    print -r -- "※ 元のPDFに軽い不具合があり、修復しながら処理しました。念のため結果を確認してください。"
  fi
}

# --- ページ番号の読み取り ---------------------------------------------------------------
# parse_pages <入力> <総ページ数>
#   「3」「2,5-7」「10-」「-3」を受け付ける。全角数字、「、」「，」「・」、「〜」「～」「ー」なども可。
#   成功すると PAGES_SEL に昇順・重複なしのページ番号を入れる。失敗すると FAIL に理由を入れる
parse_pages() {
  local spec=$1 c t a b
  local -i total=$2 i
  local -A seen
  PAGES_SEL=() FAIL=""
  local -A zen=(０ 0 １ 1 ２ 2 ３ 3 ４ 4 ５ 5 ６ 6 ７ 7 ８ 8 ９ 9)
  for c in ${(k)zen}; do spec=${spec//$c/$zen[$c]}; done
  for c in － − ‐ ‑ – — 〜 ～ '~' ー ｰ; do spec=${spec//$c/-}; done
  for c in 、 ， ､ ・ ';' ；; do spec=${spec//$c/,}; done
  spec=${spec//　/ }
  spec=${spec//$'\t'/ }
  spec=${spec//[[:space:]]#-[[:space:]]#/-}
  spec=${spec//[[:space:]]#,[[:space:]]#/,}
  spec=${spec//[[:space:]]##/,}
  local -a toks=(${(s:,:)spec})
  if (( $#toks == 0 )); then FAIL="ページ番号が入力されていません。"; return 1; fi
  for t in $toks; do
    case $t in
      (<->)     a=$t b=$t ;;
      (<->-<->) a=${t%%-*} b=${t##*-} ;;
      (<->-)    a=${t%-} b=$total ;;
      (-<->)    a=1 b=${t#-} ;;
      (*) FAIL="「$t」は読み取れません。数字と「,」「-」で入力してください。"; return 1 ;;
    esac
    if (( ${#a} > 7 || ${#b} > 7 )); then FAIL="「$t」のページはありません（このPDFは全 $total ページです）。"; return 1; fi
    a=$(( 10#$a )) b=$(( 10#$b ))
    if (( a < 1 || b < 1 )); then FAIL="0 ページ目はありません。ページ番号は 1 から数えます。"; return 1; fi
    if (( a > total )); then FAIL="$a ページ目はありません（このPDFは全 $total ページです）。"; return 1; fi
    if (( b > total )); then FAIL="$b ページ目はありません（このPDFは全 $total ページです）。"; return 1; fi
    if (( a > b )); then FAIL="「$t」は範囲の向きが逆です。小さい番号を先に書いてください（例：5-7）。"; return 1; fi
    for (( i = a; i <= b; i++ )); do seen[$i]=1; done
  done
  PAGES_SEL=(${(on)${(k)seen}})
  return 0
}

# to_ranges <区切り> <昇順のページ番号>...  → 「1-3,5,7-9」の形
to_ranges() {
  local sep=$1; shift
  local -a out=()
  local -i s=$1 p=$1 n
  shift
  for n in "$@"; do
    if (( n == p + 1 )); then p=n; continue; fi
    if (( s == p )); then out+=($s); else out+=("$s-$p"); fi
    s=n p=n
  done
  if (( s == p )); then out+=($s); else out+=("$s-$p"); fi
  print -r -- ${(pj:$sep:)out}
}

# --- 1. PDFを圧縮 --------------------------------------------------------------------
run_compress() {
  local -a labels=(
    "標準（150dpi）　画面で読む・メールで送るならこれ"
    "高画質（300dpi）　印刷する予定があるとき"
    "最小（72dpi）　とにかく小さくしたいとき（画像は粗くなります）"
  )
  local -a presets=(/ebook /printer /screen) dpis=(150 300 72) names=(標準 高画質 最小)
  local idx f
  idx=$(ui_choose "圧縮の画質を選んでください（PDF $# 個）。"$'\n'"元のファイルはそのまま残ります。" $labels) || { log "キャンセル"; return 0 }
  for f in "$@"; do compress_one $f $presets[idx]; done
  show_summary "PDFの圧縮（$names[idx]・$dpis[idx]dpi）が終わりました。" "PDFを圧縮できませんでした。"
}

compress_one() {
  local f=$1 preset=$2 name base dest note
  local -i in_size out_size pct out_pages
  name=$(display_name $f) base=$(out_base $f)
  log "compress: $f ($preset)"
  prepare_input $f || { add_result error $name $FAIL; return }
  if ! $GS -q -dNOPAUSE -dBATCH -dSAFER -sDEVICE=pdfwrite -dPDFSETTINGS=$preset \
        -dAutoRotatePages=/None -dDetectDuplicateImages=true \
        -sOutputFile=$WORK/out.pdf $WORK/in.pdf > $WORK/tool.log 2>&1; then
    log "gs failed:"; log_file $WORK/tool.log
    add_result error $name "圧縮に失敗しました（PDFの中身を読み取れませんでした）。"
    return
  fi
  log_file $WORK/tool.log
  out_pages=$($QPDF --warning-exit-0 --show-npages $WORK/out.pdf 2>/dev/null)
  if (( out_pages != PAGES )); then
    add_result error $name "圧縮後のページ数が元と合わない（$PAGES → $out_pages）ため、保存しませんでした。"
    return
  fi
  in_size=$(fsize $f) out_size=$(fsize $WORK/out.pdf)
  if (( out_size >= in_size )); then
    add_result skip $name "圧縮しても小さくならなかったため、保存しませんでした（$(human_size $in_size) → $(human_size $out_size)）。"
    return
  fi
  dest=$(place_file $WORK/out.pdf ${f:h} "${base}_compressed" pdf) || { add_result error $name $FAIL; return }
  pct=$(( (in_size - out_size) * 100 / in_size ))
  note=$(gs_repair_note)
  add_result ok $name "$(human_size $in_size) → $(human_size $out_size)（${pct/#%0/1 未満}% 減）" "保存先：${dest:t}" ${note:+"$note"}
}

# --- 2. PDFを画像に変換 ----------------------------------------------------------------
run_image() {
  local -a labels=(
    "PNG・150dpi　標準。文字や図がくっきり"
    "PNG・300dpi　高画質。ファイルは大きめ"
    "JPEG・150dpi　軽い。写真の多いPDF向け"
    "JPEG・300dpi　高画質の写真向け"
  )
  local -a devices=(png16m png16m jpeg jpeg) res=(150 300 150 300) exts=(png png jpg jpg) names=(PNG PNG JPEG JPEG)
  local idx f
  idx=$(ui_choose "画像の形式を選んでください（PDF $# 個）。"$'\n'"複数ページのPDFは、ページごとの画像を 1 つのフォルダにまとめます。" $labels) || { log "キャンセル"; return 0 }
  for f in "$@"; do image_one $f $devices[idx] $res[idx] $exts[idx]; done
  show_summary "画像への変換（$names[idx]・$res[idx]dpi）が終わりました。" "画像に変換できませんでした。"
}

image_one() {
  local f=$1 dev=$2 dpi=$3 ext=$4 name base dest folder img note
  local -a extra=() imgs
  local -i i width total_size
  name=$(display_name $f) base=$(out_base $f)
  log "image: $f ($dev ${dpi}dpi)"
  prepare_input $f || { add_result error $name $FAIL; return }
  [[ $dev == jpeg ]] && extra=(-dJPEGQ=90)
  if ! $GS -q -dNOPAUSE -dBATCH -dSAFER -sDEVICE=$dev -r$dpi -dUseCropBox \
        -dTextAlphaBits=4 -dGraphicsAlphaBits=4 $extra \
        -sOutputFile=$WORK/p_%05d.$ext $WORK/in.pdf > $WORK/tool.log 2>&1; then
    log "gs failed:"; log_file $WORK/tool.log
    add_result error $name "画像に変換できませんでした（PDFの中身を読み取れませんでした）。"
    return
  fi
  log_file $WORK/tool.log
  imgs=($WORK/p_<->.$ext(Non))
  if (( $#imgs != PAGES )); then
    add_result error $name "作れた画像の数（$#imgs 枚）がページ数（$PAGES）と合わないため、保存しませんでした。"
    return
  fi
  for img in $imgs; do (( total_size += $(fsize $img) )); done
  note=$(gs_repair_note)
  if (( PAGES == 1 )); then
    dest=$(place_file $imgs[1] ${f:h} $base $ext) || { add_result error $name $FAIL; return }
    add_result ok $name "画像 1 枚（$(human_size $total_size)）" "保存先：${dest:t}" ${note:+"$note"}
    return
  fi
  folder=$(make_unique_dir ${f:h} "${base}_$ext") || { add_result error $name $FAIL; return }
  width=$(( ${#PAGES} < 2 ? 2 : ${#PAGES} ))
  i=0
  for img in $imgs; do
    (( i++ ))
    if ! mv -- $img "$folder/${base}_${(l:width::0:)i}.$ext" 2>$WORK/mv.err; then
      log "mv failed:"; log_file $WORK/mv.err
      add_result error $name "画像の保存が途中で失敗しました（$(( i - 1 )) / $PAGES 枚まで保存）。$(describe_fs_error "$(<$WORK/mv.err)")"
      return
    fi
  done
  add_result ok $name "画像 $PAGES 枚（合計 $(human_size $total_size)）" "保存先：フォルダ「${folder:t}」" ${note:+"$note"}
}

# --- 3. PDFのページを削除・抽出 ----------------------------------------------------------
run_pages() {
  local f
  local -i k=0 n=$#
  for f in "$@"; do
    (( k++ ))
    if ! pages_one $f $k $n; then
      (( n - k + 1 > 0 && $#RES_LINES > 0 )) && RES_LINES+=("（残りの $(( n - k + 1 )) 個はキャンセルしたため処理していません）")
      break
    fi
  done
  show_summary "ページの削除・抽出が終わりました。" "ページの削除・抽出ができませんでした。"
}

# pages_one <PDF> <何個目> <全部で何個>  → キャンセルされたら 1 を返す
pages_one() {
  local f=$1 name base msg r btn text dest kind_label suffix errmsg="" input=""
  local -a keep
  local -A sel
  local -i i k=$2 n=$3 out_pages
  name=$(display_name $f) base=$(out_base $f)
  log "pages: $f"
  prepare_input $f || { add_result error $name $FAIL; return 0 }
  while :; do
    msg=""
    [[ -n $errmsg ]] && msg+="【入力を確認してください】"$'\n'"$errmsg"$'\n\n'
    (( n > 1 )) && msg+="（$k / $n 個目）"
    msg+="「$name」は全 $PAGES ページです。"$'\n'
    msg+="削除または抽出するページの番号を入力してください。"$'\n\n'
    msg+="入力例：　3　　2,5-7　　10-（10 ページ目から最後まで）"$'\n'
    msg+="元のファイルはそのまま残ります。"
    r=$(ui_input "$msg" "$input" "キャンセル" "抽出" "削除") || { log "キャンセル"; return 1 }
    btn=${r%%$'\t'*} text=${r#*$'\t'}
    input=$text
    if ! parse_pages "$text" $PAGES; then errmsg=$FAIL; continue; fi
    if [[ $btn == 3 ]]; then
      sel=(); for i in $PAGES_SEL; do sel[$i]=1; done
      keep=(); for (( i = 1; i <= PAGES; i++ )); do [[ -n ${sel[$i]:-} ]] || keep+=($i); done
      if (( $#keep == 0 )); then errmsg="すべてのページを削除することはできません。"; continue; fi
      kind_label="削除" suffix=edited
    else
      keep=($PAGES_SEL) kind_label="抽出" suffix=extract
    fi
    break
  done
  if ! $QPDF --warning-exit-0 $WORK/in.pdf --pages . "$(to_ranges , $keep)" -- $WORK/out.pdf > $WORK/tool.log 2>&1; then
    log "qpdf failed:"; log_file $WORK/tool.log
    add_result error $name "ページの${kind_label}に失敗しました。"
    return 0
  fi
  out_pages=$($QPDF --warning-exit-0 --show-npages $WORK/out.pdf 2>/dev/null)
  if (( out_pages != $#keep )); then
    add_result error $name "結果のページ数が想定（$#keep）と合わないため、保存しませんでした。"
    return 0
  fi
  dest=$(place_file $WORK/out.pdf ${f:h} "${base}_$suffix" pdf) || { add_result error $name $FAIL; return 0 }
  add_result ok $name "$(to_ranges ', ' $PAGES_SEL) ページを${kind_label}しました（$PAGES → $out_pages ページ）。" "保存先：${dest:t}"
  return 0
}

# --- 動作環境の確認・テスト用 -----------------------------------------------------------
doctor() {
  local rc=0 wf
  print -r -- "FinderPDFTools $VERSION"
  print -r -- "  本体　　 : $SELF"
  if [[ -n $GS ]]; then print -r -- "  gs　　　 : $GS（$($GS --version 2>/dev/null)）"
  else print -r -- "  gs　　　 : 見つかりません（brew install ghostscript）"; rc=1; fi
  if [[ -n $QPDF ]]; then print -r -- "  qpdf　　 : $QPDF（$($QPDF --version 2>/dev/null | head -n 1)）"
  else print -r -- "  qpdf　　 : 見つかりません（brew install qpdf）"; rc=1; fi
  print -r -- "  記録　　 : $LOG_FILE"
  print -r -- "  クイックアクション:"
  for wf in $HOME/Library/Services/*.workflow(N); do
    grep -q FinderPDFTools-managed -- $wf/Contents/document.wflow 2>/dev/null && print -r -- "    $wf"
  done
  return $rc
}

check_applescript() {
  local name tmp=$(mktemp -d "${TMPDIR:-/tmp}/FinderPDFTools.XXXXXX") l rc=0
  local -a args
  for name in AS_MESSAGE AS_CHOOSE AS_INPUT; do
    args=(); for l in "${(@P)name}"; do args+=(-e $l); done
    if osacompile -o $tmp/$name.scpt $args 2>$tmp/err; then print -r -- "OK $name"
    else print -r -- "NG $name: $(<$tmp/err)"; rc=1; fi
  done
  rm -rf -- $tmp
  return $rc
}

cleanup() { [[ -n $WORK_ROOT ]] && rm -rf -- $WORK_ROOT; WORK_ROOT="" }

main() {
  local action=${1:-} a
  (( $# )) && shift
  case $action in
    (compress|image|pages)
      enable_test_mode_from_file "$@"
      init_log
      log "=== $action 開始（$# 個）version=$VERSION 起動時PATH=$ORIG_PATH 起動時LANG=$ORIG_LANG XPC=${XPC_SERVICE_NAME:-なし} TMPDIR=${TMPDIR:-なし}"
      if [[ -z $GS || -z $QPDF ]]; then
        log "依存なし gs=$GS qpdf=$QPDF"
        ui_message stop "必要なソフトが見つかりません。ターミナルで次のコマンドを実行してから、もう一度お試しください。"$'\n\n'"brew install ghostscript qpdf"
        return 0
      fi
      local -a files=()
      for a in "$@"; do [[ -n $a ]] && files+=(${a:a}); done
      if (( $#files == 0 )); then ui_message caution "PDFファイルが選ばれていません。"; return 0; fi
      if ! WORK_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/FinderPDFTools.XXXXXX"); then
        WORK_ROOT=""; ui_message stop "一時フォルダを作れませんでした。"; return 0
      fi
      WORK=$WORK_ROOT/work
      run_$action $files
      log "=== $action 終了（完了 $N_OK / 保存せず $N_SKIP / エラー $N_ERR）"
      return 0 ;;
    (doctor) doctor ;;
    (uninstall) exec /bin/zsh $APP_DIR/uninstall.zsh ;;
    (version) print -r -- $VERSION ;;
    (_parse-pages)   # テスト用: _parse-pages <入力> <総ページ数>
      if parse_pages "$1" "$2"; then print -r -- "OK ${PAGES_SEL[*]}"; else print -r -- "ERR $FAIL"; fi ;;
    (_check-applescript) check_applescript ;;
    (_test-mode-probe)   # テスト用: 制御ファイルでテストモードに切り替わるかを表示する
      enable_test_mode_from_file "$@"
      if test_mode; then print -r -- on; else print -r -- off; fi ;;
    (*)
      print -r -- "使い方: ${SELF:t} {compress|image|pages} PDF... | doctor | uninstall | version"
      return 2 ;;
  esac
}

trap 'cleanup; exit 130' INT TERM HUP
main "$@"
rc=$?
cleanup
exit $rc
__PDFTOOLS_ZSH__
}

# -----------------------------------------------------------------------------
# 自動テスト: selftest.zsh
# -----------------------------------------------------------------------------
SELFTEST_BODY=$(cat <<'__SELFTEST_ZSH__'
#!/bin/zsh
# =============================================================================
# FinderPDFTools 自動テスト
#   zsh selftest.zsh          テストを実行する（ダイアログは出さない）
#   zsh selftest.zsh --keep   テスト用の一時フォルダを消さずに残す
#
# ・テストは一時フォルダの中で、ここで作ったPDFだけを使う
# ・本体は、クイックアクションと同じ最小限の環境
#   （PATH=/usr/bin:/bin:/usr/sbin:/sbin、LANG なし）で動かす
# ・ダイアログの代わりに、回答を書いたファイルを本体に渡す（PDFTOOLS_TEST_ANSWERS）
#   回答の書き方: 選択肢は番号（例 1）、入力欄は「ボタン番号:入力」（例 3:2,5-7。2=抽出 3=削除）、
#   キャンセルは cancel
# ・最後に、インストール済みのワークフローを automator コマンドで実際に動かす
# =============================================================================
emulate -R zsh
setopt extended_glob pipe_fail
path=(/usr/bin /bin /usr/sbin /sbin /opt/homebrew/bin /usr/local/bin); export PATH
export LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8
#@CONFIG@
readonly PDFT=${0:A:h}/pdftools.zsh
GS=${commands[gs]:-} QPDF=${commands[qpdf]:-}
KEEP=0; [[ ${1:-} == --keep ]] && KEEP=1

integer PASS=0 NFAIL=0
typeset -a FAILED=()
ok() { print -r -- "  OK  $1"; (( PASS++ )) }
ng() { print -r -- "  NG  $1${2:+　← $2}"; (( NFAIL++ )); FAILED+=("$1") }
check() { local d=$1; shift; if "$@" >/dev/null 2>&1; then ok $d; else ng $d; fi }
not() { ! "$@" }
section() { print; print -r -- "■ $1" }

if [[ -z $GS || -z $QPDF ]]; then print "gs または qpdf が見つかりません。brew install ghostscript qpdf を実行してください。"; exit 1; fi
if [[ ! -f $PDFT ]]; then print -r -- "本体が見つかりません: $PDFT"; exit 1; fi

ROOT=$(mktemp -d "${${TMPDIR:-/tmp}%/}/FinderPDFTools-test.XXXXXX") || exit 1
ROOT=${ROOT:A}
CTL=${PDFT:h}/selftest-mode     # ワークフロー経由のテストで、本体に回答ファイルの場所を伝える制御ファイル
trap 'rm -f -- $CTL' EXIT INT TERM HUP
D="$ROOT/テスト フォルダ"      # 日本語とスペースを含むフォルダで試す
mkdir -p -- $D
LOG=$ROOT/pdftools.log
print -r -- "テスト用フォルダ: $ROOT"

# 本体が作る一時フォルダの置き場所（終了後に残っていないかを確かめる）
TMP_PLACES=(${TMPDIR:-/tmp} /tmp $(getconf DARWIN_USER_TEMP_DIR 2>/dev/null))
leftovers() { local -a l=(); local p; for p in ${(u)TMP_PLACES}; do l+=(${p%/}/FinderPDFTools.*(N/)); done; print -rl -- ${(u)l} }
LEFTOVERS_BEFORE=$(leftovers)

# クイックアクションと同じ最小限の環境変数（env -i で他はすべて消す）
MIN_ENV=(HOME=$HOME USER=$USER LOGNAME=${LOGNAME:-$USER} SHELL=/bin/zsh TMPDIR=${TMPDIR:-/tmp}
         PATH=/usr/bin:/bin:/usr/sbin:/sbin __CF_USER_TEXT_ENCODING=${__CF_USER_TEXT_ENCODING:-0x1F5:0x0:0x0}
         PDFTOOLS_TEST_ANSWERS=$ROOT/answers PDFTOOLS_TEST_TRANSCRIPT=$ROOT/transcript PDFTOOLS_LOG_FILE=$LOG)

set_answers() {
  if (( $# )); then print -rl -- "$@" > $ROOT/answers; else : > $ROOT/answers; fi
  : > $ROOT/transcript
}
# run_tool <回答>... -- <サブコマンド> <ファイル>...
run_tool() {
  local -a ans=(); while [[ $1 != -- ]]; do ans+=("$1"); shift; done; shift
  set_answers $ans
  env -i $MIN_ENV /bin/zsh $PDFT "$@" > $ROOT/out.txt 2>&1
  RC=$?
}
# run_workflow <回答>... -- <ワークフロー名> <ファイル>...   インストール済みのワークフローを automator で動かす
run_workflow() {
  local -a ans=(); while [[ $1 != -- ]]; do ans+=("$1"); shift; done; shift
  local wf="$SERVICES_DIR/$1.workflow"; shift
  set_answers $ans
  env -i $MIN_ENV /usr/bin/automator -i - $wf <<< "${(F)@}" > $ROOT/out.txt 2>&1
  RC=$?
}
has() { grep -qF -- "$1" $ROOT/transcript }                 # ダイアログに出た文に含まれるか
count_in() { grep -cF -- "$1" $ROOT/transcript }
labels() { $GS -q -dNOPAUSE -dBATCH -dSAFER -sDEVICE=txtwrite -sOutputFile=- "$1" 2>/dev/null | grep -oE 'PAGE-[0-9]+' | tr '\n' ' ' | sed 's/ $//' }
npages() { $QPDF --show-npages "$1" 2>/dev/null }
fsize() { stat -f %z "$1" }
pixels() { sips -g pixelWidth -g pixelHeight "$1" 2>/dev/null | awk '/pixel(Width|Height)/{printf "%s ", $2}' | sed 's/ $//' }
imgformat() { sips -g format "$1" 2>/dev/null | awk '/format:/{print $2}' }
nfiles() { local -a f=($D/*(N)); print $#f }
# ディレクトリに「バイト列まで同じ名前」があるか（APFS は正規化の違いを区別せずに開けるため、一覧で比べる）
exact_name_in() { local -a n=($1/*(N:t)); (( ${n[(Ie)$2]} )) }
sha() { shasum -a 256 < "$1" | cut -d' ' -f1 }
gt() { (( $1 > $2 )) }

# --- テスト用PDFを作る ------------------------------------------------------------------
section "テスト用PDFを作る"
mk_text() { # <出力> <ページ数>  各ページに「PAGE-n」と書いた 300x400pt のPDF
  $GS -q -dNOPAUSE -dBATCH -dSAFER -sDEVICE=pdfwrite -dDEVICEWIDTHPOINTS=300 -dDEVICEHEIGHTPOINTS=400 -dFIXEDMEDIA \
    -sOutputFile=$1 -c "/Helvetica findfont 36 scalefont setfont 1 1 $2 { /n exch def 40 200 moveto (PAGE-) show n 10 string cvs show showpage } for"
}
mk_photo() { # <出力> <ページ数>  600dpi のノイズ画像を貼ったPDF（どの画質でも縮小されるので小さくなる）
  head -c 1080000 /dev/urandom > $ROOT/noise.bin
  $GS -q -dNOPAUSE -dBATCH -dNOSAFER -sDEVICE=pdfwrite -dDEVICEWIDTHPOINTS=300 -dDEVICEHEIGHTPOINTS=400 -dFIXEDMEDIA \
    -dAutoFilterColorImages=false -dColorImageFilter=/FlateEncode -dDownsampleColorImages=false \
    -sOutputFile=$1 -c "/Helvetica findfont 24 scalefont setfont 1 1 $2 { /n exch def gsave 114 164 translate 72 72 scale 600 600 8 [600 0 0 -600 0 600] ($ROOT/noise.bin) (r) file false 3 colorimage grestore 40 60 moveto (PAGE-) show n 10 string cvs show showpage } for"
}
mk_photo $D/photo.pdf 2
mk_text $D/text10.pdf 10
mk_text $D/one.pdf 1
mk_text $D/many101.pdf 101
printf '%s\n' '%PDF-1.4' '1 0 obj <</Type/Catalog/Pages 2 0 R>> endobj' '2 0 obj <</Type/Pages/Kids[3 0 R]/Count 1>> endobj' \
  '3 0 obj <</Type/Page/Parent 2 0 R/MediaBox[0 0 200 200]/Contents 4 0 R>> endobj' '4 0 obj <</Length 18>> stream' \
  '10 10 100 100 re f' 'endstream endobj' 'trailer <</Root 1 0 R>>' '%%EOF' > $ROOT/raw.pdf
$QPDF --warning-exit-0 $ROOT/raw.pdf $D/tiny.pdf 2>/dev/null   # 手書きの最小PDF（相互参照表を qpdf に作らせる）
$QPDF --encrypt --user-password=secret --owner-password=owner --bits=256 -- $D/text10.pdf $D/locked.pdf
$QPDF --encrypt --user-password= --owner-password=owner --bits=256 --print=none --modify=none -- $D/photo.pdf $D/restricted.pdf
print -r -- "これはPDFではありません" > $D/broken.pdf
NFD_NAME=$'ガイド.pdf'                       # 「ガイド.pdf」の濁点を分けた形（Finder が渡す形）
NFC_OUT=$'ガイド_compressed.pdf'                   # 期待する出力名（濁点がまとまった形）
SYM=$'記号 a%b&c\'d"e$f`g!h#;[1]{2}(3)\\x.pdf'          # 記号を含む名前
cp $D/photo.pdf "$D/$NFD_NAME"; cp $D/photo.pdf "$D/$SYM"; cp $D/photo.pdf $D/-dash.pdf; cp $D/photo.pdf $D/UPPER.PDF
ORIGINALS=($D/*.(pdf|PDF)(N))
typeset -A SHA_BEFORE; for f in $ORIGINALS; do SHA_BEFORE[$f]=$(sha $f); done
check "テスト用PDFを ${#ORIGINALS} 個作れた" test ${#ORIGINALS} -eq 12
check "photo.pdf は 2 ページ・1 MB 以上" test "$(npages $D/photo.pdf)" = 2 -a $(fsize $D/photo.pdf) -gt 1000000
check "text10.pdf の各ページに PAGE-n が読める" test "$(labels $D/text10.pdf)" = "PAGE-1 PAGE-2 PAGE-3 PAGE-4 PAGE-5 PAGE-6 PAGE-7 PAGE-8 PAGE-9 PAGE-10"
check "locked.pdf はパスワードが必要" $QPDF --requires-password $D/locked.pdf

# --- 環境 ---------------------------------------------------------------------------
section "実行環境（クイックアクションと同じ最小限の PATH）"
run_tool -- doctor
check "最小限の PATH でも gs と qpdf が見つかる" test $RC -eq 0
check "AppleScript（ダイアログ 3 種）がコンパイルできる" env -i $MIN_ENV /bin/zsh $PDFT _check-applescript

# --- ページ番号の読み取り ---------------------------------------------------------------
section "ページ番号の読み取り"
pp() { # pp <入力> <総ページ数> <期待（OK ページ… / ERR 理由の一部）>
  run_tool -- _parse-pages "$1" "$2"
  local got=$(<$ROOT/out.txt)
  if [[ $3 == OK* && $got == "$3" ]] || [[ $3 == ERR* && $got == ERR*"${3#ERR }"* ]]; then ok "「$1」（全 $2）→ $got"
  else ng "「$1」（全 $2）" "期待: $3 / 実際: $got"; fi
}
pp "3" 10 "OK 3"
pp "2,5-7" 10 "OK 2 5 6 7"
pp "10-" 12 "OK 10 11 12"
pp "-3" 10 "OK 1 2 3"
pp "１、３〜５" 10 "OK 1 3 4 5"
pp "２ー４" 10 "OK 2 3 4"
pp "２～３，６" 10 "OK 2 3 6"
pp "2 5" 10 "OK 2 5"
pp " 7 - 9 , 1 " 10 "OK 1 7 8 9"
pp "5,3,5" 10 "OK 3 5"
pp "3-" 3 "OK 3"
pp "07" 10 "OK 7"
pp "0" 10 "ERR 1 から数えます"
pp "11" 10 "ERR 11 ページ目はありません"
pp "3-11" 10 "ERR 11 ページ目はありません"
pp "7-5" 10 "ERR 逆"
pp "abc" 10 "ERR 「abc」は読み取れません"
pp "1--3" 10 "ERR 読み取れません"
pp "" 10 "ERR 入力されていません"
pp "　" 10 "ERR 入力されていません"
pp "99999999" 10 "ERR ありません"

# --- 1. PDFを圧縮 -------------------------------------------------------------------------
section "PDFを圧縮"
run_tool 1 -- compress $D/photo.pdf
c1=$D/photo_compressed.pdf
check "標準: photo_compressed.pdf ができる" test -f $c1
check "標準: 元より小さい" gt $(fsize $D/photo.pdf) $(fsize $c1)
check "標準: ページ数が同じ（2）" test "$(npages $c1)" = 2
check "標準: 文字が残っている" test "$(labels $c1)" = "PAGE-1 PAGE-2"
check "標準: qpdf --check が通る" $QPDF --check $c1
check "標準: 結果にサイズと保存先を表示" has "保存先：photo_compressed.pdf"
check "標準: 見出しに画質を表示" has "標準・150dpi"
check "終了コード 0" test $RC -eq 0
sha_c1=$(sha $c1)
run_tool 2 -- compress $D/photo.pdf
c2="$D/photo_compressed (2).pdf"
check "同名があれば「(2)」を付ける" test -f $c2
check "既にあったファイルは上書きしない" test "$(sha $c1)" = $sha_c1
run_tool 3 -- compress $D/photo.pdf
c3="$D/photo_compressed (3).pdf"
check "最小: 「(3)」ができる" test -f $c3
check "画質の順にサイズが並ぶ（最小 < 標準 < 高画質）" eval '(( $(fsize $c3) < $(fsize $c1) && $(fsize $c1) < $(fsize $c2) ))'
run_tool 1 -- compress $D/tiny.pdf
check "小さくならないときは保存しない" test ! -e $D/tiny_compressed.pdf
check "小さくならないときは理由を表示" has "小さくならなかったため、保存しませんでした"
run_tool 1 -- compress "$D/$NFD_NAME" "$D/$SYM" $D/-dash.pdf $D/UPPER.PDF $D/restricted.pdf $D/locked.pdf $D/broken.pdf $D/missing.pdf
check "複数: 選択肢は 1 回だけ聞く" test "$(count_in '### choose')" = 1
check "濁点分解（NFD）の名前: 出力名は NFC" exact_name_in $D $NFC_OUT
check "記号を含む名前でも作れる" test -f "$D/${SYM:r}_compressed.pdf"
check "「-」で始まる名前でも作れる" test -f $D/-dash_compressed.pdf
check "拡張子が大文字（.PDF）でも作れる" test -f $D/UPPER_compressed.pdf
check "権限パスワードだけのPDFは処理できる" test -f $D/restricted_compressed.pdf
check "パスワード付き: 理由を表示" eval 'has "【エラー】locked.pdf" && has "パスワードで保護されたPDFは処理できません"'
check "パスワード付き: 何も作らない" test ! -e $D/locked_compressed.pdf
check "壊れたPDF: 理由を表示" has "PDFとして読み込めませんでした"
check "存在しないファイル: 理由を表示" has "ファイルが見つかりません"
check "一部失敗: 注意のアイコンで結果を出す" has "### message caution"
check "一部失敗でも終了コード 0" test $RC -eq 0
n0=$(nfiles)
run_tool cancel -- compress $D/photo.pdf
check "キャンセル: 何も作らない" test $(nfiles) -eq $n0
check "キャンセル: 結果のダイアログを出さない" not has "### message"
check "キャンセル: 終了コード 0" test $RC -eq 0

# --- 2. PDFを画像に変換 -------------------------------------------------------------------
section "PDFを画像に変換"
run_tool 1 -- image $D/one.pdf
check "PNG150・1 ページ: one.png ができる" test -f $D/one.png
check "PNG150: 大きさが 625x833（300x400pt を 150dpi）" test "$(pixels $D/one.png)" = "625 833"
check "PNG150: 形式が PNG" test "$(imgformat $D/one.png)" = png
run_tool 1 -- image $D/one.pdf
check "1 ページ: 同名があれば one (2).png" test -f "$D/one (2).png"
run_tool 4 -- image $D/text10.pdf
check "JPEG300・複数ページ: フォルダ text10_jpg ができる" test -d $D/text10_jpg
jl=($D/text10_jpg/*(N:t))
check "JPEG300: 10 枚、text10_01.jpg 〜 text10_10.jpg" test "${jl[*]}" = "text10_01.jpg text10_02.jpg text10_03.jpg text10_04.jpg text10_05.jpg text10_06.jpg text10_07.jpg text10_08.jpg text10_09.jpg text10_10.jpg"
check "JPEG300: 大きさが 1250x1667" test "$(pixels $D/text10_jpg/text10_01.jpg)" = "1250 1667"
check "JPEG300: 形式が JPEG" test "$(imgformat $D/text10_jpg/text10_01.jpg)" = jpeg
run_tool 1 -- image $D/text10.pdf
run_tool 1 -- image $D/text10.pdf
check "フォルダも同名があれば「text10_png (2)」" test -d "$D/text10_png (2)" -a -f "$D/text10_png (2)/text10_10.png"
run_tool 3 -- image $D/many101.pdf
ml=($D/many101_jpg/*.jpg(N))
check "101 ページ: 番号は 3 桁（_001 〜 _101）" test ${#ml} -eq 101 -a -f $D/many101_jpg/many101_001.jpg -a -f $D/many101_jpg/many101_101.jpg
run_tool 2 -- image "$D/$SYM"
check "記号を含む名前でもフォルダと画像ができる" test -f "$D/${SYM:r}_png/${SYM:r}_02.png"
run_tool 1 -- image $D/locked.pdf
check "パスワード付き: 理由を表示し、何も作らない" eval 'has "パスワードで保護" && test ! -e $D/locked.png'
n0=$(nfiles)
run_tool cancel -- image $D/one.pdf
check "キャンセル: 何も作らない" test $(nfiles) -eq $n0

# --- 3. PDFのページを削除・抽出 ------------------------------------------------------------
section "PDFのページを削除・抽出"
run_tool "3:2,5-7" -- pages $D/text10.pdf
check "削除「2,5-7」: text10_edited.pdf の中身が 1,3,4,8,9,10" test "$(labels $D/text10_edited.pdf)" = "PAGE-1 PAGE-3 PAGE-4 PAGE-8 PAGE-9 PAGE-10"
check "総ページ数を見せる" has "全 10 ページです"
check "結果に削除したページを表示" has "2, 5-7 ページを削除しました（10 → 6 ページ）"
run_tool "2:8〜" -- pages $D/text10.pdf
check "抽出「8〜」: text10_extract.pdf の中身が 8,9,10" test "$(labels $D/text10_extract.pdf)" = "PAGE-8 PAGE-9 PAGE-10"
run_tool "3:abc" "3:11" "3:２、４" -- pages $D/text10.pdf
check "入力ミスは理由を示して聞き直す（3 回目で成功）" test "$(count_in '### input')" = 3
check "理由: 読み取れない文字" has "「abc」は読み取れません"
check "理由: ないページ" has "11 ページ目はありません（このPDFは全 10 ページです）"
check "聞き直すとき前の入力を残す" has "初期値：abc"
check "全角「２、４」で削除できる" test "$(labels "$D/text10_edited (2).pdf")" = "PAGE-1 PAGE-3 PAGE-5 PAGE-6 PAGE-7 PAGE-8 PAGE-9 PAGE-10"
run_tool "3:1-10" cancel -- pages $D/text10.pdf
check "すべて削除は断る" has "すべてのページを削除することはできません"
check "すべて削除→キャンセル: 何も作らない" test ! -e "$D/text10_edited (3).pdf"
n0=$(nfiles)
run_tool cancel -- pages $D/text10.pdf
check "キャンセル: 何も作らない・結果を出さない" eval 'test $(nfiles) -eq $n0 && not has "### message"'
run_tool -- pages $D/locked.pdf
check "パスワード付き: 入力欄を出さずに理由を表示" eval 'has "パスワードで保護" && not has "### input"'
run_tool "2:1" cancel -- pages $D/text10.pdf $D/one.pdf $D/photo.pdf
check "複数: 1 個目を抽出" test "$(labels "$D/text10_extract (2).pdf")" = "PAGE-1"
check "複数: 何個目かを表示" has "（1 / 3 個目）"
check "複数: 途中でキャンセルしたら残りは処理しない" has "残りの 2 個はキャンセルしたため処理していません"
run_tool "3:1" -- pages "$D/$SYM"
check "記号を含む名前でも削除できる" test "$(labels "$D/${SYM:r}_edited.pdf")" = "PAGE-2"

# --- 4. ワークフロー（automator で実際に動かす） ----------------------------------------------
section "クイックアクションのワークフロー"
# pbs の一覧では ASCII 以外の文字が \U306e のような形で表示されるので、同じ形にして探す
pbs_escape() {
  local s=$1 c out=""
  for c in ${(s::)s}; do
    if (( #c < 128 )); then out+=$c; else out+=$(printf '\\U%04x' "'$c"); fi
  done
  print -r -- $out
}
DUMP=$(/System/Library/CoreServices/pbs -dump_pboard 2>/dev/null)
for name in $WF_NAMES; do
  wf="$SERVICES_DIR/$name.workflow"
  check "$name: インストールされている" test -f $wf/Contents/document.wflow -a -f $wf/Contents/Info.plist
  check "$name: plist の形式が正しい" plutil -lint $wf/Contents/Info.plist $wf/Contents/document.wflow
  check "$name: PDF を選んだときだけ表示する設定" eval 'test "$(plutil -extract NSServices.0.NSSendFileTypes.0 raw $wf/Contents/Info.plist)" = com.adobe.pdf'
  check "$name: macOS のサービス一覧に登録されている" eval '[[ $DUMP == *"NSBundlePath = \"$(pbs_escape $wf)\""* ]]'
done
W="$D/ワークフロー 確認"; mkdir -p -- $W
print -rl -- "root=$ROOT" "answers=$ROOT/answers" "transcript=$ROOT/transcript" "log=$LOG" > $CTL
# 本物のダイアログを出さないよう、テストモードに切り替わることを先に確かめる
probe=$(env -i HOME=$HOME PATH=/usr/bin:/bin:/usr/sbin:/sbin /bin/zsh $PDFT _test-mode-probe "$W/x.pdf")
probe_out=$(env -i HOME=$HOME PATH=/usr/bin:/bin:/usr/sbin:/sbin /bin/zsh $PDFT _test-mode-probe "$HOME/x.pdf")
check "制御ファイルで、テスト用フォルダの中のファイルだけテストモードになる" test "$probe $probe_out" = "on off"
if [[ $probe != on ]]; then
  ng "ワークフローのテストは、ダイアログが実際に出てしまうため実行しませんでした"
else
cp $D/photo.pdf "$W/写真 ガイド.pdf"; cp $D/photo.pdf "$W/$SYM"; cp $D/text10.pdf "$W/text10.pdf"; cp $D/one.pdf "$W/one.pdf"; cp $D/broken.pdf "$W/broken.pdf"
: > $LOG
run_workflow 1 -- "PDFを圧縮" "$W/写真 ガイド.pdf" "$W/$SYM"
check "圧縮: automator が 2 個の PDF を渡し、2 個とも作れる" eval 'test -f "$W/写真 ガイド_compressed.pdf" -a -f "$W/${SYM:r}_compressed.pdf"'
check "圧縮: Automator が濁点を分けて渡しても、出力名は NFC" exact_name_in $W $'写真 ガイド_compressed.pdf'
check "圧縮: automator の終了コード 0" test $RC -eq 0
check "圧縮: Automator の実行環境（最小限の PATH・LANG なし）で動いた（記録で確認）" \
  grep -q '起動時PATH=/usr/bin:/bin:/usr/sbin:/sbin 起動時LANG=（未設定）' $LOG
run_workflow 2 -- "PDFを画像に変換" "$W/one.pdf"
check "画像: one.png ができる" test -f "$W/one.png"
run_workflow "2:2" -- "PDFのページを削除・抽出" "$W/text10.pdf"
check "ページ: 2 ページ目を抽出できる" test "$(labels "$W/text10_extract.pdf")" = "PAGE-2"
run_workflow 1 -- "PDFを圧縮" "$W/broken.pdf"
check "エラーでも automator の終了コード 0（Automator のエラー画面を出さない）" eval 'test $RC -eq 0 && has "PDFとして読み込めませんでした"'
fi
rm -f -- $CTL

# --- 5. 後始末 ---------------------------------------------------------------------------
section "元のファイルと後始末"
changed=0; for f in $ORIGINALS; do [[ $(sha $f) == $SHA_BEFORE[$f] ]] || { changed=1; print -r -- "    変わった: $f"; }; done
check "元のPDF ${#ORIGINALS} 個が 1 バイトも変わっていない" test $changed -eq 0
check "一時フォルダが残っていない" test "$(leftovers)" = "$LEFTOVERS_BEFORE"

print
if (( NFAIL == 0 )); then
  print -r -- "結果: すべて合格（$PASS 件）"
  (( KEEP )) || rm -rf -- $ROOT
  exit 0
else
  print -r -- "結果: 不合格 $NFAIL 件 / 合格 $PASS 件"
  print -rl -- "  不合格: "${^FAILED}
  print -r -- "調べるためにテスト用フォルダを残しました: $ROOT"
  exit 1
fi
__SELFTEST_ZSH__
)

# -----------------------------------------------------------------------------
# アンインストーラ: uninstall.zsh
# -----------------------------------------------------------------------------
UNINSTALL_BODY=$(cat <<'__UNINSTALL_ZSH__'
#!/bin/zsh
# Finder PDF ツールのアンインストール
#   このツールが作ったクイックアクション（目印のあるもの）と本体・記録ファイルを消します。
#   ~/Library/Services にある他のワークフローには触れません。
emulate -R zsh
#@CONFIG@
print "Finder PDF ツールをアンインストールします。"
for name in $WF_NAMES; do
  wf="$SERVICES_DIR/$name.workflow"
  [[ -e $wf ]] || continue
  if grep -q -- $MARKER $wf/Contents/document.wflow 2>/dev/null; then
    rm -rf -- $wf && print -r -- "  削除しました: $wf"
  else
    print -r -- "  残しました（このツールが作ったものではありません）: $wf"
  fi
done
[[ -d $APP_DIR ]] && rm -rf -- $APP_DIR && print -r -- "  削除しました: $APP_DIR"
for f in $HOME/Library/Logs/FinderPDFTools.log(|.1)(N); do rm -f -- $f && print -r -- "  削除しました: $f"; done
${FINDER_PDF_TOOLS_PBS:-/System/Library/CoreServices/pbs} -update 2>/dev/null   # サービス一覧を読み直させる
print "アンインストールが終わりました。"
print "ghostscript と qpdf は残してあります。不要なら: brew uninstall ghostscript qpdf"
__UNINSTALL_ZSH__
)

# 本文の「#@CONFIG@」の行を、インストーラの設定（名前の一覧など）に置き換えて書き出す
write_with_config() { # <出力先> <本文>
  local config
  config=$(typeset -p APP_DIR SERVICES_DIR MARKER WF_NAMES)
  print -r -- "${2/\#@CONFIG@/$config}" > $1
}

# -----------------------------------------------------------------------------
# ワークフローの生成
# -----------------------------------------------------------------------------
xml_escape() { local s=$1; s=${s//&/&amp;}; s=${s//</&lt;}; s=${s//>/&gt;}; print -r -- $s }

# ワークフローの「シェルスクリプトを実行」に入れるコマンド。本体を呼ぶだけにする。
# 本体が見つからない・途中で落ちたときだけ、ここで日本語のダイアログを出す
workflow_command() { # <サブコマンド>
  cat <<EOF
# $MARKER : Finder PDF ツールのインストーラが作ったワークフローです。
# 処理の本体は ~/Library/Application Support/FinderPDFTools/pdftools.zsh にあります。
/bin/zsh "\$HOME/Library/Application Support/FinderPDFTools/pdftools.zsh" $1 "\$@" || /usr/bin/osascript -e 'on run argv' -e 'activate' -e 'display dialog (item 2 of argv) with title (item 1 of argv) buttons {"OK"} default button 1 with icon stop' -e 'end run' "PDFツール" "PDFツールが途中で止まりました。インストーラをもう一度実行してから、やり直してください。記録ファイル：~/Library/Logs/FinderPDFTools.log" >/dev/null 2>&1
exit 0
EOF
}

make_workflow() { # <名前> <サブコマンド> <出力先.workflow>
  local name=$1 action=$2 out=$3 cmd
  cmd=$(xml_escape "$(workflow_command $action)")
  mkdir -p -- $out/Contents || return 1
  cat > $out/Contents/Info.plist <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>NSServices</key>
	<array>
		<dict>
			<key>NSBackgroundColorName</key>
			<string>background</string>
			<key>NSIconName</key>
			<string>NSActionTemplate</string>
			<key>NSMenuItem</key>
			<dict>
				<key>default</key>
				<string>$(xml_escape $name)</string>
			</dict>
			<key>NSMessage</key>
			<string>runWorkflowAsService</string>
			<key>NSRequiredContext</key>
			<dict>
				<key>NSApplicationIdentifier</key>
				<string>com.apple.finder</string>
			</dict>
			<key>NSSendFileTypes</key>
			<array>
				<string>com.adobe.pdf</string>
			</array>
		</dict>
	</array>
</dict>
</plist>
EOF
  cat > $out/Contents/document.wflow <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>AMApplicationBuild</key>
	<string>534</string>
	<key>AMApplicationVersion</key>
	<string>2.10</string>
	<key>AMDocumentVersion</key>
	<string>2</string>
	<key>actions</key>
	<array>
		<dict>
			<key>action</key>
			<dict>
				<key>AMAccepts</key>
				<dict>
					<key>Container</key>
					<string>List</string>
					<key>Optional</key>
					<true/>
					<key>Types</key>
					<array>
						<string>com.apple.cocoa.string</string>
					</array>
				</dict>
				<key>AMActionVersion</key>
				<string>2.0.3</string>
				<key>AMApplication</key>
				<array>
					<string>Automator</string>
				</array>
				<key>AMParameterProperties</key>
				<dict>
					<key>COMMAND_STRING</key>
					<dict/>
					<key>CheckedForUserDefaultShell</key>
					<dict/>
					<key>inputMethod</key>
					<dict/>
					<key>shell</key>
					<dict/>
					<key>source</key>
					<dict/>
				</dict>
				<key>AMProvides</key>
				<dict>
					<key>Container</key>
					<string>List</string>
					<key>Types</key>
					<array>
						<string>com.apple.cocoa.string</string>
					</array>
				</dict>
				<key>ActionBundlePath</key>
				<string>/System/Library/Automator/Run Shell Script.action</string>
				<key>ActionName</key>
				<string>Run Shell Script</string>
				<key>ActionParameters</key>
				<dict>
					<key>COMMAND_STRING</key>
					<string>$cmd</string>
					<key>CheckedForUserDefaultShell</key>
					<true/>
					<key>inputMethod</key>
					<integer>1</integer>
					<key>shell</key>
					<string>/bin/zsh</string>
					<key>source</key>
					<string></string>
				</dict>
				<key>BundleIdentifier</key>
				<string>com.apple.RunShellScript</string>
				<key>CFBundleVersion</key>
				<string>2.0.3</string>
				<key>CanShowSelectedItemsWhenRun</key>
				<false/>
				<key>CanShowWhenRun</key>
				<true/>
				<key>Category</key>
				<array>
					<string>AMCategoryUtilities</string>
				</array>
				<key>Class Name</key>
				<string>RunShellScriptAction</string>
				<key>InputUUID</key>
				<string>$(uuidgen)</string>
				<key>Keywords</key>
				<array>
					<string>Shell</string>
					<string>Script</string>
					<string>Command</string>
					<string>Run</string>
					<string>Unix</string>
				</array>
				<key>OutputUUID</key>
				<string>$(uuidgen)</string>
				<key>UUID</key>
				<string>$(uuidgen)</string>
				<key>UnlocalizedApplications</key>
				<array>
					<string>Automator</string>
				</array>
				<key>arguments</key>
				<dict>
					<key>0</key>
					<dict>
						<key>default value</key>
						<integer>0</integer>
						<key>name</key>
						<string>inputMethod</string>
						<key>required</key>
						<string>0</string>
						<key>type</key>
						<string>0</string>
						<key>uuid</key>
						<string>0</string>
					</dict>
					<key>1</key>
					<dict>
						<key>default value</key>
						<false/>
						<key>name</key>
						<string>CheckedForUserDefaultShell</string>
						<key>required</key>
						<string>0</string>
						<key>type</key>
						<string>0</string>
						<key>uuid</key>
						<string>1</string>
					</dict>
					<key>2</key>
					<dict>
						<key>default value</key>
						<string></string>
						<key>name</key>
						<string>source</string>
						<key>required</key>
						<string>0</string>
						<key>type</key>
						<string>0</string>
						<key>uuid</key>
						<string>2</string>
					</dict>
					<key>3</key>
					<dict>
						<key>default value</key>
						<string></string>
						<key>name</key>
						<string>COMMAND_STRING</string>
						<key>required</key>
						<string>0</string>
						<key>type</key>
						<string>0</string>
						<key>uuid</key>
						<string>3</string>
					</dict>
					<key>4</key>
					<dict>
						<key>default value</key>
						<string>/bin/sh</string>
						<key>name</key>
						<string>shell</string>
						<key>required</key>
						<string>0</string>
						<key>type</key>
						<string>0</string>
						<key>uuid</key>
						<string>4</string>
					</dict>
				</dict>
				<key>conversionLabel</key>
				<integer>0</integer>
				<key>isViewVisible</key>
				<integer>1</integer>
				<key>location</key>
				<string>309.000000:305.000000</string>
				<key>nibPath</key>
				<string>/System/Library/Automator/Run Shell Script.action/Contents/Resources/Base.lproj/main.nib</string>
			</dict>
			<key>isViewVisible</key>
			<integer>1</integer>
		</dict>
	</array>
	<key>connectors</key>
	<dict/>
	<key>workflowMetaData</key>
	<dict>
		<key>applicationBundleID</key>
		<string>com.apple.finder</string>
		<key>applicationBundleIDsByPath</key>
		<dict>
			<key>/System/Library/CoreServices/Finder.app</key>
			<string>com.apple.finder</string>
		</dict>
		<key>applicationPath</key>
		<string>/System/Library/CoreServices/Finder.app</string>
		<key>applicationPaths</key>
		<array>
			<string>/System/Library/CoreServices/Finder.app</string>
		</array>
		<key>inputTypeIdentifier</key>
		<string>com.apple.Automator.fileSystemObject.PDF</string>
		<key>outputTypeIdentifier</key>
		<string>com.apple.Automator.nothing</string>
		<key>presentationMode</key>
		<integer>15</integer>
		<key>processesInput</key>
		<false/>
		<key>serviceApplicationBundleID</key>
		<string>com.apple.finder</string>
		<key>serviceApplicationPath</key>
		<string>/System/Library/CoreServices/Finder.app</string>
		<key>serviceInputTypeIdentifier</key>
		<string>com.apple.Automator.fileSystemObject.PDF</string>
		<key>serviceOutputTypeIdentifier</key>
		<string>com.apple.Automator.nothing</string>
		<key>serviceProcessesInput</key>
		<false/>
		<key>systemImageName</key>
		<string>NSActionTemplate</string>
		<key>useAutomaticInputType</key>
		<false/>
		<key>workflowTypeIdentifier</key>
		<string>com.apple.Automator.servicesMenu</string>
	</dict>
</dict>
</plist>
EOF
  plutil -lint -s $out/Contents/Info.plist $out/Contents/document.wflow
}

# -----------------------------------------------------------------------------
# インストール・アンインストール
# -----------------------------------------------------------------------------
die() { print -r -- "エラー: $*" >&2; exit 1 }

do_install() {
  local name wf tmp i d gs="" qpdf=""
  local -a conflicts=()
  print "Finder PDF ツールをインストールします。"
  [[ $(uname -s) == Darwin ]] || die "このインストーラは macOS 専用です。"

  # 1. 依存（Homebrew の ghostscript と qpdf）。勝手には入れず、無ければ手順を示して止める
  for d in /opt/homebrew/bin /usr/local/bin; do
    [[ -z $gs && -x $d/gs ]] && gs=$d/gs
    [[ -z $qpdf && -x $d/qpdf ]] && qpdf=$d/qpdf
  done
  if [[ -z $gs || -z $qpdf ]]; then
    local -a missing=()
    [[ -z $gs ]] && missing+=(ghostscript)
    [[ -z $qpdf ]] && missing+=(qpdf)
    print -r -- ""
    print -r -- "必要なソフトが入っていません: ${missing[*]}"
    print -r -- "ターミナルで次を実行してから、もう一度このインストーラを実行してください:"
    print -r -- "  brew install ghostscript qpdf"
    print -r -- "（Homebrew が無い場合は https://brew.sh の手順で先に入れてください）"
    exit 1
  fi
  print -r -- "  ghostscript: $gs（$($gs --version)）"
  print -r -- "  qpdf       : $qpdf（$($qpdf --version | head -n 1)）"

  # 2. 同じ名前のワークフローが、このツール以外のものとして既にあれば止める（他のものには触れない）
  for name in $WF_NAMES; do
    wf="$SERVICES_DIR/$name.workflow"
    if [[ -e $wf ]] && ! grep -q -- $MARKER $wf/Contents/document.wflow 2>/dev/null; then conflicts+=($wf); fi
  done
  if (( $#conflicts )); then
    print -r -- "次のワークフローが既にあり、このツールが作ったものではないため、中止しました:"
    print -rl -- "  "${^conflicts}
    print -r -- "名前を変えるか別の場所へ移してから、もう一度実行してください。"
    exit 1
  fi

  # 3. 本体・自動テスト・アンインストーラを書き出す
  mkdir -p -- $APP_DIR || die "フォルダを作れません: $APP_DIR"
  write_pdftools $APP_DIR/pdftools.zsh
  write_with_config $APP_DIR/selftest.zsh "$SELFTEST_BODY"
  write_with_config $APP_DIR/uninstall.zsh "$UNINSTALL_BODY"
  chmod 755 $APP_DIR/pdftools.zsh $APP_DIR/selftest.zsh $APP_DIR/uninstall.zsh
  for f in $APP_DIR/{pdftools,selftest,uninstall}.zsh; do
    /bin/zsh -n $f || die "書き出したスクリプトに文法の誤りがあります: $f"
  done
  print -r -- "  本体を置きました: $APP_DIR"

  # 4. ワークフローを作る（一時フォルダで作ってから、このツールの古いものと入れ替える）
  mkdir -p -- $SERVICES_DIR
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/FinderPDFTools-install.XXXXXX") || die "一時フォルダを作れません。"
  for (( i = 1; i <= $#WF_NAMES; i++ )); do
    name=$WF_NAMES[i] wf="$SERVICES_DIR/$name.workflow"
    make_workflow $name $WF_ACTIONS[i] "$tmp/$name.workflow" || { rm -rf -- $tmp; die "ワークフローを作れませんでした: $name"; }
    rm -rf -- $wf
    mv -- "$tmp/$name.workflow" $wf || { rm -rf -- $tmp; die "ワークフローを置けませんでした: $wf"; }
    print -r -- "  クイックアクションを置きました: $wf"
  done
  rm -rf -- $tmp

  # 5. macOS にサービス（クイックアクション）の一覧を読み直させる
  #    （FINDER_PDF_TOOLS_PBS はインストーラのテストで、本物の一覧を書き換えないための差し替え口）
  ${FINDER_PDF_TOOLS_PBS:-/System/Library/CoreServices/pbs} -update 2>/dev/null

  print ""
  /bin/zsh $APP_DIR/pdftools.zsh doctor
  print ""
  print "インストールが終わりました。"
  print "Finder で PDF を右クリック →「クイックアクション」から使えます。"
  print "メニューに出ないときは、Finder を再起動してください（option キーを押しながら Dock の Finder を右クリック →「再度開く」）。"
  print ""
  print -r -- "自動テスト      : zsh \"$INSTALLER\" --selftest"
  print -r -- "アンインストール: zsh \"$INSTALLER\" --uninstall"
  print -r -- "（インストーラを消した後のアンインストール: zsh ~/Library/Application\\ Support/FinderPDFTools/uninstall.zsh）"
}

case ${1:-} in
  ("")           do_install ;;
  (--uninstall)  if [[ -f $APP_DIR/uninstall.zsh ]]; then exec /bin/zsh $APP_DIR/uninstall.zsh
                 else tmpu=$(mktemp "${TMPDIR:-/tmp}/FinderPDFTools-uninstall.XXXXXX"); write_with_config $tmpu "$UNINSTALL_BODY"; /bin/zsh $tmpu; rc=$?; rm -f -- $tmpu; exit $rc; fi ;;
  (--selftest)   [[ -f $APP_DIR/selftest.zsh ]] || die "まだインストールされていません。先に引数なしで実行してください。"
                 shift; exec /bin/zsh $APP_DIR/selftest.zsh "$@" ;;
  (-h|--help)    sed -n '2,20p' $INSTALLER | sed 's/^# \{0,1\}//' ;;
  (*)            die "知らないオプションです: $1（--help で使い方を表示）" ;;
esac
