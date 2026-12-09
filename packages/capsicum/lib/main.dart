import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show PlatformDispatcher;

import 'package:capsicum_core/capsicum_core.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart' show kReleaseMode;
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:media_kit/media_kit.dart';
import 'package:sentry_flutter/sentry_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'src/constants.dart';
import 'src/model/account.dart';
import 'src/model/account_key.dart';
import 'src/model/offline_account.dart';
import 'src/platform/extra_trusted_roots.dart';
import 'src/platform/paths.dart';
import 'src/platform/platform_info.dart';
import 'src/provider/account_manager_provider.dart';
import 'src/provider/deck_provider.dart';
import 'src/provider/image_animation_provider.dart';
import 'src/provider/preferences_provider.dart';
import 'src/provider/server_config_provider.dart';
import 'src/provider/timeline_provider.dart';
import 'src/router.dart';
import 'src/service/about_menu_service.dart';
import 'src/service/account_storage.dart';
import 'src/service/apns_service.dart';
import 'src/service/desktop_notification_dispatcher.dart';
import 'src/service/fcm_service.dart';
import 'src/service/launch_at_login_service.dart';
import 'src/service/notification_init.dart';
import 'src/service/notification_label_cache.dart';
import 'src/service/post_account_idle_tracker.dart';
import 'src/service/push_diagnostic_codes.dart';
import 'src/service/push_failure_recorder.dart';
import 'src/service/push_key_store.dart';
import 'src/service/push_message_dispatcher.dart';
import 'src/service/resident_mode_service.dart';
import 'src/service/share_intent_service.dart';
import 'src/service/timeline_cache.dart';
import 'src/service/window_state_service.dart';
import 'src/service/wns_service.dart';
import 'src/ui/screen/share_account_screen.dart';
import 'src/ui/util/deck_notification_fallback.dart';
import 'src/ui/widget/activation_click_guard.dart';
import 'src/ui/widget/animated_image_gate.dart';
import 'src/util/action_labels.dart';
import 'src/util/exception_scrub.dart';
import 'src/util/notification_route_wait.dart';
import 'src/util/sensitive_fields.dart';
import 'src/util/sentry_observability.dart';
import 'src/util/sentry_server_software.dart';
import 'src/util/sentry_tag_hash.dart';
import 'src/util/shared_preferences_cache.dart';

/// SnackBar が SimplePostBar (簡易投稿バー) を覆って投稿のタイミングが
/// 遅れる事故 (#540) を避けるため、floating + bottom 余白で簡易投稿バー
/// の上に表示する。SimplePostBar を持たない画面 (compose / settings 等) では
/// 多少高めに浮くが UX 上の弊害は小さい。
const _snackBarTheme = SnackBarThemeData(
  behavior: SnackBarBehavior.floating,
  insetPadding: EdgeInsets.fromLTRB(16, 0, 16, 72),
);

/// Linux で Unicode 絵文字がモノクロ描画される問題への対処 (#861)。
///
/// Skia はホストの fontconfig に「この文字を描けるフォント」を素朴に問い合わせる
/// ため、絵文字のコードポイントを収録した白黒フォント (DejaVu Sans / Symbola /
/// VL Gothic 等) が Noto Color Emoji より先に手を挙げてしまう。Chromium や
/// GTK/Pango は絵文字をカラーフォントへ倒す固有の解決を持つため影響を受けず、
/// Flutter だけが取りこぼす (flutter/flutter#75188)。
///
/// カラー絵文字フォントを名指しして順位付けを迂回する。ファミリ名で system
/// フォントを引くだけなので容量増はなく、当該ファミリを持たない他プラット
/// フォームでは素通りして OS 側の (既に正常な) 解決がそのまま効く。
///
/// ただし Noto Color Emoji はキーキャップ絵文字の土台として ASCII の
/// `0-9` `#` `*`・空白のグリフを持つため、Linux では fontconfig 解決でこれらまで
/// カラーフォントに横取りされ、半角数字の幅が崩れる (#869)。
///
/// #871 でこれを両立させた: 横取りされる当該コードポイントだけを収めた極小
/// フォント ([_latinReclaimFamily], assets/fonts/CapsicumLatinFallback.ttf,
/// ~16KB) を Linux でのみ [_colorEmojiFamily] の前段に置き、数字等を先に
/// claim させて絵文字だけをカラーフォントへ倒す（build 内で解決・既定 ON）。
///
/// ただし横取りの再現・解消はホストの fontconfig 挙動に依存し検証環境では
/// 再現しないため、案D (極小フォント先置き) が効かない環境向けの保険として
/// [colorEmojiFallbackProvider] のトグルを残す。OFF でカラー絵文字 fallback
/// 自体を外し、#861 以前 (数字は正しいが一部 Unicode 絵文字はモノクロ) へ
/// 戻せる (#869 の逃げ道を #871 後も温存)。他 OS は横取りが起きないため
/// 常時カラー絵文字のみで no-op。
const _colorEmojiFamily = 'Noto Color Emoji';
const _latinReclaimFamily = 'Capsicum Latin Fallback';

/// debug ビルドでのみ debugPrint に流す。release ビルドでは no-op (#512)。
/// Linux AppImage の AppRun ログ (~/.local/share/capsicum/logs/) に
/// release のスタートアップ / push 経路の内部情報が流入するのを抑える目的。
/// release で残したい情報は Sentry breadcrumb / captureException に上げる。
void _logDev(String message) {
  if (!kReleaseMode) debugPrint(message);
}

/// [_logDev] の例外版。**捕捉した例外は必ずこちらへ流すこと** (#975)。
///
/// `_logDev` は release では no-op だが **profile では debugPrint に流れる**。
/// sentry_flutter の `DebugPrintIntegration` が `debugPrint` を差し替えるのは
/// **release と profile**（debug では早期 return する）なので、profile ビルドの
/// この経路がそのまま breadcrumb になる。breadcrumb の `message` に
/// [_scrubBreadcrumb] が当てるのは **relay の push token マスクだけ**
/// （範囲の正本はそちらの doc・#1035-D2）なので、生の例外を埋めると
/// DioException の URL がそのまま Sentry に載る。
void _logDevException(String context, Object error, [StackTrace? stackTrace]) {
  final scrubbed = scrubException(error);
  _logDev(
    stackTrace == null
        ? '$context: $scrubbed'
        : '$context: $scrubbed\n$stackTrace',
  );
}

/// [_logDev] の StackTrace 版。
void _logDevStack(StackTrace stackTrace) {
  if (!kReleaseMode) debugPrintStack(stackTrace: stackTrace);
}

/// アプリ起動からの経過を測る基準ストップウォッチ (#716 計測)。
/// 「起動 → セッション復元 → ホーム TL 表示」の各段を since-launch で並べ、
/// サーバー応答 (fetch) と client 側コスト (restore / isCat enrich) を切り分けて
/// 体感速度の前後比較を交絡なしで行うための共通アンカー。`main()` の先頭で
/// start し、splash の復元計測と timeline_provider のホーム初回描画計測が参照する。
final Stopwatch appLaunchStopwatch = Stopwatch();

