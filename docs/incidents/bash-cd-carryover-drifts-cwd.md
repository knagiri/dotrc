# Bash ツールの `cd` が次の呼び出しへ持ち越され cwd が黙ってズレた

## 経緯

複数の委譲・調査・実装セッションで、読み取り・検索・出力パスの整形・単発テスト・package script 実行などの目的で `cd <repo 内サブ dir> && …`（または `cd <repo 内サブ dir>; …`）を 1 回撃ったところ、成功した `cd` が次の Bash 呼び出しへ持ち越され、後続の相対パス操作がサブディレクトリ基準で走る事象が繰り返し起きた。

既存の常時ロード rule（`dot/claude/rules/working-directory.md`）は repo 内サブディレクトリへの `cd` をトリガーに挙げていたが、作業先を変える意図が無い単発コマンドではトリガーとして想起されず、プロジェクト内の `cd` は摩擦無しに通るため素通りした。さらに、持ち越された cwd の認識が食い違った状態で補正の `cd ../..` を含む複合コマンド（formatter `--fix` と `git add` / `git commit`）を撃ち、linked worktree の外（main checkout）を指してしまった事象も起きた。

## 観測

手元の Claude Code 2.1.346 を使い、一時ディレクトリ（`<base>` と `<base>/sub`）で設定なしと `"env": {"CLAUDE_BASH_MAINTAIN_PROJECT_WORKING_DIR": "1"}` ありを対照実測した。各条件で 1 回目に `cd sub && pwd`、2 回目に `pwd` を別々の Bash ツール呼び出しとして実行した。

```sh
# 対照（設定なし）
env -u TMUX_PANE -u CLAUDE_BASH_MAINTAIN_PROJECT_WORKING_DIR AGENT_QUEUE_IGNORE=1 \
  claude -p --model sonnet --tools Bash --no-session-persistence --setting-sources "" \
  --permission-mode bypassPermissions --output-format stream-json --verbose \
  "Run two separate Bash tool calls sequentially: first run 'cd sub && pwd', then in a second Bash tool call run 'pwd'. Reply with both outputs."

# 出力（tool_result 抜粋）
# 1 回目: /tmp/tmp.hR4anqiB9g/sub
# 2 回目: /tmp/tmp.hR4anqiB9g/sub

# 設定あり（--settings で env を付与）
env -u TMUX_PANE -u CLAUDE_BASH_MAINTAIN_PROJECT_WORKING_DIR AGENT_QUEUE_IGNORE=1 \
  claude -p --model sonnet --tools Bash --no-session-persistence --setting-sources "" \
  --settings '{"env":{"CLAUDE_BASH_MAINTAIN_PROJECT_WORKING_DIR":"1"}}' \
  --permission-mode bypassPermissions --output-format stream-json --verbose \
  "Run two separate Bash tool calls sequentially: first run 'cd sub && pwd', then in a second Bash tool call run 'pwd'. Reply with both outputs."

# 出力（tool_result 抜粋）
# 1 回目: /tmp/tmp.hR4anqiB9g/sub
# 2 回目: /tmp/tmp.hR4anqiB9g
```

設定なしではプロジェクト内サブディレクトリへの `cd` が次の呼び出しへ持ち越され、`"CLAUDE_BASH_MAINTAIN_PROJECT_WORKING_DIR": "1"` を設定すると 2 回目の呼び出しは元のディレクトリへ自動リセットされた。

## 直し方

rule への目的別ケース追記だけでは再び単発コマンドで素通りし、PreToolUse hook でコマンド文字列から `cd` を推測する方式はクォート・サブシェル・ラッパー等で誤検知と見逃しが避けられない。そこで Claude Code 自身の公式設定である `CLAUDE_BASH_MAINTAIN_PROJECT_WORKING_DIR=1` を `dot/claude/settings.json` の `env` に設定し、各 Bash 呼び出し後に元のプロジェクト作業ディレクトリへ戻るよう仕組み側で持ち越しを止めた（subagent や `agy` の `run_command` と挙動が揃う）。

あわせて `dot/claude/rules/working-directory.md` をこの前提へ整合させ、単発コマンドでもパス引数やツール側のディレクトリ指定（`--cwd` / `workspace` / `-C` / `--relative` 等）を使う旨と相対 `cd ..` が worktree の外へ出うる理由を補い、`dot/claude/settings.json` の設定欠落を防ぐ静的テストを追加した。

## 反映先

- `dot/claude/settings.json`（`env.CLAUDE_BASH_MAINTAIN_PROJECT_WORKING_DIR`）
- `dot/claude/rules/working-directory.md`
- `test/claude-settings-env.test.sh`
