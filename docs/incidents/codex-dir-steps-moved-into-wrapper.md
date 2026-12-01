# codex 並走の出力 dir の手順に、allowlist に無いコマンドが残っていた

## 経緯

`codex-dir-mktemp-approval-prompt.md` の直しの後も、`pr-review-loop` 手順 2.a-0.5 は `<CODEX_DIR>` を
`printenv CLAUDE_JOB_DIR` で値を取ってから `mkdir -p` / `mktemp -d -p` で作り、禁止事項ファイルを
`mktemp -p /tmp` で作って「集約が済んだら消す」手順だった。レビューで、`printenv` と後始末の `rm` が
allowlist に無く、人間不在の session がそこで承認待ちになりうると指摘された。

承認待ちで実際に止まったことは観測していない。allowlist に無いことは次で確かめた。

```
$ jq -r '.permissions.allow[]' dot/claude/settings.json | rg '^Bash\((printenv|mkdir|mktemp|rm|codex-review)'
Bash(mkdir *)
Bash(mktemp *)
Bash(codex-review *)
Bash(codex-review-tally *)
```

## 直し方

dir の作成を allow 済みの `codex-review --new-dir` に移し、禁止事項ファイルと verdict は Write ツールで
その dir の中に書く。手順から `printenv` / `mkdir` / `mktemp` / `rm` が消える。allowlist は広げていない。

## 反映先

- `bin/codex-review`（`--new-dir`）
- `dot/claude/skills/pr-review-loop/SKILL.md` 手順 2.a-0.5「codex の並走」「比較の記録」
- `docs/design/codex-specialist-review.md`
