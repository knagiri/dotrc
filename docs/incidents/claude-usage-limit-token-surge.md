# Claude Code のトークン消費が 11 月中旬以降 8〜10 倍に増え usage limit に到達した

## 経緯と計測条件

2026-12-08 に Claude Code が usage limit で利用不能になった。原因を切り分けるため、ローカルのセッション
ログ（`~/.claude/projects/` 配下の直近 60 日分・2,826 ファイル / 約 3.3 GB）から `requestId` 単位で
重複排除した実トークン数を集計し、`dotrc` の変更履歴と突き合わせた。

課金・枠消費への寄与を比較するため、集計ではトークン種別の重み付き換算値 `wEq`
（`input*1 + ephemeral_5m_cw*1.25 + ephemeral_1h_cw*2.0 + cache_read*0.1 + output*5.0`、内訳不明な
cache write は `1.25`）を補助指標として用いた。

### 週別推移（月曜始まり JST）

| 週 | 親 Sess | SubAgent | リクエスト | `wEq` | Sub 比率 | 平均 Ctx | Output | Opus 比率 |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| 2026-10-19 | 17 | 15 | 1,097 | 38.1M | 10% | 185.7k | 0.61M | 99% |
| 2026-10-26 | 23 | 16 | 1,812 | 69.9M | 8% | 219.1k | 1.25M | 98% |
| 2026-11-02 | 35 | 35 | 2,292 | 90.9M | 22% | 185.8k | 1.69M | 99% |
| 2026-11-09 | 274 | 223 | 6,388 | 220.4M | 25% | 173.9k | 3.75M | 96% |
| 2026-11-16 | 392 | 548 | 13,678 | 481.8M | 35% | 185.2k | 8.55M | 94% |
| 2026-11-23 | 21 | 0 | 29 | 2.8M | 0% | 112.5k | 0.01M | 100% |
| 2026-11-30 | 372 | 815 | 17,332 | 549.9M | 38% | 162.6k | 12.25M | 92% |
| 2026-12-07（12/08 13 時時点） | 40 | 71 | 1,603 | 53.8M | 31% | 152.4k | 1.03M | 93% |

10 月下旬と比べ、11/16 週〜11/30 週は `wEq` で約 8 倍、Output で約 10 倍、SubAgent 起動数で約 50 倍に
増えた。特に 11/30（171.3M `wEq`）・12/02（145.5M）・12/03（108.5M）の単日消費が大きく、全期間の
92〜99% が `claude-opus-5-5` で消費されている。

`dotrc` 側では 10/22 に `defaultMode: auto`（`dot/claude/settings.json`）、10/29 に `pr-review-loop` の
分離（PR #213）、10/30 に `claude-spinoff`（PR #207）が入り、並列 worktree 委譲が本格稼働した時期と
消費急増の立ち上がり（11/09 週）が一致する。

## 消費の内訳と原因（直近 14 日間: 606.4M `wEq` / 18,960 req）

### 1. `implement-and-review` の並列委譲が全体の 75.6%

| カテゴリ | `wEq` | 比率 | セッション数 | 内訳（親 / Sub） |
|---|---:|---:|---:|---|
| `implement-and-review`（委譲 worktree） | 458.7M | 75.6% | 117 | 238.4M / 220.2M |
| 対話 / 親セッション | 139.8M | 23.1% | 75 | 136.5M / 3.4M |
| ホーム配下（digest / crawler 等） | 7.9M | 1.3% | 228 | 7.9M / 0.0M |

対象 repo 別では大規模モノレポが 75.6%（458.7M）、`dotrc` が 11.9%（72.4M）、他の業務 repo 2 つが計
11.1%（67.4M）、ホーム配下が 1.3%（7.9M）だった。夜間の自動実行（digest / crawler）は主因ではない。

`implement-and-review` は 1 タスクあたり平均 3.92M `wEq`（直近 7 日の 80 タスクでは平均 3.86M `wEq`、
subagent 平均 7.4 体）を消費していた。

### 2. `pr-review-loop` 配下の Opus subagent が全体の約 29%（Sonnet 込み 36%）

直近 14 日間の subagent 種別ごとの消費は次のとおり。

