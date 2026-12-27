import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:capsicum_backends/capsicum_backends.dart';
import 'package:capsicum_core/capsicum_core.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:sentry_flutter/sentry_flutter.dart';

import '../constants.dart';
import '../model/account.dart';
import '../model/account_key.dart';
import '../model/offline_account.dart';
import '../preset_servers.dart';
import '../service/account_storage.dart';
import '../service/akkoma_filter_report.dart';
import '../service/annict_draft_store.dart';
import '../service/background_notification_service.dart';
import '../service/compose_draft_store.dart';
import '../service/info_bot_follow_keeper.dart';
import '../service/notification_label_cache.dart';
import '../service/push_disabled_accounts.dart';
import '../service/push_muted_alerts.dart';
import '../service/push_registration_service.dart';
import '../service/secret_service_probe.dart';
import '../service/secure_storage_health.dart';
import '../service/sentry_op_failure.dart';
import '../service/server_metadata_cache.dart';
import '../service/timeline_cache.dart';
import '../service/wns_service.dart';
import '../util/action_labels.dart';
import '../util/exception_scrub.dart';
import '../util/login_error.dart';
import '../util/sentry_tag_hash.dart';
import 'preferences_provider.dart';

/// State: list of accounts + currently selected account.
class AccountManagerState {
  final List<Account> accounts;
  final Account? current;

  /// 到達不能でオンライン復元できていないログイン済みアカウント (#792)。
  /// 一覧から消さず切替 UI に greyed 表示し、背景リトライで [accounts] へ昇格
  /// させる。`accounts` が空でもこれが非空なら「ログアウト」ではない。
  final List<OfflineAccount> offlineAccounts;

  const AccountManagerState({
    this.accounts = const [],
    this.current,
    this.offlineAccounts = const [],
  });

  /// 「ログイン済みとみなす」かどうかの単一の判定 (#917)。
  ///
  /// [current] が null でも [offlineAccounts] が残っていれば **ログアウトでは
  /// ない**。到達不能なだけで secret は保持しており、復帰すれば昇格する (#792)。
  ///
  /// **この判定を各所に書き散らさないこと。**#792 は splash 側にだけ入れて
  /// router の redirect に入れ忘れており、splash が `/home` へ送った直後に
  /// redirect が `/server` へ引き戻していた。オフライン起動でログイン画面が
  /// 出る (#917) の原因はその二重管理だった。
  bool get hasSession => current != null || offlineAccounts.isNotEmpty;

  /// 未指定と「明示 null」を区別するための番兵。`current` は logout で null に
  /// 落とす経路があるため、`current ?? this.current` だと null 化を表現できない。
  static const _unset = Object();

  AccountManagerState copyWith({
    List<Account>? accounts,
    Object? current = _unset,
    List<OfflineAccount>? offlineAccounts,
  }) => AccountManagerState(
    accounts: accounts ?? this.accounts,
    current: identical(current, _unset) ? this.current : current as Account?,
    offlineAccounts: offlineAccounts ?? this.offlineAccounts,
  );
}

/// オフライン保持アカウントの背景再試行、立ち上がりの間隔 (#792)。
/// サーバー再構築直後の復帰を素早く拾うために短く刻む。
const kOfflineRetryRampUp = [
  Duration(seconds: 2),
  Duration(seconds: 5),
  Duration(seconds: 15),
  Duration(seconds: 30),
];

/// 立ち上がりを使い切った後の定常間隔 (#938)。
const kOfflineRetrySteadyInterval = Duration(seconds: 60);

/// [attempt] 回目（0 始まり）の背景再試行までの待ち時間 (#938)。
///
/// **どの [attempt] に対しても値を返す＝打ち切らないのが本質。** 以前は
/// [kOfflineRetryRampUp] の 4 回・計 52 秒でループを終了し、以降の自動トリガが
/// 一切無かったため「接続が戻っても、画面を開いたまま待っていてもタイムラインへ
/// 復帰しない」状態になっていた。
///
/// #792 が想定していたのはサーバー再構築中の一時的な不通で、その文脈なら 52 秒は
/// 妥当だった。しかし #917 で **この画面は端末側がオフラインのときにも出る**ことが
/// 分かった。機内モードや回線断から復帰するのはたいてい 52 秒より後なので、
/// **この画面が最も出やすい状況でこそ自動復帰が効かない**という形だった。
///
/// 常駐コストはオフライン保持中のアカウント 1 つにつき 60 秒に 1 回の probe。
/// オンラインへ戻れば対象が空になりループ自体が終わる。モバイルはバックグラウンド
/// で実行が止まるので、そこは
/// [AccountManagerNotifier.refreshOfflineRestoresOnResume] が復帰時に補う。
Duration offlineRetryDelay(int attempt) => attempt < kOfflineRetryRampUp.length
    ? kOfflineRetryRampUp[attempt]
    : kOfflineRetrySteadyInterval;

/// 起動時の初回 probe が「接続を即断られた」ときに、もう一度試すまでの待ち (#989)。
///
/// ⚠ **[kOfflineRetryRampUp] の前に挟まる別物**で、あちらの代わりではない。
/// ramp-up の初回は 2 秒あり、起動直後の一瞬のグリッチを吸うには長すぎる。
/// 実測では失敗から **213 ms 後**には同じホストへ到達できていたので、その手前で
/// 1 回だけ拾いにいく。
///
/// **長くしない。** ここで待った分は起動が遅くなり、[restoreSessions] は全
/// アカウントを並列 probe しているので待ちは全体に効く。失敗が本物（本当に
/// 回線が無い）だったときのコストが、そのまま起動の遅延になる。
const kInitialProbeRetryDelay = Duration(milliseconds: 300);

/// 起動時の復元で、1 アカウントの probe を待つ上限 (#1294)。
///
/// ⚠⚠ **[restoreSessions] は全アカウントの probe を待ってからスプラッシュを
/// 抜ける。**1 本あたりの上限は接続 15 秒・受信 60 秒（`kAdapterReceiveTimeout`）
/// なので、**接続は受けるが応答を返さないサーバーが 1 台でもあると、スプラッシュが
/// 1 分以上回り続けた**（利用者にはハングと区別がつかない）。「断られた」「名前解決
/// できない」は速く落ちてオフライン保持へ回るが、「繋がるが返さない」形だけが
/// 受信タイムアウトまで全体を引きずっていた。
///
/// 締切を過ぎたアカウントは一時的な到達不能と同じ扱い（オフライン保持＋背景
/// リトライ）にして、**復元できたアカウントで先にタイムラインを出す**。
///
/// 値の根拠: 正常な起動は 9 アカウントでも約 1.1 秒（2026-10-16 の Sentry）。
/// 接続の上限（15 秒）より短くし、接続が遅いだけのサーバーも同じ扱いにする
/// （背景リトライが 2 秒後から拾い直す）。
const kRestoreStartupDeadline = Duration(seconds: 10);

/// [newcomer] を先頭に置いた一覧を返す。⚠ **同じキーの既存 entry は落とす** (#1110)。
///
/// ログイン済みのアカウントを「アカウントを追加」から足し直すと、落とさない限り
/// 一覧に同じアカウントが 2 件並ぶ。⚠ **索引側（[AccountStorage.addAccount]）は
/// `contains` で弾いている**ので、起動し直すと 1 件に戻る——**再起動で消える＝
/// 気づきにくい**不具合だった。
///
/// ⚠ **先頭へ置く意味は「現在のアカウント」ではなく並び順**。足し直しでも並びは
/// 新しい方に寄せる（`current` は呼び出し側が別に差し替える）。
///
/// オフライン保持 entry の重複排除 (#792) と同じ形。**片方だけ直さないこと。**
List<Account> withAccountAtFront(List<Account> accounts, Account newcomer) => [
  newcomer,
  ...accounts.where((a) => a.key != newcomer.key),
];

/// プッシュの宛先を見出しに添えるべき「複数アカウント」か (#1407)。
///
/// ⚠ **オフライン保持中のアカウントも数える。**まだ復元できていなくても
/// relay の購読は生きていて、プッシュは届く。同じキーは 1 つに数える。
bool isMultiAccountForPush(AccountManagerState state) {
  final keys = <AccountKey>{
    for (final a in state.accounts) a.key,
    for (final o in state.offlineAccounts) o.key,
  };
  return keys.length > 1;
}

class AccountManagerNotifier extends Notifier<AccountManagerState> {
  @override
  AccountManagerState build() {
    ref.onDispose(() => _disposed = true);
    // 複数アカウントかどうかを、バックグラウンドのプッシュ表示へ写す (#1407)。
    // ⚠ 一覧を書き換える箇所は 10 か所を超えるので、1 か所ずつ足さずここで受ける。
    // 起動時の復元は 1 件ずつ埋まるので、値が変わったときだけ書く。
    //
    // ⚠⚠ **初回（previous == null）は書かない**（#1420・Windows 側と揃えた）。
    // 起動直後の空の状態で書くと、前回「複数」だった写しを「単数」で上書きし、
    // 復元が済むまでに届いたバックグラウンドのプッシュに宛先が付かない。
    // 初回の値は、復元の完了時の [_saveMultiAccountFlag] で載る。
    listenSelf((previous, next) {
      if (previous == null) return;
      final multi = isMultiAccountForPush(next);
      if (isMultiAccountForPush(previous) == multi) return;
      _saveMultiAccountFlag(multi);
      // Windows の native 受信は shared_preferences を読めないので、
      // push_labels.json にも写す (#1412)。アカウントの増減の各所でも書き直して
      // いるが、オフライン保持の出入りなど値だけが変わる場合もここで拾う。
      // ⚠ 初回は上で返している: 起動直後の空の状態で書くと push_labels.json が
      // 消え、復元が済むまで bg task が既定ラベルに倒れる。復元の完了時にも
      // 同期しているので、初回の値はそちらで載る。
      unawaited(
        _syncWindowsPushLabels().catchError((Object e) {
          // ⚠ 例外の中身は出さない（exception_scrub_guard・型だけ）。
          debugPrint(
            'capsicum: push labels multi_account sync failed: '
            '${e.runtimeType}',
          );
        }),
      );
    });
    return const AccountManagerState();
  }

  /// 複数アカウントかどうかの写しを書く (#1407)。待たない。
  ///
  /// 写しが書けなくても、見出しに宛先が付かないだけ（従来どおり）。
  void _saveMultiAccountFlag(bool multi) {
    unawaited(
      NotificationLabelCache.saveMultiAccount(multi).catchError((Object e) {
        // ⚠ 例外の中身は出さない（exception_scrub_guard・型だけ）。
        debugPrint(
          'capsicum: notif multi_account save failed: ${e.runtimeType}',
        );
      }),
    );
  }

  /// provider が破棄されたか。背景再試行ループ ([_runOfflineRetryLoop]) は
  /// 打ち切りを持たないので、これを見て抜ける。
  bool _disposed = false;

  /// 背景再試行ループが走っているか。ループが無限になった (#938) 以上、
  /// 二重起動すると probe が恒久的に 2 倍走る。
  bool _offlineRetryLoopRunning = false;

  /// host ごとのモロヘイヤ自動再検出の最終実行時刻。フォアグラウンド復帰 / ドロワー
  /// 表示のたびに `/about` を叩かないよう TTL で間引く (#775)。
  final _mulukhiyaAutoRefreshedAt = <String, DateTime>{};
  static const _mulukhiyaAutoRefreshTtl = kServerMetadataFreshnessTtl;

  /// アカウントごとの [User] 最終取得時刻。フォアグラウンド復帰のたびに
  /// `getMyself()` を叩かないよう TTL で間引く (#1185)。
  ///
  /// ⚠ **host ではなく [AccountKey] で持つ。**同一 host に複数アカウントが
  /// あるとき、片方の取得でもう片方の TTL を消費してはいけない。
  final _currentUserRefreshedAt = <AccountKey, DateTime>{};

