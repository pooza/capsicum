import 'dart:async';

import 'package:capsicum/src/model/account.dart';
import 'package:capsicum/src/model/account_key.dart';
import 'package:capsicum/src/provider/account_manager_provider.dart';
import 'package:capsicum/src/provider/announcement_provider.dart';
import 'package:capsicum/src/provider/unified_announcement_provider.dart';
import 'package:capsicum_backends/capsicum_backends.dart';
import 'package:capsicum_core/capsicum_core.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import 'support/unified_announcement.dart';

/// #1347: すべてのアカウントのお知らせ。
class _Adapter extends Mock
    implements DecentralizedBackendAdapter, AnnouncementSupport {}

class _NoAnnouncementAdapter extends Mock
    implements DecentralizedBackendAdapter {}

class _AccountNotifier extends AccountManagerNotifier {
  _AccountNotifier(this._accounts);

  final List<Account> _accounts;

  @override
  AccountManagerState build() =>
      AccountManagerState(accounts: _accounts, current: _accounts.first);
}

Account _account(
  String name,
  String host,
  DecentralizedBackendAdapter adapter,
) => Account(
  key: AccountKey(type: BackendType.mastodon, host: host, username: name),
  adapter: adapter,
  user: User(id: name, username: name),
  userSecret: const UserSecret(accessToken: 'token'),
);

Announcement _announcement(String id, int day, {bool read = false}) =>
    Announcement(
      id: id,
      content: id,
      publishedAt: DateTime(2026, 1, day),
      read: read,
    );

