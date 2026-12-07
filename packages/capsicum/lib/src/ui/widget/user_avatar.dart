import 'dart:math' as math;

import 'package:capsicum_backends/capsicum_backends.dart'
    show isAkkomaFamily, knownSoftwareName;
import 'package:capsicum_core/capsicum_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../provider/account_manager_provider.dart';
import '../../provider/preferences_provider.dart';
import 'animated_image_gate.dart';

/// 形状の設定が「自動」のとき、アイコンを丸にするか。
///
/// - 猫（`isCat`）と Misskey 系のアカウント（[ReactionSupport]）は丸（#371）。
/// - Mastodon も丸（#1437）。5.0 の Web UI がアイコンを丸にしたのに合わせる。
///   サーバーの版では分けない（capsicum はプリセットサーバーで使う前提のため）。
/// - Akkoma / Pleroma は角丸のまま。ソフトウェア名が分からなければ Mastodon
///   として扱う。
/// - アカウントが無いとき（[adapter] が null）は角丸。
@visibleForTesting
bool isCircleAvatarByDefault({
  required bool isCat,
  required DecentralizedBackendAdapter? adapter,
  required String? softwareName,
}) {
  if (isCat || adapter is ReactionSupport) return true;
  if (adapter == null) return false;
  // Akkoma 系は Mastodon の一種として同じアダプタで動くが、Web のアイコンは丸に
  // していない（pooza が確認・#1437）。
  return !isAkkomaFamily(softwareName);
}

class UserAvatar extends ConsumerWidget {
  final User user;
  final double size;
  final double borderRadius;
  final bool compact;

  /// 描くデコレーションを差し替える。デコレーションの調整画面のプレビュー用
  /// (#1359)。null なら [user] のものを描く。
  final List<AvatarDecoration>? decorations;

  const UserAvatar({
    super.key,
    required this.user,
    required this.size,
    this.borderRadius = 6,
    this.compact = false,
    this.decorations,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final decorations = this.decorations ?? user.avatarDecorations;
    final showCatEars = user.isCat;
    // compact: デコレーション用パディングを省略しアバターサイズを維持
    final padding = decorations.isEmpty || compact ? 0.0 : size * 0.25;
    final totalSize = size + padding * 2;

    // 形状はユーザー設定 avatarShape (#372) で上書き可能。
    // - circle: 強制的に丸 (size/2)
    // - squircle: 強制的に角丸 (borderRadius)
    // - auto: [isCircleAvatarByDefault] に従う（#371 / #1437）。猫耳・アイコン
    //   デコの座標計算は丸前提のため、squircle を選ぶと位置ずれが起きる仕様。
    final shape = ref.watch(avatarShapeProvider);
    // ⚠ 形が決まるのはアダプタとホストだけなので、そこだけ watch する（#1438）。
    // `Account` を丸ごと watch すると、`copyWithUser` などで差し替わるたびに
    // 見えているアバターが全部作り直される。
    final (adapter, host) = ref.watch(
      currentAccountProvider.select((a) => (a?.adapter, a?.key.host)),
    );
    final circleByDefault = isCircleAvatarByDefault(
      isCat: user.isCat,
      adapter: adapter,
      softwareName: host == null ? null : knownSoftwareName(host),
    );
    final effectiveBorderRadius = switch (shape) {
      AvatarShape.circle => size / 2,
      AvatarShape.squircle => borderRadius,
      AvatarShape.auto => circleByDefault ? size / 2 : borderRadius,
    };

    final avatar = ClipRRect(
      borderRadius: BorderRadius.circular(effectiveBorderRadius),
      child: user.avatarUrl != null
          ? Image.network(
              user.avatarUrl!,
              width: size,
              height: size,
              fit: BoxFit.cover,
              semanticLabel: user.avatarDescription,
              errorBuilder: (_, _, _) => _fallback(context),
            )
          : _fallback(context),
    );

    // 動くアイコン・アイコンデコを、設定と電源の状態に合わせて止める (#1427)。
    // アイコンの中に ticker を持つ部品は無いので、まとめて包む。
    if (decorations.isEmpty && !showCatEars) {
      return AnimatedImageGate(child: avatar);
    }

    return AnimatedImageGate(
      child: SizedBox(
        width: totalSize,
        height: totalSize,
        child: Stack(
          clipBehavior: Clip.none,
          children: [
            // 猫耳はアバターの後ろに描画（耳の付け根がアバターで隠れる）
            if (showCatEars) _CatEarWidget(avatarSize: size, padding: padding),
            Positioned(left: padding, top: padding, child: avatar),
            for (final decoration in decorations)
              _buildDecoration(decoration, size, padding),
          ],
        ),
      ),
    );
  }

  Widget _fallback(BuildContext context) {
    return Container(
      width: size,
      height: size,
      color: Theme.of(context).colorScheme.primaryContainer,
      alignment: Alignment.center,
      child: Text(
        user.username[0].toUpperCase(),
        style: TextStyle(fontSize: size * 0.4),
      ),
    );
  }

  static Widget _buildDecoration(
    AvatarDecoration decoration,
    double avatarSize,
    double padding,
  ) {
    final decoSize = decorationSize(avatarSize);
    Widget image = Image.network(
      decoration.url,
      width: decoSize,
      height: decoSize,
      fit: BoxFit.contain,
      errorBuilder: (_, _, _) => const SizedBox.shrink(),
    );

    if (decoration.flipH) {
      image = Transform.flip(flipX: true, child: image);
    }

    if (decoration.angle != 0) {
      image = Transform.rotate(
        angle: decoration.angle * 2 * math.pi,
        child: image,
      );
    }

    final offset = decorationOffset(decoration, avatarSize);

    return Positioned(
      left: padding + (avatarSize - decoSize) / 2 + offset.dx,
      top: padding + (avatarSize - decoSize) / 2 + offset.dy,
      child: IgnorePointer(child: image),
    );
  }

  /// デコレーションの描画の大きさ。Misskey Web と同じくアバターの 200%。
  ///
  /// ⚠ 描画（[_buildDecoration]）と移動量（[decorationOffset]）で同じ値を使う
  /// （2 か所で計算していた・#1361）。片方だけ変えると、位置調整がずれる。
  static double decorationSize(double avatarSize) => avatarSize * 2.0;

  /// デコレーションの位置調整の移動量 (#1357)。
  ///
  /// Misskey Web は `translate: ${offsetX * 100}% ${offsetY * 100}%` で動かす。
  /// 値は ±0.25 の割合で、`%` の基準はデコレーション自身の幅（アバターの 200%）。
  @visibleForTesting
  static Offset decorationOffset(
    AvatarDecoration decoration,
    double avatarSize,
  ) {
    final decoSize = decorationSize(avatarSize);
    return Offset(decoration.offsetX * decoSize, decoration.offsetY * decoSize);
  }
}

/// Misskey の isCat 猫耳描画。
///
/// Misskey Web (MkAvatar.vue) の CSS を Flutter に移植:
/// - 左耳: rotate(37.5deg) skew(30deg), border-radius: 25% 75% 75%
/// - 右耳: rotate(-37.5deg) skew(-30deg), border-radius: 75% 25% 75% 75%
/// - 内側ピンク: 60% サイズ、#df548f
class _CatEarWidget extends StatelessWidget {
  final double avatarSize;
  final double padding;

