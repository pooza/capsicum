import 'dart:async';

import 'package:capsicum_core/capsicum_core.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'account_manager_provider.dart';

/// 年間まとめ（Wrapstodon）の年 (#1467)。
///
/// ⚠ **端末の時計の地域時刻ではなく UTC の年。**サーバーの期間（12/10〜31）も
/// UTC で切っている。期間の内外の判定はサーバーに任せ、ここでは年だけ決める。
///
/// ⚠⚠ **1 月（UTC）は前の年。**年が明けると今年のまとめは作られていない
/// （`ineligible`）ので、今年で引くと 12 月に作ったまとめへ辿れず、「年間まとめ」
/// の通知のタップも失敗する（v2.18 のリリース前レビュー）。前の年のまとめは
/// 作成済みなら `available` のまま引ける（`AnnualReport#state`）。2 月からは
/// 出さない（作っていなければ 1 月も `ineligible` で出ない）。
int annualReportYear([DateTime? now]) {
  final utc = (now ?? DateTime.now()).toUtc();
  return utc.month == 1 ? utc.year - 1 : utc.year;
}

/// 状態を引き直す間隔。⚠ 起動しっぱなしの端末（デスクトップ）でも、期間が
/// 始まれば項目が出るようにするため（12/10 より前に引いた `ineligible` を
/// 持ち続けない）。
const annualReportStateTtl = Duration(hours: 6);

/// 引けなかったとき（通信の失敗）に引き直すまでの間隔。
const annualReportStateRetry = Duration(minutes: 10);

/// [AnnualReportState] をアカウント（ストレージキー）ごとに引く (#1467)。
///
/// ドロワーとメニューバーの「Wrapstodon」の項目の出し分けに使う。⚠ **null と
/// [AnnualReportState.ineligible] はどちらも「出さない」。**口が無いサーバー
/// （古い Mastodon・Misskey・Akkoma）と通信の失敗も null になる。
///
/// ⚠ ドロワーを開くたびには引かない（期間外の 11 か月も毎回 1 往復になる）。
/// [annualReportStateTtl] ごとに引き直す。
final annualReportStateProvider =
    FutureProvider.family<AnnualReportState?, String>((ref, storageKey) async {
      final account = ref
          .read(accountManagerProvider)
          .accounts
          .where((a) => a.key.toStorageKey() == storageKey)
          .firstOrNull;
      final adapter = account?.adapter;
      if (adapter is! AnnualReportSupport) return null;
      final support = adapter as AnnualReportSupport;

      var ttl = annualReportStateTtl;
      AnnualReportState? state;
      try {
        state = await support.getAnnualReportState(annualReportYear());
      } catch (_) {
        // 項目を出すかどうかの問い合わせなので、記録はしない（押したときの
        // 失敗は開く側が記録する）。
        ttl = annualReportStateRetry;
      }
      final timer = Timer(ttl, ref.invalidateSelf);
      ref.onDispose(timer.cancel);
      return state;
    });

/// 「Wrapstodon」の項目を出すか。
bool annualReportVisible(AnnualReportState? state) =>
    state != null && state != AnnualReportState.ineligible;
