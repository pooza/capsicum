import 'package:capsicum_backends/capsicum_backends.dart';
import 'package:capsicum_core/capsicum_core.dart';
// capsicum_core の `Page` (Misskey ページ) と Flutter の `Page` (Navigator)
// が衝突するため Flutter 側を hide する。ルーター本体は GoRoute / GoRouter
// のみ使うため Flutter Page は不要。
import 'package:flutter/widgets.dart' hide Page;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import 'provider/account_manager_provider.dart';
import 'ui/screen/achievement_screen.dart';
import 'ui/screen/annict_record_screen.dart';
import 'ui/screen/annict_review_screen.dart';
import 'ui/screen/announcement_screen.dart';
import 'ui/screen/antenna_edit_screen.dart';
import 'ui/screen/antenna_management_screen.dart';
import 'ui/screen/antenna_notes_screen.dart';
import 'ui/screen/avatar_decoration_screen.dart';
import 'ui/screen/bookmark_screen.dart';
import 'ui/screen/channel_edit_screen.dart';
import 'ui/screen/channel_management_screen.dart';
import 'ui/screen/channel_timeline_screen.dart';
import 'ui/screen/chat_invitations_screen.dart';
import 'ui/screen/chat_new_thread_screen.dart';
import 'ui/screen/chat_room_edit_screen.dart';
import 'ui/screen/chat_room_invite_screen.dart';
import 'ui/screen/chat_room_members_screen.dart';
import 'ui/screen/chat_room_timeline_screen.dart';
import 'ui/screen/chat_thread_list_screen.dart';
import 'ui/screen/chat_thread_screen.dart';
import 'ui/screen/clip_edit_screen.dart';
import 'ui/screen/clip_favorites_screen.dart';
import 'ui/screen/clip_management_screen.dart';
import 'ui/screen/clip_notes_screen.dart';
import 'ui/screen/collection_detail_screen.dart';
import 'ui/screen/collections_list_screen.dart';
import 'ui/screen/compose_screen.dart';
import 'ui/screen/deck_screen.dart';
import 'ui/screen/drafts_screen.dart';
import 'ui/screen/drive_manager_screen.dart';
import 'ui/screen/episode_browser_screen.dart';
import 'ui/screen/eula_screen.dart';
import 'ui/screen/favorites_screen.dart';
import 'ui/screen/filter_edit_screen.dart';
import 'ui/screen/filter_list_screen.dart';
import 'ui/screen/flash_browser_screen.dart';
import 'ui/screen/flash_view_screen.dart';
import 'ui/screen/follow_requests_screen.dart';
import 'ui/screen/followed_hashtags_screen.dart';
import 'ui/screen/gallery_detail_screen.dart';
import 'ui/screen/gallery_screen.dart';
import 'ui/screen/hashtag_timeline_screen.dart';
import 'ui/screen/home_screen.dart';
import 'ui/screen/list_management_screen.dart';
import 'ui/screen/list_members_screen.dart';
import 'ui/screen/list_timeline_screen.dart';
import 'ui/screen/login_screen.dart';
import 'ui/screen/media_catalog_screen.dart';
import 'ui/screen/media_viewer_screen.dart';
import 'ui/screen/moderation_list_screen.dart';
import 'ui/screen/mulukhiya_handlers_screen.dart';
import 'ui/screen/notification_screen.dart';
import 'ui/screen/page_view_screen.dart';
import 'ui/screen/pages_screen.dart';
import 'ui/screen/post_detail_screen.dart';
import 'ui/screen/post_list_screen.dart';
import 'ui/screen/posting_defaults_screen.dart';
import 'ui/screen/privacy_settings_screen.dart';
import 'ui/screen/profile_edit_screen.dart';
import 'ui/screen/profile_screen.dart';
import 'ui/screen/scheduled_posts_screen.dart';
import 'ui/screen/search_screen.dart';
import 'ui/screen/server_info_screen.dart';
import 'ui/screen/server_selection_screen.dart';
import 'ui/screen/settings/account_settings_screen.dart';
import 'ui/screen/settings/appearance_settings_screen.dart';
import 'ui/screen/settings/desktop_settings_screen.dart';
import 'ui/screen/settings/display_settings_screen.dart';
import 'ui/screen/settings/preferred_apps_settings_screen.dart';
import 'ui/screen/settings/push_notification_settings_screen.dart';
import 'ui/screen/settings/settings_backup_screen.dart';
import 'ui/screen/settings/supporter_screen.dart';
import 'ui/screen/settings/touch_action_settings_screen.dart';
import 'ui/screen/settings_screen.dart';
import 'ui/screen/share_account_screen.dart';
import 'ui/screen/splash_screen.dart';
import 'ui/screen/templates_manage_screen.dart';
import 'ui/screen/unified_notification_screen.dart';
import 'ui/screen/user_list_screen.dart';
import 'ui/screen/word_mute_screen.dart';
import 'ui/util/provider_scope_carrier.dart';
import 'ui/widget/desktop_menu_bar.dart';
import 'ui/widget/remote_user_list_hint.dart';
import 'ui/widget/shell_back_gesture_scope.dart';

