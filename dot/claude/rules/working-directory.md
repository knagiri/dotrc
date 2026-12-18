## working directory がズレたら `/cd` を頼んで止まる

作業対象 dir と cwd が食い違うとき、`cd <dir> && …` や `git -C <dir>` で渡り歩かない。呼び出し間の `cd` の持ち越しを設定（`dot/claude/settings.json` の env）で止めても次の害が残る: 別 dir への `cd && git` は移動先 git hooks 実行リスクで承認プロンプトが出続け（<https://code.claude.com/docs/en/permissions>）、サブ dir への `cd` は移動先 `CLAUDE.md` がロードされず、相対 `cd ..` は worktree の外へ出うる。

- **トリガー**: ① 編集・commit・実行先が cwd でない、② 同じ外部 dir へ 2 回以上 `cd`/`git -C` した、③ repo 内サブ dir を作業先として `cd` しようとしている。
- **アクション**: 止まってユーザーに `/cd <dir>` を頼み、移動後は相対パスで進める（人間不在の委譲先でも同じ。上流では `claude-worktree` で対象 dir から起動する）。
- **単発コマンド（読み取り・出力整形・テスト・package script 等）**: 作業先を移さない操作でも `cd <subdir> && …` を避け、パス引数かツール側の dir 指定（`rg <pattern> <dir>`、`yarn --cwd`、`make -C` 等）を使う。
- **唯一の例外（別 repo の一度きりの read-only 覗き見）**: `cd` せずパス引数で渡す（`rg <pattern> /abs/path`、[session-scope.md](./session-scope.md) §3）。2 回以上覗くなら `/cd` へ切り替える。

実例: dotrc/docs/incidents/bash-cd-carryover-drifts-cwd.md
