---
name: implement-and-review
description: worktree に委譲されたタスクを実装→merge で完遂する。HOW は委譲元で確定済みなので brainstorm せず、必要に応じて難度別の実装 subagent へ dispatch しつつ実装し、verification を経て pr-review-loop で review し、pr-automerge で自律 merge する。最後に（委譲プロンプトが内省スキップを明示しない限り）harness-from-retrospective で自己内省し、恒久ハーネスの候補を観測として起票する。delegate-to-worktree から渡されたプロンプト先頭の明示命令で起動される。
---

# implement-and-review

別 workspace（background agent, permission mode auto）に委譲されたタスクを、
実装 → verification → merge まで完遂する。`delegate-to-worktree` が渡した
プロンプト先頭の明示命令でこの skill に入る。

作業スコープは起動された worktree ディレクトリ内に閉じる
（`dot/claude/rules/session-scope.md` §2 参照）。

## 入力

プロンプトの `## やること（WHAT）` に目的・背景・制約・期待成果物が、`## 設計（HOW）` に
確定済みの設計が自己完結で渡される（非自明なタスクでは HOW は `--seed` された spec /
実装計画への相対パス参照になる）。会話履歴は無い。このプロンプトと seed 済みファイルが
唯一の出所。任意の `## 禁止事項` 節（破壊的操作の制約）、`## 判断の基準` 節（ユーザーと合意した
上位の方針と、自分で決めてよい範囲）、`## 並行している委譲` 節（他の委譲の担当領域。情報であり
制約ではない）も入力で、禁止事項と判断の基準は手順 2・4 で、並行している委譲は手順 4 で転記する。**HOW は委譲元で確定済み**であり、ここで設計をやり直す役ではない。
HOW に無い論点に当たったら、`## 判断の基準` と doc・repo の既存の記述から答えが一意に導けるかを
見て、導けるなら自分で決めて完了報告の「判断した点」に残す。委譲元に返すのは、妥当な答えが複数あり
どれを選ぶかでトレードオフが変わるものだけにする（線引きの正典は `pr-review-loop` の判定 subagent
prompt の担当領域の節）。

## 手順

