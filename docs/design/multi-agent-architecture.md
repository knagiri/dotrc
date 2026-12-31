# dotrc マルチエージェント化設計（Claude Code × Antigravity CLI）

## 目的

単一 AI（Claude Code）への依存リスクを下げつつ、Claude Code と Antigravity CLI（`agy`）を補完し合わせて token 消費を役割ごとに最適化する。

狙いは両方を同じように二重運用することではない。対話の窓口はユーザーが案件や残枠に応じて Claude と `agy` のどちらを選んでも機能する状態にし、その裏側で各工程（委譲実装・PR レビュー・セカンドオピニオン・issue 巡回）を最適な agent へ設定ベースで振り分ける。あわせて、Claude ⇔ `agy` 間でセッションの文脈を引き継ぐ経路を用意し、枠の逼迫やフェーズ切替時の移行を滑らかにする。

## 目標・非目標

目標:

- Claude Code と `agy` のどちらも対話窓口になり得て、1 本の統一台帳（`agent-queue`）と 1 つの picker（`C-q q` / `C-q Q`）で横断管理できる
- 役割ごとの担当 agent をマシンローカル設定で宣言でき、モデル性能の変化や残枠に応じてコード変更なしで入れ替えられる
- 実装と別ファミリーの agent によるクロスレビュー・セカンドオピニオンを、Codex 一本化に依存せず Claude ↔ `agy` の 2 軸で回せる
- Claude ⇔ `agy` 間で作業セッションを構造化サマリ経由で引き継げる（`agent-session handoff`）
- コマンドは中立名（`agent-*`）を正典とし、旧名（`claude-*`）は互換 symlink で既存手順を壊さずに移行できる

非目標:

- Codex へのレビュー一本化
- Gemini CLI（`gemini`）への同時対応（provider 抽象により将来の追加余地は残す）
- Claude Code 固有機能（`claude --bg` 等）の廃止
- Antigravity IDE / Antigravity 2.0 デスクトップアプリの統合管理（対象は tmux 上の CLI 開発フローに限る）

## 役割分担とルーティング

モデル間の優劣は更新で入れ替わるため、役割から agent への割り当てはコードに埋め込まず、`${XDG_CONFIG_HOME:-$HOME/.config}/dotrc/config`（[dotrc-machine-config.md](dotrc-machine-config.md)、`bin/lib/dotrc-config.sh`）に置く。値は `claude` / `agy` / `inherit`（呼び出し元と同じ）/ `opposite`（呼び出し元と逆）を採る。

| 役割 | 設定キー | 既定の目安 | 狙い |
|---|---|---|---|
| 共通フォールバック | `AGENT_DEFAULT` | `claude` | 呼び出し元を判別できない経路（agent セッション外からの起動等）の既定値 |
| 対話・設計・統括 | （起動コマンドで選択） | `claude` を基本窓口 | 対面 UI/UX は `claude` が優位。設計の壁打ち・レビューには Gemini や Claude の上位モデル（Claude 側の設定例 `fable` 等）を併用 |
| 委譲実装（`agent-worktree`） | `AGENT_ROLE_DELEGATE` | コード既定 `inherit`（推奨設定 `agy`） | 最大の token 消費源で実装品質の差は小さいため、`agy` へ逃がして Claude 枠を温存。`--agent` 指定で案件難度ごとに上書き可 |
| 専門レビュー・独立レビュー（`review-specialist` / `agent-review`） | `AGENT_ROLE_REVIEW` | `opposite` | 実装後に 1 回だけ回す専門レビュー 4 観点（`review-specialist`。該当変更時のみ）と独立起動の `agent-review` を、呼び出し元と逆の agent へ送る |
| セカンドオピニオン（`second-opinion`） | `AGENT_ROLE_SECOND_OPINION` | `opposite` | 行き詰まり時の原因・セッション劣化診断を呼び出し元と逆の agent へ外部化する |
| 観測 issue 巡回（`issue-crawl`） | `AGENT_ROLE_CRAWL` | `agy` | 日次クラスタリングの固定消費を Gemini 側へ逃がす（§4 で接続） |
| 切り出し（`agent-spinoff`） | `AGENT_ROLE_SPINOFF` | `inherit` | 呼び出し元と同じ UI を維持しつつ `--agent` で切替可 |

Claude Code を対面窓口としつつ枠消費を抑える基本形（`~/.config/dotrc/config` の例）:

```sh
AGENT_ROLE_DELEGATE=agy
AGENT_ROLE_REVIEW=opposite
AGENT_ROLE_SECOND_OPINION=opposite
AGENT_ROLE_CRAWL=agy
```

この配置では、対話窓口を Claude Code 側に残しつつ、消費量の大きい委譲実装（`AGENT_ROLE_DELEGATE=agy`）を `agy` 側へ逃がせる。`agy` 委譲セッション内で review を回す場合は、`local-review-loop` のレビュー役・修正役も呼び出し元と同一の `agy` 側で動き、実装後の専門レビュー 4 観点（`review-specialist`。該当変更時）が `AGENT_ROLE_REVIEW=opposite` で指摘の細かい `claude` 側へ送られる（独立起動の `agent-review` も同様に呼び出し元の逆、agent 外シェルからは `AGENT_DEFAULT` の `claude` で起動する）。行き詰まり時の診断（`second-opinion`）は `AGENT_ROLE_SECOND_OPINION=opposite` により `claude` 対話からは `agy` へ、`agy` 委譲セッションからは `claude` へ双方向に送る。日次の `issue-crawl` は振り分けの判断を `AGENT_ROLE_CRAWL=agy` で `agy` 側へ送る（§4）。

