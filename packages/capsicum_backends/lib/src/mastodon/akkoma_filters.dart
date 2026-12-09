import 'package:capsicum_core/capsicum_core.dart';

/// Akkoma のフィルター 1 つ（v1 の `/api/v1/filters`・#1444）。
///
/// ⚠⚠ **Akkoma は v1 しか持たず、サーバーは当てない。**投稿に `filtered` を返さず、
/// クライアントが本文と照らす前提（Mastodon 3.x 以前の v1 と同じ）。capsicum は
/// v2 の `filtered` だけを見ていたので、**作ってあるフィルターが黙って効いて
/// いなかった。**
///
/// ⚠ 読み込んで当てるだけ。作る・変える・消すは #1445（on-hold）。
class AkkomaV1Filter {
  final String phrase;
  final Set<FilterContext> contexts;
  final bool wholeWord;

  /// サーバーが投稿ごと落とす（Mastodon の irreversible）。⚠ Akkoma が落とすのは
  /// ホームと通知だけなので、ほかの画面では capsicum が隠す。
  final bool irreversible;
  final DateTime? expiresAt;

  const AkkomaV1Filter({
    required this.phrase,
    required this.contexts,
    this.wholeWord = false,
    this.irreversible = false,
    this.expiresAt,
  });

  bool isExpiredAt(DateTime now) =>
      expiresAt != null && !expiresAt!.isAfter(now);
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
  return AkkomaV1Filter(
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

/// 照らし合わせる文字列にする（タグを落とし、基本の文字参照を戻す）。
String akkomaFilterText(String html) => html
    .replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), '\n')
    .replaceAll(RegExp(r'</p>', caseSensitive: false), '\n')
    .replaceAll(RegExp(r'<[^>]*>'), '')
    .replaceAll('&lt;', '<')
    .replaceAll('&gt;', '>')
    .replaceAll('&quot;', '"')
    .replaceAll('&#39;', "'")
    .replaceAll('&apos;', "'")
    .replaceAll('&nbsp;', ' ')
    .replaceAll('&amp;', '&');

/// 本文・CW に当たったフィルター (#1444)。期限切れは当てない。
///
/// ⚠ 当たったら「警告」（タップで開ける）にする。⚠ `irreversible` は「隠す」
/// （サーバーが落とさなかった画面でも、利用者が「投稿ごと落とす」を選んだ語）。
List<FilterMatch> akkomaFilterMatches({
  required String content,
  String? spoilerText,
  required List<AkkomaV1Filter> filters,
  required DateTime now,
}) {
  if (filters.isEmpty) return const [];
  final text = [
    if (spoilerText != null && spoilerText.isNotEmpty) spoilerText,
    akkomaFilterText(content),
  ].join('\n');
  return [
    for (final filter in filters)
      if (!filter.isExpiredAt(now) &&
          akkomaFilterPattern(filter).hasMatch(text))
        FilterMatch(
          action: filter.irreversible ? FilterAction.hide : FilterAction.warn,
          title: filter.phrase,
          contexts: filter.contexts,
        ),
  ];
}