1. **設計は確定済み**: 渡された HOW（本文 or seed 済み spec / 実装計画）を読み、そのまま
   実行に入る。**brainstorm はしない。** 仕様に本質的な欠落・矛盾があり、どう解釈しても
   進めないときに限り、プロンプト末尾の `## 委譲元` が示す name 宛に SendMessage で質問を送り、
   そのまま待機する（この session は background なので、返信で起きて続きを実行する）。
   `## 委譲元` が無いのは委譲元 claude を解決できなかったとき（人間が素の shell から
   `claude-worktree` を叩いた等）。この場合でも tmux session の中で走っていて人間が
   `gts <session>` / `tmux attach` で入れるなら、質問を出して REPL で待機してよい。そうでなければ
   届ける相手がいないので、前提を明示して進める。
   解釈の幅が結果を大きく変えないなら、同じく前提を明示して進める。

   **参照実装を読む前に base の追随を済ませる**: 委譲プロンプトが repo 内のファイルを参照実装
   として名指ししているなら（「`X` の先行実装に合わせる」「`Y` と同じ形にする」等）、それを
   読む前に `git fetch origin` して base を追随させる。追随先は `bin/claude-worktree` の
   新規ブランチ base 解決と同じ ladder で決める（素の
   `git rev-parse --abbrev-ref origin/HEAD` は、`origin/HEAD` 未設定の checkout では失敗する
   か、git のバージョンによっては literal 文字列 `origin/HEAD` を返して exit 0 になるため、
   単純なコマンド置換では `origin/main` へフォールバックできない）。

   ```sh
   git fetch origin
   if b="$(git rev-parse --abbrev-ref origin/HEAD 2>/dev/null)" && [ "$b" != "origin/HEAD" ]; then
     git merge --no-edit "$b"
   elif git rev-parse --verify --quiet origin/main >/dev/null; then
     git merge --no-edit origin/main
   fi
   ```

   `--ff-only` ではなく素の merge なのは、fast-forward できるなら git が自動で fast-forward し、分岐していればマージコミットを作るためである。
   （ローカル commit があっても常にマージコミットになるわけではない）。
   同じ条件を散文とスニペットの両方に持たせると、片方だけ直したときに黙って食い違う。実際
   `--ff-only` だったときのここは「ローカル commit がまだ無ければ」という条件を散文しか持たず、
   スニペットは無条件に撃っていた。既存ブランチの worktree へ再委譲するとローカル commit が
   ある状態で始まるので、手順どおり実行した委譲先が必ず非 0 で詰まる形だった。素の merge は
   この repo が push 済みブランチの base 追随に rebase ではなく merge を使う方針とも揃う。

   `--no-edit` は、git が v1.7.10 以降 **fast-forward でない merge でエディタを開く**ため
   （`git-merge(1)` が "Older scripts ... will see an editor opened when they run git merge" と
   名指しで警告している）。TTY が無ければ開かないので委譲先の Bash tool 経由では実害が無い
   （実測で確認）が、この手順は人間が端末で実行することもあるので isatty 頼みにしない。

   conflict したらそこで止まり、解消してから先へ進む。これは手順 3 が PR を出す前にどのみち
   強制する作業を、まだ何も書いていないこの時点へ前倒ししているだけである。

   既定ブランチを `origin/main` に決め打ちしないのは、手順 3・手順 4 と同じ理由（既定
   ブランチが `master`/`trunk` の repo でも成り立たせるため）で、`bin/claude-worktree` の
   新規ブランチ base 解決（origin/HEAD → origin/main の ladder）とも揃える。

   手順 3 の base 確認とは役割が違うので、両方置く。あちらは PR を出す前の conflict 回避で、
   参照実装を読むのはその遥か前である。参照先が古ければ、気づいた時には既に書き写した後で
   手遅れになる。しかも生成物を持つ repo（生成系のドキュメント等）では、古い base で生成しても
   「再生成して差分が出ない」冪等性チェックは通ってしまうので、検証の側でも捕まらない
   — その生成物は他 PR の変更を巻き戻す。

   `bin/claude-worktree` は新規ブランチの base を origin/HEAD にするので、委譲がその経路で
   起きたならここは追随済みのはずである。この二重化が拾うのは、委譲元が既存ブランチの再利用を
   指定した場合（base の付け替えが起きないので古いままになり得る）。
