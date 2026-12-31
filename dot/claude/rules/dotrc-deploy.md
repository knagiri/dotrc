---
paths:
  - "**/dot/**"
  - "**/bin/deploy.sh"
  - "**/src/agent-queue/**"
---

## dotrc の展開経路（`bin/deploy.sh`）と新規エントリの落とし穴

このリポジトリ（dotrc）の `dot/` 配下は、原則として `bin/deploy.sh` が張る symlink 経由でホームから
参照される（一部は実ファイル生成やコピー同期で展開される。§2 を参照する）。**symlink はエントリ単位で張られるため、新しいトップレベルエントリを足しても
`deploy.sh` を再実行するまでホーム側からは不可視のまま**になる。この rule は dotrc の
`dot/` ツリー、`bin/deploy.sh`、`src/agent-queue` を触る作業でだけロードする（他リポジトリ
では効かない話なので `paths` でスコープする）。

### 1. 実物を読んでから書く

展開方式を説明・変更する前に `bin/deploy.sh` を Read する。以下は現時点の要約であって、
スクリプト側が変われば古くなる。記憶や本 rule の要約だけを根拠に「ここに symlink が
張られるはず」と決めない。

### 2. 展開方式

`deploy.sh` は `dot/` 直下の各エントリ名でループし、次のいずれかで symlink を張る。

| 対象 | 挙動 | 結果 |
|---|---|---|
| `MergeLinkMap` に載るもの（現状 `claude` / `gemini-config` / `agy-cli` / `systemd-user`） | ディレクトリ丸ごとではなく、**配下の各エントリを個別に** link（`MergeLinkSkip` に載るファイルは除く）。展開先は `:` 区切りで複数持てる | `dot/claude/<entry>` → `~/.claude/<entry>`、`dot/gemini-config/<entry>` → `~/.gemini/config/<entry>`、`dot/agy-cli/<entry>` → `~/.gemini/antigravity-cli/<entry>`、`dot/systemd-user/<entry>` → `~/.config/systemd/user/<entry>`（`claude/settings.json`・`agy-cli/settings.json` は `MergeLinkSkip` で除外） |
| `dot/agent` | 共通指示 `AGENTS.md` を両 agent 側へ link（`~/.agent` は作らない） | `dot/agent/AGENTS.md` → `~/.claude/AGENTS.md` および `~/.gemini/config/AGENTS.md` |
| `CustomLocationMap` に載るもの（現状 `git` / `nvim`） | ディレクトリ丸ごとを指定先へ link | `dot/git` → `~/.config/git` |
| それ以外 | ディレクトリ／ファイル丸ごとを link | `dot/<name>` → `~/.<name>` |

`claude` と `agy-cli` / `gemini-config` が merge 方式なのは、各ディレクトリにツール自身が作る実体（`projects/`, `sessions/`, `brain/`, `conversations/` 等）が同居しており、丸ごと差し替えられないため。また `dot/claude/rules/` の共通 rule は `bin/lib/agy-rules-sync.sh` で frontmatter を変換して `~/.gemini/config/rules/` へ書き出し、`dot/claude/skills/` の共通 skill は `bin/lib/agy-skills-sync.sh` で `~/.gemini/config/skills/` へ実ファイルのコピーとして同期する（`agy` の `read_file` が `~/.gemini/config/skills/` 配下から外へ解決される symlink を拒否するため）。

`MergeLinkSkip` に載る `dot/claude/settings.json` と `dot/agy-cli/settings.json` は symlink されず、`bin/dotrc-settings-sync` により main checkout の共通設定とマシンローカルの overlay を合成した実ファイルが `~/.claude/settings.json`・`~/.gemini/antigravity-cli/settings.json` へ書き出される。初回移行と手動同期は `bin/deploy.sh`（`migrate`）で、移行済み対象の自動同期は main working tree の既定ブランチの `githooks/post-merge`（`sync --if-migrated all`）で実行される。詳細は `dotrc/docs/design/machine-local-config-overlay.md` と `bin/dotrc-settings-sync` のヘッダを参照する。

実例: dotrc/docs/incidents/agy-skills-symlink-read-denied.md

### 3. 結果 — 何が自動反映され、何が反映されないか

- **既に linked なディレクトリの中へのファイル追加・編集は自動反映される。** 例: `dot/claude/skills/`
  や `dot/claude/rules/` にファイルを足す・直す場合、Claude Code 側（`~/.claude/skills` / `~/.claude/rules`）は
  symlink が既にあるので、その先の実体が変われば見える。`deploy.sh` の再実行は要らない。なお symlink が指すのは
  `deploy.sh` を走らせた checkout なので、linked worktree 側で足したファイルはその checkout
  へ merge / pull されて初めて現れる（これは deploy 方式ではなく worktree の性質による）。
