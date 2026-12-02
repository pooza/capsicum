import 'dart:async';

import 'package:capsicum/src/model/account.dart';
import 'package:capsicum/src/model/account_key.dart';
import 'package:capsicum/src/model/offline_account.dart';
import 'package:capsicum/src/platform/notification_subsystem/notification_subsystem.dart';
import 'package:capsicum/src/provider/account_manager_provider.dart';
import 'package:capsicum/src/provider/announcement_provider.dart';
import 'package:capsicum/src/provider/platform_providers.dart';
import 'package:capsicum/src/provider/unified_announcement_provider.dart';
import 'package:capsicum/src/service/desktop_notification_dispatcher.dart';
import 'package:capsicum/src/service/notification_dedup_channel.dart';
import 'package:capsicum_backends/capsicum_backends.dart';
import 'package:capsicum_core/capsicum_core.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

/// #675 デスクトップ通知の全アカウント並列購読のロジック検証。
/// 購読の増減追従・アカウント横断 dedup・複数垢時の宛先表示を対象にする。
class _FakeAdapter extends Mock
    implements DecentralizedBackendAdapter, NotificationStreamSupport {}

class _MockUser extends Mock implements User {}

class _MockUserSecret extends Mock implements UserSecret {}

/// 全アカウントを並列購読するため、build を空状態で始めてテストから差し替える。
class _TestAccountNotifier extends AccountManagerNotifier {
  @override
  AccountManagerState build() => const AccountManagerState();

  void setAccounts(
    List<Account> accounts, {
    List<OfflineAccount> offline = const [],
  }) {
    state = AccountManagerState(
      accounts: accounts,
      current: accounts.isEmpty ? null : accounts.first,
      offlineAccounts: offline,
    );
  }
}

/// native への addEmitted を記録し、method channel は使わない dedup channel
/// (#674)。onRemotePresented はテストから直接発火させる。
class _FakeDedupChannel extends NotificationDedupChannel {
  final List<String> emitted = [];

  @override
  void start() {}

  @override
  Future<void> addEmitted(String key) async {
    emitted.add(key);
  }
}

/// show() 呼び出しを記録するだけの NotificationSubsystem。
class _RecordingSubsystem implements NotificationSubsystem {
  final List<({String title, String body, String? payload})> shown = [];

  @override
  Future<void> initialize({void Function(String? payload)? onTap}) async {}

  @override
  Future<bool> requestPermission() async => true;

  @override
  Future<void> show({
    required int id,
    required String title,
    required String body,
    String? payload,
    NotificationCategory category = NotificationCategory.message,
  }) async {
    shown.add((title: title, body: body, payload: payload));
  }
}

({Account account, StreamController<Notification> controller}) _makeAccount(
  String username,
  String host,
) {
  final controller = StreamController<Notification>.broadcast();
  final adapter = _FakeAdapter();
  when(
    () => adapter.streamNotifications(
      onParseError: any(named: 'onParseError'),
      onStreamError: any(named: 'onStreamError'),
      onReconnectExhausted: any(named: 'onReconnectExhausted'),
      onConnectionEvent: any(named: 'onConnectionEvent'),
    ),
  ).thenAnswer((_) => controller.stream);
  final account = Account(
    key: AccountKey(type: BackendType.mastodon, host: host, username: username),
    adapter: adapter,
    user: _MockUser(),
    userSecret: _MockUserSecret(),
  );
  return (account: account, controller: controller);
}

Notification _mention(String id, {User? user}) => Notification(
  id: id,
  type: NotificationType.mention,
  createdAt: DateTime(2026, 1, 1),
  user: user,
);

Notification _announcement(String id) => Notification(
  id: id,
  type: NotificationType.announcement,
  createdAt: DateTime(2026, 1, 1),
);

/// refresh() の呼び出し回数だけ数える announcementProvider の差し替え。
/// build() でネットワークを叩かないよう空状態を返す。
class _CountingAnnouncementNotifier extends AnnouncementNotifier {
  static int refreshCount = 0;

  @override
  Future<AnnouncementState> build() async => const AnnouncementState();