2. **実装**: 実装計画があれば `superpowers:executing-plans` に従い、タスク単位で進める。
   実装作業を subagent へ dispatch するときは、難度に応じて agent を選ぶ（モデルは各 agent
   定義の `model:` frontmatter で固定されている）。
   - `impl-light` — 機械的・低リスク（定型編集、リネーム、単純な追記）
   - `impl-standard` — 既定。一定のロジック・複数ファイルにまたがる変更
   - `impl-heavy` — 最難。複雑ロジック・非自明な設計判断を含む変更

   **委譲プロンプトに `## 禁止事項` 節があれば、dispatch する subagent のプロンプトへそのまま
   転記する**（手順 4 の判定役・修正役・専門レビュー agent は `pr-review-loop` の
   `<PROHIBITIONS>` 経由）。subagent は fresh context で、親が明示しない
   制約を知り得ない。破壊的・不可逆・外向きの制約は、転記漏れがそのまま事故になる（判定役が
   禁止されていた実データの作成を撃つ等）。要約せず原文で渡すのは、言い換えで対象や強度が
   ずれるため。節の書き方は `delegate-to-worktree` の不変条件。

   **`## 判断の基準` 節があれば、同じく実装 subagent のプロンプトへ原文のまま転記する**（手順 4 の
   判定役へは `pr-review-loop` の `<SCOPE>` 経由）。渡さないと subagent は HOW に無い論点を決める
   材料を持たず、既存の方針から導ける論点まで判断待ちとして返してくる。

   `superpowers:test-driven-development` 等、repo の規約に従う。コミットは論理単位で小さく。

   **harness を足すタスクなら incident doc の扱いに従う**: 規約本文には由来を番号で書かない。
   harness の範囲・置き場所・対象 repo が dotrc 以外のときの扱い・書き方は `dot/claude/rules/rule-authoring.md`
   「由来は一般化して本文に書き、経緯は incident doc に置く」節。

   **plan 内の事実主張は書き写す前に裏を取る**: どの artifact を選ぶか・どこに置くか等の
   設計判断には従う。一方 plan 本文が repo 内の実装・ツール挙動に言及していたら（「`bin/X`
   はこう動く」「既存 skill Y はこう書いてある」等）、書き写す前に該当ファイルを Read して
   確かめる。事実の誤りを黙って commit するほうが、確認してから書くより後戻りが大きいため。
   設計をやり直すのとは別物なので、不変条件「HOW を勝手に作り直さない」と矛盾しない。
   常時ロードの `dot/claude/rules/evidence-over-guesswork.md` §1（一次情報を確認しきる前に
   着手しない）と同根で、plan 経由でそれが迂回されるのを塞ぐ位置づけ。
   plan に埋め込まれた SKILL.md 全文のように、設計判断と事実主張が同じ文面に混ざっていると
   後者まで設計判断として書き写しやすい。
   実例: dotrc/docs/incidents/plan-fact-copied-unverified.md

   **外部ツールへ渡す文字列・オプションも同じ扱いにする**: plan が外部ツールへ渡す文字列・
   オプションの仕様に踏み込んでいたら（「この文字を置換すればよい」「この `-o` を足せば塞がる」
   等）、`evidence-over-guesswork.md` §1 の「間違えると黙って壊れるクラス」に当たるかを
   確かめ、当たるなら一次情報と実効値で裏を取ってから書く。クラスの列挙はそちらが正典。

   **委譲の上限**: Opus 5 は放っておくと過剰に委譲する（促進する指示が要ったのは 4.8 までで、
   5 では逆に上限が要る。出典: Anthropic 公式 Prompting Claude Opus 5「Controlling subagent
   spawning」節 <https://platform.claude.com/docs/en/build-with-claude/prompt-engineering/prompting-claude-opus-5#controlling-subagent-spawning>）。
   委譲には毎回コンテキスト再構築・報告作成・報告の読み直しのコストが乗るので、次を目安に
   上限を置く。

   - 数回の tool call で自分が終えられる仕事は dispatch せず自分で書く（ハイブリッド）。
     上記のコストが仕事本体を上回るため。
   - **検証・ダブルチェック目的では dispatch しない。** verification は手順 3 で自分のループ内に
     置き、独立文脈でのレビューは手順 4 のパイプラインが担う。この 2 つで足りている。
   - 1 つのタスクを細切れにして並列 dispatch しない。分割と統合のコストが本体を上回るため。
     並列は独立した大きめのトラック（無関係なモジュール、広い多ファイル調査）に使う。1 つで
     済むなら 1 つにする。
   - 一度委譲したら委譲を通す。返ってきた結果をやり直したり、同じ調査を自分で再導出したり
     しない。委譲コストを二重払いするため。
