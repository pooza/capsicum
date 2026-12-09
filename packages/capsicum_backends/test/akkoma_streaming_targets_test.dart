import 'package:capsicum_backends/src/mastodon/streaming.dart';
import 'package:capsicum_core/capsicum_core.dart';
import 'package:test/test.dart';

/// #1441: Akkoma で張れないストリーミングの購読を張らない（再取得で更新する）。
///
/// - 複数タグ（#1277 の「接続後に subscribe」）: Akkoma は `subscribe` を空の引数で
///   組み立てるので `tag` が渡らず、**何も返さない**（接続は生きて見える）
/// - リモートのみ（`public:remote`）: Akkoma では `instance` 引数が必須の別物で、
///   握手が 404 になり再接続を繰り返して止まる
void main() {
  const remote = TimelineTab(TimelineType.remote);

  group('Akkoma', () {
    test('⚠⚠ 複数タグのタグ TL は張らない', () {
      for (final spec in ['?a+b', 'a+b', 'a!b']) {
        final tab = HashtagTab(spec);
        expect(
          mastodonHashtagSubscriptions(tab, akkoma: true),
          isNull,
          reason: spec,
        );
        expect(mastodonCanStream(tab, akkoma: true), isFalse, reason: spec);
      }
    });

    test('⚠⚠ リモートのみは張らない', () {
      expect(mastodonStreamTarget(remote, akkoma: true), isNull);
      expect(mastodonCanStream(remote, akkoma: true), isFalse);
    });

    test('タグ 1 つ・ホーム・ローカル・連合・リストは従来どおり張る', () {
      expect(mastodonStreamTarget(const HashtagTab('a'), akkoma: true), (
        stream: 'hashtag',
        tag: 'a',
        list: null,
      ));
      for (final (type, stream) in [
        (TimelineType.home, 'user'),
        (TimelineType.local, 'public:local'),
        (TimelineType.federated, 'public'),
      ]) {
        expect(
          mastodonStreamTarget(TimelineTab(type), akkoma: true)?.stream,
          stream,
        );
      }
      expect(
        mastodonStreamTarget(const ListTab(id: '1'), akkoma: true)?.list,
        '1',
      );
    });
  });

  group('⚠ 本家 Mastodon は変わらない', () {
    test('複数タグもリモートのみも張る', () {
      expect(mastodonCanStream(const HashtagTab('?a+b')), isTrue);
      expect(mastodonStreamTarget(remote)?.stream, 'public:remote');
    });
  });
}
