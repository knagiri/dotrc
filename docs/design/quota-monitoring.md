# クォータ監視とトークン消費解析

複数ホストで Claude Code と Antigravity CLI (`agy`) を併用する環境で、アカウント全体のトークン利用枠の消費推移を 1 時間ごとに 0 token で定期記録し、週次枠の消費ペースや使用率の悪化を観測 issue として自動検知する仕組み。悪化時は各ホストのローカルログをオンデマンド解析して原因を特定し、あわせて常時ロードされる rule や主要 `SKILL.md` の再肥大化を CI で防ぐ。

背景となるインシデント記録は [claude-usage-limit-token-surge.md](../incidents/claude-usage-limit-token-surge.md) にある。

## 全体構成

外部のメトリクス基盤（OTel コレクタや Prometheus 等）は置かず、単体スクリプトと既存の systemd-user timer 基盤で完結させる。Claude Code の利用率は `TZ=UTC claude -p "/usage" --output-format json --no-session-persistence` により 0 token・非対話でアカウント全体の合算値を取得できるため、`statusLine` フックや `dot/claude/settings.json` の変更を置かず、代表 1 ホストの定期タイマーだけで Claude Code と `agy` の両方を収集する。

| コンポーネント | 役割 | 実行タイミング |
|---|---|---|
| `bin/agent-quota collect` + `agent-quota-collect.timer` | `agy usage --json` と `claude -p "/usage"` の利用率を統一 JSONL へ記録（`--source all\|agy\|claude`、既定 `all`） | 1 時間ごと（代表 1 ホスト） |
| `bin/agent-quota check` / `prune` + `agent-quota-check.timer` | 週次枠の悪化検知・`gh-issue-file --kind harness` 自動起票・古い履歴の掃除 | 毎日 12:00 / 21:00 JST（代表 1 ホスト） |
| `bin/agent-quota status` | 最新利用率（5h / 週次）・週次ペース乖離・日別ピークと rollover 考慮増分の確認 | オンデマンド |
| `bin/claude-token-analyze` | `~/.claude/projects/**/*.jsonl` から `wEq`・モデル比率・SubAgent 内訳・200k+ 比率・1h cache write 比率を集計 | 悪化時に各ホストでオンデマンド実行 |
| `test/context-size-limits.test.sh` | 常時ロード rules と主要 `SKILL.md` のバイト数上限を検証 | CI（push / PR ごと） |

## 収集と統一 JSONL スキーマ

状態ディレクトリは `${AGENT_QUOTA_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/dotrc}` とする。

- `quota-history.jsonl`: Claude Code と `agy` が共有する統一 JSONL 履歴
- `quota-history.lock`: `flock` による追記・prune 時の排他ロック（`flock` 非対応環境ではロックなしで実行）
- `quota-alert-state.json`: `agent-quota check` の重複起票抑止テーブル（30 日超のエントリは更新時に掃除）

`quota-history.jsonl` の 1 行スキーマ:

```json
{"ts":"2026-12-08T09:00:02Z","host":"myhost","source":"claude","bucket":"claude-7d","used_pct":42.3,"resets_at":"2026-12-14T20:00:00Z"}
```

- `ts`: UTC ISO8601（テスト時は `AGENT_QUOTA_NOW` で Unix epoch 秒を固定可能）
- `host`: `AGENT_QUOTA_HOST` があればその値。無ければ `uname -n` の最初の `.` より前（取得失敗・空なら `unknown`）
- `source`: `"claude"` または `"agy"`
- `bucket`: `"claude-5h"`, `"claude-7d"`, `"gemini-5h"`, `"gemini-weekly"`, `"3p-5h"`, `"3p-weekly"`
- `used_pct`: 0〜100 の数値（小数第 2 位丸め）。`agy` の `remaining_fraction`（0..1）は `(1 - remaining_fraction) * 100` へ変換する
- `resets_at`: UTC ISO8601 文字列または `null`。未使用バケットの `1970-01-01T00:00:00Z` や `resets` 節の欠損は `null` に正規化する

### 収集時の耐障害性とパース方針

