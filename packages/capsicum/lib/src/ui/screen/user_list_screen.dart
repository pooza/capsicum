import 'package:capsicum_core/capsicum_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../provider/is_cat_provider.dart';
import '../../util/user_acct.dart';
import '../util/deck_navigation.dart';
import '../widget/bottom_safe_area.dart';
import '../widget/cursor_paged_list_view.dart';
import '../widget/emoji_text.dart';
import '../widget/remote_user_list_hint.dart';
import '../widget/user_avatar.dart';

enum UserListType { followers, following, favouritedBy, rebloggedBy }

typedef UserListFetcher =
    Future<({List<User> users, String? nextCursor})> Function(String? cursor);

class UserListScreen extends StatelessWidget {
  final String title;
  final UserListFetcher fetcher;

  /// 一覧が揃わないことがある投稿の出どころ (#1432)。null なら注記を出さない。
  final RemoteUserListOrigin? remoteOrigin;

  /// 空のときの文言。null なら [UserListView] の既定。
  final String? emptyMessage;

  const UserListScreen({
    super.key,
    required this.title,
    required this.fetcher,
    this.remoteOrigin,
    this.emptyMessage,
  });

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: Text(title)),
    body: switch (remoteOrigin) {
      final origin? => UserListView.remote(
        fetcher: fetcher,
        label: title,
        origin: origin,
      ),
      null => UserListView(
        fetcher: fetcher,
        emptyMessage: emptyMessage ?? UserListView.defaultEmptyMessage,
      ),
    },
  );
}

/// ユーザー一覧の中身だけを持つ widget (#1039)。
///
/// ⚠ **Scaffold を含めない。**タブの中に並べる用途（ブロック / ミュートの
/// 2 タブ）が出たため、[UserListScreen] から切り出した。画面として使うときは
/// [UserListScreen] が Scaffold と AppBar を被せる。
///
/// ⚠ **ページングの骨格は [CursorPagedListView] が持つ (#1083-A)。**ここが足すのは
/// isCat の補完（[CursorPagedListView.enrich]）と行の描き方だけ。**世代カウンタ・
/// 「0 件」と「引けない」の描き分け・プリフェッチ閾値は向こうの正本を見ること。**
class UserListView extends ConsumerWidget {
  final UserListFetcher fetcher;

  static const defaultEmptyMessage = 'ユーザーはいません';

  /// 一覧が空のときの文言。
  final String emptyMessage;

  /// 各行の末尾に置く widget（解除ボタン等）。省略時は何も置かない。
  final Widget Function(User user)? trailingBuilder;

  /// 末尾の注記 (#1432)。[CursorPagedListView.footer] へそのまま渡す。
  final Widget? footer;

  /// 空のときに [emptyMessage] の代わりに出すもの (#1432)。
  final Widget? emptyPlaceholder;

  const UserListView({
    super.key,
    required this.fetcher,
    this.emptyMessage = defaultEmptyMessage,
    this.trailingBuilder,
    this.footer,
    this.emptyPlaceholder,
  });

  /// リモートの投稿の、お気に入り / ブーストした人 (#1432)。
  ///
  /// ⚠ **空でも「いません」と言わない。**件数は元のサーバーの申告値、一覧は自分の
  /// サーバーが知っている人だけなので、空は「いない」を意味しない。
  UserListView.remote({
    Key? key,
    required UserListFetcher fetcher,
    required String label,
    required RemoteUserListOrigin origin,
  }) : this(
         key: key,
         fetcher: fetcher,
         footer: RemoteUserListHint(label: label, origin: origin),
         emptyPlaceholder: RemoteUserListHint(label: label, origin: origin),
       );

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return BottomSafeArea(
      child: CursorPagedListView<User>(
        debugLabel: 'UserListScreen',
        // 一覧の取得失敗を観測する (#1083-D)。ブロック / ミュート / フォロー
        // リクエスト / リストのメンバー等、UserListView を包む画面の共通経路。
        // ⚠ 一覧の取得は経路型に揃える (#1117-E)。post_list / hashtag と同じ形。
        tagKey: 'user_list.list',
        // ⚠ **ページサイズはこの View が決めない。**`fetcher` を渡す側が
        // `limit` ごと閉じ込めている。
        fetcher: (cursor) async {
          final page = await fetcher(cursor);
          return (items: page.users, nextCursor: page.nextCursor);
        },
        // ⚠ **`ref` は渡ってきたものを使う (#1064)。**ここで外側の `ref` を
        // 閉じ込めると、await をまたいだあとに dispose 済みを読む形になる。
        enrich: (ref, users) =>
            ref.read(isCatEnricherProvider).enrichUsers(users),
        emptyMessage: emptyMessage,
        footer: footer,
        emptyPlaceholder: emptyPlaceholder,
        itemBuilder: (context, user) => ListTile(
          onTap: () => openProfile(context, user),
          leading: UserAvatar(user: user, size: 40),
          title: EmojiText(
            user.displayName ?? user.username,
            emojis: user.emojis,
            fallbackHost: user.host,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          subtitle: Text(
            '@${userAcct(user)}',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          trailing: trailingBuilder?.call(user),
        ),
      ),
    );
  }
}
