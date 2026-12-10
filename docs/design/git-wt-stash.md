# git-wt-stash: worktree ごとの stash

`git stash` のスタック（`refs/stash` とその reflog）は common git dir にあり、main checkout と
全 linked worktree で共有される。ある worktree の `git stash pop` は、どの worktree で積まれた
entry も先頭から取るので、並行する session の変更が黙って持ち出される。`bin/git-wt-stash` は
entry の置き場所を worktree ごとに分け、他 worktree の entry を既定で見えなくする。
経緯は `docs/incidents/shared-stash-popped-by-subagent.md`。

## 置き場所

entry は per-worktree ref の `refs/worktree/stash` とその reflog に置く。`refs/worktree/*` は
worktree ごとに別の ref で、同じ名前が各 worktree で自分の ref に解決される。同じ ref は見る側に
よって名前が変わる。自 worktree からは `refs/worktree/stash`、main working tree からは
`worktrees/<id>/refs/worktree/stash`、linked worktree から見た main working tree のものは
`main-worktree/refs/worktree/stash`。

受け付けるのは `push [-u] [-m msg]` / `list` / `show|pop|apply|drop [N]` だけで、git へ引数を
素通ししない。`list` は `refs/worktree/stash@{N}` の表記で出し、共有スタックの `stash@{N}` と
取り違えないようにする。`dot/claude/settings.json` は生の `git stash` を deny し、`git-wt-stash` を
allow する。

## push

保存先が `refs/stash` 固定の `git stash store` と、`-u` を持たない `git stash create` では
untracked を含めて積めないので、積むときだけ共有の `refs/stash` を一瞬経由する。

1. message に一意な印を付けて `git stash push` する
2. `refs/stash` の reflog（`%H %gs`）から印の entry を探す。変更があったのに無いときは drop せず
   exit 1 で、印を stderr に出す
3. 先頭に無くても（別 session が間に積んだ）per-worktree ref へ `git update-ref --create-reflog`
   で写す
4. `refs/stash` がまだその commit を指しているときだけ `git stash drop` する。指していない
   （別 session が積んだ、または `refs/stash` を読めない）ときは drop せず、共有スタックにコピーが
   残ることを印と commit 付きで stderr に出して exit 1 にする

3 を 4 の前に置くのは、途中の失敗で entry が両方に残る（どちらにも無くならない）ようにするため。
翻訳されるメッセージは読まず、成否は git の終了コードで、entry の照合は reflog の
`%H %gs` で見る。locale に依存しない。

working tree の変更の有無を push の前に `git status --porcelain` で見ておくのは、印が見つからない
理由が「積むものが無かった」なのか「積んだ entry が消えた・読めなかった」なのかを区別するため。
後者を前者と同一視すると、退避済みの変更を exit 0 で隠す。

ref はあるが reflog が空の状態（期限切れの後など）に積むと、`update-ref --create-reflog` で古い
commit は `list` に出なくなり、次の pop / drop が reflog を書き換えるとその記録も失われる。
push はこの状態を検出したら何も積まず exit 1 で、commit を stderr に出す。`list` と、
N を取る `show` / `pop` / `apply` / `drop` も同じ commit を stderr に出す。

`git stash push` の後から entry を per-worktree ref へ写し終えるまでの間に INT / TERM を受けると、
区間のどこで止まったかにより、変更は共有スタックにだけ、または per-worktree ref にもある
（`update-ref` の後は両方にあり、`git stash drop` の後は per-worktree ref にだけある）。push は
その区間に trap を張り、印と「共有スタックに残っている可能性がある」旨を stderr に出して
130 / 143 で終わる。

## pop / drop

`pop` / `apply` / `show` は `refs/worktree/stash@{N}` を commit に一度解決し、その commit を
`git stash apply` / `show` に渡す。`pop` と `drop` は削除の直前にもう一度解決して同じ commit
であることを確かめ、ずれていれば（間に同じ worktree で別の push・pop・drop が入って index が
動いた、または entry が消えた）消さず exit 1 にする。この場合は 1 つのメッセージで
「何も消していない。list で現状を見る」と伝え、ずれと消失は区別しない。
`pop` と `drop` のうち、変更を apply するのは `pop` だけで、`drop` は削除だけを行う。`pop` で
apply が失敗したら entry は残し、apply が済んだ後の削除が失敗・拒否されたら、変更は apply 済みと
伝える。削除は済んで空になった ref の削除だけが失敗した場合は entry がもう無いので、再度 apply
しないよう併せて伝え、`git update-ref -d` の手順も出す。

最後の 1 件を `git reflog delete --updateref --rewrite` で消しても reflog が空になるだけで ref は
残る。そのため件数は reflog の行数で数え、0 になったら `git update-ref -d <ref> <消した commit>`
で ref を消す。旧値を渡すのは、件数を数えてから消すまでの間に同じ worktree へ入った push の
entry を ref ごと消さないためで、旧値が合わなければ git が拒否し、新しい entry を残す。

