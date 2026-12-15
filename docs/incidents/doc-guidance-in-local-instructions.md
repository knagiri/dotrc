# 設計 doc の役割と粒度の指針が gitignore 済みの個人用 instructions にだけあった

## 経緯

別 repo の session で、設計 doc（ADR・design doc 等）の役割と粒度の指針が、その repo の
gitignore 済みの個人用 instructions ファイルにだけ書かれていた。指針の中身は repo に依存しない
一般則だった。そのため次の 2 つが起きていた。

- worktree へ委譲した doc 執筆の session には指針が届かなかった。委譲先は、委譲プロンプトに
  書かれた具体名（ファイルパス・クラス名・エンドポイント等）をそのまま doc 本文へ写した。
- 回避策として、委譲元が委譲プロンプトに毎回その指針を写していた。

誤りは 2 つある。repo に依存しない指針を、その checkout にしか存在しない置き場所に書いていた。
そして委譲プロンプトに具体名を書いて骨子を渡していたので、指針が届かない委譲先はそれを本文の
素材として扱った。

## 観測

gitignore 済みのファイルは `git worktree add` で作った worktree に載らない。架空の repo で
確かめた（ファイル名は Claude Code の個人用 instructions の例として `CLAUDE.local.md` を使った）。

```
$ printf 'CLAUDE.local.md\n' > .gitignore && printf 'doc guidance\n' > CLAUDE.local.md
$ git add .gitignore && git commit -qm init
$ git worktree add -q ../demo-wt -b feature/foo
$ git status --short --ignored
!! CLAUDE.local.md
$ ls -a ../demo-wt
.
..
.git
.gitignore
```

委譲先が具体名を本文へ写したことは、元の session での観測であり、ここでは再現していない
（元の出力は勤務先由来の具体名を含むため写さない）。

## 直し方

- 指針を global rule の `doc-authoring.md` に観点 0 として置き、どの repo・どの worktree の
  session にも届くようにした。新しいファイルにせず観点集へ統合したのは、観点 4（内容の
  取捨選択）と同じ判定軸の、書く前の段にあたるため。
- doc の執筆を委譲するときは、骨子を役割の説明で渡し、具体名を書き込まないことにした。

## 反映先

- `dot/claude/rules/doc-authoring.md`「観点 0: doc の役割と粒度を、骨子より前に仮に決める」と、
  観点 4 の付随ルール「先例に依存する参照をせず、採用する形を書く」
- `dot/claude/skills/delegate-to-worktree/SKILL.md` 手順 1 の「doc の執筆を委譲するとき」の段落
- `dot/claude/skills/proofread-doc/SKILL.md`「手順 0: 基準を読む」
- `dot/claude/rules/repo-docs.md` の「設計 doc」の行
