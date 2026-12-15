# `agy` の無人委譲先で git が常に失敗し、`.git` の `read_file` で承認待ちのまま止まった

## 経緯

`bin/agent-worktree` は linked worktree `<wt>`（`<repo>/.worktrees/<name>`）で `agy --mode auto -i` を
無人起動する。この委譲先では git コマンドが常に exit 128 で失敗した。agent は原因を調べようとして
worktree の `.git` ファイルを `read_file` した。その読み取りで承認プロンプトが出て、人間不在のまま
止まった。

`agy` の auto mode はコマンドを既定でサンドボックス内で実行する（会話ログ上は `Ran in the sandbox`
と出る）。サンドボックスから見えるのは workspace（= `<wt>`）と `/tmp` などに限られる。`<wt>/.git` は
`gitdir: <repo>/.git/worktrees/<name>` の 1 行を持つファイルで、指す先の共有 git dir（`<repo>/.git/`、
以下 `<G>`）は workspace の外にある。

## 観測

`agy` 1.5.30 / 1.5.31 で、cwd を `~/` 配下の repo の linked worktree `<wt>` にし、次の形で実行した。

```
env -u TMUX_PANE AGENT_QUEUE_IGNORE=1 agy --mode auto --print-timeout 180s --settings <S> \
  -p "<コマンドを BypassSandbox false で 1 回だけ実行し生の出力を返せ>"
```

- `S={"trustedWorkspaces":["<wt>"]}` で `git rev-parse --git-common-dir` は
  `fatal: gitfile does not point to a valid repository: <wt>/.git` で exit 128 になった。
- `/tmp` 配下に作った repo と worktree では同じ実行が成功した。`/tmp` はサンドボックスから見えるため
  と推定している。再現やテストを `/tmp` やスクラッチ領域で行うと空振りする。
- `--add-dir <G>` を足すと git は通るが、コマンドの既定 cwd が `<G>` になり、`git rev-parse
  --abbrev-ref HEAD` が本体 checkout の `main` を返した。`--add-dir` の順を入れ替えても同じだった。
- `S` に `permissions.allow` で `read_file(<G>)` を足すと git は `<wt>` を cwd のまま worktree の
  branch で動いた。`permissions.allow` の `read_file` / `write_file` はサンドボックスのファイル grant
  に変換される。CLI ログには glob の対象について `ignoring unsupported sandbox file grant target
  "/etc/*"` と出るので、glob は使えない。
- 書き込みの範囲を測った。`read_file(<G>)` に加えて `write_file` を `<G>/objects`・`<G>/refs`・
  `<G>/logs`・`<G>/worktrees/<name>` に与えると、commit（署名なし）・fetch・push が通った。
  admin dir への書き込みをファイル単位（`HEAD`・`index` 等）の grant にすると、`git add` が
  `Unable to create '<G>/worktrees/<name>/index.lock': Read-only file system` で失敗した。
  `<G>/logs` を外すと commit が `unable to append to '<G>/logs/refs/heads/<branch>': Read-only file
  system` で失敗した。`<G>/hooks/` と `<G>/config` への `touch` は `Read-only file system` で失敗した。
- その範囲では次の 3 つが失敗する。
  - `git push -u` は push 自体は成功して exit 0 を返すが、`could not lock config file <G>/config` で
    upstream を記録できない。
  - `git fetch --prune` で packed ref を消すときは `<G>/packed-refs.lock` を作れず exit 1 になる
    （packed でない ref の更新は通る）。
  - `git commit`（git 2.56）は exit 0 のまま `Unable to create '<G>/packed-refs.lock'` を出す。
- `--settings` の `permissions.allow` は settings.json の allow を置き換える。`--log-file` に出る
  `CLI settings initialized: permissions=&{Allow:[...] Deny:[...]}` を見ると、`allow` だけを渡した
  起動では Allow が渡した要素だけになり、Deny は settings.json のままだった。`deny` だけを渡した起動
  では逆に Allow が settings.json のまま残った。deny が残ることは、`allow` だけを渡した起動で
  `curl --version` が `Matches user-configured deny rule.` で拒否されたことでも確かめた。
- `--mode accept-edits -p` では、grant 無しでも同じ `<wt>` で git が通った。
  `--sandbox -p`（`agent-review-once` の形）では auto mode と同じく exit 128 になった。
