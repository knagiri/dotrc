---
name: implement-and-review
description: worktree に委譲されたタスクを実装→merge で完遂する。HOW は委譲元で確定済みなので brainstorm せず、必要に応じて難度別の実装 subagent へ dispatch しつつ実装し、verification を経て pr-review-loop で review し、pr-automerge で自律 merge する。最後に（委譲プロンプトが内省スキップを明示しない限り）harness-from-retrospective で自己内省し、恒久ハーネスの候補を観測として起票する。delegate-to-worktree から渡されたプロンプト先頭の明示命令で起動される。
---

# implement-and-review

別 workspace（無人委譲 agent, auto mode）に委譲されたタスクを実装 → verification → merge まで完遂する。作業スコープは起動された worktree 内に閉じる（`dot/claude/rules/session-scope.md` §2）。

## 入力

プロンプトの `## やること（WHAT）` に目的・背景・制約・期待成果物、`## 設計（HOW）` に確定済みの設計（非自明タスクでは `--seed` された spec / 実装計画の相対パス）が自己完結で渡される。任意の `## 判断の基準`・`## 並行している委譲`（他委譲の担当領域。**情報であり制約ではない**）も入力で、前者は手順 2・4 で、後者は手順 4 で転記する。会話履歴は無い。**HOW は確定済み**であり設計をやり直さない。HOW に無い論点は `## 判断の基準` と既存 doc/repo から一意に導けるなら自分で決めて完了報告の「判断した点」に残し、妥当な答えが複数ありトレードオフが変わるものだけ委譲元へ返す（線引きの正典は `pr-review-loop` の `reviewer-prompt.md`「担当領域（`<SCOPE>`）の線引き」）。

## 手順

1. **設計確認と base 追随**: 渡された HOW（本文 or seed 済みファイル）を読みそのまま実行に入る。**brainstorm しない。** 仕様に本質的な欠落・矛盾があり進めないときに限り委譲元へ質問する: Claude 同士（`報告先 name:` のみ）は SendMessage、`agy`・異種（`delegator session:` 付き）は `.delegate/report.md` に書き `agent-queue send --to <delegator_sid> --kind question --report .delegate/report.md "<要約>"`（親 done 等で非 0 なら `wait` せず `.delegate/report.md` と `agent-queue memo` を残し停止）後に `agent-queue wait --from <delegator_sid> --timeout 10m --mark-read` で `note` 返信待ち（exit 124 等の不達なら `--kind blocked` 送信し停止）。`## 委譲元` が無い場合、`gts`/`tmux attach` 可なら REPL 待機可、以外は前提明示で進める（解釈幅が小さければ前提明示）。

   **参照実装を読む前に base を追随させる**: プロンプトが repo 内の参照実装を名指ししているなら、読む前に `git fetch origin` して base（`origin/HEAD` → `origin/main` の ladder。`origin/HEAD` 未設定や literal 返却を避けるため分岐する）を `git merge --no-edit` で取り込む（fast-forward できるなら自動で ff、分岐済みでも `--no-edit` でエディタを開かない。既存ブランチ再利用時の古い参照実装や生成物の巻き戻しを防ぐため、手順 3 とは別にここでも行う）。conflict したらここで解消してから進む。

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

   - **`## 判断の基準` は実装 subagent へ原文のまま転記する**（手順 4 のレビュー役へは `<SCOPE>` 経由。要約すると判断基準がずれる）。
   - `superpowers:test-driven-development` 等 repo 規約に従い、コミットは論理単位で小さく。
   - **harness 追加タスク**: 規約本文に由来を番号で書かず incident doc を添える（`dot/claude/rules/rule-authoring.md`「由来は一般化して本文に書き、経緯は incident doc に置く」）。
   - **HOW に添えられた事実主張と外部ツール仕様は書く前に裏を取る**: 設計判断には従い、添えられた事実（実装・ツール挙動・理由・例示・前提）は `dot/claude/rules/evidence-over-guesswork.md` §6 で検証する（事実の確認は不変条件「HOW を勝手に作り直さない」と矛盾しない。裏取り結果が HOW の目的を崩すなら手順 1 の質問へ。実例: dotrc/docs/incidents/plan-fact-copied-unverified.md）。外部ツールへ渡す文字列・オプションが同 §1 の「黙って壊れるクラス」に当たるなら一次情報と実効値で裏を取る。
   - **委譲の上限**（Opus 5 は過剰委譲しやすい。出典: <https://platform.claude.com/docs/en/build-with-claude/prompt-engineering/prompting-claude-opus-5#controlling-subagent-spawning>）:
     - 数回の tool call で終えられる仕事は自分で書く（ハイブリッド）。
     - **検証・ダブルチェック目的で dispatch しない**（手順 3 と手順 4 で足りる）。
     - 1 タスクを細切れ並列 dispatch しない（並列は独立した大きなトラックのみ）。
     - 一度委譲したら通し、結果のやり直しや同じ調査の繰り返しをしない。

