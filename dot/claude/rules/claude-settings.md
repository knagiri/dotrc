---
paths:
  - "**/settings.json"
  - "**/settings.local.json"
  - "**/.claude/settings.json"
  - "**/.claude/settings.local.json"
  - "**/skills/**/SKILL.md"
---

## Claude Code settings.json 編集ルール

`.claude/settings.json` や `~/.claude/settings.json` の `permissions`、および skill の `allowed-tools` を編集するときの注意。
公式仕様: <https://code.claude.com/docs/en/permissions#bash>

この rule は settings.json の permissions と skill の `allowed-tools` を触る作業でだけロードする
（それ以外では要らないので、常時ロードのバイト数を抑えるため `paths` でスコープする）。

### Multi-wildcard pattern の罠（実測ベース）

複数の `*` を含む Bash permission rule は docs と挙動が一致しない部分がある。

| パターン | 期待 | 実際の挙動 |
|---|---|---|
| `Bash(A * B)` | `A x B` にマッチ | OK（マッチはする。ただし B が最初の subcommand なら起動時に警告される。後述） |
| `Bash(A * B *)` | `A x B`（trailing 無し）と `A x B y`（有り）両方 | **trailing 必須**。`A x B` 単体にはマッチしない |
| `Bash(A * B:*)` | docs では `A * B *` と等価のはず | **どの形にもマッチしない**（dead rule） |

`:*` 形が壊れているのは多重 wildcard との組み合わせのみ。単一 wildcard の `Bash(cmd:*)` は仕様通り機能する。

この表は「マッチするか」だけを扱う。`*` の位置による起動時警告の有無は別軸なので、次節を参照。

### Trailing 引数の有無を両方許可するには 2 行に分ける

```json
"Bash(git log * --oneline)",
"Bash(git log * --oneline *)"
```

`*` は**最初の subcommand より後ろ**に置く。それより前（＝オプションが入る位置）に `*` を置くと、
**コマンド種別に関わらず**起動時に警告される（実測: `Bash(aws --profile * s3 ls)` /
`Bash(docker --context * ps)` でも出る。`*` はコマンド名の直後とは限らず、`--profile` のような
オプションの後ろでも subcommand より前なら警告対象）。

逆に最初の subcommand より後ろなら、そこにオプションが挟まる形でも警告されない（実測:
`Bash(uv run --package * ruff format)` は出ない。`run` が subcommand なので `*` はその後ろ）。
上のように後続に literal トークンが続く多重 wildcard も同様。

git は subcommand より前の位置に `-c` / `--exec-path` を挿せるため危険度が特に高く、警告文にも
git 固有の一文が付く（次節末尾を参照）。

### allowlist 不要（auto-allow されるもの）

以下は permission rule を書いても dead code になる。

- 組み込み read-only コマンド: `ls`, `cat`, `head`, `tail`, `grep`, `find`, `wc`, `diff`, `stat`, `du`, `cd`, および `git status`/`log`/`diff`/`show` 等の read-only サブコマンド
- 自動剥がしされる process wrapper: `timeout`, `time`, `nice`, `nohup`, `stdbuf`, （フラグ無し）`xargs`

ただし `git -C <path>` を介すると read-only サブコマンドでも auto-allow が効かなくなる。この穴を
`Bash(git -C * <sub>)` で埋めることはできない。subcommand より前の `*` は `-c` / `--exec-path`
等のグローバルオプションにもマッチする。つまり `Bash(git -C * log)` は
`git -C <path> -c core.pager=<任意コマンド> log` のような呼び出しまで吸い、承認なしの任意コマンド
実行を通しうる（実質「git のグローバルオプション全部を allow」になる）。Claude Code 2.1.246 は
この形の rule を起動時に警告する（警告は最初の subcommand より前の `*` に対してコマンド種別に
関わらず出て、git ではこの理由に触れる一文が加わる）。

