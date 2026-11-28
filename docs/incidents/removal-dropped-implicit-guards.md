# 削除・置き換え・縮約で、旧側が暗黙に担っていた保証が黙って落ちた

## 経緯

別々の委譲作業で、同じ形の欠落が 7 回起きた。どれも書いた本人は気づかず、独立レビューで
初めて見つかった（委譲先の内省から。各作業で実行したコマンドと出力は記録されていない）。

コード・設定の削除と置き換え:

- シェルのコマンド文字列を字句解析する hook を、素朴な分割と正規表現に置き換えた。旧実装は
  単語を組み立てる過程で quote を剥がしており、後段の判定は quote の無い値を前提にしていた。
  新実装は一方の引数にだけ quote 除去を足し、判定対象の ref 引数には足さなかったので、quote
  した ref が解決失敗として素通しになり、deny すべき操作が通った。書き手は新しい検出部の
  分岐を 1 つずつ壊す変異テストで全件捕捉を確かめていた
- 設定の解決を session ごとに行う仕組みを削除した。削除したコードのコメントは「これが無いと
  別の場所で resume して空 session が開く」等の失敗モードを述べていたが、計画が削除範囲だけを
  指定していたので、代替のガードも許容の明示も無いまま落ちた。全 caller が既定値だけを渡す
  ようになった引数も残った
- 機能を撤去する際、機微な中身を持つ gitignore 済みファイルの ignore 行まで消した。旧手順で
  作られたファイルが他ホストに残っていれば、untracked として現れ public repo へ commit されうる（推定。再現はしていない）
- `git stash` の保存先を per-worktree ref（`refs/worktree/stash`）で代替する wrapper を作った。
  `refs/stash` が受けている reflog 期限切れの特別扱いが移らず、worktree 削除で ref ごと消える
  ことにも気づかなかった

規範文書の縮約:

- 常時ロードの rule を縮めて、「人が設定する手順」の節を doc へ移した。その節に agent 向けの
  行動規範（env で渡した値は wrapper が捨てる等）が混ざっており、rule から落ちた
- rule を原則だけに圧縮した際、不在確認の免除条件と、移した細則への順序付きの誘導が要約で
  落ちた。規範が旧版より厳しくなった
- 独立した節を箇条書きのトリガーへ統合した際、節末の規範文が持っていた発火条件の限定が
  落ちた。箇条書きの項目は単独で発火するので、規範が広がった

共通するのは、旧側が暗黙に担っていた保証が削除の差分にも新しい側の差分にも欠落として現れず、
新しい側への検証（変異テスト・読み直し）では原理的に見えないことである。

## 観測

この doc の作成時に、`refs/stash` の特別扱いを使い捨て repo で確かめた（git 2.56.1）。
user・system の git 設定を外し（`GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1`）、
`GIT_COMMITTER_DATE='2020-01-01 00:00:00 +0000'`・`2020-01-02 ...` を付けて `git stash push` で
stash を 2 件作った。その reflog（`.git/logs/refs/stash`）を `.git/logs/refs/worktree/stash` に
コピーして `refs/worktree/stash` 側にも同じ entry を作り（`git update-ref --create-reflog
refs/worktree/stash <stash の commit>` で ref を作ってから上書き）、既定設定で期限切れを流した:

```
$ git stash list | wc -l; git reflog show refs/worktree/stash | wc -l
2
2
$ git reflog expire --all
$ git stash list | wc -l; git reflog show refs/worktree/stash | wc -l
2
0
```

`refs/stash` の entry は残り、自前 ref の entry は既定の期限（`gc.reflogExpire` 等）で消えた。
man の `gc.reflogExpireUnreachable` 等の項には `refs/stash` の特別扱いが書かれておらず、
設定値を読むだけでは分からない。git のソース（`reflog.c` の
`reflog_expire_options_set_refname()`）では、パターン別の設定が一致しなければ `refs/stash`
だけ期限切れの対象外になる（`gc.<pattern>.reflogExpire` 等で明示すれば従う）。

`refs/worktree/*` が worktree ごとに置かれ共有されないことは `git-worktree(1)` の「Refs」節に
ある。linked worktree に作った ref は、`git worktree remove` で警告無しに消える。
`git worktree add ../w2 -b w2` で worktree を作ってから確かめた:

```
$ git -C ../w2 update-ref --create-reflog refs/worktree/stash HEAD
$ git rev-parse --verify -q worktrees/w2/refs/worktree/stash
c0fd676afd7576aedce5e8a0e8e98de44a6263aa
$ git worktree remove ../w2
$ git rev-parse --verify -q worktrees/w2/refs/worktree/stash; echo "exit=$?"
exit=1
```

## 直し方

書き換える前に旧側の保証を列挙し、項目ごとに「新しい形でも成り立つ／代わりのガードを置く／
許容を PR 本文に明記する」を決めてから消す。実装の置き換えでは旧実装の入力を新実装に流して
比べる対照を取り、規範文書では旧版の条件節を新版と突き合わせる。

## 反映先

- `dot/claude/rules/removal-inventory.md`（全体）
