# `pr-review-loop` の設計判断

`dot/claude/skills/pr-review-loop/SKILL.md` の手順・不変条件を支える設計判断とその理由を記録する。
実行手順と契約の正典は `SKILL.md`・`reviewer-prompt.md`・`fixer-prompt.md` にある。

## プロンプト本文の外出し（`reviewer-prompt.md` / `fixer-prompt.md`）

レビュー役・修正役の subagent プロンプトは `SKILL.md` に同梱せず、同じ skill ディレクトリ内の別ファイル
（`reviewer-prompt.md` / `fixer-prompt.md`）に置く。orchestrator（親セッション）は可変パラメータと
「該当ファイルを最初に `Read` して手順どおり実行せよ」の指示だけを `Task` の `prompt` に渡す。

理由:

- `SKILL.md` に 50 KB 超のプロンプト本文を同梱すると、親セッションが skill を読み込んだ時点でコンテキストが
  一挙に膨張し（実測 +38.6k tokens）、200k tokens を超えたまま以降の全ターンが回る。
- 親が毎巡 `Task` の `prompt` 引数として長文プロンプトを出力し直すことで、output token（重み 5x）を毎回
  消費していた。
- 専用 agent 定義（`dot/claude/agents/`）へ移すと `pr-review-loop` 専用の内部部品が全セッションの agent 一覧に
  載るため、skill ディレクトリ内の参照ファイル＋`general-purpose` dispatch の形を採る。
- 参照先のパスは orchestrator が実行環境に応じて埋める（Claude Code では `~/.claude/skills/pr-review-loop/`、
  `agy` では `~/.gemini/config/skills/pr-review-loop/`）。なお Claude Code の `Read(**)` は cwd 外をカバーしないため、
  `defaultMode: auto` 以外のモードで承認プロンプトが気になる場合は `settings.json` へ
  `Read(~/.claude/skills/pr-review-loop/**)` を追加する余地がある。

実例: `docs/incidents/claude-usage-limit-token-surge.md`

## 1 巡目の専門レビューと汎用レビューの役割分担

1 巡目のみ、`pr-review-toolkit` の特化観点 4 種（`pr-test-analyzer` / `silent-failure-hunter` /
`type-design-analyzer` / 発火条件を絞った `comment-analyzer`）から該当するものだけを並列 dispatch する。
汎用レビューの `pr-review-toolkit:code-reviewer` は dispatch せず、その汎用観点（Project Guidelines /
Bug Detection / Code Quality）を `reviewer-prompt.md` の手順 3 に統合している。

理由:

- `code-reviewer`（Opus）とレビュー役（Opus）の両方が PR 全体の `gh pr diff` と `CLAUDE.md` を読んで汎用
  レビューを行う二重構造になっていた。
- `pr-review-toolkit:code-reviewer` のエージェント定義を `subagent_type` としてレビュー役と兼用する案は、
  同定義に「confidence ≥ 80 のみ報告（積極的フィルタ）」と「Markdown グルーピング出力」がハードコードされて
  おり、後述の coverage-first と verdict JSON 専用出力に真っ向から衝突するため採らない。
- `comment-analyzer` は「コメント / doc の追加があれば」という広い条件では 88% のタスクで発火していた。
  同エージェント本来の対象である「実装ロジック変更に伴うコメント・docstring の事実整合性」と「まとまった
  解説コメント」に絞ることで、単純な 1 行追記や軽微な doc 更新での不要な Opus 起動を避ける。

## 一次情報検証の 2 巡目以降レビュー役への統合（独立監査巡の廃止）

修正役がコードを変えた後の巡（`PRIOR_FIXES` が非空の巡）では、レビュー役へ過去の修正指示 `<PRIOR_FIXES>` を
渡し、手順 3.5（PR 全体 diff の再読込＋過去修正指示の条件・外部ライブラリ API 前提の一次情報検証）を通常の
レビュー巡の中で実行する。

理由:

- 収束判定の直前に独立した「監査巡」を別 dispatch する構成では、修正 1 回で収束する典型ケースで
  「1 巡目レビュー → 修正 → 2 巡目レビュー（問題なし）→ 同一 HEAD への監査巡」と、同じ commit に対して
  fresh な Opus が 2 連続で走っていた。
- 2 巡目以降のレビュー役も 1 巡目とは独立した fresh subagent であるため、同じ巡の中で `<PRIOR_FIXES>` の
  一次情報検証を兼ねることで、独立検証の保証を落とさず同一 HEAD への重複実行だけを解消できる。

