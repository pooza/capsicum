import 'package:capsicum/src/constants.dart';
import 'package:capsicum/src/model/account.dart';
import 'package:capsicum/src/model/account_key.dart';
import 'package:capsicum/src/platform/now_playing/now_playing_provider.dart';
import 'package:capsicum/src/platform/now_playing/now_playing_resolver.dart';
import 'package:capsicum/src/provider/account_manager_provider.dart';
import 'package:capsicum/src/provider/deck_provider.dart';
import 'package:capsicum/src/provider/platform_providers.dart';
import 'package:capsicum/src/provider/preferences_provider.dart';
import 'package:capsicum/src/provider/server_links_provider.dart';
import 'package:capsicum/src/ui/widget/desktop_menu_model.dart';
import 'package:capsicum/src/ui/widget/home_drawer.dart';
import 'package:capsicum/src/ui/widget/home_menu.dart';
import 'package:capsicum/src/util/shared_preferences_cache.dart';
import 'package:capsicum_backends/capsicum_backends.dart';
import 'package:capsicum_core/capsicum_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// #1170: デスクトップメニューをデッキ表示に合わせて切り替える
/// （`docs/deck-ui-plan.md` 決定済み事項 11）。
///
/// ⚠⚠ **メニューバーは ShellRoute に常駐していて、デッキでも同じものが出る。**
/// そのままだと「表示 > タブ」や「他アカウントへ切り替え」が**選んだ瞬間に
/// デッキを抜ける**。⚠ 丸ごと隠す案は採らない（macOS の「終了」まで消える）ので、
/// **差し替えるのは 3 か所だけ**であることをここで固定する。
class _Capabilities extends Mock implements AdapterCapabilities {
  @override
  Set<TimelineType> get supportedTimelines => {
    TimelineType.home,
    TimelineType.local,
  };
}

class _Adapter extends Mock implements DecentralizedBackendAdapter {
  @override
  AdapterCapabilities get capabilities => _Capabilities();
}

class _Mulukhiya extends Mock implements MulukhiyaService {
  @override
  bool get composeTemplatesEnabled => false;
}

Account _account(String username, {MulukhiyaService? mulukhiya}) => Account(
  key: AccountKey(
    type: BackendType.misskey,
    host: 'misskey.example',
    username: username,
  ),
  adapter: _Adapter(),
  mulukhiya: mulukhiya,
  user: User(id: username, username: username, displayName: '$username さん'),
  userSecret: const UserSecret(accessToken: 'token'),
);

class _TestAccountNotifier extends AccountManagerNotifier {
  _TestAccountNotifier(this._accounts);

  final List<Account> _accounts;

