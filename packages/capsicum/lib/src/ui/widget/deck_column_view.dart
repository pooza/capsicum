import 'package:capsicum_core/capsicum_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../model/deck_column.dart';
import '../../provider/account_manager_provider.dart';
import '../../provider/channel_provider.dart';
import '../../provider/deck_provider.dart';
import '../../provider/hashtag_provider.dart';
import '../../provider/list_provider.dart';
import '../../provider/preferences_provider.dart';
import '../../provider/server_config_provider.dart';
import '../../provider/timeline_provider.dart';
import '../../util/exception_scrub.dart';
import '../screen/achievement_screen.dart';
import '../screen/announcement_screen.dart';
import '../screen/chat_thread_screen.dart';
import '../screen/collection_detail_screen.dart';
import '../screen/collections_list_screen.dart';
import '../screen/flash_view_screen.dart';
import '../screen/gallery_detail_screen.dart';
import '../screen/notification_screen.dart';
import '../screen/post_detail_screen.dart';
import '../screen/post_list_screen.dart';
import '../screen/profile_screen.dart';
import '../screen/search_screen.dart';
import '../screen/unified_announcement_view.dart';
import '../screen/unified_notification_screen.dart';
import '../screen/user_list_screen.dart';
import '../util/deck_compose.dart';
import '../util/deck_tabs.dart';
import '../util/scroll_thresholds.dart';
import '../util/stream_connection_display.dart';
import 'emoji_text.dart';
import 'filter_scope.dart';
import 'fitted_label_text.dart';
import 'notification_filter_button.dart';
import 'post_tile.dart';
import 'remote_user_list_hint.dart';
import 'retry_error_view.dart';
import 'scroll_jump_buttons.dart';
import 'timeline_older_prompt.dart';
import 'user_avatar.dart';

/// デッキのカラム 1 本 (#1092)。ヘッダーと中身。
///
/// ⚠ **接続インジケータとアカウントはカラムのヘッダーに出す**（`docs/deck-ui-plan.md`
/// 決定済み事項 7-2）。画面共通の AppBar に 1 個だけ置くと、N 本ある購読の
/// どれの状態でもないものを出すことになる（#793 の再発）。
class DeckColumnView extends ConsumerWidget {
  const DeckColumnView({super.key, required this.column});

