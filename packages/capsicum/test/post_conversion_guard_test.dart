import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'support/dart_source.dart';

/// #1473: Mastodon の adapter は、投稿の変換を `_toPost` に集める (#1461)。
///
/// 投稿の `toCapsicum` には `clientFilters` / `selfAccountId` を渡す必要があり、
/// 直に呼ぶと渡し漏れて、Akkoma のフィルターがその画面だけ効かなくなる（v2.17 で
/// 3 か所あった・e898b3bd）。
///
/// ⚠ `toCapsicum(` はアカウントや添付の変換でも使う。投稿の変換と見るのは、
/// 投稿の形（`status` / `s` / `MastodonStatus.fromJson(…)`）に対する呼び出しと、
/// 投稿の変換だけが取る引数（`pinned:`）を渡す呼び出し。
const _adapter = '../capsicum_backends/lib/src/mastodon/adapter.dart';

/// [source] の `_toPost` の外にある、投稿の変換の呼び出し。
List<String> directPostConversions(String source) {
  final masked = maskStrings(maskComments(source));
  final hits = <String>[];
  for (final m in RegExp(r'\.toCapsicum\(').allMatches(masked)) {
    final before = masked.substring(0, m.start).trimRight();
    final receiver = _receiver(before);
    final close = matchingCloseParen(masked, m.end - 1);
    final args = masked.substring(m.end, close);
    final isPost =
        RegExp(r'^(?:status|s|\w*[sS]tatus)$').hasMatch(receiver) ||
        receiver.startsWith('MastodonStatus') ||
        topLevelArgumentValue(args, 'pinned') != null;
    // `_toPost` の本体は `=> status.toCapsicum(` の 1 か所。
    final head = before.substring(0, before.length - receiver.length);
    final inToPost = RegExp(
      r'Post _toPost\([^;{]*(?:\{[^}]*\})?\)\s*=>\s*$',
    ).hasMatch(head);
    if (isPost && !inToPost) hits.add('$receiver.toCapsicum($args)');
  }
  return hits;
}

/// [before] の末尾にある、呼び出しの対象。`X.fromJson(…)` は括弧ごと遡る。
String _receiver(String before) {
  var i = before.length;
  if (i > 0 && before[i - 1] == ')') {
    var depth = 0;
    while (i > 0) {
      i--;
      if (before[i] == ')') depth++;
      if (before[i] == '(' && --depth == 0) break;
    }
  }
  while (i > 0 && RegExp(r'[\w.?!]').hasMatch(before[i - 1])) {
    i--;
  }
  return before.substring(i);
}

void main() {
  final source = File(_adapter).readAsStringSync();

  test('走査が空振りしていない（_toPost と、投稿以外の変換を拾えている）', () {
    expect(source, contains('Post _toPost(MastodonStatus status'));
    expect(
      RegExp(r'\.toCapsicum\(').allMatches(maskComments(source)).length,
      greaterThan(20),
    );
    // `_toPost` の名前を変えたソースなら、その本体が当たる ＝ 本体を見ている。
    expect(
      directPostConversions(source.replaceAll('_toPost(', '_convert(')),
      isNotEmpty,
    );
  });

  test('投稿の変換は _toPost だけが呼ぶ', () {
    expect(directPostConversions(source), isEmpty);
  });

  test('判定: 当てるべき形と、当ててはいけない形', () {
    for (final bad in const [
      'x.map((s) => s.toCapsicum(host));',
      'return status.toCapsicum(host, adminRoleIds: r);',
      'return MastodonStatus.fromJson(json).toCapsicum(host);',
      'return item.toCapsicum(host, pinned: true);',
    ]) {
      expect(directPostConversions(bad), hasLength(1), reason: bad);
    }
    for (final ok in const [
      'account.toCapsicum(host, adminRoleIds: r);',
      'MastodonAccount.fromJson(json).toCapsicum(host);',
      'tags.map((t) => t.toCapsicum());',
      '// status.toCapsicum(host)',
      'Post _toPost(MastodonStatus status, {bool pinned = false}) =>\n'
          '  status.toCapsicum(host, pinned: pinned);',
    ]) {
      expect(directPostConversions(ok), isEmpty, reason: ok);
    }
  });
}