3. **verification**: PR 前にテスト・ビルド・lint 通過だけを確認する（`superpowers:verification-before-completion`）。**重い self-review はしない**（独立文脈の手順 4 に委ねる）。

   **base の進行確認**: 自分が触ったファイルが base 側でも変わっていれば PR 前に取り込む（conflict したまま出すとレビュー段で 1 巡浪費する。実例: dotrc/docs/incidents/base-advanced-during-delegation.md）。

   ```
   git fetch origin
   git log --oneline HEAD..origin/<base>
   git diff --name-only HEAD...origin/<base>
   ```

   **PR 本文に載せる実測値は報告時点の HEAD で測り直す**（整形・lint 修正後のズレ防止）。

4. **review→merge**:
   - **人の承認が要る変更を分ける**（`gh-request-approval --enabled` が exit 0 の repo のみ。それ以外は bot approve が無いので分けない）: PR 作成の前に commit を push し、`gh-request-approval --preview <push した HEAD の SHA>` を掛ける。人の承認が要るパスが 1 行 1 件（`<path><TAB><理由>`）で出る。末尾が `/` の行は `dot/` 配下のディレクトリで、そこへのファイルの追加・削除が該当する（自分の変更だけでなく、branch を切った後に default branch 側で追加・削除されたファイルでも出る。自分のファイルに見当たらない行は、先に default branch を取り込んで preview を掛け直す。人の PR へ動かすのはその後）。終了コードは 0 = 該当なし、4 = 該当あり、1 = 判定できない（4 と同じ扱い）。出力と終了コードの正典は `bin/gh-request-approval` のヘッダ。1 本の PR に該当ファイルが混ざると PR 全体が人の merge 待ちになるので、該当部分だけを別 PR に分け、残りを bot approve と auto-merge で流す。
     - **0**: 1 本の PR にする。
     - **4 で、該当しないファイルもある**: 該当ファイルの変更だけの**人の PR** と、それ以外の **bot の PR** の 2 本に分ける。順序は依存で決める。bot の PR が人の PR の変更に依存しないなら（典型は新しいラッパー本体＝bot の PR → その allow 追加＝人の PR）、bot の PR を先に main へ入れ、人の PR は main から切る。依存するなら bot の PR を人の PR に積む（merge は人の PR の後になる）。分けた後、それぞれの branch の push 済み HEAD に preview を掛け直す。bot の PR が main から切られているなら 0 になることを確かめる。積んだ bot の PR は preview が default branch の先頭との merge base から判定するので、人の PR の該当ファイルが出続ける。出るのが人の PR の該当ファイルだけであることを確かめ、人の PR が merge されて base が main に戻った後に掛け直して 0 を確かめる。積んだ bot の PR は `pr-review-loop` で収束させてよいが、`gh-request-approval` の gate 1 が base が default branch でない PR を拒否するので、base が main に戻るまで `pr-automerge` は呼ばず、その旨を報告して止まる。
     - **全ファイルが該当、1、または分けると片方が単独で壊れる**（テストが落ちる、意味をなさない。該当ファイルの変更を検証するテストが bot 側へ離れる場合を含む）: 人の PR 1 本にし、分けなかった理由（またはテスト等を人の PR に残した理由）を PR 本文に書く。
     - 人の PR は `pr-review-loop` で収束させ、`pr-automerge` を呼ばず報告して止まる。
   - **PR 作成**: 既定は `my-create-pr` skill（生の `gh pr create` は base 決定・3 点 diff・`--base` 明示を迂回するため不可。実例: dotrc/docs/incidents/raw-gh-pr-create-bypassed-skill.md）。**ただし実行先 repo がブランチ名等で PR 作成レーンを定めているならそちらを優先する**（重複 PR 防止）。**PR は委譲された branch から出す**（別 branch が要るなら作成前に報告して止まる。`agent-queue` picker の branch 解決を壊さないため。`src/agent-queue/README.md`「PR 番号の解決」）。ただし上の分割で 2 本にするときは、先に main へ入る側を委譲された branch から出し、もう一方は新しい branch（`<委譲された branch>-<用途>`）から出して、その PR の URL を手順 6 で報告する（picker が追うのは委譲された branch の PR だけ）。
   - **レビュー→マージ**: `pr-review-loop` を呼ぶ（`## 判断の基準`・`## 並行している委譲`・確定済みの仕様や合意済み文面・編集箇所の限定は `<SCOPE>` へ原文で渡す。正典は `pr-review-loop`）。収束し、見送り理由（grant 変更を含む PR＝`pr-automerge` の規約）が無ければ `pr-automerge` へ収束行の `head_sha` / `last_seen` / `base` / `approve_gate` を渡して自律 merge する。見送る場合は `pr-automerge` を呼ばず理由を手順 6 で報告する。
   - **既存 PR 対応の委譲（「既存 PR #N の指摘への対応。新しい PR は作らない」）**: 新 PR は作らず既存 branch へ push し PR #N へ `pr-review-loop` → `pr-automerge` を呼ぶ。
     - **最初の push より前に `gh-automerge --disable <N>` を実行する**（前周回の auto-merge によるレビュー前誤マージ防止。`--disable` を忘れると逆に有効化される。実例: dotrc/docs/incidents/automerge-fired-during-followup-review.md）。exit 0 は続行（既に無効でも 0）、exit 3（merge/close 済み）およびその他非 0 は push せず中断して委譲元へ報告。merge を見送る場合は無効のまま残る旨を報告。
     - **最初の push より前に** `gh pr view <N> --json headRefOid --jq .headRefOid` を記録し、`pr-review-loop` へ `--since <sha>` を渡す（増分のみ専門レビュー。実例: dotrc/docs/incidents/rereview-reruns-specialist-review.md）。ただし前周回の収束を委譲プロンプトや PR 情報で確かめられない・未収束（修正役の最終 commit 未判定を含む）・別主体 push の形跡・head 取得失敗または空のときは `--since` を付けず全体レビューにし（未レビュー commit の抜け防止）、取得失敗・空のときは理由をサマリに書く。
   - **修正 commit 後の実測値測り直し**: レビュー中の修正 commit で手順 3 の実測値がずれた場合の測り直しと `gh-pr-edit-body` 更新は `pr-automerge` 手順 2 が担う（`pr-automerge` から戻った時点では既に merge 済みでありうるため、後追いで直せる前提に立たない）。