void main() {
  ProviderContainer containerFor(List<Account> accounts) {
    final container = ProviderContainer(
      overrides: [
        accountManagerProvider.overrideWith(() => _AccountNotifier(accounts)),
      ],
    );
    addTearDown(container.dispose);
    return container;
  }

  Future<UnifiedAnnouncementState> load(List<Account> accounts) =>
      settle(containerFor(accounts));

  group('#1419 返ってきた順に出す', () {
    test('⚠⚠ 遅いサーバーを待たずに、返ってきたサーバーの分を出す', () async {
      final fast = _Adapter();
      final slow = _Adapter();
      final gate = Completer<List<Announcement>>();
      when(
        () => fast.getAnnouncements(),
      ).thenAnswer((_) async => [_announcement('fast', 1)]);
      when(() => slow.getAnnouncements()).thenAnswer((_) => gate.future);
      final container = containerFor([
        _account('a', 'slow.example', slow),
        _account('b', 'fast.example', fast),
      ]);
      final states = <UnifiedAnnouncementState>[];
      container.listen(unifiedAnnouncementProvider, (_, next) {
        if (next case AsyncData(:final value)) states.add(value);
      }, fireImmediately: true);

      await pumpEventQueue();

      final partial = states.last;
      expect(partial.items.map((i) => i.announcement.id), ['fast']);
      expect(partial.isComplete, isFalse, reason: 'まだ待っている');
      expect(partial.pendingAccounts.map((a) => a.key.host), ['slow.example']);
      expect(partial.settledCount, 1);
      expect(partial.totalAccounts, 2);

      gate.complete([_announcement('slow', 2)]);
      final done = await settle(container);

      expect(done.items.map((i) => i.announcement.id), ['slow', 'fast']);
      expect(done.pendingAccounts, isEmpty);
    });

    test('⚠ build() はすぐ返る（全員が待ち・一覧は空）', () async {
      final slow = _Adapter();
      when(
        () => slow.getAnnouncements(),
      ).thenAnswer((_) => Completer<List<Announcement>>().future);
      final container = containerFor([_account('a', 'slow.example', slow)]);
      container.listen(unifiedAnnouncementProvider, (_, _) {});

      final first = await container.read(unifiedAnnouncementProvider.future);

      expect(first.items, isEmpty);
      expect(first.isComplete, isFalse);
      expect(first.totalAccounts, 1);
    });

    test('⚠ allSettled は全員が返るまで完了しない（引っ張って更新・#1438）', () async {
      final slow = _Adapter();
      final gate = Completer<List<Announcement>>();
      when(() => slow.getAnnouncements()).thenAnswer((_) => gate.future);
      final container = containerFor([_account('a', 'slow.example', slow)]);
      container.listen(unifiedAnnouncementProvider, (_, _) {});

      await container.refresh(unifiedAnnouncementProvider.future);
      var settled = false;
      unawaited(
        container
            .read(unifiedAnnouncementProvider.notifier)
            .allSettled
            .then((_) => settled = true),
      );
      await pumpEventQueue();
      expect(settled, isFalse, reason: 'まだ返っていないのに、くるくるを消している');

      gate.complete([_announcement('slow', 1)]);
      await pumpEventQueue();
      expect(settled, isTrue);
    });

    test('⚠ 全員が落ちても allSettled は完了する（くるくるを止めない）', () async {
      final broken = _Adapter();
      when(() => broken.getAnnouncements()).thenThrow(Exception('down'));
      final container = containerFor([_account('a', 'broken.example', broken)]);
      container.listen(unifiedAnnouncementProvider, (_, _) {});

      await container.read(unifiedAnnouncementProvider.future);
      await container
          .read(unifiedAnnouncementProvider.notifier)
          .allSettled
          .timeout(const Duration(seconds: 1));
      expect(container.read(unifiedAnnouncementProvider).hasError, isTrue);
    });

    test('⚠⚠ 取り直しの間も前の一覧を出し続ける（空にしない・v2.16 のレビュー）', () async {
      final adapter = _Adapter();
      final gate = Completer<List<Announcement>>();
      var calls = 0;
      when(() => adapter.getAnnouncements()).thenAnswer(
        (_) => ++calls == 1
            ? Future.value([_announcement('old', 1)])
            : gate.future,
      );
      final container = containerFor([_account('a', 'one.example', adapter)]);
      final states = <UnifiedAnnouncementState>[];
      container.listen(unifiedAnnouncementProvider, (_, next) {
        if (next case AsyncData(:final value)) states.add(value);
      }, fireImmediately: true);
      await settle(container);

      container.invalidate(unifiedAnnouncementProvider);
      await pumpEventQueue();

      expect(calls, 2, reason: '取り直しは始まっている');
      final during = states.last;
      expect(during.isComplete, isFalse);
      expect(during.items.map((i) => i.announcement.id), [
        'old',
      ], reason: '前の回の結果を出したまま待つ');

      gate.complete([_announcement('new', 2)]);
      await pumpEventQueue();
      expect(states.last.items.map((i) => i.announcement.id), ['new']);
    });

    test('⚠ 取り直しで落ちたアカウントの、前の回の結果は消す', () async {
      final ok = _Adapter();
      final flaky = _Adapter();
      var flakyCalls = 0;
      when(
        () => ok.getAnnouncements(),
      ).thenAnswer((_) async => [_announcement('ok', 1)]);
      when(() => flaky.getAnnouncements()).thenAnswer((_) async {
        if (++flakyCalls > 1) throw StateError('down');
        return [_announcement('flaky', 2)];
      });
      final container = containerFor([
        _account('a', 'ok.example', ok),
        _account('b', 'flaky.example', flaky),
      ]);
      final first = await settle(container);
      expect(first.items.map((i) => i.announcement.id), ['flaky', 'ok']);

      container.invalidate(unifiedAnnouncementProvider);
      await pumpEventQueue();
      final second = await settle(container);

      expect(second.items.map((i) => i.announcement.id), ['ok']);
      expect(second.failedHosts, ['flaky.example']);
    });

    test('⚠⚠ 返ってきた順が入れ替わっても、束ねた結果は同じ', () async {
      // 同じお知らせを、本文（代表の値）が違う形で 2 つのアカウントが返す。
      Future<UnifiedAnnouncement> mergedWhen({required bool meFirst}) async {
        final me = _Adapter();
        final sub = _Adapter();
        final meGate = Completer<List<Announcement>>();
        final subGate = Completer<List<Announcement>>();
        when(() => me.getAnnouncements()).thenAnswer((_) => meGate.future);
        when(() => sub.getAnnouncements()).thenAnswer((_) => subGate.future);
        final container = containerFor([
          _account('me', 'one.example', me),
          _account('sub', 'one.example', sub),
        ]);
        final result = settle(container);
        await pumpEventQueue();
        final meValue = [
          Announcement(
            id: 'a',
            content: 'me',
            publishedAt: DateTime(2026, 1, 1),
            read: true,
          ),
        ];
        final subValue = [
          Announcement(id: 'a', content: 'sub', publishedAt: DateTime(2026)),
        ];
        if (meFirst) {
          meGate.complete(meValue);
          await pumpEventQueue();
          subGate.complete(subValue);
        } else {
          subGate.complete(subValue);
          await pumpEventQueue();
          meGate.complete(meValue);
        }
        return (await result).items.single;
      }

      final forward = await mergedWhen(meFirst: true);
      final reverse = await mergedWhen(meFirst: false);

      for (final item in [forward, reverse]) {
        expect(item.announcement.content, 'me', reason: '代表はアカウントの並びの先頭');
        expect(item.accounts.map((a) => a.key.username), ['me', 'sub']);
        expect(item.unreadAccounts.map((a) => a.key.username), ['sub']);
        expect(item.announcement.read, isFalse);
      }
    });
  });

  test('⚠⚠ 同じサーバーの全アカウントを引き、同じお知らせは 1 件に束ねる', () async {
    final first = _Adapter();
    final second = _Adapter();
    when(
      () => first.getAnnouncements(),
    ).thenAnswer((_) async => [_announcement('a', 1)]);
    when(
      () => second.getAnnouncements(),
    ).thenAnswer((_) async => [_announcement('a', 1)]);

    final state = await load([
      _account('me', 'one.example', first),
      _account('sub', 'one.example', second),
    ]);

    expect(state.items.single.announcement.id, 'a');
    expect(state.items.single.accounts.map((a) => a.key.username), [
      'me',
      'sub',
    ]);
    verify(() => second.getAnnouncements()).called(1);
  });

  test('⚠⚠ 2 つ目のアカウント宛てのお知らせ（Misskey）も出す', () async {
    final first = _Adapter();
    final second = _Adapter();
    when(
      () => first.getAnnouncements(),
    ).thenAnswer((_) async => [_announcement('all', 1)]);
    when(() => second.getAnnouncements()).thenAnswer(
      (_) async => [_announcement('all', 1), _announcement('mine', 2)],
    );

    final state = await load([
      _account('me', 'one.example', first),
      _account('sub', 'one.example', second),
    ]);

    final mine = state.items.singleWhere((i) => i.announcement.id == 'mine');
    expect(mine.accounts.map((a) => a.key.username), ['sub']);
    expect(state.items, hasLength(2));
  });

  test('⚠⚠ どれか 1 つのアカウントで未読なら未読にする', () async {
    final first = _Adapter();
    final second = _Adapter();
    when(
      () => first.getAnnouncements(),
    ).thenAnswer((_) async => [_announcement('a', 1, read: true)]);
    when(
      () => second.getAnnouncements(),
    ).thenAnswer((_) async => [_announcement('a', 1)]);

    final state = await load([
      _account('me', 'one.example', first),
      _account('sub', 'one.example', second),
    ]);

    final item = state.items.single;
    expect(item.announcement.read, isFalse);
    expect(item.unreadAccounts.map((a) => a.key.username), ['sub']);
  });

  test('未読を先に、その中は新しい順に並べる', () async {
    final one = _Adapter();
    final two = _Adapter();
    when(() => one.getAnnouncements()).thenAnswer(
      (_) async => [
        _announcement('old', 1),
        _announcement('read', 9, read: true),
      ],
    );
    when(
      () => two.getAnnouncements(),
    ).thenAnswer((_) async => [_announcement('new', 5)]);

    final state = await load([
      _account('a', 'one.example', one),
      _account('b', 'two.example', two),
    ]);

    expect(state.items.map((i) => i.announcement.id), ['new', 'old', 'read']);
  });

  test('⚠ 1 つのサーバーが落ちても、取れた分は出す', () async {
    final ok = _Adapter();
    final down = _Adapter();
    when(
      () => ok.getAnnouncements(),
    ).thenAnswer((_) async => [_announcement('a', 1)]);
    when(() => down.getAnnouncements()).thenThrow(StateError('boom'));

    final state = await load([
      _account('a', 'ok.example', ok),
      _account('b', 'down.example', down),
    ]);

    expect(state.items, hasLength(1));
    expect(state.failedHosts, ['down.example']);
  });

  test('全部落ちたらエラーにする（「お知らせはありません」と言わない）', () async {
    final down = _Adapter();
    when(() => down.getAnnouncements()).thenThrow(StateError('boom'));

    await expectLater(
      load([_account('a', 'down.example', down)]),
      throwsA(isA<StateError>()),
    );
  });

  test('お知らせに対応しないサーバーは数えない', () {
    final byHost = announcementAccountsByHost([
      _account('a', 'plain.example', _NoAnnouncementAdapter()),
    ]);

    expect(byHost, isEmpty);
  });

  test('⚠ 0 件のサーバーと落ちたサーバーだけなら、エラーにせず空を出す', () async {
    final empty = _Adapter();
    final down = _Adapter();
    when(() => empty.getAnnouncements()).thenAnswer((_) async => []);
    when(() => down.getAnnouncements()).thenThrow(StateError('boom'));

    final state = await load([
      _account('a', 'empty.example', empty),
      _account('b', 'down.example', down),
    ]);

    expect(state.items, isEmpty);
    expect(state.failedHosts, ['down.example']);
  });

  test('⚠⚠ 既読はまだ既読でないアカウントへ送る', () async {
    final first = _Adapter();
    final second = _Adapter();
    final already = _Adapter();
    when(() => first.dismissAnnouncement('a')).thenAnswer((_) async {});
    when(() => second.dismissAnnouncement('a')).thenAnswer((_) async {});

    final failures = await dismissUnifiedAnnouncement(
      UnifiedAnnouncement(
        host: 'one.example',
        announcement: _announcement('a', 1),
        accounts: [
          _account('me', 'one.example', first),
          _account('sub', 'one.example', second),
          _account('read', 'one.example', already),
        ],
        unreadAccounts: [
          _account('me', 'one.example', first),
          _account('sub', 'one.example', second),
        ],
      ),
    );

    expect(failures, isEmpty);
    verify(() => first.dismissAnnouncement('a')).called(1);
    verify(() => second.dismissAnnouncement('a')).called(1);
    verifyNever(() => already.dismissAnnouncement(any()));
  });

  test('⚠ 既読の失敗は、失敗したアカウントで返す（計装のホストを取り違えない）', () async {
    final ok = _Adapter();
    final down = _Adapter();
    when(() => ok.dismissAnnouncement('a')).thenAnswer((_) async {});
    when(() => down.dismissAnnouncement('a')).thenThrow(StateError('boom'));
    final okAccount = _account('me', 'one.example', ok);
    final downAccount = _account('sub', 'one.example', down);

    final failures = await dismissUnifiedAnnouncement(
      UnifiedAnnouncement(
        host: 'one.example',
        announcement: _announcement('a', 1),
        accounts: [okAccount, downAccount],
        unreadAccounts: [okAccount, downAccount],
      ),
    );

    expect(failures.single.account, same(downAccount));
    verify(() => ok.dismissAnnouncement('a')).called(1);
  });

  test('⚠ 1 アカウントの画面で既読にしたら、すべてのお知らせも取り直す', () async {
    final adapter = _Adapter();
    when(
      () => adapter.getAnnouncements(),
    ).thenAnswer((_) async => [_announcement('a', 1)]);
    when(() => adapter.dismissAnnouncement('a')).thenAnswer((_) async {});
    final container = ProviderContainer(
      overrides: [
        accountManagerProvider.overrideWith(
          () => _AccountNotifier([_account('me', 'one.example', adapter)]),
        ),
      ],
    );
    addTearDown(container.dispose);
    container.listen(unifiedAnnouncementProvider, (_, _) {});
    container.listen(announcementProvider, (_, _) {});
    await settle(container);
    await container.read(announcementProvider.future);
    clearInteractions(adapter);

    await container.read(announcementProvider.notifier).dismiss('a');
    // ⚠ settle は今の値が済んでいればすぐ返るので、作り直しと取得を先に流す。
    await pumpEventQueue();
    await settle(container);

    verify(() => adapter.getAnnouncements()).called(1);
  });
}
