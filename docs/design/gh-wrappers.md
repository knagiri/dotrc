# gh ラッパー（`bin/gh-*`）の設計

`bin/` の `gh-*` ラッパーがなぜ存在し、なぜその形をしているかを書く。各ラッパーの呼び方と
終了コードの扱いは、使う側の正典（rule / skill）にある。終了コードの意味（契約）は各ラッパーの
ヘッダコメントが持つ。

| ラッパー | 使い方の正典 |
|---|---|
| `gh-pr-comments` / `gh-pr-checks` / `gh-pr-create` / `gh-pr-edit-body` | `dot/claude/rules/gh-commands.md` §1 |
| `gh-await-reviews` / `gh-list-threads` / `gh-resolve-thread` / `gh-reply-thread` | 各ラッパーのヘッダ（agent が手順の中で直接呼ぶのは `gh-list-threads` だけで、ほかは `bin/review-pr-state` と `bin/review-dispose` が呼ぶ） |
| `gh-automerge <PR> [<SHA>]` | `dot/claude/skills/pr-automerge/SKILL.md`「`gh-automerge` の契約」 |
| `gh-automerge --disable <PR>` | `dot/claude/skills/implement-and-review/SKILL.md` 手順 4 |
| `gh-request-approval <PR> <SHA>` / `gh-request-approval --enabled` / `gh-request-approval --preview <SHA>` | `bin/gh-request-approval` のヘッダ（下の「`gh-request-approval`」） |
| `gh-issue-file` / `gh-issue-mark-delegated` / `gh-issue-group` / `gh-issue-read` | `dot/claude/rules/issue-workflow.md` |

allowlist にどう載せるかは `dot/claude/rules/claude-settings.md`「gh コマンドの allow 方針」。

## 書き込み用 token の供給

`bin/` の gh ラッパーはすべて `bin/lib/gh-mise.sh` を source し、`MISE_ENV=gh` を付けた 1 回の
`mise exec` で書き込み用の個人 PAT を載せて gh を呼ぶ。PAT を shell の env に置かないのは設計上の
意図で、理由は `bin/lib/gh-mise.sh` のヘッダと `dotrc/docs/design/claude-tmux-worktree.md`
「委譲先の env と token」にある。同じ呼び出しで呼び出し元の `GH_REPO` を gh へ渡さない。gh は
`GH_REPO` を `-R` 相当に使う（`gh api` の `{owner}/{repo}` も含む）ので、別 repo を指す `GH_REPO` を
持った session から呼ぶと、ラッパーが cwd の repo ではなくその repo の PR を読み、merge まで張りうる
ため。別 repo を対象にするラッパーは `-R` で明示する。`gh-issue-file` の設計理由（起票経路を 1 つに絞る理由）は
`docs/design/agent-issue-workflow.md` にある。

## grant を最小化するためにラッパーを置く

自律的な review→merge の流れ（`local-review-loop` → `pr-bot-review` → `pr-automerge`）では、レビュー役が信頼できない
PR コメントを読み、その仕分けをもとに修正・push・PR 上の処置が自律実行される。raw な `gh pr merge *` / `gh api graphql *` / `gh pr edit *` を
allow すると、prompt injection 1 つで任意の mutation・protection バイパス・PR の書き換えに届く。
そこで操作を 1 種類に固定したラッパーだけを allow する。

- **フラグを素通ししない。** 特に `gh-automerge` は `--admin` 等の protection バイパスフラグを
  付けられない。merge method は `--merge`（merge commit）で、logical commits を潰さない
- **例外は `gh-pr-create` だけ**で、全フラグを素通しする。包んでいるのは grant の広さではなく
  env（`MISE_ENV=gh` の token）で、`Bash(gh pr create *)` が既に allow 済みである以上、
  `Bash(gh-pr-create *)` は権限を広げない。base 決定や diff の作法は `my-create-pr` 側に残る
