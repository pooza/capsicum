/// 本文カウンタを、サーバーが数えるのと同じ規則へ寄せる (#1034)。
///
/// ## なぜ要るか
///
/// 上限値 (`maxPostLengthProvider`) はサーバー由来なのに、**数え方**が
/// [serverTextLength]（コードポイント）固定で、Mastodon と食い違っていた。
///
/// | | 数え方 |
/// | --- | --- |
/// | Mastodon | **書記素** + URL は一律 23 文字 + メンションはドメイン部を落とす + **CW も同じ枠** |
/// | Misskey | **コードポイント**（CW は別枠） |
///
/// ズレは URL で最大になる。100 文字の URL を 1 本貼ると capsicum は 100、
/// サーバーは 23 と数える —— **77 文字ぶん過大**。実況で URL を投げる使い方だと
/// 「カウンタが赤いのにサーバーは通る」が日常的に起きていた。
///
/// ⚠⚠ **CW は逆向き（危険側）にズレる。**Mastodon は
/// `spoiler_text + countable_text(text)` を**ひとつの枠**で数えるので、CW 付き
/// 3000 文字ちょうどの本文は**カウンタが緑のままサーバーが弾く**。上の URL の話は
/// 「余計に赤くなる」だけだが、こちらは投稿が落ちる。
///
/// ## 正本
///
/// `pooza/mastodon` の `app/validators/status_length_validator.rb`:
///
/// ```ruby
/// def too_long?(status)
///   countable_length(combined_text(status)) > MAX_CHARS
/// end
/// def countable_length(str) = str.each_grapheme_cluster.size
/// def combined_text(status) = [status.spoiler_text, countable_text(status.text)].join
/// ```
///
/// ⚠ **CW 側は短縮しない。**`combined_text` が `countable_text` を通すのは本文
/// だけで、`spoiler_text` は生のまま連結される。CW に URL を書いても 23 には
/// ならない。
///
/// ## 近似であることの明示
///
/// ⚠⚠ **entity 抽出は完全一致ではない。**Mastodon は `twitter-text` の
/// `Extractor` を使っており、あちらの URL 正規表現は TLD 一覧まで持っている。
/// ここは「プロトコル付きで、ホストが twitter-text と同じ TLD 一覧で終わるもの」
/// を URL とみなす近似で（TLD は #1144 で揃えた）、境界（末尾の句読点・IDN・括弧の釣り合い）で数文字ぶん外れうる。
///
/// **近似でも現状より確実に近い**という判断 (#1034)。1 本の URL で 77 文字
/// ずれていたものが、ずれても数文字に収まる。
///
/// ⚠ 実際に送るかどうかの判定には使わない。カウンタは表示のみで、送信は
/// 塞いでいない（サーバーの判断に委ねる方針・#1027-F2）。近似がズレても
/// 「投稿できない」にはならない、という前提で近似を許している。
library;

import 'package:capsicum_core/capsicum_core.dart';
import 'package:characters/characters.dart';

import 'mastodon_tlds.dart';
import 'text_length.dart';

/// URL を置き換えるプレースホルダの長さ（`URL_PLACEHOLDER_CHARS`）。
const kUrlPlaceholderLength = 23;

/// `MAX_DOMAIN_LENGTH`。これより長いドメインのメンションは entity にしない。
const _maxDomainLength = 253;

/// `URL_PLACEHOLDER` 相当。23 個の `x`。
final _urlPlaceholder = 'x' * kUrlPlaceholderLength;

