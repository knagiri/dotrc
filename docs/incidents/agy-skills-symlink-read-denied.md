# `agy` の `read_file` が `~/.gemini/config/skills/` 配下の外部 symlink を拒否した

## 経緯

`bin/deploy.sh` は `dot/claude/skills/<name>` を `~/.gemini/config/skills/<name>` へディレクトリ
symlink で展開していた。`agy` は起動時の skill 一覧注入には symlink 越しでも成功するため
見かけ上は展開できていたが、実際のセッションで skill を遅延読み込みする段になると `read_file` が
ハードコードされた保護境界ルールに当たって失敗した。

## 観測

scratch ディレクトリを cwd にし、許可ルール無し・auto mode で `agy --mode auto --print-timeout 240s --output-format stream-json -p "<各パスを read_file せよ>"` を実行し、`step_update` の `state`（`DONE` / `ERROR`）と `error.message` を確認した。

- `~/.gemini/config/skills/<name>/SKILL.md`（`<name>` が repo へのディレクトリ symlink）: `ERROR`
  ```
  Permission denied for read_file(<dotrc>/dot/claude/skills/<name>/SKILL.md). Matches hardcoded system protection boundary rule.
  ```
- `~/.gemini/config/skills/<probe>/SKILL.md`（`<probe>` は実ディレクトリだが `SKILL.md` が外部へのファイル symlink）: `ERROR`
- `~/.gemini/config/skills/<probe>/SKILL.md`（実ディレクトリ・実ファイルのコピー）: `DONE`
- `~/.gemini/config/rules/*.md`（実ファイル）、`~/.gemini/config/agents/*.md`（`agents` がディレクトリ symlink）、`~/.gemini/config/AGENTS.md`・`hooks.json`（ファイル symlink）: いずれも `DONE`

拒否条件は「`~/.gemini/config/skills/` 配下のパスが、その外へ解決される symlink であること」だった。

## 直し方

`bin/lib/agy-skills-sync.sh` を新設し、`bin/deploy.sh` から `~/.gemini/config/skills/` へ実ファイルの
再帰コピー（ソース内 symlink も `-L` で実体化、各 skill ディレクトリ直下に `.dotrc-agy-generated` マーカー配置）
として同期する方式へ切り替えた。旧 deploy 由来の `<src-dir>` 配下を指す symlink は移行・prune し、
手置きのディレクトリ／ファイルおよび外部 symlink は警告して保護する。

## 反映先

- `bin/lib/agy-skills-sync.sh` / `bin/deploy.sh`
- `dot/claude/rules/dotrc-deploy.md`（§2〜§5: コピー同期方式と `bin/deploy.sh` 再実行要件）
- `docs/design/multi-agent-architecture.md`（「Agent 固有の差異への対処」）