- **thread への reply は `gh-reply-thread` に限る。** thread への reply は raw な `gh api` でしか
  撃てず（GraphQL mutation でも REST の `pulls/<N>/comments/<id>/replies` でも）、それを allow
  すると任意の endpoint・query・mutation が通る。ラッパーは thread の起点コメントの author を
  read-only query で引き、`__typename` が `Bot` のときだけ `addPullRequestReviewThreadReply` を撃つ
  ので、人間が起こした thread へ reply する経路が構造的に塞がる。見るのは起点コメントだけなので、
  bot 起点の thread に人間が加わった場合は止まらない（利用側の責務）
- **PR 本文の更新は `gh-pr-edit-body` に限る。** 素の `gh pr edit` は title / base / reviewer /
  label まで書き換えられる。ラッパーは `gh pr edit <PR> --body-file <file>` だけを撃つ
- **issue の label 遷移はラッパーが現在の label を検査してから撃つ。** 素の `gh issue edit` は
  任意の label・title・本文を書き換えられ、triage の issue にも撃てて人間ゲートを飛ばしうる。
  `gh-issue-mark-delegated` は `status/*` がちょうど `status/ready` 1 個のときだけ付け替える。
  `gh-issue-group` は対象を `gh issue view -R <repo> --json state,parent,labels` で読み、操作に
  合う label（`observation` / `group`。`close-task` は `kind/task` と `status/delegated` の両方）を
  持つときだけ、操作ごとに固定した `gh issue create` / `edit` / `close` / `reopen` を撃つ（attach は
  既に親を持つ観測を拒否する）。起票者は見ない（issue repo は private で collaborator を招かない
  前提。`docs/design/agent-issue-workflow.md`）
- **issue repo の読み取りは `gh-issue-read` に限る。** issue repo に届くと仮定できるのは
  `MISE_ENV=gh` の個人 PAT だけで、hosts.yml の token は届かないことがある（素の gh が使う）ので（`docs/design/agent-issue-workflow.md`）、読み取りにもその token が要る。
  ただし `MISE_ENV=gh mise exec -- gh *` のような形で allow すると、書き込み権限を持つ token で任意の
  gh を撃てる。ラッパーはサブコマンドを `issue view` / `issue list` に、repo を `-R <issue repo>` に
  固定し、token の射程を issue repo の読み取りに限る。flag は素通しするが、repo を差し替えうるもの
  （`-R` / `--repo`。gh は後に書かれた `-R` を使う）と `--web` は拒否する。repo を呼び出し側に
  書かせないので、`-R` を付け忘れて cwd の public repo の同番号 issue をエラー無しに読む事故は
  `gh-issue-read` を使う限り起きない

ラッパーは **repo 単位**で、特定 PR に固定されない（`gh-automerge <別PR>` も allowlist 上は通る）。
`--auto` は branch protection / required checks を尊重するので、未通過の PR を強制 merge はできない。
fallback の直接 merge も同じで、ゲートを掛けるのは GitHub 側の branch protection であり、ラッパーは
バイパスフラグを一切付けない。

## `gh-automerge` の clean 拒否 fallback

GitHub は `mergeStateStatus` が `CLEAN` の PR に auto-merge を張るのを拒否する（待つものが無いため。
stderr に `clean status`）。CI workflow を持たない repo は PR 作成直後にこの状態へ入るので、
fallback が無いと auto-merge が構造的に届かない。そこでこの拒否 1 種類にだけ
`gh pr merge --merge <PR>` へ落ちる。それ以外の失敗（required check 未達、conflict、repo で
auto-merge が無効、など）は fallback せず終了コードごと返す。auto-merge が無効な repo では
fallback は効かず、merge ステップは完了しない。

## grant 変更を merge 前に人へ回す仕組み

grant 変更を含む PR を auto-merge させない規約の正典は `pr-automerge` skill にある。しかし
その規約を守る場面は `pr-automerge` を呼ばない場面なので、正典の本文が読まれる経路が無い。
読み落としたまま呼ばれても止まるよう、機械的な担保を approve の側に置く。`gh-automerge` は base branch の
rule が approve を必須にし、push で古い approve を外すことを確かめてから auto-merge を張る（下記）。approve を
出す repo 側のワークフローは grant 変更を含む差分を approve しないので、その PR は人の approve を待つ。
`gh-automerge` 自身は PR の中身を判定しない。

