# 委譲プロンプトの一般的な禁止事項が修正役へ転記され、正規の reply・resolve が止まった

## 経緯

委譲元が委譲プロンプトの `## 禁止事項` に、タスクに固有でない一般的な禁止として「PR や issue に
コメント・review を投稿しない」を書き足した。この一文は `dot/claude/rules/gh-commands.md` §3 より
広かった。§3 は、`pr-review-loop` が Bot 起点の thread に「直さない」処置を付けた理由を
`gh-reply-thread` で reply することを例外として認めている。

禁止事項は `implement-and-review` → `pr-review-loop` の経路で修正役へ原文のまま転記されていた。
修正役は転記された禁止に従って reply を投稿せず、resolve もしなかったので、thread が未処置のまま
残った。禁止事項が repo の境界より広くて委譲先が止まった件は以前にもある
（`docs/incidents/delegate-prohibition-broader-than-repo.md`）。

## 観測

廃止前の main（`c47af81`）の `fixer-prompt.md` を読む。廃止した変更は
`git log -S '<PROHIBITIONS>'` で辿れる。

```
$ git show c47af81:dot/claude/skills/pr-review-loop/fixer-prompt.md | rg -n PROHIBITIONS
5:親から渡されたパラメータ（`<PR>`・`<FINDINGS_TO_FIX>`・`<DISPOSITIONS>`・`<PROHIBITIONS>`）を使って以下を実施し、
10:- **禁止事項（`<PROHIBITIONS>`）**: 呼び出し元から渡された、破壊的・不可逆・外向きの操作の制約（無ければ「なし」）。
```

修正役は `<PROHIBITIONS>` をパラメータとして受け取り、10 行目の項が続く文で「守る制約であり、
修正の検証のためでもここに挙がった操作は実行しない」と定めていた。

## 判断

やってはいけない操作は仕組みで止める。`gh-*` wrapper とその guard（`gh-reply-thread` の起点 author
検証、`gh-automerge` の grant gate 等）、settings の deny、token の権限がそれに当たる。たとえば
`gh-automerge` は呼んでも、CI や approve が足りなければ merge されない。

プロンプトで禁止を配っても、仕組みが止める操作に対しては効き目が増えない。一方で、書き手がその場で
書いた文言は仕組みの境界と一致せず、広すぎれば正規の手順を塞ぐ。人間不在の委譲先は板挟みで止まる。
「既定は書かない」に絞る案も、書かれた一文が転記されて同じ形で塞ぐ経路を残すので採らず、節と転記の
経路ごと廃止した。

タスク固有の注意（「作った仕組みを本物に向けて動作確認しない」等）は禁止ではなく検証の方法なので、
委譲プロンプトの `## 設計（HOW）` に書く。

## 直し方と反映先

- `dot/claude/skills/delegate-to-worktree/SKILL.md`: 不変条件とプロンプト雛形から `## 禁止事項` を削除
- `dot/claude/skills/implement-and-review/SKILL.md`: 入力・転記・merge 見送り理由から禁止事項を削除
- `dot/claude/skills/pr-review-loop/`（`SKILL.md`・`reviewer-prompt.md`・`fixer-prompt.md`）: `<PROHIBITIONS>` を削除
- `dot/claude/skills/design-from-observations/SKILL.md`: 雛形の `## 禁止事項` を削除し、内省スキップは `## 進め方` へ移した
- `bin/codex-review`・`bin/agent-review-once`: 禁止事項ファイルの引数を削除
