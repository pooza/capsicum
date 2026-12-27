# Mastodon capsicum 影響トリアージ

Mastodon の各バージョンの変更のうち、**capsicum（クライアント）に対応が必要なもの**を切り分ける運用。Misskey 版（[misskey-capsicum-api-watch.md](misskey-capsicum-api-watch.md)）の Mastodon 版にあたる。

⚠ **もとは 4.6 専用の一覧（`mastodon-46-capsicum-triage.md`）だった**が、4.7 まで同じ手順で追従したため 2026-08-21 に汎用化・改名した。4.6 の初回トリアージ結果は下の「トリアージ結果（v4.5.9 → v4.6.0）」節にそのまま残してある。

## なぜこの文書があるか

リリースノートは server / Web / admin / client の変更が混在し、散文からは「どれに capsicum 対応が要るか」が見えにくい。capsicum に効くのは**クライアントから見える API の変化だけ**（entity の新フィールド・新エンドポイント・パラメータ変更）なので、**フォークの API コードを直接 diff** して機械的に抽出する。

## 抽出方法（次バージョンでも再利用可）

capsicum の実接続先は美食丼フォーク（`pooza/mastodon`）。**リリースノートではなくフォークのタグ同士を diff** する（`~/repos/mastodon` で fetch 済みなら pull/checkout 不要）:

```bash
cd ~/repos/mastodon
OLD=v4.7.0-bshockdon; NEW=v4.7.1-bshockdon   # 直近は v4.6.6-bshockdon → v4.7.0-bshockdon
# クライアントに効く entity フィールド
git diff $OLD..$NEW -- app/serializers/rest/
# 新規 entity / endpoint
git diff --name-status --diff-filter=A $OLD..$NEW -- app/serializers/rest/ app/controllers/api/
# 新規ルート
git diff $OLD..$NEW -- config/routes/api.rb
# minor 跨ぎでは routes 全体・streaming・フォーク固有のオペ変更も見る（4.7 で追加）
git diff --stat $OLD..$NEW -- config/routes/ streaming/
git diff --name-status $OLD..$NEW | grep -iE 'nginx|mulukhiya|rc\.d'
# WebUI の画面が増えたか（2026-10-02 追加・下の「WebUI 基準の母数」節）
git diff $OLD..$NEW -- app/javascript/mastodon/features/ui/index.jsx
```

各項目を **none（server/web 専用・無関係）/ passive（additive で自動追従・無害）/ actionable（対応候補）** の3段でトリアージする。

### none の書き分け（2026-10-02 に 1 件落とした）

⚠⚠ **`none` は「server / web / admin 専用・連合内部」の意味で使う。「capsicum が呼んでいない」を理由に `none` と書かないこと。**

この表は「**その版で何が変わったか**」を見るものなので、**前からある経路を capsicum が呼んでいないかどうかは、この表の管轄ではない**。それは棚卸し（[api-gap-inventory.md](api-gap-inventory.md) / [webui-gap-inventory.md](webui-gap-inventory.md)）の管轄で、⚠ **あちらでは「呼んでいない」は落とす理由ではなく見る理由**。

⚠ **実際に落ちた**: Misskey 版の表が `notes/thread-muting/create` を「none（capsicum 無関係・呼んでいない）」と書いたため、**両 SNS にあるスレッド（会話）のミュートが棚卸しの母数から外れていた**（2026-10-02 に #1208 として起票・経緯は api-gap-inventory.md §13-7）。

→ **呼んでいない経路が差分に出たら `passive` でも `none` でもなく、「棚卸しの母数（未使用）」として別に書き出す。**

### WebUI 基準の母数も見る（2026-10-02 追加）

⚠⚠ **API の diff だけでは、WebUI に増えた画面を取りこぼす。**既存 API の組み合わせで画面を作った場合、`config/routes/api.rb` も `app/serializers/rest/` も 1 行も動かない。

