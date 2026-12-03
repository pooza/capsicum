/// ソースを文字列で読むガード群が共有する、Dart ソースの前処理 (#1035-C5)。
///
/// ## なぜ共有するのか
///
/// ガードは `lib` の Dart ソースを**文字列として**走査する。ウィジェットツリーを
/// 組み立てず静的に見るのは、対象が数十ファイルに散っていて pump の足場を用意する
/// コストに見合わないため。その代わり、**コメントと文字列リテラルの扱いを間違える
/// と検査が黙って空振りする**。
///
/// ⚠⚠ **実際に 3 本が同じ間違いをしていた (#1035-C5)。**
/// `phase_tag_literal_guard_test` / `link_routing_guard_test` /
/// `account_cleanup_symmetry_guard_test` はいずれも
///
/// ```dart
/// final i = line.indexOf('//');
/// return i == -1 ? line : line.substring(0, i);
/// ```
///
/// という素朴な行コメント落としを**それぞれ写して**持っていた。同一行に URL
/// リテラル（`'https://…'`）が先行すると、**そこから行末までが丸ごと消える**ので
/// 検出対象が消える。`link_routing_guard_test` は doc で「素朴に切って構わない」と
/// 許容判断済みだったが、3 本とも同じ実装の写しなので、リテラルを見る版
/// （[maskComments]・`exception_scrub_guard_test` が持っていた）へ寄せた。
library;

/// [quoteIndex] の引用符が**生文字列** (`r'…'` / `r"…"`) の開きかどうか。
///
/// ⚠⚠ **生文字列では `\` がエスケープにならない。**`r'\'` は「`\` 1 文字の
/// 文字列」で、直後の `'` はちゃんと閉じる。これを素朴に「`\` は次の 1 文字を
/// エスケープする」と読むと**閉じ引用符を食べてしまい、そこから先の実コードが
/// 文字列の中身として扱われる**。[maskStrings] はそれを空白へ潰すので、
/// **続く数行の実コードが検査から消えて、ガードが黙って空振りする**。
///
/// ⚠ 実物がある: `lib/src/service/settings_backup.dart` の YAML パーサが
/// `if (text[i] == r'\') {` と書いている（2026-09-30 に実測して確認）。
///
/// ⚠ 識別子の末尾の `r` と見分ける。Dart では識別子の直後に文字列リテラルを
/// 書けないので、`r` の 1 つ前が識別子文字なら生文字列ではない。
bool isRawStringStart(String source, int quoteIndex) {
  if (quoteIndex == 0 || source[quoteIndex - 1] != 'r') return false;
  if (quoteIndex == 1) return true;
  return !_identifierChar.hasMatch(source[quoteIndex - 2]);
}

final _identifierChar = RegExp(r'[A-Za-z0-9_$]');

/// コメントを**同じ長さの空白**へ潰す。改行は残すので index も行番号もずれない。
///
/// ⚠ **括弧の対応付けはコメントを読んではいけない（#1020・Codex P2 の 6 巡目）。**
/// 本体に `// payload は {'key': value} の形` のような行があると、括弧の対応を
/// 取る側がその `}` を数えて**本体がそこで終わったことになる**。以降の
/// `debugPrint(message)` が本体の外に出るので、そのラッパーは sink から漏れ、
/// `log('failed: $e')` が緑のまま通る。
///
/// ⚠ **文字列リテラルの中の `//` で切らない (#1035-C5)。**`'https://…'` を
/// 含む行が丸ごと消える。
///
/// 潰しておくと**コメントアウトされたコードを違反として数えない**副次効果もある
/// （`// debugPrint('$e')` は実行されないので、直せと言われても困る）。
String maskComments(String source) {
  final out = StringBuffer();
  String? quote;
  var raw = false;
  for (var i = 0; i < source.length; i++) {
    final c = source[i];
    if (quote != null) {
      out.write(c);
      if (!raw && c == r'\' && i + 1 < source.length) {
        out.write(source[i + 1]);
        i++;
      } else if (c == quote) {
        quote = null;
      }
      continue;
    }
    if (c == "'" || c == '"') {
      quote = c;
      raw = isRawStringStart(source, i);
      out.write(c);
      continue;
    }
    if (c == '/' && i + 1 < source.length && source[i + 1] == '/') {
      while (i < source.length && source[i] != '\n') {
        out.write(' ');
        i++;
      }
      if (i < source.length) out.write('\n');
      continue;
    }
    if (c == '/' && i + 1 < source.length && source[i + 1] == '*') {
      // ⚠ **Dart のブロックコメントは入れ子にできる。**最初の `*/` で止めると
      // 外側の残りがコードとして読まれ、そこに `}` があれば本体が切れる。
      var depth = 0;
      while (i < source.length) {
        final open =
            source[i] == '/' && i + 1 < source.length && source[i + 1] == '*';
        final close =
            source[i] == '*' && i + 1 < source.length && source[i + 1] == '/';
        if (open) depth++;
        if (close) depth--;
        if (open || close) {
          out.write('  ');
          i += 2;
          if (close && depth == 0) break;
          continue;
        }
        out.write(source[i] == '\n' ? '\n' : ' ');
        i++;
      }
      // 外側の for が i++ するので 1 戻す。
      i--;
      continue;
    }
    out.write(c);
  }
  return out.toString();
}

