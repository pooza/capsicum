# Akkoma 固有機能の棚卸し（#1410）

[#1410](https://github.com/pooza/capsicum/issues/1410) の成果物。Akkoma を Mastodon / Misskey に次ぐ 3 つ目の系統として育てる（[product-policy.md](product-policy.md) のフォークの節）ための、**段階 3（Akkoma 固有機能）の入口**。[#1287](https://github.com/pooza/capsicum/issues/1287) の段階 1（Mastodon と共通の読み書き）と段階 2 の [#1390](https://github.com/pooza/capsicum/issues/1390)（プッシュ）は済んでいる。

手法は [large-item-workflow.md](large-item-workflow.md) の「次の棚卸しの入口」に従った（層を 3 つに分ける・WebUI 基準でも見る・分類は 3 分岐）。

## 1. 母数と基準

- **基準の版**: Akkoma `bc62dd8`（3.20.1 stable・ステージング `st.akkoma.b-shock.org` が動かしている版）。`develop` との差は 1 コミット（開発環境の nix）で API に関わらない。ソースは `~/repos/akkoma`
- **WebUI**: akkoma-fe `88b55ee1`（`~/repos/akkoma-fe`・2026-12-07 に clone）
- **capsicum**: Akkoma は probing で Mastodon 系と判定され、`MastodonAdapter` を通る（`packages/capsicum_backends/lib/src/mastodon/`）
- **見方**: ① 呼んでいないエンドポイント（`lib/pleroma/web/router.ex`）/ ② 呼んでいる経路の未使用・誤用の引数（`api_spec/operations/`）/ ③ 受け取っている entity の未読・誤読のフィールド（`mastodon_api/views/`・実測）/ WebUI の画面

### 1-1. 落としたもの（列挙の前に確定）

router.ex の Akkoma 固有の名前空間と、Mastodon にない互換スコープのルートから、約 200 本を落とした。

| 理由 | 本数（概数） |
| --- | --- |
| 管理・モデレーション（`/api/v1/pleroma/admin/*`・絵文字パックの変更） | 84 |
| 認証・アカウントの生死（OAuth・2FA・パスワード・削除・引っ越し・エイリアス・バックアップ・インポート） | 38 |
| 連合・ActivityPub・well-known・nodeinfo・ostatus・メディアプロキシ | 60 |
| WebUI 内部（`frontend_settings`・`preferred_frontend` など） | 10 |
| 運用者向けの統計・開発用 | 7 |

残りは **30 本**で、**capsicum はどれも呼んでいない**（`/api/v1/pleroma/*` と `/api/v1/akkoma/*` を叩く箇所は 0）。

### 1-2. Akkoma の挙動で、判定の前提になったもの

- ⚠⚠ **知らない引数・知らない enum の要素・知らない body のキーを、エラーにせず黙って捨てる**（`api_spec/cast_and_validate.ex` の `strip_errors`・strict は既定でオフ）。**層②③ の当たりは、どれも Sentry にも利用者の報告にも出ない**（#993 と同じ形）
- 公開範囲は 5 値（`public` / `unlisted` / **`local`** / `private` / `direct`）。応答にも `local` が出る（`activity_pub/visibility.ex`）
- `/api/v1/instance` の `configuration` は null（実測）。上限は `max_toot_chars` / `poll_limits` / `upload_limit` / `pleroma.metadata.fields_limits` に出る

## 2. bug（いまの Akkoma で誤動作する）

⚠ どれもエラーにならない。**稼働中の枠で直す**（[#993](https://github.com/pooza/capsicum/issues/993) の層②③ と同じ扱い）。C は capsicum、A は Akkoma の `lib/pleroma/web/` からのパス。

| # | 症状 | 根拠 | 重さ |
| --- | --- | --- | --- |
| B1 | **公開範囲 `local`（ローカル限定）を「公開」と読む。**ローカル限定の投稿への返信・その再編集・既定が `local` の人の新規投稿が `public` で連合に出る。投稿の既定の画面で保存すると、サーバーの既定も `public` に書き換える | C: `mastodon/extensions.dart` の `mastodonVisibilityRosetta`（`local` が無く `?? PostScope.public`）・`defaultScope`。A: `activity_pub/visibility.ex`・`mastodon_api/controllers/account_controller.ex`（`source[privacy]` を `default_scope` に） | **重大**（見せたくない範囲に広がる） |
| B2 | **複数タグのタグ TL のストリーミングで、投稿が 1 件も来ない**（接続は生きて見える・#1343 の「断られた」も効かない） | A: `mastodon_api/websocket_handler.ex` の `subscribe` が `get_topic(stream, …, %{})` と空の params で呼ぶ → `hashtag` に当たらず `bad_topic`（クライアントへは何も返さない）。C: `mastodon/streaming.dart`（#1277 の `subscribe`） | 中 |
| B3 | **「リモートのみ」TL のストリーミングが握手で 404 になり、再接続を繰り返して止まる** | A: `streamer.ex` の `public:remote` は `instance` 引数が必須の別物。C: `streaming.dart` の `TimelineType.remote => 'public:remote'` | 中 |
| B4 | **絵文字リアクションの通知が、ラベル「通知」・絵文字なしで出る。**`move` も同じで引っ越し先を捨てる。種別の絞り込みの候補にも出ない | A: `notification_view.ex`（`emoji` / `emoji_url`）。C: `extensions.dart` の `mastodonNotificationTypeMap` に無く `other` | 中（→ §3 の R と一緒に決める） |
| B5 | **絵文字リアクションのプッシュが一度も届かない** | A: `push/subscription.ex` の `@supported_alert_types`（キーが無い種別は送らない）。C: `client.dart` の `pushAlertTypes` に `pleroma:emoji_reaction` が無い | 中（→ §3 の R と一緒に決める） |
| B6 | **ミュートした人の投稿で「会話のミュートを解除」が出て、押しても空振りする** | A: `status_view.ex` の `muted` は会話のミュート**または投稿者のミュート**。会話だけを表すのは `pleroma.thread_muted`。C: `extensions.dart` の `threadMuted: muted` | 小 |
| B7 | **投稿の既定の「閲覧注意」「言語」が保存しても効かない**（「保存しました」と出る） | A: `account_controller.ex` の `update_credentials` は `source` のうち `privacy` しか読まず、`source.sensitive` は常に false。C: `client.dart` の `source[sensitive]` / `source[language]`・`posting_defaults_screen.dart` | 小 |
| B8 | Akkoma 側（akkoma-fe 以外の手段）で作った v1 のフィルターが capsicum の表示に効かない（`filtered` を返さない・クライアントが当てる前提） | A: `router.ex`（v1 の `/filters` だけ）・`status_view.ex`（`filtered` 無し）。C: `extensions.dart`（`filtered` だけを見る） | 小（判断が要る・§5） |
| B9 | 期限付きのミュートが無期限に見える（`muting_expires_at` が無い）/ フォロー数を隠した人が「0 人」に見える（`pleroma.hide_follows(_count)`）/ 既定のヘッダー `/images/banner.png` を「ヘッダーあり」として出す | A: `account_view.ex`。C: `adapter.dart`・`extensions.dart` | 小 |
| B10 | プロフィールの画像の削除が 404 になる（`DELETE /api/v1/profile/{avatar,header}` が無い）。Akkoma では `update_credentials` に空の `avatar` / `header` を送ると消える | A: `router.ex`・`account_controller.ex`。C: `client.dart`・`adapter.dart` の `supportsProfileImageRemoval` | 小（エラーは見える） |

### 2-1. 疑ったが当たりではなかったもの（再浮上させない）

- **引用の送信**: capsicum は `quoted_status_id` で送り、akkoma-fe は `quote_id` で送る。**Akkoma 3.20 は `quoted_status_id` が本来の引数で、`quote_id` は deprecated の別名**（`api_spec/operations/status_operation.ex`・`common_api/activity_draft.ex`）＝ 引用は通る。受け取り（`quote`）も読めている
- **フォローの通知ベル**: Akkoma の `follow` は `notify` を受けて購読にする（`mastodon_api/mastodon_api.ex` の `set_subscription`）＝ `/api/v1/pleroma/accounts/:id/subscribe` を呼ばなくても効く
- **v2 の通知・v2 のフィルター・v2 の instance**: どれも 404 だが、#1287 で v1 へ落とす・「使えない」と見せる作りが入っている
- **翻訳の口**: Akkoma にも `POST /statuses/:id/translate` がある（`router.ex`）。残るのは**使えるかの判定**だけ（§3 の T）

## 3. 実装する（Akkoma 固有機能・段階 3）

| # | 機能 | やること | 規模 | 推奨 |
| --- | --- | --- | --- | --- |
| R | **絵文字リアクション一式** | 投稿の `pleroma.emoji_reactions`（`[{name, count, me, url, account_ids}]`）を `Post.reactions` に写す・付ける / 外す（`PUT` / `DELETE /api/v1/pleroma/statuses/:id/reactions/:emoji`）・誰が付けたか（`GET …/reactions`）・通知（B4）・プッシュ（B5） | 中（UI は Misskey 用の部品がある・`ReactionSupport` に載せる） | **段階 3 の主。最初に** |
| C | **投稿の書式（content type）** | `content_type`（`text/plain` / `text/markdown` / `text/x.misskeymarkdown` / `text/html` / `text/bbcode`）を選んで送る。選択肢は `pleroma.metadata.post_formats`。再編集で元の書式を戻す（`akkoma.source` / `pleroma.content`・今は HTML を剥がして書式を失う） | 小〜中 | R の次 |
| L | **公開範囲「ローカル限定」で投稿する** | B1 の直しの延長。`local` を `localOnly` に写し、送るときは `visibility=local` に戻す（#1440 では Misskey の「連合なし」と同じスイッチで見せた → ⚠ **#1458 で公開範囲の 5 つめ「ローカル限定」に改めた**。呼び名は系統で分ける: Akkoma は公開範囲「ローカル限定」、Misskey はスイッチ「ローカルのみ」・2026-12-12 pooza） | 小 | B1 と同時 |
| T | 翻訳を使えるかの判定 | v2 instance しか見ていないので Akkoma では常にオフ。`pleroma.metadata.features` か `/api/v1/akkoma/translation/languages` で判定する（staging は翻訳が無効なので、確かめは有効なサーバーが要る） | 小 | 枠に余裕があれば |
| BT | バブル TL | `GET /api/v1/timelines/bubble`（管理者が選んだサーバーだけの TL）をタブ・カラムに足す | 小 | R の後 |
| A | 管理者・モデレーターのバッジ | `pleroma.is_admin` / `is_moderator` を読む（Mastodon の `roles` の代わり） | 小 | 枠に余裕があれば |
| LM | 上限の読み取り | `poll_limits`・`pleroma.metadata.fields_limits`・`upload_limit` を v1 から読む（今は Mastodon の既定のまま） | 小 | 枠に余裕があれば |
| RV | ホームの返信の範囲 | `reply_visibility=following`（Mastodon と同じく、知らない人への返信をホームに出さない） | 小 | 判断が要る（§5） |

## 4. 先へ送る

| 機能 | 理由 |
| --- | --- |
| 自動削除（`expires_in`・`pleroma.expires_at`） | akkoma-fe も出していない。要望が出てから |
| 投稿前のプレビュー（`preview=true`） | C（書式）を入れてから、要るかを見る |
| モデレーターへの通報の通知（`types[]` に `pleroma:report`） | 既定の一覧に出ない種別。モデレーターだけ。要望が出てから |
| 会話の拡張（宛先の一覧・全部既読） | DM の一覧は Mastodon 互換の口で動く |
| ブックマークのフォルダー（`folder_id`） | akkoma-fe も出していない |
| 絵文字パック単位の分類（`/api/v1/pleroma/emoji/packs`） | `custom_emojis` で足りている。ピッカーの見せ方の改善として |
| ステッカー | 小さい・使う人が少ない |
| プロフィールの背景画像・`show_role`・`hide_followers` などの設定 | 見せる側（B9）を先に直す |
| `with_relationships`（関係をまとめて引く） | 往復を減らすだけ |
| 通知の受け取り範囲（`/api/pleroma/notification_settings`） | Mastodon の通知ポリシー（#1411 とは別物）に近い。要望が出てから |

## 5. 拾わない（理由つき）

| 機能 | 理由 |
| --- | --- |
| マスコット（`/api/v1/pleroma/mascot`） | akkoma-fe の見た目の部品。capsicum の役割ではない |
| フロントエンドの設定（`/api/pleroma/frontend_configurations`） | WebUI 内部 |
| 認可したアプリの一覧（`/api/v1/pleroma/apps`）・自分の通報の一覧（`/api/v0/pleroma/reports`） | アカウント管理で、WebUI でやるもの（落とす基準の「認証・アカウント」と同じ理由） |
| 到達不能なサーバーの一覧（`federation_status`） | 運用者向け |
| 古い API（`POST /api/v1/follows`・`GET /statuses/:id/translations/:lang`・`DELETE /notifications/destroy_multiple`・`/api/v1/pleroma/emoji`） | 現行の口がある |
| 他人のいいね一覧（`/api/v1/pleroma/accounts/:id/favourites`） | Mastodon / Misskey に無い見せ方で、プライバシーの期待を変える。要望が出たら考え直す |

## 6. Akkoma 固有ではないが、見つかったもの（Mastodon にも効く）

WebUI 基準で「やる側はあるが見る側が無い」（#991 の形）として出た。**Akkoma の段階 3 とは別に扱う。**

- 編集履歴（`GET /api/v1/statuses/:id/history`）: 編集はできるが履歴を見られない → v2.19 で対応（#1454）
- ドメインブロック（`/api/v1/domain_blocks`）: 関係の切断の通知は読むが、一覧と操作が無い → v2.19 で対応（#1455）
- フォロワーを外す（`remove_from_followers`）・個人メモ（`note`）・おすすめユーザー（`suggestions`）

## 7. 決定と起票（2026-12-07 pooza）

1. **bug は v2.17 で直す**: B1 + L（[#1440](https://github.com/pooza/capsicum/issues/1440)）・B2 / B3（[#1441](https://github.com/pooza/capsicum/issues/1441)）・B6（[#1442](https://github.com/pooza/capsicum/issues/1442)）・B7（[#1443](https://github.com/pooza/capsicum/issues/1443)）・B9（[#1446](https://github.com/pooza/capsicum/issues/1446)）・B10（[#1447](https://github.com/pooza/capsicum/issues/1447)）
2. **R（リアクション一式・B4 / B5 を含む）は v2.18 の主**（[#1449](https://github.com/pooza/capsicum/issues/1449)）、**C（書式）は v2.22 の主**（[#1450](https://github.com/pooza/capsicum/issues/1450)・2026-12-23 に v2.21 から送った。書式の道具の置き場所が [#1481](https://github.com/pooza/capsicum/issues/1481) で変わるため）
3. **B8 は読み込みだけ当てる**（[#1444](https://github.com/pooza/capsicum/issues/1444)・v2.17）。**編集は v2.18 で載せた**（[#1445](https://github.com/pooza/capsicum/issues/1445)・12-09 に on-hold を外した。akkoma-fe に作る画面が無いため。編集の画面を 1 件 1 語の形に絞って使う）
4. **RV は送る**（[#1448](https://github.com/pooza/capsicum/issues/1448)・v2.17）
5. **§6 の Mastodon にも効くもの**は末尾の枠（v2.19）へ: 編集履歴（[#1454](https://github.com/pooza/capsicum/issues/1454)）・ドメインブロック（[#1455](https://github.com/pooza/capsicum/issues/1455)）。フォロワーを外す・個人メモ・おすすめユーザーは起票しない（要望が出てから）

§3 のほかの「実装する」は v2.21 へ（2026-12-22 に v2.19 / v2.20 から移した）: T（[#1451](https://github.com/pooza/capsicum/issues/1451)）・BT（[#1452](https://github.com/pooza/capsicum/issues/1452)）・A / LM（[#1453](https://github.com/pooza/capsicum/issues/1453)）。

⚠ **Akkoma でも不具合は直近の枠で直す**（2026-12-23 pooza）。余力で進めるのは新機能だけで、ほかの優先が入ったときに後ろへ送ってよいのも新機能だけ。
