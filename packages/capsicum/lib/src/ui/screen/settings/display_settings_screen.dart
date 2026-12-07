import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../platform/platform_info.dart';
import '../../../provider/account_manager_provider.dart';
import '../../../provider/preferences_provider.dart';
import '../../widget/background_image_section.dart';

class DisplaySettingsScreen extends ConsumerWidget {
  const DisplaySettingsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final hideLivecure = ref.watch(hideLivecureProvider);
    final absoluteTime = ref.watch(absoluteTimeProvider);
    final blurAllImages = ref.watch(blurAllImagesProvider);
    final hideInstanceTicker = ref.watch(hideInstanceTickerProvider);
    final previewCardMode = ref.watch(previewCardModeProvider);
    final mulukhiya = ref.watch(currentMulukhiyaProvider);
    final nowPlayingUrlProvider = ref.watch(nowPlayingUrlProviderProvider);

    return Scaffold(
      appBar: AppBar(
        title: const Text('表示'),
        backgroundColor: Theme.of(context).colorScheme.inversePrimary,
      ),
      body: ListView(
        children: [
          SwitchListTile(
            title: const Text('絶対時間で表示'),
            subtitle: const Text('投稿日時を「3分前」ではなく「2026-03-26 12:34」形式で表示します'),
            value: absoluteTime,
            onChanged: (_) => ref.read(absoluteTimeProvider.notifier).toggle(),
          ),
          SwitchListTile(
            title: const Text('すべての画像をぼかす'),
            subtitle: const Text('NSFW フラグに関係なくすべての画像をぼかし表示にします。タップで個別に表示できます'),
            value: blurAllImages,
            onChanged: (_) => ref.read(blurAllImagesProvider.notifier).toggle(),
          ),
          SwitchListTile(
            title: const Text('投稿元サーバー帯を隠す'),
            subtitle: const Text('リモート投稿に表示される投稿元サーバー名／テーマカラー帯を非表示にします'),
            value: hideInstanceTicker,
            onChanged: (_) =>
                ref.read(hideInstanceTickerProvider.notifier).toggle(),
          ),
          SwitchListTile(
            title: const Text('ポインタを合わせて「誰がやったか」を表示'),
            subtitle: const Text(
              'リアクション・ブースト・いいねのチップにマウスポインタを合わせると、'
              '誰がそれをしたかをアバターで表示します（ポインタ環境のみ・タッチ端末では影響しません）',
            ),
            value: ref.watch(userHoverPopupProvider),
            onChanged: (v) =>
                ref.read(userHoverPopupProvider.notifier).setEnabled(v),
          ),
          ListTile(
            title: const Text('プレビューカード（OGP）'),
            subtitle: Text(_previewCardModeLabel(previewCardMode)),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => _showPreviewCardModeDialog(context, ref),
          ),
          // ナウプレ URL の優先プロバイダ (#681)。URL を持たない源 (Apple Music /
          // MPRIS / SMTC) を enrich (#669) で URL 解決する際、Apple Music /
          // Spotify どちらの URL を載せるかの端末共通 (アカウント非依存) 嗜好。
          // enrich が使える (`nowplayingResolverEnabled`) サーバーのアカウントを
          // 現在選択しているときだけ表示する（enrich が走らなければ効かない）。
          // macOS では、ミュージックと Spotify の両方が再生中（または両方が
          // 一時停止中）のときにどちらを採るかにも使う (#1276・2026-10-15 pooza)。
          // モロヘイヤが無いサーバーでも意味を持つので、macOS では常に出す。
          if ((mulukhiya?.nowplayingResolverEnabled ?? false) ||
              nowPlayingChoosesBetweenApps)
            ListTile(
              title: const Text('ナウプレの優先サービス'),
              subtitle: Text(
                '${_nowPlayingUrlProviderLabel(nowPlayingUrlProvider)} を優先'
                '（URL の補完${nowPlayingChoosesBetweenApps ? '・両方で再生中のときの取得元' : ''}）',
              ),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => _showNowPlayingUrlProviderDialog(context, ref),
            ),
          SwitchListTile(
            title: const Text('投稿前に確認する'),
            subtitle: const Text('すべての投稿操作で送信前に確認ダイアログを表示します'),
            value: ref.watch(confirmBeforePostProvider),
            onChanged: (_) =>
                ref.read(confirmBeforePostProvider.notifier).toggle(),
          ),
          // ⚠ 起動直後も「再開」として尋ねる（PostAccountIdleTracker の `_pending`）
          // ので、説明にも書く (#1306)。
          SwitchListTile(
            title: const Text('デッキで間が空いたら投稿先を確認する'),
            subtitle: const Text('起動直後と、30 分以上操作がなかったあとの最初の投稿で、投稿先を確認します'),
            value: ref.watch(confirmPostAccountAfterIdleProvider),
            onChanged: (value) => ref
                .read(confirmPostAccountAfterIdleProvider.notifier)
                .setEnabled(value),
          ),
          // #1404: 既定は無効（広い幅で帯が無い今の見た目を変えない）。
          SwitchListTile(
            // ⚠ 名前に「帯」を使わない（同じ画面の「投稿元サーバー帯」とぶつかる・
            // 2026-11-22 pooza）。
            title: const Text('デッキ: 広い幅でもカラムの一覧を出す'),
            subtitle: const Text('カラムが並んで見える幅でも、カラムへ 1 回で飛べる一覧を出します'),
            value: ref.watch(deckStripOnWideProvider),
            onChanged: (value) =>
                ref.read(deckStripOnWideProvider.notifier).setEnabled(value),
          ),
          SwitchListTile(
            title: const Text('カスタム絵文字を隙間なく並べる'),
            subtitle: const Text(
              'カスタム絵文字の間に見える余白をなくします（「ゼロ幅スペース」を使用、Mastodon のみ）',
            ),
            value: ref.watch(emojiZeroWidthSpaceProvider),
            onChanged: (_) =>
                ref.read(emojiZeroWidthSpaceProvider.notifier).toggle(),
          ),
          // カラー絵文字フォールバック (#861 / #869 / #871)。Linux のみ表示。
          // ON (既定) は Unicode 絵文字をカラー表示し、横取りされる半角数字等は
          // 極小フォントで幅を守る (#871)。ごく一部の環境で数字幅がなお崩れる
          // 場合の保険として、OFF で #861 以前 (数字は正しいがモノクロ) へ戻せる。
          if (colorEmojiFallbackConfigurable)
            SwitchListTile(
              title: const Text('カラー絵文字を使う'),
              subtitle: const Text(
                'Unicode 絵文字をカラーで表示します。'
                'まれに半角数字などの文字幅が崩れる環境では、'
                'オフにすると幅が正しくなります（絵文字はモノクロになります）',
              ),
              value: ref.watch(colorEmojiFallbackProvider),
              onChanged: (value) => ref
                  .read(colorEmojiFallbackProvider.notifier)
                  .setEnabled(value),
            ),
          ListTile(
            title: const Text('動く画像'),
            subtitle: Text(
              '${_animatedImagePolicyLabel(ref.watch(animatedImagePolicyProvider))}'
              '（アイコン・カスタム絵文字・添付の GIF など。止めると電池の持ちがよくなります）',
            ),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => _showAnimatedImagePolicyDialog(context, ref),
          ),
          SwitchListTile(
            title: const Text('MFM のアニメーションを再生'),
            subtitle: const Text(
              r'$[bounce] や $[spin] などの動く MFM をアニメーション表示します。'
              'オフにすると静止表示になります（端末の視差効果を減らす設定が'
              '有効な場合は常に静止）',
            ),
            value: ref.watch(mfmAnimationEnabledProvider),
            onChanged: (value) => ref
                .read(mfmAnimationEnabledProvider.notifier)
                .setEnabled(value),
          ),
          SwitchListTile(
            title: const Text('#実況 タグの投稿を非表示'),
            subtitle: const Text('実況中の投稿をタイムラインから隠します'),
            value: hideLivecure,
            onChanged: (_) => ref.read(hideLivecureProvider.notifier).toggle(),
          ),
          SwitchListTile(
            title: const Text('通知をまとめて表示'),
            subtitle: const Text(
              '同じ投稿への反応を「ほか N 人が…」の 1 行にまとめます。'
              'オフにすると誰が反応したかを 1 人ずつ並べます'
              '（実況中に個々の反応を追いたいときはオフ）',
            ),
            value: ref.watch(notificationGroupingProvider),
            onChanged: (value) => ref
                .read(notificationGroupingProvider.notifier)
                .setGrouping(value),
          ),
          SwitchListTile(
            title: const Text('起動時に既読位置を復元'),
            subtitle: const Text(
              'オンにすると前回読んでいた位置から、オフにすると常に最新の投稿から'
              'ホームのタイムラインを開きます（Mastodon のみ）',
            ),
            value: ref.watch(restoreReadPositionProvider),
            onChanged: (_) =>
                ref.read(restoreReadPositionProvider.notifier).toggle(),
          ),
          SwitchListTile(
            title: const Text('ライブ更新（ストリーミング）'),
            subtitle: const Text(
              'オンにするとタイムラインに新着投稿がリアルタイムで流れます。'
              'オフにするとストリーミング接続を張らず、更新は引っぱって更新／'
              'タブ再選択のときだけになります（バッテリ消費を抑えられます）',
            ),
            value: ref.watch(streamingEnabledProvider),
            onChanged: (value) =>
                ref.read(streamingEnabledProvider.notifier).setEnabled(value),
          ),
          SwitchListTile(
            title: const Text('接続の再接続回数を表示'),
            subtitle: const Text(
              'ライブ更新インジケータに再接続回数と直近の切断時刻を表示します。'
              '切断・再接続はストリーミングの通常の挙動です。診断したいときだけ'
              'オンにしてください',
            ),
            value: ref.watch(showStreamReconnectDetailProvider),
            onChanged: (value) => ref
                .read(showStreamReconnectDetailProvider.notifier)
                .setEnabled(value),
          ),
          // デッキは画面全体に 1 枚 (#1174)。アカウントに依らないのでここに置く。
          // ⚠ 見出しつきなので末尾に。先頭だと後続までデッキの設定に見える。
          const BackgroundImageSection(
            storageKey: deckBackgroundStorageKey,
            title: 'デッキの背景画像',
          ),
          // 常駐 (#752) / ログイン時起動 (#751) / マウスドラッグスクロール (#574) /
          // 起動時の更新確認 (#641) などデスクトップ専用の設定は「デスクトップ」
          // 画面 (DesktopSettingsScreen) へ分離した。ここはモバイルと共通の表示
          // 設定のみを置く。
        ],
      ),
    );
  }

  String _nowPlayingUrlProviderLabel(NowPlayingUrlProvider provider) {
    return switch (provider) {
      NowPlayingUrlProvider.appleMusic => 'Apple Music',
      NowPlayingUrlProvider.spotify => 'Spotify',
    };
  }

  void _showNowPlayingUrlProviderDialog(BuildContext context, WidgetRef ref) {
    showDialog<void>(
      context: context,
      builder: (context) => SimpleDialog(
        title: const Text('ナウプレの優先サービス'),
        children: [
          RadioGroup<NowPlayingUrlProvider>(
            groupValue: ref.watch(nowPlayingUrlProviderProvider),
            onChanged: (value) {
              if (value != null) {
                ref
                    .read(nowPlayingUrlProviderProvider.notifier)
                    .setProvider(value);
                Navigator.pop(context);
              }
            },
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final provider in NowPlayingUrlProvider.values)
                  RadioListTile<NowPlayingUrlProvider>(
                    title: Text(_nowPlayingUrlProviderLabel(provider)),
                    value: provider,
                    dense: true,
                    visualDensity: VisualDensity.compact,
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// 「動く画像」の選択肢の名前 (#1427)。
  String _animatedImagePolicyLabel(AnimatedImagePolicy policy) =>
      switch (policy) {
        AnimatedImagePolicy.auto => '自動（バッテリ動作中・省電力モードでは止める）',
        AnimatedImagePolicy.always => '常に動かす',
        AnimatedImagePolicy.never => '常に止める（カーソルを乗せている間は動かす）',
      };

  void _showAnimatedImagePolicyDialog(BuildContext context, WidgetRef ref) {
    showDialog<void>(
      context: context,
      builder: (context) => Consumer(
        builder: (context, ref, _) => SimpleDialog(
          title: const Text('動く画像'),
          children: [
            RadioGroup<AnimatedImagePolicy>(
              groupValue: ref.watch(animatedImagePolicyProvider),
              onChanged: (value) {
                if (value != null) {
                  ref
                      .read(animatedImagePolicyProvider.notifier)
                      .setPolicy(value);
                  Navigator.pop(context);
                }
              },
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (final policy in AnimatedImagePolicy.values)
                    RadioListTile<AnimatedImagePolicy>(
                      title: Text(_animatedImagePolicyLabel(policy)),
                      value: policy,
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  String _previewCardModeLabel(PreviewCardMode mode) {
    return switch (mode) {
      PreviewCardMode.show => '表示',
      PreviewCardMode.blur => '画像をぼかす',
      PreviewCardMode.hide => '非表示',
    };
  }

  void _showPreviewCardModeDialog(BuildContext context, WidgetRef ref) {
    showDialog<void>(
      context: context,
      builder: (context) => SimpleDialog(
        title: const Text('プレビューカード（OGP）'),
        children: [
          RadioGroup<PreviewCardMode>(
            groupValue: ref.watch(previewCardModeProvider),
            onChanged: (value) {
              if (value != null) {
                ref.read(previewCardModeProvider.notifier).setMode(value);
                Navigator.pop(context);
              }
            },
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final mode in PreviewCardMode.values)
                  RadioListTile<PreviewCardMode>(
                    title: Text(_previewCardModeLabel(mode)),
                    value: mode,
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