/// プロトコル付きの URL。
///
/// ⚠ **プロトコル無し（`example.com`）は対象外。**バリデータが
/// `extract_urls_with_indices(str, extract_url_without_protocol: false)` と
/// 明示しているので、`example.com` は短縮されず素の文字数で数えられる。
/// ここを欲張ると、本文中の「〜.jp です」のような普通の日本語を URL と誤認して
/// 23 文字に膨らませてしまう。
///
/// ホストにドットを要求したうえで、TLD は [_hasMastodonTld] が見る（#1144）。
/// `http://localhost:3000/x` が短縮されないのも `twitter-text` と同じ挙動
/// （valid_domain を満たさない）。
///
/// ⚠ 全角スペース (U+3000) は `\s` が含む（ECMAScript の `\s` は Unicode の
/// 空白全部）ので、除外集合に書かない —— **見えない文字をソースに置かない**。
///
/// ⚠ **直前の文字とホストのラベルも twitter-text に合わせる** (#1166)。以前は
/// どちらも見ておらず、サーバーが URL と認めないものを 23 文字に縮めて
/// **少なく数えていた**（カウンタは収まっているのに、送ると長すぎで拒否される）。
///
/// - 直前が英数字・`@` `＠` `$` `#` `＃` なら URL にしない
///   （`valid_url_preceding_chars`。`abchttps://…` は URL ではない）
/// - ラベルは英数字で始まり英数字で終わる。途中の `-` は可。`_` を途中に
///   持てるのは**サブドメインだけ**で、TLD の直前のラベルには持てない
///   （`valid_subdomain` / `valid_domain_name`）
///
/// ⚠ **全角の句読点・括弧で URL を打ち切る** (#1436)。Mastodon 5.0 の切り出し
/// （UTS #58）は「、」などを後ろに文字が続けば URL の一部として扱うが、フォーク
/// （pooza/mastodon#1024）で打ち切るよう直した。以前の capsicum は末尾の句読点
/// しか外しておらず、`https://example.com/a、次の文` を丸ごと 23 文字に縮めて
/// **少なく数えていた**。
final _urlPattern = RegExp(
  r'(?<![a-z0-9@＠$#＃])'
  r'https?://'
  r'(?:(?:[\p{L}\p{N}](?:[_\-]|[\p{L}\p{N}])*)?[\p{L}\p{N}]\.)*'
  r'(?:(?:[\p{L}\p{N}](?:-|[\p{L}\p{N}])*)?[\p{L}\p{N}]\.)'
  r'(?:xn--[a-z0-9]+|[\p{L}\p{N}]+)'
  r'(?::\d+)?'
  // 全角の句読点・括弧（#1436）。フォークの `Extractor` の
  // `CJK_URL_TERMINATORS` と同じ範囲。かな・漢字と「・」は含まない。⚠ 見えない
  // 文字をソースに置かないよう、範囲は escape で書く。
  r'(?:[/?#][^\s<>"'
  r'\u{3000}-\u{3004}\u{3008}-\u{3011}\u{3014}-\u{301F}'
  r'\u{FF01}-\u{FF0F}\u{FF1A}-\u{FF20}\u{FF3B}-\u{FF40}\u{FF5B}-\u{FF64}'
  r']*)?',
  unicode: true,
  caseSensitive: false,
);

/// メンション（`Account::MENTION_RE` の移植）。
///
/// - ユーザー名は ASCII (`[a-z0-9_]` + 区切りの `.` `-`)
/// - ドメイン部は Unicode の word 文字を許す（IDN）
/// - 直前が `=` `/` か word 文字なら対象外 —— URL 中の `/@user` を拾わないため
final _mentionPattern = RegExp(
  r'(?<![=/\p{L}\p{N}_])'
  r'@([a-zA-Z0-9_]+(?:[.\-]+[a-zA-Z0-9_]+)*'
  r'(?:@[\p{L}\p{N}_]+(?:[.\-]+[\p{L}\p{N}_]+)*)?)',
  unicode: true,
);

/// 対になる開き括弧の無い閉じ括弧で URL を打ち切る (#1436)。
///
/// Mastodon 5.0 の切り出し（UTS #58・`uts58` の `skip_component`）は、開いて
/// いない閉じ括弧が来たところで URL を終える。**末尾でなくても**終える ——
/// `(https://example.com/a)を見て` の URL は `https://example.com/a` で、
/// `)を見て` は普通に数える。以前の capsicum は末尾の閉じ括弧しか外しておらず、
/// 空白までを丸ごと 23 文字に縮めて**少なく数えていた**。
///
/// ⚠ 括弧の対は**途中のどこで開いたか**で見る（`wiki/(x)` は URL の一部）。
String _cutAtUnbalancedCloser(String url) {
  const opening = {')': '(', ']': '[', '}': '{'};
  // ⚠ ホストの後は `/` だけでなく `?` `#` でも始まりうる（`_urlPattern` と同じ・
  // UTS #58 は path・query・fragment のどれでも括弧の対を見る）。v2.16 のレビュー。
  final hostStart = url.indexOf('://') + 3;
  var pathStart = -1;
  for (var i = hostStart; i < url.length; i++) {
    if ('/?#'.contains(url[i])) {
      pathStart = i;
      break;
    }
  }
  if (pathStart < 0) return url;
  final stack = <String>[];
  for (var i = pathStart; i < url.length; i++) {
    final ch = url[i];
    if (opening.containsValue(ch)) {
      stack.add(ch);
      continue;
    }
    final open = opening[ch];
    if (open == null) continue;
    if (stack.isNotEmpty && stack.last == open) {
      stack.removeLast();
    } else {
      return url.substring(0, i);
    }
  }
  return url;
}

/// 末尾に句読点や閉じ括弧が食い込んだぶんを URL から外す。
///
/// `https://example.com/a.` の `.`、`(https://example.com/a)` の `)` は URL の
/// 一部ではない。⚠ **括弧は釣り合いを見る** —— `https://ja.wikipedia.org/wiki/(x)`
/// のように URL 自身が括弧を含む場合があるので、開き括弧より閉じ括弧が多いとき
/// だけ落とす。
///
/// ⚠ 全角の句読点（`、。，．`）はここに無い。#1436 から [_urlPattern] がその手前で
/// 打ち切るので、URL の末尾に来ない（v2.16 のレビュー・#1438）。
String _withoutTrailingPunctuation(String url) {
  const closing = {')': '(', ']': '[', '}': '{', '>': '<'};
  const punctuation = '.,;:!?\'"…';
  var end = url.length;
  while (end > 0) {
    final ch = url[end - 1];
    if (punctuation.contains(ch)) {
      end--;
      continue;
    }
    final open = closing[ch];
    if (open != null) {
      final body = url.substring(0, end);
      final opens = body.split(open).length - 1;
      final closes = body.split(ch).length - 1;
      if (closes > opens) {
        end--;
        continue;
      }
    }
    break;
  }
  return url.substring(0, end);
}

