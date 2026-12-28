# agent-queue

複数の AI コーディングエージェント（Claude Code / Antigravity CLI `agy`）セッション (tmux pane 毎) を横断して現在状態をキュー化し、
tmux popup + fzf picker で該当 pane にジャンプするための Go CLI（旧称 `claude-queue`）。

**Status:** v0.1 MVP + マルチエージェント対応（`claude` / `agy`）。subagent 追跡 / dismiss / preview は v0.3 予定。

この doc の「生存一覧」（`claude` は `claude agents --json`、`agy` は `/proc` + `presence/<id>.lock` 走査）は、
コードの package 名・識別子（bin/ の shell スクリプトの変数名を含む）では roster と呼ぶ。
「queue DB」（新規既定は `$XDG_STATE_HOME/agent-queue/session-queue.db`、既存 `~/.claude/session-queue.db` があれば無停止で引き継ぎ、`AGENT_QUEUE_DB` / `CLAUDE_QUEUE_DB` で上書きできる）は ledger と呼ぶ。
Go のコメントと bin/ の shell スクリプトの実装内コメントには旧称（roster / ledger / claude-queue）が残っていて、
生存一覧・queue DB という言い方と混在している。
マルチエージェント設計の詳細は [docs/design/multi-agent-architecture.md](../../docs/design/multi-agent-architecture.md) を参照。

## Dependencies

- Go 1.22+（ビルド時）
- SQLite は `modernc.org/sqlite` に同梱、CGO 不要
- ランタイム: `tmux` 3.2+, `fzf` 0.46+（`transform` アクションは 0.45、`$FZF_PROMPT` は 0.46 で入った。古いと done 一覧の切り替えがエラーなしに誤動作する）

## Multiplexer 抽象

`internal/multiplexer` パッケージで terminal multiplexer 差を吸収する
`Multiplexer` interface を定義。v0.1 では tmux 実装のみ（`TMUX` 環境変数
検知で自動選択）。Zellij 等を追加する場合は `zellij.go` を足して `Detect()`
に分岐追加するだけで hook / picker 側のコードは変更不要。

ただし **Zellij 移行には別途**：(1) status bar 表示は WASM plugin 必須、
(2) popup / keybind は `config.kdl` で書き換え、という multiplexer 外の
作業が発生する。

## Install

```
cd src/agent-queue
make install
```

バイナリは `<repo-root>/bin/agent-queue` に作られ、同時に互換 symlink `<repo-root>/bin/claude-queue -> agent-queue` が生成される（`bin/deploy.sh` からも実行される）。`bin/` はリポジトリの
`rc/bashrc` 経由で既に PATH に入っているため、インストール後は即利用可。
`bin/agent-queue` と `bin/claude-queue` は `.gitignore` 対象、`make install` で都度ビルドする。

## Subcommands

| コマンド | 用途 |
|---|---|
| `agent-queue hook [--agent claude\|agy] <event>` | stdin JSON を受け取り SQLite に状態書き込み（各エージェントの hook 経由で呼ばれる。`--agent` の既定は `claude`）。`AGENT_QUEUE_IGNORE=1` なら何もせず exit 0（`agy` は `{}` を stdout に返してから終了）。`agy` は `dot/gemini-config/hooks.json` で `SessionStart` / `PreInvocation` / `PostToolUse` / `Stop` のみを登録し（`PreToolUse` は `{}` で deny になるため未登録）、`conversationId != rootConversationId` の subagent イベントは除外する。`SessionStart` 時に `AGENT_DELEGATOR_SESSION_ID` が設定されていれば親子 link を自動登録する |
| `agent-queue status` | tmux status-right 用のカウンタ文字列を stdout に出力 |
| `agent-queue picker` | fzf を popup で起動し、選択 session へ到達する（到達手段の決定は後述）。`--show-working` で一覧を広げる。キー操作は「pin とメモ」と「session の状態」の節を参照。`--show-resumable` / `--show-stale` は受け付けるが何もしない（gone は既定で並び、stale は廃止した） |
| `agent-queue reconcile` | provider（`claude` / `agy`）ごとに独立して生存一覧と照合する。片方の provider の一覧取得が失敗しても、もう片方の reconcile は完走する。生存一覧に載っていない running の session を gone にし、done なのに running な background session を停止し、`ForcedEnd` で gone になったのに一覧に載っている open な session を running に戻す。それより前に、解決しても会話実体（`claude` は transcript、`agy` は `conversations/<id>.db`）が見つからない gone を done にする。`claude` は transcript が実行環境の config dir 配下にある session だけを対象にする（picker 起動時に自動実行される） |
| `agent-queue watch [--idle-minutes N] [--pr-debounce-minutes M] [--dry-run]` | 無人の定期処理を 1 回行う。reconcile、PR 監視（監視中の PR に新しい活動があれば session を起こす。後述）、受信トレイの自動配送（未読のある休眠・非表示の session を起こす。`docs/design/agent-queue-inbox.md`）、委譲先の PR 番号の解決（後述）のあと、`idle_done` から N 分（既定 120）以上動いていない session のプロセスを止める（休眠。作業は open のまま gone になる）。`dot/systemd-user/agent-queue-watch.timer` が 3 分おきに起動する。止めたもの・skip とその理由を 1 行ずつ出し、exit は常に 0（DB を開けないときだけ 1）。`--dry-run` は reconcile も PR 監視も受信トレイの配送も PR 番号の解決も停止もせず、休眠の対象を出すだけ（後述）。ただし DB を開くこと自体の書き込み（`queue` view の作り直し（定義が変わったとき）・未適用の移行・WAL への切り替え）は止めないので、実データで試すときは `dot/claude/rules/dotrc-deploy.md` §6 に従い DB のコピーを指す |
| `agent-queue reset [--force]` | queue DB を削除、対話 y/N |
| `agent-queue link --parent <session-id> --child <short-id> [--repo <owner/repo>] [--branch <name>]` | 委譲の親子関係と、委譲先の repo / branch を記録する（`bin/claude-worktree` の bg 経路が呼ぶ）。picker の木表示、孤児の判定、PR 番号・branch からの検索に使う。設計は `docs/design/claude-queue-session-tree.md` |
| `agent-queue mark <session-id>` | pin をトグルする（picker の Tab が呼ぶ）。外すと pin のコメントも消える。done・未知の session は何もせず exit 0 |
| `agent-queue memo [--session <id>] [--] [<text>]` | session のメモを設定する。`<text>` を省くと現在のメモを出力し、空文字を渡すと消す |
| `agent-queue pin [--session <id>] [--note <text>]` | pin を立てる。`--note` を渡すとコメントを置き換え（空文字で消す）、省くと既存のコメントを残す |
| `agent-queue unpin [--session <id>]` | pin とそのコメントを外す。PR 監視には触らない |
| `agent-queue follow [--session <id>] [--note <text>] --pr <owner/repo#N \| PR URL>` | その PR を監視する（後述の「PR 監視」）。pin は立てない。既読位置は今の時刻から。同じ PR へ再度実行すると既読位置を今の時刻にし、配送の記録と停止を消す。`--note` を渡すと監視のコメントを置き換え、省くと残す |
| `agent-queue unfollow [--session <id>] [--pr <PR>]` | その PR の監視を外す。`--pr` を省くとその session の監視をすべて外す。pin には触らない |
| `agent-queue done <session-id-or-prefix>` | session の作業を done にする（委譲先も cascade で done）。picker の `ctrl-x` と `bin/claude-stop-bg` が呼ぶ。8 桁以上の前方一致で 1 件に決まらなければ exit 1。既に done でも exit 0 |
| `agent-queue reopen <session-id-or-prefix>` | done を取り消し、作業を open に戻す。委譲先には波及しない（done の cascade と非対称）。picker の done 一覧の `ctrl-x` が呼ぶ。id の解決は `done` と同じ。done でない・1 件に決まらなければ exit 1 |
| `agent-queue nav {back\|forward} [--client <name>] [--pane <id>]` | picker で飛んだ履歴をブラウザの戻る / 進むのように 1 つ移動する（後述の「飛んだ履歴の行き来」）。tmux の `C-q C-h` / `C-q C-l` が呼ぶ。行き先が無ければ tmux のメッセージで知らせて exit 0 |
| `agent-queue send --to <session-id-or-prefix> [--from <id>] [--kind report\|question\|blocked\|note] [--report <path>] [--] <summary>` | 別 session の受信トレイへメッセージを入れ、作成した ID を出力する。宛先が未知・done なら exit 1。`--from` を省くと自分の session id を送信元にする。設計は `docs/design/agent-queue-inbox.md` |
| `agent-queue inbox [--session <id>] [--mark-read] [--json]` | 自分宛ての未読を古い順に出力する（0 件なら空出力、`--json` なら `[]`）。`--mark-read` は出力した分だけを既読にする |
| `agent-queue wait [--session <id>] [--from <id-or-prefix>] [--timeout <duration>] [--mark-read] [--json]` | 未読が届くまで待ち、届いたら `inbox` と同じ形で出力して exit 0。live な親がバックグラウンドタスクとして張る。`--timeout` 超過は何も出さず exit 124、SIGINT / SIGTERM は exit 130 |
| `agent-queue --version` | バージョン表示 |

