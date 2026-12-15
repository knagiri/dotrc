# Claude × tmux × git worktree 連携設計

複数タスクを並行で回すための、git worktree / tmux セッション / Claude Code セッションの
連携設計をまとめる。各ツールが **何をキーに対象を識別するか** が異なる点を押さえると、
全体の噛み合わせが理解できる。

## 関連ファイル

| 領域 | 実体 |
|---|---|
| worktree 操作 alias | `dot/git/config`（`w`/`wl`/`wls`/`wa`/`wd`/`rpst`） |
| tmux セッション | `bin/ghq-tmux-session`（alias `gts` = `rc/aliases`） |
| Claude セッション可視化 | `src/claude-queue/`（→ `bin/claude-queue`）。詳細は同梱 README |
| worktree 分岐起動 | `bin/claude-worktree` |
| 範囲外タスクの切り出し | `bin/claude-spinoff`（判断は `dot/claude/skills/spin-off-session/`） |
| 委譲先の停止 | `bin/claude-stop-bg` |
| idle な session の休眠 | `agent-queue watch`（`dot/systemd-user/agent-queue-watch.timer`） |
| エージェント運用ルール | `dot/claude/rules/session-scope.md` |

## レイヤ構成

```
④ claude-worktree  … ① の worktree 追加 + 既定は ⑤ の起動、--tmux なら ② のセットアップ
        │
        ▼
① git worktree ──┬─(既定)────→ ⑤ claude --bg ──→ ③ claude-queue
  (dir / branch)  │             (short session id)  (tmux_pane = NULL)
                  │
                  └─(--tmux)──→ ② tmux session ──→ ③ claude-queue
                                (session=repo_name) ($TMUX_PANE)
```

①の worktree 作成はどちらの経路でも必ず走る。分岐するのは「その worktree で何を起こすか」
だけで、②の tmux session は `--tmux` 指定時にしか作られない。③はどちらの経路でも追跡する
（②を経ない既定経路では `tmux_pane` が NULL になるだけ）。

| 層 | ツール | 担当 | 識別キー |
|---|---|---|---|
| ① ファイル/ブランチ | `git w*` alias | worktree の作成・一覧・削除 | ディレクトリパス / ブランチ |
| ② tmux セッション | `gts`(`ghq-tmux-session`) | repo dir ごとに tmux session を作って attach/switch | session 名 = dir basename |
| ③ Claude 可視化 | `claude-queue` | 全 pane の Claude 状態を SQLite 化、status-right 表示 + fzf popup で pane へジャンプ | `$TMUX_PANE`（②を経ない既定経路では NULL。short session id で識別） |
| ④ 分岐起動 | `claude-worktree` | ①の worktree 追加を常に行い、既定は⑤の起動、`--tmux` 指定時のみ②のセットアップ（③はどちらの経路でも追跡する） | worktree dir / short session id（`--tmux` 時は tmux session） |
| ⑤ background 起動 | `claude --bg` | 人間不在の委譲先を起こす。完遂後も `idle` で残るので委譲元が閉じる | short session id（8 桁） |
| ⑥ 切り出し起動 | `claude-spinoff` | 担当範囲外のタスクを独立 root の interactive session として main tree で起こす。①は作らず、②の `<repo>` session に window を足す（無ければ作る）。親子 link は張らない | tmux session = repo basename |

**鍵となる連結（②を作る経路に限る）:** worktree は `dotrc/.worktrees/foo` に置かれ、そこから
導かれる**正準 session 名**が `<basename(メイン toplevel)>_<name>` = `dotrc_foo` になる。dir
basename の丸写しではなく合成だが、④（`claude-worktree --tmux`）と③（`picker.worktreeName`）が
同じ規約を通すため、両者は同じ session を指す（二重作成が起きない）。既定経路（`claude --bg`）は
②を作らないのでこの連結は働かず、到達は `claude attach <short-id>` になる。

