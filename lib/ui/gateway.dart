import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qcc_core/qcc_core.dart';

import '../i18n/i18n.dart';
import '../model/session.dart';
import '../model/store.dart';
import '../model/vault.dart';
import '../net/bridge.dart';
import '../net/conn.dart';
import '../net/manage.dart';
import '../net/qssl.dart';
import '../net/release.dart';
import '../net/update.dart';
import 'dialogs.dart';
import 'ports.dart';

/// 网关设置：概览（含升级）、端口映射、中转、邮件通报、监控、安全记录。[onSsh] 打开 SSH 开关流程；[onLogin] 重新登录；[bridges] 由主页保存，离开本页后继续工作。
class GatewayPage extends StatefulWidget {
  final VpsSession session;
  final AppStore store;
  final Vault vault;
  final Future<void> Function() onSsh;
  final Future<bool> Function() onLogin;
  final Map<String, LocalBridge> bridges;
  const GatewayPage({super.key, required this.session, required this.store, required this.vault, required this.onSsh, required this.onLogin, required this.bridges});
  @override
  State<GatewayPage> createState() => _GatewayPageState();
}

class _GatewayPageState extends State<GatewayPage> {
  static List<(IconData, String, String)> get _tabs => [(Icons.dashboard_outlined, tr('概览'), 'overview'), (Icons.swap_horiz, tr('端口映射'), 'maps'), (Icons.alt_route, tr('中转'), 'relay'), (Icons.mail_outline, tr('邮件通报'), 'mail'), (Icons.monitor_heart_outlined, tr('监控'), 'watch'), (Icons.history, tr('安全记录'), 'events')];
  int _i = 0, _req = 0;
  Map<String, dynamic>? _data;
  String? _err, _latest;
  bool _busy = false, _old = false;

  // 邮件表单
  final _to = TextEditingController(), _name = TextEditingController(), _code = TextEditingController(), _pw = TextEditingController();
  String _zone = '';
  bool _auth = false; // 正在填写授权码
  Set<int> _digest = {}; // 一般事件的发送时段；空 = 立即
  int _report = -1; // 每日报告的时间；-1 = 不发

  // 中转表单
  final _allow = TextEditingController(), _mbps = TextEditingController();
  String _mode = 'off';

