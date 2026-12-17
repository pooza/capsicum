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
