import 'package:capsicum_core/capsicum_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../provider/account_manager_provider.dart';
import '../../service/sentry_op_failure.dart';
import '../../util/user_acct.dart';
import '../widget/blocked_servers_view.dart';
import 'user_list_screen.dart';

/// ブロック / ミュート中のユーザーとサーバーの一覧 (#1039 / #1455)。
///
/// ⚠⚠ **ミュートは「相手が TL から出てこなくなる」操作なので、一覧が無いと
/// 解除の導線が構造的に塞がる。**相手のプロフィールへ辿り着く手段が残らず、
/// うろ覚えだと詰む。capsicum は「見たくないものを見ないようにする道具は
/// 読む側に提供する」方針（docs/CLAUDE.md）なので、外し方が無いのは片肺。
///
/// ブロックは相手のプロフィールから解除できるので詰まりはしないが、
/// 「自分が今誰をブロックしているか」を確認する手段が無い点は同じ。
class ModerationListScreen extends ConsumerWidget {
  const ModerationListScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final account = ref.watch(currentAccountProvider);
    final adapter = account?.adapter;
    // サーバー単位（ドメインブロック / サーバーミュート・#1455）。
    final servers = adapter is ServerBlockSupport
        ? adapter as ServerBlockSupport
        : null;

    return DefaultTabController(
      length: servers == null ? 2 : 3,
      child: Scaffold(
        appBar: AppBar(
          title: const Text('ブロックとミュート'),
          bottom: TabBar(
            tabs: [
              const Tab(text: 'ブロック'),
              const Tab(text: 'ミュート'),
              if (servers != null) const Tab(text: 'サーバー'),
            ],
          ),
        ),
        body: adapter is! FollowSupport
            ? const Center(child: Text('このサーバーでは利用できません'))
            : TabBarView(
                children: [
                  _ModerationTab(
                    key: const ValueKey('blocks'),
                    kind: _ModerationKind.block,
                  ),
                  _ModerationTab(
                    key: const ValueKey('mutes'),
                    kind: _ModerationKind.mute,
                  ),
                  if (servers != null)
                    BlockedServersView(
                      key: ValueKey('servers:${account!.key.toStorageKey()}'),
                      account: account,
                      support: servers,
                    ),
                ],
              ),
      ),
    );
  }
}

enum _ModerationKind {
  block(
    label: 'ブロック',
    empty: 'ブロック中のユーザーはいません',
    releaseLabel: 'ブロックを解除',
    operation: 'unblock',
  ),
  mute(
    label: 'ミュート',
    empty: 'ミュート中のユーザーはいません',
    releaseLabel: 'ミュートを解除',
    operation: 'unmute',
  );

  const _ModerationKind({
    required this.label,
    required this.empty,
    required this.releaseLabel,
    required this.operation,
  });

  final String label;
  final String empty;
  final String releaseLabel;

  /// `reportOpFailure` の `operation`。
  ///
  /// ⚠ **タグのキーを分けず operation で分ける (#1083-E)。**既存 16 箇所は
  /// `<領域>.op` か `<領域>.<経路>` の 2 型で、ここだけ**対象**（blocks /
  /// mutes）をキーにしていた。分けると Sentry のファセットで「モデレーション
  /// 操作の失敗を全部見る」が 1 クエリで書けない。fingerprint は
  /// `[tagKey, operation, 例外型]` なので、**群の細かさは変わらない**。
  final String operation;
}

/// モデレーション操作（ブロック / ミュートの解除）の tag キー。
const _moderationTagKey = 'moderation.op';

class _ModerationTab extends ConsumerStatefulWidget {
  final _ModerationKind kind;

  const _ModerationTab({super.key, required this.kind});

  @override
  ConsumerState<_ModerationTab> createState() => _ModerationTabState();
}

class _ModerationTabState extends ConsumerState<_ModerationTab> {
  /// 解除済みの id。⚠ **一覧を丸ごと取り直さない。**サーバー側の反映に
  /// ラグがあると解除した相手がまた出てきて「解除できていない」に見える。
  /// 行を消す代わりに、解除済みとして描き分ける。
  final _released = <String>{};

  /// 解除の実行中。二度押しで同じ相手へ 2 回投げないようにする。
  final _inFlight = <String>{};

