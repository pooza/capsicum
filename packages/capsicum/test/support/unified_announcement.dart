import 'dart:async';

import 'package:capsicum/src/provider/unified_announcement_provider.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// 「すべてのお知らせ」の全員が返るまで待つ (#1419)。⚠ `build()` は「全員が待ち」で
/// すぐ返るので、`.future` では取得の済んだ状態にならない。⚠ 今の値が済んで
/// いればすぐ返る（作り直しを待たせたいときは、先に `pumpEventQueue` を流す）。
Future<UnifiedAnnouncementState> settle(ProviderContainer container) {
  final done = Completer<UnifiedAnnouncementState>();
  container.listen<AsyncValue<UnifiedAnnouncementState>>(
    unifiedAnnouncementProvider,
    (_, next) {
      if (done.isCompleted) return;
      switch (next) {
        case AsyncError(:final error, :final stackTrace):
          done.completeError(error, stackTrace);
        case AsyncData(:final value) when value.isComplete:
          done.complete(value);
        default:
      }
    },
    fireImmediately: true,
  );
  return done.future;
}