  @override
  AccountManagerState build() =>
      AccountManagerState(accounts: _accounts, current: _accounts.first);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  /// メニューモデルを組み立てて返す。
  ///
  /// [inDeck] はデッキ画面が開いている状態（`mountedDeckCountProvider` > 0）。
  /// [registerRefresh] を渡すと、そのカラム id に再読み込みが登録済みになる。
  Future<List<MenuSubmenuEntry>> buildModel(
    WidgetTester tester, {
    bool inDeck = false,
    List<String> columnIds = const ['a', 'b'],
    List<String> usernames = const ['me', 'other'],
    String? registerRefresh,
    List<String> composeCalls = const [],
    List<String> revealed = const [],
    List<String> sheetOpened = const [],
    bool nowPlayingAvailable = false,
    List<String> locked = const [],
    void Function(ProviderContainer container)? onContainer,
    // カラム id → そのカラムのアカウントの username（既定は me・#1367）。
    Map<String, String> columnOwners = const {},
    // null ならモロヘイヤの無いサーバー (#1466)。
    List<ServerLinkGroup>? serverLinks,
  }) async {
    SharedPreferences.setMockInitialValues({
      'deck_columns': [
        for (final id in columnIds)
          '$id|misskey://${columnOwners[id] ?? 'me'}@misskey.example|hashtag:$id',
      ],
      if (locked.isNotEmpty) 'deck_locked_columns': locked,
    });
    initSharedPreferencesCache(await SharedPreferences.getInstance());

    final container = ProviderContainer(
      overrides: [
        accountManagerProvider.overrideWith(
          () => _TestAccountNotifier([
            for (final u in usernames)
              _account(u, mulukhiya: serverLinks == null ? null : _Mulukhiya()),
          ]),
        ),
        serverLinksProvider.overrideWith((ref, host) async => serverLinks!),
        nowPlayingResolverProvider.overrideWithValue(
          NowPlayingResolver([_FakeNowPlaying(available: nowPlayingAvailable)]),
        ),
      ],
    );
    addTearDown(container.dispose);
    onContainer?.call(container);

    if (inDeck) {
      container.read(mountedDeckCountProvider.notifier).state = 1;
      container.read(deckMenuActionsProvider.notifier).state = DeckMenuActions(
        revealAndFocus: revealed.add,
        openCompose: () => composeCalls.add('compose'),
        openNowPlayingCompose: () => composeCalls.add('nowplaying'),
        openColumnsSheet: () => sheetOpened.add('sheet'),
      );
    }
    if (registerRefresh != null) {
      container
          .read(deckColumnRefreshProvider.notifier)
          .register(registerRefresh, () async {});
    }

    late List<MenuSubmenuEntry> model;
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          home: Consumer(
            builder: (context, ref, _) {
              final state = ref.watch(accountManagerProvider);
              model = buildDesktopMenuModel(
                context,
                ref,
                state.current,
                state,
                0,
              );
              return const SizedBox();
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return model;
  }

  List<MenuEntry> childrenOf(List<MenuSubmenuEntry> model, String label) =>
      model.firstWhere((m) => m.label == label).children;

  MenuActionEntry? actionNamed(List<MenuEntry> children, String label) =>
      children
          .whereType<MenuActionEntry>()
          .where((a) => a.label == label)
          .firstOrNull;

  MenuSubmenuEntry? submenuNamed(List<MenuEntry> children, String label) =>
      children
          .whereType<MenuSubmenuEntry>()
          .where((s) => s.label == label)
          .firstOrNull;

  group('移動 > リンク (#1466)', () {
    testWidgets('取れていれば、中身を並べたサブメニューにする', (tester) async {
      final move = childrenOf(
        await buildModel(
          tester,
          serverLinks: const [
            ServerLinkGroup(
              links: [ServerLink(href: '/about', body: '概要')],
            ),
          ],
        ),
        '移動',
      );
      expect(actionNamed(move, 'リンク'), isNull);
      expect(
        actionNamed(submenuNamed(move, 'リンク')!.children, '概要')?.onSelected,
        isNotNull,
      );
    });

    testWidgets('⚠ 空のとき（取れていないとき）は、シートを開く項目のまま', (tester) async {
      final move = childrenOf(
        await buildModel(tester, serverLinks: const []),
        '移動',
      );
      expect(submenuNamed(move, 'リンク'), isNull);
      expect(actionNamed(move, 'リンク')?.onSelected, isNotNull);
    });

    testWidgets('モロヘイヤの無いサーバーでは出さない', (tester) async {
      final move = childrenOf(await buildModel(tester), '移動');
      expect(submenuNamed(move, 'リンク'), isNull);
      expect(actionNamed(move, 'リンク'), isNull);
    });
  });

  // #1346: デッキにはタブ帯が無いので、タブに加えていてもお知らせへ行けない。
  group('移動 > お知らせ', () {
    void showAnnouncementsTab(ProviderContainer container) {
      final storageKey = _account('me').key.toStorageKey();
      container
          .read(tabConfigProvider(storageKey).notifier)
          .toggleVisibility(const AnnouncementsTab());
      expect(
        container.read(
          isTabVisibleProvider((
            storageKey: storageKey,
            tab: const AnnouncementsTab(),
          )),
        ),
        isTrue,
        reason: '前提: タブに加えた状態を作れている',
      );
    }

    testWidgets('前提: タブに加えていなければ、どちらの表示でも出る', (tester) async {
      expect(
        actionNamed(childrenOf(await buildModel(tester), '移動'), 'お知らせ'),
        isNotNull,
      );
      expect(
        actionNamed(
          childrenOf(await buildModel(tester, inDeck: true), '移動'),
          'お知らせ',
        ),
        isNotNull,
      );
    });

    testWidgets('タブ表示では、タブに加えていれば出さない（重複回避）', (tester) async {
      final model = await buildModel(tester, onContainer: showAnnouncementsTab);

      expect(actionNamed(childrenOf(model, '移動'), 'お知らせ'), isNull);
    });

    testWidgets('⚠⚠ デッキ中は、タブに加えていても出す', (tester) async {
      final model = await buildModel(
        tester,
        inDeck: true,
        onContainer: showAnnouncementsTab,
      );

      expect(actionNamed(childrenOf(model, '移動'), 'お知らせ'), isNotNull);
    });

    Future<void> openDrawer(WidgetTester tester, {required bool inDeck}) async {
      // ドロワーは縦に長く、項目が画面外だと ListView が組み立てない。
      tester.view.physicalSize = const Size(800, 3000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      SharedPreferences.setMockInitialValues({});
      initSharedPreferencesCache(await SharedPreferences.getInstance());
      final container = ProviderContainer(
        overrides: [
          accountManagerProvider.overrideWith(
            () => _TestAccountNotifier([_account('me')]),
          ),
        ],
      );
      addTearDown(container.dispose);
      showAnnouncementsTab(container);

      final scaffoldKey = GlobalKey<ScaffoldState>();
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            home: Consumer(
              builder: (context, ref, _) {
                final state = ref.watch(accountManagerProvider);
                return Scaffold(
                  key: scaffoldKey,
                  drawer: buildHomeDrawer(
                    context,
                    ref,
                    state.current,
                    state,
                    3,
                    inDeck: inDeck,
                  ),
                  body: const SizedBox(),
                );
              },
            ),
          ),
        ),
      );
      scaffoldKey.currentState!.openDrawer();
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
    }

    testWidgets('⚠⚠ デッキのドロワーには、タブに加えていても未読の数つきで出る', (tester) async {
      await openDrawer(tester, inDeck: true);

      final tile = find.widgetWithText(ListTile, 'お知らせ');
      expect(tile, findsOneWidget);
      expect(
        find.descendant(of: tile, matching: find.text('3')),
        findsOneWidget,
      );
    });

    testWidgets('タブ表示のドロワーには、タブに加えていれば出さない', (tester) async {
      await openDrawer(tester, inDeck: false);

      expect(find.text('アカウントを追加'), findsOneWidget, reason: 'ドロワーは開いている');
      expect(find.widgetWithText(ListTile, 'お知らせ'), findsNothing);
    });
  });