したがって既定の対処は allowlist の工夫ではなく cwd を直すこと。[working-directory.md](./working-directory.md)
に従い `/cd <dir>` を頼んで止まる。[session-scope.md](./session-scope.md) §3 が許す「別 repo の
一度きりの read-only 覗き見」で `git -C <絶対パス>` を使う場合は、承認プロンプトが出るのを
受け入れる（一度きりなので摩擦が小さい）。

### ファイル系 permission は Read/Edit の 2 ファミリでしか照合されない

ファイル系 permission rule はツール名単位ではなく「読み系」「書き系」の 2 ファミリで判定される。`Read(path)` は Grep/Glob 等の読み取り系ツールにも best-effort で適用され、`Edit(path)` は Edit/Write/MultiEdit/NotebookEdit 等の書き込み系ツールをまとめてカバーする（公式 docs "Read and Edit" セクション）。

| ツール名で書いた rule | 照合されるか |
|---|---|
| `Read(path)` | される（読み取り系に best-effort で適用） |
| `Edit(path)` | される（書き込み系をまとめてカバー） |
| `Write(path)` / `NotebookEdit(path)` / `Glob(path)` | **されない**。allow/deny/ask いずれで書いても起動時に警告が出る dead rule。この警告は Claude Code v2.1.210 以降でのみ出る（それ以前は無警告で dead rule のまま） |

このため書き込み系の rule は `Edit(path)` に、読み取り系の rule は `Read(path)` に寄せる。`Write(...)` / `Glob(...)` / `NotebookEdit(...)` 等の個別ツール名でパス付き rule を書いても永久にマッチしない。

なおパスを伴わない裸のツール名 deny（例: `Write`）はツール全体にマッチする一括 deny であり、この 2 ファミリ判定の対象外なので警告は出ない。

### 3 層の使い分け — 委譲先に効かせたい rule は tracked に置く

permission rule の置き場所は 3 つあり、伝播の経路がそれぞれ違う（$HOME への展開 / repo の git
管理下 / その checkout 限り）。

| 置き場所 | 伝播経路 | 何を置くか |
|---|---|---|
| `~/.claude/settings.json`（共通元は dotrc の `dot/claude/settings.json`） | `bin/dotrc-settings-sync` により、main checkout の共通設定とマシンローカルの overlay から実ファイルとして生成される（[dotrc-deploy.md](./dotrc-deploy.md) §2〜§3）。`dot/claude/settings.json` を編集しても、`bin/deploy.sh`・`bin/dotrc-settings-sync` または main working tree の既定ブランチでの `githooks/post-merge` による同期まで live には反映されない。`bin/deploy.sh` と `--repo` 無しの `bin/dotrc-settings-sync` は共通設定を main checkout からしか読まないため、linked worktree での編集は main checkout へ統合して同期するまで live に反映されない | 複数 repo で使う共通設定 |
| `<repo>/.claude/settings.json` | **repo の git 管理下**。branch を checkout すれば載る | repo 固有で、worktree へ伝播させたいもの |
| `<repo>/.claude/settings.local.json` | 管理外 | その checkout 限りの一時的なもの |

Claude Code によって `~/.claude/settings.json`（live）へ書き込まれた変更はその場で効き、次の同期でマシンローカルの overlay へ取り込まれるため、共通設定（`dot/claude/settings.json`）は汚れない。合成規則や状態ファイルなどの詳細は `dotrc/docs/design/machine-local-config-overlay.md` と `dotrc/bin/dotrc-settings-sync` のヘッダを参照する。

`git worktree add` は branch を checkout するだけなので、git 管理外の `settings.local.json` は
新しい worktree に一切載らない。そして UI の「don't ask again」が書き込む先はこの
`settings.local.json` である。つまり対話中に溜めた許可は、`claude-worktree` で起こす
委譲先にはまったく効かない。

人間が同席していれば承認プロンプトはその場で捌けるが、background 委譲先は人間不在で走るので
そこで固まる。しかも承認は代理できない（cross-session permission laundering）ため、回収に
人手が要る。したがって**委譲先でも要る定型の検証コマンド**（テスト実行、`git fetch origin` 等）の
rule は、tracked な置き場所へ昇格させる（複数 repo で使うなら dotrc の `dot/claude/settings.json`、
repo 固有なら `<repo>/.claude/settings.json`。振り分けは上の表のとおり）。その checkout 限りの実験や、ローカルのパスに依存する許可は local に残してよい
（他人の checkout では dead rule になるだけで、伝播させる価値が無いため）。

