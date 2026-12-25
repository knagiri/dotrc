---
name: my-create-pr
description: コンテキストに基づいた説明付きで GitHub Pull Request を作成する
allowed-tools: Bash(git status *), Bash(git diff *), Bash(git log *), Bash(git rev-parse *), Bash(git fetch origin *), Bash(review-push *), Bash(git ls-files *), Bash(gh repo view *), Bash(gh-pr-create *), Bash(node_modules/.bin/textlint *), Bash(echo *), Read, Write, Glob, Grep, AskUserQuestion
---

## Pre-fetched context

!`git rev-parse --abbrev-ref HEAD`
!`git status --short`
!`git ls-files ':(top,icase).github/pull_request_template.md' ':(top,icase).github/pull_request_template/*.md' ':(top,icase)pull_request_template.md'`

## Instructions

Pull Request の作成は **手順 A（下書きの作成: 手順 1〜6）** と **手順 B（Push と PR 作成: 手順 7）** の 2 段階に分かれる。本文確認のためのユーザー介入は行わない（手順 2 の未コミット変更チェックは別ゲートとして維持する）。

- 呼び出し側が下書きの確認（`local-review-loop --draft <file>` 等）を挟むときは、手順 A で title と本文の下書きを一時ファイル（`$CLAUDE_JOB_DIR` 配下など repo 外）へ書き出して返し、確認が終わってから手順 B を実行する。
- 対話の session でこの skill を単独で使うときは、手順 A から手順 B まで続けて実行してよい（merge には PR の収束の記録が要るため、レビューを経ない PR は merge まで進まない）。

### 手順 A: 下書きの作成

1. **コンテキスト収集**: base ブランチを決め、その **remote ref** を基準に diff / commit log を集める。

   - **base の決定**: ユーザーが base を明示していればそれを優先する。無ければ `gh repo view --json defaultBranchRef --jq ".defaultBranchRef.name"` で既定ブランチを取得する。既定ブランチ名は repo ごとに異なる（`main` とは限らず `develop` 等もある）ため、ブランチ名を決め打ちにしない。
   - **remote ref の更新**: `git fetch origin <base>` を実行する。
   - **収集**: 以下を実行する。
     - `git log --oneline origin/<base>..HEAD`
     - `git diff --stat origin/<base>...HEAD`
     - `git diff origin/<base>...HEAD`

   ローカル追跡ブランチ（`main` / `develop` 等）を diff の基準に使わないのは、`git fetch` しても
   ローカル側は merge されず古いままになりうるためで、古い基準で取った diff には base 側で進んだ
   無関係な変更が混ざり、PR 説明が別作業の内容で汚染される。diff に 3 点表記（`...` = merge-base
   からの差分）を使うのは、GitHub の Files changed と一致させ、base 側の後続コミットを PR の変更として
   取り込まないため。

2. **未コミットの変更**: 上の `git status` に出力がある場合、コミットするか・無視するか・中止するかをユーザーに確認する。回答があるまで先に進まない。
   - **コミットした場合の再収集**: ここでコミットすると HEAD が進み、手順 1 で集めた `git log` / `git diff` の結果が古いままになる。その状態で手順 4 の本文ドラフトへ進むと、実際にはコミット済みの変更が本文に反映されない。手順 3 へ進む前に、手順 1 の収集（`git log --oneline origin/<base>..HEAD` / `git diff --stat origin/<base>...HEAD` / `git diff origin/<base>...HEAD`）だけを再実行する（base の決定・`git fetch` はやり直し不要）。

3. **PR テンプレート**:
   - 上の `git ls-files` 出力にテンプレートがあれば `Read` で読み込み、見出し・構成順序・HTML コメント (`<!-- -->`) はそのまま維持する。
   - テンプレートが無い場合は本文を `## Summary`（diff から）→ `## Why`（あれば）→ `## Refs`（参照リンクがあれば）の順でフォールバック構成にする。セクション見出しは英語のまま。

4. **本文ドラフト**: 以下の構成ルールに従って本文を作成する。
   - **一次ソースは diff/commit/変更ファイル**。本文の骨格は手順 1 で収集した `git diff origin/<base>...HEAD` と `git log --oneline origin/<base>..HEAD` から組み立てる。
   - **会話からの情報は why に限定する**。why = diff/commit log を読んだだけでは推測できない動機・設計判断・制約・背景（例: なぜ今やったか、代替案を退けた理由、関連 incident、依存する締切）。
   - **会話中の造語・略語は本文に持ち込まない**。diff/commit/code に同じ語が存在しない限り使わない。書く必要があれば一行で定義を補う。
   - **参照リンク（Issue / docs / 関連 PR）は持ち込み OK**。会話で言及されたものを積極的に含める（ただし規約で非公開 issue 番号・URL の露出が禁じられている repo では載せない）。
   - **PR 作成前に後回しにした指摘の記録**: PR 作成前のレビューで後回しにした指摘があれば、その記録を下書きに含める（非公開 issue の番号・URL や勤務先由来の具体名は書かない）。
   - タイトル: Conventional Commits 形式で日本語で記述する。`type(scope)` トークンは標準形（`feat`, `fix` 等）のまま維持し、ローカライズするのは description 部分のみ。

