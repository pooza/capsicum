import 'package:capsicum_backends/src/mastodon/extensions.dart';
import 'package:capsicum_core/capsicum_core.dart';
import 'package:fediverse_objects/fediverse_objects.dart';
import 'package:test/test.dart';

/// #1476: X が中身を返さず「X」とだけ書かれたカードは出さない。
void main() {
  PreviewCard? card(Map<String, dynamic> json) => MastodonStatus.fromJson({
    'id': '1',
    'created_at': '2026-12-21T00:00:00Z',
    'account': {
      'id': '1',
      'username': 'pooza',
      'acct': 'pooza',
      'display_name': 'pooza',
      'note': '',
      'avatar': '',
      'header': '',
      'followers_count': 0,
      'following_count': 0,
      'statuses_count': 0,
      'fields': <Map<String, dynamic>>[],
    },
    'content': '<p>ほげ</p>',
    'visibility': 'public',
    'favourites_count': 0,
    'reblogs_count': 0,
    'replies_count': 0,
    'media_attachments': <Map<String, dynamic>>[],
    'card': json,
  }).toCapsicum('mstdn.b-shock.org').card;

  test('題名が「X」だけの X のカードは落とす', () {
    // 2026-12-21 に実際に届いた形。
    for (final url in [
      'https://x.com/someone/status/1',
      'https://twitter.com/someone/status/1',
      'https://mobile.twitter.com/someone/status/1',
    ]) {
      expect(
        card({'url': url, 'title': 'X', 'description': '', 'image': null}),
        isNull,
        reason: url,
      );
    }
  });

  test('⚠ 中身のある X のカードは出す', () {
    const url = 'https://x.com/someone/status/1';
    expect(card({'url': url, 'title': '誰か (@someone)'}), isNotNull);
    expect(card({'url': url, 'title': 'X', 'description': '本文'}), isNotNull);
    expect(
      card({'url': url, 'title': 'X', 'image': 'https://pbs.example/a.jpg'}),
      isNotNull,
    );
  });

  test('⚠ X ではないサイトの題名だけのカードは出す', () {
    expect(card({'url': 'https://example.com/', 'title': 'X'}), isNotNull);
    expect(card({'url': 'https://notx.com/', 'title': 'X'}), isNotNull);
  });
}
