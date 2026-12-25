---
name: harness-from-feedback
description: 作業中のユーザーの指摘・訂正を、その場の修正で終わらせず再発防止の恒久的な仕組み（.claude/rules / CLAUDE.md / lint / test / hook）へ変換したいとき。次セッション以降に自動で効かせる。「ハーネス化して」「再発防止して」「ルール化して」等の明示依頼でも発動する。
allowed-tools: Bash(agent-worktree *), Bash(agent-stop-bg *), Bash(agent-spinoff *), Bash(git rev-parse *), Bash(git worktree list), Read, Glob, Grep, SendMessage
---

# harness-from-feedback

作業中のユーザーの指摘を、恒久的なハーネス（rules / CLAUDE.md / lint / test / hook）へ変換する。
この skill 自身は **薄い**。実装・検証・コミット・マージはしない。要件を固め、自己完結プロンプトに
畳み、`agent-worktree` を直接起動して委譲する。委譲先は実装 → `local-review-loop`・`pr-bot-review` で review → `pr-automerge` で自律マージする。
配置先がグローバル（dotrc）で、今の session が dotrc 以外の repo にいるときは委譲せず、畳んだ内容を
handoff にして `agent-spinoff --global` で dotrc 側の独立 session へ渡して終わる（手順 5）。

設計の全体像は `docs/superpowers/specs/2026-06-30-harness-from-feedback-design.md`、worktree 運用は
`dot/claude/rules/session-scope.md`、rules の書き方は `dot/claude/rules/rule-authoring.md` を参照。

## Pre-fetched context

!`git worktree list`
!`git rev-parse --abbrev-ref HEAD`

## 不変条件

- 実装・検証・コミット・マージは**委譲先が担う**。この skill は要件確定とプロンプト畳み・起動まで。
- 子として委譲するのは、配置先が今の session と同じ repo のとき（リポジトリ固有の経路）だけ。
  repo をまたぐなら spinoff する（一般則と理由は `spin-off-session`「振り分け」）。他 repo の session から
  グローバル（dotrc）へ出す経路は handoff までで、HOW の確定と委譲は dotrc 側の session が担う。
- リポジトリ固有の経路は `delegate-to-worktree` を経由せず `agent-worktree` を直接呼ぶ（下の雛形が
  harness 固有の指示を含むため）。プロンプト先頭に `implement-and-review` の起動命令を置く（同じ起動規約）。
- マージは委譲先の `pr-automerge` が repo の保護ゲート（approve / required CI）に従って行う。
  ゲートの無い repo（dotrc に branch protection が無い場合を含む）では即マージし得る点に注意。
- 委譲プロンプトで**末尾の自己内省（harness-from-retrospective）をスキップ**させる。ハーネスタスク
  自身が内省で更なるハーネスを提案する再帰ノイズを避けるため（実装は人間承認ゲート越しなので
  ループにはならないが、低価値な提案が積もるのを防ぐ）。
- この skill が扱う artifact は rule / CLAUDE.md 追記 / lint / test / hook / allowlist（grant）。
  **grant を含む変更は委譲してよいが、委譲先に auto-merge させず人間の approve を待つ**。委譲
  プロンプトでは `local-review-loop`・`pr-bot-review` までは回させ、`pr-automerge` は呼ばせない（上の「マージは委譲先の
  `pr-automerge` が行う」の例外はここだけ）。条件と理由の正典は `pr-automerge` skill
  「grant 変更を含む PR は auto-merge させない」。ここへ再掲せず参照に留めるのは、規約の出所を
  1 つに保つため。

## 手順

1. **言語化**: 何を指摘されたか／どの誤挙動か／根本原因か を 1〜3 行で要約する。その場の症状でなく
   **根本原因に当てる**。

2. **強制レベル決定**（弱いが十分な仕組みを選ぶ。下にいくほど強い）:
   - 文脈依存の領域規約 → `.claude/rules/<topic>.md`（領域限定なら `paths` グロブ）
   - 常時オンの一行規約 → ルート `CLAUDE.md` に追記（肥大させない）
   - 機械判定できる規約 → lint ルール or チェックスクリプト
   - ロジックの正しさ → テスト追加
   - コマンド/ツール誤用 → ルール ＋ 必要なら PreToolUse フックでブロック

   ルールは順守が不完全な指針。縛り切りたいコストの高い必須事項は lint/test/hook へ昇格する。
   常時適用か文脈依存かの振り分けはこの skill が判断する（毎回ユーザーに問わない）。

