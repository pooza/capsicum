import 'package:capsicum_core/capsicum_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../model/account.dart';
import '../../model/account_key.dart';
import '../../model/deck_column.dart';
import '../../provider/account_manager_provider.dart';
import '../widget/remote_user_list_hint.dart';
import 'deck_tabs.dart';

/// デッキのカラムの中であることを示す (#1148)。
///
/// ⚠ **`InheritedTheme` なのは、カラムから開いたシート・ダイアログ・メニューの中
/// にも持ち込むため**（`ProviderScopeCarrier` と同じ仕組み・#1149）。投稿の長押し
/// シートの「プロフィールを表示」やハッシュタグのシートから開いても、元のカラムの
/// 右隣に足される。
///
/// ⚠ 全画面の push（投稿フォーム等）の先には持ち込まれない。そこから開くものは
/// 今どおり push になる。
class DeckColumnScope extends InheritedTheme {
  const DeckColumnScope({
    super.key,
    required this.column,
    required this.onOpen,
    required this.onClose,
    required super.child,
  });

  /// 開く元のカラム。新しいカラムはこの右隣に、このアカウントで足す。
  final DeckColumn column;

  /// カラムを足す（デッキ画面が渡す。列への挿入と、足したカラムを見える位置まで
  /// 送るのを受け持つ）。
  ///
  /// [account] を渡すとそのアカウントのカラムになる。**省略時は [column] の
  /// アカウント**（ふつうはこちら。カラムの中から開くものは、そのカラムのアカウント
  /// で引くしかない）。⚠ 明示するのは「すべての通知」のように**アカウントを
  /// またぐカラム**から開くときだけ (#1173)。
  final void Function(
    DeckColumn from,
    TabType tab,
    Object? seed, {
    AccountKey? account,
  })
  onOpen;

  /// カラムを列から外す（中身の画面が「閉じる」とき・#1150）。
  final void Function(DeckColumn column) onClose;

  static DeckColumnScope? maybeOf(BuildContext context) =>
      context.getInheritedWidgetOfExactType<DeckColumnScope>();

  @override
  Widget wrap(BuildContext context, Widget child) => DeckColumnScope(
    column: column,
    onOpen: onOpen,
    onClose: onClose,
    child: child,
  );

  @override
  bool updateShouldNotify(DeckColumnScope oldWidget) =>
      // ⚠ onOpen はメソッドのテアオフで渡るので、identical ではなく == で比べる
      // （テアオフはビルドのたびに別インスタンスだが等価）。
      !identical(column, oldWidget.column) ||
      onOpen != oldWidget.onOpen ||
      onClose != oldWidget.onClose;
}

/// デッキのカラムの中なら [tab] を右隣のカラムとして足し、外なら [push] する。
///
/// ⚠⚠ **カラムの中身から開く画面は、必ずここ（か下の `open*`）を通す。**素の
/// `context.push` は、**カラム B から開いた画面をアカウント A（ルート）で動かす。**
/// id はサーバーローカルなので、B のユーザー id を A で引いて別人を指しうる
/// （#1150）。`deck_navigation_guard_test` が止める。
///
/// 戻り値は push の結果（カラムに足したときは null ですぐ完了する）。
Future<T?> openColumnOrPush<T>(
  BuildContext context,
  TabType tab, {
  Object? seed,
  AccountKey? account,
  required Future<T?> Function() push,
}) {
  final deck = DeckColumnScope.maybeOf(context);
  if (deck != null) {
    deck.onOpen(deck.column, tab, seed, account: account);
    return Future.value();
  }
  return push();
}

/// 画面を閉じる関数を返す (#1150)。カラムの中ならカラムを外し、外なら pop する。
///
/// ⚠ **`await` の前に取っておくこと**（`Navigator.of(context)` を先に取るのと
/// 同じ理由）。⚠ **ダイアログを閉じるのに使わない**（カラムから開いたダイアログ
/// にも [DeckColumnScope] は持ち込まれているので、カラムごと消える）。
VoidCallback screenCloser(BuildContext context) {
  final deck = DeckColumnScope.maybeOf(context);
  if (deck != null) return () => deck.onClose(deck.column);
  final navigator = Navigator.of(context);
  return () => navigator.pop();
}

