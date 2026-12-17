---
name: repo-baseline
description: 新しい repo を作るとき、または remote・PR フロー・CI・doc の配置が欠けた既存 repo で作業していると気づいたときに、baseline の適用を提案・実行するのに使う。「repo を作って」「repo の初期設定」「baseline を当てて」「CI を用意して」系の依頼でも使う。
allowed-tools: Read, Glob, Grep, Bash(git rev-parse *), Bash(git remote *), Bash(gh repo view *)
---

# repo-baseline

repo に、agent と運用するための土台（GitHub の設定・CI・doc の配置）を当てる。新規 repo では
全項目を揃え、既存 repo では現状との差分を提示して承認された項目だけを適用する。

doc の役割分担は `~/.claude/rules/repo-docs.md` が正典で、この skill は配置と手順だけを持つ。

## 原則

- **外から見える変更（GitHub の設定・repo の作成・push）はユーザーの承認後にだけ行う。**
  差分の提示までは自分で進めてよい。黙って書き換えると、ユーザーが意図して置いた設定を
  失わせても気づけないため
- **既存の運用を上書きしない。** 既存 repo（特に勤務先の repo）は既に一定の水準で運用されている
  ことが多い。既存の設定・CI・doc の配置・慣習がある項目には触れず、欠けている項目だけを提案する
- **個人 repo 専用の値は owner が個人 account の repo にだけ提案する。** ruleset の bypass list に
  Repository admin を入れること、作成時の既定 private がこれに当たる。agent とユーザーが
  同じ GitHub identity で動く前提の値なので、org の repo では前提が成り立たない

## baseline

| 項目 | baseline | 理由 |
|---|---|---|
| repo 作成（remote が無いときのみ） | `gh repo create`、既定は private（個人 repo） | Free plan の private repo では ruleset・branch protection・auto-merge が使えないことがある。手順 1 で確かめる |
| merge 方式 | merge commit のみ許可（squash / rebase は無効） | `gh-automerge` が `--merge` で merge するため |
| auto-merge | 有効 | `pr-automerge` が auto-merge を張るため |
| merge 後の branch 自動削除 | 有効 | `git-reap-gone` が `[gone]` を完了の合図にするため |
| 既定 branch の保護 | ruleset で PR 必須・CI を required check・force push と削除を禁止 | |
| required approvals | 1、push 時に古い approve を外す（`dismiss_stale_reviews_on_push`） | `gh-automerge` は base branch がこの 2 つを要求していないと auto-merge を張らない（exit 7。条件は `bin/gh-automerge` ヘッダ）。approve 後に push された内容が approve 済みのまま merge されないようにするため |
| bypass list | Repository admin、`pull_request` mode（個人 repo） | 同じ identity では自分の PR を approve できないので、人間は UI の bypass merge で merge する。bypass は同じ identity の agent も使いうるが、agent の merge 経路は `--admin` を付けない `gh-automerge` だけで、`gh pr merge` は allowlist 外なので承認が要る（`claude-settings.md`「gh コマンドの allow 方針」） |
| bot approve（任意） | 入れるかはユーザーが選ぶ | 入れない repo では agent の PR は auto-merge 待ちのまま止まり、人間が approve か bypass merge で merge する。入れるなら GitHub App・approve 用 Environment と secret・`workflow_dispatch` の approve workflow・`gh-request-approval` の設定ファイルを人間が手作業で用意する（agent は設定しない）。仕組みと前提は `bin/gh-request-approval` のヘッダ、dotrc の実例は `.github/workflows/approve-agent-pr.yml`、設計は `docs/design/gh-wrappers.md`「`gh-request-approval`」（パスは dotrc の checkout 内） |
| CI | 言語に合わせた lint + test の GitHub Actions。テスト対象が無くても空に近い workflow を置く | |
| CD | deploy 先があれば方針を design doc に書く（実装はしない）。無ければ「CD 無し」と書く | 決めた結果として残すため |
| main への直接 commit の早期検出 | dotrc の `githooks/pre-commit` を設定の hook（`hook.dotrc-main-guard.*`）で入れ、`.git/hooks/pre-commit` の symlink も残す | ruleset はサーバー側で塞ぐが、agent が気づくのは push で弾かれた時点になる。手元の hook なら commit した時点で気づかせられる。symlink は設定の hook を無視する古い Git からの commit のため |
| push 前の確認 | `dotrc.prePush` に repo が決めたコマンドを書き、設定の hook（`hook.dotrc-pre-push.*`）で push 前に実行する。`dotrc.preCommit` は任意 | 何を通すかは repo の取り決めで、skill にテスト等を列挙しないため。repo の hook が同じ確認を既に回しているなら書かない |
| worktree の seed | 委譲先が無いと動けない gitignore 済みのパスを `dotrc.worktreeSeed` に書く | `agent-worktree` が新しい worktree へコピーする |
| thread の resolve 必須（推奨） | ruleset の `required_review_thread_resolution: true` | 未対応の review thread を残したまま merge されるのを GitHub 側でも止める。必須にはしない |