/// 文字列リテラルの**中身**を同じ長さの空白へ潰す（引用符は残す）。改行は残すので
/// index も行番号もずれない。
///
/// ⚠ **[maskComments] は文字列を残す。**あちらは「`'https://…'` の中の `//` で
/// 行を切らない」ためにリテラルを読み飛ばすだけなので、
/// `log('notifier.state = null')` のような**説明文の中のコード片**はそのまま残る。
/// 「その書き方をしていないこと」を見る検査は、これも潰してから見ること。
///
/// `'''` / `"""` と生文字列 (`r'…'`) を扱う。文字列内の補間 (`$x` / `${…}`) は
/// 中身ごと潰す。検査は「どう書いてあるか」を見るので、補間の中まで見る必要が
/// あるケースが出たら、そのときに分ける。
String maskStrings(String source) {
  final out = StringBuffer();
  for (var i = 0; i < source.length; i++) {
    final c = source[i];
    if (c != "'" && c != '"') {
      out.write(c);
      continue;
    }
    final triple =
        i + 2 < source.length && source[i + 1] == c && source[i + 2] == c;
    final delimiter = triple ? c * 3 : c;
    final raw = isRawStringStart(source, i);
    out.write(delimiter);
    i += delimiter.length;
    while (i < source.length) {
      if (!raw && source[i] == r'\') {
        out.write('  ');
        i += 2;
        continue;
      }
      if (source.startsWith(delimiter, i)) break;
      // 1 行の文字列は改行で終わる（閉じ忘れで残りを全部潰さない）。
      if (!triple && source[i] == '\n') break;
      out.write(source[i] == '\n' ? '\n' : ' ');
      i++;
    }
    if (i < source.length && source.startsWith(delimiter, i)) {
      out.write(delimiter);
      i += delimiter.length;
    }
    // 外側の for が i++ するので 1 戻す。
    i--;
  }
  return out.toString();
}

/// [open]（`(` の位置）に対応する `)` の位置。見つからなければ -1。
///
/// ⚠ コメントと文字列を潰した（[maskComments] / [maskStrings]）ソースに使う。
/// 潰していないと、文字列の中の括弧で対応がずれる。
int matchingCloseParen(String s, int open) {
  var depth = 0;
  for (var i = open; i < s.length; i++) {
    final c = s[i];
    if (c == '(') depth++;
    if (c == ')' && --depth == 0) return i;
  }
  return -1;
}

/// 引数リスト [args] の**いちばん外側**にある `name:` の値（次の外側のカンマ
/// まで）。無ければ null。入れ子の中（子のウィジェットの同名の引数）は数えない。
String? topLevelArgumentValue(String args, String name) {
  var depth = 0;
  final pattern = RegExp('(?<![\\w.])$name\\s*:');
  for (var i = 0; i < args.length; i++) {
    final c = args[i];
    if (c == '(' || c == '[' || c == '{') depth++;
    if (c == ')' || c == ']' || c == '}') depth--;
    if (depth != 0) continue;
    final m = pattern.matchAsPrefix(args, i);
    if (m == null) continue;
    var inner = 0;
    var end = m.end;
    for (; end < args.length; end++) {
      final d = args[end];
      if (d == '(' || d == '[' || d == '{') inner++;
      if (d == ')' || d == ']' || d == '}') inner--;
      if (inner == 0 && d == ',') break;
    }
    return args.substring(m.end, end).trim();
  }
  return null;
}

/// [head]（`String name(` の形）で始まる関数の本体（`{` から対応する `}` まで）。
/// 見つからなければ null。
///
/// ⚠ コメントと文字列を潰した（[maskComments] / [maskStrings]）ソースで数え、
/// **潰したほうを返す**。文字列の中の `{` / `}` で対応がずれない（v2.15 の
/// リリース前レビュー・#1428 で、ガードが自前で書いていたものを寄せた）。
String? functionBody(String source, String head) {
  final masked = maskStrings(maskComments(source));
  final start = masked.indexOf(head);
  if (start < 0) return null;
  final open = masked.indexOf('{', start);
  if (open < 0) return null;
  var depth = 0;
  for (var i = open; i < masked.length; i++) {
    final c = masked[i];
    if (c == '{') depth++;
    if (c == '}') {
      depth--;
      if (depth == 0) return masked.substring(open, i + 1);
    }
  }
  return null;
}
