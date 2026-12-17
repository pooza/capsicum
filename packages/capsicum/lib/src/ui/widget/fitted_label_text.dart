import 'package:flutter/material.dart';

/// 画面の幅がこれ未満なら、タブの列（横スクロール）で短い呼び名を使う (#1470)。
/// Material の compact（スマホの縦持ち）の上限に合わせた。
const double kCompactTabLabelMaxScreenWidth = 600;

/// 見出しの 1 行ラベル。[full] が収まれば [full]、収まらなければ [compact] を
/// 出す (#1470)。
///
/// ローカル TL の「このコミュニティ（#delmulin）」のように、広い場所では長い
/// 呼び名を、狭い見出しでは短い呼び名を使うためのもの。どちらも収まらない
/// ときは [compact] を省略記号で切る。
///
/// ⚠ 幅が決まっている場所（`Flexible` / `Expanded` の中）で使う。横に
/// スクロールする列のように幅が無限のところでは常に [full] になる。
class FittedLabelText extends StatelessWidget {
  const FittedLabelText({
    super.key,
    required this.full,
    required this.compact,
    this.style,
  });

  final String full;
  final String compact;
  final TextStyle? style;

  @override
  Widget build(BuildContext context) {
    Widget text(String s) =>
        Text(s, style: style, maxLines: 1, overflow: TextOverflow.ellipsis);
    if (full == compact) return text(full);
    return LayoutBuilder(
      builder: (context, constraints) => text(
        fitsInOneLine(
              context,
              full,
              style: style,
              maxWidth: constraints.maxWidth,
            )
            ? full
            : compact,
      ),
    );
  }
}

/// [text] が [maxWidth] の 1 行に収まるか。文字の拡大（`textScaler`）も見る。
bool fitsInOneLine(
  BuildContext context,
  String text, {
  TextStyle? style,
  required double maxWidth,
}) {
  if (maxWidth.isInfinite) return true;
  final painter = TextPainter(
    text: TextSpan(
      text: text,
      style: DefaultTextStyle.of(context).style.merge(style),
    ),
    maxLines: 1,
    textDirection: Directionality.of(context),
    textScaler: MediaQuery.textScalerOf(context),
  )..layout();
  final fits = painter.width <= maxWidth;
  painter.dispose();
  return fits;
}