| subagent 種別（指定 → 実モデル） | 起動数 | `wEq` | 全体比率 |
|---|---:|---:|---:|
| `general-purpose`（`opus` → `claude-opus-5-5`）判定役 | 387 | 94.1M | 15.5% |
| `general-purpose`（`sonnet` → `claude-sonnet-5-5`）修正役 | 182 | 43.9M | 7.2% |
| `pr-review-toolkit:code-reviewer`（`opus` 固定） | 111 | 33.6M | 5.5% |
| `pr-review-toolkit:comment-analyzer`（`inherit` → `claude-opus-5-5`） | 103 | 30.3M | 5.0% |
| `pr-review-toolkit:pr-test-analyzer`（`inherit` → `claude-opus-5-5`） | 38 | 9.9M | 1.6% |
| `pr-review-toolkit:silent-failure-hunter`（`inherit` → `claude-opus-5-5`） | 23 | 6.4M | 1.0% |
| `pr-review-toolkit:type-design-analyzer`（`inherit` → `claude-opus-5-5`） | 6 | 1.4M | 0.2% |
| `impl-standard`（`sonnet` → `claude-sonnet-5-5`） | 1 | 0.7M | 0.1% |

- 判定役は 117 タスクに対し 387 回（1 タスク平均 3.3 巡）すべて Opus で起動している。
- `pr-review-toolkit` 5 種は計 281 回（全体の 13.4%）すべて Opus で動いている。`code-reviewer` は定義側で
  `model: opus` 固定、残り 4 種は `model: inherit` のため親セッションの Opus を継承するためである。11/27
  以降は `codex-review` も並走させており、専門レビューが二重に走っている。
- 実装のモデル使い分け用に置いた `dot/claude/agents/impl-*.md` は 14 日間で `impl-standard` 1 回しか呼ばれて
  おらず、実装工程もほぼ全件が親セッションの Opus で直接実行されていた。

### 3. 初期コンテキストの肥大と `pr-review-loop/SKILL.md` 読込による 200k 突破

直近 14 日間の全リクエストの 27.0%（5,122 / 18,960 回、`wEq` の 31.9%）がコンテキスト 200k tokens 以上で
実行されていた。

大規模モノレポの新規 worktree セッション（`implement-and-review`）をターンごとに追うと、次の形で 200k を
超えている。

1. T01（初回）: 94.9k tokens（`cache_read` 27.7k + `cache_write` 67.1k）。常時ロードの
   `dot/claude/rules/*.md` 13 ファイル（61.4 KB）、対象 repo の `CLAUDE.md`（30.6 KB）と `MEMORY.md`
   （20.0 KB）、有効プラグイン 16 個（計測時のローカル未 commit 追加分を含む。tracked 版 `dot/claude/settings.json`
   では 16 件登録中 15 個有効）とスキル定義、委譲プロンプト（約 10 KB）が初回から載る。対象 repo の
   `.claude/rules/`（51 ファイル）はすべて `paths:`/`globs:` 付きで常時ロードは 0 だった。
2. T02（`implement-and-review/SKILL.md` 26.1 KB 読込）: +27.1k → 122.0k tokens。
3. T27 → T28（`pr-review-loop/SKILL.md` 111.9 KB 読込）: +38.6k → 216.3k tokens。`pr-review-loop/SKILL.md`
   は 10/31 時点の 53.2 KB から 12/08 には 111.9 KB へ倍増しており、読んだ瞬間に 200k を超える。

### 4. 長寿命の親セッションによる 1h キャッシュ再書き込み

対話用の親セッションは `/clear` や `/compact` を挟まず 200k〜367k tokens のまま数時間〜翌日へまたいで
再開されるケースが多い。直近 2 日間ではメインセッションの cache write 9.0M のうち 7.5M（83%）が
`ephemeral_1h`（重み 2.0x）だった。

実例として、直近 2 日間だけで次のようなセッションが上位を占めた。

- 302k → 367k tokens のまま 168 ターン継続し、単体で 31.0M tokens / 5.76M `wEq`（1h CW 1.0M）
- 227k → 288k tokens の状態で 13 ターンしか動かしていないのに、放置後の再キャッシュで 1h CW を 0.9M
  （2.08M `wEq`）消費

Claude Code の `/usage` 出力でも「Start fresh when you switch tasks · run /clear (59%)」「Run fewer
sessions at once · up to 18 at once (32%)」「Compact before you step away · run /compact (15%)」が上位の
寄与として挙がっており、実測と整合する。

## 改善の打ち手（候補）

影響の大きい順に整理する。

