import 'package:capsicum/src/service/compose_draft_store.dart';
import 'package:capsicum/src/ui/util/hashtag_body.dart';
import 'package:capsicum_core/capsicum_core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

/// 中身はあるが、書き込みは拒む端末。
class _RejectingStore extends InMemorySharedPreferencesStore {
  _RejectingStore(super.data) : super.withData();

  @override
  Future<bool> setValue(String valueType, String key, Object value) async =>
      false;
}

/// #1480: 相手の投稿ごとの置き場と、先にあった書きかけの退避。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const key = 'mastodon://pooza@local.example';
  final now = DateTime.utc(2026, 12, 24, 12);

  ComposeDraftStore store({String? slot}) =>
      ComposeDraftStore(accountKey: key, slot: slot);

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
    await store().clear();
    expect((await store().restore())!.text, '先の書きかけ');
  });

  test('保存したら先の書きかけを退避し、開くと入れ替わる', () async {
    await store().save(const ComposeDraft(text: '先の書きかけ'), now: now);
    final later = now.add(const Duration(minutes: 1));
    await store().save(const ComposeDraft(text: '実況'), now: later);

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
    final seeded = store();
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
    final seeded = store();
    await seeded.save(const ComposeDraft(text: '実況'), now: now);
    await seeded.deleteStashed((await seeded.stashed(now: now)).single.slot);
    expect(await seeded.stashed(now: now), isEmpty);
    expect((await store().restore())!.text, '実況');
  });

  test('同じ本文で開いて書き進めたものだけを、続きとして読む', () async {
    final bar = store();
    await bar.restoreContinuing('今日');
    await bar.save(const ComposeDraft(text: '今日の実況'), now: now);

    // ⚠⚠ 前方が一致するだけの別の本文では、読まない。
    expect(await store().restoreContinuing('今日の'), isNull);
    final same = store();
    expect((await same.restoreContinuing('今日'))!.text, '今日の実況');
    // 続きなので、保存しても退避しない。
    await same.save(const ComposeDraft(text: '今日の実況の続き'), now: now);
    expect(await same.stashed(now: now), isEmpty);
  });

  test('⚠⚠ ふつうに書いた長文は、前方が一致しても投稿バーの続きにしない', () async {
    await store().save(const ComposeDraft(text: '今日の長文'), now: now);
    final bar = store();
    expect(await bar.restoreContinuing('今日'), isNull);
    await bar.clear(discard: false);
    expect((await store().restore())!.text, '今日の長文');
  });

  group('画面を重ねて開いたとき (#1480)', () {
    Future<List<String>> others() async => [
      for (final e in await store().stashed(now: now)) e.draft.text,
    ];

    test('⚠⚠ 場所を譲った画面も、続きを保存できる', () async {
      final a = store();
      await a.restore();
      await a.save(const ComposeDraft(text: 'A'), now: now);
      final b = store();
      await b.save(const ComposeDraft(text: 'B'), now: now);

      expect(await a.save(const ComposeDraft(text: 'A の続き'), now: now), now);
      expect(a.superseded, isFalse);
      expect(await others(), ['A の続き']);
      expect((await store().restore())!.text, 'B');
      // A から見れば、自分の書きかけは「ほか」ではない。
      expect(await a.stashed(now: now), isEmpty);
    });

    test('⚠⚠ 投稿したら自分のぶんだけが消え、相手の書きかけは残る', () async {
      final a = store();
      await a.save(const ComposeDraft(text: 'A'), now: now);
      final b = store();
      await b.save(const ComposeDraft(text: 'B'), now: now);
      await a.clear();
      expect(await others(), isEmpty);
      expect((await store().restore())!.text, 'B');
    });

    test('⚠⚠ 空の画面を閉じても、あとから書かれた書きかけは残る', () async {
      final a = store();
      await a.restore();
      await store().save(const ComposeDraft(text: 'B'), now: now);
      await a.save(const ComposeDraft(text: ''), now: now);
      expect((await store().restore())!.text, 'B');
      // 書いた場合は、上書きせずに退避する。
      await a.save(const ComposeDraft(text: 'A'), now: now);
      expect(await others(), ['B']);
      expect((await store().restore())!.text, 'A');
    });

    test('同時に保存しても、どちらも残る', () async {
      final a = store();
      final b = store();
      await Future.wait([
        a.save(const ComposeDraft(text: 'A'), now: now),
        b.save(const ComposeDraft(text: 'B'), now: now),
      ]);
      expect([...await others(), (await store().restore())!.text], ['A', 'B']);
    });

    test('⚠ 戻すのを諦めたあとの保存は、読めなかった書きかけを上書きしない', () async {
      await store().save(const ComposeDraft(text: '先'), now: now);
      final late = store();
      final reading = late.restore();
      late.abandonRestore();
      await reading;
      await late.save(const ComposeDraft(text: '後'), now: now);
      expect(await others(), ['先']);
    });

    test('⚠⚠ アカウントを消したあと、開いたままの画面は書き戻さない', () async {
      final open = store(slot: 'reply:1');
      await open.save(const ComposeDraft(text: 'a'), now: now);
      await ComposeDraftStore.clearForAccount(key);
      expect(await open.save(const ComposeDraft(text: 'b'), now: now), isNull);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getKeys(), isEmpty);
    });
  });

  group('返信・引用の書きかけの退避', () {
    const direct = ComposeDraft(
      text: '内緒の話',
      scope: PostScope.direct,
      chosen: {},
    );

    test('⚠⚠ 返信先と公開範囲を失わない', () async {
      await store(slot: 'reply:1').save(direct, now: now);
      await store(
        slot: 'reply:1',
      ).save(const ComposeDraft(text: '再編集'), now: now);
      final entry = (await store().stashed(now: now)).single;
      expect(entry.draft.origin, 'reply:1');
      expect(entry.draft.scope, PostScope.direct);
      expect(entry.draft.isChosen(ComposeDraftStore.chosenScope), isTrue);

      // 返信として開き直す。いまそこにある書きかけは入れ替わる。
      final opened = await store().openStashed(
        entry.slot,
        now: now,
        into: entry.draft.origin,
      );
      expect(opened, isTrue);
      expect((await store(slot: 'reply:1').restore())!.text, '内緒の話');
      expect((await store().stashed(now: now)).single.draft.text, '再編集');
    });

    test('⚠⚠ 退避されたあとの続きの保存でも、公開範囲を失わない', () async {
      final a = store(slot: 'reply:1');
      await a.save(direct, now: now);
      await store(
        slot: 'reply:1',
      ).save(const ComposeDraft(text: '再編集'), now: now);
      await a.save(direct, now: now);
      final entry = (await store().stashed(now: now)).single;
      expect(entry.draft.origin, 'reply:1');
      expect(entry.draft.isChosen(ComposeDraftStore.chosenScope), isTrue);
    });

    test('返信をやめたら、新規投稿の置き場へ移る', () async {
      final redraft = store(slot: 'reply:gone');
      await redraft.save(const ComposeDraft(text: '書き直し'), now: now);
      redraft.moveTo(null);
      await redraft.save(const ComposeDraft(text: '書き直しの続き'), now: now);
      expect(await store(slot: 'reply:gone').restore(), isNull);
      expect((await store().restore())!.text, '書き直しの続き');
    });

    test('期限を過ぎた返信の書きかけは、開いても戻らない', () async {
      await store(slot: 'reply:1').save(direct, now: now);
      final later = now.add(
        ComposeDraftStore.slotLifetime + const Duration(days: 1),
      );
      expect(await store(slot: 'reply:1').restore(now: later), isNull);
      expect(await store(slot: 'reply:1').restore(), isNull);
    });
  });

  test('退避を書けなければ元を残し、書きかけの退避も残さない', () async {
    await store().save(const ComposeDraft(text: '先'), now: now);
    final values = {
      for (final k in (await SharedPreferences.getInstance()).getKeys())
        'flutter.$k': (await SharedPreferences.getInstance()).get(k)!,
    };
    SharedPreferences.setMockInitialValues({});
    SharedPreferencesStorePlatform.instance = _RejectingStore(values);
    final b = store();
    for (var i = 0; i < 3; i++) {
      await expectLater(
        b.save(const ComposeDraft(text: '後'), now: now),
        throwsA(isA<ComposeDraftSaveException>()),
      );
    }
    expect(await store().stashed(now: now), isEmpty);
    expect((await store().restore())!.text, '先');
  });

  test('言語と引用の許可も戻る', () async {
    await store().save(
      const ComposeDraft(
        text: 'a',
        language: 'ja',
        quoteApprovalPolicy: 'nobody',
      ),
      now: now,
    );
    final restored = (await store().restore())!;
    expect(restored.language, 'ja');
    expect(restored.quoteApprovalPolicy, 'nobody');
  });

  test('⚠ 選んだ言語・引用の許可を選び直したら、変えたと見る', () {
    ComposeDraft draft(String language, String policy, Set<String> chosen) =>
        ComposeDraft(
          text: 'a',
          language: language,
          quoteApprovalPolicy: policy,
          chosen: chosen,
        );
    const both = {
      ComposeDraftStore.chosenLanguage,
      ComposeDraftStore.chosenQuotePolicy,
    };
    final base = draft('ja', 'public', both);
    expect(base.sameInputAs(draft('ja', 'public', both)), isTrue);
    expect(base.sameInputAs(draft('en', 'public', both)), isFalse);
    expect(base.sameInputAs(draft('ja', 'nobody', both)), isFalse);
    // 選んでいなければ、既定があとから決まっただけ。
    expect(
      draft('ja', 'public', {}).sameInputAs(draft('en', 'public', {})),
      isTrue,
    );
  });

  test('アカウントを消したら、置き場も退避も 1 つも残らない', () async {
    await store().save(const ComposeDraft(text: '先'), now: now);
    await store().save(const ComposeDraft(text: '後'), now: now);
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