中身による grant 検出は `bin/lib/grant-gate.sh` にあり、`gh-request-approval` と dotrc の approve 用
ワークフローが使う。判定条件はそのヘッダ、どの差分を渡すかは各呼び出し側のヘッダが正典である。

判定は取りこぼしを許さず過検出を許す側に倒す。過検出のコストは人間の approve を 1 回挟む
ことだけだが、取りこぼすと広い grant が人目を通らず main へ入る。settings ファイルはファイル
単位で拾う（permissions 以外の hooks・env も実行されるものを変える）。SKILL.md / agent 定義は
frontmatter だけが grant に効くので、base と head の frontmatter を比べ、本文だけの変更は通す。
hunk の位置で判定しないのは、frontmatter の長さが差分からは分からず、frontmatter をまたぐ
hunk を取りこぼしうるため。差分や内容が読めないときは grant 変更とみなして止める（fail
closed）。frontmatter を比べるファイルは、base と head のどちらかで frontmatter を検出できなければ
（1 行目で開かない・閉じない）比較できないので止める。検出できない同士を
空文字列の一致として通すと、frontmatter の書き方を崩すだけで素通りするため。
ファイル名とディレクトリ名（settings ファイル、`SKILL.md`、`agents/`・`commands/`）は大文字小文字を
区別せずに照合する。大文字小文字を区別しない file system（macOS の既定）では `Settings.json` や
`Agents/x.md` も Claude Code が読む同じファイル・ディレクトリになりうるので、区別すると取りこぼす側に倒れる。

symlink（mode 120000）は、パスによらず差分のどこかに現れたら止める。`skills/<new>` や
`agents/<dir>` に skill・agent を含むディレクトリへの link を足すと、ファイル名が一致しないまま
deploy 後の frontmatter（grant）が増える。repo に symlink は無いので、過検出のコストはほぼ無い。
判定したファイル数は呼び出し側が差分とは別に得た件数と照合する。大きな差分の diff media type の挙動
（打ち切り・件数上限・エラー）は公式 docs に記述が無く、200 でファイルが欠ける可能性を排除できないため。

呼び出し側が差分を渡すときの要件は 2 つある。base 側は PR の `baseRefOid` ではなく base branch の現在の
tip で読む。`baseRefOid` は base が進んでも更新されない snapshot なので、head が新しい base を merge した
うえで base 側の frontmatter 変更を戻すと、snapshot 起点の compare ではその file が無変更に見えて漏れる。
差分は `gh pr diff`（SHA を取れない）ではなく SHA 固定の `compare/<tip>...<head>`（three-dot）で取る。
three-dot は merge base 起点なので merge が持ち込む範囲と同じになり、判定した diff と固定する head が
同じ commit にそろう。

`bin/lib/grant-gate.sh` が見るのは settings ファイルと frontmatter と symlink だけである。`bin/` の
allowlist 済み wrapper の本体、スクリプトに書いた `--permission-mode` / `--allowedTools`、hook の実体、
deploy の link map の変更は通る。dotrc では approve 用ワークフローがこのうち dotrc 固有の対象を別に拒否し
（下記）、それ以外は人間側の規約（grant 変更を含む PR では委譲プロンプトで `pr-automerge` を呼ばせない）で
担保する。lib の範囲を広げて機械的に止めることはしない。広げるほど過検出（人間の approve を挟む回数）が
増え、判定の根拠も frontmatter のような構造から外れるため。

実例: dotrc/docs/incidents/convention-in-skill-not-invoked.md

## `gh-automerge` の head 指定と branch rules の確認

`<SHA>` を渡すと、読んだ head がそれと違えば何も撃たず exit 6 で返す。固定する head が呼び出し側の
見た（review が収束した）SHA そのものになる。

読んだ head は `--match-head-commit` で固定する。auto-merge は有効化後に push された commit ごと merge
しうる（write 権限者の push では auto-merge は解除されない）。gh はこの SHA を `expectedHeadOid` として
auto-merge 有効化と直接 merge の両方の mutation に渡す。直接 merge では GitHub が head の一致を merge の
条件として明記しているが、auto-merge 有効化では「期待する head OID」としか書かれておらず、後の push での
挙動は文書化されていない。auto 経路で後から push された head は、push で古い approve が外れる（下の rule
確認が前提にする）ので新しい approve を待つ。auto-merge が有効な PR へ push する側は先に `--disable` で
解除する（下記）。