  /// [_released] / [_inFlight] がどのアカウントのものか。
  ///
  /// ⚠ **アカウントを切り替えたら捨てる**（v1.64 のリリース PR の Codex P2）。
  /// key で作り直すのは一覧だけで、この State は残る。user id はサーバーごとの
  /// 値なので、切替先で同じ id が「解除しました」「処理中」のまま操作できなく
  /// なる。⚠ 切替の前に始めた解除の完了も、切替後の表示に書き込ませない。
  String? _recordedFor;

  /// ⚠ **[follow] は build 時に解決したものを受け取る (#1083-F)。**
  /// 取得と解除がそれぞれ独立に `ref.read(currentAdapterProvider)` を評価して
  /// いたので、**サーバー A から取った id を、切替後のサーバー B へ unblock で
  /// 投げうる**形だった（`post_list_screen` は push 時にクロージャへ閉じ込めて
  /// いて一貫している。そちらへ揃えた）。
  Future<({List<User> users, String? nextCursor})> _fetch(
    FollowSupport follow,
    String? cursor,
  ) {
    final query = TimelineQuery(maxId: cursor, limit: 20);
    return widget.kind == _ModerationKind.block
        ? follow.getBlockedUsers(query: query)
        : follow.getMutedUsers(query: query);
  }

  Future<void> _release(FollowSupport follow, User user) async {
    if (_inFlight.contains(user.id) || _released.contains(user.id)) return;

    // ⚠ **await をまたぐ前に捕まえる (#1064 と同型)。**シート / タブが閉じた
    // あとに `ref.read` / `ScaffoldMessenger.of` を評価すると、成功していても
    // 失敗の見た目になったり例外で消えたりする。
    final messenger = ScaffoldMessenger.of(context);
    final account = ref.read(currentAccountProvider);
    final startedFor = _recordedFor;

    setState(() => _inFlight.add(user.id));
    try {
      if (widget.kind == _ModerationKind.block) {
        await follow.unblockUser(user.id);
      } else {
        await follow.unmuteUser(user.id);
      }
      if (!mounted || startedFor != _recordedFor) return;
      setState(() {
        _inFlight.remove(user.id);
        _released.add(user.id);
      });
      messenger.showSnackBar(
        SnackBar(
          content: Text('@${userAcct(user)} の${widget.kind.label}を解除しました'),
        ),
      );
    } catch (e, st) {
      reportOpFailure(
        tagKey: _moderationTagKey,
        operation: widget.kind.operation,
        error: e,
        stackTrace: st,
        account: account,
      );
      if (!mounted || startedFor != _recordedFor) return;
      setState(() => _inFlight.remove(user.id));
      messenger.showSnackBar(
        SnackBar(content: Text('${widget.kind.label}の解除に失敗しました')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    // ⚠ **build で 1 度だけ解決し、取得と解除へ同じものを渡す (#1083-F)。**
    // ⚠ `ref.watch` なのでアカウント切替で再構築される。切替後も同じ
    // `UserListView` を使い回すと**別サーバーの一覧が残る**ので、
    // アカウントを `key` に入れて作り直す。
    final adapter = ref.watch(currentAdapterProvider);
    if (adapter is! FollowSupport) {
      return const Center(child: Text('このサーバーでは利用できません'));
    }
    final follow = adapter as FollowSupport;
    final accountKey = ref.watch(currentAccountProvider)?.key.toStorageKey();
    if (_recordedFor != accountKey) {
      _recordedFor = accountKey;
      _released.clear();
      _inFlight.clear();
    }

    return UserListView(
      key: ValueKey('${widget.kind.name}:$accountKey'),
      fetcher: (cursor) => _fetch(follow, cursor),
      emptyMessage: widget.kind.empty,
      trailingBuilder: (user) {
        if (_released.contains(user.id)) {
          return const Text('解除しました');
        }
        if (_inFlight.contains(user.id)) {
          return const SizedBox(
            width: 20,
            height: 20,
            child: CircularProgressIndicator(strokeWidth: 2),
          );
        }
        return TextButton(
          onPressed: () => _release(follow, user),
          child: Text(widget.kind.releaseLabel),
        );
      },
    );
  }
}
