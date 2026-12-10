# 委譲プロンプトに足した一般的な禁止が、委譲先の review skill の正規の手順を止めた

## 経緯

委譲元が委譲プロンプトの `## 禁止事項` に、タスクに不要な一般的な禁止「PR や issue にコメント・
review を投稿しない」を書き足した。この一文は、global rule（`gh-commands.md` §3）が既に決めている
投稿の可否より広かった。同 rule は Bot が起点の thread に限り、`pr-review-loop` が「直さない」
処置の理由を `gh-reply-thread` で reply することを例外として認めている。委譲先が走らせる
`pr-review-loop` の修正役はこの手順（処置の reply と resolve）を踏むが、禁止事項は修正役へ原文で
転記されるので、正規の手順まで止まった（委譲元からの指摘による。事象そのものはここで再現して
いない）。

根本原因は、禁止事項を足すほど安全だと考えて、無駄な禁止事項を増やしたことにある。当時の
`delegate-to-worktree` の不変条件は「既に担保されていないタスク固有の制約だけを書く」と定めて
いたが、同じ段落の例示（本番リソースを触らない、実データ（issue・PR・外部サービスの record 等）を
作らない、外部へ送信しない）と「単発の委譲でも書く」が、一般的な禁止を書き足す方向へ誘導していた。
例示はどのタスクにも当てはまる一般的な禁止の形をしており、「必ず書く」「単発でも書く」と並ぶと、
書かないことが手落ちに見える。

## 実行したコマンドと観測した出力

修正役の手順が reply と resolve を含むことを確かめた。

```
$ rg -n "gh-reply-thread|gh-resolve-thread" dot/claude/skills/pr-review-loop/
dot/claude/skills/pr-review-loop/fixer-prompt.md:26:4. **thread の resolve**: 対応した finding に `thread_id` があれば **`gh-resolve-thread <THREAD_NODE_ID>`**
dot/claude/skills/pr-review-loop/fixer-prompt.md:44:   - **thread 由来**（`origin` が `thread`）: reply の本文を一時ファイルに書き、`gh-reply-thread <thread_id> <file>` →
dot/claude/skills/pr-review-loop/fixer-prompt.md:45:     exit 0 なら `gh-resolve-thread <thread_id>`。本文は処置名と理由（`defer` なら記録先、`stale` なら
```

修正前の不変条件の例示は次のとおりだった。

```
$ git show origin/main:dot/claude/skills/delegate-to-worktree/SKILL.md | rg -n "例: 本番" -A1
46:  必ず書く。** 例: 本番リソースを触らない、実データ（issue・PR・外部サービスの record 等）を
47-  作らない、外部へ送信しない。該当が無ければ節ごと省略してよい。単発の委譲でも書く。
```

## 直し方

禁止事項は書かないのを既定にし、書くのは「このタスクで委譲先が実際にやりかねず、settings の
deny・CLAUDE.md・global rule が担保していない、破壊的・不可逆・外向きの操作」だけに絞った。
一般的な禁止は安全を足さず、委譲先の正規の手順（review の処置、PR 作成等）を止めて人間不在の
委譲先を板挟みにする、という理由を併記した。一般的な禁止を誘導していた例示は、タスク固有の
例（issue を起票する仕組みを作るタスクで、動作確認のつもりで実 repo に起票しない）へ差し替え、
「単発の委譲でも書く」は外した。fresh context の委譲先は会話にしか無い制約を知り得ないという
理由は、タスク固有の制約を書く根拠として残した。雛形の `## 禁止事項` のプレースホルダも同じ
基準に揃えた。

## 反映先

- `dot/claude/skills/delegate-to-worktree/SKILL.md` 不変条件「`## 禁止事項` 節は書かないのを既定に
  する」の項（旧「破壊的・不可逆・外向きの操作でスコープ外のものがあれば…」の項）と、プロンプト
  雛形の `## 禁止事項` プレースホルダ
