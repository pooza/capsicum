import 'dart:async';

import 'package:capsicum/src/ui/util/post_actions.dart';
import 'package:capsicum/src/ui/util/visible_timeline.dart';
import 'package:capsicum/src/util/latest_tap.dart';
import 'package:capsicum_core/capsicum_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

/// #1472: リアクションを素早く 2 つ付けたとき、古い取り直しで上書きしない。
void main() {
  group('ResponseOrder', () {
    test('後から始めた分が反映済みなら、古い応答は捨てる', () {
      final order = ResponseOrder<String>();
      final first = order.begin('a');
      final second = order.begin('a');
      expect(second(), isTrue);
      expect(first(), isFalse);
    });

    test('⚠ 後の取り直しが失敗しても、先の応答は反映できる', () {
      final order = ResponseOrder<String>();
      final first = order.begin('a');
      order.begin('a'); // 失敗して、呼ばれないまま終わる。
      expect(first(), isTrue);
    });

    test('順番どおりなら両方とも反映し、別の対象は干渉しない', () {
      final order = ResponseOrder<String>();
      final first = order.begin('a');
      final second = order.begin('a');
      final other = order.begin('b');
      expect(first(), isTrue);
      expect(second(), isTrue);
      expect(other(), isTrue);
    });
  });

  testWidgets('応答が逆の順に着いても、後に付けた分が残る', (tester) async {
    late WidgetRef ref;
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: Scaffold(
            body: Consumer(
              builder: (context, r, _) {
                ref = r;
                return const SizedBox.shrink();
              },
            ),
          ),
        ),
      ),
    );
    final messenger = tester.state<ScaffoldMessengerState>(
      find.byType(ScaffoldMessenger),
    );
    final adapter = _PendingAdapter();
    final timeline = _RecordingTimeline();

    // ⚠ 本番と同じく、押すたびに runner を作り直す。
    Future<void> react() => PostActionRunner(
      ref: ref,
      messenger: messenger,
      timeline: timeline,
    ).runReaction(adapter, 'post-1', () async {}, 'リアクションしました');

    final first = react();
    await tester.pump();
    final second = react();
    await tester.pump();
    expect(adapter.pending, hasLength(2));

    adapter.pending[1].complete(_post('A と B'));
    await second;
    adapter.pending[0].complete(_post('A だけ'));
    await first;

    expect(timeline.updated.map((p) => p.content), ['A と B']);
  });
}

Post _post(String content) => Post(
  id: 'post-1',
  postedAt: DateTime.utc(2026, 12, 24),
  author: const User(id: 'u1', username: 'me'),
  content: content,
);

class _PendingAdapter implements BackendAdapter {
  final pending = <Completer<Post>>[];

  @override
  Future<Post> getPostById(String id) {
    final completer = Completer<Post>();
    pending.add(completer);
    return completer.future;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _RecordingTimeline implements VisibleTimelineMutator {
  final updated = <Post>[];

  @override
  void updatePost(Post post) => updated.add(post);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