  const _CatEarWidget({required this.avatarSize, required this.padding});

  @override
  Widget build(BuildContext context) {
    return Positioned.fill(
      child: IgnorePointer(
        child: CustomPaint(
          painter: _CatEarPainter(avatarSize: avatarSize, padding: padding),
        ),
      ),
    );
  }
}

class _CatEarPainter extends CustomPainter {
  final double avatarSize;
  final double padding;

  _CatEarPainter({required this.avatarSize, required this.padding});

  static const _outerColor = Color(0xFF9E9E9E);
  static const _innerColor = Color(0xFFDF548F);

  @override
  void paint(Canvas canvas, Size size) {
    _paintEar(canvas, isLeft: true);
    _paintEar(canvas, isLeft: false);
  }

  void _paintEar(Canvas canvas, {required bool isLeft}) {
    final earW = avatarSize * 0.5;
    final earH = avatarSize * 0.5;

    // 耳の中心位置（アバター上端の左右 1/4 地点）
    final cx = padding + (isLeft ? avatarSize * 0.25 : avatarSize * 0.75);
    final cy = padding + avatarSize * 0.25;

    // CSS: rotate(±37.5deg) skew(±30deg) — rotate を先に適用し、次に skewX
    final rotAngle = (isLeft ? 37.5 : -37.5) * math.pi / 180;
    final skewAngle = (isLeft ? 30.0 : -30.0) * math.pi / 180;

    canvas.save();
    canvas.translate(cx, cy);

    // CSS の transform 順序: skewX * rotateZ（左から適用）
    final skew = Matrix4.identity()..setEntry(0, 1, math.tan(skewAngle));
    skew.multiply(Matrix4.rotationZ(rotAngle));
    canvas.transform(skew.storage);

    // 外側の耳
    // CSS border-radius: 左耳 25% 75% 75%（tl tr+bl br）、右耳 75% 25% 75% 75%
    final tl = isLeft ? 0.25 : 0.75;
    final tr = isLeft ? 0.75 : 0.25;
    const br = 0.75;
    final bl = isLeft ? 0.75 : 0.75;

    final outerRect = RRect.fromRectAndCorners(
      Rect.fromCenter(center: Offset.zero, width: earW, height: earH),
      topLeft: Radius.circular(earW * tl),
      topRight: Radius.circular(earW * tr),
      bottomRight: Radius.circular(earW * br),
      bottomLeft: Radius.circular(earW * bl),
    );
    canvas.drawRRect(outerRect, Paint()..color = _outerColor);

    // 内側の耳（ピンク）— 外側の 60%、中央配置
    final innerW = earW * 0.6;
    final innerH = earH * 0.6;
    final innerRect = RRect.fromRectAndCorners(
      Rect.fromCenter(center: Offset.zero, width: innerW, height: innerH),
      topLeft: Radius.circular(innerW * tl),
      topRight: Radius.circular(innerW * tr),
      bottomRight: Radius.circular(innerW * br),
      bottomLeft: Radius.circular(innerW * bl),
    );
    canvas.drawRRect(innerRect, Paint()..color = _innerColor);

    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _CatEarPainter old) =>
      avatarSize != old.avatarSize || padding != old.padding;
}
