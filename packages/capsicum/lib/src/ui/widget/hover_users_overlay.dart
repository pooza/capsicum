import 'dart:async';

import 'package:capsicum_core/capsicum_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../provider/preferences_provider.dart';
import 'emoji_text.dart';
import 'user_avatar.dart';

/// 短時間に同じリアクションへ繰り返しホバーしても API を叩き直さないための
/// インメモリキャッシュ。key は `noteId reactionKey`。
class _HoverUsersCache {
  static final Map<String, List<User>> _cache = {};

  static List<User>? get(String key) => _cache[key];

  static void put(String key, List<User> users) {
    if (_cache.length > 200) _cache.clear();
    _cache[key] = users;
  }
}

/// リアクション / ブースト / お気に入り等のチップにポインタを合わせたとき、
/// 「誰がやったか」のアバターをオーバーレイ表示する共通機構 (#575 / #856)。
///
/// ホスト State は [hoverFetch]（未対応なら null を返す）/ [hoverCacheKey] /
/// [hoverTotalCount] / [hoverFallbackHost] を実装し、build の [MouseRegion] で
/// [hoverEnter] / [hoverExit] を、dispose で [disposeHover] を呼ぶ。表示可否は
/// [userHoverPopupProvider] トグルで制御し、キャッシュは [_HoverUsersCache]
/// を共有する。ポインタ環境でのみ発火するためプラットフォーム分岐は不要。
mixin HoverUsersOverlay<T extends ConsumerStatefulWidget> on ConsumerState<T> {
  static const _hoverDelay = Duration(milliseconds: 350);
  static const hoverMaxAvatars = 10;

  Timer? _hoverTimer;
  OverlayEntry? _overlay;

  /// ポインタが載っているか。取得は待つ間に離脱されうるので、出すかはこれで見る。
  bool _hovering = false;
  bool _failed = false;
  bool _fetching = false;
  List<User>? _users;

  /// 「誰がやったか」を取得する。未対応 adapter 等では null を返してホバーを
  /// 無効化する。delay 経過後に一度だけ呼ばれる。
  Future<List<User>>? hoverFetch();
  String get hoverCacheKey;
  int get hoverTotalCount;
  String? get hoverFallbackHost;

  void hoverEnter() {
    _hovering = true;
    if (!ref.read(userHoverPopupProvider)) return;
    _hoverTimer?.cancel();
    _hoverTimer = Timer(_hoverDelay, _showHoverOverlay);
  }

  void hoverExit() {
    _hovering = false;
    _hoverTimer?.cancel();
    _removeHoverOverlay();
  }

  void disposeHover() {
    _hovering = false;
    _hoverTimer?.cancel();
    _removeHoverOverlay();
  }

  Future<void> _showHoverOverlay() async {
    if (!mounted) return;
    final cached = _HoverUsersCache.get(hoverCacheKey);
    if (cached != null) {
      _users = cached;
      _failed = false;
      _presentHoverOverlay();
      return;
    }
    // 飛行中の再ホバー: **2 本目は発射しない**。[hoverFetch] は呼んだ時点で
    // リクエストが出るので、この判定を後ろに置くと離脱→再ホバーのたびに誰も
    // await しない future が生まれる。ハンドラが付いていないため、回線断や 5xx で
    // 落ちると unhandled async error としてゾーンへ抜け、Sentry の crash-free rate
    // を汚す。[hoverExit] は飛行中の取得を止めないので、この経路は普通のマウス
    // 操作で踏める。先行の取得が終わったとき、ポインタが載っていれば出る。
    if (_fetching) return;
    // 未キャッシュ: fetcher が無ければ（非対応 adapter 等）何も出さない。
    final future = hoverFetch();
    if (future == null) return;
    // await をまたぐ間に、この State が別の投稿へ再利用されうる。PostTile は
    // リストで key を持たないため、ライブ更新で TL の先頭に投稿が入ると
    // チップの State が別の投稿を描画する。[hoverCacheKey] は現在の投稿から
    // 都度組み立てられるので、await 明けに読み直すと **投稿 A の結果が投稿 B の
    // キーで static キャッシュに入る**。[_HoverUsersCache] は 200 件残るため、
    // 以後 B をホバーするたびに A のブースト者が出続ける (#920)。
    final requestedKey = hoverCacheKey;
    _failed = false;
    _fetching = true;
    try {
      final users = await future;
      _HoverUsersCache.put(requestedKey, users);
      if (!mounted) return;
      if (hoverCacheKey != requestedKey) {
        _discardStaleHover();
        return;
      }
      _users = users;
    } catch (_) {
      if (!mounted) return;
      if (hoverCacheKey != requestedKey) {
        _discardStaleHover();
        return;
      }
      _failed = true;
    } finally {
      _fetching = false;
    }
    _presentHoverOverlay();
  }

  /// 取得の結果をオーバーレイに出す。
  ///
  /// ⚠ **一覧が空なら出さない** (#1432)。Mastodon のリモートの投稿では、件数は
  /// 元のサーバーの申告値、一覧は自分のサーバーが知っている人だけなので、件数が
  /// あっても空になる。「いません」と言うと件数と矛盾する。⚠ 結果が届く前に
  /// 「読み込み中」を出すと、空のとき一瞬出て消えるので、届いてから出す。
  void _presentHoverOverlay() {
    if (!_hovering) return;
    if (!_failed && (_users?.isEmpty ?? true)) {
      _removeHoverOverlay();
      return;
    }
    _insertHoverOverlay();
  }

  /// await 明けに別の投稿の State になっていたときの後始末。取得結果は元の
  /// キーでキャッシュ済みなので捨ててよい。前の投稿の一覧を残さないよう、
  /// オーバーレイごと畳む（ポインタが載ったままなら、いったん外して入れ直せば
  /// 現在の投稿として取り直される）。
  void _discardStaleHover() {
    _failed = false;
    _users = null;
    _removeHoverOverlay();
  }

  void _insertHoverOverlay() {
    if (_overlay != null) {
      _overlay!.markNeedsBuild();
      return;
    }
    final overlayState = Overlay.maybeOf(context);
    if (overlayState == null) return;
    _overlay = OverlayEntry(builder: _buildHoverOverlay);
    overlayState.insert(_overlay!);
  }

  void _removeHoverOverlay() {
    _overlay?.remove();
    _overlay = null;
  }

  Widget _buildHoverOverlay(BuildContext overlayContext) {
    final box = context.findRenderObject() as RenderBox?;
    final overlayBox =
        Overlay.of(context).context.findRenderObject() as RenderBox?;
    if (box == null || overlayBox == null || !box.attached) {
      return const SizedBox.shrink();
    }
    final chipOffset = box.localToGlobal(Offset.zero, ancestor: overlayBox);
    final chipSize = box.size;
    final overlaySize = overlayBox.size;
    const overlayWidth = 220.0;
    const margin = 8.0;
    var left = chipOffset.dx;
    if (left + overlayWidth + margin > overlaySize.width) {
      left = overlaySize.width - overlayWidth - margin;
    }
    if (left < margin) left = margin;
    // チップの上に出す。上端に余裕がなければ下に出す。
    final showAbove = chipOffset.dy > 160;
    // ⚠ Overlay はカラムの `ProviderScope` の外に積まれるので、何もしないと
    // アイコンの形が**カラムではなく現在のアカウント**で決まる（現在が Akkoma だと
    // Mastodon のカラムでも角丸・#1438）。シート / ダイアログと同じく、開く側の
    // `InheritedTheme`（`ProviderScopeCarrier` を含む）を持ち込む。
    final themes = InheritedTheme.capture(
      from: context,
      to: Overlay.of(context).context,
    );
    return Positioned(
      left: left,
      top: showAbove ? null : chipOffset.dy + chipSize.height + 4,
      bottom: showAbove ? overlaySize.height - chipOffset.dy + 4 : null,
      width: overlayWidth,
      child: IgnorePointer(
        child: themes.wrap(
          _HoverUsersTooltip(
            failed: _failed,
            users: _users ?? const [],
            totalCount: hoverTotalCount,
            maxAvatars: hoverMaxAvatars,
            fallbackHost: hoverFallbackHost,
          ),
        ),
      ),
    );
  }
}

