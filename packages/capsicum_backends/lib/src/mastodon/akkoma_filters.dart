import 'package:capsicum_core/capsicum_core.dart';
import 'package:html_unescape/html_unescape_small.dart';

/// Akkoma のフィルター 1 つ（v1 の `/api/v1/filters`・#1444）。
///
/// ⚠⚠ **Akkoma は v1 しか持たず、サーバーは当てない。**投稿に `filtered` を返さず、
/// クライアントが本文と照らす前提（Mastodon 3.x 以前の v1 と同じ）。capsicum は
/// v2 の `filtered` だけを見ていたので、**作ってあるフィルターが黙って効いて
/// いなかった。**
///
/// 作る・変える・消すは #1445（v1 の形のまま、編集の画面を絞って使う・[FilterShape.akkomaV1]）。
class AkkomaV1Filter {
  /// サーバー上の id（`"1"` のような文字列）。⚠ 単語フィルタ（[muteWord]）は
  /// null。
  final String? id;
  final String phrase;
  final Set<FilterContext> contexts;
  final bool wholeWord;

  /// サーバーが投稿ごと落とす（Mastodon の irreversible）。⚠ Akkoma が落とすのは
  /// ホームと通知だけなので、ほかの画面では capsicum が隠す。
  final bool irreversible;
  final DateTime? expiresAt;

  /// akkoma-fe の「単語フィルタ」（Web の設定の `muteWords`）から作ったものか
  /// (#1462)。⚠ v1 のフィルターとは照らし方が違う（[akkomaMuteWordPattern]・
  /// 画像の説明文も見る・適用先の区別なし）。
  final bool muteWord;

  const AkkomaV1Filter({
    this.id,
    required this.phrase,
    required this.contexts,
    this.wholeWord = false,
    this.irreversible = false,
    this.expiresAt,
    this.muteWord = false,
  });

  bool isExpiredAt(DateTime now) =>
      expiresAt != null && !expiresAt!.isAfter(now);
}

/// akkoma-fe の設定プロファイル（`GET /api/v1/akkoma/frontend_settings/
/// pleroma-fe/:profile` の応答）から、単語フィルタを読む (#1462)。
///
/// ⚠⚠ **API の約束が無い**（akkoma-fe の内部の状態をそのまま保存した形）。
/// `settings` はあるのに `muteWords` が配列でなければ、保存の形が変わった合図
/// として [AkkomaMuteWordsFormatException] を投げる (#1471)。それ以外の違いは空。
///
/// - `muteWords`: 文字列の配列（空白だけの語は捨てる）
/// - `hideFilteredStatuses` / `hideWordFilteredPosts`: どちらかが true なら
///   当たった投稿を落とす（akkoma-fe の `status.js` の `hideStatus` と同じ・
///   v2.18 のリリース前レビュー）。既定（false）は akkoma-fe と同じく畳んで、
///   開けるようにする
List<AkkomaV1Filter> parseAkkomaMuteWords(Object? json) {
  if (json is! Map<String, dynamic>) return const [];
  final settings = json['settings'];
  if (settings is! Map<String, dynamic>) return const [];
  final words = settings['muteWords'];
  if (words is! List) throw AkkomaMuteWordsFormatException(words.runtimeType);
  final hide =
      settings['hideFilteredStatuses'] == true ||
      settings['hideWordFilteredPosts'] == true;
  return [
    for (final word in words)
      if (word is String && word.trim().isNotEmpty)
        AkkomaV1Filter(
          phrase: word.trim(),
          contexts: FilterContext.values.toSet(),
          irreversible: hide,
          muteWord: true,
        ),
  ];
}

/// akkoma-fe の設定に、単語フィルタの配列が無かった (#1471)。⚠ 設定の中身は
/// 載せない（Sentry へ出る）。
class AkkomaMuteWordsFormatException implements Exception {
  const AkkomaMuteWordsFormatException(this.actual);

  /// `muteWords` の型（無ければ `Null`）。
  final Type actual;

  @override
  String toString() => 'AkkomaMuteWordsFormatException(muteWords: $actual)';
}

