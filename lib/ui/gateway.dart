import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qcc_core/qcc_core.dart';

import '../model/session.dart';
import '../model/vault.dart';
import '../net/bridge.dart';
import '../net/conn.dart';
import '../net/manage.dart';
import '../net/qssl.dart';
import '../net/release.dart';
import '../net/update.dart';
import 'dialogs.dart';

/// 网关设置：概览（含升级）、端口映射、邮件通报、安全记录。[onSsh] 打开 SSH 开关流程；[onLogin] 重新登录；[bridges] 由主页保存，离开本页后继续工作。
class GatewayPage extends StatefulWidget {
  final VpsSession session;
  final Vault vault;
  final Future<void> Function() onSsh;
  final Future<bool> Function() onLogin;
  final Map<String, LocalBridge> bridges;
  const GatewayPage({super.key, required this.session, required this.vault, required this.onSsh, required this.onLogin, required this.bridges});
  @override
  State<GatewayPage> createState() => _GatewayPageState();
}

class _GatewayPageState extends State<GatewayPage> {
  static const _tabs = [(Icons.dashboard_outlined, '概览', 'overview'), (Icons.swap_horiz, '端口映射', 'maps'), (Icons.mail_outline, '邮件通报', 'mail'), (Icons.history, '安全记录', 'events')];
  int _i = 0, _req = 0;
  Map<String, dynamic>? _data;
  String? _err, _latest;
  bool _busy = false;

  // 邮件表单
  final _to = TextEditingController(), _name = TextEditingController(), _code = TextEditingController(), _pw = TextEditingController();
  String _zone = '';
  bool _auth = false; // 正在填写授权码