/// 投稿（スレッド）を開く (#1148)。
///
/// [account] は「すべての通知」のように**アカウントをまたぐカラム**から開くときだけ
/// 渡す (#1173)。省略すると元のカラムのアカウントになる。
void openPost(BuildContext context, Post post, {AccountKey? account}) =>
    openColumnOrPush(
      context,
      PostThreadTab(post.id),
      seed: post,
      account: account,
      push: () => context.push('/post', extra: post),
    );

/// プロフィールを開く (#1148)。[account] は [openPost] と同じ扱い。
void openProfile(BuildContext context, User user, {AccountKey? account}) =>
    openColumnOrPush(
      context,
      ProfileTab(user.id),
      seed: user,
      account: account,
      push: () => context.push('/profile', extra: user),
    );

/// ハッシュタグのタイムラインを開く (#1148)。
///
/// [tag] は先頭の `#` を除いた **タグ名 1 つ**。呼び出し側は投稿の本文・トレンド・
/// 検索結果など、**サーバー由来のタグ名**を渡す。
///
/// ⚠⚠ **タグ名をそのまま spec にしない** (#1159)。Misskey のタグは `+` を含みうる
/// （`#c++` が実在）ので、素のまま渡すと AND 指定として割れて別物になる。
///
/// ⚠ URL へは **spec をもう一度エスケープして**載せる。go_router がパスパラメータを
/// URL デコードするため、`%2B` を素で置くと `+` に戻ってしまう。
void openHashtag(BuildContext context, String tag, {AccountKey? account}) {
  final spec = hashtagSpecFromTag(tag);
  openColumnOrPush(
    context,
    HashtagTab(spec),
    account: account,
    push: () => context.push('/hashtag/${Uri.encodeComponent(spec)}'),
  );
}

/// リストのタイムラインを開く (#1272)。デッキのドロワーから選んだリストを、
/// 全画面ではなくカラムで開くための口。
void openList(
  BuildContext context,
  String id,
  String? name, {
  AccountKey? account,
}) => openColumnOrPush(
  context,
  ListTab(id: id, name: name),
  account: account,
  push: () => context.push('/list/$id', extra: name),
);

/// チャンネルのタイムラインを開く (#1150)。
void openChannel(
  BuildContext context,
  String id,
  String? name, {
  AccountKey? account,
}) => openColumnOrPush(
  context,
  ChannelTab(id: id, name: name),
  account: account,
  push: () => context.push('/channel/$id', extra: name),
);

/// ユーザー一覧（フォロー / フォロワー / 反応した人）を開く (#1150)。
///
/// アダプタが対応していなければ何もしない。いいね / ブーストの一覧では、その投稿を
/// [post] で渡す（リモートの投稿の注記に使う・#1432）。
void openUserList(
  BuildContext context,
  WidgetRef ref,
  UserListTab tab, {
  Post? post,
}) {
  // ⚠ 渡し忘れると、リモートの投稿でも注記が出ず「いません」に戻る (#1432)。
  assert(
    post != null ||
        (tab.kind != UserListKind.favouritedBy &&
            tab.kind != UserListKind.rebloggedBy),
  );
  final adapter = ref.read(currentAdapterProvider);
  final fetcher = userListFetcher(adapter, tab);
  if (fetcher == null) return;
  openColumnOrPush(
    context,
    tab,
    seed: post,
    push: () => context.push(
      '/users',
      extra: {
        'title': deckOnlyTabLabel(ref, tab, adapter, listen: false),
        'fetcher': fetcher,
        'emptyMessage': ?userListEmptyMessage(adapter, tab),
        if (post != null)
          'remoteOrigin': remoteUserListOrigin(adapter, tab, post),
      },
    ),
  );
}

/// その投稿を引用した投稿の一覧を開く (#1150)。
void openQuotes(BuildContext context, WidgetRef ref, String postId) {
  final fetcher = quotesFetcher(ref.read(currentAdapterProvider), postId);
  if (fetcher == null) return;
  openColumnOrPush(
    context,
    QuotesTab(postId),
    push: () => context.push(
      '/posts',
      extra: {
        'title': kQuotesListTitle,
        'emptyMessage': kQuotesListEmptyMessage,
        'fetcher': fetcher,
      },
    ),
  );
}

/// 実績の一覧を開く (#1150)。[displayName] は見出し用（保存しない）。
void openAchievements(
  BuildContext context, {
  required String userId,
  String? displayName,
}) => openColumnOrPush(
  context,
  AchievementsTab(userId),
  seed: displayName,
  push: () => context.push(
    '/achievements',
    extra: {'userId': userId, 'displayName': displayName},
  ),
);

