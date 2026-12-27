import 'package:flutter_test/flutter_test.dart';

import 'support/dart_source.dart';
import 'support/git_show.dart';
import 'support/source_files.dart';

/// #1473: `ReactionSupport` を型の判定・キャストで直に見ない。
///
/// Mastodon の adapter も `ReactionSupport` を持つ（Akkoma のため・#1449）ので、
/// 「Misskey か」の意味で `adapter is ReactionSupport` と書くと、本家 Mastodon の
/// 利用者全員が Misskey の呼び名・見た目になる。
///
/// - Misskey の流儀か → `adapter is MisskeyFamily`
/// - リアクションを付けられるか → `reactionSupportOf(adapter)`
const _home =
    '../capsicum_core/lib/src/social/interfaces/reaction_support.dart';

final _pattern = RegExp(
  r'\b(?:is!?|as|final|case)\s+ReactionSupport\b|\bReactionSupport\(',
);

bool checksReactionSupport(String source) =>
    _pattern.hasMatch(maskStrings(maskComments(source)));

void main() {
  final files = [
    ...sourceFiles('lib'),
    ...sourceFiles('../capsicum_backends/lib'),
    ...sourceFiles('../capsicum_core/lib'),
  ];

  test('走査が空振りしていない（唯一の例外を拾えている）', () {
    expect(files.length, greaterThan(300));
    final home = files.where((f) => f.path == _home).toList();
    expect(home, hasLength(1));
    expect(checksReactionSupport(home.single.readAsStringSync()), isTrue);
  });

  test('ReactionSupport の判定は reactionSupportOf の中だけ', () {
    expect([
      for (final f in files)
        if (f.path != _home && checksReactionSupport(f.readAsStringSync()))
          f.path,
    ], isEmpty);
  });

  test('判定: 当てるべき形と、当ててはいけない形', () {
    expect(checksReactionSupport('if (a is ReactionSupport) {}'), isTrue);
    expect(checksReactionSupport('if (a is! ReactionSupport) {}'), isTrue);
    expect(checksReactionSupport('(a as ReactionSupport).x();'), isTrue);
    expect(
      checksReactionSupport('if (a case final ReactionSupport r) {}'),
      isTrue,
    );
    expect(checksReactionSupport('ReactionSupport() => 1,'), isTrue);
    expect(checksReactionSupport('// a is ReactionSupport'), isFalse);
    expect(checksReactionSupport("log('a is ReactionSupport');"), isFalse);
    expect(checksReactionSupport('a is ReactionSupportX'), isFalse);
    expect(checksReactionSupport('reactionSupportOf(a) != null'), isFalse);
  });

  test('⚠⚠ v2.17.0 の action_labels.dart を食わせると当たる', () {
    final old = gitShow(
      'v2.17.0:packages/capsicum/lib/src/util/action_labels.dart',
    );
    if (old.exitCode != 0) {
      markTestSkipped('v2.17.0 のタグが手元に無い（浅いクローン）');
      return;
    }
    expect(checksReactionSupport(old.stdout as String), isTrue);
  });
}
