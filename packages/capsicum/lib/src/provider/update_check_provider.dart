import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../service/store_update_checker.dart';
import '../service/update_checker.dart';
import 'preferences_provider.dart';

/// 「新しい版があります」を確かめられるビルドか (#641 / #1416)。
///
/// - 直配ビルド（Linux の AppImage）: GitHub Releases と比べる
/// - ストア版の Windows / Android: ストアそのものに聞く
/// - ストア版の iOS / macOS: iTunes の lookup でストアの版と比べる（#1417）
bool get updateCheckSupported =>
    kIsDirectChannelBuild || StoreUpdateChecker.isSupported;

/// 設定 ON のときだけ起動ごとに 1 回確かめ、新しい版があれば [UpdateInfo] を
/// 返す。`FutureProvider` なので結果はセッション中キャッシュされる
/// （⚠ 出す頻度は起動ごとに 1 回・2026-12-03 pooza・#1416）。
///
/// 確かめられないビルドや「確かめない」設定では `null` を即返し、通信もしない。
final updateCheckProvider = FutureProvider<UpdateInfo?>((ref) async {
  if (!updateCheckSupported) return null;
  if (!ref.watch(updateCheckEnabledProvider)) return null;
  if (kIsDirectChannelBuild) return UpdateChecker.check();
  return StoreUpdateChecker.check();
});