/// コレクションの一覧を開く (#1150)。
void openCollections(
  BuildContext context,
  WidgetRef ref, {
  required String accountId,
  required CollectionsMode mode,
}) {
  final tab = CollectionsTab(accountId, mode);
  openColumnOrPush(
    context,
    tab,
    push: () => context.push(
      '/collections',
      extra: {
        'accountId': accountId,
        'inCollections': mode == CollectionsMode.included,
        'ownerView': mode == CollectionsMode.own,
        'title': deckOnlyTabLabel(ref, tab, null, listen: false),
      },
    ),
  );
}

/// お知らせを開く (#1308)。通知の一覧のお知らせの行から使う。
///
/// [account] は [openPost] と同じ扱い（アカウントをまたぐカラムから開くときに
/// 渡す）。⚠ 全画面の `/announcements` は現在のアカウントのお知らせを出すので、
/// デッキの外では呼ぶ側が先にアカウントを切り替えておく。
void openAnnouncements(BuildContext context, {AccountKey? account}) =>
    openColumnOrPush(
      context,
      const AnnouncementsTab(),
      account: account,
      push: () => context.push('/announcements'),
    );

/// コレクション 1 つを開く (#1150)。全画面なら閉じるまで待つ（一覧の再読込用）。
Future<void> openCollection(BuildContext context, String collectionId) =>
    openColumnOrPush<void>(
      context,
      CollectionTab(collectionId),
      push: () => context.push('/collection', extra: collectionId),
    );

/// ギャラリーの投稿を開く (#1150)。
void openGalleryPost(BuildContext context, GalleryPost post) =>
    openColumnOrPush(
      context,
      GalleryPostTab(post.id),
      seed: post,
      push: () => context.push('/gallery/${post.id}', extra: post),
    );

/// Misskey Play を開く (#1150)。一覧から来たときは [flash] を渡す。
void openFlash(BuildContext context, {Flash? flash, String? flashId}) {
  final id = flash?.id ?? flashId;
  if (id == null) return;
  openColumnOrPush(
    context,
    FlashTab(id),
    seed: flash,
    push: () => context.push(
      '/play',
      extra: flash != null ? {'flash': flash} : {'flashId': id},
    ),
  );
}

/// ユーザーとのメッセージを開く (#1150)。
void openChatWithUser(BuildContext context, User user) => openColumnOrPush(
  context,
  ChatUserTab(user.id),
  seed: user,
  push: () => context.push('/chat/user/${user.id}', extra: user),
);

/// デッキのフォーカス中のカラムのアカウントのうち、**現在のアカウントと違うもの**
/// (#1286 / #1367)。ドロワーとメニューバーは、これが非 null のとき、そのアカウントへ
/// 切り替えてから開く。
///
/// null を返すのは: フォーカスが無い・カラムが見つからない・アカウントをまたぐ
/// カラム（「すべての通知」など・[TabType.spansAccounts]）・現在のアカウントと
/// 同じ・アカウントが接続済みの一覧に無い（ログアウト直後など）。
///
/// ⚠ ドロワーとメニューバーで食い違わせないため、判断はここ 1 か所にする。
Account? deckFocusedOtherAccount({
  required List<DeckColumn> columns,
  required String? focusedColumnId,
  required AccountKey? current,
  required List<Account> accounts,
}) {
  if (focusedColumnId == null) return null;
  final column = columns.where((c) => c.id == focusedColumnId).firstOrNull;
  if (column == null || column.tab.spansAccounts) return null;
  if (column.account == current) return null;
  return accounts.where((a) => a.key == column.account).firstOrNull;
}

/// [account] へ切り替えてから [then] を走らせる (#1286 / #1367)。
///
/// ⚠ 未読の印は消さない (#1293)。開いただけで、利用者はまだそのアカウントの
/// 通知を見ていない。⚠ 組み替えのフレームが済んでから走らせる。同じフレームで
/// 開くと、開いた先が切り替える前のアカウントで組まれる。
void switchAccountThen(
  WidgetRef ref,
  Account account,
  VoidCallback then, {
  required bool Function() mounted,
}) {
  ref
      .read(accountManagerProvider.notifier)
      .switchAccount(account, clearUnread: false);
  WidgetsBinding.instance.addPostFrameCallback((_) {
    if (mounted()) then();
  });
}
