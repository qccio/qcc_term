import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qcc_core/qcc_core.dart';

import '../i18n/i18n.dart';
import '../model/store.dart';
import '../model/vault.dart';
import '../net/client.dart';
import 'cert_list.dart';
import 'relay.dart';

void toast(BuildContext c, String m) {
  if (c.mounted) ScaffoldMessenger.of(c).showSnackBar(SnackBar(content: Text(m), duration: const Duration(seconds: 5)));
}

Future<bool> confirm(BuildContext c, String title, String body, {String? action, bool danger = false}) async =>
    await showDialog<bool>(
        context: c,
        builder: (c) => AlertDialog(
              title: Text(title),
              content: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 480), child: SelectableText(body)),
              actions: [
                TextButton(onPressed: () => Navigator.pop(c, false), child: Text(tr('取消'))),
                FilledButton(
                    style: danger ? FilledButton.styleFrom(backgroundColor: Theme.of(c).colorScheme.error, foregroundColor: Theme.of(c).colorScheme.onError) : null,
                    onPressed: () => Navigator.pop(c, true),
                    child: Text(action ?? tr('确定'))),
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
        actions: [TextButton(onPressed: () => Navigator.pop(context), child: Text(tr('取消'))), FilledButton(onPressed: _ok, child: Text(tr('确定')))],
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
      _err = tr('密码不正确');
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
        title: Text(tr('输入登录密码')),
        content: SizedBox(
            width: 380,
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(widget.what),
              Text(tr('证书：{0}', [widget.vault.of(widget.cert)?.name ?? widget.cert]), style: Theme.of(context).textTheme.bodySmall),
              const SizedBox(height: 12),
              TextField(controller: _p, focusNode: _f, autofocus: true, obscureText: true, enabled: !_busy, enableSuggestions: false, autocorrect: false,
                  decoration: InputDecoration(labelText: tr('密码'), errorText: _err), onSubmitted: (_) => _go()),
              const SizedBox(height: 8),
              if (_busy) const LinearProgressIndicator() else Text(tr('只用于这一次签名，不会保存。'), style: Theme.of(context).textTheme.bodySmall),
            ])),
        actions: [
          TextButton(onPressed: _busy ? null : () => Navigator.pop(context), child: Text(tr('取消'))),
          FilledButton(onPressed: _busy ? null : _go, child: Text(tr('登录'))),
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
  final _r = RelayChoice('');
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
      if (widget.store.servers.any((v) => v.admin == p.admin)) throw FormatException(tr('这台服务器已经在列表里'));
      final host = normalizeHost(_h.text.trim().isEmpty ? p.host : _h.text);
      if (host == null) throw FormatException(tr('地址无效：填写 IPv4、IPv6 或域名，不带端口'));
      final name = _n.text.trim();
      Navigator.pop(context, Vps(name: name.isEmpty ? widget.store.newName() : name, group: _g.text.trim(), host: host, port: p.port, admin: p.admin, node: p.node, relay: _r.checked(widget.store)));
    } on FormatException catch (e) {
      setState(() => _err = e.message);
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        title: Text(tr('添加已安装的服务器')),
        content: SizedBox(
            width: 520,
            child: SingleChildScrollView(child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(tr('1. 用你现在的方式（SSH 证书、网页控制台等）登录服务器，粘贴并执行这条命令。它会放入公钥，并显示连接串：')),
              const SizedBox(height: 8),
              Wrap(spacing: 8, runSpacing: 8, children: [
                FilledButton.tonalIcon(
                    onPressed: () async {
                      await Clipboard.setData(ClipboardData(text: widget.command));
                      if (mounted) setState(() => _copied = true);
                    },
                    icon: Icon(_copied ? Icons.check : Icons.copy, size: 18),
                    label: Text(_copied ? tr('已复制，到服务器上粘贴') : tr('复制授权命令'))),
                OutlinedButton(onPressed: widget.onExport, child: Text(tr('或导出公钥文件…'))),
              ]),
              const SizedBox(height: 16),
              Text(tr('2. 把服务器输出的 qccgw:// 整行粘贴到这里：')),
              const SizedBox(height: 8),
              TextField(controller: _u, minLines: 2, maxLines: 4, style: const TextStyle(fontFamily: 'Menlo', fontFamilyFallback: ['Consolas', 'monospace'], fontSize: 12),
                  decoration: InputDecoration(labelText: tr('连接串 qccgw://…'), errorText: _err, border: const OutlineInputBorder())),
              const SizedBox(height: 4),
              TextField(controller: _h, autocorrect: false, enableSuggestions: false, decoration: InputDecoration(labelText: tr('连接地址（可选）'), helperText: tr('连接串里是内网 IP，或要改用 IPv6 / 域名时填写'))),
              const SizedBox(height: 8),
              Row(children: [
                Expanded(child: TextField(controller: _n, decoration: InputDecoration(labelText: tr('名称（可选）')))),
                const SizedBox(width: 16),
                Expanded(child: TextField(controller: _g, decoration: InputDecoration(labelText: tr('分组（可选）')))),
              ]),
              const SizedBox(height: 8),
              RelayField(widget.store, _r, self: ''),
            ]))),
        actions: [TextButton(onPressed: () => Navigator.pop(context), child: Text(tr('取消'))), FilledButton(onPressed: _ok, child: Text(tr('下一步')))],
      );
}

