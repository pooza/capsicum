import 'package:capsicum/src/provider/server_config_provider.dart';
import 'package:capsicum/src/ui/widget/fitted_label_text.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// #1470: ローカル TL の呼び名はモロヘイヤの申告だけで決める。
void main() {
  group('localTimelineNameFor', () {
    test('Mastodon でデフォルトハッシュタグがあれば「このコミュニティ（#タグ）」', () {
      expect(
        localTimelineNameFor(
          defaultHashtag: 'delmulin',
          controllerType: 'mastodon',
        ),
        const LocalTimelineName('このコミュニティ（#delmulin）', '#delmulin'),
      );
    });

    test('Misskey ではデフォルトハッシュタグがあってもタグ名だけ', () {
      expect(
        localTimelineNameFor(
          defaultHashtag: 'delmulin',
          controllerType: 'misskey',
        ),
        const LocalTimelineName('#delmulin', '#delmulin'),
      );
    });

    test('⚠ デフォルトハッシュタグが無ければ Mastodon でも「ローカル」', () {
      for (final tag in [null, '']) {
        expect(
          localTimelineNameFor(defaultHashtag: tag, controllerType: 'mastodon'),
          const LocalTimelineName('ローカル', 'ローカル'),
          reason: '$tag',
        );
      }
    });

    test('モロヘイヤが無ければ「ローカル」', () {
      expect(localTimelineNameFor(), const LocalTimelineName('ローカル', 'ローカル'));
    });
  });

  group('FittedLabelText', () {
    Future<void> pump(WidgetTester tester, double width) => tester.pumpWidget(
      MaterialApp(
        home: Center(
          child: SizedBox(
            width: width,
            child: const FittedLabelText(
              full: 'このコミュニティ（#delmulin）',
              compact: '#delmulin',
              style: TextStyle(fontSize: 14),
            ),
          ),
        ),
      ),
    );

    testWidgets('収まる幅なら長い呼び名', (tester) async {
      await pump(tester, 600);
      expect(find.text('このコミュニティ（#delmulin）'), findsOneWidget);
      expect(find.text('#delmulin'), findsNothing);
    });

    testWidgets('⚠ 収まらない幅なら短い呼び名', (tester) async {
      await pump(tester, 120);
      expect(find.text('#delmulin'), findsOneWidget);
      expect(find.text('このコミュニティ（#delmulin）'), findsNothing);
    });
  });
}
