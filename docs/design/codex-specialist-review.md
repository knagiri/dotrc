# 専門レビューの codex 並走

> **現在の状態**: `pr-review-loop` からの既定並走は終了し、現在は `--since <sha>` 指定時の増分範囲計算
> （`codex-review --new-dir` / `--increment`）のみ `pr-review-loop` から呼び出している。`bin/codex-review` /
> `bin/codex-review-tally` 本体は残置しており、以下はその設計仕様である。

`pr-review-loop` の 1 巡目の専門レビュー（手順 2.a-0.5）で、pr-review-toolkit の agent と同じ観点の
codex レビューを並走させ、レビュー役がどちらの指摘を採用したかをローカルのログに貯める仕組みの設計。
増分範囲計算の呼び出しは `dot/claude/skills/pr-review-loop/SKILL.md` 手順 2.a-0.5、各コマンドの契約（入力・出力・
終了コード）は `bin/codex-review` と `bin/codex-review-tally` のヘッダが正典である。

## 目的

`pr-review-loop` の token 消費の一部を Claude の利用枠から codex（ChatGPT プラン）へ分散させたい。
委譲 session の実測では、1 巡目の専門レビュー（toolkit の agent はすべて opus）が全体の約 10〜40% を
占める。ただし置き換えてレビューが劣化するなら採らない。そこで今は codex を toolkit と**並走**させ、
置き換えたときに何を失い何を得るかのデータを貯める。toolkit 側を外すかはデータを見て人間が判断し、
別 PR で行う。レビュー役・修正役の codex 化は対象外である。

同じ判断のために、codex へ渡す prompt の版も比べる。codex の 1 回は重く（input が 1 回あたり
多くは数百万 token）、5 時間枠が尽きて比較が欠けることがある。規約を全部読ませる今の prompt
（`baseline`）と、変更ファイルに関わる規約だけを渡す prompt（`scoped`）とで、採用される指摘と
消費を並べて見る。
実例: dotrc/docs/incidents/codex-review-reads-all-rules.md

## 作り方

選んだ全観点を 1 回の `codex exec` で見させる（1 PR 1 回）。観点の選び方は toolkit agent と同じ基準を
共有し、観点の定義も toolkit の agent 定義（インストール済みの版の本文）を観点ごとの見出しの下に
並べて codex に渡す。各 finding には要求した観点のどれで見つけたか（`perspective`）を必須で書かせ、
orchestrator はそれで `codex:<観点>` の見出しに分けてレビュー役へ渡す。比較はレビュー役が `source` に写した
見出しから数えるので、1 回にまとめても観点単位で toolkit と突き合わせられる。

退けた案は 2 つある。観点ごとに `codex exec` を 1 回ずつ並列に走らせる案は、1 回の codex が 1 観点に
集中するので指摘は薄まりにくいが、規約やファイルの読み込みを観点の数だけ繰り返し、codex の枠を
観点数倍消費する。並走は比較データを集めるためのもので、枠切れで記録が欠けては目的を果たせない
ので採らない。まとめたことで観点が浅くならないかは、観点ごとの採用件数（「比較の数え方」）で
引き続き見る。
実例: dotrc/docs/incidents/codex-per-perspective-quota-exhaustion.md
codex 内部の multi-agent で観点を分ける案は、`--ephemeral` 下で subagent の起動が黙って失敗する
（codex CLI 0.172.0 で、exit 0 のまま親が subagent の結果を捏造した要約を返すのを観測した）。
`--ephemeral` を外すと rollout の後片付けが要り、subagent の出力にスキーマも強制できない。得るものが
Claude 側の Bash 呼び出し数本の削減だけなので採らない。

