import 'package:capsicum/src/model/account.dart';
import 'package:capsicum/src/model/account_key.dart';
import 'package:capsicum/src/provider/account_manager_provider.dart';
import 'package:capsicum/src/ui/screen/profile_screen.dart';
import 'package:capsicum/src/ui/widget/user_avatar.dart';
import 'package:capsicum_backends/capsicum_backends.dart';
import 'package:capsicum_core/capsicum_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// #1431: 自分のプロフィールのメニューから「デコる」を開き、戻ったときに
/// ヘッダーのアイコンへ映す。
class _Misskey extends Mock
    implements DecentralizedBackendAdapter, AvatarDecorationSupport {}

class _Mastodon extends Mock implements DecentralizedBackendAdapter {}

class _AccountNotifier extends AccountManagerNotifier {
  _AccountNotifier(this._account);

  final Account _account;

  @override
  AccountManagerState build() =>
      AccountManagerState(accounts: [_account], current: _account);
}

const _plain = User(id: 'me', username: 'me');
const _decorated = User(
  id: 'me',
  username: 'me',
  avatarDecorations: [
    AvatarDecoration(id: 'a', url: 'https://example.invalid/a.png'),
  ],
);

void main() {
  setUpAll(() => registerFallbackValue(const TimelineQuery()));

  Future<ProviderContainer> pump(
    WidgetTester tester,
    DecentralizedBackendAdapter adapter, {
    User shown = _plain,
  }) async {
    when(() => adapter.getUserById(any())).thenAnswer((_) async => shown);
    SharedPreferences.setMockInitialValues({});
    final account = Account(
      key: const AccountKey(
        type: BackendType.misskey,
        host: 'misskey.example',
        username: 'me',
      ),
      adapter: adapter,
      user: _plain,
      userSecret: const UserSecret(accessToken: 'token'),
    );
    final container = ProviderContainer(
      overrides: [
        accountManagerProvider.overrideWith(() => _AccountNotifier(account)),
      ],
    );
    addTearDown(container.dispose);
    final router = GoRouter(
      routes: [
        GoRoute(
          path: '/',
          builder: (_, _) => ProfileScreen(user: shown),
        ),
        GoRoute(
          path: '/profile/decorations',
          builder: (_, _) => const Scaffold(body: Text('デコの画面')),
        ),
      ],
    );
    addTearDown(router.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp.router(routerConfig: router),
      ),
    );
    await tester.pump(const Duration(seconds: 1));
    return container;
  }

  Future<void> openMenu(WidgetTester tester) async {
    await tester.tap(find.byType(PopupMenuButton<String>).first);
    // 1 回目で開き始め、2 回目で開き切る（途中だと項目を押せない）。
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('ユーザー名をコピー'), findsOneWidget);
  }

  User headerUser(WidgetTester tester) => tester
      .widget<UserAvatar>(
        find.byWidgetPredicate((w) => w is UserAvatar && w.size == 72),
      )
      .user;

  testWidgets('デコに対応したサーバーでは、メニューからデコの画面を開ける', (tester) async {
    await pump(tester, _Misskey());
    await openMenu(tester);
    await tester.tap(find.text('デコる'));
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('デコの画面'), findsOneWidget);
  });

  testWidgets('デコに対応していないサーバーでは出さない', (tester) async {
    await pump(tester, _Mastodon());
    await openMenu(tester);
    expect(find.text('デコる'), findsNothing);
  });

  testWidgets('デコが変わったら、ヘッダーのアイコンへ映す', (tester) async {
    final container = await pump(tester, _Misskey());
    final manager = container.read(accountManagerProvider.notifier);
    expect(headerUser(tester).avatarDecorations, isEmpty);

    manager.updateUserOf(
      container.read(accountManagerProvider).current!.key,
      _decorated,
    );
    await tester.pump();
    await tester.pump();
    expect(headerUser(tester).avatarDecorations.single.id, 'a');

    manager.updateUserOf(
      container.read(accountManagerProvider).current!.key,
      _plain,
    );
    await tester.pump();
    await tester.pump();
    expect(headerUser(tester).avatarDecorations, isEmpty);
    // Image.network の失敗（テストでは必ず 400）は見ない。
    tester.takeException();
  });

  testWidgets('デコが変わらない更新では、引き直した手元の値を古い値で上書きしない', (tester) async {
    final container = await pump(tester, _Misskey(), shown: _decorated);
    container
        .read(accountManagerProvider.notifier)
        .updateUserOf(
          container.read(accountManagerProvider).current!.key,
          const User(id: 'me', username: 'me', displayName: '名前'),
        );
    await tester.pump();
    await tester.pump();
    expect(headerUser(tester).avatarDecorations.single.id, 'a');
    tester.takeException();
  });

  testWidgets('ほかの人のプロフィールには映さない', (tester) async {
    final container = await pump(
      tester,
      _Misskey(),
      shown: const User(id: 'other', username: 'other'),
    );
    container
        .read(accountManagerProvider.notifier)
        .updateUserOf(
          container.read(accountManagerProvider).current!.key,
          _decorated,
        );
    await tester.pump();
    await tester.pump();
    expect(headerUser(tester).id, 'other');
  });

  test('同じデコでも、位置や角度の調整が違えば変わったと見る', () {
    const adjusted = User(
      id: 'me',
      username: 'me',
      avatarDecorations: [
        AvatarDecoration(
          id: 'a',
          url: 'https://example.invalid/a.png',
          offsetX: 0.1,
        ),
      ],
    );
    expect(hasSameDecorations(_decorated, _decorated), isTrue);
    expect(hasSameDecorations(_decorated, adjusted), isFalse);
    expect(hasSameDecorations(_decorated, _plain), isFalse);
  });
}