`gts` はこの連結の外に出た。worktree は `.worktrees/` 配下にあり `ghq list` に載らないため、`gts`
の候補は repo 本体だけになり、worktree へ直接飛ぶ経路は `C-q q`（③picker）か
`claude attach <short-id>` に一本化される。

## 各層の詳細

### ① git worktree alias（`dot/git/config`）

| alias | 展開 | 用途 |
|---|---|---|
| `git w` | `worktree` | 素の worktree コマンド |
| `git wl` | `w list` | worktree 一覧 |
| `git wls` | `wl \| awk '{print $1}' \| fzf -1` | worktree パスを fzf 選択 |
| `git wa <name> [branch]` | `w add "<メイン toplevel>/.worktrees/<name>" [branch]` | worktree 追加 |
| `git wd` | `w remove $(git wls)` | fzf で選んで削除 |
| `git rpst` | `rev-parse --show-toplevel` | （現在の）worktree toplevel |

`git wa` も④と同じく `--git-common-dir` の親（= メイン working tree の toplevel）基準でパスを
作るので、worktree の中から実行してもネストしない。`rpst` は他用途のために残してある。

### ② tmux セッション（`bin/ghq-tmux-session`, alias `gts`）

- `gts`（引数なし）: `ghq list` を fzf 選択 → repo dir basename を session 名にして、その dir で
  session を作成（無ければ）→ switch/attach
- `gts <name>`: 指定名の session を作成（既存なら再利用）→ switch/attach
- session 切替は `$TMUX` 有無で `switch-client` / `attach-session` を自動選択

worktree は `<repo>/.worktrees/<name>` にあり、ghq が repo として列挙する `<host>/<user>/<repo>`
の深度に並ばないため `ghq list` に載らない。したがって `gts` の候補は **repo 本体だけ**になる
（これが `.worktrees/` 化の狙いの一つ）。worktree 内の session へ飛ぶには③の picker を使う。

実コマンドは `ghq-tmux-session`（PATH 上）。nvim の `<leader>gq`（snacks.lua）も実名で呼ぶ。
対話シェルでは `alias gts='ghq-tmux-session'`（`rc/aliases`）で短縮。

### ③ claude-queue（`src/claude-queue/`）

- `settings.json` の hooks が Claude ライフサイクル各イベントで `claude-queue hook <event>` を呼び、
  `$TMUX_PANE` をキーに状態を SQLite（`~/.claude/session-queue.db`）へ記録
- tmux `status-right` に `claude-queue status`（working/awaiting_approval/idle_done のカウント）
- `C-q q` で popup → fzf picker → 選択 session へ到達（pane への `tmux switch-client` / `claude attach` /
  `claude --resume` を後述の順で選ぶ）。`q` は `--repo-scope` 付きで、popup を開いた pane と
  `--git-common-dir` を共有する session だけに絞る（メイン checkout + その `.worktrees/*` が 1 グループ
  になる）。`C-q Q` は repo の絞り込みを外す。どちらも working を出し、違いは範囲だけ。
  プロセスが消えただけで作業が open な session（gone）はどちらにも並ぶ（→ `docs/design/claude-queue-lifecycle.md`）
- ④の bg 経路が `claude-queue link` で委譲の親子関係を記録し、picker はそれを木として表示する。
  親を失った委譲先（孤児）には印が付き、休眠は孤児を返信待ちとみなさない
  （→ `docs/design/claude-queue-session-tree.md`）
- **L3 自己修復**: 新規 `SessionStart` 時、同一 `$TMUX_PANE` 上の生存 session を `ForcedEnd`
  （`/exit`・`/clear` で `SessionEnd` が飛ばないバグの後始末）

→ ③は **記録のキーとして pane を使う**。この前提が④の設計（後述）を縛る。ただし到達手段としては
当てにしない（後述の「③との噛み合わせ」）。

### ④ claude-worktree（`bin/claude-worktree`）

```
claude-worktree [--tmux] <name> [-b <branch>] [-- <prompt...>]
```

- worktree を `<メインリポジトリ toplevel>/.worktrees/<name>` に作成（メイン checkout の内側の
  隠しディレクトリ。`~/.config/git/ignore` = global excludesFile で `.worktrees/` を無視する）