  VpsSession get _s => widget.session;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    for (final t in [_to, _name, _code, _pw, _allow, _mbps]) {
      t.dispose();
    }
    super.dispose();
  }

  GatewayManage _m() {
    final c = _s.fileConn;
    if (c == null || !_s.online) throw GwError(0, tr('服务器没有连接，请返回重新登录'));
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
        _mode = '${d['mode']}';
        _allow.text = '${d['access'] ?? ''}'.replaceAll(',', '\n');
        _mbps.text = '${d['mbps']}';
      }
      if (i == 3) {
        _to.text = '${d['to'] ?? ''}';
        _name.text = '${d['name'] ?? _s.vps.title}';
        _zone = d['on'] == true ? '${d['zone']}' : _deviceZone();
        _auth = d['on'] != true;
        _digest = {for (final x in '${d['digest'] ?? ''}'.split(',')) ?int.tryParse(x)};
        _report = int.tryParse('${d['report'] ?? ''}') ?? -1;
      }
      setState(() => _data = d);
    } catch (e) {
      if (mounted && r == _req) setState(() {
          _err = e is GwError ? e.message : '$e';
          _old = e is GwError && e.code == GwError.tooOld;
        });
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
      if (mounted) await confirm(context, tr('没有成功'), e is GwError ? e.message : '$e', action: tr('知道了'));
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
        appBar: AppBar(title: Text(tr('网关设置 · {0}', [_s.vps.title])), actions: [IconButton(tooltip: tr('刷新'), icon: const Icon(Icons.refresh), onPressed: _busy ? null : _load), const SizedBox(width: 8)]),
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
                        OutlinedButton(onPressed: _load, child: Text(tr('重试'))),
                        if (_old) FilledButton(onPressed: () => _upgrade(null), child: Text(tr('升级网关…'))),
                      ]),
                    ]))
                  : d == null
                      ? const Center(child: CircularProgressIndicator())
                      : SingleChildScrollView(
                          padding: const EdgeInsets.all(20),
                          child: Align(
                              alignment: Alignment.topLeft,
                              child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 760), child: switch (_i) { 0 => _overview(cs, d), 1 => _maps(cs, d), 2 => _relay(cs, d), 3 => _mail(cs, d), 4 => WatchForm(data: d, busy: _busy, change: _change, reload: _load), _ => _events(cs, d) })))),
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
              title: Text(switch (worst) { Level.ok => tr('这台服务器状态良好'), Level.warn => tr('有几项建议处理'), Level.bad => tr('有问题需要处理') }, style: Theme.of(context).textTheme.titleMedium),
              subtitle: Text(tr('网关 {0} · {1} · 已运行 {2}', [d['version'], d['os'], up.inDays > 0 ? tr('{0} 天', [up.inDays]) : tr('{0} 小时 {1} 分', [up.inHours, up.inMinutes % 60])])))),
      if (_latest != null && GatewayUpdate.newer(_latest!, '${d['version']}'))
        Card(
            color: cs.primaryContainer,
            child: ListTile(
                leading: const Icon(Icons.system_update_alt),
                title: Text(tr('网关有新版本 {0}', [_latest])),
                subtitle: Text(tr('升级时连接会断开几秒。密钥、公钥和设置都保留；新版本不正常会自动退回。')),
                trailing: FilledButton(onPressed: _busy ? null : () => _upgrade('${d['version']}'), child: Text(tr('升级'))))),
      const SizedBox(height: 8),
      Card(
          child: Column(children: [
        for (final x in f)
          ListTile(
              leading: _icon(cs, x.level, 22),
              title: Text(x.title),
              subtitle: x.detail.isEmpty ? null : Text(x.detail),
              trailing: switch (x.fix) {
                'mail' => FilledButton.tonal(onPressed: () => _go(3), child: Text(tr('去设置'))),
                'ssh' => FilledButton.tonal(
                    onPressed: () async {
                      await widget.onSsh();
                      if (mounted) _load();
                    },
                    child: Text(tr('处理'))),
                _ => null
              }),
      ])),
      const SizedBox(height: 16),
      Wrap(spacing: 12, runSpacing: 12, children: [
        _meter(cs, 'CPU', '${n('cpu')}%', n('cpu') / 100, tr('{0} 核', [d['cores']])),
        _meter(cs, tr('内存'), tr('可用 {0}', [sizeMb(n('memFreeMb'))]), n('memTotalMb') > 0 ? 1 - n('memFreeMb') / n('memTotalMb') : 0, tr('共 {0}', [sizeMb(n('memTotalMb'))])),
        _meter(cs, tr('磁盘'), tr('剩余 {0}', [sizeMb(n('diskFreeMb'))]), n('diskTotalMb') > 0 ? 1 - n('diskFreeMb') / n('diskTotalMb') : 0, tr('共 {0}', [sizeMb(n('diskTotalMb'))])),
      ]),
      const SizedBox(height: 20),
      Text(tr('正在开放的端口'), style: Theme.of(context).textTheme.titleSmall),
      const SizedBox(height: 4),
      PortList(ports: ports, main: n('port').toInt(), busy: _busy, change: _change, reload: _load),
      const SizedBox(height: 12),
      Text(tr('服务商后台的防火墙和路由器在这里看不到，所以写的是“可能”。'), style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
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
    if (to == null) return toast(context, tr('连不上 GitHub，查不到最新版本'));
    if (!await confirm(context, tr('升级网关到 {0}', [to]), tr('{0}服务器会从 GitHub 下载新版本并核对文件，然后重启网关。\n\n· 打开的终端会断开，正在运行的命令会中断；用 nohup 或系统服务运行的程序不受影响\n· 完成后需要重新登录一次{1}', [from == null ? '' : tr('当前版本 {0}。', [from]), releaseAddress.isEmpty ? tr('\n· 目前是测试阶段：安装包还没有发布者签名，安全性依赖 GitHub 账号') : '']), action: tr('开始升级'))) return;
    if (!mounted) return;
    final log = ValueNotifier<String>(tr('正在开始…'));
    unawaited(showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (_) => PopScope(
            canPop: false,
            child: AlertDialog(
                title: Text(tr('正在升级到 {0}', [to])),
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
      if (c == null) throw GwError(0, tr('服务器没有连接'));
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
          if (await GatewayUpdate.installed(c) != to) fail = tr('没有升级，仍在使用原来的版本。\n\n{0}', [out]);
          break;
        }
        if (DateTime.now().isAfter(end)) throw GwError(0, tr('超过 10 分钟没有完成'));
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
      log.value = tr('网关正在重启…');
      await Future<void>.delayed(const Duration(seconds: 8));
    }
    if (!mounted) return;
    Navigator.of(context, rootNavigator: true).pop();
    if (fail == null && cut) {
      if (!await widget.onLogin() || !mounted) {
        if (mounted) setState(() => _err = tr('网关已重启，请重新登录后查看版本'));
        return;
      }
      try {
        final v = await GatewayUpdate.installed(_s.fileConn!);
        if (v != to) fail = tr('新版本没有通过自检，已自动退回 {0}。', [v]);
      } on GwError catch (e) {
        fail = tr('无法确认版本：{0}', [e.message]);
      }
    }
    if (!mounted) return;
    await confirm(context, fail == null ? tr('升级完成') : tr('升级没有成功'), fail ?? tr('网关现在是 {0}。', [to]), action: tr('知道了'));
    if (mounted) _load();
  }

  // ═══ 端口映射 ═════════════════════════════════════════════════

  Widget _maps(ColorScheme cs, Map<String, dynamic> d) {
    final l = [for (final x in d['maps'] as List) x as Map<String, dynamic>], small = TextStyle(fontSize: 12, color: cs.onSurfaceVariant);
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Row(children: [
        Expanded(child: Text(tr('把本机的网站或程序，用 QCC-SSL 加密后对外提供'), style: Theme.of(context).textTheme.titleSmall)),
        FilledButton.icon(onPressed: _busy ? null : () => _editMap(d, null), icon: const Icon(Icons.add, size: 18), label: Text(tr('添加'))),
      ]),
      const SizedBox(height: 4),
      Text(tr('公网上的部分使用 ML-KEM-1024 / ML-DSA-87，应用本身不用修改。应用应该只监听 127.0.0.1，否则别人仍然能绕过网关直接访问。'), style: small),
      const SizedBox(height: 12),
      if (l.isEmpty) Padding(padding: EdgeInsets.symmetric(vertical: 24), child: Center(child: Text(tr('还没有端口映射')))),
      for (final x in l) _mapCard(cs, d, x),
    ]);
  }

  String _bridgeKey(Map<String, dynamic> x) => '${_s.vps.admin}|${x['name']}';

  Widget _mapCard(ColorScheme cs, Map<String, dynamic> d, Map<String, dynamic> x) {
    final port = (x['port'] as num).toInt(), http = x['http'] == true, access = '${x['access']}', b = widget.bridges[_bridgeKey(x)];
    final notes = [
      if ('${x['app']}'.isEmpty) tr('本机端口 {0} 现在没有程序在运行', [x['local']]),
      if (x['exposed'] == true) tr('应用仍然直接对外开放，建议改为只监听 127.0.0.1'),
      if (x['listening'] != true) port == x['local'] ? tr('对外端口还没有打开：应用占用了所有网卡，请改为只监听 127.0.0.1（刚保存时请等几秒再刷新）') : tr('对外端口还没有打开（刚保存时请等几秒再刷新）'),
    ];
    return Card(
        child: Padding(
            padding: const EdgeInsets.all(14),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                Icon(http ? Icons.language : Icons.lan_outlined, size: 20, color: cs.primary),
                const SizedBox(width: 10),
                Expanded(child: Text('${x['name']}', style: Theme.of(context).textTheme.titleMedium)),
                TextButton(onPressed: _busy ? null : () => _editMap(d, x), child: Text(tr('修改'))),
                TextButton(
                    onPressed: _busy
                        ? null
                        : () async {
                            if (!await confirm(context, tr('删除映射 {0}？', [x['name']]), tr('正在使用它的连接会断开。应用本身不受影响。'), action: tr('删除'), danger: true)) return;
                            if (!await _change('map.del', {'name': x['name']}, tr('删除端口映射 {0}', [x['name']]))) return;
                            await widget.bridges.remove(_bridgeKey(x))?.close();
                            if (mounted) _reload();
                          },
                    child: Text(tr('删除'), style: TextStyle(color: cs.error))),
              ]),
              const SizedBox(height: 6),
              SelectableText(tr('外网 {0}  →  {1}:{2}{3}', [port == 0 ? tr('{0}（主端口，名称 {1}）', [d['port'], x['name']]) : port, x['host'], x['local'], '${x['app']}'.isEmpty ? '' : '  ${x['app']}'])),
              const SizedBox(height: 4),
              Text('${http ? tr('网站') : tr('其他程序（TCP）')} · ${access.isEmpty ? tr('任何人都可以访问') : tr('只允许 {0} 个证书', [access.split(',').length])}${'${x['site']}'.isEmpty ? '' : tr(' · 域名 {0}', [x['site']])}', style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
              for (final n in notes) Padding(padding: const EdgeInsets.only(top: 6), child: Row(children: [const Icon(Icons.info_outline, size: 16, color: Colors.amber), const SizedBox(width: 6), Expanded(child: Text(n, style: const TextStyle(fontSize: 12)))])),
              if (http && port != 0 && access.isEmpty) _webLink(port),
              const SizedBox(height: 10),
              if (b == null)
                OutlinedButton.icon(onPressed: _busy ? null : () => _openBridge(d, x), icon: Icon(http ? Icons.open_in_browser : Icons.cable, size: 18), label: Text(http ? tr('经 QCC-SSL 在浏览器打开') : tr('在本机打开入口')))
              else
                Row(children: [
                  const Icon(Icons.lock_outline, size: 16, color: Colors.greenAccent),
                  const SizedBox(width: 6),
                  Expanded(child: SelectableText(tr('本机入口 {0}', [b.address]), style: const TextStyle(fontSize: 13))),
                  if (http) TextButton(onPressed: () => _browse(b.address), child: Text(tr('打开浏览器'))),
                  TextButton(onPressed: () => Clipboard.setData(ClipboardData(text: b.address)), child: Text(tr('复制'))),
                  TextButton(
                      onPressed: () async {
                        widget.bridges.remove(_bridgeKey(x));
                        await b.close();
                        if (mounted) setState(() {});
                      },
                      child: Text(tr('关闭'))),
                ]),
            ])));
  }

  /// 浏览器插件用的链接：带上网关身份，对方必须证明自己就是它。
  Widget _webLink(int port) {
    final h = _s.vps.host, link = 'httpqs://${_s.vps.node}@${h.contains(':') ? '[$h]' : h}:$port/';
    return Padding(
        padding: const EdgeInsets.only(top: 6),
        child: Row(children: [
          Expanded(child: SelectableText(link, style: const TextStyle(fontFamily: 'monospace', fontSize: 12))),
          TextButton(
              onPressed: () {
                Clipboard.setData(ClipboardData(text: link));
                toast(context, tr('已复制，可以发给安装了 QCC-SSL 浏览器插件的人'));
              },
              child: Text(tr('复制网页链接'))),
        ]));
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
    if (await _change('map.set', {...r, 'create': old == null}, old == null ? tr('添加端口映射 {0}', [r['name']]) : tr('修改端口映射 {0}', [r['name']])) && mounted) await _reload();
  }

  Future<void> _openBridge(Map<String, dynamic> d, Map<String, dynamic> x) async {
    final access = '${x['access']}'.isEmpty ? const <String>[] : '${x['access']}'.split(',');
    QccKeyPair? k;
    final Relay? relay;
    try {
      relay = widget.store.relayOf(_s.vps);
    } on FormatException catch (e) {
      return toast(context, e.message);
    }
    if (access.isNotEmpty || relay != null) {
      final mine = access.isEmpty ? _s.vps.cert : access.where((a) => widget.vault.of(a) != null).firstOrNull;
      if (mine == null) return toast(context, tr('这个映射只允许名单里的证书，本机没有其中任何一张'));
      k = await askUnlock(context, widget.vault, mine, tr('访问 {0}', [x['name']]));
      if (k == null || !mounted) return;
    }
    setState(() => _busy = true);
    final sk = k?.secretKeyCopy;
    try {
      final b = await LocalBridge.open(
          host: _s.vps.host, gatewayPort: _s.vps.port, nodeId: _s.vps.node, target: '${x['name']}', http: x['http'] == true, relay: relay,
          me: k == null ? null : GwIdentity(k.address, QccMLDSA87.hexToBytes(k.publicKeyHex), (m) => QccMLDSA87.signSync(sk!, m)));
      widget.bridges[_bridgeKey(x)] = b;
      if (x['http'] == true) await _browse(b.address);
    } on GwError catch (e) {
      if (mounted) await confirm(context, tr('打不开'), e.message, action: tr('知道了'));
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
    if (mounted) toast(context, tr('没有自动打开浏览器，请复制地址手工打开'));
  }

  // ═══ 中转 ═════════════════════════════════════════════════════

  Widget _relay(ColorScheme cs, Map<String, dynamic> d) {
    final small = TextStyle(fontSize: 12, color: cs.onSurfaceVariant), h = _s.vps.host;
    final link = '${Relay(h, (d['port'] as num).toInt(), _s.vps.node)}', listed = _addresses();
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(tr('让这台服务器替别人连接另一台装有 Qcc_Gateway 的服务器'), style: Theme.of(context).textTheme.titleSmall),
      const SizedBox(height: 4),
      Text(tr('例如你的电脑只有 IPv4、要管理的服务器只有 IPv6 时，用一台两者都有的服务器中转。中转只看到密文，看不到内容，也冒充不了对方；只能传 QCC-SSL 流量，不能当普通代理使用。'), style: small),
      const SizedBox(height: 16),
      SegmentedButton<String>(
          segments: [ButtonSegment(value: 'off', label: Text(tr('关闭'))), ButtonSegment(value: 'list', label: Text(tr('只允许名单'))), ButtonSegment(value: 'open', label: Text(tr('对外开放')))],
          selected: {_mode},
          onSelectionChanged: (v) => setState(() => _mode = v.first)),
      const SizedBox(height: 12),
      if (_mode == 'open') Text(tr('任何人用自己的证书都可以使用，会消耗这台服务器的流量。适合公共服务，自己用请选“只允许名单”。'), style: TextStyle(fontSize: 12, color: Colors.amber)),
      if (_mode == 'list') ...[
        TextField(controller: _allow, minLines: 2, maxLines: 8, autocorrect: false, style: const TextStyle(fontFamily: 'monospace', fontSize: 12), onChanged: (_) => setState(() {}),
            decoration: InputDecoration(labelText: tr('允许的证书地址，每行一个'), helperText: tr('他们只能使用中转，不能登录这台服务器'), border: OutlineInputBorder())),
        const SizedBox(height: 8),
        Wrap(spacing: 8, runSpacing: 4, crossAxisAlignment: WrapCrossAlignment.center, children: [
          for (final c in widget.vault.certs)
            if (!listed.contains(c.address))
              ActionChip(
                  avatar: const Icon(Icons.add, size: 16),
                  label: Text(tr('本机证书 {0}', [c.name])),
                  onPressed: () => setState(() => _allow.text = [...listed, c.address].join('\n'))),
        ]),
      ],
      if (_mode != 'off') ...[
        const SizedBox(height: 12),
        SizedBox(width: 280, child: TextField(controller: _mbps, keyboardType: TextInputType.number, decoration: InputDecoration(labelText: tr('每张证书的带宽上限（Mbps）'), helperText: tr('0 = 不限')))),
      ],
      const SizedBox(height: 16),
      FilledButton(onPressed: _busy ? null : _saveRelay, child: Text(tr('保存'))),
      if (d['mode'] != 'off') ...[
        const SizedBox(height: 24),
        Text(tr('中转链接'), style: Theme.of(context).textTheme.titleSmall),
        const SizedBox(height: 4),
        Text(tr('自己的服务器可以在“编辑名称、地址”里直接选择这台中转；其他人需要这个链接。它不含秘密。'), style: small),
        Row(children: [
          Expanded(child: SelectableText(link, style: const TextStyle(fontFamily: 'monospace', fontSize: 12))),
          TextButton(
              onPressed: () {
                Clipboard.setData(ClipboardData(text: link));
                toast(context, tr('已复制'));
              },
              child: Text(tr('复制'))),
        ]),
      ],
    ]);
  }

  List<String> _addresses() => [for (final x in _allow.text.split(RegExp(r'[\s,，]+'))) if (x.isNotEmpty) x];

  Future<void> _saveRelay() async {
    final l = _addresses(), m = int.tryParse(_mbps.text.trim()) ?? -1;
    if (l.any((x) => !RegExp(r'^Q[1-9A-HJ-NP-Za-km-z]{33}$').hasMatch(x))) return toast(context, tr('证书地址无效，请检查每一行'));
    if (_mode == 'list' && l.isEmpty) return toast(context, tr('名单不能为空'));
    if (m < 0 || m > 10000) return toast(context, tr('带宽要在 0–10000 之间'));
    if (_mode == 'open' && !await confirm(context, tr('对所有人开放中转？'), tr('任何人都可以用这台服务器连接其他 QCC-SSL 服务器，流量和 IP 都算在这台服务器上。'), action: tr('开放'))) return;
    if (!mounted) return;
    if (await _change('relay.set', {'mode': _mode, 'access': l.join(','), 'mbps': m}, tr('修改中转设置')) && mounted) await _reload();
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
              title: Text(on ? tr('已启用，由 {0} 发出', [d['from']]) : tr('还没有启用')),
              subtitle: Text(d['error'] != null
                  ? tr('配置有错误：{0}', [serverText('${d['error']}')])
                  : !on
                      ? tr('启用后，每次有人登录都会立即收到邮件')
                      : st == null
                          ? tr('还没有发送过')
                          : '${st['ok'] == true ? tr('最近一次') : tr('发送失败')}：${_time(st['at'])}  ${serverText('${st['msg']}')}${(st['pending'] as num? ?? 0) > 0 ? tr('（待发 {0} 条，会自动重试）', [st['pending']]) : ''}'),
              trailing: on ? OutlinedButton(onPressed: _busy ? null : () => _change('mail.test', {}, tr('发送测试邮件')).then((_) => mounted ? _load() : null), child: Text(tr('发测试邮件'))) : null)),
      const SizedBox(height: 16),
      if (_auth) ...[
        Text(on ? tr('重新授权发件邮箱') : tr('1. 授权发件邮箱'), style: Theme.of(context).textTheme.titleSmall),
        const SizedBox(height: 6),
        Text(tr('在手机 Qmail 里，对发件邮箱使用「授权登录」生成授权码，10 分钟内有效。\n请用一个专门的邮箱，不要用日常邮箱：服务器如果被攻陷，对方能看到这个邮箱里的邮件。'), style: small),
        const SizedBox(height: 8),
        TextField(controller: _code, minLines: 2, maxLines: 4, autocorrect: false, enableSuggestions: false, style: const TextStyle(fontFamily: 'monospace', fontSize: 12), decoration: InputDecoration(labelText: tr('授权码 QMAILAUTH1:…'), border: OutlineInputBorder())),
        const SizedBox(height: 8),
        TextField(controller: _pw, obscureText: true, autocorrect: false, enableSuggestions: false, decoration: InputDecoration(labelText: tr('这个邮箱的登录密码（只用于这一次，不保存）'))),
        const SizedBox(height: 20),
      ],
      Text(on ? tr('接收与显示') : tr('2. 接收与显示'), style: Theme.of(context).textTheme.titleSmall),
      const SizedBox(height: 4),
      TextField(controller: _to, autocorrect: false, decoration: InputDecoration(labelText: tr('发送到（多个邮箱用逗号分隔）'))),
      const SizedBox(height: 8),
      Row(children: [
        Expanded(child: TextField(controller: _name, decoration: InputDecoration(labelText: tr('邮件里显示的服务器名称')))),
        const SizedBox(width: 16),
        SizedBox(
            width: 190,
            child: DropdownButtonFormField<String>(
                key: ValueKey(_zone),
                initialValue: _zone,
                decoration: InputDecoration(labelText: tr('时间显示')),
                items: [for (final z in zones) DropdownMenuItem(value: z, child: Text(z))],
                onChanged: (z) => _zone = z!)),
      ]),
      if (d['digest'] != null) ...[
        const SizedBox(height: 20),
        Text(tr('3. 什么时候发送'), style: Theme.of(context).textTheme.titleSmall),
        const SizedBox(height: 8),
        SegmentedButton<int>(
            segments: [ButtonSegment(value: 0, label: Text(tr('立即'))), ButtonSegment(value: 1, label: Text(tr('每天一次'))), ButtonSegment(value: 2, label: Text(tr('指定时段')))],
            selected: {_digest.isEmpty ? 0 : _digest.length == 1 ? 1 : 2},
            onSelectionChanged: (v) => setState(() => _digest = switch (v.first) { 0 => {}, 1 => {8}, _ => {8, 20} })),
        if (_digest.isNotEmpty) ...[
          const SizedBox(height: 8),
          Wrap(spacing: 4, runSpacing: 4, children: [
            for (var h = 0; h < 24; h++)
              FilterChip(
                  visualDensity: VisualDensity.compact,
                  showCheckmark: false,
                  label: Text('${'$h'.padLeft(2, '0')}:00', style: const TextStyle(fontSize: 11)),
                  selected: _digest.contains(h),
                  onSelected: (on) => setState(() {
                        if (on) {
                          _digest = {if (_digest.length > 1) ..._digest, h};
                        } else if (_digest.length > 1) {
                          _digest = {..._digest}..remove(h);
                        }
                      }))
          ]),
        ],
        const SizedBox(height: 6),
        Text(tr('有入侵迹象或服务已受影响时，不等时段，总是立即发送：从新的国家登录、登录证书或设置被修改、出现新端口或可疑程序、负载过高、流量异常、磁盘不足。'), style: small),
        const SizedBox(height: 8),
        SizedBox(
            width: 260,
            child: DropdownButtonFormField<int>(
                key: ValueKey('report $_report'),
                initialValue: _report,
                decoration: InputDecoration(labelText: tr('每日报告（登录、负载、流量、端口）')),
                items: [DropdownMenuItem(value: -1, child: Text(tr('不发送'))), for (var h = 0; h < 24; h++) DropdownMenuItem(value: h, child: Text('${'$h'.padLeft(2, '0')}:00'))],
                onChanged: (h) => _report = h!)),
      ],
      const SizedBox(height: 16),
      Row(children: [
        FilledButton(
            onPressed: _busy ? null : _saveMail,
            child: _busy ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)) : Text(_auth ? tr('授权并保存') : tr('保存'))),
        const SizedBox(width: 12),
        if (on) TextButton(onPressed: _busy ? null : () => setState(() => _auth = !_auth), child: Text(_auth ? tr('不重新授权') : tr('更换发件邮箱'))),
        const Spacer(),
        if (on)
          TextButton(
              onPressed: _busy
                  ? null
                  : () async {
                      if (!await confirm(context, tr('停用邮件通报？'), tr('停用后，有人登录这台服务器你不会收到通知。停用前会给现在的收件人发一封通知。'), action: tr('停用'), danger: true)) return;
                      if (await _change('mail.off', {}, tr('停用邮件通报')) && mounted) _load();
                    },
              child: Text(tr('停用'), style: TextStyle(color: cs.error))),
      ]),
      const SizedBox(height: 20),
      Text(tr('立即发送：登录、来源 IP 变化、登录证书变化、设置被修改、网关启动。\n每 10 分钟汇总：登录失败、来源被封锁。\n更换收件人或停用时，会先通知原来的收件人。'), style: small),
    ]);
  }

  Future<void> _saveMail() async {
    final to = _to.text.trim(), code = _code.text.replaceAll(RegExp(r'\s'), '');
    if (to.isEmpty) return toast(context, tr('请填写收件邮箱'));
    if (_auth && (!code.startsWith('QMAILAUTH1:') || _pw.text.isEmpty)) return toast(context, tr('请粘贴完整的授权码，并填写邮箱密码'));
    final args = {if (_auth) 'code': code, if (_auth) 'password': _pw.text, 'to': to, 'name': _name.text.trim(), 'zone': _zone, if (_data?['digest'] != null) ...{'digest': (_digest.toList()..sort()).join(','), 'report': _report < 0 ? '' : '$_report'}};
    final fresh = _auth;
    if (!await _change(_auth ? 'mail.login' : 'mail.set', args, _auth ? tr('授权发件邮箱') : tr('保存邮件设置')) || !mounted) return;
    _code.clear();
    _pw.clear();
    await _load();
    if (fresh && mounted && await confirm(context, tr('已保存'), tr('现在发一封测试邮件，确认能收到吗？'), action: tr('发测试邮件')) && mounted) {
      await _change('mail.test', {}, tr('发送测试邮件'));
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

  /// 中文显示国家名，其他语言显示两位代码（网关 0.7.0 起提供）
  static String _country(Map<String, dynamic> e) {
    final c = '${(I18n.instance.code.startsWith('zh') ? e['country'] : e['cc'] ?? e['country']) ?? ''}';
    return c.isEmpty ? '' : ' ($c)';
  }

  Widget _events(ColorScheme cs, Map<String, dynamic> d) {
    final l = [for (final e in d['events'] as List) e as Map<String, dynamic>];
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(tr('最近的登录和安全事件（时间按本机时区）'), style: Theme.of(context).textTheme.titleSmall),
      const SizedBox(height: 8),
      if (l.isEmpty) Text(tr('还没有记录')),
      for (final (e, n) in mergeEvents(l))
        () {
          final (text, note) = eventText(e);
          final who = [if (e['name'] != null) e['name'], if (e['ip'] != null) '${e['ip']}${_country(e)}', if (e['device'] != null) e['device']].join(' · ');
          return Padding(
              padding: const EdgeInsets.symmetric(vertical: 5),
              child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                SizedBox(width: 160, child: Text(_time(e['at']), style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant))),
                Expanded(child: Text(n > 1 && !'${e['event']}'.startsWith('login.ok') && e['event'] != 'login.resume' ? tr('{0}（{1} 次）', [text, n]) : text, style: TextStyle(color: note ? Colors.amber : null))),
                const SizedBox(width: 12),
                Expanded(flex: 2, child: SelectableText(who, style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant))),
              ]));
        }(),
      const SizedBox(height: 12),
      Text(tr('国家由离线数据判断，仅供参考；VPN 和机房的 IP 可能不准。IP Geolocation by DB-IP.com'), style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant)),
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
        ? tr('名称只能用小写字母、数字和 -')
        : local < 1 || local > 65535
            ? tr('请填写应用在本机的端口')
            : _own && (port < 1024 || port > 65535)
                ? tr('对外端口要在 1024–65535 之间')
                : _own && port == widget.mainPort
                    ? tr('{0} 是网关自己的端口，请换一个', [port])
                    : !_public && (list.isEmpty || list.any((x) => !RegExp(r'^Q[1-9A-HJ-NP-Za-km-z]{33}$').hasMatch(x)))
                        ? tr('请填写允许访问的证书地址，每行一个')
                        : null;
    if (e != null) return setState(() => _err = e);
    Navigator.pop(context, {'name': name, 'http': _http, 'local': local, 'port': port, 'site': _http ? _site.text.trim() : '', 'access': _public ? 'public' : list.join(',')});
  }

  @override
  Widget build(BuildContext context) {
    final small = Theme.of(context).textTheme.bodySmall;
    return AlertDialog(
      title: Text(o == null ? tr('添加端口映射') : tr('修改映射 {0}', [o!['name']])),
      content: SizedBox(
          width: 500,
          child: SingleChildScrollView(
              child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              Expanded(child: TextField(controller: _name, enabled: o == null, autofocus: o == null, decoration: InputDecoration(labelText: tr('名称，例如 safe')))),
              const SizedBox(width: 16),
              Expanded(child: TextField(controller: _local, keyboardType: TextInputType.number, decoration: InputDecoration(labelText: tr('应用在本机的端口，例如 8080')))),
            ]),
            const SizedBox(height: 14),
            SegmentedButton<bool>(
                segments: [ButtonSegment(value: true, label: Text(tr('网站（HTTP）'))), ButtonSegment(value: false, label: Text(tr('其他程序（TCP）')))],
                selected: {_http},
                onSelectionChanged: (v) => setState(() => _http = v.first)),
            if (_http) ...[
              const SizedBox(height: 4),
              Text(tr('填写应用的 HTTP 端口，不要填 HTTPS 端口：公网这一段由 QCC-SSL 加密。'), style: small),
              TextField(controller: _site, autocorrect: false, decoration: InputDecoration(labelText: tr('域名（可选）'), helperText: tr('一台服务器有多个网站时填写，例如 safe.qccio.com'))),
            ],
            const SizedBox(height: 8),
            CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                controlAffinity: ListTileControlAffinity.leading,
                value: _own,
                onChanged: (v) => setState(() => _own = v ?? true),
                title: Text(tr('单独开放一个对外端口')),
                subtitle: Text(_own ? tr('客户端直接连接这个端口') : tr('不开放新端口，客户端经 {0} 按名称访问', [widget.mainPort]))),
            if (_own) TextField(controller: _port, keyboardType: TextInputType.number, decoration: InputDecoration(labelText: tr('对外端口（不填 = 与本机端口相同）'))),
            const SizedBox(height: 14),
            SegmentedButton<bool>(
                segments: [ButtonSegment(value: false, label: Text(tr('只允许指定的证书'))), ButtonSegment(value: true, label: Text(tr('任何人')))],
                selected: {_public},
                onSelectionChanged: (v) => setState(() => _public = v.first)),
            if (!_public) ...[
              const SizedBox(height: 8),
              TextField(controller: _list, minLines: 1, maxLines: 5, autocorrect: false, style: const TextStyle(fontFamily: 'monospace', fontSize: 12), decoration: InputDecoration(labelText: tr('证书地址，每行一个'), helperText: tr('他们只能访问这个应用，不能登录服务器'))),
            ],
            if (_err != null) Padding(padding: const EdgeInsets.only(top: 10), child: Text(_err!, style: TextStyle(color: Theme.of(context).colorScheme.error))),
          ]))),
      actions: [TextButton(onPressed: () => Navigator.pop(context), child: Text(tr('取消'))), FilledButton(onPressed: _ok, child: Text(tr('保存')))],
    );
  }
}
