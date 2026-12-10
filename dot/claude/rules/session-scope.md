## session のスコープのルール

session のスコープは起動した cwd の repo（linked worktree ならその worktree）。**明示指示なしに外へ書き込まない**（別 repo・別 `.worktrees/<name>`・main checkout へ波及させない）。理由: レビューと履歴を迂回し、`~/.claude/` は main への symlink のため未 commit のまま全 session へ波及し、並行作業の巻き込みや git 二重チェックアウト破綻を招くため。

- **例外**: `/tmp`・scratchpad、system prompt 指定の Claude Code 管理領域（auto-memory 等）、read-only 参照（§3）。
- **dotrc harness**: `~/.claude/` 展開物の変更は dotrc session で自 checkout の `dot/claude/` を編集する（他 repo では編集せず `gh-issue-file` で起票（[issue-workflow.md](./issue-workflow.md)）、依頼時は `harness-from-feedback`）。
- **単位**: ディレクトリ（repo / worktree）であり単一ブランチではない。同一 worktree 内でのブランチ切替・積み上げ PR は可。

関連: 許可設定は [claude-settings.md](./claude-settings.md)、承認回避は [bash-command-constraints.md](./bash-command-constraints.md)、cwd ズレは [working-directory.md](./working-directory.md)。
実例: dotrc/docs/incidents/out-of-scope-edit-workaround.md

### 1. linked worktree の判定と `.git/` 直叩き禁止

```
git rev-parse --git-common-dir --git-dir   # 不一致=linked worktree、一致=main working tree
git rev-parse --abbrev-ref HEAD
git worktree list
```

linked worktree（および submodule）の `.git` はディレクトリではなく `gitdir:` 1 行のファイル。`ls .git/MERGE_HEAD` 等の直叩きは "Not a directory" を「無い」と誤読しうるため、`git` に問う（`test -d .git` で確認済みなら可。§1 の一致だけではディレクトリと断定しない）。

```
git rev-parse -q --verify MERGE_HEAD   # exit 0 なら中断中 merge あり
git status
git rev-parse --git-path <name>
```

### 2. linked worktree 内の許可範囲

| 行為 | 方針 |
|---|---|
| この worktree 内での編集・commit・ブランチ切替/作成・作業ブランチ push | **可** |
| 他 worktree 配下の操作、他 worktree が checkout 中のブランチへの `switch` | **不可**（委譲元が自分の委譲ブランチを `git-reap-gone <委譲ブランチ>` で後片付けするのは例外。下記「委譲まわり」） |
| 新規 worktree 作成（`git worktree add`）、main 直 push、無関係ブランチへの merge/rebase | **明示指示なしに不可** |

### 3. read-only 参照は可

スコープ制限は書き込みのみ。別 repo・別 worktree の Read / `rg`（`git -C` は不可、[working-directory.md](./working-directory.md)）や `git diff` / `git log` / `git show` での他ブランチ参照は可。

### 4. スコープを広げてよいケース

「main にも反映して」「新しく worktree を切って」等、**ユーザーの明示指示があるときのみ**拡張する。対象が曖昧なら確認する。

### 5. main working tree での実装は既定で委譲する

§1 で main working tree におり、WHAT の固まった commit を伴う実装に着手するときは、その場で `git switch -c` せず `delegate-to-worktree` 経由で新 worktree へ委譲する（main checkout を clean な起点に保ち、自律 review→merge に乗せるため）。

- **例外**: read-only 調査、ユーザーの「この場でやって」明示指示、一手で終わる修正（ただし **PR→review→merge を回す規模なら委譲側に倒す**）。
- linked worktree 内では原則そのまま進め、独立した別ライン以外では再分岐しない。

### 委譲まわりで常に守ること

手順は `delegate-to-worktree` / `implement-and-review` / `spin-off-session` 各 skill にある。

- **秘密ファイルを直接 source して token 不足を回避しない**（`~/.config/gh/personal.env` 等）。個人 PAT を `gh-*` wrapper 実行時のみ読む設計のため、env に載せると全委譲先へ漏れる。wrapper 経由でも失敗するなら回避せず報告する（`dotrc/docs/design/claude-tmux-worktree.md`「委譲先の env と token」）。
- **merge 済み worktree / branch の後片付けは手作業の `worktree remove` / `branch -d` ではなく `git-reap-gone` で行う**（`origin/HEAD` を基準に未統合・dirty・他 worktree で使用中を保守的に判定するので、その repo のどの worktree から・どの HEAD でも実行でき、委譲元は、自分の委譲ブランチを引数に指定した `git-reap-gone <委譲ブランチ>` に限り確認なしに実行してよい。これは冒頭の「別 worktree へ波及させない」と §2 の「他 worktree 配下の操作は不可」の例外である（引数なしは他 session の `[gone]` ブランチまで sweep するため確認する）。手順は `delegate-to-worktree` 手順 6、詳細: 同 doc「委譲 worktree の後片付け」）。
