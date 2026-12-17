import 'package:capsicum_backends/capsicum_backends.dart';
import 'package:capsicum_core/capsicum_core.dart';
import 'package:test/test.dart';

/// #1449: 「Misskey の流儀で見せるか」は [MisskeyFamily] で見る。
///
/// ⚠⚠ [ReactionSupport] で代用していたので、Akkoma の絵文字リアクションを
/// Mastodon の adapter に載せると、本家の Mastodon まで Misskey の呼び名・
/// MFM のメニュー・丸いアイコンになるところだった。
void main() {
  test('Misskey の adapter は MisskeyFamily', () async {
    final adapter = await MisskeyAdapter.create('misskey.example');
    expect(adapter, isA<MisskeyFamily>());
  });

  test('⚠⚠ Mastodon の adapter（Akkoma も同じ）は MisskeyFamily ではない', () async {
    final adapter = await MastodonAdapter.create('mastodon.example');
    expect(adapter, isNot(isA<MisskeyFamily>()));
  });
}
