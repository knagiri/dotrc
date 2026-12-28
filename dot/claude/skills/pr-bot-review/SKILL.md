---
name: pr-bot-review
description: 作成済みの PR で CI と bot の review に対応して収束させたいときに使う（merge はしない）。
allowed-tools: Read, Grep, Glob
---

# pr-bot-review

作成済みの PR について、CI と bot の review の待機、conflict の解消、bot の指摘と CI 失敗の仕分け・修正、push、PR 上の処置（thread の reply / resolve、PR 本文への記録、後回し issue の起票）を収束まで繰り返し、PR の収束の記録を残す。merge はしない。

待機・一覧への取り込み・未処置の集計・push 回数の上限・絞り込み・収束と停止の判定・PR の収束の記録の書き出しは `bin/review-pr-state` が行い、PR 上の処置の実行は `bin/review-dispose` が行う。この skill は script が返す `action` に従って処理を進め、最後に報告する。

## 入力

- `<PR>`: PR 番号
- `--scope <file>`（任意）: `local-review-loop` へそのまま渡す担当領域ファイルパス。省略時は限定なし

## 契約

- 終端は `action` が `converged`（収束）か `stop`（停止）の 2 つだけである。PR の収束の記録は `review-pr-state` が git dir に保存するため、値を書き写して後続へ渡さない
- レビュー結果全体は PR に投稿せず、session の最終メッセージとして出力する（PR 上への書き込みは `review-dispose` の処置だけに限る）
- `local-review-loop` が収束せずに停止した HEAD は push しない
- 衝突は rebase ではなく base の merge で解消する

## 手順

1. **次の行動の取得**: 次を実行し、stdout の JSON（`{action, narrow, sort_only, pushes, reason, head, base}`）を読む。

   ```
   review-pr-state next <PR>
   ```

   Bash ツールの timeout は 600000 ミリ秒を指定する（`next` は CI と bot を待つため既定の 120 秒を超える。600 秒に収まる根拠は `bin/review-pr-state` のヘッダにある）。非 0 で終了したら停止し、stderr の内容を最終メッセージで報告する。

2. **`action` に従った処理**: 処理が終わったら手順 1 へ戻る。

   - `action` が `"resolve_conflict"`:
     1. `git fetch origin <base>` のあと `git merge --no-edit origin/<base>` で base を取り込み、conflict を解消して commit する。
     2. `local-review-loop` を `--base origin/<base> --pr <PR>`（受け取っていれば `--scope <file>`）で実行する。収束せずに停止したら push せず手順 3 へ進む。
     3. 下の「push と記録」を実行し、手順 1 へ戻る。

   - `action` が `"run_local_review"`:
     1. `git rev-parse HEAD` で現在の HEAD を控える。`git fetch origin <base>` を実行する。
     2. `local-review-loop` を `--base origin/<base> --pr <PR>`（受け取っていれば `--scope <file>`）で実行する。JSON の `narrow` が `true` なら `--narrow`、`sort_only` が `true` なら `--sort-only` を付ける。収束せずに停止したら push せず手順 3 へ進む。
     3. `git rev-parse HEAD` を確かめる。HEAD が変わっていれば下の「push と記録」を実行する。変わっていなければ `review-push` も `review-pr-state pushed` も呼ばない。
     4. 下の「PR 上の処置」を実行する。

   - `action` が `"dispose"`:
     下の「PR 上の処置」を実行する。

   - `action` が `"wait"`:
     手順 1 へ戻る。

   - `action` が `"converged"` または `"stop"`:
     繰り返しを終えて手順 3 へ進む。

   **push と記録**:
   1. `review-push` を実行する（stdout に hook 関連の通知行が出たら報告用に保持する）。
   2. 非 0 で終了したら原因で分ける。
      - stderr に `pushed, but the push time could not be recorded` がある: push 自体は済んでいるため、再 commit も再 push もせず停止して stderr を保持し手順 3 へ進む。
      - pre-push hook 失敗で手元を直して commit し直した: `--base origin/<base> --pr <PR>`（受け取っていれば `--scope <file>`、`next` の JSON で `narrow` が `true` なら `--narrow`、`sort_only` が `true` なら `--sort-only`）で `local-review-loop` を収束させてから `review-push` を再実行する（収束しない・解消できなければ手順 3 へ）。
      - リモート拒否・通信失敗・認証失敗など上記以外の失敗: commit はせず停止して stderr を保持し手順 3 へ進む。
   3. `review-push` が exit 0 なら `review-pr-state pushed <PR>` を実行する。非 0 で終了したら手順 1 へ戻らず、`review-dispose` も実行せずに stderr を保持して手順 3 へ進む。

   **PR 上の処置**:
   `review-dispose <PR>` を実行し、stdout の JSON（`done` / `failed` / `issues` / `human_left`）を報告用に保持する。exit 0 または exit 2（一部処置の失敗。次の `next` で再試行される）なら手順 1 へ戻る。exit 1（実行前エラーまたは progress 記録失敗。再実行すると重複しうる）なら stderr と、出力されていれば stdout の JSON を保持して再実行せず手順 3 へ進む。

3. **報告**: 最後の `action`（収束か停止か）、`reason`、`pushes`、`review-dispose` で起票された issue の URL（PR 本文には載せない）・`human_left`・`failed`（および非 0 終了時の stderr と送信済み `done` 内訳）、`review-push` の hook 関連通知行や停止時の stderr（あれば）、`review-pr-state pushed` 非 0 終了時の stderr（あれば）、および `local-review-loop` の結果の要点を session の最終メッセージとして出力する。
