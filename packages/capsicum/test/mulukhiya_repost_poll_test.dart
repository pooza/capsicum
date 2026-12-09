import 'dart:io';

import 'package:capsicum/src/ui/util/post_actions.dart';
import 'package:capsicum_core/capsicum_core.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/dart_source.dart';

/// #1439: アンケート付きの投稿には、モロヘイヤの「投稿し直す」口
/// （「削除してタグづけ」「NowPlaying を削除」）を出さない。
///
/// モロヘイヤ 5.50.0 から、投稿し直す口はアンケート付きの投稿を 422 で断る
/// （それより前は、アンケートが票ごと消えていた）。
///
/// ソースを読む検査が要るのは、長押しシートの項目が `hasMulukhiya` や公開範囲で
/// 出し分けられ、**アンケート付きの投稿で 2 項目を同時に画面へ出す構成が作れない**
/// ため（出ないことを widget test で見ると、別の条件で消えていても緑になる）。
Post _post({Poll? poll}) => Post(
  id: '1',
  postedAt: DateTime.utc(2026, 12, 7),
  author: const User(id: 'u', username: 'u'),
  content: '#nowplaying',
  poll: poll,
);

const _poll = Poll(
  id: 'p',
  options: [
    PollOption(title: 'a'),
    PollOption(title: 'b'),
  ],
);

/// post_tile の 2 つの判定が [mulukhiyaRepostApplies] を通っているか。
/// 当たらなかった変数名を返す。
List<String> missingRepostGate(String source) {
  final body = maskComments(source);
  final gate = RegExp(
    r'final\s+(\w+)\s*=\s*mulukhiyaRepostApplies\(\s*targetPost\s*\)\s*;',
  ).firstMatch(body);
  const targets = ['canRetag', 'hasNowPlayingTag'];
  if (gate == null) return targets;
  final name = RegExp.escape(gate.group(1)!);
  return [
    for (final t in targets)
      if (!RegExp('final\\s+$t\\s*=\\s*$name\\s*&&').hasMatch(body)) t,
  ];
}

void main() {
  group('mulukhiyaRepostApplies', () {
    test('アンケートの無い投稿には出す', () {
      expect(mulukhiyaRepostApplies(_post()), isTrue);
    });

    test('アンケート付きの投稿には出さない', () {
      expect(mulukhiyaRepostApplies(_post(poll: _poll)), isFalse);
    });
  });

  group('post_tile の 2 項目が判定を通っている', () {
    final source = File('lib/src/ui/widget/post_tile.dart').readAsStringSync();

    test('走査の対象が実在する（空振りしない）', () {
      // ⚠ 項目と、出し分けの変数が実在すること。名前が変わったらこの検査も直す。
      expect(source, contains("const Text('削除してタグづけ')"));
      expect(source, contains("const Text('NowPlaying を削除')"));
      expect(source, contains('if (canRetag)'));
      expect(source, contains('if (hasNowPlayingTag)'));
    });

    test('両方とも mulukhiyaRepostApplies を通っている', () {
      expect(missingRepostGate(source), isEmpty);
    });
  });

  group('missingRepostGate の判定', () {
    test('両方とも通っていれば空', () {
      const src = '''
    final canRepost = mulukhiyaRepostApplies(targetPost);
    final canRetag = canRepost && _canRetag(targetPost);
    final hasNowPlayingTag = canRepost && _hasNowPlayingTag(targetPost);
''';
      expect(missingRepostGate(src), isEmpty);
    });

    test('片方だけなら、もう片方を返す', () {
      const src = '''
    final canRepost = mulukhiyaRepostApplies(targetPost);
    final canRetag = canRepost && _canRetag(targetPost);
    final hasNowPlayingTag = _hasNowPlayingTag(targetPost);
''';
      expect(missingRepostGate(src), ['hasNowPlayingTag']);
    });

    test('判定がコメントの中にしか無ければ、両方を返す', () {
      const src = '''
    // final canRepost = mulukhiyaRepostApplies(targetPost);
    final canRetag = canRepost && _canRetag(targetPost);
    final hasNowPlayingTag = canRepost && _hasNowPlayingTag(targetPost);
''';
      expect(missingRepostGate(src), ['canRetag', 'hasNowPlayingTag']);
    });
  });
}