  group('表示 > 通知の絞り込み (#1042)', () {
    testWidgets('⚠ タブ表示でもデッキでも出す（通知を開いていなくても届く）', (tester) async {
      expect(
        actionNamed(childrenOf(await buildModel(tester), '表示'), '通知の絞り込み…'),
        isNotNull,
      );
      expect(
        actionNamed(
          childrenOf(await buildModel(tester, inDeck: true), '表示'),
          '通知の絞り込み…',
        ),
        isNotNull,
      );
    });

    testWidgets('絞り込んでいなければ ✓ は付かない', (tester) async {
      final entry = actionNamed(
        childrenOf(await buildModel(tester), '表示'),
        '通知の絞り込み…',
      );
      expect(entry!.checked, isFalse);
    });
  });

  group('表示 > タブ / カラム', () {
    testWidgets('前提: デッキの外では「タブ」が出て「カラム」は出ない', (tester) async {
      final view = childrenOf(await buildModel(tester), '表示');

      expect(submenuNamed(view, 'タブ'), isNotNull);
      expect(submenuNamed(view, 'カラム'), isNull);
      expect(actionNamed(view, 'デッキ表示に切り替え'), isNotNull);
    });

    testWidgets('⚠⚠ デッキ中は「タブ」を出さない（選ぶとデッキを抜ける）', (tester) async {
      final view = childrenOf(await buildModel(tester, inDeck: true), '表示');

      expect(submenuNamed(view, 'タブ'), isNull);
      expect(actionNamed(view, 'タブ表示に切り替え'), isNotNull);
    });

    testWidgets('⚠ デッキ中は「カラム」を出し、見出しと同じ「タブ名 · 表示名」で並べる', (tester) async {
      final view = childrenOf(await buildModel(tester, inDeck: true), '表示');
      final columns = submenuNamed(view, 'カラム')!.children;

      final labels = columns
          .whereType<MenuActionEntry>()
          .map((a) => a.label)
          .toList();
      expect(labels, [
        '前のカラム',
        '次のカラム',
        '#a · me さん',
        '#b · me さん',
        'カラムを編集…',
        'ロックしていないカラムを閉じる',
      ]);
    });

    // #1258: ⌘N と Ctrl+R は「フォーカス中のカラム」に効くのに、その宛先を
    // 変える操作だけがキーボードに無かった。
    testWidgets('⚠ 隣のカラムへ移る項目に、主修飾 + [ / ] が付く', (tester) async {
      final revealed = <String>[];
      final view = childrenOf(
        await buildModel(tester, inDeck: true, revealed: revealed),
        '表示',
      );
      final columns = submenuNamed(view, 'カラム')!.children;
      final previous = actionNamed(columns, '前のカラム')!;
      final next = actionNamed(columns, '次のカラム')!;

      expect(
        previous.shortcut,
        const MenuShortcut(LogicalKeyboardKey.bracketLeft),
      );
      expect(
        next.shortcut,
        const MenuShortcut(LogicalKeyboardKey.bracketRight),
      );
      // ⚠ Windows / Linux はメニューを開かなくても効く（表示専用にしない）。
      expect(previous.globalShortcut, isTrue);
      expect(next.globalShortcut, isTrue);

      // フォーカスは先頭（a）にある。左端なので「前」は無効、「次」は b へ。
      expect(previous.onSelected, isNull, reason: '端では止める（回り込まない）');
      next.onSelected!();
      expect(revealed, ['b']);
    });

    testWidgets('⚠ 左から 9 本目までは、主修飾 + 数字で直接移れる', (tester) async {
      final ids = [for (var i = 1; i <= 10; i++) 'c$i'];
      final view = childrenOf(
        await buildModel(tester, inDeck: true, columnIds: ids),
        '表示',
      );
      final columns = submenuNamed(view, 'カラム')!.children;

      final first = actionNamed(columns, '#c1 · me さん')!;
      expect(first.shortcut, const MenuShortcut(LogicalKeyboardKey.digit1));
      expect(first.globalShortcut, isTrue);
      expect(
        actionNamed(columns, '#c9 · me さん')!.shortcut,
        const MenuShortcut(LogicalKeyboardKey.digit9),
      );
      // 10 本目には割り当てない（0 を「10 本目」と読ませない）。
      final tenth = actionNamed(columns, '#c10 · me さん')!;
      expect(tenth.shortcut, isNull);
      expect(tenth.globalShortcut, isFalse);
    });
  });