Future<void> main() async {
  appLaunchStopwatch.start();
  WidgetsFlutterBinding.ensureInitialized();

  // ⚠ **どの通信よりも前に置く (#1298)。**入れたばかりの Windows はルート証明書の
  // ストアに ISRG が無く、プリセットサーバーにも Sentry にもつながらない。
  final extraTrustedRoots = installExtraTrustedRoots();

  // media_kit (libmpv) のネイティブバックエンドを初期化する (#492)。
  // メディアビューアの動画 / 音声再生に使う。runApp() より前の単一ポイントで
  // 一度だけ呼ぶ。
  MediaKit.ensureInitialized();

  // SharedPreferences を pre-warm し、グローバルキャッシュに載せる (#579)。
  // tabConfigProvider 等の Notifier.build() を完全同期化するための前提条件。
  // 同期参照ヘルパは util/shared_preferences_cache.dart を参照。
  initSharedPreferencesCache(await SharedPreferences.getInstance());

  // デスクトップ (macOS / Linux / Windows) のウィンドウ位置・サイズ・最大化
  // 状態を復元する (#559)。runApp() より前に呼ぶことで、デフォルトサイズで
  // 一瞬表示されてから saved size に縮む「ちらつき」を最小化する。モバイル
  // では early return する。
  await WindowStateService().init();

  // v1.20 以前に書き込んだ Web Push 鍵は旧 Keychain accessibility のままで、
  // ロック中の NSE 復号が -25308 で弾かれる (#392)。新 accessibility に
  // 書き直す one-shot migration を APNs / push registration の前に同期実行。
  // ただし migration 自体の失敗で起動経路を止めないよう try/catch で握る
  // (Android で起動阻害を起こした実績があるため。#408)。次回起動時に再試行。
  try {
    await PushKeyStore.migrateAccessibilityIfNeeded();
  } catch (e, st) {
    _logDevException('PushKeyStore migration failed', e, st);
  }

  // アカウント secret / client credentials も v1.30 以前は旧 Keychain
  // accessibility のままで、macOS のロック中起動 (launch-at-login 等) で
  // 読み出しが -25308 で弾かれログイン不可・「通信に失敗しました」誤表示に
  // なる (#643)。PushKeyStore (#392) と同じく新 accessibility に焼き直す
  // one-shot migration を、セッション復元 (restoreSessions) より前に実行。
  // 失敗しても起動は止めない（flag を立てないので次回再試行）。
  try {
    await AccountStorage().migrateAccessibilityIfNeeded();
  } catch (e, st) {
    _logDevException('AccountStorage migration failed', e, st);
  }

  // 起動キャッシュ (#890) の保存先を Application Support からキャッシュ領域へ
  // 移した (#914 §1)。旧ファイルは二度と読まれないまま残り、中身が投稿本文
  // （フォロワー限定・ダイレクトを含む生のホーム TL）なので消しておく。
  // best-effort・await しない — 起動を 1ms も待たせる必要が無い。
  unawaited(TimelineCache.clearLegacyLocation());

  // Register the APNs MethodChannel handler before runApp() so that
  // tokens arriving during engine initialization are not dropped.
  ApnsService.initialize();

  // Windows は WNS Channel URI を pull 取得する (#474)。ネイティブからの
  // onChannelUri を取りこぼさないよう runApp() 前に handler を張り、取得を起動。
  if (Platform.isWindows) {
    WnsService.initialize();
  }

  // macOS メニューバー「About capsicum」→ Flutter 側ダイアログを開くための
  // MethodChannel handler。Drawer の「capsicum について」と同じ表示に統一。
  if (Platform.isMacOS) {
    AboutMenuService.initialize();
  }

  // FCM バックグラウンド / キル状態で data-only メッセージを受けた際に、
  // 復号 + ローカル通知を走らせるための top-level ハンドラ登録。
  //
  // onBackgroundMessage は **top-level / static の関数 & @pragma('vm:entry-point')**
  // 必須（firebase_messaging が別 isolate から再エントリするため）。クラス
  // メソッドや匿名関数では silent fail する。
  //
  // 登録は WidgetsFlutterBinding 確立後、runApp() より前の単一ポイントで
  // 行うこと。_initFirebase() は await が入って後段で走るため、その中で
  // 登録するとキル状態からの cold start イベントを拾えない。
  if (Platform.isAndroid) {
    FirebaseMessaging.onBackgroundMessage(_firebaseBackgroundMessageHandler);
  }

  const dsn = String.fromEnvironment('SENTRY_DSN');

  if (dsn.isNotEmpty) {
    // Linux / Windows の sentry-native はデフォルトで CWD 直下に
    // .sentry-native/ を作る (#496)。CWD は AppImage 起動経路で不定
    // (ターミナル起動なら repo dir、デスクトップ起動なら $HOME 等) のため、
    // OS 規約準拠の app data ディレクトリに明示的に固定する。パス解決は
    // platform/paths.dart に集約済み (#522)。path_provider 失敗時は未設定の
    // ままにし、sentry-native のフォールバック (CWD 直下) に任せる。起動
    // 経路を止める要件ではない。
    String? sentryNativeDbPath;
    try {
      sentryNativeDbPath = await resolveSentryNativeDatabasePath();
    } catch (e, st) {
      _logDevException('resolveSentryNativeDatabasePath failed', e, st);
    }
    await SentryFlutter.init((options) {
      options.dsn = dsn;
      // 既定は 1.0。起動計測 (operation `app.start`) だけ tracesSampler で
      // 間引く（#743）。
      options.tracesSampleRate = 1.0;
      options.tracesSampler = (context) =>
          startupAwareTracesSampler(context.transactionContext.operation);
      options.environment = const String.fromEnvironment(
        'SENTRY_ENV',
        defaultValue: 'debug',
      );
      options.beforeSend = _scrubEvent;
      // transaction は beforeSend を通らないため、scrub を別途適用する（#743）。
      options.beforeSendTransaction = _scrubTransaction;
      if (sentryNativeDbPath != null) {
        options.nativeDatabasePath = sentryNativeDbPath;
      }
    }, appRunner: () => _startApp());
    // Linux / Windows 固有の crashpad_handler 不発 (MSIX の AppContainer 制限
    // や AppRun 経由の長 path) を Sentry initial event から切り分けられるよう、
    // 解決済みの sentry-native database path を breadcrumb に積んでおく。
    if (sentryNativeDbPath != null) {
      Sentry.addBreadcrumb(
        Breadcrumb(
          category: 'sentry.native',
          message: 'database_path resolved',
          data: {'path': sentryNativeDbPath},
          level: SentryLevel.info,
        ),
      );
    }
    // 足せなかった回を後から見分けられるようにする (#1298)。
    // 失敗の理由（何本目・例外の型）も data に載せる (#1332)。
    if (extraTrustedRoots.status != ExtraTrustedRootsStatus.skipped) {
      Sentry.addBreadcrumb(
        Breadcrumb(
          category: 'tls.extra_roots',
          message: extraTrustedRoots.status.name,
          data: extraTrustedRoots.breadcrumbData,
          level: extraTrustedRoots.status == ExtraTrustedRootsStatus.failed
              ? SentryLevel.warning
              : SentryLevel.info,
        ),
      );
    }
  } else {
    _startApp();
  }
}

FutureOr<SentryEvent?> _scrubEvent(SentryEvent event, Hint hint) {
  final request = event.request;
  if (request != null) {
    final headers = Map<String, String>.from(request.headers);
    for (final name in _sensitiveHeaderNames) {
      if (headers.containsKey(name)) headers[name] = '[Filtered]';
    }

    // SentryRequest.data は getter-only のため、scrub 後の値を差し替えるには
    // 新しい SentryRequest で request ごと置き換える（copyWith は deprecated）。
    event.request = SentryRequest(
      url: request.url,
      method: request.method,
      queryString: request.queryString,
      cookies: request.cookies,
      fragment: request.fragment,
      apiTarget: request.apiTarget,
      data: _scrubRequestData(request.data),
      headers: headers,
      env: request.env,
    );
  }

  // SentryDio（将来有効化時）は breadcrumb.data に http.request_headers /
  // http.request_body を載せる。request / response の両側からクレデンシャル
  // が漏れないよう、同じキーセットで scrub する。
  final breadcrumbs = event.breadcrumbs;
  if (breadcrumbs != null && breadcrumbs.isNotEmpty) {
    event.breadcrumbs = breadcrumbs.map(_scrubBreadcrumb).toList();
  }

  // サーバーのソフトウェア名を足す（Akkoma などのフォークを本家と見分ける・
  // #1337）。
  return tagServerSoftware(event);
}

const _sensitiveHeaderNames = ['Authorization', 'X-Relay-Secret'];

/// transaction は `beforeSend` を通らないため、events と同じ scrub をここで
/// 適用する（#743）。request ヘッダー / breadcrumb を [_scrubEvent] で共通化し、
/// 加えて sensitive なキー名の tag 値を filter する（将来 host/token/username を
/// tag に載せる呼び出しが混ざった場合の保険）。
FutureOr<SentryTransaction?> _scrubTransaction(
  SentryTransaction transaction,
  Hint hint,
) {
  // _scrubEvent は渡した event を in-place で書き換えて返す（同期）。
  _scrubEvent(transaction, hint);
  final tags = transaction.tags;
  if (tags != null && tags.isNotEmpty) {
    Map<String, String>? scrubbed;
    for (final key in tags.keys) {
      if (isSensitiveTagKey(key)) {
        scrubbed ??= Map<String, String>.from(tags);
        scrubbed[key] = '[Filtered]';
      }
    }
    if (scrubbed != null) transaction.tags = scrubbed;
  }
  return transaction;
}