5. **自己内省（末尾ハーネス）**: 手順 4 から戻ったら（未収束・merge 見送り・`pr-automerge` 停止など停止理由を問わず）、委譲プロンプトにスキップ明示が無い限り `harness-from-retrospective` を呼ぶ（**観測の起票まで・無ければ no-op、実装はしない**。消化は `docs/design/agent-issue-workflow.md`「流れ」の経路）。

6. **委譲元への報告**: `## 委譲元` があれば報告する。Claude 同士（`報告先 name:` のみ）は SendMessage（失敗無視で続行）、`agy`・異種（`delegator session:` 付き）は `.delegate/report.md` と `agent-queue memo`（要約・PR URL）に加え `agent-queue send --to <delegator_sid> --kind <report|blocked> --report .delegate/report.md "<要約>"` で通知（`<要約>` に第三者生テキスト不可、送信元 ID は自動記録）。
   - **完了**: PR URL・review 収束と auto-merge 成否（見送り理由）を 1〜3 行、起票した観測 URL、「判断した点」、`pr-review-loop` の `follow-up:` 候補（正しい値つき）を短く添える。
   - **不足**: 手順 1 のとおり質問を送って待機。
   - **中断**: `pr-review-loop` / `pr-automerge` の停止理由をそのまま載せる。
   - **添付ファイル**: worktree 内 `.delegate/` に置き相対パスで報告する（`agent-worktree` が `info/exclude` 登録済みのため `git-reap-gone` の clean 判定を塞がず、委譲元からも読める）。
   - **permission 承認**: 委譲元に代行を求めず（cross-session permission laundering 禁止）、ブロックしたまま人間の attach（`claude attach` / `gts`）を待つ。

## 不変条件

- WHAT を勝手に広げない。HOW を勝手に作り直さない。
- worktree 外へ書き込まない（read-only 参照は可）。
- 末尾の自己内省は**観測の起票まで**。実装・grant 記述はしない。
- 承認の代行を委譲元に求めない。ブロックしたまま待つ。
- **merge を見送る理由は一般に review を見送る理由にならない。** merge を見送るときも `pr-review-loop` は回し、見送った理由を報告する（実例: dotrc/docs/incidents/review-skipped-with-merge.md）。