  group('adjacentDeckColumnId (#1258)', () {
    const ids = ['a', 'b', 'c'];

    test('隣へ移る', () {
      expect(adjacentDeckColumnId(ids, 'b', forward: true), 'c');
      expect(adjacentDeckColumnId(ids, 'b', forward: false), 'a');
    });

    test('⚠ 端では止める（回り込まない）', () {
      expect(adjacentDeckColumnId(ids, 'c', forward: true), isNull);
      expect(adjacentDeckColumnId(ids, 'a', forward: false), isNull);
    });

    test('フォーカスが無い・列に無い id なら、どちらの向きでも先頭へ', () {
      expect(adjacentDeckColumnId(ids, null, forward: true), 'a');
      expect(adjacentDeckColumnId(ids, null, forward: false), 'a');
      expect(adjacentDeckColumnId(ids, 'gone', forward: true), 'a');
    });

    test('列が空なら移る先は無い', () {
      expect(adjacentDeckColumnId(const [], null, forward: true), isNull);
    });
  });

  group('表示 > タブ / カラム（続き）', () {
    testWidgets('⚠ フォーカス中のカラムに ✓ が付く', (tester) async {
      final view = childrenOf(await buildModel(tester, inDeck: true), '表示');
      final columns = submenuNamed(view, 'カラム')!.children;

      expect(actionNamed(columns, '#a · me さん')!.checked, isTrue);
      expect(actionNamed(columns, '#b · me さん')!.checked, isFalse);
      // 「カラムを編集…」はトグルではないので checked を持たない。
      expect(actionNamed(columns, 'カラムを編集…')!.checked, isNull);
    });

    testWidgets('カラムを選ぶとそこへ送ってフォーカスを移す', (tester) async {
      final revealed = <String>[];
      final view = childrenOf(
        await buildModel(tester, inDeck: true, revealed: revealed),
        '表示',
      );
      final columns = submenuNamed(view, 'カラム')!.children;

      actionNamed(columns, '#b · me さん')!.onSelected!();

      expect(revealed, ['b']);
    });

    testWidgets('「カラムを編集…」はシートを開く', (tester) async {
      final opened = <String>[];
      final view = childrenOf(
        await buildModel(tester, inDeck: true, sheetOpened: opened),
        '表示',
      );
      final columns = submenuNamed(view, 'カラム')!.children;

      actionNamed(columns, 'カラムを編集…')!.onSelected!();

      expect(opened, ['sheet']);
    });

    testWidgets('⚠ 列が空でも「カラムを編集…」は出す（そこからしか足せない）', (tester) async {
      final view = childrenOf(
        await buildModel(tester, inDeck: true, columnIds: const []),
        '表示',
      );
      final columns = submenuNamed(view, 'カラム')!.children;

      expect(actionNamed(columns, 'カラムを編集…'), isNotNull);
    });
  });