/// breadcrumb から機微な値を落とす。**この doc がスクラブ範囲の正本**
/// (#1035-D2)。
///
/// | 見る場所 | 落とすもの |
/// | --- | --- |
/// | `data` | 機微なフィールド名の値・body / JSON・URL 系フィールドの `/push/<token>` |
/// | `message` | **relay の `/push/<token>` だけ** |
///
/// ⚠⚠ **「`data` しか見ない」は不正確 (#1035-D2)。**`message` にも
/// [_scrubRelayPushUrl] を当てている。ただし**結論は変わらない** — message に
/// 効くのは push token のマスクだけなので、**アカウント識別子も例外文字列も
/// 素通しする**。生の例外・`username@host` を message へ埋めてはいけない、
/// という規約はそのまま。
///
/// ⚠ 呼び出し側の doc でこの範囲を言い換えると、また実装とずれる。**範囲を
/// 説明したくなったらここを指すこと。**
Breadcrumb _scrubBreadcrumb(Breadcrumb b) {
  final data = b.data;
  var changed = false;
  Map<String, dynamic>? scrubbedData;

  if (data != null && data.isNotEmpty) {
    final copy = Map<String, dynamic>.from(data);
    for (final entry in copy.entries.toList()) {
      final key = entry.key;
      final value = entry.value;
      // ヘッダーマップ（request_headers / response_headers / headers）をスクラブ
      if (key.toLowerCase().contains('header') && value is Map) {
        final headerCopy = Map<String, dynamic>.from(value);
        var headerChanged = false;
        for (final name in _sensitiveHeaderNames) {
          for (final hk in headerCopy.keys.toList()) {
            if (hk.toString().toLowerCase() == name.toLowerCase()) {
              headerCopy[hk] = '[Filtered]';
              headerChanged = true;
            }
          }
        }
        if (headerChanged) {
          copy[key] = headerCopy;
          changed = true;
        }
      }
      // body マップ / JSON 文字列をスクラブ（既存の _scrubRequestData を流用）
      if (key.toLowerCase().contains('body') ||
          key.toLowerCase().contains('data')) {
        final scrubbed = _scrubRequestData(value);
        if (!identical(scrubbed, value)) {
          copy[key] = scrubbed;
          changed = true;
        }
      }
      // URL 系フィールド (sentry_dio の `url`、HTTP breadcrumb の
      // `to`、独自に詰めた `endpoint` 等) に capsicum-relay の
      // `/push/{push_token}` が混入し得るため、path 末尾セグメントをマスクする。
      if (value is String && _isUrlLikeFieldName(key.toString())) {
        final scrubbed = _scrubRelayPushUrl(value);
        if (scrubbed != value) {
          copy[key] = scrubbed;
          changed = true;
        }
      }
    }
    if (changed) scrubbedData = copy;
  }

  // breadcrumb.message にも生 URL が載ることがある (例: log カテゴリの
  // breadcrumb に "POST https://relay.../push/<token>" のような行)。
  String? newMessage = b.message;
  if (b.message != null) {
    final scrubbed = _scrubRelayPushUrl(b.message!);
    if (scrubbed != b.message) {
      newMessage = scrubbed;
      changed = true;
    }
  }

  if (!changed) return b;
  // Breadcrumb.copyWith は deprecated のため、新しいインスタンスを構築する
  // （SentryRequest と同じ扱い）。
  return Breadcrumb(
    message: newMessage,
    timestamp: b.timestamp,
    category: b.category,
    data: scrubbedData ?? data,
    level: b.level,
    type: b.type,
  );
}

bool _isUrlLikeFieldName(String key) {
  final lower = key.toLowerCase();
  return lower == 'url' ||
      lower == 'endpoint' ||
      lower == 'to' ||
      lower == 'from' ||
      lower.endsWith('_url') ||
      lower.endsWith('.url');
}

// `/push/<push_token>` の `<push_token>` 部分を `[Filtered]` に置換する。
// path 区切り (`/`)、クエリ (`?`)、フラグメント (`#`)、空白 / 引用符 / 行終端
// に当たるまでを 1 トークンとして扱う。
final _relayPushTokenPattern = RegExp(r'/push/[^/?#\s"\\]+');

String _scrubRelayPushUrl(String input) {
  return input.replaceAll(_relayPushTokenPattern, '/push/[Filtered]');
}

/// Mastodon の `subscribePush` は FormData を渡すため、キーが
/// `subscription[keys][p256dh]` のようにブラケット表記になる。Misskey は
/// JSON body（`i`）、relay は JSON body（`token`）。いずれも substring
/// マッチで拾えるよう名前リストとパターンマッチの二段構えにする。
///
/// 返り値は新しい値（Sentry request data は immutable なので元を直接
/// 書き換えられない）。該当なしの場合は受け取った値をそのまま返す。
Object? _scrubRequestData(Object? data) {
  if (data is Map) {
    final copy = Map<String, dynamic>.from(data);
    for (final key in copy.keys.toList()) {
      if (isSensitiveFieldName(key.toString())) copy[key] = '[Filtered]';
    }
    return copy;
  }
  if (data is String) {
    // 文字列 body は JSON 化された relay / Misskey リクエストの可能性。
    // パースできれば scrub して再シリアライズ、できなければそのまま。
    try {
      final parsed = jsonDecode(data);
      if (parsed is Map) {
        final copy = Map<String, dynamic>.from(parsed);
        var changed = false;
        for (final key in copy.keys.toList()) {
          if (isSensitiveFieldName(key)) {
            copy[key] = '[Filtered]';
            changed = true;
          }
        }
        if (changed) return jsonEncode(copy);
      }
    } catch (_) {}
  }
  return data;
}

void _startApp() {
  // DSN 空ビルド (個人ビルド・CI debug 等で SENTRY_DSN 未設定) では
  // SentryFlutter.init が走らず、FlutterError.onError と
  // PlatformDispatcher.onError が未設定のままになり、Dart エラーが完全に
  // 飲まれる (#498)。最低限 stderr (= Linux AppImage の AppRun ログ) に
  // 流れるよう、未設定の場合だけ既定ハンドラを入れる。Sentry 経路では
  // Sentry が自前で設定済なので ??= で上書きを避ける。
  FlutterError.onError ??= FlutterError.presentError;
  PlatformDispatcher.instance.onError ??= (e, st) {
    _logDevException('Uncaught', e, st);
    return true;
  };

  runApp(const ProviderScope(child: CapsicumApp()));

  // バックグラウンド isolate / NSE が記録した復号失敗等を Sentry に吸い上げる
  // (#366)。SentryFlutter.init より後に走るのでこの位置に配置している。
  unawaited(_flushPushFailureRecord());

  // Windows: 完全終了中 WNS 受信のバックグラウンドタスク (#474 フェーズ C) が
  // LocalState に残した観測レコードを Sentry に吸い上げる。AppContainer の
  // bg task は Sentry SDK もコンソールも持てないため、runner 経由で取り出す。
  if (Platform.isWindows) {
    unawaited(_flushWnsPushDiagnostics());
  }

  // Firebase / FCM 初期化（Android）。スプラッシュ画面でプッシュ登録前に await する。
  firebaseReady = _initFirebase();

  // Initialize notifications after the widget tree is built so that
  // the permission dialog on iOS does not block rendering.
  // `payload` は将来通知ごとにアカウントを埋める可能性があるため、
  // 受けた文字列をそのまま account-aware routing に委譲する（現状は null）。
  notificationSubsystem.initialize(
    onTap: (payload) => _routeFromNotificationPayload(payload),
  );

  // iOS: APNs タップはネイティブ側で userInfo を乗せて送ってくる。Dart 側では
  // ストリーム経由で account-aware routing に委譲する。cold start 時は
  // AppDelegate 側でバッファされ、engine 起動後に発火する。
  ApnsService.onNotificationTap.listen(
    (userInfo) => _routeFromNotificationUserInfo(userInfo),
  );

  // Check for shared text from external apps (e.g. Spotify, Apple Music).
  // The result is stored in pendingSharedText and consumed by SplashScreen
  // after session restoration completes.
  shareIntentReady = _consumeSharedText();
}

/// バックグラウンド isolate / iOS NSE が記録したプッシュ復号失敗等を
/// 1 件にまとめて Sentry へ吸い上げる (#366)。Sentry が初期化されていない
/// 場合（DSN 未設定）は何もしない。エラーは握りつぶす（観測機構が本体を
/// 落とさない）。
Future<void> _flushPushFailureRecord() async {
  try {
    final record = await PushFailureRecorder.consume();
    if (record == null) return;
    if (Sentry.isEnabled) {
      await Sentry.captureMessage(
        'push.background_failure: ${record.code} (count=${record.count})',
        level: SentryLevel.warning,
        withScope: (scope) {
          scope.setTag('service', 'push_failure_recorder');
          scope.setTag('push.failure.code', record.code);
          scope.setTag('push.failure.count', record.count.toString());
          scope.setTag('push.failure.last_at', record.at.toIso8601String());
          // #436: code ごとに別グループへ分割する。デフォルトでは
          // captureMessage の文面が固定（テンプレート文字列）でも Sentry が
          // 単一グループにまとめてしまい、nse.no_keys / nse.decrypt_failed /
          // dispatch.* の優先度判定が混ざる。
          scope.fingerprint = ['push.failure', record.code];
          // #376: 切り分けコンテキスト。host で自前/他鯖、encoding で暗号化
          // 方式の偏り、elapsedMs でタイムアウト由来か即時失敗かを Sentry の
          // tag/extra で見られるようにする。bg_handler.failed のように context
          // が取れない経路では欠落するので、null 時はタグごと出さない。
          if (record.host != null) {
            scope.setTag('push.host', record.host!);
          }
          if (record.encoding != null) {
            scope.setTag('push.encoding', record.encoding!);
          }
          if (record.elapsedMs != null) {
            scope.setContexts('push', {'nse_elapsed_ms': record.elapsedMs});
          }
          // #436: nse.no_keys 切り分け用。Keychain OSStatus と試行プレフィックス。
          if (record.keychainStatus != null) {
            scope.setTag(
              'push.keychain.status',
              record.keychainStatus.toString(),
            );
          }
          if (record.triedPrefixes != null) {
            scope.setTag('push.keychain.tried', record.triedPrefixes!);
          }
          // #436: nse.decrypt_failed 切り分け用。WebPushDecryptor / CryptoKit
          // が投げた error の type + case 名。Misskey 限定の decrypt_failed
          // が header 系か鍵不一致 (CryptoKit authenticationFailure) かを分ける。
          if (record.decryptError != null) {
            scope.setTag('push.decrypt.error', record.decryptError!);
            // 二次タグで Sentry 検索を簡素化する (#436 v1.25 observation):
            //   - auth_failure: 鍵不一致 (Misskey サーバー側に保存された
            //     p256dh と capsicum 側の鍵がずれているケース)
            //   - header: WebPushError 系 (relay → NSE の payload 欠損)
            //   - other: 上記外
            final kind = _classifyDecryptErrorKind(record.decryptError!);
            scope.setTag('push.decrypt.kind', kind);
          }
          // #1426: 復号できなかった Mastodon 系のプッシュを引き直した結果。
          if (record.refetch != null) {
            scope.setTag('push.refetch', record.refetch!);
          }
        },
      );
    }
    _logDev(
      'capsicum: push.failure_recorder: flushed ${record.code} '
      '(count=${record.count}, at=${record.at.toIso8601String()}, '
      'host=${record.host}, encoding=${record.encoding}, '
      'elapsedMs=${record.elapsedMs}, '
      'keychainStatus=${record.keychainStatus}, '
      'triedPrefixes=${record.triedPrefixes}, '
      'decryptError=${record.decryptError}, refetch=${record.refetch})',
    );
  } catch (_) {
    // ignore
  }
}