- `name` は `[A-Za-z0-9_-]+` のみ許可（`.`/`:` は tmux ターゲット構文と衝突するため拒否）
- `-b` 省略時はブランチ名 = `<name>`。解決の前に `git fetch origin`（失敗は警告のみ）。解決順は
  ローカルブランチ → `origin/<branch>` を追跡 checkout → どちらにも無ければ新規作成。新規作成の
  base は `origin/HEAD` → `origin/main` → cwd の HEAD の順（cwd の HEAD 既定では、長く放置された
  linked worktree から切った委譲先が古い base を掴む）。base は stdout の report に出る
- プロンプト無し: worktree 追加のみ。stdout にパスのみ出力（`git wa` の置き換え）
- プロンプト有り（既定）: **worktree dir で `claude --bg`（background agent, permission mode `auto`）を起動**。
  tmux session は作らない。捕捉した short session id を `attach: claude attach <short-id>` として
  stdout に出す
- プロンプト有り + `--tmux`: **detached tmux session（名前 = `<basename(メイン toplevel)>_<name>` =
  正準規約）を作り、その pane の中で interactive claude（`acceptEdits`）を起動**。人間が同席する
  委譲に使う
- `settings.json` で `claude-worktree` / `claude-worktree *` を allow 済み（承認不要）

オプションの一覧と委譲手順は `dot/claude/skills/delegate-to-worktree/SKILL.md` が持つ。

worktree をメイン checkout の**内側**に置くのは 2 つの理由による。ghq が repo として列挙しないので
`gts` の候補が repo 本体だけになる。また mise が親方向へ config を辿るので、checkout 自身の mise
config（`mise.local.toml` 等）を worktree でも拾い、seed が要らない（trust は後述の「委譲先の env と
token」）。

worktree 作成時に `.delegate/`（委譲先が報告に添える成果物の置き場所）を repo の exclude へ登録する。
登録先は `git rev-parse --git-path info/exclude` が返す common dir 側の `info/exclude` である。`info/`
は worktree 間で共有される領域なので、git は linked worktree でも common dir 側だけを読み、
`.git/worktrees/<name>/info/exclude` へ書いても読まれない。

## エンドツーエンドの流れ（作業を分岐する）

1. worktree A の tmux pane で claude 作業中（③が pane 単位で追跡、status-right に状態表示）
2. 独立した別ラインを切り出したい → `claude-worktree B -- "<prompt>"`
3. ④が worktree B を作り、その中で `claude --bg` を起動する（tmux session は作らない）
4. ユーザーは `claude attach <short-id>` で様子を見る。`C-q q`（③picker）からも同じ場所へ飛べる
   - 承認待ちで止まっていれば、attach した画面にその prompt がそのまま出る
5. 委譲先は完遂しても session を終えず `idle` で待ち続ける。委譲元は完了報告を受けたら、
   質問へ返信したかに関わらず `claude-stop-bg <short-id>` で閉じる（作業を done にする）。閉じ忘れた
   委譲先は委譲元が done になるまで休眠しない。閉じるのは委譲元の `claude-stop-bg` か、委譲元の done による cascade（理由はいずれも後述）

## 設計判断と根拠

### 区切り文字は `_`（`.` 不可・`@` 不採用）

tmux session 名は `<basename(メイン toplevel)>_<name>` として**合成**される（`.worktrees/` 化で
worktree dir の basename が `<name>` だけになり、repo 名が落ちたため）。合成の両辺がそれぞれ
tmux-safe である必要がある。tmux のターゲット指定は
`session:window.pane` 構文で `.` を **pane 区切り**として解釈し、さらに session 名では
`.`→`_` に変換する。そのため `dotrc.foo` を `switch-client -t dotrc.foo` すると
「session `dotrc` の pane `foo`」と誤解釈され `can't find pane: foo` で落ちる。