解決順はどのコマンドでも揃える。

1. 明示フラグ `--agent <claude|agy>`
2. 役割設定キー（`dotrc_config AGENT_ROLE_<ROLE>`。同名 env → config ファイル → 既定）
   - `inherit`: `ANTIGRAVITY_CONVERSATION_ID` が非空なら `agy`、`CLAUDE_CODE_SESSION_ID` が非空なら `claude`、どちらも空なら `AGENT_DEFAULT`
   - `opposite`: 呼び出し元が `claude` なら `agy`、`agy` なら `claude`、判別不能なら `AGENT_DEFAULT`
3. `AGENT_DEFAULT`（未設定時の最終フォールバックは `claude`）

### モデル tier と設定規約

呼び出し側のコマンドや skill は具体モデル名ではなく抽象 tier 名（`ultra` / `heavy` / `standard` / `light`）を指定し、`bin/lib/agent-role.sh` の `agent_resolve_model` が対象 agent ごとの具体モデルへ解決する。世代交代や価格改定のたびに複数ドキュメントや skill を書き換える保守負荷を避けるため、各 tier の既定モデル名の正典は `bin/lib/agent-role.sh` に一元化し、本ドキュメントには具体モデル名を書かない。マシンローカルでの上書きは `AGENT_MODEL_<AGENT>_<TIER>`（`<AGENT>` は `CLAUDE` / `AGY`、`<TIER>` は `ULTRA` / `HEAVY` / `STANDARD` / `LIGHT`）を環境変数または `${XDG_CONFIG_HOME:-$HOME/.config}/dotrc/config` に置くことで行う。

| tier | 位置づけ | 推奨タスク |
|---|---|---|
| `ultra` | 最上位 tier | 行き詰まり診断のセカンドオピニオン（`second-opinion` のクロスレビュー）、および将来の難度最上位の設計レビュー等 |
| `heavy` | 上位 tier | 自律委譲実装（`agent-worktree`）、専門レビュー（`review-specialist`）・レビュー役（`local-review-loop`） |
| `standard` | 標準 tier | 通常修正（`local-review-loop` の修正役・`impl-standard`）、`agent-session handoff` の 1-shot / Reduce 要約 |
| `light` | 軽量 tier | `agent-session handoff` の Map チャンク要約、機械的・定型的な軽量処理（`impl-light`） |

`ultra` は特定 skill 専用ではなく汎用最上位 tier として設けている。同一 agent 内の subagent 定義（§1「Agent 固有の差異への対処」の 3 段階の役割名）や `invoke_subagent` のモデル指定に `ultra` 相当が無い場合は、`heavy` へフォールバックする（例: `second-opinion` の `agent-review-once` 失敗時フォールバック）。

コストとパフォーマンスに関する調査・評価（トークン消費・レイテンシ・品質の比較や最適化）を行う際は、agent 種別（`claude` / `agy`）だけでなく使用したモデル tier と具体モデルも勘定に含める。tier が異なると消費枠やレイテンシ・品質の差が agent 実装の差と交絡するため、比較・最適化の記録には agent とモデルの両方を併記する。

## 命名と互換移行

`bin/` 配下のエージェント操作コマンドは中立名へ統一し、旧名はリポジトリ管理下の相対 symlink として残す。すでにエージェント非依存のコマンド（`gh-*`, `git-reap-gone`, `git-wt-stash`, `ghq-tmux-session`, `db-query`）は名称を変えない。

| 正典 | 互換 symlink | 備考 |
|---|---|---|
| `bin/agent-queue` | `bin/claude-queue` | ソースは `src/agent-queue/`。`Makefile` と `githooks/post-merge` も追従 |
| `bin/agent-worktree` | `bin/claude-worktree` | `--agent claude\|agy` 追加 |
| `bin/agent-stop-bg` | `bin/claude-stop-bg` | 対象 session の `agent` 列に応じて停止経路を分岐 |
| `bin/agent-spinoff` | `bin/claude-spinoff` | `--agent claude\|agy` 追加 |
| `bin/agent-review` | `bin/claude-review` | `--agent claude\|agy` 追加 |
| `bin/agent-review-once` | （新規） | クロスレビュー / セカンドオピニオン用の read-only 単発実行ラッパー |
| `bin/agent-session` | `bin/claude-session` | 既存 `export`/`import` に加え、異種移行用の `handoff` を追加 |

台帳 DB と環境変数の互換性は次のように保つ。

- 環境変数は `AGENT_QUEUE_DB` → `CLAUDE_QUEUE_DB` の順で参照する（`AGENT_QUEUE_ASCII` / `AGENT_QUEUE_DEBUG` も旧 `CLAUDE_QUEUE_*` へフォールバック）。
- 既定 DB パスは新規環境では `${XDG_STATE_HOME:-$HOME/.local/state}/agent-queue/session-queue.db` とする。新パスが未作成で `~/.claude/session-queue.db` が実在する既存環境では旧パスを使い続け、無停止で引き継ぐ。

## 全体構成

