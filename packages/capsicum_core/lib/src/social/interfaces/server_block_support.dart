/// サーバー単位で相手を遮る (#1455)。
///
/// - Mastodon / Akkoma: ドメインブロック（`/api/v1/domain_blocks`）
/// - Misskey: サーバーミュート（`i/update` の `mutedInstances`）
///
/// ⚠ 強さが違う。Mastodon のブロックはそのサーバーとのフォロー関係を外す（解除
/// しても戻らない）。Akkoma のブロックは外さず、フォロー中の人の投稿も残る。
/// ミュートは見えなくなるだけ。
abstract mixin class ServerBlockSupport {
  ServerBlockKind get serverBlockKind;

  /// ブロックすると、そのサーバーとのフォロー関係が外れるか。
  bool get serverBlockRemovesFollows =>
      serverBlockKind == ServerBlockKind.block;

  /// 遮っているサーバー。[cursor] には前回の `nextCursor` をそのまま渡す。
  Future<({List<String> hosts, String? nextCursor})> getBlockedServers({
    String? cursor,
  });

  Future<void> blockServer(String host);
  Future<void> unblockServer(String host);
}

enum ServerBlockKind { block, mute }

/// 利用者が打った文字列から、サーバーのホスト名を取り出す (#1455)。URL や
/// `@user@host` を貼っても通す。読めなければ null。
///
/// ⚠ 日本語などのドメインは punycode（`xn--…`）で返す。サーバーは punycode で
/// 照合するので、そのまま送ると成功したように見えて何も遮られない。
String? normalizeServerHost(String input) {
  var text = input.trim().toLowerCase().replaceAll(RegExp('[。．｡]'), '.');
  final scheme = text.indexOf('://');
  if (scheme >= 0) text = text.substring(scheme + 3);
  text = text.split(RegExp(r'[/?#]')).first;
  text = text.substring(text.lastIndexOf('@') + 1);
  if (!text.contains('.') ||
      text.startsWith('.') ||
      text.endsWith('.') ||
      text.contains('..') ||
      text.contains(RegExp(r'[\s,*]'))) {
    return null;
  }
  return text.split('.').map(_toAsciiLabel).join('.');
}

/// ドメインの 1 区切りを punycode にする（RFC 3492）。ASCII だけならそのまま。
String _toAsciiLabel(String label) {
  final runes = label.runes.toList();
  final output = [
    for (final c in runes)
      if (c < 0x80) c,
  ];
  if (output.length == runes.length) return label;
  final basic = output.length;
  if (basic > 0) output.add(0x2d);

  // 0〜25 が a〜z、26〜35 が 0〜9。
  int digit(int d) => d < 26 ? 0x61 + d : 0x30 + d - 26;
  int threshold(int k, int bias) => (k - bias).clamp(1, 26);

  var n = 0x80;
  var delta = 0;
  var bias = 72;
  var handled = basic;
  while (handled < runes.length) {
    final next = runes.where((c) => c >= n).reduce((a, b) => a < b ? a : b);
    delta += (next - n) * (handled + 1);
    n = next;
    for (final c in runes) {
      if (c < n) delta++;
      if (c != n) continue;
      var q = delta;
      for (var k = 36; ; k += 36) {
        final t = threshold(k, bias);
        if (q < t) break;
        output.add(digit(t + (q - t) % (36 - t)));
        q = (q - t) ~/ (36 - t);
      }
      output.add(digit(q));
      // 次の文字に合わせて、桁の重みを直す。
      delta = handled == basic ? delta ~/ 700 : delta ~/ 2;
      delta += delta ~/ (handled + 1);
      bias = 0;
      while (delta > 455) {
        delta ~/= 35;
        bias += 36;
      }
      bias += 36 * delta ~/ (delta + 38);
      delta = 0;
      handled++;
    }
    delta++;
    n++;
  }
  return 'xn--${String.fromCharCodes(output)}';
}