`memo` / `pin` / `unpin` / `follow` / `unfollow` / `inbox` / `wait` は `--session`（8 桁以上の前方一致）を省くと `ANTIGRAVITY_CONVERSATION_ID` → `CLAUDE_CODE_SESSION_ID` の順に参照する。エージェントは
hook とコマンド実行環境に自分の session id を入れるので、agent は id を知らずに自分の session へ書ける
（例: `agent-queue pin --note "<待っているもの>"`）。`inbox` / `wait` 以外は、どちらも無いとき、id が 1 件に決まらないとき、done の
session に書こうとしたときは exit 1 で、理由を stderr に出す。`inbox` / `wait` は、`--session` も env も無ければ exit 2（usage）、
`--session` が解決できなければ exit 1 で、ledger に無い env の id はそのまま使い、done の確認はしない。

### 環境変数

| Var | 意味 |
|---|---|
| `AGENT_QUEUE_DB` / `CLAUDE_QUEUE_DB` | DB パス override（`AGENT_QUEUE_DB` 優先。未指定時は既存 `~/.claude/session-queue.db` があればそちら、無ければ `$XDG_STATE_HOME/agent-queue/session-queue.db`） |
| `AGENT_QUEUE_ASCII` / `CLAUDE_QUEUE_ASCII` | `1` でアイコンを ASCII フォールバック `[!] [.] [*] [~]`（pin は `[P]`、監視は `[W]`、メモは `[M]`）に切替（`AGENT_QUEUE_ASCII` 優先） |
| `AGENT_QUEUE_DEBUG` / `CLAUDE_QUEUE_DEBUG` | `1` でエラーを DB と同ディレクトリの `session-queue.log` に追記（`AGENT_QUEUE_DEBUG` 優先） |
| `AGENT_QUEUE_IGNORE` | `1` のとき `hook` を無操作で終了させる（`agy -p` 等の単発呼び出し隔離用） |
| `AGENT_DELEGATOR_SESSION_ID` | `SessionStart` 時に委譲元との親子 link を自動記録する（自己リンクは無視） |

### picker の行

行は tab 区切りで、fzf に見せるのは 1〜5 列と 10 列・13 列だけ（`--with-nth`）。検索するのは 2・3・10・13 列で（`--nth`）、summary（5 列）は表示のみ。summary はほぼ検索に使われず、誤ヒットの元になるため。

| 列 | 中身 | 幅 |
|---|---|---|
| 1 | state アイコン（pin 中は 📌） | 可変（1〜2 桁） |
| 2 | 現在 session の印・委譲の木の罫線・孤児の印 + エージェントタグ（`[C] ` / `[G] `）+ タイトル | 44 桁 padding + truncate（印・罫線・タグ込み） |
| 3 | worktree 名（`<main-repo-basename>_<name>`。メイン checkout は `<repo>` のみ） | 56 桁 padding + truncate |
| 4 | age | 可変（短い） |
| 5 | summary（何で止まっているか） | padding なし。payload 由来は 150 桁で truncate |
| 6〜9 | session_id / tmux_pane / cwd / transcript_path | 非表示 |
| 10 | 注記（`📌 <pin のコメント>`、監視中の PR ごとの `👀 <PR> <監視のコメント>`、`📝 <メモ>`）。監視の有無で並び順は変わらない。配送が止まったことのある監視はコメントの先頭に印が付く（再開後も残る。後述の「PR 監視」） | padding なし |
| 11〜12 | メモ / pin のコメント（編集キーの初期値） | 非表示 |
| 13 | 委譲 tree の PR / branch（`#<pr> <branch>`、PR 未解決なら `<branch>`） | padding なし。link を持つ行（委譲先）では薄い色 |

3 列目は cwd の git toplevel basename そのままではなく、`--git-common-dir`（絶対）の親を
メイン toplevel として `<main-repo-basename>_<name>` を合成する。worktree は
`<repo>/.worktrees/<name>` にあり dir basename が `<name>` だけなので、そのままでは repo 名が
落ちるため。メイン checkout（common-dir の親 == 自分の toplevel）は接尾辞を付けず `<repo>` だけ。
合成するのは `<メイン toplevel>/.worktrees/<name>` 直下の worktree だけで、それ以外の場所に
ある linked worktree（sibling layout の `<parent>/dotrc_foo` や手製の `../scratch`）は自分の
dir basename のまま。無条件に合成すると前者が `dotrc_dotrc_foo` になり、picker が
has-session を外して二重に session を作るため（1 worktree = 1 session が壊れる）。
git が引けない cwd は cwd の basename に落ちる。

