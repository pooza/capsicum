import 'dart:async';

import 'package:capsicum_backends/capsicum_backends.dart' show ServerLinkGroup;
import 'package:capsicum_core/capsicum_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:window_manager/window_manager.dart';

import '../../constants.dart';
import '../../model/account.dart';
import '../../model/deck_column.dart';
import '../../provider/account_manager_provider.dart';
import '../../provider/annual_report_provider.dart';
import '../../provider/deck_provider.dart';
import '../../provider/platform_providers.dart';
import '../../provider/preferences_provider.dart';
import '../../provider/server_links_provider.dart';
import '../../provider/supporter_purchase_provider.dart';
import '../../provider/timeline_provider.dart';
import '../../service/resident_mode_service.dart';
import '../../url_helper.dart';
import '../../util/action_labels.dart';
import '../../util/oauth_scope_error.dart';
import '../util/about_dialog.dart';
import '../util/annual_report_link.dart';
import '../util/deck_close_unlocked.dart';
import '../util/deck_navigation.dart';
import '../util/deck_tabs.dart';
import '../util/launch_url_toast.dart';
import '../util/provider_scope_carrier.dart';
import 'desktop_menu_model.dart';
import 'notification_filter_button.dart';

/// デスクトップメニューの /（Ctrl+R）の「タイムラインを更新」から、現在表示中の
/// タイムライン（HomeScreen）のリフレッシュを呼ぶためのコールバック登録口 (#834)。
/// HomeScreen がマウント中に自身の _refreshCurrentTimeline を登録し、Shell 上の
/// メニューはこれを読み出して呼ぶ。未登録なら no-op。
final desktopTimelineRefreshProvider = StateProvider<Future<void> Function()?>(
  (ref) => null,
);

/// ドロワーと macOS グローバルメニュー (#712) を同一ソースで駆動するための
/// ナビゲーション項目モデル。feature-gate と動的リストを 1 箇所で評価し、
/// `Drawer` の `ListTile` と `PlatformMenuBar` の項目を両方ここから生成することで、
/// メニューを別実装してドロワーと乖離するのを防ぐ（issue の「設計の肝」）。
class HomeNavItem {
  final String title;
  final IconData icon;

  /// 0 なら非表示。お知らせの未読件数バッジ等に使う。
  final int badge;

  /// デスクトップメニュー (#712/#841) に割り当てるショートカット。null なら無し。
  /// 主修飾キー（mac=Cmd / win-linux=Ctrl）は [MenuShortcut] が吸収する。ドロワーの
  /// `ListTile` では使わない（モバイルにメニューショートカットは無い）。
  final MenuShortcut? shortcut;

  /// 項目選択時のアクション。ドロワー経由ではドロワーを閉じてから、メニュー
  /// 経由ではそのまま呼ばれる（呼び分けは生成側の `onActivate` で吸収）。
  final VoidCallback onSelected;

  const HomeNavItem({
    required this.title,
    required this.icon,
    this.badge = 0,
    this.shortcut,
    required this.onSelected,
  });
}

/// 「表示 > カラム」に出す 1 行 (#1170・`docs/deck-ui-plan.md` 決定済み事項 11)。
///
/// **カラムの見出しと同じ「タブ名 · 表示名」**にする（#1152）。デッキはアカウントを
/// またいでカラムが並ぶので、種別だけでは同じ行が何本も並ぶ。
///
/// デッキの帯のコマのツールチップ（#1404）も、これをルートのスコープで呼ぶ。
///
/// ⚠ **ここはルートのスコープ**（メニューバーは ShellRoute に常駐している）。
/// 種別のラベルはそのカラムのアカウントのアダプタで決めるが、[allLists] と
/// `tabLabel` が読む設定系 provider は**現在のアカウントのもの**になる。
/// 別アカウントのリストのカラムは一覧から引けず、保存した名前（無ければ id）に
/// なる —— 見出し（カラムの中は
/// 正しいスコープ）とは食い違うが、**メニューの 1 行のために全アカウントのリストを
/// 取りに行くほうが高い**ので、ここは割り切る。チャンネルも同じで、別アカウントの
/// カラムは現在のアカウントのサーバーへ引きに行って見つからず、id になる (#1296)。
String deckColumnMenuLabel(
  WidgetRef ref,
  DeckColumn column,
  AccountManagerState accountState,
  List<PostList> allLists,
) {
  final account = accountState.accounts
      .where((a) => a.key == column.account)
      .firstOrNull;
  // ⚠ 種別のラベルは見出し・シートと同じ芯を通す（#1420）。
  final label = columnTabLabel(ref, column.tab, account?.adapter, allLists);
  // ⚠ アカウントをまたぐカラムには、アカウント名を添えない (#1259)。
  if (column.tab.spansAccounts) return label;
  final who =
      account?.user.displayName ??
      account?.user.username ??
      column.account.handle;
  return '$label · $who';
}

/// フォーカス中のカラムの隣のカラムの id (#1258)。移る先が無ければ null。
///
/// - **端では止める**（回り込まない）。右端で「次」を押して左端へ飛ぶと、
///   どこへ行ったかを見失う。
/// - フォーカスがまだ無い（[focusedId] が null か、列に無い）ときは、どちらの
///   向きでも**先頭のカラム**へ移る。最初の 1 打で、どこかへは入れるように。
String? adjacentDeckColumnId(
  List<String> columnIds,
  String? focusedId, {
  required bool forward,
}) {
  if (columnIds.isEmpty) return null;
  final index = focusedId == null ? -1 : columnIds.indexOf(focusedId);
  if (index < 0) return columnIds.first;
  final next = forward ? index + 1 : index - 1;
  if (next < 0 || next >= columnIds.length) return null;
  return columnIds[next];
}

const _deckColumnDigitKeys = [
  LogicalKeyboardKey.digit1,
  LogicalKeyboardKey.digit2,
  LogicalKeyboardKey.digit3,
  LogicalKeyboardKey.digit4,
  LogicalKeyboardKey.digit5,
  LogicalKeyboardKey.digit6,
  LogicalKeyboardKey.digit7,
  LogicalKeyboardKey.digit8,
  LogicalKeyboardKey.digit9,
];

/// 左から [index] 本目（0 始まり）のカラムへ直接移るショートカット (#1258)。
/// 主修飾 + 1〜9。10 本目以降は null（メニューから選ぶか、隣へ送る）。
MenuShortcut? deckColumnDigitShortcut(int index) =>
    index >= 0 && index < _deckColumnDigitKeys.length
    ? MenuShortcut(_deckColumnDigitKeys[index])
    : null;

/// Persist the currently selected tab to SharedPreferences.
void saveLastTab(WidgetRef ref) {
  final account = ref.read(currentAccountProvider);
  if (account == null) return;
  final storageKey = account.key.toStorageKey();
  final tab = ref.read(selectedTabProvider);
  ref.read(lastTabProvider(storageKey).notifier).save(tab.toKey());
}

