import 'dart:convert';

import 'package:capsicum_backends/capsicum_backends.dart';
import 'package:capsicum_backends/src/mastodon/akkoma_filters.dart';
import 'package:capsicum_backends/src/mastodon/extensions.dart';
import 'package:capsicum_core/capsicum_core.dart';
import 'package:dio/dio.dart';
import 'package:fediverse_objects/fediverse_objects.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

/// #1444: Akkoma の v1 フィルターを読み込んで、端末で本文と照らす。
///
/// ⚠⚠ Akkoma はサーバーが当てない（投稿に `filtered` を返さない）。capsicum は
/// v2 の `filtered` だけを見ていたので、作ってあるフィルターが黙って効いて
/// いなかった。
final _now = DateTime.utc(2026, 12, 7);

AkkomaV1Filter _filter(
  String phrase, {
  bool wholeWord = false,
  bool irreversible = false,
  DateTime? expiresAt,
}) => AkkomaV1Filter(
  phrase: phrase,
  contexts: const {FilterContext.home},
  wholeWord: wholeWord,
  irreversible: irreversible,
  expiresAt: expiresAt,
);

List<FilterMatch> _matches(
  String html,
  List<AkkomaV1Filter> filters, {
  String? cw,
}) => akkomaFilterMatches(
  content: html,
  spoilerText: cw,
  filters: filters,
  now: _now,
);

/// ログインしている自分。⚠ 投稿の作者（id 1）と別の id にする。同じだと自分の
/// 投稿になり、フィルターが当たらない（#1463）。
Map<String, dynamic> _me() => {
  ...(_status('')['account'] as Map<String, dynamic>),
  'id': '99',
};

Map<String, dynamic> _status(String content, {Map<String, dynamic>? reblog}) =>
    {
      'id': '1',
      'created_at': '2026-12-07T00:00:00.000Z',
      'content': content,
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
      'reblog': ?reblog,
    };

