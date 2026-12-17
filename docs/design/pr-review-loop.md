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

## 委譲元の確定事項の受け渡しと衝突時の扱い

`<SCOPE>` には担当領域の要約だけでなく、委譲プロンプトの確定事項（確定した仕様・挙動・閾値・合意済み文面・
編集箇所の限定・合意を要する doc の決定範囲）を原文で含める。不変条件が伏せるのは「なぜそう実装したか」という
author の実装意図や経緯であり、「何が決まっていて変えないか」という仕様の前提を伏せると、独立したレビュー役が
合意済みの決定を改善対象と誤認して覆す修正を出すためである。一方、専門レビュー agent（1 巡目）には引き続き
`<SCOPE>` を渡さず広く指摘を拾わせ、確定事項との仕分けはレビュー役に集約する。

レビュー役の `findings_to_fix` が `<SCOPE>` の確定事項や編集箇所の限定と衝突した場合、orchestrator は修正役へ
渡さず、また `detail` を即興で書き換えて流すこともしない。衝突した項目を `findings_to_fix` から外し、
`OPEN_BLOCKERS` に `out_of_scope: true` で登録する。

理由:

- orchestrator（実装者自身）が衝突した指摘を `blocker: false` として握り潰すと、独立レビューを迂回して自動
  マージする抜け穴が生まれる。
- 逆に、orchestrator が独断で `detail` を書き換えて修正役へ渡すと、独立したレビュー役の判断を上書きする形になり、
  書き換えの根拠も残りにくい。
- `OPEN_BLOCKERS` に `out_of_scope: true` で移せば、残る担当内修正や実行する処置・担当内 blocker・CI fail があれば
  次巡の fresh なレビュー役が確定事項と照らして独立に再判定でき、いずれも無ければ既存の担当外 blocker 打ち切りで委譲元へ返る。

実例: `docs/incidents/review-loop-fixed-decisions-conflict.md`
