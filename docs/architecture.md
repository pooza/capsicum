# capsicum アーキテクチャ設計

## リポジトリの構成

⚠ **`docs/CLAUDE.md` から移してきた**（2026-10-03・#1184 の棚卸し）。あちらは毎セッション全読されるので、**引くだけの一覧**はこちらに置く。

```text
capsicum/
  .claude/                # Claude Code の設定（settings.local.json だけ gitignore）
    skills/               # 名前付き手順の正本（#1114。⚠ docs 側はポインタ）
      sync-procedure/     # セッション開始時の同期
      resume-work/        # 作業中断からの復帰
      milestone-transition/  # マイルストーン完了→次着手の移行
      doc-maintenance/    # docs / メモリの棚卸し（⚠ 配置の原則は docs 側）
      login-troubleshooting/  # 「ログインできない」報告の切り分け
      release-review/     # リリース前レビュー（5 観点・赤黄緑の送り分け）
      store-release/      # 毎回のリリース手順（⚠ 工程ごとの補助ファイルつき）
    hooks/                # 守らせたいものの機械化（4 本。⚠ 規約は docs/dev-environment.md が正本）
    scripts/              # 許可確認を出さずに回すための道具（sentry-api.sh: トークンを画面に出さず Sentry を叩く / asc-status.rb: App Store Connect の審査・課金商品・TestFlight の状態を読む / play-status.rb: Google Play の各トラックに載っている版を読む）
  docs/                   # 開発ドキュメント（下の表）
  packages/               # モノレポ構成（Melos。⚠ 中身は下の「パッケージ構成」）
```

### docs の行き先

| ファイル | 中身 |
| --- | --- |
| `CLAUDE.md` | プロジェクトのルール・構造・履歴の正本 |
| `architecture.md` | 本ファイル |
| `product-policy.md` | ⚠ UI 設計方針・対応バージョン方針・運営元（UI を触る回は読む） |
| `annict-integration.md` | Annict 連携（モロヘイヤ前提・作品/エピソード検索〜感想投稿） |
| `tech-notes.md` | 落とし穴集（Dart / Flutter・体感速度・Sentry・D&D・認証）。⚠ 冒頭に行き先の表がある |
| `tech-notes-native.md` | 落とし穴集（ネイティブプッシュ APNs / WNS・CI / ビルド） |
| `tech-notes-api.md` | 落とし穴集（NodeInfo / Mastodon / Misskey / モロヘイヤ の API） |
| `dev-environment.md` | 開発マシン（macOS）・Sentry・iOS / Android 検証端末 |
| `dev-environment-claude-code.md` | Claude Code の権限設定（auto モード・allowlist）とコマンドの書き方（全端末・常時ルール） |
| `dev-environment-desktop.md` | 補助機（Linux / Windows）のセットアップ・ツールチェーン・実機検証の経路 |
| `desktop-plugin-compatibility.md` | デスクトップ対応のプラグイン棚卸し |
| `flutter-upstream-watch.md` | Flutter 上流バグの追跡（月初に手動 chase・資格情報の満了チェックも相乗り） |
| `api-gap-inventory.md` | 棚卸し: API にあって capsicum が使っていない機能（#993・1.x / 2.0 / 拾わない の 3 分類） |
| `webui-gap-inventory.md` | 棚卸し: WebUI にあって capsicum に無い機能（#991・層①＝画面 / ②＝画面内の操作 / ③＝表示要素） |
| `server-settings-gap-inventory.md` | 棚卸し: サーバー側に保存された設定の反映漏れ（#992・⚠ 「送らない = サーバー既定が効く」を壊さないための正本） |
| `mastodon-capsicum-api-watch.md` | Mastodon 新版の API 変更を client 影響でトリアージ（フォーク diff 手順つき） |
| `misskey-capsicum-api-watch.md` | Misskey 新版の API 変更を client 影響でトリアージ（マイナー毎・daisskey SHA アンカー） |
| `roadmap.md` | 枠の数・各枠の主題・1.x と 2.x の境界（⚠ 含有 Issue は Milestones が正本） |
| `large-item-workflow.md` | 大玉の進め方（棚卸し → 分類 → 設計書 → 起票）。⚠ **次に大玉を回すときに読む**（2026-10-03 に CLAUDE.md から移した・#1139） |
| `deck-ui-plan.md` | #720 デッキ表示の**入口**（結論 / 決定済み事項 1〜3 / 振り分け表 / 未決事項）。⚠ 詳細 UI 仕様ではない |
| `deck-ui-decisions.md` | デッキの**決定済み事項 4〜12 の本文**（2026-10-03 に分けた・#1184）。改める決定はここで直す |
| `deck-ui-decisions-2.md` | デッキの**決定済み事項 13 以降の本文**（2026-10-22 に分けた）。⚠⚠ **新しい決定はここに足す**（入口は表に 1 行だけ） |
| `paid-relay-plan.md` | #597 有償プッシュリレーの設計書（⚠ #596 は記録層で判定層ではない） |
| `paid-relay-baseline.md` | #597 の前提になる実測（⚠ プリセット非保有の利用者は 0 人） |
| `filter-management-plan.md` | #1047 フィルター（Mastodon）とワードミュート（Misskey）の管理画面、および適用先（context）ごとの判定（#1289）の設計書。v2.3 で実装済み |
| `doc-maintenance.md` | 配置の原則（公開境界・二重管理禁止・メモリは status を持たない）。⚠ 回す手順はスキル側 |
| `store-release-guide.md` | 初回セットアップ（署名・fastlane）とストア掲載情報・配布方針 |
| `store-listing.md` | 各ストアの掲載文（提出のたびに参照する現役ドキュメント） |
| `supporter-subscription-plan.md` | 投げ銭サブスクの商品設計（審査ノートの英文もここ） |
| `msstore-review-notes-login.md` | Microsoft Store 審査向けのログイン説明（提出のたびに再利用） |
| `brand/` | ブランドアセット（アイコン・ロゴ等） |
| `archive/` | 過去の記録（現役運用では参照しない。release-log.md / release-pipeline.md 等） |

