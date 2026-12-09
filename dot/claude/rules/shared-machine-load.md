## 共有マシンで重いバッチを流すときの負荷の抑え方

複数 Claude session と人間の端末操作（tmux / fzf 等）が共有するマシンで大量件数を処理するとき、1 session が CPU を占有しない形にする（処理自体は禁止しない）。典型的な失敗は「重いランタイムで 1 件 1 プロセス」×「コア数超の並列」。
実例: dotrc/docs/incidents/heavy-cli-xargs-overload.md

1. **並列度の既定は `nproc` の半分以下**: `xargs -P` やワーカー数がこれを超えるなら、理由（I/O 待ち支配等）をスクリプトか報告に明示する。
2. **1 件 1 プロセスは最後の手段**: ① バッチ API（list / bulk） → ② 1 プロセス内並列化（SDK + thread pool / async） → ③ 重いランタイム（Python / Node 製 CLI）の件数分起動、の順で検討する。
3. **長時間バッチは `nice -n 10` で起動**: 数分以上かかりそうなら対話優先のため `nice -n 10 <cmd>`（`nice` は照合前に剥がされるため permission に影響しない。[bash-command-constraints.md](./bash-command-constraints.md)）。
4. **全件前に少数件で見積もる**: 10〜100 件程度で所要時間と `uptime` load average を測り、占有が大きそうなら 1〜3 を見直す。
