# クォータ監視とトークン消費解析

複数ホストで Claude Code と Antigravity CLI (`agy`) を併用する環境で、アカウント全体のトークン利用枠の消費推移を 0 token で定期記録し、消費ペースや使用率の悪化を観測 issue として自動検知する仕組み。悪化時は各ホストのローカルログをオンデマンド解析して原因を特定し、あわせて常時ロードされる rule や主要 `SKILL.md` の再肥大化を CI で防ぐ。

背景となるインシデント記録は [claude-usage-limit-token-surge.md](../incidents/claude-usage-limit-token-surge.md) にある。

## 全体構成

外部のメトリクス基盤（OTel コレクタや Prometheus 等）は置かず、単体スクリプトと既存の systemd-user timer 基盤で完結させる。

| コンポーネント | 役割 | 実行タイミング |
|---|---|---|
| `bin/claude-statusline` + `dot/claude/settings.json` | Claude Code のステータスライン表示と同時に 5h / 7d 利用率をスロットル付きで記録 | Claude Code の応答ごと（各ホスト） |
| `bin/agent-quota collect` + `agent-quota-collect.timer` | `agy usage --json` の利用率を定期記録 | 30 分ごと（代表 1 ホスト） |
| `bin/agent-quota check` / `prune` + `agent-quota-check.timer` | 悪化検知・`gh-issue-file --kind harness` 自動起票・古い履歴の掃除 | 毎日 12:00 / 21:00 JST（代表 1 ホスト） |
| `bin/agent-quota status` | 最新利用率・週次ペース乖離・日別ピークと rollover 考慮増分の確認 | オンデマンド |
| `bin/claude-token-analyze` | `~/.claude/projects/**/*.jsonl` から `wEq`・モデル比率・SubAgent 内訳・200k+ 比率・1h cache write 比率を集計 | 悪化時に各ホストでオンデマンド実行 |
| `test/context-size-limits.test.sh` | 常時ロード rules と主要 `SKILL.md` のバイト数上限を検証 | CI（push / PR ごと） |

## 状態ファイルと統一 JSONL スキーマ

状態ディレクトリは `${AGENT_QUOTA_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/dotrc}` とする。

- `quota-history.jsonl`: Claude Code と `agy` が共有する統一 JSONL 履歴
- `quota-history.lock`: `flock` による追記・prune 時の排他ロック（`flock` 非対応環境ではロックなしで実行）
- `quota-statusline-last.json`: `claude-statusline` のスロットル判定用の前回スナップショット
- `quota-alert-state.json`: `agent-quota check` の重複起票抑止テーブル（30 日超のエントリは更新時に掃除）

`quota-history.jsonl` の 1 行スキーマ:

```json
{"ts":"2026-12-08T09:23:02Z","host":"myhost","source":"claude","bucket":"claude-7d","used_pct":42.3,"resets_at":"2026-12-14T09:03:12Z"}
```

- `ts`: UTC ISO8601（テスト時は `AGENT_QUOTA_NOW` で Unix epoch 秒を固定可能）
- `host`: `${AGENT_QUOTA_HOST:-$(hostname -s)}`
- `source`: `"claude"` または `"agy"`
- `bucket`: `"claude-5h"`, `"claude-7d"`, `"gemini-5h"`, `"gemini-weekly"`, `"3p-5h"`, `"3p-weekly"`
- `used_pct`: 0〜100 の数値（小数第 2 位丸め）。`agy` の `remaining_fraction`（0..1）は `(1 - remaining_fraction) * 100` へ変換する
- `resets_at`: UTC ISO8601 文字列または `null`。未使用バケットの `1970-01-01T00:00:00Z` や Unix epoch `0`・欠損は `null` に正規化する

### `claude-statusline` のスロットル条件

Claude Code の `statusLine` は応答ごとに高頻度で呼ばれるため、`rate_limits` に数値があるときだけ次のいずれかを満たす場合に `quota-history.jsonl` へ追記する。

1. 前回記録から `CLAUDE_STATUSLINE_INTERVAL_SEC`（既定 `300`）秒以上経過
2. `five_hour` または `seven_day` の `used_pct` が前回記録から `CLAUDE_STATUSLINE_DELTA_PCT`（既定 `5`）pt 以上変化
3. `five_hour` または `seven_day` の `resets_at` が前回記録から変化

記録処理の失敗はステータスライン表示に影響させない（表示出力後にサブシェル内で記録し、失敗時は stderr を汚さず exit 0 で終了する）。

## 悪化判定ルールと設定キー

`agent-quota check` は `bin/lib/dotrc-config.sh` 経由で閾値を読む（解決順: 環境変数 → `~/.config/dotrc/config` → 既定値）。詳細は [dotrc-machine-config.md](./dotrc-machine-config.md) を参照。

| 設定キー | 既定値 | 用途 |
|---|---:|---|
| `AGENT_QUOTA_WEEKLY_HIGH_PCT` | `80` | `weekly-high` 発火の使用率（%） |
| `AGENT_QUOTA_WEEKLY_PACE_MARGIN` | `20` | `weekly-pace` 発火の `used_pct - elapsed_pct` 乖離（pt） |
| `AGENT_QUOTA_WEEKLY_PACE_MIN_ELAPSED` | `15` | リセット直後 1 日強の初期スパイク誤検知を抑える最低経過率（%） |
| `AGENT_QUOTA_WEEKLY_PACE_MIN_USED` | `30` | `weekly-pace` の最低使用率（%） |
| `AGENT_QUOTA_5H_HIGH_PCT` | `85` | `5h-frequent` の高水準判定閾値（%） |
| `AGENT_QUOTA_5H_DAILY_HITS` | `2` | 直近 24h 内に高水準到達したユニーク `resets_at` ウィンドウ数の閾値 |
| `AGENT_QUOTA_STALE_HOURS` | `24` | 週次判定で対象外とする最終記録の鮮度上限（時間） |