`@` は tmux 上は無害（旧 `git wa` の `dotrc@chore` は動作した）が、可読性の観点で不採用。
`_` は tmux ターゲット・session 名どちらでも安全。名前の合成側（`claude-worktree --tmux` と③の
`picker.worktreeName`）を `_` 連結に統一してある。`<name>` を `[A-Za-z0-9_-]+` に限る制約は、この
合成の右辺を tmux-safe に保つためのもので変わらない。

### window 名は transcript の ai-title 由来（session 名は据え置き）

session 名は上のとおり `<repo>_<name>` の合成のままだが、**window 名は中身で決める**。
Claude Code は transcript jsonl に LLM 生成のタイトル（`{"type":"ai-title",...}`）を書いており、
これが「その session が何をしているか」を知る唯一の安価な情報源になる。`claude agents --json` が返す
名前は使わない — interactive では cwd basename + 2 桁 hex にしかならず session id 以上の
情報が無いうえ、実測 0.54s で hook から毎回叩けない。

最終形は `<ai-title を 16 桁に切ったもの>-<session id 8 桁>`。id 接尾辞を残すのは、同じ話題の
window が複数ありうる一方で `new-window -S` の重複畳み込みは session 単位で効いてほしいため。
採用するのは**最後の** ai-title で、話題が変わって付け直されると `-S` が旧名と一致せず window が
1 枚増えるが、その window は中のコマンドが終われば閉じる（失敗して残る場合は `~exited` へ
改名される）ので、名前を握り続けることはなく許容する。

名前を張るのは (a) picker の attach / resume 経路（ai-title が取れなければ `attach-<id8>` /
`resume-<id8>` へフォールバック）と、(b) hook の `UserPromptSubmit` / `Stop`。`Stop` も張るのは
初回応答直後に ai-title が付くためで、これが無いと 2 度目の prompt まで既定名のまま残る。
hook 側は **pane が window 唯一の pane のときだけ**改名する（split して 2 session が並ぶと
名前を奪い合うため）。`rename-window` は tmux の automatic-rename を恒久 off にするので、
`SessionEnd` では自分が付けた名前と一致するときに限り automatic-rename を戻す。

### ④の既定は `claude --bg`（tmux session を作らない）

素朴に `claude -p` をバックグラウンド（`setsid`）で起動すると、環境変数を継承するため
ヘッドレス session の `$TMUX_PANE` が **起動元 pane のまま** になる。③は pane を ID とするので、
起動元 pane を指す重複エントリが載り、L3 自己修復が起動元の追跡を誤終了し得た。この懸念が
「先に tmux session を作り、その pane で起動する」という初期設計の根拠だった。

`claude --bg`（background agent）ではこれが起きない。**`$TMUX_PANE` を継承しない**（実測: pane
の中から起動しても③の `tmux_pane` は NULL）ため、起動元を指す重複エントリが作られない。
`internal/hook/dispatch.go` の `forcedEndSiblings` は `Pane != ""` でガードされているので、
空 pane の session が L3 自己修復を発火させることも原理的に無い。

`-p` と違い、承認が要る tool call は**ブロックして待つ**（`claude agents --json` が
`status: waiting`, `waitingFor: permission prompt` を返す）。人間不在の委譲先が「静かに劣化した
まま完了扱い」になることがないので、`-p` の棄却理由も解消している。

そのうえで background は tmux session も pane も占有しない。人間が同席しない委譲にはそれで
足りるため、④の既定を background に置いた。

一方で **session の滞留は background でも消えない**。タスクを完遂しても session は終わらず、
`claude agents --json` の `status: idle`（承認待ちの `status: waiting` / `waitingFor: permission
prompt` とは別状態）で次の入力を待ち続ける。放置すると完遂から約 60 分で一覧から消え、③は reconcile で
その session を gone にする（作業は open のまま）。プロセスが消えたことは作業が終わった根拠に
ならないので、作業を done にするのは明示的な操作だけである。委譲先の場合、その操作が
`claude-stop-bg`（done を queue DB に書いてから stop する）になる。素の `claude stop` は reason `other` で
終わり gone になるだけで、作業は open のまま一覧に残る。したがって委譲元は、完了報告を受けたら質問へ
返信したかに関わらず `claude-stop-bg <short-id>` で閉じる（`delegate-to-worktree` 手順 6）。

