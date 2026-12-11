# repo をまたいだ委譲で、委譲先が別 repo の session の子になった

## 経緯

dotrc 以外の repo の session で `harness-from-feedback` を使い、配置先をグローバル（dotrc）と
判定した。当時の手順 5 は、グローバルの経路として `agent-worktree --global` で dotrc の worktree に
委譲先を起動する形だった。`agent-worktree` は cwd や `--global` に関係なく、自分を起動した
session を委譲元として解決し、プロンプト末尾の `## 委譲元` 節と agent-queue の親子 link を付ける。
そのため dotrc の作業をする委譲先が、他 repo の session の子になった。

その結果、委譲先の完了報告は他 repo の session に届き、dotrc の PR の後追い（merge 待ち・
`agent-stop-bg`・`git-reap-gone` による後片付け）がその session の責務として残った。
`delegate-to-worktree` 手順 6 の後片付けは cwd がブランチの repo でないと実行できず、ユーザーへの
案内に落ちる。どの session が何を抱えているかを repo 単位で追えなくなり、ユーザーから
repo をまたぐ親子関係は管理しづらいので避けたいと指摘された。

## 観測

委譲元の解決は `bin/agent-worktree` の `resolve_delegator` が行う。自プロセスの祖先を辿り、
`claude agents --json` に載る session の pid と一致したものを委譲元にする。cwd も、worktree の
基準 repo を切り替える `--global` も参照しない。

```
git show 5ec4664:bin/agent-worktree | rg -n 'resolve_delegator|anchor_global'
```

出力（5ec4664 時点）:

```
170:anchor_global=0
206:    --global) anchor_global=1; shift ;;
212:      anchor_global=1; shift ;;
268:if [ "$anchor_global" = 1 ]; then
616:resolve_delegator() {
650:  resolve_delegator
```

`anchor_global` は worktree を作る repo の決定にだけ使われ、`resolve_delegator` の呼び出しは
これと独立に行われる。したがって `--global` で dotrc に worktree を作っても、委譲元は起動した
他 repo の session になる（この挙動は上のコード読みと実際に起きた報告の届き先による。`--global` の
有無で委譲元が変わらないことを別途再現はしていない）。

## 直し方

子として委譲するのは同じ repo の中だけにし、repo をまたぐなら `agent-spinoff --global` で独立
root の session に切り出す一般則にした。他 repo の session は `harness-from-feedback` の言語化と
配置判断、HOW の素案までを handoff にまとめて渡して終わり、HOW の確定と委譲は dotrc 側の session が
担う。`agent-worktree --global` の廃止は別の変更で行う。

## 反映先

- `dot/claude/skills/spin-off-session/SKILL.md`「振り分け」（一般則と理由の正典）・手順 3
- `dot/claude/skills/harness-from-feedback/SKILL.md` 不変条件・手順 5〜7
- `dot/claude/skills/delegate-to-worktree/SKILL.md` 手順 6・「`agent-worktree` の使い方」
- `dot/claude/rules/session-scope.md` 冒頭の dotrc harness の項