  final DeckColumn column;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    return DecoratedBox(
      decoration: BoxDecoration(
        border: Border(right: BorderSide(color: theme.dividerColor)),
      ),
      child: Column(
        children: [
          _DeckColumnHeader(column: column),
          const Divider(height: 1),
          // タイムライン系のカラムはフィルターの適用先で包む (#1289)。
          Expanded(child: FilterScope.wrapTab(column.tab, _body(ref))),
        ],
      ),
    );
  }

  Widget _body(WidgetRef ref) {
    // ⚠ カラムのアカウントは、デッキ画面がスコープで `currentAccountProvider` に
    // 渡している (#1096)。ここで食い違うのはその割り当てが壊れたときだけで、
    // **そのまま描くと別のアカウントとして操作が外に出る**（B-2）ので出さない。
    // TL の family も、キーのアカウントと現在のアカウントが一致しないと取らない。
    if (column.account != ref.watch(currentAccountKeyProvider)) {
      return const _DeckColumnMessage('このカラムは表示できません');
    }
    final account = column.account;
    return switch (column.tab) {
      TimelineTab(:final type) => () {
        final p = timelineProvider((account: account, type: type));
        return _DeckTimelineBody(
          columnId: column.id,
          timeline: p,
          loadMore: (ref) => ref.read(p.notifier).loadMore(),
          refresh: (ref) => ref.refresh(p.future),
          setNearTop: (ref, nearTop) =>
              ref.read(p.notifier).setNearTop(nearTop),
          flushPending: (ref) => ref.read(p.notifier).flushPending(),
        );
      }(),
      HashtagTab(:final tag) => () {
        final p = hashtagTimelineProvider((account: account, spec: tag));
        return _DeckTimelineBody(
          columnId: column.id,
          timeline: p,
          loadMore: (ref) => ref.read(p.notifier).loadMore(),
          refresh: (ref) => ref.refresh(p.future),
          // ライブ購読が載ったので、本線 TL と同じくスクロール中は未表示バッファ
          // へ退避し、「新着 N 件」で開く (#1098)。
          setNearTop: (ref, nearTop) =>
              ref.read(p.notifier).setNearTop(nearTop),
          flushPending: (ref) => ref.read(p.notifier).flushPending(),
        );
      }(),
      ListTab(:final id) => () {
        final p = listTimelineProvider((account: account, id: id));
        return _DeckTimelineBody(
          columnId: column.id,
          timeline: p,
          loadMore: (ref) => ref.read(p.notifier).loadMore(),
          refresh: (ref) => ref.refresh(p.future),
          // ライブ購読が載ったので、本線 TL と同じくスクロール中は未表示バッファ
          // へ退避し、「新着 N 件」で開く (#1098)。
          setNearTop: (ref, nearTop) =>
              ref.read(p.notifier).setNearTop(nearTop),
          flushPending: (ref) => ref.read(p.notifier).flushPending(),
        );
      }(),
      ChannelTab(:final id) => () {
        final p = channelTimelineProvider((account: account, id: id));
        return _DeckTimelineBody(
          columnId: column.id,
          timeline: p,
          loadMore: (ref) => ref.read(p.notifier).loadMore(),
          refresh: (ref) => ref.refresh(p.future),
          // ライブ購読が載ったので、本線 TL と同じくスクロール中は未表示バッファ
          // へ退避し、「新着 N 件」で開く (#1098)。
          setNearTop: (ref, nearTop) =>
              ref.read(p.notifier).setNearTop(nearTop),
          flushPending: (ref) => ref.read(p.notifier).flushPending(),
        );
      }(),
      // 検索 (#1173・決定済み事項 7-3)。⚠ カラムのアカウントで検索する（スコープが
      // `currentAdapterProvider` を差し替えている）。結果から開いた先も、
      // `DeckColumnScope` を通って右隣のカラムになる。
      SearchTab() => const SearchScreen(embedded: true),
      // すべてのアカウントの通知 (#1173・決定済み事項 7-3)。⚠⚠ **中身はカラムの
      // アカウントに依らない**（`unifiedNotificationProvider` が全アカウントへ
      // fan-out する）。カラムがアカウントを 1 つ持つのはスコープと簡易投稿バーの
      // 宛先のためだけ。
      AllNotificationsTab() => const UnifiedNotificationScreen(embedded: true),
      AllAnnouncementsTab() => const UnifiedAnnouncementView(),
      NotificationsTab() => const NotificationView(),
      AnnouncementsTab() => const AnnouncementView(),
      // メッセージはフィードを持たない遷移トリガー (#439) なので、カラムにならない。
      MessagesTab() => const _DeckColumnMessage('このカラムは表示できません'),
      // カラムから開いた投稿・プロフィール (#1148)。⚠ id はサーバーローカルなので、
      // 取り直しはカラムのアカウント（スコープの currentAdapterProvider）で行う。
      PostThreadTab(:final postId) => _DeckSeededBody<Post>(
        seed: switch (column.seed) {
          final Post p when p.id == postId => p,
          _ => null,
        },
        fetch: (adapter) => adapter.getPostById(postId),
        builder: (post) => PostDetailScreen(post: post, embedded: true),
      ),
      ProfileTab(:final userId) => _DeckSeededBody<User>(
        seed: switch (column.seed) {
          final User u when u.id == userId => u,
          _ => null,
        },
        fetch: (adapter) => adapter.getUserById(userId),
        builder: (user) => ProfileScreen(user: user, embedded: true),
      ),
      // #1150: カラムの中から開いた一覧・画面。⚠ 取得はここでカラムのアカウントの
      // アダプタから組み立てる（全画面の push と同じ関数を使う）。
      final UserListTab t => switch (userListFetcher(
        ref.watch(currentAdapterProvider),
        t,
      )) {
        final fetcher? => _DeckUserList(
          // ⚠ 種類と対象が変わったら作り直す（元の投稿の取り直し）。
          key: ValueKey(t.toKey()),
          tab: t,
          fetcher: fetcher,
          seed: switch (column.seed) {
            final Post post => post,
            _ => null,
          },
        ),
        null => const _DeckColumnMessage('このアカウントでは表示できません'),
      },
      QuotesTab(:final postId) => switch (quotesFetcher(
        ref.watch(currentAdapterProvider),
        postId,
      )) {
        final fetcher? => PostListScreen(
          title: kQuotesListTitle,
          emptyMessage: kQuotesListEmptyMessage,
          fetcher: fetcher,
          embedded: true,
        ),
        null => const _DeckColumnMessage('このアカウントでは表示できません'),
      },
      AchievementsTab(:final userId) => AchievementScreen(
        userId: userId,
        displayName: column.seed is String ? column.seed! as String : null,
        embedded: true,
      ),
      CollectionsTab(:final accountId, :final mode) => CollectionsListScreen(
        accountId: accountId,
        inCollections: mode == CollectionsMode.included,
        ownerView: mode == CollectionsMode.own,
        title: '',
        embedded: true,
      ),
      CollectionTab(:final collectionId) => CollectionDetailScreen(
        collectionId: collectionId,
        embedded: true,
      ),
      GalleryPostTab(:final postId) => _DeckSeededBody<GalleryPost>(
        seed: switch (column.seed) {
          final GalleryPost p when p.id == postId => p,
          _ => null,
        },
        fetch: (adapter) => adapter is GallerySupport
            ? (adapter as GallerySupport).getGalleryPostById(postId)
            : Future.error(UnsupportedError('gallery')),
        builder: (post) => GalleryDetailScreen(post: post, embedded: true),
      ),
      FlashTab(:final flashId) => FlashViewScreen(
        initialFlash: switch (column.seed) {
          final Flash f when f.id == flashId => f,
          _ => null,
        },
        flashId: flashId,
        embedded: true,
      ),
      ChatUserTab(:final userId) => _DeckSeededBody<User>(
        seed: switch (column.seed) {
          final User u when u.id == userId => u,
          _ => null,
        },
        fetch: (adapter) => adapter.getUserById(userId),
        builder: (user) => ChatThreadScreen(otherUser: user, embedded: true),
      ),
    };
  }
}

