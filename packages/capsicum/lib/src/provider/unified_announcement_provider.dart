import 'dart:async';

import 'package:capsicum_core/capsicum_core.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../model/account.dart';
import '../model/account_key.dart';
import '../service/sentry_op_failure.dart';
import 'account_manager_provider.dart';
import 'announcement_provider.dart';

/// お知らせとサーバーの組 (#1347)。
class UnifiedAnnouncement {
  const UnifiedAnnouncement({
    required this.host,
    required this.announcement,
    required this.accounts,
    this.unreadAccounts = const [],
    List<Announcement>? perAccount,
  }) : perAccount = perAccount ?? const [];

  final String host;

  /// ⚠ [Announcement.read] は「[unreadAccounts] が空か」に付け直してある。
  final Announcement announcement;

  /// このお知らせが**実際に返ってきた**アカウント。⚠ Misskey はアカウント宛ての
  /// お知らせがあるので、同じサーバーでも全員が持っているとは限らない。
  final List<Account> accounts;

  /// [accounts] のうち、まだ既読を付けていないもの。⚠ 既読はアカウントごとに付く。
  final List<Account> unreadAccounts;

  /// [accounts] と同じ並びの、そのアカウントで返ってきた値 (#1418)。⚠ リアクションの
  /// 「自分が付けた」はアカウントごとに違う。
  final List<Announcement> perAccount;

  /// リアクションを見せ、付け外しするアカウント (#1418)。そのサーバーに現在の
  /// アカウントがあればそれ、無ければ並びの先頭（2026-12-03 pooza）。別の
  /// アカウントで付けたい人は、アカウントごとのお知らせ画面を使う。
  Account reactionAccount(AccountKey? current) => accounts.firstWhere(
    (a) => a.key == current,
    orElse: () => accounts.first,
  );

  /// [account] から見たお知らせ。リアクションだけを、そのアカウントの値にする。
  Announcement announcementFor(Account account) {
    final i = accounts.indexWhere((a) => a.key == account.key);
    if (i < 0 || i >= perAccount.length) return announcement;
    return announcement.copyWith(reactions: perAccount[i].reactions);
  }
}

class UnifiedAnnouncementState {
  const UnifiedAnnouncementState({
    this.items = const [],
    this.failedHosts = const [],
    this.pendingAccounts = const [],
    this.totalAccounts = 0,
  });

  final List<UnifiedAnnouncement> items;

  /// 取得できなかったサーバー。⚠ 全部が失敗でなければ、取れた分は出す。
  /// ⚠ 同じサーバーのアカウントが 1 つでも落ちたら載せる（そのアカウント宛ての
  /// お知らせが欠けている）。
  final List<String> failedHosts;

  /// まだ返ってきていないアカウント (#1419)。「すべての通知」(#862) と同じく、
  /// 返ってきた順に出しながら、待っているものを画面に出す。
  final List<Account> pendingAccounts;

  /// 対象のアカウントの数（取得状況「M 件中 N 件」の分母）。
  final int totalAccounts;

  /// 全アカウントが返ったか（成功・失敗を問わない）。
  bool get isComplete => pendingAccounts.isEmpty;

  /// 返ってきたアカウントの数（成功 + 失敗）。
  int get settledCount => totalAccounts - pendingAccounts.length;
}

/// [accounts] をお知らせに対応するものだけに絞り、サーバーごとに束ねる。
Map<String, List<Account>> announcementAccountsByHost(List<Account> accounts) {
  final byHost = <String, List<Account>>{};
  for (final account in accounts) {
    if (account.adapter is! AnnouncementSupport) continue;
    byHost.putIfAbsent(account.key.host, () => []).add(account);
  }
  return byHost;
}

