import 'package:flutter/services.dart';

/// ハッシュタグの TL から投稿するときの本文の組み立て (#1172)。
///
/// ⚠⚠ **簡易投稿バーの送信と投稿フォームの初期本文で同じ関数を通す。**別々に
/// 書いていたせいで、**バーから送るとタグが付くのに、バーを開いてフォームにすると
/// タグが消える**という食い違いが出ていた（2026-09-26 に発見・`docs/deck-ui-plan.md`
/// 決定済み事項 10）。
///
/// ⚠ **spec（`c%2B%2B` / `a+b`）を渡さない** (#1159)。`HashtagQuery.parse(spec).tagsToPost` で取り出した
/// タグ名の列を渡すこと。
///
/// [body] が空でも区切りの空行は入れる。**タグは常に本文の末尾**で、書き始める
/// 位置（先頭）を呼ぶ側がカーソルで示す。
String appendHashtags(String body, List<String> hashtags) {
  if (hashtags.isEmpty) return body;
  return '$body\n\n${hashtags.map((t) => '#$t').join(' ')}';
}

/// 投稿フォームを種から開くときの初期本文とカーソル位置 (#1172)。
///
/// ⚠⚠ **タグがあるときのカーソルは本文の先頭。**末尾に置くとタグの後ろから
/// 書き始めてしまい、毎回カーソルを戻すことになる（決定済み事項 10）。タグが
/// 無いときは従来どおり末尾で、簡易投稿バーから続けて書く動作を変えない。
TextEditingValue initialComposeBody(
  String? initialText,
  List<String> hashtags,
) {
  final text = appendHashtags(initialText ?? '', hashtags);
  return TextEditingValue(
    text: text,
    selection: TextSelection.collapsed(
      offset: hashtags.isEmpty ? text.length : 0,
    ),
  );
}

/// 書きかけを戻すときの本文とカーソル位置 (#1480)。
///
/// ハッシュタグの TL から開いたのに書きかけにそのタグが無ければ、末尾に足す。
/// ⚠ カーソルは末尾のタグの手前（[initialComposeBody] と同じく、タグの後ろから
/// 書き始めさせない）。
TextEditingValue restoredComposeBody(String saved, List<String> hashtags) {
  final missing = [
    for (final tag in hashtags)
      if (!RegExp(
        '#${RegExp.escape(tag)}(?![\\p{L}\\p{N}_])',
        unicode: true,
        caseSensitive: false,
      ).hasMatch(saved))
        tag,
  ];
  final text = appendHashtags(saved, missing);
  final suffix = appendHashtags('', hashtags);
  final offset = missing.isNotEmpty
      ? saved.length
      : hashtags.isNotEmpty && text.endsWith(suffix)
      ? text.length - suffix.length
      : text.length;
  return TextEditingValue(
    text: text,
    selection: TextSelection.collapsed(offset: offset),
  );
}
