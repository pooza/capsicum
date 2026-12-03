import 'dart:async';

import 'package:capsicum/src/model/account.dart';
import 'package:capsicum/src/model/account_key.dart';
import 'package:capsicum/src/provider/account_manager_provider.dart';
import 'package:capsicum/src/provider/unified_announcement_provider.dart';
import 'package:capsicum/src/ui/widget/announcement_tile.dart';
import 'package:capsicum/src/util/shared_preferences_cache.dart';
import 'package:capsicum_backends/capsicum_backends.dart';
import 'package:capsicum_core/capsicum_core.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/unified_announcement.dart';

/// #1418: 「すべてのお知らせ」でリアクションを付け外しする。⚠ 送り先は
/// そのお知らせを取ってきたアカウント（現在のアカウントではない）。
class _Adapter extends Mock
    implements
        DecentralizedBackendAdapter,
        AnnouncementSupport,
        AnnouncementReactionSupport {
  _Adapter(this.server);

  List<Announcement> server;
  bool fail = false;
  final added = <String>[];

  @override
  Future<List<Announcement>> getAnnouncements() async => server;

  @override
  Future<void> addAnnouncementReaction(String id, String name) async {
    if (fail) throw StateError('rate limited');
    added.add('$id:$name');
    server = [
      for (final a in server)
        a.id == id
            ? a.copyWith(
                reactions: [
                  AnnouncementReaction(name: name, count: 3, me: true),
                ],
              )
            : a,
    ];
  }

  @override
  Future<void> removeAnnouncementReaction(String id, String name) async {}
}

/// 取り直しの応答を、テストが好きな順で返せるアダプタ。
class _GatedAdapter extends Mock
    implements
        DecentralizedBackendAdapter,
        AnnouncementSupport,
        AnnouncementReactionSupport {
  bool gated = false;
  final fetches = <Completer<List<Announcement>>>[];

  @override
  Future<List<Announcement>> getAnnouncements() {
    if (!gated) return Future.value([_ann('x')]);
    final fetch = Completer<List<Announcement>>();
    fetches.add(fetch);
    return fetch.future;
  }

  @override
  Future<void> addAnnouncementReaction(String id, String name) async {}

  @override
  Future<void> removeAnnouncementReaction(String id, String name) async {}
}

class _AccountNotifier extends AccountManagerNotifier {
  _AccountNotifier(this._accounts, this._current);

  final List<Account> _accounts;
  final Account _current;

  @override
  AccountManagerState build() =>
      AccountManagerState(accounts: _accounts, current: _current);
}

Account _account(String name, String host, DecentralizedBackendAdapter a) =>
    Account(
      key: AccountKey(type: BackendType.mastodon, host: host, username: name),
      adapter: a,
      user: User(id: name, username: name),
      userSecret: const UserSecret(accessToken: 'token'),
    );

Announcement _ann(String id, [List<AnnouncementReaction> r = const []]) =>
    Announcement(
      id: id,
      content: id,
      publishedAt: DateTime(2026),
      reactions: r,
    );

class _MockDio extends Mock implements Dio {}

/// [host] の NodeInfo を読ませ、ソフトウェア名を覚えさせる（akkoma_family_test）。
Future<void> _probe(String host, String name) async {
  final dio = _MockDio();
  final wellKnown = 'https://$host/.well-known/nodeinfo';
  final info = 'https://$host/nodeinfo/2.0';
  Response<dynamic> resp(String path, dynamic data) => Response(
    requestOptions: RequestOptions(path: path),
    statusCode: 200,
    data: data,
  );
  when(() => dio.get<dynamic>(wellKnown)).thenAnswer(
    (_) async => resp(wellKnown, {
      'links': [
        {
          'rel': 'http://nodeinfo.diaspora.software/ns/schema/2.0',
          'href': info,
        },
      ],
    }),
  );
  when(() => dio.get<dynamic>(info)).thenAnswer(
    (_) async => resp(info, {
      'software': {'name': name, 'version': '3.20.1'},
    }),
  );
  await probeInstance(dio, host);
}

