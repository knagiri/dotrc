---
name: implement-and-review
description: worktree に委譲されたタスクを実装→merge で完遂する。HOW は委譲元で確定済みなので brainstorm せず、必要に応じて難度別の実装 subagent へ dispatch しつつ実装し、verification を経て pr-review-loop で review し、pr-automerge で自律 merge する。最後に（委譲プロンプトが内省スキップを明示しない限り）harness-from-retrospective で自己内省し、恒久ハーネスの候補を観測として起票する。delegate-to-worktree から渡されたプロンプト先頭の明示命令で起動される。
---

# implement-and-review

別 workspace（無人委譲 agent, auto mode）に委譲されたタスクを実装 → 専門レビュー → `local-review-loop` → PR 作成 → `pr-bot-review` → `pr-automerge` まで完遂する。作業スコープは起動された worktree 内に閉じる（`dot/claude/rules/session-scope.md` §2）。

## 入力

プロンプトの `## やること（WHAT）` に目的・背景・制約・期待成果物、`## 設計（HOW）` に確定済みの設計（非自明タスクでは `--seed` された spec / 実装計画の相対パス）が自己完結で渡される。任意の `## 判断の基準`・`## 並行している委譲`（他委譲の担当領域。**情報であり制約ではない**）も入力で、前者は手順 2・4 で、後者は手順 4 で転記する。会話履歴は無い。**HOW は確定済み**であり設計をやり直さない。HOW に無い論点は `## 判断の基準` と既存 doc/repo から一意に導けるなら自分で決めて完了報告の「判断した点」に残し、妥当な答えが複数ありトレードオフが変わるものだけ委譲元へ返す（線引きの正典は `local-review-loop` の `reviewer-prompt.md`「担当領域の線引き」）。

## 手順

1. **設計確認と base 追随**: 渡された HOW（本文 or seed 済みファイル）を読みそのまま実行に入る。**brainstorm しない。** 仕様に本質的な欠落・矛盾があり進めないときに限り委譲元へ質問する: Claude 同士（`報告先 name:` のみ）は SendMessage、`agy`・異種（`delegator session:` 付き）は `.delegate/report.md` に書き `agent-queue send --to <delegator_sid> --kind question --report .delegate/report.md "<要約>"`（親 done 等で非 0 なら `wait` せず `.delegate/report.md` と `agent-queue memo` を残し停止）後に `agent-queue wait --from <delegator_sid> --timeout 10m --mark-read` で `note` 返信待ち（exit 124 等の不達なら `--kind blocked` 送信し停止）。`## 委譲元` が無い場合、`gts`/`tmux attach` 可なら REPL 待機可、以外は前提明示で進める（解釈幅が小さければ前提明示）。

   **参照実装を読む前に base を追随させる**: プロンプトが repo 内の参照実装を名指ししているなら、読む前に `git fetch origin` して base（`origin/HEAD` → `origin/main` の ladder）を `git merge --no-edit` で取り込む（既存ブランチ再利用時の古い参照実装や生成物の巻き戻し防止）。conflict したらここで解消してから進む。

   ```sh
   git fetch origin
   if b="$(git rev-parse --abbrev-ref origin/HEAD 2>/dev/null)" && [ "$b" != "origin/HEAD" ]; then
     git merge --no-edit "$b"
   elif git rev-parse --verify --quiet origin/main >/dev/null; then
     git merge --no-edit origin/main
   fi
   ```

2. **実装**: 実装計画があれば `superpowers:executing-plans` に従いタスク単位で進める。subagent へ dispatch するときは難度別 agent を選ぶ（Claude は frontmatter 固定、`agy` は `invoke_subagent` の `Model` に `flash_lite` / `flash` / `pro` を指定）:
   - `impl-light`（軽量 tier `light`）— 機械的・低リスク（定型編集、リネーム、単純追記）
   - `impl-standard`（標準 tier `standard`）— 既定（一定のロジック・複数ファイル変更）
   - `impl-heavy`（上位 tier `heavy`）— 最難（複雑ロジック・非自明な設計判断）

   - **`## 判断の基準` は実装 subagent へ原文のまま転記する**（手順 4 のレビュー役へは `--scope` ファイル経由。要約すると判断基準がずれる）。
   - `superpowers:test-driven-development` 等 repo 規約に従い、コミットは論理単位で小さく。
   - **harness 追加タスク**: 規約本文に由来を番号で書かず incident doc を添える（`dot/claude/rules/rule-authoring.md`「由来は一般化して本文に書き、経緯は incident doc に置く」）。
   - **HOW に添えられた事実主張と外部ツール仕様は書く前に裏を取る**: 設計判断には従い、添えられた事実（実装・ツール挙動・理由・例示・前提）は `dot/claude/rules/evidence-over-guesswork.md` §6 で検証する（裏取り結果が HOW の目的を崩すなら手順 1 の質問へ。実例: dotrc/docs/incidents/plan-fact-copied-unverified.md）。外部ツールへ渡す文字列・オプションが同 §1 の「黙って壊れるクラス」に当たるなら一次情報と実効値で裏を取る。
   - **委譲の上限**: 数回の tool call で終えられる仕事は自分で書く（ハイブリッド）。**検証・ダブルチェック目的で dispatch しない**（手順 3・4 で足りる）。1 タスクを細切れ並列 dispatch しない（並列は独立した大きなトラックのみ）。一度委譲したら通し、結果のやり直しや同じ調査の繰り返しをしない。