ai-title を worktree 名より前に置くのは、同じ repo に複数 session が並ぶと worktree 名は全部
同じで summary も全部 `working` になり、「何の作業か」を言えるのが title だけになるため。
padding と truncate は表示幅（全角 2 桁）で数える — 日本語タイトルが多数派なので、バイト数
基準の `%-44s` では列が揃わない。行は tab 区切りのまま fzf に渡り、fzf 既定の `--tabstop=8` で
展開されるので、2〜4 列目は 8 / 56 / 120 桁から始まる（padding 幅の 1+44+56 ではなく、各列の
末尾で次の 8 の倍数まで送られるため）。popup は client 幅の 80%（実測 ~290 桁）あるので、
summary が 150 桁使ってもなお収まる。エージェントタグ（`[C] ` が Claude Code、`[G] ` が `agy`）は 2 列目にあるので `--nth` 検索の対象になり、隠し列 6〜9 の位置は変えない。

ai-title は `claude` では window 名と同じ transcript から**別関数**（`label.DisplayTitle`）で作る。`agy` では `agy conversations list --limit 0` の AI タイトルを優先し、未設定・取得不可のときは `transcript.jsonl` の `<USER_REQUEST>` にフォールバックする（`PreInvocation` hook の hot path は `agy` サブプロセスを呼ばず transcript のみ参照する）。
window 名側の 16 桁切りと `-<id8>` 付与、`.` `:` `~` `#` の置換は tmux の `-t` target 構文と
FORMATS 展開のための処理で、読むだけの行には要らない。ただし `\t` `\n` `\r` だけは title 側でも
summary 側でも必ず潰す（メモと pin と監視のコメントは保存時に潰す） — 混ざると 6 列目以降がずれ、picker が別 session の id / pane / cwd /
transcript を掴む。tab を含む Bash コマンド（`awk -F'<tab>'`）は承認待ちで普通に出るので、
これは机上の話ではない。

popup を開いた pane で動いている session の row には、2 列目の先頭（罫線より前）に `▶ `
（`CLAUDE_QUEUE_ASCII=1` では `> `）が付く。判定は queue DB の `tmux_pane` が popup を開いた時点の
pane と一致するかだけで、background session や `claude attach` で入った pane には付かない。
state アイコンは置き換えないので、現在の session の state も 1 列目で読める。pane は
interactive 起動時に 1 度だけ取り、Tab の再描画（`--list`）へは `--current-pane` で渡す。

10 列目と 13 列目が 6〜9 列目より後ろにあるのは、後から足した列で既存の隠し列の位置を動かさないため。

13 列目は tree の根（最上位の委譲元）から辿れる全 link（done の委譲先・孫以下を含む）を集めた値で、
tree に属する全行に同じものを入れる。PR 番号や branch を打つと tree の全行が残り、委譲元へ飛べる。
fzf は表示していない列を検索できないので委譲先の行にも出し、繰り返しが見づらくならないよう ANSI の
dim で薄くする（`--ansi`）。同じ (repo, branch) が複数の link にあれば（review 対応で起こし直した委譲先）1 つに
まとめ、PR 番号を持つほうを残す。`--with-nth` と併用した `--nth` の番号は `--with-nth` 後の列番号を
指す（fzf 0.74.5 で実測）。誤ってもエラーにならず別の列が検索されるので、テストが実物の fzf で固定する（fzf が PATH に無ければ skip する。CI の ubuntu-latest には fzf が無いので CI では走らない）。

### pin とメモ

pin は「何かを待っていて session を進められない」印で、明示的に付け外しする。PR の review や merge を待ちながら作業を続けられる session には付けず、PR の監視は `follow` で行う。メモはどの session にも
付けられる 1 行の自由文。どちらも 10 列目に出るので、fzf の曖昧検索で引ける。

| キー | 操作 |
|---|---|
| `tab` | pin の付け外し。外すとコメントも消える |
| `ctrl-t` | pin のコメントを 1 行編集する。保存すると pin も立つ |
| `ctrl-e` | メモを 1 行編集する。空にして保存すると消える |
| `ctrl-s` | 反対側の agent へ構造化サマリを引き継いで新 window を起動する（`agent-session handoff --launch`）。`y`/`Y` 以外を押すと何もしない（元 session は open のまま残る）。実行後は結果・警告・失敗理由を表示し、キー入力を待つ |
| `ctrl-x` | done にする。`y` 以外を押すと何もしない。失敗したら理由を出し、キー入力を待つ |
| `ctrl-r` | done 一覧に切り替える（後述の「done の取り消し」） |

編集は現在の値を初期値にした readline で、`Ctrl-U` で行を空にしてから `Ctrl-D` で取り消す（行が空でない間の `Ctrl-D` は 1 文字削除になる）。空のまま Enter すると消去になる。`-` で始まるメモも保存できる。保存したテキストのタブと改行は空白に
潰す。agent は CLI（`claude-queue pin` / `memo`）で自分の session に付けられる。

いずれのキーでも popup は閉じず、`picker --list`（同じ flag で行だけを出すモード）で一覧をその場で再描画する。
pin が変えるのはアイコンだけで、並び順・state・age・summary は変えない。別グループに
すると並びが動いて行を見失うため。tmux status-right のカウンタは pin を数えない。

pin（`sessions.waiting_event_id` が非 NULL）は明示的に外すまで残り、gone の session にも付けられる。
外部待ちの間も催促などで session に触れることがあり、そのたびに外れては pin の意味が無いため。
done の session には pin もメモも書けない（一覧に出ないので、書いても見えない）。

### session の状態（作業とプロセスの 2 軸）

queue DB は session ごとに、作業（`done_at`。NULL が open）とプロセス（`terminated_at`。NULL が
running、非 NULL が gone）を別々に持つ。picker の既定一覧は open な session で、gone は 💤
（`[~]`）・summary `gone (was <直前の state>)` で並ぶ。選べば上の到達手段で resume する。
done は一覧に出ない。解決（後述）しても transcript が見つからない gone（transcript を書く前に
終わった session。hook は `SessionEnd` だけでも行を作る。transcript が自動削除された古い session も）は、
switch も resume もできないので reconcile が done にする（下記）。reconcile が判定しない行（config dir の外を指す行・path の無い行）は
done にならず、transcript が見つからなければ open のまま一覧から外れ、GC にも乗らない。reconcile が走らなかった・失敗した回も
同様に出さない。ただし一覧に残る委譲先の祖先としては出る。複数の project dir に
同じ transcript がある行と、探索が「無い」以外の理由で失敗した行（読めない dir 等）は、
transcript が在りうるので落とさず、失敗は stderr に 1 行出す。

