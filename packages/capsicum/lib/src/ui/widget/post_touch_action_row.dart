import 'dart:async';

import 'package:capsicum_core/capsicum_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../constants.dart';
import '../../provider/account_manager_provider.dart';
import '../../provider/preferences_provider.dart';
import '../../provider/server_config_provider.dart';
import '../../util/action_labels.dart';
import '../util/post_actions.dart';
import '../util/post_scope_display.dart';
import '../util/provider_scope_carrier.dart';
import '../util/reaction_acceptance.dart';
import '../util/reply_compose_extra.dart';
import '../util/visible_timeline.dart';
import 'reaction_picker_sheet.dart';

/// 投稿 / 通知タイル上のタッチ操作ボタン行を集約した共有 widget (#657)。
///
/// 機能自体は #565（タッチ操作のオプトイン）由来で、post_tile と
/// notification_tile に約 90 行が重複していたため本 widget に集約した。
/// [postTouchActionsProvider] で端末ごとに有効化され、かつ
/// adapter が対応しているアクションだけを小さな [IconButton] として並べる。
/// 該当が無ければ [SizedBox.shrink]。長押しメニュー / 「…」ボタンは設定に
/// 関係なく各タイル側に併存する。
class PostTouchActionRow extends ConsumerWidget {
  /// アクション対象（reblog 解決済みの投稿）。
  final Post targetPost;

  /// タイムライン上の外側 post。自分のリノートの取り消し判定と、取り消し時の
  /// `removePost` に使う。reblog でない場合は [targetPost] と同じものを渡す。
  final Post outerPost;

  /// favorite / boost 等で post が更新されたとき親へ通知する（任意）。
  final ValueChanged<Post>? onPostUpdated;

  /// アクション完了後のフック（任意。タイムライン再取得等）。
  final VoidCallback? onActionCompleted;

