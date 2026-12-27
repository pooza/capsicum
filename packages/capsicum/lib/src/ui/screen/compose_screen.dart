import 'dart:async';
import 'dart:io';

import 'package:capsicum_backends/capsicum_backends.dart';
import 'package:capsicum_core/capsicum_core.dart';
import 'package:cross_file/cross_file.dart';
import 'package:desktop_drop/desktop_drop.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:path_provider/path_provider.dart';
import 'package:sentry_flutter/sentry_flutter.dart';

import '../../constants.dart';
import '../../model/account.dart';
import '../../model/image_overlay_layer.dart';
import '../../platform/now_playing/now_playing_provider.dart';
import '../../provider/account_manager_provider.dart';
import '../../provider/channel_provider.dart';
import '../../provider/instance_provider.dart';
import '../../provider/platform_providers.dart';
import '../../provider/preferences_provider.dart';
import '../../provider/server_config_provider.dart';
import '../../provider/timeline_provider.dart';
import '../../service/compose_draft_attachment.dart';
import '../../service/compose_draft_store.dart';
import '../../service/now_playing_artwork.dart';
import '../../service/post_account_idle_tracker.dart';
import '../../service/sentry_op_failure.dart';
import '../../url_helper.dart';
import '../../util/action_labels.dart';
import '../../util/emoji_url.dart';
import '../../util/exception_scrub.dart';
import '../../util/misskey_api_error.dart';
import '../../util/now_playing_formatter.dart';
import '../../util/post_text_length.dart';
import '../../util/reentrancy_guard.dart';
import '../../util/reply_target_gone.dart';
import '../../util/text_length.dart';
import '../../util/upstream_error_message.dart';
import '../../util/user_acct.dart';
import '../util/annict_link.dart';
import '../util/compose_draft_notice.dart';
import '../util/compose_reset.dart';
import '../util/compose_settings_display.dart';
import '../util/compose_template_display.dart';
import '../util/compose_text_style.dart';
import '../util/direct_recipients.dart';
import '../util/draft_display.dart';
import '../util/drive_description_sync.dart';
import '../util/hashtag_body.dart';
import '../util/image_crop_geometry.dart';
import '../util/livecure_snackbar.dart';
import '../util/pop_or_go.dart';
import '../util/post_account_confirm.dart';
import '../util/post_scope_display.dart';
import '../util/program_schedule_display.dart';
import '../util/provider_scope_carrier.dart';
import '../util/redraft_carry_over.dart';
import '../util/relative_time.dart';
import '../util/reply_compose_extra.dart';
import '../util/reply_mentions.dart';
import '../util/schedule_picker.dart';
import '../util/shortcode_warning_controller.dart';
import '../util/text_length_counter.dart';
import '../util/visible_timeline.dart';
import '../widget/account_multi_select_sheet.dart';
import '../widget/bottom_safe_area.dart';
import '../widget/content_parser.dart';
import '../widget/desktop_menu_model.dart';
import '../widget/direct_recipients_row.dart';
import '../widget/emoji_text.dart';
import '../widget/insert_picker_sheet.dart';
import '../widget/overflow_icon_row.dart';
import '../widget/quick_chooser_sheet.dart';
import '../widget/screen_menu.dart';
import '../widget/server_badge.dart';
import '../widget/stashed_drafts_sheet.dart';
import 'annict_record_screen.dart';
import 'drive_picker_screen.dart';
import 'image_crop_screen.dart';
import 'image_overlay_screen.dart';
import 'settings/account_settings_screen.dart';

/// compose セッションの引用元を解決する純粋部分 (#756)。
///
/// 新規引用 (`quoteTo`) を最優先し、無ければ引用付き投稿の「削除して再編集」
/// (`redraft.quote`) を引き継ぐ。redraft 分岐 (#703) が quote を取りこぼし、
/// 引用付き投稿を再編集すると引用が落ちていた不具合への対応。
@visibleForTesting
Post? resolveComposeQuote(Post? quoteTo, Post? redraft) =>
    quoteTo ?? redraft?.quote;

/// MFM 装飾タグ挿入 (#688) の純粋部分。選択範囲 (base/extent) を正規化し、
/// `$[tag 選択文字列]` を挿入した後のテキストとキャレット位置を返す。
///
/// - 後ろ向き (右→左) ドラッグ選択で `baseOffset > extentOffset` になっても
///   `TextSelection.start/end` の min/max で正規化するため `RangeError` を
///   投げない (#745)。
/// - 選択なし (offset == -1) は末尾挿入に倒す。
@visibleForTesting
({String text, int caret}) buildMfmInsertion(
  String text,
  int baseOffset,
  int extentOffset,
  String tag,
) {
  final sel = TextSelection(baseOffset: baseOffset, extentOffset: extentOffset);
  final start = sel.start < 0 ? text.length : sel.start;
  final end = sel.end < 0 ? text.length : sel.end;
  final selected = start != end ? text.substring(start, end) : '';
  final insertion = '\$[$tag $selected]';
  final newText = text.replaceRange(start, end, insertion);
  final caret = selected.isEmpty
      ? start +
            insertion.length -
            1 // 閉じ `]` の手前
      : start + insertion.length; // 囲んだ末尾
  return (text: newText, caret: caret);
}

class _MediaEntry {
  // トリミング (#577) で差し替えるため可変。drive ファイルは差し替えない。
  // ⚠ **直に代入しない。**差し替えは [replaceFile] / [applyOverlay] を通す
  // （レイヤの控えと辻褄を合わせるため・#1129）。
  XFile? file;
  final Attachment? driveFile;
  String description = '';
  bool sensitive = false;

  /// レイヤを焼き込む**前**の画像 (#1129)。レイヤを重ねていなければ null。
  ///
  /// ⚠ **[file] は焼き込み済み**（表示・投稿に使う）。再編集するときは必ず
  /// こちらを元画像として渡す。焼き込み済みの画像に [overlayLayers] を重ねると
  /// 同じレイヤが二重に乗る。
  XFile? overlaySource;

  /// [overlaySource] に重ねたレイヤ列（先頭が最背面）(#1129)。
  List<OverlayLayerSpec> overlayLayers = const [];

  /// ナウプレのジャケットとして足したときの出どころ（#1133）。それ以外は null。
  ///
  /// ⚠⚠ **「同じジャケットを 2 枚添付しない」は、いま並んでいる添付だけで見る**
  /// （#1329）。以前はフォームが別に集合を持っていて、**添付を外しても印が
  /// 残った**ので、外してから同じ曲で押し直すとジャケットが付かなかった。
  /// 添付そのものに持たせれば、外したときに印ごと消える。
  Uri? nowPlayingArtwork;

  _MediaEntry.local(XFile this.file) : driveFile = null;

  _MediaEntry.drive(Attachment this.driveFile)
    : file = null,
      description = driveFile.description ?? '',
      sensitive = false;

  /// 下書きから戻す (#1130)。
  ///
  /// ⚠ **実在の確認は済んでいる前提**（[resolveComposeDraftAttachments]）。
  /// ⚠⚠ **焼き込み前の画像が消えていた記述はレイヤを落として渡ってくる**ので、
  /// ここでは受け取ったものをそのまま持つ（`overlaySource` が null なら
  /// `overlayBase` は焼き込み済みの `file` に落ちる＝レイヤ無しの新規編集）。
  _MediaEntry.restored(ComposeDraftAttachment saved)
    : file = XFile(saved.path, name: saved.name, mimeType: saved.mimeType),
      driveFile = null,
      description = saved.description,
      sensitive = saved.sensitive,
      overlaySource = saved.overlaySourcePath == null
          ? null
          : XFile(saved.overlaySourcePath!),
      overlayLayers = saved.layers;

  bool get isDrive => driveFile != null;

  /// 下書きへ書き出す形 (#1130)。ドライブ添付は対象外なので null。
  ///
  /// ⚠ **焼き込み済みの [file] と控えの [overlaySource] を対で渡す。**片方だけ
  /// 残すと、次に開いたときに同じレイヤが二重に乗る（[replaceFile] の doc と
  /// 同じ理由）。
  ComposeDraftAttachment? toDraftAttachment() {
    final current = file;
    if (isDrive || current == null) return null;
    return ComposeDraftAttachment(
      path: current.path,
      name: current.name,
      mimeType: current.mimeType,
      overlaySourcePath: overlaySource?.path,
      layers: overlayLayers,
      description: description,
      sensitive: sensitive,
    );
  }

  /// 中身を別の画像へ差し替える（トリミング等）。
  ///
  /// ⚠⚠ **レイヤの控えを必ず捨てる。**差し替え後の画像に前のレイヤを重ねると
  /// **同じ文字やスタンプが二重に乗る**。⚠ トリミングでレイヤを保つ経路は
  /// [applyOverlay] のほう（焼き込み前の画像とレイヤの座標も一緒に切る・#1132）。
  /// ここへ来るのは、それができなかった回とレイヤの無い画像だけ。
  void replaceFile(XFile next) {
    file = next;
    overlaySource = null;
    overlayLayers = const [];
  }

  /// レイヤの編集結果を反映する (#1129)。
  ///
  /// [source] は**焼き込み前**の画像。2 回目以降の編集では最初の元画像のままで、
  /// 焼き込み結果に置き換わらない。
  void applyOverlay({
    required XFile source,
    required XFile baked,
    required List<OverlayLayerSpec> layers,
  }) {
    file = baked;
    overlaySource = source;
    overlayLayers = layers;
  }

  /// 次に編集画面へ渡す元画像。まだレイヤを重ねていなければ現在のファイル。
  XFile? get overlayBase => overlaySource ?? file;
}

/// 添付サイズ超過で reject したファイルの集約用 (#375)。
class _OversizeFile {
  final String name;
  final int size;
  final int limit;

  const _OversizeFile({
    required this.name,
    required this.size,
    required this.limit,
  });
}

/// 添付画像の編集メニュー ([_showAttachmentMenu], #769) の選択結果。
enum _AttachmentMenuAction { preview, crop, addOverlay, editDescription }

/// 添付 1 件ぶんのメニューコールバック束 (#941)。デスクトップメニューは添付ごとに
/// サブメニューを出すので、index を捕まえた 4 本を組にして持ち回る。
///
/// ⚠ **他のメニュー切り出しが `VoidCallback` を直に並べるなかで、ここだけ束を
/// class にしているのは意図的** (#982 で確認)。理由は 2 つ:
///
/// - **添付の数だけ組が要る。** 呼び出し側は `_attachmentCallbacks` という
///   `Map<int, AttachmentMenuCallbacks>` にキャッシュしており、同じ index には
///   毎回同じインスタンスを返す。#835 の値等価（打鍵のたびにメニューバーを
///   作り直さない）が成立するのは、束ごと使い回しているため。4 本を引数で
///   並べる形にすると、キャッシュ側で 4-tuple 相当を自前で持つことになる
/// - 他の切り出し（スレッド / ドライブ）は**画面に 1 組しかない**ので、直に
///   並べても同じ問題が起きない
class AttachmentMenuCallbacks {
  const AttachmentMenuCallbacks({
    required this.preview,
    required this.crop,
    required this.addOverlay,
    required this.editDescription,
  });

  final VoidCallback preview;
  final VoidCallback crop;
  final VoidCallback addOverlay;
  final VoidCallback editDescription;
}

/// AppBar のオーバーフローメニュー ([compose_screen] の actions) の選択結果。
/// 主 CTA の送信は独立した IconButton に残し、保存系（下書き保存・将来のテンプレート
/// 保存 #767）とプレビューを overflow に畳んで actions の飽和を防ぐ。
enum _ComposeMenuAction { saveDraft, saveTemplate, preview, reset }

/// 添付 1 件のデスクトップメニュー項目 (#941)。
///
/// 中身は `_showAttachmentMenu`（サムネタップのシート・#769）と同じ 4 つ。
/// **出し分けの条件もシートと同一**にする（#835）——「使えない操作をメニューにだけ
/// 見せない」ため。
///
/// ⚠ シートは条件に合わない項目を**隠す**が、こちらは**無効化して残す**。
/// メニューバー側の既存 2 画面（#912 スレッド / #939 ドライブ）が無効化で揃って
/// おり、動画の添付で「トリミング・回転が無い」より「あるが押せない」の方が
/// 理由を推測しやすいため。シートは指で触る面なので隠す方が妥当で、この非対称は
/// 意図的。
///
/// 削除は入れない（呼び出し側のコメント参照）。
///
/// コールバックを引数で受けるのは、画面全体を pump せずに出し分けを試験できる
/// ようにするため（条件が 3 つの bool で表せる。基準は `desktop_menu_model.dart`
/// の「画面メニュー貢献のテストの流儀」#960）。
@visibleForTesting
List<MenuEntry> buildAttachmentMenuEntries({
  required bool previewable,
  required bool croppable,
  required bool busy,
  required AttachmentMenuCallbacks callbacks,
}) => [
  // ⚠ **4 つとも `…` が付く。** いずれも選ぶとさらに UI が開く（前 3 つは全画面、
  // 説明 (ALT) はダイアログ）。規約は `drive_manager_screen.dart` の
  // [buildDriveMenuEntries] が正本。**シート側 ([_showAttachmentMenu]) には
  // 付けない** — あちらは項目そのものが操作で、開くことを予告する必要がない。
  MenuActionEntry(
    label: '拡大して確認…',
    icon: Icons.zoom_in,
    onSelected: (busy || !previewable) ? null : callbacks.preview,
  ),
  MenuActionEntry(
    label: 'トリミング・回転…',
    icon: Icons.crop_rotate,
    onSelected: (busy || !croppable) ? null : callbacks.crop,
  ),
  MenuActionEntry(
    // ⚠ **入口はできることを書き、画面は「レイヤー」** (#1178・2026-09-27 pooza)。
    // 絵は編集画面の一覧トグルと同じ `layers_outlined` に揃えて、入口と一覧を
    // 目でつなぐ（`Icons.title` は文字入れだけの機能に見えていた）。
    // ⚠ デスクトップのメニューは 1 行の見出しだけで補足を置けないので、
    // **見出しだけで伝わる名前**にしてある（モバイルのシートとも揃える）。
    label: '文字・スタンプ・画像を重ねる…',
    icon: Icons.layers_outlined,
    onSelected: (busy || !croppable) ? null : callbacks.addOverlay,
  ),
  MenuActionEntry(
    label: '説明 (ALT)…',
    icon: Icons.subtitles_outlined,
    onSelected: busy ? null : callbacks.editDescription,
  ),
];

/// 添付画像を原寸で確認するためのフルスクリーンビューア (#660)。トリミング結果も
/// 含めて投稿前に原寸で確認でき、ピンチ / ダブルタップでズームできる。編集操作は
/// サムネタップの編集メニュー（[_showAttachmentMenu], #769）へ集約したため、この
/// 画面は閲覧専用。
class _AttachmentPreviewScreen extends StatelessWidget {
  const _AttachmentPreviewScreen({required this.image});

  final ImageProvider image;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
      ),
      body: InteractiveViewer(
        minScale: 1,
        maxScale: 5,
        child: Center(
          child: Image(
            image: image,
            fit: BoxFit.contain,
            errorBuilder: (_, _, _) => const Center(
              child: Icon(Icons.broken_image, color: Colors.white, size: 48),
            ),
          ),
        ),
      ),
    );
  }
}

/// 語字 (Unicode の Letter / Number / アンダースコア)。トリガ直前がこれ以外
/// なら「語の先頭」とみなす。
final RegExp _composeWordChar = RegExp(r'[\p{L}\p{N}_]', unicode: true);

/// カーソル位置から後方へ走査し、補完トリガ ([trigger] = `@` / `#` / `:`) の
/// 直後クエリ文字列を返す。トリガ語でなければ null。
///
/// トリガが発火するのは「文頭」または「直前文字が語字でない」場合のみ。
/// 旧実装は半角空白 / 改行 / 文頭のみを境界としていたため、日本語の
/// 「。@user」「）#tag」全角空白・タブ等の直後で不発だった (#581 観点1)。
/// 語字を除外する形なので `foo@bar`(メール) や `12:34`(時刻) を誤発火しない
/// 旧来の意図は維持される。State から切り出した純粋関数 (テスト対象)。
String? composeTriggerQuery({
  required String text,
  required int cursor,
  required String trigger,
}) {
  if (cursor < 0 || cursor > text.length) return null;
  var start = cursor - 1;
  while (start >= 0) {
    final ch = text[start];
    if (ch == trigger) {
      if (start == 0 || !_composeWordChar.hasMatch(text[start - 1])) {
        final query = text.substring(start + 1, cursor);
        return query.isNotEmpty ? query : null;
      }
      return null;
    }
    // クエリ内に空白系が現れたらトリガ語ではない。半角/全角空白・改行・
    // タブ・CR を区切りとして扱う (#581 観点1: 全角空白等への拡張)。
    if (ch == ' ' || ch == '　' || ch == '\n' || ch == '\r' || ch == '\t') {
      return null;
    }
    start--;
  }
  return null;
}

/// ひらがな (劇中ワードの「読み」入力とみなす文字)。長音符 ー (U+30FC) と
/// 繰り返し記号 ゝゞ も読みの一部として連続に含める。
final RegExp _composeHiraganaChar = RegExp(r'[ぁ-ゖゝゞー]');

/// 本文インライン読み補完 (#685) の発火クエリ。`@`/`#`/`:` と違いひらがなには
/// 専用トリガ文字が無いため、カーソル直前に連続する確定済みひらがなそのものを
/// トリガとし、それを読みとして word/suggest に渡す (発火方式は pooza 判断
/// 2026-06-26 = 「ひらがな連続自動検出」)。
///
/// - [minLength] 文字未満の短い連続は「いま」「きみ」等の通常語との誤発火が
///   多いので null（既定 [composeReadingMinLength]）。
/// - カーソル直後にもひらがなが続く（語の途中を編集中）なら末尾入力ではない
///   ので null。タイプ末尾でのみ補完する。
/// - IME 変換中 (composing) の抑止は呼び出し側 (_onTextChanged) が担う。
///
/// 既知の制約: 「技はせんか…」のように読みの直前に助詞 (は/が/を/の 等) が
/// ひらがなで続くと、それも連続に含めて送ってしまう。読み単体を切り出す境界が
/// 無いためで、word/suggest が当たらなければ候補が出ないだけ (graceful)。漢字・
/// カタカナ・句読点・文頭で始まる読みは正しく拾える。将来 #687 (辞書一括取得 +
/// ローカル絞り込み) でローカル側のあいまい一致を入れる余地がある。
/// State から切り出した純粋関数 (テスト対象)。
const composeReadingMinLength = 3;

String? composeReadingQuery({
  required String text,
  required int cursor,
  int minLength = composeReadingMinLength,
}) {
  if (cursor < 0 || cursor > text.length) return null;
  if (cursor < text.length && _composeHiraganaChar.hasMatch(text[cursor])) {
    return null;
  }
  var start = cursor;
  while (start > 0 && _composeHiraganaChar.hasMatch(text[start - 1])) {
    start--;
  }
  final run = text.substring(start, cursor);
  if (run.runes.length < minLength) return null;
  return run;
}

class ComposeScreen extends ConsumerStatefulWidget {
  final Post? redraft;
  final Post? replyTo;
  final Post? quoteTo;
  final String? channelId;
  final String? channelName;
  final String? sharedText;
  final String? initialText;

  /// サーバー下書き（Misskey `notes/drafts`）から復元する場合の元下書き (#174)。
  /// 本文・CW・公開範囲・添付を prefill し、投稿成功時に元下書きを削除する。
  final Draft? restoreDraft;

  /// 投稿テンプレートから書き始める場合の適用テンプレート (#767)。本文・CW を
  /// prefill する（新規画面なので上書き確認は不要）。テンプレート管理画面から
  /// 「このテンプレで投稿」する導線で使う。
  final ComposeTemplate? template;

  /// 本文の末尾に置くハッシュタグ（`#` を除いたタグ名の列）(#1172)。
  ///
  /// ハッシュタグの TL（タブ UI の画面・デッキのカラム）から新規投稿を開いたときに、
  /// そのタグを引き継ぐためのもの。⚠ **カーソルは本文の先頭に置く**（タグを消さずに
  /// 書き始められるように・`docs/deck-ui-plan.md` 決定済み事項 10）。
  ///
  /// ⚠ **spec（`c%2B%2B` / `a+b`）を渡さない** (#1159)。`HashtagQuery.parse(spec).tagsToPost`
  /// を渡す。タグの区切り・`#` の付け方は [SimplePostBar] の送信と揃える。
  final List<String> hashtags;

  /// 開いたらすぐ、再生中の曲を本文へ入れる（「ナウプレで新規投稿」・#1300）。
  ///
  /// ⚠ 保存済みの下書きは復元しない（入れたナウプレの上に載ると、どちらが本文か
  /// 決まらなくなる）。先にあった書きかけは、保存するときに退避する (#1480)。
  final bool insertNowPlaying;

  /// 返信がチャンネルの外に出るときの、押した場所のチャンネル名 (#1380)。
  /// 名前が不明なら空文字・出ないなら null。
  ///
  /// Misskey のチャンネルの中のリノートから返信すると、返信先はリノートの中身に
  /// なり、返信は中身のチャンネル（無ければチャンネルの外）に入る（サーバーの
  /// 仕様）。送る前に分かるよう出す注意書きの文面。判定と文面は
  /// `reply_compose_extra.dart`。
  final String? replyLeavesChannel;

  const ComposeScreen({
    super.key,
    this.redraft,
    this.replyTo,
    this.quoteTo,
    this.channelId,
    this.channelName,
    this.sharedText,
    this.initialText,
    this.restoreDraft,
    this.template,
    this.hashtags = const [],
    this.insertNowPlaying = false,
    this.replyLeavesChannel,
  });

  @override
  ConsumerState<ComposeScreen> createState() => _ComposeScreenState();
}

