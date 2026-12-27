import 'package:capsicum/src/ui/widget/desktop_menu_model.dart';
import 'package:capsicum/src/ui/widget/home_menu.dart';
import 'package:capsicum_backends/capsicum_backends.dart'
    show ServerLink, ServerLinkGroup;
import 'package:flutter_test/flutter_test.dart';

/// #1466: メニューバーの「リンク」の中身。
void main() {
  List<String> shape(List<ServerLinkGroup> groups) => [
    for (final e in serverLinkMenuEntries(
      'mstdn.example',
      groups,
      open: (_) {},
    ))
      switch (e) {
        MenuActionEntry(:final label, :final onSelected) =>
          onSelected == null ? '[$label]' : label,
        MenuGroupSeparator() => '---',
        _ => '?',
      },
  ];

  test('グループの名前は押せない見出しにし、あいだを区切る', () {
    expect(
      shape(const [
        ServerLinkGroup(
          title: '情報',
          links: [ServerLink(href: '/about', body: '概要')],
        ),
        ServerLinkGroup(
          title: '外部',
          links: [ServerLink(href: 'https://x.example/', body: 'サイト')],
        ),
      ]),
      ['[情報]', '概要', '---', '[外部]', 'サイト'],
    );
  });

  test('⚠ Misskey の形（1 件ずつの名無しのグループ）は、区切らずに並べる', () {
    expect(
      shape(const [
        ServerLinkGroup(
          links: [ServerLink(href: '/a', body: 'A')],
        ),
        ServerLinkGroup(
          links: [ServerLink(href: '/b', body: 'B')],
        ),
      ]),
      ['A', 'B'],
    );
  });

  test('/ 始まりはサーバーの URL に補い、読めない行き先は出さない', () {
    expect(
      serverLinkUri('mstdn.example', '/about').toString(),
      'https://mstdn.example/about',
    );
    expect(
      serverLinkUri('mstdn.example', 'https://x.example/').toString(),
      'https://x.example/',
    );
    expect(
      shape(const [
        ServerLinkGroup(
          links: [ServerLink(href: 'http://[', body: '壊れ')],
        ),
      ]),
      isEmpty,
    );
  });
}
