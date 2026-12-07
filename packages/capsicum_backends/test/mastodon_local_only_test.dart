import 'package:capsicum_backends/capsicum_backends.dart';
import 'package:capsicum_backends/src/mastodon/extensions.dart';
import 'package:capsicum_core/capsicum_core.dart';
import 'package:dio/dio.dart';
import 'package:fediverse_objects/fediverse_objects.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

/// #1440: Akkoma の公開範囲「ローカルのみ」（`visibility=local`）。
///
/// ⚠⚠ #1440 より前は `local` を知らず、**ただの公開**として読んでいた。ローカルの
/// みの投稿への返信・再編集・既定の投稿が `public` で連合に出ていた。
class _CapturingAdapter implements HttpClientAdapter {
  Map<String, dynamic>? lastBody;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    lastBody = options.data as Map<String, dynamic>?;
    return ResponseBody.fromString(
      '{"id":"1","created_at":"2026-12-07T00:00:00.000Z","content":"",'
      '"account":{"id":"1","username":"u","acct":"u","display_name":"u",'
      '"note":"","avatar":"","header":"","followers_count":0,'
      '"following_count":0,"statuses_count":0,"fields":[]},'
      '"visibility":"local","media_attachments":[],"mentions":[],"tags":[],'
      '"emojis":[]}',
      200,
      headers: {
        'content-type': ['application/json'],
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

Future<(MastodonAdapter, _CapturingAdapter)> _adapter(String host) async {
  final http = _CapturingAdapter();
  final adapter = await MastodonAdapter.create(host);
  adapter.client.dio.httpClientAdapter = http;
  await adapter.applySecrets(null, const UserSecret(accessToken: 't'));
  return (adapter, http);
}

const _localDraft = PostDraft(
  content: 'やあ',
  scope: PostScope.public,
  localOnly: true,
);

void main() {
  group('受け取り', () {
    test('⚠⚠ local は「公開 + ローカルのみ」（ただの公開にしない）', () {
      expect(mastodonScopeFromVisibility('local'), PostScope.public);
      expect(mastodonVisibilityIsLocalOnly('local'), isTrue);
      for (final v in ['public', 'unlisted', 'private', 'direct', null]) {
        expect(mastodonVisibilityIsLocalOnly(v), isFalse, reason: '$v');
      }
      expect(mastodonScopeFromVisibility('private'), PostScope.followersOnly);
      expect(mastodonScopeFromVisibility('nonsense'), isNull);
    });

    test('投稿の local を Post.localOnly にする', () {
      final status = MastodonStatus.fromJson({
        'id': '1',
        'created_at': '2026-12-07T00:00:00.000Z',
        'content': '',
        'visibility': 'local',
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
        'mentions': <Object>[],
        'tags': <Object>[],
        'emojis': <Object>[],
      });
      final post = status.toCapsicum('akkoma.example');
      expect(post.scope, PostScope.public);
      expect(post.localOnly, isTrue);
    });

    test('⚠⚠ 既定の local を defaultLocalOnly にする（保存し直しで公開へ書き換えないため）', () {
      final user = MastodonAccount.fromJson({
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
        'source': {'privacy': 'local'},
      }).toCapsicum('akkoma.example');
      expect(user.defaultScope, PostScope.public);
      expect(user.defaultLocalOnly, isTrue);
    });
  });

  group('送る', () {
    test('mastodonVisibilityToSend: local は公開とだけ組み合わさる', () {
      expect(
        mastodonVisibilityToSend(PostScope.public, localOnly: true),
        'local',
      );
      expect(mastodonVisibilityToSend(PostScope.public), 'public');
      expect(
        mastodonVisibilityToSend(PostScope.followersOnly, localOnly: true),
        'private',
      );
    });

    test('⚠⚠ Akkoma ではローカルのみを visibility=local で送る', () async {
      await _remember('akkoma-local.example', 'akkoma');
      final (adapter, http) = await _adapter('akkoma-local.example');

      expect(adapter.supportsLocalOnlyPosts, isTrue);
      expect(adapter.localOnlyAllowedWith(PostScope.public), isTrue);
      expect(adapter.localOnlyAllowedWith(PostScope.followersOnly), isFalse);
      await adapter.postStatus(_localDraft);
      expect(http.lastBody!['visibility'], 'local');
    });

    test('⚠⚠ 本家 Mastodon には local を送らない（422 になる）', () async {
      await _remember('mastodon-local.example', 'mastodon');
      final (adapter, http) = await _adapter('mastodon-local.example');

      expect(adapter.supportsLocalOnlyPosts, isFalse);
      await adapter.postStatus(_localDraft);
      expect(http.lastBody!['visibility'], 'public');
    });

    test('⚠ 投稿の既定の「閲覧注意」「言語」は Akkoma では保存できない（#1443）', () async {
      await _remember('akkoma-defaults.example', 'akkoma');
      await _remember('mastodon-defaults.example', 'mastodon');
      final (akkoma, _) = await _adapter('akkoma-defaults.example');
      final (mastodon, _) = await _adapter('mastodon-defaults.example');

      expect(akkoma.supportsDefaultSensitive, isFalse);
      expect(akkoma.supportsDefaultLanguage, isFalse);
      expect(mastodon.supportsDefaultSensitive, isTrue);
      expect(mastodon.supportsDefaultLanguage, isTrue);
    });

    test('⚠ 名前が読めていないサーバーも Mastodon として扱う（出さない側）', () async {
      final (adapter, _) = await _adapter('never-probed-local.example');
      expect(adapter.supportsLocalOnlyPosts, isFalse);
    });
  });
}