class _ComposeScreenState extends ConsumerState<ComposeScreen>
    with WidgetsBindingObserver {
  final _controller = ShortcodeWarningController();
  final _cwController = TextEditingController();

  /// 下のツールバーのアイコン列（狭い幅で横スクロールする側）(#1167)。
  ///
  /// ⚠ `Scrollbar` と `SingleChildScrollView` が**同じものを共有する**必要がある
  /// ので、画面側で持って [ScrollingIconRow] へ渡す（別々だと assert で落ちる）。
  final _toolbarScroll = ScrollController();
  final List<_MediaEntry> _attachments = [];
  // OS のファイラーからのドラッグ中だけ true。ドロップ可能なことを示す
  // ハイライト表示に使う (#571)。デスクトップ以外では発火しない。
  bool _dragging = false;

  /// 公開範囲 (#1043)。
  ///
  /// ⚠⚠ **外から来た値を勝手に丸めない。**下書きの復元・redraft・返信元の
  /// 引き継ぎ・サーバー既定など、ピッカーを経由せず入る経路が 5 つある。
  /// 一時はここで「送れない範囲」を `followersOnly` へ丸めていたが、
  /// **2 通りに有害だった**（リリース前レビューで検出）:
  ///
  /// 1. **指名への返信が必ず 400 で落ちる。**Misskey の `NoteCreateService` は
  ///    `reply.visibility === 'specified' && data.visibility !== 'specified'`
  ///    を拒否する。**指名への返信は指名でしか送れない**
  /// 2. ⚠⚠ **自分の指名ノートの redraft が、DM をフォロワー全員へ広げる。**
  ///    返信関係が無いのでサーバーは弾かず、そのまま followers 宛に出る
  ///
  /// ⚠ **「誰にも届かない」という丸めの前提自体が誤りだった。**返信については
  /// サーバーが返信先の作者を `visibleUsers` へ自動補完する
  /// （`NoteCreateService.ts` の `data.visibleUsers.push(...)`）ので、
  /// `visibleUserIds` を送らなくても**正しく相手に届いていた**。誰にも届かない
  /// のは**返信でない指名投稿**だけ。
  ///
  /// したがって現在は **丸めず、送れない状況では送信を止める**
  /// （[_unsendableScopeReason]）。⚠ **広げる方向の自動補正はしない。**
  PostScope _scope = PostScope.public;

  /// 利用者が**自分で操作した**設定の名前 (#1195)。下書きへ一緒に保存する。
  ///
  /// ⚠⚠ **[_scope] に値が入っていることは「選んだ」を意味しない。**フォームを
  /// 開いた時点でアカウントの既定が入るので、**公開範囲に触らず本文だけ打っても
  /// 保存される**。それを選択として戻すと、サーバー側で既定を変えても古い値が
  /// 残り続ける（#1185 が反映されない）。
  final _chosen = <String>{};

  /// 閲覧注意の `false` を**明示的に送れるか** (#1194)。サーバーが
  /// `source.sensitive` を返したときだけ true。
  ///
  /// ⚠⚠ **既定が true の利用者は、送らないと閲覧注意を外せない**（省くと
  /// サーバー既定が当たる）。⚠ **常に送る形にはできない** —— `source` を返さない
  /// サーバーでは、いままで効いていた「サーバー既定に任せる」が壊れる。
  bool _sensitiveExplicit = false;

  /// アカウントの既定（サーバー側の投稿設定）をフォームへ入れる (#1194)。
  ///
  /// ⚠ **まっさらな新規投稿の枝からしか呼ばない。**返信・引用・再編集・下書きの
  /// 復元は「その投稿の値」を引き継ぐ側で、既定より強い。
  ///
  /// ⚠⚠ **言語はここでは入れない。**`initState` の時点では `Localizations` が
  /// まだ使えないので、post-frame で「サーバー既定 → 無ければ端末ロケール」の
  /// 順に決める（下の `addPostFrameCallback`）。
  void _applyAccountDefaults() {
    final user = ref.read(currentAccountProvider)?.user;
    if (user == null) return;
    // ⚠ 簡易投稿バーと同じ関数で読む (#1457)。
    final defaults = accountDefaultScope(
      user,
      ref.read(currentAdapterProvider),
      fallback: _scope,
    );
    _scope = defaults.scope;
    _localOnly = defaults.localOnly;
    // ⚠ **知らない値は無視する。**上流が増やした policy を素通しで入れると、
    // メニューに無い値が選択済みとして残る（再編集の引き継ぎと同じ守り）。
    final quotePolicy = user.defaultQuotePolicy;
    if (quotePolicy != null && quoteApprovalLabels.containsKey(quotePolicy)) {
      _quoteApprovalPolicy = quotePolicy;
    }
    if (user.defaultSensitive != null) {
      _sensitiveEnabled = user.defaultSensitive!;
      // 既定を読めた ＝ `false` を明示して送れる。
      _sensitiveExplicit = true;
    }
    // CW 欄を最初から開く (#1322・Mastodon 5.0〜)。⚠ 開くのは欄だけで、文字を
    // 入れなければ CW も閲覧注意も付かない（[_effectiveSensitive]）。
    if (user.defaultSpoilerField == true) _cwEnabled = true;
    // 「入力を空にする…」で戻す先 (#1368)。
    _defaultSensitive = user.defaultSensitive;
    _defaultSpoilerField = user.defaultSpoilerField == true;
  }

  /// 返信・引用で、元の投稿の「ローカルのみ」を引き継ぐ (#1440)。
  ///
  /// ⚠⚠ **公開範囲だけ引き継いで、これを落とすと連合に出る。**Akkoma の
  /// ローカルのみの投稿への返信が `public` で出ていた（#1440 の 1）。Misskey は
  /// サーバーが返信・引用を強制的にローカルのみにする（`NoteCreateService`）が、
  /// Akkoma はしない。⚠ 送れないサーバーでは引き継がない（送ると 422）。
  void _inheritLocalOnly(Post original) {
    if (!original.localOnly) return;
    final adapter = ref.read(currentAdapterProvider);
    if (!localOnlyAllowedWith(adapter, _scope)) return;
    _localOnly = true;
  }

  /// [_applyAccountDefaults] で当てた既定 (#1368)。当てない開き方では null / false。
  bool? _defaultSensitive;
  bool _defaultSpoilerField = false;

  /// 開いた時点の値。「入力を空にする…」で戻す先 (#1368)。initState の終わりで
  /// 控え、言語だけは最初のフレームで控え直す。
  late ComposeOpening _opening;

  /// 「入力を空にする…」の確認を出している間か (#1368)。ショートカット
  /// （⇧⌘K / Ctrl+Shift+K）はダイアログを開いたままでも届くので、続けて押すと
  /// 確認が重なる。
  bool _confirmingReset = false;

  /// ⚠ **この投稿が返信として送られるか (#1113)。**
  ///
  /// 送信側と同じ判定を使う。⚠ **`widget.replyTo != null` で見ない** — redraft
  /// で引き継いだ返信先が漏れる（それが #1113 の形）。⚠ **元投稿の取得を
  /// 待たない**ので、開いた瞬間から正しい。
  bool get _isReply => _inReplyToId != null;

  /// 送信する返信先。表示・送信・公開範囲の判定はすべてここを通す。
  String? get _inReplyToId => resolveComposeInReplyToId(
    widget.replyTo,
    widget.redraft,
    redraftReplyDropped: _redraftReplyDropped,
  );

  /// タイトルと入力欄のヒントに出す「何を書いているか」(#1336)。
  ///
  /// ⚠ build の中から呼ぶ（投稿の呼称を watch する）。引用は送信と同じ
  /// [_quotedPost] で見る（再編集で引き継いだ引用も含む）。
  String _composeActionLabel() => composeActionLabel(
    isReply: _isReply,
    isQuote: _quotedPost != null,
    postLabel: ref.watch(postLabelProvider),
  );

  /// 引き継いだ返信先をユーザーがやめた (#1113)。
  ///
  /// 返信先が消えているとサーバーは送信を拒否する（Mastodon は 404・Misskey は
  /// `NO_SUCH_REPLY_TARGET`）。やめる手段が無いと、本文をコピーして新規作成へ
  /// 貼り直すしかなかった。⚠ **戻す操作は置いていない**（やめたら画面を開き直す）。
  bool _redraftReplyDropped = false;

  void _dropRedraftReply() {
    setState(() => _redraftReplyDropped = true);
    // ⚠ 書きかけの置き場も替える。消えた投稿の置き場に残すと、開き直せない。
    _draftStore.moveTo(ComposeDraftStore.slotFor(quoteId: _quotedPost?.id));
    _scheduleDraftSave();
  }

  /// 返信先の元投稿。表示にだけ使う。
  ///
  /// ⚠ **null でも返信として送られる**ことがある（redraft で取得に失敗した
  /// とき）。**送信の可否をこれで判断しない。**
  Post? get _replyToPost => widget.replyTo ?? _redraftReplyTo;

  /// redraft で引き継いだ返信先を取りに行った結果 (#1113)。
  Post? _redraftReplyTo;

  /// 取得に失敗した / まだ返ってきていない。
  bool _redraftReplyToUnavailable = false;

  /// 指名（Misskey の `specified`）の宛先 (#1161 / #1165)。利用者の id → 利用者。
  ///
  /// 値は id からサーバーへ問い合わせて入れる。**取れるまで・取れなかった回は
  /// null**（そのあいだも宛先としては有効で、外すこともできる）。並び順は
  /// 足した順。
  ///
  /// ⚠⚠ **画面の「宛先」の行に、ここに居る全員が出ている。**以前は宛先を見る
  /// 手段が無く、返信先の宛先を引き継ぐと「本文から消した人にも届く」ことに
  /// なったので、引き継ぎごと外していた（v1.66 のレビュー）。見えていて外せる
  /// ようになったので、引き継ぐ。
  final _recipients = <String, User?>{};

  /// 問い合わせ中の宛先の id。
  final _recipientsLoading = <String>{};

  /// 宛先を利用者の id の一覧で渡すサーバーか（Misskey）。
  ///
  /// ⚠ Mastodon は本文のメンションで宛先が決まり、adapter もこの値を読まない。
  /// ⚠ アダプタの型では見ない (#1267)。答えを知っているのはアダプタの側。
  bool get _usesRecipientList =>
      ref.read(currentAdapterProvider)?.capabilities.directRecipientsAsIdList ??
      false;

  /// 指名で送るときに渡す宛先。指名でなければ空。
  List<String> get _visibleUserIds => directRecipientIdsToSend(
    scope: _scope,
    recipientIds: _recipients.keys,
    me: ref.read(currentAccountProvider)?.user,
  );

  /// 外せない宛先（返信先の投稿者。サーバーが必ず足す）。
  String? get _lockedRecipientId => lockedDirectRecipientId(
    replyTo: _replyToPost,
    me: ref.read(currentAccountProvider)?.user,
  );

  /// 開いたときの宛先を入れ、名前とアイコンを取りにいく (#1165)。
  void _initRecipients(Draft? restoreDraft) {
    if (!_usesRecipientList) return;
    final replyTo = widget.replyTo;
    final ids = initialDirectRecipientIds(
      replyTo: replyTo,
      redraft: widget.redraft,
      draftRecipientIds: restoreDraft?.visibleUserIds ?? const [],
      me: ref.read(currentAccountProvider)?.user,
    );
    for (final id in ids) {
      // 返信先の投稿者は、問い合わせなくても手元に居る。
      _recipients[id] = replyTo != null && replyTo.author.id == id
          ? replyTo.author
          : null;
    }
    for (final id in ids) {
      if (_recipients[id] == null) unawaited(_resolveRecipient(id));
    }
  }

  /// 宛先 1 人の名前とアイコンを取る。⚠ 取れなくても宛先からは外さない
  /// （届くことは変わらないので、見えなくするほうが害が大きい）。
  Future<void> _resolveRecipient(String id) async {
    final adapter = ref.read(currentAdapterProvider);
    if (adapter == null) return;
    _recipientsLoading.add(id);
    try {
      final user = await adapter.getUserById(id);
      if (!mounted || !_recipients.containsKey(id)) return;
      setState(() => _recipients[id] = user);
    } catch (e) {
      debugLogException('capsicum: direct recipient lookup failed', e);
    } finally {
      _recipientsLoading.remove(id);
      if (mounted) setState(() {});
    }
  }

  void _removeRecipient(String id) {
    if (id == _lockedRecipientId) return;
    setState(() => _recipients.remove(id));
    // 宛先も下書きに入る (#1264)。外したことを保存しないと、次に開いたときに戻る。
    _scheduleDraftSave();
  }

  /// 利用者を検索して宛先に足す。
  Future<void> _addRecipients() async {
    final me = ref.read(currentAccountProvider)?.user;
    final picked = await showAccountMultiSelectSheet(
      context,
      // ⚠ 既に入っている人と自分は選べないようにする。
      excludeIds: {..._recipients.keys, ?me?.id},
    );
    if (picked == null || picked.isEmpty || !mounted) return;
    setState(() {
      for (final user in picked) {
        _recipients[user.id] = user;
      }
    });
    _scheduleDraftSave();
  }

  Future<void> _loadRedraftReplyTo(String id) async {
    final adapter = ref.read(currentAdapterProvider);
    if (adapter == null) return;
    try {
      final post = await adapter.getPostById(id);
      if (!mounted) return;
      // ⚠ **送信の失敗で「返信先が消えている」と分かった後なら上書きしない。**
      // 取得が遅れて着くと、プレビューが復活して ✕ の付いた注記が隠れる
      // （v1.64 のリリース前レビュー）。
      if (_redraftReplyToUnavailable) return;
      setState(() => _redraftReplyTo = post);
      // ⚠ 返信先が分かったので、投稿者（外せない宛先）の名前も入れておく (#1165)。
      // 再編集では宛先に投稿者を足さない（元の投稿の宛先だけ）が、元の宛先に
      // 居れば、ここで問い合わせずに済む。
      if (_recipients.containsKey(post.author.id) &&
          _recipients[post.author.id] == null) {
        setState(() => _recipients[post.author.id] = post.author);
      }
    } catch (e) {
      // ⚠ **失敗しても送信は成立する。**プレビューが出ないだけなので、
      // ユーザーの操作は止めない。1 行の注記へ落とす。
      debugLogException('capsicum: redraft reply-to fetch failed', e);
      if (!mounted) return;
      setState(() => _redraftReplyToUnavailable = true);
    }
  }

  /// 現在の公開範囲では送れない理由。送れるなら null (#1043)。
  ///
  /// ⚠ **「宛先を作れない指名」だけを止める。**返信なら宛先はサーバーが補完
  /// するので送れる。redraft / 下書き復元 / サーバー既定で入った指名は、
  /// 宛先が無いので**誰にも届かない** — だからといって広い範囲へ倒さず、
  /// ユーザーに選び直してもらう。
  String? get _unsendableScopeReason {
    final adapter = ref.read(currentAdapterProvider);
    // ⚠ 宛先を一覧で渡すサーバー（Misskey）は、**宛先が空かどうか**で決める
    // (#1165)。宛先の画面ができたので、「指定する画面がありません」ではなくなった。
    if (_usesRecipientList) {
      return directRecipientsProblem(
        scope: _scope,
        hasRecipients: _recipients.isNotEmpty,
        isReply: _isReply,
        replyTargetIsSelf: _replyTargetIsSelf,
        directLabel: postScopeLabel(PostScope.direct, adapter),
      );
    }
    // 宛先を本文のメンションで決めるサーバー（Mastodon）には、「宛先を作れない
    // 指名」が無い。以前あった別の判定は、どのサーバーでも通らなくなっていた
    // ので消した (#1267)。
    return null;
  }

  /// 返信先が**自分の投稿だと分かっている**か (#1117-B)。
  ///
  /// ⚠ **分からないときは false**（＝送信を止めない）。返信先の取得は redraft で
  /// 失敗しうるし（`_redraftReplyToUnavailable`）、そこで止めると「他人への返信を
  /// 送れない」を大量に作る。⚠ **止めるのは確実に困る場合だけ。**
  bool get _replyTargetIsSelf {
    final authorId = _replyToPost?.author.id;
    if (authorId == null) return false;
    final me = ref.read(currentAccountProvider)?.user.id;
    return me != null && authorId == me;
  }

  bool _cwEnabled = false;
  bool _sensitiveEnabled = false;
  bool _sending = false;
  // ナウプレ取得の in-flight ガード (#466)。取得（D-Bus 走査 / SMTC メソッド
  // チャンネル）には体感できる時間がかかりうるため、連打で複数取得が並行して
  // 本文に同じナウプレが多重 append されるのを防ぐ。
  bool _insertingNowPlaying = false;
  bool _localOnly = false;
  DateTime? _scheduledAt;
  // サーバー下書きから復元した場合の元下書き id (#174)。投稿成功時に削除する。
  String? _restoredDraftId;
  String? _language;
  List<User> _mentionSuggestions = [];
  List<String> _hashtagSuggestions = [];
  Timer? _mentionDebounce;

  // サジェスト取得の世代カウンタ (#581 観点2)。debounce 後に走るサーバー検索は
  // in-flight キャンセルできないため、発火ごとに採番し await 解決時に最新世代
  // でなければ後着レスポンスを破棄する。古いクエリの結果が新しい候補を上書き
  // する race を防ぐ。絵文字はローカル絞り込みのため対象外。
  int _mentionFetchGen = 0;
  int _hashtagFetchGen = 0;

  // インライン絵文字補完 (#308)。デスクトップ実況用途で「キーボードから手を
  // 離さずカスタム絵文字を入れる」ことを主目的にする。サーバー側で
  // CustomEmojiSupport を実装しているアダプタのみ対象。
  List<CustomEmoji> _emojiSuggestions = [];
  List<CustomEmoji>? _allEmojis;

  // インライン読み補完 (#685)。確定済みひらがなの連続を「読み」とみなし、
  // モロヘイヤ word/suggest で劇中ワード候補をインライン表示する。
  // `features.word_suggest` 対応サーバーのみ発火。サーバー往復のため
  // mention/hashtag と同じ debounce (_mentionDebounce) + 世代ガードに乗せる。
  List<WordSuggestion> _wordSuggestions = [];
  int _wordFetchGen = 0;

  // Quote approval policy (Mastodon 4.5+)
  String? _quoteApprovalPolicy;

  /// この画面の入力を端末に自動保存するか。
  ///
  /// ⚠ **サーバーの下書きから開いたとき以外はすべて true** (#1480)。以前は
  /// まっさらな新規投稿だけで、返信・引用・再編集・投稿バーから広げたときに書いた
  /// 本文が黙って消えていた。置き場の分け方は [ComposeDraftStore]。
  ///
  /// サーバーの下書き (#174) は別の機能で、内容はサーバーに残っている。
  bool _draftAutoSave = false;

  /// 開いた時点の入力 (#1480)。ここから何も変えていなければ保存しない。
  late ComposeDraft _openingDraft;

  /// 何も変えていなくても保存するか (#1480)。
  ///
  /// ⚠ 削除して再編集では、開いた時点で元の投稿がもう無い。変えずに閉じても、
  /// 保存しなければ文面が失われる。
  bool _saveUnchanged = false;

  /// 書きかけを戻した直後の入力。まだ保存していない間だけ持つ。
  ComposeDraft? _restoredDraft;

  /// 退避してある、ほかの書きかけ (#1480)。
  List<StashedComposeDraft> _stashedDrafts = const [];
  // ローカル自動保存の永続化 (#966)。「破棄したあとは書き戻さない」判定を
  // 含めてストア側が持つ。
  //
  // ⚠ **スロットはアカウント別** (#964)。単一グローバルスロットだと、A アカウント
  // で書きかけた本文が B アカウントの新規投稿画面に出てくる。`late` なのは、
  // アカウントが決まる `initState` 以降でしか key を作れないため。
  late final ComposeDraftStore _draftStore;

  /// 最後に自動保存できた時刻 (#964)。null は「まだ保存していない」。
  /// 「保存されているタイミングがわかりづらい」という報告への回答で、
  /// 入力欄の下に「自動保存 12:34」として常時出す。
  DateTime? _draftSavedAt;

  /// 保存の失敗をこの画面で 1 度でも伝えたか (#1011)。自動保存は打鍵のたびに
  /// 走るので、同じ snackbar を出し続けない。
  bool _draftSaveFailureNotified = false;

  /// 別の画面がこの下書きスロットを片づけたか (#1012)。
  ///
  /// 同じアカウントで compose を 2 枚開き、片方が投稿すると `clear` でスロット
  /// の世代が進む。#969 の設計上こちらの画面は**二度と書き戻さない**ので、
  /// 「自動保存 12:34」を出したままにすると、書き続けている本文まで保存されて
  /// いるように読める。true の間は時刻の代わりに停止していることを出す。
  bool _draftSuperseded = false;

  /// 進行中の取消の消去 (Codex P2 / PR #1013)。[_saveDraft] はこれを待ってから
  /// 書く。**保存と消去が並行に走ると、消去が保存直後の本文を消す。**
  Future<void>? _draftClearing;

  /// 復元した下書きを画面に書き戻したか (#964)。true の間だけ「前回の入力を
  /// 復元しました／取消」のバナーを出す。**復元されたことも伝わっていない**
  /// のが「わかりづらい」のもう半分の原因だった。
  bool _draftRestoredNotice = false;

  /// 「取消」で戻すための、復元前の状態 (#964)。復元は開くたびに
  /// 黙って本文を書き戻すので、意図しない復元を 1 タップで捨てられるようにする。
  ComposeDraft? _draftBeforeRestore;

  /// 入力停止から自動保存までの猶予 (#964)。「離れたとき」(#966) だけだと
  /// アプリの強制終了で取りこぼす。長すぎると保存前に落ち、短すぎると打鍵の
  /// たびに書くので、体感で「少し止まったら」の 3 秒にした。
  static const _draftDebounce = Duration(seconds: 3);
  Timer? _draftDebounceTimer;
  // 復元 (#966) が完了したか。initState の `_restoreDraft` は非同期で、
  // SharedPreferences のロード前に画面を閉じると、離脱時保存 (#966) が空文字を
  // 書いて保存済み下書きを消しうる。復元完了まで保存を保留してこの窓を塞ぐ
  // (#969)。復元は initState で必ず走るので、実操作でここが false のまま save に
  // 到達するのはプロセス初回の prefs ロード中だけ。
  bool _draftRestored = false;

  /// 保存済みの下書きにあったが、**画面へ戻せなかった**添付の控え
  /// （リリース前レビューの Codex P1・2026-10-06）。
  ///
  /// ⚠⚠ **自動保存のたびに載せ直す**（[_saveDraft]）。添付の実在確認が例外で
  /// 落ちた回は `_attachments` が空のままなので、そのまま保存すると**下書きの
  /// 添付のパスとレイヤの控えが消える**。⚠ 通常は空。
  ///
  /// ⚠ 下書きを消したとき（投稿・取消）には一緒に捨てる（[_clearDraft]）。
  List<ComposeDraftAttachment> _unrestoredDraftAttachments = const [];

  /// Misskey は親投稿のチャンネルにぶら下げるのが Web UI 期待挙動。呼び出し側
  /// (post_tile / notification_tile) は replyTo / redraft / quoteTo だけ
  /// 渡してくるので、ここでフォールバックして全経路で継承する
  /// (#378 / #384 / #401)。
  String? get _effectiveChannelId =>
      widget.channelId ??
      widget.redraft?.channelId ??
      widget.replyTo?.channelId ??
      widget.quoteTo?.channelId;
  String? get _effectiveChannelName =>
      widget.channelName ??
      widget.redraft?.channelName ??
      widget.replyTo?.channelName ??
      widget.quoteTo?.channelName;

  /// 引用元の投稿。新規引用 (quoteTo) と、引用付き投稿の「削除して再編集」
  /// (redraft.quote) を同一経路で扱う。redraft 分岐 (#703) が quote を
  /// 引き継いでおらず引用が落ちていた取りこぼしへの対応 (#756)。
  Post? get _quotedPost => resolveComposeQuote(widget.quoteTo, widget.redraft);

  // Poll state
  bool _pollEnabled = false;
  final List<TextEditingController> _pollControllers = [
    TextEditingController(),
    TextEditingController(),
  ];
  bool _pollMultiple = false;
  int _pollExpiresIn = 86400; // 1 day in seconds

  static const _quoteApprovalIcons = {
    'public': Icons.public,
    'followers': Icons.lock_outline,
    'nobody': Icons.block,
  };

  /// 言語の選択肢。⚠ **現在値は必ず含める**（[_scopeItems] と同じ理由）。
  ///
  /// 削除して再編集で引き継いだ言語（#1113）や端末ロケールが 9 言語の外
  /// （Mastodon は `it` / `zh-TW` なども保存する）だと、`DropdownButton` に
  /// items に無い value を渡すことになり、debug は赤画面・release は空欄に
  /// なっていた（v1.64 のリリース前レビュー）。⚠ **値は捨てない** —— 捨てると
  /// 送られる言語が黙って変わる。知らない言語はコードをそのまま出す。
  Map<String, String> get _languageEntries {
    final current = _language;
    if (current == null || composeLanguageOptions.containsKey(current)) {
      return composeLanguageOptions;
    }
    return {...composeLanguageOptions, current: current};
  }

  /// 公開範囲のドロップダウンに並べる値。
  ///
  /// 送る手段のある範囲だけを出す (#1043)。⚠ **ただし現在値は必ず含める。**
  /// 返信・redraft 等で「指名」が入っていることがあり、items に無い値を
  /// DropdownButton に渡すと assert で落ちる。並び順は PostScope.values に
  /// 揃えたいので、`selectableScopes` に足すのではなく values 側で絞る。
  ///
  /// ⚠⚠ **`items` と `selectedItemBuilder` の両方がここを通ること** (#1167)。
  /// `DropdownButton` は 2 つの**長さが一致していることを前提**にしており
  /// （`selectedItemBuilder` は items と同じ順で引かれる）、絞り込みを片方だけに
  /// 書くと**閉じているボタンに別の範囲の名前が出る**。しかも範囲が 1 つだけの
  /// サーバーでは食い違わないので、**テストでも手元でも気づけない。**
  ///
  /// ⚠ Akkoma では末尾に「ローカル限定」が付く (#1458・[scopeChoices])。
  List<ScopeChoice> _scopeValues(WidgetRef ref) {
    final adapter = ref.read(currentAdapterProvider);
    final selectable = selectableScopes(adapter);
    return scopeChoices(
      adapter,
      PostScope.values.where((s) => selectable.contains(s) || s == _scope),
    );
  }

  /// いま選ばれている選択肢 (#1458)。
  ScopeChoice _currentScopeChoice(BackendAdapter? adapter) =>
      currentScopeChoice(adapter, _scope, localOnly: _localOnly);

  List<DropdownMenuItem<ScopeChoice>> _scopeItems(WidgetRef ref) {
    final adapter = ref.read(currentAdapterProvider);
    return _scopeValues(ref).map((choice) {
      return DropdownMenuItem(
        value: choice,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(scopeChoiceIcon(choice, adapter), size: 16),
            const SizedBox(width: 4),
            Text(
              scopeChoiceLabel(choice, adapter),
              style: const TextStyle(fontSize: 13),
            ),
          ],
        ),
      );
    }).toList();
  }

  @override
  void initState() {
    super.initState();
    // 本文が入った状態で開いた新規投稿・再編集か (#1480)。先にあった書きかけは
    // 読まない（最初に保存するときに退避する・[ComposeDraftStore]）。
    final seeded =
        widget.redraft != null ||
        (widget.replyTo == null &&
            widget.quoteTo == null &&
            (widget.sharedText != null ||
                widget.initialText != null ||
                widget.template != null ||
                widget.insertNowPlaying));
    // スロットはアカウント別 (#964)。アカウント未確定（起動直後等）のときは
    // null を渡し、旧グローバルスロットのまま振る舞う。
    _draftStore = ComposeDraftStore(
      accountKey: ref.read(currentAccountProvider)?.key.toStorageKey(),
      slot: ComposeDraftStore.slotFor(
        replyToId: _inReplyToId,
        quoteId: _quotedPost?.id,
      ),
    );
    _draftAutoSave = widget.restoreDraft == null;
    _saveUnchanged = widget.redraft != null;
    if (ref.read(currentMulukhiyaProvider)?.wordSuggestEnabled == true) {
      // 劇中ワード辞書を事前充填し、本文インライン補完の初回打鍵で取得待ちが
      // 出ないようにする (#687)。best-effort。
      ref.read(currentMulukhiyaProvider)?.prewarmWordDictionary();
    }
    final redraft = widget.redraft;
    final replyTo = widget.replyTo;
    final restoreDraft = widget.restoreDraft;
    _initRecipients(restoreDraft);
    if (restoreDraft != null) {
      // サーバー下書き（Misskey）からの復元 (#174)。Misskey の本文は MFM 平文
      // なので HTML 復元は不要。CW・公開範囲・添付（drive エントリ）を引き継ぐ。
      _restoredDraftId = restoreDraft.id;
      _controller.text = restoreDraft.content ?? '';
      _controller.selection = TextSelection.collapsed(
        offset: _controller.text.length,
      );
      _scope = restoreDraft.scope;
      // ⚠⚠ 連合なしも戻す (#1440)。落とすと連合ありで出る。
      _localOnly = restoreDraft.localOnly;
      if (restoreDraft.spoilerText != null &&
          restoreDraft.spoilerText!.isNotEmpty) {
        _cwEnabled = true;
        _cwController.text = restoreDraft.spoilerText!;
      }
      if (restoreDraft.attachments.isNotEmpty) {
        _attachments.addAll(restoreDraft.attachments.map(_MediaEntry.drive));
      }
    } else if (redraft != null) {
      // 本文: リモートメンションを `@user@host` に復元して平文化 (#703)。
      // Mastodon (isHtml) のみ host 復元が必要。Misskey の MFM は元から
      // フル acct なので従来どおり _extractPlainText に委ねる。
      final localHost = ref.read(currentAccountProvider)?.key.host;
      _controller.text = (redraft.isHtml && localHost != null)
          ? stripHtmlRestoringMentions(
              redraft.content ?? '',
              localHost: localHost,
            )
          : _extractPlainText(redraft.content ?? '');
      _scope = redraft.scope;
      // 引き継げる要素は最大限引き継ぐ (#703)。
      if (redraft.spoilerText != null && redraft.spoilerText!.isNotEmpty) {
        _cwEnabled = true;
        _cwController.text = redraft.spoilerText!;
      }
      if (redraft.sensitive) {
        _sensitiveEnabled = true;
      }
      // 添付は再DL/再UL不要。drive エントリとして積めば送信時に既存 id を
      // 再利用する（送信経路の entry.isDrive 分岐）。
      if (redraft.attachments.isNotEmpty) {
        _attachments.addAll(redraft.attachments.map(_MediaEntry.drive));
      }
      // ⚠⚠ **見えない状態は引き継がないと「無言で変わる」(#1113)。**
      // `scope` は引き継ぐのに `localOnly` を落としていたので、「ローカルの
      // み」で投稿したものを再編集すると**旗だけ外れて連合へ流れて**いた。
      // 画面上は何も変わったように見えないので、気づく手掛かりが無い。
      _localOnly = redraft.localOnly;
      // 言語も同じく見えない状態。⚠ 端末ロケールで上書きされないよう、
      // 既定値を入れる `_language` の初期化より**後**でここが走る前提。
      if (redraft.language != null) _language = redraft.language;
      // 引用許可も見えない状態。⚠ 引き継がないと未選択のまま送られ、サーバーは
      // **アカウント既定**を使う ——「許可しない」にしていた投稿が再編集で
      // 「誰でも」へ広がり、ドロップダウンは案内表示のままなので気づけない。
      // 知らない値は入れない（items に無い値を value に渡すと落ちる）。
      final quotePolicy = redraft.quoteApprovalPolicy;
      if (quoteApprovalLabels.containsKey(quotePolicy)) {
        _quoteApprovalPolicy = quotePolicy;
      }
      // ⚠ **投票は引き継ぐ (#1113)。**旧実装は「投票結果がリセットされるため」
      // として落としていたが、**削除して再編集は元投稿ごと消える操作**なので、
      // 引き継ごうが引き継ぐまいと結果はリセットされる。理由が成立していない。
      //
      // ⚠ **引き継ぐ理由は「便利」であって整合の保証ではない。**質問文（本文）を
      // 書き換えれば選択肢と食い違いうるが、**選択肢はフォームに出ていて編集も
      // 削除もできる**ので、ユーザーが直せる。`localOnly` のような「見えない
      // まま変わる」性質とは別物（`redraft_carry_over.dart` の doc）。
      final poll = redraft.poll;
      if (poll != null && poll.options.isNotEmpty) {
        _pollEnabled = true;
        for (final c in _pollControllers) {
          c.dispose();
        }
        _pollControllers
          ..clear()
          ..addAll(
            poll.options.map((o) => TextEditingController(text: o.title)),
          );
        _pollMultiple = poll.multiple;
        // ⚠ `expiresAt`（絶対時刻）は `PostDraft` の `pollExpiresIn`（残り秒数）
        // へそのまま渡せない。期限切れなら既定へ落とす（2026-09-10 pooza 判断）。
        _pollExpiresIn = redraftPollExpiresIn(
          expiresAt: poll.expiresAt,
          now: DateTime.now(),
          allowed: _pollDurationOptions.keys,
          fallback: _pollExpiresIn,
        );
      }
      // ⚠⚠ **返信として送るなら、そう見えていること (#1113)。**送信側は
      // `inReplyToId` だけで足りるが、それだけだと**返信として投稿されるのに
      // 画面のどこにもその旨が出ない**——`localOnly` の不具合と同じ
      // 「見えないまま効いている」型になる。
      //
      // ⚠ **両 WebUI はオブジェクトを持ち回っている**（Mastodon は store から
      // 引ける・Misskey は `reply: appearNote.reply` を渡す）ので表示できる。
      // capsicum は id しか持たないので、**取りに行く**。
      //
      // ⚠ **取得に失敗しても送信は成立する**（送信は id だけを使う）。
      // 失敗時は 1 行の注記に落とす。
      if (redraft.inReplyToId != null) {
        unawaited(_loadRedraftReplyTo(redraft.inReplyToId!));
      }
    } else if (replyTo != null) {
      _scope = replyTo.scope;
      _inheritLocalOnly(replyTo);
      _initReplyMentions(replyTo);
      // 元投稿に CW があればリプライにも引き継ぐ (#768、Mastodon WebUI 同様)。
      // ユーザーはそのまま送信しても、CW 欄を編集・クリアしてもよい。
      if (replyTo.spoilerText != null && replyTo.spoilerText!.isNotEmpty) {
        _cwEnabled = true;
        _cwController.text = replyTo.spoilerText!;
      }
    } else if (widget.quoteTo != null) {
      _scope = widget.quoteTo!.scope;
      _inheritLocalOnly(widget.quoteTo!);
    } else if (widget.sharedText != null) {
      _initSharedNowPlaying(widget.sharedText!);
      _applyAccountDefaults();
    } else if (widget.initialText != null || widget.hashtags.isNotEmpty) {
      // ⚠⚠ **ハッシュタグもこの枝で処理する** (#1172)。タグだけで開いたときは、
      // 新規投稿の書きかけがあれば戻し、タグが無ければ足す (#1480・
      // [restoredComposeBody])。
      _controller.value = initialComposeBody(
        widget.initialText,
        widget.hashtags,
      );
      _applyAccountDefaults();
    } else if (widget.template != null) {
      _applyTemplateContent(widget.template!);
      _applyAccountDefaults();
    } else if (widget.insertNowPlaying) {
      // 本文は下のナウプレで作る（下書きは復元しない・#1300）。
      _applyAccountDefaults();
    } else {
      _applyAccountDefaults();
    }
    // ⚠ 下書きの復元（非同期）より前に控える。復元した中身は「開いたあとに
    // 書き足したもの」と同じ扱い。
    _opening = ComposeOpening(
      scope: _scope,
      language: _language,
      localOnly: _localOnly,
      quoteApprovalPolicy: _quoteApprovalPolicy,
      chosen: {..._chosen},
      recipientIds: [..._recipients.keys],
      defaultSensitive: _defaultSensitive,
      defaultSpoilerField: _defaultSpoilerField,
    );
    _openingDraft = _snapshotComposeDraft();
    // 置き場から戻す (#966 / #1480)。
    Future<void>? restoring;
    if (_draftAutoSave) {
      if (!seeded) {
        restoring = _restoreDraft(
          () => _draftStore.restore(now: DateTime.now()),
        );
      } else if (widget.redraft == null && widget.initialText != null) {
        // 投稿バーは打ちかけの本文を残しているので、同じ本文から書き進めた
        // ものがあれば続きを出す。
        final seed = widget.initialText!;
        restoring = _restoreDraft(() => _draftStore.restoreContinuing(seed));
      } else {
        // 戻すものが無いので、保存を最初から許す。
        _draftRestored = true;
      }
      if (_saveUnchanged) _scheduleDraftSave();
      unawaited(_loadStashedDrafts());
    }
    if (widget.insertNowPlaying) {
      // 「ナウプレで新規投稿」(#1300)。⚠ 取得は非同期で SnackBar も出すので、
      // フレームの後で行う。
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        // ⚠ 書きかけを戻してから足す。逆だと、戻した本文がナウプレを消す。
        await restoring;
        if (mounted) unawaited(_insertNowPlaying());
      });
    }
    WidgetsBinding.instance.addObserver(this);
    _controller.addListener(_onTextChanged);
    _cwController.addListener(_onCwChanged);
    // Mastodon のみ: デフォルト言語をロケールから設定
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final adapter = ref.read(currentAdapterProvider);
      // ⚠⚠ **既に決まっているなら上書きしない (#1113)。**ここは post-frame なので
      // `initState` の redraft 引き継ぎ**より後**に走る。無条件に代入していた
      // ため、**元投稿の言語を引き継いでも端末ロケールで潰されていた**
      // （引き継ぎを足すときに実際に踏みかけた）。
      if (adapter is MastodonAdapter && _language == null) {
        // ⚠⚠ **サーバー側の既定を先に見る (#1194)。**`source.language` は公開
        // 範囲と同じ画面で設定するのに読んでおらず、**端末のロケールで上書き
        // して送っていた**ので、WebUI の設定が常に無視されていた。
        //
        // ⚠ `setting_default_language` は WebUI で「サイトの表示言語に合わせる」
        // を選べるので null が普通に来る。そのときは従来どおり端末ロケールで、
        // これは Mastodon 側の畳み方（`valid_locale_cascade` が利用者のロケール
        // へ倒す）と同じ向き。⚠⚠ **サーバーは「合わせる」を `''` で返す**ので、
        // アダプタで null へ畳んでいる（素通しだと `??` が効かず空欄になる）。
        final serverDefault = ref
            .read(currentAccountProvider)
            ?.user
            .defaultLanguage;
        setState(
          () => _language =
              serverDefault ?? Localizations.localeOf(context).languageCode,
        );
      }
      // 言語はここで決まるので、戻す先も控え直す (#1368)。
      _opening = _opening.withLanguage(_language);
      // CustomEmojiSupport 対応サーバーなら絵文字を先読み (#308)。
      // 補完候補のフィルタはローカルで行うため、起動時に 1 回ロードして
      // 以降は in-memory で絞り込む。Fire-and-forget で UI を待たせない。
      if (adapter is CustomEmojiSupport) {
        _loadAllEmojis(adapter as CustomEmojiSupport);
      }
    });
  }

  Future<void> _loadAllEmojis(CustomEmojiSupport support) async {
    try {
      final emojis = await support.getEmojis();
      if (mounted) {
        setState(() => _allEmojis = emojis);
        // 既に入力済みの shortcode に警告を当て直す (#609)。
        _updateShortcodeWarnings();
      }
    } catch (e) {
      // 失敗しても投稿フォーム自体は使えるので breadcrumb のみ残す。
      Sentry.addBreadcrumb(
        Breadcrumb(
          category: 'compose.emoji.preload',
          message: e.runtimeType.toString(),
          level: SentryLevel.warning,
        ),
      );
    }
  }

  /// Walk backwards from cursor to find [trigger] (`@` or `#`).
  /// Returns the query string after the trigger, or null.
  String? _currentTriggerQuery(String trigger) => composeTriggerQuery(
    text: _controller.text,
    cursor: _controller.selection.baseOffset,
    trigger: trigger,
  );

  /// CW 欄が空でないか。最後に描いたときの値。
  bool _cwHasText = false;

  /// CW 欄の空・非空が変わったら描き直す (#1322)。閲覧注意の表示
  /// （[_effectiveSensitive]）が CW の文字の有無で決まるため。
  ///
  /// ⚠ **変わったときだけ・IME の変換中は描かない。**打鍵ごとの setState は
  /// 変換を巻き戻す（#463 / #54・[_onTextChanged] と同じ守り）。確定すると
  /// もう一度呼ばれるので、そこで追いつく。
  void _onCwChanged() {
    if (_cwController.value.composing.isValid) return;
    final hasText = _cwController.text.trim().isNotEmpty;
    if (hasText == _cwHasText) return;
    setState(() => _cwHasText = hasText);
  }

  void _onTextChanged() {
    // 既存の debounce は IME 中でも止める (#511): early return より前に
    // cancel しないと、IME 確定前の前回 query が 300ms 後に発火して古い
    // 候補を出してしまう race が残る。
    _mentionDebounce?.cancel();

    // 入力停止からのデバウンス保存 (#964)。⚠ **IME の early return より前に
    // 置く。** 変換中も打鍵は続いているので、ここで再スケジュールしないと
    // 「長い変換の途中で落ちたら全部消える」が残る。保存自体は `_saveDraft` が
    // 入口で条件（サーバーの下書き以外 / 復元済み）を見るので、ここでは無条件でよい。
    _scheduleDraftSave();

    // IME 変換中は setState を抑制（rebuild が EditableText の composition / selection を
    // 巻き戻す Flutter 上流症例の触媒になるため。#463 / #54 同型）
    if (_controller.value.composing.isValid) return;

    // 入力中に未登録 shortcode を赤波下線で警告 (#609)。Mastodon 限定。
    _updateShortcodeWarnings();

    // Check mention trigger first, then hashtag, then emoji (#308)。
    final mentionQuery = _currentTriggerQuery('@');
    final hashtagQuery = mentionQuery == null
        ? _currentTriggerQuery('#')
        : null;
    final emojiQuery = (mentionQuery == null && hashtagQuery == null)
        ? _currentEmojiTriggerQuery()
        : null;
    // トリガ文字 (@/#/:) が立っていない素のひらがな入力のときだけ読み補完を
    // 検討する (#685)。トリガ補完とは排他。
    final readingQuery =
        (mentionQuery == null && hashtagQuery == null && emojiQuery == null)
        ? _currentReadingQuery()
        : null;

    if (mentionQuery == null && _mentionSuggestions.isNotEmpty) {
      setState(() => _mentionSuggestions = []);
    }
    if (hashtagQuery == null && _hashtagSuggestions.isNotEmpty) {
      setState(() => _hashtagSuggestions = []);
    }
    if (emojiQuery == null && _emojiSuggestions.isNotEmpty) {
      setState(() => _emojiSuggestions = []);
    }
    if (readingQuery == null) {
      // 読みクエリでなくなったら in-flight の suggestWords を無効化する。
      // 世代を進めないと、await 中だった旧リクエストが完了時に世代チェックを
      // 通過し、もう読みクエリでないテキストに stale な候補を再表示しうる
      // (チップ未表示＝候補到着前でも fetch は in-flight でありうるので
      // `_wordSuggestions.isNotEmpty` の外で進める)。#778
      _wordFetchGen++;
      if (_wordSuggestions.isNotEmpty) {
        setState(() => _wordSuggestions = []);
      }
    }

    if (mentionQuery != null) {
      _mentionDebounce = Timer(const Duration(milliseconds: 300), () {
        _fetchMentionSuggestions(mentionQuery);
      });
    } else if (hashtagQuery != null) {
      _mentionDebounce = Timer(const Duration(milliseconds: 300), () {
        _fetchHashtagSuggestions(hashtagQuery);
      });
    } else if (emojiQuery != null) {
      // 絵文字はローカル絞り込みのため debounce 不要 (即時反映)。
      _updateEmojiSuggestions(emojiQuery);
    } else if (readingQuery != null) {
      _mentionDebounce = Timer(const Duration(milliseconds: 300), () {
        _fetchWordSuggestions(readingQuery);
      });
    }
  }

  /// 本文インライン読み補完 (#685) の現在クエリ。読み付き辞書を持つモロヘイヤ
  /// (`features.word_suggest`) 導入サーバーでのみ発火し、本家 Mastodon /
  /// Misskey では常に null（劇中ワードタブ自体が出ないのと同条件）。
  String? _currentReadingQuery() {
    if (ref.read(currentMulukhiyaProvider)?.wordSuggestEnabled != true) {
      return null;
    }
    return composeReadingQuery(
      text: _controller.text,
      cursor: _controller.selection.baseOffset,
    );
  }

  /// 自サーバー custom_emojis に未登録の shortcode 集合を controller に渡し、
  /// 赤波下線装飾を更新する (#609)。adapter が Mastodon でない、または絵文字
  /// 一覧がまだ読み込まれていない場合は警告を出さない (false positive 回避)。
  void _updateShortcodeWarnings() {
    final adapter = ref.read(currentAdapterProvider);
    final allEmojis = _allEmojis;
    if (adapter is! MastodonAdapter || allEmojis == null) {
      _controller.setUnknownShortcodes(const {});
      return;
    }
    final known = {for (final e in allEmojis) e.shortcode};
    final unknown = <String>{};
    for (final match in shortcodePattern.allMatches(_controller.text)) {
      final code = match.group(1)!;
      if (!known.contains(code)) unknown.add(code);
    }
    _controller.setUnknownShortcodes(unknown);
  }

  /// `:shortcode` 形式の補完トリガを検出する (#308)。
  /// `_currentTriggerQuery(':')` をそのまま使うと `12:34` のような時刻表記も
  /// 拾い得るが、`:` の前が語字 (英数字 / アンダースコア) でないことを要求する
  /// _currentTriggerQuery の境界条件で正しく除外できる (`12:` は直前が数字)。
  /// ただし `:smi:` のようにクエリ後ろに閉じコロンが続く完成形は補完不要なので
  /// この場合は null を返す。
  String? _currentEmojiTriggerQuery() {
    final text = _controller.text;
    final cursor = _controller.selection.baseOffset;
    if (cursor < 0 || cursor > text.length) return null;
    // 直後の文字が `:` (完成形 `:smi:` 等) なら補完不要。
    if (cursor < text.length && text[cursor] == ':') return null;
    final query = _currentTriggerQuery(':');
    if (query == null) return null;
    // 候補絞り込み用にショートコードに使われる文字 (英数字 / アンダースコア /
    // ハイフン / プラス) のみ許容。空白以外の記号で始まる「:" や ":@" のような
    // 入力は補完対象外。
    final valid = RegExp(r'^[a-zA-Z0-9_\-+]+$');
    if (!valid.hasMatch(query)) return null;
    return query;
  }

  Future<void> _fetchMentionSuggestions(String query) async {
    final adapter = ref.read(currentAdapterProvider);
    if (adapter is! SearchSupport) return;
    final gen = ++_mentionFetchGen;
    try {
      final users = await (adapter as SearchSupport).searchUsers(
        query,
        limit: 5,
      );
      // 後着レスポンス破棄 (#581 観点2): await 中に新しい入力で再発火して
      // いたら世代が進んでいる。古い結果で新しい候補を上書きしない。
      if (gen != _mentionFetchGen) return;
      if (mounted) setState(() => _mentionSuggestions = users);
    } catch (e) {
      // best-effort なサジェスト系。致命でないので breadcrumb のみ残し、
      // サーバー側 schema 変更や rate-limit を「サジェスト出ない」だけで
      // 取りこぼさないようにする (#553)。
      Sentry.addBreadcrumb(
        Breadcrumb(
          category: 'compose.search.users',
          message: e.runtimeType.toString(),
          level: SentryLevel.warning,
        ),
      );
    }
  }

  Future<void> _fetchHashtagSuggestions(String query) async {
    final adapter = ref.read(currentAdapterProvider);
    if (adapter is! SearchSupport) return;
    final gen = ++_hashtagFetchGen;
    try {
      final tags = await (adapter as SearchSupport).searchHashtags(
        query,
        limit: 5,
      );
      if (gen != _hashtagFetchGen) return;
      if (mounted) setState(() => _hashtagSuggestions = tags);
    } catch (e) {
      Sentry.addBreadcrumb(
        Breadcrumb(
          category: 'compose.search.hashtags',
          message: e.runtimeType.toString(),
          level: SentryLevel.warning,
        ),
      );
    }
  }

  void _insertMention(User user) {
    final acct = _buildAcct(user);
    _insertTriggerCompletion('@', '@$acct ');
    setState(() => _mentionSuggestions = []);
  }

  void _insertHashtag(String tag) {
    _insertTriggerCompletion('#', '#$tag ');
    setState(() => _hashtagSuggestions = []);
  }

  Future<void> _fetchWordSuggestions(String query) async {
    final mulukhiya = ref.read(currentMulukhiyaProvider);
    if (mulukhiya == null) return;
    final gen = ++_wordFetchGen;
    try {
      // 一括取得 + ローカル絞り込み (#687)。辞書が温まっていれば往復ゼロで即応し、
      // 未対応サーバー/未充填時は都度クエリ (word/suggest) に自動フォールバックする。
      final words = await mulukhiya.suggestWordsLocal(q: query, limit: 5);
      // 後着レスポンス破棄 (#581 観点2 と同型)。await 中に新しい入力で再発火
      // していたら世代が進んでいる。
      if (gen != _wordFetchGen) return;
      if (mounted) setState(() => _wordSuggestions = words);
    } catch (e) {
      // best-effort なサジェスト。404 (辞書未設定) / 403 は suggestWords が空に
      // 倒すのでここには来ない。5xx/network のみ breadcrumb を残す (#553 同型)。
      Sentry.addBreadcrumb(
        Breadcrumb(
          category: 'compose.suggest.words',
          message: e.runtimeType.toString(),
          level: SentryLevel.warning,
        ),
      );
    }
  }

  /// インライン読み補完 (#685) の候補挿入。トリガ文字が無いので、カーソル直前の
  /// ひらがな連続 (= 打った読み) を表層形で置き換える。`@`/`#` と違い文中の語
  /// なので末尾スペースは付けない。
  void _insertWordSuggestion(WordSuggestion word) {
    final text = _controller.text;
    final cursor = _controller.selection.baseOffset;
    if (cursor < 0 || cursor > text.length) return;
    var start = cursor;
    while (start > 0 && _composeHiraganaChar.hasMatch(text[start - 1])) {
      start--;
    }
    final newText = text.replaceRange(start, cursor, word.surface);
    _controller.value = TextEditingValue(
      text: newText,
      selection: TextSelection.collapsed(offset: start + word.surface.length),
    );
    setState(() => _wordSuggestions = []);
  }

  void _updateEmojiSuggestions(String query) {
    final all = _allEmojis;
    if (all == null || all.isEmpty) return;
    final lower = query.toLowerCase();
    // 先頭一致を優先し、その後に部分一致 / alias 一致を続ける。Mastodon /
    // Misskey Web UI と同様の挙動。最大 20 件で打ち切り、横スクロール chips
    // のレイアウト崩れを防ぐ。
    // 補完は picker と同じ除外条件を使う (#622 visible_in_picker /
    // #944「非推奨」カテゴリ)。判定は CustomEmoji.offeredForInput が正本。
    // 警告判定用に `_allEmojis` 自体は全件保持しているため、ここでフィルタする。
    final prefix = <CustomEmoji>[];
    final contain = <CustomEmoji>[];
    for (final e in all) {
      if (!e.offeredForInput) continue;
      final sc = e.shortcode.toLowerCase();
      if (sc.startsWith(lower)) {
        prefix.add(e);
      } else if (sc.contains(lower) ||
          e.aliases.any((a) => a.toLowerCase().contains(lower))) {
        contain.add(e);
      }
      if (prefix.length >= 20) break;
    }
    final merged = [...prefix, ...contain].take(20).toList();
    setState(() => _emojiSuggestions = merged);
  }

  void _completeEmojiFromSuggestion(CustomEmoji emoji) {
    // 部分入力 `:query` を一旦削除してから既存の _insertEmoji を呼ぶ。
    // 既存ロジックが Mastodon の前後スペース / zwsp / カーソル位置を統一して
    // 面倒見ているので、EmojiPicker からの挿入と完全に同じ挙動になる。
    final text = _controller.text;
    final cursor = _controller.selection.baseOffset;
    var start = cursor - 1;
    while (start >= 0 && text[start] != ':') {
      start--;
    }
    if (start < 0) return;
    _controller.value = TextEditingValue(
      text: text.replaceRange(start, cursor, ''),
      selection: TextSelection.collapsed(offset: start),
    );
    _insertEmoji(':${emoji.shortcode}:');
    setState(() => _emojiSuggestions = []);
  }

  void _insertTriggerCompletion(String trigger, String replacement) {
    final text = _controller.text;
    final cursor = _controller.selection.baseOffset;
    var start = cursor - 1;
    while (start >= 0 && text[start] != trigger) {
      start--;
    }
    final newText = text.replaceRange(start, cursor, replacement);
    _controller.value = TextEditingValue(
      text: newText,
      selection: TextSelection.collapsed(offset: start + replacement.length),
    );
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _mentionDebounce?.cancel();
    // 離脱時保存 (#966) は PopScope が同期的に走らせるので、ここで発火待ちの
    // タイマーを残す意味は無い。放置すると dispose 済みの controller を読んで
    // 落ちる (#964)。
    _draftDebounceTimer?.cancel();
    _controller.removeListener(_onTextChanged);
    _controller.dispose();
    _cwController.removeListener(_onCwChanged);
    _cwController.dispose();
    _toolbarScroll.dispose();
    for (final c in _pollControllers) {
      c.dispose();
    }
    super.dispose();
  }

  @override
  void didChangeMetrics() {
    // ソフトキーボード開閉 (metrics 変化) で「しまう」ボタンの出し分けを
    // 反映するため rebuild する (#594 / #635)。View.of(context).viewInsets を
    // 見る判定がキーボード開閉に追従するように。addObserver は initState で
    // 登録済み。
    if (mounted) setState(() {});
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);
    // The OS may dispose the activity while backgrounded; persist the draft
    // on every transition out of `resumed` so it survives a cold restart.
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached) {
      _saveDraft();
    }
  }

  /// 「前回の入力を復元しました／取消」のバナー (#964)。
  ///
  /// SnackBar でなくインライン表示にしたのは、復元は**画面を開いた瞬間の状態**
  /// であって一過性の通知ではないため。消えたあとに「これは前回の続きだったか」
  /// を確かめる手段が無くなる。取消したら復元前へ戻し、バナーも畳む。
  Widget _buildRestoredBanner(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      color: scheme.secondaryContainer,
      padding: const EdgeInsets.only(left: 12, right: 4),
      child: Row(
        children: [
          Icon(Icons.history, size: 16, color: scheme.onSecondaryContainer),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              '前回の入力を復元しました',
              style: TextStyle(
                fontSize: 12,
                color: scheme.onSecondaryContainer,
              ),
            ),
          ),
          TextButton(onPressed: _undoDraftRestore, child: const Text('取消')),
        ],
      ),
    );
  }

  /// 復元を取り消して、開いた直後の状態へ戻す (#964)。
  ///
  /// ⚠ **保存スロットも消す。** 戻したのに次に開いてまた同じものが復元されると、
  /// 「取消」が効いていないように見える。
  ///
  /// ⚠ **ただし自動保存は止めない (#1008)。** 他の [_clearDraft] 呼び出しは直後に
  /// 画面を閉じるが、取消だけはこの画面に留まる。破棄済みにすると、取消のあとに
  /// 書いた本文が保存されないまま失われる。
  void _undoDraftRestore() {
    final before = _draftBeforeRestore;
    _draftDebounceTimer?.cancel();
    _restoredDraft = null;
    _controller.text = before?.text ?? '';
    _controller.selection = TextSelection.collapsed(
      offset: _controller.text.length,
    );
    _cwController.text = before?.cwText ?? '';
    setState(() {
      _cwEnabled = before?.cwEnabled ?? false;
      if (before?.scope != null) _scope = before!.scope!;
      _sensitiveEnabled = before?.sensitive ?? false;
      _localOnly = before?.localOnly ?? false;
      _language = before?.language ?? _language;
      _quoteApprovalPolicy = before?.quoteApprovalPolicy;
      // ⚠ **「選んだ」の印も復元前へ戻す (#1195)。**控えを取ったのは復元が走る
      // 前＝アカウントの既定が入っているだけの状態なので、取消したなら選択は
      // 無かったことになる。⚠ 残すと、触っていない既定が「選択」として保存
      // され続ける（この Issue そのもの）。
      _chosen
        ..clear()
        ..addAll(before?.chosen ?? const <String>{});
      // 復元で入った宛先も外す (#1264)。⚠ 復元前から居た人は残す。
      final keep = {...?before?.recipientIds};
      _recipients.removeWhere((id, _) => !keep.contains(id));
      // 返信の復元で外れた宛先も戻す (#1480)。
      for (final id in keep) {
        _recipients.putIfAbsent(id, () => null);
      }
      _draftRestoredNotice = false;
      _draftSavedAt = null;
    });
    for (final entry in {..._recipients}.entries) {
      if (entry.value == null) unawaited(_resolveRecipient(entry.key));
    }
    // ⚠ **消去の完了を握っておく (Codex P2 / PR #1013)。**取消の直後に背面化
    // / 離脱すると、ライフサイクルと PopScope の保存がこの消去と**並行**に走る。
    // 消去は世代を進めてから全キーを消すので、間に入った保存の本文をそのまま
    // 消しうる。[_saveDraft] は最初にこれを待って直列化する。
    _draftClearing = _clearDraft(discard: false);
    unawaited(_draftClearing);
  }

  /// 「入力を空にする…」(#1368)。確かめてから、開いたときの状態へ戻す。
  ///
  /// ⚠ 削除して再編集の途中は、元の投稿がもう消えているので、空にすると文面を
  /// 戻せないことを確認の文に書く。
  Future<void> _confirmAndResetCompose() async {
    if (_confirmingReset) return;
    if (_pendingWorkBlocksReset()) return;
    _confirmingReset = true;
    final bool? ok;
    try {
      ok = await _showResetConfirmation();
    } finally {
      _confirmingReset = false;
    }
    // ⚠ 確認の間に送信が始まっていたら空にしない。macOS の native メニューは
    // ダイアログに遮られないので、確認を出したまま「投稿する」を押せる。送信は
    // 本文・アンケートを await の後で読むので、空にすると空の投稿になりうる。
    if (ok != true || !mounted || _sending) return;
    if (_pendingWorkBlocksReset()) return;
    _resetCompose();
  }

  /// 下書きを戻している最中・ナウプレを挿入している最中なら、空にせずに知らせて
  /// `true` を返す（v2.11 のリリース前レビューの Codex P2）。
  ///
  /// ⚠ 戻している最中に空にすると、あとから `_restoreDraft` が本文・CW・宛先を
  /// 書き戻し、空にしたはずのフォームが元に戻る。条件は投稿の守り
  /// （`_submit` の「下書きを読み込んでいます」）と同じ —— `_draftAutoSave` を
  /// 外すと、復元の走らない画面（サーバーの下書き）で永久に空にできなくなる。
  ///
  /// ⚠ ナウプレを挿入している最中も同じ（締めの Codex P2）。曲・ジャケットを
  /// 取りに行っている間に空にすると、あとから `_insertNowPlaying` が本文に
  /// 書き足し、ジャケットを添付する。
  bool _pendingWorkBlocksReset() {
    final String message;
    if (_draftAutoSave && !_draftRestored) {
      message = '下書きを読み込んでいます。少し待ってから、もう一度お試しください。';
    } else if (_insertingNowPlaying) {
      message = 'ナウプレを挿入しています。少し待ってから、もう一度お試しください。';
    } else {
      return false;
    }
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
    return true;
  }

  Future<bool?> _showResetConfirmation() {
    final redraft = widget.redraft != null;
    return showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('入力を空にする'),
        content: Text(
          redraft
              ? '本文・添付・アンケートなどを消して、開いたときの状態に戻します。'
                    '元の投稿は削除済みなので、消した文面は戻せません。よろしいですか？'
              : '本文・添付・アンケートなどを消して、開いたときの状態に戻します。'
                    'よろしいですか？',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('キャンセル'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('空にする'),
          ),
        ],
      ),
    );
  }

  /// 開いたときの状態へ戻す (#1368)。扱いの表は [ComposeOpening]。
  ///
  /// 返信先・引用先・チャンネルは触らない（どれも widget から決まり、
  /// [_redraftReplyDropped] も開いたあとの利用者の判断なので残す）。
  void _resetCompose() {
    _draftDebounceTimer?.cancel();
    final opening = _opening;
    final account = ref.read(currentAccountProvider);
    final replyTo = _isReply ? _replyToPost : null;
    _controller.value = composeResetBody(
      replyMentions: replyTo == null
          ? const []
          : buildReplyMentions(
              replyTo: replyTo,
              me: account?.user,
              localHost: account?.key.host ?? '',
            ),
      // ⚠ 開いたときにタグを入れたのは返信・引用などでない開き方だけ。
      hashtags: replyTo == null && widget.quoteTo == null
          ? widget.hashtags
          : const [],
    );
    _cwController.clear();
    final keepRecipients = opening.recipientIds.toSet();
    final missingRecipients = [
      for (final id in opening.recipientIds)
        if (!_recipients.containsKey(id)) id,
    ];
    setState(() {
      _cwEnabled = opening.defaultSpoilerField;
      _sensitiveEnabled = opening.defaultSensitive ?? false;
      _sensitiveExplicit = opening.defaultSensitive != null;
      _attachments.clear();
      _unrestoredDraftAttachments = const [];
      _pollEnabled = false;
      for (final c in _pollControllers) {
        c.dispose();
      }
      _pollControllers
        ..clear()
        ..addAll([TextEditingController(), TextEditingController()]);
      _pollMultiple = false;
      _pollExpiresIn = 86400;
      _scheduledAt = null;
      _scope = opening.scope;
      _language = opening.language;
      _localOnly = opening.localOnly;
      _quoteApprovalPolicy = opening.quoteApprovalPolicy;
      _chosen
        ..clear()
        ..addAll(opening.chosen);
      _recipients.removeWhere((id, _) => !keepRecipients.contains(id));
      for (final id in missingRecipients) {
        _recipients[id] = null;
      }
      _draftRestoredNotice = false;
      _draftBeforeRestore = null;
      _draftSavedAt = null;
    });
    for (final id in missingRecipients) {
      unawaited(_resolveRecipient(id));
    }
    // ここからが「開いたとき」(#1480)。空にしたまま閉じても保存しない。
    _saveUnchanged = false;
    _openingDraft = _snapshotComposeDraft();
    // ⚠ 自動保存の下書きも消す。消さないと、閉じて開き直したときに消したはずの
    // 文面が戻る。⚠ まだ保存していない画面では、置き場にあるのは別の書きかけ
    // なので消えない（[ComposeDraftStore.clear]）。自動保存は止めない（この画面に
    // 留まるので・#1008）。
    if (_draftAutoSave) {
      _draftClearing = _clearDraft(discard: false);
      unawaited(_draftClearing);
    }
  }

  /// 入力停止から [_draftDebounce] 後に自動保存する (#964)。打鍵のたびに
  /// 呼ばれ、そのつど先送りされる。
  ///
  /// 「離れたとき」(#966) だけでは、アプリが強制終了された分を取りこぼす。
  void _scheduleDraftSave() {
    if (!_draftAutoSave) return;
    _draftDebounceTimer?.cancel();
    _draftDebounceTimer = Timer(_draftDebounce, () {
      // タイマー発火は dispose を生き延びうる。`_saveDraft` は controller を
      // 読むので、破棄済みなら触らない。
      if (mounted) unawaited(_saveDraft());
    });
  }

  /// 予約済みの自動保存を取り消す (#1012)。
  ///
  /// 投稿 / サーバー下書き保存の**入口**で呼ぶ。どちらも最後に [_clearDraft]
  /// で下書きを片づけるが、**通信が debounce の 3 秒を超えると、その最中に
  /// 予約済みのタイマーが発火して [_saveDraft] が走る**。消去と保存が重なる形
  /// なので、どちらが後になるかで「投稿したのに下書きが残る」になりうる。
  ///
  /// ⚠ **現状の実害は追えた範囲では無い。**`shared_preferences` のチャンネルは
  /// FIFO で、[_saveDraft] は入口で `_discarded` を見て no-op になる。ただし
  /// **入口でしか見ていない**（判定のあとに await が並ぶ）ので、順序の入れ替え
  /// に弱い。入口で 1 行消しておくのが安く、[_clearDraft] と競う経路そのものを
  /// 作らずに済む。
  void _cancelPendingDraftSave() {
    _draftDebounceTimer?.cancel();
    _draftDebounceTimer = null;
  }

  /// いまの入力を [ComposeDraft] に写す。
  ComposeDraft _snapshotComposeDraft() {
    final hasInput =
        _controller.text.isNotEmpty ||
        _cwController.text.isNotEmpty ||
        _attachments.isNotEmpty;
    return ComposeDraft(
      text: _controller.text,
      cwText: _cwController.text,
      cwEnabled: _cwEnabled,
      attachmentCount: _attachments.length + _unrestoredDraftAttachments.length,
      // ローカル添付はパスとレイヤ列も保存する (#1130)。⚠ **ドライブ添付は
      // null が返るので落ちる**（件数には残る）。
      attachments: [
        for (final entry in _attachments) ?entry.toDraftAttachment(),
        // 🔴 **戻せなかった添付の控えを、保存のたびに載せ直す**
        // （[_unrestoredDraftAttachments]）。載せないと、ここで控えが消える。
        ..._unrestoredDraftAttachments,
      ],
      // 設定値も保存する (#964)。本文だけ戻して公開範囲が既定に戻ると、
      // 気づかず広い範囲へ投げる事故になる。
      scope: _scope,
      sensitive: _sensitiveEnabled,
      localOnly: _localOnly,
      // ⚠ **何を自分で選んだか (#1195)。**これが空で本文も無ければ、ストアは
      // 「下書きなし」として消す（開いて閉じただけで残らない）。
      //
      // ⚠⚠ 削除して再編集では、元の投稿の設定を「選んだ」として持つ (#1480)。
      // 印が無いと、戻したときに返信先やアカウントの既定の公開範囲になり、
      // 元より広い範囲へ出る。
      chosen: {
        ..._chosen,
        if (_saveUnchanged && hasInput) ...[
          ComposeDraftStore.chosenScope,
          ComposeDraftStore.chosenSensitive,
          ComposeDraftStore.chosenLocalOnly,
          if (_language != null) ComposeDraftStore.chosenLanguage,
          if (_quoteApprovalPolicy != null) ComposeDraftStore.chosenQuotePolicy,
        ],
      },
      language: _language,
      quoteApprovalPolicy: _quoteApprovalPolicy,
      // 指名の宛先 (#1264)。⚠ 公開範囲が指名でなくても持つ（範囲を切り替えても
      // 画面に残っているので、保存だけ落とすと指名へ戻したときに消える）。
      recipientIds: [..._recipients.keys],
    );
  }

  /// いまの入力を端末に保存する。サーバーの下書きから開いた画面では何もしない。
  ///
  /// 戻り値は「この画面を閉じても、保存できる入力は失われないか」。
  Future<bool> _saveDraft() async {
    if (!_draftAutoSave || !_draftRestored) return false;
    // **ストアへ渡す値は await をまたぐ前に確定させる。** 画面を離れる経路
    // (#966) ではこの直後に State が dispose され、`_controller` も dispose
    // 済みになる。await の後で読むと破棄済み ChangeNotifier に触れて落ちる。
    // ⚠ **消去待ちより前で取る (Codex P2 / PR #1013)。**待ってから読むと、
    // 離脱時保存が「待っている間に dispose された」で捨てられる — それが唯一の
    // 保存機会なので、取消のあとに書いた本文がそのまま消える。
    final snapshot = _snapshotComposeDraft();
    // 書きかけを戻しただけなら、保存し直さない。ハッシュタグの TL から開いて
    // 閉じるたびに、足したタグが書きかけに溜まるため。
    final restored = _restoredDraft;
    if (restored != null && snapshot.sameInputAs(restored)) return true;
    _restoredDraft = null;
    // 開いたときのままなら、空として渡す (#1480)。ストアは空の下書きを書かない
    // （前に保存したぶんがあれば消す）。
    final draft = !_saveUnchanged && snapshot.sameInputAs(_openingDraft)
        ? const ComposeDraft(text: '')
        : snapshot;

    // 取消の消去と直列化する (Codex P2 / PR #1013)。並行に走ると、消去の
    // 全キー削除がいま保存した本文を消す。⚠ **消去の失敗はここで報告しない** —
    // 保存の失敗として出すと原因を取り違える。⚠ **dispose 済みでも続ける** —
    // 控えた値はもう手元にあるので、書き切ることが離脱時保存の役目。
    final clearing = _draftClearing;
    if (clearing != null) {
      try {
        await clearing;
      } catch (_) {
        // 消去できていなくても、この後の保存は独立に試みる。
      }
    }

    final DateTime? savedAt;
    try {
      savedAt = await _draftStore.save(draft, now: DateTime.now());
    } catch (e, st) {
      // ⚠ **握り潰さない (#1011)。**保存が投げると本文を失うのに、投げっぱなしの
      // 呼び出し（ライフサイクル / PopScope / debounce）なので未処理の非同期
      // エラーとして Sentry に出るだけで、画面には何も出ていなかった。復元側
      // ([_restoreDraft]) は最初から catch している。
      reportOpFailure(
        tagKey: 'compose.op',
        operation: 'draft_save',
        error: e,
        stackTrace: st,
      );
      if (mounted) {
        // ⚠ **表示も下ろす (#1011 / Codex P2)。**「自動保存 12:34」を残すと、
        // 直近の本文まで保存されているように読める。
        setState(() => _draftSavedAt = null);
        // 打鍵のたびに走るので、1 画面 1 回だけ伝える。
        if (!_draftSaveFailureNotified) {
          _draftSaveFailureNotified = true;
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(const SnackBar(content: Text('下書きを保存できませんでした')));
        }
      }
      return false;
    }
    // 別の画面が片づけた (#969) ・破棄済みの no-op では null（書き込みの拒否はここには
    // 来ない — 上の catch で扱う）。表示を更新すると「保存された」と嘘をつくので、
    // 返ってきたときだけ反映する (#964)。
    if (!mounted) return !_draftStore.superseded;
    if (savedAt != null) {
      // ⚠ **停止表示も一緒に解く (v1.60 レビュー)。**`_draftSuperseded` を
      // latch したままにすると、この画面の「取消」で保存が復活したあとも
      // 赤字の「自動保存は停止中」を出し続ける（保存できているのに「されて
      // いない」と言う形で、#1012 が直した食い違いの逆向き）。
      final first = _draftSavedAt == null;
      setState(() {
        _draftSavedAt = savedAt;
        _draftSuperseded = false;
      });
      // 最初の保存で、先にあった書きかけを退避していることがある (#1480)。
      if (first) unawaited(_loadStashedDrafts());
      return true;
    }
    // ⚠ **弾かれたら表示を下ろす (#1012)。**別の画面が同じ書きかけ
    // を片づけたので、こちらの自動保存は**もう二度と働かない**。「自動保存
    // 12:34」を残すと、書き続けている本文まで保存されているように読める
    // （#1011 が書き込み拒否で同じ判断をしたのと同型）。
    //
    // 破棄済み (`discarded`) では何もしない。あちらは**この画面が**投稿し終えた
    // 直後で、画面がそのまま閉じるため実害が無い。
    if (_draftStore.superseded && !_draftSuperseded) {
      setState(() {
        _draftSuperseded = true;
        _draftSavedAt = null;
      });
    }
    return !_draftStore.superseded;
  }

  /// 下書きの復元（本体・添付の実在確認）を待つ上限 (#1237)。
  ///
  /// ⚠ どちらも本来は即座に返る（端末内の設定とファイルを見るだけ）。上限は
  /// 「返ってこない」を「失敗」に変えるためのもので、遅い端末を切るためではない。
  static const _draftRestoreTimeout = Duration(seconds: 10);

  /// 下書きを戻せなかった回を Sentry へ残す (#1237)。
  ///
  /// ⚠ 以前は `debugLogException` だけで、release では何も残らなかった
  /// （頻度が分からない）。⚠ 本文もパスも載せない（`scrubException` を通す）。
  void _reportDraftRestoreFailure(String stage, Object error, StackTrace st) {
    unawaited(
      Sentry.captureException(
        scrubException(error),
        stackTrace: st,
        withScope: (scope) {
          scope.level = SentryLevel.warning;
          scope.setTag('compose.draft.restore', stage);
          scope.fingerprint = [
            'compose.draft.restore',
            stage,
            error.runtimeType.toString(),
          ];
        },
      ),
    );
  }

  /// 退避してある書きかけの一覧を読む (#1480)。新規投稿の画面だけ。
  Future<void> _loadStashedDrafts() async {
    if (_draftStore.slot != null) return;
    try {
      final drafts = await _draftStore.stashed(now: DateTime.now());
      if (mounted) setState(() => _stashedDrafts = drafts);
    } catch (e) {
      debugLogException('capsicum: stashed drafts load failed', e);
    }
  }

  /// 退避してある書きかけがあることの案内 (#1480)。
  Widget _buildStashedBanner() {
    return Align(
      alignment: Alignment.centerLeft,
      child: TextButton.icon(
        key: const ValueKey('compose-stashed-drafts'),
        onPressed: _sending ? null : _showStashedDrafts,
        icon: const Icon(Icons.edit_note, size: 18),
        label: Text('ほかの書きかけ ${_stashedDrafts.length} 件'),
      ),
    );
  }

  Future<void> _showStashedDrafts() async {
    final slot = await showStashedDraftsSheet(
      context,
      drafts: _stashedDrafts,
      onDelete: (slot) async {
        await _draftStore.deleteStashed(slot);
        await _loadStashedDrafts();
      },
    );
    if (slot == null || !mounted || _sending) return;
    final origin = _stashedDrafts
        .where((entry) => entry.slot == slot)
        .firstOrNull
        ?.draft
        .origin;
    final Post? target;
    try {
      // 返信・引用の書きかけは、返信・引用として開き直す。
      target = await _loadDraftTarget(origin);
    } catch (e) {
      debugLogException('capsicum: stashed draft target fetch failed', e);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('返信・引用する投稿を読み込めませんでした。時間をおいて、もう一度お試しください。'),
          ),
        );
      }
      return;
    }
    if (!mounted || _sending) return;
    try {
      // ⚠ いまの入力を先に保存する。開き直すと、この画面の中身は失われる。
      _cancelPendingDraftSave();
      final saved = await _saveDraft();
      if (!mounted) return;
      if ((!saved || _hasUnsavableInput) && !await _confirmLeaveInput()) return;
      final opened = await _draftStore.openStashed(
        slot,
        now: DateTime.now(),
        into: target == null ? null : origin,
      );
      if (!mounted) return;
      if (!opened) {
        await _loadStashedDrafts();
        return;
      }
    } catch (e, st) {
      reportOpFailure(
        tagKey: 'compose.op',
        operation: 'draft_open_stashed',
        error: e,
        stackTrace: st,
      );
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('書きかけを開けませんでした')));
      }
      return;
    }
    if (origin != null && target == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('返信・引用する投稿が見つからないので、新規投稿として開きます。')),
      );
    }
    // 戻し方を二重に書かないよう、開き直す（サーバーの下書きを開くときと同じ・
    // [_restoreDraftFromSheet]）。
    context.pushReplacement(
      '/compose',
      extra: extraWithProviderScope(context, {
        if (target != null && origin!.startsWith('reply:'))
          ...replyComposeExtra(outer: target, target: target)
        else if (target != null)
          'quoteTo': target
        else ...{
          'channelId': ?widget.channelId,
          'channelName': ?widget.channelName,
        },
      }),
    );
  }

  /// 退避した書きかけの返信先・引用元。新規投稿のものか、投稿がもう無ければ null。
  /// それ以外の失敗は投げる（通信できないだけで返信先を外さない）。
  Future<Post?> _loadDraftTarget(String? origin) async {
    final adapter = ref.read(currentAdapterProvider);
    if (origin == null || adapter == null) return null;
    try {
      return await adapter.getPostById(
        origin.substring(origin.indexOf(':') + 1),
      );
    } catch (e) {
      if (isPostMissing(e)) return null;
      rethrow;
    }
  }

  /// 端末の自動保存に入らない入力があるか（アンケート・予約時刻・ドライブの添付）。
  bool get _hasUnsavableInput =>
      _pollEnabled ||
      _scheduledAt != null ||
      _attachments.any((entry) => entry.isDrive);

  Future<bool> _confirmLeaveInput() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('書きかけを開く'),
        content: const Text('いまの入力のうち、保存できないものは失われます。よろしいですか？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('キャンセル'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('開く'),
          ),
        ],
      ),
    );
    return ok == true && mounted;
  }

  /// 保存済みの書きかけを画面へ戻す。[read] は置き場の読み方。
  Future<void> _restoreDraft(Future<ComposeDraft?> Function() read) async {
    final ComposeDraft? saved;
    try {
      // ⚠⚠ **上限を掛ける** (#1237)。投稿は復元が済むまで止めているので、
      // 返ってこないと**毎回「下書きを読み込んでいます」が出て投稿できない**。
      // 時間切れは下の catch へ落ち、ふつうの失敗と同じに扱う。
      saved = await read().timeout(_draftRestoreTimeout);
    } catch (e, st) {
      _reportDraftRestoreFailure('restore', e, st);
      // 復元に失敗しても離脱時保存 (#966) は解禁する。ここで抜けると
      // `_draftRestored` が false のまま `_saveDraft` が永久に no-op になり、
      // **書きかけが黙って保存されなくなる**（#969 で解禁条件を足すまでは、
      // 復元が失敗しても保存だけは動いていた）。呼び出し側は fire-and-forget
      // なので、捕まえないと未処理の非同期エラーとしても上がる。
      debugLogException('capsicum: compose draft restore failed', e);
      _draftStore.abandonRestore();
      _draftRestored = true;
      return;
    }
    // 復元経路の解決をもって、以降の離脱時保存 (#966) を解禁する (#969)。
    // 保存済みが無い（saved == null）場合も基準世代は確定しているので解禁する。
    //
    // 🔴 **保存済みがある回は、添付を戻し終えるまで解禁しない**（リリース前
    // レビューの Codex P1・2026-10-06）。以前はここで解禁してから、添付の
    // 実在確認（非同期）へ進んでいた。その間に画面を離れる / アプリが裏へ回ると、
    // `_saveDraft` が**まだ空の `_attachments`** を控えて保存し、**下書きの添付の
    // パスとレイヤの控えを消した**（ストアは空なら添付の欄ごと消す）。
    // ⚠ 解禁を遅らせても失うものは無い —— その間に保存が走らなければ、
    // **元の下書きがそのまま残る**。
    if (!mounted || saved == null) {
      _draftRestored = true;
      return;
    }

    // 「取消」で戻せるよう、書き戻す前の状態を控える (#964)。復元は開くたびに
    // 黙って走るので、意図しない復元を 1 タップで捨てられるようにする。
    // ⚠ 「選んだ」の印 (#1195) も入る。復元の直前なので、たいてい空。
    _draftBeforeRestore = _snapshotComposeDraft();

    // 返信・引用の置き場 (#1480) では、保存したときの入力をそのまま戻す。
    // ⚠ 新規投稿と違って開いた時点で本文・CW・宛先が入っているので、「あれば
    // 戻す」だと、消した CW や外した宛先が生き返る。
    final exact = _draftStore.slot != null;
    if (exact || saved.hasText) {
      _controller.value = restoredComposeBody(
        saved.text,
        exact ? const [] : widget.hashtags,
      );
    }
    if (exact || saved.cwText.isNotEmpty) {
      _cwController.text = saved.cwText;
    }
    // ⚠ 宛先を一覧で渡すサーバー（Misskey）だけ。Mastodon では保存もされないが、
    // 読む側でも見ておく（宛先の行が無いので、入れると見えない宛先になる）。
    final restoredRecipientIds = _usesRecipientList
        ? draftRecipientIdsToRestore(
            saved: saved.recipientIds,
            current: _recipients.keys,
            me: ref.read(currentAccountProvider)?.user,
          )
        : const <String>[];
    setState(() {
      if (exact || saved!.cwEnabled) _cwEnabled = saved!.cwEnabled;
      if (exact && _usesRecipientList) {
        // ⚠ 外した宛先を戻さない。返信先の投稿者は外せないので残す。
        final keep = {...saved.recipientIds, ?_lockedRecipientId};
        _recipients.removeWhere((id, _) => !keep.contains(id));
      }
      // 設定値も戻す (#964)。⚠ **scope が null なら触らない** — 旧スロット由来
      // （保存していなかった頃）で、既定値やアカウントの defaultScope を上書き
      // してしまう。
      //
      // ⚠⚠ **利用者が選んだものだけ戻す (#1195)。**触っていない既定まで戻すと、
      // サーバー側で既定を変えても古い値が残り続ける（#1185 が反映されない）。
      // ⚠ **旧スロット（印が無い）は「選んだ」に倒す** —— #964 の守り（本文だけ
      // 戻して公開範囲が既定へ戻る事故）を互換の都合で外さないため。
      if (saved.scope != null &&
          saved.isChosen(ComposeDraftStore.chosenScope)) {
        _scope = saved.scope!;
        // 戻した選択は「選んだまま」。⚠ 印を引き継がないと、次の保存で消える。
        _chosen.add(ComposeDraftStore.chosenScope);
      }
      // ⚠ **閲覧注意も同じ扱い (#1194)。**サーバー既定を読むようになったので、
      // 触っていない値を戻すと既定を変えても反映されなくなる（#1195 と同型）。
      if (saved.isChosen(ComposeDraftStore.chosenSensitive)) {
        _sensitiveEnabled = saved.sensitive;
        _sensitiveExplicit = true;
        _chosen.add(ComposeDraftStore.chosenSensitive);
      }
      // ⚠⚠ **ローカルのみも、選んだものだけ戻す**（PR #1460 の Codex P2）。
      // 触っていない `false` を戻すと、既定を「ローカルのみ」にしていても
      // 公開で送られる。戻した公開範囲と組み合わせられなければ外す。
      final localOnlyChosen = saved.isChosen(ComposeDraftStore.chosenLocalOnly);
      _localOnly = localOnlyToRestore(
        chosen: localOnlyChosen,
        saved: saved.localOnly,
        current: _localOnly,
        allowedWithScope: localOnlyAllowedWith(
          ref.read(currentAdapterProvider),
          _scope,
        ),
      );
      if (localOnlyChosen) _chosen.add(ComposeDraftStore.chosenLocalOnly);
      if (saved.language != null &&
          saved.isChosen(ComposeDraftStore.chosenLanguage)) {
        _language = saved.language;
        _chosen.add(ComposeDraftStore.chosenLanguage);
      }
      // 知らない値は入れない（選択肢に無い値を渡すと落ちる）。
      if (quoteApprovalLabels.containsKey(saved.quoteApprovalPolicy) &&
          saved.isChosen(ComposeDraftStore.chosenQuotePolicy)) {
        _quoteApprovalPolicy = saved.quoteApprovalPolicy;
        _chosen.add(ComposeDraftStore.chosenQuotePolicy);
      }
      // 指名の宛先も戻す (#1264)。名前とアイコンは下で取りにいく。
      for (final id in restoredRecipientIds) {
        _recipients[id] = null;
      }
      _draftSavedAt = saved.savedAt;
      // 復元したこと自体を伝える (#964)。「復元されたことも伝わっていない」が
      // 「わかりづらい」のもう半分の原因だった。
      _draftRestoredNotice = true;
    });
    // ⚠ 添付のある書きかけでは控えない。添付はこのあと戻るので、控えは 0 件に
    // なり、全部外して閉じると「変えていない」と読んで、外した添付が復活する。
    _restoredDraft = saved.attachmentCount == 0
        ? _snapshotComposeDraft()
        : null;
    for (final id in restoredRecipientIds) {
      unawaited(_resolveRecipient(id));
    }
    // ローカル添付を戻す (#1130)。⚠ **実在を確かめてから**（一時領域が消えて
    // いれば落とす）。ドライブ添付はそもそも保存対象外なので、ここには来ない。
    // ⚠⚠ **待っている間に下書きが消されたら、添付も控えも入れない**（2 回目の
    // 差分レビュー・2026-10-06）。本文を戻した時点で「取消」のバナーが出ている
    // ので、実在の確認が終わる前に取消せる。そのまま続けると、**取消した下書きの
    // 添付が画面に現れる**（確認が失敗した回は、見えない控えとして次の自動保存に
    // 載り続ける）。
    final epoch = _draftClearEpoch;
    final ComposeDraftAttachmentRestore resolved;
    try {
      // ⚠ こちらも上限を掛ける（理由は上の `restore()` と同じ・#1237）。
      resolved = await resolveComposeDraftAttachments(
        saved.attachments,
      ).timeout(_draftRestoreTimeout);
    } catch (e, st) {
      _reportDraftRestoreFailure('attachments', e, st);
      if (epoch != _draftClearEpoch) {
        _draftRestored = true;
        return;
      }
      // 🔴 **添付を戻せなかった回は、保存済みの添付の控えを持ち越す**
      // （リリース前レビューの Codex P1・2 巡目・2026-10-06）。
      //
      // ここで選べる道は 3 つあり、2 つは失う。
      //
      // | | 失うもの |
      // | --- | --- |
      // | 解禁して何もしない | 🔴 次の自動保存が空の添付で上書きし、**控えが消える** |
      // | 解禁しない | 🔴 `_saveDraft` が永久に no-op になり、**書いた本文が消える** |
      // | ✅ 解禁し、控えを保存に載せ続ける | 何も失わない |
      //
      // ⚠ 本文を戻した時点で 3 秒後の自動保存が予約されているので、1 つ目は
      // **利用者が何もしなくても起きる**。⚠ 1 巡目の修正は 1 つ目の形だった。
      //
      // ⚠ **投げ直さない。**呼び出し側は fire-and-forget なので、投げると
      // 未処理の非同期エラーになる（上の `restore()` の失敗と同じ扱い）。
      debugLogException('capsicum: compose draft attachment restore failed', e);
      _unrestoredDraftAttachments = saved.attachments;
      _draftRestored = true;
      // ⚠ **戻せなかったことを伝える。**黙っていると、利用者は下書きに添付が
      // あったことに気づかないまま投稿する（投稿の前にも確かめるが、
      // [_submitInternal]、先に知らせておく）。
      if (mounted && saved.attachments.isNotEmpty) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          ScaffoldMessenger.of(context).showSnackBar(
            // ⚠ **どうすれば戻るかも言う** (#1237)。控えは残してあり、開き直せば
            // もう一度試す。
            const SnackBar(
              content: Text('下書きの添付を復元できませんでした。投稿画面を開き直すと、もう一度試します。'),
            ),
          );
        });
      }
      return;
    }
    if (!mounted || epoch != _draftClearEpoch) {
      _draftRestored = true;
      return;
    }
    if (resolved.restorable.isNotEmpty) {
      setState(
        () =>
            _attachments.addAll(resolved.restorable.map(_MediaEntry.restored)),
      );
    }
    // 🔴 **添付を戻し終えてから解禁する**（上の説明）。
    _draftRestored = true;

    // 添付の行方を明示する (#966 → #1130)。黙って戻すと下書きと無関係の添付に
    // 見え、黙って落とすと「保存された」と思って失う。文面の分岐は
    // [composeDraftAttachmentNotice] で固定してある。
    final notice = composeDraftAttachmentNotice(
      savedCount: saved.attachmentCount,
      restoredCount: resolved.restorable.length,
      overlaysDroppedCount: resolved.overlaysDropped,
      hasText: saved.hasText,
    );
    if (notice != null) {
      // initState の post-frame は _restoreDraft の await より先に走りうるので、
      // ここで改めて次フレームに載せる。
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(notice)));
      });
    }
  }

  /// Remove any persisted draft (called after a successful post).
  /// [discard] は「以降の自動保存も止めるか」。既定 true で画面を閉じる経路向け
  /// （[ComposeDraftStore.clear] の doc を参照）。取消だけ false (#1008)。
  ///
  /// 永続化できなかったぶんは観測に残す (Codex P2 / PR #1013)。ユーザーには
  /// 出さない — **この時点では実害が無い**（消えていないだけ）で、次に開いた
  /// ときに古い下書きが復元されて初めて見える。投稿直後にも通る経路なので、
  /// ここで snackbar を出すと「投稿は成功しているのに失敗したように読める」。
  /// [_clearDraft] が呼ばれた回数。添付の復元が、待っている間に下書きを
  /// 消されたことを知るために見る（[_restoreDraft]）。
  int _draftClearEpoch = 0;

  Future<void> _clearDraft({bool discard = true}) async {
    _draftClearEpoch++;
    // ⚠ 持ち越していた控えも捨てる。残すと、消したはずの下書きの添付が
    // 次の自動保存で書き戻される。
    _unrestoredDraftAttachments = const [];
    final persisted = await _draftStore.clear(discard: discard);
    if (persisted) return;
    reportOpFailure(
      tagKey: 'compose.op',
      operation: 'draft_clear',
      error: const ComposeDraftSaveException(
        'shared preferences rejected clear',
      ),
      stackTrace: StackTrace.current,
    );
  }

  /// 返信先の投稿者と、返信先に含まれるメンション全員を宛先に入れる (#1161)。
  void _initReplyMentions(Post replyTo) {
    final account = ref.read(currentAccountProvider);
    final mentions = buildReplyMentions(
      replyTo: replyTo,
      me: account?.user,
      localHost: account?.key.host ?? '',
    );

    if (mentions.isNotEmpty) {
      final prefix = mentions.map((m) => '@$m').join(' ');
      _controller.text = '$prefix ';
      _controller.selection = TextSelection.collapsed(
        offset: _controller.text.length,
      );
    }
  }

  String _buildAcct(User user) => userAcct(user);

  String _extractPlainText(String content) {
    final isHtml = content.contains('<') && content.contains('>');
    if (!isHtml) return content;
    return stripHtml(content);
  }

  void _insertEmoji(String emoji) {
    final text = _controller.text;
    final sel = _controller.selection;
    final start = sel.baseOffset < 0 ? text.length : sel.baseOffset;
    final end = sel.extentOffset < 0 ? text.length : sel.extentOffset;

    // Mastodon ではカスタム絵文字の前後にスペースが必要（Misskey は不要）。
    final isMastodon =
        ref.read(currentAccountProvider)?.adapter is! MisskeyFamily;
    final isCustom = emoji.startsWith(':') && emoji.endsWith(':');
    final needsSpace = isCustom && isMastodon;
    final useZwsp = ref.read(emojiZeroWidthSpaceProvider);
    final sep = useZwsp ? '\u200B' : ' ';
    final prefix = needsSpace && start > 0 && text[start - 1] != sep ? sep : '';
    final suffix = needsSpace && end < text.length && text[end] != sep
        ? sep
        : '';
    final insertion = '$prefix$emoji$suffix';

    final newText = text.replaceRange(start, end, insertion);
    _controller.value = TextEditingValue(
      text: newText,
      selection: TextSelection.collapsed(offset: start + insertion.length),
    );
  }

  void _showEmojiPicker() {
    showInsertPickerSheet(context: context, ref: ref, onSelected: _insertEmoji);
  }

  /// タブを名指しでピッカーを開く経路 (#971)。デスクトップメニューは
  /// 「絵文字…」1 項目でなくタブごとに項目を出すため、開く先を指せる口がいる。
  ///
  /// **ビルドのたびに無名関数を作らない**よう、タブごとに名前付きメソッドを
  /// 置いている（[MenuActionEntry] の値等価。#835）。3 つしかないので
  /// `Map<InsertPickerTab, VoidCallback>` にするより素直。
  void _showCustomEmojiPicker() => _showEmojiPickerAt(InsertPickerTab.custom);

  void _showUnicodeEmojiPicker() => _showEmojiPickerAt(InsertPickerTab.unicode);

  void _showWordPicker() => _showEmojiPickerAt(InsertPickerTab.word);

  void _showEmojiPickerAt(InsertPickerTab tab) {
    showInsertPickerSheet(
      context: context,
      ref: ref,
      onSelected: _insertEmoji,
      initialTab: tab,
    );
  }

  /// CW 欄へカーソル位置挿入する (#686)。本文と別 controller のため専用経路。
  void _insertIntoCw(String value) {
    final text = _cwController.text;
    final sel = _cwController.selection;
    final start = sel.baseOffset < 0 ? text.length : sel.baseOffset;
    final end = sel.extentOffset < 0 ? text.length : sel.extentOffset;
    _cwController.value = TextEditingValue(
      text: text.replaceRange(start, end, value),
      selection: TextSelection.collapsed(offset: start + value.length),
    );
  }

  void _showCwPicker() {
    showInsertPickerSheet(
      context: context,
      ref: ref,
      onSelected: _insertIntoCw,
    );
  }

  /// Misskey WebUI「装飾を追加」相当の MFM タグ一覧 (#688)。
  /// 本家 `MFM_TAGS`（frontend-shared/js/const.ts）に揃える。パラメータを
  /// 持つタグも、本家のクイック挿入と同じく素の `$[tag ]` を入れるだけ。
  static const _mfmTags = <String>[
    'tada',
    'jelly',
    'twitch',
    'shake',
    'spin',
    'jump',
    'bounce',
    'flip',
    'x2',
    'x3',
    'x4',
    'scale',
    'position',
    'fg',
    'bg',
    'border',
    'font',
    'blur',
    'rainbow',
    'sparkle',
    'rotate',
    'ruby',
    'unixtime',
  ];

  /// 本文へ MFM 装飾を挿入する。選択範囲があれば `$[tag 選択テキスト]` で囲み、
  /// なければ `$[tag ]` を挿入して内側（閉じ `]` の手前）へカーソルを移す。
  void _insertMfm(String tag) {
    final sel = _controller.selection;
    final result = buildMfmInsertion(
      _controller.text,
      sel.baseOffset,
      sel.extentOffset,
      tag,
    );
    _controller.value = TextEditingValue(
      text: result.text,
      selection: TextSelection.collapsed(offset: result.caret),
    );
  }

  void _showMfmPicker() {
    showModalBottomSheet<void>(
      context: context,
      builder: (sheetContext) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      '装飾を追加',
                      style: Theme.of(context).textTheme.titleSmall,
                    ),
                  ),
                  // 各タグの意味・書式を確認できる学習動線 (#749)。レンダリング
                  // 対応(#748)を待たずに公式 MFM リファレンスへ誘導する。
                  TextButton.icon(
                    onPressed: () => launchUrlSafely(
                      Uri.parse(
                        'https://misskey-hub.net/ja/docs/for-users/features/mfm/',
                      ),
                      mode: LaunchMode.externalApplication,
                    ),
                    icon: const Icon(Icons.help_outline, size: 18),
                    label: const Text('MFMの書式'),
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              const Text(
                '選択範囲があれば囲み、なければ \$[tag ] を挿入します',
                style: TextStyle(fontSize: 12),
              ),
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final tag in _mfmTags)
                    ActionChip(
                      label: Text(tag),
                      visualDensity: VisualDensity.compact,
                      onPressed: () {
                        Navigator.of(sheetContext).pop();
                        _insertMfm(tag);
                      },
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _pickMedia() async {
    final files = await ref.read(mediaPickerProvider).pickMultipleMedia();
    await _addLocalMedia(files);
  }

  /// ピッカー / ドラッグ&ドロップ共通のローカルメディア追加経路。
  ///
  /// サーバーが上限を返している場合のみ事前にサイズ比較し、超過分は除外して
  /// ダイアログで知らせる。未取得 / fetch 失敗時はチェックを丸ごとスキップし、
  /// 従来どおりサーバーエラーで知る経路に任せる
  /// (#375、CLAUDE.md「機能不足時の通知」)。
  Future<void> _addLocalMedia(List<XFile> files) async {
    if (files.isEmpty) return;

    final instance = await ref.read(currentInstanceProvider.future);

    final accepted = <XFile>[];
    final rejected = <_OversizeFile>[];
    for (final f in files) {
      final type = _attachmentTypeFor(f);
      final limit = instance?.maxAttachmentSizeBytes(type);
      if (limit != null) {
        final size = await f.length();
        if (size > limit) {
          rejected.add(_OversizeFile(name: f.name, size: size, limit: limit));
          continue;
        }
      }
      accepted.add(f);
    }

    if (accepted.isNotEmpty && mounted) {
      setState(() {
        _attachments.addAll(accepted.map((f) => _MediaEntry.local(f)));
      });
      _scheduleDraftSave();
    }
    if (rejected.isNotEmpty && mounted) {
      await _showOversizeDialog(rejected);
    }
  }

  /// OS のファイラーからドロップされたファイルのうち、メディア (画像 / 動画 /
  /// 音声) だけを添付する。それ以外は無視し、すべて対象外なら軽く通知する。
  /// デスクトップ (macOS / Windows / Linux) でのみ発火する (#571)。
  Future<void> _onDragDone(DropDoneDetails detail) async {
    if (_sending) return;
    final media = detail.files.where(_isDroppableMedia).toList();
    if (media.isNotEmpty) {
      await _addLocalMedia(media);
    } else if (detail.files.isNotEmpty && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('メディアファイル (画像 / 動画 / 音声) のみ添付できます')),
      );
    }
  }

  bool _isDroppableMedia(XFile file) {
    final mime = file.mimeType;
    if (mime != null && mime.isNotEmpty) {
      return mime.startsWith('image/') ||
          mime.startsWith('video/') ||
          mime.startsWith('audio/');
    }
    final ext = file.path.toLowerCase().split('.').last;
    return _imageExtensions.contains(ext) ||
        _videoExtensions.contains(ext) ||
        _audioExtensions.contains(ext);
  }

  AttachmentType _attachmentTypeFor(XFile file) {
    final mime = file.mimeType;
    if (mime != null) {
      if (mime.startsWith('image/')) return AttachmentType.image;
      if (mime.startsWith('video/')) return AttachmentType.video;
      if (mime.startsWith('audio/')) return AttachmentType.audio;
    }
    if (_isVideo(mime, file.path)) return AttachmentType.video;
    // MIME 不明の path ベースドロップ (#653) は拡張子で audio を判定する。
    // ここで拾い損ねると .mp3 / .flac 等が下の image 扱いに落ち、
    // image_size_limit と比較され、サムネも Image.file で音声を画像描画
    // しようとする。
    if (_isAudio(mime, file.path)) return AttachmentType.audio;
    // pickMultipleMedia の戻り値は image / video のいずれかなので、ここに
    // 落ちるのは MIME 不明の画像が大半。image を仮定して image_size_limit と
    // 比較する。
    return AttachmentType.image;
  }

  Future<void> _showOversizeDialog(List<_OversizeFile> files) async {
    String formatMb(int bytes) => (bytes / 1024 / 1024).toStringAsFixed(1);
    final body = files.length == 1
        ? 'このサーバーでは最大 ${formatMb(files.first.limit)} MB までです\n'
              'このファイル: ${formatMb(files.first.size)} MB'
        : files
              .map(
                (f) =>
                    '・${f.name}\n  ${formatMb(f.size)} MB '
                    '(上限 ${formatMb(f.limit)} MB)',
              )
              .join('\n');
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('ファイルサイズ上限を超えています'),
        content: Text(body),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('OK'),
          ),
        ],
      ),
    );
  }

  Future<void> _pickDriveFiles() async {
    final selected = await Navigator.of(context).push<List<Attachment>>(
      MaterialPageRoute(builder: (_) => const DrivePickerScreen()),
    );
    if (selected != null && selected.isNotEmpty) {
      setState(() {
        _attachments.addAll(selected.map((f) => _MediaEntry.drive(f)));
      });
      // ⚠ ドライブ添付は下書きに実体を持たないが、**件数は変わる** (#1130)。
      _scheduleDraftSave();
    }
  }

  void _removeAttachment(int index) {
    setState(() => _attachments.removeAt(index));
    _scheduleDraftSave();
  }

  /// トリミング対象にできるのはローカルの静止画のみ。動画 / 音声 / ドライブ
  /// ファイルは対象外。GIF はアニメーションが失われるため除外する。
  bool _isCroppableImage(_MediaEntry entry) {
    if (entry.isDrive || entry.file == null) return false;
    final file = entry.file!;
    final mime = file.mimeType;
    if (mime != null && mime.isNotEmpty) {
      return mime.startsWith('image/') && mime != 'image/gif';
    }
    final ext = file.path.toLowerCase().split('.').last;
    return _imageExtensions.contains(ext) && ext != 'gif';
  }

  /// 添付済みのローカル画像をトリミングし、結果で元の添付を差し替える (#577)。
  /// 説明 (ALT) と閲覧注意フラグは引き継ぐ。トリミング結果は一時ディレクトリに
  /// 書き出し、元のフォーマット (拡張子) と MIME タイプを維持する。
  Future<void> _cropImage(int index) async {
    final entry = _attachmentAt(index);
    if (entry == null) return;
    final original = entry.file;
    if (original == null) return;

    final Uint8List bytes;
    try {
      bytes = await original.readAsBytes();
    } catch (e, st) {
      await Sentry.captureException(scrubException(e), stackTrace: st);
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('画像を読み込めませんでした')));
      }
      return;
    }
    if (!mounted) return;

    final result = await Navigator.of(context).push<ImageCropResult>(
      MaterialPageRoute(
        builder: (_) => ImageCropScreen(imageData: bytes),
        fullscreenDialog: true,
      ),
    );
    if (result == null || !mounted) return;

    final croppedFile = await _writeTempPng(original, result.png, 'crop');
    if (croppedFile == null) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('トリミング結果を保存できませんでした')));
      }
      return;
    }

    // ⚠⚠ **レイヤを載せた画像は、レイヤを保ったまま切る** (#1132)。焼き込み前の
    // 画像にも同じ切り方を当て、レイヤの座標を切ったあとの画像へ移す。
    // ⚠ できなかった回（切り方が分からない・元画像を読めない）は、以前と同じく
    // 平らな画像にしてレイヤの控えを捨てる。**二重に乗るよりは失うほうがまし。**
    final remapped = await _remapOverlayForCrop(entry, result.geometry);

    if (!mounted) return;
    setState(() {
      // 差し替え後も同じ添付スロットを保つため index を再取得せず置換する。
      if (remapped != null) {
        entry.applyOverlay(
          source: remapped.source,
          baked: croppedFile,
          layers: remapped.layers,
        );
      } else {
        // ⚠ レイヤの控えはここで捨てる（`replaceFile` の doc を参照・#1129）。
        entry.replaceFile(croppedFile);
      }
    });
    // 差し替えた実体を下書きへ反映する (#1130)。
    _scheduleDraftSave();
  }

  /// [entry] のレイヤと焼き込み前の画像へ、[geometry] と同じ切り方を当てる (#1132)。
  ///
  /// レイヤを載せていない・切り方が分からない・焼き込み前の画像を扱えなかった回は
  /// null（呼び出し側はレイヤの控えを捨てる）。
  Future<({XFile source, List<OverlayLayerSpec> layers})?> _remapOverlayForCrop(
    _MediaEntry entry,
    ImageCropGeometry? geometry,
  ) async {
    final source = entry.overlaySource;
    if (source == null || entry.overlayLayers.isEmpty || geometry == null) {
      return null;
    }
    try {
      final cropped = await applyCropGeometry(
        await source.readAsBytes(),
        geometry,
      );
      final file = await _writeTempPng(source, cropped, 'crop-source');
      if (file == null) return null;
      return (
        source: file,
        layers: remapLayersForCrop(entry.overlayLayers, geometry),
      );
    } catch (e, st) {
      // ⚠ 焼き込み前の画像は一時領域にあり、OS に消されていることがある。
      // トリミングそのものは成立しているので、記録だけして平らな画像で続ける。
      unawaited(
        Sentry.captureException(
          scrubException(e),
          stackTrace: st,
          withScope: (scope) {
            scope.level = SentryLevel.warning;
            scope.fingerprint = [
              'compose.crop.overlay_remap',
              e.runtimeType.toString(),
            ];
          },
        ),
      );
      return null;
    }
  }

  /// 添付済みのローカル画像に文字 / Unicode 絵文字 (#576) とカスタム絵文字の
  /// スタンプ (#883) を重ねて書き出し、結果で元の添付を差し替える。説明 (ALT)
  /// と閲覧注意フラグは引き継ぐ。
  ///
  /// ⚠⚠ **2 回目以降は「焼き込み前の画像 + 前回のレイヤ」で開く** (#1129)。
  /// 焼き込み済みの `entry.file` を渡すと、前のレイヤが画に残ったうえへ同じレイヤが
  /// もう一度乗る。
  Future<void> _addOverlay(int index) async {
    final entry = _attachmentAt(index);
    if (entry == null) return;
    final original = entry.overlayBase;
    if (original == null) return;

    final Uint8List bytes;
    try {
      bytes = await original.readAsBytes();
    } catch (e, st) {
      await Sentry.captureException(scrubException(e), stackTrace: st);
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('画像を読み込めませんでした')));
      }
      return;
    }
    if (!mounted) return;

    final composited = await Navigator.of(context).push<ImageOverlayResult>(
      MaterialPageRoute(
        builder: (_) => ImageOverlayScreen(
          imageData: bytes,
          initialLayers: entry.overlayLayers,
        ),
        fullscreenDialog: true,
      ),
    );
    if (composited == null || !mounted) return;

    final overlaidFile = await _writeTempPng(
      original,
      composited.png,
      'overlay',
    );
    if (overlaidFile == null) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('編集結果を保存できませんでした')));
      }
      return;
    }

    if (!mounted) return;
    setState(
      () => entry.applyOverlay(
        source: original,
        baked: overlaidFile,
        layers: composited.layers,
      ),
    );
    // ⚠⚠ **レイヤ列を下書きへ落とすのはここ (#1130)。**打鍵を待つと、編集直後に
    // アプリが落ちたぶんのレイヤが丸ごと消える。
    _scheduleDraftSave();
  }

  /// PNG バイト列を一時ファイルに書き出し [XFile] を返す。元ファイル名の stem を
  /// 引き継ぎ、拡張子・MIME は PNG に揃える（元が WebP/HEIC 等でもサーバー側で
  /// 再変換されるため問題ない）。失敗時は null。トリミング (#577) と文字入れ
  /// (#576) の差し替え結果で共用する。
  Future<XFile?> _writeTempPng(
    XFile original,
    Uint8List bytes,
    String prefix,
  ) async {
    try {
      final dir = await getTemporaryDirectory();
      final stamp = DateTime.now().millisecondsSinceEpoch;
      final baseName = original.name.isNotEmpty ? original.name : 'image';
      final dotIndex = baseName.lastIndexOf('.');
      final stem = dotIndex > 0 ? baseName.substring(0, dotIndex) : baseName;
      final pngName = '$stem.png';
      final path = '${dir.path}/${prefix}_${stamp}_$pngName';
      final out = File(path);
      // macOS の一時ディレクトリは実体が未作成のことがあり、writeAsBytes は
      // 親ディレクトリを作らないため明示的に作成する。
      await out.create(recursive: true);
      await out.writeAsBytes(bytes, flush: true);
      return XFile(path, mimeType: 'image/png', name: pngName);
    } catch (e, st) {
      await Sentry.captureException(scrubException(e), stackTrace: st);
      return null;
    }
  }

  static const _videoExtensions = {
    'mov',
    'mp4',
    'avi',
    'mkv',
    'webm',
    'm4v',
    '3gp',
  };

  // ドラッグ&ドロップで添付可能なメディア判定用 (#571)。ファイラー由来の
  // XFile は mimeType が null のことが多いため拡張子でも判定する。
  static const _imageExtensions = {
    'jpg',
    'jpeg',
    'png',
    'gif',
    'webp',
    'bmp',
    'heic',
    'heif',
    'avif',
    'tiff',
  };

  static const _audioExtensions = {
    'mp3',
    'm4a',
    'aac',
    'wav',
    'flac',
    'ogg',
    'oga',
    'opus',
  };

  bool _isVideo(String? mimeType, [String? path]) {
    if (mimeType != null && mimeType.startsWith('video/')) return true;
    if (path != null) {
      final ext = path.toLowerCase().split('.').last;
      return _videoExtensions.contains(ext);
    }
    return false;
  }

  bool _isAudio(String? mimeType, [String? path]) {
    if (mimeType != null && mimeType.startsWith('audio/')) return true;
    if (path != null) {
      final ext = path.toLowerCase().split('.').last;
      return _audioExtensions.contains(ext);
    }
    return false;
  }

  Widget _buildThumbnail(_MediaEntry entry) {
    const size = 100.0;
    if (entry.isDrive) {
      final df = entry.driveFile!;
      final preview = df.previewUrl ?? df.url;
      final isImage =
          df.type == AttachmentType.image || df.type == AttachmentType.gifv;
      if (isImage && preview.isNotEmpty) {
        return Image.network(
          preview,
          width: size,
          height: size,
          fit: BoxFit.cover,
          errorBuilder: (_, _, _) => Container(
            width: size,
            height: size,
            color: Colors.black87,
            child: const Center(
              child: Icon(Icons.broken_image, color: Colors.white),
            ),
          ),
        );
      }
      return Container(
        width: size,
        height: size,
        color: Colors.black87,
        child: Center(
          child: Icon(
            df.type == AttachmentType.video
                ? Icons.videocam
                : df.type == AttachmentType.audio
                ? Icons.audio_file
                : Icons.insert_drive_file,
            color: Colors.white,
            size: 36,
          ),
        ),
      );
    }
    // Local file
    final isVideo = _isVideo(entry.file!.mimeType, entry.file!.path);
    // MIME 不明で audio がここに落ちると Image.file で音声を画像描画して
    // しまう (#653)。video と同じくアイコン表示にフォールバックする。
    final isAudio =
        !isVideo && _isAudio(entry.file!.mimeType, entry.file!.path);
    if (isVideo || isAudio) {
      return Container(
        width: size,
        height: size,
        color: Colors.black87,
        child: Center(
          child: Icon(
            isVideo ? Icons.videocam : Icons.audio_file,
            color: Colors.white,
            size: 36,
          ),
        ),
      );
    }
    return Image.file(
      File(entry.file!.path),
      width: size,
      height: size,
      fit: BoxFit.cover,
    );
  }

  static const _pollDurationOptions = <int, String>{
    300: '5分',
    1800: '30分',
    3600: '1時間',
    21600: '6時間',
    43200: '12時間',
    86400: '1日',
    259200: '3日',
    604800: '7日',
  };

  void _addPollOption() {
    if (_pollControllers.length >= 10) return;
    setState(() => _pollControllers.add(TextEditingController()));
  }

  void _removePollOption(int index) {
    if (_pollControllers.length <= 2) return;
    setState(() {
      _pollControllers[index].dispose();
      _pollControllers.removeAt(index);
    });
  }

  Widget _buildPollEditor() {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (var i = 0; i < _pollControllers.length; i++)
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _pollControllers[i],
                      decoration: InputDecoration(
                        hintText: '選択肢 ${i + 1}',
                        isDense: true,
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 8,
                        ),
                        border: const OutlineInputBorder(),
                      ),
                    ),
                  ),
                  if (_pollControllers.length > 2)
                    IconButton(
                      icon: const Icon(Icons.close, size: 18),
                      // ⚠ × は「閉じる」と読める。選択肢を消すボタン (#1197)。
                      tooltip: 'この選択肢を削除',
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(),
                      onPressed: _sending ? null : () => _removePollOption(i),
                    ),
                ],
              ),
            ),
          Row(
            children: [
              if (_pollControllers.length < 10)
                TextButton.icon(
                  onPressed: _sending ? null : _addPollOption,
                  icon: const Icon(Icons.add, size: 18),
                  label: const Text('選択肢を追加'),
                ),
              const Spacer(),
              FilterChip(
                label: const Text('複数選択'),
                selected: _pollMultiple,
                onSelected: _sending
                    ? null
                    : (v) => setState(() => _pollMultiple = v),
                visualDensity: VisualDensity.compact,
              ),
            ],
          ),
          Row(
            children: [
              const Icon(Icons.timer_outlined, size: 16),
              const SizedBox(width: 4),
              DropdownButton<int>(
                value: _pollExpiresIn,
                underline: const SizedBox.shrink(),
                isDense: true,
                onChanged: _sending
                    ? null
                    : (v) {
                        if (v != null) setState(() => _pollExpiresIn = v);
                      },
                items: _pollDurationOptions.entries
                    .map(
                      (e) =>
                          DropdownMenuItem(value: e.key, child: Text(e.value)),
                    )
                    .toList(),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Future<void> _editDescription(int index) async {
    final entry = _attachmentAt(index);
    if (entry == null) return;
    final descController = TextEditingController(text: entry.description);
    // ⚠ **上限はサーバーごとに違う（Codex P2 / PR #1023）。**切らない欄なので、
    // 小さいほうへ寄せた値を当てると Misskey で超過を通すか Mastodon の入力を
    // 削るかのどちらかになる。
    final maxDescription = InputLimits.attachmentDescriptionFor(
      isMastodon: ref.read(currentAdapterProvider) is MastodonAdapter,
    );
    final result = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('メディアの説明'),
        content: TextField(
          controller: descController,
          autofocus: true,
          decoration: const InputDecoration(
            hintText: '画像の説明を入力（ALT テキスト）',
            border: OutlineInputBorder(),
          ),
          // ⚠ **ALT を最初に書くのはここ (#1012 の当て先漏れ)。**上限を当てたのは
          // 投稿**済み**メディアの編集 2 画面だけで、主経路のこちらが素通しだった。
          // Misskey は ALT をアップロード時の `comment` で受け、512 超は
          // `drive/files/create` が 400 で断る。添付が落ちると**投稿そのものが
          // 失敗**し、画面には「投稿に失敗しました」しか出ない。
          //
          // ⚠ **切らずに数えるだけにする。**Mastodon の上限は 1 万字なので、
          // 512 で切ると Mastodon 利用者の ALT を黙って削ることになる。超過は
          // 赤字のカウンタで見せ、OK ボタンを塞いで判断はユーザーへ返す。
          maxLength: maxDescription,
          buildCounter: serverLengthCounter(descController),
          maxLengthEnforcement: MaxLengthEnforcement.none,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('キャンセル'),
          ),
          ValueListenableBuilder<TextEditingValue>(
            valueListenable: descController,
            builder: (context, value, _) => TextButton(
              onPressed: serverTextLength(value.text) > maxDescription
                  ? null
                  : () => Navigator.pop(dialogContext, value.text),
              child: const Text('OK'),
            ),
          ),
        ],
      ),
    );
    if (result != null) {
      setState(() => entry.description = result);
      _scheduleDraftSave();
    }
  }

  /// 添付エントリの画像 [ImageProvider] を返す。画像でない (動画 / 音声 /
  /// 非画像の Drive ファイル) 場合は null。プレビュー可否の判定も兼ねる。
  ImageProvider? _attachmentImageProvider(_MediaEntry entry) {
    if (entry.isDrive) {
      final df = entry.driveFile!;
      final isImage =
          df.type == AttachmentType.image || df.type == AttachmentType.gifv;
      if (!isImage) return null;
      // プレビューは確認用途のため可能なら原寸 URL を使う。
      final url = df.url.isNotEmpty ? df.url : (df.previewUrl ?? '');
      return url.isNotEmpty ? NetworkImage(url) : null;
    }
    final isVideo = _isVideo(entry.file!.mimeType, entry.file!.path);
    final isAudio =
        !isVideo && _isAudio(entry.file!.mimeType, entry.file!.path);
    if (isVideo || isAudio) return null;
    return FileImage(File(entry.file!.path));
  }

  /// 添付サムネのタップ時に開く編集メニュー (#769)。従来はトリミングがサムネ
  /// 角アイコン、ALT / 文字入れがフルスクリーンプレビュー経由と入口が分散して
  /// いた。サムネタップでこの 1 枚のメニューを開き、全編集操作をここから分岐
  /// させて一貫した動線にまとめる（アクションメニューの設計方針に沿う）。
  ///
  /// 「拡大して確認」「トリミング・回転」「文字・スタンプ・画像を重ねる」は差し替え可能な
  /// ローカル画像のみ。動画等プレビュー・編集できないエントリでは「説明 (ALT)」
  /// のみ表示する。削除はサムネ右上の × に残す（クイック操作）。
  Future<void> _showAttachmentMenu(int index) async {
    final entry = _attachmentAt(index);
    if (entry == null) return;
    final croppable = _isCroppableImage(entry);
    final previewable = _attachmentImageProvider(entry) != null;
    final action = await showModalBottomSheet<_AttachmentMenuAction>(
      context: context,
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (previewable)
              ListTile(
                leading: const Icon(Icons.zoom_in),
                title: const Text('拡大して確認'),
                onTap: () =>
                    Navigator.pop(sheetContext, _AttachmentMenuAction.preview),
              ),
            if (croppable)
              ListTile(
                leading: const Icon(Icons.crop_rotate),
                title: const Text('トリミング・回転'),
                onTap: () =>
                    Navigator.pop(sheetContext, _AttachmentMenuAction.crop),
              ),
            if (croppable)
              ListTile(
                leading: const Icon(Icons.layers_outlined),
                title: const Text('文字・スタンプ・画像を重ねる'),
                onTap: () => Navigator.pop(
                  sheetContext,
                  _AttachmentMenuAction.addOverlay,
                ),
              ),
            ListTile(
              leading: const Icon(Icons.subtitles_outlined),
              title: const Text('説明 (ALT)'),
              onTap: () => Navigator.pop(
                sheetContext,
                _AttachmentMenuAction.editDescription,
              ),
            ),
          ],
        ),
      ),
    );
    if (!mounted || action == null) return;
    switch (action) {
      case _AttachmentMenuAction.preview:
        await _openAttachmentViewer(index);
      case _AttachmentMenuAction.crop:
        await _cropImage(index);
      case _AttachmentMenuAction.addOverlay:
        await _addOverlay(index);
      case _AttachmentMenuAction.editDescription:
        await _editDescription(index);
    }
  }

  /// 添付画像を原寸で確認するフルスクリーンビューアを開く (#660 / #769)。編集
  /// メニューの「拡大して確認」から呼ぶ。閲覧専用（編集操作はメニュー側）。
  Future<void> _openAttachmentViewer(int index) async {
    final entry = _attachmentAt(index);
    if (entry == null) return;
    final provider = _attachmentImageProvider(entry);
    if (provider == null) return;
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => _AttachmentPreviewScreen(image: provider),
        fullscreenDialog: true,
      ),
    );
  }

  Future<void> _openEpisodeBrowser() async {
    // 返るのは、選んだエピソードの本文（String）か、エピソードブラウザから
    // Annict へ投稿し終えた印（AnnictPosted）。
    final result = await context.push<Object?>(
      '/episodes',
      extra: extraWithProviderScope(context),
    );
    if (result is AnnictPosted && mounted) {
      _closeAfterAnnictPosted();
      return;
    }
    if (result is String && mounted) {
      _controller.text = result.replaceFirst(RegExp(r'^---\n'), '');
      _controller.selection = TextSelection.collapsed(
        offset: _controller.text.length,
      );
    }
  }

  // 番組表エントリから直接 Annict 感想投稿画面に遷移する (#298)。
  // annict_episode_id が埋まっているエントリ (= 実在番組) のみ呼ばれる前提。
  // 当該ユーザーが Annict 未連携 (annictLinked == false) の場合はまず連携
  // フローを促し、連携できたら record 画面へ進む (#611)。旧モロヘイヤは
  // annictLinked が true にフォールバックし従来どおり直行する。
  Future<void> _openAnnictRecord(MulukhiyaProgram program) async {
    final episodeId = program.annictEpisodeId;
    if (episodeId == null) return;
    if (ref.read(currentMulukhiyaProvider)?.annictLinked == false) {
      final linked = await runAnnictLinkFlow(context, ref);
      if (!linked || !mounted) return;
    }
    final episodeLabel = [
      if (program.episode != null)
        '${program.episode}${program.episodeSuffix?.isNotEmpty == true ? program.episodeSuffix! : '話'}',
      if (program.subtitle != null) program.subtitle!,
    ].join(' ');
    final result = await context.push<Object?>(
      '/annict/record',
      extra: extraWithProviderScope(context, {
        'args': AnnictRecordScreenArgs(
          episodeId: episodeId,
          workTitle: program.series ?? program.name,
          episodeLabel: episodeLabel,
        ),
      }),
    );
    if (result is AnnictPosted && mounted) _closeAfterAnnictPosted();
  }

  /// Annict へ投稿し終えたら、投稿フォームも閉じて開く前の画面へ戻る (#584)。
  ///
  /// ⚠ `go('/home')` で畳まない。デッキから開いた投稿フォームなら /deck ごと
  /// 消えてタブ表示に落ちる (#1319)。入力中の本文は離脱時保存 (#966) が拾う。
  /// 投稿フォームは投稿していないので、開いた側へは何も返さない。
  void _closeAfterAnnictPosted() => popOrGo(context, '/home');

  /// ナウプレ挿入 (#466)。優先順位リゾルバで現在再生中の曲を取得し、本文末尾に
  /// 整形テキストを挿入する。取れなければ SnackBar で知らせる。
  ///
  /// 整形は**クライアント側で確定**（design §責務分担、2026-06-05）。
  /// `formatNowPlayingFallback` が主整形器で、モロヘイヤのテキスト整形には依存
  /// しない。モロヘイヤ #4382 は「整形器」ではなく「メタデータ → 共有 URL の
  /// enrich プロキシ」へ再定義され、URL を持たない源への URL 補完を将来オプション
  /// として配線する余地を残す（現状は補完なしで実用十分）。
  Future<void> _insertNowPlaying() async {
    // 連打ガード。取得中の再入を弾き、多重 append を防ぐ。
    if (_insertingNowPlaying) return;
    setState(() => _insertingNowPlaying = true);
    try {
      final resolver = ref.read(nowPlayingResolverProvider);
      NowPlayingInfo? info;
      try {
        info = await resolver.currentlyPlaying();
      } on NowPlayingPermissionException catch (e) {
        if (!mounted) return;
        if (e.reason == 'spotify_reauth') {
          // Spotify 連携トークンが失効 (mulukhiya 403)。「曲なし」と誤誘導せず、
          // 設定画面への再連携導線を出す (#570)。
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: const Text('Spotify との連携が切れています。設定画面で連携し直してください。'),
              action: SnackBarAction(
                label: '設定',
                onPressed: () {
                  Navigator.of(context).push(
                    MaterialPageRoute(
                      builder: (_) => const AccountSettingsScreen(),
                    ),
                  );
                },
              ),
            ),
          );
          return;
        }
        // OS の許可不足（macOS ミュージック.app への Apple Events が TCC
        // 「オートメーション」で拒否 / 応答待ち #668）。「曲なし」と誤誘導せず、
        // 解消手順を案内する。denied は設定変更が要るので Sentry にも残す。
        final pending = e.reason == 'automation_pending';
        // どのアプリの許可かで名前を変える（Spotify はミュージックとは別に
        // 確認が出る・#1276）。
        final app = e.appName ?? 'ミュージック';
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              pending
                  ? '$appへのアクセスを許可するか確認したうえで、もう一度お試しください。'
                  : '$appへのアクセスが許可されていません。システム設定 ＞ プライバシーとセキュリティ ＞ オートメーション で capsicum に$appの操作を許可してください。',
            ),
          ),
        );
        if (!pending) {
          Sentry.captureMessage(
            'nowplaying: music automation denied',
            level: SentryLevel.warning,
            withScope: (scope) {
              scope.setTag(
                'nowplaying.source',
                e.appName == 'Spotify' ? 'spotify_app' : 'apple_music',
              );
              scope.setTag('nowplaying.error', e.reason);
              scope.fingerprint = ['nowplaying', 'automation_denied'];
            },
          );
        }
        return;
      } catch (e) {
        // resolver / provider は例外を null に倒す契約だが、契約破りで投げても
        // 落とさず観測する。異常系（D-Bus 権限・SMTC チャンネル例外等）を後追い
        // できるよう breadcrumb を残す（他の best-effort 経路 #553 と同水準）。
        // 曲名等 PII は載せず型名のみ。
        Sentry.addBreadcrumb(
          Breadcrumb(
            category: 'compose.nowplaying',
            message: 'fetch_failed: ${e.runtimeType}',
            level: SentryLevel.warning,
          ),
        );
        info = null;
      }
      if (!mounted) return;
      if (info == null) {
        // 「本当に再生していない正常系」と「源が壊れている異常系」は当層では
        // 区別しきれない（provider が握り潰す）が、押下のたびに取れなかった事実
        // を残すと、内部ベータ検証で「無音で源が壊れている」を切り分けられる
        // (#466)。breadcrumb のみで、ここでは Sentry イベント化しない。
        Sentry.addBreadcrumb(
          Breadcrumb(
            category: 'compose.nowplaying',
            message: 'no_track',
            level: SentryLevel.info,
          ),
        );
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('現在再生中の曲がありません')));
        return;
      }
      // URL を持たない源 (Apple Music / MPRIS / SMTC) は、モロヘイヤ enrich で
      // 共有 URL を任意に補完する (#669)。enrich が無効・未ヒット・失敗でも元の
      // info をそのまま整形するため投稿は成立する（URL なしフォールバック）。
      // ⚠ 補完は上積み。呼ばれる側は失敗を null に倒す契約だが、破られても
      // 本文の挿入まで巻き込まない（元の info のまま進める）。
      var enriched = info;
      try {
        enriched = await _resolveNowPlayingArtist(enriched);
      } catch (e) {
        // 名義の引き直しも上積み (#1388)。失敗したら源の名義のまま進める。
        debugLogException('nowplaying artist resolve error', e);
      }
      try {
        enriched = await _enrichNowPlayingUrl(enriched);
      } catch (e) {
        debugLogException('nowplaying enrich error', e);
        Sentry.addBreadcrumb(
          Breadcrumb(
            category: 'compose.nowplaying',
            message: 'enrich_failed: ${e.runtimeType}',
            level: SentryLevel.warning,
          ),
        );
      }
      if (!mounted) return;
      _appendToBody(formatNowPlayingFallback(enriched));
      // ジャケットを添付する (#1133)。本文を先に入れてから取りに行く（取得を
      // 待っている間も、何が入るかは見えている）。
      await _attachNowPlayingArtwork(enriched);
    } finally {
      if (mounted) setState(() => _insertingNowPlaying = false);
    }
  }

  /// 共有（push）動線の本文初期化 (#729)。
  ///
  /// ShareExtension は URL しか渡さずメタ（Title/Album/Artist）を持たないため、
  /// まず [composeSharedNowPlaying] の即時フォールバック（同一行 `#nowplaying <url>`、
  /// モロヘイヤ post-time enrich 任せ）を入れる。プリセット＋オンラインかつ単一 URL
  /// なら、モロヘイヤ resolve-by-URL でメタを解決し、**in-app と同じ
  /// [formatNowPlayingFallback]** に非同期で差し替える（段階的劣化: 取れれば自己完結
  /// フォーマット、ダメならフォールバック据え置き）。
  void _initSharedNowPlaying(String sharedText) {
    final fallback = '${composeSharedNowPlaying(sharedText)}\n';
    _controller.text = fallback;
    _controller.selection = TextSelection.collapsed(
      offset: _controller.text.length,
    );

    final account = ref.read(currentAccountProvider);
    final mulukhiya = account?.mulukhiya;
    if (account == null ||
        mulukhiya == null ||
        !mulukhiya.nowplayingUrlResolverEnabled ||
        !isSingleNowPlayingUrl(sharedText)) {
      return; // 非プリセット / 機能無効 / URL でない不透明テキストはフォールバック据え置き。
    }
    unawaited(
      _upgradeSharedNowPlaying(account, mulukhiya, sharedText, fallback),
    );
  }

  /// 共有 URL を resolve-by-URL でメタ解決し、整形版へ差し替える (#729)。失敗・
  /// 未ヒットはフォールバックのまま。ユーザーが既に本文を編集していたら差し替え
  /// ない（[fallback] と一致するときだけ上書き）。
  Future<void> _upgradeSharedNowPlaying(
    Account account,
    MulukhiyaService mulukhiya,
    String url,
    String fallback,
  ) async {
    final NowPlayingInfo? info;
    try {
      info = await mulukhiya.resolveNowPlayingByUrl(
        accessToken: account.userSecret.accessToken,
        url: url.trim(),
      );
    } catch (_) {
      return; // resolveNowPlayingByUrl は null に倒す契約だが、防御的にフォールバック維持。
    }
    if (info == null || !mounted) return;
    if (_controller.text != fallback) return; // ユーザー編集済みなら触らない。
    final upgraded = '${formatNowPlayingFallback(info)}\n';
    _controller.text = upgraded;
    _controller.selection = TextSelection.collapsed(offset: upgraded.length);
  }

  /// 源が曲のページを教えてくれた回（Linux の Spotify・#1388）に、モロヘイヤの
  /// resolve-by-URL (#729) で名義を引き直す。整形の規則は
  /// [nowPlayingWithResolvedArtist] の doc。機能が無効・引けない・失敗のときは
  /// [info] のまま。
  Future<NowPlayingInfo> _resolveNowPlayingArtist(NowPlayingInfo info) async {
    final trackUrl = info.sourceTrackUrl;
    if (trackUrl == null) return info;
    final account = ref.read(currentAccountProvider);
    final mulukhiya = account?.mulukhiya;
    if (account == null ||
        mulukhiya == null ||
        !mulukhiya.nowplayingUrlResolverEnabled) {
      return info;
    }
    final resolved = await mulukhiya.resolveNowPlayingByUrl(
      accessToken: account.userSecret.accessToken,
      url: trackUrl.toString(),
    );
    return nowPlayingWithResolvedArtist(info, resolved);
  }

  /// URL を持たないナウプレ源に、モロヘイヤ enrich (#669 / mulukhiya #4382) で
  /// 共有 URL を任意補完する。enrich 無効 (フラグ off / 旧モロヘイヤ) ・title 欠落・
  /// 未ヒット・失敗のときは元の [info] をそのまま返す（クライアント整形へ）。
  Future<NowPlayingInfo> _enrichNowPlayingUrl(NowPlayingInfo info) async {
    if (info.url != null) return info; // URL を持つ源 (Spotify 等) は補完不要。
    final account = ref.read(currentAccountProvider);
    final mulukhiya = account?.mulukhiya;
    if (account == null ||
        mulukhiya == null ||
        !mulukhiya.nowplayingResolverEnabled) {
      return info;
    }
    final title = info.title;
    if (title == null || title.trim().isEmpty) {
      return info; // resolve は title 必須。
    }
    final resolved = await mulukhiya.resolveNowPlaying(
      accessToken: account.userSecret.accessToken,
      title: title,
      artist: info.artist,
      album: info.album,
      sourceAppName: info.sourceAppName,
      prefer: ref.read(nowPlayingUrlProviderProvider).apiValue,
    );
    if (resolved == null) return info;
    // ジャケットの URL も一緒に受け取る (#1133)。⚠ **源が自前で持っている
    // アートワーク（MPRIS 等）を優先する** —— いま鳴っている音源そのものの絵で、
    // 検索で引いた絵より確か。モロヘイヤのぶんは、源が持っていないときの補い。
    return info.copyWith(
      url: resolved.url,
      artworkUrl: info.artworkUrl ?? resolved.artworkUrl,
    );
  }

  /// [uri] のジャケットが、いま添付に並んでいるか (#1133)。⚠ 「ナウプレを
  /// 挿入」を続けて押したとき、同じジャケットを 2 枚添付しない。⚠ 外した
  /// ものは数えない（#1329・[_MediaEntry.nowPlayingArtwork]）。
  bool _hasNowPlayingArtwork(Uri uri) =>
      _attachments.any((entry) => entry.nowPlayingArtwork == uri);

  /// ナウプレのアートワーク（ジャケット画像）を添付に足す (#1133)。
  ///
  /// ⚠⚠ **目的は「再生中の曲のジャケットを、どの環境でも添付できる」こと**
  /// （2026-10-09 pooza）。以前は「URL を持つ源には添付しない」と決めていたが、
  /// それは手段で、補完で URL が付いた回に添付を諦める理由にならない。
  /// Mastodon は添付のある投稿にプレビューカードを出さないので、同じ絵が 2 枚
  /// 並ぶこともない。
  ///
  /// ⚠ **失敗しても投稿は止めない。**ジャケットは上積みで、取れなければ本文
  /// だけのナウプレになる（従来と同じ）。
  ///
  /// ⚠ リサイズ / 形式変換はしない（決定事項 3）。モロヘイヤが返すのは一辺
  /// 480px 程度で、添付としてそのまま使える大きさ。
  Future<void> _attachNowPlayingArtwork(NowPlayingInfo info) async {
    final uri = info.artworkUrl;
    if (uri == null) {
      // ネイティブが理由を返した回は、それも残す (#1283)。「源が絵を持って
      // いない」と「絵はあったが書き出せなかった」を分けられる。
      _noteNowPlayingArtwork(nowPlayingArtworkNoSourceOutcome(info));
      return;
    }
    if (_hasNowPlayingArtwork(uri)) {
      _noteNowPlayingArtwork('already_attached', uri);
      return;
    }
    // ⚠ 投票とメディアは同居できない（Mastodon）。自動で足して投稿を失敗させない。
    if (_pollEnabled) {
      _noteNowPlayingArtwork('skipped_poll', uri);
      return;
    }
    final XFile? file;
    try {
      file = await fetchNowPlayingArtwork(
        uri,
        tempDir: await getTemporaryDirectory(),
      );
    } catch (e) {
      // 契約では null に倒すが、破られても投稿フォームを巻き込まない。
      debugLogException('nowplaying artwork fetch error', e);
      _noteNowPlayingArtwork('fetch_failed', uri);
      return;
    }
    if (file == null) {
      _noteNowPlayingArtwork('fetch_null', uri);
      return;
    }
    if (!mounted) return;
    // ⚠⚠ **取得を待つ間に変わった条件を見直す**（リリース前レビュー・2026-10-10）。
    // 本文は先に入っているので、取得（最大 15 秒）を待たずに送信できる。
    // 送信が始まったあとに足すと、添付は投稿に載らないうえ、下の下書き保存が
    // 送信の入口で止めた保存を張り直す（#1012 の競合が戻る）。
    // ⚠ 待つ間に投票を有効にした回も足さない（上の入口と同じ理由）。
    if (_sending || _pollEnabled) {
      _noteNowPlayingArtwork(
        _sending ? 'skipped_sending' : 'skipped_poll',
        uri,
      );
      return;
    }
    final before = _attachments.length;
    await _addLocalMedia([file]);
    if (!mounted) return;
    if (_attachments.length == before) {
      _noteNowPlayingArtwork('not_added', uri);
      return;
    }
    _noteNowPlayingArtwork('attached', uri);
    // 読み上げに何も出ない添付にしない。⚠ 利用者が書いた ALT は上書きしない
    // （ここで足した直後の 1 枚にだけ入れる）。
    setState(() {
      _attachments.last
        ..nowPlayingArtwork = uri
        ..description = nowPlayingArtworkAlt(info);
    });
    _scheduleDraftSave();
  }

  /// ジャケットがどの段で付いた / 付かなかったかを残す（v2.2 のリリース前
  /// レビュー）。
  ///
  /// ジャケットは「取れなくても投稿は止めない」ので、失敗はすべて無言で抜ける。
  /// 記録が無いと、「付かなかった」という報告を受けても、源が絵を持って
  /// いなかったのか・取得で落ちたのか・添付の段で弾かれたのかを切り分けられない
  /// （#1273 の動作確認で実際に手間取った）。
  ///
  /// ⚠ breadcrumb だけで、イベントにはしない。⚠ **載せるのは理由と、出どころの
  /// 種別（`file` / `https`）だけ。**パス・URL・曲名は載せない。
  void _noteNowPlayingArtwork(String outcome, [Uri? uri]) {
    Sentry.addBreadcrumb(
      Breadcrumb(
        category: 'compose.nowplaying',
        message: uri == null
            ? 'artwork: $outcome'
            : 'artwork: $outcome (${uri.scheme})',
        level: SentryLevel.info,
      ),
    );
  }

  /// 本文末尾に [snippet] を追記する。直前が改行でなければ改行を 1 つ挟む。
  /// カーソルは末尾へ移す。
  void _appendToBody(String snippet) {
    final current = _controller.text;
    final separator = (current.isNotEmpty && !current.endsWith('\n'))
        ? '\n'
        : '';
    final next = '$current$separator$snippet';
    _controller.text = next;
    _controller.selection = TextSelection.collapsed(offset: next.length);
  }

  Future<void> _showTagsetSheet() async {
    final mulukhiya = ref.read(currentMulukhiyaProvider);
    if (mulukhiya == null) return;

    showModalBottomSheet(
      context: context,
      builder: (sheetContext) {
        return _TagsetSheet(
          mulukhiya: mulukhiya,
          annictEnabled: mulukhiya.annictEnabled,
          onSelect: (program) {
            Navigator.pop(sheetContext);
            _insertTagsetYaml(program);
          },
          onClear: () {
            Navigator.pop(sheetContext);
            _insertTagsetYaml(null);
            _restoreDecoration();
          },
          onEpisodeBrowser: () {
            Navigator.pop(sheetContext);
            _openEpisodeBrowser();
          },
          onAnnictRecord: (program) {
            Navigator.pop(sheetContext);
            _openAnnictRecord(program);
          },
          onReload: () async {
            try {
              await mulukhiya.updateProgram();
              if (sheetContext.mounted) {
                Navigator.pop(sheetContext);
              }
              if (mounted) {
                ScaffoldMessenger.of(
                  context,
                ).showSnackBar(const SnackBar(content: Text('番組表を更新しました')));
              }
            } catch (e) {
              if (sheetContext.mounted) {
                Navigator.pop(sheetContext);
              }
              if (mounted) {
                ScaffoldMessenger.of(
                  context,
                ).showSnackBar(const SnackBar(content: Text('更新に失敗しました')));
              }
            }
          },
        );
      },
    );
  }

  void _insertTagsetYaml(MulukhiyaProgram? program) {
    final String yaml;

    if (program == null) {
      yaml = 'command: user_config\ntagging:\n  user_tags: null';
    } else {
      final tags = <String>[];
      if (program.series != null) tags.add(program.series!);
      if (program.air) tags.add('エア番組');
      if (program.livecure) tags.add('実況');
      if (program.episode != null) {
        final suffix = (program.episodeSuffix?.isNotEmpty ?? false)
            ? program.episodeSuffix!
            : '話';
        tags.add('${program.episode}$suffix');
      }
      if (program.subtitle != null) tags.add(program.subtitle!);
      tags.addAll(program.extraTags);

      final yamlTags = tags.map((t) => '  - $t').join('\n');
      final lines = ['command: user_config', 'tagging:', '  user_tags:'];
      lines.add(yamlTags);
      if (program.minutes != null) {
        lines.add('  minutes: ${program.minutes}');
        lines.add('decoration:');
        lines.add('  minutes: ${program.minutes}');
      }
      yaml = lines.join('\n');
    }

    _controller.text = yaml;
    _controller.selection = TextSelection.collapsed(
      offset: _controller.text.length,
    );
  }

  /// テンプレート選択シートを開く (#767)。選択で本文・CW を差し替える
  /// （既存入力があれば上書き確認する）。管理画面への導線も出す。
  Future<void> _showTemplateSheet() async {
    final account = ref.read(currentAccountProvider);
    final mulukhiya = account?.mulukhiya;
    if (account == null || mulukhiya == null) return;

    await showModalBottomSheet(
      context: context,
      builder: (sheetContext) {
        return _TemplateSheet(
          mulukhiya: mulukhiya,
          accessToken: account.userSecret.accessToken,
          history: ref.read(composeTemplateHistoryProvider),
          onSelect: (template) async {
            Navigator.pop(sheetContext);
            await _applyTemplateFromSheet(template);
          },
          onManage: () {
            Navigator.pop(sheetContext);
            context.push(
              '/templates/manage',
              extra: extraWithProviderScope(context),
            );
          },
          onLoaded: (templates) {
            // 取得できた id 集合で使用履歴を掃除する（削除済みを落とす）。
            ref
                .read(composeTemplateHistoryProvider.notifier)
                .retain(templates.map((t) => t.id).toSet());
          },
          onLoadError: (e, st) => reportOpFailure(
            tagKey: 'template.op',
            operation: 'load_sheet',
            error: e,
            stackTrace: st,
            account: account,
          ),
        );
      },
    );
  }

  /// サーバー下書きのクイックチューザを開く (#963)。テンプレートと同じく、
  /// 選択と保存が compose 内で完結するようにするための導線。
  Future<void> _showDraftSheet() async {
    final adapter = ref.read(currentAdapterProvider);
    if (adapter is! DraftSupport) return;
    final account = ref.read(currentAccountProvider);

    await showModalBottomSheet(
      context: context,
      builder: (sheetContext) {
        return _DraftSheet(
          draftSupport: adapter as DraftSupport,
          onSelect: (draft) async {
            Navigator.pop(sheetContext);
            await _restoreDraftFromSheet(draft);
          },
          onLoadError: (e, st) => reportOpFailure(
            tagKey: 'draft.op',
            operation: 'load_sheet',
            error: e,
            stackTrace: st,
            account: account,
          ),
        );
      },
    );
  }

  /// シートから選んだ下書きを開く (#963)。
  ///
  /// **本文を in-place で差し替えず、compose を丸ごと開き直す**（テンプレートとは
  /// ここが違う）。理由:
  ///
  /// - `_saveServerDraft` は `inReplyToId` / `quoteId` / `channelId` も保存する。
  ///   開いている compose の返信先やチャンネルを途中で差し替えるのは安全でない
  /// - 開き直せば router の既存 seeding 経路（`restoreDraft` から reply / quote /
  ///   channel を取る分岐・#833）がそのまま効く。復元ロジックを二重に書かない
  /// - **`_restoredDraftId` の付け替えが起きない。** in-place だと「下書き A を
  ///   復元中に B を選ぶ」で A の id を手放す後始末が要り、漏らすと選び直しただけで
  ///   A が消える / 消え残る。State ごと作り直せばこの分岐自体が発生しない
  ///
  /// ⚠ `pushReplacement` は現在の入力を捨てるので、**先に上書き確認**する。
  /// 確認を通ったらローカル自動保存 (#966) も破棄する。これをしないと離脱時の
  /// [PopScope] が「上書きします」と言った本文を書き戻し、次に素の compose を
  /// 開いたときに復活する。
  Future<void> _restoreDraftFromSheet(Draft draft) async {
    final hasContent =
        _controller.text.trim().isNotEmpty ||
        _cwController.text.trim().isNotEmpty ||
        _attachments.isNotEmpty;
    if (hasContent) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('下書きを開く'),
          content: const Text('現在の入力内容は破棄されます。よろしいですか？'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('キャンセル'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('開く'),
            ),
          ],
        ),
      );
      if (ok != true || !mounted) return;
    }
    // ⚠ `pushReplacement` は pop を伴うので #966 の離脱時保存が走り、「破棄します」と
    // 言った本文が置き場へ書き戻る。先に消して止める。⚠ この画面がまだ保存して
    // いなければ、置き場にある別の書きかけには触らない (#1480・
    // [ComposeDraftStore.clear])。
    if (_draftAutoSave) {
      await _clearDraft();
    }
    if (!mounted) return;
    context.pushReplacement(
      '/compose',
      extra: extraWithProviderScope(context, {'restoreDraft': draft}),
    );
  }

  /// テンプレートの内容を本文・CW へ反映し、使用履歴を更新する。CW は空なら
  /// 触らない（既存の CW を消さない）。呼び出し側で必要なら setState する。
  void _applyTemplateContent(ComposeTemplate template) {
    _controller.text = template.body;
    _controller.selection = TextSelection.collapsed(
      offset: _controller.text.length,
    );
    // 本文と同じく CW もテンプレートで完全に置き換える（「上書き」の語意に揃える）。
    // CW を持たないテンプレートを当てたら、以前の CW は消す。
    final cw = template.cw;
    if (cw != null && cw.isNotEmpty) {
      _cwEnabled = true;
      _cwController.text = cw;
    } else {
      _cwEnabled = false;
      _cwController.clear();
    }
    ref.read(composeTemplateHistoryProvider.notifier).touch(template.id);
  }

  /// シートからの適用。本文か CW に入力があれば上書き確認してから反映する。
  Future<void> _applyTemplateFromSheet(ComposeTemplate template) async {
    final hasContent =
        _controller.text.trim().isNotEmpty ||
        _cwController.text.trim().isNotEmpty;
    if (hasContent) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('テンプレートを適用'),
          content: Text('現在の入力内容を「${template.name}」で上書きします。よろしいですか？'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('キャンセル'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('上書き'),
            ),
          ],
        ),
      );
      if (ok != true || !mounted) return;
    }
    setState(() => _applyTemplateContent(template));
  }

  /// 現在の本文・CW を新しいテンプレートとして保存する (#767)。AppBar メニュー
  /// から呼ぶ。名前だけ入力してもらい、本文・CW は現在の入力から取る。
  Future<void> _saveCurrentAsTemplate() async {
    final account = ref.read(currentAccountProvider);
    final mulukhiya = account?.mulukhiya;
    if (account == null || mulukhiya == null) return;
    final messenger = ScaffoldMessenger.of(context);

    final name = await _promptTemplateName();
    if (name == null || !mounted) return;

    final body = _controller.text;
    final cw = _cwEnabled && _cwController.text.trim().isNotEmpty
        ? _cwController.text
        : null;
    try {
      await mulukhiya.createComposeTemplate(
        accessToken: account.userSecret.accessToken,
        name: name,
        body: body,
        cw: cw,
      );
      messenger.showSnackBar(const SnackBar(content: Text('テンプレートを保存しました')));
    } on DioException catch (e, st) {
      // 想定内の 4xx（409 上限 / 422 検証）は専用文面で案内し、Sentry には上げない。
      // 5xx・ネットワークだけ計装する（template.op の fingerprint を実障害に保つ）。
      final status = e.response?.statusCode;
      final message = composeTemplateErrorMessage(
        e,
        fallback: 'テンプレートの保存に失敗しました',
      );
      messenger.showSnackBar(SnackBar(content: Text(message)));
      if (status != null && status < 500) return;
      reportOpFailure(
        tagKey: 'template.op',
        operation: 'create_from_compose',
        error: e,
        stackTrace: st,
        account: account,
      );
    } catch (e, st) {
      reportOpFailure(
        tagKey: 'template.op',
        operation: 'create_from_compose',
        error: e,
        stackTrace: st,
        account: account,
      );
      messenger.showSnackBar(const SnackBar(content: Text('テンプレートの保存に失敗しました')));
    }
  }

  /// テンプレート名を入力させる。空名は保存を無効化する（サーバー契約で必須）。
  Future<String?> _promptTemplateName() {
    return showDialog<String>(
      context: context,
      builder: (context) => const _TemplateNameDialog(),
    );
  }

  Future<void> _restoreDecoration() async {
    final account = ref.read(currentAccountProvider);
    final mulukhiya = account?.mulukhiya;
    if (account == null || mulukhiya == null) return;
    try {
      await mulukhiya.restoreDecoration(account.userSecret.accessToken);
    } catch (e) {
      // best-effort。失敗してもユーザー操作には支障なし。
      // モロヘイヤ側の不調・API 変更を breadcrumb で観測可能にする (#553)。
      Sentry.addBreadcrumb(
        Breadcrumb(
          category: 'compose.decoration.restore',
          message: e.runtimeType.toString(),
          level: SentryLevel.warning,
        ),
      );
    }
  }

  Future<void> _showPreview() async {
    final text = _controller.text;
    if (text.trim().isEmpty && !_pollEnabled) return;
    final account = ref.read(currentAccountProvider);
    final user = account?.user;
    if (user == null) return;

    final emojiSize = ref.read(emojiSizeProvider);
    final allEmojis = {...user.emojis};

    // サーバーのカスタム絵文字を取得してマップに追加
    final adapter = account?.adapter;
    if (adapter != null && adapter is CustomEmojiSupport) {
      try {
        final serverEmojis = await (adapter as CustomEmojiSupport).getEmojis();
        for (final e in serverEmojis) {
          allEmojis.putIfAbsent(e.shortcode, () => e.url);
        }
      } catch (e) {
        // 取得失敗時はユーザー絵文字のみでフォールバック。サーバー側 API 変更・
        // rate-limit を breadcrumb で観測可能にする (#553)。
        Sentry.addBreadcrumb(
          Breadcrumb(
            category: 'compose.emoji.fetch',
            message: e.runtimeType.toString(),
            level: SentryLevel.warning,
          ),
        );
      }
    }
    if (!mounted) return;

    // Collect poll options if enabled.
    final pollOptions = _pollEnabled
        ? _pollControllers
              .map((c) => c.text.trim())
              .where((t) => t.isNotEmpty)
              .toList()
        : <String>[];

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      builder: (sheetContext) {
        final theme = Theme.of(sheetContext);
        final baseStyle = theme.textTheme.bodyMedium ?? const TextStyle();
        final renderer = ContentRenderer(
          baseStyle: baseStyle,
          resolveEmoji: (shortcode) {
            final url = allEmojis[shortcode];
            if (url != null) return url;
            final host = user.host;
            if (host != null) {
              return fallbackEmojiUrl(host, shortcode);
            }
            return null;
          },
          emojiSize: emojiSize,
          animateMfm: ref.read(mfmAnimationEnabledProvider),
        );
        final contentSpan = renderer.renderMfm(text);

        return SafeArea(
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.of(sheetContext).size.height * 0.7,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Padding(
                  padding: const EdgeInsets.all(16),
                  child: Row(
                    children: [
                      Text('プレビュー', style: theme.textTheme.titleMedium),
                      const Spacer(),
                      IconButton(
                        icon: const Icon(Icons.close),
                        tooltip: MaterialLocalizations.of(
                          sheetContext,
                        ).closeButtonTooltip,
                        onPressed: () => Navigator.pop(sheetContext),
                      ),
                    ],
                  ),
                ),
                if (_cwEnabled && _cwController.text.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: Row(
                      children: [
                        Icon(
                          Icons.warning_amber,
                          size: 16,
                          color: theme.colorScheme.error,
                        ),
                        const SizedBox(width: 4),
                        Expanded(
                          child: Text(
                            _cwController.text,
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              color: theme.colorScheme.error,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                Flexible(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (text.trim().isNotEmpty)
                          SizedBox(
                            width: double.infinity,
                            child: RichText(text: contentSpan),
                          ),
                        if (pollOptions.isNotEmpty) ...[
                          const SizedBox(height: 12),
                          ...pollOptions.map(
                            (option) => Padding(
                              padding: const EdgeInsets.only(bottom: 6),
                              child: Container(
                                width: double.infinity,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                  vertical: 10,
                                ),
                                decoration: BoxDecoration(
                                  border: Border.all(
                                    color: theme.colorScheme.outline,
                                  ),
                                  borderRadius: BorderRadius.circular(8),
                                ),
                                child: Text(option),
                              ),
                            ),
                          ),
                          Padding(
                            padding: const EdgeInsets.only(top: 4),
                            child: Text(
                              '${_pollMultiple ? "複数選択可" : "単一選択"}'
                              ' · ${_formatPollDuration(_pollExpiresIn)}',
                              style: theme.textTheme.bodySmall,
                            ),
                          ),
                        ],
                        if (_attachments.isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.only(top: 12),
                            child: Text(
                              '添付メディア: ${_attachments.length}件',
                              style: theme.textTheme.bodySmall,
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  static String _formatPollDuration(int seconds) {
    if (seconds >= 86400) {
      final days = seconds ~/ 86400;
      return '$days日';
    }
    if (seconds >= 3600) {
      final hours = seconds ~/ 3600;
      return '$hours時間';
    }
    return '${seconds ~/ 60}分';
  }

  /// CW を付けると添付も閲覧注意になる。
  ///
  /// ⚠ **CW 欄が開いているだけでは閲覧注意にしない (#1322)。**空の CW は送らない
  /// （[_submit]）ので、サーバー側の判定（`spoiler_text.present?`）と揃える。
  /// CW 欄を最初から開く設定の利用者は、欄が開いたまま CW を書かずに投稿するのが
  /// 普通で、欄の開閉で見ると**添付がすべて閲覧注意になる**。
  bool get _effectiveSensitive =>
      (_cwEnabled && _cwController.text.trim().isNotEmpty) || _sensitiveEnabled;

  Future<void> _pickScheduleDate() async {
    // ⚠ 選ばせ方と下限は、予約投稿一覧の「時刻を変更」と共有する (#1212)。
    final scheduled = await pickScheduleDateTime(
      context,
      initial: _scheduledAt,
    );
    if (scheduled == null || !mounted) return;
    setState(() => _scheduledAt = scheduled);
  }

  // ツールバーの ON/OFF 系はいずれも名前付きメソッドにしてある (#835)。ツールバーと
  // デスクトップメニューの両方から同じ操作を呼ぶための共通化だが、それ以上に
  // **メニュー項目の値等価が成立する**ことが要点。[MenuActionEntry] は onSelected も
  // 含めて等価判定するので、その場で作った無名関数を渡すとビルドのたびに別物になり、
  // 本文を 1 文字打つたびにメニューバーが作り直される。
  void _toggleCw() => setState(() => _cwEnabled = !_cwEnabled);

  void _togglePoll() => setState(() => _pollEnabled = !_pollEnabled);

  void _toggleSensitive() => setState(() {
    _sensitiveEnabled = !_sensitiveEnabled;
    // ⚠ **自分で切り替えた ＝ 明示 (#1194 / #1195)。**既定を読めなかった
    // サーバーでも、ここを通ったら `false` を送れるようにする（送らないと
    // サーバー既定が当たって、外したつもりが外れない）。
    _sensitiveExplicit = true;
    _chosen.add(ComposeDraftStore.chosenSensitive);
  });

  /// ⚠ Akkoma の「ローカルのみ」は公開とだけ組み合わさる (#1440)。入れるときに
  /// 公開範囲を公開へ寄せる（画面に見える形で・黙って送り分けない）。
  void _toggleLocalOnly() => setState(() {
    _localOnly = !_localOnly;
    _chosen.add(ComposeDraftStore.chosenLocalOnly);
    final adapter = ref.read(currentAdapterProvider);
    if (_localOnly && !localOnlyAllowedWith(adapter, _scope)) {
      _scope = PostScope.public;
      _chosen.add(ComposeDraftStore.chosenScope);
    }
  });

  /// 公開範囲を選ぶメニュー項目のコールバック。**ビルドのたびに作り直さない**よう
  /// フィールドで一度だけ組む（上の値等価の話と同じ理由）(#835)。
  late final Map<PostScope, VoidCallback> _scopeSetters = {
    for (final scope in PostScope.values)
      scope: () => setState(() {
        _scope = scope;
        // ⚠ 組み合わせられない範囲を選んだら「ローカルのみ」を外す (#1440・Akkoma)。
        // ⚠ Misskey はどの範囲とも組み合わさるので外れない。
        if (_localOnly &&
            !localOnlyAllowedWith(ref.read(currentAdapterProvider), scope)) {
          _localOnly = false;
          // 範囲を選んだ結果として外れた ＝ これも選んだ値として残す。
          _chosen.add(ComposeDraftStore.chosenLocalOnly);
        }
        // ⚠⚠ **ここだけが「利用者が選んだ」(#1195)。**`_scope` はフォームを
        // 開いた時点でアカウントの既定が入っているので、**値が入っていること
        // は選択を意味しない**。印を付けないと、触っていない既定が下書きに
        // 「選択」として保存され、サーバー側で既定を変えても古い値が残る。
        _chosen.add(ComposeDraftStore.chosenScope);
      }),
  };

  /// 公開範囲の選択肢（[ScopeChoice]）を選んだとき (#1458)。[_scopeSetters] と
  /// 同じ理由でフィールドに一度だけ組む。
  ///
  /// - スイッチで見せるサーバー（Misskey）: 公開範囲だけを変える（スイッチは別）
  /// - 公開範囲として見せるサーバー（Akkoma）: 「ローカル限定」なら公開 +
  ///   ローカルのみ、ほかの範囲ならローカルのみを外す（排他の選択肢なので）
  late final Map<ScopeChoice, VoidCallback> _scopeChoiceSetters = {
    for (final scope in PostScope.values)
      ScopeChoice(scope): () => _selectScopeChoice(ScopeChoice(scope)),
    const ScopeChoice(PostScope.public, localOnly: true): () =>
        _selectScopeChoice(
          const ScopeChoice(PostScope.public, localOnly: true),
        ),
  };

  void _selectScopeChoice(ScopeChoice choice) {
    if (!localOnlyShownAsScope(ref.read(currentAdapterProvider))) {
      _scopeSetters[choice.scope]!();
      return;
    }
    setState(() {
      _scope = choice.scope;
      _localOnly = choice.localOnly;
      // ⚠ 排他の選択肢なので、範囲を選んだ ＝ ローカルのみも選んだ (#1195)。
      _chosen
        ..add(ComposeDraftStore.chosenScope)
        ..add(ComposeDraftStore.chosenLocalOnly);
    });
  }

  /// 投稿言語 / 引用許可のメニュー項目のコールバック (#971)。[_scopeSetters] と
  /// 同じ理由でフィールドに一度だけ組む。
  late final Map<String, VoidCallback> _languageSetters = {
    for (final code in composeLanguageOptions.keys)
      code: () => _selectLanguage(code),
  };

  /// ⚠ ツールバーとメニューの両方がここを通る。印を付けないと、書きかけを
  /// 戻したときに既定へ戻る (#1195)。
  void _selectLanguage(String code) {
    setState(() {
      _language = code;
      _chosen.add(ComposeDraftStore.chosenLanguage);
    });
    _scheduleDraftSave();
  }

  void _selectQuotePolicy(String policy) {
    setState(() {
      _quoteApprovalPolicy = policy;
      _chosen.add(ComposeDraftStore.chosenQuotePolicy);
    });
    _scheduleDraftSave();
  }

  late final Map<String, VoidCallback> _quoteApprovalSetters = {
    for (final policy in quoteApprovalLabels.keys)
      policy: () => _selectQuotePolicy(policy),
  };

  /// 添付 1 件ぶんのメニューコールバック (#941)。上 2 つと同じく、ビルドのたびに
  /// 無名関数を作らないよう一度組んだものを使い回す。
  ///
  /// ⚠ **キーは添付の同一性ではなく「何件目か」**。削除で並びが詰まった後も
  /// 「2 件目」の項目は *そのとき* 2 件目にあるものを指すべきで、実体の
  /// [_MediaEntry] を捕まえてはいけない。実行側（`_cropImage` 等）も index を
  /// 受け取る形なので、位置で持つのが素直。
  final Map<int, AttachmentMenuCallbacks> _attachmentCallbacks = {};

  /// 添付を index で引く。範囲外なら null (#982)。
  ///
  /// ⚠ **素で `_attachments[index]` を引かない。** #941 でデスクトップメニューが
  /// 添付ごとのサブメニューを持ち、コールバックを `_attachmentCallbacks` に
  /// **index をキーにキャッシュ**するようになった。それまでは「タップした
  /// サムネの index しか入口が無い」という構造的な安全があったが、キャッシュ
  /// された束はメニューが開いている間に添付が減っても残るので、**削除した直後の
  /// 古い項目を叩くと RangeError** になる。
  ///
  /// 落とすのは正しい（指している添付がもう無い）が、**黙って落とすと
  /// 「メニューを押したのに何も起きない」になる**ので観測は残す。
  _MediaEntry? _attachmentAt(int index) {
    if (index < 0 || index >= _attachments.length) {
      debugPrint(
        'capsicum: compose: attachment index out of range '
        '($index / ${_attachments.length})',
      );
      unawaited(
        Sentry.captureMessage(
          'compose.attachment_index_out_of_range',
          level: SentryLevel.warning,
          withScope: (scope) => scope.setTag('phase', 'compose_attachment'),
        ),
      );
      return null;
    }
    return _attachments[index];
  }

  AttachmentMenuCallbacks _callbacksForAttachment(int index) =>
      _attachmentCallbacks.putIfAbsent(
        index,
        () => AttachmentMenuCallbacks(
          preview: () => _openAttachmentViewer(index),
          crop: () => _cropImage(index),
          addOverlay: () => _addOverlay(index),
          editDescription: () => _editDescription(index),
        ),
      );

  /// Cmd+Enter (macOS) / Ctrl+Enter (Windows / Linux) での送信 (#708)。
  /// Enter 単独は従来どおり改行のまま。物理キーボードのある desktop 前提で、
  /// モバイルでは修飾キーが無いため発火しない。
  ///
  /// 二連打の弾きは [_submit] の [ReentrancyGuard] が担う (#908)。ここの
  /// `_sending` 判定は、送信中に無駄な呼び出しを立ち上げないための前段。
  void _submitFromKeyboard() {
    if (_sending) return;
    _submit();
  }

  /// ドライブ添付の ALT を、投稿の前にドライブ側へ書き戻す (#1027-F1)。
  ///
  /// ⚠ **これが無いと、編集した ALT は黙って捨てられる。**送信経路は
  /// `if (entry.isDrive) return entry.driveFile!.id;` で ID だけを返すので、
  /// ローカルからアップロードした添付（`AttachmentDraft` に載る）と違い
  /// `entry.description` を誰も見ていなかった。編集ダイアログは drive / local を
  /// 区別せず開くため、**ユーザーからは編集できたように見える**。
  ///
  /// ⚠⚠ **ドライブのファイルは実体が 1 つ。**書き換えると、そのファイルを
  /// 使っている**過去の投稿の ALT も変わる**。Misskey の Web UI と同じ挙動で、
  /// 仕様として受け入れている（#1027 の判断）。
  ///
  /// ⚠ **変わっていないものは送らない。**毎回打つと、触っていない添付にまで
  /// 書き込みが走る（＝過去の投稿へ無用な更新が波及する）。
  ///
  /// 失敗しても投稿は止めない。ALT が更新できないことより、投稿できないことの
  /// ほうが重い。観測だけ残す。
  ///
  /// ## ⚠⚠ 呼ぶのは「投稿 / 保存が通ったあと」(#1035-A2)
  ///
  /// 以前は `postStatus` / `saveDraft` の**前**にあった。ドライブファイルは
  /// 実体が 1 つなので、**投稿が失敗しても、そのファイルを使っている過去の
  /// 投稿の ALT は新しい文字列のまま残る**。ユーザーには「投稿に失敗しました」
  /// しか出ず、諦めて画面を閉じても戻らない。
  ///
  /// ⚠ **後ろへ回せるのは Misskey の仕様による。**ノートの ALT はドライブ
  /// ファイルの `comment` を**参照**するので、投稿後に書いても反映される
  /// （送っているのは `mediaIds` ＝ ID だけ）。
  ///
  /// ⚠ **前に戻さないこと。**「ID しか返さないので通さないと編集が黙って
  /// 捨てられる」(#1027-F1) は**どこかで通す必要がある**という意味であって、
  /// 前に置く理由ではない。
  ///
  /// ## ⚠⚠ adapter / account は呼び出し側が await の前に取って渡す
  ///
  /// 投稿 / 保存の**後ろ**へ回した (#1035-A2) ことで、ここは必ず await の後に
  /// 走る。中で `ref.read` すると、送信中に画面を離れたとき dispose 済みで
  /// StateError になり、外側の catch が `if (!mounted) return;` に吸う ——
  /// **投稿は成功しているのに `_clearDraft()` が飛び、下書きが残って次に開いた
  /// ときに復元される**（二重投稿を誘う・v1.64 のリリース前レビュー）。
  Future<void> _syncDriveDescriptions(
    DecentralizedBackendAdapter adapter,
    Account? account,
  ) async {
    if (adapter is! DriveSupport) return;
    // 判断は [pendingDriveDescriptionUpdates] が持つ（検査できるように分けて
    // ある）。ここは残った I/O だけ。
    final pending = pendingDriveDescriptionUpdates([
      for (final entry in _attachments)
        if (entry.isDrive)
          (
            fileId: entry.driveFile!.id,
            original: entry.driveFile!.description,
            current: entry.description,
          ),
    ]);
    for (final update in pending) {
      try {
        await (adapter as DriveSupport).updateDriveFileDescription(
          update.fileId,
          update.description,
        );
      } catch (e, st) {
        reportOpFailure(
          tagKey: 'drive.op',
          operation: 'update_description_on_compose',
          error: e,
          stackTrace: st,
          account: account,
        );
      }
    }
  }

  /// 現在の内容をサーバー下書き（Misskey `notes/drafts`）として保存する (#174)。
  /// DraftSupport のあるアダプタでのみ AppBar に導線が出る。復元元の下書きが
  /// あれば新規保存に一本化するため削除する。
  ///
  /// ローカル自動保存の下書き（[_restoreDraft] / SharedPreferences）とは別物。
  Future<void> _saveServerDraft() async {
    final text = _controller.text.trim();
    if (text.isEmpty && _attachments.isEmpty) return;

    final adapter = ref.read(currentAdapterProvider);
    // DraftSupport は mixin で DecentralizedBackendAdapter の subtype ではない
    // ため is! では promote されない。ScheduleSupport と同様に明示 cast で使う。
    if (adapter == null || adapter is! DraftSupport) return;
    // ⚠ await の前に確定させる（[_syncDriveDescriptions] の doc）。
    final account = ref.read(currentAccountProvider);
    // ⚠ 宛先も await の前に確定させる（[_submitInternal] の同じ位置のコメント）。
    final visibleUserIds = _visibleUserIds;

    // ⚠ **アダプタ不在で引き返す経路より後で取り消す (Codex P2 / PR #1017)。**
    // 理由は [_submitInternal] の同じ位置のコメント。
    _cancelPendingDraftSave();
    setState(() => _sending = true);
    try {
      final mediaIds = await Future.wait(
        _attachments.map((entry) async {
          if (entry.isDrive) return entry.driveFile!.id;
          final d = AttachmentDraft(
            filePath: entry.file!.path,
            description: entry.description.isNotEmpty
                ? entry.description
                : null,
            mimeType: entry.file!.mimeType,
            sensitive: _effectiveSensitive || entry.sensitive,
          );
          final attachment = await adapter.uploadAttachment(d);
          return attachment.id;
        }),
      );

      final spoilerText = _cwEnabled ? _cwController.text.trim() : null;
      await (adapter as DraftSupport).saveDraft(
        PostDraft(
          content: text.isNotEmpty ? text : null,
          scope: _scope,
          // ⚠ redraft でも返信先を引き継ぐ (#1113)。落とすとツリーから外れて
          // 単独投稿になり、連合先では文脈の無い投稿として流れる。
          inReplyToId: _inReplyToId,
          quoteId: _quotedPost?.id,
          mediaIds: mediaIds,
          spoilerText: spoilerText?.isNotEmpty == true ? spoilerText : null,
          sensitive: _effectiveSensitive,
          // ⚠ **`false` を送ってよいか (#1194)。**既定を読めたか、自分で切り替えた
          // ときだけ明示する。常に送ると、`source` を返さないサーバーで
          // 「サーバー既定に任せる」が壊れる。
          sensitiveExplicit: _sensitiveExplicit,
          localOnly: _localOnly,
          channelId: _effectiveChannelId,
          visibleUserIds: visibleUserIds,
        ),
      );

      // ⚠ **保存が通ってから ALT を書き戻す (#1035-A2)。**理由は
      // [_submitInternal] の同じ位置のコメント（失敗したのに過去の投稿の ALT
      // だけ書き換わるのを防ぐ）。
      await _syncDriveDescriptions(adapter, account);

      // サーバーへ保存できたので、ローカルに自動保存された下書きは破棄する。
      // これをしないと、投稿成功経路（_clearDraft を呼ぶ）と非対称になり、
      // 次に素のコンポーズを開いたとき保存済みのはずの本文が再出現する。
      if (_draftAutoSave) {
        await _clearDraft();
      }

      // 復元元の下書きは新規保存に置き換えるため削除する（best-effort）。
      final restoredId = _restoredDraftId;
      if (restoredId != null) {
        try {
          await (adapter as DraftSupport).deleteDraft(restoredId);
        } catch (_) {
          // 削除失敗は保存の成否に影響しない。
        }
      }

      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('下書きを保存しました')));
        popOrGo(context, '/home', result: true);
      }
    } catch (e, st) {
      // 失敗したら自動保存を張り直す (Codex P2 / PR #1017)。理由は
      // [_submitInternal] の同じ位置のコメント。
      _scheduleDraftSave();
      if (mounted) {
        setState(() => _sending = false);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            // サーバーが返した理由を添える (#886)。下書き上限 (TOO_MANY_DRAFTS)
            // が「保存に失敗しました」としか出ず原因が分からなかった #879 の
            // 受け皿。理由が読めなければ従来どおり汎用文言のまま。
            content: Text(
              upstreamFailureText(
                '下書きの保存に失敗しました',
                e,
                reblogLabel: ref.read(reblogLabelProvider),
              ),
            ),
          ),
        );
      }
      // 失敗率を host/backend で相関できるよう低頻度計装（#837）。ユーザーには
      // 上で SnackBar 通知済みなので赤ではない。
      reportOpFailure(
        tagKey: 'draft.op',
        operation: 'save_server_draft',
        error: e,
        stackTrace: st,
        account: ref.accountForReport,
        // scrubException が DioException を `status=400 path=...` に丸めるため、
        // Sentry 上では上限超過も他の 400 も同じ 1 件に見えていた（CAPSICUM-3X）。
        // 透過されるようになった code をタグに載せて内訳を分けられるようにする
        // (#886)。値は Misskey の定数で、本文・アカウントは含まない。
        tags: _upstreamErrorTags(e),
      );
    }
  }

  /// 上流の `error.code` が読めたときだけ Sentry のタグに載せる (#886)。
  static Map<String, String>? _upstreamErrorTags(Object error) {
    final code = misskeyApiErrorCode(error);
    return code == null ? null : {'upstream.error_code': code};
  }

  /// 送信の再入ガード (#908)。UI 無効化に使う `_sending` は確認設定の読み出しを
  /// await した後にしか立たないため、その窓で二連打が二重投稿になりえた。
  final _submitGuard = ReentrancyGuard();

  Future<void> _submit() => _submitGuard.run(_submitInternal);

  Future<void> _submitInternal() async {
    final text = _controller.text.trim();
    if (text.isEmpty && _attachments.isEmpty && !_pollEnabled) return;

    // 宛先を作れない「指名」は送らせない (#1043)。
    //
    // ⚠⚠ **勝手に広い範囲へ倒さない。**以前ここを `followersOnly` へ丸めて
    // いたが、自分の指名ノートを redraft すると**サーバーが弾かないまま DM が
    // フォロワー全員へ出る**（リリース前レビューで検出）。「誰にも届かない」
    // より「意図せず広がる」ほうが実害が大きい。ユーザーに選び直してもらう。
    //
    // ⚠ **返信はここに来ない。**返信先が指名なら宛先はサーバーが補完するので
    // そのまま送れる（[_unsendableScopeReason] が null を返す）。
    final unsendable = _unsendableScopeReason;
    if (unsendable != null) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(unsendable)));
      return;
    }

    // 🔴 **下書きを戻している最中は投稿しない**（リリース前レビューの Codex P1・
    // 3 巡目・2026-10-06）。本文は添付より先に戻るので、その間に投稿すると
    // **本文だけが出て、直後の `_clearDraft` が添付の控えを消す**。
    //
    // ⚠⚠ **`_draftAutoSave` を必ず条件に入れる。**サーバーの下書きから開いた
    // 画面では復元が走らず、`_draftRestored` は false のまま。条件から外すと、
    // **その画面で永久に投稿できなくなる**。
    if (_draftAutoSave && !_draftRestored) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('下書きを読み込んでいます。少し待ってから、もう一度お試しください。')),
      );
      return;
    }

    // 🔴 **戻せなかった添付がある回は、確かめてから投稿する**（同上）。
    // 投稿すると下書きごと控えが消えるので、黙って進めない。
    if (_unrestoredDraftAttachments.isNotEmpty) {
      if (!mounted) return;
      final count = _unrestoredDraftAttachments.length;
      final proceed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('添付を復元できていません'),
          content: Text(
            '下書きにあった添付 $count 件を復元できませんでした。\n\n'
            'このまま投稿すると、添付なしで投稿され、下書きに残っていた添付の'
            '控えは破棄されます。\n\n'
            'キャンセルして投稿画面を開き直すと、復元をもう一度試します。',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('キャンセル'),
            ),
            TextButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text('添付なしで投稿'),
            ),
          ],
        ),
      );
      if (proceed != true) return;
    }

    if (!mounted) return;
    final accountCheck = await confirmPostAccountIfNeeded(context, ref);
    if (accountCheck == PostAccountConfirmResult.cancelled || !mounted) return;

    // ⚠ 投稿先を尋ねたばかりなら重ねない (#1306)。
    if (accountCheck == PostAccountConfirmResult.notAsked &&
        await ref.read(confirmBeforePostProvider.notifier).readPersisted()) {
      if (!mounted) return;
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('確認'),
          content: const Text('投稿しますか？'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('キャンセル'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('投稿'),
            ),
          ],
        ),
      );
      if (confirmed != true || !mounted) return;
    }

    if (_pollEnabled) {
      final filledOptions = _pollControllers
          .map((c) => c.text.trim())
          .where((t) => t.isNotEmpty)
          .toList();
      if (filledOptions.length < 2) {
        if (!mounted) return;
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('選択肢を2つ以上入力してください')));
        return;
      }
    }

    final adapter = ref.read(currentAdapterProvider);
    if (adapter == null) return;
    // ⚠ await の前に確定させる（[_syncDriveDescriptions] の doc）。
    final account = ref.read(currentAccountProvider);
    // ⚠ 宛先も await の前に確定させる（v1.66 リリース前レビュー）。getter は
    // `ref.read` するので、アップロード中に画面を離れると例外で投稿が送られない。
    final visibleUserIds = _visibleUserIds;

    // ⚠ **ここまで来て初めて取り消す (Codex P2 / PR #1017)。**入口で取り消すと、
    // 確認ダイアログのキャンセル・アンケートの選択肢不足・アダプタ不在で
    // 引き返したときに**予約済みの保存が消えたまま戻らない**。次の打鍵まで
    // タイマーが張り直されないので、その間にアプリが落ちると前回保存以降の
    // 入力を失う。取り消すのは「通信を始める＝最後に _clearDraft へ向かう」
    // と決まった時点だけにし、失敗して戻る経路では張り直す。
    _cancelPendingDraftSave();
    setState(() => _sending = true);
    try {
      // Upload local attachments / reuse drive file IDs.
      final mediaIds = await Future.wait(
        _attachments.map((entry) async {
          if (entry.isDrive) {
            return entry.driveFile!.id;
          }
          final draft = AttachmentDraft(
            filePath: entry.file!.path,
            description: entry.description.isNotEmpty
                ? entry.description
                : null,
            mimeType: entry.file!.mimeType,
            sensitive: _effectiveSensitive || entry.sensitive,
          );
          final attachment = await adapter.uploadAttachment(draft);
          return attachment.id;
        }),
      );

      final spoilerText = _cwEnabled ? _cwController.text.trim() : null;
      final posted = await adapter.postStatus(
        PostDraft(
          content: text.isNotEmpty ? text : null,
          scope: _scope,
          // ⚠ redraft でも返信先を引き継ぐ (#1113)。落とすとツリーから外れて
          // 単独投稿になり、連合先では文脈の無い投稿として流れる。
          inReplyToId: _inReplyToId,
          quoteId: _quotedPost?.id,
          mediaIds: mediaIds,
          spoilerText: spoilerText?.isNotEmpty == true ? spoilerText : null,
          sensitive: _effectiveSensitive,
          // ⚠ **`false` を送ってよいか (#1194)。**既定を読めたか、自分で切り替えた
          // ときだけ明示する。常に送ると、`source` を返さないサーバーで
          // 「サーバー既定に任せる」が壊れる。
          sensitiveExplicit: _sensitiveExplicit,
          localOnly: _localOnly,
          channelId: _effectiveChannelId,
          visibleUserIds: visibleUserIds,
          scheduledAt: _scheduledAt,
          language: _language,
          pollOptions: _pollEnabled
              ? _pollControllers
                    .map((c) => c.text.trim())
                    .where((t) => t.isNotEmpty)
                    .toList()
              : null,
          pollExpiresIn: _pollEnabled ? _pollExpiresIn : null,
          pollMultiple: _pollEnabled && _pollMultiple,
          quoteApprovalPolicy: _quoteApprovalPolicy,
        ),
      );
      // ⚠ 送れたなら投稿先は分かって書いている。尋ねる印を下ろす (#1306)。
      postAccountIdleTracker.clear();
      // ⚠⚠ **ドライブ添付の ALT は投稿が通ってから書き戻す (#1035-A2)。**
      // 以前は `postStatus` の**前**にあった。ドライブファイルは実体が 1 つ
      // なので、投稿が失敗しても**そのファイルを使っている過去の投稿の ALT は
      // 新しい文字列のまま残る**。ユーザーには「投稿に失敗しました」しか出ず、
      // 諦めて画面を閉じても戻らない。
      //
      // ⚠ **後ろへ回せるのは Misskey の仕様による。**ノートの ALT はドライブ
      // ファイルの `comment` を**参照**するので、投稿後に書いても反映される
      // （下の `mediaIds` は ID しか渡していない）。#1027-F1 が「通さないと
      // 編集が黙って捨てられる」と書いたのは前に置いた理由ではなく、
      // **どこかで通す必要がある**という意味。
      //
      // ⚠ **「過去の投稿も変わる」こと自体は仕様として受け入れ済み**
      // （`drive_support.dart` の doc）。直したのは**失敗したのに残る**ほう。
      await _syncDriveDescriptions(adapter, account);
      // 投稿できたので、この画面が保存した書きかけを消す。⚠ まだ保存していない
      // 画面では、置き場にある別の書きかけには触らない (#1480・
      // [ComposeDraftStore.clear])。
      if (_draftAutoSave) {
        await _clearDraft();
      }
      // サーバー下書きから復元して投稿した場合、その下書きを消費済みとして
      // 削除する (#174・best-effort)。予約投稿設定時も下書きは残さない。
      final restoredId = _restoredDraftId;
      if (restoredId != null && adapter is DraftSupport) {
        try {
          await (adapter as DraftSupport).deleteDraft(restoredId);
        } catch (_) {
          // 削除失敗は投稿の成否に影響しない。
        }
      }
      if (mounted) {
        if (_scheduledAt != null) {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(const SnackBar(content: Text('予約投稿を設定しました')));
        } else {
          final channelId = _effectiveChannelId;
          if (channelId != null) {
            // チャンネル投稿は両 TL を再取得（home への楽観挿入はしない）。
            ref.invalidate(timelineProvider);
            ref.invalidate(
              channelTimelineProvider((
                account: ref.read(currentAccountKeyProvider),
                id: channelId,
              )),
            );
          } else if (posted != null) {
            // #717: 自分の投稿を TL 先頭へ楽観的に挿入する。invalidate の
            // REST 全再取得に依存しないため、サーバー伝播レースやストリーミング
            // 状態に関係なく自分の投稿が必ず即座に出る。ハッシュタグタブを見て
            // いるときは、そのタグを持つ投稿ならそちらにも入れる (#887)。
            readVisibleTimelines(ref).insertOwnPost(posted);
          } else {
            // 戻り値が無い稀ケースは従来どおり再取得に倒す。
            ref.invalidate(timelineProvider);
          }
          // #433: hideLivecure ON 中に #実況 を含む投稿をすると TL から
          // 除外されるため SnackBar で告知。検出はモロヘイヤ handler が
          // タグを追記した後の rendered content (= postStatus 戻り値) で
          // 行うため、ユーザー入力に #実況 がない自動付与経路もカバーする。
          maybeShowHideLivecureSnackBar(context, ref, posted);
        }
        popOrGo(context, '/home', result: true);
      }
    } catch (e, st) {
      // ⚠ **失敗したら自動保存を張り直す (Codex P2 / PR #1017)。**投稿に失敗
      // した画面はそのまま残り、ユーザーは書き足して投稿し直せる。取り消した
      // ままだと次の打鍵までタイマーが戻らず、その間にアプリが落ちると入力を
      // 失う。⚠ **`mounted` の判定より前に置く** — 下の分岐は早期 return する
      // ので、後ろに置くと一部の経路で張り直されない。
      _scheduleDraftSave();
      if (!mounted) return;
      if (widget.redraft != null &&
          isReplyTargetGoneError(
            e,
            sentAsReply: _isReply,
            sentWithQuote: _quotedPost != null,
          )) {
        // ⚠⚠ **返信先が消えている (#1113)。**汎用の文面（下）は「元の投稿は
        // 既に削除されています」としか言わず、消えたのが再編集元なのか返信先
        // なのか分からなかった。画面は残っているので、返信をやめれば送れる。
        //
        // ⚠ 取得できていたプレビューも外し、✕ の付いた注記へ切り替える
        // （開いた後に消された場合）。Sentry へは送らない —— 不具合ではなく、
        // サーバーの状態をそのまま伝えているだけ。
        await Clipboard.setData(ClipboardData(text: _controller.text));
        if (!mounted) return;
        setState(() {
          _redraftReplyTo = null;
          _redraftReplyToUnavailable = true;
        });
        await showDialog<void>(
          context: context,
          builder: (dialogContext) => AlertDialog(
            title: const Text('投稿に失敗しました'),
            content: const Text(
              '返信先の投稿が削除されたか、見られなくなっています。'
              '「返信として投稿します」の ✕ で'
              '返信をやめると、単独の投稿として送れます。'
              '本文はクリップボードにもコピーしました。',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogContext),
                child: const Text('OK'),
              ),
            ],
          ),
        );
        if (mounted) setState(() => _sending = false);
      } else if (widget.redraft != null) {
        // 元投稿は既に削除されている。本文をクリップボードに保全し、
        // 再投稿手段をユーザーに提示する (#393)。
        await Clipboard.setData(ClipboardData(text: _controller.text));
        await Sentry.captureException(
          scrubException(e),
          stackTrace: st,
          withScope: (scope) => scope.setTag('phase', 'redraft_resend_failed'),
        );
        if (!mounted) return;
        await showDialog<void>(
          context: context,
          builder: (dialogContext) => AlertDialog(
            title: const Text('投稿に失敗しました'),
            content: const Text(
              '元の投稿は既に削除されています。本文はクリップボードに'
              'コピーしました。新規作成画面に貼り付けて再投稿してください。',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogContext),
                child: const Text('OK'),
              ),
            ],
          ),
        );
        if (mounted) setState(() => _sending = false);
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            // 投稿できない理由（禁止語・メンション過多・ブースト不可等）は
            // サーバーしか知らないので、透過されてきたものを添える (#886)。
            content: Text(
              upstreamFailureText(
                '${ref.read(postLabelProvider)}に失敗しました',
                e,
                reblogLabel: ref.read(reblogLabelProvider),
              ),
            ),
          ),
        );
        setState(() => _sending = false);
      }
    }
  }

  /// 投稿画面がデスクトップメニューバーに出す項目 (#835)。
  ///
  /// ツールバーのアイコン列は幅が足りないと横スクロールに逃げる。pooza の常用は
  /// 動画と横並びの狭幅（900px 未満）なので、この画面では操作がスクロールの奥に
  /// 隠れるのが常態。メニューバーに同じ操作を並べれば、狭幅でも全操作へ一覧で
  /// 到達できる。**出し分けの条件はツールバー側と同一**にし、使えない操作を
  /// メニューにだけ見せることはしない。
  ///
  /// 送信にショートカット表示を付けていない。macOS の native メニューは key
  /// equivalent を自前で発火するため、compose 内の `CallbackShortcuts`（#708 の
  /// Cmd/Ctrl+Enter）と二重に走る余地があり、当初はそれが二重投稿になりえた。
  /// #908 の再入ガードで二重投稿そのものは塞がったので**表示を足すことは可能**だが、
  /// 実機で二重発火の有無を確かめてからにしたい。項目の調整は #912 で拾う。
  ///
  /// 画面の可変状態と `ref.watch` に広く依存するので private のまま置く
  /// （`desktop_menu_model.dart` の「画面メニュー貢献のテストの流儀」#960）。
  List<MenuEntry> _buildComposeMenuEntries() {
    final adapter = ref.watch(currentAdapterProvider);
    final mulukhiya = ref.watch(currentMulukhiyaProvider);
    final busy = _sending;
    return [
      MenuActionEntry(
        label: ref.watch(postLabelProvider),
        icon: Icons.send,
        onSelected: busy ? null : _submitFromKeyboard,
      ),
      const MenuGroupSeparator(),
      if (adapter is DraftSupport && _scheduledAt == null)
        MenuActionEntry(
          label: '下書き保存',
          icon: Icons.save_outlined,
          onSelected: busy ? null : _saveServerDraft,
        ),
      if (mulukhiya?.composeTemplatesEnabled == true)
        MenuActionEntry(
          label: 'テンプレートとして保存',
          icon: Icons.bookmark_add_outlined,
          onSelected: busy ? null : _saveCurrentAsTemplate,
        ),
      MenuActionEntry(
        label: 'プレビュー',
        icon: Icons.preview_outlined,
        onSelected: busy ? null : _showPreview,
      ),
      MenuActionEntry(
        label: '入力を空にする…',
        icon: Icons.clear_all,
        // ⇧⌘K / Ctrl+Shift+K (#1368)。⚠ ⇧⌘⌫ は使えない —— Flutter のテキスト
        // 入力が ⌘⌫（行頭まで削除）を Shift 付きでも受けるので本文の編集と
        // ぶつかる。押し間違えても確認のダイアログで止まる。
        shortcut: const MenuShortcut(LogicalKeyboardKey.keyK, shift: true),
        globalShortcut: true,
        onSelected: busy ? null : _confirmAndResetCompose,
      ),
      const MenuGroupSeparator(),
      MenuActionEntry(
        label: 'メディアを添付…',
        icon: Icons.photo,
        onSelected: busy ? null : _pickMedia,
      ),
      if (adapter is DriveSupport)
        MenuActionEntry(
          label: 'ドライブ…',
          icon: Icons.cloud_outlined,
          onSelected: busy ? null : _pickDriveFiles,
        ),
      // 絵文字ピッカーはタブごとに項目を分ける (#971)。1 項目にまとめると、
      // 開いてからタブを選び直す 2 手が常に要る。**出す条件はピッカー側のタブ
      // 生成条件と同じ**にし、開いても存在しないタブへは案内しない。
      //
      // ⚠ **簡易投稿バーは分けず「絵文字・劇中ワード…」1 項目のまま**で、粒度が
      // 画面で割れている。これは意図的 (#982 で確認)。`showInsertPickerSheet` は
      // `initialTab` を取るので分けること自体は可能だが、簡易投稿バーは 1 行投稿の
      // ためのコンパクトな面で、メニューも 5 項目しかない。そこへ 2 項目足すより、
      // 込み入った編集は「詳細な投稿画面…」へ抜ける導線に寄せる方が筋が通る。
      if (adapter is CustomEmojiSupport)
        MenuActionEntry(
          label: 'カスタム絵文字…',
          icon: Icons.emoji_emotions_outlined,
          onSelected: busy ? null : _showCustomEmojiPicker,
        ),
      MenuActionEntry(
        label: 'Unicode 絵文字…',
        icon: Icons.sentiment_satisfied_alt_outlined,
        onSelected: busy ? null : _showUnicodeEmojiPicker,
      ),
      if (mulukhiya?.wordSuggestEnabled == true)
        MenuActionEntry(
          label: '劇中ワード…',
          icon: Icons.menu_book_outlined,
          onSelected: busy ? null : _showWordPicker,
        ),
      if (adapter is MisskeyFamily)
        MenuActionEntry(
          label: 'MFM 装飾…',
          icon: Icons.palette_outlined,
          onSelected: busy ? null : _showMfmPicker,
        ),
      if (ref.watch(nowPlayingResolverProvider).hasAvailableSource)
        MenuActionEntry(
          label: 'ナウプレを挿入',
          icon: Icons.music_note,
          // 投稿フォームの中のショートカット (#1300)。⚠ アプリのメニューの
          // 「ナウプレで新規投稿」（⇧⌘N / Ctrl+Shift+N）とは別のキーにする —— 投稿フォームを
          // 開いている間もアプリのメニューは残っている。
          shortcut: const MenuShortcut(LogicalKeyboardKey.keyP, shift: true),
          globalShortcut: true,
          onSelected: (busy || _insertingNowPlaying) ? null : _insertNowPlaying,
        ),
      // 添付ごとのサブメニュー (#941)。`_showAttachmentMenu` はタップしたサムネの
      // index で開くので、「いま操作対象になっている添付」という状態は画面に無く、
      // メニューからは対象を指せない。**添付を列挙して指す**ことで画面に状態を
      // 増やさずに済ませる（#941 の案 1）。
      //
      // 削除は入れない。サムネ右上の × に置いてあり、そちらは確認なしで即消える。
      // 幅が足りなくても × は隠れない（メニューバーの動機は横スクロールに逃げる
      // ツールバーの救済）ので、取り返しのつかない操作を増やす理由が無い。
      if (_attachments.isNotEmpty)
        MenuSubmenuEntry(
          label: '添付メディア',
          children: [
            for (var i = 0; i < _attachments.length; i++)
              MenuSubmenuEntry(
                label: '${i + 1} 枚目',
                children: buildAttachmentMenuEntries(
                  previewable:
                      _attachmentImageProvider(_attachments[i]) != null,
                  croppable: _isCroppableImage(_attachments[i]),
                  busy: busy,
                  callbacks: _callbacksForAttachment(i),
                ),
              ),
          ],
        ),
      const MenuGroupSeparator(),
      MenuActionEntry(
        label: '閲覧注意',
        checked: _cwEnabled,
        onSelected: busy ? null : _toggleCw,
      ),
      if (_attachments.isNotEmpty)
        MenuActionEntry(
          label: '閲覧注意メディア',
          checked: _effectiveSensitive,
          onSelected: busy ? null : _toggleSensitive,
        ),
      if (adapter is PollSupport)
        MenuActionEntry(
          label: 'アンケート',
          checked: _pollEnabled,
          onSelected: busy ? null : _togglePoll,
        ),
      // ⚠ Akkoma は公開範囲の「ローカル限定」で選ぶので、スイッチは出さない (#1458)。
      if (canPostLocalOnly(adapter) && !localOnlyShownAsScope(adapter))
        MenuActionEntry(
          label: 'ローカルのみ',
          checked: _localOnly,
          onSelected: busy ? null : _toggleLocalOnly,
        ),
      const MenuGroupSeparator(),
      MenuSubmenuEntry(
        label: '公開範囲',
        children: [
          // ツールバーの Dropdown と同じ母数にする (#1043)。⚠ **現在値を
          // 含めるのも同じ**（返信で「指名」が入っていると選択中の項目が
          // メニューから消え、何が選ばれているか分からなくなる）。
          // ⚠ Akkoma は末尾に「ローカル限定」(#1458)。
          for (final choice in _scopeValues(ref))
            MenuActionEntry(
              label: scopeChoiceLabel(choice, adapter),
              checked: _currentScopeChoice(adapter) == choice,
              onSelected: busy ? null : _scopeChoiceSetters[choice],
            ),
        ],
      ),
      // 投稿言語 (#971)。ツールバーの Dropdown と同条件で、`_language` が
      // 決まっている＝ Mastodon 系のときだけ出す（Misskey は言語を持たない）。
      if (_language != null)
        MenuSubmenuEntry(
          label: '言語',
          children: [
            for (final entry in _languageEntries.entries)
              MenuActionEntry(
                label: entry.value,
                checked: _language == entry.key,
                // 選択肢の外の現在値は選び直す対象ではない（既に選ばれている）。
                onSelected: busy ? null : _languageSetters[entry.key],
              ),
          ],
        ),
      // 引用許可 (#971)。ツールバーと同じ Mastodon 限定。⚠ ツールバーの
      // Dropdown は未指定（null）を **hint でしか表せず選び直せない**ので、
      // メニュー側も 3 択のみ・未指定はどれにもチェックが付かない状態で表す。
      if (adapter is MastodonAdapter)
        MenuSubmenuEntry(
          // ⚠ 表記は「引用の許可」（投稿の既定・投稿後の変更と揃える・
          // 2026-10-20 pooza・#1304）。
          label: '引用の許可',
          children: [
            for (final entry in quoteApprovalLabels.entries)
              MenuActionEntry(
                label: entry.value,
                icon: _quoteApprovalIcons[entry.key],
                checked: _quoteApprovalPolicy == entry.key,
                onSelected: busy ? null : _quoteApprovalSetters[entry.key],
              ),
          ],
        ),
      const MenuGroupSeparator(),
      if (mulukhiya != null)
        MenuActionEntry(
          label: '実況…',
          icon: Icons.live_tv,
          onSelected: busy ? null : _showTagsetSheet,
        ),
      if (mulukhiya?.composeTemplatesEnabled == true)
        MenuActionEntry(
          label: '投稿テンプレート…',
          icon: Icons.description_outlined,
          onSelected: busy ? null : _showTemplateSheet,
        ),
      // 呼び戻し側 (#963)。保存側の「下書き保存」は上のグループにある。
      if (adapter is DraftSupport)
        MenuActionEntry(
          label: '下書き…',
          icon: Icons.edit_note,
          onSelected: busy ? null : _showDraftSheet,
        ),
      if (adapter is ScheduleSupport)
        MenuActionEntry(
          label: '予約投稿…',
          checked: _scheduledAt != null,
          onSelected: busy ? null : _pickScheduleDate,
        ),
    ];
  }

  /// 本文カウンタに出す数 (#1034)。
  ///
  /// ⚠⚠ **CW も渡す。**Mastodon の `StatusLengthValidator` は
  /// `spoiler_text + countable_text(text)` を**ひとつの枠**で数えるので、
  /// 渡さないと CW 付きの長文が**カウンタが緑のままサーバーに弾かれる**。
  /// Misskey は CW が別枠なので [postTextLength] 側が捨てる。
  ///
  /// ⚠ 渡す CW は [_submit] が送るのと同じ形（`_cwEnabled` のときだけ・trim 済み）
  /// に揃える。表示だけ増えて実際には送らない、の逆を作らない。判定は
  /// [composePostLength]（この画面は widget test を持てないので、数える側を
  /// 純関数へ出して単体で押さえる）。
  int _countedLength(PostLengthRule rule) => composePostLength(
    rule,
    text: _controller.text,
    cwEnabled: _cwEnabled,
    cw: _cwController.text,
  );

  /// ツールバーに並べるアイコンの操作 (#1167)。
  ///
  /// ⚠⚠ **並び順が「幅が狭いときに何が残るか」を決める。**[OverflowIconRow] は
  /// 先頭から順に見せてあふれたぶんを畳むので、**よく使うものを前に置く**。
  /// 添付 → 絵文字 → 閲覧注意 のように、投稿の形そのものを変えるものが前。
  ///
  /// ⚠ **出る顔ぶれはサーバーで変わる**（Mastodon / Misskey、モロヘイヤの有無、
  /// ドライブ・アンケート・下書き・予約の対応）。何個入るかを決め打ちできないので、
  /// 畳むのは [OverflowIconRow] に任せて、ここは「出す / 出さない」だけを決める。
  ///
  /// ⚠ `active` を渡したものは、畳まれても「…」に印が出る。**効いているのに
  /// 画面のどこにも出ていない**状態を作らないため。
  List<OverflowIconAction> _toolbarActions(BuildContext context) {
    final adapter = ref.watch(currentAdapterProvider);
    final mulukhiya = ref.watch(currentMulukhiyaProvider);
    final accent = Theme.of(context).colorScheme.primary;
    return [
      // ソフトキーボードが出ている時だけ「しまう」ボタンを出す (#594)。
      // Android ATOK のように IME 側に dismiss ボタンが無い環境向け。
      // 画面幅でなくソフトキーボード有無で出し分けるため Platform 分岐不要
      // (desktop では viewInsets.bottom が 0 で常に非表示)。
      //
      // Scaffold(resizeToAvoidBottomInset:true) は body を
      // MediaQuery.removeViewInsets でラップするため、body 配下のここでは
      // MediaQuery.viewInsets.bottom が 0 に剥がれて常に非表示になっていた。
      // simple_post_bar と判定軸を揃え、View.of(context) で root view から
      // 直接拾う (#635 / #630)。
      //
      // ⚠ **先頭に置く。**出ている間はいちばん押したいもので、畳まれると
      // 「しまえない」になる。
      if (View.of(context).viewInsets.bottom > 0)
        OverflowIconAction(
          key: 'keyboard-hide',
          onPressed: () => FocusScope.of(context).unfocus(),
          icon: const Icon(Icons.keyboard_hide),
          tooltip: 'キーボードをしまう',
        ),
      OverflowIconAction(
        key: 'media',
        onPressed: _sending ? null : _pickMedia,
        icon: const Icon(Icons.photo),
        tooltip: 'メディアを添付',
      ),
      if (adapter is DriveSupport)
        OverflowIconAction(
          key: 'drive',
          onPressed: _sending ? null : _pickDriveFiles,
          icon: const Icon(Icons.cloud_outlined),
          tooltip: 'ドライブ',
        ),
      OverflowIconAction(
        key: 'emoji',
        onPressed: _sending ? null : _showEmojiPicker,
        icon: const Icon(Icons.emoji_emotions_outlined),
        tooltip: '絵文字',
      ),
      OverflowIconAction(
        key: 'cw',
        onPressed: _sending ? null : _toggleCw,
        icon: Icon(Icons.warning_amber, color: _cwEnabled ? accent : null),
        tooltip: '閲覧注意',
        active: _cwEnabled,
      ),
      if (_attachments.isNotEmpty)
        OverflowIconAction(
          key: 'sensitive',
          onPressed: _sending ? null : _toggleSensitive,
          icon: Icon(
            _effectiveSensitive ? Icons.visibility_off : Icons.visibility,
            color: _effectiveSensitive ? accent : null,
          ),
          tooltip: '閲覧注意メディア',
          active: _effectiveSensitive,
        ),
      if (adapter is PollSupport)
        OverflowIconAction(
          key: 'poll',
          onPressed: _sending ? null : _togglePoll,
          icon: Icon(Icons.poll_outlined, color: _pollEnabled ? accent : null),
          tooltip: 'アンケート',
          active: _pollEnabled,
        ),
      // MFM 装飾の挿入メニュー (#688)。MFM 対応の Misskey でのみ出す
      // （判定は MisskeyFamily の有無・#1449）。
      if (adapter is MisskeyFamily)
        OverflowIconAction(
          key: 'mfm',
          onPressed: _sending ? null : _showMfmPicker,
          icon: const Icon(Icons.palette_outlined),
          tooltip: 'MFM 装飾',
        ),
      if (mulukhiya != null)
        OverflowIconAction(
          key: 'livecure',
          onPressed: _sending ? null : _showTagsetSheet,
          icon: const Icon(Icons.live_tv),
          tooltip: '実況',
        ),
      // ナウプレ挿入 (#466)。取得源（Linux MPRIS / Windows SMTC / Spotify 連携）が
      // この端末で使えるときだけ出す。
      if (ref.watch(nowPlayingResolverProvider).hasAvailableSource)
        OverflowIconAction(
          key: 'nowplaying',
          onPressed: (_sending || _insertingNowPlaying)
              ? null
              : _insertNowPlaying,
          icon: _insertingNowPlaying
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(Icons.music_note),
          tooltip: 'ナウプレを挿入',
        ),
      // 投稿テンプレート選択 (#767)。テンプレ機能提供サーバーのみ。
      if (mulukhiya?.composeTemplatesEnabled == true)
        OverflowIconAction(
          key: 'template',
          onPressed: _sending ? null : _showTemplateSheet,
          icon: const Icon(Icons.description_outlined),
          tooltip: '投稿テンプレート',
        ),
      // サーバー下書きの呼び戻し (#963)。保存側は AppBar のオーバーフローに残る。
      // DraftSupport は現状 Misskey のみ。
      if (adapter is DraftSupport)
        OverflowIconAction(
          key: 'draft',
          onPressed: _sending ? null : _showDraftSheet,
          icon: const Icon(Icons.edit_note),
          tooltip: '下書き',
        ),
      // ⚠ 予約投稿は最後。設定した予約は下の行のチップにも出るので、畳まれても
      // 「予約が効いている」は見える。
      if (adapter is ScheduleSupport)
        OverflowIconAction(
          key: 'schedule',
          onPressed: _sending ? null : _pickScheduleDate,
          icon: Icon(
            Icons.schedule,
            color: _scheduledAt != null ? accent : null,
          ),
          tooltip: '予約投稿',
          active: _scheduledAt != null,
        ),
    ];
  }

  /// 投稿画面の下のツールバー (#1167)。
  ///
  /// ⚠⚠ **横スクロールへ戻さない**（2026-09-26 pooza の案 3+2）。以前は
  /// 「アイコン 11 個 + 公開範囲 + ローカル限定」を 1 行の横スクロールに並べて
  /// いたが、**デスクトップは横スクロールに気付きにくく操作もしにくい**
  /// （ホイールは縦にしか回らず、ドラッグでもスクロールしない）ので、はみ出た分は
  /// 実質的に届かない場所になっていた。⚠ しかも**はみ出すのは公開範囲とローカル
  /// 限定**——送る前に確かめたいものだった。
  ///
  /// ## 幅で 2 つの形を使い分ける（案 B・2026-09-28 pooza 決定）
  ///
  /// | 幅 | 形 |
  /// | --- | --- |
  /// | [kComposeToolbarTwoRowMinWidth] 以上 | **2 段**。アイコン列 + ラベル付きの設定を別行に（従来） |
  /// | 下回る | **1 段**。設定を詰めてアイコン列の右端に固定し、畳むのはアイコンだけ |
  ///
  /// ⚠⚠ **1 段にしたのは高さのため。**案 3+2 のまま iPhone 13 mini（375pt）で
  /// 使うと、**設定の行自体が折り返して 3 段になり**、1.x で節約してきた本文欄の
  /// 高さが失われていた（2026-09-28 実測）。
  ///
  /// ⚠⚠ **どちらの形でも送信時の設定は畳まない。**「見えないまま効いている」は
  /// #1167 の元の不具合そのもの。畳むのは [OverflowIconRow] に渡すアイコンだけで、
  /// 効いているものが畳まれたときは「…」に印が出る。
  Widget _buildToolbar(BuildContext context) {
    final adapter = ref.watch(currentAdapterProvider);
    final onSurface = Theme.of(context).colorScheme.onSurface;
    final accent = Theme.of(context).colorScheme.primary;

    /// 送信時の設定。[compact] なら**現在値ぴったりの幅**に詰める。
    ///
    /// ⚠ **選択肢（開いたときのメニュー）はどちらの形でもフルラベル。**詰めるのは
    /// 閉じている側だけなので、選ぶときは必ず正式な名前が見える (#1167)。
    ///
    /// ⚠⚠ **詰めた側で `DropdownButton` を使わない**（2026-09-30 の実測）。
    /// `DropdownButton` は選択肢を `IndexedStack` に積む（`dropdown.dart` の
    /// `innerItemsWidget`）ので、**いちばん長い選択肢の幅を常に確保する**。
    /// 「公開」を選んでいても「非公開の…」ぶんの幅を取り続け、13 mini では
    /// **設定だけで 375pt 中 300pt** を占めてアイコンが 1 つも出なくなっていた。
    /// ⚠ **表示文字を詰めても幅は詰まらない** —— 検査が文字列だけを見ていたので
    /// ここを捕まえられなかった。
    final current = _currentScopeChoice(adapter);
    List<Widget> settings({required bool compact}) => [
      if (compact)
        _compactMenu<ScopeChoice>(
          tooltip: '公開範囲: ${scopeChoiceLabel(current, adapter)}',
          child: _compactSetting(
            icon: scopeChoiceIcon(current, adapter),
            label: compactSettingLabel(scopeChoiceLabel(current, adapter)),
          ),
          // ⚠ メニューは**フルラベル**。`items` と同じ顔ぶれを [_scopeValues] から
          // 引くので、送れない範囲が混ざることもない (#1043)。
          items: [
            for (final choice in _scopeValues(ref))
              PopupMenuItem(
                value: choice,
                child: _compactSetting(
                  icon: scopeChoiceIcon(choice, adapter),
                  label: scopeChoiceLabel(choice, adapter),
                ),
              ),
          ],
          onSelected: (choice) => _scopeChoiceSetters[choice]!(),
        )
      else
        DropdownButton<ScopeChoice>(
          value: current,
          underline: const SizedBox.shrink(),
          isDense: true,
          style: TextStyle(fontSize: 13, color: onSurface),
          onChanged: _sending
              ? null
              : (value) {
                  if (value != null) _scopeChoiceSetters[value]!();
                },
          items: _scopeItems(ref),
        ),
      // ⚠ 間隔は `Wrap` の `spacing` が持つ (#1167)。以前は項目ごとに
      // `Padding(left: 8)` を足していたが、畳まれない行にしたので二重になる。
      // ⚠ 判定は [canPostLocalOnly]（#1440・Akkoma にも出す・本家 Mastodon には出さない）。
      // ⚠ Akkoma は公開範囲の「ローカル限定」で選ぶので、スイッチは出さない (#1458)。
      if (canPostLocalOnly(adapter) && !localOnlyShownAsScope(adapter))
        if (compact)
          // ⚠ 狭い幅ではアイコンの切り替えにする（2026-09-28 pooza）。⚠⚠ **効いて
          // いるかは色と絵の両方で出す** —— 色だけだとテーマやコントラストの設定で
          // 読めなくなる端末がある。
          IconButton(
            key: const ValueKey('compose-local-only-compact'),
            icon: Icon(
              _localOnly ? Icons.link_off : Icons.link,
              size: 20,
              color: _localOnly ? accent : null,
            ),
            tooltip: 'ローカルのみ',
            visualDensity: VisualDensity.compact,
            onPressed: _sending ? null : _toggleLocalOnly,
          )
        else
          FilterChip(
            label: const Text('ローカルのみ'),
            selected: _localOnly,
            onSelected: _sending ? null : (_) => _toggleLocalOnly(),
            visualDensity: VisualDensity.compact,
          ),
      if (_language != null)
        if (compact)
          // ⚠ 詰めた形は言語コード（`ja`）。⚠ 知らない言語を足す枝（#1113）が
          // あるので、表示もメニューも `_languageEntries` から引く。
          _compactMenu<String>(
            tooltip: '言語: ${_languageEntries[_language] ?? _language!}',
            child: Text(
              _language!,
              style: TextStyle(fontSize: 13, color: onSurface),
            ),
            items: [
              for (final entry in _languageEntries.entries)
                PopupMenuItem(
                  value: entry.key,
                  child: Text(
                    entry.value,
                    style: const TextStyle(fontSize: 13),
                  ),
                ),
            ],
            onSelected: (v) => _selectLanguage(v),
          )
        else
          DropdownButton<String>(
            value: _language,
            underline: const SizedBox.shrink(),
            isDense: true,
            onChanged: _sending
                ? null
                : (v) {
                    if (v != null) _selectLanguage(v);
                  },
            items: _languageEntries.entries
                .map(
                  (e) => DropdownMenuItem(
                    value: e.key,
                    child: Text(e.value, style: const TextStyle(fontSize: 13)),
                  ),
                )
                .toList(),
          ),
      if (adapter is MastodonAdapter)
        if (compact)
          // ⚠⚠ **未設定のときはアイコンだけ。**未設定＝サーバーの既定に任せる＝
          // 何も効いていない状態なので、「引用の許可」の 5 文字ぶん（約 120pt）を
          // 常時確保するのは高すぎる。⚠ 効いているときは値を出す（short label）。
          _compactMenu<String>(
            tooltip: _quoteApprovalPolicy == null
                ? '引用の許可'
                : '引用の許可: ${quoteApprovalLabels[_quoteApprovalPolicy]}',
            child: _quoteApprovalPolicy == null
                ? const Icon(Icons.format_quote, size: 16)
                : _compactSetting(
                    icon: _quoteApprovalIcons[_quoteApprovalPolicy]!,
                    label:
                        composeQuoteApprovalShortLabels[_quoteApprovalPolicy] ??
                        quoteApprovalLabels[_quoteApprovalPolicy]!,
                  ),
            items: [
              for (final entry in quoteApprovalLabels.entries)
                PopupMenuItem(
                  value: entry.key,
                  child: _compactSetting(
                    icon: _quoteApprovalIcons[entry.key]!,
                    label: entry.value,
                  ),
                ),
            ],
            onSelected: (v) => _selectQuotePolicy(v),
          )
        else
          DropdownButton<String?>(
            value: _quoteApprovalPolicy,
            underline: const SizedBox.shrink(),
            isDense: true,
            hint: const Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.format_quote, size: 16),
                SizedBox(width: 4),
                Text('引用の許可', style: TextStyle(fontSize: 13)),
              ],
            ),
            onChanged: _sending
                ? null
                : (v) {
                    if (v != null) _selectQuotePolicy(v);
                  },
            items: quoteApprovalLabels.entries
                .map(
                  (e) => DropdownMenuItem(
                    value: e.key,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(_quoteApprovalIcons[e.key], size: 16),
                        const SizedBox(width: 4),
                        Text(e.value, style: const TextStyle(fontSize: 13)),
                      ],
                    ),
                  ),
                )
                .toList(),
          ),
      // ⚠ 予約が効いていることはこのチップで見える。だから予約のアイコンが
      // 「…」へ畳まれても「見えないまま効いている」にならない (#1167)。
      // ⚠ 日時表記はもともと短いので詰めない。
      if (_scheduledAt != null)
        Chip(
          avatar: const Icon(Icons.schedule, size: 16),
          label: Text(
            '${_scheduledAt!.month}/${_scheduledAt!.day} '
            '${_scheduledAt!.hour.toString().padLeft(2, '0')}:'
            '${_scheduledAt!.minute.toString().padLeft(2, '0')}',
            style: const TextStyle(fontSize: 12),
          ),
          onDeleted: _sending
              ? null
              : () => setState(() => _scheduledAt = null),
          visualDensity: VisualDensity.compact,
        ),
    ];

    return LayoutBuilder(
      builder: (context, constraints) {
        if (constraints.maxWidth >= kComposeToolbarTwoRowMinWidth) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              OverflowIconRow(actions: _toolbarActions(context)),
              const SizedBox(height: 4),
              // ⚠ 送る前に確かめたいものは畳まない。`Wrap` なので行が増えるだけで、
              // 切れて届かなくなることが無い。
              Wrap(
                spacing: 8,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: settings(compact: false),
              ),
            ],
          );
        }
        // ⚠⚠ **設定を先に置き、アイコン列に残りを渡す。**逆（アイコンを固定幅で
        // 先に確保する）にすると、設定が入りきらないときに**設定が切れる**
        // ——この Issue の元の不具合に戻る。
        final settingsMaxWidth =
            constraints.maxWidth - kComposeToolbarMinIconRowWidth;
        return Row(
          children: [
            Expanded(
              // ⚠⚠ **狭い幅では畳まず流す** (#1167・2026-09-30 の A+C)。畳む形
              // ([OverflowIconRow]) は「何個入るか」を残り幅から決めるので、
              // **設定に幅を取られるといちばん狭いところで 0 個になる** ——
              // 13 mini で実際にそうなった（アイコンが 1 つも出ず「…」だけ）。
              // ⚠ 流す形なら**残り幅が 1 つぶんでも全部のアイコンへ届く**。
              // ⚠ 設定はこの中に入らない（引数が [OverflowIconAction] だけなので
              // **型として入らない**）。
              child: ScrollingIconRow(
                actions: _toolbarActions(context),
                controller: _toolbarScroll,
              ),
            ),
            ConstrainedBox(
              // ⚠ アイコン 1 つぶんは必ず残す。0 幅にするとアイコン列が消える。
              constraints: BoxConstraints(
                maxWidth: settingsMaxWidth > 0 ? settingsMaxWidth : 0,
              ),
              // ⚠ ここも `Wrap`。極端な幅（320px × テキストスケール 1.3 等）では
              // **折り返してでも全部見せる**（切って隠すより段が増えるほうがまし）。
              child: Wrap(
                spacing: 4,
                runSpacing: 4,
                alignment: WrapAlignment.end,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: settings(compact: true),
              ),
            ),
          ],
        );
      },
    );
  }

  /// 設定 1 つの見た目（アイコン + 文字）。詰めた側とメニューの両方が使う。
  Widget _compactSetting({required IconData icon, required String label}) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 16),
        const SizedBox(width: 4),
        Text(label, style: const TextStyle(fontSize: 13)),
      ],
    );
  }

  /// 詰めた設定の入口 (#1167・A+C)。
  ///
  /// ⚠⚠ **`DropdownButton` ではなく `PopupMenuButton`。**前者は選択肢を
  /// `IndexedStack` に積むので**いちばん長い選択肢ぶんの幅を常に確保する**が、
  /// こちらは**閉じているときの子の幅しか取らない**。13 mini で設定が 300pt を
  /// 占めていた原因がこれで、ここが本 Issue の効き所。
  ///
  /// ⚠ [tooltip] には**フルラベル**を入れる（詰めた文字から正式な名前へ辿れる）。
  Widget _compactMenu<T>({
    required Widget child,
    required List<PopupMenuEntry<T>> items,
    required ValueChanged<T> onSelected,
    required String tooltip,
  }) {
    return PopupMenuButton<T>(
      tooltip: tooltip,
      // ⚠ 送信中は開けない（畳んだ側も押せないのと揃える）。
      enabled: !_sending,
      padding: EdgeInsets.zero,
      onSelected: onSelected,
      itemBuilder: (_) => items,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          child,
          // ⚠ 開けることが分かる印。`DropdownButton` の矢印より小さくしてある。
          const Icon(Icons.arrow_drop_down, size: 18),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final maxLength = ref.watch(maxPostLengthProvider);
    // 数え方はサーバー（adapter）が持つ (#1034)。上限だけ揃えて数え方を
    // 揃えないのが #1035-A3 の形。
    final lengthRule = ref.watch(postLengthRuleProvider);
    // 本文入力に使うフォント (#892)。空 = 既定。誤入力・未インストールは OS の
    // フォント解決が黙って既定へフォールバックする。⚠ スタイルはここで組まず、
    // 同じ設定を当てるほかの欄と揃える (#1233)。
    final composeStyle = composeTextStyle(ref);

    final scaffold = Scaffold(
      appBar: AppBar(
        // Share intent (URL push from macOS Music.app 等) で起動した場合
        // GoRouter の go() で stack が置換されており automatic back button が
        // 出ないため、明示的に leading に置く。_submit 末尾と同じく canPop
        // が false のときは /home にフォールバック (#422)。
        leading: BackButton(onPressed: () => popOrGo(context, '/home')),
        title: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Flexible(
              child: Text(
                // ⚠ 元投稿の取得を待たずに「返信」と出す (#1113)。取得が返る前でも
                // 返信として送られることは確定している。引用も「引用」と出す
                // （#1336・新規投稿と見分けられなかった）。
                _effectiveChannelName != null
                    ? '${_composeActionLabel()}：$_effectiveChannelName'
                    : _composeActionLabel(),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            // どのサーバーへ投稿するか (#1331)。⚠ 入力欄のヒント (#1328) は
            // 打ち始めると消えるので、書いている間も出たままの手がかりをここに
            // 置く。⚠ デッキでは開いたカラムのアカウント（[postTargetHint] と同じ）。
            if (ref.watch(currentAccountProvider)?.key.host
                case final host?) ...[
              const SizedBox(width: 8),
              Flexible(
                child: ServerBadge.fromHost(
                  host,
                  themeColors: ref.watch(hostThemeColorProvider),
                  showIcon: true,
                ),
              ),
            ],
          ],
        ),
        backgroundColor: Theme.of(context).colorScheme.inversePrimary,
        actions: [
          // 保存系・プレビューは overflow に畳み、AppBar の一等地は主 CTA の送信に
          // 残す (#767)。サーバー下書き保存 (#174) は DraftSupport のあるアダプタ
          // （Misskey）でのみ・予約投稿中でないときのみ出す（予約は送信で成立）。
          Builder(
            builder: (context) {
              final canSaveDraft =
                  ref.watch(currentAdapterProvider) is DraftSupport &&
                  _scheduledAt == null;
              final canSaveTemplate =
                  ref
                      .watch(currentMulukhiyaProvider)
                      ?.composeTemplatesEnabled ==
                  true;
              return PopupMenuButton<_ComposeMenuAction>(
                enabled: !_sending,
                onSelected: (action) {
                  switch (action) {
                    case _ComposeMenuAction.saveDraft:
                      _saveServerDraft();
                    case _ComposeMenuAction.saveTemplate:
                      _saveCurrentAsTemplate();
                    case _ComposeMenuAction.preview:
                      _showPreview();
                    case _ComposeMenuAction.reset:
                      _confirmAndResetCompose();
                  }
                },
                itemBuilder: (context) => [
                  if (canSaveDraft)
                    const PopupMenuItem(
                      value: _ComposeMenuAction.saveDraft,
                      child: ListTile(
                        leading: Icon(Icons.save_outlined),
                        title: Text('下書き保存'),
                        contentPadding: EdgeInsets.zero,
                      ),
                    ),
                  if (canSaveTemplate)
                    const PopupMenuItem(
                      value: _ComposeMenuAction.saveTemplate,
                      child: ListTile(
                        leading: Icon(Icons.bookmark_add_outlined),
                        title: Text('テンプレートとして保存'),
                        contentPadding: EdgeInsets.zero,
                      ),
                    ),
                  const PopupMenuItem(
                    value: _ComposeMenuAction.preview,
                    child: ListTile(
                      leading: Icon(Icons.preview_outlined),
                      title: Text('プレビュー'),
                      contentPadding: EdgeInsets.zero,
                    ),
                  ),
                  // メニューバーと同じ項目を出す（#1368・出し分けの条件は同一）。
                  const PopupMenuItem(
                    value: _ComposeMenuAction.reset,
                    child: ListTile(
                      leading: Icon(Icons.clear_all),
                      title: Text('入力を空にする…'),
                      contentPadding: EdgeInsets.zero,
                    ),
                  ),
                ],
              );
            },
          ),
          IconButton(
            onPressed: _sending ? null : _submit,
            icon: _sending
                ? const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : Icon(_scheduledAt != null ? Icons.schedule_send : Icons.send),
            tooltip: _scheduledAt != null ? '予約投稿' : '投稿',
          ),
        ],
      ),
      body: BottomSafeArea(
        child: DropTarget(
          onDragEntered: (_) => setState(() => _dragging = true),
          onDragExited: (_) => setState(() => _dragging = false),
          onDragDone: (detail) {
            setState(() => _dragging = false);
            _onDragDone(detail);
          },
          child: ColoredBox(
            color: _dragging
                ? Theme.of(context).colorScheme.primary.withValues(alpha: 0.08)
                : Colors.transparent,
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (_replyToPost != null) ...[
                    _CollapsiblePreview(post: _replyToPost!, icon: Icons.reply),
                    // 返信がチャンネルの外に出る (#1380)。⚠ 返信先を消した
                    // （_isReply が偽）ときは出さない。
                    if (_isReply && widget.replyLeavesChannel != null)
                      _ReplyLeavesChannelNotice(
                        message: widget.replyLeavesChannel!,
                      ),
                  ]
                  // ⚠ **元投稿が引けなくても、返信として送ることは伝える
                  // (#1113)。**黙っていると「見えないまま効いている」形になる。
                  else if (_isReply && _redraftReplyToUnavailable)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: Row(
                        children: [
                          const Icon(Icons.reply, size: 16),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              '返信として投稿します（元の投稿は読み込めませんでした）',
                              style: Theme.of(context).textTheme.bodySmall,
                            ),
                          ),
                          // ⚠ **返信先が消えていると送れない (#1113)。**単独の
                          // 投稿として送る道を残す。
                          IconButton(
                            onPressed: _sending ? null : _dropRedraftReply,
                            icon: const Icon(Icons.close, size: 18),
                            tooltip: '返信をやめる',
                            visualDensity: VisualDensity.compact,
                          ),
                        ],
                      ),
                    ),
                  if (_quotedPost != null)
                    _CollapsiblePreview(
                      post: _quotedPost!,
                      icon: Icons.format_quote,
                    ),
                  if (_cwEnabled)
                    TextField(
                      controller: _cwController,
                      enabled: !_sending,
                      decoration: InputDecoration(
                        hintText: '閲覧注意の警告文',
                        border: const UnderlineInputBorder(),
                        isDense: true,
                        contentPadding: const EdgeInsets.symmetric(vertical: 8),
                        // CW 欄にも絵文字 / 劇中ワードの拡張ピッカーを届ける (#686)。
                        suffixIcon: IconButton(
                          icon: const Icon(Icons.emoji_emotions_outlined),
                          tooltip: '絵文字・ワード',
                          visualDensity: VisualDensity.compact,
                          onPressed: _sending ? null : _showCwPicker,
                        ),
                      ),
                    ),
                  // 復元したことの告知 (#964)。黙って本文を書き戻すと、目の前の
                  // 文字列が「前回の続き」なのか判別できない。1 タップで取り消せる。
                  if (_draftRestoredNotice) _buildRestoredBanner(context),
                  if (_stashedDrafts.isNotEmpty) _buildStashedBanner(),
                  Expanded(
                    child: Stack(
                      children: [
                        // Cmd+Enter / Ctrl+Enter で送信 (#708)。Enter 単独は改行。
                        CallbackShortcuts(
                          bindings: <ShortcutActivator, VoidCallback>{
                            const SingleActivator(
                              LogicalKeyboardKey.enter,
                              meta: true,
                            ): _submitFromKeyboard,
                            const SingleActivator(
                              LogicalKeyboardKey.enter,
                              control: true,
                            ): _submitFromKeyboard,
                          },
                          child: TextField(
                            controller: _controller,
                            maxLines: null,
                            expands: true,
                            textAlignVertical: TextAlignVertical.top,
                            autofocus: true,
                            enabled: !_sending,
                            // #892: デスクトップで等幅フォント名が設定されていれば
                            // 本文入力に適用（空なら null = 既定フォント）。
                            style: composeStyle,
                            decoration: InputDecoration(
                              // どのサーバーへ投稿するかを出す (#1328)。
                              // 「今なにしてる？」では何も分からず、投稿する
                              // アカウントを相当な頻度で取り違えていた。
                              // 返信・引用ならそう出す (#1336)。
                              hintText: postTargetHint(
                                label: _composeActionLabel(),
                                host: ref
                                    .watch(currentAccountProvider)
                                    ?.key
                                    .host,
                              ),
                              border: InputBorder.none,
                            ),
                          ),
                        ),
                        if (maxLength != null)
                          Positioned(
                            right: 4,
                            bottom: 4,
                            child: IgnorePointer(
                              // ⚠ **本文だけを見張っていると数が古くなる
                              // (#1034)。**Mastodon は CW も同じ枠で数えるので、
                              // CW 欄の変更でも引き直す。
                              child: AnimatedBuilder(
                                animation: Listenable.merge([
                                  _controller,
                                  _cwController,
                                ]),
                                builder: (context, _) {
                                  final len = _countedLength(lengthRule);
                                  return Text(
                                    '$len / $maxLength',
                                    style: TextStyle(
                                      fontSize: 12,
                                      color: len > maxLength
                                          ? Theme.of(context).colorScheme.error
                                          : len > maxLength * 0.8
                                          ? Colors.orange
                                          : Theme.of(context)
                                                .colorScheme
                                                .onSurfaceVariant
                                                .withValues(alpha: 0.5),
                                    ),
                                  );
                                },
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                  // 「保存されているタイミングがわかりづらい」への回答 (#964)。
                  // 自動保存は無音なので、最後に保存できた時刻を常時出す。
                  //
                  // ⚠ **止まったら止まったと言う (#1012)。**別の画面がスロットを
                  // 片づけると #969 の世代ガードでこの画面は二度と保存できない。
                  // 時刻を残すと「保存されている」と読めるので、注意色で停止を出す。
                  if (_draftAutoSave &&
                      (_draftSuperseded || _draftSavedAt != null))
                    Padding(
                      padding: const EdgeInsets.only(right: 8, bottom: 2),
                      child: Align(
                        alignment: Alignment.centerRight,
                        child: Text(
                          _draftSuperseded
                              ? '自動保存は停止中（別の画面で下書きが片づけられました）'
                              : '自動保存 ${formatTimeOfDay(_draftSavedAt!)}',
                          style: TextStyle(
                            fontSize: 11,
                            color: _draftSuperseded
                                ? Theme.of(context).colorScheme.error
                                : Theme.of(context).colorScheme.onSurfaceVariant
                                      .withValues(alpha: 0.7),
                          ),
                        ),
                      ),
                    ),
                  if (_mentionSuggestions.isNotEmpty)
                    SizedBox(
                      height: 48,
                      child: ListView.separated(
                        scrollDirection: Axis.horizontal,
                        itemCount: _mentionSuggestions.length,
                        separatorBuilder: (_, _) => const SizedBox(width: 4),
                        itemBuilder: (context, index) {
                          final user = _mentionSuggestions[index];
                          final localHost = ref
                              .read(currentAccountProvider)
                              ?.user
                              .host;
                          final isRemote =
                              user.host != null && user.host != localHost;
                          final label = isRemote
                              ? '@${_buildAcct(user)}'
                              : '@${user.username}';
                          return ActionChip(
                            avatar: user.isGroup
                                ? const Icon(Icons.groups, size: 18)
                                : user.isBot
                                ? const Icon(Icons.smart_toy, size: 18)
                                : user.avatarUrl != null
                                ? CircleAvatar(
                                    backgroundImage: NetworkImage(
                                      user.avatarUrl!,
                                    ),
                                    radius: 12,
                                  )
                                : const Icon(Icons.person, size: 18),
                            label: Text(label, overflow: TextOverflow.ellipsis),
                            tooltip: user.isGroup
                                ? 'コミュニティ: @${_buildAcct(user)}'
                                : '@${_buildAcct(user)}',
                            onPressed: () => _insertMention(user),
                          );
                        },
                      ),
                    ),
                  if (_hashtagSuggestions.isNotEmpty)
                    SizedBox(
                      height: 48,
                      child: ListView.separated(
                        scrollDirection: Axis.horizontal,
                        itemCount: _hashtagSuggestions.length,
                        separatorBuilder: (_, _) => const SizedBox(width: 4),
                        itemBuilder: (context, index) {
                          final tag = _hashtagSuggestions[index];
                          return ActionChip(
                            avatar: const Icon(Icons.tag, size: 18),
                            label: Text(
                              '#$tag',
                              overflow: TextOverflow.ellipsis,
                            ),
                            onPressed: () => _insertHashtag(tag),
                          );
                        },
                      ),
                    ),
                  if (_emojiSuggestions.isNotEmpty)
                    SizedBox(
                      height: 48,
                      child: ListView.separated(
                        scrollDirection: Axis.horizontal,
                        itemCount: _emojiSuggestions.length,
                        separatorBuilder: (_, _) => const SizedBox(width: 4),
                        itemBuilder: (context, index) {
                          final emoji = _emojiSuggestions[index];
                          return ActionChip(
                            avatar: SizedBox(
                              width: 20,
                              height: 20,
                              child: Image.network(
                                emoji.url,
                                fit: BoxFit.contain,
                                errorBuilder: (_, _, _) =>
                                    const Icon(Icons.emoji_emotions, size: 18),
                              ),
                            ),
                            label: Text(
                              ':${emoji.shortcode}:',
                              overflow: TextOverflow.ellipsis,
                            ),
                            onPressed: () =>
                                _completeEmojiFromSuggestion(emoji),
                          );
                        },
                      ),
                    ),
                  if (_wordSuggestions.isNotEmpty)
                    SizedBox(
                      height: 48,
                      child: ListView.separated(
                        scrollDirection: Axis.horizontal,
                        itemCount: _wordSuggestions.length,
                        separatorBuilder: (_, _) => const SizedBox(width: 4),
                        itemBuilder: (context, index) {
                          final word = _wordSuggestions[index];
                          return ActionChip(
                            avatar: const Icon(Icons.menu_book, size: 18),
                            label: Text(
                              word.surface,
                              overflow: TextOverflow.ellipsis,
                            ),
                            tooltip: word.category != null
                                ? '${word.reading}・${word.category}'
                                : word.reading,
                            onPressed: () => _insertWordSuggestion(word),
                          );
                        },
                      ),
                    ),
                  if (_pollEnabled) ...[const Divider(), _buildPollEditor()],
                  if (_attachments.isNotEmpty) ...[
                    const Divider(),
                    SizedBox(
                      height: 60,
                      child: ListView.separated(
                        scrollDirection: Axis.horizontal,
                        itemCount: _attachments.length,
                        separatorBuilder: (_, _) => const SizedBox(width: 8),
                        itemBuilder: (context, index) {
                          final entry = _attachments[index];
                          return GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTap: _sending
                                ? null
                                : () => _showAttachmentMenu(index),
                            child: Stack(
                              children: [
                                ClipRRect(
                                  borderRadius: BorderRadius.circular(8),
                                  child: _buildThumbnail(entry),
                                ),
                                // ALT badge
                                if (entry.description.isNotEmpty)
                                  Positioned(
                                    bottom: 4,
                                    left: 4,
                                    child: Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 4,
                                        vertical: 2,
                                      ),
                                      decoration: BoxDecoration(
                                        color: Colors.black54,
                                        borderRadius: BorderRadius.circular(4),
                                      ),
                                      child: const Text(
                                        'ALT',
                                        style: TextStyle(
                                          color: Colors.white,
                                          fontSize: 10,
                                          fontWeight: FontWeight.bold,
                                        ),
                                      ),
                                    ),
                                  ),
                                // トリミング・回転はサムネタップの編集メニュー
                                // （_showAttachmentMenu, #769）へ集約したため、
                                // 角のトリミングアイコンは廃止した。
                                // Remove button
                                Positioned(
                                  top: 4,
                                  right: 4,
                                  child: GestureDetector(
                                    onTap: _sending
                                        ? null
                                        : () => _removeAttachment(index),
                                    child: Container(
                                      decoration: const BoxDecoration(
                                        color: Colors.black54,
                                        shape: BoxShape.circle,
                                      ),
                                      padding: const EdgeInsets.all(4),
                                      child: const Icon(
                                        Icons.close,
                                        size: 16,
                                        color: Colors.white,
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          );
                        },
                      ),
                    ),
                  ],
                  // 指名の宛先 (#1165)。⚠ **指名を選んでいるときだけ出す**
                  // （ほかの公開範囲では行を増やさない）。
                  if (_usesRecipientList && _scope == PostScope.direct)
                    DirectRecipientsRow(
                      recipients: [
                        for (final entry in _recipients.entries)
                          DirectRecipient(
                            id: entry.key,
                            user: entry.value,
                            loading: _recipientsLoading.contains(entry.key),
                            locked: entry.key == _lockedRecipientId,
                          ),
                      ],
                      onRemove: _removeRecipient,
                      onAdd: _addRecipients,
                      enabled: !_sending,
                    ),
                  // 送れない公開範囲が入っていることを画面に出す (#1043)。
                  //
                  // ⚠ **SnackBar にしない。**この状態になるのは返信・redraft・
                  // 下書き復元・サーバー既定という「開いた瞬間に決まる」経路
                  // なので、消える通知だと**送信ボタンを押す時点で情報が無い**。
                  // 送信もブロックするので、理由は出したままにする。
                  if (_unsendableScopeReason != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Icon(
                            Icons.warning_amber,
                            size: 16,
                            color: Theme.of(context).colorScheme.error,
                          ),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              _unsendableScopeReason!,
                              style: Theme.of(context).textTheme.bodySmall
                                  ?.copyWith(
                                    color: Theme.of(context).colorScheme.error,
                                  ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  const Divider(),
                  _buildToolbar(context),
                ],
              ),
            ),
          ),
        ),
      ),
    );

    // 表示中はデスクトップメニューバーに投稿操作を出す (#835)。デスクトップ以外は
    // メニューバー自体が描かれないので、包んでも何も起きない。
    final menu = ScreenMenu(
      label: ref.watch(postLabelProvider),
      entries: _buildComposeMenuEntries(),
      child: scaffold,
    );

    // 投稿せずに画面を離れたら入力を自動保存する (#966)。`canPop: true` なので
    // 遷移は止めず、pop が確定した時点で保存だけ走らせる。システムバック /
    // 予測型バック / AppBar の戻るボタン (`context.pop()`) はいずれも
    // Navigator を経由するため、この 1 か所で全経路を拾える。
    //
    // ⚠ 投稿成功・サーバー下書き保存の直後もここを通るが、それらは先に
    // [_clearDraft] が `_draftDiscarded` を立てるので書き戻さない。
    return PopScope(
      canPop: true,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) _saveDraft();
      },
      child: menu,
    );
  }
}

/// 返信が押した場所のチャンネルに入らないことの注意書き (#1380)。文面は
/// `reply_compose_extra.dart` の [replyLeavesChannelMessage] で組んである。
class _ReplyLeavesChannelNotice extends StatelessWidget {
  const _ReplyLeavesChannelNotice({required this.message});

  final String message;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.info_outline, size: 16, color: scheme.tertiary),
          const SizedBox(width: 6),
          Expanded(
            child: Text(message, style: Theme.of(context).textTheme.bodySmall),
          ),
        ],
      ),
    );
  }
}

