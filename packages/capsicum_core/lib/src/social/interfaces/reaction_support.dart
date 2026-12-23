import '../../model/timeline_query.dart';
import '../../model/user.dart';

/// 投稿に絵文字のリアクションを付けられる。
///
/// - Misskey: いつでも
/// - Akkoma: Mastodon の adapter が持つ (#1449)。⚠ 同じ adapter で本家の Mastodon
///   も動くので、使えるかは [supportsReactions] で見る
///
/// ⚠⚠ 「Misskey か」の判定に使わない（`MisskeyFamily`・#1449）。
abstract mixin class ReactionSupport {
  /// このサーバーでリアクションを付けられるか (#1449)。⚠ 画面は
  /// `adapter is ReactionSupport` だけで出さず、これも見る（[reactionSupportOf]）。
  bool get supportsReactions => true;

  Future<void> addReaction(String postId, String emoji);
  Future<void> removeReaction(String postId, String emoji);

  /// リアクションを付けた人 (#1473)。[type] はチップのキーで、null なら全部。
  Future<({List<User> users, String? nextCursor})> getReactedBy(
    String postId, {
    TimelineQuery? query,
    String? type,
  });
}

/// [adapter] でいまリアクションを付けられるなら、その [ReactionSupport] (#1449)。
ReactionSupport? reactionSupportOf(Object? adapter) =>
    adapter is ReactionSupport && adapter.supportsReactions ? adapter : null;
