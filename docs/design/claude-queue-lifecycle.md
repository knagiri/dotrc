# claude-queue: session のライフサイクル再設計

## 目的

claude-queue の queue DB は、session の「プロセスが生きているか」と「作業が終わったか」を
`sessions.terminated_at` の 1 本で表している。ホスト再起動・`/clear`・background の自然消滅は
プロセスが消えただけで作業は終わっていないが、いずれも `terminated_at` が立ち、一覧から外れる。
pin（`waiting_event_id`）は最新 event に紐づくので終了 event で外れ、resumable 一覧は親子関係も
pin も運ばない。閉じてから 7 日で GC が session の記録ごと消すので、再起動で閉じた WIP はそのまま失われる。

同時に、interactive の WIP が数十本並んで管理しきれず、外部待ち（他メンバーの review・作業）の
文脈と、それが解けたときの再開が人手に依存している。常駐する claude プロセスは 1 本あたり
300〜450MB を使い、数十本で十数 GB になる。

この設計は session の状態を 2 軸に分け、作業の終わりを利用者の明示的な操作に限る（再開する手段の無い `gone` の整理だけは例外。[transcript の無い `gone`](#transcript-の無い-gone)）。そのうえで
メモ・pin・休眠・PR 監視による自動再開を載せる。

## 目標

- 再起動後も、open な session・pin・メモ・親子関係が一覧にそのまま残り、選べば resume できる
- 作業の完了は利用者（または委譲元）が明示的に決める。自動判定しない（再開する手段の無い `gone` の整理だけは例外。[transcript の無い `gone`](#transcript-の無い-gone)）
- どの session にも短いメモを残せ、picker で曖昧検索できる
- pin は進められない待ちの印で、コメントを持ち、明示的に付け外しする
- PR の監視は pin と独立し、PR の状態変化を検知して監視している session を自動で起こす
- しばらく動いていない session はプロセスを止めてメモリを返す。作業は open のまま

## 非目標・アンチゴール

- 優先度の項目は持たない。並べ替えの判断は利用者がメモを見て行う
- PR 以外の外部待ち（人の作業待ち等）の自動検知はしない。コメントだけ付け、再開は手動
- webhook は使わない。手元のマシンに公開の受け口を置かない
- 推測で作業を完了扱いにしてはならない。idle が長い・動いている session の一覧（`claude agents`）に居ない・`SessionEnd` が来た、は
  どれも作業完了の根拠にならない。これを破ると、生きた WIP が一覧から黙って消える現状に戻る
- 返信待ちの session（委譲元へ `SendMessage` で質問中の委譲先、`awaiting_approval` 中の session）を
  休眠させてはならない。止めると返信や承認の受け手が居なくなる

## 状態モデル

session は kind（`interactive` / `background`）を持ち、状態は独立した 2 軸で表す。

| 軸 | 値 | 誰が決めるか |
|---|---|---|
| 作業 | `open` → `done`（reopen でだけ戻る） | 利用者・委譲元の明示的な操作と、再開する手段の無い `gone` の整理（下記） |
| プロセス | `running` ↔ `gone` | 観測（hook・`claude agents` の一覧）と休眠 |

既存の hook 由来の state（`working` / `awaiting_approval` / `idle_done`）は `running` の中の細分として
そのまま残る。メモ・pin・親子関係は `open` の間、プロセス軸がどう動いても消えない。

同じ session id を複数のプロセスが握る場合のプロセス軸の持ち方は
[claude-queue-instances.md](claude-queue-instances.md)。

### `done` への遷移

| kind | トリガー |
|---|---|
| interactive | `SessionEnd` の `reason: prompt_input_exit`（Ctrl-C / `/exit`） |
| interactive | picker からの完了操作 |
| interactive | `/clear`（古い session id が `done` になる。利用者は別作業を新しい session で始める運用なので、`/clear` は完了とみなす） |
| background | `claude-stop-bg` で閉じたとき。`claude stop` 由来の `SessionEnd` は `reason: other` で再起動時の SIGTERM と区別できないので、`claude-stop-bg` が queue DB へ完了を書き、`claude agents` の一覧に居れば続けて stop する（休眠で既に `gone` の子にも効くよう、一覧に居ないことを拒否理由にしない）。interactive（kind 不明を含む）は一覧に居ても居なくても拒否し、done を書かない |
| 非対話（`claude -p` 等） | プロセス終了時に常に `done`。一回きりの実行で、再開する WIP ではない |
| 両方 | 親が `done` になったとき（cascade。下記） |
| 両方 | `gone` で transcript が見つからないとき（reconcile。下記） |

### `done` からの取り消し（reopen）

`done` → `open` は明示的な reopen（`claude-queue reopen`、picker の done 一覧の `ctrl-x`）でだけ起きる。
picker の `ctrl-x` の誤操作を戻すための経路で、hook event は `done_at` に触れないので resume しても
`done` は外れない。

- 委譲先には波及しない。cascade で一緒に `done` になった子は `done` のまま残る。どの子を戻すかは
  利用者が個別に決める
- 戻せるのは GC 前（`done` から 7 日以内）の session だけ。GC 済みの記録は復元しない
- もう一度 `done` にすると、GC の起点はその時刻になる

### transcript の無い `gone`

reconcile は、`gone` かつ `open` の session のうち transcript が見つからないと確定したもの（記録された
path にも `<config dir>/projects/*/<id>.jsonl` にも無い）を `done` にする。プロセスも会話も残っていないので
switch も resume もできず、`open` のままでは GC にも乗らずに queue DB へ残り続けるため。`done` にすれば done 一覧・
GC の経路に乗る。transcript を書く前に終わった session（hook は `SessionEnd` だけでも行を作る）や、
Claude Code の transcript 自動削除（`cleanupPeriodDays`）より古い session がこれに当たる。

- 状態は新設しない。done にした後は他の `done` と同じに扱う。ただし transcript が見つからないまま reopen
  しても、reopen は `done_at` だけを消すので、次の reconcile で再び `done` になる
- `<config dir>/projects` が無い（dir でない）ときは段全体を見送る。記録 path がその下を指すのに dir
  自体が無いのは、個々の session の不在ではなく環境の異常（移動・未マウント・復元途中）で、`done` は
  永続する判定のため、全 `gone` を一括で `done` にしかねない
- 判定するのは、記録された transcript の path がこの config dir（`<config dir>/projects`）の下を指す行だけ。
  queue DB は config dir ごとに分かれず 1 つで、探索はこの config dir しか見ないので、config dir の外を指す行や
  path の無い行は別の config dir に transcript があるかもしれず、触らない
- `claude agents` の一覧を読む前に走り、sweep の開始時点で既に `gone` だった行だけを判定する。同じ sweep で
  一覧に居ないとして閉じた session は、次の sweep で判定する。close は次の hook で `running` に戻せるが
  `done` は戻せないので、一覧に基づく close を同じ sweep で `done` に昇格させない
- 複数の project dir に同じ transcript がある、または探索が「無い」以外の理由で失敗した行は触らない。
  transcript が在りうるため
- `running` の行は transcript が無くても触らない。プロセスに到達できるため
- その session だけを `done` にし、委譲先へ cascade しない。親の作業が終わったことを示す操作ではないので、
  `open` の子は `open` のまま残り、picker では親が `done` の子として孤児の印が付く
- メモ等の利用者が書く列は触らない

### `gone` への遷移（作業は `open` のまま）

- `SessionEnd` の `reason` が `prompt_input_exit` 以外（ホスト停止の SIGTERM 等）
- `claude agents` の一覧に居ない（reconcile。background の約 60 分後の自然消滅を含む）。一覧は
  reconcile を走らせた環境の config dir（`$CLAUDE_CONFIG_DIR`、無ければ `~/.claude`）の session しか
  載せない一方、queue DB は config dir を問わず 1 つなので、判定するのは transcript が `<config dir>/projects`
  配下にある行だけにする。別の config dir の行と transcript の path が無い行は、一覧に居なくても閉じない。
  別の config dir の行を閉じるのは、その config dir の環境から走った reconcile である。path の無い行は
  reconcile では閉じず、`SessionEnd`・`ForcedEnd`・休眠でだけ閉じる（hook の upsert は COALESCE で
  path を保持するので、path の無い行は、`transcript_path` を記録する前の版の hook で作られ、その後一度も
  path 付きの hook を受けていない行に限られる）。休眠が対象にするのは一覧に idle として載る生きた
  session だけなので、path の無い行のプロセスが `SessionEnd` を出さずに死ぬと（SIGKILL 等）、同じ pane で
  `ForcedEnd` が起きない限り `running` のまま残る
- 休眠
- 既存の `ForcedEnd` 経路（同 pane の新 session、picker の switch 失敗）のうち、`/clear` 以外

`gone` → `running` は resume（利用者の選択、または PR 監視による自動再開）で起き、同じ session id で
hook が再び届いた時点で記録される。

### `gone` から戻す（reconcile）

`ForcedEnd` は 2 経路で書かれる。reconcile の close（`db.TerminateSession`）と、hook の `forcedEndSiblings`（同じ pane で
新しい session が始まったとき。`/clear` なら done も付く）である。close は 1 回の一覧のスナップショットに拠るので、一覧が
実態と食い違う（一時的な欠落など）と、生きている session を `gone` にしうる。そのまま放っておくと、`gone` を戻すのは session 自身の hook event
だけなので、idle のまま誰も触らない session は `gone` のまま残り、PR 監視の配送も止まる。

そこで reconcile は close と同じ一覧のスナップショットで逆向きも突き合わせ、次をすべて満たす行を戻す（どちらの経路が書いた
`ForcedEnd` かは区別しない）。

- `terminated_at` が入っていて、最新の event が `ForcedEnd`。`SessionEnd` で正規に終わった行は戻さない。終わった直後の
  session が一覧にまだ残っている瞬間を、生きていると取り違えないため
- `done_at` が NULL（`open`）。`ForcedEnd` の書き手は schema で区別できず、`/clear` の sibling は `done` も付ける。`done` の行を
  戻すと「`done` なのに running」になり、reconcile の stop（`DoneButRunning`）がまだ居るプロセスを `claude stop` しうる。
  `done` の行は queue の一覧（picker）にも出ないので、戻して得るものも無い
- transcript が reconcile を走らせた環境の config dir 配下にある（close と同じ判定。別の config dir の行・path の無い行は触らない）
- 一覧に session id が載っている

`/clear` でない sibling（`open` のままの旧行）が一覧に載り続けていれば戻す。一覧がその id のプロセスがあると言っている以上、
`gone` のほうが誤りだからである。

戻すときは、最後の `ForcedEnd` 以外の event より後ろにある `ForcedEnd` を消し、`terminated_at` を NULL に戻す（1 行ごとに
1 transaction）。`ForcedEnd` を残して合成 event を足さないのは、queue view の `activity_at` と休眠の idle 経過時間が戻した
時刻にリセットされるため。`done_at` は読むだけで書かない。戻しの失敗は他の段と他の行を止めず、出力に出る。戻した session の短い id は reconcile の出力（CLI・
picker の stderr、watch の journal）に出る。

### 親子関係と cascade

- 親が `done` になったら、その子をすべて `done` にし、`running` の子はプロセスも止める
- 親が `gone` になっただけでは子に何もしない。親を resume すれば関係ごと戻る
- 取り残し（親が `done` なのに `open` の子）は、cascade の失敗の後始末として自動で `done` にする。
  判定に推測が入らないので無人で回してよい
- `session_links` は親子のどちらかが `open` の間は GC しない

## 休眠

`running` で一定時間動きのない session のプロセスを止め、`gone` にする。

- 対象: 最新 state が `idle_done` で、そこから閾値以上経っている session。interactive・background の両方
- 除外: `working` / `awaiting_approval`、最後の assistant ターンに `SendMessage` がある session
  （返信待ち）。ただし親が `done`、または queue DB に居ない孤児は返信が来ないので除外しない。完了報告も
  `SendMessage` なので、閉じ忘れた委譲先は親が `done` になるまで休眠しない
- 除外: `running` かつ `open` な子を持つ session。子の報告の受け手が居なくなるため
- interactive は claude プロセスを終了し、その tmux pane も閉じる（window の最後の pane なら window
  ごと）。再開時は picker / 自動再開が新しい window を開くので、shell に戻った pane は不要になる
- background は `claude stop` で止める。この経路では作業を `done` にしない（`claude-stop-bg` の
  完了記録とは別の入口にする）

`bin/claude-reap-bg` は廃止した。取り残された記録の掃除は `open / gone` が正規の状態になることで不要になり、
居座るプロセスの停止は休眠が担う。reap のゲート（idle、`idle_done` からの経過、`SendMessage`、
孤児の例外）は休眠の除外条件に引き継ぐ。

## メモと pin

**メモ**: どの session にも 1 本の短い自由文を付けられる。picker の一覧に表示し、fzf の曖昧検索の
対象に含める。picker 上で編集でき、CLI からも設定できる（agent が自分の session に付けられるように）。

**pin**: 「何かを待っていて session を進められない」という印。コメント（自由文）を持ち、明示的に付け外し
する。hook event でも PR の状態変化でも外れない。待ちの間も、催促などで利用者や agent が session に触れる
ことがあるため。pin は表示上の印であり、一覧の並び順は変えない。

pin は picker から利用者が付けるほか、CLI で agent が自分の session に付けられる。

## PR 監視と自動再開

窓口は委譲元（interactive）に集約する。委譲先は実装 → agent / bot の review → 修正を終えて委譲元へ
完了を報告し、報告を受けた委譲元は委譲先を閉じて（done）、その PR を自分の session で監視する。人の
review・修正指示の受け口も委譲元なので、起こす相手は常に監視を付けた session になる。

監視は pin とは独立している。PR 待ちの間も session は別の作業を続けてよいので、監視は pin を立てず、pin の
着脱も監視に影響しない。session と PR の組ごとに持ち、1 つの session が複数の PR を監視できる。picker の一覧には、
監視中の PR を pin のコメントとは別の icon で並べる。監視の有無で並び順は変えない。

review で修正が要るとき、委譲元は閉じた委譲先を再開せず、同じ worktree・同じ branch に新しい委譲先を
起こして「既存 PR の指摘への対応」だけを渡す。前の session を使い続けると、文脈が膨らんで元の目的から
乖離するため。

`systemd-user` の timer が数分おきに監視コマンドを 1 回起動し（常駐はしない）、open な session の
監視について GitHub の PR を確認する。監視は既読位置（cursor）を持ち、それより新しい活動があれば
その session を起こして指示を渡す。cursor を進めるのは、起こした session がその指示を受け取ったと
queue DB で確かめてからである（後述）。bot の review も人の review も同じく起こす対象で、
監視は merge / close まで残る。PR が閉じるまで「活動 → 委譲元が対応 → 休眠 → 次の活動」のループを
回すためである。bot の review はコメントが連続して付くので、最後の活動から 1 tick 経ってから
まとめて 1 回配送する。

| PR の変化 | 委譲元への指示 |
|---|---|
| review / comment（author を問わない。bot を含む） | 内容を `gh-pr-comments` で読み、修正の要否を判断する |
| merge | 既に把握・対応済みなら反応せず直前の作業を続け、未対応なら次の作業を整理する（監視を外す） |
| merge なしの close | 既に把握・対応済みなら反応せず直前の作業を続け、未対応なら状況を確認する（監視を外す） |

指示文はどれも自動通知と分かる文面にする。merge / close で session を起こす動作は、その session が既に把握して
いるかを問わない。外から確実に判定できないうえ、起こされて picker の上に出ること自体が、多数の session の
merge 状況を追う手がかりになるため。既に把握している session の会話を阻害しないよう、判断は文面で session に委ねる。

author で絞らないのは、委譲先が利用者の token で PR を作るので PR author が利用者自身になり、絞ると
利用者自身の review コメントで起きなくなるためである。agent は PR にコメントを投稿しない運用なので、
起こした session が自分の書き込みで再び起きることもない。

指示文に入れるのは PR 番号と、review（state ごと）/ comment の件数を bot か人か別にしたものだけで、本文と author 名は
入れない。public な PR には誰でも書き込めるので、本文を指示文に入れると第三者の文が利用者本人の入力と同じ重みで
委譲元に渡り、人の居ない auto mode の session で実行されうる。本文は委譲元が `gh-pr-comments` で tool の出力として読み、
指示文はそれを信頼できない外部入力として扱うよう明記する。

起こし方は session のプロセス状態で分かれる。queue DB の `gone` はプロセスが無い証拠にならず（生きている session が `gone` と
記録されることがある）、生きている session を resume すると claude は乗っ取らずに別 id の session へ fork し、配信は
元の session に届かない。そのため queue DB か `claude agents` の一覧のどちらかが running と言えば下表の `running` として扱い、
一覧を読めなければ配送せず次の tick に回す。`gone` の 2 行は queue DB が `gone` かつ一覧に載っていない session に当たり、
interactive / background の別は queue DB の kind で決まる（載っている session は一覧の kind）。running として扱う session が一覧に
ちょうど 1 件載っていない（queue DB `running` で一覧に無い、または一覧に複数回載る）ときは配送せず次の tick に回す。queue DB が `gone` を書く経路は最新 event を
`ended` にするので、`gone` かつ一覧に載っている session は通常 `idle_done` でなく、次に `idle_done` へ戻るまで配送しない
（resume しないので fork も起きない）。queue DB の `gone` を戻すのは session 自身の hook event（`SessionEnd` 以外。hook の upsert が
`terminated_at` を消す）と、reconcile の戻し（上記「`gone` から戻す」）である。`ForcedEnd` で `gone` になった行のうち、transcript が reconcile の config dir 配下にあり、
一覧に載り、`open` で、`ForcedEnd` 以外の event を持つ行は次の reconcile が戻す。その行は、同じ tick（watch.Pass は reconcile の後に PR 監視を
走らせる）を含むその後で running の経路で配送される。`SessionEnd` で `gone` になった行は
reconcile も戻さないので、session 自身の hook event まで配送されない。この skip は失敗に数えないので
`MaxFailures` にも届かず、pr-watch の `skipped` ログ以外には表に出ない（理由文は queue DB が `gone` で一覧に載っていることを前置する）。

| 状態 | 配送 |
|---|---|
| `gone`（interactive） | 新しい tmux window で `claude --resume <id> "<指示文>"`。同じ session id で REPL が開き、指示文が最初の入力として処理される |
| `gone`（background） | `claude --bg --resume <id> "<指示文>"`。同じ id・同じ会話のまま background で再開する |
| `running` で `idle_done` | 休眠と同じ手順で止め、`gone` と同じく resume する。window が表示中なら止めず次の tick に回す |
| `running` で `working` / `awaiting_approval` | 割り込まず次の tick に回す |
| （状態を問わず）`running` かつ `open` な子を持つ | 止めると委譲先の報告の受け手が居なくなるため、次の tick に回す |

`running` な session へ外からメッセージを渡す CLI は claude に無い。interactive の pane へ `tmux send-keys`
で打ち込む手は使わない。入力欄が空かを確実に判定できないためで、pane には利用者が打っていない次の入力
候補が表示されることがあり、`tmux capture-pane` からは打ちかけの文字列と区別できない。window の置き場所と
名前は picker の resume と同じ規約に従う。timer には popup を開いたクライアントが無いので、window は session の cwd が
属する repo の正準名の tmux session（`<main-repo-basename>_<name>` と同じ規約で決まる名前）に開き、
無ければ最後に attach された既存の session に開く。session は新しく作らない。監視コマンドから
`tmux new-session` を打つと、tmux の `update-environment` が service の env に無い変数（`SSH_AUTH_SOCK` 等）を
削除として新しい session の env に写し、その session の window から SSH agent が見えなくなるため。tmux server は
最後の session が消えると終了する（`exit-empty`、既定で on）ので、既定の設定なら server が居れば session は
必ず 1 つ以上ある。起きた session は通常の hook で state を更新するので、人の判断が要る場面は
`awaiting_approval` / `idle_done` として一覧に上がる。自動再開専用の通知は作らない。

起動コマンドが成功しても、window の中の `claude --resume` が失敗していれば指示は届いていない。そこで配送時は
cursor を進めず、配送した時刻と、成功したら cursor をどこまで進めるかを監視に記録する。次の pass で、その session の
配送時刻以降の `UserPromptSubmit` が queue DB にあれば成功とみなして cursor を進め（merge / close なら監視を外し）、
記録を消す。2 tick 経っても無ければ失敗とみなして記録だけを消し、cursor は進んでいないので次の pass で再配送する。
resume が恒常的に失敗すると約 9 分ごとに window が増え続けるので、失敗が 3 回続いたら配送を止め、監視のコメントの
先頭に印を付けて picker で目に入るようにする。止めた配送より新しい活動か merge / close が来るか、監視が付け直されたら再開する。ただし merge / close の配送そのもので止まった監視は、PR が closed のままなら reopen か付け直しまで止まったままである。付け直しは `claude-queue follow` で、pin の着脱は停止に影響しない。再開や配送成功のあとも、note を書き換えない限り、コメント先頭の印は残る。
照合は時刻だけで本文は見ないので、人が手で resume して打った prompt でも成功とみなして cursor が進む。これは既知の限界とする。

1 つの session への配送は直列にする。同時に 2 回は resume できないうえ、確認は配送時刻以降の `UserPromptSubmit` で
行うので、配送が重なると 1 つの prompt で両方が確認済みになるため。同じ pass で既に resume した session と、確認待ちの
配送を持つ session への新たな配送は次の pass に回す。

GitHub への問い合わせは既存の `gh-*` wrapper と同じ token 経路を使う（`bin/lib/gh-mise.sh`）。

systemd user unit は shell の環境を引き継がないので、PATH は `claude-digest.service` と同じく明示する。
unit は `CLAUDE_CONFIG_DIR` を持たないので、`claude` と `claude agents` は `~/.claude` を使う。
配送は既に動いている tmux server（interactive）か claude daemon（background）へだけ行い、
居なければ次の tick に回す。監視コマンドが起動すると、それらは service の env（SSH agent が無く、PATH は unit が
固定した値）を持ち、引き継がせる。daemon はそれを on-demand で起動した呼び出し元の env を、生きている間に起動する
background session すべてに渡すので、以後の委譲先がその env で走る。tmux server も global env を window に渡す。
そのため、ホスト再起動後で tmux server が無い間は、誰かが tmux を開くまで interactive の委譲元は起こされない。
background の委譲元も、daemon は最後の client が切れて数秒で終わるので、他の background session が動いていない間は
起こされない。この制約で、監視コマンドが service の cgroup に長命のプロセスを起こすこと（`Type=oneshot` の service が
終わると既定の `KillMode=control-group` で殺される）も無くなる。

## 一覧と GC

- picker の既定一覧は `open` な session。`gone` は 💤 で区別し、選べば resume する。transcript が
  解決しても見つからない `gone` は reconcile が `done` にする。reconcile が判定しない行（config dir の外を指す行・path の無い行）と、reconcile が走らなかった・失敗した回の同じ行は、`done` にならず `open` のまま一覧から隠れる（委譲先の祖先としては出る。GC にも乗らない）。`done` は出さず、
  `ctrl-r` で切り替える done 一覧（GC 前の `done` を done にした時刻の新しい順）にだけ出る
- 並び順は state で段を分けず、最後のアクティビティ（`ended` 以外の最新 event の時刻）の新しい順。
  休眠・再起動の `SessionEnd` はこの時刻を動かさないので、休眠した session は止まる前の位置に留まる
- 現在の `--show-resumable` の役割（終了済みから resume 候補を拾い直す）は、`open / gone` が既定一覧に
  載ることで吸収される
- GC は `done` になってから 7 日経った session だけを削除する。`gone` は期間に関わらず消さない
  （transcript の無い `gone` は上記のとおり `done` になってから GC に乗る。reconcile が判定しない行は
  `done` にならないので GC にも乗らない）

## 移行

既存 DB の閉じた session は次のように振り分ける。

- 直近 7 日以内に閉じ、終了理由が `prompt_input_exit` / `clear` 以外のもの → `open / gone`
- 同 pane の新 session による `ForcedEnd` は、その新 session の `SessionStart` が `source: clear` なら
  `/clear` とみなして `done`、それ以外は上の規則に従う
- それ以外 → `done`
- `waiting_event_id` を持つ session → pin（コメントは空）に変換する

PR 監視を pin の属性として持つ旧形式の session（`pin_pr` を持つもの。running・done を含み、閉じた session
に限らない）は、監視の状態と pin のコメントを `pr_watches` へ移し、pin を外す。この移行は `user_version`
に依らず毎 Open で走り、残りがあれば拾う。手で付けた pin と `pin --pr` で監視と一緒に付いた pin は区別
できないので一律に外す。

## 実装者に任せること

- queue DB のスキーマ（作業軸・kind・メモ・pin の持ち方）と、既存の `terminated_at` / `ForcedEnd` の扱い
- 休眠の閾値（既定値は 2 時間を想定。設定で変えられること）と、監視 timer の間隔
- agent が CLI で自分の session id を解決する方法
- picker のキー割り当て（メモ編集・pin・完了）
- 休眠・自動再開・cascade の各処理を、監視コマンドと picker 起動時のどちらで回すか

既存の stale 判定（🧟）は廃止した。長時間 idle は休眠が、死んだプロセスは reconcile が扱い、経過時間だけの閾値は最も見落としたくない `awaiting_approval` を隠すため。生きているのに `working` のまま止まった session は休眠（`idle_done` のみ対象）にも reconcile（プロセスが生きている）にも当たらず ⚙️ のまま残る。picker（`q` / `Q`）には ⚙️ で並ぶが動いている session と見分けがつかず、この穴は意図した割り切りとする。