  const PostTouchActionRow({
    super.key,
    required this.targetPost,
    required this.outerPost,
    this.onPostUpdated,
    this.onActionCompleted,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final enabled = ref.watch(postTouchActionsProvider);
    if (enabled.isEmpty) return const SizedBox.shrink();

    final adapter = ref.read(currentAdapterProvider);
    if (adapter == null) return const SizedBox.shrink();

    final messenger = ScaffoldMessenger.of(context);
    final buttons = <Widget>[];

    void add(IconData icon, String tooltip, VoidCallback onPressed) {
      buttons.add(
        IconButton(
          icon: Icon(icon, size: 20),
          tooltip: tooltip,
          visualDensity: VisualDensity.compact,
          padding: const EdgeInsets.all(8),
          constraints: const BoxConstraints(),
          color: Theme.of(context).textTheme.bodySmall?.color,
          onPressed: onPressed,
        ),
      );
    }

    if (enabled.contains(PostTouchAction.reply)) {
      add(Icons.reply, '返信', () {
        context.push(
          '/compose',
          extra: extraWithProviderScope(
            context,
            replyComposeExtra(outer: outerPost, target: targetPost),
          ),
        );
      });
    }
    if (enabled.contains(PostTouchAction.favorite) &&
        adapter is FavoriteSupport) {
      // 状態に応じて追加 / 解除をトグルする (#565)。呼び名は
      // [favouriteLabelFrom] が正本（Mastodon 5.0 の「いいね」・#1373）。
      final favoriteLabel = favouriteLabelFrom(adapter);
      if (targetPost.favourited) {
        add(Icons.star, '$favoriteLabelを解除', () {
          _runAction(
            ref,
            messenger,
            () => (adapter as FavoriteSupport).unfavoritePost(targetPost.id),
            '$favoriteLabelを解除しました',
          );
        });
      } else {
        add(Icons.star_outline, favoriteLabel, () {
          _runAction(
            ref,
            messenger,
            () => (adapter as FavoriteSupport).favoritePost(targetPost.id),
            '$favoriteLabelしました',
          );
        });
      }
    }
    if (enabled.contains(PostTouchAction.reaction) &&
        reactionSupportOf(adapter) != null) {
      add(Icons.add_reaction_outlined, 'リアクション', () {
        _showEmojiPicker(context, ref);
      });
    }
    if (enabled.contains(PostTouchAction.bookmark) &&
        adapter is BookmarkSupport) {
      // 状態に応じてトグルする。文言の由来は [bookmarkLabelsProvider]
      // (#855 / #1373)。
      final labels = ref.read(bookmarkLabelsProvider);
      if (targetPost.bookmarked) {
        add(Icons.bookmark, labels.remove, () {
          _runAction(
            ref,
            messenger,
            () => (adapter as BookmarkSupport).unbookmarkPost(targetPost.id),
            labels.removed,
          );
        });
      } else {
        add(Icons.bookmark_outline, labels.action, () {
          _runAction(
            ref,
            messenger,
            () => (adapter as BookmarkSupport).bookmarkPost(targetPost.id),
            labels.added,
          );
        });
      }
    }
    if (enabled.contains(PostTouchAction.boost)) {
      final boostLabel = ref.read(reblogLabelProvider);
      final currentUser = ref.read(currentAccountProvider)?.user;
      final isOwnRenote =
          outerPost.reblog != null &&
          currentUser != null &&
          outerPost.author.id == currentUser.id;
      final canUnrepeat = isOwnRenote || targetPost.reblogged;
      // 既にブースト済み（自分のリノート or reblogged）なら取り消しに切り替える
      // (#561 のタッチ操作側対応)。長押しメニューと同じトグル挙動。
      if (canUnrepeat) {
        add(Icons.repeat_on, '$boostLabelを取り消す', () {
          _unrepeat(ref, messenger, adapter, isOwnRenote, boostLabel);
        });
      } else if (targetPost.scope == PostScope.public ||
          targetPost.scope == PostScope.unlisted) {
        add(Icons.repeat, boostLabel, () {
          _runTouchBoost(context, ref, adapter, boostLabel);
        });
      }
    }
    if (enabled.contains(PostTouchAction.quote) && targetPost.quotable) {
      add(Icons.format_quote, '引用', () {
        context.push(
          '/compose',
          extra: extraWithProviderScope(context, {'quoteTo': targetPost}),
        );
      });
    }

    if (buttons.isEmpty) return const SizedBox.shrink();

    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: Row(mainAxisSize: MainAxisSize.min, children: buttons),
    );
  }

