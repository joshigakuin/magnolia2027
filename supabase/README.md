# 整理券バックエンドのセットアップ

このサイトは静的HTMLのため、正式な整理券の発券・キャンセルにはSupabaseのDBとEdge Functionが必要です。`index.html` に入力するのは公開可能なProject URLとanon keyだけです。`SUPABASE_SERVICE_ROLE_KEY` はEdge FunctionのSecretとして設定し、HTMLへ絶対に置かないでください。

## 初回設定

1. Supabaseプロジェクトを作り、CLIでこのフォルダをリンクする。
2. `supabase db push` で migrations を順番に適用する。初回は `20261102000000_anonymous_tickets.sql`、既に運用中の環境は追加の `20261103000000_ticket_selection_and_reuse.sql` も適用する。
3. Edge Function用に `SUPABASE_SERVICE_ROLE_KEY` secretを設定し、`festival-tickets` Functionをdeployする。発券API変更後は再deployが必要。
4. `index.html` の `TICKETING_CONFIG` にProject URLとanon keyを設定する。
5. SQL Editorなど管理者専用手段で開催区分と団体・ターム設定を登録する。開催日時、定員、受付窓、団体IDは実際の確定情報を使う。サンプル枠は意図的に登録していない。

公開可能なanon keyにDB書込権限は付与されません。発券・キャンセルはEdge Functionを経由し、service roleはサーバー側にのみ保持します。

## 管理データ

`festival_periods` は `d1-am`, `d1-pm`, `d2-am`, `d2-pm` の4行を管理し、実際の期間を `starts_at`, `ends_at` に入れます。`ticket_organizations.organization_id` は `index.html` の `organizations[].id` と一致させます。`ticket_sessions` には受付開始/終了、集合時刻、実施時間、人数定員、集合場所を登録します。参加人数は発券時に利用者が1〜4人から選択します。管理者データを匿名クライアントに直接公開するRLS policyは作らないでください。

## 整理券の整合性

発券では端末トークンのadvisory lockと対象団体・開催区分のセッション行ロックを取り、受付対象、重複時間帯、定員をサーバー側で再検証してから一つのPostgresトランザクションで発券します。クライアントは同じidempotency keyで通信タイムアウトを最大2回再試行します。DBロック待ちも上限を設け、行列が長すぎる場合は安全に再確認します。キャンセルも同じ行ロック順で行います。表示番号はキャンセル後に再利用できますが、チケットUUIDは常に新規です。古いUUIDは無効のままです。

参加条件 (`all_attendees_confirmed`) は発券リクエストとDB関数の両方で確認します。端末ごとの時間帯重複も同じサーバー処理で拒否します。「my整理券」は開くたびにサーバーから現在の開催区分の有効券だけを取得します。

匿名管理トークンはブラウザのlocalStorageに保存されます。DBにはSHA-256ハッシュのみ保存します。ブラウザデータを消去すると復元できません。

## ローカル表示

Supabase URL/keyが未設定なら整理券は「準備中」と表示し、発券できません。カメラなど既存機能は従来通りです。カメラはHTTPSまたはlocalhostが必要です。