  group('表示 > タイムラインを更新 (#1157)', () {
    testWidgets('前提: デッキの外では常に押せる', (tester) async {
      final view = childrenOf(await buildModel(tester), '表示');

      expect(actionNamed(view, 'タイムラインを更新')!.onSelected, isNotNull);
    });

    testWidgets('⚠⚠ デッキ中にフォーカス中のカラムが更新の口を持たなければ無効', (tester) async {
      final view = childrenOf(await buildModel(tester, inDeck: true), '表示');

      expect(
        actionNamed(view, 'タイムラインを更新')!.onSelected,
        isNull,
        reason: '⚠ 押せるのに何も起きないほうが分かりにくい',
      );
    });

    testWidgets('フォーカス中のカラムが登録していれば押せる', (tester) async {
      final view = childrenOf(
        await buildModel(tester, inDeck: true, registerRefresh: 'a'),
        '表示',
      );

      expect(actionNamed(view, 'タイムラインを更新')!.onSelected, isNotNull);
    });

    testWidgets('⚠ 登録が別のカラムのものなら無効（フォーカス中のぶんだけ見る）', (tester) async {
      final view = childrenOf(
        await buildModel(tester, inDeck: true, registerRefresh: 'b'),
        '表示',
      );

      expect(actionNamed(view, 'タイムラインを更新')!.onSelected, isNull);
    });

    testWidgets('⚠⚠ 「すべてのカラムを更新」は置かない', (tester) async {
      final view = childrenOf(await buildModel(tester, inDeck: true), '表示');

      // 2026-09-26 pooza: ストリーミングで流れてくるので全部を取り直す状況が無く、
      // カラム数ぶん REST が一斉に走るのも避けたい。
      expect(actionNamed(view, 'すべてのカラムを更新'), isNull);
    });
  });

  group('アカウント', () {
    testWidgets('前提: デッキの外では他アカウントへ切り替えられる', (tester) async {
      final account = childrenOf(await buildModel(tester), 'アカウント');

      expect(actionNamed(account, '@other@misskey.example'), isNotNull);
    });

    testWidgets('⚠⚠ デッキ中は切り替えを隠す（デッキを抜けるため）', (tester) async {
      final account = childrenOf(
        await buildModel(tester, inDeck: true),
        'アカウント',
      );

      expect(actionNamed(account, '@other@misskey.example'), isNull);
    });

    testWidgets('⚠ プロフィール・追加・この端末から削除は残す', (tester) async {
      final account = childrenOf(
        await buildModel(tester, inDeck: true),
        'アカウント',
      );

      expect(actionNamed(account, 'プロフィール'), isNotNull);
      expect(actionNamed(account, 'アカウントを追加'), isNotNull);
      // 「ログアウト」から言い換えた (#1297)。
      // 「ログアウト」から言い換えた (#1297)。対象のアカウントを名前に出す (#1367)。
      expect(actionNamed(account, '@me@misskey.example をこの端末から削除…'), isNotNull);
    });
  });

