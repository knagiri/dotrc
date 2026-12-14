# ツール設定の共通 / マシン固有の分離

ツール自身が書き換える設定ファイルやホスト固有値を含む設定ファイルを、tracked の共通設定と untracked のマシン固有設定へ分ける規約と、ツールごとの戦略を定める。

## 規約（共通の型）

1. tracked ファイルには全マシン共通の値だけを置く。
2. マシン固有値とツールの書き込み先は untracked で checkout の外に置く。dotrc 固有の配置先は既存の `${XDG_CONFIG_HOME:-$HOME/.config}/dotrc/` に揃える（`docs/design/dotrc-machine-config.md`）。
3. ツールごとの戦略は次の 2 種類から選ぶ。
   - **ツール側 layering**: ツールが複数ファイルを順に読む仕組みを使い、共通とローカルを別ファイルのまま置く。
   - **deploy 側合成**: ツールに個人用 layering が無い場合に、同期スクリプト（`bin/dotrc-settings-sync`）が共通と overlay を合成した実ファイルを書き出す。
4. 対象ツールを増やすときは下の戦略表に行を足す。

## ツールごとの戦略

| ツール | 戦略 | 共通（tracked） | マシン固有 / 書き込み先（untracked） | live（ツールが読む場所） |
|---|---|---|---|---|
| git | ツール側 layering | `dot/git/config` | `~/.gitconfig` | `$XDG_CONFIG_HOME/git/config` と `~/.gitconfig` |
| Claude Code | deploy 側合成 | `dot/claude/settings.json` | `${XDG_CONFIG_HOME:-$HOME/.config}/dotrc/claude-settings.local.json` | `~/.claude/settings.json` |
| agy | deploy 側合成 | `dot/agy-cli/settings.json` | `${XDG_CONFIG_HOME:-$HOME/.config}/dotrc/agy-settings.local.json` | `~/.gemini/antigravity-cli/settings.json` |

## ツール側 layering（git）

git は `$XDG_CONFIG_HOME/git/config` に続けて `~/.gitconfig` を読み、単一値設定では後勝ちで `~/.gitconfig` が勝つ。また `~/.gitconfig` が実在すると `git config --global` の書き込み先も `~/.gitconfig` になり、tracked な `dot/git/config` へ落ちない。`[include]` では `git config --global` の書き込み先が変わらないため、二層読み込みを採る。

ホスト固有の `user.signingkey` 等は `~/.gitconfig` 側へ置く。`dot/git/config` には `commit.gpgsign = true`・`gpg.format = ssh` があるため、鍵を移す際は各マシンの `~/.gitconfig` に `user.signingkey` を設定する前提になる。

## deploy 側合成（`bin/dotrc-settings-sync`）

Claude Code の `~/.claude/settings.local.json` はホームディレクトリ起動時にしか読まれず、`autoMode` のような設定も `~/.claude/settings.json` 等に限られる。symlink のまま wrapper の `--settings` へ逃がす案は、wrapper を通らない起動で設定が抜けるうえツール書き込みの混入も解けないため採らない。Claude Code・agy ともに live を実ファイルにし、共通と overlay を合成して書き出す。

### 差分の表現と合成規則

マシン単位で共通項目を削除する要求は置かず、加算と上書きだけの自前 overlay を採る。JSON Merge Patch（RFC 7396）は配列を丸ごと置換するため overlay に共通配列を複写することになり、共通側の変更を覆い隠す。JSON Patch（RFC 6902）は配列添字に依存するため共通配列の変更で壊れる。

合成 `merge(common, local)` は次の一般則 1 本で動く。

- オブジェクトは再帰的に合成する。
- 配列は `common` の後に `local` を連結し、最初の出現を残して重複を除く（順序保持。`jq` の `unique` はソートするため使わない）。要素がオブジェクト（`hooks` の matcher 付き要素など）のときは値全体の等値で比べる。
- スカラーは `local` が勝つ。ただし `common` 側がオブジェクトまたは配列のパスへ `local` が異なる型を置いていた場合は、共通の `deny` や hook を欠落させないため `common` 側を保ち警告を出す。

### capture と fast path

1 回の同期は、live にあるツールの書き込みを overlay へ移す capture と、`merge(new_common, overlay)` による live の書き直しの 2 段を続けて行う（冪等）。

前回の生成物 `last_generated.json` と live がバイト一致していればツールの書き込みは無いので、既存の overlay をそのまま使う（fast path）。これにより、overlay を手で編集した変更も上書きされずに次回の同期で live へ反映される。

バイト不一致のときだけ `local_new = live − (last_common ∪ new_common)` を計算して overlay を置き換える。前回の生成物との差分を足し上げる方式にしないのは、ツール UI で既定値へ戻した値や要素の削除が overlay に残り続けるためである。`last_common` も合わせて引くことで、PR で共通から消した項目が overlay へ漏れ込むのを防ぐ。

