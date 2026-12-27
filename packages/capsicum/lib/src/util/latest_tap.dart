/// 同じ対象への操作が重なったとき、最後に押した分を見分ける (#1461)。
///
/// ⚠ 素早く 2 回押すと、先に押した分の取り直しが後から着いて、後に押した分の
/// 値を上書きする。巻き戻し・取り直しは最後に押した分だけが行う
/// （お知らせのリアクション・68a1aca9 と同じ形）。
///
/// ```dart
/// final isLatest = _taps.begin(id);
/// await send();
/// if (isLatest()) refetch();
/// ```
class LatestTapTracker<K> {
  final _taps = <K, int>{};

  /// [key] への操作を 1 回始める。返す関数は、その後に同じ [key] への操作が
  /// 始まっていなければ true。
  bool Function() begin(K key) {
    final tap = (_taps[key] ?? 0) + 1;
    _taps[key] = tap;
    return () => _taps[key] == tap;
  }
}

/// 同じ対象の取り直しが重なったとき、古い応答で新しい応答を上書きしない (#1472)。
///
/// ⚠ [LatestTapTracker] との違いは、**最後の取り直しが失敗しても表示が残る**こと。
/// あちらは「最後の 1 回だけ」を通すので、最後の取り直しが失敗すると、先に届いて
/// いた正しい応答まで捨てたままになる。こちらは「もう反映した分より古いもの」だけを
/// 捨てる。
///
/// ```dart
/// final canApply = _order.begin(id);
/// final post = await fetch(id);
/// if (canApply()) apply(post);
/// ```
class ResponseOrder<K> {
  final _begun = <K, int>{};
  final _applied = <K, int>{};

  /// [key] の取り直しを 1 回始める。返す関数は、応答が届いたときに 1 度だけ呼ぶ。
  /// 自分より後に始めた取り直しがまだ反映されていなければ true を返し、反映した
  /// ものとして覚える。
  bool Function() begin(K key) {
    final order = (_begun[key] ?? 0) + 1;
    _begun[key] = order;
    return () {
      if ((_applied[key] ?? 0) > order) return false;
      _applied[key] = order;
      return true;
    };
  }
}