  /// 明示ログイン（[addAccount]）が完了したが、まだホームへ遷移していない
  /// (#1057)。
  ///
  /// ⚠⚠ **ログイン後の遷移を `LoginScreen` の生死に依存させないための旗。**
  /// Android の OAuth は loopback callback（#276 / #654）なので、認可のあいだ
  /// アプリはバックグラウンドに回り**キャッシュアプリ freezer に凍結される**。
  /// 手動で戻すと解凍されてトークン交換が完走するが、その時点で `LoginScreen`
  /// が生きているとは限らない。生きていないと `if (!mounted) return;` で
  /// 黙って抜け、**アカウントだけ増えて画面はサーバー選択のまま**になる。
  ///
  /// ⚠ **「ログイン済みなら auth 画面から追い出す」では直せない。**設定から
  /// 2 つ目のアカウントを足すときも `/server` を開くので、ログイン状態だけを
  /// 見て飛ばすと**その導線を壊す**。見るのは「今この瞬間に addAccount が
  /// 完了したか」だけにする。
  ///
  /// ⚠ [addAccount] の呼び出し元は `LoginScreen` の 1 箇所だけで、セッション
  /// 復元（[restoreSessions]）はここを通らない。だから起動時の復元でこの旗は
  /// 立たない。
  bool _pendingPostLogin = false;

  /// 旗を読み取り、同時に落とす。`routerProvider` の listener から呼ぶ
  /// (#1057)。
  ///
  /// ⚠ **必ず消費すること。**残すと、次にこの listener が走ったとき（＝別の
  /// 理由でアカウント一覧が動いたとき）にホームへ引き戻される。
  bool consumePendingPostLogin() {
    final pending = _pendingPostLogin;
    _pendingPostLogin = false;
    return pending;
  }

  Future<void> addAccount(Account account) async {
    final storage = ref.read(accountStorageProvider);
    final secrets = <String, String>{
      'access_token': account.userSecret.accessToken,
      if (account.userSecret.refreshToken != null)
        'refresh_token': account.userSecret.refreshToken!,
      if (account.clientSecret != null) ...{
        'client_id': account.clientSecret!.clientId,
        'client_secret': account.clientSecret!.clientSecret,
      },
    };
    await storage.saveAccount(account.key.toStorageKey(), secrets);

    // Detect timeline availability (non-blocking).
    final adapter = account.adapter;
    if (adapter is MastodonAdapter) {
      try {
        await adapter.detectTimelineAvailability();
      } catch (e) {
        debugLogException(
          'capsicum: addAccount: detectTimelineAvailability failed for '
          '${sentrySafeAccount(account.key)}',
          e,
        );
      }
    }

    // Detect mulukhiya on the server (non-blocking — failure is fine).
    final mulukhiya = await _detectMulukhiya(
      account.key.host,
      token: account.userSecret.accessToken,
    );
    if (mulukhiya != null) {
      if (account.adapter is MastodonAdapter) {
        (account.adapter as MastodonAdapter).applyAdminRoleIds(
          mulukhiya.adminRoleIds,
        );
      } else if (account.adapter is MisskeyAdapter) {
        (account.adapter as MisskeyAdapter).applyAdminRoleIds(
          mulukhiya.adminRoleIds,
        );
      }
    }
    final enriched = mulukhiya != null
        ? Account(
            key: account.key,
            adapter: account.adapter,
            user: account.user,
            userSecret: account.userSecret,
            clientSecret: account.clientSecret,
            mulukhiya: mulukhiya,
            softwareVersion: account.softwareVersion,
          )
        : account;

    // ⚠ 足す前の時点でプリセットのアカウントが居たか (#1237)。下の登録で、
    // 「いま初めてプリセットが居るようになった」回を見分けるのに使う。
    final hadPreset = hasPresetAccountIn(
      accounts: state.accounts.map((a) => a.key),
      offlineAccounts: state.offlineAccounts.map((o) => o.key),
    );
    final newAccounts = withAccountAtFront(state.accounts, enriched);
    // 手動ログインで復帰したサーバーがオフライン保持中なら、その entry を落と
    // して二重表示を防ぐ (#792)。
    final offline = state.offlineAccounts
        .where((o) => o.key != enriched.key)
        .toList();
    // ログイン直後はホームタイムラインを表示する。前回のタブ復元が走ると、
    // 存在しないリスト / ハッシュタグを参照してエラーになりうる。
    //
    // ⚠ **ここでやる (#1057)。**以前は `LoginScreen` の `mounted` ガードより
    // 後ろにあったので、**画面が消えていると保存だけ完走してタブは前回のまま**
    // という非対称になっていた。遷移と同じ理由でここへ移す。
    ref
        .read(lastTabProvider(enriched.key.toStorageKey()).notifier)
        .save('timeline:home');

    // ⚠ **state を差し替える前に立てる (#1057)。**listener は state の変化で
    // 走るので、後に立てると「旗が立つ前の通知」を見ることになる。
    _pendingPostLogin = true;
    state = state.copyWith(
      accounts: newAccounts,
      current: enriched,
      offlineAccounts: offline,
    );

    // Prefetch server metadata for badge display (non-blocking). Misskey
    // フォークの偽 Mastodon 互換版で name/icon が化けないよう型ヒントを渡す (#827)。
    ServerMetadataCache.instance.fetch(
      account.key.host,
      preferMisskey: account.adapter is MisskeyFamily,
    );

    // ログインしたときに、外れていたお知らせボットのフォローを戻す (#1402)。
    // ⚠ 待たない（ログインを遅らせない）。
    unawaited(InfoBotFollowKeeper.ensureFor(enriched));

    // 通知ラベル（ブースト/投稿）を FCM バックグラウンド isolate 用に焼く。
    // registerAccount より先に完了させる: 登録直後に届く最初のプッシュが
    // ラベル未保存のまま既定値（ブースト/投稿）に化けないように。
    await _persistNotificationLabels(enriched);
    await _syncWindowsPushLabels();

    // プッシュ通知登録（ベストエフォート）。
    // 既存アカウントにプリセットサーバーがあれば、新規アカウントも登録対象。
    // ⚠⚠ **届かないアカウントも数える**（[hasPresetAccountIn]）。プリセットの
    // サーバーが落ちている間に外部サーバーを足した人を、登録から外さない。
    final hasPreset = hasPresetAccountIn(
      accounts: newAccounts.map((a) => a.key),
      offlineAccounts: offline.map((o) => o.key),
    );
    // ⚠⚠ **プリセットを足して初めて対象になったアカウントも、ここで登録する**
    // (#1237)。以前は足したアカウントしか登録せず、先に居た外部サーバーの
    // アカウントは**次に起動するまで「登録対象外」のまま**だった（通知が届かない）。
    // ⚠ 全員を登録する回は、プリセットのアカウントを先に済ませる
    // （`PushRegistrationService.registrationWaves`）。
    unawaited(
      PushRegistrationService.registerAccounts(
        accountsToRegisterAfterAdd(
          added: enriched,
          all: newAccounts,
          hadPreset: hadPreset,
          hasPreset: hasPreset,
        ),
        eligible: hasPreset,
      ),
    );
  }

  /// [clearUnread] が false なら、切替先の未読の印を消さない。
  ///
  /// ⚠ デッキのドロワーを開くときの切り替え（#1286）がこれ。ドロワーを開いて
  /// 閉じただけで未読の印が消えていた (#1293)。利用者がアカウントを選んだ
  /// 切り替えは、従来どおり消す。
  ///
  /// ⚠ [account] が一覧に無ければ何もしない（v2.10 リリース前レビュー・#1372）。
  /// メニューを組んでから選ぶまでの間にそのアカウントをログアウトすると、
  /// ログアウト済みのアカウントが現在のアカウントとして戻っていた。⚠ 一覧に
  /// あれば、渡されたものではなく**一覧の側**を使う（渡されたものは組んだ時点の
  /// 写しで、その後の [updateUserOf] を取りこぼしている）。
  void switchAccount(Account account, {bool clearUnread = true}) {
    final live = state.accounts.where((a) => a.key == account.key).firstOrNull;
    if (live == null) {
      debugPrint(
        'capsicum: switchAccount: ${sentrySafeAccount(account.key)} '
        'is no longer in the account list; ignored',
      );
      return;
    }
    final reordered = [live, ...state.accounts.where((a) => a.key != live.key)];
    state = state.copyWith(accounts: reordered, current: live);

    // Persist MRU order in background (failure is non-fatal).
    final storage = ref.read(accountStorageProvider);
    storage.touchAccount(live.key.toStorageKey()).catchError((_) {});

    // Clear unread notification count for the account we're switching to.
    if (clearUnread) {
      BackgroundNotificationService.clearUnreadCount(live.key.toStorageKey());
    }

    // Prefetch server metadata for badge display (non-blocking). Misskey
    // フォークの偽 Mastodon 互換版で name/icon が化けないよう型ヒントを渡す (#827)。
    ServerMetadataCache.instance.fetch(
      live.key.host,
      preferMisskey: live.adapter is MisskeyFamily,
    );
  }

  /// [key] のアカウントの情報を更新する。
  ///
  /// ⚠ デッキのカラムから開いた画面は、現在のアカウントとは別のアカウントを
  /// 操作していることがある。「現在のアカウントを更新する」形にすると、現在の
  /// アカウントに別人の情報を書いてしまう（その形の `updateCurrentUser` は
  /// #1361 で消した）。⚠ 画面の `ref` で現在のアカウントを確かめてから呼ぶ形に
  /// しない（保存の応答を待つ間に画面が閉じられると、破棄済みの `ref` が投げる）。
  void updateUserOf(AccountKey key, User user) {
    final current = state.current;
    final accounts = state.accounts
        .map((a) => a.key == key ? a.copyWithUser(user) : a)
        .toList();
    state = state.copyWith(
      accounts: accounts,
      current: current?.key == key ? current!.copyWithUser(user) : current,
    );
  }

  Future<void> logout(Account account) async {
    // プッシュ通知登録解除（ベストエフォート）。終わったらトークンを取り消す
    // (#1401)。⚠ 順番は「解除 → 取り消し」。解除は同じトークンで叩くので、
    // 先に取り消すと 401 で落ちる。⚠ 削除そのものは待たない（今どおり）。
    // ⚠⚠ **取り消す直前に、同じアカウントが入り直していないかを見る**（リリース
    // 前レビュー・2026-11-22）。Mastodon は同じアプリ・同じ利用者・同じスコープ
    // なら同じトークンを返す（Doorkeeper の `reuse_access_token`）。解除が遅い回
    // に消してすぐ入れ直すと、遅れて走る取り消しが入れ直したほうを無効にする。
    unawaited(
      PushRegistrationService.unregisterAccount(account).whenComplete(
        () => revokeTokenOnLogout(
          account,
          readded: () => _isSignedIn(account.key),
        ),
      ),
    );
    await NotificationLabelCache.remove(_notificationLabelKey(account.key));

    final storage = ref.read(accountStorageProvider);
    await storage.removeAccount(account.key.toStorageKey());
    // 起動時に先出しする TL のキャッシュ (#890) は、ログアウトしたアカウントの
    // 投稿を残さないよう捨てる。contextKey が一致しなければ使われない作りだが、
    // 端末上に残す理由も無い。
    await TimelineCache.clear();
    // 書きかけの自動保存スロットも捨てる (#964)。放っておくと孤児キーが溜まり、
    // 同じ `@user@host` で入り直したときに前の持ち主の書きかけが出てくる。
    await ComposeDraftStore.clearForAccount(account.key.toStorageKey());
    // Annict の感想・記録の下書きも同じ理由で捨てる (#1382)。
    await AnnictDraftStore.clearForAccount(account.key.toStorageKey());
    // プッシュ通知をオフにした印も捨てる (#1408)。残すと、入り直したときに
    // 何も知らせないままオフで始まる。
    await PushDisabledAccounts.forget(account.key.toStorageKey());
    // 受け取らない通知の分類も捨てる (#1411・同じ理由)。
    await PushMutedAlerts.forget(account.key.toStorageKey());

    final remaining = state.accounts
        .where((a) => a.key != account.key)
        .toList();

    final next = (state.current?.key == account.key)
        ? (remaining.isNotEmpty ? remaining.first : null)
        : state.current;

    state = state.copyWith(
      accounts: remaining,
      current: next,
      offlineAccounts: state.offlineAccounts
          .where((o) => o.key != account.key)
          .toList(),
    );
    // 残ったアカウントのラベルで push_labels.json を更新（削除分を落とす、#770）。
    await _syncWindowsPushLabels();
  }

  /// [key] のアカウントがいま登録されているか（接続中・未接続のどちらでも）。
  ///
  /// ⚠ 削除の後始末から遅れて呼ぶので、読めなければ「いない」とみなす。
  bool _isSignedIn(AccountKey key) {
    try {
      return state.accounts.any((a) => a.key == key) ||
          state.offlineAccounts.any((o) => o.key == key);
    } catch (_) {
      return false;
    }
  }