/// アカウントが接続されていないカラム (#1096)。
///
/// 設定バックアップから移行した直後や、到達不能なアカウント（#792）。⚠ **列からは
/// 消さない**（決定済み事項 5-1）。ログインし直す / 復帰すると、そのまま動き出す。
class DeckColumnUnavailable extends StatelessWidget {
  const DeckColumnUnavailable({super.key, required this.column});

  final DeckColumn column;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final account = column.account;
    return DecoratedBox(
      decoration: BoxDecoration(
        border: Border(right: BorderSide(color: theme.dividerColor)),
      ),
      child: _DeckColumnMessage('${account.handle} は接続されていません'),
    );
  }
}

class _DeckColumnHeader extends ConsumerWidget {
  const _DeckColumnHeader({required this.column});

  final DeckColumn column;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final adapter = ref.watch(currentAdapterProvider);
    // ⚠ 種別のラベルはシートと同じものを使う（#1420）。
    final label = columnTabLabelInScope(ref, column.tab);
    // 見出しに収まらないときの短い呼び名（#1470・ローカル TL の「#タグ」）。
    final compactLabel = columnTabLabelInScope(ref, column.tab, compact: true);
    final account = column.account;
    final acct = account.handle;
    // カラムのスコープの中なので、別アカウントのカラムでもここはそのカラムの
    // アカウントになる。⚠ 割り当てが壊れているとき（本体と同じ判定）は他人の
    // アイコンを出さず、アカウント名だけにする。
    final current = ref.watch(currentAccountProvider);
    final user = current?.key == account ? current!.user : null;
    // ⚠⚠ **アカウントをまたぐカラムの見出しには、アカウントを出さない** (#1259)。
    // 中身は全アカウントのもので、カラムが持つアカウントと対応しない。出すと
    // 「このアカウントの通知」に見える。アイコン・表示名・サーバーの色を外す。
    final spansAccounts = column.tab.spansAccounts;
    final locked = ref.watch(
      deckLockedColumnsProvider.select((ids) => ids.contains(column.id)),
    );
    // ⚠ 背景はカラムのアカウントのサーバーの色 (#1152・2026-09-22 pooza)。
    // サーバーバッジと同じ [resolveHostColor] を使う。
    // ⚠⚠ **文字とアイコンを白に固定しない (#1240)。**モロヘイヤの色はそのまま
    // 返るので、サーバーが明るい色を設定していると白では読めない。背景の
    // 明るさから選ぶ（[foregroundOnHostColor]）。
    final background = spansAccounts
        ? theme.colorScheme.surfaceContainerHighest
        : resolveHostColor(ref.watch(hostThemeColorProvider), account.host);
    final foreground = spansAccounts
        ? theme.colorScheme.onSurface
        : foregroundOnHostColor(background);
    final titleStyle = theme.textTheme.titleSmall?.copyWith(color: foreground);
    final subStyle = theme.textTheme.bodySmall?.copyWith(
      color: foreground.withValues(alpha: 0.8),
    );