/// [targets] と同じ並びの取得結果を、(サーバー, ID) で 1 件に束ねる (#1347)。
/// 未読を先に、新しい順に並べる。[results] の null はまだ返っていない / 失敗した
/// アカウント。
///
/// ⚠⚠ **アカウントの並び順で束ねる**（#1419）。返ってきた順に足していくと、
/// 束ねたお知らせの代表（最初に見つけたアカウントの値）が返ってきた順で変わる。
/// 毎回それまでに返った分を頭から束ね直すので、返ってきた順に左右されない。
List<UnifiedAnnouncement> mergeUnifiedAnnouncements(
  List<Account> targets,
  List<List<Announcement>?> results,
) {
  final merged =
      <
        (String, String),
        ({
          Announcement announcement,
          List<Account> accounts,
          List<Account> unread,
          List<Announcement> perAccount,
        })
      >{};
  for (var i = 0; i < targets.length; i++) {
    final account = targets[i];
    for (final a in results[i] ?? const <Announcement>[]) {
      final entry = merged.putIfAbsent(
        (account.key.host, a.id),
        () => (
          announcement: a,
          accounts: <Account>[],
          unread: <Account>[],
          perAccount: <Announcement>[],
        ),
      );
      entry.accounts.add(account);
      entry.perAccount.add(a);
      if (!a.read) entry.unread.add(account);
    }
  }
  final items = [
    for (final MapEntry(key: (host, _), :value) in merged.entries)
      UnifiedAnnouncement(
        host: host,
        // ⚠ どれか 1 つでも未読なら未読（既読を付ける口を出す）。⚠ 同じサーバーの
        // 別のアカウントがまだ返っていない間は、後から未読に変わりうる（返れば直る）。
        announcement: value.announcement.copyWith(read: value.unread.isEmpty),
        accounts: value.accounts,
        unreadAccounts: value.unread,
        perAccount: value.perAccount,
      ),
  ];
  items.sort((a, b) {
    final read = (a.announcement.read ? 1 : 0).compareTo(
      b.announcement.read ? 1 : 0,
    );
    if (read != 0) return read;
    return b.announcement.publishedAt.compareTo(a.announcement.publishedAt);
  });
  return items;
}

