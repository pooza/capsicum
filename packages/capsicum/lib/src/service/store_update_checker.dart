import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:sentry_flutter/sentry_flutter.dart';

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
/// ⚠ iOS / macOS（App Store）は公式の手段が無いので #1417 で別に扱う。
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

  /// この端末のビルドで確かめられるか。
  static bool get isSupported => _isWindows || _isAndroid;

  static Future<UpdateInfo?> check() async {
    try {
      if (_isWindows) {
        return await _ask(_windowsChannel) ? windowsNotice : null;
      }
      if (_isAndroid) {
        return await _ask(_androidChannel) ? androidNotice : null;
      }
    } catch (e) {
      debugPrint('capsicum: store update check failed: ${e.runtimeType}');
    }
    return null;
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
