import 'package:flutter/material.dart';
import 'package:qcc_core/qcc_core.dart';

import '../model/session.dart';
import '../model/vault.dart';
import '../net/conn.dart';
import '../net/manage.dart';
import '../net/qssl.dart';
import 'dialogs.dart';

/// 网关设置：概览、邮件通报、安全记录。[onSsh] 打开原有的 SSH 开关流程。
class GatewayPage extends StatefulWidget {
  final VpsSession session;
  final Vault vault;
  final Future<void> Function() onSsh;
  const GatewayPage({super.key, required this.session, required this.vault, required this.onSsh});
  @override
  State<GatewayPage> createState() => _GatewayPageState();
}

class _GatewayPageState extends State<GatewayPage> {
  static const _tabs = [(Icons.dashboard_outlined, '概览', 'overview'), (Icons.mail_outline, '邮件通报', 'mail'), (Icons.history, '安全记录', 'events')];
  int _i = 0, _req = 0;
  Map<String, dynamic>? _data;
  String? _err;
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
      if (!mounted || r != _req) return;
      if (i == 1) {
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
                      OutlinedButton(onPressed: _load, child: const Text('重试')),
                    ]))
                  : d == null
                      ? const Center(child: CircularProgressIndicator())
                      : SingleChildScrollView(
                          padding: const EdgeInsets.all(20),
                          child: Align(
                              alignment: Alignment.topLeft,
                              child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 760), child: switch (_i) { 0 => _overview(cs, d), 1 => _mail(cs, d), _ => _events(cs, d) })))),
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
      const SizedBox(height: 8),
      Card(
          child: Column(children: [
        for (final x in f)
          ListTile(
              leading: _icon(cs, x.level, 22),
              title: Text(x.title),
              subtitle: x.detail.isEmpty ? null : Text(x.detail),
              trailing: switch (x.fix) {
                'mail' => FilledButton.tonal(onPressed: () => _go(1), child: const Text('去设置')),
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
                            p['gateway'] == true ? 'Qcc_Gateway（Qcc_term 的入口，不要关闭）' : [if ('${p['unit']}'.isNotEmpty) p['unit'], if ('${p['program']}'.isNotEmpty) p['program']].join('  ').ifEmpty('未知程序'),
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
      for (final e in l)
        () {
          final (text, note) = eventText(e);
          final who = [if (e['name'] != null) e['name'], if (e['ip'] != null) e['ip'], if (e['device'] != null) e['device']].join(' · ');
          return Padding(
              padding: const EdgeInsets.symmetric(vertical: 5),
              child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                SizedBox(width: 160, child: Text(_time(e['at']), style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant))),
                Expanded(child: Text(text, style: TextStyle(color: note ? Colors.amber : null))),
                const SizedBox(width: 12),
                Expanded(child: SelectableText(who, style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant))),
              ]));
        }(),
    ]);
  }
}

extension on String {
  String ifEmpty(String other) => isEmpty ? other : this;
}