```mermaid
flowchart TB
  Config["dotrc/config (役割ルーティング設定)"]

  subgraph L1["1. Harness 共有・展開 (bin/deploy.sh)"]
    AgentMd["dot/agent/AGENTS.md"]
    ClaudeDot["dot/claude/ (rules / skills 含む)"]
    GeminiDot["dot/gemini-config/"]
    AgyCli["dot/agy-cli/"]
    ClaudeHome["~/.claude/"]
    GeminiHome["~/.gemini/config/"]
    AgyCliHome["~/.gemini/antigravity-cli/"]
    AgentMd --> ClaudeHome
    AgentMd --> GeminiHome
    ClaudeDot --> ClaudeHome
    ClaudeDot -->|"rules / skills 同期"| GeminiHome
    GeminiDot --> GeminiHome
    AgyCli --> AgyCliHome
  end

  subgraph L2["2. 統一台帳 (src/agent-queue)"]
    Hook["hook 受信 (Claude / agy 正規化)"]
    DB["SQLite 台帳 (sessions.agent 列)"]
    Provider["internal/provider (claude / agy adapter)"]
    Picker["tmux status-right / picker (C-q q, Q) / nav"]
    Watch["agent-queue watch (reconcile / 休眠 / PR 監視)"]
    Hook --> DB
    DB --> Picker
    DB --> Watch
    Provider --> Picker
    Provider --> Watch
  end

  subgraph L3["3. 委譲・クロスレビュー・引き継ぎ"]
    WT["agent-worktree"]
    RevOnce["agent-review-once (read-only 異種実行)"]
    Handoff["agent-session handoff (Claude <=> agy)"]
    WT --> DB
    Handoff --> DB
  end

  subgraph L4["4. 日次自動化"]
    Crawl["issue-crawl (AGENT_ROLE_CRAWL -> agent-worktree)"]
    Crawl --> WT
  end

  Config --> WT
  Config --> RevOnce
  Config --> Crawl
```

## 1. Harness 共有と展開

### 単一ソース構造

共通規範と手順の二重管理を避けるため、グローバル指示は `dot/agent/AGENTS.md` に置き、共通の rules・skills は既存の `~/.claude/` 展開を保ったまま `dot/claude/{rules,skills}` を単一ソースとして `agy` 側へ同期する（Claude 専用の rule・skill は同期時に除外する）。

| 配置 | 役割 | 展開先（`bin/deploy.sh`） |
|---|---|---|
| `dot/agent/AGENTS.md` | 両 agent 共通のグローバル指示（応答言語・出力の簡潔さ等） | `~/.gemini/config/AGENTS.md` および `~/.claude/AGENTS.md`（symlink） |
| `dot/claude/rules/` | 共通および Claude 専用の規範 | `~/.claude/rules/`（`MergeLinkMap` で link）および `~/.gemini/config/rules/`（`bin/lib/agy-rules-sync.sh` が frontmatter を変換した実ファイル。Claude 専用 rule は除外） |
| `dot/claude/skills/` | 共通および Claude 専用のワークフロー skill | `~/.claude/skills/`（`MergeLinkMap` で link）および `~/.gemini/config/skills/`（`bin/lib/agy-skills-sync.sh` による実ファイルコピー。Claude 専用 skill は除外） |
| `dot/claude/` | `rules/`・`skills/` 以外の Claude 固有（`CLAUDE.md`、`settings.json`、`agents/*.md` 等） | `MergeLinkMap` → `~/.claude/`（`settings.json` は `MergeLinkSkip` で除外され、`bin/dotrc-settings-sync` により実ファイルが生成される） |
| `dot/gemini-config/` | Antigravity 共通（`hooks.json`、`agents/*.md`） | `MergeLinkMap` → `~/.gemini/config/` |
| `dot/agy-cli/` | Antigravity CLI 固有（`settings.json`） | `MergeLinkMap` → `~/.gemini/antigravity-cli/`（`settings.json` は `MergeLinkSkip` で除外され、`bin/dotrc-settings-sync` により実ファイルが生成される） |

`~/.gemini/antigravity-cli/` にはランタイム管理領域（`bin/`, `brain/`, `builtin/`, `conversations/`, `daemon/`）が同居するため、`~/.claude/` と同じくディレクトリ丸ごとではなく `MergeLinkMap` でエントリ単位に展開する。ツールによって書き換えられる `settings.json` は両ディレクトリとも `MergeLinkSkip` で symlink 対象から外されており、共通設定とマシンローカルの overlay を合成した実ファイルが書き出される（同期の契機や合成規則は [machine-local-config-overlay.md](machine-local-config-overlay.md) を参照する）。

### `AGENTS.md` と `CLAUDE.md` の乖離抑止

正典を常に `AGENTS.md` 1 本に統一し、`CLAUDE.md` 側には Claude Code の `@AGENTS.md` インポート構文だけを置く。生成スクリプトや二重編集を排除することで乖離を構造的に防ぐ。

- リポジトリルート（`dotrc`）: 規約本文を `AGENTS.md` に移し、`CLAUDE.md` は `@AGENTS.md` の 1 行だけにする。`agy` は `AGENTS.md` を直接読み込み、Claude Code は `CLAUDE.md` から `@AGENTS.md` を展開して同じ本文を読む。
- グローバル: `dot/agent/AGENTS.md` を `~/.gemini/config/AGENTS.md` と `~/.claude/AGENTS.md` の両方へ symlink し、`dot/claude/CLAUDE.md` は先頭に `@AGENTS.md` を置いて Claude 固有の注記（モデル特有の verbosity 抑制等）だけを下に残す。

