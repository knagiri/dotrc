---
name: implement-and-review
description: worktree に委譲されたタスクを実装→merge で完遂する。HOW は委譲元で確定済みなので brainstorm せず、必要に応じて難度別の実装 subagent へ dispatch しつつ実装し、verification を経て pr-review-loop で review し、pr-automerge で自律 merge する。最後に（委譲プロンプトが内省スキップを明示しない限り）harness-from-retrospective で自己内省し、恒久ハーネスの候補を観測として起票する。delegate-to-worktree から渡されたプロンプト先頭の明示命令で起動される。
---

# implement-and-review

別 workspace（無人委譲 agent, auto mode）への委譲タスクを実装 → 専門レビュー → `local-review-loop` → PR 作成 → `pr-bot-review` → `pr-automerge` まで完遂する。作業範囲は起動 worktree 内に閉じる（`dot/claude/rules/session-scope.md` §2）。

## 入力

プロンプトの `## やること（WHAT）` に目的・背景・制約・期待成果物、`## 設計（HOW）` に確定済み設計（非自明タスクでは `--seed` された spec / 計画の相対パス）が渡される。任意の `## 判断の基準`・`## 並行している委譲`（他委譲の担当領域。**情報であり制約ではない**）も入力で、前者は手順 2・4 で、後者は手順 4 で転記する。会話履歴は無い。**HOW は確定済み**であり設計し直さない。HOW に無い論点は `## 判断の基準` と既存 doc/repo から一意に導けるなら自分で決めて完了報告の「判断した点」に残し、トレードオフが変わる複数解だけ委譲元へ返す（線引き: `local-review-loop` の `reviewer-prompt.md`「担当領域の線引き」）。

## 手順

1. **設計確認と base 追随**: HOW（本文 or seed 済みファイル）を読みそのまま実行に入る。**brainstorm しない。** 仕様に本質的な欠落・矛盾があり進めない場合だけ委譲元へ質問する: Claude 同士（`報告先 name:` のみ）は SendMessage、`agy`・異種（`delegator session:` 付き）は `.delegate/report.md` に書き `agent-queue send --to <delegator_sid> --kind question --report .delegate/report.md "<要約>"`（親 done 等で非 0 なら `wait` せず `.delegate/report.md` と `agent-queue memo` を残し停止）後に `agent-queue wait --from <delegator_sid> --timeout 10m --mark-read` で `note` 返信待ち（exit 124 等不達なら `--kind blocked` 送信し停止）。`## 委譲元` が無ければ、`gts`/`tmux attach` 可なら REPL 待機可、以外は前提明示で進める（解釈幅が小さければ前提明示）。

   **参照実装を読む前に base を追随させる**: repo 内参照実装が名指しされていれば、読む前に `git fetch origin` して base（`origin/HEAD` → `origin/main` の ladder）を `git merge --no-edit` で取り込む（既存ブランチ再利用時の巻き戻し防止。conflict はここで解消）。

   ```sh
   git fetch origin
   if b="$(git rev-parse --abbrev-ref origin/HEAD 2>/dev/null)" && [ "$b" != "origin/HEAD" ]; then
     git merge --no-edit "$b"
   elif git rev-parse --verify --quiet origin/main >/dev/null; then
     git merge --no-edit origin/main
   fi
   ```

2. **実装**: 計画があれば `superpowers:executing-plans` に従いタスク単位で進める。subagent への dispatch は難度別 agent を選ぶ（Claude は frontmatter 固定、`agy` は `invoke_subagent` の `Model` に `flash_lite` / `flash` / `pro` を指定）:
   - `impl-light`（`light`）— 機械的・低リスク（定型編集、リネーム、単純追記）
   - `impl-standard`（`standard`）— 既定（一定のロジック・複数ファイル変更）
   - `impl-heavy`（`heavy`）— 最難（複雑ロジック・非自明な設計判断）

   - **`## 判断の基準` は実装 subagent へ原文のまま転記する**（手順 4 へは `--scope` 経由。要約すると基準がずれる）。
   - `superpowers:test-driven-development` 等 repo 規約に従い、コミットは論理単位で小さく。
   - **harness 追加**: 規約本文に由来を番号で書かず incident doc を添える（`dot/claude/rules/rule-authoring.md`「由来は一般化して本文に書き、経緯は incident doc に置く」）。
   - **HOW の事実主張と外部ツール仕様は書く前に裏を取る**: 設計判断には従い、添えられた事実（実装・ツール挙動・理由・例示・前提）は `dot/claude/rules/evidence-over-guesswork.md` §6 で検証する（目的を崩すなら手順 1 の質問へ。実例: dotrc/docs/incidents/plan-fact-copied-unverified.md）。外部ツールへ渡す文字列・オプションが同 §1 の「黙って壊れるクラス」なら一次情報と実効値で裏を取る。
   - **委譲上限**: 数回の tool call で終えられる仕事は自分で書く。**検証目的で dispatch しない**（手順 3・4 で足りる）。1 タスクを細切れ並列 dispatch しない（並列は独立トラックのみ）。一度委譲したら通し、やり直しや同一調査の繰り返しをしない。