/// すべてのアカウントのお知らせ (#1347)。未読を先に出す。
///
/// ⚠⚠ **同じサーバーでも全アカウントを引く。**Misskey の `/api/announcements` は
/// 「全員宛て ＋ 自分宛て」を返し、既読もアカウントごとに付く（Mastodon も既読は
/// アカウントごと）。先頭の 1 つだけだと、2 つ目のアカウント宛てのお知らせが
/// 出ず、2 つ目だけ未読のものが既読に見える。(サーバー, ID) で 1 件に束ねる。
///
/// ⚠⚠ **返ってきた順に出す**（#1419・「すべての通知」の #862 と同じ形）。全員を
/// `Future.wait` で待つと、応答の重いサーバーが 1 台あるだけで、ほかのサーバーの
/// お知らせも 1 件も出なかった。`build()` は「全員が待ち」ですぐ返し（一覧は初回は
/// 空・作り直しでは前の回の結果）、返ってきたアカウントの分から state を差し替える。
class UnifiedAnnouncementNotifier
    extends AutoDisposeAsyncNotifier<UnifiedAnnouncementState> {
  List<Account> _targets = const [];
  List<List<Announcement>?> _results = const [];
  List<bool> _settled = const [];
  // 失敗の報告は、全員が返ってからまとめて行う (#1246)。⚠ 返ってきた順に
  // 1 件ずつ送ると、回線が切れた 1 回でアカウントの数だけ error が飛ぶ。
  List<({Account account, Object error, StackTrace stackTrace})> _failures =
      const [];
  bool _reported = false;

  /// 作り直し（invalidate）と破棄で進める。⚠ 前の回の取得・付け外しが、後から
  /// 今の回の結果へ書き込まないように、始めたときの値と比べる。
  int _generation = 0;

  /// (アカウント, お知らせ ID) ごとの、最後に押した付け外しの番号（v2.16 の
  /// レビュー）。⚠ 素早く 2 回押すと、先に押した分の取り直しが後から着いて、
  /// 後に押した分の値を上書きする。巻き戻し・取り直しは最後に押した分だけが行う。
  final _reactionTaps = <(AccountKey, String), int>{};

  /// 今の回で全員が返ったら完了する（#1438）。⚠ `build()` は「全員が待ち」で
  /// すぐ返るので、引っ張って更新が `build()` の Future だけを待つと、くるくるが
  /// 取得の前に消える。作り直し・破棄で打ち切られた回も完了させる（待つ側を
  /// 置き去りにしない）。
  Completer<void> _allSettled = Completer<void>()..complete();

  /// 今の回の取得が全員ぶん返るまで待つ。
  Future<void> get allSettled => _allSettled.future;

  void _completeAllSettled() {
    if (!_allSettled.isCompleted) _allSettled.complete();
  }

  @override
  Future<UnifiedAnnouncementState> build() async {
    final generation = ++_generation;
    _completeAllSettled();
    final allSettled = _allSettled = Completer<void>();
    ref.onDispose(() {
      if (_generation == generation) _generation++;
      if (!allSettled.isCompleted) allSettled.complete();
    });
    final accounts = ref.watch(
      accountManagerProvider.select((state) => state.accounts),
    );
    final previousTargets = _targets;
    final previousResults = _results;
    final targets = _targets = announcementAccountsByHost(
      accounts,
    ).values.expand((e) => e).toList();
    // ⚠⚠ 対象のアカウントが前の回と同じなら、前の結果を出したまま取り直す
    // （v2.16 のレビュー）。捨てると、既読を押す・前面へ戻る・15 分ごとの取り直しの
    // たびに一覧が空になり、スクロールが先頭へ戻る（旧版の FutureProvider は前の値を
    // 出し続けていた）。返ってきたアカウントの分から差し替え、落ちたら消す。
    final sameTargets =
        previousTargets.length == targets.length &&
        previousResults.length == targets.length &&
        [
          for (var i = 0; i < targets.length; i++)
            previousTargets[i].key == targets[i].key,
        ].every((same) => same);
    _results = sameTargets
        ? List<List<Announcement>?>.of(previousResults)
        : List<List<Announcement>?>.filled(targets.length, null);
    _settled = List<bool>.filled(targets.length, false);
    _failures = [];
    _reported = false;
    if (targets.isEmpty) {
      _completeAllSettled();
      return const UnifiedAnnouncementState();
    }

    // ⚠⚠ **取得は `build()` の戻り値が state に載ってから始める。**Riverpod は
    // `build()` の Future が返った時点の値で state を上書きするので、それより前に
    // 返ってきた取得（キャッシュ・テストのモック）が state を差し替えると、
    // 初期状態（全員が待ち）で上書きされたまま止まる。⚠ 1 tick 遅れるだけ。
    Future(() {
      if (_generation != generation) return;
      for (var i = 0; i < targets.length; i++) {
        unawaited(_fetch(i, generation));
      }
    });

    return UnifiedAnnouncementState(
      items: mergeUnifiedAnnouncements(targets, _results),
      pendingAccounts: List.of(targets),
      totalAccounts: targets.length,
    );
  }

  Future<void> _fetch(int i, int generation) async {
    final account = _targets[i];
    List<Announcement>? result;
    Object? error;
    StackTrace? stackTrace;
    try {
      result = await (account.adapter as AnnouncementSupport)
          .getAnnouncements();
    } catch (e, st) {
      error = e;
      stackTrace = st;
    }
    if (_generation != generation) return;
    if (error != null) {
      // 前の回から引き継いだ結果を出し続けない（取れなかったサーバーとして出す）。
      _results[i] = null;
      _failures.add((
        account: account,
        error: error,
        stackTrace: stackTrace ?? StackTrace.empty,
      ));
    } else {
      _results[i] = result;
    }
    _settled[i] = true;
    _publish();
  }

  void _publish() {
    final pending = [
      for (var i = 0; i < _targets.length; i++)
        if (!_settled[i]) _targets[i],
    ];
    if (pending.isEmpty) {
      if (!_reported) {
        _reported = true;
        reportFanOutFailures(
          tagKey: 'announcement.list',
          operation: 'unified_fetch',
          failures: _failures,
          totalAccounts: _targets.length,
        );
      }
      // ⚠ 全部が落ちたときだけエラーにする。取れたサーバーが 0 件なだけなら
      // 「お知らせはありません」＋取れなかったサーバーを出す。
      if (_failures.length == _targets.length) {
        state = AsyncError(_failures.first.error, _failures.first.stackTrace);
        _completeAllSettled();
        return;
      }
    }
    state = AsyncData(
      UnifiedAnnouncementState(
        items: mergeUnifiedAnnouncements(_targets, _results),
        failedHosts: _failures.map((f) => f.account.key.host).toSet().toList()
          ..sort(),
        pendingAccounts: pending,
        totalAccounts: _targets.length,
      ),
    );
    if (pending.isEmpty) _completeAllSettled();
  }

  /// [account] で、お知らせ [id] のリアクション [name] を付け外しする (#1418)。
  ///
  /// アカウントごとの画面（`announcementProvider.toggleReaction`）と同じく、
  /// 楽観更新 → サーバーの値でリアクションだけ差し替え、失敗したらその 1 件だけ
  /// 戻して投げ直す。⚠ 送り先は**そのアカウント**（現在のアカウントではない）。
  Future<void> toggleReaction(
    Account account,
    String id,
    String name, {
    required bool add,
  }) async {
    final adapter = account.adapter;
    if (adapter is! AnnouncementReactionSupport) return;
    final generation = _generation;
    final i = _targets.indexWhere((t) => t.key == account.key);
    if (i < 0) return;

    Announcement? original;
    for (final a in _results[i] ?? const <Announcement>[]) {
      if (a.id == id) original = a;
    }
    if (original == null) return;

    final tapKey = (account.key, id);
    final tap = (_reactionTaps[tapKey] ?? 0) + 1;
    _reactionTaps[tapKey] = tap;
    bool isLatestTap() => _reactionTaps[tapKey] == tap;

    void replace(Announcement Function(Announcement) update) {
      if (_generation != generation) return;
      final list = _results[i];
      if (list == null) return;
      _results[i] = [for (final a in list) a.id == id ? update(a) : a];
      _publish();
    }

    replace((a) => applyAnnouncementReactionToggle(a, name, add: add));
    try {
      if (add) {
        await (adapter as AnnouncementReactionSupport).addAnnouncementReaction(
          id,
          name,
        );
      } else {
        await (adapter as AnnouncementReactionSupport)
            .removeAnnouncementReaction(id, name);
      }
    } catch (e, st) {
      // ⚠ その 1 件だけ戻す（付け外しの間に入った別の変更を巻き戻さない）。
      // ⚠ 後から押した分があれば戻さない（その分の楽観値を消さない）。
      final before = original;
      if (isLatestTap()) {
        replace((a) => a.copyWith(reactions: before.reactions));
      }
      reportOpFailure(
        tagKey: 'announcement.op',
        operation: add ? 'unified_add_reaction' : 'unified_remove_reaction',
        error: e,
        stackTrace: st,
        account: account,
      );
      rethrow;
    }
    // サーバーの値でリアクションだけ差し替える。取れなければ楽観値のまま。
    // ⚠ 後から押した分があれば、そちらの取り直しに任せる（古い値で上書きしない）。
    if (!isLatestTap()) return;
    try {
      final refreshed = await (adapter as AnnouncementSupport)
          .getAnnouncements();
      if (!isLatestTap()) return;
      for (final a in refreshed) {
        if (a.id == id) {
          replace((current) => current.copyWith(reactions: a.reactions));
          break;
        }
      }
    } catch (_) {}
  }
}

