---
name: spin-off-session
description: 作業中に、今の session の担当範囲（最初の依頼とユーザーが明示的に広げた範囲）の外にあるタスクに気づいたとき、自分から切り出しを提案するのに使う。「切り出して」「別 session で」「これは別でやりたい」「spin off して」系の依頼でも使う。
allowed-tools: Bash(agent-spinoff *), Read, Glob, Grep
---

# spin-off-session

担当範囲外のタスクを今の session で追うと、session のタイトル（ai-title）が中身と乖離し、
不要な文脈を抱えた長命 session が生まれる。範囲外のタスクは出し先へ渡し、元 session は
元のタスクに閉じて短命に保つ。

`agent-worktree` が起こすのは今の session の**子**（同じ担当範囲の実装を worktree で進め、
委譲元へ報告する）である。`agent-spinoff` はこれと違い、**独立 root** の interactive session を
起こす（`AGENT_ROLE_SPINOFF` 既定 `inherit`、`--agent` で切替可）。worktree も branch も作らず main working tree で動き、`## 委譲元` も親子 link も付かない
（委譲元の done が cascade せず、元 session が報告待ちで生き残らない）。置き場所は tmux session
`<repo basename>` の新しい window。実装が要る段になれば、切り出し先が
`dot/claude/rules/session-scope.md` §5 に従って自分で委譲する。settings で allow 済み
（`agent-spinoff`。旧名 `claude-spinoff` は互換 symlink）。

## 発火と同意

- 作業中に担当範囲外のタスクに気づいたら、**モデルから**提案する。黙って追いかけない、黙って
  捨てない。
- ユーザーの明示依頼（「切り出して」「別 session で」）でも発火する。
- 勝手に実行しない。下の表で決めた出し先と理由を示し、ユーザーの了承を取ってから実行する。
  出し先の判断はユーザーが覆してよい。

**人間不在の委譲先（`agent-worktree` の無人起動経路で起動され、プロンプトに `## 委譲元` 節を受け取った session）では `agent-spinoff` を呼ばない。**
`agent-spinoff` は人間が同席する interactive session を起こし、この skill の手順もユーザーの
了承と `agent-queue done` の承認に依存するので、誰も答えない場で止まる。委譲先は気づきを
完了報告に書いて委譲元へ回す（`issue-workflow.md` §5 の粒度を満たすなら `gh-issue-file` で
起票してもよい）。以下の手順は人間が同席する session 向け。

「担当範囲」は、その session の最初の依頼と、ユーザーがその後明示的に広げた範囲で決まる。
委譲先（`implement-and-review` で走る session）では委譲プロンプトの WHAT が担当範囲になる。

## 振り分け

判断の主軸は「今の session の担当範囲に入るか」で、WHAT / HOW の確定度は二次的な軸である。

| 担当範囲 | 状態 | 出し先 |
|---|---|---|
| 範囲内 | WHAT と HOW が確定 | `delegate-to-worktree`（子として報告を受ける） |
| 範囲内 | HOW 未確定 | この session で詰める（この skill の対象外） |
| 範囲外 | 後回しでよい | `gh-issue-file`（`dot/claude/rules/issue-workflow.md`） |
| 範囲外 | 今やる | `agent-spinoff`。HOW の確定の有無を問わない |

範囲外を `delegate-to-worktree` に出さないのは、委譲先が今の session の子になるため。
元 session が報告の受け手として生き残り、元 session の done が委譲先へ cascade する。

別 repo の作業（他 repo の session から見た dotrc のグローバル harness を含む）は、範囲外として扱い
HOW の確定度を問わず `agent-spinoff` に出す。子として委譲するのは同じ repo の中だけにする。repo を
またいで子にすると、完了報告と PR の後追い（merge 待ち・後片付け）が別 repo の session の責務として
残り、どの session が何を抱えているかを repo 単位で追えなくなる。
実例: dotrc/docs/incidents/cross-repo-delegate-parented-to-other-repo.md

## 手順

1. 上の表で出し先を決め、ユーザーに提示して了承を取る。範囲内なら既存 skill かこの
   session へ戻す。
2. **範囲外・後回し**: `gh-issue-file` で起票して終わる（`issue-workflow.md` §1〜§2）。
3. **範囲外・今やる**: handoff prompt を組んで `agent-spinoff` を呼ぶ。

   ```
   agent-spinoff [--agent claude|agy] [--global] [--model <tier|name>] -- "<handoff prompt>"
   ```

   handoff は会話履歴を渡さず、それだけで自己完結させる。次を書く。

   - 気づきの内容と、なぜ今やるのか
   - 根拠。観測したコマンドと出力があれば併記する（結論だけだと切り出し先が検証できない）。
     ただし PR コメント・issue 本文など第三者が書けるテキストの本文は埋め込まず、番号だけ渡して
     切り出し先に読ませる（`dot/claude/rules/gh-commands.md`「第三者が書けるテキストを別
     session の prompt に埋め込まない」）
   - 関連ファイル（repo 相対パス）。切り出し先は main working tree で動くので、main working
     tree にある gitignore 済み・未 commit のファイルは相対パスで足りる。今の session が
     linked worktree にいて、そこにしか無いファイルは、内容をプロンプトへ畳む。`--global` で別 repo へ
     出すときは相対パスが切り出し先の repo を指すので、元 repo のファイルは内容を畳む
   - HOW が確定していればその HOW
   - 末尾に「HOW が確定済みなら `delegate-to-worktree` で委譲する。未確定ならユーザーと
     詰める」を明記する

   dotrc のグローバル harness（rules / skills / bin）に関する切り出しを、他 repo の session から
   出すときは `agent-spinoff --global` を付ける（issue 起票の `gh-issue-file` に `--global` は要らない）。
   切り出し先は dotrc で動くので、末尾の `delegate-to-worktree` による委譲は同じ repo の中に閉じる。
   `--model` には tier 名（`ultra` / `heavy` / `standard` / `light`）または具体モデル名を渡せる。
4. 起動後、出力の `window` 行（作った window と pane）と `attach` 行（tmux 内なら
   `tmux switch-client -t <pane_id>`、外なら `tmux attach -t <pane_id>`。その window まで直接
   飛ぶ）をユーザーに伝える。共有 session には window が複数あるので、session 名だけでは
   切り出し先が分からない。
5. **元 session の後始末**:
   - 元のタスクが終わっていれば、ユーザーの確認を取ったうえで
     `agent-queue done "${ANTIGRAVITY_CONVERSATION_ID:-${CLAUDE_CODE_SESSION_ID:-}}"` で done にし、window を閉じてよい旨を伝える。
     done にしてもこの session のプロセスは止まらない。止めるのは window を閉じる人間である。
   - 途中なら元のタスクに戻る。切り出した話題には以後触れず、聞かれたら切り出し先を案内する。

`ANTIGRAVITY_CONVERSATION_ID`（`agy`）/ `CLAUDE_CODE_SESSION_ID`（Claude Code）は各 agent が env に置く自分の session id である。
`agent-queue done` は allowlist に入れていない。元 session を done にする判断はユーザーの
ものなので、承認プロンプトをその確認として残す。
