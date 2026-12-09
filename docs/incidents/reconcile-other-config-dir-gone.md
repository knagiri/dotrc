# 別 config dir の環境から走った reconcile が、生きている session を一括で gone にした

## 経緯

claude-queue の reconcile は、台帳で running の行のうち `claude agents --json` の一覧に居ないものを
gone にする。一覧は実行環境の config dir（`$CLAUDE_CONFIG_DIR`、無ければ `~/.claude`）の session しか
載せないが、台帳は config dir を問わず 1 つである。この食い違いは「台帳の全 session が同じ config dir で
動いている前提」としてコメントに書かれているだけで、守る仕組みが無かった。

`CLAUDE_CONFIG_DIR` が既定と異なる環境（tmux session の環境を継承した picker の popup）から picker を
開いたところ、一覧前の reconcile が、既定の config dir で生きている interactive / background session
十数件を一度に gone にした。逆向きに、既定の config dir で走る systemd の定期 reconcile は、別 config dir
側の session を毎回閉じ続けていた。

被害は gone の表示にとどまらなかった。PR 監視は台帳の gone を信じて、監視先の session を
`claude --bg --resume` で起こす。対象の background session は実際には生きていたので、resume は同じ
session の fork を作った。

## 判断

reconcile が閉じる対象を、transcript の path が一覧の config dir 配下にある行に限った。別の config dir の
行と、transcript の path が無い行は、一覧に居なくても閉じない。その一覧ではどちらとも判定できないため
である。別 config dir の行は、その config dir の環境から走った reconcile が閉じる。path の無い行は
reconcile では閉じず、`SessionEnd`・`ForcedEnd`・休眠でだけ閉じる（hook の upsert は COALESCE で path を
保持するので、影響は `transcript_path` を記録する前の版の hook で作られ、その後一度も path 付きの hook を
受けていない行に限られる）。休眠が対象にするのは一覧に idle として載る生きた session だけなので、その行の
プロセスが `SessionEnd` を出さずに死ぬと（SIGKILL 等）、同じ pane で `ForcedEnd` が起きない限り running の
まま残る。

前提をコメントで書くのではなく判定の側に入れたのは、どの環境から reconcile が走るか（picker・定期実行・
手動）を呼び出し側で揃え続けることはできないためである。PR 監視が生きている session を resume した件は
別の修正で扱う。