  // #1367: デッキ中は「アカウント」と「移動」を、フォーカス中のカラムの
  // アカウントで組む（ドロワーの #1286 と同じ判断）。
  group('フォーカス中のカラムのアカウント (#1367)', () {
    void focusB(ProviderContainer container) =>
        container.read(deckFocusProvider.notifier).focus('b');

    testWidgets('別アカウントのカラムにフォーカスしていると、削除の対象はそのアカウント', (tester) async {
      final account = childrenOf(
        await buildModel(
          tester,
          inDeck: true,
          columnOwners: const {'b': 'other'},
          onContainer: focusB,
        ),
        'アカウント',
      );

      expect(
        actionNamed(account, '@other@misskey.example をこの端末から削除…'),
        isNotNull,
      );
      expect(actionNamed(account, '@me@misskey.example をこの端末から削除…'), isNull);
    });

    testWidgets('同じアカウントのカラムなら、今までどおり現在のアカウント', (tester) async {
      final account = childrenOf(
        await buildModel(tester, inDeck: true, onContainer: focusB),
        'アカウント',
      );

      expect(actionNamed(account, '@me@misskey.example をこの端末から削除…'), isNotNull);
    });

    testWidgets('⚠ デッキの外では、フォーカスに関わらず現在のアカウント', (tester) async {
      final account = childrenOf(
        await buildModel(
          tester,
          columnOwners: const {'b': 'other'},
          onContainer: focusB,
        ),
        'アカウント',
      );

      expect(actionNamed(account, '@me@misskey.example をこの端末から削除…'), isNotNull);
    });
  });

  group('移動 > 新規投稿 (⌘N)', () {
    testWidgets('⚠⚠ デッキ中はデッキ画面が登録したものを呼ぶ（カラムのアカウントで投稿する）', (tester) async {
      final calls = <String>[];
      final move = childrenOf(
        await buildModel(tester, inDeck: true, composeCalls: calls),
        '移動',
      );

      actionNamed(move, '新規投稿')!.onSelected!();

      expect(calls, [
        'compose',
      ], reason: '⚠ ルートのスコープで push すると現在のアカウントから投稿される (#1149)');
    });

    testWidgets('前提: デッキの外では従来どおり（登録を呼ばない）', (tester) async {
      final calls = <String>[];
      final move = childrenOf(
        await buildModel(tester, composeCalls: calls),
        '移動',
      );

      expect(actionNamed(move, '新規投稿')!.onSelected, isNotNull);
      expect(calls, isEmpty);
    });
  });

  group('移動 > ナウプレで新規投稿 (⇧⌘N・#1300)', () {
    testWidgets('取得源がこの端末で使えなければ出さない（投稿フォームの音符と同じ条件）', (tester) async {
      final move = childrenOf(await buildModel(tester), '移動');

      expect(actionNamed(move, 'ナウプレで新規投稿'), isNull);
    });

    testWidgets('使えれば出し、主修飾 + Shift + N を割り当てる', (tester) async {
      final move = childrenOf(
        await buildModel(tester, nowPlayingAvailable: true),
        '移動',
      );

      final entry = actionNamed(move, 'ナウプレで新規投稿');
      expect(entry, isNotNull);
      expect(
        entry!.shortcut,
        const MenuShortcut(LogicalKeyboardKey.keyN, shift: true),
      );
      expect(entry.globalShortcut, isTrue);
      expect(
        entry.shortcut,
        isNot(actionNamed(move, '新規投稿')!.shortcut),
        reason: '⌘N とぶつけない',
      );
    });

    testWidgets('⚠⚠ デッキ中はデッキ画面が登録したものを呼ぶ（カラムのアカウントで投稿する）', (tester) async {
      final calls = <String>[];
      final move = childrenOf(
        await buildModel(
          tester,
          inDeck: true,
          composeCalls: calls,
          nowPlayingAvailable: true,
        ),
        '移動',
      );

      actionNamed(move, 'ナウプレで新規投稿')!.onSelected!();

      expect(calls, ['nowplaying']);
    });
  });

