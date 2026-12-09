import 'package:capsicum/src/model/account.dart';
import 'package:capsicum/src/model/account_key.dart';
import 'package:capsicum/src/model/deck_column.dart';
import 'package:capsicum/src/provider/account_manager_provider.dart';
import 'package:capsicum/src/ui/screen/user_list_screen.dart';
import 'package:capsicum/src/ui/widget/cursor_paged_list_view.dart';
import 'package:capsicum/src/ui/widget/deck_column_view.dart';
import 'package:capsicum/src/ui/widget/remote_user_list_hint.dart';
import 'package:capsicum/src/util/shared_preferences_cache.dart';
import 'package:capsicum_backends/capsicum_backends.dart';
import 'package:capsicum_core/capsicum_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// #1432: お気に入り / ブーストの件数があるのに、一覧が「いない」と言わない。
class _Mastodon extends Mock implements MastodonAdapter {}

class _Misskey extends Mock implements MisskeyAdapter {}

class _Capabilities extends Mock implements MastodonCapabilities {}

Post _post(String host) => Post(
  id: 'p1',
  postedAt: DateTime(2026, 11, 30),
  author: User(id: 'a1', username: 'alice', host: host),
  favouriteCount: 4,
  url: 'https://$host/@alice/1',
);

const _favourited = UserListTab(UserListKind.favouritedBy, 'p1');
const _reblogged = UserListTab(UserListKind.rebloggedBy, 'p1');
// Mastodon 5.0 の呼び名 (#1373)。
const _hint = 'いいねした人の一覧は不正確な場合があります。';
const _link = 'remote.example で正確な情報を見る';
const _none = 'ユーザーはいません';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _Mastodon mastodon;

  setUpAll(() => registerFallbackValue(const TimelineQuery()));

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    initSharedPreferencesCache(await SharedPreferences.getInstance());
    mastodon = _Mastodon();
    when(() => mastodon.host).thenReturn('local.example');
    final capabilities = _Capabilities();
    when(
      () => capabilities.supportedTimelines,
    ).thenReturn({TimelineType.home, TimelineType.local});
    when(() => mastodon.capabilities).thenReturn(capabilities);
    when(
      () => mastodon.getFavouritedBy(any(), query: any(named: 'query')),
    ).thenAnswer((_) async => (users: <User>[], nextCursor: null));
  });

  group('出どころの判定', () {
    test('Mastodon のリモートの投稿だけが当たる', () {
      final origin = remoteUserListOrigin(
        mastodon,
        _favourited,
        _post('remote.example'),
      );
      expect(origin?.domain, 'remote.example');
      expect(origin?.url, Uri.parse('https://remote.example/@alice/1'));
      expect(
        remoteUserListOrigin(mastodon, _reblogged, _post('remote.example')),
        isNotNull,
      );
      expect(
        remoteUserListOrigin(mastodon, _favourited, _post('local.example')),
        isNull,
        reason: 'ローカルの投稿は従来どおり',
      );
    });

    test('⚠ 開く先のホストが文言のホストと違えば、入口を出さない（#1438）', () {
      Post withUrl(String url) => Post(
        id: 'p1',
        postedAt: DateTime(2026, 11, 30),
        author: const User(id: 'a1', username: 'alice', host: 'remote.example'),
        favouriteCount: 4,
        url: url,
      );
      final origin = remoteUserListOrigin(
        mastodon,
        _favourited,
        withUrl('https://evil.example/@alice/1'),
      );
      expect(origin?.domain, 'remote.example', reason: '注記は出す');
      expect(origin?.url, isNull, reason: '別のホストへ連れて行かない');
      expect(
        remoteUserListOrigin(
          mastodon,
          _favourited,
          withUrl('javascript:alert(1)'),
        )?.url,
        isNull,
      );
    });

    test('urlBelongsToDomain の読み分け', () {
      bool ok(String url, String domain) =>
          urlBelongsToDomain(Uri.parse(url), domain);
      expect(ok('https://remote.example/@a/1', 'remote.example'), isTrue);
      expect(ok('https://REMOTE.example/@a/1', 'remote.example'), isTrue);
      // アカウントのドメインと Web のホストを分けた構成（どちらの向きも）。
      expect(ok('https://social.example.com/@a/1', 'example.com'), isTrue);
      expect(ok('https://example.com/@a/1', 'social.example.com'), isTrue);
      expect(ok('https://evil.example/@a/1', 'remote.example'), isFalse);
      // 名前の後ろが一致するだけのものは当てない。
      expect(ok('https://notremote.example/@a/1', 'remote.example'), isFalse);
      // 1 段のホストへは逆向きでも当てない。
      expect(ok('https://com/@a/1', 'example.com'), isFalse);
      expect(ok('ftp://remote.example/x', 'remote.example'), isFalse);
    });

    test('Misskey と、ほかの種類の一覧は当たらない', () {
      final misskey = _Misskey();
      when(() => misskey.host).thenReturn('local.example');
      expect(
        remoteUserListOrigin(misskey, _favourited, _post('remote.example')),
        isNull,
      );
      for (final kind in [
        UserListKind.following,
        UserListKind.followers,
        UserListKind.reactedBy,
      ]) {
        expect(
          userListMayBeIncomplete(mastodon, UserListTab(kind, 'p1')),
          isFalse,
          reason: kind.name,
        );
      }
    });
  });

  Widget app(Widget child) => ProviderScope(
    overrides: [currentAccountProvider.overrideWithValue(null)],
    child: MaterialApp(home: child),
  );

  testWidgets('全画面: 空でも「いません」と言わず、注記と入口を出す', (tester) async {
    await tester.pumpWidget(
      app(
        UserListScreen(
          title: 'いいね',
          fetcher: (_) async => (users: <User>[], nextCursor: null),
          remoteOrigin: remoteUserListOrigin(
            mastodon,
            _favourited,
            _post('remote.example'),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text(_hint), findsOneWidget);
    expect(find.text(_link), findsOneWidget);
    expect(find.text(_none), findsNothing);
  });

  testWidgets('全画面: ローカルの投稿は従来どおり', (tester) async {
    await tester.pumpWidget(
      app(
        UserListScreen(
          title: 'いいね',
          fetcher: (_) async => (users: <User>[], nextCursor: null),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text(_none), findsOneWidget);
    expect(find.text(_hint), findsNothing);
  });

  testWidgets('人がいる一覧では、最後まで読んでから末尾に注記を出す', (tester) async {
    Widget list(String? next) => app(
      Scaffold(
        body: CursorPagedListView<String>(
          key: ValueKey(next),
          fetcher: (_) async => (items: ['a', 'b'], nextCursor: next),
          itemBuilder: (_, item) => Text(item),
          emptyMessage: _none,
          debugLabel: 'test',
          tagKey: 'test.op',
          footer: const Text('注記'),
        ),
      ),
    );
    await tester.pumpWidget(list(null));
    await tester.pumpAndSettle();
    expect(find.text('b'), findsOneWidget);
    expect(find.text('注記'), findsOneWidget);

    await tester.pumpWidget(list('next'));
    await tester.pumpAndSettle();
    expect(find.text('注記'), findsNothing, reason: '続きがあるうちは出さない');
  });

  group('デッキのカラム', () {
    Future<void> pump(WidgetTester tester, {Post? seed}) => tester.pumpWidget(
      ProviderScope(
        overrides: [
          currentAccountProvider.overrideWithValue(
            Account(
              key: const AccountKey(
                type: BackendType.mastodon,
                host: 'local.example',
                username: 'me',
              ),
              adapter: mastodon,
              user: const User(id: 'me', username: 'me'),
              userSecret: const UserSecret(accessToken: 'token'),
            ),
          ),
        ],
        child: MaterialApp(
          home: Scaffold(
            body: DeckColumnView(
              column: DeckColumn(
                id: 'x',
                account: const AccountKey(
                  type: BackendType.mastodon,
                  host: 'local.example',
                  username: 'me',
                ),
                tab: _favourited,
                seed: seed,
              ),
            ),
          ),
        ),
      ),
    );

    testWidgets('開いたばかりなら、元の投稿を引き直さずに注記を出す', (tester) async {
      await pump(tester, seed: _post('remote.example'));
      await tester.pumpAndSettle();
      expect(find.text(_hint), findsOneWidget);
      expect(find.text(_link), findsOneWidget);
      verifyNever(() => mastodon.getPostById(any()));
    });

    testWidgets('読み戻したカラムは、元の投稿を引いて判定する', (tester) async {
      when(
        () => mastodon.getPostById('p1'),
      ).thenAnswer((_) async => _post('remote.example'));
      await pump(tester);
      await tester.pumpAndSettle();
      expect(find.text(_hint), findsOneWidget);
      expect(find.text(_link), findsOneWidget);
    });

    testWidgets('元の投稿が引けなければ、注記だけを出す', (tester) async {
      when(
        () => mastodon.getPostById('p1'),
      ).thenAnswer((_) async => throw Exception('boom'));
      await pump(tester);
      await tester.pumpAndSettle();
      expect(find.text(_hint), findsOneWidget);
      expect(find.textContaining('正確な情報を見る'), findsNothing);
      expect(find.text(_none), findsNothing);
    });

    testWidgets('ローカルの投稿は従来どおり', (tester) async {
      await pump(tester, seed: _post('local.example'));
      await tester.pumpAndSettle();
      expect(find.text(_none), findsOneWidget);
      expect(find.text(_hint), findsNothing);
    });
  });
}
