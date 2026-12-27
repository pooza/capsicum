import 'dart:io';

import 'package:capsicum/src/model/account.dart';
import 'package:capsicum/src/model/account_key.dart';
import 'package:capsicum/src/provider/account_manager_provider.dart';
import 'package:capsicum/src/service/compose_draft_attachment.dart';
import 'package:capsicum/src/service/compose_draft_store.dart';
import 'package:capsicum/src/ui/screen/compose_screen.dart';
import 'package:capsicum/src/ui/util/shortcode_warning_controller.dart';
import 'package:capsicum/src/ui/widget/direct_recipients_row.dart';
import 'package:capsicum/src/util/shared_preferences_cache.dart';
import 'package:capsicum_backends/capsicum_backends.dart';
import 'package:capsicum_core/capsicum_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// #1480: どの開き方でも「書く → 閉じる → 開き直すと戻る」こと。
///
/// 投稿フォームを実際に開いて閉じる。以前は返信・引用・再編集・投稿バーから
/// 広げたときに自動保存が働かず、書いた本文が黙って消えていた。
const _me = User(id: 'me', username: 'pooza', host: 'local.example');

Post _post(String id, {String? content, String? inReplyToId}) => Post(
  id: id,
  postedAt: DateTime(2026, 12, 24),
  author: const User(id: 'a1', username: 'alice', host: 'local.example'),
  content: content ?? '相手の投稿',
  inReplyToId: inReplyToId,
);