  VpsSession get _s => widget.session;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    for (final t in [_to, _name, _code, _pw]) {
      t.dispose();
    }
    super.dispose();
  }

  GatewayManage _m() {
    final c = _s.fileConn;
    if (c == null || !_s.online) throw GwError(0, '服务器没有连接，请返回重新登录');
    return GatewayManage(c, _s.vps.admin);
  }

  Future<void> _load() async {
    final r = ++_req, i = _i;
    setState(() {
      _data = null;
      _err = null;
    });
    try {
      final d = await _m().read(_tabs[i].$3);
      if (i == 0) _latest = await GatewayUpdate.latest();
      if (!mounted || r != _req) return;
      if (i == 2) {
        _to.text = '${d['to'] ?? ''}';
        _name.text = '${d['name'] ?? _s.vps.title}';
        _zone = d['on'] == true ? '${d['zone']}' : _deviceZone();
        _auth = d['on'] != true;
      }
      setState(() => _data = d);
    } catch (e) {
      if (mounted && r == _req) setState(() => _err = e is GwError ? e.message : '$e');
    }
  }

  void _go(int i) {
    _code.clear();
    _pw.clear();
    _i = i;
    _load();
  }

  static String _offset(int minutes) {
    final a = minutes.abs();
    return minutes == 0 ? 'UTC' : 'UTC${minutes < 0 ? '-' : '+'}${'${a ~/ 60}'.padLeft(2, '0')}:${'${a % 60}'.padLeft(2, '0')}';
  }

  static String _deviceZone() => _offset(DateTime.now().timeZoneOffset.inMinutes);
  static final _zones = [for (final h in [for (var i = -12; i <= 14; i++) i * 60, -210, 210, 270, 330, 345, 390, 570]..sort()) _offset(h)];

  /// 修改设置：每次都输入证书密码。成功返回 true。
  Future<bool> _change(String op, Map<String, Object?> args, String what) async {
    final k = await askUnlock(context, widget.vault, _s.vps.cert, what);
    if (k == null || !mounted) return false;
    setState(() => _busy = true);
    final sk = k.secretKeyCopy;
    try {
      final msg = await _m().change(op, args, GwIdentity(k.address, QccMLDSA87.hexToBytes(k.publicKeyHex), (m) => QccMLDSA87.signSync(sk, m)));
      if (mounted) toast(context, msg);
      return true;
    } catch (e) {
      if (mounted) await confirm(context, '没有成功', e is GwError ? e.message : '$e', action: '知道了');
      return false;
    } finally {
      sk.fillRange(0, sk.length, 0);
      k.wipe();
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme, d = _data;
    return Scaffold(
        appBar: AppBar(title: Text('网关设置 · ${_s.vps.title}'), actions: [IconButton(tooltip: '刷新', icon: const Icon(Icons.refresh), onPressed: _busy ? null : _load), const SizedBox(width: 8)]),
        body: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          NavigationRail(
              selectedIndex: _i,
              labelType: NavigationRailLabelType.all,
              onDestinationSelected: _busy ? null : _go,
              destinations: [for (final t in _tabs) NavigationRailDestination(icon: Icon(t.$1), label: Text(t.$2))]),
          VerticalDivider(width: 1, color: cs.outlineVariant),
          Expanded(
              child: _err != null
                  ? Center(
                      child: Column(mainAxisSize: MainAxisSize.min, children: [
                      Text(_err!, style: TextStyle(color: cs.error)),
                      const SizedBox(height: 12),
                      Wrap(spacing: 12, children: [
                        OutlinedButton(onPressed: _load, child: const Text('重试')),
                        if (_err!.contains('版本较旧')) FilledButton(onPressed: () => _upgrade(null), child: const Text('升级网关…')),
                      ]),
                    ]))
                  : d == null
                      ? const Center(child: CircularProgressIndicator())
                      : SingleChildScrollView(
                          padding: const EdgeInsets.all(20),
                          child: Align(
                              alignment: Alignment.topLeft,
                              child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 760), child: switch (_i) { 0 => _overview(cs, d), 1 => _maps(cs, d), 2 => _mail(cs, d), _ => _events(cs, d) })))),
        ]));
  }

  // ═══ 概览 ═════════════════════════════════════════════════════

  Widget _overview(ColorScheme cs, Map<String, dynamic> d) {
    final f = findings(d), worst = f.isEmpty ? Level.ok : f.first.level, ports = [for (final p in d['ports'] as List) p as Map<String, dynamic>];
    num n(String k) => d[k] as num? ?? 0;
    final up = Duration(seconds: n('upSeconds').toInt());
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Card(
          child: ListTile(
              leading: _icon(cs, worst, 32),
              title: Text(switch (worst) { Level.ok => '这台服务器状态良好', Level.warn => '有几项建议处理', Level.bad => '有问题需要处理' }, style: Theme.of(context).textTheme.titleMedium),
              subtitle: Text('网关 ${d['version']} · ${d['os']} · 已运行 ${up.inDays > 0 ? '${up.inDays} 天' : '${up.inHours} 小时 ${up.inMinutes % 60} 分'}'))),
      if (_latest != null && GatewayUpdate.newer(_latest!, '${d['version']}'))
        Card(
            color: cs.primaryContainer,
            child: ListTile(
                leading: const Icon(Icons.system_update_alt),
                title: Text('网关有新版本 $_latest'),
                subtitle: const Text('升级时连接会断开几秒。密钥、公钥和设置都保留；新版本不正常会自动退回。'),
                trailing: FilledButton(onPressed: _busy ? null : () => _upgrade('${d['version']}'), child: const Text('升级')))),
      const SizedBox(height: 8),
      Card(
          child: Column(children: [
        for (final x in f)
          ListTile(
              leading: _icon(cs, x.level, 22),
              title: Text(x.title),
              subtitle: x.detail.isEmpty ? null : Text(x.detail),
              trailing: switch (x.fix) {
                'mail' => FilledButton.tonal(onPressed: () => _go(2), child: const Text('去设置')),
                'ssh' => FilledButton.tonal(
                    onPressed: () async {
                      await widget.onSsh();
                      if (mounted) _load();
                    },
                    child: const Text('处理')),
                _ => null
              }),
      ])),
      const SizedBox(height: 16),
      Wrap(spacing: 12, runSpacing: 12, children: [
        _meter(cs, 'CPU', '${n('cpu')}%', n('cpu') / 100, '${d['cores']} 核'),
        _meter(cs, '内存', '可用 ${sizeMb(n('memFreeMb'))}', n('memTotalMb') > 0 ? 1 - n('memFreeMb') / n('memTotalMb') : 0, '共 ${sizeMb(n('memTotalMb'))}'),
        _meter(cs, '磁盘', '剩余 ${sizeMb(n('diskFreeMb'))}', n('diskTotalMb') > 0 ? 1 - n('diskFreeMb') / n('diskTotalMb') : 0, '共 ${sizeMb(n('diskTotalMb'))}'),
      ]),
      const SizedBox(height: 20),
      Text('正在开放的端口', style: Theme.of(context).textTheme.titleSmall),
      const SizedBox(height: 4),
      for (final (scope, title) in const [('public', '可能从外网访问'), ('lan', '只在内网'), ('local', '只在本机，外面访问不到')])
        if (ports.any((p) => p['scope'] == scope)) ...[
          Padding(padding: const EdgeInsets.only(top: 12, bottom: 4), child: Text(title, style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant))),
          for (final p in ports)
            if (p['scope'] == scope)
              Padding(
                  padding: const EdgeInsets.symmetric(vertical: 3),
                  child: Row(children: [
                    SizedBox(width: 90, child: Text('${p['proto']} ${p['port']}', style: const TextStyle(fontWeight: FontWeight.w600))),
                    Expanded(
                        child: Text(
                            p['gateway'] == true && p['port'] == d['port'] ? 'Qcc_Gateway（Qcc_term 的入口，不要关闭）' : isGateway(p) ? 'Qcc_Gateway 端口映射' : [if ('${p['unit']}'.isNotEmpty) p['unit'], if ('${p['program']}'.isNotEmpty) p['program']].join('  ').ifEmpty('未知程序'),
                            overflow: TextOverflow.ellipsis)),
                  ])),
        ],
      const SizedBox(height: 12),
      Text('服务商后台的防火墙和路由器在这里看不到，所以写的是“可能”。', style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
    ]);
  }

  Widget _icon(ColorScheme cs, Level l, double size) => switch (l) {
        Level.ok => Icon(Icons.check_circle_outline, color: Colors.greenAccent, size: size),
        Level.warn => Icon(Icons.info_outline, color: Colors.amber, size: size),
        Level.bad => Icon(Icons.error_outline, color: cs.error, size: size),
      };

  Widget _meter(ColorScheme cs, String name, String value, double used, String total) => SizedBox(
      width: 230,
      child: Card(
          child: Padding(
              padding: const EdgeInsets.all(14),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Row(children: [Expanded(child: Text(name, style: TextStyle(color: cs.onSurfaceVariant))), Text(total, style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant))]),
                Padding(padding: const EdgeInsets.symmetric(vertical: 6), child: Text(value, style: Theme.of(context).textTheme.titleMedium)),
                LinearProgressIndicator(value: used.clamp(0, 1).toDouble(), color: used > .9 ? cs.error : used > .8 ? Colors.amber : cs.primary),
              ]))));

  // ═══ 升级 ═════════════════════════════════════════════════════

  Future<void> _upgrade(String? from) async {
    final to = _latest ?? await GatewayUpdate.latest(force: true);
    if (!mounted) return;
    if (to == null) return toast(context, '连不上 GitHub，查不到最新版本');
    if (!await confirm(context, '升级网关到 $to', '${from == null ? '' : '当前版本 $from。'}服务器会从 GitHub 下载新版本并核对文件，然后重启网关。\n\n· 打开的终端会断开，正在运行的命令会中断；用 nohup 或系统服务运行的程序不受影响\n· 完成后需要重新登录一次${releaseAddress.isEmpty ? '\n· 目前是测试阶段：安装包还没有发布者签名，安全性依赖 GitHub 账号' : ''}', action: '开始升级')) return;
    if (!mounted) return;
    final log = ValueNotifier<String>('正在开始…');
    unawaited(showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (_) => PopScope(
            canPop: false,
            child: AlertDialog(
                title: Text('正在升级到 $to'),
                content: SizedBox(
                    width: 460,
                    child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
                      const LinearProgressIndicator(),
                      const SizedBox(height: 14),
                      ValueListenableBuilder(valueListenable: log, builder: (_, v, _) => Text(v, style: const TextStyle(fontFamily: 'monospace', fontSize: 12))),
                    ]))))));
    String? fail;
    var cut = false;
    try {
      final c = _s.fileConn;
      if (c == null) throw GwError(0, '服务器没有连接');
      await GatewayUpdate.start(c, to);
      final end = DateTime.now().add(const Duration(minutes: 10));
      while (true) {
        await Future<void>.delayed(const Duration(seconds: 2));
        if (!_s.online || c.isClosed) {
          cut = true;
          break;
        }
        final (st, out) = await GatewayUpdate.progress(c);
        if (out.isNotEmpty) log.value = out;
        if (st == 'failed' || st == 'inactive') {
          if (await GatewayUpdate.installed(c) != to) fail = '没有升级，仍在使用原来的版本。\n\n$out';
          break;
        }
        if (DateTime.now().isAfter(end)) throw GwError(0, '超过 10 分钟没有完成');
      }
    } on GwError catch (e) {
      // 网关重启时连接会断开，这是正常的
      if (!_s.online || e.code == GwError.stopping || e.code == 0) {
        cut = true;
      } else {
        fail = e.message;
      }
    }
    if (cut) {
      log.value = '网关正在重启…';
      await Future<void>.delayed(const Duration(seconds: 8));
    }
    if (!mounted) return;
    Navigator.of(context, rootNavigator: true).pop();
    if (fail == null && cut) {
      if (!await widget.onLogin() || !mounted) {
        if (mounted) setState(() => _err = '网关已重启，请重新登录后查看版本');
        return;
      }
      try {
        final v = await GatewayUpdate.installed(_s.fileConn!);
        if (v != to) fail = '新版本没有通过自检，已自动退回 $v。';
      } on GwError catch (e) {
        fail = '无法确认版本：${e.message}';
      }
    }
    if (!mounted) return;
    await confirm(context, fail == null ? '升级完成' : '升级没有成功', fail ?? '网关现在是 $to。', action: '知道了');
    if (mounted) _load();
  }

  // ═══ 端口映射 ═════════════════════════════════════════════════

  Widget _maps(ColorScheme cs, Map<String, dynamic> d) {
    final l = [for (final x in d['maps'] as List) x as Map<String, dynamic>], small = TextStyle(fontSize: 12, color: cs.onSurfaceVariant);
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Row(children: [
        Expanded(child: Text('把本机的网站或程序，用 QCC-SSL 加密后对外提供', style: Theme.of(context).textTheme.titleSmall)),
        FilledButton.icon(onPressed: _busy ? null : () => _editMap(d, null), icon: const Icon(Icons.add, size: 18), label: const Text('添加')),
      ]),
      const SizedBox(height: 4),
      Text('公网上的部分使用 ML-KEM-1024 / ML-DSA-87，应用本身不用修改。应用应该只监听 127.0.0.1，否则别人仍然能绕过网关直接访问。', style: small),
      const SizedBox(height: 12),
      if (l.isEmpty) const Padding(padding: EdgeInsets.symmetric(vertical: 24), child: Center(child: Text('还没有端口映射'))),
      for (final x in l) _mapCard(cs, d, x),
    ]);
  }

  String _bridgeKey(Map<String, dynamic> x) => '${_s.vps.admin}|${x['name']}';

  Widget _mapCard(ColorScheme cs, Map<String, dynamic> d, Map<String, dynamic> x) {
    final port = (x['port'] as num).toInt(), http = x['http'] == true, access = '${x['access']}', b = widget.bridges[_bridgeKey(x)];
    final notes = [
      if ('${x['app']}'.isEmpty) '本机端口 ${x['local']} 现在没有程序在运行',
      if (x['exposed'] == true) '应用仍然直接对外开放，建议改为只监听 127.0.0.1',
      if (x['listening'] != true) port == x['local'] ? '对外端口还没有打开：应用占用了所有网卡，请改为只监听 127.0.0.1（刚保存时请等几秒再刷新）' : '对外端口还没有打开（刚保存时请等几秒再刷新）',
    ];
    return Card(
        child: Padding(
            padding: const EdgeInsets.all(14),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                Icon(http ? Icons.language : Icons.lan_outlined, size: 20, color: cs.primary),
                const SizedBox(width: 10),
                Expanded(child: Text('${x['name']}', style: Theme.of(context).textTheme.titleMedium)),
                TextButton(onPressed: _busy ? null : () => _editMap(d, x), child: const Text('修改')),
                TextButton(
                    onPressed: _busy
                        ? null
                        : () async {
                            if (!await confirm(context, '删除映射 ${x['name']}？', '正在使用它的连接会断开。应用本身不受影响。', action: '删除', danger: true)) return;
                            if (!await _change('map.del', {'name': x['name']}, '删除端口映射 ${x['name']}')) return;
                            await widget.bridges.remove(_bridgeKey(x))?.close();
                            if (mounted) _reload();
                          },
                    child: Text('删除', style: TextStyle(color: cs.error))),
              ]),
              const SizedBox(height: 6),
              SelectableText('外网 ${port == 0 ? '${d['port']}（主端口，名称 ${x['name']}）' : port}  →  ${x['host']}:${x['local']}${'${x['app']}'.isEmpty ? '' : '  ${x['app']}'}'),
              const SizedBox(height: 4),
              Text('${http ? '网站' : '其他程序（TCP）'} · ${access.isEmpty ? '任何人都可以访问' : '只允许 ${access.split(',').length} 个证书'}${'${x['site']}'.isEmpty ? '' : ' · 域名 ${x['site']}'}', style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
              for (final n in notes) Padding(padding: const EdgeInsets.only(top: 6), child: Row(children: [const Icon(Icons.info_outline, size: 16, color: Colors.amber), const SizedBox(width: 6), Expanded(child: Text(n, style: const TextStyle(fontSize: 12)))])),
              const SizedBox(height: 10),
              if (b == null)
                OutlinedButton.icon(onPressed: _busy ? null : () => _openBridge(d, x), icon: Icon(http ? Icons.open_in_browser : Icons.cable, size: 18), label: Text(http ? '经 QCC-SSL 在浏览器打开' : '在本机打开入口'))
              else
                Row(children: [
                  const Icon(Icons.lock_outline, size: 16, color: Colors.greenAccent),
                  const SizedBox(width: 6),
                  Expanded(child: SelectableText('本机入口 ${b.address}', style: const TextStyle(fontSize: 13))),
                  if (http) TextButton(onPressed: () => _browse(b.address), child: const Text('打开浏览器')),
                  TextButton(onPressed: () => Clipboard.setData(ClipboardData(text: b.address)), child: const Text('复制')),
                  TextButton(
                      onPressed: () async {
                        widget.bridges.remove(_bridgeKey(x));
                        await b.close();
                        if (mounted) setState(() {});
                      },
                      child: const Text('关闭')),
                ]),
            ])));
  }

  /// 保存后网络进程会重启，连接断开几秒再自动恢复。
  Future<void> _reload() async {
    setState(() => _data = null);
    await Future<void>.delayed(const Duration(seconds: 2));
    for (var i = 0; i < 20 && mounted && !_s.online && _s.state != LinkState.offline; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
    if (mounted) await _load();
  }

  Future<void> _editMap(Map<String, dynamic> d, Map<String, dynamic>? old) async {
    final r = await showDialog<Map<String, Object?>>(context: context, builder: (_) => _MapDialog(old, (d['port'] as num).toInt(), _s.vps.cert));
    if (r == null || !mounted) return;
    if (await _change('map.set', {...r, 'create': old == null}, '${old == null ? '添加' : '修改'}端口映射 ${r['name']}') && mounted) await _reload();
  }

  Future<void> _openBridge(Map<String, dynamic> d, Map<String, dynamic> x) async {
    final access = '${x['access']}'.isEmpty ? const <String>[] : '${x['access']}'.split(',');
    QccKeyPair? k;
    if (access.isNotEmpty) {
      final mine = access.where((a) => widget.vault.of(a) != null).firstOrNull;
      if (mine == null) return toast(context, '这个映射只允许名单里的证书，本机没有其中任何一张');
      k = await askUnlock(context, widget.vault, mine, '访问 ${x['name']}');
      if (k == null || !mounted) return;
    }
    setState(() => _busy = true);
    final sk = k?.secretKeyCopy;
    try {
      final b = await LocalBridge.open(
          host: _s.vps.host, gatewayPort: _s.vps.port, nodeId: _s.vps.node, target: '${x['name']}', http: x['http'] == true,
          me: k == null ? null : GwIdentity(k.address, QccMLDSA87.hexToBytes(k.publicKeyHex), (m) => QccMLDSA87.signSync(sk!, m)));
      widget.bridges[_bridgeKey(x)] = b;
      if (x['http'] == true) await _browse(b.address);
    } on GwError catch (e) {
      if (mounted) await confirm(context, '打不开', e.message, action: '知道了');
    } finally {
      sk?.fillRange(0, sk.length, 0);
      k?.wipe();
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _browse(String url) async {
    try {
      final r = Platform.isMacOS
          ? await Process.run('/usr/bin/open', [url])
          : Platform.isWindows
              ? await Process.run('rundll32', ['url.dll,FileProtocolHandler', url])
              : await Process.run('xdg-open', [url]);
      if (r.exitCode == 0) return;
    } catch (_) {}
    if (mounted) toast(context, '没有自动打开浏览器，请复制地址手工打开');
  }

  // ═══ 邮件通报 ═════════════════════════════════════════════════

  Widget _mail(ColorScheme cs, Map<String, dynamic> d) {
    final on = d['on'] == true, st = d['state'] as Map?;
    final zones = {..._zones, _zone}.toList();
    final small = TextStyle(fontSize: 12, color: cs.onSurfaceVariant);
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Card(
          child: ListTile(
              leading: _icon(cs, !on ? Level.warn : st?['ok'] == false ? Level.bad : Level.ok, 28),
              title: Text(on ? '已启用，由 ${d['from']} 发出' : '还没有启用'),
              subtitle: Text(d['error'] != null
                  ? '配置有错误：${d['error']}'
                  : !on
                      ? '启用后，每次有人登录都会立即收到邮件'
                      : st == null
                          ? '还没有发送过'
                          : '${st['ok'] == true ? '最近一次' : '发送失败'}：${_time(st['at'])}  ${st['msg']}${(st['pending'] as num? ?? 0) > 0 ? '（待发 ${st['pending']} 条，会自动重试）' : ''}'),
              trailing: on ? OutlinedButton(onPressed: _busy ? null : () => _change('mail.test', {}, '发送测试邮件').then((_) => mounted ? _load() : null), child: const Text('发测试邮件')) : null)),
      const SizedBox(height: 16),
      if (_auth) ...[
        Text(on ? '重新授权发件邮箱' : '1. 授权发件邮箱', style: Theme.of(context).textTheme.titleSmall),
        const SizedBox(height: 6),
        Text('在手机 Qmail 里，对发件邮箱使用「授权登录」生成授权码，10 分钟内有效。\n请用一个专门的邮箱，不要用日常邮箱：服务器如果被攻陷，对方能看到这个邮箱里的邮件。', style: small),
        const SizedBox(height: 8),
        TextField(controller: _code, minLines: 2, maxLines: 4, autocorrect: false, enableSuggestions: false, style: const TextStyle(fontFamily: 'monospace', fontSize: 12), decoration: const InputDecoration(labelText: '授权码 QMAILAUTH1:…', border: OutlineInputBorder())),
        const SizedBox(height: 8),
        TextField(controller: _pw, obscureText: true, autocorrect: false, enableSuggestions: false, decoration: const InputDecoration(labelText: '这个邮箱的登录密码（只用于这一次，不保存）')),
        const SizedBox(height: 20),
      ],
      Text(on ? '接收与显示' : '2. 接收与显示', style: Theme.of(context).textTheme.titleSmall),
      const SizedBox(height: 4),
      TextField(controller: _to, autocorrect: false, decoration: const InputDecoration(labelText: '发送到（多个邮箱用逗号分隔）')),
      const SizedBox(height: 8),
      Row(children: [
        Expanded(child: TextField(controller: _name, decoration: const InputDecoration(labelText: '邮件里显示的服务器名称'))),
        const SizedBox(width: 16),
        SizedBox(
            width: 190,
            child: DropdownButtonFormField<String>(
                key: ValueKey(_zone),
                initialValue: _zone,
                decoration: const InputDecoration(labelText: '时间显示'),
                items: [for (final z in zones) DropdownMenuItem(value: z, child: Text(z))],
                onChanged: (z) => _zone = z!)),
      ]),
      const SizedBox(height: 16),
      Row(children: [
        FilledButton(
            onPressed: _busy ? null : _saveMail,
            child: _busy ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)) : Text(_auth ? '授权并保存' : '保存')),
        const SizedBox(width: 12),
        if (on) TextButton(onPressed: _busy ? null : () => setState(() => _auth = !_auth), child: Text(_auth ? '不重新授权' : '更换发件邮箱')),
        const Spacer(),
        if (on)
          TextButton(
              onPressed: _busy
                  ? null
                  : () async {
                      if (!await confirm(context, '停用邮件通报？', '停用后，有人登录这台服务器你不会收到通知。停用前会给现在的收件人发一封通知。', action: '停用', danger: true)) return;
                      if (await _change('mail.off', {}, '停用邮件通报') && mounted) _load();
                    },
              child: Text('停用', style: TextStyle(color: cs.error))),
      ]),
      const SizedBox(height: 20),
      Text('立即发送：登录、来源 IP 变化、登录证书变化、设置被修改、网关启动。\n每 10 分钟汇总：登录失败、来源被封锁。\n更换收件人或停用时，会先通知原来的收件人。', style: small),
    ]);
  }

  Future<void> _saveMail() async {
    final to = _to.text.trim(), code = _code.text.replaceAll(RegExp(r'\s'), '');
    if (to.isEmpty) return toast(context, '请填写收件邮箱');
    if (_auth && (!code.startsWith('QMAILAUTH1:') || _pw.text.isEmpty)) return toast(context, '请粘贴完整的授权码，并填写邮箱密码');
    final args = {if (_auth) 'code': code, if (_auth) 'password': _pw.text, 'to': to, 'name': _name.text.trim(), 'zone': _zone};
    final fresh = _auth;
    if (!await _change(_auth ? 'mail.login' : 'mail.set', args, _auth ? '授权发件邮箱' : '保存邮件设置') || !mounted) return;
    _code.clear();
    _pw.clear();
    await _load();
    if (fresh && mounted && await confirm(context, '已保存', '现在发一封测试邮件，确认能收到吗？', action: '发测试邮件') && mounted) {
      await _change('mail.test', {}, '发送测试邮件');
      if (mounted) _load();
    }
  }

  // ═══ 安全记录 ═════════════════════════════════════════════════

  static String _time(Object? ms) {
    if (ms is! num) return '';
    final t = DateTime.fromMillisecondsSinceEpoch(ms.toInt());
    String p(int x) => '$x'.padLeft(2, '0');
    return '${t.year}-${p(t.month)}-${p(t.day)} ${p(t.hour)}:${p(t.minute)}:${p(t.second)}';
  }

  Widget _events(ColorScheme cs, Map<String, dynamic> d) {
    final l = [for (final e in d['events'] as List) e as Map<String, dynamic>];
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text('最近的登录和安全事件（时间按本机时区）', style: Theme.of(context).textTheme.titleSmall),
      const SizedBox(height: 8),
      if (l.isEmpty) const Text('还没有记录'),
      for (final (e, n) in mergeEvents(l))
        () {
          final (text, note) = eventText(e);
          final who = [if (e['name'] != null) e['name'], if (e['ip'] != null) '${e['ip']}${'${e['country'] ?? ''}'.isEmpty ? '' : '（${e['country']}）'}', if (e['device'] != null) e['device']].join(' · ');
          return Padding(
              padding: const EdgeInsets.symmetric(vertical: 5),
              child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                SizedBox(width: 160, child: Text(_time(e['at']), style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant))),
                Expanded(child: Text(n > 1 && !'${e['event']}'.startsWith('login.ok') && e['event'] != 'login.resume' ? '$text（$n 次）' : text, style: TextStyle(color: note ? Colors.amber : null))),
                const SizedBox(width: 12),
                Expanded(flex: 2, child: SelectableText(who, style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant))),
              ]));
        }(),
      const SizedBox(height: 12),
      Text('国家由离线数据判断，仅供参考；VPN 和机房的 IP 可能不准。IP Geolocation by DB-IP.com', style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant)),
    ]);
  }
}