## 手順

### 1. 判定

```
git rev-parse --show-toplevel
git remote -v
gh repo view --json owner,isInOrganization,defaultBranchRef,visibility
```

- 新規か既存か。GitHub の remote が無いと `gh repo view` が失敗する。その失敗自体を「remote 無し
  ＝新規扱い」の合図とする。既存でも commit が 0 件、または GitHub の remote が無ければ、新規と
  同じく `gh repo create` から push までを提案する。commit 0 件では push できないので、
  `gh repo create` の前に初回 commit を作る
- owner が個人 account か org か（`isInOrganization`）。org なら個人 repo 専用の値を提案しない
- `visibility` が private で、プランが Free の可能性があるとき（個人 account の private repo 等）は、
  ruleset・branch protection・auto-merge が使えないことがある。使えるかは手順 4 の失敗の文面で
  判別する。使えないと分かったら、repo を public にするか、ruleset と auto-merge の項目を外すかを
  ユーザーに選んでもらう

### 2. 現状の読み取り（読み取りだけ）

```
gh api repos/{owner}/{repo} --jq '{allow_merge_commit,allow_squash_merge,allow_rebase_merge,allow_auto_merge,delete_branch_on_merge}'
gh api repos/{owner}/{repo}/rulesets
gh api repos/{owner}/{repo}/rulesets/<id>   # 既存の ruleset ごとに中身を読む
```

加えて `.github/workflows/` の有無と中身、`README.md` / `CLAUDE.md` / 設計 doc / 経緯の doc の
配置を読む。旧来の branch protection が既定 branch にあるかも見る（`gh api repos/{owner}/{repo}/branches/<branch>/protection`。
無ければ 404）。

### 3. 差分の提示と承認

baseline と現状の差分を 1 項目 1 行で一覧にし、項目ごとに承認を得る。

- 既存の ruleset / branch protection があれば上書きしない。足りない rule だけを差分として示し、
  既存 ruleset の更新か別 ruleset の追加かをユーザーに選んでもらう
- org の repo では、既に設定のある項目を差分に入れない

### 4. 適用（承認された項目だけ）

repo の設定:

```
gh api -X PATCH repos/{owner}/{repo} -F allow_merge_commit=true -F allow_squash_merge=false -F allow_rebase_merge=false -F allow_auto_merge=true -F delete_branch_on_merge=true
```

ruleset は JSON を一時ファイル（`$CLAUDE_JOB_DIR` は interactive session で未定義のことがあるので、
`mktemp` で作る）に書いて渡す。`--input -` に heredoc で渡してもよい。

```
gh api -X POST repos/{owner}/{repo}/rulesets --input <file>
```

```json
{
  "name": "default branch protection",
  "target": "branch",
  "enforcement": "active",
  "bypass_actors": [
    { "actor_id": 5, "actor_type": "RepositoryRole", "bypass_mode": "pull_request" }
  ],
  "conditions": { "ref_name": { "include": ["~DEFAULT_BRANCH"], "exclude": [] } },
  "rules": [
    { "type": "deletion" },
    { "type": "non_fast_forward" },
    { "type": "pull_request", "parameters": {
        "required_approving_review_count": 1,
        "dismiss_stale_reviews_on_push": true,
        "require_code_owner_review": false,
        "require_last_push_approval": false,
        "required_review_thread_resolution": false } },
    { "type": "required_status_checks", "parameters": {
        "strict_required_status_checks_policy": false,
        "required_status_checks": [ { "context": "<job 名>" } ] } }
  ]
}
```

