import 'dart:convert';
import 'dart:typed_data';

import 'package:capsicum_backends/capsicum_backends.dart';
import 'package:capsicum_core/capsicum_core.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

/// #1455 / #1454: サーバー単位のブロック・ミュートと、更新履歴。
class _Stub implements HttpClientAdapter {
  _Stub(this.respond);

  final Object? Function(RequestOptions options) respond;
  final headers = <String, List<String>>{};
  final requests = <RequestOptions>[];

  Iterable<RequestOptions> to(String path) =>
      requests.where((r) => r.path.endsWith(path));

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(options);
    return ResponseBody.fromString(
      jsonEncode(respond(options)),
      200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
        ...headers,
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  group('Mastodon のドメインブロック', () {
    test('⚠ 続きのカーソルは Link から取り、次の取得へそのまま渡す', () async {
      final stub = _Stub((_) => ['a.example', 'b.example'])
        ..headers['link'] = [
          '<https://mstdn.example/api/v1/domain_blocks?max_id=42>; rel="next"',
        ];
      final adapter = await MastodonAdapter.create('mstdn.example');
      adapter.client.dio.httpClientAdapter = stub;

      final page = await adapter.getBlockedServers();
      expect(page.hosts, ['a.example', 'b.example']);
      expect(page.nextCursor, '42');
      await adapter.getBlockedServers(cursor: page.nextCursor);
      expect(stub.to('/domain_blocks').last.queryParameters['max_id'], '42');
      expect(adapter.serverBlockKind, ServerBlockKind.block);
    });

    test('ブロックは POST、解除は DELETE で、ドメインは本文に載せる', () async {
      final stub = _Stub((_) => <String, dynamic>{});
      final adapter = await MastodonAdapter.create('mstdn.example');
      adapter.client.dio.httpClientAdapter = stub;

      await adapter.blockServer('bad.example');
      await adapter.unblockServer('bad.example');
      final sent = stub.to('/domain_blocks').toList();
      expect(sent.map((r) => r.method), ['POST', 'DELETE']);
      expect(sent.map((r) => r.data), [
        {'domain': 'bad.example'},
        {'domain': 'bad.example'},
      ]);
    });
  });

  group('Misskey のサーバーミュート', () {
    Future<(MisskeyAdapter, _Stub)> build(
      List<String>? muted, {
      bool stateful = false,
    }) async {
      final original = muted;
      var current = muted;
      final stub = _Stub((request) {
        if (stateful && request.path.endsWith('/api/i/update')) {
          current = List<String>.from(
            (request.data as Map)['mutedInstances'] as List,
          );
        }
        return {
          'id': 'me',
          'username': 'pooza',
          'mutedInstances': ?(stateful ? current : original),
        };
      });
      final adapter = await MisskeyAdapter.create('misskey.example');
      adapter.client.dio.httpClientAdapter = stub;
      return (adapter, stub);
    }

    List<Object?> updates(_Stub stub) => [
      for (final r in stub.to('/api/i/update'))
        (r.data as Map)['mutedInstances'],
    ];

    test('⚠⚠ 全置換なので、取り直した一覧に足し引きして送る', () async {
      final (adapter, stub) = await build(['a.example', 'b.example']);
      expect((await adapter.getBlockedServers()).hosts, [
        'a.example',
        'b.example',
      ]);
      await adapter.blockServer('c.example');
      await adapter.unblockServer('a.example');
      expect(updates(stub), [
        ['a.example', 'b.example', 'c.example'],
        ['b.example'],
      ]);
      expect(adapter.serverBlockKind, ServerBlockKind.mute);
    });

    test('⚠⚠ 続けて解除しても、先の解除を巻き戻さない', () async {
      final (adapter, stub) = await build([
        'a.example',
        'b.example',
      ], stateful: true);
      await Future.wait([
        adapter.unblockServer('a.example'),
        adapter.unblockServer('b.example'),
      ]);
      expect(updates(stub).last, isEmpty);
    });

    test('すでに入っている・もう無いなら送らない', () async {
      final (adapter, stub) = await build(['a.example']);
      await adapter.blockServer('a.example');
      await adapter.unblockServer('z.example');
      expect(updates(stub), isEmpty);
    });

    test('⚠⚠ 項目が無い応答では書き込まない（空と読むと残りを全部消す）', () async {
      final (adapter, stub) = await build(null);
      await expectLater(
        adapter.blockServer('c.example'),
        throwsFormatException,
      );
      expect(updates(stub), isEmpty);
    });
  });

  test('normalizeServerHost: URL や acct を貼っても通し、読めないものは弾く', () {
    for (final (input, host) in const [
      (' Example.COM ', 'example.com'),
      ('https://example.com/@user?x=1', 'example.com'),
      ('@user@example.com', 'example.com'),
      ('https://example.com:3000', 'example.com:3000'),
      ('example', null),
      ('', null),
      ('*.example.com', null),
      ('a.example b.example', null),
      ('.example.com', null),
      ('bücher.example', 'xn--bcher-kva.example'),
      ('日本語。jp', 'xn--wgv71a119e.jp'),
      ('ドメイン名例.jp', 'xn--eckwd4c7cu47r2wf.jp'),
      ('MajiでKoiする5秒前.jp', 'xn--majikoi5-783gue6qz075azm5e.jp'),
    ]) {
      expect(normalizeServerHost(input), host, reason: input);
    }
  });

  test('更新履歴は古い順のまま読む (#1454)', () async {
    final stub = _Stub(
      (_) => [
        {
          'content': '<p>最初</p>',
          'spoiler_text': '',
          'sensitive': false,
          'created_at': '2026-12-01T00:00:00.000Z',
          'media_attachments': <Object>[],
          'emojis': <Object>[],
        },
        {
          'content': '<p>直した :blob:</p>',
          'spoiler_text': 'ネタバレ',
          'sensitive': true,
          'created_at': '2026-12-01T01:00:00.000Z',
          'media_attachments': [
            {
              'id': '9',
              'type': 'image',
              'url': 'https://m.example/a.png',
              'description': '説明',
            },
          ],
          'emojis': [
            {'shortcode': 'blob', 'url': 'https://m.example/blob.png'},
          ],
          'poll': {
            'options': [
              {'title': 'はい'},
              {'title': 'いいえ'},
            ],
          },
        },
      ],
    );
    final adapter = await MastodonAdapter.create('mstdn.example');
    adapter.client.dio.httpClientAdapter = stub;

    final revisions = await adapter.getPostRevisions('77');
    expect(stub.requests.single.path, endsWith('/statuses/77/history'));
    expect(revisions.map((r) => r.content), ['<p>最初</p>', '<p>直した :blob:</p>']);
    expect(revisions.first.spoilerText, isNull);
    expect(revisions.last.spoilerText, 'ネタバレ');
    expect(revisions.last.attachments.single.description, '説明');
    expect(revisions.last.pollOptions, ['はい', 'いいえ']);
    expect(revisions.last.emojis['blob'], 'https://m.example/blob.png');
  });
}
