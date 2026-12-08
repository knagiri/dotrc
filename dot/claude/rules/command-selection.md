## コマンド選択の優先順位

### 避けるべきコマンド

| 避けるべき | 代わりに使う | 理由 |
|---|---|---|
| `grep` | `rg` または Grep ツール | 高速で `.gitignore` を自動尊重 |
| `find` | `fd` または Glob ツール | 高速で簡潔 |
| `cat` / `head` / `tail` | Read ツール | 行番号・範囲指定が可能 |
| `sed` / `awk` | Edit ツール | 差分が明確でレビューしやすい |
| `python -c '...'` 等でのパース | `jq`（JSON）、`yq`（YAML） | ランタイム不要でパイプ回避 |
| heredoc（`cat > file <<EOF`）/ `echo >` / `printf >` | Write ツール（部分変更は Edit） | シェルを通らないため `$` や入れ子の区切り語（`EOF` 等）で閉じ損ねて後続行がコマンド実行される事故を防ぐ |

実例: dotrc/docs/incidents/nested-heredoc-ran-as-commands.md

### `auto` 等で入る Bash 優先の指示より、この表を優先する

permission mode `auto` 等の「file ops は Bash でやれ」指示と衝突しても、ユーザー明示規約であるこの表を優先する。

### スクリプトで複数行を消したら `git diff` で消えた範囲を確かめる

一括置換や行範囲・pattern 削除は行番号ズレや想定外一致で隣のコードまでエラー無しに消しうる（消えたのがテストだと suite も通る）。可能なら Edit ツールで削除範囲を文字列明示し、スクリプト削除時は直後に `git diff` で確認する。
実例: dotrc/docs/incidents/scripted-delete-removed-neighbor.md