1. `pr-review-loop` の Opus 消費とサイズ削減（全体の約 30% 以上に効く）
   - `pr-review-toolkit` 5 種（全体の 13.4%）を `codex-review` へ一本化する、または `model: sonnet` 指定や
     観点の絞り込みを行う（特に `code-reviewer` 5.5%・`comment-analyzer` 5.0%）
   - 判定役 `general-purpose`（Opus・全体の 15.5%、平均 3.3 巡）は 2 巡目以降や小規模変更を Sonnet にする、
     または巡回条件を絞る
   - `dot/claude/skills/pr-review-loop/SKILL.md`（111.9 KB）から判定役・修正役のプロンプトテンプレートや
     リファレンスを別ファイルへ外出しし、親セッションが読込一発で +38.6k 膨らんで 200k を超える構造を解消する
2. 親セッションの `/clear`・`/compact` と同時起動数の抑制（全体の約 20% 強に即効）
   - 200k 超えの親セッションを 1 時間以上放置してから再開すると 1h キャッシュ再書き込みだけで大量消費する
     ため、タスク切替時の `/clear` と離席前の `/compact` を徹底する
3. 常時ロードのコンテキスト削減（全ターン・全 subagent に乗算で効く）
   - `dot/claude/rules/` の常時ロード 13 ファイル（61.4 KB、上位: `session-scope.md` 10.7 KB、
     `evidence-over-guesswork.md` 9.9 KB、`gh-commands.md` 7.5 KB、`issue-workflow.md` 7.3 KB）の圧縮と
     `paths:` 化
   - 大規模モノレポ側の `CLAUDE.md`（30.6 KB）・`MEMORY.md`（20.0 KB）のスリム化
   - `dot/claude/settings.json` の `enabledPlugins`（計測時点 16 個有効、tracked 版は 16 件登録中 15 個有効）のうち未使用プラグインの無効化
4. 委譲タスクのモデル使い分け
   - 標準・定型タスクの worktree 委譲を Sonnet で起動する、または `implement-and-review` 内で `impl-standard`
     （Sonnet）への dispatch を実際に機能させる

## 直し方

モデル格下げ（Opus → Sonnet）による性能劣化を避け、品質を維持したまま構造的な無駄を削減する方針で、
次の 3 施策を実施する。

1. `pr-review-loop` の構造見直し:
   - `SKILL.md` からレビュー役（旧: 判定役）・修正役のプロンプト本文を `reviewer-prompt.md` /
     `fixer-prompt.md` へ外出しし、親セッションが長文の読込・毎巡の output 転記を行わない構造へ変更
   - `pr-review-toolkit:code-reviewer`（レビュー役の汎用レビューと重複）を廃止し、固有観点を
     `reviewer-prompt.md` へ吸収。`comment-analyzer` は実装変更に伴うコメント乖離リスク・まとまった解説
     コメント時のみに発火条件を厳格化
   - `codex-review` の並走を `pr-review-loop` から撤去（`--since` の増分範囲計算のみ維持）
   - 収束直前の独立監査巡を廃止し、2 巡目以降（`PRIOR_FIXES` 非空）のレビュー役が PR 全体 diff 再読込と
     過去修正指示の一次情報検証を兼ねる形へ統合（同一 HEAD への Opus 2 連続実行を解消）
2. `enabledPlugins` の整理（別 PR）:
   - `dot/claude/settings.json` で重複・低頻度プラグインおよび業務系 MCP プラグイン計 11 種（tracked 版の
     既存 `true` 10 種を `false` 化＋`sentry` を明示的に `false` 指定）をグローバルで無効化し、業務系 MCP は
     必要な repo 側の `.claude/settings.local.json` でオンにする運用へ移行
3. 常時ロードの圧縮（別 PR）:
   - 常時ロード `dot/claude/rules/` 13 ファイルおよび `implement-and-review/SKILL.md` を、保証と適用判断に
     必要な理由を落とさずに圧縮

## 反映した規約

- `dot/claude/skills/pr-review-loop/SKILL.md` / `reviewer-prompt.md` / `fixer-prompt.md`
- `docs/design/pr-review-loop.md`
- `dot/claude/settings.json`（別 PR）
- `dot/claude/rules/` 常時ロード 13 ファイルおよび `dot/claude/skills/implement-and-review/SKILL.md`（別 PR）
- `dot/claude/rules/rule-authoring.md`（常時ロード rule / SKILL.md の肥大化抑止節を追加）