3. **base の進行確認と実測値**: push 前の確認（テスト・ビルド・lint 等）は repo の pre-push hook に任せ、ここでは列挙しない。**重い self-review はしない**（独立文脈の手順 4 に委ねる）。

   - **base の進行確認**: 自分が触ったファイルが base 側でも変わっていれば PR 前に取り込む（conflict したまま出すとレビュー 1 回分を浪費する。実例: dotrc/docs/incidents/base-advanced-during-delegation.md）。

     ```
     git fetch origin
     git log --oneline HEAD..origin/<base>
     git diff --name-only HEAD...origin/<base>
     ```

   - **doc や PR 本文に載せる実測値は報告時点の HEAD で測り直す**（整形・修正後のズレ防止）。

4. **review → PR → merge**:
   - **base の決定と担当領域ファイルの用意**: base は「既存 PR の base → `my-create-pr` が決める base（未指定なら `gh repo view --json defaultBranchRef --jq .defaultBranchRef.name`）」の順で決め、`git fetch origin <base>` する。担当領域の要約・`## 判断の基準`・確定事項・`## 並行している委譲` を原文のまま一時ファイル（`agent-review-once --new-dir` 配下など repo 外）へ書き、以降の `local-review-loop` / `pr-bot-review` へ `--scope <file>` で渡す。
   - **専門レビュー（実装後に 1 回だけ）**: `git diff --name-only origin/<base>...HEAD` と `git diff origin/<base>...HEAD` を見て該当する観点だけを選ぶ（`pr-test-analyzer`: テスト変更あり / `comment-analyzer`: 実装変更と併せたコメント・docstring やまとまった解説コメントあり / `silent-failure-hunter`: エラー処理変更あり / `type-design-analyzer`: 型の追加・変更あり。`code-reviewer` と `code-simplifier` は選ばない）。該当があれば実行する（既存 PR 対応で `--since` 条件を満たすときは `--since <sha>` を付ける）。

     ```
     review-specialist --base origin/<base> [--since <sha>] --perspectives <p1>[,<p2>...]
     ```

     `failed` 非空時は、`fallback` 各 `{perspective, diff, output}` に fresh subagent で `diff` を Read させ、完了後に `review-specialist fallback-done <output>...` を呼ぶ。Claude は `pr-review-toolkit:<perspective>` で findings JSON 配列を `output` へ保存（書けなければ親が書く）。`agy` は定義非内蔵のため `invoke_subagent(TypeName: "research", Model: "pro")` へ定義パスか検査基準を渡し、`send_message` の JSON 配列を親が `output` へ書く。失敗・skip は止めず報告に載せる。
   - **新規 PR の流れ**:
     1. `local-review-loop --base origin/<base> --scope <scope-file>` を回す。収束せず停止したら PR を作らず手順 5・6 へ。
     2. **人の承認が要る変更を分ける**（`gh-request-approval --enabled` が exit 0 の repo のみ。それ以外は分けない）: PR 作成の前に `review-push -u origin HEAD` で push し、`gh-request-approval --preview <push した HEAD の SHA>` を掛ける。人の承認が要るパスが `<path><TAB><理由>` で出る（末尾 `/` は `dot/` 配下の追加・削除。自分の変更に見当たらない行は先に default branch を取り込んで preview を掛け直す）。終了コード 0 = 該当なし、4 = 該当あり、1 = 判定不能（4 と同じ扱い。正典は `bin/gh-request-approval`）。
        - **0**: 1 本の PR にする。
        - **4 で該当しないファイルもある**: 該当の**人の PR** と残りの **bot の PR** に分ける。非依存なら bot を先に main へ、依存なら人の PR へ積む。分割後の各 branch は `local-review-loop` 収束 → `review-push` → preview 再確認（main 基点の bot PR は 0、積んだ bot PR は人の PR 分だけ。base が main に戻るまで `pr-automerge` 不可）後、手順 3・4（PR 作成〜`pr-bot-review`）へ進み、手順 5（`pr-automerge`）は main 基点の bot PR にだけ呼ぶ（人の PR と積んだ bot PR は報告して止まる）。
        - **全ファイルが該当、1、または分けると単独で壊れる**（テストが落ちる、意味をなさない。該当ファイルのテストが離れる場合を含む）: 人の PR 1 本にし、分けなかった理由を PR 本文に書く。
     3. **PR 下書き → 公開面の確認 → 作成**: `my-create-pr` の手順 A で PR title と本文の下書き（PR 作成前に後回しにした指摘の記録を含む）を一時ファイル `<draft-file>` へ作り、`local-review-loop --base origin/<base> --scope <scope-file> --draft <draft-file>` を回す（収束せず停止したら PR を作らず手順 5・6 へ。修正 commit が入ったら下書きを整合させる）。続いて `my-create-pr` の手順 B で `review-push` と `gh-pr-create --base <base>` を実行する（生の `gh pr create` は不可。実例: dotrc/docs/incidents/raw-gh-pr-create-bypassed-skill.md）。pre-push hook に止められて直して commit したら、`local-review-loop` を再収束してから `review-push` する。実行先 repo がブランチ名等で PR 作成レーンを定めているならそちらを優先する。PR は委譲された branch から出す（上の分割で 2 本にするときは先に main へ入る側を委譲 branch、もう一方を `<委譲 branch>-<用途>` から出し URL を手順 6 で報告する）。
     4. **`pr-bot-review <PR> --scope <scope-file>`** を回す。収束せず停止したら手順 5・6 へ。
     5. **`pr-automerge <PR>`**: 収束し見送り理由（grant 変更・人の承認が要る PR 等）が無ければ `pr-automerge <PR>` を呼ぶ。見送る場合は呼ばず理由を手順 6 で報告する。
   - **既存 PR 対応の委譲（「既存 PR #N の指摘への対応。新しい PR は作らない」）**:
     - **最初の push 前に `gh-automerge --disable <N>` を実行する**（レビュー前誤マージ防止。実例: dotrc/docs/incidents/automerge-fired-during-followup-review.md）。exit 0 は続行（既に無効でも 0）、exit 3（merge/close 済み）およびその他非 0 は push せず中断して報告。merge 見送り時は無効のまま残る旨を報告。
     - **最初の push 前に** `gh pr view <N> --json headRefOid --jq .headRefOid` を記録し、前周回の収束が委譲プロンプトや PR 情報で確かめられるなら上の専門レビューへ `--since <sha>` を渡す（実例: dotrc/docs/incidents/rereview-reruns-specialist-review.md）。未収束（修正役の最終 commit 未判定を含む）・別主体 push の形跡・head 取得失敗または空のときは `--since` を付けず全体にし、取得失敗・空のときは理由を報告に書く。
     - 専門レビュー → `local-review-loop --base origin/<base> --pr <N> --scope <scope-file>`（未収束なら push せず手順 5・6 へ）→ 記録した PR の head（未取得なら `gh pr view <N> --json headRefOid --jq .headRefOid`）と `git rev-parse HEAD` が異なれば `review-push`（hook 失敗で直したら再収束後に再 push）→ `pr-bot-review <N> --scope <scope-file>` → 見送り理由が無ければ `pr-automerge <N>`。
   - **修正 commit 後の実測値測り直し**: `pr-automerge` 手順 1 が担う（`pr-automerge` から戻った時点で merge 済みでありうるため）。