### Git 安全ガードの両対応

- `githooks/pre-commit`（main working tree の統合先 branch への直接 commit 拒否）: 現行は `CLAUDECODE` 環境変数のみを判定しているため、`agy` が設定する `ANTIGRAVITY_AGENT`（非空）も対象に加える。
- worktree 共有 `git stash` の保護: `bin/git-wt-stash` による worktree 単位の分離（生の `git stash` を deny、`git-wt-stash` を allow）へ移行する方針のため、stash を判定する `PreToolUse` スクリプトは持たない。`dot/agy-cli/settings.json` 側にも同じく `command(git stash)` の deny と `command(git-wt-stash)` の allow を置く。

### Agent 固有の差異への対処

- Rules の frontmatter 差: `agy 1.5.25` の実測では、`AGENTS.md` は frontmatter 無しで常に読まれる一方、`rules/*.md` は frontmatter 無しや Claude の `paths:` 形式を黙って無視する（`trigger: always_on` と `trigger: model_decision` + `description:` がロードされ、`trigger: glob` は `read_file` では発火しなかった）。したがって `dot/claude/rules/` は Claude 形式のまま単一管理し、`bin/deploy.sh` が `~/.gemini/config/rules/` へ展開する際に frontmatter を変換して書き出す（無指定 → `trigger: always_on`、`paths:` 付き → `trigger: model_decision` + `description:`）。
- Skills の配置形式差: `agy` は起動時の skill 一覧注入は symlink 越しでも成功する一方、遅延読み込みで `read_file` が `~/.gemini/config/skills/` 配下から外へ解決される symlink（ディレクトリ・ファイル双方）をハードコードされた保護境界で拒否する。そのため `bin/deploy.sh` は `bin/lib/agy-skills-sync.sh` で `dot/claude/skills/<name>/` を実ファイルのコピーとして再帰同期（内部 symlink も実体化し `.dotrc-agy-generated` マーカーを付与）する。`agents/`・`AGENTS.md`・`hooks.json` の symlink は影響を受けないため symlink のまま維持する。
- Subagent 定義: Antigravity の `agents/*.md` は `subagent: true`, `mainAgent: false`, `tools: [...]` を要求し、`model` フィールドを持たない（`invoke_subagent` の `Model` 引数 `pro` / `flash` / `flash_lite` で指定）。共通スキル本文では上位 tier / 標準 tier / 軽量 tier の役割名で記述し、各 agent 固有の対応表を 1 箇所に集約する。
- Permissions（`dot/agy-cli/settings.json`）: `dot/claude/settings.json` と同じ最小権限ポリシー（`gh-*` / `agent-*` / `git-reap-gone` / `git-wt-stash` / 検証コマンドを allow、`.env` 読み取りや `git stash` / `git push -f` 等を deny）を Antigravity の `command(...)` / `read_file(...)` / `write_file(...)` 形式で定義する。`agy 1.5.25` の実測で `write_file(**)` はパスにマッチせず素通りし、`write_file(*)`（単一 `*`）がハードブロックしたため、パスワイルドカードには単一 `*` を使う。

## 2. 統一セッション台帳（`src/agent-queue`）

### スキーマ拡張と Provider 抽象

既存の 2 軸状態モデル（作業軸 `done_at` / プロセス軸 `terminated_at`。[claude-queue-lifecycle.md](claude-queue-lifecycle.md)）を維持したまま、`sessions` テーブルに `agent TEXT NOT NULL DEFAULT 'claude'` 列を追加する（既存行は migration で `'claude'` 扱い）。agent 固有処理は `internal/provider` interface へ隔離する。

| 責務 | `claude` provider | `agy` provider |
|---|---|---|
| Hook payload 正規化 | snake_case (`session_id`, `transcript_path`, `hook_event_name`) | camelCase (`conversationId`, `rootConversationId`, `transcriptPath`, `hookEventName`, `lastUserInput`) |
| 自分の session ID 環境変数 | `CLAUDE_CODE_SESSION_ID` | `ANTIGRAVITY_CONVERSATION_ID` |
| 生存確認（reconcile） | `claude agents --json` | `tmux list-panes` + pane 配下の単一 `agy` プロセス（`/proc`）確認 |
| タイトル抽出（`label`） | transcript 末尾 `ai-title` / 初回 `user` | `agy conversations list` の AI タイトル、または transcript の `USER_INPUT`（`<USER_REQUEST>` 抽出） |
| 実在確認（resume 前） | transcript jsonl + cwd | `~/.gemini/antigravity-cli/conversations/<id>.db` + cwd |
| 再開コマンド | `claude --resume <id> [msg]` / `claude --bg --resume <id> [msg]` | `agy --resume <id>` / PR 監視配送時は `agy --resume <id> -i "<msg>"` |
| 休眠時の停止 | interactive: SIGTERM + pane 閉鎖 / bg: `claude stop` | SIGTERM + pane 閉鎖（表示中 window は skip） |

