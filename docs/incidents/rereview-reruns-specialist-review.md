# 既存 PR への再委譲のたびに、専門レビューが PR 全体へ 1 巡目から走り直していた

## 経緯

`codex-review` の比較記録を PR ごとに数えると、同じ PR に専門レビュー（toolkit の全観点と codex）が
何度も走っていた。

```
jq -r '.pr' ~/.local/state/codex-review/compare.jsonl | sort | uniq -c | sort -rn | head -4
→ 上位 4 PR が 7 / 7 / 5 / 4 回
```

transcript を追うと、どれも `delegate-to-worktree` 手順 6 の再委譲（「既存 PR #N の指摘への対応」）で
起きた委譲先だった。委譲先は `implement-and-review` 手順 4 に従って既存 PR に `pr-review-loop` を
呼び、loop はイテレーション 1 として専門レビューを PR 全体へ掛けていた。前の周回でレビュー済みの
部分にも全観点が掛かり、修正を積むたびに 1 巡目と同じ量の専門レビュー（と codex の枠）を消費する。

## 直し方

`pr-review-loop` に任意の `--since <sha>`（その sha まではレビュー済み）を足し、指定があれば専門
レビューの範囲を `<sha>..<head>` の差分に絞る。判定役は従来どおり PR 全体を見るので、増分の外への
影響はそこで拾う。新しい commit が無ければ専門レビューを skip し、`<sha>` が head の祖先でなければ
（force push 等）全体レビューに戻す。`implement-and-review` は既存 PR への対応のとき、最初の push の
前に PR の head を記録して `--since` に渡す。`codex-review` も `--since` を受けてローカルの
`git diff` から増分を作り、`codex-review-tally` は record に `codex_scope`（full / incremental）を残す。

## 反映先

- `dot/claude/skills/pr-review-loop/SKILL.md`「入力」・手順 2.a-0.5「増分の範囲」
- `dot/claude/skills/implement-and-review/SKILL.md` 手順 4（既存 PR への対応）
- `bin/codex-review` / `bin/codex-review-tally`
- `docs/design/codex-specialist-review.md`