class _CollapsiblePreview extends StatefulWidget {
  final Post post;
  final IconData icon;

  const _CollapsiblePreview({required this.post, required this.icon});

  @override
  State<_CollapsiblePreview> createState() => _CollapsiblePreviewState();
}

class _CollapsiblePreviewState extends State<_CollapsiblePreview> {
  bool _expanded = false;

  static String _extractPlainText(String content) {
    final isHtml = content.contains('<') && content.contains('>');
    if (!isHtml) return content;
    return stripHtml(content);
  }

  @override
  Widget build(BuildContext context) {
    final post = widget.post;
    final displayName = post.author.displayName ?? post.author.username;
    final preview = _extractPlainText(post.content ?? '');
    final color = Theme.of(context).colorScheme.onSurfaceVariant;
    return GestureDetector(
      onTap: () => setState(() => _expanded = !_expanded),
      child: Container(
        margin: const EdgeInsets.only(bottom: 4),
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        decoration: BoxDecoration(
          color: Theme.of(context).colorScheme.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(8),
        ),
        child: Row(
          children: [
            Icon(widget.icon, size: 14, color: color),
            const SizedBox(width: 6),
            Expanded(
              child: _expanded
                  ? Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        EmojiText(
                          displayName,
                          emojis: post.author.emojis,
                          fallbackHost: post.emojiHost,
                          style: TextStyle(
                            fontWeight: FontWeight.bold,
                            fontSize: 12,
                            color: color,
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        if (preview.isNotEmpty)
                          Text(
                            preview,
                            style: TextStyle(fontSize: 12, color: color),
                            maxLines: 4,
                            overflow: TextOverflow.ellipsis,
                          ),
                      ],
                    )
                  : EmojiText(
                      '$displayName: $preview',
                      emojis: post.author.emojis,
                      fallbackHost: post.emojiHost,
                      style: TextStyle(fontSize: 12, color: color),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
            ),
            Icon(
              _expanded ? Icons.expand_less : Icons.expand_more,
              size: 14,
              color: color,
            ),
          ],
        ),
      ),
    );
  }
}

/// 「テンプレートとして保存」の名前入力ダイアログ (#767)。controller / FocusNode を
/// 自前で持ち dispose する。macOS の showDialog + autofocus 競合（#722）を避けるため
/// autofocus を使わず post-frame でフォーカス要求する。
class _TemplateNameDialog extends StatefulWidget {
  const _TemplateNameDialog();