3. **配置先判定**: 現プロジェクト固有なら現 repo の `.claude/`。横断的・個人の癖ならグローバル
   （dotrc）。**グローバル化のときだけユーザーに確認する**。

4. **プロンプト畳み**（自己完結。委譲先は会話履歴を持たない。委譲先の `implement-and-review` は
   設計確定済みを前提に動き brainstorm しないので、下の雛形どおり WHAT と `## 設計（HOW）` を
   分けて畳む）:
   - 先頭に `implement-and-review` 起動命令
   - 参照ファイルは worktree 内で完結させる。通常は本文へ畳み込む。畳めない未 commit・gitignore
     済みファイル（spec 等）は `--seed <path>` で worktree へ入れ相対パスで参照させる（新 worktree
     は指定 branch を checkout するだけで起動元の gitignore 済み・未 commit ファイルは伝播せず、
     承認待ちに落ちれば人間不在の委譲先が固まる。詳細は `delegate-to-worktree` 手順 2）
   - artifact 種別（rule / CLAUDE.md 追記 / lint / test / hook / allowlist）・配置パス・対象 repo
   - allowlist（grant）を含む場合は、**`local-review-loop`・`pr-bot-review` までは回し、`pr-automerge` は呼ばない**旨を
     明記する（不変条件のとおり。人間の approve を待つ）
   - 内容の骨子（理由ベースのソフト指針の本文。由来は番号で示さず、一般化して本文へ書く）
   - incident doc の扱い（対象 repo が dotrc 以外なら作らない等。置き場所・書き方は
     `dot/claude/rules/rule-authoring.md`「由来は一般化して本文に書き、経緯は incident doc に置く」節）
   - rule を書く場合は「**既存のルールファイル（リポジトリの `.claude/rules/*.md`、dotrc なら `dot/claude/rules/*.md`）を1つ Read して形式を踏襲せよ**」と指示する（Read 経由で `rule-authoring` メタルールを確実にトリガーさせるため）
   - `paths` グロブ（領域限定なら）
   - **受け入れ確認**: test/lint は過去の誤りを実際に捕まえること。ルールのみなら「どの状況で
     ロードされ何を防ぐか（paths と想定シナリオ）」を明記させる
   - コミットメッセージは指摘を参照する旨

   プロンプト雛形:

   ```
   implement-and-review を使って以下のハーネスを実装してください。

   ## やること（WHAT）
   - 指摘: <1〜3行の言語化（根本原因含む）>
   - artifact: <rule / CLAUDE.md / lint / test / hook / allowlist>
   - 受け入れ確認: <test/lint が過去の誤りを捕まえる / rule のロード条件と防げるシナリオ>

   ## 設計（HOW）
   - 配置: <パス>（対象 repo: <現 repo or dotrc>）
   - 内容の骨子: <理由付きソフト指針の本文（由来は一般化して本文へ。番号ポインタは書かない）>
   - incident doc: <作る/作らないは対象 repo で決まる。範囲・置き場所・書き方は dot/claude/rules/rule-authoring.md「由来は一般化して本文に書き、経緯は incident doc に置く」節に従う>
   - rule の場合: 既存のルールファイル（.claude/rules/*.md、dotrc なら dot/claude/rules/*.md）を1つ Read して形式（paths/理由併記/ソフト指針）を踏襲すること
   - commit: 指摘を参照したメッセージで

   ## 進め方
   1. 設計は確定済み。brainstorm せず実行に入る
   2. 実装し、受け入れ確認を満たす
   3. local-review-loop で review して PR を出し、pr-bot-review で review、merge してよければ pr-automerge で merge
      （allowlist（grant）を含む場合はここを「local-review-loop で review して PR を出し、pr-bot-review で review する。
      pr-automerge は呼ばない。人間の approve を待つ」に差し替える）
   4. PR を出したら、この指摘を観測として残す。本文を harness template の見出し
      （やること（WHAT）/ 設計（HOW）/ 受け入れ確認 / 由来）で書き、
      `gh-issue-file --kind harness --title <title> --body-file <path> --resolved-by <PR-URL>`
      で起票する（close 済みで入る）。具体名（組織名・repo 名・サービス名など）を書かない
   5. これはハーネスタスクなので、末尾の自己内省（harness-from-retrospective）はスキップする
   ```

   手順 4 の観測は、その場で直した指摘も直近 30 日の件数に数えさせるためにある。局所修正の後も
   同じ系統の観測が増えるなら、それ自体が構造的な改善が要る信号になり、日次の crawler が
   グループとして委譲する（`docs/design/agent-issue-workflow.md`「流れ」）。