/// 编辑名称、分组和地址。地址默认遮住。改地址不影响身份验证：对方必须证明是同一台服务器（adminId），否则拒绝连接。返回是否有改动。
Future<bool> editServer(BuildContext c, AppStore store, Vps v) async => await showDialog<bool>(context: c, builder: (_) => _EditDialog(store, v)) ?? false;

class _EditDialog extends StatefulWidget {
  final AppStore store;
  final Vps v;
  const _EditDialog(this.store, this.v);
  @override
  State<_EditDialog> createState() => _EditDialogState();
}

class _EditDialogState extends State<_EditDialog> {
  late final _n = TextEditingController(text: widget.v.name == widget.v.host ? '' : widget.v.name), _g = TextEditingController(text: widget.v.group);
  late final _h = TextEditingController(text: widget.v.host), _p = TextEditingController(text: '${widget.v.port}');
  late final _r = RelayChoice(widget.v.relay);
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
    if (h == null) return setState(() => _err = tr('地址无效：填写 IPv4、IPv6 或域名，不带端口'));
    if (p < 1 || p > 65535) return setState(() => _err = tr('端口无效'));
    final String relay;
    try {
      relay = _r.checked(widget.store);
    } on FormatException catch (e) {
      return setState(() => _err = e.message);
    }
    widget.v
      ..relay = relay
      ..name = _n.text.trim()
      ..group = _g.text.trim()
      ..host = h
      ..port = p;
    Navigator.pop(context, true);
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        title: Text(tr('编辑服务器')),
        content: SizedBox(
            width: 460,
            child: SingleChildScrollView(child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                Expanded(child: TextField(controller: _n, autofocus: true, decoration: InputDecoration(labelText: tr('名称')))),
                const SizedBox(width: 16),
                Expanded(child: TextField(controller: _g, decoration: InputDecoration(labelText: tr('分组')))),
              ]),
              const SizedBox(height: 8),
              Row(children: [
                Expanded(
                    flex: 3,
                    child: TextField(
                        controller: _h, obscureText: !_show, autocorrect: false, enableSuggestions: false,
                        decoration: InputDecoration(
                            labelText: tr('地址（IPv4 / IPv6 / 域名）'),
                            suffixIcon: IconButton(tooltip: _show ? tr('隐藏') : tr('显示'), icon: Icon(_show ? Icons.visibility_off : Icons.visibility, size: 18), onPressed: () => setState(() => _show = !_show))))),
                const SizedBox(width: 16),
                Expanded(child: TextField(controller: _p, decoration: InputDecoration(labelText: tr('端口')))),
              ]),
              const SizedBox(height: 12),
              RelayField(widget.store, _r, self: widget.v.admin),
              const SizedBox(height: 12),
              Text(tr('服务器换了 IP 时在这里修改，不需要重新部署。连接时会核对服务器身份，填错地址也不会连到别的机器。'), style: Theme.of(context).textTheme.bodySmall),
              if (_err != null) Padding(padding: const EdgeInsets.only(top: 8), child: Text(_err!, style: TextStyle(color: Theme.of(context).colorScheme.error))),
            ]))),
        actions: [TextButton(onPressed: () => Navigator.pop(context), child: Text(tr('取消'))), FilledButton(onPressed: _ok, child: Text(tr('保存')))],
      );
}

