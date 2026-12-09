# 観点ごとの codex 呼び出しが枠を使い切り、全観点が失敗して記録が欠けた

## 経緯

`pr-review-loop` の codex 並走は、観点ごとに `codex-review` を 1 回ずつ呼んでいた。別環境での実測
（codex の `--json` events の usage による）で、1 回の実行の input は 140〜750 万 token（9 割が
cache）だった。2〜3 観点の PR を 3〜4 本回すと ChatGPT プランのシートの 5 時間枠が尽き、codex が
"out of credits" を返して全観点が失敗した。

失敗した PR では、`codex-review` の stderr に失敗の理由を残す手段が無く、`codex-review-tally` も
orchestrator に省かれていたため、比較の記録そのものが欠けた。記録に観点別の内訳も無く、
観点ごとの比較もできなかった。

観点ごとの呼び出しが規約やファイルの読み込みを観点の数だけ繰り返すことが、消費の大きな要因と
みられる。

## 直し方

- 選んだ全観点を 1 回の `codex exec` で見させる（観点の定義を 1 つの prompt に見出し付きで並べ、
  各 finding に `perspective` を必須で書かせる）
- 検出した失敗は stderr の最後に `codex-review: failure: <kind>: <message>` の 1 行で出す
- codex が失敗しても `codex-review-tally` を撃ち、出力が無くても `codex_excluded` / `codex_failure`
  付きで record を書く
- record に観点別の内訳を足す

## 反映先

- `bin/codex-review` / `bin/codex-review-tally`
- `dot/claude/skills/pr-review-loop/SKILL.md` 手順 2.a-0.5
- `docs/design/codex-specialist-review.md`「作り方」「比較の数え方」