/// お知らせがタブとして見えていて、ドロワー / メニューの「お知らせ」項目を
/// 省いてよいか。ref.watch でタブ可視の切替に追従する。
///
/// ⚠ **デッキ中は常に false** (#1346)。デッキにはタブ帯が無いので、タブに加えて
/// いてもデッキの画面からお知らせへ行く道にならない。
bool watchAnnouncementsShownAsTab(
  WidgetRef ref,
  Account? current, {
  required bool inDeck,
}) =>
    !inDeck &&
    current != null &&
    ref.watch(
      isTabVisibleProvider((
        storageKey: current.key.toStorageKey(),
        tab: const AnnouncementsTab(),
      )),
    );

/// ドロワー / メニュー共通のナビゲーション項目を 1 箇所で構築する (#712)。
/// feature-gate（adapter の各 Support）とモロヘイヤ有無をここで評価する。
/// [announcementsShownAsTab] はお知らせがタブとして可視のときに true で、
/// その場合ドロワー / メニューからは「お知らせ」項目を出さない（重複回避）。
/// [onActivate] はドロワー経由のとき `dismiss`（ドロワーを閉じる）を渡す。
///
/// [inDeck] は**デッキ画面のドロワー**から呼ぶとき (#1272)。次の項目を出さない:
///
/// - 「デッキ」: 自分自身。押すとデッキ画面が 2 枚積まれる。
/// - 「検索」「通知」「すべての通知」: デッキの AppBar に入口があり、そちらは
///   カラムとして開く（決定済み事項 7-3）。ここから開くと全画面になり、結果から
///   開いた先がデッキの外へ出る。
///
/// ⚠ メニューバーの「移動」はデッキ中でも [inDeck] を渡さない（項目を減らすのは
/// ドロワーだけ）。⚠ ただし [current] にはフォーカス中のカラムのアカウントを渡す
/// （決定済み事項 11・#1367）ので、出し分けは provider ではなく [current] から読む。
///
/// [columnContext] は、**選ぶとタイムラインになる項目**（リスト・チャンネル・
/// プロフィールタグ）を開くときに使う `context` (#1272・2026-10-12 pooza)。
/// デッキのドロワーは [DeckColumnScope] の下の `context` を渡し、選んだ先を
/// カラムとして開く。null なら [context]（タブ表示・全画面で開く）。
/// ⚠ ほかの項目には使わない（設定・サーバー情報などは全画面のまま。Play のように
/// カラムの種別があっても、タイムラインにならないものは対象外）。
List<HomeNavItem> buildHomeNavItems(
  BuildContext context,
  WidgetRef ref,
  Account? current,
  AccountManagerState accountState,
  int unreadAnnouncements,
  bool announcementsShownAsTab, {
  VoidCallback? onActivate,
  bool inDeck = false,
  BuildContext? columnContext,
}) {
  // ⚠ 出し分けは [current] から読む（現在のアカウントの provider を読まない）。
  // デッキのメニューバーは、フォーカス中のカラムのアカウントで組む (#1367)。
  // タブ表示とドロワーは現在のアカウントを渡すので、今までと同じ。
  final adapter = current?.adapter;
  final mulukhiya = current?.mulukhiya;
  final hasMulukhiya = mulukhiya != null;
  final timelineContext = columnContext ?? context;
  void act(VoidCallback action) {
    onActivate?.call();
    action();
  }

  return [
    if (!inDeck) ...[
      HomeNavItem(
        title: '検索',
        icon: Icons.search,
        shortcut: const MenuShortcut(LogicalKeyboardKey.keyF),
        onSelected: () => act(() => context.push('/search')),
      ),
      HomeNavItem(
        title: '通知',
        icon: Icons.notifications_outlined,
        onSelected: () => act(() => context.push('/notifications')),
      ),
      if (accountState.accounts.length > 1)
        HomeNavItem(
          title: 'すべての通知',
          icon: Icons.notifications_active_outlined,
          onSelected: () => act(() => context.push('/notifications/all')),
        ),
      // デッキ (#720 / #1092)。⚠ タブ UI とは別画面（`docs/deck-ui-plan.md`
      // 決定済み事項 8）。
      HomeNavItem(
        title: 'デッキ',
        icon: Icons.view_week_outlined,
        onSelected: () => act(() => context.push('/deck')),
      ),
    ],
    HomeNavItem(
      title: BookmarkLabels.from(
        adapter,
        postLabel: postLabelFrom(mulukhiya),
      ).list,
      icon: Icons.bookmark_outline,
      onSelected: () => act(() => context.push('/bookmarks')),
    ),
    // お気に入りの一覧 (#1071)。⚠ **ブックマークの隣に置く** — 同じ「あとで
    // 見る」系なのに片方だけ一覧がある非対称を解消するのが趣旨のため。
    // ⚠ **Misskey には出さない。**あちらの「お気に入り」はブックマーク相当で
    // 既に上の項目へ寄せてあり、並べると同じものが 2 つ出る。
    if (adapter is FavoriteSupport)
      HomeNavItem(
        // ⚠ **直書きしない (#1083-F)。**呼び名は provider が正本（#1373 で
        // 「お気に入り」→「いいね」に変わった）。直書きするとここだけ取り残され、
        // FavoriteSupport と ReactionSupport を両方持つアダプターが入ると、
        // カウントチップ（provider 由来「リアクション」）とここが同じ機能に
        // 別名を付ける。
        title: favouritesListLabelFrom(adapter),
        icon: Icons.star_outline,
        onSelected: () => act(() => context.push('/favorites')),
      ),
    // フォローリクエスト (#1040)。⚠ **鍵アカウントでないと出番が無い**ので
    // 通知の近くに置くに留め、一等地は使わない。⚠ ただし**常に出す** —
    // `locked` は自分の設定なので取得済みだが、鍵を外した直後に未処理の
    // 申請が残る経路があり、隠すと処理できなくなる。
    if (adapter is FollowRequestSupport)
      HomeNavItem(
        title: 'フォローリクエスト',
        icon: Icons.person_add_alt,
        onSelected: () => act(() => context.push('/follow-requests')),
      ),
    if (!announcementsShownAsTab)
      HomeNavItem(
        title: 'お知らせ',
        icon: Icons.campaign_outlined,
        badge: unreadAnnouncements,
        onSelected: () => act(() => context.push('/announcements')),
      ),
    // 年間まとめ（Wrapstodon）(#1467)。⚠ **版では分岐しない。**サーバーに
    // 状態を聞き、`ineligible`・口が無い（古い Mastodon・Akkoma）・期間外
    // （12/10〜31 の外）なら出さない（Web の `nav_item.tsx` と同じ条件）。
    if (current != null &&
        adapter is AnnualReportSupport &&
        annualReportVisible(
          ref
              .watch(annualReportStateProvider(annualReportKeyOf(current)))
              .valueOrNull,
        ))
      HomeNavItem(
        title: 'Wrapstodon ${annualReportYear()}',
        icon: Icons.auto_awesome,
        onSelected: () => act(() => openAnnualReport(context, current)),
      ),
    if (adapter is ListSupport)
      HomeNavItem(
        title: listLabelFrom(adapter),
        icon: Icons.list,
        onSelected: () => act(() => showListChooser(timelineContext, ref)),
      ),
    if (adapter is ChannelSupport)
      HomeNavItem(
        title: 'チャンネル',
        icon: Icons.forum,
        onSelected: () => act(() => showChannelList(timelineContext, ref)),
      ),
    if (adapter is ChatSupport && (adapter as ChatSupport).canReadChat)
      HomeNavItem(
        title: 'メッセージ',
        icon: Icons.chat_bubble_outline,
        onSelected: () => act(() => context.push('/chat')),
      ),
    if (adapter is DriveSupport)
      HomeNavItem(
        title: 'ドライブ',
        icon: Icons.cloud_outlined,
        onSelected: () => act(() => context.push('/drive')),
      ),
    if (adapter is ClipSupport)
      HomeNavItem(
        title: 'クリップ',
        icon: Icons.content_paste,
        onSelected: () => act(() => showClipList(context, ref)),
      ),
    if (adapter is AntennaSupport)
      HomeNavItem(
        title: 'アンテナ',
        icon: Icons.settings_input_antenna,
        onSelected: () => act(() => showAntennaList(context, ref)),
      ),
    if (adapter is FlashSupport)
      HomeNavItem(
        title: 'Play',
        icon: Icons.play_circle_outline,
        onSelected: () => act(() => context.push('/plays')),
      ),
    if (adapter is GallerySupport)
      HomeNavItem(
        title: 'ギャラリー',
        icon: Icons.photo_library_outlined,
        onSelected: () => act(() => context.push('/gallery')),
      ),
    if (adapter is PagesSupport)
      HomeNavItem(
        title: 'ページ',
        icon: Icons.article_outlined,
        onSelected: () => act(() => context.push('/pages')),
      ),
    if (hasMulukhiya) ...[
      HomeNavItem(
        title: 'プロフィールタグ',
        icon: Icons.tag,
        onSelected: () => act(() => showFavoriteTags(timelineContext, ref)),
      ),
      HomeNavItem(
        title: kServerLinksLabel,
        icon: Icons.link,
        onSelected: () => act(() => showServerLinks(context, ref)),
      ),
      HomeNavItem(
        title: 'メディアカタログ',
        icon: Icons.photo_library_outlined,
        onSelected: () => act(() => context.push('/media-catalog')),
      ),
    ],
    if (adapter is ScheduleSupport)
      HomeNavItem(
        title: '予約投稿',
        icon: Icons.schedule,
        onSelected: () => act(() => context.push('/scheduled')),
      ),
    if (adapter is DraftSupport)
      HomeNavItem(
        title: '下書き',
        icon: Icons.edit_note,
        onSelected: () => act(() => context.push('/drafts')),
      ),
    // 投稿テンプレート管理 (#767)。テンプレ機能提供サーバーのみ。
    if (mulukhiya?.composeTemplatesEnabled == true)
      HomeNavItem(
        title: '投稿テンプレート',
        icon: Icons.description_outlined,
        onSelected: () => act(
          () => context.push(
            '/templates/manage',
            extra: extraWithProviderScope(context),
          ),
        ),
      ),
    HomeNavItem(
      title: 'サーバー情報',
      icon: Icons.dns_outlined,
      onSelected: () => act(() => context.push('/server-info')),
    ),
    HomeNavItem(
      title: '設定',
      icon: Icons.settings,
      onSelected: () => act(() => context.push('/settings')),
    ),
  ];
}