  /// アカウントの削除で、サーバー側のトークンを取り消す (#1401)。
  ///
  /// 取り消さないと、サーバーの「連携アプリ」に capsicum の承認が残り続け、
  /// ログインし直すたびに溜まっていく。
  ///
  /// ⚠ **失敗しても何もしない**（オフライン・サーバー停止・既に失効・取り消しの口が
  /// 無い古い Misskey）。端末側の削除はもう終わっているので、止める理由が無い。
  /// ⚠ 例外の中身はログに出さない（型だけ・exception_scrub_guard）。
  ///
  /// [readded] が true を返したら（同じアカウントが入り直している）取り消さない。
  @visibleForTesting
  static Future<void> revokeTokenOnLogout(
    Account account, {
    bool Function()? readded,
  }) async {
    final adapter = account.adapter;
    if (adapter is! TokenRevokeSupport) return;
    if (readded?.call() ?? false) return;
    // ⚠ Mastodon（Akkoma を含む）の取り消しはクライアントの資格情報が要り、
    // 無ければアダプタが黙って何もしない。古いアカウントで取り消しが一度も効いて
    // いないかを見られるように残す（v2.15 のリリース前レビュー・#1428）。
    if (account.key.type == BackendType.mastodon &&
        account.clientSecret == null) {
      Sentry.captureMessage(
        'logout.revoke_skipped',
        level: SentryLevel.warning,
        withScope: (scope) {
          scope.setTag('logout.op', 'revoke_skipped');
          scope.setTag('host', account.key.host);
          scope.setTag('backend', account.key.type.name);
        },
      );
      return;
    }
    try {
      await (adapter as TokenRevokeSupport).revokeOwnToken(
        account.userSecret,
        clientSecret: account.clientSecret,
      );
    } catch (e, st) {
      debugPrint('capsicum: logout: token revoke failed: ${e.runtimeType}');
      if (shouldReportRevokeFailure(adapter, e)) {
        reportOpFailure(
          tagKey: 'logout.op',
          operation: 'revoke',
          error: e,
          stackTrace: st,
          account: account,
        );
      }
    }
  }

  /// 取り消しの失敗を Sentry へ送るか (#1420)。
  ///
  /// debugPrint だけでは、Mastodon の `/oauth/revoke` が仕組みとして通っているかを
  /// 現場で確かめられない（v2.14 のリリース前レビュー）。送るのは **Mastodon 系の、
  /// サーバーが応答した失敗**だけ。
  ///
  /// - 401 は送らない（もう失効している＝取り消したかった状態になっている）
  /// - 回線の失敗（[isConnectionLevelFailure]）は送らない（端末側の事象・#1246）
  /// - ⚠ Misskey は今のまま送らない。取り消しの口が無い古い版のエラーは
  ///   想定どおりで、送ると版の差を数えるだけになる
  @visibleForTesting
  static bool shouldReportRevokeFailure(Object adapter, Object error) {
    if (adapter is! MastodonAdapter) return false;
    if (isConnectionLevelFailure(error)) return false;
    if (error is DioException && error.response?.statusCode == 401) {
      return false;
    }
    return true;
  }

  /// Re-detect mulukhiya on the current account's server and update state.
  Future<bool> redetectMulukhiya() async {
    final before = state.current;
    if (before == null) return false;

    final mulukhiya = await _detectMulukhiya(
      before.key.host,
      token: before.userSecret.accessToken,
    );
    if (mulukhiya == null) return false;

    // await 中にアカウント切替 / ログアウトが起きている可能性がある。自動再検出
    // (#775) はドロワー表示・フォアグラウンド復帰から発火し、ドロワーはアカウント
    // 切替 UI そのものなので、`/about` 往復中に current が変わりうる。対象アカウント
    // が今も存在する場合のみ反映する（[refreshCurrentServerVersion] と同じガード）。
    // これが無いと、切替後に current が旧アカウントへ巻き戻る／ログアウト済みの
    // アカウントを current が指すゾンビ状態になる。
    final idx = state.accounts.indexWhere((a) => a.key == before.key);
    if (idx < 0) return false;
    final target = state.accounts[idx];

    if (target.adapter is MastodonAdapter) {
      (target.adapter as MastodonAdapter).applyAdminRoleIds(
        mulukhiya.adminRoleIds,
      );
    } else if (target.adapter is MisskeyAdapter) {
      (target.adapter as MisskeyAdapter).applyAdminRoleIds(
        mulukhiya.adminRoleIds,
      );
    }
    final updated = target.copyWithMulukhiya(mulukhiya);
    final accounts = [...state.accounts];
    accounts[idx] = updated;
    state = state.copyWith(
      accounts: accounts,
      current: state.current?.key == updated.key ? updated : state.current,
    );
    // 手動再検出も自動再検出 (#775) の TTL を消費させ、直後のフォアグラウンド
    // 復帰で二重に `/about` を叩かないようにする。
    _mulukhiyaAutoRefreshedAt[before.key.host] = DateTime.now();
    await _persistNotificationLabels(updated);
    await _syncWindowsPushLabels();
    return true;
  }

  /// 現在アカウントのサーバーソフトウェアバージョンを [ServerMetadataCache]
  /// （TTL 付き）経由で取り直し、変化していれば state に反映する (#774)。
  /// `softwareVersion` はセッション復元時に NodeInfo を一度だけ probe して保持され、
  /// サーバーをアップデートしても再起動まで古いままだった。フォアグラウンド復帰
  /// （[_HomeScreenState]）とドロワー / サーバー情報画面表示のたびに呼ぶ。TTL 内なら
  /// キャッシュ即返しでネットワークは走らない。[force] で TTL を無視して再取得する
  /// （サーバー情報画面を開いた直後の確実な最新化）。
  ///
  /// version が取得できなかった（null）ときは既存値を維持する。version は
  /// Collections のゲート (#810) にも使うため、一過性の取得失敗で good な値を
  /// null に落とさない。
  Future<void> refreshCurrentServerVersion({bool force = false}) async {
    final before = state.current;
    if (before == null) return;
    final host = before.key.host;
    // Misskey フォーク（Sharkey/Firefish 等）は /api/v2/instance に偽 Mastodon
    // 互換版を返すため、Misskey 系アダプタでは /api/meta を優先して真のフォーク版
    // を取り直す (#827)。これが無いと初回リフレッシュで表示版が 4.x に化ける。
    final metadata = await ServerMetadataCache.instance.fetch(
      host,
      forceRefresh: force,
      preferMisskey: before.adapter is MisskeyFamily,
    );
    final version = metadata?.softwareVersion;
    if (version == null) return;

    // await 中にアカウント切替 / ログアウトが起きている可能性があるため、対象
    // アカウントが今も存在し version が実際に変化した場合のみ反映する。
    final idx = state.accounts.indexWhere((a) => a.key == before.key);
    if (idx < 0) return;
    final target = state.accounts[idx];
    if (target.softwareVersion == version) return;

    final updated = target.copyWithSoftwareVersion(version);
    final accounts = [...state.accounts];
    accounts[idx] = updated;
    state = state.copyWith(
      accounts: accounts,
      current: state.current?.key == updated.key ? updated : state.current,
    );
  }

  /// 現在アカウントのモロヘイヤ機能フラグ（version / `config.features.*`）を TTL で
  /// 自動再検出する (#775)。#774 の softwareVersion と同じく起動時一度きり probe で、
  /// サーバー側でモロヘイヤをアップデート / 機能を有効化しても再起動または手動
  /// 「再検出」まで反映されず、「使えるはずの機能（メディアカタログ / 劇中ワード辞書 /
  /// nowplaying 等）が使えないまま」になっていた。[refreshCurrentServerVersion] と
  /// 同じトリガー（フォアグラウンド復帰・ドロワー表示）から呼ぶ。
  ///
  /// [redetectMulukhiya] は `/about` を叩き push ラベル永続化まで伴うため、host
  /// ごとの TTL で間引く。手動再検出ボタンは即時性が要るので TTL を経由しない。
  Future<void> refreshCurrentMulukhiya() async {
    final current = state.current;
    if (current == null) return;
    final host = current.key.host;
    final last = _mulukhiyaAutoRefreshedAt[host];
    if (last != null &&
        DateTime.now().difference(last) < _mulukhiyaAutoRefreshTtl) {
      return;
    }
    // 再入・多重呼び出しの抑止も兼ねて、実行前に時刻を記録する。TTL 内の失敗も
    // 次の TTL 満了まで待つ（非モロヘイヤ鯖で毎復帰ごとに /about を叩かない）。
    _mulukhiyaAutoRefreshedAt[host] = DateTime.now();
    await redetectMulukhiya();
  }

  /// フォアグラウンド復帰・ドロワー表示から呼ぶサーバーメタデータ鮮度更新の
  /// まとめ口 (#828)。バージョン表示 (#774) とモロヘイヤ機能フラグ (#775) は
  /// 常に対で取り直すため、呼び出し側の二重記述を避けてここに集約する。
  /// いずれも TTL 内は no-op。
  Future<void> refreshCurrentServerMetadata() async {
    await Future.wait([
      refreshCurrentServerVersion(),
      refreshCurrentMulukhiya(),
    ]);
  }

  /// 現在アカウントの [User] を取り直して state へ反映する (#1185)。
  ///
  /// `Account.user` を作るのは [restoreSessions] の `getMyself()` で、**起動時の
  /// 1 回だけ**。以後 `user` が差し替わるのは capsicum 内でプロフィールを編集した
  /// とき（`profile_edit_screen` → `updateCurrentUser`（#1361 で消した））に限られていた。
  ///
  /// ⚠⚠ **腐るのは Mastodon の `source.privacy`（既定の公開範囲）だけ。**
  /// capsicum はこれを `User.defaultScope` にして**投稿時に `visibility` を明示
  /// 送信する**ので、WebUI で変えても再起動するまで古い値で投稿フォームが開いた。
  /// `sensitive` / `language` / `quote_policy` は**読まない・送らない**（サーバー
  /// 既定に任せる）ので腐らない。正本は `docs/server-settings-gap-inventory.md`
  /// §5-2。
  ///
  /// ⚠ **契機がフォアグラウンド復帰なのは、実質デスクトップの問題だから。**
  /// モバイルは OS がアプリを落とすので再起動で自然に直るが、デスクトップは
  /// 常駐するので何日も古いままになりうる。
  ///
  /// TTL 内は no-op（[kUserProfileFreshnessTtl]）。[force] で TTL を無視する。
  ///
  /// ⚠ **取得に失敗したら既存値を維持する。**一過性の失敗で good な値を捨てない
  /// （[refreshCurrentServerVersion] と同じ方針）。
  Future<void> refreshCurrentUser({bool force = false}) async {
    final before = state.current;
    if (before == null) return;
    final key = before.key;
    final last = _currentUserRefreshedAt[key];
    if (!force &&
        last != null &&
        DateTime.now().difference(last) < kUserProfileFreshnessTtl) {
      return;
    }
    // 再入・多重呼び出しの抑止も兼ねて、実行前に時刻を記録する。TTL 内の失敗も
    // 次の満了まで待つ（到達不能なサーバーで復帰のたびに叩かない）。
    // [refreshCurrentMulukhiya] と同じ形。
    _currentUserRefreshedAt[key] = DateTime.now();

    final User user;
    try {
      user = await before.adapter.getMyself();
    } catch (e) {
      // ⚠ **storage key はログ呼び出しの外で作る。**`exception_scrub_guard_test`
      // の `.toStorageKey()` 判定はログの引数を文字列で見るので、
      // `sentrySafeAccountKey(key.toStorageKey())` と畳むと**安全な形でも落ちる**
      // （厳しい側に倒れているだけなので、ガードは触らない）。
      final storageKey = key.toStorageKey();
      debugLogException(
        'capsicum: refreshCurrentUser failed for '
        '${sentrySafeAccountKey(storageKey)}',
        e,
      );
      return;
    }

    // ⚠⚠ **await 中にアカウント切替 / ログアウトが起きうる。**`updateCurrentUser`（#1361 で消した）
    // は `state.current` をそのまま書き換えるので、ここから使うと**切替後の別
    // アカウントへ他人の user を書き込む**。必ず key で引き直す
    // （[refreshCurrentServerVersion] と同じ）。
    final idx = state.accounts.indexWhere((a) => a.key == key);
    if (idx < 0) return;
    final updated = state.accounts[idx].copyWithUser(user);
    final accounts = [...state.accounts];
    accounts[idx] = updated;
    state = state.copyWith(
      accounts: accounts,
      current: state.current?.key == updated.key ? updated : state.current,
    );
  }

