import 'dart:async';

import 'package:capsicum/src/model/account.dart';
import 'package:capsicum/src/model/account_key.dart';
import 'package:capsicum/src/ui/widget/blocked_servers_view.dart';
import 'package:capsicum_backends/capsicum_backends.dart';
import 'package:capsicum_core/capsicum_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

/// #1455: ブロック / ミュート中のサーバーの一覧。
class _Adapter extends Mock implements DecentralizedBackendAdapter {}

class _Support with ServerBlockSupport {
  _Support(this.serverBlockKind, this.pages);

  @override
  final ServerBlockKind serverBlockKind;
  final List<List<String>> pages;
  final calls = <String>[];
  bool failBlock = false;
  Completer<void>? blocking;

  @override
  Future<({List<String> hosts, String? nextCursor})> getBlockedServers({
    String? cursor,
  }) async {
    final index = int.parse(cursor ?? '0');
    return (
      hosts: pages[index],
      nextCursor: index + 1 < pages.length ? '${index + 1}' : null,
    );
  }

  @override
  Future<void> blockServer(String host) async {
    calls.add('block $host');
    await blocking?.future;
    if (failBlock) throw StateError('boom');
  }

  @override
  Future<void> unblockServer(String host) async => calls.add('unblock $host');
}

void main() {
  Future<void> pump(WidgetTester tester, _Support support) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: BlockedServersView(
            account: Account(
              key: const AccountKey(
                type: BackendType.mastodon,
                host: 'mstdn.example',
                username: 'me',
              ),
              adapter: _Adapter(),
              user: const User(id: '1', username: 'me'),
              userSecret: const UserSecret(accessToken: 'token'),
            ),
            support: support,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> submit(WidgetTester tester, String text) async {
    await tester.enterText(find.byType(TextField), text);
    await tester.tap(find.widgetWithText(TextButton, 'ブロック'));
    await tester.pumpAndSettle();
  }

  testWidgets('続きを読み、解除した行は残して描き分ける', (tester) async {
    final support = _Support(ServerBlockKind.block, [
      ['a.example'],
      ['b.example'],
    ]);
    await pump(tester, support);
    expect(find.text('b.example'), findsNothing);
    await tester.tap(find.text('もっと見る'));
    await tester.pumpAndSettle();
    expect(find.text('b.example'), findsOneWidget);
    expect(find.text('もっと見る'), findsNothing);

    await tester.tap(find.text('ブロックを解除').first);
    await tester.pumpAndSettle();
    expect(support.calls, ['unblock a.example']);
    expect(find.text('解除しました'), findsOneWidget);
    expect(find.text('a.example'), findsOneWidget);
  });

  testWidgets('⚠ 読めない入力と自分のサーバーは送らず、理由を出す', (tester) async {
    final support = _Support(ServerBlockKind.block, [[]]);
    await pump(tester, support);
    expect(find.text('ブロック中のサーバーはありません'), findsOneWidget);
    await tester.tap(find.text('サーバーをブロック'));
    await tester.pumpAndSettle();
    expect(find.textContaining('解除しても戻りません'), findsOneWidget);

    await submit(tester, 'ただの文字');
    expect(find.text('サーバーのドメインを入力してください。'), findsOneWidget);
    await submit(tester, 'https://mstdn.example/');
    expect(find.text('自分のサーバーはブロックできません。'), findsOneWidget);
    expect(support.calls, isEmpty);

    await submit(tester, 'https://Bad.example/@x');
    expect(support.calls, ['block bad.example']);
    expect(find.text('bad.example'), findsOneWidget);
  });

  testWidgets('失敗したらダイアログを閉じず、一覧にも足さない', (tester) async {
    final support = _Support(ServerBlockKind.block, [[]])..failBlock = true;
    await pump(tester, support);
    await tester.tap(find.text('サーバーをブロック'));
    await tester.pumpAndSettle();
    await submit(tester, 'bad.example');
    expect(find.text('ブロックに失敗しました。'), findsOneWidget);
    expect(find.byType(AlertDialog), findsOneWidget);
  });

  testWidgets('Misskey では「ミュート」と呼び、フォローの話をしない', (tester) async {
    await pump(tester, _Support(ServerBlockKind.mute, [[]]));
    await tester.tap(find.text('サーバーをミュート'));
    await tester.pumpAndSettle();
    expect(find.textContaining('フォロー'), findsNothing);
    expect(find.textContaining('ブロック'), findsNothing);
  });

  testWidgets('⚠⚠ 送信中は閉じられない（取り消したように見せない）', (tester) async {
    final support = _Support(ServerBlockKind.block, [[]])
      ..blocking = Completer<void>();
    await pump(tester, support);
    await tester.tap(find.text('サーバーをブロック'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'c.example');
    await tester.tap(find.widgetWithText(TextButton, 'ブロック'));
    await tester.pump();
    await tester.tapAt(const Offset(5, 5));
    await tester.tap(find.text('キャンセル'));
    await tester.pump(const Duration(seconds: 1));
    expect(find.byType(AlertDialog), findsOneWidget);
    support.blocking!.complete();
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.text('c.example'), findsOneWidget);
  });
}
