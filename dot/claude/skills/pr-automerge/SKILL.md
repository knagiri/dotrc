---
name: pr-automerge
description: pr-bot-review が収束した PR を、merge してよいと判断したときに使う。merge を見送る理由（grant 変更を含む PR 等）があるときは使わない。review を経ていない PR には使わない（先に local-review-loop と pr-bot-review）。
allowed-tools: Read, Grep, Glob
---

# pr-automerge

PR の収束の記録と現在の状態を照合し、PR 本文と HEAD の整合を確かめたうえで、approve を依頼し、
auto-merge を有効化する。review や CI の待機はしない（`local-review-loop` と `pr-bot-review` の担当）。

収束時点の CI 完了と失敗 0（required でない check や commit status の失敗を含む）、および cancelled のみの
切り分けは `pr-bot-review`（`bin/review-pr-state`）側へ移っている。`review-merge-check` は `gh-pr-checks` を
呼ばず `last_seen` にも commit status の時刻を含まないため、収束後から auto-merge 設定までに失敗した
required でない check や commit status はこの skill では検出されない（required check は branch protection が
merge を止める）。

## 入力

`$ARGUMENTS` に PR 番号が入る（例: `/pr-automerge 42`）。以降 `<PR>` と表記する。収束時の `head` /
`base` / `last_seen` / `approve_gate` は `bin/review-merge-check` が PR の収束の記録から直接読むため、
呼び出し側から値を書き写して渡さない。

## 不変条件（厳守）

- **この skill の終端状態は「auto-merge を有効化したこと（clean な PR では `gh-automerge` の fallback による直接 merge）」であって「PR が merge されたこと」ではない。** 実際に merge されるかは repo の branch protection（required checks / required approvals）が決める。**merge されていないことを異常とみなして調査しない。** 裏返しに、**既に merge が成立している状態も等しく正常な終端**である（required check の無い repo では `--auto` がその場で merge を成立させ、clean 拒否のときは fallback が直接 merge する）。終端は `AUTO_MERGE_PENDING` か `MERGED` のどちらかで、後者も異常とみなさない（手順 3）。
- **review を経ていない HEAD を merge しない。** 手順 0 の `review-merge-check <PR>` を通らなければ、それ以降の手順へ進まない。照合は approve 依頼の前と `gh-automerge` の中の 2 か所で実行される。
- auto-merge の有効化は **`gh-automerge <PR> <head>`** ラッパーのみを使う。raw `gh pr merge` は使わない。同じラッパーの `--disable` 形（無効化）はこの skill では使わない。
- approve の依頼は **`gh-request-approval <PR> <head>`** だけで行う。repo の approve workflow を起動するだけで、approve を待たず merge もしない。依頼しなかった・依頼が失敗したときも auto-merge は同じく `gh-automerge` で張り、PR は人の approve を待つ。approve の review（行コメントを持たない `APPROVED`）は `last_seen` の定義から除かれるため、依頼の後に付いても `gh-automerge` 内の照合は止まらない。
- 結果は **PR に投稿しない**。**session の最終メッセージとして出力するだけ**にする。raw `gh pr comment` は使わない。

## grant 変更を含む PR は auto-merge させない

allowlist（grant）の変更は agent に委譲してよい。ただし **grant 変更を含む PR にはこの skill を
呼ばず、人間の approve を待つ**。委譲プロンプトでは `local-review-loop`・`pr-bot-review` までは回させ、
この skill は呼ばせない。merge は人間が approve してから行う。

review まで止めないのは、merge を見送る理由は review を見送る理由にならないためである。
review の独立性（author とは別文脈のレビュー役）は grant 変更を含む PR でも同じだけ要り、ここで
止めると人間は review を経ていない差分を approve することになる。