void main() {
  group('照らし方', () {
    test('本文の語に当たり、大文字小文字は区別しない', () {
      expect(
        _matches('<p>今日は Spoiler 回</p>', [_filter('spoiler')]),
        hasLength(1),
      );
      expect(_matches('<p>なにもない</p>', [_filter('spoiler')]), isEmpty);
    });

    test('⚠⚠ 日本語は「単語単位」でも当たる（境界を求めると何にも当たらない）', () {
      expect(
        _matches('<p>ネタバレ注意</p>', [_filter('ネタバレ', wholeWord: true)]),
        hasLength(1),
      );
    });

    test('英数字の「単語単位」は語の途中に当てない', () {
      final f = _filter('cat', wholeWord: true);
      expect(_matches('<p>a cat here</p>', [f]), hasLength(1));
      expect(_matches('<p>concatenate</p>', [f]), isEmpty);
      expect(
        _matches('<p>concatenate</p>', [_filter('cat')]),
        hasLength(1),
        reason: '単語単位でなければ途中にも当たる',
      );
    });

    test('タグと文字参照を落としてから照らす・CW も見る', () {
      expect(_matches('<p>a &amp; b</p>', [_filter('a & b')]), hasLength(1));
      // #1461: 数値参照と &nbsp; も戻す。
      expect(_matches('<p>&#12493;タ</p>', [_filter('ネタ')]), hasLength(1));
      expect(_matches('<p>a&nbsp;b</p>', [_filter('a b')]), hasLength(1));
      expect(
        _matches('<p>本文</p>', [_filter('ネタバレ')], cw: 'ネタバレあり'),
        hasLength(1),
      );
      expect(
        _matches('<a href="https://x/ネタバレ">link</a>', [_filter('ネタバレ')]),
        isEmpty,
        reason: 'タグの属性には当てない',
      );
    });

    test('期限切れは当てない・irreversible は「隠す」・ほかは「警告」', () {
      expect(
        _matches('<p>x</p>', [
          _filter('x', expiresAt: DateTime.utc(2026, 12, 1)),
        ]),
        isEmpty,
      );
      expect(
        _matches('<p>x</p>', [_filter('x', irreversible: true)]).single.action,
        FilterAction.hide,
      );
      final warn = _matches('<p>x</p>', [_filter('x')]).single;
      expect(warn.action, FilterAction.warn);
      expect(warn.title, 'x');
      expect(warn.contexts, {FilterContext.home});
    });
  });

  group('読み込み', () {
    test('v1 の 1 件を読む・形が違うものは捨てる', () {
      final f = parseAkkomaV1Filter({
        'id': '1',
        'phrase': 'ネタバレ',
        'context': ['home', 'public', 'unknown'],
        'whole_word': true,
        'irreversible': false,
        'expires_at': '2026-12-31T00:00:00.000Z',
      })!;
      expect(f.phrase, 'ネタバレ');
      expect(f.contexts, {FilterContext.home, FilterContext.public});
      expect(f.wholeWord, isTrue);
      expect(f.expiresAt, DateTime.utc(2026, 12, 31));
      expect(parseAkkomaV1Filter({'phrase': ''}), isNull);
      expect(
        parseAkkomaV1Filter({'phrase': 'x', 'context': <Object>[]}),
        isNull,
      );
      expect(parseAkkomaV1Filter('x'), isNull);
    });
  });

  group('投稿へ付ける', () {
    test('⚠⚠ 当たった投稿に filterMatches が付き、画面の判定で「警告」になる', () {
      final post = MastodonStatus.fromJson(
        _status('<p>ネタバレ注意</p>'),
      ).toCapsicum('akkoma.example', clientFilters: [_filter('ネタバレ')]);
      expect(
        post.filterVerdictFor(FilterContext.home)?.action,
        FilterAction.warn,
      );
      expect(post.filterVerdictFor(FilterContext.thread), isNull);
    });

    test('⚠ ブーストの外側は中身で照らす（一覧から落とす判定は外側を見る）', () {
      final post =
          MastodonStatus.fromJson(
            _status('', reblog: _status('<p>ネタバレ</p>')),
          ).toCapsicum(
            'akkoma.example',
            clientFilters: [_filter('ネタバレ', irreversible: true)],
          );
      expect(post.isHiddenIn(FilterContext.home), isTrue);
      expect(post.reblog!.isHiddenIn(FilterContext.home), isTrue);
    });
  });

  test('⚠⚠ Akkoma の adapter は自分を読むときにフィルターを読み込み、投稿に当てる', () async {
    await _remember('akkoma-filters.example', 'akkoma');
    final adapter = await MastodonAdapter.create('akkoma-filters.example');
    adapter.client.dio.httpClientAdapter = _Routes({
      '/api/v1/accounts/verify_credentials': _me(),
      '/api/v1/filters': [
        {
          'id': '1',
          'phrase': 'ネタバレ',
          'context': ['home'],
          'whole_word': false,
          'irreversible': false,
        },
      ],
      '/api/v1/statuses/1': _status('<p>ネタバレ注意</p>'),
    });

    await adapter.getMyself();
    final post = await adapter.getPostById('1');
    expect(
      post.filterVerdictFor(FilterContext.home)?.action,
      FilterAction.warn,
    );
  });

  // ⚠⚠ v2.17 のリリース前レビュー 🔴: 起動時の復元は getMyself と判別（probe）を
  // 並列に走らせる。getMyself が先に返ると Akkoma と分からずに読み込みを抜け、
  // その起動のあいだフィルターが効かなかった。
  group('判別より先に自分を読んだとき（起動時の復元）', () {
    Map<String, Object> routes() => {
      '/api/v1/accounts/verify_credentials': _me(),
      '/api/v1/filters': [
        {
          'id': '1',
          'phrase': 'ネタバレ',
          'context': ['home', 'thread'],
          'whole_word': false,
          'irreversible': false,
        },
      ],
      '/api/v1/statuses/1': _status('<p>ネタバレ注意</p>'),
      '/api/v1/statuses/1/context': {'ancestors': [], 'descendants': []},
      '/api/v1/accounts/1/statuses': [_status('<p>ネタバレ注意</p>')],
    };

    test('前提: 判別の前の getMyself では読まない', () async {
      final adapter = await MastodonAdapter.create('akkoma-race-a.example');
      adapter.client.dio.httpClientAdapter = _Routes(routes());
      await adapter.getMyself();
      final post = await adapter.getPostById('1');
      expect(post.filterVerdictFor(FilterContext.home), isNull);
    });

    test('⚠⚠ 判別のあとの ensureClientFilters で読み、投稿に当てる', () async {
      const host = 'akkoma-race-b.example';
      final adapter = await MastodonAdapter.create(host);
      adapter.client.dio.httpClientAdapter = _Routes(routes());
      await adapter.getMyself();
      await _remember(host, 'akkoma');
      await adapter.ensureClientFilters();
      expect(adapter.clientFiltersError, isNull);
      final post = await adapter.getPostById('1');
      expect(
        post.filterVerdictFor(FilterContext.home)?.action,
        FilterAction.warn,
      );
    });

    test('読み込みに失敗したら、呼ぶ側が記録できるよう例外を残す', () async {
      const host = 'akkoma-race-c.example';
      await _remember(host, 'akkoma');
      final adapter = await MastodonAdapter.create(host);
      final r = routes()..remove('/api/v1/filters');
      adapter.client.dio.httpClientAdapter = _Routes(r);
      await adapter.ensureClientFilters();
      expect(adapter.clientFiltersError, isNotNull);
    });
  });

  // ⚠ Codex P2 / 規約の観点: 変換で clientFilters の渡し漏れがあった。
  test('⚠ スレッドの対象・ピン留めの投稿にもフィルターを当てる', () async {
    const host = 'akkoma-filters-paths.example';
    await _remember(host, 'akkoma');
    final adapter = await MastodonAdapter.create(host);
    adapter.client.dio.httpClientAdapter = _Routes({
      '/api/v1/accounts/verify_credentials': _me(),
      '/api/v1/filters': [
        {
          'id': '1',
          'phrase': 'ネタバレ',
          'context': ['home', 'thread', 'account'],
          'whole_word': false,
          'irreversible': false,
        },
      ],
      '/api/v1/statuses/1': _status('<p>ネタバレ注意</p>'),
      '/api/v1/statuses/1/context': {'ancestors': [], 'descendants': []},
      '/api/v1/accounts/1/statuses': [_status('<p>ネタバレ注意</p>')],
    });
    await adapter.getMyself();

    final thread = await adapter.getThread('1');
    expect(thread.single.filterVerdictFor(FilterContext.thread), isNotNull);

    final pinned = await adapter.getPinnedPosts('1');
    expect(pinned.single.filterVerdictFor(FilterContext.account), isNotNull);

    final reposted = adapter.parseRepostedPost(_status('<p>ネタバレ注意</p>'));
    expect(reposted!.filterVerdictFor(FilterContext.home), isNotNull);
  });

  // ⚠⚠ v2.17 のリリース前レビュー: 判別に失敗した起動でも、既定の `local` を
  // 受け取ったら Akkoma 系と読む（落とすと既定の「ローカルのみ」が連合に出る）。
  group('既定の公開範囲 local で Akkoma 系と読む', () {
    Map<String, dynamic> me(String privacy) => {
      ...(_status('')['account'] as Map<String, dynamic>),
      'source': {'privacy': privacy, 'note': '', 'fields': []},
    };

    test('⚠⚠ 判別できていなくても、既定が local ならローカルのみを送れる', () async {
      final adapter = await MastodonAdapter.create('akkoma-undetected.example');
      adapter.client.dio.httpClientAdapter = _Routes({
        '/api/v1/accounts/verify_credentials': me('local'),
      });
      expect(adapter.supportsLocalOnlyPosts, isFalse, reason: '前提');
      final user = await adapter.getMyself();
      expect(user.defaultLocalOnly, isTrue);
      expect(adapter.supportsLocalOnlyPosts, isTrue);
    });

    test('既定が public なら、判別できていない host を Akkoma と読まない', () async {
      final adapter = await MastodonAdapter.create('mastodon-plain.example');
      adapter.client.dio.httpClientAdapter = _Routes({
        '/api/v1/accounts/verify_credentials': me('public'),
      });
      await adapter.getMyself();
      expect(adapter.supportsLocalOnlyPosts, isFalse);
    });
  });

  // #1462: akkoma-fe の設定の「単語フィルタ」（`muteWords`）も読んで当てる。
  group('単語フィルタ（#1462）', () {
    List<AkkomaV1Filter> words(List<Object?> list, {bool hide = false}) =>
        parseAkkomaMuteWords({
          'settings': {'muteWords': list, 'hideFilteredStatuses': hide},
          'version': 1,
        });

    List<FilterMatch> match(
      String html,
      List<AkkomaV1Filter> filters, {
      String? cw,
      List<String> descriptions = const [],
    }) => akkomaFilterMatches(
      content: html,
      spoilerText: cw,
      descriptions: descriptions,
      filters: filters,
      now: _now,
    );

    test('形が違えば空（API の約束が無い）', () {
      expect(parseAkkomaMuteWords(null), isEmpty);
      expect(parseAkkomaMuteWords({'settings': 'x'}), isEmpty);
      // ⚠ settings はあるのに配列でないのは、保存の形が変わった合図 (#1471)。
      expect(
        () => parseAkkomaMuteWords({
          'settings': {'muteWords': 'ネタバレ'},
        }),
        throwsA(isA<AkkomaMuteWordsFormatException>()),
      );
      expect(words(['', '  ', 3, null]), isEmpty);
    });

    test('⚠ u フラグありでは読めない正規表現も、akkoma-fe と同じく当てる (#1473)', () {
      final m = match('<p>foo-bar の話</p>', words([r'/foo\-bar/']));
      expect(m.single.webMuteWord, isTrue);
      expect(match('<p>foo bar</p>', words([r'/foo\-bar/'])), isEmpty);
    });

    test('部分一致・大文字小文字を区別しない', () {
      final m = match('<p>今日のSPOILERです</p>', words(['spoiler']));
      expect(m.single.action, FilterAction.warn);
      expect(m.single.title, isNull, reason: '⚠ 当たった語は見せない');
      expect(m.single.contexts, isNull, reason: '適用先の区別なし');
    });

    test('CW と画像の説明文も照らす', () {
      expect(match('<p>本文</p>', words(['ネタ']), cw: 'ネタバレ'), hasLength(1));
      expect(
        match('<p>本文</p>', words(['ネタ']), descriptions: ['ネタの画像']),
        hasLength(1),
      );
      expect(match('<p>本文</p>', words(['ネタ'])), isEmpty, reason: '対照群');
    });

    test('`/…/` は正規表現として読む（大文字小文字を区別しない）', () {
      expect(match('<p>第12話</p>', words([r'/第\d+話/'])), hasLength(1));
      expect(match('<p>ABC</p>', words(['/abc/'])), hasLength(1));
      expect(match('<p>第話</p>', words([r'/第\d+話/'])), isEmpty);
    });

    test('⚠ 読めない正規表現は、akkoma-fe と同じく文字列として当てる（落ちない）', () {
      expect(match('<p>a/(/b</p>', words(['/(/'])), hasLength(1));
      expect(match('<p>(</p>', words(['/(/'])), isEmpty, reason: '対照群');
    });

    test('hideFilteredStatuses なら落とす', () {
      expect(
        match('<p>ネタバレ</p>', words(['ネタ'], hide: true)).single.action,
        FilterAction.hide,
      );
    });

    test('⚠ hideWordFilteredPosts だけでも落とす（akkoma-fe の hideStatus）', () {
      final filters = parseAkkomaMuteWords({
        'settings': {
          'muteWords': ['ネタ'],
          'hideWordFilteredPosts': true,
        },
      });
      expect(match('<p>ネタバレ</p>', filters).single.action, FilterAction.hide);
    });

    test('いくつ当たっても 1 件にまとめる', () {
      expect(match('<p>ネタバレ注意</p>', words(['ネタ', '注意'])), hasLength(1));
    });

    test('v1 のフィルターと並べて当てる', () {
      final m = match('<p>ネタバレ注意</p>', [
        _filter('注意'),
        ...words(['ネタ']),
      ]);
      expect(m.map((e) => e.title), ['注意', null]);
      expect(m.map((e) => e.webMuteWord), [false, true]);
    });

    group('adapter が読む', () {
      Map<String, Object> routes(Map<String, Object> extra) => {
        '/api/v1/accounts/verify_credentials': _me(),
        '/api/v1/filters': <Object>[],
        '/api/v1/statuses/1': _status('<p>ネタバレ注意</p>'),
        ...extra,
      };
      Map<String, Object> profile(List<String> muteWords) => {
        'settings': {'muteWords': muteWords},
        'version': 3,
      };

      Future<MastodonAdapter> adapterWith(
        String host,
        Map<String, Object> extra,
      ) async {
        await _remember(host, 'akkoma');
        final adapter = await MastodonAdapter.create(host);
        adapter.client.dio.httpClientAdapter = _Routes(routes(extra));
        await adapter.getMyself();
        return adapter;
      }

      test('⚠⚠ default のプロファイルの語を投稿に当てる', () async {
        final adapter = await adapterWith('akkoma-mute1.example', {
          '/api/v1/akkoma/frontend_settings/pleroma-fe/default': profile([
            'ネタ',
          ]),
        });
        final post = await adapter.getPostById('1');
        expect(
          post.filterVerdictFor(FilterContext.home)?.action,
          FilterAction.warn,
        );
        expect(adapter.appliesClientFilters, isTrue);
        expect(adapter.appliesMuteWords, isTrue);
      });

      test('default が無く、プロファイルが 1 つだけならそれを読む', () async {
        final adapter = await adapterWith('akkoma-mute2.example', {
          '/api/v1/akkoma/frontend_settings/pleroma-fe': [
            {'name': 'phone', 'version': 1},
          ],
          '/api/v1/akkoma/frontend_settings/pleroma-fe/phone': profile(['ネタ']),
        });
        expect(adapter.appliesMuteWords, isTrue);
      });

      test('⚠ default が無く、プロファイルが複数あれば読まない', () async {
        final adapter = await adapterWith('akkoma-mute3.example', {
          '/api/v1/akkoma/frontend_settings/pleroma-fe': [
            {'name': 'phone', 'version': 1},
            {'name': 'pc', 'version': 1},
          ],
          '/api/v1/akkoma/frontend_settings/pleroma-fe/phone': profile(['ネタ']),
        });
        // ⚠ どれか分からない ＝ 読めていない（「当てています」と出さない）。
        expect(adapter.appliesMuteWords, isFalse);
        final post = await adapter.getPostById('1');
        expect(post.filterVerdictFor(FilterContext.home), isNull);
      });

      test('⚠⚠ 単語フィルタを読めなければ「当てている」と言わない', () async {
        // frontend_settings の口が無い（default も一覧も 404）。
        final adapter = await adapterWith('akkoma-mute4.example', {});
        expect(adapter.appliesMuteWords, isFalse);
      });

      test('⚠ 口が無い（404）のは失敗として残さない', () async {
        final adapter = await adapterWith('akkoma-mute5.example', {});
        expect(adapter.muteWordsError, isNull);
      });

      test('⚠⚠ 設定はあるのに単語フィルタの形が違えば、合図を残す (#1471)', () async {
        for (final (host, settings) in [
          ('akkoma-mute6.example', <String, Object>{'muteWords': 'ネタ'}),
          ('akkoma-mute7.example', <String, Object>{'theme': 'dark'}),
        ]) {
          final adapter = await adapterWith(host, {
            '/api/v1/akkoma/frontend_settings/pleroma-fe/default': {
              'settings': settings,
              'version': 3,
            },
          });
          expect(adapter.muteWordsError, isA<AkkomaMuteWordsFormatException>());
          expect(adapter.appliesMuteWords, isFalse);
          expect(adapter.clientFiltersError, isNull, reason: 'v1 とは別');
        }
      });

      test('本家 Mastodon では読まない（当てていない扱い）', () async {
        final adapter = await MastodonAdapter.create('mastodon-mute.example');
        adapter.client.dio.httpClientAdapter = _Routes(
          routes({
            '/api/v1/akkoma/frontend_settings/pleroma-fe/default': profile([
              'ネタ',
            ]),
          }),
        );
        await adapter.getMyself();
        expect(adapter.appliesMuteWords, isFalse);
        expect(adapter.appliesClientFilters, isFalse);
      });
    });
  });
}

class _Routes implements HttpClientAdapter {
  _Routes(this.routes);

  final Map<String, Object> routes;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final body = routes[options.path];
    if (body == null) return ResponseBody.fromString('{}', 404);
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