- `bypass_actors` は個人 repo 専用の値（原則）。org の repo では入れない
- `required_status_checks` の `context` は CI が一度走って job 名（check の名前）が確定してから
  入れる。CI がまだ走っていない repo では、まず `required_status_checks` 抜きで ruleset を作り、
  CI の PR が走った後に rule を足す。存在しない名前を required にすると、その check は永久に
  pending のままで merge できなくなる
- 403 等で失敗したら、黙って失敗扱いにせず、エラー文面で 2 つに分ける
  - token の権限不足: 実行するコマンドをそのまま示し、ユーザーに `! <command>` で実行してもらって
    止まる。wrapper や allow は足さない
  - プランが未対応（upgrade を求める文面等。private repo の Free plan で起こりうる）: `!` で
    実行しても解決しない。手順 1 の選択（public にする／該当項目を外す）へ戻る
  - 手順 2 の branch protection の GET も、404 でなく 403 を返してプラン未対応を示すことがある

### 5. CI

repo の言語に合わせた lint と test の workflow を `.github/workflows/` に置き、PR として入れる
（どの linter / test runner にするかは repo の言語と既存の設定から決める）。テスト対象がまだ
無ければ、checkout だけの空に近い workflow でよい。CD は baseline の表のとおり design doc に
方針か「CD 無し」を書く。

### 6. hook と dotrc 設定

`.git/` は git 管理外なので、GitHub 側の設定とは別に clone ごとに入れる。設定は共有の git dir の
`.git/config` に入り、main checkout と全 worktree に効く。人の push・commit でも走るので、他の項目と
同じく差分（書くキーと値）を提示し、承認された項目だけを書く。`dotrc.*` と `hook.dotrc-*` を書くのは
この手順だけにしておくと、委譲先が書き換えて人の push まで変えることを防げる。仕組みと Git の
バージョンの前提は dotrc の `docs/design/repo-hooks.md`。

```
dotrc="$(dirname "$(dirname "$(dirname "$(readlink -f ~/.claude/skills)")")")"
git hook list pre-commit; echo "rc=$?"   # 129 なら設定の hook に未対応の Git
git hook list pre-push                    # 既にある hook（hookdir・hook manager）を見る
git config --local --get-regexp '^(dotrc|hook)\.'
git symbolic-ref -q refs/remotes/origin/HEAD || git remote set-head origin --auto
```

1. **Git の対応を確かめる**: `git hook list pre-commit` の終了コードが 129（`unknown subcommand`）なら、
   PATH 上の Git は設定の hook を何も言わずに無視する。設定の hook（2 と、4 の `dotrc.prePush`・
   `dotrc.preCommit`）は登録せず、その旨を報告する。3・5・6 は進める（symlink と `dotrc.worktreeSeed` は
   Git の対応に依らず効く）。0 は hook あり、1 は hook なしで、どちらも対応している
2. **設定の hook を登録する**:
   ```
   git config --local hook.dotrc-main-guard.event pre-commit
   git config --local hook.dotrc-main-guard.command "$dotrc/githooks/pre-commit"
   git config --local hook.dotrc-pre-push.event pre-push
   git config --local hook.dotrc-pre-push.command "$dotrc/githooks/pre-push"
   ```
   `dotrc.preCommit` を書くときだけ、`hook.dotrc-pre-commit.event pre-commit` と
   `hook.dotrc-pre-commit.command "$dotrc/githooks/run-pre-commit"` も登録する
3. **今の symlink は外さない**: `.git/hooks/pre-commit` にある main ガードの symlink は残す。
   `/usr/bin/git` を直接呼ぶ道具などから古い Git が走ると、設定の hook は実行されないため。
   ガードは 2 回走っても害が無い。symlink が無い clone には下の「hookdir の symlink」で入れる
4. **`dotrc.prePush` は差分を示して承認を得てから書く**: `git hook list pre-push` に
   `hook from hookdir` が出るなら hookdir の `pre-push` を、hook manager（lefthook・pre-commit
   等）があればその設定を読み、push 前に既に回っている確認と、`dotrc.prePush` に書く候補
   （repo の task runner・Makefile・CI の lint と test から選ぶ）の差分を人に示す。既に同じ確認が
   回っているなら書かない。書くときは `git config --local dotrc.prePush '<command>'`。
   `dotrc.preCommit`（任意。速いものだけ）も同じ要領で差分を示し、承認を得てから
   `git config --local dotrc.preCommit '<command>'` で書く