/// Windows: 完全終了中 WNS 受信のバックグラウンドタスク (#474 フェーズ C) が
/// LocalState に残した観測レコード（push_diagnostics の単一スロット JSON）を
/// runner 経由で取り出し、Sentry に吸い上げる。bg task は別プロセス・純 C++ で
/// Sentry SDK を持てないため、macOS NSE の FailureRecorder と同じく「ネイティブ
/// が記録 → 次回起動で Dart が回収」方式をとる。
///
/// 単一スロット = 最後のイベント + 累計件数のみ保持し、起動時に 1 回だけ
/// captureMessage で吸い上げる（volume を抑える）。bgtask.shown / not_encrypted
/// は正常系なので info、それ以外（鍵不在・復号失敗・表示失敗・例外等）は
/// warning。エラーは握りつぶす（観測機構が本体を落とさない）。
///
/// **`bgtask.` で始まらないコードもここに来る** (#957 / #997)。起動中の
/// in-process 受信（runner の wns_push.cpp）が同じスロットへ書く
/// `wns.show_failed` と `wns.announcement_*` がそれで、書き手は bg task では
/// ないがメッセージ接頭辞は `push.wns_bgtask:` のまま揃えている（fingerprint は
/// code 別に割れるので混ざらない）。
Future<void> _flushWnsPushDiagnostics() async {
  try {
    final raw = await WnsService.consumePushDiagnostics();
    if (raw == null || raw.isEmpty) return;
    final decoded = jsonDecode(raw);
    if (decoded is! Map) return;
    final code = decoded['code'];
    if (code is! String || code.isEmpty) return;
    final count = decoded['count'];
    final countStr = count is int ? count.toString() : '?';
    final host = decoded['host'];
    final encoding = decoded['encoding'];
    final atMs = decoded['at_ms'];

    // 正常系（表示成功・dedup による抑止・暗号化通知でない・raw 以外で起動）は
    // info、異常系は warning。⚠ **集合の正本は
    // [wnsBenignDiagnosticCodes]**（ネイティブ `push_diagnostics.cpp` の
    // `IsBenignCode` との一致は `wns_benign_codes_parity_test.dart` が守る・
    // #1012）。ここへ直接リテラルを書き足さないこと。
    final level = wnsBenignDiagnosticCodes.contains(code)
        ? SentryLevel.info
        : SentryLevel.warning;

    if (Sentry.isEnabled) {
      await Sentry.captureMessage(
        'push.wns_bgtask: $code (count=$countStr)',
        level: level,
        withScope: (scope) {
          scope.setTag('service', 'wns_push_diagnostics');
          scope.setTag('push.bgtask.code', code);
          // code ごとに別グループへ分割する（_flushPushFailureRecord と同方針）。
          scope.fingerprint = ['push.wns_bgtask', code];
          if (host is String && host.isNotEmpty) {
            scope.setTag('push.host', host);
          }
          // 暗号化経路でだけ載る (#1403)。aesgcm のヘッダ欠けと aes128gcm の
          // 鍵不一致はどちらも bgtask.decrypt_failed なので、iOS / macOS の
          // NSE（_flushPushFailureRecord）と同じタグ名で見分ける。
          if (encoding is String && encoding.isNotEmpty) {
            scope.setTag('push.encoding', encoding);
          }
          // count は基数が際限なく増えるため tag にしない（検索・集計を汚す）。
          // メッセージ本文と push context に載せて観測する。
          final pushContext = <String, dynamic>{'bgtask_count': countStr};
          if (atMs is int) {
            pushContext['bgtask_last_at'] = DateTime.fromMillisecondsSinceEpoch(
              atMs,
            ).toIso8601String();
          }
          scope.setContexts('push', pushContext);
        },
      );
    }
    _logDev(
      'capsicum: push.wns_bgtask: flushed $code (count=$countStr, host=$host)',
    );
  } catch (_) {
    // ignore
  }
}

/// 通知タップで通知タブへ遷移する共通経路。[accountString] は `username@host`
/// 形式で、該当するサインイン済みアカウントがあれば遷移前に切り替える。
/// 一致しない（ログアウト済み等）場合は現在アカウントのままタブ遷移のみ行う。
///
/// cold-start 通知タップでは以下の 2 段待ちを行ってから go('/home') する：
/// 1. Navigator が立ち上がるまで（rootNavigatorKey.currentContext）
/// 2. [sessionsRestoredProvider] が true になるまで（restoreSessions は
///    1 アカウントずつ state 更新するため、単に accounts.isNotEmpty では
///    途中 state を拾って宛先アカウントを取りこぼす可能性がある）
///
/// この 2 段待ちがないと、restore 中に go('/home') → 認証 redirect で /server
/// に飛ばされ、SplashScreen が unmount して `!mounted` リターンで以降の
/// 正規ルーティングが空振り、ユーザーがサーバー選択画面に取り残される。
/// `record.decryptError` の type+case 名から二次分類タグを生成する (#436 v1.25)。
///
/// NSE が記録する文字列は `"\(type(of: error)).\(String(describing: error))"`
/// の形 (例: `CryptoKitError.authenticationFailure`,
/// `WebPushError.invalidKeyId`, `WebPushError.payloadTruncated`)。Sentry
/// 検索で個別の文字列を OR で並べると煩雑なため、3 値に丸めた `push.decrypt.kind`
/// を一緒に出して filter / facet をしやすくする。
@visibleForTesting
String classifyDecryptErrorKind(String reason) {
  final lower = reason.toLowerCase();
  if (lower.contains('authenticationfailure')) {
    return 'auth_failure';
  }
  if (lower.contains('webpusherror') || lower.contains('payloadtruncated')) {
    return 'header';
  }
  return 'other';
}

String _classifyDecryptErrorKind(String reason) =>
    classifyDecryptErrorKind(reason);

/// 通知タップで届く JSON payload (push_message_dispatcher が encode) を解釈し、
/// type=newChatMessage なら `/chat/user/<userId>` へ直行、それ以外は通知タブへ
/// 遷移する (#440)。後方互換: payload が JSON でなく裸の `username@host` だった
/// 場合 (v1.24.x 以前にスケジュールされて残っている通知) は account-only として扱う。
void _routeFromNotificationPayload(String? payload) {
  // 待っている前のタップの経路を捨てる（どの種類の通知でも・#1332）。
  // ⚠ 発行した ticket を各経路へ渡す (#1340)。渡さないと、チャット等の経路が
  // 世代を見ず、後のタップの経路を上書き・横取りする。
  final ticket = NotificationRouteTicket.issue();
  if (payload == null || payload.isEmpty) {
    _routeToNotificationsTab(null, ticket: ticket);
    return;
  }
  try {
    final decoded = jsonDecode(payload);
    if (decoded is Map<String, dynamic>) {
      final account = decoded['account'] as String?;
      final type = decoded['type'] as String?;
      final userId = decoded['userId'] as String?;
      if (type == 'newChatMessage' && userId != null && userId.isNotEmpty) {
        _routeToChatThread(account, userId, ticket: ticket);
        return;
      }
      // お知らせ通知 (#477)。dispatcher が payload に type='announcement' を
      // 埋めている。account を切り替えてから /announcements へ push。
      if (type == 'announcement') {
        _routeToAnnouncements(account, ticket: ticket);
        return;
      }
      // 未払いの案内 (#1123)。⚠ **relay を経由しないローカル通知**なので
      // account を持たない。行き先は登録ステータス画面（そこに直し方と
      // 「購入を復元する」ボタンがある）。
      if (type == 'entitlement_unpaid') {
        _routeToPushSettings(ticket: ticket);
        return;
      }
      _routeToNotificationsTab(account, ticket: ticket);
      return;
    }
  } catch (_) {
    // JSON でない → legacy 形式として扱う。
  }
  _routeToNotificationsTab(payload, ticket: ticket);
}