- `--source all` で片方のソース（`agy` または `claude`）が失敗しても、stderr へエラーを出力したうえでもう片方の収集・追記は続行し、最後に非 0 で終了する。片方の一時障害で他方の履歴まで欠損させず、かつ systemd journal 上で障害を検知できるようにするため。
- `claude -p "/usage"` の出力テキストから `Current session:`（`claude-5h`）と `Current week (all models):`（`claude-7d`）だけを抽出し、モデル固有行は無視してバケット名の陳腐化を避ける。
- リセット時刻の文言変更を黙って `null` や `0` へ丸め込まないよう、未知の書式・範囲外の使用率・必須行（`claude-7d`）の欠落はすべて stderr 出力のうえ非 0 で失敗させ、履歴へ追記しない。年省略のリセット日時（例: `Dec 14, 8pm (UTC)`）は `TZ=UTC` の現在時刻から年跨ぎとうるう年を考慮して UTC ISO8601 へ解決する。

## 悪化判定ルールと設定キー

自動起票の対象は週次バケット（`claude-7d`, `gemini-weekly`, `3p-weekly`）に絞る。5h 枠の短期スパイクは即座の構造対応が難しくノイズになりやすいため自動起票には使わず、履歴記録と `agent-quota status` での可視化のみ維持する。

`agent-quota check` は `bin/lib/dotrc-config.sh` 経由で閾値を読む（解決順: 環境変数 → `~/.config/dotrc/config` → 既定値）。詳細は [dotrc-machine-config.md](./dotrc-machine-config.md) を参照。

| 設定キー | 既定値 | 用途 |
|---|---:|---|
| `AGENT_QUOTA_WEEKLY_HIGH_PCT` | `80` | `weekly-high` 発火の使用率（%） |
| `AGENT_QUOTA_WEEKLY_PACE_MARGIN` | `20` | `weekly-pace` 発火の `used_pct - elapsed_pct` 乖離（pt） |
| `AGENT_QUOTA_WEEKLY_PACE_MIN_ELAPSED` | `15` | リセット直後 1 日強の初期スパイク誤検知を抑える最低経過率（%） |
| `AGENT_QUOTA_WEEKLY_PACE_MIN_USED` | `30` | `weekly-pace` の最低使用率（%） |
| `AGENT_QUOTA_STALE_HOURS` | `24` | 週次判定で対象外とする最終記録の鮮度上限（時間） |

判定ルールと重複抑止キー:

1. `weekly-high`: 週次バケットの最新記録が鮮度内かつ `used_pct >= WEEKLY_HIGH_PCT`。抑止キーは `<bucket>|weekly-high|<resets_at または UTC 日付>`。
2. `weekly-pace`: 週次バケットの最新記録が鮮度内かつ `resets_at` が未来（残時間 `0 < rem <= 7d`）、経過率 `elapsed_pct >= WEEKLY_PACE_MIN_ELAPSED`、`used_pct >= WEEKLY_PACE_MIN_USED`、`used_pct - elapsed_pct >= WEEKLY_PACE_MARGIN`。抑止キーは `<bucket>|weekly-pace|<resets_at または UTC 日付>`。

### 観測 issue の自動起票と失敗時挙動

1 回の `agent-quota check` で新規発火した項目は 1 件の観測 issue にまとめ、`gh-issue-file --kind harness` へ渡す。本文には `.github/ISSUE_TEMPLATE/harness.md` の必須 4 見出し、検知メトリクス、および各ホストでの原因解析コマンドを記載し、勤務先由来の具体名やファイルパスは含めない。

`gh-issue-file` の終了コードに応じた状態更新は次のとおり。

- `0`（起票成功）: `quota-alert-state.json` を更新し、既定で exit 0（`--exit-code` 指定時のみ exit 2）
- `4`（起票済み・後処理のみ失敗）: 二重起票を防ぐため `quota-alert-state.json` を更新したうえで警告を出し exit 4
- その他非 0（未起票）: `quota-alert-state.json` は更新せず、その終了コードで終了

## 複数ホスト運用とセットアップ

アカウント利用枠はホスト横断で共有される一方、Claude Code のセッションログは各ホストの `~/.claude/projects/` に分散する。代表 1 ホストだけで収集・悪化検知の timer を有効化すれば、全ホスト合算の Claude Code / `agy` 残枠を追跡できる（複数ホストで有効化すると重複収集や重複起票を招く）。

代表 1 ホストでのセットアップ:

```sh
bin/deploy.sh
loginctl enable-linger "$USER"
systemctl --user daemon-reload
systemctl --user enable --now agent-quota-collect.timer agent-quota-check.timer
```

`agent-quota-collect.service` の `KillMode` は既定（`control-group`）のままにしている。`claude -p "/usage"` は `claude daemon run` を起動しない（`issue-crawl.service` と同じ前提）ため、oneshot 終了時に常駐プロセスを巻き込まない。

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
