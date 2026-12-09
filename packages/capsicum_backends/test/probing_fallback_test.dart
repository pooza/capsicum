import 'dart:io' show HandshakeException;

import 'package:capsicum_backends/capsicum_backends.dart';
import 'package:dio/dio.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

class _MockDio extends Mock implements Dio {}

Response<dynamic> _resp(String path, int status, dynamic data) => Response(
  requestOptions: RequestOptions(path: path),
  statusCode: status,
  data: data,
);

DioException _err(
  String path, {
  required DioExceptionType type,
  Response<dynamic>? response,
}) => DioException(
  requestOptions: RequestOptions(path: path),
  type: type,
  response: response,
);

const _host = 'fork.example';
const _nodeInfoUrl = 'https://$_host/.well-known/nodeinfo';
const _metaUrl = 'https://$_host/api/meta';
const _instanceUrl = 'https://$_host/api/v1/instance';

/// NodeInfo を 404（未提供）にして必ずフォールバックへ落とす。
void _stubNodeInfoMissing(_MockDio dio) {
  when(() => dio.get<dynamic>(_nodeInfoUrl)).thenThrow(
    _err(
      _nodeInfoUrl,
      type: DioExceptionType.badResponse,
      response: _resp(_nodeInfoUrl, 404, null),
    ),
  );
}