  // #1307: ロックしていないカラムをまとめて閉じる（2026-10-27 pooza 判断）。
  group('表示 > カラム > ロックしていないカラムを閉じる', () {
    MenuActionEntry closeEntry(List<MenuSubmenuEntry> model) => actionNamed(
      submenuNamed(childrenOf(model, '表示'), 'カラム')!.children,
      'ロックしていないカラムを閉じる',
    )!;

    testWidgets('主修飾 + Shift + W で、メニューを開かなくても効く', (tester) async {
      final entry = closeEntry(
        await buildModel(tester, inDeck: true, locked: const ['a']),
      );

      expect(
        entry.shortcut,
        const MenuShortcut(LogicalKeyboardKey.keyW, shift: true),
      );
      expect(entry.globalShortcut, isTrue);
    });

    testWidgets('⚠ ロック中が無ければ、隠さずに無効で出す', (tester) async {
      final entry = closeEntry(await buildModel(tester, inDeck: true));

      expect(entry.onSelected, isNull);
    });

    testWidgets('⚠ ロックしていないカラムが無ければ無効', (tester) async {
      final entry = closeEntry(
        await buildModel(tester, inDeck: true, locked: const ['a', 'b']),
      );

      expect(entry.onSelected, isNull);
    });

    testWidgets('押すと、ロックしていないカラムだけを閉じる（確認は挟まない）', (tester) async {
      late ProviderContainer container;
      final revealed = <String>[];
      final entry = closeEntry(
        await buildModel(
          tester,
          inDeck: true,
          columnIds: const ['a', 'b', 'c'],
          locked: const ['b'],
          revealed: revealed,
          onContainer: (c) => container = c,
        ),
      );

      entry.onSelected!();
      await tester.pumpAndSettle();

      expect(container.read(deckColumnsProvider).map((c) => c.id), ['b']);
      expect(container.read(deckFocusProvider).columnId, 'b');
      expect(revealed, ['b'], reason: '列が詰まったので、残ったカラムまで送る');
    });

    testWidgets('⚠⚠ 主修飾つきのキーが、メニューの中でほかの項目とぶつからない', (tester) async {
      final model = await buildModel(
        tester,
        inDeck: true,
        locked: const ['a'],
        nowPlayingAvailable: true,
      );
      final seen = <MenuShortcut, String>{};
      final duplicates = <String>[];
      void walk(List<MenuEntry> entries) {
        for (final entry in entries) {
          if (entry is MenuSubmenuEntry) walk(entry.children);
          if (entry is MenuActionEntry && entry.shortcut != null) {
            final other = seen[entry.shortcut!];
            if (other != null) duplicates.add('${entry.label} / $other');
            seen[entry.shortcut!] = entry.label;
          }
        }
      }

      walk(model);

      expect(seen, isNotEmpty, reason: '走査が空振りしていない');
      expect(
        seen.keys,
        contains(const MenuShortcut(LogicalKeyboardKey.keyW, shift: true)),
      );
      expect(duplicates, isEmpty);
    });
  });

  testWidgets('⚠ メニューを丸ごと隠したりはしない（capsicum / 編集が残る）', (tester) async {
    final model = await buildModel(tester, inDeck: true);

    expect(model.map((m) => m.label), containsAll(['capsicum', '編集', '表示']));
  });

  for (final inDeck in [false, true]) {
    testWidgets('「要望・不具合を送る」が問い合わせフォームを開く (#1478・デッキ: $inDeck)', (
      tester,
    ) async {
      final launched = <String>[];
      const channel = MethodChannel('plugins.flutter.io/url_launcher');
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        call,
      ) async {
        if (call.method == 'launch') {
          launched.add((call.arguments as Map)['url'] as String);
        }
        return true;
      });
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          null,
        ),
      );
      final model = await buildModel(tester, inDeck: inDeck);

      final entry = actionNamed(
        childrenOf(model, 'capsicum'),
        AppConstants.feedbackLabel,
      );
      expect(entry, isNotNull);
      entry!.onSelected!();
      await tester.pumpAndSettle();

      expect(launched, [AppConstants.contactUrl.toString()]);
      expect(tester.takeException(), isNull);
    });
  }
}

class _FakeNowPlaying implements NowPlayingProvider {
  _FakeNowPlaying({required this.available});

  final bool available;

  @override
  bool get isAvailable => available;

  @override
  Future<NowPlayingInfo?> currentlyPlaying() async => null;
}