3. **verification**: PR を出す前に、テスト・ビルド・lint が通ることだけを確認する
   （`superpowers:verification-before-completion`）。**重い self-review はしない** —
   レビュー本体は独立した文脈を持つ次の手順に委ねる。自分が書いたコードを同じ文脈で
   レビューしても、実装時の思い込みごと追認するだけになるため。

   **base の進行も確認する**: テストが通ることは、走行中に base 側が進んでいないことを
   意味しない。PR を出す前に base の現在地を見る。

   ```
   git fetch origin
   git log --oneline HEAD..origin/<base>      # base がどれだけ進んだか
   git diff --name-only HEAD...origin/<base>  # base 側で変わったファイル
   ```

   自分が触ったファイルが base 側でも変更されていれば、PR を出す前に取り込む（merge
   / rebase）。base が進んでいなければ追加コストはこの 2〜3 コマンドだけで済むので、
   毎回確認して構わない。

   複数の委譲が並行して merge される運用では、base が走行中に進むのは例外ではなく常態。
   conflict したまま PR を出すと GitHub 側は `mergeStateStatus: DIRTY` になり、手順 4 の
   レビュー段で判定役が発見 → 修正役が直す、で 1 イテレーションをまるごと消費する。
   さらに修正役は他人の変更を conflict 解決越しに扱うことになり、内容欠落のリスクが乗る。
   自分の文脈が生きているここで取り込むほうが安く確実。
   実例: dotrc/docs/incidents/base-advanced-during-delegation.md

   **報告する実測値は報告時点の HEAD で測り直す**: PR 本文へ数値として載せるもの（削減した
   文字数、ベンチ結果、カバレッジ等）が対象。整形・lint 修正・レビュー修正はいずれも測定の
   後に入るので、測定と報告の間に commit が挟まるのは例外ではなく既定である。ずれた値は
   テストと違って CI も判定役も検算しないため、誰も気づかないまま PR 本文に正典として残る。
