import 'dart:math';

import 'package:flutter/material.dart';

import '../i18n/i18n.dart';
import '../model/store.dart';
import '../model/vault.dart';

/// 名称按人的习惯排序：th-2 在 th-16 前面，不分大小写
int compareNames(String a, String b) {
  final part = RegExp(r'\d+|\D+');
  final x = [for (final m in part.allMatches(a.toLowerCase())) m[0]!], y = [for (final m in part.allMatches(b.toLowerCase())) m[0]!];
  for (var i = 0; i < x.length && i < y.length; i++) {
    final m = int.tryParse(x[i]), n = int.tryParse(y[i]);
    final c = m != null && n != null ? m.compareTo(n) : x[i].compareTo(y[i]);
    if (c != 0) return c;
  }
  return x.length != y.length ? x.length.compareTo(y.length) : a.compareTo(b);
}

/// 登录证书列表：多列紧凑排列，按名称、地址或使用它的服务器搜索。没有使用的排在前面。
/// 需要放在高度确定的容器里，高度用 [heightFor] 计算。
class CertList extends StatefulWidget {
  final Vault vault;
  final AppStore store;

  /// 正在使用的证书，不能再选
  final String? current;
  final void Function(Cert c)? onPick;
  final Widget Function(Cert c)? trailing;
  final bool autofocus;
  const CertList({super.key, required this.vault, required this.store, this.current, this.onPick, this.trailing, this.autofocus = false});

  static const _tile = 50.0, _gap = 6.0, _searchFrom = 9;

  /// 刚好放下全部证书的高度，但不超过 [limit]
  static double heightFor(int count, double width, double limit) {
    final rows = (count / max(1, ((width - 12) / (_maxWidth + _gap)).ceil())).ceil() + 1; // 分成两段时多一行
    return max(120, min(limit, rows * (_tile + _gap) + 2 * 30 + (count < _searchFrom ? 0 : 52)));
  }

  static const _maxWidth = 250.0;

  @override
  State<CertList> createState() => _CertListState();
}

class _CertListState extends State<CertList> {
  final _q = TextEditingController(), _scroll = ScrollController();

  @override
  void dispose() {
    _q.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Widget _card(Cert c, List<String> used, ColorScheme cs) {
    final now = c.address == widget.current, pick = widget.onPick;
    return Tooltip(
        message: '${c.name}\n${c.address}${used.isEmpty ? '' : '\n${tr('用于：{0}', [used.join(listSep)])}'}',
        waitDuration: const Duration(milliseconds: 600),
        child: Material(
            color: now ? cs.primaryContainer : cs.surfaceContainerHighest,
            borderRadius: BorderRadius.circular(8),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
                onTap: now || pick == null ? null : () => pick(c),
                child: Padding(
                    padding: const EdgeInsetsDirectional.only(start: 10),
                    child: Row(children: [
                      Expanded(
                          child: Column(mainAxisAlignment: MainAxisAlignment.center, crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Text(c.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
                        Text(now ? tr('正在使用') : '…${c.address.substring(max(0, c.address.length - 6))}${used.isEmpty ? '' : ' · ${used.join(listSep)}'}',
                            maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant)),
                      ])),
                      widget.trailing?.call(c) ?? const SizedBox(width: 10),
                    ])))));
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme, all = widget.vault.certs;
    final used = <String, List<String>>{};
    for (final v in widget.store.servers) {
      if (v.cert.isNotEmpty) (used[v.cert] ??= []).add(v.title);
    }
    final words = _q.text.toLowerCase().split(RegExp(r'\s+')).where((w) => w.isNotEmpty);
    final shown = [
      for (final c in all)
        if (words.every('${c.name}\n${c.address}\n${used[c.address]?.join('\n') ?? ''}'.toLowerCase().contains)) c
    ]..sort((a, b) => compareNames(a.name, b.name));
    final free = [for (final c in shown) if (!used.containsKey(c.address)) c], busy = [for (final c in shown) if (used.containsKey(c.address)) c];

    List<Widget> part(String title, List<Cert> l) => l.isEmpty
        ? const []
        : [
            SliverToBoxAdapter(child: Padding(padding: const EdgeInsets.only(top: 8, bottom: 6), child: Text('$title  ${l.length}', style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)))),
            SliverGrid.builder(
                gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(maxCrossAxisExtent: CertList._maxWidth, mainAxisExtent: CertList._tile, mainAxisSpacing: CertList._gap, crossAxisSpacing: CertList._gap),
                itemCount: l.length,
                itemBuilder: (_, i) => _card(l[i], used[l[i].address] ?? const [], cs)),
          ];

    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      if (all.length >= CertList._searchFrom)
        TextField(
            controller: _q,
            autofocus: widget.autofocus,
            autocorrect: false,
            enableSuggestions: false,
            decoration: InputDecoration(
                isDense: true,
                prefixIcon: const Icon(Icons.search, size: 18),
                hintText: tr('搜索名称、地址或服务器'),
                suffixIcon: _q.text.isEmpty ? null : IconButton(icon: const Icon(Icons.close, size: 16), onPressed: () => setState(_q.clear))),
            onChanged: (_) => setState(() {}),
            // 只剩一张时，回车直接选中
            onSubmitted: (_) {
              if (shown.length == 1 && shown.first.address != widget.current) widget.onPick?.call(shown.first);
            }),
      Expanded(
          child: shown.isEmpty
              ? Center(child: Text(tr('没有找到')))
              : Scrollbar(
                  controller: _scroll,
                  thumbVisibility: true,
                  child: Padding(
                      padding: const EdgeInsetsDirectional.only(end: 12),
                      child: CustomScrollView(controller: _scroll, slivers: [...part(tr('没有使用'), free), ...part(tr('已用于服务器'), busy)])))),
    ]);
  }
}
