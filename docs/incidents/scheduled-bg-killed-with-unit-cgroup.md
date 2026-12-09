# 時刻起動の `claude --bg` が unit の cgroup ごと kill された

## 経緯

`claude --bg` を指定時刻に起動するため、agent がその場で `systemd-run --user --on-calendar=...`
を組み立てて transient な timer + service（`Type=simple`、`KillMode` は既定の `control-group`）を
仕込んだ。発火時、Claude の bg daemon は動いていなかった。

`claude --bg` は daemon が無ければ自分で起動するので、daemon は service の cgroup に入った。
`claude --bg` は job を daemon へ渡して即座に戻り、service の main process が終わる。systemd は
`KillMode=control-group` に従い cgroup に残った daemon と job を kill し、job は起動途中のまま
failed になった。

daemon が既に動いていれば job はその daemon（unit の cgroup の外）へ渡るので、この失敗は
起きない。仕込み直しを手で試した時は daemon が動いていたので、手で組んだ unit は「動く」ように
見えていた。

## 観測

```
journalctl --user -u <unit>
  10:00:10 Started <unit>
  10:00:11 backgrounded · <id> · <name>

~/.claude/daemon.log
  01:00:10.970Z daemon start origin=transient
  01:00:11.075Z bg spawned <id>
  01:00:11.553Z shutting down (cause=signal, uptime=1s …)

~/.claude/jobs/<id>/state.json
  "state": "failed", "detail": "starting…"
```

`daemon.log` の起動記録は `origin=transient` で、daemon が unit の中で生まれたことを示す。
spawn から 0.5 秒後に signal で落ちている。

`-p KillMode=process` を付けて作り直した unit では起動から完走まで確認した。ただしその時は
daemon が既に動いていたので、daemon 停止中に `KillMode=process` で job が生き残ることは再現して
いない。

## 同じ形の tmux server

時刻起動を `claude-spinoff`（tmux の window に interactive session を起こす）でも行うように
したとき、同じ形が tmux server にも当てはまる。起動時刻に tmux server が動いていなければ
`claude-spinoff` の `tmux new-session -d` が server を起こし、server は unit の cgroup に入る。
`tmux new-session -d` は即座に戻るので、既定の `KillMode=control-group` では main process の終了と
ともに server と中の session が kill される。こちらは構造からの推論で、再現はしていない。
`KillMode=process` は両方の形を同じく塞ぐ。

## 既知の限界

`KillMode=process` で job が生き残ると、daemon（spinoff なら tmux server）も unit の cgroup で、
service の env で常駐し続けうる。service の env は、呼び出し側 shell の env ではなく、systemd の user
manager の env に `--setenv` の PATH / HOME / CLAUDE_CONFIG_DIR を足したものである（`--delegate` で
daemon を起こした場合は、`claude-worktree` が通す worktree の mise env も入る）。

- tmux server の env の継承は既知である。`claude-spinoff` のコメントが、`new-session` で起きた server の
  global env は起動側の env になり、以後の全 pane が継承すると記録している。発火時に server が止まって
  いれば、以後の pane は service の env を継承する
- bg daemon も同様に、以後の全 `claude --bg` 委譲先がその env を継ぐ（`claude-worktree` のコメントが、
  delegate の env は daemon を起こした呼び出し側の env になると記録している）。daemon を再起動するまで
  続く。daemon 停止中の発火を再現していないので、daemon が実際に残るかは未検証
- 残ったプロセスが service の cgroup にいる間、systemd は inactive の service を GC しないので、
  service が load されたまま同名の再登録が塞がりうる（未検証）。`systemctl --user stop <name>.service`
  は cgroup に残った daemon / tmux server ごと止めうるので、別の `--name` を使う

## 直し方

- unit に `KillMode=process` を付ける。main process（既に終了している）だけが kill 対象になり、
  cgroup に残る daemon と job は生き残る
- 仕込みを agent がその都度組み立てず、`bin/claude-schedule` に固定する（契約はそのヘッダ）

## 反映先

- `bin/claude-schedule`（ヘッダコメント）
- `dot/claude/skills/schedule-session/SKILL.md`「仕込む」
