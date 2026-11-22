#!/bin/zsh
# =============================================================================
# インストーラ自体のテスト
#   zsh tests/installer-test.zsh
#
# 偽の HOME（一時フォルダ）でインストーラを動かすので、本物の ~/Library には触れない。
# macOS のサービス一覧（pbs）も書き換えないよう、FINDER_PDF_TOOLS_PBS で /usr/bin/true に差し替える。
# 確かめること:
#   ・同じ名前の「他人の」ワークフローがあれば、インストールを中止し、それに触れない
#   ・インストールで本体 3 ファイルとワークフロー 3 つができ、他のワークフローは変わらない
#   ・もう一度実行すると上書き更新できる
#   ・アンインストールで、このツールのものだけが消える
#   ・sh / bash から起動しても zsh で動く
# =============================================================================
emulate -R zsh
setopt extended_glob
readonly INST=${0:A:h:h}/install-finder-pdf-tools.sh
H=$(mktemp -d "${${TMPDIR:-/tmp}%/}/FinderPDFTools-insttest.XXXXXX") || exit 1
H=${H:A}
SV="$H/Library/Services" AP="$H/Library/Application Support/FinderPDFTools"
integer PASS=0 NFAIL=0
ok() { print -r -- "  OK  $1"; (( PASS++ )) }
ng() { print -r -- "  NG  $1"; (( NFAIL++ )) }
check() { local d=$1; shift; if "$@" >/dev/null 2>&1; then ok $d; else ng $d; fi }
inst() { env HOME=$H FINDER_PDF_TOOLS_PBS=/usr/bin/true "$@" > $H/out.txt 2>&1; RC=$? }
fingerprint() { find $SV -type f -path '*他人*' -exec shasum {} + | sort }

print -r -- "偽の HOME: $H"
mkdir -p "$SV/他人のワークフロー.workflow/Contents" "$SV/PDFを圧縮.workflow/Contents"
print -r -- "foreign" > "$SV/他人のワークフロー.workflow/Contents/document.wflow"
print -r -- "foreign-same-name" > "$SV/PDFを圧縮.workflow/Contents/document.wflow"
FP=$(fingerprint)

inst /bin/zsh $INST
check "同名の他人のワークフローがあると中止する（終了コード 1）" test $RC -eq 1
check "中止の理由を表示する" grep -q "このツールが作ったものではないため、中止しました" $H/out.txt
check "同名の他人のワークフローに触れない" test "$(<"$SV/PDFを圧縮.workflow/Contents/document.wflow")" = foreign-same-name
check "中止したときは本体も置かない" test ! -e $AP

rm -rf -- "$SV/PDFを圧縮.workflow"
inst /bin/zsh $INST
check "インストールできる（終了コード 0）" test $RC -eq 0
check "本体・自動テスト・アンインストーラを置く" test -x $AP/pdftools.zsh -a -x $AP/selftest.zsh -a -x $AP/uninstall.zsh
for n in "PDFを圧縮" "PDFを画像に変換" "PDFのページを削除・抽出"; do
  check "ワークフロー「$n」を置く" plutil -lint "$SV/$n.workflow/Contents/Info.plist" "$SV/$n.workflow/Contents/document.wflow"
  check "「$n」は本体を呼ぶ" grep -q 'FinderPDFTools/pdftools.zsh' "$SV/$n.workflow/Contents/document.wflow"
done
check "他のワークフローは変わらない" test "$(fingerprint)" = "$FP"
check "インストール後の案内にインストーラの場所を出す" grep -qF -- "$INST\" --selftest" $H/out.txt

inst /bin/zsh $INST
check "もう一度実行すると上書き更新できる" test $RC -eq 0

inst /bin/sh $INST --help
check "sh から起動しても動く" test $RC -eq 0
inst /bin/bash $INST --help
check "bash から起動しても動く" test $RC -eq 0

inst /bin/zsh $INST --uninstall
check "アンインストールできる（終了コード 0）" test $RC -eq 0
check "このツールのワークフローを消す" eval 'test -z "$(print -l $SV/PDF*.workflow(N))"'
check "本体を消す" test ! -e $AP
check "他のワークフローは残る" test "$(fingerprint)" = "$FP"

print
if (( NFAIL == 0 )); then
  print -r -- "結果: すべて合格（$PASS 件）"; rm -rf -- $H; exit 0
else
  print -r -- "結果: 不合格 $NFAIL 件 / 合格 $PASS 件（調べるために残しました: $H）"; exit 1
fi
