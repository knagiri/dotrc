# review の流れの設計判断

実装した変更を独立にレビューし、PR を経て merge するまでの流れについて、設計判断とその理由を記録する。
手順の正典は各 skill の `SKILL.md` と指示書、判定と記録の契約の正典は各 script のヘッダにある。

```
実装 → 専門レビュー → local-review-loop → PR 作成（review-push）→ pr-bot-review → pr-automerge
```

| 段 | 担当 | 判定・記録をする script |
|---|---|---|
| 専門レビュー | `implement-and-review` | `bin/review-specialist` |
| 差分のレビューと修正 | `local-review-loop` | `bin/review-local-state` |
| push | `implement-and-review` / `my-create-pr` / `pr-bot-review` | `bin/review-push` |
| CI と bot の review への対応 | `pr-bot-review` | `bin/review-pr-state`、`bin/review-dispose` |
| merge 前の照合と auto-merge の設定 | `pr-automerge` | `bin/review-merge-check`、`bin/gh-automerge` |

## レビューを PR 作成の前に置く

レビュー役と修正役の繰り返しは、PR を作る前にローカルの差分で行う。修正のたびに push すると、そのたびに bot の
review と CI が走り、その完了を待つ時間が積み重なる。bot も、直す前のコードと直した後のコードを 2 度見ることに
なる。代わりに、PR 作成とレビューは並行できず、レビュー中は人から進み具合が見えない。

merge 前の照合は、PR の今の head と base が、独立したレビューを経て収束した head と base に一致することを求める。
レビューの後に足した commit（hook に止められて直した commit や、conflict を解消する merge を含む）は、もう一度
`local-review-loop` を通さない限り merge へ進まない。収束の記録より後に、PR の author 以外の review やコメント
（行コメントの無い approve は除く）が届いていないこと（`last_seen`）も求める。

人が書き込んだ未解決の thread が残っている PR は、`pr-bot-review` が停止し、merge 前の照合も通さない。bot の指摘と
違い、人の指摘は一覧に載せて仕分けず、人の返答を待つ。`last_seen` だけでは、収束の記録より前に付いた人の thread が
記録の値に含まれて照合を通る。thread にならない人の review やコメント（approve に添えた本文等）では止めない。
`gh-list-threads` は先頭 100 件の thread と、各 thread の先頭 30 件のコメントしか返さない。コメントが 30 件以上の
未解決 thread は人の thread として数え、thread が 100 件以上なら全件を読めないこと自体で止める。人の指摘が
読まれないまま merge されるのを防ぐため、読めない分は止める側に倒す。

review と merge は別の skill に分ける。grant の変更を含む PR のように merge を見送る理由があっても、review は
必要だからである。

実例: `docs/incidents/review-skipped-with-merge.md`

## 答えが決まる処理は script に置く

続けるか止めるかの判定、回数の上限、直す対象の絞り込み、記録の照合は、入力が決まれば答えが決まる。文章の指示に
すると、agent が読み落としたり解釈が揺れたりするので、script に置いてテストで確かめる。agent に残すのは、指摘の
仕分け・修正・conflict の解消・専門レビューの観点の選択と、subagent の起動である。

収束の記録も script が git dir に書き、次の段の script が直接読む。agent が値を書き写して渡すと、写し間違いが
起きるうえ、PR 上の第三者のテキストに同じ形の行があれば照合を通りうる。

## 指摘を 1 つの一覧で持つ

専門レビュー・レビュー役・bot・CI の指摘は、状態を持つ 1 つの一覧に載せ、レビュー 1 回の入力と出力を同じ形に
する。却下した指摘、人間の判断を待つ指摘、過去の修正指示を別々の記録にすると、記録同士が食い違ったときの照合
規則が要る。状態ごとの更新規則は `bin/lib/review-list.sh` が持つ。

- 人間の判断を待つ項目は、解消の根拠が書かれたときだけ別の状態へ移る。会話履歴の無いレビュー役が前回の項目に
  触れなかっただけで消えると、未決のまま merge に進むためである
- 却下した項目は蒸し返さない。同じ却下が繰り返されると、回数の上限だけが減る
- bot の項目は本文を持たない。第三者のテキストを subagent の prompt に埋め込まないためで、本文はレビュー役が
  自分で読む

実例: `docs/incidents/review-loop-blocker-dropped-between-rounds.md`、
`docs/incidents/bot-review-findings-left-unhandled.md`

## subagent の指示書を別ファイルに置く