void main() {
  group('代表のアカウント', () {
    final a = _account('a', 'one.example', _Adapter(const []));
    final b = _account('b', 'one.example', _Adapter(const []));
    final item = UnifiedAnnouncement(
      host: 'one.example',
      announcement: _ann('x'),
      accounts: [a, b],
      perAccount: [
        _ann('x', const [AnnouncementReaction(name: 'a', count: 1, me: true)]),
        _ann('x', const [AnnouncementReaction(name: 'a', count: 1)]),
      ],
    );

    test('⚠⚠ そのサーバーに現在のアカウントがあればそれ', () {
      expect(item.reactionAccount(b.key), same(b));
    });

    test('無ければ並びの先頭', () {
      const other = AccountKey(
        type: BackendType.mastodon,
        host: 'two.example',
        username: 'c',
      );
      expect(item.reactionAccount(other), same(a));
      expect(item.reactionAccount(null), same(a));
    });

    test('⚠ 「自分が付けた」は、そのアカウントの値で見せる', () {
      expect(item.announcementFor(a).reactions.single.me, isTrue);
      expect(item.announcementFor(b).reactions.single.me, isFalse);
    });
  });

  group('付け外し', () {
    late _Adapter one;
    late _Adapter two;
    late Account oneAccount;
    late Account twoAccount;
    late ProviderContainer container;

    setUp(() async {
      one = _Adapter([_ann('x')]);
      two = _Adapter([_ann('y')]);
      oneAccount = _account('me', 'one.example', one);
      twoAccount = _account('me', 'two.example', two);
      container = ProviderContainer(
        overrides: [
          accountManagerProvider.overrideWith(
            () => _AccountNotifier([oneAccount, twoAccount], oneAccount),
          ),
        ],
      );
      addTearDown(container.dispose);
      await settle(container);
    });

    UnifiedAnnouncement itemOf(String id) => container
        .read(unifiedAnnouncementProvider)
        .requireValue
        .items
        .singleWhere((i) => i.announcement.id == id);

    test('⚠⚠ そのお知らせのアカウントへ送る（現在のアカウントへ送らない）', () async {
      await container
          .read(unifiedAnnouncementProvider.notifier)
          .toggleReaction(twoAccount, 'y', 'tada', add: true);

      expect(two.added, ['y:tada']);
      expect(one.added, isEmpty, reason: '現在のアカウントは one.example');
      final item = itemOf('y');
      expect(
        item.announcementFor(twoAccount).reactions.single.count,
        3,
        reason: 'サーバーの値で差し替える',
      );
    });

    test('⚠ 失敗したら、その 1 件を戻して投げ直す', () async {
      two.fail = true;

      await expectLater(
        container
            .read(unifiedAnnouncementProvider.notifier)
            .toggleReaction(twoAccount, 'y', 'tada', add: true),
        throwsA(isA<StateError>()),
      );

      expect(itemOf('y').announcementFor(twoAccount).reactions, isEmpty);
    });
  });

  test('⚠⚠ 素早く 2 回押しても、先に押した分の取り直しで上書きしない（v2.16 のレビュー）', () async {
    final adapter = _GatedAdapter();
    final account = _account('me', 'one.example', adapter);
    final container = ProviderContainer(
      overrides: [
        accountManagerProvider.overrideWith(
          () => _AccountNotifier([account], account),
        ),
      ],
    );
    addTearDown(container.dispose);
    await settle(container);
    adapter.gated = true;
    final notifier = container.read(unifiedAnnouncementProvider.notifier);

    final first = notifier.toggleReaction(account, 'x', 'tada', add: true);
    final second = notifier.toggleReaction(account, 'x', 'tada', add: false);
    await pumpEventQueue();

    // 後に押した分（外した）の値を先に返し、先に押した分（付けた）の古い値を後から返す。
    for (final fetch in adapter.fetches.reversed) {
      fetch.complete(
        fetch == adapter.fetches.last
            ? [_ann('x')]
            : [
                _ann('x', const [
                  AnnouncementReaction(name: 'tada', count: 1, me: true),
                ]),
              ],
      );
      await pumpEventQueue();
    }
    await Future.wait([first, second]);

    final item = container
        .read(unifiedAnnouncementProvider)
        .requireValue
        .items
        .single;
    expect(item.announcementFor(account).reactions, isEmpty);
  });

  group('タイル', () {
    Future<void> pumpTile(
      WidgetTester tester, {
      required Account account,
      required Future<void> Function(String, {required bool add}) onToggle,
    }) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      initSharedPreferencesCache(await SharedPreferences.getInstance());
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            home: Scaffold(
              body: AnnouncementTile(
                announcement: _ann('x', const [
                  AnnouncementReaction(name: '👍', count: 2),
                ]),
                host: account.key.host,
                reactionAccount: account,
                onToggleReaction: onToggle,
              ),
            ),
          ),
        ),
      );
      await tester.pump();
    }

    testWidgets('⚠⚠ 押すと渡した送り先へ行く（現在のアカウントの一覧へ行かない）', (tester) async {
      final calls = <String>[];
      await pumpTile(
        tester,
        account: _account('me', 'mastodon.example', _Adapter(const [])),
        onToggle: (name, {required add}) async => calls.add('$name:$add'),
      );

      await tester.tap(find.text('👍'));
      await tester.pump();

      expect(calls, ['👍:true']);
    });

    testWidgets('⚠ Akkoma ではリアクションの行を出さない', (tester) async {
      await tester.runAsync(() => _probe('akkoma.example', 'akkoma'));
      await pumpTile(
        tester,
        account: _account('me', 'akkoma.example', _Adapter(const [])),
        onToggle: (_, {required add}) async {},
      );

      expect(find.text('👍'), findsNothing);
    });
  });
}