5. **起動**: 配置先と今の session の repo で経路が分かれる。
   - **リポジトリ固有**（配置先が今の session の repo。dotrc の session からグローバルへ出す場合を含む）:
     `agent-worktree` を直接呼ぶ。branch は `harness/<slug>`、name は `harness-<slug>`
     （`[A-Za-z0-9_-]+`、pre-fetch した worktree 一覧と衝突しない名に）。
     委譲先は `delegate-to-worktree` と同じ B の役なので、上位 tier `--model heavy` でモデルを固定する。
     `agent-worktree --model heavy [--seed <path>]... harness-<slug> -b harness/<slug> -- "<prompt>"`
   - **グローバル（dotrc）を他 repo の session から**: 委譲せず `agent-spinoff --global` で dotrc 側の
     独立 session を起こす。handoff の書き方は `spin-off-session` 手順 3 に従い、手順 1〜3 の言語化・
     強制レベル・配置判断と、手順 4 で畳んだ内容を HOW の素案として入れる。素案の先頭に
     `implement-and-review` の起動命令は置かない（切り出し先が委譲せず自分で実装に入ってしまうため）。
     手順 6・7 はこの経路では適用せず、起動後は `spin-off-session` 手順 4 の `window` / `attach` 行と、
     手順 1〜3 の要約を伝えて終わる。

   **issue 起点で起こす場合**は branch / name を `task-<N>-<slug>` にし（`<slug>` は issue の title を
   そのまま写さず、勤務先由来の具体名を入れない）、委譲プロンプトへ
   「PR 本文・commit message に `Closes #<N>` や issue 番号を書かないこと」に加え、issue の URL・issue repo の
   名前も PR 本文・title・commit message・差分に書かず、PR の title に勤務先由来の具体名を入れないことを
   明記する（手順 4 の観測の起票は、issue 起点でも行う）。起票は `gh-issue-file` 経由で行い、生の `gh issue create` は使わない
   （`dot/claude/rules/issue-workflow.md`）。merge 後の close は crawler が行う。dotrc 以外の repo が
   対象なら人が close する（同 §6）。

6. **報告して終了**（fire-and-forget。リポジトリ固有の経路のみ）: `agent-worktree` の出力（worktree / branch / agent / session /
   model / report-to / attach コマンド）をそのまま伝え、加えて以下を簡潔に報告する:
   - 捕捉した指摘（言語化）
   - 置いた場所（rules / CLAUDE.md / lint / test / hook）と対象 repo
   - ロードされる条件（paths と想定シナリオ。rule の場合）
   - branch 名とマージ方法（委譲先が local-review-loop → PR 作成 → pr-bot-review → pr-automerge まで自走。マージは保護ゲート依存。
     ただし allowlist（grant）を含む場合は pr-bot-review の終了（収束または停止）で止まるので、**人間の approve と merge が
     要る**旨を報告する）
   - マージ後の後始末: 委譲ブランチ／worktree は手順 7 で `agent-stop-bg` の後に `git-reap-gone` で
     片付ける（確認不要。`delegate-to-worktree` 手順 6）

7. **報告を受け取ったら**（リポジトリ固有の経路のみ）: 委譲先は `implement-and-review` 手順 6 に従い完了・不足・中断を報告する。
   扱いは `delegate-to-worktree` 手順 6 と同じ（返信・完了報告を受けた後の `agent-stop-bg` と
   `git-reap-gone` での後片付け・permission 承認を代行しないところまで）。ここへ再掲せず参照に留めるのは、
   規約の出所を 1 つに保つため（二重管理でズレると、委譲先が返信を待ったまま行き止まりになる）。
