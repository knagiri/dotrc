# review loop で修正を生まない巡が上限を消費し空回り・誤停止した

## 経緯

`pr-review-loop` を回した複数の委譲 PR で、コード変更を伴わない巡が最大 5 イテレーションの上限を
消費し、空回りや未収束停止が繰り返し起きた。

- レビュー役が指摘 0 件・blocker なしと判定した巡でも、CI が `pending` であることや、人の approval 待ちで
  GitHub 上 BLOCKED であることを理由に `mergeable: false` を返し、修正役が動かないまま次巡へ進んで
  上限を消費した。
- 担当内の未決 blocker や、担当外の既存 CI 失敗（`out_of_scope: true` だが `ci_status: fail`）・外部要因の
  CI 失敗（rate limit 等）だけが残った巡で、`findings_to_fix` と実行する処置がともに空なのに継続条件へ
  落ち、同じ verdict を再生産して上限まで空回りした。
- PR の目的上、意図した変更（API の破壊的変更や endpoint 削除など）を検出して落ちる advisory /
  non-required な check の失敗でも `ci_status: fail` から `mergeable: false` に固定され、直す対象が
  無いまま収束できなかった。
- bot 指摘への処置（`decline` / `stale` の記録）だけでコードを変えなかった巡が上限 5 を消費し、後続の
  修正に回せる枠が足りなくなった。
- イテレーション 1 の `LAST_SEEN` が手順 0 の値に固定されていたため、手順 0 と初回レビュー役 dispatch の
  間（専門レビュー実行中や外部待機中）に届いたコメントをレビュー役が既読で通過しても、手順 3.a が
  手順 0 の古い `LAST_SEEN` と比較して遅着と判定し、同じ HEAD に対して無駄な 2 巡目を回した。

## 何を誤ったか

継続判定（手順 2.c）と `mergeable` の定義が、「このループ内の修正で変えられる状態」と「後段や人間が
扱う外部状態」を分けていなかった。

- `mergeable` に「`ci_status` が `fail` なら必ず `false`」とだけ書き、`pending`・人の approval 待ち・
  意図した変更を検出する advisory check の失敗の扱いを定めていなかったため、レビュー役が CI 待ちや
  外部条件を `mergeable: false` に倒した。
- 修正役を走らせない巡（`findings_to_fix` と実行する処置がともに空）でも、担当内 blocker・`ci_status: fail`
  下の担当外 blocker・`mergeable: false` で「次のイテレーションへ」に倒れる構造になっており、入力が
  変わらないまま同じ巡を繰り返した。
- コード変更を伴わない処置記録だけの巡を、コード修正の往復と同一の上限 5 で数えていた。
- `gh-await-reviews`（手順 0）の後に専門レビュー（手順 2.a-0.5）を挟んでから初回レビュー役を dispatch して
  いたため、`LAST_SEEN` が「レビュー役が読み始めた地点」より前の時刻を指していた。

## 観測

複数の委譲 session のレビュー verdict とループ経過として繰り返し観測された。外部 repo の実行ログを含む
ため生出力は記録しておらず、本 PR 内での再現実行は行っていない。

## 直し方

- 手順 2.c を「修正役が動かない巡（`findings_to_fix` と実行する処置が空）は次巡へ進まず必ず終端する」
  形に一般化した。未決の blocker（担当内外・`ci_status` を問わない）または `mergeable: false` が残れば
  手順 4（停止・報告）へ抜け、`OPEN_BLOCKERS` 空かつ `mergeable: true` なら手順 3（遅着確認 → 収束）へ進む。
- コード変更が無く処置記録だけ成功した巡（`findings_to_fix` 空・`made_changes: false`・`dispositions_done`
  非空・`dispositions_failed` 空）は、記録残存の再検証を保ちつつ、上限 5 を消費しない別枠（ループ全体
  最大 2 回）で数えるようにした。
- `reviewer-prompt.md` の `mergeable` をレビュー観点に限定し、`ci_status: pending` と人の approval 待ちを
  `false` の理由から外した。`ci_status: fail` は (1) PR 起因で直せる失敗（`findings_to_fix`）、(2) 担当外・
  外部要因で直せない失敗（`findings_gated` の `blocker: true, out_of_scope: true`）、(3) 意図した変更を
  検出する advisory / non-required な check の失敗（根拠付き `findings_gated` の `blocker: false`、
  `mergeable: true`・`approve_gate: ng:ci_check_failed`、最終ゲートは `pr-automerge` の `has_failure`）の
  3 つに仕分けるよう定めた。
- 1 巡目のみの専門レビューをループ前の手順 1 へ移し、`gh-await-reviews` と `LAST_SEEN` / `BASE` の取得を
  手順 2.a-0（全巡、レビュー役 dispatch の直前）へ一本化した。

## 反映した規約

- `dot/claude/skills/pr-review-loop/SKILL.md`（不変条件、手順 0 / 1 / 2.a-0 / 2.a-1 / 2.c / 3.a / 3.b / 4、verdict スキーマ）
- `dot/claude/skills/pr-review-loop/reviewer-prompt.md`（入力 `<ITERATION>`、手順 5、手順 5.7、verdict スキーマ `mergeable`）
- `docs/design/pr-review-loop.md`（「修正役が動かない巡の即時終端と `mergeable` / `ci_status` の責務分離」）