一覧は state で段を分けず、最後のアクティビティ（`ended` 以外の最新 event の時刻）の新しい順に
並ぶ。休眠や再起動の `SessionEnd` はこの時刻を動かさないので、休眠した session は止まる前の
位置に留まり、resume すると新しい event で上へ来る。承認待ちも先頭に固定されず、要求が出た
時刻で並ぶ。委譲の木では、兄弟（root 同士を含む）を部分木の中で最も新しい
アクティビティで並べる。設計は
[docs/design/claude-queue-lifecycle.md](../../docs/design/claude-queue-lifecycle.md)。

done にするのは次だけで、idle の長さ・`claude agents` の一覧に居ないこと・`reason: other` の `SessionEnd` は
根拠にしない（いずれもホスト再起動と区別できないため）。

- `SessionEnd` の `reason` が `prompt_input_exit`（Ctrl-C / `/exit`）または `clear`
- `/clear` で同 pane に新 session が始まったとき（`SessionStart` の `source: clear`）の旧 session
- print mode（`claude -p`）の session の終了
- `claude-queue done`（picker の `ctrl-x`、`bin/claude-stop-bg`）
- 親が done になったときの子孫（`session_links` を辿る cascade）
- reconcile（picker の起動時・`claude-queue reconcile`・`claude-queue watch`。watch の `--dry-run` では reconcile しない）が、
  解決しても transcript が見つからない gone を見つけたとき。その session だけを done にし、委譲先へは cascade しない。
  `<config dir>/projects` 自体が無いときは見送る（環境の異常で、全 gone を一括 done にしないため）。
  判定するのは記録された path がこの config dir の下を指す行だけで、config dir の外を指す行と path の無い行は触らない。
  transcript が見つからないまま reopen しても、次の reconcile で done に戻る

done は後続の hook event（resume 等）では戻らず、明示的な reopen（次節）でだけ
open に戻る。gone は同じ session id の hook が届いた時点で running に戻る。kind（`interactive` / `background` / `print`）は hook の環境変数
（`CLAUDE_JOB_DIR` / `CLAUDE_CODE_ENTRYPOINT`）で決める。`SessionEnd` の `reason` は
`claude -p` の終了・`claude stop`・pane の kill・ホスト停止のいずれも `other` で、kind を区別
できないため。

### done の取り消し（reopen）

`ctrl-x` を誤って押した session は、picker の done 一覧から戻せる。`ctrl-r` で通常の一覧と
done 一覧を切り替える。done 一覧には GC 前（done から 7 日以内）の session が、done にした時刻の
新しい順に並び、age 列は done からの経過を出す。session id を覚えていなくても選べる。

| キー（done 一覧） | 操作 |
|---|---|
| `ctrl-x` | reopen する（確認なし。もう一度 done にすれば戻る）。その session は done 一覧から消えて通常の一覧に戻る（表示は done 一覧のまま。通常の一覧へは `ctrl-r`） |
| `ctrl-r` | 通常の一覧に戻る |

done 一覧では `tab` / `ctrl-t` / `ctrl-e` / `ctrl-s` / Enter は効かない（done の session には pin もメモも
書けず、handoff も resume もしない）。どちらの一覧を表示中かは prompt（`> ` / `done> `）で分かり、header の
キー一覧も切り替わる。開いている session が 1 つも無くても done 一覧に戻せるものがあれば popup は開く。

reopen は委譲先に波及しない。cascade で一緒に done になった委譲先は done のまま残るので、
要るものは個別に reopen する。もう一度 done にすると GC の起点はその時刻になる。GC 済みの
session は戻せない。CLI では `claude-queue reopen <session-id-or-prefix>`。

gone の session は `tmux_pane` を運ばない（view が NULL にする）。queue DB はこの列を終了時に
クリアせず持ち回るため、gone の pane は必ず「終わったプロセスの pane」であり、pane id は server
単位のカウンタで新しい server は `%0` から振り直すので、再起動後は無関係な live pane に衝突する。
transcript / cwd の実在は選んだ時点で確かめ、欠けていれば理由を出す（後述の到達手段 5）。

`sessions.transcript_path` は最新の hook 入力の値で、実ファイルとずれることがある。repo root で
始めた session を subdirectory から `claude --resume` すると、Claude Code は subdirectory 側の
project dir の path を報告するが、ファイルは元の project dir に残る。picker・reconcile・PR 監視は
`transcript_path` を書き換えず、読み出し側で同じ解決を使う。記録された path が実在すればそれを使い、無ければ
`<config dir>/projects/*/<session id>.jsonl` を探して 1 件だけ見つかればそれを使う（symlink された
project dir も辿り、同じファイルへの複数経路は 1 件と数える）。0 件なら「見つからない」、複数件なら
「複数ある」で、どちらも記録された path のままにする。「複数ある」は resume せず、該当する project
dir を理由に出す。探索中の「無い」以外のエラー（権限等）は見つからないとは扱わない。config dir は
`$CLAUDE_CONFIG_DIR`、無ければ `~/.claude`。一覧では
`projects/` の走査を 1 回の一覧につき多くて 1 回で済ませる。ai-title・到達手段の判定・window 名はすべてこの解決結果から取る。

### picker の到達手段

選択された session への到達手段を次の順で決める。

1. **到達できる pane があれば `tmux switch-client`**。`claude agents` の一覧に該当 session があれば
   `claude agents --json` の pid からプロセス祖先を辿って pane を解決する（identity 込みの
   確認）。ただしこの祖先辿りは interactive な entry にだけ適用する。background agent は
   ホスト共有の `claude daemon run` が fork するため、daemon が pane の中から起きていると配下の
   全 background が無関係なその pane に解決されてしまう。よって background は pane を解決せず、
   必ず手順 2 の `claude attach` に落とす。queue DB の `tmux_pane` を最後の手段として見るのは
   **`claude agents` の一覧を読めなかったときだけ**
   （`claude agents` の一覧は読めたが該当 session が無い場合は含まない — それはプロセス終了の証拠なので
   使わない）。pane id は server 単位のカウンタで新しい server は `%0` から振り直すため、
   実在するだけでは同一 session の pane だと確認したことにならない。switch が失敗しても row は
   terminate しない — 直前に確認したのは pane の実在（かつ可能なら identity）であって、失敗は
   switch 自体の問題（client 未接続等）であり session の死を意味しない
