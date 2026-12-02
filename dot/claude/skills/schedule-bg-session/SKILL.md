---
name: schedule-bg-session
description: このマシン上で `claude --bg` の session を指定時刻（または一定時間後）に起動したいときに使う。systemd user timer を `claude-schedule-bg` で仕込み、確認・取り消し・起動結果の確かめ方を示す。「X 時にこの確認を走らせて」「1 時間後に bg で起動して」等の依頼で使う。cloud で走らせる定期タスク（built-in の schedule）とは別物。
allowed-tools: Read, Write, Bash(systemctl --user list-timers *), Bash(journalctl --user -u *), Bash(claude agents *)
---

# schedule-bg-session

ローカルの `claude --bg` を指定時刻に起動する仕込みを、`claude-schedule-bg` で一定の形にする。

## 仕込む

1. 起動する session に渡す prompt を一時ファイルに書く（Write ツール。置き場所は job の tmp や
   scratchpad 等の作業用ディレクトリ）。起動時の session は会話履歴を持たないので、prompt は
   自己完結させる。
2. `claude-schedule-bg` を呼ぶ。systemd-run を伴うので承認プロンプトが出る（allowlist には
   入れていない）。

```
claude-schedule-bg --name <name> --at <when> --cwd <dir> --prompt-file <path> [--model <alias>]
```

- `--name`: `[A-Za-z0-9_-]+`。unit 名・session 名・ファイル名を兼ねる。同名の timer / service が
  load 済みなら拒否される
- `--at`: `now+30min` のような遅延か、`"2026-12-03 10:00"` のような OnCalendar 式
- `--cwd`: session を起動するディレクトリ
- `--model`: 既定 `opus`

prompt は `~/.local/share/claude-scheduled/<name>.prompt.md` へコピーされるので、一時ファイルは
呼んだ後に消してよい。成功すると `systemctl --user list-timers <name>.timer` の出力が表示される。

**systemd-run を直接組み立てない。** `claude --bg` は bg daemon が止まっていると自分で起動し、
その daemon は unit の cgroup に入る。`claude --bg` が即座に戻ると、既定の
`KillMode=control-group` では systemd が cgroup に残った daemon と job を kill し、job は
「starting…」のまま failed になる。daemon が既に動いていれば起きないので、手で組んだ unit は
試験では通って本番で落ちうる。`claude-schedule-bg` は `KillMode=process` を常に付ける。

## 確認と取り消し

```
systemctl --user list-timers <name>.timer   # 仕込まれているか・次の発火時刻
systemctl --user stop <name>.timer          # 発火前に取り消す
```

## 起動結果を確かめる

```
journalctl --user -u <name>.service         # "backgrounded · <id> · <name>" が出ていれば spawn 済み
claude agents                               # session が一覧に居るか
```

spawn 後に落ちていないかは `~/.claude/jobs/<id>/state.json` の `state` で見る（`failed` かつ
detail が `starting…` なら起動直後に kill されている）。`<id>` は journal の行から取る。
