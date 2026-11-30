# issue repo の読み取りを素の `gh` に任せる前提が、token の分け方次第で成り立たなかった

## 経緯

issue repo（個人所有の private repo）への書き込みはラッパー経由で `MISE_ENV=gh` の個人 PAT を載せる
一方、読み取りは素の `gh issue view -R <repo>` / `gh issue list -R <repo>` で足りる、という設計だった。
素の `gh` は `~/.config/gh/hosts.yml` の token を使うので、その token が issue repo を読めることが前提に
なっていた。

fine-grained PAT は resource owner を 1 つ（ユーザーか 1 つの org）しか持てず、org を跨いで repo を
選べない。hosts.yml の token を org 用、`MISE_ENV=gh` の token を個人用と分けて運用していると、
hosts.yml の token は個人所有の issue repo に届かない。この組み合わせで、起票（ラッパー経由）は
通るのに、agent の閲覧と crawler の振り分け（`claude -p` の session は素の `gh` で読む）が失敗した。
crawler は振り分けの前に session と同じ token で 1 件読む事前チェックを持っていたので、振り分けは
エラーで飛ばされ続けた。

## 観測

素の `gh` での閲覧が repo を解決できずに失敗した。

```
$ gh issue list -R <issue repo> --limit 1
GraphQL: Could not resolve to a Repository with the name '<issue repo>'. (repository)
```

REST でも見えない。

```
$ gh api repos/<issue repo>
gh: Not Found (HTTP 404)
```

同じ読み取りを `MISE_ENV=gh mise exec -- gh issue list -R <issue repo> --limit 1` で実行すると成功した
（`gh-issue-read list --limit 1` も同じく成功する）。

あわせて、読み取りラッパーを置かない場合の allowlist の穴を確かめた。gh は `-R` が 2 つあると後のものを
使い、`GH_REPO` より `-R` を優先する（公開 repo で確認）。

```
$ gh issue view 1 -R <repo A> -R <repo B> --json url --jq .url
https://github.com/<repo B>/...        # 後の -R が使われる
$ GH_REPO=<存在しない repo> gh issue view 1 -R <repo A> --json number --jq .number
1                                      # -R が GH_REPO に勝つ
```

## 直し方

読み取りも `MISE_ENV=gh` の token に寄せ、`bin/gh-issue-read` を足した。サブコマンドを `view` / `list`
に、repo を `-R <issue repo>` に固定し、repo を差し替えうる flag（`-R` / `--repo` とその連結形、`R` を
含む short flag の束）と `--web` を拒否する。それ以外の flag は素通しする。hosts.yml の token は issue
repo に届かなくてよくなったので、crawler の事前チェックは外した。

## 反映先

- `bin/gh-issue-read`、`test/gh-issue-read.test.sh`、`test/issue-crawl.test.sh`、`bin/gh-issue-file`（`--repo` のコメント）、`.github/workflows/ci.yml`
- `dot/claude/settings.json`（`Bash(gh-issue-read *)`）、`bin/issue-crawl` の振り分けの `--allowedTools`（`claude -p` には `GH_REPO` を issue repo に向けて残す。素の gh の読み取りが public repo に落ちない防御）
- `dot/claude/rules/issue-workflow.md` §1、`dot/claude/rules/gh-commands.md` §1 の表、
  `dot/claude/rules/claude-settings.md`「gh コマンドの allow 方針」
- `dot/claude/skills/delegate-to-worktree/SKILL.md` 手順 1、`dot/claude/skills/design-from-observations/SKILL.md` 手順 1
- `dot/claude/crawler/cluster-prompt.md`「読むもの」
- `docs/design/agent-issue-workflow.md`（制約・既知の限界・setup）、`docs/design/gh-wrappers.md`
