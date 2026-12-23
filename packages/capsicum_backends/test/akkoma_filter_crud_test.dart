import 'dart:async';
import 'dart:convert';

import 'package:capsicum_backends/capsicum_backends.dart';
import 'package:capsicum_backends/src/mastodon/akkoma_filters.dart';
import 'package:capsicum_core/capsicum_core.dart';
import 'package:dio/dio.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

/// #1445: Akkoma の v1 のフィルターを capsicum から作る・変える・消す。
///
/// ⚠ Akkoma は 1 件 1 語・文脈に `account` が無い（送ると 422）・JSON で送る
/// （フォームの `context[]=` では作れなかった・2026-12-09 にステージングで実測）。
void main() {
  group('形の写し', () {
    test('v1 のフィルターを、名前 = 語・キーワード 1 つの形にする', () {
      final f = akkomaFilterToServerFilter(
        parseAkkomaV1Filter({
          'id': 7,
          'phrase': 'ネタバレ',
          'context': ['home', 'public'],
          'whole_word': true,
          'irreversible': true,
          'expires_at': '2026-12-31T00:00:00.000Z',
        })!,
      );
      expect(f.id, '7');
      expect(f.title, 'ネタバレ');
      expect(f.keywords.single.keyword, 'ネタバレ');
      expect(f.keywords.single.wholeWord, isTrue);
      expect(f.action, FilterAction.hide, reason: 'irreversible は「隠す」');
      expect(f.contexts, {FilterContext.home, FilterContext.public});
      expect(f.expiresAt, DateTime.utc(2026, 12, 31));
    });

    test('⚠ 送る JSON: account は送らない・警告は irreversible=false', () {
      final body = akkomaFilterBody(
        const FilterDraft(
          title: 'ネタバレ',
          contexts: {FilterContext.home, FilterContext.account},
          action: FilterAction.warn,
          keywords: [FilterKeyword(keyword: ' ネタバレ ', wholeWord: false)],
          expiry: FilterExpiresIn(Duration(hours: 1)),
        ),
      );
      expect(body, {
        'phrase': 'ネタバレ',
        'context': ['home'],
        'whole_word': false,
        'irreversible': false,
        'expires_in': 3600,
      });
    });

    test('期限: 変えないなら送らない・無期限は null', () {
      expect(
        akkomaFilterBody(
          const FilterDraft(
            title: 'a',
            contexts: {FilterContext.home},
            action: FilterAction.hide,
            keywords: [FilterKeyword(keyword: 'a')],
            expiry: KeepFilterExpiry(),
          ),
        ).containsKey('expires_in'),
        isFalse,
      );
      final none = akkomaFilterBody(
        const FilterDraft(
          title: 'a',
          contexts: {FilterContext.home},
          action: FilterAction.hide,
          keywords: [FilterKeyword(keyword: 'a')],
        ),
      );
      expect(none.containsKey('expires_in'), isTrue);
      expect(none['expires_in'], isNull);
      expect(none['irreversible'], isTrue);
    });
  });

  group('adapter', () {
    Map<String, dynamic> filterJson(String id, String phrase) => {
      'id': id,
      'phrase': phrase,
      'context': ['home'],
      'whole_word': false,
      'irreversible': false,
    };

    test('本家の Mastodon は v2 の形のまま', () async {
      final adapter = await MastodonAdapter.create('mastodon-filters.example');
      expect(adapter.filterShape, FilterShape.mastodonV2);
    });

    test('⚠⚠ Akkoma は v1 で読み・作り・変え・消し、そのたびに当てる分を読み直す', () async {
      await _remember('akkoma-crud.example', 'akkoma');
      final adapter = await MastodonAdapter.create('akkoma-crud.example');
      expect(adapter.filterShape, FilterShape.akkomaV1);
      final routes = _Routes({
        'GET /api/v1/filters': [filterJson('1', 'ネタバレ')],
        'POST /api/v1/filters': filterJson('2', '実況'),
        'PUT /api/v1/filters/2': filterJson('2', '実況中'),
        'DELETE /api/v1/filters/2': <String, Object>{},
      });
      adapter.client.dio.httpClientAdapter = routes;

      final list = await adapter.getFilters();
      expect(list.single.title, 'ネタバレ');

      const draft = FilterDraft(
        title: '実況',
        contexts: {FilterContext.home},
        action: FilterAction.warn,
        keywords: [FilterKeyword(keyword: '実況')],
      );
      final created = await adapter.createFilter(draft);
      expect(created.id, '2');
      final sent = routes.bodies['POST /api/v1/filters'] as Map;
      expect(sent['phrase'], '実況', reason: 'JSON で送る');

      await adapter.updateFilter('2', draft);
      await adapter.deleteFilter('2');

      expect(
        routes.calls.where((c) => c == 'GET /api/v1/filters').length,
        4,
        reason: '一覧 1 回 + 作る・変える・消すのあとに 1 回ずつ読み直す',
      );
      expect(
        routes.calls.where((c) => c.contains('frontend_settings')),
        isEmpty,
        reason: '保存のたびに Web の設定は読み直さない (#1471)',
      );
    });

    group('保存の後の読み直し (#1471)', () {
      const draft = FilterDraft(
        title: '実況',
        contexts: {FilterContext.home},
        action: FilterAction.warn,
        keywords: [FilterKeyword(keyword: '実況')],
      );
      Map<String, dynamic> status(String text) => {
        'id': '1',
        'created_at': '2026-12-24T00:00:00.000Z',
        'content': text,
        'visibility': 'public',
        'favourites_count': 0,
        'reblogs_count': 0,
        'replies_count': 0,
        'account': {
          'id': '1',
          'username': 'u',
          'acct': 'u',
          'display_name': 'u',
          'note': '',
          'avatar': '',
          'header': '',
          'followers_count': 0,
          'following_count': 0,
          'statuses_count': 0,
          'fields': <Object>[],
        },
        'media_attachments': <Object>[],
      };

      Future<(MastodonAdapter, _Routes)> open(String host) async {
        await _remember(host, 'akkoma');
        final adapter = await MastodonAdapter.create(host);
        final routes = _Routes({
          'GET /api/v1/filters': [filterJson('1', 'ネタバレ')],
          'POST /api/v1/filters': filterJson('2', '実況'),
          'PUT /api/v1/filters/2': filterJson('2', '感想'),
          'DELETE /api/v1/filters/2': <String, Object>{},
        });
        adapter.client.dio.httpClientAdapter = routes;
        await adapter.ensureClientFilters();
        return (adapter, routes);
      }

      Future<bool> hits(
        MastodonAdapter adapter,
        _Routes routes,
        String text,
      ) async {
        routes.routes['GET /api/v1/statuses/1'] = status(text);
        final post = await adapter.getPostById('1');
        return post.filterVerdictFor(FilterContext.home) != null;
      }

      test('⚠⚠ 読み直しが失敗しても、保存・変更・削除は手元に効く', () async {
        final (adapter, routes) = await open('akkoma-reload1.example');
        routes.failing.add('GET /api/v1/filters');

        await adapter.createFilter(draft);
        expect(adapter.clientFiltersError, isNotNull, reason: '失敗は残す');
        expect(adapter.appliesClientFilters, isTrue, reason: '印を落とさない');
        expect(await hits(adapter, routes, '実況'), isTrue);
        expect(await hits(adapter, routes, 'ネタバレ'), isTrue, reason: '前の分も残る');

        await adapter.updateFilter('2', draft);
        expect(await hits(adapter, routes, '実況'), isFalse, reason: '置き換わる');
        expect(await hits(adapter, routes, '感想'), isTrue);

        await adapter.deleteFilter('2');
        expect(await hits(adapter, routes, '感想'), isFalse);
      });

      test('⚠⚠ 先に出した読み込みが後から着いても、作成前の一覧に戻らない', () async {
        final (adapter, routes) = await open('akkoma-reload2.example');
        // 自分の取り直しの中の読み込み（古い一覧）を止めておく。
        final gate = routes.hold('GET /api/v1/filters');
        // ⚠ 投稿者とは別の人にする（自分の投稿にはフィルターを当てない）。
        routes.routes['GET /api/v1/accounts/verify_credentials'] = {
          ...status('')['account'] as Map<String, dynamic>,
          'id': '99',
        };
        final old = adapter.getMyself();
        await gate.reached;

        routes.routes['GET /api/v1/filters'] = [
          filterJson('1', 'ネタバレ'),
          filterJson('2', '実況'),
        ];
        await adapter.createFilter(draft);
        gate.release();
        await old;
        expect(await hits(adapter, routes, '実況'), isTrue);
      });
    });
  });
}

class _Routes implements HttpClientAdapter {
  _Routes(this.routes);

  final Map<String, Object> routes;
  final calls = <String>[];
  final bodies = <String, Object?>{};

  /// 500 を返す口。
  final failing = <String>{};
  final _held = <String, _Gate>{};

  /// 次の 1 回だけ、[key] の応答を（いまの中身のまま）止める。
  _Gate hold(String key) => _held[key] = _Gate();

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final key = '${options.method} ${options.path}';
    calls.add(key);
    if (requestStream != null) {
      final bytes = await requestStream.expand((c) => c).toList();
      bodies[key] = jsonDecode(utf8.decode(bytes));
    }
    final body = routes[key];
    final gate = _held.remove(key);
    if (gate != null) {
      gate._reached.complete();
      await gate._released.future;
    }
    if (failing.contains(key)) return ResponseBody.fromString('{}', 500);
    if (body == null) return ResponseBody.fromString('[]', 200);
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

class _Gate {
  final _reached = Completer<void>();
  final _released = Completer<void>();

  Future<void> get reached => _reached.future;
  void release() => _released.complete();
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