auto-merge を張る前に、base branch に効いている rules（`rules/branches/<base>`）が review を要求して
いるかを見る。読めない場合と「review 不要」の場合は区別できず、review を要求しない repo で auto-merge を
張ると CI が通った時点で誰も見ないまま merge されるため、読めない・形が想定と違う・1 ページに収まった
と言えない場合も含めて fail closed で exit 7 にする。判定条件（最も厳しい pull_request rule の採用、
承認数と push 時の stale 解除の閾値）と終了コードの契約は `bin/gh-automerge` のヘッダが正典である。

`--disable` 形は、既存 PR へ修正を積む間に前周回の auto-merge が発火するのを止めるためにある
（`implement-and-review` 手順 4）。

実例: dotrc/docs/incidents/automerge-clean-status-unreachable.md
実例: dotrc/docs/incidents/automerge-fired-during-followup-review.md

## `gh-request-approval`

設定を置いた repo で、PR のゲートを確かめてから repo 側の approve 用ワークフローを起動して approve を
依頼するだけのラッパーである。approve を待たず、merge にも auto-merge の有効化にも触れない。ゲートには
保護パスと、`bin/lib/grant-gate.sh` による中身の grant 検出を含む。ゲートを
飛ばす option は持たない。ワークフローを直接 dispatch すればこのラッパーは素通りされるので、関所の実体は
repo 側のワークフローであり、このラッパーは依頼前の事前チェックにあたる。

ゲート・設定（`~/.config/dotrc/bot-approve/<OWNER>/<NAME>/workflow`。人が置き、agent もラッパーも
書かない）・起動の引数・終了コード・前提とする repo 側の設定は `bin/gh-request-approval` のヘッダが
正典である。

dotrc 自身の approve 用ワークフローは `.github/workflows/approve-agent-pr.yml` である。このラッパーと同じ
保護パスと grant 判定を自分で行い、加えて dotrc 固有の対象（allowlist 済みのラッパー本体、hook の実装、
deploy の link map 等）に当たる PR を approve しない。ゲートの一覧は判定スクリプト
`.github/scripts/approve-agent-pr.sh` のヘッダが正典である。dotrc 固有の対象の判定は `bin/lib/approve-dotrc.sh`
にあり、ワークフローと `--preview` が共有する。

`--preview <SHA>` は PR を作る前の助言である。push 済みの `<SHA>` の範囲を上と同じ判定（dotrc では固有の対象も）に
掛け、人の承認が要るパスを列挙する。PR を 1 本にすると該当ファイルが 1 つ混ざるだけで PR 全体が人の merge 待ちに
なるので、agent は該当部分だけを別の PR に分け、残りを bot の approve と auto-merge で流す（分け方は
`dot/claude/skills/implement-and-review/SKILL.md` 手順 4）。dotrc 固有の対象は default branch の tip の commit から
読み、作業ツリーからは読まない（作業ツリーは未 push の変更や古い状態を含みうるため）。関所ではないので、最終的な
判定は従来どおりワークフローが行う。

## fine-grained PAT では check runs を読めない

`gh pr checks` は statusCheckRollup（check runs）を読むが、fine-grained token には check runs を
読む権限がそもそも存在しない（GitHub の fine-grained 権限一覧に Checks の項目が無く、check runs の
REST リファレンスも classic token の `repo` スコープしか挙げていない）。実測でも `gh pr checks` は
GraphQL の "Resource not accessible by personal access token"、`commits/<sha>/check-runs` は 403 に
なる一方、`actions/runs?head_sha=`（Actions: Read）と `commits/<sha>/status`（Commit statuses:
Read）は通る。

- `gh-pr-checks` は後者 2 つの read-only な `gh api` を合成して代替する。高位コマンドが使えない
  ための代替であり、`gh api` を避ける方針（`gh-commands.md` §1）の例外ではない。third-party
  GitHub App が作る check run は拾えず、required かどうかも判定しない（branch protection の参照には
  別権限が要る）。required の充足判定は auto-merge に委ねる