⚠ **ポインタだけのファイル**（本文はスキル側・#1114）: `sync-procedure.md` / `milestone-transition.md` / `login-troubleshooting.md`。

## パッケージ構成

Melos によるモノレポ。4パッケージ構成。

```text
packages/
  capsicum/              メインアプリ（UI・画面・DI・ルーティング）
  capsicum_core/         ドメインモデル・Adapter インターフェース・Feature mixin（pure Dart）
  capsicum_backends/     Mastodon / Misskey API 実装・MulukhiyaService・Probing
  fediverse_objects/     API レスポンスの DTO（json_serializable）
```

### 依存関係

```text
capsicum
  ├── capsicum_core
  ├── capsicum_backends
  │     ├── capsicum_core
  │     ├── fediverse_objects
  │     └── dio
  └── fediverse_objects
```

- `capsicum_core` は外部依存を持たない pure Dart パッケージ。テストしやすい
- `fediverse_objects` は `json_annotation` のみに依存。API レスポンスの型定義に特化
- `capsicum_backends` は **SNS API（Mastodon / Misskey / モロヘイヤ）の HTTP 通信を担う唯一のパッケージ**
- `capsicum` は Flutter アプリ本体。全パッケージに依存

### HTTP をどこで叩くか（#960）

「`capsicum_backends` が唯一」は **SNS API について**の話。リレー登録・OAuth の
サーバー探索・更新チェック・素材や画像の取得のように、アダプターの API 面に乗らない
通信は `capsicum` 側にある。これらは **`service/` か `provider/` に置き、UI（`ui/screen`
・`ui/widget`）から dio を直に組まない**（差し替え口が無くなり、テストがネットワーク
必須になるため。#947 の `StickerSource` はこの形に寄せた実例）。

現時点の例外は `login_screen` / `server_selection_screen` / `search_screen` /
`media_viewer_screen` の 4 画面で、いずれも v1.54 以前からの持ち越し。触るついでに
service へ寄せる。

## 技術スタック

