import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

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
/// 失敗はどれも黙って null（知らせを出さないだけ・起動の経路で騒がない）。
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
    return result?['available'] == true;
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