  @override
  State<_TemplateNameDialog> createState() => _TemplateNameDialogState();
}

class _TemplateNameDialogState extends State<_TemplateNameDialog> {
  final _controller = TextEditingController();
  final _focus = FocusNode();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _focus.requestFocus();
    });
  }

  @override
  void dispose() {
    _controller.dispose();
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('テンプレートとして保存'),
      content: TextField(
        controller: _controller,
        focusNode: _focus,
        maxLength: 100,
        decoration: const InputDecoration(
          labelText: 'テンプレート名',
          hintText: '例: 実況会お知らせ',
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('キャンセル'),
        ),
        ValueListenableBuilder<TextEditingValue>(
          valueListenable: _controller,
          builder: (context, value, _) => TextButton(
            onPressed: value.text.trim().isEmpty
                ? null
                : () => Navigator.pop(context, value.text.trim()),
            child: const Text('保存'),
          ),
        ),
      ],
    );
  }
}

/// 投稿テンプレート選択シート (#767)。サーバーから一覧を取得し、使用履歴
/// ([history]) の順（最近使った順）を先頭に並べて提示する。
class _TemplateSheet extends StatefulWidget {
  final MulukhiyaService mulukhiya;
  final String accessToken;
  final List<String> history;
  final void Function(ComposeTemplate template) onSelect;
  final VoidCallback onManage;
  final void Function(List<ComposeTemplate> templates) onLoaded;
  final void Function(Object error, StackTrace stackTrace) onLoadError;

