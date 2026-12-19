## session のスコープのルール

session のスコープは起動した cwd の repo（linked worktree ならその worktree）。**明示指示なしに外へ書き込まない**（別 repo・別 `.worktrees/<name>`・main checkout へ波及させない）。理由: レビューと履歴を迂回し、`~/.claude/` の展開物（`settings.json` 以外）は main への symlink のため未 commit のまま全 session へ波及し、並行作業の巻き込みや git 二重チェックアウト破綻を招くため。

- **例外**: `/tmp`・scratchpad、system prompt 指定の Claude Code 管理領域（auto-memory 等）、read-only 参照（§3）。
- **dotrc harness**: `~/.claude/` 展開物の変更は dotrc session で自 checkout の `dot/claude/` を編集する（他 repo では編集せず `gh-issue-file` で起票、依頼時は `harness-from-feedback`。委譲せず `spin-off-session` で切り出す）。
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

### 5. main working tree での変更は既定で委譲する

commit を伴う変更（doc の執筆を含む）は、規模を問わず、ブランチを切る前・編集を始める前に §1 で判定する。main working tree なら、その場で `git switch -c` せず、WHAT と HOW をその場で会話として詰め、確定したら `delegate-to-worktree` で委譲する（main checkout を clean な起点に保ち、委譲先の自律 review→merge に乗せるため。session 自身が worktree へ移るとこの経路に乗らず、担い手のまま commit・PR を抱え続ける）。詰める段の下書きはチャットか scratchpad に置き、main checkout に未 commit のファイルを残さない。commit を伴わない変更（手元の一時的な試行等）はこの節の対象外。

- **担い手を明示指定されたときだけ自分で移る**: ユーザーが「この場でやって」「この session で」「自分で書いて」とこの session を担い手に明示指定したときに限り（会話の流れから推測しない）、`claude-worktree <name> -b <branch>`（add-only）で worktree を作り、ユーザーに `/cd <path>` を頼んで移る。指定の範囲を終えて残りが機械的な作業（lint・commit・PR 作成）になったら委譲に切り替える。担い手の指定は main checkout で作業してよいという場所の許可ではなく、場所の許可は「main でやって」のように main checkout を名指しした指示だけ（両者は言い回しで区別できず、読み替えると main checkout が別ブランチと未 commit 差分を抱え、並行 session の起点が汚れるため）。
- **main に差分が載ってしまった後も委譲する**: 差分を既定ブランチ基点の patch（`git add -A` してから `git diff --cached --binary <既定ブランチ>` で取る。`git diff` だけでは untracked の新規ファイルが漏れ、後の消去で失われる。保存先は gitignore 済みなので stage されない）として checkout 内の gitignore 済みパスへ保存し、`--seed <path>` で委譲先へ渡す（`--seed` は cwd の checkout 内のパスしか受け付けず、tracked かを問わず写すので、gitignore 済みでないと委譲先でも untracked のまま残り `git add -A` 等で PR に混入しうる）。起動後に patch と未 commit 差分を消し、ブランチを切っていたら既定ブランチへ戻して切ったブランチを消す。
- **例外**: read-only 調査と、上の main checkout を名指しした指示だけ。
- linked worktree 内では原則そのまま進め、独立した別ライン以外では再分岐しない。

実例: dotrc/docs/incidents/session-designation-read-as-location.md
実例: dotrc/docs/incidents/worktree-move-for-refining-stage.md

### 6. stash は `git-wt-stash` で扱う

stash は `git-wt-stash` で扱い、生の `git stash` は permission で deny している。`git stash` の
スタックは main を含む全 worktree で共有され、ある session の `pop` が別 worktree の entry を
奪うためである。`git-wt-stash` は worktree 単位で分け、同じ worktree を共有する session（親と
subagent 等）同士は区別しない。

`git-reap-gone` 以外で worktree を消す前に `git-wt-stash list` で残りを見る（`git worktree remove`
や、作業 dir を手で消した後の `git worktree prune` は entry を警告無しに消す）。詳細は
`dotrc/docs/design/git-wt-stash.md`。

実例: dotrc/docs/incidents/shared-stash-popped-by-subagent.md

### 委譲まわりで常に守ること

手順は `delegate-to-worktree` / `implement-and-review` / `spin-off-session` 各 skill にある。

- **秘密ファイルを直接 source して token 不足を回避しない**（`~/.config/gh/personal.env` 等）。個人 PAT を `gh-*` wrapper 実行時のみ読む設計のため、env に載せると全委譲先へ漏れる。wrapper 経由でも失敗するなら回避せず報告する（`dotrc/docs/design/claude-tmux-worktree.md`「委譲先の env と token」）。
- **merge 済み worktree / branch の後片付けは手作業の `worktree remove` / `branch -d` ではなく `git-reap-gone` で行う**（`origin/HEAD` を基準に未統合・dirty・他 worktree で使用中を保守的に判定するので、その repo のどの worktree から・どの HEAD でも実行でき、委譲元は、自分の委譲ブランチを引数に指定した `git-reap-gone <委譲ブランチ>` に限り確認なしに実行してよい。これは冒頭の「別 worktree へ波及させない」と §2 の「他 worktree 配下の操作は不可」の例外である（引数なしは他 session の `[gone]` ブランチまで sweep するため確認する）。手順は `delegate-to-worktree` 手順 6、詳細: 同 doc「委譲 worktree の後片付け」）。
