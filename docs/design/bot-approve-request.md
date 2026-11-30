# approve 用ワークフローに approve を依頼する経路

approve を 1 件必須にしている repo では、agent が作った PR は `pr-review-loop` が収束しても、人が approve
するまで merge されない。そうした repo の一部では、approve を出す GitHub App 用のワークフロー
（`workflow_dispatch`）を repo 側に置き、ワークフロー自身の検査を通った PR にだけ App 名義で approve を
付ける。dotrc は `bin/gh-request-approval` でそのワークフローを起動して approve を依頼するところまでを
行い、merge してよいかは GitHub の auto-merge と ruleset に判断させる。ゲートと終了コードの正典は
ラッパーのヘッダにある。

## 依頼だけを行い、merge の判断は auto-merge に任せる

ラッパーはゲートを確かめてワークフローを dispatch したら終わる（dispatch が受け付けられたことまでで、
run の登録は確かめない）。approve が付くのを待たず、merge にも auto-merge にも触れない。auto-merge は
ほかの PR と同じく `gh-automerge <PR> <HEAD_SHA>` で張る。呼び出し側に要る条件は 2 つある。ラッパーと
`gh-automerge` の両方に、approve を依頼した時点の head の SHA を渡すこと、approve を依頼してよいかの判断
（後述の「ゲートを機械と判断で分ける」）を済ませてから呼ぶことである。App の approve は、人の approve と
同じく auto-merge が待つ条件の 1 つにすぎない。approve が付けば
ほかの条件（required checks 等）とそろった時点で merge され、付かなければ PR は auto-merge を張ったまま
人の approve を待つ。依頼の後は通常の `gh-automerge` の手順を試み、その手順自身のゲートと終了コードに従う。
依頼が失敗しても（ゲートで拒否・起動失敗・App が approve しない）ラッパーは取り繕わない。
head が渡した SHA と違うなら `gh-automerge` も exit 6 で止まり、grant ゲートに拒否されれば
auto-merge は張られない。張れたときは、approve が付かなくても PR は人の approve を待つ。

`gh-automerge` は渡された SHA が自分の読んだ head と一致しなければ merge を撃たずに exit 6 で返し、一致すれば
その SHA を grant ゲートで判定して `--match-head-commit` に渡す。GitHub は auto-merge 有効化か直接 merge の
リクエスト時（gh が `--auto` でも即時に merge できる PR を直接 merge する場合を含む）に head がその SHA であることを
確かめる。有効化の後に発火するときは照合しない。有効化の後に push された head はこの SHA では止まらない。

## 前提条件: dismiss stale reviews が有効な repo

approve 経路は、ruleset で dismiss_stale_reviews_on_push が有効な repo を前提とする。dotrc はこの値を
読まず、コードでは強制しない。

有効なら、push のたびに App と人の approve が外れる。したがって次の 2 つはどちらも成立しない。

1. auto-merge を有効にした後に push された head が、push 前の approve で merge される
2. 前の周回で App が旧 SHA に付けた approve が残り、判断ゲートで依頼しないと決めた周回でも、
   `gh-automerge` を張った時点でその approve を根拠に merge される

無効な repo で設定ファイルを置くと、この 2 つの経路が開く。2 は App の旧 approve を根拠に、人の
approve なしで merge されうる。1 は修正を積む前の `gh-automerge --disable` の規約でしか防げない。
そのため、ある repo の設定ファイル（`workflow` と `paths`）を置く前に、その repo の ruleset で
dismiss_stale_reviews_on_push が有効であることを確かめる。ruleset を変えて無効にしたときは、設定
ファイルを外す。

## repo 側ワークフローとの契約

ワークフローは inputs に `pr`（PR 番号）と `head_sha`（40 桁）を取り、default branch の ref
（`refs/heads/<default>`。裸の名前だと同名の tag に解決されうる）から起動される。起動者の allowlist、
起動者 = PR author、open / base が default branch / fork でない、head が `head_sha` と一致、常に拒否するパス
（下記）を含まない、を検査し、通れば `head_sha` に固定して APPROVE する。dotrc 側のゲートはこれと
重なるが、ワークフロー側の検査は dotrc が手を出せない最後の砦なので、どちらか一方に寄せない。

## ゲートを機械と判断で分ける

ラッパーが確かめるのは機械的に決まるものである。repo の設定があること、PR の author が token の本人で
fork でなく base が default branch であること、人間が起こした未解決 thread と、author を問わない
CHANGES_REQUESTED が無いこと（CHANGES_REQUESTED が merge を止めるかは ruleset とレビュー者の権限で決まる
ので、bot のものも含め保守的に拒否する）、変更パスが許可リストに収まり、常に拒否するパスに触れないこと、head が
渡された SHA であること。常に拒否するパスは `paths` の内容に関わらずコードで固定し、repo 側の approve
ワークフローが拒否する集合とそろえる。root の `.github/`・`.codex/`・`.githooks/`・`.mcp.json`、深さを
問わない `.claude/`・`.agents/`（パスの 1 階層として一致するときだけ。`foo.claude/` は当たらない）、
root と `docs/` の CODEOWNERS、`:` で始まるパスである。`.agents/` を含めるのは、`.claude/skills` が
`.agents/skills` への symlink になっている repo があり、SKILL.md の `allowed-tools` が grant になるため。
rename では元のパスも検査する。
差分が担当領域に収まっているか、振る舞いの変更にテストがあるか、設計・契約を決める変更でないかは判断を
要するので、ラッパーは確かめず、呼び出し側が判断してから呼ぶ。満たさなければ依頼をしないだけで、
auto-merge は通常どおり張られ、PR は人の approve を待つ。dotrc の skill では、`pr-review-loop` の判定役が
収束時にこの判断を `approve_gate=ok|ng:<理由>` として出し（判定役の dispatch 前と収束の直前に同じ HEAD を観測したときだけ写す）、`pr-automerge` が
それが `ok` であることを確かめてからラッパーを呼び、続けて `gh-automerge <PR> <HEAD_SHA>` で auto-merge を張る。

