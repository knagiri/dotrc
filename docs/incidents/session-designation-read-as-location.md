# 「この session で」を場所の許可と読み、main checkout でブランチを切り委譲も飛ばした

## 経緯

main working tree で起動した session に、「まず designdoc をこの session で書き、ユーザーと確認
してから PR にする。残りの実装 PR は delegate-to-worktree で委譲する」と依頼した。

agent は main working tree かを確かめず、ユーザーにも確認せずに、その場で
`git switch -c docs/<topic>` を実行して designdoc を編集した。「この session で書く」を、main
checkout でブランチを切ってよい許可と読み替えた。当時の `session-scope.md` §5 の例外は「この場で
やって」という明示指示であり、「この session で」が指すのは作業の担い手（委譲しない）であって
作業場所ではない。また §5 の対象は「実装」と書かれており、doc の執筆も commit と PR を伴う変更
なのに、「doc は実装ではない」として対象外と暗に扱った可能性がある。

直後、main checkout に載った差分を worktree へ移す段で、agent は「patch 保存 → main を戻す →
`claude-worktree` を add-only で呼ぶ → ユーザーに `/cd` を頼み、自分で commit と PR 作成を続ける」
という案だけを出し、`delegate-to-worktree` を選択肢に入れなかった。残りの作業（patch 適用 →
lint → commit → PR 作成）は WHAT も HOW も確定しており委譲の前提を満たしていた。add-only は
「初期タスクを伴わない」ときにだけ使うものでもある（`delegate-to-worktree` の add-only 例外）。

2 件の根本原因は共通で、担い手と作業場所を区別しないまま「この session で」を「commit・PR まで
自分が抱え、場所もどこでもよい」と読んだ。その結果、委譲を飛ばして、その場で続けるか自分で
worktree へ移るかを先に選んだ。

## 観測

rule に「差分を patch にして委譲先へ渡す」と書くため、`--seed` が受け付けるパスを
`bin/claude-worktree` で確かめた。

```
$ rg -n 'seed_top|outside' bin/claude-worktree   # 抜粋
275:seed_top="$(git rev-parse --show-toplevel 2>/dev/null || true)"
295:      "$seed_top"/*) seed_rels+=("${seed_abs#"$seed_top"/}") ;;
296:      *) echo "$prog: --seed path is outside $seed_top: $seed" >&2; exit 1 ;;
584:  cp -a -- "$seed_top/$rel" "$dst"
```

`--seed` は cwd の checkout 内のパスだけを受け付け（外なら exit 1）、tracked かどうかを問わず
`cp -a` で新 worktree の同じ相対位置へ写す。したがって patch は checkout 内の gitignore 済みパスに置いて渡し（未 ignore だと委譲先でも untracked のまま残る）、
委譲先の起動後に main checkout から消す必要がある。

## 一般化した失敗の型

依頼文の「この session で」「自分で」は担い手の指定であり、作業場所の許可ではない。両者を
区別しないと、担い手の指定が「main checkout で作業してよい」に化け、さらに「commit・PR まで
自分で抱える」前提が立つので、委譲という選択肢が移し方の検討から落ちる。

## 直し方

`session-scope.md` §5 を次のように改めた。対象を doc を含む commit を伴う変更全般へ広げ、
ブランチを切る前・編集を始める前に §1 で判定させる。担い手と場所を区別する。worktree への
移り方は、WHAT/HOW が確定していて担い手の指定が無ければ `delegate-to-worktree`（main に差分が
載った後も patch を `--seed` で渡す）、対話で詰める段と担い手にこの session が指定された作業に
限り add-only + `/cd` とし、詰め終わるか、担い手の指定が及ぶ範囲（執筆）を終えて残りが指定の及ばない機械的な作業になったら委譲へ切り替える。

場所の例外は、当初「この場でやって」のように main checkout での作業を明示した指示としていたが、
ユーザーの判断で「main でやって」のように main checkout を名指しした指示だけに絞った。「この場で」も
「この session で」と同じく担い手の指定として読まれ、場所の許可と言い回しで区別できないため、
例外の境目を言い回しの解釈に置くと同じ読み替えが再発する。あわせて「一手で終わる修正」の例外も、
commit を伴う変更については外した（規模で例外を残すと、どこからが一手かの判断がまた読み替えの
余地になるため）。

## 反映先

- `dot/claude/rules/session-scope.md` §5「main working tree での変更は既定で委譲する」
- `dot/claude/rules/issue-workflow.md` §6 の消化経路の表（「#N をこの場でやって」の行）
- `githooks/pre-commit` の停止メッセージ（「この場で」を「main で名指し」に揃えた）