| カテゴリ | 選定 | 備考 |
|---------|------|------|
| HTTP | dio | インターセプター、マルチパート、キャンセルトークン |
| 認証情報保存 | flutter_secure_storage | OS セキュアストレージ（Keychain / Keystore） |
| 設定保存 | shared_preferences | 軽量 Key-Value |
| 状態管理 | Riverpod 2.x + riverpod_generator | 宣言的、testable |
| ルーティング | GoRouter | 宣言的、ディープリンク対応 |
| シリアライズ | json_serializable | DTO 生成 |
| モノレポ | Melos | パッケージ間依存管理 |
| テスト | flutter_test + mocktail | Widget テスト + モック |
| L10n | flutter_localizations + gen_l10n | 直接管理 |
| Flutter SDK | stable channel | |

## Adapter パターン

### クラス階層

```text
BackendAdapter (abstract)
└── DecentralizedBackendAdapter (abstract)
    ├── MastodonAdapter
    └── MisskeyAdapter
```

`CentralizedBackendAdapter`（Tumblr 等の中央集権型）は設けない。

### BackendAdapter

```dart
abstract class BackendAdapter {
  AdapterCapabilities get capabilities;

  FutureOr<void> applySecrets(ClientSecret? clientSecret, UserSecret userSecret);
  Future<User> getMyself();
  Future<User?> getUser(String username, [String? host]);
  Future<User> getUserById(String id);
  Future<Post> postStatus(PostDraft draft);
  Future<void> deletePost(String id);
  Future<List<Post>> getTimeline(TimelineType type, {TimelineQuery? query});
  Future<Post> getPostById(String id);
  Future<List<Post>> getThread(String postId);
  Future<void> repeatPost(String id);
  Future<void> unrepeatPost(String id);
  Future<Instance> getInstance();
  Future<Attachment> uploadAttachment(AttachmentDraft draft);
}
```

### DecentralizedBackendAdapter

```dart
abstract class DecentralizedBackendAdapter extends BackendAdapter {
  String get host;
}
```

### Feature mixin

Adapter が対応する機能を宣言するためのインターフェース。

| mixin | メソッド概要 |
|-------|-------------|
| LoginSupport | `login(LoginContext)` |
| FavoriteSupport | `favoritePost()`, `unfavoritePost()` |
| BookmarkSupport | `bookmarkPost()`, `unbookmarkPost()`, `getBookmarks()` |
| FollowSupport | `followUser()`, `unfollowUser()`, `getFollowers()`, `getFollowing()` |
| NotificationSupport | `getNotifications()`, `clearAllNotifications()` |
| SearchSupport | `search()` |
| ReactionSupport | `addReaction()`, `removeReaction()`, `getReactedBy()`。⚠ mix していても `supportsReactions` が false のことがある（本家 Mastodon。同じ adapter で Akkoma も動くため）。使えるかは `reactionSupportOf(adapter)` で見る |
| EditHistorySupport | `getPostRevisions()`。投稿の更新履歴（Mastodon / Akkoma のみ） |
| ServerBlockSupport | `getBlockedServers()`, `blockServer()`, `unblockServer()`。Mastodon / Akkoma はドメインブロック、Misskey はサーバーミュート（`serverBlockKind` で呼び分ける） |
| MisskeyFamily | メソッドなし。Misskey の流儀（呼び名・見た目）で出すかの印 |
| CustomEmojiSupport | `getEmojis()` |
| ListSupport | `getLists()`, `createList()`, `deleteList()` |
| HashtagSupport | `followHashtag()`, `unfollowHashtag()`, `getPostsByHashtag()` |

上の表は基本の 10 本だけ。ストリーミング・通報・ミュート（ワード / スレッド / リポスト）・フィルター・予約投稿など、その後に足した mixin は `packages/capsicum_core/lib/src/social/interfaces/` が正本。