final unifiedAnnouncementProvider =
    AsyncNotifierProvider.autoDispose<
      UnifiedAnnouncementNotifier,
      UnifiedAnnouncementState
    >(UnifiedAnnouncementNotifier.new);

/// 既読を付ける。⚠ まだ既読でない全アカウントへ送る（どれか 1 つだけだと、別の
/// アカウントへ切り替えたときに同じお知らせが未読で戻ってくる）。
///
/// 失敗したアカウントを返す（空なら全部成功）。⚠ 計装は失敗した**そのアカウント**の
/// ホストで付ける（画面の現在のアカウントではない）ので、呼び出し側へ返す。
Future<List<({Account account, Object error, StackTrace stackTrace})>>
dismissUnifiedAnnouncement(UnifiedAnnouncement item) async {
  final failures = <({Account account, Object error, StackTrace stackTrace})>[];
  await Future.wait(
    item.unreadAccounts.map((account) async {
      try {
        await (account.adapter as AnnouncementSupport).dismissAnnouncement(
          item.announcement.id,
        );
      } catch (e, st) {
        failures.add((account: account, error: e, stackTrace: st));
      }
    }),
  );
  return failures;
}

/// ルートの [ProviderContainer] (#1347)。
///
/// ⚠ 依存を持たない provider はルートに載るので、デッキのカラムのスコープ
/// （`deck_screen.dart` の `_containerFor`）から読んでもルートが返る。カラムの
/// スコープの `announcementProvider` はそのカラムのアカウントのもので、未読の
/// バッジを持つ現在のアカウントのものではない。
final rootProviderContainerProvider = Provider<ProviderContainer>(
  (ref) => ref.container,
);
