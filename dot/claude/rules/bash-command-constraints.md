## Bash ツールのコマンド制約

許可設定（allowlist）にマッチせず毎回手動承認になる形を避ける。詳細: <https://code.claude.com/docs/en/permissions>。cwd ズレの `cd`/`git -C` は allowlist でなく `/cd` で直す（[working-directory.md](./working-directory.md)）。

### 承認が必要になるパターン

| パターン | 例 | 代替 |
|---|---|---|
| `$VAR` 変数展開 | `docker --context $CTX ps` | リテラルで書く |
| バックスラッシュエスケープ空白 | `cd Application\ Support` | `"Application Support"` |
| 自動剥がしされない process wrapper | `npx`, `docker exec`, `devbox run`, `watch`, `setsid`, `find -exec`, `find -delete` | 直接インストール、または末端まで具体化した allow（`Bash(npx prettier --check .)` 等） |
| allowlist 外かつ組み込み read-only でないコマンド | `tar`, `gzip`, `mv` 等 | allow 追加か専用ツールで代替 |

`git -C <dir>` は `$VAR` 無しでも allow が無い（[claude-settings.md](./claude-settings.md)）。

### 評価ルールと代替手段

- **複合コマンド**: `|`, `&&`, `||`, `;`, `|&`, `&`, 改行や `$()` 自体は承認トリガーにならず、各サブコマンド単位で評価される（1 つでも未許可・変数展開があれば承認要求）。
- **組み込み read-only（allow 不要・変更不可）**: `ls`, `cat`, `head`, `tail`, `grep`, `find`, `wc`, `diff`, `stat`, `du`, `cd`, および `git status`/`log`/`diff`/`show` 等の read-only サブコマンド。
- **自動剥がし process wrapper**: `timeout`, `time`, `nice`, `nohup`, `stdbuf`, フラグ無し `xargs` は剥がされて内側コマンドで照合される。
- **その他代替**: 複数コマンド＝依存が無ければ並列 Bash 呼び出し、`setsid`/`nohup`＝`run_in_background: true`、`watch`＝`/loop`、`find -exec`/`-delete`＝`find ... -print` をフラグ無し `xargs` へ渡す。