既存 PR に修正を積んで loop を回し直すとき（`pr-review-loop` に `--since <sha>` が渡されたとき）は、
toolkit も codex も範囲を「`<sha>` の後に PR が足した分」に絞る。前の周回でレビュー済みの部分に全観点を
掛け直すと、修正を積むたびに codex の枠を 1 巡目と同じだけ消費するため。増分の外への影響は PR 全体を
見るレビュー役が拾う。
増分は `git diff <sha> <head>` ではない。再委譲は base を PR へ merge するので、その diff には base 側の
無関係な変更が混ざり、PR 全体より大きくなりうる。増分は `<sha>` に今回取り込んだ base を merge した
tree（`git merge-tree --write-tree <sha> <merge-base(head, origin/<base>)>`）と head の差分で、PR 側の
新しい commit と衝突解消だけが残る。base の merge が無ければ `<sha>` の tree そのものになる。この計算は
`codex-review` の 1 箇所にあり、`--since` が codex に渡す diff と、`--increment`（codex を起動せず増分の
diff と変更ファイル一覧を書く）が toolkit 側へ渡す範囲が同じになる。祖先でない・commit や
`origin/<base>` がローカルに無い・merge が衝突するときは全体へ黙って広げず非 0（exit 7）で止まり、
全体へ戻すかは呼び出し側が決める。増分が空のときは `--increment` が専用の終了コード（8）で返し、
呼び出し側が専門レビューを skip する。
実例: dotrc/docs/incidents/rereview-reruns-specialist-review.md

## `codex-review` の形

- **read-only・ephemeral に固定し、フラグを素通ししない。** grant（`Bash(codex-review *)`）の広さを
  「PR の diff を read-only の codex に読ませる」に留めるため。素の `codex` / `codex exec` は allow
  しない
- **codex のコマンドが読めるものと受け取る環境変数を絞る。** sandbox は `--sandbox read-only` ではなく
  `-c` で定義した permission profile で張る。`--sandbox` が選ぶ旧来の mode は profile より優先され、
  書き込みとネットワークは塞ぐが、ユーザーが読めるものは repo の外も含めて全部読ませる（codex-cli
  0.172.0 で観測）。profile が読み取りを許すのは、システムの dir（codex の `:minimal`）、codex 自身の
  release dir（`codex-package.json` を持つ dir に限る。無い場合と、home 以上になる場合は binary 自身の dir）、checkout と
  その git common dir、`<config>`（既定 `~/.claude`）の `CLAUDE.md`・`rules` と観点の plugin dir
  だけで、書き込みは許さずネットワークも切る。`<config>` 全体を許さないのは `.credentials.json` 等が
  あるため。許す dir が home 自身かその祖先になる設定では起動しない。環境変数は
  `shell_environment_policy.inherit="core"` で HOME・PATH・LANG 等に絞り、session の token や
  socket（`CLAUDE_CODE_*`・`TMUX`・`SSH_*` 等）をコマンドへ渡さない。許す範囲の正典は
  `bin/codex-review` のヘッダ「Sandbox」
- **利用者の codex 設定を exec に読ませない。** `-c` は表を置き換えず鍵ごとに merge するので、
  利用者の `$CODEX_HOME/config.toml` に `shell_environment_policy.set` の変数や同名 profile の
  `filesystem` の path があると、`-c` で上書きしても残る（codex-cli 0.172.0 で観測）。codex exec には
  `--ignore-user-config` を渡し、設定はすべて `codex-review` が渡す flag から決める（認証は引き続き
  `CODEX_HOME` を使う）。preflight の `codex sandbox` にはこの flag が無いので、空の scratch
  `CODEX_HOME` で撃ち、利用者の `config.toml` が merge されない状態で exec と同じ設定を試す。その代償として、
  利用者の `model` / `model_provider` も読まれず codex 既定のモデルで走る（reasoning effort は `-c` で固定）。
  認証は `CODEX_HOME` のファイルストアを前提とし、利用者が `config.toml` で keyring 等を選んでいると
  `codex login status`（設定を読む）は通るが exec は auth で失敗する（表に出る失敗で、黙らない）