/// 接続済みのアカウントを、確認ダイアログ付きでこの端末から削除する (#1297)。
/// ドロワー（各アカウントの行・今のアカウント）とデスクトップのメニュー (#712)
/// から呼ぶ。
///
/// ⚠⚠ **文言は「削除」に揃える**（2026-10-20 pooza 判断）。以前は「ログアウト」で、
/// サーバー側のセッションを切るだけと読めた。未接続のアカウントの
/// 「アカウントを削除」（`confirmRemoveOfflineAccount`）と同じ言い方にする。
/// ⚠ 今のアカウント以外も外せる（切り替えなくてよい）。今のアカウントを外したら
/// 次のアカウントへ移る（[AccountManagerNotifier.logout]）。
Future<void> confirmRemoveAccount(
  BuildContext context,
  WidgetRef ref,
  Account account,
) async {
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: const Text('アカウントを削除'),
      content: Text(
        '${account.key.handle} をこの端末から削除します。'
        'サーバー上のアカウントと投稿は消えません。'
        'もう一度使うときは、ログインし直してください。',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('キャンセル'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(true),
          child: const Text('削除'),
        ),
      ],
    ),
  );

  if (confirmed == true) {
    await ref.read(accountManagerProvider.notifier).logout(account);
  }
}

/// デスクトップメニューの単一モデル (#841)。macOS の native メニュー
/// ([renderMacMenuBar]) と Windows/Linux の in-window メニュー
/// ([renderInWindowMenuBar]) の両方をこの 1 箇所の定義から生成し、項目の二重
/// 管理を解消する。ドロワーと同じ [buildHomeNavItems] を「移動」の単一ソースにする。
/// 「設定」は先頭 capsicum メニューにあるため「移動」からは除外する（従来
/// in-window だけで行っていた除外をモデルへ一本化し、macOS の二重表示も解消）。
/// 編集項目は OS 提供型が無いので、現在フォーカス中の EditableText へ text-editing
/// intent を dispatch して再現する。
List<MenuSubmenuEntry> buildDesktopMenuModel(
  BuildContext context,
  WidgetRef ref,
  Account? current,
  AccountManagerState accountState,
  int unreadAnnouncements,
) {
  final otherAccounts = accountState.accounts
      .where((a) => a.key != current?.key)
      .toList();

  // 表示メニューのタブ切替・実況トグル (#841)。タブ列・現在タブ・ラベルは
  // タブバー (_buildTimelineTabs) と同じ provider / tabLabel を単一ソースに使う。
  final adapter = ref.watch(currentAdapterProvider);
  final isMastodon =
      adapter != null &&
      !adapter.capabilities.supportedTimelines.contains(TimelineType.social);
  final storageKey = current?.key.toStorageKey();
  final visibleTabs = storageKey != null
      ? ref.watch(visibleTabsProvider(storageKey))
      : const <TabType>[];
  final currentTab = ref.watch(selectedTabProvider);
  final hideLivecure = ref.watch(hideLivecureProvider);
  // 通知の絞り込みが効いているか (#1042)。メニューに ✓ を出すためだけに読む。
  final notificationFiltered = ref
      .watch(notificationExcludedTypesProvider)
      .isNotEmpty;

  // ⚠⚠ **デッキ中はタブ UI 前提の 3 か所を差し替える** (#1170・`docs/deck-ui-plan.md`
  // 決定済み事項 11)。メニューバーは ShellRoute に常駐していて**デッキでも同じものが
  // 出る**ので、そのままだと「表示 > タブ」や「他アカウントへ切り替え」が
  // **選んだ瞬間にデッキを抜ける**。
  //
  // ⚠ **丸ごと隠す案は採らない**（macOS の「終了」や編集メニューまで消える）。
  final inDeck = ref.watch(mountedDeckCountProvider) > 0;
  final deckActions = ref.watch(deckMenuActionsProvider);
  final deckColumns = inDeck
      ? ref.watch(deckColumnsProvider)
      : const <DeckColumn>[];
  // 表示メニューのタブとデッキのカラムのラベル用。⚠ 引く条件は芯に寄せる
  // （帯・見出しと揃える・#1428）。
  final allLists = watchListsForLabels(
    ref,
    hasListTab:
        visibleTabs.any((t) => t is ListTab) ||
        deckColumns.any((c) => c.tab is ListTab),
  );
  final focusedColumnId = ref.watch(deckFocusProvider).columnId;
  // ロックしていないカラムをまとめて閉じられるか (#1307)。
  final canCloseUnlocked = inDeck && canCloseUnlockedDeckColumns(ref);
  // フォーカス中のカラムの再読み込み。⚠ 登録していないカラム（通知・検索など自前の
  // 取り直しを持つもの）では null → 項目を無効にする (#1157)。
  final focusedRefresh = focusedColumnId == null
      ? null
      : ref.watch(deckColumnRefreshProvider)[focusedColumnId];

  // ⚠⚠ **デッキ中は「アカウント」と「移動」を、フォーカス中のカラムのアカウントで
  // 組む** (#1367・決定済み事項 11)。メニューバーはルートのスコープにいるので、
  // そのままだと別アカウントのカラムを見ながら選んでも現在のアカウントで開く。
  // 選んだときに、ドロワー（#1286）と同じくそのアカウントへ切り替えてから開く。
  // ⚠ macOS のネイティブのメニューは「開いた瞬間」を拾えないので、切り替えは
  // **選んだとき**。⚠ 判断は [deckFocusedOtherAccount] でドロワーと共有する
  // （アカウントをまたぐカラムにフォーカスしているときは切り替えない）。
  final focusedOther = inDeck
      ? deckFocusedOtherAccount(
          columns: deckColumns,
          focusedColumnId: focusedColumnId,
          current: current?.key,
          accounts: accountState.accounts,
        )
      : null;
  final menuAccount = focusedOther ?? current;
  VoidCallback inMenuAccount(VoidCallback action) => focusedOther == null
      ? action
      : () => switchAccountThen(
          ref,
          focusedOther,
          action,
          mounted: () => context.mounted,
        );
  final navItems = buildHomeNavItems(
    context,
    ref,
    menuAccount,
    accountState,
    // ⚠ 未読の数は現在のアカウントのもの。別のアカウントで組んだときは出さない
    // （違うアカウントの数を出さない）。
    focusedOther == null ? unreadAnnouncements : 0,
    watchAnnouncementsShownAsTab(ref, menuAccount, inDeck: inDeck),
  );

  // ⚠ ほかの「移動」の項目と同じく、デッキ中はフォーカス中のカラムのアカウント。
  // ブラウザで開くだけなので、アカウントは切り替えない。
  final linksHost = menuAccount?.mulukhiya == null
      ? null
      : menuAccount?.key.host;
  final serverLinks = linksHost == null
      ? const <MenuEntry>[]
      : serverLinkMenuEntries(
          linksHost,
          ref.watch(serverLinksProvider(linksHost)).valueOrNull ?? const [],
          open: (uri) => unawaited(launchUrlOrToast(context, uri)),
        );

  // 編集アクションは現在フォーカス中のフィールドへ intent を送る。フォーカスが
  // テキスト以外なら no-op（intent を処理する Action が無い）。
  void editAction(Intent intent) {
    final focusCtx = FocusManager.instance.primaryFocus?.context;
    if (focusCtx != null) Actions.maybeInvoke(focusCtx, intent);
  }

  return [
    MenuSubmenuEntry(
      // 先頭メニューは macOS ではアプリ名（capsicum）で表示される。in-window は
      // ブランドの唐辛子アイコンを見出しに付ける。
      label: TopMenuLabel.app,
      leadingIcon: Image.asset(
        'assets/images/capsicum_icon.webp',
        width: 18,
        height: 18,
      ),
      children: [
        MenuActionEntry(
          label: 'capsicum について',
          icon: Icons.info_outline,
          onSelected: () => showAboutCapsicum(context),
        ),
        MenuActionEntry(
          label: '設定',
          icon: Icons.settings,
          shortcut: const MenuShortcut(LogicalKeyboardKey.comma),
          globalShortcut: true,
          onSelected: () => context.push('/settings'),
        ),
        // 投げ銭（サポート）への導線 (#853)。IAP 提供プラットフォームに加え、
        // Web 支援を案内する Linux でも出す (#893)。デスクトップでの露出を上げる狙い。
        if (ref.watch(supporterEntryVisibleProvider))
          MenuActionEntry(
            label: 'capsicum をサポート…',
            icon: Icons.volunteer_activism_outlined,
            onSelected: () => context.push('/settings/supporter'),
          ),
        // ドロワーと同じ入口 (#1478)。
        MenuActionEntry(
          label: AppConstants.feedbackLabel,
          icon: Icons.feedback_outlined,
          onSelected: () => launchUrlOrToast(
            context,
            AppConstants.contactUrl,
            mode: LaunchMode.externalApplication,
          ),
        ),
        const MenuGroupSeparator(),
        const MenuProvidedEntry(
          macType: PlatformProvidedMenuItemType.servicesSubmenu,
        ),
        const MenuGroupSeparator(),
        const MenuProvidedEntry(macType: PlatformProvidedMenuItemType.hide),
        const MenuProvidedEntry(
          macType: PlatformProvidedMenuItemType.hideOtherApplications,
        ),
        const MenuProvidedEntry(
          macType: PlatformProvidedMenuItemType.showAllApplications,
        ),
        const MenuGroupSeparator(),
        // 常駐ごと終了する。⚠ 以前は macOS の OS 提供項目だけで、Windows / Linux
        // では黙って省かれていた（in-window は代わりの文言と動作が要る）。常駐中は
        // ウィンドウを閉じてもトレイに残るので、メニューから終われないとトレイの
        // 「終了」しか手段が無かった。処理はトレイと同じ [ResidentModeService.quit]。
        MenuProvidedEntry(
          macType: PlatformProvidedMenuItemType.quit,
          inWindowLabel: '終了',
          inWindowIcon: Icons.power_settings_new,
          inWindowAction: ResidentModeService.instance.quit,
        ),
      ],
    ),
    // ファイル (#857)。今は設定のバックアップだけだが、macOS / Windows の
    // 慣習ではファイル入出力はここに置く。
    MenuSubmenuEntry(
      label: TopMenuLabel.file,
      children: [
        MenuActionEntry(
          label: '設定のバックアップ…',
          icon: Icons.settings_backup_restore,
          onSelected: () => context.push('/settings/backup'),
        ),
      ],
    ),
    MenuSubmenuEntry(
      label: TopMenuLabel.edit,
      children: [
        MenuActionEntry(
          label: '取り消す',
          icon: Icons.undo,
          shortcut: const MenuShortcut(LogicalKeyboardKey.keyZ),
          onSelected: () =>
              editAction(const UndoTextIntent(SelectionChangedCause.keyboard)),
        ),
        MenuActionEntry(
          label: 'やり直す',
          icon: Icons.redo,
          shortcut: const MenuShortcut(LogicalKeyboardKey.keyZ, shift: true),
          onSelected: () =>
              editAction(const RedoTextIntent(SelectionChangedCause.keyboard)),
        ),
        MenuActionEntry(
          label: 'カット',
          icon: Icons.content_cut,
          shortcut: const MenuShortcut(LogicalKeyboardKey.keyX),
          onSelected: () => editAction(
            const CopySelectionTextIntent.cut(SelectionChangedCause.keyboard),
          ),
        ),
        MenuActionEntry(
          label: 'コピー',
          icon: Icons.content_copy,
          shortcut: const MenuShortcut(LogicalKeyboardKey.keyC),
          onSelected: () => editAction(CopySelectionTextIntent.copy),
        ),
        MenuActionEntry(
          label: 'ペースト',
          icon: Icons.content_paste,
          shortcut: const MenuShortcut(LogicalKeyboardKey.keyV),
          onSelected: () =>
              editAction(const PasteTextIntent(SelectionChangedCause.keyboard)),
        ),
        MenuActionEntry(
          label: 'すべて選択',
          icon: Icons.select_all,
          shortcut: const MenuShortcut(LogicalKeyboardKey.keyA),
          onSelected: () => editAction(
            const SelectAllTextIntent(SelectionChangedCause.keyboard),
          ),
        ),
      ],
    ),
    MenuSubmenuEntry(
      label: '移動',
      children: [
        // 新規投稿は頻用アクションなので先頭に置き、⌘N/Ctrl+N を割り当てる。
        // ⚠⚠ **デッキ中はフォーカス中のカラムのアカウントで開く** (#1170・
        // 決定済み事項 10 / 11)。ここは ShellRoute の**ルートのスコープ**なので、
        // 素の `extraWithProviderScope(context)` だと**別アカウントのカラムを見ながら
        // ⌘N を打つと現在のアカウントから投稿される**（#1149 と同じ穴）。
        // カラムのコンテナに手が届くのはデッキ画面だけなので、そちらが登録した
        // ものを呼ぶ。
        MenuActionEntry(
          label: '新規投稿',
          icon: Icons.edit_outlined,
          shortcut: const MenuShortcut(LogicalKeyboardKey.keyN),
          globalShortcut: true,
          onSelected: inDeck && deckActions != null
              ? deckActions.openCompose
              : () => context.push(
                  '/compose',
                  extra: extraWithProviderScope(context),
                ),
        ),
        // 投稿フォームの外から 1 回でナウプレの投稿を始める (#1300・2026-10-20
        // pooza 判断)。取得源がこの端末で使えるときだけ出す（投稿フォームの
        // 音符と同じ条件）。⚠ デッキ中は新規投稿と同じく、フォーカス中のカラムの
        // アカウントで開く。
        if (ref.watch(nowPlayingResolverProvider).hasAvailableSource)
          MenuActionEntry(
            label: 'ナウプレで新規投稿',
            icon: Icons.music_note,
            shortcut: const MenuShortcut(LogicalKeyboardKey.keyN, shift: true),
            globalShortcut: true,
            onSelected: inDeck && deckActions != null
                ? deckActions.openNowPlayingCompose
                : () => context.push(
                    '/compose',
                    extra: extraWithProviderScope(context, const {
                      'insertNowPlaying': true,
                    }),
                  ),
          ),
        const MenuGroupSeparator(),
        for (final item in navItems.where((i) => i.title != '設定'))
          // リンクは、押してシートを開く代わりに中身を直接並べる (#1466)。
          // ⚠ 取れていない間と空のときは、これまでどおりシートを開く項目。
          if (item.title == kServerLinksLabel && serverLinks.isNotEmpty)
            MenuSubmenuEntry(label: kServerLinksLabel, children: serverLinks)
          else
            MenuActionEntry(
              label: item.title,
              icon: item.icon,
              badge: item.badge,
              shortcut: item.shortcut,
              // shortcut を持つナビ項目（検索 ⌘F 等）は in-window でも発火させる。
              globalShortcut: item.shortcut != null,
              onSelected: inMenuAccount(item.onSelected),
            ),
      ],
    ),
    if (accountState.accounts.isNotEmpty)
      MenuSubmenuEntry(
        label: 'アカウント',
        children: [
          // デッキ中はフォーカス中のカラムのアカウント (#1367)。
          if (menuAccount != null)
            MenuActionEntry(
              label: 'プロフィール',
              icon: Icons.person_outline,
              onSelected: inMenuAccount(
                () => openProfile(context, menuAccount.user),
              ),
            ),
          // ⚠⚠ **デッキ中はアカウントの切り替えを隠す** (#1170・決定済み事項 11)。
          // 切り替えると `go('/home')` で**デッキを抜ける**うえ、デッキは各カラムが
          // それぞれのアカウントで動くので「現在のアカウント」を替える意味も薄い
          // （替えるとコンテナの割り当てが組み替わる・決定済み事項 8）。
          // ⚠ プロフィール・追加・削除（この端末から外す・#1297）は残す。
          if (!inDeck && current != null && otherAccounts.isNotEmpty)
            const MenuGroupSeparator(),
          if (!inDeck)
            for (final a in otherAccounts)
              MenuActionEntry(
                label: a.key.handle,
                icon: Icons.switch_account,
                onSelected: () {
                  ref.read(accountManagerProvider.notifier).switchAccount(a);
                  // 常駐メニュー (#834) は /compose 等の状態を持つ画面上でも切替
                  // できる。旧アカウントの本文・reply/renote/draft ID が残ったまま
                  // 新アカウントの adapter で投稿/下書き削除される事故を防ぐため、
                  // 切替時はアカウントスコープの clean な /home へ戻す（#880 Codex P1）。
                  context.go('/home');
                },
              ),
          const MenuGroupSeparator(),
          MenuActionEntry(
            label: 'アカウントを追加',
            icon: Icons.person_add_alt,
            onSelected: () => context.push('/server'),
          ),
          // ⚠ 対象のアカウントを項目の名前に出す（取り違えて消さないため・#1367）。
          // デッキ中はフォーカス中のカラムのアカウントが対象。⚠ 外すのに切り替えは
          // 要らない（今のアカウント以外も外せる・[confirmRemoveAccount]）。
          if (menuAccount != null)
            MenuActionEntry(
              label:
                  '${menuAccount.key.handle} '
                  'をこの端末から削除…',
              icon: Icons.delete_outline,
              onSelected: () => confirmRemoveAccount(context, ref, menuAccount),
            ),
        ],
      ),
    MenuSubmenuEntry(
      label: TopMenuLabel.view,
      children: [
        MenuActionEntry(
          label: 'タイムラインを更新',
          icon: Icons.refresh,
          shortcut: const MenuShortcut(LogicalKeyboardKey.keyR),
          globalShortcut: true,
          // ⚠ デッキ中は**フォーカス中のカラム**を更新する (#1157 / #1170・
          // 決定済み事項 11)。⚠⚠ **「すべてのカラムを更新」は置かない** —
          // ストリーミングで流れてくるので全部を取り直す状況が無く、カラム数ぶん
          // REST が一斉に走るのも避けたい（2026-09-26 pooza）。
          // ⚠ 更新の口を持たないカラム（通知・検索）では null → 項目が無効になる。
          onSelected: inDeck && focusedRefresh == null
              ? null
              : () async {
                  final cb =
                      focusedRefresh ??
                      (inDeck
                          ? null
                          : ref.read(desktopTimelineRefreshProvider));
                  if (cb != null) await cb();
                },
        ),
        const MenuGroupSeparator(),
        // ⚠ デッキ中は「タブ」を出さない (#1170)。選ぶと `go('/home')` で
        // **デッキを抜けてしまう**。代わりに下の「カラム」を出す。
        if (!inDeck && visibleTabs.isNotEmpty)
          MenuSubmenuEntry(
            label: 'タブ',
            children: [
              for (final tab in visibleTabs)
                MenuActionEntry(
                  label: tabLabel(ref, tab, isMastodon, adapter, allLists),
                  checked: tab is! MessagesTab && tab == currentTab,
                  onSelected: () {
                    // MessagesTab はフィードを持たず /chat に push する
                    // 遷移トリガー (#439)。selectedTab は切り替えない。
                    if (tab is MessagesTab) {
                      context.push('/chat');
                      return;
                    }
                    ref.read(selectedTabProvider.notifier).state = tab;
                    saveLastTab(ref);
                    // 設定・投稿など push した画面からタブを選んだ場合も、
                    // 切り替えたタブのタイムラインを見せるためホームへ戻す
                    // (#841)。既にホームなら実質 no-op。
                    context.go('/home');
                  },
                ),
            ],
          ),
        // 表示 > カラム (#1170・決定済み事項 11)。列のカラムを見出しと同じ
        // 「タブ名 · 表示名」で並べ、選ぶとそこまで送ってフォーカスを移す。
        // ⚠ フォーカス中のカラムに ✓ を付ける（選択中タブの ✓ と同じ役回り）。
        if (inDeck && deckActions != null)
          MenuSubmenuEntry(
            label: 'カラム',
            children: [
              // 隣のカラムへフォーカスを移す (#1258)。⌘N と Ctrl+R は「フォーカス中の
              // カラム」に効くのに、**その宛先を変える操作だけがキーボードに
              // 無かった**。
              //
              // ⚠ **キーは主修飾 + `[` / `]`。**矢印は一覧のキーボード操作と
              // テキストの選択が使っており、Ctrl+Alt+矢印は GNOME がワーク
              // スペースの切り替えに取る（アプリまで届かない）。
              // ⚠ **端では止める**（回り込まない）—— カラムは左右に並んでいるので、
              // 右端で「次」を押して左端へ飛ぶと、どこへ行ったかを見失う。
              MenuActionEntry(
                label: '前のカラム',
                icon: Icons.chevron_left,
                shortcut: const MenuShortcut(LogicalKeyboardKey.bracketLeft),
                globalShortcut: true,
                onSelected: switch (adjacentDeckColumnId(
                  [for (final c in deckColumns) c.id],
                  focusedColumnId,
                  forward: false,
                )) {
                  final id? => () => deckActions.revealAndFocus(id),
                  null => null,
                },
              ),
              MenuActionEntry(
                label: '次のカラム',
                icon: Icons.chevron_right,
                shortcut: const MenuShortcut(LogicalKeyboardKey.bracketRight),
                globalShortcut: true,
                onSelected: switch (adjacentDeckColumnId(
                  [for (final c in deckColumns) c.id],
                  focusedColumnId,
                  forward: true,
                )) {
                  final id? => () => deckActions.revealAndFocus(id),
                  null => null,
                },
              ),
              const MenuGroupSeparator(),
              for (final (index, column) in deckColumns.indexed)
                MenuActionEntry(
                  label: deckColumnMenuLabel(
                    ref,
                    column,
                    accountState,
                    allLists,
                  ),
                  checked: column.id == focusedColumnId,
                  // 左から 9 本目までは、主修飾 + 数字で直接移れる (#1258)。
                  shortcut: deckColumnDigitShortcut(index),
                  globalShortcut: index < _deckColumnDigitKeys.length,
                  onSelected: () => deckActions.revealAndFocus(column.id),
                ),
              if (deckColumns.isNotEmpty) const MenuGroupSeparator(),
              MenuActionEntry(
                label: 'カラムを編集…',
                icon: Icons.view_column_outlined,
                onSelected: deckActions.openColumnsSheet,
              ),
              // ロックしていないカラムをまとめて閉じる (#1307・2026-10-27 pooza
              // 判断)。⚠ 押せないとき（ロック中が無い・ロックしていないカラムが
              // 無い）も隠さず、無効にして出す。確認は挟まない。
              MenuActionEntry(
                label: kCloseUnlockedDeckColumnsLabel,
                icon: Icons.close_fullscreen,
                shortcut: const MenuShortcut(
                  LogicalKeyboardKey.keyW,
                  shift: true,
                ),
                globalShortcut: true,
                onSelected: canCloseUnlocked
                    ? () => unawaited(closeUnlockedDeckColumns(ref))
                    : null,
              ),
            ],
          ),
        // タブ UI ↔ デッキの切り替え (#1170・AppBar のアイコン #1153 と対)。
        // ⚠ デッキへは push・タブ UI へは go（決定済み事項 8。`push('/home')` に
        // すると HomeScreen が 2 枚積まれて壊れる）。
        MenuActionEntry(
          label: inDeck ? 'タブ表示に切り替え' : 'デッキ表示に切り替え',
          icon: inDeck ? Icons.tab_outlined : Icons.view_week_outlined,
          onSelected: () =>
              inDeck ? context.go('/home') : context.push('/deck'),
        ),
        // 実況（#実況 タグ投稿）の表示トグル。表示中に ✓。
        MenuActionEntry(
          label: '実況を表示',
          checked: !hideLivecure,
          onSelected: () => ref.read(hideLivecureProvider.notifier).toggle(),
        ),
        // 通知の種別の絞り込み (#1042)。⚠ **タブ表示でもデッキでも出す。**
        // AppBar / カラム見出しのボタンは通知を見ているときだけ出るので、
        // デスクトップでは通知を開いていなくても届く入口をここに置く。
        // ⚠ 絞り込み中は ✓ を付ける（見えないまま効いている設定を作らない）。
        MenuActionEntry(
          label: '通知の絞り込み…',
          icon: Icons.filter_list,
          checked: notificationFiltered,
          onSelected: () => showNotificationFilterDialog(context),
        ),
        const MenuGroupSeparator(),
        MenuProvidedEntry(
          macType: PlatformProvidedMenuItemType.toggleFullScreen,
          inWindowLabel: '全画面表示を切り替え',
          inWindowIcon: Icons.fullscreen,
          inWindowAction: () async {
            final full = await windowManager.isFullScreen();
            await windowManager.setFullScreen(!full);
          },
        ),
      ],
    ),
    MenuSubmenuEntry(
      label: TopMenuLabel.window,
      children: [
        MenuProvidedEntry(
          macType: PlatformProvidedMenuItemType.minimizeWindow,
          inWindowLabel: '最小化',
          inWindowIcon: Icons.minimize,
          inWindowAction: () => windowManager.minimize(),
        ),
        MenuProvidedEntry(
          macType: PlatformProvidedMenuItemType.zoomWindow,
          inWindowLabel: '最大化',
          inWindowIcon: Icons.crop_square,
          inWindowAction: () async {
            if (await windowManager.isMaximized()) {
              await windowManager.unmaximize();
            } else {
              await windowManager.maximize();
            }
          },
        ),
      ],
    ),
  ];
}

