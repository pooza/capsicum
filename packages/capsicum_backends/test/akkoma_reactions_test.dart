import 'dart:convert';

import 'package:capsicum_backends/capsicum_backends.dart';
import 'package:capsicum_backends/src/mastodon/extensions.dart';
import 'package:capsicum_core/capsicum_core.dart';
import 'package:dio/dio.dart';
import 'package:fediverse_objects/fediverse_objects.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

/// #1449: Akkoma の絵文字リアクション一式（見る・付ける / 外す・付けた人・通知）。
Map<String, dynamic> _account(String id) => {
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
  'fields': <Object>[],
};

Map<String, dynamic> _status({List<Object>? reactions}) => {
  'id': '1',
  'created_at': '2026-12-12T00:00:00.000Z',
  'content': '<p>本文</p>',
  'visibility': 'public',
  'favourites_count': 0,
  'reblogs_count': 0,
  'replies_count': 0,
  'account': _account('1'),
  'media_attachments': <Object>[],
  if (reactions != null) 'pleroma': {'emoji_reactions': reactions},
};

void main() {
  group('pleroma.emoji_reactions を読む', () {
    test('Unicode はそのまま、カスタム絵文字は :code: / :code@host: のキーにする', () {
      final r = akkomaReactions({
        'emoji_reactions': [
          {'name': '👍', 'count': 2, 'me': true, 'url': null},
          {
            'name': 'blobcat',
            'count': 1,
            'me': false,
            'url': 'https://akkoma.example/emoji/blobcat.png',
          },
          {
            'name': 'neko@remote.example',
            'count': 3,
            'me': true,
            'url': 'https://remote.example/emoji/neko.png',
          },
        ],
      });
      expect(r.counts, {'👍': 2, ':blobcat:': 1, ':neko@remote.example:': 3});
      expect(r.mine, {'👍', ':neko@remote.example:'}, reason: '⚠ 複数付けられる');
      expect(r.emojis, {
        'blobcat': 'https://akkoma.example/emoji/blobcat.png',
        'neko@remote.example': 'https://remote.example/emoji/neko.png',
      });
    });

    test('形が違うもの・本家の Mastodon（pleroma が無い）は空', () {
      expect(akkomaReactions(null).counts, isEmpty);
      expect(akkomaReactions({'emoji_reactions': 'x'}).counts, isEmpty);
      expect(
        akkomaReactions({
          'emoji_reactions': [
            {'name': '', 'count': 1},
            {'name': '👍', 'count': 0},
            {'name': '👍'},
            3,
          ],
        }).counts,
        isEmpty,
      );
    });

    test('投稿に載る（自分の分は isMyReaction で見られる）', () {
      final post = MastodonStatus.fromJson(
        _status(
          reactions: [
            {'name': '👍', 'count': 1, 'me': false, 'url': null},
            {'name': '🎉', 'count': 1, 'me': true, 'url': null},
          ],
        ),
      ).toCapsicum('akkoma.example');
      expect(post.reactions, {'👍': 1, '🎉': 1});
      expect(post.isMyReaction('🎉'), isTrue);
      expect(post.isMyReaction('👍'), isFalse);
    });

    test('チップのキーを name に戻す', () {
      expect(akkomaReactionName(':blobcat:'), 'blobcat');
      expect(
        akkomaReactionName(':neko@remote.example:'),
        'neko@remote.example',
      );
      expect(akkomaReactionName('👍'), '👍');
    });
  });

  group('通知', () {
    test('pleroma:emoji_reaction はリアクションの通知で、絵文字と画像を持つ', () {
      final n = MastodonNotification.fromJson({
        'id': 'n1',
        'type': 'pleroma:emoji_reaction',
        'created_at': '2026-12-12T00:00:00.000Z',
        'account': _account('2'),
        'status': _status(),
        'emoji': ':blobcat:',
        'emoji_url': 'https://akkoma.example/emoji/blobcat.png',
      }).toCapsicum('akkoma.example');
      expect(n.type, NotificationType.reaction);
      expect(n.reaction, ':blobcat:');
      expect(n.reactionUrl, 'https://akkoma.example/emoji/blobcat.png');
    });

    test('move は引っ越しの通知で、引っ越し先を持つ', () {
      final n = MastodonNotification.fromJson({
        'id': 'n2',
        'type': 'move',
        'created_at': '2026-12-12T00:00:00.000Z',
        'account': _account('2'),
        'target': {..._account('3'), 'acct': 'u3@new.example'},
      }).toCapsicum('akkoma.example');
      expect(n.type, NotificationType.move);
      expect(n.moveTarget?.id, '3');
      expect(n.moveTarget?.host, 'new.example');
    });

    test('プッシュは「リアクション」の分類で絞れる', () {
      expect(pushAlertTypes, contains('pleroma:emoji_reaction'));
      expect(mastodonMutedAlertTypes({PushAlertCategory.reaction}), {
        'pleroma:emoji_reaction',
      });
    });
  });

  group('adapter', () {
    test('⚠⚠ 本家の Mastodon ではリアクションを出さない', () async {
      final adapter = await MastodonAdapter.create('mastodon-react.example');
      expect(adapter.supportsReactions, isFalse);
      expect(reactionSupportOf(adapter), isNull);
      expect(
        adapter.filterableNotificationTypes,
        allOf(
          isNot(contains(NotificationType.reaction)),
          isNot(contains(NotificationType.move)),
        ),
      );
    });

    test('Akkoma では付ける・外すを pleroma の口へ送る', () async {
      await _remember('akkoma-react.example', 'akkoma');
      final adapter = await MastodonAdapter.create('akkoma-react.example');
      final routes = _Routes({});
      adapter.client.dio.httpClientAdapter = routes;
      expect(reactionSupportOf(adapter), same(adapter));
      expect(
        adapter.filterableNotificationTypes,
        contains(NotificationType.reaction),
      );

      await adapter.addReaction('1', ':blobcat:');
      await adapter.removeReaction('1', '👍');
      expect(routes.calls, [
        'PUT /api/v1/pleroma/statuses/1/reactions/${Uri.encodeComponent(':blobcat:')}',
        'DELETE /api/v1/pleroma/statuses/1/reactions/${Uri.encodeComponent('👍')}',
      ]);
    });

    test('付けた人: code で引き、他サーバーの同名の絵文字は外す', () async {
      await _remember('akkoma-reactors.example', 'akkoma');
      final adapter = await MastodonAdapter.create('akkoma-reactors.example');
      final routes = _Routes({
        '/api/v1/pleroma/statuses/1/reactions/blobcat': [
          {
            'name': 'blobcat',
            'count': 1,
            'accounts': [_account('2')],
          },
          {
            'name': 'blobcat@remote.example',
            'count': 1,
            'accounts': [_account('3')],
          },
        ],
      });
      adapter.client.dio.httpClientAdapter = routes;
      final local = await adapter.getReactedBy('1', type: ':blobcat:');
      expect(local.users.map((u) => u.id), ['2']);
      final remote = await adapter.getReactedBy(
        '1',
        type: ':blobcat@remote.example:',
      );
      expect(remote.users.map((u) => u.id), ['3']);
      expect(remote.nextCursor, isNull, reason: 'ページ送りは無い');
    });
  });
}