判定ルールと重複抑止キー:

1. `weekly-high`: 週次バケット（`claude-7d`, `gemini-weekly`, `3p-weekly`）の最新記録が鮮度内かつ `used_pct >= WEEKLY_HIGH_PCT`。抑止キーは `<bucket>|weekly-high|<resets_at または UTC 日付>`。
2. `weekly-pace`: 週次バケットの最新記録が鮮度内かつ `resets_at` が未来（残時間 `0 < rem <= 7d`）、経過率 `elapsed_pct >= WEEKLY_PACE_MIN_ELAPSED`、`used_pct >= WEEKLY_PACE_MIN_USED`、`used_pct - elapsed_pct >= WEEKLY_PACE_MARGIN`。抑止キーは `<bucket>|weekly-pace|<resets_at または UTC 日付>`。
3. `5h-frequent`: 5h バケット（`claude-5h`, `gemini-5h`, `3p-5h`）で、直近 24 時間内に `used_pct >= 5H_HIGH_PCT` を記録したユニークな非 `null` の `resets_at` ウィンドウ数が `>= 5H_DAILY_HITS`。抑止キーは `<bucket>|5h-frequent|<該当ウィンドウ群のうち最新の resets_at>`。

### 観測 issue の自動起票と失敗時挙動

1 回の `agent-quota check` で新規発火した項目は 1 件の観測 issue にまとめ、`gh-issue-file --kind harness` へ渡す。本文には `.github/ISSUE_TEMPLATE/harness.md` の必須 4 見出し、検知メトリクス、および各ホストでの原因解析コマンドを記載し、勤務先由来の具体名やファイルパスは含めない。

`gh-issue-file` の終了コードに応じた状態更新は次のとおり。

- `0`（起票成功）: `quota-alert-state.json` を更新し、既定で exit 0（`--exit-code` 指定時のみ exit 2）
- `4`（起票済み・後処理のみ失敗）: 二重起票を防ぐため `quota-alert-state.json` を更新したうえで警告を出し exit 4
- その他非 0（未起票）: `quota-alert-state.json` は更新せず、その終了コードで終了

## 複数ホスト運用とセットアップ

アカウント利用枠はホスト横断で共有される一方、Claude Code のセッションログは各ホストの `~/.claude/projects/` に分散する。

- 各ホスト: `bin/deploy.sh` を実行し、`dot/claude/settings.json` と `dot/systemd-user/` の symlink を展開する。Claude Code を起動すれば `claude-statusline` が自動でローカル履歴へ追記する。
- 代表 1 ホストのみ: `agy` 収集と悪化検知の timer を有効化する（複数ホストで有効化すると `agy` の重複収集や重複起票を招く）。

```sh
bin/deploy.sh
loginctl enable-linger "$USER"
systemctl --user daemon-reload
systemctl --user enable --now agent-quota-collect.timer agent-quota-check.timer
```

状態確認:

```sh
systemctl --user list-timers 'agent-quota-*'
agent-quota status --days 7
agent-quota check --dry-run
```

## 悪化時の原因解析フロー

観測 issue が起票されたら、消費推移を確認したうえで、作業している各ホストでローカルログを解析する。

```sh
agent-quota status --days 14
claude-token-analyze --days 14
```

`claude-token-analyze` は Python 3 標準ライブラリのみで動作し、`~/.claude/projects/**/*.jsonl` から `type == "assistant"` かつ `message.usage` を持つレコードを `requestId` 単位（最終出現行を採用）で重複排除して集計する。既定で `model == "<synthetic>"` は除外する。

重み付き換算値 `wEq` の定義:

```text
cw_other = max(0, cache_creation_input_tokens - ephemeral_5m - ephemeral_1h)
wEq = input * 1.0 + ephemeral_5m * 1.25 + ephemeral_1h * 2.0 + cw_other * 1.25
    + cache_read * 0.1 + output * 5.0
```

悪化要因の切り分け指標:

- `Sub wEq%` と `By SubAgent Type`: 特定の SubAgent 種別（レビュー役・調査役など）の過剰起動や上位モデル集中
- `200k+ req%` / `200k+ wEq%`: 常時ロードや大規模スキル読込による高コンテキストターン比率の上昇
- `1h CW%` と `Top Sessions`: 長寿命セッション放置後の 1h キャッシュ再書き込み集中
- `By Model` / `By Project`: 特定モデルまたは特定リポジトリへの消費偏り

## コンテキストサイズ上限 CI ガード

常時ロードされるコンテキストの再肥大化を防ぐため、`test/context-size-limits.test.sh` が CI で以下を検証する。

- 常時ロード rules（`dot/claude/rules/*.md` のうち、先頭 YAML frontmatter に `paths:` を持たないファイル）: 個別 8,192 bytes（8 KB）以下、合計 40,960 bytes（40 KB）以下
- `dot/claude/skills/*/SKILL.md` の個別上限:
  - `pr-review-loop`: 46,080 bytes（45 KB）
  - `delegate-to-worktree`: 30,720 bytes（30 KB）
  - `pr-automerge`: 20,480 bytes（20 KB）
  - `implement-and-review`: 15,360 bytes（15 KB）
  - その他すべて: 20,480 bytes（20 KB）
