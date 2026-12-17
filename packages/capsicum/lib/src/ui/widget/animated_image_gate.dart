import 'package:flutter/material.dart';

/// 動く画像を、いま動かすか (#1427)。アプリの根元に置き、[AnimatedImageGate] が
/// 読む。値は `imagesAnimateProvider`（設定 × 電源の状態）。
///
/// ⚠ Riverpod から直接読ませないのは、[AnimatedImageGate] を包む widget
/// （`InlineCustomEmoji` など）が ProviderScope 無しでテストされているため。
/// 見つからなければ動かす（#1427 より前と同じ）。
class ImageAnimationScope extends InheritedWidget {
  const ImageAnimationScope({
    super.key,
    required this.animate,
    required super.child,
  });

  final bool animate;

  /// 根元に置かれていなければ true。
  static bool of(BuildContext context) =>
      context
          .dependOnInheritedWidgetOfExactType<ImageAnimationScope>()
          ?.animate ??
      true;

  @override
  bool updateShouldNotify(ImageAnimationScope oldWidget) =>
      animate != oldWidget.animate;
}

/// 動く画像を、設定と電源の状態に合わせて止める (#1427)。
///
/// 止め方は `TickerMode`。Flutter の `Image` は `TickerMode` が切れていると
/// 動く画像のコマを進めない（いま出ているコマで止まる・初めて出すなら最初の
/// コマ）。静止画の URL を別に引かずに済むので、Mastodon の `avatar_static` と
/// `static_url`、Misskey（静止画の URL を持たない）を同じ形で扱える。
///
/// ⚠⚠ **画像だけを包む。**投稿や画面ごと包むと、`InkWell` の波紋・スクロールの
/// 慣性・くるくるまで止まる（`TickerMode` は下の木の ticker をすべて止める）。
///
/// ⚠ 止めていても、カーソルを乗せている間は動かす（デスクトップ・「常に
/// 止める」の約束）。⚠ 外側で `TickerMode` が切れていれば、乗せても動かない
/// （`TickerMode` は外側と AND になる）。
class AnimatedImageGate extends StatefulWidget {
  const AnimatedImageGate({super.key, required this.child});

  final Widget child;

  @override
  State<AnimatedImageGate> createState() => _AnimatedImageGateState();
}

class _AnimatedImageGateState extends State<AnimatedImageGate> {
  bool _hovering = false;

  // ⚠ 木の形は、動かすときも止めるときも同じにする (#1461)。以前は動かすとき
  // `MouseRegion` ごと外していたので、(1) 乗せたまま電源の状態が変わると
  // `onExit` が来ず `_hovering` が true のまま残り、次に止めたときも動き続けた。
  // (2) 形が変わるたびに下の `Image` が作り直された。
  @override
  Widget build(BuildContext context) {
    final animate = ImageAnimationScope.of(context);
    return MouseRegion(
      // ⚠⚠ `opaque` は既定（true）のまま (#1461)。`RenderMouseRegion.hitTest` は
      // `super.hitTest(...) && opaque` なので、false だと当たり判定が常に外れ、
      // 外側の `GestureDetector`（既定は子に任せる）がタップを拾えなくなる
      // （止めている間、アイコンを押しても何も起きなかった）。
      // ⚠ `translucent` なので当たる範囲は子のまま。`cursor` は既定（defer）
      // なので、カーソルの形は外側（`InkWell` など）が決める。
      hitTestBehavior: HitTestBehavior.translucent,
      onEnter: (_) => setState(() => _hovering = true),
      onExit: (_) => setState(() => _hovering = false),
      child: TickerMode(enabled: animate || _hovering, child: widget.child),
    );
  }
}