/// 证书的用途：部署新 VPS、添加已安装的服务器、换到已有的服务器
enum CertUse { deploy, add, change }

/// 点一张证书后选择怎么用。取消返回 null。
Future<(CertUse, Vps?)?> chooseCertUse(BuildContext context, AppStore store, Cert x) async {
  final others = [for (final v in store.servers) if (v.cert != x.address) v]..sort((a, b) => compareNames(a.title, b.title));
  final a = await showDialog<CertUse>(
      context: context,
      builder: (c) {
        Widget item(CertUse u, IconData icon, String title, String sub) =>
            ListTile(leading: Icon(icon), title: Text(title), subtitle: Text(sub), onTap: () => Navigator.pop(c, u));
        return AlertDialog(
            title: Text(tr('使用证书 {0}', [x.name])),
            contentPadding: const EdgeInsets.fromLTRB(8, 12, 8, 0),
            content: SizedBox(
                width: 460,
                child: SingleChildScrollView(child: Column(mainAxisSize: MainAxisSize.min, children: [
                  item(CertUse.deploy, Icons.rocket_launch_outlined, tr('部署新 VPS（root 密码）…'), tr('服务器还没有安装 Qcc_Gateway')),
                  item(CertUse.add, Icons.add_link, tr('添加已安装的服务器…'), tr('服务器已经安装 Qcc_Gateway')),
                  if (others.isNotEmpty) item(CertUse.change, Icons.swap_horiz, tr('用于列表里的服务器…'), tr('替换那台服务器现在的登录证书')),
                ]))),
            actions: [TextButton(onPressed: () => Navigator.pop(c), child: Text(tr('取消')))]);
      });
  if (a == null || !context.mounted) return null;
  if (a != CertUse.change) return (a, null);
  final v = await showDialog<Vps>(
      context: context,
      builder: (c) => AlertDialog(
          title: Text(tr('哪台服务器使用证书 {0}', [x.name])),
          contentPadding: const EdgeInsets.fromLTRB(8, 12, 8, 0),
          content: SizedBox(
              width: 460,
              height: (others.length * 56.0).clamp(56.0, MediaQuery.sizeOf(c).height * .6),
              child: ListView.builder(
                  itemExtent: 56,
                  itemCount: others.length,
                  itemBuilder: (_, i) => ListTile(
                      dense: true,
                      leading: const Icon(Icons.dns_outlined, size: 20),
                      title: Text(others[i].title, maxLines: 1, overflow: TextOverflow.ellipsis),
                      subtitle: Text(others[i].group, maxLines: 1, overflow: TextOverflow.ellipsis),
                      onTap: () => Navigator.pop(c, others[i])))),
          actions: [TextButton(onPressed: () => Navigator.pop(c), child: Text(tr('取消')))]));
  return v == null ? null : (a, v);
}