/// 単語フィルタの語を探す正規表現 (#1462)。akkoma-fe と同じく、部分一致・
/// 大文字小文字を区別しない。`/…/` の形は正規表現として読む。⚠ 正規表現として
/// 読めなければ、akkoma-fe（`config.js` の `parseMuteWords`）と同じく文字列として
/// 当てる（v2.18 のリリース前レビュー）。
///
/// ⚠ 投稿を変換するたびに呼ばれるので、語ごとに覚えておく。
RegExp? akkomaMuteWordPattern(String word) =>
    _muteWordPatterns.putIfAbsent(word, () => _compileMuteWord(word));

final _muteWordPatterns = <String, RegExp?>{};

RegExp? _compileMuteWord(String word) {
  if (word.length > 2 && word.startsWith('/') && word.endsWith('/')) {
    // ⚠ akkoma-fe は u フラグ無しで読む。`/foo\-bar/` のような式は u フラグありだと
    // 読めないので、無しでも読み直す (#1473)。
    for (final unicode in const [true, false]) {
      try {
        return RegExp(
          word.substring(1, word.length - 1),
          caseSensitive: false,
          unicode: unicode,
        );
      } on FormatException {
        // 両方だめなら文字列として当てる（下へ落ちる）。
      }
    }
  }
  return RegExp(RegExp.escape(word), caseSensitive: false, unicode: true);
}

/// `GET /api/v1/filters` の 1 件を読む。形が違えば null（読み捨てる）。
AkkomaV1Filter? parseAkkomaV1Filter(Object? json) {
  if (json is! Map<String, dynamic>) return null;
  final phrase = json['phrase'];
  if (phrase is! String || phrase.trim().isEmpty) return null;
  final contexts = <FilterContext>{
    for (final name in json['context'] as List<dynamic>? ?? const [])
      if (name is String) ?FilterContext.fromName(name),
  };
  if (contexts.isEmpty) return null;
  final expiresAt = json['expires_at'];
  final id = json['id'];
  return AkkomaV1Filter(
    id: id == null ? null : '$id',
    phrase: phrase,
    contexts: contexts,
    wholeWord: json['whole_word'] == true,
    irreversible: json['irreversible'] == true,
    expiresAt: expiresAt is String ? DateTime.tryParse(expiresAt) : null,
  );
}

final _asciiWordChar = RegExp(r'[A-Za-z0-9_]');

/// [filter] の語を探す正規表現。
///
/// ⚠ 単語単位（`whole_word`）は、**語の端が英数字のときだけ**境界を求める
/// （Mastodon の旧 Web の `regexFromFilters` と同じ）。日本語のように語の区切りが
/// 無い文字では、境界を求めると何にも当たらなくなる。
RegExp akkomaFilterPattern(AkkomaV1Filter filter) {
  final phrase = filter.phrase.trim();
  var pattern = RegExp.escape(phrase);
  if (filter.wholeWord) {
    if (_asciiWordChar.hasMatch(phrase[0])) {
      pattern = '(?<![\\p{L}\\p{N}_])$pattern';
    }
    if (_asciiWordChar.hasMatch(phrase[phrase.length - 1])) {
      pattern = '$pattern(?![\\p{L}\\p{N}_])';
    }
  }
  return RegExp(pattern, caseSensitive: false, unicode: true);
}

/// 照らし合わせる文字列にする（タグを落とし、文字参照を戻す）。
///
/// ⚠ 文字参照は `html_unescape` で戻す（アプリ側の `stripHtml` と同じ部品・
/// #1461）。以前は基本の 7 つだけを自前で戻していて、数値参照（`&#12354;`）を
/// 戻せなかった。⚠ `&nbsp;` は普通の空白にする（語の間の空白で当てるため）。
String akkomaFilterText(String html) => _unescape
    .convert(
      html
          .replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), '\n')
          .replaceAll(RegExp(r'</p>', caseSensitive: false), '\n')
          .replaceAll(RegExp(r'<[^>]*>'), ''),
    )
    .replaceAll(' ', ' ');

