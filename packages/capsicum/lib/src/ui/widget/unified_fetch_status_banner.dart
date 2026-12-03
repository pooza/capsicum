import 'package:flutter/material.dart';

/// 全アカウントから引く一覧の取得状況 (#862 B / #1419)。一覧の最上部に置き、
/// 返ってきた順に出している間の「まだ来ていないもの」と「取得に失敗したもの」を
/// 出す。どちらも無ければ何も描画しない（畳まれる）。
///
/// 「すべての通知」と「すべてのお知らせ」で同じものを使う。
class UnifiedFetchStatusBanner extends StatelessWidget {
  const UnifiedFetchStatusBanner({
    super.key,
    required this.totalCount,
    required this.settledCount,
    required this.pendingNames,
    required this.failedNames,
  });

  /// 分母（対象のアカウントの数）。
  final int totalCount;

  /// 返ってきた数（成功 + 失敗）。
  final int settledCount;

  /// まだ返ってきていないものの表示名。
  final List<String> pendingNames;

  /// 取得に失敗したものの表示名。
  final List<String> failedNames;

  @override
  Widget build(BuildContext context) {
    final hasPending = pendingNames.isNotEmpty;
    final hasFailed = failedNames.isNotEmpty;
    if (!hasPending && !hasFailed) return const SizedBox.shrink();

    final theme = Theme.of(context);
    final rows = <Widget>[];

    if (hasPending) {
      rows.add(
        Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            const SizedBox(
              width: 14,
              height: 14,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                '$totalCount 件中 $settledCount 件を取得しました'
                ' · ${pendingNames.join(', ')} を待っています',
                style: theme.textTheme.bodySmall,
              ),
            ),
          ],
        ),
      );
    }

    if (hasFailed) {
      if (hasPending) rows.add(const SizedBox(height: 6));
      rows.add(
        Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Icon(Icons.error_outline, size: 14, color: theme.colorScheme.error),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                '${failedNames.join(', ')} は取得に失敗しました',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.error,
                ),
              ),
            ),
          ],
        ),
      );
    }

    return Container(
      width: double.infinity,
      color: theme.colorScheme.surfaceContainerHighest,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: rows,
      ),
    );
  }
}