`agy` のプロセスと resume に関して実測で得た前提を設計に組み込む。tmux pane 内の `agy` は pane の shell（`bash`）直下に単一プロセス（`comm == "agy"`）として動くため、`/proc` 走査で pane と生存を確定できる。また、`agy --resume <不在 ID> -p "..."` は exit 1 で落ちる一方、対話形 `agy --resume <不在 ID> -i "..."` はそのまま新規セッションを開いてしまうため、picker と PR 監視は resume 前に必ず `conversations/<id>.db` の実在を確認する。

### `agy` の Hook マッピングと欠落イベントへの対処

`~/.gemini/config/hooks.json` から `agent-queue hook --agent agy <Event>` を呼ぶ。`PreToolUse` は空 JSON `{}` を返すとツール実行を deny する仕様のため、`agent-queue` の追跡には登録しない。

- `SessionStart` → `working`（+ 同 `$TMUX_PANE` の他 live session を `ForcedEnd`）
- `PreInvocation` → `working`（`UserPromptSubmit` 相当。PR 監視の配送確認イベントにも使う）
- `PostToolUse` → `working`
- `Stop` → `idle_done`

hook 側では次の 2 つのフィルタを必ず通す。

- subagent 除外: `conversationId != rootConversationId` の payload は subagent 由来なので無視する。
- 非対話 `-p` 隔離: `agy -p` でも `hooks.json` が発火し `$TMUX_PANE` を継承するため、`agent-review-once` や `issue-crawl` 等の `-p` 呼び出し側は `env -u TMUX_PANE AGENT_QUEUE_IGNORE=1` を付けて起動し、hook 側は `AGENT_QUEUE_IGNORE=1` なら即終了する（呼び出し元 pane の L3 `ForcedEnd` 誤発火と台帳汚染を防ぐ）。

`agy` に存在しない 2 つの hook は推測で補わず、次の規則で扱う。

1. `PermissionRequest` 不在: `agy` では `working` / `idle_done` / `gone` で運用し、将来 `agy` に該当イベントが追加された時点で adapter に足す。
2. `SessionEnd` 不在: プロセス軸の `gone` 化は `reconcile`（picker 起動時・`watch` 定期実行）と同 pane 次回 `SessionStart` の `ForcedEnd` が担う。作業軸の `done` 化は推測せず、picker の `ctrl-x`、`agent-queue done`、`agent-stop-bg` の明示操作に限る。
3. provider 独立 reconcile: 片方の provider の生存確認が失敗しても、もう片方の session は道連れにせず独立して reconcile する。

### Picker 表示と `annotate`

- 既存の隠し列（6〜9 列目）のインデックス契約を壊さないよう、agent 識別タグ（`[C]` / `[G]`）は 1 列目または title 列先頭へ置き、fzf の `--nth` 検索対象に含める。
- `agent-queue pin` / `memo` / `unpin` / `follow` / `unfollow` は `--session` 省略時に `ANTIGRAVITY_CONVERSATION_ID` → `CLAUDE_CODE_SESSION_ID` の順で解決する（`bin/lib/agent-role.sh` と統一し、Claude 由来 env の継承誤判定を防ぐ）。

## 3. 委譲・クロスレビュー・セッション引き継ぎ

### `agent-worktree`（委譲）と `agent-spinoff`（切り出し）

worktree 作成（`<main-top>/.worktrees/<name>`）・`git fetch`・base 解決・`--seed`・`dotrc.worktreeSeed`（未設定の repo では旧来の `.claude/worktree-seed` / `.agent/worktree-seed`）・`/.delegate/` exclude 登録・`mise exec -C` は両 agent で共通化する（[claude-tmux-worktree.md](claude-tmux-worktree.md)）。

| 項目 | `--agent claude` | `--agent agy` |
|---|---|---|
| 無人委譲（既定） | `claude --bg --permission-mode auto` | detached tmux session (`<repo>_<name>`) 内で `agy -i "<prompt>"`（対話モードの既定が Auto mode） |
| 人間同席（`--tmux`） | detached tmux session 内で `claude --permission-mode acceptEdits` | detached tmux session 内で `agy --mode accept-edits -i "<prompt>"` |
| 親子 link 記録 | banner の short ID で `agent-queue link`（`--tmux` では未記録） | 無人委譲時のみ起動 env（`AGENT_DELEGATOR_SESSION_ID`, `AGENT_DELEGATE_REPO`, `AGENT_DELEGATE_BRANCH`）を子へ渡し、初回 `SessionStart` hook が自動 `link`（`--tmux` 人間同席では未注入とし `agent-stop-bg` から保護） |
| 停止・完了 | `agent-stop-bg <id>`（`done` + `claude stop`） | `agent-stop-bg <id>`（`done` + 該当 pane/プロセスの SIGTERM 停止） |
| 切り出し（`agent-spinoff`） | `CLAUDE_CODE_*` 剥離 + detached tmux window | `ANTIGRAVITY_*` 剥離 + detached tmux window（`agy -i "<prompt>"`） |

`agy` の `-p` と `-i` はプロンプト文字列をフラグ値として取るため、常に `-i "<prompt>"` / `-p "<prompt>"` の形で渡す。