/// iOS APNs タップの userInfo dict から JSON 経路と同じ判定を行う。
void _routeFromNotificationUserInfo(Map<String, dynamic> userInfo) {
  // 待っている前のタップの経路を捨てる（どの種類の通知でも・#1332）。
  // ⚠ 発行した ticket を各経路へ渡す (#1340・[_routeFromNotificationPayload])。
  final ticket = NotificationRouteTicket.issue();
  final account = userInfo['account'] as String?;
  final type = userInfo['type'] as String?;
  final userId = userInfo['userId'] as String?;
  if (type == 'newChatMessage' && userId != null && userId.isNotEmpty) {
    _routeToChatThread(account, userId, ticket: ticket);
    return;
  }
  // お知らせ通知 (#477)。iOS APNs では NSE / dispatcher を経由せず relay の
  // custom_payload (notification_type='announcement') がそのまま userInfo に
  // 乗るため、Android 経路 (decoded['type']) と判定キーが異なる。
  if (userInfo['notification_type'] == 'announcement') {
    _routeToAnnouncements(account, ticket: ticket);
    return;
  }
  _routeToNotificationsTab(account, ticket: ticket);
}

/// 通知タップで該当 DM スレッドを開く経路 (#440)。account を必要に応じて切り替え、
/// `getUserById(userId)` で User を解決してから `/chat/user/:userId` に push する。
/// session restore 完了と Navigator 確立を待つ点は [_routeToNotificationsTab] と
/// 同じ 2 段待ち構造を踏襲。
void _routeToChatThread(
  String? accountString,
  String userId, {
  required NotificationRouteTicket ticket,
  int attempt = 0,
}) {
  // 後から別の通知がタップされていたら、この経路は捨てる (#1340)。
  if (!ticket.isCurrent) return;
  const maxAttempts = 3600;
  final context = rootNavigatorKey.currentContext;
  if (context == null) {
    if (attempt >= maxAttempts) return;
    WidgetsBinding.instance.scheduleFrameCallback(
      (_) => _routeToChatThread(
        accountString,
        userId,
        ticket: ticket,
        attempt: attempt + 1,
      ),
    );
    return;
  }
  final container = ProviderScope.containerOf(context);
  if (!container.read(sessionsRestoredProvider)) {
    if (attempt >= maxAttempts) return;
    WidgetsBinding.instance.scheduleFrameCallback(
      (_) => _routeToChatThread(
        accountString,
        userId,
        ticket: ticket,
        attempt: attempt + 1,
      ),
    );
    return;
  }
  final accounts = container.read(accountManagerProvider).accounts;
  if (accounts.isEmpty) return;
  if (accountString != null) {
    final matched = _findAccountByString(accounts, accountString);
    if (matched == null) {
      // payload のアカウントが accounts に存在しない (ログアウト済み等)。
      // ここで何もせず進むと、現在 adapter (= 無関係なアカウントのサーバー)
      // に対して getUserById を走らせて 404 になり、結果として通知タブ
      // フォールバックに化ける (#549)。早期に通知タブへ落とし、observability
      // タグで頻度を追跡する (#500 の host / user_hash 分離ポリシー準拠)。
      Sentry.captureMessage(
        'notification.routing.chat.account_unmatched',
        level: SentryLevel.warning,
        withScope: (scope) {
          scope.setTag('notification.routing', 'chat.account_unmatched');
          final atIdx = accountString.indexOf('@');
          if (atIdx > 0 && atIdx < accountString.length - 1) {
            final username = accountString.substring(0, atIdx);
            final host = accountString.substring(atIdx + 1);
            scope.setTag('payload.host', host);
            scope.setTag('payload.user_hash', hashForSentryTag(username));
          } else {
            scope.setTag('payload', '<malformed>');
          }
        },
      );
      // ⚠ 振り替えでは同じ ticket を引き継ぐ (#1340)。新しく発行すると、
      // 後のタップの経路を捨ててしまう。
      _routeToNotificationsTab(accountString, ticket: ticket);
      return;
    }
    container.read(accountManagerProvider.notifier).switchAccount(matched);
  }
  // adapter 切替後の `getUserById` を非同期に実行し、解決後に push。
  unawaited(() async {
    final adapter = container.read(currentAdapterProvider);
    if (adapter == null || adapter is! ChatSupport) {
      // 想定外: chat 非対応アカウントへ切り替わった等。通知タブにフォールバック。
      _routeToNotificationsTab(accountString, ticket: ticket);
      return;
    }
    try {
      final user = await adapter.getUserById(userId);
      if (!context.mounted) return;
      // ⚠ 待っている間に別の通知がタップされたら積まない (#1340)。積むと、
      // 後のタップの画面の上に古いチャットが乗る。
      if (!ticket.isCurrent) return;
      // /home に揃えてから push しないと Drawer / 戻る挙動が崩れるが、
      // /splash や /eula は起動 / EULA 承諾フローのゲート画面であり、
      // ここで go('/home') を呼ぶとそれらを bypass してしまう (#562)。
      // ゲート中の chat push は drop し、Sentry に観測タグを残す。
      // ユーザーは EULA 承諾後に通知から再タップで該当チャットに到達できる。
      final router = GoRouter.of(context);
      final currentLocation = router.state.matchedLocation;
      if (currentLocation == '/splash' || currentLocation == '/eula') {
        Sentry.captureMessage(
          'notification.routing.chat.dropped_during_gate',
          level: SentryLevel.info,
          withScope: (scope) {
            scope.setTag('notification.routing', 'chat.dropped_during_gate');
            scope.setTag('current_location', currentLocation);
          },
        );
        return;
      }
      if (!_canPushOver(currentLocation)) {
        router.go('/home');
      }
      router.push('/chat/user/$userId', extra: user);
    } catch (e, st) {
      // user 解決失敗 (削除済み・通信エラー等) は通知タブにフォールバック。
      Sentry.captureException(
        scrubException(e),
        stackTrace: st,
        withScope: (scope) {
          scope.setTag('notification.routing', 'chat.user_resolve_failed');
          scope.fingerprint = ['notification.routing.chat.failed'];
        },
      );
      // ⚠ 同じ ticket で振り替える。後のタップがあれば、ここで止まる (#1340)。
      _routeToNotificationsTab(accountString, ticket: ticket);
    }
  }());
}

/// 通知タップで `/announcements` を開く経路 (#477)。
///
/// [_routeToChatThread] と同じ 2 段待ち (Navigator 確立 + session restore)
/// 構造を踏襲し、ゲート画面 (/splash / /eula) 中の発火は drop する
/// (Sentry に観測タグだけ残す)。account が一致しない (ログアウト済み等) は
/// 現在アカウントのまま `/announcements` を開く — 通知タブ系と違って遷移先
/// 自体は無効化しない方が UX として近い (画面は空表示になる)。
void _routeToAnnouncements(
  String? accountString, {
  required NotificationRouteTicket ticket,
  int attempt = 0,
}) {
  // 後から別の通知がタップされていたら、この経路は捨てる (#1340)。
  if (!ticket.isCurrent) return;
  const maxAttempts = 3600;
  final context = rootNavigatorKey.currentContext;
  if (context == null) {
    if (attempt >= maxAttempts) return;
    WidgetsBinding.instance.scheduleFrameCallback(
      (_) => _routeToAnnouncements(
        accountString,
        ticket: ticket,
        attempt: attempt + 1,
      ),
    );
    return;
  }
  final container = ProviderScope.containerOf(context);
  if (!container.read(sessionsRestoredProvider)) {
    if (attempt >= maxAttempts) return;
    WidgetsBinding.instance.scheduleFrameCallback(
      (_) => _routeToAnnouncements(
        accountString,
        ticket: ticket,
        attempt: attempt + 1,
      ),
    );
    return;
  }
  final accounts = container.read(accountManagerProvider).accounts;
  if (accounts.isEmpty) return;

  if (accountString != null) {
    final matched = _findAccountByString(accounts, accountString);
    if (matched != null) {
      container.read(accountManagerProvider.notifier).switchAccount(matched);
    }
  }

  final router = GoRouter.of(context);
  final currentLocation = router.state.matchedLocation;
  if (currentLocation == '/splash' || currentLocation == '/eula') {
    Sentry.captureMessage(
      'notification.routing.announcement.dropped_during_gate',
      level: SentryLevel.info,
      withScope: (scope) {
        scope.setTag(
          'notification.routing',
          'announcement.dropped_during_gate',
        );
        scope.setTag('current_location', currentLocation);
      },
    );
    return;
  }
  if (!_canPushOver(currentLocation)) {
    router.go('/home');
  }
  router.push('/announcements');
}

