# codex の sandbox が張れず、diff だけのレビューが成功として通っていた

## 経緯

`codex-review` は `codex exec --sandbox read-only` で codex を走らせていた。Linux の codex は
bubblewrap で sandbox を張るが、unprivileged user namespace を AppArmor で制限している環境
（Ubuntu 24.04 の `kernel.apparmor_restrict_unprivileged_userns = 1`。codex-cli 0.172.0 で観測）
では bubblewrap が `setting up uid map: Permission denied` で失敗する（文言は環境で変わり、AppArmor の
profile 下で試すと `No permissions to create new namespace` になる）。この制限下では
`codex sandbox -- true` がそのエラーで非 0 になる。

その状態でも `codex exec` は exit 0 で終わった。events に command_execution の item は 1 件も無く、
codex の最終メッセージは「コマンドは sandbox の初期化エラーで止められた」という趣旨だった。codex は
repo のファイルも規約も読めないまま diff だけを根拠に findings を返し、`codex-review` はそれを
成功として出していた。出力の形は正常なレビューと区別がつかず、`codex-review-tally` が残す比較の
記録にもそのまま入った。

`-c features.use_legacy_landlock=true` で bubblewrap を避けようとすると、コマンド実行時に
「filesystem-restricted execution requires bubblewrap」で panic し、回避策にならなかった。

あわせて、sandbox が張れている状態でも、`--sandbox read-only` は書き込みとネットワークを塞ぐだけで、
ユーザーが読めるファイルは repo の外も含めて全部読め、環境変数（session の token や socket を含む）も
全部コマンドへ引き継いでいた。

## 直し方

- `codex exec` の前に、同じ sandbox 設定の `codex sandbox` を checkout で撃ち（profile の外の
  scratch file を読めたら exit 97）、非 0 なら exec を撃たずに種別 `sandbox`（exit 5）で止める。exec 後の events や codex の文言からの判定は
  codex の契約ではないので使わない
- sandbox を `-c` で定義した permission profile で張り、読めるものをシステムの dir・codex の
  release dir・checkout とその git common dir・`<config>`（既定 `~/.claude`）の規約と plugin dir に絞る。`--sandbox` は profile より
  優先されるので渡さない
- コマンドへ渡す環境変数を `shell_environment_policy.inherit="core"` で絞る

## `-c` の上書きでは利用者の設定が残る

最初は利用者の codex 設定の `set` 表が変数を足すのを `-c 'shell_environment_policy.set={}'` で
塞ぐつもりだったが、効かなかった。`-c` は表を丸ごと置き換えるのではなく鍵ごとに merge するので、
空の表を渡しても利用者の `config.toml` にある `set` の鍵はそのまま残る。同じ仕組みで、利用者の
設定に同名の `[permissions.<profile>.filesystem]` があると、その path が `-c` で渡した profile に
足されて読める範囲が広がる（いずれも scratch の `CODEX_HOME` に置いた設定で観測。codex-cli 0.172.0）。

一般に、設定ファイルの上に CLI で値を重ねる仕組みでは、「上書き」が表単位の置換か鍵単位の merge かを
確かめるまで、CLI 側の値で設定を固定できたとみなさない。merge なら、空や狭い値を渡しても元の鍵は
消えず、エラーも出ない。

直し方は、codex exec に `--ignore-user-config` を渡して利用者の `config.toml` を読ませないことにした。
この flag を持たない `codex sandbox`（preflight）は、空の scratch `CODEX_HOME` で撃つことで利用者の
設定が merge されない状態にした（profile 名は衝突しにくい固定の名前のまま）。

## 反映先

- `bin/codex-review`（ヘッダ「Sandbox」）
- `docs/design/codex-specialist-review.md`「`codex-review` の形」