委譲元が閉じ損なう経路は残る。報告が届かない、委譲元の session が先に消える、人間が素の shell から
`claude-worktree` を叩いて閉じ手が誰もいない — いずれでも `idle` の委譲先が居座る。休眠
（`claude-queue watch`、`claude-queue-session-tree.md`「休眠の運用」）は `idle_done` から閾値以上経った session のプロセスを
止めて gone にするが、返信待ちの session（最後のターンに `SendMessage` がある、承認待ち）は止めない。
止めると返信や承認の受け手が居なくなる。完了報告も `SendMessage` なので、閉じ忘れた委譲先は委譲元が
done になるまで休眠しない。閉じるのは委譲元の `claude-stop-bg` か、委譲元の done による cascade である。逆向きに、running かつ open な委譲先を持つ委譲元も報告の受け手なので
休眠しない。休眠は作業を終わらせないので、判定が外れても失うのはプロセスだけで、resume すれば戻る。

worktree の滞留も同様に残る — ①はどちらの経路でも走り、誰も消さないので、後片付けは
後述の「委譲 worktree の後片付け」の `git-reap-gone` が担う（委譲元が閉じ損ねた
経路では委譲元による自動実行も走らないので、人が実行する）。tmux session を作る経路は
`--tmux` として残してある — 人間が同席して設計を詰めるような、interactivity を要求する
委譲のためで、退避路ではない。

③との噛み合わせは「pane 無し = 追跡は完全、ジャンプだけ不能」になる。status-right のカウントは
running の state（`terminated_at IS NULL`）だけで絞るので background も普通に乗る。

ジャンプ側は **pane を到達手段の第一候補に留め、当てにはしない**。`tmux_pane` は NULL になるだけで
なく、既に置き換わった tmux server の pane を指し続けることがある — pane id は tmux server 単位の
カウンタで、新しい server は `%0` から振り直すため、列の値が現行 server に実在するというだけでは
同一 session の pane だと確認したことにならない。到達順の詳細（pane → background の attach →
interactive の resume → `claude agents` の一覧に無い session の直接 resume → transcript/cwd の実在確認）は
README.md「picker の到達手段」節に一本化してあるので、そちらを参照する。

interactive session を resume の前に終わらせてよいかは、**判定不能を orphan 扱いしない安全側の
判断**に立つ。確定条件を「その server が到達不能であること」に置き、**プロセスの生死では測らない**。
tmux server は socket 単位なので、自分が switch-client できない server でも socket を持っていれば
別端末から attach して使用中でありうる。逆に socket を別 server に明け渡した server は、プロセスが
残っていても新しい client を受け付けない。生死で測ると前者を殺し後者を助けられない — 到達可能性を
決めているのは socket の所有者のほうだから、そちらを見る。確定できないときは何もしない — 別端末で
使用中の可能性を「たぶん大丈夫」で押し切らないため。条件の詳細は README.md「picker の到達手段」節に
一本化してある。SIGTERM だけを使い SIGKILL へ上げないのも同じ側の判断で、居座るプロセスは
transcript を掴んだままなので、強制排除は復元しようとしている会話自体を失うリスクを取ることになる。

残余リスクとして、socket が明け渡される前から attach していた client は既存の接続で動き続けるが、
その socket はもう別 server のものなので列挙する手段が無い。それでも kill に踏み切るのは、踏み切ら
なければその会話が恒久的に到達不能になるためで、天秤の反対側を明示しておく。

resume が pane への switch と決定的に違うのは、**元プロセスを引き継がず別プロセスを立てる**点で、
同一 transcript を 2 プロセスが掴む状態になる。だから resume の前にプロセスを終わらせる必要があり、
終わらせ方は上の安全側の判断に従う。resume には transcript と cwd の実在確認も要る — 存在しない
uuid を `--resume` に渡してもエラーにはならず、その id で空の新規 session が立ってしまうため、
確認を欠いた resume は「成功したように見えて会話を失う」。