/// 未払いの案内をタップしたときの行き先 (#1123)。登録ステータス画面には
/// 直し方と「購入を復元する」ボタンがある（#1234 で復元の口を 1 つにまとめた）。
///
/// ⚠ **アカウントの切り替えをしない。**利用権はストアのアカウントに紐づく
/// （fedi のアカウントではない・設計書 2-A）ので、切り替える先が無い。
void _routeToPushSettings({
  required NotificationRouteTicket ticket,
  int attempt = 0,
}) {
  // 後から別の通知がタップされていたら、この経路は捨てる (#1340)。
  if (!ticket.isCurrent) return;
  const maxAttempts = 3600;
  final context = rootNavigatorKey.currentContext;
  if (context == null) {
    if (attempt >= maxAttempts) return;
    WidgetsBinding.instance.scheduleFrameCallback(
      (_) => _routeToPushSettings(ticket: ticket, attempt: attempt + 1),
    );
    return;
  }
  final container = ProviderScope.containerOf(context);
  if (!container.read(sessionsRestoredProvider)) {
    if (attempt >= maxAttempts) return;
    WidgetsBinding.instance.scheduleFrameCallback(
      (_) => _routeToPushSettings(ticket: ticket, attempt: attempt + 1),
    );
    return;
  }

  final router = GoRouter.of(context);
  final currentLocation = router.state.matchedLocation;
  // ⚠ ゲートの最中（splash / EULA）に割り込まない。他の通知経路と同じ扱い。
  if (currentLocation == '/splash' || currentLocation == '/eula') return;
  if (!_canPushOver(currentLocation)) {
    router.go('/home');
  }
  router.push('/settings/push');
}

void _routeToNotificationsTab(
  String? accountString, {
  int attempt = 0,
  NotificationRouteTicket? ticket,
}) {
  // 上限: restoreSessions は #716 でアカウント内・アカウント間とも probe を
  // 並列化したため、所要は最長 1 アカウントぶん（getMyself + mulukhiya +
  // timeline availability + version probe の最長 1 本）へ畳まれた。とはいえ
  // 低速回線では数秒〜十数秒かかりうるので、3600 フレーム（≒ 60 秒 @60fps）を
  // 上限に設定し、現実的な restore 時間を十分にカバーしつつ、pathological な
  // Navigator 未確立ケースの暴走も防ぐ。⚠ 実時間でも切る (#1332・
  // [notificationRouteExpired])。
  final route = ticket ?? NotificationRouteTicket.issue();
  // 後から別の通知がタップされていたら、この経路は捨てる (#1332)。
  if (!route.isCurrent) return;
  // ⚠⚠ 上限は、待ち直しの分岐だけでなく遷移の前でも見る。描画が止まっている
  // 間（裏へ回した・画面を消した）は再スケジュールが保留され、戻った最初の
  // フレームでは復元が済んでいて待ち直しを通らない。ここで見ないと、何分も
  // 後で開いていた画面を置き換える。
  if (notificationRouteExpired(attempt: attempt, elapsed: route.elapsed)) {
    _giveUpNotificationRoute(accountString, attempt, route);
    return;
  }

  final context = rootNavigatorKey.currentContext;
  if (context == null) {
    _rescheduleNotificationRoute(accountString, attempt, route);
    return;
  }
  final container = ProviderScope.containerOf(context);
  // restore 完了までは accounts.isNotEmpty でも宛先が見つからない可能性が
  // ある。sessionsRestoredProvider が true になるまで待つ。
  if (!container.read(sessionsRestoredProvider)) {
    _rescheduleNotificationRoute(accountString, attempt, route);
    return;
  }

  final accounts = container.read(accountManagerProvider).accounts;
  if (accounts.isEmpty) {
    // sessions restore は完了したが有効アカウントなし（全アカウントが
    // ログアウト済み、または初回起動後にプッシュ通知だけ残っていた stale
    // タップ等）。ここで pendingInitialTabProvider を設定して go('/home')
    // を呼ぶと auth redirect で /server に飛ばされた後も pendingTab が
    // 残留し、次回のログイン後に意図せず通知タブが開かれてしまう。
    _logDev('capsicum: notification: routing dropped — no active accounts');
    return;
  }

  final matched = accountString == null
      ? null
      : _findAccountByString(accounts, accountString);

  // 宛先のアカウントが、起動の締切（#1294）で「遅いだけ」なのにオフライン扱いに
  // なっている間は待つ (#1304)。待たずに進むと、今のアカウントの通知が開く。
  // ⚠ 待つのは [notificationRecoveryWait] まで（実時間・#1332）。戻らなければ
  // 従来どおり今のアカウント。⚠ フレームの数で待つと、描画が止まっている間は
  // 進まず、ずっと後で戻った時点で開いていた画面を置き換えた。
  if (matched == null &&
      accountString != null &&
      notificationTargetIsRecovering(
        container.read(accountManagerProvider).offlineAccounts,
        accountString,
      ) &&
      notificationRecoveryStillWaiting(route.recoveryElapsed())) {
    _rescheduleNotificationRoute(accountString, attempt, route);
    return;
  }

  // デッキで使っているときは、タブ UI へ行かずデッキの通知カラムへ送る (#1295・
  // 2026-10-18 pooza 判断)。⚠ アカウントは切り替えない —— デッキでは、現在の
  // アカウントが変わると前後 2 アカウントのカラムが組み替わり読み直しになる
  // （決定済み事項 8）。カラムは宛先のアカウントのものを使うので、切り替える
  // 必要が無い。
  if (notificationTapGoesToDeck(
    deckOpen: container.read(mountedDeckCountProvider) > 0,
    startupPending: container.read(deckStartupPendingProvider),
    lastMode: readLastViewMode(),
    hasColumns: container.read(deckColumnsProvider).isNotEmpty,
  )) {
    final target =
        matched?.key ?? container.read(accountManagerProvider).current?.key;
    if (target != null) {
      container.read(pendingDeckNotificationsProvider.notifier).state = target;
      // デッキが開いていればそこで受ける。起動の途中なら、HomeScreen が
      // デッキを開き（pendingInitialTab を立てていないので）、開いた
      // DeckScreen が受ける。HomeScreen がデッキで始めなかったときは、
      // HomeScreen がタブ表示へ振り替える (#1304)。
      if (!container.read(deckStartupPendingProvider)) {
        _releaseUnreceivedDeckNotification(target);
      }
      return;
    }
  }

  if (matched != null) {
    container.read(accountManagerProvider.notifier).switchAccount(matched);
  }

  // pendingInitialTabProvider は常に立てる。HomeScreen が mount 済みなら
  // rebuild で拾われ、/splash や /eula 経由の導線では遷移完了後の
  // HomeScreen build 時に拾われる。
  container.read(pendingInitialTabProvider.notifier).state =
      const NotificationsTab();

  // 現在 /splash や /eula にいる場合、go('/home') すると EULA 承認チェック
  // や splash の通常導線を飛ばしてしまう。これらのフローは自前で /home に
  // 到達するので、通知ルーティング側で navigate せず pendingTab の設定だけ
  // に留める（後から到達した HomeScreen が pendingTab を拾う）。
  final router = GoRouter.of(context);
  final currentLocation = router.state.matchedLocation;
  if (currentLocation != '/home' &&
      currentLocation != '/splash' &&
      currentLocation != '/eula') {
    router.go('/home');
  }
}

/// デッキが開いている前提で立てた通知のタップを、デッキが受けなかったら
/// タブ表示へ振り替える (#1304)。
///
/// ⚠ 開いているデッキの数は、デッキを閉じたフレームの**後で**減る
/// （`mountedDeckCountProvider` の doc）。閉じた直後の 1 フレームにタップすると、
/// もう居ないデッキ宛てに立ってしまう。デッキが居れば、印は次のフレームの後で
/// 受けて下ろされる（`DeckScreen` の listen）ので、2 フレーム待ってまだ [target] の
/// 印が残り、デッキも数えられていなければ、受け手は居ない。
void _releaseUnreceivedDeckNotification(AccountKey target) {
  WidgetsBinding.instance.addPostFrameCallback((_) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final context = rootNavigatorKey.currentContext;
      if (context == null) return;
      final container = ProviderScope.containerOf(context);
      if (container.read(pendingDeckNotificationsProvider) != target) return;
      if (container.read(mountedDeckCountProvider) > 0) return;
      if (!releasePendingDeckNotification(container.read)) return;
      final router = GoRouter.of(context);
      final location = router.state.matchedLocation;
      if (location != '/home' && location != '/splash' && location != '/eula') {
        router.go('/home');
      }
    });
    // 次のフレームを確実に起こす（タップの直後は描画が止まっていることがある）。
    WidgetsBinding.instance.scheduleFrame();
  });
  WidgetsBinding.instance.scheduleFrame();
}

/// [_routeToNotificationsTab] の再スケジュール。フレームの数か実時間の上限を
/// 超えたら諦める（[notificationRouteExpired]・#1332）。
void _rescheduleNotificationRoute(
  String? accountString,
  int attempt,
  NotificationRouteTicket route,
) {
  // 後のタップに置き換わった経路は、諦めた記録も残さず黙って捨てる。
  if (!route.isCurrent) return;
  if (notificationRouteExpired(attempt: attempt, elapsed: route.elapsed)) {
    _giveUpNotificationRoute(accountString, attempt, route);
    return;
  }
  WidgetsBinding.instance.addPostFrameCallback(
    (_) => _routeToNotificationsTab(
      accountString,
      attempt: attempt + 1,
      ticket: route,
    ),
  );
  // ⚠ フレームを自分で起こす（#1340）。post-frame の予約だけでは、画面に動きが
  // 無いと次のフレームが来ず、判定が進まない。上限（[notificationRouteExpired]）
  // があるので回り続けはしない。
  WidgetsBinding.instance.scheduleFrame();
}