/// URL のホストが Mastodon（twitter-text の `valid_domain`）の認める TLD で
/// 終わるか (#1144)。
///
/// ⚠⚠ **これが本文カウンタで唯一「過小」に振れる経路だった。**以前はホストに
/// 「ドットが 1 つ以上」しか課しておらず、**IP リテラル / `.local` / 一覧に無い
/// TLD** の URL を capsicum は 23 文字に縮め、Mastodon は全長で数えていた。
/// カウンタが緑のまま 422 になる。⚠ 他のずれ（`「」` の扱い等）はすべて過大＝
/// 安全側。
///
/// ⚠ **一覧から外れたら全長で数える**（過大＝安全側に倒す）。一覧は Mastodon が
/// 固定している twitter-text と同じ版から生成している（[mastodonTlds]）。
bool _hasMastodonTld(String url) {
  final afterScheme = url.substring(url.indexOf('://') + 3);
  final host = afterScheme.split(RegExp('[:/?#]')).first;
  final tld = host.split('.').last.toLowerCase();
  return tld.startsWith('xn--') || mastodonTlds.contains(tld);
}

/// 置き換え対象の 1 件。範囲は UTF-16 の index（切り出しに使うだけなので、
/// Ruby 側の codepoint index と混ぜない限り単位は問題にならない）。
class _Entity {
  const _Entity(this.start, this.end, this.replacement);

  final int start;
  final int end;
  final String replacement;
}

/// Mastodon が数える「短縮後の本文」(`countable_text`)。
///
/// URL → 23 文字、`@user@example.com` → `@user`。
String countableText(String text) {
  if (text.isEmpty) return text;

  final entities = <_Entity>[];
  for (final match in _urlPattern.allMatches(text)) {
    final url = _withoutTrailingPunctuation(_cutAtUnbalancedCloser(match[0]!));
    if (url.isEmpty) continue;
    if (!_hasMastodonTld(url)) continue;
    entities.add(
      _Entity(match.start, match.start + url.length, _urlPlaceholder),
    );
  }
  for (final match in _mentionPattern.allMatches(text)) {
    // `end_mention_match` 相当。直後がもう 1 つの `@` や `://` なら、メンション
    // ではなく別の何か（`@user@@x` / `@user://`）なので数に手を入れない。
    final after = text.substring(match.end);
    if (after.startsWith('@') || after.startsWith('://')) continue;

    final parts = match[1]!.split('@');
    if (parts.length > 1 && parts[1].length > _maxDomainLength) continue;
    entities.add(_Entity(match.start, match.end, '@${parts.first}'));
  }

  // `remove_overlapping_entities` 相当。開始位置で並べ、前の entity の内側から
  // 始まるものは捨てる（URL 中のメンションはこれで落ちる）。
  entities.sort((a, b) => a.start.compareTo(b.start));

  final buffer = StringBuffer();
  var index = 0;
  for (final entity in entities) {
    if (entity.start < index) continue;
    buffer.write(text.substring(index, entity.start));
    buffer.write(entity.replacement);
    index = entity.end;
  }
  buffer.write(text.substring(index));
  return buffer.toString();
}

/// 投稿フォームのカウンタが出す数 (#1034)。
///
/// ⚠⚠ **CW 欄に文字が残っていても、[cwEnabled] が false なら数えない。**compose は
/// CW を閉じても `_cwController` の中身を保持する（開き直したとき戻ってくる）
/// 作りなので、欄の中身をそのまま足すと**送らない文字で赤くなる**。
///
/// ⚠ trim するのは `_submit` が `spoilerText` を trim して送るため。表示と送信で
/// 別の文字列を数えない。
int composePostLength(
  PostLengthRule rule, {
  required String text,
  required bool cwEnabled,
  required String cw,
}) => postTextLength(rule, text, cw: cwEnabled ? cw.trim() : '');

/// 本文カウンタが出す数。[rule] はサーバー（adapter）が持つ。
///
/// ⚠ **[cw] を渡すのは呼び出し側の責務。**[PostLengthRule.codePoints]
/// （Misskey）では CW が別枠なので**捨てる**。渡す側で「Mastodon のときだけ
/// 渡す」と分岐させると、規則を片方しか知らない実装が黙って通る。
int postTextLength(PostLengthRule rule, String text, {String cw = ''}) {
  switch (rule) {
    case PostLengthRule.shortenedGraphemes:
      return (cw + countableText(text)).characters.length;
    case PostLengthRule.codePoints:
      return serverTextLength(text);
  }
}