`agent-worktree` が `agy` を起動する両経路（無人・`--tmux`）では、`--settings '{"trustedWorkspaces":["<wt_path>"]}'` を渡して worktree をその起動に限って信頼済み workspace とする。親リポジトリが `~/.gemini/antigravity-cli/settings.json` の `trustedWorkspaces` に入っていても配下の `.worktrees/<name>` は未信頼扱いになり、未信頼ディレクトリで `agy -i` を起動すると確認画面が出て、初回ターンの全 hook payload で `cwd` が `""`（`workspacePaths` が `[]`）になる（実測: 確認画面が出る起動では初回ターンの `cwd` が空、同じ起動に `--settings` で当該 worktree を渡すと確認画面が出ず初回ターンの `SessionStart` から `cwd` が worktree パスになる）。委譲は初回ターンで作業を完結するため `agent-queue` の DB で `cwd` が NULL のまま残り、`--repo-scope` picker（`C-q q`）から委譲先が消える。`--settings` は 1 回の起動だけに効いて `~/.gemini/antigravity-cli/settings.json` へ保存しないため、毎回新しく作られる worktree を永続設定ファイルを書き換えずに信頼できる。

同じ `--settings` に、本体 repo の共有 git dir（`git rev-parse --git-common-dir`、以下 `<common>`）へのサンドボックス grant も `permissions.allow` として載せる。`agy` の auto mode はコマンドをサンドボックス内で実行し、そこから見えるのは workspace（worktree）などに限られる。worktree の `.git` ファイルが指す `<common>/worktrees/<name>` はその外にあるため、grant が無いと worktree 内の git はすべて `fatal: gitfile does not point to a valid repository` で失敗する。`permissions.allow` の `read_file(<path>)` / `write_file(<path>)` はサンドボックスのファイル grant に変換される（glob の対象は無視される）。grant は `bin/lib/agy-git-grants.sh` が組み、linked worktree で起動する他の経路（`agent-session` の handoff `--launch`、`agent-review-once`）も同じものを使う。

- 読み取りは `<common>` 全体に与える。
- 書き込みは commit・fetch・push が書く `<common>/objects`・`<common>/refs`・`<common>/logs` と worktree 自身の admin dir に限る。`<common>/config` と `<common>/hooks` へは書かせない。どちらもサンドボックスの外で後から解釈・実行される（hook、`core.hooksPath`、`core.fsmonitor` 等）ため、ここに書けるとサンドボックスを越えたコード実行になる。admin dir はファイル単位でなくディレクトリごと与える。git は `index.lock` 等を作って rename で置き換えるため、ファイル単位の grant では書けない。admin dir の `commondir` を書き換えられることになるが、worktree の `.git` ファイル自体が書き込み可能な workspace 内にあり、git の向き先は元から変えられるので、新しい到達先は増えない。`git push -u` は push 自体は成功するが upstream を記録できず、packed ref の削除（`git fetch --prune` 等）は `<common>/packed-refs` を書き換えられずに失敗する。
- read-only の経路（`agent-review-once`）には読み取りだけを与える。
- grant の対象パスは worktree の `.git` ファイルと admin dir から引くので、前の session が書き換えた値で別の場所を開けないよう、`git worktree add` が作る形（admin dir が `<common>/worktrees/<name>` にあり、その `gitdir` ファイルがこの worktree の `.git` を指し返す）のときだけ grant を出す。
- `--settings` の `permissions.allow` は settings.json の allow を置き換える（`deny` だけを渡したときは allow が、`allow` だけを渡したときは deny が settings.json のまま残る）。そのため settings.json の allow を読んで先頭に連結して渡す。settings.json が読めないときは、ユーザーの allow を黙って落とさないよう起動前に失敗させる。

経緯と実測: [agy-sandbox-worktree-git-common-dir.md](../incidents/agy-sandbox-worktree-git-common-dir.md)

完了報告は Claude 同士の委譲では引き続き `SendMessage` も併用しつつ、`agy` 委譲および異種エージェント委譲（Claude ↔ `agy`）の無人委譲（既定、`--tmux` 無し）では `.delegate/report.md`（構造化報告）＋ `agent-queue memo`（要約・PR URL）を共通プロトコルとし、親への完了・質問・中断の通知と親の自動起床は統一受信トレイ（`agent-queue send` / `inbox` / `wait` と `agent-queue watch` の自動配送）が担う（[agent-queue-inbox.md](agent-queue-inbox.md)）。`--tmux` の人間同席セッションでは、誤って無人完了・自動停止（`agent-stop-bg`）の対象にならないよう `## 委譲元` の報告先メタデータのみを残し、`.delegate/report.md`・`agent-queue memo`・`agent-queue send` 指示は注入しない。

### クロスレビュー・セカンドオピニオン（`bin/agent-review-once`）

read-only・ephemeral・構造化出力固定の異種 agent 呼び出しラッパー `bin/agent-review-once` を設ける。入力・出力・終了コード・安全の境界の契約は `bin/agent-review-once` のヘッダが正典である。