実例: `docs/incidents/review-loop-own-fix-unverified.md`、`docs/incidents/claude-usage-limit-token-surge.md`

## coverage-first と `severity` / `confidence` の扱い

`reviewer-prompt.md` の手順 5 で「見つけたものをまず全件いずれかのバケットに載せる（coverage-first）」と
し、`severity` / `confidence` は報告専用でバケットの仕分けに使わない。

理由:

- 「保守的に報告せよ」「重大なものだけ報告せよ」といった severity フィルタ指示をモデルが literal に守ると、
  見つけていても報告件数が減って recall が落ちる（Anthropic 公式移行ガイドの指摘）。
- merge 前に gate を読む工程は無く、`blocker: false` に回した指摘はそのまま直されずに merge される。
  したがって仕分けの軸は妥当性・担当内外・人間の判断要否に置き、例外は 3 巡目以降の correctness / 安全性への
  絞り込みだけにする。

## レビュー役の「コードを変更しない」を tool 制限ではなく不変条件で担保する理由

両役とも `general-purpose` で起こすため dispatch ごとに tool を絞る手段が無い。専用 agent 定義の `tools:` で
縛る案は次の理由で却下済みである。

- レビュー役は `gh-pr-comments` / `gh-list-threads` / `gh pr diff` / `gh-pr-checks` を叩くため `Bash` が要る。
  `Bash` が残る限り `git commit` / `git push` / `gh-resolve-thread` には到達でき、`Edit` / `Write` だけを
  落としても機械的担保にはならない。
- `tools:` を列挙固定すると、将来の手順追加で必要なツールが列挙漏れによる silent failure を起こす。
- 機械的に縛るなら `PreToolUse` hook（レビュー役からの commit / push / resolve を deny）への昇格になるが、
  両役が同じ `general-purpose` のため hook 側で agent 種別から見分けられない。誤動作が未観測である間は、
  散文の不変条件と役割分離（commit / push / resolve を実行するのは修正役だけ）で運用する。

## 修正役が動かない巡の即時終端と `mergeable` / `ci_status` の責務分離

`findings_to_fix` と実行する処置がともに空の巡（修正役が動かない巡）は、次のイテレーションへ進めず、
その巡で収束（手順 3）または停止・報告（手順 4）へ終端する。あわせて、`mergeable` はレビュー観点の
判定に限定し、CI の `pending` 待ちや人の approval 待ちは `pr-automerge` と GitHub 側へ委ねる。

理由:

- 修正役が動かない巡では HEAD・PR 本文・thread のいずれも変わらないため、次巡のレビュー役を回しても
  同じ verdict が再生産されるだけで、最大 5 回の上限とコストだけが消費される。
- `ci_status: pending` や人の approval 待ちは後段の `pr-automerge`（auto-merge と branch protection）が
  待つ責務であり、レビューの合否（`mergeable`）へ混ぜると、CI の所要時間が長い repo や人間承認前提の
  PR で空回りが起きる。
- `ci_status: fail` には「PR 起因で直すもの」「担当外・外部要因で直せないもの」「意図した変更を検出する
  advisory / non-required な check の失敗」の 3 種が混ざる。前二者は `findings_to_fix` または
  `findings_gated`（`blocker: true, out_of_scope: true`）へ仕分けて前者は修正・後者は即停止へ流し、
  3 つ目だけは根拠付きで `findings_gated`（`blocker: false`）として `mergeable: true`・
  `approve_gate: ng:ci_check_failed` で収束させる。`pr-automerge` の `has_failure` ゲートは維持されるため、
  誤マージは起きず、レビュー完了の事実だけを正確に残せる。
- bot 指摘への処置（reply / resolve / PR 本文追記）だけでコードを変えなかった巡は、記録の残存を
  fresh なレビュー役で検証する保証を保ちつつ、コード修正の往復上限 5 とは別枠（ループ全体最大 2 回）で
  数える。
- 1 巡目のみの専門レビュー（手順 1）は diff しか読まないため、`gh-await-reviews`（手順 2.a-0）より前に
  実行し、全巡でレビュー役 dispatch の直前に `LAST_SEEN` を確定する。専門レビューの実行中に届いた
  コメントで `LAST_SEEN` が古くなり、手順 3.a が既読コメントを遅着と誤認する構造を断つためである。

実例: `docs/incidents/review-loop-non-fixing-rounds-exhaust-cap.md`
