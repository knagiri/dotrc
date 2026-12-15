# repo 単位の dotrc 設定と hook

対象: `githooks/pre-push`、`githooks/run-pre-commit`、`githooks/lib/run-configured.sh`、`githooks/pre-commit`
（main ガード）、`bin/agent-worktree` の既定の seed、`repo-baseline` skill の手順 6。

dotrc の道具が repo ごとに要る取り決め（push 前に通すコマンド、新しい worktree へコピーするパス）を、
repo に dotrc 用のファイルを commit せずに持たせる。勤務先のチームの repo にも当てるので、個人の道具の
ファイルを tracked にしない。

## 設定は共有の git dir の `.git/config` に置く

```ini
[dotrc]
    prePush = mise run check          # push 前に通すコマンド。中身は repo が決める
    preCommit = mise run lint-fast    # 任意。速いものだけ
    worktreeSeed = .env.local         # 複数値。新しい worktree へコピーするパス
[hook "dotrc-main-guard"]
    event = pre-commit
    command = <dotrc>/githooks/pre-commit
[hook "dotrc-pre-push"]
    event = pre-push
    command = <dotrc>/githooks/pre-push
[hook "dotrc-pre-commit"]
    event = pre-commit
    command = <dotrc>/githooks/run-pre-commit   # dotrc.preCommit があるときだけ
```

`.git/config` は main checkout と全 linked worktree で共有されるので、一度書けば全 worktree に効く。
clone し直すと消えるが、hookdir の hook も clone ごとに入れ直すので手間は変わらない。

読むときは `git config --local` に限る。global の設定や `git -c` の値を拾うと、ある repo のために
書いた確認が別の repo でも走る。

`dotrc.*` と `hook.dotrc-*` は、人が承認した `repo-baseline` の手順で書く。`prePush` は人の push でも
実行される（人は `--no-verify` で回避できる）ので、委譲先が書き換えると、人の push の挙動まで
レビューを経ずに変わる。

## hook は Git の設定で定義する

hook は hookdir（`.git/hooks/` や `core.hooksPath`）ではなく、設定の hook（`hook.<name>.event` /
`.command`）で入れる。hookdir は 1 つの event に 1 ファイルしか置けず、repo が lefthook や pre-commit
等の hook manager を使っていると、そこに dotrc の hook を置けば既存の hook を上書きするか、hook manager
の設定を書き換えることになる。設定の hook なら hookdir に触れずに足せる。

Git 2.56.1 で確かめた挙動は次のとおり。

- 設定の hook が先に、hookdir の hook が後に走る。どれかが失敗しても残りは走り、1 つでも失敗すれば
  commit・push は止まる。`git hook list <event>` は設定の hook を名前で、hookdir の hook を
  `hook from hookdir` で並べる。`core.hooksPath` を設定した repo でも同じに並ぶ
- hook は作業ツリーの root で起動される（subdir から push しても同じ）。linked worktree では、その
  worktree の root で走り、`GIT_DIR` が worktree の git dir を指した状態で渡される
- command には、git が hook の引数（pre-push なら remote の名前と URL）を後ろに付け、stdin に ref の
  一覧を流す
- `--no-verify` は設定の hook も飛ばす
- `git hook list <event>` は、hook があれば 0、無ければ 1（`warning: no hooks found`）で終わる

Git 2.43.0 は設定の hook を何も言わずに無視する（hook を登録した repo で push が素通りする）。
`git hook list` も無く、`unknown subcommand` で 129 を返す。PATH の上では新しい Git でも、
`/usr/bin/git` を直接呼ぶ道具などからは古い Git が走ることがある。

この挙動から、次の形にしている。

- command には 1 行のシェルコマンドではなく、引数と stdin を捨てるスクリプトのパスを書く
  （`githooks/pre-push` と `githooks/run-pre-commit`）。値を直接 command にすると、git の引数が
  コマンドの後ろに付く
- スクリプトは `git rev-parse --show-toplevel` へ移動し、`git rev-parse --local-env-vars` が挙げる
  変数（`GIT_DIR` / `GIT_INDEX_FILE` 等）を外してから値を実行する。外さないと、linked worktree で
  走ったコマンドの中の git は、`git -C <別の repo>` でも hook 元の repo を見る。root への移動は git が
  起動した場合には既に済んでいるが、スクリプトを直接呼んだ場合にも同じ場所で走るように持たせている
- pre-commit の経路（`githooks/run-pre-commit`）だけは `GIT_INDEX_FILE` を残す。`git commit -a` や
  `git commit <paths>` の間、commit される内容は git が `GIT_INDEX_FILE` で渡す一時的な index にあり、
  外すとコマンドは古い index を読んで、検査する内容を見ないまま通る。pre-push には対応する index が
  無いので、すべて外す
- 値が 2 つ以上あるキーと、空・空白だけの値は、実行せずに失敗させる。`git config --get` は複数の値の
  最後だけを返し、空の値は `sh -c` が何もせず 0 で終わるので、どちらも設定した確認が走らないまま
  通ってしまう
- `.git/hooks/pre-commit` の main ガードの symlink は残す。古い Git からの commit でもガードが走る。
  ガードは 2 回走っても害が無い
- `repo-baseline` は、PATH 上の Git で `git hook list` が使えない（129）なら設定の hook は登録せずに
  報告する（symlink と `dotrc.worktreeSeed` は Git の対応に依らず効くので入れる）

既存の hookdir の hook は上書きしないので、repo の lefthook・pre-commit 等はそのまま走る。
`repo-baseline` の「`pre-commit` が既にあれば skip」「`core.hooksPath` があれば skip」は hookdir の
symlink にだけ掛け、設定の hook には掛けない。

repo の pre-push hook が同じ確認を既に回しているなら、`dotrc.prePush` は書かない。同じ確認が 2 回
走って push が遅くなるだけになる。

## push 前の確認が無い repo

`git hook list pre-push` が空の repo でも、push は止めない。止めると、baseline を当てるまでその repo
では委譲が 1 件も完了しなくなる。push 前の確認が無い分は CI と review で補う。push する側の道具がこの
状態を報告する場合は、「push 前のチェック無し」を載せて baseline の適用を促すことを要件とする。
Git が `git hook list` に対応していないときは、hookdir の pre-push の有無だけを見て「設定の hook は
実行されない」を載せる。

## worktree の seed

`agent-worktree` は `git config --local --get-all dotrc.worktreeSeed` の各値を、新しい worktree へ
コピーするパスとして扱う。値の検証（絶対パス・checkout の外はエラー）、存在しないパスの skip、
`--seed` との重複の除去は、旧来の tracked なリスト（`.claude/worktree-seed` / `.agent/worktree-seed`）
と同じである。値が 1 つでもある repo では旧来のリストを読まず、値が無い repo では警告を出しながら
旧来のリストを読む。

config に移すと、リストが commit されてレビューされること、clone し直しても残ることは失う。clone
ごとに baseline で設定し直す前提で、利用者が 1 人なので許容している。config は agent の種類に依存
しないので、`.claude/` と `.agent/` を両方読む必要も無くなる。