### skill の `allowed-tools` と `Skill(name)` allow

`Skill(name)` を allow すると、その skill の frontmatter の `allowed-tools` が実行中の turn の
間、無確認で有効になる。したがって `allowed-tools` には一般に裸の `Bash` / `Edit` を置かない。
置くと skill の allow が「任意のコマンド・任意の編集を無確認で通す」grant に化け、しかも
settings.json の差分には `Skill(name)` の 1 行しか現れないので、grant の広さがレビューで見えない。

`allowed-tools` は pre-approve するだけで、tool を制限しない（公式 docs: "It does not restrict
which tools are available: every tool remains callable, and your permission settings still
govern tools that are not listed."、<https://code.claude.com/docs/en/skills>）。外しても skill が
その tool を使えなくなるわけではなく、settings.json の allow による判定に戻るだけなので、迷ったら
外す側に倒してよい。

この 2 点（裸の `Bash` / `Edit` が無いこと、`dot/claude/skills/` の各 skill と `Skill(...)` allow
の対応）は `test/skill-permissions.test.sh` が検査する。allow に載せない skill はテスト内の除外
リストに理由付きで足す。裸の `Write` は意図的に検査しない。書き込み先が実行時に決まる
`$CLAUDE_JOB_DIR` で、リテラルの `Edit(path)` に狭められないため（現状は `my-create-pr`）。

### gh コマンドの allow 方針

`gh` の grant は、使い方の規約（[gh-commands.md](./gh-commands.md)）と次の最小ポリシーで揃える。
ラッパーの設計理由は `dotrc/docs/design/gh-wrappers.md`。

- **allow する:** read 系の高位コマンド（`gh pr view *`, `gh pr diff *`, `gh run view *`,
  `gh repo view *`, `gh issue view *`, `gh issue list *`）、PR 作成（`gh pr create *`,
  `gh-pr-create *`）、`bin/` の各ラッパー（`gh-pr-comments *` / `gh-pr-checks *` /
  `gh-pr-edit-body *` / `gh-await-reviews *` / `gh-list-threads *` / `gh-resolve-thread *` /
  `gh-reply-thread *` / `gh-automerge *` / `gh-request-approval *` / `gh-issue-file *` /
  `gh-issue-mark-delegated *` / `gh-issue-group *` / `gh-issue-read *`）
  - `gh-pr-create *` と素の `gh pr create *` は両方残す。ラッパーは env を載せるだけで、どちらが
    通っても grant の広さは変わらない
  - PR 本文の更新・thread への reply・issue の label 遷移は、それぞれラッパーだけを allow し、
    素の `gh pr edit *` / `gh api *` / `gh issue edit *` は allow しない。素の形は書き換えられる
    範囲が広く（任意の field・endpoint・label）、ラッパーが固定している検査を迂回するため
  - `gh pr checks *` は allow しない。pattern は正しくマッチするが、fine-grained PAT では実行
    すれば必ず失敗するので許可する意味が無い（上の「pattern がマッチしない dead rule」とは別物）
  - `gh pr view <N> --comments` も `gh pr view *` にマッチし、同じく失敗しうるが、`gh pr view *`
    は他の read 用途で要るので allow は維持する（コメント取得は `gh-pr-comments` を使う）
- **allow しない:** `gh api *`（`gh api graphql *` を含む）, `gh pr comment *`, `gh pr review *`,
  `gh pr merge *` 等の書き込み・低レイヤ。呼び出し時に prompt が出るので、ユーザー確認経由で
  実行できる
- **deny:** 不要（hard-block は明示指示時の運用を阻害する）

### Hot-reload

`.claude/settings.local.json` 等の編集は再起動なしに即時反映される（実測確認）。