禁じたいのは agent が grant 行を書くこと自体ではなく、**権限を広げる変更が人間のレビューを
通らずに main へ入ること**である。auto-merge を許すと、広い grant が人目を通らずそのまま main へ
入る。approve を人間に残せば、grant の広さは merge 前に必ず一度は人目を通る。だから条件を
「誰が書くか」ではなく merge ゲート側へ置く。

この規約を読み落としてこの skill を呼んでも、grant 変更は人の approve なしには merge されない。
`gh-automerge` は base branch の rule が approve を必須にし、push で古い approve を外すことを確かめてから
auto-merge を張る（満たさなければ exit 7 で張らない）。approve を出す repo 側の workflow は grant 変更を
含む差分を approve しない（dotrc では `.github/workflows/approve-agent-pr.yml`。判定は
`.github/scripts/approve-agent-pr.sh` のヘッダ）ので、その PR は人の approve を待つ。`gh-automerge` 自身は
PR の中身を判定しない。

実例: dotrc/docs/incidents/review-skipped-with-merge.md

## `gh-automerge` の契約

この skill の merge 操作の正典。理由（フラグを素通ししない、clean 拒否 fallback が要る理由）は
`dotrc/docs/design/gh-wrappers.md`、詳細な仕様は `bin/gh-automerge` のヘッダを参照する。

- `gh-automerge <PR> <head>`: merge の前に PR を読み（`gh pr view` と `gh api` の branch rules）、
  さらに `review-merge-check <PR>` で PR の収束の記録と照合する（いずれも read-only）。通れば
  `gh pr merge --auto --merge --match-head-commit <head> <PR>` を実行する。失敗の stderr に
  `clean status` が含まれるとき（待つものが無い PR に auto-merge を張れないと GitHub が拒否したとき）だけ
  `gh pr merge --merge --match-head-commit <head> <PR>` へ fallback する。それ以外の失敗（required check
  未達、conflict、repo で auto-merge が無効など）は fallback せず終了コードごと返す
- exit 1: 引数不正、PR を読めない、または `gh pr merge` の失敗（stderr で見分ける）
- exit 5: 欠番（未使用）
- exit 6: PR の head が `<head>` でない（収束後に commit が積まれた）。merge しない
- exit 7: base branch の rule が review を必須にしていない（`pull_request` rule の count が 1 未満、または
  push で古い approve を外さない）か、rule を読めない。設定せず終わる（fail closed）。再試行しない
- 実行場所の前提: `review-merge-check` は cwd の checkout の branch にある PR 収束の記録
  （`bin/lib/review-list.sh` の `rl_pr_record_path`）を読むため、この skill と `gh-automerge` は PR の
  head branch を checkout した worktree から実行する必要がある（別 branch や main checkout から呼ぶと
  記録が見つからず、または別 PR の記録と一致せず exit 8 になる）
- exit 8: `review-merge-check <PR>` が非 0（記録無し・読み取り不可・detached HEAD、pr / head / base / `last_seen` 不一致、人が書き込んだ未解決の thread・thread 100 件以上（全件を読めない）、または PR / コメント / thread の読み取り失敗）、
  または照合結果の JSON 解析失敗・head / base 不一致。設定せず終わる
- `--admin` 等のフラグは付けられず、branch protection は fallback 後も GitHub 側でそのまま効く

`review-merge-check` の正典は `bin/review-merge-check`、`gh-pr-edit-body` は
`dot/claude/rules/gh-commands.md` §1 にある。

実例: dotrc/docs/incidents/automerge-clean-status-unreachable.md
実例: dotrc/docs/incidents/automerge-fired-during-followup-review.md

## 手順

0. **merge 前の照合**: 次を実行し、待機せず現在の PR の状態を PR の収束の記録と比べる。

   ```
   review-merge-check <PR>
   ```

   非 0（exit 3: 記録無し・読み取り不可・detached HEAD、exit 4: pr / head / base / `last_seen` 不一致か人が書き込んだ未解決の thread・thread 100 件以上（全件を読めない）、exit 1: 引数不正または PR / コメント / thread の
   読み取り失敗）なら merge せず手順 5（停止・報告）へ抜け、stderr の理由をそのまま書く（遅れて review が
   届いた PR に approve を依頼しないため、依頼の前にここで止める）。exit 0 の stdout JSON から `head` と
   `approve_gate` を得る。