  /// [AccountKey] を `username@host` 形式に直す。capsicum-relay が push payload
  /// に載せる `account` 文字列・[NotificationLabelCache] のキー・通知ルート
  /// 解決用と全経路で同一フォーマットを使う。
  ///
  /// ⚠ **[Account] ではなく [AccountKey] を受ける**（#1024）。掃除が要る経路の
  /// うち [removeOfflineAccount] は昇格できなかったアカウントを相手にするので
  /// [Account] を持っていない。[Account] 前提にしていたせいで、あちらだけ
  /// ラベルの掃除が漏れていた。
  static String _notificationLabelKey(AccountKey key) =>
      '${key.username}@${key.host}';

  /// [Account] から「ブースト/リノート/リキュア！」「投稿」ラベルを解決し、
  /// FCM バックグラウンド isolate / iOS NSE からも参照できるよう永続化する。
  /// 解決ロジックは [main._resolveReblogLabelForAccount] と揃っている必要が
  /// ある（Mastodon=ブースト、Misskey=リノート、mulukhiya があれば上書き）。
  ///
  /// 呼び出し元は push 登録前に await すること: 登録直後の最初のプッシュが
  /// ラベル未保存のまま既定値に化けるレースを避けるため。
  Future<void> _persistNotificationLabels(Account account) async {
    final labels = _resolveNotificationLabels(account);
    await NotificationLabelCache.save(
      _notificationLabelKey(account.key),
      reblogLabel: labels.reblog,
      postLabel: labels.post,
    );
  }

  /// [Account] から reblog（ブースト/リノート/リキュア！等）と post（投稿）の
  /// 表示ラベルを解決する。[main._resolveReblogLabelForAccount] / Windows native
  /// の既定（notification_type_label.cpp）と文言を揃えること。
  static ({String reblog, String post}) _resolveNotificationLabels(
    Account account,
  ) => (reblog: reblogLabelFor(account), post: postLabelFor(account));

  /// Windows: 完全終了中の bg task / 起動中の in-process 受信が読む
  /// push_labels.json を、現在ログイン中の全アカウントのラベルで更新する (#770)。
  /// native はプロセスを跨いで Dart の shared_preferences（[NotificationLabelCache]）
  /// を読めないため、push 鍵同期（[WnsService.syncPushKeys]）と同じ LocalState
  /// 契約でラベルを渡す。ラベル変更（ログイン / ログアウト / mulukhiya 再検出 /
  /// 復元）のたびに呼ぶ。Windows 以外は no-op。鍵と違い欠落しても native は既定
  /// ラベルにフォールバックするためベストエフォート。
  Future<void> _syncWindowsPushLabels() async {
    if (!Platform.isWindows) return;
    final map = <String, String>{};
    for (final account in state.accounts) {
      final labels = _resolveNotificationLabels(account);
      map[_notificationLabelKey(account.key)] = jsonEncode({
        'reblog': labels.reblog,
        'post': labels.post,
      });
    }
    // 複数アカウントなら、native が見出しに宛先を添えられるよう予約キーを
    // 載せる (#1412)。判定は [isMultiAccountForPush]（オフライン保持中も数える）。
    // false のときは載せない（キー不在＝添えない）。
    if (isMultiAccountForPush(state)) {
      map[_pushLabelsMultiAccountKey] = '1';
    }
    await WnsService.syncPushLabels(jsonEncode(map));
  }

  /// push_labels.json の予約キー (#1412)。アカウントのキーは `user@host` で
  /// `@` を含むのでぶつからない。
  /// ⚠ C++ の `kPushLabelsMultiAccountKey`（web_push_key_reader.h）と対。
  /// 片方だけ変えないこと。
  static const _pushLabelsMultiAccountKey = '_multi_account';

  /// Detect software version via NodeInfo on the given host.
  Future<String?> _detectSoftwareVersion(String host) async {
    try {
      final dio = Dio(BaseOptions(connectTimeout: kNetworkConnectTimeout));
      final probe = await probeInstance(dio, host);
      return probe?.softwareVersion;
    } catch (e) {
      debugLogException(
        'capsicum: software version detection error on $host',
        e,
      );
      return null;
    }
  }

  /// Detect mulukhiya on the given host.
  ///
  /// [token] を渡すと /about を bearer 認証付きで叩き、`annict_linked` 等の
  /// per-user フラグが当該アカウントで評価される (#611)。無認証だと
  /// サーバーの default_token 基準になり連携状態を誤判定する。
  Future<MulukhiyaService?> _detectMulukhiya(
    String host, {
    String? token,
  }) async {
    try {
      // ⚠ この Dio は detect 用の使い捨てではなく、**成功したら
      // MulukhiyaService がそのまま抱えて以降の全 API で使い続ける**。
      // #900 で既定タイムアウトを入れたのは Mastodon / Misskey の
      // アダプター用 Dio だけで、こちらは connectTimeout しか無く
      // receive / send が無制限のまま残っていた (#951)。
      //
      // 無制限だと、モロヘイヤ導入サーバーが TCP は受けるのに応答を返さない
      // 状態になったとき `subscribePushViaProxy` が永久に返らず、
      // `registerAllAccounts` の `Future.wait` ごと固まる。splash はその
      // await の直後で `startTokenRefreshListener` を張るので、**そのセッション
      // 中ずっと token rotation を拾えなくなる**。
      //
      // 値はアダプターと揃える。5 秒側（`kNetworkReceive*`）を当てないのは、
      // 番組表など重い API を正常系ごと切ってしまうため。receiveTimeout が
      // 「ヘッダー到達までの絶対上限」にも効く点は network_timeouts.dart の
      // doc が正本。detect() 自身は per-request Options で 5 秒を当てており、
      // per-request が BaseOptions を上書きするのでその見切りの速さは保たれる。
      final dio = Dio(
        BaseOptions(
          connectTimeout: kNetworkConnectTimeout,
          receiveTimeout: kAdapterReceiveTimeout,
          sendTimeout: kAdapterSendTimeout,
        ),
      );
      final mulukhiya = await MulukhiyaService.detect(dio, host, token: token);
      if (mulukhiya != null) {
        debugPrint(
          'capsicum: mulukhiya detected on $host '
          '(${mulukhiya.controllerType} v${mulukhiya.version})',
        );
      } else {
        debugPrint('capsicum: mulukhiya not found on $host');
      }
      return mulukhiya;
    } catch (e) {
      debugLogException('capsicum: mulukhiya detection error on $host', e);
      return null;
    }
  }

  /// Restore sessions from secure storage on app start.
  ///
  /// Returns the number of accounts that could not be restored due to
  /// decryption failure or other errors (e.g. encryption key regenerated
  /// after OS update / device reset).
  Future<int> restoreSessions() async {
    final storage = ref.read(accountStorageProvider);
    // ⚠ 起動時の復元も「1 周」(#1117-C)。ここを切らないと、前の周の失敗が残った
    // まま案内の上げ下げを判断することになる。
    SecureStorageHealth.beginSweep();
    final keys = await storage.getAccountKeys();
    var skippedCount = 0;
    // 一時的な到達不能で落ちたアカウント（secret は有効）。オフライン保持し
    // ながらバックグラウンドで再試行する (#730 / #792)。ネットワーク不通に
    // 加えサーバー 5xx（再構築中など）も含む。
    final retriableFailures =
        <({String keyStr, Map<String, String> secrets})>[];

    // secret が一過性で読めなかった（Keychain ロック等）アカウント (#959)。
    // 索引はあるので「N 件あるのに読めなかった」ことは分かる。ログアウト扱い
    // （skip）にすると #917 で直したのと同じ「ログアウトされた」画面（/server へ
    // 引き戻し）になるため、オフライン保持して hasSession を保つ。
    final transientOffline = <AccountKey>[];

    // secret が消えたアカウント (#967)。従来は skip して一覧から丸ごと消して
    // いたが、ホスト名とユーザー名は索引に残っているので「未接続」として並べ、
    // ログインし直せば戻せる形にする。設定のインポート (#857) がトークンを
    // 持ち込まない設計なので、インポート直後は必ずこの状態になる。
    final secretMissing = <AccountKey>[];

    // secret を読み出せたアカウントだけを probe 対象に集める。順序は
    // getAccountKeys（＝MRU）を保持し、後段の一括反映でこの並びを使う。
    final entries = <({String keyStr, Map<String, String> secrets})>[];
    for (final keyStr in keys) {
      Map<String, String>? secrets;
      try {
        secrets = await storage.getSecrets(keyStr);
      } on TransientSecretUnavailableException {
        // secret は無傷だが今は読めない (#959)。secret 未取得なので background
        // ループ（cached secret 前提）には載せられない。オフライン保持だけして、
        // resume / 手動再試行 (_retryOfflineRestoresNow) が getSecrets を読み直して
        // 復帰させる。AccountKey が parse できない破損 key は表現を作れず skip。
        final key = _tryParseStorageKey(keyStr);
        if (key != null) {
          transientOffline.add(key);
        } else {
          skippedCount++;
        }
        continue;
      }
      if (secrets == null) {
        // secret が例外なく単に存在しない (`getSecrets` の raw==null) 経路。
        // インデックス (#337 で分離) は生存しているのに secure storage 側の
        // secret だけが消えた典型シグナル (再インストール / データ削除 / 端末
        // 復元・機種変 / OS 由来の Keystore リセット)。挙動自体は #277 / #337 の
        // 設計通り (再ログインを促す) だが、例外を投げないため従来は Sentry に
        // 一切出ず、規模・頻度・プラットフォーム傾向が観測できなかった (#704)。
        // 例外経路 (`_reportRestoreOnce`) と区別できる軽量メッセージを 1 度だけ送る。
        //
        // ⚠ **一覧からは消さない** (#967)。索引に host/username は残っているので
        // 「未接続」として並べ、タップでログインへ送る。AccountKey が parse
        // できない破損 key だけは表現を作れないので従来どおり skip。
        _reportNullSecretSkipOnce(keyStr);
        final key = _tryParseStorageKey(keyStr);
        if (key != null) {
          secretMissing.add(key);
        } else {
          skippedCount++;
        }
        continue;
      }
      entries.add((keyStr: keyStr, secrets: secrets));
    }

    // 全アカウントを同時に probe する (#716 段階2)。直列だと N アカウントで
    // probe 時間が累積していたのを、最長 1 アカウントぶんへ畳む。各 probe は
    // 例外を内部で分類して結果レコードに畳むため Future.wait は throw しない。
    //
    // ⚠⚠ **1 本ずつに締切を付ける** (#1294・[kRestoreStartupDeadline])。付けない
    // と、応答しないサーバーが 1 台あるだけで全体が受信タイムアウトまで待つ。
    // 締切を過ぎた probe は捨てる（走り続けるが結果は使わない）。拾い直すのは
    // 背景リトライで、storage から secret を読み直して probe し直す。
    final results = await Future.wait(
      entries.map(
        (e) => _probeForRestore(e.keyStr, e.secrets).timeout(
          kRestoreStartupDeadline,
          onTimeout: () {
            debugPrint(
              'capsicum: restoreSessions: ${sentrySafeAccountKey(e.keyStr)} '
              'did not answer within ${kRestoreStartupDeadline.inSeconds}s; '
              'kept offline and will retry in background',
            );
            _reportRestoreDeadlineOnce(e.keyStr);
            return (account: null, outcome: RestoreOutcome.retriable);
          },
        ),
      ),
    );

    // 完了順ではなく entries（＝MRU 順）の並びで結果を確定し、並び・current の
    // ブレを防ぐ。
    final restored = <Account>[];
    final offline = <OfflineAccount>[];
    for (var i = 0; i < entries.length; i++) {
      final r = results[i];
      if (r.account != null) {
        restored.add(r.account!);
      } else if (r.outcome == RestoreOutcome.retriable) {
        // 一時的な到達不能。消さずオフライン保持し、背景リトライへ回す (#792)。
        // AccountKey が parse できない破損 key はオフライン表現を作れないので
        // 従来どおり skip する。
        final key = _tryParseStorageKey(entries[i].keyStr);
        if (key != null) {
          offline.add(OfflineAccount(key: key));
          retriableFailures.add(entries[i]);
        } else {
          skippedCount++;
        }
      } else {
        // authRevoked（再ログイン）/ giveUp（secret 系・4xx・不明）は従来どおり
        // skip して観測する。
        skippedCount++;
      }
    }

    // secret が一過性で読めなかったアカウントもオフライン保持へ加える (#959)。
    // これで hasSession が true になり /server へ引き戻されなくなる。
    offline.addAll(
      transientOffline.map(
        (key) => OfflineAccount(
          key: key,
          reason: OfflineAccountReason.secretUnreadable,
        ),
      ),
    );

    // secret が消えたアカウントは「未接続」として並べる (#967)。⚠ **これは
    // 背景リトライの対象にしない**。トークンが無いので probe を組み立てられず、
    // 回しても永久に失敗し続ける。復帰はログインし直すユーザー操作だけ。
    offline.addAll(
      secretMissing.map((key) => OfflineAccount.secretMissing(key: key)),
    );

    if (restored.isNotEmpty || offline.isNotEmpty) {
      // MRU 順を保ったまま一括反映する。current は先頭（＝MRU 先頭）。splash 中は
      // 通常 state は空だが、万一別経路が先に追加したアカウントがあれば温存する。
      final existing = state.accounts
          .where((a) => restored.every((r) => r.key != a.key))
          .toList();
      final onlineAccounts = [...restored, ...existing];
      state = state.copyWith(
        accounts: onlineAccounts,
        current:
            state.current ??
            (onlineAccounts.isNotEmpty ? onlineAccounts.first : null),
        offlineAccounts: offline,
      );

      // 反映後の後処理: 通知ラベル永続化（並列）とバッジ用メタのプリフェッチ。
      await Future.wait(restored.map(_persistNotificationLabels));
      await _syncWindowsPushLabels();
      for (final account in restored) {
        ServerMetadataCache.instance.fetch(
          account.key.host,
          preferMisskey: account.adapter is MisskeyFamily,
        );
      }
    }
    // 複数アカウントかどうかの写しを、復元の結果で書き直す (#1420)。
    // ⚠ 一覧の変化を待つ listenSelf は初回を書かないので、**値が変わらない
    // 起動（復元しても単数のまま）では誰も書かない**。前の起動から残った写しを
    // ここで必ず正す。
    _saveMultiAccountFlag(isMultiAccountForPush(state));

    // ⚠ **起動条件は `offline` 全体**であって `retriableFailures` ではない
    // (#974)。probe に失敗した分（secret は読めた）と、secret 自体が一過性で
    // 読めなかった分（#959 の transientOffline）は、どちらも「自動で再試行を
    // 続ける」と画面に出る。前者だけでループを起こしていたため、**全アカウントが
    // Keychain ロックで落ちた起動では定期ループが 1 本も回らず**、画面の文言と
    // 実際の挙動が食い違っていた。
    // ⚠ **`recoverableByRetry` で絞る** (#967)。secret 消失分は待っても戻らない
    // ので、それしか無い起動でループを起こすと永久に空回りする。
    if (offline.any((o) => o.recoverableByRetry)) {
      // 起動を待たせないよう、再試行はバックグラウンドへ逃がす（splash は
      // restoreSessions 完走として先へ進み、復帰したアカウントは後から現れる）。
      unawaited(_runOfflineRetryLoop());
    }
    return skippedCount;
  }