picker が開いた window の終わり方は、**コマンドの exit status で分ける**。`claude attach` を意図して
抜ける手段はどれも exit 0 で終わり、失敗系だけが非 0 になるので、exit status がこの 2 つを分ける
唯一の信号になる（内訳は README.md 側）。正常終了なら起動元 pane へ戻して window を閉じる — 残った
window はユーザーが手で閉じることになり、戻りたい先は元々作業していた pane だから。失敗したときだけ
pane を残してエラーを読ませる。`bin/claude-worktree` の `--tmux` 経路も終了時に起動元 pane へ戻すが、
あちらは exit status で分岐せず無条件に戻す（interactive claude の異常終了を読ませる必要が無く、
起動元が pane なので `$TMUX_PANE` をそのまま渡せる）。

どちらも戻すのは、終了時点でその window を表示している client だけである。`list-clients` で各
client が表示中の window を引き、一致した client を `switch-client -c` で名指しして戻す。client を
名指ししない `switch-client -t` だと tmux が最後にアクティブな client を選び、無関係な session で
作業中の client まで引き戻す（実測: 誰も表示していない window の終了で、無関係な session にいた client が起動元 pane へ引き寄せられた）。
委譲元が `claude-stop-bg` で委譲先を止めると、picker で開いた `claude attach` はユーザーの操作と
無関係なタイミングで exit 0 するので、この形がそのまま踏まれる。

戻り先の pane を取るのに、pane の記録に使っている既存の経路を流用せず別のものを立てた。picker は
`display-popup -E` の中で走り、popup は pane ではないので `TMUX_PANE` を継承しない（実測: popup 内では
空）ため、環境変数だけでは足りず multiplexer へ問い合わせる必要がある。一方 hook 側が要るのは
「この claude プロセス自身の pane」で、そこを問い合わせに落とすと別プロセスの pane を記録してしまう。
同じ「pane を 1 つ返す」でも答えるべき問いが違うので、分けてある。

flag レベルの詳細（`-d` の要否が経路で逆になる理由、`-t` の `=` 接頭辞・末尾 `:`・`-S` による window
再利用、上の分岐をコマンドの単一引数 shell 文字列として組む形とその限界）は
`internal/multiplexer/tmux.go` のコメントに一本化してあるので、そちらを参照
（README.md は挙動レベルの説明に留め、flag レベルは書かない）。

### gone の session は pane を運ばない

プロセスが消えた session（gone）も、作業が open な間は `queue` view に残る
（`docs/design/claude-queue-lifecycle.md`）。status-right は running の state だけを数え、gone を数えない。

gone の session で `tmux_pane` を運ばないのは、queue DB がこの列を終了時にクリアしないためである。
pane id は tmux server 単位のカウンタで新しい server は `%0` から振り直すので、終了したプロセスの
pane id は再起動後の server では無関係な live pane に衝突する。picker は `claude agents` の一覧が読めないときだけ
queue DB の pane を信用する（一覧が読めないことは session の死の証拠にならないから）が、
`terminated_at` が立った session にはその前提が成り立たない — 死んでいる証拠を別に持っているので、
信用すると会話の復元ではなく他人の pane への switch になる。

### ④は **メイン** toplevel 基準でパスを作る

`git rev-parse --git-common-dir` の親（= メイン working tree の toplevel）を基準にするため、
worktree の中から `claude-worktree` を実行しても `dotrc/.worktrees/a/.worktrees/b` のようには
ネストせず、常に `dotrc/.worktrees/<name>` のフラットな一段になる。`.worktrees/` を挟むように
なってもこの性質は変わらない。①の `git wa` も同じ基準に揃えた。

### 委譲先の env と token

