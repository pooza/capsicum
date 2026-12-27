import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:sentry_flutter/sentry_flutter.dart';

import '../constants.dart';
import 'update_checker.dart';

/// ストア版で、ストアがこの端末に出せる新しい版があるかを見る (#1416)。
///
/// ストアの自動更新は、端末の設定・容量不足・従量制の回線などで止まることがあり、
/// 古い版のまま使い続けている人がいる。GitHub Releases と比べると、審査の待ちの
/// 間は「新しい版がある」のにストアに無い状態が出るので、**ストアそのものに聞く**。
///
/// - Windows: `StoreContext.GetAppAndOptionalStorePackageUpdatesAsync`
///   （runner の `capsicum/store_iap`・`windows_store_iap.cpp`）
/// - Android: Play の In-App Updates（`MainActivity.kt`）。⚠ 更新の流れ
///   （flexible / immediate）は使わず、ストアのページを開くだけ
///
/// ストア以外から入れた版・debug ビルドでは、ストアが取れず「無し」になる。
/// 失敗はどれも null（知らせを出さないだけ・起動の経路で騒がない）。⚠ Windows の
/// release ビルドの失敗だけは warning で残す（[reportWindowsFailure]・#1438）。
///
/// - iOS / macOS: Apple にはその端末に更新があるかを返す公式の手段が無いので、
///   iTunes の lookup API でストアに並んでいる版を引いて比べる（#1417・
///   [appleUpdateAvailable]）
class StoreUpdateChecker {
  StoreUpdateChecker._();

  static const _windowsChannel = MethodChannel('capsicum/store_iap');
  static const _androidChannel = MethodChannel(
    'net.shrieker.capsicum/store_update',
  );

  /// Microsoft Store の製品 ID。
  static const windowsProductId = '9NP2GR7M2W6P';

  /// Play のパッケージ名。
  static const androidPackage = 'net.shrieker.capsicum';

  /// ネイティブの上限（Windows は 10 秒）より長く待たない。
  static const _timeout = Duration(seconds: 15);

  /// テストで、どの端末として振る舞うかを差し替える。
  @visibleForTesting
  static TargetPlatform? platformOverride;

  static bool get _isWindows =>
      platformOverride == TargetPlatform.windows ||
      (platformOverride == null && !kIsWeb && Platform.isWindows);

  static bool get _isAndroid =>
      platformOverride == TargetPlatform.android ||
      (platformOverride == null && !kIsWeb && Platform.isAndroid);

  static bool get _isIOS =>
      platformOverride == TargetPlatform.iOS ||
      (platformOverride == null && !kIsWeb && Platform.isIOS);

  static bool get _isMacOS =>
      platformOverride == TargetPlatform.macOS ||
      (platformOverride == null && !kIsWeb && Platform.isMacOS);

  /// この端末のビルドで確かめられるか。
  static bool get isSupported => _isWindows || _isAndroid || _isIOS || _isMacOS;

  /// 設定の説明に出すストアの名前。確かめられないビルドでは null。
  static String? get storeName {
    if (_isWindows) return 'Microsoft Store';
    if (_isAndroid) return 'Google Play';
    if (_isMacOS) return 'Mac App Store';
    if (_isIOS) return 'App Store';
    return null;
  }

  /// 設定の「起動時に新しいバージョンを確認」の説明 (#1461)。
  ///
  /// ⚠ **文言はここだけに置く。**以前はモバイルの設定とデスクトップの設定に
  /// 同じ文が写されていて、[storeName] が null になる条件で「null に新しい
  /// バージョンが…」と出うる形だった。名前が無いときは「ストア」と言う。
  ///
  /// 直配のビルドは GitHub Releases を見る（#641・[direct] はテストで差し替える）。
  static String settingSubtitle({bool direct = kIsDirectChannelBuild}) => direct
      ? 'GitHub Releases の最新版を確認し、新しいバージョンがあれば通知します'
      : '${storeName ?? 'ストア'} に新しいバージョンがあれば通知します';

