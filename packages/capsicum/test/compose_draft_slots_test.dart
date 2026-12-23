import 'package:capsicum/src/service/compose_draft_store.dart';
import 'package:capsicum/src/ui/util/hashtag_body.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// #1480: 相手の投稿ごとの置き場と、先にあった書きかけの退避。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const key = 'mastodon://pooza@local.example';
  final now = DateTime.utc(2026, 12, 24, 12);

  ComposeDraftStore store({String? slot, bool seeded = false}) =>
      ComposeDraftStore(accountKey: key, slot: slot, seeded: seeded);

  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('置き場の名前は、返信・引用・どちらでもないで分かれる', () {
    expect(ComposeDraftStore.slotFor(replyToId: '1'), 'reply:1');
    expect(ComposeDraftStore.slotFor(quoteId: '1'), 'quote:1');
    expect(ComposeDraftStore.slotFor(replyToId: '1', quoteId: '2'), 'reply:1');
    expect(ComposeDraftStore.slotFor(), isNull);
  });

  test('投稿できたら、その投稿の置き場だけを消す', () async {
    await store().save(const ComposeDraft(text: '新規'), now: now);
    await store(slot: 'quote:2').save(const ComposeDraft(text: 'b'), now: now);
    final quote = store(slot: 'quote:1');
    await quote.save(const ComposeDraft(text: 'a'), now: now);
    await quote.clear();

    expect(await store(slot: 'quote:1').restore(), isNull);
    expect((await store(slot: 'quote:2').restore())!.text, 'b');
    expect((await store().restore())!.text, '新規');
  });

  test('上限を超えたら、古いものから消える', () async {
    for (var i = 0; i <= ComposeDraftStore.maxSlots; i++) {
      await store(slot: 'reply:$i').save(
        ComposeDraft(text: '$i'),
        now: now.add(Duration(minutes: i)),
      );
    }
    expect(await store(slot: 'reply:0').restore(), isNull);
    expect((await store(slot: 'reply:1').restore())!.text, '1');
    expect(
      (await store(
        slot: 'reply:${ComposeDraftStore.maxSlots}',
      ).restore())!.text,
      '${ComposeDraftStore.maxSlots}',
    );
  });

  test('期限を過ぎたものは、次に保存したときに消える', () async {
    await store(slot: 'reply:1').save(const ComposeDraft(text: '古い'), now: now);
    await store(slot: 'reply:2').save(
      const ComposeDraft(text: '新しい'),
      now: now.add(ComposeDraftStore.slotLifetime + const Duration(days: 1)),
    );
    expect(await store(slot: 'reply:1').restore(), isNull);
  });

  test('⚠⚠ まだ保存していない画面が消しても、先の書きかけは残る', () async {
    await store().save(const ComposeDraft(text: '先の書きかけ'), now: now);
    // 投稿バーから広げて、そのまま投稿した。
    await store(seeded: true).clear();
    expect((await store().restore())!.text, '先の書きかけ');
  });

  test('保存したら先の書きかけを退避し、開くと入れ替わる', () async {
    await store().save(const ComposeDraft(text: '先の書きかけ'), now: now);
    final later = now.add(const Duration(minutes: 1));
    await store(seeded: true).save(const ComposeDraft(text: '実況'), now: later);

    final fresh = store();
    expect((await fresh.restore())!.text, '実況');
    final stashed = await fresh.stashed(now: later);
    expect(stashed.single.draft.text, '先の書きかけ');
    expect(stashed.single.draft.savedAt, now);

    expect(await fresh.openStashed(stashed.single.slot, now: later), isTrue);
    expect((await store().restore())!.text, '先の書きかけ');
    expect((await store().stashed(now: later)).single.draft.text, '実況');
  });

  test('⚠⚠ 前から置いてあった書きかけも、退避した時点から期限を数える', () async {
    final old = now.subtract(const Duration(days: 60));
    await store().save(const ComposeDraft(text: '昔の書きかけ'), now: old);
    final seeded = store(seeded: true);
    await seeded.save(const ComposeDraft(text: '実況'), now: now);
    // 別の置き場の保存が、古いものを掃除する。
    await store(slot: 'reply:1').save(const ComposeDraft(text: 'a'), now: now);
    expect((await seeded.stashed(now: now)).single.draft.text, '昔の書きかけ');

    final later = now.add(
      ComposeDraftStore.slotLifetime + const Duration(days: 1),
    );
    expect(await seeded.stashed(now: later), isEmpty);
  });

  test('退避したものを捨てる', () async {
    await store().save(const ComposeDraft(text: '先の書きかけ'), now: now);
    final seeded = store(seeded: true);
    await seeded.save(const ComposeDraft(text: '実況'), now: now);
    await seeded.deleteStashed((await seeded.stashed(now: now)).single.slot);
    expect(await seeded.stashed(now: now), isEmpty);
    expect((await store().restore())!.text, '実況');
  });

  test('同じ本文から書き進めたものだけを、続きとして読む', () async {
    await store().save(const ComposeDraft(text: '打ちかけの続き'), now: now);
    final other = store(seeded: true);
    expect(await other.restoreContinuing('別の本文'), isNull);
    final same = store(seeded: true);
    expect((await same.restoreContinuing('打ちかけ'))!.text, '打ちかけの続き');
    // 続きなので、保存しても退避しない。
    await same.save(const ComposeDraft(text: '打ちかけの続きの続き'), now: now);
    expect(await same.stashed(now: now), isEmpty);
  });

  test('アカウントを消したら、置き場も退避も 1 つも残らない', () async {
    await store().save(const ComposeDraft(text: '先'), now: now);
    await store(seeded: true).save(const ComposeDraft(text: '後'), now: now);
    await store(slot: 'reply:1').save(const ComposeDraft(text: 'a'), now: now);
    await ComposeDraftStore.clearForAccount(key);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getKeys(), isEmpty);
  });

  test('戻した本文にタグが無ければ足し、あれば重ねない', () {
    expect(restoredComposeBody('本文', ['precure']).text, '本文\n\n#precure');
    expect(restoredComposeBody('本文', ['precure']).selection.baseOffset, 2);
    final kept = restoredComposeBody('本文\n\n#precure', ['precure']);
    expect(kept.text, '本文\n\n#precure');
    expect(kept.selection.baseOffset, 2);
    // 前方が一致するだけの別のタグ。
    expect(
      restoredComposeBody('#precure_fun', ['precure']).text,
      '#precure_fun\n\n#precure',
    );
    expect(restoredComposeBody('本文', const []).selection.baseOffset, 2);
  });
}