/// 添加 / 修改端口映射。
class _MapDialog extends StatefulWidget {
  final Map<String, dynamic>? old;
  final int mainPort;
  final String myCert;
  const _MapDialog(this.old, this.mainPort, this.myCert);
  @override
  State<_MapDialog> createState() => _MapDialogState();
}

class _MapDialogState extends State<_MapDialog> {
  late final o = widget.old;
  late final _name = TextEditingController(text: '${o?['name'] ?? ''}'), _local = TextEditingController(text: '${o?['local'] ?? ''}');
  late final _port = TextEditingController(text: (o?['port'] as num? ?? 0) == 0 ? '' : '${o!['port']}'), _site = TextEditingController(text: '${o?['site'] ?? ''}');
  late final _list = TextEditingController(text: '${o?['access'] ?? ''}'.isEmpty ? widget.myCert : '${o!['access']}'.replaceAll(',', '\n'));
  late bool _http = o?['http'] != false, _own = o == null || (o!['port'] as num) != 0, _public = o != null && '${o!['access']}'.isEmpty;
  String? _err;

  @override
  void dispose() {
    for (final t in [_name, _local, _port, _site, _list]) {
      t.dispose();
    }
    super.dispose();
  }

  void _ok() {
    final name = _name.text.trim(), local = int.tryParse(_local.text.trim()) ?? 0, port = _own ? int.tryParse(_port.text.trim().isEmpty ? _local.text.trim() : _port.text.trim()) ?? 0 : 0;
    final list = [for (final x in _list.text.split(RegExp(r'[\s,，]+'))) if (x.isNotEmpty) x];
    final e = !RegExp(r'^[a-z0-9-]{1,32}$').hasMatch(name)
        ? '名称只能用小写字母、数字和 -'
        : local < 1 || local > 65535
            ? '请填写应用在本机的端口'
            : _own && (port < 1024 || port > 65535)
                ? '对外端口要在 1024–65535 之间'
                : _own && port == widget.mainPort
                    ? '$port 是网关自己的端口，请换一个'
                    : !_public && (list.isEmpty || list.any((x) => !RegExp(r'^Q[1-9A-HJ-NP-Za-km-z]{33}$').hasMatch(x)))
                        ? '请填写允许访问的证书地址，每行一个'
                        : null;
    if (e != null) return setState(() => _err = e);
    Navigator.pop(context, {'name': name, 'http': _http, 'local': local, 'port': port, 'site': _http ? _site.text.trim() : '', 'access': _public ? 'public' : list.join(',')});
  }