Future<void> showFavoriteTags(BuildContext context, WidgetRef ref) async {
  final mulukhiya = ref.read(currentMulukhiyaProvider);
  if (mulukhiya == null) return;
  // ⚠ 一覧を引いたアカウントを開く先にも渡す（[showListChooser] と同じ理由）。
  final listedFor = ref.read(currentAccountProvider)?.key;

  try {
    final tags = await mulukhiya.getFavoriteTags();
    if (tags.isEmpty) {
      if (context.mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('プロフィールタグはありません')));
      }
      return;
    }
    if (!context.mounted) return;

    await showModalBottomSheet<void>(
      context: context,
      builder: (context) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            Padding(
              padding: const EdgeInsets.all(16),
              child: Text(
                'プロフィールタグ',
                style: Theme.of(context).textTheme.titleMedium,
              ),
            ),
            for (final tag in tags)
              ListTile(
                leading: const Icon(Icons.tag, size: 20),
                title: Text('#${tag.name}'),
                trailing: Text(
                  '${tag.count}人',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
                dense: true,
                onTap: () {
                  Navigator.pop(context);
                  openHashtag(context, tag.name, account: listedFor);
                },
              ),
          ],
        ),
      ),
    );
  } catch (_) {
    if (context.mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('プロフィールタグの取得に失敗しました')));
    }
  }
}