/// Navigator key exposed for navigation from notification taps.
final rootNavigatorKey = GlobalKey<NavigatorState>();

/// 認証後ルートを包む ShellRoute 用の Navigator key (#834)。
final shellNavigatorKey = GlobalKey<NavigatorState>();

/// A [ChangeNotifier] that notifies GoRouter when auth state changes.
class _AuthNotifier extends ChangeNotifier {
  bool _isLoggedIn = false;

  bool get isLoggedIn => _isLoggedIn;

  set isLoggedIn(bool value) {
    if (_isLoggedIn != value) {
      _isLoggedIn = value;
      notifyListeners();
    }
  }
}

final _authNotifierProvider = Provider<_AuthNotifier>((ref) {
  final notifier = _AuthNotifier();

  ref.listen(accountManagerProvider, (prev, next) {
    // オフライン保持中のアカウントも「ログイン済み」に含める (#917)。含めないと、
    // 完全オフライン起動で全アカウントの probe が失敗したときに `current` が
    // null のままになり、splash が `/home` へ送った直後に下の redirect が
    // `/server`（サーバー選択画面）へ引き戻して、ログアウトしたように見える。
    // `/home` へ通れば HomeScreen が「接続できません／再試行」を出す (#792)。
    notifier.isLoggedIn = next.hasSession;
  });

  return notifier;
});

/// 認証ゲート（ログイン前に入れる画面）。
const _authLocations = {'/login', '/server', '/splash', '/eula'};

/// `/login` が必要とする引数。
class LoginArgs {
  const LoginArgs({
    required this.host,
    required this.backendType,
    this.softwareVersion,
  });

  final String host;
  final BackendType backendType;
  final String? softwareVersion;
}

/// `/login` の遷移先（クエリ付き）を組み立てる。
///
/// ⚠⚠ **`extra` で渡さないこと (#1057 / Sentry CAPSICUM-16)。**go_router は
/// `refreshListenable` が鳴るたびに現在の RouteMatchList を**シリアライズ経由で
/// 組み直す**。`extraCodec` を渡していないので `json.encoder.convert(extra)` に
/// 掛かり、[BackendType]（enum）のような JSON にできない値が 1 つでも入って
/// いると **extra が丸ごと null に落ちる**（go_router 14.8 の
/// `RouteMatchListCodec._toPrimitives`）。すると `/login` のフォールバックが
/// 走って `/server` へ飛び、**OAuth の完走を待っている `LoginScreen` がその場で
/// dispose される**。これが「認可は成功しているのにサーバー選択画面に戻る」の
/// 正体だった。クエリ文字列は location そのものなので、この経路を通らない。
///
/// ⚠ **組み立てと読み取りを 1 箇所に置いてあるのは、検査が写しを見ないため。**
/// 呼び出し側で `'/login'` を組み立て直すと、この往復のテストが実物を見なくなる。
String loginLocation(LoginArgs args) => Uri(
  path: '/login',
  queryParameters: {
    'host': args.host,
    'backend': args.backendType.name,
    if (args.softwareVersion != null) 'softwareVersion': args.softwareVersion!,
  },
).toString();

/// [loginLocation] の逆。読めなければ null（呼び出し側が `/server` へ戻す）。
///
/// ⚠ **host はホスト名（必要なら `:port` 付き）の形だけ通す**（v1.64 の
/// リリース前レビュー）。クエリで運ぶようにしたので、`@` `/` `?` を含む値が
/// `'https://$host/…'` にそのまま入りうる。正規の導線（サーバー選択画面）が
/// 渡すのは常にこの形。
LoginArgs? resolveLoginArgs(Uri uri) {
  final query = uri.queryParameters;
  final host = query['host'];
  final backendType = BackendType.values.asNameMap()[query['backend']];
  if (host == null ||
      !_loginHostPattern.hasMatch(host) ||
      backendType == null) {
    return null;
  }
  return LoginArgs(
    host: host,
    backendType: backendType,
    softwareVersion: query['softwareVersion'],
  );
}

/// `/login` に渡してよい host の形。**URL の構造を変える文字**（`/` `?` `#`
/// `@` `\`・空白・ポート以外の `:`）を含まないこと + 任意の `:port`。角括弧で
/// 囲んだ IPv6 表記（`[2001:db8::1]` / `[::1]:3000`）も通す（リリース PR の
/// Codex P2。`probeInstance` は通るのに、ここで弾いて `/server` へ戻していた）。
///
/// ⚠ **ホスト名の文字種までは絞らない。**サーバー選択画面は手入力を trim する
/// だけで渡すので、日本語ドメイン（IDN）をそのまま入力して probe が通る環境を
/// 締め出さない。守りたいのは「`https://$host/…` の組み立てで別のホストや
/// パスへすり替わらないこと」だけ。
final _loginHostPattern = RegExp(
  r'^(?:[^\s/?#@\\:\[\]]+|\[[0-9A-Fa-f:.]+\])(?::[0-9]{1,5})?$',
);