- commit 署名（`gpg.format=ssh`、`user.signingkey` が `~/.ssh/` 配下の鍵）が有効だと、サンドボックス
  から鍵が見えず commit が失敗した。今回の grant は git dir だけを対象にしており、これは解消しない。

## 直し方

`bin/lib/agy-git-grants.sh` を新設し、起動ごとの `--settings` に `permissions.allow` として共有 git dir
への grant を載せる。読み取りは `<G>` 全体に、書き込みは `<G>/objects`・`<G>/refs`・`<G>/logs` と
worktree の admin dir（`git rev-parse --git-dir`）に限る。`<G>/config` と `<G>/hooks` はサンドボックスの
外で後から解釈・実行されるため、書き込みを与えない。grant の対象パスは書き換えられうる `.git` ファイルから
引くので、admin dir が `<G>/worktrees/` 直下にあり、その `gitdir` ファイルが worktree の `.git` を指し返す
ときだけ grant を出す。`push -u` の upstream を起動前に `agent-worktree`
側で設定しておく案は採らなかった。未 push の branch に upstream を設定すると、remote-tracking ref が
無いため `[gone]` と表示され、`git-reap-gone` が「remote で消された branch」として扱う対象に入るため。

settings.json の allow が置き換えられて消えないよう、`${ANTIGRAVITY_APP_DATA_DIR:-~/.gemini/antigravity-cli}/settings.json`
の allow を読んで先頭に連結する。settings.json が読めないときは起動前に失敗させる。

grant を与える経路は、`agy` を linked worktree でサンドボックス付きで起動する次の 3 つである。

- `bin/agent-worktree`（無人と `--tmux` の両方）
- `bin/agent-session` の handoff `--launch`（起動元 session の cwd が linked worktree のとき）
- `bin/agent-review-once`（read-only の経路なので読み取りだけ）

`bin/agent-spinoff` は本体 checkout で起動するため対象外とした。`bin/agent-review` は
`--mode accept-edits -p` で起動し、その形では grant 無しで git が通ったため対象外とした。

## 反映先

- `bin/lib/agy-git-grants.sh` / `bin/agent-worktree` / `bin/agent-session` / `bin/agent-review-once`
- `test/agy-git-grants.test.sh` / `test/claude-worktree.test.sh` / `test/agent-session-handoff.test.sh` /
  `test/agent-review-once.test.sh`
- `docs/design/multi-agent-architecture.md`（`agent-worktree` の `agy` 起動と `--settings` の段落）

## 後続の観測

`agy` 1.5.31 で、`~/` 配下の使い捨て repo `<repo>` の linked worktree `<wt>`（通常の repo の
確認は `<repo>`）で次を実測した。

- auto mode では、起動時の `--settings` に `"enableTerminalSandbox": false` を渡してもサンドボックスは
  外れなかった（会話ログに `Ran in the sandbox`）。
- `permissions.allow` に `unsandboxed(git)` を足すと、CLI ログに
  `Invalid "unsandboxed" permission rules found; they are ignored and grant nothing` と出て
  無視された（公式ドキュメントでは `unsandboxed` ルールは business / enterprise アカウント向け）。
- サンドボックス内では commit 署名（ssh 形式、鍵は `~/.ssh`）が
  `error: Couldn't load public key ...: No such file or directory?` /
  `fatal: failed to write commit object` で失敗した。署名を切った同じ commit は通った。
  サンドボックス内の `ls ~/.ssh/` は空だった。
- サンドボックス内の `ssh -T git@github.com` は
  `Bad owner or permissions on /etc/ssh/ssh_config.d/...` で exit 255 になった。
- workspace 内の `.git`（worktree ではない通常の repo）も、grant が無ければサンドボックスから読み取り
  専用だった（`Unable to create '<repo>/.git/index.lock': Read-only file system`）。
- auto mode の `-p` では、agent が `BypassSandbox: true` を選ぶと、allow に無いコマンドもプロンプト無し
  にサンドボックスの外で走った。
- `--mode accept-edits -i` では、grant 無しで allow 済みの `git status` と `git commit`（署名付き）が
  通り、会話ログに `Ran in the sandbox` が残らなかった。allow に無い `uname -s` は承認プロンプトで止まった。

auto mode ではサンドボックスの外で走らせるかを agent が呼び出しごとに決め、script からは決められない。
サンドボックス内で完結させる grant 方式では、commit 署名と ssh の push が解決しない。