存在確認は `git show-ref --exists`（完全一致、git 2.43 以降）で行う。git は `$GIT_DIR/<name>` を
先に引くので、素の名前が `refs/heads/refs/worktree/stash` に解決されるのは worktree の ref が
無いときに限るが、その場合に別の ref の reflog を stash として扱ってしまうため。reflog の読み取り失敗は 0 件として扱わず、失敗として止める。

## reflog の期限切れ

reflog は既定で `gc.reflogExpire`（90 日）と `gc.reflogExpireUnreachable`（30 日）で期限切れになり、
`git gc` / `git reflog expire` に消される。既定で対象から外れるのは `refs/stash` だけで、
`refs/worktree/stash` の entry は消える。明示した `--expire` では `refs/stash` も対象になる。

対策として、`dot/git/config`（global git config）に、上の 3 つの名前それぞれの
`gc.<pattern>.reflogExpire` と `reflogExpireUnreachable` を `never` で置く。linked worktree から
`gc` を回すと main working tree の entry が `main-worktree/refs/worktree/stash` の名前で見えるので、
3 つとも要る。wrapper が push のたびに repo の local config へ書く形は、stash を使っただけで任意の
repo の config が黙って書き換わる副作用になるので採らない。

## worktree の後片付け

`git worktree remove` は per-worktree ref を worktree の git dir ごと、警告無しに消す。作業 dir を
手で消した worktree に対する `git worktree prune` も、登録を消すときに `.git/worktrees/<id>` ごと
`refs/worktree/stash` を消す。
`bin/git-reap-gone` はそのため `refs/worktree/stash` が残る worktree を skip する
（`docs/design/claude-tmux-worktree.md`「委譲 worktree の後片付け」の条件⑤）。作業 dir が無い
worktree も skip するが、その skip 理由は prune の前に
`git reflog show worktrees/<id>/refs/worktree/stash` で中身を確かめるよう案内する。`<id>` は
`$(git rev-parse --git-common-dir)/worktrees/` 下で、`gitdir` ファイルが作業 dir の `.git` を指す
ディレクトリ名である。

## 既知の限界

- 持ち主の単位は worktree で、session ではない。同じ worktree を共有する session（親と
  subagent 等）は互いの entry を区別しない。
- `refs/worktree/stash` は解決が worktree ごとに分かれるだけで、アクセス制御ではない。他
  worktree の ref は名前で指せ、`git stash apply worktrees/<id>/refs/worktree/stash@{0}` は git の
  上では動く。ただしこれは先頭が `git stash` なので Bash tool の deny（`Bash(git stash *)`）に
  当たる。deny をすり抜けるのは `git reflog show|delete worktrees/<id>/…` のように `git stash`
  以外のコマンドで読む・消す経路で、`git-wt-stash` が他 worktree の entry を見せないというだけである。
- deny の `Bash(git stash *)` は先頭が `git stash` のコマンドに一致する。`git -C <dir> stash` の
  ように global option が挟まる形は pattern の形からは一致しない。`git -C` は
  allow に無いので承認の対象になるが、`defaultMode` が auto のときは承認ではなく classifier の
  判定になる。`sh -c 'git stash …'` や git alias も一致しない。共有スタックに entry が常駐
  しないのは正常終了した push の一時 entry に限る。人が生の `git stash` で積んだ entry と、race・
  失敗で残ったコピーは共有されたまま残る。
- push の手順 2 の照合から 4 の `drop` までと、pop / drop の再解決から削除までは別々の git
  コマンドで、その間に別 session が積む窓が残る。push では窓に入られると、相手の entry を drop
  しうる。pop / drop では index がずれた entry を消しうる。「drop しない」「消さない」は照合した
  時点の保証であり、窓は閉じない（直列化は範囲外）。stderr で回収できるのは照合で検出した不一致
  に限り、窓の中で起きた取り違えは検出されず exit 0 になる。push が出す `git stash drop` の行は
  落とした commit を示すので、自分の entry でなければ手がかりになる。それ以外で窓で失われた
  ものは `git fsck --unreachable` 等で探すしかない。
- reflog の期限切れ対策は global git config に依る。`dot/git/config` が展開されていない環境
  （別マシン・CI・HOME の違う実行環境）では効かず、期限を過ぎた entry は `git gc` で黙って
  消える。`git reflog expire --expire=<time>` のように期限を明示すると config は上書きされる。
- `git-reap-gone` の条件⑤は確認した時点の状態である。確認と `git worktree remove` の間に完了した
  push は守らないので、後片付けと stash 操作は並行させない前提になる。
- entry が守られるのは `git-reap-gone` を通る経路だけである。それ以外の削除経路（手作業の
  `git worktree remove` / `prune`、ツールによる自動片付け等）は条件⑤を通らないので、消す前に
  `git-wt-stash list` で残りを確認する。
