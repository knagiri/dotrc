# agent に書かせた設計 doc が役割の混在・実装台帳化・作業状況の混入を繰り返していた

## 経緯

ユーザーの報告による。業務 repo で agent に書かせた設計 doc が、同じ型の崩れ方を繰り返していた。

- 役割の混在: 方向の決定・仕組みの設計・振る舞い・実装手順が 1 本に同居し、節ごとの役割も
  決まっていない
- 実装台帳化: コードや設定を正とすべき一覧を doc に列挙する
- 作業状況の混入: 実装がどこまで進んだかを doc に書く

そのたびに人が「個人用 instructions を読んで校正して」と指示して直していた。doc の役割と粒度の
指針は個人用 instructions に書かれていたが、doc を書く時点では効かず、人が校正を手で呼び出した
ときだけ効いていた。書いた後に役割を分けると骨子から組み直すことになり、同じ直しが doc ごとに
繰り返された。

doc の執筆を agent に委譲したときは、委譲先が委譲プロンプトに書かれた具体名（ファイルパス・
クラス名・エンドポイント等）をそのまま doc 本文へ写していた（これもユーザーの報告による。
業務 repo 側の事象で、引用できる出力は無い）。

## 観測

dotrc 内でも同じ型が観測できる。PR #362 で agent が書いた設計 doc
`docs/design/machine-local-config-overlay.md` を、commit を固定して読む。

```
$ git fetch origin pull/362/head
$ git show f2a680e9dba6a3dec7e6106c067ec4c2630e4141:docs/design/machine-local-config-overlay.md
```

役割の混在（観点 0「役割」）。採らない案とその理由（方向の決定）、合成規則と capture（仕組みの
設計）、警告を出す条件（振る舞い）、排他と置き換えの手順（実装手順）が 1 本に同居している。
節は処理の段で切られていて役割が決まっておらず、例えば「差分の表現と合成規則」の節は採らない案の
理由と合成規則を、「書き込み・排他・参照元の固定」の節は仕組みと実装手順を同時に持つ。

> JSON Merge Patch（RFC 7396）は配列を丸ごと置換するため overlay に共通配列を複写することになり、共通側の変更を覆い隠す。

> `mv` 直前に live のハッシュを読み直し、変化していれば capture からやり直す

要求の役割（なぜ分けるか・成功条件・目標にしないこと）を持つ節が無い（観点 0「役割」）。節見出しを
列挙すると、規約・戦略・仕組みの各段が並ぶだけで、要求にあたる節は無い。

```
$ git show f2a680e9dba6a3dec7e6106c067ec4c2630e4141:docs/design/machine-local-config-overlay.md | rg '^#'
# ツール設定の共通 / マシン固有の分離
## 規約（共通の型）
## ツールごとの戦略
## ツール側 layering（git）
## deploy 側合成（`bin/dotrc-settings-sync`）
### 差分の表現と合成規則
### capture と fast path
### 共通項目の消失・書き換えと警告
### 書き込み・排他・参照元の固定
### 同期の契機と初回移行
```

実装が持つ一覧の列挙（観点 0「具体をどこに置くか」、観点 4）。ツールごとの戦略表の具体パス、
保護キーの列挙、状態ファイル名、サブコマンドとフラグが本文に並ぶ。

> 対象はツールごとの短いリストで、Claude Code は `disableAllHooks`・`permissions.defaultMode`、agy は `toolPermission`・`agentMode`・`enableTerminalSandbox`・`allowNonWorkspaceAccess`。

作業状況の混入（観点 1「作業管理の情報」）。

> （現行の `bin/deploy.sh` と `githooks/post-merge` にはまだ組み込まれておらず、現在は `bin/dotrc-settings-sync` を直接実行して使う）

## 直し方

- 校正時に呼び出していた役割と粒度の指針を、global rule の `doc-authoring.md` に観点 0 として
  置いた。骨子より前に役割と粒度を決める観点にし、書く時点で効くようにした
- doc の執筆を委譲するときは、骨子を役割の説明で渡し、具体名（ファイルパス・
  クラス名・エンドポイント等）を書き込まないことにした。役割と粒度は委譲元が決める

## 反映先

- `dot/claude/rules/doc-authoring.md`「観点 0: doc の役割と粒度を、骨子より前に仮に決める」と、
  観点 4 の付随ルール「先例に依存する参照をせず、採用する形を書く」
- `dot/claude/skills/delegate-to-worktree/SKILL.md` 手順 1 の「doc の執筆を委譲するとき」の段落
- `dot/claude/skills/proofread-doc/SKILL.md`「手順 0: 基準を読む」
- `dot/claude/rules/repo-docs.md` の「設計 doc」の行
