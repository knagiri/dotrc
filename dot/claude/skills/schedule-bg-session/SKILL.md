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
2. `claude-schedule-bg` を呼ぶ。`claude-schedule-bg` は allowlist に入れていないので承認プロンプトが
   出る（permission mode によっては出ないこともある）。permission の照合を受けるのはこの呼び出しだけで、
   中の systemd-run は照合されない。人間ゲートは wrapper を allow しないことで保っている。

```
claude-schedule-bg --name <name> --at <when> --cwd <dir> --prompt-file <path> [--model <alias>]
```

- `--name`: `[A-Za-z0-9][A-Za-z0-9_-]*`。unit 名・session 名・ファイル名を兼ねる。同名の timer /
  service が load 済みなら拒否される
- `--at`: 単発の日時のみ。`now+30min` のような遅延か、`"2026-12-03 10:00"`（`:SS` 可）のような未来の
  絶対日時。`10:00` や `daily` のような繰り返しの式は拒否される（同じ prompt が毎日起動し続けるため）
- `--cwd`: session を起動するディレクトリ
- `--model`: 既定 `opus`

prompt は先頭が `-` でなく 100000 bytes 以下であること（claude へ 1 引数で渡るため）。
`~/.local/share/claude-scheduled/<name>.prompt.<乱数>` へコピーされる（実行 script は
`<name>.run.<乱数>`。登録ごとに別ファイルになる）ので、一時ファイルは呼んだ後に消してよい。
成功すると `systemctl --user list-timers <name>.timer` の出力が表示される。終了コード 2 は
「登録を確定できない」で、発火済みかもしれない。再登録の前に下の「確認と取り消し」で確かめる
（二重起動になりうる）。3 は systemd-run 自体の失敗。

transient unit は再起動で消え、linger が無効なら logout でも消える。仕込む時刻まで居続けるかは
`loginctl show-user "$(id -un)" -p Linger --value` で確かめる。

**systemd-run を直接組み立てない。** `claude --bg` は bg daemon が止まっていると自分で起動し、
その daemon は unit の cgroup に入る。`claude --bg` が即座に戻ると、既定の
`KillMode=control-group` では systemd が cgroup に残った daemon と job を kill し、job は
「starting…」のまま failed になる。daemon が既に動いていれば起きないので、手で組んだ unit は
試験では通って本番で落ちうる。`claude-schedule-bg` は `KillMode=process` を常に付ける。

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
journalctl --user -u <name>.service         # "backgrounded · <id> · <name>" が出ていれば spawn 済み
claude agents                               # session が一覧に居るか
```

spawn 後に落ちていないかは `${CLAUDE_CONFIG_DIR:-~/.claude}/jobs/<id>/state.json` の `state` で見る
（`failed` かつ detail が `starting…` なら起動途中で失敗している。kill かどうかは service の journal と
daemon.log を発火時刻・`<id>` で突き合わせて確かめる）。`<id>` は journal の行から取る。
