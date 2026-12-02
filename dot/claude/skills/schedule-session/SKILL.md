---
name: schedule-session
description: このマシン上で claude の session を指定時刻（または一定時間後）にローカルで一度だけ起動したいとき、仕込んだ時刻起動を確認・取り消したいときに使う。「X 時にこの確認を走らせて」「1 時間後に起動して」「明日の朝この作業を委譲して」等の依頼で使う。cloud で走らせる定期タスク（built-in の schedule）とは別物。
allowed-tools: Read, Write, Bash(systemctl --user list-timers *), Bash(journalctl --user -u *), Bash(claude agents *)
---

# schedule-session

ローカルの claude session を指定時刻に起動する仕込みを、`claude-schedule` で一定の形にする。

## 形を選ぶ

| 形 | 起動されるもの | 選ぶとき |
|---|---|---|
| spinoff（既定） | `claude-spinoff` で独立 root の interactive session。`--cwd` の repo の main checkout 名の tmux session に window を作る（無ければ detached で作る） | 基本はこれ。人が後から window に入って様子を見る |
| `--delegate` | `claude-worktree` の background 経路（`claude --bg`）で、仕込んだ session の子として worktree に委譲先を起こす | 完了報告を仕込んだ session（親）へ届けたいときだけ |

spinoff は人が同席する前提の interactive session（permission mode `auto`）である。承認待ちで
止まったら、window に入って答える。

`--delegate` の限界:

- 起動時刻に親 session が生きていなければ、完了報告は届かない（親は仕込んだ時点で解決して固定する）
- worktree と branch ができる。後片付けは `git-reap-gone`
- 素の shell から叩いた等で親を解決できなければ、または `claude agents --json` の照会自体が失敗すれば、
  仕込みは拒否される（メッセージにどちらかが出る）
- 仕込み時に `<repo>/.worktrees/<name>` が既にある、または `--branch` が他の worktree で checkout 中なら
  拒否される（発火時の失敗は誰にも見えないため）。ただし発火時までに状況が変わりうるので、発火時に
  同じ衝突が起きれば `claude-worktree` が既存 dir を reuse したり branch の checkout で失敗したりする
- 呼び出し側 shell の env は発火時の job に届かない。届くのは user manager の env と `--setenv` の
  PATH / HOME / CLAUDE_CONFIG_DIR（daemon を起こした発火では、その worktree の mise env も）である。
  発火時に daemon が止まっていると、daemon がその env で常駐し、以後の全 `claude --bg` 委譲先が継ぐ。
  daemon を再起動するまで続く（再現していない点は `docs/incidents/scheduled-bg-killed-with-unit-cgroup.md`）

## 仕込む

1. 起動する session に渡す prompt を一時ファイルに書く（Write ツール。置き場所は job の tmp や
   scratchpad 等の作業用ディレクトリ）。起動時の session は会話履歴を持たないので、prompt は
   自己完結させる。
2. `claude-schedule` を呼ぶ。`claude-schedule` は allowlist に載せていないので、既定の mode では承認
   プロンプトを経る（`auto` 等では classifier の判定になり、出ないこともある）。permission の照合を
   受けるのはこの呼び出しだけで、中の systemd-run は照合されない。

```
claude-schedule --name <name> --at <when> --cwd <dir> --prompt-file <path> [--model <alias>] [--delegate --branch <branch>]
```

- `--name`: `[A-Za-z0-9][A-Za-z0-9_-]*`。unit 名・ファイル名を兼ね、`--delegate` では worktree 名にもなる。
  同名の timer / service が load 済みなら拒否される
- `--at`: 単発の日時のみ。`now+30min` のような単位付きの遅延（`now+30` のような単位無しは拒否）か、
  `"2026-12-03 10:00"`（`:SS` 可）のような未来の絶対日時。絶対日時は systemd の user manager の
  タイムゾーン（システム既定）で解釈され、呼び出し側の `TZ` は無視される。`10:00` や `daily` のような
  繰り返しの式は拒否される（同じ prompt が毎日起動し続けるため）。timer は `AccuracySec=1s` なので
  発火の誤差は 1 秒ほど
- `--cwd`: 起動の起点のディレクトリ。git checkout の中であること。spinoff はこの repo の main checkout 名の
  tmux session に window を作り、`--delegate` はこの repo に worktree を作る