class _Routes implements HttpClientAdapter {
  _Routes(this.routes);

  final Map<String, Object> routes;
  final calls = <String>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    calls.add('${options.method} ${options.path}');
    final body = routes[options.path] ?? <String, Object>{};
    return ResponseBody.fromString(
      jsonEncode(body),
      200,
      headers: {
        Headers.contentTypeHeader: ['application/json'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

class _MockDio extends Mock implements Dio {}

Response<dynamic> _resp(String path, dynamic data) => Response(
  requestOptions: RequestOptions(path: path),
  statusCode: 200,
  data: data,
);

Future<void> _remember(String host, String name) async {
  final dio = _MockDio();
  final wellKnown = 'https://$host/.well-known/nodeinfo';
  final info = 'https://$host/nodeinfo/2.0';
  when(() => dio.get<dynamic>(wellKnown)).thenAnswer(
    (_) async => _resp(wellKnown, {
      'links': [
        {
          'rel': 'http://nodeinfo.diaspora.software/ns/schema/2.0',
          'href': info,
        },
      ],
    }),
  );
  when(() => dio.get<dynamic>(info)).thenAnswer(
    (_) async => _resp(info, {
      'software': {'name': name, 'version': '3.20.1'},
    }),
  );
  await probeInstance(dio, host);
}