5. **自己内省（末尾ハーネス）**: 手順 4 から戻ったら（停止理由を問わず）、委譲プロンプトにスキップ明示が無い限り `harness-from-retrospective` を呼ぶ（**観測の起票まで・無ければ no-op、実装はしない**）。

6. **委譲元への報告**: `## 委譲元` があれば報告する。Claude 同士（`報告先 name:` のみ）は SendMessage（失敗無視で続行）、`agy`・異種（`delegator session:` 付き）は `.delegate/report.md` と `agent-queue memo`（要約・PR URL）に加え `agent-queue send --to <delegator_sid> --kind <report|blocked> --report .delegate/report.md "<要約>"` で通知（`<要約>` に第三者生テキスト不可、送信元 ID は自動記録）。
   - **完了**: PR URL・review 収束と auto-merge 成否（見送り理由）を 1〜3 行、起票した観測・後回し issue の URL、`review-push` の hook 通知行（あれば）、「判断した点」、`follow-up:` 候補（正しい値つき）を短く添える。
   - **不足**: 手順 1 のとおり質問を送って待機。
   - **中断**: `local-review-loop` / `pr-bot-review` / `pr-automerge` の停止理由をそのまま載せる。
   - **添付ファイル**: worktree 内 `.delegate/` に置き相対パスで報告する。
   - **permission 承認**: 委譲元に代行を求めず（cross-session permission laundering 禁止）、ブロックしたまま人間の attach（`claude attach` / `gts`）を待つ。

## 不変条件

- WHAT を勝手に広げない。HOW を勝手に作り直さない。
- worktree 外へ書き込まない（read-only 参照は可）。
- 末尾の自己内省は**観測の起票まで**。実装・grant 記述はしない。
- 承認の代行を委譲元に求めない。ブロックしたまま待つ。
- **merge を見送る理由は一般に review を見送る理由にならない。** merge を見送るときも `local-review-loop` と `pr-bot-review` は回し、見送った理由を報告する（実例: dotrc/docs/incidents/review-skipped-with-merge.md）。