- `--model`: 既定 `opus`
- `--branch`: `--delegate` の worktree の branch（`--delegate` では必須、それ以外では拒否）

prompt は先頭が `-` でなく 100000 bytes 以下であること（claude へ 1 引数で渡るため）。
`~/.local/share/claude-scheduled/<name>.prompt.<乱数>` へコピーされる（実行 script は
`<name>.run.<乱数>`。登録ごとに別ファイルになる）ので、一時ファイルは呼んだ後に消してよい。
登録後に `systemctl --user list-timers <name>.timer` の出力が表示されるが表示用で、成否は終了コードで
判断する。終了コード 2 は「登録を確定できない」で、発火済みかもしれない（systemd-run が失敗しても
unit が load 済み、または照会できないときも 2 で、生成ファイルは残る）。再登録の前に下の「確認と取り消し」
で確かめる（二重起動になりうる）。3 は systemd-run が失敗し、どちらの unit も無い場合で、生成ファイルは消える。

生成ファイル `<name>.prompt.*` / `<name>.run.*` は発火後も残り、`claude-schedule` は片付けない。prompt の
コピーを含むので、消すのは利用者である。発火済みかは、`systemctl --user list-timers` に timer が無く、
`journalctl --user -u <name>.service` に起動の記録があることで確かめてから消す。

transient unit は再起動で消え、linger が無効なら logout でも消える。仕込む時刻まで居続けるかは
`loginctl show-user "$(id -un)" -p Linger --value` で確かめる。

**systemd-run を直接組み立てない。** 起動側は常駐の server を自分で起こすことがあり、それは
unit の cgroup に入る（`claude --bg` は bg daemon を、`claude-spinoff` は tmux server を、それぞれ
動いていなければ起こす）。起動側が即座に戻ると、既定の `KillMode=control-group` では systemd が
cgroup に残った server ごと session を kill する。server が既に動いていれば起きないので、手で組んだ
unit は試験では通って本番で落ちうる。`claude-schedule` は `KillMode=process` を常に付ける。

## 確認と取り消し

```
systemctl --user list-timers <name>.timer   # 仕込まれているか・次の発火時刻
systemctl --user stop <name>.timer          # 発火前に取り消す
systemctl --user reset-failed <name>.service  # 発火後に failed で残り、同名で再登録できないとき
```

stop しても `<name>.prompt.*` と `<name>.run.*` は残る。発火しないことを確かめてから消してよい。
発火後に daemon / tmux server が service の cgroup に残ると、service が load されたまま同名の再登録が
塞がりうる（`docs/incidents/scheduled-bg-killed-with-unit-cgroup.md`）。そのときは別の `--name` を使い、`<name>.service` を stop しない（cgroup に残った
daemon / tmux server とその session まで止まりうる）。再登録前に `journalctl --user -u <name>.service` / `systemctl --user status <name>` で発火済みか
確かめること。

## 起動結果を確かめる

発火時の失敗（prompt コピーの消失・`--cwd` の消失・起動側が非 0 で終わった等）は誰にも通知されず、
service の failed 状態と journal にだけ残る。tmux に window が無いことからは、発火しなかったのか
起動に失敗したのかが分からない。`systemctl --user --failed` / `systemctl --user status <name>.service` /
`journalctl --user -u <name>.service` で区別する。

```
journalctl --user -u <name>.service         # 起動側の出力（spinoff は window / attach 行、--delegate は session 行）
claude agents                               # session が一覧に居るか
```

`--delegate` では、親との紐付けの失敗（`claude-worktree` の `delegation link not recorded`）も journal にしか
出ない。`journalctl --user -u <name>.service` にこの行が無いことも確かめる（あれば完了報告が親へ届かない
可能性がある）。

spinoff は journal の `attach` 行の先（`tmux attach -t <pane>`）で window に入れる。

`--delegate` で spawn 後に落ちていないかは `${CLAUDE_CONFIG_DIR:-~/.claude}/jobs/<id>/state.json` の
`state` で見る（`failed` かつ detail が `starting…` なら起動途中で失敗している。kill かどうかは
service の journal と daemon.log を発火時刻・`<id>` で突き合わせて確かめる）。`<id>` は journal の
`session` 行から取る。