5. **`dotrc.worktreeSeed` を書く**: 委譲先が無いと動けない gitignore 済みのパス（token を供給する
   設定ファイル、ローカルの `.env` 等）を、repo root からの相対パスで 1 値ずつ足す
   （`git config --local --add dotrc.worktreeSeed <path>`）。旧来の `.claude/worktree-seed` /
   `.agent/worktree-seed` があれば、その中身を移す候補として示す
6. **thread の resolve 必須を提案する**: ruleset の `pull_request` rule の
   `required_review_thread_resolution` を `true` にすることを推奨項目として示す（手順 4 の ruleset の
   更新で入れる）。必須の項目ではない

`git hook list` で `dotrc-main-guard` と `dotrc-pre-push` が出れば入っている。

#### hookdir の symlink

```
hooks="$(git rev-parse --path-format=absolute --git-path hooks)"
git config --show-origin core.hooksPath   # 設定されていれば symlink しない（下記）
ls -l "$hooks/pre-commit"   # 既にあるかを確かめる
mkdir -p "$hooks" && ln -s "$dotrc/githooks/pre-commit" "$hooks/pre-commit"
```

下の `core.hooksPath` による skip と、`pre-commit` が既にあるときの skip は、この hookdir の symlink に
だけ掛かる。設定の hook は hookdir の hook とは別に先に走るので、どちらの場合も上の 1〜6 は進めてよい。

- 置き先は `--git-path hooks` で解決する。linked worktree から実行しても共有の hooks dir を指す
- `git config --show-origin core.hooksPath` が値を返す（設定されている）なら symlink せず、設定元と
  値を報告して skip する。global や repo 外の共有 dir を指していると、baseline を当てていない全 repo
  の agent commit が拒否される。repo 内の tracked dir（`.githooks/` や husky 等）なら working tree 内に
  untracked な symlink ができ誤 commit されうる。`bin/deploy.sh` の post-merge は無害な hook なので共有
  dir でも許容しているが、pre-commit は commit を拒否する hook なので当てはまらない
- `origin/HEAD` が未設定（`git symbolic-ref -q refs/remotes/origin/HEAD` が失敗）の repo では、hook が
  統合先を `main` に固定して判定し、統合先が `main` 以外だと黙って素通りする。先に
  `git remote set-head origin --auto` で設定する（上の例に含めてある）
- dotrc の checkout は `~/.claude/skills` の symlink の実体から辿る（`<dotrc>/dot/claude/skills`）。
  `git rev-parse --show-toplevel` は対象 repo の root を返し、dotrc を指さない
- `pre-commit` が既にあれば上書きせず、何があるか（通常ファイル・どこへの symlink か）を報告して
  skip する。git-lfs や hook manager の hook を壊さないため。dotrc の `githooks/pre-commit` を指す
  symlink が既にあれば入れ済みとして扱う

### 7. doc

- **新規 repo**: `README.md` / `CLAUDE.md` / `docs/design/` / `docs/incidents/` を短い雛形で作り、
  `docs/superpowers/`（作業中の spec / plan）を `.gitignore` に入れる。各 doc の中身は
  `repo-docs.md` の役割に従う。雛形は見出しと 1〜2 行に留め、書くことの無い節を埋めない
  - 加えて `docs/decisions/`（方向の決定）を作る。判断した時点の記録として書き換えないので、
    書き換えて追随する `docs/design/` と寿命が違う
  - 要求と振る舞いの記述には専用ディレクトリを作らず、置き先は repo に任せる
- **既存 repo**: 配置は動かさない。`repo-docs.md` の役割とずれている箇所（README に設計判断や
  経緯が入っている等）を指摘し、移す先の候補を示す。移すかどうかはユーザーが決める
- repo に doc の定義（テンプレート等）が無ければ、`doc-template <role> <path>` で dotrc の
  役割ごとのテンプレート（`doc-authoring.md` 観点 0）を写せると案内する

### 8. 委譲先用の allow

テスト実行など、委譲先でも要る定型の検証コマンドの allow を `<repo>/.claude/settings.json`
（tracked）に置くことを提案する。置き場所の考え方は `claude-settings.md` の「3 層の使い分け」。
