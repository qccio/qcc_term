import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../i18n/i18n.dart';
import '../model/store.dart';
import '../net/client.dart';
import '../net/deploy.dart';
import '../net/qssl.dart';
import '../net/release.dart';
import 'dialogs.dart';

/// 部署新 VPS：用 root 密码通过 SSH 安装网关。成功返回可登录的 VPS。
Future<Vps?> showDeploy(BuildContext c, {required String keyFile, required String keyName, required String cert, required String defaultName}) =>
    showDialog<Vps>(context: c, barrierDismissible: false, builder: (_) => _DeployDialog(keyFile, keyName, cert, defaultName));

class _DeployDialog extends StatefulWidget {
  final String keyFile, keyName, cert, defaultName;
  const _DeployDialog(this.keyFile, this.keyName, this.cert, this.defaultName);
  @override
  State<_DeployDialog> createState() => _DeployDialogState();
}

class _DeployDialogState extends State<_DeployDialog> {
  final _host = TextEditingController(), _ssh = TextEditingController(text: '22'), _pw = TextEditingController(), _port = TextEditingController(text: '9443');
  final _name = TextEditingController(), _group = TextEditingController(), _scroll = ScrollController();
  final List<String> _log = [];
  File? _file;
  String _note = '';
  bool _busy = false;
  double? _up;
  String? _err;

  @override
  void dispose() {
    _pw.clear();
    for (final t in [_host, _ssh, _pw, _port, _name, _group]) {
      t.dispose();
    }
    _scroll.dispose();
    super.dispose();
  }

  void _line(String l) {
    if (!mounted) return;
    setState(() => _log.add(l));
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scroll.hasClients) _scroll.jumpTo(_scroll.position.maxScrollExtent);
    });
  }

  /// 选择安装包。同时选中它的 .sig 就核对发布签名；没有签名的只能是自己编译的，需要确认。
  Future<void> _pick() async {
    final fs = await openFiles(acceptedTypeGroups: [XTypeGroup(label: tr('安装包（可同时选中 .sig）'))]);
    if (fs.isEmpty || !mounted) return;
    final pkg = fs.where((f) => !f.name.endsWith('.sig')).firstOrNull, sig = fs.where((f) => f.name.endsWith('.sig')).firstOrNull;
    if (pkg == null) return setState(() => _err = tr('请选择 .tar.gz 安装包'));
    try {
      if (sig != null) {
        final i = ReleaseInfo.verify(await sig.readAsString());
        if (await fileSha256(File(pkg.path)) != i.sha256) throw GwError(GwError.badMessage, tr('安装包内容与签名不符'));
        _note = tr('{0}  版本 {1}，签名有效', [pkg.name, i.version]);
      } else {
        if (!await confirm(context, tr('安装包没有签名'), tr('只有自己编译的安装包才可以继续。安装包会以 root 权限在服务器上运行。'), action: tr('是我自己编译的'))) return;
        _note = tr('{0}  未签名', [pkg.name]);
      }
      _file = File(pkg.path);
      _err = null;
    } on GwError catch (e) {
      _file = null;
      _err = e.message;
    }
    if (mounted) setState(() {});
  }

  Future<void> _go() async {
    final host = normalizeHost(_host.text) ?? '', ssh = int.tryParse(_ssh.text.trim()) ?? 0, port = int.tryParse(_port.text.trim()) ?? 0;
    final e = host.isEmpty ? tr('请输入服务器地址：IPv4、IPv6 或域名') : ssh < 1 || ssh > 65535 || port < 1 || port > 65535 ? tr('端口无效') : _pw.text.isEmpty ? tr('请输入 root 密码') : null;
    if (e != null) return setState(() => _err = e);
    if (_file == null && releaseAddress.isEmpty && !await confirm(context, tr('从 GitHub 安装'), tr('服务器会从 {0} 下载最新版。\n\n测试阶段的安装包还没有发布签名，只核对哈希，等于信任这个 GitHub 账号。', [releaseUrl]), action: tr('继续'))) return;
    setState(() {
      _busy = true;
      _err = null;
      _log.clear();
    });
    try {
      final p = await SshDeployer.run(
          host: host, sshPort: ssh, password: _pw.text, keyFile: widget.keyFile, keyName: widget.keyName, port: port, package: _file, log: _line,
          progress: (n, t) {
            final v = n / t;
            if (mounted && (v == 1 || v - (_up ?? 0) > 0.01)) setState(() => _up = v);
          },
          trust: (type, fp) async =>
              mounted &&
              await confirm(context, tr('核对服务器指纹'), tr('{0}\n{1}\n{2}\n\n如果服务商面板或网页控制台能看到主机指纹，请核对是否一致。不一致说明有人在中间拦截，不要继续。', [host, type, fp]), action: tr('信任并继续')));
      _pw.clear();
      if (mounted) Navigator.pop(context, Vps(name: _name.text.trim().isEmpty ? widget.defaultName : _name.text.trim(), group: _group.text.trim(), host: host, port: p.port, admin: p.admin, node: p.node, cert: widget.cert));
      return;
    } on GwError catch (x) {
      _err = x.message;
    } catch (x) {
      _err = '$x';
    }
    if (mounted) setState(() => (_busy = false, _up = null));
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    Widget f(TextEditingController t, String label, {bool hide = false, bool first = false}) =>
        TextField(controller: t, enabled: !_busy, autofocus: first, obscureText: hide, autocorrect: false, enableSuggestions: false, decoration: InputDecoration(labelText: label));
    return AlertDialog(
        title: Text(tr('部署新 VPS')),
        content: SizedBox(
            width: 560,
            child: SingleChildScrollView(
                child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(tr('第一次用服务器的 root 密码通过 SSH 安装网关，之后只用 Qcc_term 登录。')),
              Row(children: [Expanded(flex: 3, child: f(_host, tr('服务器地址（IPv4 / IPv6 / 域名）'), first: true)), const SizedBox(width: 12), Expanded(child: f(_ssh, tr('SSH 端口'))), const SizedBox(width: 12), Expanded(child: f(_port, tr('网关端口')))]),
              f(_pw, tr('root 密码（只用于这一次，不保存）'), hide: true),
              Row(children: [Expanded(child: f(_name, tr('名称（可选）'))), const SizedBox(width: 12), Expanded(child: f(_group, tr('分组（可选）')))]),
              const SizedBox(height: 12),
              Row(children: [
                OutlinedButton(onPressed: _busy ? null : _pick, child: Text(tr('选择安装包…'))),
                const SizedBox(width: 12),
                Expanded(child: Text(_file == null ? tr('不选则从 GitHub 安装最新版') : _note, overflow: TextOverflow.ellipsis)),
              ]),
              if (_log.isNotEmpty)
                Container(
                    margin: const EdgeInsets.only(top: 12),
                    height: 180,
                    width: double.infinity,
                    color: cs.surfaceContainerLowest,
                    padding: const EdgeInsets.all(8),
                    child: SingleChildScrollView(controller: _scroll, child: SelectableText(_log.join('\n'), style: const TextStyle(fontFamily: 'Menlo', fontFamilyFallback: ['Consolas', 'monospace'], fontSize: 12)))),
              if (_busy) Padding(padding: const EdgeInsets.only(top: 8), child: LinearProgressIndicator(value: _up == null || _up == 1 ? null : _up)),
              if (_err != null) Padding(padding: const EdgeInsets.only(top: 12), child: SelectableText(_err!, style: TextStyle(color: cs.error))),
            ]))),
        actions: [
          TextButton(onPressed: _busy ? null : () => Navigator.pop(context), child: Text(tr('取消'))),
          FilledButton(onPressed: _busy ? null : _go, child: Text(tr('开始部署'))),
        ]);
  }
}

