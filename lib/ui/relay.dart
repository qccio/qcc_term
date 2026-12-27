import 'package:flutter/material.dart';

import '../i18n/i18n.dart';
import '../model/store.dart';
import '../net/conn.dart';

/// “怎样连接这台服务器”的选择结果。
class RelayChoice {
  /// '' = 直接；'link' = 填写链接；其余 = 列表里另一台服务器的 admin
  String pick;
  final TextEditingController link;
  RelayChoice(String saved)
      : pick = saved.contains('://') ? 'link' : saved,
        link = TextEditingController(text: saved.contains('://') ? saved : '');

  /// 保存用的值；无效抛 [FormatException]。
  String checked(AppStore store) {
    if (pick != 'link') return pick;
    final r = Relay.parse(link.text);
    if (r == null) throw FormatException(tr('中转链接无效，应为 qccrelay://地址:端口/?node=…'));
    final own = store.servers.where((v) => v.node == r.node).firstOrNull;
    return own?.admin ?? '$r';
  }
}

/// 直接连接，或经另一台服务器中转（例如本机只有 IPv4，服务器只有 IPv6）。
class RelayField extends StatefulWidget {
  final AppStore store;
  final RelayChoice choice;

  /// 正在编辑的服务器，不能选它自己
  final String self;
  const RelayField(this.store, this.choice, {super.key, required this.self});
  @override
  State<RelayField> createState() => _RelayFieldState();
}

class _RelayFieldState extends State<RelayField> {
  @override
  void dispose() {
    widget.choice.link.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.choice;
    // 只列出直接连接的服务器：不支持中转再套中转
    final l = [for (final v in widget.store.servers) if (v.admin != widget.self && (v.relay.isEmpty || v.admin == c.pick)) v];
    if (c.pick.isNotEmpty && c.pick != 'link' && !l.any((v) => v.admin == c.pick)) c.pick = '';
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      DropdownButtonFormField<String>(
          initialValue: c.pick,
          isExpanded: true,
          decoration: InputDecoration(labelText: tr('连接方式')),
          items: [
            DropdownMenuItem(value: '', child: Text(tr('直接连接'))),
            for (final v in l) DropdownMenuItem(value: v.admin, child: Text(tr('经 {0} 中转', [v.title]), overflow: TextOverflow.ellipsis)),
            DropdownMenuItem(value: 'link', child: Text(tr('经其他中转服务器…'))),
          ],
          onChanged: (x) => setState(() => c.pick = x ?? '')),
      if (c.pick == 'link')
        TextField(controller: c.link, autocorrect: false, enableSuggestions: false, style: const TextStyle(fontFamily: 'monospace', fontSize: 12), decoration: InputDecoration(labelText: tr('中转链接 qccrelay://…'))),
      if (c.pick.isNotEmpty)
        Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(tr('中转服务器要先在“网关设置 → 中转”里允许这张证书。它只转发密文，看不到内容。'), style: Theme.of(context).textTheme.bodySmall)),
    ]);
  }
}
