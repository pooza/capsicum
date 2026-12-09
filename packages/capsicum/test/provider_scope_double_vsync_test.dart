import 'package:capsicum/src/ui/util/provider_scope_carrier.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

/// #1456: 開いた側と同じコンテナで投稿フォームを包み直すと、フォームを閉じる
/// フレームで debug の表明（`Only one task can be scheduled at a time`）が落ちる。
///
/// flutter_riverpod 2.6.1 は、1 つのコンテナに付いた `UncontrolledProviderScope`
/// 全部へ予約を配り、最初に組み立て直されたスコープが 1 回だけ実行する。閉じる
/// フレームで、木から外れかけのフォームのスコープは 1 回目の予約を抱えたまま
/// 組み立て直されず、同じフレームの 2 回目の予約で表明が落ちる。
final _show = StateProvider<bool>((ref) => true);
final _counter = Provider<int>((ref) => 0);
final _disposable = Provider.autoDispose<int>((ref) => 1);

Widget _app() {
  final router = GoRouter(
    routes: [
      GoRoute(path: '/', builder: (context, state) => const _Home()),
      GoRoute(
        path: '/compose',
        // ⚠ 閉じるアニメーションを 0 にして、外れるフレームを決め打ちにする。
        pageBuilder: (context, state) => NoTransitionPage(
          child: withExtraProviderScope(state.extra, const _Compose()),
        ),
      ),
    ],
  );
  return ProviderScope(child: MaterialApp.router(routerConfig: router));
}

class _Home extends ConsumerWidget {
  const _Home();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    ref.watch(_counter);
    // 閉じたあと、使わなくなった autoDispose を手放す（2 回目の予約）。
    final value = ref.watch(_show) ? ref.watch(_disposable) : 0;
    return Scaffold(
      body: TextButton(
        onPressed: () =>
            context.push('/compose', extra: extraWithProviderScope(context)),
        child: Text('open:$value'),
      ),
    );
  }
}

class _Compose extends ConsumerWidget {
  const _Compose();

  @override
  Widget build(BuildContext context, WidgetRef ref) => Scaffold(
    body: TextButton(
      onPressed: () {
        ref.invalidate(_counter); // 1 回目の予約
        ref.read(_show.notifier).state = false;
        context.pop();
      },
      child: const Text('post'),
    ),
  );
}

void main() {
  testWidgets('⚠⚠ 開いた側と同じコンテナなら、閉じるときに予約の表明が落ちない', (tester) async {
    await tester.pumpWidget(_app());
    await tester.tap(find.text('open:1'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('post'));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(find.text('open:0'), findsOneWidget);
  });

  testWidgets('同じコンテナなら、スコープを包み直さない', (tester) async {
    await tester.pumpWidget(_app());
    await tester.tap(find.text('open:1'));
    await tester.pumpAndSettle();

    expect(
      find.ancestor(
        of: find.byType(_Compose),
        matching: find.byType(UncontrolledProviderScope),
      ),
      findsOneWidget, // ルートの ProviderScope のぶんだけ
    );
  });
}