- **sandbox が張れないときは codex exec を撃たずに止まる。** bubblewrap が user namespace を作れない
  環境では、codex exec はコマンドを 1 つも実行できないまま exit 0 で終わり、diff だけを根拠にした
  findings を返す。これを完全なレビューとして扱わないよう、同じ設定の `codex sandbox` を先に撃ち、
  非 0 なら種別 `sandbox`（exit 5）で止める。撃つコマンドは profile の外に置いた scratch file を
  読もうとし、読めたら exit 97 で止まる。sandbox が起動するだけでは profile が効いている証拠に
  ならず、codex が profile の鍵を無視すれば exec は codex 組み込みの既定の sandbox で走るため。
  続けて checkout・git dir・規約・plugin dir のうち存在するものを読めるか確かめ、読めなければ exit 98 で
  止める。読める範囲の導出が外れても exec は ENOENT のまま exit 0 で終わり、diff だけのレビューが
  通るため。scratch file は readable root の外に置く（`TMPDIR` が root の中なら exit 6）。preflight
  が固まった場合（timeout の 124 / 137）も sandbox が張れなかったものとして同じ種別にする。exec 後の
  events に command_execution が無いことや codex の文言から判定しないのは、どちらも codex の
  契約ではないため。
  実例: dotrc/docs/incidents/codex-sandbox-silent-degrade.md
- **PR はホスト側で取得してデータとして渡す。** sandbox にはネットワークが無く、codex から
  gh を叩けないため。gh の失敗は空の diff と取り違えないよう非 0 で止める。渡すのは title・base
  branch・head commit・diff だけで、PR 本文は渡さない。本文は第三者が書けるテキストで、レビューには
  要らず、仕込まれた指示に codex が従う入口を 1 つ減らせるため
- **web 検索を塞ぐ。** codex の web 検索は既定で有効で、sandbox のネットワーク遮断を経ずに通る。
  検索のクエリは codex が読んだ内容を外へ出す経路にも、外部のテキストを指示として持ち込む入口にも
  なり、diff を読むレビューには要らない。`-c web_search="disabled"` だけでは組み込みの apps の MCP
  ツール経由で同じ検索が通る（codex-cli 0.172.0 で観測）ので、`--disable apps --disable plugins` も
  合わせて渡す
- **取得中の push・retarget を検出する。** head commit と base branch を diff の取得の前後で読み、
  どちらかが食い違えば止める。食い違ったまま head commit を付けると、`codex-review-tally` が別の版
  同士を比べうるため。保証は「取得の前後で観測した値が同じ」までで、diff がその sha のものである
  ことまでは保証しない。リトライはせず、呼び出し側の再実行に任せる
- **失敗を「指摘なし」として出さない。** codex の非 0・timeout・空出力・スキーマ不一致では stdout に
  何も出さず非 0 で終わる。空の findings 配列は、レビューが最後まで走ったときだけ意味を持つ
- **失敗の種別を stderr の最後の 1 行に出す。** `codex-review: failure: <種別>: <メッセージ>` の形で、
  枠切れ・認証・モデル・timeout・sandbox・スキーマ不一致を後から見分けるため。種別はまず構造から決める
  （timeout の終了ステータス、`--json` events に error / turn.failed があるか）。ただし codex の
  error events はメッセージ文字列しか持たない（codex-cli 0.172.0 で観測）ので、認証・モデル・
  クレジット / 上限の区別はその文言の照合に頼る。文言は codex の契約ではなく変わりうるので、
  照合できないものは `other` に落とし、メッセージの抜粋を必ず残す。終了コードは種別ごとに
  分けない（種別は記録のためのもので、呼び出し側の分岐には使わないため）
- **規約の渡し方は 2 版あり、PR 番号の偶奇で振り分ける。** toolkit agent は Claude Code の session
  内で repo と global の規約を暗黙に読んでいるので、codex にも規約は要る（置き換え後にもどのみち
  要る）。`baseline`（奇数）は cwd の repo の `CLAUDE.md` / `.claude/rules/` と global の
  `~/.claude/CLAUDE.md` / `~/.claude/rules/` を読むよう指示する。`scoped`（偶数）は Claude Code が
  変更ファイルを触ったときに読み込むものに寄せて、変更ファイルの祖先 dir の `CLAUDE.md` /
  `CLAUDE.local.md` と、`paths` が変更ファイルに一致する rule の本文を prompt に入れ、常時ロードの
  rule はパスと見出しの一覧だけにする。常時ロードの rule の大半は gh・issue・session の範囲のような
  agent の振る舞いの規約で、diff のレビュー基準ではないため。global の `~/.claude/CLAUDE.md` は
  agent の振る舞いの指示であって diff のレビュー基準ではないので入れない。codex の指示ファイルの
  仕組み（`AGENTS.md`）には頼らない。codex-cli 0.172.0 時点で CLAUDE.md も `.claude/rules/` も
  既定では読まれず、fallback に足しても 1 dir 1 ファイルなので
  `CLAUDE.md` と `CLAUDE.local.md` を両方は読めないため。入れた規約は PR データと同じく乱数 marker で
  囲み、上限 64 KiB は inline する本文の合計にかかる（パス・見出しの一覧は数えない）。超えた分は
  パスだけにする。照合規則・上限・入れるファイルの条件は
  `bin/codex-review` のヘッダ「Prompt variant」が正典
