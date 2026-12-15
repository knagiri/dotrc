# ツール設定の共通 / マシン固有の分離

ツール自身が書き換える設定ファイルやホスト固有値を含む設定ファイルを、tracked の共通設定と untracked のマシン固有設定へ分ける。節ごとに役割を分け、要求・方向の決定・振る舞い・仕組みの順に書く。

## 要求

dotrc は設定ファイルを symlink でホームディレクトリへ展開している。ツールが自分の設定ファイルへ書き込む（承認したコマンドの allow 追加、UI での設定変更など）と、その値は symlink を経由して public repo の tracked ファイルに入る。ホスト固有値（署名鍵など）も、置き場が tracked ファイルしか無ければ同じ形で入る。逆に、symlink を張り直すと実ファイル化していた live の書き込みが消える。

成功条件は次のとおり。

- ツールの書き込みとホスト固有値が tracked ファイルに入らない。
- 共通設定の変更が、マシン固有の値を消さずに各マシンへ届く。
- ツールが書いた値は、書いたマシンで効き続ける。

目標にしないことは次のとおり。

- 共通の項目をマシン単位で消すこと。共通にある値はどのマシンでも効く前提を置く。
- agy の worktree ごとの trust 承認の扱い。これは別件で扱う。

次の状態は、上の条件を満たしていても失敗とみなす。

- 共通の `deny` や hook が欠けたまま、ツールが動いている。
- 委譲 worktree のレビュー前の設定が `$HOME` へ展開される。
- 共通の値が overlay に吸い込まれ、共通側の変更に追従しなくなる。

## 方向の決定

### 共通の型

tracked ファイルには全マシン共通の値だけを置く。マシン固有値とツールの書き込み先は untracked で、checkout の外に置く。dotrc 固有の置き場は既存の `${XDG_CONFIG_HOME:-$HOME/.config}/dotrc/` に揃える（`docs/design/dotrc-machine-config.md`）。

共通とマシン固有の重ね方は、ツールに個人用の layering の仕組みがあればそれを使う（ツール側 layering）。無ければ、同期の処理が共通と overlay を合成した実ファイルを書き出す（deploy 側合成）。

| ツール | 戦略 |
|---|---|
| git | ツール側 layering |
| Claude Code | deploy 側合成 |
| agy | deploy 側合成 |

各対象の共通・overlay・live・状態の配置は `bin/dotrc-settings-sync` のヘッダを正とする。

### git: `~/.gitconfig` を使い、`[include]` は使わない

git は `$XDG_CONFIG_HOME/git/config` に続けて `~/.gitconfig` を読み、単一値の設定では後に読んだ `~/.gitconfig` が勝つ。さらに `~/.gitconfig` が実在すると、`git config --global` の書き込み先も `~/.gitconfig` になる。ツールの書き込みが tracked の `dot/git/config` へ落ちなくなるので、この二層読み込みを採る。`[include]` でローカルファイルを読ませる案は、読み込みは分けられても `git config --global` の書き込み先が tracked 側に残るため採らない。

ホスト固有の `user.signingkey` などは `~/.gitconfig` に置く。`dot/git/config` は `commit.gpgsign = true` と `gpg.format = ssh` を持つので、各マシンの `~/.gitconfig` に `user.signingkey` があることが前提になる。

### Claude Code と agy: 生成した実ファイルを live にする

Claude Code の `~/.claude/settings.local.json` はホームディレクトリで起動したときにしか読まれず、`autoMode` のような設定は `~/.claude/settings.json` などに置いたときしか効かない。ツール側 layering では足りないので、live を実ファイルにし、共通と overlay を合成して書き出す。agy も同じ形にする。

live を symlink のまま残し、ローカル分を wrapper の `--settings` で渡す案は採らない。wrapper を通らない起動ではローカル分が抜け、ツールの書き込みが tracked へ入る問題も解けないため。逆に、共通を wrapper で渡して live をローカル専用にする案も、wrapper を通らない起動で共通の `deny` や hook が抜けるので採らない。

### 差分の表現: 加算だけの overlay