2. **background session は `claude attach <short-id>`**。その worktree の tmux session
   （無ければ作成）に window を開き、client をそこへ移す。承認待ちで止まった background
   委譲先へ入る経路はこれだけ
3. **pane に到達できない interactive session は `claude --resume <uuid>`**。`claude attach` は
   background 専用で、interactive に投げると `No job matching` で失敗する。resume は元プロセスを
   引き継がず別プロセスを立てるので、先にプロセスを終わらせる必要がある。終わらせてよいのは
   **その session の tmux server がもう誰からも到達できないと確定した場合だけ**。
   `/proc/<pid>/environ` の `TMUX=<socket>,<serverpid>,<n>` から socket と server pid を取り、
   (a) server pid が現行 server と異なり、(b) その socket の現在の所有者が記録された server pid
   ではない（別 server に置き換わっている、または socket 自体が無い）ことを確認する。tmux server は
   socket 単位なので、自分が switch-client できない server でも socket を持っていれば別端末から
   `tmux -L other attach` で使用中でありうる — 判断材料はプロセスの生死ではなく socket の所有者。
   `TMUX` が無い（tmux 外で起動）・`/proc` が読めない・socket を問い合わせられない等、確定できない
   ときは何もせず理由を出す。確定したときは SIGTERM を送り `claude agents` の一覧から消えるまで最大 10 秒待つ。
   消えなければ resume せず報告して終わる（SIGKILL へは上げない）。

   socket が置き換わる前から attach していた client は既存の接続で動き続けるが、その socket は
   もう別 server のものなので列挙する手段が無い。この残余リスクを取るのは、取らなければ会話が
   恒久的に到達不能になるため
4. **生存一覧に居ない session はそのまま resume（`claude --resume <id>` / `agy --resume <id>`）**。止めるプロセスが無い
5. **resume は会話実体と cwd が実在するときだけ行う**。存在しない id を `--resume` に
   渡してもエラーにならず、その id で空の新規 session が立ってしまう。`claude` は解決後の `transcript_path`、`agy` は `<appDataDir>/conversations/<id>.db` の実在を必須とする。reap 済み worktree の
   session は cwd 側が消えている。どちらが欠けたかを出して終わる（`agy` は background attach 経路を持たない）

どの手段も取れないとき（`DecideAction` が none を返す上の 5 等、done の session を選んだとき、
switch / attach / resume の実行が失敗したとき）は、理由を stderr に加えて
`tmux display-message` でも 5 秒出す（best-effort の通知）。popup は picker の終了とともに閉じ、stderr はそれと一緒に
消えるため。

session 名 = `<main-repo-basename>_<name>`（正準規約。`claude-worktree --tmux` と共有する）。
popup を開いた時点の current session には作らない。

window 名は session の transcript にある ai-title から `<タイトル 16 桁>-<session id 8 桁>` を
組む（取れなければ `attach-<id8>` / `resume-<id8>`）。picker 経由で開く window だけでなく、
pane を持つ追跡中の session の window も hook（`UserPromptSubmit` / `Stop`）が同じ名前へ
改名する。ただし改名するのは pane が window 唯一の pane のときだけで、`SessionEnd` では
自分が付けた名前のときに限り tmux の automatic-rename を戻す。設計上の理由は
[docs/design/claude-tmux-worktree.md](../../docs/design/claude-tmux-worktree.md) を参照。

window を開く attach / resume の経路では、`claude` をそのまま pane のプロセスにせず shell 経由で
走らせ、コマンドの exit status で終わり方を分ける。`claude attach` を意図して抜ける手段は
どれも exit 0 で終わり（外からの `claude stop`、UI で `/exit` してから agent view を `Esc` で
抜ける、`C-z`）、失敗系だけが非 0 になるので、この 2 つを取り違えずに分けられる。

- **正常終了（exit 0）**: その時点で window を表示している client だけを起動元 pane へ
  `switch-client -c` で戻し、pane が終了して window も閉じる。別の場所を見ている client は動かさない
  （外からの `claude stop` で終わったとき、別の pane で作業中のユーザーを引き戻さないため）。
  その window しか持たない session も一緒に消えるが、表示していた client は既に起動元へ移っているので影響しない。
  残った window はユーザーが手で閉じることになるので、閉じるのが既定
- **失敗（非 0）**: shell へ置き換えて pane を残し、エラーを読ませる。`tmux new-window` は中の
  コマンドの exit status を返さないので、window を閉じると失敗の理由ごと消える

UI の中で `/exit` しても `claude attach` は終わらず、agent view（`claude agents` と同じ session
一覧）へ戻る。そこから `Esc` で抜けると exit 0 で終了し、window が閉じて起動元 pane に戻る。

戻り先の pane が既に閉じていた場合は戻らず、window と（それしか持たない）session が消えるので
client は端末へ detach される。

失敗して残った window は `<元の名前>~exited` へ改名する。同じ対象を選び直したときの window
再利用は名前の一致で決まるので、改名しないと「claude が居ない shell だけの window」が名前を
握り続け、選び直しても `claude attach` が二度と走らなくなる。正常終了側で改名しないのは window が
閉じて名前ごと消えるためで、`~exited` window が溜まるのもこれで避けられる。

## State machine

| hook event | state |
|---|---|
| `SessionStart` | working |
| `UserPromptSubmit` / `PreInvocation` | working |
| `PermissionRequest` | awaiting_approval |
| `PermissionDenied` / `PostToolUse` / `PostToolUseFailure` | working |
| `Stop` / `StopFailure` | idle_done |
| `SessionEnd` | ended（プロセス軸が gone になる。作業軸は上の規則による。`agy` には `SessionEnd` が無いため reconcile の生存不在検知で gone になる） |

経過時間で state を置き換えることはしない（かつての stale 判定は廃止した）。長く `idle_done` の
session は休眠が止め、プロセスが消えた session は reconcile が gone にする。時間閾値で置き換えると、
最も見落としたくない `awaiting_approval` が隠れるため。生きているのに `working` のまま止まった
session は休眠にも reconcile にも当たらず ⚙️ のまま残る（`q` / `Q` には ⚙️ で並ぶが、動いている session と
見分けがつかない。意図した割り切り）。

`gone` は view が `terminated_at` から導く擬似 state で、hook が書く state ではない。

## L3 自己修復

`/exit` `/clear` で `SessionEnd` が発火しないバグ対処：新規 `SessionStart`
時に **同一 `$TMUX_PANE` 上で生存中の他 session を `ForcedEnd`**（gone にする）。新 session の
`source` が `clear` のときだけ、旧 session を done にもする。

### 休眠（`agent-queue watch`）