⚠ [#991](https://github.com/pooza/capsicum/issues/991) の棚卸しは **`app/javascript/mastodon/features/ui/index.jsx` のルート定義を母数**にして、API 基準（[#993](https://github.com/pooza/capsicum/issues/993)）では出なかった 3 件を見つけた（**capsicum が「付ける」側だけ実装して「見る」側を持っていない**形）。**母数の取り方が違うと別のものが見える**ので、版追従でも両方を見る。

⚠ **ディレクトリ（`features/` の数）で測らない。**構造の入れ物を含むので機能の数とずれる。**ルート定義が正本。**

## トリアージ結果（v4.5.9 → v4.6.0）

### 🔴 actionable（対応候補）

| API 変化 | 内容 | Issue |
|---|---|---|
| account `show_media` / `show_media_replies` / `show_featured` | プロフィールのタブ非表示設定への追従 | [#732](https://github.com/pooza/capsicum/issues/732)（v1.44） |
| **Collections 横断**: 新 `/api/v1/collections`(+items / context / in_collections / accounts/:id/collections) ・account `feature_approval` ・status `tagged_collections` ・search `collections` ・notification 新 type **2 種**（`added_to_collection` / `collection_update`、いずれも `collection` キーで `REST::CollectionSerializer` 同梱）・role `collection_limit` ・新 entity Collection / CollectionItem / CollectionWithAccounts / ShallowTag / PartialAccount | キュレーション共有（FEP-7aa9）。**単なる新エンドポイントでなく account / status / search / notification entity に染み出す横断変更**。受信側を分割: 通知描画 [#741](https://github.com/pooza/capsicum/issues/741)（v1.41・前倒し）/ 被フィーチャー操作 [#742](https://github.com/pooza/capsicum/issues/742)（v1.44） | オーナー側 [#722](https://github.com/pooza/capsicum/issues/722)（v1.44） |

### 🟡 actionable（小粒・additive な拾い物）

| API 変化 | 内容 | Issue |
|---|---|---|
| account `avatar_description` / `header_description` | アバター / ヘッダー画像の alt テキスト | [#733](https://github.com/pooza/capsicum/issues/733)（v1.44） |
| relationship `muting_expires_at` | ミュートの有効期限 | [#734](https://github.com/pooza/capsicum/issues/734)（v1.44） |
| custom_emoji `featured` | フィーチャー絵文字（カテゴリ） | [#735](https://github.com/pooza/capsicum/issues/735)（v1.44） |
| 新 `/api/v1/profile`(show / update, avatar / header destroy) + Profile entity | プロフィール編集 v2 専用エンドポイント。現状 `update_credentials` で動作するため移行は任意 | [#736](https://github.com/pooza/capsicum/issues/736)（v1.44） |

### ⚪ passive / none（対応不要）

- **passive（additive・自動追従/degrade 済み）**: notification `fallback` ＋未知 type → 既に `NotificationType.other` へ degrade（[#721](https://github.com/pooza/capsicum/issues/721) で確認）。status `contexts_controller` 新設・preview_card `missing_attribution`。
- **none（server / web / admin / 連合内部・capsicum 無関係）**: instance `wrapstodon`（年間まとめ）/ `/api/v1/donation_campaigns` / account `email_subscriptions` ＋ `/api/v1/accounts/:id/email_subscriptions` / `/api/v1/instance/terms_of_service` / annual_report・report・ip_block 系 / ActivityPub の feature・featured 連合 serializer 群。

## パッチ追従ログ（4.6.x）

⚠ 4.7 以降は下の「4.7 GA トリアージ」節に続く。minor が上がったら `## 4.X GA トリアージ` を足し、その中に patch 追従を書く。

minor 内の patch 更新（自前 3 鯖は pooza が本番へリリース日にデプロイ済み＝**その時点で capsicum は既にその patch と通信している**）。patch でも API 応答や streaming 挙動が動くことがあるため、上と同じ diff 手順で client 影響だけ機械抽出し、結果を 1 行残す（重複確認の防止）。

### v4.6.3 → v4.6.4（2026-07-28 本番適用済み・2026-07-30 トリアージ）

**client 影響なし（capsicum コード変更ゼロ）**。bugfix / security patch。内訳:

- **サーバー側修正で capsicum が恩恵を受けるだけ**: 期限なし投票で投票できなかった不具合（[upstream #39949](https://github.com/mastodon/mastodon/pull/39949)）/「メディアを警告付きで隠す」フィルタの適用漏れ（#39946）。いずれも判定はサーバー側で、capsicum は送る／読むだけ。
- **capsicum の経路でない / 無関係**: Web Push 削除の CSRF 緩和（#39918）は `/api/web/...`（Web UI 用）で `/api/v1/push/subscription` とは別。`verify_credentials` の `follow_requests_count` から suspended 除外（#39858）はフィールド形状不変。引用投稿**編集**まわりの一連の修正（#39837 等）は capsicum が「投稿の更新（Mastodon）」を実装しない方針のため無関係。絵文字検索 / ハッシュタグ autosuggest は Web UI。ActivityPub / Account::Merging は連合内部。
- **フォーク streaming 変更（むしろ有益）**: プリセット鯖のローカル TL（= デフォルトタグ TL）で、ライブ更新にも `public:local → hashtag` リマップを追加（従来リモートのデフォルトタグ投稿が live のローカル firehose から漏れていたのを解消）。**ストリーム名ラベルは `public:local` のままでクライアントプロトコル不変**のため capsicum は変更不要。デルムリン丼・キュアスタ！で有効（美食丼＝デフォルトタグ無しは無効）。

### v4.6.4 → v4.6.5（本番 3 台適用済み・2026-08-08 トリアージ）

**client 影響なし（capsicum コード変更ゼロ）**。`app/serializers/rest/` / `app/controllers/api/` / `config/routes/api.rb` の差分がいずれも**空**で、クライアントから見える entity・エンドポイント・ルートは 1 つも動いていない。内訳:

- **Web UI 専用**: プロフィール画像クロップの oversized アップロード（[upstream #39958](https://github.com/mastodon/mastodon/pull/39958)）/ 絵文字検索リクエストのキャンセル（#39947）。いずれも `app/javascript/` 配下。
- **サーバー / 連合内部**: Collection item 読み取り属性の誤り（#40052）・item 上限の強制（#39969）/ 引用埋め込み処理の typo（#40049）/ `Account::Merging` の AccountWarning 欠落（#39982）/ `process_status_update_service` の添付 4 件上限 typo（#39978）。capsicum は送る／読むだけ。
- **フォークのサーバー設定**: nginx の access ログをマスク付き `combined_masked` へ / `proxy_pass` を `127.0.0.1` 直指定へ / rc.d の pkill パターン限定。加えて **`PUT /api/v1/statuses/:id` の `X-Mulukhiya-Purpose` 分岐を `if` から map へ寄せた**（mulukhiya#4474 の本番反映）。`if` 内の `proxy_pass` が rewrite フェーズを終端せず後段の `return 405` が勝っていた件の修正で、[#121](https://github.com/pooza/capsicum/issues/121)（Mastodon の ALT 編集・v1.57）の on-hold 解除の根拠そのもの。**クライアントプロトコルは不変**。

### v4.6.5 → v4.6.6（本番 3 台適用済み・2026-08-14 トリアージ）

**client 影響なし（capsicum コード変更ゼロ）**。`app/serializers/rest/` ・ `app/controllers/api/` ・ `config/routes/api.rb` の diff がいずれも**完全に空**。クライアントから見える entity・エンドポイント・ルートは 1 つも動いていない。4.6.x 系はこれで打ち止め見込み（次は 4.7）。

## 4.7 先読み（v4.6.6 → v4.7.0-beta.1・upstream 同士・2026-08-14）

**まだベータ・自前サーバ未デプロイ**。GA 前に safe を確定させる方針（memory `project_mastodon_46_posture`）に沿った先読み。upstream に `-bshockdon` タグはまだ無いので upstream `v4.6.6..v4.7.0-beta.1` を diff した。**現時点で破壊的変更なし・capsicum 対応不要**。差分は「無効ハンドル（invalidated username）」対応の一式のみ:

- **passive（additive・新 bool フィールド）**: account に `invalid_handle`（`if: :invalid_handle?`。webfinger で失効した remote アカウントの `! <id>` 化を表す）。未知フィールドとして無視で無害。UI バッジ化は任意の拾い物候補だが**ベータ・低価値のため起票せず様子見**。
- **passive（既存フィールドの値正規化）**: account / status / announcement の `username`（および `acct`）が `pretty_username` / `pretty_acct` 経由になった。**通常アカウントでは値不変**（`pretty_username == username`）。失効ハンドルの稀なアカウントだけ生の `! 123` でなく `123` / `123@handle.invalid` を返すようになり、むしろ表示に優しい。capsicum は受け取った値をそのまま描画するだけで parse も壊れない。
- **passive（条件変更）**: account の `suspended` を出す条件が `suspended?` → `unavailable?` に拡大。フィールド形状（bool）は不変。
- **none（内部リファクタ）**: 新規 `app/controllers/api/v1/accounts/base_controller.rb` は共通基底の抽出でルート追加なし（`config/routes/api.rb` diff 空）。

→ **2026-08-21 に GA / `-bshockdon` タグ化を確認し、上の「v4.6.6 → v4.7.0」節で再確認済み。結論は変わらなかった。**

## 4.7 GA トリアージ（v4.6.6-bshockdon → v4.7.0-bshockdon・本番 3 台適用済み・2026-08-21）

**client 影響なし（capsicum コード変更ゼロ）**。⚠ **上の「4.7 先読み」節（beta.1 時点）の結論がそのまま GA でも成立した** — beta で見た 4 項目以外にクライアント可視の変化は増えていない。フォークのタグ全体では 717 ファイル動いているが、`config/routes/api.rb` の diff は**完全に空**で、`app/serializers/rest/` は 3 ファイル計 +18/-3 行しか動いていない。

- **passive（additive・新 bool フィールド）**: account に `invalid_handle`（`if: :invalid_handle?`）。webfinger で失効した remote アカウントを示す。capsicum は未知フィールドとして無視で無害。
- **passive（条件変更・形状不変）**: account の `suspended` を出す条件が `suspended?` → `unavailable?` へ拡大（`delegate` も追随）。bool のまま。
- **passive（値の正規化）**: account / announcement / status の `username` が `pretty_username` 経由になった。通常アカウントでは値不変で、失効ハンドルの稀なケースだけ生の `! 123` でなく `123` を返す。capsicum は受け取った値をそのまま描画するので parse も壊れない。
- **none（内部リファクタ・ルート追加なし）**: 新規 `app/controllers/api/v1/accounts/base_controller.rb` へ 8 コントローラの共通処理を集約（計 -52/+24 行）。`api/v1/accounts_controller` / `admin/ip_blocks` / `collections` / `collection_items` / `in_collections` の変更もこの整理の一部。
- **none（capsicum 無関係）**: `config/routes/` の差分は `admin.rb` の 2 行のみ（管理画面）。`streaming/` は `package.json` の依存更新だけで**プロトコル不変**。`deprecation_concern` の変更は OpenTelemetry span 属性の付与で、`Deprecation` / `Sunset` ヘッダの形は不変。ActivityPub の完全性証明（`object_integrity_proof` / `multibase`）・FASP・annual_report は連合内部 / server 専用。
- **フォーク固有のオペ変更なし**: nginx / rc.d / モロヘイヤ連携（`X-Mulukhiya-Purpose` の map 等）に差分なし。[#121](https://github.com/pooza/capsicum/issues/121) の経路（4.6.5 で開通済み）は 4.7.0 でも維持されている。

実測（2026-08-21）: 美食丼 / デルムリン丼 / キュアスタ！の `/api/v2/instance` はいずれも `4.7.0`。

⚠ **この時点で書いた「モロヘイヤが 5.33.0 なので #121 はブロック中」は解消済み。**2026-09-01 に美食丼の `GET /mulukhiya/api/about` を引くと `package.version` は `5.35.0`（判定は `.config.features.<flag>` ではなく `.package.version`）。#121 の ALT 編集は **v1.60 で出荷済み**。プリセットで導線が出ないサーバーがあるのは fail-closed が効いている正常な状態で、条件の正本は `tech-notes-api.md`。

### v4.7.0 → v4.7.1（本番 3 台適用済み・2026-09-03 トリアージ）

**client 影響なし（capsicum コード変更ゼロ）**。`app/serializers/rest/` ・ `config/routes/api.rb` ・ `config/routes.rb` ・ `streaming/` の diff がいずれも**完全に空**。`app/controllers/api/` に出る差分は **`admin/` 配下 16 ファイルに `include Admin::PermissionsConcern` を 1 行ずつ足しただけ**（計 +16 行）で、管理 API の権限判定を concern へ寄せる整理。capsicum は admin API を叩かないため無関係。

実測（2026-09-03）: 美食丼 / デルムリン丼 / キュアスタ！の `/api/v2/instance` はいずれも `4.7.1`。

### v4.7.1 → v4.7.2（本番 3 台適用済み・2026-09-16 トリアージ）

**client 影響なし（capsicum コード変更ゼロ）**。`app/serializers/rest/` と `config/routes/` の diff はいずれも**完全に空**。動いたのは 4 箇所だけ。

- **none（フォーク内部・streaming）**: `streaming/index.js` の `subscriptionKeyForChannel` が、購読キーの区切りを生の NUL バイトから Unicode エスケープ表記へ変えた（フォーク #925 の後追い・`file` / `grep` がソースをバイナリ扱いして検索を取りこぼすのを避けるため）。⚠ **キーはサーバー内部の購読管理用で、WebSocket のプロトコルには出ない。**⚠ 元の patch（2026-07-05）は **DEFAULT_TAG によるローカル TL 置換と hashtag column が共有 WS で衝突する**のを直したもので、capsicum の [#1090](https://github.com/pooza/capsicum/issues/1090)（デッキの streaming 多重化）とは**別件**。
- **none（フォーク・メディア掃除）**: `app/models/media_attachment.rb` に `scope :without_default_tag`（デフォルトタグ付き投稿のメディアを「ローカル扱い」で保持する）。API 応答には出ない。
- **none（Web フォーム専用）**: `app/models/form/import.rb` の JSON 検証の順序と `json_data` の型分岐。管理画面のインポート機能で、REST API は通らない。
- **passive（応答形状は不変）**: `api/v1/notifications/requests_controller#dismiss_bulk` が `FilteredNotificationCleanupWorker` を積むようになった。応答は `render_empty` のままで、クライアントから見た契約は変わらない。

⚠ **HEIF まわりの騒ぎは capsicum / Misskey に無関係**（2026-09-15 に pooza が調査済みと明言）。モロヘイヤ 5.37.1 側の話で、Mastodon 4.7.2 のパッチ適用だけでは終わらなかったという運用の経緯。

実測（2026-09-16）: 美食丼 / デルムリン丼 / キュアスタ！の `/api/v2/instance` はいずれも `4.7.2`。

### v4.7.2 → v4.7.3（本番 3 台適用済み・2026-10-02 トリアージ）

**client 影響なし（capsicum コード変更ゼロ）**。`app/serializers/rest/` と `config/routes/api.rb` の diff は**完全に空**。`app/controllers/api/` に出たのは 2 箇所だけ（計 +2 / -1 行）。

- **none（capsicum は叩かない経路）**: `api/v1/accounts_controller#check_enabled_registrations` が `ENV['SSO_ACCOUNT_SIGN_UP']` があれば常に `forbidden` を返すようになった。⚠ これは **アプリ内でのアカウント新規作成（`POST /api/v1/accounts`）** の経路で、capsicum はサインアップを OAuth のブラウザ経路に委ねているため呼ばない。
- **none（管理 API の監査ログ）**: `api/v1/admin/accounts_controller#destroy` に `log_action :destroy` を 1 行。応答は `render_empty` のままで、capsicum は admin API を叩かない。

実測（2026-10-02）: 美食丼 / デルムリン丼 / キュアスタ！の `/api/v2/instance` はいずれも `4.7.3`。

### v4.7.3 → v4.7.4（セキュリティリリース・本番 3 台適用済み・2026-10-30 トリアージ）

**client 影響なし（capsicum コード変更ゼロ）**。`app/serializers/rest/`・`config/routes/api.rb`・`config/routes.rb`・`streaming/`・`app/controllers/api/` の diff は**いずれも完全に空**（フォークの `v4.7.3-bshockdon..` マージ後の HEAD で実測）。上流は 4.6.10 / 4.5.20 / 4.4.27 も同日に出している。

- **passive（ログインの画面だけ・上流 #40745）**: 2 段階認証を使っておらず、最後の Web ログインから 90 日を超えたアカウントが Web でログインすると、**メールのセキュリティコード**を求めるようになった。capsicum の OAuth はブラウザの中で完結するので、コードを入れれば認可画面へ進み、いつもどおりアプリへ戻る。⚠ capsicum は毎回使い捨てのセッションで Web ログインするので、**capsicum で 90 日ログインし直していない人**も対象になる。問い合わせの切り分けは [login-troubleshooting スキル](../.claude/skills/login-troubleshooting/SKILL.md) に足した。⚠ スクリーンショットの `fedi.sh` も Web のログインを curl で辿るので、`@test` が 90 日 Web でログインしていなければここで止まる（管理画面の「一時的に無効化」で 96 時間外せる）
- **passive（応答形状は不変・挙動の修正）**: アカウントの TL の `exclude_direct` が、フォローしていない相手のフォロワー限定投稿まで落としていた（#41019）。capsicum は `exclude_direct` を送っていない
- **passive（性能）**: ハッシュタグ TL の `any[]` と `min_id` の組み合わせが遅かった（#41132）。capsicum は複数タグの条件つき TL（v2.2〜）で `any[]` を使うので、速くなる側
- **none（連合）**: クロスドメインのリダイレクトの修正と鍵まわりの Hardening は ActivityPub の取得経路だけ

実測（2026-10-30）: 美食丼 / デルムリン丼 / キュアスタ！の `/api/v2/instance` はいずれも `4.7.4`。

### v4.7.4 → v4.7.5（セキュリティリリース・2026-11-04 トリアージ）

**client 影響なし（capsicum コード変更ゼロ）**。上流タグ `v4.7.4..v4.7.5` で、`app/serializers/rest/`・`config/routes`・`app/controllers/api/`・`streaming/` の diff は**いずれも完全に空**（全体で 14 ファイル・+95 / -27 行）。

- **passive（ログインの画面だけ）**: 4.7.4 で入ったメールのセキュリティコードの穴埋め（GHSA-3xjw-gv43-3w62）。⚠ **4.7.4 では 5 分の期限が判定に使われていなかった**のが効くようになり、コードは**使い捨て**になり、入力の失敗は **1 時間に 10 回まで**（超えると「回数が多すぎます」で止まる）。capsicum の OAuth はブラウザの中で完結するので、アプリ側は変わらない。[login-troubleshooting スキル](../.claude/skills/login-troubleshooting/SKILL.md) の対処手順に追記した
- **none（連合）**: 署名つきの JSON-LD を compaction する前にも上限を検査する（GHSA-cf49-73r7-rxj6・DoS 対策）
- **none（サーバーの運用）**: `Forwarded` ヘッダーより `X-Forwarded-For` を優先する（GHSA-qp4r-p842-mw5c）。同梱の `dist/nginx.conf` は `proxy_set_header Forwarded "";` を 2 箇所足した。⚠ 反映は chubo2 側
- **none（招待）**: 招待で入った人がアカウントを消しても、招待の使用回数が減らなくなった（#41458）。capsicum は招待 API を叩かない

実測（2026-11-04）: 美食丼 / デルムリン丼 / キュアスタ！の `/api/v2/instance` はいずれも `4.7.5`。

## 5.0 先読み（v4.7.3 → upstream main `5.0.0-alpha.1`・2026-10-20）

**まだタグが無い**（RC 前）。upstream main `5204e8ab94` との tree diff で見た（718 コミット）。⚠ **RC が出たら同じ手順で引き直す**（フォーク側の試しマージ pooza/mastodon#996 と同じ時期）。5.0 の目玉は Web UI の全面刷新で、フォークの 5.0 対応（pooza/mastodon の `5.0.0` マイルストーン）もほぼそちら。

**破壊的変更なし。**`config/routes/api.rb` の diff は空で、新規エンドポイントも無い。`app/serializers/rest/` と `app/controllers/api/` は 20 ファイル・+135 / -43 行。

### 🟡 actionable（小粒・additive な拾い物）

| API 変化 | 内容 | Issue |
|---|---|---|
| `verify_credentials?allow_nonfunctional=true` + credential account の `state`（`functional` / `confirmed` / `approved` / `error_code` / `error`） | メール未確認・承認待ち・無効化を見分けて出す。プリセットは招待制・承認制（pooza/mastodon#970 / #971）なので、承認前にログインした人に直接効く | [#1320](https://github.com/pooza/capsicum/issues/1320)（v2.6） |
| announcement `reactions_allowed` + 無効時の 400 | サーバーがお知らせのリアクションを無効にできる。今の capsicum は無効なサーバーでもボタンを出して 400 になる | [#1321](https://github.com/pooza/capsicum/issues/1321)（v2.6） |
| `source.spoiler_field` / preferences `posting:default:spoiler_field`（`update_credentials` で書ける） | CW 欄を最初から開く利用者設定 | [#1322](https://github.com/pooza/capsicum/issues/1322) |
| `timelines/home` の `exclude_direct` / `exclude_reblogs` / `exclude_quotes` / `exclude_replies` | ホームのサーバー側の絞り込み。4.7 以前は黙って無視される | [#1323](https://github.com/pooza/capsicum/issues/1323)（要調査） |

### ⚪ passive / none（対応不要）

- **passive（挙動の変化・形は不変）**: ⚠ **自分のブーストが、既定でホームに入らなくなる。**`FeedManager#push_to_home` が `display_own_boosts`（**既定 false**）/ `display_own_posts`（既定 true）を見るようになった。preferences に `displaying:own:boosts` / `displaying:own:posts` が増えたが**読み取り専用**で、変更は Web の設定画面だけ。⚠ **serializers / routes の diff には出ず、`app/lib/feed_manager.rb` まで引いて初めて見えた**（4.7.2 の `dismiss_bulk` と同じ穴）。capsicum で直すものではないが、**「ブーストしたのにホームに出ない」の問い合わせが来たらこれ**。
- **passive（応答の文言は不変）**: `Api::BaseController#require_user!` が `nonfunctional_reason` で分岐する形へ。403 の 3 種の文言は 4.7 と同じ。
- **passive**: instance の `registrations.oauth: true`（ブラウザ経由の新規登録ができる目印）。プリセットは招待制なので今は出番なし。
- **none（server 内部）**: media attachment の代理配信の条件が `discarded?` → `on_hold?`。`api/v2/search` の `Mastodon::SyntaxError` の rescue 撤去・admin の domain block 更新・FASP・`config/routes/admin.rb`。
- **none（Web 専用）**: `/@user@domain` が `remote_accounts#index` へ。WebUI のルート定義（`features/ui/index.jsx`）は `/pinned` と `/getting-started` の撤去、`/domain_blocks` → `/blocks/domains` の移設だけで、**新しい画面は無い**。
- **none（streaming）**: `index.js` は JSDoc の 1 行、ほかは依存の更新だけ。プロトコル不変。

### 棚卸しの母数（未使用の経路）

- `POST /api/v1/accounts`（アプリ内での新規登録）に `deprecate_api '2026-10-01'`。capsicum は OAuth のブラウザ経路なので呼ばない。
- `accounts/:id/follow` の `ref`（フォローの出どころ）。capsicum は送っていない。

⚠ **フォーク固有のオペ変更（nginx / rc.d / モロヘイヤ連携）は、`-bshockdon` タグが切られてから見る。**

### 先読みのあと、5.0.0 までに入った分（upstream 同士・2026-12-03）

先読み（10-20）より後の、ベータと RC の期間に入った機能を、v5.0.0 のタグで突き合わせた。⚠ **リリースノートの「Added」は 5.0 全体の一覧なので、どれが先読みの後に入ったかは各 PR の日付で見る。**

- 🔴 **`source.spoiler_field` は 5.0.0 に無い。**#40824 は 11-18 に差し戻された（mastodon#41743）。⚠ **リリースノートには #40824 が載ったまま**なので、ノートだけ読むと「ある」と誤読する。capsicum の [#1322](https://github.com/pooza/capsicum/issues/1322) は**値があるときだけスイッチを出す**（`posting_defaults_screen.dart`）ので、5.0.0 では出ないだけで害は無い。戻ってきたら何もせず効く
- 🟡 **`/api/v2/instance` の `configuration.collections`**（`max_items` 25 / `max_name_length` 40 / `max_description_length` 100・mastodon#41680）。capsicum は 25 件を決め打ちしている（`collection_detail_screen.dart` の `_maxMembers`）が、値は今と同じ。上限が変わったら読みに行く
- ⚪ **none（Web 専用）**: タイムラインで反応の数を出さない設定（mastodon#41561・`initial_state` だけで API に出ない）/ リレーへ公開投稿を出すかの設定（mastodon#41636・Web の設定画面だけ）/ 2 段階認証で WebAuthn を TOTP なしで使える（mastodon#41608）
- ⚪ **rc.3 → 5.0.0**: controllers / serializers / routes の変更なし。認証エラーの 422（mastodon#41503）は Devise（Web のフォーム）の設定、空の検索の 400（mastodon#40214）は capsicum の入口がすべて空の語を止めている

## パッチ追従ログ（5.0.x）

### v5.0.0 → v5.0.1 → v5.0.2（本番 3 台適用済み・2026-12-15 トリアージ）

**client 影響なし（capsicum コード変更ゼロ）**。上流タグで `app/serializers/rest/`・`config/routes`・`streaming/index.js` の diff は 2 区間とも空。`app/controllers/api/` は 5.0.1 の 2 行だけ。フォークの `v5.0.2-bshockdon` は上流タグのマージだけで、独自の変更は無い。上流は 5.0.2 と同じ日に 4.7.9 / 4.6.15 / 4.5.25 / 4.4.32 も出している（セキュリティリリース）。

- **passive（5.0.1・認可）**: `PUT statuses/:id/interaction_policy` と `POST statuses/:id/quotes/:id/revoke` に `require_user!`。アプリだけのトークン（client credentials）を弾く。capsicum は常に利用者のトークンで叩く
- **passive（5.0.2・検索の DoS 対策・#42329 / #42332）**: **512 文字を超えるハッシュタグは作らずに飛ばす**（`Tag::HASHTAG_LENGTH_LIMIT`）。投稿そのものは通り、そのタグが付かないだけでエラーは返らない。検索のインデックスからも外れる。capsicum の投稿の経路は変わらない
- **none（5.0.2・連合）**: FEP-521a の鍵の `revoked` / `expires`（#42194）。ActivityPub の取得経路だけ
- **none（5.0.2・Web 専用）**: メディアモーダルのブーストボタンの色・アカウントのギャラリーのバッジ・入力補完の幅
- **none（streaming）**: `ws` 8.23.1 → 8.23.2 だけ。プロトコルは変わらない

実測（2026-12-15）: 美食丼 / デルムリン丼 / キュアスタ！の `/api/v2/instance` はいずれも `5.0.2`。`/api/v1/streaming/health`・ローカルの公開 TL・`/api/v1/instance/translation_languages` は 200、美食丼のモロヘイヤ（5.51.0）の `/mulukhiya/api/about` も応答する。

### v5.0.2 → v5.0.3（セキュリティリリース・本番 3 台適用済み・2026-12-18 トリアージ）

**client 影響なし（capsicum コード変更ゼロ）**。上流タグで `app/serializers/rest/`・`app/controllers/api/`・`config/routes/api.rb`・`streaming/` の diff は空。フォークは 12-18 に `merge/5.0/bshockdon` で v5.0.3 を取り込み済み（`v5.0.3-bshockdon` のタグはまだ）。独自の変更は 1 件（`ce78c2d236`・テーマカラーの CSS を上流 #42419 に追従）だけで、API に触れない。上流は同じ日に 4.7.10 / 4.6.16 / 4.5.26 / 4.4.33 も出している。

- **none（セキュリティ・サーバー側）**: FEP-8b32 の EdDSA 証明の迂回（GHSA-g9cx-w6x4-9hmq・連合の取得経路）、LDAP / PAM 認証で WebAuthn の 2FA を迂回（GHSA-32f6-v6fv-7vfh・Devise の戦略）、メールのブロックでドメインを正規化していなかった（GHSA-w3cq-4mh9-vh4c）。capsicum のログインは OAuth なので、どれも経路に乗らない
- **passive（#42393）**: 5.0.2 で入ったハッシュタグの長さの上限（512 文字）を、**作るときだけ**に絞った。既にあるタグの変更が弾かれなくなっただけで、capsicum の経路は変わらない
- **none（#42374）**: Web の `/directory` を `web_app` の一覧から外し、`directory#show` へ（無効のサーバーで 404 を返すため）。capsicum は Web の `/directory` を開かない。API の `/api/v1/directory` は変わっていない
- **none（#42420）**: Web のカスタムフィードのアイコンを RSS 風から Stack に替えた（RSS との混同を避けるため）。capsicum は元から `Icons.list` で、RSS のアイコンを使っていない
- **none（Web 専用）**: リンクカードの画像・CW のぼかし・投稿日時のツールチップ・メディアモーダルのボタンなど
- **#1435（用語）**: v5.0.3 の `ja.json` は 5.0.2 から差分なし。4 キーの訳は 5.0.1 のまま、`compose.privacy.unlisted` / `compose.privacy.followers` / `privacy.message.short` は未訳のまま

実測: 2026-12-18 のトリアージの時点では 3 台とも `5.0.2`。同じ日に適用され、12-19 に美食丼 / デルムリン丼 / キュアスタ！の `/api/v2/instance` がいずれも `5.0.3` を返すことを確かめた。

### v5.0.3 → v5.0.4（本番 3 台適用済み・2026-12-19 トリアージ）

**client 影響なし（capsicum コード変更ゼロ）**。上流の差分は Web のフロント（`app/javascript`）・翻訳・`docker-compose.yml`・版番号だけで、`app/controllers/`・`app/serializers/`・`config/routes`・`streaming/`・`db/` に変更は無い。

- **none（セキュリティ・実行環境）**: 公式コンテナの Node.js を 26.15.1 へ上げた（Node 26 の JSON.parse の脆弱性）。Mastodon のコードの修正ではない。コンテナを使わないサーバーは自分で Node を上げる話で、capsicum の経路には関係しない
- **none（Web 専用）**: 画像の並びの崩れ（#42435）・検索候補の配色（#42442）・検索画面の戻るボタン（#42438）・見出しのフォーカスの枠（#42425）
- **#1435（用語）**: `compose.privacy.followers` に「フォロワー (+メンション先)」の訳が付いた。`compose.privacy.unlisted` と `privacy.message.short` は未訳のまま
- **用語の参考（#1454 編集履歴）**: 編集履歴まわりに「編集済」（`status.edited_badge`）・「更新履歴」（`status.version_history`）の訳が付いた

実測: 2026-12-19 に本番 3 台へ適用され、12-21 に美食丼 / デルムリン丼 / キュアスタ！の `/api/v2/instance` がいずれも `5.0.4` を返すことを確かめた。

## 関連

- [#721](https://github.com/pooza/capsicum/issues/721) Mastodon 4.6 互換性確認（受動・closed）
- [#121](https://github.com/pooza/capsicum/issues/121) Mastodon の ALT 編集（v1.57・4.6.5-bshockdon の nginx 修正で経路が開通）
- 方針メモは memory `project_mastodon_46_posture`