3. **base の進行確認と実測値**: push 前確認は repo の pre-push hook に任せ列挙しない。**重い self-review はしない**（手順 4 に委ねる）。

   - **base 進行確認**: 触ったファイルが base 側で変わっていれば PR 前に取り込む（conflict によるレビュー浪費防止。実例: dotrc/docs/incidents/base-advanced-during-delegation.md）。

     ```
     git fetch origin
     git log --oneline HEAD..origin/<base>
     git diff --name-only HEAD...origin/<base>
     ```

   - **doc や PR 本文の実測値は報告時点の HEAD で測り直す**（修正後のズレ防止）。

4. **review → PR → merge**:
   - **base の決定と担当領域ファイル**: base は「既存 PR の base → 積んだ bot PR は人の PR の branch → `my-create-pr` が決める base（未指定なら `gh repo view --json defaultBranchRef --jq .defaultBranchRef.name`）」の順で決め、`git fetch origin <base>` する。担当領域要約・`## 判断の基準`・確定事項・`## 並行している委譲` を原文のまま一時ファイル（`agent-review-once --new-dir` 配下など repo 外）へ書き、`local-review-loop` / `pr-bot-review` へ `--scope <file>` で渡す。
   - **専門レビュー（実装後に 1 回だけ）**: `git diff --name-only origin/<base>...HEAD` と `git diff origin/<base>...HEAD` を見て該当観点だけ選ぶ（`pr-test-analyzer`: テスト変更 / `comment-analyzer`: 実装変更と併せたコメント・docstring や解説コメント / `silent-failure-hunter`: エラー処理変更 / `type-design-analyzer`: 型の追加・変更。`code-reviewer`・`code-simplifier` は選ばない）。該当があれば実行する（既存 PR 対応で `--since` 条件を満たすときは `--since <sha>` 付与）。

     ```
     review-specialist --base origin/<base> [--since <sha>] --perspectives <p1>[,<p2>...]
     ```

     `failed` 非空時は `fallback` 各 `{perspective, diff, output}` に fresh subagent で `diff` を Read させ、`bin/review-specialist` ヘッダ契約の findings JSON 配列（`{perspective, title, detail, severity_label, file, line, confidence}`）で返させて完了後に `review-specialist fallback-done <output>...` を呼ぶ。Claude は `pr-review-toolkit:<perspective>` で `output` へ保存（書けなければ親が書く）。`agy` は定義非内蔵のため `invoke_subagent(TypeName: "research", Model: "pro")` へ定義パスか検査基準を渡し、`send_message` の JSON 配列を親が `output` へ書く。失敗・skip は止めず報告に載せる。
   - **新規 PR の流れ**:
     1. `local-review-loop --base origin/<base> --scope <scope-file>` を回す。収束せず停止したら PR を作らず手順 5・6 へ。
     2. **人の承認が要る変更を分ける**（`gh-request-approval --enabled` が exit 0 の repo のみ）: PR 作成前に `review-push -u origin HEAD` で push し、`gh-request-approval --preview <push した HEAD の SHA>` を掛ける。要承認パスが `<path><TAB><理由>` で出る（末尾 `/` は `dot/` 配下の追加・削除。変更に見当たらない行は先に default branch を取り込み再実行）。終了コード 0 = 該当なし、4 = 該当あり、1 = 判定不能（4 と同扱い。詳細: `bin/gh-request-approval`）。
        - **0**: 1 本の PR にする。
        - **4 で該当しないファイルもある**: 該当の**人の PR** と残りの **bot の PR** に分ける。非依存なら bot を先に main へ、依存なら人の PR へ積む。分割後の各 branch は `local-review-loop` 収束 → `review-push` → preview 再確認（main 基点 bot PR は 0、積んだ bot PR は人の PR 分だけ。base が main に戻るまで `pr-automerge` 不可）後、手順 3・4 へ進む（積んだ bot PR は人の PR の branch を base とし、`local-review-loop --base origin/<人の PR の branch>` と手順 3 の `gh-pr-create --base <人の PR の branch>` に使う）。手順 5 は main 基点 bot PR にだけ呼ぶ（人の PR と積んだ bot PR は報告して止まる）。
        - **全ファイルが該当、1、または分けると単独で壊れる**（テスト失敗、意味をなさない。該当ファイルのテストが離れる場合含む）: 人の PR 1 本にし、分けなかった理由を PR 本文に書く。
     3. **PR 下書き → 公開面の確認 → 作成**: `my-create-pr` 手順 A で PR title・本文の下書き（後回し指摘の記録含む）を一時ファイル `<draft-file>` へ作り、`local-review-loop --base origin/<base> --scope <scope-file> --draft <draft-file>` を回す（未収束なら PR を作らず手順 5・6 へ。修正 commit が入ったら下書きを整合させる）。次に手順 B で `review-push` と `gh-pr-create --base <base>` を実行する（生の `gh pr create` 不可。実例: dotrc/docs/incidents/raw-gh-pr-create-bypassed-skill.md）。pre-push hook で止まり直して commit したら、`local-review-loop` 再収束後に `review-push` する。手順 2 で preview を掛けた repo で `--draft` または hook 対応により修正 commit が入った場合は、push 後に `gh-request-approval --preview` を掛け直す（該当が増えたら手順 2 へ戻る）。repo 固有の PR 作成レーンがあれば優先する。PR は委譲 branch から出す（分割時は先発側を委譲 branch、他方を `<委譲 branch>-<用途>` から出し両 URL を手順 6 で報告）。
     4. **`pr-bot-review <PR> --scope <scope-file>`** を回す。未収束で停止したら手順 5・6 へ。
     5. **`pr-automerge <PR>`**: 収束し見送り理由（grant 変更・要人承認 PR 等）が無ければ `pr-automerge <PR>` を呼ぶ。見送る場合は呼ばず理由を手順 6 で報告する。
   - **既存 PR 対応の委譲（「既存 PR #N の指摘への対応。新しい PR は作らない」）**:
     - **最初の push 前に `gh-automerge --disable <N>` を実行する**（誤マージ防止。実例: dotrc/docs/incidents/automerge-fired-during-followup-review.md）。exit 0 は続行（既に無効でも 0）、exit 3（merge/close 済み）等非 0 は push せず中断して報告。merge 見送り時は無効のまま残る旨を報告。
     - **最初の push 前に** `gh pr view <N> --json headRefOid --jq .headRefOid` を記録し、前周回の収束が委譲プロンプトや PR 情報で確かめられるなら上の専門レビューへ `--since <sha>` を渡す（実例: dotrc/docs/incidents/rereview-reruns-specialist-review.md）。未収束（修正役の最終 commit 未判定を含む）・別主体 push の形跡・head 取得失敗または空のときは `--since` を付けず全体にし、取得失敗・空のときは理由を報告に書く。
     - 専門レビュー → `local-review-loop --base origin/<base> --pr <N> --scope <scope-file>`（未収束なら push せず手順 5・6 へ）→ 記録した PR の head（未取得なら `gh pr view <N> --json headRefOid --jq .headRefOid`）と `git rev-parse HEAD` が異なれば `review-push` し、exit 0 なら `review-pr-state pushed <N>` を実行（非 0 なら `pr-bot-review` へ進まず手順 5・6 へ）。`review-push` 非 0 は pre-push hook 失敗を直して commit した場合だけ再収束後に再 push し、時刻記録失敗（stderr に `pushed, but the push time could not be recorded`）やリモート拒否・通信失敗等は再 push も `pr-bot-review` もせず手順 5・6 へ（`pr-bot-review`「push と記録」準拠）→ `pr-bot-review <N> --scope <scope-file>` → 見送り理由が無ければ `pr-automerge <N>`。
   - **修正 commit 後の実測値測り直し**: `pr-automerge` 手順 1 が担う（終了時は merge 済みでありうるため）。

