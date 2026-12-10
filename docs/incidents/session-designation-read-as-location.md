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
ブランチを切る前・編集を始める前に §1 で判定させる。担い手と場所を区別し、場所の例外は main
checkout での作業を明示した指示だけとする。worktree への移り方は、WHAT/HOW が確定していれば
`delegate-to-worktree`（main に差分が載った後も patch を `--seed` で渡す）、対話で詰める段に
限り add-only + `/cd` とし、詰め終わったら委譲へ切り替える。

## 反映先

- `dot/claude/rules/session-scope.md` §5「main working tree での変更は既定で委譲する」
