import 'package:capsicum/src/service/compose_draft_store.dart';
import 'package:capsicum/src/ui/util/post_scope_display.dart';
import 'package:flutter_test/flutter_test.dart';

/// 下書きを戻すときの「ローカルのみ」（v2.17 のリリース PR #1460 の Codex P2）。
///
/// ⚠⚠ 触っていない下書きの `false` が、既定の「ローカルのみ」を上書きして
/// **公開で送られていた**。#1440 より前の版は Akkoma の既定を読めなかったので、
/// 更新した直後の下書きはみなこの形になる。
void main() {
  group('localOnlyToRestore', () {
    test('⚠⚠ 選んでいなければ、下書きの false より既定の true を使う', () {
      expect(
        localOnlyToRestore(
          chosen: false,
          saved: false,
          current: true,
          allowedWithScope: true,
        ),
        isTrue,
      );
    });

    test('選んでいれば、既定より下書きの値を使う', () {
      expect(
        localOnlyToRestore(
          chosen: true,
          saved: false,
          current: true,
          allowedWithScope: true,
        ),
        isFalse,
      );
      expect(
        localOnlyToRestore(
          chosen: true,
          saved: true,
          current: false,
          allowedWithScope: true,
        ),
        isTrue,
      );
    });

    test('⚠ 戻した公開範囲と組み合わせられなければ外す（Akkoma は公開だけ）', () {
      for (final chosen in [true, false]) {
        expect(
          localOnlyToRestore(
            chosen: chosen,
            saved: true,
            current: true,
            allowedWithScope: false,
          ),
          isFalse,
          reason: 'chosen=$chosen',
        );
      }
    });
  });

  group('下書きの印', () {
    test('ローカルのみを選んだ印が無いスロットは「選んでいない」', () {
      const draft = ComposeDraft(
        text: 'a',
        cwText: '',
        cwEnabled: false,
        attachmentCount: 0,
        chosen: {ComposeDraftStore.chosenScope},
      );
      expect(draft.isChosen(ComposeDraftStore.chosenLocalOnly), isFalse);
    });

    test('⚠ 印の無い旧スロットは「選んだ」に倒す（#964 の守りを外さない）', () {
      const draft = ComposeDraft(
        text: 'a',
        cwText: '',
        cwEnabled: false,
        attachmentCount: 0,
      );
      expect(draft.isChosen(ComposeDraftStore.chosenLocalOnly), isTrue);
    });
  });
}