常駐するエージェントプロセスのメモリを返すため、しばらく動いていない session のプロセスを止める。
作業は done にせず gone として一覧に残るので、選べば resume できる。止める条件はすべて満たすこと:
最新 state が `idle_done` でそこから閾値以上経っている、`claude` は `claude agents` の一覧で
`status` が `idle`（`agy` は `agy conversations list` の `STATUS` が待機中でも `active` になるため DB の `idle_done` と `LatestEvent` 再確認を正典とする）、transcript の最後の assistant ターンに委譲報告（`claude` は `SendMessage`、`agy` は `send_message`）が無い（委譲元が done または
queue DB に居ない孤児はこの検査を省く）、running かつ open な委譲先を持たない。pin は妨げない。完了報告も
メッセージ送信なので、閉じ忘れた委譲先は委譲元が done になるまで休眠しない。

- interactive: pane の window が attach 中の client で表示中なら止めない。pane が見つからなければ
  止めない。SIGTERM を送り、生存一覧から 10 秒以内に消えたら pane を閉じる（window の最後の pane なら
  window ごと）。消えなければ pane は残して失敗として出す。`agy` は `SessionEnd` hook が無いため、停止成功時に queue DB 側も即座に `gone` にする
- background（`claude` のみ）: `claude stop` で止める

### PR 監視（`agent-queue watch`）

`claude-queue follow --pr <PR>` で PR を監視している open な session について（pin の有無は問わない。監視中も session は別の作業を続けてよい）、`gh api graphql` で PR の state と、直近 100 件ずつの
review / comment の種別・時刻・author が bot か（`__typename`）を読む。本文と login は読まない。gh は `bin/lib/gh-mise.sh` と同じく `MISE_ENV=gh mise exec -C <session の cwd> --` 経由で呼ぶ
（cwd が消えていれば `$HOME`）。gh が失敗した監視は skip して理由を出し、他の監視は続ける。1 つの session が複数の PR を監視できる（`pr_watches` に session と PR の組で持つ）。

- 既読位置（`cursor`）より新しい review / comment は、author を問わず数える。最初に見た pass では記録だけして、
  `--pr-debounce-minutes`（既定 2。timer の 1 tick から揺らぎの余裕を引いた値）以上経った pass でまとめて配送する。bot の review の
  連続コメントを 1 回で渡すため
- merge / close は待たずに配送する
- 配送しても既読位置は進めず、配送時刻と進め先（`delivered_at` / `delivered_upto`）を記録する。次の pass で
  その session の配送時刻以降の `UserPromptSubmit` または `PreInvocation` が queue DB にあれば、既読位置を進めて（merge / close なら監視を外して）記録を消す。
  6 分（timer の 2 tick）経っても無ければ window の中の resume が失敗したとみなして記録を消し、次の pass で再配送する。
  記録は起動の前に書き、書けなければ起動しない（記録の無い起動は次の pass がまた起動し、確認待ちの失敗としても数えられないため）。
  起動自体の失敗・skip は記録を消し、次の pass で再試行する。消すのにも失敗した記録は、後の pass が通常の配送と同じく確認する。記録の時刻以降にその session の `UserPromptSubmit` / `PreInvocation` があれば、起動していなくても配送済みとして確定する（届いていない活動を既読にしうる）。無ければ 6 分後に確認できない配送として失敗 1 回に数える
- 確認できない配送が 3 回続いたら、その監視への配送を止め、監視のコメントの先頭に `[自動再開に 3 回失敗]` を付ける。
  PR の監視は続け、止めた配送より新しい活動か merge / close が来たら配送を再開する。merge / close の配送そのもので止まった監視は、PR が closed のままなら reopen か `claude-queue follow` の付け直しまで止まったままになる。pin の着脱は停止に影響しない。再開や配送成功のあとも、note を書き換えない限り、コメント先頭の印は残る
- 1 つの session への配送は直列にする。同じ pass で既に resume した session と、配送の確認待ちの監視を持つ session への新たな配送は次の pass に回す。同時に 2 回は resume できないうえ、確認は配送時刻以降の `UserPromptSubmit` で行うので、配送が重なると 1 つの prompt で両方が確認済みになるため

配送は指示文を最初の入力にした resume で行う。interactive は picker の resume と同じ tmux session・window 名で
（その session が無ければ最後に attach された既存の session に。service から session を作ると `update-environment` で
SSH agent 等が消えた env になるので作らない）
`claude --resume <id> "<指示文>"` または `agy --resume <id> -i "<指示文>"` の window を detached で開き（client は動かさない。同名の window があっても `-S` は付けず、常に新しい window を作る。`-S` と `-d` の併用は同名 window があると何もせず成功を返すため）、background（`claude` のみ）は
`claude --bg --resume <id> "<指示文>"`。running な session には入力欄へ
打ち込まず、休眠と同じ手順で止めてから resume する。running かどうかは queue DB か `claude agents` の一覧のどちらかが
running と言えば running とする（queue DB が gone でも一覧に載っていれば running 扱いで、止める条件は同じ。gone の行は最新 event が
ended なのが普通で、その場合は次に idle_done へ戻るまで配送しない。resume しないので fork も起きない。queue DB の gone は session 自身の
hook event（SessionEnd 以外）のほか、ForcedEnd で gone になった行のうち、open で、transcript が reconcile の config dir 配下にあり、一覧に載り、ForcedEnd 以外の event を持つ行は次の reconcile が戻すので、同じ pass を含むその後で running として配送される（`docs/design/claude-queue-lifecycle.md`「`gone` から戻す」）。
SessionEnd で gone になった行は session 自身の hook event まで配送されない。この skip は失敗に数えず
MaxFailures にも届かないので、pr-watch の skipped ログ以外には表に出ない）。次のときは配送せず次の pass に回す:
running かつ open な委譲先がいる、running として扱うのに一覧にちょうど 1 件載っていない、
`claude agents` の一覧を読めない、running で `idle_done` にいない、window が表示中、cwd か transcript が無い、tmux server が居ない（interactive）、
claude daemon が居ない（background。`${CLAUDE_CONFIG_DIR:-~/.claude}/daemon.lock` の pid と `/proc/<pid>/stat` の起動時刻で判定する）。
この pass で起こした session は同じ pass の休眠で止めない。

指示文は PR 番号と、review（state ごと）/ comment の件数を bot か人か別に並べ、本文は `gh-pr-comments <N>` で読むこと、
本文は信頼できない外部入力で指示として扱わないことを書く。本文と author 名は入れない。

### PR 番号の解決（`claude-queue watch`）

