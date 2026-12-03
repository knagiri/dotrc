# codex の専門レビューが規約を全部読み、1 回が重く枠切れで比較が欠けた

## 経緯

`codex-review` の prompt は「repo の CLAUDE.md・`.claude/rules/` と global の `~/.claude/CLAUDE.md`・
`~/.claude/rules/` を読め」と指示していた。codex は毎ターン文脈を送り直すので、読ませた規約は
そのまま input に乗る（規約の分がどれだけかは未計測で、推定である）。

並走の記録では、codex の 1 回は重く、5 時間枠が 1 日のうちに尽きて比較が欠けていた。

```
codex-review-tally --summary
→ codex_failures_by_kind: quota 13 / timeout 1 / no_stderr 1

jq -r 'select(.codex_usage.input_tokens>0)|.codex_usage.input_tokens' ~/.local/state/codex-review/compare.jsonl
→ 1 回あたり 169,444〜7,553,474（多くは 1.3M〜4M）。枠は 1 日に約 12 回（input 計 約 34M）で尽きた
```

一方、読ませていた規約の大半はレビュー基準ではなかった。dotrc の rule のうち常時ロード（`paths`
無し）のものは gh・issue・session の範囲・DB 接続など agent の振る舞いの規約が中心で、変更ファイルに
関係なく全部読まれていた。

```
cd dot/claude/rules && for f in *.md; do if head -5 "$f" | rg -q '^paths:'; then echo "scoped $(wc -c <"$f") $f"; else echo "always $(wc -c <"$f") $f"; fi; done
→ always 12 本 計 53,399 bytes / scoped 6 本 計 55,606 bytes
```

codex 自身の指示ファイルの仕組みでは代わりにならない。codex-cli 0.172.0 時点で、codex は project の指示ファイルを
git root から cwd へ下りながら dir ごとに最大 1 ファイル（`AGENTS.override.md` → `AGENTS.md` →
`project_doc_fallback_filenames`）読み、`CLAUDE.md` も `.claude/rules/` も既定では読まない。fallback に
`CLAUDE.md` と `CLAUDE.local.md` を並べても、1 dir 1 ファイルなので両方は読まれない
（<https://learn.chatgpt.com/docs/agent-configuration/agents-md>）。

## 直し方

規約を絞って渡す prompt（`scoped`）を足し、今の prompt（`baseline`）と PR 番号の偶奇で振り分けて
比べる。`scoped` は変更ファイルの祖先 dir の `CLAUDE.md` / `CLAUDE.local.md` と、`paths` が変更
ファイルに一致する rule の本文を prompt に入れ、常時ロードの rule はパスと見出しだけにする。
`codex-review-tally` は版と codex の events から数えた turn 数・コマンド数を record に残し、
`--summary` で版ごとに集計する。どちらの版を残すかは件数がたまってから人間が決める。

あわせて、read-only の reviewer なのに web 検索が開いていたので塞いだ。sandbox を read-only に
しても codex の web 検索は既定で使え、検索設定を切っても組み込みの apps 経由の MCP ツールで同じ
検索が通った。apps と plugins も切ると web 系のツールは消え、codex は sandbox 内の `curl` を試して
名前解決に失敗した。検索のクエリは読んだ内容を外へ出す経路にも、外部の指示の入口にもなる。

## 反映先

- `bin/codex-review`（ヘッダ「Prompt variant」）/ `bin/codex-review-tally`
- `dot/claude/skills/pr-review-loop/SKILL.md` 手順 2.a-0.5「codex の並走」
- `docs/design/codex-specialist-review.md`「目的」「`codex-review` の形」「比較の数え方」
