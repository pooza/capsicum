import 'dart:async';

import 'package:capsicum/src/ui/util/provider_scope_carrier.dart';
import 'package:capsicum/src/ui/widget/hover_users_overlay.dart';
import 'package:capsicum/src/ui/widget/user_avatar.dart';
import 'package:capsicum/src/util/shared_preferences_cache.dart';
import 'package:capsicum_core/capsicum_core.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// #1432: 「誰がやったか」のツールチップは、件数と矛盾することを言わない。
class _Chip extends ConsumerStatefulWidget {
  const _Chip({required this.cacheKey, required this.fetch});
  final String cacheKey;
  final Future<List<User>> Function() fetch;

  @override
  ConsumerState<_Chip> createState() => _ChipState();
}

class _ChipState extends ConsumerState<_Chip> with HoverUsersOverlay {
  @override
  void dispose() {
    disposeHover();
    super.dispose();
  }

  @override
  Future<List<User>>? hoverFetch() => widget.fetch();
  @override
  String get hoverCacheKey => widget.cacheKey;
  @override
  int get hoverTotalCount => 4;
  @override
  String? get hoverFallbackHost => null;

  @override
  Widget build(BuildContext context) => MouseRegion(
    onEnter: (_) => hoverEnter(),
    onExit: (_) => hoverExit(),
    child: const SizedBox(width: 80, height: 20, child: Text('お気に入り 4')),
  );
}

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    initSharedPreferencesCache(await SharedPreferences.getInstance());
  });

  Future<TestGesture> pump(
    WidgetTester tester,
    String key,
    Future<List<User>> Function() fetch,
  ) async {
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: Scaffold(
            body: Center(
              child: _Chip(cacheKey: key, fetch: fetch),
            ),
          ),
        ),
      ),
    );
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);
    return mouse;
  }

  Future<void> enter(WidgetTester tester, TestGesture mouse) async {
    await mouse.moveTo(tester.getCenter(find.byType(_Chip)));
    await tester.pump(const Duration(milliseconds: 400));
  }

  // ツールチップが出たかは、チップのほかに文字が出たかで見る。
  int texts() => find.byType(Text).evaluate().length;

  const alice = User(id: 'u1', username: 'alice', displayName: 'アリス');

  testWidgets('一覧が空なら何も出さない。待つ間の「読み込み中」も、キャッシュ後も', (tester) async {
    final completer = Completer<List<User>>();
    final mouse = await pump(tester, 'empty', () => completer.future);
    await enter(tester, mouse);
    expect(texts(), 1, reason: '取得を待つ間に出さない');
    completer.complete(const []);
    await tester.pump();
    await tester.pump();
    expect(texts(), 1, reason: '空で出さない');

    await mouse.moveTo(Offset.zero);
    await tester.pump();
    await enter(tester, mouse);
    expect(texts(), 1, reason: 'キャッシュから読んでも出さない');
  });

  testWidgets('人がいれば従来どおり出し、離れたら消える', (tester) async {
    final mouse = await pump(tester, 'some', () async => const [alice]);
    await enter(tester, mouse);
    await tester.pump();
    expect(find.text('ほか 3 人'), findsOneWidget);
    expect(find.textContaining('リアクション'), findsNothing);
    await mouse.moveTo(Offset.zero);
    await tester.pump();
    expect(find.text('ほか 3 人'), findsNothing);
  });

  testWidgets('待つ間に離れたら出さない。戻っていれば出す', (tester) async {
    final completer = Completer<List<User>>();
    var calls = 0;
    final mouse = await pump(tester, 'left', () {
      calls++;
      return completer.future;
    });
    await enter(tester, mouse);
    await mouse.moveTo(Offset.zero);
    await tester.pump();
    await enter(tester, mouse);
    expect(calls, 1, reason: '飛行中に 2 本目を出さない');
    await mouse.moveTo(Offset.zero);
    await tester.pump();
    completer.complete(const [alice]);
    await tester.pump();
    await tester.pump();
    expect(texts(), 1, reason: '離れているので出さない');
    await enter(tester, mouse);
    expect(find.text('ほか 3 人'), findsOneWidget);
  });

  testWidgets('取得に失敗したらそう言う', (tester) async {
    final mouse = await pump(
      tester,
      'failed',
      () async => throw Exception('boom'),
    );
    await enter(tester, mouse);
    await tester.pump();
    expect(find.text('取得できませんでした'), findsOneWidget);
  });

  // #1438: Overlay はカラムの ProviderScope の外に積まれる。何もしないと、
  // アイコンの形がカラムではなく現在のアカウント（ルート）で決まる。
  testWidgets('⚠ 一覧のアイコンは、開いたカラムのスコープで描く', (tester) async {
    final column = ProviderContainer();
    addTearDown(column.dispose);
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: Scaffold(
            body: Center(
              child: carryProviderScope(
                column,
                _Chip(cacheKey: 'scope', fetch: () async => const [alice]),
              ),
            ),
          ),
        ),
      ),
    );
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);
    await enter(tester, mouse);
    await tester.pump();

    final avatar = find.byType(UserAvatar);
    expect(avatar, findsOneWidget, reason: '一覧が出ていない（前提が崩れた）');
    expect(
      ProviderScope.containerOf(tester.element(avatar)),
      same(column),
      reason: 'Overlay の中身がカラムのスコープの外で描かれている',
    );
  });
}
