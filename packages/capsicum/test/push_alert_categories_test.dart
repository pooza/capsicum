import 'package:capsicum/src/ui/screen/settings/push_notification_settings_screen.dart';
import 'package:capsicum/src/ui/util/notification_type_display.dart';
import 'package:capsicum_core/capsicum_core.dart';
import 'package:flutter_test/flutter_test.dart';

class _Reacts implements ReactionSupport {
  _Reacts(this.supportsReactions);

  @override
  final bool supportsReactions;

  @override
  Future<void> addReaction(String postId, String emoji) async {}

  @override
  Future<void> removeReaction(String postId, String emoji) async {}

  @override
  Future<({List<User> users, String? nextCursor})> getReactedBy(
    String postId, {
    TimelineQuery? query,
    String? type,
  }) async => (users: const <User>[], nextCursor: null);
}

/// #1449: プッシュの種類ごとのオン / オフの「リアクション」は Akkoma だけ。
void main() {
  test('リアクションを付けられるアカウントでだけ「リアクション」を出す', () {
    expect(
      pushAlertCategoriesFor(_Reacts(true)),
      contains(PushAlertCategory.reaction),
    );
    expect(
      pushAlertCategoriesFor(_Reacts(false)),
      isNot(contains(PushAlertCategory.reaction)),
      reason: '⚠ 本家の Mastodon（同じ adapter で supportsReactions が false）',
    );
    expect(
      pushAlertCategoriesFor(Object()),
      PushAlertCategory.values.where((c) => c != PushAlertCategory.reaction),
    );
  });

  test('呼び名は「リアクション」', () {
    expect(pushAlertCategoryLabel(PushAlertCategory.reaction), 'リアクション');
  });
}