final _unescape = HtmlUnescape();

/// 本文・CW に当たったフィルター (#1444)。期限切れは当てない。
///
/// ⚠ 当たったら「警告」（タップで開ける）にする。⚠ `irreversible` は「隠す」
/// （サーバーが落とさなかった画面でも、利用者が「投稿ごと落とす」を選んだ語）。
///
/// 単語フィルタ（[AkkomaV1Filter.muteWord]・#1462）は、[descriptions]（画像の
/// 説明文）も照らし、適用先を問わず（`contexts: null`）、題を
/// 付けずに印（[FilterMatch.webMuteWord]）だけを返す（当たった語は見せない）。⚠ 単語フィルタはいくつ当たっても 1 件にまとめる。
List<FilterMatch> akkomaFilterMatches({
  required String content,
  String? spoilerText,
  Iterable<String> descriptions = const [],
  required List<AkkomaV1Filter> filters,
  required DateTime now,
}) {
  if (filters.isEmpty) return const [];
  final text = [
    if (spoilerText != null && spoilerText.isNotEmpty) spoilerText,
    akkomaFilterText(content),
  ].join('\n');
  final withDescriptions = [
    text,
    for (final d in descriptions)
      if (d.isNotEmpty) d,
  ].join('\n');
  FilterAction? muteWordAction;
  final matches = <FilterMatch>[];
  for (final filter in filters) {
    if (filter.muteWord) {
      if (muteWordAction == FilterAction.hide) continue;
      if (akkomaMuteWordPattern(filter.phrase)?.hasMatch(withDescriptions) ??
          false) {
        muteWordAction = filter.irreversible
            ? FilterAction.hide
            : FilterAction.warn;
      }
      continue;
    }
    if (!filter.isExpiredAt(now) &&
        akkomaFilterPattern(filter).hasMatch(text)) {
      matches.add(
        FilterMatch(
          action: filter.irreversible ? FilterAction.hide : FilterAction.warn,
          title: filter.phrase,
          contexts: filter.contexts,
        ),
      );
    }
  }
  return [
    ...matches,
    if (muteWordAction != null)
      FilterMatch(action: muteWordAction, webMuteWord: true),
  ];
}

/// v1 のフィルターを、編集の画面の形（[ServerFilter]）にする (#1445)。名前は語
/// そのもの、キーワードは 1 つ（id はフィルターの id）、`irreversible` は「隠す」。
ServerFilter akkomaFilterToServerFilter(AkkomaV1Filter filter) => ServerFilter(
  id: filter.id ?? '',
  title: filter.phrase,
  contexts: filter.contexts,
  action: filter.irreversible ? FilterAction.hide : FilterAction.warn,
  expiresAt: filter.expiresAt,
  keywords: [
    FilterKeyword(
      id: filter.id,
      keyword: filter.phrase,
      wholeWord: filter.wholeWord,
    ),
  ],
);

/// 編集の画面の中身を、v1 のフィルターの JSON にする (#1445)。
///
/// ⚠ **JSON で送る**（フォームの `context[]=` では、全部 null の応答になって
/// 作れなかった・2026-12-09 にステージングで実測）。⚠ 文脈の `account` は
/// Akkoma に無く 422 になるので送らない。⚠ 期限を変えない（[KeepFilterExpiry]）
/// ときは `expires_in` を送らない。
Map<String, dynamic> akkomaFilterBody(FilterDraft draft) {
  final keyword = draft.keywords.firstOrNull;
  return {
    'phrase': (keyword?.keyword ?? draft.title).trim(),
    'context': [
      for (final c in FilterShape.akkomaV1.contexts)
        if (draft.contexts.contains(c)) c.name,
    ],
    'whole_word': keyword?.wholeWord ?? false,
    'irreversible': draft.action == FilterAction.hide,
    ...switch (draft.expiry) {
      KeepFilterExpiry() => const <String, dynamic>{},
      NoFilterExpiry() => {'expires_in': null},
      FilterExpiresIn(:final duration) => {'expires_in': duration.inSeconds},
    },
  };
}
