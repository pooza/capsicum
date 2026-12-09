import 'dart:convert';

import 'package:capsicum_backends/capsicum_backends.dart';
import 'package:capsicum_core/capsicum_core.dart';
import 'package:dio/dio.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

/// #1447: Akkoma でアイコン・ヘッダーを消す。
///
/// Akkoma には `DELETE /api/v1/profile/{avatar,header}` が無い（404）。
/// `update_credentials` に空文字の `avatar` / `header` を送ると消える。
class _Recorder implements HttpClientAdapter {
  final requests = <RequestOptions>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(options);
    if (options.method == 'DELETE') return ResponseBody.fromString('{}', 404);
    return ResponseBody.fromString(
      jsonEncode({
        'id': '1',
        'username': 'me',
        'acct': 'me',
        'display_name': '',
        'note': '',
        'avatar': '',
        'header': '',
        'followers_count': 0,
        'following_count': 0,
        'statuses_count': 0,
        'fields': <Object>[],
      }),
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

/// [host] を NodeInfo で [name] として覚えさせる（セッションの復元と同じ経路）。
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

Future<(MastodonAdapter, _Recorder)> _adapter(String host) async {
  final http = _Recorder();
  final adapter = await MastodonAdapter.create(host);
  adapter.client.dio.httpClientAdapter = http;
  return (adapter, http);
}

Map<String, String> _fields(RequestOptions options) => {
  for (final field in (options.data as FormData).fields) field.key: field.value,
};

void main() {
  test('⚠⚠ Akkoma は DELETE を呼ばず、update_credentials に空文字で消す', () async {
    await _remember('akkoma-image.example', 'akkoma');
    final (adapter, http) = await _adapter('akkoma-image.example');

    await adapter.updateProfile(removeAvatar: true, removeHeader: true);

    expect(http.requests.where((r) => r.method == 'DELETE'), isEmpty);
    final resets = http.requests
        .where(
          (r) =>
              r.method == 'PATCH' &&
              r.path.contains('update_credentials') &&
              _fields(r).containsKey('avatar'),
        )
        .toList();
    expect(resets, hasLength(1));
    expect(_fields(resets.single), {'avatar': '', 'header': ''});
  });

  test('ヘッダーだけ消すときは header だけ送る', () async {
    await _remember('akkoma-header.example', 'akkoma');
    final (adapter, http) = await _adapter('akkoma-header.example');

    await adapter.updateProfile(removeHeader: true);

    final last = http.requests.last;
    expect(_fields(last), {'header': ''});
  });

  test('⚠ 本家 Mastodon は従来どおり DELETE で消す', () async {
    await _remember('mastodon-image.example', 'mastodon');
    final (adapter, http) = await _adapter('mastodon-image.example');

    await expectLater(
      adapter.updateProfile(removeAvatar: true),
      throwsA(isA<ProfileUpdatePartialException>()),
      reason: 'この録音は DELETE に 404 を返す',
    );
    expect(
      http.requests.where(
        (r) => r.method == 'DELETE' && r.path.contains('profile/avatar'),
      ),
      hasLength(1),
    );
  });
}