/// サーバーのリンク集（`links.json`）の呼び名。
const kServerLinksLabel = 'リンク';

/// リンク集の 1 件の行き先。`/` 始まりはサーバーの URL に補う。読めなければ null。
Uri? serverLinkUri(String host, String href) =>
    Uri.tryParse(href.startsWith('/') ? 'https://$host$href' : href);

/// リンク集をメニューの項目にする (#1466)。
///
/// グループの名前は、押せない項目として見出しに置く。⚠ 区切り線だけに頼らない
/// （Windows / Linux のメニューは区切り線を描かない）。
List<MenuEntry> serverLinkMenuEntries(
  String host,
  List<ServerLinkGroup> groups, {
  required void Function(Uri uri) open,
}) => [
  for (final (index, group) in groups.indexed) ...[
    if (index > 0 && (group.title != null || groups[index - 1].title != null))
      const MenuGroupSeparator(),
    if (group.title case final title?) MenuActionEntry(label: title),
    for (final link in group.links)
      if (serverLinkUri(host, link.href) case final uri?)
        MenuActionEntry(
          label: link.body,
          icon: Icons.open_in_new,
          onSelected: () => open(uri),
        ),
  ],
];

Future<void> showServerLinks(BuildContext context, WidgetRef ref) async {
  final mulukhiya = ref.read(currentMulukhiyaProvider);
  final account = ref.read(currentAccountProvider);
  if (mulukhiya == null || account == null) return;

  final host = account.key.host;
  final groups = await mulukhiya.getLinks(host);
  if (!context.mounted) return;
  if (groups.isEmpty) {
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('リンクを取得できませんでした')));
    return;
  }

  await showModalBottomSheet<void>(
    context: context,
    builder: (context) => SafeArea(
      child: ListView(
        shrinkWrap: true,
        children: [
          Padding(
            padding: const EdgeInsets.all(16),
            child: Text('リンク', style: Theme.of(context).textTheme.titleMedium),
          ),
          for (final group in groups) ...[
            if (group.title != null)
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 4,
                ),
                child: Text(
                  group.title!,
                  style: Theme.of(context).textTheme.labelLarge?.copyWith(
                    color: Theme.of(context).colorScheme.primary,
                  ),
                ),
              ),
            for (final link in group.links)
              ListTile(
                leading: const Icon(Icons.open_in_new, size: 20),
                title: Text(link.body),
                dense: true,
                onTap: () {
                  final url = serverLinkUri(host, link.href);
                  // ⚠ 閉じる前に呼ぶ（失敗の知らせに context を使う）。
                  if (url != null) unawaited(launchUrlOrToast(context, url));
                  Navigator.pop(context);
                },
              ),
          ],
        ],
      ),
    ),
  );
}