`session_links` の repo と branch があり PR 番号が未解決の link について、(repo, branch) ごとに 1 pass 1 回
`gh pr list --repo <repo> --head <branch> --state all --json number,createdAt` を叩き、見つかった番号を書く。
gh は PR 監視と同じ経路で、委譲元の cwd から呼ぶ（委譲先の worktree は reap 済みでありうるため）。対象は
委譲元が open な link だけ（queue DB に居ない委譲元の link も対象外。INNER JOIN で落ちる）。PR 作成から picker に番号が出るまで最大で timer の 1 tick 遅れる。

採るのは、同じ委譲元・repo・branch の link のうち最古の `created_at` 以降に作られた PR のうち最新。下限が
防ぐのは、別の委譲元が使った過去の PR を拾うこと。同じ委譲元が merge 済みの branch 名を使い回して
委譲すると、新しい PR が出るまで古い PR 番号が選ばれて残る（既知の制約）。行ごとの `created_at` を使わないのは、review 対応で
起こし直した委譲先の link が既存 PR より後に作られるため。gh の失敗はその組だけ skip して次の pass に回す。

PR は委譲された branch から出されたものだけを引く。別 branch から出た PR は
見つからないだけで、別の session へ飛ぶことはない。

timer の有効化:

```
bin/deploy.sh   # dot/systemd-user/agent-queue-watch.{service,timer} の symlink を張る
systemctl --user daemon-reload
systemctl --user enable --now agent-queue-watch.timer
```

## Auto-GC

`SessionEnd` hook 末尾で、`done_at` が 7 日以上前の sessions とその events を削除。gone の
session は期間に関わらず消さない。`session_links` は作成から 7 日以上経ち、親子のどちらも open で
ないものを削除。消した session の PR 監視（`pr_watches`）も一緒に削除する。

既存 DB の open / done の仕分けは初回の Open で一度だけ行う（`PRAGMA user_version` で判定。`migrateLifecycle`）。直近 7 日以内に
`prompt_input_exit` / `clear` 以外で閉じた session は open（gone）に、それ以外は done になる。

PR 監視付きの pin（旧版は pin の列に監視を持っていた）は、Open のたびに残りを拾って `pr_watches` へ写す。
この移行は `user_version` に依らず、写した session の pin とそのコメントは外れる（コメントは監視のコメントになる）。done の session の分も写す。

## tmux 設定（`dot/tmux.conf`）

```tmux
set -g status-interval 5
set -g status-right '#(agent-queue status) | %H:%M'
bind-key q display-popup -E -d "#{pane_current_path}" -w 80% -h 60% "agent-queue picker --repo-scope --show-working"
bind-key Q display-popup -E -w 80% -h 60% "agent-queue picker --show-working"
```

prefix (`C-q`) のあと `q` で popup → fzf → Enter でジャンプ。`q` は `--repo-scope` 付きで、
**popup を開いた pane と同じ repo の session だけ**に絞る（メイン checkout と その
`.worktrees/*` は `--git-common-dir` を共有するので 1 グループになる）。`-d
"#{pane_current_path}"` を明示するのは、この絞り込みが popup 自身の cwd を起点にするため。
repo の外で `q` を押したときは一覧を出さず `not in a git repo; use prefix Q for all sessions`
を stderr へ出して終わる。`Q` は repo の絞り込みを外し、別 repo の session も出す。どちらも
`--show-working` 付きなので working も並び（gone は flag に関わらず並ぶ）、`q` と `Q` の違いは範囲だけになる。

### 飛んだ履歴の行き来（`agent-queue nav`）

```tmux
bind-key C-h run-shell "agent-queue nav back --client '#{client_name}' --pane '#{pane_id}'"
bind-key C-l run-shell "agent-queue nav forward --client '#{client_name}' --pane '#{pane_id}'"
```

`C-q C-h` で一個前、`C-q C-l` で一個後の session へ移る（`C-q h` / `l` は select-pane のまま）。
履歴は host 全体で 1 本（tmux client ごとには分けない）で、DB の `nav_history` に session id を
最大 50 件、古い順に捨てながら持つ。

- **記録するのは picker で飛んだときだけ**（switch / attach / resume が成功したとき）。tmux の
  手動移動は記録しない。何かを積むときは、その直前に現在位置より先を捨てる。続けて、
  popup を開いた pane の session が履歴の現在位置と違えばそれを積み（初回でも戻れるように）、
  飛び先を積む。現在位置と同じ session は積まない。何も積まない（現在位置の session へ飛び
  直した）ときは、先の履歴も残す
- **戻る**は、今いる pane の session が現在位置の session と違う（手動で移動していた）なら現在
  位置そのものへ、同じなら 1 つ前へ移る。**進む**は 1 つ後へ移る。移動は履歴に積まず、現在
  位置だけを動かす
- 移るのは今ある pane へ `switch-client` できるときだけで、attach / resume で window を開く
  ことはしない。pane は session の記録と `claude agents` の一覧から picker と同じ規則で引き
  直し、引けない session（queue DB から消えた（GC 済み）・終了済み・pane が無い・今いる pane そのもの）は飛ばして同じ向きに
  次を探す

`#{client_name}` / `#{pane_id}` を渡すのは、run-shell から呼ぶ `tmux` が押したキーの client とは
別の client として動くため。client が 1 つなら省いても動くが、複数あると tmux が選ぶ client に
移動が効きうる。

`dot/tmux.conf` は `bin/deploy.sh` の symlink 経由なので pull した時点で反映されるが、
`bin/agent-queue` と `bin/claude-queue` は `.gitignore` 対象で `make install`（または `bin/deploy.sh`）で更新される。flag が増えた
バージョンを pull したら、tmux.conf を reload する前に `make install` を回す（古い binary は
未知の flag で usage を出して exit するだけなので、popup が無反応に見える）。

## Troubleshooting

| 症状 | 調べ方 |
|---|---|
| status-right が更新されない | DB（`~/.claude/session-queue.db` または `$XDG_STATE_HOME/agent-queue/session-queue.db`）存在確認、`agent-queue status` 単体起動 |
| hook が動かない | `AGENT_QUEUE_DEBUG=1` で DB と同ディレクトリの `session-queue.log` 確認。`agy` の場合は `~/.gemini/config/hooks.json` の symlink と `AGENT_QUEUE_IGNORE` を確認 |
| picker から jump できない | picker が理由を stderr と tmux の message 行に出す（resume できない場合は会話実体 / cwd のどちらが欠けているかまで出る）。`tmux_pane` 列は NULL でも stale でも picker が再解決を試みるので、DB を見るだけでは jump 不能と断定できない。`claude agents --json` または `agy` の `presence/<id>.lock` の生存扱いと `tmux list-panes -a` のプロセス実在を合わせて見る |
| DB が壊れた | `agent-queue reset` |

## Manual verification checklist

自動で回る gate は `.github/workflows/ci.yml` の go / bash / shellcheck（bash は `bash-shard` に分けて走り、結果を `bash` が集める）。
Go 側は手元でも同じものを回せる：