/// 通知タップの経路を諦める（上限を超えた）。
void _giveUpNotificationRoute(
  String? accountString,
  int attempt,
  NotificationRouteTicket route,
) {
  _logDev(
    'capsicum: notification: routing gave up after $attempt frames '
    '/ ${route.elapsed.inSeconds}s',
  );
  // 60 秒空振りは UX バグ (タップで該当画面に遷移しない) だが debugPrint
  // のみで Sentry に上がらず発生頻度・条件が掴めなかった (#513)。
  // payload (= username@host) は #500 の方針に揃えて host + user_hash の
  // 2 タグに分離し、生 username を Sentry に出さない。
  Sentry.captureMessage(
    'notification.routing.gave_up',
    level: SentryLevel.warning,
    withScope: (scope) {
      if (accountString == null) {
        scope.setTag('payload', '<null>');
      } else {
        final atIdx = accountString.indexOf('@');
        if (atIdx > 0 && atIdx < accountString.length - 1) {
          final username = accountString.substring(0, atIdx);
          final host = accountString.substring(atIdx + 1);
          scope.setTag('payload.host', host);
          scope.setTag('payload.user_hash', hashForSentryTag(username));
        } else {
          scope.setTag('payload', '<malformed>');
        }
      }
      scope.setTag('attempts', attempt.toString());
      scope.setTag('elapsed_s', route.elapsed.inSeconds.toString());
    },
  );
}

/// 通知から開く全画面（チャット・お知らせ・登録ステータス）を、いまの画面の上に
/// そのまま積めるか (#1295)。積めなければ先に `/home` へ揃える。
///
/// ⚠ **デッキ（`/deck`）の上にも積む。**デッキは `/home` の上に push した画面
/// なので、以前の「`/home` でなければ go('/home')」だとデッキを閉じてしまい、
/// 通知をタップするたびにタブ UI へ戻っていた（2026-10-18 pooza 判断:
/// カラムにならない行き先は、デッキの上に全画面で開く）。
bool _canPushOver(String location) =>
    location == '/home' || location == '/deck';

Account? _findAccountByString(List<Account> accounts, String accountString) {
  // 'username@host' 形式。capsicum-relay の sub['account'] と同じ。
  final idx = accountString.indexOf('@');
  if (idx <= 0) return null;
  final username = accountString.substring(0, idx);
  final host = accountString.substring(idx + 1);
  for (final a in accounts) {
    if (a.key.username == username && a.key.host == host) return a;
  }
  return null;
}

/// プッシュ通知の宛先アカウントに対応する「ブースト/リノート」ラベルを
/// 解決する。モロヘイヤの `reblog_label` (例: キュアスタ！の "リキュア！")
/// がある場合それを優先し、なければ adapter 種別で分岐する。
///
/// ⚠ 決め方の正本は [reblogLabelFor] (#1035-E1)。ここが持つのは「payload の
/// アカウント文字列から [Account] を引く」ぶんだけ。
String _resolveReblogLabelForAccount(String accountString) =>
    reblogLabelFor(_lookupAccount(accountString));

/// プッシュ通知の宛先アカウントに対応する「投稿」ラベルを解決する。
String _resolvePostLabelForAccount(String accountString) =>
    postLabelFor(_lookupAccount(accountString));

/// 複数のアカウントでログインしているか (#1407)。フォアグラウンドではコンテナから
/// 直に読む。コンテナが未確立なら、バックグラウンドと同じく写しを読む。
FutureOr<bool> _resolveMultiAccountForPush() {
  final context = rootNavigatorKey.currentContext;
  if (context == null) return NotificationLabelCache.readMultiAccount();
  return isMultiAccountForPush(
    ProviderScope.containerOf(context).read(accountManagerProvider),
  );
}

/// Riverpod コンテナから accountManagerProvider を読んで該当アカウントを返す。
/// コンテナが未確立（ごく初期）の場合は null。
Account? _lookupAccount(String accountString) {
  final context = rootNavigatorKey.currentContext;
  if (context == null) return null;
  final container = ProviderScope.containerOf(context);
  final accounts = container.read(accountManagerProvider).accounts;
  return _findAccountByString(accounts, accountString);
}

/// Shared text received via share intent, waiting to be consumed after login.
String? pendingSharedText;

/// Completes when the share intent check is done.
late final Future<void> shareIntentReady;

/// Completes when Firebase / FCM initialization is done (Android only).
late final Future<void> firebaseReady;

/// FCM onMessageOpenedApp / getInitialMessage の二重発火を抑止する。
/// 端末・ディストリビューションによっては terminated から復帰した場合に
/// 両方が同じ RemoteMessage を配信することがあるため、messageId で dedup。
String? _lastFcmMessageId;

void _handleFcmMessage(RemoteMessage message) {
  final messageId = message.messageId;
  if (messageId != null && messageId == _lastFcmMessageId) {
    _logDev('capsicum: FCM message dedup hit: $messageId');
    return;
  }
  _lastFcmMessageId = messageId;
  _routeToNotificationsTab(message.data['account'] as String?);
}

/// FCM バックグラウンド / キル状態メッセージ用のトップレベルハンドラ。
///
/// firebase_messaging は data-only メッセージ到着時にこの関数を
/// **別 isolate** で呼び出す。その isolate には main() の実行結果が
/// 残っていないため、Firebase / プラグインレジストリ / 通知プラグインの
/// 初期化をここでもう一度行う必要がある。
///
/// リレーは `notification` ブロックを落として data-only で送る設計に
/// したので、Android バックグラウンド / キル状態でもこのハンドラが発火し、
/// [PushMessageDispatcher.dispatch] で RFC 8291 復号 → ローカル通知表示が
/// 走る。fallback として復号失敗時は従来の「${account} に通知があります」
/// 表示に落とすのは foreground 経路と同じ。
///
/// ラベル（ブースト/リノート/リキュア！・投稿）解決は providers が生きて
/// いないため [NotificationLabelCache]（shared_preferences 永続キャッシュ）
/// から読み取る。未保存アカウント向けには汎用ラベルに落ちる。
@pragma('vm:entry-point')
Future<void> _firebaseBackgroundMessageHandler(RemoteMessage message) async {
  try {
    await Firebase.initializeApp();
    // タップハンドラはフォアグラウンド側の登録が生きる（OS が通知をタップ
    // された際に app を起動し、main() 経由で再登録される）ため、ここでは
    // no-op を渡してプラグインの初期化だけ成立させる。
    await notificationSubsystem.initialize(onTap: (_) {});
    await PushMessageDispatcher.dispatch(
      message,
      reblogLabelResolver: NotificationLabelCache.readReblog,
      postLabelResolver: NotificationLabelCache.readPost,
      multiAccountResolver: NotificationLabelCache.readMultiAccount,
    );
  } catch (e, st) {
    // Sentry はバックグラウンド isolate では init されていないため、
    // ここでは debugPrint のみ。致命的でも UI を落とさない。
    // 復号失敗等は dispatcher 内で個別記録されているが、ここに落ちる
    // 例外（Firebase init・notification plugin 初期化失敗等）は
    // bg_handler.failed として永続化し、次回 main app 起動時に
    // Sentry へ吸い上げる (#366)。
    //
    // 例外コンテキスト (#551): host + e.runtimeType + 安全な toString を
    // recorder に乗せ、後段の bg_handler.failed イベントを #436 と同じ
    // 二次分類で切り分け可能にする。DioException 等が client_secret
    // を含む URL を toString に持ちうるため scrubException 経由で詰め替え。
    final scrubbed = scrubException(e);
    _logDev('capsicum: push.background: handler failed: $scrubbed');
    _logDevStack(st);
    final scrubbedText = scrubbed.toString();
    final truncated = scrubbedText.length > 200
        ? '${scrubbedText.substring(0, 200)}…'
        : scrubbedText;
    await PushFailureRecorder.record(
      PushFailureRecorder.codeHandlerFailed,
      host: _hostFromBackgroundMessage(message),
      decryptError: '${scrubbed.runtimeType}: $truncated',
    );
  }
}

/// FCM `RemoteMessage` の `data['account']` (`user@host`) から host のみ抽出。
/// bg_handler の観測タグ (push.host) と一致させるのに使う。
String? _hostFromBackgroundMessage(RemoteMessage message) {
  final account = message.data['account'] as String?;
  if (account == null) return null;
  final idx = account.indexOf('@');
  if (idx <= 0 || idx >= account.length - 1) return null;
  return account.substring(idx + 1);
}