- 用途: 実装後に `review-specialist` が呼ぶ専門レビュー 4 観点（`pr-test-analyzer` / `silent-failure-hunter` / `type-design-analyzer` / `comment-analyzer`、該当変更時のみ、`AGENT_ROLE_REVIEW=opposite`）および行き詰まり診断の `second-opinion`（`AGENT_ROLE_SECOND_OPINION=opposite`）で異種 agent を単発実行する（`local-review-loop` のレビュー役・修正役は実行セッションと同一 agent の subagent で動く）。
- allowlist 境界: 素の `agy -p *` / `claude -p *` は allow せず、`agent-review-once *` のみを allow する。
- read-only と構造化出力: `agy` 側は `env -u TMUX_PANE AGENT_QUEUE_IGNORE=1 agy --sandbox --settings '{"permissions":{"deny":["write_file(*)"]}}' --output-format json --json-schema <schema> -p "<prompt>"` で実行する（`--mode plan` はソフト延期のためハード境界に使わない）。
- 独立性: PR 番号や一時ディレクトリ配下のブリーフファイルのみを受け取り、author の意図や HOW を渡さない。
- 観点粒度の柔軟性: 観点指定は単一観点・複数観点まとめの双方を受けられる形にし、1 観点ずつの指摘の深さと 1 回まとめの token 効率を Claude / Gemini AI Ultra の実枠で観測して選べるようにする。
- 失敗の扱い: 非 0・タイムアウト・スキーマ不一致では空結果を返さず非 0 で終わり、呼び出し側の同一 agent subagent へフォールバック可能にする。空の findings 配列は、レビューが最後まで走り出力の検証を通ったときだけ意味を持つ。
- 失敗の種別: stderr の最後の 1 行に `agent-review-once: failure: <種別>: <メッセージ>` を出し、枠切れ・認証・モデル・timeout・スキーマ不一致を後から見分けられるようにする。timeout は終了ステータスから、スキーマ不一致は出力の形から決めるが、枠切れ・認証・モデルの区別は agent のエラー文言の照合に頼る。文言は agent の契約ではなく変わりうるので、照合できないものは `other` に落とし、メッセージの抜粋を必ず残す。終了コードは種別ごとに分けない（種別は記録のためのもので、呼び出し側の分岐には使わないため）。
- 出力の検証: agent に渡す schema（`bin/lib/review-findings-schema.json`）の観点の列挙を、要求した観点に絞る。agent の出力も `bin/lib/review-findings.jq` で、鍵と型が schema どおりで観点が要求したもののどれかであることを確かめる。agent が schema を守る保証は無く、壊れた出力を指摘として通さないため。jq の定義や schema が読めないときは agent を起動せずに止める（exit 6）。
- PR の取得: PR はホスト側で gh から取得してデータとして渡す。渡すのは title・base branch・head commit・diff だけで、PR 本文は渡さない（第三者が書けるテキストで、レビューに要らず、仕込まれた指示に従う入口を 1 つ減らせるため）。head commit と base branch を diff の取得の前後で読み、食い違えば止める（exit 2）。食い違ったまま head commit を付けると、別の版の diff を今の head のレビューとして扱いうるため。リトライはせず呼び出し側の再実行に任せる。
- 増分の範囲（`--since` / `--increment`）: 既存 PR に修正を積んでレビューし直すとき、範囲を「`<sha>` の後に PR が足した分」に絞る。前の周回でレビュー済みの部分を全観点で見直すと、修正を積むたびに PR 全体と同じだけ消費するため。増分の外への影響は PR 全体を見るレビュー役が拾う。増分は `git diff <sha> <head>` ではない。base を PR へ merge すると、その diff には base 側の無関係な変更が混ざるため。`<sha>` に今回取り込んだ base を merge した tree（`git merge-tree --write-tree`）と head の差分を取り、PR 側の新しい commit と衝突解消だけを残す。この計算は 1 箇所にあり、`review --since` が agent に渡す diff と、`--increment` が subagent へ渡す範囲（`bin/review-specialist` が使う）が同じになる。祖先でない・commit がローカルに無い・head と base の merge base がローカルで求まらない・merge が衝突するときは全体へ黙って広げず exit 7 で止め、全体へ戻すかは呼び出し側が決める。増分が空なら `--increment` は exit 8 を返し、呼び出し側が専門レビューを skip する。
  実例: dotrc/docs/incidents/rereview-reruns-specialist-review.md
- 一時ディレクトリ: 出力 dir は `agent-review-once --new-dir` が作る。手順に `printenv` / `mkdir` / `mktemp` を置くと、allowlist に無いコマンドや変数展開を含むコマンドで人間不在の session が承認待ちで止まるため、allow 済みのラッパーへ寄せる。`--increment` の出力先とブリーフファイルは `/tmp` と `$HOME/.claude/jobs` の下に限る。`TMPDIR` 等の env から基準を取らないのは、呼び出し側が `~/.config` のような場所へ向けられるため。この制限は任意のパスへ書かせない・読ませない摩擦であって、硬い境界ではない。
  実例: dotrc/docs/incidents/codex-dir-steps-moved-into-wrapper.md
- 観点の定義の版: 解決順は、`AGENT_REVIEW_PLUGIN_ROOT`（設定時は他より優先し、版 dir が無ければ exit 3）→ `${CLAUDE_CONFIG_DIR:-~/.claude}/plugins/installed_plugins.json` が記録する pr-review-toolkit の user scope の install（ちょうど 1 件）の `installPath` → plugin cache の最大版（`sort -V`）→ 組み込み基準。`installPath` を使うのは、Claude Code の session 内で動く toolkit agent が読む定義と揃えるため。エントリがあるのに読めない・JSON でない・user scope が 0 件か複数・`installPath` が使えないときは、別の版へ黙って落ちず止める（exit 3）。cache の最新版へ落ちるのはエントリ自体が無い（null・空配列を含む）ときだけで、落ちた先を stderr に出す。plugin が無い環境では組み込みの簡潔な基準で走り、出力の `definition_source` に残す。