5. **Self-check**: ドラフトを読み返し、以下 3 観点で点検する。問題があれば自分で直す。block しない、ユーザーには確認しない。再度 self-check を回す必要はない。
   - **裏付けスキャン**: 本文の技術用語・固有名詞・主張を一つずつ取り上げ、`git diff` / commit message / 変更ファイル / 参照リンク先のドキュメントのいずれかに同じ語または同等の概念が存在するか確認する。存在しないものは削除するか一行で定義を補う。
   - **会話依存スキャン**: 「あの」「例の」「先ほど」「セッション中で議論した」のような会話前提を示す表現が残っていないか確認。残っていれば独立して読める形に書き直す。
   - **why の有無**: diff からは読み取れないが書ける why があれば補う。無理に書かない。

6. **文体 lint**: repo が textlint の設定を tracked で持つときだけ、本文を textlint に掛ける。手順 5 と同じく block しない、ユーザーには確認しない。
   - **発火条件**: `git ls-files ':(top).textlintrc*'` の出力が空なら段ごと飛ばす。`:(top)` で repo root 基準に固定する（Pre-fetched context の PR テンプレート検出と同じ書き方）。
   - **検査**: repo root から、本文を標準入力で渡す。本文をファイルとして repo 内に置くと作業ツリーを汚すため。

     ```
     node_modules/.bin/textlint --stdin --stdin-filename pr-body.md --ignore-path /dev/null <<'PR_BODY_EOF'
     <body>
     PR_BODY_EOF
     ```

     `--stdin-filename` の拡張子で本文が Markdown として解釈される。インストール済みの版が `--stdin` / `--stdin-filename` を受け付けない場合は、本文を `$CLAUDE_JOB_DIR` 配下の一時ファイルに `Write` で書き、`node_modules/.bin/textlint --ignore-path /dev/null <そのパス>` で検査する。repo 内には書かない。
   - **`--ignore-path /dev/null` は必ず付ける**: repo の ignore 設定（`.textlintignore`）が本文のファイル名を除外対象に含むと、textlint は何も検査せず指摘ゼロ・終了コード 0 を返す。「検査したつもりで何も検査されていない」状態になり、出力からは区別できない。ファイルを渡す形で実際に起きるので、標準入力の形でも揃えて付ける。
   - **指摘の直し方**: 指摘があれば本文を自分で直す。`--fix` は使わない（ひらき系のルールが品詞を取り違えて置換することがあり、置換後の語を文に戻して読み直す必要があるため）。指摘に従わない箇所があれば、その理由を最終応答に書く。
   - **実行できなかった場合**: `node_modules/.bin/textlint` が無い（依存が入っていない worktree 等）、または終了コードが 2 以上（設定・ルールの読み込み失敗等の fatal）なら、検査を飛ばして先へ進み、飛ばした事実を最終応答に書く。検査していない本文を「指摘なし」と報告しない。

### 手順 B: Push と PR 作成

7. **表示 → Push → 作成**:
   - 確認済みの title と本文を画面に表示する（情報提供。block しない）。
   - 未プッシュのコミットがある場合（upstream 未設定、または `git log @{upstream}..HEAD` に出力がある）は `review-push -u origin HEAD` を実行する（push 時刻を `gh-await-reviews` 用に記録し、pre-push hook の有無を通知する。stdout に hook 関連の通知行が出たら最終応答へ残す）。
   - `gh-pr-create --title ... --body ... --base <手順 1 で決めた base>`（本文は `--body-file <file>` でも可）で PR を作成し、URL を返す。`gh-pr-create` は `gh pr create` を包む薄いラッパーで、フラグを素通ししたうえで repo の mise env（`GH_TOKEN`）だけを載せる（repo の個人 PAT は `MISE_ENV=gh` のときだけ読まれる `mise.gh.local.toml` にあり shell の env には載らないので、素の `gh pr create` は hosts.yml の token を使って権限エラーになるため。背景は `bin/lib/gh-mise.sh` のヘッダ。[gh-commands.md](../../rules/gh-commands.md) §1）。手順 1 で決めた base は既定ブランチを採った場合も含め常に明示する（省略すると base の決定が `gh pr create` 側の既定解決に委ねられ、手順 1 で集めた diff の基準と PR の base が一致する保証が無くなるため。明示しておけば gh 側の解決規則に依存せず両者が必ず揃う。既定ブランチと一致するケースでも明示は無害）。
   - push 失敗・PR 作成失敗時は素直に止めてエラーを表示する。skill 側でリトライしない。