  /// 1 アカウントを probe し、結果を例外なしのレコードへ畳む。初回の一括復元
  /// （[restoreSessions]）から使う。state は変更しない（反映は呼び出し側で一括）。
  ///
  /// - `account != null` … 復元成功
  /// - `outcome == retriable` … 一時的な到達不能（ネットワーク不通 / サーバー
  ///   5xx）。secret は有効なのでオフライン保持しバックグラウンド再試行へ回す
  ///   (#730 / #792)。
  /// - `outcome == authRevoked` / `giveUp` … auth 失効 / secret 系 / 不明。
  ///   skip して観測する。
  Future<({Account? account, RestoreOutcome? outcome})> _probeForRestore(
    String keyStr,
    Map<String, String> secrets,
  ) async {
    try {
      final account = await _probeAccount(keyStr, secrets);
      return (account: account, outcome: null);
    } catch (e, st) {
      // 「接続を即断られた」だけなら、offline へ落とす前にもう一度だけ試す
      // (#989)。起動直後はネットワークスタックが立ち上がりきっておらず、
      // connect(2) がタイムアウトを待たずに失敗する窓がある。ここで拾えないと、
      // 1 秒未満のグリッチが最短でも 2 秒（[kOfflineRetryRampUp] の初回）の
      // オフラインへ増幅される。時間を使っていない失敗に限る判定は
      // [isImmediateConnectFailure] を参照。
      if (isImmediateConnectFailure(e)) {
        await Future<void>.delayed(kInitialProbeRetryDelay);
        try {
          final account = await _probeAccount(keyStr, secrets);
          debugPrint(
            'capsicum: restoreSessions: ${sentrySafeAccountKey(keyStr)} '
            'recovered on immediate retry '
            '(${kInitialProbeRetryDelay.inMilliseconds}ms)',
          );
          return (account: account, outcome: null);
        } catch (_) {
          // 2 度目も落ちたら本物の不通として扱う。分類・観測は下の従来経路が
          // **初回の例外** `e` に対して行う（2 度目の例外に差し替えると、
          // 「なぜ offline になったか」が 300ms 後の別の姿にすり替わる）。
        }
      }
      // 一時的な到達不能（host lookup / connection / timeout / サーバー 5xx）の
      // 失敗は、secret は有効なのに probe（getMyself 等）が落ちただけ。これを
      // 「復元不能＝ログアウト」へ降格させない (#730 / #792)。回線ブリップや
      // サーバー再構築時に複数アカウントの getMyself() が同時に失敗→全 skip→
      // 「一斉ログアウト／サーバーごと消えた」に見える事象の根治。secret は
      // 無傷なのでオフライン保持＋背景再試行し、ユーザー操作なしで自動回復
      // させる。auth 失効（401/403）や secret 系・不明は従来通り skip + 観測。
      final outcome = classifyRestoreFailure(e);
      if (outcome == RestoreOutcome.retriable) {
        debugLogException(
          'capsicum: restoreSessions: transient failure for '
          '${sentrySafeAccountKey(keyStr)}, '
          'kept offline and will retry in background',
          e,
        );
        return (account: null, outcome: RestoreOutcome.retriable);
      }
      // 復元中の例外を以前は完全に握りつぶしていたが、Linux で Misskey
      // アカウントだけ silently に消える挙動の追跡が不可能になっていた
      // (#496)。debugPrint で起動ログに出し、Sentry にも accountKey 単位で
      // 1 度だけ送る (Keystore 破壊で全アカウント同時失敗するケースで Sentry を
      // 埋めないように)。
      debugLogException(
        'capsicum: account_restore: failed for ${sentrySafeAccountKey(keyStr)}',
        e,
        st,
      );
      _reportRestoreOnce(keyStr, e, st);
      return (account: null, outcome: outcome);
    }
  }

  /// secret から 1 アカウントを probe して [Account] を組み立てる（state は
  /// 変更しない）。初回の一括復元（[_probeForRestore] 経由）とリトライ
  /// （[_restoreOne] 経由）の両方から使う。例外は呼び出し側で分類する
  /// （ネットワーク一過性なら再試行、それ以外は skip）。
  Future<Account> _probeAccount(
    String keyStr,
    Map<String, String> secrets,
  ) async {
    final override = debugProbeAccountOverride;
    if (override != null) return override(keyStr, secrets);
    final accountKey = AccountKey.fromStorageKey(keyStr);
    final adapter = await accountKey.type.createAdapter(accountKey.host);

    final userSecret = UserSecret(
      accessToken: secrets['access_token']!,
      refreshToken: secrets['refresh_token'],
    );
    final clientSecret = secrets.containsKey('client_id')
        ? ClientSecretData(
            clientId: secrets['client_id']!,
            clientSecret: secrets['client_secret']!,
          )
        : null;

    await adapter.applySecrets(clientSecret, userSecret);

    // 復元プローブをアカウント単位で並列化する (#716)。getMyself /
    // detectTimelineAvailability / mulukhiya 検出 / ソフトウェアバージョン検出は
    // 互いの結果に依存しないため、直列 await の累積（2〜4 本）を最長 1 本ぶんへ
    // 畳む。getMyself 以外はいずれも内部で例外を握る（mulukhiya / version は
    // null 返し、timeline は下の catchError）ので、getMyself が落ちて早期 throw
    // しても未処理例外にはならない。getMyself の例外だけは従来どおり呼び出し側へ
    // 伝播し、ネットワーク一過性 / auth 失効の分類 (#730) に乗せる。
    final userFuture = adapter.getMyself();
    final timelineFuture = adapter is MastodonAdapter
        ? adapter.detectTimelineAvailability().catchError((Object e) {
            debugLogException(
              'capsicum: restoreSessions: detectTimelineAvailability '
              'failed for ${sentrySafeAccountKey(keyStr)}',
              e,
            );
          })
        : Future<void>.value();
    final mulukhiyaFuture = _detectMulukhiya(
      accountKey.host,
      token: userSecret.accessToken,
    );
    final softwareVersionFuture = _detectSoftwareVersion(accountKey.host);

    final user = await userFuture;
    await timelineFuture;
    final mulukhiya = await mulukhiyaFuture;
    if (mulukhiya != null) {
      if (adapter is MastodonAdapter) {
        adapter.applyAdminRoleIds(mulukhiya.adminRoleIds);
      } else if (adapter is MisskeyAdapter) {
        adapter.applyAdminRoleIds(mulukhiya.adminRoleIds);
      }
    }
    final softwareVersion = await softwareVersionFuture;
    // ⚠⚠ Akkoma のフィルターは、判別が済んでから読む（v2.17 のリリース前レビュー
    // 🔴）。上の getMyself は probe と並列なので、中の読み込みはたいてい Akkoma と
    // 分からずに抜けている。⚠ タイムラインより先（アカウントを state に入れる前）。
    if (adapter is MastodonAdapter) {
      await adapter.ensureClientFilters();
      reportAkkomaFilterErrors(
        adapter,
        'restoreSessions ${sentrySafeAccountKey(keyStr)}',
      );
    }

    final account = Account(
      key: accountKey,
      adapter: adapter,
      user: user,
      userSecret: userSecret,
      clientSecret: clientSecret,
      mulukhiya: mulukhiya,
      softwareVersion: softwareVersion,
    );
    // 起動したときに、外れていたお知らせボットのフォローを戻す (#1402)。
    // ⚠ 待たない（復元を遅らせない・失敗しても復元は続ける）。
    unawaited(InfoBotFollowKeeper.ensureFor(account));
    return account;
  }

  /// 1 アカウントを probe して、成功したら state へ追加する。
  /// バックグラウンド再試行 [_retryOfflineRestores] から使う（初回の一括復元は
  /// [restoreSessions] が [_probeForRestore] で並列化し、まとめて反映する）。
  /// 例外は呼び出し側で分類する（一時的な到達不能なら再試行、それ以外は skip）。
  Future<void> _restoreOne(String keyStr, Map<String, String> secrets) async {
    final account = await _probeAccount(keyStr, secrets);

    // append 直前の最終重複ガード。probe は複数 await をまたぐため、その間に
    // 別経路（手動ログイン / 初回復元）で同一 key が復元されると二重 append に
    // なりうる。ここで再確認する (#730 リトライ経路の防御)。
    if (state.accounts.any((a) => a.key == account.key)) {
      // 既にオンラインなら、オフライン保持が残っていても落としておく。
      _removeOffline(account.key);
      return;
    }

    // 復元成功＝オフライン保持からオンラインへ昇格。offline entry を除去する
    // (#792)。
    state = state.copyWith(
      accounts: [...state.accounts, account],
      current: state.current ?? account,
      offlineAccounts: state.offlineAccounts
          .where((o) => o.key != account.key)
          .toList(),
    );

    await _persistNotificationLabels(account);
    await _syncWindowsPushLabels();

    // ⚠⚠ **後から戻ったアカウントも、プッシュに登録し直す**（v2.4 リリース前
    // レビュー）。起動時の登録（splash の `registerAllAccounts`）は、その時点で
    // 戻っていたアカウントしか見ない。#1294 の締切で「遅いだけ」のサーバーも
    // ここへ回るようになったので、デバイストークンが変わった起動と重なると、
    // そのアカウントの通知がこのセッションの間ずっと止まる。⚠ 起動時の登録と
    // 重なっても、`registerAccount` は進行中のものを重ねない（済んだ後なら
    // 起動 1 回分の登録し直しと同じ）。⚠ プリセットの判定は届かないアカウントも
    // 数える（[hasPresetAccountProvider]）。
    unawaited(
      PushRegistrationService.registerAccounts([
        account,
      ], eligible: ref.read(hasPresetAccountProvider)),
    );

    // Prefetch server metadata for badge display (non-blocking). Misskey
    // フォークの偽 Mastodon 互換版で name/icon が化けないよう型ヒントを渡す (#827)。
    ServerMetadataCache.instance.fetch(
      account.key.host,
      preferMisskey: account.adapter is MisskeyFamily,
    );
  }