4. **review→merge**: PR は既定では `my-create-pr` skill で作り、生の `gh pr create` は直接
   叩かない。base の決定（`gh repo view` で既定ブランチを取得し、ブランチ名を決め打ちに
   しない）・diff の基準（ローカル追跡ブランチでなく remote ref を 3 点表記で使う）・
   `--base` の常時明示といった非自明な作法が `my-create-pr` 側に集約されており、生の
   `gh pr create` はそれを丸ごと迂回するため。skill が allow 済みでも、手元で撃てる生の
   コマンドのほうへ手が伸びやすい。実例: dotrc/docs/incidents/raw-gh-pr-create-bypassed-skill.md

   **ただし実行先 repo が PR 作成のレーンを定めているなら、そちらが優先される。** repo の
   doc や CLAUDE.md がブランチ名で PR 作成の経路を分けていれば、その規約に従う。レーンを
   混ぜると同一 head に対して open PR が重複し、片方が失敗してブランチに赤バツが付くため。
   典型は、特定の prefix を持つブランチへ push すると自動で PR を作る仕組みを持つ repo で、
   そこでこの skill の指示だけを見て `my-create-pr` を撃つと PR が二重に立つ。PR を出す前に
   実行先 repo の規約を確認する。

   **PR は委譲された branch から出す。** 別 branch が要ると分かったら、その branch を作る前に
   委譲元へ報告して止まる（手順 6 の「不足」と同じ扱い）。claude-queue は委譲時に記録した
   branch でその PR の番号を引き、picker で PR 番号から委譲元へ飛べるようにしているので、
   別 branch から出た PR は picker で見つからなくなる（`src/claude-queue/README.md` の
   「PR 番号の解決」）。

   PR を出したら `pr-review-loop` を呼び、author とは独立した立場でレビューして収束させる。
   委譲プロンプトに `## 禁止事項` 節があれば、同 skill の `<PROHIBITIONS>` に原文のまま渡す
   （差し込み先と規定は同 skill。理由は手順 2）。`## 判断の基準` 節と `## 並行している委譲` 節が
   あれば、同 skill の `<SCOPE>` に担当領域の要約と並べて原文のまま含める。判定役はこれを材料に、
   答えが一意に導ける指摘を担当内として直させ、並行する委譲の担当に入る修正を follow-up に回す
   （判定役が決めた修正は具体的な指示として修正役へ渡るので、修正役へ別に渡す必要は無い）。
   収束したら、merge を見送る理由が無ければ
   `pr-automerge` を呼び、収束時の `head_sha` / `last_seen` を渡して自律 merge する。merge を
   見送る理由（委譲プロンプトの禁止事項、grant 変更を含む PR（`pr-automerge`「grant 変更を含む PR は auto-merge させない」）
   等）があれば `pr-automerge` は呼ばず、見送った理由を手順 6 で報告する。

   **委譲プロンプトが既存 PR への対応を指示しているとき**（「既存 PR #N の指摘への対応。新しい PR
   は作らない」）は PR を作らない。その PR の branch に push し、既存 PR #N に対して
   `pr-review-loop` → `pr-automerge` を同じ形で呼ぶ。委譲元は review で修正が要ると、同じ worktree・branch に新しい
   委譲先を起こしてこの形で渡す（`delegate-to-worktree` 手順 6）。ここで PR を新しく
   作ろうとしても、同じ head / base の open PR があるので GitHub が拒否する。base を変えて別 PR に
   すると、PR 監視も review の指摘も元の PR に残ったままになる。

   この形では、**最初の push より前に `gh-automerge --disable <N>` を呼ぶ**（commit は先に済んで
   よい。手順 1 で実装に入る時点でこの段落を確認し、push はこれより後にする）。前の周回の
   `pr-automerge` が auto-merge を有効化したままなら、push で required な条件（approve や CI）が
   揃った時点で、この周回の review が終わる前に merge が成立するため。

   - exit 0 → 続行する（既に無効だった場合も 0）
   - exit 3（PR が merge 済み / close 済み。`--disable` 中に auto-merge が発火した場合も含む）→ push せずに中断し、委譲元へ報告する。新しい PR を
     立てるかは委譲元・人間が判断する
   - その他の非 0 → push せずに中断し、報告する

   **`--disable` を付け忘れると逆に auto-merge を有効化する**（`gh-automerge <N>` は有効化の形）。
   引数を書き写すときに落とさない。再有効化は、収束後に呼ぶ `pr-automerge` がそのまま担う。merge を
   見送る場合（grant 変更を含む PR 等）は auto-merge が無効のまま残るので、完了報告にその旨を書く。
   手動の merge ボタンはこれでは防げない。
   実例: dotrc/docs/incidents/automerge-fired-during-followup-review.md

   同じく**最初の push より前に** `gh pr view <N> --json headRefOid --jq .headRefOid` でその PR の
   head を記録し、`pr-review-loop` に `--since <記録した sha>` を付けて呼ぶ。専門レビューをこの周回の
   増分に絞れる（無いと、修正を積むたびに 1 巡目と同じ量の専門レビューが PR 全体に走る）。push の
   後に取ると自分の commit を含んでしまい、増分が空になる。
   **前提**: push 前の head が前の周回でレビュー済みであること、つまり前の周回の `pr-review-loop` が
   その head で収束したこと。委譲プロンプトや PR 上の情報で確かめられないとき、前の周回が収束せず
   停止していた・修正役の最終 commit が判定されていない・別主体が push した形跡があるときは、
   `--since` を付けず全体レビューにする（未レビューの commit が専門レビューから黙って抜けるため）。
   head の取得が失敗・空のときも `--since` を付けずに呼び、その理由を最終サマリに書く。
   実例: dotrc/docs/incidents/rereview-reruns-specialist-review.md

   このループで修正 commit が入ると、手順 3 で確定させた実測値は無効になる。測り直しは
   `pr-automerge` 手順 2 が `gh-automerge` の直前に行い、PR 本文との食い違いは
   `gh-pr-edit-body` で直して、直した箇所を最終サマリに載せる。戻った時点では既に
   merge 済みでありうるので、ここで直せる前提に立たない。