  const _TemplateSheet({
    required this.mulukhiya,
    required this.accessToken,
    required this.history,
    required this.onSelect,
    required this.onManage,
    required this.onLoaded,
    required this.onLoadError,
  });

  @override
  State<_TemplateSheet> createState() => _TemplateSheetState();
}

class _TemplateSheetState extends State<_TemplateSheet> {
  List<ComposeTemplate>? _templates;
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final templates = await widget.mulukhiya.getComposeTemplates(
        accessToken: widget.accessToken,
      );
      if (mounted) {
        setState(() {
          _templates = _sortByHistory(templates);
          _loading = false;
        });
        widget.onLoaded(templates);
      }
    } catch (e, st) {
      widget.onLoadError(e, st);
      if (mounted) {
        setState(() {
          // 生の例外文字列は UI へ出さない (#867)。詳細は onLoadError で計装済み。
          _error = 'テンプレートの読み込みに失敗しました';
          _loading = false;
        });
      }
    }
  }

  /// 使用履歴の順（最近使った順）を先頭に、残りはサーバーの順で続ける。
  List<ComposeTemplate> _sortByHistory(List<ComposeTemplate> templates) {
    final byId = {for (final t in templates) t.id: t};
    final recent = <ComposeTemplate>[];
    for (final id in widget.history) {
      final t = byId[id];
      if (t != null) recent.add(t);
    }
    final recentIds = recent.map((e) => e.id).toSet();
    final rest = templates.where((e) => !recentIds.contains(e.id));
    return [...recent, ...rest];
  }

  @override
  Widget build(BuildContext context) => QuickChooserSheet(
    title: '投稿テンプレート',
    loading: _loading,
    error: _error,
    emptyMessage: 'テンプレートがありません。\n本文を入力し、メニューの「テンプレートとして保存」から作成できます。',
    items: [
      for (final t in _templates ?? const <ComposeTemplate>[])
        ListTile(
          leading: const Icon(Icons.description_outlined),
          title: Text(t.name),
          subtitle: Text(
            composeTemplateBodyPreview(t),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          trailing: t.cw != null
              ? const Icon(Icons.warning_amber, size: 18)
              : null,
          onTap: () => widget.onSelect(t),
        ),
    ],
    footer: ListTile(
      leading: const Icon(Icons.settings_outlined),
      title: const Text('テンプレートを管理'),
      onTap: widget.onManage,
    ),
  );
}