  static Future<UpdateInfo?> check() async {
    try {
      if (_isWindows) {
        return await _ask(_windowsChannel) ? windowsNotice : null;
      }
      if (_isAndroid) {
        return await _ask(_androidChannel) ? androidNotice : null;
      }
      if (_isIOS || _isMacOS) {
        // ⚠ debug ビルドでは聞かない。lookup は手元のビルドでも答えを返すので、
        // 開発中の古い版で毎回帯が出る。TestFlight は release なので聞く
        // （#1417 の確かめ方はそれを使う）。
        if (!isReleaseBuild()) return null;
        final mac = _isMacOS;
        final lookup = await appleLookup(mac: mac).timeout(_timeout);
        if (lookup == null) return null;
        final available = appleUpdateAvailable(
          lookup,
          currentVersion: await currentVersion(),
          osVersion: osVersion(),
          now: DateTime.now(),
        );
        if (!available) return null;
        return mac ? macNotice : iosNotice;
      }
    } catch (e) {
      debugPrint('capsicum: store update check failed: ${e.runtimeType}');
      if (_isWindows) reportWindowsDartFailure(e);
    }
    return null;
  }

  /// Windows で、ネイティブの答えが返る前に Dart 側で失敗したとき (#1461)。
  ///
  /// ネイティブ側の 10 秒が先に効くので、まず起きない。起きたら見えるように
  /// warning で残す（以前は `debugPrint` だけだった）。⚠ `MissingPluginException`
  /// （ネイティブが古い・口が無い）は送らない（黙って出さないのが仕様）。
  @visibleForTesting
  static void reportWindowsDartFailure(Object error) {
    if (!isReleaseBuild()) return;
    if (error is TimeoutException) {
      sendWarning('dart_timeout', 0);
    } else if (error is PlatformException) {
      sendWarning('platform_exception', 0);
    }
  }

  static Future<bool> _ask(MethodChannel channel) async {
    final result = await channel
        .invokeMapMethod<String, Object?>('checkAppUpdate')
        .timeout(_timeout);
    debugPrint(
      'capsicum: store update: stage=${result?['stage']} '
      'available=${result?['available']}',
    );
    if (_isWindows) reportWindowsFailure(result);
    return result?['available'] == true;
  }

  /// テストで差し替える。release ビルドか。
  @visibleForTesting
  static bool Function() isReleaseBuild = () => kReleaseMode;

  /// テストで差し替える。Sentry へ warning を送る。
  @visibleForTesting
  static void Function(String stage, int hresult) sendWarning = _sendWarning;

  /// Windows のストアの問い合わせが失敗したら、warning で残す（#1438）。
  ///
  /// ⚠ **送るのは release ビルドの `exception` / `timeout` だけ。**Windows は
  /// Microsoft Store 単独の配布なので、release ビルドはストアから入れた版で、
  /// 失敗は本物の失敗になる。`no_context`（ストアの文脈が無い）は debug や
  /// 手元の exe でいつも起きるので送らない。
  /// ⚠ Android は送らない。Play の無い端末やストア以外から入れた版で定常的に
  /// 失敗し、ノイズになる。
  @visibleForTesting
  static void reportWindowsFailure(Map<String, Object?>? result) {
    if (!isReleaseBuild()) return;
    final stage = result?['stage'];
    if (stage != 'exception' && stage != 'timeout') return;
    final hresult = result?['hresult'];
    sendWarning(stage! as String, hresult is int ? hresult : 0);
  }

  static void _sendWarning(String stage, int hresult) {
    unawaited(
      Sentry.captureMessage(
        'store_update.check_failed',
        level: SentryLevel.warning,
        withScope: (scope) {
          scope.setTag('store_update.stage', stage);
          scope.setTag(
            'store_update.hresult',
            '0x${hresult.toUnsigned(32).toRadixString(16).padLeft(8, '0')}',
          );
          scope.fingerprint = [
            'store_update.check_failed',
            stage,
            hresult.toString(),
          ];
        },
      ),
    );
  }

  /// App Store の app ID（iOS と macOS は Universal Purchase で同じレコード）。
  static const appleAppId = '6760206608';

  /// App Store / Mac App Store の bundle ID。
  static const appleBundleId = 'jp.co.b-shock.capsicum';

  /// 公開から、これだけ経つまで知らせない（#1417）。lookup の応答は公開の直後に
  /// 数時間ずれることがあり、ストアのページを開いても古い版しか無い、が起きる。
  static const appleSettleTime = Duration(hours: 24);

  /// テストで差し替える。lookup の 1 件目（無ければ null）。
  ///
  /// ⚠ macOS は `entity=desktopSoftware` を付けないと iOS の版が返る（同じ
  /// bundle ID・Universal Purchase）。⚠ `country=jp` を付ける（無いと米国の
  /// ストアを引き、日本でしか出していない版が見えない）。
  @visibleForTesting
  static Future<Map<String, dynamic>?> Function({required bool mac})
  appleLookup = _appleLookup;