既知の限界: head と base が取得の前後で一致しても、diff がその版のものとは限らない（head が A→B→A と動く場合や、GitHub が push の後で diff を非同期に再計算する間）。この窓は塞いでいない。また、観点の定義を読む場所は env（`AGENT_REVIEW_PLUGIN_ROOT`・`CLAUDE_CONFIG_DIR`）で変えられるので、環境を制御できる呼び出し側には任意のファイルを agent へ送る経路が残る。

### Claude ⇔ `agy` セッション移行（`agent-session handoff`）

両 CLI の内部セッションストア形式は非互換かつ非公開契約のため、生ファイルの直接相互変換は行わず、構造化サマリによる引き継ぎを正典とする。生の直近やり取りを丸ごと転載すると移行先のコンテキストを冗長に圧迫するため、要約済みの構造化サマリだけを渡す前提にする。

```
agent-session handoff [--to claude|agy] [--mark-done] [--launch] [<session-id>]
```

1. 事実収集とサマリ生成: 対象セッション（Claude の `projects/*/<id>.jsonl` または `agy` の `brain/<id>/.system_generated/logs/transcript.jsonl`）から、git 状態（repo / worktree / branch / `git status` / 直近 commit）を決定論的に収集し、軽量モデルによる要約で構造化サマリ（最初の依頼、主要な決定事項・HOW と制約、実施済み変更と関連ファイル、残タスク・未解決の質問、元 transcript への read-only ポインタ）を生成する。
2. 保存: 生成したサマリを `${XDG_STATE_HOME:-$HOME/.local/state}/agent-handoffs/<repo>/<timestamp>-<short-id>.md` に保存する（repo 外配置で `git status` を汚さない）。
3. 移行先起動: `--launch` 指定時は同じ cwd の正準 tmux session に新 window を開き、移行先 agent へサマリファイルを読んで引き継ぐ初期プロンプトを渡して起動する。`--mark-done` 指定時は移行元を `agent-queue done` で閉じる。
4. picker 連携: `agent-queue picker` に移行キー（例: `ctrl-s`）を割り当て、選択中セッションを反対側の agent へ 1 操作で引き継げるようにする。

## 4. 日次自動化（`issue-crawl` / systemd units）

日次自動化は `issue-crawl` と `agent-queue-watch` が担う。

- `issue-crawl`（[agent-issue-workflow.md](agent-issue-workflow.md)）: クラスタリングの判断を `AGENT_ROLE_CRAWL` で解決した agent に、グループ委譲を `agent-worktree --agent <AGENT_ROLE_DELEGATE の解決結果> --model heavy` に任せる。クラスタリングの agent は tool なしで判断（操作の計画）だけを返し、`issue-crawl` が計画を検証して `gh-issue-group` で書く。agent 種別ごとに許可設定の効き方が違っても、書き込み経路を agent に渡さない形で境界をスクリプト側に持たせるためである。無人起動ゲートは解決結果で切り替え、`claude` は `agent-queue daemon-running`、`agy` は既存 tmux server の生存確認とし、systemd service の環境変数を新規 daemon / server へ持ち込まない不変条件を維持する。
- systemd user units: `dot/systemd-user/agent-queue-watch.{service,timer}` へ移行し、`issue-crawl.service` は内部呼び出しを `agent-*` へ更新する。

## 段階的な移行順（依存関係）

各段階は独立した PR として検証・merge する。既存の保証を落とさないよう、移動・置き換えの前に旧側の暗黙保証を列挙する（`removal-inventory.md`）。

1. **Phase 1（Harness 共通化と役割設定基盤）**: `dot/agent/AGENTS.md` と `dot/claude/{rules,skills}` の共通化、`dot/gemini-config/`・`dot/agy-cli/` の構成整備と `bin/deploy.sh` 拡張（`rules/*.md` frontmatter 変換含む）、`dotrc` ルートの `AGENTS.md` 化と `CLAUDE.md` の `@AGENTS.md` 参照化、`githooks/pre-commit` の `ANTIGRAVITY_AGENT` 対応、`bin/lib/agent-role.sh` 追加、各種テスト拡張。
2. **Phase 2（`agent-queue` マルチエージェント化）**: `src/claude-queue` → `src/agent-queue`、`bin/claude-queue` 互換 symlink、`sessions.agent` 列と `internal/provider`（`claude` / `agy`）導入、`agy` hook 受信・subagent/print フィルタ・タイトル抽出・tmux/proc ベース reconcile・picker 表示と `agy --resume` 到達・`ANTIGRAVITY_CONVERSATION_ID` 解決・休眠・PR 監視自動再開。
3. **Phase 3（委譲・クロスレビュー・引き継ぎ）**: `agent-worktree` / `agent-stop-bg` / `agent-spinoff` / `agent-review` の実装と旧名互換 symlink、`bin/agent-review-once` と専門レビュー / `second-opinion` のクロスレビュー対応、`bin/agent-session handoff` と picker 連携、共通スキルの `agent-*`・モデル tier 抽象化。
4. **Phase 4（日次自動化のマルチエージェント化）**: `issue-crawl` の `AGENT_ROLE_CRAWL` 対応と tmux server ゲート、`dot/systemd-user/` ユニット移行。