/// 设置：登录证书、会话时长。点一张证书可以直接用它（关闭设置后进入对应流程）。
Future<void> showSettings(BuildContext c, AppStore store, Vault vault,
        {required void Function(String cert, CertUse use, Vps? v) onUse, required Future<void> Function() onCreate, required void Function(String cert) onPublic, required void Function(String cert) onExport, required Future<void> Function(String cert) onRemove}) =>
    showDialog<void>(
        context: c,
        builder: (c) => ListenableBuilder(
            listenable: Listenable.merge([store, vault]),
            builder: (c, _) => AlertDialog(
                  title: Text(tr('设置')),
                  content: SizedBox(
                      width: 720,
                      child: SingleChildScrollView(
                          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Row(children: [
                          Expanded(child: Text(tr('会话时长（到期后重新输入密码；服务器可以设得更短）'))),
                          const SizedBox(width: 12),
                          DropdownButton<int>(
                              value: store.ttlMinutes,
                              items: [for (final t in AppStore.ttlChoices) DropdownMenuItem(value: t, child: Text(t < 60 ? tr('{0} 分钟', [t]) : tr('{0} 小时', [t ~/ 60])))],
                              onChanged: (v) {
                                store.ttlMinutes = v!;
                                store.save();
                              }),
                        ]),
                        const SizedBox(height: 8),
                        Row(children: [
                          Expanded(child: Text(tr('界面语言'))),
                          const SizedBox(width: 12),
                          DropdownButton<String>(
                              value: I18n.instance.chosen,
                              items: [DropdownMenuItem(value: '', child: Text(tr('跟随系统'))), for (final x in I18n.instance.available) DropdownMenuItem(value: x, child: Text(I18n.names[x]!))],
                              onChanged: (v) async {
                                await I18n.instance.set(v!);
                                store.language = v;
                                await store.save();
                              }),
                        ]),
                        const SizedBox(height: 16),
                        Row(children: [
                          Expanded(child: Text(tr('登录证书（ML-DSA-87）'), style: Theme.of(c).textTheme.titleSmall)),
                          TextButton.icon(onPressed: onCreate, icon: const Icon(Icons.add, size: 18), label: Text(tr('新建或恢复'))),
                        ]),
                        if (vault.certs.isEmpty) Padding(padding: EdgeInsets.symmetric(vertical: 8), child: Text(tr('还没有证书。部署或添加服务器时也会提示创建。'))),
                        if (vault.certs.isNotEmpty)
                          SizedBox(
                              height: CertList.heightFor(vault.certs.length, 720, MediaQuery.sizeOf(c).height - 420),
                              child: CertList(
                                  vault: vault,
                                  store: store,
                                  onPick: (x) async {
                                    final u = await chooseCertUse(c, store, x);
                                    if (u == null || !c.mounted) return;
                                    Navigator.pop(c);
                                    onUse(x.address, u.$1, u.$2);
                                  },
                                  trailing: (x) => PopupMenuButton<int>(
                                  tooltip: tr('操作'),
                                  onSelected: (a) async {
                                    switch (a) {
                                      case 0:
                                        onPublic(x.address);
                                      case 1:
                                        onExport(x.address);
                                      case 2:
                                        await Clipboard.setData(ClipboardData(text: x.address));
                                      default:
                                        if (await confirm(c, tr('从本机删除证书 {0}？', [x.name]), tr('{0}。\n\n删除后需要用登录文件或二维码恢复。没有备份就无法再用它登录。', [_usedBy(store, x.address)]), action: tr('删除'), danger: true)) await onRemove(x.address);
                                    }
                                  },
                                  itemBuilder: (_) => [
                                        PopupMenuItem(value: 0, child: Text(tr('导出公钥文件…'))),
                                        PopupMenuItem(value: 1, child: Text(tr('备份登录文件…'))),
                                        PopupMenuItem(value: 2, child: Text(tr('复制地址'))),
                                        PopupMenuItem(value: 3, child: Text(tr('删除…'))),
                                      ]))),
                        const SizedBox(height: 8),
                        Text(tr('点一张证书即可使用它。公钥文件给服务器，可以公开。登录文件是私钥备份，不要给任何人。'), style: Theme.of(c).textTheme.bodySmall),
                      ]))),
                  actions: [FilledButton(onPressed: () => Navigator.pop(c), child: Text(tr('完成')))],
                )));

String _usedBy(AppStore store, String cert) {
  final l = [for (final v in store.servers) if (v.cert == cert) v.title];
  return l.isEmpty ? tr('没有服务器使用') : tr('用于：{0}', [l.join(listSep)]);
}
