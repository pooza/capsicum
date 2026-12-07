import 'package:capsicum_backends/capsicum_backends.dart';
import 'package:capsicum_backends/src/misskey/extensions.dart';
import 'package:capsicum_core/capsicum_core.dart';
import 'package:dio/dio.dart';
import 'package:fediverse_objects/fediverse_objects.dart';
import 'package:test/test.dart';

/// #1430: Misskey のリノートの取り消しが、元の投稿の削除に変わらない。
///
/// `post_actions.dart` の `unrepeat` は、自分のリノートの行でないとき**元の投稿**を
/// `unrepeatPost` へ渡す（Mastodon の `/unreblog` のため）。Misskey の `unrepeatPost`
/// はノートの削除なので、その枝に入ると元の投稿が消える。
class _Recorder implements HttpClientAdapter {
  final deleted = <Object?>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    if (!options.path.contains('notes/delete')) {
      throw StateError('no route for ${options.path}');
    }
    deleted.add((options.data as Map)['noteId']);
    return ResponseBody.fromString('', 204);
  }

  @override
  void close({bool force = false}) {}
}

Map<String, dynamic> _note(
  String id, [
  Map<String, dynamic> extra = const {},
]) => {
  'id': id,
  'createdAt': '2026-12-01T00:00:00.000Z',
  'userId': 'u1',
  'user': {'id': 'u1', 'username': 'me'},
  'text': null,
  'visibility': 'public',
  'renoteCount': 1,
  'repliesCount': 0,
  ...extra,
};

Post _toPost(Map<String, dynamic> json) =>
    MisskeyNote.fromJson(json).toCapsicum('misskey.example');

void main() {
  final original = _note('orig', {'text': '元の投稿'});
  final renote = _note('renote', {'renoteId': 'orig', 'renote': original});

  test('⚠ Misskey の投稿は「リノート済み」を立てない', () {
    const guide =
        'reblogged を立てるなら、post_actions.dart の unrepeat が元の投稿を渡す枝を'
        '先に直すこと（#1430）。直さずに立てると、取り消しが元の投稿の削除になる。';
    // 印になりそうなフィールドが載っていても立てない。
    final marked = {
      ...original,
      'isRenoted': true,
      'renoted': true,
      'myRenoteId': 'renote',
    };
    expect(_toPost(marked).reblogged, isFalse, reason: guide);
    final post = _toPost(renote);
    expect(post.reblog, isNotNull, reason: 'リノートとして読めていること');
    expect(post.reblogged, isFalse, reason: guide);
    expect(post.reblog!.reblogged, isFalse, reason: guide);
  });

  group('unrepeatPost', () {
    late _Recorder recorder;
    late MisskeyAdapter adapter;

    setUp(() async {
      adapter = await MisskeyAdapter.create('misskey.example');
      recorder = _Recorder();
      adapter.client.dio.httpClientAdapter = recorder;
    });

    test('自分のリノートのノートは消せる', () async {
      await adapter.unrepeatPost(_toPost(renote));
      expect(recorder.deleted, ['renote']);
    });

    test('⚠⚠ 元の投稿を渡されたら、削除を呼ばずに断る', () async {
      await expectLater(
        adapter.unrepeatPost(_toPost(original)),
        throwsArgumentError,
      );
      expect(recorder.deleted, isEmpty);
    });

    test('⚠⚠ 引用も断る（引用は自分の投稿なので、消すと本文ごと消える）', () async {
      final quote = _note('quote', {
        'text': 'コメント',
        'renoteId': 'orig',
        'renote': original,
      });
      await expectLater(
        adapter.unrepeatPost(_toPost(quote)),
        throwsArgumentError,
      );
      expect(recorder.deleted, isEmpty);
    });
  });
}
