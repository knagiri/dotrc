# 詰める段のために session が worktree へ移ろうとし、委譲で足りた

## 経緯

別 repo の session が、設計判断の記録 doc（ADR）を書く段に入った。当時の `session-scope.md` §5
「移り方の優先順位」の 2 は、「ユーザーと対話しながら詰める段（designdoc の下書きとレビュー等）」
に限り `claude-worktree <name> -b <branch>`（add-only）で worktree を作り、ユーザーに `/cd` を
頼んで session 自身が移る、としていた。session はこれに従い、add-only の worktree を作って
`/cd` を頼んだ。

ユーザーは「その doc も委譲して書かせてほしい」と返した。session はこの時点で、main checkout の
まま read-only の会話で論点を詰め終えていた。合意した決定・不採用案・doc の粒度を委譲プロンプトに
畳んで `delegate-to-worktree` で委譲し、委譲先が doc を書き、PR の review を収束させた。

「詰める」は commit を伴わない main checkout での会話で足りており、session が worktree へ移る段は
要らなかった。ユーザーの評価は「詰めてから委譲する方が素直なので、選択肢として提示しない方が
よい」だった。

## 観測

会話上の判断の誤りであり、コマンドの実行結果として観測したものは無い。

## 一般化した失敗の型

詰める段（論点の合意・下書きのレビュー）は commit を伴わないので、main checkout のまま会話として
行える。これを「worktree へ移る理由」として rule に置くと、session が担い手のまま worktree と
branch を抱え、委譲先の review→merge 経路から外れる。選択肢として提示されるだけで、委譲で足りる
作業に余分な移動と `/cd` の往復が挟まる。

## 直し方

`session-scope.md` §5 を、例外の少ない一本の流れに書き直した。commit を伴う変更は WHAT/HOW を
その場（main checkout でも可）で会話として詰め、確定したら `delegate-to-worktree` で委譲する。
詰める段の下書きはチャットか scratchpad に置き、main checkout に未 commit のファイルを残さない。
add-only + `/cd` で session 自身が移るのは、ユーザーがこの session を担い手に明示指定したとき
だけにした（会話の流れから推測しない）。担い手と場所の区別、main に差分が載った後の patch +
`--seed` の手順は残した。

## 反映先

- `dot/claude/rules/session-scope.md` §5「main working tree での変更は既定で委譲する」
- `bin/claude-hook-main-branch-guard` のブランチ作成時の停止理由（`hint_branch`）と
  `test/claude-hook-main-branch-guard.test.sh` の対応する検査
