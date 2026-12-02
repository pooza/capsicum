import 'package:capsicum/src/model/account.dart';
import 'package:capsicum/src/model/account_key.dart';
import 'package:capsicum/src/provider/account_manager_provider.dart';
import 'package:capsicum/src/ui/screen/profile_screen.dart';
import 'package:capsicum_backends/capsicum_backends.dart';
import 'package:capsicum_core/capsicum_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// #1428（v2.15 のリリース前レビューの送り分）: プロフィールのギャラリー・
/// ページ・クリップのタブで、読み込みの失敗を「ありません」と出さない。
/// 続きの失敗は末尾に再試行を出し、自動では叩き直さない。
///
/// 3 つのタブは同じ形なので、クリップで代表させる。
class _Misskey extends Mock
    implements DecentralizedBackendAdapter, ClipFavoriteSupport {}

class _AccountNotifier extends AccountManagerNotifier {
  _AccountNotifier(this._account);

  final Account _account;

  @override
  AccountManagerState build() =>
      AccountManagerState(accounts: [_account], current: _account);
}

const _me = User(id: 'me', username: 'me');
const _alice = User(id: 'alice', username: 'alice');

List<NoteClip> _clips(int from, int count) => [
  for (var i = from; i < from + count; i++)
    NoteClip(id: 'c$i', name: 'クリップ$i', isPublic: true),
];

void main() {
  setUpAll(() => registerFallbackValue(const TimelineQuery()));

  late _Misskey adapter;

  setUp(() => adapter = _Misskey());

  Future<void> pumpClipsTab(WidgetTester tester) async {
    when(() => adapter.getUserById(any())).thenAnswer((_) async => _alice);
    SharedPreferences.setMockInitialValues({});
    final account = Account(
      key: const AccountKey(
        type: BackendType.misskey,
        host: 'misskey.example',
        username: 'me',
      ),
      adapter: adapter,
      user: _me,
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
          builder: (_, _) => const ProfileScreen(user: _alice),
        ),
      ],
    );
    addTearDown(router.dispose);
    // ⚠ 20 件が 1 画面に収まらない高さ（続きの取得はスクロールで起きる）。
    tester.view.physicalSize = const Size(600, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp.router(routerConfig: router),
      ),
    );
    await tester.pump(const Duration(seconds: 1));
    await tester.tap(find.widgetWithText(Tab, 'クリップ'));
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
  }

  testWidgets('⚠⚠ 最初の取得の失敗を「ありません」と出さず、再試行できる', (tester) async {
    var fail = true;
    when(
      () => adapter.getUserClips(any(), query: any(named: 'query')),
    ).thenAnswer((_) async {
      if (fail) throw StateError('boom');
      return _clips(0, 1);
    });
    await pumpClipsTab(tester);

    expect(find.text('クリップはありません'), findsNothing);
    expect(find.textContaining('クリップを読み込めませんでした'), findsOneWidget);

    fail = false;
    await tester.tap(find.text('再試行'));
    await tester.pump(const Duration(seconds: 1));

    expect(find.text('クリップ0'), findsOneWidget);
  });

  testWidgets('⚠⚠ 続きの失敗は末尾に再試行を出し、自動では叩き直さない', (tester) async {
    var calls = 0;
    when(
      () => adapter.getUserClips(any(), query: any(named: 'query')),
    ).thenAnswer((invocation) async {
      calls++;
      final query = invocation.namedArguments[#query] as TimelineQuery?;
      if (query?.maxId == null) return _clips(0, 20);
      throw StateError('boom');
    });
    await pumpClipsTab(tester);

    final scrollable = find.byType(CustomScrollView);
    for (var i = 0; i < 10; i++) {
      if (find.text('続きを読み込めませんでした').evaluate().isNotEmpty) break;
      await tester.drag(scrollable, const Offset(0, -600));
      await tester.pump(const Duration(seconds: 1));
    }
    expect(find.text('続きを読み込めませんでした'), findsOneWidget);
    final afterFailure = calls;

    // 末尾で揺らしても、失敗した取得を投げ直さない。
    await tester.drag(scrollable, const Offset(0, 200));
    await tester.pump(const Duration(seconds: 1));
    await tester.drag(scrollable, const Offset(0, -400));
    await tester.pump(const Duration(seconds: 1));

    expect(calls, afterFailure, reason: '⚠ 押されるまで叩き直さない');

    await tester.tap(find.text('再試行'));
    await tester.pump(const Duration(seconds: 1));
    expect(calls, afterFailure + 1);
  });
}
