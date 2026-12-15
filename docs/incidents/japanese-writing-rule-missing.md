# 日本語の文章ルールが harness に無く、design doc の文体の違反に誰も気づかなかった

## 経緯

委譲先が書いた design doc に、ユーザーが決めていた日本語の文章ルールに反する箇所があった。
自動で走る処理を能動態で書く、箇条書きの外で体言止めにする、「正とする」「冪等」のように一般的な
業務文書で使わない言葉を使う、といった違反である。

harness にはこのルールが無かった。`doc-authoring.md` の観点 3（文体）は太字・テンプレ断片・重複・
造語だけを扱い、`proofread-doc` skill のパス 3 もその観点だけを見ていた。書いた委譲先も、PR の
レビュー役も判断の基準を持たなかったので、ユーザーに指摘されるまで違反は残った。

## 観測

指摘を受けたあとの design doc（並行する委譲の branch の先頭）にも、使わない言葉が残っていた。
自動で走る同期の処理も能動態で書かれていた。

```
$ git show origin/feat/settings-overlay-sync:docs/design/machine-local-config-overlay.md | rg -n "正とする|冪等"
40:deploy 側合成の各対象（共通・overlay・live・状態）の配置は `bin/dotrc-settings-sync` のヘッダを正とする。
85:CLI のサブコマンド・フラグ・終了コードは `bin/dotrc-settings-sync` のヘッダを正とする。
98:状態のファイル名と置き場は `bin/dotrc-settings-sync` のヘッダを正とする。
110:1 回の同期は、live にあるツールの書き込みを overlay へ移す capture と、`merge(new_common, overlay)` で live を書き直す段を続けて行う。結果は冪等である。

$ git show origin/feat/settings-overlay-sync:docs/design/machine-local-config-overlay.md | rg -n "同期の処理が"
32:共通とマシン固有の重ね方は、ツールに個人用の layering の仕組みがあればそれを使う（ツール側 layering）。無ければ、同期の処理が共通と overlay を合成した実ファイルを書き出す（deploy 側合成）。
```

最初に入れた commit では、段落の末尾が「（冪等）」で終わっていた。

```
$ git show cc8aed8:docs/design/machine-local-config-overlay.md | rg -n "冪等"
44:1 回の同期は、live にあるツールの書き込みを overlay へ移す capture と、`merge(new_common, overlay)` による live の書き直しの 2 段を続けて行う（冪等）。
```

## 直し方

- ユーザーが決めた文章ルールを、意味を変えずに常時ロードの rule として入れた。会話での回答にも
  効かせるので `paths` でスコープしない
- `doc-authoring.md` の観点 3 と `proofread-doc` skill のパス 3 から新しい rule を参照し、同じ内容を
  2 か所に書かないようにした。観点 3 の「重複の一本化」は、同じ内容を書いてよい回数を新しい rule に
  合わせた
- `rule-authoring.md` で、agent 向け指示文書にも新しい rule は当てることを明記した

## 反映先

- `dot/claude/rules/japanese-writing.md`
- `dot/claude/rules/doc-authoring.md`「観点 3: 文体」
- `dot/claude/rules/rule-authoring.md`「常時ロードの rule や SKILL.md を肥大化させない」
- `dot/claude/skills/proofread-doc/SKILL.md`「パス 3: 文体」