/// 行き先を決める（副作用なし）。
///
/// ⚠ **判定を純関数にしてあるのは、ログイン導線を壊さずに検査するため
/// (#1057)。**「ログイン済みなら auth 画面から追い出す」と書くと、設定から
/// 2 つ目のアカウントを足す導線（`/server` を開く）が壊れる。壊れていないことを
/// テストで固定できるよう、`redirect` の中身をここへ出してある。
///
/// ⚠⚠ **ここでログイン直後の引き上げをやらないこと (#1057)。**[location] は
/// `matchList.uri.path` で、**`push` で積んだぶんは反映されない**（go_router
/// 14.8 の `RouteMatchList.push` は `copyWith(matches:)` だけで `uri` を
/// 更新しない）。ホームから「アカウントを追加」→ `/server` → `/login` と
/// 積んでも、ここに来る [location] は `/home` のままになる。実機で 1 度
/// これを踏んで「旗は消費されたのに引き上げが起きない」状態を作った。
/// ログイン直後の遷移は [routerProvider] の listener が持つ。
@visibleForTesting
String? resolveRedirect({required bool isLoggedIn, required String location}) {
  if (!isLoggedIn && !_authLocations.contains(location)) return '/server';
  return null;
}

final routerProvider = Provider<GoRouter>((ref) {
  final authNotifier = ref.read(_authNotifierProvider);

  final router = GoRouter(
    navigatorKey: rootNavigatorKey,
    initialLocation: '/splash',
    // ⚠⚠ **OS から渡された初期ルートより `/splash` を優先する**（v1.64 の
    // リリース前レビュー）。既定の false だと、コールドスタートの deep link
    // （`capsicumauth://complete/login?host=…`）が `initialLocation` に勝ち、
    // splash / EULA を飛ばして任意ホストのログイン画面が開いた（実機で再現）。
    // Android / macOS はネイティブ側でも Flutter の deep link を切ってある。
    overridePlatformDefaultLocation: true,
    refreshListenable: authNotifier,
    redirect: (context, state) => resolveRedirect(
      isLoggedIn: authNotifier.isLoggedIn,
      location: state.matchedLocation,
    ),
    routes: [
      GoRoute(
        path: '/splash',
        builder: (context, state) => const SplashScreen(),
      ),
      GoRoute(
        path: '/server',
        // `?host=` は未接続アカウントの「接続し直す」導線 (#967)。無ければ
        // 従来どおり空欄で開く。`matchedLocation` はクエリを含まないので、
        // 上の `isOnAuth` 判定はそのまま効く。
        builder: (context, state) => ServerSelectionScreen(
          initialHost: state.uri.queryParameters['host'],
        ),
      ),
      GoRoute(
        path: '/login',
        // 引数は `extra` ではなくクエリで運ぶ (#1057)。理由は
        // [loginLocation] のコメント。
        builder: (context, state) {
          final args = resolveLoginArgs(state.uri);
          if (args == null) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (context.mounted) context.go('/server');
            });
            return const SizedBox.shrink();
          }
          return LoginScreen(
            host: args.host,
            backendType: args.backendType,
            softwareVersion: args.softwareVersion,
          );
        },
      ),
      GoRoute(
        path: '/eula',
        builder: (context, state) {
          final nextRoute = state.extra as String? ?? '/server';
          return EulaScreen(nextRoute: nextRoute);
        },
      ),
      // メディアビューアは没入フルスクリーン + 独自キーボード操作のため shell の
      // 外（root navigator 側）に置き、デスクトップメニューバーを出さない (#834)。
      GoRoute(
        path: '/media',
        builder: (context, state) {
          final extra = state.extra;
          if (extra is! Map<String, dynamic>) {
            return _goHomeAfterBuild(context);
          }
          // 開いた側（デッキのカラム）のアカウントで動かす (#1149)。
          return withExtraProviderScope(
            extra,
            MediaViewerScreen(
              attachments: extra['attachments'] as List<Attachment>,
              initialIndex: extra['initialIndex'] as int? ?? 0,
              postAuthorId: extra['postAuthorId'] as String?,
              postId: extra['postId'] as String?,
            ),
          );
        },
      ),
      // 認証後の全ルートを ShellRoute で包み、デスクトップメニューバー
      // ([DesktopMenuBar]) を常駐させる (#834)。/settings や /compose 等へ push
      // してもメニューが保持される。/media だけは没入のため上の root 側に残す。
      ShellRoute(
        navigatorKey: shellNavigatorKey,
        // ⚠ `/media` などを上に載せている間、shell の中のルートに予測型バックを
        // 受けさせない (#1318)。受けると、画像を閉じる「戻る」で下の /deck も閉じる。
        builder: (context, state, child) =>
            DesktopMenuBar(child: ShellBackGestureScope(child: child)),
        routes: [
          GoRoute(
            path: '/home',
            builder: (context, state) => const HomeScreen(),
          ),
          // デッキ (#1092)。タブ UI とは別画面（決定済み事項 8）。
          GoRoute(
            path: '/deck',
            builder: (context, state) => const DeckScreen(),
          ),
          GoRoute(
            path: '/settings',
            builder: (context, state) => const SettingsScreen(),
          ),
          GoRoute(
            path: '/settings/account',
            builder: (context, state) => const AccountSettingsScreen(),
          ),
          GoRoute(
            path: '/settings/appearance',
            builder: (context, state) => const AppearanceSettingsScreen(),
          ),
          GoRoute(
            path: '/settings/display',
            builder: (context, state) => const DisplaySettingsScreen(),
          ),
          GoRoute(
            path: '/settings/touch',
            builder: (context, state) => const TouchActionSettingsScreen(),
          ),
          GoRoute(
            path: '/settings/preferred-apps',
            builder: (context, state) => const PreferredAppsSettingsScreen(),
          ),
          // ブロック / ミュートの一覧と解除 (#1039)。設定の下だが中身は管理 UI
          // なので独立画面（#805 の様式）。
          GoRoute(
            path: '/settings/moderation',
            builder: (context, state) => const ModerationListScreen(),
          ),
          // フォロー中のハッシュタグの一覧と解除 (#1070)。#1039 と同じ構造
          // （付けられるのに外す導線が塞がる）なので様式を揃える。
          GoRoute(
            path: '/settings/followed-hashtags',
            builder: (context, state) => const FollowedHashtagsScreen(),
          ),
          // サーバー側の投稿の既定 (#1210)。Mastodon の `source[*]`。
          GoRoute(
            path: '/settings/posting-defaults',
            builder: (context, state) => const PostingDefaultsScreen(),
          ),
          // プライバシーとつながりやすさ (#1375)。
          GoRoute(
            path: '/settings/privacy',
            builder: (context, state) => const PrivacySettingsScreen(),
          ),
          // フィルターの一覧と編集 (#1047)。Mastodon の `api/v2/filters`。
          GoRoute(
            path: '/settings/filters',
            builder: (context, state) => const FilterListScreen(),
          ),
          // Misskey のワードミュート (#1290)。入口はフィルターと同じ行。
          GoRoute(
            path: '/settings/word-mutes',
            builder: (context, state) => const WordMuteScreen(),
          ),
          GoRoute(
            path: '/settings/filters/edit',
            builder: (context, state) {
              final filter = state.extra;
              return FilterEditScreen(
                filter: filter is ServerFilter ? filter : null,
              );
            },
          ),
          GoRoute(
            path: '/settings/desktop',
            builder: (context, state) => const DesktopSettingsScreen(),
          ),
          GoRoute(
            path: '/settings/push',
            builder: (context, state) => const PushNotificationSettingsScreen(),
          ),
          GoRoute(
            path: '/settings/supporter',
            builder: (context, state) => const SupporterScreen(),
          ),
          GoRoute(
            path: '/settings/backup',
            builder: (context, state) => const SettingsBackupScreen(),
          ),
          GoRoute(
            path: '/server-info',
            builder: (context, state) => const ServerInfoScreen(),
          ),
          // チャンネルを探す・管理する (#1051)。
          GoRoute(
            path: '/channels/manage',
            builder: (context, state) => const ChannelManagementScreen(),
          ),
          GoRoute(
            path: '/channels/edit',
            builder: (context, state) {
              final channel = state.extra;
              return ChannelEditScreen(
                channel: channel is Channel ? channel : null,
              );
            },
          ),
          // クリップを管理する (#1050)。
          GoRoute(
            path: '/clips/manage',
            builder: (context, state) => const ClipManagementScreen(),
          ),
          // お気に入りに入れたクリップ (#1377)。クイックチューザの奥から開く。
          GoRoute(
            path: '/clips/favorites',
            builder: (context, state) => const ClipFavoritesScreen(),
          ),
          // ⚠⚠ 開いた側（デッキのカラム）のスコープで動かす。運ばないと、別
          // アカウントのカラムの投稿から「新しいクリップ」を開いたとき、ルートで
          // 選ばれているアカウントにクリップを作る。
          GoRoute(
            path: '/clips/edit',
            builder: (context, state) {
              final extra = state.extra;
              final clip = extra is Map ? extra['clip'] : null;
              return withExtraProviderScope(
                extra,
                ClipEditScreen(clip: clip is NoteClip ? clip : null),
              );
            },
          ),
          // アンテナを管理する (#1052)。
          GoRoute(
            path: '/antennas/manage',
            builder: (context, state) => const AntennaManagementScreen(),
          ),
          GoRoute(
            path: '/antennas/edit',
            builder: (context, state) {
              final antenna = state.extra;
              return AntennaEditScreen(
                antenna: antenna is Antenna ? antenna : null,
              );
            },
          ),
          GoRoute(
            path: '/lists/manage',
            builder: (context, state) => const ListManagementScreen(),
          ),
          GoRoute(
            path: '/lists/members',
            builder: (context, state) {
              final postList = state.extra;
              if (postList is! PostList) return _goHomeAfterBuild(context);
              return ListMembersScreen(postList: postList);
            },
          ),
          GoRoute(
            path: '/compose',
            builder: (context, state) {
              final extra = state.extra as Map<String, dynamic>?;
              final restoreDraft = extra?['restoreDraft'] as Draft?;
              // 下書き復元では、埋め込みの reply / renote / channel を compose の
              // widget パラメータへ流し、リプライ/引用/チャンネル文脈を再構築する
              // (#833)。compose 側は _effectiveChannelId / _quotedPost / 送信経路が
              // これらの widget フィールドを既に参照するため本体は無改修。明示 extra
              // （通常のリプライ/引用起動）があればそちらを優先する。
              // ⚠⚠ 開いた側（デッキのカラム）のアカウントで投稿する (#1149)。
              return withExtraProviderScope(
                extra,
                ComposeScreen(
                  redraft: extra?['redraft'] as Post?,
                  replyTo: extra?['replyTo'] as Post? ?? restoreDraft?.reply,
                  quoteTo: extra?['quoteTo'] as Post? ?? restoreDraft?.renote,
                  channelId:
                      extra?['channelId'] as String? ?? restoreDraft?.channelId,
                  channelName:
                      extra?['channelName'] as String? ??
                      restoreDraft?.channelName,
                  sharedText: extra?['sharedText'] as String?,
                  initialText: extra?['initialText'] as String?,
                  restoreDraft: restoreDraft,
                  template: extra?['template'] as ComposeTemplate?,
                  // ハッシュタグの TL / カラムから開いた新規投稿 (#1172)。
                  hashtags:
                      (extra?['hashtags'] as List?)?.cast<String>() ?? const [],
                  // 「ナウプレで新規投稿」(#1300)。
                  insertNowPlaying: extra?['insertNowPlaying'] == true,
                  // 返信がチャンネルの外に出る (#1380)。
                  replyLeavesChannel: extra?['replyLeavesChannel'] as String?,
                ),
              );
            },
          ),
          // 共有されたナウプレを投稿するアカウントを選ぶ (#1348)。
          GoRoute(
            path: '/share/account',
            // ⚠ `extra` はプロセスをまたいで残らない (#1083-F)。共有の中身が
            // 無ければ選ぶものが無いので、ホームへ戻す。
            redirect: (context, state) {
              final extra = state.extra;
              return extra is Map && extra['sharedText'] is String
                  ? null
                  : '/home';
            },
            builder: (context, state) => ShareAccountScreen(
              sharedText: (state.extra as Map?)?['sharedText'] as String? ?? '',
            ),
          ),
          // Play を探す・自分の Play を削除する (#1351)。
          GoRoute(
            path: '/plays',
            builder: (context, state) => const FlashBrowserScreen(),
          ),
          GoRoute(
            path: '/play',
            builder: (context, state) {
              final extra = state.extra as Map<String, dynamic>?;
              return FlashViewScreen(
                initialFlash: extra?['flash'] as Flash?,
                flashId: extra?['flashId'] as String?,
              );
            },
          ),
          GoRoute(
            path: '/scheduled',
            builder: (context, state) => const ScheduledPostsScreen(),
          ),
          GoRoute(
            path: '/drafts',
            builder: (context, state) => const DraftsScreen(),
          ),
          GoRoute(
            // 投稿の自動処理（モロヘイヤのハンドラー）の切り替え (#1398)。
            // 入口はアカウント設定（現在のアカウント）。
            path: '/mulukhiya/handlers',
            builder: (context, state) => withExtraProviderScope(
              state.extra,
              const MulukhiyaHandlersScreen(),
            ),
          ),
          GoRoute(
            path: '/templates/manage',
            // テンプレートはアカウントごとにモロヘイヤへ保存される (#1305)。
            builder: (context, state) => withExtraProviderScope(
              state.extra,
              const TemplatesManageScreen(),
            ),
          ),
          GoRoute(
            path: '/search',
            builder: (context, state) => const SearchScreen(),
          ),
          GoRoute(
            path: '/notifications',
            builder: (context, state) => const NotificationScreen(),
          ),
          GoRoute(
            path: '/notifications/all',
            builder: (context, state) => const UnifiedNotificationScreen(),
          ),
          GoRoute(
            path: '/bookmarks',
            builder: (context, state) => const BookmarkScreen(),
          ),
          // お気に入りの一覧 (#1071)。ブックマークの隣に 1 枚足す形。
          GoRoute(
            path: '/favorites',
            builder: (context, state) => const FavoritesScreen(),
          ),
          // 自分宛のフォローリクエスト (#1040)。⚠ 通知は流れるので、溜まった
          // 申請をまとめて処理する行き先が要る。
          GoRoute(
            path: '/follow-requests',
            builder: (context, state) => const FollowRequestsScreen(),
          ),
          GoRoute(
            path: '/achievements',
            builder: (context, state) {
              final extra = state.extra;
              if (extra is! Map<String, dynamic>) {
                return _goHomeAfterBuild(context);
              }
              return AchievementScreen(
                userId: extra['userId'] as String,
                displayName: extra['displayName'] as String?,
              );
            },
          ),
          GoRoute(
            path: '/announcements',
            builder: (context, state) => const AnnouncementScreen(),
          ),
          GoRoute(
            path: '/post',
            builder: (context, state) {
              final post = state.extra;
              if (post is! Post) return _goHomeAfterBuild(context);
              return PostDetailScreen(post: post);
            },
          ),
          GoRoute(
            path: '/profile',
            builder: (context, state) {
              final user = state.extra;
              if (user is! User) return _goHomeAfterBuild(context);
              return ProfileScreen(user: user);
            },
          ),
          GoRoute(
            path: '/profile/edit',
            // ⚠ 開いた側（デッキのカラム）のアカウントを編集する (#1150)。
            builder: (context, state) =>
                withExtraProviderScope(state.extra, const ProfileEditScreen()),
          ),
          // アイコンデコレーションの付け外し (#1349)。
          GoRoute(
            path: '/profile/decorations',
            builder: (context, state) => withExtraProviderScope(
              state.extra,
              const AvatarDecorationScreen(),
            ),
          ),
          // ⚠⚠ **`extra` はプロセスをまたいで残らない (#1083-F)。**この 2 本は
          // 「タイトルと fetcher（クロージャ）」を `extra` で渡す汎用画面なので、
          // **Android のプロセス復帰で route だけが復元される**と null になる。
          // `state.extra!` のままだと、その瞬間に投げて**アプリが落ちる**。
          // クロージャは復元しようがないのでホームへ戻す（`/login` が
          // CAPSICUM-16 で同じ形にしてある。そちらへ揃えた）。
          GoRoute(
            path: '/users',
            builder: (context, state) {
              final extra = state.extra;
              if (extra is! Map<String, dynamic>) {
                return _goHomeAfterBuild(context);
              }
              return UserListScreen(
                title: extra['title'] as String,
                fetcher: extra['fetcher'] as UserListFetcher,
                remoteOrigin: extra['remoteOrigin'] as RemoteUserListOrigin?,
              );
            },
          ),
          // 投稿一覧の汎用画面 (#1072)。`/users` の投稿版。
          GoRoute(
            path: '/posts',
            builder: (context, state) {
              final extra = state.extra;
              if (extra is! Map<String, dynamic>) {
                return _goHomeAfterBuild(context);
              }
              return PostListScreen(
                title: extra['title'] as String,
                fetcher: extra['fetcher'] as PostListFetcher,
                emptyMessage: extra['emptyMessage'] as String? ?? '投稿はありません',
              );
            },
          ),
          GoRoute(
            path: '/collections',
            builder: (context, state) {
              final extra = state.extra;
              if (extra is! Map<String, dynamic>) {
                return _goHomeAfterBuild(context);
              }
              return CollectionsListScreen(
                accountId: extra['accountId'] as String,
                inCollections: extra['inCollections'] as bool? ?? false,
                ownerView: extra['ownerView'] as bool? ?? false,
                title: extra['title'] as String,
              );
            },
          ),
          GoRoute(
            path: '/collection',
            builder: (context, state) {
              final collectionId = state.extra;
              if (collectionId is! String) return _goHomeAfterBuild(context);
              return CollectionDetailScreen(collectionId: collectionId);
            },
          ),
          GoRoute(
            path: '/hashtag/:tag',
            builder: (context, state) {
              final tag = state.pathParameters['tag']!;
              return HashtagTimelineScreen(hashtag: tag);
            },
          ),
          GoRoute(
            path: '/channel/:id',
            builder: (context, state) {
              final id = state.pathParameters['id']!;
              final name = state.extra as String?;
              return ChannelTimelineScreen(channelId: id, channelName: name);
            },
          ),
          GoRoute(
            path: '/clip/:id',
            builder: (context, state) {
              final id = state.pathParameters['id']!;
              // 管理画面からはクリップそのもの、クイックチューザからは名前が来る
              // (#1050)。
              // ⚠ プロフィールのクリップの一覧からは `{'clip': NoteClip}` に開く側の
              // スコープを載せて来る (#1377)。デッキの別アカウントのカラムから
              // 開いたとき、クリップの id をそのアカウントのサーバーで引くため。
              final extra = state.extra;
              final carried = extra is Map ? extra['clip'] : null;
              final named = carried ?? extra;
              return withExtraProviderScope(
                extra,
                ClipNotesScreen(
                  clipId: id,
                  clipName: named is NoteClip
                      ? named.name
                      : (named is String ? named : null),
                ),
              );
            },
          ),
          GoRoute(
            path: '/antenna/:id',
            builder: (context, state) {
              final id = state.pathParameters['id']!;
              final name = state.extra as String?;
              return AntennaNotesScreen(antennaId: id, antennaName: name);
            },
          ),
          GoRoute(
            path: '/list/:id',
            builder: (context, state) {
              final id = state.pathParameters['id']!;
              final name = state.extra as String?;
              return ListTimelineScreen(listId: id, listName: name);
            },
          ),
          GoRoute(
            path: '/drive',
            builder: (_, _) => const DriveManagerScreen(),
          ),
          GoRoute(
            path: '/chat',
            builder: (context, state) => const ChatThreadListScreen(),
          ),
          GoRoute(
            path: '/chat/new',
            builder: (context, state) => const ChatNewThreadScreen(),
          ),
          GoRoute(
            path: '/chat/user/:userId',
            builder: (context, state) {
              // rebuild 中に extra が失われたり、push 通知タップ等で `extra` 無しで
              // 飛んでくるケース (CAPSICUM-16 と同型、#443) に備え、強制 unwrap せず
              // null の場合はメッセージ一覧へ戻す。userId からの User 復元は
              // #440 の push 通知タップ動線整備で扱う。
              final user = state.extra as User?;
              if (user == null) {
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  if (context.mounted) context.go('/chat');
                });
                return const SizedBox.shrink();
              }
              return ChatThreadScreen(otherUser: user);
            },
          ),
          GoRoute(
            path: '/chat/invitations',
            builder: (context, state) => const ChatInvitationsScreen(),
          ),
          GoRoute(
            // ':roomId' より先に登録しないと "new" が roomId として吸われる。
            path: '/chat/room/new',
            builder: (context, state) => const ChatRoomEditScreen(),
          ),
          GoRoute(
            path: '/chat/room/:roomId/edit',
            builder: (context, state) {
              final room = state.extra as ChatRoom?;
              if (room == null) {
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  if (context.mounted) context.go('/chat');
                });
                return const SizedBox.shrink();
              }
              return ChatRoomEditScreen(initialRoom: room);
            },
          ),
          GoRoute(
            path: '/chat/room/:roomId/members',
            builder: (context, state) {
              final room = state.extra as ChatRoom?;
              if (room == null) {
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  if (context.mounted) context.go('/chat');
                });
                return const SizedBox.shrink();
              }
              return ChatRoomMembersScreen(room: room);
            },
          ),
          GoRoute(
            path: '/chat/room/:roomId/invite',
            builder: (context, state) {
              final room = state.extra as ChatRoom?;
              if (room == null) {
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  if (context.mounted) context.go('/chat');
                });
                return const SizedBox.shrink();
              }
              return ChatRoomInviteScreen(room: room);
            },
          ),
          GoRoute(
            path: '/chat/room/:roomId',
            builder: (context, state) {
              // /chat/user/:userId と同じく rebuild / push 通知由来で extra が
              // 失われるケースに備え、null なら一覧へ戻す。roomId からの ChatRoom
              // 復元 (/chat/rooms/show 直叩き) は Phase E で push 通知タップ動線を
              // 整える際に扱う (#438)。
              final room = state.extra as ChatRoom?;
              if (room == null) {
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  if (context.mounted) context.go('/chat');
                });
                return const SizedBox.shrink();
              }
              return ChatRoomTimelineScreen(room: room);
            },
          ),
          GoRoute(
            path: '/gallery',
            builder: (context, state) => const GalleryScreen(),
          ),
          GoRoute(
            path: '/gallery/:id',
            builder: (context, state) {
              final post = state.extra;
              if (post is! GalleryPost) return _goHomeAfterBuild(context);
              return GalleryDetailScreen(post: post);
            },
          ),
          // Misskey ページのハブ画面 (#186)。drawer から開く。v1 では
          // 「いいねしたページ」のみ表示するが、将来 WebUI の『人気』『自分のページ』
          // を同画面に追加する想定で `/pages` 単一ルートに集約する。
          GoRoute(
            path: '/pages',
            builder: (context, state) => const PagesScreen(),
          ),
          // Misskey ページ (#186) by-id 直接遷移。push 通知や future deeplink で
          // 使う想定。state.extra に Page を渡せばその場で表示し、無ければ
          // pageId から adapter 経由で fetch する。
          GoRoute(
            path: '/page/:id',
            builder: (context, state) {
              final id = state.pathParameters['id']!;
              final page = state.extra as Page?;
              return PageViewScreen(
                initialPage: page,
                pageId: page == null ? id : null,
              );
            },
          ),
          // Misskey の正規 URL `https://host/@username/pages/<name>` 形式を
          // そのまま path として扱うルート。in-app から context.push する経路と、
          // 将来の OS 経由 deeplink の双方で使う。
          GoRoute(
            path: '/@:username/pages/:name',
            builder: (context, state) {
              final username = state.pathParameters['username']!;
              final name = state.pathParameters['name']!;
              return PageViewScreen(username: username, name: name);
            },
          ),
          // ⚠⚠ Annict の 3 画面も開いた側（デッキのカラム）のアカウントで動かす
          // (#1305)。運ばないと、美食丼のカラムの投稿フォームから開いても、ルートで
          // 選ばれている別サーバーのモロヘイヤを叩き、未連携扱い・連携失敗になる。
          GoRoute(
            path: '/episodes',
            builder: (context, state) => withExtraProviderScope(
              state.extra,
              const EpisodeBrowserScreen(),
            ),
          ),
          GoRoute(
            path: '/annict/record',
            builder: (context, state) {
              final extra = state.extra;
              final args = extra is Map ? extra['args'] : null;
              if (args is! AnnictRecordScreenArgs) {
                return _goHomeAfterBuild(context);
              }
              return withExtraProviderScope(
                extra,
                AnnictRecordScreen(args: args),
              );
            },
          ),
          GoRoute(
            path: '/annict/review',
            builder: (context, state) {
              final extra = state.extra;
              final args = extra is Map ? extra['args'] : null;
              if (args is! AnnictReviewScreenArgs) {
                return _goHomeAfterBuild(context);
              }
              return withExtraProviderScope(
                extra,
                AnnictReviewScreen(args: args),
              );
            },
          ),
          GoRoute(
            path: '/media-catalog',
            builder: (context, state) => const MediaCatalogScreen(),
          ),
        ],
      ),
    ],
  );

  // ⚠⚠ **ログイン直後は必ずホームへ出す (#1057)。**`LoginScreen` 自身も
  // `context.go('/home')` を呼ぶが、Android の OAuth は loopback callback
  // （#276 / #654）でアプリが背面に回るため、**解凍されてトークン交換が
  // 完走したときに画面が生きているとは限らない**。生きていないと
  // `if (!mounted) return;` で黙って抜け、**アカウントだけ増えて画面は
  // サーバー選択のまま**になる（保存は完走しているので再起動すると回復する）。
  //
  // ⚠ **`redirect` ではなくここでやる。**`redirect` に来る location は
  // `push` で積んだぶんを含まないので、「今どの画面に居るか」で判断できない
  // （[resolveRedirect] のコメント）。旗が立った＝ログインが完走したという
  // 事実だけで動かす。
  //
  // ⚠ 旗が立つのは [AccountManager.addAccount] だけで、呼び出し元は
  // `LoginScreen` の 1 箇所。セッション復元は通らないので、起動のたびに
  // ホームへ引き戻すことはない。
  ref.listen(accountManagerProvider, (prev, next) {
    if (!ref.read(accountManagerProvider.notifier).consumePendingPostLogin()) {
      return;
    }
    debugPrint('capsicum: router: post-login -> /home');
    router.go('/home');
  });

  return router;
});

/// `state.extra` を失った状態で復帰したときの受け皿 (#1083-F)。
///
/// ⚠⚠ **`extra` を必須で読むルートは全部これを通す (#1107)。**`state.extra!` や
/// `state.extra as T`（`?` なし）は、refresh で extra が null に落ちた瞬間
/// （JSON にできない値を積んでいた場合）や Android のプロセス復帰で投げ、
/// **その画面を開いたままアプリが落ちる**。`is!` で弾いてここへ落とすこと。
/// `router_extra_guard_test` が書き方を固定している。
///
/// build 中に遷移はできないので、次のフレームでホームへ送る。⚠ **`context` の
/// 生死を確かめてから遷移する**（`/login` の CAPSICUM-16 対応と同じ形）。
Widget _goHomeAfterBuild(BuildContext context) {
  WidgetsBinding.instance.addPostFrameCallback((_) {
    if (context.mounted) context.go('/home');
  });
  return const SizedBox.shrink();
}