  @override
  Future<void> refresh() async => refreshCount++;
}

/// すべてのお知らせ (#1347) を取り直した回数。
int _unifiedBuilds = 0;

class _CountingUnifiedAnnouncementNotifier extends UnifiedAnnouncementNotifier {
  @override
  Future<UnifiedAnnouncementState> build() async {
    _unifiedBuilds++;
    return const UnifiedAnnouncementState();
  }
}

/// listener 発火とストリーム配信のためにマイクロタスクを 1 巡させる。
Future<void> _settle() => Future<void>.delayed(Duration.zero);

void main() {
  late _RecordingSubsystem subsystem;
  late _TestAccountNotifier notifier;
  late _FakeDedupChannel dedupChannel;
  late ProviderContainer container;

  setUp(() {
    subsystem = _RecordingSubsystem();
    dedupChannel = _FakeDedupChannel();
    _CountingAnnouncementNotifier.refreshCount = 0;
    _unifiedBuilds = 0;
    container = ProviderContainer(
      overrides: [
        notificationSubsystemProvider.overrideWithValue(subsystem),
        accountManagerProvider.overrideWith(_TestAccountNotifier.new),
        notificationDedupChannelProvider.overrideWithValue(dedupChannel),
        announcementProvider.overrideWith(_CountingAnnouncementNotifier.new),
        unifiedAnnouncementProvider.overrideWith(
          _CountingUnifiedAnnouncementNotifier.new,
        ),
      ],
    );
    notifier =
        container.read(accountManagerProvider.notifier) as _TestAccountNotifier;
    // dispatcher を alive にして start() の listen を張る。
    container.read(desktopNotificationDispatcherProvider);
  });

  tearDown(() => container.dispose());

  test('全ログインアカウントの通知ストリームを購読する', () async {
    final a = _makeAccount('alice', 'h1');
    final b = _makeAccount('bob', 'h2');
    notifier.setAccounts([a.account, b.account]);
    await _settle();

    a.controller.add(_mention('a1'));
    b.controller.add(_mention('b1'));
    await _settle();

    expect(subsystem.shown.length, 2);
  });

  test('後からログインしたアカウントも購読対象になる', () async {
    final a = _makeAccount('alice', 'h1');
    notifier.setAccounts([a.account]);
    await _settle();

    final b = _makeAccount('bob', 'h2');
    notifier.setAccounts([a.account, b.account]);
    await _settle();

    b.controller.add(_mention('b1'));
    await _settle();

    expect(subsystem.shown.length, 1);
  });

  test('ログアウトしたアカウントの購読は解除される', () async {
    final a = _makeAccount('alice', 'h1');
    final b = _makeAccount('bob', 'h2');
    notifier.setAccounts([a.account, b.account]);
    await _settle();

    // bob をログアウト。
    notifier.setAccounts([a.account]);
    await _settle();

    b.controller.add(_mention('b1'));
    await _settle();

    expect(subsystem.shown, isEmpty);
  });

  test('別アカウントで同じ notification.id でも両方表示する（横断 dedup の衝突回避）', () async {
    final a = _makeAccount('alice', 'h1');
    final b = _makeAccount('bob', 'h2');
    notifier.setAccounts([a.account, b.account]);
    await _settle();

    // 同一 id をそれぞれの垢のストリームに流す。
    a.controller.add(_mention('dup'));
    b.controller.add(_mention('dup'));
    await _settle();

    expect(subsystem.shown.length, 2);
  });

  test('同一アカウントの同一 id は 1 回だけ表示する', () async {
    final a = _makeAccount('alice', 'h1');
    notifier.setAccounts([a.account]);
    await _settle();

    a.controller
      ..add(_mention('same'))
      ..add(_mention('same'));
    await _settle();

    expect(subsystem.shown.length, 1);
  });

  test('複数垢のときは title に宛先ハンドルを添える', () async {
    final a = _makeAccount('alice', 'h1');
    final b = _makeAccount('bob', 'h2');
    notifier.setAccounts([a.account, b.account]);
    await _settle();

    final user = _MockUser();
    when(() => user.displayName).thenReturn('送信者');
    when(() => user.username).thenReturn('sender');
    b.controller.add(_mention('b1', user: user));
    await _settle();

    expect(subsystem.shown.single.title, contains('(@bob@h2)'));
  });

  // #1420: プッシュの経路（isMultiAccountForPush）と同じ判定にする。
  test('⚠⚠ オンライン 1 件 + オフライン 1 件でも、宛先を添える', () async {
    final a = _makeAccount('alice', 'h1');
    notifier.setAccounts(
      [a.account],
      offline: [
        OfflineAccount(
          key: AccountKey(
            type: BackendType.mastodon,
            host: 'h2',
            username: 'bob',
          ),
        ),
      ],
    );
    await _settle();

    final user = _MockUser();
    when(() => user.displayName).thenReturn('送信者');
    when(() => user.username).thenReturn('sender');
    a.controller.add(_mention('a1', user: user));
    await _settle();

    expect(subsystem.shown.single.title, endsWith(' (@alice@h1)'));
  });

  test('単一垢のときは title に宛先を添えない', () async {
    final a = _makeAccount('alice', 'h1');
    notifier.setAccounts([a.account]);
    await _settle();

    final user = _MockUser();
    when(() => user.displayName).thenReturn('送信者');
    when(() => user.username).thenReturn('sender');
    a.controller.add(_mention('a1', user: user));
    await _settle();

    expect(subsystem.shown.single.title, isNot(contains('@alice@h1')));
  });

  group('CW 付きの投稿の本文 (#1282)', () {
    Notification mentionWith({String? spoilerText, required String content}) =>
        Notification(
          id: 'a1',
          type: NotificationType.mention,
          createdAt: DateTime(2026, 1, 1),
          post: Post(
            id: 'p1',
            postedAt: DateTime(2026, 1, 1),
            author: _MockUser(),
            content: content,
            spoilerText: spoilerText,
          ),
        );

    Future<String> bodyOf(Notification n) async {
      final a = _makeAccount('alice', 'h1');
      notifier.setAccounts([a.account]);
      await _settle();
      a.controller.add(n);
      await _settle();
      return subsystem.shown.single.body;
    }

    test('見出しだけを出し、畳まれている本文を出さない', () async {
      final body = await bodyOf(
        mentionWith(spoilerText: 'ネタバレ', content: '犯人はヤス'),
      );
      expect(body, 'ネタバレ');
      expect(body, isNot(contains('犯人')));
    });

    test('見出しの無い CW（空文字）は固定の文言にし、本文へ落とさない', () async {
      final body = await bodyOf(mentionWith(spoilerText: '', content: '犯人はヤス'));
      expect(body, '閲覧注意');
    });

    test('CW が無ければ従来どおり本文を出す', () async {
      final body = await bodyOf(mentionWith(content: 'こんにちは'));
      expect(body, 'こんにちは');
    });
  });

  test('payload に宛先アカウントを含める', () async {
    final a = _makeAccount('alice', 'h1');
    notifier.setAccounts([a.account]);
    await _settle();

    a.controller.add(_mention('a1'));
    await _settle();

    expect(subsystem.shown.single.payload, contains('mastodon://alice@h1'));
  });

  test('表示時に native の既出集合へ relay 形式キーを伝える (#674)', () async {
    final a = _makeAccount('alice', 'h1');
    notifier.setAccounts([a.account]);
    await _settle();

    a.controller.add(_mention('a1'));
    await _settle();

    expect(dedupChannel.emitted, ['alice@h1|a1']);
  });

  test('⚠⚠ フィルターで出さない通知も native の既出集合へ伝える（後着の APNs を抑える）', () async {
    final a = _makeAccount('alice', 'h1');
    notifier.setAccounts([a.account]);
    await _settle();

    a.controller.add(
      Notification(
        id: 'f1',
        type: NotificationType.mention,
        createdAt: DateTime(2026, 1, 1),
        post: Post(
          id: 'p1',
          postedAt: DateTime(2026, 1, 1),
          author: const User(id: 'u', username: 'someone'),
          content: 'ほげ',
          filterMatches: const [
            FilterMatch(
              action: FilterAction.warn,
              contexts: {FilterContext.notifications},
            ),
          ],
        ),
      ),
    );
    await _settle();

    expect(subsystem.shown, isEmpty, reason: '伏せた投稿をバナーに出さない');
    expect(dedupChannel.emitted, [
      'alice@h1|f1',
    ], reason: '伝えないと、後から届いたネイティブのプッシュがそのまま出る');
  });

  test('APNs 先着済み (onRemotePresented) の通知は表示しない (#674)', () async {
    final a = _makeAccount('alice', 'h1');
    notifier.setAccounts([a.account]);
    await _settle();

    // native 側で APNs が先に表示済み。
    dedupChannel.onRemotePresented!('alice@h1|n1');
    a.controller.add(_mention('n1'));
    await _settle();

    expect(subsystem.shown, isEmpty);
    // スキップした通知のキーを native へ重ねて伝えない。
    expect(dedupChannel.emitted, isEmpty);

    // 別 id は通常どおり表示する。
    a.controller.add(_mention('n2'));
    await _settle();
    expect(subsystem.shown.length, 1);
  });

  // お知らせ一覧の取り直し (#888) と、その autoDispose ガード (#915 → #919)。
  group('お知らせイベントでの一覧取り直し', () {
    test('一覧が生きていれば取り直す', () async {
      final a = _makeAccount('alice', 'h1');
      notifier.setAccounts([a.account]);
      // 誰かが一覧を watch している状態 (お知らせ画面 / メニューバーの未読数)。
      container.listen(announcementProvider, (_, _) {});
      await _settle();

      a.controller.add(_announcement('ann1'));
      await _settle();

      expect(_CountingAnnouncementNotifier.refreshCount, 1);
    });

    // ここでガードを外すと、read が autoDispose provider を新規生成し、
    // build() と refresh() で同じ一覧を 2 回取って即破棄する。
    test('一覧が生きていなければ provider を起こさない', () async {
      final a = _makeAccount('alice', 'h1');
      notifier.setAccounts([a.account]);
      await _settle();

      a.controller.add(_announcement('ann1'));
      await _settle();

      expect(_CountingAnnouncementNotifier.refreshCount, 0);
      expect(container.exists(announcementProvider), isFalse);
    });

    // 通知そのものは従来どおり出す（取り直しをやめただけ）。
    test('取り直しを飛ばしても OS 通知は出す', () async {
      final a = _makeAccount('alice', 'h1');
      notifier.setAccounts([a.account]);
      await _settle();

      a.controller.add(_announcement('ann1'));
      await _settle();

      expect(subsystem.shown.length, 1);
    });

    // ⚠ すべてのお知らせ (#1347) は全アカウントのものなので、他垢のイベントでも
    // 取り直す（Codex の指摘・v2.9 のリリース PR）。
    test('非アクティブ垢のお知らせでも、すべてのお知らせは取り直す', () async {
      final a = _makeAccount('alice', 'h1');
      final b = _makeAccount('bob', 'h2');
      notifier.setAccounts([a.account, b.account]);
      container.listen(unifiedAnnouncementProvider, (_, _) {});
      await _settle();
      final before = _unifiedBuilds;

      b.controller.add(_announcement('ann1'));
      await _settle();
      // invalidate は印を付けるだけで、作り直すのは次に読まれたとき。
      await container.read(unifiedAnnouncementProvider.future);

      expect(_unifiedBuilds, greaterThan(before));
    });

    // 一覧は表示中アカウントのものなので、他垢のイベントでは触らない (#888)。
    test('非アクティブ垢のお知らせでは取り直さない', () async {
      final a = _makeAccount('alice', 'h1');
      final b = _makeAccount('bob', 'h2');
      // setAccounts は先頭をアクティブにする＝alice がアクティブ。
      notifier.setAccounts([a.account, b.account]);
      container.listen(announcementProvider, (_, _) {});
      await _settle();

      b.controller.add(_announcement('ann1'));
      await _settle();

      expect(_CountingAnnouncementNotifier.refreshCount, 0);
    });
  });
}