**既存 mixin に abstract メンバーを足すのは破壊的変更**。その mixin を mix する外部アダプタは実装を強制される。リポジトリ内の実装が 1 つしかないうちは無害に見えるが（v1.53 で `ChannelSupport.repeatPostToChannel` を追加したときが実例）、機能追加のたびに必須メンバーを増やす形にすると mixin が「対応を宣言するインターフェース」ではなくなる。既定実装（`UnsupportedError` を投げる）を持たせるか、[AdapterCapabilities](#adaptercapabilities) 側の能力プローブで出し分けるかを先に検討する。

### AdapterCapabilities

```dart
abstract class AdapterCapabilities {
  Set<PostScope> get supportedScopes;
  Set<Formatting> get supportedFormattings;
  Set<TimelineType> get supportedTimelines;
  int? get maxPostContentLength;
}
```

## モデル変換

バックエンド固有のモデル（`fediverse_objects`）からドメインモデル（`capsicum_core`）への変換は、extension method で行う。

```dart
// capsicum_backends 内
extension CapsicumMastodonStatusExtension on mastodon.Status {
  Post toCapsicum(String localHost) { ... }
}
```

双方向マッピング（PostScope ↔ Mastodon visibility 文字列 等）には `Rosetta` パターンを使用:

```dart
final mastodonVisibilityRosetta = Rosetta(const {
  'public': PostScope.public,
  'unlisted': PostScope.unlisted,
  'private': PostScope.followersOnly,
  'direct': PostScope.direct,
});
```

## Probing（サーバー種別検出）

### 検出手順

1. `GET /.well-known/nodeinfo` → NodeInfo URL を取得
2. NodeInfo 2.0 / 2.1 を取得 → `software.name` で判定
   - `mastodon` → `BackendType.mastodon`
   - `misskey` → `BackendType.misskey`
   - その他 → 接続不可（フォークは本家互換であれば上記のいずれかで検出される）
3. `GET /mulukhiya/api/about` → HTTP 200 ならモロヘイヤあり

### BackendType

```dart
enum BackendType {
  mastodon(MastodonAdapter.create),
  misskey(MisskeyAdapter.create);

  final Future<BackendAdapter> Function(String host) createAdapter;
  const BackendType(this.createAdapter);
}
```

## モロヘイヤ連携

### 設計方針

`MulukhiyaService` は Adapter とは独立したオプショナルなサービス。Adapter が SNS 本体の API を担当し、MulukhiyaService がモロヘイヤ固有のエンドポイントを担当する。

**モロヘイヤは原則「読み取り専用」として扱う**（features 宣言・タグ検索・設定取得など）。モロヘイヤには「DB 書き込みは原則 SELECT のみ」という運用ポリシーがあり、Misskey push 通知対応で一度だけ破った経緯がある。そのため通知系の新機能を設計する際、**状態を持つ処理（subscription 管理・dedup 状態・配信履歴・push 発火など）の置き場は [capsicum-relay](https://github.com/pooza/capsicum-relay) を第一候補にする**。capsicum-relay は元々 subscriptions テーブルに INSERT する設計なので、通知系の状態追加は capsicum-relay 内に寄せる方が責務として自然。新機能で「モロヘイヤ INSERT が要るか」を判断軸にし、要るなら capsicum-relay 側に寄せられないか先に検討する。フォーク改造（pooza/mastodon, pooza/misskey）は原則行わない。

### MulukhiyaService

```dart
class MulukhiyaService {
  final Dio dio;
  final String baseUrl;          // https://{domain}/mulukhiya/api
  final String controllerType;   // "mastodon" or "misskey"
  final String version;          // セマンティックバージョン

  /// /mulukhiya/api/about にリクエストし、200 なら MulukhiyaService を返す。
  /// 404 やエラーなら null。
  static Future<MulukhiyaService?> detect(Dio dio, String domain);

  Future<MulukhiyaAbout> getAbout();
  Future<MulukhiyaHealth> getHealth();
  Future<MulukhiyaConfig> getConfig(String token);
  Future<void> updateConfig(String token, Map<String, dynamic> params);
  Future<List<MulukhiyaHandler>> getHandlerList(String token);
  // P3/P4 エンドポイントは段階的に追加
}
```

### DI（Riverpod）

```dart
@riverpod
Future<MulukhiyaService?> mulukhiyaService(ref) async {
  final account = ref.watch(currentAccountProvider);
  if (account == null) return null;
  return MulukhiyaService.detect(dio, account.host);
}
```

UI は `mulukhiyaServiceProvider` を watch し、null でなければモロヘイヤ拡張 UI を表示する。

## 状態管理

Riverpod によるプロバイダー構成:

```dart
// アカウント管理
accountManagerProvider          // 全アカウント + 現在のアカウント
currentAccountProvider          // 現在選択中のアカウント
adapterProvider                 // 現在のアカウントの BackendAdapter

// モロヘイヤ
mulukhiyaServiceProvider        // MulukhiyaService? （オプショナル）

// タイムライン（⚠ family キーにアカウントを含む。デッキで 2 アカウントの
// 同じタグを並べても混ざらないようにするため）
timelineProvider / hashtagTimelineProvider / listTimelineProvider / channelTimelineProvider

// デッキ（v2.0）
deckColumnsProvider             // カラム列（永続化される構成）
deckFocusProvider               // フォーカス中のカラム（⌘N・簡易投稿バーの宛先）

// 利用権（v2.0）
entitlementStatusProvider       // リレーを使える状態の見え方（EntitlementView）
```

⚠ **「現在のアカウント」は単数の状態だが、デッキのカラムの中ではスコープで上書きされる**（下の「デッキ」節）。`currentAccountProvider` を読むコードは、どのスコープで読まれているかで別のアカウントを指す。

## ルーティング

GoRouter による宣言的ルーティング。認証状態に応じたリダイレクト。⚠ **パスにアカウントを持たない** —— どのアカウントの画面かは `currentAccountProvider`（とデッキのスコープ上書き）で決まる。

```text
/splash                    → スプラッシュ
/server /login /eula       → サーバー選択・ログイン・利用規約
（認証済みシェル）
  ├── /home                → ホーム（タブ UI のタイムライン）
  ├── /deck                → デッキ（マルチカラム）
  ├── /compose             → 投稿
  ├── /notifications       → 通知（/notifications/all は全アカウント）
  ├── /search              → 検索
  ├── /post /profile       → 投稿詳細・プロフィール
  ├── /hashtag/:tag /list/:id /channel/:id /clip/:id /antenna/:id
  └── /settings/…          → 設定（push / supporter / backup ほか）
```

全量は `packages/capsicum/lib/src/router.dart`。

## デッキ（v2.0・#720）

タイムライン・スレッド・プロフィールなどを横に並べるマルチカラム表示。**カラムごとにアカウントを違えられる。**設計の正本は [deck-ui-plan.md](deck-ui-plan.md)（入口）と [deck-ui-decisions.md](deck-ui-decisions.md)（決定済み事項の本文）。ここには構造だけを書く。

| もの | 置き場 |
| --- | --- |
| カラム 1 本のモデル | `model/deck_column.dart`（`DeckColumn`） |
| カラム列・フォーカス | `provider/deck_provider.dart` |
| 画面とスコープの組み立て | `ui/screen/deck_screen.dart` |
| カラムのヘッダーと中身 | `ui/widget/deck_column_view.dart` |

- **カラムは 2 つの方法で識別する。**列の要素（並べ替え・削除・Widget の key）は追加時に採番する `id`、中身（provider の family キー）は `account + tab`。同じ中身のカラムを 2 本置けるので、中身だけでは並べ替えの対象を指せない
- **アカウントの解決はスコープの上書きで行う。**`DeckScreen` は、現在のアカウント以外のカラムにルートを親とする `ProviderContainer` を作り、`currentAccountProvider` を上書きする。これで `currentAdapterProvider` などを読む既存の画面・ウィジェットを書き換えずに、カラムのアカウントとして動かせる
- ⚠ **現在のアカウントのカラムはルートのコンテナをそのまま使う**（別コンテナにするとタブ UI と同じ購読キーでぶつかる）
- ⚠ **カラムから開くシート・ダイアログにもスコープを持ち越す**（`carryProviderScope`）。持ち越さないと、アカウント B のカラムの投稿をアカウント A として操作してしまう
- **カラムの TL provider が生きているのはデッキが開いている間だけ**（`mountedDeckCountProvider`）。カラム列そのものは永続化された構成なので、閉じても残る

## 添付画像のレイヤ編集（v2.0・#884）

投稿する画像に文字・カスタム絵文字のスタンプ・端末の画像を重ねる。画面は `ui/screen/image_overlay_screen.dart`、レイヤの記述は `model/image_overlay_layer.dart`（`OverlayLayerSpec`）。

- **投稿に使うのは焼き込み済みの PNG。**レイヤの記述は「もう一度編集できるようにするための控え」で、投稿経路には出てこない
- ⚠ **記述は `ui.Image` を持たない。**スタンプはショートコードと URL で覚え、再編集のときに取り直す。原寸画像を添付ごとに抱えないためで、同じ理由で下書きへそのまま書き出せる

## テキストパース

バックエンドに応じたパーサーを切り替える Strategy パターン:

- **Mastodon**: HTML パーサー（投稿内容は HTML）
- **Misskey**: MFM パーサー（Misskey Flavored Markdown）

パーサーは Riverpod で Adapter の種別に応じて注入する。

## プッシュ通知シーケンス

リレーサーバーを介した Web Push → APNs / FCM 変換で実現する。リレーの実装は [pooza/capsicum-relay](https://github.com/pooza/capsicum-relay) リポジトリが正本。初期設計判断の経緯（Ruby / VPS 選定根拠等）は歴史記録として [archive/push-relay-plan.md](archive/push-relay-plan.md) に保存。

### 登場コンポーネント

- **capsicum**: Flutter アプリ（`PushRegistrationService` が登録フローを統括）
- **Relay**: `relay.capsicum.shrieker.net`（Ruby + Sinatra + SQLite。[capsicum-relay](https://github.com/pooza/capsicum-relay)）
- **APNs / FCM**: Apple / Google のプッシュ配信
- **Fedi**: Mastodon / Misskey サーバー（本家 API）

### 誰がリレーを使えるか（v2.0・#597）

**プリセットサーバーのアカウントを 1 つでも持つ端末は、非プリセットのアカウントも含めて全部無償。**それ以外の端末は、アプリ内で購入する利用権（月額のサブスクリプション）が要る。設計の正本は [paid-relay-plan.md](paid-relay-plan.md)。

- **判定するのは relay で、クライアントは判定しない。**購入すると `POST /entitlements` で利用権トークンを受け取り（`service/entitlement_token_store.dart`・OS のセキュアストレージ）、`/register` に載せる。relay はストアのレシートを自分で検証し、利用権の無い非プリセットの登録を `/register` で断り、配送を `/push` で止める
- **クライアントが持つのは「見え方」だけ。**`provider/entitlement_status_provider.dart` が relay の `status` を `EntitlementView`（未購入 / 有効 / 猶予 / 返金済み / 失効 / プリセット）へ畳む。⚠ **知らない値は「有効」側へ倒す**（買った人に買わせるほうが重い誤案内なので）
- ⚠⚠ **プリセット利用者には課金の話を出さない。**`EntitlementView.preset` は relay へ問い合わせずに決まり、購入ボタンを出さない（不変条件は [product-policy.md](product-policy.md)）
- 状態表示・購入・復元（登録のやり直しを含む）・記録の削除の UI は共有ウィジェット `ui/widget/relay_entitlement_purchase_section.dart` 1 本で、「capsicum をサポート」と設定の「プッシュ通知」の両方から使う
- ⚠ **買っても届かないアカウント（モロヘイヤの中継が無い Misskey）は、買う前にその節で知らせる**（経緯は [paid-relay-baseline.md](paid-relay-baseline.md)「買う前に知らせる」）

### 登録フロー

アプリ起動時、プリセットサーバーのアカウントが 1 つでもあるか、利用権を持っていれば、全アカウントを登録対象にする。

```mermaid
sequenceDiagram
    autonumber
    participant App as capsicum
    participant OS as APNs / FCM
    participant Relay as Relay
    participant Fedi as Mastodon / Misskey

    Note over App: アプリ起動<br/>PushRegistrationService.registerAllAccounts
    App->>OS: デバイストークン要求<br/>(ApnsService / FcmService)
    OS-->>App: device_token

    loop 各アカウント
        App->>Relay: POST /register<br/>{ token, device_type, account, server }<br/>X-Relay-Secret: ...
        Relay-->>App: 201 { id, push_token }
        Note over App: PushKeyStore に<br/>relayId と ECDH P-256 鍵ペア<br/>(p256dh, auth) を保存
        App->>Fedi: Web Push Subscription 登録<br/>endpoint = {relay}/push/{push_token}<br/>keys = (p256dh, auth)
        Fedi-->>App: 200 OK
    end
```

### 配信フロー

Web Push ペイロードはリレーで復号せずそのまま APNs / FCM に転送し、端末側で復号する。

暗号方式は 2 つあり、端末は**両方を復号する**（Dart・iOS / macOS の NSE・Windows の 4 か所）:

| 方式 | 送ってくるもの | 復号に要るもの |
| --- | --- | --- |
| `aes128gcm`（RFC 8291） | Mastodon（`subscription[standard]=true` で選ばせる・#336）/ Misskey | body だけ |
| `aesgcm`（旧方式） | **Akkoma（Pleroma 系）**・古い Mastodon（4.3 以前） | body と `Crypto-Key`（`dh=`）/ `Encryption`（`salt=`）のヘッダ。relay が `crypto_key` / `encryption` として転送する |

⚠ **`aesgcm` は 2026-11-18 まで「対応しない」としていた。**線引きを変えたのは Akkoma のプッシュ通知のため（[#1390](https://github.com/pooza/capsicum/issues/1390)・Akkoma 3.20.1 が `aesgcm` でしか送らないことを実測）。⚠ Mastodon には引き続き `aes128gcm` を選ばせる（ヘッダ 2 本ぶん本文が長くなり、APNs の 4KB で縮退しやすいため）。

⚠ **Akkoma は本文に `Content-Type` を付けてこない。**relay は `/push` の本文を常にバイナリとして読む（フォームとして読むと route の手前で 400 になり、上流は購読を消す・[capsicum-relay#118](https://github.com/pooza/capsicum-relay/issues/118)）。

```mermaid
sequenceDiagram
    autonumber
    participant Fedi as Mastodon / Misskey
    participant Relay as Relay
    participant OS as APNs / FCM
    participant App as capsicum

    Note over Fedi: 通知発生（メンション・返信等）
    Fedi->>Relay: POST /push/{push_token}<br/>暗号化ペイロード<br/>Content-Encoding: aesgcm / aes128gcm
    Relay->>Relay: push_token で subscription 検索<br/>device_type で振り分け

    alt device_type = ios
        Relay->>OS: APNs push<br/>custom_payload に base64 body
    else device_type = android
        Relay->>OS: FCM push<br/>data に base64 body
    end
    OS-->>App: プッシュ配信
    Note over App: iOS: Notification Service Extension<br/>Android: FirebaseMessagingService<br/>が ECDH 鍵で body を復号して表示
```

### 登録解除フロー

アカウント削除時。各段階は独立に try し、途中で失敗しても後続の掃除を継続する（孤立サブスクリプション・鍵残留の最小化）。

```mermaid
sequenceDiagram
    autonumber
    participant App as capsicum
    participant Fedi as Mastodon / Misskey
    participant Relay as Relay
    participant Store as PushKeyStore

    Note over App: PushRegistrationService.unregisterAccount

    App->>Store: endpoint 読み出し
    App->>Fedi: Web Push unsubscribe(endpoint)
    Fedi-->>App: 200 / 404

    App->>Store: relayId 読み出し
    App->>Relay: DELETE /register/{relayId}<br/>X-Relay-Secret: ...
    Relay-->>App: 200 / 404

    App->>Store: 鍵・endpoint・relayId を削除
```