  static Future<Map<String, dynamic>?> _appleLookup({required bool mac}) async {
    final dio = Dio(
      BaseOptions(
        connectTimeout: kNetworkConnectTimeout,
        receiveTimeout: kNetworkReceiveTimeout,
      ),
    );
    final response = await dio.getUri<Object?>(
      Uri.https('itunes.apple.com', '/lookup', {
        'bundleId': appleBundleId,
        'country': 'jp',
        if (mac) 'entity': 'desktopSoftware',
      }),
    );
    // ⚠ lookup は `text/javascript` で返すので、Dio が JSON に直さないことがある。
    final raw = response.data;
    final data = raw is String ? jsonDecode(raw) : raw;
    if (data is! Map) return null;
    final results = data['results'];
    if (results is! List || results.isEmpty) return null;
    final first = results.first;
    return first is Map<String, dynamic> ? first : null;
  }

  /// テストで差し替える。この版（`2.17.0` の形）。
  @visibleForTesting
  static Future<String> Function() currentVersion = () async =>
      (await PackageInfo.fromPlatform()).version;

  /// テストで差し替える。OS の版（`Version 18.1 (Build 22B83)` の形）。
  @visibleForTesting
  static String Function() osVersion = () => Platform.operatingSystemVersion;

  /// lookup の 1 件から、知らせを出すかを決める（#1417）。
  ///
  /// - ストアの版がこの版より新しい
  /// - 公開から [appleSettleTime] 経っている（日時が読めなければ出さない）
  /// - ストアの版の最低 OS をこの端末が満たす（満たさないと、ストアを開いても
  ///   更新できない）。⚠ どちらかの版が読めなければ、この条件では止めない
  ///
  /// ⚠ 段階的リリース（phased release）は使っていない（両 Fastfile とも既定の
  /// オフ）。使い始めたら、lookup が新しい版を返しても端末に配られていない
  /// 期間ができるので、ここを見直す。
  @visibleForTesting
  static bool appleUpdateAvailable(
    Map<String, dynamic> lookup, {
    required String currentVersion,
    required String osVersion,
    required DateTime now,
  }) {
    final version = lookup['version'];
    if (version is! String) return false;
    if (!UpdateChecker.isNewer(version, currentVersion)) return false;
    final released = switch (lookup['currentVersionReleaseDate']) {
      final String s => DateTime.tryParse(s),
      _ => null,
    };
    if (released == null) return false;
    if (now.toUtc().difference(released.toUtc()) < appleSettleTime) {
      return false;
    }
    final minimum = lookup['minimumOsVersion'];
    final os = RegExp(r'\d+(?:\.\d+)*').firstMatch(osVersion)?[0];
    if (minimum is String && os != null && UpdateChecker.isNewer(minimum, os)) {
      return false;
    }
    return true;
  }

  @visibleForTesting
  static final iosNotice = UpdateInfo(
    message: 'App Store に新しいバージョンがあります',
    actionLabel: 'ストアを開く',
    url: Uri.parse('https://apps.apple.com/jp/app/id$appleAppId'),
  );

  /// ⚠ `https://apps.apple.com` だとブラウザが開くので、Mac App Store を直に開く。
  @visibleForTesting
  static final macNotice = UpdateInfo(
    message: 'Mac App Store に新しいバージョンがあります',
    actionLabel: 'ストアを開く',
    url: Uri.parse('macappstore://apps.apple.com/app/id$appleAppId'),
  );

  /// 文面はストア名を入れる（2026-12-03 pooza）。版番号は出さない（Android の
  /// In-App Updates は versionCode しか返さない）。
  @visibleForTesting
  static final windowsNotice = UpdateInfo(
    message: 'Microsoft Store に新しいバージョンがあります',
    actionLabel: 'ストアを開く',
    url: Uri.parse('ms-windows-store://pdp/?productid=$windowsProductId'),
  );

  @visibleForTesting
  static final androidNotice = UpdateInfo(
    message: 'Google Play に新しいバージョンがあります',
    actionLabel: 'ストアを開く',
    url: Uri.parse(
      'https://play.google.com/store/apps/details?id=$androidPackage',
    ),
  );
}