- **コピー同期する `agy` 側の rule / skill は自動反映されない。** `dot/claude/rules/` と `dot/claude/skills/` は
  `~/.gemini/config/{rules,skills}/` へ実ファイルとして書き出すため、新規追加だけでなく既存ファイルの編集・削除を
  `agy` 側へ反映するときも `bin/deploy.sh` の再実行が要る。
- **実ファイル生成の `settings.json` は編集しただけでは反映されない。** 展開先（live）の
  `~/.claude/settings.json` と `~/.gemini/antigravity-cli/settings.json` は symlink ではなく
  `bin/dotrc-settings-sync` により生成される実ファイルのため、共通設定（`dot/claude/settings.json`・
  `dot/agy-cli/settings.json`）を編集しても同期されるまで live へ反映されない。移行済み対象は
  main working tree の既定ブランチでの pull / merge 時に `githooks/post-merge` で自動同期されるが、
  hook が走らない経路（rebase pull・衝突解決後の commit・手編集の反映等）では `bin/deploy.sh` または
  `bin/dotrc-settings-sync` を実行する（未移行対象は `sync` で拒否されるため、初回移行には
  `bin/deploy.sh` または `bin/dotrc-settings-sync migrate` が要る）。また、`bin/deploy.sh` と `--repo`
  無しの `bin/dotrc-settings-sync` は共通設定を main checkout からしか読まないため、linked worktree で
  共通設定を編集しても main checkout へ統合して同期するまで live に反映されない。
- **新しいトップレベルエントリは反映されない。** 例: `dot/claude/agents/` を新設した場合、
  `~/.claude/agents` という symlink 自体が存在しないので、`deploy.sh` を再実行するまで
  ホーム側から一切見えない。`dot/` 直下に新しいディレクトリを足した場合（→ `~/.<name>`）も同じ。

境目は「そのエントリに対応する symlink が既にあるか」と「symlink か実ファイル生成・コピー同期か」であって、ファイルが repo に
commit されたかではない。ただし symlink 経路そのものに乗らない成果物もある（§5）。

### 4. したがって、新規エントリや `agy` 側同期対象を変える変更では展開を明示する

`dot/` 配下に新しいトップレベルエントリ（`dot/<name>/` や `dot/claude/<entry>/`）を足す変更、または
`dot/claude/rules/`・`dot/claude/skills/` を編集して `agy` 側へ反映させたい変更では、
`bin/deploy.sh` の再実行が要る旨を作業サマリや PR 本文に明記し、可能なら手元で展開を確認する。

```
bin/deploy.sh
ls -ld ~/.claude/agents      # symlink が張れたか確認（エントリ自身を見る。中身の列挙は不可）
```

検証を `ls -ld`（または `readlink`）にするのは、`ls -la` だと落とし穴があるため。`ln -snvf`
の宛先が**既に実体ディレクトリとして存在する**場合、`ln` はエラーにせずそのディレクトリの
中へ symlink を作る（例: `~/.claude/agents` が実ディレクトリなら `~/.claude/agents/agents`
が作られ、`~/.claude/agents` 自体は未展開のまま黙って残る。Claude Code 自身が `agents` を
実ディレクトリとして先に作ることは現実的にありうる）。`ls -la ~/.claude/agents` はこの入れ子
symlink の行を列挙してしまい、「張れた」と誤読しうる。エントリ自身の種別を見る `ls -ld` /
`readlink` ならこの誤読を避けられる。

merge して終わりにすると、repo 上は正しいのにホーム側は未展開という乖離が残り、しかも
その乖離は「機能が黙って無いだけ」として現れるので気づきにくい。Claude Code 側の既存 symlink
ディレクトリ内へのファイル追加・編集だけは、この手当ては不要（§3 のとおり自動反映される）。

再実行には副作用もある点は把握しておく。symlink 張り自体は冪等（`ln -f` で毎回上書き）で、
`~/.bashrc` への DOTRC ブロック追記もブロック先頭行をマーカーにした冪等ガードを持つ（既に
入っていれば追記しない）。ガードはマーカー文字列の一致しか見ないので、既存ブロックが
（checkout パスの変更等で）別の checkout を指していても「入っている」と判定して追記を
skip する。その場合 `deploy.sh` は stderr に一言出す（`already in ...; skipped (it may
point at another checkout)`）ので、黙って乖離することは無い。`~/.gemini/config/skills/`
配下の `.dotrc-agy-generated` 付きディレクトリは再実行のたびに丸ごと削除・再生成されるため
生成コピーへの手編集は失われ、マーカー無しの手置きエントリや外部 symlink は警告を出して
skip される。また、`bin/dotrc-settings-sync migrate` が `agy`・`claude` に対して実行され、移行済みなら
同期（`sync`）され、未移行なら初回移行される（未移行の既存ファイルから取り出された overlay は stdout に
出力される）。Go が入っている環境では agent-queue の `make install` は再実行のたびに走る。

