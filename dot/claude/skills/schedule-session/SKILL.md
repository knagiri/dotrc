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
- 素の shell から叩いた等で親を解決できなければ、仕込みは拒否される

## 仕込む

1. 起動する session に渡す prompt を一時ファイルに書く（Write ツール。置き場所は job の tmp や
   scratchpad 等の作業用ディレクトリ）。起動時の session は会話履歴を持たないので、prompt は
   自己完結させる。
2. `claude-schedule` を呼ぶ。`claude-schedule` は allowlist に入れていないので承認プロンプトが
   出る（permission mode によっては出ないこともある）。permission の照合を受けるのはこの呼び出しだけで、
   中の systemd-run は照合されない。人間ゲートは wrapper を allow しないことで保っている。

```
claude-schedule --name <name> --at <when> --cwd <dir> --prompt-file <path> [--model <alias>] [--delegate --branch <branch>]
```

- `--name`: `[A-Za-z0-9][A-Za-z0-9_-]*`。unit 名・ファイル名を兼ね、`--delegate` では worktree 名にもなる。
  同名の timer / service が load 済みなら拒否される
- `--at`: 単発の日時のみ。`now+30min` のような遅延か、`"2026-12-03 10:00"`（`:SS` 可）のような未来の
  絶対日時。`10:00` や `daily` のような繰り返しの式は拒否される（同じ prompt が毎日起動し続けるため）
- `--cwd`: 起動の起点のディレクトリ。git checkout の中であること
- `--model`: 既定 `opus`
- `--branch`: `--delegate` の worktree の branch（`--delegate` では必須、それ以外では拒否）

prompt は先頭が `-` でなく 100000 bytes 以下であること（claude へ 1 引数で渡るため）。
`~/.local/share/claude-scheduled/<name>.prompt.<乱数>` へコピーされる（実行 script は
`<name>.run.<乱数>`。登録ごとに別ファイルになる）ので、一時ファイルは呼んだ後に消してよい。
成功すると `systemctl --user list-timers <name>.timer` の出力が表示される。終了コード 2 は
「登録を確定できない」で、発火済みかもしれない。再登録の前に下の「確認と取り消し」で確かめる
（二重起動になりうる）。3 は systemd-run 自体の失敗。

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
再登録前に `journalctl --user -u <name>.service` / `systemctl --user status <name>` で発火済みか
確かめること。

## 起動結果を確かめる

```
journalctl --user -u <name>.service         # 起動側の出力（spinoff は window / attach 行、--delegate は session 行）
claude agents                               # session が一覧に居るか
```

spinoff は journal の `attach` 行の先（`tmux attach -t <pane>`）で window に入れる。

`--delegate` で spawn 後に落ちていないかは `${CLAUDE_CONFIG_DIR:-~/.claude}/jobs/<id>/state.json` の
`state` で見る（`failed` かつ detail が `starting…` なら起動途中で失敗している。kill かどうかは
service の journal と daemon.log を発火時刻・`<id>` で突き合わせて確かめる）。`<id>` は journal の
`session` 行から取る。
