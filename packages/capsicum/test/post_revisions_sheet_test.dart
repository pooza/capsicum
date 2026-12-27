import 'package:capsicum/src/ui/widget/post_revisions_sheet.dart';
import 'package:capsicum/src/util/shared_preferences_cache.dart';
import 'package:capsicum_backends/capsicum_backends.dart';
import 'package:capsicum_core/capsicum_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// #1454: 投稿の更新履歴。
class _Mastodon extends Mock implements MastodonAdapter {}

class _Misskey extends Mock implements MisskeyAdapter {}

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    initSharedPreferencesCache(await SharedPreferences.getInstance());
  });

  Future<void> pump(
    WidgetTester tester,
    Future<List<PostRevision>> Function() load,
  ) async {
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: Scaffold(body: PostRevisionsSheet(load: load)),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  PostRevision revision(int hour, String text, {String? cw}) => PostRevision(
    createdAt: DateTime(2026, 12, 1, hour),
    content: '<p>$text</p>',
    spoilerText: cw,
  );

  testWidgets('新しい順に並べ、最初の投稿と今の内容が分かる', (tester) async {
    await pump(
      tester,
      () async => [revision(1, 'いち'), revision(2, 'に'), revision(3, 'さん')],
    );
    double y(String text) =>
        tester.getTopLeft(find.textContaining(text, findRichText: true)).dy;
    expect(y('今の内容'), lessThan(y('さん')));
    expect(y('さん'), lessThan(y('1 回目の更新')));
    expect(y('に'), lessThan(y('最初の投稿')));
    expect(y('最初の投稿'), lessThan(y('いち')));
  });

  testWidgets('⚠ 閲覧注意の付いた版は、本文を畳んで出す', (tester) async {
    await pump(tester, () async => [revision(1, '犯人は', cw: 'ネタバレ')]);
    expect(find.textContaining('ネタバレ', findRichText: true), findsOneWidget);
    expect(find.textContaining('犯人は', findRichText: true), findsNothing);
    await tester.tap(find.text('続きを表示'));
    await tester.pumpAndSettle();
    expect(find.textContaining('犯人は', findRichText: true), findsOneWidget);
  });

  testWidgets('1 件だけなら今の内容と出し、以前の版が無いことを伝える', (tester) async {
    await pump(tester, () async => [revision(1, 'いち')]);
    expect(find.textContaining('今の内容'), findsOneWidget);
    expect(find.textContaining('最初の投稿'), findsNothing);
    expect(find.text('以前の内容は、このサーバーに残っていません。'), findsOneWidget);
  });

  testWidgets('取れなかったら、その場で再試行できる', (tester) async {
    var calls = 0;
    await pump(tester, () async {
      if (calls++ == 0) throw StateError('boom');
      return [revision(1, 'いち')];
    });
    expect(find.text('更新履歴を取得できませんでした'), findsOneWidget);
    await tester.tap(find.text('再試行'));
    await tester.pumpAndSettle();
    expect(find.textContaining('いち', findRichText: true), findsOneWidget);
  });

  test('入口は、口のあるサーバーの編集済みの投稿にだけ出す', () {
    Post post({DateTime? editedAt}) => Post(
      id: '1',
      postedAt: DateTime(2026),
      author: const User(id: '1', username: 'a'),
      editedAt: editedAt,
    );
    final edited = post(editedAt: DateTime(2026, 2));
    expect(canShowPostRevisions(_Mastodon(), edited), isTrue);
    expect(canShowPostRevisions(_Mastodon(), post()), isFalse);
    expect(canShowPostRevisions(_Misskey(), edited), isFalse);
    expect(canShowPostRevisions(null, edited), isFalse);
  });
}