ガードが入る前に再実行した環境には、DOTRC ブロックが重複したまま残っていることがある。
ガードは既存の重複を掃除しないので（ホームのファイルを書き換える話なのでスクリプトには
持たせない）、気になる場合は `~/.bashrc` の重複ブロックを手で整理する。

### 5. symlink では届かないもの — ビルド成果物は再ビルドが要る

`bin/agent-queue` は symlink ではなく `make -C src/agent-queue install` が `bin/` へ吐く
バイナリで、`.gitignore` に入っている（実体は checkout ごとのローカルビルド。`bin/claude-queue` は
同じ `make build` が張る `agent-queue` への相対互換 symlink で、同じく `.gitignore` 対象）。したがって
`src/agent-queue` を変更した PR を merge / pull しても、**バイナリは更新されない**。`dot/` 配下の
skill / rule（§2〜§3）とも、`bin/deploy.sh` が `~/.bashrc` へ PATH を追加するだけで
symlink は張らない `bin/` のスクリプトとも、反映経路がそもそも違う（`bin/deploy.sh` 冒頭を参照）。

`src/agent-queue` を触ったら、merge 後に再ビルドする。通常は `githooks/post-merge` が行う。
`bin/deploy.sh` がこれを repo 共通の hooks dir（全 worktree で共有。`git rev-parse --git-path hooks`）へ
symlink し、merge（`pull.rebase=false` の pull を含む）で `src/agent-queue` に差分が入れば、その
checkout で `make build` が走る。再ビルドされない場合は下の手順で手動で再ビルドする。されないのは、
rebase pull・衝突を解決して commit した merge・hook 未導入の checkout・`git merge --squash`
（hook は走るが HEAD が動かないので差分無しとして何もしない）、
そして go が PATH に無い環境（mise 未 activate の非対話 shell を含む。この場合 hook は stderr に通知を出す）。

ビルド先は実行した checkout の `bin/`
（`Makefile` の `BIN` は `git rev-parse --show-toplevel` で解決する）で、ホームの PATH に
乗るのは `bin/deploy.sh` を走らせた checkout の `bin/`（§3 と同じ理屈）。委譲先 agent は既定で
linked worktree で作業するため、worktree 側で `make install` してもホームから叩かれる
バイナリは更新されない。ホーム側へ反映したいなら、`bin/deploy.sh` を走らせた checkout（通常
main の working tree）側で再ビルドするか、worktree の変更をそちらへ merge / pull してから
再ビルドする。

**linked worktree で作業している agent は、この再ビルドを checkout を跨いで自分で行わない。**
別 checkout の `bin/` への書き込みは worktree のスコープ外であり（`session-scope.md` §2）、
`cd` / `git -C` で checkout を渡り歩いて回避するのも承認プロンプトで詰まる
（`working-directory.md`）。merge 後に再ビルドが要る旨を委譲元・人間へ報告し、そこで止まる。

```
make -C src/agent-queue install
find src/agent-queue -name '*.go' -newer bin/agent-queue   # 出力が空ならバイナリがソースより新しい
```

ソースは直っているのにバイナリは古い、という乖離は「直したはずの挙動が直っていない」として
現れる。修正内容そのものを疑う方向へ切り分けが向かうので、原因に辿り着くまでが遠い。

### 6. agent-queue を実データで確かめるときは DB のコピーを指す

agent-queue の DB を開くサブコマンドは（status や picker のような読むだけのものも含めて）
どれも、開いた時点で `queue` view の作り直し（定義が変わっているとき）・未適用の移行・WAL への
切り替えを行いうる（`internal/db/open.go` の `Open`）。`reset` は DB ファイルそのものを消すので、
なおさら実 DB を指さない。したがって `--dry-run` や読むだけのつもりの
コマンドでも、指した DB に書き込みうる。`--dry-run` が止めるのは休眠などの副作用であって、DB を
開くことによる書き込みではない。

実 DB（`${XDG_STATE_HOME:-~/.local/state}/agent-queue/session-queue.db`、既存環境は `~/.claude/session-queue.db`）の挙動を確かめたいときは、`.backup` で取ったコピーを
`AGENT_QUEUE_DB`（または `CLAUDE_QUEUE_DB`）で指して実行する。

```
sqlite3 -readonly ~/.claude/session-queue.db ".backup <コピー先>"
AGENT_QUEUE_DB=<コピー先> agent-queue watch --dry-run
```

ファイルの `cp` ではなく `.backup` を使うのは、WAL モードで hook が書き込み中の DB を一貫した
状態で写すため。コピーが隔離するのは DB だけで、プロセスや tmux への副作用は隔離しない。
コピーにも実在の session が載っているので、`--dry-run` を外した `watch` は実在の session を
止めうる。

実例: dotrc/docs/incidents/claude-queue-dry-run-writes-db.md