/// サーバー下書きのクイックチューザ (#963)。外枠は [QuickChooserSheet] と共有する
/// （#982 で `_TemplateSheet` からの丸写しを解消した）。
///
/// **全件を出す**（素の下書きだけに絞らない）。同じ「下書き」なのに画面によって
/// 件数が違うのは分かりにくく、Misskey の 10 件上限に当たったときの切り分けにも
/// 使えなくなるため。ヘッダに件数を出しているのもその用途で、「保存に失敗する」
/// というユーザー報告（2026-07-22）に対して一覧が見えるだけで自己解決しやすくなる。
///
/// 削除等の管理は `/drafts` 画面が持つ（ドロワーから辿れる）。#805 の様式でいう
/// 「管理 UI はクイックチューザの奥**または対象画面内**に温存する」の後者。
class _DraftSheet extends StatefulWidget {
  final DraftSupport draftSupport;
  final void Function(Draft draft) onSelect;
  final void Function(Object error, StackTrace stackTrace) onLoadError;

  const _DraftSheet({
    required this.draftSupport,
    required this.onSelect,
    required this.onLoadError,
  });

  @override
  State<_DraftSheet> createState() => _DraftSheetState();
}

class _DraftSheetState extends State<_DraftSheet> {
  List<Draft>? _drafts;
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final drafts = await widget.draftSupport.getDrafts();
      if (mounted) {
        setState(() {
          _drafts = drafts;
          _loading = false;
        });
      }
    } catch (e, st) {
      widget.onLoadError(e, st);
      if (mounted) {
        setState(() {
          // 生の例外文字列は UI へ出さない (#867)。詳細は onLoadError で計装済み。
          _error = '下書きの読み込みに失敗しました';
          _loading = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final drafts = _drafts ?? const <Draft>[];
    return QuickChooserSheet(
      // 件数は「上限に当たったか」の手掛かり。読み込み前と失敗時は数を名乗らない。
      //
      // ⚠ **この数は上限診断としては既定値の範囲でしか効かない** (#982)。
      // Misskey の `notes/drafts/list` は `limit` の既定が 30 で、capsicum は
      // 明示していない（`getNoteDrafts`）。サーバーが `noteDraftLimit` を 30 超へ
      // 引き上げていると、上限に当たる前にこの数が 30 で頭打ちになる。
      // 既定 10 の範囲では実害なし。
      title: _loading || _error != null ? '下書き' : '下書き（${drafts.length} 件）',
      loading: _loading,
      error: _error,
      // `/drafts` と同文言。
      emptyMessage: '下書きはありません',
      items: [
        for (final d in drafts)
          ListTile(
            leading: const Icon(Icons.edit_note),
            title: Text(
              draftBodyPreview(d),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
            subtitle: Text(draftSubtitle(d)),
            onTap: () => widget.onSelect(d),
          ),
      ],
    );
  }
}

class _TagsetSheet extends StatefulWidget {
  final MulukhiyaService mulukhiya;
  final bool annictEnabled;
  final void Function(MulukhiyaProgram program) onSelect;
  final VoidCallback onClear;
  final VoidCallback? onEpisodeBrowser;
  final void Function(MulukhiyaProgram program) onAnnictRecord;
  final VoidCallback onReload;

  const _TagsetSheet({
    required this.mulukhiya,
    this.annictEnabled = false,
    required this.onSelect,
    required this.onClear,
    this.onEpisodeBrowser,
    required this.onAnnictRecord,
    required this.onReload,
  });

  @override
  State<_TagsetSheet> createState() => _TagsetSheetState();
}

class _TagsetSheetState extends State<_TagsetSheet> {
  Map<String, MulukhiyaProgram>? _programs;
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _loadPrograms();
  }

  Future<void> _loadPrograms() async {
    try {
      final programs = await widget.mulukhiya.getProgram();
      if (mounted) {
        setState(() {
          _programs = programs;
          _loading = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = e.toString();
          _loading = false;
        });
      }
    }
  }

  String _programLabel(MulukhiyaProgram p) {
    final parts = <String>[];
    if (p.series != null) parts.add(p.series!);
    if (p.episode != null) {
      final suffix = (p.episodeSuffix?.isNotEmpty ?? false)
          ? p.episodeSuffix!
          : '話';
      parts.add('${p.episode}$suffix');
    }
    if (p.subtitle != null) parts.add(p.subtitle!);
    return parts.isNotEmpty ? parts.join(' ') : p.name;
  }

  String _programSublabel(MulukhiyaProgram p) {
    final flags = <String>[];
    // 放送日時をサブラベルの先頭に置く (#965)。`nextOn` が無い枠は日付を
    // 出さないので (#986)、時刻も無ければここは空になり、要素ごと落ちる。
    final schedule = programScheduleLabel(
      nextOn: p.nextOn,
      startTime: p.startTime,
      now: DateTime.now(),
    );
    if (schedule.isNotEmpty) flags.add(schedule);
    if (p.air) flags.add('エア番組');
    if (p.livecure) flags.add('実況');
    if (p.minutes != null) flags.add('${p.minutes}分');
    if (p.extraTags.isNotEmpty) flags.addAll(p.extraTags);
    return flags.join(' / ');
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 12),
            child: Text(
              '実況タグセット',
              style: Theme.of(context).textTheme.titleMedium,
            ),
          ),
          if (_loading)
            const Padding(
              padding: EdgeInsets.all(24),
              child: CircularProgressIndicator(),
            )
          else if (_error != null)
            Padding(
              padding: const EdgeInsets.all(16),
              child: Text('読み込みに失敗しました: $_error'),
            )
          else ...[
            Flexible(
              child: ListView(
                shrinkWrap: true,
                children: [
                  ListTile(
                    leading: const Icon(Icons.clear),
                    title: const Text('タグなし'),
                    subtitle: const Text('タグセットを削除し、実況を終了する'),
                    onTap: widget.onClear,
                  ),
                  if (_programs != null)
                    for (final entry in _programs!.entries)
                      ListTile(
                        leading: const Icon(Icons.live_tv),
                        title: Text(_programLabel(entry.value)),
                        subtitle: Text(_programSublabel(entry.value)),
                        // annict_episode_id を持つ番組表エントリは Annict 感想
                        // 投稿への動線も提供する (#298)。判定は ID の有無のみで、
                        // air フラグ (= 公式放送が無い作品を「放送中のテイ」で
                        // 実況する番組) は独立した軸。エア番組も作品自体は実在し
                        // Annict にエントリがあるため annict_episode_id が
                        // 埋まっていれば普通に感想投稿対象になる
                        // (project_air_program_concept)。未連携ユーザーには
                        // 押下時に連携フローを促す (#611、判定は onAnnictRecord 側)。
                        trailing: entry.value.annictEpisodeId != null
                            ? IconButton(
                                icon: const Icon(Icons.rate_review_outlined),
                                tooltip: widget.mulukhiya.annictLinked
                                    ? 'Annict に感想投稿'
                                    : 'Annict と連携',
                                onPressed: () =>
                                    widget.onAnnictRecord(entry.value),
                              )
                            : null,
                        onTap: () => widget.onSelect(entry.value),
                      ),
                  if (widget.annictEnabled && widget.onEpisodeBrowser != null)
                    ListTile(
                      leading: const Icon(Icons.video_library),
                      title: const Text('エピソードブラウザ'),
                      onTap: widget.onEpisodeBrowser,
                    ),
                  const Divider(),
                  ListTile(
                    leading: const Icon(Icons.refresh),
                    title: const Text('番組表を更新'),
                    subtitle: const Text('モロヘイヤから番組表をダウンロードし直す'),
                    onTap: widget.onReload,
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }
}
