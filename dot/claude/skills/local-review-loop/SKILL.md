---
name: local-review-loop
description: ローカル branch の差分と指摘を、push や PR 操作なしで繰り返しレビュー・修正したいときに使う。人から頼まれた一回きりのレビューには使わない。
allowed-tools: Read, Grep, Glob, Task
---

# local-review-loop

現在の branch のローカル差分と指摘の一覧を、author とは独立したレビュー役と修正役の fresh subagent で繰り返し確認・修正し、ローカルの収束の記録を残す。push・PR 作成・PR 上の処置（reply / resolve / PR 本文の更新 / issue 起票）・merge・専門レビューは実行しない。

上限・再起動・絞り込み・収束と停止の判定・一覧の更新・ローカルの収束の記録の書き出しは `bin/review-local-state` が行う。この skill は script が返す `action` に従って subagent を起動し、出力ファイルのパスを script へ渡すことと、最後の報告だけを担う。

## 入力

- `--base <ref>`（任意）: 差分の基準。省略すると `review-local-state` が `origin/HEAD`、無ければ `origin/main` を使う
- `--pr <N>`（任意）: PR 番号。指定するとレビュー役が PR 用の追加指示書も読む
- `--draft <file>`（任意）: PR の title と本文の下書きファイルパス
- `--scope <file>`（任意）: 担当領域・判断の基準・確定事項を原文のまま書いたファイルパス。`review-local-state` がレビュー役の入力ファイルの `scope` へ原文のまま入れる。省略時は限定なし
- `--narrow`（任意）: レビュー 1 回目から correctness と安全性だけに絞り込む
- `--sort-only`（任意）: 仕分けだけをして修正役を起動しない

## 契約

- 終端は `action` が `converged`（収束）か `stop`（停止）の 2 つだけである。収束の記録は `review-local-state` が git dir に保存するため、値を書き写して後続へ渡さない
- レビュー役と修正役は、会話履歴を持たない fresh subagent として起動する（`fork` は使わない）。モデル tier を固定し、指示書は別ファイルを `Read` させる（指示書本文や入力ファイルの中身を起動プロンプトへ書き写さない）
- レビュー役はコードを変更しない。修正役はローカルの commit だけをして、push や PR 操作はしない
- レビュー結果は PR に投稿せず、session の最終メッセージとして出力する

## 手順

1. **開始**: 受け取ったオプションをそのまま渡して実行する。

   ```
   review-local-state start [--base <ref>] [--pr <N>] [--draft <file>] [--scope <file>] [--narrow] [--sort-only]
   ```

   非 0 で終了したら停止し、stderr の内容を最終メッセージで報告する。

2. **繰り返し**: `review-local-state` が stdout に出力した JSON（`{action, review, narrow, input, output, reason}`）の `action` に従って分岐する。`<SKILLS_DIR>` は Claude Code では `~/.claude/skills`、`agy` では `~/.gemini/config/skills` を指す。

   - `action` が `"run_reviewer"`:
     上位 tier `heavy` の fresh subagent（Claude: `Task(subagent_type: "general-purpose", model: "opus")` / agy: `invoke_subagent(TypeName: "self", Model: "pro")`）を 1 つ起動し、下の「レビュー役」テンプレートを渡す。完了後に次を実行し、返った JSON の `action` に戻る。

     ```
     review-local-state reviewer-done <output>
     ```

   - `action` が `"run_fixer"`:
     標準 tier `standard` の fresh subagent（Claude: `Task(subagent_type: "general-purpose", model: "sonnet")` / agy: `invoke_subagent(TypeName: "self", Model: "flash")`）を 1 つ起動し、下の「修正役」テンプレートを渡す。完了後に次を実行し、返った JSON の `action` に戻る。

     ```
     review-local-state fixer-done <output>
     ```

   - `action` が `"converged"` または `"stop"`:
     繰り返しを終えて手順 3 へ進む。

   subagent（`Task` / `invoke_subagent`）がエラー終了して `output` ファイルを作れなかった場合も含め、終了後は必ず対応する `reviewer-done <output>` または `fixer-done <output>` を呼び、script に失敗回数と再起動・停止を判定させる。`reviewer-done` または `fixer-done` が非 0 で終了したら停止し、stderr の内容を最終メッセージで報告する。

3. **報告**: 最後の `action`（収束か停止か）、`review`（レビュー回数）、`reason`、および集計した指摘と結果（重大度 `high` → `medium` → `low` 順。`high` の却下・後回し、`human`、残存 `to_fix`、`follow-up:` 候補を明示する）を session の最終メッセージとして出力する。集計時は再起動で破棄された `output` ファイルを除外し、最後のレビュー役の `input.items` を基準に、その同じレビュー回で受理された `output` があればその `changes` / `new_items`（および直後に修正役が走って受理済み出力があればその `fixed` / `unfixed`）を重ねて最終状態を求める（その回の受理済み `output` が無ければ `input.items` をそのまま使う）。各回の経緯には受理済み `output` だけを使う。

## subagent への受け渡し形

### レビュー役

```text
まず `<SKILLS_DIR>/local-review-loop/reviewer-prompt.md` を Read し、その手順・制約・JSON スキーマに従って入力ファイルを読み、結果 JSON を出力ファイルへ書き出してください。
（`--pr` 指定時は次を 1 行足す: あわせて `<SKILLS_DIR>/pr-bot-review/reviewer-prompt-pr.md` も Read し、PR 固有の手順と仕分けに従ってください。）

- 入力ファイル: <input>
- 出力ファイル: <output>
```

### 修正役

```text
まず `<SKILLS_DIR>/local-review-loop/fixer-prompt.md` を Read し、その手順・制約・JSON スキーマに従って入力ファイルの修正対象を直し、結果 JSON を出力ファイルへ書き出してください。

- 入力ファイル: <input>
- 出力ファイル: <output>
```
