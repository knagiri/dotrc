# review ループの修正指示や処置が、委譲元の確定事項・編集箇所の限定と衝突した

## 経緯

委譲元が仕様・閾値・合意済み文面・編集箇所の限定を確定して委譲したタスクで、`pr-review-loop` の
レビュー役が確定内容を覆す修正や限定外への改善提案を `findings_to_fix` に載せる事象が繰り返し起きた。

- `<SCOPE>` が「担当領域の数行の要約」と `## 判断の基準`・`## 並行している委譲` だけを運んでいたため、
  HOW / WHAT に書かれた確定仕様（挙動・閾値・合意済み文面・編集箇所の限定）が要約で落ち、レビュー役が
  合意済みの前提や文面を置き換える修正を出した
- 判断の基準が `<SCOPE>` に原文で渡っていた場合でも、`reviewer-prompt.md` には「doc PR では記述の誤り・
  漏れを直すことは担当内」「既存記述や判断の基準から一意に導けるなら `findings_to_fix`」という一般則しか
  無く、確定事項や編集箇所の限定との優先関係が定義されていなかった。その結果、合意済みの決定文の変更や
  限定外箇所への改善が `findings_to_fix` に入った
- 範囲を固定された doc PR で issue template の無い repo だったとき、bot の範囲外指摘に割り当てられた
  `defer` の記録先が TODO コメント追加しか無く、確定内容に手を入れることになり実行できなかった（`detail` が
  `null` のまま返る事例もあった）
- orchestrator 側に確定事項と衝突する `findings_to_fix` を止める手順が無く、修正役へそのまま流して
  確定内容が覆るか、orchestrator が手順外の即興で項目を間引く・`detail` を書き換える対応になった

あわせて、`## 禁止事項` / `<PROHIBITIONS>` の廃止（`docs/incidents/delegate-generic-prohibition-blocked-review.md`）
後も、`delegate-to-worktree` 本文に「一般的な外向き操作の禁止をプロンプトに書かない」指針が無かったため、
委譲プロンプトに reply 禁止が書かれて bot 処置の dispatch と衝突する経路が残っていた。

## 観測

改訂前の `c34d429` の `dot/claude/skills/pr-review-loop/` を確認した。

```
$ git show c34d429:dot/claude/skills/pr-review-loop/SKILL.md | rg -n '<SCOPE>` の埋め方|判断の基準や並行|実行する処置.*非空のときだけ'
197:      **`<SCOPE>` の埋め方**: orchestrator が自分の文脈（委譲プロンプトの WHAT / HOW 等）から「この PR が
199:      手動起動等は「限定なし（PR の変更全体が担当）」と明記）。呼び出し元から判断の基準や並行している委譲の
241:      `stale` のもの（以下「実行する処置」）が**非空のときだけ**、同一 agent の標準 tier fresh subagent

$ git show c34d429:dot/claude/skills/pr-review-loop/reviewer-prompt.md | rg -n '一意に|記述の誤り|TODO コメント'
44:ただし差分の外でも、**正解が一意に決まる事実誤り**（コードや設定の実値と食い違う記述、存在しない
59:doc（designdoc / ADR / spec 等）が成果物の PR では、記述の誤り・楽観的すぎる記述・漏れ（リスク、
63:指摘に応えるのにどれかの答えを選ぶ必要があるときは、doc の PR に限らず、**その答えが一意に
65:している委譲の担当・大きすぎる・連鎖）の判定と上の follow-up の条件を先に当て、そのうえで一意に
70:- 一意に導けるなら担当内として `findings_to_fix` に入れ、どの方針・記述から導いたかを添える
221:     記述から答えが一意に導ける指摘は担当内である（担当領域の節）。一意性は人間の判断が要るかの軸であり、
289:   - `defer` は担当外でも `blocker: true` の gate にしない。記録先（issue か TODO コメント）を
```

`<SCOPE>` の埋め方に確定事項の原文転記が無く、`SKILL.md` 手順 2.a-2 前に確定事項との衝突照合が無く、
`reviewer-prompt.md` にも確定事項・編集箇所の限定と doc PR 規定・一意性判定との優先順位が無かった。

## 直し方

- **一般的な操作禁止とタスク固有の制約を分ける**: `delegate-to-worktree` に、一般的な外向き・破壊的操作の
  禁止（reply 禁止、auto-merge 設定変更禁止など）をプロンプトの WHAT / HOW に書かず仕組みに任せる指針を
  明記し、プロンプトの制約はタスク固有の確定仕様・合意済み文面・編集箇所の限定と検証方法の注意に限る
- **確定事項を `<SCOPE>` で原文のまま渡す**: `pr-review-loop/SKILL.md` と `implement-and-review/SKILL.md` で、
  確定した仕様・挙動・閾値・前提条件・合意済み文面・編集箇所の限定・合意を要する doc の決定範囲を `<SCOPE>` に
  原文で含める（author の実装意図・経緯は引き続き渡さない）
- **レビュー役の優先順位を定める**: `reviewer-prompt.md` で、編集箇所の限定を doc PR 規定や差分外の一意な
  事実誤り規定より優先させ、確定事項を変える修正や合意に無い決定の追加は一意に導けるように見えても
  `findings_to_fix` に入れない（事実誤り・矛盾・合意変更なら根拠付きで `blocker: true, out_of_scope: true` /
  `human`、事実誤り・矛盾を伴わない言い換え・別案・前提強化の提案なら `blocker: false, out_of_scope: true` / `decline`）
- **orchestrator に衝突時の正規手順を置く**: `pr-review-loop/SKILL.md` 手順 2.a-1.5 で、修正役 dispatch 前に
  `findings_to_fix` と `<SCOPE>` の確定事項・編集箇所の限定を照合し、衝突する項目は修正役へ渡さず（`detail` の
  即興書き換えもしない）、`OPEN_BLOCKERS` に `out_of_scope: true` で登録する
- **`defer` の `detail` 必須化とファイル編集不可時の記録先**: `reviewer-prompt.md`・`SKILL.md`・`fixer-prompt.md` で、
  `defer` の `detail` を必須（空・`null` はスキーマ違反）とし、編集箇所の限定等でファイルへ TODO コメントを
  足せないときは PR 本文の `## レビュー指摘への対応` 節を記録先にする

## 反映先

- `dot/claude/skills/delegate-to-worktree/SKILL.md`（不変条件、手順 2 の雛形）
- `dot/claude/skills/implement-and-review/SKILL.md`（手順 4「レビュー→マージ」）
- `dot/claude/skills/pr-review-loop/SKILL.md`（手順 2.a-1 `<SCOPE>` の埋め方、手順 2.a-1.5 照合 5、手順 2.a-2、手順 2.b、手順 2.c（継続判定）、verdict スキーマ（orchestrator 側の判定基準）、subagent への受け渡し形（プロンプト外出し）への参照統合）
- `dot/claude/skills/pr-review-loop/reviewer-prompt.md`（担当領域（`<SCOPE>`）の線引き、手順 5、手順 5.5、verdict スキーマ）
- `dot/claude/skills/pr-review-loop/fixer-prompt.md`（手順 5 の `defer` 記録先）
- `docs/design/pr-review-loop.md`（委譲元の確定事項の受け渡しと衝突時の扱い）