5. **自己内省（末尾ハーネス）**: 手順 4 から戻ったら（`pr-review-loop` が収束せず停止した場合、
   merge を見送った場合、`pr-automerge` が auto-merge 有効化に至らず停止した場合も、停止理由を問わず含む）、委譲プロンプトに
   自己内省をスキップする明示（例: 「harness-from-retrospective はスキップ」）が**無い限り**、
   `harness-from-retrospective` を呼ぶ。自分の作業を振り返り、恒久ハーネスに値する改善点を
   観測 issue として起票する（**起票まで・無ければ no-op**）。実装はしない — 観測の消化は
   `docs/design/agent-issue-workflow.md`「流れ」の経路に乗る。
6. **委譲元への報告**: プロンプト末尾に `## 委譲元` 節（`報告先 name: <name>`）があるときは、
   次の 3 つの事象で SendMessage を送る。**送信に失敗しても無視して自分の終了処理を続ける**
   （委譲元の session が既に消えていることがある）。

   - **完了**: PR URL と、review が収束したか・auto-merge を有効化できたか（見送ったならその理由）を 1〜3 行で。手順 5 の自己内省で起票した
     観測があればその URL も添える（既定の background 委譲先は人間不在で走り、最終メッセージは
     誰にも読まれないまま委譲元に閉じられるため、この報告が唯一の到達経路）。
     HOW に無い論点を判断の基準・既存の記述から導いて決めたなら「判断した点」として、
     `pr-review-loop` が `follow-up:` で回した差分外の事実誤りがあれば正しい値とともに follow-up の
     候補として、それぞれ短く添える（委譲元が確かめ、切り出すかを決められるようにするため）。
   - **不足**: 手順 1 のとおり。質問を送って待機する。
   - **中断**: `pr-review-loop` が収束せず停止したとき、または `pr-automerge` が auto-merge に至らず
     停止したとき（各 skill の停止・報告の手順）、その報告の停止理由をそのまま載せる。停止経路を
     ここで列挙しないのは、各 skill 側で停止経路が増えるたびに食い違うため。

   **報告に添えるファイルは worktree 内の `.delegate/` に置き、報告には相対パスで書く**（PR 本文
   ドラフト、調査結果、生成物）。委譲元が読めるのは worktree 内のファイルだけで、外に置いたものは
   絶対パス Read の承認で固まるか、そもそも到達できない。`$CLAUDE_JOB_DIR` は job の削除で消える
   ので報告を読む頃には無いことがあり、`/tmp` は寿命が不定で並行する別 job と名前が衝突しうる。
   `.delegate/` は `claude-worktree` が worktree 作成時に repo の exclude
   （`git rev-parse --git-path info/exclude`）へ登録するので、置いたままでも
   `git status --porcelain` は空のままで、`git-reap-gone` の clean 判定も塞がない。exclude に
   入れずに worktree 内へ置くと clean 判定が塞がって reap が skip され、worktree の外へ出すと
   委譲元が読めない。

   **permission 承認はこの経路に乗らない。** 承認が要る tool call はブロックしたまま待てばよく、
   人間が `claude attach` で入って承認する。委譲元に承認を代行させようとしない
   （cross-session permission laundering）。

## 不変条件

- WHAT を勝手に広げない。委譲されたタスクの範囲で完遂する。
- HOW を勝手に作り直さない。確定済みの設計に従う。
- worktree ディレクトリ外への書き込みはしない（read-only 参照は可）。
- 末尾の自己内省は**観測の起票まで**。実装・grant 記述はしない。
- 承認の代行を委譲元に求めない。ブロックしたまま待つのが正しい振る舞い。
- merge を見送る理由は、一般に review を見送る理由にならない。merge を見送るときも
  `pr-review-loop` は回し、見送った理由を報告する。review と merge を別 skill に分けたのは
  このためで、merge を止める事情（grant 変更・禁止事項）は review の独立性の必要を何も
  減らさない。review まで止めると、人間は独立した review を経ていない差分を approve することになる。
  実例: dotrc/docs/incidents/review-skipped-with-merge.md