Future<void> _initFirebase() async {
  if (!Platform.isAndroid) return;
  try {
    _logDev('capsicum: Firebase.initializeApp starting');
    await Firebase.initializeApp();
    _logDev('capsicum: Firebase.initializeApp done, starting FCM');
    await FcmService.initialize();
    _logDev('capsicum: FCM init done');

    // Android: FCM の system-tray 通知タップは flutter_local_notifications の
    // onTap を経由しない（OS が直接表示するため）。
    // onMessageOpenedApp は background / foreground 状態でのタップ、
    // getInitialMessage は terminated 状態からの cold start タップを拾う。
    FirebaseMessaging.onMessageOpenedApp.listen(_handleFcmMessage);
    final initial = await FirebaseMessaging.instance.getInitialMessage();
    if (initial != null) {
      _handleFcmMessage(initial);
    }

    // フォアグラウンド配信: relay は data-only で送るため、OS による自動表示
    // は一切起きない。復号してローカル通知を出す (#336 Phase 2)。
    // バックグラウンド / キル時は main() 頭で登録した
    // [_firebaseBackgroundMessageHandler] 側で処理する (#336 Phase 3)。
    FirebaseMessaging.onMessage.listen((message) {
      _logDev(
        'capsicum: push.onMessage fired: data keys=${message.data.keys.toList()}',
      );
      unawaited(
        PushMessageDispatcher.dispatch(
          message,
          reblogLabelResolver: _resolveReblogLabelForAccount,
          postLabelResolver: _resolvePostLabelForAccount,
          multiAccountResolver: _resolveMultiAccountForPush,
        ),
      );
    });
    _logDev('capsicum: push.onMessage listener registered');
  } catch (e, st) {
    _logDevException('capsicum: Firebase initialization failed', e);
    Sentry.captureException(
      scrubException(e),
      stackTrace: st,
      withScope: (scope) {
        scope.setTag('service', 'firebase_init');
      },
    );
  }
}

Future<void> _consumeSharedText() async {
  final text = await ShareIntentService.consumeSharedText();
  if (text != null && text.isNotEmpty) {
    pendingSharedText = text;
  }
}

class CapsicumApp extends ConsumerStatefulWidget {
  const CapsicumApp({super.key});

  @override
  ConsumerState<CapsicumApp> createState() => _CapsicumAppState();
}

class _CapsicumAppState extends ConsumerState<CapsicumApp>
    with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // 間が空いてから投稿するときの確認 (#1306)。
    postAccountIdleTracker.start();
    // desktop 3 OS のみ、WebSocket 通知ストリーミング → OS ローカル通知の
    // ディスパッチャを常駐起動する (#569 / #675)。read で provider を alive に
    // して accountManagerProvider の listen（全ログイン垢の並列購読）を維持する。
    if (isDesktop) {
      ref.read(desktopNotificationDispatcherProvider);
      // 常駐モード (#752): window / tray リスナーを張り、保存済みの設定値を
      // 適用する。値変化は build() の ref.listen で追従する。有効化は
      // Windows（v1.40）+ macOS メニューバー + Linux トレイ（#757）。Linux は
      // トレイ非対応 DE（拡張なしの GNOME 等）では close 時に hide でなく最小化へ
      // フォールバックしてウィンドウ迷子を防ぐ（ResidentModeService 参照）。
      // モバイル等の未サポート OS では isSupported が false で何も触らない。
      if (ResidentModeService.isSupported) {
        ResidentModeService.instance.attach();
        ResidentModeService.instance.setEnabled(ref.read(residentModeProvider));
      }
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  /// 直前に breadcrumb へ記録した lifecycle の状態名（#1199）。
  String? _lastLifecycleBreadcrumb;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // macOS の App Hang（CAPSICUM-5V / 5W → #1199）が「表示が落ちている間に
    // 出たのか」を切り分けるための観測。エンジン側は表示の構成変更で
    // `CVDisplayLinkStop` をメインスレッドで同期に呼ぶため、hidden / paused と
    // ハングが並ぶなら upstream 側、並ばないなら capsicum 側を疑う。
    // ⚠ 状態名だけ。PII は載せない。間引きの規約は
    // [shouldRecordLifecycleBreadcrumb] 側に置いてある。
    if (shouldRecordLifecycleBreadcrumb(_lastLifecycleBreadcrumb, state.name)) {
      _lastLifecycleBreadcrumb = state.name;
      Sentry.addBreadcrumb(
        Breadcrumb(
          category: 'app.lifecycle',
          message: state.name,
          level: SentryLevel.info,
        ),
      );
    }
    if (state == AppLifecycleState.resumed) {
      _checkSharedText();
    }
  }

  Future<void> _checkSharedText() async {
    final text = await ShareIntentService.consumeSharedText();
    if (text != null && text.isNotEmpty) {
      _navigateToCompose(text);
    }
  }

  void _navigateToCompose(String sharedText) {
    final context = rootNavigatorKey.currentContext;
    if (context == null) return;
    final router = GoRouter.of(context);
    final extra = {'sharedText': sharedText};
    // アカウントが 2 つ以上なら、投稿フォームの前に選ばせる (#1348)。
    final destination = shareDestination(
      ref.read(accountManagerProvider).accounts.length,
    );
    // ⚠ ホームとデッキの上には積む。`go` で置き換えると、デッキを開いていた
    // ときに /deck ごと消え、投稿の後もタブ表示に落ちる (#1319)。積んでおけば
    // 投稿フォームは閉じる先を持つので、投稿の後はデッキへ戻る。判定は
    // 通知タップの経路と同じ [_canPushOver]。
    if (_canPushOver(router.state.matchedLocation)) {
      router.push(destination, extra: extra);
    } else {
      router.go(destination, extra: extra);
    }
  }

  @override
  Widget build(BuildContext context) {
    // 常駐モード (#752) の設定変化を service に反映する。desktop のみ意味を持つ
    // が、provider は全プラットフォームに存在するので listen 自体は無害。
    ref.listen<bool>(residentModeProvider, (_, next) {
      ResidentModeService.instance.setEnabled(next);
    });
    // ログイン時起動 (#751) の設定変化を OS に反映する。OS 側はトグル時のみ
    // 変更すればよく、起動毎の再適用は不要なため initial apply はしない。
    ref.listen<bool>(launchAtLoginProvider, (_, next) {
      LaunchAtLoginService.setEnabled(next);
    });

    final router = ref.watch(routerProvider);
    final seedColor = ref.watch(themeSeedColorProvider);
    final themeMode = ref.watch(themeModeProvider);
    final darkVariant = ref.watch(darkSurfaceVariantProvider);
    final darkSurface = darkSurfaceColor(darkVariant);
    final darkTextVariant = ref.watch(darkTextColorProvider);
    final darkText = darkTextColor(darkTextVariant);

    // カラー絵文字フォールバック (#861)。Linux は数字幅を守る極小フォントを
    // 前段に挟んで数字幅とカラー絵文字を両立させる (#871・既定 ON)。案D が
    // 効かない環境向けの保険として、トグル OFF で fallback 自体を外し #861
    // 以前 (数字は正しいがモノクロ) へ戻せる (#869)。他 OS は横取りが起きない
    // ため常時カラー絵文字のみ。
    final List<String>? fontFamilyFallback;
    if (colorEmojiFallbackConfigurable) {
      fontFamilyFallback = ref.watch(colorEmojiFallbackProvider)
          ? const [_latinReclaimFamily, _colorEmojiFamily]
          : null;
    } else {
      fontFamilyFallback = const [_colorEmojiFamily];
    }

    var darkScheme = ColorScheme.fromSeed(
      seedColor: seedColor,
      brightness: Brightness.dark,
    );
    if (darkSurface != null) {
      darkScheme = darkScheme.copyWith(
        surface: darkSurface,
        surfaceContainer: darkSurface,
        surfaceContainerLow: darkSurface,
        surfaceContainerLowest: darkSurface,
        surfaceContainerHigh: Color.lerp(darkSurface, Colors.white, 0.05)!,
        surfaceContainerHighest: Color.lerp(darkSurface, Colors.white, 0.08)!,
      );
    }
    if (darkText != null) {
      darkScheme = darkScheme.copyWith(
        onSurface: darkText,
        onSurfaceVariant: Color.lerp(darkText, Colors.grey, 0.3)!,
      );
    }

    return MaterialApp.router(
      debugShowCheckedModeBanner: false,
      title: AppConstants.appName,
      locale: const Locale('ja'),
      supportedLocales: const [Locale('ja')],
      localizationsDelegates: const [
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: seedColor),
        useMaterial3: true,
        snackBarTheme: _snackBarTheme,
        fontFamilyFallback: fontFamilyFallback,
      ),
      darkTheme: ThemeData(
        colorScheme: darkScheme,
        useMaterial3: true,
        snackBarTheme: _snackBarTheme,
        fontFamilyFallback: fontFamilyFallback,
      ),
      themeMode: themeMode,
      builder: (context, child) {
        final fontScale = ref.watch(fontScaleProvider);
        // ウィンドウを前面に出すためのクリックで、投稿やカラムを開かない
        // (#1366)。タブ UI・デッキ UI の両方に効かせるため、一番外に置く。
        return ActivationClickGuard(
          enabled: isDesktop,
          child: MediaQuery(
            data: MediaQuery.of(
              context,
            ).copyWith(textScaler: TextScaler.linear(fontScale)),
            // 動く画像を動かすか (#1427)。`AnimatedImageGate` が読む。
            child: ImageAnimationScope(
              animate: ref.watch(imagesAnimateProvider),
              child: child!,
            ),
          ),
        );
      },
      routerConfig: router,
    );
  }
}