Future<void> showClipList(BuildContext context, WidgetRef ref) async {
  final adapter = ref.read(currentAdapterProvider);
  if (adapter is! ClipSupport) return;

  final List<NoteClip> clips;
  try {
    clips = await (adapter as ClipSupport).getClips();
  } catch (_) {
    if (context.mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('クリップの取得に失敗しました')));
    }
    return;
  }
  // ⚠ 管理できるなら 0 件でも開く。ここが新しいクリップへの唯一の入口
  // （#1050・アンテナの #1052 と同じ型）。
  final canManage = adapter is ClipManagementSupport;
  // お気に入りのクリップの入口 (#1377)。⚠ 自分のクリップが 0 件でも開く
  // （お気に入りだけ使う人がいる）。
  final canFavorite = adapter is ClipFavoriteSupport;
  if (clips.isEmpty && !canManage && !canFavorite) {
    if (context.mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('クリップはありません')));
    }
    return;
  }
  if (!context.mounted) return;

  await showModalBottomSheet<void>(
    context: context,
    builder: (context) => SafeArea(
      child: ListView(
        shrinkWrap: true,
        children: [
          Padding(
            padding: const EdgeInsets.all(16),
            child: Text('クリップ', style: Theme.of(context).textTheme.titleMedium),
          ),
          for (final clip in clips)
            ListTile(
              leading: const Icon(Icons.content_paste, size: 20),
              title: Text(clip.name),
              subtitle: clip.description != null && clip.description!.isNotEmpty
                  ? Text(
                      clip.description!,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    )
                  : null,
              dense: true,
              onTap: () {
                Navigator.pop(context);
                context.push('/clip/${clip.id}', extra: {'clip': clip});
              },
            ),
          if (clips.isEmpty)
            const ListTile(dense: true, title: Text('クリップはありません')),
          if (canFavorite)
            ListTile(
              key: const ValueKey('clip-chooser-favorites'),
              leading: const Icon(Icons.star_outline, size: 20),
              title: const Text('お気に入りのクリップ'),
              dense: true,
              onTap: () {
                Navigator.pop(context);
                context.push('/clips/favorites');
              },
            ),
          if (canManage)
            ListTile(
              leading: const Icon(Icons.settings, size: 20),
              title: const Text('クリップを管理する'),
              dense: true,
              onTap: () {
                Navigator.pop(context);
                context.push('/clips/manage');
              },
            ),
        ],
      ),
    ),
  );
}