レビュー役と修正役の指示書は `SKILL.md` に同梱せず、skill ディレクトリ内の別ファイルに置く。親の session は、
指示書と入力ファイルを `Read` させる指示だけを渡す。

- `SKILL.md` に同梱すると、親の session が skill を読み込んだ時点で context が膨らみ、以降の全リクエストに乗る。
  subagent を起動するたびに本文を書き写す output token も要る
- 専用の agent 定義（`dot/claude/agents/`）へ移すと、この skill でしか使わない部品が全 session の agent 一覧に載る
- `reviewer-prompt.md` は PR の有無によらず使う本体で、PR でだけ要る節は `pr-bot-review` の
  `reviewer-prompt-pr.md` に分ける。丸ごと 2 本にすると、片方だけ直されて食い違う

実例: `docs/incidents/claude-usage-limit-token-surge.md`

## 専門レビューとレビュー役の分担

専門レビューは、`pr-review-toolkit` の 4 観点（`pr-test-analyzer` / `silent-failure-hunter` /
`type-design-analyzer` / `comment-analyzer`）のうち差分に該当するものだけを、実装の後に 1 回だけ回す。

- 繰り返しの中に置かないのは、費用が大きいためである。conflict の解消や bot の指摘への修正のような小さな差分で
  `local-review-loop` を呼び直しても、専門レビューは走らない
- `code-reviewer` は選ばない。その汎用の観点はレビュー役の指示書が持ち、両方を回すと同じ差分を 2 度読む。
  レビュー役と兼用もしない。その定義は確信度の高い指摘だけを報告させるので、次の節の方針と食い違う
- `comment-analyzer` は、実装の変更に伴うコメント・docstring と、まとまった解説コメントに絞る。コメントや doc の
  追加すべてを条件にすると、大半の変更で起動してしまう

## 見つけた指摘をすべて一覧に載せる

レビュー役は、軽微でも確信が低くても指摘を一覧に載せ、その後で仕分ける。重大なものだけを報告させると、見つけた
指摘が記録に残らないまま消える。

仕分けの軸は、妥当か・担当内か・人間の判断が要るかである。重大度を理由に見送らせない。却下した指摘は merge を
止めず、merge の前に読み直す工程も無いので、見送った妥当な指摘は直されないまま merge される。

例外は、レビュー 3 回目以降と、PR へ修正や base の取り込みを push した後の絞り込みである。correctness と安全性の指摘だけを直す対象に
する。記述の精度のような軸には終わりが無く、指摘が尽きることを収束の条件にできない。

担当領域は、触ってよいファイルの一覧ではなく、仕分けに使う情報として渡す。

- 差分が作り込んだ欠陥は、どのファイルにあっても担当内である
- 差分の外でも、正解が一意に決まる事実の誤りは直す。人へ回しても「直して」以外の判断が無いためである
- doc が成果物の変更では、記述を直すことが担当そのものである
- 答えを選ぶ必要がある指摘は、判断の基準や既存の記述から一意に決まるなら直し、決まらないものだけを人へ返す

実例: `docs/incidents/review-judge-gates-valid-findings.md`、
`docs/incidents/review-fix-scope-beyond-delegation.md`、`docs/incidents/review-doc-pr-scope-misjudged.md`、
`docs/incidents/delegate-escalates-derivable-decisions.md`

## 過去の修正指示を次のレビュー役が確かめ直す

修正した項目には修正指示の全文を残し、次のレビュー役が差分全体を読み直しながら、その前提を一次情報で確かめる。
流れ自身が出した修正指示の条件が誤っていても、直前の小さな差分だけを見ていると気づけないためである。

収束の直前に検証専用のレビューを別に起動する形は採らない。次のレビュー役も会話履歴の無い subagent なので独立性は
同じで、別に起動すると同じ commit を 2 度続けてレビューすることになる。

実例: `docs/incidents/review-loop-own-fix-unverified.md`

## レビュー役にコードを変更させない制約は指示書に置く

tool の制限では担保しない。

- レビュー役は `git diff` や `gh-pr-comments` を実行するので `Bash` が要り、`Bash` がある限り commit や push に
  届く。`Edit` / `Write` だけを外しても止まらない
- レビュー役と修正役は同じ種類の subagent として起動されるので、hook からは見分けられない

レビュー役の実行中に HEAD が動いたときは、`bin/review-local-state` がその回を収束にせず、次のレビューで確かめさせる。