  /// タッチ操作からのブースト / リノート (#565)。公開範囲を選べる場合
  /// （元投稿が public）は長押しメニューと同じ chip シートを開いてから実行、
  /// それ以外は即時実行する。
  void _runTouchBoost(
    BuildContext context,
    WidgetRef ref,
    BackendAdapter adapter,
    String boostLabel,
  ) {
    final messenger = ScaffoldMessenger.of(context);
    final scopes = boostableScopes(targetPost.scope);
    if (scopes.isEmpty) {
      _runAction(
        ref,
        messenger,
        () => adapter.repeatPost(targetPost.id),
        '$boostLabelしました',
      );
      return;
    }
    showModalBottomSheet(
      context: context,
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.repeat),
              title: Text('$boostLabelの公開範囲'),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
              child: Wrap(
                spacing: 8,
                children: scopes.map((scope) {
                  final display = postScopeDisplay(scope, adapter);
                  return ActionChip(
                    avatar: Icon(display.icon, size: 16),
                    label: Text(display.label),
                    onPressed: () {
                      Navigator.pop(sheetContext);
                      _runAction(
                        ref,
                        messenger,
                        () => adapter.repeatPost(
                          targetPost.id,
                          visibility: scope,
                        ),
                        '$boostLabelしました（${display.label}）',
                      );
                    },
                  );
                }).toList(),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 実行と失敗の扱いは [PostActionRunner] に寄せた (#943)。この 3 本は
  /// `post_tile` に同名・同構造の双子がおり、片方だけ直して `phase: post_action`
  /// の母数からこの導線が欠ける事故を繰り返していた。
  PostActionRunner _runner(
    WidgetRef ref,
    ScaffoldMessengerState messenger, {
    VisibleTimelineMutator? timeline,
    String? reblogLabel,
  }) => PostActionRunner(
    ref: ref,
    messenger: messenger,
    timeline: timeline,
    reblogLabel: reblogLabel,
    onPostUpdated: onPostUpdated,
    onActionCompleted: onActionCompleted,
  );

  /// ブースト / リノートの取り消し (#561)。
  Future<void> _unrepeat(
    WidgetRef ref,
    ScaffoldMessengerState messenger,
    BackendAdapter adapter,
    bool isOwnRenote,
    String boostLabel,
  ) => _runner(ref, messenger).unrepeat(
    adapter: adapter,
    outerPost: outerPost,
    targetPost: targetPost,
    isOwnRenote: isOwnRenote,
    boostLabel: boostLabel,
  );

  void _showEmojiPicker(BuildContext context, WidgetRef ref) {
    final account = ref.read(currentAccountProvider);
    final adapter = account?.adapter;
    if (account == null || reactionSupportOf(adapter) == null) return;

    final messenger = ScaffoldMessenger.of(context);
    // onSelected は遅延実行される。実行時点で currentAccountProvider が
    // 入れ替わっていても安全なよう、ここで確定した非 null 値をローカルへ退避し、
    // closure 内で `!` / `as` を再評価しない
    // （CAPSICUM-32 #739: closure 実行時の Null check operator クラッシュ対策）。
    final backend = adapter as BackendAdapter;
    final reaction = adapter as ReactionSupport;
    // ⚠ **シートを開く前に捕まえる** (#990)。onSelected はシートを pop した後に
    // 走るので、その間にこの行が dispose されていると実行時の解決が投げ、
    // リアクションが送信されないまま無言で消える（post_tile と同じ形）。
    final timeline = readVisibleTimelines(ref);
    // 失敗文言のラベルも同じ窓で dispose されうる (#1027-C2)。渡さないと失敗時に
    // `ref.read` が走り、**失敗の SnackBar ごと落ちる**（post_tile と同じ形）。
    final reblogLabel = ref.read(reblogLabelProvider);

    // 受付条件が ❤️ のみなら、ピッカーを開かずそのまま送る (#1044)。post_tile と
    // 同じ判定・同じ理由。**片方だけに入れない**（#990 で 6 経路取りこぼした形）。
    if (reactionPickerMode(targetPost, myHost: account.key.host) ==
        ReactionPickerMode.likeOnly) {
      unawaited(
        _runReactionAction(
          ref,
          messenger,
          backend,
          () => reaction.addReaction(targetPost.id, kMisskeyReactionFallback),
          'リアクションしました',
          timeline: timeline,
          reblogLabel: reblogLabel,
        ),
      );
      return;
    }

    unawaited(
      showReactionPickerSheet(
        context: context,
        ref: ref,
        // 受付条件で使えない絵文字を無効化する (#1081)。
        target: targetPost,
        onSelected: (emoji) => _runReactionAction(
          ref,
          messenger,
          backend,
          () => reaction.addReaction(
            targetPost.id,
            effectiveReaction(emoji, targetPost, myHost: account.key.host),
          ),
          'リアクションしました',
          timeline: timeline,
          reblogLabel: reblogLabel,
        ),
      ),
    );
  }

  Future<void> _runReactionAction(
    WidgetRef ref,
    ScaffoldMessengerState messenger,
    BackendAdapter adapter,
    Future<void> Function() action,
    String successMessage, {
    String phase = ReactionPhase.add,
    VisibleTimelineMutator? timeline,
    String? reblogLabel,
  }) => _runner(
    ref,
    messenger,
    timeline: timeline,
    reblogLabel: reblogLabel,
  ).runReaction(adapter, targetPost.id, action, successMessage, phase: phase);

  Future<void> _runAction(
    WidgetRef ref,
    ScaffoldMessengerState messenger,
    Future<Post> Function() action,
    String successMessage,
  ) => _runner(ref, messenger).run(action, successMessage);
}