  /// [key] のオフライン保持を除去する (#792)。昇格・drop・手動削除で使う。
  void _removeOffline(AccountKey key) {
    if (!state.offlineAccounts.any((o) => o.key == key)) return;
    state = state.copyWith(
      offlineAccounts: state.offlineAccounts
          .where((o) => o.key != key)
          .toList(),
    );
  }

  /// [key] のオフライン保持の [OfflineAccount.retrying] フラグを更新する。
  ///
  /// ⚠ **意味が #938 で変わった。** #792 では「背景 backoff がまだ残っている」で、
  /// 使い切ると恒久的に false になる＝「もう自動では戻らない」の印だった。
  /// 背景再試行が打ち切りを持たなくなったので、いまは **「この瞬間 probe が
  /// 走っている」** を表す（周回の合間は false）。UI の「再試行中…」/「接続を
  /// 待っています」はこの粒度で出し分ける。
  void _markOfflineRetrying(
    AccountKey key,
    bool retrying, {
    OfflineAccountReason? reason,
  }) {
    final idx = state.offlineAccounts.indexWhere((o) => o.key == key);
    if (idx < 0) return;
    final updated = [...state.offlineAccounts];
    updated[idx] = updated[idx].copyWith(retrying: retrying, reason: reason);
    state = state.copyWith(offlineAccounts: updated);
  }

  /// 設定バックアップの取り込みで索引へ足したアカウントを、**再起動を待たずに**
  /// 「未接続」として一覧へ出す (#1001)。
  ///
  /// ⚠ **これが無いと「n 件のアカウントを追加しました」が嘘になる。**索引
  /// （`capsicum_account_keys_v2`）は [restoreSessions] が起動時に 1 度だけ
  /// 読むので、実行中に足しても次の起動まで画面に出ない。
  ///
  /// ⚠ **[restoreSessions] を呼び直さない。**あちらは全アカウントを probe し直す
  /// 起動経路で、取り込みのたびに走らせるには重い。足したぶんだけを
  /// `OfflineAccount.secretMissing` として積む（トークンが無いので probe は
  /// そもそも組み立てられない）。
  ///
  /// 既にオンライン / オフラインで居るアカウントは触らない（取り込みは
  /// **マージ**であって置き換えではない）。
  void addDisconnectedAccounts(Iterable<AccountKey> keys) {
    final known = {
      ...state.accounts.map((a) => a.key),
      ...state.offlineAccounts.map((o) => o.key),
    };
    final added = keys
        .where(known.add)
        .map((key) => OfflineAccount.secretMissing(key: key))
        .toList();
    if (added.isEmpty) return;

    state = state.copyWith(
      offlineAccounts: [...state.offlineAccounts, ...added],
    );
  }

  /// オフライン保持中のアカウントを「未接続」へ落とす (#967)。到達不能を待って
  /// いる間に secret が消えた場合に使う。⚠ **一覧からは消さない**——消すと
  /// #792 で直した「サーバーごと存在しないように見える」に戻る。
  void _markOfflineSecretMissing(AccountKey key) {
    final idx = state.offlineAccounts.indexWhere((o) => o.key == key);
    if (idx < 0) return;
    final updated = [...state.offlineAccounts];
    updated[idx] = OfflineAccount.secretMissing(key: key);
    state = state.copyWith(offlineAccounts: updated);
  }

  /// オフライン保持したアカウントを、回線 / サーバー / Keychain の復帰を待って
  /// バックグラウンドで再試行し続ける (#730 / #792 / #938 / #974)。
  ///
  /// 成功すればオンラインへ昇格してユーザー操作なしで自動回復する（offline entry は
  /// [_restoreOne] が除去）。手動ログイン等で既に復元済みのものはスキップ。
  /// auth 失効（401/403）等へ転じたら再ログイン扱いで offline から drop + 観測。
  /// これらの 1 周ぶんの実処理は [_retryOfflineRestoresNow] が持ち、ここは
  /// **間隔と継続条件だけ**を持つ。
  ///
  /// ⚠ **このループは打ち切らない (#938)。** オフラインのアカウントが残っている
  /// 限り [kOfflineRetrySteadyInterval] で回り続ける。理由はそちらの doc。
  ///
  /// ## なぜ secret を抱えずに毎周 storage から読み直すか (#974)
  ///
  /// #792 のこのループは probe 失敗ぶんの secret を引数で抱えて回していた。
  /// storage を読み直さない分は軽いが、**secret 自体が読めなかったアカウント
  /// （#959 の transient）を構造上載せられない**。そちらは resume と手動ボタン
  /// でしか復帰できず、常駐で前面に来ないまま解錠された場合は無期限にオフライン
  /// 画面のままになりうる——画面には「自動で再試行を続ける」と出ているのに。
  ///
  /// 2 本のループを並べると probe が 2 倍になる（`_offlineRetryLoopRunning` が
  /// 在るのがまさにその理由）ので、**storage から読み直す側 1 本に寄せた**。
  /// Keychain の再読み込みは解錠を検知する手段そのものなので、transient を
  /// 面倒見るなら毎周読むのが避けられない。probe の回数は変わらない。
  Future<void> _runOfflineRetryLoop() async {
    if (_offlineRetryLoopRunning) {
      // 既に回っているループへ任せる。二重に走らせると probe が恒久的に
      // 2 倍になる（打ち切りが無いため自然には収束しない）。
      return;
    }
    _offlineRetryLoopRunning = true;
    try {
      var attempt = 0;
      // ⚠ **`_disposed` を先に見る** (#982)。`state` は dispose 済みの Notifier で
      // 読むと StateError を投げるので、評価順が逆だと打ち切りの周回で落ちる。
      // prod では provider がアプリ寿命なので実害は薄いが、テストと将来の
      // autoDispose 化で効く。
      // ⚠ **継続条件も `recoverableByRetry` で絞る (#1011)。**起動判定 (#967) と
      // probe 対象だけを絞っていたため、到達不能分が復帰 / 降格して**未接続だけ
      // が残る**と、probe 0 件のループがプロセスの終わりまで空回りしていた
      // （起動判定のコメントが警告している状態に、別経路で到達できていた）。
      while (!_disposed &&
          state.offlineAccounts.any((o) => o.recoverableByRetry)) {
        final delay = offlineRetryDelay(attempt);
        await Future<void>.delayed(delay);
        if (_disposed) return;

        // 手動再試行（ボタン / resume）が走っている最中は no-op で返る。同じ
        // 仕事なので取りこぼしにはならず、次の周回で拾う。
        //
        // ⚠ **その周回では `attempt` を進めない** (#982)。進めてしまうと、
        // 「1 度も probe していない周回」だけで ramp-up を消費でき、下の marker が
        // **52 秒待たずに**上がる（resume を連打した直後が実際にその形になる）。
        // marker は「ramp-up を使い切っても戻らなかった」ことの記録なので、
        // 実際に試した回数で数える。
        final probed = await retryOfflineRestores();
        if (!probed) continue;
        attempt++;
        // await をまたいだので改めて見る。
        if (_disposed) return;

        // ramp-up を使い切った時点＝**52 秒以内には戻らなかった**という観測
        // 上の節目。#792 はここで打ち切っていたが、#938 で継続へ変えたので
        // 「打ち切り」ではなく marker として 1 度だけ記録する。per-process
        // dedup があるので、以降の周回では二重に上がらない。
        // ⚠ **marker の母数も同じ絞り (#1011)。**未接続は「待っても戻らない」
        // ので、「ramp-up を使い切っても到達不能」の観測に混ぜると #792 / #938
        // の指標が汚れる。
        final remaining = state.offlineAccounts
            .where((o) => o.recoverableByRetry)
            .toList(growable: false);
        if (attempt == kOfflineRetryRampUp.length && remaining.isNotEmpty) {
          debugPrint(
            'capsicum: restoreSessions: ${remaining.length} account(s) still '
            'unreachable after ramp-up; keeping retry loop running '
            '(${kOfflineRetrySteadyInterval.inSeconds}s interval)',
          );
          for (final offline in remaining) {
            _reportRestoreExhaustedOnce(offline.key.toStorageKey());
          }
        }
      }
    } finally {
      _offlineRetryLoopRunning = false;
    }
  }

  /// フォアグラウンド復帰を契機に、オフライン保持中のアカウントを即座に
  /// 再試行する (#938)。
  ///
  /// 定常間隔は 60 秒あり、またモバイルでは背面にいる間タイマーが進まない。
  /// オフライン中はアプリを閉じていることも多いので、この契機がいちばん効く。
  /// 復元済み / オフライン無しなら何もしない。
  void refreshOfflineRestoresOnResume() {
    // 未接続しか無ければ probe する相手が居ない (#1011)。
    if (!state.offlineAccounts.any((o) => o.recoverableByRetry)) return;
    unawaited(retryOfflineRestores());
  }

  /// storage key を [AccountKey] に parse する。scheme 不正な legacy / 破損 key は
  /// null（呼び出し側は skip する）。
  AccountKey? _tryParseStorageKey(String keyStr) {
    try {
      return AccountKey.fromStorageKey(keyStr);
    } catch (_) {
      return null;
    }
  }

  /// keyStr（storage key）から offline entry を除去する。破損 key は無視。
  void _dropOfflineByKeyStr(String keyStr) {
    try {
      _removeOffline(AccountKey.fromStorageKey(keyStr));
    } catch (_) {
      // parse 不能 key は offline 表現を持たないので何もしない。
    }
  }

  /// オフライン保持中のアカウントを即時に再試行する (#792)。
  /// オフラインプレースホルダ / 切替 UI の「再試行」ボタンと、フォアグラウンド
  /// 復帰 ([refreshOfflineRestoresOnResume]) から呼ぶ。secret は state に持たず
  /// storage から読み直す。成功すればオンラインへ昇格する。
  ///
  /// 進行中の呼び出しがあれば no-op。#938 でユーザー操作以外（復帰）からも
  /// 叩くようになったので、連続した resume やボタン連打で同じ probe が
  /// 積み上がらないようにする。
  ///
  /// **実際に再試行を走らせたら true**、進行中の呼び出しがあって no-op で
  /// 返したら false。⚠ 背景ループ ([_runOfflineRetryLoop]) が ramp-up の
  /// 消費をこの戻り値で判断するので、意味を変えない (#982)。
  ///
  /// [userInitiated] は**利用者が押した再試行**（「今すぐ再試行」・ドロワーの
  /// 再試行）のとき true。⚠⚠ **自動の経路（背景ループ・前面への復帰）は
  /// false のまま呼ぶ** (#1386)。自動の経路はキーリングがロックされていたら
  /// 読まない —— 読むと OS の解除の画面が出て、Cancel しても約 60 秒ごとに
  /// 出続けていた。利用者が押したときは今どおり読み、解除の画面を出す
  /// （自分で解除できる唯一の入口なので）。
  Future<bool> retryOfflineRestores({bool userInitiated = false}) async {
    if (_manualRetryRunning) return false;
    _manualRetryRunning = true;
    try {
      await _retryOfflineRestoresNow(userInitiated: userInitiated);
      return true;
    } finally {
      _manualRetryRunning = false;
    }
  }

  bool _manualRetryRunning = false;