    // ⚠ **1 行に畳む (#1152)。**デッキはアカウントをまたいでカラムが並ぶので、
    // 誰のカラムかをアイコンと表示名で見せる。一方で狭幅（375px のカラムを
    // 2〜3 本）が前提なので、行を足して本文の面積を削らない。`@user@host` は
    // 行から外し、ツールチップで見られるようにした。
    // ⚠ 色だけに意味を持たせない（同じサーバーの別アカウントは同じ色になる）。
    // アカウントの区別はアイコンと表示名が担う。
    //
    // ⚠ **帯は 40dp**（#1242・2026-10-07 pooza「アイコンが大きい。AppBar より
    // 気持ち小さくてもいい」「padding が大きいのかも」）。以前は 48dp で、アイコン
    // 24dp・ボタンの枠 40dp・上下 4dp だった。アイコンを 20dp、枠を 36dp、上下を
    // 2dp にしてある。⚠ **枠をこれ以上詰めない**（押せる範囲も一緒に狭くなる）。
    return ColoredBox(
      color: background,
      child: IconButtonTheme(
        data: IconButtonThemeData(
          style: IconButton.styleFrom(
            iconSize: kDeckColumnHeaderIconSize,
            minimumSize: const Size.square(kDeckColumnHeaderButtonSize),
            fixedSize: const Size.square(kDeckColumnHeaderButtonSize),
            padding: EdgeInsets.zero,
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          ),
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(8, 2, 4, 2),
          child: Row(
            children: [
              Expanded(
                child: Tooltip(
                  message: spansAccounts ? 'すべてのアカウント' : acct,
                  child: Row(
                    children: [
                      if (user != null && !spansAccounts) ...[
                        UserAvatar(user: user, size: 24, compact: true),
                        const SizedBox(width: 8),
                      ],
                      Flexible(
                        child: FittedLabelText(
                          full: label,
                          compact: compactLabel,
                          style: titleStyle,
                        ),
                      ),
                      if (!spansAccounts) Text(' · ', style: subStyle),
                      if (!spansAccounts)
                        Flexible(
                          child: user != null
                              ? EmojiText(
                                  user.displayName ?? user.username,
                                  emojis: user.emojis,
                                  fallbackHost: user.host,
                                  style: subStyle,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                )
                              : Text(
                                  acct,
                                  style: subStyle,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                        ),
                    ],
                  ),
                ),
              ),
              // ⚠ ライブ購読を持つ 4 種類のカラム（本線・タグ・リスト・チャンネル）
              // すべてに出す (#1342)。以前は本線だけで、タグ・リスト・チャンネルは
              // 止まっても手がかりが何も無かった。DM には出さない (#793)。
              if (deckLiveTimeline(column) case final live?
                  when account == ref.watch(currentAccountKeyProvider))
                // カラムのスコープの中なので、別アカウントのカラムでもここは一致する。
                _DeckStreamDot(
                  key: ValueKey(live),
                  timeline: live,
                  ringColor: foreground,
                ),
              // 新規投稿の入口（案 A・#1172・決定済み事項 10）。⚠ **このカラムの
              // アカウント**で開く。誰として投稿するかは、すぐ左の見出し（アイコン・
              // 表示名・サーバーの色・#1152）が見せている。
              // ⚠ カラムの種類ごとの初期状態（タグ・チャンネル）は
              // [deckComposeExtra] が持つ。
              // ⚠ `user != null` ＝ カラムのスコープの割り当てが生きている（本体の
              // `_body` と同じ判定）。誰のアカウントか出せない状態で投稿の入口を
              // 出すと、別のアカウントとして操作が外に出る。
              if (user != null && canComposeFromColumn(column.tab, adapter))
                IconButton(
                  icon: Icon(Icons.edit_outlined, color: foreground),
                  tooltip: 'このアカウントで投稿',
                  visualDensity: VisualDensity.compact,
                  onPressed: () => openDeckCompose(context, ref, column),
                ),
              // 通知の種別の絞り込み (#1042)。⚠ **通知のカラムにだけ出す。**
              // ⚠⚠ **設定はアプリ全体で 1 つ**なので、カラムごとに別の絞り込みには
              // ならない（カラムごとに持たせるのは #1042 の要求に無く、カラムの
              // 保存形式から作り直しになる）。同じ絞り込みが全カラムに効く。
              // ⚠ 色は引数で渡す。`IconTheme` で囲んでも M3 の IconButton には
              // 効かない（`NotificationFilterButton.color` の doc が正本）。
              if (column.tab is NotificationsTab ||
                  column.tab is AllNotificationsTab)
                NotificationFilterButton(color: foreground),
              // カラムのロック (#1271・2026-10-12 pooza)。常設のカラムをうっかり
              // 閉じないための道具で、**ロック中は × を出さない**（鍵だけになり、
              // 押すと解除 ＝ 閉じるには 2 回押す）。⚠ 掛け外しは見出しで済ませる
              // （カラム編集のシートを開かせない）。
              if (locked)
                IconButton(
                  icon: Icon(Icons.lock, color: foreground),
                  tooltip: 'ロックを解除',
                  visualDensity: VisualDensity.compact,
                  onPressed: () => ref
                      .read(deckLockedColumnsProvider.notifier)
                      .setLocked(column.id, false),
                )
              else ...[
                IconButton(
                  icon: Icon(
                    Icons.lock_open,
                    // ⚠ 掛かっていない側は控えめに出す。全カラムに並ぶので、
                    // × と同じ濃さだと見出しがうるさい。
                    color: foreground.withValues(alpha: 0.6),
                  ),
                  tooltip: 'カラムをロック（閉じられないようにする）',
                  visualDensity: VisualDensity.compact,
                  onPressed: () => ref
                      .read(deckLockedColumnsProvider.notifier)
                      .setLocked(column.id, true),
                ),
                // カラムから開いたカラムは使い捨てなので、ヘッダーで閉じられる
                // ようにする (#1148)。⚠ 列から外すだけで購読は止めない
                // （autoDispose に任せる・#1093）。
                IconButton(
                  icon: Icon(Icons.close, color: foreground),
                  tooltip: 'カラムを閉じる',
                  visualDensity: VisualDensity.compact,
                  onPressed: () =>
                      ref.read(deckColumnsProvider.notifier).remove(column.id),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// 接続ドットの丸そのもの (#1238)。テストから色と縁を読むための目印。
const deckStreamDotKey = Key('deck_stream_dot');

/// カラム見出しのアイコンの大きさ (#1242)。AppBar（24dp）より一回り小さい。
const double kDeckColumnHeaderIconSize = 20;

/// カラム見出しのボタンの枠 (#1242)。⚠ 押せる範囲なので、これ以上詰めない。
const double kDeckColumnHeaderButtonSize = 36;

/// id から取り直す中身 (#1148)。開いた時点の中身（[seed]）があればそのまま描く。
///
/// 読み戻したカラム（起動し直した後）は [seed] が無いので、カラムのアカウントで
/// [fetch] する。
class _DeckSeededBody<T extends Object> extends ConsumerStatefulWidget {
  const _DeckSeededBody({
    required this.seed,
    required this.fetch,
    required this.builder,
  });

  final T? seed;
  final Future<T> Function(DecentralizedBackendAdapter adapter) fetch;
  final Widget Function(T value) builder;

  @override
  ConsumerState<_DeckSeededBody<T>> createState() => _DeckSeededBodyState<T>();
}

class _DeckSeededBodyState<T extends Object>
    extends ConsumerState<_DeckSeededBody<T>> {
  Future<T>? _future;

  @override
  void initState() {
    super.initState();
    if (widget.seed == null) _load();
  }

  void _load() {
    final adapter = ref.read(currentAdapterProvider);
    final future = adapter == null
        ? Future<T>.error(StateError('adapter is not ready'))
        : widget.fetch(adapter);
    // ⚠ 再試行では setState の中で作るので、FutureBuilder が購読するのは次の
    // フレーム。それより先に失敗すると「未処理の例外」として上がる（テストで
    // 実際に踏んだ）。画面への反映は FutureBuilder が拾うので、ここでは握る。
    //
    // ⚠ **握るだけにしない** (#1235)。利用者には「読み込みに失敗しました」と
    // 再試行の口が出るが、何で失敗したかがどこにも残らないと、回線断と恒常的な
    // 失敗（API の形が変わった等）を後から区別できない。
    future.then<void>(
      (_) {},
      onError: (Object e, StackTrace st) =>
          debugLogException('Deck column load error (${T.toString()})', e, st),
    );
    _future = future;
  }

  @override
  Widget build(BuildContext context) {
    final seed = widget.seed;
    if (seed != null) return widget.builder(seed);
    return FutureBuilder<T>(
      future: _future,
      builder: (context, snapshot) {
        final value = snapshot.data;
        if (value != null) return widget.builder(value);
        if (snapshot.hasError) {
          return RetryErrorView(
            message: '読み込みに失敗しました',
            onRetry: () => setState(_load),
          );
        }
        return const Center(child: CircularProgressIndicator());
      },
    );
  }
}

/// ユーザー一覧のカラム。件数と食い違いうる一覧には注記を付ける (#1432)。
///
/// 読み戻したカラムは [seed]（元の投稿）が無いので、リモートの投稿かを知るために
/// 元の投稿を引き直す。⚠ 一覧の取得は待たせない（注記だけが後から付く）。
class _DeckUserList extends ConsumerStatefulWidget {
  const _DeckUserList({
    super.key,
    required this.tab,
    required this.fetcher,
    required this.seed,
  });

  final UserListTab tab;
  final UserListFetcher fetcher;
  final Post? seed;

  @override
  ConsumerState<_DeckUserList> createState() => _DeckUserListState();
}

class _DeckUserListState extends ConsumerState<_DeckUserList> {
  RemoteUserListOrigin? _origin;
  bool _resolving = false;

  @override
  void initState() {
    super.initState();
    final adapter = ref.read(currentAdapterProvider);
    final seed = widget.seed;
    if (seed != null) {
      _origin = remoteUserListOrigin(adapter, widget.tab, seed);
    } else if (adapter != null &&
        userListMayBeIncomplete(adapter, widget.tab)) {
      _resolving = true;
      _resolve(adapter);
    }
  }

  Future<void> _resolve(DecentralizedBackendAdapter adapter) async {
    RemoteUserListOrigin? origin;
    try {
      final post = await adapter.getPostById(widget.tab.targetId);
      origin = remoteUserListOrigin(adapter, widget.tab, post);
    } catch (e, st) {
      // リモートか分からない。「いません」と言い切るより、注記だけ出しておく。
      debugLogException('Deck user list origin error', e, st);
      origin = RemoteUserListOrigin.unknown;
    }
    if (!mounted) return;
    setState(() {
      _origin = origin;
      _resolving = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final origin = _origin;
    final hint = origin == null
        ? null
        : RemoteUserListHint(
            label: deckOnlyTabLabel(
              ref,
              widget.tab,
              ref.watch(currentAdapterProvider),
            ),
            origin: origin,
          );
    return UserListView(
      fetcher: widget.fetcher,
      emptyMessage:
          userListEmptyMessage(ref.watch(currentAdapterProvider), widget.tab) ??
          UserListView.defaultEmptyMessage,
      footer: hint,
      // ⚠ 分かるまでは「いません」とも言わない（後から注記に変わると矛盾する）。
      emptyPlaceholder: _resolving ? const CircularProgressIndicator() : hint,
    );
  }
}

/// このカラムのライブ購読 (#1342)。見出しの接続の点と、止まったときの帯の元。
///
/// ライブ購読を持つのは本線・タグ・リスト・チャンネルの 4 種類で、どれも
/// [TimelineLiveIngest] を共有している（止まり方も同じ）。それ以外は null。
/// ⚠ DM は出さない（タブ UI と同じ判定・[streamIndicatorTimelineType]・#793）。
/// ⚠ provider は本文（`DeckColumnView._body`）と同じキーで引くこと。違うキーだと
/// 別の購読を張ってしまう。
ProviderListenable<AsyncValue<TimelineState>>? deckLiveTimeline(
  DeckColumn column,
) {
  final account = column.account;
  return switch (column.tab) {
    final TimelineTab tab => switch (streamIndicatorTimelineType(tab)) {
      final type? => timelineProvider((account: account, type: type)),
      null => null,
    },
    HashtagTab(:final tag) => hashtagTimelineProvider((
      account: account,
      spec: tag,
    )),
    ListTab(:final id) => listTimelineProvider((account: account, id: id)),
    ChannelTab(:final id) => channelTimelineProvider((
      account: account,
      id: id,
    )),
    _ => null,
  };
}

/// ライブ更新が止まっているか (#1342)。止まったカラムの帯を出す条件。
///
/// ⚠ **再接続の試行が尽きた状態（赤い点）だけ。**一時的な切断（橙）は普段から
/// 起きて数秒で戻るので、そのたびに帯を出すとうるさい。尽きた後も再試行は
/// 続き（#784）、`live` に戻って安定するとフラグは下りる（`TimelineLiveIngest`
/// の `_armExhaustedClear`）ので、帯も自然に消える。
///
/// ⚠ 利用者がライブ更新を切った（`disabled`）カラムには出さない。フラグは切った
/// 時点の値のまま残るので、見ないと「自分で止めたのに異常」に見える（v2.7 の
/// リリース前レビュー）。
bool deckColumnStreamStalled(TimelineState state) =>
    state.streamConnectionState != StreamConnectionState.disabled &&
    (state.streamReconnectExhausted ||
        state.streamConnectionState == StreamConnectionState.exhausted ||
        state.streamConnectionState == StreamConnectionState.rejected);

/// 止まったカラムの帯 (#1342)。テストから見つけるための目印。
const deckStalledBannerKey = Key('deck_stalled_banner');

/// 止まったカラムの本文の上に出す帯 (#1342)。
///
/// ⚠⚠ **SnackBar にしない。**回線が切れると全カラムが同時に止まるので、知らせが
/// 本数ぶん並ぶ。帯はカラムごとに出るので、どれが止まっているかがそのまま
/// 分かり、画面に 1 個の表示を置かない決定（決定済み事項 7-2）にも沿う。
/// 「再接続」は引っ張って更新と同じ。デスクトップでは引く操作がしにくいので、
/// 押せる入口として置く。
class DeckStalledBanner extends StatelessWidget {
  const DeckStalledBanner({
    super.key,
    required this.onReconnect,
    this.state = StreamConnectionState.exhausted,
  });

  final VoidCallback onReconnect;

  /// 帯の文面を引く状態。断られたカラムに「再試行中」と出さないために見る (#1353)。
  final StreamConnectionState state;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final style = Theme.of(
      context,
    ).textTheme.bodySmall?.copyWith(color: scheme.onErrorContainer);
    return Material(
      key: deckStalledBannerKey,
      color: scheme.errorContainer,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 2, 4, 2),
        child: Row(
          children: [
            Icon(Icons.sync_problem, size: 18, color: scheme.onErrorContainer),
            const SizedBox(width: 8),
            // ⚠ 文面は正本の表から取る。#784 で再試行は諦めないので「止まった」
            // とは書かない（見出しの点のツールチップと揃える）。
            Expanded(
              child: Text(
                streamConnectionTooltip(
                  streamConnectionDisplay(context, state).label,
                ),
                style: style,
              ),
            ),
            TextButton(
              onPressed: onReconnect,
              style: TextButton.styleFrom(
                foregroundColor: scheme.onErrorContainer,
                visualDensity: VisualDensity.compact,
              ),
              child: const Text('再接続'),
            ),
          ],
        ),
      ),
    );
  }
}

/// カラム単位の接続状態 (#1092・決定済み事項 7-2)。
class _DeckStreamDot extends ConsumerWidget {
  const _DeckStreamDot({
    super.key,
    required this.timeline,
    required this.ringColor,
  });

  /// [deckLiveTimeline] が返したこのカラムのライブ購読。
  final ProviderListenable<AsyncValue<TimelineState>> timeline;

  /// 縁取りの色。見出しの文字と同じ色を渡す (#1238)。
  ///
  /// ⚠ 状態の色（緑・黄・橙・赤・灰）は固定なので、サーバーの色が明るい黄や緑だと
  /// 点が背景に埋もれる。**色は状態の意味を持つので変えず**、背景と必ず対比する
  /// 色で縁を取る。
  final Color ringColor;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final async = ref.watch(timeline);
    final state = async.isLoading
        ? StreamConnectionState.connecting
        : async.valueOrNull?.streamConnectionState ??
              StreamConnectionState.connecting;
    final (:color, :label) = streamConnectionDisplay(context, state);
    return Tooltip(
      message: streamConnectionTooltip(label),
      child: Padding(
        // ⚠ 縁のぶん（1dp × 2）だけ箱を広げ、余白を詰める。塗りの直径 8dp と
        // 行の中で占める幅（24dp）は変えない。
        padding: const EdgeInsets.all(7),
        child: Container(
          key: deckStreamDotKey,
          width: 10,
          height: 10,
          decoration: BoxDecoration(
            color: color,
            shape: BoxShape.circle,
            border: Border.all(color: ringColor),
          ),
        ),
      ),
    );
  }
}

class _DeckColumnMessage extends StatelessWidget {
  const _DeckColumnMessage(this.message);

  final String message;

  @override
  Widget build(BuildContext context) => Center(
    child: Padding(
      padding: const EdgeInsets.all(16),
      child: Text(message, textAlign: TextAlign.center),
    ),
  );
}

/// TL 系カラムの中身。4 系統（本線 / ハッシュタグ / リスト / チャンネル）で共有する。
///
/// ⚠ 操作を関数で受け取るのは、4 系統の Notifier の型がそれぞれ違うため。
class _DeckTimelineBody extends ConsumerStatefulWidget {
  const _DeckTimelineBody({
    required this.columnId,
    required this.timeline,
    required this.loadMore,
    required this.refresh,
    this.setNearTop,
    this.flushPending,
  });

  /// このカラムの [DeckColumn.id]。メニューの「タイムラインを更新」/ `Ctrl+R` が
  /// フォーカス中のカラムを引くための鍵 (#1157 / #1170)。
  final String columnId;

  final ProviderListenable<AsyncValue<TimelineState>> timeline;
  final Future<void> Function(WidgetRef ref) loadMore;
  final Future<TimelineState> Function(WidgetRef ref) refresh;

  /// 先頭から離れている間、ライブの新着を一覧へ差し込まず溜める (#296)。
  /// 本線 TL だけが持つ。
  final void Function(WidgetRef ref, bool nearTop)? setNearTop;
  final void Function(WidgetRef ref)? flushPending;

  @override
  ConsumerState<_DeckTimelineBody> createState() => _DeckTimelineBodyState();
}

class _DeckTimelineBodyState extends ConsumerState<_DeckTimelineBody> {
  final _scrollController = ScrollController();
  bool? _nearTop;

  /// 引っ張って更新の弧。メニュー / `Ctrl+R` からもここを起こす (#1157)。
  final _refreshKey = GlobalKey<RefreshIndicatorState>();

  /// 登録する再読み込み。
  ///
  /// ⚠⚠ **`RefreshIndicator.show()` を通す。**provider を直接 refresh すると弧が
  /// 出ないので「メニューが効いていない」ように見える（タブ UI は
  /// `_refreshIndicatorKey` で同じことをしている・#841）。
  Future<void> _showRefresh() async => _refreshKey.currentState?.show();

  /// 再読み込みの登録口。⚠ `dispose` では `ref` が使えないので initState で掴む。
  DeckColumnRefreshNotifier? _refreshRegistry;

  @override
  void initState() {
    super.initState();
    _scrollController.addListener(_onScroll);
    _refreshRegistry = ref.read(deckColumnRefreshProvider.notifier);
    // ⚠⚠ **フレームの後で登録する。**initState 中に provider を書き換えると
    // Riverpod の assert に当たる（`desktopTimelineRefreshProvider` の登録も
    // 同じ理由で post-frame にしてある）。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _refreshRegistry?.register(widget.columnId, _showRefresh);
      // ⚠ **開いた時点で「先頭に居る」と名乗る** (#1235)。`_isNearTop` は
      // notifier に 1 つしか無く、同じ TL を見ている別の画面（重複カラム・下に
      // 残るタブ UI）と共有している。名乗らないと、前に見ていた側が離れた位置の
      // まま残した値を引き継ぎ、先頭に居るのに新着が溜まり続ける。
      // ⚠ 「最後に現れたか、閾値をまたいだ側の値が効く」が、共有したままで
      // 取れるいちばん素直な規則（いま操作している画面がたいてい勝つ）。
      widget.setNearTop?.call(ref, true);
    });
  }

  @override
  void dispose() {
    _scrollController.removeListener(_onScroll);
    _scrollController.dispose();
    // ⚠ 解除もフレームの後。⚠ **自分が登録したぶんだけ外す**（列の入れ替えで
    // 同じ id のカラムが先に登録し直していたら触らない）。
    final registry = _refreshRegistry;
    final id = widget.columnId;
    if (registry != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        try {
          registry.unregister(id, _showRefresh);
        } on StateError {
          // ⚠ ルートのコンテナごと畳まれた後のフレームで走ることがある
          // （アプリの終了・テストのツリー差し替え）。外す先が無いので握る。
        }
      });
    }
    super.dispose();
  }

  void _jumpTo(double offset) {
    if (!_scrollController.hasClients) return;
    _scrollController.animateTo(
      offset,
      duration: const Duration(milliseconds: 300),
      curve: Curves.easeOut,
    );
  }

  void _onScroll() {
    final position = _scrollController.position;
    final nearTop = isNearTop(position);
    if (nearTop != _nearTop) {
      // ⚠ △ の出し分けに使うので、`setNearTop` が無いカラムでも追う (#1244)。
      setState(() => _nearTop = nearTop);
      widget.setNearTop?.call(ref, nearTop);
    }
    if (shouldLoadMore(position)) {
      // 継続エラー時は自動再試行を止める (#678)。回復は引っ張って更新。
      final state = ref.read(widget.timeline).valueOrNull;
      if (state == null || state.loadMoreError != null) return;
      widget.loadMore(ref);
    }
  }

  @override
  Widget build(BuildContext context) {
    final timeline = ref.watch(widget.timeline);
    return timeline.when(
      skipLoadingOnRefresh: true,
      data: (state) {
        final list = state.posts.isEmpty
            ? ListView(
                controller: _scrollController,
                children: [
                  const SizedBox(height: 120),
                  // 空のまま続きがあるときは、手で先を引く入口を出す (#1283)。
                  // どの TL も続き読みは消す前の末尾から進む (#1292)。
                  if (state.hasMore)
                    Center(
                      child: TimelineOlderPrompt(
                        isLoading: state.isLoadingMore,
                        onLoadOlder: () => widget.loadMore(ref),
                      ),
                    )
                  else
                    const Center(child: Text('投稿がありません')),
                ],
              )
            : ListView.separated(
                controller: _scrollController,
                itemCount:
                    state.posts.length +
                    (state.isLoadingMore || olderStalled(state) ? 1 : 0),
                separatorBuilder: (_, _) => const Divider(height: 1),
                itemBuilder: (context, index) {
                  if (index >= state.posts.length) {
                    // 上限まで引いても見える投稿が出なかったときは、手で先を
                    // 引ける入口を出す (#1292)。
                    if (!state.isLoadingMore) {
                      return TimelineOlderPrompt(
                        isLoading: false,
                        onLoadOlder: () => widget.loadMore(ref),
                      );
                    }
                    return const Padding(
                      padding: EdgeInsets.all(16),
                      child: Center(child: CircularProgressIndicator()),
                    );
                  }
                  final post = state.posts[index];
                  // 投稿 id をキーにして State を投稿に固定する (#909)。
                  return PostTile(key: ValueKey(post.id), post: post);
                },
              );
        return Column(
          children: [
            // 止まったカラムの帯 (#1342)。「再接続」はメニュー / `Ctrl+R` と同じく
            // 引っ張って更新の弧を通す。
            if (deckColumnStreamStalled(state))
              DeckStalledBanner(
                onReconnect: _showRefresh,
                state:
                    state.streamConnectionState ==
                        StreamConnectionState.rejected
                    ? StreamConnectionState.rejected
                    : StreamConnectionState.exhausted,
              ),
            if (state.pendingCount > 0 && widget.flushPending != null)
              TextButton(
                onPressed: () => widget.flushPending!(ref),
                child: Text('新着 ${state.pendingCount} 件'),
              ),
            Expanded(
              child: Stack(
                children: [
                  RefreshIndicator(
                    // メニュー / `Ctrl+R` からも同じ弧を起こす (#1157 / #1170)。
                    key: _refreshKey,
                    onRefresh: () => widget.refresh(ref),
                    child: list,
                  ),
                  // 先頭・末尾へ飛ぶ (#1244・2026-10-09 pooza)。⚠ **カラムごと**に
                  // 置く（画面に 1 組だけ置いてフォーカス中のカラムへ効かせる案は
                  // 採っていない —— どのカラムが動くかが押すまで分からない）。
                  if (state.posts.isNotEmpty)
                    Positioned(
                      right: 8,
                      bottom: 8,
                      child: ScrollJumpButtons(
                        showTop: _nearTop == false,
                        onTop: () => _jumpTo(0),
                        onBottom: () =>
                            _jumpTo(_scrollController.position.maxScrollExtent),
                      ),
                    ),
                ],
              ),
            ),
          ],
        );
      },
      loading: () => const Center(child: CircularProgressIndicator()),
      error: (error, _) => RetryErrorView(
        message: '読み込みに失敗しました',
        isRetrying: timeline.isLoading,
        onRetry: () => widget.refresh(ref),
      ),
    );
  }
}
