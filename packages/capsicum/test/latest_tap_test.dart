import 'package:capsicum/src/util/latest_tap.dart';
import 'package:flutter_test/flutter_test.dart';

/// #1461: お知らせのリアクションの「最後に押した分」を見分ける部品。
void main() {
  test('後から同じ対象を押すと、先の分は最後ではなくなる', () {
    final taps = LatestTapTracker<String>();
    final first = taps.begin('a');
    expect(first(), isTrue);
    final second = taps.begin('a');
    expect(first(), isFalse);
    expect(second(), isTrue);
  });

  test('別の対象は干渉しない', () {
    final taps = LatestTapTracker<(int, String)>();
    final a = taps.begin((1, 'x'));
    taps.begin((2, 'x'));
    expect(a(), isTrue);
  });
}