void main() {
  setUpAll(() {
    registerFallbackValue(<String, dynamic>{});
  });

  late _MockDio dio;

  setUp(() {
    dio = _MockDio();
  });

  test('NodeInfo 空振り時に Misskey /api/meta で判定する (#723)', () async {
    _stubNodeInfoMissing(dio);
    when(
      () => dio.post<dynamic>(_metaUrl, data: any(named: 'data')),
    ).thenAnswer((_) async => _resp(_metaUrl, 200, {'version': '2025.4.1'}));

    final result = await probeInstance(dio, _host);

    expect(result, isNotNull);
    expect(result!.type, BackendType.misskey);
    expect(result.softwareVersion, '2025.4.1');
    // 本家名は取れていないので softwareName は null（latest 追従ゲートを点けない）。
    expect(result.softwareName, isNull);
    // Mastodon エンドポイントは Misskey がヒットした時点で叩かない。
    verifyNever(() => dio.get<dynamic>(_instanceUrl));
  });

  test('Misskey 非該当時は Mastodon /api/v1/instance で判定する (#723)', () async {
    _stubNodeInfoMissing(dio);
    // Misskey ではない → /api/meta は 404。
    when(() => dio.post<dynamic>(_metaUrl, data: any(named: 'data'))).thenThrow(
      _err(
        _metaUrl,
        type: DioExceptionType.badResponse,
        response: _resp(_metaUrl, 404, null),
      ),
    );
    when(
      () => dio.get<dynamic>(_instanceUrl),
    ).thenAnswer((_) async => _resp(_instanceUrl, 200, {'version': '4.3.1'}));

    final result = await probeInstance(dio, _host);

    expect(result, isNotNull);
    expect(result!.type, BackendType.mastodon);
    expect(result.softwareVersion, '4.3.1');
    expect(result.softwareName, isNull);
  });

  test('応答はあるが両エンドポイント非該当なら null（未対応）', () async {
    _stubNodeInfoMissing(dio);
    when(() => dio.post<dynamic>(_metaUrl, data: any(named: 'data'))).thenThrow(
      _err(
        _metaUrl,
        type: DioExceptionType.badResponse,
        response: _resp(_metaUrl, 404, null),
      ),
    );
    when(() => dio.get<dynamic>(_instanceUrl)).thenThrow(
      _err(
        _instanceUrl,
        type: DioExceptionType.badResponse,
        response: _resp(_instanceUrl, 404, null),
      ),
    );

    final result = await probeInstance(dio, _host);
    expect(result, isNull);
  });

  test('全経路が到達不能なら例外を投げる（接続失敗を surface）', () async {
    when(
      () => dio.get<dynamic>(_nodeInfoUrl),
    ).thenThrow(_err(_nodeInfoUrl, type: DioExceptionType.connectionError));
    when(
      () => dio.post<dynamic>(_metaUrl, data: any(named: 'data')),
    ).thenThrow(_err(_metaUrl, type: DioExceptionType.connectionError));
    when(
      () => dio.get<dynamic>(_instanceUrl),
    ).thenThrow(_err(_instanceUrl, type: DioExceptionType.connectionError));

    expect(() => probeInstance(dio, _host), throwsA(isA<Exception>()));
  });

  test('到達不能のときは元の DioException を投げ直す（中身を捨てない・#1298）', () async {
    // 入れたばかりの Windows で TLS が落ちる形。原因（HandshakeException）が
    // 画面の文言と Sentry まで届くこと。
    const cause = HandshakeException('CERTIFICATE_VERIFY_FAILED');
    DioException tls(String path) => DioException(
      requestOptions: RequestOptions(path: path),
      type: DioExceptionType.connectionError,
      error: cause,
    );
    when(() => dio.get<dynamic>(_nodeInfoUrl)).thenThrow(tls(_nodeInfoUrl));
    when(
      () => dio.post<dynamic>(_metaUrl, data: any(named: 'data')),
    ).thenThrow(tls(_metaUrl));
    when(() => dio.get<dynamic>(_instanceUrl)).thenThrow(tls(_instanceUrl));

    await expectLater(
      probeInstance(dio, _host),
      throwsA(
        isA<DioException>()
            .having((e) => e.type, 'type', DioExceptionType.connectionError)
            .having((e) => e.error, 'error', same(cause)),
      ),
    );
  });

  test('TLS 証明書エラーも到達不能として例外を投げる（未対応と誤判定しない）', () async {
    when(
      () => dio.get<dynamic>(_nodeInfoUrl),
    ).thenThrow(_err(_nodeInfoUrl, type: DioExceptionType.badCertificate));
    when(
      () => dio.post<dynamic>(_metaUrl, data: any(named: 'data')),
    ).thenThrow(_err(_metaUrl, type: DioExceptionType.badCertificate));
    when(
      () => dio.get<dynamic>(_instanceUrl),
    ).thenThrow(_err(_instanceUrl, type: DioExceptionType.badCertificate));

    expect(() => probeInstance(dio, _host), throwsA(isA<Exception>()));
  });

  group('#1438 NodeInfo が読めなくても Akkoma 系を覚える', () {
    test(
      '⚠ /api/v1/instance の版から Akkoma を覚える（softwareName は null のまま）',
      () async {
        const host = 'akkoma-fallback.example';
        const nodeInfo = 'https://$host/.well-known/nodeinfo';
        const meta = 'https://$host/api/meta';
        const instance = 'https://$host/api/v1/instance';
        when(() => dio.get<dynamic>(nodeInfo)).thenThrow(
          _err(
            nodeInfo,
            type: DioExceptionType.badResponse,
            response: _resp(nodeInfo, 404, null),
          ),
        );
        when(() => dio.post<dynamic>(meta, data: any(named: 'data'))).thenThrow(
          _err(
            meta,
            type: DioExceptionType.badResponse,
            response: _resp(meta, 404, null),
          ),
        );
        when(() => dio.get<dynamic>(instance)).thenAnswer(
          (_) async => _resp(instance, 200, {
            'version': '2.7.2 (compatible; Akkoma 3.15.2)',
          }),
        );

        expect(knownSoftwareName(host), isNull, reason: '前提: まだ覚えていない');
        final result = await probeInstance(dio, host);

        expect(result!.type, BackendType.mastodon);
        expect(result.softwareName, isNull);
        expect(knownSoftwareName(host), 'akkoma');
        expect(isAkkomaFamily(knownSoftwareName(host)), isTrue);
      },
    );

    // ⚠⚠ v2.17 のリリース前レビュー: NodeInfo が 200 で JSON でないもの・形の
    // 違うものを返すと、例外が probeInstance の外まで抜けて上の代わりの判別まで
    // 届かなかった。
    for (final (name, body) in [
      ('200 で HTML（メンテナンス画面など）', '<html><body>メンテナンス中</body></html>'),
      (
        'links の中身が想定の型でない',
        {
          'links': [
            {
              'rel': 'http://nodeinfo.diaspora.software/ns/schema/2.0',
              'href': 1,
            },
          ],
        },
      ),
    ]) {
      test('⚠ NodeInfo が $name でも、/api/v1/instance の版から Akkoma を覚える', () async {
        final host = 'akkoma-broken-nodeinfo-${name.hashCode}.example';
        final nodeInfo = 'https://$host/.well-known/nodeinfo';
        final meta = 'https://$host/api/meta';
        final instance = 'https://$host/api/v1/instance';
        when(
          () => dio.get<dynamic>(nodeInfo),
        ).thenAnswer((_) async => _resp(nodeInfo, 200, body));
        when(() => dio.post<dynamic>(meta, data: any(named: 'data'))).thenThrow(
          _err(
            meta,
            type: DioExceptionType.badResponse,
            response: _resp(meta, 404, null),
          ),
        );
        when(() => dio.get<dynamic>(instance)).thenAnswer(
          (_) async => _resp(instance, 200, {
            'version': '2.7.2 (compatible; Akkoma 3.15.2)',
          }),
        );

        final result = await probeInstance(dio, host);

        expect(result!.type, BackendType.mastodon);
        expect(knownSoftwareName(host), 'akkoma');
      });
    }

    test('Mastodon の版では覚えない', () async {
      // 上の 'Misskey 非該当時は…' と同じ経路（版は 4.3.1）。
      _stubNodeInfoMissing(dio);
      when(
        () => dio.post<dynamic>(_metaUrl, data: any(named: 'data')),
      ).thenThrow(
        _err(
          _metaUrl,
          type: DioExceptionType.badResponse,
          response: _resp(_metaUrl, 404, null),
        ),
      );
      when(
        () => dio.get<dynamic>(_instanceUrl),
      ).thenAnswer((_) async => _resp(_instanceUrl, 200, {'version': '4.3.1'}));

      await probeInstance(dio, _host);

      expect(knownSoftwareName(_host), isNull);
    });

    test('akkomaFamilyFromInstanceVersion の読み分け', () {
      expect(
        akkomaFamilyFromInstanceVersion('2.7.2 (compatible; Akkoma 3.15.2)'),
        'akkoma',
      );
      expect(
        akkomaFamilyFromInstanceVersion('2.7.2 (compatible; Pleroma 2.9.1)'),
        'pleroma',
      );
      expect(akkomaFamilyFromInstanceVersion('4.7.6'), isNull);
      expect(akkomaFamilyFromInstanceVersion('5.0.0+bshockdon'), isNull);
      expect(akkomaFamilyFromInstanceVersion(null), isNull);
      // 名前の一部に含むだけのものには当てない。
      expect(
        akkomaFamilyFromInstanceVersion('4.3.1 (compatible; Akkomania 1.0)'),
        isNull,
      );
    });
  });
}
