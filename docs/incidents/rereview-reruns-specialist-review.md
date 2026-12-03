# 既存 PR への再委譲のたびに、専門レビューが PR 全体へ 1 巡目から走り直していた

## 経緯

`codex-review` の比較記録を PR ごとに数えると、同じ PR に専門レビュー（toolkit の全観点と codex）が
何度も走っていた。

```
jq -r '.pr' ~/.local/state/codex-review/compare.jsonl | sort | uniq -c | sort -rn | head -4
      7 <PR 番号>
      7 <PR 番号>
      5 <PR 番号>
      4 <PR 番号>
```

件数の多い PR の委譲先 transcript を開くと、どれも先頭の見出しが「既存 PR への対応。新しい PR は作らない」
の形の再委譲プロンプト（`delegate-to-worktree` 手順 6）で始まっていたので、再委譲のたびに専門レビューが
走り直していると判断した。委譲先は `implement-and-review` 手順 4 に従って既存 PR に `pr-review-loop` を
呼び、loop はイテレーション 1 として専門レビューを PR 全体へ掛けていた。前の周回でレビュー済みの
部分にも全観点が掛かり、修正を積むたびに 1 巡目と同じ量の専門レビュー（と codex の枠）を消費する。

## 直し方

`pr-review-loop` に任意の `--since <sha>`（その sha まではレビュー済み）を足し、指定があれば専門
レビューの範囲を「`<sha>` の後に PR が足した分」に絞る。判定役は従来どおり PR 全体を見るので、増分の
外への影響はそこで拾う。再委譲は base を PR へ merge するので、素の `git diff <sha> <head>` には
base 側の無関係な変更が混ざる。そこで増分は「`<sha>` に取り込み済みの base を merge した tree」
（`git merge-tree`）と head の差分とし、計算は `codex-review` の 1 箇所に置く。`codex-review
--since` はこの増分を、`codex-review --increment` は増分の diff と変更ファイル一覧だけを書き出し、
`pr-review-loop` の toolkit 側は後者の出力を使う。増分が空なら専門レビューを skip し、増分を作れない
（force push 等で祖先でない、base との merge が衝突する等）ときは全体レビューに戻して理由を残す。
`implement-and-review` は既存 PR への対応のとき、前の周回が収束している場合に限り、最初の push の
前に PR の head を記録して `--since` に渡す。`codex-review-tally` は record に `codex_scope`
（full / incremental）を残す。

## 反映先

- `dot/claude/skills/pr-review-loop/SKILL.md`「入力」・手順 2.a-0.5「増分の範囲」
- `dot/claude/skills/implement-and-review/SKILL.md` 手順 4（既存 PR への対応）
- `bin/codex-review` / `bin/codex-review-tally`
- `docs/design/codex-specialist-review.md`
