import 'package:capsicum/src/ui/util/post_scope_display.dart';
import 'package:capsicum_core/capsicum_core.dart';
import 'package:flutter_test/flutter_test.dart';

/// #1458: Akkoma の「ローカル限定」を公開範囲の 5 つめとして見せる。
class _Adapter extends Fake implements BackendAdapter, LocalOnlyPostSupport {
  _Adapter({required this.exclusive});

  final bool exclusive;

  @override
  bool get supportsLocalOnlyPosts => true;

  @override
  bool localOnlyAllowedWith(PostScope scope) =>
      !exclusive || scope == PostScope.public;

  @override
  bool get localOnlyIsExclusiveScope => exclusive;
}

const _scopes = [
  PostScope.public,
  PostScope.unlisted,
  PostScope.followersOnly,
  PostScope.direct,
];

void main() {
  final akkoma = _Adapter(exclusive: true);
  final misskey = _Adapter(exclusive: false);

  group('scopeChoices', () {
    test('Akkoma は末尾（5 つめ）に「ローカル限定」を足す', () {
      final choices = scopeChoices(akkoma, _scopes);
      expect(choices, hasLength(5));
      expect(
        choices.last,
        const ScopeChoice(PostScope.public, localOnly: true),
      );
      expect(scopeChoiceLabel(choices.last, akkoma), 'ローカル限定');
    });

    test('⚠ Misskey はスイッチのままなので足さない', () {
      expect(scopeChoices(misskey, _scopes), hasLength(4));
      expect(localOnlyShownAsScope(misskey), isFalse);
    });

    test('送れないサーバー（null・本家 Mastodon）は足さない', () {
      expect(scopeChoices(null, _scopes), hasLength(4));
    });
  });

  group('currentScopeChoice', () {
    test('Akkoma の公開 + ローカルのみは「ローカル限定」', () {
      expect(
        currentScopeChoice(akkoma, PostScope.public, localOnly: true),
        const ScopeChoice(PostScope.public, localOnly: true),
      );
    });

    test('⚠ 組み合わせられない値は一覧にある選択肢へ倒す（Dropdown が落ちない）', () {
      final current = currentScopeChoice(
        akkoma,
        PostScope.followersOnly,
        localOnly: true,
      );
      expect(scopeChoices(akkoma, _scopes), contains(current));
    });

    test('Misskey の選択肢はローカルのみを持たない（スイッチの側で持つ）', () {
      expect(
        currentScopeChoice(misskey, PostScope.unlisted, localOnly: true),
        const ScopeChoice(PostScope.unlisted),
      );
    });
  });
}