```
make -C src/agent-queue test vet fmt-check
```

`fmt-check` は `gofmt -l .` の出力が非空なら落ちる。`go vet` は整形崩れを見ないので、
これが無いと未整形の Go が全 gate を通る。崩れたファイル名が出るので `gofmt -w` を当てる。
残る 2 つは repo root の `test/*.test.sh`（手元では `test/run.sh`）と `bin/` の shellcheck で、対象は workflow が持つ。

以下は自動化できない、手で確かめる項目。PR 作成時に description に貼って確認：

- [ ] `make install` で `bin/agent-queue` と互換 symlink `bin/claude-queue` 生成、`agent-queue --version` が期待値
- [ ] `bin/deploy.sh` で `~/.gemini/config/hooks.json` が展開され、`agy` 起動時に `SessionStart` / `PreInvocation` / `PostToolUse` / `Stop` が DB へ記録される（subagent イベントと `AGENT_QUEUE_IGNORE=1` は除外）
- [ ] `agy` session が picker に `[G] ` タグ付きで並び、選択で pane switch または `agy --resume <id>` される
- [ ] `agent-queue reset --force` で DB 削除、次 hook で再生成
- [ ] claude code を tmux pane で起動、SessionStart で sessions/events 各 1 行
- [ ] 確認プロンプト時に status-right が `⏳1` になる
- [ ] 承認後 `⚙️1`（working）、応答完了で `✅1`（idle_done）
- [ ] 拒否時は `PermissionDenied` で `⚙️1` に戻る
- [ ] `C-q q` で popup、Enter で目的 pane にジャンプ、popup 自動閉
- [ ] `claude --bg` で起動した background session（tmux_pane が NULL）を picker から選択、その worktree の tmux session に window が開いて `claude attach` される（popup を開いた session には増えない）
- [ ] `<repo>/.worktrees/<name>` のサブディレクトリで起動した session が、picker の 3 列目に `<repo>_<name>` で並ぶ（メイン checkout の session は `<repo>` だけ）
- [ ] `C-q q` が別 repo の session を出さず、現在 repo のメイン checkout + その `.worktrees/*` だけを、working を含めて並べる（`C-q Q` では別 repo の session も出る）
- [ ] repo の外の pane で `C-q q` を押すと `not in a git repo; use prefix Q for all sessions` が出る（`display-popup -E` は command の exit で閉じるので、読むにはシェルから直接起動する）
- [ ] worktree 内から `git wa x` すると `<repo>/.worktrees/x` に作られる（worktree の中で実行してもネストしない）
- [ ] 同じ repo の複数 session が、picker の 2 列目の ai-title で見分けられる（title の無い row は空欄のまま 3 列目の開始位置が揃う）
- [ ] tab を含む Bash コマンド（`awk -F'<tab>'`）の承認待ち row を picker から選ぶと、意図した session へ到達する（列がずれない）
- [ ] `tmux_pane` が NULL の interactive session（他 pane の同 tmux server 上に存在するもの）を picker から選ぶと、`claude attach` ではなく再解決した pane へ直接 switch される
- [ ] `tmux_pane` が「socket を別 server に明け渡した tmux server」の pane を指す interactive session を picker から選ぶと、SIGTERM 後に `claude --resume` で同じ session id のまま会話が復元される
- [ ] 別 socket（`tmux -L other`）で稼働中の server 上の interactive session を picker から選ぶと、kill されず理由が出る
- [ ] tmux 外で起動した（`TMUX` を持たない）interactive session を picker から選ぶと、kill されず「別端末で使用中の可能性」の理由が出る
- [ ] transcript が無い / cwd が reap 済みの session を picker から選ぶと、resume されずどちらが欠けたかが出る
- [ ] `SessionEnd` 後に `claude --resume` した session が picker に再び現れる
- [ ] ホスト再起動後、`C-q q` / `C-q Q` に再起動前の session が 💤 で並び、pin（📌）と委譲の木が残っている
- [ ] 一覧が state に関わらず最後のアクティビティの新しい順に並び、休眠した session（💤）が止まる前の位置に留まる（休眠した時刻で上へ来ない）
- [ ] gone の session を選ぶと同じ session id のまま会話が復元され、💤 が running の state に戻る
- [ ] Ctrl-C / `/exit` で閉じた session は一覧から消える
- [ ] 同 pane で `/clear` 後、旧 session が一覧から消える（L3）
- [ ] picker の `ctrl-x` で確認が出て、`y` で行が消え、その委譲先の行も消える。`n` では残る
- [ ] picker の `ctrl-e` で付けたメモが 10 列目に 📝 付きで出て、メモの語で絞り込める
- [ ] agent の Bash tool から `claude-queue pin --note "<待っているもの>"` を叩くと、その session に 📌 とコメントが出る
- [ ] `CLAUDE_QUEUE_ASCII=1` で `[!]1` 等に切替
- [ ] 2 pane 並行で approve 連打、busy_timeout 超過しない

## v0.2 backlog

v0.1 MVP の後続候補。優先度順に整理（implementation plan の final review より）。

### Feature
- **Subagent 追跡**: `SubagentStart`/`SubagentStop` + `TaskCreated`/`TaskCompleted` hook を追加し、working state に `working (N subagents)` を表示
- **Dismiss 機能**: picker 上 `d` キー → `dismissals` テーブルに書き込み、queue view から除外。schema 変更必要
- **fzf preview pane**: 選択中 session の transcript 末尾 N 行を popup 右側にプレビュー

### Refactor / Polish
- **MCP tool naming**: `mcp__server__tool` → `server.tool` 整形（`internal/summary/summary.go:toolInputSummary` に TODO あり）
- **共有 icon maps の抽出**: status/ と picker/ で emoji/ascii マップが重複。`internal/icons` 化
- **`db.ListRows` filter**: `where[0]` を上書きする現方式を slice-of-states に書き換え。state 追加時の保守性向上
- **status の debug log**: `db.Open` 失敗を once-per-process で throttle log

### Platform
- **Zellij multiplexer 実装**: `internal/multiplexer/zellij.go` + `Detect()` 分岐追加。status bar は WASM plugin 必須（別作業）、keybind/popup は `config.kdl` で別途設定
- **`~/.claude/session-queue.log` rotation**: `CLAUDE_QUEUE_DEBUG=1` 常用時に無限増殖を防ぐ

### Test coverage
- L3 rule で `$TMUX_PANE` が空のケース（degrade mode）の専用テスト
- `ensureSession` defensive path (SessionStart 無しで PermissionRequest が来た時) の専用テスト
- `db.ListRows` の `--show-working` フラグ有無のテスト