## 信頼の根拠

ラッパーが読むものと gh に渡すものを、呼び出し側が差し替えられないようにする。

- **設定は getent 由来の HOME 配下に置く。** `<HOME>/.config/dotrc/bot-approve/<OWNER>/<NAME>/` の
  `workflow`（ワークフローのファイル名）と `paths`（変更してよいパス、`.gitignore` 書式）。両方そろった repo
  だけを許可とみなす。専用の有効化フラグは設けず、設定の有無で兼ねる。`paths` の初期値は空で、空なら
  何も通さない。安全と確かめたパスを人が足していく。checkout の中に置くと PR の内容で差し替えられるので
  外に置き、`HOME` / `XDG_CONFIG_HOME` を見ずに `getent passwd` から引く。
- **env を空にして自分を re-exec する。** 冒頭で `env -i` により `HOME`（getent 由来）・固定の `PATH`
  （`$HOME/.local/bin`＝mise の置き場、`/usr/local/bin`、`/usr/bin`、`/bin`）・re-exec 済みの印だけを渡して
  自分を起動し直す。re-exec 後にスクリプトと gh が読む環境はこれで固定され、`XDG_CONFIG_HOME`、`PATH` の
  前置、`GH_*`、`GIT_*`、`MISE_*` などは効かない。command は固定 PATH の先頭から名前で解決されるので、
  `$HOME/.local/bin` に同名のファイルがあれば system のものより優先される（固定 PATH 上のファイルは信頼して
  いる）。gh は `mise exec` が解決する。mise が PATH に無いと `gh_mise` は素の gh を呼んで hosts.yml の
  token を使うため、main checkout に `mise.gh.local.toml` があるのに mise が無ければ token を黙って落とさず
  exit 1 で止める。
  保証できないのは最初のプロセスである。bash の起動と ld.so の `LD_*` の処理、re-exec 前の getent・id・
  readlink は呼び出し元の環境で動く。スクリプトからは防げず、その環境を汚さないことは起動する側
  （permission）に委ねる。shebang は `#!/bin/bash -p` で、caller の PATH から bash を引かず、privileged
  mode が export された関数（`BASH_FUNC_*`）の取り込みと `BASH_ENV` / `ENV` / `SHELLOPTS` などの読み込みを
  止める。印があるのに他の export 変数が残っているか、HOME と PATH が clean な値と違えば止まる。印を偽れば
  掃除は飛ばせるが、その場合も読まれる変数は残らない。
- **token は main working tree 基準で解決する。** gh はすべて `gh_mise_main_root` を基準にした `gh_mise` で
  呼ぶ。mise は main checkout・その祖先 directory・global の config を読み、linked worktree 自身の
  tracked な `mise.toml`（任意の branch が書き換えられる）からの `GH_TOKEN` 等の注入を受けない。token は main checkout の
  `mise.gh.local.toml` があればその個人 PAT、無ければ hosts.yml になる。最初に解決した repo は host を含めて以降の
  全呼び出しに固定する（`pr view` と `workflow run` は `-R github.com/<nwo>`、`gh api` は `--hostname github.com`、
  REST は endpoint のパス、GraphQL は owner/name の変数）。対象は github.com の repo だけで、ほかの host は設定の
  照合より前に拒否する。`gh-automerge` も同じ基準で gh を呼ぶ。
- パスの照合は git 自身（空の一時 repo の `info/exclude` と `git check-ignore --no-index`）に任せる。自前の
  glob は gitignore と細部が食い違ったときに黙って許可を広げうるため。変更ファイル一覧は head が渡された
  SHA と一致すると確かめる前提で、`compare/<base>...<SHA>` から SHA に固定して読む。

## 限界

- `paths` は gitignore の意味論で照合されるので、除外した親 directory の下は否定パターンで戻せない
  （`src/` と `!src/x` の組では `src/x` も通る）。否定を効かせたいときは `src/*` と書く。
- 人が起こした thread を agent が resolve すると、人間 thread の検査は通ってしまう（agent は利用者本人の
  token を使うので `resolvedBy` では区別できない）。resolve しないことは規約（`dot/claude/skills/pr-review-loop/SKILL.md` の不変条件）で
  守っている。
- 判断ゲートは呼び出し側の判断（dotrc の skill では判定役の自己申告の `approve_gate`）で、ラッパーは
  検証しない。ラッパーは allowlist 済みなので、判断を経ずに直接呼ばれれば機械的なゲートだけが残る。
- 設定ファイルは規約で守っているだけである。checkout の外への書き込みは承認（auto mode では classifier の
  判定）を経るが、settings.json で deny してはおらず、Bash 経由の書き込みは塞げない。
- App の approve が required approval として数えられるかは、repo の ruleset の review 設定で決まる。
  数えられない設定なら、依頼が通っても PR は人の approve を待つ。ruleset の review 設定を変えたら、App の
  approve が数えられるかを確かめ直す。
- ゲートを確かめるのは依頼の時点だけである。依頼の後に人が thread を起こしても、auto-merge はそれを
  待たない（ruleset が会話の解決を要求していれば別）。