void main() {
  late Account account;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    initSharedPreferencesCache(await SharedPreferences.getInstance());
    account = Account(
      key: const AccountKey(
        type: BackendType.mastodon,
        host: 'local.example',
        username: 'pooza',
      ),
      adapter: await MastodonAdapter.create('local.example'),
      user: _me,
      userSecret: const UserSecret(accessToken: 'token'),
    );
  });

  final navigator = GlobalKey<NavigatorState>();

  Future<void> open(WidgetTester tester, ComposeScreen screen) async {
    navigator.currentState!.push(
      MaterialPageRoute<void>(builder: (_) => screen),
    );
    await tester.pumpAndSettle();
  }

  Future<void> close(WidgetTester tester) async {
    await navigator.currentState!.maybePop();
    await tester.pumpAndSettle();
    expect(find.byType(ComposeScreen), findsNothing);
  }

  Future<void> start(WidgetTester tester) => tester.pumpWidget(
    ProviderScope(
      overrides: [currentAccountProvider.overrideWithValue(account)],
      child: MaterialApp(navigatorKey: navigator, home: const Scaffold()),
    ),
  );

  Finder body() => find.byWidgetPredicate(
    (w) => w is TextField && w.controller is ShortcodeWarningController,
  );
  String text(WidgetTester tester) =>
      tester.widget<TextField>(body()).controller!.text;

  /// 本文の先頭に書き足す（引き継いだメンションやタグは残す）。
  Future<void> write(WidgetTester tester, String added) async {
    await tester.enterText(body(), '$added${text(tester)}');
    await tester.pump();
  }

  final entries = <String, ComposeScreen Function()>{
    '新規': () => const ComposeScreen(),
    '返信': () => ComposeScreen(replyTo: _post('p1')),
    '引用': () => ComposeScreen(quoteTo: _post('p1')),
    'ハッシュタグの TL': () => const ComposeScreen(hashtags: ['precure']),
    '投稿バー': () => const ComposeScreen(initialText: '打ちかけ'),
  };
  for (final MapEntry(key: name, value: build) in entries.entries) {
    testWidgets('$name: 閉じて開き直すと戻る', (tester) async {
      await start(tester);
      await open(tester, build());
      // 投稿バーは「打ちかけ」の続きを、ほかはタグやメンションの前に書く。
      await tester.enterText(
        body(),
        name == '投稿バー' ? '${text(tester)}書きかけの本文' : '書きかけの本文 ${text(tester)}',
      );
      final written = text(tester);
      await close(tester);

      await open(tester, build());
      expect(text(tester), written);
    });

    testWidgets('$name: 書かずに閉じたら、復元の案内を出さない', (tester) async {
      await start(tester);
      await open(tester, build());
      await close(tester);

      await open(tester, build());
      expect(find.textContaining('復元しました'), findsNothing);
    });

    testWidgets('$name: 書いているあいだに、自動保存した時刻が出る', (tester) async {
      await start(tester);
      await open(tester, build());
      await tester.enterText(body(), '${text(tester)}書きかけ');
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      expect(find.textContaining('自動保存 '), findsOneWidget);
    });
  }

  testWidgets('別の投稿への返信・引用とは混ざらない', (tester) async {
    await start(tester);
    await open(tester, ComposeScreen(quoteTo: _post('p1')));
    await write(tester, 'p1 への引用');
    await close(tester);

    await open(tester, ComposeScreen(quoteTo: _post('p2')));
    expect(text(tester), isNot(contains('p1 への引用')));
    await close(tester);
    await open(tester, ComposeScreen(replyTo: _post('p1')));
    expect(text(tester), isNot(contains('p1 への引用')));
    await close(tester);
    await open(tester, const ComposeScreen());
    expect(text(tester), isEmpty);
  });

  testWidgets('⚠⚠ 本文が入った状態で開いても、先の書きかけは失われない', (tester) async {
    await start(tester);
    await open(tester, const ComposeScreen());
    await write(tester, '先に書いていた長文');
    await close(tester);

    // 開いて閉じただけでは、置き場に触らない。
    await open(tester, const ComposeScreen(initialText: '実況'));
    expect(text(tester), '実況');
    await close(tester);
    await open(tester, const ComposeScreen());
    expect(text(tester), '先に書いていた長文');
    await close(tester);

    // 書いたら、先の書きかけは退避して案内する。
    await open(tester, const ComposeScreen(initialText: '実況'));
    await tester.enterText(body(), '実況の続き');
    await close(tester);
    await open(tester, const ComposeScreen());
    expect(text(tester), '実況の続き');
    expect(find.text('ほかの書きかけ 1 件'), findsOneWidget);

    await tester.tap(find.text('ほかの書きかけ 1 件'));
    await tester.pumpAndSettle();
    expect(find.text('先に書いていた長文'), findsOneWidget);
  });

  testWidgets('削除して再編集: 変えずに閉じても文面が残る', (tester) async {
    await start(tester);
    await open(tester, ComposeScreen(redraft: _post('old', content: '消した投稿')));
    expect(text(tester), '消した投稿');
    await close(tester);

    await open(tester, const ComposeScreen());
    expect(text(tester), '消した投稿');
  });

  testWidgets('⚠⚠ Misskey: 外した宛先は、開き直しても生き返らない', (tester) async {
    account = Account(
      key: const AccountKey(
        type: BackendType.misskey,
        host: 'local.example',
        username: 'pooza',
      ),
      adapter: await MisskeyAdapter.create('local.example'),
      user: _me,
      userSecret: const UserSecret(accessToken: 'token'),
    );
    final direct = Post(
      id: 'p1',
      postedAt: DateTime(2026, 12, 24),
      author: const User(id: 'a1', username: 'alice', host: 'local.example'),
      content: '相手の投稿',
      scope: PostScope.direct,
      visibleUserIds: const ['a1', 'u2', 'me'],
    );
    List<String> recipients() => tester
        .widget<DirectRecipientsRow>(find.byType(DirectRecipientsRow))
        .recipients
        .map((r) => r.id)
        .toList();

    await start(tester);
    await open(tester, ComposeScreen(replyTo: direct));
    expect(recipients(), containsAll(['a1', 'u2']));
    await tester.enterText(body(), '返信');
    tester
        .widget<DirectRecipientsRow>(find.byType(DirectRecipientsRow))
        .onRemove('u2');
    await tester.pump();
    await close(tester);

    await open(tester, ComposeScreen(replyTo: direct));
    expect(text(tester), '返信');
    expect(recipients(), ['a1']);
  });

  testWidgets('消した返信のメンションは、開き直しても生き返らない', (tester) async {
    await start(tester);
    await open(tester, ComposeScreen(replyTo: _post('p1')));
    expect(text(tester), contains('@alice'));
    await tester.enterText(body(), 'メンション無しの返信');
    await close(tester);

    await open(tester, ComposeScreen(replyTo: _post('p1')));
    expect(text(tester), 'メンション無しの返信');
  });

  testWidgets('⚠⚠ 重ねて開いても、下のフォームの続きと上の書きかけの両方が残る', (tester) async {
    await start(tester);
    await open(tester, const ComposeScreen());
    await tester.enterText(body(), '下の本文');
    await tester.pump(const Duration(seconds: 5));

    await open(tester, const ComposeScreen(initialText: '上'));
    await tester.enterText(body(), '上の本文');
    await tester.pump(const Duration(seconds: 5));
    await navigator.currentState!.maybePop();
    await tester.pumpAndSettle();

    await tester.enterText(body(), '下の本文の続き');
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    expect(find.textContaining('自動保存は停止中'), findsNothing);
    await close(tester);

    await open(tester, const ComposeScreen());
    expect(text(tester), '上の本文');
    await tester.tap(find.text('ほかの書きかけ 1 件'));
    await tester.pumpAndSettle();
    expect(find.text('下の本文の続き'), findsOneWidget);
  });

  testWidgets('ハッシュタグの TL から開いて閉じるだけでは、書きかけにタグが溜まらない', (tester) async {
    await start(tester);
    await open(tester, const ComposeScreen());
    await write(tester, '書きかけ');
    await close(tester);
    for (final tag in ['precure', 'delmulin']) {
      await open(tester, ComposeScreen(hashtags: [tag]));
      expect(text(tester), contains('#$tag'));
      await close(tester);
    }
    await open(tester, const ComposeScreen());
    expect(text(tester), '書きかけ');
  });

  testWidgets('「ほかの書きかけ」の削除は、確かめてから', (tester) async {
    await start(tester);
    await open(tester, const ComposeScreen());
    await write(tester, '先');
    await close(tester);
    await open(tester, const ComposeScreen(initialText: '後'));
    await write(tester, '書き足し');
    await close(tester);
    await open(tester, const ComposeScreen());
    await tester.tap(find.text('ほかの書きかけ 1 件'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('削除'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('キャンセル'));
    await tester.pumpAndSettle();
    expect(find.text('先'), findsOneWidget);
    await tester.tap(find.byTooltip('削除'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TextButton, '削除'));
    await tester.pumpAndSettle();
    expect(find.textContaining('ほかの書きかけ'), findsNothing);
  });

  testWidgets('⚠⚠ 戻した添付を全部外して閉じたら、開き直しても戻らない', (tester) async {
    final dir = Directory.systemTemp.createTempSync('compose_draft');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/a.txt')..writeAsStringSync('a');
    ComposeDraftStore store() =>
        ComposeDraftStore(accountKey: account.key.toStorageKey());
    await store().save(
      ComposeDraft(
        text: '本文',
        attachmentCount: 1,
        attachments: [ComposeDraftAttachment(path: file.path, name: 'a.txt')],
      ),
      now: DateTime.now(),
    );

    await start(tester);
    await tester.runAsync(() async {
      navigator.currentState!.push(
        MaterialPageRoute<void>(builder: (_) => const ComposeScreen()),
      );
      await tester.pump();
      await Future<void>.delayed(const Duration(milliseconds: 300));
    });
    await tester.pumpAndSettle();
    final remove = find.descendant(
      of: find.byType(ComposeScreen),
      matching: find.byIcon(Icons.close),
    );
    expect(text(tester), '本文');
    expect(remove, findsOneWidget, reason: '添付が戻っていない');
    await tester.tap(remove);
    await tester.pump();
    await close(tester);

    final saved = (await store().restore())!;
    expect(saved.text, '本文');
    expect(saved.attachmentCount, 0);
  });
}