background 委譲先の env は、依頼元（`claude-worktree` を叩いた session）のものではなく、**その config
dir の daemon を on-demand 起動した `claude --bg` 呼び出し元のもの**である。依頼元の env は届かず cwd
だけが渡り、daemon は最後の client が切れるまで生きる（実測: 依頼元で付けた probe 変数は委譲先に無く、
`GH_TOKEN` は daemon と同じローテーション前の値だった）。env に token を載せると、それを起動した一回の
呼び出しの値が以降の全委譲先へ配られ、mise config を持たない repo への委譲にも紛れ込む。

したがって dotrc の個人 PAT は `MISE_ENV=gh` のときだけ読まれる `mise.gh.local.toml` に置いて shell の
env には載せず、`gh-*` wrapper が呼び出し時にだけ `MISE_ENV=gh mise exec` で読む（`bin/lib/gh-mise.sh`）。
wrapper を通らない素の `gh` は hosts.yml の token に落ちる。shell の env に token が無いのはこの設計の
結果であり、意図した状態である。

`mise activate` は非対話 shell では発火しないので、親 config の env は委譲先に届かない（path レイアウト
とは独立の gap）。`rc/bashrc` に activate 自体はあるが、`~/.bashrc` は非対話 shell で早期 return する
うえ、activate が仕込むのは prompt hook である。実測でも、委譲先を起こすときの
`(cd "$wt_path" && claude ...)` 相当の subshell・`bash -c`・`bash -lc` のいずれでも親 config の env は
載らず、`mise exec` を明示したときだけ載った。そこで `claude-worktree` は background・`--tmux` の両経路で
`mise exec -C <worktree> -- claude ...` の形で起動する。`--tmux` では pane の claude にその env が載る。
background では、前置の env が委譲先に届くのはその呼び出しが daemon を on-demand 起動したときだけで、
既に動いている daemon の下では cwd しか渡らない。

worktree は `<repo>/.worktrees/<name>` にあるので、mise が親方向へ辿って checkout 自身の mise config を
拾う（実測: `<repo>` だけを `mise trust` した状態で `<repo>/.worktrees/foo` から `mise env` を引くと親の
値が出る）。ただし worktree が**自分の** config を持つ場合（tracked な `mise.toml` は各 worktree に
checkout される）は、`<repo>` の `mise trust` では覆われず untrusted になる（実測）。dotrc では
`bin/deploy.sh` が checkout を `trusted_config_paths`（path prefix で一致する）に登録して覆う。

委譲先が無いと動けない gitignore 済み設定は `git config --local dotrc.worktreeSeed`（複数値。repo root からの
相対パス。設定は人が承認した repo-baseline の手順で書く）で供給するのが正規経路で、それが
効かないなら seed 側の不具合として直す。秘密ファイルを直接 source する回避策は使わない
（`dot/claude/rules/session-scope.md`「委譲まわりで常に守ること」）。

### 委譲 worktree の後片付け（`git-reap-gone`）

```
git-reap-gone [--no-fetch] [<branch>...]
```

merge 済みの委譲 worktree とブランチは、手作業の `git worktree remove` / `git branch -d` ではなく
`git-reap-gone`（`bin/`）を保守的な predicate で回して消す。

- **トリガーは推論せず `[gone]` 状態**。リモートが merge 時にブランチを削除 → `git fetch --prune`
  （スクリプト冒頭で自動実行）で local が `[gone]` 化する、という権威ある外部イベントだけを完了の
  合図にする。`--no-fetch` で冒頭 fetch を抑制できる（呼び出し側／cron が fetch を制御する場合）。
- **HEAD にもローカル統合先にも依存しない**。統合の判定は `origin/HEAD`（未設定なら `origin/main`）を
  基準にするので、その repo のどの worktree から・どのブランチを checkout した状態でも実行できる
  （今いる worktree とそのブランチだけは消さない）。どちらも無い repo で、ローカルの `main` があるときに限り
  それを基準にする（使った基準は stderr に出し、ローカルへ落ちたときは警告する）。`git branch -d` は「upstream があればそれ、無ければ
  HEAD」でしか判定できず、`[gone]` ブランチは必ず HEAD 基準に落ちる。これを使うと HEAD を統合先に固定し、ローカル統合先を
  fast-forward させる必要が出て、linked worktree から実行できず、main checkout が dirty で ff できない
  ときは merge 済みブランチが全部 skip される。そこで削除は gate を通した後の
  `git update-ref -d refs/heads/<branch> <gate で判定した SHA>` で行う。gate 後にブランチが動いて
  いれば git が拒否する（compare-and-swap）。HEAD がローカル統合先のときだけ `git merge --ff-only` を
  おまけで試み、失敗は警告に留める。それ以外の HEAD ではローカル統合先を動かさない（他 worktree が
  checkout しているブランチの ref を裏で動かさないため）。