- **版は `codex-review` が決め、呼び出し側からは変えられない。** 同じ PR の再実行は同じ版になり、
  1 PR 1 回の消費も変わらない。環境変数等での上書きを持たないのは、grant の広さを変えず、
  orchestrator に分岐を増やさないため。版は出力の `variant` に載り、失敗した実行でも stderr の
  `codex-review: variant: <版>` 行に残る（失敗は stdout に何も出さないので、ここに残さないと
  枠切れのような失敗を版ごとに数えられない）
- **独立性の不変条件は codex にも掛かる。** author の意図・HOW・担当領域は渡さず、例外は無い。
  codex へ送る入力は PR の title・base・head・diff（`--since` 時は増分）と、
  観点の定義・規約ファイルに限る。`--increment` の出力先 `<dir>` は書き出し先であり、受け付けるのは
  一時ディレクトリ（`/tmp` と `$HOME/.claude/jobs`）の下に限る。`TMPDIR` 等の env から基準を取らないのは、
  呼び出し側が `~/.config` のような場所へ向けられるため

既知の限界: 読める範囲は絞ったが、checkout と規約は読める。PR の title や diff に仕込まれた指示で
codex がそれらの中身を findings に書く経路は残り、findings はレビュー役を経て PR 上の記録へ写りうる。
git common dir を許すので、linked worktree からは main checkout の `.git`（`config` を含む）も読める。
codex の release dir は `~/.codex` 配下にありうるので、その dir はコマンドから読めるが、readable root
（checkout・`<config>` の規約・plugin dir）が codex の認証ファイルを含まない限り、`~/.codex` の
`auth.json` 等は読めない。codex 自身は sandbox の外で自分の認証情報を読むので、この絞り込みの対象ではない。
`command -v codex` が codex 本体でなく wrapper script に解決され、実体の binary が readable root の外に
ある環境では、sandbox が codex を起動できず preflight で止まる（黙って広げはしない）。
`--increment` の出力先の制限は、任意のパスへ書かせない摩擦であって、硬い境界ではない。`~/.claude/jobs` は
`CLAUDE_CONFIG_DIR` 未設定時の job の既定の置き場で、設定されていれば `/tmp` を使う。

もう 1 つ、観点の定義を読む plugin ディレクトリは env の 2 入力で変えられる。`CODEX_REVIEW_PLUGIN_ROOT`
を設定すると（`installed_plugins.json` が無いときに限る）`<dir>/<version>/agents/<観点>.md` が読まれる。`CLAUDE_CONFIG_DIR` を設定すると
`<config>/plugins/installed_plugins.json` の user scope の `installPath`（任意の絶対パスを取れる）か、そのファイルが無ければ既定の cache が
使われ、`<installPath>/agents/<観点>.md` が codex へ送られうる。環境を制御できる呼び出し側には、どちらの
入力でも任意のファイルを送る経路が残る。一時ディレクトリの基準を固定しても、これらの入力は塞がっていない。
同じ 2 入力は sandbox で読める dir（plugin dir と `<config>` の規約）も選べる。

また、head と base が取得の前後で一致しても、diff がその版のものとは限らない。head が A→B→A と動く
場合や、GitHub が push の後で diff を非同期に再計算する間は、前後の値が同じまま diff が別の版でありうる。
この窓は塞いでいない。