overlay は、共通に対して要素を足すか、スカラーを上書きするだけにする。共通の項目を消す表現は持たない（目標にしないこととして要求で外している）。

JSON Merge Patch（RFC 7396）は配列を丸ごと置き換えるので、配列に 1 要素足すにも overlay に共通の配列を写すことになる。写した配列が共通側の変更を覆い隠すため採らない。JSON Patch（RFC 6902）は配列の添字で操作を指すので、共通の配列が変わると壊れるため採らない。chezmoi の `modify_` スクリプトは合成の仕組みとしては近いが、ツールが live に書いた変更を元へ取り込む仕組みを持たず、その変更は次の適用で失われる。chezmoi を導入すること自体もこの用途には過大なので採らない。

### 同期の契機: deploy と post-merge

同期は `deploy.sh`（初回の移行と手動の同期）と、main working tree の既定ブランチでの `post-merge` から呼ぶ。`dot/git/config` は `pull.rebase = false` なので、通常の pull は fast-forward を含めて `post-merge` を発火させる。

Claude Code の SessionStart hook では同期しない。起動のたびに処理が走る負荷と、複数 session が同時に同期する競合を避けるため。

### 危険な設定は警告にとどめる

overlay がセキュリティ境界を緩める設定（hook の無効化、承認の既定値の変更など）を持っていても、同期は拒まず、合成結果も変えずに警告を出すだけにする。overlay はそのマシン固有の値（ツールが書いた値を含む）であり、同期が捨てると「ツールが書いた値が効き続ける」という要求を満たさない。同期を拒むと、共通の新しい `deny` や hook の反映まで止まる。

## 振る舞い

この節の「外」は、ツールの利用者と、同期を呼ぶ側（`deploy.sh` と `post-merge`）である。

- ツールが書いた値は、live に書かれた時点で効く。次の同期で overlay に移り、以後は共通の変更と合成されて live に残る。
- overlay を手で編集した変更は、次の同期で live に反映される。
- overlay が上書きしているスカラーは、共通側の値が変わっても追従しない。追従に戻すには、ツールの UI で共通と同じ値に戻すか、overlay から該当キーを消して同期する。
- 次のときは警告を stderr に出すが、合成結果は変えない。
  - overlay が、ツールごとに定めた保護キー（セキュリティ境界を緩めうるスカラー）を持っている。
  - overlay が上書きしているスカラーについて、共通側の値が前回の同期から変わった（または追加された）。
  - 共通側でオブジェクトか配列の場所に、overlay が別の型の値を置いている。このときは共通側を保つ。
- live から共通の要素が消えていた、または書き換わっていたときは、異常とみなす。共通の変更は repo の PR からしか入らない前提だからである。それでも同期は止めず、共通から要素を戻して完遂し、書き換え前の live を退避して警告する。live が壊れた JSON のときも、退避して警告し、共通と既存の overlay から作り直す。
- 自動の契機（`post-merge`）は、まだ移行していない対象には触らない。移行は `deploy.sh` からだけ行う。人が見ていないところで、既存の live を作り替えないため。
- 移行で既存の設定から overlay を取り出したときは、結果の overlay を人が確かめられるよう出力する。

CLI のサブコマンド・フラグ・終了コードは `bin/dotrc-settings-sync` のヘッダを正とする。

## 仕組みの設計

### 責務の境界

1 つの対象は、次の 4 つを持つ。

- **共通**: tracked のファイル。repo の PR からだけ変わる。
- **overlay**: untracked のマシン固有分。共通への加算と上書きだけを持つ。
- **live**: ツールが読み書きする実ファイル。同期が `merge(共通, overlay)` を書き出し、ツールがその上に書き込む。
- **状態**: 前回の同期で使った共通（`last_common`）と、前回の同期で書き出した live（`last_generated`）、退避したファイル。同期だけが読み書きする。

状態のファイル名と置き場は `bin/dotrc-settings-sync` のヘッダを正とする。

### 合成の契約

`merge(common, local)` は次の規則で値を合成する。

