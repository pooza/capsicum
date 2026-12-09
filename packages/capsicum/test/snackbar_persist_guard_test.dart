import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'support/dart_source.dart';
import 'support/source_files.dart';

/// 消える時間を決めた、ボタン付きの帯は `persist:` を書く（v2.17 の撮影で見つけた）。
///
/// Flutter の `SnackBar` は `persist = persist ?? action != null` で、**action を
/// 持つ帯は既定で時間では消えない**。`duration:` を書いても効かず、利用者が払う
/// まで出たままになる。
///
/// ⚠ 実際に 3 か所あった。画像の編集の「元に戻す」（image_overlay_screen.dart・
/// 先に気付いて `persist: false` を書いていた）、ストアの新しい版の知らせ
/// （home_screen.dart・#1416 / #641）、実況を隠しているときの「投稿しました」
/// （livecure_snackbar.dart）。後の 2 つは 8 秒で消えるつもりで出しっぱなしだった。
///
/// 当てるのは `duration:` と `action:` を**両方**持つ `SnackBar(` だけ。⚠
/// `duration:` を書いていない帯（Spotify の再連携の案内など）は、出しっぱなしでも
/// 意図と食い違わないので見ない。`persist: true` と書いてあれば、出しっぱなしを
/// 選んだものとして通す。

/// [source] の中の、`duration:` と `action:` を持つのに `persist:` を書いていない
/// `SnackBar(` の行番号を返す。
List<int> findTimedActionSnackBarsWithoutPersist(String source) {
  final masked = maskStrings(maskComments(source));
  final found = <int>[];
  for (final m in RegExp(r'\bSnackBar\(').allMatches(masked)) {
    final open = m.end - 1;
    final close = matchingCloseParen(masked, open);
    if (close < 0) continue;
    final args = masked.substring(open + 1, close);
    if (topLevelArgumentValue(args, 'duration') == null) continue;
    if (topLevelArgumentValue(args, 'action') == null) continue;
    if (topLevelArgumentValue(args, 'persist') != null) continue;
    found.add('\n'.allMatches(masked.substring(0, m.start)).length + 1);
  }
  return found;
}

void main() {
  final files = sourceFiles('lib');

  String nameOf(File f) => f.uri.pathSegments.last;

  test('走査が空振りしていない', () {
    expect(files.length, greaterThan(200));
    final timedAction = <String>[];
    for (final f in files) {
      final masked = maskStrings(maskComments(f.readAsStringSync()));
      for (final m in RegExp(r'\bSnackBar\(').allMatches(masked)) {
        final close = matchingCloseParen(masked, m.end - 1);
        if (close < 0) continue;
        final args = masked.substring(m.end, close);
        if (topLevelArgumentValue(args, 'duration') != null &&
            topLevelArgumentValue(args, 'action') != null) {
          timedAction.add(nameOf(f));
        }
      }
    }
    // 既知の 3 か所が母数に入っていること（「どれも当たらない」で緑にしない）。
    expect(
      timedAction,
      containsAll([
        'home_screen.dart',
        'livecure_snackbar.dart',
        'image_overlay_screen.dart',
      ]),
    );
  });

  test('時間を決めたボタン付きの帯は、persist を書いている', () {
    final offenders = <String>[];
    for (final f in files) {
      for (final line in findTimedActionSnackBarsWithoutPersist(
        f.readAsStringSync(),
      )) {
        offenders.add('${nameOf(f)}:$line');
      }
    }
    expect(
      offenders,
      isEmpty,
      reason:
          'action 付きの SnackBar は Flutter の既定で時間では消えない。'
          '8 秒などで消すなら persist: false を書く',
    );
  });

  group('判定', () {
    test('duration と action があって persist が無いものを拾う', () {
      const src = '''
void f() {
  m.showSnackBar(
    SnackBar(
      content: Text('a'),
      duration: const Duration(seconds: 8),
      action: SnackBarAction(label: 'b', onPressed: () {}),
    ),
  );
}
''';
      expect(findTimedActionSnackBarsWithoutPersist(src), [3]);
    });

    test('persist を書いていれば通す（false でも true でも）', () {
      const src = '''
final a = SnackBar(duration: d, persist: false, action: x, content: c);
final b = SnackBar(duration: d, persist: true, action: x, content: c);
''';
      expect(findTimedActionSnackBarsWithoutPersist(src), isEmpty);
    });

    test('duration か action の片方しか無いものは見ない', () {
      const src = '''
final a = SnackBar(content: c, action: SnackBarAction(label: 'x', onPressed: f));
final b = SnackBar(content: c, duration: const Duration(seconds: 3));
''';
      expect(findTimedActionSnackBarsWithoutPersist(src), isEmpty);
    });

    test('入れ子の action: は数えない（トップレベルの引数だけを見る）', () {
      const src = '''
final a = SnackBar(
  duration: d,
  content: Builder(builder: (c) => Foo(action: x)),
);
''';
      expect(findTimedActionSnackBarsWithoutPersist(src), isEmpty);
    });

    test('コメントと文字列の中は見ない', () {
      const src = '''
// SnackBar(duration: d, action: x)
final s = 'SnackBar(duration: d, action: x)';
''';
      expect(findTimedActionSnackBarsWithoutPersist(src), isEmpty);
    });
  });
}