/// ホバー時に表示する「誰がやったか」一覧の中身。空では作られない（[HoverUsersOverlay]）。
class _HoverUsersTooltip extends StatelessWidget {
  final bool failed;
  final List<User> users;
  final int totalCount;
  final int maxAvatars;
  final String? fallbackHost;

  const _HoverUsersTooltip({
    required this.failed,
    required this.users,
    required this.totalCount,
    required this.maxAvatars,
    required this.fallbackHost,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final Widget body;
    if (failed) {
      body = Text('取得できませんでした', style: theme.textTheme.bodySmall);
    } else {
      final shown = users.take(maxAvatars).toList();
      final remaining = totalCount - shown.length;
      body = Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final user in shown)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 2),
              child: Row(
                children: [
                  UserAvatar(user: user, size: 20, compact: true),
                  const SizedBox(width: 6),
                  Flexible(
                    child: EmojiText(
                      user.displayName?.isNotEmpty == true
                          ? user.displayName!
                          : user.username,
                      emojis: user.emojis,
                      // Misskey の /notes/reactions・/notes/renotes は reactor の
                      // emojis を空で返すため、名前の :emoji: は fallbackHost で
                      // 解決する。ローカル reactor は現在ホストで解決できるが、
                      // リモート reactor の名前絵文字は現在ホストの /emoji/name.webp
                      // に無く 404 → shortcode がそのまま出ていた (#856)。reactor
                      // 自身の host で解決する（ローカルは現在ホスト＝従来どおり）。
                      fallbackHost: user.host ?? fallbackHost,
                      style: theme.textTheme.bodySmall,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
            ),
          if (remaining > 0)
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Text('ほか $remaining 人', style: theme.textTheme.bodySmall),
            ),
        ],
      );
    }

    return Material(
      color: Colors.transparent,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        decoration: BoxDecoration(
          color: theme.colorScheme.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(8),
          boxShadow: const [
            BoxShadow(
              color: Colors.black26,
              blurRadius: 8,
              offset: Offset(0, 2),
            ),
          ],
        ),
        child: body,
      ),
    );
  }
}