  Future<void> _retryOfflineRestoresNow({required bool userInitiated}) async {
    final storage = ref.read(accountStorageProvider);
    // 反復中に state.offlineAccounts が変化するのでスナップショットを取る。
    // ⚠ **secret 消失分は対象外** (#967)。トークンが無いので probe を組み立て
    // られず、回しても必ず失敗する。ここで弾かないと「再試行中…」の表示が
    // 永久に点滅し、復帰しないのに待たせることになる。
    final targets = [
      ...state.offlineAccounts.where((o) => o.recoverableByRetry),
    ];
    // ⚠⚠ **Secret Service の「応答しない」をここで捨てる (#1085)。**捨てない
    // と、キーリングが戻っても下の getSecrets が覚えた false で即座に諦め、
    // **「今すぐ再試行」を押しても何も起こらない**（報告者の 181 の検証で
    // 判明）。背景ループも同じ理由で再起動まで復帰しなかった。
    // ⚠ **1 周で 1 回。**アカウントごとに捨てると、応答しない環境でアカウントの
    // 数だけ Ping の上限を払う。
    if (targets.isNotEmpty) {
      SecretServiceProbe.forgetUnresponsive();
      // ⚠ **1 周の定義を 2 つ持たない (#1117-C)。**案内を下ろしてよいかは
      // 「この 1 周で 1 件も落ちていないか」で決めるので、同じ場所で頭を切る。
      SecureStorageHealth.beginSweep();
      // ⚠⚠ **自動の経路は、ロックされたキーリングを読まない (#1386)。**
      // 読むと libsecret が OS の解除の画面を出し、60 秒ごとの再試行のたびに
      // 画面全体を覆っていた（Cancel しても止まらない）。ロックの確認は解除の
      // 画面を出さない（[SecretServiceProbe.isLocked]）。
      // ⚠ **アカウントごとではなく 1 周で 1 回。**キーリングは全アカウントで
      // 共通なので、1 件でも読めばそこで画面が出る。
      // ⚠ 利用者が押したときは確かめずに読む（解除の画面を出す）。
      if (!userInitiated) {
        final locked = await SecretServiceProbe.isLocked();
        SecureStorageHealth.markLocked(locked);
        if (locked) {
          // ⚠ **「再試行中」の印を外してから返す。**オフラインのアカウントは
          // 作られた時点で印が付いており（[OfflineAccount.retrying] の既定）、
          // ふだんは下のループの失敗で外れる。読まずに返すと外れず、
          // 「再試行中…」「接続中…」が出たままになる（inori の実機で実測）。
          for (final offline in targets) {
            _markOfflineRetrying(offline.key, false);
          }
          return;
        }
      }
    }
    for (final offline in targets) {
      final keyStr = offline.key.toStorageKey();
      if (state.accounts.any((a) => a.key == offline.key)) {
        _removeOffline(offline.key);
        continue;
      }
      _markOfflineRetrying(offline.key, true);
      Map<String, String>? secrets;
      try {
        secrets = await storage.getSecrets(keyStr);
      } on TransientSecretUnavailableException {
        // まだ読めない（ロック継続中）。drop せず offline のまま次の契機
        // （resume / 再試行ボタン）を待つ (#959)。null（secret 消失）とは違い、
        // 諦めない。
        _markOfflineRetrying(
          offline.key,
          false,
          reason: OfflineAccountReason.secretUnreadable,
        );
        continue;
      }
      if (secrets == null) {
        // 待っている間に secret が消えた。⚠ **drop せず「未接続」へ落とす**
        // (#967)。一覧から消すと「サーバーごと存在しないように」見えるのは
        // #792 で直したのと同じ問題で、原因が到達不能から secret 消失へ
        // 変わっただけ。背景リトライの対象からは外れる。
        _markOfflineSecretMissing(offline.key);
        _reportNullSecretSkipOnce(keyStr);
        continue;
      }
      try {
        await _restoreOne(keyStr, secrets);
      } catch (e, st) {
        if (classifyRestoreFailure(e) == RestoreOutcome.retriable) {
          _markOfflineRetrying(
            offline.key,
            false,
            reason: OfflineAccountReason.unreachable,
          );
        } else {
          _dropOfflineByKeyStr(keyStr);
          _reportRestoreOnce(keyStr, e, st);
        }
      }
    }
  }

  /// オフライン保持中のアカウントをユーザー操作で一覧から削除する (#792)。
  /// secret も storage から消す（＝明示ログアウト相当）。
  ///
  /// ⚠ **[logout] と同じ後始末を漏らさないこと** (#1014)。この経路は
  /// 「到達不能になったアカウント」と「#967 で未接続として並ぶ取り込み
  /// アカウント」にとっての logout そのもので、ユーザーから見た意味は
  /// 完全に同じ。片方にだけ掃除を足すと、**削除したはずのアカウントの
  /// 痕跡が残る**。
  Future<void> removeOfflineAccount(AccountKey key) async {
    // 端末に残る push の痕跡を消す (#1024)。⚠ **上流の購読解除は行えない** —
    // 未接続アカウントは adapter もアクセストークンも持たないので、SNS 側へ
    // unsubscribe を投げようがない。[logout] との差はここだけで、端末側の
    // 掃除は同じものを共有している。
    //
    // ⚠⚠ **待たない (#1035-A4)。**`forgetAccountLocally` は中で
    // `AnnouncementSubscriptionService.disable` が **relay へ DELETE を投げる**
    // （connect / receive 各 10 秒）。`confirmRemoveOfflineAccount` は spinner も
    // busy フラグも持たないので、**圏外だと最大 10 秒以上ボタンが効いていない
    // ように見える**。
    //
    // ⚠ **待ち方が [logout] と非対称だった。**あちらは
    // `PushRegistrationService.unregisterAccount(account);` を投げっぱなしに
    // している。#1024 は掃除の**対称性**だけを機械化したので、**待ち方の差は
    // 残っていた**。
    //
    // ⚠⚠ **順序の問題でもあった。**`await` していたせいで、中の
    // `SharedPreferences.getInstance()` 等が投げると **下の
    // `storage.removeAccount` に到達せず、アカウントが消えないまま無言で終わる**。
    // 投げっぱなしにすることで、掃除の失敗が削除そのものを巻き込まなくなる。
    // ⚠⚠ **テストから待てるように future を保持する。**投げっぱなしのまま
    // `expect` を書くと、**掃除が終わる前に assert して落ちる flaky テスト**に
    // なる（v1.65 のリリース PR の CI で 3 回中 2 回落ちた）。⚠ **本番の挙動は
    // 変えない** —— 保持するだけで、ここでは待たない。
    //
    // ⚠⚠ **掃除どうしも巻き込まない (#1144)。**以前は 2 つを同じ `try` で直列に
    // 並べており、`forgetAccountLocally` が投げると（relay への DELETE が圏外で
    // 失敗 / Linux でキーリングが応答しない）**ラベルの掃除に到達しなかった**。
    // 上のコメントが言う「失敗が削除を巻き込まない」は、掃除どうしでは成り立って
    // いなかった。⚠ **どちらが失敗したかは観測で分ける**（1 つに畳まない）。
    lastOfflineArtifactCleanup = () async {
      try {
        await PushRegistrationService.forgetAccountLocally(key);
      } catch (e, st) {
        // ⚠ **握りつぶさず観測は残す。**削除自体は成立しているので UI は
        // 止めないが、端末に痕跡が残ったことは分かるようにする。
        reportOpFailure(
          tagKey: 'account.op',
          operation: 'forget_offline_push',
          error: e,
          stackTrace: st,
        );
      }
      try {
        // 通知ラベルの表示名キャッシュ (#770 / #1024)。残すと同じ
        // `@user@host` へ入り直したときに古いラベルを引きうる。
        await NotificationLabelCache.remove(_notificationLabelKey(key));
      } catch (e, st) {
        reportOpFailure(
          tagKey: 'account.op',
          operation: 'forget_offline_label',
          error: e,
          stackTrace: st,
        );
      }
    }();
    unawaited(lastOfflineArtifactCleanup!);

    final storage = ref.read(accountStorageProvider);
    await storage.removeAccount(key.toStorageKey());
    // 明示ログアウト相当なので、TL キャッシュ (#890) も [logout] と同じく捨てる。
    // contextKey が一致しなければ使われない作りだが、消したアカウントの投稿を
    // 端末に残す理由が無い点は logout と変わらない。
    await TimelineCache.clear();
    // 書きかけの自動保存スロットも捨てる (#964 / #1014)。オフライン化する前に
    // 自動保存した本文が残っていると、**削除したあとで同じ `@user@host` へ
    // 入り直したときに消したはずの下書きが復活する**。
    await ComposeDraftStore.clearForAccount(key.toStorageKey());
    // Annict の感想・記録の下書きも同じ理由で捨てる (#1382)。
    await AnnictDraftStore.clearForAccount(key.toStorageKey());
    // プッシュ通知をオフにした印も捨てる (#1408・[logout] と同じ)。
    await PushDisabledAccounts.forget(key.toStorageKey());
    await PushMutedAlerts.forget(key.toStorageKey());
    _removeOffline(key);
    await _syncWindowsPushLabels();
  }

  static final Set<String> _reportedRestoreErrors = {};

  /// テストの tearDown 等で per-test 汚染を避けるための reset hook (#516)。
  /// 本番経路では呼ばれず、Notifier が dispose-recreate されても dedup を
  /// 永続化するという仕様自体は維持する。
  @visibleForTesting
  static void resetReportedRestoreErrors() => _reportedRestoreErrors.clear();

  /// テストで probe（アダプタの生成と `getMyself` 等）を差し替える (#1294)。
  /// 応答しないサーバーを、ネットワークなしで作るため。
  @visibleForTesting
  static Future<Account> Function(String keyStr, Map<String, String> secrets)?
  debugProbeAccountOverride;

  /// [removeOfflineAccount] が投げっぱなしにした端末側の掃除 (#1024)。
  ///
  /// ⚠⚠ **テストが完了を待つためだけに置いてある。**本番経路は待たない
  /// （待つと圏外時に最大 10 秒ボタンが効かなくなる・#1035-A4）。⚠ **これが無いと
  /// 掃除の終了前に `expect` が走る flaky テスト**になる —— v1.65 のリリース PR の
  /// CI で 3 回中 2 回落ちた。⚠ 同じファイルの「下書きは残らない」テストが安定して
  /// いたのは、あちらの掃除が `await` 側にあるため。
  @visibleForTesting
  static Future<void>? lastOfflineArtifactCleanup;

  static void _reportRestoreOnce(String accountKey, Object e, StackTrace st) {
    final dedupKey = '$accountKey:${e.runtimeType}';
    if (!_reportedRestoreErrors.add(dedupKey)) return;
    try {
      // accountKey 全体 (host_username) を tag に出すと Sentry プロジェクトの
      // アクセス制御次第で運用者以外にユーザ名が見えうる (#500)。tag は host
      // のみに限定し、username は de-identification 用ハッシュに丸めて
      // 別 tag に出す。dedup には fingerprint で対応。
      //
      // AccountKey.fromStorageKey は scheme 不正な legacy / 破損 key で
      // StateError を投げる。parse 失敗時は tag を諦めて元の例外を上げ続ける
      // (#524)。観測ロストよりは parse 失敗マーカ付きで Sentry に届けるほうが
      // 価値が高いと判断。
      AccountKey? parsed;
      try {
        parsed = AccountKey.fromStorageKey(accountKey);
      } catch (_) {
        parsed = null;
      }
      Sentry.captureException(
        scrubException(e),
        stackTrace: st,
        withScope: (scope) {
          // null 経路 (`_reportNullSecretSkipOnce`) と区別するための経路タグ。
          scope.setTag('account_restore.path', 'exception');
          if (parsed != null) {
            scope.setTag('account_restore.host', parsed.host);
            scope.setTag(
              'account_restore.user_hash',
              hashForSentryTag(parsed.username),
            );
          } else {
            scope.setTag('account_restore.key_parse', 'failed');
          }
          scope.fingerprint = ['account_restore', e.runtimeType.toString()];
        },
      );
    } catch (_) {
      // Sentry 自体が起動前 / 失敗するケースでも本筋を止めない。
    }
  }