/// 显示新密码，要求先保存再更换。返回要设置的密码；取消返回 null。
Future<String?> askNewRootPassword(BuildContext c, String name) {
  final p = newPassword();
  var saved = false;
  return showDialog<String>(
      context: c,
      barrierDismissible: false,
      builder: (c) => StatefulBuilder(
          builder: (c, set) => AlertDialog(
                title: Text(tr('更换 {0} 的 root 密码', [name])),
                content: SizedBox(
                    width: 460,
                    child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Text(tr('原密码经过 SSH 传输，流量可能被录下，将来被破解。现在通过 QCC-SSL 换成新的随机密码，旧密码立即失效。')),
                      const SizedBox(height: 12),
                      Row(children: [
                        Expanded(child: SelectableText(p, style: const TextStyle(fontFamily: 'Menlo', fontFamilyFallback: ['Consolas', 'monospace'], fontSize: 16))),
                        IconButton(tooltip: tr('复制'), icon: const Icon(Icons.copy, size: 18), onPressed: () => Clipboard.setData(ClipboardData(text: p))),
                      ]),
                      const SizedBox(height: 8),
                      Text(tr('平时用不到它。网关出故障时，需要用它从服务商的网页控制台登录。Qcc_term 不保存它。')),
                      CheckboxListTile(contentPadding: EdgeInsets.zero, controlAffinity: ListTileControlAffinity.leading, value: saved, onChanged: (v) => set(() => saved = v ?? false), title: Text(tr('我已经保存了新密码'))),
                    ])),
                actions: [
                  TextButton(onPressed: () => Navigator.pop(c), child: Text(tr('暂不更换'))),
                  FilledButton(onPressed: saved ? () => Navigator.pop(c, p) : null, child: Text(tr('更换'))),
                ],
              )));
}