  @override
  Widget build(BuildContext context) {
    final small = Theme.of(context).textTheme.bodySmall;
    return AlertDialog(
      title: Text(o == null ? '添加端口映射' : '修改 ${o!['name']}'),
      content: SizedBox(
          width: 500,
          child: SingleChildScrollView(
              child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              Expanded(child: TextField(controller: _name, enabled: o == null, autofocus: o == null, decoration: const InputDecoration(labelText: '名称，例如 safe'))),
              const SizedBox(width: 16),
              Expanded(child: TextField(controller: _local, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: '应用在本机的端口，例如 8080'))),
            ]),
            const SizedBox(height: 14),
            SegmentedButton<bool>(
                segments: const [ButtonSegment(value: true, label: Text('网站（HTTP）')), ButtonSegment(value: false, label: Text('其他程序（TCP）'))],
                selected: {_http},
                onSelectionChanged: (v) => setState(() => _http = v.first)),
            if (_http) ...[
              const SizedBox(height: 4),
              Text('填写应用的 HTTP 端口，不要填 HTTPS 端口：公网这一段由 QCC-SSL 加密。', style: small),
              TextField(controller: _site, autocorrect: false, decoration: const InputDecoration(labelText: '域名（可选）', helperText: '一台服务器有多个网站时填写，例如 safe.qccio.com')),
            ],
            const SizedBox(height: 8),
            CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                controlAffinity: ListTileControlAffinity.leading,
                value: _own,
                onChanged: (v) => setState(() => _own = v ?? true),
                title: const Text('单独开放一个对外端口'),
                subtitle: Text(_own ? '客户端直接连接这个端口' : '不开放新端口，客户端经 ${widget.mainPort} 按名称访问')),
            if (_own) TextField(controller: _port, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: '对外端口（不填 = 与本机端口相同）')),
            const SizedBox(height: 14),
            SegmentedButton<bool>(
                segments: const [ButtonSegment(value: false, label: Text('只允许指定的证书')), ButtonSegment(value: true, label: Text('任何人'))],
                selected: {_public},
                onSelectionChanged: (v) => setState(() => _public = v.first)),
            if (!_public) ...[
              const SizedBox(height: 8),
              TextField(controller: _list, minLines: 1, maxLines: 5, autocorrect: false, style: const TextStyle(fontFamily: 'monospace', fontSize: 12), decoration: const InputDecoration(labelText: '证书地址，每行一个', helperText: '他们只能访问这个应用，不能登录服务器')),
            ],
            if (_err != null) Padding(padding: const EdgeInsets.only(top: 10), child: Text(_err!, style: TextStyle(color: Theme.of(context).colorScheme.error))),
          ]))),
      actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')), FilledButton(onPressed: _ok, child: const Text('保存'))],
    );
  }
}

extension on String {
  String ifEmpty(String other) => isEmpty ? other : this;
}
