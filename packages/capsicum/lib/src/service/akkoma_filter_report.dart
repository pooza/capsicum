import 'package:capsicum_backends/capsicum_backends.dart';
import 'package:capsicum_core/capsicum_core.dart';
import 'package:sentry_flutter/sentry_flutter.dart';

import '../util/exception_scrub.dart';

/// この起動で、単語フィルタの形の違いを送ったか（1 回だけ送る）。
bool _formatReported = false;

/// Akkoma のフィルターの読み込みの失敗を記録する (#1471)。backends からは Sentry を
/// 呼べないので、復元したあと・保存したあとにここで拾う。[where] は呼んだ場所。
///
/// ⚠ 失敗しても投稿の表示は止めない。フィルターが効かない理由を後から追うため。
void reportAkkomaFilterErrors(BackendAdapter adapter, String where) {
  if (adapter is! MastodonAdapter) return;
  final filters = adapter.clientFiltersError;
  if (filters != null) {
    debugLogException('capsicum: $where: Akkoma filters failed', filters);
  }
  final muteWords = adapter.muteWordsError;
  if (muteWords == null) return;
  debugLogException('capsicum: $where: Akkoma mute words failed', muteWords);
  if (muteWords is! AkkomaMuteWordsFormatException || _formatReported) return;
  _formatReported = true;
  // akkoma-fe の設定の保存の形が変わった合図。
  Sentry.captureMessage(
    'Akkoma mute words: unexpected settings format',
    level: SentryLevel.warning,
    withScope: (scope) {
      scope.setTag('akkoma.mute_words_type', '${muteWords.actual}');
      scope.fingerprint = ['akkoma', 'mute_words_format'];
    },
  );
}
