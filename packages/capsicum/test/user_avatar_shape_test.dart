import 'package:capsicum/src/ui/widget/user_avatar.dart';
import 'package:capsicum_core/capsicum_core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

/// Mastodon 系（リアクションの口が無い）アダプタ。
class _MastodonLike extends Mock implements DecentralizedBackendAdapter {}

/// Misskey 系（[ReactionSupport] を持つ）アダプタ。
class _MisskeyLike extends Mock
    implements DecentralizedBackendAdapter, ReactionSupport {}

/// #1437: 形状の設定が「自動」のときのアイコンの形。
void main() {
  bool circle({
    bool isCat = false,
    DecentralizedBackendAdapter? adapter,
    String? softwareName,
  }) => isCircleAvatarByDefault(
    isCat: isCat,
    adapter: adapter,
    softwareName: softwareName,
  );

  test('Mastodon は版によらず丸（5.0 の Web に合わせる）', () {
    expect(circle(adapter: _MastodonLike(), softwareName: 'mastodon'), isTrue);
  });

  test('ソフトウェア名が分からない Mastodon 系も丸', () {
    expect(circle(adapter: _MastodonLike()), isTrue);
  });

  test('Akkoma / Pleroma は角丸のまま', () {
    expect(circle(adapter: _MastodonLike(), softwareName: 'akkoma'), isFalse);
    expect(circle(adapter: _MastodonLike(), softwareName: 'pleroma'), isFalse);
  });

  test('Misskey 系は丸（#371）', () {
    expect(circle(adapter: _MisskeyLike(), softwareName: 'misskey'), isTrue);
  });

  test('猫はどのサーバーでも丸（#371）', () {
    expect(
      circle(isCat: true, adapter: _MastodonLike(), softwareName: 'akkoma'),
      isTrue,
    );
  });

  test('アカウントが無いときは角丸', () {
    expect(circle(), isFalse);
  });
}
