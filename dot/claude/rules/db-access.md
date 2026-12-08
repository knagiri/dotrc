## DB 操作の接続の作法（repo に慣習が無ければ `db-query`）

設定・終了コード正典: `dotrc/docs/design/mise-config-layering.md`「他 repo の DB 接続（`mise.db.local.toml`）」、`dotrc/bin/db-query` ヘッダ。

1. **既存慣習を優先**: `.env` 読み込み script・`docker compose exec`・repo 固有 task 等があればそちらを使う（正が割れるのを防ぐ）。
2. **無ければ `db-query` 経由で `usql` を使う**: `-c <sql>` 1 つと出力 flag（`-J`/`-C`/`-t`/`-x`/`-q`）のみ受付（`db-query -c 'select count(*) from users'`）。`\` を含む SQL は任意コマンド実行になるため拒否される（要る場合は人の承認を経て `usql` を直接使う）。`DATABASE_URL=...` の env 上書きは捨てられる。実例: dotrc/docs/incidents/usql-meta-command-allowlist-escape.md
3. **`mise.db.local.toml` は人が設定する**: repo root の untracked な `mise.db.local.toml` を agent は一般に書き換えない（編集すると再 trust まで exit 4 で止まり allow 済み `db-query` 経由の任意コマンド実行を塞ぐ）。`DATABASE_URL` は `mise.local.toml` や rc 等の常時ロード先には置かない（app・ORM・migration が黙ってその DB へ向く）。ファイル不在や `db-query:` stderr 付き exit 2〜5（4 は未 trust・編集後。`usql` の終了コードと重なるので stderr で見分ける）は人に設定を頼む。
4. **境界は DB 権限**: `db-query` は SQL の中身を見ないため書き込み権限 user なら `DELETE`/`DROP` も通る。設定依頼時は read-only user を勧める。