  /// secret が例外なく欠落していた (`getSecrets` の raw==null) ためアカウントを
  /// skip した際に、軽量メッセージを per-process で 1 度だけ送る (#704)。
  ///
  /// 例外経路 (`_reportRestoreOnce`) と同じ de-identification ポリシーに従う:
  /// tag は host のみ、username は [hashForSentryTag] でハッシュ化 (#500)。
  /// dedup は例外経路と同じ [_reportedRestoreErrors] を `:null_secret` 接尾辞で
  /// 共用し、Keystore 一括喪失で全アカウント同時 skip しても Sentry を
  /// 埋めない (#337-B と同じ per-process dedup)。
  static void _reportNullSecretSkipOnce(String accountKey) {
    final dedupKey = '$accountKey:null_secret';
    if (!_reportedRestoreErrors.add(dedupKey)) return;
    try {
      // AccountKey.fromStorageKey は破損 key で StateError を投げる。parse 失敗
      // 時は tag を諦めて parse 失敗マーカ付きで送る (#524 と同方針)。
      AccountKey? parsed;
      try {
        parsed = AccountKey.fromStorageKey(accountKey);
      } catch (_) {
        parsed = null;
      }
      // ⚠ **warning ではなく info (#1012)。**#1001 で「トークンを持たない索引」を
      // 取り込むのが**正規の移行手順**になったため、移行直後の端末では
      // **未ログインのアカウント数ぶん毎起動ここへ来る**。設計どおりの状態を
      // warning で上げ続けると、本当に異常な `null_secret`（再インストール・
      // Keystore リセット等）が母数に埋もれる。
      //
      // ⚠ **文言も直す。**#967 以降は skip していない — 一覧から消さず
      // 「未接続」として並べ、タップでログインへ送る。
      Sentry.captureMessage(
        'account_restore: secret missing (null path), kept as disconnected',
        level: SentryLevel.info,
        withScope: (scope) {
          scope.setTag('account_restore.path', 'null_secret');
          if (parsed != null) {
            scope.setTag('account_restore.host', parsed.host);
            scope.setTag(
              'account_restore.user_hash',
              hashForSentryTag(parsed.username),
            );
          } else {
            scope.setTag('account_restore.key_parse', 'failed');
          }
          scope.fingerprint = ['account_restore', 'null_secret'];
        },
      );
    } catch (_) {
      // Sentry 自体が起動前 / 失敗するケースでも本筋を止めない。
    }
  }

  /// 起動時の復元が締切（[kRestoreStartupDeadline]）までに返らなかった (#1294)。
  ///
  /// 「繋がるが返さない」サーバーの記録。⚠ **これだけでは不具合ではない**（締切で
  /// 切ったので起動は進んでいる）。どのサーバーで出ているか・頻度を見るためのもの。
  static void _reportRestoreDeadlineOnce(String accountKey) {
    final dedupKey = '$accountKey:startup_deadline';
    if (!_reportedRestoreErrors.add(dedupKey)) return;
    try {
      AccountKey? parsed;
      try {
        parsed = AccountKey.fromStorageKey(accountKey);
      } catch (_) {
        parsed = null;
      }
      Sentry.captureMessage(
        'account_restore: no answer before startup deadline',
        level: SentryLevel.warning,
        withScope: (scope) {
          scope.setTag('account_restore.path', 'startup_deadline');
          if (parsed != null) {
            scope.setTag('account_restore.host', parsed.host);
            scope.setTag(
              'account_restore.user_hash',
              hashForSentryTag(parsed.username),
            );
          } else {
            scope.setTag('account_restore.key_parse', 'failed');
          }
          scope.fingerprint = ['account_restore', 'startup_deadline'];
        },
      );
    } catch (_) {
      // Sentry 自体が起動前 / 失敗するケースでも本筋を止めない。
    }
  }

  /// ネットワーク一過性として再試行を尽くしても復元できなかったアカウントを
  /// per-process で 1 度だけ観測する (#730)。例外経路 (`_reportRestoreOnce`) /
  /// null 経路 (`_reportNullSecretSkipOnce`) と同じ de-identification ポリシー
  /// （tag は host のみ・username はハッシュ・dedup は [_reportedRestoreErrors]
  /// を `:network_exhausted` 接尾辞で共用）に従う。一過性前提の握り潰しが恒久
  /// 障害を覆い隠していないか、本番 Sentry で頻度・規模を把握するため。
  static void _reportRestoreExhaustedOnce(String accountKey) {
    final dedupKey = '$accountKey:network_exhausted';
    if (!_reportedRestoreErrors.add(dedupKey)) return;
    try {
      AccountKey? parsed;
      try {
        parsed = AccountKey.fromStorageKey(accountKey);
      } catch (_) {
        parsed = null;
      }
      Sentry.captureMessage(
        'account_restore: still unreachable after retries (network exhausted)',
        level: SentryLevel.warning,
        withScope: (scope) {
          scope.setTag('account_restore.path', 'network_exhausted');
          if (parsed != null) {
            scope.setTag('account_restore.host', parsed.host);
            scope.setTag(
              'account_restore.user_hash',
              hashForSentryTag(parsed.username),
            );
          } else {
            scope.setTag('account_restore.key_parse', 'failed');
          }
          scope.fingerprint = ['account_restore', 'network_exhausted'];
        },
      );
    } catch (_) {
      // Sentry 自体が起動前 / 失敗するケースでも本筋を止めない。
    }
  }
}

final accountManagerProvider =
    NotifierProvider<AccountManagerNotifier, AccountManagerState>(
      AccountManagerNotifier.new,
    );

/// SplashScreen の `_restoreSessions()` が完走したかどうか。
///
/// 通知タップ routing（[main._routeToNotificationsTab]）が
/// 「accounts に 1 件あれば restore 完了」と誤判定しないための明示的な
/// signal。restoreSessions は 1 アカウントずつ state を更新しながら進む
/// ため、途中で通知 routing を走らせると宛先アカウントがまだ未登録で
/// 取りこぼす。
final sessionsRestoredProvider = StateProvider<bool>((ref) => false);

final accountStorageProvider = Provider<AccountStorage>(
  (ref) => AccountStorage(),
);

/// Convenience provider for the currently selected account.
///
/// ⚠⚠ **デッキのカラムはこれを `ProviderScope` で上書きする**（#1095・案 S）。
/// これを直接・間接に読む provider は `dependencies:` の宣言が要る。宣言が無いと
/// カラムの中でもルートの「現在のアカウント」で動く（別のアカウントとして投稿等が
/// 外に出る・B-2）。宣言漏れは `provider_scope_dependencies_guard_test` が落とす。
final currentAccountProvider = Provider<Account?>((ref) {
  return ref.watch(accountManagerProvider).current;
});

/// 現在のアカウントのキーだけ (#1088)。
///
/// TL の family キーを組み立てる側が watch する。[currentAccountProvider] を直接
/// watch すると、同じアカウントのまま `Account` インスタンスが差し替わっただけ
/// （プロフィール更新等）でも作り直しが走る。[AccountKey] は値で比較されるので、
/// こちらはアカウントが変わったときだけ通知する。
final currentAccountKeyProvider = Provider<AccountKey?>((ref) {
  return ref.watch(currentAccountProvider)?.key;
}, dependencies: [currentAccountProvider]);

/// プリセットサーバーのアカウントを持っているか。**接続できていないものを含む。**
///
/// 🔴 **課金の話を出すかどうかは、必ずこれで決める**（リリース前レビュー・
/// 2026-10-06）。以前は各所が `accountManagerProvider.accounts`（**接続できた
/// アカウントだけ**）を見ていたので、**プリセットのサーバーに届かない状態で
/// 起動すると、プリセットを持つ人が「持っていない人」として扱われ、購入を
/// 促された**（サーバーが落ちた日に、外部サーバーと併用している人の全員が
/// 踏む）。relay は同じ端末のプリセットの購読で通し続けるので、**通知は届いて
/// いるのに画面だけが課金を促す**形だった。`docs/product-policy.md` の不変条件
/// （プリセットの利用者に課金しない）の違反。
///
/// ⚠⚠ **`offlineAccounts` を必ず含める。**到達不能（背景で再接続を試みている）
/// も、secret が読めず「未接続」になっているものも、**その人がプリセットの
/// 利用者であることは変わらない**。⚠ 外すと、上の事故がそのまま戻る。
///
/// ⚠ **値が変わったら依存先が作り直される**ので、アカウントの追加・削除・
/// 再接続に追随する（`entitlementStatusProvider` がこれを聞いている）。
final hasPresetAccountProvider = Provider<bool>((ref) {
  final state = ref.watch(accountManagerProvider);
  return hasPresetAccountIn(
    accounts: state.accounts.map((a) => a.key),
    offlineAccounts: state.offlineAccounts.map((o) => o.key),
  );
});

/// アカウントを足した直後に、プッシュ登録を試みる相手 (#1237)。
///
/// - ふだんは足したアカウントだけ（ほかは起動時か、自分が足されたときに済んでいる）
/// - ⚠ **この追加でプリセットが初めて居るようになった回は、全員。**先に居た
///   外部サーバーのアカウントは、プリセットが居なかったので登録を見送られている。
///   プリセットが居るようになれば対象なので、足した直後に登録し直す
///
/// ⚠ `registerAccount` は進行中のものを重ねないので、既に登録済みのアカウントを
/// 渡しても害は無い。それでも「初めて」の回に絞るのは、アカウントを足すたびに
/// 全員ぶんの登録（relay と各サーバーへの問い合わせ）を打たないため。
List<Account> accountsToRegisterAfterAdd({
  required Account added,
  required List<Account> all,
  required bool hadPreset,
  required bool hasPreset,
}) => !hadPreset && hasPreset ? all : [added];

/// [hasPresetAccountProvider] の判定そのもの。
///
/// ⚠ **引数を 2 つに分けてあるのは、片方を渡し忘れられないようにするため**
/// （`required`）。1 本のリストで受けると、呼ぶ側が `accounts` だけ渡して
/// 同じ穴を開け直せる。
bool hasPresetAccountIn({
  required Iterable<AccountKey> accounts,
  required Iterable<AccountKey> offlineAccounts,
}) => accounts.any(_countsAsPreset) || offlineAccounts.any(_countsAsPreset);

/// ⚠⚠ **動作確認用の `@test` は数えない**（[kPresetExemptUsername]）。
/// ⚠ 大文字小文字は区別しない（Mastodon / Misskey のユーザー名と同じ）。
bool _countsAsPreset(AccountKey key) =>
    PushRegistrationService.isPresetServer(key.host) &&
    key.username.toLowerCase() != kPresetExemptUsername;

/// 到達不能でオフライン保持中のアカウント一覧 (#792)。
final offlineAccountsProvider = Provider<List<OfflineAccount>>((ref) {
  return ref.watch(accountManagerProvider).offlineAccounts;
});

/// Convenience provider for the current adapter.
final currentAdapterProvider = Provider<DecentralizedBackendAdapter?>((ref) {
  return ref.watch(currentAccountProvider)?.adapter;
}, dependencies: [currentAccountProvider]);

/// Convenience provider for the current account's mulukhiya service.
final currentMulukhiyaProvider = Provider<MulukhiyaService?>((ref) {
  return ref.watch(currentAccountProvider)?.mulukhiya;
}, dependencies: [currentAccountProvider]);

/// `catch` の中から `account` を読むための、**投げない**読み取り (#1064)。
///
/// ## なぜ要るか
///
/// `reportOpFailure(account: ref.read(currentAccountProvider))` は、
/// **catch 節の中で `await` の後に `ref.read` する**形になっている。画面が
/// 既に dispose されていると:
///
/// - `flutter_riverpod` の `_assertNotDisposed()` は **`assert` ではなく素の
///   `throw StateError`** なので、⚠ **release ビルドでも投げる**
/// - 投げるのは `reportOpFailure` へ入る**前**なので、⚠⚠ **StateError が元の
///   例外を潰して Sentry に何も上がらない**
///
/// → **「エラーが出ないのでうまくいっている」に見える観測性ギャップ。**
/// しかも消えるのは**失敗を最も観測したい場面**（重い操作の最中に画面を離れた）
/// に限られるので、母数からは異常に見えない。
///
/// ## ⚠ host タグは落ちうる
///
/// dispose 済みなら `null` を返すので、[reportOpFailure] は `host` / `backend`
/// を `-` で詰める。**プリセット host で優先度を切る運用**から見ると劣化だが、
/// **報告そのものが消えるよりは桁違いにまし**という判断。
///
/// ⚠ **host を落としたくない経路は、`await` の前に `account` を捕まえて
/// 直接渡すこと**（#990 / #1009 の「開く前に捕まえる」と同じ形。
/// `profile_edit_screen` の `_save` がその例）。これは**捕まえ忘れても報告だけは
/// 残す最後の砦**であって、捕まえる代わりではない。
extension AccountForReport on WidgetRef {
  Account? get accountForReport {
    try {
      return read(currentAccountProvider);
    } catch (_) {
      return null;
    }
  }
}

/// provider（`Ref`）側の同じ形 (#1064)。
///
/// ⚠ **autoDispose の provider は破棄後の `ref.read` で同じ StateError を投げる。**
/// `chat_provider` / `announcement_provider` の失敗報告がこれに当たる。
extension AccountForReportOnRef on Ref {
  Account? get accountForReport {
    try {
      return read(currentAccountProvider);
    } catch (_) {
      return null;
    }
  }
}
