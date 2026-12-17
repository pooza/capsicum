import 'package:capsicum_backends/src/mastodon/akkoma_filters.dart';
import 'package:capsicum_backends/src/mastodon/extensions.dart';
import 'package:capsicum_core/capsicum_core.dart';
import 'package:fediverse_objects/fediverse_objects.dart';
import 'package:test/test.dart';

/// #1463: 自分の投稿にはフィルターを当てない。
///
/// サーバーは自分の投稿にも `filtered` を返す。Mastodon の Web は作者が自分なら
/// 当てない（`(accountReblog || accountBase).get('id') !== me`）。akkoma-fe も
/// 自分の投稿は隠さない。⚠ ブーストなら**中身の作者**で見る。
void main() {
  const me = '100';
  const other = '200';

  Map<String, dynamic> account(String id) => {
    'id': id,
    'username': 'u$id',
    'acct': 'u$id',
    'display_name': 'u$id',
    'note': '',
    'avatar': '',
    'header': '',
    'followers_count': 0,
    'following_count': 0,
    'statuses_count': 0,
    'fields': <Map<String, dynamic>>[],
  };

  final filtered = [
    {
      'filter': {
        'id': '9',
        'title': 'ネタバレ',
        'context': ['home'],
        'expires_at': null,
        'filter_action': 'hide',
      },
      'keyword_matches': ['ほげ'],
      'status_matches': null,
    },
  ];

  Map<String, dynamic> statusJson(
    String id,
    String authorId, {
    Map<String, dynamic>? reblog,
    String content = '<p>ほげ</p>',
  }) => {
    'id': id,
    'created_at': '2026-12-12T00:00:00Z',
    'account': account(authorId),
    'content': reblog == null ? content : '',
    'visibility': 'public',
    'favourites_count': 0,
    'reblogs_count': 0,
    'replies_count': 0,
    'media_attachments': <Map<String, dynamic>>[],
    'filtered': filtered,
    'reblog': ?reblog,
  };

  Post convert(Map<String, dynamic> json, {String? selfAccountId = me}) =>
      MastodonStatus.fromJson(
        json,
      ).toCapsicum('mstdn.example', selfAccountId: selfAccountId);

  test('他人の投稿には当てる（対照群）', () {
    expect(
      convert(statusJson('1', other)).isHiddenIn(FilterContext.home),
      true,
    );
  });

  test('⚠⚠ 自分の投稿には当てない', () {
    final post = convert(statusJson('1', me));
    expect(post.filterMatches, isEmpty);
    expect(post.isHiddenIn(FilterContext.home), isFalse);
  });

  test('⚠ 他人がブーストした自分の投稿には当てない（中身の作者で見る）', () {
    final post = convert(statusJson('2', other, reblog: statusJson('1', me)));
    expect(post.isHiddenIn(FilterContext.home), isFalse);
  });

  test('⚠ 自分がブーストした他人の投稿には当てる（外側が自分でも中身で見る）', () {
    final post = convert(statusJson('2', me, reblog: statusJson('1', other)));
    expect(post.isHiddenIn(FilterContext.home), isTrue);
  });

  test('自分の id を覚える前（null）は従来どおり当てる', () {
    final post = convert(statusJson('1', me), selfAccountId: null);
    expect(post.isHiddenIn(FilterContext.home), isTrue);
  });

  test('⚠ Akkoma の端末側のフィルター（#1444）も自分の投稿には当てない', () {
    final akkomaFilter = parseAkkomaV1Filter({
      'id': '1',
      'phrase': 'ほげ',
      'context': ['home'],
      'whole_word': false,
      'irreversible': true,
      'expires_at': null,
    })!;
    final json = statusJson('1', me)..remove('filtered');
    final mine = MastodonStatus.fromJson(json).toCapsicum(
      'akkoma.example',
      clientFilters: [akkomaFilter],
      selfAccountId: me,
    );
    expect(mine.filterMatches, isEmpty);
    final theirs = MastodonStatus.fromJson(json).toCapsicum(
      'akkoma.example',
      clientFilters: [akkomaFilter],
      selfAccountId: other,
    );
    expect(theirs.filterMatches, isNotEmpty, reason: '対照群: 他人から見れば当たる');
  });

  test('通知の投稿も同じ（v1）', () {
    final n = MastodonNotification.fromJson({
      'id': '5',
      'type': 'mention',
      'created_at': '2026-12-12T00:00:00Z',
      'account': account(other),
      'status': statusJson('1', me),
    });
    final converted = n.toCapsicum('mstdn.example', selfAccountId: me);
    expect(converted.post!.filterMatches, isEmpty);
  });
}
