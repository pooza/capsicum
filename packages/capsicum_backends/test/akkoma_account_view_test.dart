import 'package:capsicum_backends/src/mastodon/extensions.dart';
import 'package:fediverse_objects/fediverse_objects.dart';
import 'package:test/test.dart';

/// #1446: Akkoma のアカウントの見せ方の誤り。
///
/// - 本人がフォロー数・フォロワー数を隠すと、Akkoma は 0 を返す（「0 人」と出ていた）
/// - ヘッダーが未設定でも `/images/banner.png` を返す（「ヘッダーあり」と出ていた）
Map<String, dynamic> _account({
  int followers = 0,
  int following = 0,
  String header = '',
  Map<String, dynamic>? pleroma,
}) => {
  'id': '1',
  'username': 'u',
  'acct': 'u',
  'display_name': 'u',
  'note': '',
  'avatar': '',
  'header': header,
  'followers_count': followers,
  'following_count': following,
  'statuses_count': 0,
  'fields': <Object>[],
  'pleroma': ?pleroma,
};

void main() {
  group('隠したフォロー数・フォロワー数', () {
    test('⚠⚠ 一覧と数の両方を隠していれば、0 を「非公開」と読む', () {
      final user = MastodonAccount.fromJson(
        _account(
          pleroma: {
            'hide_follows': true,
            'hide_follows_count': true,
            'hide_followers': true,
            'hide_followers_count': true,
          },
        ),
      ).toCapsicum('akkoma.example');
      expect(user.followingCountHidden, isTrue);
      expect(user.followersCountHidden, isTrue);
    });

    test('一覧だけ隠しているなら数は出る（Akkoma は 0 にしない）', () {
      final user = MastodonAccount.fromJson(
        _account(pleroma: {'hide_follows': true, 'hide_follows_count': false}),
      ).toCapsicum('akkoma.example');
      expect(user.followingCountHidden, isFalse);
    });

    test('⚠ 本人には本当の数が来るので、0 でなければ隠したと読まない', () {
      final user = MastodonAccount.fromJson(
        _account(
          following: 12,
          pleroma: {'hide_follows': true, 'hide_follows_count': true},
        ),
      ).toCapsicum('akkoma.example');
      expect(user.followingCountHidden, isFalse);
    });

    test('本家 Mastodon（pleroma が無い）は常に出す', () {
      final user = MastodonAccount.fromJson(
        _account(),
      ).toCapsicum('mstdn.example');
      expect(user.followingCountHidden, isFalse);
      expect(user.followersCountHidden, isFalse);
    });
  });

  group('既定のヘッダー', () {
    test('⚠⚠ Akkoma の /images/banner.png は「なし」', () {
      final user = MastodonAccount.fromJson(
        _account(header: 'https://akkoma.example/images/banner.png'),
      ).toCapsicum('akkoma.example');
      expect(user.bannerUrl, isNull);
    });

    test('Mastodon の missing.png も従来どおり「なし」・設定した画像は出す', () {
      expect(
        mastodonHeaderIsDefault(
          'https://mstdn.example/headers/original/missing.png',
        ),
        isTrue,
      );
      expect(
        mastodonHeaderIsDefault('https://akkoma.example/media/abc/banner.png'),
        isFalse,
      );
    });
  });
}