観点の定義の版は、`${CLAUDE_CONFIG_DIR:-~/.claude}/plugins/installed_plugins.json` が記録する
pr-review-toolkit の install のうち、scope が `user` のもの（ちょうど 1 件）の `installPath` を使う。
設定ディレクトリを実行中のものに合わせ、user scope を選ぶのは、toolkit agent が読む定義と揃えるため
である。ただし揃うのは project / local scope の install が無い場合に限り、project scope だけに
install された環境では user scope が 0 件として止まる（exit 3）。
エントリがあるのに通常ファイルとして読めない（リンク切れの symlink・ディレクトリ・FIFO を含む）・JSON でない・user scope の install が 0 件か複数・`installPath` が
使えない場合は、cache へ fallback せず止める。黙って別の版へ落ちると、比較の両側が別の定義でレビュー
したデータが混ざり、しかも記録からは見分けられないため。cache の `sort -V` 最大へ落ちるのは
`installed_plugins.json` のエントリ自体が無い場合だけで、どの版へ落ちたかを stderr に出す（cache には旧版が
残りうるので、toolkit 側と揃う保証は無い。`CODEX_REVIEW_PLUGIN_ROOT` の設定時も、このファイルが無い
ときに限り同じ）。`codex-review-tally` は、集計対象になった出力については stderr を読まないので、
成功した実行でこの fallback が起きたかは `compare.jsonl` から判別できない。既知の限界とする。一時ディレクトリの
基準の 1 つは `$HOME/.claude/jobs` で、`CLAUDE_CONFIG_DIR`・`TMPDIR`・`CLAUDE_JOB_DIR` には追従しない
（`$HOME` からは導かれる）。

出力 dir（`<CODEX_DIR>`）の作成も `codex-review --new-dir` が持つ。手順に `printenv` / `mkdir` /
`mktemp` / `rm` を置くと、allowlist に無いコマンドや変数展開を含むコマンドで人間不在の session が
承認待ちで止まるため、allow 済みのラッパーへ寄せた。作成先は `<CLAUDE_JOB_DIR>/tmp` の下で、条件は
「`<CLAUDE_JOB_DIR>/tmp` が作れて一時ディレクトリの基準の下に解決され、その下に dir を作れること」である。
満たせば job の削除で消える（ただし `tmp/` の実体が基準の下でも job dir の外なら消えない）。
`CLAUDE_JOB_DIR` が設定されているのに満たせないときは、理由（mkdir / mktemp 自身のメッセージを含む）を
stderr に出して `/tmp` に作る。未設定なら黙って `/tmp` に作る。`/tmp` に作った dir は誰も消さない
（残る）。どちらでも、その dir は `--increment` の出力先として基準を満たす。

## 比較の数え方

`codex-review-tally` は 1 巡目のレビュー verdict から、採用された指摘（`findings_to_fix` の全件と、
`findings_gated` のうち `blocker: true` のもの）を `source` の出所で分ける。レビュー役には、toolkit と
codex が同じ問題を指摘したら 1 項目にまとめて `source` に両方を書かせる。この指示は比較を `source`
から数えるためのもので、比較を行わない構成では不要になる。

比較は両側とも成功した観点の組だけで行う。codex 側で成功した観点は、その 1 回の実行が成功したときの
要求した観点の全部で、失敗したときは無い。片側が失敗した観点の指摘は `unpaired` として件数だけ数え、
toolkit だけ / codex だけには入れない。codex の失敗が「codex の取りこぼし」に数えられて判断が
偏るのを防ぐため。同じ理由で、orchestrator は toolkit と codex の両方の終了を待ってからレビュー役へ
進む（待たないと遅い側が恒常的に落ちる）。

読み方は次のとおり。

- `toolkit_only` — toolkit を外すと失う指摘。置き換えの判断で最も重い
- `codex_only` — codex を足すことで得る上乗せ
- `both` — どちらでも拾えるもの
- `unpaired` — 片側の失敗で比べられなかったもの。多ければ比較の母数が欠けている

出所が paired と unpaired の観点にまたがる項目は、paired な観点の出所だけで分類する（片側の出所が
paired でなければ、もう片側だけを持つ項目として数える）。`both` は paired な toolkit 出所と paired な
codex 出所が 1 つずつあれば成り立ち、同じ観点である必要は無い。書式の崩れた `source`（未知の観点名、
prefix の無い観点名）は分類に使わず、record の `malformed` に載せて警告する。

