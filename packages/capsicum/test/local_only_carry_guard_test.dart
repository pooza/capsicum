import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'support/dart_source.dart';

/// #1440: 投稿フォームで、元の投稿・下書きから公開範囲を写すところは、
/// 「ローカルのみ」も写す。
///
/// ⚠⚠ **公開範囲だけ写してローカルのみを落とすと、黙って連合に出る。**Akkoma の
/// ローカルのみの投稿への返信が `public` で出ていた（#1440 の 1）。同じ作業で
/// Misskey のサーバーの下書きも、読み戻しで落としていたのが見つかった。
///
/// ⚠ もう 1 つ: 「ローカルのみ」を出す判定を [canPostLocalOnly] に寄せる。
/// リアクションの対応（`ReactionSupport`）で代用すると、Akkoma のリアクション
/// （#1449）を入れた日に本家の Mastodon にも出る（送ると 422）。

const _composePath = 'lib/src/ui/screen/compose_screen.dart';

/// `_scope = X.scope` の後ろ何行の中で、ローカルのみを写していれば良しとするか。
const _window = 25;

final _scopeCopy = RegExp(r'_scope = ([A-Za-z_][\w.]*?)[!?]?\.scope!?;');

/// 公開範囲を写しているのに、ローカルのみを写していない箇所（行番号と写し元）。
List<String> scopeCopiesWithoutLocalOnly(String source) {
  final lines = maskComments(source).split('\n');
  final offenders = <String>[];
  for (var i = 0; i < lines.length; i++) {
    final match = _scopeCopy.firstMatch(lines[i]);
    if (match == null) continue;
    final from = RegExp.escape(match.group(1)!);
    final carries = RegExp(
      '_localOnly = $from[!?]?\\.localOnly|_inheritLocalOnly\\($from!?\\)'
      // 下書きは選んだときだけ戻す（`localOnlyToRestore`・PR #1460 の Codex P2）。
      '|saved: $from[!?]?\\.localOnly',
    );
    final end = (i + _window).clamp(0, lines.length);
    if (!lines.sublist(i, end).any(carries.hasMatch)) {
      offenders.add('${i + 1}: ${match.group(1)}');
    }
  }
  return offenders;
}

/// 「ローカルのみ」の部品を出している `if` が [canPostLocalOnly] でないもの。
/// ⚠ 幅で形を分ける `if (compact)` は飛ばして、その外側の `if` を見る。
List<String> localOnlyGatesNotUsingCapability(String source) {
  final lines = maskComments(source).split('\n');
  final offenders = <String>[];
  for (var i = 0; i < lines.length; i++) {
    if (!lines[i].contains("'ローカルのみ'")) continue;
    for (var j = i - 1; j >= 0 && j >= i - 15; j--) {
      final line = lines[j].trim();
      if (!line.startsWith('if (') || line.startsWith('if (compact)')) {
        continue;
      }
      if (!line.contains('canPostLocalOnly(')) {
        offenders.add('${i + 1}: $line');
      }
      break;
    }
  }
  return offenders;
}

void main() {
  final source = File(_composePath).readAsStringSync();

  group('走査が空振りしていない', () {
    test('公開範囲を写す箇所が、知っている写し元を含めて見つかる', () {
      final froms = _scopeCopy
          .allMatches(maskComments(source))
          .map((m) => m.group(1))
          .toSet();
      expect(
        froms,
        containsAll(['replyTo', 'widget.quoteTo', 'redraft', 'restoreDraft']),
      );
    });

    test('「ローカルのみ」の部品が 3 つ（メニュー・アイコン・チップ）見つかる', () {
      expect(
        "'ローカルのみ'".allMatches(maskComments(source)).length,
        greaterThanOrEqualTo(3),
      );
    });
  });

  group('判定', () {
    test('写していない箇所を拾い、写していれば通す', () {
      expect(scopeCopiesWithoutLocalOnly('_scope = replyTo.scope;\n'), [
        '1: replyTo',
      ]);
      expect(
        scopeCopiesWithoutLocalOnly(
          '_scope = replyTo.scope;\n_inheritLocalOnly(replyTo);\n',
        ),
        isEmpty,
      );
      expect(
        scopeCopiesWithoutLocalOnly(
          '_scope = widget.quoteTo!.scope;\n_inheritLocalOnly(widget.quoteTo!);\n',
        ),
        isEmpty,
      );
      expect(
        scopeCopiesWithoutLocalOnly(
          'if (x) _scope = before!.scope!;\n'
          '_localOnly = before?.localOnly ?? false;\n',
        ),
        isEmpty,
      );
      expect(
        scopeCopiesWithoutLocalOnly(
          '_scope = saved.scope!;\n'
          '_localOnly = localOnlyToRestore(\n'
          '  chosen: c,\n'
          '  saved: saved.localOnly,\n',
        ),
        isEmpty,
      );
    });

    test('⚠ 別の写し元のローカルのみでは通さない・コメントは見ない', () {
      expect(
        scopeCopiesWithoutLocalOnly(
          '_scope = replyTo.scope;\n_localOnly = redraft.localOnly;\n',
        ),
        ['1: replyTo'],
      );
      expect(
        scopeCopiesWithoutLocalOnly(
          '_scope = replyTo.scope;\n// _inheritLocalOnly(replyTo);\n',
        ),
        ['1: replyTo'],
      );
    });

    test('部品の if がリアクションの対応なら拾う・if (compact) は飛ばす', () {
      expect(
        localOnlyGatesNotUsingCapability(
          "if (adapter is ReactionSupport)\n  Chip(label: 'ローカルのみ'),\n",
        ),
        hasLength(1),
      );
      expect(
        localOnlyGatesNotUsingCapability(
          'if (canPostLocalOnly(adapter))\n'
          '  if (compact)\n'
          "    IconButton(tooltip: 'ローカルのみ'),\n",
        ),
        isEmpty,
      );
    });
  });

  group('compose_screen.dart', () {
    test('⚠⚠ 公開範囲を写すところは、ローカルのみも写す', () {
      expect(scopeCopiesWithoutLocalOnly(source), isEmpty);
    });

    test('⚠⚠ 「ローカルのみ」は canPostLocalOnly で出し分ける', () {
      expect(localOnlyGatesNotUsingCapability(source), isEmpty);
    });
  });
}