Future<void> showAntennaList(BuildContext context, WidgetRef ref) async {
  final adapter = ref.read(currentAdapterProvider);
  if (adapter is! AntennaSupport) return;

  final List<Antenna> antennas;
  try {
    antennas = await (adapter as AntennaSupport).getAntennas();
  } catch (_) {
    if (context.mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('アンテナの取得に失敗しました')));
    }
    return;
  }
  // ⚠ 管理できるなら 0 件でも開く。ここが新しいアンテナへの唯一の入口
  // (#1052・「閲覧のみの族の型」)。
  final canManage = adapter is AntennaManagementSupport;
  if (antennas.isEmpty && !canManage) {
    if (context.mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('アンテナはありません')));
    }
    return;
  }
  if (!context.mounted) return;

  await showModalBottomSheet<void>(
    context: context,
    builder: (context) => SafeArea(
      child: ListView(
        shrinkWrap: true,
        children: [
          Padding(
            padding: const EdgeInsets.all(16),
            child: Text('アンテナ', style: Theme.of(context).textTheme.titleMedium),
          ),
          for (final antenna in antennas)
            ListTile(
              leading: const Icon(Icons.settings_input_antenna, size: 20),
              title: Text(antenna.name),
              dense: true,
              onTap: () {
                Navigator.pop(context);
                context.push('/antenna/${antenna.id}', extra: antenna.name);
              },
            ),
          if (antennas.isEmpty)
            const ListTile(dense: true, title: Text('アンテナはありません')),
          if (canManage)
            ListTile(
              leading: const Icon(Icons.settings, size: 20),
              title: const Text('アンテナを管理する'),
              dense: true,
              onTap: () {
                Navigator.pop(context);
                context.push('/antennas/manage');
              },
            ),
        ],
      ),
    ),
  );
}