観点ごとの内訳（`adopted_by_perspective` / `not_adopted_by_perspective`）も同じ分類を観点別に数える。
置き換えの判断は観点ごとに変わりうる（ある観点は codex で足り、別の観点は toolkit が要る）ため。
項目は `source` が名指す既知の観点すべてに数える。比較できた（paired な）観点には項目全体としての
分類のまま数え、比較できなかった観点には `unpaired` として数える（片側が失敗した観点が
toolkit だけ / codex だけに入らないという上の原則を、観点別にも通すため）。観点ごとに出所を
絞って分類し直すと、codex が toolkit と別の観点の見出しで同じ問題を拾ったときに、片方の観点では
toolkit だけ・もう片方では codex だけに数えられ、取りこぼしに見えてしまうため。したがって各行は
「その観点が関与した項目の内訳」であり、同一観点での toolkit と codex の検出力を直接比べる指標では
ない。交差観点の項目は両方の観点に入るので、観点別の件数の和は全体の件数を超えうる。観点別の token 消費は、1 回の実行にまとまっていて分けられないので
記録しない。

codex の出力は `pr` と `head_sha` を持ち、`codex-review-tally` は今の PR・head commit と一致する
出力だけを完了として数える。出力 dir は実行ごとに新しく作るが、前回の出力が混ざっても成功に
数えないための二重の備えである。findings の要素は `codex-review` が出力前に掛けるのと同じ検証
（`bin/lib/codex-review-findings.jq`）を通す。検証が両側で食い違うと、壊れた出力が完了として
比較に入りうるため。数えなかったときは理由（ファイル無し・JSON 不正・PR / head 不一致・スキーマ
不一致等）を record の `codex_excluded` に、`codex-review` の stderr から取った失敗の種別と抜粋を
`codex_failure` に残す。`codex_failed` だけでは codex 自体の失敗と受け渡しの不備を見分けられず、
枠切れのような原因も後から読めないため。codex は 1 PR 1 回なので失敗はほぼ常に全観点の失敗に
なる。その PR を記録から落とすと失敗の頻度も原因も残らないので、orchestrator は codex が失敗しても
tally を撃ち、tally は出力が無くても record を書く。

record には版（`codex_variant`）と、codex の `--json` events から数えた `codex_trace`（turn 数・
実行したコマンド数）も残す。`--summary` の `by_variant` は records・採用 / 不採用の内訳・codex の
消費・失敗の種別を版ごとに出す。版ができる前の行（`codex_variant` キーが無い行）は版が分かれる前の
prompt（baseline 版と同じもの）だったので `baseline` に数え、版が分からなかった行（`null`）は `unknown` に数える。読んだファイルの
一覧（`files_read`）は今は常に `null` である。codex の events にはファイル読み取り専用の item が無く、
読み取りは他のコマンドと同じ `command_execution` になるので、コマンド文字列を推測で解析しない。

record には範囲（`codex_scope`。`--since` 付きなら `incremental`、無ければ `full`）も残し、
`--summary` の `by_scope` に件数の内訳を出す。採用 / 不採用の比較は範囲を分けずに全 record で数える。
範囲は toolkit と codex で揃っているので、同じ範囲どうしの比較であることは変わらないため。範囲が
できる前の行は `full` に、範囲が分からなかった行（`null`）は `unknown` に数える。

版の比較は、両版とも十分な件数がたまったら人間が `--summary` の `by_variant` を見て、版を 1 つに
戻す（`codex-review` から負けた版を消す）ことで畳む。採用件数で `scoped` が劣らず、消費や枠切れが
減っていれば `scoped` を残す。

ログは `${XDG_STATE_HOME:-$HOME/.local/state}/codex-review/compare.jsonl` に、`pr-review-loop` の
1 巡目 1 回につき 1 行で追記する（同じ PR を再実行すれば行が増える）。`codex-review-tally --summary` は
行数 `records` と PR の一意数 `prs` を分けて集計する。repo の外のローカルファイルなので業務 repo の名前を
含みうる。tracked ファイル・PR 本文へは写さない。

## 既定と前提

opt-in の仕組みは持たず、codex が使える環境ではどの repo でも並走する。業務 repo のコードを codex に
送ってよいことを前提にしている。codex が無い・未ログインの環境では全観点が失敗として扱われ、
toolkit だけのレビューとして従来どおり進む。並走の失敗は収束条件にもイテレーション上限にも数えない。
