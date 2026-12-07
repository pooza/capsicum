import 'dart:io';

import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_foundation/shared_preferences_foundation.dart';

import 'notification_label_cache.dart';

/// iOS / macOS では App Group（[NotificationLabelCache.appGroupId]）の、ほかの
/// 端末では既定の `SharedPreferencesAsync` を返す（#1438）。
///
/// NSE・ShareExtension と同じ保存先を読み書きするための口。以前は
/// `NotificationLabelCache` / `PushFailureRecorder` / `MastodonPushRefetch` が
/// 同じ実装を 1 つずつ持っていた。⚠ 保存先を変えるときはここだけを直す
/// （片方だけ変わると、NSE が書いた値をアプリが読めなくなる）。
SharedPreferencesAsync appGroupPreferences() => SharedPreferencesAsync(
  options: Platform.isIOS || Platform.isMacOS
      ? SharedPreferencesAsyncFoundationOptions(
          suiteName: NotificationLabelCache.appGroupId,
        )
      : const SharedPreferencesOptions(),
);