- 共通に存在しないキー（`autoMode`・`trustedWorkspaces` 等）は空配列・空オブジェクトを含めそのまま残す。
- 共通に存在するキーでは、減算の結果が空になったオブジェクト・配列は落とす。
- スカラーは `last_common`・`new_common` のどちらとも異なるときだけ残す。ツールの UI で共通と同じ値に戻すと overlay から消え、以後は共通へ追従する。

### 共通項目の消失・書き換えと警告

共通設定の変更経路は repo 側の PR に限る前提なので、`last_common` にあったキーや配列要素が live から消えていた場合（配列要素の書き換えは「元の要素が消え、新しい要素が増えた」と見える）は異常経路として扱う。ただし同期を止めると新しい `deny` や hook の反映も止まるため、同期自体は止めずに完遂する。元の要素は `new_common` から復元し、書き換え前の live は状態ディレクトリへ退避して stderr に警告を出す。

さらに同期のたびに、合成結果を変えない非ブロッキング警告を stderr に出す。

- **保護キーの上書き**: overlay がセキュリティ境界を緩和・無効化しうるスカラーキーを持っているとき。対象はツールごとの短いリストで、Claude Code は `disableAllHooks`・`permissions.defaultMode`、agy は `toolPermission`・`agentMode`・`enableTerminalSandbox`・`allowNonWorkspaceAccess`。
- **共通への追従停止**: overlay が上書きしているスカラーについて、`last_common` と `new_common` の間で共通側の値が変わった（または新しく追加された）とき。追従させるにはツールの UI で共通と同じ値に戻すか、overlay から該当キーを消して同期を実行する。

### 書き込み・排他・参照元の固定

- 対象ごとに `flock` で排他し、`deploy.sh` と git hook の同時実行に備える。ロックファイルは状態ディレクトリの外側に置き、未移行判定に使う状態ディレクトリを不用意に作らない。
- 生成物は live と同じディレクトリの一時ファイルへ書き出し、単一の JSON オブジェクトであることを検証したうえで元のファイルモードを保って `mv` で置き換える（複数 session の hot-reload 中に空や途中の JSON を読ませないため）。
- live が壊れた JSON なら短く再試行し、回復しなければ capture を飛ばして原本を状態ディレクトリへ退避・警告し、`merge(new_common, 既存 overlay)` で再生成する。
- live を読んでから `mv` するまでの並行書き込みで変更を落とさないよう、`mv` 直前に live のハッシュを読み直し、変化していれば capture からやり直す（窓を縮める設計であり完全排除はしない）。
- `last_generated.json` と `last_common.json` は live の `mv` の後に更新する。
- 共通設定はスクリプト自身の配置から解決した main checkout のファイルを読む（呼び出し側の cwd や linked worktree は使わない）。委譲 worktree の未レビュー設定が `$HOME` へ展開されるのを防ぐためである。
- Claude Code の live は `~/.claude/settings.json` に固定し、`CLAUDE_CONFIG_DIR` は見ない。状態 1 組を複数ディレクトリで共有すると capture の差分計算が壊れるためである。

### 同期の契機と初回移行

同期の契機としては `deploy.sh`（初回移行と手動同期）と `githooks/post-merge`（main working tree の既定ブランチでの merge 時）の 2 経路からの呼び出しを想定している（現行の `bin/deploy.sh` と `githooks/post-merge` にはまだ組み込まれておらず、現在は `bin/dotrc-settings-sync` を直接実行して使う）。`dot/git/config` は `pull.rebase = false` のため通常の pull と fast-forward で `post-merge` が発火する。Claude の SessionStart hook では起動ごとの負荷と複数 session の競合を避けるため同期しない。

想定設計では、初回移行を `deploy.sh` 側のみが `migrate` サブコマンドで担い、`post-merge` 側は `--if-migrated` を付けて状態初期化済みの対象だけを同期する（未移行の対象を無人で動かさないため）。

- 移行前に既存の live 原本を状態ディレクトリへ退避する。
- live が symlink（または退避済みファイル `--source` 指定）のときは `source − common` を overlay として計算し、symlink を実ファイルへ置き換える。
- live が既に実ファイルのときは、symlink が切れた時点の古い共通設定が残っている可能性がある。今の共通だけを引くと過去に共通から削除された項目が overlay へ吸い込まれるため、`git log --follow` で辿れる共通ファイルの全版と現行版の和を引く。
- `--source`・有効な symlink・既存の実ファイルから移行して overlay を抽出した場合は、結果の overlay を人が確認できるよう標準出力へ出す（未存在・壊れた symlink・既移行の再実行時は出力しない）。

CLI の引数・終了コード・状態ファイルの配置の詳細は `bin/dotrc-settings-sync` のヘッダを正典とする。