- オブジェクトは再帰的に合成する。
- 配列は `common` の後に `local` を連結し、値全体の等値で重複を除く。順序は最初の出現で保つ。
- スカラーは `local` が勝つ。ただし `common` 側がオブジェクトか配列の場所では、型の違う `local` を採らず `common` を保つ。共通の `deny` や hook を欠かさないため。

### capture の契約

1 回の同期は、live にあるツールの書き込みを overlay へ移す capture と、`merge(new_common, overlay)` で live を書き直す段を続けて行う。結果は冪等である。

live が `last_generated` とバイト一致していれば、ツールの書き込みは無い。このときは既存の overlay をそのまま使う（fast path）。overlay を手で編集した変更が capture で上書きされないのは、この経路による。

一致しないときだけ、`live − (last_common ∪ new_common)` を新しい overlay にする。減算は次の規則による。

- 共通のどちらにも無いキーは、空の配列やオブジェクトも含めてそのまま残す。
- 共通にあるキーでは、減算の結果が空になったオブジェクトや配列を落とす。
- スカラーは、`last_common` と `new_common` のどちらとも違うときだけ残す。

前回の live との差分を overlay に足し上げる方式は採らない。ツールの UI で既定値に戻した値や、消した要素が overlay に残り続けるため。`new_common` だけでなく `last_common` も引くのは、PR で共通から消した項目が overlay へ漏れ込むのを防ぐため。

### 不変条件

- 同期の後、live には共通の要素がすべてそろっている。
- capture が書いた overlay は、`last_common` と `new_common` のどちらとも同じ値を持たない。
- 共通は、同期の処理を置いた repo の main checkout から読む。呼び出し側の cwd や linked worktree からは読まない。委譲 worktree のレビュー前の設定を `$HOME` へ展開しないため。
- 1 つの対象の状態は 1 組の live にだけ対応する。Claude Code の live は `~/.claude/settings.json` に固定し、`CLAUDE_CONFIG_DIR` は見ない。状態を複数の live で共有すると、capture の差分が壊れるため。

### 書き込みの要件

- live を読むツールに、書き換えの途中の内容を見せない。複数の session が hot-reload で live を読むため、空や途中の JSON を読ませると設定が一時的に抜ける。書き出す前に、単一の JSON オブジェクトであることを確かめる。live のファイルモードは保つ。
- 同じ対象の同期どうしは排他する。`deploy.sh` と `post-merge` が同時に走りうるため。排他のための物は、未移行の判定に使う状態の置き場の外に置く。
- 状態は、live と overlay を書いた後に更新する。先に更新して live の書き込みが失敗すると、`last_common` が live の元になった共通と食い違い、次の capture で共通から消えた項目が overlay へ入るため。
- live を読んでから書き換えるまでの間にツールが書き込むと、その変更を落としうる。書き換えの直前に live が読んだときから変わっていないかを確かめ、変わっていれば capture からやり直す。これは隙間を縮めるだけで、なくしはしない。残る隙間は許容する。
- live が壊れた JSON のときは短く読み直す。直らなければ、原本を状態の置き場へ退避して capture を飛ばし、共通と既存の overlay から作り直す。

### 移行の段階

移行前の live の原本は、状態の置き場へ退避する。そのうえで、live の形に応じて overlay を取り出す。

- live が symlink のとき（退避済みのファイルを移行元に指定したときも同じ）: `移行元 − 今の共通` を overlay にし、symlink を実ファイルへ置き換える。
- live がすでに実ファイルとして分岐しているとき: symlink が切れた時点の古い共通が残っている可能性がある。今の共通だけを引くと、過去に共通から消した項目が overlay へ吸い込まれる。そこで、git の履歴で辿れる共通ファイルの全版と今の共通の和を引く。

移行が済んだかどうかは、状態が初期化されているかで判定する。

### 対象の足し方

ツールを足すときは、まず個人用の layering の仕組みがあるかを確かめ、あればツール側 layering で足す。無ければ deploy 側合成の対象として、共通・overlay・live・状態の置き場と、そのツールの保護キーを定める。合成と capture の規則はツールによらず共通なので、対象ごとに規則を足さない。足したら方向の決定の戦略表に行を足す。
