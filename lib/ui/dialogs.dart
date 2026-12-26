import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qcc_core/qcc_core.dart';

import '../model/store.dart';
import '../model/vault.dart';
import '../net/client.dart';

void toast(BuildContext c, String m) {
  if (c.mounted) ScaffoldMessenger.of(c).showSnackBar(SnackBar(content: Text(m), duration: const Duration(seconds: 5)));
}

Future<bool> confirm(BuildContext c, String title, String body, {String action = '确定', bool danger = false}) async =>
    await showDialog<bool>(
        context: c,
        builder: (c) => AlertDialog(
          title: Text(title),
          content: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 480), child: SelectableText(body)),
          actions: [
            TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('取消')),
            FilledButton(
                style: danger ? FilledButton.styleFrom(backgroundColor: Theme.of(c).colorScheme.error, foregroundColor: Theme.of(c).colorScheme.onError) : null,
                onPressed: () => Navigator.pop(c, true),
                child: Text(action)),
          ],
        )) ??
        false;

Future<String?> askText(BuildContext c, String title, {String initial = '', String label = ''}) =>
    showDialog<String>(context: c, builder: (_) => _TextDialog(title, initial, label));

class _TextDialog extends StatefulWidget {
  final String title, initial, label;
  const _TextDialog(this.title, this.initial, this.label);
  @override
  State<_TextDialog> createState() => _TextDialogState();
}

class _TextDialogState extends State<_TextDialog> {
  late final _t = TextEditingController(text: widget.initial);
  @override
  void dispose() {
    _t.dispose();
    super.dispose();
  }

  void _ok() {
    if (_t.text.trim().isNotEmpty) Navigator.pop(context, _t.text.trim());
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.title),
    content: SizedBox(width: 380, child: TextField(controller: _t, autofocus: true, decoration: InputDecoration(labelText: widget.label), onSubmitted: (_) => _ok())),
    actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')), FilledButton(onPressed: _ok, child: const Text('确定'))],
  );
}

/// 输入登录密码（内部即第 25 个词），派生私钥。返回的密钥用完必须 wipe()。
Future<QccKeyPair?> askUnlock(BuildContext c, Vault vault, String cert, String what) =>
    showDialog<QccKeyPair>(context: c, barrierDismissible: false, builder: (_) => _UnlockDialog(vault, cert, what));

class _UnlockDialog extends StatefulWidget {
  final Vault vault;
  final String cert, what;
  const _UnlockDialog(this.vault, this.cert, this.what);
  @override
  State<_UnlockDialog> createState() => _UnlockDialogState();
}

class _UnlockDialogState extends State<_UnlockDialog> {
  final _p = TextEditingController();
  final _f = FocusNode();
  bool _busy = false;
  String? _err;

  @override
  void dispose() {
    _p.clear();
    _p.dispose();
    _f.dispose();
    super.dispose();
  }

  Future<void> _go() async {
    if (_busy || _p.text.isEmpty) return;
    setState(() {
      _busy = true;
      _err = null;
    });
    try {
      final k = await widget.vault.unlock(widget.cert, _p.text);
      if (!mounted) return k?.wipe();
      if (k != null) return Navigator.pop(context, k);
      _err = '密码不正确';
    } catch (e) {
      _err = '$e';
    }
    if (!mounted) return;
    _p.clear();
    setState(() => _busy = false);
    _f.requestFocus();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('输入登录密码'),
    content: SizedBox(
        width: 380,
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(widget.what),
          Text('证书：${widget.vault.of(widget.cert)?.name ?? widget.cert}', style: Theme.of(context).textTheme.bodySmall),
          const SizedBox(height: 12),
          TextField(controller: _p, focusNode: _f, autofocus: true, obscureText: true, enabled: !_busy, enableSuggestions: false, autocorrect: false,
              decoration: InputDecoration(labelText: '密码', errorText: _err), onSubmitted: (_) => _go()),
          const SizedBox(height: 8),
          if (_busy) const LinearProgressIndicator() else Text('只用于这一次签名，不会保存。', style: Theme.of(context).textTheme.bodySmall),
        ])),
    actions: [
      TextButton(onPressed: _busy ? null : () => Navigator.pop(context), child: const Text('取消')),
      FilledButton(onPressed: _busy ? null : _go, child: const Text('登录')),
    ],
  );
}

/// 在服务器上放入公钥并显示连接串的命令，用任何现有方式登录后粘贴执行。只含公钥，可以公开。
String authorizeCommand(String keyFile, String name) {
  final n = name.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '').replaceFirst(RegExp(r'^-+'), '');
  return "f=\$(mktemp -d)/${n.isEmpty ? 'qcc_term' : n}.dsapublic; S=; [ \"\$(id -u)\" = 0 ] || S=sudo; cat >\"\$f\" <<'QCCKEY'\n"
      '${keyFile.trim()}\nQCCKEY\n'
      '\$S qccgw add "\$f" && \$S qccgw info\n';
}