1. **PR 本文の整合確認と更新**: `gh-automerge` は即時 merge が成立しうるため、ここが本文を直せる最後の
   地点になる。`gh pr view <PR> --json body,baseRefName` と `gh pr diff <PR>` を突き合わせ、次を確かめる。
   - 実測値（削減量・ベンチ結果・カバレッジ等）: 現在の HEAD で測り直した値と一致するか
   - 構造・命名への言及（節見出し名・シンボル名・ファイル名）: レビュー対応で改称・削除したものを旧名のまま指していないか
   - base やブランチ運用への言及: 現在の base と、参照している PR の状態（merge 済みか）に合っているか
   - 設計判断の説明: レビューで判断が変わったなら、変わった後の判断を述べているか

   食い違いがあれば、`gh pr view <PR> --json body --jq .body` で現本文をファイルへ書き出し、該当箇所だけを
   直して `gh-pr-edit-body <PR> <body-file>` で置き換える（追記のモードは無い。raw `gh pr edit` は使わない）。
   `review-dispose` が書いた `<!-- review-dispose:begin -->`〜`<!-- review-dispose:end -->` の節は壊さない。
   直した箇所は手順 4 の最終サマリに載せる。

2. **approve の依頼と auto-merge 有効化**: 次の順に実行する。
   1. 手順 0 の `approve_gate` が文字列 `"ok"` に完全一致するときだけ `gh-request-approval <PR> <head>` を
      実行する。終了コードは問わず、approve を待たずに先へ進む（0 は workflow の起動が受け付けられただけ。
      非 0 の意味は `bin/gh-request-approval` のヘッダの Exit codes）。終了コードと stderr の 1 行を手順 4 / 5
      の報告に書く。`"ok"` でなければ実行せず、その値を報告に書く。
   2. `gh-automerge <PR> <head>` を実行する（内部で再度 `review-merge-check <PR>` と branch rules を確認し、
      clean 拒否のときだけ同じ SHA 固定の `gh pr merge --merge` へ fallback する）。非 0（exit 1 / 6 / 7 / 8
      と `gh pr merge` が返す他の非 0）なら auto-merge は設定されていないので、人の merge に戻す旨を手順 5 で
      報告する。

3. **終端判定**: 次を実行し、終端種別（`MERGED` / `AUTO_MERGE_PENDING` / `NOT_TERMINAL`）を得る。

   ```
   review-merge-check status <PR>
   ```

   `MERGED`（即時 merge または fallback の直接 merge で成立した）または `AUTO_MERGE_PENDING`（auto-merge が
   有効化されて待機中）なら終端に達している（手順 4 へ）。`NOT_TERMINAL` または非 0 なら auto-merge が
   有効化できていないので、手順 5（停止・報告）へ抜ける。

4. **最終サマリ出力**: 手順 0 で照合した `head`・`base`、`approve_gate` と手順 2 の `gh-request-approval` の
   結果（実行したなら終了コード）、手順 1 で PR 本文を直したならその箇所、手順 3 の終端種別
   （`AUTO_MERGE_PENDING` か `MERGED` か）を **session の最終メッセージとして出力**する。PR には投稿しない。

5. **停止・報告**（auto-merge を有効化しなかった場合）: 停止理由（手順 0 の `review-merge-check` の終了コード
   と理由、手順 2 の `gh-automerge` の終了コード 1 / 6 / 7 / 8 と stderr、手順 3 の `NOT_TERMINAL`）、残課題、
   `approve_gate` と `gh-request-approval` の結果を箇条書きで要約し、**session の最終メッセージとして出力**
   する。PR は開いたまま、PR への投稿はしない（人間が引き取る）。
