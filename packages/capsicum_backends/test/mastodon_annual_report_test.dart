import 'dart:convert';

import 'package:capsicum_backends/capsicum_backends.dart';
import 'package:capsicum_core/capsicum_core.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

/// #1467: 年間まとめ（Wrapstodon）の口。パスごとに決めた応答を返す。
class _RouteAdapter implements HttpClientAdapter {
  _RouteAdapter(this.routes);

  /// `METHOD path` → (status, body)。
  final Map<String, (int, Object?)> routes;
  final calls = <String>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final key = '${options.method} ${options.path}';
    calls.add(key);
    final (status, body) = routes[key] ?? (404, {'error': 'Not Found'});
    return ResponseBody.fromString(
      body == null ? '' : jsonEncode(body),
      status,
      headers: {
        Headers.contentTypeHeader: ['application/json'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

Future<(MastodonAdapter, _RouteAdapter)> _adapter(
  Map<String, (int, Object?)> routes,
) async {
  final adapter = await MastodonAdapter.create('mstdn.example');
  final http = _RouteAdapter(routes);
  adapter.client.dio.httpClientAdapter = http;
  return (adapter, http);
}

void main() {
  test('Mastodon のアダプターは年間まとめの口を持つ', () async {
    final adapter = await MastodonAdapter.create('mstdn.example');
    expect(adapter, isA<AnnualReportSupport>());
  });

  group('getAnnualReportState', () {
    for (final (raw, expected) in [
      ('available', AnnualReportState.available),
      ('eligible', AnnualReportState.eligible),
      ('generating', AnnualReportState.generating),
      ('ineligible', AnnualReportState.ineligible),
    ]) {
      test('$raw を写す', () async {
        final (adapter, http) = await _adapter({
          'GET /api/v1/annual_reports/2026/state': (200, {'state': raw}),
        });
        expect(await adapter.getAnnualReportState(2026), expected);
        expect(http.calls, ['GET /api/v1/annual_reports/2026/state']);
      });
    }

    test('知らない値は null（出さない側）', () async {
      final (adapter, _) = await _adapter({
        'GET /api/v1/annual_reports/2026/state': (200, {'state': 'future'}),
      });
      expect(await adapter.getAnnualReportState(2026), isNull);
    });

    // 古い Mastodon・Akkoma には口が無い。⚠ 例外にすると、ドロワーを組むたびに
    // 失敗として扱われる。
    test('⚠ 404 は null（口が無い）', () async {
      final (adapter, _) = await _adapter({});
      expect(await adapter.getAnnualReportState(2026), isNull);
    });

    test('⚠ 5xx は一時的な失敗なので投げる', () async {
      final (adapter, _) = await _adapter({
        'GET /api/v1/annual_reports/2026/state': (503, {'error': 'x'}),
      });
      await expectLater(
        adapter.getAnnualReportState(2026),
        throwsA(isA<DioException>()),
      );
    });
  });

  test('generate は POST を打つ', () async {
    final (adapter, http) = await _adapter({
      'POST /api/v1/annual_reports/2026/generate': (202, null),
    });
    await adapter.generateAnnualReport(2026);
    expect(http.calls, ['POST /api/v1/annual_reports/2026/generate']);
  });

  group('getAnnualReportShareUrl', () {
    test('その年のまとめの share_url を返す', () async {
      final (adapter, _) = await _adapter({
        'GET /api/v1/annual_reports/2026': (
          200,
          {
            'annual_reports': [
              {
                'year': 2026,
                'share_url':
                    'https://mstdn.example/@me/wrapstodon/2026/0123456789abcdef',
              },
            ],
            'accounts': <Object>[],
            'statuses': <Object>[],
          },
        ),
      });
      expect(
        await adapter.getAnnualReportShareUrl(2026),
        Uri.parse('https://mstdn.example/@me/wrapstodon/2026/0123456789abcdef'),
      );
    });

    test('share_url が無ければ null', () async {
      final (adapter, _) = await _adapter({
        'GET /api/v1/annual_reports/2026': (
          200,
          {
            'annual_reports': [
              {'year': 2026, 'share_url': null},
            ],
          },
        ),
      });
      expect(await adapter.getAnnualReportShareUrl(2026), isNull);
    });

    test('ほかの年のまとめは拾わない', () async {
      final (adapter, _) = await _adapter({
        'GET /api/v1/annual_reports/2026': (
          200,
          {
            'annual_reports': [
              {'year': 2025, 'share_url': 'https://mstdn.example/x'},
            ],
          },
        ),
      });
      expect(await adapter.getAnnualReportShareUrl(2026), isNull);
    });
  });
}
