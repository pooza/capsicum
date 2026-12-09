import 'dart:io';

import 'package:capsicum/src/ui/util/post_scope_display.dart';
import 'package:capsicum_core/capsicum_core.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/dart_source.dart';
import 'support/source_files.dart';

/// #1457: `PostDraft` を組むところは、公開範囲（`scope:`）と「ローカルのみ」
/// （`localOnly:`）を必ず渡す。
///
/// ⚠⚠ **省くと `PostDraft` の初期値（公開）で送る。**簡易投稿バーがそうなって
/// いて、既定をひかえめ・フォロワー限定・ローカルのみにしている Mastodon /
/// Akkoma の利用者の投稿が公開で出ていた（#53 の仕様は「公開範囲はデフォルト値」）。
///
/// ⚠ 簡易投稿バーは、投稿フォームと同じ [accountDefaultScope] で既定を読む
/// （集約したものは「委譲していること」まで見る・docs/CLAUDE.md）。

const _barPath = 'lib/src/ui/widget/simple_post_bar.dart';
const _composePath = 'lib/src/ui/screen/compose_screen.dart';

final _draftCall = RegExp(r'(?<![\w.])PostDraft\(');

/// `PostDraft(` の呼び出しのうち、`scope:` か `localOnly:` を渡していないもの。
List<String> draftsWithoutScope(String source) {
  final masked = maskStrings(maskComments(source));
  final offenders = <String>[];
  for (final m in _draftCall.allMatches(masked)) {
    final open = m.end - 1;
    final close = matchingCloseParen(masked, open);
    if (close == -1) continue;
    final args = masked.substring(open + 1, close);
    final missing = [
      for (final name in ['scope', 'localOnly'])
        if (topLevelArgumentValue(args, name) == null) name,
    ];
    if (missing.isNotEmpty) {
      final line = '\n'.allMatches(masked.substring(0, open)).length + 1;
      offenders.add('$line: ${missing.join(', ')}');
    }
  }
  return offenders;
}

int countDrafts(String source) =>
    _draftCall.allMatches(maskStrings(maskComments(source))).length;

void main() {
  test('⚠⚠ PostDraft を組むところは、公開範囲とローカルのみを渡す', () {
    final offenders = <String>[];
    for (final file in sourceFiles('lib')) {
      for (final o in draftsWithoutScope(file.readAsStringSync())) {
        offenders.add('${file.path}:$o');
      }
    }
    expect(offenders, isEmpty);
  });

  test('⚠⚠ 簡易投稿バーと投稿フォームは、既定を accountDefaultScope で読む', () {
    for (final path in [_barPath, _composePath]) {
      final source = maskComments(File(path).readAsStringSync());
      expect(source, contains('accountDefaultScope('), reason: path);
    }
  });

  group('空振りしていない', () {
    test('既知の呼び出し（簡易投稿バー・投稿フォーム）を数えている', () {
      expect(countDrafts(File(_barPath).readAsStringSync()), 1);
      expect(
        countDrafts(File(_composePath).readAsStringSync()),
        greaterThanOrEqualTo(2),
      );
    });
  });

  group('判定', () {
    test('省いた形を拾う', () {
      expect(draftsWithoutScope('f() => PostDraft(content: c);'), hasLength(1));
      expect(draftsWithoutScope('f() => PostDraft(content: c, scope: s);'), [
        '1: localOnly',
      ]);
    });

    test('渡している形は拾わない', () {
      expect(
        draftsWithoutScope(
          'f() => PostDraft(content: c, scope: s, localOnly: l);',
        ),
        isEmpty,
      );
    });

    test('入れ子の同名の引数は数えない', () {
      expect(
        draftsWithoutScope(
          'f() => PostDraft(content: g(scope: s, localOnly: l));',
        ),
        hasLength(1),
      );
    });

    test('コメントと文字列の中は拾わない', () {
      expect(
        draftsWithoutScope(
          "// PostDraft(content: c)\nconst s = 'PostDraft(content: c)';",
        ),
        isEmpty,
      );
    });
  });

  group('accountDefaultScope', () {
    test('サーバーが既定を返さなければ fallback', () {
      final d = accountDefaultScope(
        null,
        null,
        fallback: PostScope.followersOnly,
      );
      expect(d.scope, PostScope.followersOnly);
      expect(d.localOnly, isFalse);
    });
  });
}