- **reap してよい条件（全通過のみ削除）**: ①統合先に対し未統合コミットが無い、②他の worktree で
  checkout・rebase（head-name と `rebase-merge/update-refs`）・bisect 中でない（`git branch -d` の
  保護のうちこの範囲を自前で持つ。worktree 一覧が読めない・worktree を admin dir に対応付けられない・状態ファイルが読めない場合は使用中として skip する。worktree を消した
  後、削除直前にも引き直す）、③紐づく worktree が今いる worktree でない、④その worktree が clean で
  ディレクトリが残っている、⑤その worktree の `refs/worktree/stash`（`git-wt-stash` の entry。main
  working tree から見た名前は `worktrees/<id>/refs/worktree/stash`）が無い。⑤は per-worktree ref が
  worktree の git dir に置かれ、`git worktree remove` が警告無しに一緒に消すため。有無を判定できない
  ときも②と同じく skip し、skip 時は `git-wt-stash list` で確かめるよう案内する。ディレクトリが無い
  worktree（④で skip）の `git worktree prune` も同じ ref を消すので、skip 理由は prune の前に中身を
  確かめるよう案内する。⑤の確認から `git worktree remove` までは `git-wt-stash` と共有する排他 lock を
  取るので、その間に `git-wt-stash push` は入らない。lock が 5 秒取れなければ sweep をそこで止め、
  report を出して exit 1 で終わる。素の `git stash` は lock の外である（`docs/design/git-wt-stash.md`
  「排他 lock」）。
  裸ブランチ（worktree 無し）は①②で判定する。統合先そのものは対象にしない。
- **削除は安全形だけ**: `git worktree remove`（`--force` 無し）と、SHA 一致を条件にした
  `git update-ref -d`。条件を欠くもの・git が拒否したものは skip し、何が blocking か report する。
  force にはエスカレートしない。ブランチの reflog と `branch.<name>.*` 設定も `git branch -d` と同様に
  消える。`.delegate/` は exclude 済みなので④を塞がないが、ignored ファイルは worktree ごと消える。
- 引数でブランチ名を指定するとその対象だけを（同じゲートを通して）reap する。無指定なら全 `[gone]` を
  sweep する。
- **委譲元が委譲先を閉じた後に自動で実行する**（手順は `delegate-to-worktree` 手順 6）。cron/janitor の
  常駐は作っていないが、全 `[gone]` を sweep できる形なので、そのまま cron/loop に挿せる。
- settings.json で allow 済み（`git-reap-gone` / `git-reap-gone *`）。

## 既知の差分・今後の論点

- **`git clean -ffx` は `.worktrees/` を消す**: メイン checkout で `git clean -ffx` を撃つと配下の
  worktree ごと消える。実測（git 2.54.0）では 2 段の防御が効いている。`-f` 一段では linked worktree の
  `.git` が**ファイル**であることから「別 repo」とみなされ `Would skip repository .worktrees/foo` に
  なる。`-ff` にすると再帰削除に進むが、`.worktrees/` は ignore 済み（`claude-worktree` が repo の
  `info/exclude` へ、`dot/git/ignore` が global excludesFile へ入れる）なので `git clean -ndff` は
  何も出さない。ignore を無視する `-x` を足した `git clean -ffx` で初めて消える。
- **alias のスコープ**: `gts` は対話シェル限定（非対話/スクリプトでは実名 `ghq-tmux-session`）。