/// 添加已经装好网关的服务器：放入公钥 → 粘贴连接串。
Future<Vps?> askServer(BuildContext c, AppStore store, {required String command, required VoidCallback onExport}) =>
    showDialog<Vps>(context: c, barrierDismissible: false, builder: (_) => _PairDialog(store, command, onExport));

class _PairDialog extends StatefulWidget {
  final AppStore store;
  final String command;
  final VoidCallback onExport;
  const _PairDialog(this.store, this.command, this.onExport);
  @override
  State<_PairDialog> createState() => _PairDialogState();
}

class _PairDialogState extends State<_PairDialog> {
  final _u = TextEditingController(), _n = TextEditingController(), _g = TextEditingController(), _h = TextEditingController();
  String? _err;
  bool _copied = false;
  @override
  void dispose() {
    for (final t in [_u, _n, _g, _h]) {
      t.dispose();
    }
    super.dispose();
  }

  void _ok() {
    try {
      final p = ServerLink.parse(_u.text);
      if (widget.store.servers.any((v) => v.admin == p.admin)) throw const FormatException('这台服务器已经在列表里');
      final host = normalizeHost(_h.text.trim().isEmpty ? p.host : _h.text);
      if (host == null) throw const FormatException('地址无效：填写 IPv4、IPv6 或域名，不带端口');
      final name = _n.text.trim();
      Navigator.pop(context, Vps(name: name.isEmpty ? widget.store.newName() : name, group: _g.text.trim(), host: host, port: p.port, admin: p.admin, node: p.node));
    } on FormatException catch (e) {
      setState(() => _err = e.message);
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('添加已安装的服务器'),
    content: SizedBox(
        width: 520,
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('1. 用你现在的方式（SSH 证书、网页控制台等）登录服务器，粘贴并执行这条命令。它会放入公钥，并显示连接串：'),
          const SizedBox(height: 8),
          Wrap(spacing: 8, runSpacing: 8, children: [
            FilledButton.tonalIcon(
                onPressed: () async {
                  await Clipboard.setData(ClipboardData(text: widget.command));
                  if (mounted) setState(() => _copied = true);
                },
                icon: Icon(_copied ? Icons.check : Icons.copy, size: 18),
                label: Text(_copied ? '已复制，到服务器上粘贴' : '复制授权命令')),
            OutlinedButton(onPressed: widget.onExport, child: const Text('或导出公钥文件…')),
          ]),
          const SizedBox(height: 16),
          const Text('2. 把服务器输出的 qccgw:// 整行粘贴到这里：'),
          const SizedBox(height: 8),
          TextField(controller: _u, minLines: 2, maxLines: 4, style: const TextStyle(fontFamily: 'Menlo', fontFamilyFallback: ['Consolas', 'monospace'], fontSize: 12),
              decoration: InputDecoration(labelText: '连接串 qccgw://…', errorText: _err, border: const OutlineInputBorder())),
          const SizedBox(height: 4),
          TextField(controller: _h, autocorrect: false, enableSuggestions: false, decoration: const InputDecoration(labelText: '连接地址（可选）', helperText: '连接串里是内网 IP，或要改用 IPv6 / 域名时填写')),
          const SizedBox(height: 8),
          Row(children: [
            Expanded(child: TextField(controller: _n, decoration: const InputDecoration(labelText: '名称（可选）'))),
            const SizedBox(width: 16),
            Expanded(child: TextField(controller: _g, decoration: const InputDecoration(labelText: '分组（可选）'))),
          ]),
        ])),
    actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')), FilledButton(onPressed: _ok, child: const Text('下一步'))],
  );
}

/// 编辑名称、分组和地址。地址默认遮住。改地址不影响身份验证：对方必须证明是同一台服务器（adminId），否则拒绝连接。返回是否有改动。
Future<bool> editServer(BuildContext c, Vps v) async => await showDialog<bool>(context: c, builder: (_) => _EditDialog(v)) ?? false;

class _EditDialog extends StatefulWidget {
  final Vps v;
  const _EditDialog(this.v);
  @override
  State<_EditDialog> createState() => _EditDialogState();
}

class _EditDialogState extends State<_EditDialog> {
  late final _n = TextEditingController(text: widget.v.name == widget.v.host ? '' : widget.v.name), _g = TextEditingController(text: widget.v.group);
  late final _h = TextEditingController(text: widget.v.host), _p = TextEditingController(text: '${widget.v.port}');
  bool _show = false;
  String? _err;

  @override
  void dispose() {
    for (final t in [_n, _g, _h, _p]) {
      t.dispose();
    }
    super.dispose();
  }

