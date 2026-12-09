## working directory がズレたら `/cd` を頼んで止まる

作業対象 dir と cwd が食い違うとき、`cd <dir> && …` や `git -C <dir>` で渡り歩かない。理由: 別 dir への `cd && git` は移動先 git hooks 実行リスクで承認プロンプトが出続け（<https://code.claude.com/docs/en/permissions>）、repo 内サブ dir への `cd` は警告無しに通って相対パス基準だけがズレ、移動先 `CLAUDE.md` もロードされないため。

- **トリガー**: ① 編集・commit・実行先が cwd でない、② 同じ外部 dir へ 2 回以上 `cd`/`git -C` した、③ repo 内サブ dir へ `cd` しようとしている。
- **アクション**: 止まってユーザーに `/cd <dir>` を頼み、移動後は相対パスで進める（人間不在の委譲先でも同じ。上流では `claude-worktree` で対象 dir から起動する）。
- **唯一の例外（別 repo の一度きりの read-only 覗き見）**: `cd` せずパス引数で渡す（`rg <pattern> /abs/path`、[session-scope.md](./session-scope.md) §3）。2 回以上覗くなら `/cd` へ切り替える。