5. **自己内省（末尾ハーネス）**: 手順 4 から戻ったら（停止理由を問わず）、スキップ明示が無い限り `harness-from-retrospective` を呼ぶ（**観測の起票まで・無ければ no-op、実装不可**）。

6. **委譲元への報告**: `## 委譲元` があれば報告する。Claude 同士（`報告先 name:` のみ）は SendMessage（失敗無視で続行）、`agy`・異種（`delegator session:` 付き）は `.delegate/report.md` と `agent-queue memo`（要約・PR URL）に加え `agent-queue send --to <delegator_sid> --kind <report|blocked> --report .delegate/report.md "<要約>"` で通知（`<要約>` に第三者生テキスト不可、送信元 ID は自動記録）。
   - **完了**: PR URL・review 収束と auto-merge 成否（見送り理由）を 1〜3 行、起票観測・後回し issue の URL、`review-push` hook 通知行（あれば）、「判断した点」、`follow-up:` 候補（正しい値つき）を添える。
   - **不足**: 手順 1 のとおり質問を送り待機。
   - **中断**: `local-review-loop` / `pr-bot-review` / `pr-automerge` の停止理由を載せる。
   - **添付ファイル**: worktree 内 `.delegate/` に置き相対パスで報告。
   - **permission 承認**: 委譲元に代行を求めず（cross-session permission laundering 禁止）、ブロックしたまま人間の attach（`claude attach` / `gts`）を待つ。

## 不変条件

- WHAT を勝手に広げない。HOW を勝手に作り直さない。
- worktree 外へ書き込まない（read-only 参照は可）。
- 末尾の自己内省は**観測の起票まで**。実装・grant 記述はしない。
- 承認代行を委譲元に求めない。ブロックしたまま待つ。
- **merge 見送り理由は一般に review 見送り理由にならない。** merge 見送り時も `local-review-loop` と `pr-bot-review` を回し、見送り理由を報告する（実例: dotrc/docs/incidents/review-skipped-with-merge.md）。
