import 'dart:async';

import 'package:capsicum/src/model/account.dart';
import 'package:capsicum/src/model/account_key.dart';
import 'package:capsicum/src/ui/util/annual_report_link.dart';
import 'package:capsicum_backends/capsicum_backends.dart';
import 'package:capsicum_core/capsicum_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

/// #1467 の v2.18 リリース前レビュー: 待機のダイアログの閉じ方と再入。
class _Adapter extends Mock
    implements DecentralizedBackendAdapter, AnnualReportSupport {
  final pending = <Completer<AnnualReportState?>>[];

  @override
  Future<AnnualReportState?> getAnnualReportState(int year) {
    final c = Completer<AnnualReportState?>();
    pending.add(c);
    return c.future;
  }

  @override
  Future<void> generateAnnualReport(int year) async {}

  @override
  Future<Uri?> getAnnualReportShareUrl(int year) async => null;
}

void main() {
  late _Adapter adapter;
  late Account account;
  final navKey = GlobalKey<NavigatorState>();

  setUp(() {
    adapter = _Adapter();
    account = Account(
      key: const AccountKey(
        type: BackendType.mastodon,
        host: 'mstdn.example',
        username: 'me',
      ),
      adapter: adapter,
      user: const User(id: 'me', username: 'me'),
      userSecret: const UserSecret(accessToken: 'token'),
    );
  });

  Future<BuildContext> pumpHost(WidgetTester tester) async {
    late BuildContext ctx;
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          navigatorKey: navKey,
          home: Scaffold(
            body: Builder(
              builder: (c) {
                ctx = c;
                return const SizedBox();
              },
            ),
          ),
        ),
      ),
    );
    return ctx;
  }

  testWidgets('⚠⚠ 閉じるのは自分のダイアログ（上に積まれた画面を閉じない）', (tester) async {
    final ctx = await pumpHost(tester);
    unawaited(openAnnualReport(ctx, account));
    await tester.pump();
    expect(find.textContaining('を準備しています'), findsOneWidget);

    // 待つ間に別の画面が上に積まれる（通知のタップなど）。
    unawaited(
      navKey.currentState!.push(
        MaterialPageRoute<void>(
          builder: (_) => const Scaffold(body: Text('上の画面')),
        ),
      ),
    );
    await tester.pumpAndSettle();

    adapter.pending.single.complete(AnnualReportState.ineligible);
    await tester.pumpAndSettle();
    expect(find.text('上の画面'), findsOneWidget);
    expect(find.textContaining('を準備しています'), findsNothing);
  });

  testWidgets('⚠⚠ 最初のフレームより前に失敗しても、ダイアログを残さない', (tester) async {
    final ctx = await pumpHost(tester);
    final done = openAnnualReport(ctx, account);
    // pump せずに失敗させる（圏外で接続エラーがすぐ返る形）。
    adapter.pending.single.complete(AnnualReportState.ineligible);
    await tester.runAsync(() => done);
    await tester.pumpAndSettle();
    expect(find.textContaining('を準備しています'), findsNothing);
    expect(find.text('今は Wrapstodon を見られません'), findsOneWidget);
  });

  testWidgets('⚠ キャンセルした直後に押し直せる（後始末を待たない）', (tester) async {
    final ctx = await pumpHost(tester);
    unawaited(openAnnualReport(ctx, account));
    // ⚠ スピナーが回り続けるので pumpAndSettle は使えない。
    await tester.pump(const Duration(milliseconds: 500));
    await tester.tap(find.text('キャンセル'));
    await tester.pump(const Duration(milliseconds: 500));
    // 1 本目の問い合わせはまだ返っていない。
    expect(adapter.pending.single.isCompleted, isFalse);
    unawaited(openAnnualReport(ctx, account));
    await tester.pump();
    expect(adapter.pending, hasLength(2));
    expect(find.textContaining('を準備しています'), findsOneWidget);

    // ⚠ 1 本目が後から返っても、2 本目のガードは外れない（Codex P2）。
    adapter.pending.first.complete(AnnualReportState.ineligible);
    await tester.pump();
    unawaited(openAnnualReport(ctx, account));
    await tester.pump();
    expect(adapter.pending, hasLength(2), reason: '3 本目は始めない');

    for (final c in adapter.pending.where((c) => !c.isCompleted)) {
      c.complete(AnnualReportState.ineligible);
    }
    await tester.pumpAndSettle();
  });

  testWidgets('⚠ 待っている間にもう一度押しても、2 つ目は始めない', (tester) async {
    final ctx = await pumpHost(tester);
    unawaited(openAnnualReport(ctx, account));
    await tester.pump();
    unawaited(openAnnualReport(ctx, account));
    await tester.pump();
    expect(find.textContaining('を準備しています'), findsOneWidget);
    expect(adapter.pending, hasLength(1));

    adapter.pending.single.complete(AnnualReportState.ineligible);
    await tester.pumpAndSettle();
    // 終われば、また開ける。
    unawaited(openAnnualReport(ctx, account));
    await tester.pump();
    expect(adapter.pending, hasLength(2));
    adapter.pending.last.complete(AnnualReportState.ineligible);
    await tester.pumpAndSettle();
  });
}
