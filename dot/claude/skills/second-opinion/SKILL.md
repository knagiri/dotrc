---
name: second-opinion
description: 同一機能・同一不具合への fix が 2 回連続で効かなかったとき（evidence-over-guesswork §3 で立ち止まったとき）、またはユーザーが「セカンドオピニオン聞いて」等と依頼したときに使う。fresh context の最賢モデル sub-agent に根本原因の診断と親セッションの劣化診断を仰ぎ、「継続」か「仕切り直し」かを判定する。修正の実施はしない（診断のみ）。
allowed-tools: Bash(agent-review-once *), Read, Grep, Glob, Task, Edit(//tmp/**), Edit(~/.claude/jobs/**), Edit(~/.claude/handoffs/**)
---

# second-opinion

長時間の調査・修正でコンテキストが肥大化すると、誤った前提や hallucination が判断を
汚染し、「修正した→動作確認で解決しない」の空回りが増える。この skill は診断だけを
fresh context の別モデル（最上位 tier `ultra`）へ外部化する。価値はモデルの賢さ以上に
**fresh context と異種モデル視点**にある — 親のコンテキスト汚染と単一モデルの盲点から
独立した判断が得られる。既定は `agent-review-once second-opinion` でクロスレビューを実行し、
失敗時のみ同一 agent の上位 tier（`heavy`）fresh subagent へフォールバックする。

## 不変条件（厳守）

- **sub-agent は診断のみ。** ファイル編集はさせない。修正の実施は診断を受けた親
  （またはユーザー判断）が行う。診断だけ外部化すれば「判断の誤り」には十分効き、
  実施まで委譲すると作業コンテキストの再構築コストが診断の利点を食い潰すため。
- **親（自分）の原因仮説はすべて「推測」として扱う。** 検証済みの実出力（事実）と
  物理的に分離して渡す。親が書く状況説明には汚染が混入しうるため、この分離が
  防波堤になり、事実と推測の乖離度そのものが劣化診断の材料にもなる。
- **仕切り直し勧告が出たら新たな修正を試みない。** ハンドオフ文書を書いて停止する。
  劣化した親に最後にやらせてよい仕事は「事実の書き出し」だけ。

## 手順

### 1. ブリーフ作成

現状を以下の 4 セクションで整理する。「事実」に書いてよいのは実際に観測した出力
（テスト結果・エラーメッセージ・コミット hash）だけ。解釈・信念が混じるものは
すべて「推測」へ移す。

```markdown
## 症状
<いま失敗している事象。再現コマンドとその実出力>

## 事実（検証済みの実出力のみ）
<試行履歴を時系列で。各回: 変更内容（コミット hash / diff の要点）→ 結果（実出力）>

## 推測（未検証の仮説）
<親が信じている原因仮説と、そう考えた根拠。「〜のはず」「〜と思われる」は全部ここ>

## 一次情報の所在
<関連ファイルパス・ログの場所・参照した docs の URL>
```

### 2. 診断実行（クロスレビュー優先 + subagent フォールバック）

1. **既定経路（`agent-review-once` クロスレビュー）**:
   - `agent-review-once --new-dir` で一時ディレクトリを作り、手順 1 のブリーフを `<dir>/brief.md` へ書き出す。
   - 実行する（`AGENT_ROLE_SECOND_OPINION` 既定 `opposite` により、呼び出し元と逆の agent の最上位 tier `ultra` が read-only で診断し、構造化 JSON `root_cause` / `next_steps` / `session_health` を返す）:
     ```
     agent-review-once second-opinion --model ultra <dir>/brief.md
     ```
   - exit 0 なら、返却 JSON の全文を手順 3 へ渡す。

2. **フォールバック（`agent-review-once` 失敗時のみ・同一 agent subagent）**:
   `agent-review-once` が非 0 で失敗したら、失敗理由（stderr の `agent-review-once: failure: ...` 行）を記録したうえで、
   同一 agent の上位 tier fresh subagent（`heavy`: Claude=`Task(subagent_type: "general-purpose", model: "opus")` /
   agy=`invoke_subagent(TypeName: "research", Model: "pro")`）へ以下のテンプレートにブリーフを埋め込んで渡す（同一 agent subagent は `agy` の `Model` enum が `pro` 上限のため `heavy` を維持する）。
   （`agy` の `research` は read-only・no-network サンドボックスのため、再現コマンド実行が要る場合は親が実出力をブリーフへ含め、subagent はファイル読取で一次情報を検証し `send_message` で親へ返す）

```
あなたは行き詰まった調査・修正タスクの診断医である。依頼元 agent は長いセッションで
コンテキストが肥大化しており、その判断は汚染されている可能性がある。あなたの価値は
fresh context にある。

<ここにブリーフ全文を貼る>

ブリーフの「推測」セクションは仮説にすぎない。信用せず、以下を自分でやり直してから
判断せよ:

1. 一次情報(対象コード・git log/diff・テスト出力・公式 docs)を自分で読み直す。
   実行可能な環境なら再現コマンドやテストを自分で実行してよい（read-only サンドボックス環境では
   ファイル読取とブリーフの実出力で検証する）。ファイル編集は禁止。
2. 「事実」と「推測」を突き合わせ、推測が一次情報と乖離していないか検証する。

以下の 3 点を最終出力（`agy` の `research` subagent は `send_message`）として報告せよ:

1. 根本原因の仮説と根拠 — 一次情報の引用(ファイルパス:行、実出力)付きで。
2. 次のアプローチの提言 — 何をどの順で確認・修正すべきか具体的に。
3. 依頼元セッションの劣化診断 — 以下の兆候を検査し、「このまま継続可」か
   「仕切り直し推奨」かを明示して理由を述べよ:
   - ブリーフの推測が一次情報と乖離している(誤った前提の固定化)
   - 存在しない API・ファイル・挙動への言及(hallucination)
   - context rot / poisoning / distraction / confusion / clash に該当する兆候
     (過去の誤情報を引きずる、無関係な文脈に引きずられる、矛盾した前提の混在など)
```

### 3. report 提示と分岐

診断結果（`agent-review-once` の JSON またはフォールバック report）は**全文**をユーザーに提示する
（要約で潰さない — 要約力自体が劣化している可能性があるため）。フォールバックしたときは
`agent-review-once` の失敗理由も 1 行添える。

- **継続可**（JSON の `session_health.verdict == "continue"`、またはフォールバック report の「このまま継続可」） → 提言されたアプローチで作業を再開する。
- **仕切り直し推奨**（JSON の `session_health.verdict == "restart"`、またはフォールバック report の「仕切り直し推奨」） → 手順 4 へ。

### 4. 仕切り直し（ハンドオフ）

新たな修正は試みない。以下だけ実施して停止する。

1. `~/.claude/handoffs/<repo名>/YYYY-MM-DD-<topic>.md` にハンドオフ文書を書く。
   `<repo名>` は作業ツリー toplevel の basename（`git rev-parse --show-toplevel` の
   basename。linked worktree ならその worktree の dir 名）。repo の外に置くのは、
   どの repo でも gitignore 整備なしに使え、git status を汚さず、誤 commit も
   起きないため。
2. 文書の内容: 症状・確定事項・試行済みアプローチと結果・**sub-agent 診断 report の
   全文貼り付け**。推測を書く場合は「推測」ラベル必須。
3. ユーザーに案内する:
   「新セッション（または `/clear` 後）でこのハンドオフ文書を読ませて再開してください:
   `~/.claude/handoffs/<repo名>/<file>.md`」

---

コンテキストが肥大化したセッションでは「修正→動作確認で解決しない」が繰り返されても、
判断の誤りに agent 自身が気づけない。この skill はそれを fresh context の視点で断ち切る。
機械検知（hook）は意図的に持たない。劣化の判定は文脈依存で機械的な閾値に落としにくいため、
発動は自己申告と手動トリガーに任せる。
