## working directory がズレたら `/cd` を頼んで止まる

作業対象 dir と cwd が食い違うとき、`cd <dir> && …` や `git -C <dir>` で渡り歩かない。Claude Code では `CLAUDE_BASH_MAINTAIN_PROJECT_WORKING_DIR=1`（`dot/claude/settings.json`）で各 Bash 呼び出し後に元の working directory へ戻し持ち越し自体を防ぐが、渡り歩きには別の害が残る。理由: 別 dir への `cd && git` は移動先 git hooks 実行リスクで承認プロンプトが出続け（<https://code.claude.com/docs/en/permissions>）、サブ dir への `cd` は移動先 `CLAUDE.md` がロードされず、相対 `cd ..` は worktree の外へ出うるため。

- **トリガー**: ① 編集・commit・実行先が cwd でない、② 同じ外部 dir へ 2 回以上 `cd`/`git -C` した、③ repo 内サブ dir を作業先として `cd` しようとしている。
- **アクション**: 止まってユーザーに `/cd <dir>` を頼み、移動後は相対パスで進める（人間不在の委譲先でも同じ。上流では `claude-worktree` で対象 dir から起動する）。
- **単発コマンド（読み取り・出力整形・テスト・package script 等）**: 作業先を移さない操作でも `cd <subdir> && …` は避け、パス引数やツール側の dir 指定（`rg <pattern> <dir>`、`git diff --relative=<dir>`、`yarn --cwd` / `yarn workspace`、`make -C`、`terraform -chdir` 等）で済ませる。
- **唯一の例外（別 repo の一度きりの read-only 覗き見）**: `cd` せずパス引数で渡す（`rg <pattern> /abs/path`、[session-scope.md](./session-scope.md) §3）。2 回以上覗くなら `/cd` へ切り替える。

実例: dotrc/docs/incidents/bash-cd-carryover-drifts-cwd.md