- `gh pr view <N>` / `gh pr view <N> --comments` も内部クエリに statusCheckRollup を含むので、同じ
  token では失敗しうる（`--comments` ではコメント本文が一切返らないことがある。実測は別 repo・別
  token での事例）。`gh pr view` は `--json title,body` のように必要フィールドだけ指定すると rollup を
  引かない。`gh-pr-comments` は rollup を引かない read-only な GraphQL query で、PR の reviews と
  standalone comments の両方を引く（standalone comments だけでは review body を落とす）。
  `gh pr view --json reviews,comments` を使わないのは、author の type（`Bot` / `User` 等）と
  更新時刻を返さないためである。bot と人間は author の type で見分け、login では見分けない
  （GraphQL の bot の login には `[bot]` が付かず、bot の名前の一覧は古くなる）

## `gh-await-reviews` の待ち方

`gh-await-reviews` は、bot の名前も通知の文言も読まずに、「CI の完了」と「HEAD に何かをした参加者の
完了」を待つ。待つ手順・出力の形は `bin/gh-await-reviews` のヘッダが正典で、ここには形の理由を書く。

- review bot は、進行中の信号を出すもの（commit status を pending にする等）と出さないものがあり、
  review を出すまでの時間も幅がある。名前ごとに待ち方を持つと、知らない bot・挙動が変わった bot で
  待ちすぎるか取りこぼす。そこで、出した信号（commit status・コメント・review とその編集）だけで
  参加者を見つけ、信号の種類ごとに完了を判定する。review できないという通知も activity として扱われ、
  通知の後に静かな時間が続けば完了する
- 参加者を探す時間は CI の完了までとし、短くても N 秒（既定 90）は探す。CI の完了を待つ時間は
  どのみち要るので、その間に現れた参加者を拾っても待ちは伸びない。CI の完了後に初めて出る
  reviewer は取りこぼしうる。merge 前の照合で `last_activity_at` が進んでいれば止まる
- CI は Actions の run だけで判断する。push の直後は run が未登録で「未完了 0 件」が真になるので、
  run が 1 件以上現れてから全件の完了を待つ。この repo の PR では、PR の作成から最初の run の登録まで
  2〜8 秒だった（2026-12 時点の 119 件の PR で、`actions/runs?event=pull_request` の最初の run の
  `created_at` と PR の `createdAt` の差）。CI 無しとみなすまでの既定の 90 秒は、これに十分な余裕を持つ
- 1 回の待ちの上限は、参加者がいつまでも完了しない場合に備えたものである。Actions の run は必ず終わるので、
  CI の待ちはこの上限で打ち切らない。上限までに CI が終わらなければ、PR の状態を判定する
  `bin/review-pr-state` が `wait` を返し、同じ HEAD を待ち直させる。待ち直しは、push から CI の上限（既定
  3600 秒）までとする。1 回の待ちを延ばさずに待ち直すのは、Bash ツールの foreground の上限（600 秒）を
  超えると、呼び出した側が foreground で結果を受け取れないためである。規則の詳細は `bin/review-pr-state` のヘッダが正典である
- `--since`（呼び出し側が記録した push 時刻）が無いとき、activity を数え始める時刻は HEAD の commit 時刻
  （と PR の作成時刻の遅いほう）にするが、CI 無しの判定と参加者を探す時間は、その時刻と呼び出された時刻の
  遅いほうから数える。commit 時刻は push 時刻を表さず、commit から 90 秒以上後に push してすぐ呼ぶと、
  run の登録前の最初の poll で CI 無し・参加者無しと判定されて待たずに返るため。代わりに、`--since` の
  無い呼び出しは、呼び出しから少なくとも参加者を探す時間（既定 90 秒）待つ（CI の無い repo、CI が既に
  終わっている repo を含む）
- commit status の作成者（REST、app には `[bot]` が付く）とコメントの author（GraphQL、付かない）は、
  小文字にして `[bot]` を外してから照合する。同じ app が 2 人の参加者に割れると、status による完了の
  判定が効かなくなる