/// リストのクイックチューザ（#805）。保存済みリストを 1 つ選んで、その
/// タイムライン画面（`/list/:id`）へ飛ぶ。作成/編集/メンバー管理は末尾の
/// 「リストを管理」から `/lists/manage` へ温存する。
Future<void> showListChooser(BuildContext context, WidgetRef ref) async {
  final adapter = ref.read(currentAdapterProvider);
  if (adapter is! ListSupport) return;
  // ⚠ 一覧を引いたアカウントを、開く先にも明示して渡す (#1286 / #1283)。
  // 渡さないと、カラムで開くときに「その時点のフォーカス中のカラム」の
  // アカウントになり、一覧を引いたアカウントとずれうる（リストの id は
  // サーバーローカル）。
  final listedFor = ref.read(currentAccountProvider)?.key;
  // 「カスタムフィード」/「リスト」(#1373)。
  final label = listLabelFrom(adapter);

  final List<PostList> lists;
  try {
    lists = await (adapter as ListSupport).getLists();
  } catch (_) {
    if (context.mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('$labelの取得に失敗しました')));
    }
    return;
  }
  if (!context.mounted) return;

  await showModalBottomSheet<void>(
    context: context,
    builder: (context) => SafeArea(
      child: ListView(
        shrinkWrap: true,
        children: [
          Padding(
            padding: const EdgeInsets.all(16),
            child: Text(label, style: Theme.of(context).textTheme.titleMedium),
          ),
          if (lists.isEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Text('$labelはありません'),
            )
          else
            for (final list in lists)
              ListTile(
                leading: const Icon(Icons.list, size: 20),
                title: Text(list.title),
                dense: true,
                onTap: () {
                  Navigator.pop(context);
                  // ⚠ デッキのドロワーから開いたときはカラムになる (#1272)。
                  openList(context, list.id, list.title, account: listedFor);
                },
              ),
          const Divider(height: 1),
          ListTile(
            leading: const Icon(Icons.settings, size: 20),
            title: Text('$labelを管理'),
            dense: true,
            onTap: () {
              Navigator.pop(context);
              context.push('/lists/manage');
            },
          ),
        ],
      ),
    ),
  );
}

Future<void> showChannelList(BuildContext context, WidgetRef ref) async {
  // ⚠ 一覧を引いたアカウントを開く先にも渡す（[showListChooser] と同じ理由）。
  final listedFor = ref.read(currentAccountProvider)?.key;
  final channel = await pickFollowedChannel(
    context,
    ref,
    // ⚠ フォローが 0 件でも開く。ここが新しいチャンネルへの唯一の入口 (#1051)。
    onManage: ref.read(currentAdapterProvider) is ChannelManagementSupport
        ? () => context.push('/channels/manage')
        : null,
  );
  if (channel == null || !context.mounted) return;
  openChannel(context, channel.id, channel.name, account: listedFor);
}

/// フォロー中のチャンネルを 1 つ選ばせる (#805 のクイックチューザ様式)。
///
/// ドロワーからのチャンネル移動 ([showChannelList]) と、投稿をチャンネルへ
/// リノートする導線 (#895) で共用する。取得失敗・0 件は SnackBar で伝えて
/// null を返す。
///
/// [onManage] を渡すと、シートの末尾に管理画面への入口を出し、0 件でもシートを
/// 開く (#1051)。
Future<Channel?> pickFollowedChannel(
  BuildContext context,
  WidgetRef ref, {
  String title = 'チャンネル',
  VoidCallback? onManage,
}) async {
  final adapter = ref.read(currentAdapterProvider);
  if (adapter is! ChannelSupport) return null;

  final List<Channel> channels;
  try {
    channels = await (adapter as ChannelSupport).getFollowedChannels();
  } catch (e) {
    // 権限不足なら、管理画面と同じ再ログインの案内を出す（#1361）。
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            isOAuthScopeError(e) ? oauthScopeErrorMessage : 'チャンネルの取得に失敗しました',
          ),
        ),
      );
    }
    return null;
  }
  if (channels.isEmpty && onManage == null) {
    if (context.mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('フォロー中のチャンネルはありません')));
    }
    return null;
  }
  if (!context.mounted) return null;

  return showModalBottomSheet<Channel>(
    context: context,
    builder: (sheetContext) => SafeArea(
      child: ListView(
        shrinkWrap: true,
        children: [
          Padding(
            padding: const EdgeInsets.all(16),
            child: Text(title, style: Theme.of(context).textTheme.titleMedium),
          ),
          for (final ch in channels)
            ListTile(
              leading: const Icon(Icons.forum, size: 20),
              title: Text(ch.name),
              dense: true,
              onTap: () => Navigator.pop(sheetContext, ch),
            ),
          if (channels.isEmpty)
            const ListTile(dense: true, title: Text('フォロー中のチャンネルはありません')),
          if (onManage != null)
            ListTile(
              leading: const Icon(Icons.search, size: 20),
              title: const Text('チャンネルを探す・管理する'),
              dense: true,
              onTap: () {
                Navigator.pop(sheetContext);
                onManage();
              },
            ),
        ],
      ),
    ),
  );
}