  void _ok() {
    final h = normalizeHost(_h.text), p = int.tryParse(_p.text.trim()) ?? 0;
    if (h == null) return setState(() => _err = '地址无效：填写 IPv4、IPv6 或域名，不带端口');
    if (p < 1 || p > 65535) return setState(() => _err = '端口无效');
    widget.v
      ..name = _n.text.trim()
      ..group = _g.text.trim()
      ..host = h
      ..port = p;
    Navigator.pop(context, true);
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('编辑服务器'),
    content: SizedBox(
        width: 460,
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Expanded(child: TextField(controller: _n, autofocus: true, decoration: const InputDecoration(labelText: '名称'))),
            const SizedBox(width: 16),
            Expanded(child: TextField(controller: _g, decoration: const InputDecoration(labelText: '分组'))),
          ]),
          const SizedBox(height: 8),
          Row(children: [
            Expanded(
                flex: 3,
                child: TextField(
                    controller: _h, obscureText: !_show, autocorrect: false, enableSuggestions: false,
                    decoration: InputDecoration(
                        labelText: '地址（IPv4 / IPv6 / 域名）',
                        suffixIcon: IconButton(tooltip: _show ? '隐藏' : '显示', icon: Icon(_show ? Icons.visibility_off : Icons.visibility, size: 18), onPressed: () => setState(() => _show = !_show))))),
            const SizedBox(width: 16),
            Expanded(child: TextField(controller: _p, decoration: const InputDecoration(labelText: '端口'))),
          ]),
          const SizedBox(height: 12),
          Text('服务器换了 IP 时在这里修改，不需要重新部署。连接时会核对服务器身份，填错地址也不会连到别的机器。', style: Theme.of(context).textTheme.bodySmall),
          if (_err != null) Padding(padding: const EdgeInsets.only(top: 8), child: Text(_err!, style: TextStyle(color: Theme.of(context).colorScheme.error))),
        ])),
    actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')), FilledButton(onPressed: _ok, child: const Text('保存'))],
  );
}

/// 设置：登录证书、会话时长。
Future<void> showSettings(BuildContext c, AppStore store, Vault vault,
    {required Future<void> Function() onCreate, required void Function(String cert) onPublic, required void Function(String cert) onExport, required Future<void> Function(String cert) onRemove}) =>
    showDialog<void>(
        context: c,
        builder: (c) => ListenableBuilder(
            listenable: Listenable.merge([store, vault]),
            builder: (c, _) => AlertDialog(
              title: const Text('设置'),
              content: SizedBox(
                  width: 520,
                  child: SingleChildScrollView(
                      child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Row(children: [
                          Expanded(child: Text('登录证书（ML-DSA-87）', style: Theme.of(c).textTheme.titleSmall)),
                          TextButton.icon(onPressed: onCreate, icon: const Icon(Icons.add, size: 18), label: const Text('新建或恢复')),
                        ]),
                        if (vault.certs.isEmpty) const Padding(padding: EdgeInsets.symmetric(vertical: 8), child: Text('还没有证书。部署或添加服务器时也会提示创建。')),
                        for (final x in vault.certs)
                          ListTile(
                              contentPadding: EdgeInsets.zero,
                              leading: const Icon(Icons.badge_outlined),
                              title: Text(x.name),
                              subtitle: Text('${x.address}\n${_usedBy(store, x.address)}', style: const TextStyle(fontSize: 12)),
                              isThreeLine: true,
                              trailing: PopupMenuButton<int>(
                                  tooltip: '操作',
                                  onSelected: (a) async {
                                    switch (a) {
                                      case 0:
                                        onPublic(x.address);
                                      case 1:
                                        onExport(x.address);
                                      case 2:
                                        await Clipboard.setData(ClipboardData(text: x.address));
                                      default:
                                        if (await confirm(c, '从本机删除证书 ${x.name}？', '${_usedBy(store, x.address)}。\n\n删除后需要用登录文件或二维码恢复。没有备份就无法再用它登录。', action: '删除', danger: true)) await onRemove(x.address);
                                    }
                                  },
                                  itemBuilder: (_) => const [
                                    PopupMenuItem(value: 0, child: Text('导出公钥文件…')),
                                    PopupMenuItem(value: 1, child: Text('备份登录文件…')),
                                    PopupMenuItem(value: 2, child: Text('复制地址')),
                                    PopupMenuItem(value: 3, child: Text('删除…')),
                                  ])),
                        Text('公钥文件给服务器，可以公开。登录文件是私钥备份，不要给任何人。', style: Theme.of(c).textTheme.bodySmall),
                        const SizedBox(height: 16),
                        Row(children: [
                          const Expanded(child: Text('会话时长（到期后重新输入密码；服务器可以设得更短）')),
                          const SizedBox(width: 12),
                          DropdownButton<int>(
                              value: store.ttlMinutes,
                              items: [for (final t in AppStore.ttlChoices) DropdownMenuItem(value: t, child: Text(t < 60 ? '$t 分钟' : '${t ~/ 60} 小时'))],
                              onChanged: (v) {
                                store.ttlMinutes = v!;
                                store.save();
                              }),
                        ]),
                      ]))),
              actions: [FilledButton(onPressed: () => Navigator.pop(c), child: const Text('完成'))],
            )));

String _usedBy(AppStore store, String cert) {
  final l = [for (final v in store.servers) if (v.cert == cert) v.title];
  return l.isEmpty ? '没有服务器使用' : '用于：${l.join('、')}';
}